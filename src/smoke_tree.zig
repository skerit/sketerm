//! smoke-tree: expanding and collapsing directory rows in a scrolled
//! details listing keeps the scroll offset, the rows on screen and the
//! keyboard cursor, on the REAL GUI and sketerm's own compositor
//! (CLAUDE.md "Headless GUI testing"; never X).
//!
//! The rig scrolls a large folder down, then expands directories by
//! clicking their chevron and by the Right key: the scroll offset and
//! the expanded row's on-screen position must not move, only the rows
//! that actually changed may rebind, and the next Up/Down must step
//! from the expanded row rather than from the top of the listing.
//! Collapse (click and Left), a nested expand, an empty directory and a
//! descending sort are covered the same way, and so is a collapse that
//! hides selected rows: the selection moves to the collapsed directory
//! (Nemo's rule), visible selected rows stay, and Down and Shift+Down
//! step on from the directory. Every step is read back through the
//! `browser-rows` verification command.
//!
//! Screenshots land in zig-out/smoke-tree-*.png.

const std = @import("std");
const rig = @import("smoke/guirig.zig");
const clock = @import("util/clock.zig");
const env = @import("util/env.zig");

/// Directories `d-000`..; `NNN % 4` decides the contents: 0 empty,
/// 1 one file, 2 a file plus a nested `inner` directory, 3 three files.
const DIRS = 80;
const FILES = 40;
/// Most name cells one expand or collapse may bind: the changed row,
/// the inserted children and a little slack for GTK's prerendered
/// rows. A rebuilt viewport binds every visible row (~30 here).
const MAX_BINDS = 8;

pub fn main(init: std.process.Init.Minimal) !u8 {
    return rig.main(init, "tree", run);
}

const Row = struct {
    path: []const u8,
    pos: u32,
    depth: u32,
    expanded: bool,
    y: f64,
    expander_x: f64,
    expander_y: f64,
    label_x: f64,
    alt: bool = false,
};
const Listing = struct {
    frame: i64 = 0,
    scroll: f64 = 0,
    upper: f64 = 0,
    page: f64 = 0,
    n_items: u32 = 0,
    focus: i64 = -1,
    focus_path: []const u8 = "",
    binds: u64 = 0,
    unmapped: u32 = 0,
    renders: u64 = 0,
    render_us: u64 = 0,
    sort_us: u64 = 0,
    list_us: u64 = 0,
    selected: []const []const u8 = &.{},
    rows: []Row = &.{},
};

fn listing() ?Listing {
    const r = rig.ask(struct { listing: Listing = .{} }, .{ .cmd = "browser-rows", .pane = 1 }) orelse return null;
    return if (r.listing.rows.len > 0) r.listing else null;
}

/// The listing once it is `want` rows long and the window has come to rest.
/// Another length is for the caller to find wrong.
fn rows(label: []const u8, want: ?u32) !Listing {
    var wait = rig.within(5_000);
    if (want) |n| while (wait.more()) if (listing()) |l| if (l.n_items == n) break;
    rig.settle();
    // Rows stand where they are said to once they are at the same place a frame later.
    wait = rig.within(5_000);
    var before: ?Listing = null;
    const l = while (wait.more()) {
        const now = listing() orelse continue;
        if (before) |b| if (now.frame > b.frame and samePlaces(b, now)) break now;
        before = now;
    } else return rig.fail("{s}: no rows at rest: {s}", .{ label, rig.answer[0..@min(rig.answer.len, 600)] });
    rig.say("{s}: scroll {d:.0}/{d:.0}, {d} items, {d} rows visible ({s} .. {s}), focus {d} {s}, selected {d}{s}{s}, binds {d}, unmapped {d}", .{
        label,                             l.scroll,                            l.upper,
        l.n_items,                         l.rows.len,                          base(l.rows[0].path),
        base(l.rows[l.rows.len - 1].path), l.focus,                             base(l.focus_path),
        l.selected.len,                    if (l.selected.len > 0) " " else "", if (l.selected.len > 0) base(l.selected[0]) else "",
        l.binds,                           l.unmapped,
    });
    return l;
}

