//! Small pure-value helpers over byte slices, shared by the GUI, the
//! daemon and the editor. Nothing here allocates or touches libc.

const std = @import("std");

/// Optional-slice equality: two unset values are equal, one unset is not.
pub fn eqOpt(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

/// `s` cut to at most `max` bytes, backed off to a UTF-8 boundary so no codepoint splits.
pub fn clipUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

/// `len` bytes of `s` from `from`, both ends backed off to a UTF-8 boundary,
/// so that the pieces at 0, len, 2*len... are whole and join into `s` again.
pub fn sliceUtf8(s: []const u8, from: usize, len: usize) []const u8 {
    return s[clipUtf8(s, from).len..clipUtf8(s, from +| len).len];
}

test "sliceUtf8 gives pieces that join, whatever character a cut falls in" {
    const text = "a\u{e9}\u{20ac}\u{1d400}z";
    for (4..text.len + 2) |len| {
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(std.testing.allocator);
        var from: usize = 0;
        while (from < text.len) : (from += len) {
            const piece = sliceUtf8(text, from, len);
            try std.testing.expect(std.unicode.utf8ValidateSlice(piece));
            try joined.appendSlice(std.testing.allocator, piece);
        }
        try std.testing.expectEqualStrings(text, joined.items);
    }
    try std.testing.expectEqualStrings("", sliceUtf8(text, 100, 5));
}

/// Copy `s` into `buf`, at most its length, with '?' for every byte that is
/// not UTF-8: a file name may hold any byte, text on screen may not.
pub fn displayText(buf: []u8, s: []const u8) []const u8 {
    const out = buf[0..@min(s.len, buf.len)];
    @memcpy(out, s[0..out.len]);
    var i: usize = 0;
    while (i < out.len) {
        const len = std.unicode.utf8ByteSequenceLength(out[i]) catch 1;
        if (i + len <= out.len and std.unicode.utf8ValidateSlice(out[i..][0..len])) {
            i += len;
        } else {
            out[i] = '?';
            i += 1;
        }
    }
    return out;
}

test "displayText keeps text and marks the bytes that are none" {
    var buf: [16]u8 = undefined;
    try t.expectEqualStrings("caf\u{e9}", displayText(&buf, "caf\u{e9}"));
    try t.expectEqualStrings("caf?.txt", displayText(&buf, "caf\xe9.txt"));
    try t.expectEqualStrings("??a?", displayText(&buf, "\x80\xffa\xe2"));
    // A sequence the buffer cuts in two is no text either.
    try t.expectEqualStrings("a??", displayText(buf[0..3], "a\u{20ac}"));
}

/// The UTF-8 text `s` without its control characters, in `buf`, which is at
/// least as long: one line that does nothing where it is pasted.
pub fn withoutControls(buf: []u8, s: []const u8) []const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const n = @min(std.unicode.utf8ByteSequenceLength(s[i]) catch 1, s.len - i);
        const c1 = n == 2 and s[i] == 0xc2 and s[i + 1] < 0xa0;
        if (!std.ascii.isControl(s[i]) and !c1) {
            @memcpy(buf[len..][0..n], s[i..][0..n]);
            len += n;
        }
        i += n;
    }
    return buf[0..len];
}

test "withoutControls leaves one line of text" {
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("caf\u{e9} \u{a0}\u{20ac}", withoutControls(&buf, "caf\u{e9} \u{a0}\u{20ac}"));
    try t.expectEqualStrings("boxid[2J", withoutControls(&buf, "box\nid\r\t\x1b[2J\x7f\u{85}\u{9b}"));
    try t.expectEqualStrings("", withoutControls(&buf, ""));
}

/// Membership of `needle` in an unsorted list of strings.
pub fn contains(list: []const []const u8, needle: []const u8) bool {
    for (list) |s| {
        if (std.mem.eql(u8, s, needle)) return true;
    }
    return false;
}

/// Truncating copy into a sentinel buffer of any size (`*[N:0]u8`).
///
/// `buf` stays `anytype` because the result is `@ptrCast(buf)`: a
/// `[]u8` parameter would force that cast through `.ptr` and lose the
/// array length the copy is bounded by.
/// @return pointer into `buf`, valid only while `buf` lives.
pub fn copyZ(buf: anytype, text: []const u8) [*:0]const u8 {
    const n = @min(text.len, buf.len - 1);
    @memcpy(buf[0..n], text[0..n]);
    buf[n] = 0;
    return @ptrCast(buf);
}

/// Word-constituent byte: `[A-Za-z0-9_]` plus every non-ASCII byte, so
/// a UTF-8 continuation never splits a word.
pub fn isWordByte(b: u8) bool {
    return (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or
        (b >= '0' and b <= '9') or b == '_' or b >= 0x80;
}

const t = std.testing;

test "eqOpt treats unset as a value of its own" {
    try t.expect(eqOpt(null, null));
    try t.expect(!eqOpt(null, ""));
    try t.expect(!eqOpt("", null));
    try t.expect(eqOpt("", ""));
    try t.expect(eqOpt("host", "host"));
    try t.expect(!eqOpt("host", "hosts"));
    try t.expect(!eqOpt("host", "other"));
}

test "contains over an empty and a populated list" {
    const empty: []const []const u8 = &.{};
    try t.expect(!contains(empty, "a"));
    const list: []const []const u8 = &.{ "a", "bb", "" };
    try t.expect(contains(list, "a"));
    try t.expect(contains(list, "bb"));
    try t.expect(contains(list, ""));
    try t.expect(!contains(list, "b"));
}

test "copyZ truncates and always terminates" {
    var buf: [8:0]u8 = undefined;
    try t.expectEqualStrings("", std.mem.span(copyZ(&buf, "")));
    try t.expectEqualStrings("1234567", std.mem.span(copyZ(&buf, "1234567")));
    try t.expectEqualStrings("1234567", std.mem.span(copyZ(&buf, "12345678")));
    try t.expectEqualStrings("1234567", std.mem.span(copyZ(&buf, "123456789abc")));
    var one: [1:0]u8 = undefined;
    try t.expectEqualStrings("", std.mem.span(copyZ(&one, "x")));
}

test "isWordByte at the ASCII boundary" {
    try t.expect(isWordByte('a') and isWordByte('Z') and isWordByte('0'));
    try t.expect(isWordByte('_'));
    try t.expect(!isWordByte('-') and !isWordByte(' ') and !isWordByte('.'));
    try t.expect(!isWordByte(0x7f));
    try t.expect(isWordByte(0x80));
    try t.expect(isWordByte(0xff));
}

test "clipUtf8 never splits a codepoint" {
    // Four 3-byte codepoints; every cap lands back on a boundary.
    const s = "\u{4e00}\u{4e8c}\u{4e09}\u{56db}";
    try std.testing.expectEqual(@as(usize, 12), clipUtf8(s, 99).len);
    try std.testing.expectEqual(@as(usize, 9), clipUtf8(s, 11).len);
    try std.testing.expectEqual(@as(usize, 9), clipUtf8(s, 9).len);
    try std.testing.expectEqual(@as(usize, 0), clipUtf8(s, 2).len);
}
