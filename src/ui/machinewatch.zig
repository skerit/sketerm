//! The computers sketerm works with, kept current for the whole process:
//! what each one's daemon last said, and the memory of what ran there
//! (`machines/memory.zig`), which outlives them.
//!
//! A computer with a session in one of our windows is asked over that
//! session's own connection (`Terminal.requestHostList`), so looking at it
//! never costs a login. Any other is dialled, and only while somebody looks
//! (`look`) or the user asked for a regular check: some keys want a touch
//! for every login.
//!
//! Everything runs on the GTK thread but `Op`, one dial or one request on a
//! detached worker. It shares nothing with this module but its own copies,
//! and comes back through an idle callback that looks its computer up again.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const clock = @import("../util/clock.zig");
const Backoff = @import("../util/backoff.zig").Backoff;
const Config = @import("../config.zig").Config;
const editorio = @import("editorio.zig");
const hosts_mod = @import("../machines/hosts.zig");
const layout_mod = @import("../layout.zig");
const memory = @import("../machines/memory.zig");
const mux_cli = @import("../ipc/mux_cli.zig");
const mux_client = @import("../mux/client.zig");
const logins = @import("../mux/logins.zig");
const remotectl = @import("remotectl.zig");
const terminal_mod = @import("../terminal.zig");
const Terminal = terminal_mod.Terminal;
const peerclient = @import("../mux/peerclient.zig");
const peers_mod = @import("../machines/peers.zig");
const view = @import("../machines/view.zig");
const Pane = @import("pane.zig").Pane;
const Window = @import("window.zig").Window;

/// How often a computer is asked while somebody looks.
const LOOK_MS: i64 = 5_000;
/// How often otherwise, and how often the memory takes in what is open.
const RECORD_MS: i64 = 60_000;
/// How often one who looks from a terminal hears what is known by now.
const GLANCE_MS: i64 = 1_000;
/// How long an answer over a session's connection is waited for.
const REPLY_MS: i64 = 6_000;
/// The longest pause after a session's connection answered for itself only.
const RELAY_AGAIN_MS: i64 = 5 * 60_000;
/// The wait for an answer on a worker's connection.
const OP_MS: i64 = 10_000;

const Listing = std.json.Parsed(mux_cli.Welcome);
const Peers = std.json.Parsed(peerclient.peermail.ListReply);

const Host = struct {
    /// As it is dialled; "" = this computer.
    spec: []u8,
    label: []u8,
    listing: ?Listing = null,
    /// What `Watch.peers` call it, and theirs to free; "" = not known.
    called: []const u8 = "",
    /// The last try got no answer.
    failed: bool = false,
    /// A worker is asking it.
    busy: bool = false,
    /// When its sessions' connections may be asked for the whole computer
    /// again, after one that listed only itself: a daemon that is busy for a
    /// moment is asked again soon, one that is too old seldom.
    relay: Backoff = .{ .min_ms = LOOK_MS, .max_ms = RELAY_AGAIN_MS },
    /// The session whose connection carries the request that is out.
    asked: ?struct { on: terminal_mod.DrainHandle, seen: u32, since_ms: i64 } = null,
    /// When it last answered or failed to.
    heard_ms: i64 = 0,
    /// When `listing` came.
    answered_ms: i64 = 0,
    /// When the connection of a session last did not answer; 0 = it has
    /// since, or it is gone.
    unanswered_ms: i64 = 0,
    next_ms: i64 = 0,
    /// When a worker last asked it.
    dialled_ms: i64 = 0,
    retry: Backoff = .{ .min_ms = LOOK_MS, .max_ms = RECORD_MS },
    kept: bool = true,

    fn deinit(self: *Host, gpa: std.mem.Allocator) void {
        gpa.free(self.spec);
        gpa.free(self.label);
        if (self.listing) |*l| l.deinit();
        gpa.destroy(self);
    }
};

/// The one who looks; both are called on the GTK thread.
pub const Viewer = struct {
    /// `build` answers differently now.
    changed: *const fn () void,
    /// Something the user asked for did not work.
    problem: *const fn (text: []const u8) void,
};

/// One who looks at the computer of a terminal, for which none is dialled.
const Glance = struct {
    spec: []u8,
    /// `brief` may answer differently now.
    changed: *const fn () void,
};

const Watch = struct {
    gpa: std.mem.Allocator,
    app: *c.GtkApplication,
    mem: memory.Memory,
    /// Null when there is no place to keep a file.
    path: ?[]u8,
    hosts: std.ArrayList(*Host) = .empty,
    /// The assistants the daemon of this computer knows, for the lists of
    /// older ones (`peers_mod`), which borrow their texts from it.
    peers: ?Peers = null,
    peers_busy: bool = false,
    peers_next_ms: i64 = 0,
    peers_heard_ms: i64 = 0,
    source: c.guint = 0,
    viewer: ?Viewer = null,
    glance: ?Glance = null,
    /// Since when `viewer` looks.
    looked_ms: i64 = 0,
    record_ms: i64 = 0,
    /// Sessions being ended, as `spec` NUL `name`.
    ending: std.StringHashMapUnmanaged(void) = .empty,

    fn hostFor(self: *Watch, spec: []const u8) ?*Host {
        for (self.hosts.items) |h| if (hosts_mod.same(h.spec, spec)) return h;
        return null;
    }
};

