//! `sketerm peer list|send|read|subject|note|alias`: any program is a peer
//! by running this, a client of the same `peer_*` frames the MCP server
//! speaks (`peerclient.Peer`, no wire of its own). `read --follow`
//! registers a durable address (`n-`, from its name, which it asks for as
//! its alias) and prints each incoming message as it arrives (one JSON
//! line with `--json`), acknowledging it only once the line is written;
//! lines it reads on its stdin are sent from that address. `subject` and
//! `alias` set what a session works on and the name it is reached by:
//! inside an assistant session they find that session's own servers the
//! way `sketerm mcp hook` does and post a presence line; `subject --name`
//! sets it on the broker by alias or address. `note` sets a live peer's
//! own note on the broker, by `--name` or this session's own address. It
//! is also the one home of how a peer list entry reads, for this CLI and
//! the `peer_list` tool alike (`listLine`, `writeList`).

const std = @import("std");
const c = @import("../c.zig").c;
const fdio = @import("../util/fdio.zig");
const platform = @import("../util/platform.zig");
const clock = @import("../util/clock.zig");
const Backoff = @import("../util/backoff.zig").Backoff;
const env = @import("../util/env.zig");
const vocab = @import("../agent/vocab.zig");
const peeraddr = @import("peeraddr.zig");
const agentpush = @import("agentpush.zig");
const muxclient = @import("../mux/client.zig");
const peerclient = @import("../mux/peerclient.zig");
const agentwait = @import("agentwait.zig");
const mcp_hook = @import("mcp_hook.zig");
const peermail = peerclient.peermail;
const peerwake = @import("../mux/peerwake.zig");
const numtext = @import("../util/numtext.zig");
const peer_setup = @import("peer_setup.zig");

/// The argv word that selects this command (`sketerm peer`, `sketerm mcp peer`).
pub const SUBCOMMAND = "peer";
/// The registered app of a CLI peer that declares none.
pub const APP_DEFAULT = "cli";
/// The name when no `--name` is given (the precedence's explicit rule).
pub const ENV_NAME = "SKETERM_PEER_NAME";
pub const REPLY_MS: i64 = 10_000;
/// A one-shot read takes what arrives until this long passes with nothing.
const READ_QUIET_MS: i64 = 300;
const RECONNECT = Backoff{ .min_ms = 1_000, .max_ms = 60_000 };
/// Longest line a follower reads on its stdin (a message plus its JSON).
const STDIN_LINE_MAX: usize = peermail.PEER_TEXT_MAX * 6 + 1024;

// ── one peer list entry, for every surface ──────────────────────

/// One peer as `peer_list` and `sketerm peer list --json` report it.
pub const ListLine = struct {
    address: []const u8,
    /// The name to send to; absent when it has none.
    alias: ?[]const u8 = null,
    host: ?[]const u8 = null,
    app: ?[]const u8 = null,
    state: []const u8,
    /// Its session gets no pushed messages: mail waits for its next turn
    /// or `peer_read`. Absent when it is pushed to, or not known.
    polls: ?bool = null,
    /// No server of it is live, but its session runs (its hooks report):
    /// its MCP server is down. Absent otherwise.
    no_mcp: ?bool = null,
    /// Absent while the state is unknown.
    attention: ?[]const u8 = null,
    /// What its session runs besides its main turn, read off its screen by
    /// its daemon; absent when nothing runs or it is not read.
    work: ?vocab.PeerWork = null,
    live: bool,
    pending: u32,
    last_seen_ms: i64,
    model: ?[]const u8 = null,
    /// What it works on, set by its user; absent when none.
    subject: ?[]const u8 = null,
    /// What it says it is doing, set by its own assistant; absent when
    /// none or stale.
    note: ?[]const u8 = null,
    /// When the note was set (wall ms); absent with it.
    note_ms: ?i64 = null,
    /// Its known facts (`data/agents/facts.json` names).
    facts: ?std.json.Value = null,
    self: ?bool = null,
    cwd: ?[]const u8 = null,
    pid: ?i32 = null,
    durable: ?bool = null,
    name_taken: ?bool = null,
    last_notification: ?[]const u8 = null,
    /// Federation: the host whose link it is reached through.
    via_host: ?[]const u8 = null,
    /// Federation: that link's state.
    link: ?[]const u8 = null,
    /// Federation: why that link is not up (`HostLine.why`).
    link_why: ?[]const u8 = null,
};

/// One federated host as `peer_list` and `sketerm peer list --json` report it.
pub const HostLine = struct {
    host: []const u8,
    link: []const u8,
    last_seen_ms: i64,
    /// Why the link is not up, and what said so; absent while it is.
    why: ?[]const u8 = null,
    detail: ?[]const u8 = null,
    /// The next dial is due in this many ms; absent when none waits here.
    retry_in_ms: ?i64 = null,
    /// A redial is under way (why is the last failure's).
    redialing: ?bool = null,
};

pub fn hostLine(h: peermail.HostInfo) HostLine {
    return .{
        .host = h.host,
        .link = @tagName(h.link),
        .last_seen_ms = h.last_seen_ms,
        .why = if (h.why) |w| @tagName(w) else null,
        .detail = nonEmpty(h.detail),
        .retry_in_ms = if (h.retry_in_ms > 0) h.retry_in_ms else null,
        .redialing = if (h.redialing) true else null,
    };
}

/// Why a host's link is not up, as every text surface reads it: the
/// reason, what said so, and when it is dialed again (nothing while up).
pub fn writeWhy(w: *std.Io.Writer, h: peermail.HostInfo) !void {
    const why = h.why orelse return;
    try w.writeAll(why.label());
    if (h.detail.len > 0) try w.print(": {s}", .{h.detail});
    var buf: [48]u8 = undefined;
    if (h.redialing) try w.writeAll("; redialing now") else if (h.retry_in_ms > 0) try w.print("; retry in {s}", .{clock.span(&buf, h.retry_in_ms, .short)});
}

/// One line: the host (or "the hub" before it said hello), its link
/// state and why it is not up (or why an up link is suspect: flapping),
/// and when it was last heard from then.
pub fn writeHostText(w: *std.Io.Writer, h: peermail.HostInfo) !void {
    try w.print("host {s}: link {s}", .{ if (h.host.len > 0) h.host else "(the hub, not heard from yet)", @tagName(h.link) });
    if (h.why != null) {
        try w.writeAll(" (");
        try writeWhy(w, h);
        try w.writeAll(")");
    }
    switch (h.link) {
        .up => {},
        .down, .unsupported => {
            var buf: [clock.ISO_LEN]u8 = undefined;
            if (h.last_seen_ms > 0) if (clock.isoLocal(&buf, h.last_seen_ms)) |iso| try w.print(", last heard {s}", .{iso});
        },
    }
}

fn nonEmpty(s: []const u8) ?[]const u8 {
    return if (s.len > 0) s else null;
}

pub fn listLine(pi: peermail.PeerInfo, is_self: bool, detail: bool) ListLine {
    var l: ListLine = .{
        .address = pi.address,
        .alias = nonEmpty(pi.alias),
        .host = nonEmpty(pi.host),
        .app = nonEmpty(pi.app),
        .state = @tagName(pi.state),
        .attention = if (pi.state.attention()) |at| @tagName(at) else null,
        .work = if (pi.work) |wk| (if (pi.live and !wk.isEmpty()) wk else null) else null,
        .live = pi.live,
        .polls = if (pi.live and pi.polls) true else null,
        .no_mcp = if (!pi.live and pi.no_mcp) true else null,
        .pending = pi.pending,
        .last_seen_ms = pi.last_seen_ms,
        .model = nonEmpty(pi.model),
        .subject = nonEmpty(pi.subject),
        .note = nonEmpty(pi.note),
        .note_ms = if (pi.note.len > 0) pi.note_ms else null,
        .cwd = nonEmpty(pi.cwd),
        .facts = pi.facts,
        .self = if (is_self) true else null,
        .via_host = nonEmpty(pi.via_host),
        .link = if (pi.link) |k| @tagName(k) else null,
        .link_why = if (pi.link_why) |w| (if (pi.link != null and pi.link.? != .up) @tagName(w) else null) else null,
    };
    if (detail) {
        l.pid = pi.pid;
        l.durable = pi.durable;
        l.name_taken = pi.name_taken;
        l.last_notification = nonEmpty(pi.last_notification);
    }
    return l;
}

/// The session the list is read from, for its one `you:` line.
pub const SelfLine = struct { address: []const u8, alias: []const u8 = "", durable: bool, name_taken: bool };

/// A note older than this shows its age in the list text.
const NOTE_AGE_SHOWN_MS: i64 = 3_600_000;

/// `  note: TEXT` (or `  note 2h ago: TEXT` once it is an hour old); nothing without one.
fn writeNote(w: *std.Io.Writer, pi: peermail.PeerInfo, now_ms: i64) !void {
    if (pi.note.len == 0) return;
    var buf: [48]u8 = undefined;
    if (pi.note_ms > 0 and now_ms - pi.note_ms >= NOTE_AGE_SHOWN_MS)
        try w.print("  note {s}: {s}", .{ clock.ago(&buf, now_ms, pi.note_ms, .short), pi.note })
    else
        try w.print("  note: {s}", .{pi.note});
}

/// Whether `pi` is worth a row: a gone address with nothing pending and
/// no subject is only counted.
fn listed(pi: peermail.PeerInfo) bool {
    return pi.state != .gone or pi.no_mcp or pi.pending > 0 or pi.subject.len > 0;
}

/// The value of `field` most rows share, for the line that says it once;
/// "" when no two do.
fn common(peers: []const peermail.PeerInfo, self: ?SelfLine, detail: bool, comptime field: []const u8) []const u8 {
    var best: []const u8 = "";
    var most: usize = 1;
    for (peers) |pi| {
        const v = @field(pi, field);
        if (v.len == 0 or std.mem.eql(u8, v, best) or !hasRow(pi, self, detail)) continue;
        var n: usize = 0;
        for (peers) |o| {
            if (hasRow(o, self, detail) and std.mem.eql(u8, @field(o, field), v)) n += 1;
        }
        if (n > most) {
            most = n;
            best = v;
        }
    }
    return best;
}

fn isSelf(pi: peermail.PeerInfo, self: ?SelfLine) bool {
    return if (self) |s| std.mem.eql(u8, pi.address, s.address) else false;
}

/// What a row is called: its alias, else its address.
fn label(pi: peermail.PeerInfo) []const u8 {
    return if (pi.alias.len > 0) pi.alias else pi.address;
}

/// Whether `pi` runs, as far as its host knows.
fn runs(pi: peermail.PeerInfo) bool {
    return pi.state != .gone or pi.no_mcp;
}

/// Whether `pi` has a row of its own; the gone share a line without `detail`.
fn hasRow(pi: peermail.PeerInfo, self: ?SelfLine, detail: bool) bool {
    return !isSelf(pi, self) and listed(pi) and (detail or runs(pi));
}

/// The host part of `pi`'s address, "" for a peer of the reader's host.
fn hostOf(pi: peermail.PeerInfo) []const u8 {
    return if (std.mem.indexOfScalar(u8, pi.address, '/')) |i| pi.address[0..i] else "";
}

/// Whether the subject tells more than the alias, which is mostly made of
/// it: `kozze` or `kozze-1` for "Kozze".
fn subjectTells(pi: peermail.PeerInfo) bool {
    if (pi.subject.len == 0) return false;
    var sb: [peeraddr.SLUG_MAX]u8 = undefined;
    const slug = peeraddr.slugify(&sb, pi.subject) orelse return true;
    const rest = std.mem.cutPrefix(u8, pi.alias, slug) orelse return true;
    if (rest.len == 0) return false;
    _ = std.fmt.parseInt(u32, std.mem.cutPrefix(u8, rest, "-") orelse return true, 10) catch return true;
    return false;
}

