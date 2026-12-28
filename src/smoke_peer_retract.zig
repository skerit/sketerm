//! Taking a peer message back, with real daemons and `sketerm-mcp` servers:
//! `run` on one computer (a closed session, slow mail and polled mail in a
//! live server, a daemon that starts again, the command line), `runLinked`
//! over a link that drops. Both start daemons of their own (`FedHost`).

const std = @import("std");
const c = @import("c.zig").c;
const rig = @import("smoke_peers.zig");
const readfile = @import("util/readfile.zig");
const nowMs = @import("util/clock.zig").nowMs;
const Mcp = rig.Mcp;
const FedHost = rig.FedHost;
const fail = rig.fail;

/// Longer than any part runs: no message here expires.
const TTL_TEXT = "600000";

const Host = struct {
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    exe: [*:0]const u8,
    mux_bin: [*:0]const u8,
    dirs: FedHost,
    /// The fake ssh its daemon dials with, and its name as a peer host.
    ssh: ?[*:0]const u8 = null,
    name: ?[*:0]const u8 = null,
    daemon: c.pid_t = 0,

    fn make(allocator: std.mem.Allocator, arena: std.mem.Allocator, exe: [*:0]const u8, name: []const u8) Host {
        var dirs = FedHost.make(arena, rig.rootDir(), name);
        dirs.ttl = TTL_TEXT;
        return .{
            .allocator = allocator,
            .arena = arena,
            .exe = exe,
            .mux_bin = c.getenv("SKETERM_MUX_BIN") orelse fail("the rig must export SKETERM_MUX_BIN (the built sketerm-mux)"),
            .dirs = dirs,
        };
    }

    fn start(h: *Host) void {
        h.daemon = rig.startFedDaemon(h.arena, &h.dirs, h.mux_bin, h.ssh, h.name);
    }

    fn stop(h: *Host) void {
        rig.stopFedDaemon(h.daemon);
        h.daemon = 0;
    }

    /// A session called `name` with its server, under a client of its own:
    /// a program the rig runs is in none of them.
    fn session(h: *Host, name: [:0]const u8) Session {
        const runs = std.fmt.allocPrintSentinel(h.arena, "{s}/runs-{s}-{d}", .{ h.dirs.st, name, nowMs() }, 0) catch fail("oom");
        rig.mkdirOrFail(runs);
        var m = Mcp.spawnWith(h.allocator, h.exe, .{ .under = &.{}, .runs_dir = runs.ptr, .unset_env = &rig.UNSET, .set_env = h.dirs.env(h.arena, .{ "SKETERM_PEER_NAME", name.ptr }) });
        m.initialize();
        _ = rig.registered(&m, h.arena, "a session's server");
        return .{ .h = h, .m = m, .runs = runs };
    }

    /// `sketerm peer retract ARGS` as the user runs it, outside every session.
    fn user(h: *Host, args: []const u8, comptime what: []const u8) []const u8 {
        const out = std.fmt.allocPrint(h.arena, "{s}/user.out", .{h.dirs.st}) catch fail("oom");
        const cmd = std.fmt.allocPrintSentinel(h.arena, "env -u SKETERM_SESSION -u SKETERM_MUX_SOCKET -u SKETERM_PEER_NAME XDG_RUNTIME_DIR='{s}' XDG_STATE_HOME='{s}' XDG_CONFIG_HOME='{s}' '{s}' peer retract {s} > '{s}'", .{ h.dirs.rt, h.dirs.st, h.dirs.cfg, std.mem.span(h.exe), args, out }, 0) catch fail("oom");
        _ = c.system(cmd.ptr);
        return readfile.cappedAlloc(h.arena, out, 1 << 20) catch fail(what ++ ": the command printed nothing");
    }
};

