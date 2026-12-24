//! Local SOCKS5 -> mux egress bridge.
//!
//! A loopback SOCKS5 listener whose every CONNECT is relayed over a mux
//! connection to a chosen host via the `stream_open` verb, so the
//! browser's traffic LEAVES from that host and its DNS resolves there
//! ("browse via server X"). The per-container CEF request context is
//! pointed at `socks5://127.0.0.1:<port>`; this is what that url reaches.
//!
//! GTK-free: it owns a `mux/client.Conn` and a plain poll loop, so it
//! runs on a detached worker thread and touches no GTK/Screen state. The
//! SOCKS5 protocol driver is `socks5.Socks`, unit-tested headless; the
//! poll loop is exercised by the smoke-web egress stage.

const std = @import("std");
const c = @import("../c.zig").c;
const socks5 = @import("socks5.zig");
const Socks = socks5.Socks;
const wire = @import("../mux/wire.zig");
const client = @import("../mux/client.zig");
const channel_pump = @import("../mux/channel_pump.zig");
const clock = @import("../util/clock.zig");
const platform = @import("../util/platform.zig");
const FdCancel = @import("../util/fdcancel.zig").FdCancel;
const webroute = @import("../web/route.zig");

// ---------------------------------------------------------------------
// Transport: poll loop over a mux Conn
// ---------------------------------------------------------------------

/// Connections one bridge carries at once; the next waits in the listener's
/// queue until one ends. It was 64, from the days Chromium opened 32 per
/// proxy: now one page was seen to hold 177, and what found no slot was hung
/// up on, so files of the page went missing.
const MAX_SESSIONS = 256;
/// Per-session client-bound backlog. A stalled browser connection is
/// closed rather than allowing the bridge's detached worker to grow
/// without bound.
const MAX_SESSION_OUT = 1 << 20;

const Session = struct {
    local: channel_pump.Local = .{},
    socks: Socks = .{},
    req_id: u32 = 0,
    tunneled: bool = false,

    fn active(self: *const Session) bool {
        return self.local.active();
    }

    fn pollEvents(self: *const Session, mux_blocked: bool) c_short {
        return self.local.events(!mux_blocked);
    }
};

