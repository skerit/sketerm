//! Ambient visibility of running assistants: what every `sketerm mcp`
//! this window can reach is doing, watchable from here by default.
//!
//! One discovery home, two sources. The LOCAL MCP registry
//! (`ipc/mcp_registry.zig`, flock liveness) is watched with a
//! GFileMonitor plus a slow fallback tick, and each live instance's
//! private daemon is polled for its sessions on every tick. REMOTE
//! assistants come from the `assistants` report in the list reply of
//! every remote per-user daemon the window already talks to (a pane's or
//! app session's host; capability `assistants`, absent = none): polled
//! every other tick over that pane's own session connection
//! (`Terminal.requestHostList`), never a dial of its own. A
//! remote server is keyed by the route to its instance daemon (`sshroute.watchSpec`,
//! `route:A#key`), so two specs reaching one machine report it once,
//! and the local daemon's report is never read (the registry covers this
//! machine). A remote instance's OWN daemon is polled through its route
//! only while the popover or the overview of computers shows it;
//! otherwise its rows are the agents its report publishes. Each
//! agent's sessions attach where `watchSpec` says: the instance daemon,
//! or `route:A/B` for one placed on B.
//!
//! A browser is normally a `web-*` session of the instance's daemon. A
//! NAMED instance's engine is owned by that daemon and renders into no
//! session at all, so it is listed from its presence record instead
//! (`webpresence.sessionlessEngine`: read beside a local socket, the
//! `engine` fact of a remote daemon's list) as a browser row with an
//! empty session name, watched through the helper's direct socket.
//!
//! The result feeds four surfaces: the chip at the end of the tab bar
//! (in the header of a window without one) with its popover, the
//! per-pane "AI attached" chip's click, the assistants part of
//! "Computers and Sessions" (`embed`), and the agent glance: each
//! pane whose session an assistant runs in gets its agents' tally
//! (titlebar chip + popover, `agentbadge.zig`), each tab the sum over
//! its panes (`refreshGlances`, `ipc/agentglance.zig`).
//!
//! Disappearance is normal, not an error: an isolated instance's
//! daemon retires after 120 s idle and a web session has a 60 s
//! no-client TTL, so entries simply leave the roster. A remote
//! instance that died leaves with its host's next report; an attach
//! that still races it fails with the route's named refusal, as a toast.
//!
//! The badge popover is synced, never rebuilt, while it shows: a
//! section or row whose identity (`SectionKey`, `RowKey`) holds keeps
//! its widgets and only its labels and state change, so a roster change
//! cannot replace a button between a press and its release.
//!
//! Lifetimes: heap row contexts are owned by their button (mechanism
//! 1, `GDestroyNotify`), the popover's, a section's and a row's view
//! by its widget (mechanism 1, qdata); the popover is unparented by
//! the chip's own destroy handler; every worker handback and timer
//! resolves through the `dead` fence, and `stop` frees the watcher only
//! once the last worker has reported.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const clock = @import("../util/clock.zig");
const mcp_registry = @import("../ipc/mcp_registry.zig");
const mux_client = @import("../mux/client.zig");
const sshroute = @import("../mux/sshroute.zig");
const mux_cli = @import("../ipc/mux_cli.zig");
const muxtabs = @import("muxtabs.zig");
const editorio = @import("editorio.zig");
const webwatch = @import("webwatch.zig");
const webpresence = @import("../web/webpresence.zig");
const sockpath = @import("../mux/sockpath.zig");
const strz = @import("../util/strz.zig");
const Config = @import("../config.zig").Config;
const sessname = @import("../mux/sessname.zig");
const vocab = @import("../agent/vocab.zig");
const glance = @import("../ipc/agentglance.zig");
const agentbadge = @import("agentbadge.zig");
const a11y = @import("../a11y/atspi.zig");
const winmod = @import("window.zig");
const Window = winmod.Window;
const Pane = @import("pane.zig").Pane;
const Terminal = @import("../terminal.zig").Terminal;

/// Slow fallback for a registry change the monitor missed (no GIO
/// backend, a lost inotify event) and the roster refresh cadence.
const TICK_MS: c_uint = 3000;
/// `TICK_MS`, or the test hook `SKETERM_ASSISTANTS_TICK_MS=<ms>` (at
/// least 50), which lets a rig land ticks inside a window's teardown.
fn tickMs() c_uint {
    const raw = c.getenv("SKETERM_ASSISTANTS_TICK_MS") orelse return TICK_MS;
    const ms = std.fmt.parseInt(c_uint, std.mem.span(raw), 10) catch return TICK_MS;
    return @max(ms, 50);
}
/// Coalesces the CREATED + CHANGED + lock events one registration emits.
const RESCAN_DEBOUNCE_MS: c_uint = 150;
/// Bound on one daemon's `list` reply; past it the daemon reads as
/// unavailable until the next tick.
const LIST_TIMEOUT_MS: i64 = 5_000;
/// A remote daemon's assistants report, over a session connection to it,
/// is asked for every other tick.
fn hostPollMs() i64 {
    return @as(i64, tickMs()) * 2;
}
/// A daemon without the `assistants` capability is asked again only
/// this rarely (it may be upgraded and restarted).
const HOST_UNSUPPORTED_MS: i64 = 120_000;

/// What a session on an assistant's daemon is, for the icon and the
/// aggregate label. Derived from the daemon's own facts, never from
/// the assistant.
pub const Kind = enum {
    web,
    app,
    terminal,

    /// Bundled icons (data/icons): theme icons such as
    /// utilities-terminal-symbolic sit in Adwaita's legacy set, which a
    /// Breeze theme chain never reaches, and rendered as placeholders.
    pub fn icon(self: Kind) [*:0]const u8 {
        return switch (self) {
            .web => "sketerm-web-symbolic",
            .app => "sketerm-app-symbolic",
            .terminal => "sketerm-terminal-symbolic",
        };
    }

    fn noun(self: Kind, plural: bool) []const u8 {
        return switch (self) {
            .web => if (plural) "browsers" else "browser",
            .app => if (plural) "apps" else "app",
            .terminal => if (plural) "terminals" else "terminal",
        };
    }
};

/// `webdrive` names its browser session `web-<pid>-<hex>` and it is an
/// app session; every other app session is a launched application.
pub fn kindOf(name: []const u8, app: bool) Kind {
    if (!app) return .terminal;
    if (std.mem.startsWith(u8, name, "web-")) return .web;
    return .app;
}

/// One sub-agent as the server's registry record publishes it.
pub const Agent = struct {
    id: []u8,
    /// The registry's app id (`claude`, `opencode`).
    app: []u8,
    sessions: [][]u8,
    /// Host spec its sessions attach at (`sshroute.watchSpec`).
    watch: []u8,
    /// Null = unknown (a server that predates publishing it).
    attention: ?vocab.Attention = null,
    state: ?vocab.State = null,

    fn deinit(self: *Agent, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.app);
        for (self.sessions) |s| allocator.free(s);
        allocator.free(self.sessions);
        allocator.free(self.watch);
    }
};

pub const Session = struct {
    name: []u8,
    title: []u8,
    origin_id: []u8,
    kind: Kind,
    viewers: u32,
    browser: webpresence.Metadata = .{},
    /// Attach host when the session is NOT on the assistant's own
    /// daemon (an agent placed on another host); null = `Assistant.host`.
    host: ?[]u8 = null,
    /// Index into the assistant's `agents` for a sub-agent's session.
    agent: ?u16 = null,

    fn deinit(self: *Session, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.title);
        allocator.free(self.origin_id);
        if (self.host) |h| allocator.free(h);
    }

    pub fn attachHost(self: *const Session, a: *const Assistant) []const u8 {
        return self.host orelse a.host;
    }
};

/// One instance-daemon list poll, owned on the C heap like the worker
/// that produced it.
const Listing = struct {
    parsed: std.json.Parsed(mux_cli.Welcome),
    browsers: []webpresence.Metadata,

    fn deinit(self: *Listing) void {
        self.parsed.deinit();
        std.heap.c_allocator.free(self.browsers);
    }
};

/// How the last poll of an instance's own daemon went.
pub const Reach = enum {
    pending,
    ok,
    /// The server is live but its private daemon is not running: it
    /// retires after a while without sessions, which is normal.
    idle,
    /// Unreachable: no answer, or a refusal other than "not running".
    failed,
};

pub const Assistant = struct {
    pid: c.pid_t,
    mode: mcp_registry.Mode,
    /// Never empty: the registry's display name, else `mcp <pid>`; a
    /// remote one also says where (`tmp-12 on box`).
    name: []u8,
    /// Where it logs, or its profile; may be empty.
    detail: []u8,
    /// The host spec of its own daemon and its identity in the roster:
    /// `sock:<mux socket>` here, `route:<host>#<instance>` remotely.
    host: []u8,
    /// The host spec of the daemon whose report named it; null = the
    /// local registry.
    reached: ?[]u8 = null,
    /// The instance key (`route:...#key`); empty for a local one.
    instance: []const u8 = &.{},
    agents: std.ArrayList(Agent) = .empty,
    agents_fp: u64 = 0,
    /// The pane session it was started from and that session's daemon
    /// socket (on its own host); null = none, or a server or daemon
    /// too old to say (then no pane shows its agents).
    session: ?[]u8 = null,
    session_socket: ?[]u8 = null,
    /// The last poll of its own daemon; for a remote one only while a
    /// surface that shows it is open.
    listing: ?Listing = null,
    listing_fp: u64 = 0,
    /// The instance's browser engine that no session stands for (a
    /// named instance's broker-owned one); a row with an empty name.
    engine: ?webpresence.Metadata = null,
    /// Rows: its daemon's sessions plus its agents' sessions elsewhere.
    sessions: std.ArrayList(Session) = .empty,
    /// A worker thread owns the connection; polls are serialized.
    busy: bool = false,
    /// Idle persistent connection reused by every poll and handed to an
    /// attach, exactly like the Overview's per-daemon connection. Local
    /// only: a remote instance's idles in `editorio.pool`.
    conn: ?mux_client.Conn = null,
    reach: Reach = .pending,
    /// Why the last poll failed (a route names the refusing hop).
    why_buf: [160]u8 = undefined,
    why_len: usize = 0,
    /// Mark-and-sweep flag for a rescan or a host report.
    seen: bool = true,

    pub fn label(self: *const Assistant) []const u8 {
        return self.name;
    }

    /// Whether it has a session row to act on; the rest are listed apart.
    pub fn usable(self: *const Assistant) bool {
        return self.sessions.items.len > 0;
    }

    /// Why an instance without sessions has none, for people.
    pub fn absence(self: *const Assistant, buf: []u8) []const u8 {
        return switch (self.reach) {
            .failed => if (self.why().len > 0)
                std.fmt.bufPrint(buf, "unreachable: {s}", .{self.why()}) catch "unreachable"
            else
                "unreachable: its daemon did not answer",
            .idle => "idle: its daemon is not running (it stops after a while without sessions)",
            .pending, .ok => "no sessions yet",
        };
    }

    /// The browser `session` of this assistant as a watch target: through the reporting daemon when it is remote.
    pub fn watchTarget(self: *const Assistant, session: []const u8) webwatch.Target {
        if (self.reached) |reached| return .{ .remote = .{ .host = reached, .instance = self.instance, .session = session } };
        return .{ .local = .{ .mux_socket = self.host["sock:".len..], .session = session } };
    }

    pub fn why(self: *const Assistant) []const u8 {
        return self.why_buf[0..self.why_len];
    }

    fn noteFailure(self: *Assistant, text: []const u8) void {
        const n = @min(text.len, self.why_buf.len);
        @memcpy(self.why_buf[0..n], text[0..n]);
        self.why_len = n;
    }

    fn deinit(self: *Assistant, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.detail);
        allocator.free(self.host);
        if (self.reached) |r| allocator.free(r);
        allocator.free(self.instance);
        if (self.session) |v| allocator.free(v);
        if (self.session_socket) |v| allocator.free(v);
        self.clearAgents(allocator);
        self.agents.deinit(allocator);
        if (self.listing) |*l| l.deinit();
        self.clearSessions(allocator);
        self.sessions.deinit(allocator);
        if (self.conn) |*conn| conn.deinit();
    }

    pub fn origin(self: *const Assistant) glance.Origin {
        return .{ .reached = self.reached, .session = self.session, .session_socket = self.session_socket };
    }

    /// Record where the server was started. @return whether it changed.
    fn setOrigin(self: *Assistant, allocator: std.mem.Allocator, session: ?[]const u8, socket: ?[]const u8) bool {
        if (strEqOpt(self.session, session) and strEqOpt(self.session_socket, socket)) return false;
        const new_session = if (session) |v| allocator.dupe(u8, v) catch return false else null;
        const new_socket = if (socket) |v| allocator.dupe(u8, v) catch {
            if (new_session) |ns| allocator.free(ns);
            return false;
        } else null;
        if (self.session) |v| allocator.free(v);
        if (self.session_socket) |v| allocator.free(v);
        self.session = new_session;
        self.session_socket = new_socket;
        return true;
    }

    fn clearSessions(self: *Assistant, allocator: std.mem.Allocator) void {
        for (self.sessions.items) |*s| s.deinit(allocator);
        self.sessions.clearRetainingCapacity();
    }

    fn clearAgents(self: *Assistant, allocator: std.mem.Allocator) void {
        for (self.agents.items) |*ag| ag.deinit(allocator);
        self.agents.clearRetainingCapacity();
    }

    fn findSession(self: *Assistant, name: []const u8) ?*Session {
        for (self.sessions.items) |*s| if (std.mem.eql(u8, s.name, name)) return s;
        return null;
    }

    /// The agent owning `session` at `host`, if any.
    fn agentAt(self: *const Assistant, host: []const u8, session: []const u8) ?u16 {
        for (self.agents.items, 0..) |ag, i| {
            if (!std.mem.eql(u8, ag.watch, host)) continue;
            for (ag.sessions) |s| if (std.mem.eql(u8, s, session)) return @intCast(i);
        }
        return null;
    }

    /// Replace the agents from a registry record or report (`null` =
    /// a server that predates publishing them). @return whether they changed.
    fn setAgents(self: *Assistant, allocator: std.mem.Allocator, src: ?[]const mcp_registry.Agent) bool {
        const fp = agentsFingerprint(src);
        if (fp == self.agents_fp) return false;
        self.clearAgents(allocator);
        self.agents_fp = fp;
        const local_socket = if (self.reached == null and std.mem.startsWith(u8, self.host, "sock:")) self.host["sock:".len..] else "";
        const list: []const mcp_registry.Agent = src orelse &.{};
        for (list) |ag| {
            self.appendAgent(allocator, ag, local_socket) catch {
                // Show what fit; a later record retries from scratch.
                self.agents_fp = 0;
                break;
            };
        }
        return true;
    }

    fn appendAgent(self: *Assistant, allocator: std.mem.Allocator, ag: mcp_registry.Agent, local_socket: []const u8) !void {
        if (self.agents.items.len >= std.math.maxInt(u16)) return;
        // An agent at a location this build cannot read, or one no
        // route can name, has nowhere to be watched: skip it.
        const where = sshroute.Location.parse(ag.location) orelse return;
        var buf: [512]u8 = undefined;
        const watch_src = sshroute.watchSpec(&buf, self.reached, self.instance, local_socket, where) catch return;
        const watch = try allocator.dupe(u8, watch_src);
        errdefer allocator.free(watch);
        const id = try allocator.dupe(u8, ag.id);
        errdefer allocator.free(id);
        const app = try allocator.dupe(u8, ag.app);
        errdefer allocator.free(app);
        const sessions = try allocator.alloc([]u8, ag.sessions.len);
        var n: usize = 0;
        errdefer {
            for (sessions[0..n]) |s| allocator.free(s);
            allocator.free(sessions);
        }
        for (ag.sessions) |s| {
            sessions[n] = try allocator.dupe(u8, s);
            n += 1;
        }
        try self.agents.append(allocator, .{
            .id = id,
            .app = app,
            .sessions = sessions,
            .watch = watch,
            .attention = ag.attentionOrState(),
            .state = ag.stateFact(),
        });
    }

    /// Rebuild the rows from the last listing and the agents: the
    /// listing's live sessions (an agent's labelled as such), then every
    /// agent session the listing cannot hold (placed elsewhere, or no
    /// listing yet). Out of memory leaves what fit.
    fn rebuildRows(self: *Assistant, allocator: std.mem.Allocator) void {
        self.clearSessions(allocator);
        if (self.listing) |*l| {
            for (l.parsed.value.sessions, 0..) |info, index| {
                if (info.exited) continue;
                const meta: webpresence.Metadata = if (index < l.browsers.len) l.browsers[index] else .{};
                self.appendRow(allocator, info.name, info.title, info.origin_id, kindOf(info.name, info.app), info.viewerCount(), meta, null, self.agentAt(self.host, info.name)) catch return;
            }
        }
        if (self.engine) |meta| {
            if (!self.hasRow("", null)) self.appendRow(allocator, "", "", "", .web, 0, meta, null, null) catch return;
        }
        for (self.agents.items, 0..) |ag, i| {
            const own = std.mem.eql(u8, ag.watch, self.host);
            // A fresh listing of its own daemon is the truth there.
            if (own and self.listing != null) continue;
            for (ag.sessions) |s| {
                if (self.hasRow(s, if (own) null else ag.watch)) continue;
                self.appendRow(allocator, s, "", "", .terminal, 0, .{}, if (own) null else ag.watch, @intCast(i)) catch return;
            }
        }
    }

    fn sessionOf(self: *const Assistant, key: RowKey) ?*const Session {
        for (self.sessions.items) |*s| {
            if (key.same(.{ .session = s.name, .attach_host = s.attachHost(self), .kind = s.kind })) return s;
        }
        return null;
    }

    /// What its own daemon said of `s` last.
    fn listed(self: *const Assistant, s: *const Session) ?mux_cli.SessionInfo {
        const l = if (s.host == null) self.listing orelse return null else return null;
        for (l.parsed.value.sessions) |info| if (std.mem.eql(u8, info.name, s.name)) return info;
        return null;
    }

    fn hasRow(self: *const Assistant, name: []const u8, host: ?[]const u8) bool {
        for (self.sessions.items) |s| {
            if (std.mem.eql(u8, s.name, name) and strEqOpt(s.host, host)) return true;
        }
        return false;
    }

    fn appendRow(
        self: *Assistant,
        allocator: std.mem.Allocator,
        name_src: []const u8,
        title_src: []const u8,
        origin_src: []const u8,
        kind: Kind,
        viewers: u32,
        browser: webpresence.Metadata,
        host_src: ?[]const u8,
        agent: ?u16,
    ) !void {
        const name = try allocator.dupe(u8, name_src);
        errdefer allocator.free(name);
        const title = try allocator.dupe(u8, title_src);
        errdefer allocator.free(title);
        const origin_id = try allocator.dupe(u8, origin_src);
        errdefer allocator.free(origin_id);
        const host = if (host_src) |h| try allocator.dupe(u8, h) else null;
        errdefer if (host) |h| allocator.free(h);
        try self.sessions.append(allocator, .{
            .name = name,
            .title = title,
            .origin_id = origin_id,
            .kind = kind,
            .viewers = viewers,
            .browser = browser,
            .host = host,
            .agent = agent,
        });
    }
};

