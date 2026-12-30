//! Version-skew gate (`zig build test-skew`, a dependency of `test` and
//! `test-core`): real OLD `sketerm-mux` binaries against this build.
//!
//! `dist/test-skew.sh` builds every commit of `dist/skew-baselines.txt`
//! once per machine and passes `<head sketerm-mux> (<sha> <old binary>)...`.
//! Per baseline, each direction on its own short socket and XDG dirs:
//!   forward: the OLD broker spawns a shell session (an old worker) that
//!     prints a marker; this build's client attaches GUI-kind through it,
//!     then hands it over with `upgradeStaleIdle` (exactly the GUI's
//!     upgrade path); this build's sketerm-mux starts on the same socket
//!     and must adopt the old worker (same child pid); a GUI-kind attach
//!     advertising this build's maxima must restore a snapshot holding
//!     the marker and echo typed input; the doctor probe
//!     (`attachprobe.probeAt`) must say `attached`; `.shutdown` must end
//!     the adopted session.
//!     Asked for the whole computer's list, a worker from before 0.2.7
//!     gives its own.
//!   reverse: the roles swapped. This build's broker and worker hand over
//!     (`quit_idle` + `handover` sent directly: both carry the dev build
//!     id, so `upgradeStaleIdle` correctly sees nothing stale), the OLD
//!     broker adopts this build's worker, and the same attach, probe and
//!     shutdown checks run through it. A broker from before 0.2.7 leaves the
//!     worker's question for the whole computer unanswered; its own list follows.
//!
//!   refused cut: this build leaves the record of a cut whose target refused a
//!     write (`fsjournal.Refused`). The old daemon must not delete its source at
//!     Retry, nor this build after that; without the mark it does.
//!
//!   peer mail: this build's sessions on the old daemon, an old server on this
//!     build's, a mailbox that goes from one to the other and back, and a link
//!     between the two, either way round. Mail arrives, nothing is asked back
//!     of who cannot, and nobody is told that it was.
//!
//! Not exercised, with a printed SKIP: an OLD CLIENT attaching. The old
//! GUI needs its commit's GTK build, and an old sketerm-mux has no
//! attaching client of its own. What an old client would make the old
//! broker hand this build's worker is its own (lower) negotiated
//! version, which the reverse attach already gets, since the old broker
//! caps what it negotiates to its own build; how an old client parses
//! this build's worker's frames is what stays uncovered.
//!
//! On macOS the old builds have two faults of their own, fixed since, and
//! the rig lives with exactly those. Their broker loses most of the sockets
//! it hands over (`platform.sockets_die_in_transit`): a client is dropped,
//! and a worker refuses the offer, which comes again 2 s later. So a client
//! dropped on its way through an old broker is sent again (`Retry`), and an
//! old broker's adoption may take `OLD_ADOPT_MS`; what either needed is
//! printed. Nothing else is tried twice: a refusal, silence, or anything
//! this build's broker does counts at once. Their worker can miss its
//! broker's exit while it reports something (`platform.controlPeerGone`),
//! so nothing is left to report when the handover starts (`OLD_QUIET_MS`).
//!
//! Every daemon is exec'd by explicit path (never the installed one) and
//! fenced by `lifetime`, so all of them retire with this process; the
//! only kills are of brokers this process started, by exact pid.

const std = @import("std");
const c = @import("c.zig").c;
const lifetime = @import("util/lifetime.zig");
const platform = @import("util/platform.zig");
const pathz = @import("util/pathz.zig");
const nowMs = @import("util/clock.zig").nowMs;
const unsetEnv = @import("util/env.zig").unset;
const muxrig = @import("smoke/muxrig.zig");
const client_mod = @import("mux/client.zig");
const mux_cli = @import("ipc/mux_cli.zig");
const wire = @import("mux/wire.zig");
const upgrade = @import("mux/upgrade.zig");
const attachprobe = @import("mux/attachprobe.zig");
const fsjournal = @import("mux/fsjournal.zig");
const fsdrive = @import("ipc/fsdrive.zig");
const Daemon = @import("mux/daemon.zig").Daemon;
const peerclient = @import("mux/peerclient.zig");
const peeraddr = @import("ipc/peeraddr.zig");
const vocab = @import("agent/vocab.zig");

const RIG = "test-skew";
const alive = muxrig.alive;
const SESSION = "skew";
const STEP_MS: i64 = 10_000;
/// How much longer an old broker may take to adopt a worker. This is no
/// normal time: it offers every 2 s, and an offer arrives only when the
/// worker takes it within microseconds. Measured on an 8-core Mac at a load
/// average of 18 to 38: mostly 2 to 30 s, and twice not in 70 s; at 100 to
/// 500 it was 2 to 67 s and once 128 s. This build's took 5 to 28 ms, and gets no
/// more than `STEP_MS`. A broker that does not answer at all still fails
/// after that too; how long an adoption took is printed, since a passing run
/// may hide a slow one.
const OLD_ADOPT_MS: i64 = if (platform.is_macos) 240_000 else 0;
/// How long an old broker may go on losing one client: one more try was
/// enough whenever it was measured.
const OLD_DROP_MS: i64 = if (platform.is_macos) 30_000 else 0;
/// How long an old worker gets to report its last viewer's exit.
const OLD_QUIET_MS: u32 = if (platform.is_macos) 500 else 0;

/// What the run is doing now, named by every failure.
var where_buf: [160]u8 = undefined;
var where_len: usize = 0;
/// The current world's dir: a failure dumps its mux.log, then removes it.
var world_dir_buf: [64]u8 = undefined;
var world_dir_len: usize = 0;

fn step(comptime fmt: []const u8, args: anytype) void {
    const s = std.fmt.bufPrint(&where_buf, fmt, args) catch where_buf[0..];
    where_len = s.len;
    std.debug.print(RIG ++ ": {s}\n", .{s});
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(RIG ++ ": FAIL [{s}]: " ++ fmt ++ "\n", .{where_buf[0..where_len]} ++ args);
    dumpLogTail();
    if (world_dir_len > 0) pathz.removeTree(world_dir_buf[0..world_dir_len]);
    std.process.exit(1);
}