pub const Bridge = struct {
    allocator: std.mem.Allocator,
    /// Borrowed connection to the egress host; the bridge does not own
    /// it (the caller connects and deinits). Set before `run` — nullable
    /// so the listener can be bound (and its port learned) BEFORE the
    /// possibly-slow connect completes on another thread.
    conn: ?*client.Conn = null,
    listen_fd: c_int = -1,
    stop: ?platform.Wakeup = null,
    /// Bound loopback port (host order), valid after `listen`.
    port: u16 = 0,
    /// The far daemon may connect to public addresses only
    /// (`stream_open` `public`); set before `run`.
    public: bool = false,
    /// The listener outlives `run`, for the next connection to the host
    /// (`Egress.redial`); set before `run`.
    keep_listening: bool = false,
    next_req: u32 = 1,
    sessions: [MAX_SESSIONS]Session = @splat(.{}),

    pub fn init(allocator: std.mem.Allocator) Bridge {
        return .{ .allocator = allocator };
    }

    pub fn setConn(self: *Bridge, conn: *client.Conn) void {
        self.conn = conn;
    }

    /// Bind 127.0.0.1 on `want_port` (0 = auto-pick) and start listening.
    pub fn listen(self: *Bridge, want_port: u16) !void {
        try self.listenUsing(want_port, platform.Wakeup.init);
    }

    fn listenUsing(
        self: *Bridge,
        want_port: u16,
        wakeup_init: *const fn () anyerror!platform.Wakeup,
    ) !void {
        const lfd = platformSocket();
        if (lfd < 0) return error.SocketFailed;
        self.listen_fd = lfd;
        errdefer {
            _ = c.close(lfd);
            self.listen_fd = -1;
            self.port = 0;
        }
        try channel_pump.configureFd(lfd);
        var one: c_int = 1;
        _ = c.setsockopt(lfd, c.SOL_SOCKET, c.SO_REUSEADDR, &one, @sizeOf(c_int));
        var sa = std.mem.zeroes(c.struct_sockaddr_in);
        sa.sin_family = c.AF_INET;
        sa.sin_port = std.mem.nativeToBig(u16, want_port);
        sa.sin_addr.s_addr = std.mem.nativeToBig(u32, c.INADDR_LOOPBACK);
        if (c.bind(lfd, @ptrCast(&sa), @sizeOf(c.struct_sockaddr_in)) != 0) return error.BindFailed;
        if (c.listen(lfd, 512) != 0) return error.ListenFailed;
        // Read back the actual port when auto-picked.
        var got = std.mem.zeroes(c.struct_sockaddr_in);
        var glen: c.socklen_t = @sizeOf(c.struct_sockaddr_in);
        if (c.getsockname(lfd, @ptrCast(&got), &glen) != 0) return error.GetsocknameFailed;
        self.port = std.mem.bigToNative(u16, got.sin_port);
        if (self.port == 0) return error.InvalidPort;
        self.stop = try wakeup_init();
    }

    /// Wake the poll loop and make `run` return.
    pub fn requestStop(self: *Bridge) void {
        if (self.stop) |wake| wake.signal();
    }

    pub fn deinit(self: *Bridge) void {
        self.closeServing();
        if (self.stop) |wake| {
            wake.close();
            self.stop = null;
        }
    }

    fn closeSessions(self: *Bridge) void {
        for (&self.sessions) |*s| self.closeSession(s, false);
    }

    /// Wait for a client while no host is connected; false once stopped.
    fn awaitClient(self: *Bridge) bool {
        const stop = self.stop orelse return false;
        while (true) {
            var fds = [2]c.struct_pollfd{
                .{ .fd = stop.read_fd, .events = c.POLLIN, .revents = 0 },
                .{ .fd = self.listen_fd, .events = c.POLLIN, .revents = 0 },
            };
            const r = c.poll(&fds, 2, -1);
            if (r < 0 and std.posix.errno(r) == .INTR) continue;
            if (r < 0 or fds[0].revents != 0) return false;
            if (fds[1].revents & c.POLLIN != 0) return true;
            if (channel_pump.badPoll(fds[1].revents)) return false;
        }
    }

    /// Hang up on every client that waits for a host that did not answer.
    fn refuseWaiting(self: *Bridge) void {
        while (channel_pump.accept(self.listen_fd) catch null) |fd| _ = c.close(fd);
    }

    fn closeServing(self: *Bridge) void {
        self.closeSessions();
        if (self.listen_fd >= 0) {
            _ = c.close(self.listen_fd);
            self.listen_fd = -1;
            self.port = 0;
        }
    }

    fn freeSlot(self: *Bridge) ?*Session {
        for (&self.sessions) |*s| {
            if (!s.active()) return s;
        }
        return null;
    }

    fn byReq(self: *Bridge, req: u32) ?*Session {
        // A session that has not issued its CONNECT yet still has
        // `req_id == 0`, and `StreamReply.req` defaults to 0 — so a
        // reply with no `req` at all would otherwise hijack a session
        // mid-handshake and answer a request it never made.
        if (req == 0) return null;
        for (&self.sessions) |*s| {
            if (s.active() and !s.local.close_after_flush and s.req_id == req and !s.tunneled) return s;
        }
        return null;
    }

    fn byChan(self: *Bridge, chan: u32) ?*Session {
        for (&self.sessions) |*s| {
            if (s.active() and !s.local.close_after_flush and s.tunneled and s.local.chan == chan) return s;
        }
        return null;
    }

    fn closeSession(self: *Bridge, s: *Session, notify_channel: bool) void {
        var pump = self.channelPump() orelse {
            s.local.deinit(self.allocator);
            s.* = .{};
            return;
        };
        pump.closeLocal(&s.local, notify_channel and s.tunneled);
        s.* = .{};
    }

    /// Copy a complete payload into the session queue, then make one
    /// nonblocking flush attempt. Allocation failure and the documented
    /// queue bound are fatal for this session; EAGAIN is not.
    fn queueSession(self: *Bridge, s: *Session, data: []const u8, close_after: bool) void {
        var pump = self.channelPump() orelse {
            self.closeSession(s, false);
            return;
        };
        const active = pump.queueLocal(&s.local, data, close_after, false) catch {
            self.closeSession(s, true);
            return;
        };
        if (!active) s.* = .{};
    }

    fn flushSession(self: *Bridge, s: *Session) void {
        var pump = self.channelPump() orelse return self.closeSession(s, false);
        if (!pump.flushLocal(&s.local)) s.* = .{};
    }

    fn closeAfterFlush(self: *Bridge, s: *Session) void {
        var pump = self.channelPump() orelse return self.closeSession(s, false);
        if (!pump.remoteClose(&s.local)) s.* = .{};
    }

    fn readSession(self: *Bridge, s: *Session, buf: []u8) ?[]const u8 {
        return switch (channel_pump.readLocal(s.local.fd, buf)) {
            .data => |data| data,
            .would_block => null,
            .eof, .failed => blk: {
                self.closeSession(s, true);
                break :blk null;
            },
        };
    }

    fn channelPump(self: *Bridge) ?channel_pump.Pump {
        return channel_pump.Pump.init(self.allocator, self.conn orelse return null);
    }

    fn finishMuxClose(self: *Bridge) void {
        var refs: [MAX_SESSIONS]*channel_pump.Local = undefined;
        for (&self.sessions, 0..) |*s, index| refs[index] = &s.local;
        var pump = self.channelPump() orelse return;
        const cancel_fd = if (self.stop) |stop| stop.read_fd else -1;
        pump.finishAfterMuxClose(&refs, cancel_fd, clock.nowMs() + 5000);
        for (&self.sessions) |*s| {
            if (!s.local.active()) s.* = .{};
        }
    }

    /// Serve until `requestStop` or the mux connection drops.
    pub fn run(self: *Bridge) void {
        const conn = self.conn orelse return;
        const stop = self.stop orelse return;
        defer if (self.keep_listening) self.closeSessions() else self.closeServing();
        var pump = channel_pump.Pump.init(self.allocator, conn);
        pump.prepare() catch return;
        while (true) {
            if (!self.drainConnFrames()) return;
            const mux_blocked = conn.wbuf.items.len != 0;
            var fds: [3 + MAX_SESSIONS]c.struct_pollfd = undefined;
            fds[0] = .{
                .fd = conn.fd,
                .events = pump.muxEvents(true),
                .revents = 0,
            };
            fds[1] = .{ .fd = self.listen_fd, .events = if (mux_blocked or self.freeSlot() == null) 0 else c.POLLIN, .revents = 0 };
            fds[2] = .{ .fd = stop.read_fd, .events = c.POLLIN, .revents = 0 };
            for (&self.sessions, 0..) |*s, i| {
                fds[3 + i] = .{
                    .fd = if (s.active()) s.local.fd else -1,
                    .events = if (s.active()) s.pollEvents(mux_blocked) else 0,
                    .revents = 0,
                };
            }
            if (channel_pump.wait(&fds, 2, null) != .ready) return;

            if (fds[0].revents & c.POLLOUT != 0 and !pump.flushMux()) return;

            if (fds[1].revents & c.POLLIN != 0 and conn.wbuf.items.len == 0) self.acceptOne();

            if (fds[0].revents & (c.POLLIN | c.POLLHUP) != 0) {
                if (!self.pumpConn()) return;
            }
            if (channel_pump.badPoll(fds[0].revents) or channel_pump.badPoll(fds[1].revents)) return;

            for (&self.sessions, 0..) |*s, i| {
                if (!s.active()) continue;
                const revents = fds[3 + i].revents;
                if (revents & c.POLLOUT != 0) self.flushSession(s);
                if (!s.active()) continue;
                if (revents & (c.POLLIN | c.POLLHUP) != 0 and conn.wbuf.items.len == 0)
                    self.pumpSession(s);
                if (!s.active()) continue;
                if (channel_pump.badPoll(revents)) self.closeSession(s, true);
            }
        }
    }

    fn acceptOne(self: *Bridge) void {
        const afd = (channel_pump.accept(self.listen_fd) catch return) orelse return;
        const slot = self.freeSlot() orelse {
            _ = c.close(afd);
            return;
        };
        slot.* = .{};
        slot.local.open(afd, MAX_SESSION_OUT) catch {
            _ = c.close(afd);
            return;
        };
    }

    /// Client bytes for one session: SOCKS handshake pre-tunnel, raw
    /// tunnel bytes after.
    fn pumpSession(self: *Bridge, s: *Session) void {
        var buf: [32 * 1024]u8 = undefined;
        const data = self.readSession(s, &buf) orelse return;
        if (s.tunneled) {
            self.sendChanData(s, data);
            return;
        }
        const act = s.socks.feed(data);
        if (act.reply.len != 0 or act.close) self.queueSession(s, act.reply, act.close);
        if (!s.active()) return;
        if (act.connect_host) |host| {
            const conn = self.conn orelse return;
            // The wire contract forbids probing an old daemon with an
            // unknown frame. Keep the listener fail-closed and answer the
            // browser in SOCKS terms instead of leaving CONNECT pending.
            // A daemon that does not know `public` would ignore it and
            // connect anywhere, so a public bridge asks only one that does.
            if (!conn.caps.stream_open or (self.public and !conn.caps.stream_open_public)) {
                self.queueSession(s, s.socks.failedReply(.host_unreachable), true);
                return;
            }
            s.req_id = self.next_req;
            self.next_req += 1;
            const queued = if (self.public)
                conn.queueJson(.stream_open, .{ .req = s.req_id, .host = host, .port = act.connect_port, .public = true })
            else
                conn.queueJson(.stream_open, .{ .req = s.req_id, .host = host, .port = act.connect_port });
            queued catch {
                self.closeSession(s, false);
                return;
            };
            return;
        }
    }

    const StreamReply = struct { req: u32 = 0, ok: bool = false, chan: u32 = 0, why: []const u8 = "" };

    /// Frames from the daemon: `stream_reply`, `chan_data`, `chan_close`.
    fn pumpConn(self: *Bridge) bool {
        var pump = self.channelPump() orelse return false;
        if (pump.receive(self, Bridge.handlePumpFrame) == .open) return true;
        self.finishMuxClose();
        return false;
    }

    fn drainConnFrames(self: *Bridge) bool {
        var pump = self.channelPump() orelse return false;
        if (pump.drainBuffered(self, Bridge.handlePumpFrame) == .open) return true;
        self.finishMuxClose();
        return false;
    }

    fn handlePumpFrame(self: *Bridge, ftype: wire.FrameType, payload: []const u8) bool {
        self.handleConnFrame(ftype, payload);
        return true;
    }

    fn failPending(self: *Bridge) void {
        for (&self.sessions) |*s| {
            if (s.active() and !s.tunneled and s.req_id != 0)
                self.queueSession(s, s.socks.failedReply(.host_unreachable), true);
        }
    }

    fn handleConnFrame(self: *Bridge, ftype: wire.FrameType, payload: []const u8) void {
        switch (ftype) {
            .stream_reply => {
                var parsed = std.json.parseFromSlice(StreamReply, self.allocator, payload, .{
                    .ignore_unknown_fields = true,
                }) catch {
                    self.failPending();
                    return;
                };
                defer parsed.deinit();
                const r = parsed.value;
                const s = self.byReq(r.req) orelse {
                    // Whoever asked has left; the far end holds the
                    // connection until somebody closes it.
                    if (r.ok and r.chan != 0) self.closeChannel(r.chan);
                    return;
                };
                if (r.ok and r.chan != 0) {
                    s.local.chan = r.chan;
                    s.tunneled = true;
                    self.queueSession(s, s.socks.openedReply(), false);
                    if (!s.active()) return;
                    const pre = s.socks.pretunnelBytes();
                    if (pre.len != 0) self.sendChanData(s, pre);
                } else {
                    self.queueSession(s, s.socks.failedReply(
                        if (std.mem.eql(u8, r.why, wire.STREAM_NOT_PUBLIC)) .not_allowed else .host_unreachable,
                    ), true);
                }
            },
            .chan_data => {
                if (payload.len < 4) return;
                const id = wire.decodeChanId(payload) orelse return;
                if (self.byChan(id)) |s| self.queueSession(s, payload[4..], false);
            },
            .chan_close => {
                const id = wire.decodeChanId(payload) orelse return;
                if (self.byChan(id)) |s| self.closeAfterFlush(s);
            },
            // This connection is dedicated to stream egress, but `.err`
            // has no request id. Fail every pending CONNECT so none can
            // wait forever; established channels remain valid.
            .err => self.failPending(),
            // chan_open (kind tcp_forward) is confirmation only — we
            // correlate by req via stream_reply.
            else => {},
        }
    }

    fn closeChannel(self: *Bridge, chan: u32) void {
        var pump = self.channelPump() orelse return;
        pump.queueClose(chan) catch {};
    }

    /// Relay tunnel bytes, or close the session.
    ///
    /// Dropping bytes here would corrupt the relayed TCP stream with no
    /// error at either peer, so a queue that cannot take them ends the
    /// session — the same choice both other pumps on this path make.
    fn sendChanData(self: *Bridge, s: *Session, data: []const u8) void {
        var pump = self.channelPump() orelse return self.closeSession(s, false);
        pump.queueData(s.local.chan, data) catch self.closeSession(s, true);
    }
};

