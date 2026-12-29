//! Which computers there are to look at and what to call each: this one,
//! those the config names, those a window shows a session of, and those
//! remembered. A computer is listed once, however its address is written.
//!
//! GTK-free, so the window and `sketerm mux list --all` look at the same ones.

const std = @import("std");
const glance = @import("../ipc/agentglance.zig");
const memory = @import("memory.zig");
const sshroute = @import("../mux/sshroute.zig");
const Config = @import("../config.zig").Config;

/// What this computer is called.
pub const HERE = "This computer";

pub const Host = struct {
    /// As it is dialled; "" = this computer.
    spec: []const u8,
    /// What its person calls it.
    label: []const u8,
};

/// Whether two specs reach the same computer: "box" and "ssh:box".
pub fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, sshroute.RemoteSpec.parse(a).host, sshroute.RemoteSpec.parse(b).host);
}

/// Whether a session at `spec` runs on another computer; null, "" and a
/// socket of ours are this one.
pub fn isAway(spec: ?[]const u8) bool {
    const s = spec orelse return false;
    return s.len > 0 and !std.mem.startsWith(u8, s, "sock:");
}

/// Whether two specs are of one computer, whichever of its daemons they
/// reach ("box" and "route:box#mcp-1"); null is this computer.
pub fn sameComputer(a: ?[]const u8, b: ?[]const u8) bool {
    if (!isAway(a) or !isAway(b)) return isAway(a) == isAway(b);
    var a_buf: [512]u8 = undefined;
    var b_buf: [512]u8 = undefined;
    return std.mem.eql(u8, placeLabel(null, &a_buf, a.?), placeLabel(null, &b_buf, b.?));
}

/// The plain spec of the computer a route with one stop ends at: "me@box"
/// of "route:me@box#mcp-1". Any other spec is its own.
pub fn direct(spec: []const u8) []const u8 {
    const r = sshroute.RouteSpec.parse(spec) catch return spec;
    // It points into `spec`, not into the parsed route.
    return if (r.hops().len == 1) r.hops()[0] else spec;
}

/// Whether `spec` reaches the daemon a computer's user works with, and not
/// the private one of an assistant's server there ("sock:…", "route:…#key").
pub fn isComputer(spec: []const u8) bool {
    return spec.len == 0 or glance.remotePerUser(spec);
}

/// The machine a host spec reaches, for people: `box`, `b via a`, or
/// `this machine`; a route's instance is not a place. With `cfg`, a
/// host its user named with a `[domain.<name>]` reads by that name.
pub fn placeLabel(cfg: ?*const Config, buf: []u8, spec: []const u8) []const u8 {
    if (std.mem.startsWith(u8, spec, "sock:")) return "this machine";
    if (!sshroute.RouteSpec.isRoute(spec)) return hostName(cfg, sshroute.RemoteSpec.parse(spec).host);
    const r = sshroute.RouteSpec.parse(spec) catch return spec;
    const hops = r.hops();
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll(hostName(cfg, hops[hops.len - 1])) catch return spec;
    if (hops.len > 1) {
        w.writeAll(" via ") catch return spec;
        for (hops[0 .. hops.len - 1], 0..) |hop, i| {
            if (i > 0) w.writeByte('/') catch return spec;
            w.writeAll(hostName(cfg, hop)) catch return spec;
        }
    }
    return w.buffered();
}

fn hostName(cfg: ?*const Config, host: []const u8) []const u8 {
    const config = cfg orelse return host;
    return if (config.domainForHost(host)) |d| d.name else host;
}

/// What to call the computer at `spec`, which lists have as `label`: nobody
/// knows one by its number, so that one goes by its own `hostname` ("" = not
/// known).
pub fn nameOver(label: []const u8, spec: []const u8, hostname: []const u8) []const u8 {
    const host = hostPart(spec);
    return if (hostname.len > 0 and isAddress(host) and std.mem.indexOf(u8, label, host) != null) hostname else label;
}

/// `name` without its middle when it is longer than `max` characters: what
/// tells two long names apart is often the end. In `buf` then.
pub fn shortName(buf: []u8, name: []const u8, max: usize) []const u8 {
    const all = std.unicode.utf8CountCodepoints(name) catch return name;
    if (all <= max) return name;
    const start = afterChars(name, max / 2);
    const end = afterChars(name, all - (max - max / 2 - 1));
    return std.fmt.bufPrint(buf, "{s}\u{2026}{s}", .{ name[0..start], name[end..] }) catch name;
}

/// Where in valid UTF-8 its first `n` characters end.
fn afterChars(text: []const u8, n: usize) usize {
    var at: usize = 0;
    for (0..n) |_| at += std.unicode.utf8ByteSequenceLength(text[at]) catch 1;
    return at;
}

/// "box" of "ssh:me@box".
pub fn hostPart(spec: []const u8) []const u8 {
    const bare = if (std.mem.indexOfScalar(u8, spec, ':')) |i| spec[i + 1 ..] else spec;
    return if (std.mem.lastIndexOfScalar(u8, bare, '@')) |i| bare[i + 1 ..] else bare;
}

/// Whether `host` is a number, not a name: "10.0.0.5", "fe80::1".
fn isAddress(host: []const u8) bool {
    if (std.mem.indexOfScalar(u8, host, ':') != null) return true;
    return host.len > 0 and std.mem.indexOfNone(u8, host, "0123456789.") == null;
}