/// The whole list as compact text, for the `peer_list` tool and `sketerm peer
/// list` alike. It is read by assistants, who pay for every word: what most
/// rows share is said once, and a row holds what differs. First the reader
/// (`self`, with the state the others see it in), then the peers that run,
/// by host, each with its alias (unique, so no address; the address where it
/// has none), one state word, `ctx` (the context the wake rule judges,
/// `peerwake.contextOf`), what is unlike the others, and its note. The gone
/// ones share a line, the latest first, and the links are named only while
/// one is not up. Rate limits and cost stay in the JSON. `detail` gives every
/// peer a row, with its address, subject and pid.
pub fn writeList(arena: std.mem.Allocator, w: *std.Io.Writer, peers: []const peermail.PeerInfo, hosts: []const peermail.HostInfo, self: ?SelfLine, now_ms: i64, detail: bool) !void {
    if (self) |s| {
        try w.print("you: {s}", .{if (s.alias.len > 0) s.alias else if (s.address.len > 0) s.address else "(not registered yet)"});
        if (detail and s.alias.len > 0) try w.print(" ({s})", .{s.address});
        if (s.name_taken) try w.writeAll(" (the name it asked for is taken)");
        try writeSeenAs(w, peers, s);
        for (peers) |pi| if (isSelf(pi, self)) try writeNote(w, pi, now_ms);
        try w.writeAll("\n");
    }
    const usual: Usual = .{
        .app = common(peers, self, detail, "app"),
        .model = common(peers, self, detail, "model"),
        .cwd = common(peers, self, detail, "cwd"),
    };
    try usual.write(w);

    // The hosts in the order their first peer has, the reader's own first.
    var groups: std.ArrayList([]const u8) = .empty;
    try groups.append(arena, "");
    var others = false;
    for (peers) |pi| {
        if (isSelf(pi, self)) continue;
        others = true;
        const h = hostOf(pi);
        for (groups.items) |g| {
            if (std.mem.eql(u8, g, h)) break;
        } else try groups.append(arena, h);
    }
    if (!others) try w.writeAll("no other peers\n");
    for (groups.items) |g| {
        var head = false;
        for (peers) |pi| {
            if (!hasRow(pi, self, detail) or !std.mem.eql(u8, hostOf(pi), g)) continue;
            if (!head and groups.items.len > 1) {
                try w.writeAll(if (g.len > 0) g else "here");
                if (pi.link) |k| if (k != .up) {
                    try w.print(" (link {s}", .{@tagName(k)});
                    if (pi.link_why) |why| try w.print(": {s}", .{why.label()});
                    try w.writeAll(")");
                };
                try w.writeAll(":\n");
            }
            head = true;
            if (groups.items.len > 1) try w.writeAll("  ");
            try writeRow(w, pi, usual, now_ms, detail or sharesLabel(peers, pi));
        }
    }
    try writeGone(arena, w, peers, self, now_ms, detail);
    try writeLinks(w, hosts, now_ms);
    // The state comes only from a peer's own hooks; on a host whose client
    // config never got them, every peer there reads unknown.
    var unknown = false;
    var polling = false;
    var running_no_mcp = false;
    for (peers) |pi| {
        if (isSelf(pi, self)) continue;
        if (pi.live and pi.state == .unknown) unknown = true;
        if (pi.live and pi.polls) polling = true;
        if (!pi.live and pi.no_mcp) running_no_mcp = true;
    }
    if (unknown) try w.writeAll("unknown = its client sends no presence: run `sketerm mcp setup` on its host, for the config dir it runs with\n");
    if (polling) try w.writeAll(POLLS_LINE ++ "\n");
    if (running_no_mcp) try w.writeAll(NO_MCP_LINE ++ "\n");
}

/// What most rows share; "" = nothing.
const Usual = struct {
    app: []const u8,
    model: []const u8,
    cwd: []const u8,

    fn write(self: Usual, w: *std.Io.Writer) !void {
        var cb: [512]u8 = undefined;
        var n: usize = 0;
        for ([_][]const u8{ self.app, self.model, if (self.cwd.len > 0) agentpush.shownCwd(&cb, self.cwd) else "" }) |v| {
            if (v.len == 0) continue;
            try w.print("{s}{s}", .{ if (n == 0) "unless noted: " else ", ", v });
            n += 1;
        }
        if (n > 0) try w.writeAll("\n");
    }
};

/// `value` where it is not what most rows have (`usual`), and `what ?`
/// where it is not known although a row without it would read as the usual.
fn writeUnusual(w: *std.Io.Writer, value: []const u8, usual: []const u8, comptime what: []const u8) !void {
    if (value.len == 0) {
        if (usual.len > 0) try w.writeAll("  " ++ what ++ " ?");
    } else if (!std.mem.eql(u8, value, usual)) try w.print("  {s}", .{value});
}

/// Whether another peer goes by `pi`'s name: a hub that predates aliases
/// keeps them unique on each host only.
fn sharesLabel(peers: []const peermail.PeerInfo, pi: peermail.PeerInfo) bool {
    var n: usize = 0;
    for (peers) |o| {
        if (listed(o) and std.mem.eql(u8, label(o), label(pi))) n += 1;
    }
    return n > 1;
}

fn writeRow(w: *std.Io.Writer, pi: peermail.PeerInfo, usual: Usual, now_ms: i64, full: bool) !void {
    var buf: [48]u8 = undefined;
    try w.writeAll(label(pi));
    if (!runs(pi)) {
        try w.writeAll("  gone");
        if (pi.last_seen_ms > 0) try w.print(" {s}", .{clock.span(&buf, now_ms - pi.last_seen_ms, .short)});
    } else {
        try w.print("  {s}", .{if (!pi.live and pi.no_mcp) "no_mcp" else if (pi.live) @tagName(pi.state) else "offline"});
        if (peerwake.contextOf(pi.facts)) |ctx| try w.print("  ctx {s}", .{numtext.count(&buf, ctx)});
        try writeUnusual(w, pi.app, usual.app, "app");
        try writeUnusual(w, pi.model, usual.model, "model");
        var cb: [512]u8 = undefined;
        if (pi.cwd.len == 0 or !std.mem.eql(u8, pi.cwd, usual.cwd))
            try writeUnusual(w, if (pi.cwd.len > 0) agentpush.shownCwd(&cb, pi.cwd) else "", usual.cwd, "folder");
        if (pi.work) |wk| if (pi.live and !wk.isEmpty()) {
            try w.writeAll("  ");
            try wk.write(w);
        };
        if (pi.live and pi.polls) try w.writeAll("  polls");
    }
    if (pi.pending > 0) try w.print("  {d} pending", .{pi.pending});
    if (if (full) pi.subject.len > 0 else subjectTells(pi)) try w.print("  subject {s}", .{pi.subject});
    if (runs(pi)) {
        const ago = clock.ago(&buf, now_ms, pi.last_seen_ms, .short);
        if (ago.len > 0 and !std.mem.eql(u8, ago, "just now")) try w.print("  seen {s}", .{ago});
    }
    if (full and pi.pid > 0) try w.print("  pid {d}", .{pi.pid});
    if (full and pi.alias.len > 0) try w.print("  {s}", .{pi.address});
    // Free text last, so every other column keeps its place.
    try writeNote(w, pi, now_ms);
    try w.writeAll("\n");
}

/// The gone peers on one line, the latest first: what each is called, for
/// how long, and the mail that waits. One with neither mail nor subject is
/// only counted.
fn writeGone(arena: std.mem.Allocator, w: *std.Io.Writer, peers: []const peermail.PeerInfo, self: ?SelfLine, now_ms: i64, detail: bool) !void {
    var gone: std.ArrayList(peermail.PeerInfo) = .empty;
    var counted: usize = 0;
    for (peers) |pi| {
        if (isSelf(pi, self) or runs(pi)) continue;
        if (!listed(pi)) counted += 1 else if (!detail) try gone.append(arena, pi);
    }
    if (gone.items.len == 0 and counted == 0) return;
    std.mem.sort(peermail.PeerInfo, gone.items, {}, struct {
        fn later(_: void, x: peermail.PeerInfo, y: peermail.PeerInfo) bool {
            return x.last_seen_ms > y.last_seen_ms;
        }
    }.later);
    try w.writeAll("gone: ");
    for (gone.items, 0..) |pi, i| {
        var buf: [48]u8 = undefined;
        try w.print("{s}{s}", .{ if (i > 0) ", " else "", label(pi) });
        if (pi.last_seen_ms > 0) try w.print(" {s}", .{clock.span(&buf, now_ms - pi.last_seen_ms, .short)});
        if (pi.pending > 0) try w.print(" ({d} pending)", .{pi.pending});
    }
    if (counted > 0) try w.print("{s}{d}{s} with nothing pending and no subject", .{ if (gone.items.len > 0) ", " else "", counted, if (gone.items.len > 0) " more" else "" });
    try w.writeAll("\n");
}

/// The federation links: every one that is not up or is suspect, and why.
fn writeLinks(w: *std.Io.Writer, hosts: []const peermail.HostInfo, now_ms: i64) !void {
    if (hosts.len == 0) return;
    try w.writeAll("links:");
    var told: usize = 0;
    for (hosts) |h| {
        if (h.link == .up and h.why == null) continue;
        try w.print("{s} {s} {s}", .{ if (told > 0) "," else "", if (h.host.len > 0) h.host else "the hub (not heard from yet)", @tagName(h.link) });
        told += 1;
        if (h.why == null and h.last_seen_ms == 0) continue;
        try w.writeAll(" (");
        try writeWhy(w, h);
        var buf: [48]u8 = undefined;
        if (h.last_seen_ms > 0) try w.print("{s}seen {s}", .{ if (h.why != null) "; " else "", clock.ago(&buf, now_ms, h.last_seen_ms, .short) });
        try w.writeAll(")");
    }
    if (told == 0) try w.writeAll(" all up") else if (told < hosts.len) try w.writeAll(", the others up");
    try w.writeAll("\n");
}

/// What the reader's `you:` line says of the reader as the daemon lists
/// it, which is what every other session sees and what decides whether
/// mail to it is pushed, held for its next turn, or queued. Nothing before
/// the registration was answered (no address yet).
fn writeSeenAs(w: *std.Io.Writer, peers: []const peermail.PeerInfo, self: SelfLine) !void {
    if (self.address.len == 0) return;
    const pi: peermail.PeerInfo = for (peers) |p| {
        if (std.mem.eql(u8, p.address, self.address)) break p;
    } else .{ .address = self.address, .state = .gone };
    if (!pi.live) return w.writeAll("  seen as gone: no live server holds this address, so mail to you is queued");
    try w.print("  seen as {s}", .{@tagName(pi.state)});
    if (pi.polls) try w.writeAll(", polls");
    if (pi.pending > 0) try w.print(", {d} pending", .{pi.pending});
}

/// What `polls` in a list means, once per list.
pub const POLLS_LINE = "polls = no message is pushed into its session (Claude Code started without the sketerm channel): mail waits for its next turn or peer_read";
/// What `no_mcp` in a list means, once per list.
pub const NO_MCP_LINE = "no_mcp = its session runs (its hooks report) but its sketerm MCP server is down: mail waits until the server is back (/mcp in that session reconnects it)";

/// One recipient's outcome as a sender reads it, for `peer_send` and
/// `sketerm peer send` alike: the id, the recipient, the outcome and its
/// reason, the recipient's state, and whether it polls.
pub fn sentLine(arena: std.mem.Allocator, id: []const u8, x: peermail.RecipientResult) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    const own = x.id orelse id;
    try w.print("{s} to {s}: {s}", .{ if (own.len > 0) own else "message", x.to, @tagName(x.outcome) });
    if (x.duplicate) try w.writeAll(DUPLICATE_NOTE);
    if (x.reason) |why| try w.print(" ({s}: {s})", .{ @tagName(why), why.describe() });
    if (x.to_no_mcp) {
        try w.writeAll(", it is running with its MCP server down, so this waits until the server is back");
    } else if (x.outcome == .queued and x.to_state == .gone) {
        try w.writeAll(QUEUED_GONE_NOTE);
    } else if (x.to_state) |s| try w.print(", it is {s}", .{@tagName(s)});
    if (x.to_polls) try w.writeAll("; it polls (nothing is pushed into its session), so this may wait for its next turn");
    return aw.written();
}

/// What a duplicate's line adds after its outcome.
const DUPLICATE_NOTE = std.fmt.comptimePrint(" (duplicate: an identical send to it in the last {d} s has this id and outcome; not sent again)", .{@divExact(peermail.DUP_WINDOW_MS, 1000)});
/// What `queued` for an address without a live server adds: the daemon
/// cannot tell a closed session from an open one whose server lost its
/// link, so the line names what it knows and what happens next.
const QUEUED_GONE_NOTE = ", no sketerm server of that session is connected to its daemon now (the session is closed, or open with its server disconnected); this waits in its mailbox and is delivered when a server of it connects; you are told when nobody read it within the mail TTL";

// ── what a retraction prints as ─────────────────────────────────

