//! What came of the last logins to each computer, over all threads of this process.
//!
//! Every dial is a login there, and a server can lock out who fails too often. `Conn` (client.zig) notes each one here,
//! whoever made it, and holds back what dials without being asked. A person who asks is never held back.

const std = @import("std");
const c = @import("../c.zig").c;
const clock = @import("../util/clock.zig");
const sshroute = @import("sshroute.zig");
const Backoff = @import("../util/backoff.zig").Backoff;
const SpinLock = @import("../util/spinlock.zig").SpinLock;

/// Who wants a dial.
pub const Who = enum {
    /// Somebody who waits for it.
    user,
    /// Nobody, in a window where somebody can ask for the next one.
    itself,
    /// Nobody, for the sake of something that goes on without it: not after any failure, whatever it was.
    aside,
    /// Nobody, and nobody sees that it failed either.
    unattended,
};

/// So many refusals in a row, and nothing dials by itself any more: one that somebody asked for, and one more try.
const ENOUGH = 2;
/// How long a program that nobody sees waits after that. A usual server counts five in ten minutes.
pub const REFUSED_MS: i64 = 10 * std.time.ms_per_min;
/// How long a dial by itself waits to see what comes of another that is out.
const PATIENCE_MS: i64 = 15_000;
/// How long a success answers that for the others.
const ANSWER_MS: i64 = 3_000;

const Entry = struct {
    /// 0 = nobody's.
    key: u64 = 0,
    out: u32 = 0,
    refused: u32 = 0,
    wait: Backoff = .{ .min_ms = 10_000, .max_ms = 5 * std.time.ms_per_min },
    in_until_ms: i64 = 0,
    /// Whether the last one was refused, and what for.
    turned_down: bool = false,
    why: [200]u8 = undefined,
    why_len: usize = 0,

    fn idle(self: *const Entry) bool {
        return self.out == 0 and self.wait.attempts == 0;
    }

    fn holds(self: *const Entry, who: Who, now: i64) bool {
        const given_up = self.refused >= ENOUGH;
        return switch (who) {
            .user => false,
            .itself => given_up or (self.refused > 0 and !self.wait.due(now)),
            .aside => given_up or !self.wait.due(now),
            .unattended => self.refused > 0 and !self.wait.due(now),
        };
    }
};

var entries: [64]Entry = @splat(.{});
var guard: SpinLock = .{};

/// The login behind a host spec, whatever carries the connection; null for one that takes none.
fn keyOf(spec: []const u8) ?u64 {
    if (std.mem.startsWith(u8, spec, "sock:")) return null;
    var hash = std.hash.Wyhash.init(0);
    if (sshroute.RouteSpec.parse(spec)) |route| {
        for (route.hops(), 0..) |hop, i| {
            if (i > 0) hash.update("/");
            hash.update(hop);
        }
    } else |_| hash.update(sshroute.RemoteSpec.parse(spec).host);
    return @max(hash.final(), 1);
}

fn find(key: u64) ?*Entry {
    for (&entries) |*e| if (e.key == key) return e;
    return null;
}

/// Null when more computers failed than there is room for.
fn findOrAdd(key: u64) ?*Entry {
    if (find(key)) |e| return e;
    for (&entries) |*e| if (e.key == 0 or e.idle()) {
        e.* = .{ .key = key };
        return e;
    };
    return null;
}

/// A dial begins, and `end` follows. One that nobody asked for waits for the one that is out already, so that many at
/// once are not refused together: only on a thread that may wait.
/// @return false when it must not be made.
pub fn begin(spec: []const u8, who: Who) bool {
    const key = keyOf(spec) orelse return true;
    const patient_until = clock.nowMs() + PATIENCE_MS;
    while (true) : (_ = c.usleep(50_000)) {
        const now = clock.nowMs();
        guard.lock();
        defer guard.unlock();
        const e = findOrAdd(key) orelse return true;
        if (e.holds(who, now)) return false;
        if (who != .user and e.out > 0 and now >= e.in_until_ms and now < patient_until) continue;
        e.out += 1;
        return true;
    }
}

/// @param why in words for a person, "" = nobody knows.
pub fn end(spec: []const u8, how: enum { in, refused, failed }, why_not: []const u8) void {
    const key = keyOf(spec) orelse return;
    const now = clock.nowMs();
    guard.lock();
    defer guard.unlock();
    const e = find(key) orelse return;
    e.out -|= 1;
    if (how == .in) return cameIn(e, now);
    e.turned_down = how == .refused;
    if (e.turned_down) e.refused +|= 1;
    e.in_until_ms = 0;
    _ = if (e.refused >= ENOUGH) e.wait.failAtLeast(now, REFUSED_MS) else e.wait.fail(now);
    e.why_len = @min(why_not.len, e.why.len);
    @memcpy(e.why[0..e.why_len], why_not[0..e.why_len]);
}

/// A connection came about that took no login.
pub fn reached(spec: []const u8) void {
    const key = keyOf(spec) orelse return;
    const now = clock.nowMs();
    guard.lock();
    defer guard.unlock();
    if (find(key)) |e| cameIn(e, now);
}

fn cameIn(e: *Entry, now: i64) void {
    e.refused = 0;
    e.turned_down = false;
    e.wait.reset();
    e.why_len = 0;
    e.in_until_ms = now + ANSWER_MS;
}

/// Somebody asks for all of them again: as if none had failed.
pub fn forgive() void {
    guard.lock();
    defer guard.unlock();
    for (&entries) |*e| {
        e.refused = 0;
        e.wait.reset();
    }
}

/// Whether `begin` would refuse `who` a dial now.
pub fn held(spec: []const u8, who: Who) bool {
    const key = keyOf(spec) orelse return false;
    const now = clock.nowMs();
    guard.lock();
    defer guard.unlock();
    return if (find(key)) |e| e.holds(who, now) else false;
}

