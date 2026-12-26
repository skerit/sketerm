//! What `sketerm mount` decides while its connection is away, without any IO: how long a request
//! waits (`answerAt`), when to dial again (`Redial`), and what became of a change whose answer
//! was lost (the `judge` functions). The head of `fsmount.zig` says what that means for a program.

const std = @import("std");
const Backoff = @import("../util/backoff.zig").Backoff;
const Entry = @import("../mux/fsserve.zig").Entry;

pub const Limits = struct {
    /// Dial again almost without a pause for this long: a daemon that hands over is back in a second or two.
    handover_ms: i64 = 10_000,
    /// How far into an outage somebody who only asks still waits. A file dialog asks in its window's own thread.
    question_ms: i64 = 5_000,
    /// The same for a program at work on a file, which loses something when it is refused.
    work_ms: i64 = 120_000,
    /// The mount ends. Time asleep does not count (a monotonic clock).
    give_up_ms: i64 = 12 * std.time.ms_per_hour,
};

/// How long a connected but busy link may keep a desktop from what is remembered anyway.
pub const LANDMARK_MS: i64 = 1_000;
pub const FAST_MS: i64 = 100;
/// The other computer turned our key down, and may ban an address that keeps trying.
pub const REFUSED_MS: i64 = 10 * std.time.ms_per_min;
/// A request cuts a pause short, but not below this.
pub const EAGER_MS: i64 = 3_000;

pub const Class = enum {
    /// The free space, and the mounted folder itself: what a desktop asks about every mount it sees.
    landmark,
    question,
    work,
};

pub const Link = struct { up: bool = true, since_ms: i64 = 0 };

pub const Own = struct {
    at_ms: i64,
    how: enum { remembered, timed_out },
};

/// When and how a request is answered without the other computer; null: it waits for its answer.
pub fn answerAt(limits: Limits, class: Class, remembered: bool, link: Link, arrived_ms: i64) ?Own {
    if (class == .landmark and remembered)
        return .{ .at_ms = if (link.up) arrived_ms + LANDMARK_MS else arrived_ms, .how = .remembered };
    if (link.up) return null;
    const limit = if (class == .work) limits.work_ms else limits.question_ms;
    return .{ .at_ms = @max(arrived_ms, link.since_ms + limit), .how = .timed_out };
}

/// The pauses between two attempts to connect, for one outage.
pub const Redial = struct {
    slow: Backoff = .{ .min_ms = 1_000, .max_ms = 30_000 },

    pub fn pause(self: *Redial, limits: Limits, since_ms: i64, now_ms: i64, refused: bool) i64 {
        if (refused) return REFUSED_MS;
        if (now_ms - since_ms < limits.handover_ms) return FAST_MS;
        return self.slow.fail(now_ms);
    }
};

/// Whether ssh said that this login will not work by trying again.
pub fn loginRefused(said: []const u8) bool {
    for ([_][]const u8{ "Permission denied", "Host key verification failed", "Too many authentication failures" }) |words| {
        if (std.mem.indexOf(u8, said, words) != null) return true;
    }
    return false;
}

/// Whether a signal that ends the wait of a program is pending, from its `/proc/<tid>/status`.
/// The kernel reports every signal, but a finished child or a resized window must not break off
/// a save. A signal that kills shows up as SIGKILL, whatever it was.
pub fn wantsOut(status: []const u8) bool {
    const ending = [_]u6{ 1, 2, 3, 6, 9, 15 }; // HUP INT QUIT ABRT KILL TERM
    const pending = (signalSet(status, "SigPnd:") orelse return true) | (signalSet(status, "ShdPnd:") orelse return true);
    const deaf = (signalSet(status, "SigBlk:") orelse 0) | (signalSet(status, "SigIgn:") orelse 0);
    for (ending) |sig| {
        if ((pending & ~deaf) & (@as(u64, 1) << (sig - 1)) != 0) return true;
    }
    return false;
}

fn signalSet(status: []const u8, name: []const u8) ?u64 {
    const at = std.mem.indexOf(u8, status, name) orelse return null;
    var it = std.mem.tokenizeAny(u8, status[at + name.len ..], " \t\n");
    return std.fmt.parseInt(u64, it.next() orelse return null, 16) catch null;
}

