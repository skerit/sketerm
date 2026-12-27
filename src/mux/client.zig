//! Mux client connection: blocking helpers shared by the smoke
//! test, the TUI picker, and the GUI attach path (which switches
//! the fd to non-blocking and polls it from the GLib loop).

const std = @import("std");
const repeat = @import("../util/repeat.zig").repeat;
const builtin = @import("builtin");
const c = @import("../c.zig").c;
const unsetEnv = @import("../util/env.zig").unset;
const EnvSave = @import("../util/env.zig").Saved;
const wire = @import("wire.zig");
const sockpath = @import("sockpath.zig");
const relisten = @import("relisten.zig");
const upgrade = @import("upgrade.zig");
const deploy = @import("deploy.zig");
const rudp = @import("rudp.zig");
const sshroute = @import("sshroute.zig");
const sshmaster = @import("sshmaster.zig");
const selfexec = @import("selfexec.zig");
const capabilities = @import("capabilities.zig");
pub const tombstones = @import("tombstones.zig");
const vcodec = @import("../wlhost/vcodec.zig");

/// Which video codecs every hello offers (config `app_video_codec`, set
/// by the GUI at startup and on reload): the process's runtime-decodable
/// set, filtered and ordered by this. Takes effect on the next hello, so
/// a live connection keeps what it negotiated until it reconnects.
pub var video_preference: vcodec.Preference = .auto;

/// This process RENDERS forwarded apps (the GUI, appdrive): its hellos
/// say `paste_request:true`, i.e. it answers the daemon's paste_request
/// units with its host clipboard, and list the video codecs it decodes,
/// which means probing (dlopen'ing) the decoders. Plain control clients
/// (the CLI, a GUI-less MCP) leave it false and offer no codec, so `mux
/// list` never loads libavcodec; they never receive app channels, so an
/// empty offer changes nothing they see. Set once, before the first
/// connection that views apps.
pub var app_viewer: bool = false;

/// The codecs a hello offers: probed only in a process that renders apps.
fn helloDecodable() vcodec.CodecList {
    return if (app_viewer) vcodec.decodableHere() else .{};
}

/// The hello's two video fields. `video_codecs` is what a negotiating
/// daemon reads; `video` is all an OLDER daemon reads, and it encodes
/// x264 when that is set, so it must mean exactly "I decode H.264".
pub fn helloVideo(pref: vcodec.Preference, decodable: vcodec.CodecList, names: *[vcodec.CodecList.cap][]const u8) struct { video: bool, video_codecs: []const []const u8 } {
    const offered = vcodec.offer(pref, decodable);
    return .{ .video = offered.contains(.h264), .video_codecs = offered.names(names) };
}

test "only an app-viewing process probes decoders for its hello" {
    const t = std.testing;
    const was = app_viewer;
    defer app_viewer = was;
    app_viewer = false;
    // A control client offers nothing: explicit empty list, video=false,
    // the same fields a lossless-by-choice viewer sends.
    try t.expectEqual(@as(u8, 0), helloDecodable().len);
    var names: [vcodec.CodecList.cap][]const u8 = undefined;
    const vf = helloVideo(video_preference, helloDecodable(), &names);
    try t.expect(!vf.video);
    try t.expectEqual(@as(usize, 0), vf.video_codecs.len);
    app_viewer = true;
    try t.expectEqual(vcodec.decodableHere().len, helloDecodable().len);
}

test "a new GUI's hello keeps an old daemon on x264 (or lossless)" {
    const t = std.testing;
    // The hello struct of a daemon that predates codec negotiation.
    const OldDaemonHello = struct { proto: u32 = 1, video: bool = false };
    var list: vcodec.CodecList = .{};
    list.add(.h264);
    list.add(.av1);
    const cases = [_]struct { pref: vcodec.Preference, decodable: vcodec.CodecList, old_video: bool }{
        .{ .pref = .auto, .decodable = list, .old_video = true },
        // Preferring AV1 still lets an old daemon stream H.264.
        .{ .pref = .av1, .decodable = list, .old_video = true },
        // No H.264 decoder here: an old daemon must stay lossless.
        .{ .pref = .auto, .decodable = vcodec.CodecList.fromNames(&.{"av1"}), .old_video = false },
        .{ .pref = .lossless, .decodable = list, .old_video = false },
    };
    for (cases) |cs| {
        var names: [vcodec.CodecList.cap][]const u8 = undefined;
        const vf = helloVideo(cs.pref, cs.decodable, &names);
        var out: std.Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        try std.json.Stringify.value(.{ .proto = wire.PROTO_VERSION, .video = vf.video, .video_codecs = vf.video_codecs }, .{}, &out.writer);
        const parsed = try std.json.parseFromSlice(OldDaemonHello, t.allocator, out.written(), .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try t.expectEqual(cs.old_video, parsed.value.video);
    }
}
/// The one publish/stop/release mechanism for interrupting a blocking
/// socket from another thread; re-exported so SDK consumers can declare
/// the slot these connect helpers take.
pub const FdCancel = @import("../util/fdcancel.zig").FdCancel;

/// A brokered UDP connection ticket: a single-use listener the remote
/// daemon bound for us, reachable with no ssh bootstrap of our own.
pub const UdpTicket = struct {
    port: u16,
    /// rudp key as hex (fixed length — validated at parse).
    key: [rudp.KEY_LEN * 2]u8,

    pub fn keyhex(self: *const UdpTicket) []const u8 {
        return &self.key;
    }
};

/// Parse an `udp_ticket` frame payload; null = refused or malformed.
pub fn parseUdpTicketReply(allocator: std.mem.Allocator, payload: []const u8) ?UdpTicket {
    const Reply = struct { ok: bool = false, port: u16 = 0, key: []const u8 = "" };
    const parsed = std.json.parseFromSlice(Reply, allocator, payload, .{
        .ignore_unknown_fields = true,
    }) catch return null;
    defer parsed.deinit();
    if (!parsed.value.ok or parsed.value.port == 0) return null;
    if (parsed.value.key.len != rudp.KEY_LEN * 2) return null;
    if (rudp.keyFromHex(parsed.value.key) == null) return null;
    var ticket = UdpTicket{ .port = parsed.value.port, .key = undefined };
    @memcpy(&ticket.key, parsed.value.key);
    return ticket;
}

pub const Transport = enum { local, ssh, udp, tor };
pub const RemoteMode = sshroute.Mode;
pub const RemoteSpec = sshroute.RemoteSpec;
pub const RouteSpec = sshroute.RouteSpec;
const proxyroute = @import("proxyroute.zig");
const logins = @import("logins.zig");

/// Why the last route connect on this thread failed (`Conn.connectRoute`).
threadlocal var route_failure_buf: [384]u8 = undefined;
threadlocal var route_failure_len: usize = 0;
threadlocal var route_refusal: ?proxyroute.Code = null;

/// A hop's refusal code (`proxyroute.Code`), the wire word of a route refusal.
pub const RouteRefusal = proxyroute.Code;

/// The code a hop refused the last route connect on this thread with;
/// null after a success, a non-route connect, or a failure no hop named.
pub fn routeRefusal() ?RouteRefusal {
    return route_refusal;
}

/// The sentence naming the failing hop and the reason, after a route connect
/// on this thread failed; empty after a success or a non-route connect.
pub fn routeFailure() []const u8 {
    return route_failure_buf[0..route_failure_len];
}

fn noteRouteFailure(comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.bufPrint(&route_failure_buf, fmt, args) catch route_failure_buf[0..];
    route_failure_len = text.len;
}

/// What ssh said when the last direct ssh connect on this thread could not
/// reach its host at all (`sshroute.unreachableLine`).
threadlocal var ssh_unreachable_buf: [384]u8 = undefined;
threadlocal var ssh_unreachable_len: usize = 0;

/// ssh's line saying the host could not be reached, after a direct ssh
/// connect on this thread failed that way; empty otherwise.
pub fn sshUnreachable() []const u8 {
    return ssh_unreachable_buf[0..ssh_unreachable_len];
}

/// The last line ssh wrote on stderr when the last direct ssh connect on
/// this thread failed for any reason (a refused login, a missing
/// sketerm-mux); empty after a success or when it wrote nothing.
threadlocal var ssh_said_buf: [384]u8 = undefined;
threadlocal var ssh_said_len: usize = 0;

pub fn sshSaid() []const u8 {
    return ssh_said_buf[0..ssh_said_len];
}

/// The same for a person (`sshroute.reason`), after a route as well.
threadlocal var reason_buf: [200]u8 = undefined;
threadlocal var reason_len: usize = 0;

fn noteReason(said: []const u8) void {
    const text = sshroute.reason(said) orelse "";
    reason_len = @min(text.len, reason_buf.len);
    @memcpy(reason_buf[0..reason_len], text[0..reason_len]);
}

pub const ConnectOptions = struct {
    udp_port_range: ?[]const u8 = null,
    tor_socks_endpoint: []const u8 = @import("socks5_client.zig").DEFAULT_ENDPOINT,
    /// How old a login sketerm's own ControlMaster may carry into a new connection.
    ssh_master: sshmaster.Policy = .{},
    /// Who wants the connection. Without a user it may wait for another one, and is not made (`LoginRefused`) where
    /// the login keeps being refused.
    who: logins.Who = .user,
};

const nowMs = @import("../util/clock.zig").nowMs;
const wallMs = @import("../util/clock.zig").wallMs;

/// Reap a bootstrap SSH that should exit immediately after announcing.
fn reapBootstrapChild(pid: c.pid_t) void {
    var status: c_int = 0;
    var deadline = nowMs() + 500;
    while (nowMs() < deadline) {
        const r = c.waitpid(pid, &status, c.WNOHANG);
        if (r == pid or (r < 0 and std.posix.errno(r) != .INTR)) return;
        _ = c.usleep(10_000);
    }
    _ = c.kill(pid, c.SIGTERM);
    deadline = nowMs() + 250;
    while (nowMs() < deadline) {
        const r = c.waitpid(pid, &status, c.WNOHANG);
        if (r == pid or (r < 0 and std.posix.errno(r) != .INTR)) return;
        _ = c.usleep(10_000);
    }
    _ = c.kill(pid, c.SIGKILL);
    while (true) {
        const r = c.waitpid(pid, &status, 0);
        if (r >= 0 or std.posix.errno(r) != .INTR) break;
    }
}

/// Resolve the sketerm-mux binary: sibling of our own executable
/// first (works for `zig build run` trees), then bare name ($PATH).
pub fn findMuxBinary(buf: *[4096:0]u8) [*:0]const u8 {
    const platform = @import("../util/platform.zig");
    // An override (test rigs run from zig-cache, where neither the
    // sibling nor $PATH is the fresh build) pins the binary outright.
    if (selfexec.binOverride()) |p| return p;
    if (platform.exePathZ(buf)) |exe_path| {
        if (std.mem.lastIndexOfScalar(u8, exe_path, '/')) |slash| {
            const dir_len = slash + 1;
            const want = selfexec.BINARY;
            if (dir_len + want.len < buf.len) {
                @memcpy(buf[dir_len .. dir_len + want.len], want);
                buf[dir_len + want.len] = 0;
                if (c.access(buf, c.X_OK) == 0) return @ptrCast(buf);
            }
        }
    }
    return selfexec.BINARY;
}

/// Whether a live connection to `spec` should try a background upgrade to
/// UDP (and so may report UDP as unavailable): bare auto hosts only, never
/// a route, which is ssh end to end.
pub fn udpUpgradeEligible(spec: []const u8) bool {
    if (RouteSpec.isRoute(spec)) return false;
    if (std.mem.startsWith(u8, spec, "sock:")) return false;
    return RemoteSpec.parse(spec).mode == .auto;
}

/// Whether a remote spec may mint or consume a UDP ticket.
///
/// A ticket IS a transport choice: riding one dials the daemon over UDP
/// directly. Every caller used to strip the mode prefix before asking,
/// so a forced `ssh:` spec silently left its chosen transport and a
/// forced `tor:` spec would have left Tor entirely. The check lives here,
/// on the two functions that mint and consume, so a new call site cannot
/// forget it.
pub fn udpTicketEligible(spec: []const u8) bool {
    // A route is ssh end to end; a ticket would dial its last daemon directly.
    if (RouteSpec.isRoute(spec)) return false;
    return switch (RemoteSpec.parse(spec).mode) {
        .auto, .udp => true,
        .ssh, .tor => false,
    };
}

/// Consume a spawn-time brokered ticket from $SKETERM_UDP_TICKET
/// ("<host> <port> <keyhex>") when it names `host`. Single-use: the
/// variable is cleared on a match — the remote listener serves
/// exactly one connection, so a second consumer would only burn a
/// timeout on it. Main-thread only (getenv/unsetenv are not
/// thread-safe against each other).
pub fn takeTicketFromEnv(host: []const u8) ?UdpTicket {
    if (!udpTicketEligible(host)) return null;
    const raw = c.getenv("SKETERM_UDP_TICKET") orelse return null;
    const s = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
    var it = std.mem.tokenizeScalar(u8, s, ' ');
    const h = it.next() orelse return null;
    const port_s = it.next() orelse return null;
    const key = it.next() orelse return null;
    if (it.next() != null) return null;
    if (!std.mem.eql(u8, h, RemoteSpec.parse(host).host)) return null;
    const port = std.fmt.parseInt(u16, port_s, 10) catch return null;
    if (port == 0 or key.len != rudp.KEY_LEN * 2 or rudp.keyFromHex(key) == null) return null;
    var ticket = UdpTicket{ .port = port, .key = undefined };
    @memcpy(&ticket.key, key);
    _ = unsetEnv("SKETERM_UDP_TICKET");
    return ticket;
}

/// How long a "UDP is down for this host" verdict is trusted before
/// the probe is retried. Long enough that a burst of helper processes
/// (mount, per-file copy jobs) rides one verdict; short enough that a
/// fixed firewall or network change is picked up soon.
const UDP_MEMO_TTL_S: i64 = 600;

/// Stamp path for the per-host UDP memo, under the user cache dir.
fn udpMemoPath(buf: []u8, host: []const u8) ?[:0]const u8 {
    const h = std.hash.Wyhash.hash(0, host);
    if (c.getenv("XDG_CACHE_HOME")) |raw| {
        const base = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
        return std.fmt.bufPrintSentinel(buf, "{s}/sketerm/mux/udp-down-{x:0>16}", .{ base, h }, 0) catch null;
    }
    const home_raw = c.getenv("HOME") orelse return null;
    const home = std.mem.span(@as([*:0]const u8, @ptrCast(home_raw)));
    return std.fmt.bufPrintSentinel(buf, "{s}/.cache/sketerm/mux/udp-down-{x:0>16}", .{ home, h }, 0) catch null;
}

fn udpMemoDown(host: []const u8) bool {
    var buf: [4096]u8 = undefined;
    const path = udpMemoPath(&buf, host) orelse return false;
    var st: c.struct_stat = undefined;
    if (c.stat(path.ptr, &st) != 0) return false;
    const mtime = if (@hasField(c.struct_stat, "st_mtim")) st.st_mtim.tv_sec else st.st_mtimespec.tv_sec;
    return @divTrunc(wallMs(), 1000) - @as(i64, mtime) <= UDP_MEMO_TTL_S;
}

fn udpMemoMark(host: []const u8) void {
    var buf: [4096]u8 = undefined;
    const path = udpMemoPath(&buf, host) orelse return;
    // Parent dirs may not exist yet (fresh cache); build them plainly.
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| {
        var dir_buf: [4096:0]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{path[0..slash]}, 0)) |dir| {
            var i: usize = 1;
            while (i <= dir.len) : (i += 1) {
                if (i == dir.len or dir[i] == '/') {
                    const save = dir[i];
                    dir_buf[i] = 0;
                    _ = c.mkdir(dir.ptr, 0o700);
                    dir_buf[i] = save;
                }
            }
        } else |_| {}
    }
    const fp = c.fopen(path.ptr, "we") orelse return;
    _ = c.fclose(fp);
}

fn udpMemoClear(host: []const u8) void {
    var buf: [4096]u8 = undefined;
    const path = udpMemoPath(&buf, host) orelse return;
    _ = c.unlink(path.ptr);
}

/// What a viewer asks of a session's input: the default (type, and take a
/// free seat lease), watch only, or take control from whoever holds it.
pub const Lease = enum { default, read_only, control };

/// Additive attach properties shared by terminal viewers, future GUI panel
/// presenters, and panel-only requesters.
pub const AttachOptions = struct {
    kind: []const u8 = "",
    origin_id: []const u8 = "",
    read_only: bool = false,
    control: bool = false,
    /// Sent only to a daemon advertising `view_only`.
    view_only: bool = false,
    panel_only: bool = false,
    panel_rpc: u8 = 0,

    /// These options with `lease`'s attach flags; the one place a lease
    /// becomes wire fields.
    pub fn withLease(self: AttachOptions, lease: Lease) AttachOptions {
        var out = self;
        out.read_only = lease == .read_only;
        out.view_only = lease == .read_only;
        out.control = lease == .control;
        return out;
    }
};

pub const AttachIdentity = struct {
    name_buf: [64]u8 = undefined,
    name_len: u8 = 0,
    origin_name_buf: [64]u8 = undefined,
    origin_name_len: u8 = 0,
    origin_id: wire.SessionOriginId = undefined,
    valid: bool = false,

    pub fn name(self: *const AttachIdentity) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn originName(self: *const AttachIdentity) []const u8 {
        return self.origin_name_buf[0..self.origin_name_len];
    }

    pub fn originId(self: *const AttachIdentity) []const u8 {
        return if (self.valid) &self.origin_id else "";
    }

    fn parse(allocator: std.mem.Allocator, payload: []const u8) !AttachIdentity {
        const Meta = struct {
            name: []const u8 = "",
            origin_name: []const u8 = "",
            origin_id: []const u8 = "",
        };
        var parsed = std.json.parseFromSlice(Meta, allocator, payload, .{
            .ignore_unknown_fields = true,
        }) catch return error.MalformedAttachIdentity;
        defer parsed.deinit();
        const meta = parsed.value;
        if (meta.name.len == 0 or meta.name.len > 64 or
            meta.origin_name.len == 0 or meta.origin_name.len > 64 or
            !wire.validSessionOriginId(meta.origin_id))
            return error.MalformedAttachIdentity;
        var identity = AttachIdentity{};
        identity.name_len = @intCast(meta.name.len);
        @memcpy(identity.name_buf[0..meta.name.len], meta.name);
        identity.origin_name_len = @intCast(meta.origin_name.len);
        @memcpy(identity.origin_name_buf[0..meta.origin_name.len], meta.origin_name);
        @memcpy(&identity.origin_id, meta.origin_id);
        identity.valid = true;
        return identity;
    }
};

/// GUI presenter replies share the terminal connection with ordinary traffic.
/// Keep this well below the daemon's 64 MiB relay ceiling so a stalled daemon
/// cannot turn correlated panel replies into a process-sized GTK backlog.
pub const GUI_PANEL_REPLY_BACKLOG: usize = 8 << 20;
pub const DEFAULT_WRITE_TIMEOUT_MS: c_int = 30_000;