const Session = struct {
    h: *Host,
    m: Mcp,
    runs: [:0]const u8,

    fn close(s: *Session) void {
        s.m.closeStdinWait();
    }

    /// Its server is on the daemon that started again.
    fn awaitLink(s: *Session) void {
        const deadline = nowMs() + 20_000;
        while (nowMs() < deadline) {
            const caps = rig.call(&s.m, s.h.arena, "capabilities", "{}", "capabilities after a restart");
            if (rig.boolOf((caps.get("peers") orelse fail("capabilities has no peers")).object, "available", "capabilities after a restart")) return;
            _ = c.usleep(100_000);
        }
        fail("a server never came back to the daemon that started again");
    }

    /// Send `text` to `to` as slow mail. @return its id.
    fn send(s: *Session, to: []const u8, text: []const u8, outcome: []const u8, comptime what: []const u8) []const u8 {
        const args = std.fmt.allocPrint(s.h.arena, "{{\"to\":\"{s}\",\"text\":\"{s}\",\"quiet\":true}}", .{ to, text }) catch fail("oom");
        const r = rig.call(&s.m, s.h.arena, "peer_send", args, what ++ " peer_send");
        rig.expectStr(r, "outcome", outcome, what ++ " peer_send outcome");
        return rig.str(r, "id", what);
    }

    /// `peer_retract` of `id`: its one result, printed for the log.
    fn retract(s: *Session, id: []const u8, comptime what: []const u8) std.json.ObjectMap {
        const r = rig.call(&s.m, s.h.arena, "peer_retract", std.fmt.allocPrint(s.h.arena, "{{\"id\":\"{s}\"}}", .{id}) catch fail("oom"), what ++ " peer_retract");
        const results = (r.get("results") orelse fail(what ++ ": no results")).array.items;
        if (results.len != 1) fail(what ++ ": not one result");
        return results[0].object;
    }

    fn expect(s: *Session, id: []const u8, outcome: []const u8, reason: ?[]const u8, comptime what: []const u8) std.json.ObjectMap {
        const r = s.retract(id, what);
        rig.expectStr(r, "outcome", outcome, what ++ " outcome");
        if (reason) |why| rig.expectStr(r, "reason", why, what ++ " reason") else if (r.get("reason")) |v| {
            std.debug.print("reason {s}\n", .{v.string});
            fail(what ++ ": a reason nobody expected");
        }
        return r;
    }

    /// Its next turn begins. @return what the hook prints into it.
    fn turn(s: *Session, comptime what: []const u8) []const u8 {
        const in = rig.inputFile(s.h.arena, s.runs, "prompt.json", "{\"session_id\":\"s\",\"cwd\":\"/w\",\"hook_event_name\":\"UserPromptSubmit\",\"prompt\":\"hi\"}");
        return rig.runInTree(s.h.arena, s.runs, s.h.exe, std.fmt.allocPrint(s.h.arena, "'{{exe}}' mcp hook < '{s}'", .{in}) catch fail("oom"), what).out;
    }
};

pub fn run(allocator: std.mem.Allocator, exe: [*:0]const u8) void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h = Host.make(allocator, arena, exe, "r1");
    h.start();
    defer h.stop();
    var alice = h.session("alice");
    defer alice.close();
    var bob = h.session("bob");

    // 1. A closed session: its next server never hears of the message.
    {
        var carol = h.session("carol");
        carol.close();
        rig.awaitOffline(&alice.m, arena, "carol", false, "1. carol left");
        const id = alice.send("carol", "never read this", "queued", "1.");
        _ = alice.expect(id, "retracted", null, "1.");
        var again = h.session("carol");
        rig.expectNothing(&again.m, arena, "1. carol's next server");
        again.close();
    }
    std.debug.print("smoke: peers: mail of a closed session taken back ok\n", .{});

    // 2. Slow mail that bob's running server holds, and what a session
    //    polls: neither his next turn nor peer_read hands it.
    {
        const slow = alice.send("bob", "slow and wrong", "queued_slow", "2.");
        const keep = alice.send("bob", "slow and right", "queued_slow", "2. another");
        _ = alice.expect(slow, "retracted", null, "2. slow mail");
        const turn = bob.turn("2. bob's turn");
        rig.contains(turn, "slow and right", "2. the other one arrives");
        if (std.mem.indexOf(u8, turn, "wrong") != null) fail("2. a message taken back was shown");
        const polled = rig.send(&alice.m, arena, "bob", "polled and wrong", "2. polled");
        if (!rig.boolOf(polled, "to_polls", "2. polled")) fail("2. bob does not read as polling");
        _ = alice.expect(rig.str(polled, "id", "2."), "retracted", null, "2. polled mail");
        rig.expectNothing(&bob.m, arena, "2. bob's peer_read");
        // Read already: said so, with how long ago.
        const r = alice.expect(keep, "already_read", null, "2. a message that was read");
        const ago = (r.get("read_ago_s") orelse fail("2. it does not say how long ago")).integer;
        if (ago < 0 or ago > 60) fail("2. it was not read that long ago");
    }
    std.debug.print("smoke: peers: mail a server holds taken back, mail that was read said to be ok\n", .{});

    // 3. Bob takes back only his own, by the tool and by a shell of his
    //    session; the user takes back anybody's.
    {
        const id = alice.send("bob", "mind your step", "queued_slow", "3.");
        _ = bob.expect(id, "unknown_id", null, "3. bob retracts what alice sent");
        const shell = rig.runInTree(arena, bob.runs, exe, std.fmt.allocPrint(arena, "'{{exe}}' peer retract {s}", .{id}) catch fail("oom"), "3. bob's shell");
        rig.contains(shell.out, "UNKNOWN ID", "3. bob's shell retracts what alice sent");
        if (std.mem.eql(u8, shell.rc, "0")) fail("3. a retraction that took nothing back exits 0");
        const list = h.user("", "3. the list");
        rig.contains(list, id, "3. the list names the message");
        rig.contains(list, "with its session's server, not shown yet: \"mind your step\"", "3. the list says where it is");
        rig.contains(list, "1 sent from this computer", "3. nothing else waits");
        rig.contains(h.user(id, "3. the user retracts"), "to bob: retracted. Its session was not given it and never will be.", "3. the user retracts");
        rig.contains(h.user("", "3. the empty list"), "nothing that this computer sent is waiting", "3. the empty list");
        rig.expectNothing(&bob.m, arena, "3. bob's peer_read");
    }
    std.debug.print("smoke: peers: the user takes back any message, a session only its own ok\n", .{});

    // 4. The daemon ends while bob's server holds two. His next turn is
    //    given one of them before a daemon is back, and then his session is
    //    closed: nobody but his server's note knows which.
    {
        const shown = alice.send("bob", "shown without a daemon", "queued_slow", "4.");
        h.stop();
        rig.contains(bob.turn("4. bob's turn without a daemon"), "shown without a daemon", "4. the turn");
        bob.close();
        h.start();
        rig.contains(h.user(shown, "4. the user retracts"), "to bob: ALREADY READ", "4. shown while no daemon ran");
        // And one nobody showed: held by a server when the daemon ended.
        alice.awaitLink();
        var next = h.session("bob");
        const held = alice.send("bob", "held through a restart", "queued_slow", "4. held");
        h.stop();
        h.start();
        alice.awaitLink();
        rig.contains(h.user(held, "4. the user retracts at once"), "to bob: ", "4. an answer");
        // The server came back by then, or the wish was kept until it did.
        const deadline = nowMs() + 20_000;
        while (std.mem.indexOf(u8, h.user(held, "4. later"), "to bob: retracted") == null) {
            if (nowMs() > deadline) fail("4. a message held through a restart was never taken back");
            _ = c.usleep(200_000);
        }
        rig.expectNothing(&next.m, arena, "4. bob's peer_read");
        next.close();
    }
    std.debug.print("smoke: peers: retraction across a daemon's restart ok\n", .{});
}

