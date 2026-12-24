//! `stream_open`: a TCP stream to any host and port FROM this daemon's
//! computer, its name looked up HERE. It is what a browser route
//! "via server X" goes through: a local SOCKS5 bridge asks for one stream
//! per connection, so the traffic leaves from that server.
//!
//! The connections are made by a process of their own. A lookup blocks for as
//! long as the name server takes, and the names come from web pages: on the
//! daemon's poll loop one page could hold up everything the daemon serves.
//! The dialer is forked for the first stream, looks up, judges (`public`) and
//! connects on a thread per stream, and hands the connected socket back. The
//! daemon itself may not have threads: its session workers are forks that
//! never exec, and would keep whatever lock such a thread held.

const std = @import("std");
const c = @import("../c.zig").c;
const log = @import("log.zig");
const wire = @import("wire.zig");
const clock = @import("../util/clock.zig");
const platform = @import("../util/platform.zig");
const publicdial = @import("../util/publicdial.zig");
const scmrights = @import("../util/scmrights.zig");
const daemon_sessions = @import("daemon_sessions.zig");
const dmod = @import("daemon.zig");
const Daemon = dmod.Daemon;
const Client = dmod.Client;
const Channel = dmod.Channel;

const CONNECT_MS = 30_000;
/// Streams the dialer works on at once; further ones wait in the socket.
const MAX_AT_ONCE = 512;
/// The dialer goes after this long without a stream.
const REST_MS = 30_000;
/// The C library's resolver runs on it.
const STACK = 1 << 20;

/// One stream for the dialer, a message of its own.
const Ask = extern struct {
    id: u32,
    port: u16,
    public: u8,
    host_len: u8,
    host: [255]u8,
};

/// Its outcome; a connected one carries the socket.
const Answer = extern struct {
    id: u32,
    what: u8,

    /// `Answer.what` of a stream that connected; any other value is a
    /// `publicdial.Failure`.
    const connected = 0xff;
};

pub const Dialer = struct {
    /// This side of the control pair; -1 while no dialer runs.
    fd: c_int = -1,
    pid: c.pid_t = -1,
    next_id: u32 = 0,
    /// Who waits for what. A client is kept by id: it may be gone by then.
    waiting: std.ArrayList(Waiting) = .empty,
    used_ms: i64 = 0,

    const Waiting = struct { id: u32, client: u32, req: u32 };

    pub fn deinit(self: *Dialer, allocator: std.mem.Allocator) void {
        self.stop();
        self.waiting.deinit(allocator);
    }

    pub fn running(self: *const Dialer) bool {
        return self.fd >= 0;
    }

    fn stop(self: *Dialer) void {
        if (self.fd >= 0) _ = c.close(self.fd);
        self.fd = -1;
        if (self.pid > 0) {
            _ = c.kill(self.pid, c.SIGKILL);
            _ = c.waitpid(self.pid, null, 0);
        }
        self.pid = -1;
    }

    /// End a dialer nobody has needed for a while.
    pub fn rest(self: *Dialer, now: i64) void {
        if (self.running() and self.waiting.items.len == 0 and now - self.used_ms > REST_MS) self.stop();
    }

    fn start(self: *Dialer, d: *Daemon) !void {
        var pair: [2]c_int = undefined;
        if (platform.controlSocketpair(&pair, 64 * 1024) != 0) return error.SocketFailed;
        for (pair) |fd| _ = c.fcntl(fd, c.F_SETFD, c.FD_CLOEXEC);
        const pid = c.fork();
        if (pid == 0) {
            daemon_sessions.closeInheritedBrokerFds(d, pair[1]);
            platform.setProcessName("sketerm-dial");
            serve(pair[1]);
        }
        _ = c.close(pair[1]);
        if (pid < 0) {
            _ = c.close(pair[0]);
            return error.ForkFailed;
        }
        const flags = c.fcntl(pair[0], c.F_GETFL);
        _ = c.fcntl(pair[0], c.F_SETFL, flags | c.O_NONBLOCK);
        self.fd = pair[0];
        self.pid = pid;
    }

    fn ask(self: *Dialer, d: *Daemon, cl: *const Client, req: StreamReq) !void {
        if (!self.running()) try self.start(d);
        self.next_id +%= 1;
        var msg = Ask{ .id = self.next_id, .port = req.port, .public = @intFromBool(req.public), .host_len = @intCast(req.host.len), .host = @splat(0) };
        @memcpy(msg.host[0..req.host.len], req.host);
        try self.waiting.append(d.allocator, .{ .id = msg.id, .client = cl.id, .req = req.req });
        self.used_ms = clock.nowMs();
        if (c.send(self.fd, &msg, @sizeOf(Ask), send_flags) == @sizeOf(Ask)) return;
        _ = self.waiting.pop();
        return error.DialerBusy;
    }

    /// Take what the dialer has to say; one that ended fails its streams.
    pub fn answered(self: *Dialer, d: *Daemon) void {
        while (self.running()) {
            var got: Answer = undefined;
            var fds: std.ArrayList(c_int) = .empty;
            defer fds.deinit(d.allocator);
            const n = scmrights.recv(self.fd, std.mem.asBytes(&got), d.allocator, &fds);
            if (n < 0) switch (std.posix.errno(n)) {
                .AGAIN => return,
                .INTR => continue,
                else => {},
            };
            const fd: c_int = if (fds.items.len > 0) fds.items[0] else -1;
            if (n != @sizeOf(Answer)) {
                if (fd >= 0) _ = c.close(fd);
                log.warn("the process that connects streams ended; {d} streams fail", .{self.waiting.items.len});
                self.stop();
                while (self.waiting.pop()) |w| finish(d, w, .{ .failed = .unreachable_host });
                return;
            }
            self.used_ms = clock.nowMs();
            const w = for (self.waiting.items, 0..) |w, i| {
                if (w.id == got.id) break self.waiting.swapRemove(i);
            } else {
                if (fd >= 0) _ = c.close(fd);
                continue;
            };
            finish(d, w, if (got.what == Answer.connected and fd >= 0)
                .{ .fd = fd }
            else
                .{ .failed = std.enums.fromInt(publicdial.Failure, got.what) orelse .unreachable_host });
        }
    }
};