pub const Conn = struct {
    allocator: std.mem.Allocator,
    fd: c_int,
    transport: Transport = .local,
    /// Received bytes; the first `rhead` of them are already taken. Read
    /// what is still unread through `unread()`, never `rbuf.items`.
    rbuf: std.ArrayList(u8) = .empty,
    /// Taken prefix of `rbuf`, compacted away lazily: sliding the tail
    /// down after every frame made a drain of N buffered frames cost
    /// O(N * buffered bytes) (a 3 MB disk-usage burst took 30 s).
    rhead: usize = 0,
    /// Complete frames queued by GUI main-loop producers. These are
    /// flushed incrementally without polling so backpressure cannot freeze
    /// GTK.
    wbuf: std.ArrayList(u8) = .empty,
    /// Message from the last daemon `.err` frame seen by `recvExpect`,
    /// so callers can surface the REAL reason ("no such session", …)
    /// instead of a bare `error.DaemonError`.
    last_err: [192]u8 = undefined,
    last_err_len: usize = 0,
    /// Bound on how long sendFrame waits for a full socket buffer to
    /// drain before failing (a wedged daemon must cost an error, not
    /// a hung caller).
    write_timeout_ms: c_int = DEFAULT_WRITE_TIMEOUT_MS,
    /// Why an `.auto` connection came up on SSH instead of UDP. Null
    /// on a UDP connection, on a forced transport, and on local
    /// sockets. Callers surface it so a downgrade names its cause
    /// instead of reading as an unexplained "UDP unavailable".
    udp_error: ?anyerror = null,
    /// Selected core profile and the daemon's newest profile when advertised.
    proto: u32 = 1,
    server_proto: u32 = 1,
    snapshot_version: u8 = @import("snapshot.zig").LEGACY_SNAPSHOT_VERSION,
    /// The daemon's advertised boolean capabilities (`capabilities.Flag`
    /// documents each one and the fallback for its absence). All false
    /// until a welcome is applied, and reset by every welcome, so an
    /// older daemon reached after a reconnect never inherits a newer
    /// one's flags.
    caps: capabilities.Set = .{},
    /// The host can render PDF previews (welcome `pdf_preview`);
    /// meaningful only with `caps.preview_tools`.
    pdf_preview: bool = false,
    /// The daemon's announced build id (git describe); empty from a
    /// daemon that predates the announce. Names a build, orders nothing.
    server_build: [72]u8 = undefined,
    server_build_len: usize = 0,
    /// The daemon's semver as its welcome announced it ("" = none).
    server_version: [32]u8 = undefined,
    server_version_len: usize = 0,
    /// Where the daemon's build stands (`upgrade.Build.time` and `count`).
    server_build_time: ?i64 = null,
    server_build_count: i64 = 0,
    /// Independent panel relay capability advertised by the daemon.
    panel_rpc: u8 = 0,
    attach_identity_pending: bool = false,
    /// Immutable spawn name returned for legacy migration/display metadata.
    panel_origin_name: [64]u8 = undefined,
    panel_origin_name_len: usize = 0,
    /// Lifetime-unique immutable session incarnation returned by attach.
    panel_origin_id: wire.SessionOriginId = undefined,
    panel_origin_id_valid: bool = false,
    /// Last `tombstone_get` request id (replies echo it).
    tombstone_req: u32 = 0,

    /// @throws error.NoDaemon when none listens there, error.DaemonBusy
    ///   when one does and stopped accepting.
    pub fn connect(allocator: std.mem.Allocator, sock_path: []const u8) !Conn {
        return connectWithin(allocator, sock_path, PROBE_MS);
    }

    /// `connect`, waiting at most `timeout_ms` for room in the backlog of a
    /// daemon that stopped accepting.
    fn connectWithin(allocator: std.mem.Allocator, sock_path: []const u8, timeout_ms: i64) !Conn {
        const fd = @import("../util/platform.zig").socketCloexec(c.AF_UNIX, c.SOCK_STREAM, 0);
        if (fd < 0) return error.SocketFailed;
        errdefer _ = c.close(fd);
        var addr: c.struct_sockaddr_un = undefined;
        try sockpath.fillSockaddrUn(&addr, sock_path);
        // Linux bounds an AF_UNIX connect by the send timeout; Darwin
        // refuses at once on a full backlog, so nothing waits there.
        setSendTimeout(fd, @max(timeout_ms, 1));
        if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) != 0) {
            // No socket file, or nobody listening on it: no daemon runs
            // there (never started, or retired), as opposed to one that
            // exists and refuses or breaks.
            return switch (std.posix.errno(@as(c_int, -1))) {
                .NOENT, .CONNREFUSED => error.NoDaemon,
                .AGAIN, .TIMEDOUT => error.DaemonBusy,
                else => error.ConnectFailed,
            };
        }
        setSendTimeout(fd, 0);
        return .{ .allocator = allocator, .fd = fd };
    }

    /// 0 = wait for ever, the default.
    fn setSendTimeout(fd: c_int, ms: i64) void {
        const tv: c.struct_timeval = .{ .tv_sec = @intCast(@divTrunc(ms, 1000)), .tv_usec = @intCast(@rem(ms, 1000) * 1000) };
        _ = c.setsockopt(fd, c.SOL_SOCKET, c.SO_SNDTIMEO, &tv, @sizeOf(c.struct_timeval));
    }

    /// Connect to a specific daemon socket and complete the
    /// hello/welcome probe (proto negotiation — without it the daemon
    /// treats the client as proto 1 and never streams app channels).
    /// NO autostart and no stale-daemon retire: a failed handshake is
    /// an error and never triggers daemon replacement.
    pub fn connectProbed(allocator: std.mem.Allocator, sock_path: []const u8) !Conn {
        return connectProbedWithin(allocator, sock_path, PROBE_MS);
    }

    /// `connectProbed` that takes at most `timeout_ms` (a hook that must
    /// never hold up its client).
    pub fn connectProbedWithin(allocator: std.mem.Allocator, sock_path: []const u8, timeout_ms: i64) !Conn {
        const deadline = nowMs() + timeout_ms;
        const conn = try connectWithin(allocator, sock_path, timeout_ms);
        return probeWithin(allocator, conn, @max(deadline - nowMs(), 1));
    }

    /// `connectProbed` for a person's command, which must not say that no
    /// daemon runs while one hands its sessions over to the next: it waits
    /// for that one, and starts none.
    pub fn connectRunning(allocator: std.mem.Allocator, sock_path: []const u8) !Conn {
        const deadline = nowMs() + LEAVING_MS;
        while (true) {
            return connectProbed(allocator, sock_path) catch |err| {
                const between = switch (err) {
                    error.Disconnected, error.WriteFailed => true,
                    error.NoDaemon => workersWait(sock_path),
                    else => false,
                };
                if (!between or nowMs() >= deadline) return err;
                _ = c.usleep(50_000);
                continue;
            };
        }
    }

    /// Sessions whose daemon has gone listen here for the next one.
    fn workersWait(sock_path: []const u8) bool {
        var buf: [512]u8 = undefined;
        const dir = std.fmt.bufPrintSentinel(&buf, "{s}" ++ @import("daemon_adopt.zig").DIR_SUFFIX, .{sock_path}, 0) catch return false;
        const d = c.opendir(dir.ptr) orelse return false;
        defer _ = c.closedir(d);
        while (c.readdir(d)) |entry| {
            const name: [*:0]const u8 = @ptrCast(&entry.*.d_name);
            if (name[0] != '.') return true;
        }
        return false;
    }

    /// Connect to the local daemon, spawning it (sibling binary,
    /// $PATH fallback) and retrying for ~2s when it isn't running.
    /// Sends the hello/welcome probe like the remote transports do —
    /// it announces OUR proto version, which gates whether the
    /// daemon offers byte channels (Wayland app forwarding).
    pub fn connectLocalAutostart(allocator: std.mem.Allocator) !Conn {
        return connectLocalAutostartAt(allocator, null);
    }

    /// Whole seconds; when set in the autostarting process, every PRIVATE
    /// instance daemon it spawns gets `--idle-exit N`. `sketerm mcp` sets
    /// it; the per-user daemon (default socket) never takes it.
    pub const IDLE_EXIT_ENV = "SKETERM_MUX_IDLE_EXIT";

    /// Set once by `sketerm mcp` at startup: a PER-USER daemon this process
    /// autostarts gets an environment without `USER_DAEMON_SCRUB`, because
    /// every shell the user opens there later inherits it. Private instance
    /// daemons keep the environment as it is.
    pub var scrub_user_daemon_env: bool = false;

    /// What an MCP server's environment carries that the per-user daemon it
    /// autostarts must not pass on: the assistant's own variables (a
    /// trailing `*` is a prefix) and this server's.
    pub const USER_DAEMON_SCRUB = [_][]const u8{
        "CLAUDE*",
        "AI_AGENT",
        "SKETERM_MCP_*",
        IDLE_EXIT_ENV,
        @import("../util/lifetime.zig").ENV,
    };

    /// Whether the `NAME=VALUE` environment entry `entry` is one
    /// `USER_DAEMON_SCRUB` names.
    pub fn userDaemonScrubs(entry: []const u8) bool {
        const name = entry[0 .. std.mem.indexOfScalar(u8, entry, '=') orelse entry.len];
        for (USER_DAEMON_SCRUB) |s| {
            const hit = if (std.mem.endsWith(u8, s, "*")) std.mem.startsWith(u8, name, s[0 .. s.len - 1]) else std.mem.eql(u8, name, s);
            if (hit) return true;
        }
        return false;
    }

    /// A unit test's autostarted daemon reads its config and state here,
    /// beside its private socket: `<socket dir>/xdg-config` and
    /// `xdg-state`, never the user's. Without this every test run's
    /// daemon read the real config.conf and came up as the user's peer hub.
    pub fn testDaemonXdg(sock_path: []const u8, config_buf: *[4096:0]u8, state_buf: *[4096:0]u8) error{BadPath}!struct { config: [:0]const u8, state: [:0]const u8 } {
        const dir = std.fs.path.dirname(sock_path) orelse return error.BadPath;
        return .{
            .config = std.fmt.bufPrintSentinel(config_buf, "{s}/xdg-config", .{dir}, 0) catch return error.BadPath,
            .state = std.fmt.bufPrintSentinel(state_buf, "{s}/xdg-state", .{dir}, 0) catch return error.BadPath,
        };
    }

    /// The per-user daemon when one runs already: never starts one and
    /// never signals an orphan, so a background retry has no side effect.
    /// Takes at most `REDIAL_MS`.
    /// @throws error.NoDaemon when none listens on the default socket.
    pub fn connectLocalExisting(allocator: std.mem.Allocator) !Conn {
        if (builtin.is_test) return error.TestNeedsPrivateDaemon;
        const path = try sockpath.defaultSocketPath(allocator);
        defer allocator.free(path);
        return connectProbedWithin(allocator, path, REDIAL_MS);
    }

    /// `connectLocalExisting` runs inside a server's only loop, which
    /// answers nothing meanwhile; a daemon this slow is tried again later.
    const REDIAL_MS: i64 = 1_000;

    /// Like `connectLocalAutostart`, but against `sock_path` when given —
    /// a PRIVATE daemon instance (its aux sockets live next to the socket),
    /// used by `sketerm mcp` isolation. null = the shared per-user daemon.
    /// In a unit test only a private socket is allowed (`error.TestNeedsPrivateDaemon`
    /// otherwise: that is the user's live daemon), and the daemon it starts
    /// gets `testDaemonXdg`'s config and state.
    pub fn connectLocalAutostartAt(allocator: std.mem.Allocator, sock_path: ?[]const u8) !Conn {
        // A daemon that has just agreed to make room for its successor still
        // takes connections, and hangs up before it says hello.
        const deadline = nowMs() + LEAVING_MS;
        while (true) {
            return autostartOnce(allocator, sock_path) catch |err| {
                if ((err != error.Disconnected and err != error.WriteFailed) or nowMs() >= deadline) return err;
                _ = c.usleep(50_000);
                continue;
            };
        }
    }

    /// How long a daemon that hangs up is taken for one that is leaving.
    const LEAVING_MS: i64 = 3_000;

    /// The local daemon, of this build when it can be had: one of an older
    /// build is asked to make room, and the connection is to its successor.
    pub fn connectLocalNewest(allocator: std.mem.Allocator) !Conn {
        var conn = try connectLocalAutostart(allocator);
        if (!conn.upgradeStaleIdle(allocator, null)) return conn;
        conn.deinit();
        return connectSuccessor(allocator, null);
    }

    /// The daemon after one that agreed to go. Until that one has left, a
    /// connection can still reach it.
    pub fn connectSuccessor(allocator: std.mem.Allocator, sock_path: ?[]const u8) !Conn {
        const deadline = nowMs() + LEAVING_MS;
        while (true) {
            var conn = try connectLocalAutostartAt(allocator, sock_path);
            // Still old at the end: another window started its own again.
            if (!conn.buildStale() or nowMs() >= deadline) return conn;
            conn.deinit();
            _ = c.usleep(50_000);
        }
    }

    fn autostartOnce(allocator: std.mem.Allocator, sock_path: ?[]const u8) !Conn {
        if (builtin.is_test and sock_path == null) return error.TestNeedsPrivateDaemon;
        const path = if (sock_path) |p|
            try allocator.dupe(u8, p)
        else
            try sockpath.defaultSocketPath(allocator);
        defer allocator.free(path);
        if (Conn.connect(allocator, path)) |conn| {
            return probe(allocator, conn);
        } else |err| if (err == error.DaemonBusy) return err; // it holds the sessions: no second one
        // A daemon that lost this path (its runtime dir was removed) still
        // holds sessions; bring it back instead of starting a second one.
        if (relisten.reclaim(allocator, path)) {
            if (Conn.connect(allocator, path)) |conn| return probe(allocator, conn) else |err| if (err == error.DaemonBusy) return err;
        }

        // NUL-terminated socket arg for the child; prepared before fork
        // (no allocation between fork and exec).
        var sock_z_buf: [4096:0]u8 = undefined;
        const sock_z: ?[*:0]const u8 = if (sock_path != null)
            (std.fmt.bufPrintSentinel(&sock_z_buf, "{s}", .{path}, 0) catch return error.BadPath).ptr
        else
            null;
        // Validated here so a bad value costs nothing in the child: the
        // daemon is started WITHOUT the flag rather than not at all. Only
        // an explicitly addressed instance socket takes it -- the
        // per-user daemon (default path) must never retire itself, even
        // when autostarted from inside an MCP-spawned shell that
        // inherited the knob.
        const idle_exit: ?[*:0]const u8 = blk: {
            if (sock_path == null) break :blk null;
            const v = c.getenv(IDLE_EXIT_ENV) orelse break :blk null;
            const s = std.mem.span(@as([*:0]const u8, @ptrCast(v)));
            _ = std.fmt.parseInt(u32, s, 10) catch break :blk null;
            break :blk @ptrCast(v);
        };
        const scrub = sock_path == null and scrub_user_daemon_env;
        var test_config_buf: [4096:0]u8 = undefined;
        var test_state_buf: [4096:0]u8 = undefined;
        const test_xdg = if (builtin.is_test) try testDaemonXdg(path, &test_config_buf, &test_state_buf) else {};
        const pid = c.fork();
        if (pid == 0) {
            _ = c.setsid();
            if (scrub) @import("../util/platform.zig").dropEnvironment(&userDaemonScrubs);
            if (builtin.is_test) {
                _ = c.setenv("XDG_CONFIG_HOME", test_xdg.config.ptr, 1);
                _ = c.setenv("XDG_STATE_HOME", test_xdg.state.ptr, 1);
            }
            // Detach stdio before exec. The daemon outlives the client
            // that autostarted it, so inheriting its stdout/stderr wedges
            // any pipeline or $(...) that client sits in: the shell waits
            // for EVERY writer to close the pipe and the daemon never
            // does, so `sketerm mux spawn x | cat` hangs forever the one
            // time it also has to start the daemon. Nothing is lost —
            // lifecycle and warnings go to mux.log either way.
            const devnull = c.open("/dev/null", c.O_RDWR);
            if (devnull >= 0) {
                _ = c.dup2(devnull, 0);
                _ = c.dup2(devnull, 1);
                _ = c.dup2(devnull, 2);
                if (devnull > 2) _ = c.close(devnull);
            }
            var bin_buf: [4096:0]u8 = undefined;
            const bin = findMuxBinary(&bin_buf);
            var argv: [7:null]?[*:0]const u8 = .{ bin, null, null, null, null, null, null };
            var n: usize = 1;
            // Every current daemon is a broker regardless; the flag is
            // for an OLDER installed binary, which still had a
            // single-process mode and must come up isolated too.
            argv[n] = selfexec.BROKER_FLAG;
            n += 1;
            if (sock_z) |z| {
                argv[n] = selfexec.SOCKET_FLAG;
                argv[n + 1] = z;
                n += 2;
            }
            if (idle_exit) |secs| {
                argv[n] = "--idle-exit";
                argv[n + 1] = secs;
            }
            _ = c.execvp(bin, @ptrCast(@constCast(&argv)));
            c._exit(127);
        }
        var tries: u32 = 0;
        while (tries < 40) : (tries += 1) {
            _ = c.usleep(50_000);
            if (Conn.connect(allocator, path)) |conn| {
                return probe(allocator, conn);
            } else |err| if (err == error.DaemonBusy) return err;
        }
        return error.MuxDaemonUnreachable;
    }

    /// hello → welcome round trip; consumes the welcome so the
    /// stream is clean for the caller's own frames.
    pub fn probe(allocator: std.mem.Allocator, conn_in: Conn) !Conn {
        return probeWithin(allocator, conn_in, PROBE_MS);
    }

    /// How long `probe` waits for the welcome.
    pub const PROBE_MS: i64 = 10_000;

    /// `probe` waiting at most `timeout_ms` for the welcome.
    pub fn probeWithin(allocator: std.mem.Allocator, conn_in: Conn, timeout_ms: i64) !Conn {
        var conn = conn_in;
        errdefer conn.deinit();
        try conn.sendHello();
        // Bounded: a daemon that accepts but never answers (wedged,
        // swap-thrashing) must fail the connect, not hang the caller.
        const w = try conn.recvExpectFor(&.{.welcome}, timeout_ms);
        defer w.deinit(allocator);
        conn.applyWelcome(allocator, w.payload);
        return conn;
    }

    fn hello(self: *Conn, comptime queue_only: bool, deadline_ms: ?i64) !void {
        var names: [vcodec.CodecList.cap][]const u8 = undefined;
        const vf = helloVideo(video_preference, helloDecodable(), &names);
        const value = .{
            .proto = wire.PROTO_VERSION,
            .min_proto = @as(u32, 1),
            .negotiation = @as(u8, 1),
            .snapshot_max = @import("snapshot.zig").SNAPSHOT_VERSION,
            .native_state_max = wire.NATIVE_STATE_VERSION,
            .audio = true,
            .winstream = true,
            .video = vf.video,
            .video_codecs = vf.video_codecs,
            .panel_rpc = wire.PANEL_RPC_VERSION,
            .paste_request = app_viewer,
        };
        if (queue_only)
            try self.queueJsonUntil(.hello, value, deadline_ms.?)
        else
            try self.sendJson(.hello, value);
    }

    fn sendHello(self: *Conn) !void {
        try self.hello(false, null);
    }

    fn queueHelloUntil(self: *Conn, deadline_ms: i64) !void {
        try self.hello(true, deadline_ms);
    }

    fn applyWelcome(self: *Conn, allocator: std.mem.Allocator, payload: []const u8) void {
        self.proto = 0;
        self.server_proto = 0;
        self.snapshot_version = 0;
        // Parsed apart from the profile fields: a malformed flag value
        // costs the flags, never the negotiated profile.
        self.caps = capabilities.parse(allocator, payload);
        self.pdf_preview = false;
        self.panel_rpc = 0;
        self.attach_identity_pending = false;
        self.server_build_len = 0;
        self.server_version_len = 0;
        self.server_build_time = null;
        self.server_build_count = 0;
        const Probe = struct {
            proto: u32 = 1,
            server_proto: ?u32 = null,
            negotiation: u8 = 0,
            snapshot: u8 = 0,
            panel_rpc: u8 = 0,
            build: []const u8 = "",
            version: []const u8 = "",
            build_time: ?i64 = null,
            build_count: i64 = 0,
            pdf_preview: bool = false,
        };
        if (std.json.parseFromSlice(Probe, allocator, payload, .{ .ignore_unknown_fields = true })) |parsed| {
            defer parsed.deinit();
            const reported = parsed.value.proto;
            self.proto = if (parsed.value.negotiation > 0)
                reported
            else if (reported >= 1 and reported <= wire.PROTO_VERSION)
                reported
            else
                0;
            self.server_proto = parsed.value.server_proto orelse reported;
            self.panel_rpc = @min(parsed.value.panel_rpc, wire.PANEL_RPC_VERSION);
            self.pdf_preview = parsed.value.pdf_preview;
            self.server_build_len = @min(parsed.value.build.len, self.server_build.len);
            @memcpy(self.server_build[0..self.server_build_len], parsed.value.build[0..self.server_build_len]);
            self.server_version_len = @min(parsed.value.version.len, self.server_version.len);
            @memcpy(self.server_version[0..self.server_version_len], parsed.value.version[0..self.server_version_len]);
            self.server_build_time = parsed.value.build_time;
            self.server_build_count = parsed.value.build_count;
            self.snapshot_version = if (parsed.value.snapshot > 0)
                @min(parsed.value.snapshot, @import("snapshot.zig").SNAPSHOT_VERSION)
            else if (self.proto >= 6)
                @import("snapshot.zig").SNAPSHOT_VERSION
            else
                @import("snapshot.zig").LEGACY_SNAPSHOT_VERSION;
        } else |_| {}
    }

    pub fn serverVersion(self: *const Conn) []const u8 {
        return self.server_version[0..self.server_version_len];
    }

    pub fn serverBuild(self: *const Conn) []const u8 {
        return self.server_build[0..self.server_build_len];
    }

    /// The daemon runs an OLDER build than this client. A different build
    /// is not enough: see upgrade.zig for what two that replaced each
    /// other did.
    pub fn buildStale(self: *const Conn) bool {
        return upgrade.Build.mine.newerThan(self.serverOrder());
    }

    /// What orders the daemon's build.
    pub fn serverOrder(self: *const Conn) upgrade.Build {
        return .{ .version = self.serverVersion(), .time = self.server_build_time, .count = self.server_build_count };
    }

    pub fn standing(self: *const Conn) upgrade.Standing {
        return upgrade.standing(self.serverOrder(), self.serverBuild());
    }

    /// Ask a STALE and IDLE daemon to shut down so the caller's
    /// reconnect autostarts the freshly deployed binary. True = the
    /// daemon agreed and this connection is spent; reconnect. Any
    /// refusal or uncertainty leaves the connection usable and returns
    /// false, and so does a daemon that came back as the same old build
    /// before (`upgrade.Budget`). `place` is the host dialed, null for the
    /// local daemon. A daemon advertising `quit_idle` decides atomically
    /// (a session it holds at that instant refuses the request); one
    /// that predates the flag gets the old probe-then-`.shutdown`
    /// sequence, which is racy by construction and kept only for it.
    /// A daemon advertising `worker_handover` is asked to HAND OVER
    /// instead: it retires even while holding sessions, whose workers
    /// keep running and are adopted by the replacement broker.
    pub fn upgradeStaleIdle(self: *Conn, allocator: std.mem.Allocator, place: ?[]const u8) bool {
        var answer: upgrade.Answer = .{};
        return self.askToMakeRoom(allocator, place, &answer);
    }

    /// `upgradeStaleIdle` that says in `answer` what stands in the way; it
    /// stays `.none` when there was nothing to ask.
    pub fn askToMakeRoom(self: *Conn, allocator: std.mem.Allocator, place: ?[]const u8, answer: *upgrade.Answer) bool {
        if (!self.buildStale()) return false;
        if (!upgrade.budget.left(place, self.serverBuild())) {
            answer.refuse("an older window starts it again each time", &.{});
            return false;
        }
        if (!self.askRetire(allocator, false, answer)) return false;
        upgrade.budget.spend(place, self.serverBuild());
        return true;
    }

    /// `askToMakeRoom` for a person who said so: the daemon goes whatever
    /// its age (`upgrade.HANDOVER_COMMAND`), unless it would lose something.
    pub fn handOver(self: *Conn, allocator: std.mem.Allocator, answer: *upgrade.Answer) bool {
        return self.askRetire(allocator, true, answer);
    }

    fn askRetire(self: *Conn, allocator: std.mem.Allocator, by_hand: bool, answer: *upgrade.Answer) bool {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        if (self.caps.quit_idle) {
            const mine: upgrade.Build = .mine;
            self.sendJson(.quit_idle, .{
                .handover = self.caps.worker_handover,
                .version = mine.version,
                .build_time = mine.time,
                .build_count = mine.count,
                .by_hand = by_hand,
            }) catch return false;
            const f = self.recvExpectFor(&.{.ok}, 5_000) catch return false;
            defer f.deinit(allocator);
            const Reply = struct { ok: bool = false, @"error": []const u8 = "", sessions: usize = 0 };
            const reply = std.json.parseFromSliceLeaky(Reply, arena, f.payload, .{
                .ignore_unknown_fields = true,
            }) catch return false;
            answer.sessions = reply.sessions;
            if (reply.ok) answer.kind = .gone else answer.refuse(reply.@"error", if (upgrade.namesJobs(reply.@"error")) self.runningJobs(arena) orelse &.{} else &.{});
            return reply.ok;
        }
        // Sessions? `.list` answers with a welcome-shaped frame
        // carrying `sessions` (the mux CLI's own list path).
        self.sendFrame(.list, "") catch return false;
        {
            const f = self.recvExpectFor(&.{.welcome}, 5_000) catch return false;
            defer f.deinit(allocator);
            const Probe = struct { sessions: []const struct {
                name: []const u8 = "",
            } = &.{} };
            const parsed = std.json.parseFromSliceLeaky(Probe, arena, f.payload, .{
                .ignore_unknown_fields = true,
            }) catch return false;
            if (parsed.sessions.len != 0) {
                answer.refuse(std.fmt.allocPrint(arena, "busy: {d} session(s)", .{parsed.sessions.len}) catch return false, &.{});
                return false;
            }
        }
        const jobs = self.runningJobs(arena) orelse return false;
        if (jobs.len > 0) {
            answer.refuse(std.fmt.allocPrint(arena, "busy: {d} running job(s)", .{jobs.len}) catch return false, jobs);
            return false;
        }
        // Idle and stale: the long-standing shutdown verb, so even a
        // daemon from before this mechanism can be replaced.
        self.sendJson(.shutdown, .{}) catch return false;
        if (self.recvExpectFor(&.{.ok}, 5_000)) |f| f.deinit(allocator) else |_| {}
        answer.kind = .gone;
        return true;
    }

    /// The operations of the daemon's listed jobs that run or are paused;
    /// null when it did not say.
    fn runningJobs(self: *Conn, arena: std.mem.Allocator) ?[]const []const u8 {
        // job_list is req-matched on fs_reply.
        const req: u32 = 0x5f757067; // arbitrary fixed nonce ("_upg")
        self.sendJson(.fs_op, .{ .req = req, .op = "job_list" }) catch return null;
        const f = self.recvExpectFor(&.{.fs_reply}, 5_000) catch return null;
        defer f.deinit(self.allocator);
        const Probe = struct { req: u32 = 0, ok: bool = false, jobs: []const struct {
            state: []const u8 = "",
            op: []const u8 = "",
        } = &.{} };
        const parsed = std.json.parseFromSliceLeaky(Probe, arena, f.payload, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return null;
        if (parsed.req != req or !parsed.ok) return null;
        var ops: std.ArrayList([]const u8) = .empty;
        for (parsed.jobs) |j| {
            if (std.mem.eql(u8, j.state, "running") or std.mem.eql(u8, j.state, "paused")) ops.append(arena, j.op) catch return null;
        }
        return ops.items;
    }

    pub fn deinit(self: *Conn) void {
        _ = c.close(self.fd);
        self.fd = -1;
        self.rbuf.deinit(self.allocator);
        self.rhead = 0;
        self.wbuf.deinit(self.allocator);
    }

    /// Connect to a remote daemon using the requested transport policy.
    ///
    /// Auto mode consults the per-host UDP memo: a host whose UDP probe
    /// failed recently is dialed over ssh IMMEDIATELY instead of every
    /// helper process (mount, cross-copy job) re-burning the probe
    /// budget the GUI already spent. The memo expires, so UDP gets
    /// retried once the network may have changed.
    pub fn connectRemote(allocator: std.mem.Allocator, spec: []const u8, options: ConnectOptions) !Conn {
        return login(allocator, spec, options, dialRemote);
    }

    /// Every dial to another computer: what comes of it is noted for all who dial there (`logins.zig`).
    fn login(allocator: std.mem.Allocator, spec: []const u8, options: ConnectOptions, comptime dial: anytype) anyerror!Conn {
        ssh_unreachable_len = 0;
        ssh_said_len = 0;
        reason_len = 0;
        route_failure_len = 0;
        route_refusal = null;
        // A route never deploys: no earlier connect's outcome may describe it.
        deploy.forgetOutcome();
        if (!logins.begin(spec, options.who)) {
            ssh_said_len = logins.why(spec, ssh_said_buf[0..200]).len;
            return error.LoginRefused;
        }
        if (dial(allocator, spec, options)) |conn| {
            logins.end(spec, .in, "");
            return conn;
        } else |err| {
            logins.end(spec, if (err == error.LoginRefused) .refused else .failed, reason_buf[0..reason_len]);
            return err;
        }
    }

    fn dialRemote(allocator: std.mem.Allocator, spec: []const u8, options: ConnectOptions) !Conn {
        if (std.mem.startsWith(u8, spec, "sock:")) return connectProbed(allocator, spec[5..]);
        if (RouteSpec.isRoute(spec)) return connectRoute(allocator, spec, options);
        const remote = RemoteSpec.parse(spec);
        if (remote.mode == .auto and udpMemoDown(remote.host)) {
            var conn = try connectSshRoute(allocator, remote.host, .direct, options);
            conn.udp_error = error.UdpRecentlyUnavailable;
            return conn;
        }
        const conn = try connectRemoteUsing(allocator, spec, options, connectUdpAuto, connectUdpForced, connectSshDirect, connectSshTor);
        if (conn.transport == .udp) {
            udpMemoClear(remote.host);
        } else if (remote.mode == .auto and conn.udp_error != null) {
            udpMemoMark(remote.host);
        }
        return conn;
    }

    const RemoteConnector = *const fn (std.mem.Allocator, []const u8, ConnectOptions) anyerror!Conn;

    fn connectSshDirect(allocator: std.mem.Allocator, host: []const u8, options: ConnectOptions) !Conn {
        return connectSshRoute(allocator, host, .direct, options);
    }

    fn connectSshTor(allocator: std.mem.Allocator, host: []const u8, options: ConnectOptions) !Conn {
        return connectSshRoute(allocator, host, .tor, options);
    }

    fn connectUdpAuto(allocator: std.mem.Allocator, host: []const u8, options: ConnectOptions) !Conn {
        return connectUdpFor(allocator, host, options.udp_port_range, 6_000, options.ssh_master);
    }

    fn connectUdpForced(allocator: std.mem.Allocator, host: []const u8, options: ConnectOptions) !Conn {
        return connectUdpFor(allocator, host, options.udp_port_range, 20_000, options.ssh_master);
    }

    fn connectRemoteUsing(
        allocator: std.mem.Allocator,
        spec: []const u8,
        options: ConnectOptions,
        auto_udp_connect: RemoteConnector,
        forced_udp_connect: RemoteConnector,
        ssh_connect: RemoteConnector,
        tor_connect: RemoteConnector,
    ) !Conn {
        const remote = RemoteSpec.parse(spec);
        if (!validSshHost(remote.host)) return error.BadPath;
        return switch (remote.mode) {
            .udp => forced_udp_connect(allocator, remote.host, options),
            .ssh => ssh_connect(allocator, remote.host, options),
            .tor => tor_connect(allocator, remote.host, options),
            .auto => auto_udp_connect(allocator, remote.host, options) catch |udp_err| blk: {
                if (sshSaidNo(udp_err)) return udp_err;
                var conn = try ssh_connect(allocator, remote.host, options);
                conn.udp_error = udp_err;
                break :blk conn;
            },
        };
    }

    /// Whether ssh failed for a reason that another try right away meets
    /// again. Each try is one more login, and a server can lock out who
    /// fails too often.
    fn sshSaidNo(err: anyerror) bool {
        return err == error.HostUnreachable or err == error.LoginRefused;
    }

    /// Human-readable cause for an automatic UDP -> SSH downgrade.
    pub fn udpErrorText(e: anyerror) []const u8 {
        return switch (e) {
            error.UdpProxiedHost => "ssh reaches it through a ProxyJump/ProxyCommand hop, so it has no directly reachable address",
            error.UdpBridgeUnreachable => "the announced UDP port never answered and the NAT hole punch did not connect (filtered UDP, or symmetric NAT)",
            error.UdpBridgeEnded => "this computer's sketerm-mux ended without connecting: it is an older one than this program, or cannot resolve the address",
            error.SshTransportFailed => "no UDP announcement came back over ssh (remote sketerm-mux too old, or the bootstrap failed)",
            error.UdpRecentlyUnavailable => "UDP failed for this host moments ago; the probe was skipped and will be retried in a few minutes",
            else => @errorName(e),
        };
    }

    /// What the user's ssh config actually resolves a host spec to.
    /// `hostname` points into the caller's buffer.
    pub const SshTarget = struct {
        hostname: []const u8,
        /// A ProxyJump/ProxyCommand hop means there is no address the
        /// UDP leg can reach directly, however we resolve the name.
        proxied: bool,
    };

    /// Parse `ssh -G` output. Split from the spawn so the parsing is
    /// testable without a live ssh.
    pub fn parseSshConfigOutput(text: []const u8, out: *[256]u8) ?SshTarget {
        var hostname: ?[]const u8 = null;
        var proxied = false;
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| {
            const sp = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
            const key = line[0..sp];
            const val = std.mem.trim(u8, line[sp + 1 ..], " \t");
            if (val.len == 0) continue;
            if (std.mem.eql(u8, key, "hostname")) {
                if (val.len <= out.len) {
                    @memcpy(out[0..val.len], val);
                    hostname = out[0..val.len];
                }
            } else if (std.mem.eql(u8, key, "proxyjump") or std.mem.eql(u8, key, "proxycommand")) {
                // Unset reads as the literal "none" in some versions
                // and is simply absent in others.
                if (!std.mem.eql(u8, val, "none")) proxied = true;
            }
        }
        return .{ .hostname = hostname orelse return null, .proxied = proxied };
    }

    /// Ask ssh itself what a host spec resolves to, so the UDP leg
    /// targets the same machine the SSH leg does.
    ///
    /// `Host` aliases, `HostName` overrides and `Match` blocks all live
    /// in the user's ssh config; sending UDP to the literal spec
    /// resolves nothing when it is an alias, which silently downgraded
    /// every aliased host to SSH. Reimplementing that config parser
    /// here would be a second source of truth, so `ssh -G` is asked
    /// instead -- it only prints the resolved config and never
    /// connects, so an unreachable host costs nothing.
    ///
    /// Null when ssh is missing or too old for `-G`; the caller then
    /// keeps the literal host, which is the pre-existing behaviour.
    fn resolveSshConfig(spec: []const u8, out: *[256]u8, deadline: i64) ?SshTarget {
        var spec_z_buf: [256:0]u8 = undefined;
        const spec_z = std.fmt.bufPrintSentinel(&spec_z_buf, "{s}", .{spec}, 0) catch return null;

        var pipe_fds: [2]c_int = undefined;
        if (c.pipe(&pipe_fds) != 0) return null;
        for (pipe_fds) |fd| _ = c.fcntl(fd, c.F_SETFD, c.FD_CLOEXEC);

        const ssh_bin = sshroute.sshBinary();

        const pid = c.fork();
        if (pid < 0) {
            _ = c.close(pipe_fds[0]);
            _ = c.close(pipe_fds[1]);
            return null;
        }
        if (pid == 0) {
            _ = c.dup2(pipe_fds[1], 1);
            // Config warnings on stderr are not ours to print.
            const devnull = c.open("/dev/null", c.O_WRONLY);
            if (devnull >= 0) _ = c.dup2(devnull, 2);
            _ = c.close(pipe_fds[0]);
            _ = c.close(pipe_fds[1]);
            var argv = [_:null]?[*:0]const u8{ ssh_bin, "-G", spec_z.ptr, null };
            _ = c.execvp(ssh_bin, @ptrCast(@constCast(&argv)));
            c._exit(127);
        }
        _ = c.close(pipe_fds[1]);

        var buf: [8192]u8 = undefined;
        var len: usize = 0;
        while (len < buf.len) {
            const remain = deadline - nowMs();
            if (remain <= 0) break;
            var pfd = c.struct_pollfd{ .fd = pipe_fds[0], .events = c.POLLIN, .revents = 0 };
            const pr = c.poll(&pfd, 1, @intCast(@min(remain, 250)));
            if (pr < 0) {
                if (std.posix.errno(pr) == .INTR) continue;
                break;
            }
            if (pr == 0) continue;
            const n = c.read(pipe_fds[0], buf[len..].ptr, buf.len - len);
            if (n <= 0) break;
            len += @intCast(n);
        }
        _ = c.close(pipe_fds[0]);
        reapBootstrapChild(pid);
        return parseSshConfigOutput(buf[0..len], out);
    }

    /// Mosh-style UDP transport: bootstrap over SSH (run
    /// `sketerm-mux --udp-listen` remotely, read its one-line
    /// "SKETERM-UDP <port> <key>" announcement, ssh exits), then
    /// spawn a local `sketerm-mux --udp-connect` bridge over a
    /// socketpair. Everything downstream is fd-agnostic, same as
    /// the plain SSH transport — but the live connection is
    /// encrypted UDP with roaming + retransmission (rudp.zig).
    /// The bootstrap also carries a best-effort NAT hole punch
    /// (punch.zig): we announce our pre-bound UDP port over ssh
    /// stdin so a NATed remote can probe back at us.
    pub fn connectUdp(allocator: std.mem.Allocator, host: []const u8, port_range: ?[]const u8) !Conn {
        return connectUdpFor(allocator, host, port_range, 20_000, .{});
    }

    fn connectUdpFor(allocator: std.mem.Allocator, host: []const u8, port_range: ?[]const u8, timeout_ms: i64, master: sshmaster.Policy) !Conn {
        // A live route's background UDP upgrade lands here: refuse at once.
        if (RouteSpec.isRoute(host)) return error.RouteIsSshOnly;
        if (!validSshHost(host)) return error.BadPath;
        if (port_range) |r| if (!@import("punch.zig").validPortRange(r)) return error.BadPath;

        // 0. Resolve the UDP target through the user's ssh config
        //    FIRST: a proxied host can never work over UDP, and
        //    finding that out now costs one non-connecting `ssh -G`
        //    instead of a portable-mux deployment round-trip plus the
        //    full bootstrap and handshake timeout.
        var resolved_buf: [256]u8 = undefined;
        var udp_host: []const u8 = if (std.mem.indexOfScalar(u8, host, '@')) |at| host[at + 1 ..] else host;
        if (resolveSshConfig(host, &resolved_buf, nowMs() + timeout_ms)) |target| {
            if (target.proxied) return error.UdpProxiedHost;
            udp_host = target.hostname;
        }

        const deploy_plan = sshroute.Plan.init(host, .direct, @import("socks5_client.zig").DEFAULT_ENDPOINT) catch
            return error.BadPath;
        var prepared = try deploy.prepare(allocator, &deploy_plan);
        defer if (prepared) |*p| p.deinit();
        var command_buf: [4300:0]u8 = undefined;
        const prepared_command: ?[:0]const u8 = if (prepared) |p| blk: {
            if (port_range) |r| {
                break :blk std.fmt.bufPrintSentinel(&command_buf, "exec \"{s}\" --udp-listen --udp-port {s}", .{ p.path, r }, 0) catch return error.BadPath;
            }
            break :blk std.fmt.bufPrintSentinel(&command_buf, "exec \"{s}\" --udp-listen", .{p.path}, 0) catch return error.BadPath;
        } else null;
        // The bootstrap budget starts AFTER deployment: an upload on
        // first contact must not eat the announcement deadline.
        const deadline = nowMs() + timeout_ms;

        // 0.5. Bind the transport's UDP socket EARLY, so its port can
        //      ride the punch line to the remote (below) and the very
        //      same socket can then be inherited by the bridge child —
        //      the remote's punch probes only help if they hit the
        //      port the bridge actually sends from. CLOEXEC stays set
        //      until just before the bridge spawn so the ssh child
        //      never inherits it. Failure = no punch, not no connect.
        const platform = @import("../util/platform.zig");
        var punch_fd: c_int = platform.socketCloexec(c.AF_INET, c.SOCK_DGRAM, 0);
        var punch_port: u16 = 0;
        if (punch_fd >= 0 and punch_fd < 3) {
            // A GUI daemonized with closed stdio can land this on fd
            // 0/1, where the bridge child's dup2-of-the-socketpair
            // would clobber it. Park it above the stdio range.
            const moved = c.fcntl(punch_fd, c.F_DUPFD_CLOEXEC, @as(c_int, 3));
            _ = c.close(punch_fd);
            punch_fd = if (moved >= 0) moved else -1;
        }
        if (punch_fd >= 0) {
            var ba: c.struct_sockaddr_in = std.mem.zeroes(c.struct_sockaddr_in);
            ba.sin_family = c.AF_INET;
            var ga: c.struct_sockaddr_in = undefined;
            var gl: c.socklen_t = @sizeOf(c.struct_sockaddr_in);
            if (c.bind(punch_fd, @ptrCast(&ba), @sizeOf(c.struct_sockaddr_in)) == 0 and
                c.getsockname(punch_fd, @ptrCast(&ga), &gl) == 0)
            {
                punch_port = std.mem.bigToNative(u16, ga.sin_port);
            } else {
                _ = c.close(punch_fd);
                punch_fd = -1;
            }
        }
        defer if (punch_fd >= 0) {
            _ = c.close(punch_fd);
        };

        // 1. Bootstrap: ssh prints the announcement on a pipe; our
        //    punch line goes out on its stdin.
        var host_z_buf: [256:0]u8 = undefined;
        const host_z = std.fmt.bufPrintSentinel(&host_z_buf, "{s}", .{host}, 0) catch return error.BadPath;
        var pipe_fds: [2]c_int = undefined;
        if (c.pipe(&pipe_fds) != 0) return error.SocketFailed;
        for (pipe_fds) |fd| _ = c.fcntl(fd, c.F_SETFD, c.FD_CLOEXEC);
        var in_fds: [2]c_int = .{ -1, -1 };
        if (c.pipe(&in_fds) != 0) in_fds = .{ -1, -1 };
        for (in_fds) |fd| {
            if (fd >= 0) _ = c.fcntl(fd, c.F_SETFD, c.FD_CLOEXEC);
        }
        const ssh_bin = sshroute.sshBinary();
        var range_z_buf: [32:0]u8 = undefined;
        const range_z: ?[:0]const u8 = if (port_range) |r|
            std.fmt.bufPrintSentinel(&range_z_buf, "{s}", .{r}, 0) catch return error.BadPath
        else
            null;
        const ArgvBuf = [sshroute.Args.MAX_OPTIONS + 8:null]?[*:0]const u8;
        var argv: ArgvBuf = @splat(null);
        var argc: usize = 0;
        const push = struct {
            fn f(buf: *ArgvBuf, i: *usize, value: ?[*:0]const u8) void {
                buf[i.*] = value;
                i.* += 1;
            }
        }.f;
        push(&argv, &argc, ssh_bin);
        var route_args = deploy_plan.args(.{ .multiplex = true }) catch return error.BadPath;
        route_args.append(&argv, &argc) catch return error.BadPath;
        if (route_args.multiplexes()) _ = sshmaster.prepare(ssh_bin, &route_args, host, master);
        push(&argv, &argc, host_z.ptr);
        if (prepared_command) |command| {
            push(&argv, &argc, command.ptr);
        } else {
            push(&argv, &argc, selfexec.BINARY);
            push(&argv, &argc, selfexec.Mode.udp_listen.flag().?.ptr);
            if (range_z) |range| {
                push(&argv, &argc, "--udp-port");
                push(&argv, &argc, range.ptr);
            }
        }
        push(&argv, &argc, null);

        // What ssh said, as in `connectSshOnceUsing`.
        const err_fd = scratchFile();
        defer if (err_fd >= 0) {
            _ = c.close(err_fd);
        };
        const pid = c.fork();
        if (pid < 0) {
            _ = c.close(pipe_fds[0]);
            _ = c.close(pipe_fds[1]);
            for (in_fds) |fd| {
                if (fd >= 0) _ = c.close(fd);
            }
            return error.ForkFailed;
        }
        if (pid == 0) {
            _ = c.dup2(pipe_fds[1], 1);
            if (err_fd >= 0) _ = c.dup2(err_fd, 2);
            _ = c.close(pipe_fds[0]);
            _ = c.close(pipe_fds[1]);
            if (in_fds[0] >= 0) {
                _ = c.dup2(in_fds[0], 0);
                _ = c.close(in_fds[0]);
                _ = c.close(in_fds[1]);
            }
            _ = c.execvp(ssh_bin, @ptrCast(@constCast(&argv)));
            c._exit(127);
        }
        _ = c.close(pipe_fds[1]);
        if (in_fds[0] >= 0) _ = c.close(in_fds[0]);

        // Send the punch line NOW, before the announcement round-trip:
        // by the time the remote reads its stdin the line is already
        // buffered, so a new server pays no wait and an old server
        // simply never reads it. Closing the write end gives the
        // remote a fast EOF (and old-server stdin stays untouched).
        // SIGPIPE is neutered process-wide in every entry point that
        // reaches here, so a dead ssh costs an EPIPE, not the process.
        if (in_fds[1] >= 0) {
            if (punch_port != 0) {
                var pl_buf: [32]u8 = undefined;
                if (@import("punch.zig").formatLine(punch_port, &pl_buf)) |pl| {
                    _ = c.write(in_fds[1], pl.ptr, pl.len);
                }
            }
            _ = c.close(in_fds[1]);
        }

        // Read the announcement line with one absolute deadline; an
        // old remote binary or wedged SSH must reach the SSH fallback.
        var line_buf: [512]u8 = undefined;
        var line_len: usize = 0;
        var announce: ?[]const u8 = null;
        outer: while (line_len < line_buf.len) {
            const remain = deadline - nowMs();
            if (remain <= 0) break;
            var pfd = c.struct_pollfd{ .fd = pipe_fds[0], .events = c.POLLIN, .revents = 0 };
            const pr = c.poll(&pfd, 1, @intCast(@min(remain, 250)));
            if (pr < 0) {
                if (std.posix.errno(pr) == .INTR) continue;
                break;
            }
            if (pr == 0) continue;
            const n = c.read(pipe_fds[0], line_buf[line_len..].ptr, line_buf.len - line_len);
            if (n <= 0) break;
            line_len += @intCast(n);
            var start: usize = 0;
            while (std.mem.indexOfScalarPos(u8, line_buf[0..line_len], start, '\n')) |nl| {
                const line = line_buf[start..nl];
                if (std.mem.startsWith(u8, line, "SKETERM-UDP ")) {
                    announce = line;
                    break :outer;
                }
                start = nl + 1;
            }
            if (start > 0) {
                std.mem.copyForwards(u8, line_buf[0 .. line_len - start], line_buf[start..line_len]);
                line_len -= start;
            }
        }
        _ = c.close(pipe_fds[0]);
        reapBootstrapChild(pid);
        const ann = announce orelse return sshBroke(err_fd);
        const parsed_ann = rudp.parseAnnounce(ann) orelse return error.SshTransportFailed;
        var port_buf: [8]u8 = undefined;
        const port = std.fmt.bufPrint(&port_buf, "{d}", .{parsed_ann.port}) catch unreachable;

        // 2. Local UDP bridge child over a socketpair, aimed at the
        // ssh-config-resolved address from step 0.
        return connectUdpBridge(allocator, udp_host, port, parsed_ann.keyhex, punch_fd, deadline);
    }

    /// Spawn the local `--udp-connect` bridge child at
    /// `udp_host:port` and complete the hello/welcome probe.
    /// `punch_fd >= 0` hands the pre-bound punch socket to the
    /// bridge (ssh-bootstrap path only; the ticket path has no punch).
    /// A bridge from before `KEY_ON_STDIN` ends at once: no UDP then,
    /// rather than the key among the arguments.
    fn connectUdpBridge(
        allocator: std.mem.Allocator,
        udp_host: []const u8,
        port: []const u8,
        keyhex: []const u8,
        punch_fd: c_int,
        deadline: i64,
    ) !Conn {
        var mux_bin_buf: [4096:0]u8 = undefined;
        const mux_bin = findMuxBinary(&mux_bin_buf);
        var port_z_buf: [16:0]u8 = undefined;
        const port_z = std.fmt.bufPrintSentinel(&port_z_buf, "{s}", .{port}, 0) catch return error.SshTransportFailed;
        var key_line: [rudp.KEY_LEN * 2 + 1]u8 = undefined;
        if (keyhex.len + 1 != key_line.len) return error.SshTransportFailed;
        @memcpy(key_line[0..keyhex.len], keyhex);
        key_line[keyhex.len] = '\n';
        var bh_z_buf: [256:0]u8 = undefined;
        const bh_z = std.fmt.bufPrintSentinel(&bh_z_buf, "{s}", .{udp_host}, 0) catch return error.BadPath;

        // Hand the pre-bound punch socket to the bridge (fd number as
        // a 4th positional arg; the fd survives spawnOverSocketpair's
        // dup2-of-0/1 untouched once CLOEXEC is dropped). An OLDER
        // bridge binary ignores trailing --udp-connect args, binds its
        // own socket, and merely loses the punch — never the connect.
        var fd_z_buf: [16:0]u8 = undefined;
        var argv2 = [_:null]?[*:0]const u8{
            mux_bin, selfexec.Mode.udp_connect.flag().?.ptr, bh_z.ptr, port_z.ptr, rudp.KEY_ON_STDIN, null, null,
        };
        if (punch_fd >= 0) {
            if (std.fmt.bufPrintSentinel(&fd_z_buf, "{d}", .{punch_fd}, 0)) |fz| {
                _ = c.fcntl(punch_fd, c.F_SETFD, @as(c_int, 0));
                argv2[5] = fz.ptr;
            } else |_| {}
        }
        var conn = try spawnOverSocketpair(allocator, mux_bin, &argv2);
        errdefer conn.deinit();

        // Past this point the bootstrap/ticket already succeeded, so a
        // failure is the UDP path itself not carrying traffic --
        // distinct from "the remote never announced", and the only
        // thing that distinguishes filtered/NAT-mapped UDP for the
        // fallback message.
        const began = nowMs();
        if (!@import("../util/fdio.zig").writeAll(conn.fd, &key_line)) return error.UdpBridgeEnded;
        conn.sendHello() catch return error.UdpBridgeEnded;
        const remain = deadline - nowMs();
        if (remain <= 0) return error.UdpBridgeUnreachable;
        const w = conn.recvExpectFor(&.{.welcome}, remain) catch |err|
            // A bridge that hears nothing holds out far longer than this.
            return if (err == error.Disconnected and nowMs() - began < 3_000) error.UdpBridgeEnded else error.UdpBridgeUnreachable;
        defer w.deinit(allocator);
        conn.applyWelcome(allocator, w.payload);
        conn.transport = .udp;
        return conn;
    }

    /// Ask the daemon at the other end of THIS connection to mint a
    /// single-use UDP listener (connection-ticket brokering). Blocking
    /// helper for DEDICATED connections only: unrelated frames arriving
    /// during the wait are discarded (recvExpectFor) — a GUI terminal
    /// connection must use its async frame dispatch instead.
    pub fn requestUdpTicket(self: *Conn, port_range: ?[]const u8, timeout_ms: i64) !UdpTicket {
        if (!self.caps.udp_ticket) return error.TicketsUnsupported;
        try self.sendJson(.udp_ticket_req, .{ .range = port_range });
        const f = try self.recvExpectFor(&.{.udp_ticket}, timeout_ms);
        defer f.deinit(self.allocator);
        return parseUdpTicketReply(self.allocator, f.payload) orelse error.TicketRefused;
    }

    /// Connect to `host`'s daemon over UDP with a brokered ticket — NO
    /// ssh bootstrap: the listener already exists on the remote and the
    /// key already traveled over an authenticated channel. `ssh -G`
    /// still resolves host aliases (it never connects). No hole punch
    /// rides this path, so a NATed remote costs one bounded failure;
    /// callers fall back to the normal transports.
    pub fn connectUdpTicket(allocator: std.mem.Allocator, host: []const u8, ticket: UdpTicket) !Conn {
        if (!udpTicketEligible(host)) return error.BadPath;
        const bare = RemoteSpec.parse(host).host;
        if (!validSshHost(bare)) return error.BadPath;
        const deadline = nowMs() + 10_000;
        var resolved_buf: [256]u8 = undefined;
        var udp_host: []const u8 = if (std.mem.indexOfScalar(u8, bare, '@')) |at| bare[at + 1 ..] else bare;
        if (resolveSshConfig(bare, &resolved_buf, nowMs() + 3_000)) |target| {
            if (!target.proxied) udp_host = target.hostname;
        }
        var port_buf: [8]u8 = undefined;
        const port = std.fmt.bufPrint(&port_buf, "{d}", .{ticket.port}) catch unreachable;
        const conn = try connectUdpBridge(allocator, udp_host, port, ticket.keyhex(), -1, deadline);
        logins.reached(host);
        return conn;
    }

    /// Connect to a REMOTE host's daemon by running
    /// `ssh -T -o BatchMode=yes <host> sketerm-mux --proxy` over a
    /// socketpair (one fd both ways, so everything downstream is
    /// transport-agnostic). The child is double-forked — it reparents
    /// to init, no zombie to reap. Requires key/agent auth
    /// (BatchMode fails instead of prompting on the protocol pipe).
    /// $SKETERM_SSH overrides the ssh binary (tests fake a remote).
    pub fn connectSsh(allocator: std.mem.Allocator, host: []const u8) !Conn {
        return connectSshWithEndpoint(allocator, host, @import("socks5_client.zig").DEFAULT_ENDPOINT);
    }

    /// Route-aware SSH connect; `tor:` is forced and never downgrades.
    pub fn connectSshWithEndpoint(allocator: std.mem.Allocator, spec: []const u8, tor_endpoint: []const u8) !Conn {
        return connectSshWith(allocator, spec, .{ .tor_socks_endpoint = tor_endpoint });
    }

    /// Route-aware SSH connect with every connect option (`udp_port_range` unused).
    pub fn connectSshWith(allocator: std.mem.Allocator, spec: []const u8, options: ConnectOptions) !Conn {
        return login(allocator, spec, options, dialSsh);
    }

    fn dialSsh(allocator: std.mem.Allocator, spec: []const u8, options: ConnectOptions) !Conn {
        if (RouteSpec.isRoute(spec)) return connectRoute(allocator, spec, options);
        const remote = RemoteSpec.parse(spec);
        const route: sshroute.Route = switch (remote.mode) {
            .auto, .ssh => .direct,
            .tor => .tor,
            .udp => return error.BadPath,
        };
        return connectSshRoute(allocator, remote.host, route, options);
    }

    fn connectSshRoute(allocator: std.mem.Allocator, host: []const u8, route: sshroute.Route, options: ConnectOptions) !Conn {
        if (!validSshHost(host)) return error.BadPath;
        const plan = sshroute.Plan.init(host, route, options.tor_socks_endpoint) catch return error.BadPath;
        var prepared = try deploy.prepare(allocator, &plan);
        defer if (prepared) |*p| p.deinit();
        // `sketerm app` opens TWO connections moments apart (the CLI to
        // spawn the session, then the GUI to attach). When the remote
        // sshd is slow to service new connections — a loaded box stalls
        // the banner/key exchange even though TCP connects instantly —
        // each fresh connection is a dice roll. Multiplexing (in
        // connectSshOnce) collapses them onto one master so only the
        // first pays that cost; this retry covers the master setup
        // itself stalling. Both together turn an intermittent failure
        // into a reliable connect.
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            // The deployed path is retried alongside the PATH spelling:
            // on a host whose ONLY binary is the deployed one, a
            // transient sshd stall on the first attempt must not
            // demote every remaining attempt to fast "command not
            // found" failures.
            if (prepared) |p| {
                if (connectSshOnceUsing(allocator, &plan, p.path, 20_000, options.ssh_master)) |conn| return conn else |err| {
                    if (sshSaidNo(err)) return err;
                }
            }
            if (connectSshOnceUsing(allocator, &plan, null, 20_000, options.ssh_master)) |conn| {
                return conn;
            } else |err| {
                if (sshSaidNo(err) or attempt + 1 >= 3) return err;
                _ = c.usleep(400_000);
            }
        }
    }

    /// Single bounded connect attempt (~20s worst case) — pub for
    /// callers that must not pay connectSsh's 3x retry inline (e.g.
    /// termdrive's transparent reattach inside a drain path).
    pub fn connectSshOnce(allocator: std.mem.Allocator, host: []const u8) !Conn {
        return connectSshOnceWithEndpoint(allocator, host, @import("socks5_client.zig").DEFAULT_ENDPOINT);
    }

    pub fn connectSshOnceWithEndpoint(allocator: std.mem.Allocator, spec: []const u8, tor_endpoint: []const u8) !Conn {
        return connectSshOnceWith(allocator, spec, .{ .tor_socks_endpoint = tor_endpoint });
    }

    /// `connectSshOnceWithEndpoint` with every connect option.
    pub fn connectSshOnceWith(allocator: std.mem.Allocator, spec: []const u8, options: ConnectOptions) !Conn {
        return login(allocator, spec, options, dialSshOnce);
    }

    fn dialSshOnce(allocator: std.mem.Allocator, spec: []const u8, options: ConnectOptions) !Conn {
        if (RouteSpec.isRoute(spec)) return connectRoute(allocator, spec, options);
        const remote = RemoteSpec.parse(spec);
        const route: sshroute.Route = switch (remote.mode) {
            .auto, .ssh => .direct,
            .tor => .tor,
            .udp => return error.BadPath,
        };
        if (!validSshHost(remote.host)) return error.BadPath;
        const plan = sshroute.Plan.init(remote.host, route, options.tor_socks_endpoint) catch return error.BadPath;
        var prepared = deploy.localPath(allocator, &plan);
        defer if (prepared) |*p| p.deinit();
        if (prepared) |p| {
            if (connectSshOnceUsing(allocator, &plan, p.path, 5_000, options.ssh_master)) |conn| return conn else |err| {
                if (sshSaidNo(err)) return err;
            }
        }
        return connectSshOnceUsing(allocator, &plan, null, 15_000, options.ssh_master);
    }

    fn connectSshOnceUsing(allocator: std.mem.Allocator, plan: *const sshroute.Plan, remote_mux: ?[]const u8, timeout_ms: c_int, master: sshmaster.Policy) !Conn {
        var host_z_buf: [256:0]u8 = undefined;
        const host_z = std.fmt.bufPrintSentinel(&host_z_buf, "{s}", .{plan.destination}, 0) catch return error.BadPath;
        const ssh_bin = sshroute.sshBinary();

        // Connection multiplexing — only with the real ssh (a test rig
        // pointed at by $SKETERM_SSH keeps the plain positional argv).
        // ControlMaster=auto reuses an existing master or becomes one;
        // ControlPersist keeps it briefly after the spawning client
        // exits so the GUI's attach a beat later rides the same master
        // (instant — no second banner exchange). %C is a fixed-length
        // hash, so the socket path stays well under the sun_path limit.
        var route_args = plan.args(.{ .multiplex = true }) catch return error.BadPath;
        if (route_args.multiplexes()) _ = sshmaster.prepare(ssh_bin, &route_args, plan.destination, master);
        var argv_buf: [sshroute.Args.MAX_OPTIONS + 8:null]?[*:0]const u8 = @splat(null);
        var n: usize = 0;
        argv_buf[n] = ssh_bin;
        n += 1;
        route_args.append(&argv_buf, &n) catch return error.BadPath;
        // Room for destination + up to two command words + the sentinel.
        if (n + 4 > argv_buf.len) return error.BadPath;
        argv_buf[n] = host_z.ptr;
        n += 1;
        var command_buf: [4300:0]u8 = undefined;
        if (remote_mux) |path| {
            const command = std.fmt.bufPrintSentinel(&command_buf, "exec \"{s}\" {s}", .{ path, selfexec.Mode.proxy.flag().? }, 0) catch return error.BadPath;
            argv_buf[n] = command.ptr;
            n += 1;
        } else {
            argv_buf[n] = selfexec.BINARY;
            argv_buf[n + 1] = selfexec.Mode.proxy.flag().?.ptr;
            n += 2;
        }
        argv_buf[n] = null;

        // ssh's stderr in an unlinked file, as for routes: what it said
        // tells an unreachable host from one that answered.
        const err_fd = scratchFile();
        defer if (err_fd >= 0) {
            _ = c.close(err_fd);
        };
        var conn = try spawnOverSocketpairErr(allocator, ssh_bin, @ptrCast(&argv_buf), err_fd);
        errdefer conn.deinit();

        // Probe the bridge: hello → welcome proves ssh + remote
        // binary + daemon all came up before we hand the conn out.
        // Bound the welcome wait so a stalled banner surfaces as a
        // retryable error instead of hanging the blocking read forever.
        conn.sendHello() catch return sshBroke(err_fd);
        const deadline = nowMs() + timeout_ms;
        waitReadable(conn.fd, deadline) catch return sshBroke(err_fd);
        const remain = deadline - nowMs();
        if (remain <= 0) return sshBroke(err_fd);
        const w = conn.recvExpectFor(&.{.welcome}, remain) catch return sshBroke(err_fd);
        defer w.deinit(allocator);
        conn.applyWelcome(allocator, w.payload);
        conn.transport = if (plan.route == .tor) .tor else .ssh;
        return conn;
    }

    /// An ssh destination that cannot be read as an option.
    pub fn validSshHost(host: []const u8) bool {
        return host.len > 0 and host[0] != '-';
    }

    /// Connect along a `route:` host spec (`sshroute.RouteSpec`): ssh to
    /// the first hop, whose `sketerm-mux --proxy` dials the rest. Always
    /// ssh, whatever transport the first hop would get on its own.
    /// `routeFailure()` names the failing hop and why after an error.
    pub fn connectRoute(allocator: std.mem.Allocator, spec: []const u8, options: ConnectOptions) !Conn {
        route_failure_len = 0;
        route_refusal = null;
        const route = RouteSpec.parse(spec) catch |err| {
            noteRouteFailure("invalid route '{s}': {s}", .{ spec, @errorName(err) });
            return error.BadRoute;
        };
        const plan = sshroute.Plan.init(route.hops()[0], if (route.tor) .tor else .direct, options.tor_socks_endpoint) catch {
            noteRouteFailure("invalid route '{s}': bad first hop", .{spec});
            return error.BadRoute;
        };
        // Every further hop is one more ssh handshake inside the budget.
        const budget: i64 = 20_000 + 10_000 * @as(i64, @intCast(route.hops().len - 1));
        var prepared = deploy.prepare(allocator, &plan) catch |err| {
            noteRouteFailure("route hop {s} did not answer: {s}", .{ route.hops()[0], sshSaid() });
            return if (err == error.LoginRefused) err else error.RouteHopUnreachable;
        };
        defer if (prepared) |*p| p.deinit();
        if (prepared) |p| {
            if (connectRouteOnce(allocator, &route, &plan, p.path, budget, options.ssh_master)) |conn| return conn else |err| switch (err) {
                // Definitive answers from beyond the first hop; the PATH
                // spelling of the first hop cannot change them.
                error.RouteRefused, error.RouteHopTooOld, error.LoginRefused => return err,
                else => {},
            }
        }
        return connectRouteOnce(allocator, &route, &plan, null, budget, options.ssh_master);
    }

    fn connectRouteOnce(allocator: std.mem.Allocator, route: *const RouteSpec, plan: *const sshroute.Plan, remote_mux: ?[]const u8, timeout_ms: i64, master: sshmaster.Policy) !Conn {
        const hops = route.hops();
        const command = proxyroute.remoteCommand(allocator, remote_mux orelse selfexec.BINARY, hops[1..], route.instance) catch return error.BadRoute;
        defer allocator.free(command);
        var host_z_buf: [256:0]u8 = undefined;
        const host_z = std.fmt.bufPrintSentinel(&host_z_buf, "{s}", .{plan.destination}, 0) catch return error.BadRoute;
        const ssh_bin = sshroute.sshBinary();
        var route_args = plan.args(.{ .multiplex = true }) catch return error.BadRoute;
        if (route_args.multiplexes()) _ = sshmaster.prepare(ssh_bin, &route_args, plan.destination, master);
        var argv_buf: [sshroute.Args.MAX_OPTIONS + 8:null]?[*:0]const u8 = @splat(null);
        var n: usize = 0;
        argv_buf[n] = ssh_bin;
        n += 1;
        route_args.append(&argv_buf, &n) catch return error.BadRoute;
        if (n + 3 > argv_buf.len) return error.BadRoute;
        argv_buf[n] = host_z.ptr;
        argv_buf[n + 1] = command.ptr;
        argv_buf[n + 2] = null;

        // ssh's stderr (and every hop's, relayed) lands in an unlinked
        // file: readable after a failure, never a pipe that could fill
        // and stall ssh for the life of the connection.
        const err_fd = scratchFile();
        defer if (err_fd >= 0) {
            _ = c.close(err_fd);
        };
        var conn = try spawnOverSocketpairErr(allocator, ssh_bin, @ptrCast(&argv_buf), err_fd);
        errdefer conn.deinit();
        const deadline = nowMs() + timeout_ms;

        // One status line per routed hop until `ok` (proxyroute.zig).
        var seen: usize = 0;
        while (true) {
            var line_buf: [proxyroute.MAX_LINE]u8 = undefined;
            const line = readStatusLine(conn.fd, &line_buf, deadline) catch |err| return routeBroke(hops[@min(seen, hops.len - 1)], err, err_fd, timeout_ms);
            const status = proxyroute.parseStatus(line) orelse {
                noteRouteFailure("route hop {s} answered something other than a route status", .{hops[@min(seen, hops.len - 1)]});
                return error.RouteProtocol;
            };
            switch (status) {
                .hop => {
                    seen += 1;
                    if (seen >= hops.len) {
                        noteRouteFailure("route hop {s} announced a hop past the end of the route", .{hops[hops.len - 1]});
                        return error.RouteProtocol;
                    }
                },
                .ok => break,
                .err => |e| {
                    noteRouteFailure("{s} refused the route ({s}): {s}", .{ hops[@min(seen, hops.len - 1)], @tagName(e.code), e.msg });
                    route_refusal = e.code;
                    return error.RouteRefused;
                },
            }
        }
        // The last hop's daemon speaks the ordinary protocol from here.
        const last = hops[hops.len - 1];
        conn.sendHello() catch return routeBroke(last, error.EndOfStream, err_fd, timeout_ms);
        const remain = deadline - nowMs();
        if (remain <= 0) return routeBroke(last, error.Timeout, err_fd, timeout_ms);
        const w = conn.recvExpectFor(&.{.welcome}, remain) catch |err|
            return routeBroke(last, if (err == error.Timeout) error.Timeout else error.EndOfStream, err_fd, timeout_ms);
        defer w.deinit(allocator);
        conn.applyWelcome(allocator, w.payload);
        conn.transport = if (plan.route == .tor) .tor else .ssh;
        return conn;
    }

    /// Name why the route stopped at `host`: an older binary's refusal of
    /// the route flags, a timeout, or whatever ssh said.
    fn routeBroke(host: []const u8, err: anyerror, err_fd: c_int, timeout_ms: i64) anyerror {
        var buf: [4096]u8 = undefined;
        const said = scratchRead(err_fd, &buf);
        noteReason(said);
        if (proxyroute.refusedByOldBinary(said)) {
            noteRouteFailure("the sketerm-mux on {s} is too old for routes (it refused the route flags); update sketerm-mux there", .{host});
            return error.RouteHopTooOld;
        }
        if (err == error.Timeout) {
            noteRouteFailure("no answer from route hop {s} within {d}s", .{ host, @divTrunc(timeout_ms, 1000) });
            return error.RouteTimeout;
        }
        const refused = sshroute.refusedLine(said);
        noteRouteFailure("route hop {s} did not answer: {s}", .{ host, refused orelse lastLine(said) });
        return if (refused != null) error.LoginRefused else error.RouteHopUnreachable;
    }

    /// A direct ssh connect failed: `HostUnreachable` (noted for
    /// `sshUnreachable`) when ssh could not reach it at all, `LoginRefused`
    /// when it was not let in.
    pub fn sshBroke(err_fd: c_int) anyerror {
        var buf: [4096]u8 = undefined;
        const said = scratchRead(err_fd, &buf);
        noteReason(said);
        const refused = sshroute.refusedLine(said);
        const kept = std.fmt.bufPrint(&ssh_said_buf, "{s}", .{refused orelse tailLine(said)}) catch ssh_said_buf[0..];
        ssh_said_len = kept.len;
        const line = sshroute.unreachableLine(said) orelse
            return if (refused != null) error.LoginRefused else error.SshTransportFailed;
        const text = std.fmt.bufPrint(&ssh_unreachable_buf, "{s}", .{line}) catch ssh_unreachable_buf[0..];
        ssh_unreachable_len = text.len;
        return error.HostUnreachable;
    }

    fn lastLine(text: []const u8) []const u8 {
        const tail = tailLine(text);
        return if (tail.len > 0) tail else "no ssh output (host down, auth refused, or no sketerm-mux there)";
    }

    /// The last line of `text`, blank ones skipped; "" when it has none.
    fn tailLine(text: []const u8) []const u8 {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        const nl = std.mem.lastIndexOfScalar(u8, trimmed, '\n') orelse return trimmed;
        return std.mem.trim(u8, trimmed[nl + 1 ..], " \t\r");
    }

    /// One `\n`-terminated line, read a byte at a time so nothing past it
    /// (the mux stream) is consumed. error.EndOfStream / error.Timeout.
    fn readStatusLine(fd: c_int, buf: *[proxyroute.MAX_LINE]u8, deadline: i64) ![]const u8 {
        var len: usize = 0;
        while (true) {
            const remain = deadline - nowMs();
            if (remain <= 0) return error.Timeout;
            var pfd = c.struct_pollfd{ .fd = fd, .events = c.POLLIN, .revents = 0 };
            const pr = c.poll(&pfd, 1, @intCast(@min(remain, 250)));
            if (pr < 0) {
                if (std.posix.errno(pr) == .INTR) continue;
                return error.EndOfStream;
            }
            if (pr == 0) continue;
            var byte: [1]u8 = undefined;
            const n = c.read(fd, &byte, 1);
            if (n < 0 and std.posix.errno(n) == .INTR) continue;
            if (n < 0 and std.posix.errno(n) == .AGAIN) continue;
            if (n <= 0) return error.EndOfStream;
            if (byte[0] == '\n') return buf[0..len];
            if (len >= buf.len) return error.RouteProtocol;
            buf[len] = byte[0];
            len += 1;
        }
    }

    /// An unlinked, close-on-exec scratch file; -1 when none can be made.
    pub fn scratchFile() c_int {
        var tmpl: [4096:0]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&tmpl, "{s}/sketerm-route-XXXXXX", .{@import("../util/platform.zig").runtimeDir()}, 0) catch return -1;
        const fd = c.mkstemp(path.ptr);
        if (fd < 0) return -1;
        _ = c.unlink(path.ptr);
        _ = c.fcntl(fd, c.F_SETFD, c.FD_CLOEXEC);
        return fd;
    }

    /// The end of what the scratch file holds, once ssh stopped writing to it
    /// (bounded): a server's banner comes first, and can be long.
    fn scratchRead(fd: c_int, buf: []u8) []const u8 {
        if (fd < 0) return "";
        var last: i64 = -1;
        const until = nowMs() + 400;
        while (true) {
            var st: c.struct_stat = undefined;
            if (c.fstat(fd, &st) != 0) return "";
            const size: i64 = @intCast(st.st_size);
            if (size == last or nowMs() >= until) {
                const n = c.pread(fd, buf.ptr, buf.len, @max(0, size - @as(i64, @intCast(buf.len))));
                return if (n > 0) buf[0..@intCast(n)] else "";
            }
            last = size;
            _ = c.usleep(100_000);
        }
    }

    /// Switch the fd to non-blocking so NO call on this connection can
    /// park forever: sendFrame bounds a full-buffer write with a
    /// write_timeout_ms poll (its EAGAIN path), and reads must go
    /// through recvFrameFor/recvExpectFor/fillAvailable — plain
    /// recvFrame's blocking read() would misread EAGAIN as a hangup.
    pub fn setNonBlockingChecked(self: *Conn) !void {
        const fl = c.fcntl(self.fd, c.F_GETFL);
        if (fl < 0 or c.fcntl(self.fd, c.F_SETFL, fl | c.O_NONBLOCK) != 0)
            return error.NonBlockingFailed;
    }

    pub fn setNonBlocking(self: *Conn) void {
        self.setNonBlockingChecked() catch {};
    }

    /// Poll `fd` for readability, bounded by `timeout_ms`. A timeout or
    /// poll error becomes a retryable SshTransportFailed.
    fn waitReadable(fd: c_int, deadline: i64) !void {
        var pfd = [_]c.struct_pollfd{.{ .fd = fd, .events = c.POLLIN, .revents = 0 }};
        while (true) {
            const remain = deadline - nowMs();
            if (remain <= 0) return error.SshTransportFailed;
            const r = c.poll(&pfd, 1, @intCast(remain));
            if (r > 0) return;
            if (r < 0 and std.posix.errno(r) == .INTR) continue;
            return error.SshTransportFailed;
        }
    }

    /// Deliver one frame fully (bounded-blocking on backpressure) — the
    /// historical contract callers like Terminal.deinit's .kill rely on.
    /// When an upload backlog already sits in wbuf, the frame queues
    /// behind it and only the nonblocking flush runs; the upload pump
    /// (or a later flushQueuedFor) finishes the delivery.
    pub fn sendFrame(self: *Conn, ftype: wire.FrameType, payload: []const u8) !void {
        if (self.proto == 0 and ftype != .hello and ftype != .list and
            !(self.panel_rpc > 0 and (ftype == .attach or ftype == .detach or
                ftype == .panel_request or ftype == .panel_reply)))
            return error.NoSharedTerminalProfile;
        const had_backlog = self.wbuf.items.len > 0;
        try wire.appendFrame(&self.wbuf, self.allocator, ftype, payload);
        if (had_backlog) return self.flushQueued();
        return self.flushQueuedFor(self.write_timeout_ms);
    }

    /// Deliver one complete frame against an absolute monotonic deadline.
    pub fn sendFrameUntil(self: *Conn, ftype: wire.FrameType, payload: []const u8, deadline_ms: i64) !void {
        try self.queueFrameUntil(ftype, payload, deadline_ms);
    }

    /// Queue one complete frame and write only what the nonblocking fd
    /// accepts immediately. Partial writes remain resumable in `wbuf`.
    pub fn queueFrame(self: *Conn, ftype: wire.FrameType, payload: []const u8) !void {
        if (self.proto == 0 and ftype != .hello and ftype != .list and
            !(self.panel_rpc > 0 and (ftype == .attach or ftype == .detach or
                ftype == .panel_request or ftype == .panel_reply)))
            return error.NoSharedTerminalProfile;
        try wire.appendFrame(&self.wbuf, self.allocator, ftype, payload);
        try self.flushQueued();
    }

    pub fn flushQueued(self: *Conn) !void {
        var off: usize = 0;
        while (off < self.wbuf.items.len) {
            // MSG_NOSIGNAL: a dead peer must yield EPIPE, not a
            // process-killing SIGPIPE. macOS lacks the flag; callers
            // there rely on a SIGPIPE handler / GSocket's SO_NOSIGPIPE.
            const n = if (comptime @hasDecl(c, "MSG_NOSIGNAL"))
                c.send(self.fd, self.wbuf.items.ptr + off, self.wbuf.items.len - off, c.MSG_NOSIGNAL)
            else
                c.write(self.fd, self.wbuf.items.ptr + off, self.wbuf.items.len - off);
            if (n > 0) {
                off += @intCast(n);
                continue;
            }
            const e = std.posix.errno(n);
            if (e == .INTR) continue;
            if (e == .AGAIN) break;
            return error.WriteFailed;
        }
        wire.compactConsumed(&self.wbuf, off);
    }

    /// Drain queued frames, waiting (bounded) for the fd on backpressure.
    /// Teardown-critical frames (.kill/.detach) queued behind an upload
    /// backlog must reach the daemon before the fd closes.
    pub fn flushQueuedFor(self: *Conn, timeout_ms: c_int) !void {
        while (true) {
            try self.flushQueued();
            if (self.wbuf.items.len == 0) return;
            var pfd = [_]c.struct_pollfd{.{ .fd = self.fd, .events = c.POLLOUT, .revents = 0 }};
            const r = c.poll(&pfd, 1, timeout_ms);
            if (r > 0) continue;
            if (r < 0 and std.posix.errno(r) == .INTR) continue;
            return error.WriteFailed;
        }
    }

    /// Drain queued frames against one absolute deadline.
    fn flushQueuedUntil(self: *Conn, deadline_ms: i64) !void {
        while (true) {
            if (self.wbuf.items.len == 0) return;
            if (deadline_ms - nowMs() <= 0) return error.Timeout;
            try self.flushQueued();
            if (self.wbuf.items.len == 0) return;
            const remain = deadline_ms - nowMs();
            if (remain <= 0) return error.Timeout;
            var pfd = c.struct_pollfd{ .fd = self.fd, .events = c.POLLOUT, .revents = 0 };
            const r = c.poll(&pfd, 1, @intCast(@min(remain, 100)));
            if (r < 0 and std.posix.errno(r) == .INTR) continue;
            if (r < 0 or pfd.revents & (c.POLLERR | c.POLLHUP | c.POLLNVAL) != 0)
                return error.WriteFailed;
        }
    }

    pub fn sendJson(self: *Conn, ftype: wire.FrameType, value: anytype) !void {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        try std.json.Stringify.value(value, .{}, &aw.writer);
        try self.sendFrame(ftype, aw.written());
    }

    /// Serialize and deliver one JSON frame against an absolute deadline.
    pub fn sendJsonUntil(self: *Conn, ftype: wire.FrameType, value: anytype, deadline_ms: i64) !void {
        try self.queueJsonUntil(ftype, value, deadline_ms);
    }

    /// Send a name-only legacy kill or a negotiated lifetime-fenced kill.
    pub fn sendKill(self: *Conn, req: wire.KillReq) !void {
        if (req.origin_id.len > 0) {
            if (!wire.validSessionOriginId(req.origin_id)) return error.InvalidSessionOriginId;
            if (!self.caps.kill_origin_fence) return error.KillOriginFenceUnsupported;
        }
        try self.sendJson(.kill, req);
    }

    /// Nonblocking `sendKill` variant for GUI teardown paths.
    pub fn queueKill(self: *Conn, req: wire.KillReq) !void {
        if (req.origin_id.len > 0) {
            if (!wire.validSessionOriginId(req.origin_id)) return error.InvalidSessionOriginId;
            if (!self.caps.kill_origin_fence) return error.KillOriginFenceUnsupported;
        }
        try self.queueJson(.kill, req);
    }

    /// queueFrame's JSON twin: never waits on the fd. The caller owns
    /// flushing any wbuf remainder (a POLLOUT watch or pump loop).
    pub fn queueJson(self: *Conn, ftype: wire.FrameType, value: anytype) !void {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        try std.json.Stringify.value(value, .{}, &aw.writer);
        try self.queueFrame(ftype, aw.written());
    }

    fn queueFrameUntil(self: *Conn, ftype: wire.FrameType, payload: []const u8, deadline_ms: i64) !void {
        if (deadline_ms - nowMs() <= 0) return error.Timeout;
        if (self.proto == 0 and ftype != .hello and ftype != .list and
            !(self.panel_rpc > 0 and (ftype == .attach or ftype == .detach or
                ftype == .panel_request or ftype == .panel_reply)))
            return error.NoSharedTerminalProfile;
        try wire.appendFrame(&self.wbuf, self.allocator, ftype, payload);
        try self.flushQueuedUntil(deadline_ms);
    }

    fn queueJsonUntil(self: *Conn, ftype: wire.FrameType, value: anytype, deadline_ms: i64) !void {
        if (deadline_ms - nowMs() <= 0) return error.Timeout;
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        try std.json.Stringify.value(value, .{}, &aw.writer);
        try self.queueFrameUntil(ftype, aw.written(), deadline_ms);
    }

    /// Send an attach request with explicit additive capabilities.
    pub fn sendAttach(self: *Conn, name: []const u8, opts: AttachOptions) !void {
        if (opts.panel_rpc > self.panel_rpc) return error.PanelRpcUnsupported;
        if (opts.panel_only and opts.panel_rpc == 0) return error.PanelRpcUnsupported;
        const identity_first = self.caps.attach_identity and !opts.panel_only and
            opts.panel_rpc > 0 and std.mem.eql(u8, opts.kind, "gui");
        try self.sendJson(.attach, .{
            .name = name,
            .origin_id = opts.origin_id,
            .kind = opts.kind,
            .read_only = opts.read_only,
            .control = opts.control,
            .view_only = opts.view_only and self.caps.view_only,
            .panel_only = opts.panel_only,
            .panel_rpc = opts.panel_rpc,
            .identity_first = identity_first,
        });
        self.attach_identity_pending = identity_first;
    }

    /// Send one correlated panel request; JSON remains opaque to this layer.
    pub fn sendPanelRequest(self: *Conn, id: u64, json: []const u8) !void {
        try self.sendPanelEnvelope(.panel_request, id, json);
    }

    /// Send one panel request under the caller's existing absolute deadline.
    pub fn sendPanelRequestUntil(self: *Conn, id: u64, json: []const u8, deadline_ms: i64) !void {
        if (self.panel_rpc == 0) return error.PanelRpcUnsupported;
        if (self.wbuf.items.len != 0) return error.PanelSendPreDelivery;
        if (deadline_ms - nowMs() <= 0) return error.PanelSendPreDelivery;

        // Build the complete frame before touching the socket. Size and
        // allocation failures are therefore provably safe to report as
        // pre-delivery rather than being collapsed into a resend-unsafe write.
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.allocator);
        try wire.appendPanelEnvelope(&payload, self.allocator, id, json);
        var frame: std.ArrayList(u8) = .empty;
        defer frame.deinit(self.allocator);
        try wire.appendFrame(&frame, self.allocator, .panel_request, payload.items);

        var sent: usize = 0;
        while (sent < frame.items.len) {
            if (deadline_ms - nowMs() <= 0)
                return if (sent == 0) error.PanelSendPreDelivery else error.PanelSendUncertain;
            const n = if (comptime @hasDecl(c, "MSG_NOSIGNAL"))
                c.send(self.fd, frame.items.ptr + sent, frame.items.len - sent, c.MSG_NOSIGNAL)
            else
                c.write(self.fd, frame.items.ptr + sent, frame.items.len - sent);
            if (n > 0) {
                sent += @intCast(n);
                continue;
            }
            const e = std.posix.errno(n);
            if (e == .INTR) continue;
            if (e != .AGAIN)
                return if (sent == 0) error.PanelSendPreDelivery else error.PanelSendUncertain;
            const remain = deadline_ms - nowMs();
            if (remain <= 0)
                return if (sent == 0) error.PanelSendPreDelivery else error.PanelSendUncertain;
            var pfd = c.struct_pollfd{ .fd = self.fd, .events = c.POLLOUT, .revents = 0 };
            const polled = c.poll(&pfd, 1, @intCast(@min(remain, 100)));
            if (polled < 0 and std.posix.errno(polled) == .INTR) continue;
            if (polled < 0 or pfd.revents & (c.POLLERR | c.POLLHUP | c.POLLNVAL) != 0)
                return if (sent == 0) error.PanelSendPreDelivery else error.PanelSendUncertain;
        }
    }

    /// Send one correlated presenter reply; JSON remains opaque here too.
    pub fn sendPanelReply(self: *Conn, id: u64, json: []const u8) !void {
        try self.sendPanelEnvelope(.panel_reply, id, json);
    }

    /// Queue one correlated presenter reply without waiting for socket space.
    pub fn queuePanelReply(self: *Conn, id: u64, json: []const u8) !void {
        const frame_bytes = 5 +| wire.PANEL_ENVELOPE_HEADER +| json.len;
        if (self.wbuf.items.len +| frame_bytes > GUI_PANEL_REPLY_BACKLOG)
            return error.PanelReplyBackpressure;
        try self.queuePanelEnvelope(.panel_reply, id, json);
    }

    pub fn panelOrigin(self: *const Conn) []const u8 {
        return self.panel_origin_name[0..self.panel_origin_name_len];
    }

    pub fn panelOriginId(self: *const Conn) []const u8 {
        return if (self.panel_origin_id_valid) &self.panel_origin_id else "";
    }

    /// Return the exact canonical Unix listener path this local connection
    /// reached; custom local daemons must never be mistaken for the default.
    pub fn localDaemonOrigin(self: *const Conn, allocator: std.mem.Allocator) ![]u8 {
        if (self.transport != .local or self.fd < 0) return error.NotLocal;
        var addr = std.mem.zeroes(c.struct_sockaddr_un);
        var addr_len: c.socklen_t = @sizeOf(c.struct_sockaddr_un);
        if (c.getpeername(self.fd, @ptrCast(&addr), &addr_len) != 0) return error.PeerUnavailable;
        if (addr.sun_family != c.AF_UNIX) return error.NotLocal;
        const path = std.mem.sliceTo(addr.sun_path[0..], 0);
        if (path.len == 0 or path[0] != '/') return error.BadPath;
        return allocator.dupe(u8, path);
    }

    fn sendPanelEnvelope(self: *Conn, ftype: wire.FrameType, id: u64, json: []const u8) !void {
        if (self.panel_rpc == 0) return error.PanelRpcUnsupported;
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.allocator);
        try wire.appendPanelEnvelope(&payload, self.allocator, id, json);
        try self.sendFrame(ftype, payload.items);
    }

    fn queuePanelEnvelope(self: *Conn, ftype: wire.FrameType, id: u64, json: []const u8) !void {
        if (self.panel_rpc == 0) return error.PanelRpcUnsupported;
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.allocator);
        try wire.appendPanelEnvelope(&payload, self.allocator, id, json);
        try self.queueFrame(ftype, payload.items);
    }

    /// Spawn `argv` with both stdio ends on one socketpair fd,
    /// double-forked so init reaps it (no zombies, child outlives
    /// nothing it shouldn't). Returns a Conn over our end.
    ///
    /// CLOEXEC on the pair is load-bearing: without it every transport
    /// spawned LATER inherits the sockets of every earlier one, so the peer
    /// of an old connection cannot see EOF until the last of those children
    /// exits - a dead GUI's durable sessions then stay "attached" on the
    /// daemon, streaming into a socket nobody reads. `dup2` clears CLOEXEC
    /// on the copy it makes, so the exec'd child still gets stdin/stdout.
    /// `setsid` keeps a terminal signal aimed at the spawner's process group
    /// (a Ctrl+C or SIGHUP in the shell that launched the GUI) from taking
    /// every session transport down with it.
    fn spawnOverSocketpair(allocator: std.mem.Allocator, bin: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) !Conn {
        return spawnOverSocketpairErr(allocator, bin, argv, -1);
    }

    /// `spawnOverSocketpair` with the child's stderr on `err_fd` (-1 = inherited).
    fn spawnOverSocketpairErr(allocator: std.mem.Allocator, bin: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, err_fd: c_int) !Conn {
        var pair: [2]c_int = undefined;
        if (@import("../util/platform.zig").socketpairCloexec(&pair) != 0) return error.SocketFailed;
        errdefer {
            _ = c.close(pair[0]);
            _ = c.close(pair[1]);
        }
        const pid = c.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) {
            if (c.fork() == 0) {
                _ = c.setsid();
                _ = c.dup2(pair[1], 0);
                _ = c.dup2(pair[1], 1);
                if (err_fd >= 0) _ = c.dup2(err_fd, 2);
                _ = c.close(pair[0]);
                _ = c.close(pair[1]);
                _ = c.execvp(bin, @ptrCast(@constCast(argv)));
            }
            c._exit(0);
        }
        var st: c_int = 0;
        _ = c.waitpid(pid, &st, 0);
        _ = c.close(pair[1]);
        return .{ .allocator = allocator, .fd = pair[0] };
    }

    /// Blocking read of the next complete frame. The returned
    /// payload is heap-owned by `allocator`; caller frees.
    pub const OwnedFrame = struct {
        ftype: wire.FrameType,
        payload: []u8,

        pub fn deinit(self: OwnedFrame, allocator: std.mem.Allocator) void {
            allocator.free(self.payload);
        }
    };

    pub const GuiAttachResult = struct {
        snapshot: OwnedFrame,
        identity: AttachIdentity = .{},
    };

    /// Receive a GUI attach, requiring identity before the snapshot only when
    /// the negotiated daemon capability and sent attach request selected it.
    pub fn recvGuiAttach(self: *Conn) !GuiAttachResult {
        const identity_first = self.attach_identity_pending;
        self.attach_identity_pending = false;
        if (!identity_first) return .{ .snapshot = try self.recvExpect(&.{.snapshot}) };
        const meta = try self.recvExpect(&.{.session_meta});
        defer meta.deinit(self.allocator);
        const identity = try AttachIdentity.parse(self.allocator, meta.payload);
        return .{
            .snapshot = try self.recvExpect(&.{.snapshot}),
            .identity = identity,
        };
    }

    /// Deadline-aware identity-first GUI attach under one absolute timeout.
    pub fn recvGuiAttachFor(self: *Conn, timeout_ms: i64) !GuiAttachResult {
        const identity_first = self.attach_identity_pending;
        self.attach_identity_pending = false;
        const deadline = nowMs() + timeout_ms;
        if (!identity_first)
            return .{ .snapshot = try self.recvExpectFor(&.{.snapshot}, @max(deadline - nowMs(), 1)) };
        const meta = try self.recvExpectFor(&.{.session_meta}, @max(deadline - nowMs(), 1));
        defer meta.deinit(self.allocator);
        const identity = try AttachIdentity.parse(self.allocator, meta.payload);
        return .{
            .snapshot = try self.recvExpectFor(&.{.snapshot}, @max(deadline - nowMs(), 1)),
            .identity = identity,
        };
    }

    pub fn recvFrame(self: *Conn) !OwnedFrame {
        while (true) {
            if (try self.takeFrame()) |owned| return owned;
            var tmp: [16384]u8 = undefined;
            const n = c.read(self.fd, &tmp, tmp.len);
            if (n <= 0) return error.Disconnected;
            try self.rbuf.appendSlice(self.allocator, tmp[0..@intCast(n)]);
        }
    }

    /// `recvFrame` with a deadline: error.Timeout when no COMPLETE
    /// frame arrived within `timeout_ms` (partial bytes stay buffered
    /// — inspect `pendingPartial` for a useful diagnostic).
    pub fn recvFrameFor(self: *Conn, timeout_ms: i64) !OwnedFrame {
        const deadline = nowMs() + timeout_ms;
        while (true) {
            if (try self.takeFrame()) |owned| return owned;
            const remain = deadline - nowMs();
            if (remain <= 0) return error.Timeout;
            var pfd = c.struct_pollfd{ .fd = self.fd, .events = c.POLLIN, .revents = 0 };
            const pr = c.poll(&pfd, 1, @intCast(@min(remain, 100)));
            if (pr < 0 and std.posix.errno(pr) != .INTR) return error.Disconnected;
            if (pr <= 0) continue;
            var tmp: [16384]u8 = undefined;
            const n = c.read(self.fd, &tmp, tmp.len);
            if (n == 0) return error.Disconnected;
            if (n < 0) {
                const e = std.posix.errno(n);
                if (e == .AGAIN or e == .INTR) continue;
                return error.Disconnected;
            }
            try self.rbuf.appendSlice(self.allocator, tmp[0..@intCast(n)]);
        }
    }

    /// `recvFrame` with an INACTIVITY deadline: error.Timeout means no
    /// bytes arrived for `idle_ms` — a multi-MB frame crawling in over
    /// a slow link keeps the wait alive as long as it keeps moving.
    /// `cap_ms` hard-bounds the whole wait (no-hang invariant).
    pub fn recvFrameProgressive(self: *Conn, idle_ms: i64, cap_ms: i64) !OwnedFrame {
        var now = nowMs();
        const cap_deadline = now + cap_ms;
        var idle_deadline = now + idle_ms;
        while (true) {
            if (try self.takeFrame()) |owned| return owned;
            now = nowMs();
            const remain = @min(idle_deadline, cap_deadline) - now;
            if (remain <= 0) return error.Timeout;
            var pfd = c.struct_pollfd{ .fd = self.fd, .events = c.POLLIN, .revents = 0 };
            const pr = c.poll(&pfd, 1, @intCast(@min(remain, 100)));
            if (pr < 0 and std.posix.errno(pr) != .INTR) return error.Disconnected;
            if (pr <= 0) continue;
            var tmp: [16384]u8 = undefined;
            const n = c.read(self.fd, &tmp, tmp.len);
            if (n == 0) return error.Disconnected;
            if (n < 0) {
                const e = std.posix.errno(n);
                if (e == .AGAIN or e == .INTR) continue;
                return error.Disconnected;
            }
            try self.rbuf.appendSlice(self.allocator, tmp[0..@intCast(n)]);
            idle_deadline = nowMs() + idle_ms;
        }
    }

    /// Half-arrived frame in the receive buffer, if any — for
    /// timeout diagnostics ("2.1 MB of an 8.3 MB frame buffered").
    pub fn pendingPartial(self: *const Conn) ?struct { expected: usize, have: usize } {
        const p = wire.partialInfo(self.unread()) orelse return null;
        return .{ .expected = p.expected, .have = p.have };
    }

    /// Deadline-aware `recvExpect`; error.Timeout applies to the WHOLE
    /// wait, however many unrelated frames arrive meanwhile.
    /// Why session `name` (exactly lifetime `origin_id` when non-empty)
    /// ended, as the daemon remembers it; null from a daemon without the
    /// `tombstones` capability, which cannot say.
    pub fn tombstone(self: *Conn, allocator: std.mem.Allocator, name: []const u8, origin_id: []const u8, timeout_ms: i64) !?std.json.Parsed(tombstones.Reply) {
        if (!self.caps.tombstones) return null;
        self.tombstone_req +%= 1;
        const req = self.tombstone_req;
        try self.sendJson(.tombstone_get, tombstones.Query{ .req = req, .name = name, .origin_id = origin_id });
        const deadline = nowMs() + timeout_ms;
        while (true) {
            const f = try self.recvExpectFor(&.{.tombstone_reply}, @max(1, deadline - nowMs()));
            defer f.deinit(self.allocator);
            const parsed = try std.json.parseFromSlice(tombstones.Reply, allocator, f.payload, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
            if (parsed.value.req == req) return parsed;
            parsed.deinit();
        }
    }

    pub fn recvExpectFor(self: *Conn, want: []const wire.FrameType, timeout_ms: i64) !OwnedFrame {
        const deadline = nowMs() + timeout_ms;
        while (true) {
            const remain = deadline - nowMs();
            if (remain <= 0) return error.Timeout;
            const f = try self.recvFrameFor(remain);
            for (want) |w| {
                if (f.ftype == w) return f;
            }
            if (f.ftype == .err) {
                const msg = errFieldOf(f.payload);
                const n = @min(msg.len, self.last_err.len);
                @memcpy(self.last_err[0..n], msg[0..n]);
                self.last_err_len = n;
                f.deinit(self.allocator);
                return error.DaemonError;
            }
            f.deinit(self.allocator);
        }
    }

    /// Peel one complete frame out of the read buffer, or null when what is
    /// buffered so far is only PART of a frame. Never touches the fd, so it
    /// cannot block.
    pub fn takeFrame(self: *Conn) !?OwnedFrame {
        const peeled = (try wire.peelFrame(self.unread())) orelse return null;
        const owned = try self.allocator.dupe(u8, peeled.frame.payload);
        self.rhead += peeled.consumed;
        wire.dropTaken(&self.rbuf, self.allocator, &self.rhead);
        return .{ .ftype = peeled.frame.ftype, .payload = owned };
    }

    /// Received bytes not yet taken as frames.
    pub fn unread(self: *const Conn) []const u8 {
        return self.rbuf.items[self.rhead..];
    }

    /// Top the read buffer up with whatever bytes have already arrived, without
    /// blocking. Returns false only if the peer hung up.
    ///
    /// This exists because recvFrame's read() BLOCKS: a big frame (an 8 MB window
    /// buffer, say) arrives in many chunks, so "the fd is readable" does NOT mean a
    /// whole frame is there. A caller that only wants what is already queued must
    /// not be made to wait for a tail that may never come.
    pub fn fillAvailable(self: *Conn) bool {
        // Byte budget: a peer that streams faster than we consume
        // (video-playing app at full tilt) keeps the fd readable
        // FOREVER — without a cap this loop never returns and the
        // caller's own deadline (checked between calls) never fires.
        var budget: usize = 4 << 20;
        while (true) {
            var pfd = c.struct_pollfd{ .fd = self.fd, .events = c.POLLIN, .revents = 0 };
            const polled = c.poll(&pfd, 1, 0);
            if (polled < 0) {
                if (std.posix.errno(polled) == .INTR) continue;
                return false;
            }
            if (polled == 0) return true;
            if ((pfd.revents & (c.POLLIN | c.POLLHUP)) == 0) return true;
            var tmp: [16384]u8 = undefined;
            const n = c.read(self.fd, &tmp, tmp.len);
            if (n == 0) return false;
            if (n < 0) {
                const e = std.posix.errno(n);
                if (e == .INTR) continue;
                if (e == .AGAIN) return true;
                return false;
            }
            self.rbuf.appendSlice(self.allocator, tmp[0..@intCast(n)]) catch return false;
            if (@as(usize, @intCast(n)) < tmp.len) return true; // drained the socket
            if (budget <= @as(usize, @intCast(n))) return true; // cap hit; rest next pump
            budget -= @intCast(n);
        }
    }

    /// Whether the peer has said that the session ended (`.exit`, `.gone`)
    /// in a frame not yet taken. Reads what has arrived, never blocks.
    pub fn goodbyeArrived(self: *Conn) bool {
        _ = self.fillAvailable();
        var rest = self.unread();
        while (wire.peelFrame(rest) catch null) |peeled| {
            if (peeled.frame.ftype == .exit or peeled.frame.ftype == .gone) return true;
            rest = rest[peeled.consumed..];
        }
        return false;
    }

    /// Receive frames until one of `want` arrives; frames of other
    /// types are discarded (e.g. EVENTS noise while waiting for an
    /// OK). On an `err` frame (not in `want`) it stashes the daemon's
    /// message in `self.last_err` and returns `error.DaemonError` —
    /// read `lastErr()` to surface WHY instead of a bare error name.
    pub fn recvExpect(self: *Conn, want: []const wire.FrameType) !OwnedFrame {
        while (true) {
            const f = try self.recvFrame();
            for (want) |w| {
                if (f.ftype == w) return f;
            }
            if (f.ftype == .err) {
                const msg = errFieldOf(f.payload);
                const n = @min(msg.len, self.last_err.len);
                @memcpy(self.last_err[0..n], msg[0..n]);
                self.last_err_len = n;
                f.deinit(self.allocator);
                return error.DaemonError;
            }
            f.deinit(self.allocator);
        }
    }

    /// The message from the last `.err` frame `recvExpect` saw.
    pub fn lastErr(self: *const Conn) []const u8 {
        return self.last_err[0..self.last_err_len];
    }

    /// Why an attach handshake failed, in words a caller can print.
    ///
    /// The daemon's own `.err` text wins when it sent one; otherwise the
    /// transport error is named. Callers used to guess here, and every one
    /// of them guessed "no such session" — which is the single reason the
    /// daemon logs explicitly and so the one it CANNOT be, leaving an
    /// oversized snapshot (`error.TooLong`, refused at the frame header
    /// before a byte of payload is read) reported as a missing session.
    pub fn attachFailure(self: *const Conn, err: anyerror) []const u8 {
        const why = self.lastErr();
        if (why.len > 0) return why;
        return switch (err) {
            error.TooLong => "the daemon's screen snapshot for this session is bigger than one wire frame, so no client can decode it (the daemon needs a build that budgets the snapshot body)",
            error.Timeout => "the daemon accepted the attach but never sent a screen snapshot",
            error.Disconnected => "the daemon closed the connection during the attach handshake",
            error.Malformed => "the daemon sent a malformed frame during the attach handshake",
            else => @errorName(err),
        };
    }
};

