//! Transport half of the in-tree D-Bus client: socket connect, SASL
//! EXTERNAL auth, the `Hello` message, and deadline-aware poll/write
//! primitives.
//!
//! WHY IT IS NOT IN `dbus.zig`: that module's whole property is "pure
//! std + slices, no libdbus, no GLib" -- it marshals bytes and can be
//! tested with no libc at all. A transport needs libc sockets, so
//! folding it in would quietly cost the codec that property. Keeping
//! them as siblings means the codec stays byte-only and this module is
//! the one place that knows about file descriptors.
//!
//! WHY IT LIVES UNDER `src/mux/`: it must be importable from BOTH
//! dependency sets. `mux/a11yhub.zig` is daemon-side (the lean
//! libc-only core set) and `a11y/webproj.zig` + `a11y/detect.zig` are
//! GUI-side; libc + `util/platform.zig` + `util/clock.zig` is all this
//! needs, so the daemon's ELF dependency invariant is unaffected.
//!
//! `Client` at the bottom adds the plain request/reply loop for the
//! two consumers that simply discard unrelated traffic. `webproj` is
//! deliberately NOT one of them: it must keep ANSWERING incoming
//! method calls while it waits for its own reply (it is a server too),
//! so its loop stays its own.

const std = @import("std");
const c = @import("../c.zig").c;
const dbus = @import("dbus.zig");
const platform = @import("../util/platform.zig");
const nowMs = @import("../util/clock.zig").nowMs;

/// The bus handshake every client sends first after BEGIN. One
/// declaring home for the message; the reply (our unique name) is
/// read by whoever cares.
pub const hello_call = dbus.Message{
    .mtype = .method_call,
    .path = "/org/freedesktop/DBus",
    .interface = "org.freedesktop.DBus",
    .member = "Hello",
    .destination = "org.freedesktop.DBus",
};

/// Milliseconds still left before `deadline`, clamped to what `poll`
/// can take. Zero means "expired" and every caller turns it into a
/// timeout rather than an infinite wait -- a negative `poll` timeout
/// blocks forever, which is exactly what this clamp prevents.
pub fn pollMs(deadline: i64, now: i64) c_int {
    return @intCast(@max(0, @min(deadline - now, std.math.maxInt(c_int))));
}

/// Block until `fd` is ready for `events` or the deadline passes.
/// EINTR retries; `poll` reporting nothing is `error.Timeout`; any
/// other outcome (POLLERR/POLLHUP or a hard failure) is
/// `error.Closed`.
pub fn waitFd(fd: c_int, events: c_short, deadline: i64) !void {
    while (true) {
        const left = pollMs(deadline, nowMs());
        if (left == 0) return error.Timeout;
        var pfd = c.struct_pollfd{ .fd = fd, .events = events, .revents = 0 };
        const rc = c.poll(&pfd, 1, left);
        if (rc > 0 and pfd.revents & events != 0) return;
        if (rc < 0 and std.posix.errno(rc) == .INTR) continue;
        if (rc == 0) return error.Timeout;
        return error.Closed;
    }
}

/// Write every byte to a socket, waiting on POLLOUT whenever it is full.
/// A peer that went away is `error.Write`, never a SIGPIPE.
pub fn writeAll(fd: c_int, bytes: []const u8, deadline: i64) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = if (comptime @hasDecl(c, "MSG_NOSIGNAL"))
            c.send(fd, bytes[off..].ptr, bytes.len - off, c.MSG_NOSIGNAL)
        else
            c.write(fd, bytes[off..].ptr, bytes.len - off);
        if (n > 0) {
            off += @intCast(n);
            continue;
        }
        const e = std.posix.errno(n);
        if (e == .INTR) continue;
        if (e == .AGAIN) {
            try waitFd(fd, c.POLLOUT, deadline);
            continue;
        }
        return error.Write;
    }
}

/// Connect a non-blocking cloexec stream socket to a bus path. A
/// leading '@' selects the Linux abstract namespace, matching what
/// `parseUnixPath` emits.
pub fn busConnect(path: []const u8) !c_int {
    const fd = platform.socketCloexec(c.AF_UNIX, c.SOCK_STREAM, 0);
    if (fd < 0) return error.Socket;
    errdefer _ = c.close(fd);
    var addr: c.struct_sockaddr_un = std.mem.zeroes(c.struct_sockaddr_un);
    addr.sun_family = c.AF_UNIX;
    const dst = std.mem.asBytes(&addr.sun_path);
    if (path.len == 0 or path.len >= dst.len) return error.BadPath;
    if (path[0] == '@') {
        dst[0] = 0; // abstract namespace
        @memcpy(dst[1..path.len], path[1..]);
    } else {
        @memcpy(dst[0..path.len], path);
    }
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) != 0) return error.Connect;
    const fl = c.fcntl(fd, c.F_GETFL, @as(c_int, 0));
    if (fl >= 0) _ = c.fcntl(fd, c.F_SETFL, fl | c.O_NONBLOCK);
    return fd;
}

