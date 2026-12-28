//! The entry context menu: its popover construction, the declarative
//! .action buttons, and the handlers that dispatch a menu item into
//! the module that owns the behavior.

const std = @import("std");
const rawname = @import("../../util/rawname.zig");
const useractions = @import("../../filebrowser/useractions.zig");
const c = @import("../../c.zig").c;
const clipboard = @import("../clipboard.zig");

const classicmenu = @import("classicmenu.zig");

const Command = cmds.Command;
const cmds = @import("../../filebrowser/commands.zig");
const commands = @import("commands.zig");
const BTab = @import("types.zig").BTab;
const HostConn = @import("types.zig").HostConn;
const BrowserView = @import("view.zig").BrowserView;
const colview = @import("colview.zig");
const copyToClip = @import("ops.zig").copyToClip;
const countSelected = @import("nav.zig").countSelected;
const extract = @import("extract.zig");
const hostEq = @import("../../filebrowser/paths.zig").hostEq;
const isCastName = @import("../../filebrowser/paths.zig").isCastName;
const isViewerName = @import("../../filebrowser/paths.zig").isViewerName;
const isSketermMount = @import("../../filebrowser/paths.zig").isSketermMount;
const isTrashDir = @import("../../filebrowser/paths.zig").isTrashDir;
const isTrashPath = @import("../../filebrowser/paths.zig").isTrashPath;
const launchLocal = @import("open.zig").launchLocal;
const launchLocalWithApp = @import("open.zig").launchLocalWithApp;
const menuTargets = @import("ops.zig").menuTargets;
const onMenuBatchRename = @import("prompts.zig").onMenuBatchRename;
const onMenuDelete = @import("ops.zig").onMenuDelete;
const onMenuSecureDelete = @import("ops.zig").onMenuSecureDelete;
const onMenuEditorRename = @import("ops.zig").onMenuEditorRename;
const onMenuExportSel = @import("ops.zig").onMenuExportSel;
const onMenuProperties = @import("props.zig").onMenuProperties;
const onMenuRegisterAdd = @import("selection.zig").onMenuRegisterAdd;
const onMenuRegisterAddNamed = @import("selection.zig").onMenuRegisterAddNamed;
const onMenuRegisterRemove = @import("selection.zig").onMenuRegisterRemove;
const onMenuSyncHere = @import("compare.zig").onMenuSyncHere;
const onMenuTags = @import("prompts.zig").onMenuTags;
const onMenuTrash = @import("ops.zig").onMenuTrash;
const parseSpec = @import("../../filebrowser/paths.zig").parseSpec;
const setMountXattr = @import("ops.zig").setMountXattr;
const cast = @import("../../util/cast.zig");

/// Heap context for one open menu/dialog popover; owned by the
/// popover via g_object_set_data_full (freed when it dies).
pub const MenuCtx = struct {
    allocator: std.mem.Allocator,
    view: *BrowserView,
    tab: *BTab,
    /// Target entry (null = background click).
    path: ?[]u8,
    name: ?[]u8,
    is_dir: bool,
    /// `path` is a part of the address bar: the folder shown or one above it,
    /// which is no row of the listing.
    bar: bool = false,
    popover: *c.GtkWidget,
    /// Entry-dialog mode: what Enter commits.
    mode: enum { none, rename, mkdir, tags, newfile } = .none,
    entry: ?*c.GtkWidget = null,
    entry2: ?*c.GtkWidget = null,
    /// Batch Rename: the live preview line and the Apply button it
    /// arms only for a plan that can run.
    preview: ?*c.GtkWidget = null,
    apply: ?*c.GtkWidget = null,

    /// The folder that new entries and pasted ones go into.
    pub fn into(self: *const MenuCtx) []const u8 {
        return if (self.bar) self.path.? else self.tab.root.path;
    }

    pub fn free(user: ?*anyopaque) callconv(.c) void {
        const ctx = cast.userData(MenuCtx, user);
        if (ctx.path) |p| ctx.allocator.free(p);
        if (ctx.name) |n| ctx.allocator.free(n);
        ctx.allocator.destroy(ctx);
    }
};

/// What a menu is about: the whole selection when the clicked entry is in one
/// of several, else that entry alone.
const Kinds = struct { n: usize = 0, dirs: usize = 0, archives: usize = 0 };

fn kinds(ctx: *MenuCtx) Kinds {
    var one: [1][]u8 = undefined;
    const targets = menuTargets(ctx, &one);
    var out: Kinds = .{ .n = targets.len };
    for (targets) |path| {
        out.dirs += @intFromBool(if (targets.len == 1) ctx.is_dir else entryIsDir(ctx.tab, path));
        out.archives += @intFromBool(extract.isArchive(ctx.tab, path));
    }
    return out;
}

fn several(ctx: *const MenuCtx) bool {
    return ctx.tab.selected.actsOnAll(ctx.path orelse return false);
}

/// Do `one` for every entry the menu is about. The paths are copies, as the
/// selection they are from can change on the way.
fn each(ctx: *MenuCtx, one: *const fn (*BrowserView, *BTab, []const u8) void) void {
    const self = ctx.view;
    const tab = ctx.tab;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const paths = targetCopies(arena.allocator(), ctx) orelse return menuDone(ctx);
    menuDone(ctx);
    for (paths) |path| if (self.tabAlive(tab)) one(self, tab, path);
}

fn targetCopies(arena: std.mem.Allocator, ctx: *MenuCtx) ?[]const []const u8 {
    var only: [1][]u8 = undefined;
    const targets = menuTargets(ctx, &only);
    const out = arena.alloc([]const u8, targets.len) catch return null;
    for (targets, out) |path, *slot| slot.* = arena.dupe(u8, path) catch return null;
    return out;
}

/// One menu row. `ctx` is the caller's heap context (the entry menu
/// passes its MenuCtx, the tab menu its own); the popover owning it
/// is what frees it.
pub fn menuButton(box: *c.GtkWidget, label: [*:0]const u8, cb: anytype, ctx: *anyopaque, destructive: bool) void {
    const btn = c.gtk_button_new_with_label(label);
    c.gtk_button_set_has_frame(@ptrCast(btn), 0);
    c.gtk_widget_set_halign(c.gtk_button_get_child(@ptrCast(btn)), c.GTK_ALIGN_START);
    if (destructive) c.gtk_widget_add_css_class(btn, "destructive-action");
    _ = c.g_signal_connect_data(btn, "clicked", @ptrCast(cb), @ptrCast(ctx), null, c.G_CONNECT_DEFAULT);
    c.gtk_box_append(@ptrCast(box), btn);
}

pub fn onRightClick(gesture: *c.GtkGestureClick, n_press: c_int, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
    _ = n_press;
    const tab = cast.userData(BTab, user);
    const self = tab.view;

    // Right-click on the column header strip: the column picker,
    // like every file manager's header.
    if (colview.pickIsHeader(tab, x, y)) {
        _ = c.gtk_gesture_set_state(@ptrCast(gesture), c.GTK_EVENT_SEQUENCE_CLAIMED);
        @import("render.zig").showColumnPicker(tab, @ptrCast(@alignCast(tab.colview)), .{ .x = x, .y = y });
        return;
    }

    var path: ?[]u8 = null;
    var name: ?[]u8 = null;
    var is_dir = false;
    if (colview.pickItem(tab, x, y)) |p| {
        if (p.data.kind == .entry) {
            path = self.allocator.dupe(u8, p.data.path) catch null;
            name = self.allocator.dupe(u8, std.fs.path.basename(p.data.path)) catch null;
            is_dir = p.data.is_dir;
            keepOrSelect(gesture, tab, p.pos);
        }
    }
    self.showEntryMenu(tab, @ptrCast(@alignCast(tab.colview)), x, y, path, name, is_dir);
}

/// Right-click on the listing AREA while the rows are hidden (empty
/// folder, failed listing, no matches): the background menu, parented
/// to the always-visible content box -- the listbox is hidden then, so
/// its gesture never fires and a popover on it would not map. Without
/// this an empty directory had no context menu at all, so nothing
/// could be pasted into it.
pub fn onAreaRightClick(_: *c.GtkGestureClick, n_press: c_int, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
    _ = n_press;
    const tab = cast.userData(BTab, user);
    if (c.gtk_widget_get_visible(tab.empty_box) == 0) return;
    const parent = c.gtk_widget_get_parent(tab.empty_box) orelse return;
    tab.view.showEntryMenu(tab, parent, x, y, null, null, false);
}

/// Right-clicking INSIDE a multi-selection must KEEP it: the menu's
/// verbs (Copy, Move to Trash, Batch Rename, register marks) all act
/// on the whole selection, and collapsing it here made the menu
/// silently target one row instead of all of them.
///
/// The view's own click handling answers EVERY button, so simply not
/// selecting is not enough -- the sequence has to be CLAIMED (this
/// controller runs in the capture phase) before the view can act on
/// it. An unselected row is selected exclusively, since claiming
/// denies the view the chance to do it.
fn keepOrSelect(gesture: *c.GtkGestureClick, tab: *BTab, pos: c.guint) void {
    _ = c.gtk_gesture_set_state(@ptrCast(gesture), c.GTK_EVENT_SEQUENCE_CLAIMED);
    const model: *c.GtkSelectionModel = @ptrCast(@alignCast(tab.selmodel));
    if (c.gtk_selection_model_is_selected(model, pos) == 0) {
        // OUTSIDE the selection: the click retargets — select only
        // the clicked row.
        _ = c.gtk_selection_model_select_item(model, pos, 1);
    }
}

