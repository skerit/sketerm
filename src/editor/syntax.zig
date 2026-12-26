//! Incremental syntax highlighting over the editor Document, backed by
//! the vendored Tree-sitter runtime (`vendor/tree-sitter/`) and the
//! pinned upstream grammars listed in grammars.zig.
//!
//! GTK-free: the daemon must never link any of this (build.zig compiles
//! the C only into the GUI/test targets). A frame never waits for a
//! parse: `parseFor` gives up after a few milliseconds, and the caller
//! then runs a `ParseJob`, which owns a copy of the text and a parser of
//! its own, on another thread. Markdown has no tree at all: it is read by
//! hand (markdown.zig), and only the code in its fences is parsed here.
//!
//! ## The three things worth knowing
//!
//! **The parser reads the rope directly.** `ts_parser_parse` gets a
//! `TSInput` whose read callback hands back a pointer INTO the rope's
//! leaf storage (`Rope.iterateRange`), so a 1MB document is never
//! materialized into a flat buffer to be highlighted. `reads` counts
//! those callbacks — that is the proof, and a test asserts a document
//! larger than one leaf takes several of them.
//!
//! **Edits are replayed onto the old tree BEFORE the document applies
//! them.** `noteEdits` needs the PRE-transaction text to compute
//! Tree-sitter's start/old-end points, and it walks the edit list
//! back-to-front for the same reason `Document.applyEdits` does: every
//! edit is in pre-transaction coordinates, so applying the last one
//! first keeps the earlier offsets valid.
//!
//! **Structure is revision-stamped and refused when stale; colours are
//! carried along.** Folds, brackets and nodes return `error.Stale` while
//! the tree lags the document. The kinds already painted for the window on
//! screen move with each edit instead, so that a line keeps its colours
//! from the key to the parse.
//!
//! Highlight kinds are a small FIXED palette (`Kind`): grammars use the
//! nvim-flavoured capture vocabulary (`@keyword.import`,
//! `@variable.member`, `@markup.heading.1`), and `kindForCapture` folds
//! those onto the palette by stripping dotted components right-to-left
//! until the table hits. Themes then map kind -> colour + face.

const std = @import("std");
const reflect = @import("../util/reflect.zig");
const Document = @import("document.zig").Document;
const Rope = @import("rope.zig").Rope;
const tr = @import("transaction.zig");
const pattern = @import("../util/pattern.zig");
const structure = @import("structure.zig");
const FoldRegion = structure.FoldRegion;
const BracketPair = structure.BracketPair;

const ts = @import("tree_sitter");

const languages = @import("languages.zig");
const markdown = @import("markdown.zig");
const clock = @import("../util/clock.zig");
pub const Grammar = @import("grammars.zig").Grammar;

/// The palette lives in kind.zig, which needs no Tree-sitter.
const kind_mod = @import("kind.zig");
pub const Kind = kind_mod.Kind;
pub const KIND_COUNT = kind_mod.KIND_COUNT;
pub const KIND_MASK = kind_mod.KIND_MASK;
pub const MOD_MASK = kind_mod.MOD_MASK;
pub const MOD_READONLY = kind_mod.MOD_READONLY;
pub const MOD_DEPRECATED = kind_mod.MOD_DEPRECATED;
pub const MOD_DEFAULT_LIBRARY = kind_mod.MOD_DEFAULT_LIBRARY;
pub const baseKind = kind_mod.baseKind;
pub const modsOf = kind_mod.modsOf;
pub const withMods = kind_mod.withMods;

// ======================================================================
// Capture names
// ======================================================================

const CaptureMap = struct { name: []const u8, kind: Kind };

/// Capture name -> kind. Looked up by exact match first, then by
/// dropping dotted suffixes (`keyword.import` -> `keyword`), so an
/// unlisted refinement inherits its parent instead of vanishing.
const capture_table = [_]CaptureMap{
    .{ .name = "comment", .kind = .comment },
    .{ .name = "string", .kind = .string },
    .{ .name = "string.escape", .kind = .escape },
    .{ .name = "string.special.key", .kind = .property },
    .{ .name = "character", .kind = .string },
    .{ .name = "character.special", .kind = .escape },
    .{ .name = "escape", .kind = .escape },
    .{ .name = "number", .kind = .number },
    .{ .name = "boolean", .kind = .constant },
    .{ .name = "constant", .kind = .constant },
    .{ .name = "function", .kind = .function },
    .{ .name = "method", .kind = .function },
    .{ .name = "constructor", .kind = .function },
    .{ .name = "keyword", .kind = .keyword },
    .{ .name = "keyword.operator", .kind = .operator },
    .{ .name = "conditional", .kind = .keyword },
    .{ .name = "repeat", .kind = .keyword },
    .{ .name = "exception", .kind = .keyword },
    .{ .name = "include", .kind = .keyword },
    .{ .name = "import", .kind = .keyword },
    .{ .name = "preproc", .kind = .keyword },
    .{ .name = "storageclass", .kind = .keyword },
    // CSS at-rules name their own captures.
    .{ .name = "charset", .kind = .keyword },
    .{ .name = "keyframes", .kind = .keyword },
    .{ .name = "media", .kind = .keyword },
    .{ .name = "supports", .kind = .keyword },
    .{ .name = "type", .kind = .type },
    .{ .name = "attribute", .kind = .attribute },
    .{ .name = "property", .kind = .property },
    .{ .name = "field", .kind = .property },
    .{ .name = "variable", .kind = .variable },
    .{ .name = "variable.builtin", .kind = .constant },
    .{ .name = "variable.member", .kind = .property },
    .{ .name = "parameter", .kind = .variable },
    .{ .name = "module", .kind = .namespace },
    .{ .name = "namespace", .kind = .namespace },
    .{ .name = "label", .kind = .label },
    .{ .name = "operator", .kind = .operator },
    .{ .name = "punctuation", .kind = .punctuation },
    .{ .name = "delimiter", .kind = .punctuation },
    .{ .name = "tag", .kind = .keyword },
    .{ .name = "tag.attribute", .kind = .attribute },
    .{ .name = "tag.delimiter", .kind = .punctuation },
    .{ .name = "diff.plus", .kind = .inserted },
    .{ .name = "diff.minus", .kind = .deleted },
    .{ .name = "diff.delta", .kind = .changed },
    // Markup (markdown, doc comments).
    .{ .name = "markup", .kind = .none },
    .{ .name = "markup.heading", .kind = .heading },
    .{ .name = "markup.link", .kind = .link },
    .{ .name = "markup.link.url", .kind = .link },
    .{ .name = "markup.link.label", .kind = .link },
    .{ .name = "markup.raw", .kind = .string },
    .{ .name = "markup.quote", .kind = .comment },
    .{ .name = "markup.italic", .kind = .emphasis },
    .{ .name = "markup.strong", .kind = .strong },
    .{ .name = "markup.strikethrough", .kind = .comment },
    .{ .name = "markup.list", .kind = .punctuation },
    .{ .name = "text", .kind = .none },
    .{ .name = "text.title", .kind = .heading },
    .{ .name = "text.uri", .kind = .link },
    .{ .name = "text.reference", .kind = .link },
    .{ .name = "text.literal", .kind = .string },
    .{ .name = "text.emphasis", .kind = .emphasis },
    .{ .name = "text.strong", .kind = .strong },
    // Explicitly nothing: nvim uses these for spell-check regions and
    // "clear whatever an outer pattern said".
    .{ .name = "none", .kind = .none },
    .{ .name = "spell", .kind = .none },
    .{ .name = "nospell", .kind = .none },
    .{ .name = "conceal", .kind = .none },
    // Another language's text inside this one (a JS template
    // substitution, a shell command substitution): the enclosing
    // captures already paint it.
    .{ .name = "embedded", .kind = .none },
    .{ .name = "error", .kind = .none },
};

/// Longest-prefix capture lookup. Null when nothing in the table
/// matches even the leading component (an unknown vocabulary). A
/// leading `_` marks a query-private capture (a predicate operand),
/// which is never painted.
pub fn kindForCapture(name: []const u8) ?Kind {
    if (name.len > 0 and name[0] == '_') return .none;
    var probe = name;
    while (true) {
        for (capture_table) |m| {
            if (std.mem.eql(u8, m.name, probe)) return m.kind;
        }
        const dot = std.mem.lastIndexOfScalar(u8, probe, '.') orelse return null;
        probe = probe[0..dot];
    }
}

// ======================================================================
// Language registry (editor/languages.zig is the declaring home)
// ======================================================================

pub const Lang = languages.Lang;

// ======================================================================
// Grammar + query layers
// ======================================================================

const LanguageFn = *const fn () callconv(.c) ?*const ts.TSLanguage;

const LayerSpec = struct {
    language: LanguageFn,
    query: []const u8,
};

/// The binding for one grammar, derived from its tag: the C entry point
/// `tree_sitter_<tag>` and its queries concatenated in `Grammar.queries`
/// order.
fn layerSpec(g: Grammar) LayerSpec {
    return switch (g) {
        inline else => |cg| comptime blk: {
            var query: []const u8 = "";
            for (cg.queries()) |q| query = query ++ @embedFile("ts_query_" ++ @tagName(q)) ++ "\n";
            break :blk .{
                .language = @extern(LanguageFn, .{ .name = "tree_sitter_" ++ @tagName(cg) }),
                .query = query,
            };
        },
    };
}

pub const Error = error{
    /// The grammar or its highlight query failed to load — a build
    /// problem, never a document problem.
    LanguageUnavailable,
    /// The highlighter has not caught up with `doc.revision`.
    Stale,
} || std.mem.Allocator.Error;

/// A grammar with its compiled highlight query, built once per process and
/// kept: it is read-only, shared by every document, and building one takes
/// longer than parsing most files. Main thread only.
const LayerDef = struct {
    language: *const ts.TSLanguage,
    query: *ts.TSQuery,
    /// Kind per capture id (the query's capture list is fixed).
    capture_kinds: []Kind,
    /// Compiled predicates per pattern; empty slice = unconditional.
    preds: [][]Predicate,

    var made: std.EnumArray(Grammar, ?*LayerDef) = .initFill(null);

    fn of(g: Grammar) Error!*const LayerDef {
        if (made.get(g)) |d| return d;
        // Lives as long as the process, so no caller's allocator owns it.
        const a = std.heap.c_allocator;
        const d = try a.create(LayerDef);
        errdefer a.destroy(d);
        d.* = try build(a, layerSpec(g));
        made.set(g, d);
        return d;
    }

    fn build(alloc: std.mem.Allocator, spec: LayerSpec) Error!LayerDef {
        const language = spec.language() orelse return Error.LanguageUnavailable;
        var err_off: u32 = 0;
        var err_type: ts.TSQueryError = ts.TSQueryErrorNone;
        const query = ts.ts_query_new(
            language,
            spec.query.ptr,
            @intCast(spec.query.len),
            &err_off,
            &err_type,
        ) orelse return Error.LanguageUnavailable;
        errdefer ts.ts_query_delete(query);

        const n_caps = ts.ts_query_capture_count(query);
        const capture_kinds = try alloc.alloc(Kind, n_caps);
        errdefer alloc.free(capture_kinds);
        for (0..n_caps) |ci| {
            var len: u32 = 0;
            const name_ptr = ts.ts_query_capture_name_for_id(query, @intCast(ci), &len);
            const name = if (name_ptr) |p| p[0..len] else "";
            capture_kinds[ci] = kindForCapture(name) orelse .none;
        }

        const n_pat = ts.ts_query_pattern_count(query);
        const preds = try alloc.alloc([]Predicate, n_pat);
        var pat_built: usize = 0;
        errdefer {
            for (preds[0..pat_built]) |p| {
                for (p) |*pp| pp.deinit(alloc);
                alloc.free(p);
            }
            alloc.free(preds);
        }
        for (0..n_pat) |pi| {
            preds[pi] = try compilePredicates(alloc, query, @intCast(pi));
            pat_built = pi + 1;
        }

        return .{
            .language = language,
            .query = query,
            .capture_kinds = capture_kinds,
            .preds = preds,
        };
    }

    fn compilePredicates(
        alloc: std.mem.Allocator,
        query: *ts.TSQuery,
        pattern_index: u32,
    ) Error![]Predicate {
        var count: u32 = 0;
        const steps_ptr = ts.ts_query_predicates_for_pattern(query, pattern_index, &count);
        var out: std.ArrayList(Predicate) = .empty;
        errdefer {
            for (out.items) |*p| p.deinit(alloc);
            out.deinit(alloc);
        }
        if (count == 0 or steps_ptr == null) return out.toOwnedSlice(alloc);
        const steps = steps_ptr[0..count];

        var i: usize = 0;
        while (i < steps.len) {
            // One predicate runs up to the Done sentinel.
            var j = i;
            while (j < steps.len and steps[j].type != ts.TSQueryPredicateStepTypeDone) j += 1;
            const group = steps[i..j];
            i = j + 1;
            if (group.len == 0) continue;
            if (group[0].type != ts.TSQueryPredicateStepTypeString) continue;

            const name = queryString(query, group[0].value_id);
            const kind = predKindFromName(name);
            if (kind == .ignored) continue;
            if (group.len < 2 or group[1].type != ts.TSQueryPredicateStepTypeCapture) continue;

            var args: std.ArrayList([]u8) = .empty;
            errdefer {
                for (args.items) |a| alloc.free(a);
                args.deinit(alloc);
            }
            for (group[2..]) |st| {
                const s = if (st.type == ts.TSQueryPredicateStepTypeString)
                    queryString(query, st.value_id)
                else
                    captureName(query, st.value_id);
                try args.append(alloc, try alloc.dupe(u8, s));
            }

            var pred = Predicate{
                .kind = kind,
                .capture = group[1].value_id,
                .args = try args.toOwnedSlice(alloc),
            };
            errdefer pred.deinit(alloc);
            if ((kind == .match or kind == .not_match) and pred.args.len > 0) {
                const arena = try alloc.create(std.heap.ArenaAllocator);
                arena.* = std.heap.ArenaAllocator.init(alloc);
                const aa = arena.allocator();
                const norm = normalizePattern(aa, pred.args[0]) catch {
                    arena.deinit();
                    alloc.destroy(arena);
                    pred.kind = .ignored;
                    try out.append(alloc, pred);
                    continue;
                };
                if (pattern.compile(aa, norm, false)) |m| {
                    pred.matcher = m;
                    pred.arena = arena;
                } else |_| {
                    arena.deinit();
                    alloc.destroy(arena);
                    pred.kind = .ignored;
                }
            }
            try out.append(alloc, pred);
        }
        return out.toOwnedSlice(alloc);
    }

    fn queryString(query: *ts.TSQuery, id: u32) []const u8 {
        var len: u32 = 0;
        const p = ts.ts_query_string_value_for_id(query, id, &len) orelse return "";
        return p[0..len];
    }

    fn captureName(query: *ts.TSQuery, id: u32) []const u8 {
        var len: u32 = 0;
        const p = ts.ts_query_capture_name_for_id(query, id, &len) orelse return "";
        return p[0..len];
    }
};

