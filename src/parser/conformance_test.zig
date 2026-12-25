//! Conformance tests ported from kitty/kitty_tests/parser.py and
//! wezterm/term/src/test/csi.rs. The pattern mirrors Kitty's
//! `parse_bytes_dump`: build a screen, feed bytes, assert on
//! observable state. The Harness lives in test_harness.zig.

const std = @import("std");
const harness = @import("test_harness.zig");
const Harness = harness.Harness;

// ──────────────────────────────────────────────────────────────────
// Originally ported batch
// ──────────────────────────────────────────────────────────────────

test "kitty parser.py: bytes that are no text and no sequence" {
    try harness.expectCases(20, 1, &.{
        .{ "x\x1b[2-3@y", "xy", .{ 0, 2 } }, // the CSI is dropped whole
        .{ "\x84\x85\x88\x8d\x8e\x8f\x90\x96\x97\x98\x9a\x9b\x9c\x9d\x9e\x9f", "", .{ 0, 0 } }, // C1, 8-bit
    });
}

test "kitty parser.py: DECSCM 25 hides + shows cursor" {
    const h = try Harness.open(10, 5);
    defer h.close();
    for ([_][]const u8{ "", "\x1b[?25l", "\x1b[?25h" }, [_]bool{ true, false, true }) |bytes, visible| {
        h.feed(bytes);
        try std.testing.expectEqual(visible, h.screen.cursor_visible);
    }
}

test "kitty parser.py: incomplete UTF-8 split across feed() calls" {
    const h = try Harness.open(5, 1);
    defer h.close();
    h.feed("\xF0\x9F\x98");
    try std.testing.expectEqual(@as(u16, 0), h.screen.col);
    h.feed("\x80");
    try std.testing.expectEqual(@as(u16, 2), h.screen.col);
}

test "OSC payload with UTF-8 bytes containing 0x9C is not truncated" {
    // ✳ is E2 9C B3 — the 0x9C continuation byte must NOT be treated
    // as an 8-bit ST. The pre-fix behaviour cut the title there and
    // printed " Claude Code" into the grid at the cursor (the exact
    // "ghost text" seen with Claude Code, whose title/spinner glyphs
    // ✳/✓ all carry 0x9C). Only BEL / ESC \ terminate.
    const h = try Harness.open(40, 2);
    defer h.close();
    h.feed("\x1b]0;\xE2\x9C\xB3 Claude Code\x07");
    try h.expectScreen("");
    try h.expectCursor(0, 0);
    h.feed("ok\x1b]2;title \xE2\x9C\x93 done\x1b\\after");
    try h.expectScreen("okafter");
    try h.expectCalls("title \xE2\x9C\xB3 Claude Code\ntitle title \xE2\x9C\x93 done");
}

test "a truncated OSC cannot overwrite a clipboard with its decodable prefix" {
    const h = try Harness.open(10, 2);
    defer h.close();
    try h.feedOsc52("kept");
    h.feed("\x1b]52;c;bG9zdA==");
    h.parser.osc_truncated = true;
    h.feed("\x07ok");
    try std.testing.expectEqualStrings("kept", h.clipboard.items);
    try h.expectScreen("ok");
}
