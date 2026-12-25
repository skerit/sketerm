//! Soft-wrap reflow on resize.
//!
//! When the user resizes the window such that columns change, we
//! rebuild the active screen + scrollback so soft-wrapped lines
//! re-flow at the new width: widening rejoins multi-row paragraphs,
//! narrowing splits long lines.
//!
//! Rules:
//!   1. Alt screen never reflows. Apps that use it (vim, less, htop)
//!      handle their own redraw on SIGWINCH.
//!   2. A "logical line" is the maximal run of rows where row 0 has
//!      `continues_above == false` and rows 1..N have `continues_above
//!      == true`. The line's content is the concatenation of all
//!      cells in those rows; trailing blanks at the end of the last
//!      row are content (not padding) only if `continues_above` on
//!      the row that would have followed is true. Otherwise we trim.
//!   3. Re-chunking: split each logical line into pieces of at most
//!      `new_cols` cells without splitting wide-cell pairs. The first
//!      piece has `continues_above=false`, every subsequent piece has
//!      `true`.
//!   4. Cursor: track its (logical_idx, col_in_logical) before reflow,
//!      compute its new (row, col) after.
//!
//! Combining codepoints live in Screen's side table; Screen remaps
//! those coordinates with the same position helpers used for the cursor.

const std = @import("std");
const cell_mod = @import("cell.zig");
const Cell = @import("cell.zig").Cell;
const Line = @import("line.zig").Line;
const Pool = @import("style_pool.zig").Pool;

pub const Logical = struct {
    /// Concatenated cells from all rows in this logical line.
    cells: std.ArrayList(Cell) = .empty,
    /// True if the LAST row of this logical line has `continues_above`
    /// = true on the row that would have followed it (i.e. the line
    /// was filled to capacity). When false, the last row's trailing
    /// blanks are padding.
    fully_filled: bool = false,
};

const wide_left: u8 = cell_mod.FLAG_WIDE_LEFT;
const wide_cont: u8 = cell_mod.FLAG_WIDE_CONT;

fn isWideLeft(cell: Cell) bool {
    return cell.flags & (wide_left | wide_cont) == wide_left;
}

fn isWideCont(cell: Cell) bool {
    return cell.flags & (wide_left | wide_cont) == wide_cont;
}

fn isValidWidePair(cells: []const Cell, left: usize) bool {
    if (left >= cells.len or left + 1 >= cells.len) return false;
    return isWideLeft(cells[left]) and cells[left].rune != 0 and
        isWideCont(cells[left + 1]) and cells[left + 1].rune == 0;
}

/// A blank cell that draws something (borders, overstrike layers) is
/// content: reflow never drops it.
fn drawsOnBlank(cell: Cell, pool: *const Pool) bool {
    return pool.get(cell.style_ref).drawsOnBlank();
}

/// Nothing on the row to keep, by the rule `trimKeeping` applies.
pub fn isBlankRow(cells: []const Cell, pool: *const Pool) bool {
    for (cells) |cell| {
        if (cell.rune != 0 or drawsOnBlank(cell, pool)) return false;
    }
    return true;
}

/// Exclude the structural blank left when a wide pair wrapped early.
pub fn logicalRowLen(rows: []const Line, row: usize, pool: *const Pool) usize {
    const cells = rows[row].cells;
    if (cells.len == 0 or row + 1 >= rows.len) return cells.len;
    const next = rows[row + 1];
    if (!next.continues_above or !isValidWidePair(next.cells, 0)) return cells.len;
    const last = cells[cells.len - 1];
    if (last.rune == 0 and last.flags == 0 and !drawsOnBlank(last, pool)) return cells.len - 1;
    return cells.len;
}

/// Blank malformed pair halves so they cannot survive reflow as ghosts.
fn repairMalformedWideCells(cells: []Cell) void {
    var i: usize = 0;
    while (i < cells.len) {
        if (isValidWidePair(cells, i)) {
            i += 2;
            continue;
        }
        if (cells[i].flags & (wide_left | wide_cont) != 0) cells[i] = .{};
        i += 1;
    }
}

