//! The proxy a `--public-only` helper puts ALL of Chromium's traffic
//! through, so that nothing it loads can come from a private network.
//!
//! It is Chromium's process-wide proxy (`cefargs.appendRoute`), not a
//! per-request check, because the checks CEF offers miss lanes (a service
//! worker's requests, WebSockets, the browser's own) and see a name, never
//! the address behind it. Through a proxy every lane arrives here with its
//! host name still unresolved, and WebRTC has no UDP at all
//! (`disable_non_proxied_udp`).
//!
//! Two ways out, fixed at start:
//! - none given: this process resolves the name, judges every address and
//!   connects to one that passed (`util/publicdial.zig`), per connection;
//! - `--proxy socks5://...`, the `via:` bridge of `ipc/socksbridge.zig`:
//!   the name goes on unresolved and the daemon at the far end judges it
//!   on ITS host (`stream_open` `public`). A refusal comes back as SOCKS
//!   reply 2, so both ways out are counted alike.
//!
//! Threads: one that accepts and one per connection, all blocking and none
//! touching CEF. `Ledger` is what the browser's IO and main threads ask why
//! a load failed: Chromium only ever says that the proxy refused.

const std = @import("std");
const c = @import("cbindings");
const clock = @import("../util/clock.zig");
const platform = @import("../util/platform.zig");
const publicaddr = @import("../util/publicaddr.zig");
const publicdial = @import("../util/publicdial.zig");
const SpinLock = @import("../util/spinlock.zig").SpinLock;
const socks5 = @import("../ipc/socks5.zig");
const webroute = @import("route.zig");

/// Connections at once; the next waits until one ends. One page was seen
/// to hold 177 through a proxy, and every view of the helper adds its own.
const MAX_CONNS = 1024;
const CONNECT_MS = 30_000;
/// The far daemon connects without waiting, so its answer is quick unless
/// its name server is not.
const UPSTREAM_REPLY_MS = 60_000;
const HANDSHAKE_MS = 30_000;
/// How long a tunnel outlives the browser's end of it, for what is still on
/// its way out. A server that never closes would otherwise keep the slot, and
/// a page that gives up on enough of them would leave none for anybody.
const LINGER_MS = if (@import("builtin").is_test) 300 else 2_000;
/// Darwin's poll does not notice a hang-up that comes while it waits when
/// bytes lie unread; the next poll sees it.
const LOOK_AGAIN_MS = 500;
/// The C library's resolver runs on it.
const STACK = 1 << 20;

