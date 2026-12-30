//! smoke-machines: "Computers and Sessions" on the REAL GUI and sketerm's
//! own compositor (CLAUDE.md "Headless GUI testing"; never X), against two
//! pretend computers behind a fake ssh, each with its own daemon.
//!
//! A session on another computer opens by name and Enter. After that
//! computer restarted, the window says what ran there, and starts it again
//! under its name, in its folder, with the command typed and not run. After a
//! crash of its worker the pane says so and starts a shell in its place. What
//! ran here when the window closed is offered by the next start, a computer
//! that does not answer is shown as it was last seen, and `sketerm mux list
//! --all` tells the same.
//!
//! The second computer runs the real daemon of 0.2.6 when `zig build
//! test-skew` has built that here: too old to tell which assistant works in a
//! session. This computer's own daemon knows it, over the link between their
//! assistants.
//!
//! A click on the label of a terminal on another computer shows how that
//! computer is doing, without a login: as it is now, as it was when its
//! connection is gone, and that an older one cannot say.
//!
//! What a session is called is read and changed on one card, below that label
//! and over a terminal of this computer.
//!
//! State is read back with the `computers`, `computer-popover` and
//! `names-card` control commands. Screenshots land
//! in zig-out/smoke-machines-*.png. Everything created here is destroyed by
//! exact pid / session name.

const std = @import("std");
const rig = @import("smoke/guirig.zig");
const bindir = @import("smoke/bindir.zig");
const c = @import("c.zig").c;
const clock = @import("util/clock.zig");
const mux_cli = @import("ipc/mux_cli.zig");
const leftovers = @import("smoke/leftovers.zig");
const muxrig = @import("smoke/muxrig.zig");
const platform = @import("util/platform.zig");
const smokecli = @import("smoke/displaycli.zig");

const PARTS = rig.Parts("machines", &.{ .{ "RESTART", restartAndCrash }, .{ "NEXT", nextProgram }, .{ "OPEN", openThere }, .{ "LABEL", labelTells }, .{ "NAMES", namesCard } });
pub const SUITE = PARTS.suite;

pub fn main(init: std.process.Init.Minimal) !u8 {
    return rig.mainOf(init, PARTS);
}

/// A pretend computer: a runtime directory of its own with a daemon in it.
const Computer = struct {
    name: []const u8,
    dir: [:0]const u8 = "",
    pid: c.pid_t = 0,
    /// Another program than the one under test; "" = that.
    daemon: [:0]const u8 = "",

    fn program(self: *const Computer) [*:0]const u8 {
        return if (self.daemon.len > 0) self.daemon else bindir.path(.@"sketerm-mux");
    }

    fn path(self: *const Computer, rel: []const u8) [:0]const u8 {
        return rig.path("{s}/{s}", .{ self.name, rel });
    }

    fn start(self: *Computer) !void {
        const sock = self.path("sketerm/mux.sock");
        _ = c.unlink(sock);
        const dir = self.path("");
        self.pid = try rig.spawn(&.{ self.program(), "--broker" }, &.{
            .{ "XDG_RUNTIME_DIR", dir }, .{ "XDG_STATE_HOME", dir }, .{ "XDG_CONFIG_HOME", dir }, .{ "HOME", dir },
        });
        try rig.waitFile(sock, "a pretend computer's daemon");
    }

    /// Every session gone and a new start time, which the daemon keeps
    /// beside its socket.
    fn restart(self: *Computer) !void {
        rig.stop(self.pid);
        var line: [256]u8 = undefined;
        const old = platform.readFileStart(self.path("sketerm/mux.sock.boot"), &line) orelse return rig.fail("no start time beside the socket", .{});
        const space = std.mem.lastIndexOfScalar(u8, old, ' ') orelse return rig.fail("the start time is \"{s}\"", .{old});
        const new = try std.fmt.allocPrint(rig.arena, "{s} {d}\n", .{ old[0..space], clock.wallMs() });
        _ = try rig.file(try std.fmt.allocPrint(rig.arena, "{s}/sketerm/mux.sock.boot", .{self.name}), new);
        try self.start();
    }
};

var lab: Computer = .{ .name = "hosta" };
var attic: Computer = .{ .name = "hostb" };

// ── what the window knows ─────────────────────────────────────────

const Known = struct {
    session: []const u8 = "",
    name: []const u8 = "",
    subject: []const u8 = "",
    alias: []const u8 = "",
    state: []const u8 = "",
    alive: bool = false,
    cwd: []const u8 = "",
    program: []const u8 = "",
    command: []const u8 = "",
    again: []const u8 = "",
    ended_by: []const u8 = "",
};

const Listed = struct { host: []const u8 = "", label: []const u8 = "", link: []const u8 = "", sessions: []const Known = &.{} };

