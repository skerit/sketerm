//! When a client may ask a daemon to retire so that a newer build takes its place.
//!
//! Until 0.2.6 every client took any daemon of ANOTHER build for a stale one, so two windows of
//! different builds each replaced the other's daemon about once a second, for as long as both
//! were open. Builds are ordered now: only a newer client asks, and the daemon refuses whoever
//! does not prove to be newer (`daemon_serve.handleQuitIdle`), because the old windows still ask
//! at every connect and their code cannot be changed any more.

const std = @import("std");
const build_options = @import("build_options");
const SpinLock = @import("../util/spinlock.zig").SpinLock;

/// What orders two builds. A build that git did not stamp (dev profile, tarball) has the time 0
/// and is ordered by its version alone; a peer that announces NO time is older than the
/// announcement itself.
pub const Build = struct {
    version: []const u8 = "",
    /// The newest commit time in its history, unix seconds: that of the last commit alone may lie behind an earlier
    /// one from a computer whose clock was ahead.
    time: ?i64 = null,
    /// How long that history is, for two builds after such a commit.
    count: i64 = 0,

    pub const mine: Build = .{ .version = build_options.version, .time = build_options.commit_time, .count = build_options.commit_count };

    /// False whenever it cannot be told: a daemon that stays is never wrong.
    pub fn newerThan(self: Build, other: Build) bool {
        switch (versionOrder(self.version, other.version)) {
            .gt => return true,
            .lt => return false,
            .eq => {},
        }
        const a = self.time orelse return false;
        const b = other.time orelse return true;
        if (a == 0 or b == 0) return false;
        return if (a != b) a > b else self.count > other.count;
    }
};

fn versionOrder(a: []const u8, b: []const u8) std.math.Order {
    const av = std.SemanticVersion.parse(a) catch return .eq;
    const bv = std.SemanticVersion.parse(b) catch return .eq;
    return av.order(bv);
}

/// How a daemon's build stands to this program's.
pub const Standing = enum {
    same,
    /// Older than this program, which asks it to make room.
    older,
    /// Newer: it stays unless a person says otherwise (`HANDOVER_COMMAND`).
    newer,
    /// Another build of the same version, and one of the two has no commit time (a dev or tarball build).
    other,
};

/// What puts the daemon of this program in the place of another, whichever is newer.
pub const HANDOVER_COMMAND = "sketerm mux handover";

/// `id` is the name the daemon gives its build.
pub fn standing(daemon: Build, id: []const u8) Standing {
    return standingOf(.mine, build_options.commit, daemon, id);
}

fn standingOf(mine: Build, mine_id: []const u8, daemon: Build, id: []const u8) Standing {
    if (mine.newerThan(daemon)) return .older;
    if (daemon.newerThan(mine)) return .newer;
    return if (std.mem.eql(u8, mine_id, id)) .same else .other;
}

/// What a daemon said to the request to make room.
pub const Answer = struct {
    kind: enum {
        /// Nobody asked, or it could not be told.
        none,
        gone,
        /// It holds something that would be lost; `why` says what.
        held,
        /// It keeps its place for another reason (`why`).
        refused,
    } = .none,
    /// Sessions the next daemon takes over.
    sessions: usize = 0,
    why_buf: [320]u8 = undefined,
    why_len: usize = 0,

    /// In words that a person knows, for the middle of a sentence.
    pub fn why(self: *const Answer) []const u8 {
        return self.why_buf[0..self.why_len];
    }

    /// `raw` is the refusal as daemons of any build word it, `jobs` the operations of its listed jobs that run.
    pub fn refuse(self: *Answer, raw: []const u8, jobs: []const []const u8) void {
        var w = std.Io.Writer.fixed(&self.why_buf);
        const held = std.mem.startsWith(u8, raw, BUSY);
        self.kind = if (held) .held else .refused;
        (if (held) sayHeld(&w, raw[BUSY.len..], jobs) else w.writeAll(raw)) catch {};
        self.why_len = w.end;
    }
};

const BUSY = "busy: ";

/// Whether a refusal counts running jobs, whose kinds are worth asking for.
pub fn namesJobs(raw: []const u8) bool {
    const at = std.mem.indexOf(u8, raw, " running job(s)") orelse return false;
    return !std.mem.endsWith(u8, raw[0..at], " 0");
}

