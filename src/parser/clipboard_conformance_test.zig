//! OSC 52 clipboard conformance tests. Inspired by
//! kitty/kitty_tests/clipboard.py — Kitty has a streaming base64
//! decoder (StreamingBase64Decoder) for very large clipboard
//! payloads; we use std.base64 in one shot and cap the payload at
//! 1 MB. These tests exercise the OSC 52 round-trip end-to-end:
//! raw text → base64 → OSC 52 sequence → captured `on_clipboard_set`.

const std = @import("std");
const Harness = @import("test_harness.zig").Harness;

test "OSC 52: text of any length and binary bytes arrive as they were" {
    for ([_][]const u8{ "title", "light work", "light work!!", "\x00\x01\x02\xFE\xFF" }) |text| {
        const h = try Harness.open(5, 1);
        defer h.close();
        try h.feedOsc52(text);
        try std.testing.expectEqualStrings(text, h.clipboard.items);
    }
}

test "OSC 52: a query, no data and bad base64 set nothing; two reads make one text" {
    const h = try Harness.open(5, 1);
    defer h.close();
    h.feed("\x1b]52;c;?\x07\x1b]52;c;\x07\x1b]52;c;@@@@@\x07");
    try std.testing.expectEqualStrings("", h.clipboard.items);
    h.feed("\x1b]52;c;aGVs");
    h.feed("bG8=\x07");
    try std.testing.expectEqualStrings("hello", h.clipboard.items);
}