/// The last few KiB of the isolated daemons' shared mux.log.
fn dumpLogTail() void {
    if (world_dir_len == 0) return;
    var path_buf: [320:0]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/state/sketerm/mux.log", .{world_dir_buf[0..world_dir_len]}, 0) catch return;
    const fd = c.open(path.ptr, c.O_RDONLY);
    if (fd < 0) return;
    defer _ = c.close(fd);
    const size = c.lseek(fd, 0, c.SEEK_END);
    if (size < 0) return;
    const want: c.off_t = @min(size, 6144);
    _ = c.lseek(fd, size - want, c.SEEK_SET);
    var buf: [6144]u8 = undefined;
    const n = c.read(fd, &buf, @intCast(want));
    if (n <= 0) return;
    std.debug.print(RIG ++ ": --- tail of {s} ---\n{s}\n" ++ RIG ++ ": --- end of mux.log ---\n", .{ path, buf[0..@intCast(n)] });
}

fn setenvZ(name: [*:0]const u8, value: []const u8) void {
    var buf: [512:0]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{value}, 0) catch fail("env value too long", .{});
    if (c.setenv(name, z.ptr, 1) != 0) fail("setenv", .{});
}

fn mkdirZ(path: []const u8) void {
    var buf: [512:0]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch fail("path too long", .{});
    if (c.mkdir(z.ptr, 0o700) != 0 and std.posix.errno(-1) != .EXIST) fail("mkdir {s}", .{path});
}

/// One direction's private world: a short socket path and its own XDG dirs.
const World = struct {
    dir_buf: [64]u8 = undefined,
    dir_len: usize = 0,
    sock_buf: [96]u8 = undefined,
    sock_len: usize = 0,

    fn dir(w: *const World) []const u8 {
        return w.dir_buf[0..w.dir_len];
    }

    fn sock(w: *const World) []const u8 {
        return w.sock_buf[0..w.sock_len];
    }

    /// Short on purpose: sockaddr_un caps the socket path near 108 bytes.
    fn init(w: *World, n: usize) void {
        w.dir_len = (std.fmt.bufPrint(&w.dir_buf, "/tmp/skw-{d}-{d}", .{ c.getpid(), n }) catch unreachable).len;
        w.sock_len = (std.fmt.bufPrint(&w.sock_buf, "{s}/sketerm/mux.sock", .{w.dir()}) catch unreachable).len;
        pathz.removeTree(w.dir());
        mkdirZ(w.dir());
        var buf: [128]u8 = undefined;
        inline for (.{ .{ "XDG_STATE_HOME", "state" }, .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_CACHE_HOME", "cache" }, .{ "XDG_DATA_HOME", "data" } }) |kv| {
            const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ w.dir(), kv[1] }) catch unreachable;
            mkdirZ(p);
            setenvZ(kv[0], p);
        }
        setenvZ("XDG_RUNTIME_DIR", w.dir());
        @memcpy(world_dir_buf[0..w.dir_len], w.dir());
        world_dir_len = w.dir_len;
    }

    fn deinit(w: *World) void {
        pathz.removeTree(w.dir());
        world_dir_len = 0;
    }
};

fn connect(allocator: std.mem.Allocator, sock: []const u8) client_mod.Conn {
    return client_mod.Conn.connectProbed(allocator, sock) catch |err| fail("connect and hello: {s}", .{@errorName(err)});
}

const Listed = struct {
    pid: i32 = 0,
    origin_id: [64]u8 = undefined,
    origin_len: usize = 0,
    daemon: c.pid_t = 0,
    /// The reply tells of the computer, and of the session what it was
    /// started with, when, and which command line runs in it
    /// (`capabilities.machine_facts`).
    machine: bool = false,
    argc: usize = 0,
    started_ms: i64 = 0,
    command: bool = false,
    /// The broker took the worker's metadata, which alone names the folder.
    told: bool = false,
};

/// The listing of `SESSION` (pid 0 when it is not listed) and the answering daemon's pid.
fn listed(allocator: std.mem.Allocator, sock: []const u8) Listed {
    var conn = connect(allocator, sock);
    defer conn.deinit();
    conn.sendFrame(.list, "") catch |err| fail("list send: {s}", .{@errorName(err)});
    const f = conn.recvExpectFor(&.{.welcome}, STEP_MS) catch |err| fail("list reply: {s}", .{@errorName(err)});
    defer f.deinit(allocator);
    const Listing = struct {
        daemon_pid: c.pid_t = 0,
        sessions: []struct { name: []const u8 = "", pid: i32 = 0, origin_id: []const u8 = "" } = &.{},
    };
    const parsed = std.json.parseFromSlice(Listing, allocator, f.payload, .{ .ignore_unknown_fields = true }) catch fail("list parse: {s}", .{f.payload});
    defer parsed.deinit();
    var out = Listed{ .daemon = parsed.value.daemon_pid };
    // The structs every client reads the reply with, whichever build wrote it.
    const client = std.json.parseFromSlice(mux_cli.Welcome, allocator, f.payload, .{ .ignore_unknown_fields = true }) catch fail("the client cannot read this list: {s}", .{f.payload});
    defer client.deinit();
    out.machine = client.value.machine != null;
    if (out.machine != conn.caps.machine_facts) fail("machine_facts is advertised {} and the list has a machine {}", .{ conn.caps.machine_facts, out.machine });
    for (client.value.sessions) |s| if (std.mem.eql(u8, s.name, SESSION)) {
        out.argc = s.argv.len;
        out.started_ms = s.started_ms;
        out.command = s.command.len > 0;
        out.told = s.cwd.len > 0;
    };
    for (parsed.value.sessions) |s| {
        if (!std.mem.eql(u8, s.name, SESSION)) continue;
        out.pid = s.pid;
        out.origin_len = @min(s.origin_id.len, out.origin_id.len);
        @memcpy(out.origin_id[0..out.origin_len], s.origin_id[0..out.origin_len]);
    }
    return out;
}

/// Attaches through an old broker, which on macOS loses the socket it passes
/// on: the client is dropped, and that alone is worth another try.
const Retry = struct {
    began: i64,
    ms: i64,
    times: u32 = 0,

    fn within(ms: i64) Retry {
        return .{ .began = nowMs(), .ms = ms };
    }

    /// Whether to try again, after a moment. `dropped`: that is how it ended.
    fn again(self: *Retry, dropped: bool) bool {
        if (!dropped or nowMs() - self.began >= self.ms) {
            self.say("given up");
            return false;
        }
        self.times += 1;
        _ = c.usleep(100_000);
        return true;
    }

    fn say(self: *const Retry, comptime outcome: []const u8) void {
        if (self.times > 0) std.debug.print(RIG ++ ": {s}: dropped {d} time(s) by the old broker, " ++ outcome ++ " after {d}ms\n", .{ where_buf[0..where_len], self.times, nowMs() - self.began });
    }
};