pub const Proxy = struct {
    lfd: c_int = -1,
    port: u16 = 0,
    url_buf: [32]u8 = undefined,
    url_len: usize = 0,
    /// Where names are resolved instead of here (host, port).
    up_host: [webroute.MAX_PROXY_URL]u8 = undefined,
    up_host_len: usize = 0,
    up_port: u16 = 0,
    live: std.atomic.Value(u32) = .init(0),
    ledger: Ledger = .{},
    dial: *const fn (host: []const u8, port: u16, timeout_ms: i64, asker: c_int) publicdial.Dialed = publicdial.dial,

    /// Bind the loopback listener, so that its port can go on Chromium's
    /// command line. `upstream` is a `--proxy` value, "" for none.
    pub fn listen(self: *Proxy, upstream: []const u8) !void {
        if (upstream.len != 0) {
            const up = webroute.ProxyUrl.parseChromium(upstream) orelse return error.BadUpstream;
            // Only a SOCKS5 answer says WHY a connection was refused.
            if (up.scheme != .socks5h) return error.BadUpstream;
            const host = std.mem.trim(u8, up.host, "[]");
            @memcpy(self.up_host[0..host.len], host);
            self.up_host_len = host.len;
            self.up_port = up.port;
        }
        const fd = platform.socketCloexec(c.AF_INET, c.SOCK_STREAM, 0);
        if (fd < 0) return error.SocketFailed;
        errdefer _ = c.close(fd);
        var sa = std.mem.zeroes(c.struct_sockaddr_in);
        sa.sin_family = c.AF_INET;
        sa.sin_addr.s_addr = std.mem.nativeToBig(u32, c.INADDR_LOOPBACK);
        var len: c.socklen_t = @sizeOf(c.struct_sockaddr_in);
        if (c.bind(fd, @ptrCast(&sa), len) != 0) return error.BindFailed;
        if (c.listen(fd, 512) != 0) return error.ListenFailed;
        if (c.getsockname(fd, @ptrCast(&sa), &len) != 0) return error.GetsocknameFailed;
        self.lfd = fd;
        self.port = std.mem.bigToNative(u16, sa.sin_port);
        self.url_len = (try std.fmt.bufPrint(&self.url_buf, "socks5://127.0.0.1:{d}", .{self.port})).len;
    }

    /// This proxy as Chromium's `--proxy-server` spells it.
    pub fn url(self: *const Proxy) []const u8 {
        return self.url_buf[0..self.url_len];
    }

    /// Start serving. `self` must outlive the process's network traffic.
    pub fn start(self: *Proxy) !void {
        const t = try std.Thread.spawn(.{ .stack_size = STACK }, acceptLoop, .{self});
        t.detach();
    }

    fn acceptLoop(self: *Proxy) void {
        while (true) {
            while (self.live.load(.acquire) >= MAX_CONNS) _ = c.usleep(10_000);
            const fd = c.accept(self.lfd, null, null);
            if (fd < 0) {
                switch (std.posix.errno(fd)) {
                    .INTR, .CONNABORTED => continue,
                    // Out of descriptors or memory: later may be better.
                    .MFILE, .NFILE, .NOBUFS, .NOMEM => {
                        _ = c.usleep(50_000);
                        continue;
                    },
                    else => return,
                }
            }
            _ = c.fcntl(fd, c.F_SETFD, c.FD_CLOEXEC);
            _ = self.live.fetchAdd(1, .acq_rel);
            const t = std.Thread.spawn(.{ .stack_size = STACK }, serve, .{ self, fd }) catch {
                _ = self.live.fetchSub(1, .acq_rel);
                _ = c.close(fd);
                continue;
            };
            t.detach();
        }
    }

    fn serve(self: *Proxy, fd: c_int) void {
        defer _ = self.live.fetchSub(1, .acq_rel);
        defer _ = c.close(fd);
        noSigpipe(fd);
        var socks: socks5.Socks = .{};
        const act = greet(fd, &socks) orelse return;
        const host = act.connect_host orelse return;

        var up: c_int = -1;
        var verdict: Verdict = .connected;
        if (self.up_host_len == 0) {
            switch (self.dial(host, act.connect_port, CONNECT_MS, fd)) {
                .fd => |got| up = got,
                .failed => |why| verdict = switch (why) {
                    .not_public => .not_public,
                    .unresolved => .unresolved,
                    .refused => .refused,
                    .timed_out => .timed_out,
                    .unreachable_host => .unreachable_host,
                },
            }
        } else if (self.throughUpstream(host, act.connect_port, fd)) |got| {
            up = got;
        } else |err| verdict = switch (err) {
            error.NotPublic => .not_public,
            error.Unreachable => .unreachable_host,
        };
        // Before the answer: whoever hears of the failure looks here.
        self.ledger.note(host, act.connect_port, verdict, clock.nowMs());
        if (up < 0) {
            _ = sendAll(fd, socks.failedReply(switch (verdict) {
                .not_public => .not_allowed,
                .refused => .conn_refused,
                .timed_out => .ttl_expired,
                else => .host_unreachable,
            }));
            return;
        }
        defer _ = c.close(up);
        noSigpipe(up);
        if (!sendAll(fd, socks.openedReply())) return;
        if (!sendAll(up, socks.pretunnelBytes())) return;
        relay(fd, up);
    }

    /// A tunnel to `host` through the upstream proxy, which judges it; given
    /// up when the browser at `asker` hangs up.
    fn throughUpstream(self: *Proxy, host: []const u8, port: u16, asker: c_int) error{ NotPublic, Unreachable }!c_int {
        // A private address needs no second opinion, and the far end is
        // not asked to spell one out.
        if (publicaddr.ipLiteral(host)) |ip| if (!publicaddr.isPublic(ip)) return error.NotPublic;
        if (host.len > 255) return error.Unreachable;
        const fd = connectTo(self.up_host[0..self.up_host_len], self.up_port) orelse return error.Unreachable;
        errdefer _ = c.close(fd);
        noSigpipe(fd);
        if (!sendAll(fd, &.{ 5, 1, 0 })) return error.Unreachable;
        var buf: [262]u8 = undefined;
        if (!recvAll(fd, buf[0..2], HANDSHAKE_MS, asker) or buf[0] != 5 or buf[1] != 0) return error.Unreachable;
        buf[0..5].* = .{ 5, 1, 0, 3, @intCast(host.len) };
        @memcpy(buf[5..][0..host.len], host);
        std.mem.writeInt(u16, buf[5 + host.len ..][0..2], port, .big);
        if (!sendAll(fd, buf[0 .. 7 + host.len])) return error.Unreachable;
        if (!recvAll(fd, buf[0..4], UPSTREAM_REPLY_MS, asker) or buf[0] != 5) return error.Unreachable;
        if (buf[1] == @intFromEnum(socks5.Rep.not_allowed)) return error.NotPublic;
        if (buf[1] != @intFromEnum(socks5.Rep.ok)) return error.Unreachable;
        const rest: usize = switch (buf[3]) {
            1 => 4,
            4 => 16,
            3 => blk: {
                if (!recvAll(fd, buf[4..5], HANDSHAKE_MS, asker)) return error.Unreachable;
                break :blk buf[4];
            },
            else => return error.Unreachable,
        };
        if (!recvAll(fd, buf[0 .. rest + 2], HANDSHAKE_MS, asker)) return error.Unreachable;
        return fd;
    }
};

