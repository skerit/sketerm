//! The peer admission gate (`peer_gate`): before `peer_send` hands a
//! message to the daemon, ONE decisions request asks, per recipient,
//! whether the message needs it to act, answer, decide, stop, wait or
//! change its own work, plus whether it asks for something to stop now
//! (`urgent`). A recipient below `peer_gate_threshold` is ABSORBED: the
//! daemon keeps its copy where only `peer_read absorbed` shows it.
//!
//! Every failure delivers (fail open): the gate off or without a key, a
//! daemon that predates absorbed mail, a recipient the peer list does not
//! know, a timeout, a network or HTTP error, an invalid answer. The
//! vocabulary of what happened to each recipient is `vocab.GateDisposition`
//! and `Reason` (`vocab.GateSkip` or `vocab.DecisionFailure`).
//!
//! The question wording was measured on 245 real peer messages (requests
//! to the right session 0.75-0.99, to unrelated ones 0.03-0.07, pure
//! reports to non-consumers 0.03-0.1); keep it unless a new measurement
//! says otherwise. `RecipientState` is what the model sees of a
//! recipient: a new fact (lanes) is one field there.

const std = @import("std");
const c = @import("../c.zig").c;
const decisions = @import("decisions.zig");
const peermail = @import("../mux/peerclient.zig").peermail;
const config = @import("../config.zig");
const clock = @import("../util/clock.zig");

const vocab = @import("../agent/vocab.zig");
pub const Mode = vocab.PeerGateMode;
pub const Disposition = vocab.GateDisposition;
pub const Skip = vocab.GateSkip;

/// The message is cut to this many bytes (UTF-8 kept whole) for the request.
pub const MESSAGE_MAX: usize = 6000;
/// At or above this `urgent` probability a delivered message wakes past
/// dormancy and the loop cap.
pub const URGENT_AT: f64 = 0.6;
/// Where the key comes from when `peer_gate_key` is empty.
pub const KEY_ENV = "OPENROUTER_API_KEY";
/// The global question's id; recipients are `r0`, `r1`, ...
pub const URGENT_ID = "urgent";

/// Why a recipient was not judged: a skip, or the request's failure.
pub const Reason = union(enum) {
    skip: Skip,
    failed: decisions.Failure,

    /// The wire name (`gate_reason`); the two enums share no member.
    pub fn name(self: Reason) []const u8 {
        return switch (self) {
            inline else => |v| @tagName(v),
        };
    }

    pub fn describe(self: Reason) []const u8 {
        return switch (self) {
            inline else => |v| v.describe(),
        };
    }
};

// ── settings ─────────────────────────────────────────────────────

pub const Settings = struct {
    mode: Mode = .off,
    key: []const u8 = "",
    model: []const u8 = decisions.DEFAULT_MODEL,
    url: []const u8 = decisions.DEFAULT_URL,
    timeout_ms: i64 = 2000,
    threshold: f64 = 0.3,
};

var gpa: std.mem.Allocator = std.heap.c_allocator;
var settings: Settings = .{};
/// Strings of `settings` this module owns.
var owned: ?[3][]u8 = null;
/// The status OpenRouter turned the gate off with (401/402/403); 0 = on.
var off_status: u16 = 0;

/// Take the `peer_gate*` keys (and `$OPENROUTER_API_KEY`). `openrouter`
/// without a key warns on stderr and stays off (`no_key`).
pub fn configure(allocator: std.mem.Allocator, cfg: *const config.Config) void {
    shutdown();
    gpa = allocator;
    const env_key: []const u8 = if (c.getenv(KEY_ENV)) |v| std.mem.span(v) else "";
    const key = if (cfg.peer_gate_key.len > 0) cfg.peer_gate_key else env_key;
    const k = allocator.dupe(u8, key) catch return;
    const m = allocator.dupe(u8, cfg.peer_gate_model) catch {
        allocator.free(k);
        return;
    };
    const u = allocator.dupe(u8, cfg.peer_gate_url) catch {
        allocator.free(k);
        allocator.free(m);
        return;
    };
    owned = .{ k, m, u };
    settings = .{ .mode = cfg.peer_gate, .key = k, .model = m, .url = u, .timeout_ms = cfg.peer_gate_timeout_ms, .threshold = cfg.peer_gate_threshold };
    if (settings.mode == .openrouter and k.len == 0)
        std.debug.print("sketerm mcp: peer_gate = openrouter but no key (peer_gate_key, or {s}): the peer gate stays off and every message is delivered\n", .{KEY_ENV});
}

