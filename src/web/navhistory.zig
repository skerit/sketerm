//! Where a page has been and can go back to, kept beside the engine: CEF can
//! list its own back and forward entries and not take any, so a page that is
//! loaded again (a reopened tab, a page that was discarded, a new helper) has
//! none of them. A `Book` is what lies before the engine's first entry and
//! after its last one.
//!
//! std only: the helper keeps a book per view (`cefhost/pasthost.zig`), and the
//! GUI keeps the whole list for its session file.

const std = @import("std");

pub const Visit = struct {
    url: []const u8 = "",
    title: []const u8 = "",
};

/// A list, and the place in it that is on show.
pub const List = struct {
    visits: []const Visit = &.{},
    at: usize = 0,

    pub fn current(self: List) ?Visit {
        return if (self.at < self.visits.len) self.visits[self.at] else null;
    }
};

/// What is kept around the page on show. The engine itself keeps 50.
pub const MAX_BACK: usize = 25;
pub const MAX_FORWARD: usize = 10;
/// A longer address holds data, not a place.
pub const MAX_URL: usize = 4096;
pub const MAX_TITLE: usize = 256;

/// The part of `list` that is kept, in `arena`. An address nobody can go back
/// to is left out, and so is a second one in a row.
pub fn cut(arena: std.mem.Allocator, list: List) !List {
    var out: std.ArrayList(Visit) = .empty;
    var at: usize = 0;
    const first = list.at -| MAX_BACK;
    const end = @min(list.visits.len, list.at +| MAX_FORWARD +| 1);
    for (list.visits[first..end], first..) |v, i| {
        const here = i == list.at;
        if (!here and !worth(v.url)) continue;
        if (out.items.len != 0 and std.mem.eql(u8, out.items[out.items.len - 1].url, v.url)) {
            if (here) at = out.items.len - 1;
            continue;
        }
        if (here) at = out.items.len;
        try out.append(arena, .{ .url = if (v.url.len <= MAX_URL) v.url else "", .title = short(v.title) });
    }
    return .{ .visits = out.items, .at = at };
}

fn worth(url: []const u8) bool {
    return url.len != 0 and url.len <= MAX_URL and !std.mem.startsWith(u8, url, "about:") and !std.mem.startsWith(u8, url, "chrome-error:");
}

fn short(title: []const u8) []const u8 {
    if (title.len <= MAX_TITLE) return title;
    var n = MAX_TITLE;
    while (n > 0 and title[n] & 0xc0 == 0x80) n -= 1;
    return title[0..n];
}

/// A `List` that owns its text.
pub const Owned = struct {
    arena: ?std.heap.ArenaAllocator = null,
    list: List = .{},

    pub fn set(self: *Owned, gpa: std.mem.Allocator, list: List) !void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const visits = try a.alloc(Visit, list.visits.len);
        for (visits, list.visits) |*to, v| to.* = .{ .url = try a.dupe(u8, v.url), .title = try a.dupe(u8, v.title) };
        self.deinit();
        self.* = .{ .arena = arena, .list = .{ .visits = visits, .at = @min(list.at, visits.len -| 1) } };
    }

    pub fn deinit(self: *Owned) void {
        if (self.arena) |arena| arena.deinit();
        self.* = .{};
    }

    pub fn same(self: *const Owned, list: List) bool {
        if (self.list.at != list.at or self.list.visits.len != list.visits.len) return false;
        for (self.list.visits, list.visits) |a, b| if (!std.mem.eql(u8, a.url, b.url) or !std.mem.eql(u8, a.title, b.title)) return false;
        return true;
    }
};

