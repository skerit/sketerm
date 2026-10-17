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
//! recipient, its lanes included.
//!
//! Lanes ride the SAME request: per lane candidate `cN` of the message
//! (`peerlanes.candidates`), `lane_cN` asks whether the sender declares
//! its own work there and `done_cN` whether it reports that work ended;
//! at or above `peer_lane_threshold` the scope is declared or released
//! (`LaneVerdict`). A recipient whose lane overlaps one of them is
//! delivered whatever its p (`force`, `GateForce.lane_overlap`). A failed
//! request changes no lane.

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
pub const Force = vocab.GateForce;
pub const LaneAnswer = vocab.LaneAnswer;
pub const Scope = peermail.Scope;

/// The message is cut to this many bytes (UTF-8 kept whole) for the request.
pub const MESSAGE_MAX: usize = 6000;
/// At or above this `urgent` probability a delivered message wakes past
/// dormancy and the loop cap.
pub const URGENT_AT: f64 = 0.6;
/// Where the key comes from when `peer_gate_key` is empty.
pub const KEY_ENV = "OPENROUTER_API_KEY";
/// The global question's id; recipients are `r0`, `r1`, ...
pub const URGENT_ID = "urgent";

/// Why a recipient was not judged (a skip, or the request's failure), or
/// was delivered whatever it was judged (`forced`).
pub const Reason = union(enum) {
    skip: Skip,
    failed: decisions.Failure,
    forced: Force,

    /// The wire name (`gate_reason`); the enums share no member.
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
    /// At or above it a lane candidate is declared (`lane_cN`) or released (`done_cN`).
    lane_threshold: f64 = 0.6,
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
    settings = .{ .mode = cfg.peer_gate, .key = k, .model = m, .url = u, .timeout_ms = cfg.peer_gate_timeout_ms, .threshold = cfg.peer_gate_threshold, .lane_threshold = cfg.peer_lane_threshold };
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

/// Why no request can be made at all; null = the gate can ask.
fn usable() ?Skip {
    if (settings.mode == .off) return .off;
    if (settings.key.len == 0) return .no_key;
    if (off_status != 0) return .auth_off;
    return null;
}

/// Why no recipient is judged for this send; null = ask.
pub fn preflight(daemon_absorbs: bool) ?Skip {
    if (usable()) |s| return s;
    if (!daemon_absorbs) return .daemon_too_old;
    return null;
}

/// Whether lane candidates would be asked about now (the gate is on with
/// a key the endpoint has not refused).
pub fn asksLanes() bool {
    return usable() == null;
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
    /// Its fresh lanes.
    lanes: []const peermail.Lane = &.{},
};

pub fn factsOf(pi: peermail.PeerInfo) PeerFacts {
    return .{ .alias = if (pi.alias.len > 0) pi.alias else pi.address, .address = pi.address, .cwd = pi.cwd, .subject = pi.subject, .note = pi.note, .lanes = pi.lanes };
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

/// Scopes as the model reads them (`repo` or `repo/path`); null for none.
fn scopeNames(a: std.mem.Allocator, scopes: anytype) !?[]const []const u8 {
    if (scopes.len == 0) return null;
    const out = try a.alloc([]const u8, scopes.len);
    for (scopes, out) |s, *o| o.* = try std.fmt.allocPrint(a, "{f}", .{if (@TypeOf(s) == Scope) s else s.scope()});
    return out;
}

const SenderState = struct {
    alias: []const u8,
    subject: ?[]const u8 = null,
    note: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    lanes: ?[]const []const u8 = null,
};

/// One recipient as the model sees it.
const RecipientState = struct {
    alias: []const u8,
    cwd: ?[]const u8 = null,
    subject: ?[]const u8 = null,
    note: ?[]const u8 = null,
    /// The repositories and directories it said it changes (`repo/path`).
    lanes: ?[]const []const u8 = null,
};

/// The request's `state`: the message (cut), the sender, the message it
/// answers when known, the judged recipients as `r0`, `r1`, ... and the
/// lane candidates as `c0`, `c1`, ... (`repo/path`).
pub fn stateJson(a: std.mem.Allocator, text: []const u8, sender: PeerFacts, replying_to: ?[]const u8, recipients: []const PeerFacts, candidates: []const Scope) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    const o: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    try w.print("{{\"message\":{f},\"sender\":{f}", .{
        std.json.fmt(peermail.utf8Prefix(text, MESSAGE_MAX), o),
        std.json.fmt(SenderState{ .alias = if (sender.alias.len > 0) sender.alias else sender.address, .subject = opt(sender.subject), .note = opt(sender.note), .cwd = opt(sender.cwd), .lanes = try scopeNames(a, sender.lanes) }, o),
    });
    if (replying_to) |r| try w.print(",\"replying_to\":{f}", .{std.json.fmt(peermail.utf8Prefix(r, MESSAGE_MAX), o)});
    if (recipients.len > 0) {
        try w.writeAll(",\"recipients\":{");
        for (recipients, 0..) |r, i| {
            if (i > 0) try w.writeAll(",");
            try w.print("\"r{d}\":{f}", .{ i, std.json.fmt(RecipientState{ .alias = r.alias, .cwd = opt(r.cwd), .subject = opt(r.subject), .note = opt(r.note), .lanes = try scopeNames(a, r.lanes) }, o) });
        }
        try w.writeAll("}");
    }
    if (candidates.len > 0) {
        try w.writeAll(",\"candidates\":{");
        for (candidates, 0..) |s, i| {
            if (i > 0) try w.writeAll(",");
            try w.print("\"c{d}\":{f}", .{ i, std.json.fmt(try std.fmt.allocPrint(a, "{f}", .{s}), .{}) });
        }
        try w.writeAll("}");
    }
    try w.writeAll("}");
    return aw.written();
}

/// What one request asks: `recipients` questions `r0..` then `urgent`
/// (none of them when 0), then per lane candidate `lane_cN` and, unless
/// `lane_only` (a note), `done_cN`.
pub const Asked = struct {
    recipients: usize = 0,
    candidates: usize = 0,
    lane_only: bool = false,

    /// Where the lane answers start in the answers.
    fn laneBase(self: Asked) usize {
        return if (self.recipients > 0) self.recipients + 1 else 0;
    }

    fn perCandidate(self: Asked) usize {
        return if (self.lane_only) 1 else 2;
    }

    fn count(self: Asked) usize {
        return self.laneBase() + self.candidates * self.perCandidate();
    }
};

/// The questions of `asked`, in answer order.
pub fn questions(a: std.mem.Allocator, asked: Asked) ![]decisions.Question {
    const out = try a.alloc(decisions.Question, asked.count());
    const n = asked.recipients;
    for (0..n) |i| {
        const r = try std.fmt.allocPrint(a, "r{d}", .{i});
        out[i] = .{
            .id = r,
            .instructions = try std.fmt.allocPrint(a, "Does `message` need `recipients.{s}` to act, answer, decide, stop, wait, or change its own work, given what `recipients.{s}` works on?", .{ r, r }),
            .when_true = "It asks this recipient something, tells it to do or not do something, or reports a change that breaks, blocks, unblocks or must be adopted by this recipient's own work.",
            .when_false = "It is only a report, announcement, thanks or acknowledgement, or it concerns work this recipient does not touch.",
        };
    }
    if (n > 0) out[n] = .{
        .id = URGENT_ID,
        .instructions = "Does `message` ask its recipients to stop, hold back, or not do something right now?",
        .when_true = "It asks to stop, hold, wait before, or not do something immediately.",
        .when_false = "It asks for nothing to stop or be held right now.",
    };
    var k = asked.laneBase();
    for (0..asked.candidates) |i| {
        out[k] = .{
            .id = try std.fmt.allocPrint(a, "lane_c{d}", .{i}),
            .instructions = try std.fmt.allocPrint(a, "Does `message` say the sender is starting or currently doing work that changes `candidates.c{d}`?", .{i}),
            .when_true = "It declares the sender's own current or upcoming work in that repository or directory.",
            .when_false = "It only mentions it, asks about it, reports someone else's work, or reports the sender's work there as finished.",
        };
        k += 1;
        if (asked.lane_only) continue;
        out[k] = .{
            .id = try std.fmt.allocPrint(a, "done_c{d}", .{i}),
            .instructions = try std.fmt.allocPrint(a, "Does `message` say the sender finished, landed, pushed, merged or dropped its work in `candidates.c{d}`?", .{i}),
            .when_true = "It reports the sender's own work there as landed, merged, pushed, done or abandoned.",
            .when_false = "It does not report the end of the sender's own work there.",
        };
        k += 1;
    }
    return out;
}

// ── the judgement ────────────────────────────────────────────────

pub const Verdict = struct {
    disposition: Disposition,
    /// The model's probability that the recipient needs it.
    p: ?f64 = null,
    reason: ?Reason = null,
};

/// What the gate made of one lane candidate.
pub const LaneVerdict = struct {
    scope: Scope,
    answer: LaneAnswer,
    /// `lane_cN`: the sender declares its work there.
    lane_p: f64,
    /// `done_cN`: the sender's work there ended; null for a note.
    done_p: ?f64 = null,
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
    /// One per lane candidate when the request answered; empty otherwise.
    lanes: []const LaneVerdict = &.{},
    /// Why candidates were given and no lane changes: the request failed,
    /// or the gate cannot ask.
    lanes_failed: ?Reason = null,

    /// The scopes it declared (`.declared`) or released (`.released`).
    pub fn scopes(self: Judgement, a: std.mem.Allocator, answer: LaneAnswer) ![]const Scope {
        var out: std.ArrayList(Scope) = .empty;
        for (self.lanes) |l| if (l.answer == answer) try out.append(a, l.scope);
        return out.items;
    }

    /// One of `lanes` overlaps a scope it declared or released.
    pub fn touches(self: Judgement, lanes: []const peermail.Lane) bool {
        for (lanes) |l| for (self.lanes) |lv| {
            if (lv.answer != .mentioned and lv.scope.overlaps(l.scope())) return true;
        };
        return false;
    }
};

pub const Input = struct {
    text: []const u8,
    sender: PeerFacts,
    replying_to: ?[]const u8 = null,
    /// One per recipient; null = the peer list does not know it.
    recipients: []const ?PeerFacts,
    /// The daemon keeps absorbed mail (`peerclient.Peer.absorbs`).
    daemon_absorbs: bool,
    /// The message's lane candidates (`peerlanes.candidates`).
    candidates: []const Scope = &.{},
    /// A note: only `lane_cN` is asked, and no recipient.
    lane_only: bool = false,
};

fn every(a: std.mem.Allocator, n: usize, reason: Reason) ![]Verdict {
    const out = try a.alloc(Verdict, n);
    for (out) |*v| v.* = .{ .disposition = .ungated, .reason = reason };
    return out;
}

/// Ask once for all known recipients and lane candidates and decide each;
/// never fails closed, and a failure changes no lane.
pub fn judge(a: std.mem.Allocator, in: Input) !Judgement {
    const skip: ?Skip = if (in.lane_only) .off else preflight(in.daemon_absorbs);
    var known: std.ArrayList(PeerFacts) = .empty;
    if (skip == null) for (in.recipients) |r| if (r) |f| try known.append(a, f);
    const lane_skip = usable();
    const candidates: []const Scope = if (lane_skip == null) in.candidates else &.{};
    const asked: Asked = .{ .recipients = known.items.len, .candidates = candidates.len, .lane_only = in.lane_only };
    const unasked: Reason = .{ .skip = skip orelse .unknown_recipient };
    if (asked.count() == 0) return .{
        .verdicts = try every(a, in.recipients.len, unasked),
        .lanes_failed = if (in.candidates.len > 0) .{ .skip = lane_skip orelse .off } else null,
    };
    const started = clock.nowMs();
    const deadline = started + settings.timeout_ms;
    const outcome: decisions.Outcome = blk: {
        const job = decisions.Job.start(.{
            .url = settings.url,
            .key = settings.key,
            .model = settings.model,
            .state_json = try stateJson(a, in.text, in.sender, in.replying_to, known.items, candidates),
            .questions = try questions(a, asked),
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
    var j: Judgement = if (asked.recipients > 0)
        try apply(a, in.recipients, outcome, settings.threshold)
    else
        .{ .verdicts = try every(a, in.recipients.len, unasked) };
    switch (outcome) {
        .failed => |f| if (in.candidates.len > 0) {
            j.lanes_failed = .{ .failed = f.failure };
        },
        .answers => |ans| j.lanes = try laneVerdicts(a, candidates, ans.p[asked.laneBase()..], in.lane_only, settings.lane_threshold),
    }
    j.asked = true;
    j.elapsed_ms = clock.nowMs() - started;
    return j;
}

/// Decide each candidate from its answers (`lane_cN`, then `done_cN`
/// unless `lane_only`): the larger probability at or above `threshold`
/// wins, a tie declares.
pub fn laneVerdicts(a: std.mem.Allocator, candidates: []const Scope, p: []const f64, lane_only: bool, threshold: f64) ![]const LaneVerdict {
    const out = try a.alloc(LaneVerdict, candidates.len);
    const step: usize = if (lane_only) 1 else 2;
    for (candidates, out, 0..) |s, *o, i| {
        const lane_p = p[i * step];
        const done_p: ?f64 = if (lane_only) null else p[i * step + 1];
        const done = done_p orelse 0;
        o.* = .{
            .scope = s,
            .lane_p = lane_p,
            .done_p = done_p,
            .answer = if (lane_p >= threshold and lane_p >= done) .declared else if (done >= threshold) .released else .mentioned,
        };
    }
    return out;
}

/// Deliver every recipient whose lane overlaps a scope `j` declared or
/// released, whatever its p (`Force.lane_overlap`).
/// @return how many verdicts it changed.
pub fn force(j: *Judgement, recipients: []const ?PeerFacts) usize {
    var n: usize = 0;
    for (recipients, j.verdicts) |r, *v| {
        const f = r orelse continue;
        if (!j.touches(f.lanes)) continue;
        v.* = .{ .disposition = .forced, .p = v.p, .reason = .{ .forced = .lane_overlap } };
        n += 1;
    }
    // A forced delivery can make an urgent message urgent after all.
    if (n > 0) if (j.urgent_p) |u| {
        j.urgent = u >= URGENT_AT;
    };
    return n;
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
        .forced => std.fmt.allocPrint(a, " (delivered: its lane overlaps{s})", .{if (urgent) ", urgent: wakes it" else ""}),
        .ungated => if (v.reason) |r| switch (r) {
            .failed => std.fmt.allocPrint(a, " (gate failed: {s})", .{r.name()}),
            .skip, .forced => std.fmt.allocPrint(a, " (gate skipped: {s})", .{r.name()}),
        } else "",
    };
}

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;

const ZENIT: PeerFacts = .{ .alias = "zenit", .address = "p-1", .cwd = "/w/zenit", .subject = "CMS" };
const ARCANA: PeerFacts = .{ .alias = "arcana", .address = "p-2", .cwd = "/w/arcana", .note = "landing M015", .lanes = &.{.{ .repo = "zenit-cms" }} };

test "the state carries the cut message, the sender, the reply and r0.. with empty facts left out" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const long = try a.alloc(u8, MESSAGE_MAX + 500);
    @memset(long, 'x');
    const s = try stateJson(a, long, .{ .alias = "me", .cwd = "/w/me", .lanes = &.{.{ .repo = "sketerm", .path = "src/mux" }} }, "the question", &.{ ZENIT, ARCANA }, &.{ .{ .repo = "zenit-cms" }, .{ .repo = "sketerm", .path = "src/ipc" } });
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
    try t.expectEqualStrings("zenit-cms", rs.get("r1").?.object.get("lanes").?.array.items[0].string);
    try t.expect(rs.get("r0").?.object.get("lanes") == null);
    try t.expectEqualStrings("sketerm/src/mux", v.object.get("sender").?.object.get("lanes").?.array.items[0].string);
    const cs = v.object.get("candidates").?.object;
    try t.expectEqualStrings("zenit-cms", cs.get("c0").?.string);
    try t.expectEqualStrings("sketerm/src/ipc", cs.get("c1").?.string);
    const none = try stateJson(a, "hi", .{ .address = "p-9" }, null, &.{ZENIT}, &.{});
    const nv = try std.json.parseFromSliceLeaky(std.json.Value, a, none, .{});
    try t.expect(nv.object.get("replying_to") == null);
    try t.expect(nv.object.get("candidates") == null);
    try t.expectEqualStrings("p-9", nv.object.get("sender").?.object.get("alias").?.string);
}

test "one question per recipient named r0.., then urgent, then lane_cN and done_cN per candidate, with the measured wording" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const qs = try questions(a, .{ .recipients = 2 });
    try t.expectEqual(@as(usize, 3), qs.len);
    try t.expectEqualStrings("r0", qs[0].id);
    try t.expectEqualStrings("r1", qs[1].id);
    try t.expectEqualStrings(URGENT_ID, qs[2].id);
    try t.expect(std.mem.indexOf(u8, qs[1].instructions, "`recipients.r1` to act, answer, decide, stop, wait, or change its own work, given what `recipients.r1` works on?") != null);
    const lq = try questions(a, .{ .recipients = 1, .candidates = 2 });
    try t.expectEqual(@as(usize, 6), lq.len);
    try t.expectEqualStrings("lane_c0", lq[2].id);
    try t.expectEqualStrings("done_c0", lq[3].id);
    try t.expectEqualStrings("done_c1", lq[5].id);
    try t.expectEqualStrings("Does `message` say the sender is starting or currently doing work that changes `candidates.c1`?", lq[4].instructions);
    try t.expectEqualStrings("Does `message` say the sender finished, landed, pushed, merged or dropped its work in `candidates.c0`?", lq[3].instructions);
    // Lanes only (no known recipient): no urgent; a note: no done_cN.
    const only = try questions(a, .{ .candidates = 1 });
    try t.expectEqual(@as(usize, 2), only.len);
    try t.expectEqualStrings("lane_c0", only[0].id);
    const note = try questions(a, .{ .candidates = 2, .lane_only = true });
    try t.expectEqual(@as(usize, 2), note.len);
    try t.expectEqualStrings("lane_c1", note[1].id);
}

test "lane answers: the larger at or above the threshold wins, a tie declares; a note has only lane_cN" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cs = [_]Scope{ .{ .repo = "a" }, .{ .repo = "b" }, .{ .repo = "c" }, .{ .repo = "d" }, .{ .repo = "e" } };
    const v = try laneVerdicts(a, &cs, &.{ 0.6, 0.1, 0.2, 0.9, 0.59, 0.59, 0.8, 0.8, 0.7, 0.9 }, false, 0.6);
    try t.expectEqual(LaneAnswer.declared, v[0].answer);
    try t.expectEqual(LaneAnswer.released, v[1].answer);
    try t.expectEqual(LaneAnswer.mentioned, v[2].answer);
    try t.expectEqual(LaneAnswer.declared, v[3].answer);
    try t.expectEqual(LaneAnswer.released, v[4].answer);
    try t.expectEqual(@as(?f64, 0.9), v[1].done_p);
    const n = try laneVerdicts(a, cs[0..2], &.{ 0.7, 0.2 }, true, 0.6);
    try t.expectEqual(LaneAnswer.declared, n[0].answer);
    try t.expectEqual(LaneAnswer.mentioned, n[1].answer);
    try t.expect(n[0].done_p == null);
}