/// Connect to one exact daemon and complete the panel-only handshake against
/// one absolute deadline; this path never autostarts or replaces a daemon.
fn connectPanelRequesterUntil(
    allocator: std.mem.Allocator,
    sock_path: []const u8,
    session: []const u8,
    deadline_ms: i64,
    active_fd: ?*FdCancel,
) !Conn {
    return connectPanelRequesterUntilExpected(allocator, sock_path, session, "", deadline_ms, active_fd);
}

/// Publish this connection attempt's fd on the caller's cancellation slot.
///
/// @return error.Canceled when the slot was already stopped, so an
/// operation cancelled between allocating the socket and publishing it
/// gives up here instead of blocking on a descriptor nobody can reach.
fn clearPanelRequesterFd(slot: ?*FdCancel) void {
    const active = slot orelse return;
    active.release();
}

fn publishPanelRequesterFd(slot: ?*FdCancel, source_fd: c_int) !void {
    const active = slot orelse return;
    if (!try active.publish(source_fd)) return error.Canceled;
}

fn classifyPanelRequesterAttachError(conn: *const Conn, err: anyerror) anyerror {
    if (err != error.DaemonError) return err;
    if (std.mem.eql(u8, conn.lastErr(), "no such session")) return error.PanelSessionNotFound;
    if (std.mem.eql(u8, conn.lastErr(), "session origin identity changed"))
        return error.SessionOriginMismatch;
    return err;
}