fn samePlaces(a: Listing, b: Listing) bool {
    if (a.rows.len != b.rows.len or a.scroll != b.scroll) return false;
    for (a.rows, b.rows) |x, y| if (x.y != y.y or !std.mem.eql(u8, x.path, y.path)) return false;
    return true;
}

const base = std.fs.path.basename;

fn click(x: f64, y: f64, label: []const u8, want: ?u32) !Listing {
    try rig.app.click(rig.win, x, y, 1);
    return rows(label, want);
}

fn key(chord: []const u8, label: []const u8, want: ?u32) !Listing {
    try rig.app.pressKey(rig.win, chord);
    return rows(label, want);
}

fn rowOf(l: Listing, path: []const u8) !Row {
    for (l.rows) |r| if (std.mem.eql(u8, r.path, path)) return r;
    return rig.fail("{s} is not on screen", .{path});
}

fn rowAt(l: Listing, pos: u32) !Row {
    for (l.rows) |r| if (r.pos == pos) return r;
    return rig.fail("row {d} is not on screen", .{pos});
}

/// Pick a collapsed top-level `d-NNN` with room for the rows the stage visits.
fn pickDir(l: Listing, kind: u32, below: usize) !Row {
    // Expanded children can fill the middle of a shorter viewport. Search
    // all usable rows, excluding clipped edges and leaving a row above.
    if (l.rows.len >= below + 4) for (l.rows[2 .. l.rows.len - below - 1]) |r| {
        const name = base(r.path);
        if (r.depth != 0 or r.expanded or r.expander_x == 0) continue;
        if (name.len != 5 or !std.mem.startsWith(u8, name, "d-")) continue;
        if ((std.fmt.parseInt(u32, name[2..], 10) catch continue) % 4 == kind) return r;
    };
    return rig.fail("no suitable directory on screen", .{});
}

/// Expanding or collapsing `path` left the viewport where it was.
fn stable(before: Listing, after: Listing, path: []const u8) !void {
    if (@abs(after.scroll - before.scroll) > 1) return rig.fail("the scroll offset moved from {d:.0} to {d:.0}", .{ before.scroll, after.scroll });
    const b = try rowOf(before, path);
    const a = try rowOf(after, path);
    if (@abs(a.y - b.y) > 1) return rig.fail("the row moved on screen from y={d:.0} to y={d:.0}", .{ b.y, a.y });
    if (after.binds - before.binds > MAX_BINDS) return rig.fail("{d} name cells rebound (at most {d} may)", .{ after.binds - before.binds, MAX_BINDS });
    // Kept rows must still be reachable by path (thumbnails, inline
    // rename): a splice that keeps a row also keeps its map entry.
    if (after.unmapped != 0) return rig.fail("{d} visible rows lost their path -> name cell entry", .{after.unmapped});
    // Adjacent rows alternate their zebra stripe.
    for (after.rows[0 .. after.rows.len - 1], after.rows[1..]) |x, y| if (x.pos + 1 == y.pos and x.alt == y.alt)
        return rig.fail("rows {d} ({s}) and {d} ({s}) carry the same zebra stripe", .{ x.pos, base(x.path), y.pos, base(y.path) });
}

/// The keyboard is on `path`.
fn focusOn(l: Listing, path: []const u8) !void {
    if (!std.mem.eql(u8, l.focus_path, path)) return rig.fail("keyboard focus is on '{s}' (row {d}), not '{s}'", .{ l.focus_path, l.focus, path });
}

/// The keyboard and the (single) selection are on `path`.
fn cursorOn(l: Listing, path: []const u8) !void {
    try focusOn(l, path);
    try selectionIs(l, &.{path});
}

/// The selection is exactly the paths in `want`, in any order.
fn selectionIs(l: Listing, want: []const []const u8) !void {
    var found: usize = 0;
    for (want) |w| for (l.selected) |s| if (std.mem.eql(u8, s, w)) {
        found += 1;
    };
    if (l.selected.len == want.len and found == want.len) return;
    return rig.fail("the selection is {f}, want {f}", .{ std.json.fmt(l.selected, .{}), std.json.fmt(want, .{}) });
}

