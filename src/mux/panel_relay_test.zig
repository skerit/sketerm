//! Focused state-machine tests for correlated panel routing.

const std = @import("std");
const dmod = @import("daemon.zig");
const daemon_serve = @import("daemon_serve.zig");
const testdaemon = @import("testdaemon.zig");
const wire = @import("wire.zig");

const t = std.testing;
const a = t.allocator;
const Client = dmod.Client;
const Daemon = dmod.Daemon;
const Session = dmod.Session;
const RPC = wire.PANEL_RPC_VERSION;
const CLOSE = "{\"cmd\":\"panel-close\"}";

/// A worker with one session, and the attachments a test gives it.
const Relay = struct {
    d: *Daemon,
    session: *Session,

    fn init() !Relay {
        const d = try testdaemon.bare(.worker);
        errdefer d.deinit();
        // Only what the relay reads of a session.
        const s = try a.create(Session);
        s.name = @constCast("current-name");
        s.origin_name = @constCast("spawn-name");
        s.origin_id = "20000000000000000000000000000002".*;
        s.controller = null;
        s.exited = false;
        return .{ .d = d, .session = s };
    }

    fn deinit(self: *Relay) void {
        self.d.sessions.clearRetainingCapacity();
        self.d.deinit();
        a.destroy(self.session);
    }

    /// An assistant's panel-only attachment (`.mcp`) or a window (`.gui`).
    fn attach(self: *Relay, id: u32, kind: @FieldType(Client, "kind"), panel_rpc: u8) !*Client {
        const cl = try testdaemon.client(self.d, id);
        cl.attached = self.session;
        cl.kind = kind;
        cl.panel_rpc_support = panel_rpc;
        cl.panel_rpc = panel_rpc;
        cl.native_state_max = wire.NATIVE_STATE_VERSION;
        cl.audio_channels = true;
        cl.panel_only = kind == .mcp;
        cl.read_only = kind == .mcp;
        return cl;
    }

    fn ask(self: *Relay, requester: *Client, id: u64, json: []const u8) !void {
        var call: std.ArrayList(u8) = .empty;
        defer call.deinit(a);
        try wire.appendPanelEnvelope(&call, a, id, json);
        self.d.handlePanelRequest(requester, call.items);
    }

    fn reply(self: *Relay, presenter: *Client, route_id: u64, json: []const u8) !void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        try wire.appendPanelEnvelope(&out, a, route_id, json);
        self.d.handlePanelReply(presenter, out.items);
    }

    fn routes(self: *const Relay) []dmod.PanelRoute {
        return self.d.panel_routes.items;
    }

    /// All that is queued for `cl` goes out.
    fn write(_: *Relay, cl: *Client) void {
        cl.normal_bytes_written += cl.wbuf.items.len;
        cl.wbuf.clearRetainingCapacity();
    }

    fn emptyQueues(self: *Relay) void {
        for (self.d.clients.items) |cl| cl.wbuf.clearRetainingCapacity();
    }
};

const PRE_DELIVERY = [_][]const u8{ "\"failure_class\":\"pre_delivery\"", "\"mutation_may_have_applied\":false", "\"resend_safe\":true" };
const UNCERTAIN = [_][]const u8{ "\"failure_class\":\"uncertain_delivery\"", "\"mutation_may_have_applied\":true", "\"resend_safe\":false" };

/// `requester` was answered under its own call id, with `words` and the
/// words of a delivery class.
fn expectReply(requester: *Client, id: u64, words: []const u8, class: []const []const u8) !void {
    const reply = try wire.decodePanelEnvelope(try testdaemon.answer(requester, .panel_reply));
    try t.expectEqual(id, reply.id);
    try testdaemon.expectWords(words, reply.json);
    for (class) |word| try testdaemon.expectWords(word, reply.json);
}

