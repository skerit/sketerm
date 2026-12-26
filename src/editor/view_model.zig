//! GTK-free per-view editing operations: caret movement, multi-caret
//! text edits, deletion, naive auto-indent, tab stops, word/line
//! ranges — everything the GTK editor face does that is expressible
//! over Document + SelectionSet alone. The GTK layer owns the Layout:
//! up/down ask it where the rows are (`moveVertical`), and hit testing
//! stays there.
//!
//! All multi-selection edits build ONE transaction (sorted,
//! overlap-clamped) and map the selections through with `.editor`
//! bias, so undo restores them as a unit.
//!
//! Undo/redo move selections properly: Document hands back the edits
//! it applied plus the selection recorded before the undone
//! transaction, so `undo` restores the pre-edit selection and falls
//! back to MAPPING through the inverse edits — never a blind clamp.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Document = @import("document.zig").Document;
const tr = @import("transaction.zig");
const sel_mod = @import("selection.zig");
const Selection = sel_mod.Selection;
const SelectionSet = sel_mod.SelectionSet;
const unicode = @import("unicode.zig");

/// Fallback tab width for callers with no config (tests). The GTK face
/// passes `Config.editor_tab_width`.
pub const TAB_WIDTH: usize = 4;

pub const LineBounds = struct {
    /// 0-based line index.
    line: usize,
    /// Byte offset of the line's first byte.
    start: usize,
    /// Byte offset just past the last content byte (newline excluded).
    end: usize,
};

pub fn lineBoundsAt(doc: *const Document, offset: usize) LineBounds {
    const n = doc.rope.len();
    const off = @min(offset, n);
    const lc = doc.rope.offsetToLineCol(off);
    const start = doc.rope.lineToOffset(lc.line);
    const end = if (lc.line + 1 < doc.rope.lineCount())
        doc.rope.lineToOffset(lc.line + 1) - 1
    else
        n;
    return .{ .line = lc.line, .start = start, .end = end };
}

/// Next caret position to the right: grapheme (or word) within the
/// line; a caret at the line's end steps over the newline.
pub fn nextPos(alloc: Allocator, doc: *const Document, offset: usize, word: bool) usize {
    const n = doc.rope.len();
    if (offset >= n) return n;
    const lb = lineBoundsAt(doc, offset);
    if (offset >= lb.end) return @min(offset + 1, n);
    const text = doc.rope.sliceAlloc(alloc, lb.start, lb.end) catch return offset;
    defer alloc.free(text);
    const i = offset - lb.start;
    const next = if (word) unicode.nextWordBoundary(text, i) else unicode.nextGrapheme(text, i);
    return lb.start + next;
}

/// Previous caret position: grapheme (or word) within the line; a
/// caret at a line's start steps back over the newline.
pub fn prevPos(alloc: Allocator, doc: *const Document, raw_offset: usize, word: bool) usize {
    // Clamp like `nextPos` does: an offset past the end resolves to the
    // last (possibly empty) line, and stepping back inside a zero-length
    // slice used to index before its start.
    const offset = @min(raw_offset, doc.rope.len());
    if (offset == 0) return 0;
    const lb = lineBoundsAt(doc, offset);
    if (offset <= lb.start) return lb.start -| 1;
    const text = doc.rope.sliceAlloc(alloc, lb.start, lb.end) catch return offset;
    defer alloc.free(text);
    const i = offset - lb.start;
    const prev = if (word) unicode.prevWordBoundary(text, i) else unicode.prevGrapheme(text, i);
    return lb.start + prev;
}

fn moveHead(sel: *Selection, target: usize, extend: bool) void {
    sel.head = target;
    if (!extend) sel.anchor = target;
}