const strEqOpt = @import("../util/strz.zig").eqOpt;

fn agentsFingerprint(src: ?[]const mcp_registry.Agent) u64 {
    const agents = src orelse return 1;
    var hash: u64 = 2;
    for (agents) |ag| {
        hash = std.hash.Wyhash.hash(hash, ag.id);
        hash = std.hash.Wyhash.hash(hash, ag.app);
        hash = std.hash.Wyhash.hash(hash, ag.location);
        for (ag.sessions) |s| hash = std.hash.Wyhash.hash(hash, s);
        // Absent and empty must differ: an older server's agent is unknown.
        hash = std.hash.Wyhash.hash(hash, ag.attention orelse "\x00");
        hash = std.hash.Wyhash.hash(hash, ag.state orelse "\x00");
    }
    return hash;
}

/// Whether `host`'s list reply describes ANOTHER machine's registry.
pub const reportsRemote = glance.remotePerUser;

pub const placeLabel = @import("../machines/hosts.zig").placeLabel;

/// A sub-agent row's title: `claude-1 (claude)`, plus `on b via a` when
/// its sessions live on another machine than its server's daemon.
pub fn agentRowLabel(cfg: ?*const Config, buf: []u8, id: []const u8, app: []const u8, elsewhere: ?[]const u8) []const u8 {
    var place_buf: [256]u8 = undefined;
    if (elsewhere) |spec| {
        return std.fmt.bufPrint(buf, "{s} ({s}) on {s}", .{ id, app, placeLabel(cfg, &place_buf, spec) }) catch id;
    }
    return std.fmt.bufPrint(buf, "{s} ({s})", .{ id, app }) catch id;
}

/// The title a roster row shows, shared by the popover and the Overview.
pub fn rowTitle(cfg: ?*const Config, buf: []u8, a: *const Assistant, s: *const Session) []const u8 {
    if (s.agent) |i| {
        if (i < a.agents.items.len) {
            const ag = a.agents.items[i];
            return agentRowLabel(cfg, buf, ag.id, ag.app, s.host);
        }
    }
    if (s.kind == .web) return s.browser.title();
    return if (s.title.len > 0) s.title else s.name;
}

/// Fold remote daemon `host`'s `assistants` report into `roster`: add
/// new servers, refresh known ones, drop those `host` no longer reports
/// (busy ones wait for their worker). A server another host already
/// reported, i.e. the same derived instance route, stays that host's.
/// @return whether anything a surface shows changed.
pub fn mergeReport(allocator: std.mem.Allocator, roster: *std.ArrayList(Assistant), cfg: ?*const Config, host: []const u8, reports: []const mcp_registry.Report) bool {
    var changed = false;
    for (roster.items) |*a| {
        if (a.reached) |r| if (std.mem.eql(u8, r, host)) {
            a.seen = false;
        };
    }
    for (reports) |rep| {
        var key_buf: [512]u8 = undefined;
        const key = sshroute.watchSpec(&key_buf, host, rep.instance, "", .instance) catch continue;
        if (findIn(roster.items, key)) |a| {
            const mine = if (a.reached) |r| std.mem.eql(u8, r, host) else false;
            if (!mine) continue;
            a.seen = true;
            if (refreshRemote(allocator, a, cfg, host, rep)) changed = true;
            continue;
        }
        addRemote(allocator, roster, cfg, host, key, rep) catch continue;
        changed = true;
    }
    var i: usize = 0;
    while (i < roster.items.len) {
        const a = &roster.items[i];
        const mine = if (a.reached) |r| std.mem.eql(u8, r, host) else false;
        if (!mine or a.seen or a.busy) {
            i += 1;
            continue;
        }
        var gone = roster.swapRemove(i);
        gone.deinit(allocator);
        changed = true;
    }
    return changed;
}

fn findIn(items: []Assistant, host: []const u8) ?*Assistant {
    for (items) |*a| if (std.mem.eql(u8, a.host, host)) return a;
    return null;
}

/// `<name> on <place>`. The name is the server's label, except that an
/// unnamed instance (`tmp-<pid>`) started in a session a person named
/// reads by that session: a daemon that predates aliases still labels
/// it by its working directory. A server known only by its pid reads
/// `mcp <pid>`, exactly as a local one does.
fn remoteName(allocator: std.mem.Allocator, cfg: ?*const Config, host: []const u8, rep: mcp_registry.Report) ![]u8 {
    var place_buf: [256]u8 = undefined;
    var pid_buf: [24]u8 = undefined;
    const pid_text = std.fmt.bufPrint(&pid_buf, "{d}", .{rep.pid}) catch "";
    const place = placeLabel(cfg, &place_buf, host);
    const unnamed = std.mem.startsWith(u8, rep.instance, "tmp-");
    if (unnamed) if (rep.session) |s| {
        if (s.len > 0 and !sessname.isMinted(s)) return std.fmt.allocPrint(allocator, "{s} on {s}", .{ s, place });
    };
    if (rep.label.len == 0 or std.mem.eql(u8, rep.label, pid_text)) {
        return std.fmt.allocPrint(allocator, "mcp {d} on {s}", .{ rep.pid, place });
    }
    return std.fmt.allocPrint(allocator, "{s} on {s}", .{ rep.label, place });
}

fn modeOf(text: []const u8) mcp_registry.Mode {
    return std.meta.stringToEnum(mcp_registry.Mode, text) orelse .isolated;
}

fn refreshRemote(allocator: std.mem.Allocator, a: *Assistant, cfg: ?*const Config, host: []const u8, rep: mcp_registry.Report) bool {
    var changed = false;
    a.pid = rep.pid;
    a.mode = modeOf(rep.mode);
    if (a.setOrigin(allocator, rep.session, rep.session_socket)) changed = true;
    if (remoteName(allocator, cfg, host, rep)) |name| {
        if (std.mem.eql(u8, name, a.name)) allocator.free(name) else {
            allocator.free(a.name);
            a.name = name;
            changed = true;
        }
    } else |_| {}
    if (a.setAgents(allocator, rep.agents)) {
        a.rebuildRows(allocator);
        changed = true;
    }
    return changed;
}

fn addRemote(allocator: std.mem.Allocator, roster: *std.ArrayList(Assistant), cfg: ?*const Config, host: []const u8, key: []const u8, rep: mcp_registry.Report) !void {
    const name = try remoteName(allocator, cfg, host, rep);
    errdefer allocator.free(name);
    const detail = try allocator.dupe(u8, "");
    errdefer allocator.free(detail);
    const own_host = try allocator.dupe(u8, key);
    errdefer allocator.free(own_host);
    const reached = try allocator.dupe(u8, host);
    errdefer allocator.free(reached);
    const instance = try allocator.dupe(u8, rep.instance);
    errdefer allocator.free(instance);
    try roster.append(allocator, .{
        .pid = rep.pid,
        .mode = modeOf(rep.mode),
        .name = name,
        .detail = detail,
        .host = own_host,
        .reached = reached,
        .instance = instance,
    });
    const a = &roster.items[roster.items.len - 1];
    _ = a.setOrigin(allocator, rep.session, rep.session_socket);
    _ = a.setAgents(allocator, rep.agents);
    a.rebuildRows(allocator);
}

/// Session counts by kind across every live assistant.
pub const Counts = struct {
    web: usize = 0,
    app: usize = 0,
    terminal: usize = 0,

    pub fn total(self: Counts) usize {
        return self.web + self.app + self.terminal;
    }

    pub fn add(self: *Counts, kind: Kind) void {
        switch (kind) {
            .web => self.web += 1,
            .app => self.app += 1,
            .terminal => self.terminal += 1,
        }
    }

    fn of(kind: Kind, counts: Counts) usize {
        return switch (kind) {
            .web => counts.web,
            .app => counts.app,
            .terminal => counts.terminal,
        };
    }

    /// `1 browser, 2 terminals` with zero kinds omitted; empty when
    /// nothing is running.
    pub fn describe(self: Counts, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        var first = true;
        inline for (.{ Kind.web, Kind.app, Kind.terminal }) |kind| {
            const n = of(kind, self);
            if (n > 0) {
                if (!first) w.writeAll(", ") catch return w.buffered();
                first = false;
                w.print("{d} {s}", .{ n, kind.noun(n != 1) }) catch return w.buffered();
            }
        }
        return w.buffered();
    }
};

pub fn summarize(roster: []const Assistant) Counts {
    var counts: Counts = .{};
    for (roster) |a| for (a.sessions.items) |s| counts.add(s.kind);
    return counts;
}

/// The tab-bar chip text: `AI: 1 browser, 2 terminals`; an assistant
/// with no sessions yet still counts as present.
pub fn chipLabel(buf: []u8, live: usize, counts: Counts) []const u8 {
    if (live == 0) return "";
    var desc_buf: [96]u8 = undefined;
    const desc = counts.describe(&desc_buf);
    if (desc.len == 0) {
        return std.fmt.bufPrint(buf, "AI: {d} idle", .{live}) catch "AI";
    }
    return std.fmt.bufPrint(buf, "AI: {s}", .{desc}) catch "AI";
}

/// An instance's one header line name: its label, plus its pid when
/// another instance in `roster` carries the same label (two servers
/// started with one `--log` directory read alike otherwise).
pub fn headerName(buf: []u8, roster: []const Assistant, a: *const Assistant) []const u8 {
    for (roster) |*other| {
        if (other == a or !std.mem.eql(u8, other.label(), a.label())) continue;
        return std.fmt.bufPrint(buf, "{s} (pid {d})", .{ a.label(), a.pid }) catch a.label();
    }
    return a.label();
}

/// The collapsed line for the instances without sessions:
/// `2 idle, 1 unreachable`; empty when every instance is usable.
pub fn restSummary(buf: []u8, roster: []const Assistant) []const u8 {
    var idle: usize = 0;
    var unreachable_n: usize = 0;
    for (roster) |*a| {
        if (a.usable()) continue;
        if (a.reach == .failed) unreachable_n += 1 else idle += 1;
    }
    var w: std.Io.Writer = .fixed(buf);
    if (idle > 0) w.print("{d} idle", .{idle}) catch return w.buffered();
    if (unreachable_n > 0) w.print("{s}{d} unreachable", .{ if (idle > 0) ", " else "", unreachable_n }) catch return w.buffered();
    return w.buffered();
}

/// An instance's tooltip: everything its one header line leaves out.
pub fn instanceTip(cfg: ?*const Config, buf: []u8, a: *const Assistant) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var place_buf: [256]u8 = undefined;
    w.print("{s}\n{s} mode, pid {d}, on {s}", .{ a.label(), a.mode.text(), a.pid, placeLabel(cfg, &place_buf, a.reached orelse a.host) }) catch return w.buffered();
    if (a.detail.len > 0) w.print("\n{s}", .{a.detail}) catch return w.buffered();
    if (a.session) |session| w.print("\nstarted in session {s}", .{session}) catch return w.buffered();
    var why_buf: [224]u8 = undefined;
    if (!a.usable()) w.print("\n{s}", .{a.absence(&why_buf)}) catch return w.buffered();
    return w.buffered();
}

/// The tallest the popovers' scrolled list grows: about 60% of the window.
pub fn listCap(window_height: c_int) c_int {
    return if (window_height > 0) @divTrunc(window_height * 3, 5) else 480;
}

/// An action button's accessible name: its verb and the row it acts
/// on (`Watch claude-1 (claude)`), so a screen reader (and a rig) can
/// tell one row's Watch from the next.
pub fn accessibleName(buf: []u8, action: AttachAction, row: []const u8) [:0]const u8 {
    const text = std.mem.span(action.verb().text);
    if (row.len == 0) return std.fmt.bufPrintSentinel(buf, "{s}", .{text}, 0) catch "";
    return std.fmt.bufPrintSentinel(buf, "{s} {s}", .{ text, row }, 0) catch std.fmt.bufPrintSentinel(buf, "{s}", .{text}, 0) catch "";
}

/// Icon and tooltip for each attach intent, shared by the tab-bar
/// popover and "Computers and Sessions" so the two never disagree. The
/// icons are bundled: the buttons are icon-only, so a theme without
/// them would leave empty buttons.
pub const AttachVerb = struct { icon: [*:0]const u8, tip: [*:0]const u8, text: [*:0]const u8 };

/// The attach actions a session row offers, in display order: the one
/// list the tab-bar popover and "Computers and Sessions" both iterate.
pub const AttachAction = enum {
    watch,
    control,
    /// Open or move a browser watch next to the selected pane.
    beside,

    pub fn lease(self: AttachAction) muxtabs.Lease {
        return switch (self) {
            .watch, .beside => .read_only,
            .control => .control,
        };
    }

    /// Whether a row of `kind` offers it: only a browser watch has a placement of its own.
    pub fn appliesTo(self: AttachAction, kind: Kind) bool {
        return self != .beside or kind == .web;
    }

    pub fn verb(self: AttachAction) AttachVerb {
        return switch (self) {
            .watch, .control => attachVerb(self.lease()),
            .beside => .{
                .icon = "sketerm-split-left-right-symbolic",
                .text = "Show beside pane",
                .tip = "Open or move this browser next to the selected pane. Starts read-only for a new viewer; keeps your current mode when moving.",
            },
        };
    }
};

pub fn attachVerb(lease: muxtabs.Lease) AttachVerb {
    return switch (lease) {
        .read_only => .{
            .icon = "sketerm-watch-symbolic",
            .tip = "View without sending keyboard or mouse input; also gives up control if you were controlling this session",
            .text = "Watch",
        },
        .control, .default => .{
            .icon = "sketerm-control-symbolic",
            .tip = "Use your keyboard and mouse in this session, for example to sign in",
            .text = "Take control",
        },
    };
}

/// A badge-popover session row's identity: while it holds, a roster
/// change updates the row's widgets in place instead of replacing them.
/// The kind is part of it because the row's action buttons follow it.
pub const RowKey = struct {
    session: []const u8,
    attach_host: []const u8,
    kind: Kind,

    pub fn same(x: RowKey, y: RowKey) bool {
        return x.kind == y.kind and std.mem.eql(u8, x.session, y.session) and std.mem.eql(u8, x.attach_host, y.attach_host);
    }
};

