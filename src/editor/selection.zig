//! Multi-selection model: sorted, non-overlapping anchor/head ranges.
//!
//! A caret is an empty range (anchor == head). `normalize` sorts by
//! range start and merges overlapping/duplicate ranges while keeping
//! track of which merged range the primary landed in. Mapping through
//! a transaction uses transaction.mapOffset with the editor/other bias
//! (see transaction.MapMode).

const std = @import("std");
const Allocator = std.mem.Allocator;
const tr = @import("transaction.zig");

pub const Selection = struct {
    anchor: usize,
    head: usize,
    /// Where up and down want the head to be on its row, in px. Kept over a row
    /// that is too short; any other move or an edit forgets it (`forgetGoals`).
    goal_x: ?f32 = null,

    pub fn caret(pos: usize) Selection {
        return .{ .anchor = pos, .head = pos };
    }

    pub fn start(self: Selection) usize {
        return @min(self.anchor, self.head);
    }

    pub fn end(self: Selection) usize {
        return @max(self.anchor, self.head);
    }

    pub fn isCaret(self: Selection) bool {
        return self.anchor == self.head;
    }

    /// True when the ranges overlap, or when either is a caret touching
    /// the other. Two adjacent non-empty ranges do NOT overlap.
    fn shouldMerge(a: Selection, b: Selection) bool {
        if (b.start() < a.end() and a.start() < b.end()) return true;
        if (a.isCaret() and a.anchor >= b.start() and a.anchor <= b.end()) return true;
        if (b.isCaret() and b.anchor >= a.start() and b.anchor <= a.end()) return true;
        return false;
    }
};

pub const SelectionSet = struct {
    sels: std.ArrayList(Selection),
    primary_index: usize,

    pub fn init() SelectionSet {
        return .{ .sels = .empty, .primary_index = 0 };
    }

    pub fn initSingle(alloc: Allocator, sel: Selection) !SelectionSet {
        var set = SelectionSet.init();
        try set.sels.append(alloc, sel);
        return set;
    }

    pub fn deinit(self: *SelectionSet, alloc: Allocator) void {
        self.sels.deinit(alloc);
    }

    pub fn count(self: *const SelectionSet) usize {
        return self.sels.items.len;
    }

    pub fn primary(self: *const SelectionSet) Selection {
        return self.sels.items[self.primary_index];
    }

    /// Adds a selection, makes it primary, and normalizes.
    pub fn add(self: *SelectionSet, alloc: Allocator, sel: Selection) !void {
        try self.sels.append(alloc, sel);
        self.primary_index = self.sels.items.len - 1;
        self.normalize();
    }

    /// Removes the selection at `index`; the set keeps at least one
    /// selection semantically — removing the last one is the caller's
    /// bug (asserted). Primary is re-aimed if it pointed at `index`.
    pub fn remove(self: *SelectionSet, index: usize) void {
        std.debug.assert(self.sels.items.len > 1);
        _ = self.sels.orderedRemove(index);
        if (self.primary_index >= self.sels.items.len) {
            self.primary_index = self.sels.items.len - 1;
        } else if (self.primary_index > index) {
            self.primary_index -= 1;
        }
    }

    pub fn forgetGoals(self: *SelectionSet) void {
        for (self.sels.items) |*s| s.goal_x = null;
    }

    /// Collapses to only the primary selection.
    pub fn keepPrimaryOnly(self: *SelectionSet) void {
        const p = self.primary();
        self.sels.clearRetainingCapacity();
        self.sels.appendAssumeCapacity(p);
        self.primary_index = 0;
    }

    /// Sorts by range start and merges overlaps. Merged ranges span the
    /// union; the merged selection keeps the direction (anchor<=head or
    /// not) of the first range in the merged run. Stable for the
    /// primary: it follows the range it was merged into.
    pub fn normalize(self: *SelectionSet) void {
        const items = self.sels.items;
        if (items.len <= 1) {
            self.primary_index = 0;
            return;
        }
        // Track the primary by tagging: remember its value pre-sort.
        const primary_sel = items[self.primary_index];

        std.mem.sort(Selection, items, {}, struct {
            fn lt(_: void, a: Selection, b: Selection) bool {
                if (a.start() != b.start()) return a.start() < b.start();
                return a.end() < b.end();
            }
        }.lt);

        var w: usize = 0;
        var new_primary: usize = 0;
        var primary_found = false;
        for (items) |s| {
            const is_primary = !primary_found and s.anchor == primary_sel.anchor and s.head == primary_sel.head;
            if (w > 0 and Selection.shouldMerge(items[w - 1], s)) {
                const prev = items[w - 1];
                const ns = @min(prev.start(), s.start());
                const ne = @max(prev.end(), s.end());
                const reversed = prev.anchor > prev.head;
                const head = if (reversed) ns else ne;
                items[w - 1] = .{
                    .anchor = if (reversed) ne else ns,
                    .head = head,
                    .goal_x = if (head == prev.head) prev.goal_x else s.goal_x,
                };
                if (is_primary) {
                    new_primary = w - 1;
                    primary_found = true;
                }
            } else {
                items[w] = s;
                if (is_primary) {
                    new_primary = w;
                    primary_found = true;
                }
                w += 1;
            }
        }
        self.sels.shrinkRetainingCapacity(w);
        self.primary_index = if (primary_found) new_primary else 0;
    }

    /// Maps every selection through an applied transaction's edits
    /// (pre-transaction coordinates, sorted, non-overlapping). Use
    /// `.editor` for the view that produced the edit and `.other` for
    /// any other view of the same document, then re-normalizes.
    pub fn mapThrough(self: *SelectionSet, edits: []const tr.Edit, mode: tr.MapMode) void {
        for (self.sels.items) |*s| {
            s.anchor = tr.mapOffset(edits, s.anchor, mode);
            s.head = tr.mapOffset(edits, s.head, mode);
        }
        self.normalize();
    }
};

