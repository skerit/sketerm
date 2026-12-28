//! Connects to public addresses only: resolve a name, judge every address
//! it has, and connect to exactly one that passed.
//!
//! One home for "may this machine's network be reached here", used by the
//! browser helper's own proxy (`web/publicproxy.zig`) and the session
//! daemon's `stream_open` with `public`. A name is resolved for each
//! connection and the socket goes to the address that was judged, so a
//! name that changes between two lookups gains nothing.
//!
//! Refused: everything outside ordinary public unicast (`publicaddr.zig`),
//! every address assigned to this machine, and every IPv6 address in the
//! same /64 as one of its own. The last is stricter than the untrusted
//! broker's test (`vendor/web_untrusted.c`): machines at home have public
//! IPv6 addresses too, so the ranges alone would let a page reach them.

const std = @import("std");
const c = @import("cbindings");
const clock = @import("clock.zig");
const platform = @import("platform.zig");
const publicaddr = @import("publicaddr.zig");

/// Outside every special range, yet only an Azure machine's own host answers
/// there, with what is meant for that machine alone. Other clouds use 169.254.
const azure_host = publicaddr.Ip{ .v4 = .{ 168, 63, 129, 16 } };

/// The addresses assigned to this machine, read once per connection:
/// interfaces come and go. Without the list nothing is public.
pub const Own = struct {
    list: ?*c.struct_ifaddrs = null,

    pub fn read() Own {
        var list: ?*c.struct_ifaddrs = null;
        if (c.getifaddrs(&list) != 0) return .{};
        return .{ .list = list };
    }

    pub fn deinit(self: *Own) void {
        if (self.list) |l| c.freeifaddrs(l);
        self.list = null;
    }

    /// Whether `sa` may be connected to.
    pub fn allows(self: *const Own, sa: *const c.struct_sockaddr) bool {
        const first = self.list orelse return false;
        const ip = ipOf(sa) orelse return false;
        if (!publicaddr.isPublic(ip) or ip.eql(azure_host)) return false;
        var it: ?*c.struct_ifaddrs = first;
        while (it) |i| : (it = i.ifa_next) {
            const own_sa: *const c.struct_sockaddr = @ptrCast(@alignCast(i.ifa_addr orelse continue));
            const own = ipOf(own_sa) orelse continue;
            if (owned(ip, own, prefixOf(i.ifa_netmask))) return false;
        }
        return true;
    }
};

/// Whether `ip` is `own`, or an IPv6 neighbour of it. DHCPv6 hands out a
/// /128 while the whole /64 is on the same wire, so no longer prefix counts.
fn owned(ip: publicaddr.Ip, own: publicaddr.Ip, prefix: ?u8) bool {
    if (ip.eql(own)) return true;
    if (ip != .v6 or own != .v6 or !publicaddr.isPublic(own)) return false;
    return publicaddr.sameV6Net(ip.v6, own.v6, @min(prefix orelse return false, 64));
}

/// The prefix length of an IPv6 netmask; null for none, or for one too
/// short to be a subnet of this machine's (it would refuse the Internet).
fn prefixOf(mask: anytype) ?u8 {
    const sa: *const c.struct_sockaddr = @ptrCast(@alignCast(mask orelse return null));
    if (sa.sa_family != c.AF_INET6) return null;
    var n: u8 = 0;
    for (ipOf6(sa)) |b| n += @clz(~b);
    return if (n >= 48) n else null;
}

fn ipOf6(sa: *const c.struct_sockaddr) [16]u8 {
    var in6: c.struct_sockaddr_in6 = undefined;
    @memcpy(std.mem.asBytes(&in6), @as([*]const u8, @ptrCast(sa))[0..@sizeOf(c.struct_sockaddr_in6)]);
    return std.mem.asBytes(&in6.sin6_addr)[0..16].*;
}

/// The address in `sa`, an IPv4-mapped one as its IPv4.
pub fn ipOf(sa: *const c.struct_sockaddr) ?publicaddr.Ip {
    if (sa.sa_family == c.AF_INET) {
        var in: c.struct_sockaddr_in = undefined;
        @memcpy(std.mem.asBytes(&in), @as([*]const u8, @ptrCast(sa))[0..@sizeOf(c.struct_sockaddr_in)]);
        return .{ .v4 = std.mem.asBytes(&in.sin_addr)[0..4].* };
    }
    if (sa.sa_family == c.AF_INET6) return publicaddr.normalized(.{ .v6 = ipOf6(sa) });
    return null;
}

