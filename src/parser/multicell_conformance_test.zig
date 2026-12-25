//! Multicell / wide-character / emoji tests ported from
//! kitty/kitty_tests/screen.py — emoji_skin_tone_modifiers,
//! regional_indicators, zwj, soft_hyphen, variation_selectors,
//! plus the cursor-on-trailer-of-wide-char case.
//!
//! Caveats vs Kitty:
//! - We don't currently model grapheme cluster combining: each
//!   codepoint occupies its own cell. ZWJ sequences print each
//!   component separately. Tests are written to match what we DO,
//!   with the Kitty-style expectation noted in comments.
//! - Variation selector U+FE0F doesn't trigger a width transition
//!   in our isWide table (it's ignored as a separate codepoint).

const std = @import("std");
const cell_mod = @import("../grid/cell.zig");
const harness = @import("test_harness.zig");
const Harness = harness.Harness;

test "how many cells a character takes" {
    try harness.expectCases(8, 1, &.{
        .{ "中", "中«", .{ 0, 2 } },
        .{ "中\x08 \x08", "· ", .{ 0, 1 } },
        .{ "a\u{AD}b", "a\u{AD}b", .{ 0, 3 } }, // a soft hyphen is a cell; kitty gives it none
        // What attaches to the character before it takes none.
        .{ "a\u{301}", "a\u{301}", .{ 0, 1 } },
        .{ "*\u{FE0F}", "*\u{FE0F}", .{ 0, 1 } },
        .{ "\u{1F469}\u{1F3FD}", "\u{1F469}\u{1F3FD}«", .{ 0, 2 } }, // skin tone
        // A flag is two narrow letters: as wide as the one character kitty makes of it.
        .{ "\u{1F1EE}\u{1F1F3}", "\u{1F1EE}\u{1F1F3}", .{ 0, 2 } },
        // Kitty makes one character of what a ZWJ joins; we make two.
        .{ "\u{1F468}\u{200D}\u{1F469}", "\u{1F468}\u{200D}«\u{1F469}«", .{ 0, 4 } },
        // Overwriting one half blanks the other.
        .{ "中\x1b[Hé", "é", .{ 0, 1 } },
        .{ "中\x1b[2Gé", "·é", .{ 0, 2 } },
        .{ "中国\x1b[2Gxy", "·xy", .{ 0, 3 } },
    });
    // One column has no place for the second half, so the glyph is stored
    // as a narrow cell rather than a half-pair (xterm prints nothing there
    // and advances as it would on a wrap; `reflow.rechunk` already
    // degrades such a pair at width 1).
    try harness.expectCases(1, 3, &.{.{ "中中", "中\n中", .{ 1, 0 } }});
    try harness.expectCases(2, 3, &.{.{ "中中x中", "中«\nx\n中«", .{ 2, 1 } }});
}

test "ICH and insert mode move complete wide glyphs and discard only clipped halves" {
    try harness.expectCases(6, 2, &.{
        .{ "界ab界\r\x1b[@", "·界«ab", .{ 0, 0 } },
        .{ "界ab界\r\x1b[@\x1b[3G\x1b[@", "····ab", .{ 0, 2 } },
        .{ "界ab界\r\x1b[4h ", " 界«ab", .{ 0, 1 } },
        .{ "界ab界\r\x1b[4h \x1b[3G ", " · ·ab", .{ 0, 3 } },
    });
}

test "an alternate screen resize cannot leave a clipped wide glyph" {
    const h = try Harness.open(4, 2);
    defer h.close();
    h.feed("ab界\x1b[?1049h\x1b[Hxy界");
    try h.screen.resize(3, 2);
    try h.expectScreen("xy");
    h.feed("\x1b[?1049l");
    try h.expectScreen("ab"); // behind the alternate screen rows are cut, not wrapped
}

test "inserting and deleting columns keeps combining marks with their bases" {
    const h = try Harness.open(8, 2);
    defer h.close();
    h.feed("ae\u{301}o\u{302}\r\x1b[@\x1b[4hX\x1b[4l");
    try h.expectScreen("X·ae\u{301}o\u{302}");
    h.feed("\x1b[3P");
    try h.expectScreen("Xo\u{302}");
}

test "double-clicking either cell of a wide character selects the whole word" {
    const h = try Harness.open(12, 2);
    defer h.close();
    h.feed(" a\u{4e2d}\u{6587}b !");
    for (2..6) |col| {
        h.screen.selectWordAt(0, @intCast(col));
        try h.expectSelection("a\u{4e2d}\u{6587}b");
    }
}

test "scrolling a region and resizing keep marks on surviving cells" {
    const h = try Harness.open(6, 5);
    defer h.close();
    h.feed("a\u{301}\r\nb\u{302}\r\nc\u{303}\r\nd\u{304}\r\ne\u{305}");
    h.feed("\x1b[2;4r\x1b[S\x1b[T");
    try std.testing.expectEqual(4, h.screen.clusters.count());
    try h.expectScreen("a\u{301}\n\nc\u{303}\nd\u{304}\ne\u{305}");
    h.feed("\x1b[5;1H");
    try h.screen.resize(6, 3);
    try h.expectScreen("c\u{303}\nd\u{304}\ne\u{305}");
}

test "a combining mark arriving after a resize follows the last printed base" {
    const h = try Harness.open(6, 4);
    defer h.close();
    h.feed("abcde");
    try h.screen.resize(4, 4);
    h.feed("\u{301}\r\x1b[@\u{302}");
    try h.expectLine(1, " e");
    try std.testing.expectEqualSlices(u32, &.{ 0x301, 0x302 }, h.screen.clusterAt(1, 1));
    h.feed("\x1b[S\u{303}");
    try std.testing.expectEqualSlices(u32, &.{ 0x301, 0x302, 0x303 }, h.screen.clusterAt(0, 1));
}

test "ASCII written among marked cells drops the marks it covers and no others" {
    // A few marks and then hundreds: the range is cleared either way.
    for ([_]usize{ 1, 12 }) |marked_rows| {
        const h = try Harness.open(40, 14);
        defer h.close();
        for (0..marked_rows) |_| {
            for (0..20) |_| h.feed("e\u{301} ");
            h.feed("\r\n");
        }
        h.feed("\x1b[1;5Habcdef");
        try std.testing.expectEqual(marked_rows * 20 - 3, h.screen.clusters.count());
        try std.testing.expectEqualSlices(u32, &.{0x301}, h.screen.clusterAt(0, 2));
        for ([_]u16{ 4, 6, 8 }) |col| try std.testing.expectEqual(@as(usize, 0), h.screen.clusterAt(0, col).len);
        try std.testing.expectEqualSlices(u32, &.{0x301}, h.screen.clusterAt(0, 10));
        // A mark right behind the run belongs to its last letter.
        h.feed("\u{302}");
        try std.testing.expectEqualSlices(u32, &.{0x302}, h.screen.clusterAt(0, 9));
        h.feed("\x1b[1;1H\x1b[K");
        try std.testing.expectEqual((marked_rows - 1) * 20, h.screen.clusters.count());
    }
}
