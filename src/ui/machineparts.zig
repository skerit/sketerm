//! What "Computers and Sessions" and the popover on a pane's computer label
//! draw a computer with, so that both show it alike. The words, the limits
//! and the levels are `machines/view.zig`'s.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const cssutil = @import("cssutil.zig");
const strz = @import("../util/strz.zig");
const view = @import("../machines/view.zig");

/// For content with the class `sketerm-machines`.
const CSS: [:0]const u8 =
    \\.sketerm-machines .sketerm-machine-name { font-weight: 800; font-size: 118%; }
    \\.sketerm-machines .sketerm-gauge { font-size: 92%; }
;

/// What GTK's own theme and libadwaita draw paler.
const DIM = "dim-label";

/// The most `view.meters` gives.
pub const GAUGES = 3;

pub fn installCss(widget: *c.GtkWidget) void {
    cssutil.install("machineparts", widget, CSS);
}

/// A label that starts at the left and is cut at the right.
pub fn newLabel(class: ?[*:0]const u8) *c.GtkWidget {
    const label = c.gtk_label_new("").?;
    c.gtk_label_set_xalign(@ptrCast(label), 0);
    c.gtk_label_set_ellipsize(@ptrCast(label), c.PANGO_ELLIPSIZE_END);
    if (class) |name| c.gtk_widget_add_css_class(label, name);
    return label;
}

/// A line of pale text that goes on below when it is long.
pub fn wrapped() *c.GtkWidget {
    const label = newLabel("dim-label");
    c.gtk_label_set_ellipsize(@ptrCast(label), c.PANGO_ELLIPSIZE_NONE);
    c.gtk_label_set_wrap(@ptrCast(label), 1);
    c.gtk_label_set_wrap_mode(@ptrCast(label), c.PANGO_WRAP_WORD_CHAR);
    narrow(label);
    return label;
}

/// `label` takes the room there is and asks for none.
pub fn narrow(label: *c.GtkWidget) void {
    c.gtk_widget_set_hexpand(label, 1);
    c.gtk_label_set_width_chars(@ptrCast(label), 1);
    c.gtk_label_set_max_width_chars(@ptrCast(label), 1);
}

pub fn factName(text: [*:0]const u8, column: ?*c.GtkSizeGroup) *c.GtkWidget {
    const label = newLabel("dim-label");
    c.gtk_label_set_text(@ptrCast(label), text);
    c.gtk_widget_set_margin_end(label, 8);
    c.gtk_size_group_add_widget(column, label);
    return label;
}

pub fn setText(label: *c.GtkWidget, text: []const u8) void {
    var buf: [600:0]u8 = undefined;
    const z = strz.copyZ(&buf, strz.clipUtf8(text, buf.len - 1));
    // A label that is set is measured again, whatever it said before.
    if (std.mem.orderZ(u8, c.gtk_label_get_text(@ptrCast(label)), z) != .eq) c.gtk_label_set_text(@ptrCast(label), z);
}

/// Text that comes and goes with its widget.
pub fn setTextOrHide(label: *c.GtkWidget, text: []const u8) void {
    setText(label, text);
    c.gtk_widget_set_visible(label, @intFromBool(text.len > 0));
}

/// One line of a computer's heading: what is used, in words and as a bar.
pub const Gauge = struct {
    box: *c.GtkWidget,
    name: *c.GtkWidget,
    text: *c.GtkWidget,
    bar: *c.GtkWidget,
    used: f64 = 0,
    class: ?[*:0]const u8 = null,

    /// Build it in place: the bar draws from `self`, which has to live as long.
    pub fn build(self: *Gauge, parent: *c.GtkWidget) void {
        const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 3).?;
        c.gtk_widget_set_hexpand(box, 1);
        const line = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8).?;
        const name = newLabel("dim-label");
        c.gtk_widget_add_css_class(name, "sketerm-gauge");
        c.gtk_widget_set_hexpand(name, 1);
        const text = newLabel("sketerm-gauge");
        c.gtk_box_append(@ptrCast(line), name);
        c.gtk_box_append(@ptrCast(line), text);
        c.gtk_box_append(@ptrCast(box), line);
        const bar = c.gtk_drawing_area_new().?;
        c.gtk_drawing_area_set_content_height(@ptrCast(bar), 6);
        c.gtk_box_append(@ptrCast(box), bar);
        c.gtk_box_append(@ptrCast(parent), box);
        self.* = .{ .box = box, .name = name, .text = text, .bar = bar };
        c.gtk_drawing_area_set_draw_func(@ptrCast(bar), &draw, @ptrCast(self), null);
    }

    /// @param old it was so when the computer was last seen: in grey.
    pub fn update(self: *Gauge, meter: ?*const view.Meter, old: bool) void {
        c.gtk_widget_set_visible(self.box, @intFromBool(meter != null));
        const m = meter orelse return;
        setText(self.name, m.label);
        setText(self.text, m.text);
        const class: [*:0]const u8 = if (old) DIM else switch (m.level) {
            .fine => "accent",
            .high => "warning",
            .full => "error",
        };
        if (self.class != class) {
            if (self.class) |before| c.gtk_widget_remove_css_class(self.bar, before);
            c.gtk_widget_add_css_class(self.bar, class);
            if (old) c.gtk_widget_add_css_class(self.text, DIM) else c.gtk_widget_remove_css_class(self.text, DIM);
            self.class = class;
        } else if (self.used == m.used) return;
        self.used = m.used;
        c.gtk_widget_queue_draw(self.bar);
    }

    fn draw(area: [*c]c.GtkDrawingArea, cr: ?*c.cairo_t, w: c_int, h: c_int, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(Gauge, user);
        var color: c.GdkRGBA = undefined;
        c.gtk_widget_get_color(@ptrCast(area), &color);
        const height: f64 = @floatFromInt(h);
        const width: f64 = @floatFromInt(w);
        c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
        c.cairo_set_line_width(cr, height);
        const r = height / 2;
        for ([_]struct { to: f64, alpha: f64 }{ .{ .to = 1, .alpha = 0.18 }, .{ .to = self.used, .alpha = 1 } }) |line| {
            if (line.to <= 0) continue;
            c.cairo_set_source_rgba(cr, color.red, color.green, color.blue, color.alpha * line.alpha);
            c.cairo_move_to(cr, r, r);
            c.cairo_line_to(cr, @max(r, r + (width - 2 * r) * line.to), r);
            c.cairo_stroke(cr);
        }
    }
};
