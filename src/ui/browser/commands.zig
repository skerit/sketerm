//! What the file browser's commands (`filebrowser/commands.zig`) do,
//! which can act right now, which toggles are on, and which keys run
//! them. The menu bar, the toolbar menu, the command palette and the
//! key handler all come here, so a command behaves the same from each.

const std = @import("std");
const c = @import("../../c.zig").c;
const cmds = @import("../../filebrowser/commands.zig");
const browser_model = @import("../../filebrowser/model.zig");
const paths = @import("../../filebrowser/paths.zig");
const commandcat = @import("../commandcat.zig");
const input = @import("../input.zig");
const classicmenu = @import("classicmenu.zig");
const colview = @import("colview.zig");
const diskusage = @import("diskusage.zig");
const jobpanel = @import("jobpanel.zig");
const menu = @import("menu.zig");
const nav = @import("nav.zig");
const ops = @import("ops.zig");
const places = @import("places.zig");
const props = @import("props.zig");
const selection = @import("selection.zig");
const tabmove = @import("tabmove.zig");
const tabs = @import("tabs.zig");
const views = @import("views.zig");
const BTab = @import("types.zig").BTab;
const Dir = @import("types.zig").Dir;
const BrowserView = @import("view.zig").BrowserView;
const Window = @import("../window.zig").Window;
const logActionError = @import("../window.zig").logActionError;

pub const Command = cmds.Command;

/// Run `cmd` on this file browser. One that cannot act says why on the
/// status line, or does nothing.
pub fn run(self: *BrowserView, cmd: Command) void {
    const tab = self.currentTab();
    switch (cmd) {
        .new_folder => self.entryDialog(tab orelse return, .mkdir, null),
        .new_document => self.entryDialog(tab orelse return, .newfile, null),
        .terminal_here => {
            const t = tab orelse return;
            menu.openTerminalAt(self, t, t.root.path);
        },
        .terminal_tab => {
            const t = tab orelse return;
            _ = menu.openTerminalTabAt(self, t, t.root.path);
        },
        .search => openSearch(self),
        .filter => self.toggleFilter(),
        .location => openLocation(self),
        .jump => self.showFrecencyJump(),

        .back => self.goBack(tab orelse return),
        .forward => self.goForward(tab orelse return),
        .up => self.goUp(tab orelse return),
        .home => goHome(self, tab orelse return),
        .trash_folder => goTrash(self, tab orelse return),
        .shell_directory => goToShellDirectory(self, tab orelse return),
        .bookmark => places.bookmarkCurrent(self),

        .open_preview => _ = self.quickLookToggle(),
        .cut => ops.clipSelection(self, true),
        .copy => ops.clipSelection(self, false),
        .paste => ops.pasteIntoCurrent(self),
        .rename => renameSelection(self, tab orelse return),
        .trash => ops.trashSelection(self),
        .delete => ops.deleteSelection(self),
        .copy_to_peer => self.sendToPeer(false, null),
        .move_to_peer => self.sendToPeer(true, null),
        .undo => self.performUndo(),
        .redo => self.performRedo(),
        .select_all => self.selectPattern("*", false),
        .select_pattern => self.showSelectPattern(),
        .invert_selection => self.selectPattern("*", true),
        .visual_select => _ = selection.toggleVisual(self),
        .mark => selection.markDialog(self),
        .properties => showProperties(self, tab orelse return),

        .hidden_files => flip(self.hidden_toggle),
        .view_icons => setMode(self, tab orelse return, .icons),
        .view_details => setMode(self, tab orelse return, .details),
        .view_compact => setMode(self, tab orelse return, .compact),
        .view_columns => setMode(self, tab orelse return, .miller),
        .flat_view => self.toggleFlat(tab orelse return),
        .disk_usage => analyzeUsage(tab orelse return),
        .reload => self.refreshTab(tab orelse return),
        .places_sidebar => flip(self.places_toggle),
        .info_panel => flip(self.info_toggle),
        .transfer_center => jobpanel.toggleTransferCenter(self),

        .new_tab => nav.newTabHere(self),
        .new_window => openWindow(self, tab),
        .move_to_new_window => if (available(self, cmd)) tabmove.toNewWindow(tab orelse return),
        .move_to_window => tabmove.choose(self, tab orelse return),
        .reopen_tab => self.reopenClosedTab(),
        .close_tab => closeFolderTab(self, tab orelse return),
        .split_right => split(self, c.GTK_ORIENTATION_HORIZONTAL),
        .split_down => split(self, c.GTK_ORIENTATION_VERTICAL),
        .show_shell => if (self.pane) |pane| pane.setBrowserVisible(false),
        .close_pane => self.closePaneDeferred(),
        .close_window => if (self.ownerWindow()) |win| c.gtk_window_close(@ptrCast(win.app_window)),
        .preferences => if (self.ownerWindow()) |win| win.openPrefs(),
    }
}

