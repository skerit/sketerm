//! What the editor does with its row of document tabs: their names, going from one to the next in the row or in
//! the order they were used, and the list of everything that is open (the button at the end of the row).
//!
//! The row itself is tabstrip.zig, the rules for cutting names editor/tabnames.zig.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const pathz = @import("../util/pathz.zig");
const paths = @import("../filebrowser/paths.zig");
const tabnames = @import("../editor/tabnames.zig");
const ecmd = @import("../editor/commands.zig");
const TabLabel = @import("tabhost.zig").TabLabel;
const ev = @import("editorview.zig");
const EditorView = ev.EditorView;
const ETab = ev.ETab;

// ---- names -----------------------------------------------------------

/// A name kept in the tab: `ETab.title` answers a slice.
pub const NoteName = struct {
    buf: [160]u8 = undefined,
    len: usize = 0,
    /// The revision it was read off.
    revision: ?u64 = null,

    pub fn text(self: *const NoteName) []const u8 {
        return if (self.len == 0) tabnames.UNTITLED else self.buf[0..self.len];
    }

    /// A note without a file is named after its first line.
    pub fn follow(self: *NoteName, tab: *const ETab) void {
        if (self.revision == tab.doc.revision) return;
        self.revision = tab.doc.revision;
        var head: [512]u8 = undefined;
        var n: usize = 0;
        var parts = tab.doc.rope.iterateRange(0, @min(head.len, tab.doc.rope.len()));
        while (parts.next()) |part| {
            const m = @min(part.len, head.len - n);
            @memcpy(head[n..][0..m], part[0..m]);
            n += m;
        }
        const name = tabnames.noteName(&self.buf, head[0..n]);
        // Nothing was written for a note that says nothing.
        self.len = if (name.ptr == &self.buf) name.len else 0;
    }
};

/// `TabHost.name_of`: the name and folder the row cuts and tells apart.
pub fn nameOf(ctx: ?*anyopaque, page: *c.GtkWidget) tabnames.Name {
    const view = cast.userData(EditorView, ctx);
    for (view.tabs.items) |t| if (t.page == page) {
        const spec = t.file.spec orelse return .{ .text = t.title() };
        return .{ .text = t.title(), .folder = std.fs.path.dirname(paths.parseSpec(spec).path) orelse "" };
    };
    return .{ .text = "" };
}

/// Where a document is, for a tooltip or a list: its folder with the home as ~, and the computer when not this one.
pub fn placeOf(buf: []u8, tab: *const ETab, whole: bool) []const u8 {
    const spec = tab.file.spec orelse return "Not saved to a file";
    const loc = paths.parseSpec(spec);
    const path = if (whole) loc.path else std.fs.path.dirname(loc.path) orelse loc.path;
    var short_buf: [4096]u8 = undefined;
    const home: ?[]const u8 = if (c.getenv("HOME")) |h| std.mem.span(h) else null;
    const short = if (loc.host == null) pathz.abbreviateHome(path, home, &short_buf) else path;
    return if (loc.host) |host|
        std.fmt.bufPrint(buf, "{s}:{s}", .{ host, short }) catch path
    else
        std.fmt.bufPrint(buf, "{s}", .{short}) catch path;
}

/// The whole path under the pointer, however little of the name the row shows.
pub fn addTip(handle: *TabLabel) void {
    c.gtk_widget_set_has_tooltip(handle.box, 1);
    _ = c.g_signal_connect_data(handle.box, "query-tooltip", @ptrCast(&onTip), @ptrCast(handle), null, c.G_CONNECT_DEFAULT);
}

fn onTip(_: *c.GtkWidget, _: c_int, _: c_int, _: c.gboolean, tip: *c.GtkTooltip, user: ?*anyopaque) callconv(.c) c.gboolean {
    const handle = cast.userData(TabLabel, user);
    const view = cast.userData(EditorView, handle.host.ctx);
    const tab = for (view.tabs.items) |t| {
        if (t.page == handle.page) break t;
    } else return 0;
    var buf: [4400]u8 = undefined;
    var z: [4600:0]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&z, "{s}{s}", .{
        placeOf(&buf, tab, true),
        if (tab.file.spec != null and tab.isDirty()) "\nNot saved yet" else "",
    }, 0) catch return 0;
    c.gtk_tooltip_set_text(tip, text.ptr);
    return 1;
}

// ---- from tab to tab -------------------------------------------------

