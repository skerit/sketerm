//! The document in miniature: what the strip at the editor's right edge
//! shows, kept so that an edit costs the lines it touches.
//!
//! Every line is a STRIP of `COLS` cells, a highlight kind each, read
//! once. `step` brings lines up to date a little at a time, `compose`
//! adds the strips up to one picture of the height there is. Nothing
//! here parses: colours are what the highlighter already knows, and a
//! line it does not know yet is shown in the text colour until it does.
//!
//! A document of more than `MAX_STRIPS` lines has a strip for every
//! second, third... line.
//!
//! GTK-free; `ui/editorminimap.zig` is the widget.

const std = @import("std");
const clock = @import("../util/clock.zig");
const Document = @import("document.zig").Document;
const syntax = @import("syntax.zig");
const tr = @import("transaction.zig");

/// Columns of text shown; the rest of a longer line is not.
pub const COLS: usize = 100;
const MAX_STRIPS: usize = 20_000;
/// More edits than this at once are not followed one by one.
const MAX_FOLLOWED: usize = 32;

/// The picture: changes at the left, the text, finds and problems at the
/// right.
pub const WIDTH: usize = TEXT_X + COLS + 2 + MARK_W;
const CHANGE_W: usize = 3;
const TEXT_X: usize = CHANGE_W + 2;
const MARK_X: usize = TEXT_X + COLS + 2;
const MARK_W: usize = 6;

/// 0 is blank, anything else a highlight kind plus one.
const Strip = [COLS]u8;
const KINDS = syntax.KIND_MASK + 2;

/// Bytes of text whose kinds are asked for in one go: a few milliseconds
/// for code, which is as long as a slice of work may take.
const KINDS_AT_ONCE: usize = 16 * 1024;

const State = enum(u8) {
    unknown,
    /// Its text is right and its colours are from before or missing.
    text,
    coloured,
};

/// Premultiplied 8-bit RGBA, as `GDK_MEMORY_R8G8B8A8_PREMULTIPLIED`.
pub const Pixel = [4]u8;

pub fn pixel(rgba: [4]f32, alpha: f32) Pixel {
    const a = std.math.clamp(rgba[3] * alpha, 0, 1);
    var out: Pixel = undefined;
    inline for (0..3) |i| out[i] = @intFromFloat(@round(std.math.clamp(rgba[i], 0, 1) * a * 255));
    out[3] = @intFromFloat(@round(a * 255));
    return out;
}

/// The colour of every cell value.
pub const Palette = [KINDS]Pixel;

/// Something to be found again in a long document. `to` is not included.
pub const Mark = struct {
    from: usize,
    to: usize,
    color: Pixel,
    /// At the left edge, where the editor has its change stripe too.
    change: bool = false,
};