/// Build and pop the entry context menu. Takes ownership of
/// `path`/`name`; `parent` is the visible widget the click hit.
///
/// A classic menu: GtkPopoverMenu over a GMenuModel (classicmenu),
/// so the rows are compact and submenus open to the side on hover.
/// Long menus scroll inside the popover, which is what makes the old
/// too-tall-to-map failure impossible here.
pub fn showEntryMenu(
    self: *BrowserView,
    tab: *BTab,
    parent: *c.GtkWidget,
    x: f64,
    y: f64,
    path: ?[]u8,
    name: ?[]u8,
    is_dir: bool,
) void {
    popEntryMenu(self, tab, parent, x, y, path, name, is_dir, false);
}

/// The menu of `path`, the folder shown or one above it, for the address bar.
pub fn showBarMenu(self: *BrowserView, tab: *BTab, parent: *c.GtkWidget, x: f64, y: f64, path: []const u8) void {
    const owned = self.allocator.dupe(u8, path) catch return;
    popEntryMenu(self, tab, parent, x, y, owned, self.allocator.dupe(u8, std.fs.path.basename(path)) catch null, true, true);
}

fn popEntryMenu(
    self: *BrowserView,
    tab: *BTab,
    parent: *c.GtkWidget,
    x: f64,
    y: f64,
    path: ?[]u8,
    name: ?[]u8,
    is_dir: bool,
    bar: bool,
) void {
    // Picker mode: no entry context menu at all (its verbs are file
    // operations, terminal jumps, and open flows -- none apply).
    if (self.picker) |pk| if (pk.suppress_ops) {
        if (path) |p| self.allocator.free(p);
        if (name) |n| self.allocator.free(n);
        return;
    };
    const ctx = self.allocator.create(MenuCtx) catch {
        if (path) |p| self.allocator.free(p);
        if (name) |n| self.allocator.free(n);
        return;
    };
    ctx.* = .{
        .allocator = self.allocator,
        .view = self,
        .tab = tab,
        .path = path,
        .name = name,
        .is_dir = is_dir,
        .bar = bar,
        .popover = undefined, // set right after popup, before any item can fire
    };
    const root = self.newMenu() orelse {
        MenuCtx.free(@ptrCast(ctx));
        return;
    };
    const m = root.top();

    const is_local = tab.hc.host == null;
    if (!bar and tab.root.archive.len > 0) {
        // Archive members: extract-and-open is the only verb
        // (path ops would misparse member names).
        if (ctx.path != null and !is_dir and !several(ctx))
            m.item("Extract and Open", &onMenuExtractMember, ctx);
    } else if (!bar and tab.root.collection) {
        // Register rows: specs spanning hosts: navigation +
        // membership only (path verbs would misparse specs).
        if (ctx.path != null) {
            if (!several(ctx)) m.item("Open in New Browser Tab", &onMenuCollectionOpen, ctx);
            m.item("Unmark (remove from this register)", &onMenuRegisterRemove, ctx);
        }
    } else if (ctx.path != null) {
        // ── an entry's menu, Nemo's shape: open verbs, clipboard,
        // reshaping, create-new, the dangerous pair, and Properties
        // LAST (never Close Pane -- that is a background verb).
        // A row that is about one entry, or one kind, is left out for others.
        const what = kinds(ctx);
        const tools = toolsApply(ctx, is_dir, is_local, what);
        // Everything is in it: it can go nowhere, and has no other name.
        const top = std.mem.eql(u8, ctx.path.?, "/");
        const in_view = !bar or tab.shows(ctx.path.?);
        if (what.dirs == 0 or what.dirs == what.n) buildOpen(self, ctx, m, is_dir, is_local);
        const edit = m.section();
        if (!top) {
            commandLike(self, edit, .cut, &onMenuCut, ctx);
            commandLike(self, edit, .copy, &onMenuCopy, ctx);
        }
        // The clipboard is process-wide, so this offers Paste for a
        // copy made in ANY pane -- which is what made a remote folder
        // look like it had no Paste at all.
        if (!self.clipboard().isEmpty())
            buildPaste(self, tab, ctx, edit.submenuIcon("Paste", .{ .name = "edit-paste-symbolic" }))
        else if (in_view and @import("ops.zig").canPaste(self, tab))
            commandLike(self, edit, .paste, &onMenuPaste, ctx);
        const org = m.section();
        if (!top) commandLike(self, org, .rename, &onMenuRename, ctx);
        buildCopyTo(self, ctx, org.submenu("Copy To"));
        buildOrganize(tab, ctx, org.submenu("Organize"), what);
        // Compress is its own top-level submenu, like Dolphin's --
        // and a submenu inside Organize would be nested one popover
        // too deep to receive clicks (classicmenu's depth limit).
        if (!top and what.n == 1) buildCompress(self, ctx, org.submenuIcon("Compress", .{ .name = "package-x-generic" }));
        if (tools) buildTools(ctx, org.submenu("Tools"), is_dir, is_local, what);
        // Exactly two selected files diff host-side (Dolphin's
        // compare verb, without shelling out to kompare).
        if (tab.selected.items.len == 2 and !is_dir)
            org.item("Compare Files", &onMenuDiffFiles, ctx);
        const create = m.section();
        buildCreateNew(self, ctx, create.submenuIcon("Create New", .{ .name = "list-add-symbolic" }), true);
        const acts = m.section();
        self.appendActionItems(acts, ctx);
        const danger = m.section();
        if (!top) {
            commandLike(self, danger, .trash, &onMenuTrash, ctx);
            commandLike(self, danger, .delete, &onMenuDelete, ctx);
        }
        if (!is_dir) danger.item("Secure Delete…", &onMenuSecureDelete, ctx);
        const tail = m.section();
        if (self.undo_stack.items.len > 0) commandRow(self, tail, .undo);
        commandLike(self, tail, .properties, &onMenuProperties, ctx);
    } else {
        // ── the background menu, Nemo's order: create-new first,
        // Paste, the view toggles, terminal, then folder Properties
        // last. Close Pane lives here (and only here): a background
        // click is the pane, not a file.
        buildCreateNew(self, ctx, m, false);
        const paste = m.section();
        if (@import("ops.zig").canPaste(self, tab)) {
            commandLike(self, paste, .paste, &onMenuPaste, ctx);
            if (!self.clipboard().isEmpty()) buildPasteSpecial(self, tab, ctx, paste.submenu("Paste Special"));
        }
        const viewsec = m.section();
        commandRow(self, viewsec, .hidden_files);
        const term = m.section();
        commandRow(self, term, .disk_usage);
        if (@import("ops.zig").shellVerdict(self, tab) != .other_host) commandLike(self, term, .terminal_here, &onMenuTerminalHere, ctx);
        if (self.on_host_term != null) commandLike(self, term, .terminal_tab, &onMenuTermTab, ctx);
        const acts = m.section();
        self.appendActionItems(acts, ctx);
        const pane = m.section();
        if (self.undo_stack.items.len > 0) commandRow(self, pane, .undo);
        commandLike(self, pane, .close_pane, &onMenuClosePane, ctx);
        const tail = m.section();
        commandLike(self, tail, .properties, &onMenuFolderProperties, ctx);
        commandLike(self, tail, .preferences, &onMenuPrefs, ctx);
    }

    const popover = root.popupVia(parent, self.root_box, x, y);
    ctx.popover = popover;
    c.g_object_set_data_full(@ptrCast(popover), "sketerm-menu", @ptrCast(ctx), @ptrCast(&MenuCtx.free));
}

/// Heap context for one command row; owned by the menu root.
const CommandRowCtx = struct {
    allocator: std.mem.Allocator,
    view: *BrowserView,
    cmd: Command,
};

fn onCommandRow(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const row = cast.userData(CommandRowCtx, user);
    commands.run(row.view, row.cmd);
}

/// A row that runs `cmd` on this browser.
fn commandRow(self: *BrowserView, m: classicmenu.Menu, cmd: Command) void {
    const row = self.allocator.create(CommandRowCtx) catch return;
    row.* = .{ .allocator = self.allocator, .view = self, .cmd = cmd };
    m.root.own(cast.destroyCtx(CommandRowCtx), @ptrCast(row));
    commands.addRow(m, self.allocator, self.ownerWindow(), self, cmd, &onCommandRow, @ptrCast(row));
}

/// A context-menu row for what `cmd` does, applied to what was
/// clicked: the command's name, icon and key with the menu's own
/// handler. No key for a part of the address bar: it acts on the listing.
fn commandLike(self: *BrowserView, m: classicmenu.Menu, cmd: Command, cb: anytype, ctx: *MenuCtx) void {
    const key = if (ctx.bar) null else commands.keyLabel(self.allocator, self.ownerWindow(), cmd);
    defer if (key) |k| self.allocator.free(k);
    m.row(.{
        .label = cmds.label(cmd).ptr,
        .icon = .{ .name = cmds.icon(cmd).ptr },
        .key = if (key) |k| k.ptr else null,
    }, cb, ctx);
}

