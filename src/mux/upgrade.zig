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
