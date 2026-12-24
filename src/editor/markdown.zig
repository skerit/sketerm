//! Markdown for the editor, read by hand and line by line: what a line
//! is follows from its text and a sixteen-byte state, so a key in a
//! 500 KB note re-reads one line and colours are made for the lines on
//! screen only. (The Tree-sitter grammar this replaces needed 140 ms and
//! 23 MB for such a note and up to 70 ms after each key.)
//!
//! `Blocks` keeps one `Line` per line and is brought up to date by
//! `sync`; `paint` colours a byte range, folds and headings read the
//! stored lines.
//!
//! The rules are CommonMark's with tables and strikethrough, and
//! deliberately not its corners: a line that is only a custom tag
//! (`<handoff>`) does not swallow the Markdown after it, a fence in a
//! list survives lines indented less than the list, a rule right below a
//! long paragraph is a rule, and one `-` or `=` below any paragraph is
//! not a heading yet, or every list would flash as one while it is typed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Rope = @import("rope.zig").Rope;
const tr = @import("transaction.zig");
const structure = @import("structure.zig");
const FoldRegion = structure.FoldRegion;
const Kind = @import("kind.zig").Kind;

// ======================================================================
// Lines
// ======================================================================

pub const Tag = enum(u4) {
    blank,
    text,
    heading,
    /// The `===` or `---` below a heading's text.
    underline,
    rule,
    fence_open,
    fence_close,
    code,
    indented,
    html,
    /// A line that is one tag and nothing else; `level` says which.
    tag,
    table_head,
    table_delim,
    table_row,
    meta,
};

pub const Class = packed struct(u8) {
    tag: Tag = .blank,
    /// Heading level; for `.tag` one of `TAG_*`.
    level: u3 = 0,
    /// Carries on the paragraph of the line above.
    cont: bool = false,
};

const TAG_OPEN: u3 = 1;
const TAG_CLOSE: u3 = 2;

const Block = enum(u8) { none, para, fence, html, meta, table_head, table };

/// What the lines above leave open.
pub const State = extern struct {
    block: Block = .none,
    /// Fence: its character and length. HTML: how the block ends, in `b`.
    /// Paragraph: `a` is 1 once it is too long to be a heading's text.
    a: u8 = 0,
    b: u8 = 0,
    /// Open containers, outermost first: a quote, or the columns a list
    /// item's content is indented by.
    n: u8 = 0,
    conts: [MAX_CONTS]u8 = @splat(0),

    const MAX_CONTS = 10;
    const QUOTE: u8 = 0xFF;

    fn eql(x: State, y: State) bool {
        return std.mem.eql(u8, std.mem.asBytes(&x), std.mem.asBytes(&y));
    }

    fn push(self: *State, c: u8) void {
        if (self.n == MAX_CONTS) return;
        self.conts[self.n] = c;
        self.n += 1;
    }

    /// Unused slots are zeroed, or equal states would compare different.
    fn truncate(self: *State, n: u8) void {
        @memset(self.conts[n..], 0);
        self.n = n;
    }

    fn quoted(self: *const State) bool {
        return std.mem.indexOfScalar(u8, self.conts[0..self.n], QUOTE) != null;
    }
};

pub const Line = extern struct {
    /// At the START of the line.
    before: State = .{},
    class: Class = .{},
    /// How many of `before`'s containers the line is still in.
    kept: u8 = 0,
};

/// Everything one line's text says, for painting it.
const Info = struct {
    class: Class = .{},
    after: State = .{},
    kept: u8 = 0,
    /// First byte after every marker.
    content: usize = 0,
    marks: [MAX_MARKS][2]u32 = undefined,
    n_marks: usize = 0,

    const MAX_MARKS = 16;

    fn mark(self: *Info, s: usize, e: usize) void {
        if (self.n_marks == MAX_MARKS) return;
        self.marks[self.n_marks] = .{ @intCast(s), @intCast(e) };
        self.n_marks += 1;
    }

    fn as(self: *Info, tag: Tag, after: State) Info {
        self.class.tag = tag;
        self.after = after;
        return self.*;
    }
};

const Indent = struct { cols: usize, at: usize };

const Cursor = struct {
    t: []const u8,
    i: usize = 0,
    col: usize = 0,

    fn width(self: Cursor, ch: u8, col: usize) usize {
        _ = self;
        return if (ch == '\t') 4 - col % 4 else 1;
    }

    fn indent(self: Cursor) Indent {
        var i = self.i;
        var col = self.col;
        while (i < self.t.len and (self.t[i] == ' ' or self.t[i] == '\t')) : (i += 1)
            col += self.width(self.t[i], col);
        return .{ .cols = col - self.col, .at = i };
    }

    /// Past up to `n` columns of blanks; a tab goes as a whole.
    fn skip(self: *Cursor, n: usize) void {
        var left = n;
        while (left > 0 and self.i < self.t.len and (self.t[self.i] == ' ' or self.t[self.i] == '\t')) {
            const w = self.width(self.t[self.i], self.col);
            self.i += 1;
            self.col += w;
            left -|= w;
        }
    }

    fn to(self: *Cursor, ind: Indent, more: usize) void {
        self.col += ind.cols + more;
        self.i = ind.at + more;
    }
};

fn isBlank(t: []const u8) bool {
    return std.mem.indexOfNone(u8, t, " \t\r") == null;
}

fn runLen(t: []const u8, ch: u8) usize {
    var n: usize = 0;
    while (n < t.len and t[n] == ch) n += 1;
    return n;
}

/// A line longer than this is no heading, whatever is drawn below it.
const TITLE_MAX = 120;

/// How an HTML block ends, `State.b`.
const HtmlEnd = enum(u8) { raw = 1, comment, pi, decl, cdata, block, custom };

