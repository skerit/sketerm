//! smoke-split: a pane split keeps its proportions on the REAL GUI, on
//! sketerm's own compositor at a fractional scale (CLAUDE.md "Headless
//! GUI testing"; never X).
//!
//! The viewer announces scale 1.3 before the GUI starts: that is where
//! the divider used to creep (every rescale was snapped down to the
//! 10-px device grid and remembered). The rig splits a terminal pane,
//! runs the window through an interactive-style shrink and grow, drags
//! the divider and resizes again, then turns both halves into file
//! views and squeezes the window below their minimum widths and back.
//! After each step the `split-geometry` verification command must show
//! the divider where the split's fraction puts it.
//!
//! Screenshots land in zig-out/smoke-split-*.png. Everything created
//! here is destroyed by exact pid / session name.

const std = @import("std");
const rig = @import("smoke/guirig.zig");
const c = @import("c.zig").c;
const ocr = @import("util/ocr.zig");

/// Scale x120 the viewer announces: 1.3, whose device grid is 10 px.
const SCALE120 = 156;
const SCALE = @as(f64, SCALE120) / 120;
/// How far the divider may sit from where the fraction puts it: half the
/// 10-px grid plus a pixel of rounding.
const TOLERANCE = 6;
const W = 1400;
const H = 800;

const PARTS = rig.Parts("split", &.{ .{ "DRAG", drags }, .{ "RESIZE", resized } });
pub const SUITE = PARTS.suite;

pub fn main(init: std.process.Init.Minimal) !u8 {
    return rig.mainOf(init, PARTS);
}

const Title = struct { id: u32, x: f64, y: f64, menu_x: f64, menu_y: f64 };
const Split = struct {
    vertical: bool,
    ratio: f32,
    position: i32,
    start: i32,
    end: i32,
    handle_x: f64,
    handle_y: f64,
    titles: [2]?Title,
};

/// The first split of pane 1's tab.
fn geometry() !Split {
    if (rig.ask(struct { splits: []Split = &.{} }, .{ .cmd = "split-geometry", .pane = 1 })) |r| if (r.splits.len > 0) return r.splits[0];
    return rig.fail("no split geometry: {s}", .{rig.answer});
}

/// The divider rests where `want`, a fraction of the content space, puts it.
fn checkSplit(want: f32, label: []const u8) !void {
    rig.settle();
    const g = try geometry();
    const expect: i32 = @intFromFloat(@round(want * @as(f32, @floatFromInt(g.start + g.end))));
    rig.say("{s}: start {d} | end {d} (position {d}, fraction {d:.4}; want start {d})", .{ label, g.start, g.end, g.position, g.ratio, expect });
    if (@abs(g.ratio - want) > 0.002) return rig.fail("{s}: the split's fraction moved from {d:.4} to {d:.4}", .{ label, want, g.ratio });
    if (@abs(g.start - expect) > TOLERANCE) return rig.fail("{s}: the divider is at {d}, the split's fraction puts it at {d}", .{ label, g.start, expect });
}

/// An interactive-style resize: `step`-px configures down to `low` and back,
/// about as fast as a hand's come. What the divider loses to rounding in one
/// step adds up over a hundred of them.
fn resizeRun(low: i32, step: i32) !void {
    var w: i32 = W;
    while (w > low) {
        w = @max(low, w - step);
        try rig.app.resizeWindow(rig.win, w, H);
        rig.pump(20);
    }
    while (w < W) {
        w = @min(W, w + step);
        try rig.app.resizeWindow(rig.win, w, H);
        rig.pump(20);
    }
}

/// Click the headerbar's main menu button. @return the menu's popup.
fn openMainMenu() !u32 {
    const Button = struct { button: struct { x: f64 = 0, y: f64 = 0 } = .{} };
    const at = rig.ask(Button, .{ .cmd = "main-menu", .pane = 1 }) orelse return rig.fail("no main menu button: {s}", .{rig.answer});
    try rig.app.clickEx(rig.win, at.button.x, at.button.y, 1, 100, 1);
    return rig.popup("the main menu");
}

