//! Broker-restart stage (`zig build smoke-broker`): session workers
//! survive their broker, and the next broker adopts them.
//!
//! Against its own broker on its own socket it spawns a shell and a
//! second one that runs a line it marked, puts state in the first (a
//! variable), keeps one client attached throughout, and then replaces
//! the broker twice:
//!   1. a graceful upgrade: `quit_idle` + `handover` retires the broker
//!      while it holds both sessions, and a fresh broker adopts them;
//!   2. a crash: the broker is SIGKILLed and a fresh one adopts them.
//! After each, the still-attached client keeps working, a NEW client
//! reattaches through the new broker, and the shell expands the variable
//! set before the first restart (so it is the same shell, not a respawn).
//! The new broker also lists what the old one did of both sessions, the
//! line that still runs in the second included.
//! Then the backstops: an adopted worker obeys kill, an explicit
//! `.shutdown` still ends every session, and an orphan whose broker was
//! SIGKILLed under a harness that then exits is reaped by the lifetime
//! fence even though no broker ever adopts it.
//!
//! Must run before the rig starts any thread: it forks brokers.

const std = @import("std");
const c = @import("c.zig").c;
const lifetime = @import("util/lifetime.zig");
const nowMs = @import("util/clock.zig").nowMs;
const muxrig = @import("smoke/muxrig.zig");
const client_mod = @import("mux/client.zig");
const daemon_mod = @import("mux/daemon.zig");

const RIG = "smoke-handover";

fn fail(comptime msg: []const u8) noreturn {
    std.debug.print(RIG ++ ": FAIL: " ++ msg ++ "\n", .{});
    std.process.exit(1);
}

fn connect(allocator: std.mem.Allocator, sock: []const u8) client_mod.Conn {
    const conn = client_mod.Conn.connect(allocator, sock) catch fail("connect");
    return client_mod.Conn.probe(allocator, conn) catch fail("probe");
}

const Viewer = muxrig.Viewer(RIG);

const Listing = struct {
    daemon_pid: c.pid_t = 0,
    machine: struct { boot_ms: i64 = 0 } = .{},
    sessions: []struct { name: []const u8 = "", pid: i32 = 0, argv: []const []const u8 = &.{}, started_ms: i64 = 0, command: []const u8 = "" } = &.{},
};

/// What a broker lists of two sessions: their child pids (0 = not listed),
/// of the first when it was started and how many words its command has,
/// and of the second whether `SECOND_LINE` runs.
const Found = struct { a: i32 = 0, b: i32 = 0, daemon: c.pid_t, boot_ms: i64, started_ms: i64 = 0, argc: usize = 0, b_runs: bool = false };

/// The line typed in the second session, a plain `sh` that is made to mark its prompt and that
/// line as one with shell integration does.
const SECOND_LINE = "cat -u";
const SECOND_PS1 = "PS1=\x1b]133;A\x07$ ";
const SECOND_TYPED = "printf '\\033]133;C;cmdline_url=cat%%20-u\\007'; " ++ SECOND_LINE ++ "\n";

fn listed(allocator: std.mem.Allocator, sock: []const u8, a: []const u8, b: []const u8) Found {
    var conn = connect(allocator, sock);
    defer conn.deinit();
    conn.sendFrame(.list, "") catch fail("list send");
    const f = conn.recvExpectFor(&.{.welcome}, 10_000) catch fail("list reply");
    defer f.deinit(allocator);
    const parsed = std.json.parseFromSlice(Listing, allocator, f.payload, .{ .ignore_unknown_fields = true }) catch fail("list parse");
    defer parsed.deinit();
    var out = Found{ .daemon = parsed.value.daemon_pid, .boot_ms = parsed.value.machine.boot_ms };
    for (parsed.value.sessions) |s| {
        if (std.mem.eql(u8, s.name, a)) {
            out.a = s.pid;
            out.started_ms = s.started_ms;
            out.argc = s.argv.len;
        }
        if (std.mem.eql(u8, s.name, b)) {
            out.b = s.pid;
            out.b_runs = std.mem.eql(u8, s.command, SECOND_LINE);
        }
    }
    return out;
}

