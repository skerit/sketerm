//! Editor text-core benchmark — `zig build bench-editor`.
//!
//! Measures load, edit and query cost of `editor/rope.zig` +
//! `editor/document.zig` on large and pathologically shaped documents
//! (one 50MB line, millions of empty lines, dense astral emoji, mixed
//! CRLF, NUL bytes). Also reports the rope's leaf-storage amplification
//! (capacity/used): the number that exposes leaf proliferation, which a
//! wall-clock number alone hides until the machine swaps.
//!
//! The second half is what the editor is used for: 95 Markdown notes of
//! 100 to 480 KB with lines up to 2,400 bytes, wrapped on a large screen,
//! measured from the file's bytes to laid out and coloured lines. It exits
//! with 1 when one of the limits in `Limit` is passed, which are far above
//! what a release build needs and far below what a whole-document parse on
//! every key took.
//!
//! Between the two: one line of 1 MB, minified JSON and plain letters, wrapped
//! and not, with a letter typed in its middle and the frame built again.
//!
//! `--quick` skips the 100MB workloads; `--notes [FILE...]` runs the notes
//! alone, on real files when some are named; `--line` runs the long line alone.

const std = @import("std");
const rope_mod = @import("editor/rope.zig");
const Rope = rope_mod.Rope;
const doc_mod = @import("editor/document.zig");
const Document = doc_mod.Document;
const tr = @import("editor/transaction.zig");

const nowNs = @import("util/clock.zig").nowNs;

fn ms(ns: i128) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

fn row(name: []const u8, ns: i128, note: []const u8) void {
    std.debug.print("  {s:<38} {d:>10.2} ms   {s}\n", .{ name, ms(ns), note });
}

// ---- corpus generators ------------------------------------------------

/// `total` bytes of ASCII text with a newline every `line_len` bytes.
fn genLines(alloc: std.mem.Allocator, total: usize, line_len: usize) ![]u8 {
    const buf = try alloc.alloc(u8, total);
    for (buf, 0..) |*b, i| {
        b.* = if (i % line_len == line_len - 1) '\n' else @intCast('a' + (i % 26));
    }
    return buf;
}

/// One line of `total` bytes with no newline at all.
fn genOneLine(alloc: std.mem.Allocator, total: usize) ![]u8 {
    const buf = try alloc.alloc(u8, total);
    for (buf, 0..) |*b, i| b.* = @intCast('a' + (i % 26));
    return buf;
}

fn genEmptyLines(alloc: std.mem.Allocator, count: usize) ![]u8 {
    const buf = try alloc.alloc(u8, count);
    @memset(buf, '\n');
    return buf;
}

/// Dense astral-plane emoji (4 bytes each), newline every 40 codepoints.
fn genEmoji(alloc: std.mem.Allocator, total: usize) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    var cp: u21 = 0x1F600;
    var n: usize = 0;
    while (list.items.len + 4 <= total) {
        var enc: [4]u8 = undefined;
        const l = std.unicode.utf8Encode(cp, &enc) catch unreachable;
        try list.appendSlice(alloc, enc[0..l]);
        cp += 1;
        if (cp > 0x1F64F) cp = 0x1F600;
        n += 1;
        if (n % 40 == 0) try list.append(alloc, '\n');
    }
    return try list.toOwnedSlice(alloc);
}

/// Alternating CRLF and LF terminated lines.
fn genMixedCrlf(alloc: std.mem.Allocator, total: usize) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    var line: usize = 0;
    while (list.items.len < total) : (line += 1) {
        try list.appendSlice(alloc, "the quick brown fox jumps over the lazy dog");
        if (line % 2 == 0) try list.append(alloc, '\r');
        try list.append(alloc, '\n');
    }
    return try list.toOwnedSlice(alloc);
}

