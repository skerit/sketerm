//! What became of every message this broker took, one entry per (id,
//! recipient): who sent it, where it is, who may have shown it, and whether
//! it was read or ended unread. A mailbox forgets a message with its ack;
//! this is what `peer_retract` is answered from afterwards, also after a
//! restart.
//!
//! It never decides what happens to an ordinary message, whatever it says of
//! one: the delivery path asks it `isBack` alone. The rest is for answers.
//!
//! Persisted as one JSON line per change, the last line of a key counting
//! (`<dir>/+sent.ledger`; no `peermail.FILE_EXT`, so an older broker ignores
//! it). `peermail.Store` writes here BEFORE it hands a message on.

const std = @import("std");
const c = @import("../c.zig").c;
const pathz = @import("../util/pathz.zig");
const atomicwrite = @import("../util/atomicwrite.zig");
const readfile = @import("../util/readfile.zig");
const Proc = @import("peerretract.zig").Proc;

/// The file's name in the mail directory.
pub const FILE_NAME = "+sent.ledger";
/// Ledger files larger than this are not loaded (a corrupt or foreign file).
const FILE_MAX: usize = 16 * 1024 * 1024;
/// How much of a waiting message's text is kept for the list (`words`).
pub const WORDS_MAX: usize = 80;
/// A message that did not end is forgotten this long after it was sent.
pub const KEEP_MS: i64 = 21 * 24 * 3_600_000;
/// One that ended, this long after that (wall ms).
pub const ENDED_KEEP_MS: i64 = 8 * 24 * 3_600_000;
/// Entries kept at most; the oldest that wait nowhere here go first.
/// Neither limit is for what another computer still has to give back.
pub const MAX: usize = 4096;

pub const State = enum {
    /// For a session of this computer: in its mailbox, or with its server.
    waiting,
    /// For another computer: in the link's mailbox, or taken there.
    outbound,
    /// Its session was given it, at `at_ms`.
    read,
    /// It ended unread, at `at_ms`: taken back, expired for good, refused, or
    /// its recipient is gone. With `Had.unclear`: nobody will ever say whether
    /// it was read.
    gone,

    pub fn ended(self: State) bool {
        return self == .read or self == .gone;
    }
};

/// Who outside its mailbox may have shown a message.
pub const Had = enum {
    /// It never left the mailbox here.
    nobody,
    /// Only the server process `Entry.holder`, or the far broker of its link.
    one,
    /// Nobody can speak for all who had it: an older daemon or an older
    /// server did, or two server processes.
    unclear,
};

pub const Entry = struct {
    id: []const u8 = "",
    /// Who may take it back, as this broker names it: its sender, or the
    /// address its sender got since (`Ledger.reown`).
    from: []const u8 = "",
    /// The recipient as who sent it here names it; the key, with `id`.
    asked: []const u8 = "",
    /// The mailbox it is in now, or was last.
    to: []const u8 = "",
    sent_ms: i64 = 0,
    /// The text's first words, until it ends; only of mail sent from here.
    words: []const u8 = "",
    state: State = .waiting,
    /// When it ended; 0 = not, or not known.
    at_ms: i64 = 0,
    /// Its sender asked for it back at this time; 0 = not. From then on it is
    /// in no mailbox here, and none takes it (`Ledger.isBack`).
    back_ms: i64 = 0,
    had: Had = .unclear,
    /// `.waiting`: the server process that has it, or was the last that did;
    /// 0 = none, or not known.
    pid: i32 = 0,
    start: u64 = 0,

    pub fn back(self: *const Entry) bool {
        return self.back_ms > 0;
    }

    /// It was asked back, and whoever has it has not answered yet.
    pub fn wanted(self: *const Entry) bool {
        return self.back() and !self.state.ended();
    }

    /// Sent by a peer of this computer rather than relayed here.
    pub fn local(self: *const Entry) bool {
        return std.mem.indexOfScalar(u8, self.from, '/') == null;
    }

    pub fn holder(self: *const Entry) Proc {
        return .{ .pid = self.pid, .start = self.start };
    }

    pub fn is(self: *const Entry, id: []const u8, asked: []const u8) bool {
        return std.mem.eql(u8, self.id, id) and std.mem.eql(u8, self.asked, asked);
    }
};

