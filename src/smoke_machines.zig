//! smoke-machines: "Computers and Sessions" on the REAL GUI and sketerm's
//! own compositor (CLAUDE.md "Headless GUI testing"; never X), against two
//! pretend computers behind a fake ssh, each with its own daemon.
//!
//! A session on another computer opens by name and Enter. After that
//! computer restarted, the window says what ran there, and starts it again
//! under its name, in its folder, with the command typed and not run. What
//! ran here when the window closed is offered by the next start, a computer
//! that does not answer is shown as it was last seen, and `sketerm mux list
//! --all` tells the same.
//!
//! State is read back with the `computers` control command. Screenshots land
//! in zig-out/smoke-machines-*.png. Everything created here is destroyed by
//! exact pid / session name.

const std = @import("std");
const bindir = @import("smoke/bindir.zig");
const c = @import("c.zig").c;
const unsetEnv = @import("util/env.zig").unset;
const platform = @import("util/platform.zig");
const appdrive = @import("ipc/appdrive.zig");
const clock = @import("util/clock.zig");
const smokecli = @import("smoke/displaycli.zig");
const ctlsock = @import("smoke/ctlsock.zig");
const mux_cli = @import("ipc/mux_cli.zig");

const TTL = "300";
const SESSION = "machinessmoke";
/// How long a step may take to show up. A computer is asked every five
/// seconds, on a machine that may be busy with other rigs.
const STEP_MS = 40_000;

var g_alloc: std.mem.Allocator = undefined;
var g_rt: [:0]const u8 = "";
/// The rig leaves the repository's folder before its window starts.
var g_repo: []const u8 = ".";
var g_repo_buf: [128]u8 = undefined;
var g_mux_sock: []const u8 = "";
var g_wl: [4096:0]u8 = undefined;
var g_gui_sock_buf: [256]u8 = undefined;
var g_gui_sock: [:0]const u8 = "";
var drive: ?*appdrive.App = null;
var child_pid: c.pid_t = 0;
var daemon_pid: c.pid_t = 0;
var display_ready = false;

/// A pretend computer: a runtime directory of its own with a daemon in it.
const Computer = struct {
    name: []const u8,
    dir: [:0]const u8 = "",
    pid: c.pid_t = 0,

    fn path(self: *const Computer, buf: []u8, rel: []const u8) [:0]const u8 {
        return std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ self.dir, rel }, 0) catch "";
    }

    fn start(self: *Computer) bool {
        var sock_buf: [256]u8 = undefined;
        const sock = self.path(&sock_buf, "sketerm/mux.sock");
        _ = c.unlink(sock.ptr);
        self.pid = c.fork();
        if (self.pid < 0) return false;
        if (self.pid == 0) {
            platform.dieWithParent();
            home(self.dir);
            const argv = [_:null]?[*:0]const u8{ bindir.path(.@"sketerm-mux"), "--broker", null };
            _ = c.execv(bindir.path(.@"sketerm-mux"), @ptrCast(@constCast(&argv)));
            c._exit(127);
        }
        return waitFile(sock);
    }

    /// Its daemon ends its sessions on the way out.
    fn stop(self: *Computer) void {
        if (self.pid <= 0) return;
        _ = c.kill(self.pid, c.SIGTERM);
        var status: c_int = 0;
        _ = c.waitpid(self.pid, &status, 0);
        self.pid = 0;
    }

    /// Every session gone and a new start time, which the daemon keeps
    /// beside its socket.
    fn restart(self: *Computer) bool {
        self.stop();
        var boot_buf: [256]u8 = undefined;
        const boot = self.path(&boot_buf, "sketerm/mux.sock.boot");
        var line: [256]u8 = undefined;
        const old = platform.readFileStart(boot, &line) orelse return false;
        const space = std.mem.lastIndexOfScalar(u8, old, ' ') orelse return false;
        var out: [256]u8 = undefined;
        const new = std.fmt.bufPrint(&out, "{s} {d}\n", .{ old[0..space], clock.wallMs() }) catch return false;
        return writeFile(boot, new) and self.start();
    }
};

var lab: Computer = .{ .name = "hosta" };
var attic: Computer = .{ .name = "hostb" };

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, "smoke-machines: " ++ fmt ++ "\n", args, 0) catch return;
    _ = c.fprintf(platform.stdout(), "%s", s.ptr);
    _ = c.fflush(platform.stdout());
}