var watch: ?*Watch = null;
/// Which watch a worker belongs to: it may outlive the one that sent it.
var generation: usize = 0;

/// Keep the list from now on; a second call while it is kept does nothing.
pub fn start(gpa: std.mem.Allocator, app: *c.GtkApplication) void {
    if (watch != null) return;
    const w = gpa.create(Watch) catch return;
    generation += 1;
    w.* = .{ .gpa = gpa, .app = app, .mem = .init(gpa), .path = memory.defaultPath(gpa) catch null };
    watch = w;
    if (w.path) |path| w.mem.load(path) catch {};
    if (w.mem.records.items.len == 0) seed(w);
    // The windows that are being restored right now come first.
    w.record_ms = clock.nowMs() + LOOK_MS;
    arm(w, 1_500);
}

/// The program ends, and with it every window that is still open. Workers
/// that are still out find nobody.
pub fn stop() void {
    const w = watch orelse return;
    if (Window.liveWindows(w.gpa, w.app)) |wins| {
        defer w.gpa.free(wins);
        for (wins) |win| windowClosing(win);
    } else |_| {}
    save(w);
    unglance();
    if (w.source != 0) _ = c.g_source_remove(w.source);
    watch = null;
    for (w.hosts.items) |h| h.deinit(w.gpa);
    w.hosts.deinit(w.gpa);
    if (w.peers) |*p| p.deinit();
    var it = w.ending.keyIterator();
    while (it.next()) |k| w.gpa.free(k.*);
    w.ending.deinit(w.gpa);
    w.mem.deinit();
    if (w.path) |p| w.gpa.free(p);
    w.gpa.destroy(w);
}

/// Somebody looks from now on: every computer is asked, now and every few
/// seconds.
pub fn look(gpa: std.mem.Allocator, app: *c.GtkApplication, viewer: Viewer) void {
    start(gpa, app);
    const w = watch orelse return;
    w.viewer = viewer;
    w.looked_ms = clock.nowMs();
    refresh();
}

pub fn unlook() void {
    if (watch) |w| w.viewer = null;
}

/// Somebody looks at the computer at `spec` from a terminal on it: it is
/// asked every few seconds over the connection of a session there, and never
/// dialled. One at a time: a second one takes the place of the first.
pub fn glance(spec: []const u8, changed: *const fn () void) void {
    unglance();
    const w = watch orelse return;
    const own = w.gpa.dupe(u8, hosts_mod.direct(spec)) catch return;
    w.glance = .{ .spec = own, .changed = changed };
    arm(w, 0);
}

pub fn unglance() void {
    const w = watch orelse return;
    const g = w.glance orelse return;
    w.glance = null;
    w.gpa.free(g.spec);
}

/// The computer at `spec` in short, all of it in the arena, from what is
/// known without asking anybody.
pub fn brief(arena: std.mem.Allocator, spec: []const u8) error{OutOfMemory}!view.Brief {
    const w = watch orelse return .{ .link = .asking };
    const now = clock.nowMs();
    const at = hosts_mod.direct(spec);
    const up = sessionOn(w, at, .any);
    // The private daemon of an assistant there, on a computer nobody follows.
    const h = w.hostFor(at) orelse return if (up) .{ .link = .answers } else view.brief(arena, &.{ .up = false, .asks = false }, clock.wallMs());
    const age = now - h.answered_ms;
    const facts = if (h.listing) |*l| l.value.machine else null;
    // After one answer for that session alone there is nobody to ask, unless
    // it said more before: then it is only busy.
    const asks = (h.relay.attempts == 0 or facts != null) and liveTerminal(w, at) != null;
    return view.owned(arena, try view.brief(arena, &.{
        .up = up,
        .asks = asks,
        .old = sessionOn(w, at, .without_host_list),
        // That nobody could dial it says nothing of a connection that is up.
        .failed = if (asks) h.unanswered_ms != 0 else h.failed,
        // Without a session there, only for one who has it dialled.
        .fresh = h.listing != null and (if (up) age <= 2 * RECORD_MS else w.viewer != null and age <= 3 * LOOK_MS),
        .facts = facts,
        .seen_ms = if (w.mem.machine(at)) |m| m.seen_ms else 0,
    }, clock.wallMs()));
}

pub const Found = struct { machine: *const view.Machine, row: *const view.Row };

