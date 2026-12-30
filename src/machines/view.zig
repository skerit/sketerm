//! What the overview says: every computer sketerm works with, how it is
//! doing, and its sessions under the names a person knows them by. Built from
//! each daemon's last answer, the memory (`memory.zig`) and the tabs that
//! show a session here.
//!
//! GTK-free, so the window and `sketerm mux list --all` say the same, and
//! both test roots check it. Everything returned lives in the caller's arena,
//! which has to outlive the inputs' strings too: they are borrowed.

const std = @import("std");
const clock = @import("../util/clock.zig");
const format = @import("../filebrowser/format.zig");
const hosts = @import("hosts.zig");
const memory = @import("memory.zig");
const mux_cli = @import("../ipc/mux_cli.zig");
const pathz = @import("../util/pathz.zig");
const pulse = @import("../mux/pulse.zig");
const reflect = @import("../util/reflect.zig");
const shellquote = @import("../util/shellquote.zig");
const sessname = @import("../mux/sessname.zig");
const vocab = @import("../agent/vocab.zig");

/// A computer's daemon as it was last asked.
pub const Asked = struct {
    /// As it is dialled; "" = this computer.
    host: []const u8,
    /// What its person calls it.
    label: []const u8,
    listing: ?*const mux_cli.Welcome = null,
    /// The last try got no answer.
    failed: bool = false,
    /// What others call that computer, which does not say it itself (`peers.fill`); "" = not known.
    called: []const u8 = "",
};

/// A session that has a tab here.
pub const Open = struct {
    host: []const u8,
    session: []const u8,
    origin_id: []const u8 = "",
    /// The tab's title, for "in tab …".
    tab: []const u8 = "",
    /// The caller's own number for it.
    token: u32 = 0,
    /// Only the shell under a file manager or a web page: nobody knows it
    /// is there, so it is no session to show.
    hidden: bool = false,
};

pub const State = enum {
    /// Its assistant waits for an answer.
    waiting,
    working,
    /// Something is written on its screen right now.
    busy,
    quiet,
    /// What ran in it was ended without anybody closing it, the session
    /// itself included unless `Row.alive`.
    lost,
    /// Its computer does not answer: this is how it was last seen.
    unseen,

    /// The order on screen; what needs a person comes first.
    fn rank(self: State) u8 {
        return switch (self) {
            .waiting => 0,
            .working => 1,
            .busy, .quiet, .unseen => 2,
            .lost => 3,
        };
    }
};

pub const Row = struct {
    /// What to call it.
    name: []const u8,
    /// What its person said its assistant works on; the name when it has no other.
    subject: []const u8 = "",
    /// What it says itself it is at; "" when that adds nothing to the two above.
    about: []const u8 = "",
    /// What its program writes in the title bar, which `about` may not be.
    doing: []const u8 = "",
    /// What its assistant is called among the others.
    alias: []const u8 = "",
    /// What that one says itself it is doing, which `about` may be, and how
    /// long ago it said so.
    note: []const u8 = "",
    note_age_ms: ?i64 = null,
    /// What it is at, in words (`moodOf`); "" = none in it, or not known.
    mood: []const u8 = "",
    /// The program or assistant in it; "" = only its shell, or not known.
    program: []const u8 = "",
    /// Its folder, with ~ for the home it is in.
    folder: []const u8 = "",
    state: State,
    /// How long it has been quiet, or when it was lost; 0 = not known.
    ms: i64 = 0,
    /// Lost to a crash of its computer's daemon, and not in a restart.
    crashed: bool = false,
    /// Lost with the window that showed it, and not in a restart.
    quit: bool = false,
    /// Its tab here (`Open.token`), and that tab's title.
    open: ?Place = null,
    /// Shown by another program or on another computer.
    elsewhere: bool = false,
    /// The applications that play sound in it, or "sound" when none says its
    /// name; "" = silence.
    playing: []const u8 = "",
    /// How full its assistant's context is.
    context_pct: ?u8 = null,
    /// A shell nobody named with nothing running in it: folded away.
    minor: bool = false,
    /// Its daemon has it: it can be shown, not only started again.
    alive: bool = false,

    // What to act on.
    session: []const u8,
    origin_id: []const u8 = "",
    cwd: []const u8 = "",
    /// Its shell is in another folder than `cwd` by now.
    strayed: bool = false,
    argv: []const []const u8 = &.{},
    command: []const u8 = "",
    assistant: []const u8 = "",
    conversation: []const u8 = "",
    /// The name a person gave it, as it is stored.
    title: []const u8 = "",
};

pub const Place = struct { token: u32, tab: []const u8 };

pub const Link = enum {
    answers,
    /// Not asked yet, or the first answer is still to come.
    asking,
    silent,
};

pub const Machine = struct {
    host: []const u8,
    label: []const u8,
    /// Its own name for itself; "" = not known.
    hostname: []const u8 = "",
    here: bool,
    link: Link,
    facts: ?mux_cli.Machine = null,
    /// When it last answered; 0 = never.
    seen_ms: i64 = 0,
    rows: []const Row = &.{},
    /// The sessions of applications with windows of their own.
    apps: []const App = &.{},

    pub fn count(self: *const Machine, state: State) usize {
        var n: usize = 0;
        for (self.rows) |r| n += @intFromBool(r.state == state);
        return n;
    }

    pub fn minorCount(self: *const Machine) usize {
        var n: usize = 0;
        for (self.rows) |r| n += @intFromBool(r.minor);
        return n;
    }
};

/// A session that runs an application with windows of its own.
pub const App = struct {
    name: []const u8,
    session: []const u8,
    origin_id: []const u8,
    playing: []const u8 = "",
};

/// Everything there is to show. `asked` in order of preference: of two ways
/// to dial one computer the first stands for it.
pub fn build(arena: std.mem.Allocator, asked: []const Asked, remembered: []const *const memory.Machine, open: []const Open) error{OutOfMemory}![]const Machine {
    var out: std.ArrayList(Machine) = .empty;
    for (asked) |*a| {
        if (sameAsEarlier(out.items, a)) continue;
        const known: ?*const memory.Machine = for (remembered) |m| {
            if (hosts.same(m.host, a.host)) break m;
        } else null;
        try out.append(arena, try machineOf(arena, a, known, open));
    }
    std.sort.insertion(Machine, out.items, {}, machineBefore);
    return out.items;
}

/// `value` with every string and list it points at copied into the arena, so
/// that it outlives what it was built from.
pub fn owned(arena: std.mem.Allocator, value: anytype) error{OutOfMemory}!@TypeOf(value) {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (p.size != .slice) @compileError("no copy of " ++ @typeName(T));
            const out = try arena.alloc(p.child, value.len);
            for (out, value) |*to, from| to.* = try owned(arena, from);
            return out;
        },
        .optional => return if (value) |v| try owned(arena, v) else null,
        .@"struct" => {
            var out = value;
            inline for (reflect.fields(T)) |f| @field(out, f.name) = try owned(arena, @field(value, f.name));
            return out;
        },
        else => return value,
    }
}

fn machineBefore(_: void, a: Machine, b: Machine) bool {
    if (a.here != b.here) return a.here;
    return std.ascii.lessThanIgnoreCase(a.label, b.label);
}

/// Whether `a` is on the list already: under the same address, or because
/// its daemon answered under another one (the same computer, with the same
/// daemon started at the same moment).
fn sameAsEarlier(earlier: []const Machine, a: *const Asked) bool {
    for (earlier) |*m| if (hosts.same(m.host, a.host)) return true;
    const facts = (a.listing orelse return false).machine orelse return false;
    const start = facts.daemon_ms orelse return false;
    if (facts.hostname.len == 0) return false;
    for (earlier) |*m| {
        const f = m.facts orelse continue;
        if (f.daemon_ms != null and f.daemon_ms.? == start and std.mem.eql(u8, f.hostname, facts.hostname)) return true;
    }
    return false;
}