pub const Failure = enum {
    /// Every address the name has is private or this machine's.
    not_public,
    unresolved,
    refused,
    timed_out,
    unreachable_host,
};

pub const Dialed = union(enum) {
    /// A connected blocking socket the caller owns.
    fd: c_int,
    failed: Failure,
};

/// Addresses tried for one connection, and the head start each gets on the
/// next (RFC 8305), so a dead IPv6 route costs a moment and not a minute.
const MAX_TRIES = 8;
const HEAD_START_MS = 250;

/// Resolve `host`, drop what is not public and connect to one of the rest.
/// Blocks for the lookup and at most `timeout_ms` for the connection, less
/// when whoever holds the other end of `asker` (-1 for nobody) hangs up.
pub fn dial(host: []const u8, port: u16, timeout_ms: i64, asker: c_int) Dialed {
    return dialJudged(host, port, timeout_ms, asker, Own.allows);
}

/// `dial` without judging: any address the name has will do.
pub fn dialAny(host: []const u8, port: u16, timeout_ms: i64) Dialed {
    return dialJudged(host, port, timeout_ms, -1, null);
}

const Judge = *const fn (*const Own, *const c.struct_sockaddr) bool;

/// The test for an address is passed in: a test has only this machine's
/// own addresses to connect to.
fn dialJudged(host: []const u8, port: u16, timeout_ms: i64, asker: c_int, judge: ?Judge) Dialed {
    if (host.len == 0 or host.len > 255 or port == 0) return .{ .failed = .unresolved };
    var hostz: [256]u8 = undefined;
    @memcpy(hostz[0..host.len], host);
    hostz[host.len] = 0;
    var portz: [8]u8 = undefined;
    const ports = std.fmt.bufPrintSentinel(&portz, "{d}", .{port}, 0) catch return .{ .failed = .unresolved };
    var hints = std.mem.zeroes(c.struct_addrinfo);
    hints.ai_family = c.AF_UNSPEC;
    hints.ai_socktype = c.SOCK_STREAM;
    if (judge != null) hints.ai_flags = c.AI_ADDRCONFIG;
    var res: ?*c.struct_addrinfo = null;
    if (c.getaddrinfo(&hostz, ports.ptr, &hints, &res) != 0 or res == null) return .{ .failed = .unresolved };
    defer c.freeaddrinfo(res);
    var own = if (judge != null) Own.read() else Own{};
    defer own.deinit();

    var tries: [MAX_TRIES]*c.struct_addrinfo = undefined;
    var n: usize = 0;
    var ai: ?*c.struct_addrinfo = res;
    while (ai) |a| : (ai = a.ai_next) {
        if (n == tries.len) break;
        const sa: *const c.struct_sockaddr = @ptrCast(@alignCast(a.ai_addr orelse continue));
        if (judge) |allows| if (!allows(&own, sa)) continue;
        tries[n] = a;
        n += 1;
    }
    if (n == 0) return .{ .failed = .not_public };
    return race(tries[0..n], timeout_ms, asker);
}

/// What to ask of a poll to hear that a peer hung up, a half-close
/// included. Linux tells that one only when asked; Darwin says POLLHUP for
/// it, but nothing at all to a poll that asks for nothing. One that comes
/// while a poll waits over unread bytes is heard by the next poll there.
pub const hung_up: c_short = if (platform.is_linux) 0x2000 else c.POLLHUP;

