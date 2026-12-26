//! "Restart Sketerm": end the program and start it anew from the file it is installed in, with the windows it had and
//! the sessions that run in them. An upgrade replaces that file under a running program.
//!
//! What the windows show is written to a file (`path`), the panes let go of their sessions instead of ending them, the
//! program closes as it does at a logout, and `exec` puts the new one in the same process. So nothing has to wait for
//! the old one's name on the session bus, and $SKETERM_SOCKET and $SKETERM_PANE_ID stay right in every shell. The
//! next first window opens what the file has, whoever started it: when the new program does not come up, the next
//! start brings everything back all the same. A daemon of an older build is handed over by that start, as by any
//! (`daemonnotice.atStart`).
//!
//! The new program is tried (`--version`) before anything closes.

const std = @import("std");
const c = @import("../c.zig").c;
const clock = @import("../util/clock.zig");
const pathz = @import("../util/pathz.zig");
const platform = @import("../util/platform.zig");
const readfile = @import("../util/readfile.zig");
const layout_mod = @import("../layout.zig");
const confirm = @import("confirm.zig");
const editorjournal = @import("editorjournal.zig");
const editorsession = @import("editorsession.zig");
const EditorView = @import("editorview.zig").EditorView;
const webface = @import("webface.zig");
const WebGroup = @import("webgroup.zig").Group;
const winsession = @import("winsession.zig");
const Window = @import("window.zig").Window;
const EditorWindow = @import("editorwin.zig").EditorWindow;
const ViewerWindow = @import("viewer.zig").ViewerWindow;

const gpa = std.heap.c_allocator;
/// How long the installed program may take to say its version.
const TRY_MS: c_uint = 15_000;
/// How long `exec` waits for the programs this one started (the browser's engine) to end.
const CHILDREN_MS: i64 = 3_000;

/// Which program this is: its id on the bus, and its name for people. Set by main before the first window.
var app_id: []const u8 = "";
pub var name: []const u8 = "Sketerm";

var target_buf: [4096:0]u8 = undefined;
var target: ?[:0]const u8 = null;
var token: ?[:0]u8 = null;
/// From the question until `exec`; a second one meanwhile is nothing new.
var busy = false;
/// The program ends to be started anew.
var wanted = false;

/// How far the names of sessions are counted: they have the pid in them, and a restart keeps that.
const SEQ_ENV = "SKETERM_RESTART_SEQ";

/// First thing, before anything can inherit the variable.
pub fn begin() void {
    const env = @import("../util/env.zig");
    const seq = env.nonEmpty(SEQ_ENV) orelse return;
    Window.session_seq = std.fmt.parseInt(u64, seq, 10) catch 0;
    _ = env.unset(SEQ_ENV);
}

pub fn init(id: []const u8, program: []const u8) void {
    app_id = id;
    name = program;
}

pub fn isWanted() bool {
    return wanted;
}

fn path(allocator: std.mem.Allocator) ![]u8 {
    const beside = try layout_mod.defaultSavePath(allocator);
    defer allocator.free(beside);
    return std.fmt.allocPrint(allocator, "{s}/restart-{s}.json", .{ std.fs.path.dirname(beside) orelse "/tmp", app_id });
}

/// The menu row and the command.
pub fn ask() void {
    if (busy) return;
    target = platform.installedPathZ(&target_buf);
    const file = target orelse return refuse("It is not known which file it was started from.");
    if (c.access(file.ptr, c.X_OK) != 0) return refuse(message("There is no program {s} any more.", .{file}));
    const argv = [_:null]?[*:0]const u8{ file.ptr, "--version", null };
    const flags = c.G_SUBPROCESS_FLAGS_STDOUT_SILENCE | c.G_SUBPROCESS_FLAGS_STDERR_SILENCE;
    const trial = c.g_subprocess_newv(@ptrCast(@constCast(&argv)), @intCast(flags), null) orelse
        return refuse(message("The program {s} does not start.", .{file}));
    busy = true;
    trial_timer = c.g_timeout_add(TRY_MS, @ptrCast(&onTrialLate), trial);
    c.g_subprocess_wait_check_async(trial, null, @ptrCast(&onTried), null);
}

var trial_timer: c.guint = 0;

fn onTrialLate(trial: ?*anyopaque) callconv(.c) c.gboolean {
    trial_timer = 0;
    c.g_subprocess_force_exit(@ptrCast(@alignCast(trial)));
    return 0;
}

