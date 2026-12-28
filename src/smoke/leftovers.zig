//! Which running processes are a rig's own, so that it may end them. The
//! machine also runs the user's daemons and browser helpers under the same
//! names, so a name never counts, nor does a folder somebody's shell once
//! stood in ($PWD, $OLDPWD): only $XDG_RUNTIME_DIR does, when it is the
//! rig's own, `<prefix><pid of the rig>`, or lies in it.

const std = @import("std");
const c = @import("../c.zig").c;
const platform = @import("../util/platform.zig");
const nowMs = @import("../util/clock.zig").nowMs;

/// Whether `dir` is the runtime directory of the rig with pid `owner`, or
/// lies in it.
pub fn belongsTo(prefix: []const u8, owner: c.pid_t, dir: []const u8) bool {
    if (prefix.len == 0 or owner <= 0 or !std.mem.startsWith(u8, dir, prefix)) return false;
    const rest = dir[prefix.len..];
    const digits = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    var buf: [16]u8 = undefined;
    const own = std.fmt.bufPrint(&buf, "{d}", .{owner}) catch return false;
    return std.mem.eql(u8, rest[0..digits], own) and std.mem.indexOf(u8, dir, "/..") == null;
}

/// Whether `pid` was started with an $XDG_RUNTIME_DIR that is `dir` or lies
/// in it.
pub fn startedIn(pid: c.pid_t, dir: []const u8) bool {
    var buf: [256 * 1024]u8 = undefined;
    const env = platform.environOfPid(pid, &buf) orelse return false;
    return runsIn(env, dir);
}

fn runsIn(env: []const u8, dir: []const u8) bool {
    const got = platform.environBlockValue(env, "XDG_RUNTIME_DIR") orelse return false;
    if (dir.len == 0 or !std.mem.startsWith(u8, got, dir)) return false;
    return got.len == dir.len or got[dir.len] == '/';
}

/// The pid of the rig in whose runtime directory `pid` was started, whether
/// that rig still runs or not.
pub fn rigOf(prefix: []const u8, pid: c.pid_t) ?c.pid_t {
    var buf: [256 * 1024]u8 = undefined;
    const env = platform.environOfPid(pid, &buf) orelse return null;
    return rigIn(prefix, env);
}

fn rigIn(prefix: []const u8, env: []const u8) ?c.pid_t {
    const got = platform.environBlockValue(env, "XDG_RUNTIME_DIR") orelse return null;
    if (!std.mem.startsWith(u8, got, prefix)) return null;
    const rest = got[prefix.len..];
    const digits = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const owner = std.fmt.parseInt(c.pid_t, rest[0..digits], 10) catch return null;
    return if (belongsTo(prefix, owner, got)) owner else null;
}

/// Signal every process started in `dir` but this one, and count them; `sig`
/// 0 only counts. Does nothing unless `dir` is this process's own.
pub fn signal(prefix: []const u8, dir: []const u8, sig: c_int) usize {
    const self = c.getpid();
    if (!belongsTo(prefix, self, dir)) return 0;
    var hits: usize = 0;
    var pids: [16384]c.pid_t = undefined;
    for (platform.listPids(&pids)) |pid| {
        if (pid <= 1 or pid == self or !startedIn(pid, dir)) continue;
        if (c.kill(pid, sig) == 0) hits += 1;
    }
    return hits;
}

/// End every process started in `dir` and wait for it. What does not go when
/// asked is killed: a browser helper that shows an alert on macOS hears
/// nothing.
pub fn end(prefix: []const u8, dir: []const u8) void {
    if (signal(prefix, dir, c.SIGTERM) == 0) return;
    const until = nowMs() + 3_000;
    while (nowMs() < until) {
        _ = c.usleep(50_000);
        if (signal(prefix, dir, 0) == 0) return;
    }
    _ = signal(prefix, dir, c.SIGKILL);
}