/// One recipient of a retraction: a `peer_retract` result, and beside
/// `kind` and `id` a `sketerm peer retract --json` line.
pub const RetractLine = struct {
    /// Absent when no message of that id was found.
    to: ?[]const u8 = null,
    to_alias: ?[]const u8 = null,
    outcome: []const u8,
    reason: ?[]const u8 = null,
    reason_text: ?[]const u8 = null,
    /// `already_read`: how long ago; absent when not known.
    read_ago_s: ?i64 = null,
    /// It is taken back once whoever has it can be asked.
    kept: ?bool = null,
};

pub fn retractFacts(x: peermail.RetractResult) RetractLine {
    return .{
        .to = nonEmpty(x.to),
        .to_alias = nonEmpty(x.to_alias),
        .outcome = @tagName(x.outcome),
        .reason = if (x.reason) |r| @tagName(r) else null,
        .reason_text = if (x.reason) |r| r.describe() else null,
        .read_ago_s = if (x.outcome == .already_read and x.ago_ms >= 0) @divTrunc(x.ago_ms, 1000) else null,
        .kept = if (x.kept) true else null,
    };
}

/// Who reads what became of a retraction.
pub const RetractReader = enum {
    /// An assistant, through its tool.
    assistant,
    /// `sketerm peer retract` inside an assistant's session.
    session,
    /// The same command anywhere else.
    user,
};

/// What `peer_retract` and `sketerm peer retract` say of one recipient.
pub fn retractText(arena: std.mem.Allocator, id: []const u8, x: peermail.RetractResult, reader: RetractReader) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeAll(id);
    if (x.to.len > 0) try w.print(" to {s}", .{if (x.to_alias.len > 0) x.to_alias else x.to});
    switch (x.outcome) {
        .retracted => return try std.fmt.allocPrint(arena, "{s}: retracted. Its session was not given it and never will be.", .{aw.written()}),
        .already_read => {
            try w.writeAll(": ALREADY READ");
            if (x.ago_ms >= 0) {
                var buf: [48]u8 = undefined;
                try w.print(" {s} ago", .{clock.span(&buf, x.ago_ms, .long)});
            }
            try w.writeAll(". Its session was given it, so it cannot be taken back. Nothing was sent to it about this.");
        },
        .unknown_id => try w.writeAll(switch (reader) {
            .assistant, .session => ": UNKNOWN ID, nothing was taken back. This session sent no message with that id, or too long ago to know. What another session sent, only that session or the user can take back.",
            .user => ": UNKNOWN ID, nothing was taken back. No message with that id was sent from this computer, or too long ago to know.",
        }),
        .not_confirmed => {
            try w.writeAll(": NOT CONFIRMED");
            if (x.reason) |r| try w.print(": {s}", .{r.describe()});
            try w.writeAll(if (x.reason == .not_saved) ". Ask again with the same id once the disk has room." else ". It may have been read, or may still be.");
            if (x.kept) try w.writeAll(" It is deleted here, and whoever may still have it is asked for it as soon as that is possible: ask again with the same id to learn what became of it.");
        },
    }
    // The one advice that is not the reader's to weigh.
    if (reader == .assistant and x.outcome != .retracted) try w.writeAll(" Tell your user, and send no second message about it without their word.");
    return aw.written();
}

/// One line of `sketerm peer retract` without an id.
pub fn waitingText(arena: std.mem.Allocator, x: peermail.RetractWaiting, now_ms: i64) ![]const u8 {
    var buf: [48]u8 = undefined;
    const from = if (x.from_alias.len > 0) x.from_alias else x.from;
    const to = if (x.to_alias.len > 0) x.to_alias else x.to;
    return std.fmt.allocPrint(arena, "{s}  to {s}  from {s}  {s}  {s}{s}: \"{s}\"", .{ x.id, to, from, clock.ago(&buf, now_ms, x.sent_ms, .long), x.at.describe(), if (x.wanted) " (asked back already)" else "", x.words });
}

const WaitingLine = struct {
    kind: []const u8 = "waiting",
    id: []const u8,
    from: []const u8,
    from_alias: ?[]const u8 = null,
    to: []const u8,
    to_alias: ?[]const u8 = null,
    sent_ms: i64,
    /// `vocab.WaitsAt`.
    at: []const u8,
    words: []const u8,
    /// It was asked back and nobody has confirmed that yet.
    wanted: ?bool = null,
};

/// What `sketerm peer retract` prints of a reply.
fn retractOutput(arena: std.mem.Allocator, r: peermail.RetractReply, json: bool, now_ms: i64) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (r.id.len > 0) {
        for (r.results) |x| {
            const f = retractFacts(x);
            try out.appendSlice(arena, if (json)
                try jsonLine(arena, .{ .kind = "retract", .id = r.id, .to = f.to, .to_alias = f.to_alias, .outcome = f.outcome, .reason = f.reason, .reason_text = f.reason_text, .read_ago_s = f.read_ago_s, .kept = f.kept })
            else
                try std.fmt.allocPrint(arena, "{s}\n", .{try retractText(arena, r.id, x, if (r.of.len > 0) .session else .user)}));
        }
        return out.items;
    }
    for (r.waiting) |x| {
        try out.appendSlice(arena, if (json)
            try jsonLine(arena, WaitingLine{ .id = x.id, .from = x.from, .from_alias = nonEmpty(x.from_alias), .to = x.to, .to_alias = nonEmpty(x.to_alias), .sent_ms = x.sent_ms, .at = @tagName(x.at), .words = x.words, .wanted = if (x.wanted) true else null })
        else
            try std.fmt.allocPrint(arena, "{s}\n", .{try waitingText(arena, x, now_ms)}));
    }
    if (json) return out.items;
    const whose = if (r.of.len > 0) try std.fmt.allocPrint(arena, "this session ({s})", .{r.of}) else "this computer";
    if (r.waiting.len == 0) return std.fmt.allocPrint(arena, "nothing that {s} sent is waiting\n", .{whose});
    try out.appendSlice(arena, try std.fmt.allocPrint(arena, "{d} sent from {s}; take one back with: sketerm peer retract ID\n", .{ r.waiting.len, whose }));
    return out.items;
}

/// `sketerm peer retract [ID]`.
fn retractCmd(allocator: std.mem.Allocator, arena: std.mem.Allocator, o: Cli) u8 {
    var link = Link.open(allocator) catch |e| return fail("{s}", .{linkError(e)});
    defer link.close();
    if (!link.peer.retracts()) return fail("nothing was taken back: the per-user sketerm daemon predates that (restart it idle)", .{});
    const r = link.peer.retract(arena, o.to orelse "", REPLY_MS) catch return fail("the daemon did not answer; it is not known whether the message was taken back: ask again", .{});
    say(1, retractOutput(arena, r.value, o.json, clock.wallMs()) catch return 1);
    for (r.value.results) |x| if (x.outcome != .retracted) return 1;
    return 0;
}

// ── what a received item prints as ──────────────────────────────

const MessageLine = struct {
    kind: []const u8 = "message",
    id: []const u8,
    from: []const u8,
    /// The sender's alias when it sent; reply to it.
    from_alias: ?[]const u8 = null,
    sent_ms: i64,
    age_ms: i64,
    queued: bool,
    sender_live: bool,
    sender_state: []const u8,
    text: []const u8,
    sender_subject: ?[]const u8 = null,
    sender_note: ?[]const u8 = null,
    reply_to: ?[]const u8 = null,
    /// Slow mail (it would not have woken an assistant).
    slow: ?bool = null,
};

const EventLine = struct {
    kind: []const u8 = "event",
    id: []const u8,
    outcome: []const u8,
    reason: ?[]const u8 = null,
    to: []const u8,
    /// The recipient's alias; absent when it has none.
    to_alias: ?[]const u8 = null,
    queued_ms: i64,
    /// `peermail.Event.kept`; absent = false.
    kept: ?bool = null,
};

const ExpiredLine = struct {
    kind: []const u8 = "expired_away",
    id: []const u8,
    from: []const u8,
    /// The sender's alias when it sent; absent when it had none.
    from_alias: ?[]const u8 = null,
    sent_ms: i64,
    expired_ms: i64,
};

const SentLine = struct {
    kind: []const u8 = "sent",
    id: []const u8,
    from: []const u8,
    to: []const u8,
    outcome: []const u8,
    reason: ?[]const u8 = null,
    to_state: ?[]const u8 = null,
    to_polls: ?bool = null,
    to_no_mcp: ?bool = null,
    duplicate: ?bool = null,
};

fn jsonLine(arena: std.mem.Allocator, v: anytype) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{f}\n", .{std.json.fmt(v, .{ .emit_null_optional_fields = false })});
}

/// The printed form of one item: a JSON line, or the composed text the
/// MCP routes carry (`agentpush.composePeer`) and a blank line.
pub fn itemText(arena: std.mem.Allocator, item: agentpush.PeerItem, json: bool) ![]const u8 {
    if (!json) return std.fmt.allocPrint(arena, "{s}\n\n", .{(try agentpush.composePeer(arena, item)).content});
    return switch (item) {
        .message => |m| jsonLine(arena, MessageLine{
            .id = m.id,
            .from = m.from.address,
            .from_alias = nonEmpty(m.from.alias),
            .sent_ms = m.sent_ms,
            .age_ms = m.age_ms,
            .queued = m.queued,
            .sender_live = m.sender_live,
            .sender_state = @tagName(m.sender_state orelse if (m.sender_live) vocab.PeerState.unknown else .gone),
            .text = m.text,
            .sender_subject = nonEmpty(m.sender_subject),
            .sender_note = nonEmpty(m.sender_note),
            .reply_to = m.reply_to,
            .slow = if (m.quiet) true else null,
        }),
        .event => |e| jsonLine(arena, EventLine{ .id = e.id, .outcome = @tagName(e.outcome), .reason = if (e.reason) |r| @tagName(r) else null, .to = e.to, .to_alias = nonEmpty(e.to_alias), .queued_ms = e.queued_ms, .kept = if (e.kept) true else null }),
        .expired_away => |x| jsonLine(arena, ExpiredLine{ .id = x.id, .from = x.from, .from_alias = nonEmpty(x.from_alias), .sent_ms = x.sent_ms, .expired_ms = x.expired_ms }),
    };
}

/// What a send printed: one line per recipient (a `to_list` send answers in
/// `results`, one id for all).
fn sentText(arena: std.mem.Allocator, from: []const u8, to: []const u8, r: peermail.SendReply, json: bool) ![]const u8 {
    const one = [_]peermail.RecipientResult{r.single(to)};
    const each: []const peermail.RecipientResult = if (r.results.len > 0) r.results else &one;
    var out: std.ArrayList(u8) = .empty;
    for (each) |x| {
        const line = if (json) try jsonLine(arena, SentLine{
            .id = x.id orelse r.id,
            .from = from,
            .to = x.to,
            .outcome = @tagName(x.outcome),
            .reason = if (x.reason) |why| @tagName(why) else null,
            .to_state = if (x.to_state) |st| @tagName(st) else null,
            .to_polls = if (x.to_polls) true else null,
            .to_no_mcp = if (x.to_no_mcp) true else null,
            .duplicate = if (x.duplicate) true else null,
        }) else try std.fmt.allocPrint(arena, "{s}\n", .{try sentLine(arena, r.id, x)});
        try out.appendSlice(arena, line);
    }
    return out.items;
}

/// Whether any recipient refused the send.
fn anyRefused(r: peermail.SendReply) bool {
    if (r.results.len == 0) return r.outcome == .refused;
    for (r.results) |x| if (x.outcome == .refused) return true;
    return false;
}

/// The request for `to`: one address, or a comma-separated list (`to_list`).
fn sendReq(arena: std.mem.Allocator, to: []const u8, text: []const u8, reply_to: ?[]const u8, quiet: bool) !peermail.SendReq {
    if (std.mem.indexOfScalar(u8, to, ',') == null) return .{ .to = to, .text = text, .reply_to = reply_to, .quiet = quiet };
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, to, ',');
    while (it.next()) |a| try list.append(arena, std.mem.trim(u8, a, " "));
    return .{ .to_list = list.items, .text = text, .reply_to = reply_to, .quiet = quiet };
}

// ── arguments ────────────────────────────────────────────────────

pub const Verb = enum { list, send, read, retract, subject, note, alias };

