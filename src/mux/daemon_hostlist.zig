//! The whole computer's `.list` on a connection that is attached to one session (capability
//! `host_list`), so that a viewer needs no second connection, often a second ssh login.
//!
//! An attached client talks to its session's worker, which knows that session only. Asked with
//! `wire.HOST_SCOPE`, the worker passes the question to its broker (control `'L'`), which writes
//! the reply it would give a client of its own and sends it back in numbered chunks (`'l'`): it can
//! be far larger than one control datagram. Without a broker, or without its answer in time, the
//! worker lists its own session, and that reply says so by having no `scope`.

const std = @import("std");
const c = @import("../c.zig").c;
const log = @import("log.zig");
const wire = @import("wire.zig");
const nowMs = @import("../util/clock.zig").nowMs;
const daemon_control = @import("daemon_control.zig");
const daemon_sessions = @import("daemon_sessions.zig");
const dmod = @import("daemon.zig");
const Daemon = dmod.Daemon;
const Client = dmod.Client;
const Worker = dmod.Worker;

/// How long a worker waits for its broker's answer, and a broker for its worker to take it.
pub const WAIT_MS: i64 = 3_000;
/// The largest reply that is passed on.
pub const REPLY_MAX: usize = 4 << 20;
/// How much of a reply one control datagram carries.
pub const CHUNK: usize = 32 * 1024;
/// `'l'`, the request's id, the chunk's number and how many there are; 0 chunks = no answer.
const HEADER: usize = 1 + 4 + 2 + 2;
/// The longest datagram a worker gets for this.
pub const DATAGRAM_MAX: usize = HEADER + CHUNK;
/// How soon a broker tries again to send what a worker had no room for.
const RETRY_MS: i32 = 10;

/// Worker: the one question on its way to the broker; who asks meanwhile shares its answer.
pub const Asked = struct {
    id: u32,
    since_ms: i64,
    /// `Client.id` of everyone who waits. Never a pointer: a client may leave first.
    clients: std.ArrayList(u32) = .empty,
    reply: std.ArrayList(u8) = .empty,
    /// Chunks received.
    chunks: u16 = 0,

    fn deinit(self: *Asked, allocator: std.mem.Allocator) void {
        self.clients.deinit(allocator);
        self.reply.deinit(allocator);
    }
};

/// Broker: a reply on its way to a worker.
pub const Answer = struct {
    id: u32,
    since_ms: i64,
    /// Owned; empty = no answer.
    reply: []u8,
    /// Chunks sent.
    sent: u16 = 0,
};

