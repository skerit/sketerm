//! The broker's peer mailboxes: who is registered on which connection,
//! what waits for whom, and what became of it. A pure state machine over
//! an injected wall clock (every call takes `now`) and an injected
//! `Emit` sink, so tests drive it without a daemon; `daemon_peers.zig`
//! is the thin wiring onto client connections.
//!
//! Every message enters its recipient's mailbox and leaves it only by
//! `ack`, or `LATE_KEEP_MS` after its time was up. It is pushed at most once
//! per connection (`delivered_to`), so a server that reconnects gets
//! everything it has not acked again, under the same ids. `dueOf` is the one
//! rule for a message whose time (`ttl_ms`) is up. A durable address's mailbox is
//! one `<dir>/<address>.jsonl` (append per item, rewritten on removal);
//! a non-durable one lives as long as its connection.
//!
//! The wire bodies of the `peer_*` frames are declared here too, beside
//! the state they describe (as `tombstones.zig` does).
//!
//! Aliases: the one home of the alias rules. An alias is a slug
//! (`peeraddr.slugify`) kept with the address like the subject (persisted
//! in `META_EXT`): a requested one, else the session's own name, else its
//! title, else its working directory's name (`defaultAlias`), else a legacy
//! name's own slug. `AliasFrom` says what moves it: a rename of the session
//! does, a later title does not. What it was before still reaches the
//! address until somebody else has it (`Box.former`). A live holder forces
//! the next suffix; a gone holder's
//! alias is RESUMED: its mailbox and subject move to the new address
//! (`yieldBox`). Uniqueness across hosts is the hub's: a member assigns
//! from its last view of the network, and the hub answers a conflicting
//! newer claim with a `Grant` in its presence relay.
//!
//! Federation: a `Route` is one link to another host's broker (on the hub,
//! one per federated domain; on a member, the one uplink to the hub). Each
//! route has ONE outbound `Box` (`+<domain>`, `+` for the uplink) under the
//! same bounds, TTL and persistence as a mailbox. An item leaves it only
//! when the far broker answers `stored`, so a link that drops mid-flight
//! loses nothing; the far side recognises a redelivered id. Addresses are
//! rewritten only on the hub (`peeraddr.qualify`/`localize`).
//!
//! Retraction: `peerledger` keeps who may have shown each message and what
//! became of it; `peerretract` says who may answer for one that left its
//! mailbox. `settle` is the one way a message is taken back, `end` the one
//! place where one ends. A message that nobody asked back never notices: the
//! ledger only follows it. One that was asked back leaves its mailbox at once
//! (`forget`) and is not taken again (`Ledger.isBack`).

const std = @import("std");
const repeat = @import("../util/repeat.zig").repeat;
const c = @import("../c.zig").c;
const vocab = @import("../agent/vocab.zig");
const peeraddr = @import("../ipc/peeraddr.zig");
const ids = @import("../util/ids.zig");
const pathz = @import("../util/pathz.zig");
const atomicwrite = @import("../util/atomicwrite.zig");
const readfile = @import("../util/readfile.zig");

const peerwake = @import("peerwake.zig");
const peerhold = @import("peerhold.zig");
const peerledger = @import("peerledger.zig");
const peerretract = @import("peerretract.zig");
const Entry = peerledger.Entry;
pub const Instance = peerhold.Instance;
pub const Proc = peerretract.Proc;
pub const RetractReq = peerretract.RetractReq;
pub const RetractReply = peerretract.RetractReply;
pub const RetractResult = peerretract.Result;
pub const RetractWaiting = peerretract.Waiting;
pub const Recall = peerretract.Recall;
pub const Recalled = peerretract.Recalled;
pub const PeerState = vocab.PeerState;
pub const PeerOutcome = vocab.PeerOutcome;
pub const RefuseReason = vocab.RefuseReason;
pub const PeerLink = vocab.PeerLink;
pub const PeerFederation = vocab.PeerFederation;
pub const PeerLinkDirection = vocab.PeerLinkDirection;
pub const PeerLinkWhy = vocab.PeerLinkWhy;
pub const PeerWork = vocab.PeerWork;
/// Longest `HostInfo.detail` kept (bytes of UTF-8).
pub const LINK_DETAIL_MAX: usize = 200;

/// A message text above this many bytes is refused `too_large`.
pub const PEER_TEXT_MAX: usize = 64 * 1024;
/// A mailbox holding this many messages refuses more (`mailbox_full`).
pub const PEER_MAIL_MAX: usize = 256;
/// A mailbox holding this many text bytes refuses more (`mailbox_full`).
pub const PEER_MAIL_MAX_BYTES: usize = 1024 * 1024;
/// Dropped ids remembered per recipient (`expired_while_away`).
pub const EXPIRED_RING: usize = 64;
/// How long a message nobody read in its time is still kept for its
/// session's next life, and a notice for its owner's (wall ms).
pub const LATE_KEEP_MS: i64 = 7 * 24 * 3_600_000;
/// A message whose time was up went out as a wake: not acked this long
/// after (wall ms; never longer than the TTL), its sender is told.
pub const WAKE_GRACE_MS: i64 = 10 * 60_000;
/// How long a gone durable mailbox holding nothing is kept when mail never
/// expires (`ttl_ms` 0); otherwise it is kept for the mail TTL.
pub const GONE_KEEP_MS: i64 = 6 * 3_600_000;
/// How long a gone durable mailbox holding nothing but a subject is kept,
/// so a session returning within it still finds what its user set.
pub const GONE_SUBJECT_KEEP_MS: i64 = 7 * 24 * 3_600_000;
/// How long after a start nothing is forgotten (wall ms): the sessions that
/// run register again within seconds, those of a computer that was off
/// when their user starts them.
pub const LOAD_GRACE_MS: i64 = 3_600_000;
/// How old the time a server was last here may get on disk while it is.
const SEEN_KEEP_MS: i64 = 24 * 3_600_000;
/// Gone non-durable addresses remembered (`not_durable_gone`).
pub const GONE_RING: usize = 256;
/// Message ids are this prefix plus `ID_CHARS` alphabet characters.
pub const ID_PREFIX = "m-";
pub const ID_CHARS = 8;
pub const ID_LEN = ID_PREFIX.len + ID_CHARS;
/// A mailbox file larger than this is not loaded (JSON escaping of a
/// full mailbox stays well below it).
pub const FILE_MAX: usize = 16 * 1024 * 1024;
/// Mailbox files are named `<address>` plus this.
pub const FILE_EXT = ".jsonl";
/// A registration's facts document longer than this (as JSON) is dropped.
pub const FACTS_MAX: usize = 4096;
/// Longest `model` / `last_notification` kept from a registration.
pub const PRESENCE_TEXT_MAX: usize = 128;
/// Longest subject (bytes of UTF-8) a peer may carry.
pub const SUBJECT_MAX: usize = 200;
/// Longest note (bytes of UTF-8) a peer may carry: one short line.
pub const NOTE_MAX: usize = 120;
/// A note not set again for this long (wall ms) is stale: no list and no
/// message header shows it.
pub const NOTE_STALE_MS: i64 = 4 * 3_600_000;
/// A durable address's own state beside its mailbox: `<address>` + this
/// holds `AddressMeta`. It never ends in `FILE_EXT`, so `load` never
/// reads it as a mailbox, and an older broker ignores it.
pub const META_EXT = ".meta.json";
/// Beside a durable mailbox: ids its server showed while it had no daemon to
/// ack them to, one a line (`SelfInfo.shown_file`). The server writes it, this
/// broker reads it before it decides anything about that mailbox.
pub const SHOWN_EXT = ".shown";
/// The ledger forgets what is too old at most this often (wall ms).
const PRUNE_EVERY_MS: i64 = 10 * 60_000;
/// Ids of relayed items recently taken, so a redelivery after a lost
/// `stored` answer is not taken twice.
pub const SEEN_RING: usize = 256;
/// An identical text from one sender to one recipient within this long
/// (wall ms) is not sent again: the sender gets the first send's id and
/// outcome marked `duplicate`. It only absorbs a retry after a lost or late
/// answer (a client waits 10 s), so a short answer repeated for a later
/// question a minute on still goes out.
pub const DUP_WINDOW_MS: i64 = 60_000;
/// Recent local sends remembered for `DUP_WINDOW_MS` (a bound, not a quota).
pub const DUP_RING: usize = 256;
/// A sender waits this long (wall ms) for the far broker's answer to a
/// relayed send before it is told `queued` / `host_unreachable`.
pub const PENDING_MS: i64 = 5_000;
/// Outbound mailboxes are `<this><route>`, a name no peer address can have.
pub const ROUTE_PREFIX = "+";
/// Addresses one `peer_send` `to_list` may name (after duplicates collapse).
pub const PEER_TO_MAX: usize = 32;
/// An address with no live server whose session's hooks or status line
/// reported within this long (wall ms) reads `no_mcp`: the session runs,
/// its MCP server is down. Far above the 5 s status line refresh, so a
/// few missed runs never flip it; a session that ended without its
/// `SessionEnd` hook reads gone at most this long after.
pub const HOOK_FRESH_MS: i64 = 120_000;

// ---------------------------------------------------------------- wire

/// Who sent a message, stamped by the broker from the sender's registration.
pub const From = struct {
    address: []const u8 = "",
    host: []const u8 = "",
    cwd: []const u8 = "",
    app: []const u8 = "",
    pid: i32 = 0,
    /// The sender's alias when it sent, empty = none (or a broker that
    /// predates aliases).
    alias: []const u8 = "",
};

/// Why a subject is refused.
pub const SubjectError = error{ SubjectTooLong, SubjectNotText };

/// The text rule subjects and notes share: UTF-8 with no control
/// character (C0, DEL or C1), so no newline or tab.
fn oneLine(text: []const u8) bool {
    const view = std.unicode.Utf8View.init(text) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return false;
    }
    return true;
}

/// The one rule for a peer's subject: at most `SUBJECT_MAX` bytes of
/// `oneLine` text; "" clears it.
pub fn checkSubject(text: []const u8) SubjectError!void {
    if (text.len > SUBJECT_MAX) return error.SubjectTooLong;
    if (!oneLine(text)) return error.SubjectNotText;
}

/// The refusal every surface prints for `e`.
pub fn subjectRefusal(e: SubjectError) []const u8 {
    return switch (e) {
        error.SubjectTooLong => "the subject is longer than 200 bytes",
        error.SubjectNotText => "the subject must be UTF-8 text without control characters (no newlines or tabs)",
    };
}

/// Why a note is refused.
pub const NoteError = error{ NoteTooLong, NoteNotText };

/// The one rule for a peer's note (what its own assistant says it is
/// doing, unlike the user's subject): surrounding whitespace trimmed, then
/// at most `NOTE_MAX` bytes of `oneLine` text; "" clears it.
/// @return the trimmed note.
pub fn checkNote(text: []const u8) NoteError![]const u8 {
    const v = std.mem.trim(u8, text, " \t\r\n");
    if (v.len > NOTE_MAX) return error.NoteTooLong;
    if (!oneLine(v)) return error.NoteNotText;
    return v;
}

/// The refusal every surface prints for `e`.
pub fn noteRefusal(e: NoteError) []const u8 {
    return switch (e) {
        error.NoteTooLong => std.fmt.comptimePrint("the note is longer than {d} bytes: keep it to one short line", .{NOTE_MAX}),
        error.NoteNotText => "the note must be one line of UTF-8 text without control characters (no newline or tab inside it)",
    };
}

/// `note` as a reader may see it at `now`: "" once it is `NOTE_STALE_MS`
/// old (`note_ms` is when it was set, on the reader's clock).
pub fn freshNote(note: []const u8, note_ms: i64, now: i64) []const u8 {
    return if (note.len > 0 and now - note_ms <= NOTE_STALE_MS) note else "";
}

/// What `<address>` + `META_EXT` holds.
pub const AddressMeta = struct {
    subject: []const u8 = "",
    alias: []const u8 = "",
    /// Where the alias came from, an `AliasFrom` by name; "" = a daemon
    /// from before that was kept wrote this.
    alias_from: []const u8 = "",
    /// The slug the alias was made of (`Box.alias_of`).
    alias_of: []const u8 = "",
    /// `Box.former`, the latest first.
    former: []const []const u8 = &.{},
    /// Only for a daemon from before `alias_from`, which gives an address
    /// without it its session's title as a subject.
    titled: bool = true,
    /// `alias_from` is `dir`, for such a daemon.
    alias_from_dir: bool = false,
    /// Wall ms its last server left (`Box.last_seen_ms`); 0 = unknown.
    last_seen_ms: i64 = 0,
};

/// `peer_register` body; re-sent whenever a field changes.
pub const RegisterReq = struct {
    /// Empty = the broker mints an `anon-` address.
    address: []const u8 = "",
    durable: bool = false,
    app: []const u8 = "",
    cwd: []const u8 = "",
    pid: i32 = 0,
    state: PeerState = .unknown,
    /// The session's known facts (`data/agents/facts.json` names to
    /// numbers), from its statusline; null = none reported. Not an object,
    /// or above `FACTS_MAX`, is dropped.
    facts: ?std.json.Value = null,
    /// The model the session reports (its statusline), empty = unknown.
    model: []const u8 = "",
    /// What the session's conversation is resumed by; null = not reported
    /// to this server yet, which leaves what is known of the same client.
    /// One that is no `vocab.validConversationId` makes it unknown.
    conversation: ?[]const u8 = null,
    /// The latest notification type its hooks reported, empty = none.
    last_notification: []const u8 = "",
    /// What the session works on, set by its user (`sketerm peer
    /// subject`, through the server): null = unchanged, "" = clear it.
    /// The broker keeps it with the address, not with the connection, so
    /// a server that starts again under a durable name finds it there.
    subject: ?[]const u8 = null,
    /// This client reads slow mail: it holds a `quiet` delivery for the
    /// session's next turn instead of waking it, and parses the outcome
    /// `queued_slow` and the reasons `dormant`/`loop_limited`. A client
    /// without it gets every message as a wake and older words
    /// (`PeerOutcome.compat`).
    slow_mail: bool = false,
    /// A held message that comes again without `quiet` wakes the session
    /// (its time is up). A client without it ignores an id it holds, so
    /// it is given such a message under a new id.
    wakes_held: bool = false,
    /// The alias this client asks for (its slug is taken; welcome
    /// `peer_alias`): null = none asked, keep what the address holds. A
    /// live holder suffixes it, unless `alias_explicit` (the user's own
    /// `sketerm peer alias`), which is then refused (`SelfInfo.alias_refused`).
    alias: ?[]const u8 = null,
    alias_explicit: bool = false,
    /// Messages reach the session without its asking: a Claude Code
    /// channel, or a follower such as the opencode plugin's (welcome
    /// `peer_polls`). false = the session polls: mail waits for its next
    /// turn or `peer_read`. null = a server that predates it (unknown,
    /// never read as polling).
    armed: ?bool = null,
    /// The process that started this server (its MCP client), whose hooks
    /// report the session's presence (`HookPresence`); 0 = not given.
    client_pid: i32 = 0,
    /// This client answers `peer_recall`: it takes back a message it holds
    /// and has not handed out, or says when it did (welcome `peer_retract`).
    recalls: bool = false,
};

/// `peer_list_req` body.
pub const ListReq = struct {
    req: u32 = 0,
};

/// One message dropped from this address's mailbox before it was read.
pub const Expired = struct {
    id: []const u8,
    from: []const u8,
    /// The sender's alias when it sent, "" = none (it reads as `from`).
    from_alias: []const u8 = "",
    sent_ms: i64,
    expired_ms: i64,
};

/// The registering connection's own view, carried by the unsolicited
/// `peer_list` (req 0) that answers every `peer_register`.
pub const SelfInfo = struct {
    address: []const u8,
    durable: bool,
    /// The requested name was held by another live server; `address` is
    /// a minted anon one instead.
    name_taken: bool = false,
    requested: []const u8 = "",
    /// 0 = mail never expires (or expires in under an hour: see `ttl_ms`).
    ttl_hours: u32 = 0,
    ttl_ms: i64 = 0,
    /// Only to a client with `RegisterReq.wakes_held`: an older one wakes
    /// its session for each of these.
    expired_while_away: []const Expired = &.{},
    /// The address's alias, empty = none.
    alias: []const u8 = "",
    /// An explicit alias request was refused: the live holder's address.
    alias_refused: []const u8 = "",
    /// Where a server that lost this daemon notes the ids it handed out
    /// since (`SHOWN_EXT`), "" = nowhere (this daemon keeps nothing on disk).
    shown_file: []const u8 = "",
};

pub const PeerInfo = struct {
    address: []const u8,
    host: []const u8 = "",
    app: []const u8 = "",
    cwd: []const u8 = "",
    pid: i32 = 0,
    state: PeerState = .unknown,
    durable: bool = false,
    live: bool = false,
    last_seen_ms: i64 = 0,
    pending: u32 = 0,
    name_taken: bool = false,
    /// Its server reported it cannot push messages into the session
    /// (`RegisterReq.armed` false): mail waits for its next turn or
    /// `peer_read`.
    polls: bool = false,
    /// No server of this address is live, but its session's hooks or status
    /// line reported within `HOOK_FRESH_MS`: the session runs, its MCP
    /// server is down (`state` stays `gone`; `last_seen_ms` is that report).
    no_mcp: bool = false,
    /// What the peer's registration reported (`RegisterReq`).
    facts: ?std.json.Value = null,
    model: []const u8 = "",
    last_notification: []const u8 = "",
    /// The user-set subject of the address, empty = none.
    subject: []const u8 = "",
    /// The note its own assistant set (`checkNote`), empty = none or
    /// stale (`freshNote`); it lives only while a server of the address does.
    note: []const u8 = "",
    /// Wall ms the note was set (0 = none); a relay carries it as an age.
    note_ms: i64 = 0,
    /// Federation: the host whose link this entry came over (empty = local).
    via_host: []const u8 = "",
    /// Federation: the state of the link it is reached through (null = local).
    link: ?PeerLink = null,
    /// Federation: why that link is not up (the host's `HostInfo.why`).
    link_why: ?PeerLinkWhy = null,
    /// The address's alias, empty = none (or a broker that predates them).
    alias: []const u8 = "",
    /// Aliases it had before that nobody has now: mail to one reaches it.
    /// A hub from before this passes none on, and then only this address's
    /// own host still knows them.
    former: []const []const u8 = &.{},
    /// What its session runs besides its main turn, as its daemon reads
    /// its screen (`mux/peerwork.zig`); null = nothing, or not read (a
    /// session outside sketerm, an app without a screen reader, an older
    /// daemon).
    work: ?PeerWork = null,
};

/// An assistant whose session runs, as `Store.present` lists it.
pub const Present = struct {
    address: []const u8,
    /// Its server is connected; what only a server reports is unknown otherwise.
    live: bool,
    state: PeerState,
    alias: []const u8,
    subject: []const u8,
    note: []const u8 = "",
    note_age_ms: ?i64 = null,
    model: []const u8 = "",
    /// "" = not known.
    conversation: []const u8 = "",
    context_pct: ?u8 = null,
};

/// One federated host as this broker sees it.
pub const HostInfo = struct {
    host: []const u8,
    link: PeerLink,
    /// Wall ms of the last word over its link; 0 = never.
    last_seen_ms: i64 = 0,
    /// Which side dials this host's link; null for a host reported over
    /// another link.
    direction: ?PeerLinkDirection = null,
    /// Why the link is not up (null while it is, or from a broker that
    /// predates reasons): where it failed, as `peerlink` saw it.
    why: ?PeerLinkWhy = null,
    /// What that failure said (ssh's line, the far daemon's words, its
    /// version); "" = nothing more.
    detail: []const u8 = "",
    /// The next dial is due in this many ms; 0 = none is waiting (or
    /// another host's link, whose schedule is not relayed).
    retry_in_ms: i64 = 0,
    /// A redial is under way; `why` is still the last failure's.
    redialing: bool = false,
};

/// `peer_list` body. `req` echoes `peer_list_req`; 0 = the answer to a
/// `peer_register`, which also carries `self`.
pub const ListReply = struct {
    req: u32 = 0,
    self: ?SelfInfo = null,
    peers: []const PeerInfo = &.{},
    /// Federated hosts and their links (empty without federation).
    hosts: []const HostInfo = &.{},
    federation: PeerFederation = .off,
};

/// `peer_send` body. `to_list` (welcome `peer_slow_mail`) sends ONE
/// message, one id, to each address, duplicates collapsed, at most
/// `PEER_TO_MAX`; `to` is then ignored.
pub const SendReq = struct {
    req: u32 = 0,
    to: []const u8 = "",
    text: []const u8 = "",
    reply_to: ?[]const u8 = null,
    /// Never wake the recipient: slow mail (welcome `peer_slow_mail`).
    quiet: bool = false,
    to_list: []const []const u8 = &.{},
};

/// What became of a message for one address of a `to_list`.
pub const RecipientResult = struct {
    to: []const u8,
    outcome: PeerOutcome,
    reason: ?RefuseReason = null,
    to_state: ?PeerState = null,
    /// The recipient polls (`PeerInfo.polls`): handed to its server, read
    /// only with its next turn or `peer_read`.
    to_polls: bool = false,
    /// The recipient has no live server but its session runs (`PeerInfo.no_mcp`).
    to_no_mcp: bool = false,
    /// An identical send to this recipient within `DUP_WINDOW_MS` already
    /// went out: nothing was sent, the outcome is that send's (welcome
    /// `peer_send_dedup`; absent = not a duplicate).
    duplicate: bool = false,
    /// Set only when this recipient holds the message under another id
    /// than the reply's: a duplicate of an earlier send, under its id.
    id: ?[]const u8 = null,
};

/// `peer_send_reply` body; `id` is empty when refused. A `to_list` send
/// answers in `results`, one per address in the list's order.
pub const SendReply = struct {
    req: u32 = 0,
    id: []const u8 = "",
    outcome: PeerOutcome = .refused,
    reason: ?RefuseReason = null,
    to_state: ?PeerState = null,
    to_polls: bool = false,
    to_no_mcp: bool = false,
    /// As `RecipientResult.duplicate`: `id` names the earlier send.
    duplicate: bool = false,
    results: []const RecipientResult = &.{},

    /// A single send's answer as the one recipient's line.
    pub fn single(self: SendReply, to: []const u8) RecipientResult {
        return .{ .to = to, .outcome = self.outcome, .reason = self.reason, .to_state = self.to_state, .to_polls = self.to_polls, .to_no_mcp = self.to_no_mcp, .duplicate = self.duplicate };
    }

    /// A `to_list` send's answer; the top-level outcome fields repeat the
    /// first recipient's for a client that reads only those.
    pub fn list(req: u32, id: []const u8, results: []const RecipientResult) SendReply {
        const first = if (results.len > 0) results[0] else RecipientResult{ .to = "", .outcome = .refused };
        return .{ .req = req, .id = id, .outcome = first.outcome, .reason = first.reason, .to_state = first.to_state, .to_polls = first.to_polls, .to_no_mcp = first.to_no_mcp, .duplicate = first.duplicate, .results = results };
    }
};

/// `peer_ack` body: ids the server has handed to its client.
pub const AckReq = struct {
    ids: []const []const u8 = &.{},
};

/// `peer_deliver` body: one message for the receiving connection.
pub const Deliver = struct {
    id: []const u8,
    from: From = .{},
    to: []const u8 = "",
    sent_ms: i64 = 0,
    text: []const u8 = "",
    reply_to: ?[]const u8 = null,
    /// Broker wall clock at delivery minus `sent_ms`.
    age_ms: i64 = 0,
    sender_live: bool = false,
    /// The sender's presence at delivery: its registration's state, `gone`
    /// when its server is not live. Null from a broker that predates it.
    sender_state: ?PeerState = null,
    /// The recipient had no live server when it was sent.
    queued: bool = false,
    /// The sender's user-set subject at delivery, empty = none (or a
    /// broker that predates it).
    sender_subject: []const u8 = "",
    /// The sender's own note at delivery (`PeerInfo.note`), empty = none,
    /// stale, or a broker that predates notes.
    sender_note: []const u8 = "",
    /// Slow mail: the server hands it with the session's next turn (or
    /// `peer_read`) and never wakes the session with it.
    quiet: bool = false,
};

/// `peer_event` body: what became of a message this connection sent.
pub const Event = struct {
    id: []const u8,
    outcome: PeerOutcome = .expired,
    reason: ?RefuseReason = null,
    to: []const u8 = "",
    /// The recipient's alias, "" = none (it reads as `to`).
    to_alias: []const u8 = "",
    /// How long it waited.
    queued_ms: i64 = 0,
    /// Slow mail, as `Deliver.quiet`: the owner is dormant.
    quiet: bool = false,
    /// `expired`: nobody read it in its time, but it is kept
    /// (`LATE_KEEP_MS`) and still handed to its recipient's next turn.
    /// Absent = it is gone.
    kept: bool = false,
};

/// `peer_hub_hello` body.
pub const HubHello = struct {
    /// The hub's own host name: its peers are `<host>/name` on the member.
    host: []const u8 = "",
    /// The name the hub knows the member by (its `[domain.<name>]`).
    as: []const u8 = "",
    /// The hub reads slow mail and keys relays by (id, to) (welcome `peer_slow_mail`).
    slow_mail: bool = false,
    /// The hub's daemon (`peerhold.Instance`); empty from an older hub.
    instance: Instance = .{},
    /// The hub beats on this link and takes beats (`peer_link_beat`).
    beat: bool = false,
    /// The hub takes `retract` relays and answers `fate` (welcome `peer_retract`).
    retracts: bool = false,

    pub fn far(self: HubHello) Far {
        return .{ .instance = self.instance, .beats = self.beat, .slow = self.slow_mail, .retracts = self.retracts };
    }
};

/// `peer_member_hello` body.
pub const MemberHello = struct {
    /// The member's host: the hub's `[domain.<host>]` with `peer_link = inbound`.
    host: []const u8 = "",
    /// As `HubHello.slow_mail`, for the member.
    slow_mail: bool = false,
    /// As `HubHello.instance`, the member's daemon.
    instance: Instance = .{},
    /// As `HubHello.beat`, for the member.
    beat: bool = false,
    /// As `HubHello.retracts`, for the member.
    retracts: bool = false,

    pub fn far(self: MemberHello) Far {
        return .{ .instance = self.instance, .beats = self.beat, .slow = self.slow_mail, .retracts = self.retracts };
    }
};

/// What one end of a link knows of the far broker: from its hello, or
/// (a hub's dial) from its welcome.
pub const Far = struct {
    instance: Instance = .{},
    /// It beats and takes beats (`peerhold`).
    beats: bool = false,
    /// It reads slow mail and keys relays by (id, to).
    slow: bool = false,
    /// It takes `retract` relays and answers `fate`; an older one could not
    /// read either.
    retracts: bool = false,
};

/// The `.err` body a link end refuses a hello with. `link_held`: another
/// daemon of that host holds a live link (`peerhold.admit`), and the
/// refused one dials again only after `peerhold.HELD_RETRY_MS`. A daemon
/// that predates it reads `error` alone.
pub const LinkRefused = struct {
    @"error": []const u8 = "",
    @"for": []const u8 = "",
    link_held: bool = false,
};

/// `peer_subject` body. On a broker connection `address` names the peer
/// (a live one or a durable address of this host); on a connection
/// attached to a session it is empty and the peer is the one whose
/// process runs in that session's tree.
pub const SubjectReq = struct {
    req: u32 = 0,
    address: []const u8 = "",
    /// Null = only ask; "" = clear it.
    subject: ?[]const u8 = null,
    /// On an attached session only: the title the user gave it in the
    /// viewer (pane or tab), which its peer's alias is made of when it has
    /// no name of its own (`offerNames`). Null = unchanged, "" = none.
    title: ?[]const u8 = null,
    /// On a broker connection only (welcome `peer_note`): set ("" clears)
    /// the note of the live peer `address`. Null = unchanged.
    note: ?[]const u8 = null,
};

/// `peer_subject_reply` body, echoing `req`.
pub const SubjectReply = struct {
    req: u32 = 0,
    found: bool = false,
    address: []const u8 = "",
    subject: []const u8 = "",
    /// The address's fresh note, "" = none.
    note: []const u8 = "",
    /// Why a set was refused (`subjectRefusal`, `noteRefusal`, `NOT_LIVE_NOTE`).
    refused: ?[]const u8 = null,
};

/// Why a note for an address with no live server is refused.
pub const NOT_LIVE_NOTE = "no live peer holds that address: a note lives only while its peer runs";

/// `peer_hook_presence` body: a session's hook or status line found no
/// live server of its own and reports to the broker instead. The broker
/// matches `ancestry` (the reporting process's, nearest first) against the
/// client pid each gone address's last server registered with
/// (`RegisterReq.client_pid`), the rule the hook uses to find its servers
/// in the registry. No reply.
pub const HookPresence = struct {
    ancestry: []const i32 = &.{},
    /// The state the hook event means; null = no change (a status line).
    state: ?PeerState = null,
    /// `RegisterReq.conversation`; null = the event does not say.
    conversation: ?[]const u8 = null,
};

/// The peer running in a session's process tree, as the session's worker
/// tells its viewers (`session_meta` `peer`); empty address = none.
pub const SessionPeer = struct {
    address: []const u8 = "",
    subject: []const u8 = "",
    /// The peer's app (`RegisterReq.app`): the worker reads the session's
    /// screen for an app with a screen reader (`mux/peerwork.zig`).
    app: []const u8 = "",
    /// The peer's server pid: a new server of the same address is a new
    /// peer to report to (the broker tells the worker again).
    pid: i32 = 0,
};

/// A worker's control `'W'` payload: what the session of `address` runs
/// besides its main turn, read off its screen.
pub const WorkReport = struct {
    address: []const u8 = "",
    work: PeerWork = .{},
};

/// What one `peer_hub_relay` / `peer_member_relay` carries.
pub const RelayKind = enum {
    /// The sender's peers (`peers`, and on the hub's side `hosts`).
    presence,
    /// One message; answered by `stored`.
    mail,
    /// What became of a message (`owner` sent it); answered by `stored`.
    event,
    /// The far broker took (or refused) item `id` of kind `of`.
    stored,
    /// The sender of message `id` for `to` wants it back; answered by `fate`.
    /// Only to a far side that said `retracts`.
    retract,
    /// What became of message `id`, to the side it came from: the answer to
    /// `retract`, and sent unasked once it was read. As `retract`.
    fate,
};

/// `peer_hub_relay` / `peer_member_relay` body; which fields are set
/// follows `kind`. No wall time crosses a link: every time travels as an
/// age on the sender's clock and is rebased on the receiver's (`RelayAge`),
/// so hosts with skewed clocks agree on ages and TTLs. `peers` and `hosts`
/// carry `last_seen_ms` as such an age.
pub const Relay = struct {
    kind: RelayKind,
    id: []const u8 = "",
    from: From = .{},
    to: []const u8 = "",
    /// `event`: the address the event is for.
    owner: []const u8 = "",
    /// `event`: the recipient's alias (`Event.to_alias`).
    to_alias: []const u8 = "",
    /// `mail`: ms since it was sent, at the sending broker. `fate`: since it
    /// was read, -1 = not known.
    age_ms: i64 = 0,
    text: []const u8 = "",
    reply_to: ?[]const u8 = null,
    outcome: PeerOutcome = .delivered,
    reason: ?RefuseReason = null,
    to_state: ?PeerState = null,
    /// `stored`: the recipient polls (`SendReply.to_polls`).
    to_polls: bool = false,
    /// `stored`: the recipient has no live server but its session runs.
    to_no_mcp: bool = false,
    /// `event`: how long the message waited (already a duration).
    queued_ms: i64 = 0,
    /// `event`: `Event.kept`.
    kept: bool = false,
    /// `stored`: whether `id` named a message or an event.
    of: Item.Kind = .message,
    peers: []const PeerInfo = &.{},
    hosts: []const HostInfo = &.{},
    /// `mail`: slow mail (`SendReq.quiet`); a far broker without
    /// `slow_mail` ignores it and wakes the recipient.
    quiet: bool = false,
    /// `presence` from the hub: aliases it decided for the receiving
    /// member's own peers (a newer claim that conflicted), addresses as
    /// the member names them. A member that predates aliases ignores it.
    grants: []const Grant = &.{},
    /// `fate`: what became of it, and why nobody can say.
    fate: ?vocab.RetractOutcome = null,
    fate_why: ?vocab.RetractReason = null,
};

/// The alias the hub decided for one peer of a member.
pub const Grant = struct {
    address: []const u8,
    alias: []const u8,
};

/// The one rule for times on a relay: an age out, a local time back in;
/// the link's transit time is ignored. A negative age is read as 0.
const RelayAge = struct {
    fn of(now: i64, at_ms: i64) i64 {
        return @max(0, now - at_ms);
    }

    fn at(now: i64, age_ms: i64) i64 {
        return now - @max(0, age_ms);
    }

    /// A `last_seen_ms` of 0 (never) travels as -1, so an age of 0 stays "just now".
    fn seenAgo(now: i64, seen_ms: i64) i64 {
        return if (seen_ms == 0) -1 else of(now, seen_ms);
    }

    fn seenAt(now: i64, ago_ms: i64) i64 {
        return if (ago_ms < 0) 0 else at(now, ago_ms);
    }
};

// --------------------------------------------------------------- store

/// What the store hands its owner, synchronously.
pub const Out = union(enum) {
    deliver: Deliver,
    event: Event,
    /// The deferred answer to a relayed `peer_send` (`conn` sent it).
    reply: SendReply,
    /// One federation item for the link `conn`.
    relay: Relay,
    /// A persistence or drop notice for the log; `conn` is 0.
    warn: []const u8,
    /// The live peer on `conn` was given another alias, or took over the
    /// address it asked for (`promote`): it is owed its own view again (an
    /// unsolicited `peer_list` req 0 carrying `self`).
    self_changed,
    /// Federation: one `peer_link_beat` for the link `conn`.
    beat,
    /// Federation: the link `conn` is closed (replaced or silent); its
    /// connection carries no route any more. Static text: why.
    hangup: []const u8,
    /// The live server on `conn` is asked for a message back.
    recall: Recall,
    /// The deferred answer to a `peer_retract` of `conn`.
    retract_reply: RetractReply,
};

/// The owner's sink. @return whether the item reached a live connection.
pub const Emit = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, conn: u32, out: Out) bool,

    fn call(self: Emit, conn: u32, out: Out) bool {
        return self.func(self.ctx, conn, out);
    }
};

/// One mailbox line; also the persisted form.
pub const Item = struct {
    kind: Kind = .message,
    id: []const u8 = "",
    from: From = .{},
    to: []const u8 = "",
    /// Message: when it was sent. Event: when it was raised. TTL counts from here.
    sent_ms: i64 = 0,
    text: []const u8 = "",
    reply_to: ?[]const u8 = null,
    queued: bool = false,
    outcome: PeerOutcome = .expired,
    reason: ?RefuseReason = null,
    queued_ms: i64 = 0,
    /// An event in an outbound mailbox: the far-side address it is for.
    owner: []const u8 = "",
    /// An event: its recipient's alias (`Event.to_alias`).
    to_alias: []const u8 = "",
    /// A message: slow mail (`Deliver.quiet`), decided when it was routed.
    quiet: bool = false,
    /// A message: wall ms its time was up and it went out as a wake; 0 = not yet.
    woken_ms: i64 = 0,
    /// A message: wall ms its sender was told that nobody read it in its
    /// time (`Event.kept`); 0 = not told. It is slow mail from then on.
    expired_ms: i64 = 0,
    /// A message: the id its sender knows, when it went to its server again
    /// under another (`Store.wakeWith`); "" = `id`.
    sent_id: []const u8 = "",
    /// An event: `Event.kept`.
    kept: bool = false,

    /// The id the message's sender knows it by.
    fn sentId(self: *const Item) []const u8 {
        return if (self.sent_id.len > 0) self.sent_id else self.id;
    }

    pub const Kind = enum { message, event };
};

const Stored = struct {
    arena: std.heap.ArenaAllocator,
    item: Item,
    /// The connection it was last pushed to; 0 = none.
    delivered_to: u32 = 0,
};

const ExpiredEntry = struct {
    id_buf: [ID_LEN]u8 = undefined,
    id_len: u8 = 0,
    from_buf: [peeraddr.ADDRESS_MAX]u8 = undefined,
    from_len: u16 = 0,
    from_alias_buf: [peeraddr.ALIAS_MAX]u8 = undefined,
    from_alias_len: u8 = 0,
    sent_ms: i64 = 0,
    expired_ms: i64 = 0,
};

const Box = struct {
    address: []u8,
    durable: bool,
    items: std.ArrayList(*Stored) = .empty,
    expired: [EXPIRED_RING]ExpiredEntry = undefined,
    expired_len: usize = 0,
    expired_head: usize = 0,
    last_seen_ms: i64 = 0,
    /// Owned; the user-set subject, "" = none. Persisted beside a durable
    /// mailbox (`META_EXT`); a non-durable one lives as long as the box.
    subject: []u8 = &.{},
    /// Owned; the address's alias, "" = none. Kept like the subject.
    alias: []u8 = &.{},
    alias_from: AliasFrom = .unknown,
    /// Owned; the slug of the session name the alias was made of, which is
    /// how a rename is told from the same name offered again. The alias
    /// itself does not tell: it can have a suffix, and so can a name.
    alias_of: []u8 = &.{},
    /// Owned, each too; the aliases it had before, the latest first, at most
    /// `FORMER_MAX`. Each still reaches it until somebody else has it.
    former: std.ArrayList([]u8) = .empty,
    /// The client pid its last live server registered (`RegisterReq.client_pid`).
    client_pid: i32 = 0,
    /// Wall ms of the last hook report while no server was live; 0 = none.
    hook_ms: i64 = 0,
    /// What its session last said it was doing, through its last server or
    /// a hook since; only for an address without a live server.
    last_state: PeerState = .unknown,
    /// Owned; what the conversation of `client_pid` was last resumed by,
    /// through its last server or a hook since, "" = not known. Not
    /// persisted: a restart ends the client too.
    last_conversation: []u8 = &.{},
    /// What its live session runs besides its main turn (`setWork`).
    work: PeerWork = .{},
    /// Owned; what its own assistant says it is doing (`setNote`), "" =
    /// none. Only while a server of the address is live; never persisted.
    note: []u8 = &.{},
    /// Wall ms the note was last set; 0 = none.
    note_ms: i64 = 0,

    /// Its session runs while its server is down (`PeerInfo.no_mcp`).
    fn noMcp(self: *const Box, now: i64) bool {
        return self.hook_ms > 0 and now - self.hook_ms <= HOOK_FRESH_MS;
    }

    /// Wall ms of its last sign of life, never before `floor`.
    fn lastActive(self: *const Box, floor: i64) i64 {
        var at = @max(self.last_seen_ms, self.hook_ms);
        if (at == 0) at = floor;
        for (self.expired[0..self.expired_len]) |e| at = @max(at, e.expired_ms);
        return at;
    }

    fn messageCount(self: *const Box) usize {
        var n: usize = 0;
        for (self.items.items) |s| n += @intFromBool(s.item.kind == .message);
        return n;
    }

    fn textBytes(self: *const Box) usize {
        var n: usize = 0;
        for (self.items.items) |s| if (s.item.kind == .message) {
            n += s.item.text.len;
        };
        return n;
    }

    /// An outbound (route) mailbox rather than a peer's.
    fn isRoute(self: *const Box) bool {
        return std.mem.startsWith(u8, self.address, ROUTE_PREFIX);
    }

    /// Item `id` of `kind` for recipient `to` (null: any recipient).
    fn findTo(self: *const Box, id: []const u8, kind: Item.Kind, to: ?[]const u8) ?usize {
        for (self.items.items, 0..) |s, i| {
            if (s.item.kind != kind or !std.mem.eql(u8, s.item.id, id)) continue;
            if (to) |x| if (!std.mem.eql(u8, s.item.to, x)) continue;
            return i;
        }
        return null;
    }

    /// A message `id` for a recipient other than `to`.
    fn findOther(self: *const Box, id: []const u8, to: []const u8) ?usize {
        for (self.items.items, 0..) |s, i| {
            if (s.item.kind == .message and std.mem.eql(u8, s.item.id, id) and !std.mem.eql(u8, s.item.to, to)) return i;
        }
        return null;
    }

    fn addExpired(self: *Box, item: *const Item, now: i64) void {
        var e = ExpiredEntry{ .sent_ms = item.sent_ms, .expired_ms = now };
        const n = @min(item.id.len, e.id_buf.len);
        @memcpy(e.id_buf[0..n], item.id[0..n]);
        e.id_len = @intCast(n);
        const f = @min(item.from.address.len, e.from_buf.len);
        @memcpy(e.from_buf[0..f], item.from.address[0..f]);
        e.from_len = @intCast(f);
        const fa = @min(item.from.alias.len, e.from_alias_buf.len);
        @memcpy(e.from_alias_buf[0..fa], item.from.alias[0..fa]);
        e.from_alias_len = @intCast(fa);
        if (self.expired_len < EXPIRED_RING) {
            self.expired[self.expired_len] = e;
            self.expired_len += 1;
        } else {
            self.expired[self.expired_head] = e;
            self.expired_head = (self.expired_head + 1) % EXPIRED_RING;
        }
    }

    /// Whether the expiry of message `id` is still to be told here.
    fn lists(self: *const Box, id: []const u8) bool {
        for (self.expired[0..self.expired_len]) |*e| if (std.mem.eql(u8, e.id_buf[0..e.id_len], id)) return true;
        return false;
    }

    /// Forget the tombstones of these ids (their notice was handed), keeping the rest in order.
    /// @return how many were forgotten.
    fn dropExpired(self: *Box, acked: []const []const u8) usize {
        var kept: [EXPIRED_RING]ExpiredEntry = undefined;
        var n: usize = 0;
        for (0..self.expired_len) |k| {
            const e = self.expired[(self.expired_head + k) % EXPIRED_RING];
            if (contains(acked, e.id_buf[0..e.id_len])) continue;
            kept[n] = e;
            n += 1;
        }
        const dropped = self.expired_len - n;
        if (dropped == 0) return 0;
        @memcpy(self.expired[0..n], kept[0..n]);
        self.expired_len = n;
        self.expired_head = 0;
        return dropped;
    }
};

const Peer = struct {
    conn: u32,
    /// The effective address (the requested one, or a minted anon one).
    address: []const u8,
    requested: []const u8,
    name_taken: bool,
    durable: bool,
    /// What the registration asked for (`durable` is what it got).
    asked_durable: bool,
    app: []const u8,
    cwd: []const u8,
    pid: i32,
    state: PeerState,
    /// Owned; "" = none (`RegisterReq.facts` re-serialized).
    facts_json: []const u8,
    model: []const u8,
    /// Owned; "" = not known (`RegisterReq.conversation`).
    conversation: []u8 = &.{},
    last_notification: []const u8,
    last_seen_ms: i64,
    /// It reads slow mail (`RegisterReq.slow_mail`).
    slow_mail: bool,
    /// `RegisterReq.wakes_held`.
    wakes_held: bool,
    /// Wall ms of its last activity (`peerwake.Recipient.active_ms`).
    active_ms: i64,
    /// Its reported context size (`peerwake.contextOf`).
    context_tokens: ?u64,
    /// How full its context is (`contextPercent`).
    context_pct: ?u8 = null,
    /// Owned; the live holder that refused its last explicit alias
    /// request (`SelfInfo.alias_refused`), "" = none.
    alias_refused: []u8 = &.{},
    /// `RegisterReq.armed`: null = unknown.
    armed: ?bool = null,
    /// `RegisterReq.client_pid`.
    client_pid: i32 = 0,
    /// `RegisterReq.recalls`.
    recalls: bool = false,
    /// The server's process, as the owner knows it.
    proc: Proc = .{},

    /// A push can wake its session; one that polls takes its mail with its next turn.
    fn pushable(self: *const Peer) bool {
        return self.armed != false;
    }
};

/// An address that yielded to its alias's new holder (`yieldBox`): mail
/// still sent to it follows the alias.
const Moved = struct {
    addr_buf: [peeraddr.ADDRESS_MAX]u8 = undefined,
    addr_len: u16 = 0,
    alias_buf: [peeraddr.ALIAS_MAX]u8 = undefined,
    alias_len: u8 = 0,

    fn address(self: *const Moved) []const u8 {
        return self.addr_buf[0..self.addr_len];
    }

    fn alias(self: *const Moved) []const u8 {
        return self.alias_buf[0..self.alias_len];
    }
};

/// Where an address has its alias from, which is what may move it.
const AliasFrom = enum {
    /// A daemon from before this was kept gave it.
    unknown,
    /// Asked for: `sketerm peer alias`, a program's `--name`, an address that
    /// is a name. Only another request moves it.
    asked,
    /// The session's own name: a rename moves it.
    name,
    /// The title of its pane or tab, or its spawner's: the session's first
    /// own name replaces it, a later title does not.
    title,
    /// The working directory: a name or a title replaces it, a `cd` does not.
    dir,
};

/// Former aliases one address keeps.
const FORMER_MAX: usize = 8;

/// Yielded addresses remembered (`Moved`).
pub const MOVED_RING: usize = 64;

/// Who holds an alias, as this broker sees the network (`holderOf`).
const Holder = struct {
    /// As this side names it.
    address: []const u8,
    live: bool,
    /// Its mailbox here; null for a peer of another host.
    box: ?*Box = null,
    subject: []const u8 = "",
};

/// What an alias request may take (`chooseAlias`).
const Claim = enum {
    /// The first candidate no LIVE holder has: a gone holder's is resumed.
    resume_gone,
    /// The first candidate nobody holds (migration: nothing is merged).
    free_only,
    /// The base alone, resumed from a gone holder; null when live-held.
    explicit,
};

const Choice = struct {
    /// Borrowed from the caller's buffer.
    alias: []const u8,
    /// The gone holder whose alias is resumed.
    resumes: ?Holder = null,
};

const GoneName = struct {
    buf: [peeraddr.NAME_MAX]u8 = undefined,
    len: u8 = 0,

    fn name(self: *const GoneName) []const u8 {
        return self.buf[0..self.len];
    }
};

/// One link to another host's broker.
const Route = struct {
    /// The domain on a hub; "" = the uplink to the hub on a member.
    name: []u8,
    /// The far host as this side names it: the domain, or the host the
    /// hub announced (owned; "" until a hello).
    host: []u8,
    /// The live link connection; 0 = none.
    conn: u32 = 0,
    link: PeerLink = .down,
    /// Who dials it: config `peer_link` on a hub, the hello's side on a member.
    direction: PeerLinkDirection = .outbound,
    last_seen_ms: i64 = 0,
    box: *Box,
    /// The far side's last presence snapshot (addresses as this side
    /// names them), owned by `arena`.
    arena: std.heap.ArenaAllocator,
    peers: []PeerInfo = &.{},
    hosts: []HostInfo = &.{},
    /// The far broker reads slow mail and keys relays by (id, to) (its
    /// welcome or hello said `slow_mail`); learned anew on every link-up.
    far_slow: bool = false,
    /// The far broker takes messages back (`Far.retracts`), as `far_slow`.
    far_retracts: bool = false,
    /// Hub: aliases decided for this link's peers (`Grant`, addresses as
    /// the hub names them, owned), sent with each presence until the
    /// member reports them.
    grants: std.ArrayList(Grant) = .empty,
    /// Why `link` is not up (`Store.linkWhy`); null while up or not said yet.
    why: ?PeerLinkWhy = null,
    /// Owned; `HostInfo.detail`.
    why_detail: []u8 = &.{},
    /// Wall ms the next dial is due; 0 = none.
    retry_at_ms: i64 = 0,
    redialing: bool = false,
    /// The far daemon holding the live link, whether it is heard, and how
    /// often it was replaced (`peerhold`).
    holder: peerhold.Holder = .{},

    /// This route's own link as a host list shows it at `now`.
    fn info(self: *const Route, now: i64) HostInfo {
        const down = self.link != .up;
        // An up link says why only while it flaps.
        const flapping = !down and self.holder.flap.flapping;
        return .{
            .host = self.host,
            .link = self.link,
            .last_seen_ms = self.last_seen_ms,
            .direction = self.direction,
            .why = if (down) self.why else if (flapping) .flapping else null,
            .detail = if (down) self.why_detail else if (flapping) self.holder.flap.detail() else "",
            .retry_in_ms = if (down and self.retry_at_ms > now) self.retry_at_ms - now else 0,
            .redialing = down and self.redialing,
        };
    }

    fn isUplink(self: *const Route) bool {
        return self.name.len == 0;
    }
};

/// Who waits for a relayed item's `stored` answer.
const Waiter = union(enum) {
    /// A local `peer_send`: answered with `peer_send_reply`.
    client: struct { conn: u32, req: u32 },
    /// A link that relayed the item here: answered with `stored`.
    link: u32,
    /// One recipient of a local `to_list` send: result `index` of the
    /// `Multi` of this serial. By index, never by address: the routed
    /// address (an alias resolved to `host/name`) is not the one asked.
    multi: struct { serial: u32, index: u32 },
    /// Nobody: mail a gone address forwarded to its alias's new holder
    /// (`yieldBox`); a refusal reaches its sender as an event.
    none,
};

/// A relayed item is identified by its id AND its recipient: one
/// `to_list` message is several items under one id. The seen ring keeps
/// the recipient as this key.
fn toKey(to: []const u8) u64 {
    return std.hash.Wyhash.hash(0, to);
}

const Pending = struct {
    id_buf: [ID_LEN]u8 = undefined,
    id_len: u8 = 0,
    /// The recipient as this side names it.
    to_buf: [peeraddr.ADDRESS_MAX]u8 = undefined,
    to_len: u16 = 0,
    waiter: Waiter,
    /// The route conn whose answer is awaited; it dropping answers early.
    route_conn: u32,
    deadline_ms: i64,

    fn id(self: *const Pending) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    fn to(self: *const Pending) []const u8 {
        return self.to_buf[0..self.to_len];
    }

    /// `to` null matches any recipient (an answer from a broker that
    /// predates (id, to) keys names none).
    fn matches(self: *const Pending, item_id: []const u8, item_to: ?[]const u8) bool {
        if (!std.mem.eql(u8, self.id(), item_id)) return false;
        return if (item_to) |x| std.mem.eql(u8, self.to(), x) else true;
    }
};

/// A local `to_list` send waiting for some recipients' far answers.
const Multi = struct {
    serial: u32,
    conn: u32,
    req: u32,
    id_buf: [ID_LEN]u8 = undefined,
    id_len: u8 = 0,
    arena: std.heap.ArenaAllocator,
    results: []RecipientResult,
    outstanding: usize,
};

/// A relayed item taken here, and the answer it got.
const Seen = struct {
    id_buf: [ID_LEN]u8 = undefined,
    id_len: u8 = 0,
    kind: Item.Kind = .message,
    to_key: u64 = 0,
    outcome: PeerOutcome = .delivered,
    reason: ?RefuseReason = null,
};

/// A recent local send, keyed by sender, recipient and text (`sentKey`).
const Sent = struct {
    key: u64 = 0,
    /// The recipient alone (`toKey`), so a far answer settles it.
    to_key: u64 = 0,
    at_ms: i64 = 0,
    /// False once a far refusal forgot it (`sentSettle`).
    live: bool = true,
    id_buf: [ID_LEN]u8 = undefined,
    id_len: u8 = 0,
    /// The send's answer: a relayed send's `queued` until the far answer
    /// (or the pending deadline) settles it.
    outcome: PeerOutcome = .delivered,
    reason: ?RefuseReason = null,

    fn id(self: *const Sent) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    /// The first send's answer marked `duplicate`, its id copied into `id_buf`.
    fn result(self: *const Sent, id_buf: *[ID_LEN]u8) SendResult {
        @memcpy(id_buf[0..self.id_len], self.id());
        return .{ .id = id_buf[0..self.id_len], .outcome = self.outcome, .reason = self.reason, .duplicate = true };
    }
};

fn sentKey(from: []const u8, to: []const u8, text: []const u8) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(from);
    h.update(&.{0});
    h.update(to);
    h.update(&.{0});
    h.update(text);
    return h.final();
}

pub const Options = struct {
    /// Where durable mailboxes persist; null = memory only.
    dir: ?[]const u8 = null,
    /// This broker's host, stamped into `From.host` and every `PeerInfo`;
    /// on a hub also the host part of its peers' addresses elsewhere.
    host: []const u8 = "",
    /// Time-to-live of a queued item; 0 = never expires.
    ttl_ms: i64 = 0,
    /// This broker is the federation hub (config `peer_hub`).
    hub: bool = false,
    /// Hub only: the federated domains, one route each.
    domains: []const []const u8 = &.{},
    /// Hub only: those of `domains` whose member calls in (`peer_link = inbound`).
    inbound: []const []const u8 = &.{},
    /// The dormancy thresholds (rigs shorten the silence).
    wake: peerwake.Policy = .{},
    /// This broker's daemon, named in its hellos (`peerhold`).
    instance: Instance = .{},
    /// Null = a server counts as ended once its connection did.
    procs: ?peerretract.Procs = null,
    emit: Emit,
};

pub const Error = error{ NotRegistered, BadAddress, OutOfMemory, NoEntropy, TooManyRecipients };
/// A federation call on a connection that carries no link (or, for a hello,
/// on a hub).
pub const LinkError = Error || error{NotLinked};

pub const SendResult = struct {
    /// Borrowed from the caller's `id_buf`; empty when refused.
    id: []const u8 = "",
    outcome: PeerOutcome,
    reason: ?RefuseReason = null,
    to_state: ?PeerState = null,
    to_polls: bool = false,
    to_no_mcp: bool = false,
    /// `RecipientResult.duplicate`: nothing was sent, `id` is the earlier send's.
    duplicate: bool = false,
    /// The answer comes later as `Out.reply` (a relayed send whose link is up).
    deferred: bool = false,
};

/// One message to route: a local send, or mail a link relayed here.
const Msg = struct {
    /// Null = mint one.
    id: ?[]const u8 = null,
    from: From,
    to: []const u8,
    sent_ms: i64,
    text: []const u8,
    reply_to: ?[]const u8 = null,
    quiet: bool = false,
    /// The recipient as the link that relayed it names it; "" = `to`.
    asked: []const u8 = "",
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    dir: ?[]u8,
    host: []u8,
    ttl_ms: i64,
    emit: Emit,
    peers: std.ArrayList(*Peer) = .empty,
    boxes: std.ArrayList(*Box) = .empty,
    gone: [GONE_RING]GoneName = undefined,
    gone_len: usize = 0,
    gone_head: usize = 0,
    hub: bool = false,
    routes: std.ArrayList(*Route) = .empty,
    pending: std.ArrayList(Pending) = .empty,
    seen: [SEEN_RING]Seen = undefined,
    seen_len: usize = 0,
    seen_head: usize = 0,
    sent: [DUP_RING]Sent = undefined,
    sent_len: usize = 0,
    sent_head: usize = 0,
    /// Member: the name the hub knows this host by (its hello's `as`).
    as_name: []u8 = &.{},
    /// A presence snapshot is owed to every live link.
    presence_dirty: bool = false,
    /// Bumped whenever a peer comes, goes or changes subject: the owner
    /// re-derives what depends on the set of live peers.
    roster_gen: u32 = 0,
    /// Wall ms `load` ran: a loaded mailbox is never pruned for a gone
    /// time it served before this daemon started.
    loaded_ms: i64 = 0,
    wake: peerwake.Policy = .{},
    limiter: peerwake.Limiter = .{},
    multis: std.ArrayList(*Multi) = .empty,
    next_multi: u32 = 0,
    moved: [MOVED_RING]Moved = undefined,
    moved_len: usize = 0,
    moved_head: usize = 0,
    /// This broker's daemon (`Options.instance`).
    instance: peerhold.Held = .{},
    ledger: peerledger.Ledger,
    asks: peerretract.Asks = .{},
    procs: ?peerretract.Procs = null,
    /// Wall ms of the ledger's last `prune`.
    pruned_ms: i64 = 0,

    pub fn init(allocator: std.mem.Allocator, opts: Options) error{OutOfMemory}!Store {
        const dir = if (opts.dir) |d| try allocator.dupe(u8, d) else null;
        errdefer if (dir) |d| allocator.free(d);
        const host = try allocator.dupe(u8, opts.host);
        errdefer allocator.free(host);
        const ledger = try peerledger.Ledger.init(allocator, opts.dir);
        var s: Store = .{
            .allocator = allocator,
            .dir = dir,
            .host = host,
            .ttl_ms = opts.ttl_ms,
            .emit = opts.emit,
            .hub = opts.hub,
            .wake = opts.wake,
            .ledger = ledger,
            .procs = opts.procs,
        };
        if (opts.hub) for (opts.domains) |name| {
            const r = s.addRoute(name) catch |e| {
                s.deinit();
                return e;
            };
            for (opts.inbound) |in| {
                if (std.mem.eql(u8, in, name)) {
                    r.direction = .inbound;
                    r.why = .awaiting_dial;
                }
            }
        };
        s.instance.set(opts.instance);
        return s;
    }

    /// This broker's daemon, for its hellos.
    pub fn selfInstance(self: *const Store) Instance {
        return self.instance.view();
    }

    /// What `peerhold.admit` makes of a hello from `far` on the link to
    /// `domain` (on a member: the uplink). A refusal names the holder, and
    /// whether this daemon was refused before (log the first only: a
    /// stray retries for as long as it runs).
    pub fn admit(self: *Store, domain: []const u8, far: Instance) Admit {
        const r = self.linkRoute(domain) orelse return .take;
        return switch (peerhold.admit(r.conn != 0, r.holder.who.view(), r.holder.beats, far)) {
            .take => .take,
            .replace => .replace,
            .refuse => .{ .refuse = .{ .holder = r.holder.who.view(), .first = r.holder.refusing(far) } },
        };
    }

    pub const Admit = union(peerhold.Admission) { take, replace, refuse: Refusal };
    pub const Refusal = struct { holder: Instance, first: bool };

    pub fn deinit(self: *Store) void {
        for (self.peers.items) |p| self.freePeer(p);
        self.peers.deinit(self.allocator);
        for (self.routes.items) |r| self.freeRoute(r);
        self.routes.deinit(self.allocator);
        for (self.boxes.items) |b| self.freeBox(b);
        self.boxes.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        for (self.multis.items) |m| freeMulti(self.allocator, m);
        self.multis.deinit(self.allocator);
        self.asks.deinit(self.allocator);
        self.ledger.deinit();
        self.limiter.deinit(self.allocator);
        if (self.dir) |d| self.allocator.free(d);
        self.allocator.free(self.host);
        self.allocator.free(self.as_name);
    }

    // ------------------------------------------------------ registration

    /// Register (or update) connection `conn`. A durable name another live
    /// connection holds is NOT shared: this one gets a minted anon address
    /// and `name_taken`, and takes the name over when its holder leaves
    /// (`handOver`). Push its pending mail with `flush` afterwards, once
    /// the caller has answered the registration.
    /// AIDEV-NOTE: an empty address re-sent by the same connection (a
    /// presence update, `clientInfo`) keeps the anon address minted first;
    /// minting again would retire an address the client already reported.
    pub fn register(self: *Store, conn: u32, req: RegisterReq, now: i64) Error!void {
        // Empty = mint an anon address (never durable).
        const asked: ?peeraddr.Address = if (req.address.len == 0) null else peeraddr.Address.parse(req.address) catch return error.BadAddress;
        if (asked) |a| if (a.host != null) return error.BadAddress;
        if (self.peerIndex(conn)) |i| {
            const p = self.peers.items[i];
            if (std.mem.eql(u8, p.requested, req.address) and p.asked_durable == req.durable) {
                try self.updatePeer(p, req, now);
                if (req.subject) |sj| self.subjectFromRegistration(p.address, sj);
                // A hand-over that could not happen when the holder left.
                if (p.name_taken and self.livePeer(p.requested) == null) try self.promote(p, now);
                if (req.alias) |want| try self.requestAlias(p, want, req.alias_explicit, now);
                self.presence_dirty = true;
                return;
            }
            // A changed address is a new registration on this connection.
            self.deregister(conn, now);
        }

        var anon_buf: [peeraddr.ANON_PREFIX.len + peeraddr.ANON_CHARS]u8 = undefined;
        var taken_buf: [peeraddr.ANON_PREFIX.len + peeraddr.ANON_CHARS]u8 = undefined;
        const requested = if (req.address.len == 0) try self.mintAnon(&anon_buf) else req.address;
        const durable = req.durable and if (asked) |a| !a.isAnon() else false;

        var name_taken = false;
        var effective: []const u8 = requested;
        var eff_durable = durable;
        if (self.livePeer(requested) != null) {
            name_taken = true;
            effective = try self.mintAnon(&taken_buf);
            eff_durable = false;
        }
        const box = try self.ensureBox(effective, eff_durable);
        if (box.durable) {
            eff_durable = true;
            self.touchFile(box);
        }
        self.isHere(box, now);
        box.hook_ms = 0;
        self.goneRemove(effective);

        const p = try self.allocator.create(Peer);
        errdefer self.allocator.destroy(p);
        p.* = .{
            .conn = conn,
            .address = try self.allocator.dupe(u8, effective),
            .requested = &.{},
            .name_taken = name_taken,
            .durable = eff_durable,
            .asked_durable = req.durable,
            .app = &.{},
            .cwd = &.{},
            .facts_json = &.{},
            .model = &.{},
            .last_notification = &.{},
            .pid = req.pid,
            .state = req.state,
            .last_seen_ms = now,
            .slow_mail = req.slow_mail,
            .wakes_held = req.wakes_held,
            // A new server: its client started now, as far as we know.
            .active_ms = now,
            .context_tokens = null,
            .armed = req.armed,
            .client_pid = req.client_pid,
            .recalls = req.recalls,
            .proc = if (self.procs) |x| x.of(x.ctx, conn) else .{ .pid = req.pid },
        };
        errdefer self.allocator.free(p.address);
        p.requested = try self.allocator.dupe(u8, req.address);
        errdefer self.allocator.free(p.requested);
        p.app = try self.allocator.dupe(u8, req.app);
        errdefer self.allocator.free(p.app);
        p.cwd = try self.allocator.dupe(u8, req.cwd);
        errdefer self.allocator.free(p.cwd);
        errdefer self.allocator.free(p.conversation);
        try self.setPresence(p, req);
        errdefer {
            self.allocator.free(p.facts_json);
            self.allocator.free(p.model);
            self.allocator.free(p.last_notification);
        }
        // A new server of the same client, which no hook reported to yet.
        if (req.conversation == null and req.client_pid > 1 and req.client_pid == box.client_pid)
            std.mem.swap([]u8, &p.conversation, &box.last_conversation);
        try self.peers.append(self.allocator, p);
        self.presence_dirty = true;
        self.roster_gen +%= 1;
        if (req.subject) |sj| self.subjectFromRegistration(p.address, sj);
        if (name_taken) return;
        if (req.alias) |want| return self.requestAlias(p, want, req.alias_explicit, now);
        // An older server's own name (or a migrated mailbox) asks for its slug.
        if (box.alias.len == 0 and !peeraddr.isReservedName(p.address)) try self.requestAlias(p, p.address, false, now);
    }

    /// The connection closed. A durable address keeps its mailbox for the
    /// next server; a non-durable one is forgotten, its unread messages
    /// end as `expired`/`not_durable_gone` events to their senders, and
    /// later sends to it are refused `not_durable_gone`. Either way a live
    /// server refused the address only because this one held it takes it
    /// over (`handOver`).
    pub fn deregister(self: *Store, conn: u32, now: i64) void {
        const i = self.peerIndex(conn) orelse return;
        const p = self.peers.orderedRemove(i);
        defer self.freePeer(p);
        self.leave(p, now);
        self.handOver(p.address, now);
    }

    /// `p`, already off the roster, leaves its mailbox behind.
    fn leave(self: *Store, p: *Peer, now: i64) void {
        self.presence_dirty = true;
        self.roster_gen +%= 1;
        const bi = self.boxIndex(p.address) orelse return;
        const box = self.boxes.items[bi];
        box.last_seen_ms = now;
        box.client_pid = p.client_pid;
        box.last_state = p.state;
        std.mem.swap([]u8, &box.last_conversation, &p.conversation);
        box.work = .{};
        self.clearNote(box);
        if (box.durable) return self.writeMeta(box);
        _ = self.boxes.orderedRemove(bi);
        defer self.freeBox(box);
        self.goneAdd(p.address);
        for (box.items.items) |s| switch (s.item.kind) {
            // A sender already told is not told twice.
            .message => {
                if (s.item.expired_ms == 0) self.notifySender(&s.item, .{
                    .id = s.item.sentId(),
                    .outcome = .expired,
                    .reason = .not_durable_gone,
                    .to = p.address,
                    .to_alias = box.alias,
                    .queued_ms = now - s.item.sent_ms,
                }, now);
                self.dropped(&s.item, now);
            },
            .event => self.warnf("peer event {s} for gone {s} dropped", .{ s.item.id, p.address }),
        };
    }

    /// `address` lost its holder: the live claimant that registered first
    /// (`name_taken` on it) takes it over, so one address never has two
    /// candidate servers and a send to it is never ambiguous.
    fn handOver(self: *Store, address: []const u8, now: i64) void {
        if (self.livePeer(address) != null) return;
        for (self.peers.items) |p| if (p.name_taken and std.mem.eql(u8, p.requested, address)) {
            return self.promote(p, now) catch |e| self.warnf("peermail: {s} could not take over {s} ({s}); it retries with its next registration", .{ p.address, address, @errorName(e) });
        };
    }

    /// The claimant `p` gets the address it asked for, as if it registered
    /// now. Its anon stand-in's mail and note move along, and later mail
    /// for the stand-in follows the address's alias. It hears of it as
    /// `self_changed` BEFORE the address's mail is pushed, the order of a
    /// registration answer, so its kept acks go out first.
    fn promote(self: *Store, p: *Peer, now: i64) error{OutOfMemory}!void {
        const durable = p.asked_durable and !peeraddr.isAnonName(p.requested);
        const owned = try self.allocator.dupe(u8, p.requested);
        errdefer self.allocator.free(owned);
        const box = try self.ensureBox(owned, durable);
        if (box.durable) self.touchFile(box);
        self.isHere(box, now);
        box.hook_ms = 0;
        self.goneRemove(owned);
        const anon = p.address;
        defer self.allocator.free(anon);
        p.address = owned;
        p.name_taken = false;
        p.durable = box.durable;
        self.presence_dirty = true;
        self.roster_gen +%= 1;
        const stand_in = self.boxOf(anon);
        if (stand_in) |sb| if (box.note.len == 0 and sb.note.len > 0) {
            box.note = sb.note;
            box.note_ms = sb.note_ms;
            sb.note = &.{};
            sb.note_ms = 0;
        };
        if (box.alias.len == 0 and !peeraddr.isReservedName(p.address)) self.requestAlias(p, p.address, false, now) catch |e|
            self.warnf("peermail: {s} took over without an alias ({s})", .{ p.address, @errorName(e) });
        _ = self.emit.call(p.conn, .self_changed);
        if (stand_in) |sb| self.yieldBox(sb, p.address, box.alias, now);
        self.flush(p.conn, now);
    }

    /// Push everything in `conn`'s mailbox not yet pushed to `conn`, in order.
    pub fn flush(self: *Store, conn: u32, now: i64) void {
        const p = self.peerOf(conn) orelse return;
        const box = self.boxOf(p.address) orelse return;
        self.takeShown(p.address, now);
        self.settleWanted(now);
        for (box.items.items) |s| {
            if (s.delivered_to == conn) continue;
            self.give(p, &s.item);
            if (self.push(conn, s, now)) s.delivered_to = conn;
        }
    }

    // ------------------------------------------------------------- mail

    // ------------------------------------------------------------- mail

    /// Accept one message from `conn`, stamping `from` and `sent_ms`; a
    /// `host/name` of another host goes to that host's route.
    /// @return error.NotRegistered when `conn` never registered.
    pub fn send(self: *Store, conn: u32, req: SendReq, now: i64, id_buf: *[ID_LEN]u8) Error!SendResult {
        const sender = self.peerOf(conn) orelse return error.NotRegistered;
        // Sending is activity: the session is in a turn.
        sender.active_ms = now;
        if (req.text.len > PEER_TEXT_MAX) return refused(.too_large);
        const resolved = self.resolve(req.to);
        const key = sentKey(sender.address, resolved, req.text);
        const to_key = toKey(resolved);
        if (self.sentFind(key, now)) |d| return d.result(id_buf);
        const res = try self.route(self.msgFrom(sender, req, now, null), .{ .client = .{ .conn = conn, .req = req.req } }, now, id_buf);
        self.sentAdd(key, to_key, res, now);
        return res;
    }

    /// What a `to_list` send answers now.
    pub const Many = struct {
        /// Borrowed from the caller's `id_buf`; empty when nothing was sent.
        /// When every recipient is a duplicate it is the earlier send's id.
        id: []const u8 = "",
        /// One per distinct address, in list order; allocated in the
        /// caller's arena, `to` borrowed from the request.
        results: []RecipientResult = &.{},
        /// Some recipient waits for a far broker: the whole answer comes
        /// later as one `Out.reply`.
        deferred: bool = false,
    };

    /// One message from `conn` to every address of `req.to_list` under ONE
    /// id, each recipient judged on its own (`route`); duplicates collapse.
    /// @return error.TooManyRecipients above `PEER_TO_MAX` distinct addresses.
    pub fn sendMany(self: *Store, arena: std.mem.Allocator, conn: u32, req: SendReq, now: i64, id_buf: *[ID_LEN]u8) Error!Many {
        const sender = self.peerOf(conn) orelse return error.NotRegistered;
        // Sending is activity: the session is in a turn.
        sender.active_ms = now;
        var tos: std.ArrayList([]const u8) = .empty;
        for (req.to_list) |to| {
            if (contains(tos.items, to)) continue;
            if (tos.items.len == PEER_TO_MAX) return error.TooManyRecipients;
            try tos.append(arena, to);
        }
        const results = try arena.alloc(RecipientResult, tos.items.len);
        if (req.text.len > PEER_TEXT_MAX) {
            for (tos.items, results) |to, *r| r.* = .{ .to = to, .outcome = .refused, .reason = .too_large };
            return .{ .results = results };
        }
        const id = try mintId(id_buf);
        self.next_multi +%= 1;
        const serial = self.next_multi;
        var outstanding: usize = 0;
        var sent_any = false;
        var scratch: [ID_LEN]u8 = undefined;
        for (tos.items, results, 0..) |to, *r, i| {
            const resolved = self.resolve(to);
            const key = sentKey(sender.address, resolved, req.text);
            const to_key = toKey(resolved);
            if (self.sentFind(key, now)) |d| {
                r.* = .{ .to = to, .outcome = d.outcome, .reason = d.reason, .duplicate = true, .id = try arena.dupe(u8, d.id()) };
                continue;
            }
            var one = req;
            one.to = to;
            const res = try self.route(self.msgFrom(sender, one, now, id), .{ .multi = .{ .serial = serial, .index = @intCast(i) } }, now, &scratch);
            self.sentAdd(key, to_key, .{ .id = id, .outcome = res.outcome, .reason = res.reason }, now);
            r.* = .{ .to = to, .outcome = res.outcome, .reason = res.reason, .to_state = res.to_state, .to_polls = res.to_polls, .to_no_mcp = res.to_no_mcp };
            sent_any = sent_any or res.outcome != .refused;
            outstanding += @intFromBool(res.deferred);
        }
        // Nothing went out under the new id: answer the earlier send's
        // rather than one no recipient holds.
        var reply_id: []const u8 = id;
        if (!sent_any) for (results) |r| if (r.id) |earlier| {
            @memcpy(id_buf[0..earlier.len], earlier);
            reply_id = id_buf[0..earlier.len];
            break;
        };
        for (results) |*r| if (r.id) |x| if (std.mem.eql(u8, x, reply_id)) {
            r.id = null;
        };
        if (outstanding == 0) return .{ .id = reply_id, .results = results };
        const m = try self.allocator.create(Multi);
        m.* = .{ .serial = serial, .conn = conn, .req = req.req, .arena = .init(self.allocator), .results = &.{}, .outstanding = outstanding };
        errdefer freeMulti(self.allocator, m);
        @memcpy(m.id_buf[0..reply_id.len], reply_id);
        m.id_len = @intCast(reply_id.len);
        const a = m.arena.allocator();
        m.results = try a.alloc(RecipientResult, results.len);
        for (results, m.results) |r, *o| {
            o.* = r;
            o.to = try a.dupe(u8, r.to);
            if (r.id) |x| o.id = try a.dupe(u8, x);
        }
        try self.multis.append(self.allocator, m);
        return .{ .id = reply_id, .results = results, .deferred = true };
    }

    fn msgFrom(self: *const Store, sender: *const Peer, req: SendReq, now: i64, id: ?[]const u8) Msg {
        return .{
            .id = id,
            .from = .{ .address = sender.address, .host = self.host, .cwd = sender.cwd, .app = sender.app, .pid = sender.pid, .alias = self.aliasOf(sender.address) },
            .to = req.to,
            .sent_ms = now,
            .text = req.text,
            .reply_to = req.reply_to,
            .quiet = req.quiet,
        };
    }

    /// Route `msg` to a local mailbox or a route's outbound one; `to` may
    /// be an alias, bare or after this host's name (`resolve`). A live
    /// recipient of this host is woken or handed slow mail by
    /// `peerwake.judge`, here, where its presence is known.
    fn route(self: *Store, msg_in: Msg, waiter: Waiter, now: i64, id_buf: *[ID_LEN]u8) Error!SendResult {
        var msg = msg_in;
        msg.to = self.resolve(msg_in.to);
        var addr = peeraddr.Address.parse(msg.to) catch return refused(.unknown_address);
        if (addr.host) |h| {
            if (!self.isSelfHost(h)) return self.routeRemote(msg, h, waiter, now, id_buf);
            // This host by name: what follows is resolved like a bare
            // name (an alias here, or held on another host).
            msg.to = self.resolve(addr.name);
            addr = peeraddr.Address.parse(msg.to) catch return refused(.unknown_address);
            if (addr.host) |h2| if (!self.isSelfHost(h2)) return self.routeRemote(msg, h2, waiter, now, id_buf);
        }
        if (std.mem.eql(u8, addr.name, msg.from.address)) return refused(.self);

        const live = self.livePeer(addr.name);
        const box = if (live != null) self.boxOf(addr.name).? else blk: {
            if (self.goneHas(addr.name)) return refused(.not_durable_gone);
            const b = self.boxOf(addr.name) orelse return refused(.unknown_address);
            if (self.liveClaimant(addr.name)) return refused(.name_taken_ambiguous);
            break :blk b;
        };
        self.makeRoom(box, msg.text.len, now);
        if (full(box, msg.text.len)) return refused(.mailbox_full);

        // A recipient that cannot hold slow mail is woken, as before.
        const verdict: peerwake.Verdict = if (live) |l| (if (l.slow_mail) peerwake.judge(self.wake, &self.limiter, self.allocator, msg.quiet, msg.from.address, addr.name, recipientOf(l), now) else .wake) else .wake;
        const slow = switch (verdict) {
            .wake => false,
            .slow => true,
        };
        const id = msg.id orelse try mintId(id_buf);
        const s = try self.newStored(.{
            .kind = .message,
            .id = id,
            .from = msg.from,
            .to = addr.name,
            .sent_ms = msg.sent_ms,
            .text = msg.text,
            .reply_to = msg.reply_to,
            .queued = live == null,
            // Mail waiting for a server keeps the sender's word.
            .quiet = if (live != null) slow else msg.quiet,
        });
        const sole = if (live) |l| speaks(l) else false;
        self.record(&s.item, msg.asked, .waiting, if (live == null) .nobody else if (sole) .one else .unclear, if (sole) live.?.proc else .{});
        try self.appendItem(box, s);
        if (live) |l| {
            const polls = l.armed == false;
            if (self.push(l.conn, s, now)) {
                s.delivered_to = l.conn;
                return switch (verdict) {
                    .wake => .{ .id = id, .outcome = .delivered, .to_state = l.state, .to_polls = polls },
                    .slow => |why| .{ .id = id, .outcome = .queued_slow, .reason = why, .to_state = l.state, .to_polls = polls },
                };
            }
            return .{ .id = id, .outcome = .queued, .to_state = l.state, .to_polls = polls };
        }
        return .{ .id = id, .outcome = .queued, .to_state = .gone, .to_no_mcp = box.noMcp(now) };
    }

    /// `msg` for `host`: into its route's outbound mailbox, relayed now when
    /// the link is up (the answer then waits for the far broker's).
    fn routeRemote(self: *Store, msg: Msg, host: []const u8, waiter: Waiter, now: i64, id_buf: *[ID_LEN]u8) Error!SendResult {
        const r = self.routeTo(host) orelse return refused(if (self.hub) .unknown_address else .federation_unavailable);
        switch (r.link) {
            .unsupported => return refused(.federation_unavailable),
            .up, .down => {},
        }
        if (full(r.box, msg.text.len)) return refused(.mailbox_full);
        // A far broker that keys relays by id alone would take a second
        // recipient of one `to_list` message as a redelivery of the first.
        if (msg.id) |id| if (!r.far_slow and r.box.findOther(id, msg.to) != null) return refused(.federation_unavailable);
        const id = msg.id orelse try mintId(id_buf);
        const s = try self.newStored(.{
            .kind = .message,
            .id = id,
            .from = msg.from,
            .to = msg.to,
            .sent_ms = msg.sent_ms,
            .text = msg.text,
            .reply_to = msg.reply_to,
            .quiet = msg.quiet,
        });
        self.record(&s.item, msg.asked, .outbound, if (r.conn != 0) .one else .nobody, .{});
        try self.appendItem(r.box, s);
        if (r.conn != 0 and self.relayItem(r, s, now)) {
            // Forwarded mail has nobody waiting: a far refusal becomes an
            // event to its sender (`takeStored`).
            if (waiter == .none) return .{ .id = id, .outcome = .queued };
            try self.addPending(id, msg.to, waiter, r.conn, now);
            return .{ .id = id, .outcome = .queued, .deferred = true };
        }
        return .{ .id = id, .outcome = .queued, .reason = .host_unreachable };
    }

    /// `conn` handed these ids to its client: they leave its mailbox, and so
    /// do the expiry tombstones of these ids (each registration answer
    /// carries the rest, so a restarted server would be told again).
    /// Unknown ids are ignored (an ack is idempotent).
    /// @return how many items and tombstones were removed.
    pub fn ack(self: *Store, conn: u32, acked: []const []const u8, now: i64) usize {
        const p = self.peerOf(conn) orelse return 0;
        for (acked) |id| self.noteRead(p.address, p, id, now, now);
        const box = self.boxOf(p.address) orelse return 0;
        var removed: usize = 0;
        var i: usize = 0;
        while (i < box.items.items.len) {
            const s = box.items.items[i];
            if (contains(acked, s.item.id) or contains(acked, s.item.sentId())) {
                _ = box.items.orderedRemove(i);
                freeStored(self.allocator, s);
                removed += 1;
            } else i += 1;
        }
        if (removed > 0) self.compact(box);
        return removed + box.dropExpired(acked);
    }

    /// The session at `address` was given message `id` at wall ms `at`; `by`
    /// is its server, which may have it from an address it had before.
    fn noteRead(self: *Store, address: []const u8, by: ?*const Peer, id: []const u8, at: i64, now: i64) void {
        var known = id;
        if (self.boxOf(address)) |b| {
            known = for (b.items.items) |s| {
                if (s.item.kind == .message and std.mem.eql(u8, s.item.id, id)) break s.item.sentId();
                // The notice that a message expired is acked under its id.
            } else if (by != null and b.lists(id)) return else id;
        }
        for (0..self.ledger.len()) |i| {
            const e = self.ledger.at(i);
            if (std.mem.eql(u8, e.id, known) and (std.mem.eql(u8, e.to, address) or (by != null and holdsIt(by.?, e)))) self.end(e, .read, at, now);
        }
    }

    /// Act on every item whose time is up (`dueOf`). No message goes without
    /// its text having been handed over or its sender told.
    pub fn sweep(self: *Store, now: i64) void {
        self.pruneGone(now);
        self.settleWanted(now);
        if (now - self.pruned_ms >= PRUNE_EVERY_MS) {
            self.pruned_ms = now;
            self.ledger.prune(now);
        }
        if (self.ttl_ms <= 0) return;
        var bi: usize = 0;
        while (bi < self.boxes.items.len) : (bi += 1) {
            const box = self.boxes.items[bi];
            const live: ?*Peer = if (box.isRoute()) null else self.livePeer(box.address);
            var changed = false;
            var i: usize = 0;
            while (i < box.items.items.len) {
                const s = box.items.items[i];
                const due = self.dueOf(box, &s.item, live, now);
                switch (due) {
                    .wait => {},
                    .wake => self.wakeWith(live.?, s, now),
                    .tell => {
                        s.item.expired_ms = now;
                        s.item.quiet = true;
                        self.tellUnread(box, &s.item, true, now);
                    },
                    .drop => {
                        _ = box.items.orderedRemove(i);
                        defer freeStored(self.allocator, s);
                        if (s.item.kind == .event) {
                            self.warnf("peer event {s} for {s} expired unread, dropped", .{ s.item.id, box.address });
                        } else if (box.isRoute()) {
                            self.tellUnread(box, &s.item, false, now);
                        } else box.addExpired(&s.item, now);
                        self.dropped(&s.item, now);
                    },
                }
                changed = changed or due != .wait;
                if (due != .drop) i += 1;
            }
            if (changed) self.compact(box);
        }
    }

    const Due = enum {
        wait,
        /// Its session runs and can be woken: hand it over now, as a wake.
        wake,
        /// Nobody can read it now: tell its sender, keep it as slow mail.
        tell,
        drop,
    };

    /// What `it`'s age asks for; `live` = the server of its mailbox. A message
    /// kept past its time wakes a session only once that has been silent for
    /// a whole TTL: one that just came back gets it with its first turn.
    fn dueOf(self: *const Store, box: *const Box, it: *const Item, live: ?*const Peer, now: i64) Due {
        const waited = now - it.sent_ms;
        if (it.kind == .event) return if (waited >= @max(self.ttl_ms, LATE_KEEP_MS)) .drop else .wait;
        if (box.isRoute()) return if (waited >= self.ttl_ms) .drop else .wait;
        const p: ?*const Peer = if (live) |l| (if (l.pushable()) l else null) else null;
        if (it.expired_ms > 0) {
            if (now - it.expired_ms >= LATE_KEEP_MS) return .drop;
            const l = p orelse return .wait;
            return if (it.quiet and now - @max(it.expired_ms, l.active_ms) >= self.ttl_ms) .wake else .wait;
        }
        if (waited < self.ttl_ms) return .wait;
        if (p == null) return .tell;
        if (it.woken_ms == 0) return .wake;
        return if (now - it.woken_ms >= @min(self.ttl_ms, WAKE_GRACE_MS)) .tell else .wait;
    }

    /// Push `s` to its live recipient `p` as a wake, although it may hold it.
    fn wakeWith(self: *Store, p: *const Peer, s: *Stored, now: i64) void {
        s.item.woken_ms = now;
        // An older server takes no id twice, and would hold it on as slow mail.
        if (s.item.quiet and s.delivered_to == p.conn and !p.wakes_held) {
            var idb: [ID_LEN]u8 = undefined;
            const again = if (mintId(&idb)) |id| s.arena.allocator().dupe(u8, id) catch null else |_| null;
            if (again) |id| {
                s.item.sent_id = s.item.sentId();
                s.item.id = id;
            }
        }
        s.item.quiet = false;
        self.give(p, &s.item);
        if (self.push(p.conn, s, now)) s.delivered_to = p.conn;
    }

    /// Tell `msg`'s sender that nobody read it in its time; `kept` = `Event.kept`.
    fn tellUnread(self: *Store, box: *const Box, msg: *const Item, kept: bool, now: i64) void {
        self.notifySender(msg, .{
            .id = msg.sentId(),
            .outcome = .expired,
            .to = if (box.isRoute()) msg.to else box.address,
            .queued_ms = now - msg.sent_ms,
            .kept = kept,
        }, now);
    }

    /// Mail kept past its time makes way for a message of `text_len`, oldest first.
    fn makeRoom(self: *Store, box: *Box, text_len: usize, now: i64) void {
        var i: usize = 0;
        var changed = false;
        while (i < box.items.items.len and full(box, text_len)) {
            const s = box.items.items[i];
            if (s.item.expired_ms == 0) {
                i += 1;
                continue;
            }
            _ = box.items.orderedRemove(i);
            box.addExpired(&s.item, now);
            self.dropped(&s.item, now);
            freeStored(self.allocator, s);
            changed = true;
        }
        if (changed) self.compact(box);
    }

    /// Forget every durable mailbox that holds nothing and whose server has
    /// been gone longer than it is kept (`GONE_KEEP_MS`,
    /// `GONE_SUBJECT_KEEP_MS`); its session registers the address afresh.
    fn pruneGone(self: *Store, now: i64) void {
        const keep = if (self.ttl_ms > 0) self.ttl_ms else GONE_KEEP_MS;
        const settled = now - self.loaded_ms >= @min(keep, LOAD_GRACE_MS);
        var i: usize = 0;
        while (i < self.boxes.items.len) {
            const b = self.boxes.items[i];
            const limit = if (b.subject.len > 0) @max(keep, GONE_SUBJECT_KEEP_MS) else keep;
            const live = b.durable and self.livePeer(b.address) != null;
            // After a crash this is all that tells how long it is gone.
            if (live and now - b.last_seen_ms >= SEEN_KEEP_MS) self.isHere(b, now);
            if (!b.durable or b.isRoute() or b.items.items.len > 0 or live or !settled or
                now - b.lastActive(self.loaded_ms) < limit)
            {
                i += 1;
                continue;
            }
            self.dropBox(b);
        }
    }

    /// `b`'s server is here at `now`; noted on disk once a day.
    fn isHere(self: *Store, b: *Box, now: i64) void {
        const stale = now - b.last_seen_ms >= SEEN_KEEP_MS;
        b.last_seen_ms = now;
        if (stale) self.writeMeta(b);
    }

    // ----------------------------------------------------------- views

    /// Every live peer, then every durable address with no live server,
    /// then every federated host's peers. Strings borrow the store; valid
    /// until its next mutation.
    pub fn list(self: *Store, arena: std.mem.Allocator, now: i64) error{OutOfMemory}![]PeerInfo {
        var out: std.ArrayList(PeerInfo) = .empty;
        try self.listLocal(arena, &out, now);
        for (self.routes.items) |r| for (r.peers) |p| {
            var e = p;
            e.link = linkOf(r, p.link);
            e.link_why = if (r.link != .up) r.why else p.link_why;
            // A relayed note ages here too: no presence follows staleness.
            e.note = freshNote(p.note, p.note_ms, now);
            if (e.note.len == 0) e.note_ms = 0;
            try out.append(arena, e);
        };
        return out.items;
    }

    fn listLocal(self: *Store, arena: std.mem.Allocator, out: *std.ArrayList(PeerInfo), now: i64) error{OutOfMemory}!void {
        for (self.peers.items) |p| {
            const box = self.boxOf(p.address);
            try out.append(arena, .{
                .address = p.address,
                .host = self.host,
                .app = p.app,
                .cwd = p.cwd,
                .pid = p.pid,
                .state = p.state,
                .durable = p.durable,
                .live = true,
                .last_seen_ms = p.last_seen_ms,
                .pending = if (box) |b| @intCast(b.items.items.len) else 0,
                .name_taken = p.name_taken,
                .polls = p.armed == false,
                .facts = if (p.facts_json.len > 0) std.json.parseFromSliceLeaky(std.json.Value, arena, p.facts_json, .{}) catch null else null,
                .model = p.model,
                .last_notification = p.last_notification,
                .subject = if (box) |b| b.subject else "",
                .note = if (box) |b| freshNote(b.note, b.note_ms, now) else "",
                .note_ms = if (box) |b| (if (freshNote(b.note, b.note_ms, now).len > 0) b.note_ms else 0) else 0,
                .alias = if (box) |b| b.alias else "",
                .former = if (box) |b| b.former.items else &.{},
                .work = if (box) |b| (if (b.work.isEmpty()) null else b.work) else null,
            });
        }
        for (self.boxes.items) |b| {
            if (!b.durable or b.isRoute() or self.livePeer(b.address) != null) continue;
            const no_mcp = b.noMcp(now);
            try out.append(arena, .{
                .address = b.address,
                .host = self.host,
                .state = .gone,
                .durable = true,
                .last_seen_ms = if (no_mcp) b.hook_ms else b.last_seen_ms,
                .pending = @intCast(b.items.items.len),
                .subject = b.subject,
                .alias = b.alias,
                .former = b.former.items,
                .no_mcp = no_mcp,
            });
        }
    }

    /// Every assistant of this host whose session runs: the live peers, and
    /// the addresses whose server is down while the session's hooks still
    /// report (`PeerInfo.no_mcp`). Strings borrow the store; valid until its
    /// next mutation.
    pub fn present(self: *const Store, arena: std.mem.Allocator, now: i64) error{OutOfMemory}![]Present {
        var out: std.ArrayList(Present) = .empty;
        for (self.peers.items) |p| {
            const box = self.boxOf(p.address);
            const note = if (box) |b| freshNote(b.note, b.note_ms, now) else "";
            try out.append(arena, .{
                .address = p.address,
                .live = true,
                .state = p.state,
                .alias = if (box) |b| b.alias else "",
                .subject = if (box) |b| b.subject else "",
                .note = note,
                .note_age_ms = if (note.len > 0) now - box.?.note_ms else null,
                .model = p.model,
                .conversation = p.conversation,
                .context_pct = p.context_pct,
            });
        }
        for (self.boxes.items) |b| {
            if (!b.noMcp(now) or self.livePeer(b.address) != null) continue;
            try out.append(arena, .{
                .address = b.address,
                .live = false,
                // Its hooks report, so it is not gone, whatever it said last.
                .state = if (b.last_state == .gone) .unknown else b.last_state,
                .alias = b.alias,
                .subject = b.subject,
                .conversation = b.last_conversation,
            });
        }
        return out.items;
    }

    /// `conn`'s own registration view; null when it is not registered.
    pub fn selfInfo(self: *Store, arena: std.mem.Allocator, conn: u32) error{OutOfMemory}!?SelfInfo {
        const p = self.peerOf(conn) orelse return null;
        var expired: std.ArrayList(Expired) = .empty;
        if (p.wakes_held) if (self.boxOf(p.address)) |b| {
            for (0..b.expired_len) |k| {
                const e = &b.expired[(b.expired_head + k) % EXPIRED_RING];
                try expired.append(arena, .{
                    .id = try arena.dupe(u8, e.id_buf[0..e.id_len]),
                    .from = try arena.dupe(u8, e.from_buf[0..e.from_len]),
                    .from_alias = try arena.dupe(u8, e.from_alias_buf[0..e.from_alias_len]),
                    .sent_ms = e.sent_ms,
                    .expired_ms = e.expired_ms,
                });
            }
        };
        return .{
            .address = p.address,
            .durable = p.durable,
            .name_taken = p.name_taken,
            .requested = p.requested,
            .ttl_hours = @intCast(@min(@divTrunc(@max(self.ttl_ms, 0), 3_600_000), std.math.maxInt(u32))),
            .ttl_ms = self.ttl_ms,
            .expired_while_away = expired.items,
            .alias = self.aliasOf(p.address),
            .alias_refused = p.alias_refused,
            .shown_file = if (self.dir != null) try std.fmt.allocPrint(arena, "{s}/{s}" ++ SHOWN_EXT, .{ self.dir.?, p.address }) else "",
        };
    }

    /// The effective address of `conn`, if registered.
    pub fn addressOf(self: *Store, conn: u32) ?[]const u8 {
        return if (self.peerOf(conn)) |p| p.address else null;
    }

    /// The answer `conn` gets: in older words when its client predates
    /// slow mail (`RegisterReq.slow_mail`), which would not parse them.
    pub fn replyFor(self: *const Store, conn: u32, reply: SendReply) SendReply {
        const p = self.peerOf(conn) orelse return reply;
        if (p.slow_mail) return reply;
        var r = reply;
        r.outcome = r.outcome.compat();
        r.reason = if (r.reason) |why| why.compat() else null;
        r.results = &.{};
        return r;
    }

    /// Set (or with "" clear) the subject of `address`: a live peer of this
    /// host or a durable address (`knows`). A durable one persists it at once.
    /// @return error.UnknownAddress when it is neither.
    pub fn setSubject(self: *Store, address: []const u8, subject: []const u8) (SubjectError || error{ UnknownAddress, OutOfMemory })!void {
        try checkSubject(subject);
        if (!self.knows(address)) return error.UnknownAddress;
        const box = self.boxOf(address).?;
        if (std.mem.eql(u8, box.subject, subject)) return;
        const owned = try self.allocator.dupe(u8, subject);
        self.allocator.free(box.subject);
        box.subject = owned;
        self.presence_dirty = true;
        self.roster_gen +%= 1;
        self.writeMeta(box);
    }

    /// The subject of `address`, "" when none or unknown.
    pub fn subjectOf(self: *const Store, address: []const u8) []const u8 {
        return if (self.boxOf(address)) |b| b.subject else "";
    }

    /// `address` is a live peer of this host or a durable address here.
    pub fn knows(self: *const Store, address: []const u8) bool {
        const box = self.boxOf(address) orelse return false;
        return !box.isRoute() and (box.durable or self.livePeer(address) != null);
    }

    /// A session's hook or status line reported with no live server of its
    /// own (`HookPresence`): the durable address whose last server's client
    /// is the nearest process of the ancestry reads `no_mcp` from now on, until
    /// `HOOK_FRESH_MS` without another report, a server registers it again,
    /// or the state says the session ended (`gone`).
    /// @return the address it named, null when none matched.
    pub fn hookPresence(self: *Store, req: HookPresence, now: i64) ?[]const u8 {
        for (req.ancestry) |pid| {
            if (pid <= 1) continue;
            for (self.boxes.items) |b| {
                if (b.client_pid != pid or !b.durable or b.isRoute() or self.livePeer(b.address) != null) continue;
                const was = b.noMcp(now);
                const ended = if (req.state) |s| s == .gone else false;
                b.hook_ms = if (ended) 0 else now;
                if (req.state) |s| b.last_state = s;
                // What follows an end in its place has said nothing yet.
                const id: ?[]const u8 = if (ended) "" else req.conversation;
                if (id) |v| self.putConversation(&b.last_conversation, v) catch {};
                if (was != b.noMcp(now)) self.presence_dirty = true;
                return b.address;
            }
        }
        return null;
    }

    /// A registration carried a subject: one the rule refuses costs only
    /// the subject (the client checks first; this guards the broker).
    fn subjectFromRegistration(self: *Store, address: []const u8, subject: []const u8) void {
        self.setSubject(address, subject) catch |e| switch (e) {
            error.SubjectTooLong, error.SubjectNotText => self.warnf("peermail: {s}'s registration carried a refused subject: {s}", .{ address, subjectRefusal(@errorCast(e)) }),
            error.UnknownAddress, error.OutOfMemory => self.warnf("peermail: {s}'s subject was not kept", .{address}),
        };
    }

    /// The worker reading `address`'s session screen reports what it runs
    /// besides its main turn; it shows while a server of the address is live.
    pub fn setWork(self: *Store, address: []const u8, work: PeerWork) void {
        const box = self.boxOf(address) orelse return;
        if (box.work.eql(work)) return;
        box.work = work;
        self.presence_dirty = true;
    }

    /// Set (or with "" clear) the note of the live peer `address`: what
    /// its own assistant says it is doing. Setting it again, unchanged
    /// too, restarts its staleness (`NOTE_STALE_MS`).
    /// @return error.NotLive when no server of `address` is live here.
    pub fn setNote(self: *Store, address: []const u8, text: []const u8, now: i64) (NoteError || error{ NotLive, OutOfMemory })!void {
        const v = try checkNote(text);
        if (self.livePeer(address) == null) return error.NotLive;
        const box = self.boxOf(address) orelse return error.NotLive;
        if (!std.mem.eql(u8, box.note, v)) {
            const owned = try self.allocator.dupe(u8, v);
            self.allocator.free(box.note);
            box.note = owned;
        }
        box.note_ms = if (v.len > 0) now else 0;
        self.presence_dirty = true;
    }

    /// The fresh note of `address` at `now`, "" when none, stale or unknown.
    pub fn noteOf(self: *const Store, address: []const u8, now: i64) []const u8 {
        const box = self.boxOf(address) orelse return "";
        return freshNote(box.note, box.note_ms, now);
    }

    fn clearNote(self: *Store, box: *Box) void {
        self.allocator.free(box.note);
        box.note = &.{};
        box.note_ms = 0;
    }

    // ---------------------------------------------------------- aliases

    /// The alias of `address` here, "" when none.
    pub fn aliasOf(self: *const Store, address: []const u8) []const u8 {
        return if (self.boxOf(address)) |b| b.alias else "";
    }

    /// Offer the live peer `address` what its session is called now; null
    /// when no session here is known to have that address (yet), and then
    /// only its working directory can give it a first alias
    /// (`defaultAlias` is the source order). An address without an alias
    /// takes what comes first; `AliasFrom` says what moves one it has. An
    /// alias from before that was kept stays until the session is called
    /// something else than it is now. A non-durable address never resumes a
    /// gone holder's alias: that would move the holder's durable mail into a
    /// box that dies with its connection.
    pub fn offerNames(self: *Store, address: []const u8, names: ?Names, now: i64) error{OutOfMemory}!void {
        const p = self.livePeer(address) orelse return;
        if (p.name_taken) return;
        const box = self.boxOf(address) orelse return;
        if (names == null and box.alias.len > 0) return;
        var sb: [peeraddr.SLUG_MAX]u8 = undefined;
        const src = defaultAlias(&sb, names orelse .{}, p.cwd) orelse return;
        if (box.alias.len > 0) switch (box.alias_from) {
            .asked => return,
            .unknown => {
                box.alias_from = if (src.from == .name) .name else .title;
                try self.noteSource(box, src);
                return self.writeMeta(box);
            },
            .dir => if (src.from == .dir) return,
            .title => if (src.from != .name) return,
            .name => if (src.from != .name or std.mem.eql(u8, src.slug, box.alias_of)) return,
        };
        var ab: [peeraddr.ALIAS_MAX]u8 = undefined;
        const ch = self.chooseAlias(&ab, src.slug, address, if (box.durable) .resume_gone else .free_only) orelse return;
        box.alias_from = src.from;
        try self.noteSource(box, src);
        try self.giveAlias(box, ch, now);
        self.writeMeta(box);
    }

    /// Remember the session name `src` as what `box`'s alias is made of.
    fn noteSource(self: *Store, box: *Box, src: AliasSource) error{OutOfMemory}!void {
        const owned = try self.allocator.dupe(u8, if (src.from == .name) src.slug else "");
        self.allocator.free(box.alias_of);
        box.alias_of = owned;
    }

    /// The address of this host that `name` names (an alias or an
    /// address); null when it names none.
    pub fn resolveLocal(self: *const Store, name: []const u8) ?[]const u8 {
        const r = self.resolve(name);
        return if (self.knows(r)) r else null;
    }

    /// What `to` names, as this side addresses it: a host-qualified
    /// address as it is; the holder of the exact alias `to` (a live one
    /// first); a known address; the holder of `to`'s slug (so `Zenit`
    /// finds `zenit`); whoever had that alias last (`Box.former`); where a
    /// yielded address's alias went (`Moved`); else `to` itself. May borrow
    /// the store until its next mutation.
    fn resolve(self: *const Store, to: []const u8) []const u8 {
        if (std.mem.indexOfScalar(u8, to, '/') != null) return to;
        if (self.holderOf(to, null)) |h| return h.address;
        if (self.boxOf(to) != null or self.goneHas(to)) return to;
        var sb: [peeraddr.SLUG_MAX]u8 = undefined;
        if (peeraddr.slugify(&sb, to)) |slug| {
            if (self.holderOf(slug, null)) |h| return h.address;
            if (self.formerHolder(slug)) |a| return a;
        }
        if (self.movedAlias(to)) |al| {
            if (self.holderOf(al, null)) |h| return h.address;
            if (self.formerHolder(al)) |a| return a;
        }
        return to;
    }

    /// Whose alias `alias` was before nobody had it, as this side names the
    /// address: one here before one elsewhere, a live one first.
    fn formerHolder(self: *const Store, alias: []const u8) ?[]const u8 {
        var gone: ?[]const u8 = null;
        for (self.boxes.items) |b| for (b.former.items) |f| {
            if (!std.mem.eql(u8, f, alias)) continue;
            if (self.livePeer(b.address) != null) return b.address;
            if (gone == null) gone = b.address;
        };
        for (self.routes.items) |r| for (r.peers) |p| for (p.former) |f| {
            if (!std.mem.eql(u8, f, alias)) continue;
            if (p.live) return p.address;
            if (gone == null) gone = p.address;
        };
        return gone;
    }

    /// `box` had `alias` until now; it still reaches it unless somebody has it.
    fn addFormer(self: *Store, box: *Box, alias: []const u8) error{OutOfMemory}!void {
        if (alias.len == 0 or self.holderOf(alias, box.address) != null) return;
        for (box.former.items) |f| if (std.mem.eql(u8, f, alias)) return;
        const owned = try self.allocator.dupe(u8, alias);
        errdefer self.allocator.free(owned);
        try box.former.insert(self.allocator, 0, owned);
        if (box.former.items.len > FORMER_MAX) self.allocator.free(box.former.pop().?);
    }

    /// Somebody has `alias` now: it reaches nobody who had it before.
    fn dropFormer(self: *Store, alias: []const u8) void {
        for (self.boxes.items) |b| {
            const i = for (b.former.items, 0..) |f, i| {
                if (std.mem.eql(u8, f, alias)) break i;
            } else continue;
            self.allocator.free(b.former.orderedRemove(i));
            self.writeMeta(b);
        }
    }

    /// The live peer `p` asks for the alias `want`. Explicit: exactly its
    /// slug, refused (`alias_refused`) when a live holder has it.
    fn requestAlias(self: *Store, p: *Peer, want: []const u8, explicit: bool, now: i64) error{OutOfMemory}!void {
        self.allocator.free(p.alias_refused);
        p.alias_refused = &.{};
        const box = self.boxOf(p.address) orelse return;
        var sb: [peeraddr.SLUG_MAX]u8 = undefined;
        const slug = if (explicit and peeraddr.validAlias(want)) want else peeraddr.slugify(&sb, want) orelse return;
        var ab: [peeraddr.ALIAS_MAX]u8 = undefined;
        const choice = self.chooseAlias(&ab, slug, p.address, if (explicit) .explicit else .resume_gone) orelse {
            if (self.holderOf(slug, p.address)) |h| p.alias_refused = try self.allocator.dupe(u8, h.address);
            return;
        };
        const first = box.alias_from != .asked;
        box.alias_from = .asked;
        try self.giveAlias(box, choice, now);
        // A presence update asks again: only a change is written.
        if (first) self.writeMeta(box);
    }

    /// Who holds `alias` other than `except` (null: anyone): a live holder
    /// first, local before remote; a gone one only when none is live. A
    /// peer behind a link that is down counts as it was last reported, so
    /// a session elsewhere keeps its alias through an outage.
    fn holderOf(self: *const Store, alias: []const u8, except: ?[]const u8) ?Holder {
        var gone: ?Holder = null;
        for (self.boxes.items) |b| {
            if (b.isRoute() or !std.mem.eql(u8, b.alias, alias)) continue;
            if (except) |x| if (std.mem.eql(u8, b.address, x)) continue;
            const h = Holder{ .address = b.address, .live = self.livePeer(b.address) != null, .box = b, .subject = b.subject };
            if (h.live) return h;
            if (gone == null) gone = h;
        }
        for (self.routes.items) |r| for (r.peers) |p| {
            if (!std.mem.eql(u8, p.alias, alias)) continue;
            if (except) |x| if (std.mem.eql(u8, p.address, x)) continue;
            const h = Holder{ .address = p.address, .live = p.live, .subject = p.subject };
            if (h.live) return h;
            if (gone == null) gone = h;
        };
        return gone;
    }

    /// The first of `base`, `base-1`, `base-2`, ... that `address` may take
    /// under `claim`; one it already holds counts as free.
    fn chooseAlias(self: *const Store, buf: *[peeraddr.ALIAS_MAX]u8, base: []const u8, address: []const u8, claim: Claim) ?Choice {
        var k: u32 = 0;
        while (k <= peeraddr.ALIAS_SUFFIX_MAX) : (k += 1) {
            const cand = peeraddr.aliasCandidate(buf, base, k);
            const h = self.holderOf(cand, address) orelse return .{ .alias = cand };
            switch (claim) {
                .resume_gone => if (!h.live) return .{ .alias = cand, .resumes = h },
                .free_only => {},
                .explicit => return if (h.live) null else .{ .alias = cand, .resumes = h },
            }
        }
        return null;
    }

    /// `box` takes `choice.alias`. A gone holder's mailbox here yields to
    /// it at once; a gone holder elsewhere lends its subject, and its own
    /// broker forwards its mail once it sees the alias held (`reconcile`).
    fn giveAlias(self: *Store, box: *Box, choice: Choice, now: i64) error{OutOfMemory}!void {
        if (!std.mem.eql(u8, box.alias, choice.alias)) {
            const owned = try self.allocator.dupe(u8, choice.alias);
            errdefer self.allocator.free(owned);
            try self.addFormer(box, box.alias);
            self.allocator.free(box.alias);
            box.alias = owned;
            self.dropFormer(box.alias);
            self.writeMeta(box);
            self.presence_dirty = true;
            self.roster_gen +%= 1;
            if (self.livePeer(box.address)) |p| _ = self.emit.call(p.conn, .self_changed);
        }
        const h = choice.resumes orelse return;
        if (h.box) |old| return self.yieldBox(old, box.address, old.alias, now);
        if (box.subject.len == 0 and h.subject.len > 0) self.subjectFromRegistration(box.address, h.subject);
    }

    /// The gone mailbox `old` gives its alias up to the holder `to_in` (as
    /// this side names it): its messages and events go there, by relay when
    /// `to_in` is on another host, and a local `to_in` without a subject
    /// takes `old`'s. `old` is then forgotten, files and all; mail still
    /// sent to its address follows the alias `follow` (`Moved`).
    fn yieldBox(self: *Store, old: *Box, to_in: []const u8, follow: []const u8, now: i64) void {
        var tb: [peeraddr.ADDRESS_MAX]u8 = undefined;
        const n = @min(to_in.len, tb.len);
        @memcpy(tb[0..n], to_in[0..n]);
        const to = tb[0..n];
        self.movedAdd(old.address, follow);
        self.takeShown(old.address, now);
        const local: ?*Box = blk: {
            const a = peeraddr.Address.parse(to) catch break :blk null;
            if (a.host) |h| if (!self.isSelfHost(h)) break :blk null;
            break :blk self.boxOf(a.name);
        };
        var items = old.items;
        old.items = .empty;
        defer items.deinit(self.allocator);
        if (local) |nb| {
            if (nb.subject.len == 0 and old.subject.len > 0) self.subjectFromRegistration(nb.address, old.subject);
            for (old.former.items) |f| self.addFormer(nb, f) catch self.warnf("peermail: out of memory; mail to {s} finds nobody", .{f});
            self.ledger.reown(old.address, nb.address) catch self.warnf("peermail: out of memory; {s} cannot take back what it sent as {s}", .{ nb.address, old.address });
            for (items.items) |s| {
                if (s.item.kind == .message) {
                    if (self.entryOf(&s.item)) |e| self.rehome(e, nb.address, .waiting);
                    s.item.to = s.arena.allocator().dupe(u8, nb.address) catch s.item.to;
                }
                s.delivered_to = 0;
                self.appendItem(nb, s) catch {
                    self.warnf("peermail: {s} lost moving from {s}: out of memory", .{ s.item.id, old.address });
                    freeStored(self.allocator, s);
                };
            }
            if (self.livePeer(nb.address)) |p| self.flush(p.conn, now);
        } else for (items.items) |s| {
            defer freeStored(self.allocator, s);
            switch (s.item.kind) {
                .message => {
                    const entry = self.entryOf(&s.item);
                    if (entry) |e| self.rehome(e, to, .outbound);
                    var idb: [ID_LEN]u8 = undefined;
                    const res = self.route(.{ .id = s.item.sentId(), .from = s.item.from, .to = to, .sent_ms = s.item.sent_ms, .text = s.item.text, .reply_to = s.item.reply_to, .quiet = s.item.quiet }, .none, now, &idb) catch |e| {
                        self.warnf("peermail: {s} lost forwarding from {s}: {s}", .{ s.item.id, old.address, @errorName(e) });
                        continue;
                    };
                    if (res.outcome == .refused) {
                        if (entry) |e| if (e.had != .unclear) self.end(e, .gone, now, now);
                        self.notifySender(&s.item, .{ .id = s.item.sentId(), .outcome = .refused, .reason = res.reason, .to = to, .to_alias = old.alias, .queued_ms = now - s.item.sent_ms }, now);
                    }
                },
                .event => self.deliverEvent(to, .{ .id = s.item.id, .outcome = s.item.outcome, .reason = s.item.reason, .to = s.item.to, .to_alias = s.item.to_alias, .queued_ms = s.item.queued_ms, .kept = s.item.kept }, now),
            }
        }
        self.dropBox(old);
    }

    /// Every gone mailbox here whose alias a live holder elsewhere holds
    /// yields to it (a session that resumed the alias on another host, or
    /// a member's claim the hub kept).
    fn reconcile(self: *Store, now: i64) void {
        for (self.routes.items) |r| for (r.peers) |p| if (p.alias.len > 0) self.dropFormer(p.alias);
        var i: usize = 0;
        while (i < self.boxes.items.len) {
            const b = self.boxes.items[i];
            i += 1;
            if (b.isRoute() or b.alias.len == 0 or self.livePeer(b.address) != null) continue;
            const h = self.holderOf(b.alias, b.address) orelse continue;
            if (!h.live) continue;
            self.yieldBox(b, h.address, b.alias, now);
            i = 0;
        }
    }

    /// Forget the mailbox `box` and its files.
    fn dropBox(self: *Store, box: *Box) void {
        const i = self.boxIndex(box.address) orelse return;
        _ = self.boxes.orderedRemove(i);
        if (box.durable) {
            var pbuf: [4096]u8 = undefined;
            if (self.filePath(&pbuf, box.address)) |path| self.unlinkPath(path);
            if (self.metaPath(&pbuf, box.address)) |path| self.unlinkPath(path);
            if (self.shownPath(&pbuf, box.address)) |path| self.unlinkPath(path);
        }
        self.presence_dirty = true;
        self.roster_gen +%= 1;
        self.freeBox(box);
    }

    fn unlinkPath(self: *Store, path: []const u8) void {
        var z: [4096]u8 = undefined;
        const pz = pathz.pathZ(&z, path) catch return;
        if (c.unlink(pz) != 0 and std.c._errno().* != c.ENOENT) self.warnf("peermail: cannot remove {s}", .{path});
    }

    fn movedAdd(self: *Store, address: []const u8, alias: []const u8) void {
        var m = Moved{};
        const n = @min(address.len, m.addr_buf.len);
        @memcpy(m.addr_buf[0..n], address[0..n]);
        m.addr_len = @intCast(n);
        const k = @min(alias.len, m.alias_buf.len);
        @memcpy(m.alias_buf[0..k], alias[0..k]);
        m.alias_len = @intCast(k);
        if (self.moved_len < MOVED_RING) {
            self.moved[self.moved_len] = m;
            self.moved_len += 1;
        } else {
            self.moved[self.moved_head] = m;
            self.moved_head = (self.moved_head + 1) % MOVED_RING;
        }
    }

    /// The alias the yielded `address` moved with, newest first.
    fn movedAlias(self: *const Store, address: []const u8) ?[]const u8 {
        var k = self.moved_len;
        while (k > 0) {
            k -= 1;
            const m = &self.moved[(self.moved_head + k) % self.moved_len];
            if (std.mem.eql(u8, m.address(), address)) return m.alias();
        }
        return null;
    }

    /// Hub: judge the aliases link `r`'s member reported against everyone
    /// else's. A grant already decided overrides what the member still
    /// reports and goes once it reports it, or once its session has another
    /// name altogether; a live peer whose alias another live holder already
    /// has (the newer claim) is granted the next one.
    fn judgeAliases(self: *Store, r: *Route) error{OutOfMemory}!void {
        const a = r.arena.allocator();
        var gi: usize = 0;
        while (gi < r.grants.items.len) {
            const g = r.grants.items[gi];
            const p: ?*PeerInfo = for (r.peers) |*pp| {
                if (std.mem.eql(u8, pp.address, g.address)) break pp;
            } else null;
            if (p == null or std.mem.eql(u8, p.?.alias, g.alias) or !sameBase(p.?.alias, g.alias)) {
                freeGrant(self.allocator, r.grants.orderedRemove(gi));
                continue;
            }
            p.?.alias = try a.dupe(u8, g.alias);
            gi += 1;
        }
        for (r.peers) |*p| {
            if (!p.live or p.alias.len == 0) continue;
            const h = self.holderOf(p.alias, p.address) orelse continue;
            if (!h.live) continue;
            var ab: [peeraddr.ALIAS_MAX]u8 = undefined;
            const ch = self.chooseAlias(&ab, peeraddr.aliasBase(p.alias), p.address, .resume_gone) orelse continue;
            p.alias = try a.dupe(u8, ch.alias);
            try self.setGrant(r, p.address, p.alias);
        }
    }

    fn setGrant(self: *Store, r: *Route, address: []const u8, alias: []const u8) error{OutOfMemory}!void {
        const owned_alias = try self.allocator.dupe(u8, alias);
        errdefer self.allocator.free(owned_alias);
        for (r.grants.items) |*g| if (std.mem.eql(u8, g.address, address)) {
            self.allocator.free(g.alias);
            g.alias = owned_alias;
            return;
        };
        const owned_addr = try self.allocator.dupe(u8, address);
        errdefer self.allocator.free(owned_addr);
        try r.grants.append(self.allocator, .{ .address = owned_addr, .alias = owned_alias });
    }

    /// Member: the aliases the hub decided for this host's peers.
    fn applyGrants(self: *Store, grants: []const Grant, now: i64) void {
        for (grants) |g| {
            if (!peeraddr.validAlias(g.alias)) continue;
            const box = self.boxOf(g.address) orelse continue;
            if (box.isRoute() or std.mem.eql(u8, box.alias, g.alias)) continue;
            // Decided before the hub heard that the session has another name.
            if (box.alias.len > 0 and !sameBase(box.alias, g.alias)) continue;
            self.giveAlias(box, .{ .alias = g.alias }, now) catch self.warnf("peermail: out of memory taking the hub's alias {s} for {s}", .{ g.alias, g.address });
        }
    }

    /// Migration, once per mailbox: a durable address from before aliases
    /// (a name, not a minted `p-`/`n-`/`anon-` one) takes its own slug, or
    /// the next free suffix (nothing is merged), in address order.
    fn migrateLegacy(self: *Store) void {
        var legacy: std.ArrayList(*Box) = .empty;
        defer legacy.deinit(self.allocator);
        for (self.boxes.items) |b| {
            if (b.isRoute() or !b.durable or b.alias.len > 0 or peeraddr.isReservedName(b.address)) continue;
            legacy.append(self.allocator, b) catch return self.warnf("peermail: out of memory migrating mailboxes to aliases", .{});
        }
        std.mem.sort(*Box, legacy.items, {}, struct {
            fn lt(_: void, x: *Box, y: *Box) bool {
                return std.mem.lessThan(u8, x.address, y.address);
            }
        }.lt);
        for (legacy.items) |b| {
            var sb: [peeraddr.SLUG_MAX]u8 = undefined;
            var ab: [peeraddr.ALIAS_MAX]u8 = undefined;
            const slug = peeraddr.slugify(&sb, b.address) orelse continue;
            const ch = self.chooseAlias(&ab, slug, b.address, .free_only) orelse continue;
            b.alias = self.allocator.dupe(u8, ch.alias) catch return self.warnf("peermail: out of memory migrating mailboxes to aliases", .{});
            b.alias_from = .asked;
            self.writeMeta(b);
        }
    }

    // ------------------------------------------------------- federation

    /// This broker's part in federation.
    pub fn federation(self: *const Store) PeerFederation {
        if (self.hub) return .hub;
        return if (self.uplink() != null) .member else .off;
    }

    /// Every federated host and its link: on a hub one per domain; on a
    /// member the hub (`host` empty until it said hello since this broker
    /// started) and then the hosts it reported, down while the uplink is
    /// (with the uplink's reason).
    pub fn hostList(self: *Store, arena: std.mem.Allocator, now: i64) error{OutOfMemory}![]HostInfo {
        var out: std.ArrayList(HostInfo) = .empty;
        for (self.routes.items) |r| {
            const own = r.info(now);
            try out.append(arena, own);
            for (r.hosts) |h| {
                var e = h;
                if (r.link != .up) {
                    e.link = r.link;
                    e.why = own.why;
                    e.detail = own.detail;
                    e.retry_in_ms = own.retry_in_ms;
                    e.redialing = own.redialing;
                }
                try out.append(arena, e);
            }
        }
        return out.items;
    }

    /// This broker's part as config has it now: the hub of `domains`, or no
    /// hub (and no domains). A route that stays keeps its link, peers and mail. One that goes
    /// is hung up and leaves its mailbox behind, as a restart would, for the
    /// day its domain is back. The links that were dialed are closed already
    /// (`peerlink.Links.follow`).
    pub fn configure(self: *Store, hub: bool, domains: []const []const u8, inbound: []const []const u8, now: i64) error{OutOfMemory}!void {
        var i: usize = 0;
        while (i < self.routes.items.len) {
            const r = self.routes.items[i];
            const stays = if (hub) self.hub and named(domains, r.name) else !self.hub;
            if (stays) {
                i += 1;
                continue;
            }
            self.hangUp(r, now);
            _ = self.routes.orderedRemove(i);
            self.freeRoute(r);
        }
        self.hub = hub;
        for (domains) |name| {
            const direction: PeerLinkDirection = if (named(inbound, name)) .inbound else .outbound;
            const old = self.routeNamed(name);
            const r = old orelse try self.addRoute(name);
            if (old != null and r.direction == direction) continue;
            self.hangUp(r, now);
            r.direction = direction;
            unexplained(r);
            if (direction == .inbound) r.why = .awaiting_dial;
        }
        if (self.uplink()) |r| if (r.conn == 0) {
            // What the hub that was left said of others is nobody's word now.
            _ = r.arena.reset(.free_all);
            r.peers = &.{};
            r.hosts = &.{};
            unexplained(r);
        };
        self.presence_dirty = true;
        self.roster_gen +%= 1;
    }

    fn named(names: []const []const u8, name: []const u8) bool {
        for (names) |n| if (std.mem.eql(u8, n, name)) return true;
        return false;
    }

    /// Close `r`'s link, if it has one.
    fn hangUp(self: *Store, r: *Route, now: i64) void {
        const conn = r.conn;
        if (conn == 0) return;
        self.detach(r, now);
        _ = self.emit.call(conn, .{ .hangup = "config.conf no longer has it" });
    }

    /// Forget why `r` is down and when it is dialed again.
    fn unexplained(r: *Route) void {
        r.why = null;
        r.retry_at_ms = 0;
        r.redialing = false;
    }

    /// Whether a far daemon refused this broker's hello and no link is up.
    pub fn helloRefused(self: *const Store) bool {
        var refusal = false;
        for (self.routes.items) |r| {
            if (r.conn != 0) return false;
            if (r.why == .refused) refusal = true;
        }
        return refusal;
    }

    /// Go by `host` from now on, unless a link is up: the far side knows
    /// this host by the name its hello said.
    /// @return whether the name changed.
    pub fn rename(self: *Store, host: []const u8) error{OutOfMemory}!bool {
        if (std.mem.eql(u8, host, self.host)) return false;
        for (self.routes.items) |r| if (r.conn != 0) return false;
        const owned = try self.allocator.dupe(u8, host);
        self.allocator.free(self.host);
        self.host = owned;
        return true;
    }

    /// The route the link to `domain` serves: that domain's on a hub, the
    /// uplink on a member.
    fn linkRoute(self: *Store, domain: []const u8) ?*Route {
        return if (self.hub) self.routeNamed(domain) else (self.ensureUplink() catch null);
    }

    /// Why the link to `domain` is not up, from where it failed (`peerlink`);
    /// `retry_in_ms` > 0: when it is dialed again. Up clears it.
    pub fn linkWhy(self: *Store, domain: []const u8, why: PeerLinkWhy, detail: []const u8, retry_in_ms: i64, now: i64) void {
        const r = self.linkRoute(domain) orelse return;
        // Another connection holds it now: what failed is not its state.
        if (r.link == .up) return;
        const owned = self.allocator.dupe(u8, utf8Prefix(detail, LINK_DETAIL_MAX)) catch return self.warnf("peermail: out of memory noting why the link to {s} is down", .{domain});
        self.allocator.free(r.why_detail);
        r.why_detail = owned;
        r.why = why;
        r.retry_at_ms = if (retry_in_ms > 0) now + retry_in_ms else 0;
        r.redialing = false;
        self.presence_dirty = true;
    }

    /// A dial of `domain` started: the reason it last failed for stays,
    /// marked redialing; a first dial reads `dialing`.
    pub fn linkDialing(self: *Store, domain: []const u8) void {
        const r = self.linkRoute(domain) orelse return;
        r.retry_at_ms = 0;
        if (r.why == null) r.why = .dialing else r.redialing = r.why.? != .dialing;
        self.presence_dirty = true;
    }

    /// Hub: the link to `domain` came up as connection `conn` to `far`;
    /// its outbound mail is relayed at once. Monotonic `mono`.
    pub fn linkUp(self: *Store, domain: []const u8, conn: u32, far: Far, now: i64, mono: i64) void {
        const r = self.routeNamed(domain) orelse return;
        r.far_slow = far.slow;
        r.far_retracts = far.retracts;
        self.hold(r, conn, far, now, mono);
    }

    /// `domain`'s daemon predates federation (on a member: the hub it
    /// calls in to predates call-ins).
    pub fn linkUnsupported(self: *Store, domain: []const u8, now: i64) void {
        const r = self.linkRoute(domain) orelse return;
        if (r.conn != 0) self.detach(r, now);
        r.link = .unsupported;
        r.last_seen_ms = now;
        self.presence_dirty = true;
    }

    /// Member: a hub said hello on connection `conn`, which `direction`
    /// says who dialed. Ask `admit` first: a hello it allows replaces an
    /// older link.
    pub fn uplinkUp(self: *Store, conn: u32, hello: HubHello, direction: PeerLinkDirection, now: i64, mono: i64) LinkError!void {
        if (self.hub) return error.NotLinked;
        peeraddr.validHost(hello.host) catch return error.BadAddress;
        peeraddr.validHost(hello.as) catch return error.BadAddress;
        const r = try self.ensureUplink();
        const host = try self.allocator.dupe(u8, hello.host);
        errdefer self.allocator.free(host);
        const as = try self.allocator.dupe(u8, hello.as);
        self.allocator.free(r.host);
        r.host = host;
        self.allocator.free(self.as_name);
        self.as_name = as;
        self.touchFile(r.box);
        r.direction = direction;
        r.far_slow = hello.slow_mail;
        r.far_retracts = hello.retracts;
        self.hold(r, conn, hello.far(), now, mono);
    }

    /// `r`'s link is `conn` to `far` from now on. A live link on another
    /// connection is replaced: hung up, and counted (`peerhold.Flap`).
    fn hold(self: *Store, r: *Route, conn: u32, far: Far, now: i64, mono: i64) void {
        if (r.conn != 0 and r.conn != conn) {
            const old = r.conn;
            const was = r.holder.who.view();
            const name = if (r.host.len > 0) r.host else "the hub";
            if (r.holder.flap.replaced(mono, was, far.instance)) {
                self.warnf("peer federation: the link to {s} is FLAPPING: {s}. Two daemons link as that host; stop the one that should not (only a host's per-user daemon federates). Each replacement is no longer logged.", .{ name, r.holder.flap.detail() });
            } else if (!r.holder.flap.flapping) {
                var ob: [256]u8 = undefined;
                var nb: [256]u8 = undefined;
                self.warnf("peer federation: {s} linked again ({s}); its older link ({s}) is closed", .{ name, far.instance.describe(&nb), was.describe(&ob) });
            }
            self.detach(r, now);
            _ = self.emit.call(old, .{ .hangup = "a newer link of the same host replaced it" });
        }
        r.holder.hold(far.instance, far.beats, mono);
        self.attach(r, conn, now);
    }

    /// Something arrived over link `conn` at monotonic `mono`.
    pub fn linkHeard(self: *Store, conn: u32, mono: i64) void {
        const r = self.routeByConn(conn) orelse return;
        r.holder.heard(mono);
    }

    /// Whether the link to `domain` (on a member: the uplink) flaps now.
    pub fn linkFlapping(self: *Store, domain: []const u8) bool {
        const r = (if (self.hub) self.routeNamed(domain) else self.uplink()) orelse return false;
        return r.holder.flap.flapping;
    }

    /// Beat on every live link whose far side takes beats, close those
    /// whose far side fell silent (`peerhold.SILENCE_MS`), and say once
    /// when a flapping link settled. Wall `now`, monotonic `mono`.
    pub fn beat(self: *Store, now: i64, mono: i64) void {
        for (self.routes.items) |r| {
            const name = if (r.host.len > 0) r.host else "the hub";
            if (r.holder.flap.settle(mono)) {
                self.warnf("peer federation: the link to {s} stopped flapping", .{name});
                self.presence_dirty = true;
            }
            if (r.conn == 0) continue;
            switch (r.holder.due(mono)) {
                .none => {},
                .beat => {
                    _ = self.emit.call(r.conn, .beat);
                    r.holder.sent(mono);
                },
                .silent => {
                    const old = r.conn;
                    var ib: [256]u8 = undefined;
                    self.warnf("peer federation: nothing heard over the link to {s} ({s}) for {d} s; it is closed", .{ name, r.holder.who.view().describe(&ib), @divTrunc(mono - r.holder.heard_ms, 1000) });
                    self.detach(r, now);
                    _ = self.emit.call(old, .{ .hangup = std.fmt.comptimePrint("nothing heard over it for {d} s", .{@divTrunc(peerhold.SILENCE_MS, 1000)}) });
                },
            }
        }
    }

    /// Connection `conn` closed: a link it carried is down. Its peers stay
    /// listed with their last state; sends waiting on it learn `queued`.
    pub fn connGone(self: *Store, conn: u32, now: i64) void {
        const r = self.routeByConn(conn) orelse return;
        self.detach(r, now);
    }

    /// One relayed item from link `conn`.
    /// @return error.NotLinked when `conn` carries no link (no hello yet).
    pub fn relayIn(self: *Store, conn: u32, rl: Relay, now: i64) LinkError!void {
        const r = self.routeByConn(conn) orelse return error.NotLinked;
        r.last_seen_ms = now;
        switch (rl.kind) {
            .presence => try self.takePresence(r, rl, now),
            .mail => try self.takeMail(r, rl, now),
            .event => self.takeEvent(r, rl, now),
            .stored => self.takeStored(r, rl, now),
            .retract => try self.takeRetract(r, rl, now),
            .fate => self.takeFate(r, rl, now),
        }
    }

    /// Periodic federation work: sends whose far answer is overdue learn
    /// `queued`, a `no_mcp` past `HOOK_FRESH_MS` lapses, and each live link
    /// gets the presence snapshot it is owed.
    pub fn tick(self: *Store, now: i64) void {
        self.answerPending(.{ .overdue = now });
        self.answerDue(null, now);
        for (self.boxes.items) |b| if (b.hook_ms > 0 and !b.noMcp(now)) {
            b.hook_ms = 0;
            self.presence_dirty = true;
        };
        if (!self.presence_dirty) return;
        self.presence_dirty = false;
        for (self.routes.items) |r| {
            if (r.conn != 0) self.sendPresence(r, now) catch self.warnf("peermail: out of memory relaying presence to {s}", .{r.host});
        }
    }

    fn attach(self: *Store, r: *Route, conn: u32, now: i64) void {
        r.conn = conn;
        r.link = .up;
        r.why = null;
        r.retry_at_ms = 0;
        r.redialing = false;
        r.last_seen_ms = now;
        self.presence_dirty = true;
        for (r.box.items.items) |s| {
            if (s.delivered_to == conn) continue;
            if (self.entryOf(&s.item)) |e| if (e.had == .nobody) self.noted(e, self.ledger.hold(e, .one, .{}));
            _ = self.relayItem(r, s, now);
        }
        self.settleWanted(now);
    }

    fn detach(self: *Store, r: *Route, now: i64) void {
        const old = r.conn;
        r.conn = 0;
        r.link = .down;
        // The far side dials this link (a call-in member, or a member's
        // hub that dials it): only it can bring it back.
        if (r.direction == .inbound) {
            r.why = .awaiting_dial;
            r.redialing = false;
        }
        r.last_seen_ms = now;
        self.presence_dirty = true;
        self.answerPending(.{ .route_conn = old });
        self.answerDue(old, now);
    }

    fn takePresence(self: *Store, r: *Route, rl: Relay, now: i64) error{OutOfMemory}!void {
        _ = r.arena.reset(.free_all);
        r.peers = &.{};
        r.hosts = &.{};
        const a = r.arena.allocator();
        const via = try a.dupe(u8, r.host);
        const peers = try a.alloc(PeerInfo, @min(rl.peers.len, PRESENCE_PEERS_MAX));
        for (rl.peers[0..peers.len], peers) |p, *o| {
            var b: [peeraddr.ADDRESS_MAX]u8 = undefined;
            o.* = .{
                .address = try a.dupe(u8, self.inAddr(&b, r, p.address)),
                .host = try a.dupe(u8, p.host),
                .app = try a.dupe(u8, p.app),
                .cwd = try a.dupe(u8, p.cwd),
                .pid = p.pid,
                .state = p.state,
                .durable = p.durable,
                .live = p.live,
                .last_seen_ms = RelayAge.seenAt(now, p.last_seen_ms),
                .pending = p.pending,
                .name_taken = p.name_taken,
                .polls = p.polls,
                .no_mcp = p.no_mcp,
                .facts = if (p.facts) |f| try @import("../util/jsonclone.zig").clone(a, f) else null,
                .model = try a.dupe(u8, p.model),
                .last_notification = try a.dupe(u8, p.last_notification),
                .subject = try a.dupe(u8, p.subject),
                .note = try a.dupe(u8, p.note),
                .note_ms = RelayAge.seenAt(now, p.note_ms),
                .alias = try a.dupe(u8, p.alias),
                .former = try dupeNames(a, p.former[0..@min(p.former.len, FORMER_MAX)]),
                .work = p.work,
                .via_host = via,
                // A hub judges its own links; a member keeps the hub's view.
                .link = if (self.hub) null else p.link,
                .link_why = if (self.hub) null else p.link_why,
            };
        }
        r.peers = peers;
        if (!self.hub) {
            const hosts = try a.alloc(HostInfo, @min(rl.hosts.len, PRESENCE_PEERS_MAX));
            for (rl.hosts[0..hosts.len], hosts) |h, *o| o.* = .{ .host = try a.dupe(u8, h.host), .link = h.link, .last_seen_ms = RelayAge.seenAt(now, h.last_seen_ms), .why = h.why, .detail = try a.dupe(u8, h.detail), .redialing = h.redialing };
            r.hosts = hosts;
        }
        // The hub judges every claim against the network and passes every
        // host's peers on to the others; a member takes what it decided.
        if (self.hub) {
            try self.judgeAliases(r);
            self.presence_dirty = true;
        } else self.applyGrants(rl.grants, now);
        self.reconcile(now);
    }

    fn takeMail(self: *Store, r: *Route, rl: Relay, now: i64) Error!void {
        if (!validId(rl.id)) return self.warnf("peermail: relayed mail from {s} without a valid id dropped", .{r.host});
        var tb: [peeraddr.ADDRESS_MAX]u8 = undefined;
        const to = self.inAddr(&tb, r, rl.to);
        if (self.seenFind(rl.id, .message, to)) |sn| return self.answerStored(r, rl.id, .message, to, .{ .outcome = sn.outcome, .reason = sn.reason });
        // Still waiting for a third host's answer: answer this link instead.
        if (self.pendingIndex(rl.id, to)) |i| {
            self.pending.items[i].waiter = .{ .link = r.conn };
            return;
        }
        if (self.ledger.isBack(rl.id)) return self.answerStored(r, rl.id, .message, to, .{ .outcome = .queued });
        // A member speaks only for its own peers, and is handed only mail for them.
        const foreign = if (self.hub)
            std.mem.indexOfScalar(u8, rl.from.address, '/') != null
        else blk: {
            const addr = peeraddr.Address.parse(rl.to) catch break :blk false;
            break :blk if (addr.host) |h| !self.isSelfHost(h) else false;
        };
        if (foreign) return self.answerStored(r, rl.id, .message, to, .{ .outcome = .refused, .reason = .unknown_address });
        if (rl.text.len > PEER_TEXT_MAX) return self.answerStored(r, rl.id, .message, to, .{ .outcome = .refused, .reason = .too_large });
        var fb: [peeraddr.ADDRESS_MAX]u8 = undefined;
        var idb: [ID_LEN]u8 = undefined;
        const res = try self.route(.{
            .id = rl.id,
            .from = .{ .address = self.inAddr(&fb, r, rl.from.address), .host = rl.from.host, .cwd = rl.from.cwd, .app = rl.from.app, .pid = rl.from.pid, .alias = rl.from.alias },
            .to = to,
            .sent_ms = RelayAge.at(now, rl.age_ms),
            .text = rl.text,
            .reply_to = rl.reply_to,
            .quiet = rl.quiet,
            .asked = to,
        }, .{ .link = r.conn }, now, &idb);
        if (!res.deferred) self.answerStored(r, rl.id, .message, to, .{ .outcome = res.outcome, .reason = res.reason, .to_state = res.to_state, .to_polls = res.to_polls, .to_no_mcp = res.to_no_mcp });
    }

    fn takeEvent(self: *Store, r: *Route, rl: Relay, now: i64) void {
        if (!validId(rl.id)) return self.warnf("peermail: relayed event from {s} without a valid id dropped", .{r.host});
        var tb: [peeraddr.ADDRESS_MAX]u8 = undefined;
        const to = self.inAddr(&tb, r, rl.to);
        if (self.seenFind(rl.id, .event, to)) |sn| return self.answerStored(r, rl.id, .event, to, .{ .outcome = sn.outcome });
        var ob: [peeraddr.ADDRESS_MAX]u8 = undefined;
        const owner = self.inAddr(&ob, r, rl.owner);
        const local = if (peeraddr.Address.parse(owner)) |o| (if (o.host) |h| self.isSelfHost(h) else true) else |_| false;
        if (self.hub or local) {
            self.deliverEvent(owner, .{ .id = rl.id, .outcome = rl.outcome, .reason = rl.reason, .to = to, .to_alias = rl.to_alias, .queued_ms = rl.queued_ms, .kept = rl.kept }, now);
        } else self.warnf("peer event {s} for {s}, not a peer here, dropped", .{ rl.id, owner });
        self.answerStored(r, rl.id, .event, to, .{ .outcome = .delivered });
    }

    fn takeStored(self: *Store, r: *Route, rl: Relay, now: i64) void {
        const ans: Answer = .{ .outcome = rl.outcome, .reason = rl.reason, .to_state = rl.to_state, .to_polls = rl.to_polls, .to_no_mcp = rl.to_no_mcp };
        var tb: [peeraddr.ADDRESS_MAX]u8 = undefined;
        // A far broker that predates (id, to) keys names no recipient.
        const to: ?[]const u8 = if (rl.to.len > 0) self.inAddr(&tb, r, rl.to) else null;
        // The far answer settles what a resend is told; a refusal is
        // forgotten, so a resend of it is a real retry.
        if (rl.of == .message) self.sentSettle(rl.id, to, rl.outcome, rl.reason);
        if (rl.of == .message and rl.outcome == .refused) self.farRefused(r, rl.id, to, now);
        const i = r.box.findTo(rl.id, rl.of, to) orelse {
            // A duplicate answer, or one for an item that expired meanwhile.
            if (rl.of == .message) if (self.takePending(rl.id, to)) |p| self.answer(p, ans);
            return;
        };
        const s = r.box.items.orderedRemove(i);
        defer freeStored(self.allocator, s);
        self.compact(r.box);
        switch (rl.of) {
            .event => {},
            .message => if (self.takePending(rl.id, s.item.to)) |p| {
                self.answer(p, ans);
            } else if (rl.outcome == .refused) {
                // The sender was told `queued` already: the refusal is news.
                self.notifySender(&s.item, .{ .id = s.item.id, .outcome = .refused, .reason = rl.reason, .to = s.item.to, .queued_ms = now - s.item.sent_ms }, now);
            },
        }
    }

    fn sendPresence(self: *Store, r: *Route, now: i64) error{OutOfMemory}!void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var peers: std.ArrayList(PeerInfo) = .empty;
        try self.listLocal(a, &peers, now);
        var hosts: std.ArrayList(HostInfo) = .empty;
        if (self.hub) for (self.routes.items) |o| {
            if (o == r) continue;
            var hi = o.info(now);
            hi.host = o.name;
            hi.last_seen_ms = RelayAge.seenAgo(now, o.last_seen_ms);
            // A schedule is this host's own: only the reason travels.
            hi.retry_in_ms = 0;
            hi.direction = null;
            try hosts.append(a, hi);
            for (o.peers) |p| {
                var e = p;
                e.link = linkOf(o, null);
                e.link_why = hi.why;
                try peers.append(a, e);
            }
        };
        for (peers.items) |*p| {
            var b: [peeraddr.ADDRESS_MAX]u8 = undefined;
            p.address = try a.dupe(u8, self.outAddr(&b, r, p.address));
            p.last_seen_ms = RelayAge.seenAgo(now, p.last_seen_ms);
            p.note_ms = RelayAge.seenAgo(now, p.note_ms);
        }
        const grants = try a.alloc(Grant, r.grants.items.len);
        for (r.grants.items, grants) |g, *o| {
            var b: [peeraddr.ADDRESS_MAX]u8 = undefined;
            o.* = .{ .address = try a.dupe(u8, self.outAddr(&b, r, g.address)), .alias = g.alias };
        }
        _ = self.emit.call(r.conn, .{ .relay = .{ .kind = .presence, .peers = peers.items, .hosts = hosts.items, .grants = grants } });
    }

    /// Relay one outbound item on `r`'s live link.
    fn relayItem(self: *Store, r: *Route, s: *Stored, now: i64) bool {
        const it = &s.item;
        var fb: [peeraddr.ADDRESS_MAX]u8 = undefined;
        var tb: [peeraddr.ADDRESS_MAX]u8 = undefined;
        const rl: Relay = switch (it.kind) {
            .message => .{
                .kind = .mail,
                .id = it.id,
                .from = .{ .address = self.outAddr(&fb, r, it.from.address), .host = it.from.host, .cwd = it.from.cwd, .app = it.from.app, .pid = it.from.pid, .alias = it.from.alias },
                .to = self.outAddr(&tb, r, it.to),
                .age_ms = RelayAge.of(now, it.sent_ms),
                .text = it.text,
                .reply_to = it.reply_to,
                .quiet = it.quiet,
            },
            .event => .{
                .kind = .event,
                .id = it.id,
                .owner = self.outAddr(&fb, r, it.owner),
                .to = self.outAddr(&tb, r, it.to),
                .outcome = it.outcome,
                .reason = it.reason,
                .queued_ms = it.queued_ms,
                .to_alias = it.to_alias,
                .kept = it.kept,
            },
        };
        if (!self.emit.call(r.conn, .{ .relay = rl })) return false;
        s.delivered_to = r.conn;
        return true;
    }

    /// Tell link `r` that item `id` for `to` (as this side names it) was
    /// taken here (or refused), and remember the answer for a redelivery.
    /// A far broker that predates slow mail is answered in older words.
    fn answerStored(self: *Store, r: *Route, id: []const u8, of: Item.Kind, to: []const u8, ans: Answer) void {
        self.seenAdd(id, of, to, ans);
        if (r.conn == 0) return;
        var tb: [peeraddr.ADDRESS_MAX]u8 = undefined;
        _ = self.emit.call(r.conn, .{ .relay = .{
            .kind = .stored,
            .id = id,
            .of = of,
            .to = self.outAddr(&tb, r, to),
            .outcome = if (r.far_slow) ans.outcome else ans.outcome.compat(),
            .reason = if (r.far_slow) ans.reason else if (ans.reason) |why| why.compat() else null,
            .to_state = ans.to_state,
            .to_polls = ans.to_polls,
            .to_no_mcp = ans.to_no_mcp,
        } });
    }

    fn answer(self: *Store, p: Pending, ans: Answer) void {
        switch (p.waiter) {
            .client => |w| _ = self.emit.call(w.conn, .{ .reply = self.replyFor(w.conn, .{ .req = w.req, .id = p.id(), .outcome = ans.outcome, .reason = ans.reason, .to_state = ans.to_state, .to_polls = ans.to_polls, .to_no_mcp = ans.to_no_mcp }) }),
            .link => |lc| if (self.routeByConn(lc)) |o| self.answerStored(o, p.id(), .message, p.to(), ans),
            .multi => |w| self.answerMulti(w.serial, w.index, ans),
            .none => {},
        }
    }

    /// One recipient of a `to_list` send was answered; the last answer
    /// sends the whole reply.
    fn answerMulti(self: *Store, serial: u32, index: u32, ans: Answer) void {
        const mi = for (self.multis.items, 0..) |m, k| {
            if (m.serial == serial) break k;
        } else return;
        const m = self.multis.items[mi];
        if (index >= m.results.len) return;
        const r = &m.results[index];
        // Still the `queued` it was deferred with: a second answer is ignored.
        if (r.outcome != .queued or r.reason != null) return;
        r.outcome = ans.outcome;
        r.reason = ans.reason;
        r.to_state = ans.to_state;
        r.to_polls = ans.to_polls;
        r.to_no_mcp = ans.to_no_mcp;
        m.outstanding -|= 1;
        if (m.outstanding > 0) return;
        _ = self.multis.orderedRemove(mi);
        defer freeMulti(self.allocator, m);
        _ = self.emit.call(m.conn, .{ .reply = self.replyFor(m.conn, SendReply.list(m.req, m.id_buf[0..m.id_len], m.results)) });
    }

    fn addPending(self: *Store, id: []const u8, to: []const u8, waiter: Waiter, route_conn: u32, now: i64) error{OutOfMemory}!void {
        var p = Pending{ .waiter = waiter, .route_conn = route_conn, .deadline_ms = now + PENDING_MS };
        const n = @min(id.len, ID_LEN);
        @memcpy(p.id_buf[0..n], id[0..n]);
        p.id_len = @intCast(n);
        const tn = @min(to.len, p.to_buf.len);
        @memcpy(p.to_buf[0..tn], to[0..tn]);
        p.to_len = @intCast(tn);
        try self.pending.append(self.allocator, p);
    }

    fn pendingIndex(self: *const Store, id: []const u8, to: ?[]const u8) ?usize {
        for (self.pending.items, 0..) |*p, i| if (p.matches(id, to)) return i;
        return null;
    }

    fn takePending(self: *Store, id: []const u8, to: ?[]const u8) ?Pending {
        const i = self.pendingIndex(id, to) orelse return null;
        return self.pending.orderedRemove(i);
    }

    const PendingDue = union(enum) {
        /// Waiting on this link, which dropped.
        route_conn: u32,
        /// Past the deadline at this wall time.
        overdue: i64,
    };

    /// Answer the matching waits `queued` / `host_unreachable`; their items
    /// stay in the outbound mailbox for the next link.
    fn answerPending(self: *Store, due: PendingDue) void {
        var i: usize = 0;
        while (i < self.pending.items.len) {
            const p = self.pending.items[i];
            const hit = switch (due) {
                .route_conn => |rc| p.route_conn == rc,
                .overdue => |now| now >= p.deadline_ms,
            };
            if (!hit) {
                i += 1;
                continue;
            }
            _ = self.pending.orderedRemove(i);
            self.sentSettle(p.id(), p.to(), .queued, .host_unreachable);
            self.answer(p, .{ .outcome = .queued, .reason = .host_unreachable });
        }
    }

    /// Remember a local send for `DUP_WINDOW_MS`; a refusal is not
    /// remembered, so a retry after it goes out.
    fn sentAdd(self: *Store, key: u64, to_key: u64, res: SendResult, now: i64) void {
        if (res.outcome == .refused or res.id.len == 0) return;
        var e = Sent{ .key = key, .to_key = to_key, .at_ms = now, .outcome = res.outcome, .reason = res.reason };
        const n = @min(res.id.len, ID_LEN);
        @memcpy(e.id_buf[0..n], res.id[0..n]);
        e.id_len = @intCast(n);
        if (self.sent_len < DUP_RING) {
            self.sent[self.sent_len] = e;
            self.sent_len += 1;
        } else {
            self.sent[self.sent_head] = e;
            self.sent_head = (self.sent_head + 1) % DUP_RING;
        }
    }

    fn sentFind(self: *const Store, key: u64, now: i64) ?*const Sent {
        for (self.sent[0..self.sent_len]) |*e| {
            if (e.live and e.key == key and now - e.at_ms < DUP_WINDOW_MS) return e;
        }
        return null;
    }

    /// Settle send `id` to `to` (null: to anyone, from a far broker that
    /// names no recipient) with its far answer; a refusal forgets it.
    fn sentSettle(self: *Store, id: []const u8, to: ?[]const u8, outcome: PeerOutcome, reason: ?RefuseReason) void {
        const key: ?u64 = if (to) |x| toKey(x) else null;
        for (self.sent[0..self.sent_len]) |*e| {
            if (!std.mem.eql(u8, e.id(), id)) continue;
            if (key) |k| if (e.to_key != k) continue;
            if (outcome == .refused) e.live = false;
            e.outcome = outcome;
            e.reason = reason;
        }
    }

    fn seenAdd(self: *Store, id: []const u8, kind: Item.Kind, to: []const u8, ans: Answer) void {
        var e = Seen{ .kind = kind, .to_key = toKey(to), .outcome = ans.outcome, .reason = ans.reason };
        const n = @min(id.len, ID_LEN);
        @memcpy(e.id_buf[0..n], id[0..n]);
        e.id_len = @intCast(n);
        if (self.seen_len < SEEN_RING) {
            self.seen[self.seen_len] = e;
            self.seen_len += 1;
        } else {
            self.seen[self.seen_head] = e;
            self.seen_head = (self.seen_head + 1) % SEEN_RING;
        }
    }

    fn seenFind(self: *const Store, id: []const u8, kind: Item.Kind, to: []const u8) ?Seen {
        const key = toKey(to);
        for (self.seen[0..self.seen_len]) |e| {
            if (e.kind == kind and e.to_key == key and std.mem.eql(u8, e.id_buf[0..e.id_len], id)) return e;
        }
        return null;
    }

    /// An address as the far side of `r` reads it (only a hub rewrites).
    fn outAddr(self: *const Store, buf: []u8, r: *const Route, addr: []const u8) []const u8 {
        if (!self.hub) return addr;
        return peeraddr.localize(buf, self.host, r.name, addr) catch addr;
    }

    /// An address from the far side of `r` as this side names it.
    fn inAddr(self: *const Store, buf: []u8, r: *const Route, addr: []const u8) []const u8 {
        if (!self.hub) return addr;
        return peeraddr.qualify(buf, r.name, addr) catch addr;
    }

    fn isSelfHost(self: *const Store, host: []const u8) bool {
        if (self.hub) return std.mem.eql(u8, host, self.host);
        return self.as_name.len > 0 and std.mem.eql(u8, host, self.as_name);
    }

    /// The route mail for `host` takes: its domain's on a hub, the uplink
    /// on a member.
    fn routeTo(self: *const Store, host: []const u8) ?*Route {
        return if (self.hub) self.routeNamed(host) else self.uplink();
    }

    fn routeNamed(self: *const Store, name: []const u8) ?*Route {
        for (self.routes.items) |r| if (!r.isUplink() and std.mem.eql(u8, r.name, name)) return r;
        return null;
    }

    fn uplink(self: *const Store) ?*Route {
        for (self.routes.items) |r| if (r.isUplink()) return r;
        return null;
    }

    fn routeByConn(self: *const Store, conn: u32) ?*Route {
        if (conn == 0) return null;
        for (self.routes.items) |r| if (r.conn == conn) return r;
        return null;
    }

    fn ensureUplink(self: *Store) error{OutOfMemory}!*Route {
        if (self.uplink()) |r| return r;
        return self.addRoute("");
    }

    fn addRoute(self: *Store, name: []const u8) error{OutOfMemory}!*Route {
        var key_buf: [ROUTE_PREFIX.len + peeraddr.HOST_MAX]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, ROUTE_PREFIX ++ "{s}", .{name}) catch return error.OutOfMemory;
        const box = try self.ensureBox(key, true);
        const r = try self.allocator.create(Route);
        errdefer self.allocator.destroy(r);
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        r.* = .{ .name = owned, .host = try self.allocator.dupe(u8, name), .box = box, .arena = .init(self.allocator) };
        errdefer self.allocator.free(r.host);
        try self.routes.append(self.allocator, r);
        return r;
    }

    fn freeRoute(self: *Store, r: *Route) void {
        r.arena.deinit();
        for (r.grants.items) |g| freeGrant(self.allocator, g);
        r.grants.deinit(self.allocator);
        self.allocator.free(r.name);
        self.allocator.free(r.why_detail);
        self.allocator.free(r.host);
        self.allocator.destroy(r);
    }

    // ------------------------------------------------------ retraction

    pub const RetractStep = union(enum) {
        reply: RetractReply,
        /// Somebody else is asked: the answer comes as `Out.retract_reply`.
        later,
    };

    /// Take message `req.id` back for every recipient, or list what still
    /// waits when it names none. A registered `conn` reaches what its own
    /// address sent, any other what `as` sent (null: every message sent from
    /// this computer). Strings borrow the store or `arena`.
    pub fn retract(self: *Store, arena: std.mem.Allocator, conn: u32, as: ?[]const u8, req: RetractReq, now: i64) error{OutOfMemory}!RetractStep {
        const own: ?[]const u8 = if (self.peerOf(conn)) |p| p.address else as;
        const of: []const u8 = if (own) |a| (if (self.aliasOf(a).len > 0) self.aliasOf(a) else a) else "";
        if (req.id.len == 0) return .{ .reply = .{ .req = req.req, .waiting = try self.waitingOf(arena, own, now), .of = of } };
        // Nothing below adds to the ledger or prunes it, so these stay.
        var mine: std.ArrayList(*Entry) = .empty;
        for (0..self.ledger.len()) |i| {
            const e = self.ledger.at(i);
            if (!std.mem.eql(u8, e.id, req.id) or !e.local()) continue;
            if (own) |a| if (!std.mem.eql(u8, e.from, a)) continue;
            try mine.append(arena, e);
        }
        if (mine.items.len == 0) {
            const none = try arena.dupe(RetractResult, &.{.{ .outcome = .unknown_id }});
            return .{ .reply = .{ .req = req.req, .id = req.id, .results = none, .of = of } };
        }
        const r = try self.asks.newRequest(self.allocator, conn);
        errdefer self.asks.dropRequest(self.allocator, r);
        const a = r.arena.allocator();
        r.results = try a.alloc(RetractResult, mine.items.len);
        r.reply = .{ .req = req.req, .id = try a.dupe(u8, req.id), .results = r.results, .of = try a.dupe(u8, of) };
        for (mine.items, r.results) |e, *o| o.* = .{ .to = try a.dupe(u8, e.to), .to_alias = try a.dupe(u8, self.aliasAnywhere(e.to)) };
        r.open = mine.items.len;
        const known = try arena.alloc(bool, mine.items.len);
        for (mine.items, known, 0..) |e, *k, i| k.* = try self.takeBack(e, .{ .request = .{ .serial = r.serial, .index = @intCast(i) } }, now);
        // After all of them: the first answer waits for the disk, for all.
        for (mine.items, known, r.results) |e, k, *o| if (k) {
            fillResult(o, self.fateOf(e, now));
            r.open -= 1;
        };
        if (r.open > 0) return .later;
        defer self.asks.dropRequest(self.allocator, r);
        const results = try arena.dupe(RetractResult, r.results);
        for (results) |*o| {
            o.to = try arena.dupe(u8, o.to);
            o.to_alias = try arena.dupe(u8, o.to_alias);
        }
        return .{ .reply = .{ .req = req.req, .id = req.id, .results = results, .of = of } };
    }

    /// What `own` (null: any session of this computer) sent that did not end
    /// yet, newest first.
    fn waitingOf(self: *Store, arena: std.mem.Allocator, own: ?[]const u8, now: i64) error{OutOfMemory}![]const RetractWaiting {
        var out: std.ArrayList(RetractWaiting) = .empty;
        var i = self.ledger.len();
        while (i > 0) {
            i -= 1;
            const e = self.ledger.at(i);
            if (!e.local() or e.state.ended()) continue;
            if (own) |a| if (!std.mem.eql(u8, e.from, a)) continue;
            const unseen_here = self.unseen(e, now);
            if (e.state.ended()) continue;
            const here = self.waitsHere(e);
            const at: peerretract.WaitsAt = if (e.state == .outbound) blk: {
                if (here and unseen_here) break :blk .outbox;
                // What an older daemon took cannot be taken back, nor does it
                // ever say that it was read.
                if (!here) if (self.routeOf(e.to)) |r| if (r.conn != 0 and !r.far_retracts) continue;
                break :blk .away;
            } else blk: {
                const held = if (e.had == .one) !unseen_here else e.had == .unclear and self.livePeer(e.to) != null;
                // Nobody is known to have it any more.
                if (!here and !held) continue;
                break :blk if (held) .server else .mailbox;
            };
            try out.append(arena, .{ .id = e.id, .from = e.from, .from_alias = self.aliasOf(e.from), .to = e.to, .to_alias = self.aliasAnywhere(e.to), .sent_ms = e.sent_ms, .words = e.words, .at = at, .wanted = e.wanted() });
        }
        return out.items;
    }

    /// The session a process runs in, by the nearest of its `ancestry` that
    /// started a peer's server; null = in none.
    pub fn sessionOf(self: *const Store, ancestry: []const c.pid_t) ?[]const u8 {
        for (ancestry) |pid| {
            if (pid <= 1) continue;
            for (self.peers.items) |p| if (p.client_pid == pid) return p.address;
            for (self.boxes.items) |b| if (b.client_pid == pid and !b.isRoute() and self.livePeer(b.address) == null) return b.address;
        }
        return null;
    }

    /// The sender of `e` wants it back, for `asker`. From now on no mailbox
    /// here has it, whatever the answer is.
    /// @return whether that is known now (`fateOf`), false = `asker` gets it later.
    fn takeBack(self: *Store, e: *Entry, asker: peerretract.Asker, now: i64) error{OutOfMemory}!bool {
        const first = !e.back();
        // Said to be over by another computer, which may have taken it again.
        if (first and e.state == .gone and !isLocal(e.to)) self.noted(e, try self.ledger.move(e, e.to, .outbound));
        self.ledger.want(e, now);
        self.forget(e);
        const conn = self.settle(e, true, now);
        if (first) self.noted(e, self.ledger.write(e));
        if (conn == null or e.state.ended()) return true;
        const wait = if (e.state == .waiting) peerretract.SERVER_MS else if (asker == .link) peerretract.RELAY_MS else peerretract.LINK_MS;
        try self.asks.add(self.allocator, e.id, e.asked, asker, conn.?, now + wait);
        return false;
    }

    /// Do what is possible now for `e`, which its sender wants back: it ends,
    /// or whoever has it is asked, once per connection unless `again`.
    /// @return the connection the answer comes from, 0 = its server may be
    /// back soon; null = it ended, or nobody can be asked.
    fn settle(self: *Store, e: *Entry, again: bool, now: i64) ?u32 {
        if (self.unseen(e, now)) {
            self.end(e, .gone, now, now);
            return null;
        }
        switch (e.state) {
            .read, .gone => return null,
            .waiting => {
                const p = self.serverOf(e) orelse return if (e.had == .one) 0 else null;
                if (!p.recalls) return null;
                return self.ask(e, p.conn, again, .{ .recall = .{ .id = e.id } });
            },
            .outbound => {
                const r = self.routeOf(e.to) orelse return null;
                if (r.conn == 0 or !r.far_retracts) return null;
                var tb: [peeraddr.ADDRESS_MAX]u8 = undefined;
                return self.ask(e, r.conn, again, .{ .relay = .{ .kind = .retract, .id = e.id, .to = self.outAddr(&tb, r, e.to) } });
            },
        }
    }

    fn ask(self: *Store, e: *Entry, conn: u32, again: bool, out: Out) ?u32 {
        if (!again and peerledger.Ledger.asking(e) == conn) return conn;
        if (!self.emit.call(conn, out)) return null;
        peerledger.Ledger.noteAsking(e, conn);
        return conn;
    }

    /// Carry out what was wanted back while nobody could be asked: whoever
    /// had it ended without showing it, or is here again.
    fn settleWanted(self: *Store, now: i64) void {
        if (self.ledger.backs == 0) return;
        for (0..self.ledger.len()) |i| {
            const e = self.ledger.at(i);
            if (e.wanted()) _ = self.settle(e, false, now);
        }
    }

    /// Nobody can show `e` any more, nor has: it never left its mailbox here,
    /// or the only server that had it ended and noted nowhere that it did.
    fn unseen(self: *Store, e: *Entry, now: i64) bool {
        if (e.state.ended()) return false;
        switch (e.had) {
            .nobody => return true,
            .unclear => return false,
            .one => {},
        }
        // In this order: what has ended notes nothing any more.
        if (e.state != .waiting or self.alive(e.holder())) return false;
        self.takeShown(e.to, now);
        return !e.state.ended() and !self.noteLeft(e.to);
    }

    /// `e` ended as `state` at wall ms `at`: the one place where one does.
    /// Whoever asked is told, and so is the computer it came from.
    fn end(self: *Store, e: *Entry, state: peerledger.State, at: i64, now: i64) void {
        if (e.state == .read or e.state == state) return;
        self.noted(e, self.ledger.end(e, state, at));
        self.answerAsks(e, null, now);
    }

    fn noted(self: *Store, e: *const Entry, on_disk: bool) void {
        if (!on_disk) self.warnf("peermail: cannot write {s}; what becomes of {s} is kept in memory only", .{ self.ledger.path, e.id });
    }

    /// What `e` is answered with. `retracted` needs the disk: a daemon that
    /// starts again would hand the message out otherwise.
    fn fateOf(self: *Store, e: *const Entry, now: i64) RetractResult {
        return switch (e.state) {
            .read => .{ .outcome = .already_read, .ago_ms = if (e.at_ms > 0) @max(0, now - e.at_ms) else -1 },
            .gone => if (e.had == .unclear) .{ .reason = .no_record } else if (self.ledger.saved()) .{ .outcome = .retracted } else .{ .reason = .not_saved },
            .waiting, .outbound => .{ .reason = self.whyNot(e), .kept = e.wanted() and self.ledger.saved() },
        };
    }

    /// Why nobody can say now what became of `e`.
    fn whyNot(self: *const Store, e: *const Entry) vocab.RetractReason {
        if (e.state == .outbound) {
            const r = self.routeOf(e.to) orelse return .no_record;
            return if (r.conn == 0) .link_down else if (!r.far_retracts) .older_daemon else .no_answer;
        }
        const p = self.serverOf(e) orelse return if (e.had == .one) .server_away else .no_record;
        return if (p.recalls) .no_answer else .older_server;
    }

    /// Note a message the moment it is taken, before it goes anywhere.
    fn record(self: *Store, it: *const Item, asked: []const u8, state: peerledger.State, had: peerledger.Had, p: Proc) void {
        self.tryRecord(it, asked, state, had, p) catch self.warnf("peermail: out of memory noting {s}", .{it.id});
    }

    fn tryRecord(self: *Store, it: *const Item, asked: []const u8, state: peerledger.State, had: peerledger.Had, p: Proc) error{OutOfMemory}!void {
        if (self.ledger.find(it.sentId(), it.to) orelse self.ledger.findAsked(it.sentId(), if (asked.len > 0) asked else it.to)) |e| {
            if (e.state == .read) return;
            const stays = !e.state.ended() and std.mem.eql(u8, e.to, it.to);
            // Taken again, or home from another computer: nobody can speak
            // for all who had it meanwhile.
            const sure = stays and e.had == .nobody;
            self.noted(e, self.ledger.hold(e, if (sure) had else .unclear, if (sure) p else .{}));
            if (!stays) self.noted(e, try self.ledger.move(e, it.to, state));
            return;
        }
        var wb: [peerledger.WORDS_MAX]u8 = undefined;
        // The words are for the list of what was sent from here.
        const words = if (std.mem.indexOfScalar(u8, it.from.address, '/') == null) peerledger.firstWords(&wb, it.text) else "";
        const entry: Entry = .{
            .id = it.sentId(),
            .from = it.from.address,
            .asked = if (asked.len > 0) asked else it.to,
            .to = it.to,
            .sent_ms = it.sent_ms,
            .words = words,
            .state = state,
            .had = had,
            .pid = p.pid,
            .start = p.start,
        };
        self.noted(&entry, try self.ledger.add(entry));
    }

    /// The server `p` is given message `it`: from now on it says whether that
    /// was shown, or nobody does when another one that runs has it too.
    fn give(self: *Store, p: *const Peer, it: *const Item) void {
        const e = self.entryOf(it) orelse return;
        if (e.state.ended() or (e.had == .one and p.proc.eql(e.holder()))) return;
        const free = e.had == .nobody or (e.had == .one and self.over(e));
        const sole = free and speaks(p);
        self.noted(e, self.ledger.hold(e, if (sole) .one else .unclear, if (sole) p.proc else .{}));
    }

    /// The server that had `e` ended, and what it noted was read before
    /// (`takeShown`).
    fn over(self: *const Store, e: *const Entry) bool {
        return !self.alive(e.holder()) and !self.noteLeft(e.to);
    }

    /// `e` goes on in the mailbox `to`. A server that still runs notes what it
    /// shows of the old one where nobody looks.
    fn rehome(self: *Store, e: *Entry, to: []const u8, state: peerledger.State) void {
        if (e.had == .one) {
            const same = if (self.livePeer(to)) |p| p.proc.eql(e.holder()) else false;
            if (!same) self.noted(e, self.ledger.hold(e, if (self.over(e)) .nobody else .unclear, .{}));
        }
        if (self.ledger.move(e, to, state)) |on_disk| self.noted(e, on_disk) else |_| self.warnf("peermail: out of memory noting that {s} moved to {s}", .{ e.id, to });
    }

    /// Message `it` leaves its mailbox unread. Whoever has it may still show
    /// it: it ends here only when nobody does.
    fn dropped(self: *Store, it: *const Item, now: i64) void {
        const e = self.entryOf(it) orelse return;
        if (self.unseen(e, now)) self.end(e, .gone, now, now);
    }

    fn entryOf(self: *const Store, it: *const Item) ?*Entry {
        return if (it.kind == .message) self.ledger.find(it.sentId(), it.to) else null;
    }

    /// Whether `e` is in its mailbox, a peer's or a link's.
    fn waitsHere(self: *const Store, e: *const Entry) bool {
        const box = (if (isLocal(e.to)) self.boxOf(e.to) else if (self.routeOf(e.to)) |r| r.box else null) orelse return false;
        return for (box.items.items) |s| {
            if (s.item.kind == .message and std.mem.eql(u8, s.item.sentId(), e.id) and std.mem.eql(u8, s.item.to, e.to)) break true;
        } else false;
    }

    fn isLocal(address: []const u8) bool {
        return std.mem.indexOfScalar(u8, address, '/') == null;
    }

    /// The link a recipient or sender of another computer is behind.
    fn routeOf(self: *const Store, address: []const u8) ?*Route {
        const a = peeraddr.Address.parse(address) catch return null;
        const h = a.host orelse return null;
        return self.routeTo(h);
    }

    /// The live server that has `e`, under whatever address it is known now.
    fn serverOf(self: *const Store, e: *const Entry) ?*Peer {
        const there = self.livePeer(e.to);
        if (there) |p| if (p.proc.eql(e.holder())) return p;
        for (self.peers.items) |p| if (holdsIt(p, e)) return p;
        return if (e.had == .one) null else there;
    }

    /// Process `p` runs, as far as the owner can tell.
    fn alive(self: *const Store, p: Proc) bool {
        if (self.procs) |x| return x.alive(x.ctx, p);
        for (self.peers.items) |q| if (q.proc.eql(p)) return true;
        return false;
    }

    /// The server on `conn` answered a `recall`.
    pub fn recalled(self: *Store, conn: u32, r: Recalled, now: i64) void {
        const p = self.peerOf(conn) orelse return;
        for (0..self.ledger.len()) |i| {
            const e = self.ledger.at(i);
            if (!e.back() or !std.mem.eql(u8, e.id, r.id)) continue;
            if (!std.mem.eql(u8, e.to, p.address) and !holdsIt(p, e)) continue;
            switch (r.outcome) {
                .retracted => if (e.had == .one and p.proc.eql(e.holder())) self.end(e, .gone, now, now) else self.giveUp(e, now),
                .already_read => self.end(e, .read, now - @max(0, r.ago_ms), now),
                // It never took it, or not that it knows.
                .unknown_id, .not_confirmed => self.giveUp(e, now),
            }
        }
    }

    /// Nobody will ever be able to say that `e` was not shown.
    fn giveUp(self: *Store, e: *Entry, now: i64) void {
        if (e.state.ended()) return;
        self.noted(e, self.ledger.hold(e, .unclear, .{}));
        self.end(e, .gone, now, now);
    }

    /// Link `r`'s far side wants a message back that came over this link.
    fn takeRetract(self: *Store, r: *Route, rl: Relay, now: i64) Error!void {
        var tb: [peeraddr.ADDRESS_MAX]u8 = undefined;
        const asked = self.inAddr(&tb, r, rl.to);
        const e = self.ledger.findAsked(rl.id, asked) orelse return self.sendFate(r, rl.id, asked, .{ .outcome = .unknown_id });
        // It speaks only for what it sent here.
        if (e.local() or self.routeOf(e.from) != r) return self.sendFate(r, rl.id, asked, .{ .outcome = .unknown_id });
        const before = e.state.ended();
        const known = try self.takeBack(e, .link, now);
        // One that ended just now is told by `end`.
        if (known and (before or !e.state.ended())) self.sendFate(r, rl.id, asked, self.fateOf(e, now));
    }

    /// Link `r`'s far side says what became of a message sent over it.
    fn takeFate(self: *Store, r: *Route, rl: Relay, now: i64) void {
        var tb: [peeraddr.ADDRESS_MAX]u8 = undefined;
        const e = self.ledger.find(rl.id, self.inAddr(&tb, r, rl.to)) orelse return;
        if (self.routeOf(e.to) != r) return;
        switch (rl.fate orelse return) {
            .already_read => self.end(e, .read, now - @max(0, rl.age_ms), now),
            .retracted => if (e.had == .one) self.end(e, .gone, now, now) else if (e.back()) self.giveUp(e, now),
            // Refused there, or taken by a daemon that kept no record yet.
            .unknown_id => if (e.back()) self.giveUp(e, now),
            .not_confirmed => if (e.back() and rl.fate_why == .no_record) self.giveUp(e, now) else self.answerAsks(e, .{ .reason = rl.fate_why orelse .no_answer, .kept = e.wanted() }, now),
        }
    }

    /// The far side of `r` refused message `id` (for `to`; null: an older one
    /// names nobody).
    fn farRefused(self: *Store, r: *const Route, id: []const u8, to: ?[]const u8, now: i64) void {
        const e = (if (to) |x| self.ledger.find(id, x) else for (0..self.ledger.len()) |i| {
            const x = self.ledger.at(i);
            if (x.state == .outbound and std.mem.eql(u8, x.id, id) and self.routeOf(x.to) == r) break x;
        } else null) orelse return;
        if (e.state == .outbound and e.had == .one) self.end(e, .gone, now, now);
    }

    fn sendFate(self: *Store, r: *const Route, id: []const u8, asked: []const u8, res: RetractResult) void {
        if (r.conn == 0 or !r.far_retracts) return;
        var tb: [peeraddr.ADDRESS_MAX]u8 = undefined;
        _ = self.emit.call(r.conn, .{ .relay = .{ .kind = .fate, .id = id, .to = self.outAddr(&tb, r, asked), .fate = res.outcome, .fate_why = res.reason, .age_ms = res.ago_ms } });
    }

    /// Answer everybody who asked about `e`; one that ended is told to the
    /// computer it came from, asked or not.
    /// @param res null = what `fateOf` says.
    fn answerAsks(self: *Store, e: *const Entry, res: ?RetractResult, now: i64) void {
        var over_link = e.state.ended();
        var i: usize = 0;
        while (i < self.asks.list.items.len) {
            const k = &self.asks.list.items[i];
            if (!e.is(k.id(), k.asked())) {
                i += 1;
                continue;
            }
            const asker = self.asks.list.orderedRemove(i).asker;
            switch (asker) {
                .link => over_link = true,
                .request => |q| self.answerRequest(q.serial, q.index, res orelse self.fateOf(e, now)),
            }
        }
        if (over_link and !e.local()) if (self.routeOf(e.from)) |r| self.sendFate(r, e.id, e.asked, res orelse self.fateOf(e, now));
    }

    fn answerRequest(self: *Store, serial: u32, index: u32, res: RetractResult) void {
        const r = self.asks.request(serial) orelse return;
        fillResult(&r.results[index], res);
        r.open -|= 1;
        if (r.open > 0) return;
        _ = self.emit.call(r.conn, .{ .retract_reply = r.reply });
        self.asks.dropRequest(self.allocator, r);
    }

    /// Answer the asks over connection `lost`, or those due by now, with what
    /// is known.
    fn answerDue(self: *Store, lost: ?u32, now: i64) void {
        var i: usize = 0;
        while (i < self.asks.list.items.len) {
            const k = &self.asks.list.items[i];
            const hit = if (lost) |conn| k.conn == conn else now >= k.deadline_ms;
            if (!hit) {
                i += 1;
                continue;
            }
            // Its entry is there: `prune` forgets no message that young.
            const e = self.ledger.findAsked(k.id(), k.asked()) orelse {
                _ = self.asks.list.orderedRemove(i);
                continue;
            };
            self.answerAsks(e, null, now);
        }
    }

    /// `e` was asked back: it leaves every mailbox here, and the same text may
    /// go out again at once. Its sender is not told any more that nobody read
    /// it, nor its recipient that it missed it.
    fn forget(self: *Store, e: *const Entry) void {
        self.takeOut(e.id);
        if (self.boxOf(e.to)) |b| _ = b.dropExpired(&.{e.id});
        if (!e.local()) return;
        for (self.sent[0..self.sent_len]) |*x| if (std.mem.eql(u8, x.id(), e.id)) {
            x.live = false;
        };
        const box = self.boxOf(e.from) orelse return;
        var changed = false;
        var i: usize = 0;
        while (i < box.items.items.len) {
            const it = &box.items.items[i].item;
            if (it.kind != .event or !std.mem.eql(u8, it.id, e.id) or !(std.mem.eql(u8, it.to, e.to) or std.mem.eql(u8, it.to, e.asked))) {
                i += 1;
                continue;
            }
            freeStored(self.allocator, box.items.orderedRemove(i));
            changed = true;
        }
        if (changed) self.compact(box);
    }

    fn takeOut(self: *Store, id: []const u8) void {
        for (self.boxes.items) |box| {
            const before = box.items.items.len;
            var i: usize = 0;
            while (i < box.items.items.len) {
                const it = &box.items.items[i].item;
                if (it.kind == .message and std.mem.eql(u8, it.sentId(), id)) freeStored(self.allocator, box.items.orderedRemove(i)) else i += 1;
            }
            if (box.items.items.len == before) continue;
            // `Ledger.isBack` keeps the message out whatever a power cut
            // leaves of the file: one with nothing else in it needs no sync.
            if (box.items.items.len > 0 or !self.truncateFile(box)) self.compact(box);
        }
    }

    fn truncateFile(self: *Store, box: *const Box) bool {
        var pbuf: [4096]u8 = undefined;
        var z: [4096]u8 = undefined;
        const path = self.filePath(&pbuf, box.address) orelse return false;
        return c.truncate(pathz.pathZ(&z, path) catch return false, 0) == 0;
    }

    /// Take what the server at `address` noted that it showed while it had no
    /// daemon to tell (`SelfInfo.shown_file`): `<id> <wall ms>` lines.
    /// One that cannot be read stays (`noteLeft`).
    fn takeShown(self: *Store, address: []const u8, now: i64) void {
        var pbuf: [4096]u8 = undefined;
        const path = self.shownPath(&pbuf, address) orelse return;
        var tbuf: [4096]u8 = undefined;
        const taken = std.fmt.bufPrint(&tbuf, "{s}~", .{path}) catch return;
        // First one that a daemon died over. The newer one is moved aside to
        // be read: its server may write the next meanwhile.
        self.readShown(address, taken, now);
        if (exists(taken)) return;
        var z: [4096]u8 = undefined;
        var tz: [4096]u8 = undefined;
        if (c.rename(pathz.pathZ(&z, path) catch return, pathz.pathZ(&tz, taken) catch return) == 0) self.readShown(address, taken, now);
    }

    /// Whether a server noted at `address` what nobody could read yet.
    fn noteLeft(self: *const Store, address: []const u8) bool {
        var pbuf: [4096]u8 = undefined;
        const path = self.shownPath(&pbuf, address) orelse return false;
        var tbuf: [4096]u8 = undefined;
        return exists(path) or exists(std.fmt.bufPrint(&tbuf, "{s}~", .{path}) catch return true);
    }

    fn exists(path: []const u8) bool {
        var z: [4096]u8 = undefined;
        return c.access(pathz.pathZ(&z, path) catch return true, c.F_OK) == 0;
    }

    fn readShown(self: *Store, address: []const u8, taken: []const u8, now: i64) void {
        const bytes = readfile.cappedAlloc(self.allocator, taken, 1 << 20) catch |e| {
            if (exists(taken)) self.warnf("peermail: cannot read {s}: {s}", .{ taken, @errorName(e) });
            return;
        };
        defer self.unlinkPath(taken);
        defer self.allocator.free(bytes);
        var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            const id = words.next() orelse continue;
            if (!validId(id)) continue;
            const at = std.fmt.parseInt(i64, words.next() orelse "", 10) catch now;
            self.noteRead(address, null, id, @min(at, now), now);
        }
    }

    /// Bring what was just loaded together: what was asked back goes, and what
    /// the ledger does not know, or thinks is over, was taken by a daemon that
    /// could not note it.
    fn matchLedger(self: *Store) void {
        for (0..self.ledger.len()) |i| if (self.ledger.at(i).back()) self.takeOut(self.ledger.at(i).id);
        for (self.boxes.items) |box| for (box.items.items) |s| {
            if (s.item.kind != .message) continue;
            if (self.entryOf(&s.item)) |e| if (e.state != .gone) continue;
            self.record(&s.item, "", if (box.isRoute()) .outbound else .waiting, .unclear, .{});
        };
    }

    /// A message that did not end, but is in no mailbox that was just loaded:
    /// an older daemon ran here meanwhile and noted nothing of what it did.
    fn doubtMissing(self: *Store) void {
        for (0..self.ledger.len()) |i| {
            const e = self.ledger.at(i);
            if (e.state.ended() or e.back() or self.waitsHere(e)) continue;
            const on_disk = switch (e.state) {
                .waiting => self.ledger.hold(e, .unclear, e.holder()),
                // The far broker knows, if it took it.
                .outbound => e.had != .nobody or self.ledger.hold(e, .one, .{}),
                .read, .gone => unreachable,
            };
            self.noted(e, on_disk);
        }
    }

    // ------------------------------------------------------ persistence

    /// Load every durable mailbox under `dir` at wall ms `now`. A file that
    /// cannot be read or a line that does not parse costs that file or
    /// line, never the start: a warning is emitted and the rest loads.
    pub fn load(self: *Store, now: i64) void {
        self.loaded_ms = now;
        const dir = self.dir orelse return;
        var z: [4096]u8 = undefined;
        const dz = pathz.pathZ(&z, dir) catch return;
        const d = c.opendir(dz) orelse return;
        defer _ = c.closedir(d);
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        var noted_by: std.ArrayList([]const u8) = .empty;
        while (c.readdir(d)) |de| {
            const fname = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
            if (std.mem.cutSuffix(u8, std.mem.trimEnd(u8, fname, "~"), SHOWN_EXT)) |address| {
                const name = arena.allocator().dupe(u8, address) catch continue;
                noted_by.append(arena.allocator(), name) catch {};
                continue;
            }
            if (!std.mem.endsWith(u8, fname, FILE_EXT)) continue;
            const address = fname[0 .. fname.len - FILE_EXT.len];
            if (std.mem.startsWith(u8, address, ROUTE_PREFIX)) {
                const name = address[ROUTE_PREFIX.len..];
                if (name.len > 0) peeraddr.validHost(name) catch {
                    self.warnf("peermail: ignoring {s}: not a route mailbox", .{fname});
                    continue;
                };
                self.loadFile(address);
                // A member stays one across restarts: its uplink mailbox
                // is the record that a hub said hello.
                if (name.len == 0 and !self.hub) _ = self.ensureUplink() catch self.warnf("peermail: out of memory loading {s}", .{fname});
                continue;
            }
            peeraddr.validName(address) catch {
                self.warnf("peermail: ignoring {s}: not a peer address", .{fname});
                continue;
            };
            self.loadFile(address);
        }
        self.migrateLegacy();
        // One from before the time was kept: its week starts now, once.
        for (self.boxes.items) |b| if (b.durable and !b.isRoute() and b.last_seen_ms == 0) {
            b.last_seen_ms = now;
            self.writeMeta(b);
        };
        const lost = self.ledger.load();
        if (lost > 0) self.warnf("peermail: {s}: {d} unreadable line(s) skipped", .{ self.ledger.path, lost });
        self.matchLedger();
        for (noted_by.items) |address| self.takeShown(address, now);
        self.doubtMissing();
        self.ledger.prune(now);
        self.pruned_ms = now;
    }

    fn shownPath(self: *const Store, buf: []u8, address: []const u8) ?[]const u8 {
        const dir = self.dir orelse return null;
        return std.fmt.bufPrint(buf, "{s}/{s}" ++ SHOWN_EXT, .{ dir, address }) catch null;
    }

    fn metaPath(self: *Store, buf: []u8, address: []const u8) ?[]const u8 {
        const dir = self.dir orelse return null;
        return std.fmt.bufPrint(buf, "{s}/{s}" ++ META_EXT, .{ dir, address }) catch null;
    }

    /// Persist a durable address's `AddressMeta`; nothing to keep removes the file.
    fn writeMeta(self: *Store, box: *Box) void {
        if (!box.durable or self.dir == null) return;
        var pbuf: [4096]u8 = undefined;
        const path = self.metaPath(&pbuf, box.address) orelse return;
        if (box.subject.len == 0 and box.alias.len == 0 and box.former.items.len == 0 and box.last_seen_ms == 0) return self.unlinkPath(path);
        pathz.makeDirs(self.dir.?, 0o700) catch return self.warnf("peermail: cannot create {s}; the subject and alias of {s} are kept in memory only", .{ self.dir.?, box.address });
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        std.json.Stringify.value(AddressMeta{ .subject = box.subject, .alias = box.alias, .alias_from = if (box.alias_from == .unknown) "" else @tagName(box.alias_from), .alias_of = box.alias_of, .former = box.former.items, .alias_from_dir = box.alias_from == .dir, .last_seen_ms = box.last_seen_ms }, .{}, &aw.writer) catch return self.warnf("peermail: out of memory writing {s}", .{path});
        atomicwrite.writeFileExact(path, aw.written(), 0o600) catch |e| self.warnf("peermail: cannot write {s} ({s})", .{ path, @errorName(e) });
    }

    /// Read a durable address's `AddressMeta`; a missing file is none, and
    /// an unreadable one or a subject the rule refuses costs only itself.
    fn loadMeta(self: *Store, box: *Box) void {
        var pbuf: [4096]u8 = undefined;
        const path = self.metaPath(&pbuf, box.address) orelse return;
        const parsed = readfile.json(AddressMeta, self.allocator, path, 4096) orelse return;
        defer parsed.deinit();
        const m = parsed.value;
        box.alias_from = std.meta.stringToEnum(AliasFrom, m.alias_from) orelse if (m.alias_from_dir) .dir else .unknown;
        if (self.allocator.dupe(u8, m.alias_of)) |owned| {
            self.allocator.free(box.alias_of);
            box.alias_of = owned;
        } else |_| {}
        for (m.former[0..@min(m.former.len, FORMER_MAX)]) |f| {
            if (!peeraddr.validAlias(f)) continue;
            const owned = self.allocator.dupe(u8, f) catch continue;
            box.former.append(self.allocator, owned) catch self.allocator.free(owned);
        }
        box.last_seen_ms = m.last_seen_ms;
        if (m.alias.len > 0) {
            if (!peeraddr.validAlias(m.alias)) {
                self.warnf("peermail: {s}: the alias is not one, ignored", .{path});
            } else if (self.allocator.dupe(u8, m.alias)) |owned| {
                self.allocator.free(box.alias);
                box.alias = owned;
            } else |_| {}
        }
        checkSubject(m.subject) catch return self.warnf("peermail: {s}: the subject is refused, ignored", .{path});
        const owned = self.allocator.dupe(u8, m.subject) catch return;
        self.allocator.free(box.subject);
        box.subject = owned;
    }

    fn loadFile(self: *Store, address: []const u8) void {
        const box = self.ensureBox(address, true) catch return self.warnf("peermail: out of memory loading {s}", .{address});
        self.loadMeta(box);
        var pbuf: [4096]u8 = undefined;
        const path = self.filePath(&pbuf, address) orelse return;
        const bytes = readfile.cappedAlloc(self.allocator, path, FILE_MAX) catch |e| {
            return self.warnf("peermail: {s} unreadable ({s}); its mailbox starts empty", .{ path, @errorName(e) });
        };
        defer self.allocator.free(bytes);
        var bad: usize = 0;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const s = self.parseStored(line) catch {
                bad += 1;
                continue;
            };
            // One `to_list` message is several items under one id: a route's
            // mail to two peers of its host, two recipients' events.
            if (s.item.id.len == 0 or box.findTo(s.item.id, s.item.kind, s.item.to) != null) {
                freeStored(self.allocator, s);
                bad += 1;
                continue;
            }
            box.items.append(self.allocator, s) catch {
                freeStored(self.allocator, s);
                bad += 1;
            };
        }
        if (bad > 0) self.warnf("peermail: {s}: {d} unreadable line(s) skipped", .{ path, bad });
    }

    fn parseStored(self: *Store, line: []const u8) !*Stored {
        const s = try self.allocator.create(Stored);
        s.* = .{ .arena = .init(self.allocator), .item = .{} };
        errdefer freeStored(self.allocator, s);
        s.item = try std.json.parseFromSliceLeaky(Item, s.arena.allocator(), line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        return s;
    }

    fn filePath(self: *Store, buf: []u8, address: []const u8) ?[]const u8 {
        const dir = self.dir orelse return null;
        return std.fmt.bufPrint(buf, "{s}/{s}" ++ FILE_EXT, .{ dir, address }) catch null;
    }

    /// Create a durable address's (empty) file, so the address is known
    /// after a broker restart even with no mail.
    fn touchFile(self: *Store, box: *Box) void {
        const dir = self.dir orelse return;
        var pbuf: [4096]u8 = undefined;
        const path = self.filePath(&pbuf, box.address) orelse return;
        pathz.makeDirs(dir, 0o700) catch return self.warnf("peermail: cannot create {s}", .{dir});
        var z: [4096]u8 = undefined;
        const pz = pathz.pathZ(&z, path) catch return;
        const fd = c.open(pz, c.O_WRONLY | c.O_CREAT | c.O_CLOEXEC, @as(c_uint, 0o600));
        if (fd < 0) return self.warnf("peermail: cannot create {s}", .{path});
        _ = c.close(fd);
    }

    fn appendItem(self: *Store, box: *Box, s: *Stored) error{OutOfMemory}!void {
        try box.items.append(self.allocator, s);
        if (!box.durable) return;
        const dir = self.dir orelse return;
        var pbuf: [4096]u8 = undefined;
        const path = self.filePath(&pbuf, box.address) orelse return;
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        std.json.Stringify.value(s.item, .{ .emit_null_optional_fields = false }, &aw.writer) catch return error.OutOfMemory;
        aw.writer.writeByte('\n') catch return error.OutOfMemory;
        pathz.makeDirs(dir, 0o700) catch return self.warnf("peermail: cannot create {s}; {s} kept in memory only", .{ dir, s.item.id });
        var z: [4096]u8 = undefined;
        const pz = pathz.pathZ(&z, path) catch return;
        const fd = c.open(pz, c.O_WRONLY | c.O_APPEND | c.O_CREAT | c.O_CLOEXEC, @as(c_uint, 0o600));
        if (fd < 0) return self.warnf("peermail: cannot append to {s}; {s} kept in memory only", .{ path, s.item.id });
        defer _ = c.close(fd);
        var off: usize = 0;
        const data = aw.written();
        while (off < data.len) {
            const n = c.write(fd, data[off..].ptr, data.len - off);
            if (n <= 0) {
                if (n < 0 and std.c._errno().* == c.EINTR) continue;
                return self.warnf("peermail: short write to {s}", .{path});
            }
            off += @intCast(n);
        }
    }

    /// Rewrite a durable mailbox's file from memory.
    fn compact(self: *Store, box: *Box) void {
        if (!box.durable or self.dir == null) return;
        var pbuf: [4096]u8 = undefined;
        const path = self.filePath(&pbuf, box.address) orelse return;
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        for (box.items.items) |s| {
            std.json.Stringify.value(s.item, .{ .emit_null_optional_fields = false }, &aw.writer) catch return self.warnf("peermail: out of memory compacting {s}", .{path});
            aw.writer.writeByte('\n') catch return self.warnf("peermail: out of memory compacting {s}", .{path});
        }
        atomicwrite.writeFileExact(path, aw.written(), 0o600) catch |e| self.warnf("peermail: cannot rewrite {s} ({s})", .{ path, @errorName(e) });
    }

    // -------------------------------------------------------- internals

    fn push(self: *Store, conn: u32, s: *const Stored, now: i64) bool {
        const it = &s.item;
        return switch (it.kind) {
            .message => blk: {
                const sp = self.senderPresence(it.from.address, now);
                break :blk self.emit.call(conn, .{ .deliver = .{
                    .id = it.id,
                    .from = it.from,
                    .to = it.to,
                    .sent_ms = it.sent_ms,
                    .text = it.text,
                    .reply_to = it.reply_to,
                    .age_ms = now - it.sent_ms,
                    .sender_live = sp.live,
                    .sender_state = sp.state,
                    .sender_subject = sp.subject,
                    .sender_note = sp.note,
                    .queued = it.queued,
                    .quiet = it.quiet,
                } });
            },
            .event => self.emit.call(conn, .{
                .event = .{
                    .id = it.id,
                    .outcome = it.outcome,
                    .reason = it.reason,
                    .to = it.to,
                    .to_alias = it.to_alias,
                    .queued_ms = it.queued_ms,
                    .kept = it.kept,
                    // Events never count against the loop cap, but a dormant
                    // owner is not woken by one either.
                    .quiet = self.dormantConn(conn, now),
                },
            }),
        };
    }

    /// A local or federated peer's liveness and state, `gone` when unknown.
    fn senderPresence(self: *const Store, address: []const u8, now: i64) struct { live: bool, state: PeerState, subject: []const u8 = "", note: []const u8 = "" } {
        const subject: []const u8 = if (self.boxOf(address)) |b| b.subject else "";
        if (self.livePeer(address)) |p| return .{ .live = true, .state = p.state, .subject = subject, .note = self.noteOf(address, now) };
        for (self.routes.items) |r| for (r.peers) |p| {
            if (std.mem.eql(u8, p.address, address)) return .{ .live = p.live and linkOf(r, p.link) == .up, .state = p.state, .subject = p.subject, .note = freshNote(p.note, p.note_ms, now) };
        };
        return .{ .live = false, .state = .gone, .subject = subject };
    }

    /// The live peer on `conn` reads slow mail and is dormant now.
    fn dormantConn(self: *const Store, conn: u32, now: i64) bool {
        const p = self.peerOf(conn) orelse return false;
        return p.slow_mail and peerwake.dormant(self.wake, recipientOf(p), now);
    }

    fn notifySender(self: *Store, msg: *const Item, ev: Event, now: i64) void {
        self.deliverEvent(msg.from.address, ev, now);
    }

    /// The alias of `address` as this side names it: its mailbox's here,
    /// else a federated peer's as last reported; "" when none.
    fn aliasAnywhere(self: *const Store, address: []const u8) []const u8 {
        if (self.boxOf(address)) |b| if (!b.isRoute()) return b.alias;
        for (self.routes.items) |r| for (r.peers) |p| {
            if (std.mem.eql(u8, p.address, address)) return p.alias;
        };
        return "";
    }

    /// Queue `ev` in `owner`'s own mailbox and push it when `owner` is live;
    /// an owner on another host gets it through that host's route; dropped
    /// with a warning when `owner` has no mailbox here.
    fn deliverEvent(self: *Store, owner: []const u8, ev: Event, now: i64) void {
        const addr = peeraddr.Address.parse(owner) catch
            return self.warnf("peer event {s} for {s}, not an address, dropped", .{ ev.id, owner });
        const remote: ?*Route = if (addr.host) |h| (if (self.isSelfHost(h)) null else self.routeTo(h) orelse
            return self.warnf("peer event {s} for {s}: no link to that host, dropped", .{ ev.id, owner })) else null;
        const box = if (remote) |r| r.box else self.boxOf(addr.name) orelse
            return self.warnf("peer event {s} ({s}) for gone sender {s} dropped", .{ ev.id, @tagName(ev.outcome), owner });
        // AIDEV-NOTE: events bypass the mailbox bounds: refusing one would
        // drop the only word the sender gets about its message.
        const s = self.newStored(.{
            .kind = .event,
            .id = ev.id,
            .to = ev.to,
            .to_alias = if (ev.to_alias.len > 0) ev.to_alias else self.aliasAnywhere(ev.to),
            .owner = if (remote != null) owner else "",
            .sent_ms = now,
            .outcome = ev.outcome,
            .reason = ev.reason,
            .queued_ms = ev.queued_ms,
            .kept = ev.kept,
        }) catch return self.warnf("peer event {s} dropped: out of memory", .{ev.id});
        self.appendItem(box, s) catch {
            freeStored(self.allocator, s);
            return self.warnf("peer event {s} dropped: out of memory", .{ev.id});
        };
        if (remote) |r| {
            if (r.conn != 0) _ = self.relayItem(r, s, now);
        } else if (self.livePeer(box.address)) |p| {
            if (self.push(p.conn, s, now)) s.delivered_to = p.conn;
        }
    }

    fn newStored(self: *Store, item: Item) error{OutOfMemory}!*Stored {
        const s = try self.allocator.create(Stored);
        s.* = .{ .arena = .init(self.allocator), .item = .{} };
        errdefer freeStored(self.allocator, s);
        const a = s.arena.allocator();
        var it = item;
        it.id = try a.dupe(u8, item.id);
        it.from = .{
            .address = try a.dupe(u8, item.from.address),
            .host = try a.dupe(u8, item.from.host),
            .cwd = try a.dupe(u8, item.from.cwd),
            .app = try a.dupe(u8, item.from.app),
            .pid = item.from.pid,
            .alias = try a.dupe(u8, item.from.alias),
        };
        it.to = try a.dupe(u8, item.to);
        it.text = try a.dupe(u8, item.text);
        it.reply_to = if (item.reply_to) |r| try a.dupe(u8, r) else null;
        it.owner = try a.dupe(u8, item.owner);
        it.to_alias = try a.dupe(u8, item.to_alias);
        it.sent_id = try a.dupe(u8, item.sent_id);
        s.item = it;
        return s;
    }

    fn mintAnon(self: *Store, buf: *[peeraddr.ANON_PREFIX.len + peeraddr.ANON_CHARS]u8) Error![]const u8 {
        var tries: usize = 0;
        while (tries < 64) : (tries += 1) {
            const name = ids.mint(buf, peeraddr.ANON_PREFIX, peeraddr.ANON_CHARS) catch |e| switch (e) {
                error.NoEntropy => return error.NoEntropy,
                error.NoSpaceLeft => unreachable,
            };
            if (self.boxOf(name) == null and !self.goneHas(name)) return name;
        }
        return error.NoEntropy;
    }

    fn updatePeer(self: *Store, p: *Peer, req: RegisterReq, now: i64) error{OutOfMemory}!void {
        const app = try self.allocator.dupe(u8, req.app);
        errdefer self.allocator.free(app);
        const cwd = try self.allocator.dupe(u8, req.cwd);
        // Its app (known only after its client's `initialize`) or server
        // decides how its session's worker reads it: the roster changed.
        if (!std.mem.eql(u8, p.app, app) or p.pid != req.pid) self.roster_gen +%= 1;
        self.allocator.free(p.app);
        self.allocator.free(p.cwd);
        p.app = app;
        p.cwd = cwd;
        p.pid = req.pid;
        // A turn going on, starting or just ending is activity.
        if (peerwake.working(p.state) or peerwake.working(req.state)) p.active_ms = now;
        p.state = req.state;
        p.slow_mail = req.slow_mail;
        p.wakes_held = req.wakes_held;
        p.armed = req.armed;
        p.recalls = req.recalls;
        p.client_pid = req.client_pid;
        p.last_seen_ms = now;
        try self.setPresence(p, req);
    }

    /// Replace `p`'s presence facts with `req`'s; a facts document that is
    /// not an object or is too large is dropped, never refused.
    fn setPresence(self: *Store, p: *Peer, req: RegisterReq) error{OutOfMemory}!void {
        if (req.conversation) |id| try self.putConversation(&p.conversation, id);
        const facts: []u8 = if (req.facts) |f| blk: {
            if (f != .object) break :blk try self.allocator.alloc(u8, 0);
            const text = try std.json.Stringify.valueAlloc(self.allocator, f, .{});
            if (text.len > FACTS_MAX) {
                self.allocator.free(text);
                break :blk try self.allocator.alloc(u8, 0);
            }
            break :blk text;
        } else try self.allocator.alloc(u8, 0);
        errdefer self.allocator.free(facts);
        const model = try self.allocator.dupe(u8, req.model[0..@min(req.model.len, PRESENCE_TEXT_MAX)]);
        errdefer self.allocator.free(model);
        const note = try self.allocator.dupe(u8, req.last_notification[0..@min(req.last_notification.len, PRESENCE_TEXT_MAX)]);
        self.allocator.free(p.facts_json);
        self.allocator.free(p.model);
        self.allocator.free(p.last_notification);
        p.facts_json = facts;
        p.model = model;
        p.last_notification = note;
        p.context_tokens = peerwake.contextOf(req.facts);
        p.context_pct = contextPercent(req.facts);
    }

    /// Keep `id` in `slot`: "" when no conversation can be resumed by it, or out of memory.
    fn putConversation(self: *Store, slot: *[]u8, id: []const u8) error{OutOfMemory}!void {
        if (std.mem.eql(u8, slot.*, id)) return;
        self.allocator.free(slot.*);
        slot.* = &.{};
        if (vocab.validConversationId(id)) slot.* = try self.allocator.dupe(u8, id);
    }

    fn ensureBox(self: *Store, address: []const u8, durable: bool) error{OutOfMemory}!*Box {
        if (self.boxOf(address)) |b| return b;
        const b = try self.allocator.create(Box);
        errdefer self.allocator.destroy(b);
        b.* = .{ .address = try self.allocator.dupe(u8, address), .durable = durable };
        errdefer self.allocator.free(b.address);
        try self.boxes.append(self.allocator, b);
        return b;
    }

    fn peerIndex(self: *const Store, conn: u32) ?usize {
        for (self.peers.items, 0..) |p, i| if (p.conn == conn) return i;
        return null;
    }

    fn peerOf(self: *const Store, conn: u32) ?*Peer {
        return if (self.peerIndex(conn)) |i| self.peers.items[i] else null;
    }

    fn livePeer(self: *const Store, address: []const u8) ?*Peer {
        for (self.peers.items) |p| if (std.mem.eql(u8, p.address, address)) return p;
        return null;
    }

    /// A live server that asked for `address` and was told it is taken.
    fn liveClaimant(self: *const Store, address: []const u8) bool {
        for (self.peers.items) |p| if (p.name_taken and std.mem.eql(u8, p.requested, address)) return true;
        return false;
    }

    fn boxIndex(self: *const Store, address: []const u8) ?usize {
        for (self.boxes.items, 0..) |b, i| if (std.mem.eql(u8, b.address, address)) return i;
        return null;
    }

    fn boxOf(self: *const Store, address: []const u8) ?*Box {
        return if (self.boxIndex(address)) |i| self.boxes.items[i] else null;
    }

    fn goneAdd(self: *Store, name: []const u8) void {
        var g = GoneName{};
        const n = @min(name.len, g.buf.len);
        @memcpy(g.buf[0..n], name[0..n]);
        g.len = @intCast(n);
        if (self.gone_len < GONE_RING) {
            self.gone[self.gone_len] = g;
            self.gone_len += 1;
        } else {
            self.gone[self.gone_head] = g;
            self.gone_head = (self.gone_head + 1) % GONE_RING;
        }
    }

    fn goneHas(self: *const Store, name: []const u8) bool {
        for (self.gone[0..self.gone_len]) |*g| if (g.len > 0 and std.mem.eql(u8, g.name(), name)) return true;
        return false;
    }

    fn goneRemove(self: *Store, name: []const u8) void {
        for (self.gone[0..self.gone_len]) |*g| if (std.mem.eql(u8, g.name(), name)) {
            g.len = 0;
        };
    }

    fn warnf(self: *Store, comptime fmt: []const u8, args: anytype) void {
        var buf: [1024]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt, args) catch fmt;
        _ = self.emit.call(0, .{ .warn = msg });
    }

    fn freePeer(self: *Store, p: *Peer) void {
        self.allocator.free(p.address);
        self.allocator.free(p.requested);
        self.allocator.free(p.app);
        self.allocator.free(p.cwd);
        self.allocator.free(p.facts_json);
        self.allocator.free(p.model);
        self.allocator.free(p.conversation);
        self.allocator.free(p.last_notification);
        self.allocator.free(p.alias_refused);
        self.allocator.destroy(p);
    }

    fn freeBox(self: *Store, b: *Box) void {
        for (b.items.items) |s| freeStored(self.allocator, s);
        b.items.deinit(self.allocator);
        self.allocator.free(b.address);
        self.allocator.free(b.subject);
        self.allocator.free(b.note);
        self.allocator.free(b.last_conversation);
        self.allocator.free(b.alias);
        self.allocator.free(b.alias_of);
        for (b.former.items) |f| self.allocator.free(f);
        b.former.deinit(self.allocator);
        self.allocator.destroy(b);
    }
};

/// What became of it, beside the recipient that `o` names already.
fn fillResult(o: *RetractResult, res: RetractResult) void {
    const to = o.to;
    const to_alias = o.to_alias;
    o.* = res;
    o.to = to;
    o.to_alias = to_alias;
}

/// Whether the server `p` can say what it did with a message, and if it
/// ended, that ended it: an older one shows mail without its daemon and
/// notes that nowhere (`SelfInfo.shown_file`).
fn speaks(p: *const Peer) bool {
    return p.recalls and p.proc.pid > 0;
}

/// Whether the server `p` was given message `e`, under whatever address.
fn holdsIt(p: *const Peer, e: *const Entry) bool {
    return e.pid > 0 and p.proc.eql(e.holder());
}

fn freeStored(allocator: std.mem.Allocator, s: *Stored) void {
    s.arena.deinit();
    allocator.destroy(s);
}

fn freeMulti(allocator: std.mem.Allocator, m: *Multi) void {
    m.arena.deinit();
    allocator.destroy(m);
}

fn freeGrant(allocator: std.mem.Allocator, g: Grant) void {
    allocator.free(g.address);
    allocator.free(g.alias);
}

/// What a person or a spawner calls a session; "" = nothing.
pub const Names = struct {
    /// Its own name, unique on its computer: never one sketerm made up.
    name: []const u8 = "",
    /// The title of its pane or tab, or its spawner's.
    title: []const u8 = "",
};

/// Where a default alias comes from (`defaultAlias`).
pub const AliasSource = struct {
    /// Borrowed from the caller's buffer.
    slug: []const u8,
    from: AliasFrom,
};

/// The one source order of a peer's default alias: the slug of its
/// session's own name, else of its title, else of its working directory's
/// last component (`/tmp/x/zenit-workspace` gives `zenit-workspace`); null
/// when none has a slug.
pub fn defaultAlias(buf: *[peeraddr.SLUG_MAX]u8, names: Names, cwd: []const u8) ?AliasSource {
    if (peeraddr.slugify(buf, names.name)) |s| return .{ .slug = s, .from = .name };
    if (peeraddr.slugify(buf, names.title)) |s| return .{ .slug = s, .from = .title };
    const s = peeraddr.slugify(buf, pathz.baseName(std.mem.trimEnd(u8, cwd, "/"))) orelse return null;
    return .{ .slug = s, .from = .dir };
}

/// Whether two aliases differ in their suffix alone.
fn sameBase(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, peeraddr.aliasBase(a), peeraddr.aliasBase(b));
}

fn dupeNames(a: std.mem.Allocator, names: []const []const u8) error{OutOfMemory}![]const []const u8 {
    const out = try a.alloc([]const u8, names.len);
    for (names, out) |n, *o| o.* = try a.dupe(u8, n);
    return out;
}

/// `text` cut to at most `max` bytes, never inside a UTF-8 sequence.
pub fn utf8Prefix(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var n = max;
    while (n > 0 and (text[n] & 0xc0) == 0x80) n -= 1;
    return text[0..n];
}

/// What `peerwake` judges of a live peer.
fn recipientOf(p: *const Peer) peerwake.Recipient {
    return .{ .state = p.state, .active_ms = p.active_ms, .context_tokens = p.context_tokens };
}

fn refused(reason: RefuseReason) SendResult {
    return .{ .outcome = .refused, .reason = reason };
}

/// What a far broker (or this one) answered about one relayed item.
const Answer = struct {
    outcome: PeerOutcome,
    reason: ?RefuseReason = null,
    to_state: ?PeerState = null,
    to_polls: bool = false,
    to_no_mcp: bool = false,
};

/// Peers taken from one presence snapshot at most (a bound, not a quota).
const PRESENCE_PEERS_MAX: usize = 1024;

/// The link state an entry reached over `r` shows: the route's own when
/// it is not up, else what the far side reported (`reported`), else up.
fn linkOf(r: *const Route, reported: ?PeerLink) PeerLink {
    return switch (r.link) {
        .up => reported orelse .up,
        .down, .unsupported => r.link,
    };
}

/// The `data/agents/facts.json` fact that says how full a context is.
const CONTEXT_PERCENT_FACT = "context_used_percent";

/// How full the context is by a registration's facts, 0..100; null when they do not say.
fn contextPercent(facts: ?std.json.Value) ?u8 {
    const f = facts orelse return null;
    if (f != .object) return null;
    const v: f64 = switch (f.object.get(CONTEXT_PERCENT_FACT) orelse return null) {
        .integer => |i| @floatFromInt(i),
        .float => |x| x,
        else => return null,
    };
    return if (v >= 0) @intFromFloat(@round(@min(v, 100))) else null;
}

fn full(box: *const Box, text_len: usize) bool {
    return box.messageCount() >= PEER_MAIL_MAX or box.textBytes() + text_len > PEER_MAIL_MAX_BYTES;
}

fn mintId(id_buf: *[ID_LEN]u8) Error![]const u8 {
    return ids.mint(id_buf, ID_PREFIX, ID_CHARS) catch |e| switch (e) {
        error.NoEntropy => return error.NoEntropy,
        error.NoSpaceLeft => unreachable,
    };
}

/// A relayed id: exactly what `mintId` makes.
fn validId(id: []const u8) bool {
    return id.len == ID_LEN and std.mem.startsWith(u8, id, ID_PREFIX);
}

fn contains(list: []const []const u8, id: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, id)) return true;
    return false;
}

// --------------------------------------------------------------- tests

const t = std.testing;

/// Records every emitted item (strings copied) and which connections are live.
const Rec = struct {
    arena: std.heap.ArenaAllocator,
    got: std.ArrayList(Got) = .empty,
    dead: std.ArrayList(u32) = .empty,

    const Got = struct {
        conn: u32,
        kind: std.meta.Tag(Out),
        id: []const u8 = "",
        outcome: PeerOutcome = .delivered,
        reason: ?RefuseReason = null,
        to: []const u8 = "",
        queued: bool = false,
        age_ms: i64 = 0,
        queued_ms: i64 = 0,
        text: []const u8 = "",
        from: []const u8 = "",
        sender_state: ?PeerState = null,
        to_state: ?PeerState = null,
        req: u32 = 0,
        relay: ?RelayKind = null,
        sender_subject: []const u8 = "",
        sender_note: []const u8 = "",
        from_alias: []const u8 = "",
        quiet: bool = false,
        results: []const RecipientResult = &.{},
        to_polls: bool = false,
        to_alias: []const u8 = "",
        kept: bool = false,
    };

    fn init() Rec {
        return .{ .arena = .init(t.allocator) };
    }

    fn deinit(self: *Rec) void {
        self.arena.deinit();
    }

    fn emit(self: *Rec) Emit {
        return .{ .ctx = self, .func = record };
    }

    fn record(ctx: *anyopaque, conn: u32, out: Out) bool {
        const self: *Rec = @ptrCast(@alignCast(ctx));
        const a = self.arena.allocator();
        for (self.dead.items) |d| if (d == conn) return false;
        const g: Got = switch (out) {
            .deliver => |d| .{ .conn = conn, .kind = .deliver, .id = a.dupe(u8, d.id) catch "", .to = a.dupe(u8, d.to) catch "", .queued = d.queued, .age_ms = d.age_ms, .text = a.dupe(u8, d.text) catch "", .from = a.dupe(u8, d.from.address) catch "", .sender_state = d.sender_state, .sender_subject = a.dupe(u8, d.sender_subject) catch "", .sender_note = a.dupe(u8, d.sender_note) catch "", .quiet = d.quiet, .from_alias = a.dupe(u8, d.from.alias) catch "" },
            .event => |e| .{ .conn = conn, .kind = .event, .id = a.dupe(u8, e.id) catch "", .outcome = e.outcome, .reason = e.reason, .to = a.dupe(u8, e.to) catch "", .queued_ms = e.queued_ms, .quiet = e.quiet, .to_alias = a.dupe(u8, e.to_alias) catch "", .kept = e.kept },
            .reply => |r| .{ .conn = conn, .kind = .reply, .id = a.dupe(u8, r.id) catch "", .outcome = r.outcome, .reason = r.reason, .to_state = r.to_state, .to_polls = r.to_polls, .req = r.req, .results = dupeResults(a, r.results) },
            .relay => |r| .{ .conn = conn, .kind = .relay, .id = a.dupe(u8, r.id) catch "", .relay = r.kind, .outcome = r.outcome, .reason = r.reason },
            .warn => |w| .{ .conn = conn, .kind = .warn, .text = a.dupe(u8, w) catch "" },
            .self_changed => .{ .conn = conn, .kind = .self_changed },
            .beat => .{ .conn = conn, .kind = .beat },
            .recall => |r| .{ .conn = conn, .kind = .recall, .id = a.dupe(u8, r.id) catch "" },
            .retract_reply => |r| .{ .conn = conn, .kind = .retract_reply, .id = a.dupe(u8, r.id) catch "" },
            .hangup => |why| .{ .conn = conn, .kind = .hangup, .text = a.dupe(u8, why) catch "" },
        };
        self.got.append(a, g) catch return false;
        return out != .warn;
    }

    fn count(self: *const Rec, conn: u32, kind: std.meta.Tag(Out)) usize {
        var n: usize = 0;
        for (self.got.items) |g| n += @intFromBool(g.conn == conn and g.kind == kind);
        return n;
    }

    fn last(self: *const Rec) Got {
        return self.got.items[self.got.items.len - 1];
    }
};

fn reg(address: []const u8, durable: bool) RegisterReq {
    return .{ .address = address, .durable = durable, .app = "claude-code", .cwd = "/w", .pid = 42, .state = .idle };
}

/// A current client: it reads slow mail.
fn regSlow(address: []const u8) RegisterReq {
    var r = reg(address, true);
    r.slow_mail = true;
    return r;
}

fn dupeResults(a: std.mem.Allocator, rs: []const RecipientResult) []const RecipientResult {
    const out = a.alloc(RecipientResult, rs.len) catch return &.{};
    for (rs, out) |r, *o| {
        o.* = r;
        o.to = a.dupe(u8, r.to) catch "";
    }
    return out;
}

fn sendText(s: *Store, conn: u32, to: []const u8, text: []const u8, now: i64, id_buf: *[ID_LEN]u8) !SendResult {
    return s.send(conn, .{ .to = to, .text = text }, now, id_buf);
}

test "a live peer gets a message pushed once, then redelivered under the same id after reconnecting, until acked" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .host = "hohenheim", .emit = rec.emit() });
    defer s.deinit();
    // 1. Two peers register; a send between them is delivered and stamped.
    try s.register(1, reg("Zenit", true), 1000);
    try s.register(2, reg("Qq", true), 1000);
    var idb: [ID_LEN]u8 = undefined;
    const r = try sendText(&s, 1, "Qq", "hello", 2000, &idb);
    try t.expectEqual(PeerOutcome.delivered, r.outcome);
    try t.expectEqual(@as(?PeerState, .idle), r.to_state);
    try t.expect(std.mem.startsWith(u8, r.id, ID_PREFIX));
    try t.expectEqual(@as(usize, ID_LEN), r.id.len);
    const id = try t.allocator.dupe(u8, r.id);
    defer t.allocator.free(id);
    try t.expectEqual(@as(usize, 1), rec.count(2, .deliver));
    try t.expectEqualStrings("Zenit", rec.last().from);
    try t.expect(!rec.last().queued);
    // 2. A re-registration on the same connection (a field changed) and a
    // flush push nothing twice.
    try s.register(2, reg("Qq", true), 2500);
    s.flush(2, 2500);
    try t.expectEqual(@as(usize, 1), rec.count(2, .deliver));
    // 3. The server reconnects (new connection id): the unacked message
    // comes again with the same id.
    s.deregister(2, 3000);
    try s.register(3, reg("Qq", true), 4000);
    s.flush(3, 4000);
    try t.expectEqual(@as(usize, 1), rec.count(3, .deliver));
    try t.expectEqualStrings(id, rec.last().id);
    try t.expectEqual(@as(i64, 2000), rec.last().age_ms);
    // 4. Acked (twice: idempotent), it is gone for good.
    try t.expectEqual(@as(usize, 1), s.ack(3, &.{id}, 0));
    try t.expectEqual(@as(usize, 0), s.ack(3, &.{id}, 0));
    s.deregister(3, 5000);
    try s.register(4, reg("Qq", true), 6000);
    s.flush(4, 6000);
    try t.expectEqual(@as(usize, 0), rec.count(4, .deliver));
}

test "a durable offline address queues in FIFO order; unknown, self, too large and host addresses are refused" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .emit = rec.emit() });
    defer s.deinit();
    try s.register(1, reg("Zenit", true), 0);
    try s.register(2, reg("Qq", true), 0);
    s.deregister(2, 10);
    var idb: [ID_LEN]u8 = undefined;
    // 1. Offline durable: queued, state gone.
    for ([_][]const u8{ "one", "two", "three" }, 0..) |text, k| {
        const r = try sendText(&s, 1, "Qq", text, @intCast(100 + k), &idb);
        try t.expectEqual(PeerOutcome.queued, r.outcome);
        try t.expectEqual(@as(?PeerState, .gone), r.to_state);
    }
    // 2. Refusals, each with its reason and no id.
    const cases = [_]struct { to: []const u8, reason: RefuseReason }{
        .{ .to = "Nobody", .reason = .unknown_address },
        .{ .to = "Zenit", .reason = .self },
        .{ .to = "box/Qq", .reason = .federation_unavailable },
        .{ .to = "bad name", .reason = .unknown_address },
    };
    for (cases) |cs| {
        const r = try sendText(&s, 1, cs.to, "x", 200, &idb);
        try t.expectEqual(PeerOutcome.refused, r.outcome);
        try t.expectEqual(@as(?RefuseReason, cs.reason), r.reason);
        try t.expectEqualStrings("", r.id);
    }
    const big = try t.allocator.alloc(u8, PEER_TEXT_MAX + 1);
    defer t.allocator.free(big);
    @memset(big, 'a');
    try t.expectEqual(@as(?RefuseReason, .too_large), (try sendText(&s, 1, "Qq", big, 200, &idb)).reason);
    try t.expectEqual(PeerOutcome.queued, (try sendText(&s, 1, "Qq", big[0..PEER_TEXT_MAX], 201, &idb)).outcome);
    // 3. An unregistered connection cannot send.
    try t.expectError(error.NotRegistered, sendText(&s, 9, "Qq", "x", 0, &idb));
    // 4. The server comes back: everything arrives in send order, marked queued.
    try s.register(3, reg("Qq", true), 300);
    s.flush(3, 300);
    var texts: std.ArrayList([]const u8) = .empty;
    defer texts.deinit(t.allocator);
    for (rec.got.items) |g| if (g.conn == 3 and g.kind == .deliver) {
        try t.expect(g.queued);
        try texts.append(t.allocator, g.text[0..@min(g.text.len, 5)]);
    };
    try t.expectEqual(@as(usize, 4), texts.items.len);
    try t.expectEqualStrings("one", texts.items[0]);
    try t.expectEqualStrings("two", texts.items[1]);
    try t.expectEqualStrings("three", texts.items[2]);
    // 5. The list shows both, with pending counts.
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const peers = try s.list(arena.allocator(), 0);
    try t.expectEqual(@as(usize, 2), peers.len);
    try t.expectEqual(@as(u32, 4), peers[1].pending);
}

test "a full mailbox refuses rather than dropping older mail" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .emit = rec.emit() });
    defer s.deinit();
    try s.register(1, reg("a", true), 0);
    try s.register(2, reg("b", true), 0);
    var idb: [ID_LEN]u8 = undefined;
    var tb: [8]u8 = undefined;
    for (0..PEER_MAIL_MAX) |i| try t.expect((try sendText(&s, 1, "b", try std.fmt.bufPrint(&tb, "x{d}", .{i}), 0, &idb)).outcome == .delivered);
    try t.expectEqual(@as(?RefuseReason, .mailbox_full), (try sendText(&s, 1, "b", "x", 0, &idb)).reason);
    // Byte bound: a fresh mailbox fills at 1 MiB of text.
    try s.register(3, reg("c", true), 0);
    const chunk = try t.allocator.alloc(u8, PEER_TEXT_MAX);
    defer t.allocator.free(chunk);
    @memset(chunk, 'z');
    for (0..PEER_MAIL_MAX_BYTES / PEER_TEXT_MAX) |i| {
        chunk[0] = @intCast('a' + i);
        try t.expect((try sendText(&s, 1, "c", chunk, 0, &idb)).outcome == .delivered);
    }
    try t.expectEqual(@as(?RefuseReason, .mailbox_full), (try sendText(&s, 1, "c", "x", 0, &idb)).reason);
}

test "a second claimant of a durable name gets an anon address and takes the name over when its owner leaves" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .emit = rec.emit() });
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try s.register(1, reg("Zenit", true), 0);
    try s.register(2, reg("Zenit", true), 0);
    const me = (try s.selfInfo(arena.allocator(), 2)).?;
    try t.expect(me.name_taken);
    try t.expect(!me.durable);
    try t.expect(peeraddr.isAnonName(me.address));
    try t.expectEqualStrings("Zenit", me.requested);
    try t.expect(!(try s.selfInfo(arena.allocator(), 1)).?.name_taken);
    // A sender reaches the owner while it is live.
    try s.register(3, reg("Qq", true), 0);
    var idb: [ID_LEN]u8 = undefined;
    try t.expectEqual(PeerOutcome.delivered, (try sendText(&s, 3, "Zenit", "x1", 0, &idb)).outcome);
    // The owner leaves while the claimant lives: the claimant takes the name.
    s.deregister(1, 10);
    try t.expectEqualStrings("Zenit", (try s.selfInfo(arena.allocator(), 2)).?.address);
    try t.expectEqual(PeerOutcome.delivered, (try sendText(&s, 3, "Zenit", "x2", 20, &idb)).outcome);
    try t.expectEqual(@as(u32, 2), rec.last().conn);
    // It leaves too: the durable mailbox queues again.
    s.deregister(2, 30);
    try t.expectEqual(PeerOutcome.queued, (try sendText(&s, 3, "Zenit", "x3", 40, &idb)).outcome);
    // An empty address is minted, never durable.
    try s.register(4, .{ .address = "", .durable = true }, 50);
    const anon = (try s.selfInfo(arena.allocator(), 4)).?;
    try t.expect(peeraddr.isAnonName(anon.address));
    try t.expect(!anon.durable);
    try t.expectError(error.BadAddress, s.register(5, reg("host/x", true), 0));
    try t.expectError(error.BadAddress, s.register(5, reg("..", true), 0));
}

test "hand-over: the claimant gets the address, its mail after its new view, and the oldest claimant goes first" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .emit = rec.emit() });
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var idb: [ID_LEN]u8 = undefined;
    // 1. A restarted session's new server registers while the old one lives.
    try s.register(1, reg("p-3fa9c2e1", true), 0);
    try s.register(3, reg("Qq", true), 0);
    try s.register(2, reg("p-3fa9c2e1", true), 5);
    try t.expect((try s.selfInfo(a, 2)).?.name_taken);
    const r1 = try sendText(&s, 3, "p-3fa9c2e1", "while both live", 6, &idb);
    try t.expectEqual(@as(u32, 1), rec.last().conn);
    const id1 = try a.dupe(u8, r1.id);
    // 2. The old server exits before acking: the new one holds the address,
    // durable, is told so, and then gets the unacked message under its id.
    const mark = rec.got.items.len;
    s.deregister(1, 10);
    const me = (try s.selfInfo(a, 2)).?;
    try t.expectEqualStrings("p-3fa9c2e1", me.address);
    try t.expect(!me.name_taken);
    try t.expect(me.durable);
    var seen_self = false;
    var redelivered = false;
    for (rec.got.items[mark..]) |g| if (g.conn == 2) switch (g.kind) {
        .self_changed => seen_self = true,
        .deliver => {
            try t.expect(seen_self);
            try t.expectEqualStrings(id1, g.id);
            redelivered = true;
        },
        else => {},
    };
    try t.expect(redelivered);
    // 3. New mail reaches it, at its address.
    try t.expectEqual(PeerOutcome.delivered, (try sendText(&s, 3, "p-3fa9c2e1", "after", 20, &idb)).outcome);
    try t.expectEqual(@as(u32, 2), rec.last().conn);
    // 4. Two claimants wait: the one that registered first takes it.
    try s.register(4, reg("p-3fa9c2e1", true), 30);
    try s.register(5, reg("p-3fa9c2e1", true), 31);
    const stand_in = try a.dupe(u8, (try s.selfInfo(a, 5)).?.address);
    try t.expectEqual(PeerOutcome.delivered, (try sendText(&s, 3, stand_in, "to the stand-in", 32, &idb)).outcome);
    s.deregister(2, 40);
    try t.expectEqualStrings("p-3fa9c2e1", (try s.selfInfo(a, 4)).?.address);
    try t.expect((try s.selfInfo(a, 5)).?.name_taken);
    try t.expectEqual(PeerOutcome.delivered, (try sendText(&s, 3, "p-3fa9c2e1", "to four", 41, &idb)).outcome);
    try t.expectEqual(@as(u32, 4), rec.last().conn);
    // 5. The next one takes over with its stand-in's mail moved along.
    s.deregister(4, 50);
    try t.expectEqualStrings("p-3fa9c2e1", (try s.selfInfo(a, 5)).?.address);
    var moved = false;
    for (rec.got.items) |g| if (g.conn == 5 and g.kind == .deliver and std.mem.eql(u8, g.text, "to the stand-in")) {
        moved = std.mem.eql(u8, g.to, "p-3fa9c2e1") or moved;
    };
    try t.expect(moved);
}

test "hand-over: a claimant the broker could not promote when the holder left takes over on its next registration" {
    var fa = std.testing.FailingAllocator.init(t.allocator, .{});
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(fa.allocator(), .{ .emit = rec.emit() });
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var idb: [ID_LEN]u8 = undefined;
    try s.register(1, reg("Zenit", true), 0);
    try s.register(2, reg("Zenit", true), 0);
    try s.register(3, reg("Qq", true), 0);
    // 1. Out of memory as the holder leaves: no hand-over, and a send to the
    // name is refused as ambiguous rather than queued past a live claimant.
    fa.fail_index = fa.alloc_index;
    s.deregister(1, 10);
    fa.fail_index = std.math.maxInt(usize);
    try t.expect((try s.selfInfo(arena.allocator(), 2)).?.name_taken);
    try t.expectEqual(@as(?RefuseReason, .name_taken_ambiguous), (try sendText(&s, 3, "Zenit", "x", 20, &idb)).reason);
    // 2. Its next registration (a presence update) takes the name.
    try s.register(2, reg("Zenit", true), 30);
    try t.expectEqualStrings("Zenit", (try s.selfInfo(arena.allocator(), 2)).?.address);
    try t.expectEqual(PeerOutcome.delivered, (try sendText(&s, 3, "Zenit", "y", 40, &idb)).outcome);
}

test "a non-durable peer that leaves: its unread mail becomes events, later sends are refused" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .emit = rec.emit() });
    defer s.deinit();
    try s.register(1, reg("Zenit", true), 0);
    try s.register(2, reg("anon-k3f9", false), 0);
    var idb: [ID_LEN]u8 = undefined;
    const r = try sendText(&s, 1, "anon-k3f9", "hi", 100, &idb);
    try t.expectEqual(PeerOutcome.delivered, r.outcome);
    const id = try t.allocator.dupe(u8, r.id);
    defer t.allocator.free(id);
    s.deregister(2, 400);
    // 1. The sender is told, live, with the reason.
    const ev = rec.last();
    try t.expectEqual(std.meta.Tag(Out).event, ev.kind);
    try t.expectEqual(@as(u32, 1), ev.conn);
    try t.expectEqualStrings(id, ev.id);
    try t.expectEqual(PeerOutcome.expired, ev.outcome);
    try t.expectEqual(@as(?RefuseReason, .not_durable_gone), ev.reason);
    // 2. A later send is refused.
    try t.expectEqual(@as(?RefuseReason, .not_durable_gone), (try sendText(&s, 1, "anon-k3f9", "x", 500, &idb)).reason);
    // 3. The event sits in the sender's mailbox until acked.
    try t.expectEqual(@as(usize, 1), s.ack(1, &.{id}, 0));
}

test "a minted anon address survives its connection's re-registrations; an address never registered is unknown" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .emit = rec.emit() });
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var idb: [ID_LEN]u8 = undefined;
    try s.register(1, reg("Zenit", true), 0);
    // 1. No address asked: the broker mints one, never durable.
    try s.register(2, reg("", false), 10);
    const first = (try s.selfInfo(a, 2)).?;
    const minted = try a.dupe(u8, first.address);
    try t.expect(std.mem.startsWith(u8, minted, peeraddr.ANON_PREFIX));
    try t.expect(!first.durable);
    // 2. The same connection registers again (clientInfo, then presence):
    // the address the client was told stays its address.
    try s.register(2, .{ .app = "claude-code", .pid = 42, .state = .working }, 20);
    try s.register(2, .{ .app = "claude-code", .pid = 42, .state = .idle, .model = "Opus" }, 30);
    try t.expectEqualStrings(minted, (try s.selfInfo(a, 2)).?.address);
    try t.expectEqual(@as(usize, 2), (try s.list(a, 0)).len);
    // 3. Mail to it, sent after those re-registrations, is delivered.
    const r = try sendText(&s, 1, minted, "to the anon peer", 40, &idb);
    try t.expectEqual(PeerOutcome.delivered, r.outcome);
    try t.expectEqual(@as(usize, 1), rec.count(2, .deliver));
    // 4. An anon address the broker never handed out is unknown, not gone.
    try t.expectEqual(@as(?RefuseReason, .unknown_address), (try sendText(&s, 1, "anon-never-minted", "x", 50, &idb)).reason);
}

test "TTL expiry with nobody there: the message waits for its recipient's next life, the event for its sender's" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .ttl_ms = 1000, .emit = rec.emit() });
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try s.register(1, reg("Zenit", true), 0);
    try s.register(2, reg("Qq", true), 0);
    s.deregister(2, 0);
    var idb: [ID_LEN]u8 = undefined;
    const r = try sendText(&s, 1, "Qq", "late", 100, &idb);
    try t.expectEqual(PeerOutcome.queued, r.outcome);
    const id = try t.allocator.dupe(u8, r.id);
    defer t.allocator.free(id);
    s.deregister(1, 200);
    // 1. Not yet due.
    s.sweep(1099);
    try t.expectEqual(@as(usize, 0), rec.count(0, .event));
    // 2. Due: nobody live to tell, so the event waits in Zenit's mailbox.
    const emitted = rec.got.items.len;
    s.sweep(1100);
    try t.expectEqual(emitted, rec.got.items.len);
    // 3. Zenit comes back and gets the event.
    try s.register(3, reg("Zenit", true), 1200);
    s.flush(3, 1200);
    const ev = rec.last();
    try t.expectEqual(std.meta.Tag(Out).event, ev.kind);
    try t.expectEqualStrings(id, ev.id);
    try t.expectEqualStrings("Qq", ev.to);
    try t.expectEqual(@as(?RefuseReason, null), ev.reason);
    try t.expect(ev.kept);
    // 4. Qq comes back: the message itself, as slow mail, and no notice.
    try s.register(4, regSlow("Qq"), 1300);
    s.flush(4, 1300);
    const late = rec.last();
    try t.expectEqualStrings("late", late.text);
    try t.expect(late.quiet);
    try t.expectEqual(@as(usize, 0), (try s.selfInfo(arena.allocator(), 4)).?.expired_while_away.len);
    try t.expectEqual(@as(usize, 1), s.ack(4, &.{id}, 0));
    // 5. The event was never acked: it outlives the TTL too, then goes with a warning.
    s.deregister(3, 1300);
    s.sweep(1100 + LATE_KEEP_MS - 1);
    try t.expectEqual(@as(usize, 0), rec.count(0, .warn));
    s.sweep(1100 + LATE_KEEP_MS);
    try t.expectEqual(std.meta.Tag(Out).warn, rec.last().kind);
    // 6. TTL 0 never expires.
    var s0 = try Store.init(t.allocator, .{ .emit = rec.emit() });
    defer s0.deinit();
    try s0.register(1, reg("a", true), 0);
    try s0.register(2, reg("b", true), 0);
    s0.deregister(2, 0);
    _ = try sendText(&s0, 1, "b", "x", 0, &idb);
    s0.sweep(std.math.maxInt(i64) / 2);
    try s0.register(3, reg("b", true), 0);
    const before = rec.count(3, .deliver);
    s0.flush(3, 0);
    try t.expectEqual(before + 1, rec.count(3, .deliver));
}

test "a message kept a week and never read leaves a tombstone, which its recipient's server acks once" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .ttl_ms = 1000, .emit = rec.emit() });
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try s.register(1, reg("Zenit", true), 0);
    try s.register(2, reg("Qq", true), 0);
    s.deregister(2, 0);
    var idb: [ID_LEN]u8 = undefined;
    const first = try a.dupe(u8, (try sendText(&s, 1, "Qq", "one", 100, &idb)).id);
    const second = try a.dupe(u8, (try sendText(&s, 1, "Qq", "two", 200, &idb)).id);
    s.sweep(1200);
    try t.expectEqual(@as(usize, 2), rec.count(1, .event));
    const W = LATE_KEEP_MS;
    s.sweep(1200 + W);
    // Its sender was told once, when nobody had read it in its time.
    try t.expectEqual(@as(usize, 2), rec.count(1, .event));
    // 1. Qq's server comes back: both tombstones ride its registration
    // answer, but not that of an older one, which would wake for them.
    try s.register(3, reg("Qq", true), 1300 + W);
    try t.expectEqual(@as(usize, 0), (try s.selfInfo(a, 3)).?.expired_while_away.len);
    s.deregister(3, 1300 + W);
    var qq = regSlow("Qq");
    qq.wakes_held = true;
    try s.register(3, qq, 1300 + W);
    try t.expectEqual(@as(usize, 2), (try s.selfInfo(a, 3)).?.expired_while_away.len);
    // 2. It hands the first notice and acks it; the second stays, in order.
    try t.expectEqual(@as(usize, 1), s.ack(3, &.{first}, 0));
    const left = (try s.selfInfo(a, 3)).?.expired_while_away;
    try t.expectEqual(@as(usize, 1), left.len);
    try t.expectEqualStrings(second, left[0].id);
    // 3. A restarted server (a new connection) is not told the acked one again.
    s.deregister(3, 1400 + W);
    try s.register(4, qq, 1500 + W);
    const now_left = (try s.selfInfo(a, 4)).?.expired_while_away;
    try t.expectEqual(@as(usize, 1), now_left.len);
    try t.expectEqualStrings(second, now_left[0].id);
    try t.expectEqual(@as(usize, 1), s.ack(4, &.{second}, 0));
    try t.expectEqual(@as(usize, 0), (try s.selfInfo(a, 4)).?.expired_while_away.len);
}

/// A context the wake rules count as large.
const LARGE = "{\"context_used_tokens\":600000}";

/// The mail `conn` was handed under `id`, newest first; null = never.
fn handed(rec: *const Rec, conn: u32, text: []const u8) ?Rec.Got {
    var i = rec.got.items.len;
    while (i > 0) {
        i -= 1;
        const g = rec.got.items[i];
        if (g.conn == conn and g.kind == .deliver and std.mem.eql(u8, g.text, text)) return g;
    }
    return null;
}

test "late mail: a message a dormant session never read wakes it when its time is up, with its text; nobody is told it expired" {
    var rec = Rec.init();
    defer rec.deinit();
    const H: i64 = 3_600_000;
    var s = try Store.init(t.allocator, .{ .ttl_ms = 6 * H, .emit = rec.emit() });
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try s.register(1, regSlow("hohenheim"), 0);
    var various = regSlow("various");
    various.wakes_held = true;
    various.facts = try std.json.parseFromSliceLeaky(std.json.Value, a, LARGE, .{});
    try s.register(2, various, 0);
    var idb: [ID_LEN]u8 = undefined;
    // 1. Silent for two hours: held, and the status line's re-registrations change nothing.
    const sent = 2 * H;
    const r = try sendText(&s, 1, "various", "the build is green", sent, &idb);
    try t.expectEqual(@as(?RefuseReason, .dormant), r.reason);
    s.sweep(sent + 6 * H - 1);
    try s.register(2, various, sent + 6 * H - 1);
    s.flush(2, sent + 6 * H - 1);
    try t.expectEqual(@as(usize, 1), rec.count(2, .deliver));
    // 2. Its time is up: the same message, now as a wake.
    s.sweep(sent + 6 * H);
    try t.expectEqual(@as(usize, 2), rec.count(2, .deliver));
    const woke = rec.last();
    try t.expectEqualStrings("the build is green", woke.text);
    try t.expectEqualStrings(r.id, woke.id);
    try t.expect(!woke.quiet);
    try t.expectEqual(6 * H, woke.age_ms);
    try t.expectEqual(@as(usize, 0), (try s.selfInfo(a, 2)).?.expired_while_away.len);
    // 3. Once: the server hands it, and that is the end of it.
    s.sweep(sent + 6 * H + 1000);
    try t.expectEqual(@as(usize, 2), rec.count(2, .deliver));
    try t.expectEqual(@as(usize, 1), s.ack(2, &.{r.id}, 0));
    s.sweep(sent + 13 * H);
    try t.expectEqual(@as(usize, 0), rec.count(1, .event));
}

test "late mail: quiet mail from another host wakes the idle session it waited for when its time is up" {
    var net: Net = undefined;
    try net.init(null);
    defer net.deinit();
    var kozze = regSlow("kozze");
    try net.mem.register(1, kozze, 0);
    kozze.address = "various";
    kozze.wakes_held = true;
    try net.hub.register(1, kozze, 0);
    try net.connect(0);
    try net.pump(0);
    var idb: [ID_LEN]u8 = undefined;
    // 1. Its turn ended, then the message came: held as its sender asked.
    _ = try net.mem.send(1, .{ .req = 1, .to = "hub/various", .text = "for later", .quiet = true }, 100, &idb);
    try net.pump(100);
    try t.expectEqual(PeerOutcome.queued_slow, (lastOf(&net.mem_rec, 1, .reply) orelse return error.TestUnexpectedResult).outcome);
    try t.expect((handed(&net.hub_rec, 1, "for later") orelse return error.TestUnexpectedResult).quiet);
    // 2. A whole TTL without a turn: it wakes, and the sender hears of no expiry.
    net.hub.sweep(100 + 10_000);
    try net.pump(100 + 10_000);
    try t.expect(!(handed(&net.hub_rec, 1, "for later") orelse return error.TestUnexpectedResult).quiet);
    try t.expectEqual(@as(usize, 0), net.mem_rec.count(1, .event));
}

/// A client of today: it takes slow mail, and a held message again as a wake.
fn regHeld(address: []const u8) RegisterReq {
    var r = regSlow(address);
    r.wakes_held = true;
    return r;
}

test "late mail: of two held messages the one that was read is over; a restarted server gets the other, and is woken by it" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .ttl_ms = 1000, .emit = rec.emit() });
    defer s.deinit();
    try s.register(1, regSlow("zenit"), 0);
    try s.register(2, regHeld("qq"), 0);
    var idb: [ID_LEN]u8 = undefined;
    _ = try s.send(1, .{ .to = "qq", .text = "read", .quiet = true }, 100, &idb);
    try t.expectEqual(@as(usize, 1), s.ack(2, &.{&idb}, 0));
    _ = try s.send(1, .{ .to = "qq", .text = "held", .quiet = true }, 200, &idb);
    // 1. Its server starts again: the held one is there, and still slow mail.
    s.deregister(2, 300);
    try s.register(3, regHeld("qq"), 400);
    s.flush(3, 400);
    try t.expect(handed(&rec, 3, "read") == null);
    try t.expect((handed(&rec, 3, "held") orelse return error.TestUnexpectedResult).quiet);
    // 2. Its time runs on from when it was sent.
    s.sweep(1199);
    try t.expect((handed(&rec, 3, "held") orelse return error.TestUnexpectedResult).quiet);
    s.sweep(1200);
    try t.expect(!(handed(&rec, 3, "held") orelse return error.TestUnexpectedResult).quiet);
    try t.expectEqual(@as(usize, 2), rec.count(3, .deliver));
    try t.expectEqual(@as(usize, 0), rec.count(1, .event));
}

test "late mail: what the loop cap held, and a list's quiet copies, wake each recipient at the end of their time" {
    var rec = Rec.init();
    defer rec.deinit();
    const TTL: i64 = 3_600_000;
    var s = try Store.init(t.allocator, .{ .ttl_ms = TTL, .emit = rec.emit() });
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try s.register(1, regSlow("carol"), 0);
    try s.register(2, regHeld("dave"), 0);
    try s.register(3, regHeld("erin"), 0);
    var idb: [ID_LEN]u8 = undefined;
    var pb: [16]u8 = undefined;
    for (0..peerwake.LOOP_WAKES_MAX) |i| {
        _ = try sendText(&s, 1, "dave", try std.fmt.bufPrint(&pb, "ping {d}", .{i}), 1000, &idb);
        try t.expectEqual(@as(usize, 1), s.ack(2, &.{&idb}, 0));
    }
    try t.expectEqual(@as(?RefuseReason, .loop_limited), (try sendText(&s, 1, "dave", "one too many", 2000, &idb)).reason);
    const m = try s.sendMany(arena.allocator(), 1, .{ .to_list = &.{ "dave", "erin" }, .text = "all", .quiet = true }, 2000, &idb);
    for (m.results) |r| try t.expectEqual(PeerOutcome.queued_slow, r.outcome);
    // Erin reads hers, dave neither: only he is woken.
    try t.expectEqual(@as(usize, 1), s.ack(3, &.{m.id}, 0));
    s.sweep(2000 + TTL);
    for ([_][]const u8{ "one too many", "all" }) |text| try t.expect(!(handed(&rec, 2, text) orelse return error.TestUnexpectedResult).quiet);
    try t.expectEqual(@as(usize, 1), rec.count(3, .deliver));
    try t.expectEqual(@as(usize, 0), rec.count(1, .event));
}

test "late mail: with nobody there the sender hears it once, and the text waits a week, through a daemon restart" {
    var td = pathz.TempDir.make("peermail-late") orelse return error.SkipZigTest;
    defer td.remove();
    var rec = Rec.init();
    defer rec.deinit();
    var idb: [ID_LEN]u8 = undefined;
    const DAY: i64 = 24 * 3_600_000;
    const TTL: i64 = DAY / 4;
    {
        var s = try Store.init(t.allocator, .{ .dir = td.path(), .ttl_ms = TTL, .emit = rec.emit() });
        defer s.deinit();
        s.load(0);
        try s.register(1, regSlow("zenit"), 0);
        try s.register(2, regHeld("qq"), 0);
        s.deregister(2, 0);
        try t.expectEqual(PeerOutcome.queued, (try sendText(&s, 1, "qq", "the disk is full", 0, &idb)).outcome);
        s.sweep(TTL);
        s.sweep(TTL + 1000);
        try t.expectEqual(@as(usize, 1), rec.count(1, .event));
        const ev = lastOf(&rec, 1, .event) orelse return error.TestUnexpectedResult;
        try t.expectEqual(PeerOutcome.expired, ev.outcome);
        try t.expectEqualStrings(&idb, ev.id);
        try t.expect(ev.kept);
        try t.expectEqual(@as(usize, 1), s.ack(1, &.{ev.id}, 0));
    }
    var s = try Store.init(t.allocator, .{ .dir = td.path(), .ttl_ms = TTL, .emit = rec.emit() });
    defer s.deinit();
    s.load(2 * DAY);
    s.sweep(2 * DAY);
    try s.register(3, regSlow("zenit"), 2 * DAY);
    s.flush(3, 2 * DAY);
    // 1. qq comes back two days later: the text, for its first turn, not as a wake.
    try s.register(4, regHeld("qq"), 2 * DAY);
    s.flush(4, 2 * DAY);
    s.sweep(2 * DAY + TTL - 1);
    try t.expectEqual(@as(usize, 1), rec.count(4, .deliver));
    try t.expect((handed(&rec, 4, "the disk is full") orelse return error.TestUnexpectedResult).quiet);
    // 2. A whole TTL and no turn: then it wakes, once.
    s.sweep(2 * DAY + TTL);
    s.sweep(2 * DAY + 2 * TTL);
    try t.expectEqual(@as(usize, 2), rec.count(4, .deliver));
    try t.expect(!(handed(&rec, 4, "the disk is full") orelse return error.TestUnexpectedResult).quiet);
    try t.expectEqual(@as(usize, 1), s.ack(4, &.{&idb}, 0));
    // 3. Zenit's next server heard nothing of all this.
    try t.expectEqual(@as(usize, 0), rec.count(3, .event));
}

test "late mail: a session nothing is pushed into keeps its mail, and its sender hears that it is unread" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .ttl_ms = 1000, .emit = rec.emit() });
    defer s.deinit();
    try s.register(1, regSlow("zenit"), 0);
    var qq = regHeld("qq");
    qq.armed = false;
    try s.register(2, qq, 0);
    var idb: [ID_LEN]u8 = undefined;
    try t.expect((try sendText(&s, 1, "qq", "later", 0, &idb)).to_polls);
    s.sweep(1000);
    try t.expect((lastOf(&rec, 1, .event) orelse return error.TestUnexpectedResult).kept);
    s.sweep(5000);
    try t.expectEqual(@as(usize, 1), rec.count(1, .event));
    // Its next turn, whenever it comes, hands what its server holds.
    try t.expectEqual(@as(usize, 1), s.ack(2, &.{&idb}, 0));
}

test "late mail: an older server is woken by the message under a new id; its sender knows it by the first" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .ttl_ms = 1000, .emit = rec.emit() });
    defer s.deinit();
    try s.register(1, regSlow("zenit"), 0);
    try s.register(2, regSlow("qq"), 0);
    var idb: [ID_LEN]u8 = undefined;
    for ([_][]const u8{ "one", "two", "three" }) |text| {
        _ = try s.send(1, .{ .to = "qq", .text = text, .quiet = true }, 0, &idb);
        s.sweep(1000);
        const woke = handed(&rec, 2, text) orelse return error.TestUnexpectedResult;
        try t.expect(!woke.quiet);
        try t.expect(!std.mem.eql(u8, &idb, woke.id));
        // It is over once either copy is handed: this server holds both.
        if (std.mem.eql(u8, text, "one")) try t.expectEqual(@as(usize, 1), s.ack(2, &.{woke.id}, 0));
        if (std.mem.eql(u8, text, "two")) try t.expectEqual(@as(usize, 1), s.ack(2, &.{&idb}, 0));
    }
    // Neither: a server that does not take its mail. The sender hears of it.
    s.sweep(1999);
    try t.expectEqual(@as(usize, 0), rec.count(1, .event));
    s.sweep(2000);
    const ev = lastOf(&rec, 1, .event) orelse return error.TestUnexpectedResult;
    try t.expectEqualStrings(&idb, ev.id);
    try t.expect(ev.kept);
}

test "late mail: a full mailbox drops what is past its time first" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .ttl_ms = 1000, .emit = rec.emit() });
    defer s.deinit();
    try s.register(1, regSlow("zenit"), 0);
    try s.register(2, regHeld("qq"), 0);
    s.deregister(2, 0);
    var idb: [ID_LEN]u8 = undefined;
    var pb: [16]u8 = undefined;
    for (0..PEER_MAIL_MAX) |i| _ = try sendText(&s, 1, "qq", try std.fmt.bufPrint(&pb, "mail {d}", .{i}), 0, &idb);
    try t.expectEqual(@as(?RefuseReason, .mailbox_full), (try sendText(&s, 1, "qq", "new", 999, &idb)).reason);
    s.sweep(1000);
    try t.expectEqual(PeerOutcome.queued, (try sendText(&s, 1, "qq", "new", 1000, &idb)).outcome);
    try s.register(3, regHeld("qq"), 1001);
    s.flush(3, 1001);
    try t.expectEqual(@as(usize, PEER_MAIL_MAX), rec.count(3, .deliver));
    try t.expect(handed(&rec, 3, "mail 0") == null);
    try t.expect(handed(&rec, 3, "new") != null);
}

test "one list message is several items under one id, and all of them survive a daemon restart" {
    var td = pathz.TempDir.make("peermail-list") orelse return error.SkipZigTest;
    defer td.remove();
    var rec = Rec.init();
    defer rec.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var idb: [ID_LEN]u8 = undefined;
    const opts: Options = .{ .dir = td.path(), .host = "hub", .ttl_ms = 1000, .hub = true, .domains = &.{"box"}, .emit = rec.emit() };
    {
        var s = try Store.init(t.allocator, opts);
        defer s.deinit();
        s.load(0);
        try s.register(1, regSlow("zenit"), 0);
        for ([_]u32{ 2, 3 }, [_][]const u8{ "qq", "rr" }) |conn, name| {
            try s.register(conn, regHeld(name), 0);
            s.deregister(conn, 0);
        }
        // 1. The mail of two peers of a host that cannot be reached now.
        s.linkUp("box", HUB_LINK, .{ .slow = true }, 0, 0);
        s.connGone(HUB_LINK, 0);
        _ = try s.sendMany(arena.allocator(), 1, .{ .to_list = &.{ "box/a", "box/b" }, .text = "both" }, 500, &idb);
        try t.expectEqual(@as(usize, 2), s.routeNamed("box").?.box.items.items.len);
        // 2. What became of one message to two others, whose sender left.
        _ = try s.sendMany(arena.allocator(), 1, .{ .to_list = &.{ "qq", "rr" }, .text = "news" }, 0, &idb);
        s.deregister(1, 1);
        s.sweep(1000);
    }
    var s = try Store.init(t.allocator, opts);
    defer s.deinit();
    s.load(1100);
    try t.expectEqual(@as(usize, 2), s.routeNamed("box").?.box.items.items.len);
    try s.register(4, regSlow("zenit"), 1100);
    s.flush(4, 1100);
    try t.expectEqual(@as(usize, 2), rec.count(4, .event));
}

test "a mailbox file of 0.2.6 is read as it was written: held mail wakes, waiting mail waits" {
    var td = pathz.TempDir.make("peermail-old") orelse return error.SkipZigTest;
    defer td.remove();
    var pbuf: [4096]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&pbuf, "{s}/qq" ++ FILE_EXT, .{td.path()}, 0);
    try atomicwrite.writeFileExact(path,
        \\{"kind":"message","id":"m-aaaaaaaa","from":{"address":"zenit","host":"h","cwd":"/w","app":"claude-code","pid":42,"alias":"zenit"},"to":"qq","sent_ms":1000,"text":"held","queued":false,"outcome":"expired","queued_ms":0,"owner":"","to_alias":"","quiet":true}
        \\{"kind":"message","id":"m-bbbbbbbb","from":{"address":"zenit","host":"h","cwd":"/w","app":"claude-code","pid":42,"alias":"zenit"},"to":"qq","sent_ms":1500,"text":"fresh","queued":true,"outcome":"expired","queued_ms":0,"owner":"","to_alias":"","quiet":true}
        \\
    , 0o600);
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .dir = td.path(), .ttl_ms = 1000, .emit = rec.emit() });
    defer s.deinit();
    s.load(1900);
    try s.register(1, regHeld("qq"), 1900);
    s.flush(1, 1900);
    s.sweep(2000);
    try t.expect(!(handed(&rec, 1, "held") orelse return error.TestUnexpectedResult).quiet);
    try t.expect((handed(&rec, 1, "fresh") orelse return error.TestUnexpectedResult).quiet);
}

test "an ack reaches the mailbox its items were pushed from: a claimant under an anon address is pushed none of the owner's" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .emit = rec.emit() });
    defer s.deinit();
    var idb: [ID_LEN]u8 = undefined;
    try s.register(1, reg("Zenit", true), 0);
    try s.register(2, reg("Qq", true), 0);
    const id = try t.allocator.dupe(u8, (try sendText(&s, 1, "Qq", "hello", 100, &idb)).id);
    defer t.allocator.free(id);
    // 1. A restarted server registers Qq while the old one still lives:
    // it gets an anon address and none of Qq's mail, so it can ack none.
    try s.register(3, reg("Qq", true), 200);
    s.flush(3, 200);
    try t.expectEqual(@as(usize, 0), rec.count(3, .deliver));
    try t.expectEqual(@as(usize, 0), s.ack(3, &.{id}, 0));
    // 2. The old one leaves without acking: the next server of Qq gets the
    // message again, and its ack (on the address it was pushed from) holds.
    s.deregister(2, 300);
    s.deregister(3, 300);
    try s.register(4, reg("Qq", true), 400);
    s.flush(4, 400);
    try t.expectEqual(@as(usize, 1), rec.count(4, .deliver));
    try t.expectEqual(@as(usize, 1), s.ack(4, &.{id}, 0));
    s.deregister(4, 500);
    try s.register(5, reg("Qq", true), 600);
    s.flush(5, 600);
    try t.expectEqual(@as(usize, 0), rec.count(5, .deliver));
}

/// Whether `s` lists `address` at `now`.
fn listsAddress(s: *Store, address: []const u8, now: i64) !bool {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    for (try s.list(arena.allocator(), now)) |p| if (std.mem.eql(u8, p.address, address)) return true;
    return false;
}

test "gone mailboxes holding nothing are forgotten: after the TTL, a week with a subject, never while mail waits" {
    var td = pathz.TempDir.make("peermail-prune") orelse return error.SkipZigTest;
    defer td.remove();
    var rec = Rec.init();
    defer rec.deinit();
    var idb: [ID_LEN]u8 = undefined;
    {
        var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .ttl_ms = 1000, .emit = rec.emit() });
        defer s.deinit();
        s.load(0);
        try s.register(1, reg("Live", true), 0);
        try s.register(2, reg("Empty", true), 0);
        try s.register(3, reg("Titled", true), 0);
        try s.register(4, reg("Mail", true), 0);
        try s.setSubject("Titled", "Proteus");
        s.deregister(2, 100);
        s.deregister(3, 100);
        s.deregister(4, 100);
        _ = try sendText(&s, 1, "Mail", "waiting", 150, &idb);
        // 1. Within the TTL everything stays.
        s.sweep(1099);
        try t.expect(try listsAddress(&s, "Empty", 1099));
        // 2. Past it the empty one goes, files and all; the live one never.
        s.sweep(1100);
        try t.expect(!try listsAddress(&s, "Empty", 1100));
        try t.expect(try listsAddress(&s, "Live", 1100));
        try t.expect(try listsAddress(&s, "Titled", 1100));
        // 3. The waiting message holds Mail, also past its own time.
        s.sweep(1150);
        s.sweep(2150);
        try t.expect(try listsAddress(&s, "Mail", 2150));
        // 4. A subject keeps its mailbox for a week.
        s.sweep(100 + GONE_SUBJECT_KEEP_MS - 1);
        try t.expect(try listsAddress(&s, "Titled", 100 + GONE_SUBJECT_KEEP_MS - 1));
        // 5. The forgotten address comes back on its next registration.
        try s.register(5, reg("Empty", true), 3000);
        try t.expect(try listsAddress(&s, "Empty", 3000));
        s.deregister(5, 3000);
    }
    // 6. A restart keeps when each server left. It starts no new time, but
    // forgets nothing for a moment either: every session looks gone then.
    var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .ttl_ms = 1000, .emit = rec.emit() });
    defer s.deinit();
    s.load(10_000);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try t.expect(try listsAddress(&s, "Empty", 10_000));
    for (try s.list(arena.allocator(), 10_000)) |p| if (std.mem.eql(u8, p.address, "Empty")) try t.expectEqual(@as(i64, 3000), p.last_seen_ms);
    s.sweep(10_999);
    try t.expect(try listsAddress(&s, "Empty", 10_999));
    try t.expect(try listsAddress(&s, "Titled", 10_999));
    s.sweep(11_000);
    try t.expect(!try listsAddress(&s, "Empty", 11_000));
    try t.expect(try listsAddress(&s, "Titled", 11_000));
    try t.expect(try listsAddress(&s, "Mail", 11_000));
    const titled = 100 + GONE_SUBJECT_KEEP_MS;
    s.sweep(titled - 1);
    try t.expect(try listsAddress(&s, "Titled", titled - 1));
    s.sweep(titled);
    try t.expect(!try listsAddress(&s, "Titled", titled));
    const week = 10_000 + GONE_SUBJECT_KEEP_MS;
    s.sweep(week);
    // 7. After its week the message goes; its tombstone holds Mail one TTL more.
    try t.expect(try listsAddress(&s, "Mail", week));
    s.sweep(week + 1000);
    try t.expect(!try listsAddress(&s, "Mail", week + 1000));
}

test "a daemon that starts every day forgets what is gone for a week all the same" {
    var td = pathz.TempDir.make("peermail-restarts") orelse return error.SkipZigTest;
    defer td.remove();
    var rec = Rec.init();
    defer rec.deinit();
    const day: i64 = 24 * 3_600_000;
    const opts: Options = .{ .dir = td.path(), .host = "h", .ttl_ms = 6 * 3_600_000, .emit = rec.emit() };
    {
        var s = try Store.init(t.allocator, opts);
        defer s.deinit();
        s.load(0);
        for ([_][]const u8{ "Gone", "Stays" }, 1..) |name, conn| {
            try s.register(@intCast(conn), reg(name, true), 100);
            try s.setSubject(name, name);
        }
        s.deregister(1, 200);
        // Stays runs on for days; then the computer loses power.
        s.sweep(4 * day);
    }
    var n: i64 = 5;
    while (n <= 6) : (n += 1) {
        var s = try Store.init(t.allocator, opts);
        defer s.deinit();
        s.load(n * day);
        s.sweep(n * day + LOAD_GRACE_MS);
        try t.expect(try listsAddress(&s, "Gone", n * day));
    }
    var s = try Store.init(t.allocator, opts);
    defer s.deinit();
    s.load(8 * day);
    s.sweep(8 * day + LOAD_GRACE_MS - 1);
    try t.expect(try listsAddress(&s, "Gone", 8 * day));
    s.sweep(8 * day + LOAD_GRACE_MS);
    try t.expect(!try listsAddress(&s, "Gone", 8 * day + LOAD_GRACE_MS));
    try t.expect(try listsAddress(&s, "Stays", 8 * day + LOAD_GRACE_MS));
}

test "durable mailboxes survive a restart: append, compaction on ack, unreadable lines skipped" {
    var td = pathz.TempDir.make("peermail") orelse return error.SkipZigTest;
    defer td.remove();
    var rec = Rec.init();
    defer rec.deinit();
    var idb: [ID_LEN]u8 = undefined;
    var first_id: [ID_LEN]u8 = undefined;
    {
        var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .emit = rec.emit() });
        defer s.deinit();
        try s.register(1, reg("Zenit", true), 0);
        try s.register(2, reg("Qq", true), 0);
        try s.register(5, reg("Idle", true), 0);
        s.deregister(2, 0);
        const a = try s.send(1, .{ .to = "Qq", .text = "first \"quoted\"\nline", .reply_to = "m-00000000" }, 10, &idb);
        @memcpy(&first_id, a.id);
        _ = try sendText(&s, 1, "Qq", "second", 20, &idb);
        _ = try sendText(&s, 1, "Qq", "third", 30, &idb);
        // Ack one: the file is rewritten without it.
        try s.register(3, reg("Qq", true), 40);
        s.flush(3, 40);
        try t.expectEqual(@as(usize, 1), s.ack(3, &.{&first_id}, 0));
    }
    // A corrupt line and a foreign file do not stop the load.
    {
        var pbuf: [256]u8 = undefined;
        const p = try std.fmt.bufPrintSentinel(&pbuf, "{s}/Qq.jsonl", .{td.path()}, 0);
        const fd = c.open(p, c.O_WRONLY | c.O_APPEND);
        try t.expect(fd >= 0);
        _ = c.write(fd, "{not json\n", 10);
        _ = c.close(fd);
        const q = try std.fmt.bufPrintSentinel(&pbuf, "{s}/bad name.jsonl", .{td.path()}, 0);
        _ = c.close(c.open(q, c.O_WRONLY | c.O_CREAT, @as(c_uint, 0o600)));
    }
    var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .emit = rec.emit() });
    defer s.deinit();
    const warns_before = rec.count(0, .warn);
    s.load(0);
    try t.expectEqual(warns_before + 2, rec.count(0, .warn));
    // Known after restart: Qq (mail), Idle (registered, no mail), Zenit.
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const peers = try s.list(arena.allocator(), 0);
    try t.expectEqual(@as(usize, 3), peers.len);
    try s.register(7, reg("Zenit", true), 50);
    try t.expectEqual(PeerOutcome.queued, (try sendText(&s, 7, "Idle", "x", 50, &idb)).outcome);
    try s.register(8, reg("Qq", true), 100);
    s.flush(8, 100);
    var got: std.ArrayList([]const u8) = .empty;
    defer got.deinit(t.allocator);
    for (rec.got.items) |g| if (g.conn == 8 and g.kind == .deliver) try got.append(t.allocator, g.text);
    try t.expectEqual(@as(usize, 2), got.items.len);
    try t.expectEqualStrings("second", got.items[0]);
    try t.expectEqualStrings("third", got.items[1]);
}

test "subject: set by a registration, kept across re-registrations, a new server and a broker restart; cleared; refused" {
    var td = pathz.TempDir.make("peermail-subject") orelse return error.SkipZigTest;
    defer td.remove();
    var rec = Rec.init();
    defer rec.deinit();
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var idb: [ID_LEN]u8 = undefined;
    {
        var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .emit = rec.emit() });
        defer s.deinit();
        // 1. A registration carrying a subject sets it; the list shows it.
        var r = reg("Arcana", true);
        r.subject = "template links";
        try s.register(1, r, 0);
        try s.register(2, reg("bob", true), 0);
        const gen = s.roster_gen;
        try t.expectEqualStrings("template links", (listed(&s, a, "Arcana") orelse return error.TestUnexpectedResult).subject);
        // 2. A presence re-registration without one (null) keeps it.
        var upd = reg("Arcana", true);
        upd.state = .working;
        try s.register(1, upd, 10);
        try t.expectEqualStrings("template links", s.subjectOf("Arcana"));
        try t.expectEqual(gen, s.roster_gen);
        // 3. A message from Arcana carries it.
        _ = try sendText(&s, 1, "bob", "hi", 20, &idb);
        try t.expectEqualStrings("template links", rec.last().sender_subject);
        // 4. The server stops: the offline address keeps it; the next
        // server registers without one and finds it.
        s.deregister(1, 30);
        try t.expectEqualStrings("template links", (listed(&s, a, "Arcana") orelse return error.TestUnexpectedResult).subject);
        try s.register(3, reg("Arcana", true), 40);
        try t.expectEqualStrings("template links", (listed(&s, a, "Arcana") orelse return error.TestUnexpectedResult).subject);
        // 5. Refused subjects change nothing: too long, a control
        // character (C0 or C1), not UTF-8; an unknown address.
        try t.expectError(error.SubjectTooLong, s.setSubject("Arcana", &@as([(SUBJECT_MAX + 1):0]u8, @splat('x'))));
        try t.expectError(error.SubjectNotText, s.setSubject("Arcana", "two\nlines"));
        try t.expectError(error.SubjectNotText, s.setSubject("Arcana", "\xc2\x85"));
        try t.expectError(error.SubjectNotText, s.setSubject("Arcana", "\xff"));
        try checkSubject(&@as([SUBJECT_MAX:0]u8, @splat('x')));
        try checkSubject("caf\u{e9} \u{1f600}");
        var bad = reg("Arcana", true);
        bad.subject = "tab\there";
        try s.register(3, bad, 45);
        try t.expectEqualStrings("template links", s.subjectOf("Arcana"));
        try t.expectError(error.UnknownAddress, s.setSubject("nobody", "x"));
        // 6. Set by address (the CLI's --name, a pane's peer), persisted.
        try s.setSubject("bob", "reviewing");
        try t.expect(s.roster_gen != gen);
    }
    // 7. A broker restart loads both from the state directory; an empty
    // subject clears one, file and all.
    {
        var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .emit = rec.emit() });
        defer s.deinit();
        s.load(0);
        try t.expectEqualStrings("template links", s.subjectOf("Arcana"));
        try t.expectEqualStrings("reviewing", (listed(&s, a, "bob") orelse return error.TestUnexpectedResult).subject);
        try s.register(1, .{ .address = "Arcana", .durable = true, .subject = "" }, 50);
        try t.expectEqualStrings("", s.subjectOf("Arcana"));
    }
    {
        var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .emit = rec.emit() });
        defer s.deinit();
        s.load(0);
        try t.expectEqualStrings("", s.subjectOf("Arcana"));
        try t.expectEqualStrings("reviewing", s.subjectOf("bob"));
    }
    // 8. A non-durable anon peer has one for its lifetime only.
    {
        var s = try Store.init(t.allocator, .{ .host = "h", .emit = rec.emit() });
        defer s.deinit();
        try s.register(1, .{ .subject = "scratch" }, 0);
        const anon = try a.dupe(u8, s.addressOf(1).?);
        try t.expectEqualStrings("scratch", s.subjectOf(anon));
        s.deregister(1, 10);
        try t.expectEqualStrings("", s.subjectOf(anon));
        try t.expectError(error.UnknownAddress, s.setSubject(anon, "x"));
    }
}

test "federation: a peer's subject crosses the hub with its presence and its mail" {
    var net: Net = undefined;
    try net.init(null);
    defer net.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = reg("alice", true);
    r.subject = "relay work";
    try net.mem.register(1, r, 0);
    try net.hub.register(1, reg("Zenit", true), 0);
    try net.connect(100);
    try net.pump(100);
    // 1. The hub lists box/alice with her subject.
    try t.expectEqualStrings("relay work", (listed(&net.hub, a, "box/alice") orelse return error.TestUnexpectedResult).subject);
    // 2. Her mail delivered on the hub carries it.
    var idb: [ID_LEN]u8 = undefined;
    _ = try net.mem.send(1, .{ .to = "hub/Zenit", .text = "hi" }, 200, &idb);
    try net.pump(200);
    try t.expectEqualStrings("relay work", (lastOf(&net.hub_rec, 1, .deliver) orelse return error.TestUnexpectedResult).sender_subject);
    // 3. Cleared on her host: the next presence relay clears it on the hub.
    try net.mem.setSubject("alice", "");
    try net.pump(300);
    try t.expectEqualStrings("", (listed(&net.hub, a, "box/alice") orelse return error.TestUnexpectedResult).subject);
}

test "notes: a live peer's own, trimmed, refused too long or multi-line, stale after NOTE_STALE_MS, gone with its server, in its mail's header" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .emit = rec.emit() });
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try s.register(1, regSlow("zenit"), 0);
    try s.register(2, regSlow("qq"), 0);
    const note = "landing M015; holding the zenit-cms push";
    // 1. Set, trimmed: the list shows it with when it was set.
    try s.setNote("zenit", "  " ++ note ++ " \n", 1000);
    const l = listedAt(&s, a, "zenit", 2000) orelse return error.TestUnexpectedResult;
    try t.expectEqualStrings(note, l.note);
    try t.expectEqual(@as(i64, 1000), l.note_ms);
    try t.expectEqualStrings("", (listedAt(&s, a, "qq", 2000) orelse return error.TestUnexpectedResult).note);
    // 2. Its mail carries it to the recipient, beside its subject.
    var idb: [ID_LEN]u8 = undefined;
    _ = try sendText(&s, 1, "qq", "is the push yours?", 3000, &idb);
    try t.expectEqualStrings(note, rec.last().sender_note);
    // 3. Refused: too long, a newline or a tab inside; nothing changes.
    try t.expectError(error.NoteTooLong, s.setNote("zenit", &@as([(NOTE_MAX + 1):0]u8, @splat('x')), 4000));
    try t.expectError(error.NoteNotText, s.setNote("zenit", "two\nlines", 4000));
    try t.expectError(error.NoteNotText, s.setNote("zenit", "tab\there", 4000));
    try t.expectEqualStrings(&@as([NOTE_MAX:0]u8, @splat('x')), try checkNote(&@as([NOTE_MAX:0]u8, @splat('x'))));
    try t.expectEqualStrings(note, s.noteOf("zenit", 4000));
    // 4. Stale after NOTE_STALE_MS without being set again: hidden from the
    // list and from headers; setting it again (unchanged) restarts it.
    try t.expectEqualStrings(note, s.noteOf("zenit", 1000 + NOTE_STALE_MS));
    const late = 1000 + NOTE_STALE_MS + 1;
    try t.expectEqualStrings("", (listedAt(&s, a, "zenit", late) orelse return error.TestUnexpectedResult).note);
    try t.expectEqual(@as(i64, 0), (listedAt(&s, a, "zenit", late) orelse return error.TestUnexpectedResult).note_ms);
    _ = try sendText(&s, 1, "qq", "still?", late, &idb);
    try t.expectEqualStrings("", rec.last().sender_note);
    try s.setNote("zenit", note, late);
    try t.expectEqualStrings(note, s.noteOf("zenit", late + 1));
    // 5. Cleared with "".
    try s.setNote("zenit", "", late + 2);
    try t.expectEqualStrings("", s.noteOf("zenit", late + 3));
    // 6. Only a live peer has one: gone with its server, and a durable
    // address with no live server (or an unknown one) cannot take one.
    try s.setNote("zenit", note, late + 4);
    s.deregister(1, late + 5);
    try t.expectEqualStrings("", s.noteOf("zenit", late + 5));
    try t.expectError(error.NotLive, s.setNote("zenit", "back?", late + 6));
    try t.expectError(error.NotLive, s.setNote("nobody", "x", late + 6));
    try s.register(3, regSlow("zenit"), late + 7);
    try t.expectEqualStrings("", (listedAt(&s, a, "zenit", late + 7) orelse return error.TestUnexpectedResult).note);
}

test "federation: a peer's note crosses the hub as an age, goes stale on the hub's own clock, and rides its mail" {
    var net: Net = undefined;
    try net.init(null);
    defer net.deinit();
    // The member's clock runs an hour ahead: only ages cross.
    net.skew = 3_600_000;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try net.hub.register(1, regSlow("Zenit"), 0);
    try net.mem.register(1, regSlow("bob"), net.skew);
    try net.connect(100);
    try net.pump(100);
    // 1. Set on bob's host: the hub lists it, set "now" on its own clock.
    try net.mem.setNote("bob", "waiting on zenit's review", 200 + net.skew);
    try net.pump(200);
    const h = listedAt(&net.hub, a, "box/bob", 200) orelse return error.TestUnexpectedResult;
    try t.expectEqualStrings("waiting on zenit's review", h.note);
    try t.expectEqual(@as(i64, 200), h.note_ms);
    // 2. His mail delivered on the hub carries it.
    var idb: [ID_LEN]u8 = undefined;
    _ = try net.mem.send(1, .{ .to = "hub/Zenit", .text = "ready?" }, 300 + net.skew, &idb);
    try net.pump(300);
    try t.expectEqualStrings("waiting on zenit's review", (lastOf(&net.hub_rec, 1, .deliver) orelse return error.TestUnexpectedResult).sender_note);
    // 3. Stale on the hub without any further presence.
    try t.expectEqualStrings("", (listedAt(&net.hub, a, "box/bob", 200 + NOTE_STALE_MS + 1) orelse return error.TestUnexpectedResult).note);
    // 4. Cleared on his host, then gone with his server: the hub follows.
    try net.mem.setNote("bob", "", 400 + net.skew);
    try net.pump(400);
    try t.expectEqualStrings("", (listedAt(&net.hub, a, "box/bob", 400) orelse return error.TestUnexpectedResult).note);
    try net.mem.setNote("bob", "landing it", 500 + net.skew);
    try net.pump(500);
    try t.expectEqualStrings("landing it", (listedAt(&net.hub, a, "box/bob", 500) orelse return error.TestUnexpectedResult).note);
    net.mem.deregister(1, 600 + net.skew);
    try net.pump(600);
    try t.expectEqualStrings("", (listedAt(&net.hub, a, "box/bob", 600) orelse return error.TestUnexpectedResult).note);
}

/// A current server in the pane session whose origin id starts `hex8`.
fn regPane(comptime hex8: []const u8) RegisterReq {
    return regSlow(peeraddr.PANE_PREFIX ++ hex8);
}

test "aliases: a session without a name goes by its first title, which is no subject; a live holder forces a suffix; the same address keeps it" {
    var td = pathz.TempDir.make("peermail-alias") orelse return error.SkipZigTest;
    defer td.remove();
    var rec = Rec.init();
    defer rec.deinit();
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var idb: [ID_LEN]u8 = undefined;
    {
        var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .emit = rec.emit() });
        defer s.deinit();
        // 1. A pane peer offered its session's title (by the daemon, no GUI
        // involved): the slug is its alias. What it is about is its
        // user's to say.
        try s.register(1, regPane("00000001"), 0);
        try t.expectEqualStrings("", s.aliasOf("p-00000001"));
        try s.offerNames("p-00000001", .{ .title = "Zenit" }, 0);
        try t.expectEqualStrings("zenit", s.aliasOf("p-00000001"));
        try t.expectEqualStrings("", s.subjectOf("p-00000001"));
        try t.expectEqualStrings("zenit", (try s.selfInfo(a, 1)).?.alias);
        try t.expectEqualStrings("zenit", (listed(&s, a, "p-00000001") orelse return error.TestUnexpectedResult).alias);
        // 2. A second LIVE session of the same title: zenit-1, then zenit-2.
        try s.register(2, regPane("00000002"), 0);
        try s.offerNames("p-00000002", .{ .title = "zenit" }, 0);
        try t.expectEqualStrings("zenit-1", s.aliasOf("p-00000002"));
        try s.register(5, regPane("00000005"), 0);
        try s.offerNames("p-00000005", .{ .title = "ZENIT!" }, 0);
        try t.expectEqualStrings("zenit-2", s.aliasOf("p-00000005"));
        // 3. A later title moves neither the alias nor the subject.
        try s.setSubject("p-00000001", "template links");
        try s.offerNames("p-00000001", .{ .title = "Other" }, 10);
        try t.expectEqualStrings("zenit", s.aliasOf("p-00000001"));
        try t.expectEqualStrings("template links", s.subjectOf("p-00000001"));
        // 4. Mail by alias (its slug finds it too), stamped with the sender's alias.
        try t.expectEqual(PeerOutcome.delivered, (try sendText(&s, 2, "zenit", "hi", 20, &idb)).outcome);
        try t.expectEqualStrings("p-00000002", rec.last().from);
        try t.expectEqualStrings("zenit-1", rec.last().from_alias);
        try t.expectEqual(PeerOutcome.delivered, (try sendText(&s, 2, "Zenit", "hi", 21, &idb)).outcome);
        try t.expectEqualStrings("p-00000001", rec.last().to);
        try t.expectEqual(@as(?RefuseReason, .self), (try sendText(&s, 2, "zenit-1", "me", 22, &idb)).reason);
        // 5. The same address on a new connection (a reconnect, /mcp) keeps it.
        s.deregister(1, 30);
        try s.register(3, regPane("00000001"), 40);
        try s.offerNames("p-00000001", .{ .title = "Zenit" }, 40);
        try t.expectEqualStrings("zenit", s.aliasOf("p-00000001"));
        try t.expectEqualStrings("zenit-1", s.aliasOf("p-00000002"));
        // 6. A title whose slug reads as an address gives no alias of its
        // own: the working directory's (`/w`) stands in.
        try s.register(4, regPane("00000004"), 50);
        try s.offerNames("p-00000004", .{ .title = "p-dead" }, 50);
        try t.expectEqualStrings("w", s.aliasOf("p-00000004"));
    }
    // 7. A broker restart: the aliases and where they came from come back.
    {
        var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .emit = rec.emit() });
        defer s.deinit();
        s.load(0);
        try t.expectEqualStrings("zenit", s.aliasOf("p-00000001"));
        try t.expectEqualStrings("zenit-1", s.aliasOf("p-00000002"));
        try s.register(1, regPane("00000001"), 0);
        try s.offerNames("p-00000001", .{ .title = "New title" }, 0);
        try t.expectEqualStrings("template links", s.subjectOf("p-00000001"));
        try t.expectEqualStrings("zenit", s.aliasOf("p-00000001"));
        // 8. The first name of its own replaces the title's alias.
        try s.offerNames("p-00000001", .{ .name = "Folio", .title = "New title" }, 1);
        try t.expectEqualStrings("folio", s.aliasOf("p-00000001"));
    }
}

fn regIn(comptime hex8: []const u8, cwd: []const u8) RegisterReq {
    var r = regPane(hex8);
    r.cwd = cwd;
    return r;
}

test "aliases: an untitled peer takes its working directory's name; the first title replaces it, a cd never does" {
    var td = pathz.TempDir.make("peermail-diralias") orelse return error.SkipZigTest;
    defer td.remove();
    var rec = Rec.init();
    defer rec.deinit();
    var idb: [ID_LEN]u8 = undefined;
    const ws = "/tmp/x/zenit-workspace/";
    {
        var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .emit = rec.emit() });
        defer s.deinit();
        // 1. Two untitled sessions in one repo (the trailing slash is no name).
        try s.register(1, regIn("00000001", ws), 0);
        try s.offerNames("p-00000001", .{ .title = "" }, 0);
        try t.expectEqualStrings("zenit-workspace", s.aliasOf("p-00000001"));
        try t.expectEqualStrings("", s.subjectOf("p-00000001"));
        try s.register(2, regIn("00000002", ws), 0);
        try s.offerNames("p-00000002", .{ .title = "" }, 0);
        try t.expectEqualStrings("zenit-workspace-1", s.aliasOf("p-00000002"));
        // 2. A cd (a re-registration with another cwd) does not move it.
        try s.register(1, regIn("00000001", "/tmp/elsewhere"), 5);
        try s.offerNames("p-00000001", .{ .title = "" }, 5);
        try t.expectEqualStrings("zenit-workspace", s.aliasOf("p-00000001"));
        // 3. The first title wins over the directory, once.
        try s.offerNames("p-00000002", .{ .title = "Folio" }, 6);
        try t.expectEqualStrings("folio", s.aliasOf("p-00000002"));
        try t.expectEqualStrings("", s.subjectOf("p-00000002"));
        try s.offerNames("p-00000002", .{ .title = "Other" }, 7);
        try t.expectEqualStrings("folio", s.aliasOf("p-00000002"));
        // 4. Its holder gone, mail to the directory alias waits for it.
        s.deregister(1, 10);
        try t.expectEqual(PeerOutcome.queued, (try sendText(&s, 2, "zenit-workspace", "for the repo", 11, &idb)).outcome);
        // 5. A session outside sketerm (anon, not durable) in that repo
        // takes a free suffix, never the gone holder's alias and mail.
        var anon = regIn("00000000", ws);
        anon.address = "";
        try s.register(3, anon, 12);
        const anon_addr = try t.allocator.dupe(u8, s.addressOf(3).?);
        defer t.allocator.free(anon_addr);
        try s.offerNames(anon_addr, .{ .title = "" }, 12);
        try t.expectEqualStrings("zenit-workspace-1", s.aliasOf(anon_addr));
    }
    // 6. After a broker restart a new durable session in the repo resumes
    // the directory alias with its mail; its first title still replaces it.
    {
        var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .emit = rec.emit() });
        defer s.deinit();
        s.load(0);
        try s.register(4, regIn("00000004", ws), 100);
        try s.offerNames("p-00000004", .{ .title = "" }, 100);
        try t.expectEqualStrings("zenit-workspace", s.aliasOf("p-00000004"));
        try t.expectEqualStrings("for the repo", rec.last().text);
        try t.expectEqualStrings("p-00000004", rec.last().to);
        try s.offerNames("p-00000004", .{ .title = "Zenit" }, 101);
        try t.expectEqualStrings("zenit", s.aliasOf("p-00000004"));
    }
}

test "aliases: a renamed session takes its new name's alias; the old one reaches it until somebody else has it" {
    var td = pathz.TempDir.make("peermail-rename") orelse return error.SkipZigTest;
    defer td.remove();
    var rec = Rec.init();
    defer rec.deinit();
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var idb: [ID_LEN]u8 = undefined;
    const k = "p-00000001";
    {
        var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .emit = rec.emit() });
        defer s.deinit();
        try s.register(1, regPane("00000001"), 0);
        try s.register(2, regPane("00000002"), 0);
        try s.register(9, regPane("00000009"), 0);
        // 1. The session's own name comes before its title.
        try s.offerNames(k, .{ .name = "Kozze", .title = "Some pane" }, 0);
        try s.offerNames("p-00000002", .{ .name = "Zenit" }, 0);
        try t.expectEqualStrings("kozze", s.aliasOf(k));
        // 2. The same name again, and another title, change nothing.
        try s.offerNames(k, .{ .name = "Kozze", .title = "Another" }, 1);
        try t.expectEqualStrings("kozze", s.aliasOf(k));
        // 3. A rename moves it, suffixed while a live one has the name, and
        // the peer is told its new alias.
        const before = rec.count(1, .self_changed);
        try s.offerNames(k, .{ .name = "Zenit" }, 2);
        try t.expectEqualStrings("zenit-1", s.aliasOf(k));
        try t.expect(rec.count(1, .self_changed) > before);
        // The suffix is not its name: offered again it stays, also once the
        // one it made way for is gone, whose mail is not its own.
        s.deregister(2, 3);
        try s.offerNames(k, .{ .name = "Zenit" }, 3);
        try t.expectEqualStrings("zenit-1", s.aliasOf(k));
        try t.expect(s.knows("p-00000002"));
        // 4. What it was called reaches it, in a title's spelling too.
        for ([_][]const u8{ "kozze", "Kozze", "zenit-1" }) |to| {
            try t.expectEqual(PeerOutcome.delivered, (try sendText(&s, 9, to, to, 4, &idb)).outcome);
            try t.expectEqualStrings(k, rec.last().to);
        }
        try s.offerNames(k, .{ .name = "qq-2" }, 5);
        try t.expectEqualStrings("qq-2", s.aliasOf(k));
    }
    // 5. All of it is kept with the address.
    var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .emit = rec.emit() });
    defer s.deinit();
    s.load(0);
    try s.register(1, regPane("00000001"), 10);
    try s.register(9, regPane("00000009"), 10);
    try s.offerNames(k, .{ .name = "qq-2" }, 10);
    try t.expectEqualStrings("qq-2", s.aliasOf(k));
    try t.expectEqual(PeerOutcome.delivered, (try sendText(&s, 9, "kozze", "old name", 11, &idb)).outcome);
    try t.expectEqualStrings(k, rec.last().to);
    // 6. Another session called Kozze takes it, and it is that one's alone.
    try s.register(3, regPane("00000003"), 20);
    try s.offerNames("p-00000003", .{ .name = "Kozze" }, 20);
    try t.expectEqualStrings("kozze", s.aliasOf("p-00000003"));
    _ = try sendText(&s, 9, "kozze", "to the new one", 21, &idb);
    try t.expectEqualStrings("p-00000003", rec.last().to);
    const me = listed(&s, a, k) orelse return error.TestUnexpectedResult;
    try t.expectEqual(@as(usize, 1), me.former.len);
    try t.expectEqualStrings("zenit-1", me.former[0]);
    // 7. Back to a name it had: it is no former one any more.
    try s.offerNames(k, .{ .name = "Zenit 1" }, 22);
    try t.expectEqualStrings("zenit-1", s.aliasOf(k));
    try t.expectEqualStrings("qq-2", (listed(&s, a, k) orelse return error.TestUnexpectedResult).former[0]);
    // 8. It ends, and a new session of its name takes over everything.
    s.deregister(1, 30);
    try s.register(4, regPane("00000004"), 31);
    try s.offerNames("p-00000004", .{ .name = "Zenit 1" }, 31);
    try t.expectEqual(PeerOutcome.delivered, (try sendText(&s, 9, "qq-2", "an older name", 32, &idb)).outcome);
    try t.expectEqualStrings("an older name", rec.last().text);
    try t.expectEqualStrings("p-00000004", rec.last().to);
}

test "aliases: at most FORMER_MAX old ones are kept, the latest" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .host = "h", .emit = rec.emit() });
    defer s.deinit();
    try s.register(1, regPane("00000001"), 0);
    var buf: [16]u8 = undefined;
    for (0..FORMER_MAX + 3) |i| try s.offerNames("p-00000001", .{ .name = try std.fmt.bufPrint(&buf, "n{c}", .{@as(u8, @intCast('a' + i))}) }, 0);
    const former = s.boxOf("p-00000001").?.former.items;
    try t.expectEqual(FORMER_MAX, former.len);
    try t.expectEqualStrings("nj", former[0]);
    try t.expectEqualStrings("nc", former[FORMER_MAX - 1]);
}

test "aliases: one that was asked for is moved by no rename" {
    var td = pathz.TempDir.make("peermail-asked") orelse return error.SkipZigTest;
    defer td.remove();
    var rec = Rec.init();
    defer rec.deinit();
    {
        var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .emit = rec.emit() });
        defer s.deinit();
        for ([_]bool{ true, false }, 1..) |explicit, conn| {
            var ask = if (conn == 1) regPane("00000001") else regPane("00000002");
            try s.register(@intCast(conn), ask, 0);
            try s.offerNames(ask.address, .{ .name = "work" }, 0);
            ask.alias = if (explicit) "kozze" else "qq";
            ask.alias_explicit = explicit;
            try s.register(@intCast(conn), ask, 1);
        }
        try s.offerNames("p-00000001", .{ .name = "Zenit" }, 2);
        try s.offerNames("p-00000002", .{ .name = "Folio" }, 2);
        try t.expectEqualStrings("kozze", s.aliasOf("p-00000001"));
        try t.expectEqualStrings("qq", s.aliasOf("p-00000002"));
    }
    var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .emit = rec.emit() });
    defer s.deinit();
    s.load(0);
    try s.register(1, regPane("00000001"), 10);
    try s.offerNames("p-00000001", .{ .name = "Proteus" }, 10);
    try t.expectEqualStrings("kozze", s.aliasOf("p-00000001"));
}

test "aliases: one from before its origin was kept stays until the next rename; a daemon from then reads what is written now" {
    var td = pathz.TempDir.make("peermail-origin") orelse return error.SkipZigTest;
    defer td.remove();
    var rec = Rec.init();
    defer rec.deinit();
    var pbuf: [4096]u8 = undefined;
    try pathz.makeDirs(td.path(), 0o700);
    for ([_][2][]const u8{
        .{ "p-00000001", "{\"subject\":\"Folio\",\"alias\":\"games\",\"titled\":true,\"alias_from_dir\":false,\"last_seen_ms\":5}" },
        .{ "p-00000002", "{\"alias\":\"old\",\"titled\":true}" },
        .{ "p-00000003", "{\"alias\":\"shop\",\"alias_from_dir\":true}" },
    }) |f| {
        try atomicwrite.writeFileExact(try std.fmt.bufPrint(&pbuf, "{s}/{s}.meta.json", .{ td.path(), f[0] }), f[1], 0o600);
        try atomicwrite.writeFileExact(try std.fmt.bufPrint(&pbuf, "{s}/{s}.jsonl", .{ td.path(), f[0] }), "", 0o600);
    }
    var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .emit = rec.emit() });
    defer s.deinit();
    s.load(10);
    try s.register(1, regPane("00000001"), 10);
    try s.register(2, regPane("00000002"), 10);
    try s.register(3, regPane("00000003"), 10);
    // 1. Its session is not known yet: that decides nothing.
    try s.offerNames("p-00000001", null, 10);
    // 2. The first start after the upgrade moves none, and guesses at no subject.
    for (0..2) |_| {
        try s.offerNames("p-00000001", .{ .name = "Kozze", .title = "Kozze" }, 11);
        try s.offerNames("p-00000002", .{ .title = "Some pane" }, 11);
        try s.offerNames("p-00000003", .{}, 11);
    }
    try t.expectEqualStrings("games", s.aliasOf("p-00000001"));
    try t.expectEqualStrings("Folio", s.subjectOf("p-00000001"));
    try t.expectEqualStrings("old", s.aliasOf("p-00000002"));
    try t.expectEqualStrings("shop", s.aliasOf("p-00000003"));
    // 3. A real rename does.
    try s.offerNames("p-00000001", .{ .name = "Proteus" }, 12);
    try t.expectEqualStrings("proteus", s.aliasOf("p-00000001"));
    try s.offerNames("p-00000002", .{ .name = "Zed", .title = "Some pane" }, 12);
    try t.expectEqualStrings("zed", s.aliasOf("p-00000002"));
    try s.offerNames("p-00000003", .{ .title = "Magpie" }, 12);
    try t.expectEqualStrings("magpie", s.aliasOf("p-00000003"));
    // 4. An older daemon would give an address that is not `titled` a
    // subject from its title.
    const Old = struct { subject: []const u8 = "", alias: []const u8 = "", titled: bool = false, alias_from_dir: bool = false };
    const back = readfile.json(Old, t.allocator, try std.fmt.bufPrint(&pbuf, "{s}/p-00000003.meta.json", .{td.path()}), 4096) orelse return error.TestUnexpectedResult;
    defer back.deinit();
    try t.expectEqualStrings("magpie", back.value.alias);
    try t.expect(back.value.titled and !back.value.alias_from_dir);
}

test "aliases: a session renamed on one host is reached by its old alias from another, and no old grant undoes it" {
    var net: Net = undefined;
    try net.init(null);
    defer net.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var idb: [ID_LEN]u8 = undefined;
    try net.hub.register(1, regPane("000000a1"), 0);
    try net.hub.offerNames("p-000000a1", .{ .name = "zenit" }, 0);
    try net.mem.register(1, regPane("000000b1"), 0);
    try net.mem.offerNames("p-000000b1", .{ .name = "zenit" }, 0);
    // 1. The hub grants the member's zenit another alias; before it hears
    // of that, the session is renamed.
    try net.connect(100);
    net.mem.tick(100);
    while (net.queue.items.len > 0 and net.queue.items[0].to_hub) {
        const f = net.queue.orderedRemove(0);
        defer t.allocator.free(f.json);
        const parsed = try std.json.parseFromSlice(Relay, t.allocator, f.json, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try net.hub.relayIn(net.hub_link, parsed.value, 100);
    }
    net.hub.tick(100);
    try t.expectEqualStrings("zenit-1", (listed(&net.hub, a, "box/p-000000b1") orelse return error.TestUnexpectedResult).alias);
    try net.mem.offerNames("p-000000b1", .{ .name = "kozze" }, 101);
    try net.pump(110);
    try net.pump(120);
    try t.expectEqualStrings("kozze", net.mem.aliasOf("p-000000b1"));
    try t.expectEqualStrings("kozze", (listed(&net.hub, a, "box/p-000000b1") orelse return error.TestUnexpectedResult).alias);
    // 2. Renamed again: the hub still finds it as kozze.
    try net.mem.offerNames("p-000000b1", .{ .name = "folio" }, 130);
    try net.pump(130);
    _ = try net.hub.send(1, .{ .to = "kozze", .text = "by its old name" }, 140, &idb);
    try net.pump(140);
    try t.expectEqualStrings("by its old name", (lastOf(&net.mem_rec, 1, .deliver) orelse return error.TestUnexpectedResult).text);
    // 3. A session of the hub takes the name, and the member lets go of it.
    try net.hub.register(2, regPane("000000a2"), 150);
    try net.hub.offerNames("p-000000a2", .{ .name = "kozze" }, 150);
    try t.expectEqualStrings("kozze", net.hub.aliasOf("p-000000a2"));
    try net.pump(150);
    for (net.mem.boxOf("p-000000b1").?.former.items) |f| try t.expect(!std.mem.eql(u8, f, "kozze"));
}

test "aliases: an explicit request takes a gone holder's alias and is refused a live one's; a requested one is suffixed" {
    var rec = Rec.init();
    defer rec.deinit();
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var s = try Store.init(t.allocator, .{ .host = "h", .emit = rec.emit() });
    defer s.deinit();
    try s.register(1, regPane("00000001"), 0);
    try s.offerNames("p-00000001", .{ .title = "zenit" }, 0);
    // 1. Explicit, live-held: refused, naming the holder.
    var ask = regPane("00000002");
    ask.alias = "zenit";
    ask.alias_explicit = true;
    try s.register(2, ask, 0);
    const me = (try s.selfInfo(a, 2)).?;
    try t.expectEqualStrings("", me.alias);
    try t.expectEqualStrings("p-00000001", me.alias_refused);
    // 2. Requested (a --name): the next suffix.
    ask.alias_explicit = false;
    try s.register(2, ask, 1);
    try t.expectEqualStrings("zenit-1", s.aliasOf("p-00000002"));
    try t.expectEqualStrings("", (try s.selfInfo(a, 2)).?.alias_refused);
    // 3. The holder leaves: an explicit request resumes it and the peer is
    // told its own view again (`self_changed`).
    s.deregister(1, 2);
    ask.alias_explicit = true;
    const before = rec.count(2, .self_changed);
    try s.register(2, ask, 3);
    try t.expectEqualStrings("zenit", s.aliasOf("p-00000002"));
    try t.expect(rec.count(2, .self_changed) > before);
    try t.expect(!s.knows("p-00000001"));
}

test "aliases: a new session resumes a gone holder's alias with its mail and subject; its old address follows the alias" {
    var td = pathz.TempDir.make("peermail-resume") orelse return error.SkipZigTest;
    defer td.remove();
    var rec = Rec.init();
    defer rec.deinit();
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var idb: [ID_LEN]u8 = undefined;
    {
        var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .emit = rec.emit() });
        defer s.deinit();
        try s.register(1, regPane("00000001"), 0);
        try s.offerNames("p-00000001", .{ .title = "Zenit" }, 0);
        try s.setSubject("p-00000001", "template links");
        try s.register(9, regPane("00000009"), 0);
        // 1. The session ends (a reboot): mail to its alias waits.
        s.deregister(1, 10);
        for ([_][]const u8{ "one", "two" }, 0..) |text, k| {
            const r = try sendText(&s, 9, "zenit", text, @intCast(20 + k), &idb);
            try t.expectEqual(PeerOutcome.queued, r.outcome);
        }
    }
    // 2. After a broker restart a NEW session titled Zenit resumes zenit
    // (not zenit-1): the mail and the subject move to its address.
    {
        var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .emit = rec.emit() });
        defer s.deinit();
        s.load(0);
        try s.register(9, regPane("00000009"), 100);
        try s.register(2, regPane("00000002"), 100);
        try s.offerNames("p-00000002", .{ .title = "Zenit" }, 100);
        try t.expectEqualStrings("zenit", s.aliasOf("p-00000002"));
        try t.expectEqualStrings("template links", s.subjectOf("p-00000002"));
        try t.expectEqual(@as(usize, 2), rec.count(2, .deliver));
        try t.expectEqualStrings("two", rec.last().text);
        try t.expect(rec.last().queued);
        try t.expect(!s.knows("p-00000001"));
        try t.expect(listed(&s, a, "p-00000001") == null);
        // 3. Mail still sent to the old address follows the alias.
        try t.expectEqual(PeerOutcome.delivered, (try sendText(&s, 9, "p-00000001", "late", 110, &idb)).outcome);
        try t.expectEqualStrings("p-00000002", rec.last().to);
        try t.expectEqual(@as(usize, 2), s.ack(2, &.{ (try a.dupe(u8, rec.got.items[rec.got.items.len - 2].id)), try a.dupe(u8, rec.last().id) }, 0));
    }
    // 4. The old address's files are gone; the new one keeps what moved.
    {
        var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .emit = rec.emit() });
        defer s.deinit();
        s.load(0);
        try t.expect(!s.knows("p-00000001"));
        try t.expectEqualStrings("zenit", s.aliasOf("p-00000002"));
        try t.expectEqual(@as(u32, 1), (listed(&s, a, "p-00000002") orelse return error.TestUnexpectedResult).pending);
    }
}

test "aliases: migration gives a named mailbox from before aliases its slug, which a session of that title resumes" {
    var td = pathz.TempDir.make("peermail-migrate") orelse return error.SkipZigTest;
    defer td.remove();
    var rec = Rec.init();
    defer rec.deinit();
    var pbuf: [4096]u8 = undefined;
    // An older broker's files: "Qq" with 1 pending and a subject, and "qq_"
    // ("qq" would be the same file on a case-insensitive disk).
    const line = "{\"kind\":\"message\",\"id\":\"m-00000001\",\"from\":{\"address\":\"alice\"},\"to\":\"Qq\",\"sent_ms\":5,\"text\":\"for qq\",\"queued\":true}\n";
    try pathz.makeDirs(td.path(), 0o700);
    try atomicwrite.writeFileExact(try std.fmt.bufPrint(&pbuf, "{s}/Qq.jsonl", .{td.path()}), line, 0o600);
    try atomicwrite.writeFileExact(try std.fmt.bufPrint(&pbuf, "{s}/Qq.meta.json", .{td.path()}), "{\"subject\":\"Folio\"}", 0o600);
    try atomicwrite.writeFileExact(try std.fmt.bufPrint(&pbuf, "{s}/qq_.jsonl", .{td.path()}), "", 0o600);
    {
        var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .emit = rec.emit() });
        defer s.deinit();
        s.load(0);
        // 1. Each takes its slug, the later in address order a suffix: nothing merged.
        try t.expectEqualStrings("qq", s.aliasOf("Qq"));
        try t.expectEqualStrings("qq-1", s.aliasOf("qq_"));
        try t.expectEqualStrings("Folio", s.subjectOf("Qq"));
    }
    var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "h", .emit = rec.emit() });
    defer s.deinit();
    s.load(0);
    // 2. One-way: the restart reads the aliases back.
    try t.expectEqualStrings("qq", s.aliasOf("Qq"));
    try t.expectEqualStrings("qq-1", s.aliasOf("qq_"));
    // 3. A session titled "Qq" resumes qq and gets the mail and the subject.
    try s.register(1, regPane("00000001"), 100);
    try s.offerNames("p-00000001", .{ .title = "Qq" }, 100);
    try t.expectEqualStrings("qq", s.aliasOf("p-00000001"));
    try t.expectEqualStrings("Folio", s.subjectOf("p-00000001"));
    try t.expectEqualStrings("for qq", rec.last().text);
    try t.expect(!s.knows("Qq"));
    // 4. An older server registering its name gets its slug the same way.
    try s.register(2, reg("Artefacts", true), 110);
    try t.expectEqualStrings("artefacts", s.aliasOf("Artefacts"));
}

test "aliases: the hub keeps an alias unique across hosts, and a session on another host resumes a gone one with its mail" {
    var net: Net = undefined;
    try net.init(null);
    defer net.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var idb: [ID_LEN]u8 = undefined;
    // 1. Unlinked, each host gives its own "zenit" session zenit (provisional).
    try net.hub.register(1, regPane("000000a1"), 0);
    try net.hub.offerNames("p-000000a1", .{ .title = "zenit" }, 0);
    try net.mem.register(1, regPane("000000b1"), 0);
    try net.mem.offerNames("p-000000b1", .{ .title = "zenit" }, 0);
    try t.expectEqualStrings("zenit", net.mem.aliasOf("p-000000b1"));
    // 2. Link-up: the hub keeps the alias it held and suffixes the member's
    // newer claim, which the member takes; both sides list both.
    try net.connect(100);
    try net.pump(100);
    try net.pump(110);
    try t.expectEqualStrings("zenit", net.hub.aliasOf("p-000000a1"));
    try t.expectEqualStrings("zenit-1", net.mem.aliasOf("p-000000b1"));
    try t.expectEqualStrings("zenit-1", (listed(&net.hub, a, "box/p-000000b1") orelse return error.TestUnexpectedResult).alias);
    try t.expectEqualStrings("zenit", (listed(&net.mem, a, "hub/p-000000a1") orelse return error.TestUnexpectedResult).alias);
    try t.expect(net.mem_rec.count(1, .self_changed) > 0);
    // 3. An alias needs no host: the member reaches the hub's zenit by it.
    _ = try net.mem.send(1, .{ .to = "zenit", .text = "hi hub" }, 200, &idb);
    try net.pump(200);
    const d = lastOf(&net.hub_rec, 1, .deliver) orelse return error.TestUnexpectedResult;
    try t.expectEqualStrings("hi hub", d.text);
    try t.expectEqualStrings("box/p-000000b1", d.from);
    try t.expectEqualStrings("zenit-1", d.from_alias);
    // 4. A new member session of the same title, linked: zenit-2.
    try net.mem.register(2, regPane("000000b2"), 300);
    try net.mem.offerNames("p-000000b2", .{ .title = "zenit" }, 300);
    try t.expectEqualStrings("zenit-2", net.mem.aliasOf("p-000000b2"));
    try net.pump(300);
    try t.expectEqualStrings("zenit-2", net.mem.aliasOf("p-000000b2"));
    // 5. The hub's zenit ends; mail to zenit waits for it there.
    try net.hub.register(2, regPane("000000a2"), 400);
    net.hub.deregister(1, 400);
    try net.pump(400);
    try t.expectEqual(PeerOutcome.queued, (try net.hub.send(2, .{ .to = "zenit", .text = "waiting" }, 410, &idb)).outcome);
    // 6. A new member session titled zenit resumes it across hosts: the
    // hub forwards the waiting mail to it and forgets the old address.
    try net.mem.register(3, regPane("000000b3"), 500);
    try net.mem.offerNames("p-000000b3", .{ .title = "zenit" }, 500);
    try t.expectEqualStrings("zenit", net.mem.aliasOf("p-000000b3"));
    try net.pump(500);
    try net.pump(510);
    const fwd = lastOf(&net.mem_rec, 3, .deliver) orelse return error.TestUnexpectedResult;
    try t.expectEqualStrings("waiting", fwd.text);
    try t.expect(!net.hub.knows("p-000000a1"));
    try t.expectEqualStrings("zenit", (listed(&net.hub, a, "box/p-000000b3") orelse return error.TestUnexpectedResult).alias);
}

test "the wire bodies round-trip their vocabulary by name" {
    const out = try std.json.Stringify.valueAlloc(t.allocator, SendReply{ .req = 3, .outcome = .refused, .reason = .mailbox_full }, .{ .emit_null_optional_fields = false });
    defer t.allocator.free(out);
    try t.expect(std.mem.indexOf(u8, out, "\"reason\":\"mailbox_full\"") != null);
    const back = try std.json.parseFromSlice(SendReply, t.allocator, out, .{ .ignore_unknown_fields = true });
    defer back.deinit();
    try t.expectEqual(@as(?RefuseReason, .mailbox_full), back.value.reason);
    const lr = try std.json.Stringify.valueAlloc(t.allocator, ListReply{ .self = .{ .address = "Zenit", .durable = true, .ttl_hours = 6 } }, .{});
    defer t.allocator.free(lr);
    const lback = try std.json.parseFromSlice(ListReply, t.allocator, lr, .{ .ignore_unknown_fields = true });
    defer lback.deinit();
    try t.expectEqualStrings("Zenit", lback.value.self.?.address);
}

test "presence: a re-registration's state, facts, model and notification reach peer_list and the sender's deliveries" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .host = "h", .emit = rec.emit() });
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // 1. Registered without presence: unknown, no facts.
    try s.register(1, .{ .address = "alice", .durable = true, .app = "claude-code" }, 1000);
    try s.register(2, reg("bob", true), 1000);
    var list = try s.list(a, 0);
    try t.expectEqual(PeerState.unknown, list[0].state);
    try t.expect(list[0].facts == null);
    // 2. A presence update arrives as a re-registration with the same
    // address: state, facts, model, notification and last_seen change.
    const facts = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"context_used_percent\":42,\"cost_usd\":1.5}", .{});
    try s.register(1, .{ .address = "alice", .durable = true, .app = "claude-code", .state = .working, .facts = facts, .model = "Opus", .last_notification = "permission_prompt" }, 2000);
    list = try s.list(a, 0);
    try t.expectEqual(PeerState.working, list[0].state);
    try t.expectEqual(@as(i64, 2000), list[0].last_seen_ms);
    try t.expectEqualStrings("Opus", list[0].model);
    try t.expectEqualStrings("permission_prompt", list[0].last_notification);
    try t.expectEqual(@as(i64, 42), list[0].facts.?.object.get("context_used_percent").?.integer);
    // 3. The list survives the wire (the broker stringifies, a client parses).
    const wire_text = try std.json.Stringify.valueAlloc(a, ListReply{ .req = 3, .peers = list }, .{});
    const back = try std.json.parseFromSliceLeaky(ListReply, a, wire_text, .{ .ignore_unknown_fields = true });
    try t.expectEqual(PeerState.working, back.peers[0].state);
    try t.expectEqual(@as(f64, 1.5), back.peers[0].facts.?.object.get("cost_usd").?.float);
    // 4. A message alice sends carries her state; once she is gone, a
    // queued one is delivered with `gone`.
    var idb: [ID_LEN]u8 = undefined;
    _ = try sendText(&s, 1, "bob", "hi", 2100, &idb);
    try t.expectEqual(@as(?PeerState, .working), rec.last().sender_state);
    s.deregister(2, 2200);
    _ = try sendText(&s, 1, "bob", "later", 2300, &idb);
    s.deregister(1, 2400);
    try s.register(3, reg("bob", true), 2500);
    s.flush(3, 2500);
    try t.expectEqual(@as(?PeerState, .gone), rec.last().sender_state);
    // 5. A facts document that is not an object is dropped, not refused.
    try s.register(4, .{ .address = "carol", .facts = .{ .integer = 7 } }, 3000);
    for (try s.list(a, 0)) |p| if (std.mem.eql(u8, p.address, "carol")) try t.expect(p.facts == null);
}

test "wake rules: quiet, a dormant recipient and the loop cap become slow mail; older clients read older words" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .host = "h", .emit = rec.emit() });
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const big = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"context_used_tokens\":300000}", .{});
    const small = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"context_used_tokens\":299999}", .{});
    const MIN: i64 = 60_000;
    var alice = regSlow("alice");
    try s.register(1, alice, 0);
    var bob = regSlow("bob");
    try s.register(2, bob, 0);
    var idb: [ID_LEN]u8 = undefined;
    // 1. quiet: slow mail without a reason, the delivery marked quiet.
    const q = try s.send(1, .{ .to = "bob", .text = "fyi", .quiet = true }, 1000, &idb);
    try t.expectEqual(PeerOutcome.queued_slow, q.outcome);
    try t.expectEqual(@as(?RefuseReason, null), q.reason);
    try t.expect(rec.last().quiet);
    // 2. bob's turn ends at 2000 with 300k of context: 61 minutes later he
    // is dormant, 59 minutes later he is not.
    bob.state = .working;
    try s.register(2, bob, 1500);
    bob.state = .idle;
    bob.facts = big;
    try s.register(2, bob, 2000);
    const d = try sendText(&s, 1, "bob", "wake?", 2000 + 61 * MIN, &idb);
    try t.expectEqual(PeerOutcome.queued_slow, d.outcome);
    try t.expectEqual(@as(?RefuseReason, .dormant), d.reason);
    try t.expect(rec.last().quiet);
    try t.expectEqual(PeerOutcome.delivered, (try sendText(&s, 1, "bob", "x1", 2000 + 59 * MIN, &idb)).outcome);
    try t.expect(!rec.last().quiet);
    // Under 300k he is always woken; working, never dormant.
    bob.facts = small;
    try s.register(2, bob, 2000 + 61 * MIN);
    try t.expectEqual(PeerOutcome.delivered, (try sendText(&s, 1, "bob", "x2", 2000 + 61 * MIN, &idb)).outcome);
    bob.facts = big;
    bob.state = .working;
    try s.register(2, bob, 2000 + 120 * MIN);
    try t.expectEqual(PeerOutcome.delivered, (try sendText(&s, 1, "bob", "x", 2000 + 300 * MIN, &idb)).outcome);
    // 3. What became of a message is not a wake for a dormant sender either.
    try s.register(5, .{ .app = "x", .slow_mail = true }, 0);
    const anon = try a.dupe(u8, s.addressOf(5).?);
    _ = try sendText(&s, 1, anon, "bye", 3 * 60 * MIN, &idb);
    alice.facts = big;
    try s.register(1, alice, 3 * 60 * MIN);
    // Sending is activity: an hour after it she is dormant.
    s.deregister(5, 4 * 60 * MIN + 1);
    const ev = lastOf(&rec, 1, .event) orelse return error.TestUnexpectedResult;
    try t.expectEqual(@as(?RefuseReason, .not_durable_gone), ev.reason);
    try t.expect(ev.quiet);
    // 4. The loop cap: carol wakes dave six times in ten minutes, the
    // seventh is slow mail.
    try s.register(3, regSlow("carol"), 0);
    try s.register(4, regSlow("dave"), 0);
    const base: i64 = 1_000_000_000;
    var pb: [8]u8 = undefined;
    for (0..peerwake.LOOP_WAKES_MAX) |i| try t.expectEqual(PeerOutcome.delivered, (try sendText(&s, 3, "dave", try std.fmt.bufPrint(&pb, "ping {d}", .{i}), base + @as(i64, @intCast(i)) * 1000, &idb)).outcome);
    const lim = try sendText(&s, 3, "dave", "ping again", base + 7000, &idb);
    try t.expectEqual(PeerOutcome.queued_slow, lim.outcome);
    try t.expectEqual(@as(?RefuseReason, .loop_limited), lim.reason);
    // 5. A client that predates slow mail reads delivered, never a word it
    // cannot parse; a current one reads the real answer.
    try s.register(6, reg("old", true), 0);
    const word: SendReply = .{ .outcome = .queued_slow, .reason = .dormant, .results = &.{.{ .to = "x", .outcome = .queued_slow }} };
    const old = s.replyFor(6, word);
    try t.expectEqual(PeerOutcome.delivered, old.outcome);
    try t.expectEqual(@as(?RefuseReason, null), old.reason);
    try t.expectEqual(@as(usize, 0), old.results.len);
    try t.expectEqual(PeerOutcome.queued_slow, s.replyFor(3, word).outcome);
    // 6. A recipient whose server predates slow mail is woken, quiet or not.
    try s.register(7, reg("legacy", true), 0);
    try t.expectEqual(PeerOutcome.delivered, (try s.send(3, .{ .to = "legacy", .text = "q", .quiet = true }, base, &idb)).outcome);
    try t.expect(!rec.last().quiet);
    // 7. Quiet mail for an away durable address stays quiet when it returns.
    s.deregister(4, base + 8000);
    try t.expectEqual(PeerOutcome.queued, (try s.send(3, .{ .to = "dave", .text = "later", .quiet = true }, base + 9000, &idb)).outcome);
    try s.register(8, regSlow("dave"), base + 10_000);
    s.flush(8, base + 10_000);
    try t.expect((lastOf(&rec, 8, .deliver) orelse return error.TestUnexpectedResult).quiet);
}

test "to_list: one id, one outcome per recipient in list order; duplicates collapse, self is refused, the cap holds" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .host = "h", .emit = rec.emit() });
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try s.register(1, regSlow("alice"), 0);
    try s.register(2, regSlow("bob"), 0);
    try s.register(3, regSlow("carol"), 0);
    s.deregister(3, 0);
    var idb: [ID_LEN]u8 = undefined;
    // 1. A live, an away, a duplicate, oneself and an unknown address.
    const m = try s.sendMany(a, 1, .{ .req = 4, .to_list = &.{ "bob", "carol", "bob", "alice", "nobody" }, .text = "all hands" }, 1000, &idb);
    try t.expect(!m.deferred);
    try t.expectEqual(@as(usize, 4), m.results.len);
    try t.expectEqualStrings("bob", m.results[0].to);
    try t.expectEqual(PeerOutcome.delivered, m.results[0].outcome);
    try t.expectEqual(PeerOutcome.queued, m.results[1].outcome);
    try t.expectEqual(@as(?RefuseReason, .self), m.results[2].reason);
    try t.expectEqual(@as(?RefuseReason, .unknown_address), m.results[3].reason);
    const id = try a.dupe(u8, m.id);
    // bob got it once, carol gets it on her return, both under the one id.
    try t.expectEqual(@as(usize, 1), rec.count(2, .deliver));
    try t.expectEqualStrings(id, (lastOf(&rec, 2, .deliver) orelse return error.TestUnexpectedResult).id);
    try s.register(5, regSlow("carol"), 2000);
    s.flush(5, 2000);
    try t.expectEqualStrings(id, (lastOf(&rec, 5, .deliver) orelse return error.TestUnexpectedResult).id);
    // 2. quiet holds for every recipient; a text too large refuses each.
    const q = try s.sendMany(a, 1, .{ .to_list = &.{ "bob", "carol" }, .text = "fyi", .quiet = true }, 3000, &idb);
    for (q.results) |r| try t.expectEqual(PeerOutcome.queued_slow, r.outcome);
    const huge = try a.alloc(u8, PEER_TEXT_MAX + 1);
    @memset(huge, 'x');
    const big = try s.sendMany(a, 1, .{ .to_list = &.{ "bob", "carol" }, .text = huge }, 3000, &idb);
    for (big.results) |r| try t.expectEqual(@as(?RefuseReason, .too_large), r.reason);
    // 3. Past the cap of distinct addresses, the whole send is refused;
    // duplicates do not count.
    const over = try a.alloc([]const u8, PEER_TO_MAX + 1);
    for (over, 0..) |*o, i| o.* = try std.fmt.allocPrint(a, "p{d}", .{i});
    try t.expectError(error.TooManyRecipients, s.sendMany(a, 1, .{ .to_list = over, .text = "x" }, 4000, &idb));
    for (over[PEER_TO_MAX..]) |*o| o.* = "p0";
    try t.expectEqual(PEER_TO_MAX, (try s.sendMany(a, 1, .{ .to_list = over, .text = "x" }, 4000, &idb)).results.len);
}

test "an identical resend within the window is answered as a duplicate with the first send's id and never delivered again" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .host = "h", .emit = rec.emit() });
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try s.register(1, regSlow("alice"), 0);
    try s.register(2, regSlow("bob"), 0);
    try s.register(3, regSlow("carol"), 0);
    try s.register(4, regSlow("dave"), 0);
    try t.expectEqual(@as(i64, 60_000), DUP_WINDOW_MS);
    var idb: [ID_LEN]u8 = undefined;
    const first = try s.send(1, .{ .to = "bob", .text = "pushed it" }, 1000, &idb);
    try t.expect(!first.duplicate);
    const id = try a.dupe(u8, first.id);
    // 1. The retry of a send whose answer the sender never saw.
    const again = try s.send(1, .{ .to = "bob", .text = "pushed it" }, 2000, &idb);
    try t.expectEqualStrings(id, again.id);
    try t.expectEqual(PeerOutcome.delivered, again.outcome);
    try t.expect(again.duplicate);
    try t.expectEqual(@as(usize, 1), rec.count(2, .deliver));
    // 2. A list send repeating it reaches only the recipient that lacks it;
    // the duplicate's result names the earlier id, the fresh one none.
    const m = try s.sendMany(a, 1, .{ .to_list = &.{ "bob", "carol" }, .text = "pushed it" }, 3000, &idb);
    const list_id = try a.dupe(u8, m.id);
    try t.expect(!std.mem.eql(u8, id, list_id));
    try t.expectEqual(PeerOutcome.delivered, m.results[0].outcome);
    try t.expect(m.results[0].duplicate);
    try t.expectEqualStrings(id, m.results[0].id.?);
    try t.expect(!m.results[1].duplicate);
    try t.expect(m.results[1].id == null);
    try t.expectEqual(@as(usize, 1), rec.count(2, .deliver));
    try t.expectEqual(@as(usize, 1), rec.count(3, .deliver));
    try t.expectEqualStrings(list_id, lastOf(&rec, 3, .deliver).?.id);
    // 3. The whole list again: nothing goes out, and the answer's id is one
    // a recipient holds (bob's, the first), never a fresh one.
    const all = try s.sendMany(a, 1, .{ .to_list = &.{ "bob", "carol" }, .text = "pushed it" }, 3500, &idb);
    try t.expectEqualStrings(id, all.id);
    try t.expect(all.results[0].duplicate and all.results[1].duplicate);
    try t.expect(all.results[0].id == null);
    try t.expectEqualStrings(list_id, all.results[1].id.?);
    try t.expectEqual(@as(usize, 1), rec.count(3, .deliver));
    // A list repeated whole names its own id once, no per-result ids.
    const cd = try s.sendMany(a, 1, .{ .to_list = &.{ "carol", "dave" }, .text = "both of you" }, 3600, &idb);
    const cd_id = try a.dupe(u8, cd.id);
    const cd2 = try s.sendMany(a, 1, .{ .to_list = &.{ "carol", "dave" }, .text = "both of you" }, 3700, &idb);
    try t.expectEqualStrings(cd_id, cd2.id);
    for (cd2.results) |r| try t.expect(r.duplicate and r.id == null);
    try t.expectEqual(@as(usize, 1), rec.count(4, .deliver));
    // 4. Another text, another sender, or the window passed: sent again.
    _ = try s.send(1, .{ .to = "bob", .text = "pushed it twice" }, 4000, &idb);
    _ = try s.send(3, .{ .to = "bob", .text = "pushed it" }, 4000, &idb);
    try t.expectEqual(@as(usize, 3), rec.count(2, .deliver));
    const late = try s.send(1, .{ .to = "bob", .text = "pushed it" }, 1000 + DUP_WINDOW_MS, &idb);
    try t.expect(!std.mem.eql(u8, id, late.id));
    try t.expect(!late.duplicate);
    try t.expectEqual(@as(usize, 4), rec.count(2, .deliver));
}

test "federation: a resend of a relayed send is told the far answer, not the queued it was deferred with" {
    var net: Net = undefined;
    try net.init(null);
    defer net.deinit();
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try net.hub.register(1, regSlow("Zenit"), 0);
    try net.mem.register(1, regSlow("alice"), 0);
    try net.mem.register(2, regSlow("bob"), 0);
    try net.connect(100);
    try net.pump(100);
    var idb: [ID_LEN]u8 = undefined;
    // 1. A single send: deferred as queued, answered delivered.
    const r1 = try net.hub.send(1, .{ .req = 7, .to = "box/alice", .text = "relayed" }, 200, &idb);
    try t.expect(r1.deferred);
    try t.expectEqual(PeerOutcome.queued, r1.outcome);
    const id = try a.dupe(u8, r1.id);
    try net.pump(200);
    try t.expectEqual(PeerOutcome.delivered, (lastOf(&net.hub_rec, 1, .reply) orelse return error.TestUnexpectedResult).outcome);
    const again = try net.hub.send(1, .{ .req = 8, .to = "box/alice", .text = "relayed" }, 300, &idb);
    try t.expect(!again.deferred);
    try t.expect(again.duplicate);
    try t.expectEqualStrings(id, again.id);
    try t.expectEqual(PeerOutcome.delivered, again.outcome);
    try net.pump(300);
    try t.expectEqual(@as(usize, 1), net.mem_rec.count(1, .deliver));
    // 2. A to_list send: each recipient settled by its own far answer.
    const m = try net.hub.sendMany(a, 1, .{ .req = 9, .to_list = &.{ "box/alice", "box/bob" }, .text = "both" }, 400, &idb);
    try t.expect(m.deferred);
    const list_id = try a.dupe(u8, m.id);
    try net.pump(400);
    const one = try net.hub.send(1, .{ .to = "box/bob", .text = "both" }, 500, &idb);
    try t.expect(one.duplicate);
    try t.expectEqualStrings(list_id, one.id);
    try t.expectEqual(PeerOutcome.delivered, one.outcome);
    const all = try net.hub.sendMany(a, 1, .{ .req = 10, .to_list = &.{ "box/alice", "box/bob" }, .text = "both" }, 500, &idb);
    try t.expect(!all.deferred);
    try t.expectEqualStrings(list_id, all.id);
    for (all.results) |r| {
        try t.expect(r.duplicate and r.id == null);
        try t.expectEqual(PeerOutcome.delivered, r.outcome);
    }
    try net.pump(500);
    try t.expectEqual(@as(usize, 1), net.mem_rec.count(2, .deliver));
    // 3. A far host that never answers: a resend is told what the sender was.
    net.up = false;
    const lost = try net.hub.send(1, .{ .req = 11, .to = "box/alice", .text = "unanswered" }, 600, &idb);
    if (lost.deferred) try net.pump(600 + PENDING_MS);
    const lost2 = try net.hub.send(1, .{ .to = "box/alice", .text = "unanswered" }, 700 + PENDING_MS, &idb);
    try t.expect(lost2.duplicate);
    try t.expectEqual(PeerOutcome.queued, lost2.outcome);
    try t.expectEqual(@as(?RefuseReason, .host_unreachable), lost2.reason);
}

test "federation: one to_list message to two peers of one far host keeps one id; an older far broker takes only one" {
    for ([_]bool{ true, false }) |slow| {
        var net: Net = undefined;
        try net.init(null);
        defer net.deinit();
        net.slow = slow;
        var arena_state = std.heap.ArenaAllocator.init(t.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        try net.hub.register(1, regSlow("Zenit"), 0);
        try net.mem.register(1, regSlow("alice"), 0);
        try net.mem.register(2, regSlow("bob"), 0);
        try net.connect(100);
        try net.pump(100);
        var idb: [ID_LEN]u8 = undefined;
        const m = try net.hub.sendMany(a, 1, .{ .req = 9, .to_list = &.{ "box/alice", "box/bob" }, .text = "both" }, 200, &idb);
        try t.expect(m.deferred);
        const id = try a.dupe(u8, m.id);
        try net.pump(200);
        const rep = lastOf(&net.hub_rec, 1, .reply) orelse return error.TestUnexpectedResult;
        try t.expectEqual(@as(u32, 9), rep.req);
        try t.expectEqualStrings(id, rep.id);
        try t.expectEqual(@as(usize, 2), rep.results.len);
        try t.expectEqual(PeerOutcome.delivered, rep.results[0].outcome);
        try t.expectEqualStrings(id, (lastOf(&net.mem_rec, 1, .deliver) orelse return error.TestUnexpectedResult).id);
        if (slow) {
            // Two items under one id, each stored and answered on its own.
            try t.expectEqual(PeerOutcome.delivered, rep.results[1].outcome);
            try t.expectEqualStrings(id, (lastOf(&net.mem_rec, 2, .deliver) orelse return error.TestUnexpectedResult).id);
            try t.expectEqual(@as(usize, 0), net.hub.routeNamed("box").?.box.items.items.len);
        } else {
            // A far broker keying by id alone would take bob's as alice's again.
            try t.expectEqual(@as(?RefuseReason, .federation_unavailable), rep.results[1].reason);
            try t.expectEqual(@as(usize, 0), net.mem_rec.count(2, .deliver));
        }
    }
}

test "federation: a to_list naming a far peer by its alias is answered; the far answer is matched by recipient, not spelling" {
    var net: Net = undefined;
    try net.init(null);
    defer net.deinit();
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try net.hub.register(1, regPane("000000a1"), 0);
    try net.hub.register(2, regPane("000000a2"), 0);
    try net.hub.offerNames("p-000000a2", .{ .title = "proteus" }, 0);
    try net.mem.register(1, regPane("000000b1"), 0);
    try net.mem.offerNames("p-000000b1", .{ .title = "hohenheim" }, 0);
    try net.connect(100);
    try net.pump(100);
    try net.pump(110);
    var idb: [ID_LEN]u8 = undefined;
    // Before the fix the far answer, pended under "box/p-000000b1", never
    // matched the "hohenheim" result: no reply ever, and the Multi leaked.
    const m = try net.hub.sendMany(a, 1, .{ .req = 9, .to_list = &.{ "hohenheim", "proteus" }, .text = "both" }, 200, &idb);
    try t.expect(m.deferred);
    try net.pump(200);
    const rep = lastOf(&net.hub_rec, 1, .reply) orelse return error.TestUnexpectedResult;
    try t.expectEqual(@as(u32, 9), rep.req);
    try t.expectEqual(@as(usize, 2), rep.results.len);
    try t.expectEqualStrings("hohenheim", rep.results[0].to);
    try t.expectEqual(PeerOutcome.delivered, rep.results[0].outcome);
    try t.expectEqual(PeerOutcome.delivered, rep.results[1].outcome);
    try t.expectEqual(@as(usize, 0), net.hub.multis.items.len);
    // A far host that never answers still settles the send at the deadline.
    net.up = false;
    const late = try net.hub.sendMany(a, 1, .{ .req = 10, .to_list = &.{ "hohenheim", "proteus" }, .text = "again" }, 300, &idb);
    if (late.deferred) {
        try net.pump(300 + PENDING_MS);
        const r2 = lastOf(&net.hub_rec, 1, .reply) orelse return error.TestUnexpectedResult;
        try t.expectEqual(@as(u32, 10), r2.req);
        try t.expectEqual(@as(?RefuseReason, .host_unreachable), r2.results[0].reason);
    }
    try t.expectEqual(@as(usize, 0), net.hub.multis.items.len);
}

// ---------------------------------------------------------- federation

/// The hub's connection id for its link to `box`, and the member's id for
/// the hub's connection: arbitrary, distinct from the peers' ids. A
/// call-in swaps them: the dialing side holds the link-range id.
const HUB_LINK: u32 = 0x8000_0001;
const MEMBER_LINK: u32 = 50;

/// A hub and one member wired together through JSON (the relay bodies
/// round-trip as on the wire); `up` false drops what is sent. Every `now`
/// is the hub's clock; the member's runs `skew` ms ahead of it.
const Net = struct {
    hub_rec: Rec,
    mem_rec: Rec,
    hub: Store = undefined,
    mem: Store = undefined,
    up: bool = true,
    hub_link: u32 = HUB_LINK,
    mem_link: u32 = MEMBER_LINK,
    /// Who dialed, as the member sees it: the hub (inbound) unless a call-in.
    mem_direction: PeerLinkDirection = .inbound,
    queue: std.ArrayList(struct { to_hub: bool, json: []u8 }) = .empty,
    skew: i64 = 0,
    /// Each side announces slow mail (both current); false = both predate it.
    slow: bool = true,
    /// The daemons behind each end and whether they beat; empty and false
    /// = both predate instances.
    hub_daemon: Instance = .{},
    mem_daemon: Instance = .{},
    beats: bool = false,

    fn init(net: *Net, dir: ?[]const u8) !void {
        return net.initLink(dir, .outbound);
    }

    /// `link` is the hub's `peer_link` for `box`: inbound = box calls in.
    fn initLink(net: *Net, dir: ?[]const u8, link: PeerLinkDirection) !void {
        net.* = .{ .hub_rec = Rec.init(), .mem_rec = Rec.init() };
        const inbound: []const []const u8 = switch (link) {
            .outbound => &.{},
            .inbound => &.{"box"},
        };
        switch (link) {
            .outbound => {},
            .inbound => {
                net.hub_link = MEMBER_LINK;
                net.mem_link = HUB_LINK;
                net.mem_direction = .outbound;
            },
        }
        net.hub = try Store.init(t.allocator, .{ .host = "hub", .ttl_ms = 10_000, .hub = true, .domains = &.{"box"}, .inbound = inbound, .emit = .{ .ctx = net, .func = hubEmit } });
        net.mem = try Store.init(t.allocator, .{ .dir = dir, .host = "boxhost", .ttl_ms = 10_000, .emit = .{ .ctx = net, .func = memEmit } });
    }

    fn deinit(net: *Net) void {
        for (net.queue.items) |f| t.allocator.free(f.json);
        net.queue.deinit(t.allocator);
        net.hub.deinit();
        net.mem.deinit();
        net.hub_rec.deinit();
        net.mem_rec.deinit();
    }

    fn connect(net: *Net, now: i64) !void {
        net.up = true;
        try net.mem.uplinkUp(net.mem_link, .{ .host = "hub", .as = "box", .slow_mail = net.slow, .instance = net.hub_daemon, .beat = net.beats }, net.mem_direction, now + net.skew, now);
        net.hub.linkUp("box", net.hub_link, .{ .slow = net.slow, .instance = net.mem_daemon, .beats = net.beats }, now, now);
    }

    /// Both ends see the link drop; the next one gets new connection ids.
    fn cut(net: *Net, now: i64) void {
        net.up = false;
        net.hub.connGone(net.hub_link, now);
        net.mem.connGone(net.mem_link, now + net.skew);
        for (net.queue.items) |f| t.allocator.free(f.json);
        net.queue.clearRetainingCapacity();
        net.hub_link += 1;
        net.mem_link += 1;
    }

    fn send(net: *Net, to_hub: bool, r: Relay) bool {
        if (!net.up) return false;
        const json = std.json.Stringify.valueAlloc(t.allocator, r, .{ .emit_null_optional_fields = false }) catch return false;
        net.queue.append(t.allocator, .{ .to_hub = to_hub, .json = json }) catch {
            t.allocator.free(json);
            return false;
        };
        return true;
    }

    fn hubEmit(ctx: *anyopaque, conn: u32, out: Out) bool {
        const net: *Net = @ptrCast(@alignCast(ctx));
        if (out == .relay) return conn == net.hub_link and net.send(false, out.relay);
        return Rec.record(&net.hub_rec, conn, out);
    }

    fn memEmit(ctx: *anyopaque, conn: u32, out: Out) bool {
        const net: *Net = @ptrCast(@alignCast(ctx));
        if (out == .relay) return conn == net.mem_link and net.send(true, out.relay);
        return Rec.record(&net.mem_rec, conn, out);
    }

    /// Deliver everything in flight (and what it causes), both ways.
    fn pump(net: *Net, now: i64) !void {
        net.hub.tick(now);
        net.mem.tick(now + net.skew);
        while (net.queue.items.len > 0) {
            const f = net.queue.orderedRemove(0);
            defer t.allocator.free(f.json);
            const parsed = try std.json.parseFromSlice(Relay, t.allocator, f.json, .{ .ignore_unknown_fields = true });
            defer parsed.deinit();
            if (f.to_hub) try net.hub.relayIn(net.hub_link, parsed.value, now) else try net.mem.relayIn(net.mem_link, parsed.value, now + net.skew);
            net.hub.tick(now);
            net.mem.tick(now + net.skew);
        }
    }
};

fn listed(s: *Store, arena: std.mem.Allocator, address: []const u8) ?PeerInfo {
    return listedAt(s, arena, address, 0);
}

fn lastOf(rec: *const Rec, conn: u32, kind: std.meta.Tag(Out)) ?Rec.Got {
    var i = rec.got.items.len;
    while (i > 0) {
        i -= 1;
        const g = rec.got.items[i];
        if (g.conn == conn and g.kind == kind) return g;
    }
    return null;
}

test "federation: presence and mail cross the hub both ways under host-qualified addresses" {
    try exchangeOver(.outbound);
}

test "federation: a call-in link carries the same exchange; only the direction differs" {
    try exchangeOver(.inbound);
}

/// The hub-and-member exchange over a link the hub dials (`outbound`) or
/// the member calls in on (`inbound`).
fn exchangeOver(link: PeerLinkDirection) !void {
    var net: Net = undefined;
    try net.initLink(null, link);
    defer net.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try net.hub.register(1, reg("Zenit", true), 0);
    try net.mem.register(1, reg("alice", true), 0);
    // 1. Before any link: the member is not federated, the hub lists the
    // domain down with its configured direction.
    try t.expectEqual(PeerFederation.off, net.mem.federation());
    try t.expectEqual(PeerLink.down, (try net.hub.hostList(a, 0))[0].link);
    try t.expectEqual(@as(?PeerLinkDirection, link), (try net.hub.hostList(a, 0))[0].direction);
    // 2. The link comes up: each side lists the other's peer, qualified,
    // with the host it came through.
    try net.connect(100);
    try net.pump(100);
    try t.expectEqual(PeerFederation.member, net.mem.federation());
    try t.expectEqual(@as(?PeerLinkDirection, net.mem_direction), (try net.mem.hostList(a, 0))[0].direction);
    const on_hub = listed(&net.hub, a, "box/alice") orelse return error.TestUnexpectedResult;
    try t.expectEqualStrings("box", on_hub.via_host);
    try t.expectEqual(@as(?PeerLink, .up), on_hub.link);
    try t.expectEqualStrings("boxhost", on_hub.host);
    const on_mem = listed(&net.mem, a, "hub/Zenit") orelse return error.TestUnexpectedResult;
    try t.expectEqualStrings("hub", on_mem.via_host);
    try t.expect(on_mem.live);
    try t.expect(listed(&net.mem, a, "box/alice") == null);
    // 3. alice -> hub/Zenit: the answer waits for the hub, which delivers it
    // from box/alice and answers `delivered`.
    var idb: [ID_LEN]u8 = undefined;
    const r1 = try net.mem.send(1, .{ .req = 7, .to = "hub/Zenit", .text = "hi from box" }, 200, &idb);
    try t.expect(r1.deferred);
    try net.pump(200);
    const d1 = lastOf(&net.hub_rec, 1, .deliver) orelse return error.TestUnexpectedResult;
    try t.expectEqualStrings("box/alice", d1.from);
    try t.expectEqualStrings("hi from box", d1.text);
    try t.expectEqual(@as(?PeerState, .idle), d1.sender_state);
    const rep = lastOf(&net.mem_rec, 1, .reply) orelse return error.TestUnexpectedResult;
    try t.expectEqual(@as(u32, 7), rep.req);
    try t.expectEqual(PeerOutcome.delivered, rep.outcome);
    try t.expectEqualStrings(r1.id, rep.id);
    // The member's outbound mailbox is empty once the hub stored it.
    try t.expectEqual(@as(usize, 0), net.mem.uplink().?.box.items.items.len);
    // 4. Zenit replies to the address it saw; alice gets it from hub/Zenit.
    const r2 = try net.hub.send(1, .{ .req = 8, .to = "box/alice", .text = "and back", .reply_to = d1.id }, 300, &idb);
    try t.expect(r2.deferred);
    try net.pump(300);
    const d2 = lastOf(&net.mem_rec, 1, .deliver) orelse return error.TestUnexpectedResult;
    try t.expectEqualStrings("hub/Zenit", d2.from);
    try t.expectEqualStrings("and back", d2.text);
    try t.expectEqual(PeerOutcome.delivered, (lastOf(&net.hub_rec, 1, .reply) orelse return error.TestUnexpectedResult).outcome);
    // 5. The member's own host name in an address is local to it.
    try net.mem.register(2, reg("bob", true), 300);
    try t.expectEqual(PeerOutcome.delivered, (try net.mem.send(1, .{ .to = "box/bob", .text = "local" }, 300, &idb)).outcome);
}

test "federation: new settings touch only the routes they change, and a domain that is back has its mail" {
    var net: Net = undefined;
    try net.init(null);
    defer net.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try net.hub.register(1, reg("Zenit", true), 0);
    try net.mem.register(1, reg("alice", true), 0);
    try net.connect(100);
    try net.pump(100);
    // 1. A domain comes: box's link and peers are as they were.
    try net.hub.configure(true, &.{ "late", "box" }, &.{"late"}, 200);
    try net.pump(200);
    try t.expect(lastOf(&net.hub_rec, net.hub_link, .hangup) == null);
    try t.expectEqual(@as(?PeerLink, .up), (listed(&net.hub, a, "box/alice") orelse return error.TestUnexpectedResult).link);
    const hosts = try net.hub.hostList(a, 200);
    try t.expectEqual(@as(usize, 2), hosts.len);
    try t.expectEqualStrings("late", hosts[1].host);
    try t.expectEqual(@as(?PeerLinkDirection, .inbound), hosts[1].direction);
    try t.expectEqual(@as(?PeerLinkWhy, .awaiting_dial), hosts[1].why);
    // 2. Mail waits for it; the domain goes and comes back; so does the mail.
    var idb: [ID_LEN]u8 = undefined;
    try t.expectEqual(PeerOutcome.queued, (try net.hub.send(1, .{ .to = "late/bob", .text = "wait" }, 300, &idb)).outcome);
    try net.hub.configure(true, &.{"box"}, &.{}, 400);
    try t.expectEqual(PeerOutcome.refused, (try net.hub.send(1, .{ .to = "late/bob", .text = "nobody" }, 400, &idb)).outcome);
    try net.hub.configure(true, &.{ "box", "late" }, &.{"late"}, 500);
    try t.expectEqual(@as(usize, 1), net.hub.routeNamed("late").?.box.items.items.len);
    // 3. box goes: its link is hung up and its peers are gone.
    try net.hub.configure(true, &.{"late"}, &.{"late"}, 600);
    try t.expect(lastOf(&net.hub_rec, net.hub_link, .hangup) != null);
    try t.expect(listed(&net.hub, a, "box/alice") == null);
    // 4. No hub any more: no route is left, the peer here is.
    try net.hub.configure(false, &.{}, &.{}, 700);
    try t.expectEqual(PeerFederation.off, net.hub.federation());
    try t.expect(net.hub.addressOf(1) != null);
    // 5. A member whose link its config closed forgets what the hub said.
    net.mem.connGone(net.mem_link, 800);
    try t.expect(listed(&net.mem, a, "hub/Zenit") != null);
    try net.mem.configure(false, &.{}, &.{}, 800);
    try t.expect(listed(&net.mem, a, "hub/Zenit") == null);
}

test "federation: a host takes another name only while no link knows it by the old one" {
    var net: Net = undefined;
    try net.init(null);
    defer net.deinit();
    try net.connect(100);
    try t.expect(!try net.mem.rename("other"));
    net.cut(200);
    try t.expect(!net.mem.helloRefused());
    net.mem.linkWhy("", .refused, "no such domain", 2000, 300);
    try t.expect(net.mem.helloRefused());
    try t.expect(try net.mem.rename("other"));
    try t.expect(!try net.mem.rename("other"));
    try t.expectEqualStrings("other", net.mem.host);
}

test "federation: presence facts cross the link, and the far broker judges a dormant recipient" {
    var net: Net = undefined;
    try net.init(null);
    defer net.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const MIN: i64 = 60_000;
    try net.hub.register(1, regSlow("Zenit"), 0);
    var bob = regSlow("bob");
    bob.model = "Opus";
    bob.facts = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"context_used_tokens\":400000}", .{});
    try net.mem.register(1, bob, 0);
    try net.connect(100);
    try net.pump(100);
    // 1. The hub lists box/bob with the state, model and facts his own
    // broker holds, not as unknown.
    const on_hub = listed(&net.hub, a, "box/bob") orelse return error.TestUnexpectedResult;
    try t.expectEqual(PeerState.idle, on_hub.state);
    try t.expectEqualStrings("Opus", on_hub.model);
    try t.expectEqual(@as(i64, 400000), on_hub.facts.?.object.get("context_used_tokens").?.integer);
    // 2. Silent an hour with 400k of context: mail from the hub reaches him
    // as slow mail, judged where his presence lives.
    var idb: [ID_LEN]u8 = undefined;
    const r = try net.hub.send(1, .{ .req = 4, .to = "box/bob", .text = "later is fine" }, 61 * MIN, &idb);
    try t.expect(r.deferred);
    try net.pump(61 * MIN);
    const got = lastOf(&net.mem_rec, 1, .deliver) orelse return error.TestUnexpectedResult;
    try t.expect(got.quiet);
    const rep = lastOf(&net.hub_rec, 1, .reply) orelse return error.TestUnexpectedResult;
    try t.expectEqual(PeerOutcome.queued_slow, rep.outcome);
    try t.expectEqual(@as(?RefuseReason, .dormant), rep.reason);
}

test "work: what a worker reads off a live peer's screen lists with it, crosses the hub, and ends with its server" {
    var net: Net = undefined;
    try net.init(null);
    defer net.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try net.hub.register(1, regSlow("Zenit"), 0);
    try net.mem.register(1, regSlow("bob"), 0);
    try net.connect(100);
    // 1. Nothing read yet: no work listed.
    try t.expect((listed(&net.mem, a, "bob") orelse return error.TestUnexpectedResult).work == null);
    // 2. Bob's worker reports two subagents and a shell: his broker lists
    // them and its presence carries them to the hub.
    net.mem.setWork("bob", .{ .subagents = 2, .shells = 1 });
    try net.pump(200);
    try t.expectEqual(PeerWork{ .subagents = 2, .shells = 1 }, (listed(&net.mem, a, "bob") orelse return error.TestUnexpectedResult).work.?);
    try t.expectEqual(PeerWork{ .subagents = 2, .shells = 1 }, (listed(&net.hub, a, "box/bob") orelse return error.TestUnexpectedResult).work.?);
    // 3. All of it ended: nothing listed.
    net.mem.setWork("bob", .{});
    try net.pump(300);
    try t.expect((listed(&net.hub, a, "box/bob") orelse return error.TestUnexpectedResult).work == null);
    // 4. A report outlives no server: a later one of the address starts clean.
    net.mem.setWork("bob", .{ .monitors = 1 });
    net.mem.deregister(1, 400);
    try net.mem.register(2, regSlow("bob"), 500);
    try t.expect((listed(&net.mem, a, "bob") orelse return error.TestUnexpectedResult).work == null);
    // 5. Its app arrives with its client's `initialize`, as an update: the
    // roster changed, so its session's worker is told which reader to use.
    const gen = net.mem.roster_gen;
    var named = regSlow("bob");
    named.app = "opencode";
    try net.mem.register(2, named, 600);
    try t.expect(net.mem.roster_gen != gen);
}

test "federation: a dropped link queues host_unreachable and delivers once when it is back, across skewed clocks" {
    var net: Net = undefined;
    try net.init(null);
    defer net.deinit();
    // The member's clock is three hours ahead of the hub's: every time
    // below is right on the clock of the broker that reports it.
    const S: i64 = 3 * 3600_000;
    net.skew = S;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try net.hub.register(1, reg("Zenit", true), 50);
    try net.mem.register(1, reg("alice", true), S + 50);
    try net.connect(100);
    try net.pump(100);
    // 1. Relayed presence: each side reads the other's last_seen on its own clock.
    try t.expectEqual(@as(i64, 50), (listed(&net.hub, a, "box/alice") orelse return error.TestUnexpectedResult).last_seen_ms);
    try t.expectEqual(S + 50, (listed(&net.mem, a, "hub/Zenit") orelse return error.TestUnexpectedResult).last_seen_ms);
    // 2. The link drops: the remote peer stays listed, link down.
    net.cut(1000);
    try t.expectEqual(@as(?PeerLink, .down), (listed(&net.hub, a, "box/alice") orelse return error.TestUnexpectedResult).link);
    try t.expectEqual(@as(?PeerLink, .down), (listed(&net.mem, a, "hub/Zenit") orelse return error.TestUnexpectedResult).link);
    // 3. A send now is queued with the reason, answered at once.
    var idb: [ID_LEN]u8 = undefined;
    const r = try net.mem.send(1, .{ .to = "hub/Zenit", .text = "while down" }, S + 1100, &idb);
    try t.expectEqual(PeerOutcome.queued, r.outcome);
    try t.expectEqual(@as(?RefuseReason, .host_unreachable), r.reason);
    try t.expect(!r.deferred);
    // 4. Back up: delivered once, with its age on the member's clock; the
    // outbound box empties.
    try net.connect(3000);
    try net.pump(3000);
    try t.expectEqual(@as(usize, 1), net.hub_rec.count(1, .deliver));
    const d = lastOf(&net.hub_rec, 1, .deliver) orelse return error.TestUnexpectedResult;
    try t.expectEqual(@as(i64, 1900), d.age_ms);
    try t.expectEqual(@as(usize, 0), net.mem.uplink().?.box.items.items.len);
    // 5. A redelivery of the same id (its `stored` answer lost) is
    // recognised: answered again, never delivered twice.
    const again = Relay{ .kind = .mail, .id = d.id, .from = .{ .address = "alice" }, .to = "hub/Zenit", .text = "while down", .age_ms = 2000 };
    try net.hub.relayIn(net.hub_link, again, 3100);
    try net.pump(3100);
    try t.expectEqual(@as(usize, 1), net.hub_rec.count(1, .deliver));
    // 6. Mail queued on the hub for an offline name expires a TTL after it
    // was sent on the hub's clock, and the event's wait crosses back as is.
    // (Zenit acks first, so only Qq's mail can expire.)
    try t.expectEqual(@as(usize, 1), net.hub.ack(1, &.{d.id}, 0));
    try net.hub.register(2, reg("Qq", true), 3100);
    net.hub.deregister(2, 3100);
    _ = try net.mem.send(1, .{ .to = "hub/Qq", .text = "later" }, S + 3150, &idb);
    try net.pump(3150);
    net.hub.sweep(3150 + 10_000 - 1);
    try net.pump(3150 + 10_000 - 1);
    try t.expect(lastOf(&net.mem_rec, 1, .event) == null);
    net.hub.sweep(3150 + 10_000);
    try net.pump(3150 + 10_000);
    const ex = lastOf(&net.mem_rec, 1, .event) orelse return error.TestUnexpectedResult;
    try t.expectEqual(PeerOutcome.expired, ex.outcome);
    try t.expectEqualStrings("hub/Qq", ex.to);
    try t.expectEqual(@as(i64, 10_000), ex.queued_ms);
    // 7. A send in flight when the link drops is answered queued.
    const r3 = try net.mem.send(1, .{ .req = 4, .to = "hub/Zenit", .text = "in flight" }, S + 13_200, &idb);
    try t.expect(r3.deferred);
    net.cut(13_300);
    const rep = lastOf(&net.mem_rec, 1, .reply) orelse return error.TestUnexpectedResult;
    try t.expectEqual(PeerOutcome.queued, rep.outcome);
    try t.expectEqual(@as(?RefuseReason, .host_unreachable), rep.reason);
    try t.expectEqual(@as(usize, 1), net.mem.uplink().?.box.items.items.len);
}

test "federation: far refusals and expiry come back to the sender" {
    var net: Net = undefined;
    try net.init(null);
    defer net.deinit();
    try net.hub.register(1, reg("Zenit", true), 0);
    try net.mem.register(1, reg("alice", true), 0);
    try net.mem.register(2, reg("mike", true), 0);
    net.mem.deregister(2, 10);
    try net.connect(0);
    try net.pump(0);
    var idb: [ID_LEN]u8 = undefined;
    // 1. An unknown name on the far host: the far broker's refusal is the reply.
    _ = try net.hub.send(1, .{ .req = 1, .to = "box/Nobody", .text = "?" }, 100, &idb);
    try net.pump(100);
    const rep = lastOf(&net.hub_rec, 1, .reply) orelse return error.TestUnexpectedResult;
    try t.expectEqual(PeerOutcome.refused, rep.outcome);
    try t.expectEqual(@as(?RefuseReason, .unknown_address), rep.reason);
    // 2. Sent while the link is down, refused later: the sender gets an event.
    net.cut(200);
    _ = try net.hub.send(1, .{ .to = "box/Nobody", .text = "?" }, 300, &idb);
    try net.connect(400);
    try net.pump(400);
    const ev = lastOf(&net.hub_rec, 1, .event) orelse return error.TestUnexpectedResult;
    try t.expectEqual(PeerOutcome.refused, ev.outcome);
    try t.expectEqual(@as(?RefuseReason, .unknown_address), ev.reason);
    try t.expectEqualStrings("box/Nobody", ev.to);
    // 3. Queued for an offline durable name over there, it expires there;
    // the event crosses back, naming the recipient as the sender knows it.
    _ = try net.hub.send(1, .{ .req = 2, .to = "box/mike", .text = "later" }, 500, &idb);
    try net.pump(500);
    const q = lastOf(&net.hub_rec, 1, .reply) orelse return error.TestUnexpectedResult;
    try t.expectEqual(PeerOutcome.queued, q.outcome);
    try t.expectEqual(@as(?PeerState, .gone), q.to_state);
    net.mem.sweep(500 + 10_000);
    try net.pump(500 + 10_000);
    const ex = lastOf(&net.hub_rec, 1, .event) orelse return error.TestUnexpectedResult;
    try t.expectEqual(PeerOutcome.expired, ex.outcome);
    try t.expectEqualStrings("box/mike", ex.to);
    try t.expect(ex.kept);
    // 4. The hub's outbound mail expires too while the link is down.
    net.cut(20_000);
    _ = try net.hub.send(1, .{ .to = "box/alice", .text = "never" }, 20_000, &idb);
    net.hub.sweep(30_000);
    const ex2 = lastOf(&net.hub_rec, 1, .event) orelse return error.TestUnexpectedResult;
    try t.expectEqual(PeerOutcome.expired, ex2.outcome);
    try t.expectEqualStrings("box/alice", ex2.to);
    // It never reached the other host, which would keep it: it is gone.
    try t.expect(!ex2.kept);
}

test "federation: trust gate, unknown and unsupported hosts" {
    var net: Net = undefined;
    try net.init(null);
    defer net.deinit();
    try net.hub.register(1, reg("Zenit", true), 0);
    var idb: [ID_LEN]u8 = undefined;
    // 1. A relay on a connection that never said hello is refused, on
    // either side; a hub never becomes a member.
    const mail = Relay{ .kind = .mail, .id = "m-abcdefgh", .from = .{ .address = "x" }, .to = "Zenit", .text = "forged" };
    try t.expectError(error.NotLinked, net.mem.relayIn(77, mail, 0));
    try t.expectError(error.NotLinked, net.hub.relayIn(77, mail, 0));
    try t.expectError(error.NotLinked, net.hub.uplinkUp(77, .{ .host = "h", .as = "a" }, .inbound, 0, 0));
    try t.expectEqual(@as(usize, 0), net.hub_rec.count(1, .deliver));
    // 2. A member speaks only for its own peers: a qualified `from` is refused.
    try net.connect(0);
    try net.pump(0);
    try net.hub.relayIn(net.hub_link, .{ .kind = .mail, .id = "m-abcdefgi", .from = .{ .address = "hub/Zenit" }, .to = "hub/Zenit", .text = "forged" }, 10);
    try t.expectEqual(@as(usize, 0), net.hub_rec.count(1, .deliver));
    // 3. An unknown host is refused on the hub; an old daemon's host is
    // listed unsupported and refused `federation_unavailable`.
    try t.expectEqual(@as(?RefuseReason, .unknown_address), (try net.hub.send(1, .{ .to = "nope/x", .text = "?" }, 20, &idb)).reason);
    net.hub.linkUnsupported("box", 30);
    try t.expectEqual(@as(?RefuseReason, .federation_unavailable), (try net.hub.send(1, .{ .to = "box/x", .text = "?" }, 40, &idb)).reason);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try t.expectEqual(PeerLink.unsupported, (try net.hub.hostList(arena.allocator(), 0))[0].link);
}

test "federation: the outbound mailbox and membership survive a restart" {
    var td = pathz.TempDir.make("peerfed") orelse return error.SkipZigTest;
    defer td.remove();
    {
        var net: Net = undefined;
        try net.init(td.path());
        defer net.deinit();
        try net.mem.register(1, reg("alice", true), 0);
        try net.connect(0);
        net.cut(10);
        var idb: [ID_LEN]u8 = undefined;
        _ = try net.mem.send(1, .{ .to = "hub/Zenit", .text = "kept" }, 20, &idb);
    }
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .dir = td.path(), .host = "boxhost", .emit = rec.emit() });
    defer s.deinit();
    s.load(0);
    try t.expectEqual(PeerFederation.member, s.federation());
    try t.expectEqual(@as(usize, 1), s.uplink().?.box.items.items.len);
    try t.expectEqualStrings("hub/Zenit", s.uplink().?.box.items.items[0].item.to);
    // A peer list never shows the outbound mailbox as a peer.
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    for (try s.list(arena.allocator(), 0)) |p| try t.expect(!std.mem.startsWith(u8, p.address, ROUTE_PREFIX));
}

test "a polling recipient: its delivery and its list entry say so, across the hub too; an older server is unknown, never polling" {
    var net: Net = undefined;
    try net.init(null);
    defer net.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var zenit = regSlow("Zenit");
    zenit.armed = false;
    var qq = regSlow("Qq");
    qq.armed = true;
    try net.hub.register(1, zenit, 0);
    try net.hub.register(2, qq, 0);
    try net.hub.register(3, regSlow("Old"), 0);
    // 1. Delivered either way; only the unarmed recipient polls.
    var idb: [ID_LEN]u8 = undefined;
    const to_z = try net.hub.send(2, .{ .to = "Zenit", .text = "x" }, 10, &idb);
    try t.expectEqual(PeerOutcome.delivered, to_z.outcome);
    try t.expect(to_z.to_polls);
    try t.expect(!(try net.hub.send(1, .{ .to = "Qq", .text = "x" }, 10, &idb)).to_polls);
    try t.expect(!(try net.hub.send(1, .{ .to = "Old", .text = "x" }, 10, &idb)).to_polls);
    try t.expect((listed(&net.hub, a, "Zenit") orelse return error.TestUnexpectedResult).polls);
    try t.expect(!(listed(&net.hub, a, "Qq") orelse return error.TestUnexpectedResult).polls);
    try t.expect(!(listed(&net.hub, a, "Old") orelse return error.TestUnexpectedResult).polls);
    // 2. Its server arms (a follower attached): the mark goes, and comes back.
    zenit.armed = true;
    try net.hub.register(1, zenit, 20);
    try t.expect(!(listed(&net.hub, a, "Zenit") orelse return error.TestUnexpectedResult).polls);
    zenit.armed = false;
    try net.hub.register(1, zenit, 30);
    // 3. A to_list answers it per recipient.
    const many = try net.hub.sendMany(a, 2, .{ .to_list = &.{ "Zenit", "Old" }, .text = "both" }, 40, &idb);
    try t.expect(many.results[0].to_polls and !many.results[1].to_polls);
    // 4. Across the hub: the member's sender is told, and lists it so.
    try net.mem.register(1, regSlow("alice"), 50);
    try net.connect(50);
    try net.pump(50);
    try t.expect((listed(&net.mem, a, "hub/Zenit") orelse return error.TestUnexpectedResult).polls);
    try t.expect(!(listed(&net.mem, a, "hub/Qq") orelse return error.TestUnexpectedResult).polls);
    const far = try net.mem.send(1, .{ .req = 9, .to = "hub/Zenit", .text = "from afar" }, 60, &idb);
    try t.expect(far.deferred);
    try net.pump(60);
    const rep = lastOf(&net.mem_rec, 1, .reply) orelse return error.TestUnexpectedResult;
    try t.expectEqual(PeerOutcome.delivered, rep.outcome);
    try t.expect(rep.to_polls);
}

/// The local entry for `address` in a list taken at `now`.
fn listedAt(s: *Store, arena: std.mem.Allocator, address: []const u8, now: i64) ?PeerInfo {
    for (s.list(arena, now) catch return null) |p| if (std.mem.eql(u8, p.address, address)) return p;
    return null;
}

test "a session whose server is gone but whose hooks still report reads no_mcp, for HOOK_FRESH_MS, across the hub too" {
    var net: Net = undefined;
    try net.init(null);
    defer net.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = &net.hub;
    var zenit = regSlow("Zenit");
    zenit.client_pid = 4242;
    try s.register(1, zenit, 0);
    try s.register(2, regSlow("Qq"), 0);
    s.deregister(1, 100);
    // 1. Gone, and nothing reported yet.
    try t.expect(!(listedAt(s, a, "Zenit", 200) orelse return error.TestUnexpectedResult).no_mcp);
    // 2. A process under another client matches nothing; one under its
    // client (the nearest ancestor that started its server) names it.
    try t.expect(s.hookPresence(.{ .ancestry = &.{ 999, 1 }, .state = .working }, 300) == null);
    try t.expectEqualStrings("Zenit", s.hookPresence(.{ .ancestry = &.{ 5000, 4242, 1 }, .state = .working }, 300) orelse return error.TestUnexpectedResult);
    const p = listedAt(s, a, "Zenit", 400) orelse return error.TestUnexpectedResult;
    try t.expect(p.no_mcp and !p.live);
    try t.expectEqual(PeerState.gone, p.state);
    try t.expectEqual(@as(i64, 300), p.last_seen_ms);
    // 3. A message to it waits, and the sender is told why.
    var idb: [ID_LEN]u8 = undefined;
    const r = try s.send(2, .{ .to = "Zenit", .text = "x" }, 500, &idb);
    try t.expectEqual(PeerOutcome.queued, r.outcome);
    try t.expect(r.to_no_mcp);
    // 4. Across the hub, with its presence.
    try net.mem.register(1, regSlow("alice"), 500);
    try net.connect(500);
    try net.pump(500);
    try t.expect((listed(&net.mem, a, "hub/Zenit") orelse return error.TestUnexpectedResult).no_mcp);
    // 5. Stale past HOOK_FRESH_MS: gone again, and the members hear it.
    const late = 300 + HOOK_FRESH_MS + 1;
    try t.expect(!(listedAt(s, a, "Zenit", late) orelse return error.TestUnexpectedResult).no_mcp);
    try net.pump(late);
    try t.expect(!(listed(&net.mem, a, "hub/Zenit") orelse return error.TestUnexpectedResult).no_mcp);
    try t.expect(!(try s.send(2, .{ .to = "Zenit", .text = "y" }, late, &idb)).to_no_mcp);
    // 6. Its SessionEnd hook ends it at once.
    _ = s.hookPresence(.{ .ancestry = &.{4242}, .state = .working }, late + 10);
    _ = s.hookPresence(.{ .ancestry = &.{4242}, .state = .gone }, late + 20);
    try t.expect(!(listedAt(s, a, "Zenit", late + 30) orelse return error.TestUnexpectedResult).no_mcp);
    // 7. A server back at the address is simply live; hooks go to it.
    _ = s.hookPresence(.{ .ancestry = &.{4242} }, late + 40);
    try s.register(3, zenit, late + 50);
    const back = listedAt(s, a, "Zenit", late + 60) orelse return error.TestUnexpectedResult;
    try t.expect(back.live and !back.no_mcp);
    try t.expect(s.hookPresence(.{ .ancestry = &.{4242}, .state = .working }, late + 70) == null);
}

test "the assistants present are the live ones, and those whose session outlives its server with what it last said" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .emit = rec.emit() });
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var zenit = regSlow("p-3fa9c2e1");
    zenit.client_pid = 4242;
    zenit.state = .working;
    zenit.model = "Opus";
    zenit.facts = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"context_used_percent\":41.6}", .{});
    try s.register(1, zenit, 0);
    try s.setSubject("p-3fa9c2e1", "the parser");
    try s.setNote("p-3fa9c2e1", "writing tests", 10);
    // 1. A live one says all there is to say; a stale note is none.
    var got = try s.present(a, 20);
    try t.expectEqual(@as(usize, 1), got.len);
    try t.expect(got[0].live);
    try t.expectEqual(PeerState.working, got[0].state);
    try t.expectEqualStrings("the parser", got[0].subject);
    try t.expectEqualStrings("writing tests", got[0].note);
    try t.expectEqualStrings("Opus", got[0].model);
    try t.expectEqual(@as(?u8, 42), got[0].context_pct);
    try t.expectEqualStrings("", (try s.present(a, 10 + NOTE_STALE_MS + 1))[0].note);
    // 2. Its server stops: gone, until a hook says that the session runs.
    s.deregister(1, 100);
    try t.expectEqual(@as(usize, 0), (try s.present(a, 110)).len);
    _ = s.hookPresence(.{ .ancestry = &.{4242} }, 120);
    got = try s.present(a, 130);
    try t.expectEqual(@as(usize, 1), got.len);
    try t.expect(!got[0].live);
    try t.expectEqual(PeerState.working, got[0].state);
    try t.expectEqualStrings("the parser", got[0].subject);
    try t.expectEqualStrings("", got[0].note);
    try t.expectEqual(@as(?u8, null), got[0].context_pct);
    // 3. The hooks' later word counts, and their silence.
    _ = s.hookPresence(.{ .ancestry = &.{4242}, .state = .waiting_user }, 140);
    try t.expectEqual(PeerState.waiting_user, (try s.present(a, 150))[0].state);
    try t.expectEqual(@as(usize, 0), (try s.present(a, 140 + HOOK_FRESH_MS + 1)).len);
    // 4. The session ended; the next one in its place has not said anything.
    _ = s.hookPresence(.{ .ancestry = &.{4242}, .state = .gone }, 160);
    try t.expectEqual(@as(usize, 0), (try s.present(a, 170)).len);
    _ = s.hookPresence(.{ .ancestry = &.{4242} }, 180);
    try t.expectEqual(PeerState.unknown, (try s.present(a, 190))[0].state);
    // 5. Back, its server is the only voice again.
    zenit.state = .idle;
    try s.register(2, zenit, 200);
    got = try s.present(a, 210);
    try t.expectEqual(@as(usize, 1), got.len);
    try t.expect(got[0].live and got[0].state == .idle);
}

test "a conversation is resumed by what its client reported last, to its servers and past them" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .emit = rec.emit() });
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const expectId = struct {
        fn call(st: *const Store, a: std.mem.Allocator, want: []const u8, now: i64) !void {
            const got = try st.present(a, now);
            try t.expectEqual(@as(usize, 1), got.len);
            try t.expectEqualStrings(want, got[0].conversation);
        }
    }.call;
    const a = arena.allocator();
    var zenit = regSlow("p-3fa9c2e1");
    zenit.client_pid = 4242;
    try s.register(1, zenit, 0);
    try expectId(&s, a, "", 5);
    // 1. Its server says it again with every change, or that it has not heard.
    for ([_]struct { report: ?[]const u8, want: []const u8 }{
        .{ .report = "0f3a-1", .want = "0f3a-1" },
        .{ .report = null, .want = "0f3a-1" },
        .{ .report = "7b2c-2", .want = "7b2c-2" },
        // Whatever goes on now, it is not the one before.
        .{ .report = "--model", .want = "" },
        .{ .report = "7b2c-2", .want = "7b2c-2" },
    }) |r| {
        zenit.conversation = r.report;
        try s.register(1, zenit, 10);
        try expectId(&s, a, r.want, 10);
    }
    // 2. The server stops, the hooks go on.
    s.deregister(1, 20);
    _ = s.hookPresence(.{ .ancestry = &.{4242} }, 30);
    try expectId(&s, a, "7b2c-2", 30);
    _ = s.hookPresence(.{ .ancestry = &.{4242}, .conversation = "9d4e-3" }, 40);
    try expectId(&s, a, "9d4e-3", 40);
    // 3. The same client starts its server again, which has heard nothing yet.
    zenit.conversation = null;
    try s.register(2, zenit, 50);
    try expectId(&s, a, "9d4e-3", 50);
    // 4. Another client at this address has a conversation of its own.
    s.deregister(2, 60);
    zenit.client_pid = 4300;
    try s.register(3, zenit, 70);
    try expectId(&s, a, "", 70);
    // 5. The end of one is not the start of the next.
    zenit.conversation = "c0de-4";
    try s.register(3, zenit, 80);
    s.deregister(3, 90);
    _ = s.hookPresence(.{ .ancestry = &.{4300}, .state = .gone }, 100);
    _ = s.hookPresence(.{ .ancestry = &.{4300} }, 110);
    try expectId(&s, a, "", 110);
}

test "a context percentage is a whole number from 0 to 100, or unknown" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    for ([_]struct { json: []const u8, want: ?u8 }{
        .{ .json = "{\"context_used_percent\":14}", .want = 14 },
        .{ .json = "{\"context_used_percent\":99.7}", .want = 100 },
        .{ .json = "{\"context_used_percent\":131}", .want = 100 },
        .{ .json = "{\"context_used_percent\":0}", .want = 0 },
        .{ .json = "{\"context_used_percent\":-1}", .want = null },
        .{ .json = "{\"context_used_percent\":\"14\"}", .want = null },
        .{ .json = "{\"cost_usd\":1.5}", .want = null },
        .{ .json = "[14]", .want = null },
    }) |case| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), case.json, .{});
        try t.expectEqual(case.want, contextPercent(v));
    }
    try t.expectEqual(@as(?u8, null), contextPercent(null));
}

test "a link that is not up says why: its host line and its peers, with when it is dialed again; up clears it" {
    var net: Net = undefined;
    try net.init(null);
    defer net.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try net.mem.register(1, regSlow("alice"), 0);
    // 1. The first dial reads dialing.
    net.hub.linkDialing("box");
    try t.expectEqual(@as(?PeerLinkWhy, .dialing), (try net.hub.hostList(a, 0))[0].why);
    // 2. Up: no reason; the far peers are listed up.
    try net.connect(10);
    try net.pump(10);
    try t.expectEqual(@as(?PeerLinkWhy, null), (try net.hub.hostList(a, 10))[0].why);
    try t.expectEqual(@as(?PeerLinkWhy, null), (listed(&net.hub, a, "box/alice") orelse return error.TestUnexpectedResult).link_why);
    // 3. Cut, and the redial fails: the host line carries why, what said
    // so and when it is dialed again; each of its peers the why.
    net.cut(20);
    net.hub.linkWhy("box", .@"unreachable", "ssh: connect to host box port 22: Connection refused", 40_000, 30);
    const h = (try net.hub.hostList(a, 10_030))[0];
    try t.expectEqual(PeerLink.down, h.link);
    try t.expectEqual(@as(?PeerLinkWhy, .@"unreachable"), h.why);
    try t.expectEqualStrings("ssh: connect to host box port 22: Connection refused", h.detail);
    try t.expectEqual(@as(i64, 30_000), h.retry_in_ms);
    try t.expectEqual(@as(?PeerLinkWhy, .@"unreachable"), (listed(&net.hub, a, "box/alice") orelse return error.TestUnexpectedResult).link_why);
    // 4. The redial keeps the last failure's reason, marked redialing.
    net.hub.linkDialing("box");
    const r = (try net.hub.hostList(a, 40_030))[0];
    try t.expect(r.redialing and r.why.? == .@"unreachable" and r.retry_in_ms == 0);
    // 5. The member, whose hub dials it, waits for the hub.
    try t.expectEqual(@as(?PeerLinkWhy, .awaiting_dial), (try net.mem.hostList(a, 40_030))[0].why);
    // 6. A long detail is cut on a UTF-8 boundary.
    net.hub.linkWhy("box", .refused, repeat("é", 200), 0, 50_000);
    try t.expect((try net.hub.hostList(a, 50_000))[0].detail.len <= LINK_DETAIL_MAX);
    // 7. Up again clears it on both sides.
    try net.connect(60_000);
    try net.pump(60_000);
    try t.expectEqual(@as(?PeerLinkWhy, null), (try net.hub.hostList(a, 60_000))[0].why);
    try t.expectEqual(@as(?PeerLinkWhy, null), (try net.mem.hostList(a, 60_000))[0].why);
}

test "an inbound domain whose member has not called in waits for it, again after it hangs up" {
    var net: Net = undefined;
    try net.initLink(null, .inbound);
    defer net.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqual(@as(?PeerLinkWhy, .awaiting_dial), (try net.hub.hostList(a, 0))[0].why);
    try net.connect(0);
    try t.expectEqual(@as(?PeerLinkWhy, null), (try net.hub.hostList(a, 0))[0].why);
    net.cut(10);
    try t.expectEqual(@as(?PeerLinkWhy, .awaiting_dial), (try net.hub.hostList(a, 10))[0].why);
}

test "what became of a message, and mail that expired while away, name the alias beside the address" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try Store.init(t.allocator, .{ .ttl_ms = 1000, .emit = rec.emit() });
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var zenit = regPane("3fa9c2e1");
    zenit.alias = "zenit";
    var qq = regPane("9c04e2d7");
    qq.alias = "qq";
    try s.register(1, zenit, 0);
    try s.register(2, qq, 0);
    s.deregister(2, 0);
    var idb: [ID_LEN]u8 = undefined;
    try t.expectEqual(PeerOutcome.queued, (try s.send(1, .{ .to = "qq", .text = "late" }, 100, &idb)).outcome);
    s.deregister(1, 200);
    s.sweep(1100);
    // 1. The sender's expiry event names qq, its address beside it.
    try s.register(3, zenit, 1200);
    s.flush(3, 1200);
    const ev = lastOf(&rec, 3, .event) orelse return error.TestUnexpectedResult;
    try t.expectEqualStrings("p-9c04e2d7", ev.to);
    try t.expectEqualStrings("qq", ev.to_alias);
    // 2. Never read for a week: qq's next server learns so, from zenit.
    s.sweep(1100 + LATE_KEEP_MS);
    qq.wakes_held = true;
    try s.register(4, qq, 1100 + LATE_KEEP_MS);
    const me = (try s.selfInfo(arena.allocator(), 4)).?;
    try t.expectEqualStrings("p-3fa9c2e1", me.expired_while_away[0].from);
    try t.expectEqualStrings("zenit", me.expired_while_away[0].from_alias);
    // 3. Unread mail of an anon peer that leaves ends with its alias too.
    try s.register(5, .{ .app = "cli", .alias = "temp", .slow_mail = true }, 1400);
    try t.expectEqualStrings("temp", s.aliasOf(s.addressOf(5).?));
    _ = try s.send(3, .{ .to = "temp", .text = "never read" }, 1500, &idb);
    s.deregister(5, 1600);
    const gone = lastOf(&rec, 3, .event) orelse return error.TestUnexpectedResult;
    try t.expectEqual(@as(?RefuseReason, .not_durable_gone), gone.reason);
    try t.expectEqualStrings("temp", gone.to_alias);
}

fn warnsWith(rec: *const Rec, needle: []const u8) usize {
    var n: usize = 0;
    for (rec.got.items) |g| n += @intFromBool(g.kind == .warn and std.mem.indexOf(u8, g.text, needle) != null);
    return n;
}

fn callinHub(rec: *Rec) !Store {
    return Store.init(t.allocator, .{ .host = "hub", .hub = true, .domains = &.{"box"}, .inbound = &.{"box"}, .emit = rec.emit() });
}

test "federation: a member's own daemon replaces its call-in; another is refused while it is live, and gets in once it falls silent" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try callinHub(&rec);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const real = Instance{ .id = "k3f9", .pid = 10, .socket = "/r/box.sock" };
    const stray = Instance{ .id = "zz21", .pid = 11, .socket = "/r/mcp.sock" };
    // 1. Nobody holds it: the real daemon takes it.
    try t.expect(s.admit("box", real) == .take);
    s.linkUp("box", 7, .{ .instance = real, .beats = true }, 100, 0);
    // 2. The same daemon calls in again (its old link half dead): replaced,
    //    the old connection hung up.
    try t.expect(s.admit("box", real) == .replace);
    s.linkUp("box", 9, .{ .instance = real, .beats = true }, 200, 1_000);
    try t.expectEqual(@as(usize, 1), rec.count(7, .hangup));
    try t.expectEqual(@as(usize, 1), warnsWith(&rec, "linked again"));
    // 3. Another daemon of that host, and one that names none, are refused
    //    naming the holder; the link stays up on 9.
    const held = s.admit("box", stray);
    try t.expect(held == .refuse);
    try t.expectEqualStrings("k3f9", held.refuse.holder.id);
    try t.expect(s.admit("box", .{}) == .refuse);
    try t.expectEqual(PeerLink.up, (try s.hostList(a, 300))[0].link);
    // 4. It beats every BEAT_MS while heard, and the beat goes to 9.
    s.beat(300, 1_000 + peerhold.BEAT_MS);
    try t.expectEqual(@as(usize, 1), rec.count(9, .beat));
    s.linkHeard(9, 1_000 + peerhold.BEAT_MS);
    s.beat(300, 1_000 + peerhold.BEAT_MS + peerhold.SILENCE_MS);
    try t.expectEqual(@as(usize, 0), rec.count(9, .hangup));
    // 5. Silent past the bound: closed, listed waiting for the call-in, and
    //    the other daemon gets in.
    s.beat(400, 1_000 + peerhold.BEAT_MS + peerhold.SILENCE_MS + 1);
    try t.expectEqual(@as(usize, 1), rec.count(9, .hangup));
    try t.expectEqual(@as(usize, 1), warnsWith(&rec, "nothing heard over the link to box"));
    const down = (try s.hostList(a, 400))[0];
    try t.expectEqual(PeerLink.down, down.link);
    try t.expectEqual(@as(?PeerLinkWhy, .awaiting_dial), down.why);
    try t.expect(s.admit("box", stray) == .take);
}

test "federation: members that name no daemon replace each other as before, and a flapping link warns once and says so" {
    var rec = Rec.init();
    defer rec.deinit();
    var s = try callinHub(&rec);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Two old member daemons take turns every 2.2 s, as aeor's did.
    var mono: i64 = 0;
    var conn: u32 = 1;
    s.linkUp("box", conn, .{}, 0, mono);
    for (0..8) |_| {
        try t.expect(s.admit("box", .{}) == .replace);
        conn += 1;
        mono += 2_200;
        s.linkUp("box", conn, .{}, mono, mono);
    }
    try t.expectEqual(@as(usize, peerhold.FLAP_MAX), warnsWith(&rec, "linked again"));
    try t.expectEqual(@as(usize, 1), warnsWith(&rec, "is FLAPPING"));
    const up = (try s.hostList(a, mono))[0];
    try t.expectEqual(PeerLink.up, up.link);
    try t.expectEqual(@as(?PeerLinkWhy, .flapping), up.why);
    try t.expect(std.mem.indexOf(u8, up.detail, "older build") != null);
    // Left alone a whole window, it settles: said once, and no reason left.
    s.beat(mono, mono + peerhold.FLAP_WINDOW_MS);
    try t.expectEqual(@as(usize, 1), warnsWith(&rec, "stopped flapping"));
    try t.expectEqual(@as(?PeerLinkWhy, null), (try s.hostList(a, mono))[0].why);
    // An old member never beats: its link is never timed out.
    s.beat(mono, mono + 100 * peerhold.SILENCE_MS);
    try t.expectEqual(PeerLink.up, (try s.hostList(a, mono))[0].link);
    try t.expectEqual(@as(usize, 0), rec.count(conn, .beat));
}

test "federation: a member keeps the hub that holds its uplink; a second hub is refused, the same one replaces it" {
    var net: Net = undefined;
    try net.init(null);
    defer net.deinit();
    net.hub_daemon = .{ .id = "hub1", .pid = 20, .socket = "/r/hub.sock" };
    net.beats = true;
    try net.connect(0);
    try t.expect(net.mem.admit("", .{ .id = "hub2", .pid = 21 }) == .refuse);
    try t.expect(net.mem.admit("", net.hub_daemon) == .replace);
    // The hub holding it hangs up: the second hub may link.
    net.mem.connGone(net.mem_link, 10);
    try t.expect(net.mem.admit("", .{ .id = "hub2", .pid = 21 }) == .take);
}