fn teardown() void {
    if (drive) |app| {
        app.detach();
        drive = null;
    }
    if (child_pid > 0) {
        _ = c.kill(child_pid, c.SIGKILL);
        var status: c_int = 0;
        _ = c.waitpid(child_pid, &status, 0);
        child_pid = 0;
    }
    lab.stop();
    attic.stop();
    if (display_ready and g_mux_sock.len > 0) {
        const r = smokecli.runDisplayCli(g_alloc, &.{ "destroy", SESSION, "--socket", g_mux_sock });
        g_alloc.free(r.out);
        display_ready = false;
    }
    if (daemon_pid > 0) {
        _ = c.kill(daemon_pid, c.SIGTERM);
        var status: c_int = 0;
        _ = c.waitpid(daemon_pid, &status, 0);
        daemon_pid = 0;
    }
}

fn fail(comptime fmt: []const u8, args: anytype) u8 {
    if (drive) |app| for (app.windows.items) |w| if (!w.popup and w.w > 0) savePng(app, w.id, "failed");
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, "smoke-machines: FAIL - " ++ fmt ++ "\n", args, 0) catch "FAIL\n";
    _ = c.fprintf(platform.stderr(), "%s", s.ptr);
    teardown();
    return 1;
}

fn pumpFor(app: *appdrive.App, ms: i64) void {
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < ms) _ = app.pumpOnce(20);
}

fn savePng(app: *appdrive.App, win: u32, stem: []const u8) void {
    const png = app.screenshotPng(win, 1600, null, 0) catch return;
    defer g_alloc.free(png.png);
    var path_buf: [256]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/zig-out/smoke-machines-{s}.png", .{ g_repo, stem }, 0) catch return;
    _ = writeFile(path, png.png);
}

fn writeFile(path: [:0]const u8, bytes: []const u8) bool {
    const f = c.fopen(path.ptr, "wb") orelse return false;
    defer _ = c.fclose(f);
    return c.fwrite(bytes.ptr, 1, bytes.len, f) == bytes.len;
}

fn waitFile(path: [:0]const u8) bool {
    var waited: u32 = 0;
    while (c.access(path.ptr, c.F_OK) != 0) : (waited += 1) {
        if (waited > 200) return false;
        _ = c.usleep(50_000);
    }
    return true;
}

/// Make `dir` everything a program calls home.
fn home(dir: [:0]const u8) void {
    for ([_][*:0]const u8{ "XDG_RUNTIME_DIR", "XDG_STATE_HOME", "XDG_CONFIG_HOME", "HOME" }) |name| _ = c.setenv(name, dir.ptr, 1);
}

// ── what the window knows ─────────────────────────────────────────

const Known = struct {
    session: []const u8 = "",
    name: []const u8 = "",
    state: []const u8 = "",
    alive: bool = false,
    cwd: []const u8 = "",
    program: []const u8 = "",
    command: []const u8 = "",
    again: []const u8 = "",
};

const Listed = struct { host: []const u8 = "", label: []const u8 = "", link: []const u8 = "", sessions: []const Known = &.{} };

const Reply = struct { ok: bool = false, computers: []const Listed = &.{} };

fn ask(app: *appdrive.App, comptime T: type, request: []const u8) ?std.json.Parsed(T) {
    const reply = ctlsock.roundtrip(g_alloc, app, g_gui_sock, request) orelse return null;
    defer g_alloc.free(reply);
    const parsed = std.json.parseFromSlice(T, g_alloc, reply, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return null;
    if (parsed.value.ok) return parsed;
    parsed.deinit();
    return null;
}

fn find(r: *const Reply, label: []const u8, name: []const u8) ?*const Known {
    for (r.computers) |*m| if (std.mem.eql(u8, m.label, label)) for (m.sessions) |*s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    };
    return null;
}

