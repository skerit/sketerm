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
//! A computer that refuses the login is dialled when the user asks for it
//! and hardly ever otherwise, and the window says what ssh said.
//!
//! The command palette offers the folder's own commands: it takes what is
//! typed right after the key that opens it, and leaves the keyboard in
//! what a command opened. A panel that ends behind the folder leaves the
//! folder alone.
//!
//! `sketerm files` reads a path without a slash in front as one of the folder
//! it was typed in, and opens every path it is given. A trash that nothing was
//! ever put in is empty, and looking does not make its folder.
//!
//! A pane with folder tabs closes by a key that goes to a row in it, under a
//! question it asked, during a rename, with a menu open, or for a session, and
//! the program goes on.
//!
//! "Clear Finished" and the X take a failed transfer off the list for good,
//! those that an older version left there too, and the window says why one stays.
//!
//! State is read back with the `browser-rows` verification command.
//! Screenshots land in zig-out/smoke-files-*.png.

const std = @import("std");
const c = @import("c.zig").c;
const bindir = @import("smoke/bindir.zig");
const pathz = @import("util/pathz.zig");
const rig = @import("smoke/guirig.zig");
const FilesPane = @import("smoke/filespane.zig").FilesPane;

const PARTS = rig.Parts("files", &.{ .{ "PANES", panes }, .{ "LOGIN", login }, .{ "TABS", folderAndWindowTabs }, .{ "PATHS", paths }, .{ "TRANSFERS", transfers } });
pub const SUITE = PARTS.suite;

pub fn main(init: std.process.Init.Minimal) !u8 {
    return rig.mainOf(init, PARTS);
}

// ── what the window says ──────────────────────────────────────────

/// One pane's folder tabs and the row of them, and the window's own row.
const Folders = struct {
    folders: usize = 0,
    folder: usize = 0,
    folder_row: bool = false,
    window_row: bool = false,
};

/// What the window says about the folder `pane` shows.
fn listing(comptime T: type, pane: u32) ?T {
    const r = rig.ask(struct { listing: T = .{} }, .{ .cmd = "browser-rows", .pane = pane }) orelse return null;
    return r.listing;
}

/// Wait until `pane` reports `want` after `what` was done.
fn reaches(pane: u32, what: []const u8, want: Folders) !void {
    var last: Folders = .{};
    var wait = rig.within(10_000);
    while (wait.more()) {
        last = listing(Folders, pane) orelse continue;
        if (std.meta.eql(last, want))
            return rig.say("{s}: {d} folder(s), showing {d}, folder row {}, window row {}", .{ what, want.folders, want.folder + 1, want.folder_row, want.window_row });
    }
    return rig.fail("{s}: pane {d} has {}, not {}", .{ what, pane, last, want });
}

/// Wait until the folder on screen lists `want` rows.
fn lists(what: []const u8, want: usize) !void {
    var wait = rig.within(10_000);
    var last: usize = 0;
    while (wait.more()) {
        last = (listing(struct { n_items: usize = 0 }, folder) orelse continue).n_items;
        if (last == want) return rig.say("{s}: {d} row(s)", .{ what, want });
    }
    return rig.fail("{s}: {d} row(s), wanted {d}", .{ what, last, want });
}

/// Wait until the folder on screen lists something.
fn anyRows(what: []const u8) !void {
    var wait = rig.within(10_000);
    while (wait.more()) if ((listing(struct { n_items: usize = 0 }, folder) orelse continue).n_items > 0) return;
    return rig.fail("{s}: no rows", .{what});
}

/// Wait until the folder's rows are on screen, or until none is.
/// @return the height of their list.
fn listHeight(on_screen: bool, what: []const u8) !f64 {
    var wait = rig.within(10_000);
    while (wait.more()) {
        const l = listing(struct { page: f64 = 0, rows: []const struct {} = &.{} }, folder) orelse continue;
        if ((l.rows.len > 0) == on_screen) return l.page;
    }
    return rig.fail("{s}", .{what});
}

/// Wait until the window with `pane` is the one the user is in: the list
/// starts with the window that had the focus last, and an action that
/// names no pane goes there.
fn inFront(pane: u32) !void {
    var wait = rig.within(10_000);
    while (wait.more()) {
        const all = try rig.tabs();
        if (all.len > 0 and all[0].panes.len > 0 and all[0].panes[0].id == pane) return;
    }
    return rig.fail("the window with pane {d} did not come to the front", .{pane});
}

fn press(chord: []const u8) !void {
    try rig.app.pressKey(rig.win, chord);
}

/// Pick a command in the palette, typed without waiting for it to show.
fn palette(command: []const u8) !void {
    try press("ctrl+shift+p");
    try rig.app.typeText(rig.win, command);
    try press("return");
}

// ── stages ────────────────────────────────────────────────────────

/// The pane with the folder in the first window.
var folder: u32 = 0;

/// A tab is a folder: the keys and "New Tab" make and close those.
fn folderTabs() !void {
    try reaches(folder, "one folder", .{ .folders = 1 });
    rig.shot("one-folder", .{});
    try press("ctrl+t");
    try reaches(folder, "Ctrl+T", .{ .folders = 2, .folder = 1, .folder_row = true });
    // What the "+" button and Ctrl+Shift+T run.
    try rig.action("new_tab");
    try reaches(folder, "New Tab", .{ .folders = 3, .folder = 2, .folder_row = true });
    rig.shot("three-folders", .{});
    if ((try rig.tabs()).len != 1) return rig.fail("New Tab opened a window tab", .{});

    try press("ctrl+Tab");
    try reaches(folder, "Ctrl+Tab", .{ .folders = 3, .folder = 0, .folder_row = true });
    try press("alt+2");
    try reaches(folder, "Alt+2", .{ .folders = 3, .folder = 1, .folder_row = true });
    try press("ctrl+w");
    try reaches(folder, "Ctrl+W", .{ .folders = 2, .folder = 1, .folder_row = true });
    try rig.action("close_tab");
    try reaches(folder, "Close Tab", .{ .folders = 1 });
}