/// Escape out of the main menu and type: the text belongs to the pane.
fn typeAfterMainMenu() !void {
    _ = try openMainMenu();
    try rig.app.pressKey(null, "Escape");
    rig.settle();
    const typed = rig.path("typed", .{});
    try rig.app.typeText(rig.win, try std.fmt.allocPrint(rig.arena, "touch {s}", .{typed}));
    try rig.app.pressKey(rig.win, "Enter");
    var wait = rig.within(8_000);
    while (wait.more()) if (c.access(typed, c.F_OK) == 0)
        return rig.say("main menu: Escape gives the keyboard back to the pane", .{});
    return rig.fail("the text did not reach the pane", .{});
}

/// Split pane 1 the way a user does: the headerbar's main menu, then its
/// Split Left / Right row. The pointer matters: a click on that button
/// once took the focus out of the pane, which greyed out every row about
/// panes, while opening the menu over accessibility kept showing them
/// all. Without a text reader the row cannot be found, and the split
/// comes from the control socket. @return the new pane.
fn splitFromMainMenu() !u32 {
    if (ocr.available()) {
        const pop = try openMainMenu();
        rig.shotOf(pop, "1-menu", .{});
        const shot = try rig.app.snapshotRgba(pop, null);
        defer rig.allocator.free(shot.px);
        var read = try ocr.recognize(rig.allocator, shot.px, shot.w, shot.h, .{ .psm = 11, .back = .average });
        defer read.deinit(rig.allocator);
        // "Split Left / Right" is above "Split Top / Bottom".
        const row = for (read.words) |word| {
            if (std.mem.eql(u8, word.text, "Left")) break word;
        } else return rig.fail("no Split Left / Right row to read (zig-out/smoke-split-1-menu.png)", .{});
        const x = @as(f64, @floatFromInt(row.x)) + @as(f64, @floatFromInt(row.w)) / 2;
        const y = @as(f64, @floatFromInt(row.y)) + @as(f64, @floatFromInt(row.h)) / 2;
        try rig.app.clickEx(pop, x / SCALE, y / SCALE, 1, 100, 1);
    } else {
        rig.say("main menu: tesseract unavailable; splitting over the control socket", .{});
        try rig.tell(.{ .cmd = "split", .pane = 1, .direction = "h" });
    }
    var wait = rig.within(5_000);
    while (wait.more()) for (try rig.tabs()) |tab| for (tab.panes) |p| if (p.id != 1) {
        if (ocr.available()) rig.say("main menu: Split Left / Right made pane {d}", .{p.id});
        return p.id;
    };
    return rig.fail("the menu's row did nothing", .{});
}

/// The program at scale 1.3, with an even split. @return the pane beside pane 1.
fn begin() !u32 {
    _ = try rig.file("sketerm/config.conf", "show_titlebar = true\n");
    try rig.open("1600x1000");
    try rig.start(.{});
    // Only a connected client's channel hears the scale, so announce it
    // once the GUI is up.
    try rig.app.setViewerScale120(SCALE120);
    try rig.app.resizeWindow(rig.win, W, H);
    const window = rig.app.winById(rig.win).?;
    var wait = rig.within(15_000);
    while (window.w < W * 5 / 4) if (!wait.more()) return rig.fail("the GUI never rendered at scale 1.3 (buffer {d} px wide)", .{window.w});
    rig.settle();
    rig.say("GUI up: window buffer {d}x{d}, buffer scale {d}", .{ window.w, window.h, window.scale });

    const second = try splitFromMainMenu();
    try checkSplit(0.5, "after split");
    rig.shot("1-split", .{});
    return second;
}

/// Interactive-style resizes keep an even split even.
fn resized() !void {
    _ = try begin();
    try typeAfterMainMenu();
    for ([_][2]i32{ .{ 800, 7 }, .{ W - 200, 3 }, .{ 800, 13 } }) |run_of| {
        const low, const step = run_of;
        try resizeRun(low, step);
        try checkSplit(0.5, try std.fmt.allocPrint(rig.arena, "after a {d}-px resize run", .{step}));
    }
    rig.shot("2-resized", .{});
    rig.say("PASS: an even split stays even through resizes at scale 1.3", .{});
}