/// The toolbar hamburger's menu, Dolphin's shape: Create New on top,
/// the view toggles as check rows (plus the collapsed toolbar
/// cluster's toggles when the bar is narrow), a View Mode submenu
/// instead of a blind "cycle" row, then the tab/pane verbs.
///
/// A browser in a terminal window and the file picker have it; the
/// file manager's own windows have the menu bar, which holds every
/// command (menubar.zig).
pub fn showHamburgerMenu(self: *BrowserView, anchor: *c.GtkWidget) void {
    const tab = self.currentTab() orelse return;
    const ctx = self.allocator.create(MenuCtx) catch return;
    ctx.* = .{
        .allocator = self.allocator,
        .view = self,
        .tab = tab,
        .path = null,
        .name = null,
        .is_dir = false,
        .popover = undefined,
    };
    const root = self.newMenu() orelse {
        MenuCtx.free(@ptrCast(ctx));
        return;
    };
    const m = root.top();

    buildCreateNew(self, ctx, m, false);

    const toggles = m.section();
    if (self.bar_collapsed) {
        commandRow(self, toggles, .places_sidebar);
        commandRow(self, toggles, .info_panel);
    }
    commandRow(self, toggles, .hidden_files);

    const modes = m.section().submenu("View Mode");
    for ([_]Command{ .view_icons, .view_details, .view_compact, .view_columns }) |mode| commandRow(self, modes, mode);

    // Picker mode: no pane/tab/shell verbs -- the tab strip is
    // hidden and there is no pane, so every one of these rows would
    // be a dead end.
    const appmenu = @import("../appmenu.zig");
    const parent: ?*c.GtkWindow = if (self.ownerWindow()) |w| @ptrCast(@alignCast(w.app_window)) else null;
    if (self.picker == null) {
        commandRow(self, m.section(), .disk_usage);
        const panes = m.section();
        for ([_]Command{ .new_tab, .split_right, .split_down, .close_pane }) |cmd| commandRow(self, panes, cmd);
        const tail = m.section();
        for ([_]Command{ .shell_directory, .preferences }) |cmd| commandRow(self, tail, cmd);
        _ = appmenu.appendHelpFolded(tail, self.allocator, parent, .files);
    } else appmenu.appendHelp(m, self.allocator, parent, .files);

    const popover = root.popup(anchor, @floatFromInt(@divTrunc(c.gtk_widget_get_width(anchor), 2)), @floatFromInt(c.gtk_widget_get_height(anchor)));
    ctx.popover = popover;
    c.g_object_set_data_full(@ptrCast(popover), "sketerm-menu", @ptrCast(ctx), @ptrCast(&MenuCtx.free));
}

/// The primary open verb inline, the rest behind an "Open" side
/// submenu. Which one is primary depends on the entry: a directory
/// is opened, a file is handed to an application.
fn buildOpen(
    self: *BrowserView,
    ctx: *MenuCtx,
    m: classicmenu.Menu,
    is_dir: bool,
    is_local: bool,
) void {
    if (is_dir) {
        m.item("Open in New Browser Tab", &onMenuOpenTab, ctx);
    } else {
        buildOpenWith(self, ctx, m);
    }
    const has_more = (is_dir and !several(ctx) and (is_local or self.on_host_term != null)) or
        (!is_dir and !is_local and self.on_host_open != null);
    if (!has_more) return;
    const p = m.submenu("Open");
    if (is_dir) {
        if (is_local) commandLike(self, p, .terminal_here, &onMenuTerminalHere, ctx);
        if (self.on_host_term != null)
            commandLike(self, p, .terminal_tab, &onMenuTermTab, ctx);
    } else if (!is_local and self.on_host_open != null) {
        p.item("Open on Host (app forward)", &onMenuHostOpen, ctx);
    }
}

/// Per-item context for a direct "open with app X" row; owned by the
/// menu root, not the popover's MenuCtx.
const OpenAppCtx = struct {
    allocator: std.mem.Allocator,
    view: *BrowserView,
    tab: *BTab,
    /// The menu's, which outlives its rows.
    menu: *MenuCtx,
    /// null = default handler.
    appid: ?[]u8,
};

fn openAppCleanup(user: ?*anyopaque) callconv(.c) void {
    const a = cast.userData(OpenAppCtx, user);
    if (a.appid) |s| a.allocator.free(s);
    a.allocator.destroy(a);
}

fn onOpenAppActivated(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const actx = cast.userData(OpenAppCtx, user);
    const self = actx.view;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    for (targetCopies(arena.allocator(), actx.menu) orelse return) |path| {
        if (actx.tab.hc.host != null) {
            self.openRemoteFile(actx.tab, path, if (actx.appid) |id| id else null);
        } else if (actx.appid) |id| {
            launchLocalWithApp(id, path);
        } else {
            launchLocal(path);
        }
    }
}

fn addOpenAppItem(
    self: *BrowserView,
    ctx: *MenuCtx,
    m: classicmenu.Menu,
    label: []const u8,
    appid: ?[]const u8,
    app_icon: ?*c.GIcon,
) void {
    const actx = self.allocator.create(OpenAppCtx) catch return;
    actx.* = .{
        .allocator = self.allocator,
        .view = self,
        .tab = ctx.tab,
        .menu = ctx,
        .appid = if (appid) |id| (self.allocator.dupe(u8, id) catch null) else null,
    };
    m.root.own(&openAppCleanup, @ptrCast(actx));
    var ebuf: [320]u8 = undefined;
    const ltxt = classicmenu.escapeLabel(label, &ebuf);
    if (app_icon) |gi| {
        m.itemIcon(ltxt, .{ .gicon = gi }, &onOpenAppActivated, @ptrCast(actx));
    } else {
        m.item(ltxt, &onOpenAppActivated, @ptrCast(actx));
    }
}

/// Nemo-style open block for a file: "Open with <Default>" launches
/// directly, then an "Open With" hover submenu lists every candidate
/// plus "Other Application…" (the full chooser: every installed app,
/// a custom command, the always-use switch and host-side apps).
///
/// On a remote tab the candidates are still LOCAL applications — the
/// launch downloads a cache copy first (openRemoteFile), same as the
/// chooser dialog's local section.
fn buildOpenWith(self: *BrowserView, ctx: *MenuCtx, m: classicmenu.Menu) void {
    const path = ctx.path orelse return;
    // The Viewer takes images, video/audio and casts. A cast gets BOTH:
    // the Viewer for a navigable batch alongside the folder's other
    // resources, "Play in Sketerm" for a dedicated window.
    if (isViewerName(path))
        m.itemIcon("Open in Sketerm Viewer", .{ .name = "image-x-generic-symbolic" }, &onMenuViewer, ctx);
    const many = several(ctx);
    if (isCastName(path) and !many)
        m.itemIcon("Play in Sketerm", .{ .name = "media-playback-start-symbolic" }, &onMenuCastPlay, ctx);
    // A page renders in a web tab of this window; the picker embed has
    // no window to put one in.
    if (!many and !ctx.is_dir and self.ownerWindow() != null and @import("../../filebrowser/paths.zig").isWebName(path))
        m.itemIcon("Open in Sketerm Browser", .{ .name = "web-browser-symbolic" }, &onMenuWebBrowser, ctx);
    if (!ctx.is_dir) {
        // Three destinations, one more than the Viewer has: in the pane
        // you are looking at (which converts it, so the browser goes
        // away until you come back), in a NEW tab beside it (browser
        // stays put), or as the dedicated Sketerm Editor application
        // (own window, own taskbar entry). The first needs a pane and
        // the second a window, neither of which the picker embed has.
        if (self.pane != null and !many)
            m.itemIcon("Edit in Sketerm Editor", .{ .name = "document-edit-symbolic" }, &onMenuEditor, ctx);
        if (self.ownerWindow() != null)
            m.itemIcon("Edit in a new Editor Tab", .{ .name = "tab-new-symbolic" }, &onMenuEditorTab, ctx);
        m.itemIcon("Edit in a Sketerm Editor Window", .{ .name = "document-edit-symbolic" }, &onMenuEditorWindow, ctx);
    }
    var namez: [512:0]u8 = undefined;
    var ct: [*c]c.gchar = null;
    if (std.fmt.bufPrintSentinel(&namez, "{s}", .{std.fs.path.basename(path)}, 0)) |bz| {
        var uncertain: c.gboolean = 0;
        ct = c.g_content_type_guess(bz.ptr, null, 0, &uncertain);
    } else |_| {}
    defer if (ct != null) c.g_free(ct);

    if (ct != null) {
        if (c.g_app_info_get_default_for_type(ct, 0)) |info| {
            defer c.g_object_unref(@as(?*anyopaque, @ptrCast(info)));
            if (c.g_app_info_get_name(info)) |nm| {
                var lbl: [192]u8 = undefined;
                if (std.fmt.bufPrint(&lbl, "Open with {s}", .{std.mem.span(@as([*:0]const u8, @ptrCast(nm)))})) |ltxt| {
                    const id: ?[]const u8 = if (c.g_app_info_get_id(info)) |i|
                        std.mem.span(@as([*:0]const u8, @ptrCast(i)))
                    else
                        null;
                    // The icon is borrowed from the app info; the row
                    // resolves (or refs) it during the call.
                    addOpenAppItem(self, ctx, m, ltxt, id, c.g_app_info_get_icon(info));
                } else |_| {}
            }
        }
    }

    const apps = if (ct != null) c.g_app_info_get_all_for_type(ct) else null;
    if (many and apps == null) return;
    const ow = m.submenu("Open With");
    var count: usize = 0;
    if (apps != null) {
        var it = apps;
        while (it != null and count < 20) : (it = it.*.next) {
            const app: *c.GAppInfo = @ptrCast(@alignCast(it.*.data orelse continue));
            const id = c.g_app_info_get_id(app) orelse continue;
            const nm = c.g_app_info_get_name(app) orelse continue;
            addOpenAppItem(self, ctx, ow, std.mem.span(nm), std.mem.span(id), c.g_app_info_get_icon(app));
            count += 1;
        }
        c.g_list_free_full(apps, @ptrCast(&c.g_object_unref));
    }
    // The question is about one file.
    if (many) return;
    const tail = if (count > 0) ow.section() else ow;
    tail.item("Other Application…", &onMenuOpenWith, ctx);
}