/// What became of one connection.
pub const Verdict = enum(u8) {
    connected,
    /// Its name has no public address, or it is a private one.
    not_public,
    unresolved,
    refused,
    timed_out,
    unreachable_host,

    /// Chromium's own net error for the same failure, which its report of
    /// a proxied connection hides; 0 where that report says enough.
    pub fn netError(self: Verdict) i32 {
        return switch (self) {
            .connected, .not_public => 0,
            .unresolved => -105,
            .refused => -102,
            .timed_out => -118,
            .unreachable_host => -109,
        };
    }
};

/// The latest connections and what became of each, by the host and port the
/// page asked for. Written by the connection threads.
pub const Ledger = struct {
    lock: SpinLock = .{},
    /// Enough for every connection at once: a failure pushed out before
    /// Chromium reports it would go without its reason.
    rows: [MAX_CONNS]Row = @splat(.{}),
    next: usize = 0,
    connections: u32 = 0,
    not_public: u32 = 0,

    const Row = struct { hash: u64 = 0, port: u16 = 0, at_ms: i64 = 0, verdict: Verdict = .connected };

    fn note(self: *Ledger, host: []const u8, port: u16, verdict: Verdict, now_ms: i64) void {
        const hash = keyOf(host);
        self.lock.lock();
        defer self.lock.unlock();
        self.connections +%= 1;
        if (verdict == .connected) return;
        if (verdict == .not_public) self.not_public +%= 1;
        self.rows[self.next % self.rows.len] = .{ .hash = hash, .port = port, .at_ms = now_ms, .verdict = verdict };
        self.next +%= 1;
    }

    /// Why a load of `host`:`port` that began at `since_ms` failed; null
    /// when no connection to it did.
    pub fn failure(self: *Ledger, host: []const u8, port: u16, since_ms: i64) ?Verdict {
        const hash = keyOf(host);
        self.lock.lock();
        defer self.lock.unlock();
        var best: ?Row = null;
        for (self.rows) |r| {
            if (r.verdict == .connected or r.hash != hash or r.port != port or r.at_ms < since_ms) continue;
            if (best == null or r.at_ms >= best.?.at_ms) best = r;
        }
        return if (best) |r| r.verdict else null;
    }

    pub fn totals(self: *Ledger) struct { connections: u32, not_public: u32 } {
        self.lock.lock();
        defer self.lock.unlock();
        return .{ .connections = self.connections, .not_public = self.not_public };
    }

    /// A url writes an IPv6 host in brackets, a SOCKS request does not.
    fn keyOf(host: []const u8) u64 {
        var h = std.hash.Wyhash.init(0);
        for (std.mem.trim(u8, host, "[]")) |ch| h.update(&.{std.ascii.toLower(ch)});
        return h.final();
    }
};

