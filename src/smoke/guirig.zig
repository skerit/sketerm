//! What a small GUI rig needs before its first check, and its way out: a folder that is the
//! program's whole world, a private daemon, a display session with this process as its viewer,
//! and the program as a client of it (CLAUDE.md "Headless GUI testing"; never X).
//!
//!     pub fn main(init: std.process.Init.Minimal) !u8 {
//!         return rig.main(init, "columns", run);
//!     }
//!
//!     fn run() !void {
//!         try rig.open("1600x1000");
//!         try rig.start(.{});
//!         try rig.tell(.{ .cmd = "browser-here", .pane = 1, .data = rig.folder("files") });
//!         rig.settle();
//!         if (narrow) return rig.fail("the Name column is {d} px wide", .{width});
//!         rig.say("PASS: ...", .{});
//!     }
//!
//! A rig of several parts has `const PARTS = rig.Parts("name", &.{ .{ "ONE", one }, ... });`,
//! `pub const SUITE = PARTS.suite;` and `rig.mainOf(init, PARTS)`: each part is a run of its own.
//!
//! A module and not a value, because the environment of this process is part of it. What was
//! started here ends here, by exact pid, on every way out of `run`; after a failure there is
//! also a picture of every window in zig-out/smoke-<name>-failed-<window>.png.

const std = @import("std");
const bindir = @import("bindir.zig");
const c = @import("../c.zig").c;
const appdrive = @import("../ipc/appdrive.zig");
const clock = @import("../util/clock.zig");
const ctlsock = @import("ctlsock.zig");
const displaycli = @import("displaycli.zig");
const lifetime = @import("../util/lifetime.zig");
const mounts = @import("../util/mounts.zig");
const pathz = @import("../util/pathz.zig");
const partlist = @import("partlist.zig");
const parts = @import("parts.zig");
const patience = @import("patience.zig");
const platform = @import("../util/platform.zig");
const rigwin = @import("rigwin.zig");
const unsetEnv = @import("../util/env.zig").unset;

const SESSION = "rig";
/// Only for a rig that was killed together with its daemon's watch over it.
const TTL = "900";

pub var allocator: std.mem.Allocator = undefined;
/// What it gives lives until the rig ends: paths, answers.
pub var arena: std.mem.Allocator = undefined;
/// Runtime, configuration and state folder of everything started here.
pub var dir: [:0]const u8 = "";
pub var mux_sock: [:0]const u8 = "";
/// The display, from `open` on.
pub var app: *appdrive.App = undefined;
/// The program's window, process, application id and control socket, from `start` on.
pub var win: u32 = 0;
pub var pid: c.pid_t = 0;
pub var app_id: [:0]const u8 = "";
pub var gui_sock: [:0]const u8 = "";
/// What the program said to the last `ask`.
pub var answer: []const u8 = "";
/// What the rig is doing, for the line of a failure.
pub var stage: []const u8 = "";

var name: []const u8 = "";
var pictures: []const u8 = "";
var viewing = false;
var display_up = false;
var started: u32 = 0;
const Child = struct { pid: c.pid_t, program: bool };
var children: std.ArrayList(Child) = .empty;

const Run = *const fn () anyerror!void;

pub fn Parts(comptime rig_name: []const u8, comptime list: []const struct { [:0]const u8, Run }) type {
    return partlist.Of(rig_name, Run, list);
}

pub fn mainOf(init: std.process.Init.Minimal, comptime P: type) !u8 {
    if (parts.wanted(P.suite)) return parts.run(P.suite, init.args.vector);
    return main(init, P.name, P.mine() orelse {
        std.debug.print("smoke-{s}: FAIL: no part of that name\n", .{P.name});
        return 1;
    });
}