/// Replace the settings (tests); strings are borrowed.
pub fn setForTest(s: Settings) void {
    shutdown();
    settings = s;
}

pub fn shutdown() void {
    if (owned) |o| for (o) |s| gpa.free(s);
    owned = null;
    settings = .{};
    off_status = 0;
}

/// Whether peer_send reports gate facts at all: the user asked for a gate.
pub fn configured() bool {
    return settings.mode != .off;
}

/// Why no request is made for this send; null = ask.
pub fn preflight(daemon_absorbs: bool) ?Skip {
    if (settings.mode == .off) return .off;
    if (settings.key.len == 0) return .no_key;
    if (off_status != 0) return .auth_off;
    if (!daemon_absorbs) return .daemon_too_old;
    return null;
}

/// `capabilities.peers.gate`.
pub const Status = struct {
    mode: []const u8,
    model: ?[]const u8 = null,
    threshold: ?f64 = null,
    /// Why a configured gate does not judge: `no_key`, `auth_off`.
    reason_off: ?[]const u8 = null,
    /// `auth_off`: the status OpenRouter answered.
    off_status: ?u16 = null,
};

pub fn status() Status {
    if (settings.mode == .off) return .{ .mode = @tagName(Mode.off) };
    const why: ?Skip = if (settings.key.len == 0) .no_key else if (off_status != 0) .auth_off else null;
    return .{
        .mode = @tagName(settings.mode),
        .model = settings.model,
        .threshold = settings.threshold,
        .reason_off = if (why) |w| @tagName(w) else null,
        .off_status = if (off_status != 0) off_status else null,
    };
}

// ── what the model is shown ──────────────────────────────────────

/// A peer as the gate describes it (from `peer_list`).
pub const PeerFacts = struct {
    alias: []const u8 = "",
    address: []const u8 = "",
    cwd: []const u8 = "",
    subject: []const u8 = "",
    note: []const u8 = "",
};

pub fn factsOf(pi: peermail.PeerInfo) PeerFacts {
    return .{ .alias = if (pi.alias.len > 0) pi.alias else pi.address, .address = pi.address, .cwd = pi.cwd, .subject = pi.subject, .note = pi.note };
}

/// The listed peer `to` names: an address, an alias, or a federated
/// peer's `<via host>/<alias>`; null when none.
pub fn findPeer(peers: []const peermail.PeerInfo, to: []const u8) ?peermail.PeerInfo {
    for (peers) |pi| if (std.mem.eql(u8, pi.address, to)) return pi;
    for (peers) |pi| {
        if (pi.alias.len == 0) continue;
        if (std.mem.eql(u8, pi.alias, to)) return pi;
        const via = pi.via_host;
        if (via.len > 0 and to.len == via.len + 1 + pi.alias.len and std.mem.startsWith(u8, to, via) and to[via.len] == '/' and std.mem.endsWith(u8, to, pi.alias)) return pi;
    }
    return null;
}

fn opt(s: []const u8) ?[]const u8 {
    return if (s.len > 0) s else null;
}

const SenderState = struct {
    alias: []const u8,
    subject: ?[]const u8 = null,
    note: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
};

/// One recipient as the model sees it; part 2 adds `lanes` here.
const RecipientState = struct {
    alias: []const u8,
    cwd: ?[]const u8 = null,
    subject: ?[]const u8 = null,
    note: ?[]const u8 = null,
};