/// The greeting and the request, answered up to the point where the tunnel
/// must be opened; null when the peer left or asked for anything else.
fn greet(fd: c_int, socks: *socks5.Socks) ?socks5.Action {
    var buf: [512]u8 = undefined;
    while (true) {
        const n = recvSome(fd, &buf, HANDSHAKE_MS, -1);
        if (n == 0) return null;
        const act = socks.feed(buf[0..n]);
        if (act.reply.len != 0 and !sendAll(fd, act.reply)) return null;
        if (act.close) return null;
        if (act.connect_host != null) return act;
    }
}

/// Copy both ways until both sides have ended, or `LINGER_MS` after the
/// `browser` has. A side that ends its half ends that half at the other, so
/// a request can close before its answer.
/// Each way has its own buffer and waits on nothing but itself: with one,
/// a server that answers before it has read the request would block both.
fn relay(browser: c_int, server: c_int) void {
    const Way = struct {
        from: c_int,
        to: c_int,
        buf: [32 * 1024]u8 = undefined,
        at: usize = 0,
        len: usize = 0,
        ended: bool = false,

        fn wants(self: *const @This(), fd: c_int) c_short {
            if (self.len != 0) return if (fd == self.to) c.POLLOUT else 0;
            return if (fd == self.from and !self.ended) c.POLLIN else 0;
        }

        fn done(self: *const @This()) bool {
            return self.ended and self.len == 0;
        }

        /// False when the tunnel is broken.
        fn step(self: *@This()) bool {
            if (self.len == 0 and !self.ended) {
                const n = c.recv(self.from, &self.buf, self.buf.len, 0);
                if (n < 0) return again(n);
                if (n == 0) {
                    self.ended = true;
                    _ = c.shutdown(self.to, c.SHUT_WR);
                    return true;
                }
                self.at = 0;
                self.len = @intCast(n);
            }
            if (self.len == 0) return true;
            const n = c.send(self.to, self.buf[self.at..].ptr, self.len, send_flags);
            if (n < 0) return again(n);
            self.at += @intCast(n);
            self.len -= @intCast(n);
            return true;
        }

        fn again(n: isize) bool {
            return switch (std.posix.errno(n)) {
                .INTR, .AGAIN => true,
                else => false,
            };
        }
    };
    const sides = [2]c_int{ browser, server };
    var ways = [2]Way{ .{ .from = browser, .to = server }, .{ .from = server, .to = browser } };
    for (sides) |fd| {
        const flags = c.fcntl(fd, c.F_GETFL);
        if (c.fcntl(fd, c.F_SETFL, flags | c.O_NONBLOCK) < 0) return;
    }
    var leave_by: ?i64 = null;
    while (true) {
        var fds: [2]c.struct_pollfd = undefined;
        for (sides, &fds) |fd, *p| {
            const events = ways[0].wants(fd) | ways[1].wants(fd);
            // One nothing is wanted of is left out: its hang-up would wake
            // every poll. The browser's first one is waited for, also while
            // the server reads nothing and so nothing more is read here.
            const watched = fd == browser and leave_by == null;
            p.* = .{ .fd = if (events == 0 and !watched) -1 else fd, .events = events | (if (watched) publicdial.hung_up else 0), .revents = 0 };
        }
        if (ways[0].done() and ways[1].done()) return;
        const unheard = platform.is_macos and leave_by == null and fds[0].events & c.POLLIN == 0;
        const wait: c_int = if (leave_by) |at| @intCast(std.math.clamp(at - clock.nowMs(), 0, LINGER_MS)) else if (unheard) LOOK_AGAIN_MS else -1;
        const r = c.poll(&fds, 2, wait);
        if (r < 0 and std.posix.errno(r) == .INTR) continue;
        if (r == 0 and leave_by == null) continue;
        if (r <= 0) return;
        if (leave_by == null and fds[0].revents & (publicdial.hung_up | c.POLLHUP | c.POLLERR) != 0) leave_by = clock.nowMs() + LINGER_MS;
        for (&ways) |*w| if (!w.step()) return;
        if (leave_by == null and ways[0].ended) leave_by = clock.nowMs() + LINGER_MS;
    }
}