// ---------------------------------------------------------------------
// Egress orchestration: bind on the caller's thread (so the loopback
// port is known synchronously for the proxy url), then connect the mux
// transport and serve on a detached worker.
// ---------------------------------------------------------------------

pub const Egress = struct {
    allocator: std.mem.Allocator,
    bridge: Bridge,
    /// Owned connection to the egress host; connected on the worker.
    conn: client.Conn = undefined,
    conn_ok: bool = false,
    host: [256]u8 = undefined,
    host_len: usize = 0,
    cancel: FdCancel = .{},
    /// Owner reference plus one per running worker. Whoever drops the
    /// last one frees; see `close` for why this is not a join.
    refs: std.atomic.Value(u32) = .init(1),
    /// False once the worker stopped serving: its connect failed or the
    /// mux connection dropped, and it does not `redial`. A dead egress never
    /// serves again, so a holder that hands its port out replaces it instead.
    serving: std.atomic.Value(bool) = .init(true),
    /// The loopback port `create` bound. The worker zeroes `bridge.port`
    /// when it stops, possibly before the caller reads it, so the port a
    /// holder hands out is this copy.
    bound_port: u16 = 0,

    /// Whoever got the port cannot be told another (it is on a helper's
    /// command line), so when the far daemon ends, the next connection
    /// dials it again. Without it a daemon that restarted left the route
    /// dead for as long as the helper lived. Set before `spawn`.
    redial: bool = false,
    /// What the worker learned of the far daemon.
    reached: std.atomic.Value(Reached) = .init(.connecting),

    /// How the worker reaches the egress host's daemon. Mirrors the mux
    /// host-string convention: null = local autostart socket.
    connectFn: *const fn (allocator: std.mem.Allocator, host: ?[]const u8) ?client.Conn,

    pub const Reached = enum(u8) {
        connecting,
        unreachable_host,
        /// It serves `stream_open` without `public`.
        unchecked,
        /// It serves `stream_open` `public`.
        checks,
    };

    /// Bind the loopback listener and return a heap-owned egress whose
    /// `port` is already known. `host` is copied. Call `spawn` to start
    /// serving. Returns null if the listener cannot bind.
    pub fn create(
        allocator: std.mem.Allocator,
        host: []const u8,
        connectFn: *const fn (allocator: std.mem.Allocator, host: ?[]const u8) ?client.Conn,
    ) ?*Egress {
        const self = allocator.create(Egress) catch return null;
        self.* = .{ .allocator = allocator, .bridge = Bridge.init(allocator), .connectFn = connectFn };
        self.host_len = @min(host.len, self.host.len);
        @memcpy(self.host[0..self.host_len], host[0..self.host_len]);
        self.bridge.listen(0) catch {
            allocator.destroy(self);
            return null;
        };
        self.bound_port = self.bridge.port;
        return self;
    }

    /// The port bound at `create`; unchanged once the worker stops.
    pub fn port(self: *const Egress) u16 {
        return self.bound_port;
    }

    /// Whether the worker still serves (or is still connecting).
    pub fn isServing(self: *const Egress) bool {
        return self.serving.load(.acquire);
    }

    pub fn spawn(self: *Egress) bool {
        _ = self.refs.fetchAdd(1, .acq_rel);
        const thread = std.Thread.spawn(.{}, Egress.worker, .{self}) catch {
            self.release();
            return false;
        };
        // Detached on purpose: `close` must never join (see there).
        thread.detach();
        return true;
    }

    fn worker(self: *Egress) void {
        defer self.release();
        defer self.bridge.closeServing();
        defer self.serving.store(false, .release);
        self.bridge.keep_listening = self.redial;
        self.serveOnce();
        while (self.redial and !self.cancel.isStopped()) {
            self.hangUp();
            // One that ends right after every start is not dialed in a loop.
            _ = c.usleep(REDIAL_PAUSE_US);
            if (!self.bridge.awaitClient()) return;
            self.serveOnce();
            if (!self.conn_ok) self.bridge.refuseWaiting();
        }
    }

    const REDIAL_PAUSE_US = 200_000;

    fn hangUp(self: *Egress) void {
        self.cancel.release();
        self.bridge.conn = null;
        if (self.conn_ok) self.conn.deinit();
        self.conn_ok = false;
    }

    /// Connect to the host and serve until that connection ends.
    fn serveOnce(self: *Egress) void {
        const h: ?[]const u8 = if (self.host_len == 0) null else self.host[0..self.host_len];
        if (self.connectFn(self.allocator, h)) |conn| {
            self.conn = conn;
            self.conn_ok = true;
            self.reached.store(if (conn.caps.stream_open and conn.caps.stream_open_public) .checks else .unchecked, .release);
            if (!self.conn.caps.stream_open) {
                _ = c.fprintf(
                    platform.stderr(),
                    "sketerm web: egress through %.*s is unavailable: that host's sketerm-mux is too old (welcome lacks stream_open:true); SOCKS requests will fail closed\n",
                    @as(c_int, @intCast(self.host_len)),
                    self.host[0..].ptr,
                );
            }
            if (!(self.cancel.publish(self.conn.fd) catch return)) return;
            defer self.cancel.release();
            self.bridge.setConn(&self.conn);
            self.bridge.run();
            return;
        }
        // Nothing to serve with.
        self.reached.store(.unreachable_host, .release);
    }

    /// Wait until the far daemon is known, at most `timeout_ms`: a caller
    /// that needs addresses checked must know BEFORE it opens a page.
    pub fn awaitReached(self: *const Egress, timeout_ms: i64) Reached {
        const deadline = clock.nowMs() + timeout_ms;
        while (true) {
            const got = self.reached.load(.acquire);
            if (got != .connecting or clock.nowMs() >= deadline) return got;
            _ = c.usleep(20_000);
        }
    }

    /// Stop serving and drop the owner's reference. Call once; the
    /// egress is gone when it returns and must not be touched again.
    ///
    /// It deliberately does NOT join. The worker's first act is the mux
    /// connect, which can sit in a TCP or SSH connect to an unreachable
    /// egress host for the kernel's whole timeout and is the one phase
    /// `cancel` cannot interrupt — joining runs on the GTK main thread
    /// (deleting a container), and froze the entire GUI for exactly that
    /// long. The last reference frees instead, whichever side holds it.
    pub fn close(self: *Egress) void {
        self.cancel.stop();
        self.bridge.requestStop();
        self.release();
    }

    /// Drop one reference; the last one tears the egress down.
    fn release(self: *Egress) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.bridge.deinit();
        self.cancel.release();
        if (self.conn_ok) {
            self.conn.deinit();
            self.conn_ok = false;
        }
        self.allocator.destroy(self);
    }
};

