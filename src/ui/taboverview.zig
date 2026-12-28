//! The overview of a window's tabs, which knows of them only while it shows.
//!
//! libadwaita keeps a card for each tab from the start, with its title, its
//! tooltip and a picture of the page, and all of that follows the tab out of
//! sight too: with a dozen assistants that change their title every second it
//! was most of what such a change cost. So the overview gets the tabs when it
//! opens, and gives them back once the animation of closing is over.

const std = @import("std");
const c = @import("../c.zig").c;

/// `child`, which has `view` in it, in an overview that `open` opens.
pub fn create(child: *c.GtkWidget) *c.AdwTabOverview {
    const overview: *c.AdwTabOverview = @ptrCast(c.adw_tab_overview_new());
    c.adw_tab_overview_set_child(overview, child);
    // It has no signal for the end of its animation. What it does then is hide its cards.
    var part = c.gtk_widget_get_first_child(@ptrCast(@alignCast(overview)));
    while (part != null) : (part = c.gtk_widget_get_next_sibling(part)) {
        if (c.gtk_widget_is_ancestor(child, part) != 0) continue;
        _ = c.g_signal_connect_object(part, "unmap", @ptrCast(&onHidden), overview, c.G_CONNECT_DEFAULT);
    }
    return overview;
}

pub fn open(overview: *c.AdwTabOverview, view: *c.AdwTabView) void {
    if (c.adw_tab_view_get_n_pages(view) == 0) return;
    c.adw_tab_overview_set_view(overview, view);
    c.adw_tab_overview_set_open(overview, 1);
}

fn onHidden(_: ?*c.GtkWidget, overview: ?*c.AdwTabOverview) callconv(.c) void {
    // It is in the middle of closing, and needs its view for that.
    _ = c.g_idle_add_full(c.G_PRIORITY_DEFAULT_IDLE, @ptrCast(&onClosed), c.g_object_ref(@ptrCast(overview)), c.g_object_unref);
}

fn onClosed(user: ?*anyopaque) callconv(.c) c.gboolean {
    const overview: *c.AdwTabOverview = @ptrCast(@alignCast(user));
    // Opened again, or out of sight because its window is.
    if (c.adw_tab_overview_get_open(overview) == 0) c.adw_tab_overview_set_view(overview, null);
    return c.G_SOURCE_REMOVE;
}

/// How many labels below `widget` say `text`: how often a title is laid out.
fn labels(widget: *c.GtkWidget, text: [:0]const u8) usize {
    var n: usize = 0;
    if (c.g_type_check_instance_is_a(@ptrCast(@alignCast(widget)), c.gtk_label_get_type()) != 0) {
        if (std.mem.eql(u8, std.mem.span(c.gtk_label_get_text(@ptrCast(widget))), text)) n += 1;
    }
    var child = c.gtk_widget_get_first_child(widget);
    while (child) |w| : (child = c.gtk_widget_get_next_sibling(w)) n += labels(w, text);
    return n;
}

test "a closed overview is told of no title, and an open one has them all" {
    const opt_in = c.getenv("SKETERM_TEST_TAB_ACTIVITY") orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, std.mem.span(opt_in), "1")) return error.SkipZigTest;
    const t = std.testing;
    const clock = @import("../util/clock.zig");
    try t.expect(c.gtk_init_check() != 0);
    c.adw_init();
    const window = c.gtk_window_new().?;
    defer c.gtk_window_destroy(@ptrCast(window));
    const view: *c.AdwTabView = @ptrCast(c.adw_tab_view_new());
    for (0..3) |_| _ = c.adw_tab_view_append(view, c.gtk_entry_new());
    const page = c.adw_tab_view_get_nth_page(view, 1);
    const overview = create(@ptrCast(@alignCast(view)));
    c.gtk_window_set_child(@ptrCast(window), @ptrCast(@alignCast(overview)));
    c.gtk_window_present(@ptrCast(window));

    const whole: *c.GtkWidget = @ptrCast(@alignCast(overview));
    const Wait = struct {
        fn until(o: *c.AdwTabOverview, has_view: bool) !void {
            const end = clock.nowMs() + 10_000;
            while ((c.adw_tab_overview_get_view(o) != null) != has_view) {
                if (clock.nowMs() > end) return error.TimedOut;
                _ = c.g_main_context_iteration(null, 1);
            }
        }
    };
    for ([_][:0]const u8{ "first", "second" }) |title| {
        c.adw_tab_page_set_title(page, title.ptr);
        try t.expectEqual(@as(usize, 0), labels(whole, title));
        open(overview, view);
        try t.expect(c.adw_tab_overview_get_open(overview) != 0);
        try t.expectEqual(@as(usize, 1), labels(whole, title));
        c.adw_tab_page_set_title(page, "while it is open");
        try t.expectEqual(@as(usize, 1), labels(whole, "while it is open"));
        c.adw_tab_overview_set_open(overview, 0);
        // The way back takes its time, in which every tab stays.
        try t.expectEqual(view, c.adw_tab_overview_get_view(overview));
        try Wait.until(overview, false);
        try t.expectEqual(@as(c_int, 3), c.adw_tab_view_get_n_pages(view));
    }
    // One that is closed and opened at once has not lost them.
    open(overview, view);
    c.adw_tab_overview_set_open(overview, 0);
    open(overview, view);
    const end = clock.nowMs() + 800;
    while (clock.nowMs() < end) _ = c.g_main_context_iteration(null, 0);
    try t.expectEqual(view, c.adw_tab_overview_get_view(overview));
}