fn machineOf(arena: std.mem.Allocator, a: *const Asked, known: ?*const memory.Machine, open: []const Open) error{OutOfMemory}!Machine {
    const answered = a.listing != null and !a.failed;
    const facts = if (a.listing) |w| w.machine else null;
    const hostname = if (facts) |f| f.hostname else if (known) |k| (if (k.hostname.len > 0) k.hostname else a.called) else a.called;
    var m: Machine = .{
        .host = a.host,
        .label = hosts.nameOver(a.label, a.host, hostname),
        .hostname = hostname,
        .here = a.host.len == 0,
        .link = if (answered) .answers else if (a.failed) .silent else .asking,
        .facts = if (answered) facts else null,
        .seen_ms = if (known) |k| k.seen_ms else 0,
    };
    const names: Names = .{ .label = m.label, .host = hosts.hostPart(a.host), .hostname = hostname };
    var rows: std.ArrayList(Row) = .empty;
    var apps: std.ArrayList(App) = .empty;
    const tells = if (a.listing) |w| w.machine != null else false;
    if (answered) for (a.listing.?.sessions) |*s| {
        if (s.exited) continue;
        if (s.app) {
            try apps.append(arena, .{ .name = appName(s), .session = s.name, .origin_id = s.origin_id, .playing = try playingIn(arena, s) });
        } else try rows.append(arena, try liveRow(arena, s, &names, m.here, known, tells));
    };
    m.apps = apps.items;
    if (known) |k| for (k.sessions) |*s| {
        if (answered and (s.lost_ms == 0 or s.back)) continue;
        try rows.append(arena, try rememberedRow(arena, s, &names));
    };
    var kept: usize = 0;
    for (rows.items) |*r| {
        const place: ?*const Open = for (open) |*o| {
            const same = if (o.origin_id.len > 0 and r.origin_id.len > 0)
                std.mem.eql(u8, o.origin_id, r.origin_id)
            else
                hosts.same(o.host, a.host) and std.mem.eql(u8, o.session, r.session);
            if (same and (!answered or r.alive)) break o;
        } else null;
        if (place) |o| {
            if (o.hidden) continue;
            r.open = .{ .token = o.token, .tab = o.tab };
            r.elsewhere = false;
        }
        rows.items[kept] = r.*;
        kept += 1;
    }
    rows.shrinkRetainingCapacity(kept);
    std.sort.insertion(Row, rows.items, {}, rowBefore);
    m.rows = rows.items;
    return m;
}

/// What to call an application's session: its title, else the program it was
/// started with.
fn appName(s: *const mux_cli.SessionInfo) []const u8 {
    if (s.user_title.len > 0) return s.user_title;
    const title = memory.plainTitle(s.title);
    if (title.len > 0) return title;
    if (s.argv.len == 0) return s.name;
    // The launcher hands its command line to a shell.
    const line = if (s.argv.len == 3 and std.mem.eql(u8, s.argv[1], "-c")) s.argv[2] else s.argv[0];
    var words = std.mem.tokenizeScalar(u8, line, ' ');
    return pathz.baseName(words.next() orelse return s.name);
}

fn rowBefore(_: void, a: Row, b: Row) bool {
    if (a.minor != b.minor) return b.minor;
    if (a.state.rank() != b.state.rank()) return a.state.rank() < b.state.rank();
    if (a.state == .lost and a.ms != b.ms) return a.ms > b.ms;
    if (!std.ascii.eqlIgnoreCase(a.name, b.name)) return std.ascii.lessThanIgnoreCase(a.name, b.name);
    if (!std.mem.eql(u8, a.folder, b.folder)) return std.mem.lessThan(u8, a.folder, b.folder);
    return std.mem.lessThan(u8, a.session, b.session);
}

/// Output this recent counts as "right now".
const BUSY_MS: i64 = 5000;

/// With `tells`, its daemon is one that lists the assistants in its sessions.
fn liveRow(arena: std.mem.Allocator, s: *const mux_cli.SessionInfo, names: *const Names, here: bool, known: ?*const memory.Machine, tells: bool) error{OutOfMemory}!Row {
    const before: ?*const memory.Session = if (known) |k| for (k.sessions) |*b| {
        if (std.mem.eql(u8, b.name, s.name) and (b.lost_ms == 0 or b.back)) break b;
    } else null else null;
    // What ran in this empty shell before a restart.
    if (before) |b| if (b.back and s.program.len == 0 and s.assistant == null) {
        var row = try rememberedRow(arena, b, names);
        row.origin_id = s.origin_id;
        row.alive = true;
        row.elsewhere = s.viewerCount() > 0;
        row.playing = try playingIn(arena, s);
        row.strayed = s.cwd.len > 0 and !std.mem.eql(u8, s.cwd, b.cwd);
        return row;
    };
    // An older daemon does not know the name a tab here gave it.
    const title = if (s.user_title.len > 0) s.user_title else if (before) |b| b.title else "";
    const attention: ?vocab.Attention = if (s.assistant) |*x|
        (std.meta.stringToEnum(vocab.PeerState, x.state) orelse vocab.PeerState.unknown).attention()
    else
        null;
    const state: State = if (attention) |at| switch (at) {
        .needs_input => .waiting,
        .working => .working,
        .idle => .quiet,
        .lost => if (s.idle_ms < BUSY_MS) .busy else .quiet,
    } else if (s.program.len > 0 and s.idle_ms < BUSY_MS) .busy else .quiet;
    const assistant = if (s.assistant) |*x| memory.assistantName(x.app) else "";
    const program = if (assistant.len > 0) assistant else s.program;
    const last: ?*const memory.Session = if (s.assistant == null and !tells) before else null;
    const text = describe(.{
        .title = title,
        .session = s.name,
        .subject = if (s.assistant) |*x| x.subject else if (last) |b| b.subject else "",
        .note = if (s.assistant) |*x| x.note else "",
        .doing = memory.plainTitle(s.title),
        .program = program,
        .command = s.command,
        .cwd = s.cwd,
    }, names);
    return .{
        .name = text.name,
        .subject = text.subject,
        .about = text.about,
        .doing = text.doing,
        .alias = if (s.assistant) |*x| x.alias else if (last) |b| b.alias else "",
        .note = if (s.assistant) |*x| x.note else "",
        .note_age_ms = if (s.assistant) |*x| x.note_age_ms else null,
        .mood = if (s.assistant) |*x| moodOf(x.state) else "",
        .program = program,
        .folder = try folderOf(arena, s.cwd),
        .state = state,
        .ms = if (state == .quiet) s.idle_ms else 0,
        .elsewhere = s.viewerCount() > 0,
        .playing = try playingIn(arena, s),
        .context_pct = if (s.assistant) |*x| x.context_pct else null,
        .minor = program.len == 0 and title.len == 0 and text.subject.len == 0 and sessname.isMinted(s.name) and (here or s.started_ms != 0),
        .alive = true,
        .session = s.name,
        .origin_id = s.origin_id,
        .cwd = s.cwd,
        .argv = s.argv,
        .command = s.command,
        .assistant = assistant,
        .conversation = if (s.assistant) |*x| x.conversation else "",
        .title = title,
    };
}

/// What a row calls session `s` of this computer, whose daemon said
/// `listing`, for another list that names it.
pub fn nameHere(arena: std.mem.Allocator, listing: *const mux_cli.Welcome, known: ?*const memory.Machine, s: *const mux_cli.SessionInfo) error{OutOfMemory}![]const u8 {
    if (s.app) return appName(s);
    const names: Names = .{ .label = "", .host = "", .hostname = if (listing.machine) |f| f.hostname else "" };
    return (try liveRow(arena, s, &names, true, known, listing.machine != null)).name;
}

