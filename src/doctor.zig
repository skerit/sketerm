//! `sketerm doctor [host]` — health check for the pieces that bite:
//! binary/daemon version skew (the running daemon keeps old code
//! after an upgrade), socket liveness, terminfo, capability flags.
//! With a host argument it also probes the REMOTE daemon (SSH/UDP).

const std = @import("std");
const c = @import("c.zig").c;
const platform = @import("util/platform.zig");
const wire = @import("mux/wire.zig");
const mux_client = @import("mux/client.zig");
const mux_cli = @import("ipc/mux_cli.zig");
const mux_daemon = @import("mux/daemon.zig");
const ipc_client = @import("ipc/client.zig");
const mcp_registry = @import("ipc/mcp_registry.zig");
const version = @import("version.zig");
const opuscodec = @import("mux/opuscodec.zig");
const vcodec = @import("wlhost/vcodec.zig");
const procinv = @import("procinv.zig");
const relisten = @import("mux/relisten.zig");
const attachprobe = @import("mux/attachprobe.zig");
const crashlog = @import("util/crashlog.zig");
const clock = @import("util/clock.zig");

/// Daemon `list` reply; pre-doctor daemons omit version/caps fields
/// and show up as version "" (reported as "pre-0.1.0 or stale").
const Welcome = struct {
    proto: u32,
    daemon_pid: i64 = 0,
    server_proto: ?u32 = null,
    version: []const u8 = "",
    audio_opus: bool = false,
    video: bool = false,
    /// Runtime-probed encode set (newer daemons); absent = only `video`.
    video_codecs: ?[]const []const u8 = null,
    sessions: []const Sess = &.{},

    const Sess = struct {
        name: []const u8 = "",
        origin_id: []const u8 = "",
        app: bool = false,
        exited: bool = false,
        /// The session child's pid, which is how a session is tied to its worker process.
        pid: i64 = 0,
        /// No-viewer TTL; a probe attach would restart its countdown.
        ttl_secs: u32 = 0,
        /// Build of the binary serving the session ("" = a daemon predating the field).
        worker_build: []const u8 = "",
    };
};

const Palette = struct {
    label: [*:0]const u8,
    good: [*:0]const u8,
    warn: [*:0]const u8,
    note: [*:0]const u8,
    pid: [*:0]const u8,
    isolated: [*:0]const u8,
    durable: [*:0]const u8,
    shared: [*:0]const u8,
    dim: [*:0]const u8,
    reset: [*:0]const u8,

    fn init(enabled: bool) Palette {
        if (!enabled) return .{
            .label = "",
            .good = "",
            .warn = "",
            .note = "",
            .pid = "",
            .isolated = "",
            .durable = "",
            .shared = "",
            .dim = "",
            .reset = "",
        };
        return .{
            .label = "\x1b[1;36m",
            .good = "\x1b[32m",
            .warn = "\x1b[1;31m",
            .note = "\x1b[33m",
            .pid = "\x1b[1m",
            .isolated = "\x1b[36m",
            .durable = "\x1b[35m",
            .shared = "\x1b[33m",
            .dim = "\x1b[2m",
            .reset = "\x1b[0m",
        };
    }
};

fn colorAllowed(is_tty: bool, no_color: bool, term: []const u8) bool {
    return is_tty and !no_color and !std.mem.eql(u8, term, "dumb");
}

fn outputPalette() Palette {
    const term = if (c.getenv("TERM")) |value| std.mem.span(@as([*:0]const u8, @ptrCast(value))) else "";
    return Palette.init(colorAllowed(c.isatty(1) != 0, c.getenv("NO_COLOR") != null, term));
}

fn printLabel(palette: Palette, label: [*:0]const u8) void {
    _ = c.printf("%s%-10s%s", palette.label, label, palette.reset);
}

fn onOff(b: bool) [*:0]const u8 {
    return if (b) "on" else "off";
}

/// "h264,av1" / "off" for a codec list, NUL-terminated in `buf`.
fn codecText(list: vcodec.CodecList, buf: *[32]u8) [*:0]const u8 {
    var names: [vcodec.CodecList.cap][]const u8 = undefined;
    return joinCodecs(list.names(&names), buf);
}

fn joinCodecs(names: []const []const u8, buf: *[32]u8) [*:0]const u8 {
    if (names.len == 0) return "off";
    var w: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
    for (names, 0..) |n, i| {
        if (i > 0) w.writeByte(',') catch break;
        w.writeAll(n) catch break;
    }
    buf[w.end] = 0;
    return @ptrCast(buf);
}

/// A daemon's encode set: its list when it reports one, else the
/// pre-negotiation bool (which meant H.264).
fn daemonVideoText(w: Welcome, buf: *[32]u8) [*:0]const u8 {
    if (w.video_codecs) |names| return joinCodecs(names, buf);
    return if (w.video) "h264" else "off";
}

