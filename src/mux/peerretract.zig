//! Taking a peer message back (`peermail.Store.retract`): the wire bodies,
//! who holds a message that left its mailbox (`Proc`), and who waits for the
//! answer (`Asks`).
//!
//! The rule: a message is `retracted` only by whoever could still show it.
//! In a mailbox that is this broker. Once pushed it is the server it was
//! pushed to, which answers `peer_recall` from the one place that knows what
//! it handed out, or nobody any more when that process has ended. Over a
//! link it is the far broker, asked after the mail on the same connection.
//! Where nobody can speak for all who had it (`peerledger.Had.unclear`) it is
//! taken away and the sender reads `not_confirmed`. While whoever can is not
//! reachable the wish is kept in the ledger (`peerledger.Entry.wanted_ms`),
//! and the message is delivered to nobody any more.

const std = @import("std");
const vocab = @import("../agent/vocab.zig");
const peeraddr = @import("../ipc/peeraddr.zig");

pub const Outcome = vocab.RetractOutcome;
pub const Reason = vocab.RetractReason;
pub const WaitsAt = vocab.WaitsAt;

/// How long a holder is waited for: a server of this host, a far broker,
/// and a far broker by a hub that a member itself waits for. Each is
/// shorter than the wait it is part of, and all are below the client's.
pub const SERVER_MS: i64 = 2_500;
pub const LINK_MS: i64 = 7_000;
pub const RELAY_MS: i64 = 4_500;

// ---------------------------------------------------------------- wire

/// `peer_retract` body. From a registered connection it covers what that
/// address sent; from any other one (`sketerm peer retract`, the user) what
/// any session of this computer sent.
pub const RetractReq = struct {
    req: u32 = 0,
    /// The id to take back; "" = list what still waits (`RetractReply.waiting`).
    id: []const u8 = "",
};

/// What became of it for one recipient.
pub const Result = struct {
    /// "" when no message of that id was found.
    to: []const u8 = "",
    to_alias: []const u8 = "",
    outcome: Outcome = .not_confirmed,
    reason: ?Reason = null,
    /// `already_read`: how long ago it was given to its session; -1 = not known.
    ago_ms: i64 = -1,
    /// `not_confirmed`: the message is held back, and taken back once whoever
    /// has it can be asked; the same request asks what became of it.
    kept: bool = false,
};

pub const Waiting = struct {
    id: []const u8 = "",
    from: []const u8 = "",
    from_alias: []const u8 = "",
    to: []const u8 = "",
    to_alias: []const u8 = "",
    sent_ms: i64 = 0,
    /// The text's first words.
    words: []const u8 = "",
    at: WaitsAt = .mailbox,
    /// It was asked back already.
    wanted: bool = false,
};

/// `peer_retract_reply` body.
pub const RetractReply = struct {
    req: u32 = 0,
    id: []const u8 = "",
    results: []const Result = &.{},
    waiting: []const Waiting = &.{},
    /// Only what this session sent was looked at: its alias or address ("" =
    /// all that was sent from this computer).
    of: []const u8 = "",
};

/// `peer_recall` body.
pub const Recall = struct {
    id: []const u8 = "",
};

/// `peer_recalled` body: what the server did with it.
pub const Recalled = struct {
    id: []const u8 = "",
    /// `retracted`: it was not shown and never will be. `already_read`: it
    /// was. `unknown_id`: this server never took it.
    outcome: Outcome = .unknown_id,
    /// `already_read`: how long ago; -1 = not known.
    ago_ms: i64 = -1,
};

// -------------------------------------------------------------- holders

/// A process, by more than a pid that another one gets later.
pub const Proc = struct {
    pid: i32 = 0,
    /// `platform.ProcessBrief.started`; 0 = not known.
    start: u64 = 0,

    pub fn eql(a: Proc, b: Proc) bool {
        return a.pid == b.pid and a.start == b.start;
    }
};

/// What the store asks its owner about processes.
pub const Procs = struct {
    ctx: *anyopaque,
    /// The process at the other end of connection `conn`.
    of: *const fn (ctx: *anyopaque, conn: u32) Proc,
    alive: *const fn (ctx: *anyopaque, p: Proc) bool,
};

// ---------------------------------------------------------------- asks

/// Who waits for the answer about one message.
pub const Asker = union(enum) {
    /// Result `index` of the client request `serial`.
    request: struct { serial: u32, index: u32 },
    /// The link the message came over, whose far side asked.
    link,
};

/// One question that is out: message (`id`, `asked`) as the ledger keys it.
pub const Ask = struct {
    id_buf: [64]u8 = undefined,
    id_len: u8 = 0,
    asked_buf: [peeraddr.ADDRESS_MAX]u8 = undefined,
    asked_len: u16 = 0,
    asker: Asker,
    /// The connection that was asked (a server's or a link's); 0 = none, its
    /// server may be back in time.
    conn: u32,
    deadline_ms: i64,

    pub fn id(self: *const Ask) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    pub fn asked(self: *const Ask) []const u8 {
        return self.asked_buf[0..self.asked_len];
    }
};

/// One client request whose answers are not all in.
pub const Request = struct {
    serial: u32,
    conn: u32,
    arena: std.heap.ArenaAllocator,
    reply: RetractReply = .{},
    results: []Result = &.{},
    open: usize = 0,
};

pub const Asks = struct {
    list: std.ArrayList(Ask) = .empty,
    requests: std.ArrayList(*Request) = .empty,
    next_serial: u32 = 0,

    pub fn deinit(self: *Asks, a: std.mem.Allocator) void {
        for (self.requests.items) |r| freeRequest(a, r);
        self.requests.deinit(a);
        self.list.deinit(a);
    }

    pub fn add(self: *Asks, a: std.mem.Allocator, id: []const u8, asked: []const u8, asker: Asker, conn: u32, deadline_ms: i64) error{OutOfMemory}!void {
        var k = Ask{ .asker = asker, .conn = conn, .deadline_ms = deadline_ms };
        if (id.len > k.id_buf.len or asked.len > k.asked_buf.len) return error.OutOfMemory;
        @memcpy(k.id_buf[0..id.len], id);
        k.id_len = @intCast(id.len);
        @memcpy(k.asked_buf[0..asked.len], asked);
        k.asked_len = @intCast(asked.len);
        try self.list.append(a, k);
    }

    pub fn request(self: *const Asks, serial: u32) ?*Request {
        for (self.requests.items) |r| if (r.serial == serial) return r;
        return null;
    }

    pub fn newRequest(self: *Asks, a: std.mem.Allocator, conn: u32) error{OutOfMemory}!*Request {
        self.next_serial +%= 1;
        const r = try a.create(Request);
        errdefer a.destroy(r);
        r.* = .{ .serial = self.next_serial, .conn = conn, .arena = .init(a) };
        try self.requests.append(a, r);
        return r;
    }

    pub fn dropRequest(self: *Asks, a: std.mem.Allocator, r: *Request) void {
        for (self.requests.items, 0..) |x, i| if (x == r) {
            _ = self.requests.orderedRemove(i);
            break;
        };
        freeRequest(a, r);
    }
};

fn freeRequest(a: std.mem.Allocator, r: *Request) void {
    r.arena.deinit();
    a.destroy(r);
}