/// Whether baseline `short` is from before 0.2.7. Those take the key of a UDP connection as an argument, not on stdin,
/// and do not list the whole computer. No newer baseline belongs in this list.
fn before027(short: []const u8) bool {
    for ([_][]const u8{ "e991f1b0", "4e95f488", "8bc57f22", "7ea2365d", "e628bbad" }) |old| if (std.mem.eql(u8, short, old)) return true;
    return false;
}

/// Ask for the whole computer on a connection attached to `SESSION`
/// (`wire.HOST_SCOPE`): whether that is what came. Either way the session
/// itself is listed. `retry_ms` as for `guiAttach`.
fn hostListed(allocator: std.mem.Allocator, sock: []const u8, retry_ms: i64) bool {
    var retry = Retry.within(retry_ms);
    var conn = connect(allocator, sock);
    defer conn.deinit();
    while (true) {
        conn.sendAttach(SESSION, .{ .kind = "cli", .read_only = true }) catch |err| fail("host list attach: {s}", .{@errorName(err)});
        const snap = conn.recvExpectFor(&.{.snapshot}, STEP_MS) catch |err| {
            if (!retry.again(err == error.Disconnected)) fail("host list snapshot: {s}", .{conn.attachFailure(err)});
            conn.deinit();
            conn = connect(allocator, sock);
            continue;
        };
        snap.deinit(allocator);
        retry.say("got through");
        break;
    }
    conn.sendJson(.list, wire.ListReq{ .scope = wire.HOST_SCOPE }) catch |err| fail("host list send: {s}", .{@errorName(err)});
    const f = conn.recvExpectFor(&.{.welcome}, STEP_MS) catch |err| fail("host list never answered: {s}", .{conn.attachFailure(err)});
    defer f.deinit(allocator);
    const got = std.json.parseFromSlice(mux_cli.Welcome, allocator, f.payload, .{ .ignore_unknown_fields = true }) catch fail("host list parse: {s}", .{f.payload});
    defer got.deinit();
    const found = for (got.value.sessions) |s| {
        if (std.mem.eql(u8, s.name, SESSION)) break true;
    } else false;
    if (!found) fail("the session is missing from the list it was asked for", .{});
    return std.mem.eql(u8, got.value.scope, wire.HOST_SCOPE);
}

/// Reap broker `pid` (a child of this process) within `ms`, else SIGKILL it and fail.
fn waitExit(pid: c.pid_t, ms: i64, comptime what: []const u8) void {
    const deadline = nowMs() + ms;
    var status: c_int = 0;
    while (nowMs() < deadline) {
        if (c.waitpid(pid, &status, c.WNOHANG) == pid) return;
        _ = c.usleep(20_000);
    }
    _ = c.kill(pid, c.SIGKILL);
    _ = c.waitpid(pid, &status, 0);
    fail(what ++ ": broker pid {d} did not exit within {d}ms", .{ pid, ms });
}

fn spawnShell(allocator: std.mem.Allocator, sock: []const u8, marker: []const u8) Listed {
    var conn = connect(allocator, sock);
    defer conn.deinit();
    var script_buf: [96]u8 = undefined;
    const script = std.fmt.bufPrint(&script_buf, "echo {s}; exec sh -i", .{marker}) catch unreachable;
    conn.sendJson(.spawn, .{
        .name = SESSION,
        .argv = [_][]const u8{ "sh", "-c", script },
        .rows = @as(u16, 24),
        .cols = @as(u16, 100),
    }) catch |err| fail("spawn send: {s}", .{@errorName(err)});
    const ok = conn.recvExpectFor(&.{.ok}, STEP_MS) catch |err| fail("spawn: {s}", .{conn.attachFailure(err)});
    ok.deinit(allocator);
    const l = listed(allocator, sock);
    if (!alive(l.pid)) fail("spawned session is not listed with a live child pid", .{});
    return l;
}

/// GUI-kind attach exactly as the GUI sends it, then the marker on the
/// restored snapshot and `echo` output (computed by the shell, so typed
/// text cannot fake it) in the event stream. `fresh`: the session was
/// just spawned, so its marker may still be on its way as events. `retry_ms`:
/// how long the broker may drop the client before it counts.
fn guiAttach(allocator: std.mem.Allocator, sock: []const u8, marker: []const u8, round: u32, fresh: bool, retry_ms: i64) void {
    var retry = Retry.within(retry_ms);
    var conn = connect(allocator, sock);
    defer conn.deinit();
    const got = while (true) {
        conn.sendAttach(SESSION, .{ .kind = "gui", .panel_rpc = conn.panel_rpc }) catch |err| fail("attach send: {s}", .{@errorName(err)});
        break conn.recvGuiAttachFor(STEP_MS) catch |err| {
            if (retry.again(err == error.Disconnected)) {
                conn.deinit();
                conn = connect(allocator, sock);
                continue;
            }
            switch (err) {
                error.DaemonError => fail("attach refused: {s}", .{conn.lastErr()}),
                error.Disconnected => fail("client dropped before any snapshot (negotiated snapshot v{d}): {s}", .{ conn.snapshot_version, conn.attachFailure(err) }),
                error.Timeout => fail("no snapshot within {d}ms", .{STEP_MS}),
                else => fail("attach: {s}", .{conn.attachFailure(err)}),
            }
        };
    };
    retry.say("got through");
    var mirror = muxrig.Mirror.init(allocator) catch fail("oom", .{});
    defer mirror.deinit();
    mirror.applySnapshot(got.snapshot.payload) catch |err| fail("snapshot does not restore: {s}", .{@errorName(err)});
    got.snapshot.deinit(allocator);
    if (fresh) {
        awaitText(&conn, &mirror, marker, "the session's marker");
    } else {
        const txt = mirror.text() catch fail("snapshot text", .{});
        defer allocator.free(txt);
        if (std.mem.indexOf(u8, txt, marker) == null) fail("restored snapshot lacks the marker {s}; screen:\n{s}", .{ marker, std.mem.trimEnd(u8, txt, " \n") });
    }
    var line_buf: [64]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "echo SKEW-{d}-$((6*7))\n", .{round}) catch unreachable;
    var want_buf: [32]u8 = undefined;
    const want = std.fmt.bufPrint(&want_buf, "SKEW-{d}-42", .{round}) catch unreachable;
    conn.sendFrame(.input, line) catch |err| fail("input send: {s}", .{@errorName(err)});
    awaitText(&conn, &mirror, want, "the typed echo's output");
    conn.sendFrame(.detach, "") catch {};
}