/// What is known of the session in `pane`, from its computer's last answer;
/// null while there is none.
pub fn rowOf(arena: std.mem.Allocator, pane: u32) error{OutOfMemory}!?Found {
    for (try build(arena)) |*m| for (m.rows) |*r| {
        const place = r.open orelse continue;
        if (place.token == pane) return .{ .machine = m, .row = r };
    };
    return null;
}

/// Whether every computer has answered, or failed to, since somebody began
/// to look.
pub fn settled() bool {
    const w = watch orelse return true;
    for (w.hosts.items) |h| if (h.heard_ms < w.looked_ms) return false;
    return true;
}

/// Ask every computer now, those that were silent too.
pub fn refresh() void {
    const w = watch orelse return;
    logins.forgive();
    syncHosts(w);
    for (w.hosts.items) |h| {
        h.next_ms = 0;
        h.retry.reset();
    }
    w.peers_next_ms = 0;
    tick(w);
}

/// Somebody asks without looking (the control command): what is older than
/// `LOOK_MS` is asked for again, for the next time. No computer is dialled
/// for it that would not be anyway.
pub fn hurry() void {
    const w = watch orelse return;
    const now = clock.nowMs();
    for (w.hosts.items) |h| if (now - h.heard_ms >= LOOK_MS) {
        h.next_ms = 0;
    };
    if (now - w.peers_heard_ms >= LOOK_MS) w.peers_next_ms = 0;
    tick(w);
}

/// What is remembered of a computer, until the next turn of the main loop.
pub fn remembered(spec: []const u8) ?*const memory.Machine {
    return (watch orelse return null).mem.machine(spec);
}

/// What to call the computer at `spec` from what is known without asking
/// anybody; null when it is this one. In `buf`, or good until the next turn
/// of the main loop.
pub fn placeName(cfg: *const Config, buf: []u8, spec: ?[]const u8) ?[]const u8 {
    if (!hosts_mod.isAway(spec)) return null;
    const at = hosts_mod.direct(spec.?);
    const label = hosts_mod.placeLabel(cfg, buf, at);
    const w = watch orelse return label;
    const told = if (w.mem.machine(at)) |m| m.hostname else "";
    const hostname = if (told.len > 0) told else if (w.hostFor(at)) |h| h.called else "";
    return hosts_mod.nameOver(label, at, hostname);
}

/// A computer may have told its own name: the panes on it go by that when it
/// was dialled by its number.
fn nameComputers(w: *Watch) void {
    const wins = Window.liveWindows(w.gpa, w.app) catch return;
    defer w.gpa.free(wins);
    for (wins) |win| for (win.panes.items) |pane| win.nameComputer(pane);
}

/// Everything there is to show, all of it in the arena.
pub fn build(arena: std.mem.Allocator) error{OutOfMemory}![]const view.Machine {
    const w = watch orelse return &.{};
    var asked: std.ArrayList(view.Asked) = .empty;
    for (w.hosts.items) |h| {
        try asked.append(arena, .{ .host = h.spec, .label = h.label, .listing = if (h.listing) |*l| &l.value else null, .failed = h.failed, .called = h.called });
    }
    var open: std.ArrayList(view.Open) = .empty;
    for (Window.liveWindows(arena, w.app) catch return error.OutOfMemory) |win| {
        for (win.panes.items) |pane| {
            const remote = pane.terminal.remote orelse continue;
            try open.append(arena, .{
                .host = remote.host orelse "",
                .session = remote.session,
                .origin_id = remote.origin_id,
                .tab = tabTitle(win, pane) orelse "",
                .token = pane.id,
                .hidden = !pane.shellKnown(),
            });
        }
    }
    return view.owned(arena, try view.build(arena, asked.items, try w.mem.machines(arena), open.items));
}

pub fn isEnding(spec: []const u8, session: []const u8) bool {
    const w = watch orelse return false;
    var buf: [512]u8 = undefined;
    return w.ending.contains(endKey(&buf, spec, session) orelse return false);
}

fn endKey(buf: []u8, spec: []const u8, session: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}\x00{s}", .{ spec, session }) catch null;
}

/// End a session and everything in it, wherever it runs.
pub fn end(spec: []const u8, session: []const u8, origin_id: []const u8) void {
    const w = watch orelse return;
    if (isEnding(spec, session)) return;
    var buf: [512]u8 = undefined;
    const key = w.gpa.dupe(u8, endKey(&buf, spec, session) orelse return) catch return;
    w.ending.put(w.gpa, key, {}) catch return w.gpa.free(key);
    const op = Op.create(spec, .{ .session = session, .origin_id = origin_id }) orelse return ended(w, spec, session, false);
    op.run(w);
}

