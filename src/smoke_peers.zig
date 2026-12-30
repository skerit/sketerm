//! Peer messaging stage of smoke-mux: real
//! `sketerm-mcp` servers message each other through the rig's broker.
//!
//! The servers reach the broker the way they reach the per-user daemon
//! (`connectLocalAutostartAt(null)`): an isolated `XDG_RUNTIME_DIR` whose
//! `sketerm/mux.sock` is a symlink to the rig socket, so no server can
//! reach the user's own daemon. `prepare` runs before the rig forks its
//! broker: the broker reads the mail TTL (`SKETERM_MUX_PEER_TTL_MS`), its
//! mailbox directory (`XDG_STATE_HOME`) and its config (`XDG_CONFIG_HOME`,
//! isolated so a developer's `peer_hub` never makes a rig broker dial)
//! when it starts.
//!
//! `runFederation` is the phase 2 stage: isolated daemons, exec'd
//! from the built sketerm-mux, one the hub, linked through a fake ssh; it
//! ends with a bare local connection acting as a hub's link.

const std = @import("std");
const c = @import("c.zig").c;
const mcpproc = @import("smoke/mcpproc.zig");
const muxrig = @import("smoke/muxrig.zig");
const patience = @import("smoke/patience.zig");
const daemon_peers = @import("mux/daemon_peers.zig");
const peeraddr = @import("ipc/peeraddr.zig");
const peermail = @import("mux/peermail.zig");
const peerwake = @import("mux/peerwake.zig");
const peerhold = @import("mux/peerhold.zig");
const mcp_peer = @import("ipc/mcp_peer.zig");
const muxclient = @import("mux/client.zig");
const mux_cli = @import("ipc/mux_cli.zig");
const nowMs = @import("util/clock.zig").nowMs;
const atomicwrite = @import("util/atomicwrite.zig");
const readfile = @import("util/readfile.zig");
const envutil = @import("util/env.zig");
const facts = @import("agent/facts.zig");
const peerwork = @import("mux/peerwork.zig");
const agentpush = @import("ipc/agentpush.zig");
const version = @import("version.zig");

pub fn fail(comptime msg: []const u8) noreturn {
    std.debug.print("smoke peers stage: FAIL: " ++ msg ++ "\n", .{});
    std.process.exit(1);
}

pub const Mcp = mcpproc.Mcp(fail);

/// The rig broker's mail TTL: long enough for a server restart, short
/// enough to wait out.
const TTL_MS: i64 = 5_000;
const TTL_TEXT = "5000";
/// One sweep period plus scheduling slack past the TTL.
const EXPIRY_BUDGET_MS: i64 = TTL_MS + daemon_peers.SWEEP_EVERY_MS + 4_000;
/// The rig broker's dormancy silence (`peerwake.SILENCE_ENV`): short
/// enough to wait out, long enough that no earlier step reads as dormant
/// (none of them reports a large context anyway).
const SILENCE_MS: i64 = 1_500;
const SILENCE_TEXT = "1500";

var root_buf: [64:0]u8 = undefined;
var rt_buf: [80:0]u8 = undefined;
var st_buf: [80:0]u8 = undefined;
var cfg_buf: [80:0]u8 = undefined;
var prepared = false;

pub fn mkdirOrFail(path: [:0]const u8) void {
    _ = c.mkdir(path.ptr, 0o700);
    if (c.access(path.ptr, c.F_OK) != 0) fail("mkdir of an isolated directory");
}

/// The short private directory of this rig (`prepare`).
pub fn rootDir() []const u8 {
    if (!prepared) fail("prepare() must run before a stage with daemons of its own");
    return std.mem.sliceTo(&root_buf, 0);
}

/// After the rig's broker stopped, when the rig passed.
pub fn tidy(comptime rig: []const u8) void {
    muxrig.tidy(rig, std.mem.sliceTo(&root_buf, 0));
}

/// Before the rig forks its broker: a short private root, the broker's
/// state home inside it (mailboxes never land in the user's), the TTL.
pub fn prepare() void {
    const root = std.fmt.bufPrintSentinel(&root_buf, "/tmp/skp-{d}", .{c.getpid()}, 0) catch unreachable;
    const rt = std.fmt.bufPrintSentinel(&rt_buf, "{s}/rt", .{root}, 0) catch unreachable;
    const st = std.fmt.bufPrintSentinel(&st_buf, "{s}/st", .{root}, 0) catch unreachable;
    const cfg = std.fmt.bufPrintSentinel(&cfg_buf, "{s}/cfg", .{root}, 0) catch unreachable;
    mkdirOrFail(root);
    mkdirOrFail(rt);
    mkdirOrFail(st);
    mkdirOrFail(cfg);
    _ = c.setenv("XDG_STATE_HOME", st.ptr, 1);
    _ = c.setenv("XDG_CONFIG_HOME", cfg.ptr, 1);
    _ = c.setenv(daemon_peers.TTL_ENV, TTL_TEXT, 1);
    _ = c.setenv(peerwake.SILENCE_ENV, SILENCE_TEXT, 1);
    // Long enough to gather a burst, short enough for the rig's waits.
    _ = c.setenv(mcp_peer.PUSH_DELAY_ENV, "500", 1);
    prepared = true;
}

/// What would point a server at the developer's own sketerm, or name it.
pub const UNSET = [_][*:0]const u8{
    "SKETERM_SOCKET",
    "SKETERM_PANE_ID",
    "SKETERM_MUX_SOCKET",
    "SKETERM_SESSION",
    "SKETERM_SESSION_ORIGIN_ID",
    "SKETERM_PEER_NAME",
};

/// The pane session origin id of section d2's servers, and the address
/// it yields.
const PANE_ORIGIN = "3fa9c2e17b0d4e5f8a6b1c2d3e4f5a6b";
const PANE_ADDR = peeraddr.PANE_PREFIX ++ PANE_ORIGIN[0..peeraddr.PANE_CHARS];

const Stage = struct {
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    exe: [*:0]const u8,

    fn env(self: *Stage, name: ?[*:0]const u8) []const [2][*:0]const u8 {
        const base = [_][2][*:0]const u8{
            .{ "XDG_RUNTIME_DIR", &rt_buf },
            .{ "XDG_STATE_HOME", &st_buf },
            .{ "XDG_CONFIG_HOME", &cfg_buf },
        };
        const out = self.arena.alloc([2][*:0]const u8, base.len + 1) catch fail("oom");
        @memcpy(out[0..base.len], &base);
        if (name) |n| {
            out[base.len] = .{ "SKETERM_PEER_NAME", n };
            return out;
        }
        return out[0..base.len];
    }

    /// `env(null)` inside a sketerm pane named "Zenit" whose session
    /// origin id is `PANE_ORIGIN`.
    fn paneEnv(self: *Stage) []const [2][*:0]const u8 {
        const base = self.env(null);
        const out = self.arena.alloc([2][*:0]const u8, base.len + 2) catch fail("oom");
        @memcpy(out[0..base.len], base);
        out[base.len] = .{ "SKETERM_SESSION", "Zenit" };
        out[base.len + 1] = .{ "SKETERM_SESSION_ORIGIN_ID", PANE_ORIGIN };
        return out;
    }

    /// A server started in that pane.
    fn paneServer(self: *Stage) Mcp {
        return Mcp.spawnWith(self.allocator, self.exe, .{ .extra = &.{"--no-record"}, .unset_env = &UNSET, .set_env = self.paneEnv() });
    }

    /// A server registered under `name` (null: none, anon), started
    /// directly or under a parent shell carrying `under`.
    fn server(self: *Stage, name: ?[*:0]const u8, under: ?[]const [*:0]const u8) Mcp {
        return Mcp.spawnWith(self.allocator, self.exe, .{
            .extra = if (under == null) &.{"--no-record"} else &.{},
            .under = under,
            .unset_env = &UNSET,
            .set_env = self.env(name),
        });
    }

    /// A server under a parent shell that also runs the scripts dropped
    /// in `runs` (`runInTree`): processes of its client's tree.
    fn serverWithTree(self: *Stage, name: [*:0]const u8, runs: [*:0]const u8) Mcp {
        return Mcp.spawnWith(self.allocator, self.exe, .{
            .under = &.{},
            .runs_dir = runs,
            .unset_env = &UNSET,
            .set_env = self.env(name),
        });
    }
};

/// What a script run inside a server's client tree printed, and its status.
pub const TreeRun = struct { out: []const u8, rc: []const u8 };

var tree_seq: u32 = 0;

/// Drop `body` (a sh command line; `{exe}` is the sketerm-mcp binary)
/// in `runs` and wait for the parent shell to have run it: its stdout,
/// stderr dropped, and exit status.
pub fn runInTree(arena: std.mem.Allocator, runs: []const u8, exe: [*:0]const u8, body: []const u8, comptime what: []const u8) TreeRun {
    tree_seq += 1;
    const base = std.fmt.allocPrint(arena, "{s}/r{d}", .{ runs, tree_seq }) catch fail("oom");
    const cmd = std.mem.replaceOwned(u8, arena, body, "{exe}", std.mem.span(exe)) catch fail("oom");
    const script = std.fmt.allocPrint(arena, "{s} > '{s}.out' 2>/dev/null; echo $? > '{s}.rc.tmp'; mv '{s}.rc.tmp' '{s}.rc'\n", .{ cmd, base, base, base, base }) catch fail("oom");
    atomicwrite.writeFile(std.fmt.allocPrint(arena, "{s}.sh", .{base}) catch fail("oom"), script, 0o600) catch fail(what ++ ": write the script");
    const rc_path = std.fmt.allocPrint(arena, "{s}.rc", .{base}) catch fail("oom");
    const deadline = nowMs() + 10_000;
    while (nowMs() < deadline) {
        if (readfile.capped(arena, rc_path, 64)) |rc| {
            const out = readfile.capped(arena, std.fmt.allocPrint(arena, "{s}.out", .{base}) catch fail("oom"), 1 << 20) orelse fail(what ++ ": no output file");
            return .{ .out = out, .rc = std.mem.trimEnd(u8, rc, "\n") };
        }
        _ = c.usleep(20_000);
    }
    fail(what ++ ": the script never ran in the server's tree");
}

/// Write `bytes` to `<runs>/<name>`; its path.
pub fn inputFile(arena: std.mem.Allocator, runs: []const u8, name: []const u8, bytes: []const u8) []const u8 {
    const p = std.fmt.allocPrint(arena, "{s}/{s}", .{ runs, name }) catch fail("oom");
    atomicwrite.writeFile(p, bytes, 0o600) catch fail("write an input file");
    return p;
}

/// Poll `m`'s peer_list until `address` shows `state`.
fn awaitState(m: *Mcp, arena: std.mem.Allocator, address: []const u8, state: []const u8, comptime what: []const u8) std.json.ObjectMap {
    const deadline = nowMs() + 10_000;
    while (nowMs() < deadline) {
        if (listed(m, arena, address, what)) |p| {
            if (std.mem.eql(u8, str(p, "state", what), state)) return p;
        }
        _ = c.usleep(50_000);
    }
    fail(what ++ ": the peer never showed the state its hook reported");
}

/// A hook or status line run printed nothing and exited 0.
fn expectSilentOk(r: TreeRun, comptime what: []const u8) void {
    if (r.out.len != 0) fail(what ++ ": printed on stdout");
    if (!std.mem.eql(u8, r.rc, "0")) fail(what ++ ": did not exit 0");
}

/// One tools/call: its result (skipping notification lines).
fn resultOf(m: *Mcp, arena: std.mem.Allocator, tool: []const u8, args: []const u8, comptime what: []const u8) struct { line: []const u8, result: std.json.ObjectMap } {
    m.sendToolAllocated(tool, args);
    const deadline = nowMs() + 20_000;
    while (nowMs() < deadline) {
        const line = arena.dupe(u8, m.recvLine(20_000)) catch fail("oom");
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch fail(what ++ ": reply is not JSON");
        if (v != .object) continue;
        const id = v.object.get("id") orelse continue;
        if (id != .integer or id.integer != m.id) continue;
        return .{ .line = line, .result = (v.object.get("result") orelse fail(what ++ ": no result")).object };
    }
    fail(what ++ ": no reply");
}

fn isError(result: std.json.ObjectMap) bool {
    const e = result.get("isError") orelse return false;
    return e == .bool and e.bool;
}

/// One tools/call: its structuredContent.
pub fn call(m: *Mcp, arena: std.mem.Allocator, tool: []const u8, args: []const u8, comptime what: []const u8) std.json.ObjectMap {
    const r = resultOf(m, arena, tool, args, what);
    if (isError(r.result)) {
        std.debug.print("{s}\n", .{r.line});
        fail(what ++ ": error result");
    }
    const sc = r.result.get("structuredContent") orelse fail(what ++ ": no structuredContent");
    return sc.object;
}

/// One tools/call that must fail: its error code.
pub fn callErrorCode(m: *Mcp, arena: std.mem.Allocator, tool: []const u8, args: []const u8, comptime what: []const u8) []const u8 {
    const r = resultOf(m, arena, tool, args, what);
    if (!isError(r.result)) fail(what ++ ": not an error result");
    const sc = r.result.get("structuredContent") orelse fail(what ++ ": no structuredContent");
    return str((sc.object.get("error") orelse fail(what ++ ": no error")).object, "code", what);
}

pub fn str(o: std.json.ObjectMap, key: []const u8, comptime what: []const u8) []const u8 {
    const v = o.get(key) orelse fail(what ++ ": a fact is missing");
    if (v != .string) fail(what ++ ": a fact is not a string");
    return v.string;
}

pub fn boolOf(o: std.json.ObjectMap, key: []const u8, comptime what: []const u8) bool {
    const v = o.get(key) orelse fail(what ++ ": a flag is missing");
    if (v != .bool) fail(what ++ ": a flag is not a bool");
    return v.bool;
}

pub fn expectStr(o: std.json.ObjectMap, key: []const u8, want: []const u8, comptime what: []const u8) void {
    const got = str(o, key, what);
    if (!std.mem.eql(u8, got, want)) {
        std.debug.print("{s}: got \"{s}\", want \"{s}\"\n", .{ key, got, want });
        fail(what);
    }
}

pub fn contains(hay: []const u8, needle: []const u8, comptime what: []const u8) void {
    if (std.mem.indexOf(u8, hay, needle) == null) {
        std.debug.print("missing \"{s}\" in:\n{s}\n", .{ needle, hay });
        fail(what);
    }
}

/// `capabilities.peers` once the broker answered the registration.
pub fn registered(m: *Mcp, arena: std.mem.Allocator, comptime what: []const u8) std.json.ObjectMap {
    const deadline = nowMs() + 10_000;
    while (nowMs() < deadline) {
        const caps = call(m, arena, "capabilities", "{}", what ++ " capabilities");
        const peers = (caps.get("peers") orelse fail(what ++ ": capabilities has no peers")).object;
        if (!boolOf(peers, "available", what)) {
            std.debug.print("peers: {s}\n", .{str(peers, "reason", what)});
            fail(what ++ ": capabilities.peers.available is false");
        }
        if (str(peers, "address", what).len > 0) return peers;
        _ = c.usleep(50_000);
    }
    fail(what ++ ": the broker never answered the registration");
}

/// peer_send's structuredContent.
pub fn send(m: *Mcp, arena: std.mem.Allocator, to: []const u8, text: []const u8, comptime what: []const u8) std.json.ObjectMap {
    const args = std.fmt.allocPrint(arena, "{{\"to\":{f},\"text\":{f}}}", .{ std.json.fmt(to, .{}), std.json.fmt(text, .{}) }) catch fail("oom");
    const r = call(m, arena, "peer_send", args, what);
    if (!boolOf(r, "available", what)) fail(what ++ ": peer_send says peers are unavailable");
    return r;
}

