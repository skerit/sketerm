//! Classic menu bar for the files-mode window (Nemo's shape): File,
//! Edit, View, Go, Bookmarks, Help. Each menu is built FRESH on click
//! from the active browser view's state (check marks, bookmark list),
//! using the classicmenu popover machinery the context menus already
//! use, so the rows look and behave identically everywhere.
//!
//! These windows have no other menu button, so the bar holds EVERY
//! command of `filebrowser/commands.zig`, each in one place (`MENUS`);
//! a test keeps it that way.

const std = @import("std");
const c = @import("../../c.zig").c;
const appmenu = @import("../appmenu.zig");
const cmds = @import("../../filebrowser/commands.zig");
const Command = cmds.Command;

const Window = @import("../window.zig").Window;
const Pane = @import("../pane.zig").Pane;
const BrowserView = @import("view.zig").BrowserView;
const classicmenu = @import("classicmenu.zig");
const commands = @import("commands.zig");
const cssutil = @import("../cssutil.zig");
const menu = @import("menu.zig");
const places_ui = @import("places.zig");
const tabmove = @import("tabmove.zig");
const winfaces = @import("../winfaces.zig");
const cast = @import("../../util/cast.zig");

const Which = enum { file, edit, view, go, bookmarks, help };

const MENUS = [_]struct { which: Which, label: [*:0]const u8, sections: []const []const Command }{
    .{
        .which = .file,
        .label = "File",
        .sections = &.{
            &.{ .new_tab, .new_window },
            &.{ .move_to_new_window, .move_to_window },
            // `new_document` is a submenu here: the host's templates.
            &.{ .new_folder, .new_document },
            &.{ .terminal_here, .terminal_tab, .show_shell },
            &.{ .split_right, .split_down, .close_pane },
            &.{.properties},
            &.{ .reopen_tab, .close_tab, .close_window },
        },
    },
    .{ .which = .edit, .label = "Edit", .sections = &.{
        &.{ .undo, .redo },
        &.{ .cut, .copy, .paste },
        &.{ .copy_to_peer, .move_to_peer },
        &.{ .rename, .trash, .delete },
        &.{ .select_all, .select_pattern, .invert_selection, .visual_select, .mark },
        &.{.preferences},
    } },
    .{ .which = .view, .label = "View", .sections = &.{
        &.{.reload},
        &.{ .hidden_files, .places_sidebar, .info_panel, .transfer_center },
        &.{ .view_icons, .view_details, .view_compact, .view_columns },
        &.{ .flat_view, .filter, .disk_usage, .open_preview },
    } },
    .{ .which = .go, .label = "Go", .sections = &.{
        &.{ .back, .forward, .up },
        &.{ .home, .trash_folder, .shell_directory },
        &.{ .location, .jump, .search },
    } },
    // The bookmarks themselves follow, then Help's rows (appmenu.zig).
    .{ .which = .bookmarks, .label = "Bookmarks", .sections = &.{&.{.bookmark}} },
    .{ .which = .help, .label = "Help", .sections = &.{} },
};

/// One top-level menu button's ctx (lives as long as the window).
const BarCtx = struct {
    allocator: std.mem.Allocator,
    win: *Window,
    state: *BarState,
    which: Which,
};

const BarState = struct {
    allocator: std.mem.Allocator,
    bar: ?*c.GtkWidget,
    active_button: ?*c.GtkWidget = null,
    active_popover: ?*c.GtkWidget = null,
    target_pane: ?*Pane = null,
};

/// Build the menu bar row. `win` may still be mid-init: the pointer is
/// only stored, never dereferenced until a menu opens.
fn installCss(any_widget: *c.GtkWidget) void {
    const css =
        \\box.sketerm-fb-menubar > button {
        \\  padding: 2px 10px;
        \\  min-height: 0;
        \\  border-radius: 4px;
        \\}
        \\box.sketerm-fb-menubar > button:selected {
        \\  background-color: alpha(@theme_selected_bg_color, 0.18);
        \\  box-shadow: inset 0 -3px 0 @theme_selected_bg_color;
        \\}
    ;
    cssutil.install("browser_menubar", any_widget, css);
}