fn scanLine(before: State, t: []const u8, next: ?[]const u8, first: bool) Info {
    var info = Info{};
    var cur = Cursor{ .t = t };

    while (info.kept < before.n) : (info.kept += 1) {
        const ind = cur.indent();
        const c = before.conts[info.kept];
        if (c == State.QUOTE) {
            if (ind.cols > 3 or ind.at >= t.len or t[ind.at] != '>') break;
            info.mark(ind.at, ind.at + 1);
            cur.to(ind, 1);
            cur.skip(@min(1, cur.indent().cols));
        } else {
            if (ind.at >= t.len) continue;
            if (ind.cols < c) break;
            cur.skip(c);
        }
    }
    const all = info.kept == before.n;
    info.content = cur.i;

    switch (before.block) {
        .fence => {
            const lost = std.mem.indexOfScalar(u8, before.conts[info.kept..before.n], State.QUOTE) != null;
            if (!lost) {
                info.kept = before.n;
                const rest = t[cur.indent().at..];
                const n = runLen(rest, before.a);
                if (n >= before.b and isBlank(rest[n..])) {
                    var after = before;
                    after.block = .none;
                    after.a = 0;
                    after.b = 0;
                    return info.as(.fence_close, after);
                }
                return info.as(.code, before);
            }
        },
        .meta => {
            var after = before;
            if (std.mem.eql(u8, std.mem.trimEnd(u8, t, " \t\r"), "---") or std.mem.eql(u8, t, "...")) after.block = .none;
            return info.as(.meta, after);
        },
        .html => if (all) {
            const end: HtmlEnd = @enumFromInt(before.b);
            const rest = t[cur.i..];
            var after = before;
            if (@intFromEnum(end) < @intFromEnum(HtmlEnd.block)) {
                if (htmlEnds(end, rest)) {
                    after.block = .none;
                    after.b = 0;
                }
                return info.as(.html, after);
            }
            // Markup goes on until a blank line. Under a custom tag only
            // what is indented can be markup, the rest is Markdown.
            const ind = cur.indent();
            if (ind.at < t.len) {
                const inner = t[ind.at..];
                if (ind.cols >= 4) return info.as(.html, after);
                if (end == .block and tagLine(inner) == null and !opensMarkdown(inner)) return info.as(.html, after);
            }
        },
        .table_head => if (all) {
            var after = before;
            after.block = .table;
            return info.as(.table_delim, after);
        },
        else => {},
    }

    var st = before;
    st.truncate(info.kept);
    st.block = .none;
    st.a = 0;
    st.b = 0;
    if (isBlank(t[cur.i..])) return info.as(.blank, st);

    if (first and std.mem.eql(u8, std.mem.trimEnd(u8, t, " \t\r"), "---")) {
        if (next) |nx| if (looksLikeKey(nx)) {
            st.block = .meta;
            return info.as(.meta, st);
        };
    }

    // Whether a paragraph is open right here, and whether a plain line
    // would carry it on although its containers ended.
    var para = all and before.block == .para;
    var lazy = before.block == .para;
    var table = all and before.block == .table;

    while (true) {
        const ind = cur.indent();
        info.content = ind.at;
        const rest = t[ind.at..];
        if (rest.len == 0) break;
        if (ind.cols >= 4) {
            if (lazy) break;
            cur.skip(4);
            info.content = cur.i;
            return info.as(.indented, st);
        }
        switch (rest[0]) {
            '>' => {
                info.mark(ind.at, ind.at + 1);
                cur.to(ind, 1);
                cur.skip(@min(1, cur.indent().cols));
                st.push(State.QUOTE);
                para = false;
                lazy = false;
                table = false;
                continue;
            },
            '#' => {
                const n = runLen(rest, '#');
                if (n <= 6 and (n == rest.len or rest[n] == ' ' or rest[n] == '\t')) {
                    info.mark(ind.at, ind.at + n);
                    info.content = ind.at + n;
                    info.class.level = @intCast(n);
                    return info.as(.heading, st);
                }
            },
            '`', '~' => |ch| {
                const n = runLen(rest, ch);
                if (n >= 3 and (ch == '~' or std.mem.indexOfScalar(u8, rest[n..], '`') == null)) {
                    info.mark(ind.at, ind.at + n);
                    info.content = ind.at + n;
                    st.block = .fence;
                    st.a = ch;
                    st.b = @intCast(@min(n, 255));
                    return info.as(.fence_open, st);
                }
            },
            '<' => {
                if (htmlStart(rest)) |end| {
                    if (@intFromEnum(end) >= @intFromEnum(HtmlEnd.block) or !htmlEnds(end, rest[1..])) {
                        st.block = .html;
                        st.b = @intFromEnum(end);
                    }
                    if (tagLine(rest)) |level| {
                        info.class.level = level;
                        return info.as(.tag, st);
                    }
                    if (end != .custom) return info.as(.html, st);
                    st.block = .none;
                    st.b = 0;
                }
            },
            '=', '-', '_', '*', '+' => |ch| {
                if ((ch == '=' or ch == '-') and para and before.a == 0) {
                    const n = runLen(rest, ch);
                    if (n >= 2 and isBlank(rest[n..])) {
                        info.class.level = if (ch == '=') 1 else 2;
                        info.class.cont = true;
                        return info.as(.underline, st);
                    }
                }
                if (ch != '=' and ch != '+' and isRule(rest, ch)) return info.as(.rule, st);
                if (ch != '=' and ch != '_' and (rest.len == 1 or rest[1] == ' ' or rest[1] == '\t')) {
                    if (!(para and isBlank(rest[1..]))) {
                        openItem(&info, &cur, &st, ind, 1);
                        para = false;
                        lazy = false;
                        table = false;
                        continue;
                    }
                }
            },
            '0'...'9' => {
                var n: usize = 0;
                while (n < rest.len and n < 9 and std.ascii.isDigit(rest[n])) n += 1;
                if (n < rest.len and (rest[n] == '.' or rest[n] == ')') and
                    (n + 1 == rest.len or rest[n + 1] == ' ' or rest[n + 1] == '\t'))
                {
                    if (!para or (!isBlank(rest[n + 1 ..]) and n == 1 and rest[0] == '1')) {
                        openItem(&info, &cur, &st, ind, n + 1);
                        para = false;
                        lazy = false;
                        table = false;
                        continue;
                    }
                }
            },
            else => {},
        }
        if (table) {
            st.block = .table;
            return info.as(.table_row, st);
        }
        if (std.mem.indexOfScalar(u8, rest, '|') != null) {
            if (next) |nx| if (isDelimiterRow(nx, countCells(rest))) {
                st.block = .table_head;
                return info.as(.table_head, st);
            };
        }
        break;
    }

    if (lazy and !para) {
        // Only reached with every container of the paragraph gone from the
        // line and none opened: it still belongs to that paragraph.
        info.kept = before.n;
        info.class.cont = true;
        return info.as(.text, before);
    }
    info.class.cont = para;
    // An empty list item holds no paragraph yet.
    if (info.content < t.len) {
        st.block = .para;
        st.a = if (para) before.a else 0;
        if (t.len - info.content > TITLE_MAX) st.a = 1;
    }
    return info.as(.text, st);
}

/// A list item's marker, its task box and the column its content sits at.
fn openItem(info: *Info, cur: *Cursor, st: *State, ind: Indent, marker: usize) void {
    const t = cur.t;
    info.mark(ind.at, ind.at + marker);
    cur.to(ind, marker);
    const after = cur.indent();
    const gap = if (after.at >= t.len or after.cols > 4) @min(1, after.cols) else after.cols;
    cur.skip(gap);
    st.push(@intCast(@min(ind.cols + marker + @max(1, gap), 200)));
    const rest = t[cur.i..];
    if (rest.len >= 3 and rest[0] == '[' and rest[2] == ']' and
        std.mem.indexOfScalar(u8, " xX", rest[1]) != null and (rest.len == 3 or rest[3] == ' '))
    {
        info.mark(cur.i, cur.i + 3);
        cur.i += 3;
        cur.col += 3;
        cur.skip(1);
    }
}

fn isRule(t: []const u8, ch: u8) bool {
    var n: usize = 0;
    for (t) |b| {
        if (b == ch) n += 1 else if (b != ' ' and b != '\t' and b != '\r') return false;
    }
    return n >= 3;
}

/// Whether a line under a block-level tag is plainly Markdown.
fn opensMarkdown(t: []const u8) bool {
    const n = runLen(t, '#');
    if (n > 0 and n <= 6 and n < t.len and t[n] == ' ') return true;
    return runLen(t, '`') >= 3 or runLen(t, '~') >= 3;
}

fn looksLikeKey(t: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, t, ':') orelse return false;
    if (colon == 0) return false;
    for (t[0..colon]) |b| {
        if (!std.ascii.isAlphanumeric(b) and b != '_' and b != '-' and b != ' ' and b != '.') return false;
    }
    return colon + 1 == t.len or t[colon + 1] == ' ' or t[colon + 1] == '\r';
}

fn countCells(t: []const u8) usize {
    const s = std.mem.trim(u8, t, " \t\r");
    var n: usize = 1;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\') i += 1 else if (s[i] == '|' and i > 0 and i + 1 < s.len) n += 1;
    }
    return n;
}

fn isDelimiterRow(line: []const u8, cells: usize) bool {
    const t = std.mem.trimStart(u8, line, " \t>");
    var dashes = false;
    for (t) |b| switch (b) {
        '-' => dashes = true,
        '|', ':', ' ', '\t', '\r' => {},
        else => return false,
    };
    return dashes and std.mem.indexOfScalar(u8, t, '|') != null and countCells(t) == cells;
}

// ---- HTML blocks ------------------------------------------------------

const RAW_TAGS = [_][]const u8{ "script", "pre", "style", "textarea" };
const BLOCK_TAGS = [_][]const u8{
    "address",  "article",    "aside",   "blockquote", "body",   "caption", "center",   "col",
    "colgroup", "dd",         "details", "dialog",     "dir",    "div",     "dl",       "dt",
    "fieldset", "figcaption", "figure",  "footer",     "form",   "frame",   "frameset", "h1",
    "h2",       "h3",         "h4",      "h5",         "h6",     "head",    "header",   "hr",
    "html",     "iframe",     "legend",  "li",         "link",   "main",    "menu",     "menuitem",
    "nav",      "noframes",   "ol",      "optgroup",   "option", "p",       "param",    "search",
    "section",  "summary",    "table",   "tbody",      "td",     "tfoot",   "th",       "thead",
    "title",    "tr",         "track",   "ul",
};

fn nameIn(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.ascii.eqlIgnoreCase(n, name)) return true;
    return false;
}

fn htmlStart(t: []const u8) ?HtmlEnd {
    if (std.mem.startsWith(u8, t, "<!--")) return .comment;
    if (std.mem.startsWith(u8, t, "<?")) return .pi;
    if (std.mem.startsWith(u8, t, "<![CDATA[")) return .cdata;
    if (t.len > 2 and t[1] == '!' and std.ascii.isAlphabetic(t[2])) return .decl;
    const name = tagName(t) orelse return null;
    if (t[1] != '/' and nameIn(&RAW_TAGS, name)) return .raw;
    return if (nameIn(&BLOCK_TAGS, name)) .block else .custom;
}

fn htmlEnds(end: HtmlEnd, t: []const u8) bool {
    return switch (end) {
        .raw => for (RAW_TAGS) |n| {
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, t, from, "</")) |at| : (from = at + 2) {
                if (std.ascii.startsWithIgnoreCase(t[at + 2 ..], n)) break;
            } else continue;
            break true;
        } else false,
        .comment => std.mem.indexOf(u8, t, "-->") != null,
        .pi => std.mem.indexOf(u8, t, "?>") != null,
        .decl => std.mem.indexOfScalar(u8, t, '>') != null,
        .cdata => std.mem.indexOf(u8, t, "]]>") != null,
        .block, .custom => false,
    };
}

/// The name in `<name ...` or `</name>`; null when `t` opens an address
/// (`<https://...>`) or no tag at all.
fn tagName(t: []const u8) ?[]const u8 {
    if (t.len < 2 or t[0] != '<') return null;
    const s: usize = if (t[1] == '/') 2 else 1;
    if (s >= t.len or !std.ascii.isAlphabetic(t[s])) return null;
    var e = s;
    while (e < t.len and (std.ascii.isAlphanumeric(t[e]) or std.mem.indexOfScalar(u8, "-_:.", t[e]) != null)) e += 1;
    if (e < t.len) switch (t[e]) {
        ' ', '\t', '\r', '\n', '>' => {},
        '/' => if (t[e - 1] == ':') return null,
        else => return null,
    };
    return t[s..e];
}