fn buildPaste(self: *BrowserView, tab: *BTab, ctx: *MenuCtx, p: classicmenu.Menu) void {
    p.item("Paste Here", &onMenuPaste, ctx);
    buildPasteSpecial(self, tab, ctx, p);
}

/// The link/sync variants, shared by the entry menu's Paste submenu
/// and the background menu's Paste Special submenu (whose plain Paste
/// is a first-class item beside it, like Nemo's).
fn buildPasteSpecial(self: *BrowserView, tab: *BTab, ctx: *MenuCtx, p: classicmenu.Menu) void {
    p.item("Paste as Symbolic Link", &onMenuPasteSymlink, ctx);
    // A hard link is offered only where it can succeed: same host,
    // same filesystem. Everywhere else the verb is simply absent.
    if (self.hardlinkPossible(tab) and std.mem.eql(u8, ctx.into(), tab.root.path))
        p.item("Paste as Hard Link", &onMenuPasteHardlink, ctx);
    p.item("Sync Here (mirror copy, resumable)", &onMenuSyncHere, ctx);
    p.item("Compare / Sync with Copied…", &onMenuCompare, ctx);
}

/// Everywhere the selection can be sent: the other pane, the
/// collection, a named register, the shell.
fn buildCopyTo(self: *BrowserView, ctx: *MenuCtx, p: classicmenu.Menu) void {
    if (!std.mem.eql(u8, ctx.path.?, "/")) if (self.peerView()) |peer| {
        if (peer.currentTab()) |pt| {
            var pbuf: [4300]u8 = undefined;
            var lbuf: [4400]u8 = undefined;
            var ebuf: [4500]u8 = undefined;
            const dest = pt.spec(&pbuf);
            const rows = [_]struct { cmd: Command, cb: classicmenu.Handler }{
                .{ .cmd = .copy_to_peer, .cb = @ptrCast(&onMenuCopyToPeer) },
                .{ .cmd = .move_to_peer, .cb = @ptrCast(&onMenuMoveToPeer) },
            };
            for (rows) |row| {
                const text = std.fmt.bufPrint(&lbuf, "{s} ({s})", .{ cmds.label(row.cmd), dest }) catch continue;
                const key = if (ctx.bar) null else commands.keyLabel(self.allocator, null, row.cmd);
                defer if (key) |k| self.allocator.free(k);
                p.row(.{ .label = classicmenu.escapeLabel(text, &ebuf), .key = if (key) |k| k.ptr else null }, row.cb, ctx);
            }
        }
    };
    p.item("Copy Path", &onMenuCopyPath, ctx);
    p.item("Add to Collection", &onMenuRegisterAdd, ctx);
    // These two are about the selection.
    if (ctx.bar) return;
    p.item("Mark in Register...", &onMenuRegisterAddNamed, ctx);
    p.item("Export Selection to Shell ($SK_SEL)", &onMenuExportSel, ctx);
}

/// The verbs that reshape an entry in place: rename variants, tags,
/// bookmarks and the archive pair (compressing IS a reshape, and its
/// two extract verbs only exist for archives anyway).
fn buildOrganize(tab: *BTab, ctx: *MenuCtx, p: classicmenu.Menu, what: Kinds) void {
    if (!std.mem.eql(u8, ctx.path.?, "/")) p.item("Duplicate", &onMenuDuplicate, ctx);
    if (what.n == 1) p.item("Tags…", &onMenuTags, ctx);
    if (what.dirs == what.n) p.item("Add Bookmark", &onMenuBookmark, ctx);
    if (!ctx.bar and countSelected(tab) > 1) {
        p.item("Batch Rename Selected…", &onMenuBatchRename, ctx);
        p.item("Batch Rename in $EDITOR…", &onMenuEditorRename, ctx);
    }
    if (what.archives == 1 and what.n == 1) p.item("Browse Archive", &onMenuBrowseArchive, ctx);
    if (what.archives > 0) p.item("Extract Here", &onMenuExtractHere, ctx);
}

/// The formats bsdtar -caf can produce from the destination name.
const COMPRESS_FORMATS = [_][:0]const u8{ "zip", "tar.gz", "tar.xz", "tar.zst", "7z", "tar" };

/// Per-item context for one Compress format row.
const CompressCtx = struct {
    allocator: std.mem.Allocator,
    view: *BrowserView,
    tab: *BTab,
    path: []u8,
    ext: [:0]const u8,
};

fn compressCleanup(user: ?*anyopaque) callconv(.c) void {
    const cc = cast.userData(CompressCtx, user);
    cc.allocator.free(cc.path);
    cc.allocator.destroy(cc);
}

fn onCompressActivated(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const cc = cast.userData(CompressCtx, user);
    var out: [4096]u8 = undefined;
    const archive = std.fmt.bufPrint(&out, "{s}.{s}", .{ cc.path, cc.ext }) catch return;
    cc.view.startDaemonJob(cc.tab.hc, "archive_create", cc.path, archive, "create archive");
}

/// Dolphin's Compress submenu: one row per format, named after what
/// it will create. The daemon's bsdtar derives the format from the
/// destination extension.
fn buildCompress(self: *BrowserView, ctx: *MenuCtx, p: classicmenu.Menu) void {
    const path = ctx.path orelse return;
    const base = std.fs.path.basename(path);
    for (COMPRESS_FORMATS) |ext| {
        const cc = self.allocator.create(CompressCtx) catch return;
        cc.* = .{
            .allocator = self.allocator,
            .view = self,
            .tab = ctx.tab,
            .path = self.allocator.dupe(u8, path) catch {
                self.allocator.destroy(cc);
                return;
            },
            .ext = ext,
        };
        p.root.own(&compressCleanup, @ptrCast(cc));
        var lbl: [320]u8 = undefined;
        var lz: [400]u8 = undefined;
        const ltxt = std.fmt.bufPrint(&lbl, "Compress to \"{s}.{s}\"", .{ base, ext }) catch continue;
        p.item(classicmenu.escapeLabel(ltxt, &lz), &onCompressActivated, @ptrCast(cc));
    }
}

/// Does the Tools submenu have anything in it? Every one of its verbs
/// is conditional, so the row is only offered when at least one
/// applies.
fn toolsApply(ctx: *MenuCtx, is_dir: bool, is_local: bool, what: Kinds) bool {
    const p = ctx.path orelse return false;
    if (what.n > 1) return isTrashPath(p) or what.dirs == 0;
    if (is_dir) return true; // Calculate Size + Find Duplicates
    if (isTrashPath(p)) return true;
    return is_local and isSketermMount(p);
}

fn buildTools(ctx: *MenuCtx, p: classicmenu.Menu, is_dir: bool, is_local: bool, what: Kinds) void {
    if (is_dir and what.n == 1) {
        p.item("Analyze Disk Usage", &onMenuAnalyzeUsage, ctx);
        p.item("Calculate Size", &onMenuCalcSize, ctx);
        p.item("Find Duplicates Here", &onMenuFindDups, ctx);
    }
    if (isTrashPath(ctx.path.?) and !isTrashDir(ctx.path.?))
        p.item("Restore from Trash", &onMenuTrashRestoreItem, ctx);
    if (is_local and what.dirs == 0 and isSketermMount(ctx.path.?)) {
        p.item("Pin (keep hydrated)", &onMenuPin, ctx);
        p.item("Evict Cached Data", &onMenuEvict, ctx);
    }
    if (what.dirs == 0) {
        // TC-style split/combine; the parts land beside the file.
        if (isSplitPartName(ctx.path.?)) {
            // Any part leads to the others.
            p.item("Combine Parts", &onMenuCombine, ctx);
        } else {
            const sizes = p.section();
            sizes.item("Split into 10 MB Parts", &onMenuSplit10M, ctx);
            sizes.item("Split into 100 MB Parts", &onMenuSplit100M, ctx);
            sizes.item("Split into 1 GB Parts", &onMenuSplit1G, ctx);
        }
    }
}

/// "<name>.NNN" — a combine candidate.
fn isSplitPartName(path: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return false;
    const ext = path[dot + 1 ..];
    if (ext.len != 3) return false;
    _ = std.fmt.parseInt(u16, ext, 10) catch return false;
    return true;
}