/// "unix:path=/x,guid=..." or "unix:abstract=x" -> a connectable path
/// ('@' marks abstract, matching `busConnect`), copied into `buf`.
/// A D-Bus address is a ';'-separated list of alternatives, so every
/// segment is examined, not just the first.
pub fn parseUnixPath(addr: []const u8, buf: []u8) ?[]const u8 {
    var seg = std.mem.splitScalar(u8, addr, ';');
    while (seg.next()) |part| {
        if (!std.mem.startsWith(u8, part, "unix:")) continue;
        var kv = std.mem.splitScalar(u8, part["unix:".len..], ',');
        while (kv.next()) |pair| {
            if (std.mem.startsWith(u8, pair, "path=")) {
                const p = pair["path=".len..];
                if (p.len > buf.len) return null;
                @memcpy(buf[0..p.len], p);
                return buf[0..p.len];
            }
            if (std.mem.startsWith(u8, pair, "abstract=")) {
                const p = pair["abstract=".len..];
                if (p.len + 1 > buf.len) return null;
                buf[0] = '@';
                @memcpy(buf[1 .. 1 + p.len], p);
                return buf[0 .. 1 + p.len];
            }
        }
    }
    return null;
}

/// The SASL EXTERNAL greeting line, CRLF-terminated. The uid goes out
/// as DECIMAL ascii whose BYTES are then hex-encoded (1000 -> "1000"
/// -> "31303030"); hex-encoding the number itself is the classic way
/// to get rejected by every bus.
pub fn saslLine(buf: []u8, uid: u32) ![]const u8 {
    const head = "AUTH EXTERNAL ";
    if (buf.len < head.len) return error.Auth;
    @memcpy(buf[0..head.len], head);
    var n: usize = head.len;
    var idbuf: [32]u8 = undefined;
    const dec = try std.fmt.bufPrint(&idbuf, "{d}", .{uid});
    for (dec) |ch| {
        if (n + 2 > buf.len) return error.Auth;
        _ = std.fmt.bufPrint(buf[n..], "{x:0>2}", .{ch}) catch return error.Auth;
        n += 2;
    }
    if (n + 2 > buf.len) return error.Auth;
    @memcpy(buf[n..][0..2], "\r\n");
    n += 2;
    return buf[0..n];
}

/// The pre-`Hello` half of the handshake: the mandatory leading NUL,
/// SASL EXTERNAL, the OK check, and BEGIN. `Hello` itself is left to
/// the caller, whose reply loop this module deliberately does not own.
pub fn authExternal(fd: c_int, deadline: i64) !void {
    try writeAll(fd, &.{0}, deadline);
    var line: [128]u8 = undefined;
    try writeAll(fd, try saslLine(&line, c.getuid()), deadline);
    var buf: [256]u8 = undefined;
    try waitFd(fd, c.POLLIN, deadline);
    const got = c.read(fd, &buf, buf.len);
    if (got <= 0) return error.Auth;
    if (!std.mem.startsWith(u8, buf[0..@intCast(got)], "OK")) return error.AuthRejected;
    try writeAll(fd, "BEGIN\r\n", deadline);
}

/// A reply to one of the calls of `Client.sendMany`.
pub const Reply = struct {
    /// The serial of the call.
    to: u32,
    /// Null when it was refused.
    body: ?[]u8,
};