/// `TAG_OPEN`, `TAG_CLOSE` or 0 (closed at once) when the line is one tag
/// and nothing else.
fn tagLine(t: []const u8) ?u3 {
    _ = tagName(t) orelse return null;
    const e = tagEnd(t) orelse return null;
    if (!isBlank(t[e..])) return null;
    if (t[1] == '/') return TAG_CLOSE;
    return if (t[e - 2] == '/') 0 else TAG_OPEN;
}

/// One past the `>` of the tag at `t[0]`, quotes respected.
fn tagEnd(t: []const u8) ?usize {
    var quote: u8 = 0;
    for (t[1..], 1..) |b, i| {
        if (quote != 0) {
            if (b == quote) quote = 0;
        } else switch (b) {
            '"', '\'' => quote = b,
            '>' => return i + 1,
            '<' => return null,
            else => {},
        }
    }
    return null;
}

// ======================================================================
// The document's lines, kept current
// ======================================================================

/// The rope's text from an offset on, a line at a time.
const Reader = struct {
    alloc: Allocator,
    it: Rope.RangeIter,
    buf: *std.ArrayList(u8),
    at: usize = 0,
    /// End of the current line in `buf`, its newline excluded.
    end: usize = 0,
    ended: bool = false,

    fn init(alloc: Allocator, rope: *const Rope, from: usize, buf: *std.ArrayList(u8)) Reader {
        buf.clearRetainingCapacity();
        return .{ .alloc = alloc, .it = rope.iterateRange(from, rope.len()), .buf = buf };
    }

    fn lineEnd(self: *Reader, from: usize) !usize {
        var probe = from;
        while (true) {
            if (std.mem.indexOfScalarPos(u8, self.buf.items, probe, '\n')) |e| return e;
            probe = self.buf.items.len;
            if (self.ended) return probe;
            if (self.it.next()) |chunk| try self.buf.appendSlice(self.alloc, chunk) else self.ended = true;
        }
    }

    const Pair = struct { line: []const u8, next: ?[]const u8 };

    /// The line `advance` stands on and the one below it; both are valid
    /// until the next call.
    fn pair(self: *Reader) !Pair {
        if (self.at > 64 * 1024) {
            const left = self.buf.items.len - self.at;
            std.mem.copyForwards(u8, self.buf.items[0..left], self.buf.items[self.at..]);
            self.buf.shrinkRetainingCapacity(left);
            self.at = 0;
        }
        const e = try self.lineEnd(self.at);
        self.end = e;
        const last = e == self.buf.items.len;
        const e2 = if (last) e else try self.lineEnd(e + 1);
        return .{
            .line = self.buf.items[self.at..e],
            .next = if (last) null else self.buf.items[e + 1 .. e2],
        };
    }

    fn advance(self: *Reader) void {
        self.at = @min(self.end + 1, self.buf.items.len);
    }
};

/// Colours the text of a fenced block in the language its opening line
/// names; `kinds` comes in filled with the plain code colour.
pub const CodeHook = struct {
    ctx: *anyopaque,
    paint: *const fn (ctx: *anyopaque, lang: []const u8, text: []const u8, kinds: []u8) void,
};