/// A terminal opened beside the folders is a window tab, and only then
/// is there a row of those.
fn terminalBeside() !void {
    try rig.action("new_durable_tab");
    _ = try rig.tabsReach(2);
    try reaches(folder, "terminal beside", .{ .folders = 1, .window_row = true });
    rig.shot("terminal-beside", .{});
    try rig.action("close_tab");
    _ = try rig.tabsReach(1);
    try reaches(folder, "terminal closed", .{ .folders = 1 });
}

/// Commands of the folder run from the palette and leave the keyboard in
/// what they opened.
fn paletteCommands() !void {
    try palette("new tab");
    try reaches(folder, "palette, New Tab", .{ .folders = 2, .folder = 1, .folder_row = true });
    try palette("close tab");
    try reaches(folder, "palette, Close Tab", .{ .folders = 1 });

    try palette("create new folder");
    rig.settle();
    try rig.app.typeText(rig.win, "made");
    try press("return");
    try lists("palette, Create New Folder", 4);

    try palette("filter");
    rig.settle();
    try rig.app.typeText(rig.win, "alph");
    try lists("palette, Filter This Folder", 1);
    rig.shot("palette-filter", .{});
    try press("Escape");
    try lists("filter closed", 4);
    // The palette has the keyboard while it is open, and Escape puts it
    // back in the folder.
    try press("ctrl+shift+p");
    try press("ctrl+t");
    rig.settle();
    rig.shot("palette", .{});
    const behind = listing(Folders, folder) orelse return rig.fail("no folder behind the palette", .{});
    if (behind.folders != 1) return rig.fail("Ctrl+T reached the folder behind the palette", .{});
    try press("Escape");
    try takesKeys("after the palette");
}

/// Ctrl+T and Ctrl+W make a folder tab and close it.
fn takesKeys(comptime when: []const u8) !void {
    try press("ctrl+t");
    try reaches(folder, when ++ ", Ctrl+T", .{ .folders = 2, .folder = 1, .folder_row = true });
    try press("ctrl+w");
    try reaches(folder, when ++ ", Ctrl+W", .{ .folders = 1 });
}

/// Put a panel over the folder.
fn showPanel() !u32 {
    const document =
        \\{"root":"t","components":{"t":{"type":"text","text":"A panel"}}}
    ;
    const panel = rig.ask(struct { panel_id: u32 = 0 }, .{ .cmd = "panel-show", .name = "behind", .target = "pane", .pane = folder, .document = document }) orelse
        return rig.fail("the panel was refused: {s}", .{rig.answer});
    _ = try listHeight(false, "the panel did not cover the folder");
    return panel.panel_id;
}

/// A panel that ends in front of the folder uncovers the folder, not the
/// shell below both.
fn panelInFront() !void {
    const height = try listHeight(true, "the folder's list");
    const panel = try showPanel();
    try rig.tell(.{ .cmd = "panel-close", .panel_id = panel, .pane = folder });
    const back = try listHeight(true, "the folder did not come back");
    if (back != height) return rig.fail("the shell came out beside the folder", .{});
    try takesKeys("panel ended");
}

/// A panel that ends while the folder is in front of it leaves the
/// folder as it was: its place in the pane, its name on the tab, the keys.
fn panelBehind() !void {
    const height = try listHeight(true, "the folder's list");
    const title = (try rig.tabs())[0].title;
    const panel = try showPanel();
    // A panel has no keys of its own: the window answers the palette's.
    try palette("show file browser");
    _ = try listHeight(true, "the folder did not come back over the panel");

    try rig.tell(.{ .cmd = "panel-close", .panel_id = panel, .pane = folder });
    rig.settle();
    rig.shot("panel-closed", .{});
    const left = try listHeight(true, "the folder went with the panel behind it");
    if (left != height) return rig.fail("the shell came out beside the folder", .{});
    const after = (try rig.tabs())[0].title;
    if (!std.mem.eql(u8, title, after)) return rig.fail("the tab lost the folder's name: {s}", .{after});
    try takesKeys("panel closed");
}

fn windowsReach(want: usize) !void {
    var there: usize = 0;
    var wait = rig.within(10_000);
    while (wait.more()) {
        there = 0;
        for (rig.app.windows.items) |w| there += @intFromBool(!w.popup and w.w > 0);
        if (there == want) return;
    }
    return rig.fail("{d} windows, wanted {d}", .{ there, want });
}

