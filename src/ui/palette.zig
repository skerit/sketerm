//! Command palette — Ctrl+Shift+P. Modal AdwDialog with a search entry
//! and a list of AdwActionRows (icon, name, what it does, key).
//!
//! It is about the pane it opens over. The command catalogue
//! (`commandcat.zig`) gives the commands for what that pane shows and
//! the application it is in; the bookmarks of its file browser and the
//! open tabs follow. With nothing typed the rows stand under headings,
//! the commands run last first; typing ranks them, best match first.
//!
//! This is one of the two views over the shared suggestion model
//! (`src/util/suggest.zig`); the omnibox is the other. The palette owns
//! no matching and no ranking of its own, and a row is activated by
//! calling its candidate's own `fire()`: adding a source means adding
//! it to `ctx.sources`.
//!
//! Its sources are the ones that can be ENUMERATED when it opens: the
//! rows carry icon and key lookups, so they are built once and then
//! only sorted, shown and hidden. See `suggest.Model`'s docblock.
//!
//! Keyboard: Up/Down move selection while focus stays in the entry,
//! Enter activates, Escape dismisses.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const pathz = @import("../util/pathz.zig");
const profile_util = @import("../util/profile.zig");
const paths = @import("../filebrowser/paths.zig");
const listdialog = @import("listdialog.zig");
const suggest = @import("../util/suggest.zig");
const commandcat = @import("commandcat.zig");
const render_kick = @import("../util/render_kick.zig");
const input = @import("input.zig");
const ecmd = @import("../editor/commands.zig");
const EditorView = @import("editorview.zig").EditorView;
const WebFace = @import("webface.zig").WebFace;
const web_commands = @import("webface/commands.zig");
const BrowserView = @import("browser/view.zig").BrowserView;
const BTab = @import("browser/types.zig").BTab;
const file_commands = @import("browser/commands.zig");
const places_ui = @import("browser/places.zig");
const paneface = @import("paneface.zig");
const Pane = @import("pane.zig").Pane;
const remotectl = @import("remotectl.zig");
const iconload = @import("iconload.zig");
const window_mod = @import("window.zig");
const Window = window_mod.Window;
const Domain = @import("../config.zig").Domain;

/// A bookmark of the file browser the palette is about.
const Place = struct {
    title: [:0]const u8,
    detail: [:0]const u8,
    spec: []const u8,
    icon: []const u8,
};

/// An open tab to switch to. It can close while the dialog is up, so
/// what is kept here is only ever compared with what is still open.
const TabRow = struct {
    title: [:0]const u8,
    detail: [:0]const u8,
    win: u32,
    page: *c.AdwTabPage,
    /// In the file manager's windows a tab is a folder: the pane whose
    /// file browser has it, and which one it is there.
    folder: ?Folder = null,

    const Folder = struct { pane: u32, tab: *BTab };
};

/// Per-widget-row state. Rows sit in ONE index space — commands, then
/// bookmarks, then tabs — which every source emits as `payload`; that is
/// what lets a single merged ranking address rows from any source.
/// `ctx.rows[cand.payload]` is the row a candidate stands for.
const RowCtx = struct {
    /// Where the list has this row while nothing is typed, and under
    /// which heading.
    bare: usize = 0,
    heading: [:0]const u8 = "",
    /// Where the list has it now; null hides it.
    at: ?usize = null,
    /// The candidate this row last stood for. Carries the framework's
    /// activation, so `fire()` is the whole of dispatch.
    cand: ?suggest.Candidate = null,
};

const Ctx = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    window: *Window,
    /// The pane the palette is about; 0 in a window without one.
    pane: u32 = 0,
    front: commandcat.Front = .terminal,
    dialog: *c.AdwDialog = undefined,
    search_entry: *c.GtkWidget = undefined,
    listbox: *c.GtkWidget = undefined,
    /// The three row stores, in the order the shared index space has them.
    catalog: std.ArrayList(commandcat.Row) = .empty,
    places: std.ArrayList(Place) = .empty,
    tabs: std.ArrayList(TabRow) = .empty,
    rows: []RowCtx = &.{},
    feed: commandcat.Feed = .{},
    /// Stable storage: `model` borrows this slice for its lifetime.
    sources: [3]suggest.Source = undefined,
    model: suggest.Model = undefined,
};

