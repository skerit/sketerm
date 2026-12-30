//! Peer messaging on the broker: the `peer_*` frame handlers over the
//! `peermail.Store`, keyed by `Client.id` (never a `*Client`: reap
//! phase 2 deregisters a dying connection by id). A worker holds no
//! peers and refuses every `peer_*` frame, naming why.
//!
//! Federation: on a hub (`peer_hub`) or a call-in member
//! (`peer_hub_domain`) the broker also owns the `peerlink.Links` it dials;
//! a link dialed TO this broker arrives as a client that says
//! `peer_hub_hello` (on a member) or `peer_member_hello` (on a hub, from an
//! inbound domain). The socket is private to the user, so that client is
//! trusted like any same-user client.
//!
//! Subjects: the broker tells each session's worker which peer runs in
//! that session's process tree (`peerInTree`, the ancestry walk
//! `sketerm mcp hook` uses) and its subject, as control `'S'`; the worker
//! pushes it to its viewers as `session_meta` `peer`. A viewer's
//! `peer_subject` comes back the other way as control `'P'`.
//!
//! Aliases: a live peer is offered what its session is called
//! (`sessionNames`; only a pane address `p-` has a session here) when it
//! registers and whenever a worker's name or title changes; the store
//! decides what the name, the title or, without either, the peer's working
//! directory gives (`peermail.Store.offerNames`). A viewer's title of the session
//! arrives on the worker as `peer_subject` `title` and reaches the broker
//! with the worker's metadata push.

const std = @import("std");
const c = @import("../c.zig").c;
const log = @import("log.zig");
const peermail = @import("peermail.zig");
const peerwake = @import("peerwake.zig");
const peerlink = @import("peerlink.zig");
const daemon_control = @import("daemon_control.zig");
const platform = @import("../util/platform.zig");
const agentsline = @import("../ipc/agentsline.zig");
const peeraddr = @import("../ipc/peeraddr.zig");
const peer_cli = @import("../ipc/peer_cli.zig");
const sessname = @import("sessname.zig");
const env = @import("../util/env.zig");
const xdg = @import("../util/xdg.zig");
const clock = @import("../util/clock.zig");
const ids = @import("../util/ids.zig");
const Config = @import("../config.zig").Config;
const resolveConfigPath = @import("../config.zig").resolveConfigPath;
const wire = @import("wire.zig");
const peerwork = @import("peerwork.zig");
const dmod = @import("daemon.zig");
const testdaemon = @import("testdaemon.zig");
const Daemon = dmod.Daemon;
const Client = dmod.Client;
const Worker = dmod.Worker;

/// Rigs override the mail TTL in milliseconds (config is in hours).
pub const TTL_ENV = "SKETERM_MUX_PEER_TTL_MS";
/// The TTL sweep runs at most this often (monotonic ms).
pub const SWEEP_EVERY_MS: i64 = 1000;

/// The broker's peer state; the store exists once the first peer frame
/// arrived or the broker started serving.
pub const State = struct {
    store: ?peermail.Store = null,
    /// The links config makes: a hub's to its domains, a call-in member's
    /// one to its hub.
    links: ?peerlink.Links = null,
    last_sweep_ms: i64 = 0,
    /// Broker: what each worker was last told its session's peer is.
    told: std.ArrayList(Told) = .empty,
    /// Broker: the store's `roster_gen` and the workers' signature the
    /// last `remap` saw.
    mapped_gen: u32 = 0,
    mapped_sig: u64 = 0,
    /// Worker: the peer in this session's tree, as the broker last said
    /// (owned); null = never said.
    session_peer: ?SessionPeer = null,
    /// Worker: what that peer's session runs besides its main turn, read
    /// off this session's screen and reported to the broker (`'W'`).
    reader: peerwork.Reader = .{},
};

/// The `'S'` control payload, also the `session_meta` `peer` member.
pub const SessionPeer = peermail.SessionPeer;

const Told = struct {
    worker_pid: c.pid_t,
    json: []u8,
    /// Owned; the last `json` that named a peer while the current one names
    /// none, "" = none: that peer may only have lost its server.
    last: []u8 = &.{},
};

/// Load the durable mailboxes; a broker calls this before serving.
pub fn start(d: *Daemon) void {
    _ = ensure(d);
}

pub fn deinit(d: *Daemon) void {
    if (d.peers.links) |*l| l.deinit();
    d.peers.links = null;
    if (d.peers.store) |*s| s.deinit();
    d.peers.store = null;
    for (d.peers.told.items) |tl| freeTold(d, tl);
    d.peers.told.deinit(d.allocator);
    freeSessionPeer(d);
    d.peers.reader.deinit();
}

fn freeSessionPeer(d: *Daemon) void {
    const sp = d.peers.session_peer orelse return;
    d.allocator.free(sp.address);
    d.allocator.free(sp.subject);
    d.allocator.free(sp.app);
    d.peers.session_peer = null;
}

/// Connection `id` is going away (reap phase 2).
pub fn clientGone(d: *Daemon, id: u32) void {
    const s = if (d.peers.store) |*st| st else return;
    const now = clock.wallMs();
    s.deregister(id, now);
    if (d.peers.links) |*l| l.clientGone(id);
    s.connGone(id, now);
}

/// Expire queued mail past its TTL (called from reap, next to `ttlSweep`),
/// tick the links, send the presence the links are owed and tell the
/// workers whose session's peer changed. A worker reads its session's
/// screen for its peer instead (`workerSweep`).
pub fn sweep(d: *Daemon) void {
    if (d.isWorker()) return workerSweep(d);
    const s = if (d.peers.store) |*st| st else return;
    const now = clock.nowMs();
    const wall = clock.wallMs();
    if (d.peers.links) |*l| l.tick(d, s, now, wall);
    s.tick(wall);
    s.beat(wall, now);
    const sig = workersSignature(d);
    if (s.roster_gen != d.peers.mapped_gen or sig != d.peers.mapped_sig) {
        offerAllNames(d, s, wall);
        d.peers.mapped_gen = s.roster_gen;
        d.peers.mapped_sig = sig;
        remap(d, s);
    }
    if (now - d.peers.last_sweep_ms < SWEEP_EVERY_MS) return;
    d.peers.last_sweep_ms = now;
    s.sweep(wall);
}

/// `peer_reload`: a computer was added to this hub, this one joined or left
/// one. Links that the old and the new settings both have stay up, and so
/// do the peers here and the mail that waits.
pub fn handleReload(d: *Daemon, cl: *Client) void {
    const frame = "peer_reload";
    const s = storeFor(d, cl, frame) orelse return;
    const path = resolveConfigPath(d.allocator) catch return cl.queueErrFor("peer_reload: this daemon has no config.conf", frame);
    defer d.allocator.free(path);
    // Not `Config.load`: a file nobody could read is no empty one.
    var cfg = Config.loadFromPath(d.allocator, path) catch |e| {
        log.warn("peer federation: cannot read {s} ({s}); nothing changed", .{ path, @errorName(e) });
        return cl.queueErrFor("peer_reload: this daemon cannot read its config.conf", frame);
    };
    defer cfg.deinit();
    takeConfig(d, s, &cfg, clock.wallMs()) catch return cl.queueErrFor("peer_reload: out of memory", frame);
    cl.queueFrame(.ok, "");
}