pub fn run(allocator: std.mem.Allocator, args: []const []const u8) u8 {
    const palette = outputPalette();
    var host: ?[]const u8 = null;
    for (args) |a| {
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            _ = c.fputs(
                "Usage: sketerm doctor [host]\n\n" ++
                    "Checks: local daemon reachability + PID + version/proto/capability\n" ++
                    "skew, active MCP servers, GUI sockets, terminfo install, and every\n" ++
                    "running sketerm process of this user (daemons, session workers,\n" ++
                    "helpers), warning about a daemon its own socket no longer reaches\n" ++
                    "and about a session a brief view-only attach cannot reach.\n" ++
                    "Also names the crashes of the last week (not a warning).\n" ++
                    "With a host ([domain.<name>], user@box or udp:box): probes the\n" ++
                    "remote sketerm-mux for the same skew.\n\nExit: 0 healthy, 1 warnings.\n",
                platform.stdout(),
            );
            return 0;
        }
        host = a;
    }

    var warns: u32 = 0;

    printLabel(palette, "binary");
    var dec_buf: [32]u8 = undefined;
    var enc_buf: [32]u8 = undefined;
    _ = c.printf(
        "%s  proto %u  opus:%s video decode:%s encode:%s\n",
        @as([*:0]const u8, version.string),
        @as(c_uint, wire.PROTO_VERSION),
        onOff(opuscodec.available()),
        codecText(vcodec.decodableHere(), &dec_buf),
        codecText(vcodec.encodableHere(), &enc_buf),
    );

    warns += checkDaemon(allocator, null, palette);
    warns += checkMcp(allocator, palette);
    warns += checkGui(allocator, palette);
    warns += checkProcesses(allocator, palette);
    showCrashes(allocator, palette);
    warns += checkTerminfo(allocator, palette);

    if (host) |h_raw| {
        // [domain.<name>] resolution, like the mux CLI.
        var cfg = @import("config.zig").Config.load(allocator);
        defer cfg.deinit();
        const spec = cfg.resolveDomain(h_raw, allocator);
        defer if (spec) |s| allocator.free(s);
        warns += checkDaemon(allocator, if (spec) |s| s else h_raw, palette);
    }

    if (warns == 0) {
        _ = c.printf("%sall checks passed%s\n", palette.good, palette.reset);
        return 0;
    }
    _ = c.printf("%s%u warning(s)%s\n", palette.warn, @as(c_uint, warns), palette.reset);
    return 1;
}

/// Probe one daemon (null = local, no autostart) and report version,
/// proto, capabilities and session count. Returns warning count.
fn checkDaemon(allocator: std.mem.Allocator, host: ?[]const u8, palette: Palette) u32 {
    const label: [*:0]const u8 = if (host == null) "daemon" else "remote";

    var conn: mux_client.Conn = undefined;
    var peer_pid: c.pid_t = 0;
    if (host == null) {
        // Deliberately no autostart: doctor reports, it doesn't mutate.
        const path = mux_daemon.defaultSocketPath(allocator) catch return 1;
        defer allocator.free(path);
        const raw = mux_client.Conn.connect(allocator, path) catch {
            printLabel(palette, "daemon");
            _ = c.printf("%snot running (autostarts on demand) - ok%s\n", palette.dim, palette.reset);
            return 0;
        };
        peer_pid = platform.unixPeerPid(raw.fd) orelse 0;
        conn = mux_client.Conn.probe(allocator, raw) catch {
            printLabel(palette, "daemon");
            _ = c.printf("%saccepts connections but the handshake failed%s\n", palette.warn, palette.reset);
            return 1;
        };
    } else {
        conn = mux_cli.muxConnect(allocator, host) orelse {
            printLabel(palette, "remote");
            _ = c.printf("%.*s: %sUNREACHABLE%s (see error above)\n", @as(c_int, @intCast(host.?.len)), host.?.ptr, palette.warn, palette.reset);
            return 1;
        };
    }
    defer conn.deinit();

    conn.sendFrame(.list, "") catch {
        printLabel(palette, label);
        _ = c.printf("%sconnected but list failed%s\n", palette.warn, palette.reset);
        return 1;
    };
    const f = conn.recvExpectFor(&.{.welcome}, 10_000) catch {
        printLabel(palette, label);
        _ = c.printf("%sconnected but no welcome reply%s\n", palette.warn, palette.reset);
        return 1;
    };
    defer f.deinit(allocator);
    const parsed = std.json.parseFromSlice(Welcome, allocator, f.payload, .{
        .ignore_unknown_fields = true,
    }) catch {
        printLabel(palette, label);
        _ = c.printf("%smalformed list reply%s\n", palette.warn, palette.reset);
        return 1;
    };
    defer parsed.deinit();
    const w = parsed.value;
    const server_proto = w.server_proto orelse w.proto;

    var live: u32 = 0;
    var apps: u32 = 0;
    for (w.sessions) |s| {
        if (!s.exited) {
            live += 1;
            if (s.app) apps += 1;
        }
    }
    const daemon_pid: c.pid_t = if (w.daemon_pid > 0) @intCast(w.daemon_pid) else peer_pid;

    const ver: []const u8 = if (w.version.len > 0) w.version else "pre-0.1.0 or stale";
    if (host) |h| {
        printLabel(palette, "remote");
        _ = c.printf("%.*s: ", @as(c_int, @intCast(h.len)), h.ptr);
    } else {
        printLabel(palette, "daemon");
    }
    _ = c.printf("%.*s  ", @as(c_int, @intCast(ver.len)), ver.ptr);
    if (daemon_pid > 0) {
        _ = c.printf("%spid %d%s  ", palette.pid, daemon_pid, palette.reset);
    } else {
        _ = c.printf("%spid ?%s  ", palette.dim, palette.reset);
    }
    var dv_buf: [32]u8 = undefined;
    _ = c.printf(
        "proto %u (selected %u)  opus:%s video:%s  %u session(s), %u app\n",
        @as(c_uint, server_proto),
        @as(c_uint, w.proto),
        onOff(w.audio_opus),
        daemonVideoText(w, &dv_buf),
        @as(c_uint, live),
        @as(c_uint, apps),
    );

    var warns: u32 = 0;
    if (w.proto == 0) {
        _ = c.printf("          %swarning: no shared terminal profile; sessions are preserved but cannot be attached%s\n", palette.warn, palette.reset);
        warns += 1;
    }
    if (server_proto != wire.PROTO_VERSION) {
        _ = c.printf("          %snote: protocol skew uses negotiated profile %u%s\n", palette.note, @as(c_uint, w.proto), palette.reset);
    }
    const standing = conn.standing();
    if (standing != .same) {
        const what: []const u8 = switch (standing) {
            .older => "an older build. Windows of this sketerm ask it to make room, and it does once nothing would be lost",
            .newer => "a newer build, which stays",
            .other, .same => "another build of the same version, which stays because nothing says which one is newer",
        };
        var line_buf: [640]u8 = undefined;
        const line = std.fmt.bufPrintSentinel(&line_buf, "build {s}, this sketerm is {s}: {s}. `sketerm mux{s}{s} handover` replaces it now or says what is in the way; the sessions run on", .{
            conn.serverBuild(), @import("build_options").commit, what, if (host == null) "" else " ", host orelse "",
        }, 0) catch "another build";
        const warn = standing == .older and host == null;
        _ = c.printf("          %s%s: %s%s\n", if (warn) palette.warn else palette.note, @as([*:0]const u8, if (warn) "warning" else "note"), line.ptr, palette.reset);
        if (warn) warns += 1;
    }
    if (opuscodec.available() != w.audio_opus) {
        _ = c.printf("          %snote: opus mismatch (binary %s, daemon %s) - audio falls back to raw PCM%s\n", palette.note, onOff(opuscodec.available()), onOff(w.audio_opus), palette.reset);
    }
    return warns;
}