pub const Book = struct {
    /// A list the engine's own entries stand in the place of: those before
    /// `at` are older than all of them, those after it newer.
    kept: Owned = .{},

    pub fn deinit(self: *Book) void {
        self.kept.deinit();
    }

    pub fn older(self: *const Book) []const Visit {
        return self.kept.list.visits[0..self.kept.list.at];
    }

    pub fn newer(self: *const Book) []const Visit {
        const l = self.kept.list;
        return if (l.at + 1 < l.visits.len) l.visits[l.at + 1 ..] else &.{};
    }

    /// Everything, with the engine's entries in their place.
    pub fn whole(self: *const Book, arena: std.mem.Allocator, engine: List) !List {
        const middle: List = if (engine.visits.len != 0) engine else if (self.kept.list.current()) |*v| .{ .visits = v[0..1] } else return .{};
        const all = try std.mem.concat(arena, Visit, &.{ self.older(), middle.visits, self.newer() });
        return .{ .visits = all, .at = self.older().len + middle.at };
    }

    /// The engine has one entry now, which stands for `list.at`.
    pub fn take(self: *Book, gpa: std.mem.Allocator, list: List) !void {
        try self.kept.set(gpa, list);
    }

    /// The page went somewhere new, so there is no forward any more.
    pub fn dropNewer(self: *Book) void {
        self.kept.list.visits.len = @min(self.kept.list.visits.len, self.kept.list.at + 1);
    }
};

const t = std.testing;

fn expectUrls(want: []const u8, list: List) !void {
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    for (list.visits, 0..) |v, i| w.print("{s}{s}", .{ if (i == list.at) "*" else "", v.url }) catch return error.TooLong;
    try t.expectEqualStrings(want, w.buffered());
}

test "navhistory: the engine's entries stand in the middle of the kept ones" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var book: Book = .{};
    defer book.deinit();
    try expectUrls("", try book.whole(a, .{}));
    const list = [_]Visit{ .{ .url = "a" }, .{ .url = "b" }, .{ .url = "c" }, .{ .url = "d" } };
    try book.take(t.allocator, .{ .visits = &list, .at = 1 });
    // Nothing is loaded yet, then the page is, then one more.
    try expectUrls("a*bcd", try book.whole(a, .{}));
    try expectUrls("a*Bcd", try book.whole(a, .{ .visits = &.{.{ .url = "B" }} }));
    book.dropNewer();
    const engine: List = .{ .visits = &.{ .{ .url = "b" }, .{ .url = "x" } }, .at = 1 };
    try expectUrls("ab*x", try book.whole(a, engine));
    // One back beyond the engine's first.
    var all = try book.whole(a, .{ .visits = engine.visits, .at = 0 });
    all.at -= 1;
    try book.take(t.allocator, all);
    try expectUrls("*abx", try book.whole(a, .{ .visits = &.{.{ .url = "a" }} }));
}

test "navhistory: what is kept is short, and only places" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try expectUrls("a*bc", try cut(a, .{ .visits = &.{ .{ .url = "about:blank" }, .{ .url = "a" }, .{ .url = "a" }, .{ .url = "b" }, .{ .url = "" }, .{ .url = "c" } }, .at = 3 }));
    try expectUrls("*ab", try cut(a, .{ .visits = &.{ .{ .url = "a" }, .{ .url = "a" }, .{ .url = "b" } }, .at = 1 }));
    // A blank page on show stays: it is where the others are around.
    try expectUrls("a*about:blank", try cut(a, .{ .visits = &.{ .{ .url = "a" }, .{ .url = "about:blank" } }, .at = 1 }));
    var many: [100]Visit = @splat(.{});
    for (&many, 0..) |*v, i| v.url = try std.fmt.allocPrint(a, "{d}", .{i});
    const kept = try cut(a, .{ .visits = &many, .at = 50 });
    try t.expectEqual(MAX_BACK + 1 + MAX_FORWARD, kept.visits.len);
    try t.expectEqualStrings("50", kept.current().?.url);
    const long = "x" ++ &@as([MAX_TITLE - 2:0]u8, @splat('y')) ++ "\u{e9}";
    try t.expectEqual(MAX_TITLE - 1, short(long).len);
}

test "navhistory: an owned list knows itself and survives a failed copy" {
    var own: Owned = .{};
    defer own.deinit();
    const list: List = .{ .visits = &.{ .{ .url = "a", .title = "A" }, .{ .url = "b" } }, .at = 7 };
    try own.set(t.allocator, list);
    try t.expectEqual(@as(usize, 1), own.list.at);
    try t.expect(own.same(own.list) and !own.same(list));
    var failing = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, own.set(failing.allocator(), .{ .visits = &.{.{ .url = "z" }} }));
    try t.expectEqualStrings("b", own.list.visits[1].url);
}