test "force: a recipient whose lane overlaps a declared or released scope is delivered, a sibling or a mention is not" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const holder: PeerFacts = .{ .alias = "arcana", .lanes = &.{.{ .repo = "zenit-cms", .path = "src/views" }} };
    const sibling: PeerFacts = .{ .alias = "bob", .lanes = &.{.{ .repo = "sketerm", .path = "src/mu" }} };
    const mentioned: PeerFacts = .{ .alias = "carl", .lanes = &.{.{ .repo = "zenit" }} };
    const rs = [_]?PeerFacts{ holder, sibling, mentioned, null };
    var j = try apply(a, &rs, .{ .answers = .{ .p = &.{ 0.05, 0.05, 0.05, 0 } } }, 0.3);
    j.lanes = &.{
        .{ .scope = .{ .repo = "zenit-cms" }, .answer = .declared, .lane_p = 0.9 },
        .{ .scope = .{ .repo = "sketerm", .path = "src/mux" }, .answer = .released, .lane_p = 0.1, .done_p = 0.9 },
        .{ .scope = .{ .repo = "zenit" }, .answer = .mentioned, .lane_p = 0.1, .done_p = 0.1 },
    };
    try t.expectEqual(@as(usize, 1), force(&j, &rs));
    try t.expectEqual(Disposition.forced, j.verdicts[0].disposition);
    try t.expectEqualStrings("lane_overlap", j.verdicts[0].reason.?.name());
    try t.expectEqual(@as(?f64, 0.05), j.verdicts[0].p);
    try t.expectEqual(Disposition.absorbed, j.verdicts[1].disposition);
    try t.expectEqual(Disposition.absorbed, j.verdicts[2].disposition);
    try t.expectEqual(Disposition.ungated, j.verdicts[3].disposition);
    try t.expectEqual(@as(usize, 1), (try j.scopes(a, .released)).len);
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