/// Left/right (dir -1/+1) by grapheme or word; plain arrows collapse
/// a range to its edge (the standard editor behaviour).
pub fn moveHorizontal(alloc: Allocator, doc: *const Document, sels: *SelectionSet, dir: i2, extend: bool, word: bool) void {
    for (sels.sels.items) |*s| {
        if (!extend and !s.isCaret() and !word) {
            const edge = if (dir < 0) s.start() else s.end();
            s.* = Selection.caret(edge);
            continue;
        }
        const target = if (dir < 0)
            prevPos(alloc, doc, s.head, word)
        else
            nextPos(alloc, doc, s.head, word);
        moveHead(s, target, extend);
    }
    sels.normalize();
}

/// The screen row a caret is on: its first place and its last, in
/// document offsets. Without soft wrap that is the line.
pub const RowSpan = struct {
    start: usize,
    end: usize,

    pub fn ofLine(doc: *const Document, offset: usize) RowSpan {
        const lb = lineBoundsAt(doc, offset);
        return .{ .start = lb.start, .end = lb.end };
    }
};

/// Where Home and End go, as in Kate: to the edge of the screen row
/// first, and from there to the edge of the line. Home on the line's
/// first row goes to its text, and from there to its very start.
pub fn edgeTarget(doc: *const Document, head: usize, row: RowSpan, to_end: bool) usize {
    const lb = lineBoundsAt(doc, head);
    if (to_end) return if (row.end < lb.end and head < row.end) row.end else lb.end;
    if (row.start > lb.start and head != row.start) return row.start;
    const text = firstTextAt(doc, lb);
    return if (head == text) lb.start else text;
}

/// The first place in the line that is not a space or a tab; the start of
/// a line without one.
fn firstTextAt(doc: *const Document, lb: LineBounds) usize {
    var it = doc.rope.iterateRange(lb.start, lb.end);
    var at = lb.start;
    while (it.next()) |chunk| {
        for (chunk) |b| {
            if (b != ' ' and b != '\t') return at;
            at += 1;
        }
    }
    return lb.start;
}

/// Home/End with no soft wrap, when the line is the screen row.
pub fn moveLineEdge(doc: *const Document, sels: *SelectionSet, to_end: bool, extend: bool) void {
    for (sels.sels.items) |*s| moveHead(s, edgeTarget(doc, s.head, .ofLine(doc, s.head), to_end), extend);
    sels.normalize();
}

/// Up and down by screen row (a wrapped line has several). Every caret goes
/// back to the x it wants (`Selection.goal_x`) as soon as a row is long enough.
/// `rows` knows the layout: `xOf(offset)`, and `step(offset, delta, x)`, the
/// place at `x` so many rows further, null where the text has no such row.
pub fn moveVertical(doc: *const Document, sels: *SelectionSet, rows: anytype, delta: isize, extend: bool) void {
    for (sels.sels.items) |*s| {
        const x = s.goal_x orelse rows.xOf(s.head);
        s.goal_x = x;
        moveHead(s, rows.step(s.head, delta, x) orelse if (delta < 0) 0 else doc.rope.len(), extend);
    }
    sels.normalize();
}

/// A caret one screen row above or below each caret, at the x that one wants.
/// The outermost is the primary.
pub fn addCaretVertical(alloc: Allocator, sels: *SelectionSet, rows: anytype, down: bool) !void {
    for (sels.sels.items) |*s| s.goal_x = s.goal_x orelse rows.xOf(s.head);
    const old = try alloc.dupe(Selection, sels.sels.items);
    defer alloc.free(old);
    for (0..old.len) |i| {
        const s = old[if (down) i else old.len - 1 - i];
        const at = rows.step(s.head, if (down) 1 else -1, s.goal_x.?) orelse continue;
        try sels.add(alloc, .{ .anchor = at, .head = at, .goal_x = s.goal_x });
    }
}

/// Ctrl+Home / Ctrl+End: document edges (collapses to one caret when
/// not extending, which is what every editor does).
pub fn moveDocEdge(doc: *const Document, sels: *SelectionSet, to_end: bool, extend: bool) void {
    const target = if (to_end) doc.rope.len() else 0;
    if (!extend) {
        sels.keepPrimaryOnly();
        sels.sels.items[0] = Selection.caret(target);
        return;
    }
    for (sels.sels.items) |*s| moveHead(s, target, true);
    sels.normalize();
}