/// Binary-ish: NUL bytes, invalid UTF-8 and the occasional newline.
fn genBinary(alloc: std.mem.Allocator, total: usize) ![]u8 {
    const buf = try alloc.alloc(u8, total);
    var prng = std.Random.DefaultPrng.init(0xb17a12);
    const rand = prng.random();
    for (buf, 0..) |*b, i| {
        b.* = if (i % 997 == 0) '\n' else if (i % 7 == 0) 0 else rand.int(u8);
    }
    return buf;
}

// ---- workloads --------------------------------------------------------

fn shapeNote(buf: *[96]u8, r: *const Rope) []const u8 {
    const s = r.stats();
    return std.fmt.bufPrint(buf, "leaves={d} height={d} amp={d:.2}x", .{
        s.leaves, s.height, s.amplification(),
    }) catch "";
}

/// Load + the operations every document shape should survive.
fn runShape(alloc: std.mem.Allocator, name: []const u8, bytes: []const u8, edit_iters: usize) !void {
    std.debug.print("\n{s}  ({d:.1} MB, {d} lines)\n", .{
        name,
        @as(f64, @floatFromInt(bytes.len)) / (1024.0 * 1024.0),
        std.mem.count(u8, bytes, "\n") + 1,
    });

    var t0 = nowNs();
    var doc = try Document.initFromBytes(alloc, bytes);
    defer doc.deinit();
    var note: [96]u8 = undefined;
    row("load (detect + normalize + build)", nowNs() - t0, shapeNote(&note, &doc.rope));

    // Worst case for a rope: repeated single-byte insert at offset 0.
    t0 = nowNs();
    var i: usize = 0;
    while (i < edit_iters) : (i += 1) {
        var tx = tr.Transaction.init(doc.revision);
        defer tx.deinit(alloc);
        try tx.addInsert(alloc, 0, "x");
        _ = try doc.applyTransaction(&tx);
    }
    row("insert 1 byte at start (x iters)", nowNs() - t0, shapeNote(&note, &doc.rope));

    t0 = nowNs();
    i = 0;
    while (i < edit_iters) : (i += 1) {
        var tx = tr.Transaction.init(doc.revision);
        defer tx.deinit(alloc);
        try tx.addInsert(alloc, doc.rope.len(), "y");
        _ = try doc.applyTransaction(&tx);
    }
    row("insert 1 byte at end (x iters)", nowNs() - t0, shapeNote(&note, &doc.rope));

    // Scattered single-byte deletes: the shape that makes a rope whose
    // leaves never merge grow one leaf per edit.
    var prng = std.Random.DefaultPrng.init(0xdefec7);
    const rand = prng.random();
    t0 = nowNs();
    i = 0;
    while (i < edit_iters) : (i += 1) {
        const pos = rand.intRangeAtMost(usize, 0, doc.rope.len() - 1);
        var tx = tr.Transaction.init(doc.revision);
        defer tx.deinit(alloc);
        try tx.addDelete(alloc, pos, 1);
        _ = try doc.applyTransaction(&tx);
    }
    row("scattered 1-byte deletes (x iters)", nowNs() - t0, shapeNote(&note, &doc.rope));

    // Undo everything the three loops above pushed.
    t0 = nowNs();
    var undone: usize = 0;
    while (doc.canUndo()) : (undone += 1) _ = try doc.undo();
    var unote: [96]u8 = undefined;
    row("undo all", nowNs() - t0, std.fmt.bufPrint(&unote, "{d} entries, {s}", .{
        undone, shapeNote(&note, &doc.rope),
    }) catch "");

    // Queries.
    const nlines = doc.rope.lineCount();
    t0 = nowNs();
    var acc: usize = 0;
    i = 0;
    while (i < 100_000) : (i += 1) {
        acc +%= doc.rope.lineToOffset(rand.intRangeLessThan(usize, 0, nlines));
    }
    row("lineToOffset x100k", nowNs() - t0, "");

    t0 = nowNs();
    i = 0;
    while (i < 100_000) : (i += 1) {
        acc +%= doc.rope.offsetToLineCol(rand.intRangeAtMost(usize, 0, doc.rope.len())).line;
    }
    row("offsetToLineCol x100k", nowNs() - t0, "");
    std.mem.doNotOptimizeAway(acc);

    // Whole-document read-out in the on-disk line-ending style.
    t0 = nowNs();
    const out = try doc.materialize(alloc);
    alloc.free(out);
    row("materialize", nowNs() - t0, "");

    // One big multi-edit transaction (2000 scattered replacements) and
    // its undo — the "replace all" / "format document" shape.
    var tx = tr.Transaction.init(doc.revision);
    defer tx.deinit(alloc);
    const step = @max(doc.rope.len() / 2000, 8);
    var off: usize = 0;
    while (off + 4 < doc.rope.len()) : (off += step) {
        try tx.addReplace(alloc, off, 4, "ZZZZZZ");
    }
    const nedits = tx.edits.items.len;
    t0 = nowNs();
    _ = try doc.applyTransaction(&tx);
    var bnote: [96]u8 = undefined;
    row("multi-edit transaction", nowNs() - t0, std.fmt.bufPrint(&bnote, "{d} edits", .{nedits}) catch "");
    t0 = nowNs();
    _ = try doc.undo();
    row("undo of that transaction", nowNs() - t0, shapeNote(&note, &doc.rope));
}

