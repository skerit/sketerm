//! A long rig in parts. Each part is the same program with one
//! `<ENV>_<PART>_ONLY` set: a daemon, a display and a window of its own. The
//! run without such a variable starts every part, a few side by side, and
//! goes on after a failure, so one run names all that is broken. For
//! smoke-e2e, whose ENV is SKETERM_SMOKE_E2E:
//!
//!   SKETERM_SMOKE_E2E=FILES,EDITOR_OPS   only the parts whose names begin so
//!   SKETERM_SMOKE_E2E=rest               only what did not pass last time
//!   SKETERM_SMOKE_JOBS=2                 how many at once
//!
//! A part's output is in zig-out/<rig>/<PART>.log.
//!
//! The whole round (dist/round.py) starts the parts itself and reads their
//! names off `--list-parts` (many.zig), for which SUITE must be `pub`.

const std = @import("std");
const c = @import("../c.zig").c;
const clock = @import("../util/clock.zig");
const platform = @import("../util/platform.zig");

pub const Suite = struct {
    rig: []const u8,
    env: []const u8,
    /// The slowest first, so that none is still busy when the others are
    /// done. What one part runs is not in another.
    parts: []const [:0]const u8,
    /// What a failing part prints before the reason.
    mark: []const u8,
    /// The parts that measure time: dist/round.py runs nothing beside one.
    alone: []const []const u8 = &.{},
};

/// Past any part on a machine at three times its processors' work.
const PART_LIMIT_MS: i64 = 20 * 60_000;
const DEFAULT_JOBS = 4;
const MAX_JOBS = 16;

var stopped: std.atomic.Value(bool) = .init(false);

fn onStop(_: c_int) callconv(.c) void {
    stopped.store(true, .release);
}

/// Whether this process is the one that starts the parts.
pub fn wanted(comptime suite: Suite) bool {
    var i: usize = 0;
    while (std.c.environ[i]) |entry| : (i += 1) {
        const name = std.mem.sliceTo(entry, '=');
        if (std.mem.startsWith(u8, name, suite.env ++ "_") and std.mem.endsWith(u8, name, "_ONLY")) return false;
    }
    return true;
}

const Running = struct { part: usize, pid: c.pid_t, started: i64 };

pub fn run(comptime suite: Suite, argv: []const [*:0]const u8) u8 {
    const parts = suite.parts;
    const dir = "zig-out/" ++ suite.rig;
    _ = c.setvbuf(platform.stdout(), null, c._IOLBF, 0);
    _ = c.signal(c.SIGINT, onStop);
    _ = c.signal(c.SIGTERM, onStop);
    _ = c.mkdir("zig-out", 0o755);
    _ = c.mkdir(dir, 0o755);
    const choice: []const u8 = if (c.getenv(suite.env ++ "")) |v| std.mem.span(v) else "";
    const rest = std.mem.eql(u8, choice, "rest");
    var passed_buf: [4096]u8 = undefined;
    const passed = if (rest) readPassed(dir ++ "/passed", &passed_buf) else "";
    if (choice.len == 0) _ = c.unlink(dir ++ "/passed");

    var todo: [suite.parts.len]usize = undefined;
    var n_todo: usize = 0;
    for (parts, 0..) |name, i| {
        if (if (rest) !lists(passed, '\n', name) else choice.len == 0 or chosen(choice, name)) {
            todo[n_todo] = i;
            n_todo += 1;
        }
    }
    if (n_todo == 0) {
        _ = c.printf(suite.rig ++ ": nothing to run\n");
        return if (rest) 0 else 1;
    }

    const jobs = @min(MAX_JOBS, @max(1, if (c.getenv("SKETERM_SMOKE_JOBS")) |v| std.fmt.parseInt(usize, std.mem.span(v), 10) catch DEFAULT_JOBS else DEFAULT_JOBS));
    const began = clock.nowMs();
    var active: [MAX_JOBS]?Running = @splat(null);
    var next: usize = 0;
    var done: usize = 0;
    var failed: usize = 0;
    while (done < n_todo and !stopped.load(.acquire)) {
        for (active[0..jobs]) |*slot| {
            if (slot.* == null and next < n_todo) {
                slot.* = start(suite, todo[next], argv) orelse return 1;
                next += 1;
            }
        }
        for (active[0..jobs]) |*slot| {
            const it = slot.* orelse continue;
            var status: c_int = 0;
            const late = clock.nowMs() - it.started > PART_LIMIT_MS;
            if (late) _ = c.kill(it.pid, c.SIGTERM);
            if (c.waitpid(it.pid, &status, if (late) 0 else c.WNOHANG) != it.pid) continue;
            slot.* = null;
            done += 1;
            const name = parts[it.part];
            const seconds: c_int = @intCast(@divTrunc(clock.nowMs() - it.started, 1000));
            if (status == 0) {
                _ = c.printf(suite.rig ++ ": ok   %3d s  %s\n", seconds, name.ptr);
                notePassed(dir ++ "/passed", name);
            } else {
                failed += 1;
                var why_buf: [600]u8 = undefined;
                const why = failureOf(suite, name, &why_buf);
                _ = c.printf(suite.rig ++ ": FAIL %3d s  %s: %.*s\n", seconds, name.ptr, @as(c_int, @intCast(why.len)), why.ptr);
            }
        }
        _ = c.usleep(100_000);
    }
    for (active[0..jobs]) |slot| if (slot) |it| {
        _ = c.kill(it.pid, c.SIGTERM);
        _ = c.waitpid(it.pid, null, 0);
    };
    const total: c_int = @intCast(@divTrunc(clock.nowMs() - began, 1000));
    if (stopped.load(.acquire)) {
        _ = c.printf(suite.rig ++ ": stopped after %d s\n", total);
        return 1;
    }
    _ = c.printf(suite.rig ++ ": %zu parts in %d s, %zu failed%s\n", n_todo, total, failed, @as([*:0]const u8, if (failed > 0) " (" ++ suite.env ++ "=rest runs those again; logs in " ++ dir ++ ")" else ""));
    return if (failed > 0) 1 else 0;
}