/// Wait until the window's list has `name` on `label` and `want` holds.
/// The answer is the caller's to free.
fn reaches(app: *appdrive.App, what: []const u8, label: []const u8, name: []const u8, want: *const fn (*const Known) bool) ?std.json.Parsed(Reply) {
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < STEP_MS) {
        pumpFor(app, 250);
        const r = ask(app, Reply, "{\"cmd\":\"computers\"}\n") orelse continue;
        if (find(&r.value, label, name)) |s| if (want(s)) {
            say("{s}: {s} on {s}: {s}, runs \"{s}\"{s}{s}", .{ what, name, label, s.state, s.command, if (s.again.len > 0) ", again: " else "", s.again });
            return r;
        };
        r.deinit();
    }
    const r = ask(app, Reply, "{\"cmd\":\"computers\"}\n") orelse {
        say("{s}: the window's list did not answer", .{what});
        return null;
    };
    defer r.deinit();
    for (r.value.computers) |*m| {
        say("{s}: {s} ({s}) {s}", .{ what, m.label, m.host, m.link });
        for (m.sessions) |*s| say("    {s} [{s}] {s} alive={} program=\"{s}\" command=\"{s}\" cwd={s}", .{ s.name, s.session, s.state, s.alive, s.program, s.command, s.cwd });
    }
    return null;
}

const wants = struct {
    fn sleeping(s: *const Known) bool {
        return s.alive and std.mem.eql(u8, s.command, "sleep 4711");
    }
    fn gone(s: *const Known) bool {
        return !s.alive and std.mem.eql(u8, s.state, "lost") and std.mem.eql(u8, s.again, "sleep 4711");
    }
    fn waiting(s: *const Known) bool {
        return s.alive and std.mem.eql(u8, s.state, "lost") and std.mem.eql(u8, s.again, "sleep 4711");
    }
    fn unseen(s: *const Known) bool {
        return std.mem.eql(u8, s.state, "unseen");
    }
    fn there(s: *const Known) bool {
        return s.alive;
    }
    fn endedHere(s: *const Known) bool {
        return !s.alive and std.mem.eql(u8, s.state, "lost") and std.mem.eql(u8, s.again, "sleep 815");
    }
};

const Tabs = struct {
    ok: bool = false,
    tabs: []const struct { id: u32 = 0, title: []const u8 = "", selected: bool = false, panes: []const struct { id: u32 = 0, cwd: ?[]const u8 = null } = &.{} } = &.{},
};

fn tabs(app: *appdrive.App) ?std.json.Parsed(Tabs) {
    return ask(app, Tabs, "{\"cmd\":\"list\"}\n");
}

/// Wait for `want` tabs. @return the pane of the selected one.
fn tabsReach(app: *appdrive.App, want: usize) ?u32 {
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < STEP_MS) {
        pumpFor(app, 150);
        const t = tabs(app) orelse continue;
        defer t.deinit();
        if (t.value.tabs.len != want) continue;
        for (t.value.tabs) |tab| if (tab.selected and tab.panes.len > 0) return tab.panes[0].id;
    }
    if (tabs(app)) |t| {
        defer t.deinit();
        say("wanted {d} tabs, there are:", .{want});
        for (t.value.tabs) |tab| say("    \"{s}\"{s}", .{ tab.title, if (tab.selected) ", selected" else "" });
    }
    return null;
}

/// Wait until the text on `pane` ends in `line`.
fn typed(app: *appdrive.App, pane: u32, line: []const u8) bool {
    var buf: [96]u8 = undefined;
    const request = std.fmt.bufPrint(&buf, "{{\"cmd\":\"get-text\",\"pane\":{d}}}\n", .{pane}) catch return false;
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < STEP_MS) {
        pumpFor(app, 200);
        const r = ask(app, struct { ok: bool = false, text: []const u8 = "" }, request) orelse continue;
        defer r.deinit();
        if (std.mem.endsWith(u8, std.mem.trimEnd(u8, r.value.text, " \n"), line)) return true;
    }
    return false;
}

fn action(app: *appdrive.App, name: []const u8) bool {
    var buf: [96]u8 = undefined;
    const request = std.fmt.bufPrint(&buf, "{{\"cmd\":\"action\",\"data\":\"{s}\"}}\n", .{name}) catch return false;
    const parsed = ask(app, struct { ok: bool = false }, request) orelse return false;
    parsed.deinit();
    return true;
}

fn otherToplevel(app: *appdrive.App, not: u32) ?u32 {
    for (app.windows.items) |w| if (!w.popup and w.w > 0 and w.id != not) return w.id;
    return null;
}