// ---- notes ------------------------------------------------------------

const Atlas = @import("render/atlas.zig").Atlas;
const atlas_mod = @import("render/atlas.zig");
const FontBook = @import("render/editor_font.zig").FontBook;
const Layout = @import("render/editor_layout.zig").Layout;
const RowIndex = @import("render/editor_viewport.zig").RowIndex;
const Highlighter = @import("editor/syntax.zig").Highlighter;
const c = @import("c.zig").c;

/// A 2560x1440 window full of text.
const ROWS = 60;
const WIDTH_PX: f32 = 2400;

const Limit = struct {
    const open_ms = 40.0;
    const key_ms = 4.0;
    const page_ms = 12.0;
    const extra_kb = 6000;
};

const words = [_][]const u8{
    "the",       "editor", "**bold words**", "a",     "`inline code`", "line",       "[link](https://example.com/x_y)",
    "paragraph", "with",   "*slanted*",      "words", "and",           "<operator>", "snake_case_name",
    "window",    "of",     "text",           "that",  "wraps,",        "never.",
};

/// A note like his: headings, lists, tables, fences and paragraphs of one
/// long line each.
fn genNote(alloc: std.mem.Allocator, total: usize, seed: u64) ![]u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    while (out.items.len < total) {
        switch (rnd.uintLessThan(u8, 10)) {
            0 => try out.appendSlice(alloc, "## A heading of the note\n\n"),
            1 => try out.appendSlice(alloc, "```js\nconst value = call(argument, 12); // why\nreturn value;\n```\n\n"),
            2 => try out.appendSlice(alloc, "| name | value |\n|------|-------|\n| one | `1` |\n| two | **2** |\n\n"),
            3 => try out.appendSlice(alloc, "<handoff>\n# Title\nText below a tag.\n</handoff>\n\n"),
            else => |k| {
                const items: usize = if (k < 7) rnd.uintAtMost(usize, 6) + 1 else 1;
                for (0..items) |_| {
                    if (k < 7) try out.appendSlice(alloc, "- ");
                    const len = if (rnd.uintLessThan(u8, 20) == 0) 2300 else rnd.uintAtMost(usize, 500) + 30;
                    const from = out.items.len;
                    while (out.items.len - from < len) {
                        try out.appendSlice(alloc, words[rnd.uintLessThan(usize, words.len)]);
                        try out.append(alloc, ' ');
                    }
                    try out.append(alloc, '\n');
                }
                try out.append(alloc, '\n');
            },
        }
    }
    return out.toOwnedSlice(alloc);
}

fn readFile(alloc: std.mem.Allocator, path: [*:0]const u8) ![]u8 {
    const f = c.fopen(path, "rb") orelse return error.FileNotFound;
    defer _ = c.fclose(f);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = c.fread(&buf, 1, buf.len, f);
        if (n == 0) return out.toOwnedSlice(alloc);
        try out.appendSlice(alloc, buf[0..n]);
    }
}

