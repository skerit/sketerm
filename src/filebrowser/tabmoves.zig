//! What a folder tab does when it goes to another window, apart from any
//! window: what of the old window's work goes along, how the windows are
//! called in a menu, and what letting go of a dragged tab means.

const std = @import("std");
const hostEq = @import("paths.zig").hostEq;

/// A folder, or a file something was done to. Null host is this computer.
pub const Place = struct {
    host: ?[]const u8 = null,
    path: []const u8,
};

/// Whether what was done to `done` belongs to the folder tab that goes rather
/// than to one that stays: undo and a running copy are the window's, and
/// follow the tab they were started in as far as their place tells. Between
/// two tabs the nearer folder has it, and one that stays wins a tie.
pub fn takes(done: Place, going: Place, staying: []const Place) bool {
    const mine = depth(done, going) orelse return false;
    for (staying) |other| {
        if (depth(done, other)) |theirs| if (theirs >= mine) return false;
    }
    return true;
}

/// How much of `done` the folder names, or null when it is not in there.
fn depth(done: Place, folder: Place) ?usize {
    if (!hostEq(done.host, folder.host)) return null;
    const base = std.mem.trimEnd(u8, folder.path, "/");
    if (!std.mem.startsWith(u8, done.path, base)) return null;
    if (done.path.len <= base.len or done.path[base.len] != '/') return null;
    return base.len;
}

/// What a window shows, for a menu that lists windows.
pub const Shown = struct {
    /// Its folder's name, as its title has it.
    title: []const u8,
    path: []const u8,
    /// Folder tabs besides the one on screen.
    more: usize = 0,
};

/// The name of `all[index]` in a list of these windows: its folder, with the
/// folder that one is in when another window shows one of the same name.
pub fn windowName(buf: []u8, all: []const Shown, index: usize) []const u8 {
    const it = all[index];
    const twin = for (all, 0..) |other, i| {
        if (i != index and std.mem.eql(u8, other.title, it.title)) break true;
    } else false;
    var w = std.Io.Writer.fixed(buf);
    w.writeAll(clip(it.title, 60)) catch {};
    if (twin) if (std.fs.path.dirname(it.path)) |parent| w.print(" in {s}", .{tail(parent, 40)}) catch {};
    if (it.more > 0) w.print(" and {d} more", .{it.more}) catch {};
    return w.buffered();
}

fn clip(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    return text[0..end];
}

/// The end of a path says more than its beginning.
fn tail(path: []const u8, max: usize) []const u8 {
    if (path.len <= max) return path;
    var start = path.len - max;
    while (start < path.len and path[start] & 0xC0 == 0x80) start += 1;
    return path[start..];
}

/// How a drag ended that no window of ours took.
pub const End = struct {
    how: enum {
        /// Something took it: a desktop that says so, or any window of GTK,
        /// where that is as good as the desktop.
        finished,
        no_target,
        /// Escape, where the system tells.
        given_up,
        /// Refused, let go beside every window, or Escape: Wayland has one
        /// word for the three.
        refused,
    },
    /// Whether the button came up, or it was Escape. Null where the system
    /// does not tell when nobody wanted the tab; KWin does.
    let_go: ?bool = null,
    /// Another Sketerm program took the drop to turn the tab down, which
    /// some systems report as taken all the same.
    foreign: bool = false,
    /// Escape came up again in one of our windows just after.
    escaped: bool = false,
    /// The pointer was over a window of ours when the button came up.
    over_ours: bool = false,
    /// Since it left the last one, null when it was over none.
    left_ms: ?i64 = null,
};

/// A compositor may take the drag away from the window under it before it says
/// that the drag is over, so a pointer that left only now was let go there.
const LEAVE_WITH_END_MS = 60;

/// Whether the tab was let go outside our windows, and so becomes one.
pub fn becomesWindow(end: End) bool {
    if (end.foreign or end.over_ours) return false;
    return switch (end.how) {
        .finished, .no_target => true,
        .given_up => false,
        .refused => !end.escaped and (end.let_go orelse ((end.left_ms orelse LEAVE_WITH_END_MS) >= LEAVE_WITH_END_MS)),
    };
}

/// The place among `middles`, the middles of the tabs from left to right, that
/// a tab let go at `x` gets: before the first one it is left of.
pub fn gapAt(middles: []const f64, x: f64) usize {
    for (middles, 0..) |middle, i| if (x < middle) return i;
    return middles.len;
}