const send_flags: c_int = if (@hasDecl(c, "MSG_NOSIGNAL")) c.MSG_NOSIGNAL else 0;

/// The bytes that came, 0 for none: the peer ended, the time ran out, or
/// whoever the answer is for (`asker`, -1 for nobody) hung up.
fn recvSome(fd: c_int, buf: []u8, timeout_ms: c_int, asker: c_int) usize {
    var p = [2]c.struct_pollfd{
        .{ .fd = fd, .events = c.POLLIN, .revents = 0 },
        .{ .fd = asker, .events = publicdial.hung_up, .revents = 0 },
    };
    if (c.poll(&p, 2, timeout_ms) <= 0 or p[0].revents == 0) return 0;
    const n = c.recv(fd, buf.ptr, buf.len, 0);
    return if (n > 0) @intCast(n) else 0;
}

fn recvAll(fd: c_int, buf: []u8, timeout_ms: c_int, asker: c_int) bool {
    var got: usize = 0;
    while (got < buf.len) {
        const n = recvSome(fd, buf[got..], timeout_ms, asker);
        if (n == 0) return false;
        got += n;
    }
    return true;
}

fn sendAll(fd: c_int, bytes: []const u8) bool {
    var sent: usize = 0;
    while (sent < bytes.len) {
        const n = c.send(fd, bytes[sent..].ptr, bytes.len - sent, send_flags);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) return false;
        sent += @intCast(n);
    }
    return true;
}

/// Darwin has no MSG_NOSIGNAL; there the socket says it.
fn noSigpipe(fd: c_int) void {
    if (comptime !platform.is_macos) return;
    var one: c_int = 1;
    _ = c.setsockopt(fd, c.SOL_SOCKET, c.SO_NOSIGPIPE, &one, @sizeOf(c_int));
}

/// The upstream proxy is an address this process was started with.
fn connectTo(host: []const u8, port: u16) ?c_int {
    var hostz: [webroute.MAX_PROXY_URL + 1]u8 = undefined;
    @memcpy(hostz[0..host.len], host);
    hostz[host.len] = 0;
    var portz: [8]u8 = undefined;
    const ports = std.fmt.bufPrintSentinel(&portz, "{d}", .{port}, 0) catch return null;
    var hints = std.mem.zeroes(c.struct_addrinfo);
    hints.ai_socktype = c.SOCK_STREAM;
    var res: ?*c.struct_addrinfo = null;
    if (c.getaddrinfo(&hostz, ports.ptr, &hints, &res) != 0) return null;
    defer c.freeaddrinfo(res);
    var ai = res;
    while (ai) |a| : (ai = a.ai_next) {
        const fd = platform.socketCloexec(a.ai_family, a.ai_socktype, a.ai_protocol);
        if (fd < 0) continue;
        if (c.connect(fd, a.ai_addr, a.ai_addrlen) == 0) return fd;
        _ = c.close(fd);
    }
    return null;
}

// ---------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------

/// They outlive the test: a connection's thread still counts itself out
/// after its peer has gone.
const TestProxies = struct {
    var refusing: Proxy = .{};
    var near: Proxy = .{ .dial = TestNet.dial };
    var far: Proxy = .{};
};