/// The state of an assistant for a person; "" for one that says nothing, and
/// for a word a later daemon has.
fn moodOf(state: []const u8) []const u8 {
    return switch (std.meta.stringToEnum(vocab.PeerState, state) orelse return "") {
        .starting => "Starting",
        .working => "Working",
        .idle => "Idle",
        .waiting_user => "Waits for you",
        .unknown, .gone => "",
    };
}

fn rememberedRow(arena: std.mem.Allocator, s: *const memory.Session, names: *const Names) error{OutOfMemory}!Row {
    const program = if (s.assistant.len > 0) s.assistant else s.program;
    const text = describe(.{
        .title = s.title,
        .session = s.name,
        .subject = s.subject,
        .doing = s.doing,
        .program = program,
        .command = s.command,
        .cwd = s.cwd,
    }, names);
    return .{
        .name = text.name,
        .subject = text.subject,
        .about = text.about,
        .doing = text.doing,
        .alias = s.alias,
        .program = program,
        .folder = try folderOf(arena, s.cwd),
        .state = if (s.lost_ms != 0) .lost else .unseen,
        .ms = s.lost_ms,
        .quit = s.quit,
        .crashed = s.crashed,
        .session = s.name,
        .origin_id = s.origin_id,
        .cwd = s.cwd,
        .argv = s.argv,
        .command = s.command,
        .assistant = s.assistant,
        .conversation = s.conversation,
        .title = s.title,
    };
}

fn playingIn(arena: std.mem.Allocator, s: *const mux_cli.SessionInfo) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s.audio_streams, 0..) |info, i| {
        const name = soundName(info) orelse continue;
        const again = for (s.audio_streams[0..i]) |before| {
            if (std.mem.eql(u8, soundName(before) orelse continue, name)) break true;
        } else false;
        if (again) continue;
        if (out.items.len > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, name);
    }
    return if (out.items.len > 0) out.items else if (s.audio) "sound" else "";
}

/// What a stream that is heard right now belongs to; null for a silent or a
/// nameless one.
fn soundName(info: pulse.AudioInfo) ?[]const u8 {
    if (!info.running) return null;
    if (info.application.len > 0) return info.application;
    return if (info.binary.len > 0) pathz.baseName(info.binary) else null;
}

/// What a computer is called, to leave it out of names on its own list.
const Names = struct { label: []const u8, host: []const u8, hostname: []const u8 };

const Known = struct {
    title: []const u8,
    session: []const u8,
    subject: []const u8 = "",
    note: []const u8 = "",
    doing: []const u8,
    program: []const u8,
    command: []const u8 = "",
    cwd: []const u8,
};

/// The name a person would recognise, and what else is known of its work.
/// A note never names a session: it changes all day.
fn describe(k: Known, names: *const Names) struct { name: []const u8, subject: []const u8, about: []const u8, doing: []const u8 } {
    // A shell writes its folder and its computer in the title bar.
    const doing = if (k.program.len > 0 and !isPlaceTitle(k.doing) and !isShellTitle(k.doing, k.program, k.command) and !isJustProgram(k.doing, k.program)) k.doing else "";
    const subject = ownName(k.subject, names);
    const given = ownName(k.title, names);
    const goes_by: sessname.Known = .{ .title = given, .name = k.session, .subject = subject, .program = doing };
    const name = if (sessname.called(goes_by)) |by| switch (by) {
        .name => ownName(k.session, names),
        inline else => |b| @field(goes_by, @tagName(b)),
    } else if (lastFolder(k.cwd).len > 0)
        lastFolder(k.cwd)
    else
        k.session;
    const says = if (k.note.len > 0) k.note else doing;
    const known = std.ascii.eqlIgnoreCase(says, name) or std.ascii.eqlIgnoreCase(says, subject);
    return .{ .name = name, .subject = subject, .about = if (known) "" else says, .doing = doing };
}

/// "Login @ box" in box's own list is "Login".
fn ownName(title: []const u8, names: *const Names) []const u8 {
    const text = memory.plainTitle(title);
    const at = std.mem.lastIndexOf(u8, text, " @ ") orelse return text;
    const place = std.mem.trim(u8, text[at + 3 ..], " ");
    inline for (.{ "label", "host", "hostname" }) |field| {
        if (at > 0 and std.ascii.eqlIgnoreCase(place, @field(names, field))) return text[0..at];
    }
    return text;
}

/// A title a shell sets: "~/src", "/var/log", "me@box:~/src", "me@box: ~".
fn isPlaceTitle(title: []const u8) bool {
    if (title.len == 0) return true;
    if (title[0] == '~' or title[0] == '/') return std.mem.indexOfScalar(u8, title, ' ') == null;
    const at = std.mem.indexOfScalar(u8, title, '@') orelse return false;
    const colon = std.mem.indexOfScalarPos(u8, title, at, ':') orelse return false;
    return std.mem.indexOfScalar(u8, title[0..colon], ' ') == null;
}

/// What a shell writes for the command it runs: "[box] npm run dev ~/shop",
/// the command cut short and its folder abbreviated (fish), or the command
/// alone.
fn isShellTitle(title: []const u8, program: []const u8, command: []const u8) bool {
    var text = title;
    if (std.mem.startsWith(u8, text, "[")) if (std.mem.indexOf(u8, text, "] ")) |end| {
        text = text[end + 2 ..];
    };
    if (command.len > 0 and std.mem.eql(u8, text, command)) return true;
    const at = std.mem.lastIndexOfScalar(u8, text, ' ') orelse return false;
    const said = text[0..at];
    if (at + 1 >= text.len or (text[at + 1] != '~' and text[at + 1] != '/')) return false;
    return std.mem.startsWith(u8, command, said) or std.mem.startsWith(u8, said, program);
}

/// "claude", or "Claude Code" for claude: the program naming itself.
fn isJustProgram(title: []const u8, program: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(title, program)) return true;
    return std.ascii.startsWithIgnoreCase(title, program) and std.mem.count(u8, title, " ") <= 1 and
        title.len <= program.len + 5;
}

fn lastFolder(cwd: []const u8) []const u8 {
    if (homeOf(cwd)) |home| if (cwd.len == home.len) return "~";
    return pathz.baseName(cwd);
}

/// The home folder `cwd` is in, going by where homes are: another
/// computer's is not known here.
fn homeOf(cwd: []const u8) ?[]const u8 {
    inline for (.{ "/home/", "/Users/" }) |root| {
        if (std.mem.startsWith(u8, cwd, root) and cwd.len > root.len) {
            const end = std.mem.indexOfScalarPos(u8, cwd, root.len, '/') orelse cwd.len;
            return cwd[0..end];
        }
    }
    if (std.mem.eql(u8, cwd, "/root") or std.mem.startsWith(u8, cwd, "/root/")) return "/root";
    return null;
}

/// The home folder on `m`, as far as its sessions show it; "" = none does.
pub fn homeOn(m: *const Machine) []const u8 {
    for (m.rows) |*r| if (homeOf(r.cwd)) |home| return home;
    return "";
}

fn folderOf(arena: std.mem.Allocator, cwd: []const u8) error{OutOfMemory}![]const u8 {
    const buf = try arena.alloc(u8, cwd.len + 1);
    return pathz.abbreviateHome(cwd, homeOf(cwd), buf);
}

// ── in words ─────────────────────────────────────────────────────

/// How a session is doing: "waiting for you", "quiet for 5 minutes",
/// "ended 2 hours ago".
pub fn stateText(buf: []u8, r: *const Row, now_ms: i64) []const u8 {
    var b: [48]u8 = undefined;
    return switch (r.state) {
        .waiting => "waiting for you",
        .working => "working",
        .busy => "busy",
        .quiet => if (r.ms < 90_000)
            "quiet"
        else
            std.fmt.bufPrint(buf, "quiet for {s}", .{clock.span(&b, r.ms, .long)}) catch "quiet",
        .lost => std.fmt.bufPrint(buf, "ended {s}", .{clock.ago(&b, now_ms, r.ms, .long)}) catch "ended",
        .unseen => "",
    };
}