pub const Cli = struct {
    verb: ?Verb = null,
    name: ?[]const u8 = null,
    app: []const u8 = APP_DEFAULT,
    json: bool = false,
    follow: bool = false,
    detail: bool = false,
    /// `subject --clear`, `note --clear`.
    clear: bool = false,
    reply_to: ?[]const u8 = null,
    /// `send --quiet`: slow mail, never waking the recipient.
    quiet: bool = false,
    /// `send`: the address (or a comma-separated list), then the text
    /// (null: read from stdin). `retract`: the message id (null: list what
    /// waits). `subject`, `note`, `alias`: the text
    /// (null: print the current one; a note is already trimmed).
    to: ?[]const u8 = null,
    text: ?[]const u8 = null,
    help: bool = false,

    pub const ParseError = error{ UnknownFlag, MissingValue, ExtraArgument, UnknownVerb, NoName, NoAddress, BadName, NotForVerb, TooManyAddresses, BadAlias } || peermail.SubjectError || peermail.NoteError;

    /// `env_name` (SKETERM_PEER_NAME) names the peer for send and read; a
    /// subject or note is set on another peer only by an explicit
    /// `--name`, so inside a session it always reaches that session's own
    /// peer, and an alias only ever from inside the session.
    pub fn parse(args: []const []const u8, env_name: ?[]const u8) ParseError!Cli {
        var o: Cli = .{};
        var i: usize = 0;
        var positional: usize = 0;
        while (i < args.len) : (i += 1) {
            const a = args[i];
            const eql = std.mem.eql;
            if (eql(u8, a, "--help") or eql(u8, a, "-h")) {
                o.help = true;
            } else if (eql(u8, a, "--json")) {
                o.json = true;
            } else if (eql(u8, a, "--follow")) {
                o.follow = true;
            } else if (eql(u8, a, "--detail")) {
                o.detail = true;
            } else if (eql(u8, a, "--quiet")) {
                o.quiet = true;
            } else if (eql(u8, a, "--clear")) {
                o.clear = true;
            } else if (eql(u8, a, "--name") or eql(u8, a, "--app") or eql(u8, a, "--reply-to")) {
                if (i + 1 >= args.len) return error.MissingValue;
                i += 1;
                if (eql(u8, a, "--name")) o.name = args[i];
                if (eql(u8, a, "--app")) o.app = args[i];
                if (eql(u8, a, "--reply-to")) o.reply_to = args[i];
            } else if (a.len > 1 and a[0] == '-') {
                return error.UnknownFlag;
            } else {
                switch (positional) {
                    0 => o.verb = std.meta.stringToEnum(Verb, a) orelse return error.UnknownVerb,
                    1 => o.to = a,
                    2 => o.text = a,
                    else => return error.ExtraArgument,
                }
                positional += 1;
            }
        }
        if (o.help) return o;
        const verb = o.verb orelse return error.UnknownVerb;
        if (o.name == null and verb != .subject and verb != .note and verb != .alias and verb != .retract) o.name = env_name;
        switch (verb) {
            .list => if (o.to != null) return error.ExtraArgument,
            .read => if (o.to != null) return error.ExtraArgument,
            .send => if (o.to == null) return error.NoAddress,
            // Whose messages it reaches follows from where it runs.
            .retract => {
                if (o.text != null) return error.ExtraArgument;
                if (o.name != null) return error.NotForVerb;
            },
            .subject, .note => {
                if (o.text != null) return error.ExtraArgument;
                o.text = o.to;
                o.to = null;
                if (o.clear and o.text != null) return error.ExtraArgument;
                if (o.text) |tx| {
                    if (verb == .subject) try peermail.checkSubject(tx) else o.text = try peermail.checkNote(tx);
                }
            },
            .alias => {
                if (o.text != null) return error.ExtraArgument;
                if (o.name != null) return error.NotForVerb;
                o.text = o.to;
                o.to = null;
                if (o.text) |tx| if (!peeraddr.validAlias(tx) or tx.len > peeraddr.SLUG_MAX) return error.BadAlias;
            },
        }
        if (o.follow and verb != .read) return error.NotForVerb;
        if ((o.reply_to != null or o.quiet) and verb != .send) return error.NotForVerb;
        if (verb == .send and std.mem.count(u8, o.to.?, ",") >= peermail.PEER_TO_MAX) return error.TooManyAddresses;
        if (o.clear and verb != .subject and verb != .note) return error.NotForVerb;
        if (verb != .list and verb != .alias and verb != .retract) {
            const n = o.name orelse if (verb == .subject or verb == .note) return o else return error.NoName;
            const addr = peeraddr.Address.parse(n) catch return error.BadName;
            if (addr.host != null) return error.BadName;
        }
        return o;
    }
};

pub const HELP =
    \\Usage: sketerm peer list [--json] [--detail]
    \\       sketerm peer send --name NAME [--json] [--quiet] [--reply-to ID] TO[,TO...] [TEXT]
    \\       sketerm peer read --name NAME [--json] [--follow]
    \\       sketerm peer retract [--json] [ID]
    \\       sketerm peer subject [--name NAME] [TEXT | --clear]
    \\       sketerm peer note [--name NAME] [TEXT | --clear]
    \\       sketerm peer alias [ALIAS]
    \\       sketerm peer hub add NAME [--host SSH_TARGET] [--inbound] [--dry-run]
    \\       sketerm peer hub remove NAME [--dry-run]
    \\       sketerm peer join HUB [--host SSH_TARGET] [--dry-run]
    \\       sketerm peer leave [--dry-run]
    \\       sketerm peer status
    \\       (--app APP on send and read: the app the peer registers as, default cli)
    \\
    \\Takes part in peer messaging (the peer_* tools of `sketerm mcp`) from any
    \\program. NAME (or SKETERM_PEER_NAME) is the alias this program asks
    \\for, and its durable address follows from it; mail for it waits in the
    \\per-user daemon while no reader runs. TO is an alias or an address
    \\(peer_list). send sends TEXT (or stdin when absent) and prints what
    \\became of it, one line per recipient (TO may be a comma-separated list:
    \\one message, one id); --quiet makes it slow mail, which never wakes an
    \\assistant; read prints the messages waiting for NAME and exits; read
    \\--follow keeps NAME registered and prints each message as it arrives
    \\(acknowledged once printed), reconnecting when the daemon goes away,
    \\until SIGINT/SIGTERM or the end of its stdin (when stdin is a pipe,
    \\socket or terminal). While it follows, each line on its stdin
    \\{"to":TO,"text":TEXT,"reply_to":ID?,"quiet":BOOL?} is sent from NAME,
    \\answered with a "sent" line. --json prints one JSON object per line:
    \\messages {"kind":"message","id","from","from_alias"?,"sent_ms","age_ms",
    \\"queued","sender_live","sender_state","sender_subject"?,"sender_note"?,"text",
    \\"reply_to"?,"slow"?}, and "event" / "expired_away" for what became of mail.
    \\
    \\retract takes the message ID back, one line per recipient: retracted (its
    \\session was not given it and never will be), ALREADY READ, UNKNOWN ID or
    \\NOT CONFIRMED (nobody could say: its computer is not reachable, or runs an
    \\older sketerm). Nothing is sent to anybody about it. Without ID it lists
    \\what was sent from this computer and is not known to have been read, the
    \\newest first: the id, to whom, from whom, when, where it is and its first
    \\words. Run inside an assistant session it reaches only what that session
    \\sent.
    \\
    \\subject sets what a session works on, shown by peer_list, in its peer
    \\messages and on its sketerm tab: at most 200 bytes of text without
    \\control characters; --clear removes it, no TEXT prints it. Run inside an
    \\assistant session (Claude Code: `! sketerm peer subject "..."`) it sets
    \\that session's own peer, found through this process's ancestry; --name
    \\NAME sets the peer NAME (an alias or an address) instead (a `read
    \\--follow` program, or any session). The daemon keeps it with the
    \\address, across server restarts.
    \\
    \\note sets a peer's own note: one line (at most 120 bytes, surrounding
    \\whitespace trimmed) on what it is doing now, shown at the end of its
    \\peer_list row and in its peer messages' headers. It is the
    \\assistant's or program's own word, unlike the subject, which is its
    \\user's (an MCP session sets it with the peer_set_note tool). Inside an
    \\assistant session it sets that session's peer; --name NAME sets the
    \\live peer NAME (a `read --follow` program). The daemon keeps it while
    \\a server of the address is connected and stops showing it 4 hours
    \\after it was last set. --clear removes it, no TEXT prints it.
    \\
    \\alias sets the name this session is reached by: lowercase letters,
    \\digits and single dashes, at most 48 bytes, refused while a live
    \\session holds it (one whose session is gone hands it over, with its
    \\waiting mail). Run inside an assistant session (Claude Code: `!
    \\sketerm peer alias zenit`); no ALIAS prints the current one. A session
    \\otherwise takes its alias from its title, once.
    \\
    \\hub add, hub remove, join and leave set up federation (peers on other
    \\hosts) by editing config.conf in place, keeping every other line and
    \\comment. hub add makes this daemon the hub and links [domain.NAME]:
    \\dialed at SSH_TARGET (default NAME, an existing host is kept), or with
    \\--inbound a member that calls in. hub remove unlinks it. join makes this
    \\daemon a call-in member of the hub HUB, dialed at SSH_TARGET (default
    \\HUB), and prints the hub add line to run on the hub; leave undoes it.
    \\A daemon is never hub and member at once. --dry-run prints the changes
    \\without writing them. The daemon reads these keys only when it starts:
    \\restart it (no sessions attached) afterwards. status prints this host's
    \\role, its federated domains and, from the daemon, each link's state.
    \\
    \\Exit status: 0 done, 1 the daemon could not be reached, the name is held
    \\by another live peer, a send was refused, a message was not taken back
    \\for every recipient, no server or peer was found
    \\for subject, note or alias, an alias is held by a live session, a note
    \\names no live peer, or a federation edit was refused (hub and member at
    \\once, no such domain); 2 bad usage (a refused subject, note, alias,
    \\name or host too).
    \\
;

// ── the command ──────────────────────────────────────────────────

var quit_flag: bool = false;

fn onQuit(_: c_int) callconv(.c) void {
    @atomicStore(bool, &quit_flag, true, .seq_cst);
}

fn quitting() bool {
    return @atomicLoad(bool, &quit_flag, .seq_cst);
}

fn say(fd: c_int, bytes: []const u8) void {
    _ = fdio.writeAll(fd, bytes);
}

fn fail(comptime fmt: []const u8, args: anytype) u8 {
    var buf: [512]u8 = undefined;
    say(2, std.fmt.bufPrint(&buf, "peer: " ++ fmt ++ "\n", args) catch "peer: failed\n");
    return 1;
}

/// Every verb of `sketerm peer`, from both verb enums.
const UNKNOWN_VERB = blk: {
    const names = std.meta.fieldNames(Verb).* ++ std.meta.fieldNames(peer_setup.Verb).*;
    var s: []const u8 = "peer: say one of";
    for (names, 0..) |n, i| s = s ++ (if (i == 0) " " else ", ") ++ n;
    break :blk s ++ " (see --help)\n";
};