const Kept = struct {
    arena: std.heap.ArenaAllocator,
    entry: Entry,
    /// The connection last asked for it back (`Ledger.asking`); 0 = none.
    asking: u32 = 0,
};

pub const Ledger = struct {
    allocator: std.mem.Allocator,
    /// Owned; "" = memory only.
    path: []u8 = &.{},
    kept: std.ArrayList(*Kept) = .empty,
    /// Entries that were asked back: 0 is the usual case, and spares the
    /// search.
    backs: usize = 0,
    /// Lines in the file, against `kept` for when to rewrite it.
    lines: usize = 0,
    /// The disk refused the last change.
    unsaved: bool = false,
    /// No power cut undoes what is in the file (`saved`).
    synced: bool = false,

    pub fn init(allocator: std.mem.Allocator, dir: ?[]const u8) error{OutOfMemory}!Ledger {
        return .{ .allocator = allocator, .path = if (dir) |d| try std.fmt.allocPrint(allocator, "{s}/" ++ FILE_NAME, .{d}) else &.{} };
    }

    pub fn deinit(self: *Ledger) void {
        for (self.kept.items) |k| self.free(k);
        self.kept.deinit(self.allocator);
        self.allocator.free(self.path);
    }

    fn free(self: *Ledger, k: *Kept) void {
        k.arena.deinit();
        self.allocator.destroy(k);
    }

    pub fn len(self: *const Ledger) usize {
        return self.kept.items.len;
    }

    /// Entry `i`, oldest first; it stays where it is until `prune` drops it.
    pub fn at(self: *const Ledger, i: usize) *Entry {
        return &self.kept.items[i].entry;
    }

    /// Message `id` in the mailbox `to`. Two moved into one mailbox share
    /// both: the one that did not end first.
    pub fn find(self: *const Ledger, id: []const u8, to: []const u8) ?*Entry {
        var over: ?*Entry = null;
        var i = self.kept.items.len;
        while (i > 0) {
            i -= 1;
            const e = self.at(i);
            if (!std.mem.eql(u8, e.id, id) or !std.mem.eql(u8, e.to, to)) continue;
            if (!e.state.ended()) return e;
            over = e;
        }
        return over;
    }

    /// Message `id` for `asked`, as who sent it here names that.
    pub fn findAsked(self: *const Ledger, id: []const u8, asked: []const u8) ?*Entry {
        var i = self.kept.items.len;
        while (i > 0) {
            i -= 1;
            if (self.kept.items[i].entry.is(id, asked)) return self.at(i);
        }
        return null;
    }

    /// Record a message; a key known already is left as it is.
    /// @return whether it is on disk (true when nothing has to be).
    pub fn add(self: *Ledger, entry: Entry) error{OutOfMemory}!bool {
        if (self.findAsked(entry.id, entry.asked) != null) return true;
        return self.write(try self.put(entry));
    }

    fn put(self: *Ledger, entry: Entry) error{OutOfMemory}!*Entry {
        const k = try self.allocator.create(Kept);
        k.* = .{ .arena = .init(self.allocator), .entry = entry };
        errdefer self.free(k);
        const a = k.arena.allocator();
        inline for (.{ "id", "from", "asked", "to", "words" }) |f| @field(k.entry, f) = try a.dupe(u8, @field(entry, f));
        try self.kept.append(self.allocator, k);
        self.backs += @intFromBool(entry.back());
        return &k.entry;
    }

    fn keptOf(e: *Entry) *Kept {
        return @alignCast(@fieldParentPtr("entry", e));
    }

    /// `e` ended as `state` at `now`. @return whether that is on disk.
    pub fn end(self: *Ledger, e: *Entry, state: State, now: i64) bool {
        std.debug.assert(state.ended());
        e.state = state;
        e.at_ms = now;
        // What is over is not listed: its text is not kept.
        e.words = "";
        return self.write(e);
    }

    /// Its sender asked for `e` back at `now`: for the caller to `write`, with
    /// what came of it.
    pub fn want(self: *Ledger, e: *Entry, now: i64) void {
        if (e.back()) return;
        e.back_ms = @max(now, 1);
        self.backs += 1;
    }

    /// Whether message `id` was asked back: for every recipient at once, so
    /// it does not matter which mailbox it was in, or comes to now.
    pub fn isBack(self: *const Ledger, id: []const u8) bool {
        if (self.backs == 0) return false;
        for (self.kept.items) |k| if (k.entry.back() and std.mem.eql(u8, k.entry.id, id)) return true;
        return false;
    }

    /// Who may show `e` from now on. @return whether that is on disk.
    pub fn hold(self: *Ledger, e: *Entry, had: Had, p: Proc) bool {
        if (e.had == had and e.holder().eql(p)) return true;
        e.had = had;
        e.pid = p.pid;
        e.start = p.start;
        return self.write(e);
    }

    /// `e` is in the mailbox `to` now. Out of memory leaves it as it was.
    /// @return whether that is on disk.
    pub fn move(self: *Ledger, e: *Entry, to: []const u8, state: State) error{OutOfMemory}!bool {
        const owned = try keptOf(e).arena.allocator().dupe(u8, to);
        e.to = owned;
        e.state = state;
        e.at_ms = 0;
        return self.write(e);
    }

    /// What `from` sent is taken back by `owner` from now on.
    pub fn reown(self: *Ledger, from: []const u8, owner: []const u8) error{OutOfMemory}!void {
        for (self.kept.items) |k| if (std.mem.eql(u8, k.entry.from, from)) {
            k.entry.from = try k.arena.allocator().dupe(u8, owner);
            _ = self.write(&k.entry);
        };
    }

    /// The connection last asked for `e` back; a new daemon asks anew.
    pub fn asking(e: *Entry) u32 {
        return keptOf(e).asking;
    }

    pub fn noteAsking(e: *Entry, conn: u32) void {
        keptOf(e).asking = conn;
    }

    /// Forget what is too old to be asked about, and the oldest past `MAX`.
    pub fn prune(self: *Ledger, now: i64) void {
        var over = self.kept.items.len -| MAX;
        const before = self.kept.items.len;
        var n: usize = 0;
        for (self.kept.items) |k| {
            const e = &k.entry;
            const old = now - e.sent_ms >= KEEP_MS or (e.state.ended() and now - e.at_ms >= ENDED_KEEP_MS);
            const spare = over > 0 and (e.state.ended() or (e.state == .outbound and e.had != .nobody));
            // The far computer has it, and has not been told yet.
            const owed = e.wanted() and e.state == .outbound;
            if ((old or spare) and !owed) {
                over -|= 1;
                self.backs -= @intFromBool(e.back());
                self.free(k);
                continue;
            }
            self.kept.items[n] = k;
            n += 1;
        }
        self.kept.shrinkRetainingCapacity(n);
        if (n < before) _ = self.rewrite();
    }

    // ------------------------------------------------------ persistence

    /// Read the file. A line that does not parse costs that line.
    /// @return how many did not.
    pub fn load(self: *Ledger) usize {
        if (self.path.len == 0) return 0;
        const bytes = readfile.capped(self.allocator, self.path, FILE_MAX) orelse return 0;
        defer self.allocator.free(bytes);
        var bad: usize = 0;
        var places: Places = .empty;
        defer places.deinit(self.allocator);
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            self.lines += 1;
            const p = std.json.parseFromSlice(Entry, self.allocator, line, .{ .ignore_unknown_fields = true }) catch {
                bad += 1;
                continue;
            };
            defer p.deinit();
            if (p.value.id.len == 0 or p.value.asked.len == 0 or p.value.to.len == 0) {
                bad += 1;
                continue;
            }
            self.replace(&places, p.value) catch {
                bad += 1;
            };
        }
        // A last line without its end would take the next one with it.
        const torn = bytes.len > 0 and bytes[bytes.len - 1] != '\n';
        if (torn or self.lines > self.kept.items.len) _ = self.rewrite();
        return bad;
    }

    /// Where in `kept` the entry of each key is, while a file is read.
    const Places = std.HashMapUnmanaged(*const Entry, usize, struct {
        pub fn hash(_: @This(), e: *const Entry) u64 {
            var h = std.hash.Wyhash.init(0);
            h.update(e.id);
            h.update(&.{0});
            h.update(e.asked);
            return h.final();
        }
        pub fn eql(_: @This(), a: *const Entry, b: *const Entry) bool {
            return a.is(b.id, b.asked);
        }
    }, 80);

    fn replace(self: *Ledger, places: *Places, entry: Entry) error{OutOfMemory}!void {
        try places.ensureUnusedCapacity(self.allocator, 1);
        const new = try self.put(entry);
        const at_key = places.getOrPutAssumeCapacity(new);
        at_key.key_ptr.* = new;
        if (!at_key.found_existing) {
            at_key.value_ptr.* = self.kept.items.len - 1;
            return;
        }
        // The newer line takes the older one's place, so the list stays by age.
        const was = self.kept.items[at_key.value_ptr.*];
        self.kept.items[at_key.value_ptr.*] = self.kept.pop().?;
        self.backs -= @intFromBool(was.entry.back());
        self.free(was);
    }

    /// Append `e` as it is now; the whole file once most of it is history, or
    /// when a change before this one is missing from it.
    pub fn write(self: *Ledger, e: *const Entry) bool {
        if (self.path.len == 0) return true;
        if (self.unsaved or self.lines >= 2 * self.kept.items.len + 256) return self.rewrite();
        self.unsaved = !self.append(e);
        return !self.unsaved;
    }

    fn append(self: *Ledger, e: *const Entry) bool {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        std.json.Stringify.value(e.*, .{}, &aw.writer) catch return false;
        aw.writer.writeByte('\n') catch return false;
        pathz.makeParentDirs(self.path) catch return false;
        var z: [4096]u8 = undefined;
        const pz = pathz.pathZ(&z, self.path) catch return false;
        const fd = c.open(pz, c.O_WRONLY | c.O_APPEND | c.O_CREAT | c.O_CLOEXEC, @as(c_uint, 0o600));
        if (fd < 0) return false;
        defer _ = c.close(fd);
        const data = aw.written();
        // One write: a line that did not go whole reads as one bad line, and
        // the next one begins on a line of its own.
        const n = c.write(fd, data.ptr, data.len);
        self.lines += 1;
        self.synced = false;
        if (n == @as(isize, @intCast(data.len))) return true;
        if (n > 0) _ = c.write(fd, "\n", 1);
        return false;
    }

    /// Whether the disk has every change for good; one it refused is tried
    /// once more.
    pub fn saved(self: *Ledger) bool {
        if (self.unsaved) return self.rewrite();
        if (self.synced or self.path.len == 0) return true;
        var z: [4096]u8 = undefined;
        const fd = c.open(pathz.pathZ(&z, self.path) catch return false, c.O_WRONLY | c.O_CLOEXEC);
        if (fd < 0) return self.rewrite();
        defer _ = c.close(fd);
        self.synced = c.fsync(fd) == 0;
        return self.synced or self.rewrite();
    }

    fn rewrite(self: *Ledger) bool {
        if (self.path.len == 0) return true;
        self.synced = self.replaceFile();
        self.unsaved = !self.synced;
        return self.synced;
    }

    fn replaceFile(self: *Ledger) bool {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        for (self.kept.items) |k| {
            std.json.Stringify.value(k.entry, .{}, &aw.writer) catch return false;
            aw.writer.writeByte('\n') catch return false;
        }
        pathz.makeParentDirs(self.path) catch return false;
        atomicwrite.writeFileExact(self.path, aw.written(), 0o600) catch return false;
        self.lines = self.kept.items.len;
        return true;
    }
};