/// Whether the login was refused so often that nothing repeats it by itself.
pub fn givenUp(spec: []const u8) bool {
    const key = keyOf(spec) orelse return false;
    guard.lock();
    defer guard.unlock();
    return if (find(key)) |e| e.refused >= ENOUGH else false;
}

/// Why the last dial failed; "" when it did not, or nobody knows.
pub fn why(spec: []const u8, buf: *[200]u8) []const u8 {
    return copyWhy(spec, buf).text;
}

fn copyWhy(spec: []const u8, buf: *[200]u8) struct { text: []const u8 = "", turned_down: bool = false } {
    const key = keyOf(spec) orelse return .{};
    guard.lock();
    defer guard.unlock();
    const e = find(key) orelse return .{};
    @memcpy(buf[0..e.why_len], e.why[0..e.why_len]);
    return .{ .text = buf[0..e.why_len], .turned_down = e.turned_down };
}

/// Whether the last dial failed because the login was refused.
pub fn turnedDown(spec: []const u8) bool {
    var buf: [200]u8 = undefined;
    return copyWhy(spec, &buf).turned_down;
}

/// That the last dial failed, and why, in a sentence that calls the computer `name`.
pub fn sentence(buf: []u8, spec: []const u8, name: []const u8) []const u8 {
    var why_buf: [200]u8 = undefined;
    const last = copyWhy(spec, &why_buf);
    // Then it is this computer that refuses.
    const we_did = std.mem.startsWith(u8, last.text, "Host key");
    const what = .{ if (last.turned_down and !we_did) "" else "cannot connect to ", name, if (last.turned_down and !we_did) " refused the login" else "" };
    const colon = if (last.text.len > 0) ": " else "";
    return std.fmt.bufPrint(buf, "{s}{s}{s}{s}{s}", what ++ .{ colon, last.text }) catch
        std.fmt.bufPrint(buf, "{s}{s}{s}", what) catch "cannot connect";
}

/// Forget everything (tests).
pub fn reset() void {
    guard.lock();
    defer guard.unlock();
    entries = @splat(.{});
}

const t = std.testing;

/// As if the wait after the last failure were over.
fn waited(spec: []const u8) void {
    find(keyOf(spec).?).?.wait.retry_at_ms = 0;
}

test "after a refusal one more dial is made unasked, and none until somebody gets in" {
    reset();
    defer reset();
    try t.expect(begin("box", .user));
    end("box", .refused, "Permission denied (publickey)");
    var buf: [256]u8 = undefined;
    try t.expectEqualStrings("Box refused the login: Permission denied (publickey)", sentence(&buf, "ssh:box", "Box"));
    // Not at once: a key agent may be being unlocked.
    try t.expect(held("box", .aside) and held("box", .itself) and !givenUp("box") and !begin("box", .itself));
    waited("box");
    try t.expect(!held("box", .aside) and !held("box", .itself) and begin("box", .itself));
    end("box", .refused, "");
    try t.expectEqualStrings("Box refused the login", sentence(&buf, "box", "Box"));
    try t.expect(!begin("box", .unattended));
    waited("box");
    // By any way there: it is the same login.
    for ([_][]const u8{ "box", "udp:box", "ssh:box", "route:box#k3y" }) |spec|
        try t.expect(givenUp(spec) and held(spec, .itself) and held(spec, .aside) and !begin(spec, .itself) and !begin(spec, .aside));
    try t.expect(!givenUp("me@box") and !held("me@box", .aside) and !givenUp("route:box/inner"));
    // Where nobody sees it, there is one now and then.
    try t.expect(begin("box", .unattended));
    end("box", .refused, "");
    try t.expect(!begin("box", .unattended));
    forgive();
    try t.expect(!held("box", .aside) and begin("box", .itself));
    end("box", .refused, "");
    // Who asks gets it, and a success is everybody's.
    try t.expect(begin("ssh:box", .user));
    end("ssh:box", .in, "");
    try t.expect(!held("box", .aside) and !givenUp("box") and begin("box", .itself));
    end("box", .failed, "Connection refused");
    try t.expectEqualStrings("cannot connect to box: Connection refused", sentence(&buf, "box", "box"));
    try t.expect(held("box", .aside) and !begin("box", .aside) and !held("box", .itself) and begin("box", .itself));
    end("box", .refused, "Host key verification failed");
    try t.expectEqualStrings("cannot connect to box: Host key verification failed", sentence(&buf, "box", "box"));
    reached("box");
    try t.expect(!held("box", .aside));
    try t.expectEqualStrings("cannot connect to box", sentence(&buf, "box", "box"));
}

test "many that dial by themselves at once are refused one login" {
    reset();
    defer reset();
    const Server = struct {
        var logins: std.atomic.Value(u32) = .init(0);
        fn dial() void {
            if (!begin("box", .itself)) return;
            _ = logins.fetchAdd(1, .monotonic);
            _ = c.usleep(100_000);
            end("box", .refused, "");
        }
    };
    var threads: [8]std.Thread = undefined;
    for (&threads) |*th| th.* = try std.Thread.spawn(.{}, Server.dial, .{});
    for (threads) |th| th.join();
    try t.expectEqual(@as(u32, 1), Server.logins.load(.monotonic));
}

test "a full table keeps those that failed, and dials the rest" {
    reset();
    defer reset();
    var buf: [16]u8 = undefined;
    for (0..entries.len + 4) |i| {
        const spec = try std.fmt.bufPrint(&buf, "box{d}", .{i});
        try t.expect(begin(spec, .user));
        end(spec, .refused, "");
        try t.expectEqual(i < entries.len, held(spec, .aside));
    }
    try t.expect(held("box0", .aside));
}
