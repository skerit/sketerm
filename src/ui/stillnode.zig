//! A widget's own render tree, kept still under an animation.
//!
//! What moves inside of a widget makes GTK take the whole widget again: its
//! CSS background and border, its text, for every frame. A theme that gives
//! it a `border-image` makes that dear. GTK draws one through cairo, and GSK
//! draws a cairo node anew, in software, in every frame that touches it.
//! Thirteen glowing tabs at 30 frames per second cost 40% of a processor
//! core that way, day and night (27 December 2026).
//!
//! So the widget is left alone. It draws an invisible node where the
//! animation belongs (`slot`), GTK keeps its tree for as long as nothing in
//! it changes, and its parent paints that tree with the slot filled
//! (`replace`) and the cairo parts as pictures, drawn once (`Still`).

const std = @import("std");
const c = @import("../c.zig").c;

pub const Node = c.GskRenderNode;

/// The coordinates of a widget on its surface: a picture is drawn for the
/// very pixels it is shown on, so that no pixel changes when one takes the
/// place of the cairo node.
pub const Place = struct {
    /// Device pixels per logical one; 0 where no picture can be exact.
    scale: f64,
    x: f64,
    y: f64,

    pub fn of(widget: *c.GtkWidget) ?Place {
        const native = c.gtk_widget_get_native(widget) orelse return null;
        const surface = c.gtk_native_get_surface(native) orelse return null;
        const zero: c.graphene_point_t = .{ .x = 0, .y = 0 };
        var at: c.graphene_point_t = undefined;
        if (c.gtk_widget_compute_point(widget, @ptrCast(@alignCast(native)), &zero, &at) == 0) return null;
        var dx: f64 = 0;
        var dy: f64 = 0;
        c.gtk_native_get_surface_transform(native, &dx, &dy);
        return .{ .scale = c.gdk_surface_get_scale(surface), .x = at.x + dx, .y = at.y + dy };
    }
};

/// The node a widget puts where `replace` is to put something: it shows
/// nothing, and has the bounds of what comes there, so that GTK clips the
/// one as it would the other. Owned by the caller.
pub fn slot(bounds: *const c.graphene_rect_t) ?*Node {
    const nothing: c.GdkRGBA = .{ .red = 0, .green = 0, .blue = 0, .alpha = 0 };
    return c.gsk_color_node_new(&nothing, bounds);
}

/// `node` with `to` where `from` stands, owned by the caller. Null when
/// `from` is not found: under a kind of node that `rewrite` does not know.
pub fn replace(node: *Node, from: *Node, to: *Node) ?*Node {
    const Swap = struct {
        from: *Node,
        to: *Node,
        fn leaf(self: @This(), n: *Node, _: Place) ?*Node {
            return if (n == self.from) c.gsk_render_node_ref(self.to) else null;
        }
    };
    return rewrite(node, .{ .scale = 0, .x = 0, .y = 0 }, Swap{ .from = from, .to = to });
}

/// The tree of one widget with its cairo parts as pictures, for as long as
/// GTK hands out the same tree.
pub const Still = struct {
    /// Owned, so that no later node can have its address.
    source: ?*Node = null,
    /// Owned. Null when `source` has no cairo parts.
    pictured: ?*Node = null,
    place: Place = .{ .scale = 0, .x = 0, .y = 0 },

    /// `node` to paint at `place`; borrowed, until the next call.
    pub fn of(self: *Still, node: *Node, place: Place) *Node {
        const known = if (self.source) |s| same(s, node) and std.meta.eql(self.place, place) else false;
        if (!known) {
            const pictured = rewrite(node, place, Pictures{});
            const source = c.gsk_render_node_ref(node);
            self.clear();
            self.* = .{ .source = source, .pictured = pictured, .place = place };
        }
        return self.pictured orelse node;
    }

    pub fn clear(self: *Still) void {
        if (self.source) |n| c.gsk_render_node_unref(n);
        if (self.pictured) |n| c.gsk_render_node_unref(n);
        self.* = .{};
    }
};