/// Errors that prove the requested session lifetime is absent at this daemon.
pub fn panelRequesterKnownAbsent(err: anyerror) bool {
    return err == error.PanelSessionNotFound or err == error.SessionOriginMismatch;
}

/// Panel-only attach with an optional immutable lifetime fence.
pub fn connectPanelRequesterUntilExpected(
    allocator: std.mem.Allocator,
    sock_path: []const u8,
    session: []const u8,
    expected_origin_id: []const u8,
    deadline_ms: i64,
    active_fd: ?*FdCancel,
) !Conn {
    if (deadline_ms - nowMs() <= 0) return error.Timeout;
    const fd = @import("../util/platform.zig").socketCloexec(c.AF_UNIX, c.SOCK_STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    var fd_owned = true;
    errdefer {
        if (fd_owned) _ = c.close(fd);
    }
    try publishPanelRequesterFd(active_fd, fd);
    defer clearPanelRequesterFd(active_fd);

    const flags = c.fcntl(fd, c.F_GETFL);
    if (flags < 0 or c.fcntl(fd, c.F_SETFL, flags | c.O_NONBLOCK) != 0)
        return error.NonBlockingFailed;
    var addr: c.struct_sockaddr_un = undefined;
    try sockpath.fillSockaddrUn(&addr, sock_path);
    if (deadline_ms - nowMs() <= 0) return error.Timeout;
    const rc = c.connect(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un));
    if (rc != 0) {
        const connect_errno = std.posix.errno(rc);
        if (connect_errno != .INPROGRESS and connect_errno != .AGAIN and connect_errno != .ALREADY)
            return error.ConnectFailed;
        while (true) {
            const remain = deadline_ms - nowMs();
            if (remain <= 0) return error.Timeout;
            var pfd = c.struct_pollfd{ .fd = fd, .events = c.POLLOUT, .revents = 0 };
            const polled = c.poll(&pfd, 1, @intCast(@min(remain, 100)));
            if (polled < 0 and std.posix.errno(polled) == .INTR) continue;
            if (polled < 0) return error.ConnectFailed;
            if (polled == 0) continue;
            break;
        }
    }
    // POLLOUT only means connect completed, not that it succeeded.
    var socket_error: c_int = 0;
    var socket_error_len: c.socklen_t = @sizeOf(c_int);
    if (c.getsockopt(fd, c.SOL_SOCKET, c.SO_ERROR, &socket_error, &socket_error_len) != 0 or socket_error != 0)
        return error.ConnectFailed;

    var conn = Conn{ .allocator = allocator, .fd = fd };
    fd_owned = false;
    errdefer conn.deinit();
    try conn.queueHelloUntil(deadline_ms);
    var remain = deadline_ms - nowMs();
    if (remain <= 0) return error.Timeout;
    const welcome = try conn.recvExpectFor(&.{.welcome}, remain);
    defer welcome.deinit(allocator);
    conn.applyWelcome(allocator, welcome.payload);
    const identity_support = panelIdentitySupport(allocator, welcome.payload) catch
        return error.MalformedPanelWelcome;
    if (identity_support == .legacy) return error.LegacyPanelIdentityUnsupported;
    if (identity_support == .unsupported) return error.PanelRpcUnsupported;
    try conn.queueJsonUntil(.attach, .{
        .name = session,
        .origin_id = expected_origin_id,
        .kind = "mcp",
        .read_only = true,
        .control = false,
        .panel_only = true,
        .panel_rpc = wire.PANEL_RPC_VERSION,
    }, deadline_ms);
    remain = deadline_ms - nowMs();
    if (remain <= 0) return error.Timeout;
    const ok = conn.recvExpectFor(&.{.ok}, remain) catch |err|
        return classifyPanelRequesterAttachError(&conn, err);
    defer ok.deinit(allocator);
    const Attached = struct {
        ok: bool = false,
        panel_only: bool = false,
        origin_name: ?[]const u8 = null,
        origin_id: ?[]const u8 = null,
    };
    var parsed = std.json.parseFromSlice(Attached, allocator, ok.payload, .{
        .ignore_unknown_fields = true,
    }) catch return error.MalformedPanelAttachMetadata;
    defer parsed.deinit();
    const origin_name = parsed.value.origin_name orelse return error.MalformedPanelAttachMetadata;
    const origin_id = parsed.value.origin_id orelse return error.MalformedPanelAttachMetadata;
    if (!parsed.value.ok or !parsed.value.panel_only or origin_name.len == 0 or
        origin_name.len > conn.panel_origin_name.len or !wire.validSessionOriginId(origin_id))
        return error.MalformedPanelAttachMetadata;
    if (expected_origin_id.len > 0 and !std.mem.eql(u8, expected_origin_id, origin_id))
        return error.SessionOriginMismatch;
    conn.panel_origin_name_len = origin_name.len;
    @memcpy(conn.panel_origin_name[0..conn.panel_origin_name_len], origin_name);
    @memcpy(&conn.panel_origin_id, origin_id);
    conn.panel_origin_id_valid = true;
    return conn;
}

