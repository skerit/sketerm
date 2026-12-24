//! What a view of a document keeps when the text changes under it: its carets and the line at its top. The view an
//! edit is made from moves its own (`view_model.zig`); this is for every other view of the same text.

const std = @import("std");
const Document = @import("document.zig").Document;
const SelectionSet = @import("selection.zig").SelectionSet;
const tr = @import("transaction.zig");

/// Carry `sels` through `edits`, which are about to be applied to `doc`, unless they are the ones the edit is made
/// from.
pub fn carets(sels: *SelectionSet, doc: *const Document, edits: []const tr.Edit) void {
    if (doc.by != sels) sels.mapThrough(edits, .other);
}

/// The number the text at the start of `line` has once `edits` are applied to `doc`, which still has the old text.
/// Whole lines put right in front of it push it down; a line that goes leaves the place it was at.
pub fn line(doc: *const Document, edits: []const tr.Edit, old: usize) usize {
    const at = doc.rope.lineToOffset(@min(old, doc.rope.lineCount() - 1));
    var out = @min(old, doc.rope.lineCount() - 1);
    for (edits) |e| {
        const end = e.offset + e.deleted_len;
        const in_front = e.offset < at or
            (end == at and std.mem.endsWith(u8, e.inserted, "\n"));
        if (!in_front) break;
        out -= doc.rope.newlinesBefore(@min(end, at)) - doc.rope.newlinesBefore(e.offset);
        out += std.mem.count(u8, e.inserted, "\n");
        if (end > at) break;
    }
    return out;
}

// ======================================================================
// Tests
// ======================================================================

const testing = std.testing;
const vm = @import("view_model.zig");
const Selection = @import("selection.zig").Selection;

/// One document and two views of it, wired as the editor wires them.
const Two = struct {
    doc: Document,
    a: SelectionSet,
    b: SelectionSet,
    a_top: usize = 0,
    b_top: usize = 0,

    fn init(self: *Two, text: []const u8, a_at: Selection, b_at: Selection) !void {
        self.* = .{
            .doc = try Document.initFromBytes(testing.allocator, text),
            .a = try SelectionSet.initSingle(testing.allocator, a_at),
            .b = try SelectionSet.initSingle(testing.allocator, b_at),
        };
        self.doc.addObserver(.{ .ctx = self, .before_apply = observe });
    }

    fn deinit(self: *Two) void {
        self.a.deinit(testing.allocator);
        self.b.deinit(testing.allocator);
        self.doc.deinit();
    }

    fn observe(ctx: *anyopaque, doc: *const Document, edits: []const tr.Edit) void {
        const self: *Two = @ptrCast(@alignCast(ctx));
        carets(&self.a, doc, edits);
        carets(&self.b, doc, edits);
        self.b_top = line(doc, edits, self.b_top);
    }

    fn expect(self: *Two, text: []const u8, a_at: Selection, b_at: Selection) !void {
        const got = try self.doc.textAlloc(testing.allocator);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(text, got);
        try testing.expectEqual(a_at, self.a.primary());
        try testing.expectEqual(b_at, self.b.primary());
    }
};

test "viewfollow: typing in one view moves the other's caret with its text" {
    const alloc = testing.allocator;
    var two: Two = undefined;
    try two.init("one two three", .caret(4), .{ .anchor = 8, .head = 13 });
    defer two.deinit();
    try vm.insertText(alloc, &two.doc, &two.a, "and ");
    try two.expect("one and two three", .caret(8), .{ .anchor = 12, .head = 17 });
    // The other one types before it, and at the very place the first stands.
    try vm.insertText(alloc, &two.doc, &two.b, "3");
    try two.expect("one and two 3", .caret(8), .caret(13));
    two.b.sels.items[0] = .caret(8);
    try vm.insertText(alloc, &two.doc, &two.b, "x");
    try two.expect("one and xtwo 3", .caret(8), .caret(9));
}

test "viewfollow: undo in one view leaves the other's caret on its text" {
    const alloc = testing.allocator;
    var two: Two = undefined;
    try two.init("alpha\nbeta\ngamma\n", .caret(0), .caret(13));
    defer two.deinit();
    try vm.insertText(alloc, &two.doc, &two.a, "new line\n");
    try two.expect("new line\nalpha\nbeta\ngamma\n", .caret(9), .caret(22));
    // It moves on before the undo comes from the first.
    two.b.sels.items[0] = .{ .anchor = 15, .head = 19 };
    try vm.undo(alloc, &two.doc, &two.a);
    try two.expect("alpha\nbeta\ngamma\n", .caret(0), .{ .anchor = 6, .head = 10 });
    try vm.redo(alloc, &two.doc, &two.b);
    try testing.expectEqual(Selection{ .anchor = 15, .head = 19 }, two.b.primary());
    // The undo steps are the document's: what one typed, the other takes back.
    try vm.undo(alloc, &two.doc, &two.b);
    try testing.expectEqual(@as(usize, 17), two.doc.rope.len());
}

test "viewfollow: text deleted around a caret leaves it at the gap" {
    const alloc = testing.allocator;
    var two: Two = undefined;
    try two.init("0123456789", .{ .anchor = 2, .head = 8 }, .{ .anchor = 5, .head = 9 });
    defer two.deinit();
    try vm.insertText(alloc, &two.doc, &two.a, "");
    try two.expect("0189", .caret(2), .{ .anchor = 2, .head = 3 });
}

test "viewfollow: the line at the top keeps its text" {
    const alloc = testing.allocator;
    var doc = try Document.initFromBytes(alloc, "0\n1\n2\n3\n4\n5\n");
    defer doc.deinit();
    const L = struct {
        fn at(d: *const Document, edits: []const tr.Edit, old: usize) usize {
            return line(d, edits, old);
        }
    };
    // Lines above come and go.
    try testing.expectEqual(@as(usize, 5), L.at(&doc, &.{.{ .offset = 0, .deleted_len = 0, .inserted = "a\nb\n" }}, 3));
    try testing.expectEqual(@as(usize, 1), L.at(&doc, &.{.{ .offset = 0, .deleted_len = 4, .inserted = "" }}, 3));
    try testing.expectEqual(@as(usize, 3), L.at(&doc, &.{
        .{ .offset = 0, .deleted_len = 2, .inserted = "" },
        .{ .offset = 4, .deleted_len = 0, .inserted = "x\n" },
        .{ .offset = 10, .deleted_len = 2, .inserted = "" },
    }, 3));
    // Below, or within the line itself, nothing moves.
    try testing.expectEqual(@as(usize, 3), L.at(&doc, &.{.{ .offset = 6, .deleted_len = 1, .inserted = "x\ny" }}, 3));
    try testing.expectEqual(@as(usize, 3), L.at(&doc, &.{.{ .offset = 7, .deleted_len = 0, .inserted = "\n\n" }}, 3));
    // Lines right in front of it push it down, text at its start does not.
    try testing.expectEqual(@as(usize, 4), L.at(&doc, &.{.{ .offset = 6, .deleted_len = 0, .inserted = "x\n" }}, 3));
    try testing.expectEqual(@as(usize, 3), L.at(&doc, &.{.{ .offset = 6, .deleted_len = 0, .inserted = "x" }}, 3));
    // It is in what goes: the place of the gap.
    try testing.expectEqual(@as(usize, 1), L.at(&doc, &.{.{ .offset = 2, .deleted_len = 8, .inserted = "" }}, 3));
    // The empty line behind the last newline is a line too.
    try testing.expectEqual(@as(usize, 5), L.at(&doc, &.{.{ .offset = 0, .deleted_len = 2, .inserted = "" }}, 6));
}
