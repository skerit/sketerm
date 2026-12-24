//! Proportional line layout over the editor document core.
//!
//! Turns a Document line into positioned glyph quads + a cluster map
//! (the hit-testing currency): bidi level runs first (fribidi), then
//! font itemization (editor_font.FontBook), HarfBuzz shaping per run,
//! tab stops, optional greedy soft wrap at cluster boundaries, and a
//! per-line cache invalidated by document revision + atlas page
//! generations.
//!
//! Simplifications (deliberate, documented):
//! - Caret affinity is trailing-edge only: a byte offset maps to the
//!   visual LEFT edge of its cluster; no split-caret at bidi
//!   boundaries.
//! - Tabs inside RTL bidi runs advance in visual order like LTR tabs.
//! - Soft wrap walks clusters in VISUAL order (a bidi line wraps by
//!   visual runs). With `wrap_words` it breaks at the last UAX #14
//!   opportunity on the row (editor/linebreak.zig) and falls back to
//!   the overflowing cluster only when one unbreakable token exceeds
//!   the width; whitespace clusters hang past the wrap column. For an
//!   RTL run the opportunity is tested at the LOGICAL seam between the
//!   visually adjacent clusters, which is the cluster's byte_end.
//! - Clusters whose start is not a grapheme boundary merge into their
//!   visually-previous cluster so a caret can never land inside a
//!   grapheme.
//!
//! ## Syntax highlighting
//!
//! When a `Highlighter` and a `Theme` are attached, each line asks the
//! highlighter for one `syntax.Kind` byte per line byte. Those kinds do
//! two things: the theme's per-kind bold/italic becomes the
//! `StyleSpan` list handed to itemization (so a bold keyword shapes
//! with the bold FACE, not a synthesized smear), and every
//! `PlacedGlyph` carries its kind so editor_pass can colour it.
//!
//! The per-line cache is therefore CHECKED again whenever the document's
//! revision or the highlighter's `gen` moved, but a line is only laid out
//! again when its own text or kinds came out different: after a key that is
//! one line of the screen, not all of them.
//! A stale highlighter is not an error here — the line lays out with the
//! colours it had, or none, and is checked again when the parse lands.
//!
//! ## Language-server decorations
//!
//! Two more inputs ride alongside the highlighter, both borrowed from
//! the caller and both keyed into the cache by their own generation
//! counter for exactly the reason `hl_gen` exists:
//!
//! * `sem` — semantic token spans. They are applied ON TOP of the
//!   Tree-sitter kinds, per byte, and only where they resolve to a kind
//!   we know: the server knows whether `foo` is a type or a variable,
//!   the grammar does not, but the server also does not bother to
//!   classify punctuation or (usually) comments, and blanking those out
//!   would be a regression. Tree-sitter is the base layer; a semantic
//!   token overrides it.
//!
//! * `hints` — inlay hints. These are the delicate ones. A hint is
//!   DISPLAY ONLY: it advances the pen and emits glyphs, but it appends
//!   NO `Cluster`, so `caretPos` / `byteToX` / `xToByte` keep seeing
//!   exactly the document's byte space. The caret can therefore never
//!   land inside a hint and hit testing can never return a byte that is
//!   not in the rope. Hints DO shift the x of everything after them on
//!   the line, and can therefore change a line's wrapped row count —
//!   which needs no new invalidation contract, because `RowIndex` is
//!   already an estimate refined by `note()` on every line the renderer
//!   lays out.

const std = @import("std");
const atlas_mod = @import("atlas.zig");
const Atlas = atlas_mod.Atlas;
const Glyph = atlas_mod.Glyph;
const font_mod = @import("editor_font.zig");
const FontBook = font_mod.FontBook;
const StyleSpan = font_mod.StyleSpan;
const bidi = @import("../grid/bidi.zig");
const unicode = @import("../editor/unicode.zig");
const linebreak = @import("../editor/linebreak.zig");
const Document = @import("../editor/document.zig").Document;
const syntax = @import("../editor/syntax.zig");
const theme_mod = @import("../editor/theme.zig");

/// One positioned glyph. `x` is the UNWRAPPED visual pen position of
/// the glyph (hb x_offset applied); the renderer adds bearings and
/// subtracts the wrap row's x origin.
pub const PlacedGlyph = struct {
    x: f32,
    /// HarfBuzz y_offset in pixels, positive UP from the baseline.
    y_offset: f32,
    glyph: Glyph,
    /// Byte offset of the glyph's cluster within the line text.
    cluster_byte: u32,
    advance: f32,
    /// Soft-wrap row index (0 when not wrapping).
    row: u32,
    /// Index of its cluster in `LaidLine.clusters`; a hint has that of the
    /// one it is drawn before, which may be one past the last.
    cluster: u32 = 0,
    /// `@intFromEnum(syntax.Kind)` of the glyph's cluster; 0 (`.none`)
    /// when the line is unhighlighted.
    kind: u8 = 0,
    /// This glyph belongs to an inlay hint, not to the document. It has
    /// no cluster and `cluster_byte` is the ANCHOR it was drawn before.
    hint: bool = false,
};

/// One semantic-token span, in absolute document bytes. Sorted by
/// `start` and non-overlapping; `kind` is `@intFromEnum(syntax.Kind)`
/// and is never `.none` (an unmapped token type is dropped by the
/// caller rather than blanking the Tree-sitter kind underneath).
pub const SemSpan = struct {
    start: usize,
    end: usize,
    kind: u8,
};

/// One inlay hint, in absolute document bytes. `text` is borrowed for
/// as long as the Layout points at the set.
pub const InlayHint = struct {
    offset: usize,
    text: []const u8,
};

/// One hit-testing cluster: byte range + unwrapped x range, in VISUAL
/// order (ascending x). byte_start is always a grapheme boundary.
pub const Cluster = struct {
    byte_start: u32,
    byte_end: u32,
    x0: f32,
    x1: f32,
    row: u32,
    /// A row may start here (UAX #14); known only while words wrap.
    may_break: bool = false,
    /// Nothing but blanks, which hang past the wrap column.
    blank: bool = false,
};

/// One soft-wrap visual row: [x0, x1) in unwrapped coordinates.
pub const WrapRow = struct {
    x0: f32,
    x1: f32,
};

pub const LaidLine = struct {
    line_index: usize,
    /// Absolute document byte range (newline excluded).
    byte_start: usize,
    byte_end: usize,
    /// Owned copy of the line's text.
    text: []u8,
    glyphs: []PlacedGlyph,
    clusters: []Cluster,
    rows: []WrapRow,
    /// Widest row, px.
    width: f32,
    /// Itemization stats (smoke assertions).
    n_runs: usize,
    n_notdef: usize,
    revision: u64,
    atlas_gens: [atlas_mod.PAGE_COUNT]u32,
    /// Hash of the kinds and hints baked in; 0 = none.
    look: u64 = 0,
    /// The wrap width `rows` were cut for (`Layout.wrap_gen`).
    wrap_gen: u64 = 0,
    /// The frame that last asked for this line.
    used: u64 = 0,
    /// The highlighter generation this line was last checked against.
    checked_gen: u64 = 0,
    /// Highlighter generation the kinds came from (0 = unhighlighted).
    hl_gen: u64 = 0,
    /// Semantic-token / inlay-hint generations baked into this line
    /// (0 = none applied).
    sem_gen: u64 = 0,
    hints_gen: u64 = 0,

    fn bytes(self: *const LaidLine) usize {
        return @sizeOf(LaidLine) + self.text.len + self.glyphs.len * @sizeOf(PlacedGlyph) +
            self.clusters.len * @sizeOf(Cluster) + self.rows.len * @sizeOf(WrapRow);
    }

    fn free(self: *LaidLine, alloc: std.mem.Allocator) void {
        alloc.free(self.text);
        alloc.free(self.glyphs);
        alloc.free(self.clusters);
        alloc.free(self.rows);
        alloc.destroy(self);
    }
};