/// Open the window and give it the keyboard.
fn openWindow(app: *appdrive.App, first: u32) ?u32 {
    if (!action(app, "app_windows")) return null;
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < STEP_MS) {
        pumpFor(app, 150);
        const id = otherToplevel(app, first) orelse continue;
        // A desktop gives a new window the focus; this compositor leaves
        // that to its viewer.
        app.focusWindow(id) catch return null;
        return id;
    }
    return null;
}

fn windowCloses(app: *appdrive.App, id: u32) bool {
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < STEP_MS) {
        pumpFor(app, 100);
        if (app.windowGone(id)) return true;
    }
    return false;
}

// ── stages ────────────────────────────────────────────────────────

/// A session elsewhere is a name and Enter away.
fn opensByName(app: *appdrive.App, first: u32) ?[]const u8 {
    const win = openWindow(app, first) orelse return "the window did not open";
    const r = reaches(app, "first look", "lab", "shop", wants.sleeping) orelse return "the other computer's session is not listed with its command";
    r.deinit();
    pumpFor(app, 500);
    savePng(app, win, "first-look");
    app.typeText(win, "shop sleep") catch return "typing a search";
    pumpFor(app, 300);
    app.pressKey(win, "Return") catch return "typing Enter";
    if (!windowCloses(app, win)) return "the window stayed open after a session was chosen";
    _ = tabsReach(app, 2) orelse return "the session did not open in a tab";
    return null;
}

/// The computer restarted: what ran there is known, and one Enter brings it
/// back as far as a second Enter in its tab.
fn startsAgain(app: *appdrive.App, first: u32) ?[]const u8 {
    if (!lab.restart()) return "restarting the pretend computer";
    const win = openWindow(app, first) orelse return "the window did not open again";
    const r = reaches(app, "restarted", "lab", "shop", wants.gone) orelse return "the session a restart ended is not offered";
    r.deinit();
    pumpFor(app, 500);
    savePng(app, win, "restarted");
    app.typeText(win, "shop") catch return "typing a search";
    pumpFor(app, 300);
    app.pressKey(win, "Return") catch return "typing Enter";
    if (!windowCloses(app, win)) return "the window stayed open after a session was started again";
    // The tab it had closed when its computer went down.
    const pane = tabsReach(app, 2) orelse return "the session did not come back in a tab";
    if (!typed(app, pane, "sleep 4711")) return "its command was not typed at the prompt";
    savePng(app, first, "typed");
    {
        const t = tabs(app) orelse return "the tab list";
        defer t.deinit();
        for (t.value.tabs) |tab| if (tab.selected) {
            const cwd = if (tab.panes.len > 0) tab.panes[0].cwd orelse "" else "";
            if (!std.mem.endsWith(u8, cwd, "/hosta/shop")) {
                say("it is in {s}", .{cwd});
                return "it did not start in its folder";
            }
        };
    }
    const waiting = reaches(app, "typed", "lab", "shop", wants.waiting) orelse return "a session whose command only stands at the prompt is not offered any more";
    waiting.deinit();
    app.focusWindow(first) catch return "focusing the first window";
    app.pressKey(first, "Return") catch return "typing Enter";
    const runs = reaches(app, "running", "lab", "shop", struct {
        fn f(s: *const Known) bool {
            return s.alive and !std.mem.eql(u8, s.state, "lost") and std.mem.eql(u8, s.program, "sleep");
        }
    }.f) orelse return "Enter did not run the typed command";
    runs.deinit();
    return null;
}

