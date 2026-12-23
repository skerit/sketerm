//! Brings sessions of any computer into tabs: goes to the tab one has,
//! attaches one that runs, and starts again what a restart ended. One after
//! the other, since most of them connect to a daemon, which happens on a
//! worker (`muxtabs.AttachJob`).
//!
//! What ran in a session is typed into its shell and not run: its person
//! presses Enter, or changes the line first.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const clock = @import("../util/clock.zig");
const clipboard = @import("clipboard.zig");
const machinewatch = @import("machinewatch.zig");
const muxtabs = @import("muxtabs.zig");
const remotectl = @import("remotectl.zig");
const sessname = @import("../mux/sessname.zig");
const view = @import("../machines/view.zig");
const winmod = @import("window.zig");
const Window = winmod.Window;
const Pane = @import("pane.zig").Pane;

pub const Lease = muxtabs.Lease;

pub const Task = struct {
    /// The computer, as it is dialled; "" = this one.
    spec: []const u8,
    session: []const u8,
    origin_id: []const u8 = "",
    /// The name its person gave it, for its tab; "" = none.
    title: []const u8 = "",
    cwd: []const u8 = "",
    /// Its daemon has it; otherwise a new shell takes its place.
    alive: bool,
    /// The pane that shows it.
    pane: ?u32 = null,
    /// What to type once it is there.
    line: []const u8 = "",
    /// It is started again, and there is nothing to type: an empty shell in
    /// its folder is all that can come back.
    only_shell: bool = false,
    lease: Lease = .default,

    /// `row` of the computer `spec`, to be shown, or to go on where a
    /// restart ended it.
    pub fn of(arena: std.mem.Allocator, spec: []const u8, row: *const view.Row, again: bool) error{OutOfMemory}!Task {
        const line = if (again) try view.resumeLine(arena, row) else "";
        return .{
            .spec = spec,
            .session = row.session,
            .origin_id = row.origin_id,
            .title = row.title,
            .cwd = row.cwd,
            // A computer that does not answer is tried all the same.
            .alive = row.alive or row.state == .unseen,
            .pane = if (row.open) |o| o.token else null,
            .line = line,
            .only_shell = again and line.len == 0,
        };
    }
};

pub const Progress = struct {
    done: usize,
    of: usize,
    failed: usize,
    /// Why the last one failed; "" = it did not.
    problem: []const u8 = "",

    pub fn finished(self: Progress) bool {
        return self.done == self.of;
    }
};

/// Called after each one, on the GTK thread.
pub const Report = *const fn (Progress) void;

const Queue = struct {
    arena: std.heap.ArenaAllocator,
    win_id: u32,
    tasks: []const Task,
    report: Report,
    at: usize = 0,
    failed: usize = 0,
};

const gpa = std.heap.c_allocator;

/// The run that is going on. A second one waits for nobody: the caller asks
/// `busy` first.
var queue: ?*Queue = null;

pub fn busy() bool {
    return queue != null;
}

/// Bring `tasks` into tabs of `win`, in their order. Nothing happens while
/// another run is going on.
pub fn run(win: *Window, tasks: []const Task, report: Report) void {
    if (busy() or tasks.len == 0) return;
    const q = gpa.create(Queue) catch return;
    q.* = .{ .arena = .init(gpa), .win_id = win.id, .tasks = &.{}, .report = report };
    q.tasks = copied(q.arena.allocator(), tasks) catch {
        q.arena.deinit();
        return gpa.destroy(q);
    };
    queue = q;
    step(q);
}

fn copied(arena: std.mem.Allocator, tasks: []const Task) error{OutOfMemory}![]const Task {
    const out = try arena.dupe(Task, tasks);
    for (out) |*t| {
        inline for (.{ "spec", "session", "origin_id", "title", "cwd", "line" }) |field| @field(t, field) = try arena.dupe(u8, @field(t, field));
    }
    return out;
}

fn window(q: *const Queue) ?*Window {
    const app = c.g_application_get_default() orelse return null;
    return Window.windowById(@ptrCast(@alignCast(app)), q.win_id);
}