/// Build the list of logical lines from a sequence of rows, in order.
/// `last_continues` is true if the row AFTER the last row has
/// `continues_above` = true (used to know whether to trim the trailing
/// blanks of the last logical line).
pub fn build(
    allocator: std.mem.Allocator,
    rows: []const Line,
    initial_continues: bool,
    pool: *const Pool,
) !std.ArrayList(Logical) {
    var out: std.ArrayList(Logical) = .empty;
    errdefer {
        for (out.items) |*ll| ll.cells.deinit(allocator);
        out.deinit(allocator);
    }
    if (rows.len == 0) return out;

    // Decide whether each row continues from the previous. The very
    // first row's `continues_above` is intrinsic (set by the
    // autowrap path); but if `initial_continues` is set we treat it
    // as a continuation of an implicit prior line — meaning we'd
    // need to extend that line, but since we're starting fresh, just
    // honor the row's own flag.
    _ = initial_continues;

    for (rows, 0..) |row, row_idx| {
        const want_new = !row.continues_above or out.items.len == 0;
        if (want_new) {
            try out.append(allocator, .{});
        }
        const ll = &out.items[out.items.len - 1];
        try ll.cells.appendSlice(allocator, row.cells[0..logicalRowLen(rows, row_idx, pool)]);
    }

    // Set `fully_filled` per logical line: a line is filled if the
    // row immediately after its last component had continues_above
    // = true. We can detect that by looking at whether the LAST row
    // of this logical line was filled to capacity — equivalent to
    // the next row in the original buffer (if any) being a
    // continuation. We don't have access to that "next row" here
    // since we consumed it; instead, mark filled if the count of
    // rows in this logical line is > 1 (since the only way to have
    // multiple rows is via autowrap, i.e. all-but-the-last were
    // filled). The very last row's filled-ness is unknowable from
    // this side; trim by trailing-blank heuristic instead.
    return out;
}

/// Trim trailing blank cells from each logical line. Then drop any
/// TRAILING fully-empty logical lines — those represent the bottom-
/// of-active blank padding, not content. Without this, narrowing
/// pushes real content into scrollback as the empty logicals consume
/// active rows.
pub fn trim(logicals: *std.ArrayList(Logical), allocator: std.mem.Allocator, pool: *const Pool) void {
    trimKeeping(logicals, allocator, pool, 0);
}

/// A blank line under the cursor is part of the terminal, even at the end of the buffer.
pub fn trimKeeping(logicals: *std.ArrayList(Logical), allocator: std.mem.Allocator, pool: *const Pool, min_lines: usize) void {
    for (logicals.items) |*ll| {
        repairMalformedWideCells(ll.cells.items);
        var hi = ll.cells.items.len;
        while (hi > 0 and ll.cells.items[hi - 1].rune == 0 and !drawsOnBlank(ll.cells.items[hi - 1], pool)) {
            if (hi >= 2 and isValidWidePair(ll.cells.items, hi - 2)) break;
            hi -= 1;
        }
        ll.cells.shrinkRetainingCapacity(hi);
    }
    // Drop trailing empty logical lines.
    while (logicals.items.len > min_lines and
        logicals.items[logicals.items.len - 1].cells.items.len == 0)
    {
        var ll = logicals.pop().?;
        ll.cells.deinit(allocator);
    }
}