pub fn main(init: std.process.Init.Minimal, rig_name: []const u8, run: Run) !u8 {
    var gpa_state: std.heap.DebugAllocator(.{}) = .{};
    defer _ = gpa_state.deinit();
    allocator = gpa_state.allocator();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    arena = arena_state.allocator();
    name = rig_name;
    if (!bindir.init(init.args.vector)) return 1;
    if (platform.is_macos) {
        say("skipped (no Wayland display sessions on macOS)", .{});
        return 0;
    }
    defer end();
    begin() catch return 1;
    run() catch |err| switch (err) {
        error.Failed => return 1,
        error.Skipped => return 0,
        // The trace tells where it came from.
        else => switch (fail("{s}", .{@errorName(err)})) {
            error.Failed => return err,
        },
    };
    return 0;
}

fn begin() !void {
    if (!lifetime.arm()) return fail("lifetime fence", .{});
    _ = c.mkdir("zig-out", 0o755);
    var out_buf: [4096]u8 = undefined;
    const out = c.realpath("zig-out", &out_buf) orelse return fail("no zig-out folder", .{});
    pictures = try arena.dupe(u8, std.mem.span(@as([*:0]const u8, @ptrCast(out))));
    // Short: a daemon cannot bind a long socket path, and the program would
    // then start the INSTALLED one.
    dir = try std.fmt.allocPrintSentinel(arena, "/tmp/sk-{s}-{d}", .{ name, c.getpid() }, 0);
    if (c.mkdir(dir, 0o700) != 0) return fail("cannot make {s}", .{dir});
    for ([_][*:0]const u8{ "XDG_RUNTIME_DIR", "XDG_CONFIG_HOME", "XDG_STATE_HOME" }) |key| _ = c.setenv(key, dir, 1);
    _ = c.setenv("XDG_CACHE_HOME", try folder("cache"), 1);
    // Without this folder the first fish reads every manual page of the machine, for ten seconds of processor time.
    _ = try folder("cache/fish/generated_completions");
    for ([_][*:0]const u8{ "SKETERM_SOCKET", "SKETERM_MUX_SOCKET", "SKETERM_SESSION", "SKETERM_PANE_ID", "SKETERM_SESSION_ORIGIN_ID", "SKETERM_SSH", "DISPLAY" }) |key| _ = unsetEnv(key);
    for ([_][2][*:0]const u8{
        .{ "GDK_BACKEND", "wayland" },
        .{ "LIBGL_ALWAYS_SOFTWARE", "1" },
        .{ "GTK_A11Y", "none" },
        .{ "SKETERM_WELCOME", "0" },
        .{ "SKETERM_VERIFY_TREE", "1" },
    }) |e| _ = c.setenv(e[0], e[1], 1);
    @import("shadercache.zig").share();
    // Under a new XDG_CONFIG_HOME two threads of a program would build the
    // font cache at once, and crash.
    _ = c.system("fc-cache >/dev/null 2>&1");
}

fn end() void {
    if (viewing) app.detach();
    viewing = false;
    for (children.items) |child| if (child.program) reap(child.pid, c.SIGKILL);
    if (display_up) allocator.free(displaycli.runDisplayCli(allocator, &.{ "destroy", SESSION, "--socket", mux_sock }).out);
    display_up = false;
    while (children.pop()) |child| if (!child.program) reap(child.pid, c.SIGTERM);
    children = .empty;
    if (dir.len > 0) removeDir();
    dir = "";
    mux_sock = "";
    stage = "";
}

fn reap(child: c.pid_t, signal: c_int) void {
    _ = c.kill(child, signal);
    const until = clock.nowMs() + patience.wait(5_000);
    while (c.waitpid(child, null, c.WNOHANG) == 0) {
        if (clock.nowMs() > until) {
            say("process {d} had to be killed", .{child});
            _ = c.kill(child, c.SIGKILL);
            _ = c.waitpid(child, null, 0);
            return;
        }
        _ = c.usleep(20_000);
    }
}