/// `cmd`'s own key was pressed.
/// @return false when the key is not the command's right now, so it
///         goes on to whatever else wants it.
pub fn key(self: *BrowserView, cmd: Command) bool {
    if (self.picker != null and !cmds.inPicker(cmd)) return false;
    switch (cmd) {
        // Mid-word, Space belongs to type-ahead.
        .open_preview => return nav.quickLookKey(self),
        .rename, .trash, .delete => if (!available(self, cmd)) return false,
        .copy_to_peer, .move_to_peer => if (self.peerView() == null) return false,
        else => {},
    }
    run(self, cmd);
    return true;
}

/// Whether `cmd` has something to act on. Menus grey out the ones that
/// have not, and the palette leaves them out.
pub fn available(self: *BrowserView, cmd: Command) bool {
    return availableIn(self, self.currentTab(), cmd);
}

fn availableIn(self: *BrowserView, tab: ?*BTab, cmd: Command) bool {
    if (self.picker != null and !cmds.inPicker(cmd)) return false;
    const selected = if (tab) |t| t.selected.items.len else 0;
    return switch (cmd) {
        .new_folder, .new_document => isPlace(tab),
        .terminal_here => isPlace(tab) and switch (ops.shellVerdict(self, tab.?)) {
            // `busy` stays: running it says what is in the way.
            .ok, .busy => true,
            .other_host, .no_shell => false,
        },
        .terminal_tab => isPlace(tab) and self.on_host_term != null,
        .jump => self.frecency.items.len > 0,

        .back => if (tab) |t| t.usage != null or t.back.items.len > 0 else false,
        .forward => if (tab) |t| t.usage == null and t.fwd.items.len > 0 else false,
        .up => if (tab) |t| t.root.path.len > 1 else false,
        .trash_folder => trashAvailable(tab),
        .shell_directory => if (self.pane) |pane| pane.terminal.cwd != null else false,
        .bookmark => isPlace(tab) and !places.isBookmarked(self, tab.?),

        .open_preview => selected > 0,
        .cut, .copy, .trash, .delete => isPlace(tab) and selected > 0,
        .paste => isPlace(tab) and ops.canPaste(self, tab.?),
        .rename => isPlace(tab) and (selected > 1 or renameTarget(tab.?) != null),
        .copy_to_peer, .move_to_peer => isPlace(tab) and selected > 0 and self.peerView() != null,
        .undo => !self.history_busy and self.undo_stack.items.len > 0,
        .redo => !self.history_busy and self.redo_stack.items.len > 0,
        .visual_select => if (tab) |t| t.view_mode != .icons and colview.itemCount(t) > 0 else false,
        .mark => selected > 0,
        .properties => isPlace(tab),
        .flat_view => if (tab) |t| views.flatOn(t) or (isPlace(tab) and !t.root.flat) else false,
        .disk_usage => isPlace(tab) and !tab.?.root.flat,

        .search,
        .filter,
        .location,
        .home,
        .select_all,
        .select_pattern,
        .invert_selection,
        .hidden_files,
        .view_icons,
        .view_details,
        .view_compact,
        .view_columns,
        .reload,
        => tab != null,

        .places_sidebar, .info_panel, .transfer_center => true,
        .new_tab, .new_window, .close_window, .preferences => true,
        .move_to_new_window => tab != null and tabmove.movable(tab.?) and self.tabs.items.len > 1,
        .move_to_window => tab != null and tabmove.movable(tab.?) and blk: {
            var buf: [tabmove.MAX_WINDOWS]*BrowserView = undefined;
            break :blk tabmove.others(self, &buf).len > 0;
        },
        .reopen_tab => self.closed_tabs.closed.items.len > 0,
        .close_tab => self.tabs.items.len > 1 or Window.filesIdentity(),
        .split_right, .split_down, .show_shell, .close_pane => self.pane != null,
    };
}