/// A page's side of one SOCKS conversation against `p`.
fn testAsk(p: *const Proxy, host: []const u8, port: u16) !struct { fd: c_int, rep: u8 } {
    const fd = connectTo("127.0.0.1", p.port) orelse return error.ConnectFailed;
    errdefer _ = c.close(fd);
    var req: [262]u8 = undefined;
    req[0..5].* = .{ 5, 1, 0, 3, @intCast(host.len) };
    @memcpy(req[5..][0..host.len], host);
    std.mem.writeInt(u16, req[5 + host.len ..][0..2], port, .big);
    if (!sendAll(fd, &.{ 5, 1, 0 })) return error.SendFailed;
    var got: [10]u8 = undefined;
    if (!recvAll(fd, got[0..2], 5_000, -1)) return error.NoGreeting;
    if (!sendAll(fd, req[0 .. 7 + host.len])) return error.SendFailed;
    if (!recvAll(fd, &got, 5_000, -1)) return error.NoReply;
    return .{ .fd = fd, .rep = got[1] };
}

test "publicproxy: private names and addresses are refused, counted and named" {
    const t = std.testing;
    const p = &TestProxies.refusing;
    try p.listen("");
    try p.start();
    const before = clock.nowMs();
    for ([_][]const u8{ "127.0.0.1", "localhost", "10.0.0.1", "169.254.169.254" }) |host| {
        const got = try testAsk(p, host, p.port);
        _ = c.close(got.fd);
        try t.expectEqual(@intFromEnum(socks5.Rep.not_allowed), got.rep);
        try t.expectEqual(Verdict.not_public, p.ledger.failure(host, p.port, before).?);
    }
    const totals = p.ledger.totals();
    try t.expectEqual(@as(u32, 4), totals.connections);
    try t.expectEqual(@as(u32, 4), totals.not_public);
    try t.expect(p.ledger.failure("localhost", p.port +% 1, before) == null);
    try t.expect(p.ledger.failure("localhost", p.port, clock.nowMs() + 1_000) == null);
}

/// Stands in for a public server, and for a name that turns private: every
/// lookup of `rebind.test` after the first is refused.
const TestNet = struct {
    var port: u16 = 0;
    var lookups: std.atomic.Value(u32) = .init(0);
    var over: std.atomic.Value(bool) = .init(false);

    fn dial(host: []const u8, _: u16, _: i64, _: c_int) publicdial.Dialed {
        if (std.mem.eql(u8, host, "rebind.test") and lookups.fetchAdd(1, .acq_rel) > 0) return .{ .failed = .not_public };
        if (std.mem.eql(u8, host, "gone.test")) return .{ .failed = .unresolved };
        return .{ .fd = connectTo("127.0.0.1", port) orelse return .{ .failed = .refused } };
    }

    /// Echo one connection's bytes until its end, then close.
    fn echo(lfd: c_int) void {
        while (true) {
            const fd = c.accept(lfd, null, null);
            if (fd < 0) return;
            defer _ = c.close(fd);
            if (over.load(.acquire)) return;
            var buf: [256]u8 = undefined;
            while (true) {
                const n = recvSome(fd, &buf, 5_000, -1);
                if (n == 0 or !sendAll(fd, buf[0..n])) break;
            }
        }
    }

    /// End `echo` with a connection: shutting a listener down wakes its
    /// `accept` on Linux only.
    fn stop(echoing: std.Thread) void {
        over.store(true, .release);
        if (connectTo("127.0.0.1", port)) |fd| _ = c.close(fd);
        echoing.join();
    }
};