/// Whether two trees paint the same: the parent wraps a widget's tree in a
/// new transform or container each time it asks for it.
fn same(a: *Node, b: *Node) bool {
    if (a == b) return true;
    const kind = c.gsk_render_node_get_node_type(a);
    if (kind != c.gsk_render_node_get_node_type(b)) return false;
    switch (kind) {
        c.GSK_TRANSFORM_NODE => {
            if (c.gsk_transform_equal(c.gsk_transform_node_get_transform(a), c.gsk_transform_node_get_transform(b)) == 0) return false;
            return same(c.gsk_transform_node_get_child(a).?, c.gsk_transform_node_get_child(b).?);
        },
        c.GSK_CONTAINER_NODE => {
            const n = c.gsk_container_node_get_n_children(a);
            if (n != c.gsk_container_node_get_n_children(b)) return false;
            for (0..n) |i| {
                if (c.gsk_container_node_get_child(a, @intCast(i)) != c.gsk_container_node_get_child(b, @intCast(i))) return false;
            }
            return true;
        },
        else => return false,
    }
}

/// Children of one container; a widget has a few.
const MAX_CHILDREN = 64;

/// `node` with everything exchanged that `with.leaf` returns a node for,
/// owned by the caller; null when that is nothing.
fn rewrite(node: *Node, place: Place, with: anytype) ?*Node {
    if (with.leaf(node, place)) |new| return new;
    switch (c.gsk_render_node_get_node_type(node)) {
        c.GSK_CONTAINER_NODE => {
            const n = c.gsk_container_node_get_n_children(node);
            if (n > MAX_CHILDREN) return null;
            var children: [MAX_CHILDREN]?*Node = undefined;
            var changed = false;
            for (children[0..n], 0..) |*to, i| {
                const child = c.gsk_container_node_get_child(node, @intCast(i)).?;
                const new = rewrite(child, place, with);
                changed = changed or new != null;
                to.* = new orelse c.gsk_render_node_ref(child);
            }
            defer for (children[0..n]) |child| c.gsk_render_node_unref(child);
            return if (changed) c.gsk_container_node_new(&children, n) else null;
        },
        c.GSK_TRANSFORM_NODE => {
            const transform = c.gsk_transform_node_get_transform(node);
            var inner = place;
            if (c.gsk_transform_get_category(transform) >= c.GSK_TRANSFORM_CATEGORY_2D_TRANSLATE) {
                var dx: f32 = 0;
                var dy: f32 = 0;
                c.gsk_transform_to_translate(transform, &dx, &dy);
                inner.x += dx;
                inner.y += dy;
            } else inner.scale = 0;
            const child = rewrite(c.gsk_transform_node_get_child(node).?, inner, with) orelse return null;
            defer c.gsk_render_node_unref(child);
            return c.gsk_transform_node_new(child, transform);
        },
        c.GSK_CLIP_NODE => {
            const child = rewrite(c.gsk_clip_node_get_child(node).?, place, with) orelse return null;
            defer c.gsk_render_node_unref(child);
            return c.gsk_clip_node_new(child, c.gsk_clip_node_get_clip(node));
        },
        c.GSK_ROUNDED_CLIP_NODE => {
            const child = rewrite(c.gsk_rounded_clip_node_get_child(node).?, place, with) orelse return null;
            defer c.gsk_render_node_unref(child);
            return c.gsk_rounded_clip_node_new(child, c.gsk_rounded_clip_node_get_clip(node));
        },
        c.GSK_OPACITY_NODE => {
            const child = rewrite(c.gsk_opacity_node_get_child(node).?, place, with) orelse return null;
            defer c.gsk_render_node_unref(child);
            return c.gsk_opacity_node_new(child, c.gsk_opacity_node_get_opacity(node));
        },
        c.GSK_DEBUG_NODE => return rewrite(c.gsk_debug_node_get_child(node).?, place, with),
        else => return null,
    }
}

const Pictures = struct {
    fn leaf(_: Pictures, node: *Node, place: Place) ?*Node {
        if (place.scale <= 0 or c.gsk_render_node_get_node_type(node) != c.GSK_CAIRO_NODE) return null;
        return picture(node, place);
    }
};