pub const Layout = struct {
    alloc: std.mem.Allocator,
    book: *FontBook,
    /// Tab stop width in multiples of the primary space advance.
    tab_cols: u16 = 4,
    /// Soft wrap width in px (null = no wrap).
    wrap_width: ?f32 = null,
    /// Prefer UAX #14 break opportunities (editor/linebreak.zig) over
    /// raw cluster boundaries; a token wider than the wrap width still
    /// falls back to a mid-token cluster break. Changing it needs
    /// `invalidateAll`, same contract as `wrap_width`.
    wrap_words: bool = true,
    /// Syntax highlighter for this document (null = plain text). Owned
    /// by the caller and allowed to lag the document — a stale one is
    /// simply not consulted.
    hl: ?*syntax.Highlighter = null,
    /// Which of the document's views this is, for the colours `hl` keeps.
    seat: usize = 0,
    /// Colour + face source for highlight kinds.
    theme: *const theme_mod.Theme = &theme_mod.dark,
    /// Language-server semantic token spans for the WHOLE document,
    /// sorted by start. Borrowed; the caller clears it (and `sem_gen`)
    /// whenever the answer goes stale.
    sem: []const SemSpan = &.{},
    sem_gen: u64 = 0,
    /// Language-server inlay hints, sorted by offset. Borrowed, same
    /// staleness contract as `sem`.
    hints: []const InlayHint = &.{},
    hints_gen: u64 = 0,
    cache: std.AutoHashMap(usize, *LaidLine),
    /// What the cache holds, and the frames since it was made (`frame`).
    cached_bytes: usize = 0,
    tick: u64 = 0,
    /// Bumped by every change from one wrap width to another.
    wrap_gen: u64 = 0,
    /// Lines shaped so far, and pixels and bytes in them.
    built: usize = 0,
    built_px: f64 = 0,
    built_bytes: usize = 0,
    text_buf: std.ArrayList(u8) = .empty,
    kind_buf: std.ArrayList(u8) = .empty,

    /// Lines nobody looks at are dropped above this.
    const CACHE_BYTES = 4 * 1024 * 1024;

    pub fn init(alloc: std.mem.Allocator, book: *FontBook) Layout {
        return .{
            .alloc = alloc,
            .book = book,
            .cache = std.AutoHashMap(usize, *LaidLine).init(alloc),
        };
    }

    pub fn deinit(self: *Layout) void {
        self.invalidateAll();
        self.cache.deinit();
        self.text_buf.deinit(self.alloc);
        self.kind_buf.deinit(self.alloc);
    }

    /// Drop every cached line — call after changing wrap_width/tab_cols.
    pub fn invalidateAll(self: *Layout) void {
        var it = self.cache.iterator();
        while (it.next()) |e| e.value_ptr.*.free(self.alloc);
        self.cache.clearRetainingCapacity();
        self.cached_bytes = 0;
    }

    /// Wrap at another width. The glyphs stay as they are and only the rows
    /// are cut again, line by line as they are asked for, so that dragging
    /// a window's edge does not shape its text anew.
    pub fn setWrapWidth(self: *Layout, width: ?f32) void {
        if ((width == null) != (self.wrap_width == null)) self.invalidateAll();
        self.wrap_width = width;
        self.wrap_gen += 1;
    }

    /// Call once per frame, before the first `line` of it: lets go of lines
    /// that were not asked for lately once there are many.
    pub fn frame(self: *Layout) void {
        self.tick += 1;
        if (self.cached_bytes <= CACHE_BYTES) return;
        var it = self.cache.iterator();
        while (it.next()) |e| {
            const ll = e.value_ptr.*;
            if (ll.used + 2 >= self.tick) continue;
            self.cached_bytes -= ll.bytes();
            ll.free(self.alloc);
            // The iterator survives removing the entry it stands on.
            self.cache.removeByPtr(e.key_ptr);
        }
    }

    /// An edit replaced the `gone` line breaks after `at` by `come` others:
    /// keep the lines below it under their new numbers. Forgetting to call
    /// this costs time and nothing else, the text is compared anyway.
    pub fn moveLines(self: *Layout, at: usize, gone: usize, come: usize) void {
        if (gone == come or self.cache.count() == 0) return;
        var kept = std.AutoHashMap(usize, *LaidLine).init(self.alloc);
        kept.ensureTotalCapacity(self.cache.count()) catch return self.invalidateAll();
        var it = self.cache.iterator();
        while (it.next()) |e| {
            const idx = e.key_ptr.*;
            const ll = e.value_ptr.*;
            if (idx > at and idx <= at + gone) {
                self.cached_bytes -= ll.bytes();
                ll.free(self.alloc);
            } else kept.putAssumeCapacity(if (idx > at) idx - gone + come else idx, ll);
        }
        self.cache.deinit();
        self.cache = kept;
    }

    /// Mean width of a byte of text, from the lines shaped so far.
    pub fn pxPerByte(self: *const Layout) ?f32 {
        if (self.built_bytes < 400) return null;
        return @floatCast(self.built_px / @as(f64, @floatFromInt(self.built_bytes)));
    }

    pub fn lineHeight(self: *const Layout) f32 {
        return @floatFromInt(self.book.atlas.cell_h);
    }

    pub fn ascent(self: *const Layout) f32 {
        return @floatFromInt(self.book.atlas.ascent);
    }

    fn atlasGens(self: *const Layout) [atlas_mod.PAGE_COUNT]u32 {
        var gens: [atlas_mod.PAGE_COUNT]u32 = undefined;
        for (self.book.atlas.pages, 0..) |p, i| gens[i] = p.generation;
        return gens;
    }

    /// Lay out (or fetch cached) line `idx`. The returned pointer stays
    /// valid until this line is re-laid-out, `frame` or `moveLines` is
    /// called, or the Layout is deinit-ed.
    pub fn line(self: *Layout, doc: *const Document, idx: usize) !*const LaidLine {
        // Top-level pass entry: no shape result is borrowed yet (a
        // LaidLine copies glyphs, it never keeps an atlas slice), so
        // this is the release point for results the previous pass
        // displaced.
        self.book.atlas.releaseRetiredShapes();
        const gens = self.atlasGens();
        const hl_gen = if (self.hl) |hl| hl.gen else 0;
        const sem_gen = if (self.sem.len > 0) self.sem_gen else 0;
        const hints_gen = if (self.hints.len > 0) self.hints_gen else 0;
        const had = self.cache.get(idx);
        if (had) |ll| {
            if (ll.revision == doc.revision and
                ll.checked_gen == hl_gen and
                ll.sem_gen == sem_gen and
                ll.hints_gen == hints_gen and
                std.mem.eql(u32, &ll.atlas_gens, &gens))
                return self.fitted(ll);
        }
        const start = doc.rope.lineToOffset(idx);
        const end = if (idx + 1 < doc.rope.lineCount())
            doc.rope.lineToOffset(idx + 1) - 1
        else
            doc.rope.len();
        const text_buf = &self.text_buf;
        text_buf.clearRetainingCapacity();
        try text_buf.ensureTotalCapacity(self.alloc, end - start);
        var it = doc.rope.iterateRange(start, end);
        while (it.next()) |chunk| text_buf.appendSliceAssumeCapacity(chunk);

        // One highlight kind per line byte. A highlighter that errors
        // (stale, or a window it cannot serve) degrades to plain text
        // rather than failing the frame. Semantic tokens then overwrite
        // the bytes they cover — see the module header for why that is
        // the precedence and not the reverse.
        try self.kind_buf.resize(self.alloc, end - start);
        const buf = self.kind_buf.items;
        var used_hl = false;
        if (self.hl) |hl| {
            if (hl.fillKindsFor(self.seat, doc, start, end, buf)) |_| used_hl = true else |_| {}
        }
        if (!used_hl) @memset(buf, 0);
        const any = (sem_gen != 0 and self.overlaySemantic(buf, start, end)) or used_hl;
        const kinds: ?[]const u8 = if (any) buf else null;

        // Hints for this line, rebased to line-relative offsets. The
        // range is inclusive of `end` so a hint sitting at the line's
        // trailing edge (a return-type hint) still shows.
        var line_hints: std.ArrayList(LineHint) = .empty;
        defer line_hints.deinit(self.alloc);
        if (hints_gen != 0) {
            for (self.hints) |h| {
                if (h.offset < start) continue;
                if (h.offset > end) break;
                if (h.text.len == 0) continue;
                try line_hints.append(self.alloc, .{
                    .byte = @intCast(h.offset - start),
                    .text = h.text,
                });
            }
        }

        const look = lookOf(kinds, line_hints.items);
        if (had) |ll| {
            if (ll.look == look and std.mem.eql(u32, &ll.atlas_gens, &gens) and std.mem.eql(u8, ll.text, text_buf.items)) {
                ll.line_index = idx;
                ll.byte_start = start;
                ll.byte_end = end;
                ll.revision = doc.revision;
                ll.checked_gen = hl_gen;
                ll.hl_gen = if (used_hl) hl_gen else 0;
                ll.sem_gen = sem_gen;
                ll.hints_gen = hints_gen;
                return self.fitted(ll);
            }
        }

        const text = try self.alloc.dupe(u8, text_buf.items);
        errdefer self.alloc.free(text);
        const built = try self.buildLine(text, kinds, line_hints.items);
        errdefer {
            self.alloc.free(built.glyphs);
            self.alloc.free(built.clusters);
            self.alloc.free(built.rows);
        }
        const ll = try self.alloc.create(LaidLine);
        errdefer self.alloc.destroy(ll);
        ll.* = .{
            .line_index = idx,
            .byte_start = start,
            .byte_end = end,
            .text = text,
            .glyphs = built.glyphs,
            .clusters = built.clusters,
            .rows = built.rows,
            .width = built.width,
            .n_runs = built.n_runs,
            .n_notdef = built.n_notdef,
            .revision = doc.revision,
            .atlas_gens = gens,
            .look = look,
            .wrap_gen = self.wrap_gen,
            .used = self.tick,
            .checked_gen = hl_gen,
            .hl_gen = if (used_hl) hl_gen else 0,
            .sem_gen = sem_gen,
            .hints_gen = hints_gen,
        };
        try self.cache.put(idx, ll);
        if (had) |old| {
            self.cached_bytes -= old.bytes();
            old.free(self.alloc);
        }
        self.cached_bytes += ll.bytes();
        self.built += 1;
        self.built_bytes += text.len;
        if (ll.clusters.len > 0) self.built_px += ll.clusters[ll.clusters.len - 1].x1;
        return ll;
    }

    /// `ll` as the present wrap width wants it.
    fn fitted(self: *Layout, ll: *LaidLine) !*const LaidLine {
        ll.used = self.tick;
        if (ll.wrap_gen != self.wrap_gen) {
            const cut = try self.wrapRows(ll.clusters, ll.glyphs);
            self.cached_bytes -= ll.rows.len * @sizeOf(WrapRow);
            self.alloc.free(ll.rows);
            ll.rows = cut.rows;
            ll.width = cut.width;
            ll.wrap_gen = self.wrap_gen;
            self.cached_bytes += ll.rows.len * @sizeOf(WrapRow);
        }
        return ll;
    }

    fn lookOf(kinds: ?[]const u8, hints: []const LineHint) u64 {
        const plain = if (kinds) |k| std.mem.allEqual(u8, k, 0) else true;
        if (plain and hints.len == 0) return 0;
        var h = std.hash.Wyhash.init(1);
        if (!plain) h.update(kinds.?);
        for (hints) |hint| {
            h.update(std.mem.asBytes(&hint.byte));
            h.update(hint.text);
        }
        return h.final();
    }

    /// Overwrite `kinds` (line-relative, one byte per document byte)
    /// with the semantic tokens covering `[start, end)`.
    /// @return whether any token applied.
    fn overlaySemantic(self: *Layout, kinds: []u8, start: usize, end: usize) bool {
        // The spans are sorted, so binary-search to the first one that
        // could reach into this line rather than scanning a
        // whole-document list per line.
        var lo: usize = 0;
        var hi: usize = self.sem.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.sem[mid].end <= start) lo = mid + 1 else hi = mid;
        }
        var any = false;
        var i = lo;
        while (i < self.sem.len) : (i += 1) {
            const sp = self.sem[i];
            if (sp.start >= end) break;
            if (sp.kind == 0) continue;
            const s = @max(sp.start, start) - start;
            const e = @min(sp.end, end) - start;
            if (e <= s or s >= kinds.len) continue;
            @memset(kinds[s..@min(e, kinds.len)], sp.kind);
            any = true;
        }
        return any;
    }

    /// A hint rebased onto one line: the byte it is drawn BEFORE, and
    /// the borrowed text.
    const LineHint = struct { byte: u32, text: []const u8 };

    const Built = struct {
        glyphs: []PlacedGlyph,
        clusters: []Cluster,
        rows: []WrapRow,
        width: f32,
        n_runs: usize,
        n_notdef: usize,
    };

    fn buildLine(self: *Layout, text: []const u8, kinds: ?[]const u8, hints: []const LineHint) !Built {
        const alloc = self.alloc;
        var hint_idx: usize = 0;
        var glyphs: std.ArrayList(PlacedGlyph) = .empty;
        errdefer glyphs.deinit(alloc);
        var clusters: std.ArrayList(Cluster) = .empty;
        errdefer clusters.deinit(alloc);

        var n_runs: usize = 0;
        var n_notdef: usize = 0;
        var pen: f32 = 0;

        const space_g = try self.book.atlas.lookupOrLoad(' ', false, false);
        const tab_px: f32 = @max(1.0, space_g.advance * @as(f32, @floatFromInt(self.tab_cols)));

        if (text.len > 0) {
            // Decode to codepoints for fribidi.
            var cps: std.ArrayList(u32) = .empty;
            defer cps.deinit(alloc);
            var cp_off: std.ArrayList(u32) = .empty;
            defer cp_off.deinit(alloc);
            {
                var i: usize = 0;
                while (i < text.len) {
                    const d = unicode.decodeAt(text, i);
                    try cps.append(alloc, d.cp);
                    try cp_off.append(alloc, @intCast(i));
                    i += d.len;
                }
            }
            const levels = try alloc.alloc(u8, cps.items.len);
            defer alloc.free(levels);
            _ = bidi.lineLevels(cps.items, levels, .auto);

            // Maximal same-level codepoint runs -> byte ranges.
            const BidiRun = struct { start: u32, end: u32, level: u8 };
            var bruns: std.ArrayList(BidiRun) = .empty;
            defer bruns.deinit(alloc);
            {
                var rs: usize = 0;
                var i: usize = 1;
                while (i <= cps.items.len) : (i += 1) {
                    if (i == cps.items.len or levels[i] != levels[rs]) {
                        const bend: u32 = if (i == cps.items.len) @intCast(text.len) else cp_off.items[i];
                        try bruns.append(alloc, .{
                            .start = cp_off.items[rs],
                            .end = bend,
                            .level = levels[rs],
                        });
                        rs = i;
                    }
                }
            }
            // Visual order of bidi runs (UAX #9 L2 at run granularity).
            const run_levels = try alloc.alloc(u8, bruns.items.len);
            defer alloc.free(run_levels);
            const run_order = try alloc.alloc(usize, bruns.items.len);
            defer alloc.free(run_order);
            for (bruns.items, 0..) |br, i| {
                run_levels[i] = br.level;
                run_order[i] = i;
            }
            bidi.levelsToVisualOrder(run_levels, run_order);

            for (run_order) |ri| {
                const br = bruns.items[ri];
                const rtl = br.level % 2 == 1;
                // Split the bidi run at tabs.
                var seg_start: usize = br.start;
                var i: usize = br.start;
                while (i <= br.end) : (i += 1) {
                    const at_tab = i < br.end and text[i] == '\t';
                    if (i == br.end or at_tab) {
                        if (i > seg_start) {
                            const stats = try self.emitPiece(
                                text,
                                kinds,
                                @intCast(seg_start),
                                @intCast(i),
                                rtl,
                                &pen,
                                &glyphs,
                                &clusters,
                                hints,
                                &hint_idx,
                            );
                            n_runs += stats.runs;
                            n_notdef += stats.notdef;
                        }
                        if (at_tab) {
                            try self.flushHints(hints, &hint_idx, @intCast(i), &pen, &glyphs, @intCast(clusters.items.len));
                            const stop = (@floor(pen / tab_px) + 1.0) * tab_px;
                            try clusters.append(alloc, .{
                                .byte_start = @intCast(i),
                                .byte_end = 0,
                                .x0 = pen,
                                .x1 = stop,
                                .row = 0,
                            });
                            pen = stop;
                            seg_start = i + 1;
                        }
                    }
                }
            }
        }

        // Hints anchored at (or past) the line's end: everything the
        // cluster walk did not reach.
        try self.flushHints(hints, &hint_idx, std.math.maxInt(u32), &pen, &glyphs, @intCast(clusters.items.len));

        // Merge clusters whose byte_start is inside a grapheme into the
        // visually-previous cluster; build old->new index remap for the
        // glyph row assignment below.
        const remap = try alloc.alloc(u32, clusters.items.len);
        defer alloc.free(remap);
        var merged: std.ArrayList(Cluster) = .empty;
        errdefer merged.deinit(alloc);
        for (clusters.items, 0..) |cl, i| {
            const boundary = unicode.isGraphemeBoundary(text, cl.byte_start);
            if (!boundary and merged.items.len > 0) {
                const prev = &merged.items[merged.items.len - 1];
                prev.byte_start = @min(prev.byte_start, cl.byte_start);
                prev.x1 = @max(prev.x1, cl.x1);
                remap[i] = @intCast(merged.items.len - 1);
            } else {
                remap[i] = @intCast(merged.items.len);
                try merged.append(alloc, cl);
            }
        }
        clusters.deinit(alloc);

        // byte_end per cluster = smallest byte_start strictly greater
        // (RTL clusters land in descending byte order, so "next in the
        // list" is wrong — same trick as the spike, but via a sorted
        // start array so long lines stay O(n log n)).
        {
            const starts = try alloc.alloc(u32, merged.items.len);
            defer alloc.free(starts);
            for (merged.items, 0..) |cl, i| starts[i] = cl.byte_start;
            std.mem.sort(u32, starts, {}, std.sort.asc(u32));
            for (merged.items) |*cl| {
                var lo: usize = 0;
                var hi: usize = starts.len;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    if (starts[mid] <= cl.byte_start) lo = mid + 1 else hi = mid;
                }
                cl.byte_end = if (lo < starts.len) starts[lo] else @intCast(text.len);
            }
        }

        for (merged.items, 0..) |*cl, i| {
            cl.blank = clusterIsWhitespace(text, cl.*);
            cl.may_break = i > 0 and self.wrap_width != null and self.wrap_words and
                breakAllowedBefore(text, merged.items, i);
        }
        // PlacedGlyph.row held the pre-merge cluster index. A HINT glyph
        // carries the index of the cluster it was drawn BEFORE, which for a
        // trailing hint is one past the end, hence the clamp.
        for (glyphs.items) |*g|
            g.cluster = if (remap.len == 0) 0 else remap[@min(g.row, @as(u32, @intCast(remap.len - 1)))];
        const cut = try self.wrapRows(merged.items, glyphs.items);
        errdefer alloc.free(cut.rows);

        return .{
            .glyphs = try glyphs.toOwnedSlice(alloc),
            .clusters = try merged.toOwnedSlice(alloc),
            .rows = cut.rows,
            .width = cut.width,
            .n_runs = n_runs,
            .n_notdef = n_notdef,
        };
    }

    const Cut = struct { rows: []WrapRow, width: f32 };

    /// Soft wrap: greedy walk in visual order, writing each cluster's and
    /// glyph's row. With `wrap_words` on, prefer the last UAX #14 break
    /// opportunity seen on the row and fall back to a cluster boundary only
    /// when a single unbreakable token exceeds the width. Whitespace
    /// clusters never trigger a wrap — trailing spaces hang past the wrap
    /// column. Caller frees the rows.
    fn wrapRows(self: *Layout, clusters: []Cluster, glyphs: []PlacedGlyph) !Cut {
        const alloc = self.alloc;
        var rows: std.ArrayList(WrapRow) = .empty;
        errdefer rows.deinit(alloc);
        // The rows after the first start under the line's own text. Their
        // x0 is that much left of their first cluster, which moves the
        // glyphs, the caret and the hit testing at once.
        const indent = self.wrapIndent(clusters);
        var row_x0: f32 = 0;
        var row_idx: u32 = 0;
        var row_start: usize = 0; // first cluster index of the row
        var last_opp: ?usize = null; // break opportunity within this row
        for (clusters, 0..) |*cl, i| {
            if (self.wrap_width) |ww| {
                if (i > row_start and cl.may_break) last_opp = i;
                while (!cl.blank and cl.x1 - row_x0 > ww and cl.x0 > row_x0) {
                    var brk = i;
                    if (last_opp) |o| {
                        if (o > row_start) brk = o;
                    }
                    if (brk <= row_start) break;
                    try rows.append(alloc, .{ .x0 = row_x0, .x1 = clusters[brk].x0 });
                    row_x0 = clusters[brk].x0 - indent;
                    row_idx += 1;
                    for (clusters[brk..i]) |*moved| moved.row = row_idx;
                    row_start = brk;
                    // Re-derive the opportunity set for the clusters
                    // now on the fresh row (the still-overflowing
                    // token may contain one, e.g. after a hyphen).
                    last_opp = null;
                    for (clusters[brk + 1 .. @max(brk + 1, i + 1)], brk + 1..) |next, j| {
                        if (next.may_break) last_opp = j;
                    }
                }
            }
            cl.row = row_idx;
        }
        try rows.append(alloc, .{ .x0 = row_x0, .x1 = if (clusters.len > 0) clusters[clusters.len - 1].x1 else 0 });
        var width: f32 = 0;
        for (rows.items) |r| width = @max(width, r.x1 - r.x0);
        for (glyphs) |*g| {
            g.row = if (clusters.len == 0) 0 else clusters[g.cluster].row;
            // Hints add pen advance without a cluster, so the row spans
            // computed above can under-report the line's real extent.
            if (g.hint) width = @max(width, g.x + g.advance - rows.items[g.row].x0);
        }
        return .{ .rows = try rows.toOwnedSlice(alloc), .width = width };
    }

    /// How far the rows after the first are moved in: the line's leading
    /// white space, unless that leaves too little room for text (Kate
    /// stops at the same 80 %). None for a line that starts at the right.
    fn wrapIndent(self: *const Layout, clusters: []const Cluster) f32 {
        const ww = self.wrap_width orelse return 0;
        var at: usize = 0;
        for (clusters, 0..) |cl, i| {
            if (cl.byte_start != at) return 0;
            if (!cl.blank) return if (i == 0 or cl.x0 > ww * 0.8) 0 else cl.x0;
            at = cl.byte_end;
        }
        return 0;
    }

    /// True when every byte of the cluster is a space or tab — those
    /// hang past the wrap column instead of forcing a wrap.
    fn clusterIsWhitespace(text: []const u8, cl: Cluster) bool {
        if (cl.byte_start >= cl.byte_end or cl.byte_end > text.len) return false;
        for (text[cl.byte_start..cl.byte_end]) |b| {
            if (b != ' ' and b != '\t') return false;
        }
        return true;
    }

    /// UAX #14 permission to start a row at visual cluster `i`. The
    /// seam between a cluster and its visually-previous one is the
    /// cluster's byte_start in forward (LTR) flow and its byte_end in
    /// reverse (RTL) flow, where the visual-left neighbour is the
    /// logically-NEXT text.
    fn breakAllowedBefore(text: []const u8, clusters: []const Cluster, i: usize) bool {
        const cl = clusters[i];
        const prev = clusters[i - 1];
        const seam: usize = if (prev.byte_start <= cl.byte_start) cl.byte_start else cl.byte_end;
        return linebreak.isBreakOpportunity(text, seam);
    }

    const PieceStats = struct { runs: usize, notdef: usize };

    /// Itemize + shape + place one tab-free slice of a bidi run.
    /// Coalesce the piece's highlight kinds into itemization style
    /// spans (bold/italic runs). Caller frees.
    fn styleSpansFor(
        self: *Layout,
        kinds: []const u8,
    ) ![]StyleSpan {
        var spans: std.ArrayList(StyleSpan) = .empty;
        errdefer spans.deinit(self.alloc);
        var i: usize = 0;
        while (i < kinds.len) {
            const st = self.theme.style(@enumFromInt(kinds[i]));
            var j = i + 1;
            while (j < kinds.len) : (j += 1) {
                const s2 = self.theme.style(@enumFromInt(kinds[j]));
                if (s2.bold != st.bold or s2.italic != st.italic) break;
            }
            try spans.append(self.alloc, .{
                .end = @intCast(j),
                .bold = st.bold,
                .italic = st.italic,
            });
            i = j;
        }
        return spans.toOwnedSlice(self.alloc);
    }

    /// Emit every pending hint anchored at or before `upto`, at the
    /// current pen. Hint glyphs get NO cluster (that is what keeps the
    /// caret and hit testing inside the document's byte space); their
    /// `row` field carries `next_cluster`, the index of the cluster
    /// they precede, which the post-merge remap turns into a real row.
    fn flushHints(
        self: *Layout,
        hints: []const LineHint,
        idx: *usize,
        upto: u32,
        pen: *f32,
        glyphs: *std.ArrayList(PlacedGlyph),
        next_cluster: u32,
    ) !void {
        while (idx.* < hints.len and hints[idx.*].byte <= upto) : (idx.* += 1) {
            const h = hints[idx.*];
            const runs = try self.book.itemize(self.alloc, h.text, &.{}, false);
            defer self.alloc.free(runs);
            for (runs) |run| {
                const shaped = try self.book.shape(run, h.text[run.start..run.end]);
                for (shaped) |sg| {
                    const g = self.book.glyphFor(run.face, sg.glyph_id) catch continue;
                    const adv: f32 = if (g.colored)
                        g.advance
                    else
                        @as(f32, @floatFromInt(sg.x_advance)) / 64.0;
                    try glyphs.append(self.alloc, .{
                        .x = pen.* + @as(f32, @floatFromInt(sg.x_offset)) / 64.0,
                        .y_offset = @as(f32, @floatFromInt(sg.y_offset)) / 64.0,
                        .glyph = g,
                        .cluster_byte = h.byte,
                        .advance = adv,
                        .row = next_cluster,
                        .hint = true,
                    });
                    pen.* += adv;
                }
            }
        }
    }

    fn emitPiece(
        self: *Layout,
        text: []const u8,
        kinds: ?[]const u8,
        piece_start: u32,
        piece_end: u32,
        rtl: bool,
        pen: *f32,
        glyphs: *std.ArrayList(PlacedGlyph),
        clusters: *std.ArrayList(Cluster),
        hints: []const LineHint,
        hint_idx: *usize,
    ) !PieceStats {
        const alloc = self.alloc;
        const piece = text[piece_start..piece_end];
        const spans: []StyleSpan = if (kinds) |k|
            try self.styleSpansFor(k[piece_start..piece_end])
        else
            &.{};
        defer if (spans.len > 0) alloc.free(spans);
        const runs = try self.book.itemize(alloc, piece, spans, rtl);
        defer alloc.free(runs);
        var notdef: usize = 0;

        // RTL bidi runs place their itemized sub-runs right-to-left,
        // i.e. in reverse logical order.
        var k: usize = 0;
        while (k < runs.len) : (k += 1) {
            const run = if (rtl) runs[runs.len - 1 - k] else runs[k];
            const slice = piece[run.start..run.end];
            // Atlas-owned, and held across `flushHints` below, which
            // shapes again and can trip the shape cache's eviction.
            // Evicted results are only retired, never freed, until
            // `line` starts the next pass, so this stays valid for as
            // many hint runs as flushHints shapes.
            const shaped = try self.book.shape(run, slice);
            var i: usize = 0;
            while (i < shaped.len) {
                const cluster = shaped[i].cluster;
                const cluster_byte = piece_start + run.start + cluster;
                // Hints anchored at (or before) this cluster go FIRST,
                // so `x + width` of an inserted hint pushes the code
                // right rather than overlapping it.
                if (!rtl) try self.flushHints(
                    hints,
                    hint_idx,
                    cluster_byte,
                    pen,
                    glyphs,
                    @intCast(clusters.items.len),
                );
                const seg_x0 = pen.*;
                const temp_cluster_idx: u32 = @intCast(clusters.items.len);
                const cluster_kind: u8 = if (kinds) |kk|
                    (if (cluster_byte < kk.len) kk[cluster_byte] else 0)
                else
                    0;
                while (i < shaped.len and shaped[i].cluster == cluster) : (i += 1) {
                    const sg = shaped[i];
                    if (sg.glyph_id == 0) notdef += 1;
                    const g = self.book.glyphFor(run.face, sg.glyph_id) catch continue;
                    // Colour strikes carry an atlas-normalized advance
                    // (the hb advance is in strike units, not cell px).
                    const adv: f32 = if (g.colored)
                        g.advance
                    else
                        @as(f32, @floatFromInt(sg.x_advance)) / 64.0;
                    try glyphs.append(alloc, .{
                        .x = pen.* + @as(f32, @floatFromInt(sg.x_offset)) / 64.0,
                        .y_offset = @as(f32, @floatFromInt(sg.y_offset)) / 64.0,
                        .glyph = g,
                        .cluster_byte = cluster_byte,
                        .advance = adv,
                        .row = temp_cluster_idx,
                        .kind = cluster_kind,
                    });
                    pen.* += adv;
                }
                try clusters.append(alloc, .{
                    .byte_start = cluster_byte,
                    .byte_end = 0,
                    .x0 = seg_x0,
                    .x1 = pen.*,
                    .row = 0,
                });
            }
        }
        return .{ .runs = runs.len, .notdef = notdef };
    }

    // ---- hit testing --------------------------------------------------

    pub const CaretPos = struct { x: f32, row: u32 };

    /// Visual caret position (row-local x) for a byte offset within the
    /// line. Trailing-edge simplification: the caret sits at the visual
    /// LEFT edge of the cluster containing `byte`; byte == text.len maps
    /// to the last row's right edge.
    pub fn caretPos(ll: *const LaidLine, byte: usize) CaretPos {
        if (ll.clusters.len == 0) return .{ .x = 0, .row = 0 };
        if (byte >= ll.text.len) {
            const last = ll.rows[ll.rows.len - 1];
            return .{ .x = last.x1 - last.x0, .row = @intCast(ll.rows.len - 1) };
        }
        for (ll.clusters) |cl| {
            if (byte >= cl.byte_start and byte < cl.byte_end) {
                return .{ .x = cl.x0 - ll.rows[cl.row].x0, .row = cl.row };
            }
        }
        return .{ .x = 0, .row = 0 };
    }

    /// The first place on a row, and the last one that is shown on it.
    pub fn rowSpan(ll: *const LaidLine, row: u32) struct { start: usize, end: usize } {
        var start: ?usize = null;
        var end: usize = 0;
        for (ll.clusters) |cl| {
            if (cl.row != row) continue;
            start = @min(start orelse cl.byte_start, cl.byte_start);
            end = @max(end, cl.byte_start);
        }
        return .{ .start = start orelse 0, .end = if (row + 1 < ll.rows.len) end else ll.text.len };
    }

    /// Midpoint x of the cluster containing `byte` (round-trip anchor
    /// for xToByte). Null when no cluster contains it.
    pub fn byteToX(ll: *const LaidLine, byte: usize) ?CaretPos {
        for (ll.clusters) |cl| {
            if (byte >= cl.byte_start and byte < cl.byte_end) {
                return .{ .x = (cl.x0 + cl.x1) * 0.5 - ll.rows[cl.row].x0, .row = cl.row };
            }
        }
        return null;
    }

    /// Row-local pixel x -> byte offset (always a grapheme boundary —
    /// clusters are grapheme-merged at build time). x past the row's
    /// last cluster maps to that cluster's byte_end on the line's last
    /// row, and before that cluster on a wrapped one: the place after it
    /// is the start of the next row, and is shown there.
    pub fn xToByte(ll: *const LaidLine, row: u32, x: f32) usize {
        if (ll.clusters.len == 0) return 0;
        const r = if (row < ll.rows.len) row else @as(u32, @intCast(ll.rows.len - 1));
        const xa = x + ll.rows[r].x0;
        var best: usize = 0;
        var best_dist: f32 = std.math.floatMax(f32);
        var row_last: ?Cluster = null;
        for (ll.clusters) |cl| {
            if (cl.row != r) continue;
            if (xa >= cl.x0 and xa < cl.x1) return cl.byte_start;
            if (row_last == null or cl.x1 > row_last.?.x1) row_last = cl;
            const mid = (cl.x0 + cl.x1) * 0.5;
            const d = @abs(xa - mid);
            if (d < best_dist) {
                best_dist = d;
                best = cl.byte_start;
            }
        }
        if (row_last) |rl| {
            if (xa >= rl.x1) return if (r + 1 < ll.rows.len) rl.byte_start else rl.byte_end;
        }
        return best;
    }
};

