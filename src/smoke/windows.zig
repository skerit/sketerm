//! smoke-e2e stages about the windows of one program: each closes on its own, the program ends with the last one,
//! and what `--restore` brings back. The programs here are the stage's own, with an application id of their own, so a
//! second start reaches the first over the session bus as it does on a desktop.

const std = @import("std");
const c = @import("../c.zig").c;
const appdrive = @import("../ipc/appdrive.zig");
const clock = @import("../util/clock.zig");
const ctlsock = @import("ctlsock.zig");
const bindir = @import("bindir.zig");
const patience = @import("patience.zig");
const platform = @import("../util/platform.zig");
const ocr = @import("../util/ocr.zig");
const png = @import("../util/png.zig");
const readfile = @import("../util/readfile.zig");
const rigwin = @import("rigwin.zig");
const writeFile = @import("../util/atomicwrite.zig").writeFile;

pub const Pane = struct { id: u32, title: []const u8 = "", cwd: []const u8 = "", focused: bool = false, zoomed: bool = false };
pub const Tab = struct { id: u32, window: u32, title: []const u8 = "", selected: bool = false, panes: []const Pane = &.{} };
pub const Listed = struct { ok: bool = false, tabs: []const Tab = &.{} };

pub const Rig = struct {
    arena: std.mem.Allocator,
    app: *appdrive.App,
    rt: []const u8,
    wl: [*:0]const u8,
    app_id: [:0]const u8,
    /// What is started: the build under test, or a file that is replaced while it runs.
    program: [*:0]const u8,
    pid: c.pid_t = 0,
    sock: [:0]const u8 = "",
    /// The windows told of already.
    seen: std.ArrayList(u32) = .empty,
    why: []const u8 = "",
    shells: u32 = 0,

    pub fn fail(self: *Rig, comptime fmt: []const u8, args: anytype) error{Failed} {
        self.why = std.fmt.allocPrint(self.arena, fmt, args) catch "out of memory";
        return error.Failed;
    }

    pub fn text(self: *Rig, comptime fmt: []const u8, args: anytype) [:0]const u8 {
        return std.fmt.allocPrintSentinel(self.arena, fmt, args, 0) catch @panic("out of memory");
    }

    pub fn pump(self: *Rig, ms: i64) void {
        const until = clock.nowMs() + ms;
        while (clock.nowMs() < until) _ = self.app.pumpOnce(20);
    }

    fn start(self: *Rig, args: []const [*:0]const u8) !c.pid_t {
        const pid = c.fork();
        if (pid < 0) return self.fail("fork", .{});
        if (pid > 0) return pid;
        platform.dieWithParent();
        for ([_][2][*:0]const u8{
            .{ "SKETERM_APP_ID", self.app_id },
            .{ "WAYLAND_DISPLAY", self.wl },
            .{ "GDK_BACKEND", "wayland" },
            .{ "LIBGL_ALWAYS_SOFTWARE", "1" },
            .{ "GTK_A11Y", "none" },
            .{ "SKETERM_WELCOME", "0" },
            .{ "SKETERM_VERIFY_TREE", "1" },
            .{ "SHELL", "/bin/sh" },
        }) |entry| _ = c.setenv(entry[0], entry[1], 1);
        _ = @import("../util/env.zig").unset("DISPLAY");
        var argv: [12:null]?[*:0]const u8 = @splat(null);
        argv[0] = self.program;
        for (args, argv[1..][0..args.len]) |arg, *to| to.* = arg;
        _ = c.execv(self.program, @ptrCast(@constCast(&argv)));
        c._exit(127);
    }

    /// Start the program, and wait for its first window. @return that window.
    pub fn launch(self: *Rig, args: []const [*:0]const u8) !u32 {
        self.pid = try self.start(args);
        self.sock = self.text("{s}/sketerm/{d}.sock", .{ self.rt, self.pid });
        return self.newWindow("the program's first");
    }

    /// Start it once more: the running one opens what is asked for.
    pub fn again(self: *Rig, args: []const [*:0]const u8) !void {
        const pid = try self.start(args);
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
    pub fn newWindow(self: *Rig, what: []const u8) !u32 {
        const by = clock.nowMs() + patience.wait(20_000);
        while (clock.nowMs() < by) : (self.pump(50)) {
            for (self.app.windows.items) |w| {
                if (w.popup or w.frames == 0 or std.mem.indexOfScalar(u32, self.seen.items, w.id) != null) continue;
                self.seen.append(self.arena, w.id) catch return self.fail("out of memory", .{});
                return w.id;
            }
        }
        return self.fail("{s} window never came", .{what});
    }

    pub fn close(self: *Rig, win: u32) !void {
        self.app.closeWindow(win) catch return self.fail("window {d} could not be asked to close", .{win});
    }

    pub fn gone(self: *Rig, win: u32, what: []const u8) !void {
        const by = clock.nowMs() + patience.wait(10_000);
        while (self.app.winById(win) != null) : (self.pump(50))
            if (clock.nowMs() >= by) return self.fail("{s} stayed on the screen", .{what});
    }

    pub fn there(self: *Rig, win: u32, what: []const u8) !void {
        self.pump(300);
        if (self.app.winById(win) == null) return self.fail("{s} was closed too", .{what});
    }

    /// Wait until each of `wanted` can be read in the picture of `win`.
    fn reads(self: *Rig, win: u32, wanted: []const []const u8, what: []const u8) !void {
        if (!ocr.available()) return std.debug.print("smoke-e2e windows: tesseract unavailable; {s} is not read\n", .{what});
        const by = clock.nowMs() + patience.wait(20_000);
        while (true) : (self.pump(50)) {
            const last = clock.nowMs() >= by;
            const shot = self.app.snapshotRgba(win, null) catch return self.fail("{s} is not on the screen", .{what});
            defer self.app.allocator.free(shot.px);
            // Dim words are read at twice their size.
            const large = png.upscaleRgba(self.arena, shot.px, shot.w, shot.h, 2) catch return self.fail("out of memory", .{});
            const said = if (ocr.recognize(self.arena, large, shot.w * 2, shot.h * 2, .{ .psm = 6 })) |r| r.text else |_| "";
            const missing = for (wanted) |w| {
                if (!ocr.shows(said, w)) break w;
            } else return;
            if (!last) continue;
            rigwin.savePng(self.app, win, "zig-out/smoke-e2e-windows-unread.png");
            std.debug.print("smoke-e2e windows: {s} reads:\n{s}\n", .{ what, said });
            return self.fail("{s} does not show \"{s}\" (zig-out/smoke-e2e-windows-unread.png)", .{ what, missing });
        }
    }

    /// No window came besides the ones told of, at least 700 ms after `since`.
    pub fn noneMore(self: *Rig, since: i64, what: []const u8) !void {
        self.pump(since + 700 - clock.nowMs());
        for (self.app.windows.items) |w| if (!w.popup and std.mem.indexOfScalar(u32, self.seen.items, w.id) == null)
            return self.fail("{s} opened a window", .{what});
    }

    fn ask(self: *Rig, request: anytype) ?[]const u8 {
        const line = std.json.Stringify.valueAlloc(self.arena, request, .{}) catch return null;
        return ctlsock.roundtrip(self.arena, self.app, self.sock, self.text("{s}\n", .{line}));
    }

    fn tell(self: *Rig, request: anytype) !void {
        const said = self.ask(request) orelse return self.fail("the control socket did not answer", .{});
        if (std.mem.indexOf(u8, said, "\"ok\":true") == null) return self.fail("a command was refused: {s}", .{said});
    }

    pub fn action(self: *Rig, name: []const u8, pane: ?u32) !void {
        return self.tell(.{ .cmd = "action", .data = name, .pane = pane });
    }

    fn tabs(self: *Rig) ![]const Tab {
        const said = self.ask(.{ .cmd = "list" }) orelse return self.fail("the control socket did not answer", .{});
        const got = std.json.parseFromSliceLeaky(Listed, self.arena, said, .{ .ignore_unknown_fields = true }) catch
            return self.fail("list answered: {s}", .{said});
        return if (got.ok) got.tabs else self.fail("list answered: {s}", .{said});
    }

    /// Wait until the program lists `want` panes.
    pub fn panes(self: *Rig, want: usize) ![]const Tab {
        const by = clock.nowMs() + patience.wait(20_000);
        while (true) : (self.pump(25)) {
            const all = try self.tabs();
            var n: usize = 0;
            for (all) |tab| n += tab.panes.len;
            if (n == want) return all;
            if (clock.nowMs() >= by) return self.fail("{d} panes are listed, not {d}", .{ n, want });
        }
    }

    /// Type `command` in a shell that writes a file, and wait for what it wrote.
    pub fn typed(self: *Rig, pane: u32, command: []const u8) ![]const u8 {
        self.shells += 1;
        const path = self.text("{s}/said-{d}-{d}", .{ self.rt, self.pid, self.shells });
        const by = clock.nowMs() + patience.wait(20_000);
        while (clock.nowMs() < by) {
            // A shell that is not up yet can lose what is typed.
            try self.tell(.{ .cmd = "send-text", .pane = pane, .data = self.text("{s} > {s}.part && mv {s}.part {s}\n", .{ command, path, path, path }) });
            for (0..40) |_| {
                self.pump(50);
                if (readfile.sized(self.arena, path, 4096) catch null) |bytes|
                    return std.mem.trim(u8, bytes, " \n");
            }
        }
        return self.fail("the shell of pane {d} did not do what was typed", .{pane});
    }

    /// Wait for what a program writes in `path`.
    fn written(self: *Rig, path: []const u8, what: []const u8) ![]const u8 {
        const by = clock.nowMs() + patience.wait(20_000);
        while (clock.nowMs() < by) : (self.pump(50)) {
            const bytes = (readfile.sized(self.arena, path, 4096) catch null) orelse continue;
            if (std.mem.endsWith(u8, bytes, "\n")) return std.mem.trim(u8, bytes, " \n");
        }
        return self.fail("{s} wrote nothing", .{what});
    }

    fn shellPid(self: *Rig, pane: u32) !c.pid_t {
        // On the other computer it is the account's shell, which may know no $$.
        return std.fmt.parseInt(c.pid_t, try self.typed(pane, "sh -c 'echo $PPID'"), 10) catch self.fail("a shell gave no pid", .{});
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

pub fn alive(pid: c.pid_t) bool {
    return c.kill(pid, 0) == 0;
}

/// Run `body` with a program of its own. @return why it failed.
pub fn stage(allocator: std.mem.Allocator, app: *appdrive.App, rt: []const u8, wl: [*:0]const u8, app_id: [:0]const u8, body: *const fn (*Rig) error{Failed}!void) ?[]const u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var rig: Rig = .{ .arena = arena.allocator(), .app = app, .rt = rt, .wl = wl, .app_id = app_id, .program = bindir.path(.sketerm) };
    for (app.windows.items) |w| rig.seen.append(rig.arena, w.id) catch return "out of memory";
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
    writeFile(cast, "{\"version\": 2, \"width\": 40, \"height\": 5}\n[0.1, \"o\", \"hello\\r\\n\"]\n", 0o600) catch
        return rig.fail("the cast could not be written", .{});
    try rig.again(&.{ "play", cast });
    const playing = try rig.newWindow("the cast's");

    // A list opened from the first window belongs to it. The daemon has
    // looked for the programs of its computer, of which this one is first.
    const programs = rig.text("{s}/applications", .{rig.rt});
    _ = c.mkdir(programs.ptr, 0o700);
    writeFile(rig.text("{s}/rigproof.desktop", .{programs}), "[Desktop Entry]\nType=Application\nName=AAA Rigproof\nExec=true\nIcon=utilities-terminal\n", 0o600) catch
        return rig.fail("the program entry could not be written", .{});
    try rig.action("launch_app", pane);
    const tool = try rig.newWindow("the app launcher's");
    try rig.reads(tool, &.{ "Rigproof", "type to filter" }, "the list of programs");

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

/// What a pane is to its user, by its number: which shell, in which window and tab, zoomed or not.
const Was = struct { pane: u32, shell: c.pid_t, title: []const u8, window: u32, tab: usize, zoomed: bool, selected: bool };

fn note(rig: *Rig, all: []const Tab) error{Failed}![]const Was {
    var out: std.ArrayList(Was) = .empty;
    for (all, 0..) |tab, n| for (tab.panes) |p| {
        out.append(rig.arena, .{
            .pane = p.id,
            .shell = 0,
            .title = tab.title,
            .window = tab.window,
            .tab = n,
            .zoomed = p.zoomed,
            .selected = tab.selected,
        }) catch return rig.fail("out of memory", .{});
    };
    std.mem.sort(Was, out.items, {}, struct {
        fn less(_: void, a: Was, b: Was) bool {
            return a.pane < b.pane;
        }
    }.less);
    return out.items;
}

const UNSAVED = "not on disk yet ";

/// "Restart Sketerm", with another file in the place of the one that runs, as after an update.
pub fn restart(rig: *Rig) error{Failed}!void {
    const dir = rig.text("zig-out/smoke-e2e/upgrade-{d}", .{c.getpid()});
    defer @import("../util/pathz.zig").removeTree(dir);
    _ = c.mkdir(dir, 0o755);
    const installed = rig.text("{s}/sketerm", .{dir});
    if (c.link(bindir.path(.sketerm), installed) != 0 or c.link(bindir.path(.@"sketerm-mux"), rig.text("{s}/sketerm-mux", .{dir})) != 0)
        return rig.fail("the program could not be put in a folder of its own", .{});
    rig.program = installed;

    const doc = rig.text("{s}/restart.txt", .{rig.rt});
    writeFile(doc, "saved\n", 0o600) catch return rig.fail("the document could not be written", .{});
    // A folder is open in the tab "right".
    const folder = rig.text("{s}/restart-folder", .{rig.rt});
    _ = c.mkdir(folder, 0o700);
    writeFile(rig.text("{s}/one-file", .{folder}), "", 0o600) catch return rig.fail("the folder could not be filled", .{});
    const layout = rig.text("{s}/restart-layout.json", .{rig.rt});
    writeFile(layout, rig.text(
        \\{{"version":2,"selected_tab":1,"tabs":[
        \\{{"title":"left","title_locked":true,"tree":{{"split":{{"orientation":"horizontal","ratio":0.3,"children":[
        \\{{"pane":{{"cwd":"/","command":["/bin/sh"]}}}},{{"pane":{{"cwd":"/","command":["/bin/sh"]}}}}]}}}}}},
        \\{{"title":"far","title_locked":true,"tree":{{"pane":{{"cwd":"/","command":["/bin/sh"],"mux_session":"e2erestart","mux_host":"ssh:localhost"}}}}}},
        \\{{"title":"right","title_locked":true,"tree":{{"pane":{{"cwd":"/","command":["/bin/sh"],"browser_tabs":["local:{s}"]}}}}}}]}}
    , .{folder}), 0o600) catch return rig.fail("the layout could not be written", .{});
    const first = try rig.launch(&.{ "--layout", layout });
    try rig.again(&.{});
    const second = try rig.newWindow("the second");
    _ = try rig.panes(5);
    // The third pane stands in for the one of the other computer, until that has its session.
    const by = clock.nowMs() + patience.wait(30_000);
    const far = found: while (clock.nowMs() < by) : (rig.pump(25)) {
        for (try rig.panes(5)) |tab| if (std.mem.eql(u8, tab.title, "far") and tab.panes[0].id != 3) break :found tab.panes[0].id;
    } else return rig.fail("the session of the other computer never came", .{});

    var listed = try rig.panes(5);
    const own = listed[if (std.mem.eql(u8, listed[0].title, "left") or std.mem.eql(u8, listed[0].title, "far") or std.mem.eql(u8, listed[0].title, "right")) listed.len - 1 else 0].panes[0].id;
    var left: []const Pane = &.{};
    var files: u32 = 0;
    for (listed) |tab| if (std.mem.eql(u8, tab.title, "left")) {
        left = tab.panes;
    } else if (std.mem.eql(u8, tab.title, "right")) {
        files = tab.panes[0].id;
    };
    if (left.len != 2) return rig.fail("the split of the layout is not there", .{});
    try rig.tell(.{ .cmd = "split", .pane = own, .dir = "v" });
    listed = try rig.panes(6);
    var words: u32 = 0;
    for (listed) |tab| for (tab.panes) |p| {
        if (p.id > words) words = p.id;
    };
    // Text nobody saved, in the new half of the second window, and the other half fills the tab.
    try rig.tell(.{ .cmd = "editor-here", .pane = words, .data = doc });
    rig.pump(700);
    try rig.tell(.{ .cmd = "send-text", .pane = words, .data = UNSAVED });
    try rig.tell(.{ .cmd = "focus", .pane = own });
    rig.pump(300);
    try rig.action("zoom_pane", null);

    // A program that runs in one of the shells, and what the others know of themselves.
    const before = @constCast(try note(rig, try rig.panes(6)));
    for (before) |*was| if (was.pane != words and was.pane != files) {
        was.shell = try rig.shellPid(was.pane);
    };
    const busy = left[1].id;
    const busy_file = rig.text("{s}/busy", .{rig.rt});
    try rig.tell(.{ .cmd = "send-text", .pane = busy, .data = rig.text("sh -c 'echo $$ > {s}; while read line; do echo $line > {s}; done'\n", .{ busy_file, busy_file }) });
    const busy_pid = try rig.written(busy_file, "the program in a shell");
    const pane_before = try rig.typed(own, "echo $SKETERM_PANE_ID $SKETERM_SOCKET");

    // The update: the file that runs is gone, and another one has its name.
    const started = rig.text("{s}/started", .{rig.rt});
    var real: [4096:0]u8 = undefined;
    if (c.realpath(bindir.path(.sketerm), &real) == null) return rig.fail("the program has no path", .{});
    writeFile(installed, rig.text("#!/bin/sh\necho \"$@\" >> {s}\nexec {s} \"$@\"\n", .{ started, std.mem.sliceTo(&real, 0) }), 0o755) catch
        return rig.fail("the program could not be replaced", .{});

    const pid = rig.pid;
    try rig.action("restart", null);
    try rig.gone(first, "the first window of the old program");
    try rig.gone(second, "the second window of the old program");
    _ = try rig.newWindow("the first restarted");
    _ = try rig.newWindow("the second restarted");
    var status: c_int = 0;
    if (c.waitpid(pid, &status, c.WNOHANG) != 0) return rig.fail("the program ended instead of starting anew ({d})", .{status});
    const args = readfile.sized(rig.arena, started, 4096) catch null orelse return rig.fail("the installed program was not the one started", .{});
    if (std.mem.indexOf(u8, args, "--version") == null) return rig.fail("the installed program was not tried first", .{});

    const until = clock.nowMs() + patience.wait(30_000);
    const after = back: while (true) : (rig.pump(25)) {
        const now = try note(rig, try rig.panes(6));
        var same = true;
        for (before, now) |was, is| same = same and was.pane == is.pane;
        if (same) break :back now;
        if (clock.nowMs() >= until) return rig.fail("the panes have other numbers than before the restart", .{});
    };
    for (before, after) |was, is| {
        if (!std.mem.eql(u8, was.title, is.title) and was.pane != own and was.pane != words) return rig.fail("tab \"{s}\" came back as \"{s}\"", .{ was.title, is.title });
        if (was.zoomed != is.zoomed) return rig.fail("pane {d} was zoomed or not, and now it is the other", .{was.pane});
        if (was.selected != is.selected) return rig.fail("another tab than \"{s}\" is in front", .{was.title});
        for (before, after) |was2, is2| {
            if ((was.window == was2.window) != (is.window == is2.window)) return rig.fail("the panes are spread over the windows differently", .{});
            if ((was.tab == was2.tab) != (is.tab == is2.tab)) return rig.fail("the panes are spread over the tabs differently", .{});
            if (was.window == was2.window and (was.tab < was2.tab) != (is.tab < is2.tab)) return rig.fail("the tabs are in another order", .{});
        }
        if (was.shell != 0 and was.pane != busy and try rig.shellPid(was.pane) != was.shell)
            return rig.fail("pane {d} has another shell", .{was.pane});
    }
    if (far == own) return rig.fail("two panes have one number", .{});
    _ = c.unlink(busy_file);
    try rig.tell(.{ .cmd = "send-text", .pane = busy, .data = "still here\n" });
    if (!std.mem.eql(u8, try rig.written(busy_file, "the program that ran on"), "still here")) return rig.fail("the program in a shell was not the same", .{});
    if (!alive(std.fmt.parseInt(c.pid_t, busy_pid, 10) catch 0)) return rig.fail("the program in a shell ended", .{});
    if (!std.mem.eql(u8, try rig.typed(own, "echo $SKETERM_PANE_ID $SKETERM_SOCKET"), pane_before)) return rig.fail("a shell knows itself by another number", .{});

    // The words are back, and only there: not saved, and not offered as after a crash.
    const said = rig.ask(.{ .cmd = "get-text", .pane = words }) orelse return rig.fail("the editor did not answer", .{});
    if (std.mem.indexOf(u8, said, UNSAVED ++ "saved") == null) return rig.fail("the unsaved text did not come back: {s}", .{said});
    const disk = readfile.sized(rig.arena, doc, 4096) catch null orelse "";
    if (!std.mem.eql(u8, disk, "saved\n")) return rig.fail("the restart saved a document nobody saved", .{});

    const rows = rig.ask(.{ .cmd = "browser-rows", .pane = files }) orelse return rig.fail("the files did not answer", .{});
    if (std.mem.indexOf(u8, rows, rig.text("\"path\":\"{s}\"", .{folder})) == null or std.mem.indexOf(u8, rows, "\"n_items\":1,") == null) return rig.fail("the folder did not come back: {s}", .{rows});

    // A new shell gets a name of its own beside them.
    try rig.tell(.{ .cmd = "new-tab" });
    _ = try rig.panes(7);
    // They are the windows' own sessions again: closing one ends its shell.
    try rig.tell(.{ .cmd = "close-pane", .pane = left[0].id });
    for (before) |was| if (was.pane == left[0].id) try rig.shellEnds(was.shell);
}