pub const Blocks = struct {
    alloc: Allocator,
    lines: std.ArrayList(Line) = .empty,
    /// Lines whose text changed since the last `sync`, both included; the
    /// whole document when `all`.
    from: usize = 0,
    to: usize = 0,
    dirty: bool = true,
    all: bool = true,
    /// Lines the last `sync` read, for tests and benchmarks.
    scanned: usize = 0,
    buf: std.ArrayList(u8) = .empty,
    inl: Inline = .{},

    /// Above this many edits in one transaction the document is read again:
    /// each edit moves the lines below it.
    const MANY_EDITS = 64;
    /// How far above the first visible line a paragraph or a code block is
    /// followed to its start.
    const REACH_LINES = 400;
    const REACH_BYTES = 32 * 1024;

    pub fn init(alloc: Allocator) Blocks {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Blocks) void {
        self.lines.deinit(self.alloc);
        self.buf.deinit(self.alloc);
        self.inl.deinit(self.alloc);
    }

    pub fn reset(self: *Blocks) void {
        self.dirty = true;
        self.all = true;
    }

    /// `rope` still holds the text from before `edits`.
    pub fn noteEdits(self: *Blocks, rope: *const Rope, edits: []const tr.Edit) void {
        if (edits.len == 0 or self.all) return;
        if (edits.len > MANY_EDITS or self.lines.items.len != rope.lineCount()) return self.reset();
        if (!self.dirty) {
            self.dirty = true;
            self.from = std.math.maxInt(usize);
            self.to = 0;
        }
        var i = edits.len;
        while (i > 0) {
            i -= 1;
            const e = edits[i];
            const line = rope.newlinesBefore(e.offset);
            const gone = rope.newlinesBefore(e.offset + e.deleted_len) - line;
            const come = std.mem.count(u8, e.inserted, "\n");
            if (gone > come) {
                self.lines.replaceRangeAssumeCapacity(line + 1, gone - come, &.{});
            } else if (come > gone) {
                const slot = self.lines.addManyAt(self.alloc, line + 1, come - gone) catch return self.reset();
                @memset(slot, .{});
            }
            self.from = @min(self.from, line);
            self.to = if (self.to > line + gone) self.to - gone + come else @max(self.to, line + come);
        }
    }

    /// Bring the lines up to date with `rope`.
    pub fn sync(self: *Blocks, rope: *const Rope) Allocator.Error!void {
        if (!self.dirty) return;
        const n = rope.lineCount();
        if (self.all) {
            try self.lines.resize(self.alloc, n);
            self.from = 0;
            self.to = n - 1;
        }
        std.debug.assert(self.lines.items.len == n);
        const lines = self.lines.items;
        // One line up: a table's first row is told by the row below it.
        var i = @min(self.from, n - 1) -| 1;
        var st: State = if (i == 0) .{} else lines[i].before;
        var rd = Reader.init(self.alloc, rope, rope.lineToOffset(i), &self.buf);
        self.scanned = 0;
        while (i < n) : (i += 1) {
            if (i > self.to and lines[i].before.eql(st)) break;
            const p = try rd.pair();
            const info = scanLine(st, p.line, p.next, i == 0);
            lines[i] = .{ .before = st, .class = info.class, .kept = info.kept };
            st = info.after;
            rd.advance();
            self.scanned += 1;
        }
        self.dirty = false;
        self.all = false;
        if (self.buf.capacity > 256 * 1024) self.buf.clearAndFree(self.alloc);
    }

    // ---- structure ----------------------------------------------------

    /// The heading whose text ends on `line`, if any.
    pub fn headingLevel(self: *const Blocks, line: usize) ?u3 {
        const cl = self.lines.items[line].class;
        if (cl.tag == .heading) return cl.level;
        if (line + 1 < self.lines.items.len) {
            const below = self.lines.items[line + 1].class;
            if (below.tag == .underline) return below.level;
        }
        return null;
    }

    /// First line of the paragraph `line` carries on.
    pub fn paragraphStart(self: *const Blocks, line: usize) usize {
        var i = line;
        while (i > 0 and self.lines.items[i].class.cont) i -= 1;
        return i;
    }

    /// Last line before `end` that is not blank, at least `from`.
    fn trimBlank(self: *const Blocks, from: usize, end: usize) usize {
        var e = end;
        while (e > from and self.lines.items[e].class.tag == .blank) e -= 1;
        return e;
    }

    pub fn foldAt(self: *const Blocks, rope: *const Rope, line: usize) ?FoldRegion {
        const lines = self.lines.items;
        if (line >= lines.len) return null;
        const l = lines[line];
        const end: usize = blk: {
            if (self.headingLevel(line)) |level| {
                var e = line + 1;
                while (e < lines.len) : (e += 1) {
                    if (e > line + 1 or l.class.tag == .heading) {
                        if (self.headingLevel(e)) |lv| if (lv <= level) break;
                    }
                }
                break :blk self.trimBlank(line, e - 1);
            }
            switch (l.class.tag) {
                .fence_open => {
                    var e = line + 1;
                    while (e < lines.len and lines[e].class.tag == .code) e += 1;
                    if (e < lines.len and lines[e].class.tag == .fence_close) break :blk e;
                    break :blk e - 1;
                },
                .meta, .html, .table_head => {
                    if (line > 0 and lines[line - 1].class.tag == l.class.tag) return null;
                    var e = line + 1;
                    while (e < lines.len) : (e += 1) switch (lines[e].class.tag) {
                        .meta, .html, .table_delim, .table_row => {},
                        else => break,
                    };
                    break :blk e - 1;
                },
                .tag => if (l.class.level == TAG_OPEN) {
                    if (self.closingTag(rope, line)) |e| break :blk e -| 1;
                },
                else => {},
            }
            // A line that opens a list item or a quote heads what is in it.
            const after = if (line + 1 < lines.len) lines[line + 1].before else return null;
            if (after.n <= l.kept) return null;
            var e = line + 1;
            while (e < lines.len and lines[e].kept > l.kept) e += 1;
            break :blk self.trimBlank(line, e - 1);
        };
        return if (end > line) .{ .start_line = line, .end_line = end } else null;
    }

    fn closingTag(self: *const Blocks, rope: *const Rope, line: usize) ?usize {
        var name_buf: [64]u8 = undefined;
        const name = tagNameOf(rope, line, &name_buf) orelse return null;
        var depth: usize = 0;
        for (self.lines.items[line..], line..) |l, i| {
            if (l.class.tag != .tag or l.class.level == 0) continue;
            var other: [64]u8 = undefined;
            if (!std.mem.eql(u8, tagNameOf(rope, i, &other) orelse continue, name)) continue;
            if (l.class.level == TAG_OPEN) depth += 1 else depth -= 1;
            if (depth == 0) return i;
        }
        return null;
    }

    fn tagNameOf(rope: *const Rope, line: usize, out: []u8) ?[]const u8 {
        var head: [160]u8 = undefined;
        const from = rope.lineToOffset(line);
        const t = readInto(rope, from, @min(rope.len(), from + head.len), &head);
        const at = std.mem.indexOfScalar(u8, t, '<') orelse return null;
        const name = tagName(t[at..]) orelse return null;
        if (name.len > out.len) return null;
        @memcpy(out[0..name.len], name);
        return out[0..name.len];
    }

    /// The innermost fold around `line` that starts on another line.
    pub fn foldAround(self: *const Blocks, rope: *const Rope, line: usize) ?FoldRegion {
        var i = @min(line, self.lines.items.len);
        while (i > 0) {
            i -= 1;
            if (self.foldAt(rope, i)) |r| {
                if (r.end_line >= line) return r;
            }
        }
        return null;
    }

    /// Smallest block strictly around [start, end): the paragraph, the
    /// fold it is in, the next one, the document.
    pub fn expand(self: *const Blocks, rope: *const Rope, start: usize, end: usize) ?structure.Range {
        const lines = self.lines.items;
        const first = rope.newlinesBefore(start);
        var a = self.paragraphStart(first);
        var b = first;
        while (b + 1 < lines.len and lines[b + 1].class.cont) b += 1;
        while (true) {
            const lo = if (a == first and b == first) firstNonBlank(rope, a) else rope.lineToOffset(a);
            const hi = if (b + 1 < lines.len) rope.lineToOffset(b + 1) - 1 else rope.len();
            if (lo <= start and hi >= end and (lo < start or hi > end)) return .{ .start = lo, .end = hi };
            if (a == b) if (self.foldAt(rope, a)) |r| {
                b = r.end_line;
                continue;
            };
            const r = self.foldAround(rope, a) orelse break;
            a = r.start_line;
            b = r.end_line;
        }
        if (start == 0 and end == rope.len()) return null;
        return .{ .start = 0, .end = rope.len() };
    }

    /// The bracket that goes with the one at `offset`, inside the same
    /// paragraph or code block: prose is full of lone ones.
    pub fn bracketAt(self: *const Blocks, rope: *const Rope, offset: usize) ?structure.BracketPair {
        const pair = structure.scanMatch(rope, offset) orelse return null;
        const lines = self.lines.items;
        const a = rope.newlinesBefore(pair.open.start);
        const b = rope.newlinesBefore(pair.close.start);
        for (lines[a + 1 .. b + 1]) |l| {
            if (!l.class.cont and !(l.class.tag == .code and lines[a].class.tag == .code)) return null;
        }
        return pair;
    }

    // ---- colours ------------------------------------------------------

    /// One kind byte per byte of [start, start + out.len).
    pub fn paint(self: *Blocks, rope: *const Rope, start: usize, out: []u8, hook: ?CodeHook) Allocator.Error!void {
        @memset(out, 0);
        if (out.len == 0) return;
        const lines = self.lines.items;
        const end = start + out.len;
        var first = rope.newlinesBefore(start);
        const first_off = rope.lineToOffset(first);
        const top = first -| REACH_LINES;
        while (first > top and first_off - rope.lineToOffset(first) < REACH_BYTES) {
            const cl = lines[first].class;
            if (!cl.cont and !(hook != null and (cl.tag == .code or cl.tag == .fence_close))) break;
            first -= 1;
        }

        var job = Paint{
            .blocks = self,
            .origin = start,
            .out = out,
            .hook = hook,
            .at = rope.lineToOffset(first),
        };
        var rd = Reader.init(self.alloc, rope, job.at, &self.buf);
        self.inl.clear();
        var i = first;
        while (i < lines.len) : (i += 1) {
            const cl = lines[i].class;
            if (job.at >= end) {
                // What began on screen is read to its end, for the words
                // that close below it.
                const more = cl.cont or (hook != null and job.lang.len > 0 and cl.tag == .code);
                if (!more or job.at - end > REACH_BYTES) break;
            }
            const p = try rd.pair();
            const info = scanLine(lines[i].before, p.line, p.next, i == 0);
            try job.line(info, p.line);
            job.at += p.line.len + 1;
            rd.advance();
        }
        try job.flush(.none);
    }

    // ---- the words at a place -----------------------------------------

    /// Read the paragraph, heading or table cell around `offset` into `inl`.
    /// @return false in code and wherever else no words are.
    fn readAround(self: *Blocks, rope: *const Rope, offset: usize) Allocator.Error!bool {
        const here = rope.newlinesBefore(offset);
        const lines = self.lines.items;
        var i = here;
        switch (lines[here].class.tag) {
            .text => i = self.paragraphStart(here),
            .heading, .table_head, .table_row => {},
            else => return false,
        }
        var at = rope.lineToOffset(i);
        var rd = Reader.init(self.alloc, rope, at, &self.buf);
        self.inl.clear();
        while (true) {
            const p = try rd.pair();
            const info = scanLine(lines[i].before, p.line, p.next, i == 0);
            const text = p.line[@min(info.content, p.line.len)..];
            const start = at + info.content;
            if (info.class.tag == .table_head or info.class.tag == .table_row) {
                const cell = cellAround(text, @min(offset -| start, text.len));
                try self.inl.add(self.alloc, start + cell[0], text[cell[0]..cell[1]]);
                break;
            }
            try self.inl.add(self.alloc, start, text);
            at += p.line.len + 1;
            i += 1;
            if (i >= lines.len or !lines[i].class.cont or lines[i].class.tag != .text) break;
            rd.advance();
        }
        try self.inl.run(self.alloc, .none);
        return true;
    }

    /// The narrowest run of `kind` that holds all of [from, to).
    pub fn markedAround(self: *Blocks, rope: *const Rope, from: usize, to: usize, kind: Kind) Allocator.Error!?Marked {
        if (!try self.readAround(rope, from)) return null;
        var best: ?Marked = null;
        for (self.inl.spans.items) |sp| {
            const m = self.inl.marked(sp);
            if (sp.kind != kind or m.from > from or m.to < to) continue;
            if (best == null or m.to - m.from < best.?.to - best.?.from) best = m;
        }
        return best;
    }

    /// Add every run of `kind` inside [from, to), one paragraph, to `out`.
    pub fn markedWithin(self: *Blocks, alloc: Allocator, rope: *const Rope, from: usize, to: usize, kind: Kind, out: *std.ArrayList(Marked)) Allocator.Error!void {
        if (!try self.readAround(rope, from)) return;
        const n = markLen(kind);
        for (self.inl.spans.items) |sp| {
            const m = self.inl.marked(sp);
            if (sp.kind == kind and m.from >= from + n and m.to + n <= to) try out.append(alloc, m);
        }
    }

    pub fn linkAt(self: *Blocks, rope: *const Rope, offset: usize) Allocator.Error!?Link {
        if (!try self.readAround(rope, offset)) return null;
        for (self.inl.links.items) |l| {
            const from = self.inl.docOf(l.from);
            const to = self.inl.docOf(l.to);
            if (offset >= from and offset < to)
                return .{ .from = from, .to = to, .target = self.inl.text.items[l.target[0]..l.target[1]], .named = l.named };
        }
        return null;
    }

    /// The address a `[name]: address` line gives `name`; caller owns it.
    pub fn addressOf(self: *Blocks, alloc: Allocator, rope: *const Rope, name: []const u8) Allocator.Error!?[]u8 {
        var rd = Reader.init(self.alloc, rope, 0, &self.buf);
        for (self.lines.items) |l| {
            const p = try rd.pair();
            defer rd.advance();
            const t = std.mem.trimStart(u8, p.line, " \t>");
            if (l.class.tag != .text or t.len < 4 or t[0] != '[') continue;
            const close = std.mem.indexOf(u8, t, "]:") orelse continue;
            if (!std.ascii.eqlIgnoreCase(t[1..close], name)) continue;
            const a = addressIn(t[close + 2 ..]);
            return try alloc.dupe(u8, t[close + 2 ..][a[0]..a[1]]);
        }
        return null;
    }

    /// The heading a `#some-words` link means.
    pub fn headingOf(self: *Blocks, rope: *const Rope, anchor: []const u8) Allocator.Error!?usize {
        var rd = Reader.init(self.alloc, rope, 0, &self.buf);
        var slug: [256]u8 = undefined;
        for (0..self.lines.items.len) |i| {
            const p = try rd.pair();
            defer rd.advance();
            if (self.headingLevel(i) == null) continue;
            const title = std.mem.trim(u8, p.line, " \t\r#>");
            if (std.ascii.eqlIgnoreCase(slugOf(title, &slug), anchor)) return i;
        }
        return null;
    }
};