/// The request's `state`: the message (cut), the sender, the message it
/// answers when known, and the judged recipients as `r0`, `r1`, ...
pub fn stateJson(a: std.mem.Allocator, text: []const u8, sender: PeerFacts, replying_to: ?[]const u8, recipients: []const PeerFacts) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    const o: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    try w.print("{{\"message\":{f},\"sender\":{f}", .{
        std.json.fmt(peermail.utf8Prefix(text, MESSAGE_MAX), o),
        std.json.fmt(SenderState{ .alias = if (sender.alias.len > 0) sender.alias else sender.address, .subject = opt(sender.subject), .note = opt(sender.note), .cwd = opt(sender.cwd) }, o),
    });
    if (replying_to) |r| try w.print(",\"replying_to\":{f}", .{std.json.fmt(peermail.utf8Prefix(r, MESSAGE_MAX), o)});
    try w.writeAll(",\"recipients\":{");
    for (recipients, 0..) |r, i| {
        if (i > 0) try w.writeAll(",");
        try w.print("\"r{d}\":{f}", .{ i, std.json.fmt(RecipientState{ .alias = r.alias, .cwd = opt(r.cwd), .subject = opt(r.subject), .note = opt(r.note) }, o) });
    }
    try w.writeAll("}}");
    return aw.written();
}

/// Per recipient one question, then `urgent`.
pub fn questions(a: std.mem.Allocator, n: usize) ![]decisions.Question {
    const out = try a.alloc(decisions.Question, n + 1);
    for (out[0..n], 0..) |*q, i| {
        const r = try std.fmt.allocPrint(a, "r{d}", .{i});
        q.* = .{
            .id = r,
            .instructions = try std.fmt.allocPrint(a, "Does `message` need `recipients.{s}` to act, answer, decide, stop, wait, or change its own work, given what `recipients.{s}` works on?", .{ r, r }),
            .when_true = "It asks this recipient something, tells it to do or not do something, or reports a change that breaks, blocks, unblocks or must be adopted by this recipient's own work.",
            .when_false = "It is only a report, announcement, thanks or acknowledgement, or it concerns work this recipient does not touch.",
        };
    }
    out[n] = .{
        .id = URGENT_ID,
        .instructions = "Does `message` ask its recipients to stop, hold back, or not do something right now?",
        .when_true = "It asks to stop, hold, wait before, or not do something immediately.",
        .when_false = "It asks for nothing to stop or be held right now.",
    };
    return out;
}

// ── the judgement ────────────────────────────────────────────────

pub const Verdict = struct {
    disposition: Disposition,
    /// The model's probability that the recipient needs it.
    p: ?f64 = null,
    reason: ?Reason = null,
};

pub const Judgement = struct {
    /// One per recipient, in input order.
    verdicts: []Verdict,
    /// Wake past dormancy and the loop cap (`URGENT_AT`).
    urgent: bool = false,
    urgent_p: ?f64 = null,
    /// A request was made; how long the gate took.
    asked: bool = false,
    elapsed_ms: i64 = 0,
};

pub const Input = struct {
    text: []const u8,
    sender: PeerFacts,
    replying_to: ?[]const u8 = null,
    /// One per recipient; null = the peer list does not know it.
    recipients: []const ?PeerFacts,
    /// The daemon keeps absorbed mail (`peerclient.Peer.absorbs`).
    daemon_absorbs: bool,
};

fn every(a: std.mem.Allocator, n: usize, reason: Reason) ![]Verdict {
    const out = try a.alloc(Verdict, n);
    for (out) |*v| v.* = .{ .disposition = .ungated, .reason = reason };
    return out;
}

/// Ask once for all known recipients and decide each; never fails closed.
pub fn judge(a: std.mem.Allocator, in: Input) !Judgement {
    if (preflight(in.daemon_absorbs)) |s| return .{ .verdicts = try every(a, in.recipients.len, .{ .skip = s }) };
    var known: std.ArrayList(PeerFacts) = .empty;
    for (in.recipients) |r| if (r) |f| try known.append(a, f);
    if (known.items.len == 0) return .{ .verdicts = try every(a, in.recipients.len, .{ .skip = .unknown_recipient }) };
    const started = clock.nowMs();
    const deadline = started + settings.timeout_ms;
    const outcome: decisions.Outcome = blk: {
        const job = decisions.Job.start(.{
            .url = settings.url,
            .key = settings.key,
            .model = settings.model,
            .state_json = try stateJson(a, in.text, in.sender, in.replying_to, known.items),
            .questions = try questions(a, known.items.len),
            .deadline_ms = deadline,
        }) catch |e| break :blk .{ .failed = .{ .failure = switch (e) {
            error.Busy => .busy,
            error.OutOfMemory, error.SpawnFailed => .invalid_request,
        } } };
        break :blk job.wait(a, deadline);
    };
    switch (outcome) {
        .failed => |f| if (f.failure == .auth) {
            off_status = f.status;
        },
        .answers => {},
    }
    var j = try apply(a, in.recipients, outcome, settings.threshold);
    j.asked = true;
    j.elapsed_ms = clock.nowMs() - started;
    return j;
}