/// `held` is "1 running job(s), 0 transfer(s), ..." or a sentence about one session.
fn sayHeld(w: *std.Io.Writer, held: []const u8, jobs: []const []const u8) !void {
    if (std.mem.startsWith(u8, held, "session '")) {
        const rest = held["session '".len..];
        const end = std.mem.indexOf(u8, rest, "' ") orelse return w.writeAll(held);
        try w.print("the session \u{201C}{s}\u{201D}, which ", .{rest[0..end]});
        return w.writeAll(if (std.mem.endsWith(u8, rest, "still starting")) "is just starting" else "is too old to be taken over and has to end first");
    }
    var said = false;
    var parts = std.mem.splitSequence(u8, held, ", ");
    while (parts.next()) |part| {
        const space = std.mem.indexOfScalar(u8, part, ' ') orelse continue;
        const n = std.fmt.parseInt(usize, part[0..space], 10) catch continue;
        if (n == 0) continue;
        if (said) try w.writeAll(" and ");
        said = true;
        const what = part[space + 1 ..];
        const s: []const u8 = if (n == 1) "" else "s";
        if (std.mem.eql(u8, what, "session(s)")) {
            try w.print("{d} session{s} that it is too old to hand over", .{ n, s });
        } else if (std.mem.eql(u8, what, "running job(s)")) {
            try sayJobs(w, n, jobs);
        } else if (std.mem.eql(u8, what, "transfer(s)")) {
            try w.print("{d} upload{s} or download{s}", .{ n, s, s });
        } else if (std.mem.eql(u8, what, "debugger job(s)")) {
            try w.writeAll("a debugger");
        } else if (std.mem.eql(u8, what, "open channel(s)")) {
            try w.print("{d} open connection{s} (a language server of the editor, a forwarded port or a browser)", .{ n, s });
        } else try w.writeAll(part);
    }
    if (!said) try w.writeAll(held);
}

/// The kinds of the listed jobs, each once; a job that is not listed belongs to a view (sizes, previews, a search).
fn sayJobs(w: *std.Io.Writer, n: usize, jobs: []const []const u8) !void {
    const Kind = struct { ops: []const u8, words: []const u8 };
    const kinds = [_]Kind{
        .{ .ops = " copy cross_copy ", .words = "a copy" },
        .{ .ops = " find grep live_find tag_find panelize ", .words = "an open search" },
        .{ .ops = " delete_tree secure_delete trash trash_restore ", .words = "a deletion" },
        .{ .ops = " extract archive_create archive_list archive_extract ", .words = "an archive" },
    };
    var known: usize = 0;
    var said = false;
    for (kinds) |kind| {
        var hit = false;
        for (jobs) |op| {
            const at = std.mem.indexOf(u8, kind.ops, op) orelse continue;
            if (op.len == 0 or kind.ops[at - 1] != ' ' or kind.ops[at + op.len] != ' ') continue;
            known += 1;
            hit = true;
        }
        if (!hit) continue;
        if (said) try w.writeAll(" and ");
        said = true;
        try w.writeAll(kind.words);
    }
    if (known >= n) return;
    try w.writeAll(if (said) " and other work on files" else "work for a file manager (counting, a preview or a search)");
}

/// How often this process lets one build at one place retire. The replacement is normally the
/// binary next to ours, so once is enough; at home an older window may be faster and start its
/// own old daemon again, hence `HOME`. On another computer the same build coming back means that
/// nothing newer is installed there, and asking again would only cost its users their connection.
pub const Budget = struct {
    pub const HOME = 3;
    pub const AWAY = 1;

    lock: SpinLock = .init,
    slots: [32]Slot = @splat(.{}),

    const Slot = struct { key: u64 = 0, used: u8 = 0 };

    /// `place` null is the local daemon.
    fn keyOf(place: ?[]const u8, build: []const u8) u64 {
        var h = std.hash.Wyhash.init(if (place == null) 1 else 2);
        if (place) |p| h.update(p);
        h.update("\x00");
        h.update(build);
        return h.final() | 1;
    }

    fn slotOf(self: *Budget, key: u64) ?*Slot {
        for (&self.slots) |*s| {
            if (s.key == key or s.key == 0) {
                s.key = key;
                return s;
            }
        }
        return null;
    }

    pub fn left(self: *Budget, place: ?[]const u8, build: []const u8) bool {
        self.lock.lock();
        defer self.lock.unlock();
        const slot = self.slotOf(keyOf(place, build)) orelse return false;
        return slot.used < @as(u8, if (place == null) HOME else AWAY);
    }

    /// The daemon agreed to go.
    pub fn spend(self: *Budget, place: ?[]const u8, build: []const u8) void {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.slotOf(keyOf(place, build))) |slot| slot.used +|= 1;
    }
};

pub var budget: Budget = .{};

