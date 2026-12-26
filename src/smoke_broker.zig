//! Broker (process-isolation) end-to-end smoke — `zig build smoke-broker`.
//!
//! Drives a REAL broker process (forked in-process, or the binary named
//! by SKETERM_SMOKE_BROKER_BIN, e.g. the static-musl build) as a client
//! over the socket, with a worker-pid scan on the side, and checks:
//!   - spawn forks a worker; attach routes the client fd to it (SCM_RIGHTS);
//!   - input typed at the client echoes back through the worker (fd-passing);
//!   - list reflects the workers' pushed metadata; rename + kill work;
//!   - crash isolation: SIGSEGV to one worker → broker + the sibling survive,
//!     the dead session drops from list, and no zombie is left behind.
//!
//! Linux-only (the worker-pid scan reads /proc); the broker is a Linux dev
//! feature and this mirrors the manual validation.

const std = @import("std");
const reflect = @import("util/reflect.zig");
const c = @import("c.zig").c;
const lifetime = @import("util/lifetime.zig");
const clock = @import("util/clock.zig");
const Daemon = @import("mux/daemon.zig").Daemon;
const muxrig = @import("smoke/muxrig.zig");
const wire = @import("mux/wire.zig");
const patience = @import("smoke/patience.zig");

const RIG = "smoke-broker";

fn fail(comptime msg: []const u8) noreturn {
    std.debug.print("smoke-broker: FAIL: " ++ msg ++ "\n", .{});
    std.process.exit(1);
}

/// Attach, type `token`, and confirm it echoes back on the session's screen
/// (cat echoes stdin; the PTY echoes too). Detaches when done.
fn attachAndEcho(allocator: std.mem.Allocator, sock_path: []const u8, name: []const u8, token: []const u8) void {
    var conn = muxrig.connect(RIG, allocator, sock_path, "echo");
    defer conn.deinit();
    muxrig.attachAndEcho(RIG, allocator, &conn, name, token);
}

const SessList = struct {
    daemon_pid: c.pid_t = 0,
    /// `pid` is the session's program, a child of its worker.
    sessions: []struct { name: []const u8 = "", exited: bool = false, pid: c.pid_t = 0 } = &.{},
};

/// Fetch the broker's session list; caller must call `.deinit()`.
fn listSessions(allocator: std.mem.Allocator, sock_path: []const u8) std.json.Parsed(SessList) {
    var conn = muxrig.connect(RIG, allocator, sock_path, "list");
    defer conn.deinit();
    return muxrig.list(SessList, RIG, &conn);
}

const ListedState = enum { absent, live, exited };

fn sessionState(sock_path: []const u8, allocator: std.mem.Allocator, name: []const u8) ListedState {
    const lst = listSessions(allocator, sock_path);
    defer lst.deinit();
    for (lst.value.sessions) |s| {
        if (std.mem.eql(u8, s.name, name)) return if (s.exited) .exited else .live;
    }
    return .absent;
}

/// The program of a listed session; its worker tells the pid after the spawn.
fn programOf(sock_path: []const u8, allocator: std.mem.Allocator, name: []const u8) c.pid_t {
    const deadline = clock.nowMs() + patience.wait(5_000);
    while (clock.nowMs() < deadline) : (_ = c.usleep(20_000)) {
        const lst = listSessions(allocator, sock_path);
        defer lst.deinit();
        for (lst.value.sessions) |s| if (s.pid > 0 and std.mem.eql(u8, s.name, name)) return s.pid;
    }
    fail("the broker lists no program of the session");
}