/// What marks a run of words, by its colour: 2 stars, 1 star.
pub fn markLen(kind: Kind) usize {
    return if (kind == .emphasis) 1 else 2;
}

/// Words between two marks, in the document; the marks are right outside.
pub const Marked = struct { from: usize, to: usize };

pub const Link = struct {
    /// All of it, address included.
    from: usize,
    to: usize,
    /// Valid until the next call into the `Blocks` it came from.
    target: []const u8,
    /// `target` names a `[name]: address` line.
    named: bool,
};
const Paint = struct {
    blocks: *Blocks,
    origin: usize,
    out: []u8,
    hook: ?CodeHook,
    /// Document offset of the line being painted.
    at: usize,
    /// What the text collected in `inl` is to be painted over.
    base: Kind = .none,
    lang_buf: [32]u8 = undefined,
    /// Language of the open fenced block; empty when it names none.
    lang: []const u8 = "",

    fn put(self: *Paint, line_from: usize, line_to: usize, kind: Kind) void {
        self.putAt(self.at + line_from, self.at + line_to, kind);
    }

    fn putAt(self: *Paint, from: usize, to: usize, kind: Kind) void {
        const s = @max(from, self.origin);
        const e = @min(to, self.origin + self.out.len);
        if (e > s) @memset(self.out[s - self.origin .. e - self.origin], @intFromEnum(kind));
    }

    fn line(self: *Paint, info: Info, t: []const u8) Allocator.Error!void {
        const inl = &self.blocks.inl;
        const a = self.blocks.alloc;
        const text = t[@min(info.content, t.len)..];
        const quoted: Kind = if (info.after.quoted()) .quote else .none;
        const cl = info.class;
        if (cl.tag == .underline) {
            try self.flush(.heading);
        } else if (!cl.cont and cl.tag != .code) try self.flush(.none);
        switch (cl.tag) {
            .blank => {},
            .text => {
                self.base = quoted;
                try inl.add(a, self.at + info.content, text);
            },
            .heading => {
                self.base = .heading;
                const body = std.mem.trimEnd(u8, text, " \t\r");
                const bare = std.mem.trimEnd(u8, body, "#");
                const closed = bare.len < body.len and (bare.len == 0 or bare[bare.len - 1] == ' ');
                const keep = if (closed) bare.len else body.len;
                if (closed) self.put(info.content + keep, info.content + body.len, .marker);
                try inl.add(a, self.at + info.content, text[0..keep]);
                try self.flush(.none);
            },
            .underline, .rule => self.put(info.content, t.len, .marker),
            .fence_open => {
                self.put(info.content, t.len, .label);
                const word = std.mem.trim(u8, text, " \t\r{.}");
                const stop = std.mem.indexOfAny(u8, word, " \t,{") orelse word.len;
                const n = @min(stop, self.lang_buf.len);
                @memcpy(self.lang_buf[0..n], word[0..n]);
                self.lang = self.lang_buf[0..n];
            },
            .fence_close => self.put(info.content, t.len, .marker),
            .code => {
                self.put(info.content, t.len, .string);
                if (self.hook != null and self.lang.len > 0) try inl.add(a, self.at + info.content, text);
            },
            .indented => self.put(info.content, t.len, .string),
            .html, .tag => {
                const end: HtmlEnd = @enumFromInt(if (info.after.b != 0) info.after.b else @intFromEnum(HtmlEnd.block));
                const comment = std.mem.startsWith(u8, std.mem.trimStart(u8, text, " \t"), "<!--") or
                    (info.after.block == .html and end == .comment) or std.mem.indexOf(u8, text, "-->") != null;
                if (comment) {
                    self.put(info.content, t.len, .comment);
                } else {
                    try inl.add(a, self.at + info.content, text);
                    try inl.tagsOnly(a);
                    self.copyOut();
                }
            },
            .meta => {
                const colon = std.mem.indexOfScalar(u8, t, ':');
                if (runLen(t, '-') >= 3) self.put(0, t.len, .marker) else if (colon) |cn| {
                    self.put(0, cn, .property);
                    self.put(cn, cn + 1, .punctuation);
                    self.put(cn + 1, t.len, .string);
                } else self.put(0, t.len, .string);
            },
            .table_delim => self.put(info.content, t.len, .marker),
            .table_head, .table_row => {
                self.base = if (cl.tag == .table_head) .strong else quoted;
                var i: usize = 0;
                var from: usize = 0;
                while (i <= text.len) : (i += 1) {
                    if (i < text.len and text[i] == '\\') {
                        i += 1;
                        continue;
                    }
                    if (i < text.len and text[i] != '|') continue;
                    const e = @min(i, text.len);
                    const base = self.base;
                    try inl.add(a, self.at + info.content + from, text[from..e]);
                    try self.flush(.none);
                    self.base = base;
                    if (i < text.len) self.put(info.content + i, info.content + i + 1, .marker);
                    from = i + 1;
                }
            },
        }
        for (info.marks[0..info.n_marks]) |m| self.put(m[0], m[1], .marker);
    }

    /// Colour what was collected. `over` replaces the base, for a paragraph
    /// that turns out to be a heading.
    fn flush(self: *Paint, over: Kind) Allocator.Error!void {
        const inl = &self.blocks.inl;
        defer {
            self.base = .none;
            self.lang = "";
            inl.clear();
        }
        if (inl.text.items.len == 0) return;
        if (self.lang.len > 0) {
            try inl.kinds.resize(self.blocks.alloc, inl.text.items.len);
            @memset(inl.kinds.items, @intFromEnum(Kind.string));
            const h = self.hook.?;
            h.paint(h.ctx, self.lang, inl.text.items, inl.kinds.items);
        } else try inl.run(self.blocks.alloc, if (over != .none) over else self.base);
        self.copyOut();
    }

    fn copyOut(self: *Paint) void {
        const inl = &self.blocks.inl;
        for (inl.segs.items) |sg| {
            const s = @max(sg.doc, self.origin);
            const e = @min(sg.doc + sg.len, self.origin + self.out.len);
            if (e <= s) continue;
            const from = sg.at + (s - sg.doc);
            @memcpy(self.out[s - self.origin .. e - self.origin], inl.kinds.items[from .. from + (e - s)]);
        }
        inl.clear();
    }
};

// ======================================================================
// Inside a paragraph
// ======================================================================