pub fn selectAll(doc: *const Document, sels: *SelectionSet) void {
    sels.keepPrimaryOnly();
    sels.sels.items[0] = .{ .anchor = 0, .head = doc.rope.len() };
}

/// Escape: collapse to the primary caret.
pub fn collapseToPrimary(sels: *SelectionSet) void {
    sels.keepPrimaryOnly();
    const p = sels.sels.items[0];
    sels.sels.items[0] = Selection.caret(p.head);
}

pub fn clampSelections(doc: *const Document, sels: *SelectionSet) void {
    const n = doc.rope.len();
    for (sels.sels.items) |*s| {
        s.anchor = @min(s.anchor, n);
        s.head = @min(s.head, n);
    }
    sels.normalize();
}

// ---- edits -----------------------------------------------------------

/// Build + apply one transaction that replaces every selection with
/// `texts[i]` (texts.len == 1 reuses that text for all). Selections
/// end up as carets after their insertions.
fn replaceSelections(alloc: Allocator, doc: *Document, sels: *SelectionSet, texts: []const []const u8) !void {
    if (sels.sels.items.len == 0) return;
    var tx = tr.Transaction.init(doc.revision);
    defer tx.deinit(alloc);
    var prev_end: usize = 0;
    for (sels.sels.items, 0..) |s, i| {
        const text = texts[if (texts.len == 1) 0 else i];
        var start = s.start();
        var end = s.end();
        // Defensive overlap clamp (normalized sets should never need it).
        if (start < prev_end) start = prev_end;
        if (end < start) end = start;
        prev_end = end;
        try tx.addReplace(alloc, start, end - start, text);
    }
    _ = try doc.applyTransactionSel(&tx, snapshotOf(sels));
    sels.mapThrough(tx.edits.items, .editor);
}

/// Borrowed view of the current selection for the undo history (the
/// document copies what it keeps).
pub fn snapshotOf(sels: *const SelectionSet) @import("document.zig").SelSnapshot {
    return .{ .sels = sels.sels.items, .primary = sels.primary_index, .by = sels };
}

/// Insert `text` at every selection (replacing ranges). Multi-caret
/// paste = the same text at each caret.
pub fn insertText(alloc: Allocator, doc: *Document, sels: *SelectionSet, text: []const u8) !void {
    try replaceSelections(alloc, doc, sels, &.{text});
}

/// Enter: newline + a copy of the current line's leading whitespace
/// (clipped to the caret column so mid-indent Enter can't duplicate
/// text to the caret's right).
pub fn insertNewlineIndent(alloc: Allocator, doc: *Document, sels: *SelectionSet) !void {
    if (sels.sels.items.len == 0) return;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var texts: std.ArrayList([]const u8) = .empty;
    for (sels.sels.items) |s| {
        const lb = lineBoundsAt(doc, s.start());
        const line = try doc.rope.sliceAlloc(a, lb.start, lb.end);
        var ws: usize = 0;
        const caret_col = s.start() - lb.start;
        while (ws < line.len and ws < caret_col and (line[ws] == ' ' or line[ws] == '\t')) ws += 1;
        const t = try a.alloc(u8, 1 + ws);
        t[0] = '\n';
        @memcpy(t[1..], line[0..ws]);
        try texts.append(a, t);
    }
    try replaceSelections(alloc, doc, sels, texts.items);
}