/// Ctrl+Tab held: the order it walks stays as it was until Ctrl is let go, or two steps would only go to and fro.
///
/// The end has to be seen at once, or a second Ctrl+Tab right after it goes on to a third document. Three things tell
/// it: the release of the key (`EditorWindow.onKeyReleased`), in order with the other keys; the state of the keyboard,
/// which is all that some compositors send, and which may change before the key press before it was even handled; and a
/// timer that asks, for a release that went to another window.
pub const Walk = struct {
    order: std.ArrayList(u64) = .empty,
    at: usize = 0,
    /// 0 while no walk is on.
    timer: c_uint = 0,
    keyboard: ?*c.GdkDevice = null,
    watch: c_ulong = 0,

    pub fn on(self: *const Walk) bool {
        return self.timer != 0;
    }

    fn start(self: *Walk, view: *EditorView) void {
        self.timer = c.g_timeout_add(50, @ptrCast(&onWalkTick), @ptrCast(view));
        const keyboard = theKeyboard() orelse return;
        self.keyboard = @ptrCast(@alignCast(c.g_object_ref(@ptrCast(keyboard))));
        self.watch = c.g_signal_connect_data(@ptrCast(keyboard), "notify::modifier-state", @ptrCast(&onModifiers), @ptrCast(view), null, c.G_CONNECT_DEFAULT);
    }

    fn stop(self: *Walk) void {
        if (self.timer != 0) _ = c.g_source_remove(self.timer);
        self.timer = 0;
        if (self.keyboard) |keyboard| {
            c.g_signal_handler_disconnect(@ptrCast(keyboard), self.watch);
            c.g_object_unref(@ptrCast(keyboard));
        }
        self.keyboard = null;
    }

    pub fn deinit(self: *Walk, allocator: std.mem.Allocator) void {
        self.stop();
        self.order.deinit(allocator);
    }
};

fn theKeyboard() ?*c.GdkDevice {
    const seat = c.gdk_display_get_default_seat(c.gdk_display_get_default() orelse return null) orelse return null;
    return c.gdk_seat_get_keyboard(seat);
}

fn ctrlHeld() bool {
    return (c.gdk_device_get_modifier_state(theKeyboard() orelse return false) & c.GDK_CONTROL_MASK) != 0;
}

fn usedLater(_: void, a: *ETab, b: *ETab) bool {
    return a.last_used > b.last_used;
}

/// The document used last, but for `not`.
pub fn lastUsed(view: *EditorView, not: ?*ETab) ?*ETab {
    var best: ?*ETab = null;
    for (view.tabs.items) |t| {
        if (t != not and (best == null or t.last_used > best.?.last_used)) best = t;
    }
    return best;
}

fn walk(view: *EditorView, back: bool) void {
    const a = view.allocator;
    const w = &view.walk;
    if (!w.on()) {
        const tabs = a.dupe(*ETab, view.tabs.items) catch return;
        defer a.free(tabs);
        std.mem.sort(*ETab, tabs, {}, usedLater);
        w.order.clearRetainingCapacity();
        // The one in front is where the walk starts, whatever the counts say.
        if (view.active) |t| w.order.append(a, t.id) catch return;
        for (tabs) |t| if (t != view.active) w.order.append(a, t.id) catch return;
        w.at = 0;
        w.start(view);
    }
    const n = w.order.items.len;
    for (0..n) |_| {
        w.at = if (back) (w.at + n - 1) % n else (w.at + 1) % n;
        // One may have closed meanwhile.
        const t = view.findTabById(w.order.items[w.at]) orelse continue;
        view.showTab(t);
        break;
    }
    if (!ctrlHeld()) endWalk(view);
}

/// Ctrl was let go, or something else was done: the tab in front is now the one used last.
pub fn endWalk(view: *EditorView) void {
    if (!view.walk.on()) return;
    view.walk.stop();
    if (view.active) |t| t.last_used = ev.nextUse();
}

fn onModifiers(_: *c.GObject, _: *c.GParamSpec, user: ?*anyopaque) callconv(.c) void {
    if (!ctrlHeld()) endWalk(cast.userData(EditorView, user));
}

fn onWalkTick(user: ?*anyopaque) callconv(.c) c.gboolean {
    if (!ctrlHeld()) endWalk(cast.userData(EditorView, user));
    return 1;
}