/// The proxy url a route's helper instance is started with (Chromium's
/// spelling, the helper's `--proxy`), or null for a route that wants none (direct, and `on:`, whose helper runs on the
/// host itself). A `via:` route binds its loopback SOCKS5 -> mux bridge
/// into `egress` on first use and keeps it across helper restarts, so the
/// port is known before the helper's argv is built; a bridge that cannot
/// bind is an error, never a direct helper under a routed name. With
/// `public` its daemon connects to public addresses only; with `redial`
/// the bridge outlives that daemon (`Egress.redial`). The one
/// home for this decision, shared by the GUI's and the headless engine's
/// instance spawns.
pub fn routeProxy(
    gpa: std.mem.Allocator,
    spec: webroute.Spec,
    how: struct { public: bool = false, redial: bool = false },
    egress: *?*Egress,
    connectFn: *const fn (allocator: std.mem.Allocator, host: ?[]const u8) ?client.Conn,
    buf: []u8,
) error{BridgeFailed}!?[]const u8 {
    switch (spec.kind) {
        .direct, .remote_browser => return null,
        .tor, .proxy => return spec.proxyUrl(buf) orelse error.BridgeFailed,
        .mux => {
            // One that stopped never serves again.
            if (egress.*) |old| if (!old.isServing()) {
                old.close();
                egress.* = null;
            };
            if (egress.* == null) {
                const eg = Egress.create(gpa, spec.host, connectFn) orelse return error.BridgeFailed;
                eg.bridge.public = how.public;
                eg.redial = how.redial;
                if (!eg.spawn()) {
                    eg.close();
                    return error.BridgeFailed;
                }
                egress.* = eg;
            }
            return std.fmt.bufPrint(buf, "socks5://127.0.0.1:{d}", .{egress.*.?.port()}) catch error.BridgeFailed;
        },
    }
}

fn platformSocket() c_int {
    return platform.socketCloexec(c.AF_INET, c.SOCK_STREAM, 0);
}

// ---------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------

test "routeProxy: tor names its endpoint, direct and on: want no proxy, and nothing binds for them" {
    const Never = struct {
        fn connect(_: std.mem.Allocator, _: ?[]const u8) ?client.Conn {
            unreachable;
        }
    };
    var egress: ?*Egress = null;
    var buf: [80]u8 = undefined;
    const tor = try routeProxy(std.testing.allocator, .{ .kind = .tor, .endpoint = "127.0.0.1:9050" }, .{}, &egress, Never.connect, &buf);
    try std.testing.expectEqualStrings("socks5://127.0.0.1:9050", tor.?);
    try std.testing.expect((try routeProxy(std.testing.allocator, .{}, .{}, &egress, Never.connect, &buf)) == null);
    try std.testing.expect((try routeProxy(std.testing.allocator, .{ .kind = .remote_browser, .host = "box" }, .{}, &egress, Never.connect, &buf)) == null);
    try std.testing.expect(egress == null);
    // A caller's proxy is named up front too, in Chromium's spelling.
    const prx = try routeProxy(std.testing.allocator, .{ .kind = .proxy, .endpoint = "socks5h://127.0.0.1:1080" }, .{}, &egress, Never.connect, &buf);
    try std.testing.expectEqualStrings("socks5://127.0.0.1:1080", prx.?);
    try std.testing.expect(egress == null);
    // A tor url that cannot be formatted is an error, never "no proxy".
    var tiny: [4]u8 = undefined;
    try std.testing.expectError(error.BridgeFailed, routeProxy(std.testing.allocator, .{ .kind = .tor, .endpoint = "127.0.0.1:9050" }, .{}, &egress, Never.connect, &tiny));
}

test "driver: greeting then domain CONNECT" {
    var s = Socks{};
    // greeting: ver 5, 1 method, no-auth
    var a = s.feed(&.{ 0x05, 0x01, 0x00 });
    try std.testing.expectEqualSlices(u8, &.{ 0x05, 0x00 }, a.reply);
    try std.testing.expectEqual(@as(?[]const u8, null), a.connect_host);
    // request: CONNECT example.com:443
    const reqbytes = [_]u8{ 0x05, 0x01, 0x00, 0x03, 0x0b } ++ "example.com".* ++ [_]u8{ 0x01, 0xBB };
    a = s.feed(&reqbytes);
    try std.testing.expect(a.connect_host != null);
    try std.testing.expectEqualStrings("example.com", a.connect_host.?);
    try std.testing.expectEqual(@as(u16, 443), a.connect_port);
    try std.testing.expectEqualSlices(u8, &.{ 0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0 }, s.openedReply());
}

test "driver: pipelined greeting+request in one feed" {
    var s = Socks{};
    const bytes = [_]u8{ 0x05, 0x01, 0x00, 0x05, 0x01, 0x00, 0x01, 1, 2, 3, 4, 0x00, 0x50 };
    const a = s.feed(&bytes);
    // method reply first, then the connect is signalled (its reply comes
    // after the tunnel).
    try std.testing.expectEqualSlices(u8, &.{ 0x05, 0x00 }, a.reply);
    try std.testing.expect(a.connect_host != null);
    try std.testing.expectEqualStrings("1.2.3.4", a.connect_host.?);
    try std.testing.expectEqual(@as(u16, 80), a.connect_port);
}

test "driver: rejects auth-required greeting" {
    var s = Socks{};
    // only method 0x02 (user/pass) offered
    const a = s.feed(&.{ 0x05, 0x01, 0x02 });
    try std.testing.expectEqualSlices(u8, &.{ 0x05, 0xFF }, a.reply);
    try std.testing.expect(a.close);
}

test "driver: BIND command is refused" {
    var s = Socks{};
    _ = s.feed(&.{ 0x05, 0x01, 0x00 });
    const a = s.feed(&.{ 0x05, 0x02, 0x00, 0x01, 1, 2, 3, 4, 0x00, 0x50 });
    try std.testing.expect(a.close);
    try std.testing.expectEqual(@as(u8, @intFromEnum(socks5.Rep.cmd_not_supported)), a.reply[a.reply.len - 9]);
}

fn testSetNonBlocking(fd: c_int) !void {
    const flags = c.fcntl(fd, c.F_GETFL);
    try std.testing.expect(flags >= 0);
    try std.testing.expectEqual(@as(c_int, 0), c.fcntl(fd, c.F_SETFL, flags | c.O_NONBLOCK));
}

fn testDrainSocket(fd: c_int, bytes: *std.ArrayList(u8)) !bool {
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n > 0) {
            try bytes.appendSlice(std.testing.allocator, buf[0..@intCast(n)]);
            continue;
        }
        if (n == 0) return true;
        const e = std.posix.errno(n);
        if (e == .INTR) continue;
        if (e == .AGAIN) return false;
        return error.ReadFailed;
    }
}