const PanelIdentitySupport = enum { current, legacy, unsupported };

/// Classify a valid daemon welcome without treating malformed capability data as legacy.
fn panelIdentitySupport(allocator: std.mem.Allocator, payload: []const u8) !PanelIdentitySupport {
    const Welcome = struct {
        proto: ?u32 = null,
        panel_rpc: ?u8 = null,
        attach_identity: ?bool = null,
    };
    var parsed = try std.json.parseFromSlice(Welcome, allocator, payload, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    if (parsed.value.proto == null) return error.MalformedPanelWelcome;
    const panel_rpc = parsed.value.panel_rpc orelse 0;
    if (panel_rpc >= wire.PANEL_RPC_VERSION) return .current;
    if (!(parsed.value.attach_identity orelse false)) return .legacy;
    return .unsupported;
}

test "taking buffered frames compacts lazily and never loses or reorders bytes" {
    const t = std.testing;
    var conn = Conn{ .allocator = t.allocator, .fd = -1 };
    defer conn.rbuf.deinit(t.allocator);
    var payload: [300]u8 = undefined;
    // Enough frames that the taken prefix crosses COMPACT_MIN several times.
    const n_frames = 2000;
    var appended: usize = 0;
    var taken: usize = 0;
    var max_moved_prefix: usize = 0;
    while (taken < n_frames) {
        // Keep feeding while taking, the way a drain interleaves reads.
        var k: usize = 0;
        while (k < 7 and appended < n_frames) : (k += 1) {
            @memset(&payload, @truncate(appended));
            try wire.appendFrame(&conn.rbuf, t.allocator, .fs_job, payload[0 .. 1 + appended % payload.len]);
            appended += 1;
        }
        var j: usize = 0;
        while (j < 5) : (j += 1) {
            const f = (try conn.takeFrame()) orelse break;
            defer f.deinit(t.allocator);
            try t.expectEqual(wire.FrameType.fs_job, f.ftype);
            try t.expectEqual(1 + taken % payload.len, f.payload.len);
            for (f.payload) |b| try t.expectEqual(@as(u8, @truncate(taken)), b);
            taken += 1;
            max_moved_prefix = @max(max_moved_prefix, conn.rhead);
            // The taken prefix is dropped once it dominates the buffer.
            try t.expect(conn.rhead < wire.COMPACT_MIN or conn.rhead < conn.rbuf.items.len - conn.rhead);
        }
    }
    try t.expect(max_moved_prefix > 0);
    try t.expectEqual(@as(usize, 0), conn.unread().len);
    try t.expectEqual(@as(usize, 0), conn.rhead);
    // A partial frame stays unread and is completed by later bytes.
    try wire.appendFrame(&conn.rbuf, t.allocator, .fs_job, "abc");
    const whole = conn.rbuf.items.len;
    conn.rbuf.shrinkRetainingCapacity(whole - 2);
    try t.expect((try conn.takeFrame()) == null);
    try t.expectEqual(whole - 2, conn.unread().len);
    try conn.rbuf.appendSlice(t.allocator, "bc");
    const f = (try conn.takeFrame()).?;
    defer f.deinit(t.allocator);
    try t.expectEqualStrings("abc", f.payload);
}

test "panel identity support requires a valid positive capability classification" {
    const t = std.testing;
    try t.expectEqual(
        PanelIdentitySupport.legacy,
        try panelIdentitySupport(t.allocator, "{\"proto\":6,\"server_proto\":6,\"negotiation\":1}"),
    );
    try t.expectEqual(
        PanelIdentitySupport.unsupported,
        try panelIdentitySupport(t.allocator, "{\"proto\":6,\"panel_rpc\":0,\"attach_identity\":true}"),
    );
    try t.expectEqual(
        PanelIdentitySupport.unsupported,
        try panelIdentitySupport(t.allocator, "{\"proto\":6,\"panel_rpc\":1,\"attach_identity\":true}"),
    );
    try t.expectEqual(
        PanelIdentitySupport.current,
        try panelIdentitySupport(t.allocator, "{\"proto\":6,\"panel_rpc\":2,\"attach_identity\":true}"),
    );
    try t.expectError(error.MalformedPanelWelcome, panelIdentitySupport(t.allocator, "{}"));
    try t.expectError(error.SyntaxError, panelIdentitySupport(t.allocator, "not-json"));
}

/// Relative-time convenience wrapper for non-MCP callers.
pub fn connectPanelRequester(allocator: std.mem.Allocator, sock_path: []const u8, session: []const u8, timeout_ms: i64) !Conn {
    var active: FdCancel = .{};
    // The connect helper releases the slot itself; this local exists
    // only because these callers have no watchdog to hand it.
    return connectPanelRequesterUntil(allocator, sock_path, session, nowMs() + @max(timeout_ms, 0), &active);
}

/// Lets a peer that stalls on purpose go on once the test has what it waited for.
const TestOver = struct {
    done: std.atomic.Value(bool) = .init(false),

    fn set(self: *TestOver) void {
        self.done.store(true, .release);
    }

    fn wait(self: *TestOver, max_ms: i64) void {
        const until = nowMs() + max_ms;
        while (!self.done.load(.acquire) and nowMs() < until) _ = c.usleep(2_000);
    }
};

test "panel requester connect, hello, and attach share one absolute deadline" {
    const t = std.testing;
    var path_buf: [256:0]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/sketerm-panel-connect-deadline-{d}.sock", .{c.getpid()}, 0);
    _ = c.unlink(path.ptr);
    defer _ = c.unlink(path.ptr);
    const listener = try panelAttachListener(path);
    defer _ = c.close(listener);

    const Stall = struct {
        fn run(fd: c_int, over: *TestOver) void {
            const accepted = c.accept(fd, null, null);
            if (accepted < 0) return;
            defer _ = c.close(accepted);
            var buf: [256]u8 = undefined;
            _ = c.read(accepted, &buf, buf.len);
            over.wait(1_500);
        }
    };
    var over: TestOver = .{};
    const thread = try std.Thread.spawn(.{}, Stall.run, .{ listener, &over });
    defer thread.join();
    defer over.set();
    var active: FdCancel = .{};
    const start = nowMs();
    try t.expectError(
        error.Timeout,
        connectPanelRequesterUntil(t.allocator, path, "session", start + 75, &active),
    );
    try t.expect(nowMs() - start < 500);
    try t.expectEqual(@as(c_int, -1), active.fd.load(.acquire));
}

test "a bounded connect gives up on a daemon that stopped accepting" {
    const t = std.testing;
    var path_buf: [256:0]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/sketerm-full-backlog-{d}.sock", .{c.getpid()}, 0);
    _ = c.unlink(path.ptr);
    defer _ = c.unlink(path.ptr);
    const listener = try panelAttachListener(path);
    defer _ = c.close(listener);
    var addr: c.struct_sockaddr_un = undefined;
    try sockpath.fillSockaddrUn(&addr, path);
    var waiting: [64]c_int = undefined;
    var n: usize = 0;
    defer for (waiting[0..n]) |fd| {
        _ = c.close(fd);
    };
    while (n < waiting.len) {
        waiting[n] = @import("../util/platform.zig").socketCloexec(c.AF_UNIX, c.SOCK_STREAM, 0);
        n += 1;
        _ = c.fcntl(waiting[n - 1], c.F_SETFL, c.O_NONBLOCK);
        if (c.connect(waiting[n - 1], @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) != 0) break;
    } else return error.SkipZigTest; // no full backlog to wait on here

    // Makes room late, so an unbounded connect fails here instead of hanging.
    const Relief = struct {
        fn run(fd: c_int, over: *TestOver) void {
            over.wait(1_500);
            const accepted = c.accept(fd, null, null);
            if (accepted >= 0) _ = c.close(accepted);
        }
    };
    var over: TestOver = .{};
    const thread = try std.Thread.spawn(.{}, Relief.run, .{ listener, &over });
    defer thread.join();
    defer over.set();
    const start = nowMs();
    try t.expectError(error.DaemonBusy, Conn.connectProbedWithin(t.allocator, path, 100));
    try t.expect(nowMs() - start < 1_000);
}

test "a panel connect that lost the stop race is cancelled before it dials" {
    const t = std.testing;
    // The watchdog fired between allocating this call's socket and
    // publishing it. Without the stop latch the duplicate is published
    // into a slot nobody will ever claim again and the connect runs on
    // to its full deadline unreachable by any cancel.
    var active: FdCancel = .{};
    active.stop();
    var path_buf: [256:0]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/sketerm-panel-stopped-{d}.sock", .{c.getpid()}, 0);
    _ = c.unlink(path.ptr);
    defer _ = c.unlink(path.ptr);
    const listener = try panelAttachListener(path);
    defer _ = c.close(listener);
    try t.expectError(
        error.Canceled,
        connectPanelRequesterUntil(t.allocator, path, "session", nowMs() + 5_000, &active),
    );
    try t.expectEqual(@as(c_int, -1), active.fd.load(.acquire));
}

test "expired panel deadlines cannot connect flush or send initial bytes" {
    const t = std.testing;
    var active: FdCancel = .{};
    try t.expectError(
        error.Timeout,
        connectPanelRequesterUntil(t.allocator, "/tmp/expired-panel.sock", "session", nowMs() - 1, &active),
    );
    try t.expectEqual(@as(c_int, -1), active.fd.load(.acquire));

    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer _ = c.close(pair[1]);
    var conn = Conn{
        .allocator = t.allocator,
        .fd = pair[0],
        .panel_rpc = wire.PANEL_RPC_VERSION,
    };
    defer conn.deinit();
    conn.setNonBlocking();

    try wire.appendFrame(&conn.wbuf, t.allocator, .hello, "queued-before-expiry");
    try t.expectError(error.Timeout, conn.flushQueuedUntil(nowMs() - 1));
    var pfd = c.struct_pollfd{ .fd = pair[1], .events = c.POLLIN, .revents = 0 };
    try t.expectEqual(@as(c_int, 0), c.poll(&pfd, 1, 0));
    conn.wbuf.clearRetainingCapacity();

    try t.expectError(
        error.PanelSendPreDelivery,
        conn.sendPanelRequestUntil(7, "{\"cmd\":\"panel-events\"}", nowMs() - 1),
    );
    pfd.revents = 0;
    try t.expectEqual(@as(c_int, 0), c.poll(&pfd, 1, 0));
}

const PanelAttachReplyScript = struct {
    listener: c_int,
    reply: []const u8,
    ftype: wire.FrameType = .ok,

    fn run(self: PanelAttachReplyScript) void {
        const accepted = c.accept(self.listener, null, null);
        if (accepted < 0) return;
        var peer = Conn{ .allocator = std.heap.c_allocator, .fd = accepted };
        defer peer.deinit();
        const hello = peer.recvExpect(&.{.hello}) catch return;
        hello.deinit(peer.allocator);
        peer.sendFrame(.welcome, "{\"proto\":0,\"server_proto\":6,\"negotiation\":1,\"panel_rpc\":2}") catch return;
        const attach = peer.recvExpect(&.{.attach}) catch return;
        attach.deinit(peer.allocator);
        peer.sendFrame(self.ftype, self.reply) catch return;
    }
};

fn panelAttachListener(path: [:0]const u8) !c_int {
    const listener = @import("../util/platform.zig").socketCloexec(c.AF_UNIX, c.SOCK_STREAM, 0);
    if (listener < 0) return error.SocketFailed;
    errdefer _ = c.close(listener);
    var addr: c.struct_sockaddr_un = undefined;
    try sockpath.fillSockaddrUn(&addr, path);
    if (c.bind(listener, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) != 0)
        return error.BindFailed;
    if (c.listen(listener, 1) != 0) return error.ListenFailed;
    return listener;
}

test "panel-only attach takes only a complete identity, and only the expected one" {
    const t = std.testing;
    const origin = "10000000000000000000000000000001";
    for ([_]struct { anyerror, wire.FrameType, []const u8 }{
        .{ error.MalformedPanelAttachMetadata, .ok, "{\"ok\":true,\"panel_only\":true}" },
        .{ error.MalformedPanelAttachMetadata, .ok, "{\"ok\":true,\"panel_only\":true,\"origin_name\":\"valid\"}" },
        .{ error.MalformedPanelAttachMetadata, .ok, "{\"ok\":true,\"panel_only\":true,\"origin_name\":\"\",\"origin_id\":\"" ++ origin ++ "\"}" },
        // A name of 65 bytes was cut somewhere.
        .{ error.MalformedPanelAttachMetadata, .ok, "{\"ok\":true,\"panel_only\":true,\"origin_name\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"origin_id\":\"" ++ origin ++ "\"}" },
        .{ error.MalformedPanelAttachMetadata, .ok, "{\"ok\":true,\"panel_only\":false,\"origin_name\":\"valid\",\"origin_id\":\"" ++ origin ++ "\"}" },
        .{ error.SessionOriginMismatch, .ok, "{\"ok\":true,\"panel_only\":true,\"origin_name\":\"replacement\",\"origin_id\":\"20000000000000000000000000000002\"}" },
        .{ error.PanelSessionNotFound, .err, "{\"error\":\"no such session\"}" },
    }, 0..) |case, i| {
        errdefer std.debug.print("reply: {s}\n", .{case[2]});
        var path_buf: [256:0]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/sketerm-panel-attach-{d}-{d}.sock", .{ c.getpid(), i }, 0);
        _ = c.unlink(path.ptr);
        defer _ = c.unlink(path.ptr);
        const listener = try panelAttachListener(path);
        defer _ = c.close(listener);
        const thread = try std.Thread.spawn(.{}, PanelAttachReplyScript.run, .{PanelAttachReplyScript{
            .listener = listener,
            .reply = case[2],
            .ftype = case[1],
        }});
        defer thread.join();
        var active: FdCancel = .{};
        try t.expectError(case[0], connectPanelRequesterUntilExpected(t.allocator, path, "reused", origin, nowMs() + 2_000, &active));
        try t.expectEqual(@as(c_int, -1), active.fd.load(.acquire));
    }
}

test "panel requester attach errors preserve daemon diagnostics and classify known absence" {
    const t = std.testing;
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    var conn = Conn{ .allocator = t.allocator, .fd = pair[0] };
    defer conn.deinit();
    var peer = Conn{ .allocator = t.allocator, .fd = pair[1] };
    defer peer.deinit();
    try peer.sendFrame(.err, "{\"error\":\"no such session\"}");
    var recv_err: ?anyerror = null;
    if (conn.recvExpectFor(&.{.ok}, 1_000)) |frame| {
        frame.deinit(t.allocator);
        return error.TestUnexpectedResult;
    } else |err| recv_err = err;
    try t.expectEqual(error.DaemonError, recv_err.?);
    try t.expectEqualStrings("no such session", conn.lastErr());
    const classified = classifyPanelRequesterAttachError(&conn, recv_err.?);
    try t.expectEqual(error.PanelSessionNotFound, classified);
    try t.expect(panelRequesterKnownAbsent(classified));
    try t.expectEqualStrings("no such session", conn.lastErr());

    conn.last_err_len = "session origin identity changed".len;
    @memcpy(conn.last_err[0..conn.last_err_len], "session origin identity changed");
    const mismatch = classifyPanelRequesterAttachError(&conn, error.DaemonError);
    try t.expectEqual(error.SessionOriginMismatch, mismatch);
    try t.expect(panelRequesterKnownAbsent(mismatch));
    try t.expectEqualStrings("session origin identity changed", conn.lastErr());
    try t.expect(!panelRequesterKnownAbsent(error.DaemonError));
}

test "panel-only attach preserves an exact maximum-length immutable origin" {
    const t = std.testing;
    const reply = "{\"ok\":true,\"panel_only\":true,\"origin_name\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"origin_id\":\"00000000000000000000000000000001\"}";
    var path_buf: [256:0]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/sketerm-panel-metadata-max-{d}.sock", .{c.getpid()}, 0);
    _ = c.unlink(path.ptr);
    defer _ = c.unlink(path.ptr);
    const listener = try panelAttachListener(path);
    defer _ = c.close(listener);
    const thread = try std.Thread.spawn(.{}, PanelAttachReplyScript.run, .{PanelAttachReplyScript{
        .listener = listener,
        .reply = reply,
    }});
    var conn = try connectPanelRequester(t.allocator, path, "requested-alias", 2_000);
    defer conn.deinit();
    thread.join();
    try t.expectEqual(@as(usize, 64), conn.panelOrigin().len);
    try t.expectEqualStrings("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", conn.panelOrigin());
    try t.expectEqualStrings("00000000000000000000000000000001", conn.panelOriginId());
}

test "local daemon origin is the exact connected listener, never a default guess" {
    const t = std.testing;
    var path_buf: [256:0]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/sketerm-panel-peer-{d}.sock", .{c.getpid()}, 0);
    _ = c.unlink(path.ptr);
    defer _ = c.unlink(path.ptr);
    const listener = @import("../util/platform.zig").socketCloexec(c.AF_UNIX, c.SOCK_STREAM, 0);
    try t.expect(listener >= 0);
    defer _ = c.close(listener);
    var addr: c.struct_sockaddr_un = undefined;
    try sockpath.fillSockaddrUn(&addr, path);
    try t.expectEqual(@as(c_int, 0), c.bind(listener, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)));
    try t.expectEqual(@as(c_int, 0), c.listen(listener, 1));

    var conn = try Conn.connect(t.allocator, path);
    defer conn.deinit();
    const accepted = c.accept(listener, null, null);
    try t.expect(accepted >= 0);
    defer _ = c.close(accepted);
    const origin = try conn.localDaemonOrigin(t.allocator);
    defer t.allocator.free(origin);
    try t.expectEqualStrings(path, origin);

    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    var unnamed = Conn{ .allocator = t.allocator, .fd = pair[0] };
    defer unnamed.deinit();
    defer _ = c.close(pair[1]);
    try t.expectError(error.BadPath, unnamed.localDaemonOrigin(t.allocator));
}

