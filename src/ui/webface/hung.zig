//! A page that does not answer any more (capability "page-hung"): a strip
//! above it offers to stop it or to wait. Split out of `webface.zig` like the
//! other questions; the helper side is `src/web/cefhost/hung.zig`.
//!
//! Stop ends the script that hangs, and the page stays. The helper ends the
//! page's process where that does not help; the page is a crashed one then,
//! with a message of its own and Reload to bring it back. Other tabs of the
//! same site can share that process and end with it.

const c = @import("../../c.zig").c;
const cast = @import("../../util/cast.zig");
const proto = @import("../../web/protocol.zig");
const WebFace = @import("../webface.zig").WebFace;

pub const State = struct {
    bar: *c.GtkWidget = undefined,
    /// The user ended the page: what follows is no crash.
    stopped: bool = false,
};

/// Build the hidden strip into the face's root box.
pub fn build(self: *WebFace) void {
    const bar = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8);
    self.hung.bar = bar;
    c.gtk_widget_add_css_class(bar, "sketerm-web-fedcm");
    const label = c.gtk_label_new("This page is not responding.");
    c.gtk_label_set_wrap(@ptrCast(label), 1);
    c.gtk_label_set_xalign(@ptrCast(label), 0);
    c.gtk_widget_set_hexpand(label, 1);
    c.gtk_box_append(@ptrCast(bar), label);
    inline for (.{ .{ "Wait", &onWait }, .{ "Stop", &onStop } }) |spec| {
        const btn = c.gtk_button_new_with_label(spec[0]);
        _ = c.g_signal_connect_data(@ptrCast(btn), "clicked", @ptrCast(spec[1]), self, null, 0);
        self.track(btn);
        c.gtk_box_append(@ptrCast(bar), btn);
    }
    c.gtk_widget_set_visible(bar, 0);
    c.gtk_box_append(@ptrCast(self.root_box), bar);
}

pub fn onPageHung(self: *WebFace, hung: bool) void {
    self.hung.stopped = false;
    if (!self.widgets_dead) c.gtk_widget_set_visible(self.hung.bar, @intFromBool(hung));
}

/// The page or its helper is gone, or another page is there.
pub fn clearHung(self: *WebFace) void {
    self.hung.stopped = false;
    if (!self.widgets_dead) c.gtk_widget_set_visible(self.hung.bar, 0);
}

fn answer(self: *WebFace, stop: bool) void {
    if (!self.cl.has(.page_hung)) return;
    if (!self.widgets_dead) c.gtk_widget_set_visible(self.hung.bar, 0);
    self.hung.stopped = stop;
    self.cl.post(proto.PageHungAnswer{ .view = self.view, .stop = @intFromBool(stop) });
}

fn onWait(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    answer(cast.userData(WebFace, user), false);
}

fn onStop(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    answer(cast.userData(WebFace, user), true);
}