/// An open note, as an editor tab holds it.
const Note = struct {
    doc: Document,
    hl: Highlighter,
    layout: Layout,

    fn open(alloc: std.mem.Allocator, book: *FontBook, bytes: []const u8) !*Note {
        const self = try alloc.create(Note);
        self.* = .{
            .doc = try Document.initFromBytes(alloc, bytes),
            .hl = try Highlighter.init(alloc, .markdown),
            .layout = Layout.init(alloc, book),
        };
        self.hl.attach(&self.doc);
        self.layout.hl = &self.hl;
        self.layout.setWrapWidth(WIDTH_PX);
        return self;
    }

    fn close(self: *Note, alloc: std.mem.Allocator) void {
        self.layout.deinit();
        self.hl.deinit();
        self.doc.deinit();
        alloc.destroy(self);
    }

    /// Colours and layout for one screen from `line` on. @return the line
    /// below it.
    fn screen(self: *Note, line: usize) !usize {
        try self.hl.parse(&self.doc);
        self.layout.frame();
        var li = line;
        var rows: usize = 0;
        while (rows < ROWS and li < self.doc.rope.lineCount()) : (li += 1) rows += (try self.layout.line(&self.doc, li)).rows.len;
        return li;
    }

    fn insert(self: *Note, alloc: std.mem.Allocator, at: usize, text: []const u8) !void {
        var tx = tr.Transaction.init(self.doc.revision);
        defer tx.deinit(alloc);
        try tx.addInsert(alloc, at, text);
        if (std.mem.indexOfScalar(u8, text, '\n') != null)
            self.layout.moveLines(self.doc.rope.newlinesBefore(at), 0, std.mem.count(u8, text, "\n"));
        _ = try self.doc.applyTransaction(&tx);
    }
};

fn limit(name: []const u8, got: f64, most: f64) bool {
    if (got <= most) return true;
    std.debug.print("  TOO MUCH: {s} is {d:.2}, the limit is {d:.2}\n", .{ name, got, most });
    return false;
}

