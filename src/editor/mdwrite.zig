//! Writing Markdown: Enter in a list or a quotation, moving an item one
//! level in or out, and marking words bold or slanted.
//!
//! Every function is one transaction, so one undo step, and answers
//! false when it is not about the place the caret is at: the caller then
//! does what the key does in any text. `md` must be in sync with `doc`.
//!
//! The numbers below an item that comes or goes follow only as far as
//! they counted on from it: a list numbered `1. 1. 1.` or `5. 7.` was
//! meant that way.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Document = @import("document.zig").Document;
const tr = @import("transaction.zig");
const sel_mod = @import("selection.zig");
const Selection = sel_mod.Selection;
const SelectionSet = sel_mod.SelectionSet;
const markdown = @import("markdown.zig");
const Blocks = markdown.Blocks;
const Kind = @import("kind.zig").Kind;
const commands = @import("commands.zig");
const vm = @import("view_model.zig");
const unicode = @import("unicode.zig");

/// How far a list is followed up or down.
const MAX_LINES = 5000;

// ======================================================================
// Items
// ======================================================================

/// What a line starts with: the `>` of quotations, blanks, one list
/// marker and a task box.
const Item = struct {
    line: usize = 0,
    /// Of the line, in the document.
    start: usize = 0,
    text: []const u8,
    quotes: usize = 0,
    /// Bytes of the line: after the quotation marks, the marker, after it.
    body: usize = 0,
    at: usize = 0,
    marker: usize = 0,
    /// Where the words begin, after a task box.
    content: usize = 0,
    /// Columns after the quotation marks: the marker, and what follows it.
    col: usize = 0,
    content_col: usize = 0,
    number: ?usize = null,
    box: bool = false,

    fn read(t: []const u8) Item {
        var it = Item{ .text = t };
        while (true) {
            var j = it.body;
            while (j < t.len and t[j] == ' ' and j - it.body < 4) j += 1;
            if (j - it.body > 3 or j >= t.len or t[j] != '>') break;
            it.body = j + 1;
            if (it.body < t.len and t[it.body] == ' ') it.body += 1;
            it.quotes += 1;
        }
        it.at = skipBlanks(t, it.body);
        it.col = columns(t[it.body..it.at], 0);
        it.content = it.at;
        it.content_col = it.col;

        const rest = t[it.at..];
        var n: usize = 0;
        if (rest.len > 0 and std.mem.indexOfScalar(u8, "-*+", rest[0]) != null) {
            n = 1;
        } else {
            while (n < rest.len and n < 9 and std.ascii.isDigit(rest[n])) n += 1;
            if (n == 0 or n >= rest.len or (rest[n] != '.' and rest[n] != ')')) return it;
            it.number = std.fmt.parseInt(usize, rest[0..n], 10) catch return it;
            n += 1;
        }
        if (n >= rest.len or !isBlank(rest[n])) {
            it.number = null;
            return it;
        }
        it.marker = n;
        const words = skipBlanks(t, it.at + n);
        const gap = columns(t[it.at + n .. words], it.col + n);
        it.content_col = it.col + n + if (words == t.len or gap > 4) 1 else gap;
        it.content = words;
        const w = t[words..];
        if (w.len >= 3 and w[0] == '[' and w[2] == ']' and std.mem.indexOfScalar(u8, " xX", w[1]) != null and (w.len == 3 or isBlank(w[3]))) {
            it.box = true;
            it.content = skipBlanks(t, words + 3);
        }
        return it;
    }

    fn empty(self: Item) bool {
        return self.content >= self.text.len;
    }

    /// The character that ends a number, or the bullet.
    fn sign(self: Item) u8 {
        return self.text[self.at + self.marker - 1];
    }

    /// `it` is at the same level, going down from here.
    fn sameLevel(self: Item, it: Item) bool {
        return it.marker > 0 and it.col >= self.col and it.col < self.content_col;
    }
};

fn isBlank(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\r';
}

fn skipBlanks(t: []const u8, from: usize) usize {
    var i = from;
    while (i < t.len and isBlank(t[i])) i += 1;
    return i;
}

/// How many columns the blanks `t` take from column `col` on.
fn columns(t: []const u8, col: usize) usize {
    var c = col;
    for (t) |b| c += if (b == '\t') 4 - c % 4 else 1;
    return c - col;
}