/// A badge-popover section's identity: its assistant's `Assistant.host`.
pub const SectionKey = struct {
    host: []const u8,

    pub fn same(x: SectionKey, y: SectionKey) bool {
        return std.mem.eql(u8, x.host, y.host);
    }
};

/// Pair each wanted identity with a shown entry that has it, claiming
/// each shown entry at most once (a duplicate wanted identity gets a new one).
/// @param kept receives, per wanted entry, the shown index it keeps, or null for a new entry.
/// @param claimed receives, per shown entry, whether it is kept; an unclaimed one is gone.
pub fn matchIdentities(comptime K: type, shown: []const K, wanted: []const K, kept: []?usize, claimed: []bool) void {
    @memset(claimed, false);
    for (wanted, kept) |want, *slot| {
        slot.* = null;
        for (shown, 0..) |have, i| {
            if (claimed[i] or !K.same(have, want)) continue;
            claimed[i] = true;
            slot.* = i;
            break;
        }
    }
}

/// `matchIdentities` in scratch memory, for one container's sync.
fn Match(comptime K: type) type {
    return struct {
        kept: []?usize,
        claimed: []bool,

        fn init(allocator: std.mem.Allocator, shown: []const K, wanted: []const K) !@This() {
            const kept = try allocator.alloc(?usize, wanted.len);
            errdefer allocator.free(kept);
            const claimed = try allocator.alloc(bool, shown.len);
            matchIdentities(K, shown, wanted, kept, claimed);
            return .{ .kept = kept, .claimed = claimed };
        }

        fn deinit(self: @This(), allocator: std.mem.Allocator) void {
            allocator.free(self.kept);
            allocator.free(self.claimed);
        }
    };
}

/// A remote daemon whose `assistants` report this window reads.
const ReportHost = struct {
    spec: []u8,
    seen: bool = true,
    next_ms: i64 = 0,
    /// The `Terminal.hostList` reply number last read.
    list_seq: u32 = 0,
};