const Layer = struct {
    def: *const LayerDef,
    parser: *ts.TSParser,
    tree: ?*ts.TSTree = null,

    fn init(g: Grammar) Error!Layer {
        const def = try LayerDef.of(g);
        return .{ .def = def, .parser = try newParser(def.language) };
    }

    fn deinit(self: *Layer) void {
        if (self.tree) |t| ts.ts_tree_delete(t);
        ts.ts_parser_delete(self.parser);
    }

    fn setTree(self: *Layer, tree: *ts.TSTree) void {
        if (self.tree) |old| ts.ts_tree_delete(old);
        self.tree = tree;
    }
};

fn newParser(language: *const ts.TSLanguage) Error!*ts.TSParser {
    const parser = ts.ts_parser_new() orelse return Error.LanguageUnavailable;
    errdefer ts.ts_parser_delete(parser);
    if (!ts.ts_parser_set_language(parser, language)) return Error.LanguageUnavailable;
    return parser;
}

// ---- predicates -------------------------------------------------------

const PredKind = enum { eq, not_eq, any_of, not_any_of, match, not_match, ignored };

/// One `(#eq? @cap "x")`-style constraint. Only the predicates the
/// vendored queries actually use are honoured; anything else (`#set!`,
/// `#is?`) is `.ignored` — a predicate we cannot evaluate must never
/// silently drop the pattern.
const Predicate = struct {
    kind: PredKind,
    /// Capture id the predicate constrains.
    capture: u32,
    /// Literal arguments (owned).
    args: [][]u8,
    /// Compiled matcher for `.match` / `.not_match` (arena-backed).
    matcher: ?pattern.Matcher = null,
    arena: ?*std.heap.ArenaAllocator = null,

    fn deinit(self: *Predicate, alloc: std.mem.Allocator) void {
        for (self.args) |a| alloc.free(a);
        alloc.free(self.args);
        if (self.arena) |ar| {
            ar.deinit();
            alloc.destroy(ar);
        }
    }
};

/// Rewrites the shorthands `pattern.zig` does not know about into plain
/// classes so ONE matcher serves both the regex (`#match?`) and Lua
/// (`#lua-match?`) flavours the grammars use. Both flavours only appear
/// here with anchors, literal classes and `*`/`+`, which the two
/// languages spell identically.
///
/// The one group shape the queries use, a whole-pattern word list
/// `^(a|b|c)$`, is distributed into `^a$|^b$|^c$`: `pattern.zig` has no
/// groups, and read literally that list would match any identifier
/// merely CONTAINING one of the words.
fn normalizePattern(alloc: std.mem.Allocator, src: []const u8) ![]u8 {
    if (wordListOf(src)) |wl| {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        var it = std.mem.splitScalar(u8, wl.body, '|');
        var first = true;
        while (it.next()) |alt| {
            if (!first) try out.append(alloc, '|');
            first = false;
            if (wl.bol) try out.append(alloc, '^');
            const norm = try normalizeShorthands(alloc, alt);
            defer alloc.free(norm);
            try out.appendSlice(alloc, norm);
            if (wl.eol) try out.append(alloc, '$');
        }
        return out.toOwnedSlice(alloc);
    }
    return normalizeShorthands(alloc, src);
}

const WordList = struct { body: []const u8, bol: bool, eol: bool };

/// `^(a|b)$` (either anchor optional) with no other parentheses.
fn wordListOf(src: []const u8) ?WordList {
    var s = src;
    const bol = s.len > 0 and s[0] == '^';
    if (bol) s = s[1..];
    const eol = s.len > 0 and s[s.len - 1] == '$';
    if (eol) s = s[0 .. s.len - 1];
    if (s.len < 2 or s[0] != '(' or s[s.len - 1] != ')') return null;
    const body = s[1 .. s.len - 1];
    if (std.mem.indexOfAny(u8, body, "()") != null) return null;
    return .{ .body = body, .bol = bol, .eol = eol };
}

