//! Taking a peer message back, tried on whole computers: a broker's store
//! (`peermail`) with its files, the servers of its sessions, and the link to
//! a second broker, with every frame on its way until the test carries it.
//! `Server` is the smallest server that keeps `mcp_peer`'s rules: a recall is
//! answered from what it holds, and what it shows without a daemon is noted.
//!
//! The one promise every test here checks (`World.check`): a message that was
//! answered `retracted` was not shown and never is, and one answered
//! `already_read` was.

const std = @import("std");
const c = @import("../c.zig").c;
const vocab = @import("../agent/vocab.zig");
const pathz = @import("../util/pathz.zig");
const peermail = @import("peermail.zig");
const peerledger = @import("peerledger.zig");
const peerretract = @import("peerretract.zig");
const readfile = @import("../util/readfile.zig");
const atomicwrite = @import("../util/atomicwrite.zig");
const Store = peermail.Store;
const Outcome = vocab.RetractOutcome;
const Reason = vocab.RetractReason;
const t = std.testing;

const HOUR: i64 = 3_600_000;
/// The connection of the user's command line.
const USER: u32 = 9_000;

/// What the test knows of one message: whether its session was ever given
/// it, and whether anybody was told that it was not.
const Fact = struct {
    id: []const u8,
    shown: bool = false,
    taken_back: bool = false,
    /// Its sender was told that it was refused.
    refused: bool = false,
};

const Answer = struct { conn: u32, id: []const u8, results: []const peermail.RetractResult };

const World = struct {
    arena: std.heap.ArenaAllocator,
    now: i64 = 1_000_000,
    next_conn: u32 = 100,
    next_pid: i32 = 1_000,
    sides: std.ArrayList(*Side) = .empty,
    facts: std.ArrayList(Fact) = .empty,
    answers: std.ArrayList(Answer) = .empty,
    /// Each side's half of the link takes messages back.
    retracts: bool = true,
    /// Two servers of one address ran at once: both may have the same mail.
    shared: bool = false,

    fn init() World {
        return .{ .arena = .init(t.allocator) };
    }

    fn deinit(w: *World) void {
        for (w.sides.items) |s| {
            s.store.deinit();
            s.dir.remove();
        }
        w.arena.deinit();
    }

    fn a(w: *World) std.mem.Allocator {
        return w.arena.allocator();
    }

    fn conn(w: *World) u32 {
        w.next_conn += 1;
        return w.next_conn;
    }

    fn side(w: *World, hub: bool) !*Side {
        const s = try w.a().create(Side);
        s.* = .{ .w = w, .hub = hub, .dir = pathz.TempDir.make("sk-retract") orelse return error.SkipZigTest };
        try w.sides.append(w.a(), s);
        try s.start();
        return s;
    }

    fn fact(w: *World, id: []const u8) *Fact {
        for (w.facts.items) |*f| if (std.mem.eql(u8, f.id, id)) return f;
        w.facts.append(w.a(), .{ .id = w.a().dupe(u8, id) catch unreachable }) catch unreachable;
        return &w.facts.items[w.facts.items.len - 1];
    }

    /// The hub `h` and the member `m` are linked from now on.
    fn link(w: *World, h: *Side, m: *Side) !void {
        h.link = w.conn();
        m.link = w.conn();
        h.far = m;
        m.far = h;
        try m.store.uplinkUp(m.link, .{ .host = "hub", .as = "box", .slow_mail = true, .retracts = w.retracts }, .inbound, w.now, w.now);
        h.store.linkUp("box", h.link, .{ .slow = true, .retracts = w.retracts }, w.now, w.now);
    }

    /// The link drops, with what was on its way.
    fn cut(w: *World, h: *Side) void {
        const m = h.far orelse return;
        for ([_]*Side{ h, m }) |s| {
            const old = s.link;
            s.link = 0;
            s.far = null;
            s.relays.clearRetainingCapacity();
            s.store.connGone(old, w.now);
        }
    }

    /// Carry every frame that is on its way, and what that causes.
    fn settle(w: *World) !void {
        while (true) {
            var moved = false;
            for (w.sides.items) |s| {
                s.store.tick(w.now);
                while (try s.carryRelay()) moved = true;
                for (s.servers.items) |v| {
                    while (try v.receive()) moved = true;
                    while (v.deliverAnswers()) moved = true;
                }
            }
            if (!moved) return;
        }
    }

    fn pass(w: *World, ms: i64) !void {
        w.now += ms;
        for (w.sides.items) |s| {
            s.store.tick(w.now);
            s.store.sweep(w.now);
        }
        try w.settle();
    }

    /// What `conn` was answered about `id`, and what that promises.
    fn note(w: *World, conn_id: u32, r: peermail.RetractReply) void {
        const results = w.a().dupe(peermail.RetractResult, r.results) catch unreachable;
        for (results) |*x| {
            x.to = w.a().dupe(u8, x.to) catch unreachable;
            if (x.outcome == .retracted and results.len == 1) w.fact(r.id).taken_back = true;
        }
        w.answers.append(w.a(), .{ .conn = conn_id, .id = w.a().dupe(u8, r.id) catch unreachable, .results = results }) catch unreachable;
    }

    /// The last answer `conn` got, taken; null = none came.
    fn answer(w: *World, conn_id: u32) ?peermail.RetractResult {
        var i = w.answers.items.len;
        while (i > 0) {
            i -= 1;
            if (w.answers.items[i].conn != conn_id) continue;
            return w.answers.orderedRemove(i).results[0];
        }
        return null;
    }

    fn check(w: *World) !void {
        for (w.facts.items) |f| if (f.shown and f.taken_back) {
            std.debug.print("{s} was answered as taken back, and shown\n", .{f.id});
            return error.TestUnexpectedResult;
        };
    }
};

/// One computer.
const Side = struct {
    w: *World,
    hub: bool,
    dir: pathz.TempDir,
    store: Store = undefined,
    servers: std.ArrayList(*Server) = .empty,
    link: u32 = 0,
    far: ?*Side = null,
    /// Relays on their way to `far`.
    relays: std.ArrayList([]const u8) = .empty,

    fn start(s: *Side) !void {
        s.store = try Store.init(t.allocator, .{
            .dir = s.dir.path(),
            .host = if (s.hub) "hub" else "boxhost",
            .ttl_ms = 6 * HOUR,
            .hub = s.hub,
            .domains = &.{"box"},
            .emit = .{ .ctx = s, .func = emit },
            .procs = .{ .ctx = s, .of = procOf, .alive = alive },
        });
        s.store.load(s.w.now);
    }

    /// Its daemon ends, and what was on its way to it is lost.
    fn stop(s: *Side) void {
        if (s.far) |f| s.w.cut(if (s.hub) s else f);
        for (s.servers.items) |v| v.lose();
        s.store.deinit();
    }

    fn restart(s: *Side) !void {
        s.stop();
        try s.start();
    }

    fn server(s: *Side, address: []const u8) !*Server {
        const v = try s.w.a().create(Server);
        s.w.next_pid += 1;
        v.* = .{ .side = s, .address = address, .pid = s.w.next_pid };
        try s.servers.append(s.w.a(), v);
        return v;
    }

    /// A server of `address` that registered.
    fn up(s: *Side, address: []const u8) !*Server {
        const v = try s.server(address);
        try v.dial();
        return v;
    }

    fn emit(ctx: *anyopaque, conn: u32, out: peermail.Out) bool {
        const s: *Side = @ptrCast(@alignCast(ctx));
        const w = s.w;
        switch (out) {
            .relay => |r| {
                if (conn != s.link or conn == 0) return false;
                s.relays.append(w.a(), std.json.Stringify.valueAlloc(w.a(), r, .{ .emit_null_optional_fields = false }) catch return false) catch return false;
                return true;
            },
            .retract_reply => |r| {
                w.note(conn, r);
                return true;
            },
            else => {},
        }
        const v = s.serverAt(conn) orelse return false;
        switch (out) {
            .deliver => |d| v.in.append(w.a(), .{ .mail = w.a().dupe(u8, d.id) catch return false }) catch return false,
            .event => |e| {
                v.events += 1;
                if (e.outcome == .refused) w.fact(e.id).refused = true;
            },
            .self_changed => {
                const me = (s.store.selfInfo(w.a(), conn) catch return false) orelse return false;
                v.in.append(w.a(), .{ .me = w.a().dupe(u8, me.address) catch return false }) catch return false;
                v.in.append(w.a(), .{ .note = w.a().dupe(u8, me.shown_file) catch return false }) catch return false;
            },
            .recall => |r| v.in.append(w.a(), .{ .recall = w.a().dupe(u8, r.id) catch return false }) catch return false,
            else => {},
        }
        return true;
    }

    fn serverAt(s: *Side, conn: u32) ?*Server {
        for (s.servers.items) |v| if (v.conn == conn and conn != 0) return v;
        return null;
    }

    fn procOf(ctx: *anyopaque, conn: u32) peermail.Proc {
        const s: *Side = @ptrCast(@alignCast(ctx));
        return if (s.serverAt(conn)) |v| .{ .pid = v.pid, .start = 1 } else .{};
    }

    fn alive(ctx: *anyopaque, p: peermail.Proc) bool {
        const s: *Side = @ptrCast(@alignCast(ctx));
        for (s.servers.items) |v| if (v.pid == p.pid) return v.runs;
        return false;
    }

    /// Carry one relay to the far side. @return whether one was on its way.
    fn carryRelay(s: *Side) !bool {
        const f = s.far orelse return false;
        if (s.relays.items.len == 0) return false;
        const rl = try std.json.parseFromSliceLeaky(peermail.Relay, s.w.a(), s.relays.orderedRemove(0), .{ .ignore_unknown_fields = true });
        try f.store.relayIn(f.link, rl, s.w.now);
        return true;
    }

    /// `conn` asks for `id` back. @return the answer when it came at once.
    fn ask(s: *Side, conn: u32, id: []const u8) !?peermail.RetractResult {
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        switch (try s.store.retract(arena.allocator(), conn, null, .{ .req = 1, .id = id }, s.w.now)) {
            .later => return null,
            .reply => |r| {
                s.w.note(conn, r);
                return s.w.answer(conn);
            },
        }
    }

    /// The user asks for `id` back and waits for the answer as the daemon does.
    fn takeBack(s: *Side, id: []const u8) !peermail.RetractResult {
        if (try s.ask(USER, id)) |r| return r;
        try s.w.settle();
        if (s.w.answer(USER)) |r| return r;
        for (0..8) |_| {
            try s.w.pass(1_000);
            if (s.w.answer(USER)) |r| return r;
        }
        return error.NoAnswer;
    }

    fn waiting(s: *Side, arena: std.mem.Allocator, conn: u32) ![]const peermail.RetractWaiting {
        return (try s.store.retract(arena, conn, null, .{}, s.w.now)).reply.waiting;
    }

    fn hasLive(s: *Side, address: []const u8) bool {
        for (s.servers.items) |v| if (v.conn != 0 and std.mem.eql(u8, v.address, address)) return true;
        return false;
    }

    fn entry(s: *Side, id: []const u8) *peerledger.Entry {
        for (0..s.store.ledger.len()) |i| if (std.mem.eql(u8, s.store.ledger.at(i).id, id)) return s.store.ledger.at(i);
        unreachable;
    }
};