/// `node` as a texture that has one texel for each pixel it covers.
fn picture(node: *Node, place: Place) ?*Node {
    var bounds: c.graphene_rect_t = undefined;
    c.gsk_render_node_get_bounds(node, &bounds);
    const across = Pixels.cover(place.x + bounds.origin.x, bounds.size.width, place.scale) orelse return null;
    const down = Pixels.cover(place.y + bounds.origin.y, bounds.size.height, place.scale) orelse return null;

    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, across.count, down.count);
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface);
    c.cairo_translate(cr, -across.first, -down.first);
    c.cairo_scale(cr, place.scale, place.scale);
    c.cairo_translate(cr, place.x, place.y);
    c.gsk_render_node_draw(node, cr);
    const drawn = c.cairo_status(cr) == c.CAIRO_STATUS_SUCCESS;
    c.cairo_destroy(cr);
    c.cairo_surface_flush(surface);
    if (!drawn) return null;

    const stride: usize = @intCast(c.cairo_image_surface_get_stride(surface));
    const bytes = c.g_bytes_new(c.cairo_image_surface_get_data(surface), stride * @as(usize, @intCast(down.count))) orelse return null;
    defer c.g_bytes_unref(bytes);
    const texture = c.gdk_memory_texture_new(across.count, down.count, c.GDK_MEMORY_DEFAULT, bytes, stride) orelse return null;
    defer c.g_object_unref(texture);
    const covered: c.graphene_rect_t = .{
        .origin = .{ .x = @floatCast(across.first / place.scale - place.x), .y = @floatCast(down.first / place.scale - place.y) },
        .size = .{
            .width = @floatCast(@as(f64, @floatFromInt(across.count)) / place.scale),
            .height = @floatCast(@as(f64, @floatFromInt(down.count)) / place.scale),
        },
    };
    const whole = c.gsk_texture_node_new(texture, &covered) orelse return null;
    // GSK fades the pixels at an edge that is not on the grid, where the
    // cairo node ends; the picture ends at the pixel after it.
    if (c.graphene_rect_equal(&covered, &bounds)) return whole;
    defer c.gsk_render_node_unref(whole);
    return c.gsk_clip_node_new(whole, &bounds);
}

/// The whole pixels that a length covers.
const Pixels = struct {
    first: f64,
    count: c_int,

    /// More than any widget this is for; a picture of that takes memory.
    const MAX: f64 = 8192;

    fn cover(start: f64, length: f64, scale: f64) ?Pixels {
        // A logical coordinate is an f32: a hair over the edge is on it.
        const HAIR = 1.0 / 256.0;
        const first = @floor(start * scale + HAIR);
        const count = @ceil((start + length) * scale - HAIR) - first;
        if (!(count >= 1 and count <= MAX)) return null;
        return .{ .first = first, .count = @intFromFloat(count) };
    }
};

// -- tests --------------------------------------------------------------

const testing = std.testing;

fn rect(x: f32, y: f32, w: f32, h: f32) c.graphene_rect_t {
    return .{ .origin = .{ .x = x, .y = y }, .size = .{ .width = w, .height = h } };
}

/// A tab as GTK draws one: a background, a border drawn by cairo, and the
/// slot below a round clip, at an offset in the strip.
const Tab = struct {
    node: *Node,
    border: *Node,
    slot: *Node,

    const W = 60;
    const H = 24;

    fn init() Tab {
        // Before GTK is initialised GSK (4.16) knows no nodes, and ends the program.
        _ = c.gsk_color_node_get_type();
        const all = rect(0, 0, W, H);
        const back = c.gsk_color_node_new(&.{ .red = 0.1, .green = 0.1, .blue = 0.3, .alpha = 1 }, &all).?;
        defer c.gsk_render_node_unref(back);
        const border = c.gsk_cairo_node_new(&all).?;
        const cr = c.gsk_cairo_node_get_draw_context(border);
        c.cairo_set_source_rgba(cr, 1, 0.5, 0.7, 1);
        c.cairo_rectangle(cr, 0, 0, W, 6);
        c.cairo_rectangle(cr, 0, 0, 6, H);
        c.cairo_fill(cr);
        c.cairo_destroy(cr);
        const inside = rect(2, 2, W - 4, H - 2);
        const gap = slot(&inside).?;
        var round: c.GskRoundedRect = undefined;
        _ = c.gsk_rounded_rect_init_from_rect(&round, &inside, 5);
        const clipped = c.gsk_rounded_clip_node_new(gap, &round).?;
        defer c.gsk_render_node_unref(clipped);
        var parts = [_]?*Node{ back, border, clipped };
        const tab = c.gsk_container_node_new(&parts, parts.len).?;
        defer c.gsk_render_node_unref(tab);
        return .{ .node = moved(tab, 7, 3), .border = border, .slot = gap };
    }

    fn deinit(self: Tab) void {
        c.gsk_render_node_unref(self.node);
        c.gsk_render_node_unref(self.border);
        c.gsk_render_node_unref(self.slot);
    }
};