/// Tell whoever asked, and pump the connection as a channel of theirs.
fn finish(d: *Daemon, w: Dialer.Waiting, dialed: publicdial.Dialed) void {
    const cl = for (d.clients.items) |cl| {
        if (cl.id == w.client and !cl.dead) break cl;
    } else {
        if (dialed == .fd) _ = c.close(dialed.fd);
        return;
    };
    const fd = switch (dialed) {
        .fd => |fd| fd,
        .failed => |why| return switch (why) {
            .not_public => cl.queueJson(.stream_reply, .{ .req = w.req, .ok = false, .why = wire.STREAM_NOT_PUBLIC, .@"error" = "the name has no public address" }),
            .unresolved => refuse(cl, w.req, "name resolution failed"),
            .refused, .timed_out, .unreachable_host => refuse(cl, w.req, "connect failed"),
        },
    };
    const flags = c.fcntl(fd, c.F_GETFL);
    _ = c.fcntl(fd, c.F_SETFL, flags | c.O_NONBLOCK);
    const ch = d.allocator.create(Channel) catch {
        _ = c.close(fd);
        return refuse(cl, w.req, "out of memory");
    };
    ch.* = .{ .allocator = d.allocator, .id = d.next_chan_id, .fd = fd, .session = null, .client = cl, .tcp = true };
    d.next_chan_id += 1;
    d.channels.append(d.allocator, ch) catch {
        ch.deinit();
        return refuse(cl, w.req, "out of memory");
    };
    var ob: [5]u8 = undefined;
    cl.queueFrame(.chan_open, wire.encodeChanOpen(&ob, ch.id, .tcp_forward));
    cl.queueJson(.stream_reply, .{ .req = w.req, .ok = true, .chan = ch.id });
}

const StreamReq = struct { req: u32 = 0, host: []const u8 = "", port: u16 = 0, public: bool = false };

pub fn handleStream(self: *Daemon, cl: *Client, payload: []const u8) void {
    var parsed = std.json.parseFromSlice(StreamReq, self.allocator, payload, .{
        .ignore_unknown_fields = true,
    }) catch return refuse(cl, 0, "bad stream request");
    defer parsed.deinit();
    const req = parsed.value;
    if (req.host.len == 0 or req.host.len > 255 or req.port == 0) return refuse(cl, req.req, "bad host/port");
    self.streams.ask(self, cl, req) catch |err| {
        log.warn("stream_open: {s}", .{@errorName(err)});
        refuse(cl, req.req, "this host cannot open more connections now");
    };
}