/// The first of `tries` to connect; the others are closed.
fn race(tries: []const *c.struct_addrinfo, timeout_ms: i64, asker: c_int) Dialed {
    var fds: [MAX_TRIES + 1]c.struct_pollfd = undefined;
    var open: usize = 0;
    var next: usize = 0;
    var why: Failure = .unreachable_host;
    defer for (fds[0..open]) |p| {
        _ = c.close(p.fd);
    };
    const deadline = clock.nowMs() + timeout_ms;
    var start_next: i64 = 0;
    while (true) {
        const now = clock.nowMs();
        if (now >= deadline) return .{ .failed = .timed_out };
        if (next < tries.len and (open == 0 or now >= start_next)) {
            if (begin(tries[next])) |fd| {
                fds[open] = .{ .fd = fd, .events = c.POLLOUT, .revents = 0 };
                open += 1;
            } else why = .unreachable_host;
            next += 1;
            start_next = now + HEAD_START_MS;
            continue;
        }
        if (open == 0) return .{ .failed = why };
        const until = if (next < tries.len) @min(deadline, start_next) else deadline;
        // Last, so that the `defer` above never closes it.
        fds[open] = .{ .fd = asker, .events = hung_up, .revents = 0 };
        if (c.poll(&fds, @intCast(open + 1), @intCast(@max(until - now, 1))) <= 0) continue;
        if (fds[open].revents != 0) return .{ .failed = .unreachable_host };
        var i: usize = 0;
        while (i < open) {
            if (fds[i].revents == 0) {
                i += 1;
                continue;
            }
            const fd = fds[i].fd;
            var err: c_int = 0;
            var len: c.socklen_t = @sizeOf(c_int);
            const got = c.getsockopt(fd, c.SOL_SOCKET, c.SO_ERROR, &err, &len) == 0;
            open -= 1;
            fds[i] = fds[open];
            if (got and err == 0) {
                const flags = c.fcntl(fd, c.F_GETFL);
                _ = c.fcntl(fd, c.F_SETFL, flags & ~@as(c_int, c.O_NONBLOCK));
                return .{ .fd = fd };
            }
            _ = c.close(fd);
            why = switch (err) {
                c.ECONNREFUSED => .refused,
                c.ETIMEDOUT => .timed_out,
                else => .unreachable_host,
            };
            // The next address need not wait for its turn.
            start_next = 0;
        }
    }
}

fn begin(a: *c.struct_addrinfo) ?c_int {
    const fd = platform.socketCloexec(a.ai_family, a.ai_socktype, a.ai_protocol);
    if (fd < 0) return null;
    const flags = c.fcntl(fd, c.F_GETFL);
    _ = c.fcntl(fd, c.F_SETFL, flags | c.O_NONBLOCK);
    const r = c.connect(fd, a.ai_addr, a.ai_addrlen);
    if (r == 0 or std.posix.errno(r) == .INPROGRESS) return fd;
    _ = c.close(fd);
    return null;
}

test "publicdial: a name or a literal of this machine is refused before any connection" {
    const t = std.testing;
    for ([_][]const u8{ "127.0.0.1", "::1", "localhost", "0.0.0.0", "10.0.0.1", "169.254.169.254", "::ffff:127.0.0.1" }) |host| {
        const got = dial(host, 9, 1_000, -1);
        // An address family this machine lacks is "unresolved"; both refuse.
        try t.expect(got == .failed and (got.failed == .not_public or got.failed == .unresolved));
    }
    try t.expectEqual(Failure.unresolved, dial("", 80, 10, -1).failed);
    try t.expectEqual(Failure.unresolved, dial("127.0.0.1", 0, 10, -1).failed);
}

test "publicdial: this machine's addresses and its IPv6 neighbours are its own" {
    const t = std.testing;
    const lit = struct {
        fn ip(text: []const u8) publicaddr.Ip {
            return publicaddr.ipLiteral(text).?;
        }
    }.ip;
    try t.expect(owned(lit("5.6.7.8"), lit("5.6.7.8"), null));
    // A rented server's IPv4 neighbours are other people's servers.
    try t.expect(!owned(lit("5.6.7.9"), lit("5.6.7.8"), null));
    try t.expect(owned(lit("2a02:1:2:3::5"), lit("2a02:1:2:3::1"), 64));
    try t.expect(!owned(lit("2a02:1:2:4::5"), lit("2a02:1:2:3::1"), 64));
    try t.expect(owned(lit("2a02:1:2:3::5"), lit("2a02:1:2:3::1"), 128));
    try t.expect(!owned(lit("2a02:1:2:4::5"), lit("2a02:1:2:3::1"), 128));
    try t.expect(!owned(lit("2a02:1:2:3::5"), lit("2a02:1:2:3::1"), null));
    try t.expect(!owned(lit("fe80::5"), lit("fe80::1"), 64));

    var mask = std.mem.zeroes(c.struct_sockaddr_in6);
    mask.sin6_family = c.AF_INET6;
    @memset(std.mem.asBytes(&mask.sin6_addr)[0..8], 0xff);
    const Ptr = ?*c.struct_sockaddr;
    try t.expectEqual(@as(?u8, 64), prefixOf(@as(Ptr, @ptrCast(&mask))));
    @memset(std.mem.asBytes(&mask.sin6_addr)[4..8], 0);
    try t.expectEqual(@as(?u8, null), prefixOf(@as(Ptr, @ptrCast(&mask))));
    try t.expectEqual(@as(?u8, null), prefixOf(@as(Ptr, null)));

    // Without the list of its own addresses nothing passes.
    var in = std.mem.zeroes(c.struct_sockaddr_in);
    in.sin_family = c.AF_INET;
    std.mem.asBytes(&in.sin_addr)[0..4].* = .{ 1, 1, 1, 1 };
    const none = Own{};
    try t.expect(!none.allows(@ptrCast(&in)));
    var own = Own.read();
    defer own.deinit();
    try t.expect(own.allows(@ptrCast(&in)));
    std.mem.asBytes(&in.sin_addr)[0..4].* = .{ 127, 0, 0, 1 };
    try t.expect(!own.allows(@ptrCast(&in)));
}

