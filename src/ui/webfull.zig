//! A page that has the whole screen: a video the page itself put on full
//! screen, or the browser with its bars out of the way (F11).
//!
//! The page is not moved to another window, which would take its view
//! apart. The window goes full screen, and everything between its edge and
//! the page is hidden: the bars of the window, the sidebar, the panes beside
//! it, the page's own toolbar. All of it comes back when this ends.
//!
//! A page that wants the screen gets it, as in every browser, and the user
//! is told whose page it is and how to leave: one that draws a browser of
//! its own must not be believed. Escape is then the browser's, not the
//! page's. Under F11 the page keeps Escape, and the bars show while the
//! pointer is at the top.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const clock = @import("../util/clock.zig");
const proto = @import("../web/protocol.zig");
const urlhost = @import("../web/urlhost.zig");
const webgroup = @import("webgroup.zig");
const winmod = @import("window.zig");
const Window = winmod.Window;
const WebFace = @import("webface.zig").WebFace;

pub const State = struct {
    /// Whose page it is; null when no page has the screen.
    face: ?*WebFace = null,
    /// The page asked for it.
    by_page: bool = false,
    /// F11 did.
    by_user: bool = false,
    /// The window was full screen before, and stays so after.
    was_full: bool = false,
    /// When we last took the window out of it. GTK reports full screen until
    /// the desktop answers, and a second one may begin before that.
    left_ms: i64 = 0,
    /// What was visible around the page, each with a reference.
    hidden: std.ArrayList(*c.GtkWidget) = .empty,
    notify_id: c.gulong = 0,
    motion: ?*c.GtkEventController = null,
    peeking: bool = false,
};

/// How far down the pointer may go before the bars leave again.
const PEEK_KEEP: f64 = 140;
/// The longest the desktop may take to shrink the window again.
const LEAVE_MS: i64 = 2_000;

/// The page put something on full screen, or took it back.
pub fn pageChanged(face: *WebFace, on: bool) void {
    const win = face.ownerWindow() orelse return;
    const s = &win.page_full;
    if (!on) {
        if (s.face != face or !s.by_page) return;
        s.by_page = false;
        if (!s.by_user) end(win);
        return;
    }
    // A page in the back has no say about the screen.
    if (!face.on_screen or (s.face != null and s.face != face)) return face.leavePageFull();
    s.by_page = true;
    begin(win, face);
    peek(win, false);
    var buf: [320]u8 = undefined;
    const host = urlhost.hostOf(face.url orelse "", urlhost.site);
    const who = if (host.len != 0) host else "This page";
    winmod.showToast(win, std.fmt.bufPrint(&buf, "{s} is now full screen. Press Escape to leave.", .{who}) catch "Press Escape to leave full screen.");
}

/// F11: a page that has the screen gives it back first.
pub fn toggle(face: *WebFace) void {
    const win = face.ownerWindow() orelse return;
    const s = &win.page_full;
    if (s.by_page) return face.leavePageFull();
    if (s.by_user) {
        s.by_user = false;
        return end(win);
    }
    s.by_user = true;
    begin(win, face);
}

pub fn isOn(face: *const WebFace) bool {
    const win = @constCast(face).ownerWindow() orelse return false;
    return win.page_full.face == face;
}

/// Escape, before the page hears of it.
/// @return whether it was for us.
pub fn escape(face: *WebFace) bool {
    const win = face.ownerWindow() orelse return false;
    if (win.page_full.face != face or !win.page_full.by_page) return false;
    face.leavePageFull();
    return true;
}

/// The address bar is asked for: the bars come, and stay while it is used.
pub fn showBars(face: *WebFace) void {
    const win = face.ownerWindow() orelse return;
    if (win.page_full.face == face and !win.page_full.by_page) peek(win, true);
}

/// `face` leaves the screen or is gone: its window gets its bars back.
pub fn drop(face: *WebFace) void {
    const win = face.ownerWindow() orelse return;
    if (win.page_full.face != face) return;
    if (win.page_full.by_page) face.leavePageFull();
    win.page_full.by_page = false;
    win.page_full.by_user = false;
    end(win);
}

