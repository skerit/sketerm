//! Inlay hints: the parsed, display-only decorations a server returns
//! for a RANGE of the document.
//!
//! Two properties this module exists to guarantee:
//!
//! * A hint is `(byte offset, text)` and nothing else. It is never part
//!   of the document, the rope, or any byte-offset arithmetic — the
//!   renderer draws it between clusters and the caret cannot enter it.
//! * The offset comes out of `position.zig` like every other server
//!   position, so a hint on a line containing an emoji lands where the
//!   server meant it to.
//!
//! `label` is either a string or an array of `InlayHintLabelPart`s;
//! both flatten to plain text here, because a hint has no clusters and
//! therefore no per-PART hit region the editor could hang a part's
//! `location` or `command` off. Tooltips survive that flattening: the
//! hint's own `tooltip`, or failing that its parts' tooltips joined by
//! newlines, is kept as plain text and shown on a mouse dwell.
//!
//! Each hint also keeps its RAW JSON, because `inlayHint/resolve` takes
//! the server's own object back — a reconstruction loses the private
//! `data` field servers round-trip through it and resolves to nothing.
//!
//! GTK-free and in both test roots (src/lsp/CLAUDE.md).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Rope = @import("../editor/rope.zig").Rope;
const pos = @import("position.zig");

/// LSP `InlayHintKind`. Only used to decide the padding a server did
/// not ask for explicitly, and to let the theme tell the two apart.
pub const Kind = enum(u8) {
    other = 0,
    type_hint = 1,
    parameter = 2,

    pub fn fromInt(i: i64) Kind {
        return switch (i) {
            1 => .type_hint,
            2 => .parameter,
            else => .other,
        };
    }
};

pub const Hint = struct {
    /// Document byte offset the hint is drawn BEFORE. Never a position
    /// inside the hint's own text — hints have no byte space.
    offset: usize,
    /// Flattened label, owned by the `Set`, already carrying whatever
    /// `paddingLeft` / `paddingRight` asked for.
    text: []u8,
    kind: Kind = .other,
    /// Plain-text tooltip, owned; empty when the server sent none and
    /// no resolve has landed. Comes either from the hint's own
    /// `tooltip` or, failing that, from its label parts' tooltips.
    tooltip: []u8 = &.{},
    /// The hint object EXACTLY as the server sent it, owned — what
    /// `inlayHint/resolve` has to be handed back. The spec requires the
    /// original object, not a reconstruction: a server carries its own
    /// `data` field through it, and an approximation resolves to
    /// nothing. Empty when serializing failed (then the hint is simply
    /// never resolved).
    raw: []u8 = &.{},
    /// A resolve has been asked for; never ask twice, answered or not.
    resolve_asked: bool = false,
};