fn panelRequestIds(cl: *Client, out: []u64) ![]u64 {
    var rest = cl.wbuf.items;
    var count: usize = 0;
    while (try wire.peelFrame(rest)) |peeled| {
        if (peeled.frame.ftype == .panel_request) {
            if (count >= out.len) return error.NoSpaceLeft;
            out[count] = (try wire.decodePanelEnvelope(peeled.frame.payload)).id;
            count += 1;
        }
        rest = rest[peeled.consumed..];
    }
    return out[0..count];
}

test "panel relay selects the earliest panel-capable attachment, isolates caller ids, rejects spoofing, and cleans routes" {
    var r = try Relay.init();
    defer r.deinit();
    const d = r.d;
    // List order is deliberately not age order.
    const newer = try r.attach(20, .gui, RPC);
    const first = try r.attach(30, .mcp, RPC);
    const older = try r.attach(10, .gui, RPC);
    const second = try r.attach(31, .mcp, RPC);
    try t.expect(!Daemon.nativeViewer(first, r.session));
    try t.expect(!Daemon.audioViewer(first, r.session));
    try t.expectEqual(@as(u32, 2), d.viewerCount(r.session));

    try r.ask(first, 7, CLOSE);
    try r.ask(second, 7, CLOSE);
    try t.expectEqual(@as(usize, 2), r.routes().len);
    try t.expectEqual(older, r.routes()[0].presenter);
    try t.expectEqual(older, r.routes()[1].presenter);
    const route_a = r.routes()[0].route_id;
    const route_b = r.routes()[1].route_id;
    try t.expect(route_a != route_b);
    try t.expectEqual(@as(usize, 0), newer.wbuf.items.len);

    try r.reply(newer, route_a, "{\"ok\":\"spoof\"}");
    try t.expectEqual(@as(usize, 2), r.routes().len);
    _ = try testdaemon.answer(newer, .err);

    // Reply in reverse order. Each requester gets its own original id 7.
    try r.reply(older, route_b, "{\"ok\":true,\"tag\":\"b\"}");
    try expectReply(second, 7, "\"tag\":\"b\"", &.{});
    try r.reply(older, route_a, "{\"ok\":true,\"tag\":\"a\"}");
    try expectReply(first, 7, "\"tag\":\"a\"", &.{});
    try t.expectEqual(@as(usize, 0), r.routes().len);

    // A route still queued behind presenter traffic is definitely
    // pre-delivery. Timeout may be retried and must not claim mutation.
    r.emptyQueues();
    try r.ask(first, 7, CLOSE);
    r.routes()[0].deadline_ms = 99;
    d.panelRoutesTick(99);
    try t.expectEqual(@as(usize, 0), older.wbuf.items.len);
    try expectReply(first, 7, "timed out", &PRE_DELIVERY);

    // Once a byte of it went out, each way it can end is uncertain.
    for ([_]enum { timeout, disconnect, session_closed }{ .timeout, .disconnect, .session_closed }) |end| {
        r.emptyQueues();
        try r.ask(first, 7, CLOSE);
        older.normal_bytes_written = r.routes()[0].presenter_stream_start + 1;
        switch (end) {
            .timeout => {
                r.routes()[0].deadline_ms = 100;
                d.panelRoutesTick(100);
            },
            .disconnect => {
                older.dead = true;
                d.panelRoutesTick(0);
                older.dead = false;
            },
            .session_closed => d.panelSessionClosed(r.session),
        }
        try t.expectEqual(@as(usize, 0), r.routes().len);
        try expectReply(first, 7, switch (end) {
            .timeout => "timed out",
            .disconnect => "disconnected",
            .session_closed => "session closed",
        }, &UNCERTAIN);
    }

    // Once the route id is readable, an invalid presenter envelope (no JSON
    // behind the id, or too much) resolves the caller immediately with
    // uncertain-delivery wording. It must not sit in the route table until the
    // generic timeout, nor cost the presenter its panel capability: the next
    // request still reaches it.
    const oversized = try a.alloc(u8, wire.PANEL_ENVELOPE_MAX + 1);
    defer a.free(oversized);
    for ([_][]u8{ oversized[0..wire.PANEL_ENVELOPE_HEADER], oversized }) |body| {
        r.emptyQueues();
        try r.ask(first, 7, CLOSE);
        std.mem.writeInt(u64, body[0..wire.PANEL_ENVELOPE_HEADER], r.routes()[0].route_id, .little);
        older.wbuf.clearRetainingCapacity();
        d.handlePanelReply(older, body);
        try t.expectEqual(@as(usize, 0), r.routes().len);
        try expectReply(first, 7, "delivery is uncertain", if (body.len > wire.PANEL_ENVELOPE_HEADER)
            &.{"oversized"}
        else
            &.{ "NOT resent", "mutation_may_have_applied" });
        try t.expect(!older.dead);
        try t.expectEqual(RPC, older.panel_rpc);
        _ = try testdaemon.answer(older, .err);
    }

    // The daemon does not interpret panel JSON: a body it could never make
    // sense of is relayed to the requester byte for byte, and validating it
    // is the MCP client's job.
    r.emptyQueues();
    try r.ask(first, 8, "{\"cmd\":\"panel-show\"}");
    try r.reply(older, r.routes()[0].route_id, "not json at all");
    try t.expectEqual(@as(usize, 0), r.routes().len);
    const relayed = try wire.decodePanelEnvelope(try testdaemon.answer(first, .panel_reply));
    try t.expectEqualStrings("not json at all", relayed.json);
    try t.expectEqual(@as(u64, 8), relayed.id);
    try t.expectEqual(RPC, older.panel_rpc);

    // A malformed ENVELOPE is the daemon's own business, and it fails the
    // presenter's routes with each route's own delivery class: the replied-to
    // route is proven delivered, the second request is still untouched behind it.
    r.emptyQueues();
    try r.ask(first, 7, CLOSE);
    try r.ask(second, 7, CLOSE);
    const sent = (try wire.peelFrame(older.wbuf.items)).?.consumed;
    try older.wbuf.replaceRange(a, 0, sent, "");
    older.normal_bytes_written += sent;
    var no_json: [wire.PANEL_ENVELOPE_HEADER]u8 = undefined;
    std.mem.writeInt(u64, &no_json, r.routes()[0].route_id, .little);
    d.handlePanelReply(older, &no_json);
    try t.expect(!older.dead);
    try t.expectEqual(RPC, older.panel_rpc);
    try t.expectEqual(@as(usize, 0), r.routes().len);
    try expectReply(first, 7, "malformed reply", &.{"uncertain_delivery"});
    try expectReply(second, 7, "failed before this route", &PRE_DELIVERY);

    // There is no requester-to-presenter binding: when the earliest presenter
    // dies, the very next request from the SAME requester attachment simply
    // selects whichever panel-capable attachment is present then.
    r.emptyQueues();
    older.dead = true;
    try r.ask(first, 7, CLOSE);
    try t.expectEqual(newer, r.routes()[0].presenter);
    const abandoned = r.routes()[0].route_id;
    first.dead = true;
    d.panelClientDetached(first, "unused", false);
    try t.expectEqual(@as(usize, 0), r.routes().len);
    try t.expectEqual(@as(usize, 0), newer.wbuf.items.len);
    try r.reply(newer, abandoned, "{\"ok\":true}");
    _ = try testdaemon.answer(newer, .err);
}