/// Map an outcome onto the recipients: the known ones answer `r0..` in
/// order, an unknown one is ungated; a failed request ungates them all.
pub fn apply(a: std.mem.Allocator, recipients: []const ?PeerFacts, outcome: decisions.Outcome, threshold: f64) !Judgement {
    const ans = switch (outcome) {
        .failed => |f| {
            const out = try every(a, recipients.len, .{ .failed = f.failure });
            for (recipients, out) |r, *v| if (r == null) {
                v.reason = .{ .skip = .unknown_recipient };
            };
            return .{ .verdicts = out };
        },
        .answers => |x| x,
    };
    const out = try a.alloc(Verdict, recipients.len);
    var k: usize = 0;
    for (recipients, out) |r, *v| {
        if (r == null) {
            v.* = .{ .disposition = .ungated, .reason = .{ .skip = .unknown_recipient } };
            continue;
        }
        const p = ans.p[k];
        k += 1;
        v.* = .{ .disposition = if (p >= threshold) .needed else .absorbed, .p = p };
    }
    const urgent_p = ans.p[k];
    var delivered = false;
    for (out) |v| delivered = delivered or v.disposition != .absorbed;
    return .{ .verdicts = out, .urgent = delivered and urgent_p >= URGENT_AT, .urgent_p = urgent_p };
}

/// What a sender reads after its outcome line: the gate's word.
/// @return "" when there is nothing to add.
pub fn noteFor(a: std.mem.Allocator, v: Verdict, outcome: peermail.PeerOutcome, to: []const u8, urgent: bool) ![]const u8 {
    return switch (v.disposition) {
        .absorbed => if (outcome == .absorbed)
            std.fmt.allocPrint(a, " (no action for {s}, p {d:.2}); readable with peer_read absorbed", .{ to, v.p orelse 0 })
        else
            "",
        .needed => std.fmt.allocPrint(a, " (p {d:.2}{s})", .{ v.p orelse 0, if (urgent) ", urgent: wakes it" else "" }),
        .ungated => if (v.reason) |r| switch (r) {
            .failed => std.fmt.allocPrint(a, " (gate failed: {s})", .{r.name()}),
            .skip => std.fmt.allocPrint(a, " (gate skipped: {s})", .{r.name()}),
        } else "",
    };
}

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;

const ZENIT: PeerFacts = .{ .alias = "zenit", .address = "p-1", .cwd = "/w/zenit", .subject = "CMS" };
const ARCANA: PeerFacts = .{ .alias = "arcana", .address = "p-2", .cwd = "/w/arcana", .note = "landing M015" };

test "the state carries the cut message, the sender, the reply and r0.. with empty facts left out" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const long = try a.alloc(u8, MESSAGE_MAX + 500);
    @memset(long, 'x');
    const s = try stateJson(a, long, .{ .alias = "me", .cwd = "/w/me" }, "the question", &.{ ZENIT, ARCANA });
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, s, .{});
    try t.expectEqual(MESSAGE_MAX, v.object.get("message").?.string.len);
    try t.expectEqualStrings("me", v.object.get("sender").?.object.get("alias").?.string);
    try t.expect(v.object.get("sender").?.object.get("subject") == null);
    try t.expectEqualStrings("the question", v.object.get("replying_to").?.string);
    const rs = v.object.get("recipients").?.object;
    try t.expectEqualStrings("zenit", rs.get("r0").?.object.get("alias").?.string);
    try t.expectEqualStrings("CMS", rs.get("r0").?.object.get("subject").?.string);
    try t.expect(rs.get("r0").?.object.get("note") == null);
    try t.expectEqualStrings("landing M015", rs.get("r1").?.object.get("note").?.string);
    const none = try stateJson(a, "hi", .{ .address = "p-9" }, null, &.{ZENIT});
    const nv = try std.json.parseFromSliceLeaky(std.json.Value, a, none, .{});
    try t.expect(nv.object.get("replying_to") == null);
    try t.expectEqualStrings("p-9", nv.object.get("sender").?.object.get("alias").?.string);
}