/// The server of one session.
const Server = struct {
    side: *Side,
    address: []const u8,
    pid: i32,
    runs: bool = true,
    conn: u32 = 0,
    recalls: bool = true,
    durable: bool = true,
    /// Mail for it is pushed at once, or waits for the next turn.
    armed: bool = false,
    in: std.ArrayList(union(enum) { mail: []const u8, recall: []const u8, me: []const u8, note: []const u8 }) = .empty,
    out: std.ArrayList(union(enum) { ack: []const u8, recalled: peermail.Recalled }) = .empty,
    pending: std.ArrayList([]const u8) = .empty,
    shown: std.ArrayList(struct { id: []const u8, at: i64 }) = .empty,
    withdrawn: std.ArrayList([]const u8) = .empty,
    unsent: std.ArrayList([]const u8) = .empty,
    /// How often it was told what became of what it sent.
    events: usize = 0,
    /// Where the daemon looks for what it showed (`SelfInfo.shown_file`).
    note_at: []const u8 = "",

    fn a(v: *Server) std.mem.Allocator {
        return v.side.w.a();
    }

    fn dial(v: *Server) !void {
        const w = v.side.w;
        for (v.side.servers.items) |x| if (x != v and x.runs and std.mem.eql(u8, x.address, v.address)) {
            w.shared = true;
        };
        v.conn = w.conn();
        const s = &v.side.store;
        try s.register(v.conn, .{ .address = v.address, .durable = v.durable, .pid = v.pid, .slow_mail = true, .wakes_held = true, .armed = v.armed, .recalls = v.recalls, .client_pid = v.pid + 100_000 }, w.now);
        const me = (try s.selfInfo(v.a(), v.conn)).?;
        v.address = try v.a().dupe(u8, me.address);
        v.note_at = me.shown_file;
        for (v.unsent.items) |id| try v.out.append(v.a(), .{ .ack = id });
        v.unsent.clearRetainingCapacity();
        s.flush(v.conn, w.now);
    }

    /// Its connection is gone, with what was on its way both ways.
    fn lose(v: *Server) void {
        if (v.conn == 0) return;
        const old = v.conn;
        for (v.out.items) |o| if (o == .ack) v.unsent.append(v.a(), o.ack) catch unreachable;
        v.in.clearRetainingCapacity();
        v.out.clearRetainingCapacity();
        v.conn = 0;
        v.noteShown();
        v.side.store.deregister(old, v.side.w.now);
    }

    /// It ends. What it sent before arrives still.
    fn end(v: *Server) void {
        while (v.deliverAnswers()) {}
        const old = v.conn;
        v.conn = 0;
        v.in.clearRetainingCapacity();
        v.runs = false;
        if (old != 0) v.side.store.deregister(old, v.side.w.now);
    }

    fn noteShown(v: *Server) void {
        if (!v.recalls or v.note_at.len == 0 or v.shown.items.len == 0) return;
        var aw: std.Io.Writer.Allocating = .init(v.a());
        for (v.shown.items) |x| aw.writer.print("{s} {d}\n", .{ x.id, x.at }) catch unreachable;
        atomicwrite.writeFileExact(v.note_at, aw.written(), 0o600) catch unreachable;
    }

    fn holds(list: []const []const u8, id: []const u8) ?usize {
        for (list, 0..) |x, i| if (std.mem.eql(u8, x, id)) return i;
        return null;
    }

    fn shownAt(v: *Server, id: []const u8) ?i64 {
        for (v.shown.items) |x| if (std.mem.eql(u8, x.id, id)) return x.at;
        return null;
    }

    /// Take one frame of the daemon. @return whether one was on its way.
    fn receive(v: *Server) !bool {
        if (v.in.items.len == 0) return false;
        const w = v.side.w;
        switch (v.in.orderedRemove(0)) {
            .me => |x| v.address = x,
            .note => |x| v.note_at = x,
            .mail => |id| {
                if (v.shownAt(id) != null) {
                    try v.out.append(v.a(), .{ .ack = id });
                } else if (holds(v.withdrawn.items, id) != null) {
                    try v.out.append(v.a(), .{ .ack = id });
                } else if (holds(v.pending.items, id) == null) try v.pending.append(v.a(), id);
            },
            .recall => |id| {
                var r = peermail.Recalled{ .id = id };
                if (holds(v.pending.items, id)) |i| {
                    _ = v.pending.orderedRemove(i);
                    try v.withdrawn.append(v.a(), id);
                    r.outcome = .retracted;
                } else if (v.shownAt(id)) |at| {
                    r.outcome = .already_read;
                    r.ago_ms = w.now - at;
                } else {
                    try v.withdrawn.append(v.a(), id);
                    r.outcome = .retracted;
                }
                try v.out.append(v.a(), .{ .recalled = r });
            },
        }
        return true;
    }

    /// Carry one of its frames to the daemon. @return whether one was there.
    fn deliverAnswers(v: *Server) bool {
        if (v.conn == 0 or v.out.items.len == 0) return false;
        const s = &v.side.store;
        switch (v.out.orderedRemove(0)) {
            .ack => |id| _ = s.ack(v.conn, &.{id}, v.side.w.now),
            .recalled => |r| s.recalled(v.conn, r, v.side.w.now),
        }
        return true;
    }

    /// Its session's next turn begins: it is given all that waits.
    fn turn(v: *Server) !void {
        const w = v.side.w;
        for (v.pending.items) |id| {
            w.fact(id).shown = true;
            try v.shown.append(v.a(), .{ .id = id, .at = w.now });
            if (v.conn != 0) try v.out.append(v.a(), .{ .ack = id }) else try v.unsent.append(v.a(), id);
        }
        v.pending.clearRetainingCapacity();
        if (v.conn == 0) v.noteShown();
        try w.check();
    }

    fn send(v: *Server, to: []const u8, text: []const u8) ![]const u8 {
        var idb: [peermail.ID_LEN]u8 = undefined;
        const r = try v.side.store.send(v.conn, .{ .to = to, .text = text }, v.side.w.now, &idb);
        if (r.outcome == .refused) return error.Refused;
        const id = try v.a().dupe(u8, r.id);
        _ = v.side.w.fact(id);
        return id;
    }
};

fn expectOutcome(want: Outcome, why: ?Reason, got: peermail.RetractResult) !void {
    errdefer std.debug.print("got {s} {s}\n", .{ @tagName(got.outcome), if (got.reason) |r| @tagName(r) else "-" });
    try t.expectEqual(want, got.outcome);
    try t.expectEqual(why, got.reason);
}