/// Two windows, the first with two folders side by side: it closes
/// without a question, and the second goes on, remote control included.
fn firstWindowCloses() !void {
    const first = rig.win;
    try press("ctrl+n");
    try windowsReach(2);
    const second = rig.newWindow(first) orelse return rig.fail("Ctrl+N opened no second window", .{});
    // A desktop gives a new window the focus; this compositor leaves
    // that to its viewer.
    try rig.app.focusWindow(second);
    const pane = for (try rig.tabsReach(2)) |tab| {
        if (tab.panes.len > 0 and tab.panes[0].id != folder) break tab.panes[0].id;
    } else return rig.fail("the second window has no pane", .{});
    try reaches(pane, "second window", .{ .folders = 1 });

    try rig.app.focusWindow(first);
    try inFront(folder);
    try rig.action("new_browser_split");
    rig.settle();
    rig.shot("side-by-side", .{});
    if ((try rig.tabsReach(2))[0].panes.len != 2) return rig.fail("no second folder beside the first", .{});
    rig.say("closing the first window, with two folders side by side", .{});
    try rig.app.closeWindow(first);
    // One that stays is asking about shells.
    try windowsReach(1);
    rig.settle();
    if (rig.app.windowGone(second)) return rig.fail("the second window went with the first", .{});
    var status: c_int = 0;
    if (rig.isOver(rig.pid, &status)) return rig.fail("closing the first window ended the process", .{});
    _ = try rig.tabsReach(1);

    rig.win = second;
    try rig.app.focusWindow(second);
    try press("ctrl+t");
    try reaches(pane, "second window, Ctrl+T", .{ .folders = 2, .folder = 1, .folder_row = true });
    rig.say("closing its last folder, from the palette in it", .{});
    try press("ctrl+w");
    try reaches(pane, "second window, Ctrl+W", .{ .folders = 1 });
    try palette("close tab");
    status = try rig.ended();
    if (status != 0) return rig.fail("the process did not end cleanly (status {x})", .{@as(c_uint, @bitCast(status))});
}

/// Wait until `pane` shows the folder `at` in its tab `index` of `of`.
fn shows(pane: u32, what: []const u8, at: []const u8, index: usize, of: usize) !void {
    const Shown = struct { path: []const u8 = "", folders: usize = 0, folder: usize = 0 };
    var last: Shown = .{};
    var wait = rig.within(10_000);
    while (wait.more()) {
        last = listing(Shown, pane) orelse continue;
        // An address keeps the slash at its end.
        const same = std.mem.eql(u8, last.path, at) or (at.len > 1 and std.mem.eql(u8, std.mem.trimEnd(u8, last.path, "/"), at));
        if (same and last.folder == index and last.folders == of)
            return rig.say("{s}: {s}, folder {d} of {d}", .{ what, at, index + 1, of });
    }
    return rig.fail("{s}: {s} is shown, folder {d} of {d}; wanted {s}, {d} of {d}", .{ what, last.path, last.folder + 1, last.folders, at, index + 1, of });
}

/// Wait until `words` stand in the place of the rows.
fn saysInstead(what: []const u8, words: []const u8) !void {
    var last: []const u8 = "";
    var wait = rig.within(10_000);
    while (wait.more()) {
        last = (listing(struct { instead: []const u8 = "" }, folder) orelse continue).instead;
        if (std.mem.eql(u8, last, words)) return rig.say("{s}: \"{s}\"", .{ what, words });
    }
    return rig.fail("{s}: \"{s}\" stands there, not \"{s}\"", .{ what, last, words });
}

/// Call `sketerm files` with `args` in the folder `at`, as from a shell in the folder's pane.
fn call(at: [:0]const u8, args: []const [*:0]const u8) !void {
    const argv = try std.mem.concat(rig.arena, [*:0]const u8, &.{ &.{ "/bin/sh", "-c", "cd \"$0\" && exec \"$@\"", at, bindir.path(.sketerm), "files" }, args });
    const child = try rig.spawn(argv, &.{
        .{ "SKETERM_APP_ID", rig.app_id },
        .{ "SKETERM_SOCKET", rig.gui_sock },
        .{ "SKETERM_PANE_ID", try std.fmt.allocPrintSentinel(rig.arena, "{d}", .{folder}, 0) },
    });
    var status: c_int = 0;
    var wait = rig.within(20_000);
    while (wait.more()) if (rig.isOver(child, &status))
        return if (status == 0) {} else rig.fail("sketerm files {s} ended with status {x}", .{ args[0], @as(c_uint, @bitCast(status)) });
    return rig.fail("sketerm files {s} did not hand on its command", .{args[0]});
}

/// Go to the first of `of` folder tabs. What a command does next comes by another way than the keys, and may be faster.
fn firstOf(of: usize) !void {
    try press("alt+1");
    try reaches(folder, "Alt+1", .{ .folders = of, .folder_row = true });
}

/// Close folder tabs until one is left.
fn oneFolder() !void {
    while ((listing(Folders, folder) orelse return rig.fail("no folder to close", .{})).folders > 1) {
        const before = listing(Folders, folder).?.folders;
        try press("ctrl+w");
        var wait = rig.within(10_000);
        while (wait.more()) if ((listing(Folders, folder) orelse continue).folders < before) break;
    }
}