/// What proves that a path still leads to the same file.
pub const Ident = struct {
    dev: u64,
    ino: u64,
    size: u64,
    mtime_ms: i64,
    mtime_ns: i64,
    ctime_ms: i64,
    ctime_ns: i64,
    btime_ms: i64,
    dir: bool,
    /// Proves nothing: what the file gets back when a write has to make it again.
    mode: u32 = 0o600,

    pub fn of(e: Entry) Ident {
        return .{
            .dev = e.dev,
            .ino = e.ino,
            .size = e.size,
            .mtime_ms = e.mtime_ms,
            .mtime_ns = e.mtime_ns,
            .ctime_ms = e.ctime_ms,
            .ctime_ns = e.ctime_ns,
            .btime_ms = e.btime_ms,
            .dir = std.mem.eql(u8, e.kind, "dir"),
            .mode = e.mode,
        };
    }

    /// The same inode. A deleted file's number is given out again, so this alone proves nothing about the contents.
    pub fn sameInode(a: Ident, b: Ident) bool {
        return a.ino != 0 and a.ino == b.ino and a.dev == b.dev and a.dir == b.dir and
            (a.btime_ms == 0 or b.btime_ms == 0 or a.btime_ms == b.btime_ms);
    }

    pub fn sameContents(a: Ident, b: Ident) bool {
        return a.sameInode(b) and a.size == b.size and sameTime(a.mtime_ns, a.mtime_ms, b.mtime_ns, b.mtime_ms);
    }

    pub fn unchanged(a: Ident, b: Ident) bool {
        return a.sameContents(b) and sameTime(a.ctime_ns, a.ctime_ms, b.ctime_ns, b.ctime_ms);
    }
};

/// A daemon of before nanoseconds hands over to one that has them.
fn sameTime(a_ns: i64, a_ms: i64, b_ns: i64, b_ms: i64) bool {
    if (a_ns != 0 and b_ns != 0) return a_ns == b_ns;
    return a_ms == b_ms;
}

/// What became of a change whose answer was lost.
pub const Verdict = enum {
    /// It was made.
    done,
    /// It was not made, or making it a second time changes nothing: send it.
    again,
    /// The name is there and nobody can tell who made it. A lock file is why this is not `done`.
    taken,
    unsure,
};

/// How much of the written data the file holds now, from the write's own offset on.
pub const Found = struct { read: usize, matched: usize };

/// @param found null before the file was read: null comes back when that is needed.
pub fn judgeWrite(before: ?Ident, now: ?Ident, off: u64, len: u64, found: ?Found) ?Verdict {
    const was = before orelse return .unsure;
    const is = now orelse return .unsure;
    if (was.unchanged(is)) return .again;
    if (!was.sameInode(is)) return .unsure;
    const end = off + len;
    const whole = is.size == @max(was.size, end);
    // A daemon that was killed in the middle leaves the first part, which shows when it lies past the old end.
    const torn = off >= was.size and is.size > off and is.size < end;
    if (!whole and !torn) return .unsure;
    const f = found orelse return null;
    if (whole) return if (f.matched == len) .done else .unsure;
    return if (f.read == is.size - off and f.matched == f.read) .again else .unsure;
}

/// @param size the length that was asked for, null when only times, owner or mode were.
/// @param sets_mtime the change itself moves the time that would prove the contents.
pub fn judgeAttrs(before: ?Ident, now: ?Ident, size: ?u64, sets_mtime: bool) Verdict {
    const was = before orelse return .unsure;
    const is = now orelse return .unsure;
    if (was.unchanged(is)) return .again;
    if (!was.sameInode(is)) return .unsure;
    if (size) |s| return if (is.size == s) .again else .unsure;
    if (is.size != was.size) return .unsure;
    return if (sets_mtime or was.sameContents(is)) .again else .unsure;
}

/// @param exclusive the program relies on being the one that made the file.
pub fn judgeCreate(now: ?Entry, exclusive: bool) Verdict {
    const is = now orelse return .again;
    if (exclusive) return .taken;
    return if (std.mem.eql(u8, is.kind, "file") and is.size == 0) .done else .unsure;
}

/// The permissions for what an older daemon made with its own.
/// @param now what they are; @param asked what the program asked for, its umask taken off.
/// @param mine this program made it. Otherwise it may be somebody else's, who gets nothing taken away but what the
/// program did not want open.
pub fn narrowed(now: u32, asked: u32, mine: bool, folder: bool) u32 {
    // Such a daemon opens a file anew for each write, so its owner keeps the right to.
    const want = if (folder) asked else asked | 0o600;
    // What a folder hands down to a new one is not ours to say.
    const ours: u32 = if (folder) 0o1777 else 0o7777;
    return (now & ~ours) | (ours & want & if (mine) ours else now);
}

pub fn judgeMkdir(now: ?Entry) Verdict {
    return if (now == null) .again else .taken;
}