/// How a computer is doing, in a few words: "Arch Linux, up 12 days",
/// "restarted 3 hours ago", "not reachable, last seen 2 days ago".
pub fn machineText(buf: []u8, m: *const Machine, now_ms: i64) []const u8 {
    var b: [48]u8 = undefined;
    switch (m.link) {
        .asking => return "connecting\u{2026}",
        .silent => {
            // Its sessions start with the first tab.
            if (m.here) return "sketerm is not running";
            if (m.seen_ms == 0) return "not reachable";
            return std.fmt.bufPrint(buf, "not reachable, last seen {s}", .{clock.ago(&b, now_ms, m.seen_ms, .long)}) catch "not reachable";
        },
        .answers => {},
    }
    const facts = m.facts orelse return "";
    const comma = if (facts.os.len > 0) ", " else "";
    const boot = facts.boot_ms orelse return facts.os;
    const up = now_ms - boot;
    if (up < 0) return facts.os;
    if (up < RECENT_RESTART_MS)
        return std.fmt.bufPrint(buf, "{s}{s}restarted {s}", .{ facts.os, comma, clock.ago(&b, now_ms, boot, .long) }) catch facts.os;
    return std.fmt.bufPrint(buf, "{s}{s}up {s}", .{ facts.os, comma, clock.span(&b, up, .long) }) catch facts.os;
}

/// A computer that started this recently says so.
pub const RECENT_RESTART_MS: i64 = 24 * 3600 * 1000;

pub const Level = enum { fine, high, full };

/// One of the gauges in a computer's heading.
pub const Meter = struct {
    label: []const u8,
    /// 0..1, how much is used.
    used: f64,
    text: []const u8,
    level: Level,
};

/// How busy and how full the computer is; what it does not say is left out.
pub fn meters(arena: std.mem.Allocator, f: *const mux_cli.Machine) error{OutOfMemory}![]const Meter {
    var out: std.ArrayList(Meter) = .empty;
    const cpu: ?f64 = if (f.cpu_pct) |p|
        @as(f64, @floatFromInt(p)) / 100
    else if (f.load_x100 != null and f.cores != null and f.cores.? > 0)
        @as(f64, @floatFromInt(f.load_x100.?[0])) / 100 / @as(f64, @floatFromInt(f.cores.?))
    else
        null;
    if (cpu) |raw| {
        const used = std.math.clamp(raw, 0, 1);
        try out.append(arena, .{
            .label = "Processor",
            .used = used,
            .text = try std.fmt.allocPrint(arena, "{d:.0}%", .{used * 100}),
            .level = if (used >= 0.9) .high else .fine,
        });
    }
    if (f.mem_total) |total| if (f.mem_available) |free| if (total > 0) {
        const used = share(total, free);
        try out.append(arena, .{
            .label = "Memory",
            .used = used,
            .text = try std.fmt.allocPrint(arena, "{s} of {s}", .{ try size(arena, total -| free), try size(arena, total) }),
            .level = if (used >= 0.95) .full else if (used >= 0.85) .high else .fine,
        });
    };
    if (f.disk_total) |total| if (f.disk_free) |free| if (total > 0) {
        const used = share(total, free);
        try out.append(arena, .{
            .label = "Disk",
            .used = used,
            .text = try std.fmt.allocPrint(arena, "{s} free", .{try size(arena, free)}),
            .level = if (used >= 0.97) .full else if (used >= 0.9) .high else .fine,
        });
    };
    return out.items;
}

fn share(total: u64, free: u64) f64 {
    return 1 - @as(f64, @floatFromInt(@min(free, total))) / @as(f64, @floatFromInt(total));
}

fn size(arena: std.mem.Allocator, bytes: u64) error{OutOfMemory}![]const u8 {
    var buf: [48:0]u8 = undefined;
    return arena.dupe(u8, format.fmtSize(&buf, bytes));
}

/// What sketerm knows of a computer from a terminal that runs on it.
pub const Contact = struct {
    /// The connection of a session there is up.
    up: bool,
    /// That connection can be asked about the whole computer.
    asks: bool,
    /// A session there is on a daemon that does not know that question.
    old: bool = false,
    /// The last question got no answer: over that connection when it can be
    /// asked, else from whoever dialled.
    failed: bool = false,
    /// Its last answer is recent enough to be how it is now.
    fresh: bool = false,
    /// What it said last, if anything since sketerm was started.
    facts: ?mux_cli.Machine = null,
    /// When it last answered; 0 = never.
    seen_ms: i64 = 0,

    fn link(self: *const Contact) Link {
        if (self.asks) return if (self.failed) .silent else if (self.fresh) .answers else .asking;
        return if (self.up or (self.fresh and !self.failed)) .answers else .silent;
    }
};

/// One computer in short, for the label of a terminal on it.
pub const Brief = struct {
    link: Link,
    /// `machineText`; "" = nothing to say.
    line: []const u8 = "",
    ip: []const u8 = "",
    meters: []const Meter = &.{},
    /// `ip` and `meters` are what it said when it was last seen.
    old: bool = false,
    /// Its daemon is too old to say how it is doing.
    mute: bool = false,
};

/// Everything returned borrows from `of.facts` or lives in the arena.
pub fn brief(arena: std.mem.Allocator, of: *const Contact, now_ms: i64) error{OutOfMemory}!Brief {
    const link = of.link();
    const facts: ?mux_cli.Machine = switch (link) {
        .answers => if (of.fresh) of.facts else null,
        .silent => of.facts,
        .asking => null,
    };
    const m: Machine = .{ .host = "", .label = "", .here = false, .link = link, .facts = facts, .seen_ms = of.seen_ms };
    return .{
        .link = link,
        .line = machineText(try arena.alloc(u8, 400), &m, now_ms),
        .ip = if (facts) |f| f.ip else "",
        .meters = if (facts) |*f| try meters(arena, f) else &.{},
        .old = link == .silent,
        .mute = link == .answers and of.facts == null and (of.old or of.fresh),
    };
}

/// The words a search finds a session by, its computer's included.
pub fn haystack(arena: std.mem.Allocator, m: *const Machine, r: *const Row, now_ms: i64) error{OutOfMemory}![]const u8 {
    var buf: [96]u8 = undefined;
    return std.mem.join(arena, " ", &.{
        r.name,                        r.title,
        r.subject,                     r.alias,
        r.about,                       r.doing,
        r.program,                     r.command,
        r.folder,                      r.cwd,
        r.session,                     m.label,
        hosts.hostPart(m.host),        m.hostname,
        stateText(&buf, r, now_ms),    r.playing,
        if (r.open) |o| o.tab else "", if (r.playing.len > 0) "playing" else "",
    });
}

// ── starting again ───────────────────────────────────────────────

/// How an assistant goes on with a conversation.
const Resume = struct {
    app: []const u8,
    /// Options that name the conversation, the first being the one written.
    by_id: []const []const u8,
    /// Options that take the last one in the folder.
    latest: []const []const u8,
};

const RESUMES = [_]Resume{
    .{ .app = "claude", .by_id = &.{ "--resume", "-r" }, .latest = &.{ "--continue", "-c" } },
    .{ .app = "opencode", .by_id = &.{ "--session", "-s" }, .latest = &.{ "--continue", "-c" } },
};