/// A blocking request/reply D-Bus client: the socket, the serial
/// counter, the read buffer and the reply loop that discards unrelated
/// traffic. `a11y/detect.zig` and `mux/a11yhub.zig` embed one and add
/// their own domain calls on top.
///
/// `a11y/webproj.zig` deliberately does NOT use this. It must keep
/// ANSWERING incoming method calls while awaiting its own reply,
/// because the registry introspects the plug during Embed and a
/// reader blocked on one serial deadlocks the handshake.
pub const Client = struct {
    allocator: std.mem.Allocator,
    fd: c_int,
    serial: u32 = 1,
    rbuf: std.ArrayList(u8) = .empty,

    pub fn connect(allocator: std.mem.Allocator, path: []const u8) !Client {
        return .{ .allocator = allocator, .fd = try busConnect(path) };
    }

    pub fn deinit(self: *Client) void {
        if (self.fd >= 0) _ = c.close(self.fd);
        self.fd = -1;
        self.rbuf.deinit(self.allocator);
    }

    pub fn writeAllTo(self: *Client, bytes: []const u8, deadline: i64) !void {
        return writeAll(self.fd, bytes, deadline);
    }

    /// SASL EXTERNAL auth + BEGIN, then the `Hello` round trip whose
    /// reply body (our unique name) nobody here needs.
    pub fn authAndHello(self: *Client, deadline: i64) !void {
        try authExternal(self.fd, deadline);
        const r = try self.call(hello_call, deadline);
        self.allocator.free(r.body);
    }

    /// Send one method call and return its reply, whose body is
    /// caller-owned. Signals and replies to other serials are dropped.
    /// An error reply is `error.DbusError`, a malformed stream
    /// `error.Proto`; both consumers treat every failure the same way.
    pub fn call(self: *Client, msg_in: dbus.Message, deadline: i64) !dbus.Message {
        var msg = msg_in;
        msg.serial = self.serial;
        self.serial += 1;
        const bytes = try dbus.marshal(self.allocator, msg);
        defer self.allocator.free(bytes);
        try self.writeAllTo(bytes, deadline);

        while (true) {
            while (dbus.unmarshal(self.rbuf.items) catch return error.Proto) |got| {
                const m = got.msg;
                const matched = m.reply_serial != null and m.reply_serial.? == msg.serial;
                // The consumed prefix goes either way; only a match
                // returns, so an unrelated frame just falls through.
                if (!matched) {
                    try self.rbuf.replaceRange(self.allocator, 0, got.consumed, &.{});
                    continue;
                }
                if (m.mtype == .error_reply) {
                    try self.rbuf.replaceRange(self.allocator, 0, got.consumed, &.{});
                    return error.DbusError;
                }
                const body = try self.allocator.dupe(u8, m.body);
                var copy = m;
                copy.body = body;
                try self.rbuf.replaceRange(self.allocator, 0, got.consumed, &.{});
                return copy;
            }
            try self.fill(deadline);
        }
    }

    /// Send several calls at once: one way there and back instead of one
    /// each. Their serials follow on `serial`, their replies come by `nextReply`.
    pub fn sendMany(self: *Client, msgs: []const dbus.Message, deadline: i64) !void {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(self.allocator);
        for (msgs) |msg_in| {
            var msg = msg_in;
            msg.serial = self.serial;
            self.serial += 1;
            const one = try dbus.marshal(self.allocator, msg);
            defer self.allocator.free(one);
            try bytes.appendSlice(self.allocator, one);
        }
        try self.writeAllTo(bytes.items, deadline);
    }

    /// The next reply to any call, however long ago it was sent. Its body is `allocator`'s.
    pub fn nextReply(self: *Client, allocator: std.mem.Allocator, deadline: i64) !Reply {
        while (true) {
            while (dbus.unmarshal(self.rbuf.items) catch return error.Proto) |got| {
                const reply: ?Reply = if (got.msg.reply_serial) |to| .{
                    .to = to,
                    .body = if (got.msg.mtype == .error_reply) null else try allocator.dupe(u8, got.msg.body),
                } else null;
                self.rbuf.replaceRangeAssumeCapacity(0, got.consumed, &.{});
                if (reply) |r| return r;
            }
            try self.fill(deadline);
        }
    }

    /// Wait for more of the stream and take what is there.
    fn fill(self: *Client, deadline: i64) !void {
        while (true) {
            try waitFd(self.fd, c.POLLIN, deadline);
            var tmp: [16384]u8 = undefined;
            const n = c.read(self.fd, &tmp, tmp.len);
            if (n > 0) return self.rbuf.appendSlice(self.allocator, tmp[0..@intCast(n)]);
            if (n == 0) return error.Closed;
            const e = std.posix.errno(n);
            if (e != .INTR and e != .AGAIN) return error.Closed;
        }
    }
};

// -- tests -----------------------------------------------------------

const t = std.testing;

