//! The minimap: the whole document in miniature at the editor's right
//! edge, in the scroll bar's place. A click goes there, a drag scrolls.
//!
//! `editor/minimap.zig` has the lines. Here they become ONE texture,
//! made anew only when a line, a mark or the height changed; scrolling
//! moves the frame drawn over it and nothing else. The work is done in
//! slices of a few milliseconds between frames, never inside one.
//!
//! The editor tells of nothing by itself: every frame it draws ends in
//! `afterFrame`, which compares what the map was made from (`Key`) with
//! what there is now. A change that shows in the text cannot be missed.
//!
//! The widget finds the view through its own data, taken away in
//! `sever`; the view holds a reference, so there is always a widget to
//! take it from.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const minimap = @import("../editor/minimap.zig");
const theme_mod = @import("../editor/theme.zig");
const ev = @import("editorview.zig");
const EditorView = ev.EditorView;
const ETab = ev.ETab;

/// Logical pixels.
const WIDTH_PX: c_int = 84;
/// Device pixels a line takes at most, the space below it included.
const LINE_PX: usize = 3;
/// How strong the letters are: a line of text is a grey stroke here.
const TEXT_ALPHA: f32 = 0.72;
/// Work done between two frames, and the time between.
const SLICE_US: i64 = 3_000;
const SLICE_EVERY_MS: c_uint = 15;
/// After a pause in typing this long every colour is looked up again: a
/// quote opened above changes what is below it.
const QUIET_MS: c_uint = 1500;
/// Documents whose lines are kept; the others are read again when shown.
const KEPT_TABS: usize = 8;
/// More finds than this are not all marked.
const MAX_MARKS: usize = 20_000;

const VIEW_DATA = "sketerm-minimap-view";

/// What a picture was made from.
const Key = struct {
    tab: u64 = 0,
    revision: u64 = 0,
    colours: u64 = 0,
    theme: usize = 0,
    matches: usize = 0,
    match_count: usize = 0,
    current: usize = 0,
    changes: usize = 0,
    change_count: usize = 0,
    problems: usize = 0,
    problem_count: usize = 0,
    rows: usize = 0,
};

/// The visible part, in lines from the top.
const Seen = struct { from: f64 = 0, to: f64 = 0 };

pub const State = struct {
    /// A reference of our own; null after `sever`.
    widget: ?*c.GtkWidget = null,
    /// Shown; `chosen` when somebody said so for this view.
    on: bool = false,
    chosen: bool = false,
    key: Key = .{},
    seen: Seen = .{},
    texture: ?*c.GdkTexture = null,
    /// Rows the texture has.
    rows: usize = 0,
    /// The texture is behind on something that is not a line.
    stale: bool = false,
    /// Highlighter generation the coloured lines are from.
    colours: u64 = 0,
    work_timer: c_uint = 0,
    quiet_timer: c_uint = 0,
    /// Where in the visible part a drag took hold, in lines.
    grip: f64 = 0,
};

// ---- the widget ------------------------------------------------------

var gtype: c.GType = 0;

fn classInit(klass: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    const widget_class: *c.GtkWidgetClass = @ptrCast(@alignCast(klass.?));
    widget_class.snapshot = @ptrCast(&snapshot);
}