fn computers() ?[]const Listed {
    return (rig.ask(struct { computers: []const Listed = &.{} }, .{ .cmd = "computers" }) orelse return null).computers;
}

fn find(all: []const Listed, label: []const u8, name: []const u8) ?*const Known {
    for (all) |*m| if (std.mem.eql(u8, m.label, label)) for (m.sessions) |*s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    };
    return null;
}

/// Wait until the window's list has `name` on `label` and `want` holds.
fn reaches(what: []const u8, label: []const u8, name: []const u8, want: *const fn (*const Known) bool) !void {
    var wait = rig.within(10_000);
    while (wait.more()) if (find(computers() orelse continue, label, name)) |s| if (want(s))
        return rig.say("{s}: {s} on {s}: {s}, runs \"{s}\"{s}{s}", .{ what, name, label, s.state, s.command, if (s.again.len > 0) ", again: " else "", s.again });
    return rig.fail("{s}: {s} on {s} is not as it should be: {s}", .{ what, name, label, rig.answer });
}

const wants = struct {
    fn sleeping(s: *const Known) bool {
        return s.alive and std.mem.eql(u8, s.command, "sleep 4711");
    }
    fn gone(s: *const Known) bool {
        return !s.alive and std.mem.eql(u8, s.state, "lost") and std.mem.eql(u8, s.again, "sleep 4711");
    }
    fn crashed(s: *const Known) bool {
        return gone(s) and std.mem.eql(u8, s.ended_by, "crash");
    }
    fn waiting(s: *const Known) bool {
        return s.alive and std.mem.eql(u8, s.state, "lost") and std.mem.eql(u8, s.again, "sleep 4711");
    }
    fn unseen(s: *const Known) bool {
        return std.mem.eql(u8, s.state, "unseen");
    }
    fn running(s: *const Known) bool {
        return s.alive and !std.mem.eql(u8, s.state, "lost") and std.mem.eql(u8, s.program, "sleep");
    }
    fn sleepingHere(s: *const Known) bool {
        return std.mem.eql(u8, s.command, "sleep 815");
    }
    fn there(s: *const Known) bool {
        return s.alive;
    }
    fn blog(s: *const Known) bool {
        return s.alive and assistantOn(s);
    }
    fn blogUnseen(s: *const Known) bool {
        return unseen(s) and assistantOn(s);
    }
    fn assistantOn(s: *const Known) bool {
        return std.mem.eql(u8, s.subject, BLOG) and std.mem.eql(u8, s.alias, ALIAS) and std.mem.eql(u8, s.program, "claude");
    }
    fn endedHere(s: *const Known) bool {
        return !s.alive and std.mem.eql(u8, s.state, "lost") and std.mem.eql(u8, s.again, "sleep 815");
    }
};

/// Wait until the text on `pane` ends in `line`.
fn typed(pane: u32, line: []const u8) !void {
    var wait = rig.within(10_000);
    while (wait.more()) {
        const r = rig.ask(struct { text: []const u8 = "" }, .{ .cmd = "get-text", .pane = pane }) orelse continue;
        if (std.mem.endsWith(u8, std.mem.trimEnd(u8, r.text, " \n"), line)) return;
    }
    return rig.fail("\"{s}\" was not typed at the prompt: {s}", .{ line, rig.answer });
}

/// Wait for `want` tabs. @return the pane of the selected one.
fn selectedOf(want: usize) !u32 {
    for (try rig.tabsReach(want)) |tab| if (tab.selected and tab.panes.len > 0) return tab.panes[0].id;
    return rig.fail("no tab is selected: {s}", .{rig.answer});
}

/// Open the window with the sessions and give it the keyboard.
fn openWindow() !u32 {
    try rig.action("app_windows");
    var wait = rig.within(10_000);
    while (wait.more()) if (rig.newWindow(rig.win)) |id| {
        // A desktop gives a new window the focus; this compositor leaves
        // that to its viewer.
        try rig.app.focusWindow(id);
        return id;
    };
    return rig.fail("the window did not open", .{});
}

fn closes(window: u32, when: []const u8) !void {
    var wait = rig.within(10_000);
    while (wait.more()) if (rig.app.windowGone(window)) return;
    return rig.fail("the window stayed open after {s}", .{when});
}

// ── stages ────────────────────────────────────────────────────────

/// A session elsewhere is a name and Enter away.
fn opensByName() !void {
    const window = try openWindow();
    try reaches("first look", "lab", "shop", wants.sleeping);
    rig.settle();
    rig.shotOf(window, "first-look", .{});
    try rig.app.typeText(window, "shop sleep");
    rig.settle();
    try rig.app.pressKey(window, "Return");
    try closes(window, "a session was chosen");
    _ = try selectedOf(2);
}