fn expectRefused(m: *Mcp, arena: std.mem.Allocator, to: []const u8, text: []const u8, reason: []const u8, comptime what: []const u8) void {
    const r = send(m, arena, to, text, what);
    expectStr(r, "outcome", "refused", what ++ ": outcome");
    expectStr(r, "reason", reason, what ++ ": reason");
}

fn items(m: *Mcp, arena: std.mem.Allocator, comptime what: []const u8) []std.json.Value {
    const r = call(m, arena, "peer_read", "{}", what);
    var out: std.ArrayList(std.json.Value) = .empty;
    for ((r.get("items") orelse fail(what ++ ": peer_read has no items")).array.items) |it| {
        for (left_unread) |id| {
            if (std.mem.eql(u8, str(it.object, "id", what), id)) break;
        } else out.append(arena, it) catch fail("oom");
    }
    return out.items;
}

/// Messages nobody will read here, one to erin and one to gina: their sender hears that at some moment of a
/// later stage.
var left_unread: [2][]const u8 = @splat("");

/// peer_read until it returns something (bounded); exactly one item.
pub fn readOne(m: *Mcp, arena: std.mem.Allocator, budget_ms: i64, comptime what: []const u8) std.json.ObjectMap {
    const deadline = nowMs() + budget_ms;
    while (nowMs() < deadline) {
        const got = items(m, arena, what);
        if (got.len > 1) {
            std.debug.print("peers: {f}\n", .{std.json.fmt(got, .{})});
            fail(what ++ ": more than the one item expected");
        }
        if (got.len == 1) return got[0].object;
        _ = c.usleep(100_000);
    }
    fail(what ++ ": nothing arrived");
}

pub fn expectNothing(m: *Mcp, arena: std.mem.Allocator, comptime what: []const u8) void {
    const got = items(m, arena, what);
    if (got.len == 0) return;
    std.debug.print("peers: {f}\n", .{std.json.fmt(got, .{})});
    fail(what ++ ": an item was handed out twice");
}

/// The peer_list line for `address`: an address, an alias, or
/// `<via host>/<alias>` for a peer of a federated host; null when none.
fn listed(m: *Mcp, arena: std.mem.Allocator, address: []const u8, comptime what: []const u8) ?std.json.ObjectMap {
    const r = call(m, arena, "peer_list", "{\"detail\":true}", what);
    for ((r.get("peers") orelse fail(what ++ ": no peers")).array.items) |p| {
        if (std.mem.eql(u8, str(p.object, "address", what), address)) return p.object;
        const alias = if (p.object.get("alias")) |v| v.string else continue;
        if (std.mem.eql(u8, alias, address)) return p.object;
        const via = if (p.object.get("via_host")) |v| v.string else continue;
        if (address.len == via.len + 1 + alias.len and std.mem.startsWith(u8, address, via) and address[via.len] == '/' and std.mem.endsWith(u8, address, alias)) return p.object;
    }
    return null;
}

/// The durable address a program named `name` registers (`n-`...).
fn namedAddr(arena: std.mem.Allocator, name: []const u8) []const u8 {
    var b: [peeraddr.NAMED_NAME_LEN]u8 = undefined;
    return arena.dupe(u8, peeraddr.namedAddress(&b, name) orelse fail("a name without a slug")) catch fail("oom");
}

/// `host/alias` without its host.
fn aliasPart(addr: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, addr, '/')) |i| addr[i + 1 ..] else addr;
}

/// `m`'s peer_list text (the content lane, what a text reader gets).
fn listText(m: *Mcp, arena: std.mem.Allocator, comptime what: []const u8) []const u8 {
    m.sendToolAllocated("peer_list", "{}");
    const deadline = nowMs() + 20_000;
    while (nowMs() < deadline) {
        const line = arena.dupe(u8, m.recvLine(20_000)) catch fail("oom");
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch fail(what ++ ": reply is not JSON");
        if (v != .object) continue;
        const id = v.object.get("id") orelse continue;
        if (id != .integer or id.integer != m.id) continue;
        const content = ((v.object.get("result") orelse fail(what ++ ": no result")).object.get("content") orelse fail(what ++ ": no content")).array.items;
        var aw: std.Io.Writer.Allocating = .init(arena);
        for (content) |part| if (part.object.get("text")) |tx| aw.writer.writeAll(tx.string) catch fail("oom");
        return aw.written();
    }
    fail(what ++ ": no peer_list reply");
}

/// What `m`'s peer_list text says, into the log (`what` tags it).
fn printList(m: *Mcp, arena: std.mem.Allocator, comptime what: []const u8) void {
    const text = listText(m, arena, what);
    std.debug.print("smoke: peers: " ++ what ++ " peer_list text:\n", .{});
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| std.debug.print("    {s}\n", .{l});
}

/// Poll `m`'s peer_list until `address` is offline (`gone_entirely`:
/// not listed at all).
pub fn awaitOffline(m: *Mcp, arena: std.mem.Allocator, address: []const u8, gone_entirely: bool, comptime what: []const u8) void {
    const deadline = nowMs() + 10_000;
    while (nowMs() < deadline) {
        if (listed(m, arena, address, what)) |p| {
            if (!gone_entirely and !boolOf(p, "live", what)) return;
        } else if (gone_entirely) return;
        _ = c.usleep(50_000);
    }
    fail(what ++ ": the stopped server is still listed live");
}

fn expectLiveDurable(m: *Mcp, arena: std.mem.Allocator, address: []const u8, comptime what: []const u8) void {
    const p = listed(m, arena, address, what) orelse fail(what ++ ": a live peer is not listed");
    if (!boolOf(p, "live", what)) fail(what ++ ": a live peer is listed offline");
    if (!boolOf(p, "durable", what)) fail(what ++ ": a named peer is not durable");
    expectStr(p, "state", "unknown", what ++ ": a peer without hooks reports a state");
}

/// Poll `m`'s peer_list until `address` is live with `subject` (null: none).
fn awaitSubject(m: *Mcp, arena: std.mem.Allocator, address: []const u8, subject: ?[]const u8, comptime what: []const u8) void {
    const deadline = nowMs() + 10_000;
    while (nowMs() < deadline) {
        if (listed(m, arena, address, what)) |p| {
            const got: ?[]const u8 = if (p.get("subject")) |v| (if (v == .string) v.string else null) else null;
            const matches = if (subject) |want| (got != null and std.mem.eql(u8, got.?, want)) else got == null;
            if (boolOf(p, "live", what) and matches) return;
        }
        _ = c.usleep(50_000);
    }
    fail(what ++ ": peer_list never showed the expected subject");
}