/// The words of one paragraph, gathered without the indentation and the
/// `>` in front of its lines, and their colours.
const Inline = struct {
    text: std.ArrayList(u8) = .empty,
    kinds: std.ArrayList(u8) = .empty,
    segs: std.ArrayList(Seg) = .empty,
    delims: std.ArrayList(Delim) = .empty,
    /// The `[` that still wait for a `]`.
    opens: std.ArrayList(usize) = .empty,
    spans: std.ArrayList(Span) = .empty,
    links: std.ArrayList(Ref) = .empty,

    const Seg = struct { doc: usize, at: usize, len: usize };
    const Delim = struct { ch: u8, start: usize, end: usize, len: usize, open: bool, close: bool, live: bool = true };
    const Span = struct { start: usize, end: usize, kind: Kind };
    const Ref = struct { from: usize, to: usize, target: [2]usize, named: bool = false };

    /// Set on a kind that no span around it may repaint.
    const HARD: u8 = 0x80;

    fn deinit(self: *Inline, a: Allocator) void {
        self.text.deinit(a);
        self.kinds.deinit(a);
        self.segs.deinit(a);
        self.delims.deinit(a);
        self.opens.deinit(a);
        self.spans.deinit(a);
        self.links.deinit(a);
    }

    fn clear(self: *Inline) void {
        self.text.clearRetainingCapacity();
        self.segs.clearRetainingCapacity();
    }

    fn add(self: *Inline, a: Allocator, doc: usize, t: []const u8) Allocator.Error!void {
        if (self.text.items.len > 0) try self.text.append(a, '\n');
        try self.segs.append(a, .{ .doc = doc, .at = self.text.items.len, .len = t.len });
        try self.text.appendSlice(a, t);
    }

    /// Where in the document byte `at` of the text came from.
    fn docOf(self: *const Inline, at: usize) usize {
        var i = self.segs.items.len;
        while (i > 1 and self.segs.items[i - 1].at > at) i -= 1;
        const sg = self.segs.items[i - 1];
        return sg.doc + (at - sg.at);
    }

    fn marked(self: *const Inline, sp: Span) Marked {
        // Of the words' end the last byte is what is looked up: one past
        // it may be another line.
        return .{ .from = self.docOf(sp.start), .to = self.docOf(sp.end -| 1) + 1 };
    }

    fn put(self: *Inline, s: usize, e: usize, kind: Kind) void {
        @memset(self.kinds.items[s..e], @intFromEnum(kind) | HARD);
    }

    fn prepare(self: *Inline, a: Allocator, base: Kind) Allocator.Error!void {
        try self.kinds.resize(a, self.text.items.len);
        @memset(self.kinds.items, @intFromEnum(base));
        self.delims.clearRetainingCapacity();
        self.opens.clearRetainingCapacity();
        self.spans.clearRetainingCapacity();
        self.links.clearRetainingCapacity();
    }

    fn finish(self: *Inline) void {
        for (self.kinds.items) |*k| k.* &= ~HARD;
    }

    /// Markup inside an HTML block: its tags and nothing else.
    fn tagsOnly(self: *Inline, a: Allocator) Allocator.Error!void {
        try self.prepare(a, .none);
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, self.text.items, i, '<')) |at| i = self.tag(at) orelse at + 1;
        self.finish();
    }

    fn run(self: *Inline, a: Allocator, base: Kind) Allocator.Error!void {
        try self.prepare(a, base);
        const t = self.text.items;
        // Where a run of n backticks was last looked for in vain, so that a
        // text full of lone ones is not searched to its end for each.
        var no_ticks: [16]bool = @splat(false);
        var i: usize = 0;
        while (i < t.len) {
            switch (t[i]) {
                '\\' => {
                    if (i + 1 < t.len and isPunct(t[i + 1])) {
                        self.put(i, i + 2, .escape);
                        i += 2;
                    } else i += 1;
                },
                '`' => {
                    const n = runLen(t[i..], '`');
                    const vain = n <= no_ticks.len and no_ticks[n - 1];
                    const close = if (vain) null else closingTicks(t, i + n, n);
                    if (close) |c| {
                        self.put(i, i + n, .punctuation);
                        self.put(i + n, c, .string);
                        self.put(c, c + n, .punctuation);
                        i = c + n;
                    } else {
                        if (n <= no_ticks.len) no_ticks[n - 1] = true;
                        i += n;
                    }
                },
                '<' => i = self.tag(i) orelse try self.address(a, i) orelse i + 1,
                '&' => {
                    var e = i + 1;
                    while (e < t.len and e - i < 32 and (std.ascii.isAlphanumeric(t[e]) or t[e] == '#')) e += 1;
                    if (e > i + 1 and e < t.len and t[e] == ';') {
                        self.put(i, e + 1, .escape);
                        i = e + 1;
                    } else i += 1;
                },
                '*', '_', '~' => |ch| {
                    const n = runLen(t[i..], ch);
                    if (ch != '~' or n == 2) try self.delim(a, i, n, ch);
                    i += n;
                },
                '[' => {
                    try self.opens.append(a, i);
                    i += 1;
                },
                ']' => i = try self.link(a, i),
                'h' => i = try self.bareUrl(a, i) orelse i + 1,
                else => i += 1,
            }
        }
        try self.emphasis(a);
        std.mem.sort(Span, self.spans.items, {}, struct {
            fn lt(_: void, x: Span, y: Span) bool {
                return if (x.start != y.start) x.start < y.start else x.end > y.end;
            }
        }.lt);
        for (self.spans.items) |sp| {
            // A heading is bold in its own colour already.
            if (base == .heading and sp.kind != .link and sp.kind != .struck) continue;
            // Spans go from the outer to the inner ones.
            const other: Kind = if (sp.kind == .strong) .emphasis else .strong;
            const both = sp.kind == .strong or sp.kind == .emphasis;
            for (self.kinds.items[sp.start..sp.end]) |*k| {
                if (k.* & HARD != 0) continue;
                k.* = @intFromEnum(if (both and (k.* == @intFromEnum(other) or k.* == @intFromEnum(Kind.strong_emphasis))) .strong_emphasis else sp.kind);
            }
        }
        self.finish();
    }

    fn closingTicks(t: []const u8, from: usize, n: usize) ?usize {
        var i = from;
        while (std.mem.indexOfScalarPos(u8, t, i, '`')) |at| {
            const m = runLen(t[at..], '`');
            if (m == n) return at;
            i = at + m;
        }
        return null;
    }

    /// Paint the tag or the comment at `at` and answer where it ends.
    fn tag(self: *Inline, at: usize) ?usize {
        const t = self.text.items[at..];
        if (std.mem.startsWith(u8, t, "<!--")) {
            const e = (std.mem.indexOfPos(u8, t, 4, "-->") orelse return null) + 3;
            self.put(at, at + e, .comment);
            return at + e;
        }
        const name = tagName(t) orelse return null;
        const e = tagEnd(t) orelse return null;
        const from = @intFromPtr(name.ptr) - @intFromPtr(t.ptr);
        self.put(at, at + from, .punctuation);
        self.put(at + from, at + from + name.len, .tag);
        self.put(at + from + name.len, at + e, .none);
        var i = from + name.len;
        while (i < e) switch (t[i]) {
            '"', '\'' => |q| {
                const c = std.mem.indexOfScalarPos(u8, t[0..e], i + 1, q) orelse e - 1;
                self.put(at + i, at + c + 1, .string);
                i = c + 1;
            },
            ' ', '\t', '\n', '\r' => i += 1,
            '>', '/', '=' => {
                self.put(at + i, at + i + 1, .punctuation);
                i += 1;
            },
            else => {
                const s = i;
                while (i < e and std.mem.indexOfScalar(u8, " \t\r\n=>/\"'", t[i]) == null) i += 1;
                const value = s > 0 and t[s - 1] == '=';
                self.put(at + s, at + i, if (value) .string else .attribute);
            },
        };
        return at + e;
    }

    /// `<https://...>` and `<name@host>`.
    fn address(self: *Inline, a: Allocator, at: usize) Allocator.Error!?usize {
        const t = self.text.items[at..];
        const e = std.mem.indexOfAnyPos(u8, t, 1, " \t\n<>") orelse return null;
        if (t[e] != '>' or std.mem.indexOfAny(u8, t[1..e], ":@") == null) return null;
        if (!std.ascii.isAlphanumeric(t[1])) return null;
        self.put(at, at + 1, .punctuation);
        self.put(at + 1, at + e, .link);
        self.put(at + e, at + e + 1, .punctuation);
        try self.links.append(a, .{ .from = at, .to = at + e + 1, .target = .{ at + 1, at + e } });
        return at + e + 1;
    }

    fn bareUrl(self: *Inline, a: Allocator, at: usize) Allocator.Error!?usize {
        const t = self.text.items;
        if (at > 0 and std.ascii.isAlphanumeric(t[at - 1])) return null;
        const rest = t[at..];
        const head: usize = if (std.mem.startsWith(u8, rest, "https://")) 8 else if (std.mem.startsWith(u8, rest, "http://")) 7 else return null;
        var e = std.mem.indexOfAnyPos(u8, rest, head, " \t\n<>`\"") orelse rest.len;
        while (e > head) : (e -= 1) switch (rest[e - 1]) {
            '.', ',', ':', ';', '!', '?', '*', '_', '~', '\'', ']' => {},
            ')' => if (std.mem.count(u8, rest[0..e], ")") <= std.mem.count(u8, rest[0..e], "(")) break,
            else => break,
        };
        if (e == head) return null;
        self.put(at, at + e, .link);
        try self.links.append(a, .{ .from = at, .to = at + e, .target = .{ at, at + e } });
        return at + e;
    }

    /// The `]` at `at` closes a link when a target follows it.
    fn link(self: *Inline, a: Allocator, at: usize) Allocator.Error!usize {
        const open = self.opens.pop() orelse return at + 1;
        const t = self.text.items;
        const next: u8 = if (at + 1 < t.len) t[at + 1] else 0;
        const from = if (open > 0 and t[open - 1] == '!') open - 1 else open;
        const end: usize = switch (next) {
            '(' => targetEnd(t, at + 1) orelse return at + 1,
            '[' => (std.mem.indexOfAnyPos(u8, t, at + 2, "]\n") orelse return at + 1) + 1,
            // `[name]: address` on a line of its own, and `[^note]`.
            ':' => if (open == 0 or t[open - 1] == '\n') definitionEnd(t, at + 2) orelse at + 1 else at + 1,
            else => at + 1,
        };
        if (end == at + 1 and !(open + 1 < at and t[open + 1] == '^')) return at + 1;
        self.put(from, open + 1, .punctuation);
        self.put(at, at + 1, .punctuation);
        if (end > at + 1) {
            const closed = next != ':';
            self.put(at + 1, at + 2, .punctuation);
            self.put(at + 2, if (closed) end - 1 else end, .link);
            if (closed) self.put(end - 1, end, .punctuation);
        }
        if (end > at + 1) {
            const s = at + 2;
            const inner = t[s..if (next == ':') end else end - 1];
            const named = next == '[';
            const part = if (named) [2]usize{ 0, inner.len } else addressIn(inner);
            // `[words][]` is named by its words.
            const target = if (named and inner.len == 0) [2]usize{ open + 1, at } else [2]usize{ s + part[0], s + part[1] };
            try self.links.append(a, .{ .from = from, .to = end, .target = target, .named = named });
        }
        try self.spans.append(a, .{ .start = open + 1, .end = at, .kind = .link });
        return end;
    }

    /// End of the line when an address, and at most a title, is all there
    /// is from `from` on.
    fn definitionEnd(t: []const u8, from: usize) ?usize {
        const end = std.mem.indexOfScalarPos(u8, t, @min(from, t.len), '\n') orelse t.len;
        const rest = std.mem.trim(u8, t[@min(from, end)..end], " \t\r");
        if (rest.len == 0) return null;
        const stop = std.mem.indexOfAny(u8, rest, " \t") orelse return end;
        const title = std.mem.trimStart(u8, rest[stop..], " \t");
        return if (std.mem.indexOfScalar(u8, "\"'(", title[0]) != null) end else null;
    }

    /// One past the `)` of the target that opens at `t[at]`.
    fn targetEnd(t: []const u8, at: usize) ?usize {
        var depth: usize = 0;
        var i = at;
        while (i < t.len and i - at < 4096) : (i += 1) switch (t[i]) {
            '\\' => i += 1,
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) return i + 1;
            },
            else => {},
        };
        return null;
    }

    fn delim(self: *Inline, a: Allocator, at: usize, n: usize, ch: u8) Allocator.Error!void {
        const t = self.text.items;
        const before: u8 = if (at == 0) ' ' else t[at - 1];
        const after: u8 = if (at + n >= t.len) ' ' else t[at + n];
        const left = !isSpace(after) and (!isPunct(after) or isSpace(before) or isPunct(before));
        const right = !isSpace(before) and (!isPunct(before) or isSpace(after) or isPunct(after));
        const under = ch == '_';
        try self.delims.append(a, .{
            .ch = ch,
            .start = at,
            .end = at + n,
            .len = n,
            .open = left and (!under or !right or isPunct(before)),
            .close = right and (!under or !left or isPunct(after)),
        });
    }

    /// CommonMark's delimiter pairing.
    fn emphasis(self: *Inline, a: Allocator) Allocator.Error!void {
        const ds = self.delims.items;
        // Below these an opener for (character, length mod 3, can also
        // open) was already looked for in vain.
        var bottom: [3][3][2]usize = @splat(@splat(@splat(0)));
        var i: usize = 0;
        while (i < ds.len) {
            const c = &ds[i];
            if (!c.live or !c.close or c.start == c.end) {
                i += 1;
                continue;
            }
            const which: usize = switch (c.ch) {
                '*' => 0,
                '_' => 1,
                else => 2,
            };
            const floor = &bottom[which][c.len % 3][@intFromBool(c.open)];
            var j = i;
            const found: ?usize = while (j > floor.*) {
                j -= 1;
                const o = ds[j];
                if (!o.live or !o.open or o.ch != c.ch or o.start == o.end) continue;
                if ((o.close or c.open) and (o.len + c.len) % 3 == 0 and !(o.len % 3 == 0 and c.len % 3 == 0)) continue;
                break j;
            } else null;
            if (found) |oi| {
                const o = &ds[oi];
                const use: usize = if (o.end - o.start >= 2 and c.end - c.start >= 2) 2 else 1;
                try self.spans.append(a, .{
                    .start = o.end,
                    .end = c.start,
                    .kind = if (c.ch == '~') .struck else if (use == 2) .strong else .emphasis,
                });
                self.put(o.end - use, o.end, .punctuation);
                self.put(c.start, c.start + use, .punctuation);
                o.end -= use;
                c.start += use;
                for (ds[oi + 1 .. i]) |*d| d.live = false;
            } else {
                floor.* = i;
                if (!c.open) c.live = false;
                i += 1;
            }
        }
    }
};