const DaemonStats = struct {
    pid: c.pid_t = 0,
    sessions: u32 = 0,
    apps: u32 = 0,
};

const McpMuxState = union(enum) {
    not_started: void,
    broken: void,
    running: DaemonStats,
};

fn daemonStatsAt(allocator: std.mem.Allocator, socket: []const u8) !DaemonStats {
    const raw = try mux_client.Conn.connect(allocator, socket);
    const peer_pid = platform.unixPeerPid(raw.fd) orelse 0;
    var conn = try mux_client.Conn.probe(allocator, raw);
    defer conn.deinit();
    try conn.sendFrame(.list, "");
    const frame = try conn.recvExpectFor(&.{.welcome}, 10_000);
    defer frame.deinit(allocator);
    const parsed = try std.json.parseFromSlice(Welcome, allocator, frame.payload, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    var stats = DaemonStats{
        .pid = if (parsed.value.daemon_pid > 0) @intCast(parsed.value.daemon_pid) else peer_pid,
    };
    for (parsed.value.sessions) |session| {
        if (session.exited) continue;
        stats.sessions += 1;
        if (session.app) stats.apps += 1;
    }
    return stats;
}

fn pathExists(path: []const u8) bool {
    var z: [4096]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&z, "{s}", .{path}, 0) catch return false;
    return c.access(path_z.ptr, c.F_OK) == 0;
}

fn modeColor(palette: Palette, mode: mcp_registry.Mode) [*:0]const u8 {
    return switch (mode) {
        .isolated => palette.isolated,
        .durable => palette.durable,
        .shared => palette.shared,
    };
}

fn zspan(value: [*:0]const u8) []const u8 {
    return std.mem.span(value);
}

fn writeMcpRow(writer: *std.Io.Writer, palette: Palette, entry: mcp_registry.Entry, state: McpMuxState) !void {
    const identity_raw = entry.displayName();
    const identity = if (identity_raw.len == 0) "-" else identity_raw[0..@min(identity_raw.len, 18)];
    try writer.print("          {s}pid {d}{s}  {s}{s:<9}{s} {s:<18}  ", .{
        zspan(palette.pid),
        entry.pid,
        zspan(palette.reset),
        zspan(modeColor(palette, entry.mode)),
        entry.mode.text(),
        zspan(palette.reset),
        identity,
    });
    switch (state) {
        .not_started => {
            try writer.print("{s}mux not started{s}", .{ zspan(palette.dim), zspan(palette.reset) });
        },
        .broken => {
            try writer.print("{s}mux socket unreachable{s}", .{ zspan(palette.warn), zspan(palette.reset) });
        },
        .running => |stats| {
            if (stats.pid > 0) {
                try writer.print("mux {s}pid {d}{s}  {d} session(s), {d} app", .{
                    zspan(palette.good), stats.pid, zspan(palette.reset), stats.sessions, stats.apps,
                });
            } else {
                try writer.print("mux {s}pid ?{s}  {d} session(s), {d} app", .{
                    zspan(palette.dim), zspan(palette.reset), stats.sessions, stats.apps,
                });
            }
        },
    }
    if (entry.legacy) try writer.print(" {s}[pre-registry]{s}", .{ zspan(palette.dim), zspan(palette.reset) });
    try writer.writeByte('\n');
}

/// Inventory live MCP servers without autostarting any of their mux daemons.
fn checkMcp(allocator: std.mem.Allocator, palette: Palette) u32 {
    const entries = mcp_registry.list(allocator, true) catch {
        printLabel(palette, "mcp");
        _ = c.printf("%scannot read live-server registry%s\n", palette.warn, palette.reset);
        return 1;
    };
    defer mcp_registry.freeEntries(allocator, entries);

    printLabel(palette, "mcp");
    _ = c.printf("%s%u active server(s)%s\n", palette.good, @as(c_uint, @intCast(entries.len)), palette.reset);
    var warns: u32 = 0;
    for (entries) |entry| {
        const state: McpMuxState = if (entry.mux_socket.len == 0)
            .{ .not_started = {} }
        else if (daemonStatsAt(allocator, entry.mux_socket)) |stats|
            .{ .running = stats }
        else |_| if (pathExists(entry.mux_socket)) blk: {
            warns += 1;
            break :blk .{ .broken = {} };
        } else .{ .not_started = {} };
        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        writeMcpRow(&aw.writer, palette, entry, state) catch continue;
        const row = aw.written();
        _ = c.fwrite(row.ptr, 1, row.len, platform.stdout());
    }
    return warns;
}