pub const Map = struct {
    gpa: std.mem.Allocator,
    strips: std.ArrayList(Strip) = .empty,
    states: std.ArrayList(State) = .empty,
    /// Lines the strips stand for; 0 until `step` has seen the document.
    lines: usize = 0,
    /// Lines per strip.
    stride: usize = 1,
    /// No strip before these is behind on its text, on its colours.
    next_text: usize = 0,
    next_colour: usize = 0,
    /// A strip looks different since the last `compose`.
    changed: bool = false,
    /// Highlight kinds of the text from `kinds_at` on: asked for many
    /// lines at once, because every question costs a walk of the tree.
    kinds: std.ArrayList(u8) = .empty,
    kinds_at: usize = 0,

    pub fn init(gpa: std.mem.Allocator) Map {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Map) void {
        self.drop();
    }

    /// Forget the document, memory and all.
    pub fn drop(self: *Map) void {
        self.kinds.deinit(self.gpa);
        self.strips.deinit(self.gpa);
        self.states.deinit(self.gpa);
        self.* = .{ .gpa = self.gpa };
    }

    /// Everything has to be read again. What is there stays to be looked
    /// at until it is.
    pub fn restart(self: *Map) void {
        self.lines = 0;
    }

    fn begin(self: *Map, doc: *const Document) error{OutOfMemory}!void {
        const n = doc.rope.lineCount();
        const stride = std.math.divCeil(usize, n, MAX_STRIPS) catch 1;
        const count = std.math.divCeil(usize, n, stride) catch n;
        const had = if (stride == self.stride) @min(self.strips.items.len, count) else 0;
        try self.strips.ensureTotalCapacity(self.gpa, count);
        try self.states.ensureTotalCapacity(self.gpa, count);
        self.strips.items.len = count;
        self.states.items.len = count;
        @memset(self.strips.items[had..], @splat(0));
        @memset(self.states.items, .unknown);
        self.stride = stride;
        self.lines = n;
        self.next_text = 0;
        self.next_colour = 0;
        self.changed = true;
    }

    /// Called before `edits` change `doc`, like every edit observer.
    pub fn noteEdits(self: *Map, doc: *const Document, edits: []const tr.Edit) void {
        if (self.lines == 0) return;
        const single = self.stride == 1 and edits.len <= MAX_FOLLOWED;
        var i = edits.len;
        while (i > 0) {
            i -= 1;
            const e = edits[i];
            const line = doc.rope.newlinesBefore(e.offset);
            const removed = doc.rope.newlinesBefore(e.offset + e.deleted_len) - line;
            const added = std.mem.countScalar(u8, e.inserted, '\n');
            if (removed == 0 and added == 0) {
                self.touch(line / self.stride);
                continue;
            }
            if (!single) return self.restart();
            self.splice(line, removed, added) catch return self.restart();
        }
    }

    fn touch(self: *Map, at: usize) void {
        if (at >= self.states.items.len) return;
        self.states.items[at] = .unknown;
        self.next_text = @min(self.next_text, at);
        self.next_colour = @min(self.next_colour, at);
    }

    /// `removed` line ends after line `at` went and `added` came.
    fn splice(self: *Map, at: usize, removed: usize, added: usize) error{OutOfMemory}!void {
        const from = at + 1;
        const gone = @min(removed, self.strips.items.len - from);
        const keep = @min(gone, added);
        try self.strips.ensureUnusedCapacity(self.gpa, added);
        try self.states.ensureUnusedCapacity(self.gpa, added);
        if (added > keep) {
            @memset(self.strips.addManyAtAssumeCapacity(from + keep, added - keep), @splat(0));
            @memset(self.states.addManyAtAssumeCapacity(from + keep, added - keep), .unknown);
        } else if (gone > keep) {
            self.strips.replaceRangeAssumeCapacity(from + keep, gone - keep, &.{});
            self.states.replaceRangeAssumeCapacity(from + keep, gone - keep, &.{});
        }
        for (at..from + added) |i| self.touch(i);
        self.lines = self.lines - gone + added;
        self.changed = true;
    }

    /// The highlighter knows more than it did: every colour is looked up
    /// again, and shows as it was until then.
    pub fn recolour(self: *Map) void {
        for (self.states.items) |*s| {
            if (s.* == .coloured) s.* = .text;
        }
        self.next_colour = 0;
    }

    /// Bring strips up to date for about `budget_us`. Text first, in one
    /// go over the document, then colours, which cost more. Returns
    /// whether there is more to do.
    pub fn step(self: *Map, doc: *const Document, hl: ?*syntax.Highlighter, tab_width: usize, budget_us: i64) error{OutOfMemory}!bool {
        if (self.lines == 0 or self.lines != doc.rope.lineCount()) try self.begin(doc);
        const until = clock.nowUs() + budget_us;
        if (!self.pass(doc, null, tab_width, until)) return true;
        const h = hl orelse return false;
        if (h.isStale(doc)) return false;
        return !self.pass(doc, h, tab_width, until);
    }

    /// Whether every strip is as good as this pass makes it.
    fn pass(self: *Map, doc: *const Document, hl: ?*syntax.Highlighter, tab_width: usize, until: i64) bool {
        // Good for this slice only: the document changes between two.
        self.kinds.clearRetainingCapacity();
        const next = if (hl == null) &self.next_text else &self.next_colour;
        const want: State = if (hl == null) .text else .coloured;
        var read: usize = 0;
        while (next.* < self.states.items.len) : (next.* += 1) {
            if (@intFromEnum(self.states.items[next.*]) >= @intFromEnum(want)) continue;
            if (read % 32 == 31 and clock.nowUs() >= until) return false;
            read += 1;
            const strip = self.readLine(doc, hl, next.* * self.stride, tab_width);
            self.states.items[next.*] = want;
            if (std.mem.eql(u8, &strip, &self.strips.items[next.*])) continue;
            // A line whose colours come next shows the old ones till then.
            if (hl == null and sameText(&strip, &self.strips.items[next.*])) continue;
            self.strips.items[next.*] = strip;
            self.changed = true;
        }
        return true;
    }

    fn kindsOf(self: *Map, doc: *const Document, hl: *syntax.Highlighter, start: usize, len: usize) ?[]const u8 {
        if (start < self.kinds_at or start + len > self.kinds_at + self.kinds.items.len) {
            const n = @min(@max(len, KINDS_AT_ONCE), doc.rope.len() - start);
            self.kinds.resize(self.gpa, n) catch return null;
            self.kinds_at = start;
            hl.paintKinds(doc, start, self.kinds.items) catch {
                self.kinds.clearRetainingCapacity();
                return null;
            };
        }
        return self.kinds.items[start - self.kinds_at ..][0..len];
    }

    fn sameText(a: *const Strip, b: *const Strip) bool {
        for (a, b) |x, y| {
            if ((x == 0) != (y == 0)) return false;
        }
        return true;
    }

    fn readLine(self: *Map, doc: *const Document, hl: ?*syntax.Highlighter, line: usize, tab_width: usize) Strip {
        var strip: Strip = @splat(0);
        const start = doc.rope.lineToOffset(line);
        const end = if (line + 1 < doc.rope.lineCount()) doc.rope.lineToOffset(line + 1) - 1 else doc.rope.len();
        var text_buf: [COLS * 4]u8 = undefined;
        const n = @min(end - start, text_buf.len);
        var len: usize = 0;
        var it = doc.rope.iterateRange(start, start + n);
        while (it.next()) |chunk| {
            @memcpy(text_buf[len..][0..chunk.len], chunk);
            len += chunk.len;
        }
        const none: [COLS * 4]u8 = @splat(0);
        const kinds: []const u8 = if (hl) |h| self.kindsOf(doc, h, start, len) orelse &none else &none;

        var col: usize = 0;
        for (text_buf[0..len], kinds[0..len]) |b, kind| {
            if (col >= COLS) break;
            // The later bytes of a letter are part of its cell.
            if (b & 0xc0 == 0x80) continue;
            switch (b) {
                '\t' => col += tab_width - col % tab_width,
                ' ', '\r' => col += 1,
                else => {
                    strip[col] = (kind & syntax.KIND_MASK) + 1;
                    col += 1;
                },
            }
        }
        return strip;
    }

    /// Rows a picture `height` pixels high has: all of them, or as many
    /// as the lines fill at `line_px` each.
    pub fn rowsFor(self: *const Map, height: usize, line_px: usize) usize {
        return @min(height, self.lines * line_px);
    }

    /// Draw the strips into `out`, `rows` rows of `WIDTH` pixels.
    pub fn compose(self: *Map, out: []Pixel, rows: usize, palette: *const Palette) void {
        std.debug.assert(out.len == rows * WIDTH);
        @memset(out, .{ 0, 0, 0, 0 });
        self.changed = false;
        const n = self.strips.items.len;
        if (n == 0 or rows == 0) return;
        for (0..rows) |r| {
            const line = out[r * WIDTH + TEXT_X ..][0..COLS];
            const a = r * n / rows;
            if (n <= rows) {
                // Room for the space between two lines: the last third.
                const within = (r * n % rows) * 3 / rows;
                if (within == 2) continue;
                for (line, &self.strips.items[a]) |*px, cell| px.* = palette[cell];
                continue;
            }
            const b = @max(a + 1, (r + 1) * n / rows);
            // Odd, or a text with a blank line after every line would be
            // all text or all blank.
            const skip = (std.math.divCeil(usize, b - a, 64) catch 1) | 1;
            var sum: [COLS][4]u16 = @splat(@splat(0));
            var count: u16 = 0;
            var i = a;
            while (i < b) : (i += skip) {
                for (&sum, &self.strips.items[i]) |*s, cell| {
                    const p = palette[cell];
                    inline for (0..4) |ch| s[ch] += p[ch];
                }
                count += 1;
            }
            for (line, &sum) |*px, s| {
                inline for (0..4) |ch| px[ch] = @intCast(s[ch] / count);
            }
        }
    }

    pub fn rowOfLine(self: *const Map, line: usize, rows: usize) usize {
        return if (self.lines == 0) 0 else @min(line * rows / self.lines, rows);
    }
};