pub fn judgeSymlink(now: ?Entry, target: []const u8) Verdict {
    const is = now orelse return .again;
    const there = is.target orelse return .taken;
    return if (std.mem.eql(u8, there, target)) .done else .taken;
}

pub fn judgeUnlink(before: ?Ident, now: ?Ident) Verdict {
    const is = now orelse return .done;
    const was = before orelse return .unsure;
    return if (was.unchanged(is)) .again else .unsure;
}

/// Only an empty folder can be removed, so its own contents need no proof.
pub fn judgeRmdir(before: ?Ident, now: ?Ident) Verdict {
    const is = now orelse return .done;
    const was = before orelse return .unsure;
    return if (was.sameInode(is)) .again else .unsure;
}

/// @param before what was at the old name.
pub fn judgeRename(before: ?Ident, old_now: ?Ident, new_now: ?Ident) Verdict {
    const was = before orelse return .unsure;
    // While the old name still leads to the inode it was not renamed; with both names on it a rename does nothing.
    if (old_now) |o| if (was.sameInode(o)) return .again;
    const n = new_now orelse return .unsure;
    return if (if (was.dir) was.sameInode(n) else was.sameContents(n)) .done else .unsure;
}

const t = std.testing;

fn file(ino: u64, size: u64, tick: i64) Ident {
    return .{ .dev = 7, .ino = ino, .size = size, .mtime_ms = tick, .mtime_ns = tick * 1_000_000, .ctime_ms = tick, .ctime_ns = tick * 1_000_000, .btime_ms = 5, .dir = false };
}

test "a question gives up soon, a program at work waits, the free space comes from memory" {
    const limits: Limits = .{};
    const up: Link = .{};
    const down: Link = .{ .up = false, .since_ms = 1_000 };
    try t.expect(answerAt(limits, .question, false, up, 500) == null);
    try t.expect(answerAt(limits, .work, false, up, 500) == null);
    try t.expectEqual(Own{ .at_ms = 6_000, .how = .timed_out }, answerAt(limits, .question, false, down, 1_100).?);
    try t.expectEqual(Own{ .at_ms = 121_000, .how = .timed_out }, answerAt(limits, .work, false, down, 1_100).?);
    // The limits count from the loss, so nobody waits for them twice.
    try t.expectEqual(@as(i64, 9_000), answerAt(limits, .question, false, down, 9_000).?.at_ms);
    try t.expectEqual(@as(i64, 200_000), answerAt(limits, .work, false, down, 200_000).?.at_ms);
    try t.expectEqual(Own{ .at_ms = 1_100, .how = .remembered }, answerAt(limits, .landmark, true, down, 1_100).?);
    try t.expectEqual(Own{ .at_ms = 1_500, .how = .remembered }, answerAt(limits, .landmark, true, up, 500).?);
    try t.expectEqual(Own{ .at_ms = 6_000, .how = .timed_out }, answerAt(limits, .landmark, false, down, 1_100).?);
    try t.expect(answerAt(limits, .landmark, false, up, 500) == null);
}

test "dialing starts without a pause, slows down, and stops knocking where the key is refused" {
    const limits: Limits = .{};
    var r: Redial = .{};
    try t.expectEqual(FAST_MS, r.pause(limits, 1_000, 1_050, false));
    try t.expectEqual(FAST_MS, r.pause(limits, 1_000, 10_900, false));
    try t.expectEqual(@as(i64, 1_000), r.pause(limits, 1_000, 11_000, false));
    try t.expectEqual(@as(i64, 2_000), r.pause(limits, 1_000, 12_000, false));
    for (0..10) |_| _ = r.pause(limits, 1_000, 20_000, false);
    try t.expectEqual(@as(i64, 30_000), r.pause(limits, 1_000, 900_000, false));
    try t.expectEqual(REFUSED_MS, r.pause(limits, 1_000, 1_050, true));
    try t.expect(loginRefused("me@box: Permission denied (publickey)."));
    try t.expect(!loginRefused("ssh: connect to host box port 22: No route to host"));
    try t.expect(!loginRefused(""));
}

test "what an older daemon made is narrowed to what was asked for, and never widened for somebody else" {
    try t.expectEqual(@as(u32, 0o600), narrowed(0o644, 0o600, true, false));
    try t.expectEqual(@as(u32, 0o755), narrowed(0o644, 0o755, true, false));
    // Its program still has to write to it, and each write opens the file anew.
    try t.expectEqual(@as(u32, 0o644), narrowed(0o644, 0o444, true, false));
    try t.expectEqual(@as(u32, 0o600), narrowed(0o600, 0o666, false, false));
    try t.expectEqual(@as(u32, 0o600), narrowed(0o644, 0o600, false, false));
    try t.expectEqual(@as(u32, 0o700), narrowed(0o755, 0o700, false, true));
    try t.expectEqual(@as(u32, 0o2770), narrowed(0o2755, 0o770, true, true));
    try t.expectEqual(@as(u32, 0o2700), narrowed(0o2755, 0o700, false, true));
}