/// Count live GUI instance sockets and unlink stale ones — the same
/// self-heal `sketerm cli` auto-discovery does, so leftovers can't
/// accumulate on machines where discovery never runs (SKETERM_SOCKET
/// set, or an explicit --socket everywhere).
fn checkGui(allocator: std.mem.Allocator, palette: Palette) u32 {
    const rt = platform.runtimeDir();
    const dir_z = std.fmt.allocPrintSentinel(allocator, "{s}/sketerm", .{rt}, 0) catch return 1;
    defer allocator.free(dir_z);
    var live: u32 = 0;
    var stale: u32 = 0;
    if (c.g_dir_open(dir_z.ptr, 0, null)) |dir| {
        defer c.g_dir_close(dir);
        while (c.g_dir_read_name(dir)) |name_c| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(name_c)));
            if (!std.mem.endsWith(u8, name, ".sock")) continue;
            if (std.mem.eql(u8, name, "mux.sock")) continue;
            const path = std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dir_z, name }, 0) catch continue;
            defer allocator.free(path);
            if (ipc_client.socketAlive(path)) live += 1 else {
                _ = c.unlink(path.ptr);
                stale += 1;
            }
        }
    }
    printLabel(palette, "gui");
    if (stale > 0) {
        _ = c.printf("%u live instance(s); removed %u stale socket(s) (crash leftovers)\n", @as(c_uint, live), @as(c_uint, stale));
    } else {
        _ = c.printf("%u live instance(s)\n", @as(c_uint, live));
    }
    const in_pane = c.getenv("SKETERM_PANE_ID") != null;
    if (in_pane and c.getenv("SKETERM_SOCKET") == null) {
        _ = c.printf("          %sWARN inside a pane but SKETERM_SOCKET is unset%s\n", palette.warn, palette.reset);
        return 1;
    }
    return 0;
}

/// `adopted`: a session worker whose broker restarted. It is a fork of
/// the old broker, so it looks like a daemon for that socket, but the
/// broker now answering the socket lists its session (daemon_adopt.zig).
const SocketState = enum { serving, gone, taken, refused, unknown, adopted };

const DaemonProbe = struct {
    path: []const u8 = "",
    state: SocketState = .unknown,
    /// Process answering the socket instead, when `state` is `.taken`.
    peer: c.pid_t = 0,
    /// Live sessions the daemon listed; null when it could not be asked.
    sessions: ?u32 = null,
    /// Whether an unreachable daemon gets its socket back by itself (relisten.zig).
    support: relisten.Support = .old_build,
    /// Listed sessions a view-only attach could not reach.
    unattachable: []const Unattachable = &.{},
};

/// A session that lists but does not attach.
const Unattachable = struct {
    name: []const u8,
    /// Build serving it; "" = unknown (the daemon predates `worker_build`).
    build: []const u8,
    /// The listed process holding it; 0 = not found.
    worker_pid: c.pid_t,
    reason: []const u8,
};

/// Deadline for one session's attach probe, connect to snapshot.
const attach_probe_ms: i64 = 3_000;

/// Session names keyed by the listed process holding each session.
const SessionNames = std.AutoHashMapUnmanaged(c.pid_t, std.ArrayList([]const u8));

/// `SKETERM_DOCTOR_UNDER=<dir>` keeps doctor away from daemons whose socket
/// is elsewhere: it finds daemons by process, so a rig's doctor attached to
/// every live session of the user running the rig.
fn mayProbe(path: []const u8) bool {
    const raw = c.getenv("SKETERM_DOCTOR_UNDER") orelse return true;
    const dir = std.mem.trimEnd(u8, std.mem.span(raw), "/");
    return std.mem.startsWith(u8, path, dir) and path.len > dir.len and path[dir.len] == '/';
}