/// One key at work: what it reads and the changes it makes.
const Job = struct {
    /// Lines and new texts.
    a: Allocator,
    alloc: Allocator,
    doc: *Document,
    md: *const Blocks,
    tx: tr.Transaction,

    fn item(self: *Job, line: usize) !Item {
        const rope = &self.doc.rope;
        const start = rope.lineToOffset(line);
        const end = if (line + 1 < rope.lineCount()) rope.lineToOffset(line + 1) - 1 else rope.len();
        var it = Item.read(try rope.sliceAlloc(self.a, start, end));
        it.line = line;
        it.start = start;
        return it;
    }

    fn class(self: *const Job, line: usize) markdown.Class {
        return self.md.lines.items[line].class;
    }

    /// Words, not code, a table or markup, where a dash is no marker.
    fn isWords(self: *const Job, line: usize) bool {
        return switch (self.class(line).tag) {
            .text, .heading, .blank => true,
            else => false,
        };
    }

    /// The next item beside `of`; null when the list ends before one.
    fn below(self: *Job, of: Item) !?Item {
        const end = @min(self.doc.rope.lineCount(), of.line + MAX_LINES);
        for (of.line + 1..end) |l| {
            const it = try self.item(l);
            if (it.at >= it.text.len and it.quotes == 0 and of.quotes == 0) continue;
            if (it.quotes != of.quotes) return null;
            if (it.at >= it.text.len or it.col >= of.content_col) continue;
            if (self.isWords(l) and of.sameLevel(it)) return it;
            const cl = self.class(l);
            // Code in an item may stand too far to the left, and so may
            // the further lines of its paragraph.
            if (it.marker == 0 and (cl.cont or cl.tag == .code or cl.tag == .fence_close)) continue;
            return null;
        }
        return null;
    }

    /// The item before `of` at its level, or with `parent` the one it is in.
    fn above(self: *Job, of: Item, parent: bool) !?Item {
        var l = of.line;
        const stop = of.line -| MAX_LINES;
        while (l > stop) {
            l -= 1;
            const it = try self.item(l);
            if (it.at >= it.text.len and it.quotes == 0 and of.quotes == 0) continue;
            if (it.quotes != of.quotes) return null;
            if (it.at >= it.text.len) continue;
            const cl = self.class(l);
            if (!self.isWords(l)) {
                if (cl.tag == .code or it.col > 0) continue;
                return null;
            }
            if (it.marker > 0 and it.col <= of.col) {
                if (of.col >= it.content_col) return if (parent) it else null;
                if (!parent) return it;
                continue;
            }
            if (it.marker > 0 or cl.cont) continue;
            // A paragraph as far left as `of` ends the items beside it.
            if (it.col == 0 or (!parent and it.col <= of.col)) return null;
        }
        return null;
    }

    fn replace(self: *Job, at: usize, gone: usize, text: []const u8) !void {
        try self.tx.addReplace(self.alloc, at, gone, text);
    }

    fn spaces(self: *Job, n: usize) ![]u8 {
        const out = try self.a.alloc(u8, n);
        @memset(out, ' ');
        return out;
    }

    /// Move the lines that belong to `of` by `by` columns.
    fn moveInner(self: *Job, of: Item, by: isize) !void {
        if (by == 0) return;
        const end = @min(self.doc.rope.lineCount(), of.line + MAX_LINES);
        for (of.line + 1..end) |l| {
            const it = try self.item(l);
            if (it.at >= it.text.len) continue;
            if (it.quotes != of.quotes) return;
            if (it.col < of.content_col) {
                const cl = self.class(l);
                if (it.marker == 0 and (cl.cont or cl.tag == .code or cl.tag == .fence_close)) continue;
                return;
            }
            const at = it.start + it.body;
            if (by > 0) {
                try self.replace(at, 0, try self.spaces(@intCast(by)));
            } else {
                var n: usize = 0;
                while (n < -by and it.text[it.body + n] == ' ') n += 1;
                if (n > 0) try self.replace(at, n, "");
            }
        }
    }

    /// Add `by` to the numbers of the items below `of`, as long as they
    /// count on from `expect`.
    fn renumber(self: *Job, of: Item, expect: usize, by: isize) !void {
        var cur = of;
        var want = expect;
        while (try self.below(cur)) |it| : (want += 1) {
            if (it.number == null or it.number.? != want or it.sign() != of.sign()) return;
            const old = std.fmt.count("{d}", .{want});
            const new = try std.fmt.allocPrint(self.a, "{d}", .{@as(usize, @intCast(@as(isize, @intCast(want)) + by))});
            // `007.` keeps its width no more than it did before.
            try self.replace(it.start + it.at, it.marker - 1, new);
            if (new.len > old) try self.moveInner(it, @intCast(new.len - old));
            cur = it;
        }
    }

    fn apply(self: *Job, sels: *SelectionSet) !void {
        _ = try self.doc.applyTransactionSel(&self.tx, vm.snapshotOf(sels));
    }
};

fn caretAt(sels: *SelectionSet, at: usize) void {
    sels.sels.items[0] = Selection.caret(at);
    sels.normalize();
}

pub const Enter = enum {
    /// Go on with the next item.
    item,
    /// A further line in the same one.
    line,
};