/// A path without a slash in front is one of the folder the command was typed in, also when another program opens it.
fn relativePaths() !void {
    const top = rig.path("given", .{});
    // How the program was started.
    try shows(folder, "\".\" at the start", rig.path("files", .{}), 0, 1);

    try call(rig.path("given/one", .{}), &.{".."});
    try shows(folder, "\"..\"", top, 1, 2);
    try call(top, &.{"one/"});
    try shows(folder, "a name", rig.path("given/one", .{}), 2, 3);
    try call(top, &.{"."});
    try shows(folder, "\".\", which has a tab", top, 1, 3);
    // Names that read like another computer's.
    try call(rig.path("given/Notes:", .{}), &.{"."});
    try shows(folder, "\".\" in a folder that ends in a colon", rig.path("given/Notes:", .{}), 3, 4);
    try call(top, &.{"./box:/deep"});
    try shows(folder, "a folder with a colon on the way", rig.path("given/box:/deep", .{}), 4, 5);

    // A computer named by the socket of its daemon, which is this one's.
    try call(top, &.{try std.fmt.allocPrintSentinel(rig.arena, "sock:{s}:", .{rig.mux_sock}, 0)});
    try shows(folder, "a computer named by its socket", "/", 5, 6);
    try anyRows("a computer named by its socket");
    try call(top, &.{try std.fmt.allocPrintSentinel(rig.arena, "sock:{s}:{s}", .{ rig.mux_sock, rig.path("files", .{}) }, 0)});
    try shows(folder, "a folder there", rig.path("files", .{}), 6, 7);
    try lists("a folder there", 3);
    // The second key goes to a row of the tab that it closes.
    for (0..2) |_| try press("ctrl+w");
    try reaches(folder, "two closed", .{ .folders = 5, .folder = 4, .folder_row = true });

    try call(top, &.{"nosuch"});
    try shows(folder, "a name that is not there", rig.path("given/nosuch", .{}), 5, 6);
    try saysInstead("a name that is not there", "This folder could not be opened");
    rig.settle();
    rig.shot("missing", .{});
    _ = try rig.folder("given/nosuch");
    try call(top, &.{"nosuch"});
    try saysInstead("the same once it is there", "Empty folder");
    try shows(folder, "the same once it is there", rig.path("given/nosuch", .{}), 5, 6);
    _ = try rig.file("given/nosuch/new.txt", "");
    try lists("a file made in it after that", 1);

    try call(top, &.{"later"});
    try saysInstead("another one", "This folder could not be opened");
    _ = try rig.folder("given/later");
    try press("ctrl+r");
    try saysInstead("Refresh once it is there", "Empty folder");
    _ = try rig.file("given/later/new.txt", "");
    try lists("a file made in it after that", 1);
    try oneFolder();

    // One that is deleted while its tab is open, and made again.
    const deleted = try rig.folder("given/deleted");
    try call(top, &.{"deleted"});
    try saysInstead("a new folder", "Empty folder");
    if (c.rmdir(deleted) != 0) return rig.fail("cannot delete {s}", .{deleted});
    try saysInstead("the same once it is deleted", "This folder could not be opened");
    try firstOf(2);
    try call(top, &.{"deleted"});
    try shows(folder, "asked for while it is not there", deleted, 1, 2);
    try saysInstead("asked for while it is not there", "This folder could not be opened");
    try firstOf(2);
    _ = try rig.folder("given/deleted");
    try call(top, &.{"deleted"});
    try shows(folder, "asked for once it is there again", deleted, 1, 2);
    try saysInstead("asked for once it is there again", "Empty folder");
    const inside = try rig.file("given/deleted/new.txt", "");
    try lists("a file made in it after that", 1);

    // The same for one that is not the first of those asked for.
    if (c.unlink(inside) != 0 or c.rmdir(deleted) != 0) return rig.fail("cannot delete {s}", .{deleted});
    try saysInstead("deleted again", "This folder could not be opened");
    _ = try rig.folder("given/deleted");
    for ([_][]const u8{ "new", "more" }) |name| _ = try rig.file(try std.fmt.allocPrint(rig.arena, "given/deleted/{s}.txt", .{name}), "");
    try call(top, &.{ "one", "deleted" });
    try shows(folder, "asked for behind another", rig.path("given/one", .{}), 2, 3);
    try press("alt+2");
    try shows(folder, "the one behind it", deleted, 1, 3);
    try saysInstead("the one behind it", "");
    try lists("the one behind it", 2);
    try oneFolder();
}

/// Every folder given gets a tab, in that order, and the first one is on screen.
fn severalFolders() !void {
    const top = rig.path("given", .{});
    const one = rig.path("given/one", .{});
    const two = rig.path("given/two", .{});
    const three = rig.path("given/three", .{});
    const uri = try std.fmt.allocPrintSentinel(rig.arena, "file://{s}", .{two}, 0);
    const slashes = try std.fmt.allocPrintSentinel(rig.arena, "{s}//three/.", .{top}, 0);
    try call(top, &.{ "one", uri, "three", "one/", "one/../two", slashes });
    try shows(folder, "three folders, each of them twice", one, 1, 4);
    rig.settle();
    rig.shot("several", .{});
    try press("alt+3");
    try shows(folder, "the second of them", two, 2, 4);
    try press("alt+4");
    try shows(folder, "the third of them", three, 3, 4);
    try call(top, &.{ "two", "one" });
    try shows(folder, "two that have a tab", two, 2, 4);
    try oneFolder();

    try call(top, &.{ "--here", "one", "two" });
    try shows(folder, "--here", one, 1, 3);
    try oneFolder();
    try call(top, &.{ "--here", "./Notes:" });
    try shows(folder, "--here, a name that ends in a colon", rig.path("given/Notes:", .{}), 1, 2);
    try oneFolder();
    try call(top, &.{ "--tab", "one", "two" });
    const pane = for (try rig.tabsReach(2)) |tab| {
        if (tab.panes.len > 0 and tab.panes[0].id != folder) break tab.panes[0].id;
    } else return rig.fail("--tab: the tab has no pane", .{});
    try shows(pane, "--tab", one, 0, 2);
    for (0..2) |_| try rig.action("close_tab");
    _ = try rig.tabsReach(1);

    const first = rig.win;
    try call(top, &.{ "--new-window", "one", "two" });
    try windowsReach(2);
    const second = rig.newWindow(first) orelse return rig.fail("--new-window opened no window", .{});
    const other = for (try rig.tabsReach(2)) |tab| {
        if (tab.panes.len > 0 and tab.panes[0].id != folder) break tab.panes[0].id;
    } else return rig.fail("--new-window: the window has no pane", .{});
    try shows(other, "--new-window", one, 0, 2);
    try rig.app.closeWindow(second);
    try windowsReach(1);
    try rig.app.focusWindow(first);
    try inFront(folder);
}