/// An owned, offset-sorted hint set for one document revision.
pub const Set = struct {
    alloc: Allocator,
    items: std.ArrayList(Hint) = .empty,
    /// Document revision `items` offsets are exact for.
    revision: u64 = 0,
    /// Bumped on every replace — the render-side cache key (a layout
    /// that shaped hints at generation N must re-shape at N+1).
    generation: u64 = 0,
    /// Line range the current set was requested for, so scrolling
    /// inside it costs no request at all.
    from_line: u32 = 0,
    to_line: u32 = 0,
    valid: bool = false,

    pub fn init(alloc: Allocator) Set {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Set) void {
        self.clear();
        self.items.deinit(self.alloc);
    }

    pub fn clear(self: *Set) void {
        for (self.items.items) |h| {
            self.alloc.free(h.text);
            if (h.tooltip.len > 0) self.alloc.free(h.tooltip);
            if (h.raw.len > 0) self.alloc.free(h.raw);
        }
        self.items.clearRetainingCapacity();
        self.valid = false;
    }

    /// Index of the hint anchored exactly at `offset`, if any. The
    /// dwell path resolves a pointer to a document byte and asks here,
    /// because a hint has no clusters and therefore no hit region of its
    /// own (see the module header).
    pub fn indexAtOffset(self: *const Set, offset: usize) ?usize {
        for (self.items.items, 0..) |h, i| {
            if (h.offset == offset) return i;
        }
        return null;
    }

    /// Fold an `InlayHint` resolve RESULT into hint `idx`: the tooltip
    /// is the only field this editor can render, so it is the only one
    /// taken. Everything else the server may have filled in (label part
    /// locations, commands, a changed `textEdits`) is deliberately
    /// ignored — see docs/lsp.md.
    /// @return whether a tooltip actually landed.
    pub fn absorbResolved(self: *Set, idx: usize, result: std.json.Value) bool {
        if (idx >= self.items.items.len) return false;
        const o = switch (result) {
            .object => |o| o,
            else => return false,
        };
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.alloc);
        appendTooltip(self.alloc, &text, o) catch return false;
        if (text.items.len == 0) return false;
        const owned = text.toOwnedSlice(self.alloc) catch return false;
        const h = &self.items.items[idx];
        if (h.tooltip.len > 0) self.alloc.free(h.tooltip);
        h.tooltip = owned;
        return true;
    }

    /// Replace the set from an `InlayHint[]` payload. Anything that
    /// fails to parse is skipped; a wholly unusable payload leaves an
    /// empty (but valid) set, which renders as "no hints here".
    pub fn absorb(
        self: *Set,
        result: std.json.Value,
        rope: *const Rope,
        enc: pos.Encoding,
        revision: u64,
        from_line: u32,
        to_line: u32,
    ) Allocator.Error!void {
        self.clear();
        self.revision = revision;
        self.from_line = from_line;
        self.to_line = to_line;
        self.generation +%= 1;
        self.valid = true;
        const arr = switch (result) {
            .array => |a| a,
            else => return,
        };
        for (arr.items) |v| {
            if (v != .object) continue;
            const o = v.object;
            const p = pos.parsePosition(o.get("position") orelse .null);
            const kind = switch (o.get("kind") orelse std.json.Value.null) {
                .integer => |i| Kind.fromInt(i),
                else => Kind.other,
            };
            var text: std.ArrayList(u8) = .empty;
            errdefer text.deinit(self.alloc);
            if (boolOf(o.get("paddingLeft"))) try text.append(self.alloc, ' ');
            try appendLabel(self.alloc, &text, o.get("label") orelse .null);
            if (text.items.len == 0) {
                text.deinit(self.alloc);
                continue;
            }
            if (boolOf(o.get("paddingRight"))) try text.append(self.alloc, ' ');
            const owned = try text.toOwnedSlice(self.alloc);
            errdefer self.alloc.free(owned);

            // Whatever tooltip the FIRST answer already carried. A
            // server that fills tooltips in eagerly needs no resolve
            // round trip at all, which is exactly why `resolveProvider`
            // is optional.
            var tip: std.ArrayList(u8) = .empty;
            defer tip.deinit(self.alloc);
            appendTooltip(self.alloc, &tip, o) catch {};
            const tip_owned: []u8 = if (tip.items.len > 0)
                (tip.toOwnedSlice(self.alloc) catch &.{})
            else
                &.{};
            errdefer if (tip_owned.len > 0) self.alloc.free(tip_owned);

            // Kept verbatim for `inlayHint/resolve`; a hint we cannot
            // serialize simply stays unresolvable.
            const raw: []u8 = serialize(self.alloc, v) catch @as([]u8, &.{});
            errdefer if (raw.len > 0) self.alloc.free(raw);

            self.items.append(self.alloc, .{
                .offset = pos.positionToOffset(rope, p, enc),
                .text = owned,
                .kind = kind,
                .tooltip = tip_owned,
                .raw = raw,
            }) catch {
                self.alloc.free(owned);
                if (tip_owned.len > 0) self.alloc.free(tip_owned);
                if (raw.len > 0) self.alloc.free(raw);
                return;
            };
        }
        std.mem.sort(Hint, self.items.items, {}, lessByOffset);
    }

    fn lessByOffset(_: void, a: Hint, b: Hint) bool {
        return a.offset < b.offset;
    }

    /// True when `line` is inside the range the current set covers, so
    /// scrolling within it needs no new request.
    pub fn covers(self: *const Set, from_line: u32, to_line: u32) bool {
        return self.valid and from_line >= self.from_line and to_line <= self.to_line;
    }
};

fn boolOf(v: ?std.json.Value) bool {
    const val = v orelse return false;
    return switch (val) {
        .bool => |b| b,
        else => false,
    };
}