/// Enter at the end of, or in, an item or a quotation. On an item with
/// nothing in it the list ends there, or goes on one level up.
pub fn newline(alloc: Allocator, doc: *Document, sels: *SelectionSet, md: *const Blocks, how: Enter) !bool {
    const set = sels.sels.items;
    if (set.len == 0) return false;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var job = Job{ .a = a, .alloc = alloc, .doc = doc, .md = md, .tx = tr.Transaction.init(doc.revision) };
    defer job.tx.deinit(alloc);

    const items = try a.alloc(Item, set.len);
    for (set, items) |s, *it| {
        it.* = try job.item(doc.rope.newlinesBefore(s.start()));
        if (it.marker == 0 and it.quotes == 0) return false;
        if (!job.isWords(it.line) or s.start() < it.start + it.content) return false;
        if (it.empty() and how == .item and set.len > 1) return false;
    }
    const first = items[0];
    if (how == .item and set.len == 1 and set[0].isCaret() and first.empty()) return leave(&job, sels, first);

    var prev_end: usize = 0;
    var number: ?usize = first.number;
    if (set.len == 1 and how == .item) if (first.number) |n| {
        const next = try job.below(first);
        const same = if (try job.above(first, false)) |b| b.number == n else if (next) |b| b.number == n else false;
        if (!same) number = n + 1;
    };
    for (set, items) |s, it| {
        const t = it.text;
        const start = @max(s.start(), prev_end);
        var end = @max(s.end(), start);
        // No blanks at the start of the new line, unless they are all there is.
        const tail = doc.rope.lineToOffset(doc.rope.newlinesBefore(end));
        const last = if (s.isCaret()) it else try job.item(doc.rope.newlinesBefore(end));
        const skip = skipBlanks(last.text, end - tail);
        if (skip < last.text.len) end = tail + skip;
        prev_end = end;

        var text: std.ArrayList(u8) = .empty;
        try text.append(a, '\n');
        try text.appendSlice(a, t[0..it.at]);
        if (how == .line) {
            try text.appendSlice(a, try job.spaces(it.content_col - it.col));
        } else if (it.marker > 0) {
            if (it.number) |own| {
                const n = if (set.len == 1) number.? else own + 1;
                try text.print(a, "{d}{c}", .{ n, it.sign() });
            } else try text.append(a, it.sign());
            try text.appendSlice(a, try job.spaces(it.content_col - it.col - it.marker));
            if (it.box) try text.appendSlice(a, "[ ] ");
        }
        try job.replace(start, end - start, text.items);
    }
    if (number) |n| if (first.number) |own| {
        // Lines that go with the selection cannot be numbered as well.
        const one = doc.rope.newlinesBefore(set[0].end()) == first.line;
        if (n == own + 1 and set.len == 1 and how == .item and one) try job.renumber(first, n, 1);
    };
    const edits = set.len;
    try job.apply(sels);
    var shift: isize = 0;
    for (sels.sels.items[0..edits], job.tx.edits.items[0..edits]) |*s, e| {
        s.* = Selection.caret(@intCast(@as(isize, @intCast(e.offset + e.inserted.len)) + shift));
        shift += @as(isize, @intCast(e.inserted.len)) - @as(isize, @intCast(e.deleted_len));
    }
    sels.normalize();
    return true;
}

/// Enter on an item without words.
fn leave(job: *Job, sels: *SelectionSet, it: Item) !bool {
    if (it.marker == 0) {
        // Out of the innermost quotation.
        const at = std.mem.lastIndexOfScalar(u8, it.text[0..it.body], '>').?;
        try job.replace(it.start + at, it.text.len - at, "");
        try job.apply(sels);
        caretAt(sels, it.start + at);
        return true;
    }
    if (try job.above(it, true)) |parent| return shiftOut(job, sels, it, parent);
    try job.replace(it.start + it.body, it.text.len - it.body, "");
    if (it.number) |n| try job.renumber(it, n + 1, -1);
    try job.apply(sels);
    caretAt(sels, it.start + it.body);
    return true;
}

/// Tab and Shift+Tab: put the item the caret is in below the one before
/// it, or beside the one it is in. Its own lines go along. Tab before a
/// line without a marker takes it into the item above, where `width`, the
/// document's own level, does not reach that far.
pub fn nest(alloc: Allocator, doc: *Document, sels: *SelectionSet, md: *const Blocks, deeper: bool, width: usize) !bool {
    if (sels.count() != 1 or !sels.primary().isCaret()) return false;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var job = Job{ .a = arena.allocator(), .alloc = alloc, .doc = doc, .md = md, .tx = tr.Transaction.init(doc.revision) };
    defer job.tx.deinit(alloc);

    const caret = sels.primary().head;
    const it = try job.item(doc.rope.newlinesBefore(caret));
    if (!job.isWords(it.line)) return false;
    if (it.marker == 0) {
        if (!deeper or it.quotes > 0 or caret > it.start + it.at) return false;
        const over = try job.above(it, false) orelse return false;
        const n = over.content_col - it.col;
        if (n <= width - it.col % width) return false;
        try job.replace(caret, 0, try job.spaces(n));
        try job.apply(sels);
        caretAt(sels, caret + n);
        return true;
    }
    if (std.mem.indexOfScalar(u8, it.text[it.body..it.at], '\t') != null) return false;
    if (!deeper) return shiftOut(&job, sels, it, try job.above(it, true) orelse return false);
    // Further on a Tab is a tab.
    if (caret > it.start + it.content) return false;

    const over = try job.above(it, false) orelse {
        try placeAt(&job, sels, it, it.col + 2, it.text[it.at .. it.at + it.marker]);
        return true;
    };
    var mark: []const u8 = it.text[it.at .. it.at + it.marker];
    if (it.number != null) mark = try std.fmt.allocPrint(job.a, "1{c}", .{it.sign()});
    // Beside what is in there already.
    var inner = it;
    inner.col = over.content_col;
    if (try job.above(inner, false)) |last| if (last.line > over.line) {
        mark = try nextMark(&job, last);
    };
    try placeLater(&job, it, over.content_col, mark);
    if (it.number) |n| try job.renumber(it, n + 1, -1);
    try finish(&job, sels, it, over.content_col, mark);
    return true;
}

