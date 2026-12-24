//! Which addresses are public, and address literals read the way a URL
//! parser writes them.
//!
//! The ranges mirror `sk_public_address` in `vendor/web_untrusted.c`, the
//! untrusted broker's connect-time test, range for range. Pure std: the
//! browser's request gate (`web/netpolicy.zig`), the proxy that checks what
//! a connection goes to (`web/publicproxy.zig`) and the session daemon
//! (`stream_open`, both through `publicdial.zig`) judge by this one table.

const std = @import("std");

/// An address literal, family-tagged. IPv4 must be canonical dotted quad
/// (a leading zero is octal to a URL parser, so it is refused, not read
/// as decimal); IPv6 may be bracketed, in any case or compression.
pub const Ip = union(enum) {
    v4: [4]u8,
    v6: [16]u8,

    pub fn eql(a: Ip, b: Ip) bool {
        return switch (a) {
            .v4 => |x| b == .v4 and std.mem.eql(u8, &x, &b.v4),
            .v6 => |x| b == .v6 and std.mem.eql(u8, &x, &b.v6),
        };
    }
};

pub fn ipLiteral(host: []const u8) ?Ip {
    var h = host;
    if (h.len >= 2 and h[0] == '[' and h[h.len - 1] == ']') h = h[1 .. h.len - 1];
    if (std.mem.indexOfScalar(u8, h, ':') != null) return .{ .v6 = parseV6(h) orelse return null };
    const a = std.Io.net.Ip4Address.parse(h, 0) catch return null;
    return .{ .v4 = a.bytes };
}

/// RFC 4291 text (one `::`, an optional dotted IPv4 tail, no zone). Not
/// `std.Io.net.Ip6Address.parse`: it refuses `::ffff:7f00:1`, the very
/// form Chromium canonicalizes IPv4-mapped hosts to.
fn parseV6(text: []const u8) ?[16]u8 {
    var groups: [8]u16 = @splat(0);
    var n: usize = 0;
    var gap: ?usize = null;
    var rest = text;
    if (std.mem.startsWith(u8, rest, "::")) {
        gap = 0;
        rest = rest[2..];
    } else if (rest.len != 0 and rest[0] == ':') return null;
    while (rest.len != 0) {
        const end = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
        const part = rest[0..end];
        if (std.mem.indexOfScalar(u8, part, '.') != null) {
            // A dotted IPv4 tail fills the last two groups and ends the text.
            if (end != rest.len or n > 6) return null;
            const v4 = std.Io.net.Ip4Address.parse(part, 0) catch return null;
            groups[n] = @as(u16, v4.bytes[0]) << 8 | v4.bytes[1];
            groups[n + 1] = @as(u16, v4.bytes[2]) << 8 | v4.bytes[3];
            n += 2;
            rest = "";
            break;
        }
        if (part.len == 0 or part.len > 4 or n == 8) return null;
        groups[n] = std.fmt.parseInt(u16, part, 16) catch return null;
        n += 1;
        rest = rest[end..];
        if (rest.len == 0) break;
        if (std.mem.startsWith(u8, rest, "::")) {
            if (gap != null) return null;
            gap = n;
            rest = rest[2..];
        } else {
            rest = rest[1..];
            if (rest.len == 0) return null;
        }
    }
    if (gap) |at| {
        if (n == 8) return null;
        const tail = n - at;
        var i: usize = 0;
        while (i < tail) : (i += 1) {
            groups[7 - i] = groups[n - 1 - i];
            groups[n - 1 - i] = 0;
        }
    } else if (n != 8) return null;
    var out: [16]u8 = undefined;
    for (groups, 0..) |g, i| std.mem.writeInt(u16, out[i * 2 ..][0..2], g, .big);
    return out;
}

/// The broker's `sk_public_v4`: everything IANA reserves as special-purpose,
/// multicast or reserved is not public.
pub fn publicV4(b: [4]u8) bool {
    if (b[0] == 0 or b[0] == 10 or b[0] == 127 or b[0] >= 224) return false;
    if (b[0] == 100 and (b[1] & 0xc0) == 64) return false;
    if (b[0] == 169 and b[1] == 254) return false;
    if (b[0] == 172 and (b[1] & 0xf0) == 16) return false;
    if (b[0] == 192 and (b[1] == 168 or (b[1] == 0 and (b[2] == 0 or b[2] == 2)) or (b[1] == 88 and b[2] == 99))) return false;
    if (b[0] == 198 and (b[1] == 18 or b[1] == 19 or (b[1] == 51 and b[2] == 100))) return false;
    if (b[0] == 203 and b[1] == 0 and b[2] == 113) return false;
    return true;
}