fn begin(win: *Window, face: *WebFace) void {
    const s = &win.page_full;
    if (s.face != null) return;
    s.face = face;
    s.was_full = c.gtk_window_is_fullscreen(@ptrCast(win.app_window)) != 0 and clock.nowMs() - s.left_ms > LEAVE_MS;
    c.adw_toolbar_view_set_reveal_top_bars(@ptrCast(@alignCast(win.toolbar_view)), 0);
    c.adw_toolbar_view_set_reveal_bottom_bars(@ptrCast(@alignCast(win.toolbar_view)), 0);
    hideAround(win, face);
    _ = c.gtk_widget_grab_focus(face.view_area);
    if (!s.was_full) c.gtk_window_fullscreen(@ptrCast(win.app_window));
    s.notify_id = c.g_signal_connect_data(@ptrCast(win.app_window), "notify::fullscreened", @ptrCast(&onFullscreened), @ptrCast(win), null, c.G_CONNECT_DEFAULT);
    const motion = c.gtk_event_controller_motion_new();
    c.gtk_event_controller_set_propagation_phase(motion, c.GTK_PHASE_CAPTURE);
    _ = c.g_signal_connect_data(motion, "motion", @ptrCast(&onMotion), @ptrCast(win), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(@ptrCast(win.app_window), motion);
    s.motion = motion;
}

/// Hide every visible sibling on the way from the page up to the window's
/// bars. In a box or a split they take room from it; in an overlay they are
/// on top of it, a message or a menu, and stay.
fn hideAround(win: *Window, face: *WebFace) void {
    var w: *c.GtkWidget = face.view_area;
    while (true) {
        const parent = c.gtk_widget_get_parent(w) orelse break;
        if (parent == @as(*c.GtkWidget, @ptrCast(@alignCast(win.toolbar_view)))) break;
        if (isA(parent, c.gtk_box_get_type()) or isA(parent, c.gtk_paned_get_type())) {
            var child = c.gtk_widget_get_first_child(parent);
            while (child) |sibling| : (child = c.gtk_widget_get_next_sibling(sibling)) {
                if (sibling == w or c.gtk_widget_get_visible(sibling) == 0) continue;
                win.page_full.hidden.append(win.allocator, sibling) catch continue;
                _ = c.g_object_ref(sibling);
                c.gtk_widget_set_visible(sibling, 0);
            }
        }
        // The strip of a browser with several pages is a part of the notebook.
        if (isA(parent, c.gtk_notebook_get_type())) c.gtk_notebook_set_show_tabs(@ptrCast(parent), 0);
        w = parent;
    }
}

fn isA(widget: *c.GtkWidget, gtype: c.GType) bool {
    return c.g_type_check_instance_is_a(@ptrCast(@alignCast(widget)), gtype) != 0;
}

fn end(win: *Window) void {
    const s = &win.page_full;
    const face = s.face orelse return;
    s.face = null;
    s.peeking = false;
    if (s.notify_id != 0) c.g_signal_handler_disconnect(@ptrCast(win.app_window), s.notify_id);
    s.notify_id = 0;
    if (s.motion) |m| c.gtk_widget_remove_controller(@ptrCast(win.app_window), m);
    s.motion = null;
    for (s.hidden.items) |w| {
        c.gtk_widget_set_visible(w, 1);
        c.g_object_unref(w);
    }
    s.hidden.clearRetainingCapacity();
    c.adw_toolbar_view_set_reveal_top_bars(@ptrCast(@alignCast(win.toolbar_view)), 1);
    c.adw_toolbar_view_set_reveal_bottom_bars(@ptrCast(@alignCast(win.toolbar_view)), 1);
    if (!s.was_full) {
        c.gtk_window_unfullscreen(@ptrCast(win.app_window));
        s.left_ms = clock.nowMs();
    }
    if (!face.widgets_dead) if (face.group()) |g| g.refreshChrome();
}

/// The window goes away, maybe with a page on the screen: there is nothing
/// to put back. While its widgets still live, but when the program quits
/// `detachWindowSignals` has been here first.
pub fn sever(win: *Window) void {
    const s = &win.page_full;
    if (s.notify_id != 0 and c.g_signal_handler_is_connected(@ptrCast(win.app_window), s.notify_id) != 0)
        c.g_signal_handler_disconnect(@ptrCast(win.app_window), s.notify_id);
    for (s.hidden.items) |w| c.g_object_unref(w);
    s.hidden.deinit(win.allocator);
    s.* = .{};
}

/// The desktop took the window out of full screen: the page follows.
fn onFullscreened(_: *c.GObject, _: *c.GParamSpec, user: ?*anyopaque) callconv(.c) void {
    const win = cast.userData(Window, user);
    if (c.gtk_window_is_fullscreen(@ptrCast(win.app_window)) != 0) return;
    if (win.page_full.face) |face| drop(face);
}

fn onMotion(_: *c.GtkEventControllerMotion, _: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
    const win = cast.userData(Window, user);
    const s = &win.page_full;
    const face = s.face orelse return;
    if (s.by_page) return;
    if (y <= 1) return peek(win, true);
    if (s.peeking and y > PEEK_KEEP and !face.addressFocused()) peek(win, false);
}

fn peek(win: *Window, on: bool) void {
    const s = &win.page_full;
    const face = s.face orelse return;
    if (s.peeking == on) return;
    s.peeking = on;
    c.adw_toolbar_view_set_reveal_top_bars(@ptrCast(@alignCast(win.toolbar_view)), @intFromBool(on));
    c.gtk_widget_set_visible(face.bar, @intFromBool(on));
}