/// How many columns a level is at the first of the selected lines: to
/// stand in the item above it (below `1. ` that is three), or, with
/// `deeper` false, beside the item it is in. Null where no list says.
pub fn level(alloc: Allocator, doc: *Document, sels: *const SelectionSet, md: *const Blocks, deeper: bool) !?usize {
    if (sels.sels.items.len == 0) return null;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var job = Job{ .a = arena.allocator(), .alloc = alloc, .doc = doc, .md = md, .tx = tr.Transaction.init(doc.revision) };
    defer job.tx.deinit(alloc);
    const it = try job.item(doc.rope.newlinesBefore(sels.sels.items[0].start()));
    if (it.quotes > 0 or !job.isWords(it.line)) return null;
    const other = try job.above(it, !deeper) orelse return null;
    return if (deeper) other.content_col - it.col else it.col - other.col;
}

/// The marker of an item after `it`.
fn nextMark(job: *Job, it: Item) ![]const u8 {
    if (it.number) |n| return std.fmt.allocPrint(job.a, "{d}{c}", .{ n + 1, it.sign() });
    return it.text[it.at .. it.at + it.marker];
}

fn shiftOut(job: *Job, sels: *SelectionSet, it: Item, parent: Item) !bool {
    const mark = try nextMark(job, parent);
    try placeLater(job, it, parent.col, mark);
    // The items that followed it are inside it from now on.
    if (it.number) |n| try job.renumber(it, n + 1, -@as(isize, @intCast(n)));
    if (parent.number) |n| {
        // `below` looks from the parent on and must not count what moved.
        var from = parent;
        from.line = it.line;
        try job.renumber(from, n + 1, 1);
    }
    try finish(job, sels, it, parent.col, mark);
    return true;
}

fn placeAt(job: *Job, sels: *SelectionSet, it: Item, col: usize, mark: []const u8) !void {
    try placeLater(job, it, col, mark);
    try finish(job, sels, it, col, mark);
}

/// Give `it` another column and marker, and its lines the matching place.
fn placeLater(job: *Job, it: Item, col: usize, mark: []const u8) !void {
    const lead = try std.mem.concat(job.a, u8, &.{ try job.spaces(col), mark });
    try job.replace(it.start + it.body, it.at + it.marker - it.body, lead);
    try job.moveInner(it, @as(isize, @intCast(col + mark.len)) - @as(isize, @intCast(it.col + it.marker)));
}

fn finish(job: *Job, sels: *SelectionSet, it: Item, col: usize, mark: []const u8) !void {
    const caret = sels.primary().head - it.start;
    const old = it.at + it.marker;
    try job.apply(sels);
    caretAt(sels, it.start + it.body + col + mark.len + (caret -| old));
}

// ======================================================================
// Bold and slanted
// ======================================================================