/// A helper the program left behind keeps a mount below the folder (a fake
/// host's files, which are this machine's own) and tries a lost connection
/// for ever: unmounting ends it. Never look into the folder before the mount
/// is gone.
fn removeDir() void {
    var absent: u8 = 0;
    const until = clock.nowMs() + 10_000;
    while (absent < 2 and clock.nowMs() < until) : (_ = c.usleep(50_000)) {
        if (std.mem.indexOf(u8, read("/proc/mounts") orelse continue, dir) != null) {
            var at: [1024]u8 = undefined;
            if (mounts.within(dir, &at)) |mount|
                _ = c.system((std.fmt.allocPrintSentinel(arena, "fusermount3 -u -z -- '{s}'", .{mount}, 0) catch continue).ptr);
            continue;
        }
        pathz.removeTree(dir);
        absent = if (c.access(dir, c.F_OK) == 0) 0 else absent + 1;
    }
    if (absent == 0) say("left behind: {s}", .{dir});
}

// ── what the rig says ─────────────────────────────────────────────

pub fn say(comptime fmt: []const u8, args: anytype) void {
    print(platform.stdout(), fmt, args);
}

/// Say what was expected and what came instead: `return rig.fail(...)`.
pub fn fail(comptime fmt: []const u8, args: anytype) error{Failed} {
    print(platform.stderr(), "FAIL: {s}{s}" ++ fmt, .{ stage, if (stage.len > 0) ": " else "" } ++ args);
    if (viewing) for (app.windows.items) |w| if (!w.popup and w.w > 0) shotOf(w.id, "failed-{d}", .{w.id});
    return error.Failed;
}

/// The machine lacks what this rig needs: `return rig.skip(...)`.
pub fn skip(why: []const u8) error{Skipped} {
    say("SKIP: {s}", .{why});
    return error.Skipped;
}

fn print(to: ?*c.FILE, comptime fmt: []const u8, args: anytype) void {
    const line = std.fmt.allocPrintSentinel(arena, "smoke-{s}: " ++ fmt ++ "\n", .{name} ++ args, 0) catch return;
    _ = c.fputs(line, to);
    _ = c.fflush(to);
}

/// The program's window as zig-out/smoke-<name>-<stem>.png.
pub fn shot(comptime stem: []const u8, args: anytype) void {
    shotOf(win, stem, args);
}

pub fn shotOf(window: u32, comptime stem: []const u8, args: anytype) void {
    rigwin.savePng(app, window, std.fmt.allocPrintSentinel(arena, "{s}/smoke-{s}-" ++ stem ++ ".png", .{ pictures, name } ++ args, 0) catch return);
}

// ── files ─────────────────────────────────────────────────────────

/// A path below `dir`.
pub fn path(comptime fmt: []const u8, args: anytype) [:0]const u8 {
    return std.fmt.allocPrintSentinel(arena, "{s}/" ++ fmt, .{dir} ++ args, 0) catch @panic("out of memory");
}

/// Make a folder below `dir`.
pub fn folder(rel: []const u8) ![:0]const u8 {
    const at = path("{s}", .{rel});
    pathz.makeDirs(at, 0o755) catch return fail("cannot make {s}", .{at});
    return at;
}

/// Write a file below `dir`, and the folders it is in.
pub fn file(rel: []const u8, bytes: []const u8) ![:0]const u8 {
    const at = path("{s}", .{rel});
    pathz.makeParentDirs(at) catch {};
    const f = c.fopen(at, "wb") orelse return fail("cannot write {s}", .{at});
    const wrote = c.fwrite(bytes.ptr, 1, bytes.len, f);
    if (c.fclose(f) != 0 or wrote != bytes.len) return fail("cannot write {s}", .{at});
    return at;
}

/// A whole file, anywhere.
pub fn read(at: [:0]const u8) ?[]const u8 {
    const f = c.fopen(at, "rb") orelse return null;
    defer _ = c.fclose(f);
    var out: std.ArrayList(u8) = .empty;
    while (true) {
        const room = out.addManyAsSlice(arena, 16 * 1024) catch return null;
        const n = c.fread(room.ptr, 1, room.len, f);
        out.items.len -= room.len - n;
        if (n == 0) return out.items;
    }
}