fn runNotes(alloc: std.mem.Allocator, texts: []const []const u8) !bool {
    const path = atlas_mod.resolveFamilyPath(alloc, "monospace") orelse {
        std.debug.print("no font found: the notes are left out\n", .{});
        return true;
    };
    defer alloc.free(path);
    const atlas = try Atlas.init(alloc, path.ptr, 16);
    defer atlas.deinit();
    var book = FontBook.init(atlas);

    var total: usize = 0;
    var longest: usize = 0;
    for (texts, 0..) |t, i| {
        total += t.len;
        if (t.len > texts[longest].len) longest = i;
    }
    std.debug.print("\n--- {d} notes, {d:.1} MB, the longest {d} KB ---\n", .{ texts.len, @as(f64, @floatFromInt(total)) / 1048576.0, texts[longest].len / 1024 });

    var ok = true;
    var buf: [96]u8 = undefined;
    // The font's first glyphs are not the notes' to pay for.
    {
        const warm = try Note.open(alloc, &book, texts[0]);
        defer warm.close(alloc);
        _ = try warm.screen(0);
    }
    const m0 = c.mallinfo2().uordblks + c.mallinfo2().hblkhd;
    const open_notes = try alloc.alloc(*Note, texts.len);
    defer alloc.free(open_notes);
    var worst: i128 = 0;
    var t0 = nowNs();
    for (texts, open_notes) |t, *slot| {
        const a = nowNs();
        slot.* = try Note.open(alloc, &book, t);
        _ = try slot.*.screen(0);
        worst = @max(worst, nowNs() - a);
    }
    defer for (open_notes) |n| n.close(alloc);
    row("open all, first screen", nowNs() - t0, std.fmt.bufPrint(&buf, "slowest {d:.2} ms", .{ms(worst)}) catch "");
    ok = limit("opening one, ms", ms(worst), Limit.open_ms) and ok;
    const used = c.mallinfo2().uordblks + c.mallinfo2().hblkhd - m0;
    const extra = @as(f64, @floatFromInt(used -| total)) / 1024.0 / @as(f64, @floatFromInt(texts.len));
    std.debug.print("  memory beyond the text, per note       {d:>10.0} KB\n", .{extra});
    ok = limit("memory per note, KB", extra, Limit.extra_kb) and ok;

    const n = open_notes[longest];
    const mid = n.doc.rope.lineCount() / 2;
    _ = try n.screen(mid);
    const shaped = n.layout.built;
    worst = 0;
    t0 = nowNs();
    for (0..200) |_| {
        const a = nowNs();
        try n.insert(alloc, n.doc.rope.lineToOffset(mid + 3), "x");
        _ = try n.screen(mid);
        worst = @max(worst, nowNs() - a);
    }
    row("a letter in the middle, the screen again", @divTrunc(nowNs() - t0, 200), std.fmt.bufPrint(&buf, "slowest {d:.2} ms, {d} lines shaped for 200", .{ ms(worst), n.layout.built - shaped }) catch "");
    ok = limit("a letter, ms", ms(@divTrunc(nowNs() - t0, 200)), Limit.key_ms) and ok;
    _ = try n.screen(mid);
    t0 = nowNs();
    for (0..100) |i| {
        n.layout.setWrapWidth(1000 + @as(f32, @floatFromInt(i * 13)));
        _ = try n.screen(mid);
    }
    row("another window width", @divTrunc(nowNs() - t0, 100), "");
    t0 = nowNs();
    for (0..200) |_| {
        try n.insert(alloc, n.doc.rope.lineToOffset(mid + 3), "- a line more\n");
        _ = try n.screen(mid);
    }
    row("Enter in the middle, the screen again", @divTrunc(nowNs() - t0, 200), "");
    ok = limit("Enter, ms", ms(@divTrunc(nowNs() - t0, 200)), Limit.key_ms) and ok;

    var pages: usize = 0;
    var li: usize = 0;
    worst = 0;
    t0 = nowNs();
    while (li < n.doc.rope.lineCount()) : (pages += 1) {
        const a = nowNs();
        li = try n.screen(li);
        worst = @max(worst, nowNs() - a);
    }
    row("a page further", @divTrunc(nowNs() - t0, pages), std.fmt.bufPrint(&buf, "slowest {d:.2} ms of {d}", .{ ms(worst), pages }) catch "");
    ok = limit("a page, ms", ms(@divTrunc(nowNs() - t0, pages)), Limit.page_ms) and ok;

    var rows = RowIndex.init(alloc);
    defer rows.deinit();
    t0 = nowNs();
    for (0..20) |_| {
        rows.reset(true, n.doc.rope.lineCount());
        rows.estimate(&n.doc.rope, 200);
    }
    row("rows guessed for the scrollbar", @divTrunc(nowNs() - t0, 20), "");
    return ok;
}

// ---- one long line ----------------------------------------------------

const pass_mod = @import("render/editor_pass.zig");
const EditorPass = pass_mod.EditorPass;
const SelectionSet = @import("editor/selection.zig").SelectionSet;
const Lang = @import("editor/syntax.zig").Lang;

/// What a program writes for another program: `total` bytes without a line break.
fn genJson(alloc: std.mem.Allocator, total: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "{\"items\":[");
    var i: usize = 0;
    var buf: [256]u8 = undefined;
    while (out.items.len < total) : (i += 1) {
        try out.appendSlice(alloc, try std.fmt.bufPrint(&buf, "{s}{{\"id\":{d},\"name\":\"item number {d}\",\"on\":{s},\"tags\":[\"a\",\"b{d}\"],\"at\":{{\"x\":{d}.5,\"y\":null}}}}", .{
            if (i > 0) "," else "", i, i * 7, if (i % 3 == 0) "true" else "false", i % 10, i * 3,
        }));
    }
    try out.appendSlice(alloc, "]}");
    return out.toOwnedSlice(alloc);
}

