//! Proportional line layout over the editor document core.
//!
//! Turns a Document line into positioned glyph quads + a cluster map
//! (the hit-testing currency): bidi level runs first (fribidi), then
//! font itemization (editor_font.FontBook), HarfBuzz shaping per run,
//! tab stops, optional greedy soft wrap at cluster boundaries, and a
//! per-line cache invalidated by document revision + atlas page
//! generations.
//!
//! ## Very long lines
//!
//! A line over `LONG_LINE` bytes (minified JSON, a log line) is laid out in
//! `Part`s of a few KB that are shaped apart: an edit shapes the part it is in
//! and moves the others, and only parts that are drawn have glyphs and
//! colours (but not the bold and slanted faces). A line with right-to-left
//! text stays one part, for its order is that of the whole line.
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
    /// Within its part.
    x: f32,
    /// HarfBuzz y_offset in pixels, positive UP from the baseline.
    y_offset: f32,
    glyph: Glyph,
    /// Byte offset of the glyph's cluster within the part's text.
    cluster_byte: u32,
    advance: f32,
    /// Index of its cluster in `Part.clusters`; a hint has that of the
    /// one it is drawn before, or of the last one at the end of a part.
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

/// One hit-testing cluster: byte range + unwrapped x range within its
/// part, in VISUAL order (ascending x). byte_start is always a grapheme
/// boundary.
pub const Cluster = struct {
    byte_start: u32,
    byte_end: u32,
    x0: f32,
    x1: f32,
    /// A row may start here (UAX #14); known only while words wrap.
    may_break: bool = false,
    /// Nothing but blanks, which hang past the wrap column.
    blank: bool = false,
};

/// A cluster of a line: the part it is in and its number there.
pub const Place = struct {
    part: u32 = 0,
    cluster: u32 = 0,

    fn after(a: Place, b: Place) bool {
        return a.part > b.part or (a.part == b.part and a.cluster > b.cluster);
    }
};

/// One soft-wrap visual row: [x0, x1) in unwrapped coordinates.
pub const WrapRow = struct {
    x0: f64,
    x1: f64,
    /// Its first cluster.
    start: Place = .{},
};

/// A stretch of a line's text that is shaped and coloured by itself: the
/// whole of a line, or one of many in a line past `LONG_LINE`. Everything
/// in it counts from its own start, so an edit elsewhere in the line only
/// moves it.
pub const Part = struct {
    byte: u32,
    len: u32,
    x0: f64 = 0,
    width: f32,
    clusters: []Cluster,
    /// Empty while `bare`: a long line keeps the glyphs of what is shown.
    glyphs: []PlacedGlyph,
    bare: bool = false,
    hinted: bool = false,
    /// A row may start somewhere in it.
    breaks: bool = false,
    /// It has tab stops, which depend on where in the line it starts.
    phase: ?f32 = null,
    n_runs: usize = 0,
    n_notdef: usize = 0,
    /// Hash of the hints in it, 0 = none.
    hints: u64 = 0,
    /// A long line's part only: what its colours were last checked against,
    /// and the frame that last drew it.
    revision: ?u64 = null,
    hl_gen: u64 = 0,
    sem_gen: u64 = 0,
    atlas_gens: [atlas_mod.PAGE_COUNT]u32 = @splat(0),
    used: u64 = 0,

    fn free(self: *const Part, alloc: std.mem.Allocator) void {
        alloc.free(self.glyphs);
        alloc.free(self.clusters);
    }

    /// The glyphs of clusters [from, to).
    pub fn glyphsOf(self: *const Part, from: u32, to: u32) []const PlacedGlyph {
        if (self.clusters.len == 0) return self.glyphs;
        const lo = std.sort.partitionPoint(PlacedGlyph, self.glyphs, from, isBefore);
        const n = std.sort.partitionPoint(PlacedGlyph, self.glyphs[lo..], to, isBefore);
        return self.glyphs[lo..][0..n];
    }

    fn isBefore(cluster: u32, g: PlacedGlyph) bool {
        return g.cluster < cluster;
    }
};

/// Clusters [from, to) of one part on one row. A cluster's x on its row is
/// `dx` + its own.
pub const Span = struct { part: u32, row: u32, from: u32, to: u32, dx: f64 };

