//! The OSC 8 link targets of one Screen, by the id its cells carry.
//!
//! A cell has room for an 11-bit id, so ids run out: `ls --hyperlink` in a
//! large folder opens a link per file. An id is therefore never given to a
//! second target while a cell still names it. `recycle` takes ids back:
//! those no text uses any more, then those of the OLDEST text, whose cells
//! lose their link. Text without a link is a small loss, text that opens
//! somebody else's target is not.

const std = @import("std");
const cell_mod = @import("cell.zig");
const Cell = cell_mod.Cell;
const Line = @import("line.zig").Line;
const Screen = @import("screen.zig").Screen;

pub const Id = cell_mod.LinkId;

/// Ids run from 1 to this; 0 is "no link".
pub const MAX_LINKS: usize = std.math.maxInt(Id);
/// Longest target kept, in bytes.
pub const URI_CAP: usize = 8 * 1024;
/// Most bytes all targets of a screen may hold; a snapshot carries them.
pub const BYTES_CAP: usize = 2 * 1024 * 1024;
/// What `recycle` leaves in use at most, so its walk over the scrollback
/// pays for many new links.
const KEEP_LINKS: usize = MAX_LINKS / 2;
const KEEP_BYTES: usize = BYTES_CAP / 2;

pub const Entry = struct {
    uri: []u8,
    /// `keyOf` of the opening, so a repeated link reuses its id. 0 = not
    /// known (restored from a snapshot, which has no `id=`).
    key: u64 = 0,
};

pub const Table = struct {
    allocator: std.mem.Allocator,
    entries: std.AutoHashMapUnmanaged(Id, Entry) = .empty,
    by_key: std.AutoHashMapUnmanaged(u64, Id) = .empty,
    bytes: usize = 0,
    /// Where the search for a free id starts.
    next: Id = 1,
    /// Counts `recycle` runs: an id seen before one may name another
    /// target after it.
    generation: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) Table {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Table) void {
        self.clear();
        self.entries.deinit(self.allocator);
        self.by_key.deinit(self.allocator);
    }

    /// Drop every target. The caller blanked the cells that name them.
    pub fn clear(self: *Table) void {
        var it = self.entries.valueIterator();
        while (it.next()) |entry| self.allocator.free(entry.uri);
        self.entries.clearRetainingCapacity();
        self.by_key.clearRetainingCapacity();
        self.bytes = 0;
    }

    pub fn count(self: *const Table) usize {
        return self.entries.count();
    }

    pub fn contains(self: *const Table, id: Id) bool {
        return self.entries.contains(id);
    }

    pub fn get(self: *const Table, id: Id) ?[]const u8 {
        return if (self.entries.get(id)) |entry| entry.uri else null;
    }

    /// The id an earlier opening of the same link got.
    pub fn find(self: *const Table, key: u64, uri: []const u8) ?Id {
        const id = self.by_key.get(key) orelse return null;
        const known = self.get(id) orelse return null;
        return if (std.mem.eql(u8, known, uri)) id else null;
    }

    pub fn hasRoom(self: *const Table, uri: []const u8) bool {
        return self.count() < MAX_LINKS and self.bytes + uri.len <= BYTES_CAP;
    }

    /// Store a copy of `uri` under a free id; the caller made sure of `hasRoom`.
    pub fn add(self: *Table, key: u64, uri: []const u8) !Id {
        std.debug.assert(self.count() < MAX_LINKS);
        var id = self.next;
        while (id == 0 or self.contains(id)) id +%= 1;
        try self.by_key.put(self.allocator, key, id);
        errdefer _ = self.by_key.remove(key);
        try self.restore(id, uri);
        self.entries.getPtr(id).?.key = key;
        self.next = id +% 1;
        return id;
    }

    /// Store a copy of `uri` under the free, non-zero `id` a snapshot names.
    pub fn restore(self: *Table, id: Id, uri: []const u8) !void {
        std.debug.assert(id != 0 and !self.contains(id));
        const owned = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(owned);
        try self.entries.put(self.allocator, id, .{ .uri = owned });
        self.bytes += owned.len;
    }

    fn remove(self: *Table, id: Id) void {
        const entry = (self.entries.fetchRemove(id) orelse return).value;
        // Another opening with a colliding key may own the slot by now.
        if (entry.key != 0 and self.by_key.get(entry.key) == id) _ = self.by_key.remove(entry.key);
        self.bytes -= entry.uri.len;
        self.allocator.free(entry.uri);
    }

    /// Clear the marks removed entries leave in the maps: a lookup of
    /// something absent walks over all of them.
    fn compact(self: *Table) void {
        if (self.entries.capacity() > 0) self.entries.rehash(std.hash_map.AutoContext(Id){});
        if (self.by_key.capacity() > 0) self.by_key.rehash(std.hash_map.AutoContext(u64){});
    }
};

