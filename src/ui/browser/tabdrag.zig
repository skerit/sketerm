//! A folder tab on its way with the pointer: to another place in its row, into
//! another window of this program, or out to a window of its own.
//!
//! What is dragged is `carry`, never what the drop hands over: it forgets a tab
//! that closes on the way (`forget`). Windows of another Sketerm program see
//! only a name (`FOREIGN_MIME`) and turn the tab down.
//!
//! No desktop but GNOME's takes a tab that is let go outside every window: the
//! others call the drag off, as they do after Escape and over a window that
//! wants nothing. `tabmoves.becomesWindow` tells these apart, by what KWin
//! says besides and elsewhere by Escape coming up.

const std = @import("std");
const c = @import("../../c.zig").c;
const cast = @import("../../util/cast.zig");
const nowMs = @import("../../util/clock.zig").nowMs;
const cssutil = @import("../cssutil.zig");
const tabmoves = @import("../../filebrowser/tabmoves.zig");
const tabmove = @import("tabmove.zig");
const BTab = @import("types.zig").BTab;
const BrowserView = @import("view.zig").BrowserView;

const FOREIGN_MIME = "application/x-sketerm-folder-tab";
/// GNOME Shell takes a drag of this type on its desktop.
const DESKTOP_MIME = "application/x-rootwindow-drop";
/// Firefox's name for a tab. Plasma's desktop takes every drag but this one,
/// which it leaves alone so that Firefox can open a window for it.
const BROWSER_MIME = "application/x-moz-tabbrowser-tab";
const FOREIGN_NOTE = "This tab belongs to another Sketerm program and cannot move here";

/// How long a called-off drag waits for Escape to come up: the desktop keeps
/// the press to itself.
const ESCAPE_MS = 250;

const LANDING_CLASS = "sketerm-fb-landing";
const BEFORE_CLASS = "sketerm-fb-tab-before";
const AFTER_CLASS = "sketerm-fb-tab-after";

const Carry = struct {
    /// Null once it closed.
    tab: ?*BTab,
    /// Where its list was scrolled to, across and down.
    place: [2]f64 = .{ 0, 0 },
    /// One of our windows took it.
    landed: bool = false,
    end: tabmoves.End = .{ .how = .finished },
    /// Which of our windows the pointer is over, and when it left the last.
    over: ?*c.GtkWidget = null,
    left_at: ?i64 = null,
    wait: c.guint = 0,
};
var carry: ?Carry = null;
var watches: std.ArrayList(Watch) = .empty;
var marked: ?struct { widget: *c.GtkWidget, class: [*:0]const u8 } = null;
var tab_type: c.GType = 0;

/// Owned references: a window can close under the drag.
const Watch = struct {
    window: *c.GtkWidget,
    motion: *c.GtkEventController,
    keys: *c.GtkEventController,
};

/// Whether a folder tab is on its way, or what became of it still open.
pub fn underway() bool {
    return carry != null;
}

/// `tab` is going away.
pub fn forget(tab: *BTab) void {
    if (carry) |*it| if (it.tab == tab) {
        it.tab = null;
    };
}

// ── the tab ──────────────────────────────────────────────────────