fn onTried(source: [*c]c.GObject, result: ?*c.GAsyncResult, _: ?*anyopaque) callconv(.c) void {
    const trial: *c.GSubprocess = @ptrCast(@alignCast(source));
    defer c.g_object_unref(trial);
    if (trial_timer != 0) _ = c.g_source_remove(trial_timer);
    trial_timer = 0;
    busy = false;
    if (c.g_subprocess_wait_check_finish(trial, result, null) == 0)
        return refuse(message("The program {s} does not start.", .{target.?}));
    // Every window may have closed in the meantime.
    const parent = front() orelse return;
    const lost = tally();
    var text: [900:0]u8 = undefined;
    const body = lost.write(&text) orelse return go();
    busy = confirm.present(parent, .{
        .heading = message("Restart {s}?", .{name}),
        .body = body.ptr,
        .responses = &.{
            .{ .id = "cancel", .label = "Cancel", .is_default = true, .is_close = true },
            .{ .id = "restart", .label = "Restart Anyway", .appearance = .destructive },
        },
        .kick_root = parent,
    }, .{ .allocator = gpa, .cb = &onAnswer }) != null;
}

fn onAnswer(_: ?*anyopaque, answer: []const u8) void {
    busy = false;
    if (std.mem.eql(u8, answer, "restart")) go();
}

var message_buf: [4400:0]u8 = undefined;

/// For one dialog at a time, which copies it.
fn message(comptime fmt: []const u8, args: anytype) [*:0]const u8 {
    return (std.fmt.bufPrintSentinel(&message_buf, fmt, args, 0) catch return "Nothing was closed.").ptr;
}

fn refuse(why: [*:0]const u8) void {
    std.debug.print("sketerm: restart: {s}\n", .{why});
    const parent = front() orelse return;
    var body: [4500:0]u8 = undefined;
    _ = confirm.present(parent, .{
        .heading = "It cannot restart now",
        .body = (std.fmt.bufPrintSentinel(&body, "{s} Nothing was closed.", .{why}, 0) catch return).ptr,
        .responses = &.{.{ .id = "ok", .label = "OK", .is_default = true, .is_close = true }},
        .kick_root = parent,
    }, null);
}

fn front() ?*c.GtkWidget {
    const app = c.g_application_get_default() orelse return null;
    return @ptrCast(@alignCast(c.gtk_application_get_active_window(@ptrCast(@alignCast(app)))));
}

/// What a restart ends for good. All else is on disk or belongs to the daemon: copies of the file manager go on
/// there, and its transfers from one computer to another go on when the program is back.
const Lost = struct {
    private_pages: usize = 0,
    downloads: usize = 0,
    transfers: usize = 0,
    recordings: usize = 0,
    texts: usize = 0,

    /// Null when nothing is lost.
    fn write(self: Lost, buf: [:0]u8) ?[:0]const u8 {
        var w = std.Io.Writer.fixed(buf);
        w.writeAll("Windows, tabs and running shells come back. This does not:\n") catch return null;
        const before = w.end;
        for ([_]struct { usize, []const u8, []const u8 }{
            .{ self.private_pages, "private web page", "private web pages" },
            .{ self.downloads, "download of the browser that is not finished", "downloads of the browser that are not finished" },
            .{ self.transfers, "file on its way from or to a terminal", "files on their way from or to a terminal" },
            .{ self.recordings, "running recording of a window", "running recordings of windows" },
            .{ self.texts, "unsaved text that could not be kept", "unsaved texts that could not be kept" },
        }) |row| {
            const n, const one, const more = row;
            if (n > 0) w.print("\n{d} {s}", .{ n, if (n == 1) one else more }) catch break;
        }
        if (w.end == before) return null;
        const at = @min(w.end, buf.len);
        buf[at] = 0;
        return buf[0..at :0];
    }
};

