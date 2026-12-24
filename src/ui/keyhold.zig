//! What is typed while a dialog opens. An AdwDialog takes the keyboard from
//! its window at once and gives it to its own field two frames later. GTK
//! drops the keys in between, and on a busy machine two frames are long
//! enough for a whole "Ctrl+G, 3, Enter". `untilFocused` keeps them and puts
//! them back into GDK's queue, in order, once the dialog has the keyboard.
//!
//! Only for a dialog the user asked for and types into: a question that
//! comes up by itself must never be answered by an Enter meant for the
//! terminal under it.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");

/// Owned by the "event" connection of `keys`, so it goes with the controller,
/// also when the window goes first. The other two connections borrow it and
/// are cut in `free`.
const Hold = struct {
    allocator: std.mem.Allocator,
    root: *c.GtkWidget,
    dialog: *c.AdwDialog,
    keys: *c.GtkEventController,
    on_focus: c.gulong = 0,
    on_closed: c.gulong = 0,
    held: std.ArrayList(*c.GdkEvent) = .empty,
};

/// Call right after `adw_dialog_present`, with the field named by
/// `adw_dialog_set_focus`. A `gtk_widget_grab_focus` on it by the caller would
/// end the hold too early: the field takes no keys before it is mapped.
pub fn untilFocused(allocator: std.mem.Allocator, dialog: *c.AdwDialog) void {
    const root: *c.GtkWidget = @ptrCast(@alignCast(c.gtk_widget_get_root(@ptrCast(dialog)) orelse return));
    if (c.gtk_root_get_focus(@ptrCast(root)) != null) return;
    const keys = c.gtk_event_controller_legacy_new() orelse return;
    const hold = allocator.create(Hold) catch {
        c.g_object_unref(keys);
        return;
    };
    hold.* = .{ .allocator = allocator, .root = root, .dialog = @ptrCast(@alignCast(c.g_object_ref(dialog))), .keys = keys };
    c.gtk_event_controller_set_propagation_phase(keys, c.GTK_PHASE_CAPTURE);
    _ = c.g_signal_connect_data(keys, "event", @ptrCast(&onEvent), hold, @ptrCast(&free), c.G_CONNECT_DEFAULT);
    hold.on_focus = c.g_signal_connect_data(root, "notify::focus-widget", @ptrCast(&onFocus), hold, null, c.G_CONNECT_DEFAULT);
    hold.on_closed = c.g_signal_connect_data(dialog, "closed", @ptrCast(&onClosed), hold, null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(root, keys);
}

fn onEvent(_: *c.GtkEventController, event: *c.GdkEvent, user: ?*anyopaque) callconv(.c) c.gboolean {
    const hold = cast.userData(Hold, user);
    switch (c.gdk_event_get_event_type(event)) {
        c.GDK_KEY_PRESS, c.GDK_KEY_RELEASE => {},
        else => return 0,
    }
    hold.held.append(hold.allocator, event) catch return 0;
    _ = c.gdk_event_ref(event);
    return 1;
}

fn onFocus(root: *c.GtkRoot, _: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    if (c.gtk_root_get_focus(root) != null) release(cast.userData(Hold, user));
}

fn onClosed(_: *c.AdwDialog, user: ?*anyopaque) callconv(.c) void {
    release(cast.userData(Hold, user));
}

/// Frees `hold`.
fn release(hold: *Hold) void {
    const display = c.gtk_widget_get_display(hold.root);
    for (hold.held.items) |event| c.gdk_display_put_event(display, event);
    c.gtk_widget_remove_controller(hold.root, hold.keys);
}

fn free(user: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    const hold = cast.userData(Hold, user);
    disconnect(hold.root, hold.on_focus);
    disconnect(hold.dialog, hold.on_closed);
    for (hold.held.items) |event| c.gdk_event_unref(event);
    hold.held.deinit(hold.allocator);
    c.g_object_unref(hold.dialog);
    hold.allocator.destroy(hold);
}

/// A window that is going away has cut its connections before its controllers.
fn disconnect(object: anytype, id: c.gulong) void {
    if (id != 0 and c.g_signal_handler_is_connected(object, id) != 0) c.g_signal_handler_disconnect(object, id);
}