/// What to type into a session that is started again so that its program
/// goes on; "" = nothing. Nothing runs until its person presses Enter.
///
/// The line they typed themselves comes first: it may go through a wrapper
/// or an alias of theirs. An assistant's gets the conversation it had, since
/// "the last one in this folder" is another one as soon as two worked there.
pub fn resumeLine(arena: std.mem.Allocator, r: *const Row) error{OutOfMemory}![]const u8 {
    const line = try commandAgain(arena, r);
    if (line.len == 0 or !r.strayed) return line;
    return std.fmt.allocPrint(arena, "cd {s} && {s}", .{ shellquote.quoted(arena, r.cwd) catch return error.OutOfMemory, line });
}

fn commandAgain(arena: std.mem.Allocator, r: *const Row) error{OutOfMemory}![]const u8 {
    const typed = std.mem.trim(u8, r.command, " \t\n");
    const how: *const Resume = for (&RESUMES) |*x| {
        if (std.mem.eql(u8, x.app, r.assistant)) break x;
    } else return typed;
    const starts = opens(typed);
    if (typed.len == 0 or starts == .shell) return if (r.conversation.len > 0)
        std.mem.join(arena, " ", &.{ how.app, how.by_id[0], r.conversation })
    else
        std.mem.join(arena, " ", &.{ how.app, how.latest[0] });
    // More than one plain command: where its options go is a guess.
    if (starts == .elsewhere or std.mem.indexOfAny(u8, typed, "|<>\n") != null or typed[typed.len - 1] == '&') return typed;

    var words: std.ArrayList([]const u8) = .empty;
    var named = false;
    var it: Words = .{ .line = typed };
    while (it.next()) |word| {
        if (among(how.latest, word)) continue;
        if (among(how.by_id, optionName(word))) {
            named = true;
            if (r.conversation.len > 0) {
                // Its old value goes with it.
                if (optionName(word).len == word.len) if (it.peek()) |value| if (value[0] != '-') {
                    _ = it.next();
                };
                continue;
            }
        }
        // A prompt was asked once.
        const last = it.peek() == null;
        const value = words.items.len > 0 and words.items[words.items.len - 1][0] == '-';
        if (last and words.items.len > 0 and !value and isQuoted(word)) continue;
        try words.append(arena, word);
    }
    if (r.conversation.len > 0) {
        try words.appendSlice(arena, &.{ how.by_id[0], r.conversation });
    } else if (!named) try words.append(arena, how.latest[0]);
    return std.mem.join(arena, " ", words.items);
}

/// What a typed line leads to: a program by itself, one more shell here
/// (the assistant was started in that one, so its options are not this
/// line's), or a shell in another place.
const Opens = enum { program, shell, elsewhere };

const SHELLS = [_][]const u8{ "sh", "bash", "zsh", "fish", "dash", "ksh", "nu", "xonsh", "tmux", "screen", "zellij" };
const ELSEWHERE = [_][]const u8{ "ssh", "mosh", "et", "su", "machinectl", "docker", "podman", "distrobox", "toolbox", "nix-shell" };
/// Words that stand before a command and leave it what it is.
const BEFORE = [_][]const u8{ "exec", "env", "command", "time", "nohup", "nice", "sudo", "doas", "and", "or", "begin" };

fn opens(line: []const u8) Opens {
    var found: Opens = .program;
    var first = true;
    var it: Words = .{ .line = line };
    while (it.next()) |word| {
        const name = std.fs.path.basename(std.mem.trimEnd(u8, word, ";"));
        if (first and !among(&BEFORE, name)) {
            // `sudo -i` has no command: it is a shell of somebody else.
            if (word[0] == '-') return .elsewhere;
            if (std.mem.indexOfScalar(u8, word, '=') == null) {
                found = if (among(&SHELLS, name)) .shell else if (among(&ELSEWHERE, name)) .elsewhere else .program;
                first = false;
            }
        }
        if (word[word.len - 1] == ';' or std.mem.eql(u8, word, "&&") or std.mem.eql(u8, word, "||")) first = true;
    }
    return found;
}

fn among(options: []const []const u8, word: []const u8) bool {
    for (options) |o| if (std.mem.eql(u8, o, word)) return true;
    return false;
}

/// "--resume" of "--resume=0f3a".
fn optionName(word: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, word, "--")) word[0 .. std.mem.indexOfScalar(u8, word, '=') orelse word.len] else word;
}

fn isQuoted(word: []const u8) bool {
    return (word[0] == '"' or word[0] == '\'') and std.mem.indexOfScalar(u8, word, ' ') != null;
}

/// The words of a command line as they are written, quotes included.
const Words = struct {
    line: []const u8,
    at: usize = 0,

    fn next(self: *Words) ?[]const u8 {
        while (self.at < self.line.len and self.line[self.at] == ' ') self.at += 1;
        const start = self.at;
        var quote: u8 = 0;
        while (self.at < self.line.len) : (self.at += 1) {
            const ch = self.line[self.at];
            if (quote != 0) {
                if (ch == '\\' and quote == '"' and self.at + 1 < self.line.len) self.at += 1 else if (ch == quote) quote = 0;
            } else switch (ch) {
                ' ' => break,
                '\\' => if (self.at + 1 < self.line.len) {
                    self.at += 1;
                },
                '"', '\'' => quote = ch,
                else => {},
            }
        }
        return if (self.at > start) self.line[start..self.at] else null;
    }

    fn peek(self: *const Words) ?[]const u8 {
        var ahead = self.*;
        return ahead.next();
    }
};

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;
const HOUR: i64 = 3600 * 1000;
const DAY: i64 = 24 * HOUR;

fn rowNamed(m: *const Machine, name: []const u8) ?*const Row {
    for (m.rows) |*r| if (std.mem.eql(u8, r.name, name)) return r;
    return null;
}