/// Every computer to look at, this one first, in the arena. The config's
/// spelling of an address wins, since it says how to get there.
pub fn list(arena: std.mem.Allocator, cfg: *const Config, open: []const []const u8, remembered: []const *const memory.Machine) error{OutOfMemory}![]const Host {
    var out: std.ArrayList(Host) = .empty;
    try out.append(arena, .{ .spec = "", .label = HERE });
    for (cfg.domains.items) |*d| {
        if (d.host.len > 0) try add(arena, &out, cfg, try d.hostSpec(arena));
    }
    for (open) |spec| try add(arena, &out, cfg, spec);
    for (remembered) |m| try add(arena, &out, cfg, m.host);
    return out.items;
}

fn add(arena: std.mem.Allocator, out: *std.ArrayList(Host), cfg: *const Config, spec: []const u8) error{OutOfMemory}!void {
    if (!isComputer(spec)) return;
    for (out.items) |h| if (same(h.spec, spec)) return;
    var buf: [256]u8 = undefined;
    try out.append(arena, .{ .spec = try arena.dupe(u8, spec), .label = try arena.dupe(u8, placeLabel(cfg, &buf, spec)) });
}

const t = std.testing;

test "every computer once, by the name its person gave it" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cfg = try Config.loadFromBytes(t.allocator, "[domain.lab]\nhost = me@10.0.0.5\ntransport = ssh\n[domain.inbound]\npeers = true\n");
    defer cfg.deinit();
    const known: memory.Machine = .{ .host = "udp:box" };
    const here: memory.Machine = .{ .host = "" };
    const hosts = try list(arena, &cfg, &.{ "box", "me@10.0.0.5", "sock:/run/x/mux.sock", "route:box#mcp-1", "route:box/deep" }, &.{ &here, &known });
    try t.expectEqual(@as(usize, 4), hosts.len);
    try t.expectEqualStrings("", hosts[0].spec);
    try t.expectEqualStrings(HERE, hosts[0].label);
    // The config says how to dial it, and what it is called.
    try t.expectEqualStrings("ssh:me@10.0.0.5", hosts[1].spec);
    try t.expectEqualStrings("lab", hosts[1].label);
    try t.expectEqualStrings("box", hosts[2].spec);
    try t.expectEqualStrings("route:box/deep", hosts[3].spec);
    try t.expectEqualStrings("deep via box", hosts[3].label);
}

test "place labels name the machine, through its hops" {
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("box", placeLabel(null, &buf, "box"));
    try t.expectEqualStrings("box", placeLabel(null, &buf, "ssh:box"));
    try t.expectEqualStrings("box", placeLabel(null, &buf, "route:box#tmp-4"));
    try t.expectEqualStrings("b via a", placeLabel(null, &buf, "route:a/b"));
    try t.expectEqualStrings("c via a/b", placeLabel(null, &buf, "route:tor:a/b/c#hub"));
    try t.expectEqualStrings("this machine", placeLabel(null, &buf, "sock:/x/mux.sock"));
}

test "a session is on another computer unless its daemon is one of ours" {
    try t.expect(isAway("box"));
    try t.expect(isAway("route:box#mcp-1"));
    try t.expect(!isAway(null));
    try t.expect(!isAway(""));
    try t.expect(!isAway("sock:/run/x/mux.sock"));

    try t.expect(sameComputer("ssh:me@box", "me@box"));
    try t.expect(sameComputer("route:box#mcp-1", "udp:box"));
    try t.expect(sameComputer(null, "sock:/run/x/mux.sock"));
    try t.expect(!sameComputer("box", null));
    try t.expect(!sameComputer("box", "attic"));
    // The name of a stop is looked up on the one before it.
    try t.expect(!sameComputer("route:a/b", "b"));
}

test "a computer dialled by its number goes by its own name, when that is known" {
    try t.expectEqualStrings("attic", nameOver("me@10.0.0.5", "udp:me@10.0.0.5", "attic"));
    try t.expectEqualStrings("attic", nameOver("fe80::1", "fe80::1", "attic"));
    try t.expectEqualStrings("me@10.0.0.5", nameOver("me@10.0.0.5", "me@10.0.0.5", ""));
    // Its person named it, or dials it by a name already.
    try t.expectEqualStrings("lab", nameOver("lab", "me@10.0.0.5", "attic"));
    try t.expectEqualStrings("box", nameOver("box", "box", "attic"));

    try t.expectEqualStrings("me@10.0.0.5", direct("route:me@10.0.0.5#mcp-1"));
    try t.expectEqualStrings("route:a/b", direct("route:a/b"));
    try t.expectEqualStrings("udp:box", direct("udp:box"));
}

test "a long name loses its middle, and never half a character" {
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("buildserve\u{2026}nkfurt-01", shortName(&buf, "buildserver-frankfurt-01", 20));
    try t.expectEqualStrings("exactly-twenty-chars", shortName(&buf, "exactly-twenty-chars", 20));
    try t.expectEqualStrings("\u{e9}\u{e9}\u{2026}\u{e9}", shortName(&buf, "\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}", 4));
    try t.expectEqualStrings("\xff\xff\xff", shortName(&buf, "\xff\xff\xff", 2));
}