/// `listed` once the second session's line is in it, which a worker tells its broker by itself.
fn listedRunning(allocator: std.mem.Allocator, sock: []const u8, comptime what: []const u8) Found {
    const deadline = nowMs() + 5_000;
    while (true) {
        const l = listed(allocator, sock, "keep", "second");
        if (l.b_runs) return l;
        if (nowMs() > deadline) fail(what ++ ": the line that runs in the second session is not listed");
        _ = c.usleep(20_000);
    }
}

fn alive(pid: i32) bool {
    return pid > 0 and c.kill(pid, 0) == 0;
}

/// A fresh broker must list both sessions as `before` had them: the SAME
/// child pids, command and start, on a computer that did not restart.
fn expectAdopted(allocator: std.mem.Allocator, sock: []const u8, broker: c.pid_t, before: Found, comptime what: []const u8) void {
    const l = listedRunning(allocator, sock, what);
    if (l.daemon != broker) fail(what ++ ": list not answered by the new broker");
    if (l.a != before.a) fail(what ++ ": the first session was not adopted (or is a different process)");
    if (l.b != before.b) fail(what ++ ": the second session was not adopted");
    if (l.argc != before.argc or l.started_ms != before.started_ms) fail(what ++ ": what the session was started with, or when, was lost");
    if (l.boot_ms != before.boot_ms) fail(what ++ ": the computer reads as restarted");
}