/// Expand a directory with Right, step Down onto its first child, then
/// collapse the directory by its chevron: the selected child is hidden,
/// so the selection and the cursor move to the directory, and the first
/// Down moves on to the row below it.
fn collapseUnder() !void {
    const s0 = try rows("collapse under the cursor", null);
    const dir = try pickDir(s0, 3, 3);
    rig.say("collapse under the cursor: {s}, Right, Down, chevron", .{base(dir.path)});
    _ = try click(dir.label_x, dir.y, "  selected", null);
    _ = try key("Right", "  Right", s0.n_items + 3);
    const s2 = try key("Down", "  Down", null);
    const open = try rowOf(s2, dir.path);
    try cursorOn(s2, (try rowAt(s2, open.pos + 1)).path);
    const s3 = try click(open.expander_x, open.expander_y, "  collapsed", s0.n_items);
    try stable(s2, s3, dir.path);
    const closed = try rowOf(s3, dir.path);
    if (closed.expanded) return rig.fail("the directory did not collapse", .{});
    try cursorOn(s3, dir.path);
    const s4 = try key("Down", "  Down", null);
    try cursorOn(s4, (try rowAt(s3, closed.pos + 1)).path);
    if (@abs(s4.scroll - s3.scroll) > 1) return rig.fail("Down scrolled the listing", .{});
}

/// Expand a directory with Right, step Down onto its first child, move
/// the cursor back up with Ctrl+Up (the child stays the selection), then
/// collapse with Left: the selection follows the cursor to the directory,
/// and Shift+Down extends the range from the directory, not from the
/// hidden child.
fn collapseLeft() !void {
    const s0 = try rows("collapse with Left", null);
    const dir = try pickDir(s0, 3, 3);
    rig.say("collapse with Left: {s}, Right, Down, Ctrl+Up, Left, Shift+Down", .{base(dir.path)});
    _ = try click(dir.label_x, dir.y, "  selected", null);
    _ = try key("Right", "  Right", s0.n_items + 3);
    const s2 = try key("Down", "  Down", null);
    const child = try rowAt(s2, (try rowOf(s2, dir.path)).pos + 1);
    try cursorOn(s2, child.path);
    const s3 = try key("ctrl+Up", "  Ctrl+Up", null);
    try focusOn(s3, dir.path);
    try selectionIs(s3, &.{child.path});
    const s4 = try key("Left", "  Left", s0.n_items);
    try stable(s3, s4, dir.path);
    const closed = try rowOf(s4, dir.path);
    if (closed.expanded) return rig.fail("Left did not collapse the directory", .{});
    try cursorOn(s4, dir.path);
    const next = try rowAt(s4, closed.pos + 1);
    const s5 = try key("shift+Down", "  Shift+Down", null);
    try focusOn(s5, next.path);
    try selectionIs(s5, &.{ dir.path, next.path });
    if (@abs(s5.scroll - s4.scroll) > 1) return rig.fail("Shift+Down scrolled the listing", .{});
}

/// A multi-selection across a collapse: select the row above a
/// directory, Ctrl+Down to the directory, Right, Ctrl+Down onto its
/// first child and mark it with Ctrl+Space, then click the directory's
/// chevron. The visible row stays selected, the hidden child is
/// replaced by the directory, the cursor is on the directory, and Down
/// moves on to the next row alone.
fn collapseMulti() !void {
    const s0 = try rows("collapse a multi-selection", null);
    const dir = try pickDir(s0, 3, 3);
    const above = try rowAt(s0, dir.pos - 1);
    rig.say("collapse a multi-selection: {s} and a child of {s}", .{ base(above.path), base(dir.path) });
    _ = try click(above.label_x, above.y, "  selected", null);
    const s1 = try key("ctrl+Down", "  Ctrl+Down", null);
    try focusOn(s1, dir.path);
    try selectionIs(s1, &.{above.path});
    const s2 = try key("Right", "  Right", s0.n_items + 3);
    const open = try rowOf(s2, dir.path);
    if (!open.expanded) return rig.fail("Right did not expand the directory", .{});
    const child = try rowAt(s2, open.pos + 1);
    try focusOn(try key("ctrl+Down", "  Ctrl+Down", null), child.path);
    const s4 = try key("ctrl+space", "  Ctrl+Space", null);
    try selectionIs(s4, &.{ above.path, child.path });
    const still = try rowOf(s4, dir.path);
    const s5 = try click(still.expander_x, still.expander_y, "  collapsed", s0.n_items);
    try stable(s4, s5, dir.path);
    const closed = try rowOf(s5, dir.path);
    if (closed.expanded) return rig.fail("the directory did not collapse", .{});
    try focusOn(s5, dir.path);
    try selectionIs(s5, &.{ above.path, dir.path });
    try cursorOn(try key("Down", "  Down", null), (try rowAt(s5, closed.pos + 1)).path);
}