/// Window-level registry watcher plus the tab-bar chip it drives.
pub const Watcher = struct {
    win: *Window,
    allocator: std.mem.Allocator,
    roster: std.ArrayList(Assistant) = .empty,
    hosts: std.ArrayList(ReportHost) = .empty,
    monitor: ?*c.GFileMonitor = null,
    tick_id: c.guint = 0,
    rescan_id: c.guint = 0,
    pending_ops: usize = 0,
    dead: bool = false,
    chip: *c.GtkWidget,
    /// See `placeChip`.
    in_header: bool = false,
    chip_label: *c.GtkWidget,
    popover: *c.GtkWidget,
    /// The assistant (by `Assistant.host`) a pane chip asked for;
    /// ordered first in the popover.
    preferred_buf: [512]u8 = undefined,
    preferred_len: usize = 0,
    /// The part of the overview of computers that lists the assistants, while
    /// that window shows it (`embed`).
    embedded: ?*c.GtkWidget = null,
    /// What that window wants to hear.
    host: Host = undefined,
    /// The window's widgets are being disposed (`sever`, or the chip's
    /// own destroy): no label, popover, tooltip or tab may be touched
    /// again. `Window.deinit` (and so `stop`) runs on a LATER idle than
    /// the widget destroy chain, which is why this is a flag and not an
    /// ordering rule.
    widgets_dead: bool = false,

    /// Create the chip at the end of the window's tab bar and start
    /// watching. Null when the registry directory cannot exist or the
    /// chip cannot be built; the window then simply has no ambient
    /// assistant surface.
    pub fn start(win: *Window) ?*Watcher {
        const allocator = win.allocator;
        const self = allocator.create(Watcher) catch return null;
        const chip = c.gtk_button_new() orelse {
            allocator.destroy(self);
            return null;
        };
        const chip_label = c.gtk_label_new("").?;
        c.gtk_button_set_child(@ptrCast(chip), chip_label);
        c.gtk_widget_add_css_class(chip, "opaque");
        c.gtk_widget_add_css_class(chip, "sketerm-assistant-chip");
        c.gtk_widget_set_valign(chip, c.GTK_ALIGN_CENTER);
        c.gtk_widget_set_can_focus(chip, 0);
        c.gtk_widget_set_visible(chip, 0);
        const popover = c.gtk_popover_new() orelse {
            _ = c.g_object_ref_sink(chip);
            c.g_object_unref(chip);
            allocator.destroy(self);
            return null;
        };
        c.gtk_widget_set_parent(popover, chip);
        c.gtk_popover_set_position(@ptrCast(popover), c.GTK_POS_BOTTOM);
        self.* = .{
            .win = win,
            .allocator = allocator,
            .chip = chip,
            .chip_label = chip_label,
            .popover = popover,
        };
        // The popover is a child of the chip and must be unparented in
        // the chip's dispose; a tiny context owned by that connection
        // (GDestroyNotify) does it whether the window or a theme swap
        // destroys the strip, without needing the watcher alive.
        const unparent = allocator.create(UnparentCtx) catch {
            c.gtk_widget_unparent(popover);
            _ = c.g_object_ref_sink(chip);
            c.g_object_unref(chip);
            allocator.destroy(self);
            return null;
        };
        unparent.* = .{ .allocator = allocator, .popover = popover, .watcher = self };
        _ = c.g_signal_connect_data(chip, "destroy", @ptrCast(&onChipDestroy), @ptrCast(unparent), @ptrCast(cast.destroyCtx(UnparentCtx)), c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(chip, "clicked", @ptrCast(&onChipClicked), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        win.tabbar.appendEnd(chip);
        // Our own reference: `stop` runs from the deferred window free,
        // after the tab bar has disposed the chip, and the disconnect
        // there must target a live GObject, never a finalized one.
        _ = c.g_object_ref(@ptrCast(chip));
        self.placeChip();
        self.arm();
        self.tick_id = c.g_timeout_add(tickMs(), @ptrCast(&onTick), @ptrCast(self));
        self.rescan();
        return self;
    }

    /// The chip stands at the end of the tab row, and in the header while
    /// the window shows no row. A popup window has neither.
    pub fn placeChip(self: *Watcher) void {
        if (self.widgets_dead) return;
        const header = c.gtk_widget_get_visible(self.win.tab_bar) == 0 and !self.win.popup_window;
        if (header == self.in_header) return;
        self.in_header = header;
        c.gtk_popover_popdown(@ptrCast(self.popover));
        // `chip` stays alive between the two: the watcher has a reference.
        if (header) {
            self.win.tabbar.removeEnd(self.chip);
            c.adw_header_bar_pack_end(@ptrCast(self.win.header_bar), self.chip);
        } else {
            c.adw_header_bar_remove(@ptrCast(self.win.header_bar), self.chip);
            self.win.tabbar.appendEnd(self.chip);
        }
    }

    /// Stop every source that walks the window's widgets: called from
    /// `Window.beginDestroy`, since the struct lives on until the deferred
    /// window free while GTK disposes those widgets. The chip's own
    /// destroy cannot raise `widgets_dead` in time: our reference keeps
    /// the chip undisposed until `stop`.
    pub fn sever(self: *Watcher) void {
        self.widgets_dead = true;
        self.embedded = null;
        if (self.tick_id != 0) {
            _ = c.g_source_remove(self.tick_id);
            self.tick_id = 0;
        }
        if (self.rescan_id != 0) {
            _ = c.g_source_remove(self.rescan_id);
            self.rescan_id = 0;
        }
        self.disarm();
    }

    /// Stop watching. Widgets are left to the window's own teardown;
    /// the struct is freed once no worker can still report into it.
    pub fn stop(self: *Watcher) void {
        self.dead = true;
        self.sever();
        _ = c.g_signal_handlers_disconnect_matched(@ptrCast(self.chip), @intCast(c.G_SIGNAL_MATCH_DATA), 0, 0, null, null, @ptrCast(self));
        c.g_object_unref(@ptrCast(self.chip));
        self.freeRoster();
        if (self.pending_ops == 0) self.allocator.destroy(self);
    }

    fn freeRoster(self: *Watcher) void {
        for (self.roster.items) |*a| a.deinit(self.allocator);
        self.roster.deinit(self.allocator);
        self.roster = .empty;
        for (self.hosts.items) |h| self.allocator.free(h.spec);
        self.hosts.deinit(self.allocator);
        self.hosts = .empty;
    }

    fn opDone(self: *Watcher) bool {
        self.pending_ops -= 1;
        if (self.dead and self.pending_ops == 0) {
            self.allocator.destroy(self);
            return false;
        }
        return true;
    }

    fn arm(self: *Watcher) void {
        const dir = mcp_registry.ensureDir() catch return;
        var z: [4096:0]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&z, "{s}", .{dir}, 0) catch return;
        const file = c.g_file_new_for_path(path.ptr) orelse return;
        defer c.g_object_unref(@ptrCast(file));
        const mon = c.g_file_monitor_directory(file, c.G_FILE_MONITOR_NONE, null, null) orelse return;
        self.monitor = mon;
        _ = c.g_signal_connect_data(@ptrCast(mon), "changed", @ptrCast(&onDirChanged), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
    }

    fn disarm(self: *Watcher) void {
        const mon = self.monitor orelse return;
        _ = c.g_signal_handlers_disconnect_matched(@ptrCast(mon), @intCast(c.G_SIGNAL_MATCH_DATA), 0, 0, null, null, @ptrCast(self));
        _ = c.g_file_monitor_cancel(mon);
        c.g_object_unref(@ptrCast(mon));
        self.monitor = null;
    }

    fn findByPid(self: *Watcher, pid: c.pid_t) ?*Assistant {
        for (self.roster.items) |*a| if (a.reached == null and a.pid == pid) return a;
        return null;
    }

    pub fn findByHost(self: *Watcher, host: []const u8) ?*Assistant {
        return findIn(self.roster.items, host);
    }

    /// The roster row an attachment at `host` of `session` is, if any:
    /// the assistant's own daemon or an agent's session elsewhere.
    pub fn findRow(self: *Watcher, host: []const u8, session: []const u8) ?struct { a: *Assistant, s: *Session } {
        for (self.roster.items) |*a| {
            for (a.sessions.items) |*s| {
                if (std.mem.eql(u8, s.name, session) and std.mem.eql(u8, s.attachHost(a), host)) return .{ .a = a, .s = s };
            }
        }
        return null;
    }

    fn surfaceOpen(self: *Watcher) bool {
        return !self.widgets_dead and (self.embedded != null or c.gtk_widget_get_visible(self.popover) != 0);
    }

    pub const Host = struct {
        /// Something chosen in the embedded part is on screen.
        opened: *const fn () void,
        /// Its rows are new ones, or say something else: `search` them again.
        changed: *const fn () void,
    };

    /// Keep `box` filled with every instance that has sessions, the way the
    /// popover shows them, until `unembed`; hidden while there is none.
    pub fn embed(self: *Watcher, box: *c.GtkWidget, host: Host) void {
        if (self.dead or self.widgets_dead) return;
        self.embedded = box;
        self.host = host;
        self.syncSections(box);
        for (self.roster.items) |*a| if (a.reached != null) self.startFetch(a);
    }

    /// `box` is about to go.
    pub fn unembed(self: *Watcher, box: *c.GtkWidget) void {
        if (self.embedded == box) self.embedded = null;
    }

    /// What was asked for is on screen: the surface it was asked in goes.
    fn opened(self: *Watcher) void {
        c.gtk_popover_popdown(@ptrCast(self.popover));
        if (self.embedded != null) self.host.opened();
    }

    /// Show of the embedded part what a search finds. `look` is a function
    /// of `ctx`, the texts that can be read on a row and all that is known of
    /// its session: null hides the row, else why it is there ("" = that can
    /// be read on it).
    /// @return how many rows are left.
    pub fn search(self: *Watcher, ctx: anytype, comptime look: fn (@TypeOf(ctx), []const []const u8, []const Fact) ?[]const u8) usize {
        const box = self.embedded orelse return 0;
        const cfg = &self.win.config;
        var total: usize = 0;
        var child = c.gtk_widget_get_first_child(box);
        while (child) |w| : (child = c.gtk_widget_get_next_sibling(w)) {
            const section = cast.userData(SectionView, c.g_object_get_data(@ptrCast(w), SECTION_VIEW_KEY) orelse continue);
            const a = self.findByHost(section.key) orelse continue;
            var who_buf: [320]u8 = undefined;
            const who = headerName(&who_buf, self.roster.items, a);
            var left: usize = 0;
            var index: c_int = 0;
            while (c.gtk_list_box_get_row_at_index(@ptrCast(section.list), index)) |row| : (index += 1) {
                const view = rowView(@ptrCast(row)) orelse continue;
                const s = a.sessionOf(view.key() orelse continue) orelse continue;
                var title_buf: [320]u8 = undefined;
                var place_buf: [256]u8 = undefined;
                const title = rowTitle(cfg, &title_buf, a, s);
                const site = if (s.kind == .web) s.browser.subtitle() else "";
                const info: mux_cli.SessionInfo = a.listed(s) orelse .{ .name = s.name };
                const why = look(ctx, &.{
                    if (isCut(view.title)) "" else title,
                    if (view.sub) |label| (if (isCut(label)) "" else site) else "",
                    who,
                    s.kind.noun(false),
                }, &.{
                    .{ .what = "Title", .text = title },
                    .{ .what = "Page", .text = site },
                    .{ .what = "Title bar", .text = s.title },
                    .{ .what = "Session", .text = s.name },
                    .{ .what = "Command", .text = info.command },
                    .{ .what = "Program", .text = info.program },
                    .{ .what = "Folder", .text = info.cwd },
                    .{ .what = "Computer", .text = placeLabel(cfg, &place_buf, s.attachHost(a)) },
                });
                c.gtk_widget_set_visible(view.row, @intFromBool(why != null));
                view.tellFound(why orelse "");
                left += @intFromBool(why != null);
            }
            c.gtk_widget_set_visible(section.box, @intFromBool(left > 0));
            total += left;
        }
        c.gtk_widget_set_visible(box, @intFromBool(total > 0));
        return total;
    }

    /// Do with the first row that `search` left what a click on it does.
    pub fn openFirst(self: *Watcher) void {
        var child = c.gtk_widget_get_first_child(self.embedded orelse return);
        while (child) |w| : (child = c.gtk_widget_get_next_sibling(w)) {
            const section = cast.userData(SectionView, c.g_object_get_data(@ptrCast(w), SECTION_VIEW_KEY) orelse continue);
            var index: c_int = 0;
            while (c.gtk_list_box_get_row_at_index(@ptrCast(section.list), index)) |row| : (index += 1) {
                if (c.gtk_widget_get_visible(@ptrCast(row)) == 0) continue;
                return onSessionRowActivated(@ptrCast(section.list), row, null);
            }
        }
    }

    /// Re-list the registry: add newcomers, drop the departed, refresh
    /// the remote hosts' reports, then poll every idle daemon whose
    /// sessions a surface needs.
    fn rescan(self: *Watcher) void {
        if (self.dead) return;
        // Past `beginDestroy` GTK is disposing the window's widgets, and a
        // rescan walks them (`refreshTabGlances`): `sever` must have
        // stopped every source that leads here.
        if (self.win.destroying and c.getenv("SKETERM_VERIFY_WINDOW_TEARDOWN") != null) {
            std.debug.print("sketerm: assistants watcher rescanned a destroying window\n", .{});
            c.abort();
        }
        var changed = false;
        if (mcp_registry.list(self.allocator, true)) |entries| {
            defer mcp_registry.freeEntries(self.allocator, entries);
            if (self.applyRegistry(entries)) changed = true;
        } else |_| {}
        self.pollHosts();
        const open_now = self.surfaceOpen();
        for (self.roster.items) |*a| {
            if (a.reached == null or open_now) {
                self.startFetch(a);
            } else if ((a.listing != null or a.engine != null) and !a.busy) {
                // Nothing shows its daemon's sessions any more: fall back
                // to what the report publishes rather than keep a stale view.
                if (a.listing) |*l| l.deinit();
                a.listing = null;
                a.listing_fp = 0;
                a.engine = null;
                a.rebuildRows(self.allocator);
                changed = true;
            }
        }
        // Every tick, changed or not: a pane opened since the last one
        // needs its tally, and an unchanged one costs no widget work.
        if (changed) self.refreshChip() else self.refreshGlances();
    }

    fn applyRegistry(self: *Watcher, entries: []const mcp_registry.Entry) bool {
        var changed = false;
        for (self.roster.items) |*a| {
            if (a.reached == null) a.seen = false;
        }
        for (entries) |entry| {
            if (self.findByPid(entry.pid)) |a| {
                a.seen = true;
                if (a.setOrigin(self.allocator, entry.session, entry.session_socket)) changed = true;
                if (a.setAgents(self.allocator, entry.agents)) {
                    a.rebuildRows(self.allocator);
                    changed = true;
                }
                continue;
            }
            if (self.addAssistant(entry)) changed = true;
        }
        var i: usize = 0;
        while (i < self.roster.items.len) {
            const a = &self.roster.items[i];
            if (a.reached != null or a.seen or a.busy) {
                i += 1;
                continue;
            }
            var gone = self.roster.swapRemove(i);
            gone.deinit(self.allocator);
            changed = true;
        }
        return changed;
    }

    fn addAssistant(self: *Watcher, entry: mcp_registry.Entry) bool {
        self.addAssistantOrError(entry) catch return false;
        return true;
    }

    fn addAssistantOrError(self: *Watcher, entry: mcp_registry.Entry) !void {
        const allocator = self.allocator;
        var name_buf: [48]u8 = undefined;
        const shown = entry.displayName();
        const name_src = if (shown.len > 0) shown else std.fmt.bufPrint(&name_buf, "mcp {d}", .{entry.pid}) catch "mcp";
        const name = try allocator.dupe(u8, name_src);
        errdefer allocator.free(name);
        const detail_src = if (entry.log_dir.len > 0) entry.log_dir else entry.profile;
        const detail = try allocator.dupe(u8, detail_src);
        errdefer allocator.free(detail);
        const host = try std.fmt.allocPrint(allocator, "sock:{s}", .{entry.mux_socket});
        errdefer allocator.free(host);
        try self.roster.append(allocator, .{
            .pid = entry.pid,
            .mode = entry.mode,
            .name = name,
            .detail = detail,
            .host = host,
        });
        const a = &self.roster.items[self.roster.items.len - 1];
        _ = a.setOrigin(allocator, entry.session, entry.session_socket);
        _ = a.setAgents(allocator, entry.agents);
        a.rebuildRows(allocator);
    }

    // ── remote reports ──────────────────────────────────────────

    fn findHost(self: *Watcher, spec: []const u8) ?*ReportHost {
        for (self.hosts.items) |*h| if (std.mem.eql(u8, h.spec, spec)) return h;
        return null;
    }

    fn noteHost(self: *Watcher, spec: ?[]const u8) void {
        if (!reportsRemote(spec)) return;
        if (self.findHost(spec.?)) |h| {
            h.seen = true;
            return;
        }
        const owned = self.allocator.dupe(u8, spec.?) catch return;
        self.hosts.append(self.allocator, .{ .spec = owned }) catch self.allocator.free(owned);
    }

    /// Track every remote daemon a pane or app session talks to, drop
    /// the hosts (and their assistants) the window left, and poll the
    /// due ones over a session connection that host already carries.
    fn pollHosts(self: *Watcher) void {
        for (self.hosts.items) |*h| h.seen = false;
        for (self.win.panes.items) |pane| {
            const remote = pane.terminal.remote orelse continue;
            self.noteHost(remote.host);
        }
        for (self.win.app_sessions.items) |as| {
            const remote = as.terminal.remote orelse continue;
            self.noteHost(remote.host);
        }
        var i: usize = 0;
        while (i < self.hosts.items.len) {
            const h = &self.hosts.items[i];
            if (h.seen) {
                i += 1;
                continue;
            }
            _ = mergeReport(self.allocator, &self.roster, &self.win.config, h.spec, &.{});
            self.allocator.free(h.spec);
            _ = self.hosts.swapRemove(i);
        }
        const now = clock.nowMs();
        for (self.hosts.items) |*h| {
            const term = self.hostTerminal(h.spec) orelse continue;
            if (term.hostList(h.list_seq)) |reply| {
                h.list_seq = reply.seq;
                self.applyListReply(h.spec, reply.payload);
            }
            if (now < h.next_ms) continue;
            if (!term.remote.?.conn.caps.assistants) {
                // An older daemon says nothing about assistants: none known.
                h.next_ms = now + HOST_UNSUPPORTED_MS;
                if (mergeReport(self.allocator, &self.roster, &self.win.config, h.spec, &.{})) self.refreshChip();
                continue;
            }
            if (term.requestHostList()) h.next_ms = now + hostPollMs();
        }
    }

    /// A live session connection to `spec`, which its pane or app session
    /// already holds: the report rides it instead of a dial of its own.
    fn hostTerminal(self: *Watcher, spec: []const u8) ?*Terminal {
        for (self.win.panes.items) |pane| {
            if (liveOn(pane.terminal, spec)) return pane.terminal;
        }
        for (self.win.app_sessions.items) |as| {
            if (liveOn(as.terminal, spec)) return as.terminal;
        }
        return null;
    }

    fn liveOn(term: *Terminal, spec: []const u8) bool {
        const remote = term.remote orelse return false;
        const host = remote.host orelse return false;
        return remote.canSend() and std.mem.eql(u8, host, spec);
    }

    fn applyListReply(self: *Watcher, spec: []const u8, payload: []const u8) void {
        const parsed = std.json.parseFromSlice(ReportListing, self.allocator, payload, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch return;
        defer parsed.deinit();
        self.applyHostReport(spec, parsed.value.assistants);
    }

    /// What `host` said of its assistants. A host the window does not track
    /// is ignored.
    fn applyHostReport(self: *Watcher, host: ?[]const u8, reports: []const mcp_registry.Report) void {
        if (self.dead) return;
        const spec = host orelse return;
        const h = self.findHost(spec) orelse return;
        h.next_ms = clock.nowMs() + hostPollMs();
        if (mergeReport(self.allocator, &self.roster, &self.win.config, spec, reports)) self.refreshChip();
    }

    // ── surfaces ────────────────────────────────────────────────

    /// Paint the chip from the roster. Hidden while nothing is live.
    fn refreshChip(self: *Watcher) void {
        if (self.dead or self.widgets_dead) return;
        self.refreshGlances();
        if (self.embedded) |box| self.syncSections(box);
        var buf: [128:0]u8 = undefined;
        const text = chipLabel(buf[0 .. buf.len - 1], self.roster.items.len, summarize(self.roster.items));
        if (text.len == 0) {
            c.gtk_widget_set_visible(self.chip, 0);
            if (c.gtk_widget_get_visible(self.popover) != 0) c.gtk_popover_popdown(@ptrCast(self.popover));
            return;
        }
        buf[text.len] = 0;
        c.gtk_label_set_text(@ptrCast(self.chip_label), buf[0..text.len :0].ptr);
        var tip: [1024:0]u8 = undefined;
        var w: std.Io.Writer = .fixed(tip[0 .. tip.len - 1]);
        for (self.roster.items) |a| {
            var counts: Counts = .{};
            for (a.sessions.items) |s| counts.add(s.kind);
            var desc_buf: [96]u8 = undefined;
            const desc = counts.describe(&desc_buf);
            w.print("{s}: {s}{s}\n", .{ a.label(), if (desc.len > 0) desc else "idle", if (a.reach == .failed) " (unreachable)" else "" }) catch break;
        }
        const n = w.buffered().len;
        tip[n] = 0;
        c.gtk_widget_set_tooltip_text(self.chip, tip[0..n :0].ptr);
        c.gtk_widget_set_visible(self.chip, 1);
        if (c.gtk_widget_get_visible(self.popover) != 0) self.syncPopover();
    }

    // ── agent glance (pane chips, tab badges) ──────────────────

    /// Hand every pane its session's agent tally and every tab the sum
    /// over its panes; only a changed tally or badge touches a widget.
    fn refreshGlances(self: *Watcher) void {
        if (self.dead or self.widgets_dead) return;
        var sock_buf: [640]u8 = undefined;
        const default_socket = defaultSocket(&sock_buf);
        for (self.win.panes.items) |pane| pane.setAgentTally(self.tallyFor(pane, default_socket));
        self.refreshTabGlances();
    }

    fn refreshTabGlances(self: *Watcher) void {
        var leaves: std.ArrayList(*Pane) = .empty;
        defer leaves.deinit(self.allocator);
        const n = c.adw_tab_view_get_n_pages(self.win.tab_view);
        var i: c_int = 0;
        while (i < n) : (i += 1) {
            const page = c.adw_tab_view_get_nth_page(self.win.tab_view, i) orelse continue;
            const tree = Window.tabTreeOf(page) orelse continue;
            leaves.clearRetainingCapacity();
            tree.appendLeaves(self.allocator, &leaves) catch continue;
            var total: glance.Tally = .{};
            for (leaves.items, 0..) |pane, k| {
                // Two panes viewing one session show its agents once.
                if (viewsSameSession(leaves.items[0..k], pane)) continue;
                total.merge(pane.agent_tally);
            }
            if (agentbadge.setPageGlance(page, .of(total))) {
                self.win.tabbar.refreshAgents(page);
                if (self.win.tab_sidebar) |sb| sb.refreshAgents(page);
            }
        }
    }

    /// The agents of every server running in `pane`'s session.
    fn tallyFor(self: *Watcher, pane: *Pane, default_socket: []const u8) glance.Tally {
        const at = paneSession(pane) orelse return .{};
        var tally: glance.Tally = .{};
        for (self.roster.items) |*a| {
            if (!glance.runsIn(a.origin(), at, default_socket)) continue;
            for (a.agents.items) |ag| tally.add(ag.attention);
        }
        return tally;
    }

    /// Fill a pane's agents popover: each server running in its session
    /// as one header line, its agents as session rows, and the way to
    /// the whole roster.
    fn buildPaneAgents(self: *Watcher, pane: *Pane, popover: *c.GtkWidget) void {
        if (self.dead or self.widgets_dead) return;
        const pop: *c.GtkPopover = @ptrCast(popover);
        c.gtk_popover_set_child(pop, null);
        const root = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4).?;
        setMargins(root, 6);
        const head = c.gtk_label_new("Agents of this pane").?;
        c.gtk_label_set_xalign(@ptrCast(head), 0);
        c.gtk_widget_add_css_class(head, "heading");
        c.gtk_box_append(@ptrCast(root), head);
        const content = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2).?;
        var sock_buf: [640]u8 = undefined;
        const default_socket = defaultSocket(&sock_buf);
        var rows: usize = 0;
        var first_key: []const u8 = "";
        if (paneSession(pane)) |at| {
            for (self.roster.items) |*a| {
                if (!glance.runsIn(a.origin(), at, default_socket)) continue;
                if (first_key.len == 0) first_key = a.host;
                self.updateHeader(newHeader(content), a);
                const list = newSessionList("navigation-sidebar");
                for (a.agents.items, 0..) |*ag, i| {
                    self.appendAgentRow(list, a, ag, @intCast(i));
                    rows += 1;
                }
                c.gtk_box_append(@ptrCast(content), list);
            }
        }
        if (rows == 0) {
            const none = c.gtk_label_new("No agents are running in this session.").?;
            c.gtk_label_set_xalign(@ptrCast(none), 0);
            c.gtk_widget_add_css_class(none, "dim-label");
            c.gtk_box_append(@ptrCast(content), none);
        }
        const sw = self.scroller(content);
        c.gtk_box_append(@ptrCast(root), sw);
        c.gtk_box_append(@ptrCast(root), c.gtk_separator_new(c.GTK_ORIENTATION_HORIZONTAL).?);
        const foot = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8).?;
        const all = c.gtk_button_new_with_label("All assistants and agents").?;
        c.gtk_widget_add_css_class(all, "flat");
        c.gtk_widget_set_hexpand(all, 1);
        c.gtk_widget_set_halign(all, c.GTK_ALIGN_START);
        if (RosterCtx.create(self.allocator, self, popover, first_key)) |ctx| {
            _ = c.g_signal_connect_data(all, "clicked", @ptrCast(&onRosterClicked), @ptrCast(ctx), @ptrCast(cast.destroyCtx(RosterCtx)), c.G_CONNECT_DEFAULT);
        }
        c.gtk_box_append(@ptrCast(foot), all);
        const note = c.gtk_label_new("Watching never sends input").?;
        c.gtk_widget_set_valign(note, c.GTK_ALIGN_CENTER);
        c.gtk_widget_add_css_class(note, "dim-label");
        c.gtk_widget_add_css_class(note, "caption");
        c.gtk_box_append(@ptrCast(foot), note);
        c.gtk_box_append(@ptrCast(root), foot);
        c.gtk_popover_set_child(pop, root);
        fitScroller(sw);
    }

    /// One agent as a session row: its state glyph, `id on place`, its
    /// attention as the chip's own pill (palette colours, so it reads on
    /// any theme), and the actions of its first session (its app;
    /// opencode's server is the second).
    fn appendAgentRow(self: *Watcher, list: *c.GtkWidget, a: *Assistant, ag: *const Agent, index: u16) void {
        const glyph = agentbadge.newGlyph(ag.attention, .theme);
        c.gtk_widget_set_size_request(glyph, 16, 16);
        var place_buf: [256]u8 = undefined;
        var title_buf: [400]u8 = undefined;
        const title = std.fmt.bufPrint(&title_buf, "{s} on {s}", .{ ag.id, placeLabel(&self.win.config, &place_buf, ag.watch) }) catch ag.id;
        var status_buf: [64:0]u8 = undefined;
        const status = statusText(&status_buf, ag.attention);
        var first: ?*Session = null;
        for (a.sessions.items) |*s| {
            if (s.agent != index) continue;
            first = s;
            break;
        }
        self.appendSessionRow(list, glyph, title, .{ .pill = .{ .text = status, .attention = ag.attention } }, null, a, first);
    }

    fn preferred(self: *const Watcher) []const u8 {
        return self.preferred_buf[0..self.preferred_len];
    }

    /// Open the popover, ordering the assistant whose host is
    /// `preferred` first. Falls back to "Computers and Sessions" when the
    /// tab bar (and so the chip) is hidden.
    pub fn open(self: *Watcher, preferred_host: []const u8) void {
        if (self.dead or self.widgets_dead) return;
        const n = @min(preferred_host.len, self.preferred_buf.len);
        @memcpy(self.preferred_buf[0..n], preferred_host[0..n]);
        self.preferred_len = n;
        if (c.gtk_widget_get_mapped(self.chip) == 0) {
            @import("machineswin.zig").open(self.win);
            return;
        }
        self.syncPopover();
        c.gtk_popover_popup(@ptrCast(self.popover));
        // Remote instances are listed only while this is open: start now
        // rather than on the next tick.
        for (self.roster.items) |*a| if (a.reached != null) self.startFetch(a);
    }

    /// Bring the badge popover in line with the roster: usable instances
    /// first (the preferred one at the top), each a header line over its
    /// session rows; the rest as one collapsed line at the bottom; all
    /// inside the capped scroller. A section or row whose identity holds
    /// keeps its widgets, so a roster change landing on an open popover
    /// cannot swallow a click on one of its buttons.
    fn syncPopover(self: *Watcher) void {
        const view = self.popoverView() orelse return;
        self.syncSections(view.sections);
        var sum_buf: [64]u8 = undefined;
        var sum_z: [64:0]u8 = undefined;
        const summary = restSummary(&sum_buf, self.roster.items);
        c.gtk_widget_set_visible(view.rest, @intFromBool(summary.len > 0));
        if (summary.len > 0) {
            c.gtk_expander_set_label(@ptrCast(view.rest), strz.copyZ(&sum_z, summary));
            c.gtk_expander_set_child(@ptrCast(view.rest), self.restList());
        }
        c.gtk_widget_set_visible(view.none, @intFromBool(self.roster.items.len == 0));
        c.gtk_widget_set_visible(view.help, @intFromBool(summarize(self.roster.items).web != 0));
        c.gtk_scrolled_window_set_max_content_height(@ptrCast(view.sw), listCap(c.gtk_widget_get_height(self.win.app_window)));
        fitScroller(view.sw);
    }

    /// The scrolled area both popovers list into: natural size up to
    /// `listCap` of the window's height, so a long roster scrolls
    /// instead of running off screen.
    fn scroller(self: *Watcher, child: *c.GtkWidget) *c.GtkWidget {
        const sw = c.gtk_scrolled_window_new().?;
        c.gtk_scrolled_window_set_policy(@ptrCast(sw), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
        c.gtk_scrolled_window_set_propagate_natural_height(@ptrCast(sw), 1);
        c.gtk_scrolled_window_set_propagate_natural_width(@ptrCast(sw), 1);
        c.gtk_scrolled_window_set_max_content_height(@ptrCast(sw), listCap(c.gtk_widget_get_height(self.win.app_window)));
        c.gtk_scrolled_window_set_child(@ptrCast(sw), child);
        return sw;
    }

    /// The badge popover's skeleton, built on first use and kept: only
    /// `syncPopover` changes what is inside it.
    fn popoverView(self: *Watcher) ?*PopoverView {
        const pop: *c.GtkPopover = @ptrCast(self.popover);
        if (c.gtk_popover_get_child(pop)) |root| {
            if (c.g_object_get_data(@ptrCast(root), POPOVER_VIEW_KEY)) |data| return cast.userData(PopoverView, data);
        }
        const view = self.allocator.create(PopoverView) catch return null;
        const root = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 8).?;
        setMargins(root, 6);
        const content = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 10).?;
        const sections = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 10).?;
        c.gtk_box_append(@ptrCast(content), sections);
        const rest = c.gtk_expander_new("").?;
        c.gtk_widget_add_css_class(rest, "dim-label");
        c.gtk_box_append(@ptrCast(content), rest);
        const none = c.gtk_label_new("No assistant is running.").?;
        c.gtk_widget_add_css_class(none, "dim-label");
        c.gtk_box_append(@ptrCast(content), none);
        const sw = self.scroller(content);
        c.gtk_box_append(@ptrCast(root), sw);
        // Expanding the rest grows the list without a sync.
        _ = c.g_signal_connect_data(rest, "notify::expanded", @ptrCast(&onRestExpanded), @ptrCast(sw), null, c.G_CONNECT_DEFAULT);
        const help = c.gtk_label_new("Watch is read-only. Take control to type or sign in.\nFor side by side, select a destination pane first.").?;
        c.gtk_label_set_xalign(@ptrCast(help), 0);
        c.gtk_label_set_wrap(@ptrCast(help), 1);
        c.gtk_label_set_max_width_chars(@ptrCast(help), 44);
        c.gtk_widget_add_css_class(help, "dim-label");
        c.gtk_widget_add_css_class(help, "caption");
        c.gtk_box_append(@ptrCast(root), help);
        view.* = .{ .allocator = self.allocator, .sw = sw, .sections = sections, .rest = rest, .none = none, .help = help };
        c.g_object_set_data_full(@ptrCast(root), POPOVER_VIEW_KEY, @ptrCast(view), cast.destroyCtx(PopoverView));
        c.gtk_popover_set_child(pop, root);
        return view;
    }

    /// One section per usable instance, the preferred one first, keeping
    /// every shown section whose instance is still usable. Out of memory
    /// leaves the popover as it was.
    fn syncSections(self: *Watcher, box: *c.GtkWidget) void {
        const allocator = self.allocator;
        var wanted: std.ArrayList(*Assistant) = .empty;
        defer wanted.deinit(allocator);
        var wanted_keys: std.ArrayList(SectionKey) = .empty;
        defer wanted_keys.deinit(allocator);
        var shown: std.ArrayList(*SectionView) = .empty;
        defer shown.deinit(allocator);
        var shown_keys: std.ArrayList(SectionKey) = .empty;
        defer shown_keys.deinit(allocator);
        const first = self.findByHost(self.preferred());
        if (first) |a| if (a.usable()) wanted.append(allocator, a) catch return;
        for (self.roster.items) |*a| {
            if (first == a or !a.usable()) continue;
            wanted.append(allocator, a) catch return;
        }
        for (wanted.items) |a| wanted_keys.append(allocator, .{ .host = a.host }) catch return;
        var child = c.gtk_widget_get_first_child(box);
        while (child) |w| : (child = c.gtk_widget_get_next_sibling(w)) {
            const data = c.g_object_get_data(@ptrCast(w), SECTION_VIEW_KEY) orelse continue;
            const section = cast.userData(SectionView, data);
            shown.append(allocator, section) catch return;
            shown_keys.append(allocator, .{ .host = section.key }) catch return;
        }
        const match = Match(SectionKey).init(allocator, shown_keys.items, wanted_keys.items) catch return;
        defer match.deinit(allocator);
        // Removing a section finalizes it and frees its view: none is read again.
        for (shown.items, match.claimed) |section, kept| {
            if (!kept) c.gtk_box_remove(@ptrCast(box), section.box);
        }
        var prev: ?*c.GtkWidget = null;
        for (wanted.items, match.kept) |a, kept| {
            const section = if (kept) |i| shown.items[i] else newSection(allocator, box, a.host, if (self.embedded == box) "boxed-list" else "navigation-sidebar") orelse continue;
            self.updateHeader(section.header, a);
            self.syncRows(section.list, a);
            // Moving a child within its box never unparents it.
            c.gtk_box_reorder_child_after(@ptrCast(box), section.box, prev);
            prev = section.box;
        }
        c.gtk_widget_set_visible(box, @intFromBool(wanted.items.len > 0));
        if (self.embedded == box) self.host.changed();
    }

    /// An instance's session rows in its order, keeping every shown row
    /// whose `RowKey` still names one of them.
    fn syncRows(self: *Watcher, list: *c.GtkWidget, a: *Assistant) void {
        const allocator = self.allocator;
        var shown: std.ArrayList(*RowView) = .empty;
        defer shown.deinit(allocator);
        var shown_keys: std.ArrayList(RowKey) = .empty;
        defer shown_keys.deinit(allocator);
        var wanted_keys: std.ArrayList(RowKey) = .empty;
        defer wanted_keys.deinit(allocator);
        var index: c_int = 0;
        while (c.gtk_list_box_get_row_at_index(@ptrCast(list), index)) |row| : (index += 1) {
            // Every row this list holds came from below, with a view and a key.
            const view = rowView(@ptrCast(row)) orelse continue;
            const key = view.key() orelse continue;
            shown.append(allocator, view) catch return;
            shown_keys.append(allocator, key) catch return;
        }
        for (a.sessions.items) |*s| {
            wanted_keys.append(allocator, .{ .session = s.name, .attach_host = s.attachHost(a), .kind = s.kind }) catch return;
        }
        const match = Match(RowKey).init(allocator, shown_keys.items, wanted_keys.items) catch return;
        defer match.deinit(allocator);
        for (shown.items, match.claimed) |view, kept| {
            if (!kept) c.gtk_list_box_remove(@ptrCast(list), view.row);
        }
        for (a.sessions.items, match.kept, 0..) |*s, kept, order| {
            const view = if (kept) |i| shown.items[i] else fresh: {
                const icon = c.gtk_image_new_from_icon_name(s.kind.icon()).?;
                const made = self.newSessionRow(icon, if (s.kind == .web) .text else .none, a, s) orelse continue;
                made.order = order;
                c.gtk_list_box_append(@ptrCast(list), made.row);
                break :fresh made;
            };
            view.order = order;
            var title_buf: [320]u8 = undefined;
            const title = rowTitle(&self.win.config, &title_buf, a, s);
            var tip_buf: [400]u8 = undefined;
            const tip = if (s.kind == .web)
                s.browser.title()
            else
                std.fmt.bufPrint(&tip_buf, "{s} ({s}) at {s}, {d} viewer(s)", .{ s.name, @tagName(s.kind), s.attachHost(a), s.viewers }) catch s.name;
            const sub: RowSubtitle = if (s.kind == .web) .{ .text = s.browser.subtitle() } else .none;
            self.updateSessionRow(view, title, sub, tip, a, s);
        }
        // Re-sorting moves rows within the list; it never unparents one.
        c.gtk_list_box_invalidate_sort(@ptrCast(list));
    }

    /// An instance's one header line: its name, what it runs, and its
    /// mode only when that is not the default; the rest is the tooltip.
    fn updateHeader(self: *Watcher, h: Header, a: *const Assistant) void {
        var name_buf: [320]u8 = undefined;
        var name_z: [320:0]u8 = undefined;
        c.gtk_label_set_text(@ptrCast(h.name), strz.copyZ(&name_z, headerName(&name_buf, self.roster.items, a)));
        var counts: Counts = .{};
        for (a.sessions.items) |s| counts.add(s.kind);
        var desc_buf: [96]u8 = undefined;
        const desc = counts.describe(&desc_buf);
        var facts_z: [160:0]u8 = undefined;
        const facts = std.fmt.bufPrintSentinel(&facts_z, "{s}{s}{s}", .{
            if (desc.len > 0) desc else "no sessions",
            if (a.mode.isDefault()) "" else ", ",
            if (a.mode.isDefault()) "" else a.mode.text(),
        }, 0) catch "";
        c.gtk_label_set_text(@ptrCast(h.facts), facts.ptr);
        var tip_buf: [1024]u8 = undefined;
        var tip_z: [1024:0]u8 = undefined;
        c.gtk_widget_set_tooltip_text(h.line, strz.copyZ(&tip_z, instanceTip(&self.win.config, &tip_buf, a)));
    }

    /// The instances without sessions (idle or unreachable), a name per
    /// line, the reason in its tooltip. Never `error` styling: nothing
    /// here needs the reader. Labels only, so it is rebuilt freely.
    fn restList(self: *Watcher) *c.GtkWidget {
        const inner = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2).?;
        c.gtk_widget_set_margin_start(inner, 18);
        for (self.roster.items) |*a| {
            if (a.usable()) continue;
            var name_buf: [320]u8 = undefined;
            var name_z: [320:0]u8 = undefined;
            const name = c.gtk_label_new(strz.copyZ(&name_z, headerName(&name_buf, self.roster.items, a))).?;
            c.gtk_label_set_xalign(@ptrCast(name), 0);
            c.gtk_label_set_ellipsize(@ptrCast(name), c.PANGO_ELLIPSIZE_END);
            c.gtk_widget_add_css_class(name, "caption");
            var tip_buf: [1024]u8 = undefined;
            var tip_z: [1024:0]u8 = undefined;
            c.gtk_widget_set_tooltip_text(name, strz.copyZ(&tip_z, instanceTip(&self.win.config, &tip_buf, a)));
            c.gtk_box_append(@ptrCast(inner), name);
        }
        return inner;
    }

    /// A session row of the pane's agents popover, which is rebuilt on
    /// every open and so never synced.
    fn appendSessionRow(self: *Watcher, list: *c.GtkWidget, icon: *c.GtkWidget, title: []const u8, sub: RowSubtitle, tip: ?[]const u8, a: *Assistant, s: ?*Session) void {
        const view = self.newSessionRow(icon, std.meta.activeTag(sub), a, s) orelse return;
        self.updateSessionRow(view, title, sub, tip, a, s);
        c.gtk_list_box_append(@ptrCast(list), view.row);
    }

    /// The one session row layout every popover uses: icon, title, a
    /// subtitle of shape `sub`, then the icon-only actions `s`'s kind
    /// offers, each owning its `RowCtx`; activating the row itself is
    /// Watch. `s` null = nothing to attach (no buttons). The parts that
    /// change are painted by `updateSessionRow`. Null when out of memory.
    fn newSessionRow(self: *Watcher, icon: *c.GtkWidget, sub: std.meta.Tag(RowSubtitle), a: *Assistant, s: ?*Session) ?*RowView {
        const view = self.allocator.create(RowView) catch {
            dropFloating(icon);
            return null;
        };
        var attach: ?RowCtx = null;
        if (s) |session| {
            attach = RowCtx.init(self.allocator, self, a.host, session.name, session.attachHost(a), .watch) catch {
                self.allocator.destroy(view);
                dropFloating(icon);
                return null;
            };
        }
        const body = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8).?;
        c.gtk_widget_set_margin_top(body, 3);
        c.gtk_widget_set_margin_bottom(body, 3);
        c.gtk_widget_set_valign(icon, c.GTK_ALIGN_CENTER);
        c.gtk_box_append(@ptrCast(body), icon);
        const text = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 1).?;
        c.gtk_widget_set_hexpand(text, 1);
        c.gtk_widget_set_valign(text, c.GTK_ALIGN_CENTER);
        const title = c.gtk_label_new("").?;
        c.gtk_label_set_xalign(@ptrCast(title), 0);
        c.gtk_label_set_ellipsize(@ptrCast(title), c.PANGO_ELLIPSIZE_END);
        c.gtk_label_set_max_width_chars(@ptrCast(title), 36);
        c.gtk_box_append(@ptrCast(text), title);
        const sub_label: ?*c.GtkWidget = switch (sub) {
            .none => null,
            .text => line: {
                const label = c.gtk_label_new("").?;
                c.gtk_label_set_xalign(@ptrCast(label), 0);
                c.gtk_label_set_ellipsize(@ptrCast(label), c.PANGO_ELLIPSIZE_END);
                c.gtk_label_set_max_width_chars(@ptrCast(label), 36);
                c.gtk_widget_add_css_class(label, "dim-label");
                c.gtk_widget_add_css_class(label, "caption");
                break :line label;
            },
            .pill => pill: {
                const label = c.gtk_label_new("").?;
                c.gtk_widget_set_halign(label, c.GTK_ALIGN_START);
                c.gtk_widget_add_css_class(label, "caption");
                c.gtk_widget_add_css_class(label, "sketerm-agents-pill");
                agentbadge.installCss(label);
                break :pill label;
            },
        };
        if (sub_label) |label| c.gtk_box_append(@ptrCast(text), label);
        c.gtk_box_append(@ptrCast(body), text);
        const row = c.gtk_list_box_row_new().?;
        c.gtk_list_box_row_set_child(@ptrCast(row), body);
        view.* = .{
            .allocator = self.allocator,
            .row = row,
            .attach = attach,
            .kind = if (s) |session| session.kind else .terminal,
            .title = title,
            .text = text,
            .sub = sub_label,
        };
        if (s) |session| {
            for (std.enums.values(AttachAction)) |action| {
                if (!action.appliesTo(session.kind)) continue;
                const ctx = RowCtx.create(self.allocator, self, a.host, session.name, session.attachHost(a), action) orelse continue;
                const btn = attachButton(action, "");
                _ = c.g_signal_connect_data(btn, "clicked", @ptrCast(&onRowClicked), @ptrCast(ctx), @ptrCast(&freeRowCtx), c.G_CONNECT_DEFAULT);
                c.gtk_box_append(@ptrCast(body), btn);
                view.buttons[@intFromEnum(action)] = btn;
            }
        }
        c.g_object_set_data_full(@ptrCast(row), ROW_VIEW_KEY, @ptrCast(view), &destroyRowView);
        return view;
    }

    /// Paint what a row shows now: title, subtitle, tooltip, and which
    /// of its actions apply (sensitivity, accessible names, and Watch on
    /// activating the row).
    fn updateSessionRow(self: *Watcher, view: *RowView, title: []const u8, sub: RowSubtitle, tip: ?[]const u8, a: *Assistant, s: ?*Session) void {
        var title_z: [400:0]u8 = undefined;
        c.gtk_label_set_text(@ptrCast(view.title), strz.copyZ(&title_z, title));
        if (view.sub) |label| switch (sub) {
            .none => {},
            .text => |line| {
                var sub_z: [320:0]u8 = undefined;
                c.gtk_label_set_text(@ptrCast(label), strz.copyZ(&sub_z, line));
            },
            .pill => |p| {
                c.gtk_label_set_text(@ptrCast(label), p.text.ptr);
                const class = agentbadge.attentionClass(p.attention);
                if (view.pill_class) |old| c.gtk_widget_remove_css_class(label, old);
                c.gtk_widget_add_css_class(label, class);
                view.pill_class = class;
            },
        };
        var tip_z: [400:0]u8 = undefined;
        c.gtk_widget_set_tooltip_text(view.text, if (tip) |words| strz.copyZ(&tip_z, words) else null);
        var watchable = false;
        if (s) |session| {
            watchable = self.actionSensitive(a, session, .watch);
            for (std.enums.values(AttachAction)) |action| {
                const btn = view.buttons[@intFromEnum(action)] orelse continue;
                c.gtk_widget_set_sensitive(btn, @intFromBool(self.actionSensitive(a, session, action)));
                var name_buf: [400]u8 = undefined;
                a11y.setLabel(btn, accessibleName(&name_buf, action, title).ptr);
            }
        }
        c.gtk_list_box_row_set_activatable(@ptrCast(view.row), @intFromBool(watchable));
    }

    /// Whether `action` may run on row `s`: browser actions focus,
    /// escalate or relocate the existing watch; other session kinds keep
    /// their attachment policy.
    fn actionSensitive(self: *Watcher, a: *Assistant, s: *Session, action: AttachAction) bool {
        if (s.kind == .web) return true;
        return switch (self.win.sessionPlacement(s.name, s.attachHost(a))) {
            .none => true,
            .tabless => action.lease() == .control,
            .pane => false,
        };
    }

    /// Attach `session` of the assistant keyed `key` (at `attach_host`)
    /// into this window as `action`, off-thread; the popover closes
    /// when the attach lands, and a failure is a toast naming why.
    fn startAttach(self: *Watcher, key: []const u8, session: []const u8, attach_host: []const u8, action: AttachAction) void {
        if (self.dead) return;
        const a = self.findByHost(key) orelse return;
        const lease = action.lease();
        // The assistant's browser opens as a browser: a second client
        // of its own helper, its pages as web pages (webwatch.zig).
        // The mux app session behind it is never attached from here.
        // By the row's kind, not its name: a sessionless engine's is empty.
        const web_row = if (a.findSession(session)) |r| (if (r.kind == .web and r.host == null) r else null) else null;
        if (web_row) |row| {
            const label = if (a.reached != null) a.label() else row.browser.title();
            const target = a.watchTarget(session);
            const shown = if (action == .beside)
                webwatch.openBeside(self.win, label, target)
            else
                webwatch.open(self.win, label, target, lease);
            if (shown) self.opened();
            return;
        }
        // Already here as a tabless app session: escalate that viewer
        // rather than dialing a second attach onto the same session.
        if (self.win.sessionPlacement(session, attach_host) == .tabless) {
            if (muxtabs.escalateTablessSession(self.win, session, attach_host, lease == .control)) return self.opened();
        }
        const target = self.findRow(attach_host, session) orelse return;
        var reuse: ?mux_client.Conn = null;
        if (a.reached == null and target.s.host == null) {
            if (!a.busy) {
                if (a.conn) |conn| {
                    reuse = conn;
                    a.conn = null;
                }
            }
        } else reuse = takeIdle(attach_host);
        if (!muxtabs.AttachJob.start(self.win, .{
            .host = attach_host,
            .session = session,
            .origin_id = target.s.origin_id,
            .lease = lease,
            .placement = .tab,
            .reuse = reuse,
        }, onAttachReady, @ptrCast(self))) {
            if (reuse) |*conn| conn.deinit();
            return;
        }
        self.pending_ops += 1;
    }

    /// Poll one assistant's own daemon for its sessions (worker thread).
    fn startFetch(self: *Watcher, a: *Assistant) void {
        if (a.busy) return;
        const allocator = std.heap.c_allocator;
        const op = allocator.create(FetchOp) catch return;
        op.* = .{ .watcher = self, .key = null, .local = a.reached == null };
        op.key = allocator.dupe(u8, a.host) catch {
            allocator.destroy(op);
            return;
        };
        if (op.local) {
            if (a.conn) |conn| {
                op.conn = conn;
                a.conn = null;
            }
        } else op.conn = takeIdle(a.host);
        const thread = std.Thread.spawn(.{}, fetchThreadMain, .{op}) catch {
            // Nothing started: hand the connection back untouched.
            if (op.conn) |conn| {
                if (op.local) a.conn = conn else editorio.returnConn(a.host, conn);
            }
            op.conn = null;
            op.destroy();
            return;
        };
        thread.detach();
        a.busy = true;
        self.pending_ops += 1;
    }

    /// Apply a finished poll. `changed` drives one chip repaint.
    fn applyFetch(self: *Watcher, op: *FetchOp) void {
        const a = self.findByHost(op.key.?) orelse return;
        a.busy = false;
        if (op.ok) {
            if (op.conn) |conn| {
                if (op.local) a.conn = conn else editorio.returnConn(a.host, conn);
                op.conn = null;
            }
        }
        const reach: Reach = if (op.ok) .ok else if (op.idle) .idle else .failed;
        var changed = a.reach != reach;
        a.reach = reach;
        if (reach == .failed) a.noteFailure(op.why_buf[0..op.why_len]);
        if (reach == .idle and a.listing != null) {
            // A retired daemon took its sessions with it.
            a.listing.?.deinit();
            a.listing = null;
            a.listing_fp = 0;
            a.rebuildRows(self.allocator);
            changed = true;
        }
        if (!engineEql(a.engine, op.engine)) {
            a.engine = op.engine;
            a.rebuildRows(self.allocator);
            changed = true;
        }
        if (op.parsed) |parsed| {
            const fp = std.hash.Wyhash.hash(rosterFingerprint(parsed.value.sessions), std.mem.sliceAsBytes(op.browsers));
            if (fp != a.listing_fp or a.listing == null) {
                if (a.listing) |*old| old.deinit();
                a.listing = .{ .parsed = parsed, .browsers = op.browsers };
                op.parsed = null;
                op.browsers = &.{};
                a.listing_fp = fp;
                a.rebuildRows(self.allocator);
                changed = true;
            }
        }
        if (changed) self.refreshChip();
    }
};