/// A drag becomes the new fraction and survives resizes, and file views come back from a squeeze.
fn drags() !void {
    const second = try begin();
    const g = try geometry();
    try rig.app.drag(rig.win, g.handle_x, g.handle_y, g.handle_x - 300, g.handle_y, 1);
    rig.settle();
    const dragged = try geometry();
    rig.say("drag from ({d:.0},{d:.0}): start {d} -> {d}, fraction {d:.4}", .{ g.handle_x, g.handle_y, g.start, dragged.start, dragged.ratio });
    if (dragged.start > g.start - 200) return rig.fail("the drag did not move the divider", .{});
    try resizeRun(900, 7);
    try checkSplit(dragged.ratio, "dragged split after a resize run");
    // Back to even for the file-view stage.
    const now = try geometry();
    const shift: f64 = @floatFromInt(@divFloor(now.end - now.start, 2));
    try rig.app.drag(rig.win, now.handle_x, now.handle_y, now.handle_x + shift, now.handle_y, 1);
    rig.settle();
    rig.shot("3-dragged", .{});
    const even = (try geometry()).ratio;

    // Two file views squeezed below their minimums and back.
    for ([_]u32{ 1, second }) |pane| try rig.tell(.{ .cmd = "browser-here", .pane = pane });
    try checkSplit(even, "two file views");
    rig.shot("4-files", .{});
    try rig.resize(500, H);
    rig.shot("4-squeezed", .{});
    const squeezed = try geometry();
    rig.say("squeezed to 500: start {d} | end {d} (fraction {d:.4})", .{ squeezed.start, squeezed.end, squeezed.ratio });
    try rig.resize(W, H);
    rig.shot("4-restored", .{});
    try checkSplit(even, "file views restored");

    // Move the left file pane to the right; close the pane now at the left
    // via its titlebar. The original left pane must be the only survivor.
    const before = try geometry();
    const left = before.titles[0] orelse return rig.fail("missing left title", .{});
    const right = before.titles[1] orelse return rig.fail("missing right title", .{});
    if (left.id != 1 or right.id != second or left.x >= before.handle_x or right.x <= before.handle_x)
        return rig.fail("unexpected title positions before drag: left {d}, right {d}", .{ left.id, right.id });
    try rig.app.drag(rig.win, left.x, left.y, right.x, right.y, 1);
    var wait = rig.within(5_000);
    const moved = while (wait.more()) {
        const after = try geometry();
        const title = after.titles[0] orelse continue;
        const other = after.titles[1] orelse continue;
        if (title.id == right.id and other.id == left.id and title.x < after.handle_x and other.x > after.handle_x) break title;
    } else return rig.fail("the title drag did not swap the two panes", .{});
    try rig.app.clickEx(rig.win, moved.menu_x, moved.menu_y, 1, 100, 1);
    const pop = try rig.popup("the pane menu");
    rig.shotOf(pop, "5-menu", .{});
    // Aim at the centre of the third of faceMenu's three rows. The
    // popup buffer includes shadows and is in device pixels; the visible
    // geometry and seat coordinates are in logical pixels.
    const menu = rig.app.winById(pop) orelse return rig.fail("the pane menu vanished", .{});
    const x = @as(f64, @floatFromInt(menu.w)) / (2 * SCALE);
    const y = @as(f64, @floatFromInt(menu.h)) / (2 * SCALE) + @as(f64, @floatFromInt(menu.geo_h)) / 3;
    try rig.app.clickEx(pop, x, y, 1, 100, 1);
    wait = rig.within(5_000);
    while (wait.more()) {
        const left_over = try rig.tabs();
        if (left_over.len == 1 and left_over[0].panes.len == 1 and left_over[0].panes[0].id == 1) break;
    } else return rig.fail("drag/close left the wrong panes: {s}", .{rig.answer});
    rig.shot("6-closed", .{});
    rig.say("title drag and non-terminal hamburger closed the intended pane", .{});
    rig.say("PASS: a split holds its fraction through a drag, resizes and a squeeze at scale 1.3", .{});
}