test "each computer lists its sessions under the names their person knows" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var streams = [_]pulse.AudioInfo{
        .{ .application = "Bell", .running = true },
        .{ .application = "Bell", .running = true },
        .{ .binary = "/usr/bin/mpv", .running = true },
        .{ .application = "Off" },
    };
    var sessions = [_]mux_cli.SessionInfo{
        .{ .name = "s7-1", .user_title = "Magpie @ Box", .cwd = "/home/me/magpie", .program = "claude", .title = "\u{25d0} Speed up the index", .command = "cc magpie", .assistant = .{ .app = "claude", .state = "waiting_user", .context_pct = 40, .conversation = "0f3a" } },
        .{ .name = "s7-2", .cwd = "/home/me/notes", .title = "me@box:~/notes", .started_ms = 5, .idle_ms = 3 * HOUR },
        .{ .name = "logs", .cwd = "/var/log", .program = "journalctl", .title = "journalctl", .idle_ms = 100, .viewers = 1, .audio = true, .audio_streams = &streams },
        .{ .name = "s7-3", .cwd = "/home/me/web", .assistant = .{ .app = "claude", .state = "working", .subject = "New front page" }, .title = "Claude Code" },
        .{ .name = "s7-4", .cwd = "/home/me", .program = "htop", .title = "htop", .idle_ms = 2 * HOUR },
        .{ .name = "gimp", .app = true, .title = "Drawing", .audio = true },
        .{ .name = "s1-9", .app = true, .argv = &.{ "/bin/sh", "-c", "/usr/bin/gnome-calculator --solve 1+1" } },
        .{ .name = "over", .exited = true },
        .{ .name = "s7-9", .cwd = "/home/me" },
    };
    const listing: mux_cli.Welcome = .{ .sessions = &sessions, .machine = .{ .hostname = "box", .os = "Arch Linux", .boot_ms = 10 * DAY, .daemon_ms = 10 * DAY } };
    const asked = [_]Asked{.{ .host = "ssh:me@box.lan", .label = "Box", .listing = &listing }};
    const open = [_]Open{
        .{ .host = "me@box.lan", .session = "logs", .tab = "Logs", .token = 9 },
        // The shell under a file manager's tab.
        .{ .host = "me@box.lan", .session = "s7-9", .hidden = true },
    };
    const ms = try build(arena, &asked, &.{}, &open);
    try t.expectEqual(@as(usize, 1), ms.len);
    const m = &ms[0];
    try t.expectEqual(@as(usize, 5), m.rows.len);

    try t.expectEqual(@as(usize, 2), m.apps.len);
    try t.expectEqualStrings("gnome-calculator", m.apps[1].name);
    try t.expectEqualStrings("Drawing", m.apps[0].name);
    try t.expectEqualStrings("sound", m.apps[0].playing);

    // What waits for a person is on top, a nameless idle shell at the end.
    try t.expectEqualStrings("Magpie", m.rows[0].name);
    try t.expectEqualStrings("Speed up the index", m.rows[0].about);
    try t.expectEqualStrings("~/magpie", m.rows[0].folder);
    try t.expectEqual(State.waiting, m.rows[0].state);
    try t.expectEqual(@as(?u8, 40), m.rows[0].context_pct);
    try t.expectEqualStrings("cc magpie --resume 0f3a", try resumeLine(arena, &m.rows[0]));
    // Its subject names it, "Claude Code" says nothing.
    try t.expectEqualStrings("New front page", m.rows[1].name);
    try t.expectEqualStrings("New front page", m.rows[1].subject);
    try t.expectEqualStrings("", m.rows[1].about);
    try t.expectEqual(State.working, m.rows[1].state);
    try t.expect(m.rows[4].minor);
    try t.expectEqualStrings("notes", m.rows[4].name);
    try t.expectEqual(@as(usize, 1), m.minorCount());
    try t.expectEqualStrings("/home/me", homeOn(m));

    const logs = rowNamed(m, "logs").?;
    try t.expectEqual(@as(u32, 9), logs.open.?.token);
    try t.expect(!logs.elsewhere);
    try t.expectEqual(State.busy, logs.state);
    try t.expectEqualStrings("Bell, mpv", logs.playing);
    const htop = rowNamed(m, "~").?;
    try t.expectEqualStrings("htop", htop.program);
    try t.expectEqual(State.quiet, htop.state);

    // A copy stands on its own.
    var second: std.heap.ArenaAllocator = .init(t.allocator);
    defer second.deinit();
    const copy = try owned(second.allocator(), ms);
    try t.expect(copy[0].rows[0].name.ptr != m.rows[0].name.ptr);
    try t.expectEqualStrings("Magpie", copy[0].rows[0].name);
    try t.expectEqualStrings("Arch Linux", copy[0].facts.?.os);
    try t.expectEqualStrings("Logs", rowNamed(&copy[0], "logs").?.open.?.tab);

    var buf: [96]u8 = undefined;
    try t.expectEqualStrings("waiting for you", stateText(&buf, &m.rows[0], 0));
    try t.expectEqualStrings("quiet for 2 hours", stateText(&buf, htop, 0));
    try t.expectEqualStrings("Arch Linux, up 10 days", machineText(&buf, m, 20 * DAY));
    try t.expectEqualStrings("Arch Linux, restarted 3 hours ago", machineText(&buf, m, 10 * DAY + 3 * HOUR));
}

test "an assistant's subject is shown and found, whatever else names its session" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sessions = [_]mux_cli.SessionInfo{
        .{ .name = "s1-1", .cwd = "/home/me/work", .title = "\u{2733} Fix the header", .assistant = .{ .app = "claude", .subject = "Blog", .alias = "blog", .note = "writing tests" } },
        .{ .name = "s1-2", .cwd = "/home/me/work", .user_title = "Shop", .title = "Claude Code", .assistant = .{ .app = "claude", .subject = "Checkout @ Box", .alias = "checkout" } },
        .{ .name = "s1-3", .cwd = "/home/me/docs", .title = "Claude Code", .assistant = .{ .app = "claude", .alias = "docs-1", .note = "reading" } },
    };
    const listing: mux_cli.Welcome = .{ .sessions = &sessions, .machine = .{ .hostname = "box" } };
    const m = (try build(arena, &.{.{ .host = "me@10.0.0.5", .label = "me@10.0.0.5", .listing = &listing }}, &.{}, &.{}))[0];
    // A note is news of the hour, and no name.
    const blog = rowNamed(&m, "Blog").?;
    try t.expectEqualStrings("writing tests", blog.about);
    try t.expectEqualStrings("Checkout", rowNamed(&m, "Shop").?.subject);
    try t.expectEqualStrings("reading", rowNamed(&m, "docs").?.about);
    const Search = struct { row: []const u8, words: []const []const u8 };
    for ([_]Search{
        .{ .row = "Blog", .words = &.{ "blog", "writing tests", "Fix the header", "s1-1", "claude", "box", "10.0.0.5" } },
        .{ .row = "Shop", .words = &.{ "Shop", "Checkout", "checkout", "~/work" } },
        .{ .row = "docs", .words = &.{ "docs-1", "reading" } },
    }) |case| {
        const words = try haystack(arena, &m, rowNamed(&m, case.row).?, 0);
        for (case.words) |w| try t.expect(std.mem.indexOf(u8, words, w) != null);
    }
}

test "an older daemon's session keeps the subject it was last known by" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ran = [_]memory.Session{
        .{ .name = "s1-1", .subject = "Blog", .alias = "blog", .cwd = "/home/me/work" },
        .{ .name = "s1-2", .subject = "Shop", .cwd = "/home/me/shop", .lost_ms = DAY },
    };
    const box: memory.Machine = .{ .host = "me@10.0.0.5", .seen_ms = DAY, .sessions = &ran };
    var sessions = [_]mux_cli.SessionInfo{.{ .name = "s1-1", .cwd = "/home/me/work", .started_ms = DAY }};
    const older: mux_cli.Welcome = .{ .sessions = &sessions };
    const m = (try build(arena, &.{.{ .host = "me@10.0.0.5", .label = "me@10.0.0.5", .listing = &older, .called = "attic" }}, &.{&box}, &.{}))[0];
    try t.expectEqualStrings("attic", m.label);
    try t.expectEqualStrings("blog", rowNamed(&m, "Blog").?.alias);
    // It has a name, so it is none of the idle shells.
    try t.expectEqual(@as(usize, 0), m.minorCount());
    try t.expectEqual(State.lost, rowNamed(&m, "Shop").?.state);
    // A current one says that nothing runs in it any more.
    const current: mux_cli.Welcome = .{ .sessions = &sessions, .machine = .{} };
    const now = (try build(arena, &.{.{ .host = "me@10.0.0.5", .label = "x", .listing = &current }}, &.{&box}, &.{}))[0];
    try t.expect(rowNamed(&now, "Blog") == null);
    try t.expectEqualStrings("", rowNamed(&now, "work").?.subject);
}

test "a computer that does not answer shows what ran there, a restarted one what it lost" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ran = [_]memory.Session{
        .{ .name = "s1-1", .title = "Login", .cwd = "/home/me/app", .assistant = "claude", .doing = "Fix the login" },
        .{ .name = "s1-2", .title = "Old", .lost_ms = 5 * DAY },
    };
    const box: memory.Machine = .{ .host = "box", .seen_ms = 6 * DAY, .sessions = &ran };
    const silent = [_]Asked{.{ .host = "box", .label = "box", .failed = true }};
    const off = (try build(arena, &silent, &.{&box}, &.{}))[0];
    try t.expectEqual(Link.silent, off.link);
    try t.expectEqual(State.unseen, rowNamed(&off, "Login").?.state);
    try t.expectEqual(State.lost, rowNamed(&off, "Old").?.state);
    var buf: [96]u8 = undefined;
    try t.expectEqualStrings("not reachable, last seen 2 days ago", machineText(&buf, &off, 8 * DAY));
    try t.expectEqualStrings("ended 3 days ago", stateText(&buf, rowNamed(&off, "Old").?, 8 * DAY));
    try t.expectEqualStrings("claude --continue", try resumeLine(arena, rowNamed(&off, "Login").?));
    try t.expectEqualStrings("", try resumeLine(arena, rowNamed(&off, "Old").?));

    // Once it answers, only what is in its list runs; the lost one stays.
    var none = [_]mux_cli.SessionInfo{};
    const listing: mux_cli.Welcome = .{ .sessions = &none };
    const answers = [_]Asked{.{ .host = "box", .label = "box", .listing = &listing }};
    const on = (try build(arena, &answers, &.{&box}, &.{}))[0];
    try t.expectEqual(@as(usize, 1), on.rows.len);
    try t.expectEqual(@as(usize, 1), on.count(.lost));
    try t.expectEqualStrings("", homeOn(&on));

    // Neither an answer nor a failure yet.
    const first = (try build(arena, &.{.{ .host = "box", .label = "box" }}, &.{&box}, &.{}))[0];
    try t.expectEqual(Link.asking, first.link);
    try t.expectEqualStrings("connecting\u{2026}", machineText(&buf, &first, 8 * DAY));
}

