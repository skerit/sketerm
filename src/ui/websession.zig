//! The browser remembers its windows and tabs: `sketerm web` writes them to
//! `web-session.json` as they change, and opens them again at its next start.
//!
//! What it writes is what a layout writes (`winlayout.collectLayout`), once
//! per window, so nesting, splits, containers and scroll positions come back;
//! a private page is in neither. A restored page loads when it is first
//! shown (`WebFace.asleep`), or forty tabs would load at once.
//!
//! A window the user closes leaves the session, except that the last one
//! stays, and with it every window closed in the `GRACE_MS` before: a logout
//! closes the windows one after the other.
//!
//! It also remembers what was closed since the start, for Reopen Closed Tab.
//! That is in memory only, and private pages are not in it either.

const std = @import("std");
const c = @import("../c.zig").c;
const atomicwrite = @import("../util/atomicwrite.zig");
const clock = @import("../util/clock.zig");
const profile = @import("../util/profile.zig");
const readfile = @import("../util/readfile.zig");
const layout_mod = @import("../layout.zig");
const web_model = @import("../web/model.zig");
const webface = @import("webface.zig");
const webgroup = @import("webgroup.zig");
const Window = @import("window.zig").Window;

pub const SavedWindow = struct {
    width: i32 = 0,
    height: i32 = 0,
    maximized: bool = false,
    layout: layout_mod.Layout,
};

pub const Session = struct {
    version: u32 = 1,
    windows: []const SavedWindow = &.{},
};

const SAVE_AFTER_MS: c_uint = 2_000;
const GRACE_MS: i64 = 5_000;
const MAX_CLOSED: usize = 25;
const MAX_BYTES: usize = 16 * 1024 * 1024;

/// Something closed, as the JSON of its `PageState`, `TabSpec` or
/// `SavedWindow`.
const Closed = struct { kind: enum { page, tab, window }, json: []u8 };

const State = struct {
    /// `web_restore_tabs`.
    enabled: bool = true,
    /// Off until the last session is open again, and once the last window
    /// was written: what a dying browser looks like is no session.
    live: bool = false,
    timer: c.guint = 0,
    /// The hash of what is in the file, to write only what is new.
    written: u64 = 0,
    /// The session as it was before the first window of a series closed.
    before_close: ?[]u8 = null,
    before_close_ms: i64 = 0,
    closed: std.ArrayList(Closed) = .empty,
    gpa: std.mem.Allocator = undefined,
};
var state: State = .{};

/// The setting, at start and when it changes. Off forgets what was kept.
pub fn setEnabled(on: bool) void {
    if (state.enabled == on) return;
    state.enabled = on;
    if (!state.live) return;
    if (on) return touch();
    dropTimer();
    forget(state.gpa);
}

/// Open the last session, its first window in `first`.
/// @return whether `first` has a tab now.
pub fn start(gpa: std.mem.Allocator, first: *Window) bool {
    state.gpa = gpa;
    defer state.live = true;
    if (!state.enabled) {
        forget(gpa);
        return false;
    }
    const path = filePath(gpa) catch return false;
    defer gpa.free(path);
    const parsed = load(gpa, path) catch |err| {
        // Nothing was kept, or it cannot be read: the next save replaces it.
        if (err != error.BadFile) std.debug.print("sketerm: browser session: cannot read {s}: {s}\n", .{ path, @errorName(err) });
        return false;
    };
    defer parsed.deinit();
    webface.setRestoreAsleep(true);
    defer webface.setRestoreAsleep(false);
    var opened = false;
    for (parsed.value.windows) |saved| {
        if (!opened) opened = fill(first, saved) else openWindow(first, saved);
    }
    return opened;
}

fn openWindow(beside: *Window, saved: SavedWindow) void {
    const win = beside.spawnSecondaryWindowHidden() orelse return;
    if (fill(win, saved)) c.gtk_window_present(@ptrCast(win.app_window)) else win.destroyToplevel();
}

fn fill(win: *Window, saved: SavedWindow) bool {
    if (saved.width > 0 and saved.height > 0)
        c.gtk_window_set_default_size(@ptrCast(win.app_window), saved.width, saved.height);
    if (saved.maximized) c.gtk_window_maximize(@ptrCast(win.app_window));
    return (win.restoreTabs(saved.layout) catch 0) != 0;
}

/// A tab opened, closed, moved on or came to the front.
pub fn touch() void {
    if (!state.live or !state.enabled or state.timer != 0) return;
    state.timer = c.g_timeout_add(SAVE_AFTER_MS, @ptrCast(&onTimer), null);
}

fn onTimer(_: ?*anyopaque) callconv(.c) c.gboolean {
    state.timer = 0;
    dropBeforeClose();
    if (snapshot(state.gpa)) |bytes| {
        defer state.gpa.free(bytes);
        write(bytes);
    }
    return 0;
}