/// Owned by the chip's destroy connection; unparents the popover at
/// the only correct moment, the chip's own dispose.
const UnparentCtx = struct {
    allocator: std.mem.Allocator,
    popover: *c.GtkWidget,
    /// Alive whenever the chip is: the watcher holds a reference on
    /// the chip and releases it only inside `stop`, before freeing itself.
    watcher: *Watcher,
};

fn onChipDestroy(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(UnparentCtx, user);
    ctx.watcher.widgets_dead = true;
    c.gtk_widget_unparent(ctx.popover);
}

fn onChipClicked(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Watcher, user);
    self.open("");
}

const RowCtx = struct {
    allocator: std.mem.Allocator,
    watcher: *Watcher,
    /// The assistant's roster key (`Assistant.host`).
    key: []u8,
    session: []u8,
    attach_host: []u8,
    action: AttachAction,

    fn init(allocator: std.mem.Allocator, watcher: *Watcher, key: []const u8, session: []const u8, attach_host: []const u8, action: AttachAction) !RowCtx {
        const key_owned = try allocator.dupe(u8, key);
        errdefer allocator.free(key_owned);
        const session_owned = try allocator.dupe(u8, session);
        errdefer allocator.free(session_owned);
        const host_owned = try allocator.dupe(u8, attach_host);
        return .{
            .allocator = allocator,
            .watcher = watcher,
            .key = key_owned,
            .session = session_owned,
            .attach_host = host_owned,
            .action = action,
        };
    }

    fn create(allocator: std.mem.Allocator, watcher: *Watcher, key: []const u8, session: []const u8, attach_host: []const u8, action: AttachAction) ?*RowCtx {
        const ctx = allocator.create(RowCtx) catch return null;
        ctx.* = init(allocator, watcher, key, session, attach_host, action) catch {
            allocator.destroy(ctx);
            return null;
        };
        return ctx;
    }

    fn deinit(self: *RowCtx) void {
        self.allocator.free(self.key);
        self.allocator.free(self.session);
        self.allocator.free(self.attach_host);
    }
};