fn runLine(alloc: std.mem.Allocator, name: []const u8, bytes: []const u8, lang: ?Lang, wrapped: bool) !void {
    const path = atlas_mod.resolveFamilyPath(alloc, "monospace") orelse return;
    defer alloc.free(path);
    const atlas = try Atlas.init(alloc, path.ptr, 16);
    defer atlas.deinit();
    var book = FontBook.init(atlas);
    var doc = try Document.initFromBytes(alloc, bytes);
    defer doc.deinit();
    var hl: ?Highlighter = if (lang) |l| try Highlighter.init(alloc, l) else null;
    defer if (hl) |*h| h.deinit();
    if (hl) |*h| h.attach(&doc);
    var layout = Layout.init(alloc, &book);
    defer layout.deinit();
    if (hl) |*h| layout.hl = h;
    if (wrapped) layout.setWrapWidth(WIDTH_PX);
    var pass = EditorPass.init(alloc);
    defer pass.deinit();
    var rows = RowIndex.init(alloc);
    defer rows.deinit();
    rows.reset(true, doc.rope.lineCount());
    var sels = try SelectionSet.initSingle(alloc, .caret(doc.rope.len() / 2));
    defer sels.deinit(alloc);

    std.debug.print("\n--- one line of {d} KB, {s}, {s} ---\n", .{ bytes.len / 1024, name, if (wrapped) "wrapped" else "not wrapped" });
    var buf: [96]u8 = undefined;
    const Step = struct { parse: i128 = 0, folds: i128 = 0, line: i128 = 0, frame: i128 = 0 };
    const show = struct {
        fn show(l: *Layout, d: *Document, h: ?*Highlighter, p: *EditorPass, r: *RowIndex, s: *SelectionSet, step: *Step) !void {
            var t = nowNs();
            if (h) |x| try x.parse(d);
            step.parse += nowNs() - t;
            t = nowNs();
            // The fold marks of the lines in view, which is all of the file.
            if (h) |x| d.rope.alloc.free(try x.foldRegionsIn(d.rope.alloc, d, 0, d.rope.len()));
            step.folds += nowNs() - t;
            t = nowNs();
            l.frame();
            const ll = try l.line(d, 0);
            const at = Layout.caretPos(ll, s.primary().head);
            step.line += nowNs() - t;
            t = nowNs();
            try p.buildFrame(.{
                .layout = l,
                .doc = d,
                .sels = s,
                .rows = r,
                .theme = l.theme,
                .view = .{
                    .width_px = WIDTH_PX,
                    .height_px = ROWS * l.lineHeight(),
                    .anchor = .{ .row = at.row -| ROWS / 2 },
                    .scroll_x = @max(0, at.x - WIDTH_PX / 2),
                },
            });
            step.frame += nowNs() - t;
        }
    }.show;
    var first: Step = .{};
    var t0 = nowNs();
    try show(&layout, &doc, if (hl) |*h| h else null, &pass, &rows, &sels, &first);
    row("the first frame", nowNs() - t0, std.fmt.bufPrint(&buf, "parse {d:.1}, layout {d:.1}, frame {d:.1}, {d} quads", .{ ms(first.parse), ms(first.line), ms(first.frame), pass.instances.items.len }) catch "");
    var worst: i128 = 0;
    var steps: Step = .{};
    const keys = 20;
    t0 = nowNs();
    for (0..keys) |_| {
        const a = nowNs();
        const at = sels.primary().head;
        var tx = tr.Transaction.init(doc.revision);
        defer tx.deinit(alloc);
        try tx.addInsert(alloc, at, "x");
        _ = try doc.applyTransaction(&tx);
        sels.sels.items[0] = .caret(at + 1);
        try show(&layout, &doc, if (hl) |*h| h else null, &pass, &rows, &sels, &steps);
        worst = @max(worst, nowNs() - a);
    }
    row("a letter in the middle, the frame again", @divTrunc(nowNs() - t0, keys), std.fmt.bufPrint(&buf, "slowest {d:.1}; parse {d:.2}, folds {d:.2}, layout {d:.2}, frame {d:.2}", .{ ms(worst), ms(steps.parse) / keys, ms(steps.folds) / keys, ms(steps.line) / keys, ms(steps.frame) / keys }) catch "");
    steps = .{};
    t0 = nowNs();
    for (0..keys) |_| {
        sels.sels.items[0] = .caret(sels.primary().head + 1);
        try show(&layout, &doc, if (hl) |*h| h else null, &pass, &rows, &sels, &steps);
    }
    row("a step to the right", @divTrunc(nowNs() - t0, keys), "");
    std.debug.print("  memory of the layout                   {d:>10.1} MB\n", .{@as(f64, @floatFromInt(layout.cached_bytes)) / 1048576.0});
}