/// Tab: with `spaces`, pad to the next `width` stop counted in BYTES
/// from the line start (naive: a line already containing tabs or wide
/// characters pads by byte column, not by rendered column); otherwise
/// insert one literal tab.
pub fn insertTabStop(alloc: Allocator, doc: *Document, sels: *SelectionSet, width: usize, spaces: bool) !void {
    if (sels.sels.items.len == 0) return;
    if (!spaces) return insertText(alloc, doc, sels, "\t");
    const w = @max(1, width);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var texts: std.ArrayList([]const u8) = .empty;
    for (sels.sels.items) |s| {
        const lb = lineBoundsAt(doc, s.start());
        const col = s.start() - lb.start;
        const n = w - (col % w);
        const t = try a.alloc(u8, n);
        @memset(t, ' ');
        try texts.append(a, t);
    }
    try replaceSelections(alloc, doc, sels, texts.items);
}

/// Backspace: delete the selection, or one grapheme (word with Ctrl)
/// before each caret.
pub fn deleteBackward(alloc: Allocator, doc: *Document, sels: *SelectionSet, word: bool) !void {
    try deleteDirectional(alloc, doc, sels, word, true);
}

/// Delete: forward variant of deleteBackward.
pub fn deleteForward(alloc: Allocator, doc: *Document, sels: *SelectionSet, word: bool) !void {
    try deleteDirectional(alloc, doc, sels, word, false);
}

fn deleteDirectional(alloc: Allocator, doc: *Document, sels: *SelectionSet, word: bool, backward: bool) !void {
    if (sels.sels.items.len == 0) return;
    var tx = tr.Transaction.init(doc.revision);
    defer tx.deinit(alloc);
    var prev_end: usize = 0;
    for (sels.sels.items) |s| {
        var start: usize = undefined;
        var end: usize = undefined;
        if (!s.isCaret()) {
            start = s.start();
            end = s.end();
        } else if (backward) {
            start = prevPos(alloc, doc, s.head, word);
            end = s.head;
        } else {
            start = s.head;
            end = nextPos(alloc, doc, s.head, word);
        }
        // Overlap clamp: two close carets may compute overlapping
        // word deletions.
        if (start < prev_end) start = prev_end;
        if (end <= start) continue;
        prev_end = end;
        try tx.addDelete(alloc, start, end - start);
    }
    if (tx.edits.items.len == 0) return;
    _ = try doc.applyTransactionSel(&tx, snapshotOf(sels));
    sels.mapThrough(tx.edits.items, .editor);
}

/// Undo, moving the selections with the change: the recorded pre-edit
/// selection is restored when the transaction carried one (what the
/// user had before they typed), else the live selections are MAPPED
/// through the inverse edits — never blind-clamped.
pub fn undo(alloc: Allocator, doc: *Document, sels: *SelectionSet) !void {
    const change = try doc.undoBy(sels);
    try applyChange(alloc, doc, sels, change);
}

pub fn redo(alloc: Allocator, doc: *Document, sels: *SelectionSet) !void {
    const change = try doc.redoBy(sels);
    try applyChange(alloc, doc, sels, change);
}

fn applyChange(alloc: Allocator, doc: *Document, sels: *SelectionSet, change: @import("document.zig").Change) !void {
    if (change.restore) |snap| {
        if (snap.sels.len > 0) {
            sels.sels.clearRetainingCapacity();
            try sels.sels.appendSlice(alloc, snap.sels);
            sels.primary_index = @min(snap.primary, sels.sels.items.len - 1);
            sels.normalize();
            clampSelections(doc, sels);
            return;
        }
    }
    sels.mapThrough(change.edits, .editor);
    clampSelections(doc, sels);
}

// ---- ranges + clipboard text ----------------------------------------

/// Concatenated text of every non-caret selection, "\n"-joined.
/// Caller frees. Empty slice when nothing is selected.
pub fn selectedText(alloc: Allocator, doc: *const Document, sels: *const SelectionSet) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var first = true;
    for (sels.sels.items) |s| {
        if (s.isCaret()) continue;
        if (!first) try out.append(alloc, '\n');
        first = false;
        const piece = try doc.rope.sliceAlloc(alloc, s.start(), s.end());
        defer alloc.free(piece);
        try out.appendSlice(alloc, piece);
    }
    return out.toOwnedSlice(alloc);
}

