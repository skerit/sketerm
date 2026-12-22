//! Where a viewer is in the text of a Screen, kept across anything that
//! lays the text out anew: a resize, or a snapshot that replaces the Screen.
//!
//! Neither rows nor line ids survive those (a width change gives every line
//! a new id), but the LOGICAL lines do: the same lines in the same order,
//! only wrapped elsewhere. A position is therefore noted as "so many logical
//! lines above the last one with text, so many cells into it". Output that
//! arrived in between moves the count, so the text around the position is
//! noted too, and looked for nearby when it is not where it was.

const std = @import("std");
const cell_mod = @import("cell.zig");
const reflow = @import("reflow.zig");
const selection_mod = @import("selection.zig");
const Line = @import("line.zig").Line;
const Screen = @import("screen.zig").Screen;

/// Logical lines, the noted one and those above it, that must read the same.
/// Lines above are history, which output cannot change.
const CONTEXT = 6;
/// How many logical lines further away the text is looked for.
const MAX_SHIFT = 5_000;

const Point = struct {
    /// Logical lines between this one and the last with text; negative
    /// for the blank ones below that.
    up: i64,
    /// Cells into the logical line.
    into: usize,
};

pub const Place = struct {
    cols: u16,
    rows: u16,
    use_alt: bool,
    /// The top row of a scrolled-back view.
    view: ?Point = null,
    copy: ?Point = null,
    mode: selection_mod.Mode = .none,
    anchor: Point = .{ .up = 0, .into = 0 },
    end: Point = .{ .up = 0, .into = 0 },
    /// The topmost of the positions above, and the text there: its logical
    /// line first, then the ones above it.
    ref_up: i64 = 0,
    context: [CONTEXT]u64 = undefined,
    context_len: usize = 0,

    /// Put the viewer back where it was in `screen`, which shows the same
    /// session. What cannot be found again is let go: the view returns to
    /// the live rows, the copy cursor to the terminal's, the selection goes.
    pub fn restore(self: *const Place, screen: *Screen) void {
        screen.view_offset = 0;
        screen.selection.clear();
        screen.copy_cursor = if (self.copy != null) .{ .row = screen.row, .col = @min(screen.col, screen.cols -| 1) } else null;
        if (self.use_alt != screen.use_alt) return;
        // A full-screen program redraws at another size; nothing there stays put.
        if (self.use_alt and (self.cols != screen.cols or self.rows != screen.rows)) return;

        const text = Text.of(screen);
        const shift = self.locate(text) orelse return;
        if (self.view) |point| {
            const row = text.resolve(point, shift, .cell).row;
            screen.view_offset = @min(@as(u32, @intCast(-@min(row, 0))), screen.viewableScrollback());
        }
        if (self.copy) |point| {
            const pos = text.resolve(point, shift, .cell);
            screen.copy_cursor = .{ .row = pos.row, .col = @intCast(pos.col) };
            const top = -@as(i32, @intCast(screen.view_offset));
            if (pos.row < top) screen.view_offset = @intCast(-pos.row);
            if (pos.row >= top + screen.rows) screen.view_offset = @intCast(@max(0, @as(i32, screen.rows) - 1 - pos.row));
        }
        self.restoreSelection(screen, text, shift);
    }

    fn restoreSelection(self: *const Place, screen: *Screen, text: Text, shift: i64) void {
        if (self.mode == .none) return;
        // The columns of a block mean nothing once lines wrap elsewhere.
        if (self.mode == .rectangular and self.cols != screen.cols) return;
        const down = self.anchor.up > self.end.up or (self.anchor.up == self.end.up and self.anchor.into <= self.end.into);
        const top = text.resolve(if (down) self.anchor else self.end, shift, .cell);
        const bottom = text.resolve(if (down) self.end else self.anchor, shift, .past);
        if (bottom.lost) return;
        const first: Text.Position = if (top.lost) .{ .row = text.oldest, .col = 0 } else top;
        const a, const b = if (down) .{ first, bottom } else .{ bottom, first };
        screen.selection = .{
            .mode = self.mode,
            .anchor_row = a.row,
            .anchor_col = a.col,
            .end_row = b.row,
            .end_col = b.col,
        };
    }

    /// How many logical lines further up the noted text is now.
    fn locate(self: *const Place, text: Text) ?i64 {
        var from = Seeker{ .text = text, .row = text.last, .up = 0 };
        // The same count first, then alternately further up and down.
        var back = Seeker{ .text = text, .row = text.last, .up = 0 };
        if (from.seek(self.ref_up) and self.matches(text, from.row)) return 0;
        const up_ok = from.seek(self.ref_up);
        _ = back.seek(self.ref_up);
        var up_alive = up_ok;
        var down_alive = true;
        var n: i64 = 1;
        while (n <= MAX_SHIFT and (up_alive or down_alive)) : (n += 1) {
            if (up_alive) {
                up_alive = from.seek(self.ref_up + n);
                if (up_alive and self.matches(text, from.row)) return n;
            }
            if (down_alive) {
                down_alive = back.seek(self.ref_up - n);
                if (down_alive and self.matches(text, back.row)) return -n;
            }
        }
        return null;
    }

    /// Whether the logical line starting at `row` reads as noted, with the
    /// lines above it. The line itself may have been written to meanwhile
    /// when what is above it settles the matter; older lines may be gone.
    fn matches(self: *const Place, text: Text, row: i32) bool {
        const own = text.hash(row) == self.context[0];
        var settled = own and self.context[0] != BLANK;
        var r = row;
        for (self.context[1..self.context_len]) |want| {
            r = text.above(r) orelse break;
            if (text.hash(r) != want) return false;
            if (want != BLANK) settled = true;
        }
        return settled;
    }
};