/// Also writes every unsaved text to its record.
fn tally() Lost {
    var lost: Lost = .{};
    var own = Own(EditorWindow).all();
    while (own.next()) |win| lost.texts += win.storeTexts();
    const wins = windows() orelse return lost;
    defer gpa.free(wins);
    for (wins) |win| {
        for (win.app_sessions.items) |app| lost.recordings += recordings(app.terminal);
        for (win.panes.items) |pane| {
            lost.recordings += recordings(pane.terminal);
            if (pane.terminal.remote) |r| lost.transfers += @as(usize, @intFromBool(r.upload != null)) + @intFromBool(r.download != null);
            if (EditorView.fromPane(pane)) |view| lost.texts += if (view.crash_recovery) editorsession.storeAll(view) else view.dirtyCount();
            const group = WebGroup.fromPane(pane) orelse continue;
            for (group.pages.items) |page| {
                if (page.face.isPrivate()) lost.private_pages += 1;
                for (page.face.downloads.items) |d| lost.downloads += @intFromBool(d.state == .downloading or d.state == .uploading);
            }
        }
    }
    return lost;
}

fn recordings(term: anytype) usize {
    const remote = term.remote orelse return 0;
    var n: usize = 0;
    inline for (.{ remote.napps.items, remote.wsapps.items }) |apps| for (apps) |app| {
        n += app.host.recordings();
    };
    return n;
}

fn windows() ?[]*Window {
    const app = c.g_application_get_default() orelse return null;
    return Window.liveWindows(gpa, @ptrCast(@alignCast(app))) catch null;
}

fn go() void {
    write() catch |err| return refuse(message("Its windows could not be written down ({s}).", .{@errorName(err)}));
    // What a later --restore opens is what it is without a restart.
    @import("websession.zig").finish();
    winsession.finish();
    const wins = windows() orelse return;
    defer gpa.free(wins);
    for (wins) |win| for (win.panes.items) |pane| {
        if (pane.terminal.remote) |r| r.ephemeral = false;
    };
    takeToken();
    wanted = true;
    @import("secondstart.zig").beginClose();
    c.g_application_quit(c.g_application_get_default());
}

fn write() !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const shown = try winsession.collect(a, .running);
    const bytes = if (shown.len > 0)
        try layout_mod.sessionBytes(a, shown)
    else
        try Own(EditorWindow).write(a) orelse try Own(ViewerWindow).write(a) orelse return error.NoWindow;
    try layout_mod.writeBytes(try path(a), bytes);
}

/// The windows of the editor's and the viewer's own programs, which have no panes: `W` says with `saved` what one
/// shows, and `openSaved` opens it again.
fn Own(comptime W: type) type {
    return struct {
        /// Front to back.
        const File = struct { windows: []const W.Saved };

        const All = struct {
            at: ?*c.GList,

            fn next(self: *All) ?*W {
                while (self.at) |node| {
                    self.at = node.next;
                    if (W.of(@ptrCast(@alignCast(node.data orelse continue)))) |win| return win;
                }
                return null;
            }
        };

        fn all() All {
            const app = c.g_application_get_default() orelse return .{ .at = null };
            return .{ .at = c.gtk_application_get_windows(@ptrCast(@alignCast(app))) };
        }

        fn write(arena: std.mem.Allocator) !?[]u8 {
            var list: std.ArrayList(W.Saved) = .empty;
            var it = all();
            while (it.next()) |win| try list.append(arena, try win.saved(arena));
            if (list.items.len == 0) return null;
            return try std.json.Stringify.valueAlloc(arena, File{ .windows = list.items }, .{ .whitespace = .indent_2 });
        }

        fn open(allocator: std.mem.Allocator, app: ?*c.GtkApplication) bool {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const file = path(arena.allocator()) catch return false;
            const bytes = (readfile.sized(arena.allocator(), file, layout_mod.MAX_FILE_BYTES) catch null) orelse return false;
            forget(file);
            const list = (std.json.parseFromSliceLeaky(File, arena.allocator(), bytes, .{ .ignore_unknown_fields = true }) catch |err| {
                std.debug.print("sketerm: restart: cannot read {s}: {s}\n", .{ file, @errorName(err) });
                return false;
            }).windows;
            var opened = false;
            var i = list.len;
            while (i > 0) {
                i -= 1;
                if (W.openSaved(allocator, app, list[i])) |_| {
                    opened = true;
                } else |err| std.debug.print("sketerm: restart: a window failed: {s}\n", .{@errorName(err)});
            }
            return opened;
        }
    };
}

/// The editor's windows as a restart left them. False when there are none.
pub fn openEditors(allocator: std.mem.Allocator, app: ?*c.GtkApplication) bool {
    editorjournal.hold_offer = true;
    const opened = Own(EditorWindow).open(allocator, app);
    editorjournal.hold_offer = false;
    if (!opened) return false;
    var it = Own(EditorWindow).all();
    while (it.next()) |win| for (win.split.views()) |view| editorjournal.offerRecovery(view);
    editorsession.claimStrays("Unsaved text that was in no window is here now.");
    return true;
}