pub fn waitFile(at: [:0]const u8, what: []const u8) !void {
    const until = clock.nowMs() + patience.wait(15_000);
    while (c.access(at, c.F_OK) != 0) : (_ = c.usleep(20_000))
        if (clock.nowMs() > until) return fail("{s}: {s} never appeared", .{ what, at });
}

// ── processes ─────────────────────────────────────────────────────

pub const Env = struct { [*:0]const u8, [*:0]const u8 };

/// Start a process that ends with the rig, with `env` on top of the rig's own environment.
pub fn spawn(argv: []const [*:0]const u8, env: []const Env) !c.pid_t {
    return spawnAs(argv, env, false);
}

fn spawnAs(argv: []const [*:0]const u8, env: []const Env, program: bool) !c.pid_t {
    const args = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
    for (args, argv) |*to, from| to.* = from;
    try children.ensureUnusedCapacity(arena, 1);
    const child = c.fork();
    if (child < 0) return fail("fork", .{});
    if (child == 0) {
        platform.dieWithParent();
        for (env) |e| _ = c.setenv(e[0], e[1], 1);
        _ = c.execvp(args[0].?, @ptrCast(@constCast(args.ptr)));
        c._exit(127);
    }
    children.appendAssumeCapacity(.{ .pid = child, .program = program });
    return child;
}

/// End a process of the rig before the rig ends.
pub fn stop(child: c.pid_t) void {
    for (children.items, 0..) |it, i| if (it.pid == child) {
        _ = children.orderedRemove(i);
        return reap(child, c.SIGTERM);
    };
}

/// Wait until the program has ended by itself. @return its wait status.
pub fn ended() !c_int {
    var status: c_int = 0;
    var wait = within(10_000);
    while (wait.more()) if (isOver(pid, &status)) return status;
    return fail("the program did not end", .{});
}

pub fn isOver(child: c.pid_t, status: *c_int) bool {
    if (c.waitpid(child, status, c.WNOHANG) != child) return false;
    for (children.items, 0..) |it, i| if (it.pid == child) {
        _ = children.orderedRemove(i);
        break;
    };
    return true;
}

// ── the daemon, the display and the program ───────────────────────

/// Start the private daemon. `open` does it for a rig that needs nothing in between.
pub fn startDaemon() !void {
    mux_sock = path("sketerm/mux.sock", .{});
    _ = try spawn(&.{ bindir.path(.@"sketerm-mux"), "--broker" }, &.{});
    try waitFile(mux_sock, "the private daemon");
}