test "mail that waits for a closed session is taken back for good, also after a restart" {
    var w = World.init();
    defer w.deinit();
    const s = try w.side(false);
    const from = try s.up("p-a");
    const gone = try s.up("p-b");
    gone.end();
    const id = try from.send("p-b", "one");
    const other = try from.send("p-b", "two");
    try expectOutcome(.retracted, null, (try s.ask(from.conn, id)).?);
    // Asked again, and by the user: the same answer.
    try expectOutcome(.retracted, null, (try s.ask(USER, id)).?);
    try s.restart();
    try expectOutcome(.retracted, null, try s.takeBack(id));
    const next = try s.up("p-b");
    try w.settle();
    try t.expectEqual(@as(usize, 1), next.pending.items.len);
    try t.expectEqualStrings(other, next.pending.items[0]);
    try next.turn();
    try w.settle();
    w.now += 240_000;
    const read = try s.takeBack(other);
    try expectOutcome(.already_read, null, read);
    try t.expectEqual(@as(i64, 240_000), read.ago_ms);
    try s.restart();
    try t.expectEqual(@as(i64, 240_000), (try s.takeBack(other)).ago_ms);
    // What it never sent, or another session did, is not known to it.
    try from.dial();
    try next.dial();
    try expectOutcome(.unknown_id, null, (try s.ask(from.conn, "m-00000000")).?);
    try expectOutcome(.unknown_id, null, (try s.ask(next.conn, id)).?);
}

test "mail a server holds is given back by it; whichever comes first counts, the turn or the recall" {
    var w = World.init();
    defer w.deinit();
    const s = try w.side(false);
    const from = try s.up("p-a");
    const to = try s.up("p-b");
    // 1. The recall first.
    const held = try from.send("p-b", "held");
    try w.settle();
    try t.expect(try s.ask(from.conn, held) == null);
    try w.settle();
    try expectOutcome(.retracted, null, w.answer(from.conn).?);
    try to.turn();
    try t.expectEqual(@as(usize, 0), to.shown.items.len);
    // 2. The turn begins while the recall is on its way.
    const crossed = try from.send("p-b", "crossed");
    try w.settle();
    try t.expect(try s.ask(from.conn, crossed) == null);
    try to.turn();
    w.now += 1_000;
    try w.settle();
    try expectOutcome(.already_read, null, w.answer(from.conn).?);
    // 3. The recall overtakes nothing: mail on its way is taken by the server first.
    const under_way = try from.send("p-b", "under way");
    try t.expect(try s.ask(from.conn, under_way) == null);
    try w.settle();
    try expectOutcome(.retracted, null, w.answer(from.conn).?);
    // 4. The server is gone and its session's next one gets none of them.
    to.end();
    const next = try s.up("p-b");
    try w.settle();
    try t.expectEqual(@as(usize, 0), next.pending.items.len);
    // 5. Two who ask about one message are both answered.
    const twice = try from.send("p-b", "twice");
    try t.expect(try s.ask(from.conn, twice) == null);
    try t.expect(try s.ask(USER, twice) == null);
    try w.settle();
    try expectOutcome(.retracted, null, w.answer(from.conn).?);
    try expectOutcome(.retracted, null, w.answer(USER).?);
}

test "a server that does not answer, or lost its daemon: not confirmed, held back, and settled once it is back" {
    var w = World.init();
    defer w.deinit();
    const s = try w.side(false);
    const from = try s.up("p-a");
    const to = try s.up("p-b");
    // 1. It is busy: the answer comes late, and counts then.
    const busy = try from.send("p-b", "busy");
    try t.expect(try s.ask(USER, busy) == null);
    w.now += peerretract.SERVER_MS;
    s.store.tick(w.now);
    const late = w.answer(USER).?;
    try expectOutcome(.not_confirmed, .no_answer, late);
    try t.expect(late.kept);
    try w.settle();
    try expectOutcome(.retracted, null, (try s.ask(USER, busy)).?);
    // 2. The daemon starts again, and it is not back yet.
    const away = try from.send("p-b", "away");
    const read = try from.send("p-b", "read");
    try w.settle();
    try s.restart();
    try expectOutcome(.not_confirmed, .server_away, try s.takeBack(away));
    // The wish outlives another start, and nobody has to ask again.
    try s.restart();
    try to.dial();
    try w.settle();
    try t.expectEqual(@as(usize, 1), to.pending.items.len);
    try to.turn();
    try expectOutcome(.retracted, null, (try s.ask(USER, away)).?);
    try w.settle();
    try expectOutcome(.already_read, null, (try s.ask(USER, read)).?);
}

test "a server that ended: what it noted that it showed counts, the rest was not shown" {
    var w = World.init();
    defer w.deinit();
    const s = try w.side(false);
    const from = try s.up("p-a");
    const to = try s.up("p-b");
    const unread = try from.send("p-b", "unread");
    try w.settle();
    // 1. It ends with its daemon there.
    to.end();
    try expectOutcome(.retracted, null, (try s.ask(from.conn, unread)).?);
    // 2. It shows one while no daemon runs, and ends before one is back.
    const second = try s.up("p-b");
    const shown = try from.send("p-b", "shown");
    try w.settle();
    try s.restart();
    try second.turn();
    w.now += 60_000;
    try from.dial();
    const late = try from.send("p-b", "never shown");
    second.end();
    const r = try s.takeBack(shown);
    try expectOutcome(.already_read, null, r);
    try t.expectEqual(@as(i64, 60_000), r.ago_ms);
    try expectOutcome(.retracted, null, try s.takeBack(late));
    // 3. The same, but it is asked for while that server still runs: its end
    //    settles it, in the time the answer waits.
    const third = try s.up("p-b");
    const last = try from.send("p-b", "last");
    try w.settle();
    try s.restart();
    try from.dial();
    try t.expect(try s.ask(USER, last) == null);
    third.end();
    try w.pass(1_000);
    try expectOutcome(.retracted, null, w.answer(USER).?);
    // 4. The next server is given what the last one noted, as it always was:
    //    the note is for the answer alone.
    const fourth = try s.up("p-b");
    const noted = try from.send("p-b", "noted");
    try w.settle();
    try s.restart();
    try fourth.turn();
    fourth.end();
    const fifth = try s.up("p-b");
    try w.settle();
    try t.expectEqual(@as(usize, 1), fifth.pending.items.len);
    try expectOutcome(.already_read, null, try s.takeBack(noted));
}

/// A hub with one member, linked, and a session on each.
const Pair = struct {
    w: *World,
    hub: *Side,
    mem: *Side,
    /// On the member, writes to `to` on the hub as `hub/p-b`.
    from: *Server,
    to: *Server,

    fn init(w: *World) !Pair {
        const hub = try w.side(true);
        const mem = try w.side(false);
        try w.link(hub, mem);
        const p = Pair{ .w = w, .hub = hub, .mem = mem, .from = try mem.up("p-a"), .to = try hub.up("p-b") };
        try w.settle();
        return p;
    }
};

test "mail for another computer is taken back here, there, or said to have been read" {
    var w = World.init();
    defer w.deinit();
    const p = try Pair.init(&w);
    // 1. It waits with the server over there.
    const there = try p.from.send("hub/p-b", "there");
    try w.settle();
    try t.expectEqual(@as(usize, 1), p.to.pending.items.len);
    try expectOutcome(.retracted, null, try p.mem.takeBack(there));
    try p.to.turn();
    // 2. It was read: this side heard so by itself, and knows how long ago.
    const read = try p.from.send("hub/p-b", "read");
    try w.settle();
    try p.to.turn();
    try w.settle();
    w.now += 65_000;
    const r = (try p.mem.ask(p.from.conn, read)).?;
    try expectOutcome(.already_read, null, r);
    try t.expectEqual(@as(i64, 65_000), r.ago_ms);
    // 3. That computer is not linked: it never left.
    w.cut(p.hub);
    const here = try p.from.send("hub/p-b", "here");
    try expectOutcome(.retracted, null, (try p.mem.ask(p.from.conn, here)).?);
    // 4. The other way: the hub's own mail to the member.
    try w.link(p.hub, p.mem);
    const back = try p.to.send("box/p-a", "back");
    try w.settle();
    try t.expectEqual(@as(usize, 1), p.from.pending.items.len);
    try expectOutcome(.retracted, null, try p.hub.takeBack(back));
    // 5. Its session is closed over there.
    p.to.end();
    const closed = try p.from.send("hub/p-b", "closed");
    try w.settle();
    try expectOutcome(.retracted, null, try p.mem.takeBack(closed));
    const next = try p.hub.up("p-b");
    try w.settle();
    try t.expectEqual(@as(usize, 0), next.pending.items.len);
}