fn takeConfig(d: *Daemon, s: *peermail.Store, cfg: *const Config, wall: i64) error{OutOfMemory}!void {
    // A hub knows this host by the name it linked under, so that one stays
    // while there are links.
    if (if (d.peers.links) |*l| l.items.items.len == 0 else true) {
        var host_buf: [256]u8 = undefined;
        _ = try s.rename(peeraddr.selfHost(&host_buf));
    }
    const fed = federationRole(cfg, s.host, perUserSocket(d.allocator, d.sock_path));
    var next = try linksFor(d.allocator, fed, cfg, s.host);
    defer next.deinit();
    if (d.peers.links == null) d.peers.links = .{ .allocator = d.allocator, .hub = next.hub };
    const links = &d.peers.links.?;
    const hub = fed == .hub;
    if (!links.follow(&next, s, wall) and s.hub == hub) return;
    var arena: std.heap.ArenaAllocator = .init(d.allocator);
    defer arena.deinit();
    try s.configure(hub, if (hub) try links.domains(arena.allocator()) else &.{}, if (hub) try links.inbound(arena.allocator()) else &.{}, wall);
    log.info("peer federation: the settings changed", .{});
    sayRole(fed, cfg, s.host, links.items.items.len);
}

/// The links `fed` has; none when it is off.
fn linksFor(allocator: std.mem.Allocator, fed: FederationRole, cfg: *const Config, host: []const u8) error{OutOfMemory}!peerlink.Links {
    return switch (fed) {
        .hub => peerlink.Links.init(allocator, cfg, host),
        .callin => |dom| peerlink.Links.initCallin(allocator, dom),
        .off => .{ .allocator = allocator, .hub = false },
    };
}

fn sayRole(fed: FederationRole, cfg: *const Config, host: []const u8, domains: usize) void {
    switch (fed) {
        .hub => log.info("peer federation: hub {s}, {d} domain(s)", .{ host, domains }),
        .callin => |dom| log.info("peer federation: call-in member {s}, dialing hub domain {s}", .{ host, dom.name }),
        .off => |why| switch (why) {
            // Every private broker would say this at every start.
            .not_configured, .private_daemon => {},
            .hub_and_callin => log.warn("peer federation: peer_hub and peer_hub_domain are both set; a hub never calls in to another, so federation is off", .{}),
            .no_such_domain => log.warn("peer federation: peer_hub_domain = {s} names no [domain.<name>] with a host; nothing is dialed", .{cfg.peer_hub_domain}),
            .bad_host => log.warn("peer federation: this host's name \"{s}\" is not an address host; peer_hub is ignored", .{host}),
        },
    }
}

/// Append the links' pollfds; @return how many (serve them with `servicePoll`).
pub fn appendPoll(d: *Daemon, fds: *std.ArrayList(c.struct_pollfd)) error{OutOfMemory}!usize {
    const l = if (d.peers.links) |*ll| ll else return 0;
    return l.appendPoll(fds);
}

/// Serve the pollfds `appendPoll` added this tick.
pub fn servicePoll(d: *Daemon, polled: []const c.struct_pollfd) void {
    const l = if (d.peers.links) |*ll| ll else return;
    const s = if (d.peers.store) |*st| st else return;
    l.service(polled, s, clock.nowMs(), clock.wallMs());
}

/// `peer_register`: answered with an unsolicited `peer_list` (req 0)
/// carrying `self`, then the connection's pending mail is pushed.
pub fn handleRegister(d: *Daemon, cl: *Client, payload: []const u8) void {
    const s = storeFor(d, cl, "peer_register") orelse return;
    var parsed = std.json.parseFromSlice(peermail.RegisterReq, d.allocator, payload, .{ .ignore_unknown_fields = true }) catch
        return cl.queueErrFor("bad peer_register request", "peer_register");
    defer parsed.deinit();
    const now = clock.wallMs();
    s.register(cl.id, parsed.value, now) catch |e| return cl.queueErrFor(switch (e) {
        error.BadAddress => "peer_register: the address is not a peer name (1-64 of A-Za-z0-9._-, no host)",
        error.NotRegistered, error.OutOfMemory, error.NoEntropy, error.TooManyRecipients => "peer_register failed on the broker",
    }, "peer_register");
    if (s.addressOf(cl.id)) |addr| offerNames(d, s, addr, now);
    queueList(d, s, cl, 0);
    s.flush(cl.id, now);
}

/// `peer_list_req`: every known peer, echoing `req`.
pub fn handleListReq(d: *Daemon, cl: *Client, payload: []const u8) void {
    const s = storeFor(d, cl, "peer_list_req") orelse return;
    var parsed = std.json.parseFromSlice(peermail.ListReq, d.allocator, payload, .{ .ignore_unknown_fields = true }) catch
        return cl.queueErrFor("bad peer_list_req request", "peer_list_req");
    defer parsed.deinit();
    queueList(d, s, cl, parsed.value.req);
}

/// `peer_send`: the broker stamps `from` and `sent_ms` and answers the
/// outcome with `peer_send_reply`, echoing `req` (one `results` entry per
/// address of a `to_list`).
pub fn handleSend(d: *Daemon, cl: *Client, payload: []const u8) void {
    const s = storeFor(d, cl, "peer_send") orelse return;
    var parsed = std.json.parseFromSlice(peermail.SendReq, d.allocator, payload, .{ .ignore_unknown_fields = true }) catch
        return cl.queueErrFor("bad peer_send request", "peer_send");
    defer parsed.deinit();
    const req = parsed.value;
    var id_buf: [peermail.ID_LEN]u8 = undefined;
    const failed = struct {
        fn text(e: peermail.Error) []const u8 {
            return switch (e) {
                error.NotRegistered => "peer_send before peer_register",
                error.TooManyRecipients => std.fmt.comptimePrint("peer_send: to_list names more than {d} addresses", .{peermail.PEER_TO_MAX}),
                error.BadAddress, error.OutOfMemory, error.NoEntropy => "peer_send failed on the broker",
            };
        }
    };
    if (req.to_list.len > 0) {
        var arena: std.heap.ArenaAllocator = .init(d.allocator);
        defer arena.deinit();
        const m = s.sendMany(arena.allocator(), cl.id, req, clock.wallMs(), &id_buf) catch |e| return cl.queueErrFor(failed.text(e), "peer_send");
        if (m.deferred) return;
        cl.queueJson(.peer_send_reply, s.replyFor(cl.id, peermail.SendReply.list(req.req, m.id, m.results)));
        return;
    }
    const r = s.send(cl.id, req, clock.wallMs(), &id_buf) catch |e| return cl.queueErrFor(failed.text(e), "peer_send");
    if (r.deferred) return;
    cl.queueJson(.peer_send_reply, s.replyFor(cl.id, .{
        .req = req.req,
        .id = r.id,
        .outcome = r.outcome,
        .reason = r.reason,
        .to_state = r.to_state,
        .to_polls = r.to_polls,
        .to_no_mcp = r.to_no_mcp,
        .duplicate = r.duplicate,
    }));
}