fn moved(node: *Node, x: f32, y: f32) *Node {
    const transform = c.gsk_transform_translate(null, &.{ .x = x, .y = y });
    defer c.gsk_transform_unref(transform);
    return c.gsk_transform_node_new(node, transform).?;
}

/// The pixels of `node` on a surface with this scale.
fn paint(node: *Node, place: Place, pixels: *[120 * 60]u32) void {
    @memset(pixels, 0);
    const surface = c.cairo_image_surface_create_for_data(@ptrCast(pixels), c.CAIRO_FORMAT_ARGB32, 120, 60, 120 * 4);
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface);
    defer c.cairo_destroy(cr);
    c.cairo_scale(cr, place.scale, place.scale);
    c.cairo_translate(cr, place.x, place.y);
    c.gsk_render_node_draw(node, cr);
    c.cairo_surface_flush(surface);
}

/// The largest difference of one colour channel.
fn difference(a: *const [120 * 60]u32, b: *const [120 * 60]u32) u8 {
    var most: u8 = 0;
    for (std.mem.sliceAsBytes(a), std.mem.sliceAsBytes(b)) |x, y| most = @max(most, @max(x, y) - @min(x, y));
    return most;
}

fn countOf(node: *Node, kind: c_uint) usize {
    if (c.gsk_render_node_get_node_type(node) == kind) return 1;
    return switch (c.gsk_render_node_get_node_type(node)) {
        c.GSK_CONTAINER_NODE => blk: {
            var n: usize = 0;
            for (0..c.gsk_container_node_get_n_children(node)) |i| n += countOf(c.gsk_container_node_get_child(node, @intCast(i)).?, kind);
            break :blk n;
        },
        c.GSK_TRANSFORM_NODE => countOf(c.gsk_transform_node_get_child(node).?, kind),
        c.GSK_CLIP_NODE => countOf(c.gsk_clip_node_get_child(node).?, kind),
        c.GSK_ROUNDED_CLIP_NODE => countOf(c.gsk_rounded_clip_node_get_child(node).?, kind),
        else => 0,
    };
}

test "a picture has the pixels of the cairo node it stands for, at every scale" {
    const tab = Tab.init();
    defer tab.deinit();
    // GSK shows a cairo node clipped to its bounds; cairo itself does not.
    const all = rect(0, 0, Tab.W, Tab.H);
    const shown = c.gsk_clip_node_new(tab.border, &all).?;
    defer c.gsk_render_node_unref(shown);
    var still: Still = .{};
    defer still.clear();
    for ([_]Place{
        .{ .scale = 1, .x = 4, .y = 2 },
        .{ .scale = 1.3, .x = 5, .y = 1 },
        .{ .scale = 1.5, .x = 3, .y = 3 },
        .{ .scale = 2, .x = 0, .y = 0 },
    }) |place| {
        const painted = still.of(tab.border, place);
        try testing.expectEqual(@as(usize, 0), countOf(painted, c.GSK_CAIRO_NODE));
        try testing.expectEqual(@as(usize, 1), countOf(painted, c.GSK_TEXTURE_NODE));
        var want: [120 * 60]u32 = undefined;
        var got: [120 * 60]u32 = undefined;
        paint(shown, place, &want);
        paint(painted, place, &got);
        errdefer std.debug.print("scale {d}: off by {d}\n", .{ place.scale, difference(&want, &got) });
        // Cairo filters a texture a little even at its own size; one that
        // is a pixel off differs by more than 100.
        try testing.expect(difference(&want, &got) <= 8);
    }
}