/// Mark the selected words as `kind` (`.strong` or `.emphasis`), or take
/// the marks away when all of them have it. Without a selection it is
/// about the word at the caret; where there is none a pair of marks is
/// put around the caret, and at the end of marked words the caret steps
/// out of them.
pub fn toggleMark(alloc: Allocator, doc: *Document, sels: *SelectionSet, md: *Blocks, kind: Kind) !bool {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const n = markdown.markLen(kind);
    const marks: []const u8 = "**"[0..n];
    var job = Job{ .a = a, .alloc = alloc, .doc = doc, .md = md, .tx = tr.Transaction.init(doc.revision) };
    defer job.tx.deinit(alloc);

    if (sels.count() == 1 and sels.primary().isCaret()) {
        const at = sels.primary().head;
        if (try md.markedAround(&doc.rope, at, at, kind)) |m| if (m.to == at) {
            caretAt(sels, at + n);
            return true;
        };
    }

    const Part = struct { from: usize, to: usize, marked: ?markdown.Marked };
    var parts: std.ArrayList(Part) = .empty;
    var edits: std.ArrayList(tr.Edit) = .empty;
    for (sels.sels.items) |s| {
        if (s.isCaret()) {
            const at = s.head;
            const it = try job.item(doc.rope.newlinesBefore(at));
            if (!job.isWords(it.line) and !isRow(job.class(it.line).tag)) continue;
            const col = at - it.start;
            const left = runBefore(it.text, col);
            const right = runAfter(it.text, col);
            const w = wordAt(it.text, col);
            if (w[0] == w[1]) {
                // Between marks with nothing in them they go again.
                const inside = if (n == 2) left >= 2 and right >= 2 else left % 2 == 1 and right % 2 == 1;
                if (inside) {
                    try edits.append(a, .{ .offset = at - n, .deleted_len = 2 * n, .inserted = "" });
                } else {
                    // Two edits, so that the caret ends up between them.
                    for (0..2) |_| try edits.append(a, .{ .offset = at, .deleted_len = 0, .inserted = marks });
                }
                continue;
            }
            const from = it.start + w[0];
            const to = it.start + w[1];
            const last = if (parts.items.len > 0) parts.items[parts.items.len - 1].to else 0;
            if (parts.items.len > 0 and from < last) continue;
            // The caret of a marked passage stands for all of it.
            const m = try md.markedAround(&doc.rope, from, to, kind);
            try parts.append(a, if (m) |x| .{ .from = x.from, .to = x.to, .marked = x } else .{ .from = from, .to = to, .marked = null });
            continue;
        }
        // A selection is taken paragraph by paragraph: marks do not reach
        // over an empty line or into the next item.
        var l = doc.rope.newlinesBefore(s.start());
        const end_line = doc.rope.newlinesBefore(s.end());
        while (l <= end_line) {
            var it = try job.item(l);
            const head = it;
            var stop = it.start + it.text.len;
            l += 1;
            if (!job.isWords(head.line)) continue;
            while (l <= end_line and job.class(l).cont and job.class(l).tag == .text) : (l += 1) {
                it = try job.item(l);
                stop = it.start + it.text.len;
            }
            var from = @max(s.start(), head.start + wordsFrom(head));
            var to = @min(s.end(), stop);
            if (from >= to) continue;
            const text = try doc.rope.sliceAlloc(a, from, to);
            from += (std.mem.indexOfNone(u8, text, " \t\r\n") orelse continue);
            to -= text.len - std.mem.trimEnd(u8, text, " \t\r\n").len;
            // The marks may have been selected with the words.
            var m = try md.markedAround(&doc.rope, from, to, kind);
            if (m == null and to - from > 2 * n) {
                m = try md.markedAround(&doc.rope, from + n, to - n, kind);
                if (m) |x| {
                    if (x.from != from + n or x.to != to - n) m = null else {
                        from = x.from;
                        to = x.to;
                    }
                }
            }
            try parts.append(a, .{ .from = from, .to = to, .marked = m });
        }
    }

    const all = for (parts.items) |p| {
        if (p.marked == null) break false;
    } else true;
    for (parts.items) |p| {
        if (all) {
            const m = p.marked.?;
            const before = std.mem.trimEnd(u8, try doc.rope.sliceAlloc(a, m.from, p.from), " \t\n");
            const after = try doc.rope.sliceAlloc(a, p.to, m.to);
            const gap = std.mem.indexOfNone(u8, after, " \t\n");
            // What is marked besides the selection stays so.
            try edits.append(a, if (before.len > 0)
                .{ .offset = m.from + before.len, .deleted_len = 0, .inserted = marks }
            else
                .{ .offset = m.from - n, .deleted_len = n, .inserted = "" });
            try edits.append(a, if (gap) |g|
                .{ .offset = p.to + g, .deleted_len = 0, .inserted = marks }
            else
                .{ .offset = m.to, .deleted_len = n, .inserted = "" });
        } else if (p.marked == null) {
            try edits.append(a, .{ .offset = p.from, .deleted_len = 0, .inserted = marks });
            var inside: std.ArrayList(markdown.Marked) = .empty;
            try md.markedWithin(a, &doc.rope, p.from, p.to, kind, &inside);
            for (inside.items) |m| {
                try edits.append(a, .{ .offset = m.from - n, .deleted_len = n, .inserted = "" });
                try edits.append(a, .{ .offset = m.to, .deleted_len = n, .inserted = "" });
            }
            try edits.append(a, .{ .offset = p.to, .deleted_len = 0, .inserted = marks });
        }
    }
    if (edits.items.len == 0) return false;
    std.mem.sort(tr.Edit, edits.items, {}, struct {
        fn lt(_: void, x: tr.Edit, y: tr.Edit) bool {
            return x.offset < y.offset;
        }
    }.lt);
    try job.tx.edits.appendSlice(alloc, edits.items);
    try job.apply(sels);
    for (sels.sels.items) |*s| {
        if (s.isCaret()) {
            s.* = Selection.caret(tr.mapOffset(edits.items, s.head, .editor));
            continue;
        }
        // The marks stay outside of what is selected.
        const from = tr.mapOffset(edits.items, s.start(), .editor);
        const to = @max(from, tr.mapOffset(edits.items, s.end(), .other));
        s.* = if (s.anchor > s.head) .{ .anchor = to, .head = from } else .{ .anchor = from, .head = to };
    }
    sels.normalize();
    return true;
}

