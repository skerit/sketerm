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