fn ended(w: *Watch, spec: []const u8, session: []const u8, ok: bool) void {
    var buf: [512]u8 = undefined;
    if (endKey(&buf, spec, session)) |key| if (w.ending.fetchRemove(key)) |kv| w.gpa.free(kv.key);
    if (ok) {
        w.mem.forgetSession(spec, session, clock.wallMs()) catch {};
        if (w.hostFor(spec)) |h| {
            if (h.listing) |*l| for (l.value.sessions) |*s| {
                if (std.mem.eql(u8, s.name, session)) s.exited = true;
            };
            h.next_ms = 0;
        }
    }
    if (w.viewer) |v| {
        if (!ok) v.problem("The session could not be ended. Its computer may be out of reach.");
        v.changed();
    }
}

/// A session of ours lost its pane: its tab was closed, or its program
/// ended. It is not one to start again.
pub fn closed(terminal: *const Terminal) void {
    const w = watch orelse return;
    const remote = terminal.remote orelse return;
    // Closing the tab of any other leaves it running, and so does one that this window let go of; nobody ended one
    // that crashed.
    if (!remote.ephemeral) return;
    if (remote.over) |over| if (over != .unavailable) return;
    w.mem.forgetSession(remote.host orelse "", remote.session, clock.wallMs()) catch {};
}

/// `win` is about to close and to end its shells: they are written down as
/// they are now.
pub fn windowClosing(win: *Window) void {
    const w = watch orelse return;
    record(w);
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(w.gpa);
    for (win.panes.items) |pane| {
        const remote = pane.terminal.remote orelse continue;
        if (remote.ephemeral and remote.host == null) names.append(w.gpa, remote.session) catch return;
    }
    w.mem.endedWithWindow(names.items, clock.wallMs()) catch return;
    save(w);
}

/// Take a session that a restart ended off the list.
pub fn forgetSession(spec: []const u8, session: []const u8) void {
    const w = watch orelse return;
    w.mem.forgetSession(spec, session, clock.wallMs()) catch return;
    save(w);
    if (w.viewer) |v| v.changed();
}

/// A session came into a tab here: ask its computer again soon. With
/// `only_shell`, nothing is left of what ran in it that could be started.
pub fn opened(spec: []const u8, session: []const u8, only_shell: bool) void {
    const w = watch orelse return;
    if (only_shell) w.mem.forgetSession(spec, session, clock.wallMs()) catch {};
    if (w.hostFor(spec)) |h| h.next_ms = 0;
    arm(w, 0);
}

/// Something changed on a computer: ask it again as soon as that costs no login.
pub fn askAgain(spec: []const u8) void {
    const w = watch orelse return;
    const h = w.hostFor(spec) orelse return;
    h.next_ms = 0;
    arm(w, 0);
}

/// Take a computer off the list until it is worked on again.
pub fn forget(spec: []const u8) void {
    const w = watch orelse return;
    w.mem.forget(spec);
    save(w);
    syncHosts(w);
    if (w.viewer) |v| v.changed();
}

/// Whether a computer is only on the list because it is remembered.
pub fn canForget(spec: []const u8) bool {
    const w = watch orelse return false;
    if (spec.len == 0 or liveTerminal(w, spec) != null) return false;
    if (w.mem.machine(spec) == null) return false;
    const cfg = config(w) orelse return true;
    for (cfg.domains.items) |*d| if (hosts_mod.same(d.host, spec)) return false;
    return true;
}

/// Connect to `spec`'s daemon the way this process already does, or null.
/// Never dials.
pub fn idleConn(spec: []const u8) ?mux_client.Conn {
    const host = hostArg(spec);
    if (watch) |w| if (w.hostFor(spec)) |h| if (h.busy) return null;
    var fs = editorio.pool.acquireIdle(host) orelse return null;
    return editorio.takeConn(&fs);
}

/// A spec as the rest of the window code takes it: null = this computer.
pub fn hostArg(spec: []const u8) ?[]const u8 {
    return if (spec.len == 0) null else spec;
}

// ── the loop ─────────────────────────────────────────────────────

fn arm(w: *Watch, ms: i64) void {
    if (w.source != 0) _ = c.g_source_remove(w.source);
    w.source = c.g_timeout_add(@intCast(@max(ms, 10)), @ptrCast(&onTimer), null);
}

fn onTimer(_: ?*anyopaque) callconv(.c) c.gboolean {
    const w = watch orelse return 0;
    w.source = 0;
    tick(w);
    return 0;
}

fn tick(w: *Watch) void {
    const now = clock.nowMs();
    syncHosts(w);
    for (w.hosts.items) |h| collect(w, h, now);
    if (now >= w.record_ms) {
        record(w);
        w.record_ms = now + RECORD_MS;
    }
    for (w.hosts.items) |h| ask(w, h, now);
    askPeers(w, now);
    if (w.mem.unsaved()) save(w);
    arm(w, untilNext(w, now));
    if (w.glance) |g| g.changed();
}