/// Whether the toggle `cmd` is on; null for a command that is no toggle.
pub fn checked(self: *BrowserView, cmd: Command) ?bool {
    const tab = self.currentTab();
    const mode: ?browser_model.ViewMode = if (tab) |t| t.view_mode else null;
    return switch (cmd) {
        .hidden_files => if (tab) |t| t.show_hidden else false,
        .view_icons => mode == .icons,
        .view_details => mode == .details,
        .view_compact => mode == .compact,
        .view_columns => mode == .miller,
        .flat_view => if (tab) |t| views.flatOn(t) else false,
        .visual_select => if (tab) |t| t.sel.anchor != null else false,
        .places_sidebar => self.places_on,
        .info_panel => self.preview_on,
        .transfer_center => self.jobs_panel.center_open,
        else => null,
    };
}

// ── keys ─────────────────────────────────────────────────────────

/// One key of the command table, lower-cased like `nav.Chord`.
pub const Key = struct { keyval: c_uint, mods: c_uint, cmd: Command };

const MAX_KEYS = 96;
var key_table: [MAX_KEYS]Key = undefined;
var key_count: usize = 0;

/// Every key the command table names, parsed once.
pub fn keys() []const Key {
    if (key_count == 0) {
        for (0..cmds.COMMAND_COUNT) |i| {
            const cmd: Command = @enumFromInt(i);
            for (cmds.accels(cmd)) |accel| {
                const parsed = input.parseAccel(accel) orelse continue;
                if (key_count == MAX_KEYS) break;
                key_table[key_count] = .{ .keyval = parsed.keyval, .mods = parsed.mods & input.SIGNIFICANT_MODS, .cmd = cmd };
                key_count += 1;
            }
        }
    }
    return key_table[0..key_count];
}

/// The command a key belongs to. `keyval` is lower-cased, `mods` holds
/// only `input.SIGNIFICANT_MODS`.
pub fn forKey(keyval: c_uint, mods: c_uint) ?Command {
    for (keys()) |k| {
        if (k.keyval == keyval and k.mods == mods) return k.cmd;
    }
    return null;
}

/// The key that runs `cmd`, as text for a menu or the palette: the
/// browser's own, else the one bound to the window action that does the
/// same. Caller frees.
pub fn keyLabel(allocator: std.mem.Allocator, win: ?*Window, cmd: Command) ?[:0]u8 {
    const accels = cmds.accels(cmd);
    if (accels.len > 0) {
        const parsed = input.parseAccel(accels[0]) orelse return null;
        return input.accelLabel(allocator, parsed.keyval, parsed.mods);
    }
    const action = commandcat.windowAction(Window.application(), cmd) orelse return null;
    const w = win orelse return null;
    return input.actionKey(allocator, w.bindings.items, action);
}

/// Room for any `label`.
pub const LABEL_MAX = 256;

/// `cmd`'s name for a menu or the palette. Undo and Redo say what they
/// would undo, a move to the one other window which that is.
pub fn label(view: ?*BrowserView, cmd: Command, buf: *[LABEL_MAX]u8) [:0]const u8 {
    const name = cmds.label(cmd);
    const v = view orelse return name;
    const stack = switch (cmd) {
        .undo => v.undo_stack.items,
        .redo => v.redo_stack.items,
        .move_to_window => return tabmove.label(v, buf),
        else => return name,
    };
    if (stack.len == 0) return name;
    return std.fmt.bufPrintSentinel(buf, "{s} {s}", .{ name, stack[stack.len - 1].describe() }, 0) catch name;
}