pub fn open(window: *Window) !void {
    const allocator = window.allocator;
    const ctx = try allocator.create(Ctx);
    errdefer allocator.destroy(ctx);
    ctx.* = .{
        .allocator = allocator,
        .arena = std.heap.ArenaAllocator.init(allocator),
        .window = window,
    };
    errdefer ctx.arena.deinit();
    const arena = ctx.arena.allocator();

    const pane = window.focusedPane() orelse window.selectedTabPane();
    if (pane) |p| ctx.pane = p.id;
    const moment = try momentOf(arena, window, pane);
    ctx.front = moment.front;
    try commandcat.build(arena, moment, &ctx.catalog);
    // Only a file browser in front has bookmarks to go to.
    const folders: ?*BrowserView = if (moment.front == .files) BrowserView.fromPane(pane.?) else null;
    if (folders) |view| try collectPlaces(ctx, view);
    collectTabs(ctx, window);
    try layOut(ctx, &commandcat.recent);

    const ld = listdialog.build(.{
        .title = "Command Palette",
        .width = 640,
        .height = 480,
        .search_placeholder = "Search commands and tabs…",
        .no_match = "Nothing matches",
    });
    const dialog = ld.dialog;
    const search = ld.search.?;
    const listbox: *c.GtkListBox = @ptrCast(@alignCast(ld.listbox));
    ctx.dialog = dialog;
    ctx.search_entry = search;
    ctx.listbox = ld.listbox;

    for (ctx.catalog.items, 0..) |entry, i| {
        const row = addRow(ctx, i, entry.title, entry.desc, iconload.newImageIcon(window.app_window, entry.icon, iconload.NORMAL_PX));
        if (entry.checked orelse false)
            c.adw_action_row_add_suffix(row, iconload.newImageIcon(window.app_window, "object-select-symbolic", iconload.NORMAL_PX));
        // The key that runs it, if any (no key, no suffix).
        if (keyText(arena, window, if (moment.front == .web) pane else null, entry)) |text| {
            const kbd = c.gtk_label_new(text.ptr);
            c.gtk_widget_add_css_class(kbd, "dim-label");
            c.gtk_widget_add_css_class(kbd, "monospace");
            c.adw_action_row_add_suffix(row, kbd);
        }
    }
    for (ctx.places.items, ctx.catalog.items.len..) |place, i|
        _ = addRow(ctx, i, place.title, place.detail, places_ui.bookmarkIconWidget(folders.?, place.icon));
    for (ctx.tabs.items, ctx.catalog.items.len + ctx.places.items.len..) |tab, i|
        _ = addRow(ctx, i, tab.title, tab.detail, iconload.newImageIcon(window.app_window, "go-jump-symbolic", iconload.NORMAL_PX));

    // Single listbox-level activation handler — fires for click,
    // double-click on AdwActionRow, and our Enter forwarding.
    _ = c.g_signal_connect_data(
        listbox,
        "row-activated",
        @ptrCast(&onListBoxRowActivated),
        @ptrCast(ctx),
        null,
        c.G_CONNECT_DEFAULT,
    );

    c.gtk_list_box_set_sort_func(listbox, @ptrCast(&onSortRows), null, null);
    // The LIST owns the context, not the dialog: it asks for a heading
    // for every row it drops while it is torn down, and by then the
    // dialog's own handlers are gone (CLAUDE.md mechanism 1).
    c.gtk_list_box_set_header_func(listbox, @ptrCast(&onHeading), @ptrCast(ctx), @ptrCast(&freeCtx));

    ctx.model.view_ctx = @ptrCast(ctx);
    ctx.model.on_changed = &onRanked;

    // Search filter. "changed", not "search-changed": that one waits
    // 150 ms after the last key, and an Enter typed before it ran the top
    // row of the previous list.
    _ = c.g_signal_connect_data(
        search,
        "changed",
        @ptrCast(&onSearchChanged),
        @ptrCast(ctx),
        null,
        c.G_CONNECT_DEFAULT,
    );

    // Up/Down/Enter on the search entry — keep typing-focus on the
    // entry but drive selection in the listbox below.
    const key_ctrl = c.gtk_event_controller_key_new();
    // CAPTURE phase: the search entry's inner GtkText emits "activate" and
    // swallows Return at the target phase, so a bubble-phase controller
    // never sees Enter (Up/Down survive because a single-line GtkText
    // ignores them). Capturing lets us intercept Return before GtkText.
    c.gtk_event_controller_set_propagation_phase(@ptrCast(key_ctrl), c.GTK_PHASE_CAPTURE);
    _ = c.g_signal_connect_data(
        key_ctrl,
        "key-pressed",
        @ptrCast(&onKeyPressed),
        @ptrCast(ctx),
        null,
        c.G_CONNECT_DEFAULT,
    );
    c.gtk_widget_add_controller(search, @ptrCast(key_ctrl));

    // Seed the ranking (and every row's candidate) for the bare query,
    // then select the top row so Enter always has a target.
    ctx.model.setQuery("");

    c.adw_dialog_set_child(dialog, ld.root);
    _ = c.g_signal_connect_data(dialog, "closed", @ptrCast(&render_kick.onDialogClosed), @ptrCast(window.app_window), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(dialog, "closed", @ptrCast(&onClosed), @ptrFromInt(ctx.pane), null, c.G_CONNECT_DEFAULT);
    c.adw_dialog_present(dialog, @ptrCast(window.app_window));
    render_kick.dialogPresented(window.app_window);
    // Defer focus-grab to after the dialog is shown — grabbing during
    // construction races with AdwDialog's own focus handling.
    _ = c.gtk_widget_grab_focus(search);
    // The dialog shows its content two frames from now. Realized, the
    // entry's key controller gets what is typed until then (`typeEarly`);
    // and focused as an entry when it shows, it does not select that text
    // for the next letter to replace.
    c.gtk_widget_realize(search);
    c.adw_dialog_set_focus(dialog, search);
}

/// Have the palette's key open it from wherever the keyboard is in
/// `window`: a toolbar, a search bar and a panel answer no window keys.
pub fn addKey(window: *Window) void {
    const keys = c.gtk_event_controller_key_new();
    _ = c.g_signal_connect_data(keys, "key-pressed", @ptrCast(&onWindowKey), @ptrCast(window), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(window.app_window, @ptrCast(keys));
}

/// Whatever has the keyboard was asked first and did not use the key. A
/// dialog and an open menu keep it all the same.
fn onWindowKey(_: *c.GtkEventController, keyval: c_uint, _: c_uint, state: c.GdkModifierType, user: ?*anyopaque) callconv(.c) c.gboolean {
    const window = cast.userData(Window, user);
    if (input.matchWithDefaults(window.bindings.items, keyval, state) != .command_palette) return 0;
    if (c.adw_application_window_get_visible_dialog(@ptrCast(window.app_window)) != null) return 0;
    if (c.gtk_window_get_focus(@ptrCast(window.app_window))) |focus| {
        if (@intFromPtr(c.gtk_widget_get_native(focus)) != @intFromPtr(window.app_window)) return 0;
    }
    window_mod.dispatchAction(window, .command_palette);
    return 1;
}

// ── what the palette is about ─────────────────────────────────────

/// What `pane` shows and can swap to, and what has something to act on
/// there: everything the catalogue is built from.
pub fn momentOf(arena: std.mem.Allocator, window: *Window, pane: ?*Pane) !commandcat.Context {
    var out: commandcat.Context = .{ .app = Window.application() };
    out.domains = try domainRows(arena, window.config.domains.items);
    for (std.enums.values(input.Action)) |action| {
        const can = windowCanAct(window, pane, action) and (pane == null or pane.?.canAct(action));
        if (!can) out.cannot.insert(action);
    }
    const p = pane orelse return out;
    out.front = frontOf(p.faces.front());
    for (std.enums.values(paneface.Kind)) |kind| {
        if (p.faces.slot(kind).present()) out.behind.insert(frontOf(kind));
    }
    // An editor opened from the file browser goes back to that.
    if (!(out.front == .editor and p.editorReturnsToBrowser())) out.behind.insert(.terminal);
    out.behind.remove(out.front);
    if (out.front == .files) if (BrowserView.fromPane(p)) |view| {
        out.files = try fileRows(arena, view);
    };
    return out;
}

fn frontOf(kind: ?paneface.Kind) commandcat.Front {
    return switch (kind orelse return .terminal) {
        .browser => .files,
        .editor => .editor,
        .panel => .panel,
        .web => .web,
    };
}

/// Whether `window` has something for `action` to act on, as far as
/// `Pane.canAct` cannot know it.
fn windowCanAct(window: *Window, pane: ?*Pane, action: input.Action) bool {
    const pages = c.adw_tab_view_get_n_pages(window.tab_view);
    const page = c.adw_tab_view_get_selected_page(window.tab_view);
    const folders: ?*BrowserView = if (Window.filesIdentity()) (if (pane) |p| BrowserView.fromPane(p) else null) else null;
    return switch (action) {
        .next_tab, .prev_tab => pages > 1 or (folders != null and pane.?.browserFaceVisible() and folders.?.tabs.items.len > 1),
        .detach_tab => pages > 1,
        .tab_tree_next, .tab_tree_prev => if (window.sidebarGroup()) |group| group.count() > 1 else pages > 1,
        .tab_collapse, .tab_expand => blk: {
            const want_folded = action == .tab_expand;
            if (window.sidebarGroup()) |group| {
                const face = group.active() orelse break :blk false;
                break :blk group.forest.hasChildren(face) and group.forest.isCollapsed(face) == want_folded;
            }
            const p = page orelse break :blk false;
            break :blk window.tab_forest.hasChildren(p) and window.tab_forest.isCollapsed(p) == want_folded;
        },
        .restore_closed_tab => if (folders) |view| view.closed_tabs.closed.items.len > 0 else window.closed.ring.items.len > 0,
        .pane_next, .pane_prev, .zoom_pane => blk: {
            const tree = Window.tabTreeOf(page orelse break :blk false) orelse break :blk false;
            break :blk tree.countLeaves() > 1;
        },
        .panel_close => @import("panelhost.zig").canCloseNearest(window, pane),
        else => true,
    };
}

/// The commands of `view` that have something to act on now.
fn fileRows(arena: std.mem.Allocator, view: *BrowserView) ![]const commandcat.FileRow {
    var out: std.ArrayList(commandcat.FileRow) = .empty;
    for (std.enums.values(file_commands.Command)) |cmd| {
        if (!file_commands.available(view, cmd)) continue;
        var buf: [64]u8 = undefined;
        try out.append(arena, .{
            .cmd = cmd,
            .title = try arena.dupeSentinel(u8, file_commands.label(view, cmd, &buf), 0),
            .checked = file_commands.checked(view, cmd),
        });
    }
    return out.items;
}

/// One "New Tab on <name>" row per configured domain; a domain with
/// no host is an ignored section and gets none.
fn domainRows(arena: std.mem.Allocator, domains: []const Domain) ![]const commandcat.DomainRow {
    var out: std.ArrayList(commandcat.DomainRow) = .empty;
    for (domains) |dom| {
        if (dom.host.len == 0) continue;
        try out.append(arena, .{
            .name = dom.name,
            .host_spec = try dom.hostSpec(arena),
            .title = try std.fmt.allocPrintSentinel(arena, "New Tab on {s}", .{dom.name}, 0),
            .desc = try std.fmt.allocPrintSentinel(
                arena,
                "Open a terminal on {s} that goes on running there ({s}).",
                .{ dom.host, @tagName(dom.transport) },
                0,
            ),
        });
    }
    return out.items;
}

fn collectPlaces(ctx: *Ctx, view: *BrowserView) !void {
    const arena = ctx.arena.allocator();
    for (view.bookmarks.items, 0..) |spec, i| {
        const loc = paths.parseSpec(spec);
        try ctx.places.append(arena, .{
            .title = try labelText(arena, places_ui.bookmarkName(view, i)),
            .detail = try labelText(arena, try folderText(arena, loc.host, loc.path)),
            .spec = try arena.dupe(u8, spec),
            .icon = try arena.dupe(u8, places_ui.bookmarkIconAt(view, i)),
        });
    }
}

/// Every tab of every window of this process. Failure to enumerate is
/// not fatal: the palette simply offers no tab rows.
fn collectTabs(ctx: *Ctx, window: *Window) void {
    const arena = ctx.arena.allocator();
    const app = c.gtk_window_get_application(@ptrCast(window.app_window));
    const wins = remotectl.liveWindows(arena, app) catch return;
    const many = wins.len > 1;
    for (wins) |win| {
        const n = c.adw_tab_view_get_n_pages(win.tab_view);
        var i: c_int = 0;
        while (i < n) : (i += 1) {
            const page = c.adw_tab_view_get_nth_page(win.tab_view, i) orelse continue;
            if (Window.filesIdentity() and (collectFolderTabs(ctx, win, page, many) catch return)) continue;
            const title_c = c.adw_tab_page_get_title(page);
            const title = if (title_c != null) std.mem.span(title_c) else "";
            const labels = tabLabels(arena, title, many, win.id, @intCast(i), "") catch continue;
            ctx.tabs.append(arena, .{
                .title = labels.title,
                .detail = labels.detail,
                .win = win.id,
                .page = page,
            }) catch return;
        }
    }
}

/// The folder tabs of the file browsers in `page`.
/// @return false when it has none: a terminal opened beside the folders.
fn collectFolderTabs(ctx: *Ctx, win: *Window, page: *c.AdwTabPage, many: bool) !bool {
    const arena = ctx.arena.allocator();
    var panes: std.ArrayList(*Pane) = .empty;
    if (Window.tabTreeOf(page)) |tree| try tree.appendLeaves(arena, &panes);
    var any = false;
    for (panes.items) |pane| {
        const view = BrowserView.fromPane(pane) orelse continue;
        for (view.tabs.items, 0..) |tab, i| {
            const name = std.mem.span(@as([*:0]const u8, c.gtk_label_get_text(tab.tab_label)));
            const labels = try tabLabels(arena, name, many, win.id, i, try folderText(arena, tab.hc.host, tab.root.path));
            try ctx.tabs.append(arena, .{
                .title = labels.title,
                .detail = labels.detail,
                .win = win.id,
                .page = page,
                .folder = .{ .pane = pane.id, .tab = tab },
            });
            any = true;
        }
    }
    return any;
}

const TabLabels = struct { title: [:0]const u8, detail: [:0]const u8 };

/// A tab row's text: an untitled tab still gets a title, and the detail
/// names the window only when there is more than one. `folder` is what
/// a file manager's tab shows, empty for a tab that is none.
fn tabLabels(arena: std.mem.Allocator, title: []const u8, many: bool, win_id: u32, index: usize, folder: []const u8) !TabLabels {
    const at = if (many)
        try std.fmt.allocPrint(arena, "Window {d} \u{b7} tab {d}", .{ win_id, index + 1 })
    else
        try std.fmt.allocPrint(arena, "Tab {d}", .{index + 1});
    return .{
        .title = try labelText(arena, if (title.len > 0) title else "Untitled tab"),
        .detail = try labelText(arena, if (folder.len > 0) try std.fmt.allocPrint(arena, "{s} \u{b7} {s}", .{ at, folder }) else at),
    };
}

/// A folder the way it is written: `~/notes`, or `host:/path`.
fn folderText(arena: std.mem.Allocator, host: ?[]const u8, path: []const u8) ![]const u8 {
    if (host) |h| return std.fmt.allocPrint(arena, "{s}:{s}", .{ h, path });
    var buf: [paths.SPEC_BUF_LEN]u8 = undefined;
    return arena.dupe(u8, pathz.abbreviateHome(path, profile_util.getenv("HOME"), &buf));
}

/// `text` as a label can show it: a file name need not be UTF-8.
fn labelText(arena: std.mem.Allocator, text: []const u8) ![:0]const u8 {
    if (std.unicode.utf8ValidateSlice(text)) return arena.dupeSentinel(u8, text, 0);
    const valid = c.g_utf8_make_valid(text.ptr, @intCast(text.len));
    defer c.g_free(valid);
    return arena.dupeSentinel(u8, std.mem.span(@as([*:0]const u8, @ptrCast(valid))), 0);
}

// ── order and headings ────────────────────────────────────────────

/// Give every row its place in the bare list, and point the model at
/// the three sources. `ctx` must not move afterwards: the model borrows
/// `ctx.sources`, which borrow `ctx`.
fn layOut(ctx: *Ctx, mru: *const commandcat.Mru) !void {
    const commands = ctx.catalog.items;
    ctx.rows = try ctx.arena.allocator().alloc(RowCtx, commands.len + ctx.places.items.len + ctx.tabs.items.len);

    var buf: [commandcat.recent_max]usize = undefined;
    const recent = mru.pick(commands, &buf);
    for (recent, 0..) |i, n| ctx.rows[i] = .{ .bare = n, .heading = "Recently used" };
    var next = recent.len;
    for (commands, 0..) |row, i| {
        if (std.mem.indexOfScalar(usize, recent, i) != null) continue;
        ctx.rows[i] = .{ .bare = next, .heading = row.group.title(ctx.front) };
        next += 1;
    }
    for (ctx.rows[commands.len..], commands.len..) |*row, i|
        row.* = .{ .bare = i, .heading = if (i < commands.len + ctx.places.items.len) "Go to" else "Open tabs" };

    ctx.feed = .{ .rows = commands };
    ctx.sources = .{
        ctx.feed.source(&activateCommand, @ptrCast(ctx), 1.0),
        // Below the commands on purpose: a command you named exactly
        // must still win over a folder or a tab whose name happens to
        // contain the same word. 0.75 keeps even a perfect hit there
        // under a command's word-boundary match (0.8).
        .{ .ctx = @ptrCast(ctx), .weight = 0.75, .query = &placesQuery, .activate = &activatePlace },
        .{ .ctx = @ptrCast(ctx), .weight = 0.75, .query = &tabsQuery, .activate = &activateTab },
    };
    ctx.model = suggest.Model.init(ctx.allocator, &ctx.sources, ctx.rows.len);
}

fn placesQuery(ctx_: ?*anyopaque, q: []const u8, gpa: std.mem.Allocator, out: *std.ArrayList(suggest.Candidate)) void {
    const ctx: *Ctx = @ptrCast(@alignCast(ctx_.?));
    for (ctx.places.items, ctx.catalog.items.len..) |place, i| offer(q, place.title, place.detail, .bookmark, i, gpa, out);
}

fn tabsQuery(ctx_: ?*anyopaque, q: []const u8, gpa: std.mem.Allocator, out: *std.ArrayList(suggest.Candidate)) void {
    const ctx: *Ctx = @ptrCast(@alignCast(ctx_.?));
    for (ctx.tabs.items, ctx.catalog.items.len + ctx.places.items.len..) |tab, i| offer(q, tab.title, tab.detail, .session, i, gpa, out);
}

fn offer(q: []const u8, title: []const u8, detail: []const u8, kind: suggest.Kind, row: usize, gpa: std.mem.Allocator, out: *std.ArrayList(suggest.Candidate)) void {
    const score = suggest.fieldsScore(q, title, detail);
    if (score <= 0) return;
    out.append(gpa, .{ .title = title, .detail = detail, .kind = kind, .score = score, .payload = row }) catch {};
}

// ── dispatch ──────────────────────────────────────────────────────

/// Close the palette, which gives the keyboard back to where it was.
/// Before the row acts, because what it opens would otherwise lie under
/// the palette. `ctx` may be gone after this, arena and all: a caller
/// has copied what it still needs.
fn close(ctx: *Ctx) void {
    c.adw_dialog_force_close(@ptrCast(@alignCast(ctx.dialog)));
}

/// AdwDialog has just given the keyboard back to the widget that had
/// it. A listing may have dropped that one in the meantime, which leaves
/// the window without a focus and every key dead: the pane takes it then.
fn onClosed(dialog: *c.GtkWidget, pane: ?*anyopaque) callconv(.c) void {
    const ref = remotectl.livePaneById(@intCast(@intFromPtr(pane))) orelse return;
    if (c.gtk_window_get_focus(@ptrCast(ref.win.app_window))) |focus| {
        if (c.gtk_widget_is_ancestor(focus, dialog) == 0) return;
    }
    ref.pane.grabFocus();
}

fn activateCommand(ctx_: ?*anyopaque, cand: suggest.Candidate) void {
    const ctx: *Ctx = @ptrCast(@alignCast(ctx_.?));
    const row = ctx.catalog.items[@intCast(cand.payload)];
    const win = ctx.window;
    const pane = ctx.pane;
    var host_buf: [512]u8 = undefined;
    const host = copied(&host_buf, row.host) orelse return;

    // The process-wide store, shared with the omnibox.
    commandcat.used(row);
    close(ctx);

    if (row.kind == .domain) return win.newDurableTab(host) catch {
        std.debug.print("sketerm: durable tab on {s} failed (ssh/key auth?)\n", .{host});
    };
    // The pane may have closed or moved to another window meanwhile.
    const ref = remotectl.livePaneById(pane) orelse {
        if (row.kind == .action) window_mod.dispatchAction(win, row.action);
        return;
    };
    // The window acts on its focused pane, and the palette may have been
    // opened from a sidebar.
    ref.pane.grabFocus();
    switch (row.kind) {
        .domain => unreachable,
        .action => window_mod.dispatchAction(ref.win, row.action),
        .editor => {
            const view = EditorView.fromPane(ref.pane) orelse return;
            view.runCommand(view.activeTab() orelse return, row.editor_cmd.?);
        },
        .file => file_commands.run(BrowserView.fromPane(ref.pane) orelse return, row.file_cmd.?),
    }
}

fn activatePlace(ctx_: ?*anyopaque, cand: suggest.Candidate) void {
    const ctx: *Ctx = @ptrCast(@alignCast(ctx_.?));
    const place = ctx.places.items[@as(usize, @intCast(cand.payload)) - ctx.catalog.items.len];
    const pane = ctx.pane;
    var buf: [paths.SPEC_BUF_LEN]u8 = undefined;
    const spec = copied(&buf, place.spec) orelse return;
    close(ctx);
    const ref = remotectl.livePaneById(pane) orelse return;
    places_ui.openPlace(BrowserView.fromPane(ref.pane) orelse return, spec);
}

fn copied(buf: []u8, text: []const u8) ?[]const u8 {
    if (text.len > buf.len) return null;
    @memcpy(buf[0..text.len], text);
    return buf[0..text.len];
}

/// Switch to an open tab, if it is still open.
fn activateTab(ctx_: ?*anyopaque, cand: suggest.Candidate) void {
    const ctx: *Ctx = @ptrCast(@alignCast(ctx_.?));
    const tab = ctx.tabs.items[@as(usize, @intCast(cand.payload)) - ctx.catalog.items.len - ctx.places.items.len];
    const app = c.gtk_window_get_application(@ptrCast(ctx.window.app_window));
    close(ctx);
    const win = remotectl.windowById(app, tab.win) orelse return;
    if (!pageStillThere(win, tab.page)) return;
    c.adw_tab_view_set_selected_page(win.tab_view, tab.page);
    c.gtk_window_present(@ptrCast(win.app_window));
    if (tab.folder) |folder| showFolder(folder);
}

fn pageStillThere(win: *Window, page: *c.AdwTabPage) bool {
    const n = c.adw_tab_view_get_n_pages(win.tab_view);
    var i: c_int = 0;
    while (i < n) : (i += 1) {
        if (c.adw_tab_view_get_nth_page(win.tab_view, i) == page) return true;
    }
    return false;
}

fn showFolder(folder: TabRow.Folder) void {
    const ref = remotectl.livePaneById(folder.pane) orelse return;
    const view = BrowserView.fromPane(ref.pane) orelse return;
    const at = std.mem.indexOfScalar(*BTab, view.tabs.items, folder.tab) orelse return;
    if (!ref.pane.browserFaceVisible()) ref.pane.setBrowserVisible(true);
    view.showTabAt(at);
    view.focusListing();
}

// ── ranking → widgets ─────────────────────────────────────────────

/// Add the row for `ctx.rows[at]` to the list.
fn addRow(ctx: *Ctx, at: usize, title: [:0]const u8, detail: [:0]const u8, icon: *c.GtkWidget) *c.AdwActionRow {
    const row = c.adw_action_row_new();
    // AdwActionRow's template binds BOTH the title and the subtitle
    // label's `use-markup` to the row's, and it defaults to TRUE — so a
    // plain `&`, `<` or `>` anywhere in a row's text is parsed as Pango
    // markup, fails, and GTK renders the label EMPTY (with a console
    // warning nobody reads). Every string here is prose or user data: an
    // ordinary `make && ./run` tab title would be an empty row.
    c.adw_preferences_row_set_use_markup(@ptrCast(@alignCast(row)), 0);
    c.adw_preferences_row_set_title(@ptrCast(@alignCast(row)), title.ptr);
    c.adw_action_row_set_subtitle(@ptrCast(@alignCast(row)), detail.ptr);
    // Activatable is on the GtkListBoxRow base class.
    c.gtk_list_box_row_set_activatable(@ptrCast(@alignCast(row)), 1);
    c.adw_action_row_add_prefix(@ptrCast(@alignCast(row)), icon);
    // Stash the RowCtx on the row so the listbox-level `row-activated`
    // signal can recover it.
    c.g_object_set_data(@ptrCast(@alignCast(row)), "palette-row", @ptrCast(&ctx.rows[at]));
    c.gtk_list_box_append(@ptrCast(@alignCast(ctx.listbox)), row);
    return @ptrCast(@alignCast(row));
}

fn onSearchChanged(entry: *c.GtkEditable, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(Ctx, user);
    ctx.model.setQuery(cast.editableText(entry));
}

/// The model's single "results changed" hook: put every row in its
/// place, hide what did not match, and keep a selection under Enter.
fn onRanked(user: ?*anyopaque) void {
    const ctx = cast.userData(Ctx, user);
    const lb: *c.GtkListBox = @ptrCast(@alignCast(ctx.listbox));
    stampRanking(ctx.rows, ctx.model.items.items, ctx.model.query().len == 0);

    var idx: i32 = 0;
    while (idx < @as(i32, @intCast(ctx.rows.len))) : (idx += 1) {
        const row = c.gtk_list_box_get_row_at_index(lb, idx) orelse break;
        const rctx = rowCtxOf(row) orelse continue;
        c.gtk_widget_set_visible(@ptrCast(row), @intFromBool(rctx.at != null));
    }
    // Sorts, and asks for every heading again.
    c.gtk_list_box_invalidate_sort(lb);

    // The best row is the first one now: Enter's target, in view.
    if (ctx.model.items.items.len > 0)
        c.gtk_list_box_select_row(lb, c.gtk_list_box_get_row_at_index(lb, 0))
    else
        c.gtk_list_box_unselect_all(lb);
    scrollToTop(lb);
}

fn scrollToTop(lb: *c.GtkListBox) void {
    if (c.gtk_list_box_get_adjustment(lb)) |adj| c.gtk_adjustment_set_value(adj, 0);
}

/// Stamp a merge result onto the rows its payloads address: ranked as
/// it came, or as the bare list has them. A row the merge left out has
/// no place, which is what hides it.
fn stampRanking(rows: []RowCtx, items: []const suggest.Candidate, bare: bool) void {
    for (rows) |*row| {
        row.at = null;
        row.cand = null;
    }
    for (items, 0..) |cand, i| {
        const row = &rows[@intCast(cand.payload)];
        row.at = if (bare) row.bare else i;
        row.cand = cand;
    }
}

fn onSortRows(row1: ?*c.GtkListBoxRow, row2: ?*c.GtkListBoxRow, _: ?*anyopaque) callconv(.c) c_int {
    const a = rowCtxOf(row1) orelse return 0;
    const b = rowCtxOf(row2) orelse return 0;
    return rowOrder(a, b);
}

/// GtkListBox sort: by place, hidden rows last.
fn rowOrder(a: *const RowCtx, b: *const RowCtx) c_int {
    const last = std.math.maxInt(usize);
    return switch (std.math.order(a.at orelse last, b.at orelse last)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

/// GtkListBox header: the heading above the first row that has it.
/// Ranked rows come from everywhere and have none.
fn onHeading(row: ?*c.GtkListBoxRow, before: ?*c.GtkListBoxRow, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(Ctx, user);
    const own = rowCtxOf(row) orelse return;
    const above = rowCtxOf(before);
    if (ctx.model.query().len > 0 or !startsHeading(own, above)) return c.gtk_list_box_row_set_header(row, null);
    if (c.gtk_list_box_row_get_header(row) != null) return;
    const label = c.gtk_label_new(own.heading.ptr);
    c.gtk_label_set_xalign(@ptrCast(label), 0);
    c.gtk_widget_add_css_class(label, "heading");
    c.gtk_widget_add_css_class(label, "dim-label");
    c.gtk_widget_set_margin_start(label, 12);
    c.gtk_widget_set_margin_end(label, 12);
    c.gtk_widget_set_margin_top(label, 14);
    c.gtk_widget_set_margin_bottom(label, 6);
    c.gtk_list_box_row_set_header(row, label);
}

fn startsHeading(row: *const RowCtx, above: ?*const RowCtx) bool {
    const prev = above orelse return true;
    return !std.mem.eql(u8, prev.heading, row.heading);
}

fn rowCtxOf(row: ?*c.GtkListBoxRow) ?*RowCtx {
    const data = c.g_object_get_data(@ptrCast(@alignCast(row orelse return null)), "palette-row") orelse return null;
    return @ptrCast(@alignCast(data));
}

fn onKeyPressed(
    _: *c.GtkEventControllerKey,
    keyval: c_uint,
    _: c_uint,
    state: c.GdkModifierType,
    user: ?*anyopaque,
) callconv(.c) c.gboolean {
    const ctx = cast.userData(Ctx, user);
    switch (keyval) {
        c.GDK_KEY_Up => {
            moveSelection(ctx, -1);
            return 1;
        },
        c.GDK_KEY_Down => {
            moveSelection(ctx, 1);
            return 1;
        },
        c.GDK_KEY_Return, c.GDK_KEY_KP_Enter => {
            activateSelected(ctx);
            return 1;
        },
        // GtkSearchEntry swallows Escape via its built-in "stop-search"
        // handler before AdwDialog's default close-on-Escape sees it,
        // so dismiss explicitly here.
        c.GDK_KEY_Escape => {
            close(ctx);
            return 1;
        },
        else => return @intFromBool(typeEarly(ctx, keyval, state)),
    }
}

/// Put a letter in the entry by hand while the dialog is not on screen
/// yet: GTK gives a text field no keys before it is mapped, and Enter
/// would then run a row for only half of what was typed.
fn typeEarly(ctx: *Ctx, keyval: c_uint, state: c.GdkModifierType) bool {
    if (c.gtk_widget_get_mapped(ctx.search_entry) != 0) return false;
    if (state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SUPER_MASK | c.GDK_META_MASK) != 0) return false;
    const letter = c.gdk_keyval_to_unicode(keyval);
    if (letter < ' ' or letter == 0x7f) return false;
    var utf8: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(@intCast(letter), &utf8) catch return false;
    const entry: *c.GtkEditable = @ptrCast(ctx.search_entry);
    var at: c_int = -1;
    c.gtk_editable_insert_text(entry, &utf8, len, &at);
    c.gtk_editable_set_position(entry, -1);
    return true;
}

fn moveSelection(ctx: *Ctx, delta: i32) void {
    const lb: *c.GtkListBox = @ptrCast(@alignCast(ctx.listbox));
    const cur = c.gtk_list_box_get_selected_row(lb);
    const at = (if (cur == null) -1 else c.gtk_list_box_row_get_index(cur)) + delta;
    // The rows that are shown come before the hidden ones.
    if (at < 0 or at >= @as(i32, @intCast(ctx.model.items.items.len))) return;
    const row = c.gtk_list_box_get_row_at_index(lb, at) orelse return;
    c.gtk_list_box_select_row(lb, row);
    // Focus brings the row into view; the entry gets it back so typing
    // keeps working.
    _ = c.gtk_widget_grab_focus(@ptrCast(row));
    _ = c.gtk_widget_grab_focus(ctx.search_entry);
    // And the first heading, which is above the first row.
    if (at == 0) scrollToTop(lb);
}

fn activateSelected(ctx: *Ctx) void {
    const lb: *c.GtkListBox = @ptrCast(@alignCast(ctx.listbox));
    const row = c.gtk_list_box_get_selected_row(lb);
    if (row == null) return;
    // Call our handler directly — equivalent to what the listbox's
    // "row-activated" signal would do on a click. (GTK4 dropped
    // `gtk_list_box_row_activate`; calling the handler is the modern
    // equivalent.)
    onListBoxRowActivated(lb, row, @ptrCast(ctx));
}

/// GtkListBox::row-activated. Recover the RowCtx from the row's qdata
/// and fire the candidate it stands for — the framework decides what
/// that means, so there is no per-kind switch here.
fn onListBoxRowActivated(
    _: *c.GtkListBox,
    row: *c.GtkListBoxRow,
    user: ?*anyopaque,
) callconv(.c) void {
    _ = user;
    const rctx = rowCtxOf(row) orelse return;
    const cand = rctx.cand orelse return;
    _ = cand.fire();
}

fn freeCtx(user: ?*anyopaque) callconv(.c) void {
    if (user) |u| {
        const ctx: *Ctx = @ptrCast(@alignCast(u));
        ctx.model.deinit();
        ctx.arena.deinit();
        ctx.allocator.destroy(ctx);
    }
}

// ── Helpers ───────────────────────────────────────────────────────

/// The key that runs `row`, as text. `page` is the pane whose web page is
/// in front: a browser has keys of its own for some actions.
fn keyText(arena: std.mem.Allocator, window: *Window, page: ?*Pane, row: commandcat.Row) ?[:0]const u8 {
    return switch (row.kind) {
        .action => {
            const face = WebFace.fromPane(page orelse return input.actionKey(arena, window.bindings.items, row.action)) orelse
                return input.actionKey(arena, window.bindings.items, row.action);
            const text = web_commands.actionKeyLabel(face, row.action) orelse return null;
            defer face.allocator.free(text);
            return arena.dupeSentinel(u8, text, 0) catch null;
        },
        .editor => editorKeyText(arena, window, row.editor_cmd.?),
        .file => file_commands.keyLabel(arena, window, row.file_cmd.?),
        .domain => null,
    };
}

/// The `editor_keybind.*` override when one exists, else the command's
/// default accelerator.
fn editorKeyText(arena: std.mem.Allocator, window: *Window, cmd: ecmd.Command) ?[:0]const u8 {
    var accel: []const u8 = ecmd.defaultAccel(cmd);
    for (window.config.editor_keybinds.items) |kb| {
        if (std.mem.eql(u8, kb.name, ecmd.name(cmd))) accel = kb.accel;
    }
    if (accel.len == 0) return null;
    const parsed = input.parseAccel(accel) orelse return null;
    return input.accelLabel(arena, parsed.keyval, parsed.mods);
}

// -- tests --------------------------------------------------------------

const t = std.testing;

/// A palette with every widget left out: the real catalogue, the real
/// ranking wiring and the list's own order, with plain rows standing in
/// for bookmarks and open tabs. Initialised in place, because the model
/// borrows the context.
const TestPalette = struct {
    ctx: Ctx,

    const Extra = struct {
        bookmarks: []const []const u8 = &.{},
        tabs: []const []const u8 = &.{},
        used: []const commandcat.Key = &.{},
    };

    fn init(self: *TestPalette, moment: commandcat.Context, extra: Extra) !void {
        self.ctx = .{
            .allocator = t.allocator,
            .arena = std.heap.ArenaAllocator.init(t.allocator),
            .window = undefined,
            .front = moment.front,
        };
        errdefer self.ctx.arena.deinit();
        const arena = self.ctx.arena.allocator();
        try commandcat.build(arena, moment, &self.ctx.catalog);
        for (extra.bookmarks) |name| try self.ctx.places.append(arena, .{
            .title = try arena.dupeSentinel(u8, name, 0),
            .detail = "/srv",
            .spec = "local:/srv",
            .icon = "",
        });
        for (extra.tabs, 0..) |title, i| {
            const labels = try tabLabels(arena, title, false, 1, i, "");
            try self.ctx.tabs.append(arena, .{ .title = labels.title, .detail = labels.detail, .win = 1, .page = undefined });
        }
        var mru: commandcat.Mru = .{};
        for (extra.used) |key| mru.note(key);
        try layOut(&self.ctx, &mru);
    }

    fn deinit(self: *TestPalette) void {
        self.ctx.model.deinit();
        self.ctx.arena.deinit();
    }

    /// The rows the list shows for `q`, in the order it shows them.
    fn shown(self: *TestPalette, q: []const u8) ![]const RowCtx {
        self.ctx.model.setQuery(q);
        stampRanking(self.ctx.rows, self.ctx.model.items.items, q.len == 0);
        const order = try self.ctx.arena.allocator().dupe(RowCtx, self.ctx.rows);
        std.sort.insertion(RowCtx, order, {}, sortsBefore);
        for (order, 0..) |row, i| if (row.at == null) return order[0..i];
        return order;
    }

    fn sortsBefore(_: void, a: RowCtx, b: RowCtx) bool {
        return rowOrder(&a, &b) < 0;
    }

    fn keyFor(self: *TestPalette, title: []const u8) commandcat.Key {
        for (self.ctx.catalog.items) |row| {
            if (std.mem.eql(u8, row.title, title)) return commandcat.keyOf(row);
        }
        @panic("no such catalogue row");
    }
};

fn position(rows: []const RowCtx, title: []const u8, kind: suggest.Kind) ?usize {
    for (rows, 0..) |row, i| {
        if (row.cand.?.kind == kind and std.mem.eql(u8, row.cand.?.title, title)) return i;
    }
    return null;
}

fn actionKey(action: input.Action) commandcat.Key {
    return .{ .kind = .action, .id = @intFromEnum(action) };
}

test "the bare list goes group by group, then the bookmarks, then the tabs" {
    var p: TestPalette = undefined;
    try p.init(.{ .front = .files }, .{ .bookmarks = &.{"Notes"}, .tabs = &.{ "vim notes", "htop" } });
    defer p.deinit();
    const rows = try p.shown("");
    try t.expectEqual(p.ctx.catalog.items.len + 3, rows.len);
    for (p.ctx.catalog.items, 0..) |row, i| try t.expectEqualStrings(row.title, rows[i].cand.?.title);
    try t.expectEqualStrings("Go to", rows[rows.len - 3].heading);
    try t.expectEqualStrings("Notes", rows[rows.len - 3].cand.?.title);
    try t.expectEqualStrings("Open tabs", rows[rows.len - 1].heading);
    try t.expectEqualStrings("htop", rows[rows.len - 1].cand.?.title);
}

test "every heading of the bare list stands once, recent commands first" {
    for (std.enums.values(commandcat.App)) |app| for (std.enums.values(commandcat.Front)) |front| {
        var p: TestPalette = undefined;
        try p.init(.{ .app = app, .front = front }, .{
            .bookmarks = &.{"Notes"},
            .tabs = &.{"htop"},
            .used = &.{ actionKey(.prefs_open), actionKey(.close_tab) },
        });
        defer p.deinit();
        const rows = try p.shown("");
        var seen: std.ArrayList([]const u8) = .empty;
        defer seen.deinit(t.allocator);
        for (rows, 0..) |*row, i| {
            if (!startsHeading(row, if (i > 0) &rows[i - 1] else null)) continue;
            for (seen.items) |heading| try t.expect(!std.mem.eql(u8, heading, row.heading));
            try seen.append(t.allocator, row.heading);
        }
        try t.expectEqualStrings("Recently used", seen.items[0]);
        if (front != .files) try t.expectEqualStrings(front.title(), seen.items[1]);
        try t.expectEqualStrings("Open tabs", seen.items[seen.items.len - 1]);
    };
}

test "recent commands lead the bare list, newest first, and leave their group" {
    var p: TestPalette = undefined;
    try p.init(.{}, .{
        .used = &.{
            actionKey(.zoom_pane),    actionKey(.new_tab),    actionKey(.copy_mode),
            // Nothing to a terminal pane.
            actionKey(.web_devtools), actionKey(.prefs_open), actionKey(.close_tab),
        },
    });
    defer p.deinit();
    const rows = try p.shown("");
    for ([_][]const u8{ "Close Tab", "Preferences…", "Copy Mode", "New Tab" }, 0..) |title, i| {
        try t.expectEqualStrings(title, rows[i].cand.?.title);
        try t.expectEqualStrings("Recently used", rows[i].heading);
        try t.expect(position(rows[commandcat.recent_max..], title, .command) == null);
    }
    // The fifth is back in its own group.
    try t.expectEqualStrings("Panes", rows[position(rows, "Zoom Pane", .command).?].heading);
}

test "typing ranks the same whatever was used last" {
    var fresh: TestPalette = undefined;
    try fresh.init(.{}, .{});
    defer fresh.deinit();
    var used: TestPalette = undefined;
    try used.init(.{}, .{ .used = &.{ actionKey(.new_tab), actionKey(.close_tab) } });
    defer used.deinit();
    const before = try fresh.shown("tab");
    const after = try used.shown("tab");
    try t.expectEqualStrings("New Tab", after[0].cand.?.title);
    try t.expectEqual(before.len, after.len);
    for (before, after) |a, b| try t.expectEqualStrings(a.cand.?.title, b.cand.?.title);
}

test "title prefix beats word boundary beats description, ties keep catalogue order" {
    var p: TestPalette = undefined;
    try p.init(.{}, .{});
    defer p.deinit();
    const rows = try p.shown("scroll");
    const top = position(rows, "Scroll to Top", .command).?;
    const bottom = position(rows, "Scroll to Bottom", .command).?;
    const copy = position(rows, "Copy Scrollback", .command).?;
    const clear = position(rows, "Clear Scrollback", .command).?;
    // "Scroll back one screen." is a description prefix; "...also what
    // has scrolled away." a description word boundary.
    const page_up = position(rows, "Page Up", .command).?;
    const select_all = position(rows, "Select All", .command).?;
    try t.expectEqual(@as(usize, 0), top);
    try t.expect(top < bottom);
    try t.expect(bottom < copy);
    try t.expect(copy < clear);
    try t.expect(clear < page_up);
    try t.expect(page_up < select_all);
    // Nothing that does not contain the query is shown at all.
    try t.expect(position(rows, "New Tab", .command) == null);

    // A title substring (0.6) still beats a description word boundary
    // (0.8 of 0.7).
    const back = try p.shown("back");
    try t.expect(position(back, "Copy Scrollback", .command).? < position(back, "Page Up", .command).?);
}

test "a folder or a tab never outranks a command, and sits above description-only hits" {
    var p: TestPalette = undefined;
    try p.init(.{}, .{ .bookmarks = &.{ "New Tab", "pane drafts" }, .tabs = &.{ "New Tab", "pane logs" } });
    defer p.deinit();

    const named = try p.shown("new tab");
    try t.expectEqual(suggest.Kind.command, named[0].cand.?.kind);
    try t.expectEqualStrings("New Tab", named[0].cand.?.title);
    try t.expect(position(named, "New Tab", .bookmark) != null);
    try t.expect(position(named, "New Tab", .session) != null);

    const pane = try p.shown("pane");
    const folder = position(pane, "pane drafts", .bookmark).?;
    const tab = position(pane, "pane logs", .session).?;
    // Below a command's word-boundary title hit...
    try t.expect(position(pane, "Zoom Pane", .command).? < folder);
    try t.expect(folder < tab);
    // ...above a command that only mentions it in its description.
    try t.expect(tab < position(pane, "Split Left / Right", .command).?);
}

test "bookmarks and tabs continue the commands' index space and dispatch as what they are" {
    var p: TestPalette = undefined;
    try p.init(.{}, .{ .bookmarks = &.{ "alpha", "beta-7" }, .tabs = &.{ "alpha", "zeta-7" } });
    defer p.deinit();
    _ = try p.shown("-7");
    const n = p.ctx.catalog.items.len;
    try t.expectEqualStrings("beta-7", p.ctx.rows[n + 1].cand.?.title);
    try t.expect(p.ctx.rows[n + 1].cand.?.activate.? == &activatePlace);
    try t.expectEqualStrings("zeta-7", p.ctx.rows[n + 3].cand.?.title);
    try t.expect(p.ctx.rows[n + 3].cand.?.activate.? == &activateTab);
    // The others did not match, so their rows are hidden.
    for ([_]usize{ n, n + 2 }) |i| {
        try t.expect(p.ctx.rows[i].at == null);
        try t.expect(p.ctx.rows[i].cand == null);
    }

    _ = try p.shown("preferences");
    var commands: usize = 0;
    for (p.ctx.rows[0..n]) |row| {
        const cand = row.cand orelse continue;
        commands += 1;
        try t.expect(cand.activate.? == &activateCommand);
    }
    try t.expect(commands > 0);
}

test "a query nothing matches hides every row and clears stale candidates" {
    var p: TestPalette = undefined;
    try p.init(.{}, .{ .tabs = &.{"htop"} });
    defer p.deinit();
    try t.expect((try p.shown("tab")).len > 0);
    try t.expectEqual(@as(usize, 0), (try p.shown("qqqqzz")).len);
    for (p.ctx.rows) |row| {
        try t.expect(row.at == null);
        try t.expect(row.cand == null);
    }
}

test "tab rows name the window only when there are several, and a folder's path" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try tabLabels(a, "vim", false, 3, 0, "");
    try t.expectEqualStrings("vim", one.title);
    try t.expectEqualStrings("Tab 1", one.detail);
    const many = try tabLabels(a, "", true, 3, 4, "");
    try t.expectEqualStrings("Untitled tab", many.title);
    try t.expectEqualStrings("Window 3 \u{b7} tab 5", many.detail);
    const folder = try tabLabels(a, "notes", false, 3, 1, try folderText(a, "box", "/srv/notes"));
    try t.expectEqualStrings("Tab 2 \u{b7} box:/srv/notes", folder.detail);
    // A name that is not UTF-8 still shows.
    const odd = try tabLabels(a, "caf\xe9", false, 3, 0, "");
    try t.expect(std.unicode.utf8ValidateSlice(odd.title));
    try t.expect(std.mem.startsWith(u8, odd.title, "caf"));
}

test "configured domains become New Tab rows, a hostless one does not" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const doms = [_]Domain{
        .{ .name = "box", .host = "user@box.example", .transport = .ssh },
        .{ .name = "empty" },
        .{ .name = "lab", .host = "lab.local" },
    };
    const out = try domainRows(arena.allocator(), &doms);
    try t.expectEqual(@as(usize, 2), out.len);
    try t.expectEqualStrings("New Tab on box", out[0].title);
    try t.expectEqualStrings("Open a terminal on user@box.example that goes on running there (ssh).", out[0].desc);
    try t.expectEqualStrings("ssh:user@box.example", out[0].host_spec);
    // The automatic transport keeps the host bare.
    try t.expectEqualStrings("lab.local", out[1].host_spec);
    try t.expectEqualStrings("Open a terminal on lab.local that goes on running there (auto).", out[1].desc);
}