/// The word-class run around `offset` (double-click selection).
pub fn wordRangeAt(alloc: Allocator, doc: *const Document, offset: usize) Selection {
    const lb = lineBoundsAt(doc, offset);
    if (lb.end == lb.start) return Selection.caret(lb.start);
    const text = doc.rope.sliceAlloc(alloc, lb.start, lb.end) catch return Selection.caret(offset);
    defer alloc.free(text);
    var i = @min(offset - lb.start, text.len - 1);
    while (i > 0 and (text[i] & 0xC0) == 0x80) i -= 1;
    const cls = unicode.wordClassOf(unicode.decodeAt(text, i).cp);
    var s = i;
    while (s > 0) {
        var p = s - 1;
        while (p > 0 and (text[p] & 0xC0) == 0x80) p -= 1;
        if (unicode.wordClassOf(unicode.decodeAt(text, p).cp) != cls) break;
        s = p;
    }
    var e = i + unicode.decodeAt(text, i).len;
    while (e < text.len) {
        const d = unicode.decodeAt(text, e);
        if (unicode.wordClassOf(d.cp) != cls) break;
        e += d.len;
    }
    return .{ .anchor = lb.start + s, .head = lb.start + e };
}

/// The whole line containing `offset`, trailing newline included
/// (triple-click selection).
pub fn lineRangeAt(doc: *const Document, offset: usize) Selection {
    const lb = lineBoundsAt(doc, offset);
    const end = @min(lb.end + 1, doc.rope.len());
    return .{ .anchor = lb.start, .head = end };
}

// ======================================================================
// Tests
// ======================================================================

const testing = std.testing;
const Sheet = @import("testsheet.zig").Sheet;
const check = @import("testsheet.zig").check;

fn docOf(text: []const u8) !Document {
    return try Document.initFromBytes(testing.allocator, text);
}

test "view_model arrows cross lines and whole characters, and collapse a range" {
    for ([_][2][]const u8{ .{ "ab|\ne\u{301}f", "ab\n|e\u{301}f" }, .{ "ab\n|e\u{301}f", "ab\ne\u{301}|f" } }) |case| {
        try check(case[0], moveHorizontal, .{ 1, false, false }, {}, case[1]);
        try check(case[1], moveHorizontal, .{ -1, false, false }, {}, case[0]);
    }
    try check("h^ell|o", moveHorizontal, .{ -1, false, false }, {}, "h|ello");
    try check("|foo bar", moveHorizontal, .{ 1, false, true }, {}, "foo| bar");
}

test "view_model line and document edges" {
    var s = try Sheet.init("foo| bar\nbaz");
    defer s.deinit();
    moveLineEdge(&s.doc, &s.sels, true, false);
    try s.expect("foo bar|\nbaz");
    moveLineEdge(&s.doc, &s.sels, false, false);
    try s.expect("|foo bar\nbaz");
    moveDocEdge(&s.doc, &s.sels, true, false);
    try s.expect("foo bar\nbaz|");
}

test "view_model Home and End go to the screen row, then the line" {
    var doc = try docOf("  one two three\n   \nx");
    defer doc.deinit();
    // Without wrap: the text, then the very start, then the text again.
    const line = RowSpan.ofLine(&doc, 9);
    try testing.expectEqual(@as(usize, 2), edgeTarget(&doc, 9, line, false));
    try testing.expectEqual(@as(usize, 0), edgeTarget(&doc, 2, line, false));
    try testing.expectEqual(@as(usize, 2), edgeTarget(&doc, 0, line, false));
    try testing.expectEqual(@as(usize, 15), edgeTarget(&doc, 9, line, true));
    // A line of white space has no text to go to.
    try testing.expectEqual(@as(usize, 16), edgeTarget(&doc, 18, .ofLine(&doc, 18), false));
    // Wrapped before "three": the second row starts at 10, the first one
    // ends at the space at 9.
    const first = RowSpan{ .start = 0, .end = 9 };
    const second = RowSpan{ .start = 10, .end = 15 };
    try testing.expectEqual(@as(usize, 9), edgeTarget(&doc, 4, first, true));
    try testing.expectEqual(@as(usize, 15), edgeTarget(&doc, 9, first, true));
    try testing.expectEqual(@as(usize, 10), edgeTarget(&doc, 13, second, false));
    try testing.expectEqual(@as(usize, 2), edgeTarget(&doc, 10, second, false));
}