/// Note where the viewer of `screen` is; null when it just follows the
/// live rows, which is free to find out.
pub fn note(screen: *const Screen) ?Place {
    const view = screen.clampedViewOffset();
    const selected = screen.selection.isActive();
    if (view == 0 and !selected and screen.copy_cursor == null) return null;

    const text = Text.of(screen);
    var place = Place{ .cols = screen.cols, .rows = screen.rows, .use_alt = screen.use_alt };
    var ref: i32 = std.math.maxInt(i32);
    if (view > 0) {
        const row = -@as(i32, @intCast(view));
        place.view = text.point(row, 0);
        ref = @min(ref, row);
    }
    if (screen.copy_cursor) |cc| {
        place.copy = text.point(cc.row, cc.col);
        ref = @min(ref, cc.row);
    }
    if (selected) {
        const s = screen.selection;
        place.mode = s.mode;
        place.anchor = text.point(s.anchor_row, s.anchor_col);
        place.end = text.point(s.end_row, s.end_col);
        ref = @min(ref, s.anchor_row, s.end_row);
    }

    var row = text.start(text.clamp(ref));
    place.ref_up = text.point(row, 0).up;
    while (place.context_len < CONTEXT) {
        place.context[place.context_len] = text.hash(row);
        place.context_len += 1;
        row = text.above(row) orelse break;
    }
    return place;
}

/// `Text.hash` of a line without text.
const BLANK: u64 = 0;