fn normalizeShorthands(alloc: std.mem.Allocator, src: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < src.len) {
        const ch = src[i];
        if ((ch == '\\' or ch == '%') and i + 1 < src.len) {
            const n = src[i + 1];
            const expand: ?[]const u8 = switch (n) {
                'd' => "0-9",
                'w' => "a-zA-Z0-9_",
                's' => " \\t\\r\\n",
                'a' => "a-zA-Z",
                'l' => "a-z",
                'u' => "A-Z",
                'x' => "0-9a-fA-F",
                else => null,
            };
            if (expand) |e| {
                // Outside a class the shorthand still means "one of";
                // wrap it so `%d+` stays valid.
                const in_class = inClassAt(src, i);
                if (!in_class) try out.append(alloc, '[');
                try out.appendSlice(alloc, e);
                if (!in_class) try out.append(alloc, ']');
                i += 2;
                continue;
            }
            // %. / \. — keep the escaped char, drop the escape.
            try out.append(alloc, n);
            i += 2;
            continue;
        }
        try out.append(alloc, ch);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

/// True when byte `i` of `src` sits inside an unclosed `[...]`.
fn inClassAt(src: []const u8, i: usize) bool {
    var open = false;
    var k: usize = 0;
    while (k < i) : (k += 1) {
        if (src[k] == '[') open = true else if (src[k] == ']') open = false;
    }
    return open;
}

fn predKindFromName(name: []const u8) PredKind {
    if (std.mem.eql(u8, name, "eq?")) return .eq;
    if (std.mem.eql(u8, name, "not-eq?")) return .not_eq;
    if (std.mem.eql(u8, name, "any-of?")) return .any_of;
    if (std.mem.eql(u8, name, "not-any-of?")) return .not_any_of;
    if (std.mem.eql(u8, name, "match?")) return .match;
    if (std.mem.eql(u8, name, "not-match?")) return .not_match;
    if (std.mem.eql(u8, name, "lua-match?")) return .match;
    if (std.mem.eql(u8, name, "not-lua-match?")) return .not_match;
    return .ignored;
}

// ======================================================================
// Highlighter
// ======================================================================

pub const Span = struct {
    start: u32,
    end: u32,
    kind: Kind,
};

/// Read-only cursor over a parsed tree.
///
/// Exists so `editor/outline.zig` can walk the syntax tree without the
/// Tree-sitter C bindings leaking out of this file: everything else in
/// the editor treats a tree as an opaque source of ranges, and the
/// symbol outline is the one consumer that genuinely needs node types
/// and field names. Cursors are valid only until the next parse.
pub const TreeNode = struct {
    raw: ts.TSNode,

    /// Grammar node type ("function_declaration", "identifier", …).
    pub fn kind(self: TreeNode) []const u8 {
        const p = ts.ts_node_type(self.raw) orelse return "";
        return std.mem.span(p);
    }

    pub fn startByte(self: TreeNode) usize {
        return ts.ts_node_start_byte(self.raw);
    }

    pub fn endByte(self: TreeNode) usize {
        return ts.ts_node_end_byte(self.raw);
    }

    /// The named children in order. Walk them with this: `namedChild(i)`
    /// counts from the first one every time.
    pub const Children = struct {
        cursor: ts.TSTreeCursor,
        more: bool,

        pub fn next(self: *Children) ?TreeNode {
            while (self.more) {
                const node = ts.ts_tree_cursor_current_node(&self.cursor);
                self.more = ts.ts_tree_cursor_goto_next_sibling(&self.cursor);
                if (ts.ts_node_is_named(node)) return .{ .raw = node };
            }
            return null;
        }

        pub fn deinit(self: *Children) void {
            ts.ts_tree_cursor_delete(&self.cursor);
        }
    };

    /// The caller deinits the answer.
    pub fn children(self: TreeNode) Children {
        var cursor = ts.ts_tree_cursor_new(self.raw);
        const more = ts.ts_tree_cursor_goto_first_child(&cursor);
        return .{ .cursor = cursor, .more = more };
    }

    pub fn namedChildCount(self: TreeNode) u32 {
        return ts.ts_node_named_child_count(self.raw);
    }

    pub fn namedChild(self: TreeNode, i: u32) ?TreeNode {
        const n = ts.ts_node_named_child(self.raw, i);
        if (ts.ts_node_is_null(n)) return null;
        return TreeNode{ .raw = n };
    }

    pub fn childByField(self: TreeNode, name: []const u8) ?TreeNode {
        const n = ts.ts_node_child_by_field_name(self.raw, name.ptr, @intCast(name.len));
        if (ts.ts_node_is_null(n)) return null;
        return TreeNode{ .raw = n };
    }
};

/// Window of the document the kind cache currently covers. Several
/// viewports wide so ordinary scrolling stays inside it, but no wider:
/// the query cost is linear in the window, and it is paid in ONE frame
/// (the first line that falls outside) rather than amortized. 16KB
/// measures at ~2ms on dense source; 64KB was ~16ms, i.e. a visible
/// hitch per scroll jump.
const WINDOW_BYTES: usize = 16 * 1024;

/// Cap on a single captured node's text used for predicate tests —
/// every predicate in the pinned queries constrains an identifier.
const PRED_TEXT_MAX: usize = 512;

/// The text a tree was made from: the document, or a piece copied out.
const Text = union(enum) {
    rope: *const Rope,
    flat: []const u8,

    fn read(self: Text, s: u32, e: u32, buf: []u8) []const u8 {
        return switch (self) {
            .rope => |rope| readText(rope, s, e, buf),
            .flat => |t| t[s..@min(e, s + buf.len)],
        };
    }
};

/// One parse of one document on another thread, over its own copies of
/// the text and the old tree. `run` is the only thing the other thread may
/// call; the thread that made the job hands it to `Highlighter.finish` and
/// destroys it, also when the highlighter is gone by then.
pub const ParseJob = struct {
    language: *const ts.TSLanguage,
    text: []u8,
    revision: u64,
    old: ?*ts.TSTree,
    new: ?*ts.TSTree = null,
    /// Nobody wants the answer any more.
    cancelled: std.atomic.Value(bool) = .init(false),

    const alloc = std.heap.c_allocator;

    pub fn run(self: *ParseJob) void {
        const parser = newParser(self.language) catch return;
        defer ts.ts_parser_delete(parser);
        const input = ts.TSInput{ .payload = self, .read = readFlat, .encoding = ts.TSInputEncodingUTF8, .decode = null };
        self.new = ts.ts_parser_parse_with_options(parser, self.old, input, .{ .payload = self, .progress_callback = stop });
    }

    pub fn destroy(self: *ParseJob) void {
        if (self.old) |t| ts.ts_tree_delete(t);
        if (self.new) |t| ts.ts_tree_delete(t);
        alloc.free(self.text);
        alloc.destroy(self);
    }

    fn stop(state: [*c]ts.TSParseState) callconv(.c) bool {
        const self: *ParseJob = @ptrCast(@alignCast(state.*.payload.?));
        return self.cancelled.load(.monotonic);
    }

    fn readFlat(payload: ?*anyopaque, at: u32, _: ts.TSPoint, len: [*c]u32) callconv(.c) [*c]const u8 {
        const self: *ParseJob = @ptrCast(@alignCast(payload.?));
        if (at >= self.text.len) {
            len.* = 0;
            return null;
        }
        len.* = @intCast(self.text.len - at);
        return self.text.ptr + at;
    }
};

/// Kinds of the text around one view's screen. While the tree lags,
/// `noteEdits` moves them with the text.
const Window = struct {
    kinds: std.ArrayList(u8) = .empty,
    start: usize = 0,
    valid: bool = false,

    fn move(self: *Window, alloc: std.mem.Allocator, edits: []const tr.Edit) void {
        if (!self.valid) return;
        self.valid = false;
        if (edits.len > MOVE_EDITS) return;
        const k = &self.kinds;
        var i = edits.len;
        while (i > 0) {
            i -= 1;
            const e = edits[i];
            const s = e.offset;
            const d = s + e.deleted_len;
            if (s > self.start + k.items.len) continue;
            if (d < self.start) {
                self.start = self.start - e.deleted_len + e.inserted.len;
                continue;
            }
            if (s < self.start or d > self.start + k.items.len or e.inserted.len > WINDOW_BYTES) return;
            const at = s - self.start;
            const near: u8 = if (at > 0) k.items[at - 1] else if (at < k.items.len) k.items[at] else 0;
            k.replaceRange(alloc, at, e.deleted_len, &.{}) catch return;
            @memset(k.addManyAt(alloc, at, e.inserted.len) catch return, near);
        }
        self.valid = true;
    }
};

/// Edits past this many repaint rather than move a window.
const MOVE_EDITS = 64;

/// Views of one document that keep a window each.
pub const SEATS = 2;

pub const Highlighter = struct {
    alloc: std.mem.Allocator,
    lang: Lang,
    /// Exactly one of the two: a tree, or Markdown's own line scanner.
    layer: ?Layer = null,
    md: ?markdown.Blocks = null,

    /// Document revision the tree was parsed from. Meaningless while
    /// `parsed` is false.
    revision: u64 = 0,
    parsed: bool = false,
    /// Bumped on every successful parse — the cache-invalidation key
    /// for anything that CACHED a highlight result at a revision the
    /// highlighter had not yet caught up with (editor_layout's per-line
    /// cache does exactly that).
    gen: u64 = 1,
    /// True when edits landed since the last parse.
    dirty: bool = true,
    /// TSInput read callbacks of the last parse — the zero-copy proof.
    reads: usize = 0,

    /// The parse running elsewhere, and the edits its text lacks.
    job: ?*ParseJob = null,
    since: std.ArrayList(ts.TSInputEdit) = .empty,

    /// The kinds each view of the document asked for last (`fillKindsFor`).
    windows: [SEATS]Window = @splat(.{}),

    /// Colours of the fenced code blocks seen last, by text and language.
    fences: std.AutoHashMapUnmanaged(u64, []u8) = .empty,
    fence_bytes: usize = 0,

    /// `LanguageUnavailable` for a language nothing here can colour.
    pub fn init(alloc: std.mem.Allocator, lang: Lang) Error!Highlighter {
        var out = Highlighter{ .alloc = alloc, .lang = lang };
        if (lang == .markdown) {
            out.md = markdown.Blocks.init(alloc);
            return out;
        }
        const grammars = lang.grammars();
        if (grammars.len == 0) return Error.LanguageUnavailable;
        out.layer = try Layer.init(grammars[0]);
        return out;
    }

    pub fn deinit(self: *Highlighter) void {
        self.dropJob();
        self.since.deinit(self.alloc);
        if (self.layer) |*l| l.deinit();
        if (self.md) |*m| m.deinit();
        for (&self.windows) |*w| w.kinds.deinit(self.alloc);
        self.clearFences();
        self.fences.deinit(self.alloc);
    }

    // ---- parsing ------------------------------------------------------

    /// Drop the tree — a wholesale document replacement (file reload,
    /// language change) has no incremental relationship to the old one.
    pub fn reset(self: *Highlighter) void {
        self.dropJob();
        if (self.layer) |*l| {
            if (l.tree) |t| ts.ts_tree_delete(t);
            l.tree = null;
            ts.ts_parser_reset(l.parser);
        }
        if (self.md) |*m| m.reset();
        self.parsed = false;
        self.dirty = true;
        self.dropWindows();
    }

    pub fn hasTree(self: *const Highlighter) bool {
        return self.primaryTree() != null;
    }

    /// Let the tree go and keep the colours last asked for: for a document
    /// nobody looks at. The next parse is a full one.
    pub fn rest(self: *Highlighter) void {
        self.dropJob();
        const layer = if (self.layer) |*l| l else return;
        if (layer.tree) |t| ts.ts_tree_delete(t);
        layer.tree = null;
        self.parsed = false;
        self.dirty = true;
    }

    const ReadState = struct {
        rope: *const Rope,
        reads: usize = 0,
        /// `clock.nowNs()` to give up at; 0 = never.
        until: u64 = 0,

        fn late(state: [*c]ts.TSParseState) callconv(.c) bool {
            const st: *ReadState = @ptrCast(@alignCast(state.*.payload.?));
            return st.until != 0 and clock.nowNs() > st.until;
        }
    };

    fn tsRead(
        payload: ?*anyopaque,
        byte_index: u32,
        _: ts.TSPoint,
        bytes_read: [*c]u32,
    ) callconv(.c) [*c]const u8 {
        const st: *ReadState = @ptrCast(@alignCast(payload.?));
        const n = st.rope.len();
        const idx: usize = byte_index;
        if (idx >= n) {
            bytes_read.* = 0;
            return null;
        }
        var it = st.rope.iterateRange(idx, n);
        const chunk = it.next() orelse {
            bytes_read.* = 0;
            return null;
        };
        st.reads += 1;
        bytes_read.* = @intCast(chunk.len);
        // Points INTO the rope leaf: valid until the next mutation, and
        // the rope cannot be mutated while ts_parser_parse runs.
        return chunk.ptr;
    }

    /// Replay `edits` (pre-transaction coordinates, sorted) onto the old
    /// tree. Call BEFORE `doc.applyTransaction` — `doc` must still be
    /// the pre-edit text.
    pub fn noteEdits(self: *Highlighter, doc: *const Document, edits: []const tr.Edit) void {
        self.dirty = true;
        if (self.md) |*m| {
            self.dropWindows();
            return m.noteEdits(&doc.rope, edits);
        }
        for (&self.windows) |*w| w.move(self.alloc, edits);
        const layer = &self.layer.?;
        if (layer.tree == null and self.job == null) return;
        // Back-to-front, exactly like Document.applyEdits: each edit is
        // in pre-transaction coordinates, so applying the LAST one first
        // keeps every earlier offset valid against the tree.
        var i = edits.len;
        while (i > 0) {
            i -= 1;
            const e = edits[i];
            const start_pt = pointAt(&doc.rope, e.offset);
            const edit = ts.TSInputEdit{
                .start_byte = @intCast(e.offset),
                .old_end_byte = @intCast(e.offset + e.deleted_len),
                .new_end_byte = @intCast(e.offset + e.inserted.len),
                .start_point = start_pt,
                .old_end_point = pointAt(&doc.rope, e.offset + e.deleted_len),
                .new_end_point = advancePoint(start_pt, e.inserted),
            };
            if (layer.tree) |t| ts.ts_tree_edit(t, &edit);
            if (self.job != null) self.since.append(self.alloc, edit) catch self.dropJob();
        }
    }

    fn dropWindows(self: *Highlighter) void {
        for (&self.windows) |*w| w.valid = false;
    }

    /// Wire this highlighter into `doc` so EVERY mutation path — typing,
    /// paste, replace-all, undo, redo — replays onto the trees without
    /// each call site remembering to. Clears when the document is
    /// replaced wholesale, so re-attach after a reload.
    pub fn attach(self: *Highlighter, doc: *Document) void {
        doc.addObserver(.{ .ctx = self, .before_apply = observeEdits });
    }

    fn observeEdits(ctx: *anyopaque, doc: *const Document, edits: []const tr.Edit) void {
        const self: *Highlighter = @ptrCast(@alignCast(ctx));
        self.noteEdits(doc, edits);
    }

    /// (Re-)parse `doc`, however long it takes. Incremental when a previous
    /// tree survived `noteEdits`; a full parse otherwise. Cheap to call when
    /// already current — it returns immediately.
    pub fn parse(self: *Highlighter, doc: *const Document) Error!void {
        _ = try self.parseFor(doc, 0);
    }

    /// `parse`, given up after `ns` nanoseconds (0 = never). @return false
    /// when it was: `startJob` is the way on.
    pub fn parseFor(self: *Highlighter, doc: *const Document, ns: u64) Error!bool {
        if (!self.isStale(doc)) return true;
        if (self.md) |*m| {
            try m.sync(&doc.rope);
        } else {
            const layer = &self.layer.?;
            var st = ReadState{ .rope = &doc.rope, .until = if (ns == 0) 0 else clock.nowNs() + ns };
            const input = ts.TSInput{ .payload = &st, .read = tsRead, .encoding = ts.TSInputEncodingUTF8, .decode = null };
            const tree = ts.ts_parser_parse_with_options(layer.parser, layer.tree, input, .{
                .payload = &st,
                .progress_callback = ReadState.late,
            }) orelse {
                ts.ts_parser_reset(layer.parser);
                return false;
            };
            layer.setTree(tree);
            self.reads = st.reads;
            self.dropJob();
        }
        self.landed(doc);
        return true;
    }

    fn landed(self: *Highlighter, doc: *const Document) void {
        self.revision = doc.revision;
        self.parsed = true;
        self.dirty = false;
        self.gen += 1;
        self.dropWindows();
    }

    /// A parse of `doc` as it stands for another thread to `run`; null
    /// while one is out already, or when there is nothing to parse.
    pub fn startJob(self: *Highlighter, doc: *const Document) ?*ParseJob {
        const layer = if (self.layer) |*l| l else return null;
        if (self.job != null or !self.isStale(doc)) return null;
        const a = ParseJob.alloc;
        const job = a.create(ParseJob) catch return null;
        job.* = .{
            .language = layer.def.language,
            .text = doc.rope.sliceAlloc(a, 0, doc.rope.len()) catch {
                a.destroy(job);
                return null;
            },
            .revision = doc.revision,
            .old = if (layer.tree) |t| ts.ts_tree_copy(t) else null,
        };
        self.job = job;
        self.since.clearRetainingCapacity();
        return job;
    }

    /// Take what `job` found. @return true when `doc` is current with it;
    /// false when edits came in meanwhile (or the job is not ours), and a
    /// further, now incremental, parse is due.
    pub fn finish(self: *Highlighter, job: *ParseJob, doc: *const Document) bool {
        if (self.job != job) return false;
        self.job = null;
        defer self.since.clearRetainingCapacity();
        const tree = job.new orelse return false;
        job.new = null;
        for (self.since.items) |*e| ts.ts_tree_edit(tree, e);
        self.layer.?.setTree(tree);
        if (self.since.items.len > 0 or job.revision != doc.revision) return false;
        self.landed(doc);
        return true;
    }

    fn dropJob(self: *Highlighter) void {
        if (self.job) |j| j.cancelled.store(true, .monotonic);
        self.job = null;
        self.since.clearRetainingCapacity();
    }

    /// True when the tree does not describe `doc` as it stands.
    pub fn isStale(self: *const Highlighter, doc: *const Document) bool {
        return !self.parsed or self.dirty or self.revision != doc.revision;
    }

    // ---- kinds --------------------------------------------------------

    /// Kind byte per document byte of [start, end). `out.len` must be
    /// `end - start`. While the tree lags `doc` this answers with the last
    /// colours, moved along with the edits, or with `error.Stale` where
    /// there are none; the caller then renders unhighlighted.
    pub fn fillKinds(
        self: *Highlighter,
        doc: *const Document,
        start: usize,
        end: usize,
        out: []u8,
    ) Error!void {
        return self.fillKindsFor(0, doc, start, end, out);
    }

    /// `fillKinds` for one of several views of the document, which look at
    /// different places of it.
    pub fn fillKindsFor(
        self: *Highlighter,
        seat: usize,
        doc: *const Document,
        start: usize,
        end: usize,
        out: []u8,
    ) Error!void {
        std.debug.assert(out.len == end - start);
        const win = &self.windows[seat];
        const inside = win.valid and start >= win.start and end <= win.start + win.kinds.items.len;
        if (!inside) {
            if (self.isStale(doc)) return Error.Stale;
            if (out.len == 0) return;
            // Coming from below, the next line asked for is above this one.
            const up = win.valid and start < win.start;
            const from = if (up) start -| WINDOW_BYTES / 2 else start;
            const to = @min(doc.rope.len(), @max(end, from + WINDOW_BYTES));
            win.valid = false;
            try win.kinds.resize(self.alloc, to - from);
            try self.paint(doc, from, win.kinds.items);
            win.start = from;
            win.valid = true;
        }
        const off = start - win.start;
        @memcpy(out, win.kinds.items[off .. off + out.len]);
    }

    /// `fillKinds` for somebody who reads far from the text on screen (a
    /// minimap): straight into `out`, the window on screen left alone.
    pub fn paintKinds(self: *Highlighter, doc: *const Document, start: usize, out: []u8) Error!void {
        if (self.isStale(doc)) return Error.Stale;
        try self.paint(doc, start, out);
    }

    fn paint(self: *Highlighter, doc: *const Document, start: usize, out: []u8) Error!void {
        if (self.md) |*m| return m.paint(&doc.rope, start, out, .{ .ctx = self, .paint = paintFence });
        const layer = self.layer.?;
        @memset(out, 0);
        const tree = layer.tree orelse return;
        try paintTree(self.alloc, .{ .rope = &doc.rope }, layer.def, tree, start, out);
    }

    /// Longest fenced block coloured in its own language, and how much of
    /// the result is kept.
    const FENCE_MAX = 32 * 1024;
    const FENCES_MAX = 256 * 1024;

    fn clearFences(self: *Highlighter) void {
        var it = self.fences.valueIterator();
        while (it.next()) |k| self.alloc.free(k.*);
        self.fences.clearRetainingCapacity();
        self.fence_bytes = 0;
    }

    fn paintFence(ctx: *anyopaque, name: []const u8, text: []const u8, kinds: []u8) void {
        const self: *Highlighter = @ptrCast(@alignCast(ctx));
        const lang = languages.byFenceName(name) orelse return;
        if (lang.grammars().len == 0 or text.len > FENCE_MAX) return;
        const key = std.hash.Wyhash.hash(@intFromEnum(lang), text);
        if (self.fences.get(key)) |have| if (have.len == kinds.len) return @memcpy(kinds, have);

        const def = LayerDef.of(lang.grammars()[0]) catch return;
        const parser = newParser(def.language) catch return;
        defer ts.ts_parser_delete(parser);
        const tree = ts.ts_parser_parse_string(parser, null, text.ptr, @intCast(text.len)) orelse return;
        defer ts.ts_tree_delete(tree);
        @memset(kinds, 0);
        paintTree(self.alloc, .{ .flat = text }, def, tree, 0, kinds) catch return;

        if (self.fence_bytes + kinds.len > FENCES_MAX) self.clearFences();
        const keep = self.alloc.dupe(u8, kinds) catch return;
        self.fences.putNoClobber(self.alloc, key, keep) catch return self.alloc.free(keep);
        self.fence_bytes += keep.len;
    }

    /// Paint a tree's captures over [ws, ws + out.len). Painting order is
    /// (start asc, end desc, pattern index asc), so the LAST thing
    /// written — and therefore the winner — is the innermost node, and
    /// among equal ranges the pattern declared LATEST.
    ///
    /// That order is not arbitrary: the pinned queries are written in
    /// the nvim convention, where a later, more specific pattern
    /// refines an earlier catch-all. tree-sitter-c opens with
    /// `(identifier) @variable` and only then adds
    /// `((identifier) @constant (#match? ...))` — first-pattern-wins
    /// would make the second line dead code.
    ///
    /// Painting into a flat byte array (rather than merging span lists)
    /// is fine because a window is a few tens of KB.
    fn paintTree(
        alloc: std.mem.Allocator,
        text: Text,
        def: *const LayerDef,
        tree: *const ts.TSTree,
        ws: usize,
        out: []u8,
    ) Error!void {
        const we = ws + out.len;
        const cursor = ts.ts_query_cursor_new() orelse return;
        defer ts.ts_query_cursor_delete(cursor);
        _ = ts.ts_query_cursor_set_byte_range(cursor, @intCast(ws), @intCast(we));
        const root = ts.ts_tree_root_node(tree);
        ts.ts_query_cursor_exec(cursor, def.query, root);

        const Item = struct {
            start: u32,
            end: u32,
            pat: u16,
            kind: Kind,
        };
        var items: std.ArrayList(Item) = .empty;
        defer items.deinit(alloc);

        var m: ts.TSQueryMatch = undefined;
        while (ts.ts_query_cursor_next_match(cursor, &m)) {
            const caps = if (m.capture_count == 0) &[_]ts.TSQueryCapture{} else m.captures[0..m.capture_count];
            if (!predicatesHold(text, def, m.pattern_index, caps)) continue;
            for (caps) |cap| {
                const kind = if (cap.index < def.capture_kinds.len)
                    def.capture_kinds[cap.index]
                else
                    .none;
                if (kind == .none) continue;
                const s = ts.ts_node_start_byte(cap.node);
                const e = ts.ts_node_end_byte(cap.node);
                if (e <= s) continue;
                try items.append(alloc, .{
                    .start = s,
                    .end = e,
                    .pat = @intCast(m.pattern_index),
                    .kind = kind,
                });
            }
        }

        std.mem.sort(Item, items.items, {}, struct {
            fn lt(_: void, a: Item, b: Item) bool {
                if (a.start != b.start) return a.start < b.start;
                if (a.end != b.end) return a.end > b.end;
                return a.pat < b.pat;
            }
        }.lt);

        for (items.items) |it| {
            const s = @max(@as(usize, it.start), ws);
            const e = @min(@as(usize, it.end), we);
            if (e <= s) continue;
            @memset(out[s - ws .. e - ws], @intFromEnum(it.kind));
        }
    }

    fn predicatesHold(
        source: Text,
        def: *const LayerDef,
        pattern_index: u32,
        caps: []const ts.TSQueryCapture,
    ) bool {
        if (pattern_index >= def.preds.len) return true;
        const preds = def.preds[pattern_index];
        if (preds.len == 0) return true;
        var buf: [PRED_TEXT_MAX]u8 = undefined;
        for (preds) |p| {
            if (p.kind == .ignored) continue;
            const node = nodeForCapture(caps, p.capture) orelse continue;
            const s = ts.ts_node_start_byte(node);
            const e = ts.ts_node_end_byte(node);
            const text = source.read(s, e, &buf);
            const ok = switch (p.kind) {
                .eq => p.args.len > 0 and std.mem.eql(u8, text, p.args[0]),
                .not_eq => p.args.len > 0 and !std.mem.eql(u8, text, p.args[0]),
                .any_of => anyOf(p.args, text),
                .not_any_of => !anyOf(p.args, text),
                .match => p.matcher != null and p.matcher.?.matches(text),
                .not_match => p.matcher != null and !p.matcher.?.matches(text),
                .ignored => true,
            };
            if (!ok) return false;
        }
        return true;
    }

    fn anyOf(args: []const []u8, text: []const u8) bool {
        for (args) |a| {
            if (std.mem.eql(u8, a, text)) return true;
        }
        return false;
    }

    fn nodeForCapture(caps: []const ts.TSQueryCapture, id: u32) ?ts.TSNode {
        for (caps) |cap| {
            if (cap.index == id) return cap.node;
        }
        return null;
    }

    /// Spans for [start, end), coalesced and excluding `.none` — the
    /// test-facing / tooling view of `fillKinds`. Caller owns the slice.
    pub fn spansAlloc(
        self: *Highlighter,
        alloc: std.mem.Allocator,
        doc: *const Document,
        start: usize,
        end: usize,
    ) Error![]Span {
        const kinds = try alloc.alloc(u8, end - start);
        defer alloc.free(kinds);
        try self.fillKinds(doc, start, end, kinds);
        var out: std.ArrayList(Span) = .empty;
        errdefer out.deinit(alloc);
        var i: usize = 0;
        while (i < kinds.len) {
            const k = kinds[i];
            var j = i + 1;
            while (j < kinds.len and kinds[j] == k) j += 1;
            if (k != 0) {
                try out.append(alloc, .{
                    .start = @intCast(start + i),
                    .end = @intCast(start + j),
                    .kind = @enumFromInt(k),
                });
            }
            i = j;
        }
        return out.toOwnedSlice(alloc);
    }

    /// Kind at one byte (convenience for tests and hover tooling).
    pub fn kindAt(self: *Highlighter, doc: *const Document, offset: usize) Error!Kind {
        var one: [1]u8 = .{0};
        try self.fillKinds(doc, offset, offset + 1, &one);
        return @enumFromInt(one[0]);
    }

    // ==================================================================
    // Structural queries (brackets / folds / expand-selection)
    // ==================================================================
    //
    // These read the SAME trees the highlighting does — there is no
    // second parser and no hand-rolled brace scanner on this path (the
    // no-tree fallbacks are lexical.zig, by the language's row, and
    // structure.zig's plain-text scanner).
    //
    // All of them are O(tree depth) or O(nodes intersecting the byte
    // range asked for), never O(document): a per-frame call from the
    // renderer may only ever pay for the viewport. `Error.Stale` is
    // returned on exactly the same condition `fillKinds` uses, so a
    // caller can never act on last revision's structure.

    /// Nodes a range walk will visit before giving up. A pathological
    /// tree (minified JSON on one line) must not turn a fold-all into a
    /// multi-second stall; the list is simply truncated.
    pub const WALK_BUDGET: usize = 200_000;

    /// The tree structural queries read; Markdown has none and answers
    /// each of them from its lines.
    fn primaryTree(self: *const Highlighter) ?*ts.TSTree {
        return (self.layer orelse return null).tree;
    }

    /// Root of the primary tree as a walkable cursor, or null when
    /// nothing has parsed yet. `Error.Stale` on a lagging highlighter,
    /// exactly like every other structural query.
    pub fn rootNode(self: *const Highlighter, doc: *const Document) Error!?TreeNode {
        if (self.isStale(doc)) return Error.Stale;
        const tree = self.primaryTree() orelse return null;
        const root = ts.ts_tree_root_node(tree);
        if (ts.ts_node_is_null(root)) return null;
        return TreeNode{ .raw = root };
    }

    /// Matched bracket pair for a caret at `offset`, resolved through
    /// the tree.
    ///
    /// The tree is what makes this correct where a scanner is not: a
    /// bracket byte inside a string or a comment is not a leaf of its
    /// own (the whole literal is one token), so the leaf-identity test
    /// below rejects it and we report NO pair rather than a wrong one.
    /// Null therefore means "no pair here", which is the honest answer
    /// for `"a ( b"` — and the caller does not fall back to the
    /// scanner when a tree exists, or that correctness would be undone.
    pub fn bracketAt(self: *Highlighter, doc: *const Document, offset: usize) Error!?BracketPair {
        if (self.isStale(doc)) return Error.Stale;
        if (self.md) |*m| return m.bracketAt(&doc.rope, offset);
        const tree = self.primaryTree() orelse return null;
        const root = ts.ts_tree_root_node(tree);
        if (ts.ts_node_is_null(root)) return null;

        var probes: [2]usize = undefined;
        var n_probes: usize = 0;
        if (offset < doc.rope.len()) {
            probes[n_probes] = offset;
            n_probes += 1;
        }
        if (offset > 0) {
            probes[n_probes] = offset - 1;
            n_probes += 1;
        }
        for (probes[0..n_probes]) |pos| {
            const ch = structure.byteAt(&doc.rope, pos) orelse continue;
            const kind = structure.classifyBracket(ch) orelse continue;
            if (self.pairAtLeaf(doc, root, pos, kind)) |pair| return pair;
        }
        return null;
    }

    fn pairAtLeaf(
        self: *Highlighter,
        doc: *const Document,
        root: ts.TSNode,
        pos: usize,
        kind: structure.BracketKind,
    ) ?BracketPair {
        _ = self;
        const leaf = ts.ts_node_descendant_for_byte_range(root, @intCast(pos), @intCast(pos + 1));
        if (ts.ts_node_is_null(leaf)) return null;
        // The bracket must BE a leaf token: inside a string or comment
        // the smallest node covering it is the whole literal, which
        // fails this test — that is the string/comment defence.
        if (ts.ts_node_start_byte(leaf) != pos or ts.ts_node_end_byte(leaf) != pos + 1) return null;
        const parent = ts.ts_node_parent(leaf);
        if (ts.ts_node_is_null(parent)) return null;

        const want: u8 = if (kind.opening) structure.CLOSERS[kind.idx] else structure.OPENERS[kind.idx];
        var found: ?usize = null;
        var cursor = ts.ts_tree_cursor_new(parent);
        defer ts.ts_tree_cursor_delete(&cursor);
        var more = ts.ts_tree_cursor_goto_first_child(&cursor);
        while (more) : (more = ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            const child = ts.ts_tree_cursor_current_node(&cursor);
            const s = ts.ts_node_start_byte(child);
            const e = ts.ts_node_end_byte(child);
            if (e != s + 1) continue;
            if (kind.opening and s <= pos) continue;
            if (!kind.opening and s >= pos) continue;
            const b = structure.byteAt(&doc.rope, s) orelse continue;
            if (b != want) continue;
            // Opener: the FIRST matching closer after it. Closer: the
            // LAST matching opener before it. Both are direct siblings,
            // so nesting lives in grandchildren and cannot confuse us.
            if (kind.opening) {
                found = s;
                break;
            }
            found = s;
        }
        const other = found orelse return null;
        return if (kind.opening)
            .{ .open = .{ .start = pos, .end = pos + 1 }, .close = .{ .start = other, .end = other + 1 } }
        else
            .{ .open = .{ .start = other, .end = other + 1 }, .close = .{ .start = pos, .end = pos + 1 } };
    }

    /// Smallest node STRICTLY containing [start, end) — the target of
    /// one expand-selection step. Null at the root (nothing left to
    /// expand to).
    pub fn expandRange(
        self: *Highlighter,
        doc: *const Document,
        start: usize,
        end: usize,
    ) Error!?structure.Range {
        if (self.isStale(doc)) return Error.Stale;
        if (self.md) |*m| return m.expand(&doc.rope, start, end);
        const tree = self.primaryTree() orelse return null;
        const root = ts.ts_tree_root_node(tree);
        if (ts.ts_node_is_null(root)) return null;
        var node = ts.ts_node_named_descendant_for_byte_range(root, @intCast(start), @intCast(end));
        if (ts.ts_node_is_null(node)) node = root;
        while (true) {
            const s: usize = ts.ts_node_start_byte(node);
            const e: usize = ts.ts_node_end_byte(node);
            if (s <= start and e >= end and (s < start or e > end))
                return .{ .start = s, .end = e };
            const parent = ts.ts_node_parent(node);
            if (ts.ts_node_is_null(parent)) return null;
            node = parent;
        }
    }

    /// Foldable region headed by `line`, or null.
    ///
    /// Resolved by walking UP from the line's first non-blank byte, so
    /// it costs O(tree depth) — this is the call the fold state's
    /// re-resolve makes once per fold after every edit.
    pub fn foldRegionAtLine(
        self: *Highlighter,
        doc: *const Document,
        line: usize,
    ) Error!?FoldRegion {
        if (self.isStale(doc)) return Error.Stale;
        if (self.md) |*m| return m.foldAt(&doc.rope, line);
        const tree = self.primaryTree() orelse return null;
        const root = ts.ts_tree_root_node(tree);
        if (ts.ts_node_is_null(root)) return null;
        const off = structure.firstNonBlankOffset(doc, line);
        var node = ts.ts_node_descendant_for_byte_range(root, @intCast(off), @intCast(off));
        if (ts.ts_node_is_null(node)) return null;
        while (true) {
            // The INNERMOST region headed here, matching
            // structure.normalizeRegions' narrowest-wins rule (see the
            // rationale there) so the gutter marker and this resolver
            // can never disagree about what line N folds.
            if (foldOf(doc, node)) |r| {
                if (r.start_line == line) return r;
            }
            const parent = ts.ts_node_parent(node);
            if (ts.ts_node_is_null(parent)) break;
            node = parent;
        }
        return null;
    }

    /// The innermost foldable region containing `offset` whose header
    /// is a DIFFERENT line — "fold the block I am inside".
    pub fn foldRegionEnclosing(
        self: *Highlighter,
        doc: *const Document,
        offset: usize,
    ) Error!?FoldRegion {
        if (self.isStale(doc)) return Error.Stale;
        if (self.md) |*m| return m.foldAround(&doc.rope, doc.rope.newlinesBefore(offset));
        const tree = self.primaryTree() orelse return null;
        const root = ts.ts_tree_root_node(tree);
        if (ts.ts_node_is_null(root)) return null;
        const line = doc.rope.offsetToLineCol(offset).line;
        var node = ts.ts_node_descendant_for_byte_range(root, @intCast(offset), @intCast(offset));
        if (ts.ts_node_is_null(node)) return null;
        while (true) {
            if (foldOf(doc, node)) |r| {
                if (r.start_line < line and r.end_line >= line) return r;
            }
            const parent = ts.ts_node_parent(node);
            if (ts.ts_node_is_null(parent)) return null;
            node = parent;
        }
    }

    /// Every foldable region whose HEADER byte lies in [from, to).
    /// Caller owns the slice; it is normalized (sorted, one per header).
    ///
    /// Pass the viewport's byte range for gutter markers and the whole
    /// document for fold-all. The walk prunes any subtree that does not
    /// intersect the range, so the viewport call is O(visible nodes).
    pub fn foldRegionsIn(
        self: *Highlighter,
        alloc: std.mem.Allocator,
        doc: *const Document,
        from: usize,
        to: usize,
    ) Error![]FoldRegion {
        if (self.isStale(doc)) return Error.Stale;
        var out: std.ArrayList(FoldRegion) = .empty;
        errdefer out.deinit(alloc);
        if (self.md) |*m| {
            var line = doc.rope.newlinesBefore(from);
            if (doc.rope.lineToOffset(line) < from) line += 1;
            while (line < doc.rope.lineCount() and doc.rope.lineToOffset(line) < to) : (line += 1) {
                if (m.foldAt(&doc.rope, line)) |fold| try out.append(alloc, fold);
            }
            return out.toOwnedSlice(alloc);
        }
        const tree = self.primaryTree() orelse return out.toOwnedSlice(alloc);
        const root = ts.ts_tree_root_node(tree);
        if (!ts.ts_node_is_null(root) and ts.ts_node_end_point(root).row > 0) {
            var budget: usize = WALK_BUDGET;
            var cursor = ts.ts_tree_cursor_new(root);
            defer ts.ts_tree_cursor_delete(&cursor);
            try collectFolds(alloc, doc, &cursor, from, to, &out, &budget, 0);
        }
        const kept = structure.normalizeRegions(out.items);
        out.shrinkRetainingCapacity(kept.len);
        return out.toOwnedSlice(alloc);
    }

    /// A node's fold region, or null when it does not hide a line.
    ///
    /// A last line that OPENS with a closer (`}`, `)`, `]`, `end`, `fi`,
    /// `</tag>`) stays visible, which is what makes a folded `fn f() {`
    /// still show its `}`. Any other last line is body and is hidden
    /// with the rest: a Python or YAML block has no closer, and keeping
    /// its last line visible folded a body down to its final statement.
    fn foldOf(doc: *const Document, node: ts.TSNode) ?FoldRegion {
        const sp = ts.ts_node_start_point(node);
        const ep = ts.ts_node_end_point(node);
        // Ending at column 0 means the last row holds none of the node.
        const last_row: usize = if (ep.column == 0 and ep.row > 0) ep.row - 1 else ep.row;
        const end = if (lineOpensWithCloser(doc, last_row)) last_row -| 1 else last_row;
        if (end <= sp.row) return null;
        return .{ .start_line = sp.row, .end_line = end };
    }

    fn lineOpensWithCloser(doc: *const Document, line: usize) bool {
        if (line >= doc.rope.lineCount()) return false;
        const off = structure.firstNonBlankOffset(doc, line);
        var buf: [8]u8 = undefined;
        const end = @min(off + buf.len, doc.rope.len());
        var w: usize = 0;
        var it = doc.rope.iterateRange(off, end);
        while (it.next()) |chunk| {
            @memcpy(buf[w .. w + chunk.len], chunk);
            w += chunk.len;
        }
        const head = buf[0..w];
        if (head.len == 0) return false;
        if (std.mem.indexOfScalar(u8, ")]}", head[0]) != null) return true;
        if (std.mem.startsWith(u8, head, "</")) return true;
        for ([_][]const u8{ "end", "fi", "done", "esac" }) |kw| {
            if (std.mem.startsWith(u8, head, kw) and
                (head.len == kw.len or !(std.ascii.isAlphanumeric(head[kw.len]) or head[kw.len] == '_'))) return true;
        }
        return false;
    }

    /// Recursion depth cap. Grammars nest a few tens deep at worst;
    /// this only exists so a pathological input cannot blow the stack.
    const WALK_DEPTH: usize = 256;

    /// By cursor: asking a node for its i-th child counts from the first
    /// one every time, which a long list turns into minutes.
    fn collectFolds(
        alloc: std.mem.Allocator,
        doc: *const Document,
        cursor: *ts.TSTreeCursor,
        from: usize,
        to: usize,
        out: *std.ArrayList(FoldRegion),
        budget: *usize,
        depth: usize,
    ) Error!void {
        if (depth >= WALK_DEPTH) return;
        if (ts.ts_tree_cursor_goto_first_child_for_byte(cursor, @intCast(from)) < 0) return;
        while (budget.* > 0) {
            budget.* -= 1;
            const child = ts.ts_tree_cursor_current_node(cursor);
            const s: usize = ts.ts_node_start_byte(child);
            if (s >= to) break;
            // What is on one line hides none, and holds nothing that does.
            if (ts.ts_node_end_byte(child) > from and ts.ts_node_end_point(child).row > ts.ts_node_start_point(child).row) {
                if (s >= from) {
                    if (foldOf(doc, child)) |r| try out.append(alloc, r);
                }
                try collectFolds(alloc, doc, cursor, from, to, out, budget, depth + 1);
            }
            if (!ts.ts_tree_cursor_goto_next_sibling(cursor)) break;
        }
        _ = ts.ts_tree_cursor_goto_parent(cursor);
    }
};

/// Copy [s, e) out of the rope into `buf`, truncating at its capacity.
fn readText(rope: *const Rope, s: u32, e: u32, buf: []u8) []const u8 {
    const end = @min(@as(usize, e), @as(usize, s) + buf.len);
    if (end <= s) return buf[0..0];
    var it = rope.iterateRange(s, end);
    var w: usize = 0;
    while (it.next()) |chunk| {
        @memcpy(buf[w .. w + chunk.len], chunk);
        w += chunk.len;
    }
    return buf[0..w];
}

fn pointAt(rope: *const Rope, offset: usize) ts.TSPoint {
    const lc = rope.offsetToLineCol(offset);
    return .{ .row = @intCast(lc.line), .column = @intCast(lc.col) };
}

fn advancePoint(start: ts.TSPoint, inserted: []const u8) ts.TSPoint {
    var row = start.row;
    var col = start.column;
    for (inserted) |b| {
        if (b == '\n') {
            row += 1;
            col = 0;
        } else col += 1;
    }
    return .{ .row = row, .column = col };
}

// ======================================================================
// Tests
// ======================================================================

const testing = std.testing;
const growth = @import("../util/growth.zig");

test "syntax: every pinned grammar loads and every capture has a palette home" {
    const a = testing.allocator;
    for (std.enums.values(Grammar)) |g| {
        const spec = layerSpec(g);
        const language = spec.language() orelse {
            std.debug.print("grammar {s}: no language\n", .{@tagName(g)});
            return error.LanguageUnavailable;
        };
        // The runtime accepts ABI 13..15; a grammar outside it would
        // load as null above, but say which bound it broke.
        const abi = ts.ts_language_abi_version(language);
        try testing.expect(abi >= ts.TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION and abi <= ts.TREE_SITTER_LANGUAGE_VERSION);
        var err_off: u32 = 0;
        var err_type: ts.TSQueryError = ts.TSQueryErrorNone;
        const query = ts.ts_query_new(language, spec.query.ptr, @intCast(spec.query.len), &err_off, &err_type) orelse {
            const ctx_end = @min(spec.query.len, err_off + 60);
            std.debug.print("grammar {s}: query error {d} at {d}: {s}\n", .{ @tagName(g), err_type, err_off, spec.query[err_off..ctx_end] });
            return error.QueryInvalid;
        };
        defer ts.ts_query_delete(query);
        const n_caps = ts.ts_query_capture_count(query);
        for (0..n_caps) |ci| {
            var len: u32 = 0;
            const p = ts.ts_query_capture_name_for_id(query, @intCast(ci), &len) orelse continue;
            const name = p[0..len];
            if (kindForCapture(name) == null) {
                std.debug.print("grammar {s}: capture @{s} has no palette home\n", .{ @tagName(g), name });
                return error.UnmappedCapture;
            }
        }
    }
    // And every language with a grammar builds a working highlighter.
    for (std.enums.values(Lang)) |l| {
        if (!l.hasGrammar()) {
            try testing.expectError(Error.LanguageUnavailable, Highlighter.init(a, l));
            continue;
        }
        var hl = try Highlighter.init(a, l);
        hl.deinit();
    }
}

/// Parse `src` as `lang` and assert the kind at the first occurrence of
/// each needle.
fn expectKinds(lang: Lang, src: []const u8, cases: []const struct { []const u8, Kind }) !void {
    const a = testing.allocator;
    var doc = try openDoc(src);
    defer doc.deinit();
    var hl = try Highlighter.init(a, lang);
    defer hl.deinit();
    try hl.parse(&doc);
    for (cases) |c| {
        const got = try kindOfFirst(&hl, &doc, src, c[0]);
        if (got != c[1]) {
            std.debug.print("{s}: '{s}' is {s}, want {s}\n", .{ @tagName(lang), c[0], @tagName(got), @tagName(c[1]) });
            return error.WrongKind;
        }
    }
}

test "syntax: new grammars paint keywords, strings, comments and functions" {
    try expectKinds(.python,
        \\import os
        \\# note
        \\def greet(name):
        \\    return f"hi {name}"
        \\
    , &.{ .{ "import", .keyword }, .{ "# note", .comment }, .{ "def", .keyword }, .{ "greet", .function }, .{ "\"hi", .string } });
    try expectKinds(.rust,
        \\// doc
        \\fn main() { let s = "x"; }
        \\
    , &.{ .{ "// doc", .comment }, .{ "fn", .keyword }, .{ "main", .function }, .{ "\"x\"", .string } });
    try expectKinds(.cpp,
        \\#include <vector>
        \\namespace sk { class W { public: int f(); }; }
        \\
    , &.{ .{ "#include", .keyword }, .{ "namespace", .keyword }, .{ "class", .keyword }, .{ "int", .type } });
    try expectKinds(.javascript, "const f = () => 'q'; // c\n", &.{ .{ "const", .keyword }, .{ "'q'", .string }, .{ "// c", .comment } });
    try expectKinds(.typescript, "interface P { x: number }\nfunction g(): string { return \"s\" }\n", &.{ .{ "interface", .keyword }, .{ "number", .type }, .{ "function", .keyword }, .{ "\"s\"", .string } });
    try expectKinds(.typescriptreact, "const el = <div className=\"a\">hi</div>;\n", &.{ .{ "const", .keyword }, .{ "\"a\"", .string } });
    try expectKinds(.shell, "#!/bin/sh\n# c\necho \"$HOME\"\nif true; then :; fi\n", &.{ .{ "# c", .comment }, .{ "\"$HOME\"", .string }, .{ "if", .keyword } });
    try expectKinds(.go, "package main\n// c\nfunc main() { s := \"x\" }\n", &.{ .{ "package", .keyword }, .{ "// c", .comment }, .{ "func", .keyword }, .{ "\"x\"", .string } });
    try expectKinds(.java, "class A { int f() { return 1; } }\n", &.{ .{ "class", .keyword }, .{ "1", .number } });
    try expectKinds(.lua, "local x = 'y' -- c\n", &.{ .{ "local", .keyword }, .{ "'y'", .string }, .{ "-- c", .comment } });
    try expectKinds(.css, "a { color: red; } /* c */\n", &.{ .{ "color", .property }, .{ "/* c */", .comment } });
    try expectKinds(.html, "<!-- c -->\n<p class=\"x\">t</p>\n", &.{ .{ "<!-- c -->", .comment }, .{ "p class", .keyword }, .{ "class", .attribute } });
    try expectKinds(.toml, "# c\n[a]\nk = \"v\"\nn = 1\n", &.{ .{ "# c", .comment }, .{ "\"v\"", .string }, .{ "1", .number } });
    try expectKinds(.yaml, "# c\nkey: \"v\"\nn: 1\n", &.{ .{ "# c", .comment }, .{ "\"v\"", .string } });
    try expectKinds(.make, "# c\nall: x\n\tcc -o $@ $<\n", &.{.{ "# c", .comment }});
    try expectKinds(.dockerfile, "# c\nFROM alpine\nRUN echo hi\n", &.{ .{ "# c", .comment }, .{ "FROM", .keyword }, .{ "RUN", .keyword } });
    try expectKinds(.xml, "<?xml version=\"1.0\"?>\n<!-- c -->\n<a b=\"c\"/>\n", &.{.{ "<!-- c -->", .comment }});
    try expectKinds(.diff, "--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old\n+new\n", &.{ .{ "old", .deleted }, .{ "new", .inserted } });
}

test "syntax: tree bracket matching ignores string brackets in every new grammar" {
    const a = testing.allocator;
    const Case = struct { lang: Lang, src: []const u8 };
    const cases = [_]Case{
        .{ .lang = .python, .src = "f(\"(\", x)\n" },
        .{ .lang = .rust, .src = "fn f() { g(\"(\"); }\n" },
        .{ .lang = .cpp, .src = "int f() { return g(\"(\"); }\n" },
        .{ .lang = .javascript, .src = "f(\"(\", x);\n" },
        .{ .lang = .typescript, .src = "f(\"(\", x);\n" },
        .{ .lang = .typescriptreact, .src = "f(\"(\", x);\n" },
        .{ .lang = .shell, .src = "f() { echo \"(\"; }\n" },
        .{ .lang = .go, .src = "package p\nfunc f() { g(\"(\") }\n" },
        .{ .lang = .java, .src = "class A { void f() { g(\"(\"); } }\n" },
        .{ .lang = .lua, .src = "f(\"(\", x)\n" },
        .{ .lang = .css, .src = "a { content: \"(\"; }\n" },
        .{ .lang = .toml, .src = "a = [\"[\", 1]\n" },
        .{ .lang = .yaml, .src = "a: [\"[\", 1]\n" },
    };
    for (cases) |c| {
        var doc = try openDoc(c.src);
        defer doc.deinit();
        var hl = try Highlighter.init(a, c.lang);
        defer hl.deinit();
        try hl.parse(&doc);
        const in_string = std.mem.indexOf(u8, c.src, "\"").? + 1;
        if (try hl.bracketAt(&doc, in_string)) |p| {
            // A pair may still be found through the byte BEFORE the
            // caret, but never one that starts inside the literal.
            if (p.open.start == in_string or p.close.start == in_string) {
                std.debug.print("{s}: bracket inside a string matched\n", .{@tagName(c.lang)});
                return error.StringBracketMatched;
            }
        }
        // The first real opener in the source pairs with something.
        var first: ?usize = null;
        for (c.src, 0..) |ch, i| {
            if (i >= in_string - 1 and i <= in_string + 1) continue;
            if (ch == '(' or ch == '{' or ch == '[') {
                first = i;
                break;
            }
        }
        const open = first orelse continue;
        const p = (try hl.bracketAt(&doc, open)) orelse {
            std.debug.print("{s}: no pair for the opener at {d}\n", .{ @tagName(c.lang), open });
            return error.NoPair;
        };
        try testing.expectEqual(open, p.open.start);
    }
}

test "syntax: capture names fold onto the fixed palette" {
    try testing.expectEqual(Kind.keyword, kindForCapture("keyword").?);
    try testing.expectEqual(Kind.keyword, kindForCapture("keyword.import").?);
    try testing.expectEqual(Kind.keyword, kindForCapture("keyword.function.weird").?);
    // A refinement with its own entry beats the parent.
    try testing.expectEqual(Kind.operator, kindForCapture("keyword.operator").?);
    try testing.expectEqual(Kind.constant, kindForCapture("variable.builtin").?);
    try testing.expectEqual(Kind.property, kindForCapture("variable.member").?);
    try testing.expectEqual(Kind.variable, kindForCapture("variable.parameter").?);
    try testing.expectEqual(Kind.heading, kindForCapture("markup.heading.1").?);
    try testing.expectEqual(Kind.escape, kindForCapture("string.escape").?);
    try testing.expectEqual(Kind.none, kindForCapture("spell").?);
    try testing.expect(kindForCapture("totally.unknown") == null);
}

test "syntax: pattern normalization expands both regex and lua classes" {
    const a = testing.allocator;
    const r = try normalizePattern(a, "^[A-Z][A-Z\\d_]*$");
    defer a.free(r);
    try testing.expectEqualStrings("^[A-Z][A-Z0-9_]*$", r);

    const l = try normalizePattern(a, "^%a%w*$");
    defer a.free(l);
    try testing.expectEqualStrings("^[a-zA-Z][a-zA-Z0-9_]*$", l);

    // A whole-pattern word list is distributed over its alternatives,
    // so `install` is not a builtin because it contains `all`.
    const w = try normalizePattern(a, "^(all|len|__import__)$");
    defer a.free(w);
    try testing.expectEqualStrings("^all$|^len$|^__import__$", w);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const m = try pattern.compile(arena.allocator(), w, false);
    try testing.expect(m.matches("len"));
    try testing.expect(!m.matches("install"));
    try testing.expect(!m.matches("lens"));
}

fn openDoc(text: []const u8) !Document {
    return Document.initFromBytes(testing.allocator, text);
}

/// Kind of the first occurrence of `needle` in `text`.
fn kindOfFirst(hl: *Highlighter, doc: *const Document, text: []const u8, needle: []const u8) !Kind {
    const at = std.mem.indexOf(u8, text, needle) orelse return error.NeedleNotFound;
    return hl.kindAt(doc, at);
}

const ZIG_SRC =
    \\const std = @import("std");
    \\// a comment
    \\pub fn main() void {
    \\    const n: u32 = 42;
    \\    std.debug.print("hi\n", .{n});
    \\}
    \\
;

test "syntax: zig spans classify keywords, strings, numbers, comments" {
    const a = testing.allocator;
    var doc = try openDoc(ZIG_SRC);
    defer doc.deinit();
    var hl = try Highlighter.init(a, .zig);
    defer hl.deinit();
    try hl.parse(&doc);

    try testing.expectEqual(Kind.keyword, try kindOfFirst(&hl, &doc, ZIG_SRC, "const"));
    try testing.expectEqual(Kind.keyword, try kindOfFirst(&hl, &doc, ZIG_SRC, "pub"));
    try testing.expectEqual(Kind.string, try kindOfFirst(&hl, &doc, ZIG_SRC, "\"std\""));
    try testing.expectEqual(Kind.comment, try kindOfFirst(&hl, &doc, ZIG_SRC, "// a comment"));
    try testing.expectEqual(Kind.number, try kindOfFirst(&hl, &doc, ZIG_SRC, "42"));
    try testing.expectEqual(Kind.type, try kindOfFirst(&hl, &doc, ZIG_SRC, "u32"));

    // The span list is sorted, non-overlapping and never `.none`.
    const spans = try hl.spansAlloc(a, &doc, 0, doc.rope.len());
    defer a.free(spans);
    try testing.expect(spans.len > 8);
    var prev: u32 = 0;
    for (spans) |s| {
        try testing.expect(s.start >= prev);
        try testing.expect(s.end > s.start);
        try testing.expect(s.kind != .none);
        prev = s.end;
    }
}

test "syntax: c spans and the #match? constant predicate" {
    const a = testing.allocator;
    const src =
        \\#include <stdio.h>
        \\/* block */
        \\int main(void) {
        \\    int lower = MAX_THING + 7;
        \\    return 0;
        \\}
        \\
    ;
    var doc = try openDoc(src);
    defer doc.deinit();
    var hl = try Highlighter.init(a, .c);
    defer hl.deinit();
    try hl.parse(&doc);

    try testing.expectEqual(Kind.keyword, try kindOfFirst(&hl, &doc, src, "#include"));
    try testing.expectEqual(Kind.comment, try kindOfFirst(&hl, &doc, src, "/* block */"));
    try testing.expectEqual(Kind.type, try kindOfFirst(&hl, &doc, src, "int"));
    try testing.expectEqual(Kind.number, try kindOfFirst(&hl, &doc, src, "7"));
    // (#match? @constant "^[A-Z][A-Z\\d_]*$") holds for MAX_THING …
    try testing.expectEqual(Kind.constant, try kindOfFirst(&hl, &doc, src, "MAX_THING"));
    // … and must NOT fire for a lowercase identifier.
    try testing.expect((try kindOfFirst(&hl, &doc, src, "lower")) != .constant);
}

test "syntax: json spans keys, strings and numbers" {
    const a = testing.allocator;
    const src =
        \\{"name": "sketerm", "count": 7, "ok": true}
    ;
    var doc = try openDoc(src);
    defer doc.deinit();
    var hl = try Highlighter.init(a, .json);
    defer hl.deinit();
    try hl.parse(&doc);
    try testing.expectEqual(Kind.number, try kindOfFirst(&hl, &doc, src, "7"));
    try testing.expectEqual(Kind.string, try kindOfFirst(&hl, &doc, src, "\"sketerm\""));
    const spans = try hl.spansAlloc(a, &doc, 0, doc.rope.len());
    defer a.free(spans);
    try testing.expect(spans.len >= 4);
}

test "syntax: a fenced block is coloured in the language it names" {
    const a = testing.allocator;
    const src =
        \\# Title
        \\
        \\Some *emphasis* and `code`.
        \\
        \\- item
        \\  ```zig
        \\  const n = "text";
        \\  ```
        \\
        \\```
        \\const plain
        \\```
        \\
    ;
    var doc = try openDoc(src);
    defer doc.deinit();
    var hl = try Highlighter.init(a, .markdown);
    defer hl.deinit();
    try hl.parse(&doc);
    try testing.expectEqual(Kind.heading, try kindOfFirst(&hl, &doc, src, "Title"));
    try testing.expectEqual(Kind.emphasis, try kindOfFirst(&hl, &doc, src, "emphasis"));
    try testing.expectEqual(Kind.string, try kindOfFirst(&hl, &doc, src, "code`"));
    try testing.expectEqual(Kind.keyword, try kindOfFirst(&hl, &doc, src, "const n"));
    try testing.expectEqual(Kind.string, try kindOfFirst(&hl, &doc, src, "text"));
    try testing.expectEqual(Kind.string, try kindOfFirst(&hl, &doc, src, "const plain"));
    try testing.expectEqual(@as(u32, 1), hl.fences.count());
}

test "syntax: a document at rest has no tree and still its colours" {
    const a = testing.allocator;
    var doc = try openDoc("const a = 1;\nvar b = 2;\n");
    defer doc.deinit();
    var hl = try Highlighter.init(a, .zig);
    defer hl.deinit();
    hl.attach(&doc);
    try hl.parse(&doc);
    try testing.expectEqual(Kind.keyword, try hl.kindAt(&doc, 0));
    hl.rest();
    try testing.expect(!hl.hasTree() and hl.isStale(&doc));
    try testing.expectEqual(Kind.keyword, try hl.kindAt(&doc, 13));
    try hl.parse(&doc);
    try testing.expect((try hl.bracketAt(&doc, 0)) == null);
}

test "syntax: a parse on another thread lands, with the edits made meanwhile" {
    const a = testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    for (0..4000) |_| try text.appendSlice(a, "pub fn name(arg: u32) void { return other(arg, 12); }\n");
    var doc = try openDoc(text.items);
    defer doc.deinit();
    var hl = try Highlighter.init(a, .zig);
    defer hl.deinit();
    hl.attach(&doc);

    // 200 KB do not fit in a tenth of a millisecond.
    try testing.expect(!try hl.parseFor(&doc, 100 * std.time.ns_per_us));
    try testing.expect(hl.isStale(&doc));
    const job = hl.startJob(&doc).?;
    try testing.expectEqual(@as(?*ParseJob, null), hl.startJob(&doc));
    var tx = tr.Transaction.init(doc.revision);
    defer tx.deinit(a);
    try tx.addInsert(a, 0, "const z = 0;\n");
    _ = try doc.applyTransaction(&tx);
    const th = try std.Thread.spawn(.{}, ParseJob.run, .{job});
    th.join();
    try testing.expect(!hl.finish(job, &doc));
    job.destroy();
    // What is left to do is the edit, not the document.
    try hl.parse(&doc);
    try testing.expect(hl.reads < 20);
    try testing.expectEqual(Kind.keyword, try hl.kindAt(&doc, 0));
    try testing.expectEqual(Kind.keyword, try hl.kindAt(&doc, 13));

    // One nobody waits for any more is told so, and its answer refused.
    hl.reset();
    const late = hl.startJob(&doc).?;
    hl.reset();
    try testing.expect(late.cancelled.load(.monotonic));
    late.run();
    try testing.expect(!hl.finish(late, &doc));
    late.destroy();
}

test "syntax: a big Markdown document costs little time and memory" {
    // His notes: 95 of 100 to 480 KB. The grammar this scanner replaced
    // took 23 MB and 140 ms for one, and its inline half five times that.
    const a = testing.allocator;
    const words = "Some **bold** words, `code` and a [link](http://a.b). ";
    const part = "## Part\n\n" ++ words ++ words ++ words ++ "\n- item one, " ++ words ++ "\n\n```\ncode\n```\n\n";
    const Read = struct {
        fn read(doc: *const Document) !void {
            var hl = try Highlighter.init(a, .markdown);
            defer hl.deinit();
            var screen: [8 * 1024]u8 = undefined;
            try hl.parse(doc);
            try hl.fillKinds(doc, 0, screen.len, &screen);
            const md = &hl.md.?;
            const bytes = md.lines.capacity * @sizeOf(markdown.Line) + md.buf.capacity;
            try testing.expect(bytes < 2 * doc.rope.len());
            // Colours are made for the window asked for and no further.
            try testing.expect(hl.windows[0].kinds.items.len <= WINDOW_BYTES + screen.len);
        }
    };
    var docs: [2]Document = undefined;
    for (&docs, [_]usize{ 48, 480 }) |*doc, kb| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(a);
        while (text.items.len < kb * 1024) try text.appendSlice(a, part);
        doc.* = try openDoc(text.items);
    }
    defer for (&docs) |*doc| doc.deinit();
    // Ten times the text takes ten times as long.
    try growth.expect(Read.read, @as(*const Document, &docs[0]), &docs[1], 25);
}