/// `sketerm peer ...`.
/// @return the process exit status.
pub fn cli(allocator: std.mem.Allocator, args: []const []const u8) u8 {
    if (peer_setup.claims(args)) return peer_setup.cli(allocator, args);
    const o = Cli.parse(args, env.nonEmpty(ENV_NAME)) catch |err| {
        say(2, switch (err) {
            error.UnknownFlag => "peer: unknown flag (see --help)\n",
            error.MissingValue => "peer: flag needs a value\n",
            error.ExtraArgument => "peer: too many arguments (see --help)\n",
            error.UnknownVerb => UNKNOWN_VERB,
            error.NoName => "peer: --name NAME (or SKETERM_PEER_NAME) is required: the address this program is reached at\n",
            error.NoAddress => "peer: send needs the address to send to\n",
            error.BadName => "peer: the name must be 1-64 of A-Za-z0-9._- (no host)\n",
            error.NotForVerb => "peer: --follow is for read, --reply-to and --quiet for send, --clear for subject and note\n",
            error.TooManyAddresses => std.fmt.comptimePrint("peer: send takes at most {d} addresses\n", .{peermail.PEER_TO_MAX}),
            error.BadAlias => std.fmt.comptimePrint("peer: an alias is lowercase letters, digits and single dashes, at most {d} bytes\n", .{peeraddr.SLUG_MAX}),
            error.SubjectTooLong, error.SubjectNotText => {
                _ = fail("{s}", .{peermail.subjectRefusal(@errorCast(err))});
                return 2;
            },
            error.NoteTooLong, error.NoteNotText => {
                _ = fail("{s}", .{peermail.noteRefusal(@errorCast(err))});
                return 2;
            },
        });
        return 2;
    };
    if (o.help) {
        say(1, HELP);
        return 0;
    }
    platform.ignoreSigpipe();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (o.verb.? == .read and o.follow) return follow(allocator, o);
    if (o.verb.? == .subject) return subject(allocator, arena, o);
    if (o.verb.? == .note) return noteCmd(allocator, arena, o);
    if (o.verb.? == .alias) return aliasCmd(allocator, arena, o);
    if (o.verb.? == .retract) return retractCmd(allocator, arena, o);

    var link = Link.open(allocator) catch |e| return fail("{s}", .{linkError(e)});
    defer link.close();
    switch (o.verb.?) {
        .list => {
            const reply = link.peer.list(arena, REPLY_MS) catch return fail("the daemon did not answer the peer list", .{});
            var aw: std.Io.Writer.Allocating = .init(arena);
            if (o.json) {
                const lines = arena.alloc(ListLine, reply.value.peers.len) catch return 1;
                for (reply.value.peers, lines) |pi, *l| l.* = listLine(pi, false, o.detail);
                const hosts = arena.alloc(HostLine, reply.value.hosts.len) catch return 1;
                for (reply.value.hosts, hosts) |h, *l| l.* = hostLine(h);
                aw.writer.print("{f}\n", .{std.json.fmt(.{ .peers = lines, .hosts = hosts, .federation = @tagName(reply.value.federation) }, .{ .emit_null_optional_fields = false })}) catch return 1;
            } else {
                writeList(arena, &aw.writer, reply.value.peers, reply.value.hosts, null, clock.wallMs(), o.detail) catch return 1;
            }
            say(1, aw.written());
            return 0;
        },
        .send => {
            const text = o.text orelse readAllStdin(arena) orelse return fail("could not read the text from stdin", .{});
            _ = link.register(arena, o) catch |e| return fail("{s}", .{linkError(e)});
            const req = sendReq(arena, o.to.?, text, o.reply_to, o.quiet) catch return 1;
            const reply = link.peer.send(arena, req, REPLY_MS) catch |e| return fail("{s}", .{sendError(e)});
            say(1, sentText(arena, o.name.?, o.to.?, reply.value, o.json) catch return 1);
            return if (anyRefused(reply.value)) 1 else 0;
        },
        .read => {
            _ = link.register(arena, o) catch |e| return fail("{s}", .{linkError(e)});
            // The broker pushes waiting mail right after the registration.
            var ids: std.ArrayList([]const u8) = .empty;
            while (true) {
                const push = (link.peer.nextPush(arena, READ_QUIET_MS) catch break) orelse break;
                const item = itemOf(push) orelse continue;
                if (!fdio.writeAll(1, itemText(arena, item, o.json) catch continue)) break;
                ids.append(arena, idOf(item)) catch break;
            }
            link.peer.ack(ids.items) catch {};
            return 0;
        },
        .subject, .note, .alias, .retract => unreachable,
    }
}

/// `sketerm peer subject`: set (`o.text`), clear (`o.clear`) or print the
/// subject of `o.name`, else of this process's own session.
fn subject(allocator: std.mem.Allocator, arena: std.mem.Allocator, o: Cli) u8 {
    const value: ?[]const u8 = if (o.clear) "" else o.text;
    if (o.name) |name| {
        var link = Link.open(allocator) catch |e| return fail("{s}", .{linkError(e)});
        defer link.close();
        if (!link.peer.subjects()) return fail("the per-user sketerm daemon predates peer subjects (restart it idle)", .{});
        const r = link.peer.subject(arena, name, value, REPLY_MS) catch return fail("the daemon did not answer the subject request", .{});
        if (r.value.refused) |why| return fail("{s}", .{why});
        if (!r.value.found) return fail("no peer {s} here: neither a live peer nor a durable address this daemon knows", .{name});
        say(1, setText(arena, "subject", name, value, r.value.subject) catch return 1);
        return 0;
    }
    const own = mcp_hook.serversOfThisClient(arena, null);
    if (own.len == 0) return fail("no sketerm MCP server in this process's ancestry: run it inside an assistant session (Claude Code: ! sketerm peer subject ...), or name a peer with --name", .{});
    if (value) |v| {
        const line = agentwait.encodePresence(arena, .{ .event = agentwait.SUBJECT_EVENT, .subject = v }) catch return 1;
        var took: usize = 0;
        for (own) |e| took += @intFromBool(agentwait.postPresence(e.agent_socket, line));
        if (took == 0) return fail("this session's server did not take the subject", .{});
    }
    // The broker names the server's peer (its registration carries the pid).
    const me = ownPeer(allocator, arena, own) orelse {
        if (value == null) return fail("this session's server is not registered as a peer with the per-user daemon", .{});
        say(1, setText(arena, "subject", "this session", value, "") catch return 1);
        return 0;
    };
    say(1, setText(arena, "subject", if (me.alias.len > 0) me.alias else me.address, value, me.subject) catch return 1);
    return 0;
}

/// `sketerm peer note`: set (`o.text`), clear (`o.clear`) or print the
/// note of the live peer `o.name`, else of this process's own session's
/// peer (found as `subject` finds it).
fn noteCmd(allocator: std.mem.Allocator, arena: std.mem.Allocator, o: Cli) u8 {
    const value: ?[]const u8 = if (o.clear) "" else o.text;
    var target: []const u8 = undefined;
    var shown: []const u8 = undefined;
    if (o.name) |name| {
        target = name;
        shown = name;
    } else {
        const own = mcp_hook.serversOfThisClient(arena, null);
        if (own.len == 0) return fail("no sketerm MCP server in this process's ancestry: run it inside an assistant session (Claude Code: ! sketerm peer note ...), or name a live peer with --name", .{});
        const me = ownPeer(allocator, arena, own) orelse return fail("this session's server is not registered as a peer with the per-user daemon", .{});
        target = me.address;
        shown = if (me.alias.len > 0) me.alias else me.address;
    }
    var link = Link.open(allocator) catch |e| return fail("{s}", .{linkError(e)});
    defer link.close();
    if (!link.peer.notes()) return fail("the per-user sketerm daemon predates peer notes (restart it idle)", .{});
    const r = link.peer.note(arena, target, value, REPLY_MS) catch return fail("the daemon did not answer the note request", .{});
    if (r.value.refused) |why| return fail("{s}", .{why});
    if (!r.value.found) return fail("no peer {s} here: neither a live peer nor a durable address this daemon knows", .{target});
    say(1, setText(arena, "note", shown, value, r.value.note) catch return 1);
    return 0;
}

/// What `subject` and `note` print (`what` names the field): the
/// confirmation of a set or clear, or the current value alone (nothing
/// when there is none).
fn setText(arena: std.mem.Allocator, comptime what: []const u8, address: []const u8, value: ?[]const u8, current: []const u8) ![]const u8 {
    const v = value orelse return if (current.len > 0) std.fmt.allocPrint(arena, "{s}\n", .{current}) else "";
    if (v.len == 0) return std.fmt.allocPrint(arena, what ++ " of {s} cleared\n", .{address});
    return std.fmt.allocPrint(arena, what ++ " of {s}: {s}\n", .{ address, v });
}

/// The live peer of this host one of `own` registered (by its pid).
fn ownPeer(allocator: std.mem.Allocator, arena: std.mem.Allocator, own: []const @import("mcp_registry.zig").Entry) ?struct { address: []const u8, subject: []const u8, alias: []const u8 } {
    var link = Link.open(allocator) catch return null;
    defer link.close();
    const reply = link.peer.list(arena, REPLY_MS) catch return null;
    for (reply.value.peers) |pi| {
        if (!pi.live or pi.via_host.len > 0) continue;
        for (own) |e| if (e.pid == pi.pid) return .{ .address = pi.address, .subject = pi.subject, .alias = pi.alias };
    }
    return null;
}

/// How long `alias` waits for the daemon to give the asked alias.
const ALIAS_WAIT_MS: i64 = 3_000;

/// `sketerm peer alias`: set (`o.text`) or print the alias of this
/// process's own session, refused while a live session holds it.
fn aliasCmd(allocator: std.mem.Allocator, arena: std.mem.Allocator, o: Cli) u8 {
    const own = mcp_hook.serversOfThisClient(arena, null);
    if (own.len == 0) return fail("no sketerm MCP server in this process's ancestry: run it inside an assistant session (Claude Code: ! sketerm peer alias ...)", .{});
    var link = Link.open(allocator) catch |e| return fail("{s}", .{linkError(e)});
    defer link.close();
    if (!link.peer.aliases()) return fail("the per-user sketerm daemon predates aliases (restart it idle)", .{});
    const me = ownPeer(allocator, arena, own) orelse return fail("this session's server is not registered as a peer with the per-user daemon", .{});
    const want = o.text orelse {
        if (me.alias.len > 0) say(1, std.fmt.allocPrint(arena, "{s}\n", .{me.alias}) catch return 1);
        return 0;
    };
    if (std.mem.eql(u8, me.alias, want)) {
        say(1, std.fmt.allocPrint(arena, "alias of {s}: {s}\n", .{ me.address, want }) catch return 1);
        return 0;
    }
    const reply = link.peer.list(arena, REPLY_MS) catch return fail("the daemon did not answer the peer list", .{});
    for (reply.value.peers) |pi| {
        if (pi.live and std.mem.eql(u8, pi.alias, want) and !std.mem.eql(u8, pi.address, me.address))
            return fail("{s} is held by a live session ({s}); pick another", .{ want, pi.address });
    }
    const line = agentwait.encodePresence(arena, .{ .event = agentwait.ALIAS_EVENT, .alias = want }) catch return 1;
    var took: usize = 0;
    for (own) |e| took += @intFromBool(agentwait.postPresence(e.agent_socket, line));
    if (took == 0) return fail("this session's server did not take the alias", .{});
    const deadline = clock.nowMs() + ALIAS_WAIT_MS;
    while (clock.nowMs() < deadline) {
        _ = c.poll(null, 0, 100);
        const now = ownPeer(allocator, arena, own) orelse continue;
        if (std.mem.eql(u8, now.alias, want)) {
            say(1, std.fmt.allocPrint(arena, "alias of {s}: {s}\n", .{ now.address, want }) catch return 1);
            return 0;
        }
    }
    return fail("the daemon did not give {s} (a live session may have taken it meanwhile)", .{want});
}

pub const LinkError = error{ Unreachable, NoPeers, NameTaken, NoAnswer };

fn linkError(e: LinkError) []const u8 {
    return switch (e) {
        error.Unreachable => "the per-user sketerm daemon cannot be reached",
        error.NoPeers => "the per-user sketerm daemon predates peer messaging (restart it idle)",
        error.NameTaken => "that name is held by another live peer (a running `peer read --follow` sends what its stdin says)",
        error.NoAnswer => "the daemon did not answer the registration",
    };
}

/// One connection to the per-user daemon.
pub const Link = struct {
    allocator: std.mem.Allocator,
    conn: *muxclient.Conn,
    peer: peerclient.Peer,

    pub fn open(allocator: std.mem.Allocator) LinkError!Link {
        const conn = allocator.create(muxclient.Conn) catch return error.Unreachable;
        conn.* = muxclient.Conn.connectLocalAutostartAt(allocator, null) catch {
            allocator.destroy(conn);
            return error.Unreachable;
        };
        var l: Link = .{ .allocator = allocator, .conn = conn, .peer = peerclient.Peer.init(conn) };
        if (!l.peer.available()) {
            l.close();
            return error.NoPeers;
        }
        return l;
    }

    pub fn close(self: *Link) void {
        self.peer.deinit();
        self.conn.deinit();
        self.allocator.destroy(self.conn);
    }

    /// Register `o.name` and wait for the broker's answer: with aliases,
    /// at the durable `n-` address of its slug, asking for the name as its
    /// alias; from an older daemon, at the name itself.
    /// @return the alias the broker gave ("" = none), in `arena`.
    fn register(self: *Link, arena: std.mem.Allocator, o: Cli) LinkError![]const u8 {
        var cwd_buf: [4096]u8 = undefined;
        const cwd: []const u8 = if (c.getcwd(&cwd_buf, cwd_buf.len)) |p| std.mem.span(@as([*:0]u8, @ptrCast(p))) else "";
        var nb: [peeraddr.NAMED_NAME_LEN]u8 = undefined;
        const name = o.name.?;
        const named: ?[]const u8 = if (self.peer.aliases()) peeraddr.namedAddress(&nb, name) else null;
        self.peer.register(.{ .address = named orelse name, .durable = true, .app = o.app, .cwd = cwd, .pid = @intCast(c.getpid()), .slow_mail = true, .wakes_held = true, .alias = if (named != null) name else null }) catch return error.Unreachable;
        const deadline = clock.nowMs() + REPLY_MS;
        while (clock.nowMs() < deadline) {
            const push = (self.peer.nextPush(arena, deadline - clock.nowMs()) catch return error.Unreachable) orelse break;
            switch (push) {
                .registered => |r| {
                    const s = r.value.self orelse continue;
                    if (s.name_taken) return error.NameTaken;
                    return arena.dupe(u8, s.alias) catch "";
                },
                else => {},
            }
        }
        return error.NoAnswer;
    }
};