/// The rows of a text where every letter is 1 wide and `wrap` of them fill a row.
const Grid = struct {
    doc: *const Document,
    wrap: usize,

    const Row = struct { start: usize, end: usize };

    fn rows(self: Grid, buf: *[16]Row) []Row {
        var out: std.ArrayList(Row) = .initBuffer(buf);
        for (0..self.doc.rope.lineCount()) |line| {
            var at = self.doc.rope.lineToOffset(line);
            const end = lineBoundsAt(self.doc, at).end;
            while (at + self.wrap < end) : (at += self.wrap) {
                out.appendAssumeCapacity(.{ .start = at, .end = at + self.wrap - 1 });
            }
            out.appendAssumeCapacity(.{ .start = at, .end = end });
        }
        return out.items;
    }

    fn rowAt(all: []const Row, offset: usize) usize {
        var i = all.len - 1;
        while (all[i].start > offset) i -= 1;
        return i;
    }

    pub fn xOf(self: Grid, offset: usize) f32 {
        var buf: [16]Row = undefined;
        const all = self.rows(&buf);
        return @floatFromInt(offset - all[rowAt(all, offset)].start);
    }

    pub fn step(self: Grid, offset: usize, delta: isize, x: f32) ?usize {
        var buf: [16]Row = undefined;
        const all = self.rows(&buf);
        const to = @as(isize, @intCast(rowAt(all, offset))) + delta;
        if (to < 0 or to >= all.len) return null;
        const row = all[@intCast(to)];
        return @min(row.start + @as(usize, @intFromFloat(x)), row.end);
    }
};

const Vertical = enum { up, down, select_down, add_above, add_below, forget };

/// The carets of `before` after each step, on rows of `wrap` letters.
fn checkVertical(wrap: usize, before: []const u8, steps: []const struct { Vertical, []const u8 }) !void {
    var s = try Sheet.init(before);
    defer s.deinit();
    const grid: Grid = .{ .doc = &s.doc, .wrap = wrap };
    for (steps, 0..) |step, i| {
        errdefer std.debug.print("step {d} on: {s}\n", .{ i, before });
        switch (step[0]) {
            .up => moveVertical(&s.doc, &s.sels, grid, -1, false),
            .down => moveVertical(&s.doc, &s.sels, grid, 1, false),
            .select_down => moveVertical(&s.doc, &s.sels, grid, 1, true),
            .add_above, .add_below => |to| {
                try addCaretVertical(testing.allocator, &s.sels, grid, to == .add_below);
                // The view follows the primary: the outermost.
                try testing.expectEqual(if (to == .add_below) s.sels.count() - 1 else 0, s.sels.primary_index);
            },
            .forget => s.sels.forgetGoals(),
        }
        try s.expect(step[1]);
    }
}