/// True when `fd` appears in a child's `ls /dev/fd` listing, i.e. the
/// child inherited it across exec.
fn listingHasFd(listing: []const u8, fd: c_int) bool {
    var it = std.mem.tokenizeAny(u8, listing, " \t\r\n");
    while (it.next()) |tok| {
        const n = std.fmt.parseInt(c_int, tok, 10) catch continue;
        if (n == fd) return true;
    }
    return false;
}

test "transport fd is close-on-exec so it cannot leak into a later child" {
    // Regression: socketpair() without SOCK_CLOEXEC handed every transport
    // socket to every child spawned afterwards (proxy N held N-1 foreign
    // sockets, confirmed via /proc/<pid>/fd). The peer of an old connection
    // then cannot see EOF until the last of those children exits, so a dead
    // GUI's durable sessions stay attached on the daemon.
    //
    // The stand-in is RESOLVED, not hardcoded: macOS ships `true` at
    // /usr/bin only. With /bin/true the execvp simply failed here, the
    // parent still got its socketpair back, and the FD_CLOEXEC assertion
    // passed with NO CHILD EVER RUNNING -- green for the wrong reason.
    // So the test now also spawns a real child and reads what it
    // inherited: the flag bit is the mechanism, the listing is the
    // consequence, and only the second one is what the regression broke.
    const t = std.testing;
    const a = t.allocator;
    const stand_in = blk: {
        for ([_][*:0]const u8{ "/bin/true", "/usr/bin/true" }) |cand| {
            if (c.access(cand, c.X_OK) == 0) break :blk cand;
        }
        return error.NoTrueBinary;
    };
    var conn = try Conn.spawnOverSocketpair(a, stand_in, &[_:null]?[*:0]const u8{ stand_in, null });
    defer conn.deinit();
    const flags = c.fcntl(conn.fd, c.F_GETFD);
    try t.expect(flags >= 0);
    try t.expect(flags & c.FD_CLOEXEC != 0);

    // Two dups of that same socket, parked at fd numbers no shell will
    // reuse: one left inheritable, one marked cloexec. A later child must
    // see the first and not the second. The inheritable one is the
    // POSITIVE CONTROL -- without it, "absent from the listing" could just
    // mean the listing never worked. Low fd numbers cannot be used for
    // this: the child's own `ls` opens a directory fd and would land on
    // whatever number the cloexec'd socket vacated.
    const leaked = c.fcntl(conn.fd, c.F_DUPFD, @as(c_int, 60));
    try t.expect(leaked >= 60);
    defer _ = c.close(leaked);
    const guarded = c.fcntl(conn.fd, c.F_DUPFD, @as(c_int, 70));
    try t.expect(guarded >= 70);
    defer _ = c.close(guarded);
    try t.expectEqual(@as(c_int, 0), c.fcntl(guarded, c.F_SETFD, c.FD_CLOEXEC));

    const sh: [*:0]const u8 = "/bin/sh";
    var probe = try Conn.spawnOverSocketpair(a, sh, &[_:null]?[*:0]const u8{ sh, "-c", "ls /dev/fd", null });
    defer probe.deinit();
    var buf: [8192]u8 = undefined;
    var used: usize = 0;
    while (used < buf.len) {
        const n = c.read(probe.fd, buf[used..].ptr, buf.len - used);
        if (n <= 0) break;
        used += @intCast(n);
    }
    const listing = buf[0..used];
    try t.expect(listingHasFd(listing, leaked));
    try t.expect(!listingHasFd(listing, guarded));
}