fn freeRowCtx(user: ?*anyopaque, _: ?*c.GClosure) callconv(.c) void {
    const ctx = cast.userData(RowCtx, user);
    ctx.deinit();
    ctx.allocator.destroy(ctx);
}

fn onRowClicked(btn: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    fireRow(@ptrCast(btn), cast.userData(RowCtx, user));
}

/// Activating a session row itself (click or Enter) is its Watch.
fn onSessionRowActivated(_: *c.GtkListBox, row: *c.GtkListBoxRow, _: ?*anyopaque) callconv(.c) void {
    const view = rowView(@ptrCast(row)) orelse return;
    if (view.attach) |*attach| fireRow(@ptrCast(row), attach);
}

/// One session row's changing widgets, its Watch and its identity;
/// owned by the row (qdata, freed at its finalize).
const RowView = struct {
    allocator: std.mem.Allocator,
    row: *c.GtkWidget,
    /// The row's own Watch, and with `kind` its identity; null =
    /// nothing to attach.
    attach: ?RowCtx,
    kind: Kind,
    /// Its position in the badge popover's list (the sort key).
    order: usize = 0,
    title: *c.GtkWidget,
    /// Holds the title and subtitle; carries the row's tooltip.
    text: *c.GtkWidget,
    sub: ?*c.GtkWidget,
    /// What a search found it by that cannot be read above; null until one does.
    found: ?*c.GtkWidget = null,
    /// The attention class a pill subtitle carries now.
    pill_class: ?[*:0]const u8 = null,
    /// By `AttachAction`; null = the action does not apply.
    buttons: [std.enums.values(AttachAction).len]?*c.GtkWidget = @splat(null),

    fn key(self: *const RowView) ?RowKey {
        const attach = self.attach orelse return null;
        return .{ .session = attach.session, .attach_host = attach.attach_host, .kind = self.kind };
    }

    fn tellFound(self: *RowView, why: []const u8) void {
        const label = self.found orelse made: {
            if (why.len == 0) return;
            const new = c.gtk_label_new("").?;
            c.gtk_label_set_xalign(@ptrCast(new), 0);
            c.gtk_label_set_wrap(@ptrCast(new), 1);
            c.gtk_label_set_wrap_mode(@ptrCast(new), c.PANGO_WRAP_WORD_CHAR);
            c.gtk_widget_add_css_class(new, "dim-label");
            c.gtk_widget_add_css_class(new, "caption");
            c.gtk_box_append(@ptrCast(self.text), new);
            self.found = new;
            break :made new;
        };
        var z: [600:0]u8 = undefined;
        c.gtk_label_set_text(@ptrCast(label), strz.copyZ(&z, strz.clipUtf8(why, z.len - 1)));
        c.gtk_widget_set_visible(label, @intFromBool(why.len > 0));
    }
};

/// Whether a label has no room for all of its text. One that was never on
/// the screen has no width to be cut by.
pub fn isCut(label: *c.GtkWidget) bool {
    return c.gtk_widget_get_width(label) > 0 and c.pango_layout_is_ellipsized(c.gtk_label_get_layout(@ptrCast(label))) != 0;
}

/// Something known of a session, for a search to look at and to tell.
pub const Fact = struct { what: []const u8, text: []const u8 };

const ROW_VIEW_KEY = "sketerm-row-view";

fn rowView(row: *c.GtkWidget) ?*RowView {
    const data = c.g_object_get_data(@ptrCast(row), ROW_VIEW_KEY) orelse return null;
    return cast.userData(RowView, data);
}

fn destroyRowView(user: ?*anyopaque) callconv(.c) void {
    const view = cast.userData(RowView, user);
    if (view.attach) |*attach| attach.deinit();
    view.allocator.destroy(view);
}

/// The badge popover's lists keep their rows in roster order.
fn byRowOrder(r1: [*c]c.GtkListBoxRow, r2: [*c]c.GtkListBoxRow, _: c.gpointer) callconv(.c) c_int {
    const o1 = (rowView(@ptrCast(r1)) orelse return 0).order;
    const o2 = (rowView(@ptrCast(r2)) orelse return 0).order;
    return switch (std.math.order(o1, o2)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

/// An instance's header line and the labels a sync rewrites.
const Header = struct { line: *c.GtkWidget, name: *c.GtkWidget, facts: *c.GtkWidget };

/// Append an empty header line to `box`; `Watcher.updateHeader` fills it.
fn newHeader(box: *c.GtkWidget) Header {
    const line = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8).?;
    const name = headingLabel("");
    c.gtk_label_set_xalign(@ptrCast(name), 0);
    c.gtk_label_set_ellipsize(@ptrCast(name), c.PANGO_ELLIPSIZE_END);
    c.gtk_widget_add_css_class(name, "heading");
    c.gtk_box_append(@ptrCast(line), name);
    const facts = c.gtk_label_new("").?;
    c.gtk_label_set_xalign(@ptrCast(facts), 0);
    c.gtk_widget_set_hexpand(facts, 1);
    c.gtk_widget_add_css_class(facts, "dim-label");
    c.gtk_widget_add_css_class(facts, "caption");
    c.gtk_box_append(@ptrCast(line), facts);
    c.gtk_box_append(@ptrCast(box), line);
    return .{ .line = line, .name = name, .facts = facts };
}

/// One instance's block in the badge popover: its header over its
/// session list. Owned by its box (qdata, freed at its finalize).
const SectionView = struct {
    allocator: std.mem.Allocator,
    box: *c.GtkWidget,
    /// `Assistant.host`: the section's identity.
    key: []u8,
    header: Header,
    list: *c.GtkWidget,
};

const SECTION_VIEW_KEY = "sketerm-section-view";

fn destroySectionView(user: ?*anyopaque) callconv(.c) void {
    const section = cast.userData(SectionView, user);
    section.allocator.free(section.key);
    section.allocator.destroy(section);
}

/// Append an empty section for the instance keyed `key` to `parent`, its
/// list in the style class `look`.
fn newSection(allocator: std.mem.Allocator, parent: *c.GtkWidget, key: []const u8, look: [*:0]const u8) ?*SectionView {
    const section = allocator.create(SectionView) catch return null;
    const owned = allocator.dupe(u8, key) catch {
        allocator.destroy(section);
        return null;
    };
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2).?;
    const header = newHeader(box);
    const list = newSessionList(look);
    c.gtk_list_box_set_sort_func(@ptrCast(list), &byRowOrder, null, null);
    c.gtk_box_append(@ptrCast(box), list);
    section.* = .{ .allocator = allocator, .box = box, .key = owned, .header = header, .list = list };
    c.g_object_set_data_full(@ptrCast(box), SECTION_VIEW_KEY, @ptrCast(section), &destroySectionView);
    c.gtk_box_append(@ptrCast(parent), box);
    return section;
}

/// The badge popover's fixed widgets; owned by its root (qdata).
const PopoverView = struct {
    allocator: std.mem.Allocator,
    sw: *c.GtkWidget,
    /// Holds one `SectionView` box per usable instance.
    sections: *c.GtkWidget,
    rest: *c.GtkWidget,
    none: *c.GtkWidget,
    help: *c.GtkWidget,
};

const POPOVER_VIEW_KEY = "sketerm-popover-view";

/// Release a floating widget that never got a parent.
fn dropFloating(widget: *c.GtkWidget) void {
    _ = c.g_object_ref_sink(@ptrCast(widget));
    c.g_object_unref(@ptrCast(widget));
}

fn fireRow(widget: *c.GtkWidget, ctx: *RowCtx) void {
    // A roster change can remove this row while the popover is open,
    // which frees its widgets and with them this context: copy what the
    // attach needs before anything can sync.
    const watcher = ctx.watcher;
    const action = ctx.action;
    var key_buf: [512]u8 = undefined;
    var name_buf: [256]u8 = undefined;
    var host_buf: [512]u8 = undefined;
    const key = copyInto(&key_buf, ctx.key) orelse return;
    const name = copyInto(&name_buf, ctx.session) orelse return;
    const host = copyInto(&host_buf, ctx.attach_host) orelse return;
    // A pane's agents popover is not the watcher's own: close it now
    // (the watcher's closes when the attach lands, a failure is a toast).
    if (c.gtk_widget_get_ancestor(widget, c.gtk_popover_get_type())) |pop| {
        const w: *c.GtkWidget = @ptrCast(pop);
        if (w != watcher.popover) c.gtk_popover_popdown(@ptrCast(w));
    }
    watcher.startAttach(key, name, host, action);
}

/// What a session row shows under its title.
const RowSubtitle = union(enum) {
    none,
    text: []const u8,
    /// An agent's attention in the chip's own palette.
    pill: struct { text: [:0]const u8, attention: ?vocab.Attention },
};

/// A label screen readers (and rigs) find as a heading: an instance's
/// name, one per instance.
fn headingLabel(text: [*:0]const u8) *c.GtkWidget {
    const obj = c.g_object_new(c.gtk_label_get_type(), "accessible-role", @as(c_int, c.GTK_ACCESSIBLE_ROLE_HEADING), "label", text, @as(?*anyopaque, null));
    return @ptrCast(@alignCast(obj));
}

/// Scroll only once the list outgrows its cap: an AUTOMATIC vertical
/// policy makes the scrollbar's own minimum height the list's, which
/// padded a one-line list with empty space.
fn fitScroller(sw: *c.GtkWidget) void {
    const child = c.gtk_scrolled_window_get_child(@ptrCast(sw)) orelse return;
    var min: c_int = 0;
    var nat: c_int = 0;
    c.gtk_widget_measure(child, c.GTK_ORIENTATION_VERTICAL, -1, &min, &nat, null, null);
    const scroll = nat > c.gtk_scrolled_window_get_max_content_height(@ptrCast(sw));
    c.gtk_scrolled_window_set_policy(@ptrCast(sw), c.GTK_POLICY_NEVER, if (scroll) c.GTK_POLICY_AUTOMATIC else c.GTK_POLICY_NEVER);
}

/// The scroller is an ancestor of the expander, so it outlives this
/// connection: no context to own.
fn onRestExpanded(_: *c.GObject, _: *c.GParamSpec, user: ?*anyopaque) callconv(.c) void {
    fitScroller(@ptrCast(@alignCast(user.?)));
}