/// Whether a `.list` payload asks for the whole computer.
pub fn asksForHost(allocator: std.mem.Allocator, payload: []const u8) bool {
    if (payload.len == 0) return false;
    const parsed = std.json.parseFromSlice(wire.ListReq, allocator, payload, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    return std.mem.eql(u8, parsed.value.scope, wire.HOST_SCOPE);
}

// ── worker side ──────────────────────────────────────────────────

/// Answer `cl` with the whole computer once the broker has told it.
pub fn ask(d: *Daemon, cl: *Client) void {
    if (d.host_list == null) {
        d.host_list_id +%= 1;
        var msg: [6]u8 = undefined;
        msg[0] = 'L';
        std.mem.writeInt(u32, msg[1..5], d.host_list_id, .little);
        msg[5] = @truncate(cl.proto);
        if (d.control_fd < 0 or !daemon_control.controlTrySend(d.control_fd, &msg, -1)) return d.listOwn(cl);
        d.host_list = .{ .id = d.host_list_id, .since_ms = nowMs() };
    }
    d.host_list.?.clients.append(d.allocator, cl.id) catch d.listOwn(cl);
}

/// Control `'l'`: one more chunk of the broker's answer.
pub fn receive(d: *Daemon, msg: []const u8) void {
    if (msg.len < HEADER) return;
    const asked = if (d.host_list) |*a| a else return;
    // The answer to a question that was given up on.
    if (std.mem.readInt(u32, msg[1..5], .little) != asked.id) return;
    const number = std.mem.readInt(u16, msg[5..7], .little);
    const count = std.mem.readInt(u16, msg[7..9], .little);
    const body = msg[HEADER..];
    if (number != asked.chunks or number >= count or asked.reply.items.len + body.len > REPLY_MAX) return giveUp(d);
    asked.reply.appendSlice(d.allocator, body) catch return giveUp(d);
    asked.chunks += 1;
    if (asked.chunks < count) return;
    var done = asked.*;
    d.host_list = null;
    defer done.deinit(d.allocator);
    for (done.clients.items) |id| if (clientOf(d, id)) |cl| cl.queueFrame(.welcome, done.reply.items);
}

/// Answer everyone who waits with this worker's own session: no broker, or none that answers.
pub fn giveUp(d: *Daemon) void {
    var asked = d.host_list orelse return;
    d.host_list = null;
    defer asked.deinit(d.allocator);
    for (asked.clients.items) |id| if (clientOf(d, id)) |cl| d.listOwn(cl);
}

fn clientOf(d: *Daemon, id: u32) ?*Client {
    for (d.clients.items) |cl| if (cl.id == id and !cl.dead) return cl;
    return null;
}

// ── broker side ──────────────────────────────────────────────────

/// Control `'L'` from worker `w`: send it the reply a client of this broker would get.
pub fn answer(d: *Daemon, w: *Worker, msg: []const u8) void {
    if (msg.len < 6) return;
    drop(w);
    var arena: std.heap.ArenaAllocator = .init(d.allocator);
    defer arena.deinit();
    const json = daemon_sessions.hostListJson(d, arena.allocator(), msg[5]) catch "";
    if (json.len > REPLY_MAX) log.warn("the list of {d} sessions is too large to pass on to session '{s}'", .{ d.workers.items.len, w.name });
    w.list_answer = .{
        .id = std.mem.readInt(u32, msg[1..5], .little),
        .since_ms = nowMs(),
        .reply = if (json.len > REPLY_MAX) &.{} else w.allocator.dupe(u8, json) catch &.{},
    };
    send(w);
}

/// Send `w` as much of its answer as it has room for; the rest goes with the next ticks.
fn send(w: *Worker) void {
    const a = if (w.list_answer) |*x| x else return;
    const count: u16 = @intCast((a.reply.len + CHUNK - 1) / CHUNK);
    var msg: [DATAGRAM_MAX]u8 = undefined;
    msg[0] = 'l';
    std.mem.writeInt(u32, msg[1..5], a.id, .little);
    std.mem.writeInt(u16, msg[7..9], count, .little);
    while (true) {
        const body = a.reply[@as(usize, a.sent) * CHUNK ..][0..@min(CHUNK, a.reply.len - @as(usize, a.sent) * CHUNK)];
        std.mem.writeInt(u16, msg[5..7], a.sent, .little);
        @memcpy(msg[HEADER..][0..body.len], body);
        if (!w.tell(msg[0 .. HEADER + body.len])) return;
        a.sent += 1;
        if (a.sent >= count) return drop(w);
    }
}

/// Forget the answer still on its way to `w`.
pub fn drop(w: *Worker) void {
    const a = w.list_answer orelse return;
    w.list_answer = null;
    w.allocator.free(a.reply);
}

// ── both ─────────────────────────────────────────────────────────

/// What is due by the clock: a worker's patience ends, a broker sends on.
/// @return `timeout_ms`, shortened to when it has to be called again.
pub fn tick(d: *Daemon, now_ms: i64, timeout_ms: i32) i32 {
    if (d.isWorker()) {
        const asked = d.host_list orelse return timeout_ms;
        const left = asked.since_ms + WAIT_MS - now_ms;
        if (left > 0) return @intCast(@min(timeout_ms, left));
        giveUp(d);
        return timeout_ms;
    }
    var timeout = timeout_ms;
    for (d.workers.items) |w| {
        const a = w.list_answer orelse continue;
        if (w.dead or now_ms - a.since_ms >= WAIT_MS) {
            drop(w);
            continue;
        }
        send(w);
        if (w.list_answer != null) timeout = @min(timeout, RETRY_MS);
    }
    return timeout;
}

/// Free what a stopping daemon still holds of it (`Worker.deinit` drops a broker's).
pub fn deinit(d: *Daemon) void {
    if (d.host_list) |*a| a.deinit(d.allocator);
    d.host_list = null;
}

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;
const platform = @import("../util/platform.zig");
const ASK = "{\"scope\":\"host\"}";

/// A worker with one session and a broker, joined by a real control channel.
const Pair = struct {
    worker: *Daemon,
    broker: Daemon,
    /// The broker's record of that worker.
    record: *Worker,
    clients: [2]Client = undefined,

    fn init(self: *Pair) !void {
        const a = t.allocator;
        var fds: [2]c_int = undefined;
        try t.expectEqual(@as(c_int, 0), platform.controlSocketpair(&fds, daemon_control.WORKER_META_BUF));
        self.worker = try daemon_control.initWorker(a, fds[1], "", "");
        const s = try self.worker.spawnSession(.{ .name = "mine", .argv = &.{ "/bin/sh", "-c", "read x" }, .local = true });
        try self.worker.sessions.append(a, s);
        self.broker = .{ .allocator = a, .listen_fd = -1, .sock_path = @constCast("") };
        self.record = try addSession(&self.broker, "mine", fds[0]);
        for (&self.clients, 0..) |*cl, i| {
            cl.* = .{ .allocator = a, .fd = -1, .id = @intCast(41 + i) };
            try self.worker.clients.append(a, cl);
        }
    }

    fn deinit(self: *Pair) void {
        for (&self.clients) |*cl| {
            cl.rbuf.deinit(t.allocator);
            cl.wbuf.deinit(t.allocator);
            cl.audio_wbuf.deinit(t.allocator);
        }
        // They are not the worker's to free.
        self.worker.clients.clearRetainingCapacity();
        self.worker.deinit();
        for (self.broker.workers.items) |w| w.deinit();
        self.broker.workers.deinit(t.allocator);
    }

    fn addSession(broker: *Daemon, name: []const u8, control_fd: c_int) !*Worker {
        const a = t.allocator;
        const w = try a.create(Worker);
        w.* = .{ .allocator = a, .name = try a.dupe(u8, name), .origin_name = try a.dupe(u8, name), .origin_id = "10000000000000000000000000000001".*, .pid = 1, .control_fd = control_fd };
        try broker.workers.append(a, w);
        return w;
    }

    /// Let both ends handle what the other sent, until neither has anything left.
    fn exchange(self: *Pair) void {
        while (true) {
            var idle = true;
            if (readable(self.record.control_fd)) {
                daemon_control.brokerOnWorkerControl(&self.broker, self.record);
                idle = false;
            }
            if (readable(self.worker.control_fd)) {
                daemon_control.workerOnControl(self.worker);
                idle = false;
            }
            if (tick(&self.broker, nowMs(), 500) != 500) idle = false;
            if (idle) return;
        }
    }

    fn readable(fd: c_int) bool {
        var pfd = c.struct_pollfd{ .fd = fd, .events = c.POLLIN, .revents = 0 };
        return c.poll(&pfd, 1, 0) > 0;
    }
};

const Reply = struct {
    proto: u32 = 0,
    scope: []const u8 = "",
    machine: ?wire.Machine = null,
    sessions: []const struct { name: []const u8 = "" } = &.{},
};

/// The one frame waiting for `cl`, taken.
fn takeReply(arena: std.mem.Allocator, cl: *Client) !Reply {
    const got = (try wire.peelFrame(cl.wbuf.items)) orelse return error.NoReply;
    try t.expectEqual(wire.FrameType.welcome, got.frame.ftype);
    const reply = try std.json.parseFromSliceLeaky(Reply, arena, got.frame.payload, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    try t.expectEqual(cl.wbuf.items.len, got.consumed);
    cl.wbuf.clearRetainingCapacity();
    return reply;
}

test "an attached client gets the whole computer, in as many datagrams as that takes" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // As ever: its own session, and no word of a scope.
    p.worker.handleList(&p.clients[0], "");
    var own = try takeReply(a, &p.clients[0]);
    try t.expectEqual(@as(usize, 1), own.sessions.len);
    try t.expectEqualStrings("", own.scope);
    try t.expect(own.machine == null);
    // Nor does a scope it does not know, or nonsense, change that.
    for ([_][]const u8{ "{\"scope\":\"planet\"}", "{\"scope\":7}", "host" }) |payload| {
        p.worker.handleList(&p.clients[0], payload);
        own = try takeReply(a, &p.clients[0]);
        try t.expectEqualStrings("", own.scope);
    }

    // Larger than the channel holds at once: the broker sends on while the worker reads.
    const title: [200]u8 = @splat('t');
    var name_buf: [16]u8 = undefined;
    for (0..1500) |i| {
        const w = try Pair.addSession(&p.broker, try std.fmt.bufPrint(&name_buf, "s{d}", .{i}), -1);
        w.replaceOwned(&w.title, &title);
    }
    p.worker.handleList(&p.clients[0], ASK);
    // Somebody else asks meanwhile and shares the answer.
    p.worker.handleList(&p.clients[1], ASK);
    try t.expectEqual(@as(usize, 0), p.clients[0].wbuf.items.len);
    p.exchange();
    for (&p.clients) |*cl| {
        try t.expect(cl.wbuf.items.len > 20 * CHUNK);
        const all = try takeReply(a, cl);
        try t.expectEqualStrings(wire.HOST_SCOPE, all.scope);
        try t.expectEqual(@as(usize, 1501), all.sessions.len);
        try t.expectEqualStrings("s1499", all.sessions[1500].name);
        try t.expect(all.machine != null);
        try t.expectEqual(cl.proto, all.proto);
    }
    try t.expect(p.worker.host_list == null and p.record.list_answer == null);

    // A client that asks a broker itself hears the same scope, whatever it sends.
    var direct = Client{ .allocator = t.allocator, .fd = -1 };
    defer direct.wbuf.deinit(t.allocator);
    p.broker.handleList(&direct, "");
    try t.expectEqualStrings(wire.HOST_SCOPE, (try takeReply(a, &direct)).scope);
}

test "a client that left gets nothing, and those who stay get the answer" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    for (&p.clients) |*cl| p.worker.handleList(cl, ASK);
    p.clients[0].dead = true;
    _ = p.worker.clients.orderedRemove(0);
    p.exchange();
    try t.expectEqual(@as(usize, 0), p.clients[0].wbuf.items.len);
    try t.expectEqualStrings(wire.HOST_SCOPE, (try takeReply(arena.allocator(), &p.clients[1])).scope);
}