test "transport: stalled reader preserves replies and tunnel bytes before close" {
    const t = std.testing;
    const a = t.allocator;
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer _ = c.close(pair[1]);
    try testSetNonBlocking(pair[0]);
    try testSetNonBlocking(pair[1]);
    const tiny: c_int = 1024;
    try t.expectEqual(@as(c_int, 0), c.setsockopt(pair[0], c.SOL_SOCKET, c.SO_SNDBUF, &tiny, @sizeOf(c_int)));
    var mux_pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&mux_pair));
    defer _ = c.close(mux_pair[1]);
    var conn = client.Conn{ .allocator = a, .fd = mux_pair[0], .proto = wire.PROTO_VERSION };
    defer conn.deinit();

    var bridge = Bridge.init(a);
    defer bridge.deinit();
    bridge.setConn(&conn);
    const s = &bridge.sessions[0];
    try s.local.open(pair[0], MAX_SESSION_OUT);

    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(a);
    const greeting = s.socks.feed(&.{ 0x05, 0x01, 0x00 }).reply;
    try expected.appendSlice(a, greeting);
    bridge.queueSession(s, greeting, false);
    const request = s.socks.feed(&.{ 0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1, 0x01, 0xbb });
    try t.expectEqualStrings("127.0.0.1", request.connect_host.?);
    const connected = s.socks.openedReply();
    try expected.appendSlice(a, connected);
    bridge.queueSession(s, connected, false);
    s.tunneled = true;
    s.local.chan = 9;

    const body = try a.alloc(u8, 512 * 1024);
    defer a.free(body);
    for (body, 0..) |*byte, i| byte.* = @truncate(i *% 131 +% 17);
    try expected.appendSlice(a, body);
    bridge.queueSession(s, body, false);
    try t.expect(s.active());
    try t.expect(s.local.pending() != 0);
    try t.expect(s.local.pending() <= MAX_SESSION_OUT);

    // A remote chan_close is ordered after every accepted chan_data byte.
    // While that close is pending, only writability can advance the session.
    bridge.closeAfterFlush(s);
    try t.expect(s.active());
    try t.expect(s.pollEvents(false) & c.POLLIN == 0);
    try t.expect(s.pollEvents(false) & c.POLLOUT != 0);

    var received: std.ArrayList(u8) = .empty;
    defer received.deinit(a);
    while (s.active()) {
        try t.expect(!try testDrainSocket(pair[1], &received));
        if (!s.active()) break;
        var pfd = c.struct_pollfd{ .fd = s.local.fd, .events = c.POLLOUT, .revents = 0 };
        try t.expect(c.poll(&pfd, 1, 1000) > 0);
        try t.expect(pfd.revents & c.POLLOUT != 0);
        bridge.flushSession(s);
    }
    while (!try testDrainSocket(pair[1], &received)) {
        var pfd = c.struct_pollfd{ .fd = pair[1], .events = c.POLLIN, .revents = 0 };
        try t.expect(c.poll(&pfd, 1, 1000) > 0);
    }
    try t.expectEqualSlices(u8, expected.items, received.items);
}

test "transport: queue limit closes the session without retaining memory" {
    const t = std.testing;
    const a = t.allocator;
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer _ = c.close(pair[1]);
    try testSetNonBlocking(pair[0]);
    var mux_pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&mux_pair));
    defer _ = c.close(mux_pair[1]);
    var conn = client.Conn{ .allocator = a, .fd = mux_pair[0], .proto = wire.PROTO_VERSION };
    defer conn.deinit();

    var bridge = Bridge.init(a);
    defer bridge.deinit();
    bridge.setConn(&conn);
    const s = &bridge.sessions[0];
    try s.local.open(pair[0], MAX_SESSION_OUT);
    const over_limit = try a.alloc(u8, MAX_SESSION_OUT + 1);
    defer a.free(over_limit);
    bridge.queueSession(s, over_limit, false);

    try t.expect(!s.active());
    try t.expectEqual(@as(usize, 0), s.local.out.items.len);
    try t.expectEqual(@as(usize, 0), s.local.out.capacity);
    var byte: [1]u8 = undefined;
    try t.expectEqual(@as(isize, 0), c.read(pair[1], &byte, byte.len));
}

test "transport: buffered daemon frames preserve connect-data-close order" {
    const t = std.testing;
    const a = t.allocator;
    var mux_pair: [2]c_int = undefined;
    var local_pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &mux_pair));
    errdefer {
        _ = c.close(mux_pair[0]);
        _ = c.close(mux_pair[1]);
    }
    try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &local_pair));
    defer _ = c.close(mux_pair[1]);
    defer _ = c.close(local_pair[1]);

    var conn = client.Conn{ .allocator = a, .fd = mux_pair[0] };
    defer conn.deinit();
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    bridge.setConn(&conn);
    const s = &bridge.sessions[0];
    s.* = .{ .req_id = 42 };
    try s.local.open(local_pair[0], MAX_SESSION_OUT);

    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(a);
    try wire.appendFrame(&stream, a, .stream_reply, "{\"req\":42,\"ok\":true,\"chan\":7}");
    var first = @as([(4 + 5)]u8, @splat(0));
    var first_header: [4]u8 = undefined;
    @memcpy(first[0..4], wire.putChanHeader(&first_header, 7));
    @memcpy(first[4..], "alpha");
    try wire.appendFrame(&stream, a, .chan_data, &first);
    var second = @as([(4 + 4)]u8, @splat(0));
    var second_header: [4]u8 = undefined;
    @memcpy(second[0..4], wire.putChanHeader(&second_header, 7));
    @memcpy(second[4..], "beta");
    try wire.appendFrame(&stream, a, .chan_data, &second);
    var close_header: [4]u8 = undefined;
    try wire.appendFrame(&stream, a, .chan_close, wire.putChanHeader(&close_header, 7));

    // Preloading several frames makes the regression deterministic: no fd
    // readiness recurs after the buffered batch is drained.
    try conn.rbuf.appendSlice(a, stream.items);
    try t.expect(bridge.pumpConn());
    try t.expect(!s.active());

    var received: std.ArrayList(u8) = .empty;
    defer received.deinit(a);
    try t.expect(try testDrainSocket(local_pair[1], &received));
    const success = socks5.connectReply(.ok);
    var expected: [success.len + 9]u8 = undefined;
    @memcpy(expected[0..success.len], &success);
    @memcpy(expected[success.len..], "alphabeta");
    try t.expectEqualSlices(u8, &expected, received.items);
}

test "transport: local tunnel EOF queues chan_close" {
    const t = std.testing;
    var mux_pair: [2]c_int = undefined;
    var local_pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&mux_pair));
    try t.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&local_pair));
    var conn = client.Conn{ .allocator = t.allocator, .fd = mux_pair[0], .proto = wire.PROTO_VERSION };
    defer conn.deinit();
    var daemon = client.Conn{ .allocator = t.allocator, .fd = mux_pair[1], .proto = wire.PROTO_VERSION };
    defer daemon.deinit();
    var bridge = Bridge.init(t.allocator);
    defer bridge.deinit();
    bridge.setConn(&conn);
    const s = &bridge.sessions[0];
    try s.local.open(local_pair[0], MAX_SESSION_OUT);
    s.local.chan = 31;
    s.tunneled = true;
    _ = c.close(local_pair[1]);

    bridge.pumpSession(s);
    try t.expect(!s.active());
    const frame = try daemon.recvExpectFor(&.{.chan_close}, 1000);
    defer frame.deinit(t.allocator);
    try t.expectEqual(@as(?u32, 31), wire.decodeChanId(frame.payload));
}