test "panel relay cancellation removes exact queued frames and rebases later routes" {
    var r = try Relay.init();
    defer r.deinit();
    const d = r.d;
    const presenter = try r.attach(1, .gui, RPC);
    var requesters: [3]*Client = undefined;
    for (&requesters, 0..) |*requester, i| requester.* = try r.attach(@intCast(10 + i), .mcp, RPC);

    presenter.queueFrame(.peer_info, "before");
    for (requesters, 0..) |requester, i| {
        try r.ask(requester, 100 + i, CLOSE);
        // As if a snapshot was queued between the second and the third.
        if (i == 1) presenter.snapshot_unsent = presenter.normalQueued();
    }
    presenter.queueFrame(.peer_info, "after");
    try t.expectEqual(@as(usize, 3), r.routes().len);
    const first_route = r.routes()[0].route_id;
    const last_route = r.routes()[2].route_id;
    const last_start_before = r.routes()[2].presenter_stream_start;
    const middle_len = r.routes()[1].presenter_stream_len;

    d.panelClientDetached(requesters[1], "requester detached", false);
    try t.expectEqual(@as(usize, 2), r.routes().len);
    var ids_buf: [3]u64 = undefined;
    try t.expectEqualSlices(u64, &.{ first_route, last_route }, try panelRequestIds(presenter, &ids_buf));
    var last_start_after: ?u64 = null;
    for (r.routes()) |*route| {
        if (route.route_id == last_route) last_start_after = route.presenter_stream_start;
        if (route.route_id == first_route) route.deadline_ms = 1;
    }
    try t.expectEqual(last_start_before - @as(u64, @intCast(middle_len)), last_start_after.?);

    d.panelRoutesTick(1);
    try t.expectEqualSlices(u64, &.{last_route}, try panelRequestIds(presenter, &ids_buf));
    try expectReply(requesters[0], 100, "timed out", &PRE_DELIVERY);

    d.panelClientDetached(requesters[2], "requester detached", false);
    try t.expectEqual(@as(usize, 0), r.routes().len);
    try t.expectEqual(@as(usize, 0), (try panelRequestIds(presenter, &ids_buf)).len);
    // Only the two that waited before the snapshot moved its end.
    try t.expectEqual((try wire.peelFrame(presenter.wbuf.items)).?.consumed, presenter.snapshot_unsent);
    var rest = presenter.wbuf.items;
    for ([_][]const u8{ "before", "after" }) |payload| {
        const peeled = (try wire.peelFrame(rest)).?;
        try t.expectEqual(wire.FrameType.peer_info, peeled.frame.ftype);
        try t.expectEqualStrings(payload, peeled.frame.payload);
        rest = rest[peeled.consumed..];
    }
    try t.expectEqual(@as(usize, 0), rest.len);
}

