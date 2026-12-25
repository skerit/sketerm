//! What the page's serializer (`encodeVal` in semantic.js) left out of an eval result, counted from the markers in its JSON text.
//!
//! A quote inside a JSON string is escaped, so no marker can be part of one:
//! they are found in the text, and a result of megabytes needs no tree. An
//! older helper writes the same markers.

const std = @import("std");

pub const Cuts = struct {
    /// Strings that end early, and the UTF-16 units they lack.
    strings: u64 = 0,
    missing_chars: u64 = 0,
    /// Lists that end early, and the items they lack.
    lists: u64 = 0,
    missing_items: u64 = 0,
    /// Objects that lack keys, and how many.
    objects: u64 = 0,
    missing_keys: u64 = 0,
    /// Values nested deeper than the limit, whose content is unknown.
    too_deep: u64 = 0,

    pub fn any(self: Cuts) bool {
        return self.strings + self.lists + self.objects + self.too_deep != 0;
    }

    pub fn of(json: []const u8) Cuts {
        var out: Cuts = .{};
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, json, i, "\"__")) |at| {
            i = at + 3;
            const rest = json[at..];
            if (after(rest, KEYS)) |n| {
                out.objects += 1;
                out.missing_keys += number(n) orelse 0;
            } else if (at == 0 or json[at - 1] != '{') {
                continue;
            } else if (after(rest, NOTE)) |n| {
                if (number(n)) |items| {
                    out.lists += 1;
                    out.missing_items += items;
                } else if (std.mem.startsWith(u8, n, DEPTH)) out.too_deep += 1;
            } else if (after(rest, TEXT)) |text| {
                const had = literal(text);
                i = at + TEXT.len + had.len;
                const total = number(after(text[had.len..], TOTAL) orelse continue) orelse continue;
                const tail = std.mem.indexOfScalarPos(u8, json, i + TOTAL.len, ',') orelse continue;
                if (!std.mem.startsWith(u8, json[tail..], ",\"truncated\":true}")) continue;
                out.strings += 1;
                out.missing_chars += total -| had.units;
            }
        }
        return out;
    }
};

const KEYS = "\"__truncated\":\"";
const NOTE = "\"__kind\":\"truncated\",\"note\":\"";
const DEPTH = "max depth ";
const TEXT = "\"__kind\":\"string\",\"text\":\"";
const TOTAL = "\",\"total_chars\":";

fn after(s: []const u8, prefix: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, s, prefix)) s[prefix.len..] else null;
}

fn number(s: []const u8) ?u64 {
    const end = std.mem.indexOfNone(u8, s, "0123456789") orelse s.len;
    return std.fmt.parseInt(u64, s[0..end], 10) catch null;
}

/// A JSON string from after its opening quote to its closing one: the bytes, and the UTF-16 units they stand for.
fn literal(s: []const u8) struct { len: usize, units: u64 } {
    var i: usize = 0;
    var units: u64 = 0;
    while (i < s.len and s[i] != '"') : (units += 1) {
        if (s[i] == '\\') {
            i += if (i + 1 < s.len and s[i + 1] == 'u') 6 else 2;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (n == 4) units += 1;
        i += n;
    }
    return .{ .len = @min(i, s.len), .units = units };
}

test "every kind of cut is counted, at any depth, and text about one is not" {
    const t = std.testing;
    try t.expectEqual(Cuts{}, Cuts.of("{\"value\":[1,{\"a\":\"x\"}]}"));
    try t.expect(!Cuts.of("").any());
    const all = Cuts.of(
        \\{"value":{"rows":[1,2,{"__kind":"truncated","note":"100 more items"}],"deep":[[{"__kind":"truncated","note":"max depth 6"}]],
        \\"text":{"__kind":"string","text":"a\"\u0001é𝐀\\","total_chars":17,"truncated":true},"more":[{"__kind":"truncated","note":"3 more items"}],"__truncated":"7 more keys"}}
    );
    try t.expectEqual(Cuts{ .strings = 1, .missing_chars = 10, .lists = 2, .missing_items = 103, .objects = 1, .missing_keys = 7, .too_deep = 1 }, all);
    try t.expect(all.any());
    // A page's text that spells the markers, a whole string in a marker's shape, and texts that end early.
    for ([_][]const u8{
        \\{"value":"{\"__kind\":\"truncated\",\"note\":\"100 more items\"} \"__truncated\":\"7 more keys\""}
        ,
        \\{"value":{"__kind":"string","text":"whole","total_chars":5,"truncated":false}}
        ,
        \\{"value":{"__kind":"undefined"}}
        ,
        \\{"value":{"__kind":"string","text":"a\
        ,
        \\{"value":{"__kind":"string","text":"abc
        ,
        \\{"value":{"__kind":"string","text":"abc","total_chars":
        ,
        \\{"value":{"__kind":"truncated","note":"
    }) |text| try t.expectEqual(Cuts{}, Cuts.of(text));
}

test "the markers are the ones semantic.js writes" {
    const js = @embedFile("semantic.js");
    for ([_][]const u8{
        "{ __kind: \"truncated\", note: \"max depth \" + lim.depth }",
        "{ __kind: \"truncated\", note: v.length - i + \" more items\" }",
        "obj.__truncated = keys.length - k + \" more keys\"",
        "{ __kind: \"string\", text: clip(v, fit), total_chars: v.length, truncated: true }",
    }) |marker| try std.testing.expect(std.mem.indexOf(u8, js, marker) != null);
}
