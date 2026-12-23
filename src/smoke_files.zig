//! smoke-files: the file manager as an application (`sketerm files`), on
//! the REAL GUI and sketerm's own compositor (CLAUDE.md "Headless GUI
//! testing"; never X).
//!
//! A tab is a folder there: Ctrl+T, "New Tab" and the tab keys act on the
//! folder tabs, whose row shows from the second one on, and the window's
//! own tab row only while a terminal is open beside them. Closing a
//! window with two folders side by side asks nothing about shells, and
//! closing the FIRST window leaves the others open, the remote-control
//! socket included. The last folder of the last window ends the process.
//!
//! The command palette offers the folder's own commands: it takes what is
//! typed right after the key that opens it, and leaves the keyboard in
//! what a command opened. A panel that ends behind the folder leaves the
//! folder alone.
//!
//! State is read back with the `browser-rows` verification command.
//! Screenshots land in zig-out/smoke-files-*.png. Everything created here
//! is destroyed by exact pid / session name.

const std = @import("std");
const bindir = @import("smoke/bindir.zig");
const c = @import("c.zig").c;
const unsetEnv = @import("util/env.zig").unset;
const platform = @import("util/platform.zig");
const appdrive = @import("ipc/appdrive.zig");
const clock = @import("util/clock.zig");
const smokecli = @import("smoke/displaycli.zig");
const ctlsock = @import("smoke/ctlsock.zig");

const TTL = "180";
const SESSION = "filessmoke";
/// How long a step may take to show up in the window's own report.
const STEP_MS = 10_000;

var g_alloc: std.mem.Allocator = undefined;
var g_mux_sock: []const u8 = "";
var g_gui_sock: [:0]const u8 = "";
var drive: ?*appdrive.App = null;
var child_pid: c.pid_t = 0;
var daemon_pid: c.pid_t = 0;
var display_ready = false;

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, "smoke-files: " ++ fmt ++ "\n", args, 0) catch return;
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
    const s = std.fmt.bufPrintSentinel(&buf, "smoke-files: FAIL - " ++ fmt ++ "\n", args, 0) catch "FAIL\n";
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
    const path = std.fmt.bufPrintSentinel(&path_buf, "zig-out/smoke-files-{s}.png", .{stem}, 0) catch return;
    const f = c.fopen(path.ptr, "wb") orelse return;
    defer _ = c.fclose(f);
    _ = c.fwrite(png.png.ptr, 1, png.png.len, f);
}

// ── what the window says ──────────────────────────────────────────

/// One pane's folder tabs and the rows on screen.
const Folders = struct {
    folders: usize = 0,
    folder: usize = 0,
    folder_row: bool = false,
    window_row: bool = false,

    fn eql(a: Folders, b: Folders) bool {
        return a.folders == b.folders and a.folder == b.folder and a.folder_row == b.folder_row and a.window_row == b.window_row;
    }
};