test "syntax: incremental re-parse moves spans and rejects stale reads" {
    const a = testing.allocator;
    const src = "const a = 1;\nconst b = 2;\n";
    var doc = try openDoc(src);
    defer doc.deinit();
    var hl = try Highlighter.init(a, .zig);
    defer hl.deinit();
    try hl.parse(&doc);
    const gen0 = hl.gen;

    const before = try hl.spansAlloc(a, &doc, 0, doc.rope.len());
    defer a.free(before);
    const kw_at_13 = try hl.kindAt(&doc, 13);
    try testing.expectEqual(Kind.keyword, kw_at_13);

    // Insert a line at the top; every offset below shifts by 12.
    var tx = tr.Transaction.init(doc.revision);
    defer tx.deinit(a);
    try tx.addInsert(a, 0, "const z = 0;\n");
    hl.noteEdits(&doc, tx.edits.items);
    _ = try doc.applyTransaction(&tx);

    // Stale until re-parsed: no structure, and the colours it had move
    // along with the text; where there were none it refuses.
    try testing.expect(hl.isStale(&doc));
    try testing.expectError(Error.Stale, hl.bracketAt(&doc, 0));
    try testing.expectEqual(Kind.keyword, try hl.kindAt(&doc, 26));
    var far = try openDoc(src);
    defer far.deinit();
    var never = try Highlighter.init(a, .zig);
    defer never.deinit();
    var one: [1]u8 = .{0};
    try testing.expectError(Error.Stale, never.fillKinds(&far, 0, 1, &one));

    try hl.parse(&doc);
    try testing.expect(hl.gen > gen0);
    try testing.expect(!hl.isStale(&doc));
    // The `const` that was at 13 is now at 26 (the insert is 13 bytes).
    try testing.expectEqual(Kind.keyword, try hl.kindAt(&doc, 26));
    const after = try hl.spansAlloc(a, &doc, 0, doc.rope.len());
    defer a.free(after);
    // Every pre-edit span reappears shifted by exactly the insert, in
    // the same order, at the tail of the new list.
    try testing.expect(after.len > before.len);
    const tail = after[after.len - before.len ..];
    for (before, tail) |b, x| {
        try testing.expectEqual(b.start + 13, x.start);
        try testing.expectEqual(b.end + 13, x.end);
        try testing.expectEqual(b.kind, x.kind);
    }
}