/// The program ends with a session of its own running. The next one offers
/// it, and shows a computer that does not answer as it was.
fn nextStart(app: *appdrive.App, first: u32) ?[]const u8 {
    {
        const win = openWindow(app, first) orelse return "the window did not open";
        const r = reaches(app, "second computer", "attic", "notes", wants.there) orelse return "the second computer's session is not listed";
        r.deinit();
        app.pressKey(win, "Escape") catch return "typing Escape";
        if (!windowCloses(app, win)) return "Escape did not close the window";
    }
    if (!action(app, "new_tab")) return "the new_tab action was refused";
    _ = tabsReach(app, 3) orelse return "New Tab opened no tab";
    app.focusWindow(first) catch return "focusing the first window";
    // A new tab starts where the one before it is.
    var cd_buf: [192]u8 = undefined;
    const cd = std.fmt.bufPrint(&cd_buf, "cd {s}/hosthere\n", .{g_rt}) catch return "a path";
    app.typeText(first, cd) catch return "typing a command";
    pumpFor(app, 700);
    app.typeText(first, "sleep 815\n") catch return "typing a command";
    const r = reaches(app, "here", "This computer", "hosthere", struct {
        fn f(s: *const Known) bool {
            return std.mem.eql(u8, s.command, "sleep 815");
        }
    }.f) orelse return "the command of a tab here is not known";
    r.deinit();

    attic.stop();
    say("ending the program, as a logout does", .{});
    _ = c.kill(child_pid, c.SIGTERM);
    var status: c_int = 0;
    const t0 = clock.nowMs();
    while (c.waitpid(child_pid, &status, c.WNOHANG) == 0) {
        pumpFor(app, 100);
        if (clock.nowMs() - t0 > STEP_MS) return "the program did not end";
    }
    child_pid = 0;
    var down_buf: [160]u8 = undefined;
    const down = std.fmt.bufPrintSentinel(&down_buf, "{s}/down-hostb", .{g_rt}, 0) catch return "a path";
    if (!writeFile(down, "")) return "taking the second computer off the network";
    if (!startGui()) return "starting the program again";
    const again = blk: {
        const s0 = clock.nowMs();
        while (clock.nowMs() - s0 < STEP_MS) {
            pumpFor(app, 200);
            if (otherToplevel(app, first)) |id| if (tabs(app)) |t| {
                t.deinit();
                break :blk id;
            };
        }
        return "the program did not come back";
    };
    const win = openWindow(app, again) orelse return "the window did not open after the start";
    const mine = reaches(app, "next start", "This computer", "hosthere", wants.endedHere) orelse return "what ran here is not offered after the start";
    mine.deinit();
    const theirs = reaches(app, "off the network", "attic", "notes", wants.unseen) orelse return "a computer that does not answer lost its sessions";
    theirs.deinit();
    pumpFor(app, 500);
    savePng(app, win, "next-start");
    return null;
}

/// The command line knows the same, without a window.
fn listAll() ?[]const u8 {
    const cap = smokecli.Capture.begin() orelse return "capturing the output";
    const code = mux_cli.run(g_alloc, &.{ "list", "--all", "--json" });
    const out = cap.finish(g_alloc);
    defer g_alloc.free(out);
    if (code != 0) return "`mux list --all` failed";
    const parsed = std.json.parseFromSlice([]const Listed, g_alloc, out, .{ .ignore_unknown_fields = true }) catch return "`mux list --all --json` is no JSON";
    defer parsed.deinit();
    const r: Reply = .{ .computers = parsed.value };
    const shop = find(&r, "lab", "shop") orelse return "`mux list --all` does not list the other computer's session";
    if (!shop.alive) return "`mux list --all` says it is gone";
    if (find(&r, "attic", "notes") == null) return "`mux list --all` forgot the computer that does not answer";
    say("mux list --all: {d} computers", .{parsed.value.len});
    return null;
}