test "without a broker, or an answer in time, a worker answers for itself" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cl = &p.clients[0];

    // 1. A broker that does not answer (an older one): the wait ends.
    p.worker.handleList(cl, ASK);
    const since = p.worker.host_list.?.since_ms;
    try t.expectEqual(@as(i32, WAIT_MS), tick(p.worker, since, 5000));
    try t.expectEqual(@as(usize, 0), cl.wbuf.items.len);
    _ = tick(p.worker, since + WAIT_MS, 5000);
    var own = try takeReply(a, cl);
    try t.expectEqualStrings("", own.scope);
    try t.expectEqualStrings("mine", own.sessions[0].name);
    // Its answer after all, too late: nobody is told twice.
    p.exchange();
    try t.expectEqual(@as(usize, 0), cl.wbuf.items.len);

    // 2. A broker that has none (too long, or out of memory).
    p.worker.handleList(cl, ASK);
    var none: [HEADER]u8 = @splat(0);
    none[0] = 'l';
    std.mem.writeInt(u32, none[1..5], p.worker.host_list.?.id, .little);
    receive(p.worker, &none);
    try t.expectEqualStrings("", (try takeReply(a, cl)).scope);
    // 3. One whose chunks do not follow each other.
    p.worker.handleList(cl, ASK);
    var second: [HEADER + 1]u8 = @splat(0);
    std.mem.writeInt(u32, second[1..5], p.worker.host_list.?.id, .little);
    std.mem.writeInt(u16, second[5..7], 1, .little);
    std.mem.writeInt(u16, second[7..9], 2, .little);
    receive(p.worker, &second);
    try t.expectEqualStrings("", (try takeReply(a, cl)).scope);

    // 4. The broker goes away while somebody waits, and then there is none.
    p.exchange();
    p.worker.handleList(cl, ASK);
    @import("daemon_adopt.zig").workerOrphaned(p.worker);
    own = try takeReply(a, cl);
    try t.expectEqualStrings("", own.scope);
    p.worker.handleList(cl, ASK);
    try t.expectEqualStrings("mine", (try takeReply(a, cl)).sessions[0].name);
    try t.expect(p.worker.host_list == null);
}

test "a worker that does not read never holds the broker up, and its answer is dropped" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    const title: [200]u8 = @splat('t');
    for (0..1500) |_| {
        const w = try Pair.addSession(&p.broker, "s", -1);
        w.replaceOwned(&w.title, &title);
    }
    p.worker.handleList(&p.clients[0], ASK);
    const before = nowMs();
    daemon_control.brokerOnWorkerControl(&p.broker, p.record);
    const since = p.record.list_answer.?.since_ms;
    try t.expectEqual(RETRY_MS, tick(&p.broker, since + 1, 500));
    try t.expect(nowMs() - before < 1000);
    try t.expectEqual(@as(i32, 500), tick(&p.broker, since + WAIT_MS, 500));
    try t.expect(p.record.list_answer == null);
}