fn itemOf(push: peerclient.Push) ?agentpush.PeerItem {
    return switch (push) {
        .deliver => |d| .{ .message = d.value },
        .event => |e| .{ .event = e.value },
        // It registers without `recalls`: what it gets is printed at once.
        .registered, .recall => null,
    };
}

fn idOf(item: agentpush.PeerItem) []const u8 {
    return switch (item) {
        .message => |m| m.id,
        .event => |e| e.id,
        .expired_away => |x| x.id,
    };
}

fn readAllStdin(arena: std.mem.Allocator) ?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var tmp: [8192]u8 = undefined;
    while (out.items.len <= peermail.PEER_TEXT_MAX) {
        const n = c.read(0, &tmp, tmp.len);
        if (n == 0) return out.items;
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            return null;
        }
        out.appendSlice(arena, tmp[0..@intCast(n)]) catch return null;
    }
    // Above the cap: the broker refuses it `too_large`, the outcome says so.
    return out.items;
}

/// Whether the end of stdin means "stop": a pipe, socket or terminal
/// (a parent that closes it is gone); /dev/null or a file is not watched.
fn stdinWatched() bool {
    if (c.isatty(0) == 1) return true;
    var st: c.struct_stat = undefined;
    if (c.fstat(0, &st) != 0) return false;
    const fmt = st.st_mode & c.S_IFMT;
    return fmt == c.S_IFIFO or fmt == c.S_IFSOCK;
}

/// A line a follower read on its stdin.
const SendLine = struct { to: []const u8 = "", text: []const u8 = "", reply_to: ?[]const u8 = null, quiet: bool = false };

/// Why a send got no answer.
fn sendError(e: anyerror) []const u8 {
    return if (e == error.Unsupported) "the daemon predates slow mail and address lists (--quiet, TO,TO); restart it idle with a newer build" else "the daemon did not answer the send";
}

/// `read --follow`: until a quit signal or the end of a watched stdin.
fn follow(allocator: std.mem.Allocator, o: Cli) u8 {
    var sa: c.struct_sigaction = std.mem.zeroes(c.struct_sigaction);
    platform.setSigHandler(&sa, onQuit);
    // No SA_RESTART: a blocked poll returns at once.
    _ = c.sigaction(c.SIGTERM, &sa, null);
    _ = c.sigaction(c.SIGINT, &sa, null);
    var watch_stdin = stdinWatched();
    var inbuf: std.ArrayList(u8) = .empty;
    defer inbuf.deinit(allocator);
    var backoff = RECONNECT;
    while (!quitting()) {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var link = Link.open(allocator) catch |e| {
            if (backoff.delay_ms == 0) _ = fail("{s}; retrying", .{linkError(e)});
            if (!pause(backoff.fail(clock.nowMs()), watch_stdin)) break;
            continue;
        };
        defer link.close();
        const got = link.register(arena, o) catch |e| {
            if (e == error.NameTaken) return fail("{s}", .{linkError(e)});
            if (!pause(backoff.fail(clock.nowMs()), watch_stdin)) break;
            continue;
        };
        // A live session holding the name suffixes this program's alias.
        var sb: [peeraddr.SLUG_MAX]u8 = undefined;
        if (got.len > 0) if (peeraddr.slugify(&sb, o.name.?)) |slug| if (!std.mem.eql(u8, got, slug)) {
            _ = fail("{s} is held by a live session; this program is reached as {s}", .{ slug, got });
        };
        backoff.reset();
        // Serve this connection until it drops, a signal, or stdin ends.
        while (!quitting()) {
            // What already arrived first (the registration's mail included).
            while (true) {
                var item_arena = std.heap.ArenaAllocator.init(allocator);
                defer item_arena.deinit();
                const ia = item_arena.allocator();
                const push = (link.peer.nextPush(ia, 0) catch break) orelse break;
                const item = itemOf(push) orelse continue;
                // Written whole (an unbuffered write), then acknowledged.
                if (!fdio.writeAll(1, itemText(ia, item, o.json) catch continue)) return 0;
                link.peer.ack(&.{idOf(item)}) catch break;
            }
            var pfds = [2]c.struct_pollfd{
                .{ .fd = link.conn.fd, .events = c.POLLIN, .revents = 0 },
                .{ .fd = 0, .events = c.POLLIN, .revents = 0 },
            };
            const rc = c.poll(&pfds, if (watch_stdin) 2 else 1, 1000);
            if (rc < 0) {
                if (std.posix.errno(rc) == .INTR) continue;
                return fail("poll failed", .{});
            }
            if (watch_stdin and pfds[1].revents != 0) {
                var tmp: [8192]u8 = undefined;
                const n = c.read(0, &tmp, tmp.len);
                if (n == 0) return 0;
                if (n < 0) {
                    if (std.posix.errno(n) != .INTR and std.posix.errno(n) != .AGAIN) watch_stdin = false;
                } else {
                    inbuf.appendSlice(allocator, tmp[0..@intCast(n)]) catch return fail("out of memory", .{});
                    if (!sendLines(arena, &link, o, &inbuf)) break;
                    if (inbuf.items.len > STDIN_LINE_MAX) {
                        _ = fail("a stdin line longer than {d} bytes was dropped", .{STDIN_LINE_MAX});
                        inbuf.clearRetainingCapacity();
                    }
                }
            }
            if (pfds[0].revents != 0 and !link.conn.fillAvailable()) break;
        }
        if (!quitting()) _ = fail("the daemon went away; reconnecting", .{});
    }
    return 0;
}

/// Send every complete line in `inbuf`, printing each outcome.
/// @return false when the connection failed.
fn sendLines(arena: std.mem.Allocator, link: *Link, o: Cli, inbuf: *std.ArrayList(u8)) bool {
    while (std.mem.indexOfScalar(u8, inbuf.items, '\n')) |nl| {
        const raw = arena.dupe(u8, std.mem.trim(u8, inbuf.items[0..nl], " \r\t")) catch return false;
        std.mem.copyForwards(u8, inbuf.items[0 .. inbuf.items.len - nl - 1], inbuf.items[nl + 1 ..]);
        inbuf.shrinkRetainingCapacity(inbuf.items.len - nl - 1);
        if (raw.len == 0) continue;
        const line = std.json.parseFromSliceLeaky(SendLine, arena, raw, .{ .ignore_unknown_fields = true }) catch {
            _ = fail("a stdin line is not {{\"to\":...,\"text\":...}} JSON; skipped", .{});
            continue;
        };
        if (line.to.len == 0) {
            _ = fail("a stdin line names no \"to\"; skipped", .{});
            continue;
        }
        const reply = link.peer.send(arena, .{ .to = line.to, .text = line.text, .reply_to = line.reply_to, .quiet = line.quiet }, REPLY_MS) catch |e| {
            if (e != error.Unsupported) return false;
            _ = fail("{s}", .{sendError(e)});
            continue;
        };
        say(1, sentText(arena, o.name.?, line.to, reply.value, o.json) catch continue);
    }
    return true;
}

/// Wait `ms` (a reconnect's backoff), ending early on a quit signal.
/// @return false when the follower should stop (a signal, or the end of a watched stdin).
fn pause(ms: i64, watch_stdin: bool) bool {
    const deadline = clock.nowMs() + ms;
    while (!quitting()) {
        const left = deadline - clock.nowMs();
        if (left <= 0) return true;
        var pfd = c.struct_pollfd{ .fd = 0, .events = c.POLLIN, .revents = 0 };
        const rc = c.poll(&pfd, if (watch_stdin) 1 else 0, @intCast(@min(left, 1000)));
        if (rc > 0 and watch_stdin) {
            var tmp: [1]u8 = undefined;
            // Lines sent while no daemon answers are not kept.
            if (c.read(0, &tmp, 1) == 0) return false;
        }
    }
    return false;
}

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;

test "arguments: a name for send and read (flag or SKETERM_PEER_NAME), none for list; subject's text or --clear" {
    const r = try Cli.parse(&.{ "read", "--follow", "--json", "--name", "webapp" }, null);
    try t.expectEqual(Verb.read, r.verb.?);
    try t.expect(r.follow and r.json);
    try t.expectEqualStrings("webapp", r.name.?);
    try t.expectEqualStrings(APP_DEFAULT, r.app);
    const s = try Cli.parse(&.{ "send", "alice", "hello there", "--reply-to", "m-1", "--app", "tavern" }, "webapp");
    try t.expectEqualStrings("webapp", s.name.?);
    try t.expectEqualStrings("alice", s.to.?);
    try t.expectEqualStrings("hello there", s.text.?);
    try t.expectEqualStrings("tavern", s.app);
    try t.expect((try Cli.parse(&.{ "send", "alice" }, "w")).text == null);
    try t.expect((try Cli.parse(&.{"list"}, null)).name == null);
    try t.expectError(error.NoName, Cli.parse(&.{"read"}, null));
    try t.expectError(error.NoAddress, Cli.parse(&.{ "send", "--name", "w" }, null));
    try t.expectError(error.BadName, Cli.parse(&.{ "read", "--name", "host/w" }, null));
    try t.expectError(error.NotForVerb, Cli.parse(&.{ "send", "--follow", "--name", "w", "x" }, null));
    try t.expectError(error.UnknownVerb, Cli.parse(&.{"drain"}, null));
    try t.expectError(error.UnknownFlag, Cli.parse(&.{ "list", "--bogus" }, null));
    try t.expectError(error.ExtraArgument, Cli.parse(&.{ "read", "--name", "w", "extra" }, null));
    // subject: the text, --clear or nothing (print); SKETERM_PEER_NAME never
    // redirects it, only --name does.
    const set = try Cli.parse(&.{ "subject", "template links" }, "env-name");
    try t.expectEqual(Verb.subject, set.verb.?);
    try t.expectEqualStrings("template links", set.text.?);
    try t.expect(set.name == null and set.to == null and !set.clear);
    const clr = try Cli.parse(&.{ "subject", "--clear", "--name", "webapp" }, null);
    try t.expect(clr.clear and clr.text == null);
    try t.expectEqualStrings("webapp", clr.name.?);
    const ask = try Cli.parse(&.{"subject"}, null);
    try t.expect(ask.text == null and !ask.clear);
    try t.expectError(error.ExtraArgument, Cli.parse(&.{ "subject", "--clear", "x" }, null));
    try t.expectError(error.ExtraArgument, Cli.parse(&.{ "subject", "a", "b" }, null));
    try t.expectError(error.SubjectTooLong, Cli.parse(&.{ "subject", &@as([(peermail.SUBJECT_MAX + 1):0]u8, @splat('x')) }, null));
    try t.expectError(error.SubjectNotText, Cli.parse(&.{ "subject", "two\nlines" }, null));
    try t.expectError(error.BadName, Cli.parse(&.{ "subject", "--name", "h/w", "x" }, null));
    try t.expectError(error.NotForVerb, Cli.parse(&.{ "list", "--clear" }, null));
    // alias: a valid alias or nothing (print), only for this session.
    const al = try Cli.parse(&.{ "alias", "zenit-2" }, "env-name");
    try t.expectEqual(Verb.alias, al.verb.?);
    try t.expectEqualStrings("zenit-2", al.text.?);
    try t.expect(al.name == null);
    try t.expect((try Cli.parse(&.{"alias"}, null)).text == null);
    try t.expectError(error.BadAlias, Cli.parse(&.{ "alias", "Zenit" }, null));
    try t.expectError(error.BadAlias, Cli.parse(&.{ "alias", "p-1" }, null));
    try t.expectError(error.NotForVerb, Cli.parse(&.{ "alias", "--name", "x", "y" }, null));
    // note: like subject (only --name redirects it), the text trimmed; one
    // line of at most NOTE_MAX bytes.
    const nt = try Cli.parse(&.{ "note", "  landing M015; holding the zenit-cms push\n" }, "env-name");
    try t.expectEqual(Verb.note, nt.verb.?);
    try t.expectEqualStrings("landing M015; holding the zenit-cms push", nt.text.?);
    try t.expect(nt.name == null);
    const nc = try Cli.parse(&.{ "note", "--clear", "--name", "webapp" }, null);
    try t.expect(nc.clear and nc.text == null);
    try t.expectEqualStrings("webapp", nc.name.?);
    try t.expect((try Cli.parse(&.{"note"}, null)).text == null);
    try t.expectError(error.NoteTooLong, Cli.parse(&.{ "note", &@as([(peermail.NOTE_MAX + 1):0]u8, @splat('x')) }, null));
    try t.expectError(error.NoteNotText, Cli.parse(&.{ "note", "two\nlines" }, null));
    try t.expectError(error.ExtraArgument, Cli.parse(&.{ "note", "--clear", "x" }, null));
}