/// `OSC 8 ; params ; URI`: text printed from here on links to the URI, or
/// to nothing when it is empty.
pub fn open(screen: *Screen, body: []const u8) void {
    const semi = std.mem.indexOfScalar(u8, body, ';');
    const uri = if (semi) |s| body[s + 1 ..] else body;
    // A link that cannot be kept leaves its text unlinked, never linked to
    // the target before it.
    screen.current_link_id = 0;
    if (uri.len == 0 or uri.len > URI_CAP) return;

    const key = keyOf(if (semi) |s| body[0..s] else "", uri);
    screen.current_link_id = screen.links.find(key, uri) orelse blk: {
        if (!screen.links.hasRoom(uri)) recycle(screen);
        break :blk screen.links.add(key, uri) catch 0;
    };
}

/// What makes two OSC 8 openings one link: the same target under the same
/// explicit `id=`, or both without one. Never 0.
pub fn keyOf(params: []const u8, uri: []const u8) u64 {
    var explicit: []const u8 = "";
    var it = std.mem.splitScalar(u8, params, ':');
    while (it.next()) |param| {
        if (std.mem.startsWith(u8, param, "id=")) explicit = param["id=".len..];
    }
    const id_hash = std.hash.Wyhash.hash(0, explicit);
    return std.hash.Wyhash.hash(id_hash, uri) | 1;
}

/// Make room in `screen.links`: walk the text from the newest line to the
/// oldest, keep the ids met first, and unlink the cells of every other.
pub fn recycle(screen: *Screen) void {
    var walk = Walk{ .links = &screen.links };
    for ([_]Id{
        screen.current_link_id,
        screen.saved.link_id,
        if (screen.alt_saved) |saved| saved.link_id else 0,
    }) |id| walk.pin(id);

    walk.lines(screen.active);
    if (screen.alt) |alt| walk.lines(alt);
    var back = screen.scrollbackCount();
    while (back > 0) {
        back -= 1;
        walk.line(screen.scrollbackLine(back));
    }

    var id: Id = 0;
    while (id < MAX_LINKS) {
        id += 1;
        if (walk.state[id] != .kept) screen.links.remove(id);
    }
    screen.links.compact();
    screen.links.generation +%= 1;
}

const Walk = struct {
    links: *const Table,
    state: [MAX_LINKS + 1]enum(u8) { unmet, kept, evicted } = @splat(.unmet),
    kept: usize = 0,
    bytes: usize = 0,

    /// An id the interpreter may still stamp stays, whatever the budget.
    fn pin(self: *Walk, id: Id) void {
        if (id == 0 or self.state[id] == .kept) return;
        self.state[id] = .kept;
        self.kept += 1;
        if (self.links.get(id)) |uri| self.bytes += uri.len;
    }

    fn keeps(self: *Walk, id: Id) bool {
        if (self.state[id] == .unmet) {
            const len = if (self.links.get(id)) |uri| uri.len else 0;
            if (self.kept < KEEP_LINKS and self.bytes + len <= KEEP_BYTES) {
                self.pin(id);
            } else {
                self.state[id] = .evicted;
            }
        }
        return self.state[id] == .kept;
    }

    fn lines(self: *Walk, list: []Line) void {
        var i = list.len;
        while (i > 0) {
            i -= 1;
            self.line(&list[i]);
        }
    }

    fn line(self: *Walk, ln: *const Line) void {
        // Most lines have no link at all: find out without a branch per cell.
        var seen: u8 = 0;
        for (ln.cells) |cell| seen |= cell.flags;
        if (seen & cell_mod.FLAG_HAS_LINK == 0) return;
        for (ln.cells) |*cell| {
            const id = cell.linkId();
            if (id != 0 and !self.keeps(id)) cell.setLink(0);
        }
    }
};