test "syntax: multi-edit transactions replay back-to-front" {
    const a = testing.allocator;
    var doc = try openDoc("const a = 1;\nvar b = 2;\n");
    defer doc.deinit();
    var hl = try Highlighter.init(a, .zig);
    defer hl.deinit();
    try hl.parse(&doc);

    var tx = tr.Transaction.init(doc.revision);
    defer tx.deinit(a);
    try tx.addReplace(a, 0, 5, "comptime"); // const -> comptime
    try tx.addInsert(a, 13, "pub "); // before `var`
    hl.noteEdits(&doc, tx.edits.items);
    _ = try doc.applyTransaction(&tx);
    try hl.parse(&doc);

    const text = try doc.textAlloc(a);
    defer a.free(text);
    try testing.expectEqualStrings("comptime a = 1;\npub var b = 2;\n", text);
    try testing.expectEqual(Kind.keyword, try kindOfFirst(&hl, &doc, text, "comptime"));
    try testing.expectEqual(Kind.keyword, try kindOfFirst(&hl, &doc, text, "pub"));
    try testing.expectEqual(Kind.keyword, try kindOfFirst(&hl, &doc, text, "var"));
}

test "syntax: parsing reads through the rope in chunks, never materialized" {
    const a = testing.allocator;
    // Several leaves' worth (MAX_LEAF is 2048) of real Zig.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var i: usize = 0;
    while (i < 900) : (i += 1) {
        var line_buf: [80]u8 = undefined;
        const line = try std.fmt.bufPrint(&line_buf, "const v{d}: u32 = {d}; // line {d}\n", .{ i, i, i });
        try buf.appendSlice(a, line);
    }
    var doc = try Document.initFromBytes(a, buf.items);
    defer doc.deinit();
    try testing.expect(doc.rope.len() > 8 * @import("rope.zig").MAX_LEAF);

    var hl = try Highlighter.init(a, .zig);
    defer hl.deinit();
    try hl.parse(&doc);
    // One read per leaf visited: proof the parser walked the rope's own
    // storage instead of a flattened copy.
    try testing.expect(hl.reads > 8);
    try testing.expectEqual(Kind.keyword, try hl.kindAt(&doc, 0));

    // A window far into the document highlights without re-parsing.
    const tail = doc.rope.len() - 200;
    const spans = try hl.spansAlloc(a, &doc, tail, doc.rope.len());
    defer a.free(spans);
    try testing.expect(spans.len > 0);
}

