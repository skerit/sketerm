//! smoke-e2e stage about the windows of the file manager: a folder opened from a terminal joins the one that is open,
//! and a folder tab goes from window to window with what it has.

const std = @import("std");
const c = @import("../c.zig").c;
const clock = @import("../util/clock.zig");
const ctlsock = @import("ctlsock.zig");
const patience = @import("patience.zig");
const windows = @import("windows.zig");
const readfile = @import("../util/readfile.zig");
const writeFile = @import("../util/atomicwrite.zig").writeFile;
const FilesPane = @import("filespane.zig").FilesPane;
const Rig = windows.Rig;

/// The file manager that a terminal's menu started, a program of its own.
const Manager = struct {
    rig: *Rig,
    pid: c.pid_t,
    sock: [:0]const u8,
    /// Its panes told of already.
    known: std.ArrayList(u32) = .empty,

    /// Its control socket says whose it is, `files-PID.sock`.
    fn find(rig: *Rig) error{Failed}!Manager {
        const dir = rig.text("{s}/sketerm", .{rig.rt});
        const by = clock.nowMs() + patience.wait(20_000);
        while (clock.nowMs() < by) : (rig.pump(25)) {
            const d = c.opendir(dir) orelse continue;
            defer _ = c.closedir(d);
            while (c.readdir(d)) |entry| {
                const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.*.d_name)));
                if (!std.mem.startsWith(u8, name, "files-") or !std.mem.endsWith(u8, name, ".sock")) continue;
                const pid = std.fmt.parseInt(c.pid_t, name["files-".len .. name.len - ".sock".len], 10) catch continue;
                if (windows.alive(pid)) return .{ .rig = rig, .pid = pid, .sock = rig.text("{s}/{s}", .{ dir, name }) };
            }
        }
        return rig.fail("the file manager has no control socket", .{});
    }

    fn stop(self: *Manager) void {
        _ = c.kill(self.pid, c.SIGTERM);
        const by = clock.nowMs() + 5_000;
        while (windows.alive(self.pid) and clock.nowMs() < by) self.rig.pump(50);
        if (windows.alive(self.pid)) _ = c.kill(self.pid, c.SIGKILL);
    }

    fn tabs(self: *Manager) []const windows.Tab {
        const said = ctlsock.roundtrip(self.rig.arena, self.rig.app, self.sock, "{\"cmd\":\"list\"}\n") orelse return &.{};
        const got = std.json.parseFromSliceLeaky(windows.Listed, self.rig.arena, said, .{ .ignore_unknown_fields = true }) catch return &.{};
        return got.tabs;
    }

    fn action(self: *Manager, name: []const u8, pane: u32) error{Failed}!void {
        const said = ctlsock.roundtrip(self.rig.arena, self.rig.app, self.sock, self.rig.text("{{\"cmd\":\"action\",\"data\":\"{s}\",\"pane\":{d}}}\n", .{ name, pane })) orelse "";
        if (std.mem.indexOf(u8, said, "\"ok\":true") == null) return self.rig.fail("the file manager refused {s}: {s}", .{ name, said });
    }

    /// Its next window, which shows one folder.
    fn window(self: *Manager, what: []const u8, folder: []const u8) error{Failed}!FilesPane {
        const win = try self.rig.newWindow(what);
        const by = clock.nowMs() + patience.wait(20_000);
        while (clock.nowMs() < by) : (self.rig.pump(25)) for (self.tabs()) |tab| for (tab.panes) |p| {
            if (std.mem.indexOfScalar(u32, self.known.items, p.id) != null) continue;
            self.known.append(self.rig.arena, p.id) catch return self.rig.fail("out of memory", .{});
            const files: FilesPane = .init(self.rig.arena, self.rig.app, win, p.id, self.sock);
            try self.shows(files, folder, 0, 1);
            return files;
        };
        return self.rig.fail("{s} window is not listed", .{what});
    }

    fn shows(self: *Manager, files: FilesPane, folder: []const u8, at: usize, of: usize) error{Failed}!void {
        if (!files.folderTabIs(folder, at, of, 15_000)) return self.rig.fail("no window has {s} as its folder {d} of {d}", .{ folder, at + 1, of });
    }
};