// ------------------------------------------------------------------ tests

const testing = std.testing;

/// Open `https://t/<n>`, print `text` and close the link.
fn feedLink(screen: *Screen, n: usize, text: []const u8) void {
    var buf: [64]u8 = undefined;
    open(screen, std.fmt.bufPrint(&buf, ";https://t/{d}", .{n}) catch unreachable);
    for (text) |ch| screen.apply(.{ .print = ch });
    open(screen, ";");
}

test "a link opens its own target or none, however many came after it" {
    const Pool = @import("style_pool.zig").Pool;
    var pool = try Pool.init(testing.allocator);
    defer pool.deinit();
    const screen = try Screen.init(testing.allocator, &pool, 8, 4);
    defer screen.deinit();
    // One link per line, its number as text, far past the id space.
    const total = MAX_LINKS * 2 + 100;
    for (0..total) |n| {
        var buf: [8]u8 = undefined;
        feedLink(screen, n, std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable);
        screen.apply(.{ .execute = '\r' });
        screen.apply(.{ .execute = '\n' });
    }
    try testing.expect(screen.links.generation > 0);
    var linked: usize = 0;
    var unlinked_after_linked = false;
    var back = screen.scrollbackCount();
    while (back > 0) {
        back -= 1;
        const cells = screen.scrollbackLine(back).cells;
        const id = cells[0].linkId();
        if (id == 0) {
            unlinked_after_linked = true;
            continue;
        }
        // The links that are left are the newest ones, without a gap.
        try testing.expect(!unlinked_after_linked);
        linked += 1;
        var digits: [8]u8 = undefined;
        var len: usize = 0;
        while (cells[len].rune != 0) : (len += 1) digits[len] = @intCast(cells[len].rune);
        var want: [64]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "https://t/{s}", .{digits[0..len]}), screen.linkUri(id).?);
    }
    try testing.expect(linked >= KEEP_LINKS - screen.rows);
}

test "recycling spares the open link and a saved cursor's, and frees unused ids first" {
    const Pool = @import("style_pool.zig").Pool;
    var pool = try Pool.init(testing.allocator);
    defer pool.deinit();
    const screen = try Screen.init(testing.allocator, &pool, 8, 2);
    defer screen.deinit();
    feedLink(screen, 1, "a"); // on screen, line 0
    open(screen, ";https://saved");
    @import("screen_ops.zig").saveCursor(screen);
    open(screen, ";https://open");
    const open_id = screen.current_link_id;
    const saved_id = screen.saved.link_id;
    // Overwritten at once: no text names these when the ids run out.
    for (100..100 + MAX_LINKS) |n| {
        _ = try screen.links.add(n << 1 | 1, "https://gone");
        if (!screen.links.hasRoom("")) recycle(screen);
    }
    try testing.expectEqualStrings("https://open", screen.linkUri(open_id).?);
    try testing.expectEqualStrings("https://saved", screen.linkUri(saved_id).?);
    try testing.expectEqualStrings("https://t/1", screen.linkUri(screen.active[0].cells[0].linkId()).?);
}

test "long targets are bounded in bytes, not only in number" {
    const Pool = @import("style_pool.zig").Pool;
    var pool = try Pool.init(testing.allocator);
    defer pool.deinit();
    const screen = try Screen.init(testing.allocator, &pool, 8, 2);
    defer screen.deinit();
    const long = try testing.allocator.alloc(u8, URI_CAP);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    long[0] = ';';
    for (0..600) |n| {
        _ = std.fmt.bufPrint(long[1..], "https://{d}/", .{n}) catch unreachable;
        open(screen, long);
        screen.apply(.{ .print = 'a' });
        screen.apply(.{ .execute = '\n' });
        try testing.expect(screen.current_link_id != 0);
        try testing.expect(screen.links.bytes <= BYTES_CAP);
    }
}