test "publicproxy: every connection is judged anew, here and through an upstream" {
    const t = std.testing;
    var server = Proxy{};
    try server.listen("");
    TestNet.port = server.port;
    TestNet.lookups.store(0, .release);
    TestNet.over.store(false, .release);
    const echo = try std.Thread.spawn(.{}, TestNet.echo, .{server.lfd});
    defer {
        TestNet.stop(echo);
        _ = c.close(server.lfd);
    }

    const near = &TestProxies.near;
    try near.listen("");
    try near.start();
    const first = try testAsk(near, "rebind.test", 80);
    try t.expectEqual(@intFromEnum(socks5.Rep.ok), first.rep);
    try t.expect(sendAll(first.fd, "hello"));
    // The end of the request must not cut the answer.
    _ = c.shutdown(first.fd, c.SHUT_WR);
    var got: [5]u8 = undefined;
    try t.expect(recvAll(first.fd, &got, 5_000, -1));
    try t.expectEqualStrings("hello", &got);
    try t.expectEqual(@as(usize, 0), recvSome(first.fd, &got, 5_000, -1));
    _ = c.close(first.fd);
    const second = try testAsk(near, "rebind.test", 80);
    _ = c.close(second.fd);
    try t.expectEqual(@intFromEnum(socks5.Rep.not_allowed), second.rep);
    const gone = try testAsk(near, "gone.test", 443);
    _ = c.close(gone.fd);
    try t.expectEqual(@intFromEnum(socks5.Rep.host_unreachable), gone.rep);
    try t.expectEqual(@as(i32, -105), near.ledger.failure("GONE.test", 443, 0).?.netError());

    // Through an upstream the name is judged there, and its refusal is
    // told from a failure to connect.
    TestNet.lookups.store(0, .release);
    var url_buf: [64]u8 = undefined;
    const far = &TestProxies.far;
    try far.listen(try std.fmt.bufPrint(&url_buf, "{s}", .{near.url()}));
    try far.start();
    const ok = try testAsk(far, "rebind.test", 80);
    _ = c.close(ok.fd);
    try t.expectEqual(@intFromEnum(socks5.Rep.ok), ok.rep);
    const refused = try testAsk(far, "rebind.test", 80);
    _ = c.close(refused.fd);
    try t.expectEqual(@intFromEnum(socks5.Rep.not_allowed), refused.rep);
    const literal = try testAsk(far, "192.168.1.1", 80);
    _ = c.close(literal.fd);
    try t.expectEqual(@intFromEnum(socks5.Rep.not_allowed), literal.rep);
    try t.expectEqual(@as(u32, 2), far.ledger.totals().not_public);
}

test "publicproxy: a tunnel ends with the browser, whatever the server does" {
    const t = std.testing;
    // The server never closes; the second one does not even read.
    for ([_]bool{ true, false }) |reads| {
        var left: [2]c_int = undefined;
        var right: [2]c_int = undefined;
        try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &left));
        try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &right));
        defer for ([_]c_int{ left[1], right[0], right[1] }) |fd| {
            _ = c.close(fd);
        };
        const Run = struct {
            fn relayed(browser: c_int, server: c_int, ended: *std.atomic.Value(bool)) void {
                relay(browser, server);
                ended.store(true, .release);
            }
        };
        var ended: std.atomic.Value(bool) = .init(false);
        const thread = try std.Thread.spawn(.{}, Run.relayed, .{ left[1], right[0], &ended });
        const flags = c.fcntl(left[0], c.F_GETFL);
        _ = c.fcntl(left[0], c.F_SETFL, flags | c.O_NONBLOCK);
        const lots: [64 * 1024]u8 = @splat('x');
        if (reads) {
            try t.expect(sendAll(left[0], "ask"));
            var got: [3]u8 = undefined;
            try t.expect(recvAll(right[1], &got, 5_000, -1));
        } else for (0..200) |_| {
            _ = c.send(left[0], &lots, lots.len, send_flags);
            _ = c.usleep(1_000);
        }
        try t.expect(!ended.load(.acquire));
        _ = c.close(left[0]);
        const before = clock.nowMs();
        while (!ended.load(.acquire) and clock.nowMs() - before < LINGER_MS + 5_000) _ = c.usleep(10_000);
        try t.expect(ended.load(.acquire));
        thread.join();
    }
}

test "publicproxy: an upstream that cannot say why it refused is no upstream" {
    var p = Proxy{};
    try std.testing.expectError(error.BadUpstream, p.listen("http://127.0.0.1:3128"));
    try std.testing.expectError(error.BadUpstream, p.listen("nonsense"));
    try std.testing.expectEqual(@as(c_int, -1), p.lfd);
}