fn refuse(cl: *Client, req: u32, why: []const u8) void {
    cl.queueJson(.stream_reply, .{ .req = req, .ok = false, .@"error" = why });
}

// ---------------------------------------------------------------------
// In the dialer
// ---------------------------------------------------------------------

const send_flags: c_int = if (@hasDecl(c, "MSG_NOSIGNAL")) c.MSG_NOSIGNAL else 0;

/// Until the daemon closes its side. Never returns.
fn serve(fd: c_int) noreturn {
    const S = struct {
        var live: std.atomic.Value(u32) = .init(0);

        fn one(to: c_int, ask: Ask) void {
            defer _ = live.fetchSub(1, .acq_rel);
            const host = ask.host[0..ask.host_len];
            answer(to, ask.id, if (ask.public != 0)
                publicdial.dial(host, ask.port, CONNECT_MS, -1)
            else
                publicdial.dialAny(host, ask.port, CONNECT_MS));
        }
    };
    while (true) {
        while (S.live.load(.acquire) >= MAX_AT_ONCE) _ = c.usleep(10_000);
        var ask: Ask = undefined;
        const n = c.recv(fd, &ask, @sizeOf(Ask), 0);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n != @sizeOf(Ask)) c._exit(0);
        _ = S.live.fetchAdd(1, .acq_rel);
        const thread = std.Thread.spawn(.{ .stack_size = STACK }, S.one, .{ fd, ask }) catch {
            _ = S.live.fetchSub(1, .acq_rel);
            answer(fd, ask.id, .{ .failed = .unreachable_host });
            continue;
        };
        thread.detach();
    }
}

fn answer(to: c_int, id: u32, dialed: publicdial.Dialed) void {
    var msg = Answer{ .id = id, .what = switch (dialed) {
        .fd => Answer.connected,
        .failed => |why| @intFromEnum(why),
    } };
    var iov = c.struct_iovec{ .iov_base = &msg, .iov_len = @sizeOf(Answer) };
    var cbuf: [64]u8 align(@alignOf(c.struct_cmsghdr)) = @splat(0);
    var mh = std.mem.zeroes(c.struct_msghdr);
    mh.msg_iov = @ptrCast(&iov);
    mh.msg_iovlen = 1;
    if (dialed == .fd) {
        mh.msg_control = &cbuf;
        mh.msg_controllen = @intCast(scmrights.pack(&cbuf, &.{dialed.fd}));
    }
    while (true) {
        const n = c.sendmsg(to, &mh, send_flags);
        if (n < 0) switch (std.posix.errno(n)) {
            .INTR => continue,
            // Darwin's datagram pair is full rather than blocking.
            .NOBUFS => {
                _ = c.usleep(10_000);
                continue;
            },
            else => {},
        };
        break;
    }
    if (dialed == .fd) _ = c.close(dialed.fd);
}