// ── menu rows ────────────────────────────────────────────────────

/// A menu row for `cmd`: name, icon or check mark and key, greyed out
/// while the command has nothing to act on. `view` is null in a window
/// that has no file browser left.
pub fn addRow(
    m: classicmenu.Menu,
    allocator: std.mem.Allocator,
    win: ?*Window,
    view: ?*BrowserView,
    cmd: Command,
    cb: classicmenu.Handler,
    ctx: ?*anyopaque,
) void {
    const text = keyLabel(allocator, win, cmd);
    defer if (text) |s| allocator.free(s);
    var buf: [LABEL_MAX]u8 = undefined;
    m.row(.{
        .label = label(view, cmd, &buf).ptr,
        .icon = .{ .name = cmds.icon(cmd).ptr },
        .key = if (text) |s| s.ptr else null,
        .checked = if (view) |v| checked(v, cmd) else null,
        .enabled = if (view) |v| available(v, cmd) else needsNoBrowser(cmd),
    }, cb, ctx);
}

/// The commands a window runs by itself, with no file browser in it.
pub fn needsNoBrowser(cmd: Command) bool {
    return switch (cmd) {
        .new_tab, .new_window, .close_window, .preferences => true,
        else => false,
    };
}

// ── what the longer ones do ──────────────────────────────────────

/// A tab showing a folder on a disk. A register's rows span hosts and
/// an archive's are members, so the verbs that take a path of this
/// folder would misread both.
fn isPlace(tab: ?*BTab) bool {
    const t = tab orelse return false;
    return !t.root.collection and t.root.archive.len == 0;
}

fn flip(toggle: *c.GtkToggleButton) void {
    c.gtk_toggle_button_set_active(toggle, @intFromBool(c.gtk_toggle_button_get_active(toggle) == 0));
}

/// Open the search row by flipping the toolbar's Search toggle (one
/// code path, one visible state). Already open, only its entry takes
/// the focus: closing here would shut a row the user was trying to
/// reach. Escape and the toolbar button are the way back.
fn openSearch(self: *BrowserView) void {
    if (c.gtk_toggle_button_get_active(self.search_toggle) == 0) {
        c.gtk_toggle_button_set_active(self.search_toggle, 1);
    } else {
        _ = c.gtk_widget_grab_focus(@ptrCast(@alignCast(self.search_entry)));
    }
}

/// `paneface.Slot.search`.
pub fn searchCb(ctx: *anyopaque) void {
    openSearch(@ptrCast(@alignCast(ctx)));
}

/// OPEN this pane's location entry and select it, the way every
/// browser and file manager does -- it does not toggle. Toggling meant
/// the second press in a dual-pane window closed an entry the user was
/// trying to reach, and left the other pane's entry standing open next
/// to it. Escape is the way back to the breadcrumb.
fn openLocation(self: *BrowserView) void {
    if (self.peerView()) |peer| _ = peer.foldLocationFace();
    self.showEntryFace();
}

fn goHome(self: *BrowserView, tab: *BTab) void {
    var buf: [paths.SPEC_BUF_LEN]u8 = undefined;
    const home = if (tab.hc.host != null)
        tab.hc.home_dir orelse "/"
    else if (c.getenv("HOME")) |h|
        std.mem.span(@as([*:0]const u8, @ptrCast(h)))
    else
        "/";
    self.navigateSpec(tab, paths.formatSpec(&buf, tab.hc.host, home));
}

/// The trash of the host the tab shows: a remote tab's is that
/// machine's, resolved by its daemon.
fn goTrash(self: *BrowserView, tab: *BTab) void {
    var buf: [paths.SPEC_BUF_LEN]u8 = undefined;
    self.navigateSpec(tab, tab.hc.trashSpec(&buf) orelse return);
}

fn trashAvailable(tab: ?*BTab) bool {
    const t = tab orelse return false;
    var buf: [paths.SPEC_BUF_LEN]u8 = undefined;
    return t.hc.trashSpec(&buf) != null;
}