// ======================================================================
// Tests (font-gated — skip on fontless systems; no GL needed: the
// atlas rasterizes + packs without a realized texture)
// ======================================================================

const testing = std.testing;

const TestRig = struct {
    atlas: *Atlas,
    book: FontBook,
    layout: Layout,

    fn open(alloc: std.mem.Allocator) ?*TestRig {
        const path = atlas_mod.resolveFamilyPath(alloc, "DejaVu Sans") orelse
            atlas_mod.resolveFamilyPath(alloc, "Sans") orelse return null;
        defer alloc.free(path);
        const atlas = Atlas.init(alloc, path.ptr, 16) catch return null;
        const rig = alloc.create(TestRig) catch {
            atlas.deinit();
            return null;
        };
        rig.* = .{ .atlas = atlas, .book = FontBook.init(atlas), .layout = undefined };
        rig.layout = Layout.init(alloc, &rig.book);
        return rig;
    }

    fn close(self: *TestRig, alloc: std.mem.Allocator) void {
        self.layout.deinit();
        self.atlas.deinit();
        alloc.destroy(self);
    }
};

test "layout: tab advances to the next tab stop" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);

    var doc = try Document.initFromBytes(a, "a\tb\tc");
    defer doc.deinit();
    const ll = try rig.layout.line(&doc, 0);

    const space_g = try rig.atlas.lookupOrLoad(' ', false, false);
    const tab_px = space_g.advance * 4.0;

    // Find the tab clusters (bytes 1 and 3): each must end exactly on
    // a tab-stop multiple and be non-degenerate.
    var found: usize = 0;
    for (ll.clusters) |cl| {
        if (cl.byte_start == 1 or cl.byte_start == 3) {
            found += 1;
            try testing.expect(cl.x1 > cl.x0);
            const stops = cl.x1 / tab_px;
            try testing.expectApproxEqAbs(@round(stops), stops, 0.01);
        }
    }
    try testing.expectEqual(@as(usize, 2), found);
}