/// The list entry of the session called `name` on the rig's broker.
fn listedSession(conn: *muxclient.Conn, arena: std.mem.Allocator, name: []const u8, comptime what: []const u8) mux_cli.SessionInfo {
    conn.sendFrame(.list, "") catch fail(what ++ ": list send");
    const f = conn.recvExpectFor(&.{.welcome}, 10_000) catch fail(what ++ ": list reply");
    defer f.deinit(conn.allocator);
    const w = std.json.parseFromSliceLeaky(mux_cli.Welcome, arena, arena.dupe(u8, f.payload) catch fail("oom"), .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch fail(what ++ ": list parse");
    for (w.sessions) |s| if (std.mem.eql(u8, s.name, name)) return s;
    fail(what ++ ": the session is not listed");
}

/// Poll the list until `name` has an assistant in `state`; its entry.
fn awaitAssistant(conn: *muxclient.Conn, arena: std.mem.Allocator, name: []const u8, state: []const u8, comptime what: []const u8) mux_cli.SessionInfo {
    const deadline = nowMs() + 10_000;
    while (true) {
        const s = listedSession(conn, arena, name, what);
        if (s.assistant) |it| if (std.mem.eql(u8, it.state, state)) return s;
        if (nowMs() > deadline) fail(what);
        _ = c.usleep(50_000);
    }
}

/// Poll the list until the assistant of `name` has `subject`, which it learns later than it is listed; its entry.
fn awaitAbout(conn: *muxclient.Conn, arena: std.mem.Allocator, name: []const u8, subject: []const u8, comptime what: []const u8) mux_cli.SessionInfo {
    const deadline = nowMs() + patience.wait(10_000);
    while (true) {
        const s = listedSession(conn, arena, name, what);
        const got = if (s.assistant) |it| it.subject else "";
        if (std.mem.eql(u8, got, subject)) return s;
        if (nowMs() > deadline) {
            std.debug.print("smoke peers stage: the subject is '{s}', wanted '{s}'\n", .{ got, subject });
            fail(what);
        }
        _ = c.usleep(50_000);
    }
}

/// Poll until `m` is told that its own alias is `alias`.
fn awaitAlias(m: *Mcp, arena: std.mem.Allocator, alias: []const u8, comptime what: []const u8) void {
    const deadline = nowMs() + 10_000;
    while (true) {
        const got = str(registered(m, arena, what), "alias", what);
        if (std.mem.eql(u8, got, alias)) return;
        if (nowMs() > deadline) {
            std.debug.print("{s}: the alias is '{s}', wanted '{s}'\n", .{ what, got, alias });
            fail(what ++ " never became the alias");
        }
        _ = c.usleep(100_000);
    }
}

fn awaitNoAssistant(conn: *muxclient.Conn, arena: std.mem.Allocator, name: []const u8, comptime what: []const u8) void {
    const deadline = nowMs() + 10_000;
    while (listedSession(conn, arena, name, what).assistant != null) {
        if (nowMs() > deadline) fail(what);
        _ = c.usleep(50_000);
    }
}

fn awaitConversation(conn: *muxclient.Conn, arena: std.mem.Allocator, name: []const u8, id: []const u8, comptime what: []const u8) void {
    const deadline = nowMs() + 10_000;
    while (true) {
        const got = if (listedSession(conn, arena, name, what).assistant) |a| a.conversation else "";
        if (std.mem.eql(u8, got, id)) return;
        if (nowMs() > deadline) {
            std.debug.print("smoke peers stage: the list says '{s}', wanted '{s}'\n", .{ got, id });
            fail(what);
        }
        _ = c.usleep(50_000);
    }
}

/// The pid of a session's first process.
fn sessionPid(conn: *muxclient.Conn, arena: std.mem.Allocator, name: []const u8) i32 {
    conn.sendFrame(.list, "") catch fail("list send");
    const f = conn.recvExpectFor(&.{.welcome}, 10_000) catch fail("list reply");
    defer f.deinit(conn.allocator);
    const List = struct { sessions: []const struct { name: []const u8 = "", pid: i32 = 0 } = &.{} };
    const l = std.json.parseFromSliceLeaky(List, arena, arena.dupe(u8, f.payload) catch fail("oom"), .{ .ignore_unknown_fields = true }) catch fail("list parse");
    for (l.sessions) |s| if (std.mem.eql(u8, s.name, name) and s.pid > 0) return s.pid;
    fail("no pid listed for the session");
}

pub fn run(allocator: std.mem.Allocator, sock_path: []const u8, exe: [*:0]const u8) void {
    if (!prepared) fail("prepare() must run before the broker is forked");
    const started = nowMs();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stage = Stage{ .allocator = allocator, .arena = arena, .exe = exe };

    // The isolated runtime dir's per-user socket IS the rig broker.
    {
        var dir_buf: [96:0]u8 = undefined;
        const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}/sketerm", .{std.mem.sliceTo(&rt_buf, 0)}, 0) catch unreachable;
        mkdirOrFail(dir);
        var link_buf: [112:0]u8 = undefined;
        const link = std.fmt.bufPrintSentinel(&link_buf, "{s}/mux.sock", .{dir}, 0) catch unreachable;
        var target_buf: [256:0]u8 = undefined;
        const target = std.fmt.bufPrintSentinel(&target_buf, "{s}", .{sock_path}, 0) catch fail("socket path too long");
        _ = c.unlink(link.ptr);
        if (c.symlink(target.ptr, link.ptr) != 0) fail("symlink the per-user socket to the rig broker");
    }

    // -- a. two named servers see each other --
    // 2. alice and bob register under SKETERM_PEER_NAME: capabilities
    //    report peers available, durable, with that name as their alias.
    // alice's parent shell stands in for her Claude Code: the hook and
    // status line runs of section h are processes of its tree.
    const runs = std.fmt.allocPrintSentinel(arena, "{s}/runs", .{std.mem.sliceTo(&root_buf, 0)}, 0) catch fail("oom");
    mkdirOrFail(runs);
    var alice = stage.serverWithTree("alice", runs.ptr);
    alice.initialize();
    var bob = stage.server("bob", null);
    bob.initialize();
    for ([_]struct { m: *Mcp, name: []const u8 }{ .{ .m = &alice, .name = "alice" }, .{ .m = &bob, .name = "bob" } }) |s| {
        const caps = registered(s.m, arena, "2. registration");
        expectStr(caps, "alias", s.name, "2. capabilities.peers.alias");
        if (!boolOf(caps, "durable", "2.")) fail("2. a named server is not durable");
        if (boolOf(caps, "name_taken", "2.")) fail("2. a free name reads as taken");
        if (!boolOf(caps, "dedup", "2.")) fail("2. capabilities.peers.dedup is false on a daemon that answers duplicates");
    }
    // 3. each one's peer_list shows both, live, durable, state unknown.
    for ([_]*Mcp{ &alice, &bob }) |m| {
        expectLiveDurable(m, arena, "alice", "3. peer_list alice");
        expectLiveDurable(m, arena, "bob", "3. peer_list bob");
    }
    std.debug.print("smoke: peers: two named servers list each other ok\n", .{});

    // -- b. delivery to a live server, handed out once --
    // 4. alice -> bob: delivered.
    const hello = send(&alice, arena, "bob", "hello bob, this is the body", "4. send to live bob");
    expectStr(hello, "outcome", "delivered", "4. outcome to a live server");
    // bob's client is no Claude Code with the channel and runs no follower:
    // nothing is pushed into its session, and the sender is told so.
    if (!boolOf(hello, "to_polls", "4.")) fail("4. a recipient nothing is pushed into does not read as polling");
    if (!boolOf(listed(&alice, arena, "bob", "4. list") orelse fail("4. bob not listed"), "polls", "4.")) fail("4. peer_list does not mark bob polls");
    const hello_id = str(hello, "id", "4.");
    // 5. bob's peer_read returns it with the composed text.
    {
        const it = readOne(&bob, arena, 5_000, "5. bob peer_read");
        expectStr(it, "kind", "message", "5. kind");
        expectStr(it, "id", hello_id, "5. id");
        expectStr(it, "from_alias", "alice", "5. from");
        expectStr(it, "text", "hello bob, this is the body", "5. text");
        const content = str(it, "content", "5.");
        contains(content, "Peer message from alice (", "5. the composed sender line");
        contains(content, "Reply with peer_send to \"alice\".", "5. the reply hint");
        contains(content, "\n\nhello bob, this is the body", "5. the body after a blank line");
        if (std.mem.indexOf(u8, content, agentpush.QUEUED_CLAUSE) != null) fail("5. live delivery reads as offline");
    }
    // 6. a second read hands out nothing.
    expectNothing(&bob, arena, "6. bob peer_read again");
    std.debug.print("smoke: peers: live delivery, read once ok\n", .{});

    // -- c. a durable address while its server is away --
    // 7. bob stops; alice's list shows him offline.
    bob.closeStdinWait();
    awaitOffline(&alice, arena, "bob", false, "7. bob offline");
    // 8. alice -> bob: queued.
    const away = send(&alice, arena, "bob", "sent while you were away", "8. send to offline bob");
    expectStr(away, "outcome", "queued", "8. outcome to an offline durable address");
    const away_id = str(away, "id", "8.");
    // 9. a new bob (under a parent shell, for the follower below) gets it,
    //    worded as offline mail.
    var bob2 = stage.server("bob", &.{});
    bob2.initialize();
    {
        const caps = registered(&bob2, arena, "9. bob again");
        expectStr(caps, "alias", "bob", "9. the restarted server's alias");
        if (boolOf(caps, "name_taken", "9.")) fail("9. the restarted server found its own old name taken");
        const it = readOne(&bob2, arena, 5_000, "9. bob2 peer_read");
        expectStr(it, "id", away_id, "9. id");
        if (!boolOf(it, "queued", "9.")) fail("9. queued mail is not marked queued");
        const content = str(it, "content", "9.");
        contains(content, agentpush.QUEUED_CLAUSE, "9. offline wording");
        contains(content, "\n\nsent while you were away", "9. body");
    }
    expectNothing(&bob2, arena, "9. bob2 peer_read again");
    // 10. refusals: a never-seen name, oneself, an oversized text.
    expectRefused(&alice, arena, "nobody-here", "hi", "unknown_address", "10. unknown address");
    expectRefused(&alice, arena, "alice", "hi", "self", "10. self");
    {
        const big = arena.alloc(u8, 70 * 1024) catch fail("oom");
        @memset(big, 'x');
        expectRefused(&alice, arena, "bob", big, "too_large", "10. too large");
    }
    std.debug.print("smoke: peers: queued for an offline durable name, offline wording, refusals ok\n", .{});

    // -- f. the opencode route: an agent-wait --server follower --
    // 11. the plugin's own argv against bob2's parent (the shell).
    {
        var pid_buf: [16:0]u8 = undefined;
        const parent = std.fmt.bufPrintSentinel(&pid_buf, "{d}", .{bob2.pid}, 0) catch unreachable;
        var follower = Mcp.spawnWith(allocator, exe, .{
            .extra = &.{ "agent-wait", "--server", "--follow", "--json", "--parent", parent.ptr },
            .unset_env = &UNSET,
            .set_env = stage.env(null),
        });
        // 12. alice -> bob twice in a burst: the follower prints ONE wake-up
        // carrying both, and an identical resend is not sent again.
        const via = send(&alice, arena, "bob", "pushed to the follower", "12. send to followed bob");
        expectStr(via, "outcome", "delivered", "12. outcome");
        expectStr(send(&alice, arena, "bob", "and a second one", "12. second send"), "outcome", "delivered", "12. second outcome");
        const again = send(&alice, arena, "bob", "pushed to the follower", "12. identical resend");
        expectStr(again, "id", str(via, "id", "12."), "12. a resend answers the first send's id");
        if (!boolOf(again, "duplicate", "12. resend")) fail("12. the resend is not marked a duplicate");
        if (via.get("duplicate") != null) fail("12. a first send is marked a duplicate");
        const deadline = nowMs() + 10_000;
        var woke: ?std.json.ObjectMap = null;
        while (woke == null) {
            const line = follower.recvLineOrNull(deadline - nowMs()) orelse fail("12. the follower printed no wake-up");
            const v = std.json.parseFromSliceLeaky(std.json.Value, arena, arena.dupe(u8, line) catch fail("oom"), .{}) catch continue;
            if (v != .object) continue;
            const ty = v.object.get("type") orelse continue;
            if (ty == .string and std.mem.eql(u8, ty.string, "end")) fail("12. the follower ended before the wake-up");
            if (ty == .string and std.mem.eql(u8, ty.string, "wake")) woke = v.object;
        }
        const content = str(woke.?, "content", "12.");
        contains(content, "2 peer items arrived together:", "12. one wake-up for the burst");
        contains(content, "Peer message from alice (", "12. the follower's composed line");
        contains(content, "\n\npushed to the follower", "12. the follower's body");
        contains(content, "\n\nand a second one", "12. the burst's second message");
        if (std.mem.indexOf(u8, content, "pushed to the follower").? != std.mem.lastIndexOf(u8, content, "pushed to the follower").?) fail("12. the resend was delivered again");
        // 13. handed out by the follower: peer_read does not repeat it.
        expectNothing(&bob2, arena, "13. bob2 peer_read after the follower");
        follower.terminate();
    }
    std.debug.print("smoke: peers: agent-wait --server follower delivery (the opencode route) ok\n", .{});

    // -- d. a non-durable server --
    // 14. no name, no session: an anon address, not durable; mail to it
    //     is delivered while it lives.
    var anon = stage.server(null, null);
    anon.initialize();
    const anon_addr = blk: {
        const caps = registered(&anon, arena, "14. anon");
        const a = arena.dupe(u8, str(caps, "address", "14.")) catch fail("oom");
        if (!std.mem.startsWith(u8, a, "anon-")) fail("14. an unnamed server's address is not anon-");
        if (boolOf(caps, "durable", "14.")) fail("14. an anon address is durable");
        break :blk a;
    };
    expectStr(send(&alice, arena, anon_addr, "to the anon peer", "14. send to anon"), "outcome", "delivered", "14. outcome to a live anon");
    expectStr(readOne(&anon, arena, 5_000, "14. anon peer_read"), "text", "to the anon peer", "14. anon text");
    // 15. once it is gone, its address is refused not_durable_gone.
    anon.closeStdinWait();
    awaitOffline(&alice, arena, anon_addr, true, "15. anon gone");
    expectRefused(&alice, arena, anon_addr, "too late", "not_durable_gone", "15. gone anon");
    std.debug.print("smoke: peers: anon address delivered while live, not_durable_gone after ok\n", .{});

    // -- d2. a server in a sketerm pane --
    // 15a. the pane session is named "Zenit": the address is p- plus its
    //      origin id's start, never the name, and it is durable.
    {
        var pane = stage.paneServer();
        pane.initialize();
        const caps = registered(&pane, arena, "15a. pane server");
        expectStr(caps, "address", PANE_ADDR, "15a. the pane address");
        if (!boolOf(caps, "durable", "15a.")) fail("15a. a pane address is not durable");
        // 15b. it stops; mail for the pane waits.
        pane.closeStdinWait();
        awaitOffline(&alice, arena, PANE_ADDR, false, "15b. pane server offline");
        expectStr(send(&alice, arena, PANE_ADDR, "for whoever runs in that pane", "15b. send"), "outcome", "queued", "15b. outcome to an away pane address");
        // 15c. a restart in the same pane is the same address and gets it.
        var again = stage.paneServer();
        again.initialize();
        expectStr(registered(&again, arena, "15c. pane server again"), "address", PANE_ADDR, "15c. the restarted pane address");
        expectStr(readOne(&again, arena, 5_000, "15c. peer_read"), "text", "for whoever runs in that pane", "15c. the waiting mail");
        // 15d. that server is killed (its exact pid) right after it handed
        //      the mail out: its ack went with the read, so the next server
        //      in the pane is not shown it again (a `claude --continue`).
        const entry = listed(&alice, arena, PANE_ADDR, "15d.") orelse fail("15d. the pane server not listed");
        const server_pid = (entry.get("pid") orelse fail("15d. no pid")).integer;
        if (c.kill(@intCast(server_pid), c.SIGKILL) != 0) fail("15d. kill the pane server");
        again.closeStdinWait();
        awaitOffline(&alice, arena, PANE_ADDR, false, "15d. pane server gone");
        var third = stage.paneServer();
        third.initialize();
        expectStr(registered(&third, arena, "15d. pane server a third time"), "address", PANE_ADDR, "15d. the pane address");
        expectNothing(&third, arena, "15d. the restarted pane server");
        // 15e. a `claude --continue` whose new server registers while the
        //      old one still runs: the new one stands in on an anon address
        //      (name_taken), takes the pane address over once the old one
        //      is killed (its exact pid), and mail to the pane's alias
        //      reaches it.
        const pane_alias = arena.dupe(u8, str(registered(&third, arena, "15e. third"), "alias", "15e.")) catch fail("oom");
        if (pane_alias.len == 0) fail("15e. the pane address has no alias");
        var fourth = stage.paneServer();
        fourth.initialize();
        {
            const second = registered(&fourth, arena, "15e. a second server in the pane");
            if (!boolOf(second, "name_taken", "15e.")) fail("15e. the second server was not refused the live pane address");
            if (!boolOf(second, "handover", "15e.")) fail("15e. the broker does not report peer_name_handover");
        }
        const holder = listed(&alice, arena, PANE_ADDR, "15e.") orelse fail("15e. the pane server not listed");
        const holder_pid = (holder.get("pid") orelse fail("15e. no pid")).integer;
        if (holder_pid != third.pid) fail("15e. the pane address is not held by the third server");
        if (c.kill(@intCast(holder_pid), c.SIGKILL) != 0) fail("15e. kill the holding pane server");
        third.closeStdinWait();
        const handed_at = nowMs();
        while (true) {
            const now_caps = registered(&fourth, arena, "15e. after the hand-over");
            if (std.mem.eql(u8, str(now_caps, "address", "15e."), PANE_ADDR) and !boolOf(now_caps, "name_taken", "15e.")) break;
            if (nowMs() - handed_at > 10_000) fail("15e. the standing-in server never took the pane address over");
            _ = c.usleep(50_000);
        }
        expectStr(send(&alice, arena, pane_alias, "for the continued session", "15e. send by alias"), "outcome", "delivered", "15e. outcome");
        expectStr(readOne(&fourth, arena, 5_000, "15e. peer_read"), "text", "for the continued session", "15e. the mail");
        fourth.closeStdinWait();
    }
    std.debug.print("smoke: peers: a pane server is p-<origin id>, durable across a restart, handed mail not redelivered, a standing-in server takes the address over ok\n", .{});

    // -- e. expiry --
    // 15f. carol registers and leaves: her durable address is known for a
    //    mail TTL from now, so this stands right before the mail to her.
    {
        var carol = stage.server("carol", null);
        carol.initialize();
        expectStr(registered(&carol, arena, "carol"), "alias", "carol", "15f. carol's alias");
        carol.closeStdinWait();
    }
    // 16. alice -> carol (away since 15f): queued; past the TTL
    //     alice's peer_read says that nobody read it, and that it is kept.
    const late = send(&alice, arena, "carol", "you will read this late", "16. send to away carol");
    expectStr(late, "outcome", "queued", "16. outcome");
    const late_id = str(late, "id", "16.");
    {
        const sent_at = nowMs();
        const ev = readOne(&alice, arena, EXPIRY_BUDGET_MS, "16. alice peer_read the expiry");
        if (nowMs() - sent_at < TTL_MS - 500) fail("16. the expiry came before the TTL");
        expectStr(ev, "kind", "event", "16. kind");
        expectStr(ev, "id", late_id, "16. id");
        expectStr(ev, "outcome", "expired", "16. outcome");
        expectStr(ev, "to", namedAddr(arena, "carol"), "16. to");
        contains(str(ev, "content", "16."), "was not read within", "16. wording");
    }
    // 17. the next carol gets the message itself, as slow mail.
    {
        var carol2 = stage.server("carol", null);
        carol2.initialize();
        _ = registered(&carol2, arena, "17. carol again");
        const it = readOne(&carol2, arena, 5_000, "17. carol2 peer_read");
        expectStr(it, "kind", "message", "17. kind");
        expectStr(it, "id", late_id, "17. id");
        expectStr(it, "from", namedAddr(arena, "alice"), "17. from");
        expectStr(it, "text", "you will read this late", "17. text");
        if (!boolOf(it, "slow", "17.")) fail("17. mail past its time is not slow mail");
        carol2.closeStdinWait();
        // 17b. it was acked: a third carol does not get it again.
        var carol3 = stage.server("carol", null);
        carol3.initialize();
        _ = registered(&carol3, arena, "17b. carol a third time");
        expectNothing(&carol3, arena, "17b. carol3 peer_read");
        carol3.closeStdinWait();
    }
    std.debug.print("smoke: peers: past the TTL the sender hears it, and the recipient's next server gets the message, once ok\n", .{});

    // -- g. the Claude Code channel route --
    // 18. a server under a parent carrying the development-channels
    //     option, initialized as claude-code: the channel is armed after
    //     its first tool call.
    var dave = stage.server("dave", &.{ "--dangerously-load-development-channels", "server:sketerm" });
    contains(dave.initializeAs("claude-code"), "\"claude/channel\"", "18. initialize declares claude/channel");
    dave.send("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    {
        const caps = registered(&dave, arena, "18. dave");
        expectStr(caps, "alias", "dave", "18. alias");
        if (!boolOf(caps, "channel_armed", "18.")) fail("18. the channel is not armed");
    }
    // 19. alice -> dave: a notifications/claude/channel line on dave's stdout.
    expectStr(send(&alice, arena, "dave", "over the channel", "19. send to dave"), "outcome", "delivered", "19. outcome");
    {
        const deadline = nowMs() + 10_000;
        while (true) {
            const line = dave.recvLineOrNull(deadline - nowMs()) orelse fail("19. no channel notification");
            if (std.mem.indexOf(u8, line, "\"notifications/claude/channel\"") == null) continue;
            contains(line, "Peer message from alice (", "19. the channel's composed line");
            contains(line, "over the channel", "19. the channel's body");
            break;
        }
    }
    // 20. handed out by the channel: peer_read does not repeat it.
    expectNothing(&dave, arena, "20. dave peer_read after the channel");
    std.debug.print("smoke: peers: Claude Code channel delivery ok\n", .{});
    // 20a. A Claude Code started without our channel (its nearest channel
    //      option names another server): its instructions say so once,
    //      with the launch line, and a message to it reads as polling.
    {
        var erin = stage.server("erin", &.{ "--channels", "server:not-sketerm" });
        const reply = erin.initializeAs("claude-code");
        contains(reply, "Peer messages are NOT pushed into this session", "20a. the instructions tell the session");
        contains(reply, "--dangerously-load-development-channels server:sketerm", "20a. the launch line");
        if (boolOf(registered(&erin, arena, "20a. erin"), "pushed", "20a.")) fail("20a. a session without the channel reads as pushed");
        const r = send(&alice, arena, "erin", "you poll", "20a. send to erin");
        left_unread[0] = str(r, "id", "20a. send to erin");
        expectStr(r, "outcome", "delivered", "20a. outcome");
        if (!boolOf(r, "to_polls", "20a.")) fail("20a. the sender is not told the recipient polls");
        // dave has the channel: nothing to tell its senders.
        if (send(&alice, arena, "dave", "you are pushed to", "20a. send to dave").get("to_polls") != null) fail("20a. a channel session reads as polling");
        erin.closeStdinWait();
    }
    std.debug.print("smoke: peers: a session nothing is pushed into reads as polling ok\n", .{});

    // -- h. presence from the session's own hooks and status line --
    const hook_in = struct {
        const prompt = "{\"session_id\":\"s\",\"cwd\":\"/w\",\"hook_event_name\":\"UserPromptSubmit\",\"prompt\":\"hi\"}";
        const permission = "{\"session_id\":\"s\",\"cwd\":\"/w\",\"hook_event_name\":\"Notification\",\"message\":\"Claude needs your permission to use Bash\",\"notification_type\":\"permission_prompt\"}";
        const stop = "{\"session_id\":\"s\",\"cwd\":\"/w\",\"hook_event_name\":\"Stop\",\"stop_hook_active\":false}";
    };
    const prompt_in = inputFile(arena, runs, "prompt.json", hook_in.prompt);
    const permission_in = inputFile(arena, runs, "permission.json", hook_in.permission);
    const stop_in = inputFile(arena, runs, "stop.json", hook_in.stop);
    const status_in = inputFile(arena, runs, "status.json", facts.CLAUDE_SAMPLE);
    // 21. UserPromptSubmit in alice's client tree: bob2 sees her working;
    //     the hook printed nothing and exited 0.
    expectSilentOk(runInTree(arena, runs, exe, std.fmt.allocPrint(arena, "'{{exe}}' mcp hook < '{s}'", .{prompt_in}) catch fail("oom"), "21. hook"), "21. hook");
    expectStr(awaitState(&bob2, arena, "alice", "working", "21. alice working"), "attention", "working", "21. attention");
    // 22. A permission prompt: waiting on her user, attention needs_input,
    //     the notification type recorded.
    expectSilentOk(runInTree(arena, runs, exe, std.fmt.allocPrint(arena, "'{{exe}}' mcp hook < '{s}'", .{permission_in}) catch fail("oom"), "22. hook"), "22. hook");
    {
        const p = awaitState(&bob2, arena, "alice", "waiting_user", "22. alice waiting");
        expectStr(p, "attention", "needs_input", "22. attention");
        expectStr(p, "last_notification", "permission_prompt", "22. last_notification");
    }
    // 23. Stop: idle again.
    expectSilentOk(runInTree(arena, runs, exe, std.fmt.allocPrint(arena, "'{{exe}}' mcp hook < '{s}'", .{stop_in}) catch fail("oom"), "23. hook"), "23. hook");
    _ = awaitState(&bob2, arena, "alice", "idle", "23. alice idle");
    // 23a. A Claude Code started from her shell that runs no server of its
    //      own takes a prompt: not hers, so she stays idle. (The hook of a
    //      prompt waits for a server's answer, so nothing is on its way.)
    {
        const inner = std.fmt.allocPrint(arena, "ln -s /bin/sh '{s}/claude'; '{s}/claude' -c \"'{{exe}}' mcp hook < '{s}'; :\"", .{ runs, runs, prompt_in }) catch fail("oom");
        expectSilentOk(runInTree(arena, runs, exe, inner, "23a. hook"), "23a. hook");
        _ = c.usleep(200_000);
        expectStr(listed(&bob2, arena, "alice", "23a.") orelse fail("23a. alice not listed"), "state", "idle", "23a. what a Claude inside alice's shell does");
    }
    // 24. The status line: the user's command's output byte for byte, and
    //     alice's context use and model in bob2's list; her capabilities
    //     report presence.
    {
        const r = runInTree(arena, runs, exe, std.fmt.allocPrint(arena, "'{{exe}}' mcp statusline --user-command \"printf 'ctx|'\" < '{s}'", .{status_in}) catch fail("oom"), "24. statusline");
        if (!std.mem.eql(u8, r.out, "ctx|")) fail("24. the user command's output was not passed through byte for byte");
        const deadline = nowMs() + 10_000;
        while (true) {
            const p = listed(&bob2, arena, "alice", "24.") orelse fail("24. alice not listed");
            if (p.get("facts")) |f| {
                const pct = f.object.get("context_used_percent") orelse fail("24. no context_used_percent");
                if (pct != .integer or pct.integer != 14) fail("24. context_used_percent is not the document's 14");
                expectStr(p, "model", "Haiku 4.5", "24. model");
                break;
            }
            if (nowMs() > deadline) fail("24. alice's facts never reached peer_list");
            _ = c.usleep(50_000);
        }
        if (!boolOf(registered(&alice, arena, "24. alice caps"), "presence", "24.")) fail("24. capabilities.peers.presence is false after a presence post");
    }
    // 25. The forwarder as its own user command stops at once (no loop);
    //     with no user command anywhere (an empty home) it prints nothing.
    expectSilentOk(runInTree(arena, runs, exe, std.fmt.allocPrint(arena, "'{{exe}}' mcp statusline --user-command \"'{{exe}}' mcp statusline\" < '{s}'", .{status_in}) catch fail("oom"), "25. recursion"), "25. recursion");
    expectSilentOk(runInTree(arena, runs, exe, std.fmt.allocPrint(arena, "env -u CLAUDE_CONFIG_DIR HOME='{s}' '{{exe}}' mcp statusline < '{s}'", .{ runs, status_in }) catch fail("oom"), "25. no user command"), "25. no user command");
    // 26. A hook with no server of its own (--parent 1) or with garbage on
    //     stdin still prints nothing and exits 0; alice stays idle.
    expectSilentOk(runInTree(arena, runs, exe, std.fmt.allocPrint(arena, "'{{exe}}' mcp hook --parent 1 < '{s}'", .{prompt_in}) catch fail("oom"), "26. no server"), "26. no server");
    expectSilentOk(runInTree(arena, runs, exe, "echo garbage | '{exe}' mcp hook", "26. garbage"), "26. garbage");
    expectStr(listed(&bob2, arena, "alice", "26.") orelse fail("26. alice not listed"), "state", "idle", "26. alice still idle");
    // 27. Her messages now carry her state.
    expectStr(send(&alice, arena, "bob", "with presence", "27. send"), "outcome", "delivered", "27. outcome");
    contains(str(readOne(&bob2, arena, 5_000, "27. bob2 peer_read"), "content", "27."), ", idle). id m-", "27. the sender's state in the composed line");
    std.debug.print("smoke: peers: hook and status line presence ok\n", .{});
    // 27a. A session whose MCP server dies while its client runs: the
    //      client's hook finds no server of its own and reports to the
    //      daemon, which lists the address no_mcp, and a send says so.
    {
        var gina = stage.server("gina", &.{});
        gina.initialize();
        _ = registered(&gina, arena, "27a. gina");
        const entry = listed(&alice, arena, "gina", "27a.") orelse fail("27a. gina not listed");
        const server_pid = (entry.get("pid") orelse fail("27a. no pid")).integer;
        // Its exact pid: the parent shell (its client) lives on until reaped.
        if (c.kill(@intCast(server_pid), c.SIGKILL) != 0) fail("27a. kill gina's server");
        awaitOffline(&alice, arena, "gina", false, "27a. gina's server gone");
        const hook = std.fmt.allocPrint(arena, "'{{exe}}' mcp hook --parent {d} < '{s}'", .{ gina.pid, prompt_in }) catch fail("oom");
        expectSilentOk(runInTree(arena, runs, exe, hook, "27a. hook"), "27a. hook");
        const deadline = nowMs() + 10_000;
        while (true) {
            const p = listed(&alice, arena, "gina", "27a.") orelse fail("27a. gina not listed");
            if (p.get("no_mcp")) |v| if (v == .bool and v.bool) break;
            if (nowMs() > deadline) fail("27a. gina never read no_mcp");
            _ = c.usleep(50_000);
        }
        const r = send(&alice, arena, "gina", "your server is down", "27a. send");
        left_unread[1] = str(r, "id", "27a. send");
        expectStr(r, "outcome", "queued", "27a. outcome");
        if (!boolOf(r, "to_no_mcp", "27a.")) fail("27a. the sender is not told the session runs without its server");
        printList(&alice, arena, "27a.");
        gina.closeStdinWait();
    }
    std.debug.print("smoke: peers: a session whose MCP server died reads no_mcp ok\n", .{});

    // -- i. a non-MCP peer: sketerm peer --
    // 28. `peer read --follow --json --name webapp` as a child: once it is
    //     listed, alice's message arrives on its stdout as one JSON line.
    {
        var follower = Mcp.spawnWith(allocator, exe, .{
            .extra = &.{ "peer", "read", "--follow", "--json", "--name", "webapp" },
            .unset_env = &UNSET,
            .set_env = stage.env(null),
        });
        {
            const deadline = nowMs() + 10_000;
            while (true) {
                if (listed(&alice, arena, "webapp", "28.")) |p| if (boolOf(p, "live", "28.")) break;
                if (nowMs() > deadline) fail("28. the follower never registered webapp");
                _ = c.usleep(50_000);
            }
        }
        expectStr(send(&alice, arena, "webapp", "hello web app", "28. send"), "outcome", "delivered", "28. outcome");
        const line = follower.recvLineOrNull(10_000) orelse fail("28. the follower printed nothing");
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena, arena.dupe(u8, line) catch fail("oom"), .{}) catch fail("28. the follower's line is not JSON");
        expectStr(v.object, "kind", "message", "28. kind");
        expectStr(v.object, "from_alias", "alice", "28. from");
        expectStr(v.object, "text", "hello web app", "28. text");
        expectStr(v.object, "sender_state", "idle", "28. sender_state");
        if (boolOf(v.object, "queued", "28.")) fail("28. a live delivery reads as queued");
        // 29. Killed (its exact pid): webapp goes offline, mail queues.
        follower.terminate();
    }
    awaitOffline(&alice, arena, "webapp", false, "29. webapp offline");
    expectStr(send(&alice, arena, "webapp", "while you were down", "29. send"), "outcome", "queued", "29. outcome");
    // 30. A one-shot `peer read` returns it, queued.
    {
        var reader = Mcp.spawnWith(allocator, exe, .{ .extra = &.{ "peer", "read", "--json", "--name", "webapp" }, .unset_env = &UNSET, .set_env = stage.env(null) });
        const line = reader.recvLineOrNull(10_000) orelse fail("30. peer read printed nothing");
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena, arena.dupe(u8, line) catch fail("oom"), .{}) catch fail("30. not JSON");
        expectStr(v.object, "text", "while you were down", "30. text");
        if (!boolOf(v.object, "queued", "30.")) fail("30. queued mail is not marked queued");
        reader.closeStdinWait();
    }
    // 31. `peer send --name webapp --json` to alice: delivered, and alice
    //     reads it from webapp, app cli.
    {
        var sender = Mcp.spawnWith(allocator, exe, .{ .extra = &.{ "peer", "send", "--json", "--name", "webapp", "alice", "reply from the web app" }, .unset_env = &UNSET, .set_env = stage.env(null) });
        const line = sender.recvLineOrNull(10_000) orelse fail("31. peer send printed nothing");
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena, arena.dupe(u8, line) catch fail("oom"), .{}) catch fail("31. not JSON");
        expectStr(v.object, "outcome", "delivered", "31. outcome");
        sender.closeStdinWait();
        const it = readOne(&alice, arena, 5_000, "31. alice peer_read");
        expectStr(it, "from_alias", "webapp", "31. from");
        expectStr(it, "text", "reply from the web app", "31. text");
        contains(str(it, "content", "31."), "Peer message from webapp (n-", "31. the alias, then the n- address");
        contains(str(it, "content", "31."), ", cli on ", "31. app cli");
    }
    std.debug.print("smoke: peers: sketerm peer follow, read and send ok\n", .{});

    // -- j. the user-set subject --
    // 32. `peer subject TEXT` in alice's client tree (as `! sketerm peer
    //     subject` runs in a Claude Code session): exit 0, confirmed for
    //     alice, whose server it found through its ancestry.
    {
        const r = runInTree(arena, runs, exe, "'{exe}' peer subject 'template links'", "32. set");
        if (!std.mem.eql(u8, r.rc, "0")) fail("32. peer subject did not exit 0");
        contains(r.out, "subject of alice: template links", "32. the confirmation");
    }
    // 33. bob2's peer_list shows it; with no argument it prints it back.
    awaitSubject(&bob2, arena, "alice", "template links", "33.");
    if (!std.mem.eql(u8, runInTree(arena, runs, exe, "'{exe}' peer subject", "33. print").out, "template links\n")) fail("33. peer subject did not print the subject alone");
    // 34. A message from alice carries it in the header.
    expectStr(send(&alice, arena, "bob", "with a subject", "34. send"), "outcome", "delivered", "34. outcome");
    contains(str(readOne(&bob2, arena, 5_000, "34. bob2 peer_read"), "content", "34."), ", idle; subject: template links). id m-", "34. the subject in the composed line");
    // 35. A subject with a control character is refused (2); an unknown
    //     --name finds no peer (1). Neither changes alice's.
    if (!std.mem.eql(u8, runInTree(arena, runs, exe, "'{exe}' peer subject \"$(printf 'a\\tb')\"", "35. refused").rc, "2")) fail("35. a subject with a tab was not refused with status 2");
    if (!std.mem.eql(u8, runInTree(arena, runs, exe, "'{exe}' peer subject --name nobody x", "35. unknown").rc, "1")) fail("35. an unknown --name did not exit 1");
    awaitSubject(&bob2, arena, "alice", "template links", "35.");
    // 36. alice's server restarts: the broker kept the subject with her
    //     durable name, so the new server's peer has it at once.
    alice.closeStdinWait();
    awaitOffline(&bob2, arena, "alice", false, "36. alice offline");
    alice = stage.serverWithTree("alice", runs.ptr);
    alice.initialize();
    expectStr(registered(&alice, arena, "36. alice again"), "alias", "alice", "36. alias");
    if (!boolOf(registered(&alice, arena, "36. caps"), "subject", "36.")) fail("36. capabilities.peers.subject is false on a daemon that keeps subjects");
    awaitSubject(&bob2, arena, "alice", "template links", "36.");
    // 37. --clear in the new server's tree: gone from bob2's list.
    {
        const r = runInTree(arena, runs, exe, "'{exe}' peer subject --clear", "37. clear");
        if (!std.mem.eql(u8, r.rc, "0")) fail("37. peer subject --clear did not exit 0");
        contains(r.out, "subject of alice cleared", "37. the confirmation");
    }
    awaitSubject(&bob2, arena, "alice", null, "37.");
    // 38. A `peer read --follow` program gets one by --name from anywhere.
    {
        var follower = Mcp.spawnWith(allocator, exe, .{
            .extra = &.{ "peer", "read", "--follow", "--json", "--name", "webapp2" },
            .unset_env = &UNSET,
            .set_env = stage.env(null),
        });
        awaitSubject(&bob2, arena, "webapp2", null, "38. follower listed");
        const r = runInTree(arena, runs, exe, "'{exe}' peer subject --name webapp2 'serves the tavern'", "38. --name");
        if (!std.mem.eql(u8, r.rc, "0")) fail("38. peer subject --name did not exit 0");
        contains(r.out, "subject of webapp2: serves the tavern", "38. the confirmation");
        awaitSubject(&bob2, arena, "webapp2", "serves the tavern", "38.");
        follower.terminate();
    }
    std.debug.print("smoke: peers: user-set subject ok\n", .{});

    // -- j2. the peer's own note (peer_set_note), unlike the user's subject --
    // 38b. alice sets hers with the tool: bob2 sees it at the end of her
    //      peer_list row and in the header of her next message.
    {
        const note = "landing M015; holding the zenit-cms push";
        if (!boolOf(registered(&alice, arena, "38b. caps"), "note", "38b.")) fail("38b. capabilities.peers.note is false on a daemon that keeps notes");
        expectStr(call(&alice, arena, "peer_set_note", "{\"text\":\"  " ++ note ++ "\\n\"}", "38b. set"), "note", note, "38b. trimmed");
        const text = listText(&bob2, arena, "38b. bob2 list");
        contains(text, "  note: " ++ note ++ "\n", "38b. the note ends alice's row in bob2's list");
        expectStr(listed(&bob2, arena, "alice", "38b. json") orelse fail("38b. alice not listed"), "note", note, "38b. the JSON note");
        expectStr(send(&alice, arena, "bob", "with a note", "38b. send"), "outcome", "delivered", "38b. outcome");
        contains(str(readOne(&bob2, arena, 5_000, "38b. bob2 peer_read"), "content", "38b."), "; note: " ++ note ++ "). id m-", "38b. the note in the composed header");
        // 38c. Two lines are refused invalid_args; "" clears it.
        const code = callErrorCode(&alice, arena, "peer_set_note", "{\"text\":\"two\\nlines\"}", "38c. refused");
        if (!std.mem.eql(u8, code, "invalid_args")) fail("38c. a two-line note was not refused invalid_args");
        expectStr(call(&alice, arena, "peer_set_note", "{\"text\":\"\"}", "38c. clear"), "note", "", "38c. cleared");
        if ((listed(&bob2, arena, "alice", "38c. json") orelse fail("38c. alice not listed")).get("note") != null) fail("38c. a cleared note is still listed");
    }
    std.debug.print("smoke: peers: the peer's own note ok\n", .{});

    // -- k. wake rules: to lists, slow mail, dormancy, the loop cap --
    // 39. One message to a list: one id, one outcome per address, in list
    //     order (a duplicate collapses, bob himself is refused self).
    {
        const r = call(&bob2, arena, "peer_send", "{\"to\":[\"alice\",\"dave\",\"alice\",\"bob\"],\"text\":\"to all of you\"}", "39. to list");
        const results = (r.get("results") orelse fail("39. no results")).array.items;
        if (results.len != 3) fail("39. three distinct addresses, three results");
        expectStr(results[0].object, "to", "alice", "39. order");
        expectStr(results[0].object, "outcome", "delivered", "39. alice");
        expectStr(results[1].object, "outcome", "delivered", "39. dave");
        expectStr(results[2].object, "reason", "self", "39. bob himself");
        expectStr(readOne(&alice, arena, 5_000, "39. alice peer_read"), "id", str(r, "id", "39."), "39. the one id");
    }
    // 40. quiet: slow mail, held by alice's server without waking her;
    //     peer_read hands it, marked slow.
    {
        const r = call(&bob2, arena, "peer_send", "{\"to\":\"alice\",\"text\":\"no hurry\",\"quiet\":true}", "40. quiet");
        expectStr(r, "outcome", "queued_slow", "40. outcome");
        if (r.get("reason") != null) fail("40. a quiet send names a reason");
        const it = readOne(&alice, arena, 5_000, "40. alice peer_read");
        expectStr(it, "text", "no hurry", "40. text");
        if (!boolOf(it, "slow", "40.")) fail("40. slow mail is not marked slow");
    }
    // 41. The next turn takes it: alice's UserPromptSubmit hook prints it
    //     (Claude Code adds that to the turn), and peer_read has nothing.
    {
        expectStr(call(&bob2, arena, "peer_send", "{\"to\":\"alice\",\"text\":\"for your next turn\",\"quiet\":true}", "41. quiet"), "outcome", "queued_slow", "41. outcome");
        const r = runInTree(arena, runs, exe, std.fmt.allocPrint(arena, "'{{exe}}' mcp hook < '{s}'", .{prompt_in}) catch fail("oom"), "41. hook");
        if (!std.mem.eql(u8, r.rc, "0")) fail("41. the hook did not exit 0");
        contains(r.out, "Peer mail that waited for this turn (slow mail", "41. the slow mail header");
        contains(r.out, "\n\nfor your next turn", "41. the slow mail body");
        expectNothing(&alice, arena, "41. alice peer_read after the hook");
        // With nothing waiting, the next turn's hook prints nothing.
        expectSilentOk(runInTree(arena, runs, exe, std.fmt.allocPrint(arena, "'{{exe}}' mcp hook < '{s}'", .{prompt_in}) catch fail("oom"), "41. empty hook"), "41. empty hook");
    }
    // 41b. Two held: peer_read hands both, so the next turn's hook has nothing.
    {
        for ([_][]const u8{ "first of two", "second of two" }) |text| {
            const r = call(&bob2, arena, "peer_send", std.fmt.allocPrint(arena, "{{\"to\":\"alice\",\"text\":\"{s}\",\"quiet\":true}}", .{text}) catch fail("oom"), "41b. quiet");
            expectStr(r, "outcome", "queued_slow", "41b. outcome");
        }
        var got: usize = 0;
        const deadline = nowMs() + 5_000;
        while (got < 2) {
            if (nowMs() > deadline) fail("41b. peer_read did not hand both held messages");
            got += items(&alice, arena, "41b. alice peer_read").len;
        }
        expectSilentOk(runInTree(arena, runs, exe, std.fmt.allocPrint(arena, "'{{exe}}' mcp hook < '{s}'", .{prompt_in}) catch fail("oom"), "41b. hook"), "41b. the turn after peer_read");
        expectNothing(&alice, arena, "41b. alice peer_read again");
    }
    // 42. Dormant: alice reports 350k of context and ends her turn; past
    //     the rig's silence (SILENCE_MS) a message to her is slow mail,
    //     reason dormant, and her next turn's hook prints it.
    {
        const big_in = inputFile(arena, runs, "big.json", "{\"model\":{\"display_name\":\"Opus\"},\"context_window\":{\"context_window_size\":1000000,\"used_percentage\":35,\"current_usage\":{\"input_tokens\":350000,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0}}}");
        _ = runInTree(arena, runs, exe, std.fmt.allocPrint(arena, "'{{exe}}' mcp statusline --user-command true < '{s}'", .{big_in}) catch fail("oom"), "42. statusline");
        const deadline = nowMs() + 10_000;
        while (true) {
            const p = listed(&bob2, arena, "alice", "42.") orelse fail("42. alice not listed");
            if (p.get("facts")) |f| if (f.object.get(peerwake.CONTEXT_FACT)) |v| if (v == .integer and v.integer == 350_000) break;
            if (nowMs() > deadline) fail("42. alice's context never reached peer_list");
            _ = c.usleep(50_000);
        }
        expectSilentOk(runInTree(arena, runs, exe, std.fmt.allocPrint(arena, "'{{exe}}' mcp hook < '{s}'", .{stop_in}) catch fail("oom"), "42. stop"), "42. stop");
        _ = awaitState(&bob2, arena, "alice", "idle", "42. alice idle");
        _ = c.usleep(@intCast((SILENCE_MS + 500) * 1000));
        const r = send(&bob2, arena, "alice", "are you there", "42. send to dormant alice");
        expectStr(r, "outcome", "queued_slow", "42. outcome");
        expectStr(r, "reason", "dormant", "42. reason");
        const h = runInTree(arena, runs, exe, std.fmt.allocPrint(arena, "'{{exe}}' mcp hook < '{s}'", .{prompt_in}) catch fail("oom"), "42. hook");
        contains(h.out, "\n\nare you there", "42. the next turn gets it");
        expectSilentOk(runInTree(arena, runs, exe, std.fmt.allocPrint(arena, "'{{exe}}' mcp hook < '{s}'", .{stop_in}) catch fail("oom"), "42. stop again"), "42. stop again");
    }
    // 43. The loop cap: bob already woke dave once (39); the cap's worth
    //     of wakes is delivered, the next one is slow mail, loop_limited.
    {
        for (1..peerwake.LOOP_WAKES_MAX) |i| expectStr(send(&bob2, arena, "dave", std.fmt.allocPrint(arena, "ping {d}", .{i}) catch fail("oom"), "43. wake"), "outcome", "delivered", "43. under the cap");
        const r = send(&bob2, arena, "dave", "ping past the cap", "43. past the cap");
        expectStr(r, "outcome", "queued_slow", "43. outcome");
        expectStr(r, "reason", "loop_limited", "43. reason");
    }
    // 43b. dave has no turn at all: once that message's time is up it goes
    //      over his channel, and the quiet one that waits with it. Nobody
    //      is told that it expired.
    {
        expectStr(call(&bob2, arena, "peer_send", "{\"to\":\"dave\",\"text\":\"quiet beside it\",\"quiet\":true}", "43b. quiet"), "outcome", "queued_slow", "43b. outcome");
        const deadline = nowMs() + EXPIRY_BUDGET_MS;
        const line = while (true) {
            const line = dave.recvLineOrNull(deadline - nowMs()) orelse fail("43b. held mail never woke dave");
            if (std.mem.indexOf(u8, line, "ping past the cap") != null) break line;
        };
        contains(line, "\"notifications/claude/channel\"", "43b. the channel");
        contains(line, "quiet beside it", "43b. what waited with it");
        expectNothing(&dave, arena, "43b. dave peer_read after the wake");
        expectNothing(&bob2, arena, "43b. bob peer_read");
    }
    std.debug.print("smoke: peers: to lists, slow mail, dormancy, the loop cap and a held message's time running out ok\n", .{});

    // 44. Untitled sessions are named after their working directory: two
    //     servers that asked for no name, in one repo, are zenit-workspace
    //     and zenit-workspace-1, and every list row shows the directory.
    {
        const ws = std.fmt.allocPrintSentinel(arena, "{s}/x/zenit-workspace", .{std.mem.sliceTo(&root_buf, 0)}, 0) catch fail("oom");
        mkdirOrFail(std.fmt.allocPrintSentinel(arena, "{s}/x", .{std.mem.sliceTo(&root_buf, 0)}, 0) catch fail("oom"));
        mkdirOrFail(ws);
        var w1 = Mcp.spawnWith(allocator, exe, .{ .extra = &.{"--no-record"}, .unset_env = &UNSET, .set_env = stage.env(null), .cwd = ws });
        w1.initialize();
        expectStr(registered(&w1, arena, "44. first"), "alias", "zenit-workspace", "44. the first is named after its directory");
        var w2 = Mcp.spawnWith(allocator, exe, .{ .extra = &.{"--no-record"}, .unset_env = &UNSET, .set_env = stage.env(null), .cwd = ws });
        w2.initialize();
        expectStr(registered(&w2, arena, "44. second"), "alias", "zenit-workspace-1", "44. the second takes the next suffix");
        const text = listText(&w2, arena, "44. text list");
        contains(text, "zenit-workspace  ", "44. the first's row leads with its alias");
        contains(text, ws, "44. the row shows its working directory");
        w2.closeStdinWait();
        w1.closeStdinWait();
        std.debug.print("smoke: peers: untitled sessions named zenit-workspace / zenit-workspace-1, cwd listed ok\n", .{});
    }
    // 45. The daemon reads what a Claude Code peer runs besides its turn
    //     off its session's screen: a real session prints a recorded
    //     Claude Code screen with two background subagents, two shells and
    //     a monitor, then runs a server that says it is claude-code; every
    //     other peer lists its work after its state.
    {
        const screen_path = std.fmt.allocPrintSentinel(arena, "{s}/claude.screen", .{std.mem.sliceTo(&root_buf, 0)}, 0) catch fail("oom");
        writeFileOrFail(screen_path, peerwork.fixture_claude_busy, 0o600);
        var real_buf: [4096]u8 = undefined;
        const mcp_real = std.mem.sliceTo(c.realpath(exe, &real_buf) orelse fail("45. resolve the server binary"), 0);
        const init_line = std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{{\"protocolVersion\":\"{s}\",\"capabilities\":{{}},\"clientInfo\":{{\"name\":\"{s}\",\"version\":\"0\"}}}}}}", .{ version.mcp_protocol, agentpush.CLAUDE_CODE_CLIENT }) catch fail("oom");
        const script = std.fmt.allocPrint(arena, "cat '{s}'; {{ printf '%s\\n' '{s}'; sleep 120; }} | '{s}' mcp --no-record >/dev/null 2>&1", .{ screen_path, init_line, mcp_real }) catch fail("oom");
        const env = [_][]const u8{
            std.fmt.allocPrint(arena, "XDG_RUNTIME_DIR={s}", .{std.mem.sliceTo(&rt_buf, 0)}) catch fail("oom"),
            std.fmt.allocPrint(arena, "XDG_STATE_HOME={s}", .{std.mem.sliceTo(&st_buf, 0)}) catch fail("oom"),
            std.fmt.allocPrint(arena, "XDG_CONFIG_HOME={s}", .{std.mem.sliceTo(&cfg_buf, 0)}) catch fail("oom"),
        };
        var conn = muxclient.Conn.connectProbed(allocator, sock_path) catch fail("45. connect to the rig broker");
        defer conn.deinit();
        conn.sendJson(.spawn, .{ .name = "claude-work", .title = "TCG @ box", .argv = [_][]const u8{ "/bin/sh", "-c", script }, .env = &env, .rows = @as(u16, 24), .cols = @as(u16, 100) }) catch fail("45. spawn send");
        (conn.recvExpectFor(&.{.ok}, 10_000) catch fail("45. spawn ok")).deinit(allocator);
        var obs = stage.server(null, null);
        obs.initialize();
        _ = registered(&obs, arena, "45. observer");
        const deadline = nowMs() + 20_000;
        const work = while (nowMs() < deadline) : (_ = c.usleep(200_000)) {
            const r = call(&obs, arena, "peer_list", "{}", "45. peer_list");
            const found = for ((r.get("peers") orelse fail("45. no peers")).array.items) |p| {
                const app = if (p.object.get("app")) |v| v.string else continue;
                if (!std.mem.eql(u8, app, agentpush.CLAUDE_CODE_CLIENT)) continue;
                if (p.object.get("work")) |wk| break wk.object;
            } else null;
            if (found) |wk| break wk;
        } else {
            printList(&obs, arena, "45. no work listed");
            fail("45. the claude-code peer's work never reached peer_list");
        };
        if (work.get("subagents").?.integer != 2 or work.get("shells").?.integer != 2 or work.get("monitors").?.integer != 1) fail("45. the counts read off the screen are wrong");
        contains(listText(&obs, arena, "45. text"), "  2 subagents, 2 shells, 1 monitor", "45. the text row names the work");
        // 46. The session list names it too, by the process tree it runs in.
        //     Its alias is the session's own name, not the title beside it,
        //     and the title is no subject: that is the user's to set.
        const listing = awaitAssistant(&conn, arena, "claude-work", "unknown", "46. the assistant in its session");
        if (!std.mem.eql(u8, listing.user_title, "TCG @ box")) fail("46. the title is not the session's");
        if (listing.assistant.?.subject.len != 0) fail("46. the title became the subject");
        if (!std.mem.eql(u8, runInTree(arena, runs, exe, "'{exe}' peer subject --name claude-work 'the trading card game'", "46. subject").rc, "0")) fail("46. peer subject did not exit 0");
        const s = awaitAbout(&conn, arena, "claude-work", "the trading card game", "46. the subject its user set");
        const it = s.assistant.?;
        if (!std.mem.eql(u8, it.app, agentpush.CLAUDE_CODE_CLIENT)) fail("46. the app is not the one that registered");
        if (!std.mem.eql(u8, it.alias, "claude-work") or it.context_pct != null) fail("46. the alias, or a context nobody reported");
        // 46a. What its conversation is resumed by, as its hooks and status
        //      line report it: the newest one, also when the hook of a
        //      /clear that ends the old one comes last.
        const client = sessionPid(&conn, arena, "claude-work");
        if (it.conversation.len != 0) fail("46a. a conversation nobody reported");
        const reports = [_]struct { sub: []const u8, doc: []const u8, want: []const u8 }{
            .{ .sub = "hook", .doc = "{\"session_id\":\"0f3a9c2e-1\",\"hook_event_name\":\"SessionStart\",\"source\":\"startup\"}", .want = "0f3a9c2e-1" },
            .{ .sub = "hook", .doc = "{\"session_id\":\"7b1d4e5f-2\",\"hook_event_name\":\"SessionStart\",\"source\":\"clear\"}", .want = "7b1d4e5f-2" },
            .{ .sub = "hook", .doc = "{\"session_id\":\"0f3a9c2e-1\",\"hook_event_name\":\"SessionEnd\",\"reason\":\"clear\"}", .want = "7b1d4e5f-2" },
            .{ .sub = "statusline --user-command true", .doc = facts.CLAUDE_SAMPLE, .want = "2cc7542d-2d74-4600-a80e-92a035b6305a" },
        };
        for (reports, 0..) |r, i| {
            const doc = inputFile(arena, runs, std.fmt.allocPrint(arena, "conversation-{d}.json", .{i}) catch fail("oom"), r.doc);
            const cmd = std.fmt.allocPrint(arena, "'{{exe}}' mcp {s} --parent {d} < '{s}'", .{ r.sub, client, doc }) catch fail("oom");
            expectSilentOk(runInTree(arena, runs, exe, cmd, "46a. report"), "46a. report");
            // The end is known by the state it brings.
            if (i == 2) _ = awaitAssistant(&conn, arena, "claude-work", "gone", "46a. the end of the old conversation");
            awaitConversation(&conn, arena, "claude-work", r.want, "46a. the conversation it was last in");
        }
        // 47. Its server dies (its exact pid) while its client runs: the
        //     client's hook keeps the assistant listed, with what it does.
        const row = listed(&obs, arena, it.alias, "47.") orelse fail("47. the peer is not listed");
        if (row.get("conversation") != null) fail("47. peer_list names the conversation");
        if (c.kill(@intCast((row.get("pid") orelse fail("47. no pid")).integer), c.SIGKILL) != 0) fail("47. kill the server");
        const hook = std.fmt.allocPrint(arena, "'{{exe}}' mcp hook --parent {d} < '{s}'", .{ client, prompt_in }) catch fail("oom");
        awaitNoAssistant(&conn, arena, "claude-work", "47. a server that is gone and no hook yet");
        expectSilentOk(runInTree(arena, runs, exe, hook, "47. hook"), "47. hook");
        const alone = awaitAssistant(&conn, arena, "claude-work", "working", "47. the assistant without its server").assistant.?;
        if (!std.mem.eql(u8, alone.app, agentpush.CLAUDE_CODE_CLIENT) or !std.mem.eql(u8, alone.subject, "the trading card game")) fail("47. the assistant lost its name or its subject with its server");
        if (!std.mem.eql(u8, alone.conversation, "s")) fail("47. the conversation the hook named is not listed");
        conn.sendJson(.kill, .{ .name = "claude-work" }) catch fail("45. kill send");
        (conn.recvExpectFor(&.{.ok}, 10_000) catch fail("45. kill ok")).deinit(allocator);
        obs.closeStdinWait();
        std.debug.print("smoke: peers: a claude-code peer's subagents, shells and monitor read off its session's screen ok\n", .{});
        std.debug.print("smoke: peers: a session lists its assistant, also while only its server is gone ok\n", .{});
    }

    dave.closeStdinWait();
    bob2.closeStdinWait();
    alice.closeStdinWait();
    std.debug.print("smoke: peers stage ok ({d} ms)\n", .{nowMs() - started});
}