test "view_model up and down go back to the wanted column after a short line" {
    try checkVertical(99, "abcd|e\nx\n\nabcde", &.{
        .{ .down, "abcde\nx|\n\nabcde" },
        .{ .down, "abcde\nx\n|\nabcde" },
        .{ .down, "abcde\nx\n\nabcd|e" },
        .{ .down, "abcde\nx\n\nabcde|" },
        .{ .up, "abcde\nx\n|\nabcde" },
        .{ .up, "abcde\nx|\n\nabcde" },
        .{ .up, "abcd|e\nx\n\nabcde" },
        .{ .up, "|abcde\nx\n\nabcde" },
        .{ .select_down, "^abcde\nx|\n\nabcde" },
        .{ .forget, "^abcde\nx|\n\nabcde" },
        .{ .select_down, "^abcde\nx\n|\nabcde" },
        .{ .select_down, "^abcde\nx\n\na|bcde" },
    });
    // Each caret has its own.
    try checkVertical(99, "a|bcde\nabcd|e\nx\n\nabcde\nabcde", &.{
        .{ .down, "abcde\na|bcde\nx|\n\nabcde\nabcde" },
        .{ .down, "abcde\nabcde\nx|\n|\nabcde\nabcde" },
        .{ .down, "abcde\nabcde\nx\n|\nabcd|e\nabcde" },
        .{ .down, "abcde\nabcde\nx\n\na|bcde\nabcd|e" },
    });
    // Row by row in a wrapped line.
    try checkVertical(4, "abc|defghij\nab\nabcdef", &.{
        .{ .down, "abcdefg|hij\nab\nabcdef" },
        .{ .down, "abcdefghij|\nab\nabcdef" },
        .{ .down, "abcdefghij\nab|\nabcdef" },
        .{ .down, "abcdefghij\nab\nabc|def" },
        .{ .up, "abcdefghij\nab|\nabcdef" },
        .{ .up, "abcdefghij|\nab\nabcdef" },
        .{ .up, "abcdefg|hij\nab\nabcdef" },
    });
}

test "view_model added carets go back to the wanted column after a short line" {
    try checkVertical(99, "abcd|e\nx\n\nabcde", &.{
        .{ .add_below, "abcd|e\nx|\n\nabcde" },
        .{ .add_below, "abcd|e\nx|\n|\nabcde" },
        .{ .add_below, "abcd|e\nx|\n|\nabcd|e" },
        .{ .add_below, "abcd|e\nx|\n|\nabcd|e" },
        .{ .up, "|abcd|e\nx|\n|\nabcde" },
        .{ .down, "abcde\nx|\n|\nabcd|e" },
    });
    try checkVertical(99, "abcde\n\nx\nabcd|e", &.{
        .{ .add_above, "abcde\n\nx|\nabcd|e" },
        .{ .add_above, "abcde\n|\nx|\nabcd|e" },
        .{ .add_above, "abcd|e\n|\nx|\nabcd|e" },
        .{ .add_above, "abcd|e\n|\nx|\nabcd|e" },
    });
    // Each caret has its own, also where a new one lands on an old one.
    try checkVertical(99, "a|bcde\n\nabcd|e\nx\nabcde\nabcde", &.{
        .{ .add_below, "a|bcde\n|\nabcd|e\nx|\nabcde\nabcde" },
        .{ .add_below, "a|bcde\n|\na|bcd|e\nx|\nabcd|e\nabcde" },
        .{ .add_below, "a|bcde\n|\na|bcd|e\nx|\nabcd|e\nabcd|e" },
    });
    // Row by row in a wrapped line.
    try checkVertical(4, "abc|defghij\nab\nabcdef", &.{
        .{ .add_below, "abc|defg|hij\nab\nabcdef" },
        .{ .add_below, "abc|defg|hij|\nab\nabcdef" },
        .{ .add_below, "abc|defg|hij|\nab|\nabcdef" },
        .{ .add_below, "abc|defg|hij|\nab|\nabc|def" },
    });
}