fn isRow(tag: markdown.Tag) bool {
    return tag == .table_head or tag == .table_row;
}

/// Where the words of a line begin, after a heading's `#` as well.
fn wordsFrom(it: Item) usize {
    var i = it.content;
    const start = i;
    while (i < it.text.len and it.text[i] == '#') i += 1;
    return if (i > start and i - start <= 6 and i < it.text.len and isBlank(it.text[i])) skipBlanks(it.text, i) else start;
}

fn runBefore(t: []const u8, at: usize) usize {
    var n: usize = 0;
    while (n < at and t[at - 1 - n] == '*') n += 1;
    return n;
}

fn runAfter(t: []const u8, at: usize) usize {
    var n: usize = 0;
    while (at + n < t.len and t[at + n] == '*') n += 1;
    return n;
}

/// The word that byte `at` is in, at the start or at the end of.
fn wordAt(t: []const u8, at: usize) [2]usize {
    var from = at;
    while (from > 0) {
        var p = from - 1;
        while (p > 0 and (t[p] & 0xC0) == 0x80) p -= 1;
        if (!isWord(t, p)) break;
        from = p;
    }
    var to = at;
    while (to < t.len and isWord(t, to)) to += unicode.decodeAt(t, to).len;
    return .{ from, to };
}

/// `_` marks words here, so it is not part of one at its edge; inside a
/// name it is, and splitting `a_name` there is worse than either.
fn isWord(t: []const u8, at: usize) bool {
    if (t[at] == '\'' or t[at] == '-') return at > 0 and at + 1 < t.len and isWord(t, at - 1) and std.ascii.isAlphanumeric(t[at + 1]);
    return unicode.wordClassOf(unicode.decodeAt(t, at).cp) == .word;
}

// ======================================================================
// Tests
// ======================================================================

const testing = std.testing;

/// `|` in `before` and `after` is the caret; two of them are a selection.
const Desk = struct {
    doc: Document,
    sels: SelectionSet,
    md: Blocks,

    fn init(marked: []const u8) !Desk {
        const a = testing.allocator;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(a);
        var at: [2]usize = undefined;
        var n: usize = 0;
        for (marked) |b| {
            if (b == '|') {
                at[n] = text.items.len;
                n += 1;
            } else try text.append(a, b);
        }
        var d = Desk{
            .doc = try Document.initFromBytes(a, text.items),
            .sels = try SelectionSet.initSingle(a, .{ .anchor = at[0], .head = at[n - 1] }),
            .md = Blocks.init(a),
        };
        try d.md.sync(&d.doc.rope);
        return d;
    }

    fn deinit(self: *Desk) void {
        self.md.deinit();
        self.sels.deinit(testing.allocator);
        self.doc.deinit();
    }

    fn expect(self: *Desk, want: []const u8) !void {
        const a = testing.allocator;
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(a);
        const text = try self.doc.textAlloc(a);
        defer a.free(text);
        try got.appendSlice(a, text);
        const s = self.sels.primary();
        try got.insert(a, s.end(), '|');
        if (!s.isCaret()) try got.insert(a, s.start(), '|');
        try testing.expectEqualStrings(want, got.items);
    }

    fn undo(self: *Desk) !void {
        try vm.undo(testing.allocator, &self.doc, &self.sels);
    }
};

const Key = enum { enter, shift_enter, tab, shift_tab, tab_lines, shift_tab_lines, bold, slanted };

/// @return false when the key is not for that place.
fn press(d: *Desk, key: Key) !bool {
    const a = testing.allocator;
    switch (key) {
        .enter, .shift_enter => return newline(a, &d.doc, &d.sels, &d.md, if (key == .enter) .item else .line),
        .tab, .shift_tab => return nest(a, &d.doc, &d.sels, &d.md, key == .tab, 2),
        // What the view does with any other Tab, here on whole lines.
        .tab_lines => try commands.indentLines(a, &d.doc, &d.sels, @max(2, try level(a, &d.doc, &d.sels, &d.md, true) orelse 0), true),
        .shift_tab_lines => try commands.dedentLines(a, &d.doc, &d.sels, try level(a, &d.doc, &d.sels, &d.md, false) orelse 2),
        .bold, .slanted => return toggleMark(a, &d.doc, &d.sels, &d.md, if (key == .bold) .strong else .emphasis),
    }
    return true;
}

/// `after` null: the key is not for this place, and nothing changed.
fn expectKey(key: Key, before: []const u8, after: ?[]const u8) !void {
    errdefer std.debug.print("{s} on:\n{s}\n", .{ @tagName(key), before });
    var d = try Desk.init(before);
    defer d.deinit();
    try testing.expectEqual(after != null, try press(&d, key));
    try d.expect(after orelse before);
    if (d.doc.revision > 0) {
        try d.undo();
        try d.expect(before);
    }
}