fn setMargins(w: *c.GtkWidget, px: c_int) void {
    c.gtk_widget_set_margin_start(w, px);
    c.gtk_widget_set_margin_end(w, px);
    c.gtk_widget_set_margin_top(w, px);
    c.gtk_widget_set_margin_bottom(w, px);
}

/// The list one instance's session rows go in; a row's activation is
/// its Watch (`onSessionRowActivated`).
fn newSessionList(look: [*:0]const u8) *c.GtkWidget {
    const list = c.gtk_list_box_new().?;
    c.gtk_list_box_set_selection_mode(@ptrCast(list), c.GTK_SELECTION_NONE);
    c.gtk_list_box_set_activate_on_single_click(@ptrCast(list), 1);
    c.gtk_widget_add_css_class(list, look);
    _ = c.g_signal_connect_data(list, "row-activated", @ptrCast(&onSessionRowActivated), null, null, c.G_CONNECT_DEFAULT);
    return list;
}

/// An icon-only attach button: the verb's bundled icon, its words and
/// tip as the tooltip, and `accessibleName` as its accessible label.
/// The one builder the popovers and "Computers and Sessions" share.
pub fn attachButton(action: AttachAction, row: []const u8) *c.GtkWidget {
    const verb = action.verb();
    const btn = c.gtk_button_new_from_icon_name(verb.icon).?;
    c.gtk_widget_add_css_class(btn, "flat");
    c.gtk_widget_set_valign(btn, c.GTK_ALIGN_CENTER);
    var tip_buf: [400:0]u8 = undefined;
    const tip: [*:0]const u8 = if (std.fmt.bufPrintSentinel(&tip_buf, "{s}: {s}", .{ verb.text, verb.tip }, 0)) |z| z.ptr else |_| verb.tip;
    c.gtk_widget_set_tooltip_text(btn, tip);
    var name_buf: [400]u8 = undefined;
    a11y.setLabel(btn, accessibleName(&name_buf, action, row).ptr);
    return btn;
}

/// "All assistants and agents" in a pane's agents popover.
const RosterCtx = struct {
    allocator: std.mem.Allocator,
    watcher: *Watcher,
    /// The pane's agents popover; the button lives inside it.
    popover: *c.GtkWidget,
    /// The assistant to list first (`Assistant.host`), possibly empty.
    key_buf: [512]u8 = undefined,
    key_len: usize = 0,

    fn create(allocator: std.mem.Allocator, watcher: *Watcher, popover: *c.GtkWidget, key: []const u8) ?*RosterCtx {
        if (key.len > 512) return null;
        const ctx = allocator.create(RosterCtx) catch return null;
        ctx.* = .{ .allocator = allocator, .watcher = watcher, .popover = popover, .key_len = key.len };
        @memcpy(ctx.key_buf[0..key.len], key);
        return ctx;
    }
};

fn onRosterClicked(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(RosterCtx, user);
    const watcher = ctx.watcher;
    var key_buf: [512]u8 = undefined;
    const key = key_buf[0..ctx.key_len];
    @memcpy(key, ctx.key_buf[0..ctx.key_len]);
    c.gtk_popover_popdown(@ptrCast(ctx.popover));
    watcher.open(key);
}

/// This machine's per-user daemon socket, into `buf`; empty when the
/// path cannot be formed (then no local pane matches).
fn defaultSocket(buf: []u8) []const u8 {
    var fba = std.heap.FixedBufferAllocator.init(buf);
    return sockpath.defaultSocketPath(fba.allocator()) catch "";
}

/// The session `pane` shows and its daemon; null = no daemon session.
fn paneSession(pane: *Pane) ?glance.PaneSession {
    const remote = pane.terminal.remote orelse return null;
    return .{ .host = remote.host, .session = remote.session };
}

fn viewsSameSession(earlier: []const *Pane, pane: *Pane) bool {
    const at = paneSession(pane) orelse return false;
    for (earlier) |p| {
        const other = paneSession(p) orelse continue;
        if (std.mem.eql(u8, other.session, at.session) and strEqOpt(other.host, at.host)) return true;
    }
    return false;
}

/// An agent row's status line: the attention's words, capitalized.
fn statusText(buf: [:0]u8, attention: ?vocab.Attention) [:0]const u8 {
    const words = if (attention) |a| a.label() else "state unknown (an older sketerm mcp)";
    const z = std.fmt.bufPrintSentinel(buf, "{s}", .{words}, 0) catch return "";
    if (z.len > 0) z[0] = std.ascii.toUpper(z[0]);
    return z;
}

/// The pane's agents chip is opening its popover.
pub fn fillPaneAgents(win: *Window, pane: *Pane, popover: *c.GtkWidget) void {
    const watcher = win.assistants orelse return;
    watcher.buildPaneAgents(pane, popover);
}

/// A truncated key or host would name something else: refuse instead.
fn copyInto(buf: []u8, src: []const u8) ?[]const u8 {
    if (src.len > buf.len) return null;
    @memcpy(buf[0..src.len], src);
    return buf[0..src.len];
}

fn onAttachReady(user: ?*anyopaque, job: *muxtabs.AttachJob) void {
    const self = cast.userData(Watcher, user);
    const alive = !self.dead and !self.widgets_dead;
    if (alive) {
        if (job.finish()) {
            self.opened();
        } else {
            // Never a silent nothing: a dead instance or a refusing hop
            // is named by the route, everything else by the daemon.
            const why = job.failureReason();
            var msg: [400]u8 = undefined;
            const text = std.fmt.bufPrint(&msg, "{s} {s} failed: {s}", .{
                std.mem.span(attachVerb(job.lease).text),
                job.session,
                if (why.len > 0) why else "the session or its daemon is gone",
            }) catch "the attach failed";
            winmod.showToast(self.win, text);
        }
    }
    if (!self.opDone()) return;
    if (alive) self.refreshChip();
}

fn onDirChanged(_: ?*c.GFileMonitor, _: ?*c.GFile, _: ?*c.GFile, _: c.GFileMonitorEvent, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Watcher, user);
    if (self.dead) return;
    if (self.rescan_id != 0) _ = c.g_source_remove(self.rescan_id);
    self.rescan_id = c.g_timeout_add(RESCAN_DEBOUNCE_MS, @ptrCast(&onRescanTimer), @ptrCast(self));
}

fn onRescanTimer(user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(Watcher, user);
    self.rescan_id = 0;
    if (!self.dead) self.rescan();
    return 0;
}

fn onTick(user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(Watcher, user);
    if (self.dead) return 0;
    self.rescan();
    return 1;
}

/// The host's idle pooled connection, never a dial (main thread).
fn takeIdle(host: []const u8) ?mux_client.Conn {
    var fs = editorio.pool.acquireIdle(host) orelse return null;
    return editorio.takeConn(&fs);
}

/// One roster poll of one assistant daemon; lives on the C heap so the
/// worker thread and the idle handback share it without the window
/// allocator.
const FetchOp = struct {
    watcher: *Watcher,
    /// The assistant's host spec (`sock:` path or route).
    key: ?[]u8,
    local: bool,
    conn: ?mux_client.Conn = null,
    parsed: ?std.json.Parsed(mux_cli.Welcome) = null,
    ok: bool = false,
    /// The dial found the server's daemon not running (`Reach.idle`).
    idle: bool = false,
    browsers: []webpresence.Metadata = &.{},
    /// `Assistant.engine` as this poll found it.
    engine: ?webpresence.Metadata = null,
    why_buf: [160]u8 = undefined,
    why_len: usize = 0,

    fn destroy(self: *FetchOp) void {
        const allocator = std.heap.c_allocator;
        if (self.conn) |*conn| conn.deinit();
        if (self.parsed) |*parsed| parsed.deinit();
        if (self.key) |key| allocator.free(key);
        allocator.free(self.browsers);
        allocator.destroy(self);
    }

    fn dial(self: *FetchOp) ?mux_client.Conn {
        const key = self.key.?;
        self.idle = false;
        if (self.local) {
            return dialSocket(key["sock:".len..]) catch |err| {
                self.idle = err == error.NoDaemon;
                return null;
            };
        }
        // Connect only: a route ends in `--proxy --instance`, which never
        // starts a daemon; its refusal names the hop and why.
        var cfg = Config.load(std.heap.c_allocator);
        defer cfg.deinit();
        var options = cfg.muxConnectOptions();
        options.who = .itself;
        if (mux_client.Conn.connectRemote(std.heap.c_allocator, key, options)) |conn| {
            var cc = conn;
            cc.setNonBlocking();
            return cc;
        } else |_| {}
        self.idle = mux_client.routeRefusal() == .instance_down;
        const text = for ([_][]const u8{ mux_client.routeFailure(), mux_client.sshSaid() }) |why| {
            if (why.len > 0) break why;
        } else "cannot connect";
        const n = @min(text.len, self.why_buf.len);
        @memcpy(self.why_buf[0..n], text[0..n]);
        self.why_len = n;
        return null;
    }
};

fn fetchThreadMain(op: *FetchOp) void {
    const reused = op.conn != null;
    if (op.conn == null) op.conn = op.dial();
    if (op.conn != null and !runList(op) and reused) {
        // The idle connection died between polls (daemon retired and
        // came back): one fresh dial, then give up until the next tick.
        op.conn.?.deinit();
        op.conn = op.dial();
        if (op.conn != null) _ = runList(op);
    }
    if (op.parsed) |parsed| {
        op.browsers = std.heap.c_allocator.alloc(webpresence.Metadata, parsed.value.sessions.len) catch &.{};
        for (op.browsers, 0..) |*metadata, i| {
            const info = parsed.value.sessions[i];
            // Presence files are read beside a LOCAL socket only; a
            // remote browser keeps the generic title.
            metadata.* = if (op.local and kindOf(info.name, info.app) == .web)
                webpresence.readMetadata(std.heap.c_allocator, op.key.?["sock:".len..], info.name)
            else
                .{};
        }
    }
    // A local engine is read where it lives, so a daemon too old to
    // report it, or one that retired under its lingering engine, still
    // shows it; a remote one is only what its daemon's list says.
    if (op.local) {
        op.engine = webpresence.sessionlessEngine(std.heap.c_allocator, op.key.?["sock:".len..]);
    } else if (op.parsed) |parsed| {
        if (parsed.value.engine) {
            var meta: webpresence.Metadata = .{};
            webpresence.copyText(&meta.label, parsed.value.engine_label);
            webpresence.copyText(&meta.domain, parsed.value.engine_domain);
            op.engine = meta;
        }
    }
    _ = c.g_idle_add(@ptrCast(&onFetchIdle), @ptrCast(op));
}

/// Connect-only: a retired assistant daemon is never resurrected by a
/// viewer; `error.NoDaemon` reads as an idle instance, not a broken one.
fn dialSocket(path: []const u8) !mux_client.Conn {
    var conn = try mux_client.Conn.connectProbed(std.heap.c_allocator, path);
    conn.setNonBlocking();
    return conn;
}