/// Re-chunk into rows of `new_cols`. Returns a freshly-allocated
/// slice of Line; caller owns. The `continues_above` flag is
/// false on the first chunk of each logical line and true thereafter.
pub fn rechunk(
    allocator: std.mem.Allocator,
    logicals: []const Logical,
    new_cols: u16,
) ![]Line {
    if (new_cols == 0) return error.InvalidColumns;
    const width: usize = new_cols;

    var rows: std.ArrayList(Line) = .empty;
    errdefer {
        for (rows.items) |*r| r.deinit(allocator);
        rows.deinit(allocator);
    }

    for (logicals) |ll| {
        if (ll.cells.items.len == 0) {
            // Empty logical line → one empty row.
            const cells = try allocator.alloc(Cell, new_cols);
            errdefer allocator.free(cells);
            @memset(cells, .{});
            try rows.append(allocator, .{ .cells = cells, .continues_above = false, .dirty = true });
            continue;
        }
        var i: usize = 0;
        var first = true;
        while (i < ll.cells.items.len) {
            const cells = try allocator.alloc(Cell, new_cols);
            errdefer allocator.free(cells);
            @memset(cells, .{});

            var col: usize = 0;
            while (i < ll.cells.items.len and col < width) {
                if (isValidWidePair(ll.cells.items, i)) {
                    if (width < 2) {
                        // A one-column grid cannot hold the pair. Failing
                        // here fails the whole resize, leaving a screen
                        // whose width no longer matches its window, so
                        // keep the codepoint as a narrow cell instead.
                        cells[col] = ll.cells.items[i];
                        cells[col].flags &= ~(wide_left | wide_cont);
                        i += 2;
                        col += 1;
                        continue;
                    }
                    if (width - col < 2) break;
                    cells[col] = ll.cells.items[i];
                    cells[col + 1] = ll.cells.items[i + 1];
                    i += 2;
                    col += 2;
                    continue;
                }

                const cell = ll.cells.items[i];
                cells[col] = if (cell.flags & (wide_left | wide_cont) != 0) .{} else cell;
                i += 1;
                col += 1;
            }
            try rows.append(allocator, .{
                .cells = cells,
                .continues_above = !first,
                .dirty = true,
            });
            first = false;
        }
    }

    return try rows.toOwnedSlice(allocator);
}

const LogicalPosition = struct { idx: usize, col: u32 };

/// Compute the (logical_index, col_within_logical) of a position
/// (row, col) in the original buffer.
/// `row` indexes scrollback + active together, so it is `usize`: a large
/// `scrollback` setting puts it past 65535 and a `u16` counter would wrap
/// into an infinite loop.
pub fn positionInLogicals(rows: []const Line, row: usize, col: u16, pool: *const Pool) LogicalPosition {
    var idx: usize = 0;
    var col_in: u32 = 0;
    var r: usize = 0;
    while (r <= row and r < rows.len) : (r += 1) {
        if (r > 0 and !rows[r].continues_above) {
            idx += 1;
            col_in = 0;
        }
        if (r == row) {
            col_in += @intCast(@min(@as(usize, col), logicalRowLen(rows, r, pool)));
            break;
        } else {
            col_in += @intCast(logicalRowLen(rows, r, pool));
        }
    }
    return .{ .idx = idx, .col = col_in };
}

pub const Position = struct {
    row: usize,
    col: u16,
    /// An insertion point just beyond the right margin shares the last cell's coordinates.
    pending_wrap: bool = false,
};

/// A pending cursor follows the trailing edge of the mapped margin cell.
pub fn cursorAfterRechunk(logicals: []const Logical, rows: []const Line, source: LogicalPosition, pending: bool, width: u16) Position {
    var pos = positionAfterRechunk(logicals, rows, source.idx, source.col, width);
    if (pending) {
        pos.pending_wrap = pos.col + 1 >= width;
        if (!pos.pending_wrap) pos.col += 1;
    }
    return pos;
}

/// Map a logical position to its rewrapped row and column.
pub fn positionAfterRechunk(
    logicals: []const Logical,
    rechunked: []const Line,
    target_idx: usize,
    target_col: u32,
    new_cols: u16,
) Position {
    if (rechunked.len == 0 or new_cols == 0) return .{ .row = 0, .col = 0 };
    if (target_idx >= logicals.len) {
        return .{ .row = rechunked.len - 1, .col = @intCast(@min(new_cols - 1, target_col)) };
    }

    var logical_idx: usize = 0;
    var start_row: usize = 0;
    var found = false;
    for (rechunked, 0..) |line, r| {
        if (r == 0 or !line.continues_above) {
            if (logical_idx == target_idx) {
                start_row = r;
                found = true;
                break;
            }
            logical_idx += 1;
        }
    }
    if (!found) return .{ .row = rechunked.len - 1, .col = new_cols - 1 };

    var cursor = PositionCursor{ .row = start_row };
    return cursor.seek(logicals[target_idx].cells.items, target_col, new_cols, rechunked.len);
}