test "a shell a layout made anew says what ran there before the restart" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var again = [_]mux_cli.SessionInfo{
        .{ .name = "s2-1", .origin_id = "d", .cwd = "/home/me", .title = "me@box:~", .started_ms = 1 },
        .{ .name = "s2-2", .origin_id = "e", .cwd = "/home/me/app", .started_ms = 1, .program = "htop" },
    };
    const known = [_]memory.Session{
        .{ .name = "s2-1", .origin_id = "d", .title = "Shop", .cwd = "/home/me/my shop", .doing = "Basket", .command = "cc shop", .assistant = "claude", .conversation = "0f3a", .lost_ms = 5 * DAY, .back = true },
        .{ .name = "s2-2", .title = "App", .command = "make", .lost_ms = 5 * DAY, .back = true },
        .{ .name = "s1-9", .title = "Gone", .cwd = "/srv", .command = "npm start", .lost_ms = 5 * DAY },
    };
    const listing: mux_cli.Welcome = .{ .sessions = &again, .machine = .{} };
    const m = (try build(arena, &.{.{ .host = "box", .label = "box", .listing = &listing }}, &.{&.{ .host = "box", .seen_ms = 6 * DAY, .sessions = &known }}, &.{
        .{ .host = "box", .session = "s2-1", .origin_id = "d", .token = 4 },
        .{ .host = "box", .session = "s1-9" },
    }))[0];
    try t.expectEqual(@as(usize, 3), m.rows.len);
    const shop = rowNamed(&m, "Shop").?;
    try t.expectEqual(State.lost, shop.state);
    try t.expect(shop.alive);
    try t.expectEqual(@as(u32, 4), shop.open.?.token);
    try t.expectEqualStrings("Basket", shop.about);
    // The new shell is somewhere else.
    try t.expectEqualStrings("cd '/home/me/my shop' && cc shop --resume 0f3a", try resumeLine(arena, shop));
    // One that was put to use is a session like any other.
    try t.expectEqualStrings("htop", rowNamed(&m, "App").?.program);
    const gone = rowNamed(&m, "Gone").?;
    try t.expect(!gone.alive and gone.open == null);
    try t.expectEqualStrings("npm start", try resumeLine(arena, gone));
}

test "one computer reached by two addresses is shown once, this one first" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var none = [_]mux_cli.SessionInfo{};
    const box: mux_cli.Welcome = .{ .sessions = &none, .machine = .{ .hostname = "box", .daemon_ms = 77 } };
    const lab: mux_cli.Welcome = .{ .sessions = &none, .machine = .{ .hostname = "box", .daemon_ms = 78 } };
    const asked = [_]Asked{
        .{ .host = "zed", .label = "zed", .failed = true },
        .{ .host = "box", .label = "Box", .listing = &box },
        .{ .host = "10.0.0.5", .label = "10.0.0.5", .listing = &box },
        .{ .host = "ssh:box", .label = "box over ssh" },
        // Another computer with the same name.
        .{ .host = "lab", .label = "a lab", .listing = &lab },
        .{ .host = "", .label = "This computer", .listing = &lab },
    };
    const ms = try build(arena, &asked, &.{}, &.{});
    try t.expectEqual(@as(usize, 3), ms.len);
    try t.expectEqualStrings("a lab", ms[0].label);
    try t.expectEqualStrings("Box", ms[1].label);
    try t.expectEqualStrings("zed", ms[2].label);
}

test "a computer dialled by its number is shown by its name" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    var none = [_]mux_cli.SessionInfo{};
    const w: mux_cli.Welcome = .{ .sessions = &none, .machine = .{ .hostname = "attic" } };
    const ms = try build(arena_state.allocator(), &.{
        .{ .host = "me@10.0.0.5", .label = "me@10.0.0.5", .listing = &w },
        // The name its person chose stays.
        .{ .host = "10.0.0.6", .label = "lab", .listing = &w },
        .{ .host = "10.0.0.7", .label = "10.0.0.7" },
    }, &.{}, &.{});
    try t.expectEqualStrings("10.0.0.7", ms[0].label);
    try t.expectEqualStrings("attic", ms[1].label);
    try t.expectEqualStrings("lab", ms[2].label);
}

test "the line that starts a session again goes on with its own conversation" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { typed: []const u8, id: []const u8 = "0f3a", app: []const u8 = "claude", want: []const u8 };
    for ([_]Case{
        .{ .typed = "cc work --proxy --continue", .want = "cc work --proxy --resume 0f3a" },
        .{ .typed = "claude -c", .want = "claude --resume 0f3a" },
        .{ .typed = "claude --resume old --model opus", .want = "claude --model opus --resume 0f3a" },
        .{ .typed = "claude --resume=old", .want = "claude --resume 0f3a" },
        .{ .typed = "claude -r --verbose", .want = "claude --verbose --resume 0f3a" },
        .{ .typed = "claude --model opus \"fix the login\"", .want = "claude --model opus --resume 0f3a" },
        .{ .typed = "claude --append-system-prompt \"be nice\"", .want = "claude --append-system-prompt \"be nice\" --resume 0f3a" },
        .{ .typed = "cd app; and claude", .want = "cd app; and claude --resume 0f3a" },
        // The assistant ran in a shell that this line only opened.
        .{ .typed = "bash", .want = "claude --resume 0f3a" },
        .{ .typed = "cd app && exec /usr/bin/fish -l", .want = "claude --resume 0f3a" },
        .{ .typed = "tmux attach -t work", .want = "claude --resume 0f3a" },
        .{ .typed = "tmux attach", .id = "", .want = "claude --continue" },
        .{ .typed = "ssh box", .want = "ssh box" },
        .{ .typed = "sudo -i", .want = "sudo -i" },
        .{ .typed = "FOO=1 sudo claude", .want = "FOO=1 sudo claude --resume 0f3a" },
        .{ .typed = "claude | tee log", .want = "claude | tee log" },
        // Its conversation is not known: what was typed names it, or the last one is taken.
        .{ .typed = "claude --resume old", .id = "", .want = "claude --resume old" },
        .{ .typed = "claude --model opus", .id = "", .want = "claude --model opus --continue" },
        .{ .typed = "claude --continue", .id = "", .want = "claude --continue" },
        .{ .typed = "", .app = "opencode", .id = "ses_1", .want = "opencode --session ses_1" },
        // No assistant: as it was typed.
        .{ .typed = "npm run dev -- --port 8080 ", .app = "", .want = "npm run dev -- --port 8080" },
    }) |case| {
        const r: Row = .{ .name = "x", .state = .lost, .session = "x", .command = case.typed, .conversation = case.id, .assistant = case.app };
        try t.expectEqualStrings(case.want, try resumeLine(arena, &r));
    }
}