test "transport: gone and mux EOF stop the SOCKS bridge" {
    const t = std.testing;
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&pair));
    var conn = client.Conn{ .allocator = t.allocator, .fd = pair[0], .proto = wire.PROTO_VERSION };
    defer conn.deinit();
    var bridge = Bridge.init(t.allocator);
    defer bridge.deinit();
    bridge.setConn(&conn);
    try wire.appendFrame(&conn.rbuf, t.allocator, .gone, "");
    try t.expect(!bridge.drainConnFrames());
    _ = c.shutdown(pair[1], c.SHUT_RDWR);
    _ = c.close(pair[1]);
    try t.expect(!bridge.pumpConn());
}

fn testWakeupFailure() !platform.Wakeup {
    return error.TestWakeupFailure;
}

fn testRunAndStop(bridge: *Bridge) !void {
    const thread = try std.Thread.spawn(.{}, Bridge.run, .{bridge});
    _ = c.usleep(20_000);
    const start = clock.nowMs();
    bridge.requestStop();
    thread.join();
    try std.testing.expect(clock.nowMs() - start < 1_000);
}

const TestMuxPair = struct {
    conn: client.Conn,
    daemon: client.Conn,

    fn init(welcome: []const u8) !TestMuxPair {
        const a = std.testing.allocator;
        var pair: [2]c_int = undefined;
        try std.testing.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&pair));
        var daemon = client.Conn{ .allocator = a, .fd = pair[1] };
        errdefer daemon.deinit();

        // A fake daemon may queue its welcome before reading hello; the
        // socket still proves that Conn.probe emitted and consumed both.
        try daemon.sendFrame(.welcome, welcome);
        var conn = try client.Conn.probe(a, .{ .allocator = a, .fd = pair[0] });
        errdefer conn.deinit();
        const hello = try daemon.recvExpectFor(&.{.hello}, 1_000);
        hello.deinit(a);
        return .{ .conn = conn, .daemon = daemon };
    }

    fn deinit(self: *TestMuxPair) void {
        self.conn.deinit();
        self.daemon.deinit();
    }
};

fn testConnectBridge(port: u16) !c_int {
    const fd = platformSocket();
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);
    var sa = std.mem.zeroes(c.struct_sockaddr_in);
    sa.sin_family = c.AF_INET;
    sa.sin_port = std.mem.nativeToBig(u16, port);
    sa.sin_addr.s_addr = std.mem.nativeToBig(u32, c.INADDR_LOOPBACK);
    if (c.connect(fd, @ptrCast(&sa), @sizeOf(c.struct_sockaddr_in)) != 0)
        return error.ConnectFailed;
    return fd;
}

fn testWriteAll(fd: c_int, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        const n = if (comptime @hasDecl(c, "MSG_NOSIGNAL"))
            c.send(fd, data.ptr + off, data.len - off, c.MSG_NOSIGNAL)
        else
            c.write(fd, data.ptr + off, data.len - off);
        if (n > 0) {
            off += @intCast(n);
            continue;
        }
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        return error.WriteFailed;
    }
}

fn testReadExactFor(fd: c_int, out: []u8, timeout_ms: i64) !void {
    const deadline = clock.nowMs() + timeout_ms;
    var off: usize = 0;
    while (off < out.len) {
        const left = deadline - clock.nowMs();
        if (left <= 0) return error.Timeout;
        var pfd = c.struct_pollfd{ .fd = fd, .events = c.POLLIN, .revents = 0 };
        const polled = c.poll(&pfd, 1, @intCast(left));
        if (polled < 0 and std.posix.errno(polled) == .INTR) continue;
        if (polled <= 0) return error.Timeout;
        const n = c.read(fd, out.ptr + off, out.len - off);
        if (n > 0) {
            off += @intCast(n);
            continue;
        }
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        return error.UnexpectedEof;
    }
}

fn testExpectEofFor(fd: c_int, timeout_ms: i64) !void {
    const deadline = clock.nowMs() + timeout_ms;
    while (true) {
        const left = deadline - clock.nowMs();
        if (left <= 0) return error.Timeout;
        var pfd = c.struct_pollfd{ .fd = fd, .events = c.POLLIN, .revents = 0 };
        const polled = c.poll(&pfd, 1, @intCast(left));
        if (polled < 0 and std.posix.errno(polled) == .INTR) continue;
        if (polled <= 0) return error.Timeout;
        var byte: u8 = 0;
        const n = c.read(fd, &byte, 1);
        if (n == 0) return;
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        return error.UnexpectedData;
    }
}

test "transport: old daemon capability fails SOCKS CONNECT without stream_open" {
    const t = std.testing;
    var mux = try TestMuxPair.init("{\"proto\":6,\"negotiation\":1}");
    defer mux.deinit();
    try t.expect(!mux.conn.caps.stream_open);

    var bridge = Bridge.init(t.allocator);
    defer bridge.deinit();
    try bridge.listen(0);
    bridge.setConn(&mux.conn);
    const runner = try std.Thread.spawn(.{}, Bridge.run, .{&bridge});
    defer {
        bridge.requestStop();
        runner.join();
    }

    const local = try testConnectBridge(bridge.port);
    defer _ = c.close(local);
    const request = [_]u8{
        0x05, 0x01, 0x00,
        0x05, 0x01, 0x00,
        0x01, 127,  0,
        0,    1,    0x01,
        0xbb,
    };
    try testWriteAll(local, &request);
    var got: [12]u8 = undefined;
    try testReadExactFor(local, &got, 1_000);
    try t.expectEqualSlices(u8, &socks5.methodReply(true), got[0..2]);
    try t.expectEqualSlices(u8, &socks5.connectReply(.host_unreachable), got[2..]);
    try testExpectEofFor(local, 1_000);

    var pfd = c.struct_pollfd{ .fd = mux.daemon.fd, .events = c.POLLIN, .revents = 0 };
    try t.expectEqual(@as(c_int, 0), c.poll(&pfd, 1, 50));
}

test "transport: a public bridge asks only a daemon that can judge, and passes its refusal on" {
    const t = std.testing;
    const request = [_]u8{ 5, 1, 0, 5, 1, 0, 3, 9 } ++ "box.local".* ++ [_]u8{ 0, 80 };
    for ([_]bool{ false, true }) |judges| {
        var mux = try TestMuxPair.init(if (judges)
            "{\"proto\":6,\"negotiation\":1,\"stream_open\":true,\"stream_open_public\":true}"
        else
            "{\"proto\":6,\"negotiation\":1,\"stream_open\":true}");
        defer mux.deinit();
        var bridge = Bridge.init(t.allocator);
        defer bridge.deinit();
        bridge.public = true;
        try bridge.listen(0);
        bridge.setConn(&mux.conn);
        const runner = try std.Thread.spawn(.{}, Bridge.run, .{&bridge});
        defer {
            bridge.requestStop();
            runner.join();
        }
        const local = try testConnectBridge(bridge.port);
        defer _ = c.close(local);
        try testWriteAll(local, &request);
        if (judges) {
            const open = try mux.daemon.recvExpectFor(&.{.stream_open}, 1_000);
            defer open.deinit(t.allocator);
            try t.expect(std.mem.indexOf(u8, open.payload, "\"public\":true") != null);
            try mux.daemon.sendFrame(.stream_reply, "{\"req\":1,\"ok\":false,\"why\":\"" ++ wire.STREAM_NOT_PUBLIC ++ "\"}");
        }
        var got: [12]u8 = undefined;
        try testReadExactFor(local, &got, 1_000);
        try t.expectEqualSlices(u8, &socks5.connectReply(if (judges) .not_allowed else .host_unreachable), got[2..]);
        // The older daemon was never asked: it would have connected.
        var pfd = c.struct_pollfd{ .fd = mux.daemon.fd, .events = c.POLLIN, .revents = 0 };
        try t.expectEqual(@as(c_int, 0), c.poll(&pfd, 1, 50));
    }
}