/// The rows of a Screen as logical lines. A logical line goes by its first row.
const Text = struct {
    screen: *const Screen,
    oldest: i32,
    /// First row of the last logical line that has text.
    last: i32,

    const Position = struct { row: i32, col: i32, lost: bool = false };

    fn of(screen: *const Screen) Text {
        var self = Text{ .screen = screen, .oldest = -@as(i32, @intCast(screen.viewableScrollback())), .last = 0 };
        var row: i32 = @as(i32, screen.rows) - 1;
        while (row > self.oldest and reflow.isBlankRow(self.line(row).cells, screen.pool)) row -= 1;
        self.last = self.start(row);
        return self;
    }

    fn line(self: Text, row: i32) *const Line {
        return self.screen.lineAt(row).?;
    }

    fn clamp(self: Text, row: i32) i32 {
        return std.math.clamp(row, self.oldest, @as(i32, self.screen.rows) - 1);
    }

    fn start(self: Text, row: i32) i32 {
        var r = row;
        while (r > self.oldest and self.line(r).continues_above) r -= 1;
        return r;
    }

    /// The logical line above the one starting at `row`.
    fn above(self: Text, row: i32) ?i32 {
        return if (row > self.oldest) self.start(row - 1) else null;
    }

    /// The logical line below the one starting at `row`.
    fn below(self: Text, row: i32) ?i32 {
        var r = row + 1;
        while (r < self.screen.rows) : (r += 1) if (!self.line(r).continues_above) return r;
        return null;
    }

    /// Cells `row` contributes to its logical line.
    fn width(self: Text, row: i32) usize {
        const cells = self.line(row).cells.len;
        if (row + 1 >= self.screen.rows) return cells;
        return reflow.logicalRowLen(&.{ self.line(row).*, self.line(row + 1).* }, 0, self.screen.pool);
    }

    fn continues(self: Text, row: i32) bool {
        return row + 1 < self.screen.rows and self.line(row + 1).continues_above;
    }

    /// The text of the logical line starting at `row`; its trailing blanks
    /// depend on the layout and do not count.
    fn hash(self: Text, row: i32) u64 {
        var hasher = std.hash.Wyhash.init(0);
        var any = false;
        var blanks: usize = 0;
        var r = row;
        while (true) : (r += 1) {
            for (self.line(r).cells[0..self.width(r)]) |cell| {
                if (cell.rune == 0) {
                    blanks += 1;
                    continue;
                }
                hasher.update(std.mem.asBytes(&[2]u64{ blanks, cell.rune }));
                blanks = 0;
                any = true;
            }
            if (!self.continues(r)) break;
        }
        return if (any) hasher.final() | 1 else BLANK;
    }

    fn point(self: Text, row: i32, col: i32) Point {
        const at = self.clamp(row);
        const first = self.start(at);
        var out = Point{ .up = 0, .into = @intCast(@max(col, 0)) };
        var r = first;
        while (r < at) : (r += 1) out.into += self.width(r);
        const lo, const hi = if (first <= self.last) .{ first, self.last } else .{ self.last, first };
        r = lo + 1;
        while (r <= hi) : (r += 1) out.up += @intFromBool(!self.line(r).continues_above);
        if (first > self.last) out.up = -out.up;
        return out;
    }

    /// `point` in this layout, `shift` logical lines further up. `.past` is
    /// a column just after the last cell meant, which stays on that cell's row.
    fn resolve(self: Text, at: Point, shift: i64, bias: enum { cell, past }) Position {
        var seeker = Seeker{ .text = self, .row = self.last, .up = 0 };
        if (!seeker.seek(at.up + shift)) {
            // Older than what is kept, or below the last row there is.
            if (at.up + shift > 0) return .{ .row = self.oldest, .col = 0, .lost = true };
            return .{ .row = @as(i32, self.screen.rows) - 1, .col = 0 };
        }
        var row = seeker.row;
        var into = at.into;
        while (self.continues(row)) : (row += 1) {
            const w = self.width(row);
            if (into < w or (bias == .past and into == w)) break;
            into -= w;
        }
        const limit: usize = if (bias == .past) self.screen.cols else self.screen.cols -| 1;
        return .{ .row = row, .col = @intCast(@min(into, limit)) };
    }
};

/// Walks logical lines, counting from the last one with text.
const Seeker = struct {
    text: Text,
    row: i32,
    up: i64,

    /// Move to the logical line `target` above the last. False when there
    /// is none; it then stays at the nearest.
    fn seek(self: *Seeker, target: i64) bool {
        while (self.up < target) : (self.up += 1) self.row = self.text.above(self.row) orelse return false;
        while (self.up > target) : (self.up -= 1) self.row = self.text.below(self.row) orelse return false;
        return true;
    }
};

// ------------------------------------------------------------------ tests

const testing = std.testing;
const Pool = @import("style_pool.zig").Pool;

fn feed(screen: *Screen, text: []const u8) void {
    for (text) |ch| screen.apply(if (ch < 0x20) .{ .execute = ch } else .{ .print = ch });
}

/// `count` lines of 60 cells, each naming its number at both ends.
fn feedLines(screen: *Screen, first: usize, count: usize) !void {
    var buf: [80]u8 = undefined;
    for (first..first + count) |n| {
        feed(screen, try std.fmt.bufPrint(&buf, "L{d:0>4} {s} E{d:0>4}\r\n", .{ n, @as([48]u8, @splat('.')), n }));
    }
}

fn topLine(screen: *const Screen) [5]u8 {
    var out: [5]u8 = undefined;
    for (&out, screen.visibleCells(0)[0..5]) |*o, cell| o.* = @intCast(cell.rune);
    return out;
}