test "a process runs in a directory by its XDG_RUNTIME_DIR alone" {
    const t = std.testing;
    const dir = "/tmp/sketerm-smoke-x-123";
    try t.expect(runsIn("HOME=/\x00XDG_RUNTIME_DIR=/tmp/sketerm-smoke-x-123\x00", dir));
    try t.expect(runsIn("XDG_RUNTIME_DIR=/tmp/sketerm-smoke-x-123/r\x00", dir));
    for ([_][]const u8{
        "",
        "XDG_RUNTIME_DIR=\x00",
        "XDG_RUNTIME_DIR=/tmp/sketerm-smoke-x-1234\x00",
        "XDG_RUNTIME_DIR=/tmp/sketerm-smoke-x-123-old/r\x00",
        "XDG_RUNTIME_DIR=/run/user/1000\x00PWD=/tmp/sketerm-smoke-x-123\x00",
        "PWD=/\x00OLDPWD=/tmp/sketerm-smoke-x-123\x00XDG_RUNTIME_DIR=/run/user/1000\x00",
    }) |env| try t.expect(!runsIn(env, dir));
    try t.expect(!runsIn("XDG_RUNTIME_DIR=/run/user/1000\x00", ""));
}

test "a process is a dead rig's by its XDG_RUNTIME_DIR, not by where its shell stood" {
    const t = std.testing;
    const prefix = "/tmp/sketerm-smoke-x-";
    try t.expectEqual(@as(?c.pid_t, 123), rigIn(prefix, "PWD=/\x00XDG_RUNTIME_DIR=/tmp/sketerm-smoke-x-123\x00"));
    try t.expectEqual(@as(?c.pid_t, 123), rigIn(prefix, "XDG_RUNTIME_DIR=/tmp/sketerm-smoke-x-123/r\x00"));
    for ([_][]const u8{
        "PWD=/tmp/sketerm-smoke-x-123\x00XDG_RUNTIME_DIR=/run/user/1000\x00",
        "OLDPWD=/tmp/sketerm-smoke-x-123/r\x00XDG_RUNTIME_DIR=/run/user/1000\x00",
        "PWD=/tmp/sketerm-smoke-x-123\x00OLDPWD=/tmp/sketerm-smoke-x-123\x00",
        "XDG_RUNTIME_DIR=/tmp/sketerm-smoke-x-123-old\x00",
        "XDG_RUNTIME_DIR=/tmp/sketerm-smoke-x-123/../../run\x00",
        "XDG_RUNTIME_DIR=/tmp/sketerm-smoke-x-\x00",
        "XDG_RUNTIME_DIR=/tmp/sketerm-smoke-x-+123\x00",
        "XDG_RUNTIME_DIR=/home/me/tmp/sketerm-smoke-x-123\x00",
        "",
    }) |env| try t.expectEqual(@as(?c.pid_t, null), rigIn(prefix, env));
}

test "a directory is a rig's own only with the rig's pid in it" {
    const t = std.testing;
    const prefix = "/tmp/sketerm-smoke-x-";
    try t.expect(belongsTo(prefix, 123, "/tmp/sketerm-smoke-x-123"));
    try t.expect(belongsTo(prefix, 123, "/tmp/sketerm-smoke-x-123/r"));
    for ([_][]const u8{ "", "/", "/tmp", prefix, prefix ++ "12", prefix ++ "1234", prefix ++ "123-old", prefix ++ "123/../../run", "/run/user/1000" }) |dir|
        try t.expect(!belongsTo(prefix, 123, dir));
    try t.expect(!belongsTo("", 123, "123"));
    try t.expect(!belongsTo(prefix, 0, prefix ++ "0"));
}

test "nothing is signalled for a directory that is not this process's" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 0), signal("/tmp/sketerm-smoke-x-", "", 0));
    try t.expectEqual(@as(usize, 0), signal("", "", 0));
    try t.expectEqual(@as(usize, 0), signal("/", "/tmp", 0));
}