/// Wait until the broker lists exactly `names`: its workers tell it by
/// themselves, and it hears of one that ended by its socket.
fn expectSessions(sock_path: []const u8, allocator: std.mem.Allocator, names: []const []const u8, comptime what: []const u8) void {
    const deadline = clock.nowMs() + patience.wait(5_000);
    while (true) {
        const lst = listSessions(allocator, sock_path);
        defer lst.deinit();
        var found: usize = 0;
        for (lst.value.sessions) |s| for (names) |n| {
            if (std.mem.eql(u8, s.name, n)) found += 1;
        };
        if (found == names.len and lst.value.sessions.len == names.len) return;
        if (clock.nowMs() > deadline) {
            for (lst.value.sessions) |s| std.debug.print(RIG ++ ": listed: {s}\n", .{s.name});
            fail(what);
        }
        _ = c.usleep(20_000);
    }
}

/// ppid of `pid` from /proc/<pid>/stat, or -1. comm (field 2) is wrapped in
/// parens and may contain spaces, so parse after the last ')'.
fn ppidOf(pid: c.pid_t) c.pid_t {
    var path_buf: [64]u8 = undefined;
    const sp = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/stat", .{pid}, 0) catch return -1;
    const fp = c.fopen(sp.ptr, "r") orelse return -1;
    defer _ = c.fclose(fp);
    var buf: [512]u8 = undefined;
    const n = c.fread(&buf, 1, buf.len - 1, fp);
    if (n == 0) return -1;
    const stat = buf[0..n];
    const rp = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return -1;
    if (rp + 1 >= stat.len) return -1;
    var it = std.mem.tokenizeScalar(u8, stat[rp + 1 ..], ' ');
    _ = it.next() orelse return -1; // state
    const ppid_str = it.next() orelse return -1; // ppid
    return std.fmt.parseInt(c.pid_t, ppid_str, 10) catch -1;
}

/// First child process of `ppid`, via /proc (Linux). -1 if none.
fn firstChildOf(ppid: c.pid_t) c.pid_t {
    const dir = c.opendir("/proc") orelse return -1;
    defer _ = c.closedir(dir);
    while (true) {
        const ent = c.readdir(dir);
        if (ent == null) break;
        const nm = std.mem.span(@as([*:0]const u8, @ptrCast(&ent.*.d_name)));
        const pid = std.fmt.parseInt(c.pid_t, nm, 10) catch continue;
        if (ppidOf(pid) == ppid) return pid;
    }
    return -1;
}

/// A session's program starts as if no daemon had been there: nothing blocked, and no fatal signal ignored or caught.
fn defaultSignals(pid: c.pid_t) void {
    if (!@import("util/platform.zig").is_linux) return;
    if (pid <= 0) fail("the victim session has no program");
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/status", .{pid}, 0) catch unreachable;
    var buf: [8192]u8 = undefined;
    const text = readFile(path, &buf);
    var deadly: u64 = 0;
    for ([_]c_int{ c.SIGSEGV, c.SIGBUS, c.SIGILL, c.SIGFPE, c.SIGABRT, c.SIGTRAP, c.SIGPIPE, c.SIGINT, c.SIGQUIT }) |sig| deadly |= @as(u64, 1) << @intCast(sig - 1);
    var seen: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| for ([_][]const u8{ "SigBlk:\t", "SigIgn:\t", "SigCgt:\t" }) |field| {
        if (!std.mem.startsWith(u8, line, field)) continue;
        seen += 1;
        const mask = std.fmt.parseInt(u64, line[field.len..], 16) catch fail("unreadable signal mask");
        if (mask & deadly != 0) fail("a session's program inherited the daemon's signal handling");
    };
    if (seen != 3) fail("no signal masks in /proc");
}

fn readFile(path: [:0]const u8, buf: []u8) []const u8 {
    const fd = c.open(path.ptr, c.O_RDONLY);
    if (fd < 0) return "";
    defer _ = c.close(fd);
    const n = c.read(fd, buf.ptr, buf.len);
    return buf[0..@intCast(@max(0, n))];
}