fn goToShellDirectory(self: *BrowserView, tab: *BTab) void {
    const pane = self.pane orelse return;
    const cwd = pane.terminal.cwd orelse {
        self.setStatus("the terminal session has not reported a directory yet");
        return;
    };
    var buf: [4096]u8 = undefined;
    if (cwd.len >= buf.len) return;
    @memcpy(buf[0..cwd.len], cwd);
    const raw: ?[]const u8 = if (pane.terminal.remote) |remote| remote.host else null;
    self.navigate(tab, paths.browserHost(raw), buf[0..cwd.len]);
}

/// The one entry Rename names: the focused row, else a single selected
/// entry.
fn renameTarget(tab: *BTab) ?[]const u8 {
    if (colview.focusedItem(tab)) |p| {
        if (p.data.kind == .entry) return p.data.path;
    }
    return if (tab.selected.items.len == 1) tab.selected.items[0] else null;
}

/// Rename in place; over a multi-row selection, Batch Rename (as
/// Nautilus and Dolphin do).
fn renameSelection(self: *BrowserView, tab: *BTab) void {
    if (tab.selected.items.len > 1) return @import("prompts.zig").openBatchRename(self, tab);
    const path = renameTarget(tab) orelse return self.setStatus("nothing selected");
    var buf: [4096]u8 = undefined;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    self.startInlineRename(tab, buf[0..path.len]);
}

/// The properties of the selected entry, else of the folder shown.
fn showProperties(self: *BrowserView, tab: *BTab) void {
    const path = blk: {
        if (tab.selected.items.len == 0) return props.folderProperties(self, tab);
        if (colview.focusedItem(tab)) |p| {
            if (p.data.kind == .entry and tab.selected.contains(p.data.path)) break :blk p.data.path;
        }
        break :blk tab.selected.items[0];
    };
    var buf: [4096]u8 = undefined;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    const entry = nav.entryForPath(tab, buf[0..path.len]) orelse {
        self.setStatus("properties: entry is no longer in the listing");
        return;
    };
    props.showProperties(self, tab, buf[0..path.len], entry);
}

fn setMode(self: *BrowserView, tab: *BTab, mode: browser_model.ViewMode) void {
    if (tab.view_mode == mode) return;
    tab.view_mode = mode;
    self.setStatusFmt("view: {s}", .{@tagName(mode)});
    views.rememberFolder(self, tab);
    self.renderTab(tab);
}

fn analyzeUsage(tab: *BTab) void {
    var buf: [4096]u8 = undefined;
    const path = tab.root.path;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    diskusage.start(tab, buf[0..path.len]);
}

/// Another window on the folder shown, or on the home folder when the
/// tab shows no folder of its own.
fn openWindow(self: *BrowserView, tab: ?*BTab) void {
    const win = self.ownerWindow() orelse return;
    var buf: [paths.SPEC_BUF_LEN]u8 = undefined;
    const spec: ?[]const u8 = if (tab) |t|
        if (tabs.snapshotable(t)) paths.formatSpec(&buf, t.hc.host, t.root.path) else null
    else
        null;
    _ = win.openFilesWindow(if (spec) |s| &.{s} else &.{}, null) catch |err| logActionError("open_files_window", err);
}

/// Close `tab`. The pane goes with its last folder tab in the file
/// manager's own windows only: in a terminal window there is a shell
/// under the browser, which this must not end.
pub fn closeFolderTab(self: *BrowserView, tab: *BTab) void {
    if (self.tabs.items.len > 1) return self.closeTab(tab);
    if (Window.filesIdentity()) return self.closePaneDeferred();
    self.setStatus("this pane's only folder tab; Close Pane closes the file browser");
}

fn split(self: *BrowserView, orient: c_uint) void {
    const win = self.ownerWindow() orelse return;
    // The window splits its FOCUSED pane, and a click in a menu or on
    // a toolbar button focuses nothing by itself.
    self.focusListing();
    win.newBrowserSplit(orient) catch |err| logActionError("new_browser_split", err);
}