/// With the cursor on a row BELOW a one-child directory, click that
/// directory's chevron: every row after it shifts down one and flips
/// its zebra parity, yet none may rebind, lose its stripe phase or
/// take the cursor with it.
fn expandAbove() !void {
    const s0 = try rows("cursor below", null);
    // Select three below, insert one above the selection, then step Down.
    const dir = try pickDir(s0, 1, 5);
    const row = try rowAt(s0, dir.pos + 3);
    rig.say("cursor below: selecting {s}, then clicking the chevron of {s}", .{ base(row.path), base(dir.path) });
    const s1 = try click(row.label_x, row.y, "  selected", null);
    try cursorOn(s1, row.path);
    const s2 = try click(dir.expander_x, dir.expander_y, "  expanded above", s1.n_items + 1);
    rig.shot("above-expanded", .{});
    try stable(s1, s2, dir.path);
    if (s2.n_items != s1.n_items + 1) return rig.fail("the child was not inserted", .{});
    try cursorOn(s2, row.path);
    const next = try rowAt(s2, (try rowOf(s2, row.path)).pos + 1);
    const s3 = try key("Down", "  Down", null);
    try cursorOn(s3, next.path);
    const open = try rowOf(s3, dir.path);
    const s4 = try click(open.expander_x, open.expander_y, "  collapsed above", s1.n_items);
    try stable(s3, s4, dir.path);
    try cursorOn(s4, next.path);
}

/// Click-expand then click-collapse a directory of `kind`.
fn byClick(kind: u32, children: u32, label: []const u8) !void {
    const s0 = try rows(label, null);
    const dir = try pickDir(s0, kind, children);
    rig.say("{s}: clicking the chevron of {s}", .{ label, base(dir.path) });
    const s1 = try click(dir.expander_x, dir.expander_y, "  expanded", s0.n_items + children);
    rig.shot("click-expanded", .{});
    try stable(s0, s1, dir.path);
    const open = try rowOf(s1, dir.path);
    if (!open.expanded) return rig.fail("the directory did not expand", .{});
    if (s1.n_items != s0.n_items + children) return rig.fail("the children were not inserted", .{});
    const s2 = try click(open.expander_x, open.expander_y, "  collapsed", s0.n_items);
    try stable(s1, s2, dir.path);
    if ((try rowOf(s2, dir.path)).expanded) return rig.fail("the directory did not collapse", .{});
    if (s2.n_items != s0.n_items) return rig.fail("the children were not removed", .{});
}

/// Select a directory of `kind` by clicking it, expand it with Right,
/// step Down into it and Up back, collapse it with Left and step Down
/// to its next sibling.
fn byKeys(kind: u32, children: u32, label: []const u8) !void {
    const s0 = try rows(label, null);
    const dir = try pickDir(s0, kind, children);
    rig.say("{s}: selecting {s}, then Right", .{ label, base(dir.path) });
    const s1 = try click(dir.label_x, dir.y, "  selected", null);
    try cursorOn(s1, dir.path);

    const s2 = try key("Right", "  Right", s1.n_items + children);
    rig.shot("key-expanded", .{});
    try stable(s1, s2, dir.path);
    const open = try rowOf(s2, dir.path);
    if (!open.expanded) return rig.fail("Right did not expand the directory", .{});
    if (s2.n_items != s1.n_items + children) return rig.fail("the children were not inserted", .{});
    try cursorOn(s2, dir.path);

    try cursorOn(try key("Down", "  Down", null), (try rowAt(s2, open.pos + 1)).path);
    const s4 = try key("Up", "  Up", null);
    try cursorOn(s4, dir.path);

    const s5 = try key("Left", "  Left", s1.n_items);
    try stable(s4, s5, dir.path);
    const closed = try rowOf(s5, dir.path);
    if (closed.expanded) return rig.fail("Left did not collapse the directory", .{});
    try cursorOn(s5, dir.path);
    try cursorOn(try key("Down", "  Down", null), (try rowAt(s5, closed.pos + 1)).path);
}