/// Take the shell of `pane` to `dir`, and wait until its terminal knows: a plain sh has to say so itself.
fn enter(rig: *Rig, pane: u32, dir: []const u8) error{Failed}!void {
    _ = try rig.typed(pane, rig.text("cd {s} && printf '\\033]7;file://%s\\033\\134' \"$PWD\" >/dev/tty; pwd", .{dir}));
    const by = clock.nowMs() + patience.wait(10_000);
    while (clock.nowMs() < by) : (rig.pump(25))
        for (try rig.panes(1)) |tab| if (std.mem.endsWith(u8, tab.panes[0].cwd, dir)) return;
    return rig.fail("the terminal does not know that its shell went to {s}", .{dir});
}

fn select(rig: *Rig, files: FilesPane, name: []const u8) error{Failed}!void {
    const at = files.row(name, 15_000) orelse return rig.fail("{s} is not on screen", .{name});
    rig.app.click(files.win, at.x, at.y, 1) catch return rig.fail("{s} could not be clicked", .{name});
    if (!files.selectedIs(name, 10_000)) return rig.fail("a click did not select {s}", .{name});
}

/// Press an arrow key in `files`; the cursor has to be next to the row called `name`.
fn cursorGoes(rig: *Rig, files: FilesPane, key: []const u8, name: []const u8) error{Failed}!void {
    rig.app.pressKey(files.win, key) catch return rig.fail("no key reached the file manager", .{});
    if (!files.selectedIs(name, 5_000)) return rig.fail("{s} did not go to {s}", .{ key, name });
}

/// Wait until a popup is there, or none.
fn popup(rig: *Rig, wanted: bool, otherwise: []const u8) error{Failed}!void {
    const by = clock.nowMs() + patience.wait(10_000);
    while (clock.nowMs() < by) : (rig.pump(25)) if ((popupBut(rig, 0) != null) == wanted) return;
    return rig.fail("{s}", .{otherwise});
}

/// A popup that is not the one called `old`.
fn popupBut(rig: *Rig, old: u32) ?u32 {
    for (rig.app.windows.items) |w| if (w.popup and w.frames > 0 and w.id != old) return w.id;
    return null;
}

/// Somewhere below the few rows of `files`.
fn space(rig: *Rig, files: FilesPane) error{Failed}!struct { x: f64, y: f64 } {
    const w = rig.app.winById(files.win) orelse return rig.fail("a window of the file manager is gone", .{});
    return .{ .x = @as(f64, @floatFromInt(w.w)) * 0.6, .y = @as(f64, @floatFromInt(w.h)) * 0.8 };
}

/// How often the rig's ssh was asked for a connection.
fn dialled(rig: *Rig) usize {
    const log = readfile.sized(rig.arena, rig.text("{s}/ssh-dials", .{rig.rt}), 1 << 20) catch null orelse return 0;
    return std.mem.count(u8, log, "dial ");
}