test "layout: ASCII cluster map is monotone in bytes and x" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);

    var doc = try Document.initFromBytes(a, "The quick brown fox");
    defer doc.deinit();
    const ll = try rig.layout.line(&doc, 0);
    try testing.expect(ll.clusters.len > 10);
    var prev_byte: u32 = 0;
    var prev_x: f32 = -1;
    for (ll.clusters, 0..) |cl, i| {
        if (i > 0) {
            try testing.expect(cl.byte_start > prev_byte);
            try testing.expect(cl.x0 >= prev_x);
        }
        try testing.expect(cl.byte_end > cl.byte_start);
        prev_byte = cl.byte_start;
        prev_x = cl.x0;
    }
    // byte -> x -> byte round-trips through every cluster.
    for (ll.clusters) |cl| {
        if (cl.x1 - cl.x0 < 0.01) continue;
        const p = Layout.byteToX(ll, cl.byte_start).?;
        try testing.expectEqual(@as(usize, cl.byte_start), Layout.xToByte(ll, p.row, p.x));
    }
}

test "layout: grapheme merge keeps carets out of combining clusters" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);

    // e + COMBINING ACUTE + x: byte 1 is inside a grapheme.
    var doc = try Document.initFromBytes(a, "e\u{301}x");
    defer doc.deinit();
    const ll = try rig.layout.line(&doc, 0);
    for (ll.clusters) |cl| {
        try testing.expect(unicode.isGraphemeBoundary(ll.text, cl.byte_start));
    }
    // Any x across the line resolves to a grapheme boundary.
    var x: f32 = 0;
    while (x < ll.width + 4.0) : (x += 1.0) {
        const b = Layout.xToByte(ll, 0, x);
        try testing.expect(unicode.isGraphemeBoundary(ll.text, b));
        try testing.expect(b != 1);
    }
}

