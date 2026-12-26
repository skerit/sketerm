//! Large-document regression tests for the editor text core.
//!
//! Two kinds of assertion live here:
//!
//!   * SHAPE — the rope's leaf storage must stay proportional to the
//!     document size. Leaf capacity is MAX_LEAF regardless of fill, so
//!     a rope that never re-merges leaves grows one leaf per edit and
//!     ends up holding kilobytes per stored byte. That is invisible in
//!     a wall-clock number until the machine swaps, so it is asserted
//!     directly (`Rope.stats().amplification()`).
//!
//!   * TIME — the same edits on a small and on a big document must cost
//!     about the same (`util/growth.zig`), which fails when an operation
//!     turns from O(log n) into O(n) per edit. `zig build bench-editor`
//!     prints the real numbers, on 10MB/100MB and the pathological shapes.

const std = @import("std");
const testing = std.testing;
const rope_mod = @import("rope.zig");
const Rope = rope_mod.Rope;
const doc_mod = @import("document.zig");
const Document = doc_mod.Document;
const tr = @import("transaction.zig");
const uni = @import("unicode.zig");

const growth = @import("../util/growth.zig");

fn genLines(alloc: std.mem.Allocator, total: usize, line_len: usize) ![]u8 {
    const buf = try alloc.alloc(u8, total);
    for (buf, 0..) |*b, i| b.* = @intCast('a' + (i % 26));
    var end = line_len - 1;
    while (end < total) : (end += line_len) buf[end] = '\n';
    return buf;
}

const MB = 1024 * 1024;

/// Each of `works` costs about the same on 32 KB and on 2 MB of lines of
/// `line_len` bytes.
fn expectFlat(line_len: usize, comptime works: []const *const fn (*Document) anyerror!void) !void {
    var docs: [2]Document = undefined;
    for (&docs, [_]usize{ MB / 32, 2 * MB }) |*doc, size| {
        const src = try genLines(testing.allocator, size, line_len);
        defer testing.allocator.free(src);
        doc.* = try Document.initFromBytes(testing.allocator, src);
    }
    defer for (&docs) |*doc| doc.deinit();
    inline for (works) |work| try growth.expect(work.*, &docs[0], &docs[1], 4);
    for (&docs) |*doc| doc.rope.checkInvariants();
}

fn insertFifty(doc: *Document, comptime where: enum { start, middle, end }) !void {
    for (0..50) |_| {
        var tx = tr.Transaction.init(doc.revision);
        defer tx.deinit(testing.allocator);
        const len = doc.rope.len();
        try tx.addInsert(testing.allocator, switch (where) {
            .start => 0,
            .middle => len / 2,
            .end => len,
        }, "x");
        _ = try doc.applyTransaction(&tx);
        try testing.expectEqual(len + 1, doc.rope.len());
    }
}

test "stress: scattered edits do not amplify leaf storage" {
    const alloc = testing.allocator;
    const src = try genLines(alloc, MB / 4, 72);
    defer alloc.free(src);
    var r = try Rope.initFromBytes(alloc, src);
    defer r.deinit();
    try testing.expect(r.stats().amplification() < 1.1);

    var prng = std.Random.DefaultPrng.init(0x1eaf);
    const rand = prng.random();
    var expect_len = r.len();
    var i: usize = 0;
    while (i < 2_500) : (i += 1) {
        const pos = rand.intRangeAtMost(usize, 0, r.len() - 1);
        if (i % 3 == 0) {
            try r.insert(pos, "q");
            expect_len += 1;
        } else {
            try r.delete(pos, pos + 1);
            expect_len -= 1;
        }
    }
    try testing.expectEqual(expect_len, r.len());
    r.checkInvariants();

    const st = r.stats();
    // Before leaf compaction this run ended around 5x; a rope that
    // re-merges seams stays essentially packed.
    if (st.amplification() > 1.5) {
        std.debug.print("leaf amplification {d:.2}x ({d} leaves for {d} bytes)\n", .{
            st.amplification(), st.leaves, st.used,
        });
        return error.LeafProliferation;
    }
}

test "stress: a key, and an edit all over, cost the same in a big document" {
    const Key = struct {
        fn first(doc: *Document) !void {
            try insertFifty(doc, .start);
        }
        fn mid(doc: *Document) !void {
            try insertFifty(doc, .middle);
        }
        fn last(doc: *Document) !void {
            try insertFifty(doc, .end);
        }
    };
    try expectFlat(72, &.{ Key.first, Key.last, replaceAllOver });
    // In the middle of one enormous line: no memmove of the whole line.
    try expectFlat(std.math.maxInt(usize), &.{Key.mid});
}