/// Map nondecreasing source columns without rescanning a long logical line.
pub const PositionCursor = struct {
    source: usize = 0,
    row: usize = 0,
    col: usize = 0,

    pub fn seek(self: *PositionCursor, cells: []const Cell, target_col: u32, new_cols: u16, row_count: usize) Position {
        var source = self.source;
        var row = self.row;
        var col = self.col;
        defer {
            self.source = source;
            self.row = row;
            self.col = col;
        }
        const width: usize = new_cols;
        while (source < cells.len) {
            if (isValidWidePair(cells, source)) {
                // Mirror `rechunk`: at width 1 the pair collapses into one
                // narrow cell. Walking it as two would push `col` past
                // `width`, and `width - col` then underflows.
                if (width < 2) {
                    if (target_col == @as(u32, @intCast(source)) or
                        target_col == @as(u32, @intCast(source + 1)))
                        return .{ .row = row, .col = 0 };
                    source += 2;
                    col += 1;
                    if (col == width and source < cells.len) {
                        row += 1;
                        col = 0;
                    }
                    continue;
                }
                if (width - col < 2) {
                    row += 1;
                    col = 0;
                }
                if (target_col == @as(u32, @intCast(source))) return .{ .row = row, .col = @intCast(col) };
                if (target_col == @as(u32, @intCast(source + 1))) return .{ .row = row, .col = @intCast(col + 1) };
                source += 2;
                col += 2;
            } else {
                if (target_col == @as(u32, @intCast(source))) return .{ .row = row, .col = @intCast(col) };
                source += 1;
                col += 1;
            }
            if (col == width and source < cells.len) {
                row += 1;
                col = 0;
            }
        }

        const beyond = target_col -| @as(u32, @intCast(cells.len));
        const end_col = if (col >= width) width - 1 else @min(width - 1, col + @as(usize, beyond));
        return .{ .row = @min(row, row_count - 1), .col = @intCast(end_col), .pending_wrap = col == width and beyond == 0 };
    }
};

// ── Tests ──────────────────────────────────────────────────────────

const testing = std.testing;
const alloc = testing.allocator;

/// Rows as text and back: `/` between two rows, `+` before one that continues the row above,
/// `·` an empty cell, `[界]` a wide character and its second half.
fn readRows(text: []const u8) ![]Line {
    var rows: std.ArrayList(Line) = .empty;
    errdefer freeRows(rows.items);
    var it = std.mem.splitScalar(u8, text, '/');
    while (it.next()) |row| {
        const continues = std.mem.startsWith(u8, row, "+");
        var cells: std.ArrayList(Cell) = .empty;
        errdefer cells.deinit(alloc);
        var wide = false;
        var runes = (try std.unicode.Utf8View.init(row[@intFromBool(continues)..])).iterator();
        while (runes.nextCodepoint()) |rune| switch (rune) {
            '[' => wide = true,
            ']' => try cells.append(alloc, .{ .flags = wide_cont }),
            else => {
                try cells.append(alloc, .{ .rune = if (rune == '·') 0 else rune, .flags = if (wide) wide_left else 0 });
                wide = false;
            },
        };
        try rows.append(alloc, .{ .cells = try cells.toOwnedSlice(alloc), .continues_above = continues, .dirty = true });
    }
    return rows.toOwnedSlice(alloc);
}

fn freeRows(rows: []Line) void {
    for (rows) |*row| row.deinit(alloc);
    alloc.free(rows);
}

fn printCells(out: *std.Io.Writer, cells: []const Cell) !void {
    for (cells) |cell| {
        if (cell.flags & wide_left != 0) try out.writeByte('[');
        const rune: u21 = if (cell.flags & wide_cont != 0) ']' else if (cell.rune == 0) '·' else @intCast(cell.rune);
        try out.print("{u}", .{rune});
    }
}