test "panel relay uses each requester's v1 or v2 presenter requirement" {
    var r = try Relay.init();
    defer r.deinit();
    const presenter_v2 = try r.attach(2, .gui, 2);
    const requester_v2 = try r.attach(21, .mcp, 2);
    const presenter_v1 = try r.attach(1, .gui, 1);
    const requester_v1 = try r.attach(20, .mcp, 1);

    const V1_CALL = "{\"cmd\":\"panel-events\"}";
    try r.ask(requester_v1, 1, V1_CALL);
    try t.expectEqual(presenter_v1, r.routes()[0].presenter);
    try t.expectEqual(@as(u8, 1), r.routes()[0].panel_rpc);
    try r.reply(presenter_v1, r.routes()[0].route_id, "{\"ok\":true,\"events\":[],\"dropped\":0}");
    try t.expectEqual(@as(usize, 0), r.routes().len);

    const V2_CALL = "{\"cmd\":\"panel-events-reliable\",\"ack\":0}";
    try r.ask(requester_v2, 2, V2_CALL);
    try t.expectEqual(presenter_v2, r.routes()[0].presenter);
    try t.expectEqual(@as(u8, 2), r.routes()[0].panel_rpc);
    try r.reply(presenter_v2, r.routes()[0].route_id, "{\"ok\":true,\"event_epoch\":\"10000000000000000000000000000001\",\"events\":[],\"cursor\":0,\"dropped_total\":0}");
    try t.expectEqual(@as(usize, 0), r.routes().len);

    // A v1 requester may use a newer presenter when no v1 presenter remains.
    r.emptyQueues();
    presenter_v1.dead = true;
    try r.ask(requester_v1, 1, V1_CALL);
    try t.expectEqual(presenter_v2, r.routes()[0].presenter);
    r.d.panelClientDetached(requester_v1, "test complete", false);

    // A v2 requester must never fall back to the surviving v1 presenter.
    presenter_v1.dead = false;
    presenter_v2.dead = true;
    try r.ask(requester_v2, 2, V2_CALL);
    try t.expectEqual(@as(usize, 0), r.routes().len);
    try expectReply(requester_v2, 2, "no compatible GUI", &.{});
}