pub const LaidLine = struct {
    line_index: usize,
    /// Absolute document byte range (newline excluded).
    byte_start: usize,
    byte_end: usize,
    /// Owned copy of the line's text.
    text: []u8,
    /// Never empty. More than one when `long`; `Layout.shown` has to be
    /// asked for the glyphs of those.
    parts: []Part,
    rows: []WrapRow,
    /// Widest row, px.
    width: f32,
    long: bool = false,
    /// Its parts lie end to end and `rows` were cut from them.
    settled: bool = true,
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
    /// What `Layout.cached_bytes` counts for it.
    counted: usize = 0,

    fn bytes(self: *const LaidLine) usize {
        var n = @sizeOf(LaidLine) + self.text.len + self.parts.len * @sizeOf(Part) + self.rows.len * @sizeOf(WrapRow);
        for (self.parts) |*p| n += p.glyphs.len * @sizeOf(PlacedGlyph) + p.clusters.len * @sizeOf(Cluster);
        return n;
    }

    fn free(self: *LaidLine, alloc: std.mem.Allocator) void {
        for (self.parts) |*p| p.free(alloc);
        alloc.free(self.parts);
        alloc.free(self.text);
        alloc.free(self.rows);
        alloc.destroy(self);
    }

    pub fn clusterAt(self: *const LaidLine, p: Place) Cluster {
        return self.parts[p.part].clusters[p.cluster];
    }

    /// The cluster that `byte` of the line is in.
    fn placeOf(self: *const LaidLine, byte: usize) ?Place {
        const pi = std.sort.partitionPoint(Part, self.parts, byte, struct {
            fn before(at: usize, p: Part) bool {
                return p.byte + p.len <= at;
            }
        }.before);
        if (pi == self.parts.len) return null;
        for (self.parts[pi].clusters, 0..) |cl, i| {
            const at = byte - self.parts[pi].byte;
            if (at >= cl.byte_start and at < cl.byte_end) return .{ .part = @intCast(pi), .cluster = @intCast(i) };
        }
        return null;
    }

    pub fn rowOf(self: *const LaidLine, p: Place) u32 {
        const n = std.sort.partitionPoint(WrapRow, self.rows, p, struct {
            fn before(at: Place, r: WrapRow) bool {
                return !r.start.after(at);
            }
        }.before);
        return @intCast(@max(1, n) - 1);
    }

    /// Where row `row` ends: the start of the next one, or of nothing.
    fn rowEnd(self: *const LaidLine, row: usize) Place {
        if (row + 1 < self.rows.len) return self.rows[row + 1].start;
        return .{ .part = @intCast(self.parts.len - 1), .cluster = @intCast(self.parts[self.parts.len - 1].clusters.len) };
    }

    /// What is on rows [from, to), left to right.
    pub fn spans(self: *const LaidLine, from: usize, to: usize) SpanIterator {
        return .{ .ll = self, .row = from, .end = @min(to, self.rows.len) };
    }

    pub const SpanIterator = struct {
        ll: *const LaidLine,
        row: usize,
        end: usize,
        part: ?u32 = null,

        pub fn next(self: *SpanIterator) ?Span {
            while (self.row < self.end) {
                const r = self.ll.rows[self.row];
                const stop = self.ll.rowEnd(self.row);
                const pi = self.part orelse r.start.part;
                const p = &self.ll.parts[pi];
                const span = Span{
                    .part = pi,
                    .row = @intCast(self.row),
                    .from = if (pi == r.start.part) r.start.cluster else 0,
                    .to = if (pi == stop.part) stop.cluster else @intCast(p.clusters.len),
                    .dx = p.x0 - r.x0,
                };
                if (pi >= stop.part) {
                    self.part = null;
                    self.row += 1;
                } else self.part = pi + 1;
                if (span.to > span.from or p.clusters.len == 0) return span;
            }
            return null;
        }
    };

    /// `span` without what is left of `lo` or right of `hi` on its row.
    pub fn clip(self: *const LaidLine, span: Span, lo: f32, hi: f32) Span {
        const p = &self.parts[span.part];
        // A hint may reach further than the cluster it stands before.
        if (p.hinted or p.clusters.len == 0) return span;
        const on_row = p.clusters[span.from..span.to];
        const from = std.sort.partitionPoint(Cluster, on_row, lo - span.dx, struct {
            fn before(x: f64, cl: Cluster) bool {
                return cl.x1 <= x;
            }
        }.before);
        const n = std.sort.partitionPoint(Cluster, on_row[from..], hi - span.dx, struct {
            fn before(x: f64, cl: Cluster) bool {
                return cl.x0 < x;
            }
        }.before);
        var out = span;
        out.from = span.from + @as(u32, @intCast(from));
        out.to = out.from + @as(u32, @intCast(n));
        return out;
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
    /// Parts of long lines shaped so far.
    built_parts: usize = 0,
    text_buf: std.ArrayList(u8) = .empty,
    kind_buf: std.ArrayList(u8) = .empty,

    /// Lines nobody looks at are dropped above this.
    const CACHE_BYTES = 4 * 1024 * 1024;

    /// A line of more bytes than this is laid out in parts, so that a key
    /// typed in it costs no more than in any other. It has its colours but
    /// not the bold and slanted faces that go with some of them: their
    /// widths would move text far below the screen whenever a colour
    /// changes. Text from right to left keeps the line in one part.
    pub const LONG_LINE = 16 * 1024;
    /// A part is cut at `PART_BYTES`, grows to `PART_MAX` as text is typed
    /// in it, and joins its neighbour below `PART_MIN`.
    const PART_BYTES = 2048;
    const PART_MAX = 4096;
    const PART_MIN = 256;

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
    /// that were not asked for lately once there are many, and of the
    /// glyphs in the parts of a long line that are out of sight.
    pub fn frame(self: *Layout) void {
        self.tick += 1;
        if (self.cached_bytes <= CACHE_BYTES) return;
        var it = self.cache.iterator();
        while (it.next()) |e| {
            const ll = e.value_ptr.*;
            if (ll.used + 2 >= self.tick) {
                if (ll.long) self.strip(ll);
                continue;
            }
            self.cached_bytes -= ll.counted;
            ll.free(self.alloc);
            // The iterator survives removing the entry it stands on.
            self.cache.removeByPtr(e.key_ptr);
        }
    }

    fn strip(self: *Layout, ll: *LaidLine) void {
        for (ll.parts) |*p| {
            if (p.bare or p.used + 2 >= self.tick) continue;
            self.alloc.free(p.glyphs);
            p.glyphs = &.{};
            p.bare = true;
        }
        self.count(ll);
    }

    /// Bring `cached_bytes` up to date with a line that grew or shrank.
    fn count(self: *Layout, ll: *LaidLine) void {
        const n = ll.bytes();
        self.cached_bytes = self.cached_bytes - ll.counted + n;
        ll.counted = n;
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
                self.cached_bytes -= ll.counted;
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
            // The parts of a long line answer for colours and glyphs.
            if (ll.revision == doc.revision and ll.hints_gen == hints_gen and (ll.long or
                (ll.checked_gen == hl_gen and
                    ll.sem_gen == sem_gen and
                    std.mem.eql(u32, &ll.atlas_gens, &gens))))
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

        var line_hints: std.ArrayList(LineHint) = .empty;
        defer line_hints.deinit(self.alloc);
        if (hints_gen != 0) try self.hintsOf(&line_hints, start, end);

        if (end - start > LONG_LINE) {
            if (try self.longLine(had, text_buf.items, line_hints.items)) |ll| {
                ll.line_index = idx;
                ll.byte_start = start;
                ll.byte_end = end;
                ll.revision = doc.revision;
                ll.hints_gen = hints_gen;
                if (had != ll) {
                    errdefer {
                        self.cached_bytes -= ll.counted;
                        ll.free(self.alloc);
                    }
                    try self.cache.put(idx, ll);
                    if (had) |old| {
                        self.cached_bytes -= old.counted;
                        old.free(self.alloc);
                    }
                }
                return self.fitted(ll);
            }
        }

        // One highlight kind per line byte. A highlighter that errors
        // (stale, or a window it cannot serve) degrades to plain text
        // rather than failing the frame. Semantic tokens then overwrite
        // the bytes they cover — see the module header for why that is
        // the precedence and not the reverse.
        try self.kind_buf.resize(self.alloc, end - start);
        const buf = self.kind_buf.items;
        const used_hl = self.fillKinds(doc, start, buf);
        const any = (sem_gen != 0 and self.overlaySemantic(buf, start, end)) or used_hl;
        const kinds: ?[]const u8 = if (any) buf else null;

        const look = lookOf(kinds, line_hints.items);
        if (had) |ll| {
            if (!ll.long and ll.look == look and std.mem.eql(u32, &ll.atlas_gens, &gens) and std.mem.eql(u8, ll.text, text_buf.items)) {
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
        const parts = try self.alloc.alloc(Part, 1);
        errdefer self.alloc.free(parts);
        parts[0] = try self.buildPart(text, .{ .from = 0, .to = @intCast(text.len), .kinds = kinds, .hints = line_hints.items, .bidi = true });
        errdefer parts[0].free(self.alloc);
        const ll = try self.alloc.create(LaidLine);
        errdefer self.alloc.destroy(ll);
        const cut = try self.wrapRows(parts);
        errdefer self.alloc.free(cut.rows);
        ll.* = .{
            .line_index = idx,
            .byte_start = start,
            .byte_end = end,
            .text = text,
            .parts = parts,
            .rows = cut.rows,
            .width = cut.width,
            .n_runs = parts[0].n_runs,
            .n_notdef = parts[0].n_notdef,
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
            self.cached_bytes -= old.counted;
            old.free(self.alloc);
        }
        self.count(ll);
        self.built += 1;
        self.built_bytes += text.len;
        if (parts[0].clusters.len > 0) self.built_px += parts[0].clusters[parts[0].clusters.len - 1].x1;
        return ll;
    }

    /// The highlighter's kinds of the text at `start`, or none.
    fn fillKinds(self: *Layout, doc: *const Document, start: usize, out: []u8) bool {
        if (self.hl) |hl| {
            if (hl.fillKindsFor(self.seat, doc, start, start + out.len, out)) |_| return true else |_| {}
        }
        @memset(out, 0);
        return false;
    }

    /// `ll` as the present wrap width wants it.
    fn fitted(self: *Layout, ll: *LaidLine) !*const LaidLine {
        ll.used = self.tick;
        if (ll.wrap_gen != self.wrap_gen) try self.cutRows(ll);
        return ll;
    }

    fn cutRows(self: *Layout, ll: *LaidLine) !void {
        const cut = try self.wrapRows(ll.parts);
        self.alloc.free(ll.rows);
        ll.rows = cut.rows;
        ll.width = cut.width;
        ll.wrap_gen = self.wrap_gen;
        self.count(ll);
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

    // ---- long lines ---------------------------------------------------

    /// `text` in parts: `had` with what changed in it, or a new line that
    /// the caller puts in the cache. Null for text that needs the bidi
    /// algorithm, which looks at the whole line.
    fn longLine(self: *Layout, had: ?*LaidLine, text: []const u8, hints: []const LineHint) !?*LaidLine {
        if (had) |ll| if (ll.long) {
            if (!std.mem.eql(u8, ll.text, text) and !try self.changeParts(ll, text, hints)) return null;
            for (ll.parts) |*p| {
                const own = hintsIn(hints, p.byte, p.byte + p.len, text.len);
                if (hashHints(own, p.byte) == p.hints) continue;
                ll.settled = false;
                try self.rebuild(ll.text, p, hints, p.bare);
            }
            if (!ll.settled) try self.settle(ll, hints);
            return ll;
        };
        if (needsBidi(text)) return null;
        const a = self.alloc;
        const own = try a.dupe(u8, text);
        errdefer a.free(own);
        var parts: std.ArrayList(Part) = .empty;
        errdefer {
            for (parts.items) |*p| p.free(a);
            parts.deinit(a);
        }
        try self.appendParts(&parts, own, 0, own.len, hints, true);
        const ll = try a.create(LaidLine);
        errdefer a.destroy(ll);
        errdefer self.cached_bytes -= ll.counted;
        ll.* = .{
            .line_index = 0,
            .byte_start = 0,
            .byte_end = 0,
            .text = own,
            .parts = parts.items,
            .rows = &.{},
            .width = 0,
            .long = true,
            .n_runs = 0,
            .n_notdef = 0,
            .revision = 0,
            .atlas_gens = @splat(0),
        };
        try self.settle(ll, hints);
        errdefer a.free(ll.rows);
        ll.parts = try parts.toOwnedSlice(a);
        self.count(ll);
        self.built += 1;
        self.built_bytes += own.len;
        self.built_px += textEnd(ll.parts);
        return ll;
    }

    /// Lay out the parts of `ll` anew that `text` differs in, and keep the
    /// others. @return false when they need the bidi algorithm by now.
    fn changeParts(self: *Layout, ll: *LaidLine, text: []const u8, hints: []const LineHint) !bool {
        const a = self.alloc;
        const had = ll.parts;
        const same = samePrefix(ll.text, text);
        const old_end = ll.text.len - sameSuffix(ll.text[same..], text[same..]);
        // What is typed between two parts belongs to the one before it.
        var first = partAt(had, same -| 1);
        var last = @max(first, partAt(had, old_end -| 1));
        const grown = @as(isize, @intCast(text.len)) - @as(isize, @intCast(ll.text.len));
        while (true) {
            const from: usize = had[first].byte;
            const to = moved(had[last].byte + had[last].len, grown);
            if (first > 0 and (!unicode.isGraphemeBoundary(text, from) or to - from < PART_MIN)) {
                first -= 1;
            } else if (last + 1 < had.len and (!unicode.isGraphemeBoundary(text, to) or to - from < PART_MIN)) {
                last += 1;
            } else break;
        }
        const from: usize = had[first].byte;
        const to = moved(had[last].byte + had[last].len, grown);
        if (needsBidi(text[from..to])) return false;

        const own = try a.dupe(u8, text);
        errdefer a.free(own);
        var made: std.ArrayList(Part) = .empty;
        defer made.deinit(a);
        errdefer for (made.items) |*p| p.free(a);
        // A key's worth is on screen and gets its glyphs at once.
        try self.appendParts(&made, own, from, to, hints, to - from > 2 * PART_MAX);
        const parts = try a.alloc(Part, first + made.items.len + had.len - last - 1);

        for (had[first .. last + 1]) |*p| p.free(a);
        @memcpy(parts[0..first], had[0..first]);
        @memcpy(parts[first..][0..made.items.len], made.items);
        const below = parts[first + made.items.len ..];
        @memcpy(below, had[last + 1 ..]);
        for (below) |*p| p.byte = @intCast(moved(p.byte, grown));
        a.free(had);
        a.free(ll.text);
        ll.parts = parts;
        ll.text = own;
        ll.settled = false;
        self.built += 1;
        // Whether a row may start at a cluster depends on its neighbours.
        if (first > 0) self.markBreaks(own, &parts[first - 1], parts[first - 1].clusters.len -| 2);
        if (below.len > 0) self.markBreaks(own, &below[0], 0);
        self.count(ll);
        return true;
    }

    fn moved(at: usize, by: isize) usize {
        return @intCast(@as(isize, @intCast(at)) + by);
    }

    fn partAt(parts: []const Part, byte: usize) usize {
        const n = std.sort.partitionPoint(Part, parts, byte, struct {
            fn before(at: usize, p: Part) bool {
                return p.byte + p.len <= at;
            }
        }.before);
        return @min(n, parts.len - 1);
    }

    /// Cut text [from, to) into parts and lay them out; `measure` leaves
    /// their glyphs for `shown`.
    fn appendParts(self: *Layout, list: *std.ArrayList(Part), text: []const u8, from: usize, to: usize, hints: []const LineHint, measure: bool) !void {
        var at = from;
        while (at < to) {
            const end = if (to - at <= PART_MAX) to else cutPoint(text, at, at + PART_BYTES);
            try list.ensureUnusedCapacity(self.alloc, 1);
            list.appendAssumeCapacity(try self.buildPart(text, .{
                .from = @intCast(at),
                .to = @intCast(end),
                .hints = hints,
                .measure = measure,
            }));
            at = end;
        }
    }

    /// Lay `p` out again where it stands, in no colour yet.
    fn rebuild(self: *Layout, text: []const u8, p: *Part, hints: []const LineHint, measure: bool) !void {
        var new = try self.buildPart(text, .{
            .from = p.byte,
            .to = p.byte + p.len,
            .phase = p.phase orelse 0,
            .hints = hints,
            .measure = measure,
        });
        new.x0 = p.x0;
        new.used = p.used;
        p.free(self.alloc);
        p.* = new;
    }

    /// Put the parts of `ll` one after the other and cut its rows.
    fn settle(self: *Layout, ll: *LaidLine, hints: []const LineHint) !void {
        const tab_px = try self.tabWidth();
        var x: f64 = 0;
        ll.n_runs = 0;
        ll.n_notdef = 0;
        for (ll.parts) |*p| {
            p.x0 = x;
            if (p.phase) |had| {
                const phase: f32 = @floatCast(@mod(x, tab_px));
                if (@abs(had - phase) > 0.01) {
                    p.phase = phase;
                    try self.rebuild(ll.text, p, hints, p.bare);
                }
            }
            x += p.width;
            ll.n_runs += p.n_runs;
            ll.n_notdef += p.n_notdef;
        }
        try self.cutRows(ll);
        ll.settled = true;
    }

    /// Part `i` of `ll` with its glyphs in the colours they have now. The
    /// spans of `ll` stay as they are.
    pub fn shown(self: *Layout, doc: *const Document, ll: *const LaidLine, i: usize) !*const Part {
        const p = &ll.parts[i];
        if (!ll.long) return p;
        p.used = self.tick;
        const gens = self.atlasGens();
        if (p.bare or !std.mem.eql(u32, &p.atlas_gens, &gens)) {
            var hints: std.ArrayList(LineHint) = .empty;
            defer hints.deinit(self.alloc);
            if (p.hints != 0) try self.hintsOf(&hints, ll.byte_start, ll.byte_end);
            try self.rebuild(ll.text, p, hints.items, false);
            if (self.cache.get(ll.line_index)) |own| self.count(own);
        }
        const hl_gen = if (self.hl) |hl| hl.gen else 0;
        const sem_gen = if (self.sem.len > 0) self.sem_gen else 0;
        if (p.revision == doc.revision and p.hl_gen == hl_gen and p.sem_gen == sem_gen) return p;
        try self.kind_buf.resize(self.alloc, p.len);
        const kinds = self.kind_buf.items;
        const start = ll.byte_start + p.byte;
        const known = self.fillKinds(doc, start, kinds) or self.hl == null;
        // A tree that lags leaves the colours the part has.
        if (!known and p.revision != null) return p;
        if (sem_gen != 0) _ = self.overlaySemantic(kinds, start, start + p.len);
        for (p.glyphs) |*g| g.kind = if (g.hint) 0 else kinds[g.cluster_byte];
        if (known) {
            p.revision = doc.revision;
            p.hl_gen = hl_gen;
            p.sem_gen = sem_gen;
        }
        return p;
    }

    /// Whether the bidi algorithm has anything to say about `text`: it has
    /// letters that go from right to left, or marks that set a direction.
    fn needsBidi(text: []const u8) bool {
        var i: usize = 0;
        while (i < text.len) {
            // What is below U+0590 starts with a smaller byte.
            if (text[i] < 0xD6) {
                i += 1;
                continue;
            }
            const d = unicode.decodeAt(text, i);
            switch (d.cp) {
                0x0590...0x08FF, 0x200E...0x200F, 0x202A...0x202E, 0x2066...0x2069 => return true,
                0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF => return true,
                else => {},
            }
            i += d.len;
        }
        return false;
    }

    /// Where a part of `text` from `from` on may end, at or before `most`
    /// when it can: after a blank, else between a letter and a mark, which
    /// no font joins, else between any two graphemes.
    fn cutPoint(text: []const u8, from: usize, most: usize) usize {
        var mark: ?usize = null;
        var p = most;
        while (p > from + PART_MIN) : (p -= 1) {
            const l = text[p - 1];
            const r = text[p];
            if (l >= 0x80 or r >= 0x80) continue;
            if (l == ' ' and r != ' ') return p;
            if (mark == null and std.ascii.isAlphanumeric(l) != std.ascii.isAlphanumeric(r)) mark = p;
        }
        if (mark) |m| return m;
        p = most;
        while (p > from) : (p -= 1) if (unicode.isGraphemeBoundary(text, p)) return p;
        p = most + 1;
        while (!unicode.isGraphemeBoundary(text, p)) p += 1;
        return @min(p, text.len);
    }

    fn samePrefix(x: []const u8, y: []const u8) usize {
        const n = @min(x.len, y.len);
        var i: usize = 0;
        while (i + 256 <= n and std.mem.eql(u8, x[i..][0..256], y[i..][0..256])) i += 256;
        while (i < n and x[i] == y[i]) i += 1;
        return i;
    }

    fn sameSuffix(x: []const u8, y: []const u8) usize {
        const n = @min(x.len, y.len);
        var i: usize = 0;
        while (i + 256 <= n and std.mem.eql(u8, x[x.len - i - 256 ..][0..256], y[y.len - i - 256 ..][0..256])) i += 256;
        while (i < n and x[x.len - i - 1] == y[y.len - i - 1]) i += 1;
        return i;
    }

    // ---- hints --------------------------------------------------------

    /// The hints of the line at document bytes [start, end], counted from
    /// its start. A hint at the line's trailing edge (a return type) is one
    /// of them.
    fn hintsOf(self: *Layout, out: *std.ArrayList(LineHint), start: usize, end: usize) !void {
        for (self.hints) |h| {
            if (h.offset < start) continue;
            if (h.offset > end) break;
            if (h.text.len == 0) continue;
            try out.append(self.alloc, .{ .byte = @intCast(h.offset - start), .text = h.text });
        }
    }

    /// Those of `hints` that part `p` draws, in a line of `line_len` bytes.
    fn hintsIn(hints: []const LineHint, from: u32, to: u32, line_len: usize) []const LineHint {
        const lo = std.sort.partitionPoint(LineHint, hints, from, isBeforeByte);
        const n = std.sort.partitionPoint(LineHint, hints[lo..], if (to == line_len) to + 1 else to, isBeforeByte);
        return hints[lo..][0..n];
    }

    fn isBeforeByte(at: u32, h: LineHint) bool {
        return h.byte < at;
    }

    /// 0 = none.
    fn hashHints(hints: []const LineHint, from: u32) u64 {
        if (hints.len == 0) return 0;
        var h = std.hash.Wyhash.init(1);
        for (hints) |hint| {
            h.update(std.mem.asBytes(&(hint.byte - from)));
            h.update(hint.text);
        }
        return h.final();
    }

    // ---- shaping ------------------------------------------------------

    const Make = struct {
        /// Bytes of the line's text.
        from: u32,
        to: u32,
        /// Where between two tab stops it starts.
        phase: f32 = 0,
        /// One per byte of [from, to).
        kinds: ?[]const u8 = null,
        /// Those of the line.
        hints: []const LineHint = &.{},
        /// The text may need the bidi algorithm, and is a whole line.
        bidi: bool = false,
        /// Clusters only.
        measure: bool = false,
    };

    fn tabWidth(self: *Layout) !f32 {
        const space_g = try self.book.atlas.lookupOrLoad(' ', false, false);
        return @max(1.0, space_g.advance * @as(f32, @floatFromInt(self.tab_cols)));
    }

    /// Shape and place one part of the line `text`.
    fn buildPart(self: *Layout, line_text: []const u8, make: Make) !Part {
        const alloc = self.alloc;
        const text = line_text[make.from..make.to];
        const hints = hintsIn(make.hints, make.from, make.to, line_text.len);
        const gens = self.atlasGens();
        var ink = Ink{ .text = text, .from = make.from, .kinds = make.kinds, .hints = hints, .measure = make.measure };
        errdefer ink.glyphs.deinit(alloc);
        errdefer ink.clusters.deinit(alloc);
        var has_tab = false;
        var stats: PieceStats = .{ .runs = 0, .notdef = 0 };
        const tab_px = try self.tabWidth();

        const BidiRun = struct { start: u32, end: u32, level: u8 };
        var bruns: std.ArrayList(BidiRun) = .empty;
        defer bruns.deinit(alloc);
        if (text.len > 0 and !make.bidi) try bruns.append(alloc, .{ .start = 0, .end = @intCast(text.len), .level = 0 });
        if (text.len > 0 and make.bidi) {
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
                        const got = try self.emitPiece(&ink, @intCast(seg_start), @intCast(i), rtl);
                        stats.runs += got.runs;
                        stats.notdef += got.notdef;
                    }
                    if (at_tab) {
                        has_tab = true;
                        try self.flushHints(&ink, @intCast(i));
                        const stop = (@floor((ink.pen + make.phase) / tab_px) + 1.0) * tab_px - make.phase;
                        try ink.clusters.append(alloc, .{
                            .byte_start = @intCast(i),
                            .byte_end = 0,
                            .x0 = ink.pen,
                            .x1 = stop,
                        });
                        ink.pen = stop;
                        seg_start = i + 1;
                    }
                }
            }
        }

        // Hints anchored at (or past) the line's end: everything the
        // cluster walk did not reach.
        try self.flushHints(&ink, std.math.maxInt(u32) - make.from);

        // Merge clusters whose byte_start is inside a grapheme into the
        // visually-previous cluster; build old->new index remap for the
        // glyphs below.
        const clusters = &ink.clusters;
        const remap = try alloc.alloc(u32, clusters.items.len);
        defer alloc.free(remap);
        var merged: usize = 0;
        for (clusters.items, 0..) |cl, i| {
            const boundary = unicode.isGraphemeBoundary(line_text, make.from + cl.byte_start);
            if (!boundary and merged > 0) {
                const prev = &clusters.items[merged - 1];
                prev.byte_start = @min(prev.byte_start, cl.byte_start);
                prev.x1 = @max(prev.x1, cl.x1);
            } else {
                clusters.items[merged] = cl;
                merged += 1;
            }
            remap[i] = @intCast(merged - 1);
        }
        clusters.shrinkRetainingCapacity(merged);

        // byte_end per cluster = smallest byte_start strictly greater
        // (RTL clusters land in descending byte order, so "next in the
        // list" is wrong — same trick as the spike, but via a sorted
        // start array so long lines stay O(n log n)).
        if (!make.bidi) {
            for (clusters.items, 1..) |*cl, i| cl.byte_end = if (i < merged) clusters.items[i].byte_start else @intCast(text.len);
        } else {
            const starts = try alloc.alloc(u32, merged);
            defer alloc.free(starts);
            for (clusters.items, 0..) |cl, i| starts[i] = cl.byte_start;
            std.mem.sort(u32, starts, {}, std.sort.asc(u32));
            for (clusters.items) |*cl| {
                const n = std.sort.partitionPoint(u32, starts, cl.byte_start, struct {
                    fn upTo(at: u32, s: u32) bool {
                        return s <= at;
                    }
                }.upTo);
                cl.byte_end = if (n < starts.len) starts[n] else @intCast(text.len);
            }
        }

        // `cluster` held the pre-merge index. A HINT glyph carries the
        // index of the cluster it was drawn BEFORE, which for a trailing
        // hint is one past the end, hence the clamp.
        for (ink.glyphs.items) |*g|
            g.cluster = if (remap.len == 0) 0 else remap[@min(g.cluster, @as(u32, @intCast(remap.len - 1)))];

        const own_clusters = try clusters.toOwnedSlice(alloc);
        errdefer alloc.free(own_clusters);
        var part = Part{
            .byte = make.from,
            .len = make.to - make.from,
            .width = ink.pen,
            .clusters = own_clusters,
            .glyphs = try ink.glyphs.toOwnedSlice(alloc),
            .bare = make.measure,
            .hinted = hints.len > 0,
            .phase = if (has_tab) make.phase else null,
            .hints = hashHints(hints, make.from),
            .atlas_gens = gens,
            .n_runs = stats.runs,
            .n_notdef = stats.notdef,
        };
        for (part.clusters) |*cl| cl.blank = clusterIsWhitespace(text, cl.*);
        self.markBreaks(line_text, &part, 0);
        self.built_parts += 1;
        return part;
    }

    /// Where a row may start in `p`, from cluster `from` on.
    fn markBreaks(self: *const Layout, line_text: []const u8, p: *Part, from: usize) void {
        if (self.wrap_width == null or !self.wrap_words) return;
        for (p.clusters[from..], from..) |*cl, i| {
            // The seam between a cluster and its visually-previous one is
            // its byte_start in forward (LTR) flow and its byte_end in
            // reverse (RTL) flow, where the visual-left neighbour is the
            // logically-NEXT text.
            const forward = i == 0 or p.clusters[i - 1].byte_start <= cl.byte_start;
            const seam = p.byte + if (forward) cl.byte_start else cl.byte_end;
            cl.may_break = (i > 0 or p.byte > 0) and linebreak.isBreakOpportunity(line_text, seam);
            p.breaks = p.breaks or cl.may_break;
        }
    }

    // ---- rows ---------------------------------------------------------

    const Cut = struct { rows: []WrapRow, width: f32 };

    /// Soft wrap: greedy, in visual order. With `wrap_words` on, a row ends
    /// at the last UAX #14 break opportunity on it, and at a cluster
    /// boundary only when a single unbreakable token exceeds the width.
    /// Blank clusters never trigger a wrap: trailing spaces hang past the
    /// wrap column. Caller frees the rows.
    fn wrapRows(self: *Layout, parts: []const Part) !Cut {
        var rows: std.ArrayList(WrapRow) = .empty;
        errdefer rows.deinit(self.alloc);
        // The rows after the first start under the line's own text. Their
        // x0 is that much left of their first cluster, which moves the
        // glyphs, the caret and the hit testing at once.
        const indent = self.wrapIndent(parts);
        var row_x0: f64 = 0;
        var start: Place = .{};
        if (self.wrap_width) |ww| while (overflowOf(parts, start, row_x0, ww)) |over| {
            const brk = lastBreak(parts, start, over) orelse over;
            const x = xOf(parts, brk);
            try rows.append(self.alloc, .{ .x0 = row_x0, .x1 = x, .start = start });
            row_x0 = x - indent;
            start = brk;
        };
        try rows.append(self.alloc, .{ .x0 = row_x0, .x1 = textEnd(parts), .start = start });
        var width: f64 = 0;
        for (rows.items) |r| width = @max(width, r.x1 - r.x0);
        // Hints add to the pen without a cluster: those at the line's end
        // reach past the last one.
        const last = parts[parts.len - 1];
        width = @max(width, last.x0 + last.width - row_x0);
        return .{ .rows = try rows.toOwnedSlice(self.alloc), .width = @floatCast(width) };
    }

    fn xOf(parts: []const Part, at: Place) f64 {
        const p = &parts[at.part];
        return p.x0 + p.clusters[at.cluster].x0;
    }

    /// Where the last cluster ends.
    fn textEnd(parts: []const Part) f64 {
        const p = &parts[parts.len - 1];
        return if (p.clusters.len == 0) p.x0 else p.x0 + p.clusters[p.clusters.len - 1].x1;
    }

    /// The first cluster after `start` that has no room on the row, which
    /// begins at `row_x0`.
    fn overflowOf(parts: []const Part, start: Place, row_x0: f64, room: f32) ?Place {
        var from: usize = start.cluster + 1;
        for (parts[start.part..], start.part..) |*p, pi| {
            defer from = 0;
            if (from >= p.clusters.len) continue;
            const edge = row_x0 - p.x0;
            if (p.width <= edge + room) continue;
            const n = firstPast(p, from, edge + room);
            for (p.clusters[n..], n..) |cl, i| {
                if (!cl.blank and cl.x0 > edge) return .{ .part = @intCast(pi), .cluster = @intCast(i) };
            }
        }
        return null;
    }

    /// The first cluster of `p` from `from` on that ends right of `x`. It
    /// looks where that one is when all are as wide: in a line of a megabyte
    /// every other place costs a wait for memory, and there are thousands of
    /// rows.
    fn firstPast(p: *const Part, from: usize, x: f64) usize {
        const all = p.clusters;
        var lo = from;
        var hi = all.len;
        const share = std.math.clamp((x - all[from].x0) / @max(1, p.width - all[from].x0), 0, 1);
        var at = @min(all.len - 1, from + @as(usize, @intFromFloat(share * @as(f64, @floatFromInt(all.len - from)))));
        var step: usize = 1;
        while (lo < hi) : (step *= 2) {
            if (all[at].x1 <= x) {
                lo = at + 1;
                at = @min(lo + step, hi -| 1);
            } else {
                hi = at;
                at = @max(hi -| step, lo);
            }
            if (step > 8) break;
        }
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (all[mid].x1 <= x) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// The last cluster after `start` and up to `over` where a row may start.
    fn lastBreak(parts: []const Part, start: Place, over: Place) ?Place {
        var at = over;
        while (true) {
            const clusters = parts[at.part].clusters;
            while (parts[at.part].breaks and at.cluster < clusters.len and at.after(start)) : (at.cluster -%= 1) {
                if (clusters[at.cluster].may_break) return at;
            }
            if (at.part == start.part) return null;
            at.part -= 1;
            at.cluster = @intCast(parts[at.part].clusters.len -% 1);
        }
    }

    /// How far the rows after the first are moved in: the line's leading
    /// white space, unless that leaves too little room for text (Kate
    /// stops at the same 80 %). None for a line that starts at the right.
    fn wrapIndent(self: *const Layout, parts: []const Part) f64 {
        const ww = self.wrap_width orelse return 0;
        var at: usize = 0;
        for (parts) |*p| for (p.clusters) |cl| {
            if (p.byte + cl.byte_start != at) return 0;
            if (!cl.blank) return if (p.x0 + cl.x0 > ww * 0.8) 0 else p.x0 + cl.x0;
            at = p.byte + cl.byte_end;
        };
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

    const PieceStats = struct { runs: usize, notdef: usize };

    /// A part being shaped.
    const Ink = struct {
        text: []const u8,
        /// Byte of the line that `text` starts at.
        from: u32,
        kinds: ?[]const u8,
        hints: []const LineHint,
        next_hint: usize = 0,
        measure: bool,
        pen: f32 = 0,
        glyphs: std.ArrayList(PlacedGlyph) = .empty,
        clusters: std.ArrayList(Cluster) = .empty,
    };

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
    /// `cluster` is the index of the one they precede, before the merge.
    fn flushHints(self: *Layout, ink: *Ink, upto: u32) !void {
        const hints = ink.hints;
        while (ink.next_hint < hints.len and hints[ink.next_hint].byte <= ink.from + upto) : (ink.next_hint += 1) {
            const h = hints[ink.next_hint];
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
                    if (!ink.measure) try ink.glyphs.append(self.alloc, .{
                        .x = ink.pen + @as(f32, @floatFromInt(sg.x_offset)) / 64.0,
                        .y_offset = @as(f32, @floatFromInt(sg.y_offset)) / 64.0,
                        .glyph = g,
                        .cluster_byte = h.byte - ink.from,
                        .advance = adv,
                        .cluster = @intCast(ink.clusters.items.len),
                        .hint = true,
                    });
                    ink.pen += adv;
                }
            }
        }
    }

    /// Itemize + shape + place one tab-free slice of a bidi run.
    fn emitPiece(self: *Layout, ink: *Ink, piece_start: u32, piece_end: u32, rtl: bool) !PieceStats {
        const alloc = self.alloc;
        const piece = ink.text[piece_start..piece_end];
        const spans: []StyleSpan = if (ink.kinds) |k|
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
                if (!rtl) try self.flushHints(ink, cluster_byte);
                const seg_x0 = ink.pen;
                const cluster_kind: u8 = if (ink.kinds) |kk|
                    (if (cluster_byte < kk.len) kk[cluster_byte] else 0)
                else
                    0;
                while (i < shaped.len and shaped[i].cluster == cluster) : (i += 1) {
                    const sg = shaped[i];
                    if (sg.glyph_id == 0) notdef += 1;
                    if (ink.measure and run.face == .primary) {
                        ink.pen += @as(f32, @floatFromInt(sg.x_advance)) / 64.0;
                        continue;
                    }
                    const g = self.book.glyphFor(run.face, sg.glyph_id) catch continue;
                    // Colour strikes carry an atlas-normalized advance
                    // (the hb advance is in strike units, not cell px).
                    const adv: f32 = if (g.colored)
                        g.advance
                    else
                        @as(f32, @floatFromInt(sg.x_advance)) / 64.0;
                    if (!ink.measure) try ink.glyphs.append(alloc, .{
                        .x = ink.pen + @as(f32, @floatFromInt(sg.x_offset)) / 64.0,
                        .y_offset = @as(f32, @floatFromInt(sg.y_offset)) / 64.0,
                        .glyph = g,
                        .cluster_byte = cluster_byte,
                        .advance = adv,
                        .cluster = @intCast(ink.clusters.items.len),
                        .kind = cluster_kind,
                    });
                    ink.pen += adv;
                }
                try ink.clusters.append(alloc, .{
                    .byte_start = cluster_byte,
                    .byte_end = 0,
                    .x0 = seg_x0,
                    .x1 = ink.pen,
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
        if (byte >= ll.text.len) {
            const last = ll.rows[ll.rows.len - 1];
            return .{ .x = @floatCast(last.x1 - last.x0), .row = @intCast(ll.rows.len - 1) };
        }
        const at = ll.placeOf(byte) orelse return .{ .x = 0, .row = 0 };
        const row = ll.rowOf(at);
        return .{ .x = @floatCast(xOf(ll.parts, at) - ll.rows[row].x0), .row = row };
    }

    /// The first place on a row, and the last one that is shown on it.
    pub fn rowSpan(ll: *const LaidLine, row: u32) struct { start: usize, end: usize } {
        var start: ?usize = null;
        var end: usize = 0;
        var it = ll.spans(row, row + 1);
        while (it.next()) |s| {
            const p = &ll.parts[s.part];
            const on_row = p.clusters[s.from..s.to];
            if (on_row.len == 0) continue;
            // A long line goes from left to right.
            const ends = [2]Cluster{ on_row[0], on_row[on_row.len - 1] };
            const some: []const Cluster = if (ll.long) &ends else on_row;
            for (some) |cl| {
                start = @min(start orelse p.byte + cl.byte_start, p.byte + cl.byte_start);
                end = @max(end, p.byte + cl.byte_start);
            }
        }
        return .{ .start = start orelse 0, .end = if (row + 1 < ll.rows.len) end else ll.text.len };
    }

    /// Midpoint x of the cluster containing `byte` (round-trip anchor
    /// for xToByte). Null when no cluster contains it.
    pub fn byteToX(ll: *const LaidLine, byte: usize) ?CaretPos {
        const at = ll.placeOf(byte) orelse return null;
        const cl = ll.clusterAt(at);
        const row = ll.rowOf(at);
        return .{ .x = @floatCast(ll.parts[at.part].x0 - ll.rows[row].x0 + (cl.x0 + cl.x1) * 0.5), .row = row };
    }

    /// Row-local pixel x -> byte offset (always a grapheme boundary —
    /// clusters are grapheme-merged at build time). x past the row's
    /// last cluster maps to that cluster's byte_end on the line's last
    /// row, and before that cluster on a wrapped one: the place after it
    /// is the start of the next row, and is shown there.
    pub fn xToByte(ll: *const LaidLine, row: u32, x: f32) usize {
        const r = @min(row, ll.rows.len - 1);
        // What is left of x so far: its middle, and its bytes.
        const Left = struct { mid: f64, start: usize, end: usize };
        var left: ?Left = null;
        var it = ll.spans(r, r + 1);
        while (it.next()) |s| {
            const p = &ll.parts[s.part];
            const on_row = p.clusters[s.from..s.to];
            const n = std.sort.partitionPoint(Cluster, on_row, x - s.dx, struct {
                fn before(at: f64, cl: Cluster) bool {
                    return cl.x1 <= at;
                }
            }.before);
            if (n > 0) {
                const cl = on_row[n - 1];
                left = .{ .mid = s.dx + (cl.x0 + cl.x1) * 0.5, .start = p.byte + cl.byte_start, .end = p.byte + cl.byte_end };
            }
            if (n == on_row.len) continue;
            const cl = on_row[n];
            // In a gap, where a hint is, the nearer one.
            if (x < s.dx + cl.x0) if (left) |l| {
                if (x - l.mid <= s.dx + (cl.x0 + cl.x1) * 0.5 - x) return l.start;
            };
            return p.byte + cl.byte_start;
        }
        const l = left orelse return 0;
        return if (r + 1 < ll.rows.len) l.start else l.end;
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
    for (ll.parts[0].clusters) |cl| {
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
    try testing.expect(ll.parts[0].clusters.len > 10);
    var prev_byte: u32 = 0;
    var prev_x: f32 = -1;
    for (ll.parts[0].clusters, 0..) |cl, i| {
        if (i > 0) {
            try testing.expect(cl.byte_start > prev_byte);
            try testing.expect(cl.x0 >= prev_x);
        }
        try testing.expect(cl.byte_end > cl.byte_start);
        prev_byte = cl.byte_start;
        prev_x = cl.x0;
    }
    // byte -> x -> byte round-trips through every cluster.
    for (ll.parts[0].clusters) |cl| {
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
    for (ll.parts[0].clusters) |cl| {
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
    const n1 = ll1.parts[0].clusters.len;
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
    try testing.expect(ll2.parts[0].clusters.len > n1);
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
    var prev_x1: f64 = 0;
    for (ll.rows) |r| {
        try testing.expectApproxEqAbs(prev_x1, r.x0, 0.01);
        prev_x1 = r.x1;
    }
    // Cluster rows are non-decreasing and match their row's x range
    // (whitespace clusters may hang past the width; none exist here).
    var prev_row: u32 = 0;
    for (ll.parts[0].clusters, 0..) |cl, i| {
        const row = ll.rowOf(.{ .cluster = @intCast(i) });
        try testing.expect(row >= prev_row);
        try testing.expect(row < ll.rows.len);
        try testing.expect(cl.x1 - ll.rows[row].x0 <= 80.0 + 0.01);
        prev_row = row;
    }
    // The rows' spans have every glyph once.
    var glyphs: usize = 0;
    var it = ll.spans(0, ll.rows.len);
    while (it.next()) |s| glyphs += ll.parts[s.part].glyphsOf(s.from, s.to).len;
    try testing.expectEqual(ll.parts[0].glyphs.len, glyphs);
}

/// First cluster (in visual order) of wrap row `row`, or null.
fn firstClusterOfRow(ll: *const LaidLine, row: u32) ?Cluster {
    if (row >= ll.rows.len) return null;
    return ll.clusterAt(ll.rows[row].start);
}

test "layout: wrapped rows start under the line's own text" {
    const alloc = testing.allocator;
    var rig = TestRig.open(alloc) orelse return error.SkipZigTest;
    defer rig.close(alloc);
    var doc = try Document.initFromBytes(alloc, "    - one two three four five six seven\n                    deep\n");
    defer doc.deinit();
    const ll0 = try rig.layout.line(&doc, 0);
    const indent = ll0.parts[0].clusters[4].x0;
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
        try testing.expect(ll.rows[row].x1 - ll.rows[row].x0 <= total / 2 + ll.parts[0].clusters[0].x1);
    }
    // White space that fills the width moves nothing in.
    rig.layout.wrap_width = (try rig.layout.line(&doc, 1)).parts[0].clusters[20].x0 * 1.1;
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
    try testing.expect(ll.parts[0].clusters[ll.parts[0].clusters.len - 1].x1 > rig.layout.wrap_width.?);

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
    for (ll.parts[0].clusters, 0..) |cl, i| {
        try testing.expect(cl.x1 - ll.rows[ll.rowOf(.{ .cluster = @intCast(i) })].x0 <= 70.0 + 0.01);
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
    const cjk_w = one.parts[0].clusters[0].x1 - one.parts[0].clusters[0].x0;
    if (cjk_w <= 0.5) return error.SkipZigTest; // no CJK-capable font
    // Room for 4 characters per row.
    rig.layout.wrap_width = cjk_w * 4.0 + 1.0;
    rig.layout.invalidateAll();
    const ll = try rig.layout.line(&doc, 0);
    // Neither one character per row nor a line that never wraps: the
    // scriptless text still fills each row.
    try testing.expectEqual(@as(usize, 3), ll.rows.len);
    var counts = @as([3]usize, @splat(0));
    for (ll.parts[0].clusters, 0..) |cl, i| {
        const row = ll.rowOf(.{ .cluster = @intCast(i) });
        counts[row] += 1;
        try testing.expect(cl.x1 - ll.rows[row].x0 <= rig.layout.wrap_width.? + 0.01);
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
    const plain_clusters = plain.parts[0].clusters.len;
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
    try testing.expectEqual(plain_clusters, hinted.parts[0].clusters.len);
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
    for (plain.parts[0].glyphs) |g| try testing.expectEqual(@as(u8, 0), g.kind);

    // The parse lands at the SAME revision — only its generation can say
    // that the cached line has to be looked at again.
    try hl.parse(&doc);
    const lit = try rig.layout.line(&doc, 0);
    try testing.expect(lit.hl_gen != 0);
    try testing.expectEqual(doc.revision, lit.revision);

    var kw: usize = 0;
    var num: usize = 0;
    for (lit.parts[0].glyphs) |g| {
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
    const n_clusters = plain.parts[0].clusters.len;
    const x_after = Layout.caretPos(plain, 8).x;
    const plain_width = plain.width;
    // `line` hands out its cache entry, which the hinted relayout below
    // frees: copy the clusters out first.
    const plain_clusters = try a.dupe(Cluster, plain.parts[0].clusters);
    defer a.free(plain_clusters);

    // ": i32" before byte 5 (the '=').
    const hints = [_]InlayHint{.{ .offset = 5, .text = ": i32" }};
    rig.layout.hints = &hints;
    rig.layout.hints_gen = 1;
    const hinted = try rig.layout.line(&doc, 0);

    // The document's byte space is untouched: same clusters, same
    // byte ranges, so hit testing and caret movement cannot move.
    try testing.expectEqual(n_clusters, hinted.parts[0].clusters.len);
    for (hinted.parts[0].clusters, plain_clusters) |h, p| {
        try testing.expectEqual(p.byte_start, h.byte_start);
        try testing.expectEqual(p.byte_end, h.byte_end);
    }
    // …but everything at or after the anchor is pushed right.
    try testing.expect(Layout.caretPos(hinted, 8).x > x_after);
    try testing.expect(hinted.width > plain_width);

    // Hint glyphs exist, are tagged, and no x inside the hint resolves
    // to a byte that is not a real document offset.
    var hint_glyphs: usize = 0;
    for (hinted.parts[0].glyphs) |g| {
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
    try testing.expectEqual(@as(usize, 0), ll.parts[0].clusters.len);
    try testing.expectEqual(@as(usize, 1), ll.rows.len);
    try testing.expect(ll.parts[0].glyphs.len > 0);
    for (ll.parts[0].glyphs) |g| {
        try testing.expect(g.hint);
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
    for (ll.parts[0].glyphs) |g| {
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
    for (ll.parts[0].glyphs) |g| {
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
    try testing.expectEqual(@as(usize, 0), ll.parts[0].clusters.len);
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
    for (ll.parts[0].glyphs) |g| try testing.expectEqual(@intFromEnum(syntax.Kind.string), g.kind);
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

/// What a line in parts looks like from outside, against the same text laid
/// out in one go: every place on the same row and at nearly the same x. Two
/// letters are not kerned over a cut, and the cuts of the two may differ.
fn expectAlike(want: *const LaidLine, got: *const LaidLine) !void {
    try testing.expectEqualStrings(want.text, got.text);
    try testing.expectEqual(want.rows.len, got.rows.len);
    for (want.rows, got.rows, 0..) |w, g, i| {
        const from = want.parts[w.start.part].byte + want.clusterAt(w.start).byte_start;
        try testing.expectEqual(from, got.parts[g.start.part].byte + got.clusterAt(g.start).byte_start);
        try testing.expectApproxEqAbs(w.x1 - w.x0, g.x1 - g.x0, 2);
        const span = Layout.rowSpan(want, @intCast(i));
        try testing.expectEqual(span, @as(@TypeOf(span), .{ .start = Layout.rowSpan(got, @intCast(i)).start, .end = Layout.rowSpan(got, @intCast(i)).end }));
    }
    var byte: usize = 0;
    while (byte < want.text.len) : (byte += 97) {
        const w = Layout.caretPos(want, byte);
        const g = Layout.caretPos(got, byte);
        try testing.expectEqual(w.row, g.row);
        try testing.expectApproxEqAbs(w.x, g.x, @as(f32, @floatFromInt(1 + got.parts.len)));
        const in = Layout.byteToX(got, byte) orelse continue;
        const in_want = Layout.byteToX(want, byte).?;
        try testing.expectEqual(Layout.xToByte(want, in_want.row, in_want.x), Layout.xToByte(got, in.row, in.x));
    }
}

test "layout: a very long line is laid out in parts, and a key shapes one of them" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    var i: usize = 0;
    var buf: [96]u8 = undefined;
    while (text.items.len < 3 * Layout.LONG_LINE) : (i += 1)
        try text.appendSlice(a, try std.fmt.bufPrint(&buf, "{{\"n\":{d},\"caf\u{e9}\":\"two words\",\t\"\u{5b57}\u{5b57}\":[1,2]}},", .{i}));
    var doc = try Document.initFromBytes(a, text.items);
    defer doc.deinit();
    for ([_]?f32{ null, 700 }) |width| {
        rig.layout.setWrapWidth(width);
        var ll = try rig.layout.line(&doc, 0);
        try testing.expect(ll.long and ll.parts.len > 10);
        // Edits in the middle, at both ends, across parts, and one that
        // leaves a mark without the letter it stood on.
        const cuts = [_]struct { at: usize, gone: usize, text: []const u8 }{
            .{ .at = doc.rope.len() / 2, .gone = 0, .text = "x" },
            .{ .at = ll.parts[3].byte, .gone = 0, .text = "y" },
            .{ .at = 0, .gone = 1, .text = "" },
            .{ .at = ll.parts[4].byte + 100, .gone = 5000, .text = "one \u{301}two" },
            .{ .at = doc.rope.len() - 5007, .gone = 3, .text = "end" },
            .{ .at = ll.parts[2].byte, .gone = 0, .text = "\u{301}" },
        };
        for (cuts, 0..) |cut, n| {
            errdefer std.debug.print("edit {d}, wrapped at {?d}\n", .{ n, width });
            var at = cut.at;
            while (at > 0 and @import("../editor/structure.zig").byteAt(&doc.rope, at).? & 0xC0 == 0x80) at -= 1;
            const shaped = rig.layout.built_parts;
            try editAt(&doc, at, cut.gone, cut.text);
            ll = try rig.layout.line(&doc, 0);
            try testing.expect(ll.long);
            try testing.expect(rig.layout.built_parts - shaped <= 4);
            var fresh = Layout.init(a, &rig.book);
            defer fresh.deinit();
            fresh.setWrapWidth(width);
            try expectAlike(try fresh.line(&doc, 0), ll);
        }
    }
}

test "layout: the parts of a long line get glyphs and colours when they are shown" {
    const a = testing.allocator;
    const rig = TestRig.open(a) orelse return error.SkipZigTest;
    defer rig.close(a);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    try text.append(a, '[');
    while (text.items.len < 20 * Layout.LONG_LINE) try text.appendSlice(a, "{\"name\":\"words\",\"on\":true},");
    try text.appendSlice(a, "0]");
    var doc = try Document.initFromBytes(a, text.items);
    defer doc.deinit();
    var hl = try syntax.Highlighter.init(a, .json);
    defer hl.deinit();
    hl.attach(&doc);
    try hl.parse(&doc);
    rig.layout.hl = &hl;
    var ll = try rig.layout.line(&doc, 0);
    try testing.expect(ll.parts[7].bare);
    const p = try rig.layout.shown(&doc, ll, 7);
    try testing.expect(p.glyphs.len > 1000);
    const gone = std.mem.indexOf(u8, ll.text[p.byte..], "true").?;
    var seen: usize = 0;
    for (p.glyphs) |g| if (g.cluster_byte >= gone and g.cluster_byte < gone + 4) {
        try testing.expect(g.kind != 0);
        seen += 1;
    };
    try testing.expectEqual(@as(usize, 4), seen);
    // Out of sight for some frames: the glyphs go, the places stay.
    for (0..4) |_| {
        rig.layout.frame();
        ll = try rig.layout.line(&doc, 0);
        _ = try rig.layout.shown(&doc, ll, 9);
    }
    try testing.expect(ll.parts[7].bare and !ll.parts[9].bare);
    // A letter from right to left asks for the whole line at once.
    try editAt(&doc, 100, 0, "\u{5d0}\u{5d1}");
    ll = try rig.layout.line(&doc, 0);
    try testing.expect(!ll.long and ll.parts.len == 1);
    try editAt(&doc, 100, 4, "");
    try testing.expect((try rig.layout.line(&doc, 0)).long);
}