test "view_model typing and deleting at every caret, each one step back" {
    try check("|one |two |three", insertText, .{"X"}, {}, "X|one X|two X|three");
    try check("^aaa| ^bbb|", insertText, .{"z"}, {}, "z| z|");
    try check("one ^two| three", insertText, .{"TWENTY"}, {}, "one TWENTY| three");
    try check("foo bar|", deleteBackward, .{false}, {}, "foo ba|");
    try check("foo ba|", deleteBackward, .{true}, {}, "foo |");
    try check("x\n|y", deleteBackward, .{false}, {}, "x|y");
    try check("a^bc|def", deleteForward, .{false}, {}, "a|def");
    try check("a|def", deleteForward, .{false}, {}, "a|ef");
    // A new line gets the indent as far as the caret had come.
    try check("    code|", insertNewlineIndent, .{}, {}, "    code\n    |");
    try check(" | x", insertNewlineIndent, .{}, {}, " \n | x");
    // A tab goes to the next multiple of the width.
    try check("ab|", insertTabStop, .{ 4, true }, {}, "ab  |");
    try check("ab  |", insertTabStop, .{ 4, true }, {}, "ab      |");
    try check("ab|", insertTabStop, .{ 8, true }, {}, "ab      |");
    try check("ab|", insertTabStop, .{ 8, false }, {}, "ab\t|");
}

test "view_model redo leaves the caret behind what it brought back" {
    const a = testing.allocator;
    var s = try Sheet.init("one ^two| three");
    defer s.deinit();
    try insertText(a, &s.doc, &s.sels, "TWENTY");
    try undo(a, &s.doc, &s.sels);
    try redo(a, &s.doc, &s.sels);
    try s.expect("one TWENTY| three");
}

test "view_model select all, collapse, clamp" {
    var s = try Sheet.init("he|llo");
    defer s.deinit();
    selectAll(&s.doc, &s.sels);
    try s.expect("^hello|");
    collapseToPrimary(&s.sels);
    try s.expect("hello|");
    // What pointed past the end is one caret at the end.
    try s.sels.add(testing.allocator, .{ .anchor = 30, .head = 40 });
    try s.sels.add(testing.allocator, Selection.caret(35));
    s.sels.sels.items[0] = .{ .anchor = 1, .head = 3 };
    clampSelections(&s.doc, &s.sels);
    try s.expect("h^el|lo|");
}

test "view_model selected text joins ranges" {
    var s = try Sheet.init("^one| two ^three|");
    defer s.deinit();
    const text = try selectedText(testing.allocator, &s.doc, &s.sels);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("one\nthree", text);
}

test "view_model word and line ranges" {
    const a = testing.allocator;
    var doc = try docOf("foo bar\nnext");
    defer doc.deinit();
    const w = wordRangeAt(a, &doc, 5);
    try testing.expectEqual(@as(usize, 4), w.start());
    try testing.expectEqual(@as(usize, 7), w.end());
    const l = lineRangeAt(&doc, 5);
    try testing.expectEqual(@as(usize, 0), l.start());
    try testing.expectEqual(@as(usize, 8), l.end()); // newline included
    const l2 = lineRangeAt(&doc, 10);
    try testing.expectEqual(@as(usize, 8), l2.start());
    try testing.expectEqual(@as(usize, 12), l2.end());
}

test "view_model prevPos clamps an offset past the end" {
    // `nextPos` clamps, `prevPos` did not: on a document ending in a
    // newline the last line is empty, so a stale offset stepped back
    // inside a zero-length slice and read before its start.
    const a = testing.allocator;
    var doc = try docOf("a\n");
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 1), prevPos(a, &doc, 5, false));
    try testing.expectEqual(@as(usize, 1), prevPos(a, &doc, 2, false));
    try testing.expectEqual(@as(usize, 1), prevPos(a, &doc, 5, true));
    try testing.expectEqual(@as(usize, 2), nextPos(a, &doc, 5, false));
}

test "view_model undo maps a selection that lies AFTER the undone edit" {
    var s = try Sheet.init("01|23456789");
    defer s.deinit();
    try insertText(testing.allocator, &s.doc, &s.sels, "abcd");
    // The caret goes to the end, then undo: a clamp would leave it at 14.
    s.sels.sels.items[0] = Selection.caret(14);
    const change = try s.doc.undo();
    s.sels.mapThrough(change.edits, .editor);
    clampSelections(&s.doc, &s.sels);
    try s.expect("0123456789|");
}