/// Where a tab ends up that is dropped in `gap` of its own row, which counts
/// the tab itself.
pub fn ownGap(gap: usize, from: usize) usize {
    return if (gap > from) gap - 1 else gap;
}

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;

test "work goes along with the nearest folder, and stays when a tab that stays has it" {
    const notes: Place = .{ .path = "/home/u/notes" };
    const file: Place = .{ .path = "/home/u/notes/a.txt" };
    try t.expect(takes(file, notes, &.{}));
    try t.expect(takes(.{ .path = "/home/u/notes/deep/b" }, notes, &.{.{ .path = "/home/u" }}));
    // The other tab on the same folder, and one that is nearer.
    try t.expect(!takes(file, notes, &.{notes}));
    try t.expect(!takes(.{ .path = "/home/u/notes/deep/b" }, notes, &.{.{ .path = "/home/u/notes/deep" }}));
    // Another folder, a name that only begins the same, another computer.
    try t.expect(!takes(.{ .path = "/home/u/x" }, notes, &.{}));
    try t.expect(!takes(.{ .path = "/home/u/notes2/a" }, notes, &.{}));
    try t.expect(!takes(notes, notes, &.{}));
    try t.expect(!takes(.{ .host = "box", .path = "/home/u/notes/a.txt" }, notes, &.{}));
    try t.expect(takes(.{ .path = "/etc" }, .{ .path = "/" }, &.{notes}));
}

test "windows are called by their folder, with its parent only among twins" {
    var buf: [160]u8 = undefined;
    const all = [_]Shown{
        .{ .title = "src", .path = "/a/one/src" },
        .{ .title = "docs", .path = "/a/docs", .more = 2 },
        .{ .title = "src", .path = "/a/two/src", .more = 1 },
    };
    try t.expectEqualStrings("src in /a/one", windowName(&buf, &all, 0));
    try t.expectEqualStrings("docs and 2 more", windowName(&buf, &all, 1));
    try t.expectEqualStrings("src in /a/two and 1 more", windowName(&buf, &all, 2));
    const long = [_]Shown{.{ .title = &@as([59:0]u8, @splat('x')) ++ "\u{e9}tail", .path = "/" }};
    try t.expectEqual(@as(usize, 59), windowName(&buf, &long, 0).len);
}

test "a tab becomes a window only when it was let go outside ours" {
    try t.expect(becomesWindow(.{ .how = .no_target }));
    try t.expect(becomesWindow(.{ .how = .finished }));
    try t.expect(!becomesWindow(.{ .how = .given_up }));
    try t.expect(!becomesWindow(.{ .how = .refused, .over_ours = true }));
    try t.expect(!becomesWindow(.{ .how = .refused, .left_ms = 3 }));
    try t.expect(becomesWindow(.{ .how = .refused, .left_ms = 700 }));
    try t.expect(becomesWindow(.{ .how = .refused }));
    // KWin, which keeps the drag at our window until it is over.
    try t.expect(becomesWindow(.{ .how = .refused, .let_go = true, .left_ms = 3 }));
    try t.expect(!becomesWindow(.{ .how = .refused, .let_go = true, .over_ours = true }));
    try t.expect(!becomesWindow(.{ .how = .refused, .let_go = false, .left_ms = 700 }));
    // Our window takes every drop, as any window of GTK does.
    try t.expect(!becomesWindow(.{ .how = .finished, .let_go = true, .over_ours = true }));
    // Another Sketerm program, and Escape beside every window.
    try t.expect(!becomesWindow(.{ .how = .finished, .let_go = true, .foreign = true }));
    try t.expect(!becomesWindow(.{ .how = .refused, .let_go = true, .foreign = true, .left_ms = 700 }));
    try t.expect(!becomesWindow(.{ .how = .refused, .escaped = true, .left_ms = 700 }));
}

test "the gap a dropped tab gets" {
    const middles = [_]f64{ 50, 150, 250 };
    try t.expectEqual(0, gapAt(&middles, 10));
    try t.expectEqual(1, gapAt(&middles, 50));
    try t.expectEqual(3, gapAt(&middles, 900));
    try t.expectEqual(0, gapAt(&.{}, 5));
    // Its own two gaps leave it where it is.
    try t.expectEqual(1, ownGap(1, 1));
    try t.expectEqual(1, ownGap(2, 1));
    try t.expectEqual(2, ownGap(3, 1));
    try t.expectEqual(0, ownGap(0, 1));
}