/// Run `cmd` when it is about the row of tabs. False: it is about a document.
pub fn run(view: *EditorView, cmd: ecmd.Command) bool {
    switch (cmd) {
        .last_used_tab, .last_used_tab_back => {
            walk(view, cmd == .last_used_tab_back);
            return true;
        },
        .next_tab, .prev_tab, .move_tab_right, .move_tab_left => {},
        .list_tabs => {
            const anchor = if (view.tabhost.strip) |strip| strip.more else view.tabhost.widget();
            List.show(view, anchor);
            return true;
        },
        .reopen_tab => {
            view.reopenClosedDoc();
            return true;
        },
        else => return false,
    }
    const tab = view.active orelse return true;
    const n = view.tabs.items.len;
    const i = view.tabhost.pageIndex(tab.page) orelse return true;
    const page = switch (cmd) {
        // Round, as in every browser; a tab that is moved stops at the ends.
        .next_tab => view.tabhost.pageAt((i + 1) % n),
        .prev_tab => view.tabhost.pageAt((i + n - 1) % n),
        else => {
            if (view.tabhost.strip) |*strip| strip.move(tab.page, if (cmd == .move_tab_right) i + 1 else i -| 1);
            return true;
        },
    };
    view.tabhost.setCurrentPage(page orelse return true);
    return true;
}

// ---- the list of all documents ---------------------------------------

pub fn onList(ctx: ?*anyopaque, anchor: *c.GtkWidget) void {
    List.show(cast.userData(EditorView, ctx), anchor);
}

const MAX_VIEWS = 8;

