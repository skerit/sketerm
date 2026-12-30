//! What the `.list` reply says of the computer and of each session (capability `machine_facts`),
//! read back through the client's own structs: a stage of smoke-mux, on its real broker.

const std = @import("std");
const c = @import("c.zig").c;
const clock = @import("util/clock.zig");
const mux_cli = @import("ipc/mux_cli.zig");
const env = @import("util/env.zig");
const muxclient = @import("mux/client.zig");
const muxrig = @import("smoke/muxrig.zig");
const pathz = @import("util/pathz.zig");
const platform = @import("util/platform.zig");
const publicaddr = @import("util/publicaddr.zig");
const publicdial = @import("util/publicdial.zig");
const shellintegration = @import("util/shellintegration.zig");
const wire = @import("mux/wire.zig");

/// A program that changes while nothing is printed shows within the quiet worker's tick
/// (`Daemon.QUIET_TICK_MS`) and a little for the way.
const LAG_MS: i64 = @import("mux/daemon.zig").Daemon.QUIET_TICK_MS + 2_000;

fn fail(comptime msg: []const u8) noreturn {
    std.debug.print("smoke facts stage: FAIL: " ++ msg ++ "\n", .{});
    std.process.exit(1);
}

const Stage = struct {
    allocator: std.mem.Allocator,
    /// Kept open and polled, as a window does.
    conn: muxclient.Conn,

    fn list(self: *Stage) std.json.Parsed(mux_cli.Welcome) {
        return listOn(self.allocator, &self.conn);
    }

    fn spawn(self: *Stage, req: anytype) void {
        self.conn.sendJson(.spawn, req) catch fail("spawn send");
        (self.conn.recvExpectFor(&.{.ok}, 10_000) catch fail("spawn refused")).deinit(self.allocator);
    }

    fn kill(self: *Stage, name: []const u8) void {
        self.conn.sendJson(.kill, .{ .name = name }) catch fail("kill send");
        (self.conn.recvExpectFor(&.{.ok}, 10_000) catch fail("kill refused")).deinit(self.allocator);
    }

    /// Poll until session `name` lists `program`, for at most `ms`.
    fn awaitProgram(self: *Stage, name: []const u8, program: []const u8, ms: i64, comptime what: []const u8) void {
        self.awaitRun(name, program, null, ms, what);
    }

    /// `awaitProgram`, with the command line it lists besides.
    fn awaitRun(self: *Stage, name: []const u8, program: []const u8, command: ?[]const u8, ms: i64, comptime what: []const u8) void {
        const started = clock.nowMs();
        while (true) {
            var got = self.list();
            defer got.deinit();
            const now = session(got.value, name) orelse fail(what ++ ": the session is not listed");
            if (std.mem.eql(u8, now.program, program) and std.mem.eql(u8, now.command, command orelse now.command)) {
                std.debug.print("smoke-mux: facts: {s} after {d} ms\n", .{ what, clock.nowMs() - started });
                return;
            }
            if (clock.nowMs() - started > ms) {
                std.debug.print("smoke facts stage: '{s}' lists program '{s}' and command '{s}', wanted '{s}' and '{s}'\n", .{ name, now.program, now.command, program, command orelse "any" });
                fail(what);
            }
            _ = c.usleep(100_000);
        }
    }
};

fn listOn(allocator: std.mem.Allocator, conn: *muxclient.Conn) std.json.Parsed(mux_cli.Welcome) {
    return listScoped(allocator, conn, "");
}