/// Resolve a daemon's socket, check the daemon itself answers it, and note which listed
/// process holds each of its sessions. Reads only; a socket it cannot reach is reported.
fn probeDaemon(a: std.mem.Allocator, inv: *const procinv.Inventory, p: *const procinv.Proc, names: *SessionNames) DaemonProbe {
    const env_buf = a.alloc(u8, 1 << 16) catch return .{};
    const environ = platform.environOfPid(p.pid, env_buf);
    const path = (procinv.daemonSocket(a, p, environ) catch null) orelse return .{};
    if (!mayProbe(path)) return .{ .path = path };
    const support = relisten.support(p.pid, environ);
    const raw = mux_client.Conn.connect(a, path) catch
        return .{ .path = path, .state = if (pathExists(path)) .refused else .gone, .support = support };
    const peer = platform.unixPeerPid(raw.fd) orelse p.pid;
    if (peer != p.pid) {
        var other = raw;
        other.deinit();
        return .{ .path = path, .state = .taken, .peer = peer, .support = support };
    }
    var probe = DaemonProbe{ .path = path, .state = .serving };
    var conn = mux_client.Conn.probe(a, raw) catch return probe;
    defer conn.deinit();
    conn.sendFrame(.list, "") catch return probe;
    const frame = conn.recvExpectFor(&.{.welcome}, 3_000) catch return probe;
    defer frame.deinit(a);
    const welcome = std.json.parseFromSliceLeaky(Welcome, a, frame.payload, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return probe;
    var live: u32 = 0;
    var failed: std.ArrayList(Unattachable) = .empty;
    for (welcome.sessions) |s| {
        if (s.exited) continue;
        live += 1;
        const holder = if (std.math.cast(c.pid_t, s.pid)) |pid| inv.sessionHolder(pid) else null;
        if (holder) |h| {
            const entry = names.getOrPut(a, h.pid) catch null;
            if (entry) |e| {
                if (!e.found_existing) e.value_ptr.* = .empty;
                e.value_ptr.append(a, s.name) catch {};
            }
        }
        // A TTL session counts viewers as occupancy: a probe would
        // postpone its expiry, so doctor leaves it alone.
        if (s.ttl_secs > 0) continue;
        const r = attachprobe.probeAt(a, path, s.name, s.origin_id, attach_probe_ms);
        if (r.outcome.healthy()) continue;
        failed.append(a, .{
            .name = s.name,
            .build = s.worker_build,
            .worker_pid = if (holder) |h| h.pid else 0,
            .reason = a.dupe(u8, r.reason()) catch r.outcome.describe(),
        }) catch {};
    }
    probe.sessions = live;
    probe.unattachable = failed.items;
    return probe;
}

/// A live daemon no client can reach.
fn unreachableDaemon(p: *const procinv.Proc, probe: DaemonProbe) bool {
    if (!p.isDaemon()) return false;
    return switch (probe.state) {
        .gone, .taken, .refused => true,
        .serving, .unknown, .adopted => false,
    };
}

/// Warnings a probe raises: an unreachable daemon, and each session it
/// lists that does not attach.
fn probeWarns(p: *const procinv.Proc, probe: DaemonProbe) u32 {
    if (!p.isDaemon()) return 0;
    return @as(u32, @intCast(probe.unattachable.len)) + @intFromBool(unreachableDaemon(p, probe));
}

fn formatAge(buf: []u8, ms: i64) []const u8 {
    if (ms < 0) return "up ?";
    const s: u64 = @intCast(@divTrunc(ms, 1000));
    return (if (s < 60)
        std.fmt.bufPrint(buf, "up {d}s", .{s})
    else if (s < 3600)
        std.fmt.bufPrint(buf, "up {d}m", .{s / 60})
    else if (s < 86400)
        std.fmt.bufPrint(buf, "up {d}h{d:0>2}m", .{ s / 3600, s / 60 % 60 })
    else
        std.fmt.bufPrint(buf, "up {d}d{d}h", .{ s / 86400, s / 3600 % 24 })) catch "up ?";
}

/// Most session names printed on one daemon row before the rest collapse into a count.
const max_row_sessions = 6;

fn writeProcRow(writer: *std.Io.Writer, palette: Palette, p: *const procinv.Proc, probe: DaemonProbe, sessions: []const []const u8) !void {
    const indent = 10 + 2 * @as(usize, p.depth);
    for (0..indent) |_| try writer.writeByte(' ');
    var label_buf: [96]u8 = undefined;
    var age_buf: [24]u8 = undefined;
    // Unsigned: a signed integer given a width prints its sign ("+101").
    try writer.print("{s}pid {d:<7}{s} {s:<18} {s}{s:<9}{s}", .{
        zspan(palette.pid),
        @as(u32, @intCast(@max(p.pid, 0))),
        zspan(palette.reset),
        p.label(&label_buf),
        zspan(palette.dim),
        formatAge(&age_buf, p.age_ms),
        zspan(palette.reset),
    });
    if (p.isDaemon()) switch (probe.state) {
        .serving => {
            try writer.print(" {s}", .{probe.path});
            if (probe.sessions) |n| try writer.print("  {d} session(s)", .{n});
        },
        .gone => try writer.print(" {s}socket gone: {s}{s}", .{ zspan(palette.warn), probe.path, zspan(palette.reset) }),
        .taken => try writer.print(" {s}{s} is answered by pid {d}{s}", .{ zspan(palette.warn), probe.path, probe.peer, zspan(palette.reset) }),
        .refused => try writer.print(" {s}{s} refuses connections{s}", .{ zspan(palette.warn), probe.path, zspan(palette.reset) }),
        .unknown => try writer.print(" {s}socket unknown{s}", .{ zspan(palette.dim), zspan(palette.reset) }),
        .adopted => try writer.print(" adopted worker of pid {d} ({s})", .{ probe.peer, probe.path }),
    };
    for (sessions[0..@min(sessions.len, max_row_sessions)], 0..) |name, i| {
        try writer.print("{s}'{s}'", .{ if (i == 0) " " else ", ", name });
    }
    if (sessions.len > max_row_sessions) try writer.print(" +{d} more", .{sessions.len - max_row_sessions});
    if (p.folded > 0) try writer.print(" +{d} subprocess(es)", .{p.folded});
    if (p.replaced) try writer.print(" {s}[binary replaced since start]{s}", .{ zspan(palette.note), zspan(palette.reset) });
    try writer.writeByte('\n');

    for (probe.unattachable) |u| {
        for (0..indent + 2) |_| try writer.writeByte(' ');
        try writer.print("{s}WARN session '{s}' cannot be attached: {s} (", .{ zspan(palette.warn), u.name, u.reason });
        if (u.worker_pid > 0) try writer.print("worker pid {d}, ", .{u.worker_pid});
        try writer.print("build {s}){s}\n", .{ if (u.build.len > 0) u.build else "unknown", zspan(palette.reset) });
    }
    if (!unreachableDaemon(p, probe)) return;
    for (0..indent + 2) |_| try writer.writeByte(' ');
    const why = switch (probe.state) {
        .gone => "its socket file was removed",
        .taken => "another daemon now answers its socket",
        else => "its socket refuses connections",
    };
    try writer.print("{s}WARN unreachable: {s}; its sessions live on with no way in{s}\n", .{
        zspan(palette.warn), why, zspan(palette.reset),
    });
    for (0..indent + 4) |_| try writer.writeByte(' ');
    switch (probe.support) {
        .recovers => switch (probe.state) {
            .taken => try writer.print("recovers: takes the socket back once pid {d} stops serving it; it never takes it over\n", .{probe.peer}),
            else => if (relisten.parentReady(probe.path))
                try writer.print("recovers: re-binds {s} within a second, or at once when a client connects\n", .{probe.path})
            else
                try writer.print("recovers: re-binds {s} once its runtime directory exists again\n", .{probe.path}),
        },
        .old_build => try writer.print("old build: cannot recover; `reptyr` can move its shells to a reachable terminal (kill {d} ends them)\n", .{p.pid}),
    }
}

/// List every sketerm process of this user as a tree, warning about daemons nobody can reach.
fn checkProcesses(allocator: std.mem.Allocator, palette: Palette) u32 {
    var inv = procinv.scan(allocator, c.getpid()) catch |err| {
        printLabel(palette, "processes");
        switch (err) {
            error.Unsupported => {
                _ = c.printf("%snot inspectable on this platform%s\n", palette.dim, palette.reset);
                return 0;
            },
            error.OutOfMemory => {
                _ = c.printf("%sout of memory while scanning%s\n", palette.warn, palette.reset);
                return 1;
            },
        }
    };
    defer inv.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var names: SessionNames = .empty;
    const probes = a.alloc(DaemonProbe, inv.procs.len) catch return 1;
    var folded: u32 = 0;
    for (inv.procs, probes) |*p, *probe| {
        probe.* = if (p.isDaemon()) probeDaemon(a, &inv, p, &names) else .{};
        folded += p.folded;
    }
    // A "daemon" whose socket another daemon answers, holding a session
    // that daemon lists, is a worker the restarted broker adopted.
    for (inv.procs, probes) |*p, *probe| {
        if (probe.state == .taken and names.contains(p.pid)) probe.state = .adopted;
    }

    printLabel(palette, "processes");
    if (inv.procs.len == 0) {
        _ = c.printf("%snone running%s\n", palette.dim, palette.reset);
        return 0;
    }
    _ = c.printf("%u running", @as(c_uint, @intCast(inv.procs.len)));
    if (folded > 0) _ = c.printf(", plus %u browser subprocess(es)", @as(c_uint, folded));
    _ = c.printf("\n");

    var warns: u32 = 0;
    for (inv.procs, probes) |*p, probe| {
        const held: []const []const u8 = if (names.get(p.pid)) |list| list.items else &.{};
        var aw: std.Io.Writer.Allocating = .init(a);
        writeProcRow(&aw.writer, palette, p, probe, held) catch continue;
        const row = aw.written();
        _ = c.fwrite(row.ptr, 1, row.len, platform.stdout());
        warns += probeWarns(p, probe);
    }
    return warns;
}

const CRASH_DAYS = 7;

/// The crashes of the last week, on this computer. A fact and no warning: nothing is wrong now because of one.
fn showCrashes(allocator: std.mem.Allocator, palette: Palette) void {
    var buf: [4096:0]u8 = undefined;
    const path = crashlog.defaultPath(&buf) orelse return;
    buf[path.len] = 0;
    const text = tailOf(allocator, buf[0..path.len :0], 1 << 20) catch return;
    defer allocator.free(text);
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    writeCrashes(&aw.writer, palette, path, text, @divTrunc(clock.wallMs(), 1000)) catch return;
    const out = aw.written();
    printLabel(palette, "crashes");
    _ = c.fwrite(out.ptr, 1, out.len, platform.stdout());
}

/// The end of a file, at most `max` bytes. Empty when there is none.
fn tailOf(allocator: std.mem.Allocator, path: [:0]const u8, max: usize) ![]u8 {
    const f = c.fopen(path.ptr, "rb") orelse return allocator.alloc(u8, 0);
    defer _ = c.fclose(f);
    _ = c.fseek(f, 0, c.SEEK_END);
    const size: usize = @intCast(@max(0, c.ftell(f)));
    const want = @min(size, max);
    _ = c.fseek(f, @intCast(size - want), c.SEEK_SET);
    const text = try allocator.alloc(u8, want);
    errdefer allocator.free(text);
    return allocator.realloc(text, c.fread(text.ptr, 1, want, f));
}

fn writeCrashes(writer: *std.Io.Writer, palette: Palette, path: []const u8, text: []const u8, now_s: i64) !void {
    var last: [3]crashlog.Seen = undefined;
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const seen = crashlog.parseRecord(line) orelse continue;
        if (now_s - seen.at_s > CRASH_DAYS * 24 * 60 * 60) continue;
        last[count % last.len] = seen;
        count += 1;
    }
    if (count == 0) return writer.print("none in the last {d} days\n", .{CRASH_DAYS});
    try writer.print("{s}{d} in the last {d} days{s}, newest first; {s}\n", .{ zspan(palette.note), count, CRASH_DAYS, zspan(palette.reset), path });
    for (0..@min(count, last.len)) |back| {
        const seen = last[(count - 1 - back) % last.len];
        try writer.print("          {s} {s}  {s}: {s}\n", .{ seen.when[0..10], seen.when[11..16], seen.who, seen.what });
    }
}