/// Draw `marks` over a composed picture, each at least `min_rows` high so
/// that one line of ten thousand can be seen.
pub fn paintMarks(map: *const Map, out: []Pixel, rows: usize, marks: []const Mark, min_rows: usize) void {
    if (rows == 0) return;
    for (marks) |m| {
        var from = map.rowOfLine(m.from, rows);
        const to = @min(rows, @max(map.rowOfLine(m.to, rows), from + min_rows));
        if (to - from < min_rows) from = to -| min_rows;
        const x: usize = if (m.change) 0 else MARK_X;
        const w: usize = if (m.change) CHANGE_W else MARK_W;
        for (from..to) |r| @memset(out[r * WIDTH + x ..][0..w], m.color);
    }
}

// ---- tests -----------------------------------------------------------

const t = std.testing;

const plain: Palette = blk: {
    var p: Palette = @splat(.{ 200, 100, 50, 255 });
    p[0] = .{ 0, 0, 0, 0 };
    break :blk p;
};

fn finish(map: *Map, doc: *const Document) !void {
    while (try map.step(doc, null, 4, 1_000_000)) {}
}

fn textOf(map: *const Map, line: usize) [COLS]u8 {
    var out: [COLS]u8 = undefined;
    for (&out, map.strips.items[line]) |*o, cell| o.* = if (cell == 0) '.' else 'x';
    return out;
}