/// Follow the stream until `want` shows on the screen (it may already).
fn awaitText(conn: *client_mod.Conn, mirror: *muxrig.Mirror, want: []const u8, comptime what: []const u8) void {
    const seen = mirror.awaitText(conn, want, 1, STEP_MS) catch |err| fail("event stream: {s}", .{conn.attachFailure(err)});
    if (!seen) fail(what ++ " ({s}) never appeared", .{want});
}

fn doctorProbe(allocator: std.mem.Allocator, sock: []const u8, l: Listed, retry_ms: i64) void {
    var retry = Retry.within(retry_ms);
    while (true) {
        const r = attachprobe.probeAt(allocator, sock, SESSION, l.origin_id[0..l.origin_len], STEP_MS);
        if (r.outcome.healthy()) return retry.say("got through");
        if (!retry.again(r.outcome == .dropped))
            fail("doctor attach probe: {s} ({s})", .{ @tagName(r.outcome), r.reason() });
    }
}

/// What a client of 0.2.6 or before sends at every connect: it takes any
/// other build for a stale one and does not say which it is itself.
fn oldClientAsks(allocator: std.mem.Allocator, sock: []const u8, broker: c.pid_t) void {
    for ([_]bool{ true, false }) |handover| {
        var conn = connect(allocator, sock);
        defer conn.deinit();
        if (handover) conn.sendJson(.quit_idle, .{ .handover = true }) catch |err| fail("old client: {s}", .{@errorName(err)}) else conn.sendJson(.quit_idle, .{}) catch |err| fail("old client: {s}", .{@errorName(err)});
        const f = conn.recvExpectFor(&.{.ok}, STEP_MS) catch |err| fail("old client's reply: {s}", .{conn.attachFailure(err)});
        defer f.deinit(allocator);
        if (std.mem.indexOf(u8, f.payload, "\"ok\":false") == null) fail("an old client replaced this build's broker: {s}", .{f.payload});
    }
    if (listed(allocator, sock).daemon != broker) fail("this build's broker is gone after an old client asked", .{});
}

fn handoverReply(allocator: std.mem.Allocator, sock: []const u8) void {
    var conn = connect(allocator, sock);
    defer conn.deinit();
    if (!conn.caps.worker_handover) fail("broker does not advertise worker_handover", .{});
    conn.sendJson(.quit_idle, .{ .handover = true, .version = "999.0.0" }) catch |err| fail("handover send: {s}", .{@errorName(err)});
    const f = conn.recvExpectFor(&.{.ok}, STEP_MS) catch |err| fail("handover reply: {s}", .{conn.attachFailure(err)});
    defer f.deinit(allocator);
    if (std.mem.indexOf(u8, f.payload, "\"ok\":true") == null) fail("handover refused: {s}", .{f.payload});
}

fn adopted(allocator: std.mem.Allocator, sock: []const u8, broker: c.pid_t, before: Listed, ms: i64) Listed {
    const began = nowMs();
    const deadline = began + ms;
    while (true) {
        const l = listed(allocator, sock);
        if (l.daemon != broker) fail("list answered by pid {d}, not the new broker {d}", .{ l.daemon, broker });
        if (l.pid == before.pid) {
            std.debug.print(RIG ++ ": adopted after {d}ms\n", .{nowMs() - began});
            return l;
        }
        if (nowMs() > deadline) fail("the new broker did not adopt the session within {d}ms (listed child pid {d}, want {d})", .{ ms, l.pid, before.pid });
        _ = c.usleep(50_000);
    }
}

/// The broker reads the metadata of a worker of the other build, whichever members it has.
fn awaitMeta(allocator: std.mem.Allocator, sock: []const u8, ms: i64) void {
    const deadline = nowMs() + ms;
    while (!listed(allocator, sock).told) {
        if (nowMs() > deadline) fail("the broker never took the metadata of the worker it adopted within {d}ms", .{ms});
        _ = c.usleep(50_000);
    }
}

fn shutdown(allocator: std.mem.Allocator, sock: []const u8, broker: c.pid_t, child: i32) void {
    {
        var conn = client_mod.Conn.connect(allocator, sock) catch |err| fail("shutdown connect: {s}", .{@errorName(err)});
        defer conn.deinit();
        conn.sendFrame(.shutdown, "") catch |err| fail("shutdown send: {s}", .{@errorName(err)});
    }
    waitExit(broker, STEP_MS, "shutdown");
    const deadline = nowMs() + STEP_MS;
    while (alive(child)) {
        if (nowMs() > deadline) fail("the adopted session (child pid {d}) outlived an explicit shutdown", .{child});
        _ = c.usleep(20_000);
    }
}

fn writeScript(path: [:0]const u8, comptime body: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    @import("util/atomicwrite.zig").writeFile(path, std.fmt.bufPrint(&buf, body, args) catch unreachable, 0o700) catch
        fail("cannot write {s}", .{path});
}

/// UDP to a computer whose sketerm-mux is `listener`, through `bridge` on this one.
fn udp(allocator: std.mem.Allocator, w: *const World, listener: []const u8, bridge: []const u8) !void {
    var buf: [128:0]u8 = undefined;
    const ssh = std.fmt.bufPrintSentinel(&buf, "{s}/ssh", .{w.dir()}, 0) catch unreachable;
    writeScript(ssh,
        \\#!/bin/sh
        \\[ "$1" = -G ] && {{ echo hostname 127.0.0.1; exit 0; }}
        \\exec "{s}" --udp-listen --socket "{s}"
        \\
    , .{ listener, w.sock() });
    setenvZ("SKETERM_SSH", ssh);
    defer _ = unsetEnv("SKETERM_SSH");
    setenvZ("SKETERM_MUX_BIN", bridge);
    defer _ = unsetEnv("SKETERM_MUX_BIN");
    var conn = try client_mod.Conn.connectUdp(allocator, "skew-host", null);
    defer conn.deinit();
    try conn.sendFrame(.list, "");
    (try conn.recvExpectFor(&.{.welcome}, STEP_MS)).deinit(allocator);
}

