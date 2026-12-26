//! smoke-e2e stages about the windows of one program: each closes on its own, the program ends with the last one,
//! and what `--restore` brings back. The programs here are the stage's own, with an application id of their own, so a
//! second start reaches the first over the session bus as it does on a desktop.

const std = @import("std");
const c = @import("../c.zig").c;
const appdrive = @import("../ipc/appdrive.zig");
const clock = @import("../util/clock.zig");
const ctlsock = @import("ctlsock.zig");
const patience = @import("patience.zig");

pub const StartFn = *const fn (app_id: [:0]const u8, wl: [*:0]const u8, args: []const [*:0]const u8, env: []const [2][*:0]const u8) ?c.pid_t;

const Pane = struct { id: u32, title: []const u8 = "", cwd: []const u8 = "", focused: bool = false, zoomed: bool = false };
const Tab = struct { id: u32, window: u32, title: []const u8 = "", selected: bool = false, panes: []const Pane = &.{} };
const Listed = struct { ok: bool = false, tabs: []const Tab = &.{} };

const QUIET = [_][2][*:0]const u8{ .{ "SKETERM_WELCOME", "0" }, .{ "SHELL", "/bin/sh" } };

pub const Rig = struct {
    arena: std.mem.Allocator,
    app: *appdrive.App,
    rt: []const u8,
    wl: [*:0]const u8,
    start: StartFn,
    app_id: [:0]const u8 = "",
    pid: c.pid_t = 0,
    sock: [:0]const u8 = "",
    seen: u32 = 0,
    why: []const u8 = "",
    shells: u32 = 0,

    fn fail(self: *Rig, comptime fmt: []const u8, args: anytype) error{Failed} {
        self.why = std.fmt.allocPrint(self.arena, fmt, args) catch "out of memory";
        return error.Failed;
    }

    fn text(self: *Rig, comptime fmt: []const u8, args: anytype) [:0]const u8 {
        return std.fmt.allocPrintSentinel(self.arena, fmt, args, 0) catch @panic("out of memory");
    }

    fn pump(self: *Rig, ms: i64) void {
        const until = clock.nowMs() + ms;
        while (clock.nowMs() < until) _ = self.app.pumpOnce(20);
    }

    /// Start the program, and wait for its first window. @return that window.
    fn launch(self: *Rig, args: []const [*:0]const u8) !u32 {
        self.pid = self.start(self.app_id, self.wl, args, &QUIET) orelse return self.fail("the program did not start", .{});
        self.sock = self.text("{s}/sketerm/{d}.sock", .{ self.rt, self.pid });
        return self.newWindow("the program's first");
    }

    /// Start it once more: the running one opens what is asked for.
    fn again(self: *Rig, args: []const [*:0]const u8) !void {
        const pid = self.start(self.app_id, self.wl, args, &QUIET) orelse return self.fail("the second start failed", .{});
        const by = clock.nowMs() + patience.wait(20_000);
        while (clock.nowMs() < by) : (self.pump(50)) {
            var status: c_int = 0;
            if (c.waitpid(pid, &status, c.WNOHANG) != pid) continue;
            return if (status == 0) {} else self.fail("the second start ended with status {d}", .{status});
        }
        _ = c.kill(pid, c.SIGKILL);
        _ = c.waitpid(pid, null, 0);
        return self.fail("the second start did not hand its command to the first", .{});
    }

    /// The next toplevel that shows something. @return its id.
    fn newWindow(self: *Rig, what: []const u8) !u32 {
        const by = clock.nowMs() + patience.wait(20_000);
        while (clock.nowMs() < by) : (self.pump(50)) {
            for (self.app.windows.items) |w| {
                if (w.popup or w.id <= self.seen or w.frames == 0) continue;
                self.seen = w.id;
                return w.id;
            }
        }
        return self.fail("{s} window never came", .{what});
    }

    fn close(self: *Rig, win: u32) !void {
        self.app.closeWindow(win) catch return self.fail("window {d} could not be asked to close", .{win});
    }

    fn gone(self: *Rig, win: u32, what: []const u8) !void {
        const by = clock.nowMs() + patience.wait(10_000);
        while (self.app.winById(win) != null) : (self.pump(50))
            if (clock.nowMs() >= by) return self.fail("{s} stayed on the screen", .{what});
    }

    fn there(self: *Rig, win: u32, what: []const u8) !void {
        self.pump(300);
        if (self.app.winById(win) == null) return self.fail("{s} was closed too", .{what});
    }

    fn ask(self: *Rig, request: anytype) ?[]const u8 {
        const line = std.json.Stringify.valueAlloc(self.arena, request, .{}) catch return null;
        return ctlsock.roundtrip(self.arena, self.app, self.sock, self.text("{s}\n", .{line}));
    }

    fn tell(self: *Rig, request: anytype) !void {
        const said = self.ask(request) orelse return self.fail("the control socket did not answer", .{});
        if (std.mem.indexOf(u8, said, "\"ok\":true") == null) return self.fail("a command was refused: {s}", .{said});
    }

    fn action(self: *Rig, name: []const u8, pane: ?u32) !void {
        return self.tell(.{ .cmd = "action", .data = name, .pane = pane });
    }

    fn tabs(self: *Rig) ![]const Tab {
        const said = self.ask(.{ .cmd = "list" }) orelse return self.fail("the control socket did not answer", .{});
        const got = std.json.parseFromSliceLeaky(Listed, self.arena, said, .{ .ignore_unknown_fields = true }) catch
            return self.fail("list answered: {s}", .{said});
        return if (got.ok) got.tabs else self.fail("list answered: {s}", .{said});
    }

    /// Wait until the program lists `want` panes.
    fn panes(self: *Rig, want: usize) ![]const Tab {
        const by = clock.nowMs() + patience.wait(20_000);
        while (true) : (self.pump(100)) {
            const all = try self.tabs();
            var n: usize = 0;
            for (all) |tab| n += tab.panes.len;
            if (n == want) return all;
            if (clock.nowMs() >= by) return self.fail("{d} panes are listed, not {d}", .{ n, want });
        }
    }

    /// Type `command` in a shell that writes a file, and wait for what it wrote.
    fn typed(self: *Rig, pane: u32, command: []const u8) ![]const u8 {
        self.shells += 1;
        const path = self.text("{s}/said-{d}-{d}", .{ self.rt, self.pid, self.shells });
        const by = clock.nowMs() + patience.wait(20_000);
        while (clock.nowMs() < by) {
            // A shell that is not up yet can lose what is typed.
            try self.tell(.{ .cmd = "send-text", .pane = pane, .data = self.text("{s} > {s}.part && mv {s}.part {s}\n", .{ command, path, path, path }) });
            for (0..40) |_| {
                self.pump(50);
                if (@import("../util/readfile.zig").sized(self.arena, path, 4096) catch null) |bytes|
                    return std.mem.trim(u8, bytes, " \n");
            }
        }
        return self.fail("the shell of pane {d} did not do what was typed", .{pane});
    }

    fn shellPid(self: *Rig, pane: u32) !c.pid_t {
        return std.fmt.parseInt(c.pid_t, try self.typed(pane, "echo $$"), 10) catch self.fail("a shell gave no pid", .{});
    }

    fn shellEnds(self: *Rig, pid: c.pid_t) !void {
        const by = clock.nowMs() + patience.wait(10_000);
        while (alive(pid)) : (self.pump(50))
            if (clock.nowMs() >= by) return self.fail("the shell of the closed window still runs", .{});
    }

    /// The program ends by itself. @return an error for any other end than status 0.
    fn ends(self: *Rig) !void {
        const by = clock.nowMs() + patience.wait(20_000);
        while (clock.nowMs() < by) : (self.pump(50)) {
            var status: c_int = 0;
            if (c.waitpid(self.pid, &status, c.WNOHANG) != self.pid) continue;
            self.pid = 0;
            return if (status == 0) {} else self.fail("the program ended with status {d}", .{status});
        }
        return self.fail("the program did not end with its last window", .{});
    }

    fn stop(self: *Rig) void {
        if (self.pid <= 0) return;
        _ = c.kill(self.pid, c.SIGTERM);
        const by = clock.nowMs() + 5_000;
        while (clock.nowMs() < by) : (self.pump(50)) if (c.waitpid(self.pid, null, c.WNOHANG) == self.pid) return;
        _ = c.kill(self.pid, c.SIGKILL);
        _ = c.waitpid(self.pid, null, 0);
    }
};