test "syntax: attach makes every mutation path incremental, undo included" {
    const a = testing.allocator;
    var doc = try openDoc("const a = 1;\n");
    defer doc.deinit();
    var hl = try Highlighter.init(a, .zig);
    defer hl.deinit();
    hl.attach(&doc);
    try hl.parse(&doc);

    var tx = tr.Transaction.init(doc.revision);
    defer tx.deinit(a);
    try tx.addInsert(a, 12, "// tail");
    _ = try doc.applyTransaction(&tx); // observer fires, no explicit noteEdits
    try testing.expect(hl.isStale(&doc));
    try hl.parse(&doc);
    try testing.expectEqual(Kind.comment, try hl.kindAt(&doc, 12));

    _ = try doc.undo();
    try testing.expect(hl.isStale(&doc));
    try hl.parse(&doc);
    try testing.expectEqual(Kind.keyword, try hl.kindAt(&doc, 0));
    const spans = try hl.spansAlloc(a, &doc, 0, doc.rope.len());
    defer a.free(spans);
    for (spans) |s| try testing.expect(s.kind != .comment);
}

test "syntax: tree bracket matching ignores brackets in strings and comments" {
    const a = testing.allocator;
    const src =
        \\pub fn main() void {
        \\    const s = "unbalanced ( in a string";
        \\    // and a ) in a comment
        \\    if (a[0] == 1) {}
        \\}
        \\
    ;
    var doc = try openDoc(src);
    defer doc.deinit();
    var hl = try Highlighter.init(a, .zig);
    defer hl.deinit();
    try hl.parse(&doc);

    // fn parameter list.
    const open_paren = std.mem.indexOf(u8, src, "()").?;
    const p = (try hl.bracketAt(&doc, open_paren)).?;
    try testing.expectEqual(open_paren, p.open.start);
    try testing.expectEqual(open_paren + 1, p.close.start);

    // The function body's braces, from the caret sitting just AFTER
    // the opening one.
    const body_open = std.mem.indexOfScalar(u8, src, '{').?;
    const bp = (try hl.bracketAt(&doc, body_open + 1)).?;
    try testing.expectEqual(body_open, bp.open.start);
    try testing.expectEqual(std.mem.lastIndexOfScalar(u8, src, '}').?, bp.close.start);

    // The '(' inside the string literal is not a bracket at all.
    const in_string = std.mem.indexOf(u8, src, "( in a string").?;
    try testing.expect((try hl.bracketAt(&doc, in_string)) == null);
    // Nor the ')' inside the comment.
    const in_comment = std.mem.indexOf(u8, src, ") in a comment").?;
    try testing.expect((try hl.bracketAt(&doc, in_comment)) == null);

    // Brackets.
    const sq = std.mem.indexOfScalar(u8, src, '[').?;
    const sp = (try hl.bracketAt(&doc, sq)).?;
    try testing.expectEqual(sq, sp.open.start);
    try testing.expectEqual(sq + 2, sp.close.start);

    // A caret nowhere near a bracket.
    try testing.expect((try hl.bracketAt(&doc, 0)) == null);
    // Stale trees never answer.
    var tx = tr.Transaction.init(doc.revision);
    defer tx.deinit(a);
    try tx.addInsert(a, 0, "//\n");
    hl.noteEdits(&doc, tx.edits.items);
    _ = try doc.applyTransaction(&tx);
    try testing.expectError(Error.Stale, hl.bracketAt(&doc, 0));
}