test "layout: cache invalidates on revision bump" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);

    var doc = try Document.initFromBytes(a, "hello");
    defer doc.deinit();
    const ll1 = try rig.layout.line(&doc, 0);
    const n1 = ll1.clusters.len;
    const w1 = ll1.width;
    // Cached: identical pointer while the revision holds.
    try testing.expectEqual(@intFromPtr(ll1), @intFromPtr(try rig.layout.line(&doc, 0)));

    const tr = @import("../editor/transaction.zig");
    var tx = tr.Transaction.init(doc.revision);
    defer tx.deinit(a);
    try tx.addInsert(a, 5, " world");
    _ = try doc.applyTransaction(&tx);

    const ll2 = try rig.layout.line(&doc, 0);
    try testing.expectEqualStrings("hello world", ll2.text);
    try testing.expect(ll2.clusters.len > n1);
    try testing.expect(ll2.width > w1);
    try testing.expectEqual(doc.revision, ll2.revision);
}

test "layout: wrap segmentation covers the line and fits the width" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);

    var doc = try Document.initFromBytes(a, "abcdefghijklmnopqrstuvwxyz0123456789");
    defer doc.deinit();
    rig.layout.wrap_width = 80;
    const ll = try rig.layout.line(&doc, 0);
    try testing.expect(ll.rows.len >= 2);
    // Rows tile the unwrapped x space and (except single-cluster rows)
    // fit the wrap width.
    var prev_x1: f32 = 0;
    for (ll.rows) |r| {
        try testing.expectApproxEqAbs(prev_x1, r.x0, 0.01);
        prev_x1 = r.x1;
    }
    // Cluster rows are non-decreasing and match their row's x range
    // (whitespace clusters may hang past the width; none exist here).
    var prev_row: u32 = 0;
    for (ll.clusters) |cl| {
        try testing.expect(cl.row >= prev_row);
        try testing.expect(cl.row < ll.rows.len);
        try testing.expect(cl.x1 - ll.rows[cl.row].x0 <= 80.0 + 0.01);
        prev_row = cl.row;
    }
    // Glyph rows agree with cluster rows.
    for (ll.glyphs) |g| {
        try testing.expect(g.row < ll.rows.len);
    }
}