fn startSplit(ctx: *MenuCtx, comptime size: []const u8) void {
    each(ctx, struct {
        fn one(self: *BrowserView, tab: *BTab, path: []const u8) void {
            var lbl: [160]u8 = undefined;
            const label = std.fmt.bufPrint(&lbl, "split {s}", .{std.fs.path.basename(path)}) catch "split";
            self.startDaemonJobKind(tab.hc, "split", path, "", size, label, .{});
            self.setStatusFmt("splitting {s} into {s} parts…", .{ std.fs.path.basename(path), size });
        }
    }.one);
}

pub fn onMenuSplit10M(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    startSplit(@ptrCast(@alignCast(user.?)), "10M");
}
pub fn onMenuSplit100M(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    startSplit(@ptrCast(@alignCast(user.?)), "100M");
}
pub fn onMenuSplit1G(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    startSplit(@ptrCast(@alignCast(user.?)), "1G");
}

pub fn onMenuCombine(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const self = ctx.view;
    const path = ctx.path orelse return menuDone(ctx);
    var lbl: [160]u8 = undefined;
    const label = std.fmt.bufPrint(&lbl, "combine {s}", .{std.fs.path.basename(path)}) catch "combine";
    self.startDaemonJob(ctx.tab.hc, "combine", path, "", label);
    self.setStatusFmt("combining parts of {s}…", .{std.fs.path.basename(path)});
    menuDone(ctx);
}

/// Dolphin's "Create New" block / Nemo's background head: New Folder
/// first, then the document templates. `in_submenu` = the entry
/// menu's grouped form, where `m` is already the "Create New" side
/// submenu and everything goes in FLAT (KNewFileMenu's shape) --
/// submenus must not nest: a popover three surfaces deep never
/// receives pointer input (see classicmenu's module doc).
fn buildCreateNew(self: *BrowserView, ctx: *MenuCtx, m: classicmenu.Menu, in_submenu: bool) void {
    const key = if (ctx.bar) null else commands.keyLabel(self.allocator, null, .new_folder);
    defer if (key) |k| self.allocator.free(k);
    m.row(.{
        .label = if (in_submenu) "New Folder…" else cmds.label(.new_folder).ptr,
        .icon = .{ .name = cmds.icon(.new_folder).ptr },
        .key = if (key) |k| k.ptr else null,
    }, &onMenuNewFolder, ctx);
    const docs = if (in_submenu)
        m.section()
    else
        m.submenuIcon(DOCUMENTS_LABEL, .{ .name = cmds.icon(.new_document).ptr });
    var sources: std.ArrayList([]u8) = .empty;
    defer freeSources(self.allocator, &sources);
    // The listing has not landed yet (a fresh connection): the async
    // popover fills itself in when it does. Once the host has answered
    // -- even "no templates" -- there is nothing to wait for.
    if (!templateSources(self, ctx.tab.hc, &sources) and std.mem.eql(u8, ctx.into(), ctx.tab.root.path))
        docs.item(FROM_TEMPLATE_LABEL, &onMenuNewFromTemplate, ctx);
    for (sources.items) |source| {
        const t = self.allocator.create(TemplateItemCtx) catch break;
        t.* = .{ .allocator = self.allocator, .menu = ctx, .source = self.allocator.dupe(u8, source) catch {
            self.allocator.destroy(t);
            break;
        } };
        docs.root.own(&templateItemCleanup, @ptrCast(t));
        addTemplateRow(docs, source, &onTemplateItemActivated, @ptrCast(t));
    }
    docs.section().itemIcon(EMPTY_DOCUMENT_LABEL, .{ .name = cmds.icon(.new_document).ptr }, &onMenuNewEmptyFile, ctx);
}

pub const DOCUMENTS_LABEL = "Create New Document";
pub const FROM_TEMPLATE_LABEL = "From Template…";
pub const EMPTY_DOCUMENT_LABEL = "Empty Document…";

/// Cap on the template rows the Create New Document submenu lists; a
/// Templates directory is a hand-curated place.
const MAX_INLINE_TEMPLATES = 64;

/// Heap context for one inline template row; owned by the menu root.
const TemplateItemCtx = struct {
    allocator: std.mem.Allocator,
    menu: *MenuCtx,
    source: []u8,
};

fn templateItemCleanup(user: ?*anyopaque) callconv(.c) void {
    const t = cast.userData(TemplateItemCtx, user);
    t.allocator.free(t.source);
    t.allocator.destroy(t);
}

fn onTemplateItemActivated(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const t = cast.userData(TemplateItemCtx, user);
    @import("templates.zig").instantiate(t.menu.view, t.menu.tab, t.menu.into(), t.source);
}

pub fn freeSources(allocator: std.mem.Allocator, sources: *std.ArrayList([]u8)) void {
    for (sources.items) |s| allocator.free(s);
    sources.deinit(allocator);
}

/// The files in the host's Templates directory, as full paths on that
/// host: each is one row of a Create New Document menu. The names come
/// from the daemon's listing cached on the connection (templates.zig),
/// for the local host as for a remote one; the menu also kicks a
/// refresh so the NEXT open sees an edited folder. The only time the
/// GUI reads the directory itself is the fallback for a daemon too old
/// to report a Templates directory at all.
/// @return false while the host has not answered yet, so there may be
///         more than `out` holds. The caller frees with `freeSources`.
pub fn templateSources(self: *BrowserView, hc: *HostConn, out: *std.ArrayList([]u8)) bool {
    if (hc.templates_cache.warm) {
        @import("templates.zig").refreshCache(self, hc);
        const dir = hc.templates_dir orelse return true;
        for (hc.templates_cache.names.items) |name| appendSource(self.allocator, out, dir, name);
        return true;
    }
    if (!hc.dirs_known or hc.templates_dir != null) return false;
    if (hc.host == null) appendLocalTemplates(self.allocator, out);
    return true;
}

fn appendSource(allocator: std.mem.Allocator, out: *std.ArrayList([]u8), dir: []const u8, name: []const u8) void {
    const source = std.fmt.allocPrint(allocator, "{s}/{s}", .{ if (dir.len == 1) "" else dir, name }) catch return;
    out.append(allocator, source) catch allocator.free(source);
}

/// One template row: the name without its extension, the type's icon,
/// the way Nemo presents templates.
pub fn addTemplateRow(docs: classicmenu.Menu, source: []const u8, cb: classicmenu.Handler, ctx: ?*anyopaque) void {
    const name = std.fs.path.basename(source);
    const stem = if (std.mem.lastIndexOfScalar(u8, name, '.')) |i| name[0..i] else name;
    var lz: [300]u8 = undefined;
    const label = classicmenu.escapeLabel(stem, &lz);
    var nz: [256:0]u8 = undefined;
    const n = @min(name.len, nz.len - 1);
    @memcpy(nz[0..n], name[0..n]);
    nz[n] = 0;
    var uncertain: c.gboolean = 0;
    const ctype = c.g_content_type_guess(&nz, null, 0, &uncertain);
    if (ctype != null) {
        defer c.g_free(ctype);
        if (c.g_content_type_get_icon(ctype)) |gicon| {
            defer c.g_object_unref(gicon);
            docs.itemIcon(label, .{ .gicon = @ptrCast(gicon) }, cb, ctx);
            return;
        }
    }
    docs.item(label, cb, ctx);
}

/// A daemon that predates the `templates` answer cannot list the
/// directory for us; the LOCAL host's is read here instead, so an old
/// daemon costs no feature. Remote tabs on such a daemon get nothing.
fn appendLocalTemplates(allocator: std.mem.Allocator, out: *std.ArrayList([]u8)) void {
    var dbuf: [4096]u8 = undefined;
    const dir = localTemplatesDir(&dbuf) orelse return;
    var dz: [4096:0]u8 = undefined;
    const dzs = std.fmt.bufPrintSentinel(&dz, "{s}", .{dir}, 0) catch return;
    const d = c.opendir(dzs.ptr) orelse return;
    defer _ = c.closedir(d);
    while (c.readdir(d)) |de| {
        if (out.items.len >= MAX_INLINE_TEMPLATES) break;
        const fname = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
        if (fname.len == 0 or fname[0] == '.') continue;
        appendSource(allocator, out, dir, fname);
    }
    // readdir order is arbitrary; sorted, the menu is stable across opens.
    std.mem.sort([]u8, out.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.ascii.lessThanIgnoreCase(a, b);
        }
    }.lt);
}

/// The local freedesktop Templates directory (XDG special dir with
/// Nemo's $HOME/Templates fallback); null when it does not exist.
fn localTemplatesDir(buf: []u8) ?[]const u8 {
    var candidate: ?[]const u8 = null;
    if (c.g_get_user_special_dir(c.G_USER_DIRECTORY_TEMPLATES)) |p| {
        const s = std.mem.span(@as([*:0]const u8, @ptrCast(p)));
        // GLib answers $HOME for an unconfigured special dir; that is
        // not a templates directory.
        const home = if (c.getenv("HOME")) |h| std.mem.span(@as([*:0]const u8, @ptrCast(h))) else "";
        if (!std.mem.eql(u8, s, home)) candidate = s;
    }
    if (candidate == null) {
        const homep = c.getenv("HOME") orelse return null;
        const home = std.mem.span(@as([*:0]const u8, @ptrCast(homep)));
        candidate = std.fmt.bufPrint(buf[2048..], "{s}/Templates", .{home}) catch return null;
    }
    const dir = candidate.?;
    var z: [2048:0]u8 = undefined;
    const zs = std.fmt.bufPrintSentinel(&z, "{s}", .{dir}, 0) catch return null;
    if (c.access(zs.ptr, c.F_OK) != 0) return null;
    const n = @min(dir.len, buf.len - 1);
    @memcpy(buf[0..n], dir[0..n]);
    return buf[0..n];
}

