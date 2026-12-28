//! smoke-columns: a file view's details columns never starve the Name
//! column, on the REAL GUI and sketerm's own compositor (CLAUDE.md
//! "Headless GUI testing"; never X).
//!
//! GtkColumnView autoscrolls while a header-grip drag sits within 30 px
//! of the view's edge, and every autoscroll frame widens the dragged
//! column again (gtkcolumnview.c autoscroll_cb -> update_column_resize)
//! with no pointer motion at all. The rig drags the Size grip into that
//! edge, then squeezes the window to a narrow split-like width and back,
//! and after each step asks the `browser-columns` verification command
//! for the live widths: Name must keep its minimum and no column may
//! push the listing past the viewport while it has room.
//!
//! Screenshots land in zig-out/smoke-columns-*.png.

const std = @import("std");
const rig = @import("smoke/guirig.zig");
const colfit = @import("filebrowser/colfit.zig");
const model = @import("filebrowser/model.zig");

const WIDTH = 1200;
const HEIGHT = 700;

pub fn main(init: std.process.Init.Minimal) !u8 {
    return rig.main(init, "columns", run);
}

const Column = struct {
    title: []const u8,
    fixed_width: i32,
    expand: bool,
    stored: i32,
    x: f64,
    width: f64,
    y: f64,
};
const Listing = struct { viewport: i32 = 0, columns: []Column = &.{} };

/// The columns once the window has come to rest.
fn columns(label: []const u8) !Listing {
    rig.settle();
    var wait = rig.within(10_000);
    const l = while (wait.more()) {
        const r = rig.ask(struct { listing: Listing = .{} }, .{ .cmd = "browser-columns", .pane = 1 }) orelse continue;
        if (r.listing.columns.len > 0) break r.listing;
    } else return rig.fail("{s}: no column geometry: {s}", .{ label, rig.answer });
    var line_buf: [900]u8 = undefined;
    var w: std.Io.Writer = .fixed(&line_buf);
    for (l.columns) |col|
        w.print(" | {s} {d:.0}px (fixed {d}, stored {d}{s})", .{ col.title, col.width, col.fixed_width, col.stored, if (col.expand) ", expand" else "" }) catch break;
    rig.say("{s}: viewport {d}{s}", .{ label, l.viewport, w.buffered() });
    return l;
}

fn find(l: Listing, title: []const u8) ?Column {
    for (l.columns) |col| if (std.mem.eql(u8, col.title, title)) return col;
    return null;
}

fn defaultWidthOf(title: []const u8) i32 {
    for (std.enums.values(model.Column)) |col|
        if (std.mem.eql(u8, std.mem.span(col.title()), title)) return col.width();
    return model.ATTR_COLUMN_WIDTH;
}

/// Null when the listing honours the invariant; otherwise why not.
fn check(l: Listing) ?[]const u8 {
    const name = find(l, "Name") orelse return "no Name column";
    var total: f64 = 0;
    for (l.columns) |col| total += col.width;
    if (name.width + 0.5 < @as(f64, colfit.MIN_NAME_WIDTH)) return "the Name column is starved below its minimum";
    // Every other column at min(its width, its default): the most the
    // policy may ever shrink them to.
    var floors: i32 = 0;
    for (l.columns) |col| if (!std.mem.eql(u8, col.title, "Name")) {
        floors += @min(@as(i32, @intFromFloat(col.width)), defaultWidthOf(col.title));
    };
    const reserve = colfit.nameReserve(l.viewport);
    if (floors + reserve <= l.viewport) {
        // A widened column may never take Name's reserve, unless Name
        // itself was dragged narrower than that.
        const name_wants = if (name.stored > 0) @min(name.stored, reserve) else reserve;
        if (name.width + 0.5 < @as(f64, @floatFromInt(name_wants))) return "a widened column took the Name column's reserve";
        if (total > @as(f64, @floatFromInt(l.viewport)) + 1) return "the columns overflow a viewport that holds them all";
    }
    return null;
}

fn run() !void {
    for ([_][]const u8{ "alpha.txt", "a fairly long file name that wants room.md", "zeta.bin" }, 1..) |name, i|
        _ = try rig.file(try std.mem.concat(rig.arena, u8, &.{ "files/", name }), @as(*const [4500]u8, &@splat('x'))[0 .. i * 1500]);
    try rig.open("1600x1000");
    try rig.start(.{});
    try rig.resize(WIDTH, HEIGHT);
    try rig.tell(.{ .cmd = "browser-here", .pane = 1, .data = rig.path("files", .{}) });
    // Before their first layout all of them are a few pixels wide; after it they fill the view, since Name expands.
    var wait = rig.within(10_000);
    while (wait.more()) {
        const l = (rig.ask(struct { listing: Listing = .{} }, .{ .cmd = "browser-columns", .pane = 1 }) orelse continue).listing;
        var total: f64 = 1;
        for (l.columns) |col| total += col.width;
        if (l.viewport > 0 and total >= @as(f64, @floatFromInt(l.viewport))) break;
    }
    const first = try columns("initial");
    rig.shot("1-initial", .{});
    if (check(first)) |why| return rig.fail("initial: {s}", .{why});

    // ── 1. drag the Size grip into GTK's autoscroll edge ──────────
    // Auto Name first, then an explicit Name (dragged narrower), since
    // the two expand policies hand the surplus out differently; the
    // repeats keep dragging the same grip until only the clamp can
    // stop it.
    for ([_][]const u8{ "auto Name", "explicit Name", "explicit Name, again", "explicit Name, third", "explicit Name, fourth" }, 0..) |mode, round| {
        if (round == 1) {
            const name = find(try columns("before the Name drag"), "Name").?;
            const gx = name.x + name.width - 1;
            try rig.app.drag(rig.win, gx, name.y, gx - 200, name.y, 1);
        }
        const before = try columns("before the Size drag");
        const size = find(before, "Size") orelse return rig.fail("no Size column", .{});
        // The right edge of the listing, in surface coordinates.
        const view_right = find(before, "Name").?.x + @as(f64, @floatFromInt(before.viewport));
        const gx = size.x + size.width - 1;
        rig.say("{s}: dragging the Size grip from x={d:.0} to x={d:.0} (view edge {d:.0})", .{ mode, gx, view_right - 6, view_right });
        // The pointer RESTS at the edge for a moment, as a hand does:
        // that pause is all GTK's autoscroll needs.
        try rig.app.dragHold(rig.win, gx, size.y, view_right - 6, size.y, 1, 1500);
        const after = try columns("after the Size drag");
        rig.shot("2-dragged-{d}", .{round});
        if (check(after)) |why| return rig.fail("{s}, Size grip dragged into the edge: {s} (zig-out/smoke-columns-2-dragged-{d}.png)", .{ mode, why, round });
        const width = find(after, "Size").?.width;
        if (width > @as(f64, colfit.MAX_COLUMN_WIDTH)) return rig.fail("{s}: Size grew to {d:.0}px", .{ mode, width });
    }

    // ── 2. a squeeze and back keeps Name alive ────────────────────
    for ([_]i32{ 520, 380, WIDTH }) |w| {
        try rig.resize(w, HEIGHT);
        const after = try columns(try std.fmt.allocPrint(rig.arena, "window {d} wide", .{w}));
        rig.shot("3-w{d}", .{w});
        if (check(after)) |why| return rig.fail("window {d} wide: {s} (zig-out/smoke-columns-3-w{d}.png)", .{ w, why, w });
    }

    rig.say("PASS: grip drags into the autoscroll edge and squeezes never starve the Name column", .{});
}