pub fn openViewers(allocator: std.mem.Allocator, app: ?*c.GtkApplication) bool {
    return Own(ViewerWindow).open(allocator, app);
}

/// The compositor gives the keys to a new window only for a token, which only a program that has them can get.
fn takeToken() void {
    const display = c.gdk_display_get_default() orelse return;
    const context = c.gdk_display_get_app_launch_context(display) orelse return;
    defer c.g_object_unref(context);
    const got = c.g_app_launch_context_get_startup_notify_id(@ptrCast(@alignCast(context)), null, null) orelse return;
    defer c.g_free(got);
    token = gpa.dupeSentinel(u8, std.mem.span(got), 0) catch null;
}

/// What a restart left for this program; it is taken once.
pub fn take(allocator: std.mem.Allocator) ?layout_mod.Session {
    const file = path(allocator) catch return null;
    defer allocator.free(file);
    const session = layout_mod.loadSession(allocator, file) catch |err| {
        if (err == error.BadFile) return null;
        std.debug.print("sketerm: restart: cannot read {s}: {s}\n", .{ file, @errorName(err) });
        forget(file);
        return null;
    };
    forget(file);
    return session;
}

fn forget(file: []const u8) void {
    var buf: [4096]u8 = undefined;
    _ = c.unlink(pathz.pathZ(&buf, file) catch return);
}

/// Open what `take` gave. Texts that none of the windows had are offered as after a crash.
pub fn open(first: *Window, session: layout_mod.Session) winsession.Restored {
    @import("remotectl.zig").reservePaneIds(session.list);
    editorjournal.hold_offer = true;
    webface.setRestoreAsleep(true);
    const done = winsession.restore(first, session.list);
    webface.setRestoreAsleep(false);
    editorjournal.hold_offer = false;
    if (windows()) |wins| {
        defer gpa.free(wins);
        for (wins) |win| for (win.panes.items) |pane| if (EditorView.fromPane(pane)) |view| editorjournal.offerRecovery(view);
    }
    var wants: usize = 0;
    for (session.list) |saved| wants += saved.layout.tabs.len;
    if (done.tabs < wants) @import("window.zig").showToast(first, "Not every tab came back. What ran in it still does: see Computers and Sessions.");
    return done;
}

/// Put the installed program in the place of this one, once everything of this one is taken down. Returns when no
/// program could be started at all; the next start opens the windows then.
pub fn exec(argv: [:null]const ?[*:0]const u8) void {
    const by = clock.nowMs() + CHILDREN_MS;
    while (c.waitpid(-1, null, c.WNOHANG) >= 0 and clock.nowMs() < by) _ = c.usleep(10_000);
    if (token) |t| _ = c.setenv("XDG_ACTIVATION_TOKEN", t.ptr, 1);
    var seq: [24:0]u8 = undefined;
    _ = c.setenv(SEQ_ENV, (std.fmt.bufPrintSentinel(&seq, "{d}", .{Window.session_seq}, 0) catch unreachable).ptr, 1);
    _ = @import("../ipc/webdrive.zig").markCloexecFrom(3, if (platform.is_macos) .rlimit else .close_range);
    // A test's daemons end with it by this one.
    const fence = @import("../util/lifetime.zig").inherited() catch -1;
    if (fence >= 0) _ = c.fcntl(fence, c.F_SETFD, @as(c_int, 0));
    _ = c.execv(target.?.ptr, @ptrCast(@constCast(argv.ptr)));
    std.debug.print("sketerm: restart: {s} does not start; this version goes on\n", .{target.?});
    var buf: [4096:0]u8 = undefined;
    if (platform.selfExecPathZ(&buf)) |self| _ = c.execv(self.ptr, @ptrCast(@constCast(argv.ptr)));
    std.debug.print("sketerm: restart: nothing could be started; the next start opens the windows again\n", .{});
}

const testing = std.testing;

test "a restart asks about what it ends, and about nothing else" {
    var buf: [900:0]u8 = undefined;
    try testing.expect((Lost{}).write(&buf) == null);
    const said = (Lost{ .private_pages = 1, .transfers = 2 }).write(&buf).?;
    try testing.expect(std.mem.endsWith(u8, said, "\n1 private web page\n2 files on their way from or to a terminal"));
}