test "every cairo part of a tree becomes a picture, wherever it is" {
    const tab = Tab.init();
    defer tab.deinit();
    var still: Still = .{};
    defer still.clear();
    const painted = still.of(tab.node, .{ .scale = 1.3, .x = 5, .y = 1 });
    try testing.expectEqual(@as(usize, 1), countOf(tab.node, c.GSK_CAIRO_NODE));
    try testing.expectEqual(@as(usize, 0), countOf(painted, c.GSK_CAIRO_NODE));
    try testing.expectEqual(@as(usize, 1), countOf(painted, c.GSK_TEXTURE_NODE));
}

test "the pictures are drawn once for a tree, and again for another tree or place" {
    const tab = Tab.init();
    defer tab.deinit();
    var still: Still = .{};
    defer still.clear();
    const here: Place = .{ .scale = 1.3, .x = 5, .y = 1 };
    const first = still.of(tab.node, here);
    // The parent asks again: a new wrapper around the tree that GTK kept.
    const again = moved(c.gsk_transform_node_get_child(tab.node).?, 7, 3);
    defer c.gsk_render_node_unref(again);
    try testing.expectEqual(first, still.of(again, here));

    // The scale of another screen, a scrolled strip, a new title.
    const other_scale = still.of(tab.node, .{ .scale = 1.5, .x = 5, .y = 1 });
    try testing.expect(still.place.scale == 1.5);
    _ = c.gsk_render_node_ref(other_scale);
    defer c.gsk_render_node_unref(other_scale);
    const scrolled = moved(c.gsk_transform_node_get_child(tab.node).?, 8, 3);
    defer c.gsk_render_node_unref(scrolled);
    try testing.expect(still.of(scrolled, still.place) != other_scale);
    const next = Tab.init();
    defer next.deinit();
    _ = still.of(next.node, still.place);
    try testing.expectEqual(@as(?*Node, next.node), still.source);
}

test "a tree without cairo parts, or a place without pixels, is painted as it is" {
    const area = rect(0, 0, 10, 10);
    const plain = c.gsk_color_node_new(&.{ .red = 1, .green = 0, .blue = 0, .alpha = 1 }, &area).?;
    defer c.gsk_render_node_unref(plain);
    var still: Still = .{};
    defer still.clear();
    try testing.expectEqual(plain, still.of(plain, .{ .scale = 1, .x = 0, .y = 0 }));
    const tab = Tab.init();
    defer tab.deinit();
    try testing.expectEqual(tab.node, still.of(tab.node, .{ .scale = 0, .x = 0, .y = 0 }));
}

test "what fills the slot is cut off at the same corners, and nothing else is made anew" {
    const tab = Tab.init();
    defer tab.deinit();
    const inside = rect(2, 2, Tab.W - 4, Tab.H - 2);
    const glow = c.gsk_color_node_new(&.{ .red = 0, .green = 1, .blue = 0, .alpha = 1 }, &inside).?;
    defer c.gsk_render_node_unref(glow);
    const filled = replace(tab.node, tab.slot, glow).?;
    defer c.gsk_render_node_unref(filled);

    const place: Place = .{ .scale = 1, .x = 0, .y = 0 };
    var before: [120 * 60]u32 = undefined;
    var after: [120 * 60]u32 = undefined;
    paint(tab.node, place, &before);
    paint(filled, place, &after);
    const corner = (3 + 2) * 120 + (7 + 2);
    const middle = (3 + 12) * 120 + (7 + 30);
    try testing.expectEqual(before[corner], after[corner]);
    try testing.expectEqual(@as(u32, 0xff00ff00), after[middle]);

    // GSK repaints what is another node than in the last frame: only the slot may be.
    const kept = c.gsk_transform_node_get_child(filled).?;
    try testing.expectEqual(@as(?*Node, tab.border), c.gsk_container_node_get_child(kept, 1));
    try testing.expectEqual(@as(?*Node, null), replace(tab.border, tab.slot, glow));
}