/// Look for the compiled sketerm-256color terminfo entry in the
/// usual databases. Missing is only a warning when TERM references
/// it (the default child TERM is xterm-256color).
fn checkTerminfo(allocator: std.mem.Allocator, palette: Palette) u32 {
    const home = if (c.getenv("HOME")) |h| std.mem.span(h) else "";
    var dirs_buf: [6][]const u8 = undefined;
    var n: usize = 0;
    if (c.getenv("TERMINFO")) |t| {
        dirs_buf[n] = std.mem.span(t);
        n += 1;
    }
    const home_ti = std.fmt.allocPrint(allocator, "{s}/.terminfo", .{home}) catch return 1;
    defer allocator.free(home_ti);
    dirs_buf[n] = home_ti;
    n += 1;
    dirs_buf[n] = "/etc/terminfo";
    n += 1;
    dirs_buf[n] = "/usr/lib/terminfo";
    n += 1;
    dirs_buf[n] = "/usr/share/terminfo";
    n += 1;

    // Two on-disk layouts. ncurses buckets entries by first letter
    // ("s/"), but on a case-INSENSITIVE filesystem it uses that
    // letter's hex code instead ("73/") so "s" and "S" cannot collide
    // — which is what macOS's own `tic` writes into ~/.terminfo. Probe
    // both, or an installed entry reads as missing on every Mac.
    const buckets = [_][]const u8{ "s", "73" };
    for (dirs_buf[0..n]) |d| {
        for (buckets) |b| {
            const p = std.fmt.allocPrintSentinel(allocator, "{s}/{s}/sketerm-256color", .{ d, b }, 0) catch continue;
            defer allocator.free(p);
            if (c.fopen(p.ptr, "rb")) |fh| {
                _ = c.fclose(fh);
                printLabel(palette, "terminfo");
                _ = c.printf("%sok%s  %s\n", palette.good, palette.reset, p.ptr);
                return 0;
            }
        }
    }
    const term = if (c.getenv("TERM")) |t| std.mem.span(t) else "";
    if (std.mem.startsWith(u8, term, "sketerm")) {
        printLabel(palette, "terminfo");
        _ = c.printf("%sWARN%s TERM=%.*s but sketerm-256color is not installed (tic terminfo/sketerm-256color.src)\n", palette.warn, palette.reset, @as(c_int, @intCast(term.len)), term.ptr);
        return 1;
    }
    printLabel(palette, "terminfo");
    _ = c.printf("%sketerm-256color not installed (fine: children default to xterm-256color)%s\n", palette.dim, palette.reset);
    return 0;
}