test "remote transport specs default to auto and preserve forced modes" {
    const t = std.testing;
    const automatic = RemoteSpec.parse("user@box");
    try t.expectEqual(RemoteMode.auto, automatic.mode);
    try t.expectEqualStrings("user@box", automatic.host);
    const udp = RemoteSpec.parse("udp:user@box");
    try t.expectEqual(RemoteMode.udp, udp.mode);
    try t.expectEqualStrings("user@box", udp.host);
    const ssh = RemoteSpec.parse("ssh:user@box");
    try t.expectEqual(RemoteMode.ssh, ssh.mode);
    try t.expectEqualStrings("user@box", ssh.host);
    const tor = RemoteSpec.parse("tor:work-alias");
    try t.expectEqual(RemoteMode.tor, tor.mode);
    try t.expectEqualStrings("work-alias", tor.host);
}

fn fakeUdpSuccess(allocator: std.mem.Allocator, host: []const u8, _: ConnectOptions) !Conn {
    if (!std.mem.eql(u8, host, "box")) return error.BadPath;
    return .{ .allocator = allocator, .fd = -1, .transport = .udp };
}

fn fakeUdpFailure(_: std.mem.Allocator, _: []const u8, _: ConnectOptions) !Conn {
    return error.SshTransportFailed;
}

fn fakeSshSuccess(allocator: std.mem.Allocator, host: []const u8, _: ConnectOptions) !Conn {
    if (!std.mem.eql(u8, host, "box")) return error.BadPath;
    return .{ .allocator = allocator, .fd = -1, .transport = .ssh };
}

test "automatic remote transport prefers UDP and falls back to SSH" {
    const t = std.testing;
    const udp = try Conn.connectRemoteUsing(t.allocator, "box", .{}, fakeUdpSuccess, fakeUdpSuccess, fakeSshSuccess, fakeSshSuccess);
    try t.expectEqual(Transport.udp, udp.transport);
    const ssh = try Conn.connectRemoteUsing(t.allocator, "box", .{}, fakeUdpFailure, fakeUdpFailure, fakeSshSuccess, fakeSshSuccess);
    try t.expectEqual(Transport.ssh, ssh.transport);
}

test "explicit remote transport never falls back" {
    const t = std.testing;
    try t.expectError(
        error.SshTransportFailed,
        Conn.connectRemoteUsing(t.allocator, "udp:box", .{}, fakeUdpFailure, fakeUdpFailure, fakeSshSuccess, fakeSshSuccess),
    );
    const ssh = try Conn.connectRemoteUsing(t.allocator, "ssh:box", .{}, fakeUdpSuccess, fakeUdpSuccess, fakeSshSuccess, fakeSshSuccess);
    try t.expectEqual(Transport.ssh, ssh.transport);
}

test "forced Tor transport never probes UDP or falls back to direct SSH" {
    const t = std.testing;
    const Counters = struct {
        var udp: usize = 0;
        var ssh: usize = 0;
        var tor: usize = 0;

        fn udpFn(_: std.mem.Allocator, _: []const u8, _: ConnectOptions) !Conn {
            udp += 1;
            return error.TestUnexpectedResult;
        }

        fn sshFn(_: std.mem.Allocator, _: []const u8, _: ConnectOptions) !Conn {
            ssh += 1;
            return error.TestUnexpectedResult;
        }

        fn torFn(allocator: std.mem.Allocator, host: []const u8, options: ConnectOptions) !Conn {
            tor += 1;
            try t.expectEqualStrings("work-alias", host);
            try t.expectEqualStrings("127.0.0.1:9150", options.tor_socks_endpoint);
            return .{ .allocator = allocator, .fd = -1, .transport = .tor };
        }
    };
    Counters.udp = 0;
    Counters.ssh = 0;
    Counters.tor = 0;
    const conn = try Conn.connectRemoteUsing(
        t.allocator,
        "tor:work-alias",
        .{ .tor_socks_endpoint = "127.0.0.1:9150" },
        Counters.udpFn,
        Counters.udpFn,
        Counters.sshFn,
        Counters.torFn,
    );
    try t.expectEqual(Transport.tor, conn.transport);
    try t.expectEqual(@as(usize, 0), Counters.udp);
    try t.expectEqual(@as(usize, 0), Counters.ssh);
    try t.expectEqual(@as(usize, 1), Counters.tor);
}

test "auto fallback records why UDP was not used" {
    const t = std.testing;
    const ssh = try Conn.connectRemoteUsing(t.allocator, "box", .{}, fakeUdpFailure, fakeUdpFailure, fakeSshSuccess, fakeSshSuccess);
    try t.expectEqual(Transport.ssh, ssh.transport);
    try t.expectEqual(@as(?anyerror, error.SshTransportFailed), ssh.udp_error);

    // A UDP connection and a forced transport must not claim a cause.
    const udp = try Conn.connectRemoteUsing(t.allocator, "box", .{}, fakeUdpSuccess, fakeUdpSuccess, fakeSshSuccess, fakeSshSuccess);
    try t.expectEqual(@as(?anyerror, null), udp.udp_error);
    const forced = try Conn.connectRemoteUsing(t.allocator, "ssh:box", .{}, fakeUdpSuccess, fakeUdpSuccess, fakeSshSuccess, fakeSshSuccess);
    try t.expectEqual(@as(?anyerror, null), forced.udp_error);
}

test "ssh -G output resolves an alias to its real hostname" {
    const t = std.testing;
    var buf: [256]u8 = undefined;
    // Trimmed but faithful `ssh -G vastai` output: the alias the user
    // typed appears nowhere, only the resolved HostName.
    const out = Conn.parseSshConfigOutput(
        \\user root
        \\hostname ssh5.vast.ai
        \\port 41234
        \\forwardagent no
        \\
    , &buf) orelse return error.TestUnexpectedResult;
    try t.expectEqualStrings("ssh5.vast.ai", out.hostname);
    try t.expect(!out.proxied);
}

test "ssh -G output flags proxied hosts as UDP-ineligible" {
    const t = std.testing;
    var buf: [256]u8 = undefined;
    const jump = Conn.parseSshConfigOutput(
        "hostname inner.example\nproxyjump bastion\n",
        &buf,
    ) orelse return error.TestUnexpectedResult;
    try t.expect(jump.proxied);

    const cmd = Conn.parseSshConfigOutput(
        "hostname inner.example\nproxycommand nc %h %p\n",
        &buf,
    ) orelse return error.TestUnexpectedResult;
    try t.expect(cmd.proxied);

    // "none" is how some OpenSSH versions spell "unset".
    const none = Conn.parseSshConfigOutput(
        "hostname plain.example\nproxycommand none\n",
        &buf,
    ) orelse return error.TestUnexpectedResult;
    try t.expect(!none.proxied);
    try t.expectEqualStrings("plain.example", none.hostname);
}

test "ssh config resolution spawns ssh and reads back the hostname" {
    // Covers the fork/exec/read half that the parser tests cannot:
    // SKETERM_SSH swaps in a fake that answers -G like OpenSSH.
    var path_buf: [128:0]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/tmp/sketerm-fake-ssh-{d}", .{c.getpid()}, 0) catch unreachable;
    const f = c.fopen(path.ptr, "w") orelse return error.SkipZigTest;
    _ = c.fputs("#!/bin/sh\nif [ \"$1\" = \"-G\" ]; then printf 'user root\\nhostname 10.1.2.3\\nport 2222\\n'; fi\n", f);
    _ = c.fclose(f);
    if (c.chmod(path.ptr, 0o755) != 0) return error.SkipZigTest;
    defer _ = c.unlink(path.ptr);

    var saved: EnvSave = .{};
    try saved.override("SKETERM_SSH", path.ptr);
    defer saved.restore();

    var buf: [256]u8 = undefined;
    const target = Conn.resolveSshConfig("some-alias", &buf, nowMs() + 5_000) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("10.1.2.3", target.hostname);
    try std.testing.expect(!target.proxied);
}

test "UDP bootstrap sends the punch line with the pre-bound port on ssh stdin" {
    // Fake ssh: answers -G, then captures one stdin line and prints
    // no announcement — connectUdpFor must fail SshTransportFailed
    // AFTER having already written "SKETERM-PUNCH <port>".
    var cap_buf: [128:0]u8 = undefined;
    const cap = std.fmt.bufPrintSentinel(&cap_buf, "/tmp/sketerm-punch-cap-{d}", .{c.getpid()}, 0) catch unreachable;
    var path_buf: [128:0]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/tmp/sketerm-fake-ssh-punch-{d}", .{c.getpid()}, 0) catch unreachable;
    const f = c.fopen(path.ptr, "w") orelse return error.SkipZigTest;
    var script_buf: [512:0]u8 = undefined;
    const script = std.fmt.bufPrintSentinel(
        &script_buf,
        "#!/bin/sh\nif [ \"$1\" = \"-G\" ]; then printf 'hostname 127.0.0.1\\n'; exit 0; fi\nIFS= read -r line\nprintf '%s\\n' \"$line\" > {s}\n",
        .{cap},
        0,
    ) catch unreachable;
    _ = c.fputs(script.ptr, f);
    _ = c.fclose(f);
    if (c.chmod(path.ptr, 0o755) != 0) return error.SkipZigTest;
    defer _ = c.unlink(path.ptr);
    defer _ = c.unlink(cap.ptr);

    var saved: EnvSave = .{};
    try saved.override("SKETERM_SSH", path.ptr);
    defer saved.restore();

    try std.testing.expectError(
        error.SshTransportFailed,
        Conn.connectUdpFor(std.testing.allocator, "punch-test-host", null, 1_000, .{}),
    );

    const cf = c.fopen(cap.ptr, "r") orelse return error.TestUnexpectedResult;
    defer _ = c.fclose(cf);
    var line: [64]u8 = undefined;
    const n = c.fread(&line, 1, line.len, cf);
    const punch = @import("punch.zig");
    const nl = std.mem.indexOfScalar(u8, line[0..n], '\n') orelse return error.TestUnexpectedResult;
    const port = punch.parseLine(line[0 .. nl + 1]) orelse return error.TestUnexpectedResult;
    try std.testing.expect(port != 0);
}

test "a computer that does not let us in is asked once" {
    const t = std.testing;
    const writeFile = @import("../util/atomicwrite.zig").writeFile;
    const td = @import("../util/pathz.zig").TempDir.make("refused") orelse return error.SkipZigTest;
    defer td.remove();
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ssh = try std.fmt.allocPrintSentinel(arena, "{s}/ssh", .{td.path()}, 0);
    // Something to put there, which is a login of its own, and nothing remembered of it.
    const portable = try std.fmt.allocPrintSentinel(arena, "{s}/portable", .{td.path()}, 0);
    var exe: [4096]u8 = undefined;
    var head: [@import("portable.zig").HEADER_LEN]u8 = undefined;
    const own_path = @import("../util/platform.zig").exePath(&exe) orelse return error.SkipZigTest;
    const own = c.open((try arena.dupeSentinel(u8, own_path, 0)).ptr, c.O_RDONLY | c.O_CLOEXEC);
    if (own < 0) return error.SkipZigTest;
    defer _ = c.close(own);
    try t.expectEqual(@as(isize, head.len), c.read(own, &head, head.len));
    try writeFile(portable, &head, 0o755);
    var saved: EnvSave = .{};
    try saved.override("SKETERM_SSH", ssh.ptr);
    defer saved.restore();
    var saved_portable: EnvSave = .{};
    try saved_portable.override("SKETERM_MUX_PORTABLE", portable.ptr);
    defer saved_portable.restore();
    var saved_cache: EnvSave = .{};
    try saved_cache.override("XDG_CACHE_HOME", (try arena.dupeSentinel(u8, td.path(), 0)).ptr);
    defer saved_cache.restore();
    logins.reset();
    defer logins.reset();
    const refused = "me@once: Permission denied (publickey).";
    for ([_]struct { said: []const u8, err: anyerror, logins: usize = 1, spec: []const u8 = "once" }{
        .{ .said = "ssh: connect to host once port 22: Connection refused", .err = error.HostUnreachable },
        .{ .said = refused, .err = error.LoginRefused },
        .{ .said = refused, .err = error.LoginRefused, .spec = "ssh:once" },
        .{ .said = refused, .err = error.LoginRefused, .spec = "route:once/further" },
        .{ .said = &@as([5000]u8, @splat('*')) ++ "\n" ++ refused, .err = error.LoginRefused },
        // A server too busy for more may let the next one in: two for UDP, four over SSH.
        .{ .said = "Connection closed by 10.1.2.3 port 22", .err = error.SshTransportFailed, .logins = 6 },
    }, 0..) |case, i| {
        const log = try std.fmt.allocPrint(arena, "{s}/logins-{d}", .{ td.path(), i });
        try writeFile(ssh, try std.fmt.allocPrint(arena,
            \\#!/bin/sh
            \\if [ "$1" = "-G" ]; then echo 'hostname 127.0.0.1'; exit 0; fi
            \\echo login >> '{s}'
            \\echo '{s}' >&2
            \\exit 255
            \\
        , .{ log, case.said }), 0o755);
        try t.expectError(case.err, Conn.connectRemote(t.allocator, case.spec, .{}));
        const counted = try @import("../util/readfile.zig").cappedAlloc(arena, log, 4096);
        try t.expectEqual(case.logins, std.mem.count(u8, counted, "login"));
        if (case.err != error.LoginRefused) continue;
        if (!RouteSpec.isRoute(case.spec)) try t.expectEqualStrings(refused, sshSaid());
        // What nobody asked for is not tried at all, and says the same.
        try t.expectError(error.LoginRefused, Conn.connectRemote(t.allocator, case.spec, .{ .who = .itself }));
        try t.expectEqualStrings("Permission denied (publickey)", sshSaid());
        const after = try @import("../util/readfile.zig").cappedAlloc(arena, log, 4096);
        try t.expectEqual(counted.len, after.len);
    }
}

