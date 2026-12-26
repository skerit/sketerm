//! The open windows as a file keeps them, and the one a terminal writes: `last.json`, when its last window closes
//! or the program is told to end.
//!
//! A window the user closes is not in it, except that the last one stays, and with it every window closed in the
//! `GRACE_MS` before: a logout closes the windows one after the other. `websession.zig` keeps pages by the same rule.

const std = @import("std");
const c = @import("../c.zig").c;
const clock = @import("../util/clock.zig");
const layout_mod = @import("../layout.zig");
const winmod = @import("window.zig");
const Window = winmod.Window;
const muxtabs = @import("muxtabs.zig");

pub const GRACE_MS: i64 = 5_000;

/// What the windows were before the first of them closed, for as long as the next close may belong to the same logout.
pub const Series = struct {
    before: ?[]u8 = null,
    at_ms: i64 = 0,

    /// A window is about to close; `take` writes down all of them, that one included.
    pub fn closing(self: *Series, allocator: std.mem.Allocator, now_ms: i64, take: *const fn (std.mem.Allocator) ?[]u8) void {
        if (self.recent(now_ms) != null) return;
        self.drop(allocator);
        self.before = take(allocator);
        self.at_ms = now_ms;
    }

    pub fn recent(self: *const Series, now_ms: i64) ?[]const u8 {
        return if (now_ms - self.at_ms <= GRACE_MS) self.before else null;
    }

    pub fn drop(self: *Series, allocator: std.mem.Allocator) void {
        if (self.before) |bytes| allocator.free(bytes);
        self.before = null;
    }
};

/// Every window with a tab worth keeping, the one used last in front.
pub fn collect(arena: std.mem.Allocator, kept: layout_mod.Kept) ![]const layout_mod.SavedWindow {
    const app: ?*c.GtkApplication = @ptrCast(@alignCast(c.g_application_get_default()));
    var out: std.ArrayList(layout_mod.SavedWindow) = .empty;
    for (try Window.liveWindows(arena, app)) |win| {
        if (win.destroying or win.popup_window) continue;
        const saved = try windowState(win, arena, kept);
        if (saved.layout.tabs.len != 0) try out.append(arena, saved);
    }
    return out.items;
}

pub fn windowState(win: *Window, arena: std.mem.Allocator, kept: layout_mod.Kept) !layout_mod.SavedWindow {
    var width: c_int = 0;
    var height: c_int = 0;
    c.gtk_window_get_default_size(@ptrCast(win.app_window), &width, &height);
    return .{
        .width = width,
        .height = height,
        .maximized = c.gtk_window_is_maximized(@ptrCast(win.app_window)) != 0,
        .dropdown = win == Window.dropdown,
        .hidden = c.gtk_widget_get_visible(win.app_window) == 0,
        .apps = if (kept == .running) try appsOf(win, arena) else &.{},
        .layout = try win.collectLayout(arena, kept),
    };
}

fn appsOf(win: *Window, arena: std.mem.Allocator) ![]const layout_mod.AppSpec {
    var out: std.ArrayList(layout_mod.AppSpec) = .empty;
    for (win.app_sessions.items) |app| {
        const remote = app.terminal.remote orelse continue;
        if (app.doomed) continue;
        try out.append(arena, .{
            .session = try arena.dupe(u8, remote.session),
            .host = if (remote.host) |host| try arena.dupe(u8, host) else "",
        });
    }
    return out.items;
}

fn openApp(win: *Window, app: layout_mod.AppSpec) void {
    _ = muxtabs.AttachJob.start(win, .{ .host = if (app.host.len > 0) app.host else null, .session = app.session }, &onApp, null);
}

fn onApp(_: ?*anyopaque, job: *muxtabs.AttachJob) void {
    if (!job.finish()) std.debug.print("sketerm: the windows of '{s}' did not come back: {s}\n", .{ job.session, job.failureReason() });
}

/// `first`: whether the window that was there already has a tab now. `shown`: whether any window is on the screen.
pub const Restored = struct { tabs: usize = 0, first: bool = false, shown: bool = false };

/// Open saved windows, one of them in `first`, which has no tab yet: the drop-down one when there is one.
pub fn restore(first: *Window, windows: []const layout_mod.SavedWindow) Restored {
    const home = for (windows, 0..) |saved, n| {
        if (saved.dropdown) break n;
    } else 0;
    var done: Restored = .{};
    // The one used last is shown last, over the others.
    var left = windows.len;
    while (left > 0) {
        left -= 1;
        const saved = windows[left];
        const win = if (left == home) first else first.spawnSecondaryWindowHidden() orelse continue;
        const tabs = fill(win, saved);
        done.tabs += tabs;
        for (saved.apps) |app| openApp(win, app);
        if (win == first) done.first = tabs != 0;
        if (tabs == 0) {
            if (win != first) win.destroyToplevel();
        } else if (!saved.hidden) {
            win.present();
            done.shown = true;
        }
    }
    return done;
}

/// One saved window beside the others; nothing when none of its tabs opens.
pub fn openBeside(beside: *Window, saved: layout_mod.SavedWindow) void {
    const win = beside.spawnSecondaryWindowHidden() orelse return;
    if (fill(win, saved) != 0) win.present() else win.destroyToplevel();
}

fn fill(win: *Window, saved: layout_mod.SavedWindow) usize {
    // A drop-down window is as large as its settings say.
    if (win != Window.dropdown or !win.config.quake_enabled) {
        if (saved.width > 0 and saved.height > 0)
            c.gtk_window_set_default_size(@ptrCast(win.app_window), saved.width, saved.height);
        if (saved.maximized) c.gtk_window_maximize(@ptrCast(win.app_window));
    }
    return win.restoreTabs(saved.layout) catch 0;
}