/// Let `tab` be dragged by its place in the row, which is new after a move.
pub fn install(tab: *BTab) void {
    const whole = tab.view.tabhost.tabOf(tab.page) orelse return;
    const source = c.gtk_drag_source_new();
    // Copy is what another program is offered, so that it can refuse.
    c.gtk_drag_source_set_actions(source, c.GDK_ACTION_MOVE | c.GDK_ACTION_COPY);
    _ = c.g_signal_connect_data(source, "prepare", @ptrCast(&onPrepare), @ptrCast(tab), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(source, "drag-begin", @ptrCast(&onBegin), @ptrCast(tab), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(source, "drag-cancel", @ptrCast(&onCancel), null, null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(source, "drag-end", @ptrCast(&onEnd), null, null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(whole, @ptrCast(source));
}

fn onPrepare(source: *c.GtkDragSource, x: f64, y: f64, user: ?*anyopaque) callconv(.c) ?*c.GdkContentProvider {
    const tab = cast.userData(BTab, user);
    if (!tabmove.movable(tab)) return null;
    const whole = c.gtk_event_controller_get_widget(@ptrCast(source));
    if (portrait(whole)) |picture| {
        c.gtk_drag_source_set_icon(source, picture, @intFromFloat(x), @intFromFloat(y));
        c.g_object_unref(@ptrCast(picture));
    }
    var value: c.GValue = std.mem.zeroes(c.GValue);
    _ = c.g_value_init(&value, tabType());
    defer c.g_value_unset(&value);
    c.g_value_set_pointer(&value, @ptrCast(tab));
    var parts = [_]?*c.GdkContentProvider{ c.gdk_content_provider_new_for_value(&value), named(FOREIGN_MIME), named(DESKTOP_MIME), named(BROWSER_MIME) };
    return c.gdk_content_provider_new_union(@ptrCast(&parts), parts.len);
}

/// The tab as it looks now, on its window's colour: a live picture of it would
/// have the marks of the row too, and what lies below would show through.
fn portrait(whole: *c.GtkWidget) ?*c.GdkPaintable {
    const live = c.gtk_widget_paintable_new(whole) orelse return null;
    defer c.g_object_unref(@ptrCast(live));
    const w: f64 = @floatFromInt(c.gtk_widget_get_width(whole));
    const h: f64 = @floatFromInt(c.gtk_widget_get_height(whole));
    const shot = c.gtk_snapshot_new();
    if (c.gtk_widget_get_root(whole)) |root|
        c.gtk_snapshot_render_background(shot, c.gtk_widget_get_style_context(@ptrCast(@alignCast(root))), 0, 0, w, h);
    c.gdk_paintable_snapshot(live, @ptrCast(shot), w, h);
    return c.gtk_snapshot_free_to_paintable(shot, null);
}

fn named(mime: [*:0]const u8) ?*c.GdkContentProvider {
    const bytes = c.g_bytes_new_static("tab", 3);
    defer c.g_bytes_unref(bytes);
    return c.gdk_content_provider_new_for_bytes(mime, bytes);
}

/// The type a folder tab is dragged as, inside this program only.
fn tabType() c.GType {
    if (tab_type == 0) tab_type = c.g_pointer_type_register_static("SketermFolderTab");
    return tab_type;
}

fn onBegin(_: *c.GtkDragSource, drag: *c.GdkDrag, user: ?*anyopaque) callconv(.c) void {
    clear();
    const tab = cast.userData(BTab, user);
    carry = .{ .tab = tab };
    for (scrolls(tab), &carry.?.place) |adj, *at| at.* = c.gtk_adjustment_get_value(adj);
    _ = c.g_signal_connect_data(drag, "drop-performed", @ptrCast(&onLetGo), null, null, c.G_CONNECT_DEFAULT);
    const tops = c.gtk_window_get_toplevels();
    var i: c.guint = 0;
    while (c.g_list_model_get_item(tops, i)) |item| : (i += 1) {
        defer c.g_object_unref(item);
        watch(@ptrCast(@alignCast(item)));
    }
}

fn scrolls(tab: *BTab) [2]?*c.GtkAdjustment {
    const list: *c.GtkScrolledWindow = @ptrCast(@alignCast(tab.scroller));
    return .{ c.gtk_scrolled_window_get_hadjustment(list), c.gtk_scrolled_window_get_vadjustment(list) };
}

/// GTK scrolls a list whose edge something is dragged over, and the way out of
/// its window leads over that of the tab itself.
fn scrollBack(it: Carry) void {
    const tab = it.tab orelse return;
    for (scrolls(tab), it.place) |adj, at| c.gtk_adjustment_set_value(adj, at);
}

fn onLetGo(drag: *c.GdkDrag, _: ?*anyopaque) callconv(.c) void {
    const it = &(carry orelse return);
    it.end.let_go = true;
    // The pointer leaves the window below it with the drop, before the end.
    it.end.over_ours = it.over != null;
    // Only `onForeignOver` takes a tab as a copy.
    it.end.foreign = c.gdk_drag_get_selected_action(drag) == c.GDK_ACTION_COPY;
}

fn onCancel(_: *c.GtkDragSource, _: *c.GdkDrag, reason: c.GdkDragCancelReason, _: ?*anyopaque) callconv(.c) c.gboolean {
    const it = &(carry orelse return 0);
    it.end.how = switch (reason) {
        c.GDK_DRAG_CANCEL_NO_TARGET => .no_target,
        c.GDK_DRAG_CANCEL_USER_CANCELLED => .given_up,
        else => .refused,
    };
    return 0;
}

fn onEnd(_: *c.GtkDragSource, _: *c.GdkDrag, _: c.gboolean, _: ?*anyopaque) callconv(.c) void {
    unmark();
    const it = &(carry orelse return);
    if (it.over != null) it.end.over_ours = true;
    if (it.left_at) |at| it.end.left_ms = nowMs() - at;
    if (it.end.let_go == null and tellsLetGo()) it.end.let_go = false;
    if (it.landed or !tabmoves.becomesWindow(it.end)) {
        // Waiting over a tab showed that one, as it does for a file.
        if (it.tab) |tab| if (!it.landed) {
            tab.view.tabhost.setCurrentPage(tab.page);
            scrollBack(it.*);
        };
        return clear();
    }
    // The drag still stands on the tab's widget here.
    it.wait = c.g_timeout_add(if (it.end.how == .refused and it.end.let_go == null) ESCAPE_MS else 0, @ptrCast(&onSettled), null);
}

extern fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;

/// Whether the desktop says that the button came up also when nobody wanted
/// what was dragged: KWin does, known by a protocol only it has. The function
/// is looked up because a GTK without Wayland has none.
fn tellsLetGo() bool {
    const display = c.gdk_display_get_default() orelse return false;
    const kind = c.g_type_name_from_instance(@ptrCast(@alignCast(display))) orelse return false;
    if (!std.mem.eql(u8, std.mem.span(kind), "GdkWaylandDisplay")) return false;
    const query: *const fn (*c.GdkDisplay, [*:0]const u8) callconv(.c) c.gboolean =
        @ptrCast(@alignCast(dlsym(null, "gdk_wayland_display_query_registry") orelse return false));
    return query(display, "org_kde_kwin_shadow_manager") != 0;
}

fn onSettled(_: ?*anyopaque) callconv(.c) c.gboolean {
    if (carry) |*it| it.wait = 0;
    const it = carry orelse return 0;
    clear();
    const tab = it.tab orelse return 0;
    scrollBack(it);
    if (tabmoves.becomesWindow(it.end) and tab.view.tabs.items.len > 1) tabmove.toNewWindow(tab);
    return 0;
}

fn clear() void {
    unmark();
    if (carry) |it| if (it.wait != 0) {
        _ = c.g_source_remove(it.wait);
    };
    carry = null;
    for (watches.items) |w| {
        // A window that closed took its controllers along.
        for ([_]*c.GtkEventController{ w.motion, w.keys }) |ctl| {
            if (c.gtk_event_controller_get_widget(ctl) == w.window) c.gtk_widget_remove_controller(w.window, ctl);
            c.g_object_unref(@ptrCast(ctl));
        }
        c.g_object_unref(@ptrCast(w.window));
    }
    watches.clearAndFree(std.heap.c_allocator);
}

// ── where the pointer is ─────────────────────────────────────────

fn watch(window: *c.GtkWidget) void {
    watches.ensureUnusedCapacity(std.heap.c_allocator, 1) catch return;
    const motion: *c.GtkEventController = @ptrCast(c.gtk_drop_controller_motion_new());
    _ = c.g_signal_connect_data(motion, "enter", @ptrCast(&onEnterWindow), null, null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(motion, "leave", @ptrCast(&onLeaveWindow), null, null, c.G_CONNECT_DEFAULT);
    const keys: *c.GtkEventController = @ptrCast(c.gtk_event_controller_legacy_new());
    c.gtk_event_controller_set_propagation_phase(keys, c.GTK_PHASE_CAPTURE);
    _ = c.g_signal_connect_data(keys, "event", @ptrCast(&onWindowEvent), null, null, c.G_CONNECT_DEFAULT);
    _ = c.g_object_ref(@ptrCast(window));
    for ([_]*c.GtkEventController{ motion, keys }) |ctl| {
        _ = c.g_object_ref(@ptrCast(ctl));
        c.gtk_widget_add_controller(window, ctl);
    }
    watches.appendAssumeCapacity(.{ .window = window, .motion = motion, .keys = keys });
}

fn onEnterWindow(ctl: *c.GtkEventController, _: f64, _: f64, _: ?*anyopaque) callconv(.c) void {
    if (carry) |*it| it.over = c.gtk_event_controller_get_widget(ctl);
}

fn onLeaveWindow(ctl: *c.GtkEventController, _: ?*anyopaque) callconv(.c) void {
    const it = &(carry orelse return);
    if (it.over != c.gtk_event_controller_get_widget(ctl)) return;
    it.over = null;
    it.left_at = nowMs();
}

fn onWindowEvent(_: *c.GtkEventController, event: ?*c.GdkEvent, _: ?*anyopaque) callconv(.c) c.gboolean {
    if (c.gdk_event_get_event_type(event) == c.GDK_KEY_RELEASE and c.gdk_key_event_get_keyval(event) == c.GDK_KEY_Escape) {
        if (carry) |*it| it.end.escaped = true;
    }
    return 0;
}

// ── the windows it can land in ───────────────────────────────────

/// Let this browser take folder tabs, in its row and anywhere else on it.
pub fn installTarget(self: *BrowserView) void {
    cssutil.install("browser_tabdrag", self.root_box,
        \\tab.sketerm-fb-tab-before { box-shadow: inset 4px 0 0 0 @theme_selected_bg_color; }
        \\tab.sketerm-fb-tab-after { box-shadow: inset -4px 0 0 0 @theme_selected_bg_color; }
        \\.sketerm-fb-landing { outline: 3px solid @theme_selected_bg_color; outline-offset: -3px; }
        \\.sketerm-fb-takes-tabs:drop(active) { box-shadow: none; }
    );
    c.gtk_widget_add_css_class(self.root_box, "sketerm-fb-takes-tabs");
    const target = c.gtk_drop_target_new(tabType(), c.GDK_ACTION_MOVE);
    _ = c.g_signal_connect_data(target, "enter", @ptrCast(&onOver), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(target, "motion", @ptrCast(&onOver), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(target, "leave", @ptrCast(&onLeave), null, null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(target, "drop", @ptrCast(&onDrop), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(self.root_box, @ptrCast(target));

    var mimes = [_][*c]const u8{FOREIGN_MIME};
    const foreign = c.gtk_drop_target_async_new(c.gdk_content_formats_new(&mimes, mimes.len), c.GDK_ACTION_COPY);
    _ = c.g_signal_connect_data(foreign, "accept", @ptrCast(&onForeignAccept), null, null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(foreign, "drag-enter", @ptrCast(&onForeignOver), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(foreign, "drag-motion", @ptrCast(&onForeignOver), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(foreign, "drop", @ptrCast(&onForeignDrop), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(self.root_box, @ptrCast(foreign));
}

const Landing = union(enum) {
    /// Between two tabs of the row.
    gap: usize,
    /// After the last one, by a drop on the folder shown.
    window,
};

fn landingAt(self: *BrowserView, x: f64, y: f64) ?Landing {
    const it = carry orelse return null;
    const tab = it.tab orelse return null;
    if (tab.view != self and !(tabmove.movable(tab) and tabmove.accepts(self))) return null;
    if (gapAt(self, x, y)) |gap| return .{ .gap = gap };
    return if (tab.view == self) null else .window;
}

/// The gap between tabs the pointer is nearest to, null when it is not over the row.
fn gapAt(self: *BrowserView, x: f64, y: f64) ?usize {
    if (c.gtk_notebook_get_show_tabs(self.notebook) == 0 or self.tabs.items.len == 0) return null;
    const first = self.tabhost.tabOf(self.tabs.items[0].page) orelse return null;
    const header = c.gtk_widget_get_parent(c.gtk_widget_get_parent(first) orelse return null) orelse return null;
    var area: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(header, self.root_box, &area) == 0) return null;
    if (y < area.origin.y or y >= area.origin.y + area.size.height or x < area.origin.x) return null;

    var middles: [256]f64 = undefined;
    var n: usize = 0;
    var seen = false;
    for (self.tabs.items) |t| {
        if (n == middles.len) break;
        const whole = self.tabhost.tabOf(t.page) orelse return null;
        var at: c.graphene_rect_t = undefined;
        const shown = c.gtk_widget_get_child_visible(whole) != 0 and c.gtk_widget_compute_bounds(whole, self.root_box, &at) != 0;
        seen = seen or shown;
        // Scrolled out of the row, to one side or the other.
        middles[n] = if (shown) at.origin.x + at.size.width / 2 else if (seen) std.math.inf(f64) else -std.math.inf(f64);
        n += 1;
    }
    return tabmoves.gapAt(middles[0..n], x);
}

fn onOver(_: *c.GtkDropTarget, x: f64, y: f64, user: ?*anyopaque) callconv(.c) c.GdkDragAction {
    const self = cast.userData(BrowserView, user);
    const landing = landingAt(self, x, y) orelse {
        unmark();
        return 0;
    };
    switch (landing) {
        .window => mark(self.root_box, LANDING_CLASS),
        .gap => |gap| {
            const last = gap == self.tabs.items.len;
            const beside = self.tabs.items[if (last) gap - 1 else gap];
            if (self.tabhost.tabOf(beside.page)) |whole| mark(whole, if (last) AFTER_CLASS else BEFORE_CLASS);
        },
    }
    return c.GDK_ACTION_MOVE;
}

fn onLeave(_: *c.GtkDropTarget, _: ?*anyopaque) callconv(.c) void {
    unmark();
}

fn onDrop(_: *c.GtkDropTarget, _: [*c]const c.GValue, x: f64, y: f64, user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(BrowserView, user);
    unmark();
    const landing = landingAt(self, x, y) orelse return 0;
    const it = &(carry orelse return 0);
    const tab = it.tab orelse return 0;
    scrollBack(it.*);
    if (tab.view == self) {
        const from = std.mem.indexOfScalar(*BTab, self.tabs.items, tab) orelse return 0;
        self.tabhost.movePage(tab.page, tabmoves.ownGap(landing.gap, from));
        self.tabhost.setCurrentPage(tab.page);
        it.landed = true;
    } else it.landed = tabmove.move(tab, self, switch (landing) {
        .gap => |gap| gap,
        .window => self.tabs.items.len,
    });
    return @intFromBool(it.landed);
}

fn mark(widget: *c.GtkWidget, class: [*:0]const u8) void {
    if (marked) |m| if (m.widget == widget and m.class == class) return;
    unmark();
    _ = c.g_object_ref(@ptrCast(widget));
    c.gtk_widget_add_css_class(widget, class);
    marked = .{ .widget = widget, .class = class };
}

fn unmark() void {
    const m = marked orelse return;
    marked = null;
    c.gtk_widget_remove_css_class(m.widget, m.class);
    c.g_object_unref(@ptrCast(m.widget));
}

// ── a tab of another Sketerm program ─────────────────────────────

fn onForeignAccept(_: *c.GtkDropTargetAsync, drop: *c.GdkDrop, _: ?*anyopaque) callconv(.c) c.gboolean {
    return @intFromBool(carry == null and c.gdk_content_formats_contain_mime_type(c.gdk_drop_get_formats(drop), FOREIGN_MIME) != 0);
}

/// Taken, and then turned down: a window that wants nothing looks to the other
/// program like no window at all, and it would open one there. Every motion
/// asks for the copy again, or the window's own target takes the tab to move.
fn onForeignOver(_: *c.GtkDropTargetAsync, _: *c.GdkDrop, _: f64, _: f64, user: ?*anyopaque) callconv(.c) c.GdkDragAction {
    cast.userData(BrowserView, user).setStatus(FOREIGN_NOTE);
    return c.GDK_ACTION_COPY;
}

fn onForeignDrop(_: *c.GtkDropTargetAsync, drop: *c.GdkDrop, _: f64, _: f64, user: ?*anyopaque) callconv(.c) c.gboolean {
    cast.userData(BrowserView, user).setStatus(FOREIGN_NOTE);
    c.gdk_drop_finish(drop, 0);
    return 1;
}