test "only a signal that means to end the program breaks off its wait" {
    const base = "Name:\tcp\nSigQ:\t0/1\nSigPnd:\t{s}\nShdPnd:\t{s}\nSigBlk:\t{s}\nSigIgn:\t{s}\nSigCgt:\t0000000000000000\n";
    const none = "0000000000000000";
    // SIGKILL for the thread, SIGINT and SIGTERM for the process.
    try t.expect(wantsOut(std.fmt.comptimePrint(base, .{ "0000000000000100", none, none, none })));
    try t.expect(wantsOut(std.fmt.comptimePrint(base, .{ none, "0000000000000002", none, none })));
    try t.expect(wantsOut(std.fmt.comptimePrint(base, .{ none, "0000000000004000", none, none })));
    // SIGCHLD, SIGWINCH and SIGURG.
    try t.expect(!wantsOut(std.fmt.comptimePrint(base, .{ none, "0000000008410000", none, none })));
    // Blocked, and ignored.
    try t.expect(!wantsOut(std.fmt.comptimePrint(base, .{ none, "0000000000000002", "0000000000000002", none })));
    try t.expect(!wantsOut(std.fmt.comptimePrint(base, .{ none, "0000000000000002", none, "0000000000000002" })));
    // A program that cannot be looked at must not hang.
    try t.expect(wantsOut(""));
}

test "a file is the same only with device, inode, size and change time" {
    const was = file(1, 10, 100);
    try t.expect(was.unchanged(was));
    try t.expect(!was.unchanged(file(2, 10, 100)));
    try t.expect(!was.unchanged(file(1, 11, 100)));
    try t.expect(!was.unchanged(file(1, 10, 101)));
    var other = was;
    other.dev = 8;
    try t.expect(!was.unchanged(other));
    // The number of a deleted file, given to a new one.
    other = was;
    other.btime_ms = 6;
    try t.expect(!was.unchanged(other));
    // A daemon that names no inode proves nothing.
    other = was;
    other.ino = 0;
    try t.expect(!other.unchanged(other));
    // The old daemon knew no nanoseconds.
    other = was;
    other.ctime_ns = 0;
    other.mtime_ns = 0;
    try t.expect(was.unchanged(other) and other.unchanged(was));
    other.ctime_ms += 1;
    try t.expect(!was.unchanged(other));
}

test "a lost write is sent again only when it is provably not there" {
    const was = file(1, 100, 10);
    // Nothing changed.
    try t.expectEqual(Verdict.again, judgeWrite(was, was, 100, 50, null).?);
    // Appended, and read back.
    try t.expect(judgeWrite(was, file(1, 150, 11), 100, 50, null) == null);
    try t.expectEqual(Verdict.done, judgeWrite(was, file(1, 150, 11), 100, 50, .{ .read = 50, .matched = 50 }).?);
    // Overwritten in the middle.
    try t.expectEqual(Verdict.done, judgeWrite(was, file(1, 100, 11), 20, 50, .{ .read = 50, .matched = 50 }).?);
    // Somebody else's text is there.
    try t.expectEqual(Verdict.unsure, judgeWrite(was, file(1, 150, 11), 100, 50, .{ .read = 50, .matched = 49 }).?);
    // The daemon died in the middle of an append: only our own first part follows the old end.
    try t.expectEqual(Verdict.again, judgeWrite(was, file(1, 120, 11), 100, 50, .{ .read = 20, .matched = 20 }).?);
    try t.expectEqual(Verdict.unsure, judgeWrite(was, file(1, 120, 11), 100, 50, .{ .read = 20, .matched = 3 }).?);
    // A half overwrite cannot be told from another program's change.
    try t.expectEqual(Verdict.unsure, judgeWrite(was, file(1, 120, 11), 80, 50, null).?);
    // Another length, another file, no file, nothing known.
    try t.expectEqual(Verdict.unsure, judgeWrite(was, file(1, 400, 11), 100, 50, null).?);
    try t.expectEqual(Verdict.unsure, judgeWrite(was, file(2, 150, 11), 100, 50, null).?);
    try t.expectEqual(Verdict.unsure, judgeWrite(was, null, 100, 50, null).?);
    try t.expectEqual(Verdict.unsure, judgeWrite(null, was, 100, 50, null).?);
}