pub fn onPopoverClosed(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    if (user) |u| {
        const pop: *c.GtkWidget = @ptrCast(@alignCast(u));
        if (c.gtk_widget_get_parent(pop) != null) c.gtk_widget_unparent(pop);
    }
}

/// Take `popover` off its parent, which it has already, when it closes or the
/// parent goes: GTK would leave it on there, and it is never freed then.
pub fn connectPopoverAutoUnparent(popover: *c.GtkWidget) void {
    _ = c.g_signal_connect_data(popover, "closed", @ptrCast(&onPopoverClosed), @ptrCast(popover), null, c.G_CONNECT_DEFAULT);
    if (c.gtk_widget_get_parent(popover)) |parent|
        _ = c.g_signal_connect_object(parent, "destroy", @ptrCast(&onPopoverClosed), popover, c.G_CONNECT_DEFAULT);
}

/// Point `popover` at the whole of `anchor`, parent it there and unparent it again on close; the caller still pops it up.
/// Without an explicit rect a popover with a wide child never maps.
pub fn prepareAnchoredPopover(popover: *c.GtkWidget, anchor: *c.GtkWidget) void {
    var bounds: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(anchor, anchor, &bounds) != 0) {
        const rect = c.GdkRectangle{
            .x = @intFromFloat(bounds.origin.x),
            .y = @intFromFloat(bounds.origin.y),
            .width = @intFromFloat(bounds.size.width),
            .height = @intFromFloat(bounds.size.height),
        };
        c.gtk_popover_set_pointing_to(@ptrCast(popover), &rect);
    }
    c.gtk_widget_set_parent(popover, anchor);
    connectPopoverAutoUnparent(popover);
}

pub fn menuDone(ctx: *MenuCtx) void {
    c.gtk_popover_popdown(@ptrCast(ctx.popover));
}

/// Un-split from the background menu. The pane binding table owns
/// what closing a pane IS, so this forwards the action; it is
/// deferred because the close destroys the widget tree this popover
/// (and this handler) live in.
pub fn onMenuClosePane(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const view = ctx.view;
    menuDone(ctx);
    view.closePaneDeferred();
}

/// Change the pane's shell to `path` and show it -- when that shell is
/// on the tab's host and at a prompt. Otherwise a fresh terminal opens
/// on the tab's host, in the folder (a local shell cannot cd into a
/// remote path).
pub fn openTerminalAt(self: *BrowserView, tab: *BTab, path: []const u8) void {
    const ops = @import("ops.zig");
    if (ops.shellVerdict(self, tab) == .other_host and openTerminalTabAt(self, tab, path)) return;
    const line = @import("../../filebrowser/shellverb.zig").cdLine(self.allocator, .of(ops.program(self)), path) catch
        return self.setStatus("the name of this folder cannot be typed into a shell");
    defer self.allocator.free(line);
    _ = ops.typeIntoShell(self, tab, line);
}

/// A terminal tab in `path`, on the tab's host.
/// @return false when this browser has no window to open one in.
pub fn openTerminalTabAt(self: *BrowserView, tab: *BTab, path: []const u8) bool {
    const cb = self.on_host_term orelse return false;
    const hctx = self.hooks_ctx orelse return false;
    cb(hctx, tab.hc.host orelse "", path);
    return true;
}

pub fn onMenuTerminalHere(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    // Entry menus target the clicked directory; the background menu
    // (no path) targets the folder being shown.
    openTerminalAt(ctx.view, ctx.tab, ctx.path orelse ctx.tab.root.path);
    menuDone(ctx);
}

pub fn onMenuOpenTab(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    each(cast.userData(MenuCtx, user), struct {
        fn one(self: *BrowserView, tab: *BTab, path: []const u8) void {
            _ = self.newTab(tab.hc.host, path);
        }
    }.one);
}

pub fn onMenuCopy(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    copyToClip(@ptrCast(@alignCast(user.?)), false);
}

pub fn onMenuCut(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    copyToClip(@ptrCast(@alignCast(user.?)), true);
}

pub fn onMenuCopyToPeer(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const self = ctx.view;
    const path = if (ctx.path) |p| self.allocator.dupe(u8, p) catch null else null;
    defer if (path) |p| self.allocator.free(p);
    menuDone(ctx);
    self.sendToPeer(false, path);
}

pub fn onMenuMoveToPeer(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const self = ctx.view;
    const path = if (ctx.path) |p| self.allocator.dupe(u8, p) catch null else null;
    defer if (path) |p| self.allocator.free(p);
    menuDone(ctx);
    self.sendToPeer(true, path);
}

pub fn onMenuCopyPath(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    defer menuDone(ctx);
    var one: [1][]u8 = undefined;
    const text = std.mem.join(ctx.allocator, "\n", menuTargets(ctx, &one)) catch return;
    defer ctx.allocator.free(text);
    if (text.len > 0) clipboard.copyText(ctx.allocator, @ptrCast(@alignCast(ctx.tab.colview)), text);
}

pub fn onMenuPaste(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    @import("ops.zig").pasteInto(ctx.view, ctx.tab, ctx.into());
    menuDone(ctx);
}

pub fn onMenuTermTab(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    _ = openTerminalTabAt(ctx.view, ctx.tab, ctx.path orelse ctx.tab.root.path);
    menuDone(ctx);
}

pub fn onMenuHostOpen(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    each(cast.userData(MenuCtx, user), struct {
        fn one(self: *BrowserView, tab: *BTab, path: []const u8) void {
            const cb = self.on_host_open orelse return;
            cb(self.hooks_ctx orelse return, tab.hc.host orelse "", path);
            self.setStatus("opening on host (app window forwards here)…");
        }
    }.one);
}

pub fn onMenuOpenWith(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const mctx = cast.userData(MenuCtx, user);
    const self = mctx.view;
    const orig = mctx.path orelse return menuDone(mctx);
    const tab = mctx.tab;
    // Copy the path out and close the menu popover FIRST — its
    // popdown must not race the chooser dialog's grab.
    var pbuf: [4096]u8 = undefined;
    if (orig.len >= pbuf.len) return menuDone(mctx);
    @memcpy(pbuf[0..orig.len], orig);
    const path = pbuf[0..orig.len];
    menuDone(mctx);
    self.openWithDialog(tab, path);
}

/// Open the clicked file in this pane's editor face (created on
/// demand). Host-qualified, so remote files edit over the daemon.
pub fn onMenuEditor(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const self = ctx.view;
    const path = ctx.path orelse return menuDone(ctx);
    const tab = ctx.tab;
    // Format the spec BEFORE menuDone frees the ctx storage.
    var spec_buf: [4300]u8 = undefined;
    const spec = @import("../../filebrowser/paths.zig").formatSpec(&spec_buf, tab.hc.host, path);
    var copy_buf: [4300]u8 = undefined;
    if (spec.len > copy_buf.len) return menuDone(ctx);
    @memcpy(copy_buf[0..spec.len], spec);
    const copied = copy_buf[0..spec.len];
    menuDone(ctx);
    const pane = self.pane orelse return;
    const win = self.ownerWindow() orelse return;
    win.openEditorOn(pane, copied) catch return;
}

/// Open the clicked file in a NEW editor tab of this window, leaving
/// the browser tab it was clicked in exactly as it was. Same
/// host-qualified spec as onMenuEditor.
pub fn onMenuEditorTab(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    each(cast.userData(MenuCtx, user), struct {
        fn one(self: *BrowserView, tab: *BTab, path: []const u8) void {
            var spec_buf: [4300]u8 = undefined;
            const win = self.ownerWindow() orelse return;
            win.newEditorTabAt(@import("../../filebrowser/paths.zig").formatSpec(&spec_buf, tab.hc.host, path)) catch {};
        }
    }.one);
}

/// "Edit in a Sketerm Editor Window": the dedicated editor identity,
/// spawned as its own process the way the Viewer item does — a separate
/// GApplication is what gives it its own window list, icon and app id.
pub fn onMenuEditorWindow(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    each(cast.userData(MenuCtx, user), struct {
        fn one(self: *BrowserView, tab: *BTab, path: []const u8) void {
            var spec_buf: [4300]u8 = undefined;
            const spec = @import("../../filebrowser/paths.zig").formatSpec(&spec_buf, tab.hc.host, path);
            if (!@import("../siblingapp.zig").openInEditor(spec, null, .{})) self.setStatus("could not launch Sketerm Editor");
        }
    }.one);
}