/// An assistant's session goes by what its person said it works on, and is
/// found by its alias, also where the daemon cannot tell.
fn opensBySubject() !void {
    const listing = mux_cli.fetchSessions(rig.allocator, "ssh:hostb") orelse return rig.fail("the second computer does not list its sessions", .{});
    defer listing.deinit();
    if (listing.value.machine != null) return rig.fail("the daemon of 0.2.6 is not an old one", .{});
    for (listing.value.sessions) |*s| if (s.assistant != null) return rig.fail("the daemon of 0.2.6 tells of an assistant in {s} itself", .{s.name});

    const window = try openWindow();
    try reaches("by its subject", "attic", BLOG, wants.blog);
    rig.settle();
    rig.shotOf(window, "subject", .{});
    try rig.app.typeText(window, "weekly blog");
    rig.settle();
    rig.shotOf(window, "subject-found", .{});
    try rig.app.pressKey(window, "ctrl+a");
    try rig.app.typeText(window, ALIAS);
    rig.settle();
    rig.shotOf(window, "alias-found", .{});
    try rig.app.pressKey(window, "Return");
    try closes(window, "an alias was typed");
    const pane = try selectedOf(3);
    var wait = rig.within(10_000);
    while (wait.more()) {
        const there = for (try rig.tabs()) |tab| {
            if (tab.selected and tab.panes.len > 0) break std.mem.endsWith(u8, tab.panes[0].cwd orelse "", "/hostb/pages");
        } else false;
        if (there) break;
    } else return rig.fail("the alias opened another session: {s}", .{rig.answer});
    try rig.tell(.{ .cmd = "action", .data = "close_tab", .pane = pane });
    _ = try rig.tabsReach(2);
}

/// A nameless session on the second computer with an assistant's server in
/// it, which gets its alias from its own folder.
fn startAssistant() !void {
    const letters = try rig.folder("hostb/" ++ ALIAS);
    const pages = try rig.folder("hostb/pages");
    try mux("spawning a nameless session there", &.{ "ssh:hostb", "spawn", BLOG_SESSION, "--cwd", pages });
    const origin = attic.path("origin-" ++ BLOG_SESSION);
    try rig.waitFile(origin, "the nameless session's shell");
    const id = std.mem.trim(u8, rig.read(origin) orelse "", " \n");
    if (id.len < 8) return rig.fail("the nameless session has no identity: \"{s}\"", .{id});
    try mux("starting the assistant's server", &.{
        "ssh:hostb", "send", BLOG_SESSION, "--enter",
        try std.fmt.allocPrint(rig.arena,
            \\{{ echo '{{"jsonrpc":"2.0","id":1,"method":"initialize","params":{{"protocolVersion":"2025-06-18","capabilities":{{}},"clientInfo":{{"name":"claude-code","version":"0"}}}}}}'; until {0s} peer subject --name p-{1s} "{2s}"; do sleep 0.3; done; sleep 600; }} 2>/dev/null | (cd {3s} && {0s} mcp --shared --no-record) >/dev/null 2>&1
        , .{ bindir.path(.sketerm), id[0..8], BLOG, letters }),
    });
}

/// The computer restarted: what ran there is known, and one Enter brings it
/// back as far as a second Enter in its tab.
fn startsAgain() !void {
    try lab.restart();
    const window = try openWindow();
    try reaches("restarted", "lab", "shop", wants.gone);
    rig.settle();
    rig.shotOf(window, "restarted", .{});
    try rig.app.typeText(window, "shop");
    rig.settle();
    try rig.app.pressKey(window, "Return");
    try closes(window, "a session was started again");
    // The tab it had closed when its computer went down.
    const pane = try selectedOf(2);
    try typed(pane, "sleep 4711");
    rig.shot("typed", .{});
    for (try rig.tabs()) |tab| if (tab.selected) {
        const cwd = if (tab.panes.len > 0) tab.panes[0].cwd orelse "" else "";
        if (!std.mem.endsWith(u8, cwd, "/hosta/shop")) return rig.fail("it did not start in its folder but in {s}", .{cwd});
    };
    // One whose command only stands at the prompt is still offered.
    try reaches("typed", "lab", "shop", wants.waiting);
    try rig.app.focusWindow(rig.win);
    try rig.app.pressKey(rig.win, "Return");
    try reaches("running", "lab", "shop", wants.running);
}