test "transport: generic daemon error fails the pending SOCKS CONNECT" {
    const t = std.testing;
    var mux = try TestMuxPair.init("{\"proto\":6,\"negotiation\":1,\"stream_open\":true}");
    defer mux.deinit();
    try t.expect(mux.conn.caps.stream_open);

    var bridge = Bridge.init(t.allocator);
    defer bridge.deinit();
    try bridge.listen(0);
    bridge.setConn(&mux.conn);
    const runner = try std.Thread.spawn(.{}, Bridge.run, .{&bridge});
    defer {
        bridge.requestStop();
        runner.join();
    }

    const local = try testConnectBridge(bridge.port);
    defer _ = c.close(local);
    const request = [_]u8{
        0x05, 0x01, 0x00,
        0x05, 0x01, 0x00,
        0x01, 127,  0,
        0,    1,    0x01,
        0xbb,
    };
    try testWriteAll(local, &request);
    var greeting: [2]u8 = undefined;
    try testReadExactFor(local, &greeting, 1_000);
    try t.expectEqualSlices(u8, &socks5.methodReply(true), &greeting);
    const open = try mux.daemon.recvExpectFor(&.{.stream_open}, 1_000);
    open.deinit(t.allocator);
    try mux.daemon.sendFrame(.err, "{\"error\":\"unknown frame\"}");

    var failed: [10]u8 = undefined;
    try testReadExactFor(local, &failed, 1_000);
    try t.expectEqualSlices(u8, &socks5.connectReply(.host_unreachable), &failed);
    try testExpectEofFor(local, 1_000);
}

test "transport: capable daemon opens a successful stream" {
    const t = std.testing;
    var mux = try TestMuxPair.init("{\"proto\":6,\"negotiation\":1,\"stream_open\":true}");
    defer mux.deinit();
    try t.expect(mux.conn.caps.stream_open);

    var bridge = Bridge.init(t.allocator);
    defer bridge.deinit();
    try bridge.listen(0);
    bridge.setConn(&mux.conn);
    const runner = try std.Thread.spawn(.{}, Bridge.run, .{&bridge});
    defer {
        bridge.requestStop();
        runner.join();
    }

    const local = try testConnectBridge(bridge.port);
    defer _ = c.close(local);
    const request = [_]u8{
        0x05, 0x01, 0x00,
        0x05, 0x01, 0x00,
        0x01, 127,  0,
        0,    1,    0x01,
        0xbb,
    } ++ "early".*;
    try testWriteAll(local, &request);
    var greeting: [2]u8 = undefined;
    try testReadExactFor(local, &greeting, 1_000);
    try t.expectEqualSlices(u8, &socks5.methodReply(true), &greeting);

    const open = try mux.daemon.recvExpectFor(&.{.stream_open}, 1_000);
    defer open.deinit(t.allocator);
    const Open = struct { req: u32, host: []const u8, port: u16 };
    var parsed = try std.json.parseFromSlice(Open, t.allocator, open.payload, .{});
    defer parsed.deinit();
    try t.expectEqualStrings("127.0.0.1", parsed.value.host);
    try t.expectEqual(@as(u16, 443), parsed.value.port);
    const req_id = parsed.value.req;

    const chan: u32 = 17;
    var open_buf: [5]u8 = undefined;
    try mux.daemon.sendFrame(.chan_open, wire.encodeChanOpen(&open_buf, chan, .tcp_forward));
    var reply_buf: [96]u8 = undefined;
    const reply = try std.fmt.bufPrint(&reply_buf, "{{\"req\":{d},\"ok\":true,\"chan\":{d}}}", .{ req_id, chan });
    try mux.daemon.sendFrame(.stream_reply, reply);

    const early = try mux.daemon.recvExpectFor(&.{.chan_data}, 1_000);
    defer early.deinit(t.allocator);
    try t.expectEqual(chan, wire.decodeChanId(early.payload).?);
    try t.expectEqualStrings("early", early.payload[4..]);

    var data: [4 + "remote".len]u8 = undefined;
    var data_hdr: [4]u8 = undefined;
    @memcpy(data[0..4], wire.putChanHeader(&data_hdr, chan));
    @memcpy(data[4..], "remote");
    try mux.daemon.sendFrame(.chan_data, &data);
    var close_hdr: [4]u8 = undefined;
    try mux.daemon.sendFrame(.chan_close, wire.putChanHeader(&close_hdr, chan));

    var got: [10 + "remote".len]u8 = undefined;
    try testReadExactFor(local, &got, 1_000);
    try t.expectEqualSlices(u8, &socks5.connectReply(.ok), got[0..10]);
    try t.expectEqualStrings("remote", got[10..]);
    try testExpectEofFor(local, 1_000);
}

test "transport: wakeup setup failure closes the listener" {
    const t = std.testing;
    var bridge = Bridge.init(t.allocator);
    defer bridge.deinit();
    try t.expectError(error.TestWakeupFailure, bridge.listenUsing(0, testWakeupFailure));
    try t.expectEqual(@as(c_int, -1), bridge.listen_fd);
    try t.expectEqual(@as(u16, 0), bridge.port);
    try t.expect(bridge.stop == null);
}

test "transport: stop wakes an idle mux poll" {
    const t = std.testing;
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&pair));
    defer _ = c.close(pair[1]);
    var conn = client.Conn{ .allocator = t.allocator, .fd = pair[0] };
    defer conn.deinit();
    var bridge = Bridge.init(t.allocator);
    defer bridge.deinit();
    try bridge.listen(0);
    bridge.setConn(&conn);
    try testRunAndStop(&bridge);
}

test "transport: stop interrupts a partial mux header" {
    const t = std.testing;
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&pair));
    defer _ = c.close(pair[1]);
    var conn = client.Conn{ .allocator = t.allocator, .fd = pair[0] };
    defer conn.deinit();
    try conn.setNonBlockingChecked();
    var bridge = Bridge.init(t.allocator);
    defer bridge.deinit();
    try bridge.listen(0);
    bridge.setConn(&conn);

    const partial = [_]u8{ 5, 0 };
    try t.expectEqual(@as(isize, partial.len), c.write(pair[1], &partial, partial.len));
    try t.expect(bridge.pumpConn());
    try t.expectEqual(partial.len, conn.unread().len);
    try testRunAndStop(&bridge);
}

test "transport: stop interrupts mux-send backpressure" {
    const t = std.testing;
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&pair));
    defer _ = c.close(pair[1]);
    const tiny: c_int = 1024;
    try t.expectEqual(@as(c_int, 0), c.setsockopt(pair[0], c.SOL_SOCKET, c.SO_SNDBUF, &tiny, @sizeOf(c_int)));
    var conn = client.Conn{ .allocator = t.allocator, .fd = pair[0] };
    defer conn.deinit();
    try conn.setNonBlockingChecked();
    const payload = @as([(32 * 1024)]u8, @splat(0x5a));
    var attempts: usize = 0;
    while (conn.wbuf.items.len == 0 and attempts < 128) : (attempts += 1)
        try conn.queueFrame(.chan_data, &payload);
    try t.expect(conn.wbuf.items.len != 0);

    var bridge = Bridge.init(t.allocator);
    defer bridge.deinit();
    try bridge.listen(0);
    bridge.setConn(&conn);
    try testRunAndStop(&bridge);
}