/// `forward` and `reverse` of the UDP path: the key goes to the bridge over
/// stdin, and was an argument before 0.2.7.
fn udpForward(allocator: std.mem.Allocator, w: *const World, short: []const u8, old_bin: []const u8, head_bin: []const u8) void {
    step("{s} forward: UDP to the old computer", .{short});
    udp(allocator, w, old_bin, head_bin) catch |err| fail("{s}", .{@errorName(err)});
    if (!before027(short)) {
        step("{s} forward: UDP with an old sketerm-mux beside this build's client", .{short});
        return udp(allocator, w, old_bin, old_bin) catch |err| fail("{s}", .{@errorName(err)});
    }
    step("{s} forward: UDP with an old sketerm-mux beside this build's client says so at once", .{short});
    const began = nowMs();
    if (udp(allocator, w, old_bin, old_bin)) fail("an old bridge took the key from stdin", .{}) else |err| if (err != error.UdpBridgeEnded or nowMs() - began > 5_000) fail("{s} after {d} ms", .{ @errorName(err), nowMs() - began });
}

fn udpReverse(allocator: std.mem.Allocator, w: *const World, short: []const u8, old_bin: []const u8, head_bin: []const u8) void {
    step("{s} reverse: UDP from an old computer", .{short});
    var buf: [128:0]u8 = undefined;
    const as_before = std.fmt.bufPrintSentinel(&buf, "{s}/key-in-args", .{w.dir()}, 0) catch unreachable;
    writeScript(as_before,
        \\#!/bin/sh
        \\read -r key
        \\exec "{s}" "$1" "$2" "$3" "$key"
        \\
    , .{old_bin});
    udp(allocator, w, head_bin, if (before027(short)) as_before else old_bin) catch |err| fail("{s}", .{@errorName(err)});
}

fn forward(allocator: std.mem.Allocator, n: usize, short: []const u8, old_bin: [:0]const u8, head_bin: [:0]const u8) void {
    var w: World = .{};
    w.init(n);
    defer w.deinit();
    var marker_buf: [32]u8 = undefined;
    const marker = std.fmt.bufPrint(&marker_buf, "SKEW-MARK-{s}-F", .{short}) catch unreachable;

    step("{s} forward: old broker + old worker", .{short});
    const old_pid = muxrig.execBroker(RIG, old_bin, w.sock());
    const before = spawnShell(allocator, w.sock(), marker);
    step("{s} forward: this build's GUI attach through the old broker", .{short});
    guiAttach(allocator, w.sock(), marker, 1, true, OLD_DROP_MS);

    udpForward(allocator, &w, short, old_bin, head_bin);

    _ = c.usleep(OLD_QUIET_MS * 1000);
    step("{s} forward: this build's client hands the old broker over", .{short});
    {
        var conn = connect(allocator, w.sock());
        defer conn.deinit();
        if (!conn.caps.worker_handover) fail("old broker does not advertise worker_handover", .{});
        // Every baseline calls its build "unknown", and a process asks one build only so often.
        upgrade.budget = .{};
        // Git stamps neither build, so only their versions tell them apart: one of the same version goes when a person says so.
        var answer: upgrade.Answer = .{};
        const same = std.mem.eql(u8, conn.serverVersion(), upgrade.Build.mine.version);
        if (!(if (same) conn.handOver(allocator, &answer) else conn.upgradeStaleIdle(allocator, null))) fail("upgradeStaleIdle did not retire the old broker (server build '{s}')", .{conn.serverBuild()});
    }
    waitExit(old_pid, STEP_MS, "handover");
    if (!alive(before.pid)) fail("the session died with the old broker", .{});

    step("{s} forward: this build's broker adopts the old worker", .{short});
    const head_pid = muxrig.execBroker(RIG, head_bin, w.sock());
    const l = adopted(allocator, w.sock(), head_pid, before, STEP_MS);
    if (!l.machine) fail("this build's broker tells nothing of its computer", .{});
    if (!before.machine and (l.argc != 0 or l.started_ms != 0 or l.command)) fail("this build's broker invents facts for an old worker", .{});
    if (l.argc != before.argc or l.started_ms != before.started_ms) fail("what the old worker was started with, and when, did not survive the handover", .{});
    awaitMeta(allocator, w.sock(), STEP_MS);
    step("{s} forward: GUI attach to the adopted old worker", .{short});
    guiAttach(allocator, w.sock(), marker, 2, false, 0);
    step("{s} forward: an old worker is asked for the computer", .{short});
    if (hostListed(allocator, w.sock(), 0) == before027(short)) fail("only a worker from before 0.2.7 lists itself alone", .{});
    step("{s} forward: doctor attach probe", .{short});
    doctorProbe(allocator, w.sock(), l, 0);
    step("{s} forward: shutdown ends the adopted session", .{short});
    shutdown(allocator, w.sock(), head_pid, before.pid);
}