/// The broker hears what runs in a session a moment after it started, and only then can tell it after a crash.
fn knowsProgram(allocator: std.mem.Allocator, sock_path: []const u8) void {
    const deadline = clock.nowMs() + patience.wait(5_000);
    while (true) : (_ = c.usleep(20_000)) {
        var conn = muxrig.connect(RIG, allocator, sock_path, "victim's program");
        defer conn.deinit();
        const lst = muxrig.list(struct { sessions: []const struct { name: []const u8, program: []const u8 = "" } }, RIG, &conn);
        defer lst.deinit();
        for (lst.value.sessions) |s| if (std.mem.eql(u8, s.name, "victim") and std.mem.eql(u8, s.program, "cat")) return;
        if (clock.nowMs() > deadline) fail("the list does not say what runs in the victim");
    }
}

/// Whoever finds the victim's session gone hears that it crashed, and where to read how.
fn crashTold(allocator: std.mem.Allocator, sock_path: []const u8) void {
    var conn = muxrig.connect(RIG, allocator, sock_path, "crash");
    defer conn.deinit();
    conn.caps.tombstones = true; // `connect` says hello as the plainest client, and reads no capabilities
    const end = (conn.tombstone(allocator, "victim", "", 5_000) catch fail("no answer to why the victim ended")) orelse fail("no `tombstones` capability");
    defer end.deinit();
    if (!end.value.found or end.value.worker_signal != c.SIGSEGV) fail("the broker does not say that the victim crashed");
    if (!std.mem.endsWith(u8, end.value.crash_log, "/sketerm/crash.log")) fail("the broker does not say where the crash is recorded");
    const lst = muxrig.list(struct { crashed: []const wire.CrashedSession = &.{} }, RIG, &conn);
    defer lst.deinit();
    if (lst.value.crashed.len != 1 or !std.mem.eql(u8, lst.value.crashed[0].name, "victim")) fail("the list does not name the crashed session, and only that");
    if (!std.mem.eql(u8, lst.value.crashed[0].program, "cat")) fail("the list does not say what ran in the crashed session");
}

/// crash.log names the process and what called what; mux.log has the line as well.
fn crashRecorded(pid: c.pid_t, who: []const u8) void {
    const home = std.mem.span(c.getenv("XDG_STATE_HOME") orelse fail("no state home"));
    var want_buf: [128]u8 = undefined;
    const want = std.fmt.bufPrint(&want_buf, "[{d}] {s}: FATAL SIGSEGV", .{ pid, who }) catch unreachable;
    for ([_][]const u8{ "crash.log", "mux.log" }) |name| {
        var path_buf: [512]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/sketerm/{s}", .{ home, name }, 0) catch fail("state home too long");
        const text = readFile(path, &record_buf);
        const at = std.mem.indexOf(u8, text, want) orelse {
            std.debug.print("{s}:\n{s}\n", .{ path, text });
            fail("the crash left no record");
        };
        if (std.mem.eql(u8, name, "crash.log") and std.mem.indexOf(u8, text[at..], "\n  #1 ") == null) fail("the crash record names no caller");
    }
}
var record_buf: [1 << 20]u8 = undefined;