fn untilNext(w: *Watch, now: i64) i64 {
    var wait = w.record_ms - now;
    if (w.glance != null) wait = @min(wait, GLANCE_MS);
    for (w.hosts.items) |h| {
        // An answer over a session's connection has no signal of its own.
        if (h.asked != null) return 150;
        const ways = if (h.relay.due(now)) dialDue(w, h) else @min(dialDue(w, h), h.relay.retry_at_ms);
        if (!h.busy) wait = @min(wait, @max(h.next_ms, h.retry.retry_at_ms, ways) - now);
    }
    if (wantsPeers(w)) wait = @min(wait, w.peers_next_ms - now);
    return std.math.clamp(wait, 150, RECORD_MS);
}

fn config(w: *Watch) ?*const Config {
    var node = c.gtk_application_get_windows(w.app);
    while (node != null) : (node = node.*.next) {
        const win = remotectl.windowFromGtk(@ptrCast(@alignCast(node.*.data))) orelse continue;
        if (!win.destroying) return &win.config;
    }
    return null;
}

/// Bring the list of computers up to date with the config, the windows and
/// the memory.
fn syncHosts(w: *Watch) void {
    var arena_state: std.heap.ArenaAllocator = .init(w.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cfg = config(w) orelse return;
    var open: std.ArrayList([]const u8) = .empty;
    for (Window.liveWindows(arena, w.app) catch return) |win| {
        for (win.panes.items) |p| if (hostOf(p.terminal)) |spec| open.append(arena, spec) catch return;
        for (win.app_sessions.items) |a| if (hostOf(a.terminal)) |spec| open.append(arena, spec) catch return;
    }
    const wanted = hosts_mod.list(arena, cfg, open.items, w.mem.machines(arena) catch return) catch return;
    for (w.hosts.items) |h| h.kept = h.busy;
    for (wanted) |*want| {
        if (w.hostFor(want.spec)) |h| {
            h.kept = true;
            if (!std.mem.eql(u8, h.label, want.label)) {
                const label = w.gpa.dupe(u8, want.label) catch continue;
                w.gpa.free(h.label);
                h.label = label;
            }
        } else addHost(w, want) catch {};
    }
    var i: usize = 0;
    while (i < w.hosts.items.len) {
        if (w.hosts.items[i].kept) {
            i += 1;
        } else w.hosts.orderedRemove(i).deinit(w.gpa);
    }
}

fn addHost(w: *Watch, want: *const hosts_mod.Host) error{OutOfMemory}!void {
    try w.hosts.ensureUnusedCapacity(w.gpa, 1);
    const h = try w.gpa.create(Host);
    errdefer w.gpa.destroy(h);
    const spec = try w.gpa.dupe(u8, want.spec);
    errdefer w.gpa.free(spec);
    h.* = .{ .spec = spec, .label = try w.gpa.dupe(u8, want.label) };
    w.hosts.appendAssumeCapacity(h);
}

fn hostOf(term: *const Terminal) ?[]const u8 {
    const remote = term.remote orelse return null;
    return remote.host orelse "";
}

/// A session of ours on `spec` whose connection can carry the question for
/// the whole computer.
fn liveTerminal(w: *Watch, spec: []const u8) ?*Terminal {
    var node = c.gtk_application_get_windows(w.app);
    while (node != null) : (node = node.*.next) {
        const win = remotectl.windowFromGtk(@ptrCast(@alignCast(node.*.data))) orelse continue;
        for (win.panes.items) |p| if (carries(p.terminal, spec)) return p.terminal;
        for (win.app_sessions.items) |a| if (carries(a.terminal, spec)) return a.terminal;
    }
    return null;
}

/// Whether a session of ours on that computer has its connection: with
/// whichever of the daemons there, or with the one at `spec` itself, when that
/// does not know the question for the whole computer.
fn sessionOn(w: *Watch, spec: []const u8, which: enum { any, without_host_list }) bool {
    var node = c.gtk_application_get_windows(w.app);
    while (node != null) : (node = node.*.next) {
        const win = remotectl.windowFromGtk(@ptrCast(@alignCast(node.*.data))) orelse continue;
        for (win.panes.items) |p| {
            const remote = p.terminal.remote orelse continue;
            if (!remote.canSend()) continue;
            if (switch (which) {
                .any => hosts_mod.sameComputer(remote.host, spec),
                .without_host_list => !remote.conn.caps.host_list and hosts_mod.same(remote.host orelse "", spec),
            }) return true;
        }
    }
    return false;
}

fn carries(term: *Terminal, spec: []const u8) bool {
    const remote = term.remote orelse return false;
    return remote.canSend() and remote.conn.caps.host_list and hosts_mod.same(remote.host orelse "", spec);
}

/// When a computer may be dialled again: while somebody looks, at once;
/// otherwise as often as the user asked for, which may be never.
fn dialDue(w: *Watch, h: *const Host) i64 {
    if (w.viewer != null or h.spec.len == 0) return 0;
    const minutes: i64 = if (config(w)) |cfg| cfg.computer_check_minutes else 0;
    if (minutes == 0) return std.math.maxInt(i64);
    return if (h.dialled_ms == 0) 0 else h.dialled_ms + minutes * 60_000;
}

fn ask(w: *Watch, h: *Host, now: i64) void {
    const live = liveTerminal(w, h.spec);
    if (live == null) h.unanswered_ms = 0;
    if (h.busy or h.asked != null) return;
    const due = now >= h.next_ms and h.retry.due(now);
    // A glance is no reason to dial one a moment earlier, and failed dials
    // are none to leave the connection of a session unasked.
    const glanced = if (w.glance) |g| hosts_mod.same(g.spec, h.spec) and now - @max(h.answered_ms, h.unanswered_ms) >= LOOK_MS else false;
    if (!due and !glanced) return;
    if (h.relay.due(now)) if (live) |term| {
        const seen = term.remote.?.host_list_seq;
        // One that is out already, for whoever asked, answers this too.
        _ = term.requestHostList();
        h.asked = .{ .on = term.drain, .seen = seen, .since_ms = now };
        return;
    };
    if (!due or now < dialDue(w, h)) return;
    const op = Op.create(h.spec, null) orelse return;
    h.busy = true;
    h.dialled_ms = now;
    op.run(w);
}

/// Whether a computer's list leaves out the assistants in it.
fn wantsPeers(w: *const Watch) bool {
    if (w.peers_busy) return false;
    for (w.hosts.items) |h| if (h.listing) |*l| if (peers_mod.wants(&l.value)) return true;
    return false;
}

/// Ask the daemon of this computer, which costs no login anywhere.
fn askPeers(w: *Watch, now: i64) void {
    if (now < w.peers_next_ms or !wantsPeers(w)) return;
    const op = Op.create("", null) orelse return;
    op.for_peers = true;
    w.peers_busy = true;
    op.run(w);
}

fn learnPeers(w: *Watch, news: ?Peers, now: i64) void {
    w.peers_busy = false;
    w.peers_heard_ms = now;
    w.peers_next_ms = now + if (w.viewer != null) LOOK_MS else RECORD_MS;
    const peers = news orelse return;
    for (w.hosts.items) |h| if (h.listing) |*l| {
        h.called = peers_mod.fill(&l.value, peers.value.peers);
    };
    if (w.peers) |*old| old.deinit();
    w.peers = peers;
    nameComputers(w);
    if (w.viewer) |v| v.changed();
}

/// Take the answer that came over a session's connection.
fn collect(w: *Watch, h: *Host, now: i64) void {
    const asked = h.asked orelse return;
    const term = asked.on.resolve() orelse {
        h.asked = null;
        return;
    };
    const reply = term.hostList(asked.seen) orelse {
        if (now - asked.since_ms < REPLY_MS) return;
        h.asked = null;
        // A question is gone with the connection it went over.
        if (term.remote) |r| if (r.host_list_sent_ms != 0) {
            h.unanswered_ms = now;
        };
        return silent(w, h, now);
    };
    h.asked = null;
    const listing = mux_cli.parseWelcome(w.gpa, reply.payload) orelse {
        h.unanswered_ms = now;
        return silent(w, h, now);
    };
    if (std.mem.eql(u8, listing.value.scope, "host")) {
        h.relay.reset();
        answered(w, h, listing, now);
    } else {
        // The session's worker is of an older build, or its broker did not
        // answer it in time: it listed itself.
        listing.deinit();
        _ = h.relay.fail(now);
    }
}

fn silent(w: *Watch, h: *Host, now: i64) void {
    h.failed = true;
    h.heard_ms = now;
    _ = h.retry.fail(now);
    if (w.viewer) |v| v.changed();
}

fn answered(w: *Watch, h: *Host, listing: Listing, now: i64) void {
    h.failed = false;
    h.heard_ms = now;
    h.answered_ms = now;
    h.unanswered_ms = 0;
    h.retry.reset();
    h.next_ms = now + if (w.viewer != null) LOOK_MS else RECORD_MS;
    if (h.listing) |*old| old.deinit();
    h.listing = listing;
    h.called = if (w.peers) |*p| peers_mod.fill(&h.listing.?.value, p.value.peers) else "";
    const news = w.mem.learn(h.spec, &listing.value, clock.wallMs()) catch memory.News{};
    if (news.lost > 0 and news.restart == .computer) announce(w, h, news.lost);
    nameComputers(w);
    if (w.viewer) |v| v.changed();
}

/// Tell that a restart ended sessions, in the window that is in front.
fn announce(w: *Watch, h: *const Host, lost: usize) void {
    if (w.viewer != null) return;
    var buf: [256:0]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, "{s} was restarted. {d} {s} with it.", .{ h.label, lost, if (lost == 1) "session ended" else "sessions ended" }, 0) catch return;
    const node = c.gtk_application_get_windows(w.app);
    if (node == null) return;
    const win = remotectl.windowFromGtk(@ptrCast(@alignCast(node.*.data))) orelse return;
    const toast = c.adw_toast_new(text.ptr) orelse return;
    c.adw_toast_set_timeout(toast, 20);
    c.adw_toast_set_button_label(toast, "Show");
    _ = c.g_signal_connect_data(toast, "button-clicked", @ptrCast(&onShowLost), null, null, c.G_CONNECT_DEFAULT);
    c.adw_toast_overlay_add_toast(win.toast_overlay, toast);
}