test "a link that is down: not confirmed, and carried out when it is back, before anybody reads it" {
    var w = World.init();
    defer w.deinit();
    const p = try Pair.init(&w);
    const id = try p.from.send("hub/p-b", "one");
    try w.settle();
    w.cut(p.hub);
    const down = (try p.mem.ask(USER, id)).?;
    try expectOutcome(.not_confirmed, .link_down, down);
    try t.expect(down.kept);
    // The wish is on disk: both daemons start again meanwhile.
    try p.mem.restart();
    try p.hub.restart();
    try p.to.dial();
    try w.settle();
    try t.expectEqual(@as(usize, 1), p.to.pending.items.len);
    try w.link(p.hub, p.mem);
    try w.settle();
    try t.expectEqual(@as(usize, 0), p.to.pending.items.len);
    try expectOutcome(.retracted, null, (try p.mem.ask(USER, id)).?);
    // The link drops while the question is on its way.
    try p.from.dial();
    const lost = try p.from.send("hub/p-b", "two");
    try w.settle();
    try t.expect(try p.mem.ask(USER, lost) == null);
    w.cut(p.hub);
    try expectOutcome(.not_confirmed, .link_down, w.answer(USER).?);
    try p.to.turn();
    try w.link(p.hub, p.mem);
    try w.settle();
    try expectOutcome(.already_read, null, (try p.mem.ask(USER, lost)).?);
    // The mail itself was on its way when the link dropped: it never goes
    // there again, but nobody can say that it did not arrive.
    const under_way = try p.from.send("hub/p-b", "three");
    w.cut(p.hub);
    try expectOutcome(.not_confirmed, .link_down, (try p.mem.ask(USER, under_way)).?);
    try w.link(p.hub, p.mem);
    try w.settle();
    try t.expectEqual(@as(usize, 0), p.to.pending.items.len);
    try expectOutcome(.not_confirmed, .no_record, try p.mem.takeBack(under_way));
}

test "an older daemon over the link is asked nothing, and an older server neither" {
    var w = World.init();
    defer w.deinit();
    w.retracts = false;
    const p = try Pair.init(&w);
    const id = try p.from.send("hub/p-b", "one");
    try w.settle();
    try expectOutcome(.not_confirmed, .older_daemon, (try p.mem.ask(USER, id)).?);
    // Nothing of it went over the link, nor does it when the mail is read.
    try t.expectEqual(@as(usize, 0), p.mem.relays.items.len);
    try p.to.turn();
    while (p.to.deliverAnswers()) {}
    try t.expectEqual(@as(usize, 0), p.hub.relays.items.len);

    const old = try p.mem.server("p-old");
    old.recalls = false;
    try old.dial();
    const held = try p.from.send("p-old", "two");
    try w.settle();
    try expectOutcome(.not_confirmed, .older_server, (try p.mem.ask(USER, held)).?);
    try t.expectEqual(@as(usize, 0), old.in.items.len);
    try old.turn();
    try w.settle();
    try expectOutcome(.already_read, null, (try p.mem.ask(USER, held)).?);
    // One that ends may have shown what it held while no daemon ran.
    const more = try p.from.send("p-old", "three");
    try w.settle();
    old.end();
    try expectOutcome(.not_confirmed, .no_record, (try p.mem.ask(USER, more)).?);
    // It is held back all the same, from an older one too.
    const next = try p.mem.server("p-old");
    next.recalls = false;
    try next.dial();
    try w.settle();
    try t.expectEqual(@as(usize, 0), next.pending.items.len);
}

test "a recipient that goes on at another address takes the message along, and what was asked back too" {
    var w = World.init();
    defer w.deinit();
    const s = try w.side(false);
    const from = try s.up("p-a");
    const to = try s.up("p-b");
    try s.store.offerNames("p-b", .{ .title = "Zenit" }, w.now);
    const one = try from.send("zenit", "one");
    const two = try from.send("zenit", "two");
    const three = try from.send("zenit", "three");
    try w.settle();
    // Its server is away and one of them is asked back meanwhile.
    try s.restart();
    try from.dial();
    try expectOutcome(.not_confirmed, .server_away, try s.takeBack(two));
    to.end();
    // The session goes on in another pane.
    const next = try s.server("p-c");
    try next.dial();
    try s.store.offerNames("p-c", .{ .title = "Zenit" }, w.now);
    try w.settle();
    try t.expect(!s.store.knows("p-b"));
    try t.expectEqual(@as(usize, 2), next.pending.items.len);
    try expectOutcome(.retracted, null, (try s.ask(from.conn, two)).?);
    const r = try s.takeBack(one);
    try expectOutcome(.retracted, null, r);
    try t.expectEqualStrings("p-c", r.to);
    try next.turn();
    try w.settle();
    try expectOutcome(.already_read, null, (try s.ask(from.conn, three)).?);
}

test "a session that got another address takes back what it sent before" {
    var w = World.init();
    defer w.deinit();
    const s = try w.side(false);
    _ = try s.up("p-b");
    const first = try s.up("n-one");
    // The name is taken: it sends as a stand-in, until the holder leaves.
    const second = try s.up("n-one");
    try t.expect(!std.mem.eql(u8, second.address, "n-one"));
    const id = try second.send("p-b", "one");
    try w.settle();
    first.end();
    try t.expectEqualStrings("n-one", s.store.addressOf(second.conn).?);
    try t.expect(try s.ask(second.conn, id) == null);
    try w.settle();
    try expectOutcome(.retracted, null, w.answer(second.conn).?);
}

test "a recipient without a durable mailbox: only its own server can speak for what it had" {
    var w = World.init();
    defer w.deinit();
    const s = try w.side(false);
    const from = try s.up("p-a");
    const to = try s.server("");
    to.durable = false;
    try to.dial();
    const one = try from.send(to.address, "one");
    const two = try from.send(to.address, "two");
    const three = try from.send(to.address, "three");
    try w.settle();
    try expectOutcome(.retracted, null, try s.takeBack(one));
    // Its connection drops, and its mailbox with it. It runs on and gives
    // its session what it has, from another address.
    to.lose();
    try expectOutcome(.not_confirmed, .server_away, try s.takeBack(two));
    to.address = "";
    try to.dial();
    try w.settle();
    try expectOutcome(.retracted, null, (try s.ask(from.conn, two)).?);
    try to.turn();
    try w.settle();
    try expectOutcome(.already_read, null, (try s.ask(from.conn, three)).?);
    // It ends with one unread.
    const four = try from.send(to.address, "four");
    try w.settle();
    to.end();
    try expectOutcome(.retracted, null, (try s.ask(from.conn, four)).?);
}

test "two servers that had the same mail: neither speaks for the other" {
    var w = World.init();
    defer w.deinit();
    const s = try w.side(false);
    const from = try s.up("p-a");
    const one = try s.up("p-b");
    const id = try from.send("p-b", "one");
    try w.settle();
    try s.restart();
    // Another server in the same pane is faster than the one that has it.
    const other = try s.up("p-b");
    try w.settle();
    try t.expectEqual(@as(usize, 1), other.pending.items.len);
    try expectOutcome(.not_confirmed, .no_record, try s.takeBack(id));
    try t.expectEqual(@as(usize, 0), other.pending.items.len);
    try one.turn();
}

test "what the disk refused to note is not called taken back" {
    var w = World.init();
    defer w.deinit();
    const s = try w.side(false);
    const from = try s.up("p-a");
    (try s.up("p-b")).end();
    const id = try from.send("p-b", "one");
    // A folder in the ledger's place refuses both ways of writing it.
    var zb: [4096]u8 = undefined;
    const path = try pathz.pathZ(&zb, s.store.ledger.path);
    try t.expectEqual(@as(c_int, 0), c.unlink(path));
    try t.expectEqual(@as(c_int, 0), c.mkdir(path, 0o700));
    try expectOutcome(.not_confirmed, .not_saved, (try s.ask(from.conn, id)).?);
    try t.expectEqual(@as(c_int, 0), c.rmdir(path));
    try expectOutcome(.retracted, null, (try s.ask(from.conn, id)).?);
    try s.restart();
    const next = try s.up("p-b");
    try w.settle();
    try t.expectEqual(@as(usize, 0), next.pending.items.len);
}