/// The broker's IPv6 half: an IPv4-mapped address is judged as its IPv4;
/// otherwise only 2000::/3 global unicast, minus 2001::/23 (Teredo and the
/// other protocol assignments), 2001:db8::/32, 2002::/16 (6to4) and 3fff::/20.
pub fn publicV6(b: [16]u8) bool {
    const mapped = [12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
    if (std.mem.eql(u8, b[0..12], &mapped)) return publicV4(b[12..16].*);
    if ((b[0] & 0xe0) != 0x20) return false;
    if (b[0] == 0x20 and b[1] == 0x01 and b[2] < 2) return false;
    if (b[0] == 0x20 and b[1] == 0x01 and b[2] == 0x0d and b[3] == 0xb8) return false;
    if (b[0] == 0x20 and b[1] == 0x02) return false;
    if (b[0] == 0x3f and b[1] == 0xff and (b[2] & 0xf0) == 0) return false;
    return true;
}

/// Whether `ip` is ordinary public unicast.
pub fn isPublic(ip: Ip) bool {
    return switch (ip) {
        .v4 => |b| publicV4(b),
        .v6 => |b| publicV6(b),
    };
}

/// An IPv4-mapped IPv6 address is the IPv4 host it names.
pub fn normalized(ip: Ip) Ip {
    const mapped = [12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
    if (ip == .v6 and std.mem.eql(u8, ip.v6[0..12], &mapped)) return .{ .v4 = ip.v6[12..16].* };
    return ip;
}

/// Whether the first `prefix` bits of two IPv6 addresses agree.
pub fn sameV6Net(a: [16]u8, b: [16]u8, prefix: u8) bool {
    const whole = @min(prefix, 128) / 8;
    if (!std.mem.eql(u8, a[0..whole], b[0..whole])) return false;
    const rest: u3 = @intCast(@min(prefix, 128) % 8);
    if (rest == 0) return true;
    const mask = @as(u8, 0xff) << @intCast(8 - @as(u4, rest));
    return a[whole] & mask == b[whole] & mask;
}

test "publicaddr: ranges, mapped addresses and IPv6 networks" {
    const t = std.testing;
    for ([_][]const u8{ "127.0.0.1", "10.1.2.3", "172.16.0.1", "192.168.1.1", "169.254.169.254", "100.64.0.1", "0.0.0.0", "224.0.0.1", "255.255.255.255", "198.18.0.1", "::", "::1", "fe80::1", "fc00::1", "fd12::1", "ff02::1", "::ffff:10.0.0.1", "64:ff9b::a00:1", "2001:db8::1", "2002:a00:1::", "2001::1" }) |text|
        try t.expect(!isPublic(ipLiteral(text).?));
    for ([_][]const u8{ "1.1.1.1", "93.184.216.34", "172.15.0.1", "172.32.0.1", "100.63.0.1", "2606:4700::1111", "::ffff:1.1.1.1" }) |text|
        try t.expect(isPublic(ipLiteral(text).?));
    try t.expect(normalized(ipLiteral("::ffff:1.2.3.4").?).eql(ipLiteral("1.2.3.4").?));
    try t.expect(normalized(ipLiteral("2606:4700::1").?).eql(ipLiteral("2606:4700::1").?));
    const a = ipLiteral("2a02:1:2:3::1").?.v6;
    try t.expect(sameV6Net(a, ipLiteral("2a02:1:2:3:ffff::9").?.v6, 64));
    try t.expect(!sameV6Net(a, ipLiteral("2a02:1:2:4::9").?.v6, 64));
    try t.expect(sameV6Net(a, ipLiteral("2a02:1:2:2::9").?.v6, 63));
    try t.expect(!sameV6Net(a, ipLiteral("2a02:1:2:1::9").?.v6, 63));
    try t.expect(!sameV6Net(a, ipLiteral("2a02:1:2:3::2").?.v6, 128));
    try t.expect(sameV6Net(a, ipLiteral("::").?.v6, 0));
}