test "a lost truncate or chmod is repeated on the same file only" {
    const was = file(1, 100, 10);
    try t.expectEqual(Verdict.again, judgeAttrs(was, was, 0, false));
    try t.expectEqual(Verdict.again, judgeAttrs(was, file(1, 0, 11), 0, false));
    // Cut, and written to by somebody since.
    try t.expectEqual(Verdict.unsure, judgeAttrs(was, file(1, 7, 11), 0, false));
    try t.expectEqual(Verdict.unsure, judgeAttrs(was, file(2, 0, 11), 0, false));
    var chmodded = was;
    chmodded.ctime_ms += 1;
    chmodded.ctime_ns += 1_000_000;
    try t.expectEqual(Verdict.again, judgeAttrs(was, chmodded, null, false));
    try t.expectEqual(Verdict.unsure, judgeAttrs(was, file(1, 100, 11), null, false));
    try t.expectEqual(Verdict.again, judgeAttrs(was, file(1, 100, 11), null, true));
    try t.expectEqual(Verdict.unsure, judgeAttrs(was, null, null, false));
}

test "a name that is there now may be somebody else's" {
    const empty: Entry = .{ .name = "a", .kind = "file" };
    const full: Entry = .{ .name = "a", .kind = "file", .size = 3 };
    const link: Entry = .{ .name = "a", .kind = "link", .target = "me@here.12" };
    try t.expectEqual(Verdict.again, judgeCreate(null, true));
    try t.expectEqual(Verdict.taken, judgeCreate(empty, true));
    try t.expectEqual(Verdict.done, judgeCreate(empty, false));
    // Making it again would empty what another program has written.
    try t.expectEqual(Verdict.unsure, judgeCreate(full, false));
    try t.expectEqual(Verdict.again, judgeMkdir(null));
    try t.expectEqual(Verdict.taken, judgeMkdir(.{ .name = "a", .kind = "dir" }));
    try t.expectEqual(Verdict.again, judgeSymlink(null, "x"));
    try t.expectEqual(Verdict.done, judgeSymlink(link, "me@here.12"));
    try t.expectEqual(Verdict.taken, judgeSymlink(link, "you@there.9"));
    try t.expectEqual(Verdict.taken, judgeSymlink(empty, "x"));
}

test "a lost delete never takes the file that came after" {
    const was = file(1, 100, 10);
    try t.expectEqual(Verdict.done, judgeUnlink(was, null));
    try t.expectEqual(Verdict.again, judgeUnlink(was, was));
    try t.expectEqual(Verdict.unsure, judgeUnlink(was, file(2, 100, 10)));
    // The freed number, used again at once.
    try t.expectEqual(Verdict.unsure, judgeUnlink(was, file(1, 100, 12)));
    try t.expectEqual(Verdict.unsure, judgeUnlink(null, was));
    var folder = file(3, 40, 10);
    folder.dir = true;
    var emptied = folder;
    emptied.mtime_ms = 12;
    emptied.mtime_ns = 12_000_000;
    try t.expectEqual(Verdict.again, judgeRmdir(folder, emptied));
    try t.expectEqual(Verdict.done, judgeRmdir(folder, null));
    emptied.ino = 4;
    try t.expectEqual(Verdict.unsure, judgeRmdir(folder, emptied));
}

test "a lost rename is found at one of its two names" {
    const was = file(1, 100, 10);
    var moved = was;
    moved.ctime_ms = 11;
    moved.ctime_ns = 11_000_000;
    const target = file(9, 5, 3);
    try t.expectEqual(Verdict.again, judgeRename(was, was, target));
    try t.expectEqual(Verdict.again, judgeRename(was, was, null));
    try t.expectEqual(Verdict.done, judgeRename(was, null, moved));
    // The old name was taken again since.
    try t.expectEqual(Verdict.done, judgeRename(was, file(5, 1, 12), moved));
    // Two names of one file.
    try t.expectEqual(Verdict.again, judgeRename(was, was, was));
    try t.expectEqual(Verdict.unsure, judgeRename(was, null, target));
    try t.expectEqual(Verdict.unsure, judgeRename(was, null, null));
    try t.expectEqual(Verdict.unsure, judgeRename(null, null, moved));
    var folder = was;
    folder.dir = true;
    var filled = folder;
    filled.mtime_ms = 12;
    filled.mtime_ns = 12_000_000;
    filled.size = 140;
    try t.expectEqual(Verdict.done, judgeRename(folder, null, filled));
}