/// `peer_ack`: the ids leave this connection's mailbox; no reply.
pub fn handleAck(d: *Daemon, cl: *Client, payload: []const u8) void {
    const s = storeFor(d, cl, "peer_ack") orelse return;
    var parsed = std.json.parseFromSlice(peermail.AckReq, d.allocator, payload, .{ .ignore_unknown_fields = true }) catch
        return cl.queueErrFor("bad peer_ack request", "peer_ack");
    defer parsed.deinit();
    _ = s.ack(cl.id, parsed.value.ids, clock.wallMs());
}

/// `peer_retract`: take a sent message back, or list what still waits;
/// answered by `peer_retract_reply`. A connection that registered speaks for
/// its address. Any other one is the user, who may take back all that was
/// sent from this computer, unless it runs in an assistant's session: then
/// it speaks for that one, so no session takes back another's mail.
pub fn handleRetract(d: *Daemon, cl: *Client, payload: []const u8) void {
    const frame = "peer_retract";
    const s = storeFor(d, cl, frame) orelse return;
    var parsed = std.json.parseFromSlice(peermail.RetractReq, d.allocator, payload, .{ .ignore_unknown_fields = true }) catch
        return cl.queueErrFor("bad peer_retract request", frame);
    defer parsed.deinit();
    var arena: std.heap.ArenaAllocator = .init(d.allocator);
    defer arena.deinit();
    const step = s.retract(arena.allocator(), cl.id, sessionOf(s, cl), parsed.value, clock.wallMs()) catch
        return cl.queueErrFor("peer_retract failed on the broker", frame);
    switch (step) {
        .reply => |r| cl.queueJson(.peer_retract_reply, r),
        .later => {},
    }
}

/// The peer in whose session the program behind `cl` runs, null = none.
fn sessionOf(s: *const peermail.Store, cl: *const Client) ?[]const u8 {
    const pid = platform.unixPeerPid(cl.fd) orelse return null;
    var buf: [agentsline.MAX_ANCESTRY]c.pid_t = undefined;
    return s.sessionOf(agentsline.ancestry(&buf, pid, platform.parentOf));
}

/// `peer_recalled`: what a server did with the message it was asked back for.
pub fn handleRecalled(d: *Daemon, cl: *Client, payload: []const u8) void {
    const s = storeFor(d, cl, "peer_recalled") orelse return;
    var parsed = std.json.parseFromSlice(peermail.Recalled, d.allocator, payload, .{ .ignore_unknown_fields = true }) catch
        return cl.queueErrFor("bad peer_recalled request", "peer_recalled");
    defer parsed.deinit();
    s.recalled(cl.id, parsed.value, clock.wallMs());
}

/// `peer_hook_presence`: a session's hook or status line that found no
/// live server of its own; the address it names reads `no_mcp`. No reply.
pub fn handleHookPresence(d: *Daemon, cl: *Client, payload: []const u8) void {
    const s = storeFor(d, cl, "peer_hook_presence") orelse return;
    var parsed = std.json.parseFromSlice(peermail.HookPresence, d.allocator, payload, .{ .ignore_unknown_fields = true }) catch
        return cl.queueErrFor("bad peer_hook_presence request", "peer_hook_presence");
    defer parsed.deinit();
    _ = s.hookPresence(parsed.value, clock.wallMs());
}

/// `peer_hub_hello`: a hub's link announces itself. Accepted only on a
/// broker that is no hub, and only while no other hub holds this host's
/// live uplink (`peermail.Store.admit`); from then on this connection
/// carries `peer_hub_relay`.
pub fn handleHubHello(d: *Daemon, cl: *Client, payload: []const u8) void {
    const frame = "peer_hub_hello";
    const s = storeFor(d, cl, frame) orelse return;
    if (s.hub) return cl.queueErrFor("peer_hub_hello: this daemon is a peer hub; a hub never joins another", frame);
    var parsed = std.json.parseFromSlice(peermail.HubHello, d.allocator, payload, .{ .ignore_unknown_fields = true }) catch
        return cl.queueErrFor("bad peer_hub_hello request", frame);
    defer parsed.deinit();
    switch (s.admit("", parsed.value.instance)) {
        .take, .replace => {},
        .refuse => |r| return refuseHeld(cl, frame, "another hub holds this host's uplink", parsed.value.host, r, parsed.value.instance),
    }
    s.uplinkUp(cl.id, parsed.value, .inbound, clock.wallMs(), clock.nowMs()) catch |e| return cl.queueErrFor(switch (e) {
        error.BadAddress => "peer_hub_hello: the hub's host or this host's name is not an address host",
        error.NotLinked, error.NotRegistered, error.OutOfMemory, error.NoEntropy, error.TooManyRecipients => "peer_hub_hello failed on the broker",
    }, frame);
    log.info("peer federation: hub {s} linked, calling this host {s}", .{ parsed.value.host, parsed.value.as });
}

/// `peer_member_hello`: a call-in member's link announces itself. Accepted
/// only on a hub, for a `[domain.<host>] peers = true` with `peer_link =
/// inbound`, and only while no other daemon of that host holds its live
/// link (`peermail.Store.admit`); answered by `peer_hub_hello`, and from
/// then on this connection is that domain's link.
pub fn handleMemberHello(d: *Daemon, cl: *Client, payload: []const u8) void {
    const frame = "peer_member_hello";
    const s = storeFor(d, cl, frame) orelse return;
    const links = (if (s.hub) (if (d.peers.links) |*l| l else null) else null) orelse
        return cl.queueErrFor("peer_member_hello: this daemon is no peer hub; a member calls in only to a hub", frame);
    var parsed = std.json.parseFromSlice(peermail.MemberHello, d.allocator, payload, .{ .ignore_unknown_fields = true }) catch
        return cl.queueErrFor("bad peer_member_hello request", frame);
    defer parsed.deinit();
    const l = links.callin(parsed.value.host) catch |e| {
        // The name is the member's word: it says it, so that whoever reads
        // this sees what the hub's section has to be called.
        var buf: [512]u8 = undefined;
        const name = parsed.value.host[0..@min(parsed.value.host.len, 255)];
        return cl.queueErrFor(switch (e) {
            error.UnknownDomain => std.fmt.bufPrint(&buf, frame ++ ": this hub has no [domain.{s}] peers = true, which is what that host calls itself", .{name}),
            error.NotInbound => std.fmt.bufPrint(&buf, frame ++ ": [domain.{s}] is peer_link = outbound here; the hub dials it, it never calls in", .{name}),
        } catch unreachable, frame);
    };
    const far = parsed.value.far();
    switch (s.admit(l.domain, far.instance)) {
        .take, .replace => {},
        .refuse => |r| return refuseHeld(cl, frame, "another daemon of this host holds its link to the hub", l.domain, r, far.instance),
    }
    // The hello goes out before `up` relays the domain's queued mail.
    cl.queueJson(.peer_hub_hello, peermail.HubHello{ .host = s.host, .as = l.domain, .slow_mail = true, .instance = s.selfInstance(), .beat = true, .retracts = true });
    links.acceptCallin(l, cl.id, far, s, clock.wallMs(), clock.nowMs());
}