test "parseUnixPath extracts path and abstract forms" {
    var buf: [256]u8 = undefined;
    try t.expectEqualStrings("/run/x", parseUnixPath("unix:path=/run/x,guid=ab", &buf).?);
    const abs = parseUnixPath("unix:abstract=/tmp/dbus-XYZ,guid=1", &buf).?;
    try t.expect(abs[0] == '@');
    try t.expectEqualStrings("/tmp/dbus-XYZ", abs[1..]);
    // A non-unix transport has no socket path to hand back.
    try t.expect(parseUnixPath("tcp:host=x", &buf) == null);
    try t.expect(parseUnixPath("", &buf) == null);
    try t.expect(parseUnixPath("unix:guid=nopath", &buf) == null);
    // An address is a ';'-separated list of alternatives: the unix
    // one is taken wherever it sits.
    try t.expectEqualStrings("/run/y", parseUnixPath("tcp:host=x;unix:path=/run/y", &buf).?);
    // A path that does not fit the caller's buffer is refused rather
    // than truncated into a connect against the wrong socket.
    var tiny: [4]u8 = undefined;
    try t.expect(parseUnixPath("unix:path=/run/toolong", &tiny) == null);
    try t.expect(parseUnixPath("unix:abstract=abcd", &tiny) == null);
}

test "SASL EXTERNAL hex-encodes the decimal uid" {
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("AUTH EXTERNAL 31303030\r\n", try saslLine(&buf, 1000));
    // uid 0 is one digit, not an empty string.
    try t.expectEqualStrings("AUTH EXTERNAL 30\r\n", try saslLine(&buf, 0));
    // Two lowercase zero-padded hex digits per ascii byte.
    try t.expectEqualStrings("AUTH EXTERNAL 3939393939\r\n", try saslLine(&buf, 99999));
    // Too small a buffer fails instead of writing a partial greeting.
    var tiny: [16]u8 = undefined;
    try t.expectError(error.Auth, saslLine(&tiny, 1000));
}

test "several calls at once: replies in any order, a refused one, and one that comes late" {
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer _ = c.close(pair[1]);
    var client = Client{ .allocator = t.allocator, .fd = pair[0], .serial = 40 };
    defer client.deinit();
    const ask: dbus.Message = .{ .mtype = .method_call, .path = "/a", .member = "M" };
    try client.sendMany(&.{ ask, ask, ask }, nowMs() + 2_000);
    try t.expectEqual(@as(u32, 43), client.serial);
    for ([_]struct { mtype: dbus.MessageType = .method_return, to: ?u32, body: ?u8 }{
        .{ .to = 42, .body = 3 },
        // A signal answers nobody.
        .{ .mtype = .signal, .to = null, .body = 9 },
        .{ .mtype = .error_reply, .to = 41, .body = null },
        .{ .to = 40, .body = 1 },
    }) |sent| {
        // Nothing came yet, and what comes after that still counts.
        try t.expectError(error.Timeout, client.nextReply(t.allocator, 0));
        const bytes = try dbus.marshal(t.allocator, .{
            .mtype = sent.mtype,
            .serial = 1,
            .reply_serial = sent.to,
            .path = if (sent.to == null) "/a" else null,
            .interface = if (sent.to == null) "a.b" else null,
            .member = if (sent.to == null) "M" else null,
            .signature = if (sent.body != null) "u" else null,
            .body = if (sent.body) |b| &.{ b, 0, 0, 0 } else &.{},
        });
        defer t.allocator.free(bytes);
        try t.expectEqual(@as(isize, @intCast(bytes.len)), c.write(pair[1], bytes.ptr, bytes.len));
        const reply = client.nextReply(t.allocator, nowMs() + if (sent.to == null) @as(i64, 1) else 2_000) catch |err| {
            try t.expectEqual(error.Timeout, err);
            try t.expectEqual(@as(?u32, null), sent.to);
            continue;
        };
        defer if (reply.body) |b| t.allocator.free(b);
        try t.expectEqual(sent.to, reply.to);
        try t.expectEqual(sent.body, if (reply.body) |b| b[0] else null);
    }
    _ = c.shutdown(pair[1], c.SHUT_WR);
    try t.expectError(error.Closed, client.nextReply(t.allocator, nowMs() + 2_000));
}

test "pollMs clamps the remaining budget and never blocks forever" {
    try t.expectEqual(@as(c_int, 500), pollMs(1_500, 1_000));
    // Expired and overshot both read as zero, which callers turn into
    // error.Timeout -- never a negative timeout, which poll takes as
    // "wait indefinitely".
    try t.expectEqual(@as(c_int, 0), pollMs(1_000, 1_000));
    try t.expectEqual(@as(c_int, 0), pollMs(1_000, 9_999));
    // A deadline further out than poll's int timeout is clamped, so
    // the wait is re-armed rather than overflowing.
    try t.expectEqual(@as(c_int, std.math.maxInt(c_int)), pollMs(std.math.maxInt(i64), 0));
}