/// First cluster (in visual order) of wrap row `row`, or null.
fn firstClusterOfRow(ll: *const LaidLine, row: u32) ?Cluster {
    for (ll.clusters) |cl| {
        if (cl.row == row) return cl;
    }
    return null;
}

test "layout: wrapped rows start under the line's own text" {
    const alloc = testing.allocator;
    var rig = TestRig.open(alloc) orelse return error.SkipZigTest;
    defer rig.close(alloc);
    var doc = try Document.initFromBytes(alloc, "    - one two three four five six seven\n                    deep\n");
    defer doc.deinit();
    const ll0 = try rig.layout.line(&doc, 0);
    const indent = ll0.clusters[4].x0;
    const total = ll0.width;
    rig.layout.wrap_width = total / 2;
    rig.layout.invalidateAll();
    const ll = try rig.layout.line(&doc, 0);
    try testing.expect(ll.rows.len > 1);
    for (0..ll.rows.len) |row| {
        const span = Layout.rowSpan(ll, @intCast(row));
        const cp = Layout.caretPos(ll, span.start);
        try testing.expectEqual(@as(u32, @intCast(row)), cp.row);
        try testing.expectApproxEqAbs(if (row == 0) 0 else indent, cp.x, 0.01);
        // The end of a row is a place on that row.
        if (row + 1 < ll.rows.len) try testing.expectEqual(@as(u32, @intCast(row)), Layout.caretPos(ll, span.end).row);
        try testing.expectEqual(span.end, Layout.xToByte(ll, @intCast(row), 1e9));
        try testing.expectEqual(span.start, Layout.xToByte(ll, @intCast(row), -1e9));
        try testing.expect(ll.rows[row].x1 - ll.rows[row].x0 <= total / 2 + ll.clusters[0].x1);
    }
    // White space that fills the width moves nothing in.
    rig.layout.wrap_width = (try rig.layout.line(&doc, 1)).clusters[20].x0 * 1.1;
    rig.layout.invalidateAll();
    const deep = try rig.layout.line(&doc, 1);
    if (deep.rows.len > 1) try testing.expectApproxEqAbs(@as(f32, 0), Layout.caretPos(deep, Layout.rowSpan(deep, 1).start).x, 0.01);
}

test "layout: word wrap breaks after spaces, not mid-word" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);

    var probe = try Document.initFromBytes(a, "alpha beta");
    defer probe.deinit();
    const w2 = (try rig.layout.line(&probe, 0)).width;

    var doc = try Document.initFromBytes(a, "alpha beta gamma delta epsilon zeta");
    defer doc.deinit();
    rig.layout.wrap_width = w2 + 1.0; // two words per row
    rig.layout.invalidateAll();
    const ll = try rig.layout.line(&doc, 0);
    try testing.expect(ll.rows.len >= 2);
    // Every continuation row starts right after a space — a permitted
    // break — never inside a word.
    var r: u32 = 1;
    while (r < ll.rows.len) : (r += 1) {
        const first = firstClusterOfRow(ll, r).?;
        try testing.expect(first.byte_start > 0);
        try testing.expectEqual(@as(u8, ' '), ll.text[first.byte_start - 1]);
        try testing.expect(ll.text[first.byte_start] != ' ');
    }
}

test "layout: anywhere-wrap mode restores the cluster-boundary break" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);

    var probe = try Document.initFromBytes(a, "alpha beta");
    defer probe.deinit();
    const w2 = (try rig.layout.line(&probe, 0)).width;

    var doc = try Document.initFromBytes(a, "alpha beta gamma delta epsilon zeta");
    defer doc.deinit();
    rig.layout.wrap_width = w2 + 1.0;
    rig.layout.wrap_words = false;
    rig.layout.invalidateAll();
    const ll = try rig.layout.line(&doc, 0);
    try testing.expect(ll.rows.len >= 2);
    // Anywhere-wrap fills every row to the width: no non-space cluster
    // may overflow, and at least one continuation row starts mid-word.
    var mid_word = false;
    var r: u32 = 1;
    while (r < ll.rows.len) : (r += 1) {
        const first = firstClusterOfRow(ll, r).?;
        if (first.byte_start > 0 and ll.text[first.byte_start - 1] != ' ') mid_word = true;
    }
    try testing.expect(mid_word);
}