fn reverse(allocator: std.mem.Allocator, n: usize, short: []const u8, old_bin: [:0]const u8, head_bin: [:0]const u8) void {
    var w: World = .{};
    w.init(n);
    defer w.deinit();
    var marker_buf: [32]u8 = undefined;
    const marker = std.fmt.bufPrint(&marker_buf, "SKEW-MARK-{s}-R", .{short}) catch unreachable;

    step("{s} reverse: this build's broker + worker", .{short});
    const head_pid = muxrig.execBroker(RIG, head_bin, w.sock());
    const before = spawnShell(allocator, w.sock(), marker);
    if (!before.machine or before.argc != 3 or before.started_ms == 0) fail("this build does not list what its session was started with", .{});
    if (!hostListed(allocator, w.sock(), 0)) fail("this build's worker does not list the whole computer", .{});
    udpReverse(allocator, &w, short, old_bin, head_bin);
    step("{s} reverse: this build's broker stays when an old client asks", .{short});
    oldClientAsks(allocator, w.sock(), head_pid);
    step("{s} reverse: this build's broker hands over", .{short});
    handoverReply(allocator, w.sock());
    waitExit(head_pid, STEP_MS, "handover");
    if (!alive(before.pid)) fail("the session died with this build's broker", .{});

    step("{s} reverse: the old broker adopts this build's worker", .{short});
    const old_pid = muxrig.execBroker(RIG, old_bin, w.sock());
    const l = adopted(allocator, w.sock(), old_pid, before, STEP_MS + OLD_ADOPT_MS);
    awaitMeta(allocator, w.sock(), STEP_MS);
    step("{s} reverse: GUI attach through the old broker", .{short});
    guiAttach(allocator, w.sock(), marker, 3, false, OLD_DROP_MS);
    step("{s} reverse: this build's worker is asked for the computer, which its old broker knows", .{short});
    if (hostListed(allocator, w.sock(), OLD_DROP_MS) == before027(short)) fail("only a broker from before 0.2.7 leaves the computer out", .{});
    step("{s} reverse: doctor attach probe", .{short});
    doctorProbe(allocator, w.sock(), l, OLD_DROP_MS);
    std.debug.print(RIG ++ ": SKIP [{s} reverse]: an old client attaching (no old client binary is built; see the rig header)\n", .{short});
    step("{s} reverse: shutdown ends the adopted session", .{short});
    shutdown(allocator, w.sock(), old_pid, before.pid);
}

/// The cut from `src` to `dst` goes on in a daemon of `bin`, as a client's Retry asks. @return whether it ended with
/// `words` instead of deleting the source.
fn cutAgain(allocator: std.mem.Allocator, w: *const World, bin: [:0]const u8, src: []const u8, dst: []const u8, words: []const u8) bool {
    const pid = muxrig.execBroker(RIG, bin, w.sock());
    defer endBroker(pid);
    var fs = fsdrive.Fs.connect(allocator, w.sock()) catch |err| fail("connect for files: {s}", .{@errorName(err)});
    defer fs.deinit();
    const job = fs.startCrossCopy("", src, "", dst, .{ .resumable = true, .client_token = "again", .transfer_token = "skew-cut", .delete_src = true, .no_replace = true }) catch
        fail("the cut does not go on: {s}", .{fs.lastErr()});
    const end = fs.waitJobEnd(job, STEP_MS) catch |err| fail("the cut does not end: {s}", .{@errorName(err)});
    step("it says '{s}'", .{end.messageText()});
    return !end.ok and std.mem.startsWith(u8, end.messageText(), words);
}

fn endBroker(pid: c.pid_t) void {
    _ = c.kill(pid, c.SIGKILL);
    _ = c.waitpid(pid, null, 0);
}

fn refusedCut(allocator: std.mem.Allocator, n: usize, short: []const u8, old_bin: [:0]const u8, head_bin: [:0]const u8, marked: bool) void {
    var w: World = .{};
    w.init(n);
    defer w.deinit();
    // A cut inside one disk is a rename, and has no copy to go on with.
    if (c.access("/dev/shm", c.W_OK) != 0)
        return std.debug.print(RIG ++ ": SKIP [{s} refused cut]: there is no second disk here (/dev/shm)\n", .{short});
    step("{s} refused cut: this build copies", .{short});
    var bufs: [2][128:0]u8 = undefined;
    const src = std.fmt.bufPrintSentinel(&bufs[0], "{s}/cut", .{w.dir()}, 0) catch unreachable;
    const dst = std.fmt.bufPrintSentinel(&bufs[1], "/dev/shm/skw-{d}-{d}", .{ c.getpid(), n }, 0) catch unreachable;
    writeScript(src, "text", .{});
    defer _ = c.unlink(dst.ptr);

    setenvZ("SKETERM_FSJOB_QUARANTINE_DELAY_MS", "10000");
    const pid = muxrig.execBroker(RIG, head_bin, w.sock());
    _ = unsetEnv("SKETERM_FSJOB_QUARANTINE_DELAY_MS");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const dir = Daemon.fsJobsDirAlloc(arena.allocator(), w.sock()) catch unreachable;
    var fs = fsdrive.Fs.connect(allocator, w.sock()) catch |err| fail("connect for files: {s}", .{@errorName(err)});
    const job = fs.startCrossCopy("", src, "", dst, .{ .resumable = true, .client_token = "first", .transfer_token = "skew-cut", .delete_src = true, .no_replace = true }) catch
        fail("no cut: {s}", .{fs.lastErr()});
    fs.deinit();
    const path = std.fmt.allocPrint(arena.allocator(), "{s}/{d}.json", .{ dir, job }) catch unreachable;
    const deadline = nowMs() + STEP_MS;
    var record: fsjournal.Record = while (true) : (_ = c.usleep(10_000)) {
        if (fsjournal.load(arena.allocator(), path)) |saved| {
            if (std.mem.eql(u8, saved.value.phase, "copied")) break saved.value;
            if (std.mem.eql(u8, saved.value.state, "done")) {
                endBroker(pid);
                return std.debug.print(RIG ++ ": SKIP [{s} refused cut]: /tmp and /dev/shm are one disk here\n", .{short});
            }
        } else |_| {}
        if (nowMs() > deadline) fail("the cut never had its copy", .{});
    };
    endBroker(pid);
    _ = c.kill(-@as(c.pid_t, @intCast(record.pid)), c.SIGKILL);
    record.pid = 0;
    record.state = "failed";
    const nameless = "move recovery record has no source identity";
    if (!marked) {
        step("{s} refused cut: the old daemon goes on with one without the mark", .{short});
        fsjournal.save(dir, record) catch fail("no record", .{});
        if (cutAgain(allocator, &w, old_bin, src, dst, nameless)) fail("the record is no good for this", .{});
        return;
    }

    // A job that ends gives its source the name back.
    const hidden = std.fmt.allocPrintSentinel(arena.allocator(), "{s}", .{record.source_quarantine}, 0) catch unreachable;
    if (c.access(src.ptr, c.F_OK) != 0 and c.rename(hidden.ptr, src.ptr) != 0) fail("the source is nowhere", .{});
    record.refused = .{};
    fsjournal.save(dir, record) catch fail("no record", .{});
    step("{s} refused cut: the old daemon does not, and this build neither after that", .{short});
    if (!cutAgain(allocator, &w, old_bin, src, dst, nameless) or !cutAgain(allocator, &w, head_bin, src, dst, nameless)) fail("it went on", .{});
    step("{s} refused cut: this build says why it keeps the source", .{short});
    fsjournal.save(dir, record) catch fail("no record", .{});
    if (!cutAgain(allocator, &w, head_bin, src, dst, "The disk refused a write, so the originals were kept.")) fail("it says something else", .{});
    if (c.access(src.ptr, c.F_OK) != 0 or c.access(dst.ptr, c.F_OK) != 0) fail("a file is gone", .{});
}