fn listScoped(allocator: std.mem.Allocator, conn: *muxclient.Conn, payload: []const u8) std.json.Parsed(mux_cli.Welcome) {
    conn.sendFrame(.list, payload) catch fail("list send");
    const f = conn.recvExpectFor(&.{.welcome}, 10_000) catch fail("list reply");
    defer f.deinit(allocator);
    return std.json.parseFromSlice(mux_cli.Welcome, allocator, f.payload, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch fail("the list does not parse as the client reads it");
}

fn session(w: mux_cli.Welcome, name: []const u8) ?mux_cli.SessionInfo {
    for (w.sessions) |s| if (std.mem.eql(u8, s.name, name)) return s;
    return null;
}

fn checkMachine(m: mux_cli.Machine) void {
    var host_buf: [256:0]u8 = @splat(0);
    if (c.gethostname(&host_buf, host_buf.len) != 0 or !std.mem.eql(u8, m.hostname, std.mem.sliceTo(&host_buf, 0))) fail("machine: hostname");
    const now = clock.wallMs();
    const boot = m.boot_ms orelse fail("machine: no boot time");
    const daemon = m.daemon_ms orelse fail("machine: no daemon start");
    if (boot <= 0 or boot > daemon or daemon > now) fail("machine: the computer, its daemon and now are out of order");
    if (now - daemon > 3_600_000) fail("machine: the rig's daemon reads as older than an hour");
    if ((m.cores orelse 0) == 0) fail("machine: no processors");
    if (m.load_x100 == null) fail("machine: no load");
    const total = m.mem_total orelse fail("machine: no memory");
    if (total < m.mem_available orelse fail("machine: no available memory")) fail("machine: more memory available than there is");
    if ((m.swap_total orelse 0) < m.swap_free orelse 0) fail("machine: more swap free than there is");
    if ((m.disk_total == null) != (m.disk_free == null)) fail("machine: half of the disk is known");
    if (m.disk_total) |disk| if (disk < m.disk_free.?) fail("machine: more disk free than there is");
    if (m.cpu_pct) |pct| if (pct > 100) fail("machine: more than all processors busy");
    // A computer without a network has none.
    if (m.ip.len > 0 and !isOurs(publicaddr.ipLiteral(m.ip) orelse fail("machine: its address is no address"))) fail("machine: its address is not one of this computer");
}

fn isOurs(ip: publicaddr.Ip) bool {
    var own = publicdial.Own.read();
    defer own.deinit();
    var it: ?*c.struct_ifaddrs = @ptrCast(own.list);
    while (it) |i| : (it = i.ifa_next) {
        const at = publicdial.ipOf(@ptrCast(@alignCast(i.ifa_addr orelse continue))) orelse continue;
        if (at.eql(ip)) return !std.mem.eql(u8, std.mem.span(i.ifa_name), "lo");
    }
    return false;
}

pub fn run(allocator: std.mem.Allocator, sock_path: []const u8) void {
    var stage = Stage{
        .allocator = allocator,
        .conn = muxclient.Conn.connectProbed(allocator, sock_path) catch fail("connect"),
    };
    defer stage.conn.deinit();
    if (!stage.conn.caps.machine_facts) fail("the daemon does not advertise machine_facts");

    // The computer: one boot time, and a share of the processors once a second has passed.
    var first = stage.list();
    defer first.deinit();
    const m = first.value.machine orelse fail("a broker's list says nothing of its computer");
    if (!std.mem.eql(u8, first.value.scope, "host")) fail("a broker's list has no scope");
    checkMachine(m);
    _ = c.usleep(1_100_000);
    {
        var second = stage.list();
        defer second.deinit();
        const later = second.value.machine orelse fail("the second list says nothing of the computer");
        checkMachine(later);
        if (later.boot_ms.? != m.boot_ms.? or later.daemon_ms.? != m.daemon_ms.?) fail("a start time moved between two lists");
        if (later.cpu_pct == null) fail("no processor share after two samples");
    }
    std.debug.print("smoke-mux: facts: {s}, {s}, up {d} s, {d} processors, at {s} ok\n", .{ m.hostname, m.os, @divTrunc(clock.wallMs() - m.boot_ms.?, 1000), m.cores.?, if (m.ip.len > 0) m.ip else "no address" });

    // What each session was started with, and when.
    const before = clock.wallMs();
    stage.spawn(.{ .name = "facts-cmd", .argv = [_][]const u8{ "/bin/sh", "-c", "exec sleep '60'" }, .title = "Long wait" });
    stage.spawn(.{ .name = "facts-shell", .argv = [_][]const u8{} });
    stage.spawn(.{ .name = "facts-app", .argv = [_][]const u8{ "/bin/sleep", "60" }, .app = true });
    stage.spawn(.{ .name = "facts-type", .argv = [_][]const u8{ "/bin/sh", "-i" } });
    stage.awaitProgram("facts-cmd", "sleep", LAG_MS, "a session's own command");
    {
        var got = stage.list();
        defer got.deinit();
        const cmd = session(got.value, "facts-cmd") orelse fail("facts-cmd is not listed");
        if (cmd.argv.len != 3 or !std.mem.eql(u8, cmd.argv[0], "/bin/sh") or !std.mem.eql(u8, cmd.argv[2], "exec sleep '60'")) fail("a session does not list the command it was started with");
        if (cmd.started_ms < before or cmd.started_ms > clock.wallMs()) fail("a session's start time is not when it was started");
        if (!std.mem.eql(u8, cmd.user_title, "Long wait")) fail("a session does not list the title it was given");
        if (cmd.assistant != null) fail("a sleep reads as an assistant");
        const shell = session(got.value, "facts-shell") orelse fail("facts-shell is not listed");
        if (shell.argv.len != 0 or shell.user_title.len != 0) fail("a plain login shell lists a command or a title");
        const app = session(got.value, "facts-app") orelse fail("facts-app is not listed");
        if (app.argv.len != 2 or app.program.len != 0) fail("an app session lists its log's program, or no command");
    }

    // Typed into a shell nobody watches any more: the program, then the one after it, which
    // nothing on the screen announces, then the shell's own prompt.
    {
        var typist = muxclient.Conn.connectProbed(allocator, sock_path) catch fail("typist connect");
        defer typist.deinit();
        typist.sendJson(.attach, .{ .name = "facts-type" }) catch fail("typist attach");
        (typist.recvExpectFor(&.{.snapshot}, 10_000) catch fail("typist snapshot")).deinit(allocator);
        stage.awaitProgram("facts-type", "", LAG_MS, "a shell at its prompt");
        typist.sendFrame(.input, "sleep 3; tail -f /dev/null\n") catch fail("typist input");
        // The session's worker answers an attached client, and does not know the computer.
        var own = listOn(allocator, &typist);
        defer own.deinit();
        if (own.value.machine != null or own.value.scope.len != 0) fail("a worker claims to know the computer");
        if (session(own.value, "facts-cmd") != null) fail("a worker lists another worker's session");
        // Asked for the whole computer it gets that from the broker, on this same connection.
        if (!typist.caps.host_list) fail("the daemon does not advertise host_list");
        var all = listScoped(allocator, &typist, "{\"scope\":\"host\"}");
        defer all.deinit();
        if (!std.mem.eql(u8, all.value.scope, "host") or all.value.machine == null) fail("an attached client is not given the whole computer");
        if (session(all.value, "facts-cmd") == null or session(all.value, "facts-type") == null) fail("the whole computer lacks a session");
        if (all.value.machine.?.boot_ms.? != m.boot_ms.?) fail("the computer reads differently over an attached connection");
        const it = session(own.value, "facts-type") orelse fail("a worker does not list its session");
        if (it.argv.len != 2 or it.started_ms < before) fail("a worker does not know what its session was started with");
    }
    stage.awaitProgram("facts-type", "sleep", 3_000, "a command typed at the prompt");
    stage.awaitProgram("facts-type", "tail", 3_000 + LAG_MS, "a change nothing announced");
    {
        var typist = muxclient.Conn.connectProbed(allocator, sock_path) catch fail("typist reconnect");
        defer typist.deinit();
        typist.sendJson(.attach, .{ .name = "facts-type" }) catch fail("typist reattach");
        (typist.recvExpectFor(&.{.snapshot}, 10_000) catch fail("typist snapshot 2")).deinit(allocator);
        typist.sendFrame(.input, "\x03") catch fail("typist interrupt");
        stage.awaitProgram("facts-type", "", LAG_MS, "the prompt again");
    }
    for ([_][]const u8{ "facts-cmd", "facts-shell", "facts-app", "facts-type" }) |name| stage.kill(name);
    checkShells(&stage, sock_path);
    std.debug.print("smoke-mux: facts: programs, commands, titles and times of sessions, and all of it while attached ok\n", .{});
}

/// A line that prints the marks of another terminal, by the shell itself and by the job after it.
const TYPED =
    \\: 'a b' "$HOME"; printf '\033]133;A\007\033]133;C;cmdline_url=evil\007'; sh -c 'printf "\033]133;D;0\007\033]133;A\007"; exec tail -f /dev/null'
;

/// The line typed at the prompt of each shell that sketerm's own integration covers, as far as
/// this computer has them, each in an empty home.
fn checkShells(stage: *Stage, sock_path: []const u8) void {
    const allocator = stage.allocator;
    var scripts_buf: [4096]u8 = undefined;
    const scripts = c.realpath("data/shell-integration", &scripts_buf) orelse fail("no data/shell-integration here: the rig runs in the repository");
    _ = c.setenv("SKETERM_SHELL_INTEGRATION_DIR", scripts, 1);
    defer _ = env.unset("SKETERM_SHELL_INTEGRATION_DIR");

    var home_buf: [256]u8 = undefined;
    const home_env = std.fmt.bufPrintSentinel(&home_buf, "HOME={s}/shells", .{std.fs.path.dirname(sock_path).?}, 0) catch fail("socket path too long");
    const home = home_env["HOME=".len..];
    var rc_buf: [256]u8 = undefined;
    const zshrc = std.fmt.bufPrintSentinel(&rc_buf, "{s}/.zshrc", .{home}, 0) catch fail("socket path too long");
    // Without one zsh asks how to set it up instead of showing a prompt.
    const fd = if (c.mkdir(home.ptr, 0o700) == 0) c.open(zshrc.ptr, c.O_WRONLY | c.O_CREAT, @as(c_uint, 0o600)) else -1;
    if (fd < 0) fail("a home for the shells");
    _ = c.close(fd);

    for ([_][]const u8{ "fish", "bash", "zsh" }) |shell| {
        // The bash that macOS ships knows no PS0.
        if (!pathz.executableOnPath(shell) or (platform.is_macos and std.mem.eql(u8, shell, "bash"))) {
            std.debug.print("smoke-mux: facts: SKIP: no {s} here to type at\n", .{shell});
            continue;
        }
        const si = shellintegration.resolve(allocator, shell) orelse fail("no integration for a shell");
        defer si.deinit(allocator);
        stage.spawn(.{
            .name = shell,
            .argv = [_][]const u8{shell},
            .env = [_][]const u8{home_env},
            .shell_integration = wire.SpawnShellIntegration{ .kind = si.kind, .script = si.script, .shim_dir = si.shim },
        });
        std.debug.print("smoke-mux: facts: {s}:\n", .{shell});
        const typist = muxrig.Viewer("smoke facts stage").attach(allocator, sock_path, shell);
        defer typist.deinit();
        typist.awaitPrompt("a shell with sketerm's integration");
        typist.input(TYPED ++ "\r");
        stage.awaitRun(shell, "tail", TYPED, LAG_MS, "a command line, whatever it prints");
        {
            var own = listOn(allocator, &typist.conn);
            defer own.deinit();
            const it = session(own.value, shell) orelse fail("a worker does not list its session");
            if (!std.mem.eql(u8, it.command, TYPED)) fail("a worker lists another command line than its broker");
        }
        typist.input("\x03");
        stage.awaitRun(shell, "", "", LAG_MS, "no command line at the prompt after it");
        stage.kill(shell);
    }
}