/// Do what can be done at once, up to the first one that needs a daemon.
fn step(q: *Queue) void {
    while (q.at < q.tasks.len) {
        const task = &q.tasks[q.at];
        const win = window(q) orelse return finish(q);
        if (task.pane) |id| if (remotectl.livePaneById(id)) |ref| {
            muxtabs.focusPaneTab(ref.win, ref.pane);
            type_(ref.pane, task.line);
            next(q, "");
            continue;
        };
        if (!task.alive and task.spec.len == 0 and sessname.isMinted(task.session)) {
            // A tab of this computer: a new one is as good as the old.
            next(q, if (newTab(win, task)) "" else "a shell could not be started");
            continue;
        }
        var reuse = machinewatch.idleConn(task.spec);
        if (muxtabs.AttachJob.start(win, .{
            .host = machinewatch.hostArg(task.spec),
            .session = task.session,
            .origin_id = if (task.alive) task.origin_id else "",
            .lease = task.lease,
            .placement = .tab,
            .fresh = if (task.alive) null else muxtabs.FreshShell.of(win, "", task.session, task.cwd),
            .reuse = reuse,
        }, onAttached, @ptrCast(q))) return;
        if (reuse) |*conn| conn.deinit();
        next(q, "out of memory");
    }
    finish(q);
}

fn next(q: *Queue, problem: []const u8) void {
    const task = &q.tasks[q.at];
    q.at += 1;
    if (problem.len > 0) q.failed += 1 else machinewatch.opened(task.spec, task.session, task.only_shell);
    q.report(.{ .done = q.at, .of = q.tasks.len, .failed = q.failed, .problem = problem });
}

fn finish(q: *Queue) void {
    queue = null;
    q.arena.deinit();
    gpa.destroy(q);
}

fn onAttached(user: ?*anyopaque, job: *muxtabs.AttachJob) void {
    const q = cast.userData(Queue, user);
    const task = &q.tasks[q.at];
    if (job.finish()) {
        if (job.pane_id) |id| if (remotectl.livePaneById(id)) |ref| {
            nameTab(ref.win, ref.pane, task.title);
            if (task.line.len > 0) typeWhenReady(id, task.line);
        };
        next(q, "");
    } else {
        const why = job.failureReason();
        next(q, if (why.len > 0) why else "its computer did not answer");
    }
    step(q);
}

fn newTab(win: *Window, task: *const Task) bool {
    const pane = win.spawnShellPaneOpts(if (task.cwd.len > 0) task.cwd else null, null) catch return false;
    const wrapper = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_widget_set_hexpand(wrapper, 1);
    c.gtk_widget_set_vexpand(wrapper, 1);
    c.gtk_box_append(@ptrCast(wrapper), pane.widget());
    const page = win.appendOrInsertTab(wrapper, .{ .leaf = pane }, false);
    c.adw_tab_page_set_title(page, "Tab");
    nameTab(win, pane, task.title);
    _ = c.gtk_widget_grab_focus(@ptrCast(pane.surface.area));
    if (task.line.len > 0) typeWhenReady(pane.id, task.line);
    return true;
}

/// Give a session's tab the name its person knows it by.
fn nameTab(win: *Window, pane: *Pane, title: []const u8) void {
    if (title.len == 0) return;
    const page = winmod.tabPageForPane(win, pane) orelse return;
    var buf: [512:0]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{title}, 0) catch return;
    c.adw_tab_page_set_title(page, z.ptr);
    c.adw_tab_page_set_tooltip(page, z.ptr);
    c.g_object_set_data(@ptrCast(@alignCast(page)), "sketerm-title-locked", @ptrCast(page));
    winmod.syncSessionTitles(win, page);
}

// ── typing ───────────────────────────────────────────────────────