/// Expand a `kind 2` directory with Right, walk Down to its `inner`
/// subdirectory, expand that too and step Down into it.
fn nested() !void {
    const s0 = try rows("nested", null);
    const dir = try pickDir(s0, 2, 3);
    rig.say("nested: selecting {s}, Right, down to inner, Right", .{base(dir.path)});
    _ = try click(dir.label_x, dir.y, "  selected", null);
    const s1 = try key("Right", "  Right", s0.n_items + 2);
    try stable(s0, s1, dir.path);
    const inner = try std.fmt.allocPrint(rig.arena, "{s}/inner", .{dir.path});
    const s2 = for (0..3) |_| {
        const l = try key("Down", "  Down", null);
        if (std.mem.eql(u8, l.focus_path, inner)) break l;
    } else return rig.fail("Down never reached the inner directory", .{});
    try cursorOn(s2, inner);
    const s3 = try key("Right", "  Right (inner)", s1.n_items + 3);
    try stable(s2, s3, inner);
    const open = try rowOf(s3, inner);
    if (!open.expanded) return rig.fail("Right did not expand the inner directory", .{});
    try cursorOn(s3, inner);
    const deep = try rowAt(s3, open.pos + 1);
    if (deep.depth != 2) return rig.fail("the row below inner is not its child", .{});
    try cursorOn(try key("Down", "  Down", null), deep.path);
}

/// Right on an empty directory: nothing inserted, nothing moves, and
/// Down reaches the next sibling.
fn empty() !void {
    const s0 = try rows("empty", null);
    const dir = try pickDir(s0, 0, 1);
    rig.say("empty: selecting {s}, then Right", .{base(dir.path)});
    const s1 = try click(dir.label_x, dir.y, "  selected", null);
    try rig.app.pressKey(rig.win, "Right");
    // Time enough for rows that must not come.
    rig.pump(1500);
    const s2 = try rows("  Right", null);
    try stable(s1, s2, dir.path);
    if (s2.n_items != s1.n_items) return rig.fail("rows appeared under an empty directory", .{});
    try cursorOn(s2, dir.path);
    const next = try rowAt(s2, (try rowOf(s2, dir.path)).pos + 1);
    try cursorOn(try key("Down", "  Down", null), next.path);
}

/// Wheel down to at least 400. The offset moves at once, the rows with the
/// next frame: wait until those on screen are the ones it asks for.
fn scrollDown() !void {
    const l = try rows("at the top", null);
    const x = l.rows[0].label_x + 40;
    const y = l.rows[l.rows.len / 2].y;
    for (0..12) |_| {
        try rig.app.scroll(rig.win, x, y, 0, 3);
        var wait = rig.within(10_000);
        const s = while (wait.more()) {
            const s = try rows("scrolling", null);
            const row_height = s.upper / @as(f64, @floatFromInt(s.n_items));
            if (@abs(s.scroll / row_height - @as(f64, @floatFromInt(s.rows[0].pos))) < 2) break s;
        } else return rig.fail("the rows did not follow the scroll offset", .{});
        if (s.scroll >= 400) return;
    }
    return rig.fail("could not scroll the listing down", .{});
}

/// Opt-in measurement (`SKETERM_SMOKE_TREE_BIG=<entries>`): list a folder
/// that big, then add files to it one at a time, and say what each
/// render cost. Asserts nothing beyond the listing completing.
fn big() !void {
    const n = std.fmt.parseInt(u32, env.get("SKETERM_SMOKE_TREE_BIG") orelse return, 10) catch
        return rig.fail("SKETERM_SMOKE_TREE_BIG is not a count", .{});
    for (0..n) |i| try touch("big/file-{d:0>6}.txt", .{i});
    const t0 = clock.nowMs();
    try rig.tell(.{ .cmd = "browser-here", .pane = 1, .data = rig.path("big", .{}) });
    try waitItems(n, t0);
    for (0..5) |k| {
        const t1 = clock.nowMs();
        try touch("big/new-{d}.txt", .{k});
        try waitItems(n + @as(u32, @intCast(k)) + 1, t1);
    }
}