/// "Open in Sketerm Browser": a web tab of this window on the file.
/// A remote file is served by a browser helper placed ON its host
/// (the `on:<host>` route), so the page and every asset it references
/// load from that host's disk over the daemon's own transport: no
/// mount, no download copy, relative links intact.
pub fn onMenuWebBrowser(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const self = ctx.view;
    const path = ctx.path orelse return menuDone(ctx);
    const tab = ctx.tab;
    // Copy everything out BEFORE menuDone frees the ctx storage.
    var path_buf: [4096]u8 = undefined;
    if (path.len >= path_buf.len) return menuDone(ctx);
    @memcpy(path_buf[0..path.len], path);
    const copied = path_buf[0..path.len];
    var host_buf: [512]u8 = undefined;
    const host: ?[]const u8 = if (@import("../../filebrowser/paths.zig").browserHost(tab.hc.host)) |h| blk: {
        if (h.len > host_buf.len) return menuDone(ctx);
        @memcpy(host_buf[0..h.len], h);
        break :blk host_buf[0..h.len];
    } else null;
    menuDone(ctx);
    const win = self.ownerWindow() orelse return;
    const webface = @import("../webface.zig");
    const before = win.panes.items.len;
    win.newWebTabAt(null) catch |err| {
        self.setStatusFmt("could not open a web tab: {s}", .{@errorName(err)});
        return;
    };
    if (win.panes.items.len <= before) return;
    const pane = win.panes.items[win.panes.items.len - 1];
    const face = webface.WebFace.fromPane(pane) orelse return;
    // Route first: the page must load on the instance that can see it.
    if (host) |h| face.setRoute(.{ .kind = .remote_browser, .host = h }) catch |err| {
        self.setStatus(switch (err) {
            error.RouteUnavailable => "no browser could be started on that host",
            error.InvalidRoute => "that host cannot place a browser",
            error.AttachedView => "the new tab cannot be routed",
        });
        return;
    };
    const uri = @import("open.zig").filenameUri(copied) orelse return;
    defer c.g_free(uri);
    face.navigate(std.mem.span(@as([*:0]const u8, @ptrCast(uri))));
}

pub fn onMenuViewer(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const self = ctx.view;
    const path = ctx.path orelse return menuDone(ctx);
    var path_buf: [4096]u8 = undefined;
    if (path.len >= path_buf.len) return menuDone(ctx);
    @memcpy(path_buf[0..path.len], path);
    const copied = path_buf[0..path.len];
    const tab = ctx.tab;
    menuDone(ctx);
    self.launchViewer(tab, copied);
}

/// "Play in Sketerm": a `.cast` recording opens in a playback window
/// of the terminal identity, spawned as its own process.
pub fn onMenuCastPlay(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const self = ctx.view;
    const path = ctx.path orelse return menuDone(ctx);
    // Format the spec BEFORE menuDone frees the ctx storage.
    var spec_buf: [4300]u8 = undefined;
    const spec = @import("../../filebrowser/paths.zig").formatSpec(&spec_buf, ctx.tab.hc.host, path);
    var copy_buf: [4300]u8 = undefined;
    if (spec.len > copy_buf.len) return menuDone(ctx);
    @memcpy(copy_buf[0..spec.len], spec);
    const copied = copy_buf[0..spec.len];
    menuDone(ctx);
    self.launchCastPlayer(copied);
}

pub fn onMenuCollectionOpen(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const self = ctx.view;
    const spec = ctx.path orelse return menuDone(ctx);
    const loc = parseSpec(spec);
    if (loc.path.len > 0) {
        // Open the entry itself (dir) or its parent (file).
        const dirp = if (ctx.is_dir) loc.path else (std.fs.path.dirname(loc.path) orelse loc.path);
        _ = self.newTab(loc.host, dirp);
    }
    menuDone(ctx);
}

pub fn onMenuCompare(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const self = ctx.view;
    const tab = ctx.tab;
    const target = if (ctx.is_dir and ctx.path != null) ctx.path.? else tab.root.path;
    var tbuf: [4096]u8 = undefined;
    if (target.len >= tbuf.len) return menuDone(ctx);
    @memcpy(tbuf[0..target.len], target);
    const tcopy = tbuf[0..target.len];
    menuDone(ctx);
    self.startCompare(tab, tcopy);
}

pub fn onMenuBookmark(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    each(cast.userData(MenuCtx, user), struct {
        fn one(self: *BrowserView, tab: *BTab, path: []const u8) void {
            var spec_buf: [4400]u8 = undefined;
            const spec = if (tab.hc.host) |h|
                std.fmt.bufPrint(&spec_buf, "{s}:{s}", .{ h, path }) catch return
            else
                path;
            self.addBookmark(spec);
        }
    }.one);
}

pub fn onMenuPin(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    each(cast.userData(MenuCtx, user), struct {
        fn one(self: *BrowserView, _: *BTab, path: []const u8) void {
            setMountXattr(self, path, "user.sketerm.pin", "pinned — hydrating in the background");
        }
    }.one);
}

pub fn onMenuEvict(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    each(cast.userData(MenuCtx, user), struct {
        fn one(self: *BrowserView, _: *BTab, path: []const u8) void {
            setMountXattr(self, path, "user.sketerm.evict", "cached data evicted");
        }
    }.one);
}

pub fn onMenuTrashRestoreItem(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    var one: [1][]u8 = undefined;
    ctx.view.startTrashRestore(ctx.tab.hc, menuTargets(ctx, &one));
    menuDone(ctx);
}

pub fn onMenuCalcSize(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const path = ctx.path orelse return menuDone(ctx);
    ctx.view.startDaemonJobKind(ctx.tab.hc, "find", path, "", "*", "calculate size", .{ .kind = .calc_size });
    menuDone(ctx);
}

pub fn onMenuAnalyzeUsage(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const tab = ctx.tab;
    const path = ctx.path orelse tab.root.path;
    var buf: [4096]u8 = undefined;
    if (path.len >= buf.len) return menuDone(ctx);
    @memcpy(buf[0..path.len], path);
    const copy = buf[0..path.len];
    menuDone(ctx);
    @import("diskusage.zig").start(tab, copy);
}

pub fn onMenuFindDups(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const self = ctx.view;
    const path = ctx.path orelse return menuDone(ctx);
    const tab = ctx.tab;
    var pbuf: [4096]u8 = undefined;
    if (path.len >= pbuf.len) return menuDone(ctx);
    @memcpy(pbuf[0..path.len], path);
    const pcopy = pbuf[0..path.len];
    menuDone(ctx);
    self.startDupScan(tab, pcopy);
}

pub fn onMenuNewFolder(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    ctx.view.entryDialog(ctx.tab, .mkdir, if (ctx.bar) ctx.path else null);
    menuDone(ctx);
}

pub fn onMenuNewFromTemplate(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const self = ctx.view;
    const tab = ctx.tab;
    // A popover opened from inside a menu must be built AFTER the menu
    // is popped down, or the new grab races the old one.
    menuDone(ctx);
    self.showTemplateMenu(tab);
}

pub fn onMenuDuplicate(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    var one: [1][]u8 = undefined;
    // One batch: all that were made are selected at the end.
    const batch = @import("ops.zig").newBatchId();
    for (menuTargets(ctx, &one)) |path| _ = ctx.view.duplicateEntry(ctx.tab, path, batch);
    menuDone(ctx);
}

pub fn onMenuPasteSymlink(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    pasteAsLink(@ptrCast(@alignCast(user.?)), false);
}

pub fn onMenuPasteHardlink(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    pasteAsLink(@ptrCast(@alignCast(user.?)), true);
}

/// Paste-as-link for every copied path. The clipboard's own storage
/// outlives the menu, so the paths are read directly from it.
fn pasteAsLink(ctx: *MenuCtx, hard: bool) void {
    const self = ctx.view;
    const tab = ctx.tab;
    defer menuDone(ctx);
    const board = self.clipboard();
    if (!hostEq(board.hostOpt(), tab.hc.host)) {
        self.setStatus("a link can only point at a path on the same host");
        return;
    }
    for (board.items()) |src| self.linkHere(tab, ctx.into(), src, hard);
}

pub fn onMenuDiffFiles(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const self = ctx.view;
    const tab = ctx.tab;
    if (tab.selected.items.len != 2) return;
    // Stack copies: compareSelected can re-render, which reorders
    // the selection storage under us.
    var a_buf: [4096]u8 = undefined;
    var b_buf: [4096]u8 = undefined;
    const a = tab.selected.items[0];
    const b = tab.selected.items[1];
    if (a.len > a_buf.len or b.len > b_buf.len) return;
    @memcpy(a_buf[0..a.len], a);
    @memcpy(b_buf[0..b.len], b);
    self.compareSelected(a_buf[0..a.len], b_buf[0..b.len]);
}

pub fn onMenuRename(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const self = ctx.view;
    const tab = ctx.tab;
    const orig = ctx.path orelse return menuDone(ctx);
    // As F2 does.
    if (several(ctx)) return onMenuBatchRename(undefined, user);
    // Close the menu FIRST: its popdown moves focus, and a focus
    // change after the editor grabbed focus would instantly cancel
    // the inline edit.
    var pbuf: [4096]u8 = undefined;
    if (orig.len >= pbuf.len) return menuDone(ctx);
    @memcpy(pbuf[0..orig.len], orig);
    const path = pbuf[0..orig.len];
    menuDone(ctx);
    self.startInlineRename(tab, path);
}