/// `win` closes, and nothing stops it any more.
pub fn windowClosing(win: *Window) void {
    if (!state.live or win.popup_window) return;
    const others = othersOpen(win);
    if (others) windowClosed(win);
    if (!state.enabled) return;
    const now = clock.nowMs();
    if (state.before_close == null or now - state.before_close_ms > GRACE_MS) {
        dropBeforeClose();
        state.before_close = snapshot(state.gpa);
        state.before_close_ms = now;
    }
    dropTimer();
    if (others) {
        state.timer = c.g_timeout_add(@intCast(GRACE_MS), @ptrCast(&onTimer), null);
    } else finish();
}

/// The browser ends, its windows still open or just closed.
pub fn finish() void {
    if (!state.live) return;
    state.live = false;
    dropTimer();
    defer forgetClosed();
    defer dropBeforeClose();
    if (!state.enabled) return;
    const recent = state.before_close != null and clock.nowMs() - state.before_close_ms <= GRACE_MS;
    if (recent) return write(state.before_close.?);
    const bytes = snapshot(state.gpa) orelse return;
    defer state.gpa.free(bytes);
    write(bytes);
}

fn dropTimer() void {
    if (state.timer != 0) _ = c.g_source_remove(state.timer);
    state.timer = 0;
}

fn dropBeforeClose() void {
    if (state.before_close) |bytes| state.gpa.free(bytes);
    state.before_close = null;
}

fn othersOpen(win: *Window) bool {
    const wins = liveWindows(state.gpa) orelse return false;
    defer state.gpa.free(wins);
    for (wins) |w| if (w != win and !w.popup_window and !w.destroying) return true;
    return false;
}

fn liveWindows(gpa: std.mem.Allocator) ?[]*Window {
    const app = c.g_application_get_default() orelse return null;
    return Window.liveWindows(gpa, @ptrCast(@alignCast(app))) catch null;
}

/// Every open window as JSON; null when none has a tab worth keeping, which
/// leaves the file as it was.
fn snapshot(gpa: std.mem.Allocator) ?[]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.ArrayList(SavedWindow) = .empty;
    for (liveWindows(arena) orelse return null) |win| {
        if (win.destroying or win.popup_window) continue;
        const saved = windowState(win, arena) catch |err| {
            std.debug.print("sketerm: browser session: a window could not be kept: {s}\n", .{@errorName(err)});
            return null;
        };
        if (saved.layout.tabs.len == 0) continue;
        out.append(arena, saved) catch return null;
    }
    if (out.items.len == 0) return null;
    return std.json.Stringify.valueAlloc(gpa, Session{ .windows = out.items }, .{}) catch null;
}

fn windowState(win: *Window, arena: std.mem.Allocator) !SavedWindow {
    var width: c_int = 0;
    var height: c_int = 0;
    c.gtk_window_get_default_size(@ptrCast(win.app_window), &width, &height);
    return .{
        .width = width,
        .height = height,
        .maximized = c.gtk_window_is_maximized(@ptrCast(win.app_window)) != 0,
        .layout = try win.collectLayout(arena),
    };
}

// ── what was closed ──────────────────────────────────────────────

/// One page of a browser with several (`webgroup.zig`) closes.
pub fn pageClosed(face: *webface.WebFace) void {
    if (!state.live or !face.isKept()) return;
    var arena = std.heap.ArenaAllocator.init(state.gpa);
    defer arena.deinit();
    const page = face.pageState(arena.allocator()) catch return;
    if (page.url.len != 0) remember(.page, page);
}

/// A tab of `win` closes with everything in it.
pub fn tabClosed(win: *Window, tab: *c.AdwTabPage) void {
    if (!state.live or win.popup_window) return;
    var arena = std.heap.ArenaAllocator.init(state.gpa);
    defer arena.deinit();
    const spec = (win.tabSpec(arena.allocator(), tab) catch return) orelse return;
    if (hasAddress(spec.tree)) remember(.tab, spec);
}

fn windowClosed(win: *Window) void {
    var arena = std.heap.ArenaAllocator.init(state.gpa);
    defer arena.deinit();
    const saved = windowState(win, arena.allocator()) catch return;
    for (saved.layout.tabs) |tab| if (hasAddress(tab.tree)) return remember(.window, saved);
}

/// Whether there is a page to go back to: a blank tab is not worth a key.
fn hasAddress(tree: layout_mod.Tree) bool {
    switch (tree) {
        .pane => |pane| {
            const web = pane.web orelse return true;
            for (web.pages) |page| if (page.url.len != 0) return true;
            return false;
        },
        .split => |split| {
            for (split.children) |child| if (hasAddress(child)) return true;
            return false;
        },
    }
}

fn remember(kind: @FieldType(Closed, "kind"), value: anytype) void {
    const json = std.json.Stringify.valueAlloc(state.gpa, value, .{}) catch return;
    if (state.closed.items.len == MAX_CLOSED) state.gpa.free(state.closed.orderedRemove(0).json);
    state.closed.append(state.gpa, .{ .kind = kind, .json = json }) catch state.gpa.free(json);
}

fn forgetClosed() void {
    for (state.closed.items) |it| state.gpa.free(it.json);
    state.closed.clearAndFree(state.gpa);
}

pub fn canReopen() bool {
    return state.closed.items.len != 0;
}