/// The address in what stands between a link's brackets: without the
/// `<` `>` around it and the title after it.
fn addressIn(t: []const u8) [2]usize {
    const from = std.mem.indexOfNone(u8, t, " \t\r\n") orelse return .{ 0, 0 };
    if (t[from] == '<') if (std.mem.indexOfScalarPos(u8, t, from, '>')) |e| return .{ from + 1, e };
    return .{ from, std.mem.indexOfAnyPos(u8, t, from, " \t\r\n") orelse t.len };
}

/// The bytes of the table cell around byte `at` of a row.
fn cellAround(t: []const u8, at: usize) [2]usize {
    var from: usize = 0;
    var i: usize = 0;
    while (i < t.len) : (i += 1) switch (t[i]) {
        '\\' => i += 1,
        '|' => {
            if (i >= at) return .{ from, i };
            from = i + 1;
        },
        else => {},
    };
    return .{ @min(from, t.len), t.len };
}

/// What GitHub makes of a heading for links to it: lower case, a dash for
/// each space, no punctuation.
fn slugOf(title: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    for (title) |b| {
        if (n == out.len) break;
        if (isPunct(b) and b != '-' and b != '_') continue;
        out[n] = if (b == ' ') '-' else std.ascii.toLower(b);
        n += 1;
    }
    return out[0..n];
}

fn isSpace(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\n' or b == '\r';
}

fn isPunct(b: u8) bool {
    return b > ' ' and b < 0x7F and !std.ascii.isAlphanumeric(b);
}

fn firstNonBlank(rope: *const Rope, line: usize) usize {
    var at = rope.lineToOffset(line);
    var it = rope.iterateRange(at, rope.len());
    while (it.next()) |chunk| for (chunk) |b| {
        if (b != ' ' and b != '\t') return at;
        at += 1;
    };
    return at;
}

fn readInto(rope: *const Rope, from: usize, to: usize, out: []u8) []const u8 {
    var w: usize = 0;
    var it = rope.iterateRange(from, to);
    while (it.next()) |chunk| {
        @memcpy(out[w .. w + chunk.len], chunk);
        w += chunk.len;
    }
    return out[0..w];
}

// ======================================================================
// Tests
// ======================================================================

const testing = std.testing;

const TestDoc = struct {
    rope: Rope,
    md: Blocks,

    fn init(text: []const u8) !TestDoc {
        var d = TestDoc{ .rope = try Rope.initFromBytes(testing.allocator, text), .md = Blocks.init(testing.allocator) };
        try d.md.sync(&d.rope);
        return d;
    }

    fn deinit(self: *TestDoc) void {
        self.md.deinit();
        self.rope.deinit();
    }

    fn edit(self: *TestDoc, at: usize, gone: usize, text: []const u8) !void {
        self.md.noteEdits(&self.rope, &.{.{ .offset = at, .deleted_len = gone, .inserted = text }});
        if (gone > 0) try self.rope.delete(at, at + gone);
        if (text.len > 0) try self.rope.insert(at, text);
        try self.md.sync(&self.rope);
    }
};

fn expectTags(text: []const u8, want: []const Tag) !void {
    var d = try TestDoc.init(text);
    defer d.deinit();
    var got: [64]Tag = undefined;
    for (d.md.lines.items, 0..) |l, i| got[i] = l.class.tag;
    try testing.expectEqualSlices(Tag, want, got[0..d.md.lines.items.len]);
}

/// Every byte of each needle's first occurrence has the kind beside it.
fn expectPaint(text: []const u8, cases: []const struct { []const u8, Kind }) !void {
    var d = try TestDoc.init(text);
    defer d.deinit();
    const out = try testing.allocator.alloc(u8, text.len);
    defer testing.allocator.free(out);
    try d.md.paint(&d.rope, 0, out, null);
    for (cases) |c| {
        const at = std.mem.indexOf(u8, text, c[0]).?;
        for (out[at .. at + c[0].len], 0..) |k, i| {
            if (k != @intFromEnum(c[1])) {
                std.debug.print("'{s}' byte {d}: {s}, not {s}\n", .{ c[0], i, @tagName(@as(Kind, @enumFromInt(k))), @tagName(c[1]) });
                return error.WrongKind;
            }
        }
    }
}

test "markdown: what each line is" {
    try expectTags("# A\ntext\nmore\n\nTitle\n===\n***\n    code", &.{ .heading, .text, .text, .blank, .text, .underline, .rule, .indented });
    try expectTags("```js\n# no\n~~~\n```\nafter", &.{ .fence_open, .code, .code, .fence_close, .text });
    try expectTags("| a | b |\n|---|:-:|\n| 1 | 2 |\n\nx | y", &.{ .table_head, .table_delim, .table_row, .blank, .text });
    try expectTags("---\ntitle: x\n---\nbody", &.{ .meta, .meta, .meta, .text });
    try expectTags("---\n\nbody", &.{ .rule, .blank, .text });
    // A rule that closes a long paragraph makes no heading of it.
    try expectTags(&@as([140:'\n']u8, @splat('w')) ++ "\n---\nx", &.{ .text, .rule, .text });
    // Not a heading while the first item of a list is being typed.
    try expectTags("text\n-\n- a", &.{ .text, .text, .text });
    // A paragraph in a list, code in it by indentation, and the list's end.
    try expectTags("- a\n\n  b\n\n      c\n\nd\n    e", &.{ .text, .blank, .text, .blank, .indented, .blank, .text, .text });
}