test "syntax: expandRange grows to the enclosing node, step by step" {
    const a = testing.allocator;
    const src =
        \\pub fn main() void {
        \\    const total = alpha + beta;
        \\}
        \\
    ;
    var doc = try openDoc(src);
    defer doc.deinit();
    var hl = try Highlighter.init(a, .zig);
    defer hl.deinit();
    try hl.parse(&doc);

    const alpha = std.mem.indexOf(u8, src, "alpha").?;
    // A caret inside `alpha` expands to the identifier first.
    var r = (try hl.expandRange(&doc, alpha + 2, alpha + 2)).?;
    try testing.expectEqual(alpha, r.start);
    try testing.expectEqual(alpha + 5, r.end);

    // Then to `alpha + beta`.
    var seen: usize = 0;
    var prev = r;
    while (try hl.expandRange(&doc, r.start, r.end)) |next| {
        try testing.expect(next.start <= prev.start and next.end >= prev.end);
        try testing.expect(next.start < prev.start or next.end > prev.end);
        prev = next;
        r = next;
        seen += 1;
        if (seen > 20) break;
    }
    // It terminated by reaching the root, having grown several times.
    try testing.expect(seen >= 3);
    try testing.expectEqual(@as(usize, 0), r.start);
    try testing.expectEqual(doc.rope.len(), r.end);
}