test "lanes ride the one request: candidates with no recipient to judge still ask; a failure changes no lane; the gate off asks nothing" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    defer shutdown();
    var ub: [96]u8 = undefined;
    const cands = [_]Scope{ .{ .repo = "zenit-cms" }, .{ .repo = "sketerm", .path = "src/mux" } };
    {
        var srv: decisions.FakeServer = .{ .fd = -1, .port = 0, .responses = &.{} };
        try srv.start(&.{.{ .body = "{\"answers\":{\"r0\":{\"noul\":0.05},\"urgent\":{\"noul\":0.0},\"lane_c0\":{\"noul\":0.92},\"done_c0\":{\"noul\":0.04},\"lane_c1\":{\"noul\":0.1},\"done_c1\":{\"noul\":0.88}}}" }});
        defer srv.stop();
        setForTest(.{ .mode = .openrouter, .key = "k", .url = srv.url(&ub) });
        var j = try judge(a, .{ .text = "taking zenit-cms; landed src/mux", .sender = .{ .alias = "me" }, .recipients = &.{ARCANA}, .daemon_absorbs = true, .candidates = &cands });
        try t.expect(j.asked);
        try t.expectEqual(Disposition.absorbed, j.verdicts[0].disposition);
        try t.expectEqual(LaneAnswer.declared, j.lanes[0].answer);
        try t.expectEqual(LaneAnswer.released, j.lanes[1].answer);
        try t.expectEqual(@as(usize, 1), force(&j, &.{ARCANA}));
        try t.expectEqual(Disposition.forced, j.verdicts[0].disposition);
        const body = srv.last_body[0..srv.last_len];
        try t.expect(std.mem.indexOf(u8, body, "\"candidates\":{\"c0\":\"zenit-cms\",\"c1\":\"sketerm/src/mux\"}") != null);
        try t.expect(std.mem.indexOf(u8, body, "\"done_c1\":{\"type\":\"noul\"") != null);
    }
    {
        // An unknown recipient only: the lanes are still asked, without urgent.
        var srv: decisions.FakeServer = .{ .fd = -1, .port = 0, .responses = &.{} };
        try srv.start(&.{.{ .body = "{\"answers\":{\"lane_c0\":{\"noul\":0.7},\"done_c0\":{\"noul\":0.1},\"lane_c1\":{\"noul\":0.2},\"done_c1\":{\"noul\":0.2}}}" }});
        defer srv.stop();
        setForTest(.{ .mode = .openrouter, .key = "k", .url = srv.url(&ub) });
        const j = try judge(a, .{ .text = "taking zenit-cms", .sender = .{}, .recipients = &.{null}, .daemon_absorbs = true, .candidates = &cands });
        try t.expect(j.asked);
        try t.expectEqualStrings("unknown_recipient", j.verdicts[0].reason.?.name());
        try t.expectEqual(LaneAnswer.declared, j.lanes[0].answer);
        try t.expectEqual(LaneAnswer.mentioned, j.lanes[1].answer);
        const body = srv.last_body[0..srv.last_len];
        try t.expect(std.mem.indexOf(u8, body, "\"urgent\"") == null);
    }
    {
        // The endpoint answers an error: delivered, and no lane decided.
        var srv: decisions.FakeServer = .{ .fd = -1, .port = 0, .responses = &.{} };
        try srv.start(&.{ .{ .status = 500 }, .{ .status = 500 } });
        defer srv.stop();
        setForTest(.{ .mode = .openrouter, .key = "k", .url = srv.url(&ub) });
        const j = try judge(a, .{ .text = "taking zenit-cms", .sender = .{}, .recipients = &.{ARCANA}, .daemon_absorbs = true, .candidates = &cands });
        try t.expectEqual(@as(usize, 0), j.lanes.len);
        try t.expectEqualStrings("http", j.lanes_failed.?.name());
        try t.expectEqual(Disposition.ungated, j.verdicts[0].disposition);
    }
    // Off: nothing asked, the candidates say why.
    setForTest(.{});
    const off = try judge(a, .{ .text = "x", .sender = .{}, .recipients = &.{ARCANA}, .daemon_absorbs = true, .candidates = &cands });
    try t.expect(!off.asked);
    try t.expectEqualStrings("off", off.lanes_failed.?.name());
    const until = clock.nowMs() + 5_000;
    while (decisions.inFlight() > 0 and clock.nowMs() < until) _ = c.usleep(10_000);
}