test "duplicate presenter attachment takes concurrent work after detach" {
    var r = try Relay.init();
    defer r.deinit();
    const duplicate = try r.attach(20, .gui, RPC);
    const requester = try r.attach(30, .mcp, RPC);
    const first = try r.attach(10, .gui, RPC);

    const LIST = "{\"cmd\":\"panel-list\"}";
    try r.ask(requester, 1, LIST);
    try t.expectEqual(first, r.routes()[0].presenter);

    // A request that was not even sent to the one that detaches goes to the
    // surviving duplicate, and nobody has to ask again. So does one that was
    // sent, where that one says it saw none it did not answer.
    for ([_]bool{ false, true }) |sent| {
        const leaving = if (sent) try r.attach(11, .gui, RPC) else first;
        if (sent) {
            try r.ask(requester, 1, LIST);
            try t.expectEqual(leaving, r.routes()[0].presenter);
            r.write(leaving);
        }
        daemon_serve.handleFrame(r.d, leaving, .{ .ftype = .detach, .payload = if (sent) "{\"panels_unseen\":true}" else "" });
        try t.expect(leaving.attached == null);
        try t.expectEqual(@as(usize, 1), r.routes().len);
        try t.expectEqual(duplicate, r.routes()[0].presenter);
        var ids: [2]u64 = undefined;
        try t.expectEqualSlices(u64, &.{r.routes()[0].route_id}, try panelRequestIds(duplicate, &ids));
        // Nobody held control, so the other window hears one viewer less and no more.
        r.emptyQueues();
        try r.reply(duplicate, r.routes()[0].route_id, "{\"ok\":true,\"panels\":[]}");
        try expectReply(requester, 1, "\"panels\":[]", &.{});
        r.emptyQueues();
    }
    // One that was sent, and nothing is said of it, may have been carried out.
    const silent = try r.attach(12, .gui, RPC);
    try r.ask(requester, 1, LIST);
    r.write(silent);
    daemon_serve.handleFrame(r.d, silent, .{ .ftype = .detach, .payload = "" });
    try t.expectEqual(@as(usize, 0), r.routes().len);
    try expectReply(requester, 1, "", &UNCERTAIN);
    r.emptyQueues();

    // A lower-id reconnection becomes the earliest attachment and wins routing.
    const reconnected = try r.attach(5, .gui, RPC);
    try r.ask(requester, 1, LIST);
    try t.expectEqual(reconnected, r.routes()[0].presenter);
}

test "panel relay reports no compatible GUI with the caller id" {
    var r = try Relay.init();
    defer r.deinit();
    const requester = try r.attach(1, .mcp, RPC);
    try r.ask(requester, 99, CLOSE);
    try expectReply(requester, 99, "no compatible GUI", &(PRE_DELIVERY ++ .{"\"error_code\":\"no_compatible_gui\""}));
    try t.expectEqual(@as(usize, 0), r.routes().len);
}

test "panel route caps report explicit pre-delivery resend safety" {
    var r = try Relay.init();
    defer r.deinit();
    const requester = try r.attach(2, .mcp, RPC);
    const route = dmod.PanelRoute{
        .route_id = 1,
        .caller_id = 1,
        .requester = requester,
        .presenter = try r.attach(1, .gui, RPC),
        .session = r.session,
        .panel_rpc = RPC,
        .deadline_ms = 1,
        .presenter_stream_start = 0,
        .presenter_stream_len = 1,
        .json = "",
    };
    for ([_]struct { pending: usize, refusal: []const u8 }{
        .{ .pending = Daemon.PANEL_MAX_PENDING_PER_REQUESTER, .refusal = "requester panel route limit" },
        .{ .pending = Daemon.PANEL_MAX_PENDING, .refusal = "daemon panel route limit" },
    }) |case| {
        r.d.panel_routes.clearRetainingCapacity();
        try r.d.panel_routes.appendNTimes(a, route, case.pending);
        try r.ask(requester, 44, CLOSE);
        try expectReply(requester, 44, case.refusal, &PRE_DELIVERY);
    }
}