test "the list is what waits, where it is, and only the asker's own; a program is matched to its session" {
    var w = World.init();
    defer w.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const p = try Pair.init(&w);
    const s = p.mem;
    const other = try s.up("p-other");
    (try s.up("p-closed")).end();
    _ = try p.from.send("p-closed", "please\n  push the branch");
    w.now += 1;
    _ = try p.from.send("p-other", "held");
    w.now += 1;
    _ = try p.from.send("hub/p-b", "far");
    try w.settle();
    w.cut(p.hub);
    w.now += 1;
    _ = try other.send("hub/p-b", "queued");
    const all = try s.waiting(arena.allocator(), USER);
    try t.expectEqual(@as(usize, 4), all.len);
    const want = [_]struct { at: vocab.WaitsAt, from: []const u8, words: []const u8 }{
        .{ .at = .outbox, .from = "p-other", .words = "queued" },
        .{ .at = .away, .from = "p-a", .words = "far" },
        .{ .at = .server, .from = "p-a", .words = "held" },
        .{ .at = .mailbox, .from = "p-a", .words = "please push the branch" },
    };
    for (want, all) |x, got| {
        try t.expectEqual(x.at, got.at);
        try t.expectEqualStrings(x.from, got.from);
        try t.expectEqualStrings(x.words, got.words);
    }
    try t.expectEqual(@as(usize, 1), (try s.waiting(arena.allocator(), other.conn)).len);
    // What was read, taken back or relayed here is not in it.
    try other.turn();
    try w.settle();
    _ = try s.ask(USER, all[3].id);
    const left = try s.waiting(arena.allocator(), USER);
    try t.expectEqual(@as(usize, 2), left.len);
    try t.expectEqual(@as(usize, 0), (try p.hub.waiting(arena.allocator(), USER)).len);

    // A shell of an assistant's session speaks for that one alone.
    const pid = p.from.pid + 100_000;
    try t.expectEqualStrings("p-a", s.store.sessionOf(&.{ 77, pid, 1 }).?);
    try t.expect(s.store.sessionOf(&.{ 77, 78, 1 }) == null);
    const mine = (try s.store.retract(arena.allocator(), USER, "p-a", .{}, w.now)).reply;
    try t.expectEqual(@as(usize, 1), mine.waiting.len);
    try t.expectEqualStrings("p-a", mine.of);
    const not_mine = (try s.store.retract(arena.allocator(), USER, "p-a", .{ .id = all[0].id }, w.now)).reply;
    try expectOutcome(.unknown_id, null, not_mine.results[0]);
}

test "one message for several: each recipient has its own answer, in one reply" {
    var w = World.init();
    defer w.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const p = try Pair.init(&w);
    const s = p.mem;
    const reads = try s.up("p-reads");
    const holds = try s.up("p-holds");
    (try s.up("p-closed")).end();
    var idb: [peermail.ID_LEN]u8 = undefined;
    const m = try s.store.sendMany(arena.allocator(), p.from.conn, .{ .to_list = &.{ "p-reads", "p-closed", "p-holds", "hub/p-b" }, .text = "all" }, w.now, &idb);
    try w.settle();
    try reads.turn();
    try w.settle();
    try t.expect((try s.store.retract(arena.allocator(), p.from.conn, null, .{ .id = m.id }, w.now)) == .later);
    try w.settle();
    try t.expectEqual(@as(usize, 1), w.answers.items.len);
    const got = w.answers.items[0].results;
    try t.expectEqual(@as(usize, 4), got.len);
    for (got) |x| try expectOutcome(if (std.mem.eql(u8, x.to, "p-reads")) .already_read else .retracted, null, x);
    try t.expectEqual(@as(usize, 0), holds.pending.items.len + p.to.pending.items.len);
}

test "after it was taken back the same text goes out again, and nobody hears that it was not read" {
    var w = World.init();
    defer w.deinit();
    const s = try w.side(false);
    const from = try s.up("p-a");
    (try s.up("p-b")).end();
    const id = try from.send("p-b", "one");
    try t.expectEqualStrings(id, try from.send("p-b", "one"));
    _ = try s.ask(from.conn, id);
    const again = try from.send("p-b", "one");
    try t.expect(!std.mem.eql(u8, id, again));
    // Its time is up while its sender is away: the notice waits for that one.
    try w.pass(5 * HOUR);
    from.end();
    try w.pass(1 * HOUR);
    const events = struct {
        fn of(store: *Store) usize {
            for (store.boxes.items) |b| if (std.mem.eql(u8, b.address, "p-a")) return b.items.items.len;
            return 0;
        }
    };
    try t.expectEqual(@as(usize, 1), events.of(&s.store));
    try expectOutcome(.retracted, null, (try s.ask(USER, again)).?);
    try t.expectEqual(@as(usize, 0), events.of(&s.store));
    // One that was dropped for good was not read either.
    const back = try s.up("p-a");
    const old = try back.send("p-b", "two");
    try w.pass(6 * HOUR);
    try w.pass(peermail.LATE_KEEP_MS);
    try t.expect(s.entry(old).state == .gone);
    try expectOutcome(.retracted, null, (try s.ask(USER, old)).?);
}

test "a message asked back wakes nobody, and its sender is not told that it was not read" {
    var w = World.init();
    defer w.deinit();
    const s = try w.side(false);
    const from = try s.up("p-a");
    const to = try s.up("p-b");
    const id = try from.send("p-b", "one");
    try w.settle();
    try s.restart();
    try from.dial();
    try expectOutcome(.not_confirmed, .server_away, try s.takeBack(id));
    try w.pass(6 * HOUR);
    try t.expectEqual(@as(usize, 0), from.events);
    try t.expect(!s.entry(id).state.ended());
    try to.dial();
    try w.settle();
    try t.expectEqual(@as(usize, 0), to.pending.items.len);
    try t.expect(s.entry(id).state == .gone);
}

test "a note of what was shown that a daemon died over, and one that nobody can read" {
    var w = World.init();
    defer w.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try w.side(false);
    const from = try s.up("p-a");
    const note = try std.fmt.allocPrintSentinel(a, "{s}/p-b" ++ peermail.SHOWN_EXT, .{s.dir.path()}, 0);
    const taken = try std.fmt.allocPrintSentinel(a, "{s}~", .{note}, 0);
    // 1. The daemon died with the note moved aside, and unread.
    const one = try s.up("p-b");
    const shown = try from.send("p-b", "shown");
    try w.settle();
    s.stop();
    try one.turn();
    one.end();
    try t.expectEqual(@as(c_int, 0), c.rename(note, taken));
    try s.start();
    try expectOutcome(.already_read, null, (try s.ask(USER, shown)).?);
    // 2. The disk gives nothing of it: whoever had the message may have shown
    //    it, whoever has it next.
    const two = try s.up("p-b");
    try from.dial();
    const maybe = try from.send("p-b", "maybe shown");
    const next = try from.send("p-b", "maybe shown, and shown again");
    try w.settle();
    two.end();
    try t.expectEqual(@as(c_int, 0), c.mkdir(note, 0o700));
    try expectOutcome(.not_confirmed, .server_away, try s.takeBack(maybe));
    const three = try s.up("p-b");
    try w.settle();
    try t.expectEqual(@as(usize, 1), three.pending.items.len);
    try expectOutcome(.not_confirmed, .no_record, try s.takeBack(next));
    try t.expectEqual(@as(usize, 0), three.pending.items.len);
    try t.expectEqual(@as(c_int, 0), c.rmdir(taken));
}

test "a daemon that dies between noting that a message is over and rewriting its mailbox" {
    var w = World.init();
    defer w.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try w.side(false);
    const from = try s.up("p-a");
    (try s.up("p-b")).end();
    const id = try from.send("p-b", "one");
    const file = try std.fmt.allocPrint(a, "{s}/p-b" ++ peermail.FILE_EXT, .{s.dir.path()});
    const before = try readfile.cappedAlloc(a, file, 4096);
    try expectOutcome(.retracted, null, (try s.ask(USER, id)).?);
    s.stop();
    try atomicwrite.writeFileExact(file, before, 0o600);
    try s.start();
    const next = try s.up("p-b");
    try w.settle();
    try t.expectEqual(@as(usize, 0), next.pending.items.len);
    try expectOutcome(.retracted, null, (try s.ask(USER, id)).?);
    // One that ended for another reason is still there, and is delivered.
    next.end();
    try from.dial();
    const other = try from.send("p-b", "two");
    try t.expect(s.store.ledger.end(s.entry(other), .gone, w.now));
    try s.restart();
    const last = try s.up("p-b");
    try w.settle();
    try t.expectEqual(@as(usize, 1), last.pending.items.len);
    try last.turn();
    try w.settle();
    try expectOutcome(.already_read, null, (try s.ask(USER, other)).?);
}

test "a message that expired over there and came in again is asked for there, not taken for gone" {
    var w = World.init();
    defer w.deinit();
    const p = try Pair.init(&w);
    p.to.end();
    const id = try p.from.send("hub/p-b", "one");
    try w.settle();
    try w.pass(6 * HOUR);
    try w.pass(peermail.LATE_KEEP_MS);
    try t.expect(p.mem.entry(id).state == .gone);
    try p.hub.restart();
    try w.link(p.hub, p.mem);
    try p.hub.store.relayIn(p.hub.link, .{ .kind = .mail, .id = id, .from = .{ .address = "p-a", .host = "box" }, .to = "hub/p-b", .text = "one" }, w.now);
    try expectOutcome(.not_confirmed, .no_record, try p.mem.takeBack(id));
    const next = try p.hub.up("p-b");
    try w.settle();
    try t.expectEqual(@as(usize, 0), next.pending.items.len);
}

