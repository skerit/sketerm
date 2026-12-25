//! Half of a surrogate pair in JSON text becomes U+FFFD, as a browser writes it into UTF-8.
//!
//! A JavaScript string may hold one (text cut through the middle of an emoji),
//! `JSON.stringify` writes it as a lone `\ud835`, and std.json refuses the whole
//! text for it. JSON that travels as a string inside other JSON is escaped twice,
//! so it needs its own `mend` once it is out.

const std = @import("std");

/// The code unit a `\uXXXX` escape at `at` stands for.
fn unitAt(json: []const u8, at: usize) ?u16 {
    if (at + 6 > json.len or json[at] != '\\' or json[at + 1] != 'u') return null;
    return std.fmt.parseInt(u16, json[at + 2 ..][0..4], 16) catch null;
}

/// Where the first half at or after `from` is escaped.
fn halfFrom(json: []const u8, from: usize) ?usize {
    var i = from;
    while (std.mem.indexOfScalarPos(u8, json, i, '\\')) |at| {
        const unit = unitAt(json, at) orelse {
            i = at + 2;
            continue;
        };
        i = at + 6;
        if (std.unicode.utf16IsLowSurrogate(unit)) return at;
        if (!std.unicode.utf16IsHighSurrogate(unit)) continue;
        const next = unitAt(json, i) orelse return at;
        if (!std.unicode.utf16IsLowSurrogate(next)) return at;
        i += 6;
    }
    return null;
}

/// Replace every half in place: the two escapes are equally long.
pub fn mend(json: []u8) void {
    var i: usize = 0;
    while (halfFrom(json, i)) |at| {
        i = at + 6;
        @memcpy(json[at..i], "\\ufffd");
    }
}

/// A mended copy of `json`, or null when there is nothing to mend.
pub fn mended(gpa: std.mem.Allocator, json: []const u8) !?[]u8 {
    if (halfFrom(json, 0) == null) return null;
    const copy = try gpa.dupe(u8, json);
    mend(copy);
    return copy;
}

test "a half of a surrogate pair is mended, a whole pair and text about one are not" {
    const t = std.testing;
    for ([_][2][]const u8{
        .{ "{\"a\":\"\\ud835.\"}", "{\"a\":\"\\ufffd.\"}" },
        .{ "\"\\uDC00\"", "\"\\ufffd\"" },
        // The wrong way round, twice the first half, a half before a whole pair.
        .{ "\"\\udc00\\ud835\"", "\"\\ufffd\\ufffd\"" },
        .{ "\"\\ud835\\ud835\\udc00\"", "\"\\ufffd\\ud835\\udc00\"" },
        .{ "\"\\ud835\\n\\ud835\\\\\"", "\"\\ufffd\\n\\ufffd\\\\\"" },
        .{ "{\"k\\ud835\":1}", "{\"k\\ufffd\":1}" },
        .{ "\"\\ud835\\udc00 \\u00e9 \u{1d400}\"", "\"\\ud835\\udc00 \\u00e9 \u{1d400}\"" },
        // A backslash and the letters after it: what `JSON.stringify` of a half is once it is a string itself.
        .{ "\"\\\\ud835\"", "\"\\\\ud835\"" },
        .{ "\"\\\\\\ud835\"", "\"\\\\\\ufffd\"" },
        // Text that ends early is left to the parser.
        .{ "\"\\ud8", "\"\\ud8" },
        .{ "\"\\", "\"\\" },
        .{ "", "" },
    }) |case| {
        const copy = try mended(t.allocator, case[0]);
        defer if (copy) |m| t.allocator.free(m);
        try t.expectEqual(std.mem.eql(u8, case[0], case[1]), copy == null);
        try t.expectEqualStrings(case[1], copy orelse case[0]);
    }
}

test "std.json reads a mended text and refuses the one before" {
    const t = std.testing;
    const raw = "{\"value\":\"cut \\ud835\",\"n\":1}";
    try t.expectError(error.SyntaxError, std.json.parseFromSlice(std.json.Value, t.allocator, raw, .{}));
    const text = (try mended(t.allocator, raw)).?;
    defer t.allocator.free(text);
    const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, text, .{});
    defer parsed.deinit();
    try t.expectEqualStrings("cut \u{fffd}", parsed.value.object.get("value").?.string);
}