/// The first words of `text` on one line, at most `WORDS_MAX` bytes.
pub fn firstWords(buf: *[WORDS_MAX]u8, text: []const u8) []const u8 {
    var n: usize = 0;
    var gap = false;
    var it = (std.unicode.Utf8View.init(text) catch return "").iterator();
    while (it.nextCodepointSlice()) |cp| {
        if (cp.len == 1 and (cp[0] <= ' ' or cp[0] == 0x7f)) {
            gap = n > 0;
            continue;
        }
        const need = cp.len + @intFromBool(gap);
        if (n + need > buf.len) break;
        if (gap) buf[n] = ' ';
        n += @intFromBool(gap);
        gap = false;
        @memcpy(buf[n..][0..cp.len], cp);
        n += cp.len;
    }
    return buf[0..n];
}

// --------------------------------------------------------------- tests

const t = std.testing;

test "the first words of a message are one line of whole characters" {
    var b: [WORDS_MAX]u8 = undefined;
    try t.expectEqualStrings("please push the branch", firstWords(&b, "  please\n\tpush   the branch \n"));
    try t.expectEqualStrings("", firstWords(&b, " \n "));
    try t.expectEqualStrings("", firstWords(&b, "\xff\xfe"));
    // 79 bytes and a two-byte letter: the letter does not fit, so it goes whole.
    const long = &@as([79:0]u8, @splat('a')) ++ "é";
    try t.expectEqualStrings(long[0..79], firstWords(&b, long));
}