/// Something in the other computer's daemon crashes, and takes a session with it. Its pane says so above its text,
/// the list offers it, and one click puts a new shell in the same folder there.
fn crashes() !void {
    const pane = try selectedOf(2);
    var kids: [4]c.pid_t = undefined;
    const workers = platform.childrenOf(lab.pid, &kids);
    if (workers.len != 1) return rig.fail("the first computer has {d} session workers, want 1", .{workers.len});
    muxrig.noCoreDumps(workers[0]);
    _ = c.kill(workers[0], c.SIGSEGV);
    // Nobody looks at the list, so that computer is not dialled again before somebody does.
    const window = try openWindow();
    try reaches("crashed", "lab", "shop", wants.crashed);
    rig.settle();
    rig.shotOf(window, "crashed-list", .{});
    try rig.app.pressKey(window, "Escape");
    try closes(window, "Escape");
    try rig.app.focusWindow(rig.win);
    try typed(pane, "sleep 4711");
    rig.settle();
    rig.shot("crashed", .{});
    // Only the strip above the text can be pressed there, and nothing else tells when it is there.
    const size = rig.app.windowSize(rig.win) orelse return rig.fail("the window has no size", .{});
    var wait = rig.within(10_000);
    while (wait.more()) {
        try rig.app.click(rig.win, @floatFromInt(size.w - BUTTON.x), BUTTON.y, 1);
        rig.pump(500);
        if (try selectedOf(2) != pane) break;
    } else return rig.fail("no new shell took the place of the text: {s}", .{rig.answer});
    try reaches("a new shell", "lab", "shop", wants.waiting);
    for (try rig.tabs()) |tab| if (tab.selected) {
        const cwd = if (tab.panes.len == 1) tab.panes[0].cwd orelse "" else "";
        if (!std.mem.endsWith(u8, cwd, "/hosta/shop")) return rig.fail("the new shell is not in the same folder but in {s}", .{cwd});
    };
    rig.settle();
    rig.shot("new-shell", .{});
}
/// The middle of "New Shell Here": from the right edge of the window, and from its top.
const BUTTON = .{ .x = 77, .y = 111 };

/// The program ends with a session of its own running. The next one offers
/// it, and shows a computer that does not answer as it was.
fn nextStart() !void {
    const window = try openWindow();
    try reaches("second computer", "attic", "notes", wants.there);
    if (attic.daemon.len > 0) try reaches("second computer", "attic", BLOG, wants.blog);
    try rig.app.pressKey(window, "Escape");
    try closes(window, "Escape");
    try rig.action("new_tab");
    const pane = try selectedOf(3);
    try rig.app.focusWindow(rig.win);
    // A new tab starts where the one before it is.
    try rig.app.typeText(rig.win, try std.fmt.allocPrint(rig.arena, "cd {s}/hosthere\n", .{rig.dir}));
    var wait = rig.within(10_000);
    while (wait.more()) {
        const there = for (try rig.tabs()) |tab| {
            if (tab.panes.len > 0 and tab.panes[0].id == pane) break std.mem.endsWith(u8, tab.panes[0].cwd orelse "", "/hosthere");
        } else false;
        if (there) break;
    } else return rig.fail("the shell did not go to its folder: {s}", .{rig.answer});
    try rig.app.typeText(rig.win, "sleep 815\n");
    try reaches("here", "This computer", "hosthere", wants.sleepingHere);

    rig.stop(attic.pid);
    rig.say("ending the program, as a logout does", .{});
    _ = c.kill(rig.pid, c.SIGTERM);
    _ = try rig.ended();
    _ = try rig.file("down-hostb", "");
    try rig.start(PROGRAM);
    const again = try openWindow();
    try reaches("next start", "This computer", "hosthere", wants.endedHere);
    try reaches("off the network", "attic", "notes", wants.unseen);
    if (attic.daemon.len > 0) try reaches("off the network", "attic", BLOG, wants.blogUnseen);
    rig.settle();
    rig.shotOf(again, "next-start", .{});
}

/// The command line knows the same, without a window.
fn listAll() !void {
    const cap = smokecli.Capture.begin() orelse return rig.fail("capturing the output", .{});
    const code = mux_cli.run(rig.allocator, &.{ "list", "--all", "--json" });
    const out = cap.finish(rig.arena);
    if (code != 0) return rig.fail("`mux list --all` failed: {s}", .{out});
    const all = std.json.parseFromSliceLeaky([]const Listed, rig.arena, out, .{ .ignore_unknown_fields = true }) catch return rig.fail("`mux list --all --json` is no JSON: {s}", .{out});
    const shop = find(all, "lab", "shop") orelse return rig.fail("`mux list --all` does not list the other computer's session", .{});
    if (!shop.alive) return rig.fail("`mux list --all` says it is gone", .{});
    if (find(all, "attic", "notes") == null) return rig.fail("`mux list --all` forgot the computer that does not answer", .{});
    rig.say("mux list --all: {d} computers", .{all.len});
}

fn mux(what: []const u8, args: []const []const u8) !void {
    if (mux_cli.run(rig.allocator, args) != 0) return rig.fail("{s}", .{what});
}