/// Put `line` at the prompt of `pane`, without running it; once, however
/// often it is asked for.
fn type_(pane: *Pane, line: []const u8) void {
    const term = pane.terminal;
    if (line.len == 0) return;
    const shown = term.screen.extractScreen(gpa) catch return;
    defer gpa.free(shown);
    if (endsWithLine(shown, line)) return;
    // Unprotected, the first line of several would run.
    if (std.mem.indexOfScalar(u8, line, '\n') != null and !term.screen.bracketed_paste) return;
    clipboard.pasteText(term, line);
}

/// Whether the text on screen ends in `line`, which may be broken over
/// several rows there.
fn endsWithLine(screen: []const u8, line: []const u8) bool {
    var at = screen.len;
    var i = line.len;
    while (i > 0) {
        i -= 1;
        if (std.ascii.isWhitespace(line[i])) continue;
        while (true) {
            if (at == 0) return false;
            at -= 1;
            if (!std.ascii.isWhitespace(screen[at])) break;
        }
        if (screen[at] != line[i]) return false;
    }
    return true;
}

test "a line is found at the prompt, broken over rows too" {
    const t = std.testing;
    try t.expect(endsWithLine("~/w $ claude --resume 0f3a\n\n\n", "claude --resume 0f3a"));
    try t.expect(endsWithLine("~/w $ claude --res\nume 0f3a \n", "claude --resume 0f3a"));
    try t.expect(!endsWithLine("~/w $ claude --resume 0f3a\n~/w $ ", "claude --resume 0f3a"));
    try t.expect(!endsWithLine("0f3a", "claude --resume 0f3a"));
}

const Waiting = struct {
    pane_id: u32,
    line: []u8,
    since_ms: i64,
    /// What the screen looked like, and since when.
    look: u64 = 0,
    still_ms: i64 = 0,

    const POLL_MS = 60;
    /// A prompt that has stood this long is being read from.
    const PROMPT_MS = 150;
    /// A shell that marks no prompts is taken to be ready after this rest.
    const REST_MS = 700;
    const GIVE_UP_MS = 15_000;

    fn free(user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(Waiting, user);
        gpa.free(self.line);
        gpa.destroy(self);
    }
};

/// `type_` once the shell reads: what comes before that is echoed above the
/// prompt, or swallowed.
fn typeWhenReady(pane_id: u32, line: []const u8) void {
    const wait = gpa.create(Waiting) catch return;
    wait.* = .{ .pane_id = pane_id, .line = gpa.dupe(u8, line) catch return gpa.destroy(wait), .since_ms = clock.nowMs() };
    _ = c.g_timeout_add_full(c.G_PRIORITY_DEFAULT, Waiting.POLL_MS, @ptrCast(&onWaited), @ptrCast(wait), @ptrCast(&Waiting.free));
}

fn onWaited(user: ?*anyopaque) callconv(.c) c.gboolean {
    const wait = cast.userData(Waiting, user);
    const ref = remotectl.livePaneById(wait.pane_id) orelse return 0;
    const screen = ref.pane.terminal.screen;
    const now = clock.nowMs();
    var hash = std.hash.Wyhash.init(1);
    hash.update(std.mem.asBytes(&[_]usize{ screen.row, screen.col, screen.prompt_marks_len }));
    const look = hash.final();
    if (look != wait.look) {
        wait.look = look;
        wait.still_ms = now;
    }
    const rested = now - wait.still_ms;
    const written = screen.row != 0 or screen.col != 0;
    const ready = (screen.prompt_marks_len > 0 and rested >= Waiting.PROMPT_MS) or (written and rested >= Waiting.REST_MS);
    if (!ready and now - wait.since_ms < Waiting.GIVE_UP_MS) return 1;
    type_(ref.pane, wait.line);
    return 0;
}

test "without a known command only the shell comes back" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var row: view.Row = .{ .name = "shop", .state = .lost, .session = "shop", .program = "node" };
    try t.expect((try Task.of(arena.allocator(), "box", &row, true)).only_shell);
    try t.expect(!(try Task.of(arena.allocator(), "box", &row, false)).only_shell);
    row.command = "npm run dev";
    const again = try Task.of(arena.allocator(), "box", &row, true);
    try t.expectEqualStrings("npm run dev", again.line);
    try t.expect(!again.only_shell);
}
