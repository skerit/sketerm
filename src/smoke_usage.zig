//! smoke-usage: the disk-usage analyzer keeps its rows, selection,
//! keyboard focus and scroll offset while the scan streams in and while
//! the browser re-renders the tab under it, on the REAL GUI and
//! sketerm's own compositor (CLAUDE.md "Headless GUI testing"; never X).
//!
//! The rig analyzes a synthetic folder, then clicks result rows and
//! makes the folder's own listing change (new files in the watched
//! directory, which re-render the browser tab): no row may be rebuilt,
//! and the selection, focus, scroll offset and the clicked row's place
//! on screen must hold. Drilling into a folder must leave keyboard
//! focus in the list, and Alt+Up must come back to the folder it left,
//! selected and focused. Every step is read back through the
//! `browser-usage` verification command.
//!
//! Screenshots land in zig-out/smoke-usage-*.png.

const std = @import("std");
const rig = @import("smoke/guirig.zig");
const clock = @import("util/clock.zig");

/// `dir-NN` folders and `file-NN.bin` files with distinct sizes that
/// interleave, so the size order is fixed and both kinds share screens.
const DIRS = 60;
const FILES = 30;
/// Empty files under `bulk/`, so the scan reports progress for a while.
const BULK = 20_000;
const BLOCK = 16 * 1024;

/// The folder under the analyzer.
var root: [:0]const u8 = "";
var touched: u32 = 0;

pub fn main(init: std.process.Init.Minimal) !u8 {
    return rig.main(init, "usage", run);
}

const Row = struct {
    path: []const u8,
    pos: i32,
    x: f64,
    y: f64,
    selected: bool,
};
const Usage = struct {
    running: bool = false,
    current: []const u8 = "",
    scroll: f64 = 0,
    upper: f64 = 0,
    page: f64 = 0,
    n_rows: u32 = 0,
    selected: []const u8 = "",
    focus: []const u8 = "",
    focus_widget: []const u8 = "",
    renders: u64 = 0,
    external_renders: u64 = 0,
    rows_built: u64 = 0,
    rows_dropped: u64 = 0,
    nodes: u64 = 0,
    scans: u64 = 0,
    status: []const u8 = "",
    draws: u64 = 0,
    chart_x: f64 = 0,
    chart_y: f64 = 0,
    chart_w: f64 = 0,
    chart_h: f64 = 0,
    fit: []const u8 = "",
    page_w: i32 = 0,
    need_w: i32 = 0,
    rows: []Row = &.{},
};

fn report() !Usage {
    const r = rig.ask(struct { usage: Usage = .{} }, .{ .cmd = "browser-usage", .pane = 1 }) orelse
        return rig.fail("no report: {s}", .{rig.answer[0..@min(rig.answer.len, 600)]});
    return r.usage;
}

/// What the analyzer shows once the window has come to rest.
fn usage(label: []const u8) !Usage {
    rig.settle();
    const u = try report();
    rig.say("{s}: {s}{s}, scroll {d:.0}/{d:.0}, {d} rows ({d} on screen), selected '{s}', focus '{s}' ({s}), renders {d} (external {d}), rows built {d} dropped {d}", .{
        label,          base(u.current),  if (u.running) " (scanning)" else "",
        u.scroll,       u.upper,          u.n_rows,
        u.rows.len,     base(u.selected), base(u.focus),
        u.focus_widget, u.renders,        u.external_renders,
        u.rows_built,   u.rows_dropped,
    });
    return u;
}

const base = std.fs.path.basename;

fn rowOf(u: Usage, path: []const u8) !Row {
    for (u.rows) |r| if (std.mem.eql(u8, r.path, path)) return r;
    return rig.fail("{s} is not on screen", .{path});
}

/// A fully on-screen row whose name starts with `prefix`, past the second.
fn pickRow(u: Usage, prefix: []const u8) !Row {
    // Not the last visible row: it can be half clipped.
    if (u.rows.len > 3) for (u.rows[2 .. u.rows.len - 1]) |r| if (std.mem.startsWith(u8, base(r.path), prefix)) return r;
    return rig.fail("no {s} row on screen", .{prefix});
}

/// The selection and the keyboard are both on `path`.
fn cursorOn(u: Usage, path: []const u8) !void {
    if (!std.mem.eql(u8, u.selected, path)) return rig.fail("the selected row is '{s}', not '{s}'", .{ u.selected, path });
    if (!std.mem.eql(u8, u.focus, path)) return rig.fail("keyboard focus is on '{s}' ({s}), not '{s}'", .{ u.focus, u.focus_widget, path });
}

/// New files in the analyzed folder: the browser's own subscription to
/// it re-renders the tab, which is what used to rebuild the analyzer.
fn churnListing(before: Usage) !void {
    var renders = before.external_renders;
    for (0..4) |_| {
        touched += 1;
        try touch("new-{d}.txt", .{touched}, 0);
        var wait = rig.within(5_000);
        renders = while (wait.more()) {
            const now = (try report()).external_renders;
            if (now != renders) break now;
        } else return rig.fail("a new file never re-rendered the tab (the rig did not exercise the path)", .{});
    }
}