fn alive(pid: c.pid_t) bool {
    return c.kill(pid, 0) == 0;
}

/// Run `body` with a program of its own. @return why it failed.
pub fn stage(allocator: std.mem.Allocator, app: *appdrive.App, rt: []const u8, wl: [*:0]const u8, app_id: [:0]const u8, start: StartFn, body: *const fn (*Rig) error{Failed}!void) ?[]const u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var rig: Rig = .{ .arena = arena.allocator(), .app = app, .rt = rt, .wl = wl, .start = start, .app_id = app_id };
    for (app.windows.items) |w| rig.seen = @max(rig.seen, w.id);
    defer rig.stop();
    body(&rig) catch {
        const S = struct {
            var why: [512]u8 = undefined;
        };
        return std.fmt.bufPrint(&S.why, "{s}", .{rig.why[0..@min(rig.why.len, S.why.len)]}) catch unreachable;
    };
    return null;
}

pub fn closeEach(rig: *Rig) error{Failed}!void {
    const first = try rig.launch(&.{});
    const pane = (try rig.panes(1))[0].panes[0].id;
    const shell = try rig.shellPid(pane);

    // Its own tab dragged out, a second start, and a cast: a window without a shell of the user's.
    try rig.tell(.{ .cmd = "new-tab" });
    _ = try rig.panes(2);
    try rig.action("detach_tab", null);
    const dragged = try rig.newWindow("the detached tab's");
    try rig.again(&.{});
    const second = try rig.newWindow("the second start's");
    const three = try rig.panes(3);
    var dragged_pane: u32 = 0;
    var second_pane: u32 = 0;
    for (three) |tab| for (tab.panes) |p| {
        if (p.id == pane) continue;
        if (dragged_pane == 0 or p.id < dragged_pane) {
            second_pane = dragged_pane;
            dragged_pane = p.id;
        } else second_pane = p.id;
    };
    const cast = rig.text("{s}/windows.cast", .{rig.rt});
    @import("../util/atomicwrite.zig").writeFile(cast, "{\"version\": 2, \"width\": 40, \"height\": 5}\n[0.1, \"o\", \"hello\\r\\n\"]\n", 0o600) catch
        return rig.fail("the cast could not be written", .{});
    try rig.again(&.{ "play", cast });
    const playing = try rig.newWindow("the cast's");

    // A list opened from the first window belongs to it.
    try rig.action("launch_app", pane);
    const tool = try rig.newWindow("the app launcher's");

    const dragged_shell = try rig.shellPid(dragged_pane);
    const second_shell = try rig.shellPid(second_pane);
    // Every window's shells can talk to the program.
    const told = try rig.typed(second_pane, "echo $SKETERM_SOCKET");
    if (!std.mem.eql(u8, told, rig.sock)) return rig.fail("a shell of the second window has the control socket \"{s}\"", .{told});

    // One shell of three is lost here, which is nothing to ask about.
    try rig.close(first);
    try rig.gone(first, "the closed first window");
    try rig.gone(tool, "a list of the closed window");
    try rig.shellEnds(shell);
    try rig.there(dragged, "the window of the detached tab");
    try rig.there(second, "the window of the second start");
    try rig.there(playing, "the cast window");
    if (!alive(dragged_shell) or !alive(second_shell)) return rig.fail("a shell of another window ended with the first window", .{});
    _ = try rig.panes(2);
    if (try rig.shellPid(second_pane) != second_shell) return rig.fail("another shell answers in the second window", .{});

    // The last tab of a window closes it, unless it is the only one.
    try rig.tell(.{ .cmd = "close-pane", .pane = dragged_pane });
    try rig.gone(dragged, "a window without a tab");
    _ = try rig.panes(1);
    try rig.tell(.{ .cmd = "close-pane", .pane = second_pane });
    try rig.shellEnds(second_shell);
    const fresh = (try rig.panes(1))[0].panes[0].id;
    if (fresh == second_pane) return rig.fail("the closed pane is still listed", .{});
    try rig.there(second, "the only terminal window");

    // The cast is left, and the program with it.
    try rig.close(second);
    try rig.gone(second, "the last terminal window");
    try rig.there(playing, "the cast window");
    if (rig.ask(.{ .cmd = "list" })) |said| {
        if (std.mem.indexOf(u8, said, "no window is open") == null) return rig.fail("without a window, list answered: {s}", .{said});
    } else return rig.fail("the control socket did not answer without a window", .{});
    try rig.again(&.{});
    const third = try rig.newWindow("a new start's");
    _ = try rig.panes(1);
    try rig.close(playing);
    try rig.gone(playing, "the cast window");

    // A logout: the windows go one after the other, and all of them come back.
    try rig.again(&.{});
    const fourth = try rig.newWindow("the last start's");
    const two = try rig.panes(2);
    try rig.tell(.{ .cmd = "split", .pane = two[0].panes[0].id, .dir = "h" });
    _ = try rig.panes(3);
    const single, const split = if (two[0].window > two[1].window) .{ third, fourth } else .{ fourth, third };
    // Longer than the time in which closes belong together.
    rig.pump(5_200);
    try rig.close(single);
    try rig.gone(single, "a window of the logout");
    try rig.close(split);
    // Two shells are asked about, and the question counts the ones of this window.
    rig.pump(600);
    if (rig.app.winById(split) == null) return rig.fail("two shells ended without a question", .{});
    rig.app.focusWindow(split) catch return rig.fail("the last window could not be activated", .{});
    rig.app.pressKey(split, "Tab") catch return rig.fail("no key reached the question", .{});
    rig.app.pressKey(split, "Return") catch return rig.fail("no key reached the question", .{});
    try rig.ends();

    _ = try rig.launch(&.{"--restore"});
    _ = try rig.newWindow("the second restored");
    const back = try rig.panes(3);
    if (back.len != 2 or back[0].window == back[1].window) return rig.fail("two windows were closed at a logout and {d} tabs came back", .{back.len});
}