pub fn main(init: std.process.Init.Minimal) u8 {
    // This binary HOSTS a daemon (forked broker + its workers), so a
    // display session's keeper is /proc/self/exe --keep = us. Answer it,
    // or the keeper would re-run the whole smoke.
    if (@import("mux/keep.zig").wanted(init.args.vector)) return @import("mux/keep.zig").serve();
    // The built sketerm-mux binary (argv[1], from build.zig) — the
    // ticket stage's listener/bridge children need a real mux binary.
    if (init.args.vector.len > 1)
        _ = c.setenv("SKETERM_MUX_BIN", init.args.vector[1], 1);
    // The built sketerm-mcp (argv[2], from build.zig): the peer stage's
    // servers.
    const mcp_bin: [*:0]const u8 = if (init.args.vector.len > 2) init.args.vector[2] else fail("argv[2] must name the sketerm-mcp binary (zig build smoke-broker passes it)");
    // The forked broker below is a real process with no exec and no
    // PDEATHSIG; `fail` exits past every kill. The fence is what retires
    // it (and its workers) when this harness is gone, by any exit path.
    if (!lifetime.arm()) fail("lifetime fence");
    var gpa_state: std.heap.DebugAllocator(.{}) = .{};
    defer _ = gpa_state.deinit();
    const allocator = gpa_state.allocator();

    // Linux-equivalent paths (no macOS winstream auto-gate diverting Wayland).
    _ = c.setenv("SKETERM_WINSTREAM", "off", 1);

    var path_buf: [128]u8 = undefined;
    const sock_path = std.fmt.bufPrint(&path_buf, "/tmp/sketerm-broker-smoke-{d}/mux.sock", .{c.getpid()}) catch unreachable;

    // The peer stage's broker settings (mail TTL, state home) are read
    // when the broker starts.
    @import("smoke_peers.zig").prepare();

    // A real broker process that forks one worker per session (or, under
    // SKETERM_SMOKE_BROKER_BIN, an exec'd daemon binary such as the
    // static-musl build). Its exit status at the end carries the
    // daemon-side leak verdict and any worker failure.
    const bpid = muxrig.forkBroker(RIG, sock_path);
    {
        var initial = listSessions(allocator, sock_path);
        defer initial.deinit();
        if (initial.value.daemon_pid != bpid) fail("list: daemon_pid is not the broker PID");
    }
    std.debug.print("smoke-broker: daemon PID metadata ok\n", .{});

    // ── broker restart: workers survive a handover and a SIGKILL and are
    // adopted by the next broker. Forks brokers of its own, so it runs
    // before any stage below can have started a thread. ──
    @import("smoke_handover.zig").run(allocator);

    @import("smoke_spawn_limits.zig").runRejected(allocator, sock_path);
    if (firstChildOf(bpid) > 0) fail("spawn limits: rejected request forked a worker");
    @import("smoke_spawn_limits.zig").runAcceptedMaximum(allocator, sock_path);
    var limit_wait: usize = 0;
    while (limit_wait < 100 and firstChildOf(bpid) > 0) : (limit_wait += 1)
        _ = c.usleep(20_000);
    if (firstChildOf(bpid) > 0) fail("spawn limits: accepted-boundary worker was not reaped");
    std.debug.print("smoke-broker: spawn dimension limits before worker fork ok\n", .{});

    // ── clean-exit reaping: a worker whose shell exits on its own must tear
    //    down and be reaped once its exit hold ends (no orphan, no stale
    //    `list` entry) — nobody kills it. Done first, on a clean slate, so the ephemeral worker is the
    //    broker's only child and `firstChildOf` finds it unambiguously. ──
    var go_buf: [128]u8 = undefined;
    const go = std.fmt.bufPrintSentinel(&go_buf, "{s}/go", .{std.fs.path.dirname(sock_path).?}, 0) catch unreachable;
    muxrig.once(RIG, allocator, sock_path, .spawn, .{
        .name = "ephemeral",
        .argv = [_][]const u8{ "sh", "-c", "while [ ! -e $0 ]; do sleep 0.02; done", go },
        .rows = @as(u16, 24),
        .cols = @as(u16, 80),
    }, .ok, "eph");
    const eph_pid = firstChildOf(bpid);
    if (eph_pid <= 0) fail("eph: no worker process while alive");
    if (sessionState(sock_path, allocator, "ephemeral") != .live) fail("eph: not listed as live while alive");
    _ = c.close(c.open(go.ptr, c.O_WRONLY | c.O_CREAT, @as(c.mode_t, 0o600))); // it may end now
    // Nobody ever attached, so the worker holds the exited session for its
    // spawner's attach (`Daemon.exit_hold_ms`): listed as exited, worker
    // alive. Only once the hold ends is it dropped and the worker reaped.
    const hold_ms: i64 = comptime reflect.defaultValue(Daemon, "exit_hold_ms").?;
    var waited: usize = 0;
    while (sessionState(sock_path, allocator, "ephemeral") == .live) : (waited += 1) {
        if (waited >= 200) fail("eph: clean exit never listed as exited");
        _ = c.usleep(50_000);
    }
    const exited_seen_ms = clock.nowMs();
    if (sessionState(sock_path, allocator, "ephemeral") != .exited) fail("eph: clean-exited session dropped before its hold");
    if (ppidOf(eph_pid) != bpid) fail("eph: worker of a held session is gone");
    while (sessionState(sock_path, allocator, "ephemeral") != .absent) {
        if (clock.nowMs() - exited_seen_ms > hold_ms + 3_000) fail("eph: clean-exited session not dropped from list after its hold");
        _ = c.usleep(100_000);
    }
    // The exit was seen at most one poll plus a metadata push after it
    // happened, so a drop this early means the hold was not applied.
    if (clock.nowMs() - exited_seen_ms < hold_ms - 500) fail("eph: clean-exited session dropped before its hold ended");
    waited = 0;
    while (ppidOf(eph_pid) == bpid) : (waited += 1) {
        if (waited >= 200) fail("eph: clean-exited worker not reaped (still a child of the broker)");
        _ = c.usleep(50_000);
    }
    std.debug.print("smoke-broker: clean-exit hold + reaping ok\n", .{});

    // ── spawn two sessions; each forks a worker ──
    {
        var conn = muxrig.connect(RIG, allocator, sock_path, "spawn");
        defer conn.deinit();
        muxrig.spawnCat(RIG, allocator, &conn, "alpha");
        muxrig.spawnCat(RIG, allocator, &conn, "beta");
    }
    expectSessions(sock_path, allocator, &.{ "alpha", "beta" }, "list: expected 2 sessions after spawn");
    std.debug.print("smoke-broker: spawn x2 + list ok\n", .{});

    // ── attach + input echo through the broker (fd-passing) ──
    attachAndEcho(allocator, sock_path, "alpha", "ALPHA-ECHO-42");
    attachAndEcho(allocator, sock_path, "beta", "BETA-ECHO-99");
    std.debug.print("smoke-broker: attach + input echo via worker ok\n", .{});

    // ── rename from an ATTACHED client. Its fd is worker-owned, so the worker
    // forwards 'N' to the broker, which owns the name table and answers 'n';
    // the rename is broker-authoritative and single-step. ──
    {
        var conn = muxrig.connect(RIG, allocator, sock_path, "rename");
        defer conn.deinit();
        muxrig.tell(RIG, &conn, .attach, .{ .name = "alpha", .kind = "gui" }, .snapshot, "rename");
        muxrig.tell(RIG, &conn, .rename, .{ .name = "alpha", .new_name = "alpha2" }, .ok, "attached client");
        muxrig.tell(RIG, &conn, .rename, .{ .name = "alpha2", .new_name = "beta" }, .err, "attached client, to a taken name");
    }
    expectSessions(sock_path, allocator, &.{ "alpha2", "beta" }, "rename: the list is not alpha2 and beta");
    attachAndEcho(allocator, sock_path, "alpha2", "RENAMED-RECONNECT-17");
    std.debug.print("smoke-broker: attached-client broker-authoritative rename + reconnect ok\n", .{});

    // ── graceful kill ──
    muxrig.once(RIG, allocator, sock_path, .kill, .{ .name = "beta" }, .ok, "graceful");
    expectSessions(sock_path, allocator, &.{"alpha2"}, "kill: expected 1 session left");
    std.debug.print("smoke-broker: graceful kill ok\n", .{});

    // ── crash isolation: spawn a victim, crash its worker, confirm the
    //    broker + the surviving session keep working and no zombie is left ──
    {
        var conn = muxrig.connect(RIG, allocator, sock_path, "victim");
        defer conn.deinit();
        muxrig.spawnCat(RIG, allocator, &conn, "victim");
    }
    expectSessions(sock_path, allocator, &.{ "alpha2", "victim" }, "victim spawn: expected 2 sessions");

    // End its worker (a child of the broker) as a fault would: that also
    // leaves a record, and nothing that it started may have inherited how.
    const program = programOf(sock_path, allocator, "victim");
    const victim_pid = ppidOf(program);
    if (victim_pid <= 0 or ppidOf(victim_pid) != bpid) fail("could not find a worker process to crash");
    defaultSignals(program);
    muxrig.noCoreDumps(victim_pid);
    knowsProgram(allocator, sock_path);
    _ = c.kill(victim_pid, c.SIGSEGV);

    // The crashed worker's session drops from the list (control EOF); the
    // broker, still there to say so, keeps the other one.
    const isolated_by = clock.nowMs() + patience.wait(5_000);
    const survivor = while (true) {
        const lst = listSessions(allocator, sock_path);
        defer lst.deinit();
        if (lst.value.sessions.len == 1) break allocator.dupe(u8, lst.value.sessions[0].name) catch fail("oom");
        if (clock.nowMs() > isolated_by) fail("isolation: dead worker not dropped from list, or its sibling is");
        _ = c.usleep(20_000);
    };
    defer allocator.free(survivor);
    // No zombie left behind (the broker's waitpid reaping ran): a zombie
    // would still be a child of the broker.
    while (ppidOf(victim_pid) == bpid) : (_ = c.usleep(20_000)) {
        if (clock.nowMs() > isolated_by) fail("isolation: crashed worker still a child of the broker");
    }
    crashRecorded(victim_pid, "sketerm-mux session 'victim'");
    crashTold(allocator, sock_path);

    // The surviving session still echoes (proves it was unaffected).
    attachAndEcho(allocator, sock_path, survivor, "SURVIVOR-OK-7");
    std.debug.print("smoke-broker: crash isolation (SIGSEGV worker) ok, with a record\n", .{});

    // ── mcp backlog gap + live-mirror resync THROUGH THE BROKER ──
    // The attach kind must survive the 'A' worker handoff or the
    // whole mcp streaming policy silently never engages (the
    // stale-screenshot bug reproduced only in broker mode).
    @import("smoke_backlog.zig").run(allocator, sock_path);
    std.debug.print("smoke-broker: mcp backlog gap + resync via worker ok\n", .{});

    // ── client input past a sleeping child THROUGH THE BROKER: the
    // worker's poll loop owns the PTY write queue there. ──
    @import("smoke_input_backlog.zig").run(allocator, sock_path);
    std.debug.print("smoke-broker: input backlog drained in order via worker ok\n", .{});
    @import("smoke_input_backlog.zig").runUnderFlood(allocator, sock_path);
    std.debug.print("smoke-broker: input reached a flooding child via worker ok\n", .{});

    // ── external display sessions + the controller lease THROUGH THE
    // BROKER. The hub paths ride the worker's 'Y' datagram and the
    // lease intent rides the 'A' handoff; either omitted and this is
    // silently broken while a unit test of either half passes. ──
    @import("smoke_display.zig").run(allocator, sock_path);
    // Host-clipboard paste into real wl-clipboard apps: the paste_request
    // ask rides the 'A' handoff's paste byte to the worker.
    @import("smoke_paste.zig").run(allocator, sock_path);
    std.debug.print("smoke-broker: display sessions + controller lease via worker ok\n", .{});

    // ── correlated native-panel relay THROUGH THE BROKER. Both
    // panel_only and panel_rpc ride the append-only 'A' fd handoff. ──
    @import("smoke_panel_relay.zig").run(allocator, sock_path);
    std.debug.print("smoke-broker: panel relay + panel-only attach via worker ok\n", .{});

    // ── UDP connection tickets THROUGH THE BROKER: an attached
    // client's mint is served by the WORKER, whose Daemon has an
    // empty sock_path and must aim the listener via `broker_sock` —
    // omitted, and the worker-side unit tests stay green while the real
    // GUI path fails. ──
    @import("smoke_ticket.zig").run(allocator, sock_path);
    std.debug.print("smoke-broker: udp connection tickets via worker ok\n", .{});

    // ── post-mortem delivery: a worker whose session died must NOT exit
    //    before a backlogged, non-reading MCP client has been sent the
    //    final log push + `.exit`. 2MB of output far exceeds the socket
    //    buffer, and the client sleeps past the old 8x50ms final flush —
    //    only the bounded worker linger gets the tail across. ──
    {
        var conn = muxrig.connect(RIG, allocator, sock_path, "pm");
        defer conn.deinit();
        muxrig.tell(RIG, &conn, .spawn, .{
            .name = "pm",
            .argv = [_][]const u8{ "sh", "-c", "dd if=/dev/zero bs=1000 count=2000 2>/dev/null | tr '\\0' x; echo; echo SKLOG-SENTINEL; exit 7" },
            .rows = @as(u16, 24),
            .cols = @as(u16, 80),
        }, .ok, "pm");
        muxrig.tell(RIG, &conn, .attach, .{ .name = "pm", .kind = "mcp" }, .snapshot, "pm");
        // Do not read anything: the backlog piles up worker-side.
        _ = c.usleep(2_500_000);
        var got_log = false;
        var got_exit = false;
        var exit_status: i32 = 0;
        var log_json: std.ArrayList(u8) = .empty;
        defer log_json.deinit(allocator);
        while (conn.recvFrame()) |f| {
            defer f.deinit(allocator);
            switch (f.ftype) {
                .log_data => {
                    got_log = true;
                    log_json.clearRetainingCapacity();
                    log_json.appendSlice(allocator, f.payload) catch fail("pm oom");
                },
                .exit => {
                    got_exit = true;
                    if (f.payload.len >= 4) exit_status = std.mem.readInt(i32, f.payload[0..4], .little);
                },
                else => {},
            }
            if (got_exit) break;
        } else |_| {}
        if (!got_log) fail("pm: post-mortem log push lost in worker teardown");
        if (std.mem.indexOf(u8, log_json.items, "SKLOG-SENTINEL") == null) fail("pm: sentinel missing from final log");
        if (!got_exit) fail("pm: exit frame lost in worker teardown");
        if (exit_status != 7) fail("pm: wrong exit status");
    }
    std.debug.print("smoke-broker: post-mortem log outlives worker teardown ok\n", .{});

    // ── quit_idle vs a session spawned in the upgrade window (the
    //    broker answers from its worker table, so the race lives here).
    //    The survivor has proved its point; retire it so the stage
    //    starts from an idle broker. ──
    muxrig.once(RIG, allocator, sock_path, .kill, .{ .name = survivor }, .ok, "survivor");
    @import("smoke_quit_idle.zig").run(allocator, sock_path);

    // Peer messaging between real MCP servers (shared stage, also run by
    // smoke-mux).
    @import("smoke_peers.zig").run(allocator, sock_path, mcp_bin);
    // Peer federation: two more isolated daemons, a hub and a member.
    @import("smoke_peers.zig").runFederation(allocator, mcp_bin);

    // ── clean shutdown ──
    //
    // The shutdown FRAME must be what retires the broker, and it must
    // retire cleanly: no signal, exit code 0 (muxrig.waitBroker decodes
    // the rest: init failure, run() error, a leak in the broker or a
    // worker). The SIGKILL backstop inside it stops a wedged broker from
    // hanging the rig, but reaching it is itself a failure. The budget is
    // 10s: retiring means reaping every worker, and on a loaded CI host
    // that is slow, not wedged.
    muxrig.shutdown(RIG, allocator, sock_path);
    muxrig.waitBroker(RIG, bpid, 10_000);
    muxrig.tidy(RIG, std.fs.path.dirname(sock_path).?);
    @import("smoke_peers.zig").tidy("smoke-broker");

    std.debug.print("smoke-broker: PASS\n", .{});
    return 0;
}