/// Refuse a hello because another daemon holds the link (`link_held`): the
/// refused daemon reads who, and dials again only after
/// `peerhold.HELD_RETRY_MS`. Logged once per refused daemon.
fn refuseHeld(cl: *Client, comptime frame: []const u8, comptime what: []const u8, host: []const u8, r: peermail.Store.Refusal, incoming: peermail.Instance) void {
    var hb: [256]u8 = undefined;
    var ib: [256]u8 = undefined;
    var buf: [768]u8 = undefined;
    const holder = r.holder.describe(&hb);
    const text = std.fmt.bufPrint(&buf, frame ++ ": " ++ what ++ " ({s}); this daemon is refused while that link lives", .{holder}) catch frame ++ ": " ++ what;
    if (r.first) log.warn("peer federation: refused {s} ({s}): {s} ({s})", .{ host, incoming.describe(&ib), what, holder });
    cl.queueJson(.err, peermail.LinkRefused{ .@"error" = text, .@"for" = frame, .link_held = true });
}

/// `peer_link_beat`: a link is alive. No reply, whatever the connection.
pub fn handleBeat(d: *Daemon, cl: *Client) void {
    const s = if (d.peers.store) |*st| st else return;
    s.linkHeard(cl.id, clock.nowMs());
}

/// `peer_hub_relay` (on a member) or `peer_member_relay` (on a hub): one
/// federation item, only on the connection that completed the hello.
pub fn handleRelay(d: *Daemon, cl: *Client, ftype: wire.FrameType, payload: []const u8) void {
    const frame = @tagName(ftype);
    const s = storeFor(d, cl, frame) orelse return;
    if (ftype != peerlink.relayFrame(!s.hub)) return cl.queueErrFor(if (s.hub)
        "peer_hub_relay: this daemon is a peer hub; its members send peer_member_relay"
    else
        "peer_member_relay: this daemon is no peer hub; a hub sends peer_hub_relay", frame);
    var parsed = std.json.parseFromSlice(peermail.Relay, d.allocator, payload, .{ .ignore_unknown_fields = true }) catch
        return cl.queueErrFor("bad relay request", frame);
    defer parsed.deinit();
    s.linkHeard(cl.id, clock.nowMs());
    s.relayIn(cl.id, parsed.value, clock.wallMs()) catch |e| return cl.queueErrFor(switch (e) {
        error.NotLinked => if (s.hub) "peer_member_relay before peer_member_hello on this connection" else "peer_hub_relay before peer_hub_hello on this connection",
        error.BadAddress, error.NotRegistered, error.OutOfMemory, error.NoEntropy, error.TooManyRecipients => "a relay failed on the broker",
    }, frame);
}