/// The two pretend computers and the way to them.
fn setUp() !void {
    // Both kinds of shell tell what is typed: the window gives its own the
    // scripts of this repository, one elsewhere has them from its person.
    var scripts_buf: [4096]u8 = undefined;
    const scripts = c.realpath("data/shell-integration", &scripts_buf) orelse return rig.fail("no data/shell-integration here: the rig runs in the repository", .{});
    _ = c.setenv("SKETERM_SHELL_INTEGRATION_DIR", scripts, 1);
    // The file says that a prompt has been shown: a line typed before that
    // is one sketerm does not vouch for.
    const rc = try std.fmt.allocPrint(rig.arena, ". {s}/sketerm.bash\nPROMPT_COMMAND=\"$PROMPT_COMMAND\n: > ~/prompted\"\necho \"$SKETERM_SESSION_ORIGIN_ID\" > ~/origin-$SKETERM_SESSION\n", .{std.mem.span(@as([*:0]const u8, @ptrCast(scripts)))});
    for ([_]*Computer{ &lab, &attic }) |m| {
        _ = try rig.folder(try std.fmt.allocPrint(rig.arena, "{s}/shop", .{m.name}));
        _ = try rig.folder(try std.fmt.allocPrint(rig.arena, "{s}/bin", .{m.name}));
        for ([_][]const u8{ ".bashrc", ".bash_profile" }) |name| _ = try rig.file(try std.fmt.allocPrint(rig.arena, "{s}/{s}", .{ m.name, name }), rc);
        if (c.symlink(m.program(), m.path("bin/sketerm-mux")) != 0) return rig.fail("linking sketerm-mux", .{});
        try m.start();
    }
    const ssh = try rig.file("ssh", try std.fmt.allocPrint(rig.arena,
        \\#!/bin/sh
        \\if [ "$1" = "-G" ]; then printf 'hostname 127.0.0.1\n'; exit 0; fi
        \\while [ $# -gt 0 ]; do
        \\  case "$1" in
        \\    -o|-L|-R|-D|-i|-p|-F|-J|-l|-S|-W|-b|-c|-e|-E|-m|-O|-Q|-w) shift 2 ;;
        \\    -*) shift ;;
        \\    *) break ;;
        \\  esac
        \\done
        \\host="$1"; shift
        \\d="{0s}/$host"
        \\echo "$host" >> "{0s}/logins"
        \\if [ ! -d "$d" ] || [ -e "{0s}/down-$host" ]; then echo "ssh: connect to host $host port 22: No route to host" >&2; exit 255; fi
        \\export XDG_RUNTIME_DIR="$d" XDG_STATE_HOME="$d" XDG_CONFIG_HOME="$d" HOME="$d" PATH="$d/bin:$PATH"
        \\echo $$ >> "$d/links"
        \\exec /bin/sh -c "$*"
        \\
    , .{rig.dir}));
    if (c.chmod(ssh, 0o755) != 0) return rig.fail("making the fake ssh executable", .{});
    _ = c.setenv("SKETERM_SSH", ssh, 1);

    // One shell everywhere, and one that tells what is typed in it. The
    // assistants of the second computer are peers of those here.
    _ = try rig.file("sketerm/config.conf",
        \\shell = /bin/bash
        \\peer_hub = true
        \\title_active_fg = #12f3a4
        \\title_inactive_fg = #12f3a4
        \\[domain.lab]
        \\host = hosta
        \\transport = ssh
        \\[domain.attic]
        \\host = hostb
        \\transport = ssh
        \\peers = true
        \\
    );

    try mux("spawning a session on the first computer", &.{ "ssh:hosta", "spawn", "shop", "--cwd", lab.path("shop") });
    try mux("spawning a session on the second computer", &.{ "ssh:hostb", "spawn", "notes" });
    if (attic.daemon.len > 0) try startAssistant();
    try rig.waitFile(lab.path("prompted"), "the session's prompt");
    _ = c.usleep(500_000);
    try mux("typing into the session", &.{ "ssh:hosta", "send", "shop", "--enter", "sleep 4711" });
}

// ── the label of a terminal ───────────────────────────────────────

const Popover = struct {
    pane: u32 = 0,
    name: []const u8 = "",
    line: []const u8 = "",
    address: []const u8 = "",
    ip: []const u8 = "",
    note: []const u8 = "",
    gauges: []const []const u8 = &.{},
    old: bool = false,
    files: bool = false,
};

fn popover() ?Popover {
    return (rig.ask(struct { popover: ?Popover = null }, .{ .cmd = "computer-popover" }) orelse return null).popover;
}