test "a title a shell sets is no name, one a person gave is" {
    const names: Names = .{ .label = "archdev", .host = "archdev", .hostname = "dev1" };
    const shell = describe(.{ .title = "", .session = "s1-1", .doing = "me@dev1:~/src", .program = "", .cwd = "/home/me/src" }, &names);
    try t.expectEqualStrings("src", shell.name);
    try t.expectEqualStrings("", shell.about);
    const given = describe(.{ .title = "\u{2301} Sketerm @ archdev", .session = "s1-1", .doing = "", .program = "", .cwd = "/" }, &names);
    try t.expectEqualStrings("Sketerm", given.name);
    const elsewhere = describe(.{ .title = "Chess @ Attic", .session = "s1-1", .doing = "Openings", .program = "claude", .cwd = "/" }, &names);
    try t.expectEqualStrings("Chess @ Attic", elsewhere.name);
    try t.expectEqualStrings("Openings", elsewhere.about);
    const own = describe(.{ .title = "", .session = "Orcono", .doing = "~/x", .program = "fish", .cwd = "" }, &names);
    try t.expectEqualStrings("Orcono", own.name);
    const nothing = describe(.{ .title = "", .session = "s1-1", .doing = "", .program = "", .cwd = "" }, &names);
    try t.expectEqualStrings("s1-1", nothing.name);
    try t.expect(isPlaceTitle("root@box: /etc"));
    try t.expect(!isPlaceTitle("Fix mail@box handling"));
    try t.expect(isJustProgram("Claude Code", "claude"));
    try t.expect(isShellTitle("npm run dev ~/p/shop", "node", "npm run dev"));
    try t.expect(isShellTitle("[box] npm run dev -- --por ~/p/shop", "node", "npm run dev -- --port 8080"));
    try t.expect(isShellTitle("sleep 5000 /srv", "sleep", ""));
    try t.expect(isShellTitle("make all", "make", "make all"));
    try t.expect(!isShellTitle("Look at ~/src", "claude", "cc work"));
    try t.expect(!isShellTitle("main.zig (~/src) - NVIM", "nvim", "nvim main.zig"));
    try t.expect(!isJustProgram("Claude Code for the login page", "claude"));
}

test "gauges say what is used, and leave out what is not known" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gb: u64 = 1_000_000_000;
    const all = try meters(arena, &.{ .cpu_pct = 37, .mem_total = 64 * gb, .mem_available = 40 * gb, .disk_total = 1000 * gb, .disk_free = 10 * gb });
    try t.expectEqual(@as(usize, 3), all.len);
    try t.expectEqualStrings("37%", all[0].text);
    try t.expectEqual(Level.fine, all[1].level);
    try t.expectApproxEqAbs(@as(f64, 0.375), all[1].used, 0.001);
    try t.expectEqual(Level.full, all[2].level);
    // No processor share before the second sample: the load stands in.
    const load = try meters(arena, &.{ .cores = 4, .load_x100 = .{ 200, 0, 0 } });
    try t.expectEqual(@as(usize, 1), load.len);
    try t.expectEqualStrings("50%", load[0].text);
    const over = try meters(arena, &.{ .cores = 2, .load_x100 = .{ 900, 0, 0 } });
    try t.expectEqualStrings("100%", over[0].text);
    try t.expectEqual(Level.high, over[0].level);
    try t.expectEqual(@as(usize, 0), (try meters(arena, &.{})).len);
}

test "a computer in short: how it is now, how it was, or that it cannot say" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const MINUTE = 60_000;
    const NOW = 100 * DAY;
    const gb: u64 = 1_000_000_000;
    const facts: mux_cli.Machine = .{ .os = "Debian GNU/Linux 13 (trixie)", .boot_ms = NOW - 12 * DAY, .cpu_pct = 37, .mem_total = 64 * gb, .mem_available = 40 * gb, .ip = "192.0.2.14" };

    const now = try brief(arena, &.{ .up = true, .asks = true, .fresh = true, .facts = facts, .seen_ms = NOW }, NOW);
    try t.expectEqual(Link.answers, now.link);
    try t.expectEqualStrings("Debian GNU/Linux 13 (trixie), up 12 days", now.line);
    try t.expectEqualStrings("192.0.2.14", now.ip);
    try t.expectEqual(@as(usize, 2), now.meters.len);
    try t.expect(!now.old and !now.mute);

    // Lost: what it said last, as such; and nothing where it never said anything.
    for ([_]bool{ true, false }) |up| {
        const was = try brief(arena, &.{ .up = up, .asks = up, .failed = up, .facts = facts, .seen_ms = NOW - 4 * MINUTE }, NOW);
        try t.expectEqual(Link.silent, was.link);
        try t.expectEqualStrings("not reachable, last seen 4 minutes ago", was.line);
        try t.expectEqualStrings("192.0.2.14", was.ip);
        try t.expectEqualStrings("37%", was.meters[0].text);
        try t.expect(was.old and !was.mute);
    }
    const never = try brief(arena, &.{ .up = false, .asks = false }, NOW);
    try t.expectEqualStrings("not reachable", never.line);
    try t.expectEqual(@as(usize, 0), never.meters.len + never.ip.len);

    // Somebody could not dial it, and the session there goes on.
    const others = try brief(arena, &.{ .up = true, .asks = false, .failed = true, .fresh = true, .facts = facts, .seen_ms = NOW }, NOW);
    try t.expectEqual(Link.answers, others.link);
    try t.expectEqual(now.meters.len, others.meters.len);

    // The first answer is on its way, or the last one is too long ago.
    const soon = try brief(arena, &.{ .up = true, .asks = true, .facts = facts }, NOW);
    try t.expectEqual(Link.asking, soon.link);
    try t.expectEqual(@as(usize, 0), soon.meters.len + soon.ip.len);
    try t.expect(!soon.old and !soon.mute);

    // An older daemon: nobody can ask it, or its answer says nothing. That
    // it refused a login of ours does not make it unreachable.
    for ([_]Contact{ .{ .up = true, .asks = false, .old = true }, .{ .up = true, .asks = false, .old = true, .failed = true }, .{ .up = true, .asks = true, .fresh = true } }) |old| {
        const b = try brief(arena, &old, NOW);
        try t.expectEqual(Link.answers, b.link);
        try t.expect(b.mute and !b.old and b.line.len == 0 and b.meters.len == 0);
    }
    // No values, and no reason to give for it: the session is on the private
    // daemon of an assistant there, the daemon was too busy to answer for more
    // than itself, or it has said how it is doing before.
    for ([_]Contact{ .{ .up = true, .asks = false }, .{ .up = true, .asks = false, .failed = true, .facts = facts }, .{ .up = true, .asks = false, .old = true, .facts = facts } }) |other| {
        const b = try brief(arena, &other, NOW);
        try t.expectEqual(Link.answers, b.link);
        try t.expect(!b.mute and !b.old and b.line.len == 0 and b.ip.len == 0 and b.meters.len == 0);
    }
    // One that has no address yet, or none.
    var plain = facts;
    plain.ip = "";
    const newer = try brief(arena, &.{ .up = true, .asks = true, .fresh = true, .facts = plain }, NOW);
    try t.expectEqualStrings("", newer.ip);
    try t.expectEqual(now.meters.len, newer.meters.len);
}

test "a search finds a session by its folder, its computer and how it is doing" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const m: Machine = .{ .host = "ssh:me@box", .label = "archdev", .here = false, .link = .answers };
    const r: Row = .{ .name = "Login", .state = .waiting, .session = "s1-1", .folder = "~/app", .cwd = "/home/me/app", .program = "claude" };
    const words = try haystack(arena, &m, &r, 0);
    for ([_][]const u8{ "Login", "~/app", "/home/me/app", "claude", "archdev", "box", "waiting" }) |w| {
        try t.expect(std.mem.indexOf(u8, words, w) != null);
    }
}