// ======================================================================
// Tests
// ======================================================================

const testing = std.testing;

fn setOf(sels: []const Selection) !SelectionSet {
    var set = SelectionSet.init();
    for (sels) |s| try set.sels.append(testing.allocator, s);
    return set;
}

fn span(anchor: usize, head: usize) Selection {
    return .{ .anchor = anchor, .head = head };
}

fn expectMapped(edit: tr.Edit, mode: tr.MapMode, before: []const Selection, after: []const Selection) !void {
    var set = try setOf(before);
    defer set.deinit(testing.allocator);
    set.mapThrough(&.{edit}, mode);
    try testing.expectEqualSlices(Selection, after, set.sels.items);
}

test "selection normalize sorts and merges, and the primary follows its range" {
    // The last one is the primary.
    for ([_]struct { before: []const Selection, after: []const Selection, primary: usize }{
        .{ .before = &.{ span(10, 20), span(0, 5), span(15, 25) }, .after = &.{ span(0, 5), span(10, 25) }, .primary = 1 },
        // Ranges that only touch stay two; carets on one place are one.
        .{ .before = &.{ span(0, 5), span(5, 9) }, .after = &.{ span(0, 5), span(5, 9) }, .primary = 1 },
        .{ .before = &.{ span(3, 3), span(3, 3), span(7, 7) }, .after = &.{ span(3, 3), span(7, 7) }, .primary = 1 },
        .{ .before = &.{ span(2, 8), span(5, 5) }, .after = &.{span(2, 8)}, .primary = 0 },
        // The first one's direction is kept.
        .{ .before = &.{ span(20, 10), span(15, 25) }, .after = &.{span(25, 10)}, .primary = 0 },
    }) |case| {
        var set = try setOf(case.before);
        defer set.deinit(testing.allocator);
        set.primary_index = case.before.len - 1;
        set.normalize();
        try testing.expectEqualSlices(Selection, case.after, set.sels.items);
        try testing.expectEqual(case.primary, set.primary_index);
    }
}

test "selection add and remove manage primary" {
    var set = try SelectionSet.initSingle(testing.allocator, Selection.caret(0));
    defer set.deinit(testing.allocator);
    try set.add(testing.allocator, Selection.caret(10));
    try testing.expectEqual(@as(usize, 10), set.primary().head);
    try set.add(testing.allocator, Selection.caret(5));
    try testing.expectEqual(@as(usize, 3), set.count());
    try testing.expectEqual(@as(usize, 5), set.primary().head);
    set.remove(0);
    try testing.expectEqual(@as(usize, 2), set.count());
    try testing.expectEqual(@as(usize, 5), set.primary().head);
    set.keepPrimaryOnly();
    try testing.expectEqual(@as(usize, 1), set.count());
    try testing.expectEqual(@as(usize, 5), set.primary().head);
}

test "selection mapping through an edit" {
    const insert: tr.Edit = .{ .offset = 5, .deleted_len = 0, .inserted = "XX" };
    try expectMapped(insert, .other, &.{ span(0, 3), span(5, 5), span(7, 9) }, &.{ span(0, 3), span(5, 5), span(9, 11) });
    // The caret that typed goes along with what it typed.
    try expectMapped(insert, .editor, &.{span(5, 5)}, &.{span(7, 7)});
    // What lay in a deleted [4, 10) is at its start.
    const delete: tr.Edit = .{ .offset = 4, .deleted_len = 6, .inserted = "" };
    try expectMapped(delete, .other, &.{ span(2, 6), span(8, 14), span(20, 20) }, &.{ span(2, 4), span(4, 8), span(14, 14) });
    const all: tr.Edit = .{ .offset = 0, .deleted_len = 10, .inserted = "" };
    try expectMapped(all, .other, &.{ span(1, 4), span(6, 9) }, &.{span(0, 0)});
}

test "selection mapping through a multi-edit transaction" {
    const edits = [_]tr.Edit{
        .{ .offset = 0, .deleted_len = 3, .inserted = "A" }, // -2
        .{ .offset = 10, .deleted_len = 0, .inserted = "BB" }, // +2
    };
    var set = try setOf(&.{
        Selection.caret(5), // -2 -> 3
        Selection.caret(12), // -2 +2 -> 12
    });
    defer set.deinit(testing.allocator);
    set.mapThrough(&edits, .other);
    try testing.expectEqual(@as(usize, 3), set.sels.items[0].head);
    try testing.expectEqual(@as(usize, 12), set.sels.items[1].head);
}