pub fn runLinked(allocator: std.mem.Allocator, exe: [*:0]const u8) void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var hub = Host.make(allocator, arena, exe, "rh");
    var mem = Host.make(allocator, arena, exe, "rm");
    const ssh = rig.FakeSsh.make(arena, rig.rootDir(), "ret", &mem.dirs, mem.mux_bin);
    hub.ssh = ssh.path.ptr;
    hub.name = "rethub";
    rig.writeFileOrFail(std.fmt.allocPrintSentinel(arena, "{s}/sketerm/config.conf", .{hub.dirs.cfg}, 0) catch fail("oom"), "peer_hub = true\n\n[domain.retbox]\nhost = retbox\ntransport = ssh\npeers = true\n", 0o600);
    mem.start();
    defer mem.stop();
    hub.start();
    defer hub.stop();
    var zed = hub.session("zed");
    defer zed.close();
    var mia = mem.session("mia");
    defer mia.close();
    _ = rig.awaitListed(&zed.m, arena, "retbox/mia", "up", 40_000, "the hub lists mia");
    _ = rig.awaitListed(&mia.m, arena, "rethub/zed", "up", 20_000, "the member lists zed");

    // 1. Held by a server on the other computer, both ways.
    const there = zed.send("retbox/mia", "wrong computer", "queued_slow", "l1.");
    _ = zed.expect(there, "retracted", null, "l1. hub to member");
    const back = mia.send("rethub/zed", "wrong too", "queued_slow", "l1. back");
    _ = mia.expect(back, "retracted", null, "l1. member to hub");
    rig.expectNothing(&mia.m, arena, "l1. mia's peer_read");
    rig.expectNothing(&zed.m, arena, "l1. zed's peer_read");
    // 2. Read over there.
    const read = zed.send("retbox/mia", "right one", "queued_slow", "l2.");
    rig.expectStr(rig.readOne(&mia.m, arena, 10_000, "l2. mia reads"), "id", read, "l2. what mia reads");
    _ = zed.expect(read, "already_read", null, "l2.");
    std.debug.print("smoke: peers: retraction over a link ok\n", .{});

    // 3. The link is down: said so, and carried out by itself when it is back.
    const far = zed.send("retbox/mia", "out of reach", "queued_slow", "l3.");
    rig.cutLink(arena, &ssh, "l3.");
    _ = rig.awaitListed(&zed.m, arena, "retbox/mia", "down", 20_000, "l3. the link is down");
    const down = zed.expect(far, "not_confirmed", "link_down", "l3. while the link is down");
    if (!rig.boolOf(down, "kept", "l3.")) fail("l3. the wish is not kept");
    // One that never left goes at once.
    const here = zed.send("retbox/mia", "never left", "queued", "l3. queued");
    _ = zed.expect(here, "retracted", null, "l3. one that never left");
    if (c.unlink(ssh.down.ptr) != 0) fail("l3. let the fake ssh in again");
    _ = rig.awaitListed(&zed.m, arena, "retbox/mia", "up", 40_000, "l3. the link is back");
    _ = zed.expect(far, "retracted", null, "l3. once the link is back");
    rig.expectNothing(&mia.m, arena, "l3. mia's peer_read");
    std.debug.print("smoke: peers: retraction while a link was down carried out when it was back ok\n", .{});
}
