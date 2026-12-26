//! Shared test harness for conformance tests ported from
//! kitty/kitty_tests/*.py and wezterm/term/src/test/*.rs. Wraps a
//! Screen + Parser, captures any PTY-write bytes the screen emits
//! via its sink, exposes feed/line/wtc accessors.
//!
//! Assertion style: build a screen of known size, feed bytes, assert
//! on observable Screen state (cell rune, cursor row/col, captured
//! response sequences). Mirrors Kitty's `parse_bytes_dump` pattern.

const std = @import("std");
const cell_mod = @import("../grid/cell.zig");
const Parser = @import("vt.zig").Parser;
const Event = @import("event.zig").Event;
pub const Screen = @import("../grid/screen.zig").Screen;
const Pool = @import("../grid/style_pool.zig").Pool;

/// The last image event the screen emitted, plus the animation ticks.
/// Filled in by `arm`, for the image-pipeline tests.
pub const ImageCapture = struct {
    fired: bool = false,
    width: u32 = 0,
    height: u32 = 0,
    /// Owned by the Harness.
    rgba: ?[]u8 = null,
    image_id: u32 = 0,
    placement_id: u32 = 0,
    z_index: i32 = 0,
    anchor_id: u64 = 0,
    cells_wide: u32 = 0,
    cells_high: u32 = 0,
    animation_changes: usize = 0,
};