test "layout: trailing spaces hang past the wrap column" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);

    var bare = try Document.initFromBytes(a, "abcd");
    defer bare.deinit();
    const w_bare = (try rig.layout.line(&bare, 0)).width;

    rig.layout.wrap_width = w_bare + 2.0;
    rig.layout.invalidateAll();
    var doc = try Document.initFromBytes(a, "abcd        ");
    defer doc.deinit();
    const ll = try rig.layout.line(&doc, 0);
    // The spaces extend far past the wrap width yet force no wrap.
    try testing.expectEqual(@as(usize, 1), ll.rows.len);
    try testing.expect(ll.clusters[ll.clusters.len - 1].x1 > rig.layout.wrap_width.?);

    // A word AFTER those spaces still wraps (spaces hang, text does not).
    rig.layout.invalidateAll();
    var doc2 = try Document.initFromBytes(a, "abcd        xy");
    defer doc2.deinit();
    const ll2 = try rig.layout.line(&doc2, 0);
    try testing.expectEqual(@as(usize, 2), ll2.rows.len);
    const cont = firstClusterOfRow(ll2, 1).?;
    try testing.expectEqual(@as(u32, 12), cont.byte_start); // the 'x'
}

test "layout: a break is taken after a hyphen" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);

    var doc = try Document.initFromBytes(a, "aaaaaa-bbbbbb");
    defer doc.deinit();
    // Wide enough for "aaaaaa-" but not the whole token.
    var probe = try Document.initFromBytes(a, "aaaaaa-b");
    defer probe.deinit();
    const w_probe = (try rig.layout.line(&probe, 0)).width;
    rig.layout.wrap_width = w_probe;
    rig.layout.invalidateAll();
    const ll = try rig.layout.line(&doc, 0);
    try testing.expectEqual(@as(usize, 2), ll.rows.len);
    // The second row starts at the 'b' after the hyphen, not mid-run.
    try testing.expectEqual(@as(u32, 7), firstClusterOfRow(ll, 1).?.byte_start);
}

test "layout: an unbreakable token falls back to a cluster break" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);

    var doc = try Document.initFromBytes(a, "ab supercalifragilisticexpialidocious");
    defer doc.deinit();
    rig.layout.wrap_width = 70;
    const ll = try rig.layout.line(&doc, 0);
    try testing.expect(ll.rows.len >= 3);
    // Row 1 starts at the word (the permitted break)…
    try testing.expectEqual(@as(u32, 3), firstClusterOfRow(ll, 1).?.byte_start);
    // …and later rows are mid-word fallbacks that still fit the width.
    var r: u32 = 2;
    while (r < ll.rows.len) : (r += 1) {
        const first = firstClusterOfRow(ll, r).?;
        try testing.expect(ll.text[first.byte_start - 1] != ' ');
    }
    for (ll.clusters) |cl| {
        try testing.expect(cl.x1 - ll.rows[cl.row].x0 <= 70.0 + 0.01);
    }
}

test "layout: CJK wraps between ideographs and fills the width" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);

    // 12 ideographs, no spaces anywhere.
    var doc = try Document.initFromBytes(a, "\u{65E5}\u{672C}\u{8A9E}\u{306E}\u{6587}\u{7AE0}\u{65E5}\u{672C}\u{8A9E}\u{306E}\u{6587}\u{7AE0}");
    defer doc.deinit();
    const one = try rig.layout.line(&doc, 0);
    const cjk_w = one.clusters[0].x1 - one.clusters[0].x0;
    if (cjk_w <= 0.5) return error.SkipZigTest; // no CJK-capable font
    // Room for 4 characters per row.
    rig.layout.wrap_width = cjk_w * 4.0 + 1.0;
    rig.layout.invalidateAll();
    const ll = try rig.layout.line(&doc, 0);
    // Neither one character per row nor a line that never wraps: the
    // scriptless text still fills each row.
    try testing.expectEqual(@as(usize, 3), ll.rows.len);
    var counts = @as([3]usize, @splat(0));
    for (ll.clusters) |cl| {
        counts[cl.row] += 1;
        try testing.expect(cl.x1 - ll.rows[cl.row].x0 <= rig.layout.wrap_width.? + 0.01);
    }
    try testing.expectEqualSlices(usize, &.{ 4, 4, 4 }, &counts);
}

test "layout: an inlay hint moves the wrap break" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);

    var doc = try Document.initFromBytes(a, "alpha beta gamma delta");
    defer doc.deinit();
    rig.layout.wrap_width = 110;
    const plain = try rig.layout.line(&doc, 0);
    const plain_rows = plain.rows.len;
    // `line` hands out its cache entry, which the hinted relayout below
    // frees: keep what the assertions need before that.
    const plain_clusters = plain.clusters.len;
    const plain_break = if (plain_rows > 1) firstClusterOfRow(plain, 1).?.byte_start else 0;

    // A fat hint before "beta" pushes everything after it right, so
    // the same width must now break earlier (or make more rows).
    const hints = [_]InlayHint{.{ .offset = 6, .text = "wwwwwwwwww" }};
    rig.layout.hints = &hints;
    rig.layout.hints_gen = 9;
    defer {
        rig.layout.hints = &.{};
        rig.layout.hints_gen = 0;
    }
    const hinted = try rig.layout.line(&doc, 0);
    try testing.expect(hinted.rows.len >= plain_rows);
    const hinted_break = firstClusterOfRow(hinted, 1).?.byte_start;
    try testing.expect(hinted.rows.len > plain_rows or hinted_break < plain_break);
    // Break positions remain permitted opportunities (after a space).
    try testing.expectEqual(@as(u8, ' '), hinted.text[hinted_break - 1]);
    // The document byte space is untouched by the hint.
    try testing.expectEqual(plain_clusters, hinted.clusters.len);
}

test "layout: highlighted glyphs carry kinds and re-lay out on parse" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);

    const src = "const x = 42;\n";
    var doc = try Document.initFromBytes(a, src);
    defer doc.deinit();
    var hl = try syntax.Highlighter.init(a, .zig);
    defer hl.deinit();

    // Attached but NOT yet parsed: the line lays out unhighlighted
    // rather than being blocked or mispainted.
    rig.layout.hl = &hl;
    const plain = try rig.layout.line(&doc, 0);
    try testing.expectEqual(@as(u64, 0), plain.hl_gen);
    for (plain.glyphs) |g| try testing.expectEqual(@as(u8, 0), g.kind);

    // The parse lands at the SAME revision — only its generation can say
    // that the cached line has to be looked at again.
    try hl.parse(&doc);
    const lit = try rig.layout.line(&doc, 0);
    try testing.expect(lit.hl_gen != 0);
    try testing.expectEqual(doc.revision, lit.revision);

    var kw: usize = 0;
    var num: usize = 0;
    for (lit.glyphs) |g| {
        const kind: syntax.Kind = @enumFromInt(g.kind);
        if (g.cluster_byte < 5 and kind == .keyword) kw += 1;
        if (g.cluster_byte >= 10 and g.cluster_byte < 12 and kind == .number) num += 1;
    }
    try testing.expect(kw > 0);
    try testing.expect(num > 0);
}

test "layout: theme faces become itemization style spans" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);

    // `const` is bold in the theme, the identifier after it is not, so
    // the piece must split into at least two shaping runs.
    const kinds = @as([5]u8, @splat(@intFromEnum(syntax.Kind.keyword))) ++
        @as([5]u8, @splat(@intFromEnum(syntax.Kind.none)));
    const spans = try rig.layout.styleSpansFor(&kinds);
    defer a.free(spans);
    try testing.expectEqual(@as(usize, 2), spans.len);
    try testing.expectEqual(@as(u32, 5), spans[0].end);
    try testing.expect(spans[0].bold);
    try testing.expectEqual(@as(u32, 10), spans[1].end);
    try testing.expect(!spans[1].bold);
    try testing.expect(!spans[1].italic);

    // Comments are italic in both built-in themes.
    const cm = @as([4]u8, @splat(@intFromEnum(syntax.Kind.comment)));
    const cspans = try rig.layout.styleSpansFor(&cm);
    defer a.free(cspans);
    try testing.expectEqual(@as(usize, 1), cspans.len);
    try testing.expect(cspans[0].italic);
}