/// Click a file row, then let the listing change under it.
fn selectAndChurn(label: []const u8) !void {
    const s0 = try usage(label);
    const row = try pickRow(s0, "file-");
    rig.say("{s}: clicking {s}", .{ label, base(row.path) });
    try rig.app.click(rig.win, row.x, row.y, 1);
    const before = try usage("  selected");
    try cursorOn(before, row.path);
    try churnListing(before);
    const after = try usage("  after listing churn");
    rig.shot("selected", .{});
    // Clicking a file says what it is; the churn's re-render must not
    // replace that with the scan's progress line.
    if (!std.mem.startsWith(u8, after.status, "file: ") or !std.mem.endsWith(u8, after.status, base(row.path)))
        return rig.fail("a re-render overwrote the clicked file's status line with '{s}'", .{after.status});
    if (after.rows_built != before.rows_built or after.rows_dropped != before.rows_dropped)
        return rig.fail("{d} row widgets were rebuilt and {d} dropped", .{ after.rows_built - before.rows_built, after.rows_dropped - before.rows_dropped });
    if (@abs(after.scroll - before.scroll) > 1) return rig.fail("the scroll offset moved from {d:.0} to {d:.0}", .{ before.scroll, after.scroll });
    const b = try rowOf(before, row.path);
    const a = try rowOf(after, row.path);
    if (@abs(a.y - b.y) > 1) return rig.fail("the row moved on screen from y={d:.0} to y={d:.0}", .{ b.y, a.y });
    try cursorOn(after, row.path);
}

/// Sweep the pointer over the treemap: every hover change redraws it,
/// and none of those redraws may rebuild the child list (each rebuild is
/// a pass over every result node).
fn hoverChart() !void {
    const before = try usage("before hovering the chart");
    if (before.chart_w < 50 or before.chart_h < 50) return rig.fail("the chart has no size", .{});
    for (0..12) |n| {
        const fx = 0.1 + 0.8 * @as(f64, @floatFromInt(n % 4)) / 3.0;
        const fy = 0.15 + 0.7 * @as(f64, @floatFromInt(n / 4)) / 2.0;
        _ = try rig.app.moveMouse(rig.win, before.chart_x + before.chart_w * fx, before.chart_y + before.chart_h * fy);
        rig.pump(120);
    }
    const after = try usage("after hovering the chart");
    rig.say("hover: {d} chart draws, {d} child-list scans (was {d} draws, {d} scans)", .{ after.draws, after.scans, before.draws, before.scans });
    if (after.draws < before.draws + 3) return rig.fail("hovering did not redraw the chart: the stage exercised nothing", .{});
    if (after.scans != before.scans) return rig.fail("a hover redraw rebuilt the child list", .{});
}

/// Narrow the window step by step: everything the page still shows must
/// fit in it, and widening it again brings the chart back.
fn narrow() !void {
    const before = try usage("before narrowing");
    var seen_list = false;
    var seen_tight = false;
    for ([_]i32{ 940, 860, 780, 700, 620, 540 }) |w| {
        try rig.resize(w, 700);
        const u = try report();
        rig.say("window {d}: page {d} px, needs {d}, layout {s}", .{ w, u.page_w, u.need_w, u.fit });
        if (u.need_w > u.page_w) return rig.fail("the page is {d} px wide and needs {d}: its right edge is cut off", .{ u.page_w, u.need_w });
        if (std.mem.eql(u8, u.fit, "list")) seen_list = true;
        if (std.mem.eql(u8, u.fit, "tight")) seen_tight = true;
    }
    rig.shot("narrow", .{});
    if (!seen_list or !seen_tight) return rig.fail("the window never got narrow enough for both narrower layouts", .{});
    try rig.resize(1200, 700);
    const u = try usage("after widening");
    if (!std.mem.eql(u8, u.fit, "full") or u.chart_w < 50) return rig.fail("the chart did not come back", .{});
    if (u.rows_built != before.rows_built) return rig.fail("changing the width rebuilt the rows", .{});
}

fn scrollDown() !void {
    const u = try usage("scroll");
    const r = u.rows[u.rows.len / 2];
    for (0..12) |_| {
        try rig.app.scroll(rig.win, r.x, r.y, 0, 3);
        rig.settle();
        if ((try report()).scroll >= 200) return;
    }
    return rig.fail("could not scroll the result list down", .{});
}