test "mdwrite: Enter goes on with a list" {
    try expectKey(.enter, "- one|", "- one\n- |");
    try expectKey(.enter, "* one| two", "* one\n* |two");
    try expectKey(.enter, "  + a|\nx", "  + a\n  + |\nx");
    try expectKey(.enter, "- [x] done|", "- [x] done\n- [ ] |");
    try expectKey(.enter, "-   wide|", "-   wide\n-   |");
    try expectKey(.enter, "> said|", "> said\n> |");
    try expectKey(.enter, "> 1. said|", "> 1. said\n> 2. |");
    try expectKey(.enter, "- |one", "- \n- |one");
    try expectKey(.enter, "- o|ne|", "- o\n- |");
    try expectKey(.enter, "- o|ne\n- tw|o", "- o\n- |o");
}

test "mdwrite: Enter counts on" {
    try expectKey(.enter, "1. a|", "1. a\n2. |");
    try expectKey(.enter, "3) a|", "3) a\n4) |");
    try expectKey(.enter, "1. a|\n2. b\n3. c\n\n4. d", "1. a\n2. |\n3. b\n4. c\n\n5. d");
    try expectKey(.enter, "1. a|\n   - in\n\n   more\n2. b", "1. a\n2. |\n   - in\n\n   more\n3. b");
    // A list that does not count, one that counts otherwise, and the next one.
    try expectKey(.enter, "1. a|\n1. b", "1. a\n1. |\n1. b");
    try expectKey(.enter, "1. a\n1. b|", "1. a\n1. b\n1. |");
    try expectKey(.enter, "1. a|\n2. b\n5. c", "1. a\n2. |\n3. b\n5. c");
    try expectKey(.enter, "1. a|\n\nend\n\n2. x", "1. a\n2. |\n\nend\n\n2. x");
    // A number that grows takes its lines along.
    try expectKey(.enter, "8. a|\n9. b\n   in\n\n10. c", "8. a\n9. |\n10. b\n    in\n\n11. c");
}

test "mdwrite: Enter on an empty item ends the list or goes up" {
    try expectKey(.enter, "- a\n- |", "- a\n|");
    try expectKey(.enter, "- a\n- [ ] |\nx", "- a\n|\nx");
    try expectKey(.enter, "1. a\n2. |\n3. b", "1. a\n|\n2. b");
    try expectKey(.enter, "- a\n  - b\n  - |", "- a\n  - b\n- |");
    try expectKey(.enter, "1. a\n   - |\n2. b", "1. a\n2. |\n3. b");
    try expectKey(.enter, "> a\n> |", "> a\n|");
    try expectKey(.enter, "> > |", "> |");
    try expectKey(.enter, "> - |", "> |");
}

test "mdwrite: Enter elsewhere is any editor's Enter" {
    for ([_][]const u8{ "text|", "|- a", "-| a", "- a\n\n  para|", "```\n- a|\n```", "-|", "**bold**|", "1.5 m|", "---|" }) |t|
        try expectKey(.enter, t, null);
    try expectKey(.shift_enter, "text|", null);
    try expectKey(.shift_enter, "- a|", "- a\n  |");
    try expectKey(.shift_enter, "> 10. a| b", "> 10. a\n>     |b");
}

test "mdwrite: Tab and Shift+Tab move an item" {
    try expectKey(.tab, "- a\n- |", "- a\n  - |");
    try expectKey(.tab, "1. a\n2. |b\n3. c", "1. a\n   1. |b\n2. c");
    try expectKey(.tab, "1. a\n   - x\n2. |b", "1. a\n   - x\n   - |b");
    try expectKey(.tab, "- a\n|- b\n  in\n- c", "- a\n  -| b\n    in\n- c");
    try expectKey(.tab, "x\n\n- |a", "x\n\n  - |a");
    try expectKey(.tab, "- a\n- b|", null);
    try expectKey(.tab, "text|", null);
    try expectKey(.shift_tab, "- a\n  - b|\n  - c\n- d", "- a\n- b|\n  - c\n- d");
    try expectKey(.shift_tab, "1. a\n   1. b|\n   2. c\n2. d", "1. a\n2. b|\n   1. c\n3. d");
    try expectKey(.shift_tab, "1. a\n   - b|\n\n     in\n2. d", "1. a\n2. b|\n\n   in\n3. d");
    try expectKey(.shift_tab, "- a|", null);
}