// ── last.json ────────────────────────────────────────────────────

var gpa: std.mem.Allocator = undefined;
/// Off in the file manager and the browser, with `--no-save`, and after a restore that lost something.
var keeping = false;
var series: Series = .{};

pub fn keep(allocator: std.mem.Allocator) void {
    gpa = allocator;
    keeping = true;
}

/// `win` closes, and nothing stops it any more.
pub fn windowClosing(win: *Window) void {
    if (!keeping or win.popup_window) return;
    series.closing(gpa, clock.nowMs(), &snapshot);
    if (Window.other(win) == null) write();
}

/// The program ends, its windows still open or just closed.
pub fn finish() void {
    if (!keeping) return;
    write();
    series.drop(gpa);
    keeping = false;
}

fn write() void {
    var taken: ?[]u8 = null;
    defer if (taken) |bytes| gpa.free(bytes);
    const bytes = series.recent(clock.nowMs()) orelse blk: {
        taken = snapshot(gpa);
        break :blk taken orelse return;
    };
    const path = layout_mod.defaultSavePath(gpa) catch return;
    defer gpa.free(path);
    layout_mod.writeBytes(path, bytes) catch |err| winmod.logActionError("save_layout", err);
}

/// "Save layout": now, and whatever `keep` says.
pub fn saveNow(allocator: std.mem.Allocator) !void {
    const bytes = snapshot(allocator) orelse return error.NothingToSave;
    defer allocator.free(bytes);
    const path = try layout_mod.defaultSavePath(allocator);
    defer allocator.free(path);
    try layout_mod.writeBytes(path, bytes);
}

/// Null when no window has a tab to keep, which leaves the file as it was.
fn snapshot(allocator: std.mem.Allocator) ?[]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const windows = collect(arena.allocator(), .ended) catch |err| {
        winmod.logActionError("save_layout", err);
        return null;
    };
    if (windows.len == 0) return null;
    return layout_mod.sessionBytes(allocator, windows) catch null;
}

pub const Last = union(enum) {
    none,
    unreadable,
    session: layout_mod.Session,

    /// Before the first window is made, which is a drop-down one only when the session had one.
    pub fn read(allocator: std.mem.Allocator, path: []const u8) Last {
        return .{ .session = layout_mod.loadSession(allocator, path) catch |err| {
            std.debug.print("sketerm: cannot load layout from {s}: {s}\n", .{ path, @errorName(err) });
            var buf: [4096]u8 = undefined;
            const z = @import("../util/pathz.zig").pathZ(&buf, path) catch return .none;
            const rc = c.access(z, c.F_OK);
            return if (rc == 0 or std.posix.errno(rc) != .NOENT) .unreadable else .none;
        } };
    }

    pub fn deinit(self: Last) void {
        if (self == .session) self.session.deinit();
    }

    pub fn dropdown(self: Last) bool {
        if (self != .session) return true;
        for (self.session.list) |saved| if (saved.dropdown) return true;
        return false;
    }

    fn tabs(self: Last) usize {
        if (self != .session) return 0;
        var n: usize = 0;
        for (self.session.list) |saved| n += saved.layout.tabs.len;
        return n;
    }

    /// `--restore`. What could not be restored whole is not written over at the end.
    pub fn open(self: Last, first: *Window) Restored {
        const done: Restored = if (self == .session) restore(first, self.session.list) else .{};
        if (self == .unreadable or done.tabs < self.tabs()) {
            keeping = false;
            std.debug.print("sketerm: restored {d}/{d} tabs; last.json stays as it is\n", .{ done.tabs, self.tabs() });
            winmod.showToast(first, "Restore incomplete. Autosave is off to protect last.json. Use Save Layout to keep changes.");
        }
        return done;
    }
};

const testing = std.testing;

fn takeForTest(allocator: std.mem.Allocator) ?[]u8 {
    const S = struct {
        var n: u8 = 0;
    };
    S.n += 1;
    return allocator.dupe(u8, &.{'0' + S.n}) catch null;
}

test "windows that close one after the other are kept as they were before the first" {
    const a = testing.allocator;
    var s: Series = .{};
    defer s.drop(a);
    try testing.expect(s.recent(0) == null);
    s.closing(a, 100, &takeForTest);
    s.closing(a, 100 + GRACE_MS, &takeForTest);
    try testing.expectEqualStrings("1", s.recent(100 + GRACE_MS).?);
    // The next one is a close of its own.
    try testing.expect(s.recent(101 + GRACE_MS) == null);
    s.closing(a, 101 + GRACE_MS, &takeForTest);
    try testing.expectEqualStrings("2", s.recent(101 + GRACE_MS).?);
}

test "a missing last.json is nothing to protect, one that cannot be read is, and an old one had one drop-down window" {
    const a = testing.allocator;
    var td = @import("../util/pathz.zig").TempDir.make("winsession") orelse return error.SkipZigTest;
    defer td.remove();
    const path = try std.fmt.allocPrint(a, "{s}/last.json", .{td.path()});
    defer a.free(path);
    try testing.expect(Last.read(a, path) == .none);
    try layout_mod.writeBytes(path, "{ \"tabs\": 3 }");
    try testing.expect(Last.read(a, path) == .unreadable);
    try layout_mod.writeBytes(path, "{ \"version\": 2, \"tabs\": [] }");
    const old = Last.read(a, path);
    defer old.deinit();
    try testing.expect(old.dropdown());
    try testing.expectEqual(@as(usize, 0), old.tabs());
}