test "ssh -G output without a hostname yields no target" {
    var buf: [256]u8 = undefined;
    try std.testing.expect(Conn.parseSshConfigOutput("user root\nport 22\n", &buf) == null);
}

test "UDP tickets are refused for every forced non-UDP transport" {
    const t = std.testing;
    try t.expect(udpTicketEligible("box"));
    try t.expect(udpTicketEligible("udp:box"));
    // Both of these used to strip their prefix and ride the ticket anyway.
    try t.expect(!udpTicketEligible("ssh:box"));
    try t.expect(!udpTicketEligible("tor:box"));

    var saved: EnvSave = .{};
    try saved.override("SKETERM_UDP_TICKET", "box 40000 " ++ (repeat("ab", rudp.KEY_LEN)));
    defer saved.restore();
    try t.expect(takeTicketFromEnv("ssh:box") == null);
    try t.expect(takeTicketFromEnv("tor:box") == null);
    // Still present for an eligible spec: the refusals above consumed nothing.
    try t.expect(takeTicketFromEnv("box") != null);
}

test "only a bare auto host is upgraded to UDP in the background; never a route" {
    const t = std.testing;
    try t.expect(udpUpgradeEligible("box"));
    try t.expect(udpUpgradeEligible("user@box"));
    // A route parses as an "auto" RemoteSpec; it must still never upgrade.
    try t.expect(!udpUpgradeEligible("route:hosta#k3y"));
    try t.expect(!udpUpgradeEligible("route:hosta/hostb"));
    try t.expect(!udpUpgradeEligible("route:tor:hosta/hostb#k3y"));
    try t.expect(!udpUpgradeEligible("udp:box"));
    try t.expect(!udpUpgradeEligible("ssh:box"));
    try t.expect(!udpUpgradeEligible("tor:box"));
    try t.expect(!udpUpgradeEligible("sock:/tmp/x/mux.sock"));
}

test "a lease becomes exactly one set of attach flags" {
    const t = std.testing;
    const base = AttachOptions{ .kind = "gui", .panel_rpc = 2 };
    const watch = base.withLease(.read_only);
    try t.expect(watch.read_only and watch.view_only and !watch.control);
    try t.expectEqualStrings("gui", watch.kind);
    try t.expectEqual(@as(u8, 2), watch.panel_rpc);
    const take = base.withLease(.control);
    try t.expect(!take.read_only and !take.view_only and take.control);
    const plain = watch.withLease(.default);
    try t.expect(!plain.read_only and !plain.view_only and !plain.control);
}

test "a ticket connection refuses a forced non-UDP spec" {
    const ticket = UdpTicket{ .port = 40000, .key = @splat('a') };
    try std.testing.expectError(
        error.BadPath,
        Conn.connectUdpTicket(std.testing.allocator, "tor:box", ticket),
    );
    try std.testing.expectError(
        error.BadPath,
        Conn.connectUdpTicket(std.testing.allocator, "ssh:box", ticket),
    );
}

test "remote transports reject option-shaped hosts" {
    try std.testing.expectError(
        error.BadPath,
        Conn.connectRemoteUsing(std.testing.allocator, "-oProxyCommand=bad", .{}, fakeUdpSuccess, fakeUdpSuccess, fakeSshSuccess, fakeSshSuccess),
    );
}

test "welcome records older and future daemon profiles without rejecting either" {
    const a = std.testing.allocator;
    var conn = Conn{ .allocator = a, .fd = -1 };
    conn.applyWelcome(a, "{\"proto\":5}");
    try std.testing.expectEqual(@as(u32, 5), conn.proto);
    try std.testing.expectEqual(@as(u32, 5), conn.server_proto);
    conn.applyWelcome(a, "{\"proto\":6,\"server_proto\":9,\"negotiation\":1}");
    try std.testing.expectEqual(@as(u32, 6), conn.proto);
    try std.testing.expectEqual(@as(u32, 9), conn.server_proto);
    try std.testing.expect(!conn.caps.durable_copy);
    try std.testing.expect(!conn.caps.kill_origin_fence);
    conn.applyWelcome(a, "{\"proto\":6,\"server_proto\":9,\"negotiation\":1,\"durable_copy\":true,\"copy_no_replace\":true,\"durable_copy_v2\":true}");
    try std.testing.expect(conn.caps.durable_copy);
    try std.testing.expect(conn.caps.copy_no_replace);
    try std.testing.expect(conn.caps.durable_copy_v2);
    conn.applyWelcome(a, "{\"proto\":6,\"server_proto\":9,\"negotiation\":1,\"kill_origin_fence\":true}");
    try std.testing.expect(conn.caps.kill_origin_fence);
    conn.applyWelcome(a, "{\"proto\":0,\"server_proto\":9,\"negotiation\":1}");
    try std.testing.expectEqual(@as(u32, 0), conn.proto);
    try std.testing.expectEqual(@as(u8, 0), conn.panel_rpc);
    conn.applyWelcome(a, "{\"proto\":0,\"server_proto\":9,\"negotiation\":1,\"panel_rpc\":1,\"attach_identity\":true}");
    try std.testing.expectEqual(@as(u32, 0), conn.proto);
    try std.testing.expectEqual(@as(u8, 1), conn.panel_rpc);
    try std.testing.expect(conn.caps.attach_identity);
    conn.applyWelcome(a, "{\"proto\":0,\"server_proto\":9,\"negotiation\":1,\"panel_rpc\":2,\"attach_identity\":true}");
    try std.testing.expectEqual(wire.PANEL_RPC_VERSION, conn.panel_rpc);
    try std.testing.expect(conn.caps.attach_identity);
    conn.applyWelcome(a, "{\"proto\":9}");
    try std.testing.expectEqual(@as(u32, 0), conn.proto);
    try std.testing.expectEqual(@as(u32, 9), conn.server_proto);
    try std.testing.expectError(error.NoSharedTerminalProfile, conn.sendFrame(.attach, "{}"));
    try std.testing.expectError(error.NoSharedTerminalProfile, conn.queueFrame(.kill, "{}"));
    conn.applyWelcome(a, "{");
    try std.testing.expectEqual(@as(u32, 0), conn.proto);
}

test "stream_open welcome capability is strict and resets across reconnects" {
    const t = std.testing;
    const a = t.allocator;
    var conn = Conn{ .allocator = a, .fd = -1 };

    conn.applyWelcome(a, "{\"proto\":6,\"negotiation\":1}");
    try t.expect(!conn.caps.stream_open);
    conn.applyWelcome(a, "{\"proto\":6,\"negotiation\":1,\"stream_open\":true}");
    try t.expect(conn.caps.stream_open);
    conn.applyWelcome(a, "{\"proto\":6,\"negotiation\":1,\"stream_open\":false}");
    try t.expect(!conn.caps.stream_open);

    // A malformed capability is never interpreted as support: it costs
    // every flag, but not the negotiated profile, which is parsed apart.
    // A later reconnect starts from false.
    conn.applyWelcome(a, "{\"proto\":6,\"negotiation\":1,\"stream_open\":\"yes\"}");
    try t.expect(!conn.caps.stream_open);
    try t.expectEqual(@as(u32, 6), conn.proto);
    conn.applyWelcome(a, "{\"proto\":6,\"negotiation\":1,\"stream_open\":true}");
    try t.expect(conn.caps.stream_open);
    conn.applyWelcome(a, "{\"proto\":6,\"negotiation\":1}");
    try t.expect(!conn.caps.stream_open);
}

test "fenced kill refuses old daemons before sending bytes" {
    const t = std.testing;
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), @import("../util/platform.zig").socketpairCloexec(&pair));
    var conn = Conn{ .allocator = t.allocator, .fd = pair[0], .proto = wire.PROTO_VERSION };
    defer conn.deinit();
    var peer = Conn{ .allocator = t.allocator, .fd = pair[1], .proto = wire.PROTO_VERSION };
    defer peer.deinit();

    const req = wire.KillReq{
        .name = "same",
        .origin_id = "10000000000000000000000000000001",
    };
    try t.expectError(error.KillOriginFenceUnsupported, conn.sendKill(req));
    var pfd = c.struct_pollfd{ .fd = peer.fd, .events = c.POLLIN, .revents = 0 };
    try t.expectEqual(@as(c_int, 0), c.poll(&pfd, 1, 0));

    conn.caps.kill_origin_fence = true;
    try conn.sendKill(req);
    const frame = try peer.recvExpectFor(&.{.kill}, 1_000);
    defer frame.deinit(t.allocator);
    var parsed = try std.json.parseFromSlice(wire.KillReq, t.allocator, frame.payload, .{});
    defer parsed.deinit();
    try t.expectEqualStrings(req.origin_id, parsed.value.origin_id);
}

test "stale-idle upgrade asks quit_idle when advertised and probes old daemons otherwise" {
    const t = std.testing;
    const a = t.allocator;
    upgrade.budget = .{};
    defer upgrade.budget = .{};
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), @import("../util/platform.zig").socketpairCloexec(&pair));
    var conn = Conn{ .allocator = a, .fd = pair[0], .proto = wire.PROTO_VERSION };
    defer conn.deinit();
    var peer = Conn{ .allocator = a, .fd = pair[1], .proto = wire.PROTO_VERSION };
    defer peer.deinit();
    // A daemon of a newer version is not asked, whatever its build is called.
    conn.caps.quit_idle = true;
    conn.applyWelcome(a, "{\"proto\":6,\"version\":\"999.0.0\",\"build\":\"other\",\"build_time\":1}");
    try t.expect(!conn.buildStale());
    conn.caps.quit_idle = true;
    try t.expect(!conn.upgradeStaleIdle(a, null));
    // One that announces no build time is older than the announcement.
    conn.applyWelcome(a, "{\"proto\":6,\"version\":\"0.2.6\",\"build\":\"other\"}");
    try t.expectEqualStrings("other", conn.serverBuild());
    try t.expect(conn.buildStale());

    // Advertised: one atomic frame, and the daemon's answer is final.
    conn.caps.quit_idle = true;
    try peer.sendJson(.ok, .{ .ok = false, .@"error" = "busy: 1 session(s)" });
    try t.expect(!conn.upgradeStaleIdle(a, null));
    var req = try peer.recvExpectFor(&.{.quit_idle}, 1_000);
    req.deinit(a);
    try peer.sendJson(.ok, .{ .ok = true });
    try t.expect(conn.upgradeStaleIdle(a, null));
    req = try peer.recvExpectFor(&.{.quit_idle}, 1_000);
    try t.expect(std.mem.indexOf(u8, req.payload, "\"handover\":false") != null);
    // The daemon only yields to a build that says it is the newer one.
    try t.expect(std.mem.indexOf(u8, req.payload, "\"version\":\"") != null);
    try t.expect(std.mem.indexOf(u8, req.payload, "\"build_time\":") != null);
    req.deinit(a);
    // A daemon that can hand its workers over is asked to.
    conn.caps.worker_handover = true;
    try peer.sendJson(.ok, .{ .ok = true, .handover = true });
    try t.expect(conn.upgradeStaleIdle(a, null));
    req = try peer.recvExpectFor(&.{.quit_idle}, 1_000);
    try t.expect(std.mem.indexOf(u8, req.payload, "\"handover\":true") != null);
    req.deinit(a);
    conn.caps.worker_handover = false;
    // The same build keeps coming back: this process gives up on it.
    upgrade.budget.spend(null, "other");
    try t.expect(!conn.upgradeStaleIdle(a, null));
    upgrade.budget = .{};

    // Not advertised (an older daemon): the probe sequence, and a
    // listed session stops it before any shutdown is sent.
    conn.caps.quit_idle = false;
    try peer.sendJson(.welcome, .{ .sessions = [_]struct { name: []const u8 }{.{ .name = "held" }} });
    try t.expect(!conn.upgradeStaleIdle(a, null));
    req = try peer.recvExpectFor(&.{.list}, 1_000);
    req.deinit(a);
    var pfd = c.struct_pollfd{ .fd = peer.fd, .events = c.POLLIN, .revents = 0 };
    try t.expectEqual(@as(c_int, 0), c.poll(&pfd, 1, 0));
    // Idle by both probes: the old unconditional shutdown verb goes out.
    try peer.sendJson(.welcome, .{ .sessions = [_]struct { name: []const u8 }{} });
    try peer.sendJson(.fs_reply, .{ .req = @as(u32, 0x5f757067), .ok = true, .jobs = [_]struct { state: []const u8 }{} });
    try peer.sendJson(.ok, .{ .ok = true });
    try t.expect(conn.upgradeStaleIdle(a, null));
    req = try peer.recvExpectFor(&.{.list}, 1_000);
    req.deinit(a);
    req = try peer.recvExpectFor(&.{.fs_op}, 1_000);
    req.deinit(a);
    req = try peer.recvExpectFor(&.{.shutdown}, 1_000);
    req.deinit(a);
}

test "identity-first GUI attach survives loss before trailing metadata and fences reincarnation" {
    const t = std.testing;
    const a = t.allocator;
    const origin_id = "10000000000000000000000000000001";
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), @import("../util/platform.zig").socketpairCloexec(&pair));
    var conn = Conn{
        .allocator = a,
        .fd = pair[0],
        .proto = wire.PROTO_VERSION,
        .panel_rpc = wire.PANEL_RPC_VERSION,
        .caps = .{ .attach_identity = true },
        .attach_identity_pending = true,
    };
    defer conn.deinit();
    var peer = Conn{ .allocator = a, .fd = pair[1], .proto = wire.PROTO_VERSION };
    try peer.sendFrame(.session_meta, "{\"name\":\"renamed\",\"origin_name\":\"same\",\"origin_id\":\"10000000000000000000000000000001\"}");
    try peer.sendFrame(.snapshot, "snapshot-before-loss");
    // This is the audited failure point: the ordinary post-snapshot metadata
    // never arrives, but the lifetime fence was already received.
    peer.deinit();
    const attached = try conn.recvGuiAttach();
    defer attached.snapshot.deinit(a);
    try t.expectEqualStrings("snapshot-before-loss", attached.snapshot.payload);
    try t.expectEqualStrings("renamed", attached.identity.name());
    try t.expectEqualStrings("same", attached.identity.originName());
    try t.expectEqualStrings(origin_id, attached.identity.originId());

    var reconnect_pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), @import("../util/platform.zig").socketpairCloexec(&reconnect_pair));
    var reconnect = Conn{
        .allocator = a,
        .fd = reconnect_pair[0],
        .proto = wire.PROTO_VERSION,
        .panel_rpc = wire.PANEL_RPC_VERSION,
        .caps = .{ .attach_identity = true },
    };
    defer reconnect.deinit();
    var replacement = Conn{ .allocator = a, .fd = reconnect_pair[1], .proto = wire.PROTO_VERSION };
    defer replacement.deinit();
    try reconnect.sendAttach("same", .{
        .kind = "gui",
        .origin_id = attached.identity.originId(),
        .panel_rpc = wire.PANEL_RPC_VERSION,
    });
    const request = try replacement.recvExpectFor(&.{.attach}, 1_000);
    defer request.deinit(a);
    var parsed = try std.json.parseFromSlice(wire.AttachReq, a, request.payload, .{});
    defer parsed.deinit();
    try t.expectEqualStrings(origin_id, parsed.value.origin_id);
    try t.expect(parsed.value.identity_first);
    try t.expect(!std.mem.eql(u8, parsed.value.origin_id, "20000000000000000000000000000002"));
}

test "GUI panel reply queue refuses its bounded backlog before appending" {
    const a = std.testing.allocator;
    var conn = Conn{ .allocator = a, .fd = -1, .panel_rpc = wire.PANEL_RPC_VERSION };
    defer conn.wbuf.deinit(a);
    const frame_bytes = 5 + wire.PANEL_ENVELOPE_HEADER + 2;
    try conn.wbuf.resize(a, GUI_PANEL_REPLY_BACKLOG - frame_bytes + 1);
    const before = conn.wbuf.items.len;
    try std.testing.expectError(
        error.PanelReplyBackpressure,
        conn.queuePanelReply(1, "{}"),
    );
    try std.testing.expectEqual(before, conn.wbuf.items.len);
}

/// Pull the `error` string out of a daemon err payload (`{"error":"…"}`)
/// without a full JSON parse. Falls back to the raw payload.
fn errFieldOf(payload: []const u8) []const u8 {
    const key = "\"error\":\"";
    const i = std.mem.indexOf(u8, payload, key) orelse return payload;
    const rest = payload[i + key.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse return payload;
    return rest[0..end];
}

test "udp ticket reply parses and rejects refusals and bad keys" {
    const a = std.testing.allocator;
    var key: [rudp.KEY_LEN]u8 = @splat(9);
    var hexbuf: [rudp.KEY_LEN * 2]u8 = undefined;
    const hex = rudp.keyToHex(key, &hexbuf);
    var payload_buf: [256]u8 = undefined;
    const payload = try std.fmt.bufPrint(&payload_buf, "{{\"ok\":true,\"port\":61000,\"key\":\"{s}\"}}", .{hex});
    const ticket = parseUdpTicketReply(a, payload) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 61000), ticket.port);
    try std.testing.expectEqualStrings(hex, ticket.keyhex());
    try std.testing.expect(parseUdpTicketReply(a, "{\"ok\":false,\"error\":\"nope\"}") == null);
    try std.testing.expect(parseUdpTicketReply(a, "{\"ok\":true,\"port\":0,\"key\":\"beef\"}") == null);
    try std.testing.expect(parseUdpTicketReply(a, "{\"ok\":true,\"port\":1,\"key\":\"zz\"}") == null);
    try std.testing.expect(parseUdpTicketReply(a, "not json") == null);
    key[0] = 0;
}

test "env ticket is host-matched and single-use" {
    var key: [rudp.KEY_LEN]u8 = @splat(3);
    var hexbuf: [rudp.KEY_LEN * 2]u8 = undefined;
    const hex = rudp.keyToHex(key, &hexbuf);
    var val_buf: [128:0]u8 = undefined;
    const val = try std.fmt.bufPrintSentinel(&val_buf, "boxy 61111 {s}", .{hex}, 0);
    var saved: EnvSave = .{};
    try saved.override("SKETERM_UDP_TICKET", val.ptr);
    defer saved.restore();
    // A mismatched host must neither match nor consume.
    try std.testing.expect(takeTicketFromEnv("otherbox") == null);
    try std.testing.expect(c.getenv("SKETERM_UDP_TICKET") != null);
    // Prefixed spellings normalize to the same bare host; a match
    // clears the variable (the listener serves exactly one connection).
    const ticket = takeTicketFromEnv("udp:boxy") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 61111), ticket.port);
    try std.testing.expectEqualStrings(hex, ticket.keyhex());
    try std.testing.expect(c.getenv("SKETERM_UDP_TICKET") == null);
    try std.testing.expect(takeTicketFromEnv("boxy") == null);
    key[0] = 0;
}

test "a per-user daemon an MCP server autostarts inherits neither the assistant's nor the server's variables" {
    const t = std.testing;
    for ([_][]const u8{
        "CLAUDECODE=1",
        "CLAUDE_CODE_SESSION_ID=0b5d",
        "CLAUDE_CONFIG_DIR=/x",
        "AI_AGENT=claude-code",
        "SKETERM_MCP_TOOLS=all",
        "SKETERM_MCP_HARD_TIMEOUT_MS=1",
        "SKETERM_MUX_IDLE_EXIT=120",
        "SKETERM_MUX_LIFETIME_FD=7",
    }) |e| try t.expect(Conn.userDaemonScrubs(e));
    for ([_][]const u8{
        "PATH=/usr/bin",
        "HOME=/home/u",
        "AI_AGENTS=1",
        "SKETERM_MUX_SOCKET=/run/x",
        "XDG_RUNTIME_DIR=/run/user/1000",
        "CLAUD=1",
    }) |e| try t.expect(!Conn.userDaemonScrubs(e));
}

test "a daemon that is leaving hangs up, and the one after it is waited for" {
    const t = std.testing;
    var td = @import("../util/pathz.zig").TempDir.make("leaving") orelse return error.SkipZigTest;
    defer td.remove();
    var path_buf: [128:0]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/mux.sock", .{td.path()}, 0);
    const listener = try panelAttachListener(path);
    defer _ = c.close(listener);
    const Leaving = struct {
        fn serve(fd: c_int, builds: []const []const u8) void {
            for (builds) |welcome| {
                var conn: Conn = .{ .allocator = std.heap.c_allocator, .fd = c.accept(fd, null, null), .proto = 1 };
                defer conn.deinit();
                if (welcome.len == 0) continue;
                (conn.recvExpectFor(&.{.hello}, 5_000) catch return).deinit(conn.allocator);
                conn.sendFrame(.welcome, welcome) catch return;
            }
        }
    };
    const old = "{\"proto\":6,\"version\":\"0.0.1\"}";
    const new = "{\"proto\":6,\"version\":\"999.0.0\"}";
    const server = try std.Thread.spawn(.{}, Leaving.serve, .{ listener, @as([]const []const u8, &.{ "", old, "", "", new, "", "", old }) });
    defer server.join();
    var conn = try Conn.connectSuccessor(t.allocator, path);
    defer conn.deinit();
    try t.expectEqualStrings("999.0.0", conn.serverVersion());
    // A command that starts no daemon waits too, and takes any build.
    var any = try Conn.connectRunning(t.allocator, path);
    defer any.deinit();
    try t.expectEqualStrings("0.0.1", any.serverVersion());
    // Where none ran and no session waits, it says so at once.
    var none_buf: [128:0]u8 = undefined;
    const none = try std.fmt.bufPrintSentinel(&none_buf, "{s}/none.sock", .{td.path()}, 0);
    const began = nowMs();
    try t.expectError(error.NoDaemon, Conn.connectRunning(t.allocator, none));
    try t.expect(nowMs() - began < Conn.LEAVING_MS);
}

test "a unit test never autostarts the per-user daemon, and its private daemon reads config and state beside its socket" {
    const t = std.testing;
    // The default socket is the user's live daemon: refused before any connect.
    try t.expectError(error.TestNeedsPrivateDaemon, Conn.connectLocalAutostartAt(t.allocator, null));
    var cb: [4096:0]u8 = undefined;
    var sb: [4096:0]u8 = undefined;
    const x = try Conn.testDaemonXdg("/tmp/rig/sketerm/mux.sock", &cb, &sb);
    try t.expectEqualStrings("/tmp/rig/sketerm/xdg-config", x.config);
    try t.expectEqualStrings("/tmp/rig/sketerm/xdg-state", x.state);
    try t.expectError(error.BadPath, Conn.testDaemonXdg("mux.sock", &cb, &sb));
}