test "send: --quiet and a comma list of addresses, one line per recipient; the cap" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const o = try Cli.parse(&.{ "send", "--quiet", "--name", "w", "alice, bob", "hi" }, null);
    try t.expect(o.quiet);
    const req = try sendReq(a, o.to.?, o.text.?, null, o.quiet);
    try t.expectEqual(@as(usize, 2), req.to_list.len);
    try t.expectEqualStrings("bob", req.to_list[1]);
    try t.expect(req.quiet);
    try t.expectEqualStrings("alice", (try sendReq(a, "alice", "hi", null, false)).to);
    try t.expectError(error.NotForVerb, Cli.parse(&.{ "read", "--quiet", "--name", "w" }, null));
    var many: std.ArrayList(u8) = .empty;
    for (0..peermail.PEER_TO_MAX + 1) |i| try many.print(a, "{s}p{d}", .{ if (i == 0) "" else ",", i });
    try t.expectError(error.TooManyAddresses, Cli.parse(&.{ "send", "--name", "w", many.items, "hi" }, null));
    const r: peermail.SendReply = .{ .id = "m-1", .results = &.{ .{ .to = "alice", .outcome = .queued_slow, .reason = .dormant }, .{ .to = "bob", .outcome = .refused, .reason = .unknown_address } } };
    const text = try sentText(a, "w", "alice,bob", r, false);
    try t.expect(std.mem.startsWith(u8, text, "m-1 to alice: queued_slow (dormant: "));
    try t.expect(std.mem.indexOf(u8, text, "\nm-1 to bob: refused (unknown_address: ") != null);
    try t.expect(anyRefused(r));
    // A recipient that polls: delivered, and the sender reads that it may wait.
    const polled = try sentText(a, "w", "zenit", .{ .id = "m-2", .outcome = .delivered, .to_state = .idle, .to_polls = true }, false);
    try t.expectEqualStrings("m-2 to zenit: delivered, it is idle; it polls (nothing is pushed into its session), so this may wait for its next turn\n", polled);
    // Queued for an address without a live server: what is known, and what happens next.
    const away = try sentText(a, "w", "zenit", .{ .id = "m-3", .outcome = .queued, .to_state = .gone }, false);
    try t.expectEqualStrings("m-3 to zenit: queued" ++ QUEUED_GONE_NOTE ++ "\n", away);
    try t.expect(std.mem.indexOf(u8, away, "offline") == null);
    try t.expect(std.mem.indexOf(u8, try sentText(a, "w", "zenit", .{ .id = "m-2", .outcome = .delivered, .to_polls = true }, true), "\"to_polls\":true") != null);
}

test "subject and note print a confirmation, or the current value alone" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try t.expectEqualStrings("subject of Arcana: template links\n", try setText(a, "subject", "Arcana", "template links", ""));
    try t.expectEqualStrings("subject of Arcana cleared\n", try setText(a, "subject", "Arcana", "", "old"));
    try t.expectEqualStrings("template links\n", try setText(a, "subject", "Arcana", null, "template links"));
    try t.expectEqualStrings("", try setText(a, "subject", "Arcana", null, ""));
    try t.expectEqualStrings("note of zenit: landing M015\n", try setText(a, "note", "zenit", "landing M015", ""));
    try t.expectEqualStrings("note of zenit cleared\n", try setText(a, "note", "zenit", "", "x"));
}

test "the help names the note's bounds as peermail keeps them" {
    try t.expect(std.mem.indexOf(u8, HELP, std.fmt.comptimePrint("at most {d} bytes", .{peermail.NOTE_MAX})) != null);
    try t.expect(std.mem.indexOf(u8, HELP, std.fmt.comptimePrint("stops showing it {d} hours", .{@divExact(peermail.NOTE_STALE_MS, 3_600_000)})) != null);
}

test "the list: a peer's own note ends its row, with its age from an hour on; the reader's own on its you line" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const now: i64 = 10_000_000_000;
    const peers = [_]peermail.PeerInfo{
        .{ .address = "p-3fa9c2e1", .alias = "zenit", .state = .working, .live = true, .last_seen_ms = now, .subject = "Folio", .note = "landing M015; holding the zenit-cms push", .note_ms = now - 5 * 60_000 },
        .{ .address = "p-9c04e2d7", .alias = "qq", .state = .idle, .live = true, .last_seen_ms = now, .note = "waiting on zenit's review", .note_ms = now - 2 * 3_600_000 },
        .{ .address = "p-00000009", .alias = "me", .state = .idle, .live = true, .last_seen_ms = now, .note = "reviewing qq", .note_ms = now },
    };
    var aw: std.Io.Writer.Allocating = .init(a);
    try writeList(a, &aw.writer, &peers, &.{}, .{ .address = "p-00000009", .alias = "me", .durable = true, .name_taken = false }, now, false);
    try t.expectEqualStrings(
        \\you: me  seen as idle  note: reviewing qq
        \\zenit  working  subject Folio  note: landing M015; holding the zenit-cms push
        \\qq  idle  note 2h ago: waiting on zenit's review
        \\
    , aw.written());
    const l = listLine(peers[0], false, false);
    try t.expectEqualStrings("landing M015; holding the zenit-cms push", l.note.?);
    try t.expectEqual(now - 5 * 60_000, l.note_ms.?);
    try t.expect(listLine(.{ .address = "carol" }, false, false).note == null);
    // A received message's JSON line carries the sender's note.
    const line = try itemText(a, .{ .message = .{ .id = "m-1", .from = .{ .address = "zenit" }, .text = "x", .sender_note = "landing M015" } }, true);
    try t.expect(std.mem.indexOf(u8, line, "\"sender_note\":\"landing M015\"") != null);
}

test "a received message prints as one JSON line with the documented fields" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const line = try itemText(a, .{ .message = .{ .id = "m-00000001", .from = .{ .address = "alice", .app = "claude-code" }, .to = "webapp", .sent_ms = 1000, .text = "hi\nthere", .age_ms = 20, .sender_live = true, .sender_state = .working, .queued = true } }, true);
    try t.expect(std.mem.endsWith(u8, line, "\n") and std.mem.count(u8, line, "\n") == 1);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
    for ([_][]const u8{ "id", "from", "sent_ms", "age_ms", "queued", "sender_live", "sender_state", "text" }) |k| try t.expect(v.object.get(k) != null);
    try t.expectEqualStrings("hi\nthere", v.object.get("text").?.string);
    try t.expectEqualStrings("working", v.object.get("sender_state").?.string);
    try t.expect(v.object.get("queued").?.bool);
    try t.expect(v.object.get("reply_to") == null);
    // Without --json: the composed text the MCP routes carry.
    const text = try itemText(a, .{ .message = .{ .id = "m-2", .from = .{ .address = "alice" }, .text = "x", .sender_live = true } }, false);
    try t.expect(std.mem.startsWith(u8, text, "Peer message from alice ("));
}

test "the list: a live peer's subagents and background work follow its state; a gone one shows none" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const now: i64 = 10_000_000_000;
    const peers = [_]peermail.PeerInfo{
        .{ .address = "p-3fa9c2e1", .alias = "zenit", .state = .idle, .live = true, .last_seen_ms = now, .work = .{ .subagents = 2, .shells = 1 } },
        .{ .address = "p-9c04e2d7", .alias = "qq", .state = .gone, .pending = 1, .last_seen_ms = now, .work = .{ .subagents = 1 } },
    };
    var aw: std.Io.Writer.Allocating = .init(a);
    try writeList(a, &aw.writer, &peers, &.{}, null, now, false);
    try t.expectEqualStrings("zenit  idle  2 subagents, 1 shell\ngone: qq 0s (1 pending)\n", aw.written());
    try t.expectEqual(@as(u32, 2), listLine(peers[0], false, false).work.?.subagents);
    try t.expect(listLine(peers[1], false, false).work == null);
}