test "layout: an inlay hint shifts glyphs but adds no cluster" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);

    var doc = try Document.initFromBytes(a, "let x = 1;");
    defer doc.deinit();
    const plain = try rig.layout.line(&doc, 0);
    const n_clusters = plain.clusters.len;
    const x_after = Layout.caretPos(plain, 8).x;
    const plain_width = plain.width;
    // `line` hands out its cache entry, which the hinted relayout below
    // frees: copy the clusters out first.
    const plain_clusters = try a.dupe(Cluster, plain.clusters);
    defer a.free(plain_clusters);

    // ": i32" before byte 5 (the '=').
    const hints = [_]InlayHint{.{ .offset = 5, .text = ": i32" }};
    rig.layout.hints = &hints;
    rig.layout.hints_gen = 1;
    const hinted = try rig.layout.line(&doc, 0);

    // The document's byte space is untouched: same clusters, same
    // byte ranges, so hit testing and caret movement cannot move.
    try testing.expectEqual(n_clusters, hinted.clusters.len);
    for (hinted.clusters, plain_clusters) |h, p| {
        try testing.expectEqual(p.byte_start, h.byte_start);
        try testing.expectEqual(p.byte_end, h.byte_end);
    }
    // …but everything at or after the anchor is pushed right.
    try testing.expect(Layout.caretPos(hinted, 8).x > x_after);
    try testing.expect(hinted.width > plain_width);

    // Hint glyphs exist, are tagged, and no x inside the hint resolves
    // to a byte that is not a real document offset.
    var hint_glyphs: usize = 0;
    for (hinted.glyphs) |g| {
        if (g.hint) hint_glyphs += 1;
    }
    try testing.expect(hint_glyphs >= 4);
    var x: f32 = 0;
    while (x < hinted.width) : (x += 1.0) {
        const b = Layout.xToByte(hinted, 0, x);
        try testing.expect(b <= hinted.text.len);
    }

    // Dropping the hints restores the original layout exactly.
    rig.layout.hints = &.{};
    rig.layout.hints_gen = 0;
    const back = try rig.layout.line(&doc, 0);
    try testing.expectApproxEqAbs(plain_width, back.width, 0.01);
}

test "layout: a hint at the line end lays out on an empty line too" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);

    var doc = try Document.initFromBytes(a, "\nsecond");
    defer doc.deinit();
    const hints = [_]InlayHint{.{ .offset = 0, .text = "//" }};
    rig.layout.hints = &hints;
    rig.layout.hints_gen = 3;
    const ll = try rig.layout.line(&doc, 0);
    try testing.expectEqual(@as(usize, 0), ll.clusters.len);
    try testing.expectEqual(@as(usize, 1), ll.rows.len);
    try testing.expect(ll.glyphs.len > 0);
    for (ll.glyphs) |g| {
        try testing.expect(g.hint);
        try testing.expectEqual(@as(u32, 0), g.row);
    }
    // The caret still sits at 0 on an empty line.
    try testing.expectEqual(@as(u32, 0), Layout.caretPos(ll, 0).row);
}

test "layout: semantic tokens override tree-sitter but only where they land" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);

    const src = "const x = 42;\n";
    var doc = try Document.initFromBytes(a, src);
    defer doc.deinit();
    var hl = try syntax.Highlighter.init(a, .zig);
    defer hl.deinit();
    rig.layout.hl = &hl;
    try hl.parse(&doc);

    // Claim bytes 6..7 (`x`) as a `type`; leave `const` alone.
    const spans = [_]SemSpan{.{ .start = 6, .end = 7, .kind = @intFromEnum(syntax.Kind.type) }};
    rig.layout.sem = &spans;
    rig.layout.sem_gen = 5;
    const ll = try rig.layout.line(&doc, 0);
    try testing.expectEqual(@as(u64, 5), ll.sem_gen);
    var saw_type = false;
    var saw_keyword = false;
    for (ll.glyphs) |g| {
        const kind: syntax.Kind = @enumFromInt(g.kind);
        if (g.cluster_byte == 6) {
            try testing.expectEqual(syntax.Kind.type, kind);
            saw_type = true;
        }
        // The base layer survives everywhere the server said nothing.
        if (g.cluster_byte < 5 and kind == .keyword) saw_keyword = true;
    }
    try testing.expect(saw_type);
    try testing.expect(saw_keyword);
}

test "layout: semantic tokens colour a document with no highlighter at all" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);

    var doc = try Document.initFromBytes(a, "alpha beta\n");
    defer doc.deinit();
    const spans = [_]SemSpan{.{ .start = 0, .end = 5, .kind = @intFromEnum(syntax.Kind.function) }};
    rig.layout.sem = &spans;
    rig.layout.sem_gen = 2;
    const ll = try rig.layout.line(&doc, 0);
    try testing.expectEqual(@as(u64, 0), ll.hl_gen);
    var lit: usize = 0;
    for (ll.glyphs) |g| {
        if (g.cluster_byte < 5) {
            try testing.expectEqual(syntax.Kind.function, @as(syntax.Kind, @enumFromInt(g.kind)));
            lit += 1;
        } else {
            try testing.expectEqual(@as(u8, 0), g.kind);
        }
    }
    try testing.expect(lit >= 5);
}

test "layout: empty line yields one empty row and caret at 0" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);

    var doc = try Document.initFromBytes(a, "\nx");
    defer doc.deinit();
    const ll = try rig.layout.line(&doc, 0);
    try testing.expectEqual(@as(usize, 0), ll.clusters.len);
    try testing.expectEqual(@as(usize, 1), ll.rows.len);
    const cp = Layout.caretPos(ll, 0);
    try testing.expectEqual(@as(f32, 0), cp.x);
    try testing.expectEqual(@as(u32, 0), cp.row);
}

test "layout: an edit lays out the lines it changed and keeps the rest" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);

    var doc = try Document.initFromBytes(a, "# one\n\n**two** words\nthree\nfour\n");
    defer doc.deinit();
    var hl = try syntax.Highlighter.init(a, .markdown);
    defer hl.deinit();
    hl.attach(&doc);
    try hl.parse(&doc);
    rig.layout.hl = &hl;
    for (0..5) |i| _ = try rig.layout.line(&doc, i);
    try testing.expectEqual(@as(usize, 5), rig.layout.built);

    // A letter in "three": one line is shaped, the ones below it only get
    // their new place.
    const at = doc.rope.lineToOffset(3);
    try editAt(&doc, at, 0, "x");
    try hl.parse(&doc);
    for (0..5) |i| _ = try rig.layout.line(&doc, i);
    try testing.expectEqual(@as(usize, 6), rig.layout.built);
    try testing.expectEqual(doc.rope.lineToOffset(4), (try rig.layout.line(&doc, 4)).byte_start);

    // A line break above them: they keep their glyphs under a new number.
    rig.layout.moveLines(1, 0, 1);
    try editAt(&doc, doc.rope.lineToOffset(1), 0, "\n");
    try hl.parse(&doc);
    for (0..6) |i| _ = try rig.layout.line(&doc, i);
    try testing.expectEqual(@as(usize, 7), rig.layout.built);
    try testing.expectEqualStrings("four", (try rig.layout.line(&doc, 5)).text);

    // Colours alone are a reason too: the words turn into code.
    try editAt(&doc, 0, 0, "```\n");
    rig.layout.moveLines(0, 0, 1);
    try hl.parse(&doc);
    const ll = try rig.layout.line(&doc, 4);
    try testing.expectEqualStrings("**two** words", ll.text);
    for (ll.glyphs) |g| try testing.expectEqual(@intFromEnum(syntax.Kind.string), g.kind);
}

fn editAt(doc: *Document, at: usize, gone: usize, text: []const u8) !void {
    var tx = @import("../editor/transaction.zig").Transaction.init(doc.revision);
    defer tx.deinit(testing.allocator);
    try tx.addReplace(testing.allocator, at, gone, text);
    _ = try doc.applyTransaction(&tx);
}

test "layout: another wrap width cuts new rows without shaping" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);
    var doc = try Document.initFromBytes(a, "some words that take several rows once the window is narrow enough");
    defer doc.deinit();
    rig.layout.setWrapWidth(300);
    _ = try rig.layout.line(&doc, 0);
    for ([_]f32{ 200, 90, 400 }) |w| {
        rig.layout.setWrapWidth(w);
        const kept = try rig.layout.line(&doc, 0);
        var fresh = Layout.init(a, &rig.book);
        defer fresh.deinit();
        fresh.setWrapWidth(w);
        const want = try fresh.line(&doc, 0);
        try testing.expectEqualSlices(WrapRow, want.rows, kept.rows);
        try testing.expectEqual(want.width, kept.width);
        for (want.glyphs, kept.glyphs) |x, y| try testing.expectEqual(x.row, y.row);
    }
    try testing.expectEqual(@as(usize, 1), rig.layout.built);
}

test "layout: lines out of sight are let go once there are many" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    for (0..400) |_| try text.appendSlice(a, &@as([401:'\n']u8, @splat('m')) ++ "\n");
    var doc = try Document.initFromBytes(a, text.items);
    defer doc.deinit();
    for (0..400) |i| {
        rig.layout.frame();
        _ = try rig.layout.line(&doc, i);
        try testing.expect(rig.layout.cached_bytes < 2 * Layout.CACHE_BYTES);
    }
    try testing.expect(rig.layout.cache.count() < 200);
}