test "transport: a stream_reply with no req cannot hijack a session mid-handshake" {
    // `StreamReply.req` defaults to 0 and a session that has not issued
    // its CONNECT yet still has `req_id == 0`. A garbled or buggy
    // `stream_reply` would otherwise mark it tunneled and write a
    // CONNECT success for a request the client never made.
    const t = std.testing;
    var mux = try TestMuxPair.init("{\"proto\":6,\"negotiation\":1,\"stream_open\":true}");
    defer mux.deinit();

    var bridge = Bridge.init(t.allocator);
    defer bridge.deinit();
    try bridge.listen(0);
    bridge.setConn(&mux.conn);
    const runner = try std.Thread.spawn(.{}, Bridge.run, .{&bridge});
    defer {
        bridge.requestStop();
        runner.join();
    }

    const local = try testConnectBridge(bridge.port);
    defer _ = c.close(local);
    // Greeting only: the session is active, pre-CONNECT, req_id 0.
    try testWriteAll(local, &.{ 0x05, 0x01, 0x00 });
    var greeting: [2]u8 = undefined;
    try testReadExactFor(local, &greeting, 1_000);
    try t.expectEqualSlices(u8, &socks5.methodReply(true), &greeting);

    try mux.daemon.sendFrame(.stream_reply, "{\"ok\":true,\"chan\":9}");

    var pfd = c.struct_pollfd{ .fd = local, .events = c.POLLIN, .revents = 0 };
    try t.expectEqual(@as(c_int, 0), c.poll(&pfd, 1, 200));
    // Nobody waits for that connection, so the daemon is told to end it.
    const close = try mux.daemon.recvExpectFor(&.{.chan_close}, 1_000);
    defer close.deinit(t.allocator);
    try t.expectEqual(@as(?u32, 9), wire.decodeChanId(close.payload));
}

test "transport: a tunnel write that cannot be queued closes the session" {
    // Dropping relayed bytes corrupts the tunnelled TCP stream with no
    // error at either peer, so the session ends instead.
    const t = std.testing;
    var failing = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    const a = failing.allocator();

    var mux_pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&mux_pair));
    defer _ = c.close(mux_pair[1]);
    var conn = client.Conn{ .allocator = a, .fd = mux_pair[0] };
    defer conn.deinit();

    var session_pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&session_pair));
    defer _ = c.close(session_pair[1]);

    var bridge = Bridge.init(a);
    defer bridge.deinit();
    bridge.setConn(&conn);
    const s = &bridge.sessions[0];
    try s.local.open(session_pair[0], MAX_SESSION_OUT);
    s.local.chan = 9;
    s.tunneled = true;

    bridge.sendChanData(s, "tunnelled bytes");
    try t.expect(!s.active());
}

const TestEgressConnector = struct {
    var fd: std.atomic.Value(c_int) = .init(-1);

    fn connect(allocator: std.mem.Allocator, _: ?[]const u8) ?client.Conn {
        const owned = fd.swap(-1, .acq_rel);
        if (owned < 0) return null;
        return .{ .allocator = allocator, .fd = owned, .caps = .{ .stream_open = true } };
    }
};

/// `Egress.worker` releases the reference `spawn` takes, so this stands
/// in for `spawn` with a handle the test can join — `close` no longer
/// joins, and test teardown must stay deterministic.
fn testSpawnJoinable(egress: *Egress) !std.Thread {
    _ = egress.refs.fetchAdd(1, .acq_rel);
    return std.Thread.spawn(.{}, Egress.worker, .{egress}) catch |err| {
        egress.release();
        return err;
    };
}

test "egress close interrupts the published mux endpoint" {
    const t = std.testing;
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&pair));
    defer _ = c.close(pair[1]);
    TestEgressConnector.fd.store(pair[0], .release);
    const egress = Egress.create(t.allocator, "test", TestEgressConnector.connect) orelse
        return error.TestUnexpectedResult;
    var closed = false;
    defer if (!closed) egress.close();
    const thread = try testSpawnJoinable(egress);
    defer thread.join();
    const deadline = clock.nowMs() + 1_000;
    while (egress.cancel.fd.load(.acquire) < 0 and clock.nowMs() < deadline)
        _ = c.usleep(1_000);
    try t.expect(egress.cancel.fd.load(.acquire) >= 0);

    const start = clock.nowMs();
    egress.close();
    closed = true;
    try t.expect(clock.nowMs() - start < 1_000);
    var byte: u8 = 0;
    try t.expectEqual(@as(isize, 0), c.read(pair[1], &byte, 1));
}

/// A connect to a host that is not answering: it blocks, and nothing
/// published to `cancel` can interrupt it.
var test_connect_entered = std.atomic.Value(bool).init(false);
var test_connect_until = std.atomic.Value(i64).init(0);

fn testBlockingConnect(_: std.mem.Allocator, _: ?[]const u8) ?client.Conn {
    test_connect_entered.store(true, .release);
    while (clock.nowMs() < test_connect_until.load(.acquire)) _ = c.usleep(2_000);
    return null;
}

test "closing an egress parked in its connect does not wait for the connect" {
    // Deleting an egress container while its host is unreachable used to
    // join a worker that had not published a cancellable fd yet, from the
    // GTK main thread: the whole GUI froze for the connect timeout.
    const t = std.testing;
    const egress = Egress.create(t.allocator, "test", testBlockingConnect) orelse
        return error.TestUnexpectedResult;
    test_connect_entered.store(false, .release);
    test_connect_until.store(clock.nowMs() + 800, .release);
    const thread = try testSpawnJoinable(egress);
    defer thread.join();
    while (!test_connect_entered.load(.acquire)) _ = c.usleep(1_000);

    const start = clock.nowMs();
    egress.close();
    try t.expect(clock.nowMs() - start < 300);
}

/// Hands out the near ends of two socketpairs, one per dial.
const TestRedialer = struct {
    var fds: [2]c_int = .{ -1, -1 };
    var dials: std.atomic.Value(u32) = .init(0);

    fn connect(allocator: std.mem.Allocator, _: ?[]const u8) ?client.Conn {
        const n = dials.fetchAdd(1, .acq_rel);
        // The host is down for the second one.
        if (n == 1 or n > 2) return null;
        return .{ .allocator = allocator, .fd = fds[n / 2], .caps = .{ .stream_open = true } };
    }
};

test "a bridge that redials keeps its port and reaches a daemon that came back" {
    const t = std.testing;
    var first: [2]c_int = undefined;
    var second: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&first));
    try t.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&second));
    defer _ = c.close(second[1]);
    TestRedialer.fds = .{ first[0], second[0] };
    TestRedialer.dials.store(0, .release);
    const egress = Egress.create(t.allocator, "test", TestRedialer.connect) orelse return error.TestUnexpectedResult;
    egress.redial = true;
    const thread = try testSpawnJoinable(egress);
    var closed = false;
    defer thread.join();
    defer if (!closed) egress.close();
    const port = egress.port();
    const deadline = clock.nowMs() + 5_000;
    while (egress.cancel.fd.load(.acquire) < 0 and clock.nowMs() < deadline) _ = c.usleep(1_000);

    // The daemon ends. Nobody dials it before somebody needs it.
    _ = c.close(first[1]);
    while (egress.cancel.fd.load(.acquire) >= 0 and clock.nowMs() < deadline) _ = c.usleep(1_000);
    try t.expect(egress.isServing());
    try t.expectEqual(@as(u32, 1), TestRedialer.dials.load(.acquire));

    // Still down: the client is hung up on, not left waiting.
    const early = try testConnectBridge(port);
    defer _ = c.close(early);
    try testExpectEofFor(early, 5_000);
    try t.expectEqual(@as(u32, 2), TestRedialer.dials.load(.acquire));

    // Back again: the same port, and the client that waits is served. One
    // that connects while the others are still being hung up on is as well.
    var greeting: [2]u8 = undefined;
    const back = clock.nowMs() + 5_000;
    while (true) {
        const late = try testConnectBridge(port);
        defer _ = c.close(late);
        const served = if (testWriteAll(late, &.{ 5, 1, 0 })) testReadExactFor(late, &greeting, 5_000) else |err| err;
        if (served) break else |err| if (clock.nowMs() > back) return err;
    }
    try t.expectEqualSlices(u8, &socks5.methodReply(true), &greeting);
    try t.expectEqual(@as(u32, 3), TestRedialer.dials.load(.acquire));
    egress.close();
    closed = true;
}