pub fn run(allocator: std.mem.Allocator) void {
    var path_buf: [128]u8 = undefined;
    const sock = std.fmt.bufPrint(&path_buf, "/tmp/sketerm-ho-{d}/mux.sock", .{c.getpid()}) catch unreachable;

    const a_pid = muxrig.forkBroker(RIG, sock);
    {
        var conn = connect(allocator, sock);
        defer conn.deinit();
        if (!conn.caps.worker_handover) fail("broker does not advertise worker_handover");
        conn.sendJson(.spawn, .{
            .name = "keep",
            .argv = [_][]const u8{ "sh", "-i" },
            .rows = @as(u16, 24),
            .cols = @as(u16, 100),
        }) catch fail("spawn shell");
        (conn.recvExpectFor(&.{.ok}, 10_000) catch fail("spawn shell ok")).deinit(allocator);
        conn.sendJson(.spawn, .{
            .name = "second",
            .argv = [_][]const u8{ "sh", "-i" },
            .env = [_][]const u8{SECOND_PS1},
            .rows = @as(u16, 24),
            .cols = @as(u16, 80),
        }) catch fail("spawn second shell");
        (conn.recvExpectFor(&.{.ok}, 10_000) catch fail("spawn second shell ok")).deinit(allocator);
        const v = Viewer.attach(allocator, sock, "second");
        defer v.deinit();
        v.awaitPrompt("second shell");
        v.input(SECOND_TYPED);
    }
    const holder = Viewer.attach(allocator, sock, "keep");
    defer holder.deinit();
    holder.expect("HVX=HV-STATE-91; echo ${HVX}Z\n", "HV-STATE-91Z", "shell state");
    const before = listedRunning(allocator, sock, "before any restart");
    const shell_pid = before.a;
    const second_pid = before.b;
    if (!alive(shell_pid) or !alive(second_pid)) fail("session child pids not listed");
    if (before.argc != 2 or before.started_ms == 0 or before.boot_ms == 0) fail("command, start or boot time not listed");

    // ── 1. graceful upgrade: hand over, then a new broker adopts ──
    {
        var conn = connect(allocator, sock);
        defer conn.deinit();
        conn.sendJson(.quit_idle, .{ .handover = true }) catch fail("handover send");
        const f = conn.recvExpectFor(&.{.ok}, 5_000) catch fail("handover reply");
        defer f.deinit(allocator);
        if (std.mem.indexOf(u8, f.payload, "\"ok\":true") == null) {
            std.debug.print(RIG ++ ": handover reply: {s}\n", .{f.payload});
            fail("broker refused a handover it should grant");
        }
    }
    muxrig.waitBroker(RIG, a_pid, 10_000);
    if (!alive(shell_pid) or !alive(second_pid)) fail("handover: a session died with its broker");
    holder.expect("echo ${HVX}Y\n", "HV-STATE-91Y", "handover: attached client while no broker runs");
    const b_pid = muxrig.forkBroker(RIG, sock);
    expectAdopted(allocator, sock, b_pid, before, "handover");
    {
        const v = Viewer.attach(allocator, sock, "keep");
        defer v.deinit();
        v.expect("echo ${HVX}W\n", "HV-STATE-91W", "handover: reattach through the new broker");
    }
    holder.expect("echo ${HVX}X\n", "HV-STATE-91X", "handover: attached client after adoption");
    std.debug.print(RIG ++ ": graceful upgrade handover + adoption + reattach ok\n", .{});

    // ── 2. crash: SIGKILL the broker, a new one adopts ──
    _ = c.kill(b_pid, c.SIGKILL);
    var st: c_int = 0;
    _ = c.waitpid(b_pid, &st, 0);
    if (!alive(shell_pid) or !alive(second_pid)) fail("sigkill: a session died with its broker");
    holder.expect("echo ${HVX}V\n", "HV-STATE-91V", "sigkill: attached client while no broker runs");
    const c_pid = muxrig.forkBroker(RIG, sock);
    expectAdopted(allocator, sock, c_pid, before, "sigkill");
    {
        const v = Viewer.attach(allocator, sock, "keep");
        defer v.deinit();
        v.expect("echo ${HVX}U\n", "HV-STATE-91U", "sigkill: reattach through the new broker");
    }
    std.debug.print(RIG ++ ": broker SIGKILL + adoption + reattach ok\n", .{});

    // ── an adopted worker obeys kill; an explicit shutdown still ends
    // every session ──
    {
        var conn = connect(allocator, sock);
        defer conn.deinit();
        conn.sendJson(.kill, .{ .name = "second" }) catch fail("kill send");
        (conn.recvExpectFor(&.{.ok}, 5_000) catch fail("kill ok")).deinit(allocator);
    }
    var waited: usize = 0;
    while (waited < 250 and (alive(second_pid) or listed(allocator, sock, "keep", "second").b != 0)) : (waited += 1) _ = c.usleep(20_000);
    if (alive(second_pid)) fail("kill: adopted worker's session survived kill");
    if (listed(allocator, sock, "keep", "second").b != 0) fail("kill: adopted worker still listed");
    {
        var conn = client_mod.Conn.connect(allocator, sock) catch fail("shutdown connect");
        defer conn.deinit();
        conn.sendFrame(.shutdown, "") catch fail("shutdown send");
    }
    muxrig.waitBroker(RIG, c_pid, 10_000);
    waited = 0;
    while (waited < 250 and alive(shell_pid)) : (waited += 1) _ = c.usleep(20_000);
    if (alive(shell_pid)) fail("shutdown: the adopted session outlived an explicit shutdown");
    std.debug.print(RIG ++ ": adopted kill + shutdown end sessions ok\n", .{});

    orphanReapedByFence(allocator);
    muxrig.tidy(RIG, std.fs.path.dirname(sock).?);
    std.debug.print(RIG ++ ": orphan reaped by the lifetime fence ok\n", .{});
}