/// Make a display session of `size` on the private daemon and look at it: nobody else would
/// tell the program's window its size.
pub fn open(size: []const u8) !void {
    if (mux_sock.len == 0) try startDaemon();
    const made = displaycli.runDisplayCli(allocator, &.{ "create", "--name", SESSION, "--ttl", TTL, "--size", size, "--json", "--socket", mux_sock });
    defer allocator.free(made.out);
    if (made.code != 0) return fail("display create: {s}", .{made.out});
    display_up = true;
    const reply = std.json.parseFromSliceLeaky(displaycli.CreateReply, arena, made.out, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return fail("display create printed no JSON: {s}", .{made.out});
    const display = try arena.dupeSentinel(u8, reply.environment.WAYLAND_DISPLAY, 0);
    if (display.len == 0 or display[0] != '/') return fail("display create gave no absolute WAYLAND_DISPLAY: {s}", .{made.out});
    _ = c.setenv("WAYLAND_DISPLAY", display, 1);
    app = appdrive.App.attachExisting(allocator, SESSION, null, mux_sock, null) catch
        return fail("cannot look at the display: {s}", .{appdrive.lastLaunchErr()});
    viewing = true;
}

/// A second daemon that every ssh host name leads to, with a runtime folder of its own
/// and `env` on top of the rig's environment. Before `open`: a daemon copies between hosts itself.
pub fn fakeHost(env: []const Env) !c.pid_t {
    const home = try folder("r");
    const homes = [_]Env{ .{ "XDG_RUNTIME_DIR", home }, .{ "XDG_STATE_HOME", home }, .{ "XDG_CONFIG_HOME", home } };
    const host = try spawn(&.{ bindir.path(.@"sketerm-mux"), "--broker" }, try std.mem.concat(arena, Env, &.{ &homes, env }));
    try waitFile(path("r/sketerm/mux.sock", .{}), "the other host's daemon");
    const ssh = try file("fake-ssh", try std.fmt.allocPrint(arena,
        \\#!/bin/sh
        \\if [ "$1" = "-G" ]; then printf 'hostname 127.0.0.1\n'; exit 0; fi
        \\export XDG_RUNTIME_DIR='{0s}' XDG_STATE_HOME='{0s}' XDG_CONFIG_HOME='{0s}' SKETERM_MUX_BIN='{1s}'
        \\exec '{1s}' --proxy
        \\
    , .{ home, bindir.path(.@"sketerm-mux") }));
    if (c.chmod(ssh, 0o755) != 0) return fail("cannot make {s} executable", .{ssh});
    _ = c.setenv("SKETERM_SSH", ssh, 1);
    return host;
}

pub const Start = struct {
    args: []const [*:0]const u8 = &.{},
    env: []const Env = &.{},
    /// What stands before the pid in the name of the control socket; null for a program without one.
    socket: ?[]const u8 = "",
};

/// Start the program and wait for its first window and an answer on its control socket.
/// A second program beside the first takes over `win`, `pid`, `app_id` and `gui_sock`.
pub fn start(how: Start) !void {
    const before = newestWindow();
    // No two programs are one application, also not those of another run.
    app_id = try std.fmt.allocPrintSentinel(arena, "dev.sker.sketerm.smoke.p{d}n{d}", .{ c.getpid(), started }, 0);
    started += 1;
    pid = try spawnAs(
        try std.mem.concat(arena, [*:0]const u8, &.{ &.{bindir.path(.sketerm)}, how.args }),
        try std.mem.concat(arena, Env, &.{ &.{.{ "SKETERM_APP_ID", app_id }}, how.env }),
        true,
    );
    gui_sock = if (how.socket) |prefix| path("sketerm/{s}{d}.sock", .{ prefix, pid }) else "";
    var status: c_int = 0;
    var wait = within(60_000);
    win = while (wait.more()) {
        if (newWindow(before)) |new| break new;
        if (isOver(pid, &status)) return fail("the program ended while starting (status {x})", .{@as(c_uint, @bitCast(status))});
    } else return fail("the program never showed a window", .{});
    if (how.socket == null) return settle();
    wait = within(30_000);
    while (wait.more()) {
        if (ask(struct {}, .{ .cmd = "list" }) != null) return;
    }
    return fail("the control socket {s} never answered", .{gui_sock});
}

pub fn newestWindow() u32 {
    var newest: u32 = 0;
    for (app.windows.items) |w| newest = @max(newest, w.id);
    return newest;
}

/// A window that came after `than`, once it shows something.
pub fn newWindow(than: u32) ?u32 {
    for (app.windows.items) |w| if (!w.popup and w.id > than and w.frames > 0 and w.w > 0) return w.id;
    return null;
}

/// Wait for a menu or a popover, drawn and at rest.
pub fn popup(what: []const u8) !u32 {
    var wait = within(5_000);
    while (wait.more()) for (app.windows.items) |w| if (w.popup and w.frames > 0) {
        settle();
        return w.id;
    };
    return fail("{s} did not open", .{what});
}

/// Wait until every menu and popover is closed.
pub fn noPopup() !void {
    var wait = within(5_000);
    while (wait.more()) {
        for (app.windows.items) |w| {
            if (w.popup and w.w > 0) break;
        } else return settle();
    }
    return fail("a menu or popover stayed open", .{});
}

// ── waiting ───────────────────────────────────────────────────────

/// Keep the display and GLib going for `ms`.
pub fn pump(ms: i64) void {
    const until = clock.nowMs() + ms;
    while (true) {
        _ = app.pumpOnce(@intCast(std.math.clamp(until - clock.nowMs(), 0, 20)));
        while (c.g_main_context_iteration(null, 0) != 0) {}
        if (clock.nowMs() >= until) return;
    }
}

/// `var wait = rig.within(10_000); while (wait.more()) if (there()) break; else return rig.fail(...)`
pub fn within(ms: i64) Wait {
    return .{ .until = clock.nowMs() + patience.wait(ms) };
}

pub const Wait = struct {
    until: i64,
    looked: bool = false,

    /// Whether to look again; the display is kept going between two looks.
    pub fn more(self: *Wait) bool {
        if (self.looked) {
            if (clock.nowMs() >= self.until) return false;
            pump(25);
        }
        self.looked = true;
        return true;
    }
};

/// Wait until what was done to the program so far is on its screen: the display has passed it
/// on, the program's main loop came round after that, and it draws nothing more. What it does
/// later by a timer of its own needs a wait for its result.
pub fn settle() void {
    app.awaitIntentsApplied(patience.wait(5_000)) catch {};
    const limit = clock.nowMs() + patience.wait(5_000);
    while (clock.nowMs() < limit) {
        _ = ask(struct {}, .{ .cmd = "list" });
        var frames = app.frame_seq;
        var still_since = clock.nowMs();
        while (clock.nowMs() - still_since < QUIET_MS and clock.nowMs() < limit) {
            pump(20);
            if (app.frame_seq == frames) continue;
            frames = app.frame_seq;
            still_since = clock.nowMs();
        }
        // The program answers, and drew nothing on the way to that.
        _ = ask(struct {}, .{ .cmd = "list" });
        if (app.frame_seq == frames) return;
    }
}

/// A program that has drawn nothing for this long is at rest.
const QUIET_MS = 120;

/// Give the program's window this size and wait for the result.
pub fn resize(w: i32, h: i32) !void {
    try app.resizeWindow(win, w, h);
    settle();
}

// ── the control socket ────────────────────────────────────────────

/// Send `request`, a struct, as one line of JSON. @return the program's answer, or null when it
/// gave none or one without "ok"; `answer` has its text.
pub fn ask(comptime T: type, request: anytype) ?T {
    answer = "(no answer)";
    if (gui_sock.len == 0) return null;
    const line = std.fmt.allocPrint(arena, "{f}\n", .{std.json.fmt(request, .{})}) catch return null;
    const reply = ctlsock.roundtrip(allocator, app, gui_sock, line) orelse return null;
    defer allocator.free(reply);
    answer = arena.dupe(u8, reply) catch return null;
    const how: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const ok = std.json.parseFromSliceLeaky(struct { ok: bool = false }, arena, answer, how) catch return null;
    if (!ok.ok) return null;
    return std.json.parseFromSliceLeaky(T, arena, answer, how) catch null;
}

pub const Tab = struct {
    id: u32 = 0,
    title: []const u8 = "",
    selected: bool = false,
    panes: []const struct { id: u32 = 0, cwd: ?[]const u8 = null } = &.{},
};

/// The tabs of all the program's windows, those of the window in front first.
pub fn tabs() ![]const Tab {
    return askTabs() orelse fail("no list of tabs: {s}", .{answer});
}

fn askTabs() ?[]const Tab {
    return (ask(struct { tabs: []const Tab = &.{} }, .{ .cmd = "list" }) orelse return null).tabs;
}

/// Wait until there are `want` tabs.
pub fn tabsReach(want: usize) ![]const Tab {
    var wait = within(10_000);
    while (wait.more()) if (askTabs()) |all| if (all.len == want) return all;
    return fail("{d} tabs expected, there are: {s}", .{ want, answer });
}

/// Run one of the actions that have keys and menu entries.
pub fn action(what: []const u8) !void {
    return tell(.{ .cmd = "action", .data = what });
}

/// Send a request the program must do.
pub fn tell(request: anytype) !void {
    if (ask(struct {}, request) == null) return fail("{s} was refused: {s}", .{ request.cmd, answer });
}