test "what an older daemon did in between is not known, and not called taken back" {
    var w = World.init();
    defer w.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const s = try w.side(false);
    const from = try s.up("p-a");
    (try s.up("p-b")).end();
    const id = try from.send("p-b", "one");
    s.stop();
    // It gave the message out, and rewrote the mailbox as its server acked it.
    try atomicwrite.writeFileExact(try std.fmt.allocPrint(arena.allocator(), "{s}/p-b" ++ peermail.FILE_EXT, .{s.dir.path()}), "", 0o600);
    try s.start();
    try expectOutcome(.not_confirmed, .no_record, (try s.ask(USER, id)).?);
    try t.expectEqual(@as(usize, 0), (try s.waiting(arena.allocator(), USER)).len);
}

/// Everything that can happen, in an order `seed` picks; `World.check` after
/// each step. At the end all computers and servers are up again and every
/// message is asked for once more: then there is a plain answer for each.
fn anyOrder(seed: u64) !void {
    var w = World.init();
    defer w.deinit();
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    const p = try Pair.init(&w);
    const sides = [_]*Side{ p.hub, p.mem };
    const names = [2][]const []const u8{ &.{ "p-b", "p-c" }, &.{ "p-a", "p-d" } };
    _ = try p.hub.up("p-c");
    _ = try p.mem.up("p-d");
    var sent: std.ArrayList(struct { id: []const u8, side: *Side }) = .empty;
    for (0..120) |_| {
        const k = r.uintLessThan(usize, 2);
        const s = sides[k];
        const v = s.servers.items[r.uintLessThan(usize, s.servers.items.len)];
        switch (r.uintLessThan(u32, 16)) {
            0, 1, 2 => if (v.conn != 0) {
                const far = r.boolean();
                const to = names[if (far) 1 - k else k][r.uintLessThan(usize, 2)];
                const host: []const u8 = if (!far) "" else if (s.hub) "box/" else "hub/";
                const text = try std.fmt.allocPrint(w.a(), "text {d}", .{sent.items.len});
                if (v.send(try std.fmt.allocPrint(w.a(), "{s}{s}", .{ host, to }), text)) |id| {
                    try sent.append(w.a(), .{ .id = id, .side = s });
                } else |_| {}
            },
            3, 4, 5 => if (sent.items.len > 0) {
                const m = sent.items[r.uintLessThan(usize, sent.items.len)];
                _ = try m.side.ask(USER, m.id);
            },
            6, 7 => _ = try v.receive(),
            8 => _ = v.deliverAnswers(),
            9, 10 => _ = try s.carryRelay(),
            11 => if (v.runs) try v.turn(),
            12 => switch (r.uintLessThan(u32, 4)) {
                0 => {
                    try s.restart();
                    // It is back at once for some of its servers.
                    for (s.servers.items) |x| if (x.runs and r.boolean()) try x.dial();
                },
                1 => if (p.hub.far != null) w.cut(p.hub),
                2 => if (v.runs) {
                    v.end();
                    // Its session goes on, or somebody opens it again later.
                    if (r.boolean()) _ = try s.up(v.address);
                },
                else => if (v.runs and v.conn == 0) try v.dial(),
            },
            13 => if (p.hub.far == null) try w.link(p.hub, p.mem),
            14 => try w.pass(r.uintLessThan(u32, 4_000)),
            else => {
                w.now += 500;
                s.store.sweep(w.now);
                s.store.tick(w.now);
            },
        }
        try w.check();
    }
    // Everything is up again: one server for every session that has none.
    for (sides, names) |s, ns| {
        for (s.servers.items) |v| if (v.runs and v.conn == 0) try v.dial();
        for (ns) |n| if (!s.hasLive(n)) {
            _ = try s.up(n);
        };
    }
    if (p.hub.far == null) try w.link(p.hub, p.mem);
    try w.pass(1_000);
    w.answers.clearRetainingCapacity();
    for (sent.items) |m| {
        const got = try m.side.takeBack(m.id);
        try w.check();
        const shown = w.fact(m.id).shown;
        errdefer std.debug.print("{s} to {s}: {s} {s}, shown {}\n", .{ m.id, got.to, @tagName(got.outcome), if (got.reason) |x| @tagName(x) else "-", shown });
        switch (got.outcome) {
            .retracted => try t.expect(!shown),
            .already_read => try t.expect(shown),
            // Lost on its way over a link that dropped, once it was asked
            // back (it is not sent again), or with two servers at once.
            .not_confirmed => {
                try t.expectEqual(Reason.no_record, got.reason.?);
                try t.expect(!shown and (w.shared or std.mem.indexOfScalar(u8, got.to, '/') != null));
                unsure += 1;
            },
            .unknown_id => return error.TestUnexpectedResult,
        }
        asked_for += 1;
    }
    for (sides) |s| for (s.servers.items) |v| if (v.runs) try v.turn();
    try w.check();
}

var asked_for: usize = 0;
var unsure: usize = 0;

test "in every order of sending, reading, asking back, losing links, servers and daemons, no answer is wrong" {
    asked_for = 0;
    unsure = 0;
    for (0..400) |seed| anyOrder(seed) catch |e| {
        std.debug.print("seed {d}\n", .{seed});
        return e;
    };
    // The runs do send, and an unsure end is the rare one.
    try t.expect(asked_for > 4_000 and unsure * 10 < asked_for);
}

// ------------------------------------------- what nobody asked back

/// The bytes of a mailbox in the mail directory of `s`; "" = there is none.
fn mailbox(s: *Side, name: []const u8) []const u8 {
    const path = std.fmt.allocPrint(s.w.a(), "{s}/{s}" ++ peermail.FILE_EXT, .{ s.dir.path(), name }) catch unreachable;
    return readfile.cappedAlloc(s.w.a(), path, 1 << 24) catch "";
}

/// The next relay reaches the daemon of `f`, which is killed when the ledger
/// had it and no mailbox yet. `names` are the mailboxes that may change.
fn killedTaking(f: *Side, names: []const []const u8) !void {
    const w = f.w;
    const before = try w.a().alloc([]const u8, names.len);
    for (names, before) |n, *b| b.* = mailbox(f, n);
    try t.expect(try f.far.?.carryRelay());
    // Nothing that it said after that went out.
    f.relays.clearRetainingCapacity();
    for (f.servers.items) |v| v.in.clearRetainingCapacity();
    for (names, before) |n, b| if (!std.mem.eql(u8, b, mailbox(f, n))) {
        try atomicwrite.writeFileExact(try std.fmt.allocPrint(w.a(), "{s}/{s}" ++ peermail.FILE_EXT, .{ f.dir.path(), n }), b, 0o600);
    };
    try f.restart();
}

test "a daemon killed between the ledger and the mailbox takes the message again" {
    var w = World.init();
    defer w.deinit();
    const p = try Pair.init(&w);
    p.to.end();
    const id = try p.from.send("hub/p-b", "nobody takes this back");
    try killedTaking(p.hub, &.{"p-b"});
    try w.link(p.hub, p.mem);
    try w.settle();
    const next = try p.hub.up("p-b");
    try w.settle();
    try t.expectEqual(@as(usize, 1), next.pending.items.len);
    try t.expectEqual(peerledger.Had.unclear, p.hub.entry(id).had);
}

test "whatever the ledger says of a message, one that nobody asked back is delivered, also after a restart" {
    const Case = struct { state: peerledger.State, had: peerledger.Had, to: []const u8 = "p-b" };
    for ([_]?Case{
        null,
        .{ .state = .waiting, .had = .nobody },
        .{ .state = .waiting, .had = .one },
        .{ .state = .waiting, .had = .unclear, .to = "p-c" },
        .{ .state = .outbound, .had = .one, .to = "box/p-z" },
        .{ .state = .gone, .had = .nobody },
        .{ .state = .gone, .had = .unclear },
        .{ .state = .read, .had = .one },
    }) |case| {
        var w = World.init();
        defer w.deinit();
        const p = try Pair.init(&w);
        const s = p.hub;
        p.to.end();
        const id = "m-aaaaaaaa";
        const mail = peermail.Relay{ .kind = .mail, .id = id, .from = .{ .address = "p-a", .host = "box" }, .to = "hub/p-b", .text = "hello" };
        if (case) |x| _ = try s.store.ledger.add(.{ .id = id, .from = "box/p-a", .asked = "hub/p-b", .to = x.to, .state = x.state, .had = x.had, .sent_ms = w.now, .pid = 5 });
        try s.store.relayIn(s.link, mail, w.now);
        for (0..2) |_| {
            try s.restart();
            const next = try s.up("p-b");
            try w.settle();
            try t.expectEqual(@as(usize, 1), next.pending.items.len);
            next.end();
        }
        // Asked back it goes, whatever was thought of it, and it is not taken
        // again when a link brings it once more.
        try w.link(s, p.mem);
        try s.store.relayIn(s.link, .{ .kind = .retract, .id = id, .to = "hub/p-b" }, w.now);
        try s.restart();
        try w.link(s, p.mem);
        try s.store.relayIn(s.link, mail, w.now);
        const next = try s.up("p-b");
        try w.settle();
        try t.expectEqual(@as(usize, 0), next.pending.items.len);
    }
}

