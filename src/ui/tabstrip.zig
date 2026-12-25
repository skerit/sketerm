//! A row of tabs that scrolls, for a host with more tabs than a GtkNotebook can carry: the wheel moves the row
//! and not the choice, the chosen tab stays in view, names are cut only when the row is full
//! (`editor/tabnames.zig`), and a tab can be dragged within the row or to another one.
//!
//! `TabHost` (tabhost.zig) is the only user: it keeps the labels, the menus and the gestures it has for a
//! notebook, and asks this file for the pages' order in place of the notebook. The nodes carry the notebook's
//! CSS names (`notebook > header.top > tabs > tab`), so every theme draws the row as its own.
//!
//! The page a tab stands for is only a key here. It lives as an invisible child of its tab, so it is alive
//! exactly as long as the tab is.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const cssutil = @import("cssutil.zig");
const tabnames = @import("../editor/tabnames.zig");
const tabhost = @import("tabhost.zig");
const TabHost = tabhost.TabHost;
const TabLabel = tabhost.TabLabel;

const STRIP_KEY = "sketerm-tabstrip";
/// A name is never cut shorter than this, in letters; the row scrolls instead.
const MIN_LETTERS = 28;
/// What one notch of a wheel moves the row, in px.
const NOTCH: f64 = 160;
/// How much of the neighbour shows beside a tab that was scrolled into view.
const PEEK: f64 = 32;
/// A drag this close to an end of the row pulls it along.
const PULL_ZONE: f64 = 48;

/// The tab being dragged. One pointer drags one thing, whichever row it started in.
const Carried = struct { host: *TabHost, page: *c.GtkWidget };
var carried: ?Carried = null;

var row_type: c.GType = 0;
var drag_type: c.GType = 0;
var parent_dispose: ?*const fn (object: [*c]c.GObject) callconv(.c) void = null;

const Item = struct {
    page: *c.GtkWidget,
    tab: *c.GtkWidget,
    handle: *TabLabel,
    x: f64 = 0,
    w: f64 = 0,
};

