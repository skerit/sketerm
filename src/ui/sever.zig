//! Cuts widgets off from the Zig data their signal handlers were given.
//!
//! A face or a tab is often closed by a key or a click inside it. GTK holds
//! every widget from the target up until that event is dealt with, so the
//! widgets are disposed AFTER the close has freed what was behind them, and
//! while they go they still report: another page, an unbound row, a selection
//! that is lost, a popover that closed. `tree` is the second mechanism of
//! "Memory ownership" (CLAUDE.md) for a whole face: call it where the face
//! goes, while its widgets live, and add no list of handlers to cut.

const c = @import("../c.zig").c;

/// Disconnect every handler whose data is one of `owners` from `root` and all
/// that is below it. A context of its own, with a destroy notify, stays.
pub fn tree(root: *c.GtkWidget, owners: []const *anyopaque) void {
    treeBut(root, null, owners);
}

/// `tree`, except for what is below `done`: a folder with 50,000 files shown
/// as icons is not worth a second walk.
pub fn treeBut(root: *c.GtkWidget, done: ?*c.GtkWidget, owners: []const *anyopaque) void {
    object(root, owners);
    const controllers = c.gtk_widget_observe_controllers(root);
    defer c.g_object_unref(@ptrCast(controllers));
    items(@ptrCast(controllers), owners);
    if (isA(root, c.gtk_scrolled_window_get_type())) {
        object(c.gtk_scrolled_window_get_hadjustment(@ptrCast(root)), owners);
        object(c.gtk_scrolled_window_get_vadjustment(@ptrCast(root)), owners);
    } else if (isA(root, c.gtk_column_view_get_type())) {
        const view: *c.GtkColumnView = @ptrCast(root);
        object(c.gtk_column_view_get_model(view), owners);
        object(c.gtk_column_view_get_sorter(view), owners);
        object(c.gtk_column_view_get_row_factory(view), owners);
        items(c.gtk_column_view_get_columns(view), owners);
    }
    if (root == done) return;
    var child = c.gtk_widget_get_first_child(root);
    while (child) |widget| : (child = c.gtk_widget_get_next_sibling(widget)) treeBut(widget, done, owners);
}

fn items(list: ?*c.GListModel, owners: []const *anyopaque) void {
    for (0..c.g_list_model_get_n_items(list)) |i| {
        const item = c.g_list_model_get_item(list, @intCast(i)) orelse continue;
        defer c.g_object_unref(item);
        object(item, owners);
    }
}

fn object(instance: ?*anyopaque, owners: []const *anyopaque) void {
    const it = instance orelse return;
    for (owners) |owner| _ = c.g_signal_handlers_disconnect_matched(it, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, owner);
}

fn isA(widget: *c.GtkWidget, kind: c.GType) bool {
    return c.g_type_check_instance_is_a(@ptrCast(widget), kind) != 0;
}