/// One transaction of a hundred edits all over the document, and its undo.
fn replaceAllOver(doc: *Document) !void {
    var tx = tr.Transaction.init(doc.revision);
    defer tx.deinit(testing.allocator);
    const step = doc.rope.len() / 100;
    for (0..100) |i| try tx.addReplace(testing.allocator, i * step, 8, "REPLACEMENT");
    _ = try doc.applyTransaction(&tx);
    _ = try doc.undo();
}

test "stress: a transaction all over the document and its undo round-trip exactly" {
    const src = try genLines(testing.allocator, MB / 4, 72);
    defer testing.allocator.free(src);
    var doc = try Document.initFromBytes(testing.allocator, src);
    defer doc.deinit();
    try replaceAllOver(&doc);
    const back = try doc.textAlloc(testing.allocator);
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, src, back);
}

test "stress: many empty lines" {
    const Lines = struct {
        fn load(src: []const u8) !void {
            var doc = try Document.initFromBytes(testing.allocator, src);
            defer doc.deinit();
            try testing.expectEqual(src.len + 1, doc.rope.lineCount());
        }
        fn find(doc: *const Document) !void {
            var prng = std.Random.DefaultPrng.init(0x5e5e);
            for (0..2_000) |_| {
                const line = prng.random().uintLessThan(usize, doc.rope.lineCount());
                try testing.expectEqual(line, doc.rope.lineToOffset(line));
            }
        }
    };
    const src = try genLines(testing.allocator, 400_000, 1);
    defer testing.allocator.free(src);
    // Twenty times the lines may load in about twenty times the time.
    try growth.expect(Lines.load, @as([]const u8, src[0..20_000]), src, 60);

    var small = try Document.initFromBytes(testing.allocator, src[0..20_000]);
    defer small.deinit();
    var big = try Document.initFromBytes(testing.allocator, src);
    defer big.deinit();
    try growth.expect(Lines.find, @as(*const Document, &small), &big, 5);

    const lc = big.rope.offsetToLineCol(399_999);
    try testing.expectEqual(@as(usize, 399_999), lc.line);
    try testing.expectEqual(@as(usize, 0), lc.col);
}

test "stress: dense astral emoji document walks by graphemes" {
    const alloc = testing.allocator;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(alloc);
    for (0..20_000) |_| try list.appendSlice(alloc, "\u{1F600}");

    var doc = try Document.initFromBytes(alloc, list.items);
    defer doc.deinit();
    const text = try doc.textAlloc(alloc);
    defer alloc.free(text);
    try testing.expectEqualSlices(u8, list.items, text);

    // Ten times the text takes ten times as long.
    try growth.expect(struct {
        fn walk(emoji: []const u8) !void {
            var i: usize = 0;
            while (i < emoji.len) : (i += 4) try testing.expectEqual(i + 4, uni.nextGrapheme(emoji, i));
        }
    }.walk, @as([]const u8, text[0 .. text.len / 10]), text, 25);
}

test "stress: a large CRLF document round-trips through materialize" {
    const alloc = testing.allocator;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(alloc);
    var n: usize = 0;
    while (n < 4_000) : (n += 1) {
        try list.appendSlice(alloc, "the quick brown fox jumps over the lazy dog\r\n");
    }
    var doc = try Document.initFromBytes(alloc, list.items);
    defer doc.deinit();
    try testing.expectEqual(doc_mod.LineEnding.crlf, doc.line_ending);
    try testing.expectEqual(list.items.len - 4_000, doc.rope.len());

    const out = try doc.materialize(alloc);
    defer alloc.free(out);
    try testing.expectEqualSlices(u8, list.items, out);
}

test "stress: binary content with NUL bytes survives edits and materialize" {
    const alloc = testing.allocator;
    const src = try alloc.alloc(u8, MB / 4);
    defer alloc.free(src);
    var prng = std.Random.DefaultPrng.init(0xb1a5);
    const rand = prng.random();
    for (src, 0..) |*b, i| {
        b.* = if (i % 997 == 0) '\n' else if (i % 7 == 0) 0 else rand.int(u8);
    }

    var doc = try Document.initFromBytes(alloc, src);
    defer doc.deinit();
    try testing.expectEqual(doc_mod.LineEnding.lf, doc.line_ending);

    var tx = tr.Transaction.init(doc.revision);
    defer tx.deinit(alloc);
    try tx.addReplace(alloc, 100, 10, "\x00\x00\x00");
    _ = try doc.applyTransaction(&tx);
    _ = try doc.undo();

    const out = try doc.materialize(alloc);
    defer alloc.free(out);
    try testing.expectEqualSlices(u8, src, out);
}