/// The trash of somebody who never threw anything away: there is no folder for it yet, and looking makes none.
fn emptyTrash() !void {
    const trash = rig.path("data/Trash", .{});
    const files = rig.path("data/Trash/files", .{});
    try press("ctrl+t");
    try reaches(folder, "a tab for the trash", .{ .folders = 2, .folder = 1, .folder_row = true });
    try address(try std.fmt.allocPrint(rig.arena, "local:{s}", .{files}));
    try press("Return");
    try saysInstead("a trash that is not there yet", "The trash is empty");
    rig.settle();
    rig.shot("trash-empty", .{});
    try press("ctrl+r");
    rig.settle();
    try saysInstead("the same after Refresh", "The trash is empty");
    if (c.access(trash, c.F_OK) == 0) return rig.fail("looking into the trash made its folder", .{});

    // Another program throws the first thing away, a folder at a time.
    for ([_][:0]const u8{ trash, files }) |at| {
        if (c.mkdir(at, 0o700) != 0) return rig.fail("cannot make {s}", .{at});
        rig.pump(300);
    }
    _ = try rig.file("data/Trash/files/theirs.txt", "");
    try lists("the first thing in the trash", 1);
    // And one that empties it takes the folders along.
    pathz.removeTree(trash);
    try saysInstead("the trash without its folders", "The trash is empty");

    // Ours, from the tab beside it.
    const old = try rig.file("given/one/old.txt", "");
    try call(rig.path("given/one", .{}), &.{"."});
    try lists("a folder with something to throw away", 1);
    try press("ctrl+a");
    try press("Delete");
    var wait = rig.within(10_000);
    while (wait.more()) {
        if (c.access(old, c.F_OK) != 0) break;
    } else return rig.fail("Delete did not throw the file away", .{});
    try press("alt+2");
    try shows(folder, "the trash again", files, 1, 3);
    try lists("our first thing in the trash", 1);
    rig.settle();
    rig.shot("trash-first", .{});

    if (c.chmod(trash, 0) != 0) return rig.fail("cannot close {s}", .{trash});
    try press("ctrl+r");
    try saysInstead("a trash that cannot be read", "This folder could not be opened");
    _ = c.chmod(trash, 0o700);
    try press("ctrl+r");
    try lists("the trash that can be read again", 1);
    try oneFolder();

    // One that could not be read from the start.
    _ = c.chmod(trash, 0);
    try call("/", &.{files});
    try saysInstead("a trash that cannot be read, in a new tab", "This folder could not be opened");
    _ = c.chmod(trash, 0o700);
    try press("ctrl+r");
    try lists("the same once it can be read", 1);
    _ = try rig.file("data/Trash/files/more.txt", "");
    try lists("one more in it after that", 2);
    try oneFolder();
}

/// Put a file browser with a tab on each of `names` beside the first one; its first tab is where the
/// first one is. It is the `folder` of what follows.
fn paneBeside(names: []const [*:0]const u8) !void {
    try rig.action("new_browser_split");
    const first = folder;
    var wait = rig.within(10_000);
    while (folder == first and wait.more()) for ((try rig.tabs())[0].panes) |pane| {
        if (pane.id != first) folder = pane.id;
    };
    if (folder == first) return rig.fail("no second file browser beside the first", .{});
    try call(rig.path("given", .{}), try std.mem.concat(rig.arena, [*:0]const u8, &.{ &.{"--here"}, names }));
    try rig.tell(.{ .cmd = "focus", .pane = folder });
    rig.settle();
}

/// Select the file in the folder on screen with a click, so that the next key goes to its row.
fn rowClicked() !void {
    const files: FilesPane = .init(rig.allocator, rig.app, rig.win, folder, rig.gui_sock);
    const row = files.row("row.txt", 10_000) orelse return rig.fail("no row to click", .{});
    try rig.app.click(rig.win, row.x, row.y, 1);
    if (!files.selectedIs("row.txt", 10_000)) return rig.fail("the click selected nothing", .{});
}

/// Wait until `first` is the only pane, and see that it goes on.
fn goesOn(what: []const u8, first: u32) !void {
    folder = first;
    var wait = rig.within(10_000);
    var left: usize = 0;
    while (wait.more()) {
        var status: c_int = 0;
        if (rig.isOver(rig.pid, &status)) return rig.fail("{s}: the program ended with it, status {x}", .{ what, @as(c_uint, @bitCast(status)) });
        left = 0;
        for ((rig.ask(struct { tabs: []const rig.Tab = &.{} }, .{ .cmd = "list" }) orelse continue).tabs) |tab| left += tab.panes.len;
        if (left == 1) break;
    } else return rig.fail("{s}: {d} panes are left, not one", .{ what, left });
    // What went left something behind for later, which has its turn as well.
    rig.settle();
    try takesKeys("the pane beside it closed");
    rig.say("{s}: the other goes on", .{what});
}