/// A sub-harness with its OWN fence forks a broker, spawns a session,
/// SIGKILLs the broker and exits. Nobody adopts the orphan; the fence
/// must still end it.
fn orphanReapedByFence(allocator: std.mem.Allocator) void {
    var report: [2]c_int = undefined;
    if (c.pipe(&report) != 0) fail("report pipe");
    const sub = c.fork();
    if (sub < 0) fail("fork sub-harness");
    if (sub == 0) {
        _ = c.close(report[0]);
        // Not the rig's fence owner any more; own a fresh fence instead.
        lifetime.dropWriteEnd();
        var fence: [2]c_int = undefined;
        if (c.pipe(&fence) != 0) c._exit(10);
        _ = c.fcntl(fence[1], c.F_SETFD, c.FD_CLOEXEC);
        var num: [16:0]u8 = undefined;
        const s = std.fmt.bufPrintSentinel(&num, "{d}", .{fence[0]}, 0) catch unreachable;
        _ = c.setenv(lifetime.ENV, s.ptr, 1);
        var path_buf: [128]u8 = undefined;
        const sock = std.fmt.bufPrint(&path_buf, "/tmp/sketerm-ho-{d}/mux.sock", .{c.getpid()}) catch unreachable;
        const broker = c.fork();
        if (broker < 0) c._exit(11);
        if (broker == 0) {
            _ = c.close(fence[1]);
            @import("util/platform.zig").ignoreSigpipe();
            const d = daemon_mod.Daemon.init(std.heap.c_allocator, sock) catch c._exit(12);
            d.lifetime_fd = lifetime.inherited() catch c._exit(13);
            d.run() catch c._exit(14);
            c._exit(0);
        }
        var tries: usize = 0;
        var conn = while (tries < 250) : (tries += 1) {
            if (client_mod.Conn.connect(std.heap.c_allocator, sock)) |cn| {
                break client_mod.Conn.probe(std.heap.c_allocator, cn) catch c._exit(15);
            } else |_| {}
            _ = c.usleep(20_000);
        } else c._exit(16);
        conn.sendJson(.spawn, .{
            .name = "orphan",
            .argv = [_][]const u8{ "sh", "-c", "sleep 60" },
            .rows = @as(u16, 24),
            .cols = @as(u16, 80),
        }) catch c._exit(17);
        const ok = conn.recvExpectFor(&.{.ok}, 10_000) catch c._exit(18);
        const Pid = struct { pid: i32 = 0 };
        const parsed = std.json.parseFromSlice(Pid, std.heap.c_allocator, ok.payload, .{ .ignore_unknown_fields = true }) catch c._exit(19);
        const child = parsed.value.pid;
        conn.deinit();
        _ = c.kill(broker, c.SIGKILL);
        var st: c_int = 0;
        _ = c.waitpid(broker, &st, 0);
        _ = c.usleep(300_000);
        // The orphan must still be alive here: only the fence may end it.
        if (c.kill(child, 0) != 0) c._exit(20);
        _ = c.write(report[1], std.mem.asBytes(&child), @sizeOf(i32));
        c._exit(0); // closes the fence's only write end
    }
    _ = c.close(report[1]);
    var child: i32 = 0;
    const n = c.read(report[0], std.mem.asBytes(&child), @sizeOf(i32));
    _ = c.close(report[0]);
    var st: c_int = 0;
    _ = c.waitpid(sub, &st, 0);
    if (!c.WIFEXITED(st) or c.WEXITSTATUS(st) != 0) {
        std.debug.print(RIG ++ ": sub-harness exit status {d}\n", .{if (c.WIFEXITED(st)) c.WEXITSTATUS(st) else 255});
        fail("orphan sub-harness failed (status 20 = the orphan died with its broker)");
    }
    if (n != @sizeOf(i32) or child <= 0) fail("orphan sub-harness reported no session");
    var waited: usize = 0;
    while (waited < 250 and alive(child)) : (waited += 1) _ = c.usleep(20_000);
    if (alive(child)) {
        _ = c.kill(child, c.SIGKILL);
        fail("orphaned worker outlived its harness's lifetime fence");
    }
    var dir_buf: [64]u8 = undefined;
    muxrig.tidy(RIG, std.fmt.bufPrint(&dir_buf, "/tmp/sketerm-ho-{d}", .{sub}) catch unreachable);
    _ = allocator;
}