/// `findWord` is the rig's OCR: the centre of a word on a window.
pub fn folders(rig: *Rig, findWord: anytype) error{Failed}!void {
    const top = rig.text("{s}/moves", .{rig.rt});
    for ([_][]const u8{ "", "/MEADOW", "/HARBOR", "/HARBOR/INNER" }) |dir|
        if (c.mkdir(rig.text("{s}{s}", .{ top, dir }), 0o700) != 0) return rig.fail("the folders could not be made", .{});
    for ([_][]const u8{ "MEADOW/FIRST.txt", "MEADOW/OTTER.txt", "MEADOW/PLANT.txt", "HARBOR/INNER/SECOND.txt", "HARBOR/INNER/THIRD.txt", "HARBOR/INNER/FOURTH.txt" }) |file|
        writeFile(rig.text("{s}/{s}", .{ top, file }), "text\n", 0o600) catch return rig.fail("the folders could not be filled", .{});
    // More than a window shows.
    for (10..70) |n| writeFile(rig.text("{s}/MEADOW/NOTE{d}.txt", .{ top, n }), "text\n", 0o600) catch return rig.fail("the folders could not be filled", .{});

    // Out of a terminal: the second folder joins the window of the first, unless it is asked for in one of its own.
    _ = try rig.launch(&.{});
    const shell = (try rig.panes(1))[0].panes[0].id;
    try enter(rig, shell, rig.text("{s}/MEADOW", .{top}));
    try rig.action("files_open_app", shell);
    var manager = try Manager.find(rig);
    defer manager.stop();
    const one = try manager.window("the file manager's first", "MEADOW");
    try enter(rig, shell, rig.text("{s}/HARBOR", .{top}));
    try rig.action("files_open_app", shell);
    try manager.shows(one, "HARBOR", 1, 2);
    // A folder that is open already is shown, not opened again.
    try rig.action("files_open_app", shell);
    try rig.noneMore(clock.nowMs(), "the second or the third \"Open in Sketerm Files\"");
    try manager.shows(one, "HARBOR", 1, 2);
    try rig.action("files_open_window", shell);
    const two = try manager.window("the file manager's second", "HARBOR");
    try manager.shows(one, "HARBOR", 1, 2);
    // So is one that is open in another window than the one used last.
    try rig.again(&.{ "files", rig.text("{s}/MEADOW", .{top}) });
    try manager.shows(one, "MEADOW", 0, 2);
    try manager.shows(two, "HARBOR", 0, 1);
    rig.app.pressKey(one.win, "alt+2") catch return rig.fail("no key reached the first window", .{});
    try manager.shows(one, "HARBOR", 1, 2);

    // A history of two folders and a selection. A file still goes from window to window.
    const inner = one.row("INNER", 15_000) orelse return rig.fail("INNER is not on screen", .{});
    rig.app.clickEx(one.win, inner.x, inner.y, 1, 0, 2) catch return rig.fail("INNER could not be opened", .{});
    try manager.shows(one, "INNER", 1, 2);
    const file = one.row("FOURTH.txt", 15_000) orelse return rig.fail("FOURTH.txt is not on screen", .{});
    const drop = try space(rig, two);
    _ = rig.app.moveMouse(one.win, file.x, file.y) catch {};
    _ = rig.app.waitVisualSettle(one.win, 300, 8_000, 0.01, null);
    rig.app.dragDndBetween(one.win, file.x, file.y, two.win, drop.x, drop.y, 1) catch return rig.fail("the file could not be dragged", .{});
    if (two.row("FOURTH.txt", 15_000) == null or !one.rowGone("FOURTH.txt", 10_000)) return rig.fail("a file dragged to the other window did not move there", .{});
    try select(rig, one, "THIRD.txt");

    // Its tab to the window that shows one folder, and so no row of tabs.
    var tab = one.control(.folder_tab, 10_000) orelse return rig.fail("two folders have no row of tabs", .{});
    rig.app.dragDndBetween(one.win, tab.x, tab.y, two.win, drop.x, drop.y, 1) catch return rig.fail("the folder tab could not be dragged", .{});
    try manager.shows(two, "INNER", 1, 2);
    try manager.shows(one, "MEADOW", 0, 1);
    if (!two.selectedIs("THIRD.txt", 5_000)) return rig.fail("the folder tab lost its selection on the way", .{});
    try cursorGoes(rig, two, "Up", "SECOND.txt");
    rig.app.pressKey(two.win, "alt+Left") catch return rig.fail("no key reached the second window", .{});
    try manager.shows(two, "HARBOR", 1, 2);
    rig.app.pressKey(two.win, "alt+Right") catch return rig.fail("no key reached the second window", .{});
    try manager.shows(two, "INNER", 1, 2);

    // Let go over its own files it stays, and left of the other tab it goes there.
    tab = two.control(.folder_tab, 10_000) orelse return rig.fail("the folder that came has no tab", .{});
    rig.app.dragDnd(two.win, tab.x, tab.y, drop.x, drop.y, 1) catch return rig.fail("the folder tab could not be dragged", .{});
    const let_go = clock.nowMs();
    try manager.shows(two, "INNER", 1, 2);
    rig.app.pressKey(two.win, "ctrl+Tab") catch return rig.fail("no key reached the second window", .{});
    try manager.shows(two, "HARBOR", 0, 2);
    try rig.noneMore(let_go, "a folder tab let go in its own window");
    const first = two.control(.folder_tab, 10_000) orelse return rig.fail("the first folder has no tab", .{});
    rig.app.dragDnd(two.win, tab.x, tab.y, first.x - 10, first.y, 1) catch return rig.fail("the folder tab could not be dragged", .{});
    try manager.shows(two, "INNER", 0, 2);

    // The last folder of a window goes by the palette, and the window with it. The folder stays where it was
    // scrolled to, and its keyboard cursor on its row.
    try select(rig, one, "FIRST.txt");
    try cursorGoes(rig, one, "End", "PLANT.txt");
    for (0..3) |_| {
        rig.app.focusWindow(one.win) catch return rig.fail("the first window could not be activated", .{});
        try manager.action("command_palette", one.pane);
        one.acted();
        _ = rig.app.waitVisualSettle(one.win, 200, 8_000, 0.1, null);
        rig.app.typeText(one.win, "move tab to window") catch return rig.fail("nothing could be typed in the palette", .{});
        rig.app.pressKey(one.win, "Return") catch return rig.fail("no key reached the palette", .{});
        const by = clock.nowMs() + patience.wait(5_000);
        while (rig.app.winById(one.win) != null and clock.nowMs() < by) rig.pump(50);
        if (rig.app.winById(one.win) == null) break;
        // A slow palette can lose what is typed.
        rig.app.pressKey(one.win, "Escape") catch {};
    }
    try rig.gone(one.win, "a window without a folder");
    try manager.shows(two, "MEADOW", 2, 3);
    if (two.row("PLANT.txt", 15_000) == null) return rig.fail("the folder that moved was scrolled", .{});
    try cursorGoes(rig, two, "Up", "OTTER.txt");

    // Out of every window it gets one of its own, and there it stays at the top.
    try cursorGoes(rig, two, "Home", "FIRST.txt");
    try select(rig, two, "NOTE13.txt");
    tab = two.control(.folder_tab, 10_000) orelse return rig.fail("three folders have no row of tabs", .{});
    rig.app.dragDndOut(two.win, tab.x, tab.y, 1) catch return rig.fail("the folder tab could not be dragged out", .{});
    const three = try manager.window("the dragged folder's", "MEADOW");
    try manager.shows(two, "HARBOR", 1, 2);
    if (three.row("FIRST.txt", 15_000) == null) return rig.fail("the folder that was dragged was scrolled", .{});
    try cursorGoes(rig, three, "Down", "NOTE14.txt");

    // A folder of another computer takes its connection along: nothing is dialled, and what changes there is seen.
    rig.app.focusWindow(three.win) catch return rig.fail("the third window could not be activated", .{});
    three.acted();
    try rig.again(&.{ "files", rig.text("localhost:{s}/HARBOR/INNER", .{top}) });
    try manager.shows(three, "INNER", 1, 2);
    if (three.row("THIRD.txt", 40_000) == null) return rig.fail("the folder of the other computer was never read", .{});
    // As icons, where the keyboard has a tile and no row.
    rig.app.pressKey(three.win, "ctrl+1") catch return rig.fail("no key reached the third window", .{});
    try select(rig, three, "SECOND.txt");
    // Out of the address and back it is there again.
    for ([_][]const u8{ "ctrl+l", "Escape" }) |key| rig.app.pressKey(three.win, key) catch return rig.fail("no key reached the third window", .{});
    try cursorGoes(rig, three, "Right", "THIRD.txt");
    // And so it is after a rename, which makes the tile anew.
    rig.app.pressKey(three.win, "F2") catch return rig.fail("no key reached the third window", .{});
    try popup(rig, true, "F2 asked for no name");
    // To the popup, which has the keyboard.
    rig.app.typeText(null, "TULIP.txt") catch return rig.fail("no name could be typed", .{});
    rig.app.pressKey(null, "Return") catch return rig.fail("no key reached the name", .{});
    try popup(rig, false, "the new name was not taken");
    if (three.row("TULIP.txt", 15_000) == null or !three.selectedIs("TULIP.txt", 5_000)) return rig.fail("THIRD.txt did not get its new name", .{});
    try cursorGoes(rig, three, "Left", "SECOND.txt");
    // A name that is typed takes the cursor along.
    rig.app.typeText(three.win, "tul") catch return rig.fail("no letter reached the third window", .{});
    if (!three.selectedIs("TULIP.txt", 5_000)) return rig.fail("typing its name did not select TULIP.txt", .{});
    try cursorGoes(rig, three, "Left", "SECOND.txt");
    const dials = dialled(rig);
    tab = three.control(.folder_tab, 10_000) orelse return rig.fail("the folder of the other computer has no tab", .{});
    rig.app.dragDndBetween(three.win, tab.x, tab.y, two.win, drop.x, drop.y, 1) catch return rig.fail("the folder tab could not be dragged", .{});
    try manager.shows(two, "INNER", 2, 3);
    if (two.row("SECOND.txt", 15_000) == null) return rig.fail("the folder that moved has no icons", .{});
    if (!two.selectedIs("SECOND.txt", 5_000)) return rig.fail("the icons that moved lost their selection", .{});
    try cursorGoes(rig, two, "Right", "TULIP.txt");
    writeFile(rig.text("{s}/HARBOR/INNER/LATER.txt", .{top}), "text\n", 0o600) catch return rig.fail("a file could not be written", .{});
    if (two.row("LATER.txt", 15_000) == null) return rig.fail("the folder that moved does not see a new file", .{});
    if (dials == 0 or dialled(rig) != dials) return rig.fail("the other computer was dialled {d} times before the move, {d} times after it", .{ dials, dialled(rig) });

    // A cut that waits for an answer takes its question along, and is carried out where it is answered.
    const kept = rig.text("{s}/HARBOR/INNER/OTTER (copy).txt", .{top});
    writeFile(rig.text("{s}/HARBOR/INNER/OTTER.txt", .{top}), "theirs\n", 0o600) catch return rig.fail("a file could not be written", .{});
    if (two.row("OTTER.txt", 15_000) == null) return rig.fail("the folder that moved does not see the second new file", .{});
    try select(rig, three, "NOTE14.txt");
    rig.app.typeText(three.win, "ott") catch return rig.fail("no letter reached the third window", .{});
    if (!three.selectedIs("OTTER.txt", 5_000)) return rig.fail("typing its name did not select OTTER.txt", .{});
    rig.app.pressKey(three.win, "ctrl+x") catch return rig.fail("no key reached the third window", .{});
    three.acted();
    rig.app.focusWindow(two.win) catch return rig.fail("the second window could not be activated", .{});
    two.acted();
    rig.app.pressKey(two.win, "ctrl+v") catch return rig.fail("no key reached the second window", .{});
    try popup(rig, true, "nobody was asked about the name that is taken");
    const asked = popupBut(rig, 0) orelse return rig.fail("the question did not stay", .{});
    const beside = try space(rig, three);
    tab = two.control(.folder_tab, 10_000) orelse return rig.fail("the folder of the other computer has no tab", .{});
    rig.app.dragDndBetween(two.win, tab.x, tab.y, three.win, beside.x, beside.y, 1) catch return rig.fail("the folder tab could not be dragged", .{});
    try manager.shows(three, "INNER", 1, 2);
    var by = clock.nowMs() + patience.wait(15_000);
    while (popupBut(rig, asked) == null and clock.nowMs() < by) rig.pump(25);
    const question = popupBut(rig, asked) orelse return rig.fail("the question did not come along", .{});
    _ = rig.app.waitVisualSettle(question, 200, 8_000, 0.1, null);
    by = clock.nowMs() + patience.wait(30_000);
    while (c.access(kept, c.F_OK) != 0) {
        if (clock.nowMs() >= by) return rig.fail("Keep Both kept nothing", .{});
        const at = findWord(rig.arena, rig.app, question, "Keep") orelse {
            rig.pump(50);
            continue;
        };
        rig.app.click(question, at.x, at.y, 1) catch {};
        const answered = clock.nowMs() + 2_000;
        while (c.access(kept, c.F_OK) != 0 and clock.nowMs() < answered) rig.pump(25);
    }
    // Its name is too long for an icon to be read there.
    if (!three.selectedIs("OTTER (copy).txt", 15_000)) return rig.fail("the window that was answered in did not select the file", .{});
    by = clock.nowMs() + patience.wait(15_000);
    while (c.access(rig.text("{s}/MEADOW/OTTER.txt", .{top}), c.F_OK) == 0) : (rig.pump(25))
        if (clock.nowMs() >= by) return rig.fail("the file that was cut is still there", .{});
    const theirs = readfile.sized(rig.arena, rig.text("{s}/HARBOR/INNER/OTTER.txt", .{top}), 64) catch null orelse "";
    if (!std.mem.eql(u8, theirs, "theirs\n")) return rig.fail("the file that was there already is now \"{s}\"", .{theirs});

    // Started anew, both windows have what they had last.
    try manager.action("restart", two.pane);
    try rig.gone(two.win, "the second window of the old program");
    try rig.gone(three.win, "the third window of the old program");
    _ = try rig.newWindow("the first restarted");
    _ = try rig.newWindow("the second restarted");
    try manager.shows(two, "HARBOR", 1, 2);
    try manager.shows(three, "INNER", 1, 2);
    if (manager.tabs().len != 2) return rig.fail("the restart made {d} windows of two", .{manager.tabs().len});
}