fn runLines(alloc: std.mem.Allocator) !void {
    const json = try genJson(alloc, 1024 * 1024);
    defer alloc.free(json);
    const letters = try genOneLine(alloc, 1024 * 1024);
    defer alloc.free(letters);
    for ([_]bool{ false, true }) |wrapped| {
        try runLine(alloc, "minified JSON", json, .json, wrapped);
        try runLine(alloc, "letters", letters, null, wrapped);
    }
}

pub fn main(init: std.process.Init.Minimal) !void {
    const alloc = std.heap.c_allocator;
    var quick = false;
    var notes_only = false;
    var line_only = false;
    var texts: std.ArrayList([]const u8) = .empty;
    for (init.args.vector[1..]) |raw| {
        const arg = std.mem.span(raw);
        if (std.mem.eql(u8, arg, "--quick")) quick = true else if (std.mem.eql(u8, arg, "--notes")) notes_only = true else if (std.mem.eql(u8, arg, "--line")) line_only = true else try texts.append(alloc, try readFile(alloc, raw));
    }
    if (!notes_only) try runLines(alloc);
    if (line_only) return;
    if (texts.items.len == 0) {
        // 95 notes, a few very long and most around 200 KB.
        for (0..95) |i| try texts.append(alloc, try genNote(alloc, 100 * 1024 + (94 - i) * (94 - i) * 380 / 9, i));
    }
    if (!try runNotes(alloc, texts.items)) std.process.exit(1);
    if (notes_only) return;

    std.debug.print("=== sketerm editor core benchmark ===\n", .{});
    std.debug.print("MAX_LEAF={d} bytes\n", .{rope_mod.MAX_LEAF});

    {
        const b = try genLines(alloc, 10 * 1024 * 1024, 72);
        defer alloc.free(b);
        try runShape(alloc, "10MB source-like text", b, 20_000);
    }
    if (!quick) {
        const b = try genLines(alloc, 100 * 1024 * 1024, 72);
        defer alloc.free(b);
        try runShape(alloc, "100MB source-like text", b, 20_000);
    }
    {
        const b = try genOneLine(alloc, 50 * 1024 * 1024);
        defer alloc.free(b);
        try runShape(alloc, "50MB single line (no newline)", b, 20_000);
    }
    {
        const b = try genEmptyLines(alloc, 5_000_000);
        defer alloc.free(b);
        try runShape(alloc, "5M empty lines", b, 20_000);
    }
    {
        const b = try genEmoji(alloc, 10 * 1024 * 1024);
        defer alloc.free(b);
        try runShape(alloc, "10MB dense astral emoji", b, 20_000);
    }
    {
        const b = try genMixedCrlf(alloc, 10 * 1024 * 1024);
        defer alloc.free(b);
        try runShape(alloc, "10MB mixed CRLF/LF", b, 20_000);
    }
    {
        const b = try genBinary(alloc, 10 * 1024 * 1024);
        defer alloc.free(b);
        try runShape(alloc, "10MB binary with NUL bytes", b, 20_000);
    }
    std.debug.print("\ndone\n", .{});
}