test "a session that moves to another computer and back keeps its unread mail" {
    var w = World.init();
    defer w.deinit();
    const p = try Pair.init(&w);
    const home = try p.mem.up("p-z");
    try p.mem.store.offerNames("p-z", .{ .title = "zenit" }, w.now);
    try w.pass(1_000);
    home.end();
    for (0..4) |_| try w.pass(1_000);
    const id = try p.from.send("p-z", "nobody takes this back");
    // It is opened on the hub, which is given the mail, and closed there
    // before its next turn.
    const there = try p.hub.up("p-y");
    try p.hub.store.offerNames("p-y", .{ .title = "zenit" }, w.now);
    for (0..4) |_| try w.pass(1_000);
    try t.expectEqual(@as(usize, 1), there.pending.items.len);
    there.end();
    for (0..4) |_| try w.pass(1_000);
    const again = try p.mem.up("p-z");
    try p.mem.store.offerNames("p-z", .{ .title = "zenit" }, w.now);
    for (0..6) |_| try w.pass(1_000);
    try t.expectEqual(@as(usize, 1), again.pending.items.len);
    // Who had it over there is not known here.
    try expectOutcome(.not_confirmed, .no_record, try p.mem.takeBack(id));
    try t.expectEqual(@as(usize, 0), again.pending.items.len);
}

test "what was asked back is given out at no later time, however long its session stays away" {
    var w = World.init();
    defer w.deinit();
    const s = try w.side(false);
    const from = try s.up("p-a");
    const old = try s.server("p-old");
    old.recalls = false;
    try old.dial();
    const id = try from.send("p-old", "a mistake");
    old.end();
    try expectOutcome(.not_confirmed, .no_record, (try s.ask(from.conn, id)).?);
    for (0..23 * 4) |_| try w.pass(6 * HOUR);
    try t.expectEqual(@as(usize, 0), s.store.ledger.len());
    const next = try s.up("p-old");
    try w.settle();
    try t.expectEqual(@as(usize, 0), next.pending.items.len);
}

test "what another computer has to give back is not forgotten, however much mail passes and however long it is away" {
    var w = World.init();
    defer w.deinit();
    const p = try Pair.init(&w);
    p.to.lose();
    const id = try p.from.send("hub/p-b", "a mistake");
    try w.settle();
    w.cut(p.hub);
    try expectOutcome(.not_confirmed, .link_down, (try p.mem.ask(p.from.conn, id)).?);
    for (0..peerledger.MAX) |i| _ = try p.mem.store.ledger.add(.{ .id = try std.fmt.allocPrint(w.a(), "n-{d}", .{i}), .from = "p-a", .asked = "p-q", .to = "p-q", .sent_ms = w.now, .state = .read, .at_ms = w.now, .had = .one });
    p.mem.store.ledger.prune(w.now + 40 * 24 * HOUR);
    try t.expectEqual(@as(usize, 1), p.mem.store.ledger.len());
    try w.link(p.hub, p.mem);
    try w.settle();
    try p.to.dial();
    try w.settle();
    try t.expectEqual(@as(usize, 0), p.to.pending.items.len);
    try expectOutcome(.retracted, null, try p.mem.takeBack(id));
}

test "the same text sent again after a retraction that was not confirmed arrives" {
    var w = World.init();
    defer w.deinit();
    const p = try Pair.init(&w);
    const id = try p.from.send("hub/p-b", "run the tests");
    try w.settle();
    w.cut(p.hub);
    try expectOutcome(.not_confirmed, .link_down, (try p.mem.ask(p.from.conn, id)).?);
    w.now += 5_000;
    const again = try p.from.send("hub/p-b", "run the tests");
    try t.expect(!std.mem.eql(u8, id, again));
    try w.link(p.hub, p.mem);
    try w.settle();
    try p.to.turn();
    try t.expectEqual(@as(usize, 1), p.to.shown.items.len);
    try t.expectEqualStrings(again, p.to.shown.items[0].id);
}

test "mail from before the ledger waits in its mailbox, and nobody can say who was given it" {
    var w = World.init();
    defer w.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const s = try w.side(false);
    const from = try s.up("p-a");
    (try s.up("p-b")).end();
    const id = try from.send("p-b", "one");
    s.stop();
    var zb: [4096]u8 = undefined;
    try t.expectEqual(@as(c_int, 0), c.unlink(try pathz.pathZ(&zb, try std.fmt.allocPrint(arena.allocator(), "{s}/" ++ peerledger.FILE_NAME, .{s.dir.path()}))));
    try s.start();
    const list = try s.waiting(arena.allocator(), USER);
    try t.expectEqual(@as(usize, 1), list.len);
    try t.expectEqual(vocab.WaitsAt.mailbox, list[0].at);
    try expectOutcome(.not_confirmed, .no_record, (try s.ask(USER, id)).?);
    const next = try s.up("p-b");
    try w.settle();
    try t.expectEqual(@as(usize, 0), next.pending.items.len);
}

/// Two links of one hub, whose relays the test carries itself.
const Hub = struct {
    got: std.ArrayList(peermail.Relay) = .empty,
    arena: std.heap.ArenaAllocator,

    fn emit(ctx: *anyopaque, _: u32, out: peermail.Out) bool {
        const h: *Hub = @ptrCast(@alignCast(ctx));
        if (out != .relay or out.relay.kind == .presence) return true;
        const a = h.arena.allocator();
        const json = std.json.Stringify.valueAlloc(a, out.relay, .{ .emit_null_optional_fields = false }) catch return false;
        h.got.append(a, std.json.parseFromSliceLeaky(peermail.Relay, a, json, .{}) catch return false) catch return false;
        return true;
    }
};

test "mail that a third computer refused is not called queued when its sender's link brings it again" {
    const dir = pathz.TempDir.make("sk-r6") orelse return error.SkipZigTest;
    defer dir.remove();
    var h = Hub{ .arena = .init(t.allocator) };
    defer h.arena.deinit();
    const opts = peermail.Options{ .dir = dir.path(), .host = "hub", .ttl_ms = HOUR, .hub = true, .domains = &.{ "box", "far" }, .emit = .{ .ctx = &h, .func = Hub.emit } };
    const mail = peermail.Relay{ .kind = .mail, .id = "m-aaaaaaaa", .from = .{ .address = "p-a", .host = "box" }, .to = "far/p-x", .text = "hello" };
    {
        var s = try Store.init(t.allocator, opts);
        defer s.deinit();
        s.load(0);
        s.linkUp("box", 1, .{ .slow = true, .retracts = true }, 0, 0);
        s.linkUp("far", 2, .{ .slow = true, .retracts = true }, 0, 0);
        try s.relayIn(1, mail, 10);
        // The sender's link drops; the far computer refuses the message.
        s.connGone(1, 20);
        try s.relayIn(2, .{ .kind = .stored, .id = "m-aaaaaaaa", .of = .message, .to = "p-x", .outcome = .refused, .reason = .mailbox_full }, 30);
    }
    var s = try Store.init(t.allocator, opts);
    defer s.deinit();
    s.load(40);
    s.linkUp("box", 3, .{ .slow = true, .retracts = true }, 50, 50);
    s.linkUp("far", 4, .{ .slow = true, .retracts = true }, 50, 50);
    h.got.clearRetainingCapacity();
    try s.relayIn(3, mail, 60);
    try t.expectEqual(@as(usize, 1), h.got.items.len);
    try t.expectEqual(peermail.RelayKind.mail, h.got.items[0].kind);
}

const Tally = struct {
    plain: usize = 0,
    lost: usize = 0,
    twice: usize = 0,
};