/// Made with the view, before anything is in it.
pub fn build(view: *EditorView) *c.GtkWidget {
    if (gtype == 0) gtype = c.g_type_register_static_simple(c.gtk_widget_get_type(), "SketermMinimap", @sizeOf(c.GtkWidgetClass), classInit, @sizeOf(c.GtkWidget), null, c.G_TYPE_FLAG_NONE);
    const w: *c.GtkWidget = @ptrCast(@alignCast(c.g_object_new(gtype, @as([*c]const u8, null))));
    c.gtk_widget_set_size_request(w, WIDTH_PX, -1);
    c.gtk_widget_set_vexpand(w, 1);
    c.gtk_widget_set_visible(w, 0);
    c.g_object_set_data(@ptrCast(@alignCast(w)), VIEW_DATA, @ptrCast(view));
    view.mini.widget = @ptrCast(@alignCast(c.g_object_ref_sink(@ptrCast(w))));

    const drag = c.gtk_gesture_drag_new();
    _ = c.g_signal_connect_data(drag, "drag-begin", @ptrCast(&onDragBegin), @ptrCast(w), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(drag, "drag-update", @ptrCast(&onDragUpdate), @ptrCast(w), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(w, @ptrCast(drag));
    const scroll = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_VERTICAL);
    _ = c.g_signal_connect_data(scroll, "scroll", @ptrCast(&onScroll), @ptrCast(w), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(w, @ptrCast(scroll));
    return w;
}

fn viewOf(w: *c.GtkWidget) ?*EditorView {
    const data = c.g_object_get_data(@ptrCast(@alignCast(w)), VIEW_DATA) orelse return null;
    return @ptrCast(@alignCast(data));
}

/// The view is going. Idempotent.
pub fn sever(view: *EditorView) void {
    const s = &view.mini;
    stopTimers(s);
    if (s.widget) |w| {
        c.g_object_set_data(@ptrCast(@alignCast(w)), VIEW_DATA, null);
        c.g_object_unref(@ptrCast(w));
        s.widget = null;
    }
    if (s.texture) |tx| c.g_object_unref(@ptrCast(tx));
    s.texture = null;
}

fn stopTimers(s: *State) void {
    if (s.work_timer != 0) _ = c.g_source_remove(s.work_timer);
    if (s.quiet_timer != 0) _ = c.g_source_remove(s.quiet_timer);
    s.work_timer = 0;
    s.quiet_timer = 0;
}

/// Show the map or the scroll bar, one of the two.
pub fn setOn(view: *EditorView, on: bool) void {
    const s = &view.mini;
    const w = s.widget orelse return;
    if (s.on == on) return;
    s.on = on;
    c.gtk_widget_set_visible(w, @intFromBool(on));
    c.gtk_widget_set_visible(view.vscroll, @intFromBool(!on));
    if (!on) {
        stopTimers(s);
        for (view.tabs.items) |t| t.mini.drop();
        if (s.texture) |tx| c.g_object_unref(@ptrCast(tx));
        s.texture = null;
        s.key = .{};
    }
    view.queueRender();
}

pub fn toggle(view: *EditorView) void {
    view.mini.chosen = true;
    setOn(view, !view.mini.on);
}

// ---- keeping up ------------------------------------------------------

fn keyOf(view: *EditorView, tab: *ETab) Key {
    const problems = if (view.lsp) |m| m.diagnosticsFor(tab) else &.{};
    const changes = if (view.git_gutter) tab.git.list.items else &.{};
    return .{
        .tab = tab.id,
        .revision = tab.doc.revision,
        .colours = if (tab.file.hl) |h| h.gen else 0,
        .theme = @intFromPtr(view.theme),
        .matches = @intFromPtr(tab.matches.ptr),
        .match_count = tab.matches.len,
        .current = tab.current_match orelse std.math.maxInt(usize),
        .changes = @intFromPtr(changes.ptr),
        .change_count = changes.len,
        .problems = @intFromPtr(problems.ptr),
        .problem_count = problems.len,
        .rows = heightPx(view),
    };
}

/// Device pixels.
fn heightPx(view: *EditorView) usize {
    const w = view.mini.widget orelse return 0;
    return @intCast(@max(0, c.gtk_widget_get_height(w) * c.gtk_widget_get_scale_factor(w)));
}

/// The end of every frame the editor draws. Nothing may be redrawn from
/// in here, so whatever there is to do is left to `onWork`.
pub fn afterFrame(view: *EditorView, tab: *ETab) void {
    const s = &view.mini;
    if (!s.on or s.widget == null) return;
    const key = keyOf(view, tab);
    const seen = seenOf(view, tab);
    if (!std.meta.eql(key, s.key)) {
        if (key.tab != s.key.tab) dropOldest(view);
        if (key.tab == s.key.tab and key.colours != s.colours and s.colours != 0) {
            // The lines just typed get their colours at once; the rest
            // when typing pauses.
            if (s.quiet_timer != 0) _ = c.g_source_remove(s.quiet_timer);
            s.quiet_timer = c.g_timeout_add(QUIET_MS, @ptrCast(&onQuiet), @ptrCast(view));
        }
        s.colours = key.colours;
        s.key = key;
        s.stale = true;
    } else if (std.meta.eql(seen, s.seen)) return;
    s.seen = seen;
    schedule(view, 0);
}

fn schedule(view: *EditorView, ms: c_uint) void {
    if (view.mini.work_timer != 0) return;
    // Below the frame clock, so that work never comes before a frame.
    view.mini.work_timer = c.g_timeout_add_full(c.G_PRIORITY_DEFAULT_IDLE, ms, @ptrCast(&onWork), @ptrCast(view), null);
}

fn onQuiet(user: ?*anyopaque) callconv(.c) c.gboolean {
    const view = cast.userData(EditorView, user);
    view.mini.quiet_timer = 0;
    if (view.active) |tab| tab.mini.recolour();
    schedule(view, 0);
    return 0;
}

fn onWork(user: ?*anyopaque) callconv(.c) c.gboolean {
    const view = cast.userData(EditorView, user);
    const s = &view.mini;
    s.work_timer = 0;
    const w = s.widget orelse return 0;
    const tab = view.active orelse return 0;
    // Out of memory: an older picture, and the next change tries again.
    const more = tab.mini.step(tab.doc, tab.file.hl, tab.layout.tab_cols, SLICE_US) catch false;
    if (s.stale or tab.mini.changed) draw(view, tab) catch {};
    c.gtk_widget_queue_draw(w);
    if (more) schedule(view, SLICE_EVERY_MS);
    return 0;
}

fn dropOldest(view: *EditorView) void {
    const newest = view.tabs.items.len;
    if (newest <= KEPT_TABS) return;
    for (view.tabs.items) |t| {
        var later: usize = 0;
        for (view.tabs.items) |o| {
            if (o.last_used > t.last_used) later += 1;
        }
        if (later >= KEPT_TABS) t.mini.drop();
    }
}

fn seenOf(view: *EditorView, tab: *ETab) Seen {
    const span = view.visibleLineSpanPublic(tab);
    const rows: f64 = @floatFromInt(@max(1, tab.rows.rowsOf(tab.anchor.line)));
    return .{
        .from = @as(f64, @floatFromInt(tab.anchor.line)) + @as(f64, @floatFromInt(tab.anchor.row)) / rows,
        .to = @floatFromInt(span.to + 1),
    };
}

// ---- the picture -----------------------------------------------------

fn draw(view: *EditorView, tab: *ETab) !void {
    const s = &view.mini;
    const map = &tab.mini;
    s.stale = false;
    s.rows = map.rowsFor(heightPx(view), LINE_PX);
    if (s.texture) |tx| c.g_object_unref(@ptrCast(tx));
    s.texture = null;
    if (s.rows == 0) return;

    const len = s.rows * minimap.WIDTH * @sizeOf(minimap.Pixel);
    const raw = c.g_try_malloc(len) orelse return error.OutOfMemory;
    const pixels = @as([*]minimap.Pixel, @ptrCast(raw))[0 .. s.rows * minimap.WIDTH];
    map.compose(pixels, s.rows, &paletteOf(view.theme));
    paintMarks(view, tab, pixels);
    const bytes = c.g_bytes_new_take(raw, len);
    defer c.g_bytes_unref(bytes);
    s.texture = @ptrCast(@alignCast(c.gdk_memory_texture_new(
        @intCast(minimap.WIDTH),
        @intCast(s.rows),
        c.GDK_MEMORY_R8G8B8A8_PREMULTIPLIED,
        bytes,
        minimap.WIDTH * @sizeOf(minimap.Pixel),
    )));
}

fn paletteOf(theme: *const theme_mod.Theme) minimap.Palette {
    var out: minimap.Palette = undefined;
    out[0] = .{ 0, 0, 0, 0 };
    for (out[1..], 0..) |*px, kind| {
        const known = kind < @import("../editor/syntax.zig").KIND_COUNT;
        px.* = minimap.pixel(if (known) theme.colorOf(@enumFromInt(kind)) else theme.fg, TEXT_ALPHA);
    }
    return out;
}

/// What the text has marks for: changed lines at the left; finds and
/// problems at the right, the worst on top.
fn paintMarks(view: *EditorView, tab: *ETab, pixels: []minimap.Pixel) void {
    const rows = view.mini.rows;
    const scale: usize = @intCast(@max(1, c.gtk_widget_get_scale_factor(view.mini.widget.?)));
    const least = 2 * scale;
    const colors = &view.colors;
    var buf: [256]minimap.Mark = undefined;
    var marks: std.ArrayList(minimap.Mark) = .initBuffer(&buf);

    const Put = struct {
        map: *const minimap.Map,
        doc: *const @import("../editor/document.zig").Document,
        pixels: []minimap.Pixel,
        rows: usize,
        least: usize,
        list: *std.ArrayList(minimap.Mark),

        fn add(self: @This(), start: usize, end: usize, color: [4]f32, change: bool) void {
            if (self.list.items.len == self.list.capacity) self.flush();
            const from = self.doc.rope.newlinesBefore(@min(start, self.doc.rope.len()));
            const to = if (end <= start) from else self.doc.rope.newlinesBefore(@min(end, self.doc.rope.len()));
            self.list.appendAssumeCapacity(.{
                .from = from,
                .to = to + 1,
                // The text's own marks are see-through; these stand alone.
                .color = minimap.pixel(.{ color[0], color[1], color[2], 1 }, 0.95),
                .change = change,
            });
        }

        fn flush(self: @This()) void {
            minimap.paintMarks(self.map, self.pixels, self.rows, self.list.items, self.least);
            self.list.clearRetainingCapacity();
        }
    };
    const put = Put{ .map = &tab.mini, .doc = tab.doc, .pixels = pixels, .rows = rows, .least = least, .list = &marks };

    if (view.git_gutter) for (tab.git.list.items) |m| put.add(m.anchor, m.anchor, colors.gitColor(m.kind), true);
    const every = tab.matches.len / MAX_MARKS + 1;
    var i: usize = 0;
    while (i < tab.matches.len) : (i += every) put.add(tab.matches[i].start, tab.matches[i].end, colors.match, false);
    if (view.lsp) |lsp| {
        const problems = lsp.diagnosticsFor(tab);
        for ([_]@import("../lsp/diagnostics.zig").Severity{ .information, .warning, .err }) |severity| {
            for (problems) |d| {
                if (d.severity == severity) put.add(d.start, d.end, colors.diagColor(severity), false);
            }
        }
    }
    if (tab.current_match) |at| {
        if (at < tab.matches.len) put.add(tab.matches[at].start, tab.matches[at].end, colors.caret, false);
    }
    put.flush();
}

fn rect(x: f32, y: f32, w: f32, h: f32) c.graphene_rect_t {
    return .{ .origin = .{ .x = x, .y = y }, .size = .{ .width = w, .height = h } };
}

fn rgba(color: [4]f32, alpha: f32) c.GdkRGBA {
    return .{ .red = color[0], .green = color[1], .blue = color[2], .alpha = alpha };
}

fn snapshot(widget: *c.GtkWidget, snap: *c.GtkSnapshot) callconv(.c) void {
    const view = viewOf(widget) orelse return;
    const s = &view.mini;
    const w: f32 = @floatFromInt(c.gtk_widget_get_width(widget));
    const h: f32 = @floatFromInt(c.gtk_widget_get_height(widget));
    c.gtk_snapshot_append_color(snap, &rgba(view.theme.bg, 1), &rect(0, 0, w, h));
    c.gtk_snapshot_append_color(snap, &rgba(view.theme.gutter_bg, 1), &rect(0, 0, 1, h));
    const texture = s.texture orelse return;
    const scale: f32 = @floatFromInt(@max(1, c.gtk_widget_get_scale_factor(widget)));
    const drawn = @as(f32, @floatFromInt(s.rows)) / scale;
    c.gtk_snapshot_append_texture(snap, texture, &rect(1, 0, w - 1, drawn));

    const lines = lineCount(view) orelse return;
    const top: f32 = @floatCast(s.seen.from / lines * drawn);
    const bottom: f32 = @floatCast(s.seen.to / lines * drawn);
    const frame_h = @max(8, @min(bottom, drawn) - top);
    const frame = rect(1, @min(top, @max(0, drawn - frame_h)), w - 1, frame_h);
    const color = view.theme.selection;
    c.gtk_snapshot_append_color(snap, &rgba(color, 0.35), &frame);
    var outline: c.GskRoundedRect = undefined;
    _ = c.gsk_rounded_rect_init_from_rect(&outline, &frame, 2);
    const line = rgba(color, 1);
    c.gtk_snapshot_append_border(snap, &outline, &[4]f32{ 1, 1, 1, 1 }, &[4]c.GdkRGBA{ line, line, line, line });
}

fn lineCount(view: *EditorView) ?f64 {
    const tab = view.active orelse return null;
    return @floatFromInt(@max(1, tab.mini.lines));
}

// ---- going there -----------------------------------------------------

/// The line at `y`, a part of a line included.
fn lineAt(view: *EditorView, widget: *c.GtkWidget, y: f64) ?f64 {
    const s = &view.mini;
    if (s.rows == 0) return null;
    const scale: f64 = @floatFromInt(@max(1, c.gtk_widget_get_scale_factor(widget)));
    const lines = lineCount(view) orelse return null;
    return y * scale / @as(f64, @floatFromInt(s.rows)) * lines;
}

fn onDragBegin(_: *c.GtkGestureDrag, _: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
    const widget: *c.GtkWidget = @ptrCast(@alignCast(user.?));
    const view = viewOf(widget) orelse return;
    const line = lineAt(view, widget, y) orelse return;
    const s = &view.mini;
    if (line >= s.seen.from and line < s.seen.to) {
        s.grip = line - s.seen.from;
    } else {
        // What was clicked comes to the middle, and is held there.
        s.grip = (s.seen.to - s.seen.from) / 2;
        view.showLineAtTop(line - s.grip);
    }
    view.focusFace();
}

fn onDragUpdate(drag: *c.GtkGestureDrag, _: f64, dy: f64, user: ?*anyopaque) callconv(.c) void {
    const widget: *c.GtkWidget = @ptrCast(@alignCast(user.?));
    const view = viewOf(widget) orelse return;
    var x0: f64 = 0;
    var y0: f64 = 0;
    if (c.gtk_gesture_drag_get_start_point(drag, &x0, &y0) == 0) return;
    const line = lineAt(view, widget, y0 + dy) orelse return;
    view.showLineAtTop(line - view.mini.grip);
}

fn onScroll(ctl: *c.GtkEventControllerScroll, dx: f64, dy: f64, user: ?*anyopaque) callconv(.c) c.gboolean {
    const view = viewOf(@ptrCast(@alignCast(user.?))) orelse return 0;
    return EditorView.onScroll(ctl, dx, dy, @ptrCast(view));
}