fn start(comptime suite: Suite, part: usize, argv: []const [*:0]const u8) ?Running {
    const pid = c.fork();
    if (pid < 0) return null;
    if (pid == 0) {
        platform.dieWithParent();
        var buf: [128]u8 = undefined;
        const log = std.fmt.bufPrintSentinel(&buf, "zig-out/" ++ suite.rig ++ "/{s}.log", .{suite.parts[part]}, 0) catch c._exit(126);
        const fd = c.open(log.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c_uint, 0o644));
        if (fd < 0 or c.dup2(fd, 1) < 0 or c.dup2(fd, 2) < 0) c._exit(126);
        if (fd > 2) _ = c.close(fd);
        const only = std.fmt.bufPrintSentinel(&buf, suite.env ++ "_{s}_ONLY", .{suite.parts[part]}, 0) catch c._exit(126);
        _ = c.setenv(only.ptr, "1", 1);
        _ = c.setenv("SKETERM_SMOKE_PART", suite.parts[part].ptr, 1); // for dist/coverage.c
        _ = c.signal(c.SIGINT, null);
        _ = c.signal(c.SIGTERM, null);
        // The process's own argv: a null follows the last one.
        var self_buf: [4096:0]u8 = undefined;
        const self = platform.selfExecPathZ(&self_buf) orelse c._exit(126);
        _ = c.execv(self.ptr, @ptrCast(@constCast(argv.ptr)));
        c._exit(127);
    }
    return .{ .part = part, .pid = pid, .started = clock.nowMs() };
}

/// `choice` is a comma-separated list of beginnings.
fn chosen(choice: []const u8, name: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, choice, ", ");
    while (it.next()) |begin| if (std.mem.startsWith(u8, name, begin)) return true;
    return false;
}

fn lists(text: []const u8, separator: u8, name: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, text, separator);
    while (it.next()) |line| if (std.mem.eql(u8, line, name)) return true;
    return false;
}

fn readPassed(path: [*:0]const u8, buf: []u8) []const u8 {
    const f = c.fopen(path, "rb") orelse return "";
    defer _ = c.fclose(f);
    return buf[0..c.fread(buf.ptr, 1, buf.len, f)];
}

fn notePassed(path: [*:0]const u8, name: [:0]const u8) void {
    const f = c.fopen(path, "ab") orelse return;
    defer _ = c.fclose(f);
    _ = c.fprintf(f, "%s\n", name.ptr);
}

/// The part's own last FAIL line.
fn failureOf(comptime suite: Suite, name: []const u8, out: []u8) []const u8 {
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "zig-out/" ++ suite.rig ++ "/{s}.log", .{name}, 0) catch return "";
    const f = c.fopen(path.ptr, "rb") orelse return "no log";
    defer _ = c.fclose(f);
    const mark = suite.mark;
    var line: [4096]u8 = undefined;
    var len: usize = 0;
    while (c.fgets(&line, line.len, f) != null) {
        const text = std.mem.trimEnd(u8, std.mem.sliceTo(&line, 0), "\n");
        const at = std.mem.indexOf(u8, text, mark) orelse continue;
        len = @min(out.len, text.len - at - mark.len);
        @memcpy(out[0..len], text[at + mark.len ..][0..len]);
    }
    return if (len == 0) "it ended without saying why" else out[0..len];
}