fn ask(app: *appdrive.App, comptime T: type, request: []const u8) ?std.json.Parsed(T) {
    const reply = ctlsock.roundtrip(g_alloc, app, g_gui_sock, request) orelse return null;
    defer g_alloc.free(reply);
    const parsed = std.json.parseFromSlice(T, g_alloc, reply, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return null;
    if (parsed.value.ok) return parsed;
    parsed.deinit();
    return null;
}

fn Listing(comptime T: type) type {
    return struct { ok: bool = false, listing: T = .{} };
}

/// What the window says about the folder `pane` shows.
fn listing(app: *appdrive.App, comptime T: type, pane: u32) ?std.json.Parsed(Listing(T)) {
    var buf: [96]u8 = undefined;
    const request = std.fmt.bufPrint(&buf, "{{\"cmd\":\"browser-rows\",\"pane\":{d}}}\n", .{pane}) catch return null;
    return ask(app, Listing(T), request);
}

fn folders(app: *appdrive.App, pane: u32) ?Folders {
    const parsed = listing(app, Folders, pane) orelse return null;
    defer parsed.deinit();
    return parsed.value.listing;
}

/// Wait until `pane` reports `want`. @return false with the last report said.
fn reaches(app: *appdrive.App, pane: u32, what: []const u8, want: Folders) bool {
    const t0 = clock.nowMs();
    var last: ?Folders = null;
    while (clock.nowMs() - t0 < STEP_MS) {
        pumpFor(app, 150);
        last = folders(app, pane) orelse continue;
        if (last.?.eql(want)) {
            say("{s}: {d} folder(s), showing {d}, folder row {}, window row {}", .{ what, want.folders, want.folder + 1, want.folder_row, want.window_row });
            return true;
        }
    }
    if (last) |l|
        say("{s}: {d} folder(s), showing {d}, folder row {}, window row {}", .{ what, l.folders, l.folder + 1, l.folder_row, l.window_row })
    else
        say("{s}: pane {d} reports no folders", .{ what, pane });
    return false;
}

const Tabs = struct {
    ok: bool = false,
    tabs: []const struct { id: u32 = 0, window: u32 = 0, title: []const u8 = "", panes: []const struct { id: u32 = 0 } = &.{} } = &.{},
};

fn tabs(app: *appdrive.App) ?std.json.Parsed(Tabs) {
    return ask(app, Tabs, "{\"cmd\":\"list\"}\n");
}

/// Wait until the process has `want` window tabs.
fn tabsReach(app: *appdrive.App, want: usize) ?std.json.Parsed(Tabs) {
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < STEP_MS) {
        pumpFor(app, 150);
        const t = tabs(app) orelse continue;
        if (t.value.tabs.len == want) return t;
        t.deinit();
    }
    return null;
}