test "doctor color policy honors terminal capability and NO_COLOR" {
    try std.testing.expect(colorAllowed(true, false, "xterm-256color"));
    try std.testing.expect(!colorAllowed(false, false, "xterm-256color"));
    try std.testing.expect(!colorAllowed(true, true, "xterm-256color"));
    try std.testing.expect(!colorAllowed(true, false, "dumb"));
}

test "doctor MCP rows are aligned and color is optional" {
    const allocator = std.testing.allocator;
    var entry = mcp_registry.Entry{
        .pid = 4242,
        .mode = .isolated,
        .name = try allocator.dupe(u8, ""),
        .profile = try allocator.dupe(u8, ""),
        .log_dir = try allocator.dupe(u8, "/tmp/logs/project-x/"),
        .mux_socket = try allocator.dupe(u8, "/tmp/mux.sock"),
    };
    defer entry.deinit(allocator);

    var plain: std.Io.Writer.Allocating = .init(allocator);
    defer plain.deinit();
    try writeMcpRow(&plain.writer, Palette.init(false), entry, .{ .running = .{
        .pid = 4343,
        .sessions = 2,
        .apps = 1,
    } });
    try std.testing.expect(std.mem.indexOf(u8, plain.written(), "pid 4242") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.written(), "isolated") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.written(), "project-x") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.written(), "mux pid 4343  2 session(s), 1 app") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, plain.written(), 0x1b) == null);

    var colored: std.Io.Writer.Allocating = .init(allocator);
    defer colored.deinit();
    try writeMcpRow(&colored.writer, Palette.init(true), entry, .{ .not_started = {} });
    try std.testing.expect(std.mem.indexOf(u8, colored.written(), "\x1b[1m") != null);
    try std.testing.expect(std.mem.indexOf(u8, colored.written(), "mux not started") != null);
}