/// Click the label in the title bar: the first broad stroke in the colour
/// the config gives it.
fn clickLabel() !void {
    var wait = rig.within(10_000);
    while (wait.more()) {
        const shot = try rig.app.snapshotRgba(rig.win, null);
        defer rig.allocator.free(shot.px);
        const w: usize = @intCast(shot.w);
        var run: usize = 0;
        for (0..@intCast(shot.w * shot.h)) |i| {
            if (i % w == 0) run = 0;
            run = if (std.mem.eql(u8, shot.px[i * 4 ..][0..3], &.{ 0x12, 0xf3, 0xa4 })) run + 1 else 0;
            if (run < 16) continue;
            return rig.app.click(rig.win, @floatFromInt(i % w), @floatFromInt(i / w + 6), 1);
        }
    }
    return rig.fail("no title bar has a label with a computer's name", .{});
}

/// Wait until the popover shows what `want` wants.
fn shows(what: []const u8, want: *const fn (*const Popover) bool) !Popover {
    var wait = rig.within(20_000);
    while (wait.more()) {
        const p = popover() orelse continue;
        if (!want(&p)) continue;
        rig.say("{s}: \"{s}\", {s}, {d} gauges, {s}{s}", .{ what, p.name, p.address, p.gauges.len, p.line, p.note });
        return p;
    }
    return rig.fail("{s}: the popover is not as it should be: {s}", .{ what, rig.answer });
}

const popovers = struct {
    var first: Popover = .{};
    var gone_since: bool = false;

    fn well(p: *const Popover) bool {
        return std.mem.eql(u8, p.name, "lab") and std.mem.eql(u8, p.address, "hosta") and p.line.len > 0 and p.note.len == 0 and p.gauges.len == 3 and !p.old and p.files;
    }
    fn moved(p: *const Popover) bool {
        if (!well(p)) return false;
        for (p.gauges, first.gauges) |now, then| if (!std.mem.eql(u8, now, then)) return true;
        return false;
    }
    fn gone(p: *const Popover) bool {
        return std.mem.startsWith(u8, p.line, "not reachable, last seen ") and p.old and !p.files and p.gauges.len == 3 and std.mem.eql(u8, p.ip, first.ip);
    }
    /// `well`, and whether it was `gone` before.
    fn back(p: *const Popover) bool {
        gone_since = gone_since or p.old;
        return well(p);
    }
    fn tooOld(p: *const Popover) bool {
        return std.mem.eql(u8, p.name, "attic") and std.mem.eql(u8, p.note, "Its sketerm-mux is too old to say more.") and p.line.len == 0 and p.ip.len == 0 and p.gauges.len == 0 and p.files;
    }
};

fn logins() usize {
    return std.mem.count(u8, rig.read(rig.path("logins", .{})) orelse "", "\n");
}

fn loginsTo(name: []const u8) usize {
    const all = rig.read(rig.path("logins", .{})) orelse return 0;
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, all, '\n');
    while (it.next()) |line| n += @intFromBool(std.mem.eql(u8, line, name));
    return n;
}

/// End every connection to `m`, as a network that goes away does. Its
/// sessions run on.
fn cutOff(m: *const Computer) !void {
    var it = std.mem.tokenizeScalar(u8, rig.read(m.path("links")) orelse return rig.fail("nobody has connected to {s}", .{m.name}), '\n');
    while (it.next()) |text| {
        const pid = try std.fmt.parseInt(c.pid_t, text, 10);
        // One that is over may have given its number to a program of the person here.
        if (leftovers.startedIn(pid, rig.dir)) endTree(pid);
    }
}

fn endTree(pid: c.pid_t) void {
    var kids: [8]c.pid_t = undefined;
    for (platform.childrenOf(pid, &kids)) |kid| endTree(kid);
    _ = c.kill(pid, c.SIGKILL);
}

/// Close the tab of `pane` under the open popover: nothing stays of that.
fn closesUnderIt(pane: u32, tabs: usize) !void {
    try rig.tell(.{ .cmd = "action", .data = "close_pane", .pane = pane });
    _ = try rig.tabsReach(tabs);
    try rig.noPopup();
    if (popover() != null) return rig.fail("the popover of a closed pane is still there: {s}", .{rig.answer});
}