fn waitItems(want: u32, t0: i64) !void {
    var wait = rig.within(45_000);
    while (wait.more()) if (listing()) |l| if (l.n_items >= want)
        return rig.say("big: {d} items after {d} ms; {d} renders, last {d} us (sort {d} us, rows {d} us)", .{ l.n_items, clock.nowMs() - t0, l.renders, l.render_us, l.sort_us, l.list_us });
    return rig.fail("the big listing never completed", .{});
}

fn touch(comptime fmt: []const u8, args: anytype) !void {
    _ = try rig.file(try std.fmt.allocPrint(rig.arena, fmt, args), "");
}

/// Click the Name header: adjacent top-level rows say that the order turned.
fn sortDown() !void {
    const Columns = struct { listing: struct { columns: []struct { title: []const u8, x: f64, width: f64, y: f64 } = &.{} } = .{} };
    const l = rig.ask(Columns, .{ .cmd = "browser-columns", .pane = 1 }) orelse return rig.fail("browser-columns: {s}", .{rig.answer});
    const col = for (l.listing.columns) |col| {
        if (std.mem.eql(u8, col.title, "Name")) break col;
    } else return rig.fail("no Name column header", .{});
    rig.say("sorting: clicking the Name header", .{});
    try rig.app.click(rig.win, col.x + col.width / 2, col.y, 1);
    var wait = rig.within(5_000);
    while (wait.more()) {
        const s = try rows("sorted", null);
        for (s.rows[0 .. s.rows.len - 1], s.rows[1..]) |a, b| {
            if (a.depth != 0 or b.depth != 0 or a.pos + 1 != b.pos) continue;
            if (std.mem.order(u8, base(a.path), base(b.path)) == .gt) return;
            break;
        }
    }
    return rig.fail("the Name header did not reverse the sort", .{});
}

fn run() !void {
    for (0..DIRS) |i| {
        _ = try rig.folder(try std.fmt.allocPrint(rig.arena, "files/d-{d:0>3}", .{i}));
        for (0..([_]usize{ 0, 1, 1, 3 })[i % 4]) |k| try touch("files/d-{d:0>3}/c-{d}.txt", .{ i, k });
        if (i % 4 == 2) for (0..3) |k| try touch("files/d-{d:0>3}/inner/deep-{d}.txt", .{ i, k });
    }
    for (0..FILES) |i| try touch("files/f-{d:0>3}.txt", .{i});
    // Zebra stripes on: an odd number of inserted children flips the
    // parity of every row after them, the case most likely to rebind.
    _ = try rig.file("sketerm/places.json", "{\"zebra\":true}\n");

    try rig.open("1600x1000");
    try rig.start(.{});
    try rig.resize(1200, 700);
    try rig.tell(.{ .cmd = "browser-here", .pane = 1, .data = rig.path("files", .{}) });
    const l = try rows("initial", DIRS + FILES);
    if (l.n_items < DIRS + FILES) return rig.fail("only {d} rows listed", .{l.n_items});
    try scrollDown();
    rig.shot("1-scrolled", .{});

    rig.stage = "click expand/collapse (zig-out/smoke-tree-click-expanded.png)";
    try byClick(3, 3, "click, three children");
    rig.stage = "click expand/collapse (odd count)";
    try byClick(1, 1, "click, one child");
    rig.stage = "Right/Down/Up/Left (zig-out/smoke-tree-key-expanded.png)";
    try byKeys(3, 3, "keys, three children");
    rig.stage = "nested expand";
    try nested();
    rig.stage = "empty directory";
    try empty();
    rig.stage = "expand above the cursor (zig-out/smoke-tree-above-expanded.png)";
    try expandAbove();
    rig.stage = "collapse under the cursor";
    try collapseUnder();
    rig.stage = "collapse a selected child with Left";
    try collapseLeft();
    rig.stage = "collapse a multi-selection";
    try collapseMulti();

    rig.stage = "a descending sort";
    try sortDown();
    try scrollDown();
    try byKeys(1, 1, "sorted, keys");
    try byClick(3, 3, "sorted, click");

    rig.stage = "big folder";
    try big();
    rig.say("PASS: expanding and collapsing rows keeps the scroll, the rows on screen and the keyboard cursor", .{});
}