/// An edited map says the same as one made from the edited document.
fn expectLikeNew(map: *Map, doc: *const Document) !void {
    try finish(map, doc);
    var fresh = Map.init(t.allocator);
    defer fresh.deinit();
    try finish(&fresh, doc);
    try t.expectEqual(fresh.lines, map.lines);
    try t.expectEqual(fresh.strips.items.len, map.strips.items.len);
    for (fresh.strips.items, map.strips.items) |*a, *b| try t.expect(Map.sameText(a, b));
}

test "minimap: a strip has a cell per letter, tabs and all" {
    var doc = try Document.initFromBytes(t.allocator, "ab c\n\tx\n\u{e9}t\u{e9}\n");
    defer doc.deinit();
    var map = Map.init(t.allocator);
    defer map.deinit();
    try finish(&map, &doc);
    try t.expectEqual(@as(usize, 4), map.lines);
    try t.expectEqualStrings("xx.x..", textOf(&map, 0)[0..6]);
    try t.expectEqualStrings("....x.", textOf(&map, 1)[0..6]);
    try t.expectEqualStrings("xxx...", textOf(&map, 2)[0..6]);
}

const Follower = struct {
    map: *Map,

    fn before(ctx: *anyopaque, doc: *const Document, edits: []const tr.Edit) void {
        const self: *Follower = @ptrCast(@alignCast(ctx));
        self.map.noteEdits(doc, edits);
    }
};

