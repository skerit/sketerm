//! Local pane chrome, independent of the face and its input lease.
const c = @import("../c.zig").c;
const Pane = @import("pane.zig").Pane;
const Window = @import("window.zig").Window;
const windowOf = @import("facehost.zig").windowOf;
const remote = @import("remotectl.zig");
const classicmenu = @import("browser/classicmenu.zig");

pub fn installDrag(label: *c.GtkWidget) void {
    c.gtk_widget_set_cursor_from_name(label, "grab");
    c.gtk_widget_set_tooltip_text(label, "Drag onto another pane to swap positions");
    const gesture = c.gtk_gesture_drag_new();
    _ = c.g_signal_connect_data(gesture, "drag-end", @ptrCast(&onDragEnd), null, null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(label, @ptrCast(gesture));
}

const Slot = struct {
    parent: *c.GtkPaned,
    start: bool,

    fn of(w: *c.GtkWidget) ?Slot {
        const p = c.gtk_widget_get_parent(w) orelse return null;
        if (c.g_type_check_instance_is_a(@ptrCast(p), c.gtk_paned_get_type()) == 0) return null;
        return .{ .parent = @ptrCast(p), .start = c.gtk_paned_get_start_child(@ptrCast(p)) == w };
    }

    fn set(self: Slot, w: ?*c.GtkWidget) void {
        if (self.start) c.gtk_paned_set_start_child(self.parent, w) else c.gtk_paned_set_end_child(self.parent, w);
    }
};

fn onDragEnd(gesture: *c.GtkGestureDrag, dx: f64, dy: f64, _: ?*anyopaque) callconv(.c) void {
    const event = c.gtk_event_controller_get_current_event(@ptrCast(gesture)) orelse return;
    switch (c.gdk_event_get_event_type(event)) {
        c.GDK_BUTTON_RELEASE, c.GDK_TOUCH_END => {},
        else => return,
    }
    const label = c.gtk_event_controller_get_widget(@ptrCast(gesture)) orelse return;
    const win = windowOf(label) orelse return;
    if (win.zoom.pane != null) return;
    var x: f64 = 0;
    var y: f64 = 0;
    if (c.gtk_gesture_drag_get_start_point(gesture, &x, &y) == 0) return;
    const end = c.graphene_point_t{ .x = @floatCast(x + dx), .y = @floatCast(y + dy) };
    const root: *c.GtkWidget = @ptrCast(win.app_window);
    var point: c.graphene_point_t = undefined;
    if (c.gtk_widget_compute_point(label, root, &end, &point) == 0) return;
    const picked = c.gtk_widget_pick(root, point.x, point.y, c.GTK_PICK_DEFAULT) orelse return;
    const a = win.paneForWidget(label) orelse return;
    const b = win.paneForWidget(picked) orelse return;
    if (a == b) return;
    const page = @import("window.zig").tabPageForPane(win, a) orelse return;
    const tree = Window.tabTreeOf(page) orelse return;
    const src = a.widget();
    const dest = b.widget();
    const first = Slot.of(src) orelse return;
    const second = Slot.of(dest) orelse return;
    tree.swapLeaves(a, b) catch return;
    _ = c.g_object_ref(src);
    defer c.g_object_unref(src);
    _ = c.g_object_ref(dest);
    defer c.g_object_unref(dest);
    first.set(null);
    second.set(null);
    first.set(dest);
    second.set(src);
    remote.focusPaneFace(a);
    @import("winlayout.zig").verifyAllTabs(win);
}

pub fn faceMenu(pane: *Pane, anchor: *c.GtkWidget, x: f64, y: f64) void {
    const root = classicmenu.Root.create(pane.allocator) orelse return;
    const m = root.top();
    const id: ?*anyopaque = @ptrFromInt(pane.id);
    m.itemIcon("Split Left / Right", .{ .name = "sketerm-split-left-right-symbolic" }, &Action(.horizontal).clicked, id);
    m.itemIcon("Split Top / Bottom", .{ .name = "sketerm-split-top-bottom-symbolic" }, &Action(.vertical).clicked, id);
    const group = @import("webgroup.zig").Group.fromPane(pane);
    m.itemIcon(if (group != null and group.?.watch != null) "Close Viewer" else "Close Pane", .{ .name = "window-close-symbolic" }, &Action(.close).clicked, id);
    _ = root.popup(anchor, x, y);
}

const Verb = enum { horizontal, vertical, close };
fn Action(comptime verb: Verb) type {
    return struct {
        fn clicked(_: *c.GtkButton, id: ?*anyopaque) callconv(.c) void {
            // Reparenting or closing destroys the open popover. Let its
            // activation finish, then resolve the live pane, never focus.
            _ = c.g_idle_add(&run, id);
        }
        fn run(id: ?*anyopaque) callconv(.c) c.gboolean {
            const app: ?*c.GtkApplication = @ptrCast(@alignCast(c.g_application_get_default()));
            const ref = remote.windowForPane(app, @intCast(@intFromPtr(id))) orelse return 0;
            switch (verb) {
                .close => ref.win.closePane(ref.pane),
                .horizontal, .vertical => ref.win.splitPane(ref.pane, if (verb == .horizontal) c.GTK_ORIENTATION_HORIZONTAL else c.GTK_ORIENTATION_VERTICAL) catch |err| @import("window.zig").logActionError("split pane", err),
            }
            return 0;
        }
    };
}