/// Wait until the window with `pane` is the one the user is in: the list
/// starts with the window that had the focus last, and an action that
/// names no pane goes there.
fn frontPaneIs(app: *appdrive.App, pane: u32) bool {
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < STEP_MS) {
        pumpFor(app, 100);
        const t = tabs(app) orelse continue;
        defer t.deinit();
        if (t.value.tabs.len > 0 and t.value.tabs[0].panes.len > 0 and t.value.tabs[0].panes[0].id == pane) {
            return true;
        }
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

fn toplevels(app: *appdrive.App) usize {
    var n: usize = 0;
    for (app.windows.items) |w| n += @intFromBool(!w.popup and w.w > 0);
    return n;
}

fn toplevelsReach(app: *appdrive.App, want: usize) bool {
    const t0 = clock.nowMs();
    while (toplevels(app) != want) {
        if (clock.nowMs() - t0 > STEP_MS) return false;
        pumpFor(app, 100);
    }
    return true;
}

fn otherToplevel(app: *appdrive.App, not: u32) ?u32 {
    for (app.windows.items) |w| if (!w.popup and w.w > 0 and w.id != not) return w.id;
    return null;
}

// ── stages ────────────────────────────────────────────────────────

/// A tab is a folder: the keys and "New Tab" make and close those.
fn folderTabs(app: *appdrive.App, win: u32, pane: u32) ?[]const u8 {
    if (!reaches(app, pane, "one folder", .{ .folders = 1 })) return "a window with one folder shows a row of tabs";
    savePng(app, win, "one-folder");
    app.pressKey(win, "ctrl+t") catch return "typing Ctrl+T";
    if (!reaches(app, pane, "Ctrl+T", .{ .folders = 2, .folder = 1, .folder_row = true })) return "Ctrl+T did not open a second folder tab";
    // What the "+" button and Ctrl+Shift+T run.
    if (!action(app, "new_tab")) return "the new_tab action was refused";
    if (!reaches(app, pane, "New Tab", .{ .folders = 3, .folder = 2, .folder_row = true })) return "New Tab did not open a folder tab";
    savePng(app, win, "three-folders");
    const t = tabs(app) orelse return "the tab list";
    defer t.deinit();
    if (t.value.tabs.len != 1) return "New Tab opened a window tab";

    app.pressKey(win, "ctrl+Tab") catch return "typing Ctrl+Tab";
    if (!reaches(app, pane, "Ctrl+Tab", .{ .folders = 3, .folder = 0, .folder_row = true })) return "Ctrl+Tab did not go round to the first folder";
    app.pressKey(win, "alt+2") catch return "typing Alt+2";
    if (!reaches(app, pane, "Alt+2", .{ .folders = 3, .folder = 1, .folder_row = true })) return "Alt+2 did not show the second folder";
    app.pressKey(win, "ctrl+w") catch return "typing Ctrl+W";
    if (!reaches(app, pane, "Ctrl+W", .{ .folders = 2, .folder = 1, .folder_row = true })) return "Ctrl+W did not close the second folder";
    if (!action(app, "close_tab")) return "the close_tab action was refused";
    if (!reaches(app, pane, "Close Tab", .{ .folders = 1 })) return "Close Tab did not leave one folder without a row of tabs";
    return null;
}

/// A terminal opened beside the folders is a window tab, and only then
/// is there a row of those.
fn terminalBeside(app: *appdrive.App, win: u32, pane: u32) ?[]const u8 {
    if (!action(app, "new_durable_tab")) return "the new_durable_tab action was refused";
    const two = tabsReach(app, 2) orelse return "the terminal did not open as a window tab";
    two.deinit();
    if (!reaches(app, pane, "terminal beside", .{ .folders = 1, .window_row = true })) return "a second window tab has no row to reach it by";
    savePng(app, win, "terminal-beside");
    if (!action(app, "close_tab")) return "the close_tab action was refused";
    const one = tabsReach(app, 1) orelse return "Close Tab did not close the terminal";
    one.deinit();
    if (!reaches(app, pane, "terminal closed", .{ .folders = 1 })) return "the window's tab row outlived its second tab";
    return null;
}

/// Commands of the folder run from the palette, typed without waiting for
/// it to show.
fn paletteCommands(app: *appdrive.App, win: u32, pane: u32) ?[]const u8 {
    if (!paletteRun(app, win, "new tab")) return "typing into the palette";
    if (!reaches(app, pane, "palette, New Tab", .{ .folders = 2, .folder = 1, .folder_row = true })) return "New Tab in the palette did not open a folder tab";
    if (!paletteRun(app, win, "close tab")) return "typing into the palette";
    if (!reaches(app, pane, "palette, Close Tab", .{ .folders = 1 })) return "Close Tab in the palette did not close the folder tab";

    if (!paletteRun(app, win, "create new folder")) return "typing into the palette";
    pumpFor(app, 1000);
    app.typeText(win, "made") catch return "typing the folder's name";
    app.pressKey(win, "return") catch return "typing Return";
    if (!lists(app, pane, "palette, Create New Folder", 4)) return "the new folder's name did not get the keyboard";

    if (!paletteRun(app, win, "filter")) return "typing into the palette";
    pumpFor(app, 500);
    app.typeText(win, "alph") catch return "typing a filter";
    if (!lists(app, pane, "palette, Filter This Folder", 1)) return "the filter did not get the keyboard";
    savePng(app, win, "palette-filter");
    app.pressKey(win, "Escape") catch return "typing Escape";
    if (!lists(app, pane, "filter closed", 4)) return "Escape did not close the filter";
    // The palette has the keyboard while it is open, and Escape puts it
    // back in the folder.
    app.pressKey(win, "ctrl+shift+p") catch return "typing Ctrl+Shift+P";
    app.pressKey(win, "ctrl+t") catch return "typing Ctrl+T";
    pumpFor(app, 2000);
    savePng(app, win, "palette");
    const behind = folders(app, pane) orelse return "the folder behind the palette";
    if (behind.folders != 1) return "Ctrl+T reached the folder behind the palette";
    app.pressKey(win, "Escape") catch return "typing Escape";
    app.pressKey(win, "ctrl+t") catch return "typing Ctrl+T";
    if (!reaches(app, pane, "after the palette, Ctrl+T", .{ .folders = 2, .folder = 1, .folder_row = true })) return "after Escape in the palette the folder no longer takes keys";
    app.pressKey(win, "ctrl+w") catch return "typing Ctrl+W";
    if (!reaches(app, pane, "after the palette, Ctrl+W", .{ .folders = 1 })) return "Ctrl+W did not close the folder tab";
    return null;
}

fn paletteRun(app: *appdrive.App, win: u32, name: []const u8) bool {
    app.pressKey(win, "ctrl+shift+p") catch return false;
    app.typeText(win, name) catch return false;
    app.pressKey(win, "return") catch return false;
    return true;
}

/// Wait until the folder on screen lists `want` rows.
fn lists(app: *appdrive.App, pane: u32, what: []const u8, want: usize) bool {
    const t0 = clock.nowMs();
    var last: usize = 0;
    while (clock.nowMs() - t0 < STEP_MS) {
        pumpFor(app, 150);
        const parsed = listing(app, struct { n_items: usize = 0 }, pane) orelse continue;
        defer parsed.deinit();
        last = parsed.value.listing.n_items;
        if (last == want) {
            say("{s}: {d} row(s)", .{ what, want });
            return true;
        }
    }
    say("{s}: {d} row(s), wanted {d}", .{ what, last, want });
    return false;
}

/// Put a panel over what `pane` shows; its number.
fn showPanel(app: *appdrive.App, pane: u32) ?u32 {
    var buf: [256]u8 = undefined;
    const show = std.fmt.bufPrint(&buf,
        \\{{"cmd":"panel-show","name":"behind","target":"pane","pane":{d},"document":"{{\"root\":\"t\",\"components\":{{\"t\":{{\"type\":\"text\",\"text\":\"A panel\"}}}}}}"}}
    ++ "\n", .{pane}) catch return null;
    const panel = ask(app, struct { ok: bool = false, panel_id: u32 = 0 }, show) orelse return null;
    defer panel.deinit();
    return panel.value.panel_id;
}

fn closePanel(app: *appdrive.App, pane: u32, panel: u32) bool {
    var buf: [128]u8 = undefined;
    const close = std.fmt.bufPrint(&buf, "{{\"cmd\":\"panel-close\",\"panel_id\":{d},\"pane\":{d}}}\n", .{ panel, pane }) catch return false;
    const closed = ask(app, struct { ok: bool = false }, close) orelse return false;
    closed.deinit();
    return true;
}

/// A panel that ends in front of the folder uncovers the folder, not the
/// shell below both.
fn panelInFront(app: *appdrive.App, win: u32, pane: u32) ?[]const u8 {
    const height = listHeight(app, pane, true) orelse return "the folder's list";
    const panel = showPanel(app, pane) orelse return "the panel was refused";
    if (listHeight(app, pane, false) == null) return "the panel did not cover the folder";
    if (!closePanel(app, pane, panel)) return "the panel did not close";
    const back = listHeight(app, pane, true) orelse return "the folder did not come back";
    if (back != height) return "the shell came out beside the folder";
    app.pressKey(win, "ctrl+t") catch return "typing Ctrl+T";
    if (!reaches(app, pane, "panel ended, Ctrl+T", .{ .folders = 2, .folder = 1, .folder_row = true })) return "the folder takes no keys";
    app.pressKey(win, "ctrl+w") catch return "typing Ctrl+W";
    if (!reaches(app, pane, "panel ended, Ctrl+W", .{ .folders = 1 })) return "Ctrl+W did not close the folder tab";
    return null;
}

/// A panel that ends while the folder is in front of it leaves the
/// folder as it was: its place in the pane, its name on the tab, the keys.
fn panelBehind(app: *appdrive.App, win: u32, pane: u32) ?[]const u8 {
    const height = listHeight(app, pane, true) orelse return "the folder's list";
    const before = tabs(app) orelse return "the tab list";
    defer before.deinit();

    const panel = showPanel(app, pane) orelse return "the panel was refused";
    if (listHeight(app, pane, false) == null) return "the panel did not cover the folder";
    // A panel has no keys of its own: the window answers the palette's.
    if (!paletteRun(app, win, "show file browser")) return "typing into the palette";
    if (listHeight(app, pane, true) == null) return "the folder did not come back over the panel";

    if (!closePanel(app, pane, panel)) return "the panel did not close";
    pumpFor(app, 1000);
    savePng(app, win, "panel-closed");
    const left = listHeight(app, pane, true) orelse return "the folder went with the panel behind it";
    if (left != height) return "the shell came out beside the folder";
    const after = tabs(app) orelse return "the tab list";
    defer after.deinit();
    if (!std.mem.eql(u8, before.value.tabs[0].title, after.value.tabs[0].title)) return "the tab lost the folder's name";
    app.pressKey(win, "ctrl+t") catch return "typing Ctrl+T";
    if (!reaches(app, pane, "panel closed, Ctrl+T", .{ .folders = 2, .folder = 1, .folder_row = true })) return "the folder no longer takes keys";
    app.pressKey(win, "ctrl+w") catch return "typing Ctrl+W";
    if (!reaches(app, pane, "panel closed, Ctrl+W", .{ .folders = 1 })) return "Ctrl+W did not close the folder tab";
    return null;
}

/// Wait until the folder's rows are on screen, or until none is.
/// @return the height of their list, null when that never came.
fn listHeight(app: *appdrive.App, pane: u32, on_screen: bool) ?f64 {
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < STEP_MS) {
        pumpFor(app, 150);
        const parsed = listing(app, struct { page: f64 = 0, rows: []const struct {} = &.{} }, pane) orelse continue;
        defer parsed.deinit();
        if ((parsed.value.listing.rows.len > 0) == on_screen) return parsed.value.listing.page;
    }
    return null;
}