fn runList(op: *FetchOp) bool {
    const allocator = std.heap.c_allocator;
    const conn = &op.conn.?;
    conn.sendFrame(.list, "") catch return false;
    const f = conn.recvExpectFor(&.{.welcome}, LIST_TIMEOUT_MS) catch return false;
    defer f.deinit(allocator);
    if (op.parsed) |*old| {
        old.deinit();
        op.parsed = null;
    }
    op.parsed = std.json.parseFromSlice(mux_cli.Welcome, allocator, f.payload, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return false;
    op.ok = true;
    return true;
}

fn engineEql(x: ?webpresence.Metadata, y: ?webpresence.Metadata) bool {
    const a = x orelse return y == null;
    const b = y orelse return false;
    return std.mem.eql(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
}

fn onFetchIdle(user: ?*anyopaque) callconv(.c) c.gboolean {
    const op = cast.userData(FetchOp, user);
    const self = op.watcher;
    if (!self.dead) self.applyFetch(op);
    op.destroy();
    _ = self.opDone();
    return 0;
}

/// The `assistants` half of a list reply; the sessions are not read.
const ReportListing = struct { assistants: []const mcp_registry.Report = &.{} };

fn rosterFingerprint(sessions: []const mux_cli.SessionInfo) u64 {
    var hash: u64 = 0;
    for (sessions) |s| {
        hash = std.hash.Wyhash.hash(hash, s.name);
        for ([_][]const u8{ s.title, s.cwd, s.program, s.command }) |text| hash = std.hash.Wyhash.hash(hash, text);
        hash = std.hash.Wyhash.hash(hash, std.mem.asBytes(&s.exited));
        hash = std.hash.Wyhash.hash(hash, std.mem.asBytes(&s.app));
        const viewers = s.viewerCount();
        hash = std.hash.Wyhash.hash(hash, std.mem.asBytes(&viewers));
    }
    return hash;
}

/// The per-pane "AI attached" chip was clicked: open the surface
/// scoped to the assistant whose daemon (or sub-agent) hosts that
/// pane's session when there is one, else unscoped.
pub fn openForPane(win: *Window, pane: *Pane) void {
    const watcher = win.assistants orelse {
        @import("machineswin.zig").open(win);
        return;
    };
    var preferred: []const u8 = "";
    if (pane.terminal.remote) |remote| {
        if (remote.host) |host| {
            if (watcher.findByHost(host)) |a| {
                preferred = a.host;
            } else if (watcher.findRow(host, remote.session)) |row| {
                preferred = row.a.host;
            }
        }
    }
    watcher.open(preferred);
}

// --- tests ------------------------------------------------------

const t = std.testing;

test "the roster is refreshed every 3 s and a remote host asked every 6, unless a rig says otherwise" {
    try std.testing.expectEqual(3_000, tickMs());
    try std.testing.expectEqual(6_000, hostPollMs());
    _ = c.setenv("SKETERM_ASSISTANTS_TICK_MS", "20", 1);
    defer _ = @import("../util/env.zig").unset("SKETERM_ASSISTANTS_TICK_MS");
    try std.testing.expectEqual(50, tickMs());
    try std.testing.expectEqual(100, hostPollMs());
}

test "session kinds derive from the daemon's facts" {
    try t.expectEqual(Kind.terminal, kindOf("s1234-1", false));
    try t.expectEqual(Kind.terminal, kindOf("web-1-abc", false));
    try t.expectEqual(Kind.web, kindOf("web-2888490-28c86295", true));
    try t.expectEqual(Kind.app, kindOf("launch-3", true));
}

test "chip label aggregates every assistant and omits zero kinds" {
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("", chipLabel(&buf, 0, .{}));
    try t.expectEqualStrings("AI: 1 idle", chipLabel(&buf, 1, .{}));
    try t.expectEqualStrings("AI: 1 browser", chipLabel(&buf, 1, .{ .web = 1 }));
    try t.expectEqualStrings("AI: 1 browser, 2 terminals", chipLabel(&buf, 2, .{ .web = 1, .terminal = 2 }));
    try t.expectEqualStrings("AI: 2 apps, 1 terminal", chipLabel(&buf, 1, .{ .app = 2, .terminal = 1 }));
}

test "summarize counts sessions across the roster" {
    const a = t.allocator;
    var roster: [2]Assistant = undefined;
    for (&roster, 0..) |*r, i| {
        r.* = .{
            .pid = @intCast(i + 1),
            .mode = .isolated,
            .name = try a.dupe(u8, "mcp"),
            .detail = try a.dupe(u8, ""),
            .host = try a.dupe(u8, "sock:/tmp/x"),
        };
    }
    defer for (&roster) |*r| r.deinit(a);
    const kinds = [_]struct { idx: usize, kind: Kind }{
        .{ .idx = 0, .kind = .web },
        .{ .idx = 1, .kind = .terminal },
        .{ .idx = 1, .kind = .terminal },
    };
    for (kinds) |k| try roster[k.idx].appendRow(a, "s", "", "", k.kind, 0, .{}, null, null);
    const counts = summarize(&roster);
    try t.expectEqual(@as(usize, 1), counts.web);
    try t.expectEqual(@as(usize, 0), counts.app);
    try t.expectEqual(@as(usize, 2), counts.terminal);
    try t.expectEqual(@as(usize, 3), counts.total());
}

test "attach verbs give watch and control distinct icons" {
    try t.expect(attachVerb(.read_only).icon != attachVerb(.control).icon);
    try t.expectEqualStrings("Watch", std.mem.span(attachVerb(.read_only).text));
    try t.expectEqualStrings("Take control", std.mem.span(attachVerb(.control).text));
}

test "show beside pane is a browser row's action alone, read-only for a new viewer" {
    try t.expect(AttachAction.beside.appliesTo(.web));
    try t.expect(!AttachAction.beside.appliesTo(.app));
    try t.expect(!AttachAction.beside.appliesTo(.terminal));
    for (std.enums.values(AttachAction)) |action| {
        if (action != .beside) try t.expect(action.appliesTo(.terminal));
    }
    try t.expectEqual(muxtabs.Lease.read_only, AttachAction.beside.lease());
    try t.expectEqualStrings("Show beside pane", std.mem.span(AttachAction.beside.verb().text));
}

test "a host its user named with a domain reads by that name; a named session names its unnamed server" {
    var cfg = try Config.loadFromBytes(t.allocator, "[domain.archdev]\nhost = skerit@10.47.1.70\ntransport = udp\n");
    defer cfg.deinit();
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("archdev", placeLabel(&cfg, &buf, "skerit@10.47.1.70"));
    try t.expectEqualStrings("archdev", placeLabel(&cfg, &buf, "udp:skerit@10.47.1.70"));
    try t.expectEqualStrings("archdev", placeLabel(&cfg, &buf, "route:skerit@10.47.1.70#tmp-4"));
    try t.expectEqualStrings("other", placeLabel(&cfg, &buf, "other"));
    var rep = testReport("tmp-9", "zenit-workspace", null);
    rep.session = "Mail";
    const named = try remoteName(t.allocator, &cfg, "skerit@10.47.1.70", rep);
    defer t.allocator.free(named);
    try t.expectEqualStrings("Mail on archdev", named);
    rep.session = "s7446-8";
    const minted = try remoteName(t.allocator, &cfg, "skerit@10.47.1.70", rep);
    defer t.allocator.free(minted);
    try t.expectEqualStrings("zenit-workspace on archdev", minted);
    // An instance somebody named keeps that name whatever session it runs in.
    var explicit = testReport("hub", "hub", null);
    explicit.session = "Mail";
    const kept = try remoteName(t.allocator, null, "box", explicit);
    defer t.allocator.free(kept);
    try t.expectEqualStrings("hub on box", kept);
}

test "a sub-agent's row names it, and where it runs when that is elsewhere" {
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("claude-1 (claude)", agentRowLabel(null, &buf, "claude-1", "claude", null));
    try t.expectEqualStrings("claude-2 (claude) on hostb via hosta", agentRowLabel(null, &buf, "claude-2", "claude", "route:hosta/hostb"));
}

fn testReport(instance: []const u8, label: []const u8, agents: ?[]const mcp_registry.Agent) mcp_registry.Report {
    return .{ .instance = instance, .label = label, .mode = "isolated", .pid = 77, .agents = agents };
}

fn freeTestRoster(roster: *std.ArrayList(Assistant)) void {
    for (roster.items) |*a| a.deinit(t.allocator);
    roster.deinit(t.allocator);
}

test "a remote report lists its server with routes for each agent location" {
    var roster: std.ArrayList(Assistant) = .empty;
    defer freeTestRoster(&roster);
    const agents = [_]mcp_registry.Agent{
        .{ .id = "claude-1", .app = "claude", .sessions = &.{"agent-claude-1"}, .location = "instance" },
        .{ .id = "claude-2", .app = "claude", .sessions = &.{"agent-claude-2"}, .location = "host:hostb" },
        .{ .id = "odd", .app = "claude", .sessions = &.{"agent-odd"}, .location = "moon" },
    };
    // An unnamed server's label is its pid: it reads like a local one.
    try t.expect(mergeReport(t.allocator, &roster, null, "ssh:hosta", &.{testReport("tmp-9", "77", &agents)}));
    try t.expectEqual(@as(usize, 1), roster.items.len);
    const a = &roster.items[0];
    try t.expectEqualStrings("route:hosta#tmp-9", a.host);
    try t.expectEqualStrings("mcp 77 on hosta", a.label());
    try t.expectEqualStrings("ssh:hosta", a.reached.?);
    // The unreadable location is skipped, never guessed.
    try t.expectEqual(@as(usize, 2), a.agents.items.len);
    try t.expectEqual(@as(usize, 2), a.sessions.items.len);
    const own = a.findSession("agent-claude-1").?;
    try t.expectEqualStrings("route:hosta#tmp-9", own.attachHost(a));
    try t.expect(own.host == null);
    const far = a.findSession("agent-claude-2").?;
    try t.expectEqualStrings("route:hosta/hostb", far.attachHost(a));
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("claude-2 (claude) on hostb via hosta", rowTitle(null, &buf, a, far));
    try t.expectEqual(@as(usize, 2), summarize(roster.items).terminal);
    // An unchanged report changes nothing; the server leaving drops it.
    try t.expect(!mergeReport(t.allocator, &roster, null, "ssh:hosta", &.{testReport("tmp-9", "77", &agents)}));
    try t.expect(mergeReport(t.allocator, &roster, null, "ssh:hosta", &.{}));
    try t.expectEqual(@as(usize, 0), roster.items.len);
}

test "two specs reaching one machine report its server once" {
    var roster: std.ArrayList(Assistant) = .empty;
    defer freeTestRoster(&roster);
    const reps = [_]mcp_registry.Report{testReport("hub", "hub", null)};
    try t.expect(mergeReport(t.allocator, &roster, null, "hosta", &reps));
    try t.expect(!mergeReport(t.allocator, &roster, null, "ssh:hosta", &reps));
    try t.expectEqual(@as(usize, 1), roster.items.len);
    try t.expectEqualStrings("hosta", roster.items[0].reached.?);
    try t.expectEqualStrings("hub on hosta", roster.items[0].label());
    // The second spec's empty report cannot drop the first one's server.
    try t.expect(!mergeReport(t.allocator, &roster, null, "ssh:hosta", &.{}));
    try t.expectEqual(@as(usize, 1), roster.items.len);
    // agents: null (an older server) contributes the server, no rows.
    try t.expectEqual(@as(usize, 0), roster.items[0].sessions.items.len);
}

test "an instance listing is the truth on its own daemon, agents elsewhere are added" {
    var roster: std.ArrayList(Assistant) = .empty;
    defer freeTestRoster(&roster);
    const agents = [_]mcp_registry.Agent{
        .{ .id = "claude-1", .app = "claude", .sessions = &.{"agent-claude-1"}, .location = "instance" },
        .{ .id = "claude-2", .app = "claude", .sessions = &.{"agent-claude-2"}, .location = "host:hostb" },
    };
    _ = mergeReport(t.allocator, &roster, null, "hosta", &.{testReport("tmp-9", "tmp-9", &agents)});
    const a = &roster.items[0];
    // A fresh listing without the instance agent's session (it ended)
    // and with a browser: the browser shows, the gone agent does not.
    const payload =
        \\{"sessions":[{"name":"web-1-ab","app":true},{"name":"old","exited":true}]}
    ;
    const parsed = try std.json.parseFromSlice(mux_cli.Welcome, std.heap.c_allocator, payload, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    a.listing = .{ .parsed = parsed, .browsers = try std.heap.c_allocator.alloc(webpresence.Metadata, 0) };
    a.rebuildRows(t.allocator);
    try t.expectEqual(@as(usize, 2), a.sessions.items.len);
    try t.expectEqual(Kind.web, a.findSession("web-1-ab").?.kind);
    try t.expect(a.findSession("agent-claude-1") == null);
    try t.expect(a.findSession("agent-claude-2").?.host != null);
}

test "local registry agents attach at the instance socket or the plain host" {
    var a: Assistant = .{
        .pid = 5,
        .mode = .isolated,
        .name = try t.allocator.dupe(u8, "mcp"),
        .detail = try t.allocator.dupe(u8, ""),
        .host = try t.allocator.dupe(u8, "sock:/run/x/mcp-tmp-5/mux.sock"),
    };
    defer a.deinit(t.allocator);
    const agents = [_]mcp_registry.Agent{
        .{ .id = "claude-1", .app = "claude", .sessions = &.{"agent-claude-1"}, .location = "instance" },
        .{ .id = "opencode-1", .app = "opencode", .sessions = &.{ "agent-opencode-1", "agent-opencode-1-server" }, .location = "host:build" },
    };
    try t.expect(a.setAgents(t.allocator, &agents));
    try t.expect(!a.setAgents(t.allocator, &agents));
    a.rebuildRows(t.allocator);
    try t.expectEqual(@as(usize, 3), a.sessions.items.len);
    try t.expectEqualStrings("sock:/run/x/mcp-tmp-5/mux.sock", a.findSession("agent-claude-1").?.attachHost(&a));
    try t.expectEqualStrings("build", a.findSession("agent-opencode-1-server").?.attachHost(&a));
    // null = a server predating published agents: none, and a change.
    try t.expect(a.setAgents(t.allocator, null));
    a.rebuildRows(t.allocator);
    try t.expectEqual(@as(usize, 0), a.sessions.items.len);
}

fn testAssistant(pid: c.pid_t, name: []const u8, host: []const u8) !Assistant {
    return .{
        .pid = pid,
        .mode = .isolated,
        .name = try t.allocator.dupe(u8, name),
        .detail = try t.allocator.dupe(u8, ""),
        .host = try t.allocator.dupe(u8, host),
    };
}

test "a sessionless engine is one browser row, by its kind and an empty name" {
    var a = try testAssistant(7, "hub", "sock:/x/mcp-hub/mux.sock");
    defer a.deinit(t.allocator);
    try t.expect(!a.usable());
    a.engine = .{};
    a.rebuildRows(t.allocator);
    a.rebuildRows(t.allocator);
    try t.expectEqual(@as(usize, 1), a.sessions.items.len);
    try t.expectEqual(Kind.web, a.findSession("").?.kind);
    try t.expectEqualStrings("Assistant browser", rowTitle(null, &.{}, &a, &a.sessions.items[0]));
    var counts: Counts = .{};
    for (a.sessions.items) |s| counts.add(s.kind);
    try t.expectEqual(@as(usize, 1), counts.web);
    a.engine = null;
    a.rebuildRows(t.allocator);
    try t.expect(!a.usable());
    try t.expect(engineEql(null, null));
    try t.expect(engineEql(webpresence.Metadata{}, webpresence.Metadata{}));
    try t.expect(!engineEql(webpresence.Metadata{}, null));
}

test "two servers sharing a name read apart by pid; one alone keeps its name" {
    var roster = [_]Assistant{
        try testAssistant(11, "claudehere", "sock:/r/mcp-tmp-11/mux.sock"),
        try testAssistant(12, "claudehere", "sock:/r/mcp-tmp-12/mux.sock"),
        try testAssistant(13, "sketerm", "sock:/r/mcp-tmp-13/mux.sock"),
    };
    defer for (&roster) |*r| r.deinit(t.allocator);
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("claudehere (pid 11)", headerName(&buf, &roster, &roster[0]));
    try t.expectEqualStrings("claudehere (pid 12)", headerName(&buf, &roster, &roster[1]));
    try t.expectEqualStrings("sketerm", headerName(&buf, &roster, &roster[2]));
}

test "instances without sessions collapse into one idle/unreachable line" {
    var roster = [_]Assistant{
        try testAssistant(1, "a", "sock:/r/a"),
        try testAssistant(2, "b", "sock:/r/b"),
        try testAssistant(3, "c", "sock:/r/c"),
        try testAssistant(4, "d", "sock:/r/d"),
    };
    defer for (&roster) |*r| r.deinit(t.allocator);
    var buf: [64]u8 = undefined;
    // Pending, idle and unreachable alike have nothing to act on.
    try t.expectEqualStrings("4 idle", restSummary(&buf, &roster));
    roster[0].reach = .idle;
    roster[1].reach = .failed;
    roster[1].noteFailure("box refused the route (bad_route): no");
    try roster[2].appendRow(t.allocator, "s", "", "", .terminal, 0, .{}, null, null);
    roster[2].reach = .ok;
    try t.expectEqualStrings("2 idle, 1 unreachable", restSummary(&buf, &roster));
    try t.expect(roster[2].usable());
    try t.expect(!roster[1].usable());
    var why: [224]u8 = undefined;
    try t.expectEqualStrings("unreachable: box refused the route (bad_route): no", roster[1].absence(&why));
    try t.expect(std.mem.startsWith(u8, roster[0].absence(&why), "idle:"));
    for (&roster) |*r| r.reach = .ok;
    roster[0].reach = .failed;
    roster[0].why_len = 0;
    try roster[1].appendRow(t.allocator, "s", "", "", .terminal, 0, .{}, null, null);
    try roster[3].appendRow(t.allocator, "s", "", "", .web, 0, .{}, null, null);
    try t.expectEqualStrings("1 unreachable", restSummary(&buf, &roster));
    roster[0].reach = .ok;
    try roster[0].appendRow(t.allocator, "s", "", "", .app, 0, .{}, null, null);
    try t.expectEqualStrings("", restSummary(&buf, &roster));
}

test "the tooltip carries the mode, the pid and why an instance is empty" {
    var a = try testAssistant(42, "claudehere", "sock:/r/mcp-tmp-42/mux.sock");
    defer a.deinit(t.allocator);
    a.reach = .idle;
    var buf: [512]u8 = undefined;
    const tip = instanceTip(null, &buf, &a);
    try t.expect(std.mem.indexOf(u8, tip, "isolated mode, pid 42, on this machine") != null);
    try t.expect(std.mem.indexOf(u8, tip, "idle:") != null);
}

test "action buttons are named by verb and row; the list caps at 60% of the window" {
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("Watch claude-1 (claude)", accessibleName(&buf, .watch, "claude-1 (claude)"));
    try t.expectEqualStrings("Take control", accessibleName(&buf, .control, ""));
    try t.expectEqualStrings("Show beside pane Login", accessibleName(&buf, .beside, "Login"));
    try t.expectEqual(@as(c_int, 600), listCap(1000));
    try t.expectEqual(@as(c_int, 480), listCap(0));
}

test "a session that went to another folder or program is news" {
    const old: mux_cli.SessionInfo = .{ .name = "s1", .title = "fish", .cwd = "/a", .program = "fish", .command = "fish -l" };
    var folder = old;
    folder.cwd = "/b";
    var program = old;
    program.program = "vim";
    var command = old;
    command.command = "vim notes";
    try t.expectEqual(rosterFingerprint(&.{old}), rosterFingerprint(&.{old}));
    for ([_]mux_cli.SessionInfo{ folder, program, command }) |new| try t.expect(rosterFingerprint(&.{old}) != rosterFingerprint(&.{new}));
}

test "a roster change keeps every row whose identity holds" {
    const shown = [_]RowKey{
        .{ .session = "web-1-ab", .attach_host = "sock:/r/a", .kind = .web },
        .{ .session = "agent-1", .attach_host = "sock:/r/a", .kind = .terminal },
        .{ .session = "gone", .attach_host = "sock:/r/a", .kind = .terminal },
        .{ .session = "launch-3", .attach_host = "sock:/r/a", .kind = .terminal },
    };
    // Reordered, one gone, one new, one whose kind changed (its buttons
    // differ, so it is a new row), and one placed on another host.
    const wanted = [_]RowKey{
        .{ .session = "agent-1", .attach_host = "sock:/r/a", .kind = .terminal },
        .{ .session = "web-1-ab", .attach_host = "sock:/r/a", .kind = .web },
        .{ .session = "launch-3", .attach_host = "sock:/r/a", .kind = .app },
        .{ .session = "new", .attach_host = "sock:/r/a", .kind = .terminal },
        .{ .session = "agent-1", .attach_host = "route:a/b", .kind = .terminal },
    };
    var kept: [wanted.len]?usize = undefined;
    var claimed: [shown.len]bool = undefined;
    matchIdentities(RowKey, &shown, &wanted, &kept, &claimed);
    try t.expectEqualSlices(?usize, &.{ 1, 0, null, null, null }, &kept);
    try t.expectEqualSlices(bool, &.{ true, true, false, false }, &claimed);
}

test "a duplicate identity keeps one row and gets a new one" {
    const shown = [_]SectionKey{.{ .host = "sock:/r/a" }};
    const wanted = [_]SectionKey{ .{ .host = "sock:/r/a" }, .{ .host = "sock:/r/a" } };
    var kept: [wanted.len]?usize = undefined;
    var claimed: [shown.len]bool = undefined;
    matchIdentities(SectionKey, &shown, &wanted, &kept, &claimed);
    try t.expectEqualSlices(?usize, &.{ 0, null }, &kept);
    try t.expectEqualSlices(bool, &.{true}, &claimed);
    // Nothing shown yet: every entry is new; nothing wanted: all are gone.
    var none_kept: [1]?usize = undefined;
    matchIdentities(SectionKey, &.{}, wanted[0..1], &none_kept, &.{});
    try t.expectEqual(@as(?usize, null), none_kept[0]);
    matchIdentities(SectionKey, &shown, &.{}, &.{}, &claimed);
    try t.expectEqualSlices(bool, &.{false}, &claimed);
}