// ── federation ───────────────────────────────────────────────────

/// The federation daemons' mail TTL: past one link cut and redial, short
/// enough to wait out.
const FED_TTL_MS: i64 = 8_000;
const FED_TTL_TEXT = "8000";
/// The member's where nothing waits on it but the mail that must expire.
const MEMBER_TTL_MS: i64 = 5_000;
const MEMBER_TTL_TEXT = "5000";
/// How long a refused daemon of the call-in host waits (`peerhold.HELD_RETRY_ENV`):
/// above the 2 s floor of every other redial, short enough to wait out.
const HELD_RETRY_MS: i64 = 3_000;
const HELD_RETRY_TEXT = "3000";
/// The hub's name for the member host.
pub const FED_DOMAIN = "fedbox";
/// The hub's name for the call-in member, which is also its own host name.
const FED_CALLIN = "cin";
/// A call-in member that joins while both daemons run.
const FED_LATE = "late";
/// A call-in member's config: it dials the hub's host, `fedhub`.
const CALLIN_CONFIG = "peer_hub_domain = fedhub\n\n[domain.fedhub]\nhost = fedhub\ntransport = ssh\n";

/// One isolated daemon's directories.
pub const FedHost = struct {
    rt: [:0]const u8,
    st: [:0]const u8,
    cfg: [:0]const u8,
    ttl: [:0]const u8 = FED_TTL_TEXT,

    pub fn make(arena: std.mem.Allocator, root: []const u8, name: []const u8) FedHost {
        const base = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ root, name }, 0) catch fail("oom");
        mkdirOrFail(base);
        const h = FedHost{
            .rt = std.fmt.allocPrintSentinel(arena, "{s}/rt", .{base}, 0) catch fail("oom"),
            .st = std.fmt.allocPrintSentinel(arena, "{s}/st", .{base}, 0) catch fail("oom"),
            .cfg = std.fmt.allocPrintSentinel(arena, "{s}/cfg", .{base}, 0) catch fail("oom"),
        };
        mkdirOrFail(h.rt);
        mkdirOrFail(h.st);
        mkdirOrFail(h.cfg);
        mkdirOrFail(std.fmt.allocPrintSentinel(arena, "{s}/sketerm", .{h.cfg}, 0) catch fail("oom"));
        return h;
    }

    /// Its directories, and `extra` (a peer name, a session origin id).
    pub fn env(self: *const FedHost, arena: std.mem.Allocator, extra: ?[2][*:0]const u8) []const [2][*:0]const u8 {
        const out = arena.alloc([2][*:0]const u8, 4) catch fail("oom");
        out[0] = .{ "XDG_RUNTIME_DIR", self.rt.ptr };
        out[1] = .{ "XDG_STATE_HOME", self.st.ptr };
        out[2] = .{ "XDG_CONFIG_HOME", self.cfg.ptr };
        if (extra) |kv| out[3] = kv else return out[0..3];
        return out;
    }

    pub fn server(self: *const FedHost, allocator: std.mem.Allocator, arena: std.mem.Allocator, exe: [*:0]const u8, name: [*:0]const u8) Mcp {
        return Mcp.spawnWith(allocator, exe, .{ .extra = &.{"--no-record"}, .unset_env = &UNSET, .set_env = self.env(arena, .{ "SKETERM_PEER_NAME", name }) });
    }

    /// A server started inside the session whose origin id is `origin`
    /// (as its child would be: it names no peer, the session titles it).
    fn sessionServer(self: *const FedHost, allocator: std.mem.Allocator, arena: std.mem.Allocator, exe: [*:0]const u8, origin: [:0]const u8) Mcp {
        return Mcp.spawnWith(allocator, exe, .{ .extra = &.{"--no-record"}, .unset_env = &UNSET, .set_env = self.env(arena, .{ "SKETERM_SESSION_ORIGIN_ID", origin.ptr }) });
    }

    /// `sketerm peer ARGS...` on this host: the daemon that runs has to say
    /// that it took the change over.
    fn peerSetup(self: *const FedHost, allocator: std.mem.Allocator, arena: std.mem.Allocator, exe: [*:0]const u8, args: []const [*:0]const u8, comptime what: []const u8) void {
        const extra = std.mem.concat(arena, [*:0]const u8, &.{ &.{"peer"}, args }) catch fail("oom");
        var p = Mcp.spawnWith(allocator, exe, .{ .extra = extra, .unset_env = &UNSET, .set_env = self.env(arena, null) });
        var said: std.ArrayList(u8) = .empty;
        while (p.recvLineOrNull(10_000)) |line| {
            said.appendSlice(arena, line) catch fail("oom");
            said.append(arena, '\n') catch fail("oom");
            if (std.mem.indexOf(u8, line, "has taken it over") != null) return p.closeStdinWait();
        }
        std.debug.print("{s}\n", .{said.items});
        fail(what ++ ": the daemon that runs did not take the change over");
    }

    pub fn sock(self: *const FedHost, arena: std.mem.Allocator) []const u8 {
        return std.fmt.allocPrint(arena, "{s}/sketerm/mux.sock", .{self.rt}) catch fail("oom");
    }

    /// Spawn a `cat` session called `name` on this daemon (a headless
    /// session someone named, no GUI anywhere); its origin id.
    fn spawnTitled(self: *const FedHost, allocator: std.mem.Allocator, arena: std.mem.Allocator, name: []const u8) [:0]const u8 {
        var conn = muxclient.Conn.connectProbed(allocator, self.sock(arena)) catch fail("f9. connect to spawn a session");
        defer conn.deinit();
        muxrig.spawnCat("smoke-peers", allocator, &conn, name);
        conn.sendFrame(.list, "") catch fail("f9. list send");
        const f = conn.recvExpectFor(&.{.welcome}, 10_000) catch fail("f9. list reply");
        defer f.deinit(allocator);
        const List = struct { sessions: []const struct { name: []const u8 = "", origin_id: []const u8 = "" } = &.{} };
        const l = std.json.parseFromSliceLeaky(List, arena, arena.dupe(u8, f.payload) catch fail("oom"), .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch fail("f9. list parse");
        for (l.sessions) |s| if (std.mem.eql(u8, s.name, name)) return arena.dupeSentinel(u8, s.origin_id, 0) catch fail("oom");
        fail("f9. the spawned session is not listed");
    }

    /// Kill the session called `name` and wait until it is no longer listed.
    fn killSession(self: *const FedHost, allocator: std.mem.Allocator, arena: std.mem.Allocator, name: []const u8) void {
        var conn = muxclient.Conn.connectProbed(allocator, self.sock(arena)) catch fail("f9. connect to kill a session");
        defer conn.deinit();
        conn.sendJson(.kill, .{ .name = name }) catch fail("f9. kill send");
        (conn.recvExpectFor(&.{.ok}, 10_000) catch fail("f9. kill ok")).deinit(allocator);
        const deadline = nowMs() + 10_000;
        while (nowMs() < deadline) {
            conn.sendFrame(.list, "") catch fail("f9. list send");
            const f = conn.recvExpectFor(&.{.welcome}, 10_000) catch fail("f9. list reply");
            defer f.deinit(allocator);
            if (std.mem.indexOf(u8, f.payload, std.fmt.allocPrint(arena, "\"name\":\"{s}\"", .{name}) catch fail("oom")) == null) return;
            _ = c.usleep(100_000);
        }
        fail("f9. the killed session is still listed");
    }
};