/// A pane that closes takes its folder tabs along, and what they still had to do.
fn panesClose() !void {
    const first = folder;
    const top = rig.path("given", .{});
    // Two listings side by side with names that can be read.
    try rig.resize(1500, 900);
    for ([_][]const u8{ "one", "two" }) |name| _ = try rig.file(try std.fmt.allocPrint(rig.arena, "given/{s}/row.txt", .{name}), "");
    for (0..2) |_| {
        // The tab in front is not the last one: its end shows another.
        try paneBeside(&.{ "one", "two" });
        try shows(folder, "a pane with three folders", rig.path("given/one", .{}), 1, 3);
        try press("ctrl+shift+alt+w");
        try goesOn("a pane with three folders closed", first);
    }
    for (0..2) |_| {
        // The key that closes the tab goes to a row in it. The one that closes the pane keeps the row of tabs
        // until it is dealt with, and that counts its tabs again as they go.
        try paneBeside(&.{"one"});
        try call(top, &.{ "--here", "two" });
        try shows(folder, "the last of three folders", rig.path("given/two", .{}), 2, 3);
        try rowClicked();
        try press("ctrl+w");
        try press("ctrl+shift+alt+w");
        try goesOn("a pane closed right after one of its folders", first);
    }

    // A script closes the pane while it asks a question, which is answered after that.
    try paneBeside(&.{ "one", "two" });
    try shows(folder, "a pane that will ask", rig.path("given/one", .{}), 1, 3);
    try rowClicked();
    try press("shift+Delete");
    rig.settle();
    rig.shot("asks", .{});
    try rig.tell(.{ .cmd = "close-pane", .pane = folder });
    rig.settle();
    for ([_][]const u8{ "Tab", "Return" }) |key| try press(key);
    rig.settle();
    // The keyboard was with the pane when the question came.
    try rig.tell(.{ .cmd = "focus", .pane = first });
    try goesOn("a pane closed while it asked something", first);
    if (c.access(rig.path("given/one/row.txt", .{}), c.F_OK) != 0) return rig.fail("the answer deleted a file for a pane that is gone", .{});

    try paneBeside(&.{ "one", "two" });
    try shows(folder, "a pane that a session will take", rig.path("given/one", .{}), 1, 3);
    try rowClicked();
    try rig.tell(.{ .cmd = "new-durable-tab", .pane = folder });
    var wait = rig.within(10_000);
    while (wait.more()) if (listing(Folders, folder) == null) break;
    rig.settle();
    try press("ctrl+shift+alt+w");
    try goesOn("a pane taken by a session", first);

    try paneBeside(&.{ "one", "two" });
    try shows(folder, "a pane with a name to type", rig.path("given/one", .{}), 1, 3);
    try rowClicked();
    try press("F2");
    rig.settle();
    try press("ctrl+shift+alt+w");
    try goesOn("a pane closed during a rename", first);

    // A question below the address and a menu with menus in it go with the pane they are on.
    for ([_][]const u8{ "a question", "a menu" }) |open| {
        try paneBeside(&.{ "one", "two" });
        try shows(folder, "a pane that will open something", rig.path("given/one", .{}), 1, 3);
        try rowClicked();
        if (std.mem.eql(u8, open, "a menu")) {
            const files: FilesPane = .init(rig.allocator, rig.app, rig.win, folder, rig.gui_sock);
            const row = files.row("row.txt", 10_000) orelse return rig.fail("no row to click", .{});
            try rig.app.click(rig.win, row.x, row.y, 3);
        } else try press("ctrl+s");
        _ = try rig.popup(open);
        try rig.tell(.{ .cmd = "close-pane", .pane = folder });
        rig.settle();
        try rig.tell(.{ .cmd = "focus", .pane = first });
        try goesOn(try std.fmt.allocPrint(rig.arena, "a pane closed under {s}", .{open}), first);
    }
    // GTK says that of a widget it frees with another still on it, which is never freed then.
    if (std.mem.indexOf(u8, complaints(), "children left") != null) return rig.fail("something stayed on a widget that is gone", .{});
}

// ── the list of transfers ─────────────────────────────────────────

const Point = struct { x: f64, y: f64 };

const List = struct {
    popover: bool = false,
    clear: ?Point = null,
    show_all: ?Point = null,
    note: []const u8 = "",
    entries: []const struct { name: []const u8, state: []const u8, dismiss: ?Point = null } = &.{},

    fn now() List {
        return (rig.ask(struct { transfers: List = .{} }, .{ .cmd = "browser-transfers", .pane = folder }) orelse return .{}).transfers;
    }

    /// Wait until it has `count` entries and says `note`.
    fn reaches(what: []const u8, count: usize, note: []const u8) !List {
        var wait = rig.within(10_000);
        var last: List = .{};
        while (wait.more()) {
            last = now();
            if (last.entries.len == count and std.mem.indexOf(u8, last.note, note) != null and (note.len > 0 or last.note.len == 0)) {
                // The places are those of the frame that follows.
                rig.settle();
                return now();
            }
        }
        rig.shot("transfers", .{});
        return rig.fail("{s}: {d} entries, wanted {d}; it says \"{s}\", wanted \"{s}\"", .{ what, last.entries.len, count, last.note, note });
    }

    fn xOf(self: List, name: []const u8) !Point {
        for (self.entries) |e| if (std.mem.eql(u8, e.name, name)) return e.dismiss orelse break;
        return rig.fail("{s} has no X", .{name});
    }

    fn clickOn(win: u32, at: ?Point, what: []const u8) !void {
        const p = at orelse return rig.fail("{s} is not on screen", .{what});
        try rig.app.click(win, p.x, p.y, 1);
    }
};