pub const Harness = struct {
    /// Heap-allocated. Screen.pool is a borrowed pointer; storing
    /// Pool by value here would have its address change when Harness
    /// is moved out of init() into the caller's frame, leaving
    /// `screen.pool` dangling. Manifested as a SIGSEGV on
    /// `Pool.get` in ReleaseFast (where the previous stack frame's
    /// memory got reused with different content). Heap pointer
    /// keeps it stable.
    pool: *Pool,
    screen: *Screen,
    parser: Parser,
    allocator: std.mem.Allocator,
    /// Captured response bytes (e.g. DSR replies, DA1 reply).
    wtc: std.ArrayList(u8) = .empty,
    /// What the screen told its window otherwise (titles, notifications,
    /// progress, the working directory ...), one line per call.
    calls: std.ArrayList(u8) = .empty,
    /// Captured OSC 52 clipboard writes.
    clipboard: std.ArrayList(u8) = .empty,
    /// Most recent image event.
    image: ImageCapture = .{},

    /// A harness on the heap with its sink connected, over the testing
    /// allocator: what a test normally wants. `close` frees it.
    pub fn open(cols: u16, rows: u16) !*Harness {
        const self = try std.testing.allocator.create(Harness);
        errdefer std.testing.allocator.destroy(self);
        self.* = try Harness.init(std.testing.allocator, cols, rows);
        self.arm();
        return self;
    }

    pub fn close(self: *Harness) void {
        self.deinit();
        std.testing.allocator.destroy(self);
    }

    pub fn init(a: std.mem.Allocator, cols: u16, rows: u16) !Harness {
        const pool_ptr = try a.create(Pool);
        errdefer a.destroy(pool_ptr);
        pool_ptr.* = try Pool.init(a);
        errdefer pool_ptr.deinit();
        const screen = try Screen.init(a, pool_ptr, cols, rows);
        errdefer screen.deinit();
        return .{
            .pool = pool_ptr,
            .screen = screen,
            .parser = Parser.init(a),
            .allocator = a,
        };
    }

    pub fn deinit(self: *Harness) void {
        self.wtc.deinit(self.allocator);
        self.clipboard.deinit(self.allocator);
        if (self.image.rgba) |b| self.allocator.free(b);
        self.calls.deinit(self.allocator);
        self.screen.deinit();
        self.pool.deinit();
        self.allocator.destroy(self.pool);
        self.parser.deinit();
    }

    fn captureWriteBytes(ctx: ?*anyopaque, bytes: []const u8) void {
        const self: *Harness = @ptrCast(@alignCast(ctx.?));
        self.wtc.appendSlice(self.allocator, bytes) catch {};
    }

    fn call(ctx: ?*anyopaque, comptime fmt: []const u8, args: anytype) void {
        const self: *Harness = @ptrCast(@alignCast(ctx.?));
        if (self.calls.items.len > 0) self.calls.append(self.allocator, '\n') catch {};
        self.calls.print(self.allocator, fmt, args) catch {};
    }

    fn callTitle(ctx: ?*anyopaque, title: []const u8) void {
        call(ctx, "title {s}", .{title});
    }

    fn callBell(ctx: ?*anyopaque) void {
        call(ctx, "bell", .{});
    }

    fn callPointer(ctx: ?*anyopaque, name: []const u8) void {
        call(ctx, "pointer {s}", .{name});
    }

    fn callTextCleared(ctx: ?*anyopaque) void {
        call(ctx, "text cleared", .{});
    }

    fn callCwd(ctx: ?*anyopaque, path: []const u8) void {
        call(ctx, "cwd {s}", .{path});
    }

    fn callProfile(ctx: ?*anyopaque, name: []const u8) void {
        call(ctx, "profile {s}", .{name});
    }

    fn callProgress(ctx: ?*anyopaque, state: u8, percent: u8) void {
        call(ctx, "progress {d} {d}%", .{ state, percent });
    }

    fn callDecanm(ctx: ?*anyopaque, ansi: bool) void {
        call(ctx, "decanm {}", .{ansi});
    }

    fn callClipboardGet(ctx: ?*anyopaque, selection: u8) void {
        call(ctx, "clipboard get {c}", .{selection});
    }

    fn callCmdStart(ctx: ?*anyopaque) void {
        call(ctx, "command start", .{});
    }

    fn callCmdEnd(ctx: ?*anyopaque, exit: i32) void {
        call(ctx, "command end {d}", .{exit});
    }

    /// Only the fields that say something: `notify title=Hello urgency=2`.
    fn callNotify(ctx: ?*anyopaque, ev: Screen.NotificationEvent) void {
        const self: *Harness = @ptrCast(@alignCast(ctx.?));
        call(ctx, "notify", .{});
        inline for (.{ "id", "title", "body", "icon_name", "icon_data", "buttons_raw" }) |field| {
            const value = @field(ev, field);
            if (value.len > 0) self.calls.print(self.allocator, " {s}={s}", .{ field, value }) catch {};
        }
        if (ev.urgency) |urgency| self.calls.print(self.allocator, " urgency={d}", .{urgency}) catch {};
        if (ev.occasion != .always) self.calls.print(self.allocator, " {t}", .{ev.occasion}) catch {};
        if (ev.want_report) self.calls.appendSlice(self.allocator, " want_report") catch {};
        if (!ev.want_focus) self.calls.appendSlice(self.allocator, " !want_focus") catch {};
        if (ev.close) self.calls.appendSlice(self.allocator, " close") catch {};
    }

    fn captureClipboard(ctx: ?*anyopaque, text: []const u8) void {
        const self: *Harness = @ptrCast(@alignCast(ctx.?));
        self.clipboard.appendSlice(self.allocator, text) catch {};
    }

    fn captureImage(ctx: ?*anyopaque, ev: Screen.ImageEvent) void {
        const self: *Harness = @ptrCast(@alignCast(ctx.?));
        self.image.fired = true;
        self.image.width = ev.width;
        self.image.height = ev.height;
        self.image.image_id = ev.image_id;
        self.image.placement_id = ev.placement_id;
        self.image.z_index = ev.z_index;
        self.image.anchor_id = ev.anchor_id;
        self.image.cells_wide = ev.cells_wide;
        self.image.cells_high = ev.cells_high;
        if (self.image.rgba) |b| self.allocator.free(b);
        self.image.rgba = self.allocator.dupe(u8, ev.rgba) catch null;
    }

    fn captureImageAnimation(ctx: ?*anyopaque) void {
        const self: *Harness = @ptrCast(@alignCast(ctx.?));
        self.image.animation_changes += 1;
    }

    pub fn arm(self: *Harness) void {
        self.screen.sink = .{
            .ctx = @ptrCast(self),
            .on_write_pty = captureWriteBytes,
            .on_title = callTitle,
            .on_clipboard_set = captureClipboard,
            .on_image = captureImage,
            .on_image_animation = captureImageAnimation,
            .on_bell = callBell,
            .on_pointer_shape = callPointer,
            .on_cwd = callCwd,
            .on_text_cleared = callTextCleared,
            .on_set_profile = callProfile,
            .on_progress = callProgress,
            .on_decanm = callDecanm,
            .on_clipboard_get = callClipboardGet,
            .on_cmd_start = callCmdStart,
            .on_cmd_end = callCmdEnd,
            .on_notification = callNotify,
        };
    }

    fn emit(user: ?*anyopaque, ev: Event) void {
        const self: *Harness = @ptrCast(@alignCast(user.?));
        var mut = ev;
        self.screen.apply(ev);
        mut.deinit(self.allocator);
    }

    pub fn feed(self: *Harness, bytes: []const u8) void {
        self.parser.advance(bytes, emit, @ptrCast(self));
    }

    /// Assert a row's trimmed UTF-8 contents.
    ///
    /// The three-line allocate/free/compare dance this replaces was
    /// written out ~50 times across the conformance suites, often
    /// inside a block that existed only to scope the `defer`.
    pub fn expectLine(self: *Harness, row: u16, expected: []const u8) !void {
        const got = try self.line(self.allocator, row);
        defer self.allocator.free(got);
        try std.testing.expectEqualStrings(expected, got);
    }

    /// Assert the whole screen, a line per row: a cell that is empty (rune
    /// 0, unlike a printed space) shows as `·`, the second column of a wide
    /// character as `«`, combining marks follow their base. Empty cells at
    /// the end of a row and empty rows at the end are left out.
    pub fn expectScreen(self: *Harness, expected: []const u8) !void {
        try self.expectWidePairsWellFormed();
        const a = self.allocator;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        for (0..self.screen.rows) |row| {
            if (row > 0) try out.append(a, '\n');
            var end = out.items.len;
            for (self.screen.line(@intCast(row)).cells, 0..) |cell, col| {
                const marks = self.screen.clusterAt(@intCast(row), @intCast(col));
                const wide_cont = cell.flags & cell_mod.FLAG_WIDE_CONT != 0;
                const shown: u21 = if (wide_cont) '«' else if (cell.rune == 0) '·' else @intCast(cell.rune);
                try out.print(a, "{u}", .{shown});
                for (marks) |mark| try out.print(a, "{u}", .{@as(u21, @intCast(mark))});
                if (wide_cont or cell.rune != 0 or marks.len > 0) end = out.items.len;
            }
            out.shrinkRetainingCapacity(end);
        }
        try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, out.items, "\n"));
    }

    /// Assert what the screen wrote to the PTY since the last call.
    pub fn expectReply(self: *Harness, expected: []const u8) !void {
        defer self.wtc.clearRetainingCapacity();
        try std.testing.expectEqualStrings(expected, self.wtc.items);
    }

    /// Assert the lines `calls` gathered since the last call.
    pub fn expectCalls(self: *Harness, expected: []const u8) !void {
        defer self.calls.clearRetainingCapacity();
        try std.testing.expectEqualStrings(expected, self.calls.items);
    }

    /// Feed an OSC 52 clipboard write carrying `raw`, base64-encoded here.
    pub fn feedOsc52(self: *Harness, raw: []const u8) !void {
        const enc = std.base64.standard.Encoder;
        const buf = try self.allocator.alloc(u8, enc.calcSize(raw.len));
        defer self.allocator.free(buf);
        const seq = try std.fmt.allocPrint(self.allocator, "\x1b]52;c;{s}\x07", .{enc.encode(buf, raw)});
        defer self.allocator.free(seq);
        self.feed(seq);
    }

    /// Start a normal selection at one cell and extend it to another.
    pub fn select(self: *Harness, from_row: u16, from_col: u16, to_row: u16, to_col: u16) void {
        self.screen.selection.start(from_row, from_col, .normal);
        self.screen.selection.extend(to_row, to_col);
    }

    /// Assert the text the current selection extracts to.
    pub fn expectSelection(self: *Harness, expected: []const u8) !void {
        const out = try self.screen.extractSelection(self.allocator);
        defer self.allocator.free(out);
        try std.testing.expectEqualStrings(expected, out);
    }

    /// Assert the cursor's row and column together.
    pub fn expectCursor(self: *Harness, row: u16, col: u16) !void {
        try std.testing.expectEqual(row, self.screen.row);
        try std.testing.expectEqual(col, self.screen.col);
    }

    /// Assert the wide-pair invariant over every cell of the screen:
    /// a FLAG_WIDE_LEFT cell always has a FLAG_WIDE_CONT neighbour to
    /// its right and vice versa. A half-pair is a ghost cell to the
    /// renderer and reflows wrong; a 1-column screen used to mint one
    /// on every wide glyph.
    pub fn expectWidePairsWellFormed(self: *Harness) !void {
        const cols = self.screen.cols;
        var row: u16 = 0;
        while (row < self.screen.rows) : (row += 1) {
            const cells = self.screen.line(row).cells;
            var col: u16 = 0;
            while (col < cols) : (col += 1) {
                const f = cells[col].flags;
                if (f & cell_mod.FLAG_WIDE_LEFT != 0) {
                    if (col + 1 >= cols) return error.WideLeftWithoutContinuation;
                    if (cells[col + 1].flags & cell_mod.FLAG_WIDE_CONT == 0)
                        return error.WideLeftWithoutContinuation;
                }
                if (f & cell_mod.FLAG_WIDE_CONT != 0) {
                    if (col == 0) return error.WideContWithoutLead;
                    if (cells[col - 1].flags & cell_mod.FLAG_WIDE_LEFT == 0)
                        return error.WideContWithoutLead;
                }
            }
        }
    }

    /// UTF-8 encoded row contents, with trailing blanks trimmed.
    /// Caller frees.
    pub fn line(self: *Harness, allocator: std.mem.Allocator, row: u16) ![]u8 {
        const cells = self.screen.line(row).cells;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        var hi: usize = cells.len;
        while (hi > 0 and (cells[hi - 1].rune == 0 or cells[hi - 1].rune == ' ')) hi -= 1;
        for (cells[0..hi]) |cell| {
            if (cell.flags & cell_mod.FLAG_WIDE_CONT != 0) continue; // wide-cont
            const cp = if (cell.rune == 0) ' ' else cell.rune;
            if (cp < 0x80) {
                try out.append(allocator, @intCast(cp));
            } else {
                var ub: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(@intCast(cp), &ub) catch continue;
                try out.appendSlice(allocator, ub[0..n]);
            }
        }
        return try out.toOwnedSlice(allocator);
    }
};

/// Each `bytes` into a screen of its own, then all of that screen (see
/// `Harness.expectScreen`) and the cursor's row and column.
pub fn expectCases(cols: u16, rows: u16, cases: []const struct { []const u8, []const u8, [2]u16 }) !void {
    for (cases) |case| {
        const bytes, const screen, const cursor = case;
        errdefer std.debug.print("after \"{f}\"\n", .{std.ascii.hexEscape(bytes, .lower)});
        const h = try Harness.open(cols, rows);
        defer h.close();
        h.feed(bytes);
        try h.expectScreen(screen);
        try h.expectCursor(cursor[0], cursor[1]);
    }
}

/// Bytes into ONE screen, and the cursor's row and column after each step.
pub fn expectCursorPath(cols: u16, rows: u16, steps: []const struct { []const u8, [2]u16 }) !void {
    const h = try Harness.open(cols, rows);
    defer h.close();
    for (steps) |step| {
        const bytes, const cursor = step;
        errdefer std.debug.print("after \"{f}\"\n", .{std.ascii.hexEscape(bytes, .lower)});
        h.feed(bytes);
        try h.expectCursor(cursor[0], cursor[1]);
    }
}