/// Click a folder row (drill down), then Alt+Up back out of it.
fn drill() !void {
    const s0 = try usage("drill");
    const row = try pickRow(s0, "dir-");
    rig.say("drill: clicking {s}", .{base(row.path)});
    try rig.app.click(rig.win, row.x, row.y, 1);
    const inside = try usage("  inside");
    if (!std.mem.eql(u8, inside.current, row.path)) return rig.fail("the analyzer shows '{s}', not '{s}'", .{ inside.current, row.path });
    if (inside.focus.len == 0) return rig.fail("keyboard focus left the result list (on {s})", .{inside.focus_widget});
    if (inside.scroll > 1) return rig.fail("the drilled-into folder did not open at the top", .{});
    try rig.app.pressKey(rig.win, "Alt+Up");
    const s2 = try usage("  Alt+Up");
    rig.shot("back-up", .{});
    if (!std.mem.eql(u8, s2.current, root)) return rig.fail("Alt+Up shows '{s}', not the scan root", .{s2.current});
    try cursorOn(s2, row.path);
    const back = try rowOf(s2, row.path);
    if (@abs(s2.scroll - s0.scroll) > 1 or @abs(back.y - row.y) > 1)
        return rig.fail("the list came back at scroll {d:.0} with the folder at y={d:.0}, not {d:.0} / y={d:.0}", .{ s2.scroll, back.y, s0.scroll, row.y });
    // The cursor is live: Down moves to the next row.
    const next = for (s2.rows) |r| {
        if (r.pos == back.pos + 1) break r.path;
    } else return rig.fail("no row below the folder", .{});
    try rig.app.pressKey(rig.win, "Down");
    const s3 = try usage("  Down");
    if (!std.mem.eql(u8, s3.focus, next)) return rig.fail("Down put focus on '{s}', not '{s}'", .{ s3.focus, next });
    // Walking past the bottom of the viewport scrolls the cursor along.
    for (0..14) |_| {
        try rig.app.pressKey(rig.win, "Down");
        rig.pump(120);
    }
    const s4 = try usage("  14x Down");
    if (s4.scroll <= s3.scroll + 1) return rig.fail("walking down past the viewport did not scroll the list", .{});
    _ = try rowOf(s4, s4.focus);
}

/// While the scan runs, progress re-renders the analyzer every few
/// hundred ms; none of those may rebuild a row it already has.
fn scan() !void {
    try rig.tell(.{ .cmd = "browser-usage", .pane = 1, .data = root });
    const t0 = clock.nowMs();
    var next_log: i64 = 0;
    var wait = rig.within(60_000);
    const u = while (wait.more()) {
        const u = try report();
        if (!u.running) break u;
        if (clock.nowMs() - t0 < next_log) continue;
        next_log = clock.nowMs() - t0 + 1000;
        rig.say("  t+{d}ms: {d} renders, {d} results, {d} rows built", .{ clock.nowMs() - t0, u.renders, u.nodes, u.rows_built });
    } else return rig.fail("the scan never finished", .{});
    rig.say("scan finished: {d} rows, {d} renders, {d} row widgets built, {d} dropped", .{ u.n_rows, u.renders, u.rows_built, u.rows_dropped });
    // Every result row is built exactly once (+ the "Other" row), and none
    // is torn down while results stream in.
    if (u.renders < 3) return rig.fail("only {d} renders during the scan: the rig did not exercise streaming", .{u.renders});
    if (u.rows_built > u.n_rows + 1 or u.rows_dropped > 1)
        return rig.fail("the scan built {d} row widgets and dropped {d} for {d} rows: rows were rebuilt as results streamed", .{ u.rows_built, u.rows_dropped, u.n_rows });
}

fn run() !void {
    root = rig.path("files", .{});
    for (0..DIRS) |n| {
        try touch("dir-{d:0>2}/blob", .{n}, (n + 1) * 2 * BLOCK);
        for (0..3) |k| try touch("dir-{d:0>2}/small-{d}.txt", .{ n, k }, BLOCK);
    }
    for (0..FILES) |n| try touch("file-{d:0>2}.bin", .{n}, (n * 4 + 3) * BLOCK);
    for (0..BULK) |n| try touch("bulk/e-{d}", .{n}, 0);

    try rig.open("1600x1000");
    try rig.start(.{});
    try rig.resize(1200, 700);
    try rig.tell(.{ .cmd = "browser-here", .pane = 1, .data = root });
    rig.settle();
    try scan();
    const u = try usage("settled");
    rig.shot("1-done", .{});
    if (u.n_rows < DIRS + FILES) return rig.fail("only {d} result rows", .{u.n_rows});
    if (u.rows.len < 5) return rig.fail("only {d} rows on screen", .{u.rows.len});

    rig.stage = "hovering the chart";
    try hoverChart();
    rig.stage = "a narrow pane (zig-out/smoke-usage-narrow.png)";
    try narrow();
    rig.stage = "selection at the top (zig-out/smoke-usage-selected.png)";
    try selectAndChurn("select at the top");
    rig.stage = "selection in a scrolled list (zig-out/smoke-usage-selected.png)";
    try scrollDown();
    try selectAndChurn("select scrolled");
    rig.stage = "drill down and back (zig-out/smoke-usage-back-up.png)";
    try drill();
    rig.say("PASS: the analyzer keeps its rows, selection, focus and scroll through streaming results and re-renders", .{});
}

/// A file of `bytes` below the analyzed folder.
fn touch(comptime fmt: []const u8, args: anytype, bytes: usize) !void {
    const content = try rig.allocator.alloc(u8, bytes);
    defer rig.allocator.free(content);
    @memset(content, 'x');
    _ = try rig.file(try std.fmt.allocPrint(rig.arena, "files/" ++ fmt, args), content);
}