/// What 0.2.7 left behind: files dragged to another program that could not be
/// fetched, whose records say failed and stopped. With them a cut that left its
/// original under another name, and an edit that did not get back.
fn oldFailures() !void {
    for (1..10) |i| try oldRecord(try std.fmt.allocPrint(rig.arena, "shot-{d}", .{i}), i,
        \\"kind":"upload","cancel_requested":true,"src":{"host":"box","path":"/s/x"},"message":"stat /s/x on box: NOENT"
    );
    try oldRecord("cut", 20,
        \\"kind":"download","mediated":true,"user_copy":true,"coordinator_set":true,"delete_src_after":true,"src":{"path":"/s/cut"},"message":"no permission; the source is called .cut.sketerm-move-7 until this is tried again"
    );
    try oldRecord("edit", 21,
        \\"kind":"upload","watch_token":"gone","src":{"path":"/cache/edit"},"message":"changed there since you opened it"
    );
}

fn oldRecord(name: []const u8, order: usize, more: []const u8) !void {
    _ = try rig.file(
        try std.fmt.allocPrint(rig.arena, "sketerm/file-transfers.d/i-{s}.json", .{name}),
        try std.fmt.allocPrint(rig.arena, "{{\"version\":6,\"rtype\":\"intent\",\"intent\":{{\"token\":\"{0s}\",\"client_token\":\"c-{0s}\",\"dst\":{{\"path\":\"/d/{0s}\"}},\"state\":\"failed\",\"job\":{1d},\"order\":{1d},{2s}}}}}", .{ name, order, more }),
    );
}

fn failuresGo() !void {
    _ = try List.reaches("the entries of an older version", 11, "");
    try press("ctrl+shift+j");
    const popover = try rig.popup("the list of transfers");
    // The newest that is over is on top.
    try List.clickOn(popover, try List.now().xOf("shot-9"), "the X of a failed transfer");
    const less = try List.reaches("the X of a failed transfer", 10, "");
    for (less.entries) |e| if (std.mem.eql(u8, e.name, "shot-9")) return rig.fail("the X took off another entry", .{});
    try List.clickOn(popover, less.clear, "Clear Finished");
    _ = try List.reaches("Clear Finished", 2, "2 stay in the list because they need you. cut: a file of it may still have a hidden name.");
    rig.shotOf(popover, "cleared", .{});

    // The next program finds what is left, and nothing of what went.
    try press("Escape");
    try rig.app.closeWindow(rig.win);
    const status = try rig.ended();
    if (status != 0) return rig.fail("the process did not end cleanly (status {x})", .{@as(c_uint, @bitCast(status))});
    try startThere();
    folder = (try rig.tabsReach(1))[0].panes[0].id;
    _ = try List.reaches("the list after a restart", 2, "");
    try press("ctrl+shift+j");
    try List.clickOn(try rig.popup("the list of transfers"), List.now().show_all, "Show All Transfers");
    try rig.noPopup();
    try List.clickOn(rig.win, try List.now().xOf("edit"), "the X of an edit");
    _ = try List.reaches("the X of an edit", 1, "Taken off the list. /cache/edit did not get to /d/edit");
    try List.clickOn(rig.win, try List.now().xOf("cut"), "the X of a cut");
    _ = try List.reaches("the X of a cut", 0, "the source is called .cut.sketerm-move-7");
    rig.shot("center", .{});
    if (c.rmdir(rig.path("sketerm/file-transfers.d", .{})) != 0) return rig.fail("records of the transfers are left", .{});
}

/// Every ssh leads to a computer that greets at length, refuses the login and counts.
fn refusingComputer() !void {
    const ssh = try rig.file("refusing-ssh", try std.fmt.allocPrint(rig.arena,
        \\#!/bin/sh
        \\if [ "$1" = "-G" ]; then printf 'hostname 127.0.0.1\n'; exit 0; fi
        \\echo login >> '{s}/logins'
        \\printf '%05000d\n' 0 >&2
        \\echo 'me@locked: Permission denied (publickey,password).' >&2
        \\exit 255
        \\
    , .{rig.dir}));
    if (c.chmod(ssh, 0o755) != 0) return rig.fail("cannot make {s} executable", .{ssh});
    _ = c.setenv("SKETERM_SSH", ssh, 1);
    // Something to put there, which is a login of its own.
    _ = c.setenv("SKETERM_MUX_PORTABLE", bindir.path(.@"sketerm-mux"), 1);
}

fn logins(what: []const u8, want: usize, settle_ms: i64) !void {
    const count = struct {
        fn now() usize {
            return std.mem.count(u8, rig.read(rig.path("logins", .{})) orelse "", "login\n");
        }
    };
    var wait = rig.within(10_000);
    while (count.now() < want and wait.more()) {}
    rig.pump(settle_ms);
    if (count.now() != want) return rig.fail("{s}: {d} login(s), wanted {d}", .{ what, count.now(), want });
    rig.say("{s}: {d} login(s)", .{ what, want });
}

/// Type `text` in the place of the address.
fn address(text: []const u8) !void {
    try press("ctrl+l");
    rig.settle();
    try press("ctrl+a");
    try rig.app.typeText(rig.win, text);
}