test "the list: you once, what most share once, one state word, by host, the gone on one line, links last" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const f = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"context_used_percent\":19,\"context_used_tokens\":194029,\"rate_7d_used_percent\":71,\"cost_usd\":4.757664899999999}", .{});
    const now: i64 = 10_000_000_000;
    const min: i64 = 60_000;
    const peers = [_]peermail.PeerInfo{
        .{ .address = "Zenit1", .app = "claude-code", .host = "h", .state = .waiting_user, .live = true, .pending = 1, .facts = f, .model = "Opus 5.5", .last_seen_ms = now },
        .{ .address = "p-da26a6b5", .app = "claude-code", .host = "h", .state = .idle, .live = true, .facts = f, .model = "Opus 5.5", .last_seen_ms = now },
        .{ .address = "Artefacts", .host = "h", .state = .gone, .pending = 1, .subject = "Folio", .last_seen_ms = now - 18 * min },
        .{ .address = "Nib", .host = "h", .state = .gone, .last_seen_ms = now - 3 * min },
        .{ .address = "dalaran/p-b1e7d4aa", .app = "claude-code", .host = "dalaran", .state = .working, .live = true, .model = "Opus 5.5", .last_seen_ms = now - 16 * min, .via_host = "dalaran", .link = .down, .link_why = .@"unreachable" },
    };
    const hosts = [_]peermail.HostInfo{ .{ .host = "dalaran", .link = .down, .last_seen_ms = now - 15 * min, .why = .@"unreachable", .detail = "ssh: connect to host dalaran port 22: Connection refused", .retry_in_ms = 40_000 }, .{ .host = "aeor", .link = .up, .last_seen_ms = now } };
    var aw: std.Io.Writer.Allocating = .init(a);
    try writeList(a, &aw.writer, &peers, &hosts, .{ .address = "p-da26a6b5", .durable = true, .name_taken = false }, now, false);
    try t.expectEqualStrings(
        \\you: p-da26a6b5  seen as idle
        \\unless noted: claude-code, Opus 5.5
        \\here:
        \\  Zenit1  waiting_user  ctx 194k  1 pending
        \\dalaran (link down: unreachable):
        \\  dalaran/p-b1e7d4aa  working  seen 16m ago
        \\gone: Artefacts 18m (1 pending), 1 more with nothing pending and no subject
        \\links: dalaran down (unreachable: ssh: connect to host dalaran port 22: Connection refused; retry in 40s; seen 15m ago), the others up
        \\
    , aw.written());
    // What no two share is in the rows. `detail` gives the gone a row too,
    // and every row its subject, pid and, where an alias leads, address.
    var other = peers;
    other[4].model = "Haiku 4.5";
    other[4].cwd = "/w/zenit-workspace";
    other[4].pid = 42;
    aw.clearRetainingCapacity();
    try writeList(a, &aw.writer, other[1..], &.{}, null, now, false);
    try t.expectEqualStrings("unless noted: claude-code\nhere:\n  p-da26a6b5  idle  ctx 194k  Opus 5.5\ndalaran (link down: unreachable):\n  dalaran/p-b1e7d4aa  working  Haiku 4.5  /w/zenit-workspace  seen 16m ago\ngone: Artefacts 18m (1 pending), 1 more with nothing pending and no subject\n", aw.written());
    try t.expectEqualStrings("/w/zenit-workspace", listLine(other[4], false, false).cwd.?);
    aw.clearRetainingCapacity();
    try writeList(a, &aw.writer, other[2..], &.{}, null, now, true);
    try t.expectEqualStrings("here:\n  Artefacts  gone 18m  1 pending  subject Folio\ndalaran (link down: unreachable):\n  dalaran/p-b1e7d4aa  working  claude-code  Haiku 4.5  /w/zenit-workspace  seen 16m ago  pid 42\ngone: 1 with nothing pending and no subject\n", aw.written());
    // Every reason reads the same on a host line (`sketerm peer status`):
    // an old daemon names its version; a redial keeps the last failure.
    aw.clearRetainingCapacity();
    try writeHostText(&aw.writer, .{ .host = "dalaran", .link = .unsupported, .why = .unsupported, .detail = "it runs 0.2.2, which predates peer federation (no peer_federation)", .retry_in_ms = 60_000 });
    try t.expectEqualStrings("host dalaran: link unsupported (its daemon is too old: it runs 0.2.2, which predates peer federation (no peer_federation); retry in 60s)", aw.written());
    aw.clearRetainingCapacity();
    try writeWhy(&aw.writer, .{ .host = "aeor", .link = .down, .why = .auth_failed, .detail = "me@aeor: Permission denied (publickey).", .redialing = true });
    try t.expectEqualStrings("auth failed: me@aeor: Permission denied (publickey).; redialing now", aw.written());
    try t.expectEqualStrings("unreachable", listLine(peers[4], false, false).link_why.?);
    aw.clearRetainingCapacity();
    try writeList(a, &aw.writer, &.{}, &.{}, null, now, false);
    try t.expectEqualStrings("no other peers\n", aw.written());
    // An alias is unique, so it needs no address beside it.
    aw.clearRetainingCapacity();
    const aliased = [_]peermail.PeerInfo{
        .{ .address = "p-3fa9c2e1", .alias = "zenit", .state = .idle, .live = true, .last_seen_ms = now },
        .{ .address = "p-da26a6b5", .alias = "qq", .state = .gone, .pending = 12, .subject = "Folio", .last_seen_ms = now - 18 * min },
        .{ .address = "dalaran/p-b1e7d4aa", .alias = "zenit-1", .state = .working, .live = true, .last_seen_ms = now, .via_host = "dalaran", .link = .up },
        .{ .address = "p-00000009", .alias = "me", .state = .idle, .live = true, .last_seen_ms = now },
    };
    try writeList(a, &aw.writer, &aliased, &.{}, .{ .address = "p-00000009", .alias = "me", .durable = true, .name_taken = false }, now, false);
    try t.expectEqualStrings(
        \\you: me  seen as idle
        \\here:
        \\  zenit  idle
        \\dalaran:
        \\  zenit-1  working
        \\gone: qq 18m (12 pending)
        \\
    , aw.written());
    try t.expectEqualStrings("zenit", listLine(aliased[0], false, false).alias.?);
    // A live peer with no presence says why once.
    aw.clearRetainingCapacity();
    try writeList(a, &aw.writer, &.{.{ .address = "aeor/s85382-4", .state = .unknown, .live = true, .last_seen_ms = now }}, &.{}, null, now, false);
    try t.expect(std.mem.startsWith(u8, aw.written(), "aeor:\n  aeor/s85382-4  unknown\nunknown = its client sends no presence"));
    // The JSON lines keep every fact.
    const l = listLine(.{ .address = "bob", .state = .unknown, .live = false, .last_notification = "idle_prompt" }, false, true);
    try t.expect(l.attention == null);
    try t.expectEqualStrings("idle_prompt", l.last_notification.?);
    try t.expect(listLine(.{ .address = "bob", .last_notification = "x" }, false, false).last_notification == null);
    try t.expectEqualStrings("template links", listLine(.{ .address = "carol", .subject = "template links" }, false, false).subject.?);
    try t.expect(listLine(.{ .address = "carol" }, false, false).subject == null);
    // A peer that polls is marked, and the mark explained once.
    aw.clearRetainingCapacity();
    try writeList(a, &aw.writer, &.{ .{ .address = "zenit", .state = .idle, .live = true, .polls = true, .last_seen_ms = now }, .{ .address = "qq", .state = .idle, .live = true, .polls = true, .last_seen_ms = now } }, &.{}, null, now, false);
    try t.expectEqualStrings("zenit  idle  polls\nqq  idle  polls\n" ++ POLLS_LINE ++ "\n", aw.written());
    try t.expect(listLine(.{ .address = "zenit", .live = true, .polls = true }, false, false).polls.?);
    try t.expect(listLine(.{ .address = "zenit", .live = false, .polls = true }, false, false).polls == null);
    // The reader's own line says how the daemon lists it: polling, with
    // mail waiting, or without a live server at all.
    aw.clearRetainingCapacity();
    try writeList(a, &aw.writer, &.{.{ .address = "p-00000009", .state = .idle, .live = true, .polls = true, .pending = 2, .last_seen_ms = now }}, &.{}, .{ .address = "p-00000009", .durable = true, .name_taken = false }, now, false);
    try t.expectEqualStrings("you: p-00000009  seen as idle, polls, 2 pending\nno other peers\n", aw.written());
    aw.clearRetainingCapacity();
    try writeList(a, &aw.writer, &.{.{ .address = "p-00000009", .state = .gone, .last_seen_ms = now }}, &.{}, .{ .address = "p-00000009", .durable = true, .name_taken = false }, now, false);
    try t.expectEqualStrings("you: p-00000009  seen as gone: no live server holds this address, so mail to you is queued\nno other peers\n", aw.written());
    aw.clearRetainingCapacity();
    try writeList(a, &aw.writer, &.{}, &.{}, .{ .address = "", .durable = false, .name_taken = false }, now, false);
    try t.expectEqualStrings("you: (not registered yet)\nno other peers\n", aw.written());
}

test "the list: a row says only what is its own" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const now: i64 = 10_000_000_000;
    const hour: i64 = 3_600_000;
    const peers = [_]peermail.PeerInfo{
        .{ .address = "p-1", .alias = "kozze", .subject = "Kozze", .app = "claude-code", .model = "Opus 5.6", .cwd = "/w/zenit", .state = .idle, .live = true, .last_seen_ms = now },
        .{ .address = "archdev/p-2", .alias = "hohenheim-1", .subject = "Hohenheim", .app = "claude-code", .model = "Opus 5.6", .cwd = "/w/zenit", .state = .working, .live = true, .last_seen_ms = now, .via_host = "archdev", .link = .up },
        .{ .address = "archdev/p-3", .alias = "ampcove-1", .subject = "Proteus", .app = "claude-code", .model = "Fable 5.2", .cwd = "/w/zenit", .state = .working, .live = true, .last_seen_ms = now, .via_host = "archdev", .link = .up },
        // Nothing is known of its model: the usual one must not be read into it.
        .{ .address = "archdev/p-4", .alias = "basalt", .app = "claude-code", .cwd = "/w/minecraft", .state = .idle, .live = true, .last_seen_ms = now, .via_host = "archdev", .link = .up },
        .{ .address = "p-5", .alias = "alice", .subject = "Alice", .state = .gone, .last_seen_ms = now - 96 * hour },
        .{ .address = "archdev/p-6", .alias = "relief", .subject = "Relief", .state = .gone, .pending = 1, .last_seen_ms = now - 26 * hour, .via_host = "archdev", .link = .up },
    };
    const hosts = [_]peermail.HostInfo{ .{ .host = "archdev", .link = .up, .last_seen_ms = now }, .{ .host = "dalaran", .link = .up, .last_seen_ms = now } };
    var aw: std.Io.Writer.Allocating = .init(a);
    try writeList(a, &aw.writer, &peers, &hosts, null, now, false);
    try t.expectEqualStrings(
        \\unless noted: claude-code, Opus 5.6, /w/zenit
        \\here:
        \\  kozze  idle
        \\archdev:
        \\  hohenheim-1  working
        \\  ampcove-1  working  Fable 5.2  subject Proteus
        \\  basalt  idle  model ?  /w/minecraft
        \\gone: relief 26h (1 pending), alice 4d
        \\links: all up
        \\
    , aw.written());
    aw.clearRetainingCapacity();
    try writeList(a, &aw.writer, peers[4..], &hosts, null, now, true);
    try t.expectEqualStrings("here:\n  alice  gone 4d  subject Alice  p-5\narchdev:\n  relief  gone 26h  1 pending  subject Relief  archdev/p-6\nlinks: all up\n", aw.written());
    // Two that go by one name, which only a hub from before aliases allows.
    aw.clearRetainingCapacity();
    try writeList(a, &aw.writer, &.{ .{ .address = "p-1", .alias = "qq", .state = .idle, .live = true, .last_seen_ms = now }, .{ .address = "p-2", .alias = "qq", .state = .idle, .live = true, .last_seen_ms = now } }, &.{}, null, now, false);
    try t.expectEqualStrings("qq  idle  p-1\nqq  idle  p-2\n", aw.written());
    // A subject repeats the alias, or it does not.
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "zenit", "Zenit", false },
        .{ "qq-archdev", "\u{2301} Qq @ archdev", false },
        .{ "zenit-12", "Zenit", false },
        .{ "zenit-workspace", "Zenit", true },
        .{ "zenit", "Proteus", true },
        .{ "", "Zenit", true },
        .{ "zenit", "", false },
        .{ "zenit", "\u{e9}", true },
    }) |case| try t.expectEqual(case[2], subjectTells(.{ .address = "p-1", .alias = case[0], .subject = case[1] }));
}

test "retract: the id or nothing, whoever it runs as; the list and each outcome in plain words" {
    const one = try Cli.parse(&.{ "retract", "m-1", "--json" }, "env-name");
    try t.expectEqual(Verb.retract, one.verb.?);
    try t.expectEqualStrings("m-1", one.to.?);
    // SKETERM_PEER_NAME names no sender here, and --name cannot.
    try t.expect(one.json and one.name == null);
    try t.expect((try Cli.parse(&.{"retract"}, null)).to == null);
    try t.expectError(error.NotForVerb, Cli.parse(&.{ "retract", "--name", "x", "m-1" }, null));
    try t.expectError(error.ExtraArgument, Cli.parse(&.{ "retract", "m-1", "m-2" }, null));

    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const now: i64 = 1_000_000_000_000;
    const waits = [_]peermail.RetractWaiting{
        .{ .id = "m-1", .from = "p-a", .from_alias = "arcana", .to = "p-b", .to_alias = "zenit", .sent_ms = now - 240_000, .words = "please push", .at = .mailbox },
        .{ .id = "m-2", .from = "p-a", .to = "box/p-c", .sent_ms = now, .words = "hello", .at = .away, .wanted = true },
    };
    try t.expectEqualStrings(
        \\m-1  to zenit  from arcana  4 minutes ago  waits in its mailbox: "please push"
        \\m-2  to box/p-c  from p-a  just now  on that computer; not known to have been read (asked back already): "hello"
        \\2 sent from this computer; take one back with: sketerm peer retract ID
        \\
    , try retractOutput(a, .{ .waiting = &waits }, false, now));
    try t.expectEqualStrings("nothing that this session (arcana) sent is waiting\n", try retractOutput(a, .{ .of = "arcana" }, false, now));
    const json = try retractOutput(a, .{ .waiting = waits[0..1] }, true, now);
    try t.expect(std.mem.startsWith(u8, json, "{\"kind\":\"waiting\",\"id\":\"m-1\","));

    try t.expectEqualStrings("m-1: UNKNOWN ID, nothing was taken back. No message with that id was sent from this computer, or too long ago to know.\n", try retractOutput(a, .{ .id = "m-1", .results = &.{.{ .outcome = .unknown_id }} }, false, now));
    const read = try retractText(a, "m-1", .{ .to = "p-b", .outcome = .already_read }, .user);
    try t.expectEqualStrings("m-1 to p-b: ALREADY READ. Its session was given it, so it cannot be taken back. Nothing was sent to it about this.", read);
    // Whatever nobody could say reads as that, and never as taken back.
    for (std.enums.values(vocab.RetractReason)) |why| {
        const x = try retractText(a, "m-1", .{ .to = "p-b", .reason = why }, .user);
        try t.expect(std.mem.startsWith(u8, x, "m-1 to p-b: NOT CONFIRMED: "));
        try t.expect(std.mem.indexOf(u8, x, "retracted") == null);
        const line = try retractOutput(a, .{ .id = "m-1", .results = &.{.{ .to = "p-b", .reason = why, .kept = true }} }, true, now);
        try t.expect(std.mem.indexOf(u8, line, "\"outcome\":\"not_confirmed\"") != null and std.mem.indexOf(u8, line, "\"kept\":true") != null);
    }
}
