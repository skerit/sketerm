//! The terminal window's headerbar hamburger.
//!
//! Every row is an `action.zig` verb, worded by `menu.labelFor` /
//! `menu.iconFor` (the pane context menu's spec) and run through
//! `window.dispatchAction`, the same path a keybind or a right-click
//! row takes. Nothing is re-implemented here: this file decides WHICH
//! verbs make sense window-level and nothing else, so a relabelled or
//! rewired verb moves in both menus at once.
//!
//! The rows are built fresh per open (sensitivity depends on the
//! focused pane's session), the classicmenu way.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const classicmenu = @import("browser/classicmenu.zig");
const appmenu = @import("appmenu.zig");
const input = @import("input.zig");
const menu = @import("menu.zig");
const Action = @import("action.zig").Action;
const winmod = @import("window.zig");
const Window = winmod.Window;

/// One row: the verb, and the window to run it on. Owned by the menu
/// Root (mechanism 1 — the popover frees it), never by the row.
const RowCtx = struct {
    allocator: std.mem.Allocator,
    win: *Window,
    action: Action,
};

fn onRow(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(RowCtx, user);
    winmod.dispatchAction(ctx.win, ctx.action);
}

/// Append one spec row. `enabled = false` greys it out rather than
/// hiding it, so the menu still shows what this window CAN do.
fn row(m: classicmenu.Menu, win: *Window, comptime action: Action, enabled: bool) void {
    const ctx = win.allocator.create(RowCtx) catch return;
    ctx.* = .{ .allocator = win.allocator, .win = win, .action = action };
    m.root.own(cast.destroyCtx(RowCtx), @ptrCast(ctx));
    const key = input.actionKey(win.allocator, win.bindings.items, action);
    defer if (key) |k| win.allocator.free(k);
    m.row(.{
        .label = menu.labelFor(action),
        .icon = .{ .name = menu.iconFor(action) },
        .key = if (key) |k| k.ptr else null,
        .enabled = enabled,
    }, &onRow, @ptrCast(ctx));
}

fn onPreferences(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    winmod.dispatchAction(cast.userData(Window, user), .prefs_open);
}

/// A submenu of the pane menu, under the same name and icon.
fn submenu(m: classicmenu.Menu, comptime label: [:0]const u8) classicmenu.Menu {
    return m.submenuIcon(label, .{ .name = menu.submenuIconFor(label) });
}

/// Build and pop the window menu under `anchor`. It has to fit a window
/// of the default size without scrolling, so what is used less stands in
/// a submenu.
pub fn show(win: *Window, anchor: *c.GtkWidget) void {
    const root = classicmenu.Root.create(win.allocator) orelse return;
    const m = root.top();

    const pane = win.focusedPane();
    // A durable session survives its pane closing; a plain local shell
    // tab is GUI-owned and ephemeral, so detach/rename/kill would be
    // meaningless on it. Same rule the pane menu's pre-popup applies.
    const durable = if (pane) |p|
        (if (p.terminal.remote) |r| !r.ephemeral else false)
    else
        false;
    const has_pane = pane != null;

    row(m, win, .new_tab, true);
    row(m, win, .new_tab_as_profile, true);
    row(m, win, .close_tab, has_pane);
    const tab = submenu(m, "Tab");
    row(tab, win, .duplicate_tab, has_pane);
    row(tab, win, .rename_tab, has_pane);
    // Tree-style tabs. The sidebar toggle works with no pane at all;
    // collapse/expand act on the selected tab, so they follow it.
    const tree = tab.section();
    row(tree, win, .toggle_tab_sidebar, true);
    row(tree, win, .tab_collapse, has_pane);
    row(tree, win, .tab_expand, has_pane);
    row(tree, win, .tab_tree_next, has_pane);
    row(tree, win, .tab_tree_prev, has_pane);

    const panes = m.section();
    row(panes, win, .split_h, has_pane);
    row(panes, win, .split_v, has_pane);
    row(panes, win, .close_pane, has_pane);
    const this = submenu(panes, "Pane");
    row(this, win, .zoom_pane, has_pane);
    row(this, win, .apply_profile, has_pane);

    const rest = m.section();
    row(rest, win, .app_windows, true);
    const session = submenu(rest, "Session");
    row(session, win, .mux_detach, durable);
    row(session, win, .mux_rename, durable);
    row(session, win, .mux_kill, durable);
    // Saved panels: the user's own way back to what an assistant stored.
    const panels = submenu(rest, "Panels");
    row(panels, win, .panel_open, has_pane);
    row(panels, win, .panel_open_window, has_pane);
    // The browser's own managers: window-level, no pane needed.
    const browser = submenu(rest, "Browser");
    row(browser, win, .web_extensions, true);
    row(browser, win, .web_userscripts, true);
    row(browser, win, .web_filter_lists, true);

    const tail = m.section();
    appmenu.appendPreferences(tail, win.allocator, .{
        .bindings = win.bindings.items,
        .open = &onPreferences,
        .ctx = @ptrCast(win),
    });
    const help = appmenu.appendHelpFolded(tail, win.allocator, @ptrCast(@alignCast(win.app_window)), .terminal);
    row(help, win, .welcome_open, true);

    _ = appmenu.popupUnder(root, anchor);
}

/// The button itself is the anchor, so nothing has to remember it.
fn onBurgerClicked(btn: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    show(cast.userData(Window, user), @ptrCast(@alignCast(btn)));
}

/// Where the button hangs on its window, for `buttonCenter`.
const BUTTON_KEY = "sketerm-main-menu";

/// The headerbar button itself. Packed by the caller so it lands
/// end-most, next to the tab-overview button. `window` is `win`'s own:
/// the headerbar is built before `win.app_window` is set.
pub fn button(win: *Window, window: *c.GtkWidget) *c.GtkWidget {
    const btn = c.gtk_button_new_from_icon_name("open-menu-symbolic").?;
    c.gtk_widget_set_tooltip_text(btn, "Main Menu");
    // The rows act on the focused pane. A click that took the focus to
    // this button left no pane focused, and nearly every row greyed out.
    c.gtk_widget_set_focus_on_click(btn, 0);
    c.g_object_set_data(@ptrCast(window), BUTTON_KEY, @ptrCast(btn));
    _ = c.g_signal_connect_data(btn, "clicked", @ptrCast(&onBurgerClicked), @ptrCast(win), null, c.G_CONNECT_DEFAULT);
    return btn;
}

/// The button's centre in the window surface's coordinates, for a rig
/// that clicks it as a user does; null in a window without one.
pub fn buttonCenter(win: *Window) ?c.graphene_point_t {
    const btn = c.g_object_get_data(@ptrCast(win.app_window), BUTTON_KEY) orelse return null;
    return @import("winlayout.zig").surfaceCenter(@ptrCast(@alignCast(btn)));
}