fn onShowLost(_: *c.AdwToast, _: ?*anyopaque) callconv(.c) void {
    const w = watch orelse return;
    const active = c.gtk_application_get_active_window(w.app) orelse return;
    const win = remotectl.windowFromGtk(active) orelse return;
    @import("machineswin.zig").open(win);
}

// ── the memory ───────────────────────────────────────────────────

/// Take what our windows show into the memory: the names tabs give their
/// sessions, which an older daemon does not know.
fn record(w: *Watch) void {
    var arena_state: std.heap.ArenaAllocator = .init(w.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const wins = Window.liveWindows(arena, w.app) catch return;
    for (w.hosts.items) |h| {
        var open: std.ArrayList(memory.Open) = .empty;
        for (wins) |win| for (win.panes.items) |pane| {
            const term = pane.terminal;
            const remote = term.remote orelse continue;
            if (remote.is_app or remote.over == .crashed or term.screen.child_exited or !pane.shellKnown()) continue;
            if (!hosts_mod.same(remote.host orelse "", h.spec)) continue;
            open.append(arena, .{
                .name = remote.session,
                .origin_id = remote.origin_id,
                .title = pane.userTitle(lockedTabTitle(win, pane)),
                .doing = term.screen.last_title orelse "",
                .cwd = term.cwd orelse "",
            }) catch return;
        };
        if (open.items.len > 0) _ = w.mem.learnOpen(h.spec, open.items, clock.wallMs()) catch return;
    }
}

fn save(w: *Watch) void {
    const path = w.path orelse return;
    w.mem.save(path) catch |err| std.debug.print("sketerm: the list of computers could not be saved: {s}\n", .{@errorName(err)});
}

/// First run: the sessions the saved layouts point at are remembered as if
/// they had been seen.
fn seed(w: *Watch) void {
    const now = clock.wallMs();
    inline for (.{ layout_mod.defaultSavePath, layout_mod.defaultLayoutPath }) |pathOf| {
        const path = pathOf(w.gpa) catch return;
        defer w.gpa.free(path);
        if (layout_mod.load(w.gpa, path)) |saved| {
            defer saved.deinit();
            for (saved.value.tabs) |*tab| seedTree(w, tab, &tab.tree, now);
        } else |_| {}
    }
}

fn seedTree(w: *Watch, tab: *const layout_mod.TabSpec, tree: *const layout_mod.Tree, now: i64) void {
    switch (tree.*) {
        .pane => |*p| {
            if (p.mux_session.len == 0 or !hosts_mod.isComputer(p.mux_host)) return;
            _ = w.mem.learnOpen(p.mux_host, &.{.{
                .name = p.mux_session,
                .title = if (tab.title_locked orelse true) tab.title else "",
                .cwd = if (std.mem.eql(u8, p.cwd, "/")) "" else p.cwd,
            }}, now) catch {};
        },
        .split => |*s| for (s.children) |*child| seedTree(w, tab, child, now),
    }
}

fn tabTitle(win: *Window, pane: *Pane) ?[]const u8 {
    const page = @import("window.zig").tabPageForPane(win, pane) orelse return null;
    const text = c.adw_tab_page_get_title(page);
    return if (text == null) null else std.mem.span(@as([*:0]const u8, @ptrCast(text)));
}

/// The tab's title when a person gave it.
fn lockedTabTitle(win: *Window, pane: *Pane) ?[]const u8 {
    const page = @import("window.zig").tabPageForPane(win, pane) orelse return null;
    if (c.g_object_get_data(@ptrCast(@alignCast(page)), "sketerm-title-locked") == null) return null;
    return tabTitle(win, pane);
}

// ── workers ──────────────────────────────────────────────────────

/// One question to one daemon, or the end of one session, on a worker of
/// its own. An idle connection of the process is used first, and one that
/// answered is left there for the next.
const Op = struct {
    generation: usize,
    spec: []u8,
    end: ?End = null,
    /// The question is which assistants it knows, not which sessions.
    for_peers: bool = false,
    conn: ?mux_client.Conn = null,
    ticket: ?mux_client.UdpTicket = null,
    listing: ?Listing = null,
    peers: ?Peers = null,
    ok: bool = false,

    const End = struct { session: []const u8, origin_id: []const u8 };
    const gpa = std.heap.c_allocator;

    fn create(spec: []const u8, ending: ?End) ?*Op {
        const op = gpa.create(Op) catch return null;
        op.* = .{ .generation = generation, .spec = gpa.dupe(u8, spec) catch {
            gpa.destroy(op);
            return null;
        } };
        if (ending) |e| {
            const session = gpa.dupe(u8, e.session) catch {
                op.destroy();
                return null;
            };
            op.end = .{ .session = session, .origin_id = gpa.dupe(u8, e.origin_id) catch {
                gpa.free(session);
                op.destroy();
                return null;
            } };
        }
        return op;
    }

    fn destroy(op: *Op) void {
        if (op.conn) |*conn| conn.deinit();
        if (op.listing) |*l| l.deinit();
        if (op.peers) |*p| p.deinit();
        if (op.end) |e| {
            gpa.free(e.session);
            gpa.free(e.origin_id);
        }
        gpa.free(op.spec);
        gpa.destroy(op);
    }

    fn run(op: *Op, w: *Watch) void {
        var fs = editorio.pool.acquireIdle(hostArg(op.spec));
        if (fs) |*f| {
            op.conn = editorio.takeConn(f);
        } else if (mux_client.udpTicketEligible(op.spec) and op.spec.len > 0) {
            // A session over UDP can let a second connection in without a
            // login. The callback comes exactly once, within seconds.
            if (liveWindow(w)) |win| {
                if (win.mintUdpTicket(mux_client.RemoteSpec.parse(op.spec).host, @ptrCast(op), onTicket)) return;
            }
        }
        op.spawn();
    }

    fn onTicket(user: ?*anyopaque, ticket: ?mux_client.UdpTicket) void {
        const op = cast.userData(Op, user);
        op.ticket = ticket;
        op.spawn();
    }

    fn spawn(op: *Op) void {
        const thread = std.Thread.spawn(.{}, threadMain, .{op}) catch {
            _ = c.g_idle_add(@ptrCast(&onDone), @ptrCast(op));
            return;
        };
        thread.detach();
    }

    fn threadMain(op: *Op) void {
        // The idle connection may have died since it was last used.
        if (op.conn != null) {
            op.ok = op.talk();
            if (!op.ok) {
                op.conn.?.deinit();
                op.conn = null;
            }
        }
        if (!op.ok) {
            op.conn = op.dial() catch null;
            if (op.conn != null) op.ok = op.talk();
        }
        _ = c.g_idle_add(@ptrCast(&onDone), @ptrCast(op));
    }

    fn dial(op: *Op) !mux_client.Conn {
        if (op.ticket) |ticket| {
            if (mux_client.Conn.connectUdpTicket(gpa, op.spec, ticket)) |conn| return conn else |_| {}
        }
        if (op.spec.len == 0) return mux_client.Conn.connectLocalExisting(gpa);
        var cfg = Config.load(gpa);
        defer cfg.deinit();
        var options = cfg.muxConnectOptions();
        if (op.end == null) options.who = .itself;
        return mux_client.Conn.connectRemote(gpa, op.spec, options);
    }

    fn talk(op: *Op) bool {
        const conn = &op.conn.?;
        if (op.end) |e| {
            conn.sendKill(.{ .name = e.session, .origin_id = e.origin_id }) catch return false;
            const f = conn.recvExpectFor(&.{.ok}, OP_MS) catch return false;
            f.deinit(gpa);
            return true;
        }
        if (op.for_peers) {
            var peer: peerclient.Peer = .init(conn);
            defer peer.deinit();
            if (peer.available()) op.peers = peer.list(gpa, OP_MS) catch return false;
            return true;
        }
        conn.sendFrame(.list, "") catch return false;
        const f = conn.recvExpectFor(&.{.welcome}, OP_MS) catch return false;
        defer f.deinit(gpa);
        op.listing = mux_cli.parseWelcome(gpa, f.payload);
        return op.listing != null;
    }

    fn onDone(user: ?*anyopaque) callconv(.c) c.gboolean {
        const op = cast.userData(Op, user);
        defer op.destroy();
        const w = if (op.generation == generation) watch orelse return 0 else return 0;
        if (op.ok) if (op.conn) |conn| {
            editorio.returnConn(hostArg(op.spec), conn);
            op.conn = null;
        };
        if (op.end) |e| {
            ended(w, op.spec, e.session, op.ok);
        } else if (op.for_peers) {
            const peers = op.peers;
            op.peers = null;
            learnPeers(w, peers, clock.nowMs());
        } else if (w.hostFor(op.spec)) |h| {
            h.busy = false;
            const now = clock.nowMs();
            if (op.listing) |listing| {
                op.listing = null;
                answered(w, h, listing, now);
            } else silent(w, h, now);
        }
        arm(w, untilNext(w, clock.nowMs()));
        return 0;
    }
};

fn liveWindow(w: *Watch) ?*Window {
    var node = c.gtk_application_get_windows(w.app);
    while (node != null) : (node = node.*.next) {
        const win = remotectl.windowFromGtk(@ptrCast(@alignCast(node.*.data))) orelse continue;
        if (!win.destroying) return win;
    }
    return null;
}