/// The popover, most recently used first, narrowed by what is typed. Owned by the popover's qdata.
const List = struct {
    allocator: std.mem.Allocator,
    fence: *ev.Fence,
    pop: *c.GtkWidget,
    search: *c.GtkWidget,
    box: *c.GtkListBox,
    entries: std.ArrayList(Entry) = .empty,

    /// One row, at the same index in the list box.
    const Entry = struct {
        id: u64,
        /// Lower-case name and place.
        hay: []u8,
        shown: bool = true,
    };

    fn show(view: *EditorView, anchor: *c.GtkWidget) void {
        const a = view.allocator;
        const self = a.create(List) catch return;
        const pop = c.gtk_popover_new().?;
        const root = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
        const search = c.gtk_search_entry_new();
        c.gtk_search_entry_set_placeholder_text(@ptrCast(@alignCast(search)), "Find an open document");
        const box = c.gtk_list_box_new();
        c.gtk_widget_add_css_class(box, "navigation-sidebar");
        const none = c.gtk_label_new("No open document is called that.");
        c.gtk_widget_add_css_class(none, "dim-label");
        c.gtk_widget_set_margin_top(none, 12);
        c.gtk_widget_set_margin_bottom(none, 12);
        c.gtk_list_box_set_placeholder(@ptrCast(box), none);
        const scroller = c.gtk_scrolled_window_new();
        c.gtk_scrolled_window_set_policy(@ptrCast(scroller), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
        c.gtk_scrolled_window_set_propagate_natural_height(@ptrCast(scroller), 1);
        c.gtk_scrolled_window_set_max_content_height(@ptrCast(scroller), 520);
        c.gtk_scrolled_window_set_child(@ptrCast(scroller), box);
        c.gtk_widget_set_size_request(scroller, 520, -1);
        c.gtk_box_append(@ptrCast(root), search);
        c.gtk_box_append(@ptrCast(root), scroller);
        c.gtk_popover_set_child(@ptrCast(pop), root);
        view.fence.ref();
        self.* = .{ .allocator = a, .fence = view.fence, .pop = pop, .search = search.?, .box = @ptrCast(@alignCast(box)) };
        c.g_object_set_data_full(@ptrCast(@alignCast(pop)), "sketerm-doclist", @ptrCast(self), @ptrCast(&destroy));

        self.fill(view);
        c.gtk_list_box_set_filter_func(self.box, @ptrCast(&filterRow), @ptrCast(self), null);
        _ = c.g_signal_connect_data(self.box, "row-activated", @ptrCast(&onRow), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        // "changed", not the delayed "search-changed": Enter acts on the list
        // and may come before that one.
        _ = c.g_signal_connect_data(search, "changed", @ptrCast(&onSearch), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(search, "stop-search", @ptrCast(&onStop), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(search, "activate", @ptrCast(&onEnter), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        const keys = c.gtk_event_controller_key_new();
        c.gtk_event_controller_set_propagation_phase(@ptrCast(keys), c.GTK_PHASE_CAPTURE);
        _ = c.g_signal_connect_data(keys, "key-pressed", @ptrCast(&onKey), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(search, @ptrCast(keys));
        _ = c.g_signal_connect_data(pop, "closed", @ptrCast(&onClosed), null, null, c.G_CONNECT_DEFAULT);

        // The row's box lets go of its children by itself, a button does not.
        const parent = view.tabhost.widget();
        c.gtk_widget_set_parent(pop, parent);
        var bounds: c.graphene_rect_t = undefined;
        if (c.gtk_widget_compute_bounds(anchor, parent, &bounds) != 0) {
            const at = c.GdkRectangle{
                .x = @intFromFloat(bounds.origin.x),
                .y = @intFromFloat(bounds.origin.y),
                .width = @intFromFloat(bounds.size.width),
                .height = @intFromFloat(bounds.size.height),
            };
            c.gtk_popover_set_pointing_to(@ptrCast(pop), &at);
        }
        c.gtk_popover_popup(@ptrCast(pop));
        _ = c.gtk_widget_grab_focus(search);
        // The one in front is where the user is; the one before it is where he most often wants to go.
        self.choose(1);
    }

    fn destroy(user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(List, user);
        for (self.entries.items) |e| self.allocator.free(e.hay);
        self.entries.deinit(self.allocator);
        self.fence.unref();
        self.allocator.destroy(self);
    }

    /// Unparenting frees the popover, which may not happen inside its own signal.
    fn onClosed(pop: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
        _ = c.g_object_ref(@ptrCast(pop));
        _ = c.g_idle_add(@ptrCast(&dropIdle), @ptrCast(pop));
    }

    fn dropIdle(user: ?*anyopaque) callconv(.c) c.gboolean {
        const pop: *c.GtkWidget = @ptrCast(@alignCast(user.?));
        if (c.gtk_widget_get_parent(pop) != null) c.gtk_widget_unparent(pop);
        c.g_object_unref(@ptrCast(pop));
        return 0;
    }

    fn fill(self: *List, view: *EditorView) void {
        const a = self.allocator;
        var views: [MAX_VIEWS]*EditorView = undefined;
        var tabs: std.ArrayList(*ETab) = .empty;
        defer tabs.deinit(a);
        for (views[0..view.siblings(&views)]) |v| tabs.appendSlice(a, v.tabs.items) catch return;
        std.mem.sort(*ETab, tabs.items, {}, usedLater);
        // Of a document both halves show, the tab in this one.
        for (tabs.items) |t| if (t.view == view or t.file.tabIn(view) == null) self.addRow(t);
    }

    fn addRow(self: *List, tab: *ETab) void {
        const a = self.allocator;
        var place_buf: [4400]u8 = undefined;
        const place = placeOf(&place_buf, tab, false);
        const hay = std.fmt.allocPrint(a, "{s} {s}", .{ tab.title(), place }) catch return;
        _ = std.ascii.lowerString(hay, hay);
        self.entries.append(a, .{ .id = tab.id, .hay = hay }) catch return a.free(hay);

        var z: [4401:0]u8 = undefined;
        const line = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8);
        const name = c.gtk_label_new((std.fmt.bufPrintSentinel(&z, "{s}{s}", .{ if (tab.isDirty()) "\u{2022} " else "", tab.title() }, 0) catch return).ptr);
        c.gtk_label_set_xalign(@ptrCast(name), 0);
        c.gtk_label_set_ellipsize(@ptrCast(name), c.PANGO_ELLIPSIZE_MIDDLE);
        // The name first; the folder, often the same for all, gets what is left.
        const letters = std.unicode.utf8CountCodepoints(tab.title()) catch tab.title().len;
        c.gtk_label_set_width_chars(@ptrCast(name), @intCast(@min(letters + 2, 46)));
        c.gtk_widget_set_hexpand(name, 1);
        c.gtk_box_append(@ptrCast(line), name);
        const where = c.gtk_label_new((std.fmt.bufPrintSentinel(&z, "{s}", .{place}, 0) catch return).ptr);
        c.gtk_label_set_ellipsize(@ptrCast(where), c.PANGO_ELLIPSIZE_START);
        c.gtk_label_set_max_width_chars(@ptrCast(where), 24);
        c.gtk_widget_add_css_class(where, "dim-label");
        c.gtk_widget_add_css_class(where, "caption");
        c.gtk_box_append(@ptrCast(line), where);
        c.gtk_list_box_append(self.box, line);
    }

    fn tabAt(self: *List, index: usize) ?struct { view: *EditorView, tab: *ETab } {
        if (index >= self.entries.items.len) return null;
        const view = self.fence.viewIfAlive() orelse return null;
        var views: [MAX_VIEWS]*EditorView = undefined;
        for (views[0..view.siblings(&views)]) |v| {
            if (v.findTabById(self.entries.items[index].id)) |t| return .{ .view = v, .tab = t };
        }
        return null;
    }

    fn open(self: *List, row: *c.GtkListBoxRow) void {
        const r = self.tabAt(@intCast(@max(0, c.gtk_list_box_row_get_index(row))));
        c.gtk_popover_popdown(@ptrCast(self.pop));
        const to = r orelse return;
        to.view.showTab(to.tab);
        _ = c.gtk_widget_grab_focus(@ptrCast(to.view.area));
    }

    /// Select the `nth` row that shows, or the last one before it.
    fn choose(self: *List, nth: usize) void {
        var seen: usize = 0;
        var row: ?*c.GtkListBoxRow = null;
        for (self.entries.items, 0..) |e, i| {
            if (!e.shown) continue;
            row = c.gtk_list_box_get_row_at_index(self.box, @intCast(i));
            if (seen == nth) break;
            seen += 1;
        }
        c.gtk_list_box_select_row(self.box, row);
    }

    fn step(self: *List, by: isize) void {
        const n: isize = @intCast(self.entries.items.len);
        const row = c.gtk_list_box_get_selected_row(self.box) orelse return self.choose(0);
        var i: isize = c.gtk_list_box_row_get_index(row);
        while (true) {
            i += by;
            if (i < 0 or i >= n) return;
            if (self.entries.items[@intCast(i)].shown) break;
        }
        const next = c.gtk_list_box_get_row_at_index(self.box, @intCast(i));
        c.gtk_list_box_select_row(self.box, next);
        // Focus is what scrolls the list; the typing goes on in the entry.
        _ = c.gtk_widget_grab_focus(@ptrCast(@alignCast(next)));
        _ = c.gtk_widget_grab_focus(self.search);
        c.gtk_editable_set_position(@ptrCast(self.search), -1);
    }

    fn filterRow(row: *c.GtkListBoxRow, user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(List, user);
        const i = c.gtk_list_box_row_get_index(row);
        if (i < 0 or i >= self.entries.items.len) return 1;
        return @intFromBool(self.entries.items[@intCast(i)].shown);
    }

    fn onSearch(_: *c.GtkEditable, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(List, user);
        var buf: [256]u8 = undefined;
        const typed = cast.editableText(self.search);
        const want = std.ascii.lowerString(&buf, tabnames.clip(typed, buf.len));
        for (self.entries.items) |*e| {
            var words = std.mem.tokenizeScalar(u8, want, ' ');
            e.shown = while (words.next()) |w| {
                if (std.mem.indexOf(u8, e.hay, w) == null) break false;
            } else true;
        }
        c.gtk_list_box_invalidate_filter(self.box);
        self.choose(if (want.len == 0) 1 else 0);
    }

    fn onRow(_: *c.GtkListBox, row: *c.GtkListBoxRow, user: ?*anyopaque) callconv(.c) void {
        cast.userData(List, user).open(row);
    }

    fn onEnter(_: *c.GtkSearchEntry, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(List, user);
        if (c.gtk_list_box_get_selected_row(self.box)) |row| self.open(row);
    }

    fn onStop(_: *c.GtkSearchEntry, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(List, user);
        c.gtk_popover_popdown(@ptrCast(self.pop));
        if (self.fence.viewIfAlive()) |view| _ = c.gtk_widget_grab_focus(@ptrCast(view.area));
    }

    fn onKey(_: *c.GtkEventControllerKey, keyval: c_uint, _: c_uint, _: c.GdkModifierType, user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(List, user);
        switch (keyval) {
            c.GDK_KEY_Down, c.GDK_KEY_KP_Down => self.step(1),
            c.GDK_KEY_Up, c.GDK_KEY_KP_Up => self.step(-1),
            else => return 0,
        }
        return 1;
    }
};