pub fn onMenuBrowseArchive(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const self = ctx.view;
    const tab = ctx.tab;
    const path = ctx.path orelse return menuDone(ctx);
    var pbuf: [4096]u8 = undefined;
    if (path.len >= pbuf.len) return menuDone(ctx);
    @memcpy(pbuf[0..path.len], path);
    const pcopy = pbuf[0..path.len];
    menuDone(ctx);
    self.startArchiveBrowse(tab, pcopy);
}

pub fn onMenuExtractMember(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const self = ctx.view;
    const tab = ctx.tab;
    const member = ctx.path orelse return menuDone(ctx);
    var mbuf: [4096]u8 = undefined;
    if (member.len >= mbuf.len) return menuDone(ctx);
    @memcpy(mbuf[0..member.len], member);
    const mcopy = mbuf[0..member.len];
    menuDone(ctx);
    self.extractAndOpenMember(tab, mcopy);
}

pub fn onMenuExtractHere(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    var one: [1][]u8 = undefined;
    extract.extractHere(ctx.view, ctx.tab, menuTargets(ctx, &one));
    menuDone(ctx);
}

/// Create an empty file here (Nemo's Empty Document): the name is
/// asked via the entry dialog, the daemon `create` op does an
/// O_EXCL create so an existing file can never be clobbered.
pub fn onMenuNewEmptyFile(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    ctx.view.entryDialog(ctx.tab, .newfile, if (ctx.bar) ctx.path else null);
    menuDone(ctx);
}

/// Open the application preferences (same dialog as terminal mode).
pub fn onMenuPrefs(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const view = ctx.view;
    menuDone(ctx);
    if (view.ownerWindow()) |win| win.openPrefs();
}

/// Properties of the folder the background click landed in.
pub fn onMenuFolderProperties(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const view = ctx.view;
    const tab = ctx.tab;
    menuDone(ctx);
    @import("props.zig").folderProperties(view, tab);
}

/// Heap context for one action button; freed with the button.
pub const ActionCtx = struct {
    allocator: std.mem.Allocator,
    view: *BrowserView,
    host: ?[]u8,
    cmdline: []u8,
    runs_on_host: bool,

    fn free(user: ?*anyopaque, closure: ?*anyopaque) callconv(.c) void {
        _ = closure;
        const a = cast.userData(ActionCtx, user);
        if (a.host) |h| a.allocator.free(h);
        a.allocator.free(a.cmdline);
        a.allocator.destroy(a);
    }
};

/// User actions from $XDG_CONFIG_HOME/sketerm/actions/*.action (our
/// own configuration, like config.conf -- not a browsed disk). The
/// format, its conditions (Kind / Selection / Match / Ext / Hosts)
/// and its tokens (%f %F %n %d %h) live in
/// `filebrowser/useractions.zig`. A right-click inside a multi-row
/// selection targets the whole selection (the same rule as copy and
/// trash); RunsOnHost actions run as app sessions on the file's host.
pub fn appendActionItems(self: *BrowserView, m: classicmenu.Menu, ctx: *MenuCtx) void {
    var dirbuf: [4096:0]u8 = undefined;
    const cfg = c.g_get_user_config_dir();
    const adir = std.fmt.bufPrintSentinel(&dirbuf, "{s}/sketerm/actions", .{cfg}, 0) catch return;
    const d = c.opendir(adir.ptr) orelse return;
    defer _ = c.closedir(d);
    const remote = ctx.tab.hc.host != null;
    const targets = actionTargets(self, ctx) orelse return;
    defer self.allocator.free(targets);

    while (c.readdir(d)) |de| {
        const fname = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
        if (!std.mem.endsWith(u8, fname, ".action")) continue;
        var fbuf: [4200:0]u8 = undefined;
        const fpath = std.fmt.bufPrintSentinel(&fbuf, "{s}/{s}", .{ adir, fname }, 0) catch continue;
        const f = c.fopen(fpath.ptr, "rb") orelse continue;
        var content: [4096]u8 = undefined;
        const n = c.fread(&content, 1, content.len, f);
        _ = c.fclose(f);
        const action = useractions.parse(content[0..n]) orelse continue;
        if (!useractions.applies(action, targets, remote)) continue;
        const cmdline = useractions.expand(self.allocator, action.exec, targets, ctx.tab.hc.host orelse "") catch return;

        const actx = self.allocator.create(ActionCtx) catch {
            self.allocator.free(cmdline);
            return;
        };
        actx.* = .{
            .allocator = self.allocator,
            .view = self,
            .host = if (ctx.tab.hc.host) |h| (self.allocator.dupe(u8, h) catch null) else null,
            .cmdline = cmdline,
            .runs_on_host = action.runs_on_host,
        };
        // The item's ctx is not the popover-owned MenuCtx, so the
        // menu root owns its release.
        m.root.own(&actionCtxCleanup, @ptrCast(actx));
        var lbl: [128]u8 = undefined;
        var ebuf: [200]u8 = undefined;
        const ltxt = std.fmt.bufPrint(&lbl, "{s}{s}", .{
            action.name, if (action.runs_on_host) " (on host)" else "",
        }) catch continue;
        m.item(classicmenu.escapeLabel(ltxt, &ebuf), &onActionActivated, @ptrCast(actx));
    }
}

/// What a user action acts on: the whole selection when the clicked
/// row is part of a multi-row one, else the clicked row, else (a
/// background click) the folder itself. Caller frees the slice; the
/// paths borrow the tab's model.
fn actionTargets(self: *BrowserView, ctx: *MenuCtx) ?[]useractions.Target {
    const tab = ctx.tab;
    if (ctx.path) |clicked| {
        if (tab.selected.actsOnAll(clicked)) {
            const out = self.allocator.alloc(useractions.Target, tab.selected.items.len) catch return null;
            for (tab.selected.items, out) |p, *slot| slot.* = .{ .path = p, .is_dir = entryIsDir(tab, p) };
            return out;
        }
        const out = self.allocator.alloc(useractions.Target, 1) catch return null;
        out[0] = .{ .path = clicked, .is_dir = ctx.is_dir };
        return out;
    }
    const out = self.allocator.alloc(useractions.Target, 1) catch return null;
    out[0] = .{ .path = tab.root.path, .is_dir = true };
    return out;
}

fn entryIsDir(tab: *BTab, path: []const u8) bool {
    if (@import("../../filebrowser/paths.zig").dirWithin(tab.root.path, path)) return true;
    const parent = std.fs.path.dirname(path) orelse return true;
    const dir = if (std.mem.eql(u8, tab.root.path, parent)) tab.root else tab.subdirByPath(parent) orelse return false;
    const i = dir.find(std.fs.path.basename(path)) orelse return false;
    const e = dir.entries.items[i];
    return std.mem.eql(u8, e.kind, "dir") or e.tdir;
}

fn actionCtxCleanup(user: ?*anyopaque) callconv(.c) void {
    ActionCtx.free(user, null);
}

/// A user .action item fired. The popover closes itself (classic
/// menu); this only runs the command.
pub fn onActionActivated(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const actx = cast.userData(ActionCtx, user);
    const self = actx.view;
    if (actx.runs_on_host) {
        if (self.on_host_exec) |cb| {
            if (self.hooks_ctx) |hctx| {
                var z: [4096:0]u8 = undefined;
                const cl = rawname.bytesZ(&z, actx.cmdline) orelse return;
                cb(hctx, actx.host orelse "", cl);
                self.setStatus("action started (app session)");
            }
        }
    } else {
        var z: [4096:0]u8 = undefined;
        const cl = rawname.bytesZ(&z, actx.cmdline) orelse return;
        _ = c.g_spawn_command_line_async(cl.ptr, null);
        self.setStatus("action started");
    }
}

test "prepareAnchoredPopover parents the popover on its anchor until it closes" {
    // Run only with an explicitly supplied isolated display.
    const opt_in = c.getenv("SKETERM_TEST_BROWSER_UI") orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, std.mem.span(opt_in), "1")) return error.SkipZigTest;
    const t = std.testing;
    try t.expect(c.gtk_init_check() != 0);
    const anchor = c.gtk_button_new_with_label("anchor").?;
    _ = c.g_object_ref_sink(anchor);
    defer c.g_object_unref(anchor);
    const popover = c.gtk_popover_new().?;
    _ = c.g_object_ref(popover);
    defer c.g_object_unref(popover);

    prepareAnchoredPopover(popover, anchor);
    // 1. Parented on the anchor, and pointing at the whole of it.
    try t.expect(c.gtk_widget_get_parent(popover) == anchor);
    var bounds: c.graphene_rect_t = undefined;
    try t.expect(c.gtk_widget_compute_bounds(anchor, anchor, &bounds) != 0);
    var rect: c.GdkRectangle = undefined;
    try t.expect(c.gtk_popover_get_pointing_to(@ptrCast(popover), &rect) != 0);
    try t.expectEqual(@as(c_int, @intFromFloat(bounds.origin.x)), rect.x);
    try t.expectEqual(@as(c_int, @intFromFloat(bounds.origin.y)), rect.y);
    try t.expectEqual(@as(c_int, @intFromFloat(bounds.size.width)), rect.width);
    try t.expectEqual(@as(c_int, @intFromFloat(bounds.size.height)), rect.height);
    // 2. Closing unparents it, so the anchor can be destroyed without it.
    c.g_signal_emit_by_name(popover, "closed");
    try t.expect(c.gtk_widget_get_parent(popover) == null);
}