test "a resize keeps the view, the selection and the copy cursor on their text" {
    var pool = try Pool.init(testing.allocator);
    defer pool.deinit();
    for ([_][2]u16{ .{ 80, 10 }, .{ 40, 10 }, .{ 25, 6 }, .{ 100, 20 }, .{ 60, 9 } }) |size| {
        const s = try Screen.init(testing.allocator, &pool, 60, 10);
        defer s.deinit();
        try feedLines(s, 0, 100);
        s.view_offset = 50;
        const top = topLine(s);
        // From the "E" of one line to the end of the next, dragged upwards.
        s.selection.start(-29, 60, .normal);
        s.selection.extend(-30, 55);
        s.copy_cursor = .{ .row = -49, .col = 1 };
        const picked = try s.extractSelection(testing.allocator);
        defer testing.allocator.free(picked);

        try s.resize(size[0], size[1]);
        try testing.expectEqualStrings(&top, &topLine(s));
        const now = try s.extractSelection(testing.allocator);
        defer testing.allocator.free(now);
        try testing.expectEqualStrings(picked, now);
        try testing.expect(s.selection.anchor_row >= s.selection.end_row);
        const cc = s.copy_cursor.?;
        const cells = s.lineCellsAt(cc.row).?;
        try testing.expectEqual(@as(u32, '0'), cells[cc.col].rune);
        try testing.expectEqual(@as(u32, 'L'), cells[cc.col - 1].rune);
        const seen = cc.row + @as(i32, @intCast(s.view_offset));
        try testing.expect(seen >= 0 and seen < s.rows);
    }
}

test "the copy cursor stays in view when its line no longer fits below the top one" {
    var pool = try Pool.init(testing.allocator);
    defer pool.deinit();
    const s = try Screen.init(testing.allocator, &pool, 60, 10);
    defer s.deinit();
    try feedLines(s, 0, 100);
    s.view_offset = 50;
    s.copy_cursor = .{ .row = -42, .col = 1 };
    try s.resize(20, 10);
    const cc = s.copy_cursor.?;
    try testing.expectEqual(@as(u32, 'L'), s.lineCellsAt(cc.row).?[0].rune);
    try testing.expectEqual(@as(i32, s.rows) - 1, cc.row + @as(i32, @intCast(s.view_offset)));
}

test "a screen that got more output meanwhile is matched by its text" {
    var pool = try Pool.init(testing.allocator);
    defer pool.deinit();
    const old = try Screen.init(testing.allocator, &pool, 60, 10);
    defer old.deinit();
    try feedLines(old, 0, 100);
    old.view_offset = 40;
    old.selection.start(-20, 0, .line_select);
    old.selection.extend(-20, 60);
    const top = topLine(old);
    const place = note(old).?;
    for ([_]u16{ 60, 37 }) |cols| {
        const fresh = try Screen.init(testing.allocator, &pool, cols, 12);
        defer fresh.deinit();
        try feedLines(fresh, 0, 130);
        place.restore(fresh);
        try testing.expectEqualStrings(&top, &topLine(fresh));
        const text = try fresh.extractSelection(testing.allocator);
        defer testing.allocator.free(text);
        try testing.expect(std.mem.startsWith(u8, text, "L0071") and std.mem.endsWith(u8, text, "E0071"));
    }
}

test "text that is gone lets the view and the selection go" {
    var pool = try Pool.init(testing.allocator);
    defer pool.deinit();
    const old = try Screen.init(testing.allocator, &pool, 60, 10);
    defer old.deinit();
    try testing.expect(note(old) == null);
    try feedLines(old, 0, 100);
    try testing.expect(note(old) == null);
    old.view_offset = 40;
    old.selection.start(-20, 0, .normal);
    old.selection.extend(-20, 9);
    const place = note(old).?;
    const fresh = try Screen.init(testing.allocator, &pool, 60, 10);
    defer fresh.deinit();
    try feedLines(fresh, 5000, 100);
    place.restore(fresh);
    try testing.expectEqual(@as(u32, 0), fresh.view_offset);
    try testing.expect(!fresh.selection.isActive());
}

test "a selection on the live rows survives a height change, on the alternate screen only a redraw at the same size" {
    var pool = try Pool.init(testing.allocator);
    defer pool.deinit();
    const s = try Screen.init(testing.allocator, &pool, 60, 10);
    defer s.deinit();
    try feedLines(s, 0, 30);
    s.selection.start(2, 0, .normal);
    s.selection.extend(2, 5);
    try s.resize(60, 5);
    const text = try s.extractSelection(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("L0023", text);

    @import("screen_ops.zig").toggleAltScreen(s, true);
    feed(s, "status");
    s.selection.start(s.row, 0, .normal);
    s.selection.extend(s.row, s.cols);
    const place = note(s).?;
    place.restore(s);
    try testing.expect(s.selection.isActive());
    try s.resize(50, 5);
    try testing.expect(!s.selection.isActive());
}