test "panel-only reattach clears viewer replay and audio subscription state" {
    var r = try Relay.init();
    defer r.deinit();
    try r.d.sessions.append(a, r.session);
    const client = try testdaemon.client(r.d, 1);
    client.snapshot_version = 1;
    client.native_state_max = wire.NATIVE_STATE_VERSION;
    client.audio_channels = true;
    client.audio_ok = true;
    client.audio_opus = true;
    client.needs_resync = true;
    client.needs_native_resync = true;
    client.panel_rpc_support = RPC;
    client.attached = r.session;
    client.kind = .mcp;

    client.queueFrame(.snapshot, "old snapshot");
    client.queueFrame(.events, "old events");
    client.queueFrame(.native_gap, "");
    client.queueFrame(.native_sync, "");
    client.queueAudioFrame(.chan_data, "old audio");

    // These are processed in one clientReadable loop when both frames arrive
    // in one read: the detach OK must survive, but no old stream frame may
    // cross the following panel-only attach OK.
    daemon_serve.handleFrame(r.d, client, .{ .ftype = .detach, .payload = "" });
    daemon_serve.handleFrame(r.d, client, .{
        .ftype = .attach,
        .payload = "{\"name\":\"current-name\",\"kind\":\"mcp\",\"panel_only\":true,\"panel_rpc\":2}",
    });
    try t.expectEqual(r.session, client.attached.?);
    try t.expect(client.panel_only);
    try t.expect(!client.needs_resync);
    try t.expect(!client.needs_native_resync);
    try t.expect(client.audio_ok);
    try t.expect(client.audio_opus);
    try t.expect(!Daemon.terminalViewer(client, r.session));
    try t.expectEqual(@as(usize, 0), client.audio_wbuf.items.len);

    var rest = client.wbuf.items;
    for (0..2) |_| {
        const peeled = (try wire.peelFrame(rest)).?;
        try t.expectEqual(wire.FrameType.ok, peeled.frame.ftype);
        rest = rest[peeled.consumed..];
    }
    try t.expectEqual(@as(usize, 0), rest.len);

    const queued = client.wbuf.items.len;
    r.d.replayNativeChannels(client, r.session);
    try t.expectEqual(queued, client.wbuf.items.len);
}

test "same-name replacement rejects reconnect with the prior lifetime origin" {
    var r = try Relay.init();
    defer r.deinit();
    try r.d.sessions.append(a, r.session);
    const client = try testdaemon.client(r.d, 1);
    client.panel_rpc_support = RPC;

    r.d.handleAttach(client, "{\"name\":\"current-name\",\"kind\":\"gui\",\"origin_id\":\"10000000000000000000000000000001\",\"panel_rpc\":2,\"identity_first\":true}");
    try t.expect(client.attached == null);
    try testdaemon.expectAnswer(client, .err, "session origin identity changed");
}

test "session teardown signals panel-only clients before clearing attachment identity" {
    var r = try Relay.init();
    defer r.deinit();
    const requester = try r.attach(1, .mcp, RPC);
    const presenter = try r.attach(2, .gui, RPC);

    r.d.removeSession(r.session);
    try t.expect(requester.attached == null);
    try t.expect(!requester.panel_only);
    try t.expectEqual(@as(u8, 0), requester.panel_rpc);
    try testdaemon.expectAnswer(requester, .gone, "session closed");
    try t.expect(presenter.attached == null);
    try t.expectEqual(@as(u8, 0), presenter.panel_rpc);
}