test "one question per recipient named r0.., then urgent, with the measured wording" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const qs = try questions(arena_state.allocator(), 2);
    try t.expectEqual(@as(usize, 3), qs.len);
    try t.expectEqualStrings("r0", qs[0].id);
    try t.expectEqualStrings("r1", qs[1].id);
    try t.expectEqualStrings(URGENT_ID, qs[2].id);
    try t.expect(std.mem.indexOf(u8, qs[1].instructions, "`recipients.r1` to act, answer, decide, stop, wait, or change its own work, given what `recipients.r1` works on?") != null);
}

test "the threshold: at or above delivers, below absorbs; unknown recipients are ungated; urgent needs a delivery" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rs = [_]?PeerFacts{ ZENIT, null, ARCANA };
    const j = try apply(a, &rs, .{ .answers = .{ .p = &.{ 0.3, 0.2999, 0.1 } } }, 0.3);
    try t.expectEqual(Disposition.needed, j.verdicts[0].disposition);
    try t.expectEqual(Disposition.ungated, j.verdicts[1].disposition);
    try t.expectEqualStrings("unknown_recipient", j.verdicts[1].reason.?.name());
    try t.expectEqual(Disposition.absorbed, j.verdicts[2].disposition);
    try t.expect(!j.urgent);
    // urgent 0.6 with one delivery: urgent; with every recipient absorbed: nothing to mark.
    try t.expect((try apply(a, &.{ZENIT}, .{ .answers = .{ .p = &.{ 0.9, 0.6 } } }, 0.3)).urgent);
    try t.expect(!(try apply(a, &.{ZENIT}, .{ .answers = .{ .p = &.{ 0.9, 0.59 } } }, 0.3)).urgent);
    try t.expect(!(try apply(a, &.{ZENIT}, .{ .answers = .{ .p = &.{ 0.1, 0.99 } } }, 0.3)).urgent);
}

test "every failure delivers: a failed request ungates all, keeping why" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for (std.enums.values(decisions.Failure)) |f| {
        const j = try apply(a, &.{ ZENIT, null }, .{ .failed = .{ .failure = f } }, 0.3);
        for (j.verdicts) |v| try t.expectEqual(Disposition.ungated, v.disposition);
        try t.expectEqualStrings(@tagName(f), j.verdicts[0].reason.?.name());
        try t.expectEqualStrings("unknown_recipient", j.verdicts[1].reason.?.name());
        try t.expect(!j.urgent);
    }
}

test "preflight: off, no key, an old daemon, an earlier 401; each delivers ungated without a request" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    defer shutdown();
    setForTest(.{});
    try t.expectEqual(Skip.off, preflight(true).?);
    try t.expectEqualStrings("off", status().mode);
    setForTest(.{ .mode = .openrouter });
    try t.expectEqual(Skip.no_key, preflight(true).?);
    try t.expectEqualStrings("no_key", status().reason_off.?);
    setForTest(.{ .mode = .openrouter, .key = "k" });
    try t.expectEqual(Skip.daemon_too_old, preflight(false).?);
    try t.expect(preflight(true) == null);
    const j = try judge(a, .{ .text = "x", .sender = .{}, .recipients = &.{ZENIT}, .daemon_absorbs = false });
    try t.expectEqual(Disposition.ungated, j.verdicts[0].disposition);
    try t.expect(!j.asked);
    // Nobody known: nothing is asked.
    const u = try judge(a, .{ .text = "x", .sender = .{}, .recipients = &.{null}, .daemon_absorbs = true });
    try t.expectEqualStrings("unknown_recipient", u.verdicts[0].reason.?.name());
    try t.expect(!u.asked);
}