fn expectRows(want: []const u8, rows: []const Line) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (rows, 0..) |row, i| {
        if (i > 0) try out.writer.writeByte('/');
        if (row.continues_above) try out.writer.writeByte('+');
        try printCells(&out.writer, row.cells);
    }
    try testing.expectEqualStrings(want, out.written());
}

/// The logical lines of some rows.
const Lines = struct {
    pool: Pool,
    rows: []Line,
    list: std.ArrayList(Logical),

    fn init(text: []const u8) !Lines {
        var pool = try Pool.init(alloc);
        errdefer pool.deinit();
        const rows = try readRows(text);
        errdefer freeRows(rows);
        const list = try build(alloc, rows, false, &pool);
        return .{ .pool = pool, .rows = rows, .list = list };
    }

    fn deinit(self: *Lines) void {
        for (self.list.items) |*line| line.cells.deinit(alloc);
        self.list.deinit(alloc);
        freeRows(self.rows);
        self.pool.deinit();
    }

    fn expect(self: *const Lines, want: []const u8) !void {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        for (self.list.items, 0..) |line, i| {
            if (i > 0) try out.writer.writeByte('/');
            try printCells(&out.writer, line.cells.items);
        }
        try testing.expectEqualStrings(want, out.written());
    }
};

test "rows become logical lines, and those the rows of another width" {
    const cases = [_]struct { []const u8, []const u8, u16, []const u8 }{
        .{ "hello/+world/next·", "helloworld/next·", 10, "helloworld/next······" },
        .{ "hello/+wor··", "hellowor··", 10, "hellowor··" },
        .{ "hellowor", "hellowor", 4, "hell/+owor" },
        .{ "hi···/x····", "hi···/x····", 2, "hi/x·" },
        .{ "ab[界]", "ab[界]", 4, "ab[界]" },
        .{ "ab[界]c", "ab[界]c", 4, "ab[界]/+c···" },
        .{ "ab[界]c", "ab[界]c", 3, "ab·/+[界]c" },
        .{ "ab·/+[界]c", "ab[界]c", 5, "ab[界]c" },
        // One column cannot hold a wide character, but a refusal would fail the whole resize.
        .{ "[界][畍]", "[界][畍]", 1, "界/+畍" },
    };
    for (cases) |case| {
        const before, const built, const width, const after = case;
        var lines = try Lines.init(before);
        defer lines.deinit();
        try lines.expect(built);

        trim(&lines.list, alloc, &lines.pool);
        const rows = try rechunk(alloc, lines.list.items, width);
        defer freeRows(rows);
        try expectRows(after, rows);

        // Each character stands where the two position functions say.
        for (lines.rows, 0..) |row, r| for (row.cells, 0..) |cell, c| {
            if (cell.rune == 0 and !isWideCont(cell)) continue;
            const source = positionInLogicals(lines.rows, r, @intCast(c), &lines.pool);
            const at = positionAfterRechunk(lines.list.items, rows, source.idx, source.col, width);
            const want = if (width == 1 and isWideCont(cell)) row.cells[c - 1] else cell;
            try testing.expectEqual(want.rune, rows[at.row].cells[at.col].rune);
        };
    }
}

test "half a wide character becomes an empty cell" {
    var lines = try Lines.init("]x[界");
    defer lines.deinit();
    const rows = try rechunk(alloc, lines.list.items, 2);
    defer freeRows(rows);
    try expectRows("·x/+··", rows);
    trim(&lines.list, alloc, &lines.pool);
    try lines.expect("·x");
}

test "PositionCursor incremental seeks match independent mapping across wide pairs and padding" {
    var lines = try Lines.init("ab[界]ef[畍]i");
    defer lines.deinit();
    for ([_]u16{ 1, 2, 3, 4, 10 }) |width| {
        const rows = try rechunk(alloc, lines.list.items, width);
        defer freeRows(rows);
        var cursor = PositionCursor{};
        for (0..15) |col| {
            const expected = positionAfterRechunk(lines.list.items, rows, 0, @intCast(col), width);
            for (0..2) |_| {
                try testing.expectEqual(expected, cursor.seek(lines.list.items[0].cells.items, @intCast(col), width, rows.len));
            }
        }
    }
}