test "syntax: fold regions come from the tree and keep the closer visible" {
    const a = testing.allocator;
    const src =
        \\pub fn main() void {
        \\    if (x) {
        \\        one();
        \\        two();
        \\    }
        \\}
        \\const short = 1;
        \\
    ;
    var doc = try openDoc(src);
    defer doc.deinit();
    var hl = try Highlighter.init(a, .zig);
    defer hl.deinit();
    try hl.parse(&doc);

    const regions = try hl.foldRegionsIn(a, &doc, 0, doc.rope.len());
    defer a.free(regions);
    try testing.expect(regions.len >= 2);
    // Line 0 heads the function; its `}` on line 5 stays visible.
    try testing.expectEqual(@as(usize, 0), regions[0].start_line);
    try testing.expectEqual(@as(usize, 4), regions[0].end_line);
    // Line 1 heads the if-block, whose `}` is on line 4.
    try testing.expectEqual(@as(usize, 1), regions[1].start_line);
    try testing.expectEqual(@as(usize, 3), regions[1].end_line);
    // One region per header line, sorted.
    var prev: usize = 0;
    for (regions) |rg| {
        try testing.expect(rg.start_line >= prev);
        try testing.expect(rg.end_line > rg.start_line);
        prev = rg.start_line;
    }
    // A one-line statement is not foldable.
    for (regions) |rg| try testing.expect(rg.start_line != 6);

    // The by-line resolver agrees with the sweep.
    const at0 = (try hl.foldRegionAtLine(&doc, 0)).?;
    try testing.expectEqual(@as(usize, 4), at0.end_line);
    const at1 = (try hl.foldRegionAtLine(&doc, 1)).?;
    try testing.expectEqual(@as(usize, 3), at1.end_line);
    try testing.expect((try hl.foldRegionAtLine(&doc, 6)) == null);

    // "Fold the block I am inside", from a caret on line 2.
    const inner = std.mem.indexOf(u8, src, "one()").?;
    const enc = (try hl.foldRegionEnclosing(&doc, inner)).?;
    try testing.expectEqual(@as(usize, 1), enc.start_line);

    // Restricting the byte range restricts the headers reported.
    const line2 = doc.rope.lineToOffset(2);
    const narrow = try hl.foldRegionsIn(a, &doc, line2, doc.rope.len());
    defer a.free(narrow);
    for (narrow) |rg| try testing.expect(rg.start_line >= 2);
}

test "syntax: a block with no closer folds its whole body" {
    const a = testing.allocator;
    const src = "def f():\n    a = 1\n    b = g(a)\nc = 3\n";
    var doc = try openDoc(src);
    defer doc.deinit();
    var hl = try Highlighter.init(a, .python);
    defer hl.deinit();
    try hl.parse(&doc);
    const r = (try hl.foldRegionAtLine(&doc, 0)).?;
    // Line 2 ends in `)` but OPENS with content: it is body, not a closer.
    try testing.expectEqual(@as(usize, 2), r.end_line);
    try testing.expect(!r.hides(3));
}

test "syntax: fold state re-resolves through the tree after an edit" {
    const a = testing.allocator;
    const src =
        \\pub fn main() void {
        \\    one();
        \\    two();
        \\}
        \\
    ;
    var doc = try openDoc(src);
    defer doc.deinit();
    var hl = try Highlighter.init(a, .zig);
    defer hl.deinit();
    hl.attach(&doc);
    try hl.parse(&doc);

    const Ctx = struct {
        hl: *Highlighter,
        doc: *const Document,
        fn atLine(ctx: ?*anyopaque, line: usize) ?FoldRegion {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            return s.hl.foldRegionAtLine(s.doc, line) catch null;
        }
    };
    var ctx = Ctx{ .hl = &hl, .doc = &doc };
    const resolver = structure.Resolver{ .ctx = &ctx, .at_line = Ctx.atLine };

    var folds = structure.FoldState.init(a);
    defer folds.deinit();
    try folds.fold(structure.firstNonBlankOffset(&doc, 0), (try hl.foldRegionAtLine(&doc, 0)).?);
    try testing.expect(folds.isHidden(1));

    // Insert a line above: the anchor maps, the region re-derives.
    var tx = tr.Transaction.init(doc.revision);
    defer tx.deinit(a);
    try tx.addInsert(a, 0, "// header\n");
    folds.mapThrough(tx.edits.items);
    _ = try doc.applyTransaction(&tx);
    try hl.parse(&doc);
    try folds.resolve(&doc, resolver);
    try testing.expectEqual(@as(usize, 1), folds.entries.items.len);
    try testing.expectEqual(@as(usize, 1), folds.entries.items[0].region.start_line);
    try testing.expect(folds.isHidden(2));
    try testing.expect(!folds.isHidden(1));

    // Collapse the body onto the header line: no multi-line node is
    // headed there any more, so the entry is dropped rather than
    // hiding the wrong lines.
    const text = try doc.textAlloc(a);
    defer a.free(text);
    const ob = std.mem.indexOfScalar(u8, text, '{').?;
    const cb = std.mem.indexOfScalar(u8, text, '}').?;
    var tx2 = tr.Transaction.init(doc.revision);
    defer tx2.deinit(a);
    try tx2.addDelete(a, ob + 1, cb - ob - 1);
    folds.mapThrough(tx2.edits.items);
    _ = try doc.applyTransaction(&tx2);
    try hl.parse(&doc);
    try folds.resolve(&doc, resolver);
    try testing.expectEqual(@as(usize, 0), folds.entries.items.len);
    try testing.expect(!folds.isHidden(2));
}

test "syntax: an unterminated block still folds (documented)" {
    // Deleting only the closing brace leaves a node that still spans
    // several lines, so the fold survives — the tree, not a brace
    // counter, decides, and it reports the block as running to EOF.
    const a = testing.allocator;
    var doc = try openDoc("pub fn main() void {\n    one();\n    two();\n}\n");
    defer doc.deinit();
    var hl = try Highlighter.init(a, .zig);
    defer hl.deinit();
    hl.attach(&doc);
    try hl.parse(&doc);
    try testing.expect((try hl.foldRegionAtLine(&doc, 0)) != null);

    const text = try doc.textAlloc(a);
    defer a.free(text);
    const cb = std.mem.indexOfScalar(u8, text, '}').?;
    var tx = tr.Transaction.init(doc.revision);
    defer tx.deinit(a);
    try tx.addDelete(a, cb, 1);
    _ = try doc.applyTransaction(&tx);
    try hl.parse(&doc);
    try testing.expect((try hl.foldRegionAtLine(&doc, 0)) != null);
}

test "syntax: reset drops the incremental relationship" {
    const a = testing.allocator;
    var doc = try openDoc("const a = 1;\n");
    defer doc.deinit();
    var hl = try Highlighter.init(a, .zig);
    defer hl.deinit();
    try hl.parse(&doc);
    hl.reset();
    try testing.expect(hl.isStale(&doc));
    try hl.parse(&doc);
    try testing.expectEqual(Kind.keyword, try hl.kindAt(&doc, 0));
}

test "syntax: two views far apart each keep their colours while the tree lags" {
    const a = testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    for (0..2000) |_| try text.appendSlice(a, "const some_name = 1;\n");
    var doc = try openDoc(text.items);
    defer doc.deinit();
    var h = try Highlighter.init(a, .zig);
    defer h.deinit();
    h.attach(&doc);
    try h.parse(&doc);

    const far = doc.rope.lineToOffset(1500);
    var buf: [5]u8 = undefined;
    const keyword: [5]u8 = @splat(@intFromEnum(Kind.keyword));
    try h.fillKindsFor(0, &doc, 0, 5, &buf);
    try testing.expectEqualSlices(u8, &keyword, &buf);
    try h.fillKindsFor(1, &doc, far, far + 5, &buf);
    try testing.expectEqualSlices(u8, &keyword, &buf);

    var tx = tr.Transaction.init(doc.revision);
    defer tx.deinit(a);
    try tx.addInsert(a, 21, "xyz ");
    _ = try doc.applyTransaction(&tx);
    try testing.expect(h.isStale(&doc));
    try h.fillKindsFor(0, &doc, 0, 5, &buf);
    try testing.expectEqualSlices(u8, &keyword, &buf);
    try h.fillKindsFor(1, &doc, far + 4, far + 9, &buf);
    try testing.expectEqualSlices(u8, &keyword, &buf);
}