/// A message `id` of p-a for `to`, as a store records it.
fn testEntry(id: []const u8, to: []const u8, sent_ms: i64) Entry {
    return .{ .id = id, .from = "p-a", .asked = to, .to = to, .sent_ms = sent_ms, .had = .nobody };
}

test "what became of a message, a wish and a move are read back from the file, which stays small" {
    const dir = pathz.TempDir.make("sk-ledger") orelse return error.SkipZigTest;
    defer dir.remove();
    {
        var l = try Ledger.init(t.allocator, dir.path());
        defer l.deinit();
        try t.expectEqual(@as(usize, 0), l.load());
        var one = testEntry("m-1", "p-b", 5);
        one.words = "hello";
        try t.expect(try l.add(one));
        var other = testEntry("m-1", "box/p-c", 5);
        other.state = .outbound;
        try t.expect(try l.add(other));
        var moves = testEntry("m-2", "p-b", 6);
        moves.words = "again";
        try t.expect(try l.add(moves));
        // 1. The same message for two recipients: one is read, one asked back.
        try t.expect(l.end(l.find("m-1", "p-b").?, .read, 50));
        l.want(l.find("m-1", "box/p-c").?, 60);
        try t.expect(l.write(l.find("m-1", "box/p-c").?));
        // 2. The other went on to a new address, wanted there from then on.
        const m2 = l.find("m-2", "p-b").?;
        l.want(m2, 70);
        try t.expect(l.hold(m2, .one, .{ .pid = 7, .start = 8 }));
        try t.expect(try l.move(m2, "p-d", .waiting));
        try t.expectEqual(@as(usize, 2), l.backs);
        // 3. A known key is not taken twice.
        try t.expect(try l.add(testEntry("m-1", "p-b", 9)));
        try t.expectEqual(State.read, l.find("m-1", "p-b").?.state);
    }
    var l = try Ledger.init(t.allocator, dir.path());
    defer l.deinit();
    try t.expectEqual(@as(usize, 0), l.load());
    try t.expectEqual(@as(usize, 3), l.len());
    try t.expectEqual(l.len(), l.lines);
    const read = l.find("m-1", "p-b").?;
    try t.expectEqual(State.read, read.state);
    try t.expectEqual(@as(i64, 50), read.at_ms);
    try t.expectEqualStrings("", read.words);
    try t.expect(l.find("m-1", "box/p-c").?.wanted());
    try t.expect(l.find("m-2", "p-b") == null);
    const on = l.find("m-2", "p-d").?;
    try t.expect(on == l.findAsked("m-2", "p-b").?);
    try t.expectEqualStrings("again", on.words);
    try t.expect(on.wanted() and on.had == .one and on.holder().eql(.{ .pid = 7, .start = 8 }));
    try t.expectEqual(@as(usize, 2), l.backs);
    try t.expect(l.isBack("m-1") and l.isBack("m-2") and !l.isBack("m-3"));
    // 4. Many changes of few messages do not grow the file without end.
    for (0..2000) |i| _ = l.hold(on, .one, .{ .pid = @intCast(i + 10) });
    try t.expect(l.lines <= 2 * l.len() + 256);
    // 5. Its sender has another address now.
    try l.reown("p-a", "p-z");
    for (0..l.len()) |i| try t.expectEqualStrings("p-z", l.at(i).from);
}