fn labelTells() !void {
    try begin();
    rig.stage = "the label of a terminal elsewhere";
    const pane = try selectedOf(2);
    const listing = mux_cli.fetchSessions(rig.allocator, "ssh:hosta") orelse return rig.fail("the first computer does not list its sessions", .{});
    defer listing.deinit();
    const before = logins();
    try rig.app.focusWindow(rig.win);
    try clickLabel();
    popovers.first = try shows("a click", popovers.well);
    if (!std.mem.eql(u8, popovers.first.ip, listing.value.machine.?.ip)) return rig.fail("the popover shows the IP \"{s}\" and its daemon says \"{s}\"", .{ popovers.first.ip, listing.value.machine.?.ip });
    rig.shotOf(try rig.popup("the popover of the label"), "label", .{});
    // Room taken on its disk is seen while the popover is open.
    const block = try rig.arena.alloc(u8, 120 << 20);
    @memset(block, 1);
    _ = try rig.file("hosta/block", block);
    const written = clock.nowMs();
    _ = try shows("a little later", popovers.moved);
    // Every 5 seconds; a computer nobody looks at is asked every minute.
    const took = clock.nowMs() - written;
    if (took > 30_000) return rig.fail("the open popover showed a change only after {d} ms", .{took});
    if (logins() != before) return rig.fail("the popover made {d} logins", .{logins() - before});

    try rig.app.pressKey(rig.win, "Escape");
    try rig.noPopup();
    try rig.app.typeText(rig.win, "back again");
    try typed(pane, "back again");

    if (attic.daemon.len > 0) {
        rig.stage = "the label of a terminal on an older computer";
        try rig.tell(.{ .cmd = "attach-session", .data = "notes", .host = "ssh:hostb" });
        const old = try selectedOf(3);
        try rig.app.focusWindow(rig.win);
        try clickLabel();
        _ = try shows("an older one", popovers.tooOld);
        rig.shotOf(try rig.popup("the popover of the label"), "label-older", .{});
        try closesUnderIt(old, 2);
    }

    rig.stage = "the label of a terminal whose connection is gone";
    try clickLabel();
    _ = try shows("again", popovers.well);
    _ = try rig.file("down-hosta", "");
    try cutOff(&lab);
    _ = try shows("gone", popovers.gone);
    rig.shotOf(try rig.popup("the popover of the label"), "label-gone", .{});
    try closesUnderIt(pane, 1);

    rig.stage = "the label of a terminal on a computer that is back";
    const window = try openWindow();
    // After the second dial in vain the next is 10 seconds away.
    const dials = loginsTo("hosta") + 2;
    var wait = rig.within(30_000);
    while (wait.more()) {
        const all = computers() orelse continue;
        const silent = for (all) |*m| {
            if (std.mem.eql(u8, m.label, "lab")) break std.mem.eql(u8, m.link, "silent");
        } else false;
        if (silent and loginsTo("hosta") >= dials) break;
    } else return rig.fail("the first computer is not seen to be gone: {s}", .{rig.answer});
    try rig.app.pressKey(window, "Escape");
    try closes(window, "Escape");
    _ = c.unlink(rig.path("down-hosta", .{}));
    try rig.tell(.{ .cmd = "attach-session", .data = "shop", .host = "ssh:hosta" });
    _ = try selectedOf(2);
    const attached = loginsTo("hosta");
    try rig.app.focusWindow(rig.win);
    try clickLabel();
    _ = try shows("back", popovers.back);
    if (popovers.gone_since) return rig.fail("a terminal works and its popover says that its computer is gone", .{});
    if (loginsTo("hosta") != attached) return rig.fail("the popover made {d} logins", .{loginsTo("hosta") - attached});
    rig.say("PASS: the label of a terminal says how its computer is doing", .{});
}

/// What the card with a session's names shows.
const Card = struct {
    pane: u32 = 0,
    name: []const u8 = "",
    renames: bool = false,
    title: []const u8 = "",
    subject: ?[]const u8 = null,
    alias: []const u8 = "",
    program: []const u8 = "",
    state: []const u8 = "",
    note: []const u8 = "",
    wrong: []const u8 = "",
};

fn reads(what: []const u8, want: Card) !void {
    var wait = rig.within(10_000);
    while (wait.more()) {
        const card = (rig.ask(struct { card: ?Card = null }, .{ .cmd = "names-card" }) orelse continue).card orelse continue;
        if (card.pane != want.pane or card.renames != want.renames or card.subject != null) continue;
        if (std.mem.eql(u8, card.name, want.name) and std.mem.eql(u8, card.title, want.title) and std.mem.eql(u8, card.wrong, want.wrong))
            return rig.say("{s}: \"{s}\", title \"{s}\", program \"{s}\" {s}", .{ what, card.name, card.title, card.program, card.wrong });
    }
    return rig.fail("{s}: the card is not as it should be: {s}", .{ what, rig.answer });
}

/// Replace the text of the field that has the keyboard, and Enter.
fn enters(card: u32, text: []const u8) !void {
    try rig.app.pressKey(card, "ctrl+a");
    if (text.len > 0) try rig.app.typeText(card, text) else try rig.app.pressKey(card, "BackSpace");
    rig.settle();
    try rig.app.pressKey(card, "Return");
}

fn tabReads(pane: u32, title: []const u8) !void {
    var wait = rig.within(10_000);
    while (wait.more()) for (try rig.tabs()) |tab| {
        if (tab.panes.len > 0 and tab.panes[0].id == pane and std.mem.endsWith(u8, tab.title, title)) return;
    };
    return rig.fail("the tab is not called \"{s}\": {s}", .{ title, rig.answer });
}