/// Bring back what was closed last, a tab in `win`.
pub fn reopen(win: *Window) void {
    const last = state.closed.pop() orelse return;
    defer state.gpa.free(last.json);
    const err = switch (last.kind) {
        .page => reopenPage(win, last.json),
        .tab => reopenTab(win, last.json),
        .window => reopenWindow(win, last.json),
    };
    err catch |e| std.debug.print("sketerm: browser session: cannot reopen: {s}\n", .{@errorName(e)});
}

const read_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };

fn reopenPage(win: *Window, json: []const u8) !void {
    const page = try std.json.parseFromSlice(web_model.PageState, state.gpa, json, read_options);
    defer page.deinit();
    if (win.browserPagesInSidebar()) if (win.selectedTabPane()) |pane| if (webgroup.Group.fromPane(pane)) |group| {
        group.setActive(try webface.WebFace.attachPageSaved(state.gpa, group, page.value, null));
        return;
    };
    try win.newSavedWebTab(page.value);
}

fn reopenTab(win: *Window, json: []const u8) !void {
    const tab = try std.json.parseFromSlice(layout_mod.TabSpec, state.gpa, json, read_options);
    defer tab.deinit();
    try win.newTabFromSpec(tab.value, false);
    if (win.selectedTabPane()) |pane| pane.focusFace();
}

fn reopenWindow(win: *Window, json: []const u8) !void {
    const saved = try std.json.parseFromSlice(SavedWindow, state.gpa, json, read_options);
    defer saved.deinit();
    webface.setRestoreAsleep(true);
    defer webface.setRestoreAsleep(false);
    openWindow(win, saved.value);
}

fn write(bytes: []const u8) void {
    const hash = std.hash.Wyhash.hash(0, bytes);
    if (hash == state.written) return;
    const path = filePath(state.gpa) catch return;
    defer state.gpa.free(path);
    save(path, bytes) catch |err| return std.debug.print("sketerm: browser session: cannot write {s}: {s}\n", .{ path, @errorName(err) });
    state.written = hash;
}

fn save(path: []const u8, bytes: []const u8) !void {
    if (bytes.len > MAX_BYTES) return error.TooLarge;
    try @import("../util/pathz.zig").makeParentDirs(path);
    // Addresses are private: nobody else reads them.
    try atomicwrite.writeFileExact(path, bytes, 0o600);
}

fn load(gpa: std.mem.Allocator, path: []const u8) !std.json.Parsed(Session) {
    const bytes = (try readfile.sized(gpa, path, MAX_BYTES)) orelse return error.BadFile;
    defer gpa.free(bytes);
    return std.json.parseFromSlice(Session, gpa, bytes, read_options);
}

fn forget(gpa: std.mem.Allocator) void {
    const path = filePath(gpa) catch return;
    defer gpa.free(path);
    atomicwrite.deleteFile(path) catch {};
    state.written = 0;
}

fn filePath(gpa: std.mem.Allocator) ![]u8 {
    if (profile.getenv("XDG_STATE_HOME")) |dir| return std.fmt.allocPrint(gpa, "{s}/sketerm/web-session.json", .{dir});
    const home = profile.getenv("HOME") orelse return error.NoHome;
    return std.fmt.allocPrint(gpa, "{s}/.local/state/sketerm/web-session.json", .{home});
}

test "a browser session comes back with its windows, tabs and pages" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(t.allocator, ".zig-cache/tmp/{s}/state/web-session.json", .{&tmp.sub_path});
    defer t.allocator.free(path);
    const pages = [_]web_model.PageState{
        .{ .url = "https://a.example/", .title = "A", .scroll_y = 40 },
        .{ .url = "https://b.example/", .title = "B", .parent = 0, .route = "tor", .container = 3 },
    };
    const tabs = [_]layout_mod.TabSpec{.{
        .title = "A",
        .tree = .{ .pane = .{ .cwd = "/", .command = &.{"/bin/sh"}, .web = .{ .url = "https://a.example/", .pages = &pages } } },
    }};
    const windows = [_]SavedWindow{
        .{ .width = 900, .height = 700, .layout = .{ .tabs = &tabs, .selected_tab = 0 } },
        .{ .maximized = true, .layout = .{ .tabs = &tabs } },
    };
    const bytes = try std.json.Stringify.valueAlloc(t.allocator, Session{ .windows = &windows }, .{});
    defer t.allocator.free(bytes);
    try save(path, bytes);

    const back = try load(t.allocator, path);
    defer back.deinit();
    try t.expectEqual(@as(usize, 2), back.value.windows.len);
    try t.expectEqual(@as(i32, 900), back.value.windows[0].width);
    try t.expect(back.value.windows[1].maximized);
    const kept = back.value.windows[0].layout.tabs[0].tree.pane.web.?.pages;
    try t.expectEqualStrings("B", kept[1].title);
    try t.expectEqualStrings("tor", kept[1].route);
    try t.expectEqual(@as(u32, 3), kept[1].container);
    try t.expectEqual(@as(i32, 40), kept[0].scroll_y);
}

test "a browser session nobody kept is not an error to report" {
    try std.testing.expectError(error.BadFile, load(std.testing.allocator, "/nonexistent/web-session.json"));
}