fn serialize(alloc: Allocator, v: std.json.Value) Allocator.Error![]u8 {
    var w: std.Io.Writer.Allocating = .init(alloc);
    defer w.deinit();
    std.json.Stringify.value(v, .{}, &w.writer) catch return error.OutOfMemory;
    return alloc.dupe(u8, w.written());
}

/// `MarkupContent | string`, off either an `InlayHint` or one of its
/// label parts, flattened to plain text. A hint object's own `tooltip`
/// wins; failing that the parts' tooltips are concatenated, so a
/// per-part tooltip is not simply lost because the editor has no rich
/// text run to hang it off.
fn appendTooltip(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    o: std.json.ObjectMap,
) Allocator.Error!void {
    if (o.get("tooltip")) |t| {
        try appendMarkup(alloc, out, t);
        if (out.items.len > 0) return;
    }
    const label = o.get("label") orelse return;
    if (label != .array) return;
    for (label.array.items) |part| {
        if (part != .object) continue;
        const pt = part.object.get("tooltip") orelse continue;
        const before = out.items.len;
        try appendMarkup(alloc, out, pt);
        if (out.items.len > before and out.items.len < 4096) try out.append(alloc, '\n');
    }
    // Strip the trailing separator.
    if (out.items.len > 0 and out.items[out.items.len - 1] == '\n') _ = out.pop();
}

fn appendMarkup(alloc: Allocator, out: *std.ArrayList(u8), v: std.json.Value) Allocator.Error!void {
    switch (v) {
        .string => |s| try out.appendSlice(alloc, s),
        .object => |o| {
            const val = o.get("value") orelse return;
            if (val == .string) try out.appendSlice(alloc, val.string);
        },
        else => {},
    }
}

/// `string | InlayHintLabelPart[]`, flattened.
fn appendLabel(alloc: Allocator, out: *std.ArrayList(u8), v: std.json.Value) Allocator.Error!void {
    switch (v) {
        .string => |s| try out.appendSlice(alloc, s),
        .array => |a| for (a.items) |part| {
            if (part == .string) {
                try out.appendSlice(alloc, part.string);
            } else if (part == .object) {
                if (part.object.get("value")) |val| {
                    if (val == .string) try out.appendSlice(alloc, val.string);
                }
            }
        },
        else => {},
    }
}

// ======================================================================
// Tests
// ======================================================================

const testing = std.testing;

/// The hints a server sent for lines `from` to `to` of `text`.
fn absorbed(text: []const u8, json: []const u8, enc: pos.Encoding, from: u32, to: u32) !Set {
    var rope = try Rope.initFromBytes(testing.allocator, text);
    defer rope.deinit();
    const answer = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer answer.deinit();
    var set = Set.init(testing.allocator);
    errdefer set.deinit();
    // The second answer replaces the first.
    for (0..2) |_| try set.absorb(answer.value, &rope, enc, 3, from, to);
    try testing.expectEqual(2, set.generation);
    try testing.expectEqual(3, set.revision);
    return set;
}