/// A session's peer link to the daemon at `sock`, registered as `address`.
const Session = struct {
    conn: *client_mod.Conn,
    peer: peerclient.Peer,
    arena: std.mem.Allocator,

    fn open(arena: std.mem.Allocator, sock: []const u8, address: []const u8, recalls: bool) Session {
        const conn = arena.create(client_mod.Conn) catch unreachable;
        conn.* = connect(arena, sock);
        var s = Session{ .conn = conn, .peer = .init(conn), .arena = arena };
        s.peer.register(.{ .address = address, .durable = true, .slow_mail = true, .wakes_held = true, .recalls = recalls }) catch fail("register {s}", .{address});
        while (true) {
            const push = (s.peer.nextPush(arena, STEP_MS) catch |err| fail("register {s}: {s}", .{ address, @errorName(err) })) orelse fail("{s} is not registered", .{address});
            if (push == .registered) return s;
            // Mail that waited may come before what follows is read.
            if (push != .deliver) fail("{s} is told {s}", .{ address, @tagName(push) });
        }
    }

    fn close(s: *Session) void {
        s.peer.deinit();
        s.conn.deinit();
    }

    fn send(s: *Session, to: []const u8, text: []const u8) []const u8 {
        const r = s.peer.send(s.arena, .{ .to = to, .text = text, .quiet = true }, STEP_MS) catch |err| fail("send to {s}: {s}", .{ to, @errorName(err) });
        if (r.value.outcome == .refused) fail("mail to {s} was refused: {s}", .{ to, @tagName(r.value.reason.?) });
        return r.value.id;
    }

    /// The next mail is `text`, and it is acked.
    fn gets(s: *Session, text: []const u8) void {
        const push = (s.peer.nextPush(s.arena, STEP_MS) catch |err| fail("mail: {s}", .{@errorName(err)})) orelse fail("'{s}' never came", .{text});
        if (push != .deliver) fail("{s} came instead of '{s}'", .{ @tagName(push), text });
        const d = push.deliver.value;
        if (!std.mem.eql(u8, d.text, text)) fail("'{s}' came instead of '{s}'", .{ d.text, text });
        s.peer.ack(&.{d.id}) catch |err| fail("ack: {s}", .{@errorName(err)});
    }

    fn getsNothing(s: *Session, comptime what: []const u8) void {
        if (s.peer.nextPush(s.arena, 500) catch |err| fail(what ++ ": {s}", .{@errorName(err)})) |push| fail(what ++ ": {s} came", .{@tagName(push)});
    }

    fn expect(s: *Session, id: []const u8, why: vocab.RetractReason) void {
        const r = s.peer.retract(s.arena, id, STEP_MS) catch |err| fail("retract: {s}", .{@errorName(err)});
        const x = r.value.results[0];
        if (x.outcome != .not_confirmed or x.reason != why) fail("retract says {s} ({s}), not {s}", .{ @tagName(x.outcome), if (x.reason) |q| @tagName(q) else "-", @tagName(why) });
    }

    /// The address under which this session's daemon lists `name` of the other computer.
    fn far(s: *Session, name: []const u8) []const u8 {
        const deadline = nowMs() + 30_000;
        while (nowMs() < deadline) : (_ = c.usleep(100_000)) {
            const l = s.peer.list(s.arena, STEP_MS) catch |err| fail("peer list: {s}", .{@errorName(err)});
            for (l.value.peers) |p| {
                const slash = std.mem.indexOfScalar(u8, p.address, '/') orelse continue;
                if (std.mem.eql(u8, p.address[slash + 1 ..], name) and p.live) return p.address;
            }
        }
        fail("{s} of the other computer is never listed", .{name});
    }
};

/// @return whether the old daemon links computers.
fn peerMail(allocator: std.mem.Allocator, n: usize, short: []const u8, old_bin: [:0]const u8, head_bin: [:0]const u8) bool {
    var w: World = .{};
    w.init(n);
    defer w.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    step("{s} peer mail: this build's sessions on the old daemon", .{short});
    var pid = muxrig.execBroker(RIG, old_bin, w.sock());
    const links = blk: {
        var probe = connect(arena, w.sock());
        defer probe.deinit();
        if (probe.caps.peers) break :blk probe.caps.peer_federation;
        endBroker(pid);
        std.debug.print(RIG ++ ": SKIP [{s} peer mail]: it has no peers\n", .{short});
        return false;
    };
    const id = blk: {
        var a = Session.open(arena, w.sock(), "p-a", true);
        defer a.close();
        var b = Session.open(arena, w.sock(), "p-b", true);
        defer b.close();
        if (a.peer.retracts()) fail("an old daemon says it takes messages back", .{});
        const first = a.send("p-b", "one");
        if (a.peer.retract(arena, first, STEP_MS)) |_| fail("an old daemon was asked for a message", .{}) else |err| if (err != error.Unsupported) fail("retract: {s}", .{@errorName(err)});
        b.gets("one");
        // Two wait for a session that is closed.
        var closed = Session.open(arena, w.sock(), "p-c", true);
        closed.close();
        _ = c.usleep(200_000);
        const waits = a.send("p-c", "two");
        _ = a.send("p-c", "three");
        break :blk arena.dupe(u8, waits) catch unreachable;
    };
    endBroker(pid);

    step("{s} peer mail: this build's daemon goes on with its mailboxes", .{short});
    pid = muxrig.execBroker(RIG, head_bin, w.sock());
    {
        var a = Session.open(arena, w.sock(), "p-a", true);
        defer a.close();
        // Whether the old daemon ever gave it to a server is not known.
        a.expect(id, .no_record);
        // An older server is asked for nothing.
        var old = Session.open(arena, w.sock(), "p-old", false);
        defer old.close();
        const held = a.send("p-old", "four");
        old.gets("four");
        const more = a.send("p-old", "five");
        a.expect(more, .older_server);
        old.gets("five");
        old.getsNothing("an old server after a retraction");
        const read = a.peer.retract(arena, held, STEP_MS) catch |err| fail("retract: {s}", .{@errorName(err)});
        if (read.value.results[0].outcome != .already_read) fail("mail an old server read is not known to be", .{});
        // Taken back for good, one to a session that is closed.
        var closed = Session.open(arena, w.sock(), "p-d", true);
        closed.close();
        _ = c.usleep(200_000);
        const gone = a.peer.retract(arena, a.send("p-d", "six"), STEP_MS) catch |err| fail("retract: {s}", .{@errorName(err)});
        if (gone.value.results[0].outcome != .retracted) fail("mail of a closed session is not taken back", .{});
    }
    const seven = blk: {
        var a = Session.open(arena, w.sock(), "p-a", true);
        defer a.close();
        break :blk arena.dupe(u8, a.send("p-d", "seven")) catch unreachable;
    };
    endBroker(pid);

    step("{s} peer mail: and the old daemon with this build's", .{short});
    pid = muxrig.execBroker(RIG, old_bin, w.sock());
    {
        var d = Session.open(arena, w.sock(), "p-d", true);
        defer d.close();
        d.gets("seven");
        d.getsNothing("a message this build took back");
    }
    endBroker(pid);

    step("{s} peer mail: what the old one did meanwhile is not known", .{short});
    pid = muxrig.execBroker(RIG, head_bin, w.sock());
    defer endBroker(pid);
    var a = Session.open(arena, w.sock(), "p-a", true);
    defer a.close();
    a.expect(seven, .no_record);
    return links;
}