test "publicdial: connects to a judged address and names a refusal" {
    const t = std.testing;
    const any = struct {
        fn yes(_: *const Own, _: *const c.struct_sockaddr) bool {
            return true;
        }
    }.yes;
    const lfd = platform.socketCloexec(c.AF_INET, c.SOCK_STREAM, 0);
    try t.expect(lfd >= 0);
    var sa = std.mem.zeroes(c.struct_sockaddr_in);
    sa.sin_family = c.AF_INET;
    sa.sin_addr.s_addr = std.mem.nativeToBig(u32, c.INADDR_LOOPBACK);
    var len: c.socklen_t = @sizeOf(c.struct_sockaddr_in);
    try t.expectEqual(@as(c_int, 0), c.bind(lfd, @ptrCast(&sa), len));
    try t.expectEqual(@as(c_int, 0), c.listen(lfd, 1));
    try t.expectEqual(@as(c_int, 0), c.getsockname(lfd, @ptrCast(&sa), &len));
    const port = std.mem.bigToNative(u16, sa.sin_port);
    const got = dialJudged("127.0.0.1", port, 2_000, -1, any);
    try t.expect(got == .fd);
    try t.expectEqual(@as(c_int, 0), c.fcntl(got.fd, c.F_GETFL) & c.O_NONBLOCK);
    _ = c.close(got.fd);
    _ = c.close(lfd);
    const plain = dialAny("127.0.0.1", port, 2_000);
    try t.expectEqual(Failure.refused, plain.failed);
    try t.expectEqual(Failure.refused, dialJudged("127.0.0.1", port, 2_000, -1, any).failed);
}

test "publicdial: gives up when whoever asked has hung up" {
    const t = std.testing;
    // A listener whose queue is full drops every further SYN, so a
    // connection to it stays pending.
    const lfd = platform.socketCloexec(c.AF_INET, c.SOCK_STREAM, 0);
    try t.expect(lfd >= 0);
    defer _ = c.close(lfd);
    var sa = std.mem.zeroes(c.struct_sockaddr_in);
    sa.sin_family = c.AF_INET;
    sa.sin_addr.s_addr = std.mem.nativeToBig(u32, c.INADDR_LOOPBACK);
    var len: c.socklen_t = @sizeOf(c.struct_sockaddr_in);
    try t.expectEqual(@as(c_int, 0), c.bind(lfd, @ptrCast(&sa), len));
    // Darwin takes 0 for the longest queue it has.
    try t.expectEqual(@as(c_int, 0), c.listen(lfd, 1));
    try t.expectEqual(@as(c_int, 0), c.getsockname(lfd, @ptrCast(&sa), &len));
    const port = std.mem.bigToNative(u16, sa.sin_port);
    var filler: [4]c_int = @splat(-1);
    defer for (filler) |fd| {
        if (fd >= 0) _ = c.close(fd);
    };
    for (&filler) |*fd| switch (dialAny("127.0.0.1", port, 200)) {
        .fd => |got| fd.* = got,
        .failed => break,
    };
    if (std.mem.indexOfScalar(c_int, &filler, -1) == null) return error.SkipZigTest;
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer _ = c.close(pair[0]);
    _ = c.close(pair[1]);
    const before = clock.nowMs();
    try t.expect(dialJudged("127.0.0.1", port, 20_000, pair[0], null) == .failed);
    try t.expect(clock.nowMs() - before < 5_000);
}