// ── tests ────────────────────────────────────────────────────────

const t_ = std.testing;

test "file command keys: every one parses and fits the table" {
    var named: usize = 0;
    for (0..cmds.COMMAND_COUNT) |i| named += cmds.accels(@enumFromInt(i)).len;
    try t_.expectEqual(named, keys().len);
    try t_.expect(named < MAX_KEYS);
    // Two spellings of one key would leave the second dead.
    for (keys(), 0..) |a, i| {
        for (keys()[0..i]) |b| try t_.expect(a.keyval != b.keyval or a.mods != b.mods);
    }
    try t_.expectEqual(@as(?Command, .new_tab), forKey(c.GDK_KEY_t, c.GDK_CONTROL_MASK));
    try t_.expectEqual(@as(?Command, .new_folder), forKey(c.GDK_KEY_n, c.GDK_CONTROL_MASK | c.GDK_SHIFT_MASK));
    try t_.expectEqual(@as(?Command, null), forKey(c.GDK_KEY_t, c.GDK_CONTROL_MASK | c.GDK_SHIFT_MASK));
}

test "file commands: what can act follows the folder, the selection and the pane" {
    const a = t_.allocator;
    var view = BrowserView{ .allocator = a, .widgets_dead = true };
    const can = struct {
        fn can(v: *BrowserView, tab: ?*BTab, list: []const Command, want: bool) !void {
            for (list) |cmd| {
                errdefer std.debug.print("{s}: expected {}\n", .{ @tagName(cmd), want });
                try t_.expectEqual(want, availableIn(v, tab, cmd));
            }
        }
    }.can;

    // No tab, no pane, nothing done yet: only what needs none of them.
    try can(&view, null, &.{ .new_tab, .new_window, .preferences, .transfer_center }, true);
    try can(&view, null, &.{ .new_folder, .reload, .search, .up, .cut, .undo, .redo, .reopen_tab, .jump }, false);
    try can(&view, null, &.{ .split_right, .split_down, .close_pane, .show_shell, .shell_directory }, false);

    var home = Dir{ .allocator = a, .path = @constCast("/home/me"), .view_id = 1 };
    var tab = BTab{
        .view = &view,
        .hc = undefined,
        .root = &home,
        .page = undefined,
        .listing_box = undefined,
        .colview = undefined,
        .tab_label = undefined,
    };
    defer tab.selected.deinit(a);
    try can(&view, &tab, &.{ .new_folder, .up, .reload, .properties, .disk_usage, .flat_view, .view_icons }, true);
    try can(&view, &tab, &.{ .cut, .copy, .trash, .delete, .mark, .open_preview, .back, .forward }, false);
    // A lone terminal window keeps its last folder tab: a shell is under it.
    try can(&view, &tab, &.{ .close_tab, .terminal_tab }, false);

    try t_.expect(tab.selected.add(a, "/home/me/notes.txt"));
    try can(&view, &tab, &.{ .cut, .copy, .trash, .delete, .mark, .open_preview }, true);
    // No second pane to send it to.
    try can(&view, &tab, &.{ .copy_to_peer, .move_to_peer }, false);

    // Search results are real files, but not a folder to flatten or measure.
    var hits = Dir{ .allocator = a, .path = @constCast("/home/me"), .view_id = 2, .flat = true };
    tab.root = &hits;
    try can(&view, &tab, &.{ .new_folder, .trash }, true);
    try can(&view, &tab, &.{ .flat_view, .disk_usage }, false);

    // An archive's members and a register's rows are not paths in a
    // folder: nothing that takes one may touch them.
    var archive = Dir{ .allocator = a, .path = @constCast("/home/me"), .view_id = 3, .archive = @constCast("/home/me/a.zip") };
    var register = Dir{ .allocator = a, .path = @constCast("/"), .view_id = 4, .collection = true };
    for ([_]*Dir{ &archive, &register }) |dir| {
        tab.root = dir;
        try can(&view, &tab, &.{ .new_folder, .cut, .copy, .paste, .trash, .delete, .rename, .properties, .terminal_here, .bookmark }, false);
    }
}