test "inlay: where each hint stands, its kind, text and tooltip" {
    const cases = [_]struct { text: []const u8, enc: pos.Encoding = .utf16, json: []const u8, want: []const u8 }{
        .{
            .text = "let x = f();\nlet y = g();\n",
            .json =
            \\[{"position":{"line":1,"character":5},"label":": i32","kind":1}]
            ,
            .want = "18 type_hint ': i32'",
        },
        // The parts of a label in a row; padding is real spaces.
        .{
            .text = "f(1)\n",
            .json =
            \\[{"position":{"line":0,"character":2},"label":[{"value":"count"},{"value":":"}],"paddingRight":true,"kind":2}]
            ,
            .want = "2 parameter 'count: '",
        },
        .{
            .text = "f(1)\n",
            .json =
            \\[{"position":{"line":0,"character":2},"label":"n","paddingLeft":true}]
            ,
            .want = "2 other ' n'",
        },
        // An emoji is two UTF-16 units and four bytes.
        .{
            .text = "a\u{1F600}x = 1\n",
            .json =
            \\[{"position":{"line":0,"character":3},"label":"h"}]
            ,
            .want = "5 other 'h'",
        },
        .{
            .text = "a\u{1F600}x = 1\n",
            .enc = .utf8,
            .json =
            \\[{"position":{"line":0,"character":3},"label":"h"}]
            ,
            .want = "3 other 'h'",
        },
        // Sorted, and without the empty one.
        .{
            .text = "abcdefghij\n",
            .json =
            \\[{"position":{"line":0,"character":8},"label":"z"},
            \\ {"position":{"line":0,"character":2},"label":""},
            \\ {"position":{"line":0,"character":4},"label":"a"}]
            ,
            .want = "4 other 'a', 8 other 'z'",
        },
        .{
            .text = "f(1)\n",
            .json =
            \\[{"position":{"line":0,"character":2},"label":"n","tooltip":{"kind":"plaintext","value":"the inferred type"}}]
            ,
            .want = "2 other 'n' tip 'the inferred type'",
        },
        // The tooltips of the parts, when the hint itself has none.
        .{
            .text = "f(1)\n",
            .json =
            \\[{"position":{"line":0,"character":2},"label":[{"value":"a","tooltip":"first"},{"value":"b","tooltip":"second"},{"value":"c"}]}]
            ,
            .want = "2 other 'abc' tip 'first\nsecond'",
        },
        .{ .text = "x\n", .json = "null", .want = "" },
    };
    for (cases) |case| {
        var set = try absorbed(case.text, case.json, case.enc, 0, 1);
        defer set.deinit();
        try testing.expect(set.valid);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        for (set.items.items, 0..) |hint, i| {
            if (i > 0) try out.writer.writeAll(", ");
            try out.writer.print("{d} {t} '{s}'", .{ hint.offset, hint.kind, hint.text });
            if (hint.tooltip.len > 0) try out.writer.print(" tip '{s}'", .{hint.tooltip});
        }
        try testing.expectEqualStrings(case.want, out.written());
    }
}

test "inlay: covers only claims the requested line window" {
    try testing.expect(!Set.init(testing.allocator).covers(0, 1));
    var set = try absorbed("x\n", "[]", .utf16, 10, 60);
    defer set.deinit();
    try testing.expect(set.covers(20, 30));
    try testing.expect(!set.covers(5, 30));
    try testing.expect(!set.covers(20, 90));
}

test "inlay: a hint keeps its raw JSON" {
    // That is what inlayHint/resolve has to hand back, and the private
    // `data` field is the reason a reconstruction will not do.
    const json =
        \\{"position":{"line":0,"character":5},"label":": i32","data":{"id":7}}
    ;
    var set = try absorbed("let x = f();\n", "[" ++ json ++ "]", .utf16, 0, 1);
    defer set.deinit();
    try testing.expectEqualStrings(json, set.items.items[0].raw);
    try testing.expect(!set.items.items[0].resolve_asked);
}

test "inlay: absorbResolved fills a tooltip in, and only a tooltip" {
    var set = try absorbed("abcdefghij\n", "[{\"position\":{\"line\":0,\"character\":4},\"label\":\"h\"}]", .utf16, 0, 1);
    defer set.deinit();
    try testing.expectEqual(@as(usize, 0), set.items.items[0].tooltip.len);
    try testing.expectEqual(@as(?usize, 0), set.indexAtOffset(4));
    try testing.expectEqual(@as(?usize, null), set.indexAtOffset(5));

    var r = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        // A resolve may legally send back a whole new hint; only the
        // tooltip is taken, so the offset and text must not move.
        "{\"position\":{\"line\":9,\"character\":9},\"label\":\"other\",\"tooltip\":\"resolved!\"}",
        .{},
    );
    defer r.deinit();
    try testing.expect(set.absorbResolved(0, r.value));
    try testing.expectEqualStrings("resolved!", set.items.items[0].tooltip);
    try testing.expectEqual(@as(usize, 4), set.items.items[0].offset);
    try testing.expectEqualStrings("h", set.items.items[0].text);

    // A second resolve replaces rather than leaks; a tooltip-less one
    // and an out-of-range index are both refusals, not crashes.
    var empty = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{}", .{});
    defer empty.deinit();
    try testing.expect(!set.absorbResolved(0, empty.value));
    try testing.expect(!set.absorbResolved(99, r.value));
    try testing.expect(set.absorbResolved(0, r.value));
    try testing.expectEqualStrings("resolved!", set.items.items[0].tooltip);
}