/// Start the program in the display session; `g_gui_sock` is its socket.
fn startGui() bool {
    const pid = c.fork();
    if (pid < 0) return false;
    if (pid == 0) {
        platform.dieWithParent();
        var id_buf: [64]u8 = undefined;
        const app_id = std.fmt.bufPrintSentinel(&id_buf, "dev.sker.sketerm.machinessmoke.p{d}", .{c.getpid()}, 0) catch c._exit(127);
        _ = c.setenv("SKETERM_APP_ID", app_id.ptr, 1);
        _ = c.setenv("WAYLAND_DISPLAY", &g_wl, 1);
        _ = c.setenv("GDK_BACKEND", "wayland", 1);
        _ = unsetEnv("DISPLAY");
        _ = c.setenv("LIBGL_ALWAYS_SOFTWARE", "1", 1);
        _ = c.setenv("GTK_A11Y", "none", 1);
        _ = c.setenv("SKETERM_WELCOME", "0", 1);
        _ = c.setenv("SKETERM_VERIFY_TREE", "1", 1);
        const argv = [_:null]?[*:0]const u8{ bindir.path(.sketerm), "--no-save", null };
        _ = c.execv(bindir.path(.sketerm), @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    child_pid = pid;
    g_gui_sock = std.fmt.bufPrintSentinel(&g_gui_sock_buf, "{s}/sketerm/{d}.sock", .{ g_rt, pid }, 0) catch return false;
    return true;
}

/// The two pretend computers and the way to them.
fn setUp(arena: std.mem.Allocator) ?[]const u8 {
    // Both kinds of shell tell what is typed: the window gives its own the
    // scripts of this repository, one elsewhere has them from its person.
    var scripts_buf: [4096]u8 = undefined;
    const scripts = c.realpath("data/shell-integration", &scripts_buf) orelse return "no data/shell-integration here: the rig runs in the repository";
    _ = c.setenv("SKETERM_SHELL_INTEGRATION_DIR", scripts, 1);
    // The file says that a prompt has been shown: a line typed before that
    // is one sketerm does not vouch for.
    const rc = std.fmt.allocPrint(arena, ". {s}/sketerm.bash\nPROMPT_COMMAND=\"$PROMPT_COMMAND\n: > ~/prompted\"\n", .{std.mem.span(@as([*:0]const u8, @ptrCast(scripts)))}) catch return "out of memory";
    for ([_]*Computer{ &lab, &attic }) |m| {
        m.dir = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ g_rt, m.name }, 0) catch return "out of memory";
        _ = c.mkdir(m.dir.ptr, 0o700);
        var buf: [256]u8 = undefined;
        _ = c.mkdir(m.path(&buf, "shop").ptr, 0o755);
        _ = c.mkdir(m.path(&buf, "bin").ptr, 0o755);
        for ([_][]const u8{ ".bashrc", ".bash_profile" }) |name| if (!writeFile(m.path(&buf, name), rc)) return "writing a pretend computer's .bashrc";
        if (c.symlink(bindir.path(.@"sketerm-mux"), m.path(&buf, "bin/sketerm-mux").ptr) != 0) return "linking sketerm-mux";
        if (!m.start()) return "a pretend computer's daemon did not start";
    }
    const ssh = std.fmt.allocPrintSentinel(arena, "{s}/ssh", .{g_rt}, 0) catch return "out of memory";
    const script = std.fmt.allocPrint(arena,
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
        \\d="{s}/$host"
        \\if [ ! -d "$d" ] || [ -e "{s}/down-$host" ]; then echo "ssh: connect to host $host port 22: No route to host" >&2; exit 255; fi
        \\export XDG_RUNTIME_DIR="$d" XDG_STATE_HOME="$d" XDG_CONFIG_HOME="$d" HOME="$d" PATH="$d/bin:$PATH"
        \\exec /bin/sh -c "$*"
        \\
    , .{ g_rt, g_rt }) catch return "out of memory";
    if (!writeFile(ssh, script) or c.chmod(ssh.ptr, 0o755) != 0) return "writing the fake ssh";
    _ = c.setenv("SKETERM_SSH", ssh.ptr, 1);

    // One shell everywhere, and one that tells what is typed in it.
    const conf = std.fmt.allocPrintSentinel(arena, "{s}/sketerm/config.conf", .{g_rt}, 0) catch return "out of memory";
    if (!writeFile(conf,
        \\shell = /bin/bash
        \\[domain.lab]
        \\host = hosta
        \\transport = ssh
        \\[domain.attic]
        \\host = hostb
        \\transport = ssh
        \\
    )) return "writing the config";

    var cwd_buf: [256]u8 = undefined;
    if (mux_cli.run(g_alloc, &.{ "ssh:hosta", "spawn", "shop", "--cwd", lab.path(&cwd_buf, "shop") }) != 0) return "spawning a session on the first computer";
    if (mux_cli.run(g_alloc, &.{ "ssh:hostb", "spawn", "notes" }) != 0) return "spawning a session on the second computer";
    if (!waitFile(lab.path(&cwd_buf, "prompted"))) return "the session showed no prompt";
    _ = c.usleep(500_000);
    if (mux_cli.run(g_alloc, &.{ "ssh:hosta", "send", "shop", "--enter", "sleep 4711" }) != 0) return "typing into the session";
    return null;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var gpa_state: std.heap.DebugAllocator(.{}) = .{};
    defer _ = gpa_state.deinit();
    const allocator = gpa_state.allocator();
    if (!bindir.init(init.args.vector)) return 1;
    g_alloc = allocator;
    if (c.getcwd(&g_repo_buf, g_repo_buf.len)) |dir| g_repo = std.mem.span(@as([*:0]const u8, @ptrCast(dir)));

    if (platform.is_macos) {
        say("skipped (no Wayland display sessions on macOS)", .{});
        return 0;
    }
    if (!@import("util/lifetime.zig").arm()) return fail("lifetime fence", .{});

    // Short isolated runtime dir: a long socket path cannot bind and the
    // GUI would autostart the INSTALLED daemon (CLAUDE.md).
    var rt_buf: [128]u8 = undefined;
    g_rt = std.fmt.bufPrintSentinel(&rt_buf, "/tmp/skm-{d}", .{c.getpid()}, 0) catch return fail("runtime path", .{});
    _ = c.mkdir(g_rt.ptr, 0o700);
    defer @import("util/pathz.zig").removeTree(g_rt);
    home(g_rt);
    for ([_][*:0]const u8{ "SKETERM_SOCKET", "SKETERM_MUX_SOCKET", "SKETERM_SESSION", "SKETERM_PANE_ID", "SKETERM_SESSION_ORIGIN_ID" }) |name| _ = unsetEnv(name);
    _ = c.setenv("SHELL", "/bin/bash", 1);
    // The local session under test is known by its folder.
    var here_buf: [160]u8 = undefined;
    const here = std.fmt.bufPrintSentinel(&here_buf, "{s}/hosthere", .{g_rt}, 0) catch return fail("folder path", .{});
    _ = c.mkdir(here.ptr, 0o755);
    // Isolated XDG_CONFIG_HOME races pango/fontconfig unless warmed.
    _ = c.system("fc-cache >/dev/null 2>&1");

    // ── private daemon ────────────────────────────────────────────
    daemon_pid = c.fork();
    if (daemon_pid < 0) return fail("mux fork", .{});
    if (daemon_pid == 0) {
        platform.dieWithParent();
        const argv = [_:null]?[*:0]const u8{ bindir.path(.@"sketerm-mux"), "--broker", null };
        _ = c.execv(bindir.path(.@"sketerm-mux"), @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    var sock_buf: [256]u8 = undefined;
    const mux_sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/sketerm/mux.sock", .{g_rt}, 0) catch return fail("sock path", .{});
    if (!waitFile(mux_sock)) return fail("private mux socket never appeared", .{});
    g_mux_sock = mux_sock;

    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    if (setUp(arena_state.allocator())) |why| return fail("{s}", .{why});

    // ── display session + viewer (BEFORE the GUI) ─────────────────
    {
        const r = smokecli.runDisplayCli(allocator, &.{ "create", "--name", SESSION, "--ttl", TTL, "--size", "1600x1000", "--json", "--socket", mux_sock });
        defer allocator.free(r.out);
        if (r.code != 0) return fail("display create failed", .{});
        display_ready = true;
        var parsed = std.json.parseFromSlice(smokecli.CreateReply, allocator, r.out, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err|
            return fail("display create printed no JSON ({s}): {s}", .{ @errorName(err), r.out });
        defer parsed.deinit();
        const wl = parsed.value.environment.WAYLAND_DISPLAY;
        if (wl.len == 0 or wl[0] != '/') return fail("no absolute WAYLAND_DISPLAY", .{});
        _ = std.fmt.bufPrintSentinel(&g_wl, "{s}", .{wl}, 0) catch return fail("WAYLAND_DISPLAY too long", .{});
    }
    drive = appdrive.App.attachExisting(allocator, SESSION, null, mux_sock, null) catch
        return fail("could not attach a viewer", .{});
    const app = drive.?;

    _ = c.chdir(here.ptr);
    const started = startGui();
    if (!started or !app.waitFirstWindow(60_000)) return fail("the program never committed a window", .{});
    const main_win = otherToplevel(app, 0) orelse return fail("no toplevel window", .{});
    _ = tabsReach(app, 1) orelse return fail("the control socket never listed the first tab", .{});

    if (opensByName(app, main_win)) |why| return fail("a session elsewhere: {s}", .{why});
    if (startsAgain(app, main_win)) |why| return fail("after a restart: {s}", .{why});
    if (nextStart(app, main_win)) |why| return fail("the next start: {s}", .{why});
    if (listAll()) |why| return fail("{s}", .{why});

    say("PASS: every computer's sessions open, come back after a restart, and are remembered", .{});
    teardown();
    return 0;
}