test "a public stream never connects to this host or a private network" {
    const t = std.testing;
    const lfd = platform.socketCloexec(c.AF_INET, c.SOCK_STREAM, 0);
    try t.expect(lfd >= 0);
    defer _ = c.close(lfd);
    var sa = std.mem.zeroes(c.struct_sockaddr_in);
    sa.sin_family = c.AF_INET;
    sa.sin_addr.s_addr = std.mem.nativeToBig(u32, c.INADDR_LOOPBACK);
    var len: c.socklen_t = @sizeOf(c.struct_sockaddr_in);
    try t.expectEqual(@as(c_int, 0), c.bind(lfd, @ptrCast(&sa), len));
    try t.expectEqual(@as(c_int, 0), c.listen(lfd, 4));
    try t.expectEqual(@as(c_int, 0), c.getsockname(lfd, @ptrCast(&sa), &len));
    const port = std.mem.bigToNative(u16, sa.sin_port);

    const a = t.allocator;
    var empty: [0]u8 = .{};
    var d = Daemon{ .allocator = a, .listen_fd = -1, .sock_path = empty[0..] };
    defer {
        d.streams.deinit(a);
        for (d.channels.items) |ch| ch.deinit();
        d.channels.deinit(a);
        d.clients.deinit(a);
    }
    var cl = Client{ .allocator = a, .fd = -1, .id = 5 };
    defer cl.rbuf.deinit(a);
    defer cl.wbuf.deinit(a);
    defer cl.audio_wbuf.deinit(a);
    try d.clients.append(a, &cl);

    // Refused ones, the listener itself without `public`, and a closed port.
    var req_buf: [96]u8 = undefined;
    for ([_][]const u8{ "127.0.0.1", "localhost" }) |host| {
        try testAsk(&d, &cl, try std.fmt.bufPrint(&req_buf, "{{\"req\":7,\"host\":\"{s}\",\"port\":{d},\"public\":true}}", .{ host, port }));
        const reply = (try wire.peelFrame(cl.wbuf.items)) orelse return error.TestUnexpectedResult;
        try t.expectEqual(wire.FrameType.stream_reply, reply.frame.ftype);
        try t.expect(std.mem.indexOf(u8, reply.frame.payload, "\"why\":\"" ++ wire.STREAM_NOT_PUBLIC ++ "\"") != null);
        try t.expectEqual(@as(usize, 0), d.channels.items.len);
    }
    var pfd = c.struct_pollfd{ .fd = lfd, .events = c.POLLIN, .revents = 0 };
    try t.expectEqual(@as(c_int, 0), c.poll(&pfd, 1, 50));
    try testAsk(&d, &cl, try std.fmt.bufPrint(&req_buf, "{{\"req\":8,\"host\":\"127.0.0.1\",\"port\":{d}}}", .{port}));
    try t.expectEqual(@as(usize, 1), d.channels.items.len);
    try t.expect(c.poll(&pfd, 1, 2_000) > 0);
    try testAsk(&d, &cl, "{\"req\":9,\"host\":\"\",\"port\":80}");
    try t.expect(std.mem.indexOf(u8, cl.wbuf.items, "bad host/port") != null);

    // A dialer that dies fails what it had, and the next stream has another.
    const pid = d.streams.pid;
    try t.expect(pid > 0);
    _ = c.kill(pid, c.SIGSTOP);
    cl.wbuf.clearRetainingCapacity();
    handleStream(&d, &cl, try std.fmt.bufPrint(&req_buf, "{{\"req\":10,\"host\":\"127.0.0.1\",\"port\":{d}}}", .{port}));
    _ = c.kill(pid, c.SIGKILL);
    try testAnswer(&d);
    try t.expect(std.mem.indexOf(u8, cl.wbuf.items, "connect failed") != null);
    try t.expect(!d.streams.running());
    try testAsk(&d, &cl, try std.fmt.bufPrint(&req_buf, "{{\"req\":11,\"host\":\"127.0.0.1\",\"port\":{d}}}", .{port}));
    try t.expectEqual(@as(usize, 2), d.channels.items.len);

    // A client that left meanwhile gets no channel.
    handleStream(&d, &cl, try std.fmt.bufPrint(&req_buf, "{{\"req\":12,\"host\":\"127.0.0.1\",\"port\":{d}}}", .{port}));
    cl.dead = true;
    try testAnswer(&d);
    try t.expectEqual(@as(usize, 2), d.channels.items.len);

    d.streams.rest(clock.nowMs() + REST_MS / 2);
    try t.expect(d.streams.running());
    d.streams.rest(clock.nowMs() + 2 * REST_MS);
    try t.expect(!d.streams.running());
}

fn testAsk(d: *Daemon, cl: *Client, request: []const u8) !void {
    cl.wbuf.clearRetainingCapacity();
    handleStream(d, cl, request);
    try testAnswer(d);
}

fn testAnswer(d: *Daemon) !void {
    const until = clock.nowMs() + 10_000;
    while (d.streams.waiting.items.len > 0) {
        if (clock.nowMs() > until) return error.NoAnswer;
        var pfd = c.struct_pollfd{ .fd = d.streams.fd, .events = c.POLLIN, .revents = 0 };
        if (c.poll(&pfd, 1, 1_000) > 0) d.streams.answered(d);
    }
}