test "doctor process rows nest by depth and name what a daemon serves" {
    const allocator = std.testing.allocator;
    const contains = struct {
        fn f(haystack: []const u8, needle: []const u8) !void {
            if (std.mem.indexOf(u8, haystack, needle) == null) {
                std.debug.print("missing '{s}' in: {s}\n", .{ needle, haystack });
                return error.TestUnexpectedResult;
            }
        }
    }.f;

    const worker = procinv.Proc{ .pid = 101, .ppid = 100, .age_ms = 3_725_000, .argv = "sketerm-mux\x00--broker", .name = "sketerm-mux", .replaced = false, .role = .worker, .mode = .daemon, .depth = 1 };
    var plain: std.Io.Writer.Allocating = .init(allocator);
    defer plain.deinit();
    try writeProcRow(&plain.writer, Palette.init(false), &worker, .{}, &.{"main"});
    try std.testing.expectStringStartsWith(plain.written(), "            pid 101 ");
    try contains(plain.written(), "session worker");
    try contains(plain.written(), "up 1h02m");
    try contains(plain.written(), " 'main'");
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, plain.written(), 0x1b));
    try std.testing.expectEqual(@as(u32, 0), probeWarns(&worker, .{}));

    const broker = procinv.Proc{ .pid = 100, .ppid = 1, .age_ms = 90_000_000, .argv = "sketerm-mux\x00--broker", .name = "sketerm-mux", .replaced = true, .role = .daemon, .mode = .daemon };
    const gone = DaemonProbe{ .path = "/run/user/1000/sketerm/mux.sock", .state = .gone };
    var warned: std.Io.Writer.Allocating = .init(allocator);
    defer warned.deinit();
    try writeProcRow(&warned.writer, Palette.init(false), &broker, gone, &.{});
    try contains(warned.written(), " daemon ");
    try contains(warned.written(), "up 1d1h");
    try contains(warned.written(), "socket gone: /run/user/1000/sketerm/mux.sock");
    try contains(warned.written(), "[binary replaced since start]");
    try contains(warned.written(), "WARN unreachable: its socket file was removed");
    try contains(warned.written(), "old build: cannot recover; `reptyr` can move its shells");
    try contains(warned.written(), "kill 100");

    var recovering: std.Io.Writer.Allocating = .init(allocator);
    defer recovering.deinit();
    try writeProcRow(&recovering.writer, Palette.init(false), &broker, .{ .path = "/nonexistent-rt/sketerm/mux.sock", .state = .gone, .support = .recovers }, &.{});
    try contains(recovering.written(), "recovers: re-binds /nonexistent-rt/sketerm/mux.sock once its runtime directory exists again");
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, recovering.written(), "kill"));
    var displaced: std.Io.Writer.Allocating = .init(allocator);
    defer displaced.deinit();
    try writeProcRow(&displaced.writer, Palette.init(false), &broker, .{ .path = "/tmp/a/mux.sock", .state = .taken, .peer = 7, .support = .recovers }, &.{});
    try contains(displaced.written(), "takes the socket back once pid 7 stops serving it");
    try std.testing.expectEqual(@as(u32, 1), probeWarns(&broker, gone));

    var serving: std.Io.Writer.Allocating = .init(allocator);
    defer serving.deinit();
    try writeProcRow(&serving.writer, Palette.init(false), &broker, .{ .path = "/tmp/a/mux.sock", .state = .serving, .sessions = 2 }, &.{});
    try contains(serving.written(), "/tmp/a/mux.sock  2 session(s)");
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, serving.written(), "WARN"));

    // A serving daemon whose sessions list but do not attach warns once per session.
    const stuck = DaemonProbe{ .path = "/tmp/a/mux.sock", .state = .serving, .sessions = 2, .unattachable = &.{
        .{ .name = "Mail", .build = "v0.1.4-12-g8bc57f22", .worker_pid = 4242, .reason = "connection dropped during the attach" },
        .{ .name = "old", .build = "", .worker_pid = 0, .reason = "no screen snapshot arrived" },
    } };
    var unattachable: std.Io.Writer.Allocating = .init(allocator);
    defer unattachable.deinit();
    try writeProcRow(&unattachable.writer, Palette.init(false), &broker, stuck, &.{});
    try contains(unattachable.written(), "WARN session 'Mail' cannot be attached: connection dropped during the attach (worker pid 4242, build v0.1.4-12-g8bc57f22)");
    try contains(unattachable.written(), "WARN session 'old' cannot be attached: no screen snapshot arrived (build unknown)");
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, unattachable.written(), "unreachable"));
    try std.testing.expectEqual(@as(u32, 2), probeWarns(&broker, stuck));
    try std.testing.expectEqual(@as(u32, 0), probeWarns(&worker, stuck));
}

test "doctor names the crashes of the last week, newest first, and no trace lines or undated records" {
    const now = 1_798_229_643; // 2026-12-25T21:14:03+01:00
    const text =
        "sketerm: FATAL SIGSEGV (signal 11 code 1) at 0x50 pid 7 after 3396ms while: (idle: no operation in flight)\n" ++
        "2026-12-18T21:14:02+01:00 [1] sketerm: FATAL SIGBUS (signal 7 code 2) at 0x1\n" ++
        "2026-12-20T08:00:00+01:00 [2] sketerm: FATAL SIGABRT (signal 6 code -6) from itself\n" ++
        "  #0 /usr/lib/libc.so.6+0x9a11c\n" ++
        "2026-12-23T08:00:00+01:00 [3] sketerm-mux broker: FATAL SIGSEGV (signal 11 code 1) at 0x40\n" ++
        "2026-12-24T08:00:00+01:00 [4] sketerm-mux file job 3 (copy): FATAL SIGSEGV (signal 11 code 1) at 0x40\n" ++
        "2026-12-25T20:30:00+01:00 [5] sketerm-mux session 'Chess': FATAL SIGSEGV (signal 11 code 1) at 0x50\n" ++
        "  #0 /usr/bin/sketerm-mux+0x2b128a4\n";
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try writeCrashes(&aw.writer, Palette.init(false), "/s/crash.log", text, now);
    try std.testing.expectEqualStrings(
        \\4 in the last 7 days, newest first; /s/crash.log
        \\          2026-12-25 20:30  sketerm-mux session 'Chess': SIGSEGV (signal 11 code 1) at 0x50
        \\          2026-12-24 08:00  sketerm-mux file job 3 (copy): SIGSEGV (signal 11 code 1) at 0x40
        \\          2026-12-23 08:00  sketerm-mux broker: SIGSEGV (signal 11 code 1) at 0x40
        \\
    , aw.written());
    aw.clearRetainingCapacity();
    try writeCrashes(&aw.writer, Palette.init(false), "/s/crash.log", "", now);
    try std.testing.expectEqualStrings("none in the last 7 days\n", aw.written());
}

test "doctor ages read at a glance" {
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("up ?", formatAge(&buf, -1));
    try std.testing.expectEqualStrings("up 59s", formatAge(&buf, 59_999));
    try std.testing.expectEqualStrings("up 12m", formatAge(&buf, 12 * 60_000));
    try std.testing.expectEqualStrings("up 3h05m", formatAge(&buf, (3 * 3600 + 5 * 60) * 1000));
    try std.testing.expectEqualStrings("up 2d4h", formatAge(&buf, (2 * 86400 + 4 * 3600) * 1000));
}