test "minimap: following edits ends where reading anew does" {
    var doc = try Document.initFromBytes(t.allocator, "one\ntwo two\n\nfour\nfive five five\nsix");
    defer doc.deinit();
    var map = Map.init(t.allocator);
    defer map.deinit();
    try finish(&map, &doc);
    var follower = Follower{ .map = &map };
    doc.addObserver(.{ .ctx = @ptrCast(&follower), .before_apply = Follower.before });

    var prng = std.Random.DefaultPrng.init(7);
    const rand = prng.random();
    const pieces = [_][]const u8{ "", "x", "a b\n", "\n\n", "long words here\nand here", "\n" };
    for (0..200) |_| {
        var tx = tr.Transaction.init(doc.revision);
        defer tx.deinit(t.allocator);
        const len = doc.rope.len();
        const a = rand.uintAtMost(usize, len);
        const del = rand.uintAtMost(usize, @min(12, len - a));
        try tx.addReplace(t.allocator, a, del, pieces[rand.uintLessThan(usize, pieces.len)]);
        // A second one further on, as with two carets.
        if (a + del + 3 < len) try tx.addReplace(t.allocator, a + del + 2, 1, pieces[rand.uintLessThan(usize, pieces.len)]);
        _ = try doc.applyTransaction(&tx);
        try expectLikeNew(&map, &doc);
    }
}

test "minimap: a tall document is squeezed, a short one is not stretched" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(t.allocator);
    for (0..1000) |i| try text.appendSlice(t.allocator, if (i % 2 == 0) "xxxx\n" else "\n");
    var doc = try Document.initFromBytes(t.allocator, text.items);
    defer doc.deinit();
    var map = Map.init(t.allocator);
    defer map.deinit();
    try finish(&map, &doc);
    try t.expectEqual(@as(usize, 100), map.rowsFor(100, 3));
    var small: [100 * WIDTH]Pixel = undefined;
    map.compose(&small, 100, &plain);
    // Half of the lines are blank: half as strong.
    const px = small[50 * WIDTH + TEXT_X];
    try t.expect(px[3] > 100 and px[3] < 156);
    try t.expectEqual(@as(u8, 0), small[50 * WIDTH + TEXT_X + 10][3]);

    const marks = [_]Mark{
        .{ .from = 1000, .to = 1001, .color = .{ 1, 2, 3, 255 } },
        .{ .from = 0, .to = 500, .color = .{ 9, 9, 9, 255 }, .change = true },
    };
    paintMarks(&map, &small, 100, &marks, 3);
    try t.expectEqual(Pixel{ 1, 2, 3, 255 }, small[97 * WIDTH + MARK_X]);
    try t.expectEqual(@as(u8, 0), small[90 * WIDTH + MARK_X][3]);
    try t.expectEqual(Pixel{ 9, 9, 9, 255 }, small[40 * WIDTH]);
    try t.expectEqual(@as(u8, 0), small[60 * WIDTH][3]);

    var short = try Document.initFromBytes(t.allocator, "x\nx");
    defer short.deinit();
    map.restart();
    try finish(&map, &short);
    try t.expectEqual(@as(usize, 6), map.rowsFor(100, 3));
}

test "minimap: a huge document has a strip for some of its lines" {
    const text = try t.allocator.alloc(u8, MAX_STRIPS * 5);
    defer t.allocator.free(text);
    @memset(text, '\n');
    var doc = try Document.initFromBytes(t.allocator, text);
    defer doc.deinit();
    var map = Map.init(t.allocator);
    defer map.deinit();
    try finish(&map, &doc);
    try t.expect(map.stride > 1 and map.strips.items.len <= MAX_STRIPS);
    try t.expectEqual(doc.rope.lineCount(), map.lines);
}

test "minimap: a failed allocation leaves a map that still works" {
    const testalloc = @import("../util/testalloc.zig");
    var doc = try Document.initFromBytes(t.allocator, "a\nb\nc\n");
    defer doc.deinit();
    try t.checkAllAllocationFailures(testalloc.no_resize, struct {
        fn run(gpa: std.mem.Allocator, d: *const Document) !void {
            var map = Map.init(gpa);
            defer map.deinit();
            _ = try map.step(d, null, 4, 1_000_000);
        }
    }.run, .{&doc});
}