test "a request end to end against a fake endpoint: answers, a timeout delivers in time, a 401 turns the gate off" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    defer shutdown();
    var ub: [96]u8 = undefined;
    {
        var srv: decisions.FakeServer = .{ .fd = -1, .port = 0, .responses = &.{} };
        try srv.start(&.{.{ .body = "{\"answers\":{\"r0\":{\"noul\":0.06},\"r1\":{\"noul\":0.83},\"urgent\":{\"noul\":0.7}}}" }});
        defer srv.stop();
        setForTest(.{ .mode = .openrouter, .key = "k", .url = srv.url(&ub) });
        const j = try judge(a, .{ .text = "please hold the push", .sender = .{ .alias = "me" }, .recipients = &.{ ZENIT, ARCANA }, .daemon_absorbs = true });
        try t.expect(j.asked);
        try t.expectEqual(Disposition.absorbed, j.verdicts[0].disposition);
        try t.expectEqual(Disposition.needed, j.verdicts[1].disposition);
        try t.expect(j.urgent);
        const body = srv.last_body[0..srv.last_len];
        try t.expect(std.mem.indexOf(u8, body, "\"r1\":{\"alias\":\"arcana\"") != null);
        try t.expect(std.mem.indexOf(u8, body, "\"urgent\":{\"type\":\"noul\"") != null);
    }
    {
        var srv: decisions.FakeServer = .{ .fd = -1, .port = 0, .responses = &.{} };
        try srv.start(&.{.{ .body = "{}", .delay_ms = 800 }});
        defer srv.stop();
        setForTest(.{ .mode = .openrouter, .key = "k", .url = srv.url(&ub), .timeout_ms = 200 });
        const before = clock.nowMs();
        const j = try judge(a, .{ .text = "x", .sender = .{}, .recipients = &.{ZENIT}, .daemon_absorbs = true });
        try t.expect(clock.nowMs() - before < 600);
        try t.expectEqualStrings("timeout", j.verdicts[0].reason.?.name());
    }
    {
        var srv: decisions.FakeServer = .{ .fd = -1, .port = 0, .responses = &.{} };
        try srv.start(&.{.{ .status = 401 }});
        defer srv.stop();
        setForTest(.{ .mode = .openrouter, .key = "k", .url = srv.url(&ub) });
        const j = try judge(a, .{ .text = "x", .sender = .{}, .recipients = &.{ZENIT}, .daemon_absorbs = true });
        try t.expectEqualStrings("auth", j.verdicts[0].reason.?.name());
        try t.expectEqual(Skip.auth_off, preflight(true).?);
        try t.expectEqual(@as(?u16, 401), status().off_status);
    }
    // Let the abandoned slow worker end before the leak check.
    const until = clock.nowMs() + 5_000;
    while (decisions.inFlight() > 0 and clock.nowMs() < until) _ = c.usleep(10_000);
}

test "findPeer: an address, an alias, or a federated host/alias" {
    const peers = [_]peermail.PeerInfo{
        .{ .address = "p-1", .alias = "zenit" },
        .{ .address = "dalaran/p-2", .alias = "arcana", .via_host = "dalaran" },
    };
    try t.expectEqualStrings("p-1", findPeer(&peers, "p-1").?.address);
    try t.expectEqualStrings("p-1", findPeer(&peers, "zenit").?.address);
    try t.expectEqualStrings("dalaran/p-2", findPeer(&peers, "dalaran/arcana").?.address);
    try t.expectEqualStrings("dalaran/p-2", findPeer(&peers, "arcana").?.address);
    try t.expect(findPeer(&peers, "nobody") == null);
}

test "the sender's line: absorbed names the explicit read, a failure says it delivered anyway" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try t.expectEqualStrings(" (no action for zenit, p 0.06); readable with peer_read absorbed", try noteFor(a, .{ .disposition = .absorbed, .p = 0.06 }, .absorbed, "zenit", false));
    try t.expectEqualStrings("", try noteFor(a, .{ .disposition = .absorbed, .p = 0.06 }, .refused, "zenit", false));
    try t.expectEqualStrings(" (p 0.83, urgent: wakes it)", try noteFor(a, .{ .disposition = .needed, .p = 0.83 }, .delivered, "arcana", true));
    try t.expectEqualStrings(" (gate failed: timeout)", try noteFor(a, .{ .disposition = .ungated, .reason = .{ .failed = .timeout } }, .delivered, "x", false));
}