test "of two messages in one mailbox under one id the one that did not end is found" {
    var l = try Ledger.init(t.allocator, null);
    defer l.deinit();
    _ = try l.add(testEntry("m-1", "p-b", 1));
    _ = try l.add(testEntry("m-1", "p-c", 1));
    _ = try l.move(l.find("m-1", "p-b").?, "p-c", .waiting);
    _ = l.end(l.find("m-1", "p-c").?, .read, 2);
    const other = l.find("m-1", "p-c").?;
    try t.expectEqual(State.waiting, other.state);
    _ = l.end(other, .read, 3);
    try t.expectEqual(State.read, l.find("m-1", "p-c").?.state);
}

test "a damaged line costs itself; what is old goes, what waits stays" {
    const dir = pathz.TempDir.make("sk-ledger") orelse return error.SkipZigTest;
    defer dir.remove();
    var pb: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&pb, "{s}/" ++ FILE_NAME, .{dir.path()});
    try atomicwrite.writeFileExact(path,
        \\{"id":"m-1","from":"p-a","asked":"p-b","to":"p-b","sent_ms":1,"state":"read","at_ms":10}
        \\{"id":"m-2","from":"p-a","to
        \\{"id":"m-3","from":"p-a","asked":"p-b","to":"p-b","sent_ms":2,"newer_field":true}
        \\{"id":"m-4","from":"p-a","asked":"p-b","to":"p-b","sent_ms":2,"state":"a_newer_state"}
        \\{"id":"m-5","from":"p-a","asked":"p-b","to":"p-b","sent_ms":2}
    , 0o600);
    var l = try Ledger.init(t.allocator, dir.path());
    defer l.deinit();
    try t.expectEqual(@as(usize, 2), l.load());
    try t.expectEqual(@as(usize, 3), l.len());
    // Who had it is not said: nobody can speak for it.
    try t.expectEqual(Had.unclear, l.find("m-3", "p-b").?.had);
    // The last line had no end: the next one does not join it.
    try t.expect(try l.add(testEntry("m-6", "p-b", 2)));
    {
        var back = try Ledger.init(t.allocator, dir.path());
        defer back.deinit();
        try t.expectEqual(@as(usize, 0), back.load());
        try t.expectEqual(@as(usize, 4), back.len());
    }
    l.prune(10 + ENDED_KEEP_MS);
    try t.expect(l.find("m-1", "p-b") == null and l.find("m-3", "p-b") != null);
    // Past the cap the oldest that ended go, never one that waits.
    for (0..MAX + 10) |i| {
        var ib: [16]u8 = undefined;
        const id = try std.fmt.bufPrint(&ib, "n-{d}", .{i});
        var e = testEntry(id, "p-b", 3);
        e.state = .read;
        e.at_ms = 100;
        _ = try l.put(e);
    }
    l.prune(200);
    try t.expectEqual(MAX, l.len());
    try t.expect(l.find("m-3", "p-b") != null and l.find("n-0", "p-b") == null);
}