/// Tab completes what is typed of a folder's name: from a list that has to be read, and from the one on the screen.
fn completes() !void {
    try completed("given/o", "given/one");
    try address(rig.path("given", .{}));
    try press("Return");
    try shows(folder, "an address", rig.path("given", .{}), 0, 1);
    try completed("given/th", "given/three");
}

fn completed(comptime typed: []const u8, comptime name: []const u8) !void {
    try address(rig.path(typed, .{}));
    var wait = rig.within(10_000);
    offered: while (wait.more()) {
        for (rig.app.windows.items) |w| if (w.popup and w.frames > 0) break :offered;
    } else return rig.fail("no folder is offered for \"" ++ typed ++ "\"", .{});
    try press("Tab");
    try press("Return");
    try shows(folder, "\"" ++ typed ++ "\" and Tab", rig.path(name, .{}), 0, 1);
}

/// A server locks out who fails too often: only what the user asks for is tried there, and the window says why it failed.
fn refusedLogin() !void {
    const files: FilesPane = .init(rig.allocator, rig.app, rig.win, folder, rig.gui_sock);
    try address("locked:/t");
    try logins("an address of another computer", 1, 0);
    for (0..8) |_| {
        try rig.app.typeText(rig.win, "h");
        rig.pump(300);
    }
    try logins("eight letters more", 1, 500);
    try press("Return");
    if (!files.says("locked refused the login: Permission denied (publickey,password) -- refresh to retry", 10_000)) return rig.fail("the window does not say why there is no folder", .{});
    rig.shot("refused", .{});
    try logins("Enter, and nothing for some seconds", 2, 6_000);
    try press("ctrl+r");
    try logins("Refresh", 3, 0);
    try address(try std.fmt.allocPrint(rig.arena, "local:{s}", .{rig.path("files", .{})}));
    try press("Return");
    try lists("back in the folder", 3);
}

/// What the program says on stderr.
fn complaints() []const u8 {
    return rig.read(rig.path("complaints", .{})) orelse "";
}

/// Start the file manager in the folder `files`, with stderr where `complaints` finds it.
fn startThere() !void {
    const own = c.dup(2);
    defer _ = c.close(own);
    const file = c.open(rig.path("complaints", .{}), c.O_WRONLY | c.O_CREAT | c.O_APPEND, @as(c_uint, 0o600));
    defer _ = c.close(file);
    if (own < 0 or c.dup2(file, 2) < 0) return rig.fail("nowhere to put what the program says", .{});
    defer _ = c.dup2(own, 2);
    var back: [4096:0]u8 = undefined;
    if (c.getcwd(&back, back.len) == null or c.chdir(rig.path("files", .{})) != 0) return rig.fail("cannot go to the folder", .{});
    defer _ = c.chdir(&back);
    try rig.start(.{ .args = &.{ "files", "." }, .socket = "files-" });
}

/// The file manager in the folder `files`, with folders for the command line beside that.
fn begin() !void {
    for ([_][]const u8{ "files/alpha.txt", "files/beta.txt", "files/gamma.txt" }) |name| _ = try rig.file(name, "");
    for ([_][]const u8{ "one", "two", "three", "Notes:", "box:/deep" }) |name| _ = try rig.folder(try std.fmt.allocPrint(rig.arena, "given/{s}", .{name}));
    // The trash is in there, and the user's own is not this rig's.
    _ = c.setenv("XDG_DATA_HOME", try rig.folder("data"), 1);
    try refusingComputer();
    // What is used after it was freed often still looks right: fill it with
    // nonsense, and end at what GTK says about that.
    _ = c.setenv("GLIBC_TUNABLES", "glibc.malloc.perturb=165", 1);
    _ = c.setenv("G_DEBUG", "fatal-criticals", 1);
    try rig.open("1600x1000");
    try startThere();
    folder = (try rig.tabsReach(1))[0].panes[0].id;
}

fn paths() !void {
    defer std.debug.print("{s}", .{complaints()});
    try begin();
    rig.stage = "relative paths";
    try relativePaths();
    rig.stage = "several folders";
    try severalFolders();
    rig.stage = "an empty trash";
    try emptyTrash();
    rig.say("PASS: a path is one of the folder it was typed in, and the trash may be empty", .{});
}

fn transfers() !void {
    defer std.debug.print("{s}", .{complaints()});
    try oldFailures();
    try begin();
    rig.stage = "failed transfers";
    try failuresGo();
    rig.say("PASS: failed transfers leave the list for good", .{});
}

fn login() !void {
    defer std.debug.print("{s}", .{complaints()});
    try begin();
    rig.stage = "a name completed";
    try completes();
    rig.stage = "a computer that refuses the login";
    try refusedLogin();
    rig.say("PASS: a computer that refuses the login is dialled when the user asks for it", .{});
}

fn folderAndWindowTabs() !void {
    defer std.debug.print("{s}", .{complaints()});
    try begin();
    rig.stage = "folder tabs";
    try folderTabs();
    rig.stage = "a terminal beside";
    try terminalBeside();
    rig.stage = "the palette";
    try paletteCommands();
    rig.stage = "a panel behind the folder";
    try panelBehind();
    rig.stage = "a panel in front of the folder";
    try panelInFront();
    rig.stage = "two windows";
    try firstWindowCloses();
    rig.say("PASS: a tab is a folder, and every window closes on its own", .{});
}

fn panes() !void {
    defer std.debug.print("{s}", .{complaints()});
    try begin();
    rig.stage = "a pane that closes";
    try panesClose();
    rig.say("PASS: a pane closes with its folder tabs, and the program goes on", .{});
}