/// Mail among sessions of two computers while others take theirs back.
/// `kills`: daemons die between the ledger and the mailbox. `moves`: a
/// session is closed on one computer and opened on the other.
fn plainMail(seed: u64, kills: bool, moves: bool, tally: *Tally) !void {
    var w = World.init();
    defer w.deinit();
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    const p = try Pair.init(&w);
    const sides = [_]*Side{ p.hub, p.mem };
    const names = [2][]const []const u8{ &.{ "p-b", "p-c", "p-y", "+box" }, &.{ "p-a", "p-d", "p-z", "+" } };
    _ = try p.hub.up("p-c");
    _ = try p.mem.up("p-d");
    if (moves) try open(p, 1);
    var sent: std.ArrayList(struct { id: []const u8, side: *Side, asked: bool = false }) = .empty;
    for (0..120) |_| {
        const k = r.uintLessThan(usize, 2);
        const s = sides[k];
        const v = s.servers.items[r.uintLessThan(usize, s.servers.items.len)];
        switch (r.uintLessThan(u32, if (moves) 17 else 16)) {
            0, 1, 2, 3 => if (v.conn != 0) {
                const far = r.boolean();
                const to = names[if (far) 1 - k else k][r.uintLessThan(usize, 2)];
                const host: []const u8 = if (!far) "" else if (s.hub) "box/" else "hub/";
                const text = try std.fmt.allocPrint(w.a(), "text {d}", .{sent.items.len});
                const target = if (moves and r.uintLessThan(u32, 3) == 0) "zenit" else try std.fmt.allocPrint(w.a(), "{s}{s}", .{ host, to });
                if (v.send(target, text)) |id| try sent.append(w.a(), .{ .id = id, .side = s }) else |_| {}
            },
            4 => if (sent.items.len > 0) {
                const m = &sent.items[r.uintLessThan(usize, sent.items.len)];
                m.asked = true;
                _ = try m.side.ask(USER, m.id);
            },
            5, 6, 7 => _ = try v.receive(),
            8 => _ = v.deliverAnswers(),
            9, 10 => if (s.relays.items.len > 0 and s.far != null) {
                const f = s.far.?;
                const kind = (try std.json.parseFromSliceLeaky(peermail.Relay, w.a(), s.relays.items[0], .{ .ignore_unknown_fields = true })).kind;
                if (kills and kind == .mail and r.uintLessThan(u32, 4) == 0) {
                    try killedTaking(f, names[1 - k]);
                    for (f.servers.items) |x| if (x.runs) try x.dial();
                } else _ = try s.carryRelay();
            },
            11 => if (v.runs) try v.turn(),
            12 => switch (r.uintLessThan(u32, 3)) {
                0 => {
                    try s.restart();
                    for (s.servers.items) |x| if (x.runs and r.boolean()) try x.dial();
                },
                1 => if (p.hub.far != null) w.cut(p.hub),
                else => if (v.runs and v.conn == 0) try v.dial(),
            },
            13 => if (p.hub.far == null) try w.link(p.hub, p.mem),
            14 => try w.pass(r.uintLessThan(u32, 4_000)),
            15 => {
                w.now += 500;
                s.store.sweep(w.now);
                s.store.tick(w.now);
            },
            else => try open(p, k),
        }
        try w.check();
    }
    for (sides) |s| for (s.servers.items) |v| if (v.runs and v.conn == 0) try v.dial();
    if (p.hub.far == null) try w.link(p.hub, p.mem);
    if (moves) try open(p, 1);
    for (0..6) |_| try w.pass(1_000);
    for (sides) |s| for (s.servers.items) |v| if (v.runs) try v.turn();
    try w.pass(1_000);
    for (sent.items) |m| {
        if (m.asked) continue;
        tally.plain += 1;
        var n: usize = 0;
        for (sides) |s| for (s.servers.items) |v| {
            n += @intFromBool(v.shownAt(m.id) != null);
        };
        tally.twice += @intFromBool(n > 1);
        // One for a session that is closed waits for it; one that was refused
        // somewhere is told of, or waits to be.
        for (sides) |s| for (s.store.boxes.items) |b| for (b.items.items) |x| {
            n += @intFromBool(std.mem.eql(u8, x.item.id, m.id));
        };
        if (n > 0 or w.fact(m.id).refused) continue;
        std.debug.print("seed {d}: {s} is lost\n", .{ seed, m.id });
        tally.lost += 1;
    }
}

/// The session `zenit` is closed wherever it is, and opened on computer `k`.
fn open(p: Pair, k: usize) !void {
    for ([_]*Side{ p.hub, p.mem }, [_][]const u8{ "p-y", "p-z" }) |s, name| for (s.servers.items) |v| {
        if (v.runs and std.mem.eql(u8, v.address, name)) v.end();
    };
    const s = if (k == 0) p.hub else p.mem;
    const v = try s.up(if (k == 0) "p-y" else "p-z");
    try s.store.offerNames(v.address, .{ .title = "zenit" }, p.w.now);
}

test "no message is lost that nobody asked back, with retractions beside it, moves, and daemons killed at the worst moment" {
    for ([_]bool{ false, true }) |kills| for ([_]bool{ false, true }) |moves| {
        var tally: Tally = .{};
        for (0..400) |seed| try plainMail(seed, kills, moves, &tally);
        errdefer std.debug.print("kills {}, moves {}: {any}\n", .{ kills, moves, tally });
        try t.expect(tally.plain > 2_500);
        try t.expectEqual(@as(usize, 0), tally.lost);
        if (!moves) try t.expectEqual(@as(usize, 0), tally.twice);
    };
}

/// Everything of `anyOrder`, and sessions that change address, move between
/// the computers, are opened twice, predate recalls, or stay away until their
/// mail expires. Only the promise is checked.
fn chaos(seed: u64) !void {
    var w = World.init();
    defer w.deinit();
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    const p = try Pair.init(&w);
    const sides = [_]*Side{ p.hub, p.mem };
    const names = [2][]const []const u8{ &.{ "p-b", "p-c", "p-e" }, &.{ "p-a", "p-d", "p-f" } };
    var sent: std.ArrayList(struct { id: []const u8, side: *Side }) = .empty;
    for (0..160) |_| {
        const k = r.uintLessThan(usize, 2);
        const s = sides[k];
        const v = s.servers.items[r.uintLessThan(usize, s.servers.items.len)];
        switch (r.uintLessThan(u32, 21)) {
            0, 1, 2 => if (v.conn != 0) {
                const far = r.boolean();
                const to = names[if (far) 1 - k else k][r.uintLessThan(usize, 3)];
                const host: []const u8 = if (!far) "" else if (s.hub) "box/" else "hub/";
                const text = try std.fmt.allocPrint(w.a(), "text {d}", .{sent.items.len});
                const target = if (r.uintLessThan(u32, 4) == 0) "zenit" else try std.fmt.allocPrint(w.a(), "{s}{s}", .{ host, to });
                if (v.send(target, text)) |id| try sent.append(w.a(), .{ .id = id, .side = s }) else |_| {}
            },
            3, 4, 5 => if (sent.items.len > 0) {
                const m = sent.items[r.uintLessThan(usize, sent.items.len)];
                _ = try m.side.ask(if (r.boolean()) USER else v.conn, m.id);
            },
            6, 7 => _ = try v.receive(),
            8 => _ = v.deliverAnswers(),
            9, 10 => _ = try s.carryRelay(),
            11 => if (v.runs) try v.turn(),
            12 => {
                try s.restart();
                for (s.servers.items) |x| if (x.runs and r.boolean()) try x.dial();
            },
            13 => if (p.hub.far != null) w.cut(p.hub) else {
                w.retracts = r.uintLessThan(u32, 4) != 0;
                try w.link(p.hub, p.mem);
            },
            14 => if (v.runs) v.end(),
            15, 16 => {
                const x = try s.server(names[k][r.uintLessThan(usize, 3)]);
                x.recalls = r.uintLessThan(u32, 5) != 0;
                x.durable = r.uintLessThan(u32, 8) != 0;
                x.armed = r.boolean();
                try x.dial();
                if (r.boolean()) try s.store.offerNames(x.address, .{ .title = "zenit" }, w.now);
            },
            17 => if (v.conn != 0 and s.store.addressOf(v.conn) != null) try s.store.offerNames(s.store.addressOf(v.conn).?, .{ .title = "zenit" }, w.now),
            18 => if (v.runs and v.conn == 0) try v.dial(),
            19 => if (r.uintLessThan(u32, 3) == 0) try w.pass(r.uintLessThan(u32, 30 * 3_600_000)) else try w.pass(r.uintLessThan(u32, 4_000)),
            else => {
                w.now += 500;
                s.store.sweep(w.now);
                s.store.tick(w.now);
            },
        }
        try w.check();
    }
    if (p.hub.far == null) try w.link(p.hub, p.mem);
    for (sides) |s| for (s.servers.items) |v| if (v.runs and v.conn == 0) try v.dial();
    try w.pass(9_000);
    for (sent.items) |m| {
        _ = m.side.takeBack(m.id) catch |e| if (e != error.NoAnswer) return e;
        try w.check();
    }
    for (sides) |s| for (s.servers.items) |v| if (v.runs) try v.turn();
    try w.check();
    try w.pass(9_000);
}

test "no false answer with sessions that move, are opened twice, are older or stay away" {
    for (0..300) |seed| chaos(seed) catch |e| {
        std.debug.print("seed {d}\n", .{seed});
        return e;
    };
}

test "shown while no daemon was reached, long after its mailbox let it go: not called retracted" {
    for ([_]bool{ false, true }) |opened_again| {
        var w = World.init();
        defer w.deinit();
        const s = try w.side(false);
        const from = try s.up("p-a");
        const to = try s.up("p-b");
        const id = try from.send("p-b", "one");
        try w.settle();
        // Its server holds it (the session polls) until its mailbox lets it go for good.
        for (0..9) |_| try w.pass(24 * HOUR);
        to.lose();
        try to.turn();
        to.end();
        // Both the list and a session that is opened again read the server's note first.
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        if (opened_again) {
            _ = try s.up("p-b");
            try w.settle();
        } else _ = try s.waiting(arena.allocator(), USER);
        try t.expect(w.fact(id).shown);
        const r = try s.takeBack(id);
        try t.expect(r.outcome != .retracted);
        try w.check();
    }
}