test "markdown: a custom tag on its own line does not swallow what follows" {
    try expectTags("<handoff>\n# Title\ntext\n</handoff>\n---", &.{ .tag, .heading, .text, .tag, .rule });
    try expectTags("<div>\n  <b>x</b>\n*y*\n</div>\n\n*z*", &.{ .tag, .html, .html, .tag, .blank, .text });
    try expectTags("<!-- a\nb\n--> c\nd", &.{ .html, .html, .html, .text });
    try expectTags("<https://a.b>\n<x y> z", &.{ .text, .text });
}

test "markdown: a fence in a list survives lines indented too little" {
    try expectTags("- a:\n  ```\ncode\n  ```\n- b", &.{ .text, .fence_open, .code, .fence_close, .text });
}

test "markdown: colours of a note" {
    try expectPaint(
        \\# Head `x` ##
        \\
        \\Some **bold** and *slanted* and `code` in <operator> text.
        \\See [words](http://a.b/c) or https://d.e/f_g_h, a snake_case_name.
        \\
        \\- item one
        \\  1. [x] done
        \\> said **loud**
        \\
        \\| h1 | h2 |
        \\|----|----|
        \\| c1 | ~~c2~~ |
        \\
        \\```zig
        \\const a = 1;
        \\```
        \\<note kind="a">
    , &.{
        .{ "#", .marker },          .{ "Head ", .heading },          .{ "x", .string },
        .{ "bold", .strong },       .{ "**", .punctuation },         .{ "slanted", .emphasis },
        .{ "code", .string },       .{ "operator", .tag },           .{ "words", .link },
        .{ "http://a.b/c", .link }, .{ "https://d.e/f_g_h", .link }, .{ ", a snake_case_name.", .none },
        .{ "-", .marker },          .{ "item one", .none },          .{ "1.", .marker },
        .{ "[x]", .marker },        .{ "said ", .quote },            .{ "loud", .strong },
        .{ "h1", .strong },         .{ "|----|", .marker },          .{ "c1", .none },
        .{ "c2", .struck },         .{ "zig", .label },              .{ "const a = 1;", .string },
        .{ "note", .tag },          .{ "kind", .attribute },         .{ "\"a\"", .string },
    });
}

test "markdown: words marked across two lines, and marks that are none" {
    try expectPaint("a **b\nc** d\n\n2 * 3 * 4 and [box] and a ` b", &.{
        .{ "b", .strong },             .{ "c", .strong }, .{ " d", .none }, .{ "2 * 3 * 4", .none },
        .{ "[box] and a ` b", .none },
    });
    try expectPaint("> quoted", &.{ .{ ">", .marker }, .{ "quoted", .quote } });
    try expectPaint("***both*** and **one *two* three**", &.{
        .{ "both", .strong_emphasis }, .{ "one ", .strong }, .{ "two", .strong_emphasis }, .{ " three", .strong },
    });
    try expectPaint("`` a`b `` and \\*no\\*", &.{ .{ "a`b", .string }, .{ "no", .none }, .{ "\\*", .escape } });
}

test "markdown: any window of a document has the colours of the whole" {
    const text = "# T\n\npara **one\ntwo** three\n\n- a `b\n  c` d\n  ```\n  x\n  ```\n> q *r\n> s* t\n\nHead\n----\nend";
    var d = try TestDoc.init(text);
    defer d.deinit();
    var whole: [text.len]u8 = undefined;
    try d.md.paint(&d.rope, 0, &whole, null);
    for (0..text.len) |s| for (s..text.len + 1) |e| {
        var part: [text.len]u8 = undefined;
        try d.md.paint(&d.rope, s, part[0 .. e - s], null);
        try testing.expectEqualSlices(u8, whole[s..e], part[0 .. e - s]);
    };
}

test "markdown: folds of headings, fences, lists and tags" {
    var d = try TestDoc.init("# A\n\ntext\n\n## B\n```\nx\n```\n\n# C\n- i\n  j\n- k\n<t>\na\n</t>\nlast");
    defer d.deinit();
    const Case = struct { usize, ?usize };
    for ([_]Case{ .{ 0, 7 }, .{ 2, null }, .{ 4, 7 }, .{ 5, 7 }, .{ 9, 16 }, .{ 10, 11 }, .{ 12, null }, .{ 13, 14 } }) |c| {
        const r = d.md.foldAt(&d.rope, c[0]);
        try testing.expectEqual(c[1], if (r) |x| x.end_line else null);
    }
    try testing.expectEqual(@as(usize, 5), d.md.foldAround(&d.rope, 6).?.start_line);
    try testing.expectEqual(@as(usize, 0), d.md.foldAround(&d.rope, 2).?.start_line);
}

test "markdown: after an edit the lines are those of a fresh reading" {
    const words = [_][]const u8{
        "\n",       "\n\n",    "# ",  "- ",    "  ", "```", "```\n", "> ",     "| a | b |\n", "|---|---|\n", "text", "<tag>\n",
        "</tag>\n", "<div>\n", "1. ", "---\n", "**", "`",   "    ",  "x: y\n", "<!--",        "-->",
    };
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    var d = try TestDoc.init("# start\n\n- a\n");
    defer d.deinit();
    for (0..4000) |_| {
        const n = d.rope.len();
        if (n > 600) {
            const at = rnd.uintLessThan(usize, n - 300);
            try d.edit(at, 300, "");
        } else {
            const at = rnd.uintAtMost(usize, n);
            const gone = if (rnd.boolean()) 0 else rnd.uintAtMost(usize, @min(n - at, 9));
            try d.edit(at, gone, words[rnd.uintLessThan(usize, words.len)]);
        }
        var fresh = Blocks.init(testing.allocator);
        defer fresh.deinit();
        try fresh.sync(&d.rope);
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(fresh.lines.items), std.mem.sliceAsBytes(d.md.lines.items));
    }
}

test "markdown: a key in a long note reads a line or two" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for (0..5000) |i| {
        var buf: [128]u8 = undefined;
        try text.appendSlice(testing.allocator, try std.fmt.bufPrint(&buf, "## Part {d}\n\n- **one** and `two`\n- three\n\n", .{i}));
    }
    var d = try TestDoc.init(text.items);
    defer d.deinit();
    try testing.expectEqual(d.rope.lineCount(), d.md.scanned);
    const at = std.mem.indexOf(u8, text.items, "Part 2500").?;
    try d.edit(at, 0, "x");
    try testing.expect(d.md.scanned <= 3);
    try d.edit(at, 0, "\n");
    try testing.expect(d.md.scanned <= 4);
}

test "markdown: the words and the links at a place" {
    const text =
        \\See **bold *and slanted* words** here,
        \\and [a file](docs/a b.md "T") or [this one][ref].
        \\
        \\| [c](x.md) | **d** |
        \\|---|---|
        \\| <https://e.f> | http://g.h/i. |
        \\
        \\```
        \\[no](link) **no**
        \\```
        \\## The `Second` Part, now
        \\[Ref]: <some where.md> "Title"
    ;
    var d = try TestDoc.init(text);
    defer d.deinit();
    const at = struct {
        fn of(needle: []const u8) usize {
            return std.mem.indexOf(u8, text, needle).?;
        }
    }.of;
    const bold = (try d.md.markedAround(&d.rope, at("slanted"), at("slanted") + 3, .strong)).?;
    try testing.expectEqualStrings("bold *and slanted* words", text[bold.from..bold.to]);
    const slanted = (try d.md.markedAround(&d.rope, at("slanted"), at("slanted"), .emphasis)).?;
    try testing.expectEqualStrings("and slanted", text[slanted.from..slanted.to]);
    try testing.expectEqual(null, try d.md.markedAround(&d.rope, at("here"), at("here"), .strong));
    try testing.expectEqualStrings("d", text[(try d.md.markedAround(&d.rope, at("d**"), at("d**"), .strong)).?.from..][0..1]);

    const Case = struct { []const u8, ?[]const u8 };
    for ([_]Case{
        .{ "file]", "docs/a" }, .{ "b.md", "docs/a" }, .{ "this one", "ref" },    .{ "here,", null },
        .{ "c]", "x.md" },      .{ "d**", null },      .{ "e.f", "https://e.f" }, .{ "g.h", "http://g.h/i" },
        .{ "no](", null },
    }) |c| {
        const l = try d.md.linkAt(&d.rope, at(c[0]));
        try testing.expectEqual(c[1] == null, l == null);
        if (c[1]) |want| try testing.expectEqualStrings(want, l.?.target);
    }
    const address = (try d.md.addressOf(testing.allocator, &d.rope, "ref")).?;
    defer testing.allocator.free(address);
    try testing.expectEqualStrings("some where.md", address);
    try testing.expectEqual(@as(?usize, 10), try d.md.headingOf(&d.rope, "the-second-part-now"));
    try testing.expectEqual(null, try d.md.headingOf(&d.rope, "third"));
}