/// `peer_subject`. On a broker connection: ask, set or clear the subject
/// or the note of `address`, answered by `peer_subject_reply`. On a worker
/// (an attached viewer): a subject or title handed to the broker for the
/// peer in this session's tree; the `session_meta` push that follows is
/// the answer. A note is never a viewer's: its peer sets it by address.
pub fn handleSubject(d: *Daemon, cl: *Client, payload: []const u8) void {
    const frame = "peer_subject";
    var parsed = std.json.parseFromSlice(peermail.SubjectReq, d.allocator, payload, .{ .ignore_unknown_fields = true }) catch
        return cl.queueErrFor("bad peer_subject request", frame);
    defer parsed.deinit();
    const q = parsed.value;
    if (d.isWorker()) {
        if (q.address.len > 0) return cl.queueErrFor("peer_subject on an attached session names no address", frame);
        if (cl.attached == null) return cl.queueErrFor("peer_subject: not attached", frame);
        if (!cl.actsOnSession()) return cl.queueErrFor("a view-only attachment cannot set the subject", frame);
        if (q.note != null) return cl.queueErrFor("a peer's note is set by its own assistant (peer_set_note, sketerm peer note), never through a viewer", frame);
        if (q.title) |title| setUserTitle(d, title);
        const subject = q.subject orelse return;
        peermail.checkSubject(subject) catch |e| return cl.queueErrFor(peermail.subjectRefusal(e), frame);
        var buf: [1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        w.writeByte('P') catch return;
        std.json.Stringify.value(peermail.SubjectReq{ .subject = subject }, .{}, &w) catch return cl.queueErrFor("peer_subject: the subject does not fit", frame);
        if (!daemon_control.controlTrySend(d.control_fd, w.buffered(), -1)) cl.queueErrFor("peer_subject could not reach the broker", frame);
        return;
    }
    const s = storeFor(d, cl, frame) orelse return;
    if (q.address.len == 0) return cl.queueErrFor("peer_subject needs the peer's address on a connection that is not attached", frame);
    // An alias names the address it holds here.
    const address = s.resolveLocal(q.address) orelse q.address;
    var reply = peermail.SubjectReply{ .req = q.req, .address = address, .found = s.knows(address) };
    if (q.subject) |subject| s.setSubject(address, subject) catch |e| switch (e) {
        error.SubjectTooLong, error.SubjectNotText => reply.refused = peermail.subjectRefusal(@errorCast(e)),
        error.UnknownAddress => {},
        error.OutOfMemory => return cl.queueErrFor("peer_subject failed on the broker", frame),
    };
    const now = clock.wallMs();
    if (q.note) |note| s.setNote(address, note, now) catch |e| switch (e) {
        error.NoteTooLong, error.NoteNotText => reply.refused = peermail.noteRefusal(@errorCast(e)),
        error.NotLive => reply.refused = peermail.NOT_LIVE_NOTE,
        error.OutOfMemory => return cl.queueErrFor("peer_subject failed on the broker", frame),
    };
    reply.subject = s.subjectOf(address);
    reply.note = s.noteOf(address, now);
    cl.queueJson(.peer_subject_reply, reply);
}

/// Worker: a viewer named the session (`peer_subject` `title`); the next
/// metadata push carries it to the broker.
fn setUserTitle(d: *Daemon, title: []const u8) void {
    if (d.sessions.items.len == 0) return;
    const session = d.sessions.items[0];
    const owned = d.allocator.dupe(u8, peermail.utf8Prefix(title, peermail.SUBJECT_MAX)) catch return;
    if (session.user_title) |old| d.allocator.free(old);
    session.user_title = owned;
}

/// What a person or a spawner calls a session, for its peer's alias: its
/// name unless sketerm made that up, and `user_title` (a viewer's pane or
/// tab title, or a spawner's fixed title); never the title its program
/// sets. A sub-agent's session is named by its id, which stands back for
/// the name the agent was given, its title.
pub fn sessionNames(name: []const u8, user_title: []const u8) peermail.Names {
    const made_up = sessname.isMinted(name) or (user_title.len > 0 and sessname.isAgentId(name));
    return .{ .name = if (made_up) "" else name, .title = user_title };
}

/// The names of the session whose pane address `address` is (`p-` and the
/// first hex of its origin id); null for any other address, and while no
/// worker of that session is known.
fn sessionNamesOf(d: *Daemon, address: []const u8) ?peermail.Names {
    if (!peeraddr.isPaneName(address) or address.len != peeraddr.PANE_NAME_LEN) return null;
    const prefix = address[peeraddr.PANE_PREFIX.len..];
    for (d.workers.items) |w| {
        if (w.dead or !std.mem.startsWith(u8, &w.origin_id, prefix)) continue;
        return sessionNames(w.name, w.user_title orelse "");
    }
    return null;
}

fn offerNames(d: *Daemon, s: *peermail.Store, address: []const u8, now: i64) void {
    s.offerNames(address, sessionNamesOf(d, address), now) catch log.warn("peermail: out of memory offering {s} its default alias", .{address});
}

/// Every live peer of this host is offered what its session is called now
/// (`peermail.Store.offerNames` decides whether that changes anything).
fn offerAllNames(d: *Daemon, s: *peermail.Store, now: i64) void {
    var arena: std.heap.ArenaAllocator = .init(d.allocator);
    defer arena.deinit();
    const live = livePeers(arena.allocator(), s) catch return;
    for (live) |p| {
        const addr = arena.allocator().dupe(u8, p.address) catch return;
        offerNames(d, s, addr, now);
    }
}

/// Broker: control `'P'` from worker `w`, a viewer's `peer_subject`.
pub fn workerSubject(d: *Daemon, w: *Worker, payload: []const u8) void {
    const s = ensure(d) orelse return;
    var parsed = std.json.parseFromSlice(peermail.SubjectReq, d.allocator, payload, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    const subject = parsed.value.subject orelse return;
    var arena: std.heap.ArenaAllocator = .init(d.allocator);
    defer arena.deinit();
    const live = livePeers(arena.allocator(), s) catch return;
    const i = peerInTree(live, w.child_pid, platform.parentOf) orelse
        return log.info("peer_subject: no peer runs in session '{s}'", .{w.name});
    s.setSubject(live[i].address, subject) catch |e| log.warn("peer_subject for {s} in session '{s}' refused: {s}", .{ live[i].address, w.name, @errorName(e) });
}

/// Worker: control `'S'`, the peer in this session's tree; every viewer hears it.
pub fn workerApplyPeer(d: *Daemon, payload: []const u8) void {
    var parsed = std.json.parseFromSlice(SessionPeer, d.allocator, payload, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    const v = parsed.value;
    const address = d.allocator.dupe(u8, v.address) catch return;
    const subject = d.allocator.dupe(u8, v.subject) catch {
        d.allocator.free(address);
        return;
    };
    const app = d.allocator.dupe(u8, v.app) catch {
        d.allocator.free(address);
        d.allocator.free(subject);
        return;
    };
    // Only a new peer (or a new server of it) is read and reported afresh;
    // a subject change keeps what was reported.
    const same = if (d.peers.session_peer) |old| std.mem.eql(u8, old.address, v.address) and std.mem.eql(u8, old.app, v.app) and old.pid == v.pid else false;
    freeSessionPeer(d);
    d.peers.session_peer = .{ .address = address, .subject = subject, .app = app, .pid = v.pid };
    if (!same) d.peers.reader.setApp(d.allocator, if (address.len > 0) app else "");
    if (d.sessions.items.len == 0) return;
    const session = d.sessions.items[0];
    for (d.clients.items) |cl| {
        if (!cl.dead and Daemon.terminalViewer(cl, session)) queueSessionPeer(d, cl);
    }
}

/// Worker: report what the session's peer runs besides its main turn when
/// a read is due and the counts changed (`peerwork.Reader`).
fn workerSweep(d: *Daemon) void {
    const sp = d.peers.session_peer orelse return;
    if (sp.address.len == 0 or d.sessions.items.len == 0) return;
    const session = d.sessions.items[0];
    const work = d.peers.reader.poll(d.allocator, session.screen, session.last_activity_ms, clock.nowMs()) orelse return;
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.writeByte('W') catch return;
    std.json.Stringify.value(peermail.WorkReport{ .address = sp.address, .work = work }, .{}, &w) catch return;
    // A full control channel loses this report: read and report again.
    if (!daemon_control.controlTrySend(d.control_fd, w.buffered(), -1)) d.peers.reader.retry();
}

/// Broker: control `'W'` from worker `w`. Taken only for the peer this
/// broker last told that worker runs in its session.
pub fn workerWork(d: *Daemon, w: *Worker, payload: []const u8) void {
    const s = if (d.peers.store) |*st| st else return;
    const k = toldIndex(d, w.pid) orelse return;
    var parsed = std.json.parseFromSlice(peermail.WorkReport, d.allocator, payload, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    var told = std.json.parseFromSlice(SessionPeer, d.allocator, d.peers.told.items[k].json, .{ .ignore_unknown_fields = true }) catch return;
    defer told.deinit();
    if (told.value.address.len == 0 or !std.mem.eql(u8, told.value.address, parsed.value.address)) return;
    s.setWork(parsed.value.address, parsed.value.work);
}

/// Worker: tell an attaching viewer the session's peer, once known.
pub fn queueSessionPeer(d: *Daemon, cl: *Client) void {
    const sp = d.peers.session_peer orelse return;
    cl.queueJson(.session_meta, .{ .peer = sp });
}

/// The index of the peer whose process runs nearest below `root` (the
/// process itself counts), null when none runs in that tree.
pub fn peerInTree(peers: []const peermail.PeerInfo, root: c.pid_t, parentOf: *const fn (c.pid_t) ?c.pid_t) ?usize {
    if (root <= 0) return null;
    var best: ?usize = null;
    var best_hops: usize = std.math.maxInt(usize);
    for (peers, 0..) |p, i| {
        if (p.pid <= 0) continue;
        const hops: usize = if (p.pid == root) 0 else blk: {
            var buf: [agentsline.MAX_ANCESTRY]c.pid_t = undefined;
            const chain = agentsline.ancestry(&buf, p.pid, parentOf);
            const k = std.mem.indexOfScalar(c.pid_t, chain, root) orelse continue;
            break :blk k + 1;
        };
        if (hops < best_hops) {
            best = i;
            best_hops = hops;
        }
    }
    return best;
}

/// The live peers of this host (no federated entries).
fn livePeers(arena: std.mem.Allocator, s: *peermail.Store) error{OutOfMemory}![]const peermail.PeerInfo {
    var out: std.ArrayList(peermail.PeerInfo) = .empty;
    for (try s.list(arena, clock.wallMs())) |p| {
        if (p.live and p.via_host.len == 0) try out.append(arena, p);
    }
    return out.items;
}

/// What `remap` and `offerAllNames` depend on besides the store: which
/// workers run which child, under which name and title.
fn workersSignature(d: *Daemon) u64 {
    var h = std.hash.Wyhash.init(0);
    for (d.workers.items) |w| {
        const pids = [3]i64{ w.pid, w.child_pid, @intFromBool(w.dead) };
        h.update(std.mem.asBytes(&pids));
        h.update(w.name);
        h.update(w.user_title orelse "");
    }
    return h.final();
}

/// Tell every worker whose session's peer (or its subject) changed.
fn remap(d: *Daemon, s: *peermail.Store) void {
    var arena_state: std.heap.ArenaAllocator = .init(d.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const live = livePeers(a, s) catch return;
    for (d.workers.items) |w| {
        if (w.dead or w.child_pid <= 0) continue;
        const sp: SessionPeer = if (peerInTree(live, w.child_pid, platform.parentOf)) |i| .{ .address = live[i].address, .subject = live[i].subject, .app = live[i].app, .pid = live[i].pid } else .{};
        const json = std.json.Stringify.valueAlloc(a, sp, .{}) catch continue;
        const ti = toldIndex(d, w.pid);
        if (ti) |k| {
            if (std.mem.eql(u8, d.peers.told.items[k].json, json)) continue;
        } else if (sp.address.len == 0) continue;
        const msg = a.alloc(u8, json.len + 1) catch continue;
        msg[0] = 'S';
        @memcpy(msg[1..], json);
        if (!w.tell(msg)) continue;
        const owned = d.allocator.dupe(u8, json) catch continue;
        if (ti) |k| {
            const tl = &d.peers.told.items[k];
            if (sp.address.len == 0) std.mem.swap([]u8, &tl.json, &tl.last);
            d.allocator.free(tl.json);
            tl.json = owned;
        } else d.peers.told.append(d.allocator, .{ .worker_pid = w.pid, .json = owned }) catch d.allocator.free(owned);
    }
    // Forget workers that are gone.
    var i: usize = 0;
    while (i < d.peers.told.items.len) {
        const pid = d.peers.told.items[i].worker_pid;
        const alive = for (d.workers.items) |w| {
            if (w.pid == pid and !w.dead) break true;
        } else false;
        if (alive) {
            i += 1;
            continue;
        }
        freeTold(d, d.peers.told.swapRemove(i));
    }
}

fn freeTold(d: *Daemon, tl: Told) void {
    d.allocator.free(tl.json);
    d.allocator.free(tl.last);
}

/// The assistant in each worker's session, in the order of `d.workers`
/// (null = none), by the peers `remap` last found in their process trees.
/// Strings borrow the store or `arena`.
pub fn sessionAssistants(d: *Daemon, arena: std.mem.Allocator) error{OutOfMemory}![]const ?wire.SessionAssistant {
    const out = try arena.alloc(?wire.SessionAssistant, d.workers.items.len);
    @memset(out, null);
    const s = if (d.peers.store) |*st| st else return out;
    if (d.peers.told.items.len == 0) return out;
    var by_address: std.StringHashMapUnmanaged(peermail.Present) = .empty;
    for (try s.present(arena, clock.wallMs())) |p| try by_address.put(arena, p.address, p);
    for (d.workers.items, out) |w, *o| {
        const tl = d.peers.told.items[toldIndex(d, w.pid) orelse continue];
        const now = readTold(arena, tl.json);
        const live = now.address.len > 0;
        const sp = if (live) now else readTold(arena, tl.last);
        // A program that only reads or sends mail (`sketerm peer`).
        if (std.mem.eql(u8, sp.app, peer_cli.APP_DEFAULT)) continue;
        const p = by_address.get(sp.address) orelse continue;
        // A peer that left this session may live on in another one.
        if (p.live != live) continue;
        o.* = .{
            .app = sp.app,
            .state = @tagName(p.state),
            .alias = p.alias,
            .subject = p.subject,
            .note = p.note,
            .note_age_ms = p.note_age_ms,
            .model = p.model,
            .conversation = p.conversation,
            .context_pct = p.context_pct,
        };
    }
    return out;
}

/// What a worker was told, back as it was; no peer when there is nothing.
fn readTold(arena: std.mem.Allocator, json: []const u8) SessionPeer {
    return std.json.parseFromSliceLeaky(SessionPeer, arena, json, .{ .ignore_unknown_fields = true }) catch .{};
}

fn toldIndex(d: *Daemon, worker_pid: c.pid_t) ?usize {
    for (d.peers.told.items, 0..) |tl, i| if (tl.worker_pid == worker_pid) return i;
    return null;
}

fn storeFor(d: *Daemon, cl: *Client, frame: []const u8) ?*peermail.Store {
    if (d.isWorker()) {
        cl.queueErrFor("peers are served by the broker, not by a session worker", frame);
        return null;
    }
    return ensure(d) orelse {
        cl.queueErrFor("peer messaging could not start on this daemon", frame);
        return null;
    };
}

fn queueList(d: *Daemon, s: *peermail.Store, cl: *Client, req: u32) void {
    var arena: std.heap.ArenaAllocator = .init(d.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const peers = s.list(a, clock.wallMs()) catch return cl.queueErrFor("peer list failed on the broker", "peer_list_req");
    const hosts = s.hostList(a, clock.wallMs()) catch return cl.queueErrFor("peer list failed on the broker", "peer_list_req");
    const me = if (req == 0) (s.selfInfo(a, cl.id) catch null) else null;
    cl.queueJson(.peer_list, peermail.ListReply{ .req = req, .self = me, .peers = peers, .hosts = hosts, .federation = s.federation() });
}

fn ensure(d: *Daemon) ?*peermail.Store {
    if (d.peers.store) |*s| return s;
    if (d.isWorker()) return null;
    const dir = mailDirAlloc(d.allocator, d.sock_path) catch null;
    defer if (dir) |p| d.allocator.free(p);
    if (dir == null) log.warn("peermail: no state directory; mailboxes are kept in memory only", .{});
    var host_buf: [256]u8 = undefined;
    const host = @import("../ipc/peeraddr.zig").selfHost(&host_buf);
    var cfg = Config.load(d.allocator);
    defer cfg.deinit();
    const fed = federationRole(&cfg, host, perUserSocket(d.allocator, d.sock_path));
    const hub = fed == .hub;
    d.peers.links = linksFor(d.allocator, fed, &cfg, host) catch blk: {
        log.warn("peer federation: out of memory reading the domains", .{});
        break :blk null;
    };
    var arena: std.heap.ArenaAllocator = .init(d.allocator);
    defer arena.deinit();
    const links: ?*peerlink.Links = if (hub) (if (d.peers.links) |*l| l else null) else null;
    const domains: []const []const u8 = if (links) |l| (l.domains(arena.allocator()) catch &.{}) else &.{};
    const inbound: []const []const u8 = if (links) |l| (l.inbound(arena.allocator()) catch &.{}) else &.{};
    // This broker's daemon, as its link hellos name it (`peerhold`).
    var id_buf: [12]u8 = undefined;
    const id: []const u8 = if (ids.fill(&id_buf)) |_| &id_buf else |_| blk: {
        log.warn("peer federation: no entropy for this daemon's instance id; its links name none", .{});
        break :blk "";
    };
    d.peers.store = peermail.Store.init(d.allocator, .{
        .dir = dir,
        .host = host,
        .ttl_ms = ttlMs(&cfg),
        .hub = hub,
        .domains = domains,
        .inbound = inbound,
        .wake = wakePolicy(),
        .instance = .{ .id = id, .pid = c.getpid(), .socket = d.sock_path },
        .emit = .{ .ctx = d, .func = emit },
        .procs = .{ .ctx = d, .of = procOf, .alive = procAlive },
    }) catch {
        log.warn("peermail: out of memory starting the store", .{});
        if (d.peers.links) |*l| l.deinit();
        d.peers.links = null;
        return null;
    };
    const s = &d.peers.store.?;
    s.load(clock.wallMs());
    sayRole(fed, &cfg, host, domains.len);
    return s;
}

/// What this broker is in the federation, and why it is in none.
pub const FederationRole = union(enum) {
    off: enum { not_configured, private_daemon, hub_and_callin, no_such_domain, bad_host },
    hub,
    callin: *const @import("../config.zig").Domain,
};

/// The federation role config gives a broker; only the per-user daemon
/// federates. A private broker (an MCP server's instance, a rig's) reads
/// the same config.conf, and as a second hub it would dial every member and
/// take its one uplink away from the real hub, whose relays the member then
/// refuses ("relay before hello") until the next redial.
pub fn federationRole(cfg: *const Config, host: []const u8, per_user: bool) FederationRole {
    const callin = cfg.peerHubDomain() catch |e| return .{ .off = switch (e) {
        error.HubAndCallin => .hub_and_callin,
        error.NoSuchDomain => .no_such_domain,
    } };
    if (!cfg.peer_hub and callin == null) return .{ .off = .not_configured };
    if (!per_user) return .{ .off = .private_daemon };
    if (callin) |dom| return .{ .callin = dom };
    // The hub's own peers are `<host>/name` elsewhere: no host, no hub.
    @import("../ipc/peeraddr.zig").validHost(host) catch return .{ .off = .bad_host };
    return .hub;
}

/// Whether canonical `sock_path` is the per-user daemon's default socket.
fn perUserSocket(allocator: std.mem.Allocator, sock_path: []const u8) bool {
    const def = @import("sockpath.zig").defaultSocketPath(allocator) catch return false;
    defer allocator.free(def);
    const canon = dmod.canonicalSocketPath(allocator, def) catch return false;
    defer allocator.free(canon);
    return std.mem.eql(u8, canon, sock_path);
}

/// `<state dir>/peermail/<socket namespace>`: rigs and private instance
/// daemons share the state home, so mailboxes are per listening socket.
pub fn mailDirAlloc(allocator: std.mem.Allocator, canonical_sock: []const u8) error{ NoStateDir, OutOfMemory }![]u8 {
    var buf: [4096]u8 = undefined;
    const state = xdg.stateDir(&buf) orelse return error.NoStateDir;
    return std.fmt.allocPrint(allocator, "{s}/peermail/{x:0>16}", .{ state, Daemon.socketNamespace(canonical_sock) });
}

/// The env override when set and valid, else config `peer_mail_ttl_hours`.
fn ttlMs(cfg: *const Config) i64 {
    if (env.nonEmpty(TTL_ENV)) |v| {
        if (parseTtlMs(v)) |ms| return ms;
        log.warn("peermail: ignoring {s}={s}: not a non-negative integer", .{ TTL_ENV, v });
    }
    return @as(i64, cfg.peer_mail_ttl_hours) * 3_600_000;
}

fn parseTtlMs(text: []const u8) ?i64 {
    const v = std.fmt.parseInt(i64, text, 10) catch return null;
    return if (v < 0) null else v;
}

/// The dormancy thresholds, with a rig's `peerwake.SILENCE_ENV` silence.
fn wakePolicy() peerwake.Policy {
    var p: peerwake.Policy = .{};
    if (env.nonEmpty(peerwake.SILENCE_ENV)) |v| {
        if (peerwake.parseSilence(v)) |ms| p.silence_ms = ms else log.warn("peermail: ignoring {s}={s}: not a non-negative integer", .{ peerwake.SILENCE_ENV, v });
    }
    return p;
}

fn emit(ctx: *anyopaque, conn: u32, out: peermail.Out) bool {
    const d: *Daemon = @ptrCast(@alignCast(ctx));
    switch (out) {
        .warn => |w| {
            log.warn("{s}", .{w});
            return false;
        },
        .deliver => |v| {
            const cl = liveClient(d, conn) orelse return false;
            cl.queueJson(.peer_deliver, v);
            return true;
        },
        .event => |v| {
            const cl = liveClient(d, conn) orelse return false;
            cl.queueJson(.peer_event, v);
            return true;
        },
        .recall => |v| {
            const cl = liveClient(d, conn) orelse return false;
            cl.queueJson(.peer_recall, v);
            return true;
        },
        .retract_reply => |v| {
            const cl = liveClient(d, conn) orelse return false;
            cl.queueJson(.peer_retract_reply, v);
            return true;
        },
        .self_changed => {
            const cl = liveClient(d, conn) orelse return false;
            const s = if (d.peers.store) |*st| st else return false;
            queueList(d, s, cl, 0);
            return true;
        },
        .reply => |v| {
            const cl = liveClient(d, conn) orelse return false;
            cl.queueJson(.peer_send_reply, v);
            return true;
        },
        .relay => |v| {
            if (conn >= peerlink.LINK_ID_BASE) return if (d.peers.links) |*l| l.queue(conn, v) else false;
            // A link dialed to this broker: a hub's (on a member) or a
            // call-in member's (on a hub).
            const cl = liveClient(d, conn) orelse return false;
            cl.queueJson(peerlink.relayFrame(if (d.peers.store) |*s| s.hub else false), v);
            return true;
        },
        .beat => {
            if (conn >= peerlink.LINK_ID_BASE) return if (d.peers.links) |*l| l.queueBeat(conn) else false;
            const cl = liveClient(d, conn) orelse return false;
            cl.queueFrame(.peer_link_beat, "");
            return true;
        },
        // The store closed the link: a dialed one drops on the next tick,
        // a client carrying one is closed.
        .hangup => |why| {
            if (conn >= peerlink.LINK_ID_BASE) {
                if (d.peers.links) |*l| l.hangup(conn, why);
                return true;
            }
            const cl = liveClient(d, conn) orelse return false;
            cl.dead = true;
            return true;
        },
    }
}

/// The server behind connection `conn`, as this computer's process table
/// names it (a server in a container knows itself by another pid).
fn procOf(ctx: *anyopaque, conn: u32) peermail.Proc {
    const d: *Daemon = @ptrCast(@alignCast(ctx));
    const cl = liveClient(d, conn) orelse return .{};
    const pid = platform.unixPeerPid(cl.fd) orelse return .{};
    return .{ .pid = pid, .start = if (platform.briefOf(pid)) |b| b.started else 0 };
}

fn procAlive(_: *anyopaque, p: peermail.Proc) bool {
    // It may only be hidden from us, or /proc out of reach for now.
    const b = platform.briefOf(p.pid) orelse return std.posix.errno(c.kill(p.pid, 0)) != .SRCH;
    return !b.ended and (p.start == 0 or b.started == p.start);
}

fn liveClient(d: *Daemon, id: u32) ?*Client {
    for (d.clients.items) |cl| if (cl.id == id and !cl.dead) return cl;
    return null;
}

test "only the per-user daemon federates: a private broker with the same config stays off" {
    const t = std.testing;
    var hub_cfg = try Config.loadFromBytes(t.allocator, "peer_hub = true\n[domain.box]\nhost = b\npeers = true\n");
    defer hub_cfg.deinit();
    try t.expect(federationRole(&hub_cfg, "arch", true) == .hub);
    // An MCP server's private daemon or a rig's broker reads this same
    // config: as a second hub it would steal every member's uplink.
    const private = federationRole(&hub_cfg, "arch", false);
    try t.expect(private == .off and private.off == .private_daemon);
    try t.expect(federationRole(&hub_cfg, "not a host!", true).off == .bad_host);

    var member_cfg = try Config.loadFromBytes(t.allocator, "peer_hub_domain = hub\n[domain.hub]\nhost = h\n");
    defer member_cfg.deinit();
    const member = federationRole(&member_cfg, "box", true);
    try t.expectEqualStrings("hub", member.callin.name);
    try t.expect(federationRole(&member_cfg, "box", false).off == .private_daemon);

    var plain = try Config.loadFromBytes(t.allocator, "");
    defer plain.deinit();
    try t.expect(federationRole(&plain, "box", true).off == .not_configured);
    var both = try Config.loadFromBytes(t.allocator, "peer_hub = true\npeer_hub_domain = hub\n[domain.hub]\nhost = h\n");
    defer both.deinit();
    try t.expect(federationRole(&both, "box", true).off == .hub_and_callin);
}

test "a session's names for its peer: its own unless sketerm made it up, then its title, then its folder" {
    const t = std.testing;
    var buf: [peeraddr.SLUG_MAX]u8 = undefined;
    for ([_]struct { []const u8, []const u8, []const u8 }{
        // Headless or GUI alike: the name somebody gave comes first.
        .{ "zenit", "", "zenit" },
        .{ "Work", "Qq", "work" },
        .{ "s85382-27", "Zenit", "zenit" },
        // A sub-agent goes by the name it was given, else by its id.
        .{ "agent-claude-k3f9", "Look up kozze", "look-up-kozze" },
        .{ "agent-claude-k3f9", "", "agent-claude-k3f9" },
        // Minted names give nothing.
        .{ "s85382-27", "", "shop" },
        .{ "mcpterm-4242-1", "", "shop" },
        .{ "mcpapp-4242-3", "", "shop" },
        .{ "", "", "shop" },
        // A name without a slug of its own leaves it to the title.
        .{ "p-dead", "Zenit", "zenit" },
    }) |case| try t.expectEqualStrings(case[2], peermail.defaultAlias(&buf, sessionNames(case[0], case[1]), "/home/me/shop/").?.slug);
}

test "the TTL override accepts only non-negative integers" {
    const t = std.testing;
    try t.expectEqual(@as(?i64, 1500), parseTtlMs("1500"));
    try t.expectEqual(@as(?i64, 0), parseTtlMs("0"));
    try t.expectEqual(@as(?i64, null), parseTtlMs("-1"));
    try t.expectEqual(@as(?i64, null), parseTtlMs("6h"));
}

fn fakeParent(pid: c.pid_t) ?c.pid_t {
    // A pane shell (10) runs claude (20), which runs two servers (30, 31);
    // another pane (50) runs a follower (60) under a subshell (55).
    return switch (pid) {
        30, 31 => 20,
        20 => 10,
        60 => 55,
        55 => 50,
        10, 50 => 1,
        else => null,
    };
}

test "a pane's peer is the nearest one in its process tree; a pane without one has none" {
    const t = std.testing;
    const peers = [_]peermail.PeerInfo{
        .{ .address = "far", .pid = 60 },
        .{ .address = "Arcana", .pid = 30 },
        .{ .address = "second", .pid = 31 },
        .{ .address = "unknown-pid", .pid = 0 },
    };
    // 1. The pane shell 10: both servers are two hops below; the first wins.
    try t.expectEqual(@as(?usize, 1), peerInTree(&peers, 10, fakeParent));
    // 2. The other pane finds its follower through the subshell.
    try t.expectEqual(@as(?usize, 0), peerInTree(&peers, 50, fakeParent));
    // 3. A process that is itself the peer is its own nearest.
    try t.expectEqual(@as(?usize, 2), peerInTree(&peers, 31, fakeParent));
    // 4. A pane nothing runs in, and an unknown child pid, have none.
    try t.expectEqual(@as(?usize, null), peerInTree(&peers, 77, fakeParent));
    try t.expectEqual(@as(?usize, null), peerInTree(&peers, 0, fakeParent));
}

test "a session lists the assistant in its process tree, also once only its server is gone" {
    const t = std.testing;
    const a = t.allocator;
    const broker = try testdaemon.bare(.broker);
    defer broker.deinit();
    broker.peers.store = try peermail.Store.init(a, .{ .emit = .{ .ctx = broker, .func = emit } });
    const s = &broker.peers.store.?;
    var far_ends: [2]c_int = undefined;
    defer for (far_ends) |fd| {
        _ = c.close(fd);
    };
    for (&far_ends, [_][]const u8{ "pane", "other" }, 9001..) |*far, name, pid| {
        var pair: [2]c_int = undefined;
        try t.expectEqual(@as(c_int, 0), platform.controlSocketpair(&pair, 4096));
        far.* = pair[1];
        const w = try testdaemon.hosted(broker, name, pair[0]);
        w.pid = @intCast(pid);
    }
    // This process stands for the pane's shell and all it runs.
    broker.workers.items[0].child_pid = c.getpid();
    var arena_state: std.heap.ArenaAllocator = .init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Nobody registered: nothing in either.
    remap(broker, s);
    for (try sessionAssistants(broker, arena)) |got| try t.expect(got == null);

    // 2. A server under the pane's shell, at an address of its own choice.
    const facts = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"context_used_percent\":61}", .{});
    var req = peermail.RegisterReq{ .address = "n-0a1b2c3d", .durable = true, .app = "claude-code", .pid = c.getpid(), .client_pid = 4242, .state = .working, .model = "Opus", .conversation = "0f3a-1", .facts = facts };
    try s.register(7, req, clock.wallMs());
    try s.setSubject("n-0a1b2c3d", "TCG");
    try s.setNote("n-0a1b2c3d", "reading", clock.wallMs());
    remap(broker, s);
    var got = try sessionAssistants(broker, arena);
    try t.expect(got[1] == null);
    const live = got[0].?;
    try t.expectEqualStrings("claude-code", live.app);
    try t.expectEqualStrings("working", live.state);
    try t.expectEqualStrings("TCG", live.subject);
    try t.expectEqualStrings("reading", live.note);
    try t.expectEqualStrings("Opus", live.model);
    try t.expectEqualStrings("0f3a-1", live.conversation);
    try t.expectEqual(@as(?u8, 61), live.context_pct);

    // A mail program at the same place is no assistant.
    req.app = "cli";
    try s.register(7, req, clock.wallMs());
    remap(broker, s);
    try t.expect((try sessionAssistants(broker, arena))[0] == null);
    req.app = "claude-code";
    try s.register(7, req, clock.wallMs());
    remap(broker, s);

    // 3. The server stops: no assistant, until its session's hook reports.
    s.deregister(7, clock.wallMs());
    remap(broker, s);
    try t.expect((try sessionAssistants(broker, arena))[0] == null);
    _ = s.hookPresence(.{ .ancestry = &.{4242}, .state = .waiting_user, .conversation = "7b2c-2" }, clock.wallMs());
    const alone = (try sessionAssistants(broker, arena))[0].?;
    try t.expectEqualStrings("claude-code", alone.app);
    try t.expectEqualStrings("waiting_user", alone.state);
    try t.expectEqualStrings("TCG", alone.subject);
    try t.expectEqualStrings("", alone.note);
    try t.expectEqualStrings("7b2c-2", alone.conversation);
    try t.expectEqual(@as(?u8, null), alone.context_pct);

    // 4. The same address lives in the other session now: it left this one.
    req.pid = 0;
    try s.register(8, req, clock.wallMs());
    remap(broker, s);
    try t.expect((try sessionAssistants(broker, arena))[0] == null);

    // 5. Its session ended for good.
    s.deregister(8, clock.wallMs());
    _ = s.hookPresence(.{ .ancestry = &.{4242}, .state = .gone }, clock.wallMs());
    remap(broker, s);
    got = try sessionAssistants(broker, arena);
    try t.expect(got[0] == null and got[1] == null);
}