test "without a directory it lives in memory" {
    var l = try Ledger.init(t.allocator, null);
    defer l.deinit();
    try t.expect(try l.add(testEntry("m-1", "p-b", 1)));
    try t.expect(l.end(l.find("m-1", "p-b").?, .gone, 1));
    try t.expect(l.saved());
    try t.expectEqual(@as(usize, 0), l.load());
}

test "a change that the disk refused is written with the next one" {
    const dir = pathz.TempDir.make("sk-ledger") orelse return error.SkipZigTest;
    defer dir.remove();
    var l = try Ledger.init(t.allocator, dir.path());
    defer l.deinit();
    _ = l.load();
    try t.expect(try l.add(testEntry("m-1", "p-b", 1)));
    // A folder in the file's place refuses both ways of writing it.
    var pb: [4096]u8 = undefined;
    const path = try pathz.pathZ(&pb, l.path);
    _ = c.unlink(path);
    try t.expectEqual(@as(c_int, 0), c.mkdir(path, 0o700));
    try t.expect(!l.end(l.find("m-1", "p-b").?, .gone, 5));
    try t.expect(!l.saved());
    _ = c.rmdir(path);
    try t.expect(l.saved());
    var back = try Ledger.init(t.allocator, dir.path());
    defer back.deinit();
    try t.expectEqual(@as(usize, 0), back.load());
    try t.expectEqual(State.gone, back.find("m-1", "p-b").?.state);
}