/// Exec `mux_bin --broker` under `h`'s directories (and `ssh`, the fake
/// ssh, when set; `host`, its peer host name, when set); wait for its
/// socket. @return its pid.
pub fn startFedDaemon(arena: std.mem.Allocator, h: *const FedHost, mux_bin: [*:0]const u8, ssh: ?[*:0]const u8, host: ?[*:0]const u8) c.pid_t {
    const sock = std.fmt.allocPrintSentinel(arena, "{s}/sketerm/mux.sock", .{h.rt}, 0) catch fail("oom");
    const pid = c.fork();
    if (pid < 0) fail("fork a federation daemon");
    if (pid == 0) {
        for (UNSET) |k| _ = envutil.unset(k);
        _ = c.setenv("XDG_RUNTIME_DIR", h.rt.ptr, 1);
        _ = c.setenv("XDG_STATE_HOME", h.st.ptr, 1);
        _ = c.setenv("XDG_CONFIG_HOME", h.cfg.ptr, 1);
        _ = c.setenv(daemon_peers.TTL_ENV, h.ttl.ptr, 1);
        _ = c.setenv(peerhold.HELD_RETRY_ENV, HELD_RETRY_TEXT, 1);
        if (ssh) |s| _ = c.setenv("SKETERM_SSH", s, 1) else _ = envutil.unset("SKETERM_SSH");
        if (host) |s| _ = c.setenv(peeraddr.HOST_ENV, s, 1) else _ = envutil.unset(peeraddr.HOST_ENV);
        const argv = [_:null]?[*:0]const u8{ "sketerm-mux", "--broker", null };
        _ = c.execv(mux_bin, @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    const deadline = nowMs() + 10_000;
    while (c.access(sock.ptr, c.F_OK) != 0) {
        if (nowMs() > deadline) fail("a federation daemon's socket never appeared");
        _ = c.usleep(50_000);
    }
    return pid;
}

/// SIGTERM the daemon `pid` this stage started, reap it (SIGKILL after 10 s).
pub fn stopFedDaemon(pid: c.pid_t) void {
    _ = c.kill(pid, c.SIGTERM);
    const deadline = nowMs() + 10_000;
    var st: c_int = 0;
    while (nowMs() < deadline) {
        if (c.waitpid(pid, &st, c.WNOHANG) == pid) return;
        _ = c.usleep(50_000);
    }
    _ = c.kill(pid, c.SIGKILL);
    _ = c.waitpid(pid, &st, 0);
}

pub fn writeFileOrFail(path: [:0]const u8, body: []const u8, mode: c.mode_t) void {
    atomicwrite.writeFile(path, body, 0o600) catch fail("write a federation file");
    if (c.chmod(path.ptr, mode) != 0) fail("chmod a federation file");
}

/// A fake ssh into `target`: refuses while `down` exists, else records
/// its pid in `pid_file` and becomes `target`'s `sketerm-mux --proxy`.
pub const FakeSsh = struct {
    path: [:0]const u8,
    down: [:0]const u8,
    pid_file: []const u8,

    pub fn make(arena: std.mem.Allocator, root: []const u8, name: []const u8, target: *const FedHost, mux_bin: [*:0]const u8) FakeSsh {
        const f = FakeSsh{
            .path = std.fmt.allocPrintSentinel(arena, "{s}/fake-{s}-ssh", .{ root, name }, 0) catch fail("oom"),
            .down = std.fmt.allocPrintSentinel(arena, "{s}/{s}-down", .{ root, name }, 0) catch fail("oom"),
            .pid_file = std.fmt.allocPrint(arena, "{s}/{s}.pid", .{ root, name }) catch fail("oom"),
        };
        writeFileOrFail(f.path, std.fmt.allocPrint(arena,
            \\#!/bin/sh
            \\if [ "$1" = "-G" ]; then printf 'hostname 127.0.0.1\n'; exit 0; fi
            \\[ -e '{s}' ] && {{ echo 'ssh: connect to host {s} port 22: Connection refused' >&2; exit 255; }}
            \\echo $$ > '{s}.tmp' && mv '{s}.tmp' '{s}'
            \\export XDG_RUNTIME_DIR='{s}' XDG_STATE_HOME='{s}' XDG_CONFIG_HOME='{s}'
            \\exec '{s}' --proxy
            \\
        , .{ f.down, name, f.pid_file, f.pid_file, f.pid_file, target.rt, target.st, target.cfg, std.mem.span(mux_bin) }) catch fail("oom"), 0o700);
        return f;
    }
};

/// `from` mails `to` (at `to_addr` as `from` names it): delivered; `to`
/// reads it from `from_addr` and replies there; `from` reads the reply.
fn mailBothWays(from: *Mcp, to: *Mcp, arena: std.mem.Allocator, to_addr: []const u8, from_addr: []const u8, comptime tag: []const u8) void {
    expectStr(send(from, arena, to_addr, "ping across", tag ++ " send"), "outcome", "delivered", tag ++ " outcome");
    const it = readOne(to, arena, 10_000, tag ++ " peer_read");
    expectStr(it, "from_alias", aliasPart(from_addr), tag ++ " from");
    expectStr(it, "text", "ping across", tag ++ " text");
    contains(str(it, "content", tag), std.fmt.allocPrint(arena, "Reply with peer_send to \"{s}\"", .{aliasPart(from_addr)}) catch fail("oom"), tag ++ " reply hint");
    const args = std.fmt.allocPrint(arena, "{{\"to\":\"{s}\",\"text\":\"pong back\",\"reply_to\":\"{s}\"}}", .{ from_addr, str(it, "id", tag) }) catch fail("oom");
    expectStr(call(to, arena, "peer_send", args, tag ++ " reply"), "outcome", "delivered", tag ++ " reply outcome");
    const back = readOne(from, arena, 10_000, tag ++ " reply peer_read");
    expectStr(back, "from_alias", aliasPart(to_addr), tag ++ " reply from");
    expectStr(back, "reply_to", str(it, "id", tag), tag ++ " reply_to");
}

/// Cut the link through `ssh` and keep it down: its proxy is stopped by
/// its exact pid, and the fake ssh refuses until `down` is removed.
pub fn cutLink(arena: std.mem.Allocator, ssh: *const FakeSsh, comptime tag: []const u8) void {
    writeFileOrFail(ssh.down, "", 0o600);
    const pid_text = readfile.capped(arena, ssh.pid_file, 64) orelse fail(tag ++ " the fake ssh left no pid");
    const link_pid = std.fmt.parseInt(c.pid_t, std.mem.trim(u8, pid_text, " \n"), 10) catch fail(tag ++ " the fake ssh pid is not a number");
    if (c.kill(link_pid, c.SIGTERM) != 0) fail(tag ++ " could not stop the link's proxy");
}

/// The link through `ssh` is cut (its proxy, by its exact pid) and kept
/// down: `far` stays listed on `hub` with link down; a send is queued
/// host_unreachable; restored, it arrives once with its age.
fn cutAndRestore(hub: *Mcp, far: *Mcp, arena: std.mem.Allocator, ssh: *const FakeSsh, far_addr: []const u8, hub_addr: []const u8, comptime want_why: []const u8, comptime tag: []const u8) void {
    cutLink(arena, ssh, tag);
    _ = awaitListed(hub, arena, far_addr, "down", 20_000, tag ++ " the hub lists the far peer down");
    // The host line says why it is down, from where the link failed.
    {
        const host = far_addr[0 .. std.mem.indexOfScalar(u8, far_addr, '/') orelse fail(tag ++ " not a host/name")];
        const h = awaitHostWhy(hub, arena, host, want_why, 30_000, tag ++ " the link's reason");
        if (std.mem.eql(u8, want_why, "unreachable")) contains(str(h, "detail", tag ++ " detail"), "Connection refused", tag ++ " ssh's own line");
        printList(hub, arena, tag ++ " the link down,");
    }
    const r = send(hub, arena, far_addr, "sent while the link was down", tag ++ " send");
    expectStr(r, "outcome", "queued", tag ++ " outcome");
    expectStr(r, "reason", "host_unreachable", tag ++ " reason");
    if (c.unlink(ssh.down.ptr) != 0) fail(tag ++ " could not restore the link");
    const it = readOne(far, arena, 90_000, tag ++ " peer_read after the link is back");
    expectStr(it, "text", "sent while the link was down", tag ++ " text");
    expectStr(it, "from_alias", aliasPart(hub_addr), tag ++ " from");
    if (it.get("age_s") == null) fail(tag ++ " the delivery has no age");
    expectNothing(far, arena, tag ++ " delivered once");
    _ = awaitListed(hub, arena, far_addr, "up", 20_000, tag ++ " the hub lists the far peer up again");
}

/// Poll `m`'s peer_list until host `host` is listed with the reason `why`;
/// its `hosts` entry.
fn awaitHostWhy(m: *Mcp, arena: std.mem.Allocator, host: []const u8, why: []const u8, budget_ms: i64, comptime what: []const u8) std.json.ObjectMap {
    const deadline = nowMs() + budget_ms;
    while (nowMs() < deadline) {
        const r = call(m, arena, "peer_list", "{}", what);
        if (r.get("hosts")) |hs| for (hs.array.items) |h| {
            if (!std.mem.eql(u8, str(h.object, "host", what), host)) continue;
            const got = if (h.object.get("why")) |v| v.string else "";
            if (std.mem.eql(u8, got, why)) return h.object;
        };
        _ = c.usleep(200_000);
    }
    std.debug.print("{s}: host {s} never listed with the reason {s}\n", .{ what, host, why });
    printList(m, arena, what);
    fail(what ++ ": the link never said why it is down");
}

/// Poll `m`'s peer_list until `address` is not in it.
fn awaitUnlisted(m: *Mcp, arena: std.mem.Allocator, address: []const u8, comptime what: []const u8) void {
    const deadline = nowMs() + 20_000;
    while (listed(m, arena, address, what) != null) {
        if (nowMs() > deadline) fail(what ++ ": still listed");
        _ = c.usleep(200_000);
    }
}

/// Poll `m`'s peer_list until `address` is listed with `link` (null: any).
pub fn awaitListed(m: *Mcp, arena: std.mem.Allocator, address: []const u8, link: ?[]const u8, budget_ms: i64, comptime what: []const u8) std.json.ObjectMap {
    const deadline = nowMs() + budget_ms;
    while (nowMs() < deadline) {
        if (listed(m, arena, address, what)) |p| {
            const l = if (p.get("link")) |v| v.string else "";
            if (link == null or std.mem.eql(u8, l, link.?)) return p;
        }
        _ = c.usleep(200_000);
    }
    std.debug.print("{s}: {s} never listed (link {s})\n", .{ what, address, link orelse "any" });
    fail(what ++ ": the federated peer never showed as expected");
}

/// Federation end to end: a hub daemon (`peer_hub`, `[domain.fedbox]
/// peers = true`) dials a member daemon through a fake ssh that execs the
/// real `sketerm-mux --proxy`; one MCP server on each side (plus a durable
/// member name that left) exercise presence, mail both ways with reply
/// routing, a cut link with mail queued in between, far refusals and TTL
/// expiry across the link, then the member's trust rule on its socket.
/// Then a call-in member (`peer_hub_domain`) dials the hub's inbound
/// `[domain.cin]` and gets the same presence, mail and cut-and-redial.
/// Last aliases across the two linked daemons, with no GUI: sessions by
/// name, a resumed alias with its mail, and a viewer's title. In two
/// halves that each start a hub and its member: what the dialed link does
/// (f3 to f7), and the rest.
pub fn runFederation(allocator: std.mem.Allocator, exe: [*:0]const u8, comptime half: enum { dialed, calls_in }) void {
    if (!prepared) fail("prepare() must run before the federation stage");
    const started = nowMs();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mux_bin: [*:0]const u8 = c.getenv("SKETERM_MUX_BIN") orelse fail("the rig must export SKETERM_MUX_BIN (the built sketerm-mux)");
    const root = std.mem.sliceTo(&root_buf, 0);
    const hub = FedHost.make(arena, root, "fh");
    var mem = FedHost.make(arena, root, "fm");
    if (half == .dialed) mem.ttl = MEMBER_TTL_TEXT;
    var host_buf: [256]u8 = undefined;
    if (c.gethostname(&host_buf, host_buf.len) != 0) fail("gethostname");
    const hub_host = std.mem.sliceTo(&host_buf, 0);
    if (std.mem.eql(u8, hub_host, FED_DOMAIN)) fail("this machine is called " ++ FED_DOMAIN ++ ", the stage's member domain");

    // The fake ssh into the member host; the call-in member's into the hub.
    const ssh = FakeSsh.make(arena, root, "fed", &mem, mux_bin);
    const cin = FedHost.make(arena, root, "fc");
    const cin_ssh = FakeSsh.make(arena, root, "cin", &hub, mux_bin);
    writeFileOrFail(std.fmt.allocPrintSentinel(arena, "{s}/sketerm/config.conf", .{hub.cfg}, 0) catch fail("oom"), "peer_hub = true\n\n[domain." ++ FED_DOMAIN ++ "]\nhost = " ++ FED_DOMAIN ++ "\ntransport = ssh\npeers = true\n\n[domain." ++ FED_CALLIN ++ "]\npeers = true\npeer_link = inbound\n", 0o600);
    writeFileOrFail(std.fmt.allocPrintSentinel(arena, "{s}/sketerm/config.conf", .{cin.cfg}, 0) catch fail("oom"), CALLIN_CONFIG, 0o600);

    var mem_pid = startFedDaemon(arena, &mem, mux_bin, null, null);
    const hub_pid = startFedDaemon(arena, &hub, mux_bin, ssh.path.ptr, null);
    const zed_on_mem = std.fmt.allocPrint(arena, "{s}/zed", .{hub_host}) catch fail("oom");
    const mia_on_hub = FED_DOMAIN ++ "/mia";

    // 1. mike registers on the member and leaves: a durable name there.
    if (half == .dialed) {
        var mike = mem.server(allocator, arena, exe, "mike");
        mike.initialize();
        expectStr(registered(&mike, arena, "f1. mike"), "alias", "mike", "f1. mike's alias");
        mike.closeStdinWait();
    }
    var zed = hub.server(allocator, arena, exe, "zed");
    zed.initialize();
    var mia = mem.server(allocator, arena, exe, "mia");
    mia.initialize();
    // 2. Each side's capabilities name its part; each lists the other's
    //    peer under its host, via that host, link up.
    expectStr(registered(&zed, arena, "f2. zed"), "federation", "hub", "f2. zed federation");
    _ = registered(&mia, arena, "f2. mia");
    {
        const p = awaitListed(&zed, arena, mia_on_hub, "up", 60_000, "f2. zed lists mia");
        expectStr(p, "via_host", FED_DOMAIN, "f2. via_host on the hub");
        const q = awaitListed(&mia, arena, zed_on_mem, "up", 20_000, "f2. mia lists zed");
        expectStr(q, "via_host", hub_host, "f2. via_host on the member");
        const caps = call(&mia, arena, "capabilities", "{}", "f2. mia capabilities");
        expectStr((caps.get("peers") orelse fail("f2. no peers")).object, "federation", "member", "f2. mia federation");
    }
    std.debug.print("smoke: peers: federation presence on both sides ok\n", .{});

    if (half == .dialed) {
        // 3. mia -> zed: delivered; zed reads it from fedbox/mia and replies to
        //    that address; mia reads the reply from <hub>/zed.
        mailBothWays(&mia, &zed, arena, zed_on_mem, mia_on_hub, "f3.");
        std.debug.print("smoke: peers: federation mail both ways with reply routing ok\n", .{});

        // 6, while mike is remembered. zed -> fedbox/mike (away): queued over there; past the TTL the
        //    event crosses back to zed, and mike's next server gets the mail.
        {
            const r = send(&zed, arena, FED_DOMAIN ++ "/mike", "you will not read this", "f6. send");
            expectStr(r, "outcome", "queued", "f6. outcome");
            const sent_at = nowMs();
            const ev = readOne(&zed, arena, MEMBER_TTL_MS + daemon_peers.SWEEP_EVERY_MS + 10_000, "f6. zed's expiry event");
            if (nowMs() - sent_at < MEMBER_TTL_MS - 500) fail("f6. the expiry came before the TTL");
            expectStr(ev, "outcome", "expired", "f6. event outcome");
            expectStr(ev, "to", std.fmt.allocPrint(arena, FED_DOMAIN ++ "/{s}", .{namedAddr(arena, "mike")}) catch fail("oom"), "f6. event to");
            contains(str(ev, "content", "f6."), "was not read within", "f6. the event says it is kept");
            var mike = mem.server(allocator, arena, exe, "mike");
            mike.initialize();
            expectStr(readOne(&mike, arena, 10_000, "f6. mike's next server"), "text", "you will not read this", "f6. the mail");
            mike.closeStdinWait();
        }
        std.debug.print("smoke: peers: federation TTL expiry reaches the sender across the link ok\n", .{});

        // 4. The link is cut and kept down: queued host_unreachable on the
        //    hub; restored, it arrives once.
        cutAndRestore(&zed, &mia, arena, &ssh, mia_on_hub, zed_on_mem, "unreachable", "f4.");
        std.debug.print("smoke: peers: federation link cut, queued, restored, delivered once ok\n", .{});

        // 5. A name the member does not know: the far broker's refusal comes
        //    back as the answer, both ways; an unknown host is refused on the hub.
        expectRefused(&zed, arena, FED_DOMAIN ++ "/Nobody", "?", "unknown_address", "f5. unknown far name");
        expectRefused(&mia, arena, "nohost/x", "?", "unknown_address", "f5. unknown host via the hub");
        expectRefused(&zed, arena, "nohost/x", "?", "unknown_address", "f5. unknown host on the hub");

        // 7. The member trusts its private socket, not the far process: a
        //    relay on a plain local connection without hello is refused. A
        //    second hub's hello is refused while the real hub holds the
        //    uplink (it names the holder), and the real link stays up. With
        //    the real link cut, a plain local connection that says hello is a
        //    link, and its mail is stored and delivered.
        {
            const sock = std.fmt.allocPrint(arena, "{s}/sketerm/mux.sock", .{mem.rt}) catch fail("oom");
            var bare = muxclient.Conn.connectProbed(allocator, sock) catch fail("f7. connect to the member");
            defer bare.deinit();
            bare.sendJson(.peer_hub_relay, peermail.Relay{ .kind = .mail, .id = "m-f7nohelo", .from = .{ .address = "lochub/lena" }, .to = "mia", .text = "relayed without hello" }) catch fail("f7. send a relay without hello");
            const refusal = bare.recvExpectFor(&.{.err}, 10_000) catch fail("f7. a relay without hello was not refused");
            defer refusal.deinit(allocator);
            contains(refusal.payload, "before peer_hub_hello", "f7. the refusal names the missing hello");

            {
                var stray = muxclient.Conn.connectProbed(allocator, sock) catch fail("f7. connect a second hub");
                defer stray.deinit();
                stray.sendJson(.peer_hub_hello, peermail.HubHello{ .host = "lochub", .as = FED_DOMAIN }) catch fail("f7. send the second hub's hello");
                const held = stray.recvExpectFor(&.{.err}, 10_000) catch fail("f7. a second hub's hello was not refused");
                defer held.deinit(allocator);
                contains(held.payload, "another hub holds this host's uplink", "f7. the refusal says the uplink is held");
                contains(held.payload, "\"link_held\":true", "f7. the refusal is marked link_held");
                std.debug.print("smoke: peers: f7. a second hub was refused: {s}\n", .{held.payload});
            }
            _ = awaitListed(&mia, arena, zed_on_mem, "up", 5_000, "f7. the real hub keeps the uplink");
            cutLink(arena, &ssh, "f7.");
            _ = awaitListed(&mia, arena, zed_on_mem, "down", 20_000, "f7. the real hub's uplink is cut");

            var link = muxclient.Conn.connectProbed(allocator, sock) catch fail("f7. connect to the member again");
            defer link.deinit();
            link.sendJson(.peer_hub_hello, peermail.HubHello{ .host = "lochub", .as = FED_DOMAIN }) catch fail("f7. send hello");
            link.sendJson(.peer_hub_relay, peermail.Relay{ .kind = .mail, .id = "m-f7hello1", .from = .{ .address = "lochub/lena" }, .to = "mia", .text = "relayed after a local hello" }) catch fail("f7. send a relay after hello");
            const deadline = nowMs() + 10_000;
            while (true) {
                if (nowMs() > deadline) fail("f7. the member never answered stored on the local link");
                const f = link.recvExpectFor(&.{.peer_member_relay}, deadline - nowMs()) catch fail("f7. the member refused the local link or its relay");
                defer f.deinit(allocator);
                if (std.mem.indexOf(u8, f.payload, "\"stored\"") != null and std.mem.indexOf(u8, f.payload, "m-f7hello1") != null) break;
            }
            const it = readOne(&mia, arena, 10_000, "f7. mia reads the locally relayed mail");
            expectStr(it, "from", "lochub/lena", "f7. from");
            expectStr(it, "text", "relayed after a local hello", "f7. text");
        }
        // The local link closed: the real hub dials the member again.
        if (c.unlink(ssh.down.ptr) != 0) fail("f7. could not restore the link");
        _ = awaitListed(&mia, arena, zed_on_mem, "up", 90_000, "f7. the real hub's uplink is back");
        _ = awaitListed(&zed, arena, mia_on_hub, "up", 20_000, "f7. the hub lists mia up again");
        std.debug.print("smoke: peers: federation trusts a local hello, refuses a second hub's while the first holds the uplink, and a relay without one ok\n", .{});
    } else {
        // 8. A call-in member: its daemon dials the hub's inbound domain; both
        //    sides list each other up; mail crosses both ways; its link is cut
        //    by the exact pid of its dialed proxy and it redials on its own.
        const cin_pid = startFedDaemon(arena, &cin, mux_bin, cin_ssh.path.ptr, FED_CALLIN);
        {
            var cid = cin.server(allocator, arena, exe, "cid");
            cid.initialize();
            _ = registered(&cid, arena, "f8. cid");
            const cid_on_hub = FED_CALLIN ++ "/cid";
            _ = awaitListed(&zed, arena, cid_on_hub, "up", 60_000, "f8. zed lists the call-in cid");
            _ = awaitListed(&cid, arena, zed_on_mem, "up", 20_000, "f8. cid lists zed");
            mailBothWays(&cid, &zed, arena, zed_on_mem, cid_on_hub, "f8.");
            cutAndRestore(&zed, &cid, arena, &cin_ssh, cid_on_hub, zed_on_mem, "awaiting_dial", "f8. cut");
            cid.closeStdinWait();
        }
        std.debug.print("smoke: peers: federation call-in member presence, mail, cut and redial ok\n", .{});

        // 8b. A second daemon of the call-in host (a stray: another build, a
        //     private broker) calls in under the same domain while the first
        //     holds the link: it is refused naming the holder and dials again
        //     only after HELD_RETRY_MS, while the first keeps the link and its
        //     peers stay listed throughout. Once the first is gone, it gets in.
        var cin2_pid: c.pid_t = -1;
        {
            const t0 = nowMs();
            const log_path = std.fmt.allocPrint(arena, "{s}/sketerm/mux.log", .{hub.st}) catch fail("oom");
            const log_from = if (readfile.capped(arena, log_path, 64 << 20)) |b| b.len else 0;
            var cia = cin.server(allocator, arena, exe, "cia");
            cia.initialize();
            _ = registered(&cia, arena, "f8b. cia");
            const cia_on_hub = FED_CALLIN ++ "/cia";
            _ = awaitListed(&zed, arena, cia_on_hub, "up", 60_000, "f8b. zed lists cia");
            const cin2 = FedHost.make(arena, root, "fc2");
            const cin2_ssh = FakeSsh.make(arena, root, "cin2", &hub, mux_bin);
            writeFileOrFail(std.fmt.allocPrintSentinel(arena, "{s}/sketerm/config.conf", .{cin2.cfg}, 0) catch fail("oom"), CALLIN_CONFIG, 0o600);
            cin2_pid = startFedDaemon(arena, &cin2, mux_bin, cin2_ssh.path.ptr, FED_CALLIN);
            var cib = cin2.server(allocator, arena, exe, "cib");
            cib.initialize();
            _ = registered(&cib, arena, "f8b. cib");
            const h = awaitHostWhy(&cib, arena, "", "taken", 60_000, "f8b. the second daemon is refused");
            const detail = str(h, "detail", "f8b. refusal detail");
            contains(detail, "another daemon of this host holds its link to the hub", "f8b. the refusal says why");
            contains(detail, "instance", "f8b. the refusal names the holder");
            printList(&cib, arena, "f8b. on the refused daemon,");
            const refused_at = nowMs();
            const stray_log = std.fmt.allocPrintSentinel(arena, "{s}/sketerm/mux.log", .{cin2.st}, 0) catch fail("oom");
            // The first keeps the link across the stray's next dial: cia is
            // listed up on the hub at every poll until that was refused as well.
            var polls: u32 = 0;
            while (std.mem.count(u8, readfile.capped(arena, stray_log, 64 << 20) orelse "", " refused the link: ") < 2) : (polls += 1) {
                if (nowMs() - refused_at > HELD_RETRY_MS + 60_000) fail("f8b. the stray stopped dialing");
                const p = listed(&zed, arena, cia_on_hub, "f8b. poll") orelse fail("f8b. cia vanished from the hub's list while the stray retried");
                if (!std.mem.eql(u8, if (p.get("link")) |v| v.string else "", "up")) fail("f8b. cia's link left up while the stray retried");
                _ = c.usleep(250_000);
            }
            // The hub logged the stray once, and never replaced the link.
            const whole = readfile.capped(arena, log_path, 64 << 20) orelse fail("f8b. the hub's log is unreadable");
            const text = whole[@min(log_from, whole.len)..];
            if (std.mem.count(u8, text, "peer federation: refused " ++ FED_CALLIN ++ " ") != 1) {
                std.debug.print("{s}\n", .{text});
                fail("f8b. the hub did not log the stray exactly once");
            }
            if (std.mem.indexOf(u8, text, "linked again") != null or std.mem.indexOf(u8, text, "FLAPPING") != null) fail("f8b. the stray replaced the link");
            std.debug.print("smoke: peers: f8b. the first daemon kept the link for {d} polls over {d} ms, the second was refused once in the hub's log\n", .{ polls, nowMs() - refused_at });
            // The first goes: the second gets in on its next dial.
            cia.closeStdinWait();
            const stopped_at = nowMs();
            if (nowMs() - refused_at < HELD_RETRY_MS - 500) fail("f8b. the stray dialed before its time");
            stopFedDaemon(cin_pid);
            _ = awaitListed(&zed, arena, FED_CALLIN ++ "/cib", "up", 3 * HELD_RETRY_MS + 30_000, "f8b. the second daemon gets in once the first is gone");
            _ = awaitListed(&cib, arena, zed_on_mem, "up", 20_000, "f8b. cib lists zed");
            std.debug.print("smoke: peers: f8b. the second daemon got in {d} ms after the first stopped\n", .{nowMs() - stopped_at});
            cib.closeStdinWait();
            std.debug.print("smoke: peers: federation keeps the first call-in daemon's link against a second one of the same host ok ({d} ms)\n", .{nowMs() - t0});
        }

        // 8c. A computer joins the hub while both daemons run: `sketerm peer` on
        //     either side is all it takes. It is refused until the hub has it,
        //     by the name it gave. The link to fedbox stays up throughout, and
        //     when the new one leaves only its own link ends.
        {
            const t0 = nowMs();
            const late = FedHost.make(arena, root, "fl");
            const late_ssh = FakeSsh.make(arena, root, "late", &hub, mux_bin);
            writeFileOrFail(std.fmt.allocPrintSentinel(arena, "{s}/sketerm/config.conf", .{late.cfg}, 0) catch fail("oom"), "[domain.fedhub]\nhost = fedhub\ntransport = ssh\n", 0o600);
            const late_pid = startFedDaemon(arena, &late, mux_bin, late_ssh.path.ptr, FED_LATE);
            var lou = late.server(allocator, arena, exe, "lou");
            lou.initialize();
            _ = registered(&lou, arena, "f8c. lou");
            const log_path = std.fmt.allocPrint(arena, "{s}/sketerm/mux.log", .{hub.st}) catch fail("oom");
            const log_from = if (readfile.capped(arena, log_path, 64 << 20)) |b| b.len else 0;

            late.peerSetup(allocator, arena, exe, &.{ "join", "fedhub" }, "f8c. join");
            const refused = awaitHostWhy(&lou, arena, "", "refused", 60_000, "f8c. the hub does not have it yet");
            contains(str(refused, "detail", "f8c. refusal"), "[domain." ++ FED_LATE ++ "]", "f8c. the refusal names the section the hub needs");
            hub.peerSetup(allocator, arena, exe, &.{ "hub", "add", FED_LATE, "--inbound" }, "f8c. hub add");
            const lou_on_hub = FED_LATE ++ "/lou";
            _ = awaitListed(&zed, arena, lou_on_hub, "up", 90_000, "f8c. zed lists lou");
            _ = awaitListed(&lou, arena, zed_on_mem, "up", 20_000, "f8c. lou lists zed");
            mailBothWays(&lou, &zed, arena, zed_on_mem, lou_on_hub, "f8c.");

            late.peerSetup(allocator, arena, exe, &.{"leave"}, "f8c. leave");
            _ = awaitListed(&zed, arena, lou_on_hub, "down", 20_000, "f8c. lou's link ends");
            hub.peerSetup(allocator, arena, exe, &.{ "hub", "remove", FED_LATE }, "f8c. hub remove");
            awaitUnlisted(&zed, arena, lou_on_hub, "f8c. the hub drops lou");
            _ = awaitListed(&zed, arena, mia_on_hub, "up", 5_000, "f8c. fedbox is still linked");
            const whole = readfile.capped(arena, log_path, 64 << 20) orelse fail("f8c. the hub's log is unreadable");
            if (std.mem.indexOf(u8, whole[@min(log_from, whole.len)..], "link to " ++ FED_DOMAIN ++ " down") != null) fail("f8c. the link to fedbox went down meanwhile");
            lou.closeStdinWait();
            stopFedDaemon(late_pid);
            std.debug.print("smoke: peers: federation takes a new member while the daemons run, and lets it go ok ({d} ms)\n", .{nowMs() - t0});
        }

        // 9. Aliases across the federation, no GUI anywhere: a session named
        //    zenit on each host gives its server the alias zenit on the hub
        //    and zenit-1 on the member (the hub's is live). The member's
        //    session ends; mail to zenit-1 waits; a NEW member session named
        //    zenit resumes zenit-1 (not zenit-2) and gets that mail.
        {
            const t0 = nowMs();
            var zh = hub.sessionServer(allocator, arena, exe, hub.spawnTitled(allocator, arena, "zenit"));
            zh.initialize();
            expectStr(registered(&zh, arena, "f9. the hub's zenit"), "alias", "zenit", "f9. the hub's session is zenit");
            _ = awaitListed(&mia, arena, "zenit", "up", 20_000, "f9. the member sees the hub's zenit");
            var zm = mem.sessionServer(allocator, arena, exe, mem.spawnTitled(allocator, arena, "zenit"));
            zm.initialize();
            expectStr(registered(&zm, arena, "f9. the member's zenit"), "alias", "zenit-1", "f9. the member's session is zenit-1");
            _ = awaitListed(&zed, arena, "zenit-1", "up", 20_000, "f9. the hub sees the member's zenit-1");
            printList(&zed, arena, "f9. on the hub, zed's");
            zm.closeStdinWait();
            mem.killSession(allocator, arena, "zenit");
            awaitOffline(&zed, arena, "zenit-1", false, "f9. zenit-1 offline on the hub");
            expectStr(send(&zed, arena, "zenit-1", "for whoever is zenit-1 next", "f9. send"), "outcome", "queued", "f9. mail to the gone zenit-1 waits");
            var zm2 = mem.sessionServer(allocator, arena, exe, mem.spawnTitled(allocator, arena, "zenit"));
            zm2.initialize();
            expectStr(registered(&zm2, arena, "f9. a new member zenit"), "alias", "zenit-1", "f9. the new session resumed zenit-1");
            expectStr(readOne(&zm2, arena, 20_000, "f9. the resumed alias's mail"), "text", "for whoever is zenit-1 next", "f9. the waiting mail moved to it");
            printList(&zm2, arena, "f9. on the member, the resumed zenit-1's");
            zm2.closeStdinWait();
            // 10. A session nobody named (a minted name) is named after its
            //     server's working directory until a viewer titles it (what the
            //     GUI sends for a pane or tab title): the title then replaces
            //     that alias, and the server inside is told. Once the session
            //     itself is given a name, that replaces the title's, and a
            //     rename moves it again. It is still reached by what it was
            //     called, from the other host too, and no title is its subject.
            {
                const origin = hub.spawnTitled(allocator, arena, "s4242-1");
                var inner = hub.sessionServer(allocator, arena, exe, origin);
                inner.initialize();
                var cwd_buf: [4096]u8 = undefined;
                const cwd = std.mem.sliceTo(c.getcwd(&cwd_buf, cwd_buf.len) orelse fail("f10. getcwd"), 0);
                var sb: [peeraddr.SLUG_MAX]u8 = undefined;
                const dir_alias = (peermail.defaultAlias(&sb, .{}, cwd) orelse fail("f10. the rig's directory has no slug")).slug;
                if (!std.mem.startsWith(u8, str(registered(&inner, arena, "f10. an untitled session"), "alias", "f10."), dir_alias)) fail("f10. an untitled session is not named after its directory");
                var viewer = muxclient.Conn.connectProbed(allocator, hub.sock(arena)) catch fail("f10. connect a viewer");
                defer viewer.deinit();
                viewer.sendJson(.attach, .{ .name = "s4242-1" }) catch fail("f10. attach");
                (viewer.recvExpectFor(&.{.snapshot}, 10_000) catch fail("f10. attach snapshot")).deinit(allocator);
                viewer.sendJson(.peer_subject, peermail.SubjectReq{ .title = "Qq Work" }) catch fail("f10. send the title");
                awaitAlias(&inner, arena, "qq-work", "f10. the viewer's title");
                viewer.sendJson(.rename, .{ .name = "s4242-1", .new_name = "Kozze" }) catch fail("f10. rename");
                (viewer.recvExpectFor(&.{.ok}, 10_000) catch fail("f10. rename ok")).deinit(allocator);
                awaitAlias(&inner, arena, "kozze", "f10. the session's own name");
                viewer.sendJson(.rename, .{ .name = "Kozze", .new_name = "Folio Two" }) catch fail("f10. rename again");
                (viewer.recvExpectFor(&.{.ok}, 10_000) catch fail("f10. rename again ok")).deinit(allocator);
                awaitAlias(&inner, arena, "folio-two", "f10. a rename");
                viewer.sendJson(.peer_subject, peermail.SubjectReq{ .title = "Something else" }) catch fail("f10. another title");
                _ = awaitListed(&mia, arena, "folio-two", "up", 20_000, "f10. the member sees the new alias");
                expectStr(send(&mia, arena, "kozze", "by its old name", "f10. send"), "outcome", "delivered", "f10. mail to the old alias");
                expectStr(readOne(&inner, arena, 10_000, "f10. mail by the old alias"), "text", "by its old name", "f10. the mail");
                awaitSubject(&zed, arena, "folio-two", null, "f10. no title is a subject");
                expectStr(registered(&inner, arena, "f10. a later title"), "alias", "folio-two", "f10. a later title moved the alias");
                inner.closeStdinWait();
            }
            zh.closeStdinWait();
            std.debug.print("smoke: peers: federated aliases zenit / zenit-1, a new session resumes zenit-1 with its mail, a title and then a name and a rename move an alias ok ({d} ms)\n", .{nowMs() - t0});
        }

        // 11. The member's daemon restarts while mia sits idle, and no tool is
        //     called on her until the hub has an answer: her server dials the
        //     new daemon by itself, so the hub lists her live again and a
        //     message from the other host is delivered there, not queued for
        //     her next tool call. The link is held down across the restart so
        //     the hub's redial cannot autostart a daemon in between.
        {
            const t0 = nowMs();
            cutLink(arena, &ssh, "f11.");
            stopFedDaemon(mem_pid);
            mem_pid = startFedDaemon(arena, &mem, mux_bin, null, null);
            if (c.unlink(ssh.down.ptr) != 0) fail("f11. could not restore the link");
            const deadline = nowMs() + 90_000;
            while (true) {
                if (listed(&zed, arena, mia_on_hub, "f11. poll")) |p| {
                    if (boolOf(p, "live", "f11.") and std.mem.eql(u8, if (p.get("link")) |v| v.string else "", "up")) break;
                }
                if (nowMs() > deadline) {
                    printList(&zed, arena, "f11. mia never came back,");
                    fail("f11. an idle server did not register with its restarted daemon by itself");
                }
                _ = c.usleep(200_000);
            }
            const r = send(&zed, arena, mia_on_hub, "after your daemon restarted", "f11. send");
            expectStr(r, "outcome", "delivered", "f11. outcome to an idle server whose daemon restarted");
            const it = readOne(&mia, arena, 10_000, "f11. mia peer_read");
            expectStr(it, "text", "after your daemon restarted", "f11. text");
            if (boolOf(it, "queued", "f11.")) fail("f11. the message was queued for a server that was live");
            std.debug.print("smoke: peers: an idle server is back on its restarted daemon by itself, and mail from another host is delivered ok ({d} ms)\n", .{nowMs() - t0});
        }
        stopFedDaemon(cin2_pid);
    }

    mia.closeStdinWait();
    zed.closeStdinWait();
    stopFedDaemon(hub_pid);
    stopFedDaemon(mem_pid);
    std.debug.print("smoke: peers federation stage ok ({d} ms)\n", .{nowMs() - started});
}