test "mdwrite: a level of two columns reaches into a numbered item" {
    // Lines without a marker: below a bullet the width does it.
    try expectKey(.tab, "1. a\n\n|", "1. a\n\n   |");
    try expectKey(.tab, "1. a\n\n |b", "1. a\n\n   |b");
    try expectKey(.tab, "10. a\n\n|b", "10. a\n\n    |b");
    for ([_][]const u8{ "- a\n\n|", "text\n|", "1. a\n\nb|", "1. a\n\n   |", "1. a\n\nend\n\n|", "```\n1. a\n|\n```" }) |t|
        try expectKey(.tab, t, null);
    // Selected lines, in and out again.
    try expectKey(.tab_lines, "1. a\n|2. b\n3. c|", "1. a\n   |2. b\n   3. c|");
    try expectKey(.shift_tab_lines, "1. a\n   |2. b\n   3. c|", "1. a\n|2. b\n3. c|");
    try expectKey(.tab_lines, "- a\n|- b\n- c|", "- a\n  |- b\n  - c|");
    try expectKey(.shift_tab_lines, "- a\n  |- b\n    - c|", "- a\n|- b\n  - c|");
    try expectKey(.shift_tab_lines, "- a\n    |- b\n    - c|", "- a\n|- b\n- c|");
    try expectKey(.shift_tab_lines, "1. a\n\n   b|", "1. a\n\nb|");
    // The first item has nothing to go into.
    try expectKey(.tab_lines, "|1. a\n2. b|", "  |1. a\n  2. b|");
    try expectKey(.tab_lines, "|a\nb|", "  |a\n  b|");
}

test "mdwrite: bold and slanted, on and off" {
    try expectKey(.bold, "a |word| b", "a **|word|** b");
    try expectKey(.bold, "a **|word|** b", "a |word| b");
    try expectKey(.bold, "a |**word**| b", "a |word| b");
    try expectKey(.slanted, "a |word| b", "a *|word|* b");
    try expectKey(.slanted, "a _|word|_ b", "a |word| b");
    try expectKey(.slanted, "**|word|**", "***|word|***");
    try expectKey(.bold, "***|word|***", "*|word|*");
    // Blanks at the edges stay out of the marks.
    try expectKey(.bold, "a| word |b", "a| **word** |b");
    try expectKey(.bold, "a| **word** |b", "a| word |b");
    // The word at the caret, all of a marked passage, and out of it.
    try expectKey(.bold, "a wo|rd b", "a **wo|rd** b");
    try expectKey(.bold, "a word| b", "a **word**| b");
    try expectKey(.bold, "a **one t|wo** b", "a one t|wo b");
    try expectKey(.bold, "a **one two|** b", "a **one two**| b");
    try expectKey(.bold, "de caf\u{e9}'s| x", "de **caf\u{e9}'s**| x");
    // Nothing there: a pair to type in, which goes again.
    try expectKey(.bold, "a | b", "a **|** b");
    try expectKey(.bold, "a **|** b", "a | b");
    try expectKey(.slanted, "|", "*|*");
    // A part of what is marked.
    try expectKey(.bold, "**one |two| three**", "**one** |two| **three**");
    try expectKey(.bold, "**|one| two**", "|one| **two**");
    // What was marked inside.
    try expectKey(.bold, "|a **b** c|", "**|a b c|**");
    // Item by item, paragraph by paragraph, never the marker.
    try expectKey(.bold, "|- a\n- b\n\n# c\nd\ne|", "|- **a**\n- **b**\n\n# **c**\n**d\ne|**");
    try expectKey(.bold, "|- **a**\n- **b**|", "|- a\n- b|");
    try expectKey(.bold, "|- **a**\n- b|", "|- **a**\n- **b|**");
    try expectKey(.bold, "```\nco|de\n```", null);
}

test "mdwrite: any key on any text leaves a text that undo gives back" {
    const words = [_][]const u8{ "- ", "1. ", "2. ", "9. ", "10. ", "  ", "   ", "> ", "a", "b c", "\n", "\n", "\n\n", "**", "*", "_", "[ ] ", "```\n", "# ", "\t", "\u{e9}", "| x |" };
    var prng = std.Random.DefaultPrng.init(11);
    const rnd = prng.random();
    const a = testing.allocator;
    for (0..3000) |_| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(a);
        for (0..rnd.uintLessThan(usize, 24)) |_| try text.appendSlice(a, words[rnd.uintLessThan(usize, words.len)]);
        var d = Desk{ .doc = try Document.initFromBytes(a, text.items), .sels = SelectionSet.init(), .md = Blocks.init(a) };
        defer d.deinit();
        try d.md.sync(&d.doc.rope);
        var ends = [2]usize{ rnd.uintAtMost(usize, text.items.len), rnd.uintAtMost(usize, text.items.len) };
        for (&ends) |*e| while (e.* < text.items.len and (text.items[e.*] & 0xC0) == 0x80) {
            e.* -= 1;
        };
        if (rnd.boolean()) ends[1] = ends[0];
        try d.sels.sels.append(a, .{ .anchor = ends[0], .head = ends[1] });
        errdefer std.debug.print("on {d}..{d} of:\n{s}\n", .{ ends[0], ends[1], text.items });
        _ = try press(&d, rnd.enumValue(Key));
        for (d.sels.sels.items) |s| try testing.expect(s.end() <= d.doc.rope.len());
        if (d.doc.revision > 0) try d.undo();
        const got = try d.doc.textAlloc(a);
        defer a.free(got);
        try testing.expectEqualStrings(text.items, got);
    }
}