pub fn build(allocator: std.mem.Allocator, win: *Window, app_window: *c.GtkWidget) *c.GtkWidget {
    const bar = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_add_css_class(bar, "sketerm-fb-menubar");
    installCss(bar);
    const state = allocator.create(BarState) catch return bar;
    state.* = .{ .allocator = allocator, .bar = bar };
    c.g_object_set_data_full(@ptrCast(app_window), "sketerm-fb-menubar-state", @ptrCast(state), @ptrCast(cast.destroyCtx(BarState)));
    _ = c.g_signal_connect_data(bar, "destroy", @ptrCast(&onBarDestroyed), @ptrCast(state), null, c.G_CONNECT_DEFAULT);
    for (MENUS) |e| {
        const btn = c.gtk_button_new_with_label(e.label);
        c.gtk_button_set_has_frame(@ptrCast(btn), 0);
        c.gtk_widget_set_can_focus(btn, 0);
        c.gtk_widget_add_css_class(btn, "flat");
        const ctx = allocator.create(BarCtx) catch continue;
        ctx.* = .{ .allocator = allocator, .win = win, .state = state, .which = e.which };
        c.g_object_set_data_full(@ptrCast(btn), "sketerm-fb-menubar-ctx", @ptrCast(ctx), @ptrCast(cast.destroyCtx(BarCtx)));
        _ = c.g_signal_connect_data(btn, "clicked", @ptrCast(&onMenuButton), @ptrCast(ctx), null, c.G_CONNECT_DEFAULT);
        c.gtk_box_append(@ptrCast(bar), btn);
    }
    const motion = c.gtk_event_controller_motion_new();
    c.gtk_event_controller_set_propagation_phase(@ptrCast(motion), c.GTK_PHASE_CAPTURE);
    _ = c.g_signal_connect_data(motion, "motion", @ptrCast(&onBarMotion), @ptrCast(state), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(bar, @ptrCast(motion));
    const keys = c.gtk_event_controller_key_new();
    c.gtk_event_controller_set_propagation_phase(@ptrCast(keys), c.GTK_PHASE_CAPTURE);
    _ = c.g_signal_connect_data(keys, "key-pressed", @ptrCast(&onBarKey), @ptrCast(state), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(app_window, @ptrCast(keys));
    return bar;
}

fn browserPane(win: *Window, browser: ?*BrowserView) ?*Pane {
    const bv = browser orelse return null;
    const bp = bv.pane orelse return null;
    for (win.panes.items) |pane| {
        if (pane == bp) return pane;
    }
    return null;
}

fn targetBrowser(win: *Window, target: ?*Pane) ?*BrowserView {
    const wanted = target orelse return null;
    for (win.panes.items) |pane| {
        if (pane == wanted) return BrowserView.fromPane(pane);
    }
    return null;
}

/// Per-item ctx: the window, the pane the menu was opened for and what
/// the row does to it.
const ItemCtx = struct {
    allocator: std.mem.Allocator,
    win: *Window,
    target_pane: ?*Pane,
    what: What,

    const What = union(enum) {
        cmd: Command,
        /// A bookmark's spec / a template's path, owned.
        bookmark: []u8,
        template: []u8,
        /// The templates are still being listed: the popover that waits.
        from_template,
    };

    fn free(user: ?*anyopaque) callconv(.c) void {
        const ctx = cast.userData(ItemCtx, user);
        switch (ctx.what) {
            .bookmark, .template => |s| ctx.allocator.free(s),
            else => {},
        }
        ctx.allocator.destroy(ctx);
    }
};

/// What the rows of one menu share while it is built.
const Builder = struct {
    root: *classicmenu.Root,
    allocator: std.mem.Allocator,
    win: *Window,
    target_pane: ?*Pane,
    view: ?*BrowserView,

    /// The row's context, owned by the menu. Takes `what`'s text.
    fn item(self: Builder, what: ItemCtx.What) ?*ItemCtx {
        const ctx = self.allocator.create(ItemCtx) catch {
            switch (what) {
                .bookmark, .template => |s| self.allocator.free(s),
                else => {},
            }
            return null;
        };
        ctx.* = .{ .allocator = self.allocator, .win = self.win, .target_pane = self.target_pane, .what = what };
        self.root.own(&ItemCtx.free, @ptrCast(ctx));
        return ctx;
    }

    fn command(self: Builder, m: classicmenu.Menu, cmd: Command) void {
        if (cmd == .new_document) return self.documents(m);
        // A submenu too, when there is a choice.
        if (cmd == .move_to_window) if (self.view) |view| return tabmove.addRow(m, view, view.currentTab());
        const ctx = self.item(.{ .cmd = cmd }) orelse return;
        commands.addRow(m, self.allocator, self.win, self.view, cmd, &onItem, @ptrCast(ctx));
    }

    /// Create New Document: the templates of the machine shown, then an
    /// empty file.
    fn documents(self: Builder, m: classicmenu.Menu) void {
        const icon: classicmenu.Icon = .{ .name = cmds.icon(.new_document).ptr };
        const view = self.view orelse return;
        const tab = view.currentTab() orelse return;
        if (!commands.available(view, .new_document))
            return m.itemIconEnabled(menu.DOCUMENTS_LABEL, icon, false, &onItem, null);
        const docs = m.submenuIcon(menu.DOCUMENTS_LABEL, icon);
        var sources: std.ArrayList([]u8) = .empty;
        defer menu.freeSources(self.allocator, &sources);
        if (!menu.templateSources(view, tab.hc, &sources)) {
            if (self.item(.from_template)) |ctx| docs.item(menu.FROM_TEMPLATE_LABEL, &onItem, @ptrCast(ctx));
        }
        for (sources.items) |source| {
            const owned = self.allocator.dupe(u8, source) catch break;
            const ctx = self.item(.{ .template = owned }) orelse break;
            menu.addTemplateRow(docs, source, &onItem, @ptrCast(ctx));
        }
        if (self.item(.{ .cmd = .new_document })) |ctx|
            docs.section().itemIcon(menu.EMPTY_DOCUMENT_LABEL, icon, &onItem, @ptrCast(ctx));
    }

    fn bookmarks(self: Builder, m: classicmenu.Menu) void {
        const view = self.view orelse return;
        const list = m.section();
        for (view.bookmarks.items, 0..) |spec, i| {
            var lz: [256]u8 = undefined;
            const owned = self.allocator.dupe(u8, spec) catch return;
            const ctx = self.item(.{ .bookmark = owned }) orelse return;
            list.itemIcon(classicmenu.escapeLabel(places_ui.bookmarkName(view, i), &lz), .{ .name = "sketerm-starred-symbolic" }, &onItem, @ptrCast(ctx));
        }
    }
};

fn onMenuButton(btn: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(BarCtx, user);
    const button: *c.GtkWidget = @ptrCast(@alignCast(btn));
    if (ctx.state.active_button == button) {
        closeActive(ctx.state, true);
        return;
    }
    switchMenu(ctx, button);
}

fn onBarMotion(_: *c.GtkEventControllerMotion, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
    const state = cast.userData(BarState, user);
    if (state.active_popover == null) return;
    switchAtPoint(state, .{ .x = @floatCast(x), .y = @floatCast(y) });
}

fn onPopoverMotion(controller: *c.GtkEventControllerMotion, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
    const state = cast.userData(BarState, user);
    const pop = c.gtk_event_controller_get_widget(@ptrCast(controller)) orelse return;
    const bar = state.bar orelse return;
    var source = c.graphene_point_t{ .x = @floatCast(x), .y = @floatCast(y) };
    var point: c.graphene_point_t = undefined;
    if (c.gtk_widget_compute_point(pop, bar, &source, &point) == 0) return;
    switchAtPoint(state, point);
}

fn switchAtPoint(state: *BarState, point: c.graphene_point_t) void {
    const bar = state.bar orelse return;
    var child = c.gtk_widget_get_first_child(bar);
    while (child) |button| : (child = c.gtk_widget_get_next_sibling(button)) {
        var bounds: c.graphene_rect_t = undefined;
        if (c.gtk_widget_compute_bounds(button, bar, &bounds) == 0 or
            !c.graphene_rect_contains_point(&bounds, &point)) continue;
        if (button == state.active_button) return;
        const data = c.g_object_get_data(@ptrCast(@alignCast(button)), "sketerm-fb-menubar-ctx") orelse return;
        switchMenu(@ptrCast(@alignCast(data)), button);
        return;
    }
}

fn onBarKey(_: *c.GtkEventControllerKey, keyval: c.guint, _: c.guint, _: c.GdkModifierType, user: ?*anyopaque) callconv(.c) c.gboolean {
    const state = cast.userData(BarState, user);
    if (keyval == c.GDK_KEY_F10) {
        if (state.active_popover != null) {
            closeActive(state, true);
        } else if (state.bar) |bar| if (c.gtk_widget_get_first_child(bar)) |first| {
            openButton(state, first, true);
        };
        return 1;
    }
    if (state.active_popover == null) return 0;
    switch (keyval) {
        c.GDK_KEY_Escape => closeActive(state, true),
        c.GDK_KEY_Left => switchAdjacent(state, false),
        c.GDK_KEY_Right => switchAdjacent(state, true),
        else => return 0,
    }
    return 1;
}

fn closeActive(state: *BarState, clear_target: bool) void {
    const button = state.active_button;
    const popover = state.active_popover;
    state.active_button = null;
    state.active_popover = null;
    if (clear_target) state.target_pane = null;
    if (button) |b| c.gtk_widget_unset_state_flags(b, c.GTK_STATE_FLAG_SELECTED);
    if (popover) |p| c.gtk_popover_popdown(@ptrCast(p));
}

fn switchMenu(ctx: *BarCtx, button: *c.GtkWidget) void {
    const had_menu = ctx.state.active_popover != null;
    // The pane used last, and never a folder of a tab that is not in front:
    // nobody sees what a Delete would act on there.
    if (!had_menu) ctx.state.target_pane = browserPane(ctx.win, winfaces.shownBrowser(ctx.win));
    closeActive(ctx.state, false);
    const pop = openMenu(@ptrCast(@alignCast(button)), ctx) orelse return;
    ctx.state.active_button = button;
    ctx.state.active_popover = pop;
    c.gtk_widget_set_state_flags(button, c.GTK_STATE_FLAG_SELECTED, 0);
    _ = c.g_signal_connect_data(pop, "closed", @ptrCast(&onMenuClosed), @ptrCast(ctx.state), null, c.G_CONNECT_DEFAULT);
    const motion = c.gtk_event_controller_motion_new();
    c.gtk_event_controller_set_propagation_phase(@ptrCast(motion), c.GTK_PHASE_CAPTURE);
    _ = c.g_signal_connect_data(motion, "motion", @ptrCast(&onPopoverMotion), @ptrCast(ctx.state), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(pop, @ptrCast(motion));
}

fn openButton(state: *BarState, button: *c.GtkWidget, focus_item: bool) void {
    const data = c.g_object_get_data(@ptrCast(@alignCast(button)), "sketerm-fb-menubar-ctx") orelse return;
    switchMenu(@ptrCast(@alignCast(data)), button);
    if (focus_item) {
        if (state.active_popover) |pop| focusFirstItem(pop);
    }
}

fn switchAdjacent(state: *BarState, forward: bool) void {
    const current = state.active_button orelse return;
    const bar = state.bar orelse return;
    const next = if (forward)
        c.gtk_widget_get_next_sibling(current) orelse c.gtk_widget_get_first_child(bar)
    else
        c.gtk_widget_get_prev_sibling(current) orelse c.gtk_widget_get_last_child(bar);
    if (next) |button| openButton(state, button, true);
}

fn focusFirstItem(pop: *c.GtkWidget) void {
    const scroll = c.gtk_popover_get_child(@ptrCast(pop)) orelse return;
    const box = classicmenu.scrollContent(scroll) orelse return;
    var child = c.gtk_widget_get_first_child(box);
    while (child) |row| : (child = c.gtk_widget_get_next_sibling(row)) {
        if (c.gtk_widget_get_visible(row) != 0 and c.gtk_widget_grab_focus(row) != 0) return;
    }
}

fn onMenuClosed(pop: *c.GtkPopover, user: ?*anyopaque) callconv(.c) void {
    const state = cast.userData(BarState, user);
    const widget: *c.GtkWidget = @ptrCast(@alignCast(pop));
    if (state.active_popover != widget) return;
    if (state.active_button) |button| c.gtk_widget_unset_state_flags(button, c.GTK_STATE_FLAG_SELECTED);
    state.active_button = null;
    state.active_popover = null;
    state.target_pane = null;
}

fn onBarDestroyed(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const state = cast.userData(BarState, user);
    closeActive(state, true);
    state.bar = null;
}

fn openMenu(btn: *c.GtkButton, ctx: *BarCtx) ?*c.GtkWidget {
    const win = ctx.win;
    const view = targetBrowser(win, ctx.state.target_pane);
    const root = (if (view) |v| v.newMenu() else classicmenu.Root.create(ctx.allocator)) orelse return null;
    const b = Builder{
        .root = root,
        .allocator = ctx.allocator,
        .win = win,
        .target_pane = ctx.state.target_pane,
        .view = view,
    };
    const m = root.top();
    for (MENUS) |entry| {
        if (entry.which != ctx.which) continue;
        for (entry.sections) |section| {
            const s = m.section();
            for (section) |cmd| b.command(s, cmd);
        }
    }
    switch (ctx.which) {
        .bookmarks => b.bookmarks(m),
        .help => {
            appmenu.appendHelp(m, ctx.allocator, @ptrCast(@alignCast(win.app_window)), .files);
            appmenu.appendRestart(m);
        },
        else => {},
    }
    // Under the button, classic menubar drop, but hanging from the bar: a
    // button that refuses the keyboard refuses it for all that hangs from it.
    const w: *c.GtkWidget = @ptrCast(@alignCast(btn));
    const bar = c.gtk_widget_get_parent(w) orelse w;
    var from = c.graphene_point_t{ .x = 0, .y = @floatFromInt(c.gtk_widget_get_height(w)) };
    var at = from;
    if (c.gtk_widget_compute_point(w, bar, &from, &at) == 0) return root.popupStyled(w, from.x, from.y, "sketerm-cm-menubar");
    return root.popupStyled(bar, at.x, at.y, "sketerm-cm-menubar");
}

/// Every row of the bar. The pane is looked up again: it can close
/// under an open menu (remote control, a session that ends).
fn onItem(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(ItemCtx, user orelse return);
    const view = targetBrowser(ctx.win, ctx.target_pane) orelse {
        if (ctx.what == .cmd) runInWindow(ctx.win, ctx.what.cmd);
        return;
    };
    switch (ctx.what) {
        .cmd => |cmd| commands.run(view, cmd),
        .bookmark => |spec| places_ui.openPlace(view, spec),
        .template => |source| if (view.currentTab()) |tab| @import("templates.zig").instantiate(view, tab, tab.root.path, source),
        .from_template => if (view.currentTab()) |tab| view.showTemplateMenu(tab),
    }
}

/// A command in a window with no file browser left (`needsNoBrowser`).
fn runInWindow(win: *Window, cmd: Command) void {
    const logActionError = @import("../window.zig").logActionError;
    switch (cmd) {
        .new_tab => win.newBrowserTabFrom(null, null) catch |err| logActionError("new_browser_tab", err),
        .new_window => _ = win.openFilesWindow(&.{}, null) catch |err| logActionError("new_files_window", err),
        .close_window => c.gtk_window_close(@ptrCast(win.app_window)),
        .preferences => win.openPrefs(),
        else => {},
    }
}

test "the menu bar holds every file command, each in one place" {
    for (0..cmds.COMMAND_COUNT) |i| {
        const cmd: Command = @enumFromInt(i);
        var seen: usize = 0;
        for (MENUS) |entry| {
            for (entry.sections) |section| seen += std.mem.count(Command, section, &.{cmd});
        }
        errdefer std.debug.print("{s} is in {d} menus\n", .{ @tagName(cmd), seen });
        try std.testing.expectEqual(@as(usize, 1), seen);
    }
}