/// A hub and a member, one of each build. Mail goes both ways before and
/// after this build was asked for a message: the old one was sent nothing
/// that it cannot read.
fn peerLink(allocator: std.mem.Allocator, n: usize, short: []const u8, hub_bin: [:0]const u8, member_bin: [:0]const u8, comptime old_is: enum { hub, member }) void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var mem: World = .{};
    mem.init(n);
    defer mem.deinit();
    const mem_pid = muxrig.execBroker(RIG, member_bin, mem.sock());
    defer endBroker(mem_pid);
    step("{s} peer link: the old build is the " ++ @tagName(old_is), .{short});
    var hub: World = .{};
    hub.init(n + 1);
    defer hub.deinit();
    const ssh = std.fmt.allocPrintSentinel(arena, "{s}/ssh", .{hub.dir()}, 0) catch unreachable;
    writeScript(ssh,
        \\#!/bin/sh
        \\[ "$1" = -G ] && {{ echo hostname 127.0.0.1; exit 0; }}
        \\export XDG_RUNTIME_DIR="{s}" XDG_STATE_HOME="{s}/state" XDG_CONFIG_HOME="{s}/config"
        \\exec "{s}" --proxy
        \\
    , .{ mem.dir(), mem.dir(), mem.dir(), member_bin });
    const conf = std.fmt.allocPrintSentinel(arena, "{s}/config/sketerm", .{hub.dir()}, 0) catch unreachable;
    mkdirZ(conf);
    writeScript(std.fmt.allocPrintSentinel(arena, "{s}/config.conf", .{conf}, 0) catch unreachable, "peer_hub = true\n\n[domain.skewbox]\nhost = skewbox\ntransport = ssh\npeers = true\n", .{});
    setenvZ("SKETERM_SSH", ssh);
    setenvZ(peeraddr.HOST_ENV, "skewhub");
    const hub_pid = muxrig.execBroker(RIG, hub_bin, hub.sock());
    _ = unsetEnv("SKETERM_SSH");
    _ = unsetEnv(peeraddr.HOST_ENV);
    defer endBroker(hub_pid);

    // This build's side asks; the other one has never heard of it.
    const head_sock, const old_sock = switch (old_is) {
        .hub => .{ mem.sock(), hub.sock() },
        .member => .{ hub.sock(), mem.sock() },
    };
    var a = Session.open(arena, head_sock, "p-a", true);
    defer a.close();
    var b = Session.open(arena, old_sock, "p-b", true);
    defer b.close();
    const to_b = arena.dupe(u8, a.far("p-b")) catch unreachable;
    const to_a = arena.dupe(u8, b.far("p-a")) catch unreachable;
    const id = a.send(to_b, "one");
    a.expect(id, .older_daemon);
    b.gets("one");
    _ = b.send(to_a, "two");
    a.gets("two");
    // The link is the one from before: nothing broke it.
    _ = a.send(to_b, "three");
    b.gets("three");
    a.getsNothing("this build's side");
    b.getsNothing("the old side");
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const argv = init.args.vector;
    if (argv.len < 4 or (argv.len - 2) % 2 != 0) {
        std.debug.print("usage: {s} <head sketerm-mux> (<sha> <old sketerm-mux>)...\n", .{argv[0]});
        return 2;
    }
    if (!lifetime.arm()) fail("lifetime fence", .{});
    platform.ignoreSigpipe();
    var gpa_state: std.heap.DebugAllocator(.{}) = .{};
    defer _ = gpa_state.deinit();
    const allocator = gpa_state.allocator();

    const head_bin = std.mem.span(argv[1]);
    var i: usize = 2;
    var n: usize = 0;
    while (i < argv.len) : (i += 2) {
        const sha = std.mem.span(argv[i]);
        const short = sha[0..@min(sha.len, 8)];
        const old_bin = std.mem.span(argv[i + 1]);
        forward(allocator, n, short, old_bin, head_bin);
        reverse(allocator, n + 1, short, old_bin, head_bin);
        refusedCut(allocator, n + 2, short, old_bin, head_bin, false);
        refusedCut(allocator, n + 3, short, old_bin, head_bin, true);
        if (peerMail(allocator, n + 4, short, old_bin, head_bin)) {
            peerLink(allocator, n + 5, short, old_bin, head_bin, .hub);
            peerLink(allocator, n + 7, short, head_bin, old_bin, .member);
        } else std.debug.print(RIG ++ ": SKIP [{s} peer link]: it links no computers\n", .{short});
        std.debug.print(RIG ++ ": PASS {s}: old->head handover + adoption + GUI attach + probe, head->old likewise\n", .{short});
        n += 9;
    }
    std.debug.print(RIG ++ ": PASS: {d} baseline(s)\n", .{(argv.len - 2) / 2});
    return 0;
}