pub const Strip = struct {
    host: *TabHost = undefined,
    /// The whole row, with the button at its end, under `veil`.
    root: *c.GtkWidget,
    /// Drawn over a row that is behind (`setBehind`).
    veil: *c.GtkWidget,
    /// The part that scrolls (`SketermTabRow`).
    row: *c.GtkWidget,
    more: *c.GtkWidget,
    count: *c.GtkLabel,
    items: std.ArrayList(Item) = .empty,
    current: ?*c.GtkWidget = null,

    /// Where the row is scrolled to, and where it is on its way to.
    at: f64 = 0,
    to: f64 = 0,
    /// px per frame while a drag waits at an end of the row.
    pull: f64 = 0,
    tick: c_uint = 0,
    /// Width of the row and of all its tabs, as of the last layout.
    room: f64 = 0,
    content: f64 = 0,
    /// How high the tabs were. A row that is empty until the next idle (its half goes, or a new note comes) keeps
    /// that height; without it the row would vanish for a frame, and measure -3 with the theme's negative margins.
    tall: c_int = 16,
    /// The chosen tab is kept in view, until the user scrolls it away.
    follow: bool = true,
    fit_source: c_uint = 0,
    /// Where a dragged tab would land.
    drop_at: ?usize = null,
    /// Set by the row's dispose, which is the last moment its pointer is good.
    dead: bool = false,

    pub fn init() Strip {
        const root = c.gtk_overlay_new().?;
        const book = node(c.gtk_box_get_type(), "notebook", c.GTK_ACCESSIBLE_ROLE_GROUP);
        c.gtk_overlay_set_child(@ptrCast(root), book);
        const veil = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0).?;
        c.gtk_widget_add_css_class(veil, "sketerm-tabveil");
        cssutil.install("tabveil", veil, ".sketerm-tabveil { background-color: alpha(@theme_bg_color, 0.4); }");
        c.gtk_widget_set_can_target(veil, 0);
        c.gtk_widget_set_visible(veil, 0);
        c.gtk_overlay_add_overlay(@ptrCast(root), veil);
        const header = node(c.gtk_box_get_type(), "header", c.GTK_ACCESSIBLE_ROLE_GROUP);
        c.gtk_widget_add_css_class(header, "top");
        c.gtk_widget_set_hexpand(header, 1);
        c.gtk_box_append(@ptrCast(book), header);
        const row = node(rowType(), "tabs", c.GTK_ACCESSIBLE_ROLE_TAB_LIST);
        c.gtk_widget_set_hexpand(row, 1);
        c.gtk_widget_set_overflow(row, c.GTK_OVERFLOW_HIDDEN);
        c.gtk_box_append(@ptrCast(header), row);

        const more = c.gtk_button_new().?;
        c.gtk_button_set_has_frame(@ptrCast(more), 0);
        c.gtk_widget_set_valign(more, c.GTK_ALIGN_CENTER);
        c.gtk_widget_set_focus_on_click(more, 0);
        const inside = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 4);
        const count = c.gtk_label_new("");
        c.gtk_widget_add_css_class(count, "numeric");
        c.gtk_box_append(@ptrCast(inside), count);
        c.gtk_box_append(@ptrCast(inside), c.gtk_image_new_from_icon_name("pan-down-symbolic"));
        c.gtk_button_set_child(@ptrCast(more), inside);
        c.gtk_widget_set_visible(more, 0);
        c.gtk_widget_set_tooltip_text(more, "All Open Documents");
        c.g_object_set_data(@ptrCast(@alignCast(more)), "sketerm-tablabel", @ptrCast(more));
        c.gtk_box_append(@ptrCast(header), more);
        return .{ .root = root, .veil = veil, .row = row, .more = more, .count = @ptrCast(@alignCast(count)) };
    }

    /// Connect everything that needs the address: the host and this strip in it stay where they are now.
    pub fn bind(self: *Strip, host: *TabHost) void {
        self.host = host;
        c.g_object_set_data(@ptrCast(@alignCast(self.row)), STRIP_KEY, @ptrCast(self));
        _ = c.g_signal_connect_data(self.more, "clicked", @ptrCast(&onMore), @ptrCast(self), null, c.G_CONNECT_DEFAULT);

        const scroll = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES);
        c.gtk_event_controller_set_propagation_phase(@ptrCast(scroll), c.GTK_PHASE_CAPTURE);
        _ = c.g_signal_connect_data(scroll, "scroll", @ptrCast(&onScroll), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(self.root, @ptrCast(scroll));

        const keys = c.gtk_event_controller_key_new();
        _ = c.g_signal_connect_data(keys, "key-pressed", @ptrCast(&onKey), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(self.row, @ptrCast(keys));

        const drop = c.gtk_drop_target_new(dragType(), c.GDK_ACTION_MOVE);
        _ = c.g_signal_connect_data(drop, "enter", @ptrCast(&onDragOver), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(drop, "motion", @ptrCast(&onDragOver), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(drop, "leave", @ptrCast(&onDragLeave), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(drop, "drop", @ptrCast(&onDrop), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(self.row, @ptrCast(drop));
    }

    /// The host goes; its widgets may be gone already or go a little later.
    pub fn deinit(self: *Strip, allocator: std.mem.Allocator) void {
        self.stop();
        if (!self.dead) c.g_object_set_data(@ptrCast(@alignCast(self.row)), STRIP_KEY, null);
        if (carried) |d| if (d.host == self.host) {
            carried = null;
        };
        self.items.deinit(allocator);
    }

    fn stop(self: *Strip) void {
        if (self.fit_source != 0) _ = c.g_source_remove(self.fit_source);
        self.fit_source = 0;
        if (self.tick != 0 and !self.dead) c.gtk_widget_remove_tick_callback(self.row, self.tick);
        self.tick = 0;
    }

    /// Paint the row subdued. Not by its opacity: that draws all of it aside first, for which GTK compiles a
    /// shader when it happens for the first time, a third of a second without a graphics card.
    pub fn setBehind(self: *Strip, on: bool) void {
        c.gtk_widget_set_visible(self.veil, @intFromBool(on));
    }

    // ---- pages -------------------------------------------------------

    pub fn add(self: *Strip, handle: *TabLabel) !*c.GtkWidget {
        const tab = node(c.gtk_box_get_type(), "tab", c.GTK_ACCESSIBLE_ROLE_TAB);
        c.gtk_widget_set_focusable(tab, 1);
        c.gtk_widget_set_focus_on_click(tab, 0);
        self.items.append(self.host.allocator, .{ .page = handle.page, .tab = tab, .handle = handle }) catch |err| {
            _ = c.g_object_ref_sink(@ptrCast(tab));
            c.g_object_unref(@ptrCast(tab));
            return err;
        };
        // `TabHost.onStripEmpty` takes everything without this mark for the empty part.
        c.g_object_set_data(@ptrCast(@alignCast(tab)), "sketerm-tablabel", @ptrCast(tab));
        c.gtk_widget_set_visible(handle.page, 0);
        c.gtk_box_append(@ptrCast(tab), handle.page);
        c.gtk_widget_set_hexpand(handle.box, 1);
        c.gtk_box_append(@ptrCast(tab), handle.box);

        const click = c.gtk_gesture_click_new();
        c.gtk_gesture_single_set_button(@ptrCast(click), c.GDK_BUTTON_PRIMARY);
        _ = c.g_signal_connect_data(click, "pressed", @ptrCast(&onPress), @ptrCast(handle), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(tab, @ptrCast(click));
        const drag = c.gtk_drag_source_new();
        c.gtk_drag_source_set_actions(drag, c.GDK_ACTION_MOVE);
        _ = c.g_signal_connect_data(drag, "prepare", @ptrCast(&onDragPrepare), @ptrCast(handle), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(drag, "drag-end", @ptrCast(&onDragEnd), null, null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(tab, @ptrCast(drag));

        c.gtk_widget_set_parent(tab, self.row);
        self.changed();
        return tab;
    }

    /// Take a page's tab off the row. Nothing is chosen in its place: that is the host's decision.
    pub fn remove(self: *Strip, page: *c.GtkWidget) void {
        const i = self.indexOf(page) orelse return;
        const item = self.items.orderedRemove(i);
        if (self.current == page) self.current = null;
        if (carried) |d| if (d.page == page) {
            carried = null;
        };
        c.gtk_widget_unparent(item.tab);
        self.changed();
    }

    pub fn indexOf(self: *const Strip, page: *c.GtkWidget) ?usize {
        for (self.items.items, 0..) |it, i| {
            if (it.page == page) return i;
        }
        return null;
    }

    pub fn select(self: *Strip, page: *c.GtkWidget) void {
        const i = self.indexOf(page) orelse return;
        self.follow = true;
        c.gtk_widget_queue_allocate(self.row);
        if (self.current == page) return;
        if (self.current) |old| if (self.indexOf(old)) |o| setChosen(self.items.items[o].tab, false);
        setChosen(self.items.items[i].tab, true);
        self.current = page;
        if (self.host.on_switch) |cb| cb(self.host.ctx, page);
    }

    fn setChosen(tab: *c.GtkWidget, on: bool) void {
        if (on) c.gtk_widget_set_state_flags(tab, c.GTK_STATE_FLAG_CHECKED, 0) else c.gtk_widget_unset_state_flags(tab, c.GTK_STATE_FLAG_CHECKED);
        c.gtk_accessible_update_state(@ptrCast(tab), c.GTK_ACCESSIBLE_STATE_SELECTED, @as(c_int, @intFromBool(on)), @as(c_int, -1));
    }

    /// Put `page` at `index` of the row as it will be. Tells the host.
    pub fn move(self: *Strip, page: *c.GtkWidget, index: usize) void {
        const from = self.indexOf(page) orelse return;
        const to = @min(index, self.items.items.len - 1);
        if (from == to) return;
        const item = self.items.orderedRemove(from);
        self.items.insertAssumeCapacity(to, item);
        c.gtk_widget_insert_before(item.tab, self.row, if (to + 1 < self.items.items.len) self.items.items[to + 1].tab else null);
        self.follow = true;
        c.gtk_widget_queue_allocate(self.row);
        if (self.host.on_reordered) |cb| cb(self.host.ctx, page, to);
    }

    // ---- names -------------------------------------------------------

    /// A tab came, went or got another name.
    pub fn changed(self: *Strip) void {
        c.gtk_widget_queue_resize(self.row);
        if (self.fit_source == 0 and !self.dead)
            self.fit_source = c.g_idle_add_full(c.G_PRIORITY_HIGH_IDLE, @ptrCast(&onFit), @ptrCast(self), null);
    }

    fn onFit(user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(Strip, user);
        self.fit_source = 0;
        self.fit() catch {};
        return 0;
    }

    /// Give every tab its name: whole when the row has room for all of them, else the longest cut that fits,
    /// and `MIN_LETTERS` once the row scrolls anyway.
    fn fit(self: *Strip) !void {
        const items = self.items.items;
        var buf: [16:0]u8 = undefined;
        c.gtk_label_set_text(self.count, (try std.fmt.bufPrintSentinel(&buf, "{d}", .{items.len}, 0)).ptr);
        c.gtk_widget_set_visible(self.more, @intFromBool(items.len > 1 and self.host.on_list != null));
        if (items.len == 0) return;

        var arena_state = std.heap.ArenaAllocator.init(self.host.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const names = try arena.alloc(tabnames.Name, items.len);
        for (items, names) |it, *n| n.* = self.nameOf(it);
        const room = if (self.room > 0) self.room else 900;

        var letters = try tabnames.longest(arena, names);
        for (0..4) |_| {
            const texts = try tabnames.fit(arena, names, letters);
            var total: f64 = 0;
            var shown: f64 = 0;
            var frame: f64 = 0;
            const lens = try arena.alloc(usize, items.len);
            for (items, texts, lens) |it, text, *len| {
                it.handle.showCut(text);
                const w = natural(it.tab, -1);
                const text_w = natural(@ptrCast(@alignCast(it.handle.label)), -1);
                len.* = std.unicode.utf8CountCodepoints(text) catch text.len;
                total += w;
                shown += text_w;
                frame += w - text_w;
            }
            if (total <= room or letters <= MIN_LETTERS) break;
            var sum: f64 = 0;
            for (lens) |len| sum += @floatFromInt(len);
            const per = @max(1, shown / @max(1, sum));
            var next = letters - 1;
            while (next > MIN_LETTERS) : (next -= 1) {
                var need: f64 = frame;
                for (lens) |len| need += per * @as(f64, @floatFromInt(@min(len, next)));
                if (need <= room) break;
            }
            letters = @max(MIN_LETTERS, next);
        }
    }

    fn nameOf(self: *Strip, it: Item) tabnames.Name {
        const f = self.host.name_of orelse return .{ .text = it.handle.fullTitle() };
        return f(self.host.ctx, it.page);
    }

    // ---- layout ------------------------------------------------------

    fn allocate(self: *Strip, width: c_int, height: c_int) void {
        var x: f64 = 0;
        for (self.items.items) |*it| {
            it.x = x;
            it.w = natural(it.tab, height);
            x += it.w;
        }
        self.content = x;
        const room: f64 = @floatFromInt(width);
        if (room != self.room) {
            // The names were cut for another width.
            self.room = room;
            if (self.fit_source == 0) self.fit_source = c.g_idle_add_full(c.G_PRIORITY_HIGH_IDLE, @ptrCast(&onFit), @ptrCast(self), null);
        }
        if (self.follow) {
            if (self.current) |page| if (self.indexOf(page)) |i| {
                const it = self.items.items[i];
                const lo = it.x + it.w + (if (i + 1 < self.items.items.len) PEEK else 0) - room;
                const hi = it.x - (if (i > 0) PEEK else 0);
                // Both ends when it fits, else its start.
                self.to = @min(@max(self.to, lo), hi);
                self.at = self.to;
            };
        }
        self.to = self.clamp(self.to);
        self.at = self.clamp(self.at);
        const shift = @round(self.at);
        for (self.items.items) |it| {
            const area = c.GtkAllocation{
                .x = @intFromFloat(it.x - shift),
                .y = 0,
                .width = @intFromFloat(it.w),
                .height = height,
            };
            c.gtk_widget_size_allocate(it.tab, &area, -1);
        }
    }

    fn clamp(self: *const Strip, at: f64) f64 {
        return std.math.clamp(at, 0, @max(0, self.content - self.room));
    }

    fn draw(self: *Strip, snapshot: ?*c.GtkSnapshot) void {
        for (self.items.items) |it| {
            if (it.x + it.w <= self.at or it.x >= self.at + self.room) continue;
            c.gtk_widget_snapshot_child(self.row, it.tab, snapshot);
        }
        const h: f32 = @floatFromInt(c.gtk_widget_get_height(self.row));
        // More tabs this way.
        if (self.at > 0.5) shade(snapshot, 0, 14, h, true);
        if (self.at < self.content - self.room - 0.5) shade(snapshot, @floatCast(self.room - 14), 14, h, false);
        if (self.drop_at) |i| {
            const x = if (i < self.items.items.len) self.items.items[i].x else self.content;
            var color: c.GdkRGBA = undefined;
            c.gtk_widget_get_color(self.row, &color);
            const mark = c.graphene_rect_t{
                .origin = .{ .x = @floatCast(std.math.clamp(x - self.at - 1.5, 0, @max(0, self.room - 3))), .y = 2 },
                .size = .{ .width = 3, .height = @max(1, h - 4) },
            };
            c.gtk_snapshot_append_color(snapshot, &color, &mark);
        }
    }

    // ---- scrolling ---------------------------------------------------

    fn onScroll(ctl: *c.GtkEventControllerScroll, dx: f64, dy: f64, user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(Strip, user);
        if (self.content <= self.room) return 0;
        self.follow = false;
        const delta = if (@abs(dy) >= @abs(dx)) dy else dx;
        const notches = c.gtk_event_controller_scroll_get_unit(ctl) == c.GDK_SCROLL_UNIT_WHEEL;
        self.to = self.clamp(self.to + (if (notches) delta * NOTCH else delta));
        // A finger is followed at once; a notch glides there.
        if (!notches) {
            self.at = self.to;
            c.gtk_widget_queue_allocate(self.row);
        } else self.glide();
        return 1;
    }

    fn glide(self: *Strip) void {
        if (self.tick != 0) return;
        self.tick = c.gtk_widget_add_tick_callback(self.row, @ptrCast(&onTick), @ptrCast(self), null);
    }

    /// Runs only while the row is moving, so an idle window draws nothing.
    fn onTick(_: *c.GtkWidget, _: *c.GdkFrameClock, user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(Strip, user);
        if (self.pull != 0) self.to = self.clamp(self.to + self.pull);
        const left = self.to - self.at;
        const there = @abs(left) < 1;
        self.at = if (there) self.to else self.at + left * 0.35;
        c.gtk_widget_queue_allocate(self.row);
        if (!there or (self.pull != 0 and self.to > 0 and self.to < self.content - self.room)) return 1;
        self.tick = 0;
        return 0;
    }

    // ---- keys and clicks ---------------------------------------------

    fn onPress(_: *c.GtkGestureClick, _: c_int, _: f64, _: f64, user: ?*anyopaque) callconv(.c) void {
        const handle = cast.userData(TabLabel, user);
        const host = handle.host;
        host.setCurrentPage(handle.page);
        if (host.on_chosen) |cb| cb(host.ctx, handle.page);
    }

    fn onMore(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(Strip, user);
        if (self.host.on_list) |cb| cb(self.host.ctx, self.more);
    }

    /// The arrow keys walk the row while a tab has the keyboard, as in a notebook.
    fn onKey(_: *c.GtkEventControllerKey, keyval: c_uint, _: c_uint, state: c.GdkModifierType, user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(Strip, user);
        if ((state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SHIFT_MASK)) != 0) return 0;
        const page = self.current orelse return 0;
        const i = self.indexOf(page) orelse return 0;
        const next = switch (keyval) {
            c.GDK_KEY_Left => i -| 1,
            c.GDK_KEY_Right => @min(i + 1, self.items.items.len - 1),
            c.GDK_KEY_Home => 0,
            c.GDK_KEY_End => self.items.items.len - 1,
            c.GDK_KEY_Return, c.GDK_KEY_KP_Enter, c.GDK_KEY_space => {
                if (self.host.on_chosen) |cb| cb(self.host.ctx, page);
                return 1;
            },
            else => return 0,
        };
        self.select(self.items.items[next].page);
        _ = c.gtk_widget_grab_focus(self.items.items[next].tab);
        return 1;
    }

    // ---- dragging ----------------------------------------------------

    fn onDragPrepare(src: *c.GtkDragSource, x: f64, y: f64, user: ?*anyopaque) callconv(.c) ?*c.GdkContentProvider {
        const handle = cast.userData(TabLabel, user);
        carried = .{ .host = handle.host, .page = handle.page };
        const tab = c.gtk_event_controller_get_widget(@ptrCast(src));
        if (c.gtk_widget_paintable_new(tab)) |picture| {
            c.gtk_drag_source_set_icon(src, picture, @intFromFloat(x), @intFromFloat(y));
            c.g_object_unref(@ptrCast(picture));
        }
        var value: c.GValue = std.mem.zeroes(c.GValue);
        _ = c.g_value_init(&value, dragType());
        defer c.g_value_unset(&value);
        // Only a mark: what is dragged is `carried`, which forgets a tab that closes meanwhile.
        c.g_value_set_pointer(&value, @ptrCast(handle.host));
        return c.gdk_content_provider_new_for_value(&value);
    }

    fn onDragEnd(_: *c.GtkDragSource, _: *c.GdkDrag, _: c.gboolean, _: ?*anyopaque) callconv(.c) void {
        carried = null;
    }

    fn onDragOver(_: *c.GtkDropTarget, x: f64, _: f64, user: ?*anyopaque) callconv(.c) c.GdkDragAction {
        const self = cast.userData(Strip, user);
        if (carried == null) return 0;
        self.drop_at = self.gapAt(x);
        self.pull = if (x < PULL_ZONE) -9 else if (x > self.room - PULL_ZONE) 9 else 0;
        if (self.pull != 0) {
            self.follow = false;
            self.glide();
        }
        c.gtk_widget_queue_draw(self.row);
        return c.GDK_ACTION_MOVE;
    }

    fn onDragLeave(_: *c.GtkDropTarget, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(Strip, user);
        self.drop_at = null;
        self.pull = 0;
        c.gtk_widget_queue_draw(self.row);
    }

    fn onDrop(_: *c.GtkDropTarget, _: [*c]const c.GValue, x: f64, _: f64, user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(Strip, user);
        self.drop_at = null;
        self.pull = 0;
        const d = takeDragged() orelse return 0;
        const gap = self.gapAt(x);
        if (d.host == self.host) {
            const from = self.indexOf(d.page) orelse return 0;
            // The gap counts the tab itself, which leaves its place.
            self.move(d.page, if (gap > from) gap - 1 else gap);
        } else {
            const cb = self.host.on_dropped orelse return 0;
            cb(self.host.ctx, d.host, d.page, gap);
        }
        return 1;
    }

    /// The gap between tabs nearest to `x` of the row: 0 before the first.
    fn gapAt(self: *const Strip, x: f64) usize {
        const at = x + self.at;
        for (self.items.items, 0..) |it, i| {
            if (at < it.x + it.w / 2) return i;
        }
        return self.items.items.len;
    }
};

/// The dragged tab, for a drop target that is not a row.
pub fn takeDragged() ?Carried {
    const d = carried orelse return null;
    carried = null;
    return d;
}

/// The type a tab is dragged as, inside this program only.
pub fn dragType() c.GType {
    if (drag_type == 0) drag_type = c.g_pointer_type_register_static("SketermDocumentTab");
    return drag_type;
}

// ======================================================================
// The row widget
// ======================================================================

fn node(gtype: c.GType, css_name: [*:0]const u8, role: c_int) *c.GtkWidget {
    return @ptrCast(@alignCast(c.g_object_new(gtype, "css-name", css_name, "accessible-role", role, @as([*c]const u8, null))));
}

fn natural(w: *c.GtkWidget, height: c_int) f64 {
    var nat: c_int = 0;
    c.gtk_widget_measure(w, c.GTK_ORIENTATION_HORIZONTAL, height, null, &nat, null, null);
    return @floatFromInt(nat);
}

fn shade(snapshot: ?*c.GtkSnapshot, x: f32, w: f32, h: f32, from_left: bool) void {
    const dark = c.GdkRGBA{ .red = 0, .green = 0, .blue = 0, .alpha = 0.35 };
    const none = c.GdkRGBA{ .red = 0, .green = 0, .blue = 0, .alpha = 0 };
    const stops = [2]c.GskColorStop{
        .{ .offset = 0, .color = if (from_left) dark else none },
        .{ .offset = 1, .color = if (from_left) none else dark },
    };
    const area = c.graphene_rect_t{ .origin = .{ .x = x, .y = 0 }, .size = .{ .width = w, .height = h } };
    const start = c.graphene_point_t{ .x = x, .y = 0 };
    const end = c.graphene_point_t{ .x = x + w, .y = 0 };
    c.gtk_snapshot_append_linear_gradient(snapshot, &area, &start, &end, &stops, stops.len);
}

fn rowType() c.GType {
    if (row_type == 0) row_type = c.g_type_register_static_simple(
        c.gtk_widget_get_type(),
        "SketermTabRow",
        @sizeOf(c.GtkWidgetClass),
        rowClassInit,
        @sizeOf(c.GtkWidget),
        null,
        c.G_TYPE_FLAG_NONE,
    );
    return row_type;
}

fn rowClassInit(klass: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    const wc: *c.GtkWidgetClass = @ptrCast(@alignCast(klass));
    wc.measure = rowMeasure;
    wc.size_allocate = rowAllocate;
    wc.snapshot = rowSnapshot;
    const oc: *c.GObjectClass = @ptrCast(@alignCast(klass));
    parent_dispose = oc.dispose;
    oc.dispose = rowDispose;
}

fn stripOf(widget: [*c]c.GtkWidget) ?*Strip {
    return @ptrCast(@alignCast(c.g_object_get_data(@ptrCast(@alignCast(widget)), STRIP_KEY) orelse return null));
}

fn rowMeasure(widget: [*c]c.GtkWidget, orientation: c.GtkOrientation, for_size: c_int, minimum: [*c]c_int, nat: [*c]c_int, min_base: [*c]c_int, nat_base: [*c]c_int) callconv(.c) void {
    var least: c_int = 0;
    var want: c_int = 0;
    var child = c.gtk_widget_get_first_child(widget);
    while (child != null) : (child = c.gtk_widget_get_next_sibling(child)) {
        var a: c_int = 0;
        var b: c_int = 0;
        if (orientation == c.GTK_ORIENTATION_HORIZONTAL) {
            c.gtk_widget_measure(child, orientation, for_size, null, &b, null, null);
            want += b;
        } else {
            c.gtk_widget_measure(child, orientation, -1, &a, &b, null, null);
            least = @max(least, a);
            want = @max(want, b);
        }
    }
    if (orientation == c.GTK_ORIENTATION_VERTICAL) if (stripOf(widget)) |s| {
        if (c.gtk_widget_get_first_child(widget) != null) s.tall = @max(1, want) else {
            least = s.tall;
            want = s.tall;
        }
    };
    // The row scrolls, so any width will do.
    if (minimum != null) minimum.* = least;
    if (nat != null) nat.* = want;
    if (min_base != null) min_base.* = -1;
    if (nat_base != null) nat_base.* = -1;
}

fn rowAllocate(widget: [*c]c.GtkWidget, width: c_int, height: c_int, _: c_int) callconv(.c) void {
    if (stripOf(widget)) |s| s.allocate(width, height);
}

fn rowSnapshot(widget: [*c]c.GtkWidget, snapshot: ?*c.GtkSnapshot) callconv(.c) void {
    if (stripOf(widget)) |s| s.draw(snapshot);
}

fn rowDispose(object: [*c]c.GObject) callconv(.c) void {
    if (stripOf(@ptrCast(@alignCast(object)))) |s| {
        s.stop();
        s.dead = true;
        s.items.clearRetainingCapacity();
        c.g_object_set_data(object, STRIP_KEY, null);
    }
    while (c.gtk_widget_get_first_child(@ptrCast(@alignCast(object)))) |child| c.gtk_widget_unparent(child);
    if (parent_dispose) |f| f(object);
}