/// Everything a session is called is on one card, below the label of a
/// terminal elsewhere and over one of this computer, and is changed there.
fn namesCard() !void {
    try begin();
    rig.stage = "the names of a session elsewhere";
    const pane = try selectedOf(2);
    try mux("spawning another session on the first computer", &.{ "ssh:hosta", "spawn", "till" });
    const before = logins();
    try rig.app.focusWindow(rig.win);
    try clickLabel();
    try reads("below the label", .{ .pane = pane, .name = "shop", .renames = true });
    try rig.app.pressKey(rig.win, "Escape");
    try rig.noPopup();

    try rig.tell(.{ .cmd = "action", .data = "session_names", .pane = pane });
    var card = try rig.popup("Names and Subject…");
    try enters(card, "till");
    try reads("a name another one has", .{ .pane = pane, .name = "till", .renames = true, .wrong = "Another session on that computer has this name." });
    rig.settle();
    rig.shotOf(card, "names-refused", .{});
    try enters(card, "counter");
    try tabReads(pane, "counter @ lab");
    try reads("a name of its own", .{ .pane = pane, .name = "counter", .renames = true });
    try rig.app.pressKey(card, "Tab");
    try enters(card, "Front desk");
    try tabReads(pane, "Front desk");
    try reads("a title", .{ .pane = pane, .name = "counter", .renames = true, .title = "Front desk" });
    rig.settle();
    rig.shotOf(card, "names", .{});
    if (logins() != before) return rig.fail("the card made {d} logins", .{logins() - before});
    const listing = mux_cli.fetchSessions(rig.allocator, "ssh:hosta") orelse return rig.fail("the first computer does not list its sessions", .{});
    defer listing.deinit();
    for (listing.value.sessions) |*s| {
        if (std.mem.eql(u8, s.name, "counter")) break;
    } else return rig.fail("the session was not renamed on its computer", .{});
    // Without a title it goes by its name again.
    try enters(card, "");
    try tabReads(pane, "counter @ lab");
    try rig.app.pressKey(card, "Escape");
    try rig.noPopup();

    rig.stage = "the names of a session here";
    try rig.tell(.{ .cmd = "action", .data = "goto_tab_1" });
    const here = try selectedOf(2);
    if (here == pane) return rig.fail("the first tab did not come to the front", .{});
    try rig.tell(.{ .cmd = "action", .data = "session_names", .pane = here });
    card = try rig.popup("Names and Subject…");
    try enters(card, "Here");
    try tabReads(here, "Here");
    rig.settle();
    rig.shotOf(card, "names-here", .{});
    try rig.app.pressKey(card, "Escape");
    try rig.noPopup();
    rig.say("PASS: a session's names are read and changed on one card", .{});
}

const PROGRAM: rig.Start = .{ .args = &.{"--no-save"} };

/// 0.2.6, as dist/skew-baselines.txt has it.
const OLD = "7ea2365db0df211c77165c12744a4df245b884db";
/// A name as sketerm gives one itself.
const BLOG_SESSION = "s77-1";
const BLOG = "Weekly blog";
const ALIAS = "letters";

/// The two computers, the program on this one, and in it a session of the first.
fn begin() !void {
    const home = @import("util/env.zig").nonEmpty("HOME") orelse "";
    const old = try std.fmt.allocPrintSentinel(rig.arena, "{s}/.cache/sketerm/skew/{s}/sketerm-mux", .{ home, OLD }, 0);
    if (c.access(old, c.X_OK) == 0) attic.daemon = old else rig.say("no daemon of 0.2.6 here (`zig build test-skew` builds one): what an older one leaves out is not tried", .{});
    _ = c.setenv("HOME", rig.dir, 1);
    _ = c.setenv("SHELL", "/bin/bash", 1);
    try setUp();
    // It links to the second computer when it starts.
    try rig.startDaemon();
    try rig.open("1600x1000");
    // The local session under test is known by its folder.
    _ = c.chdir(try rig.folder("hosthere"));
    try rig.start(PROGRAM);
    _ = try selectedOf(1);

    rig.stage = "a session elsewhere";
    try opensByName();
}

fn openThere() !void {
    try begin();
    if (attic.daemon.len > 0) {
        rig.stage = "a session elsewhere, by its subject";
        try opensBySubject();
    }
    rig.say("PASS: the sessions of other computers open by name, and by what an assistant works on", .{});
}

fn restartAndCrash() !void {
    try begin();
    rig.stage = "after a restart";
    try startsAgain();
    rig.stage = "after a crash";
    try crashes();
    rig.say("PASS: a session comes back after a restart and after a crash", .{});
}

fn nextProgram() !void {
    try begin();
    rig.stage = "the next start";
    try nextStart();
    rig.stage = "the command line";
    try listAll();
    rig.say("PASS: every computer's sessions are remembered", .{});
}