/// Two windows, the first with two folders side by side: it closes
/// without a question, and the second goes on, remote control included.
fn firstWindowCloses(app: *appdrive.App, first: u32, first_pane: u32) ?[]const u8 {
    app.pressKey(first, "ctrl+n") catch return "typing Ctrl+N";
    if (!toplevelsReach(app, 2)) return "Ctrl+N opened no second window";
    const second = otherToplevel(app, first) orelse return "the second window";
    // A desktop gives a new window the focus; this compositor leaves
    // that to its viewer.
    app.focusWindow(second) catch return "focusing the second window";
    const pane = blk: {
        const t = tabsReach(app, 2) orelse return "the second window has no tab";
        defer t.deinit();
        for (t.value.tabs) |tab| if (tab.panes.len > 0 and tab.panes[0].id != first_pane) break :blk tab.panes[0].id;
        return "the second window's pane";
    };
    if (!reaches(app, pane, "second window", .{ .folders = 1 })) return "the second window shows no folder";

    app.focusWindow(first) catch return "focusing the first window";
    if (!frontPaneIs(app, first_pane)) return "the first window did not come to the front";
    if (!action(app, "new_browser_split")) return "the new_browser_split action was refused";
    pumpFor(app, 1500);
    savePng(app, first, "side-by-side");
    {
        const t = tabsReach(app, 2) orelse return "the split made a tab";
        defer t.deinit();
        if (t.value.tabs[0].panes.len != 2) return "no second folder beside the first";
    }
    say("closing the first window, with two folders side by side", .{});
    app.closeWindow(first) catch return "closing the first window";
    if (!toplevelsReach(app, 1)) return "the first window did not close (is it asking about shells?)";
    pumpFor(app, 1000);
    if (app.windowGone(second)) return "the second window went with the first";
    var status: c_int = 0;
    if (c.waitpid(child_pid, &status, c.WNOHANG) != 0) {
        child_pid = 0;
        return "closing the first window ended the process";
    }
    const t = tabsReach(app, 1) orelse return "the remote-control socket went with the first window";
    t.deinit();

    app.focusWindow(second) catch return "focusing the second window";
    app.pressKey(second, "ctrl+t") catch return "typing Ctrl+T";
    if (!reaches(app, pane, "second window, Ctrl+T", .{ .folders = 2, .folder = 1, .folder_row = true })) return "the second window no longer takes keys";
    say("closing its last folder, from the palette in it", .{});
    app.pressKey(second, "ctrl+w") catch return "typing Ctrl+W";
    if (!reaches(app, pane, "second window, Ctrl+W", .{ .folders = 1 })) return "Ctrl+W did not close the folder";
    if (!paletteRun(app, second, "close tab")) return "typing into the palette";
    const t0 = clock.nowMs();
    while (true) {
        pumpFor(app, 100);
        if (c.waitpid(child_pid, &status, c.WNOHANG) != 0) break;
        if (clock.nowMs() - t0 > STEP_MS) return "the last folder of the last window left something open";
    }
    child_pid = 0;
    if (status != 0) return "the process did not end cleanly";
    return null;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var gpa_state: std.heap.DebugAllocator(.{}) = .{};
    defer _ = gpa_state.deinit();
    const allocator = gpa_state.allocator();
    if (!bindir.init(init.args.vector)) return 1;
    g_alloc = allocator;

    if (platform.is_macos) {
        say("skipped (no Wayland display sessions on macOS)", .{});
        return 0;
    }
    if (!@import("util/lifetime.zig").arm()) return fail("lifetime fence", .{});

    // Short isolated runtime dir: a long socket path cannot bind and the
    // GUI would autostart the INSTALLED daemon (CLAUDE.md).
    var rt_buf: [128]u8 = undefined;
    const rt = std.fmt.bufPrintSentinel(&rt_buf, "/tmp/skf-{d}", .{c.getpid()}, 0) catch return fail("runtime path", .{});
    _ = c.mkdir(rt.ptr, 0o700);
    _ = c.setenv("XDG_RUNTIME_DIR", rt.ptr, 1);
    _ = c.setenv("XDG_CONFIG_HOME", rt.ptr, 1);
    _ = c.setenv("XDG_STATE_HOME", rt.ptr, 1);
    for ([_][*:0]const u8{ "SKETERM_SOCKET", "SKETERM_MUX_SOCKET", "SKETERM_SESSION", "SKETERM_PANE_ID", "SKETERM_SESSION_ORIGIN_ID" }) |name| _ = unsetEnv(name);
    defer @import("util/pathz.zig").removeTree(rt);
    // Isolated XDG_CONFIG_HOME races pango/fontconfig unless warmed.
    _ = c.system("fc-cache >/dev/null 2>&1");

    var files_buf: [160]u8 = undefined;
    const files_dir = std.fmt.bufPrintSentinel(&files_buf, "{s}/files", .{rt}, 0) catch return fail("files path", .{});
    _ = c.mkdir(files_dir.ptr, 0o755);
    for ([_][]const u8{ "alpha.txt", "beta.txt", "gamma.txt" }) |name| {
        var p_buf: [200]u8 = undefined;
        const p = std.fmt.bufPrintSentinel(&p_buf, "{s}/{s}", .{ files_dir, name }, 0) catch return fail("file path", .{});
        const f = c.fopen(p.ptr, "wb") orelse return fail("writing {s}", .{name});
        _ = c.fclose(f);
    }

    // ── private daemon ────────────────────────────────────────────
    const mux_pid = c.fork();
    if (mux_pid < 0) return fail("mux fork", .{});
    if (mux_pid == 0) {
        platform.dieWithParent();
        const argv = [_:null]?[*:0]const u8{ bindir.path(.@"sketerm-mux"), "--broker", null };
        _ = c.execv(bindir.path(.@"sketerm-mux"), @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    daemon_pid = mux_pid;
    var sock_buf: [256]u8 = undefined;
    const mux_sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/sketerm/mux.sock", .{rt}, 0) catch return fail("sock path", .{});
    var waited: u32 = 0;
    while (c.access(mux_sock.ptr, c.F_OK) != 0) {
        _ = c.usleep(50_000);
        waited += 1;
        if (waited > 100) return fail("private mux socket never appeared", .{});
    }
    g_mux_sock = mux_sock;

    // ── display session + viewer (BEFORE the GUI) ─────────────────
    var wl_z: [4096:0]u8 = undefined;
    {
        const r = smokecli.runDisplayCli(allocator, &.{ "create", "--name", SESSION, "--ttl", TTL, "--size", "1600x1000", "--json", "--socket", mux_sock });
        defer allocator.free(r.out);
        if (r.code != 0) return fail("display create failed", .{});
        display_ready = true;
        var parsed = std.json.parseFromSlice(smokecli.CreateReply, allocator, r.out, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return fail("display create JSON", .{});
        defer parsed.deinit();
        const wl = parsed.value.environment.WAYLAND_DISPLAY;
        if (wl.len == 0 or wl[0] != '/') return fail("no absolute WAYLAND_DISPLAY", .{});
        _ = std.fmt.bufPrintSentinel(&wl_z, "{s}", .{wl}, 0) catch return fail("WAYLAND_DISPLAY too long", .{});
    }
    drive = appdrive.App.attachExisting(allocator, SESSION, null, mux_sock, null) catch
        return fail("could not attach a viewer", .{});
    const app = drive.?;

    // ── the file manager ──────────────────────────────────────────
    const pid = c.fork();
    if (pid < 0) return fail("fork", .{});
    if (pid == 0) {
        platform.dieWithParent();
        var id_buf: [64]u8 = undefined;
        const app_id = std.fmt.bufPrintSentinel(&id_buf, "dev.sker.sketerm.filessmoke.p{d}", .{c.getpid()}, 0) catch c._exit(127);
        _ = c.setenv("SKETERM_APP_ID", app_id.ptr, 1);
        _ = c.setenv("WAYLAND_DISPLAY", &wl_z, 1);
        _ = c.setenv("GDK_BACKEND", "wayland", 1);
        _ = unsetEnv("DISPLAY");
        _ = c.setenv("LIBGL_ALWAYS_SOFTWARE", "1", 1);
        _ = c.setenv("GTK_A11Y", "none", 1);
        _ = c.setenv("SKETERM_WELCOME", "0", 1);
        _ = c.setenv("SKETERM_VERIFY_TREE", "1", 1);
        const argv = [_:null]?[*:0]const u8{ bindir.path(.sketerm), "files", files_dir.ptr, null };
        _ = c.execv(bindir.path(.sketerm), @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    child_pid = pid;
    if (!app.waitFirstWindow(60_000)) return fail("the file manager never committed a window", .{});
    const win = otherToplevel(app, 0) orelse return fail("no toplevel window", .{});
    var gui_buf: [256]u8 = undefined;
    g_gui_sock = std.fmt.bufPrintSentinel(&gui_buf, "{s}/sketerm/files-{d}.sock", .{ rt, child_pid }, 0) catch return fail("GUI socket path", .{});
    const pane = blk: {
        const t0 = clock.nowMs();
        while (true) {
            pumpFor(app, 200);
            if (tabs(app)) |t| {
                defer t.deinit();
                if (t.value.tabs.len == 1 and t.value.tabs[0].panes.len == 1) break :blk t.value.tabs[0].panes[0].id;
            }
            if (clock.nowMs() - t0 > 30_000) return fail("the control socket never listed the folder's tab", .{});
        }
    };

    if (folderTabs(app, win, pane)) |why| return fail("folder tabs: {s}", .{why});
    if (terminalBeside(app, win, pane)) |why| return fail("a terminal beside: {s}", .{why});
    if (paletteCommands(app, win, pane)) |why| return fail("the palette: {s}", .{why});
    if (panelBehind(app, win, pane)) |why| return fail("a panel behind the folder: {s}", .{why});
    if (panelInFront(app, win, pane)) |why| return fail("a panel in front of the folder: {s}", .{why});
    if (firstWindowCloses(app, win, pane)) |why| return fail("two windows: {s}", .{why});

    say("PASS: a tab is a folder, and every window closes on its own", .{});
    teardown();
    return 0;
}