test "only a build that is known to be newer replaces another" {
    const t = std.testing;
    const old: Build = .{ .version = "0.2.6" };
    const release: Build = .{ .version = "0.2.6", .time = 1_766_500_000 };
    const later: Build = .{ .version = "0.2.6", .time = 1_766_600_000 };
    const dev: Build = .{ .version = "0.2.6", .time = 0 };
    const next: Build = .{ .version = "0.2.10", .time = 0 };

    try t.expect(release.newerThan(old));
    try t.expect(!old.newerThan(release));
    try t.expect(!old.newerThan(old));
    try t.expect(later.newerThan(release));
    try t.expect(!release.newerThan(later));
    try t.expect(!release.newerThan(release));
    // After a commit from the future only the length of the history grows.
    const ahead: Build = .{ .version = "0.2.6", .time = 1_900_000_000, .count = 40 };
    const after: Build = .{ .version = "0.2.6", .time = 1_900_000_000, .count = 42 };
    try t.expect(after.newerThan(ahead) and !ahead.newerThan(after) and !after.newerThan(after));
    // A build without a time neither replaces nor is replaced within its version.
    try t.expect(dev.newerThan(old));
    try t.expect(!dev.newerThan(release));
    try t.expect(!release.newerThan(dev));
    try t.expect(next.newerThan(later));
    try t.expect(!later.newerThan(next));
    // A request that says nothing, and one with a version nobody can read.
    try t.expect(!(Build{}).newerThan(dev));
    try t.expect(!(Build{ .version = "newest" }).newerThan(release));
}

test "a daemon stands to this program as same, older, newer or not to be told" {
    const t = std.testing;
    const mine: Build = .{ .version = "0.2.6", .time = 200 };
    try t.expectEqual(Standing.same, standingOf(mine, "v1", mine, "v1"));
    try t.expectEqual(Standing.older, standingOf(mine, "v1", .{ .version = "0.2.6", .time = 100 }, "v0"));
    try t.expectEqual(Standing.older, standingOf(mine, "v1", .{ .version = "0.2.6" }, "v0"));
    try t.expectEqual(Standing.newer, standingOf(mine, "v1", .{ .version = "0.2.6", .time = 300 }, "v2"));
    try t.expectEqual(Standing.other, standingOf(mine, "v1", .{ .version = "0.2.6", .time = 0 }, "dev"));
    try t.expectEqual(Standing.same, standingOf(.{ .version = "0.2.6", .time = 0 }, "dev", .{ .version = "0.2.6", .time = 0 }, "dev"));
}

test "what holds a daemon is said in plain words, from the text of any build" {
    const t = std.testing;
    for ([_]struct { raw: []const u8, jobs: []const []const u8 = &.{}, want: []const u8, held: bool = true }{
        .{
            .raw = "busy: 1 running job(s), 0 transfer(s), 0 debugger job(s), 1 open channel(s)",
            .jobs = &.{"live_find"},
            .want = "an open search and 1 open connection (a language server of the editor, a forwarded port or a browser)",
        },
        .{ .raw = "busy: 1 running job(s), 0 transfer(s), 0 debugger job(s), 0 open channel(s)", .jobs = &.{}, .want = "work for a file manager (counting, a preview or a search)" },
        .{ .raw = "busy: 3 running job(s), 2 transfer(s), 0 debugger job(s), 0 open channel(s)", .jobs = &.{ "copy", "trash" }, .want = "a copy and a deletion and other work on files and 2 uploads or downloads" },
        .{ .raw = "busy: 2 session(s), 0 running job(s), 0 transfer(s), 0 debugger job(s), 0 open channel(s)", .want = "2 sessions that it is too old to hand over" },
        .{ .raw = "busy: session 'work' is still starting", .want = "the session \u{201C}work\u{201D}, which is just starting" },
        .{ .raw = "busy: session 'a b' cannot be handed over (its worker predates adoption)", .want = "the session \u{201C}a b\u{201D}, which is too old to be taken over and has to end first" },
        .{ .raw = "busy", .want = "busy", .held = false },
        .{ .raw = "busy: something new", .want = "something new" },
    }) |case| {
        var answer: Answer = .{};
        answer.refuse(case.raw, case.jobs);
        try t.expectEqualStrings(case.want, answer.why());
        try t.expect((answer.kind == .held) == case.held);
    }
}

test "one build at one place is asked to retire a bounded number of times" {
    const t = std.testing;
    var b: Budget = .{};
    for (0..Budget.HOME) |_| {
        try t.expect(b.left(null, "v1"));
        b.spend(null, "v1");
    }
    try t.expect(!b.left(null, "v1"));
    try t.expect(b.left(null, "v2"));
    try t.expect(b.left("ssh:a", "v1"));
    b.spend("ssh:a", "v1");
    try t.expect(!b.left("ssh:a", "v1"));
    try t.expect(b.left("ssh:b", "v1"));
    // More places than slots: the rest is never asked.
    var name: [8]u8 = undefined;
    for (0..64) |i| _ = b.left(std.fmt.bufPrint(&name, "h{d}", .{i}) catch unreachable, "v1");
    try t.expect(!b.left("another", "v1"));
}
