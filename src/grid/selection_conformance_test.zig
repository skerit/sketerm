//! Selection-extraction conformance tests inspired by
//! kitty/kitty_tests/screen.py::test_selection_as_text. We don't
//! support Kitty's word-/line-select-with-modifiers semantics yet,
//! so this focuses on the primitive: select a rectangle of cells
//! and extract the text.

const std = @import("std");
const Harness = @import("../parser/test_harness.zig").Harness;

test "what a selection copies" {
    const lines = "01234\r\n56789\r\nabcde";
    const link = "\x1b]8;;https://example.com\x07link\x1b]8;;\x07 tail";
    const odd_link = "\x1b]8;;https://example.com/a_(b)\x07link\x1b]8;;\x07 tail";
    for ([_]struct { []const u8, @import("selection.zig").Mode, [2]u16, [2]u16, []const u8 }{
        // from and to are {row, column}, the last column not included
        .{ lines, .normal, .{ 0, 0 }, .{ 2, 5 }, "01234\n56789\nabcde" },
        .{ lines, .normal, .{ 2, 5 }, .{ 0, 0 }, "01234\n56789\nabcde" }, // backwards
        .{ lines, .normal, .{ 0, 3 }, .{ 1, 2 }, "34\n56" },
        .{ lines, .normal, .{ 0, 2 }, .{ 0, 3 }, "2" },
        .{ lines, .normal, .{ 0, 0 }, .{ 0, 10 }, "01234" }, // no blanks at the end of a row
        .{ "foo bar\r\nbaz qux\r\nhi  yo", .rectangular, .{ 0, 4 }, .{ 2, 7 }, "bar\nqux\nyo " },
        .{ "0123456789ab", .normal, .{ 0, 0 }, .{ 1, 4 }, "0123456789ab" }, // wrapped, not a new line
        .{ "a中b", .normal, .{ 0, 0 }, .{ 0, 6 }, "a中b" },
        .{ "a\u{301}b", .normal, .{ 0, 0 }, .{ 0, 2 }, "a\u{301}b" },
        .{ "*\u{FE0F}", .normal, .{ 0, 0 }, .{ 0, 1 }, "*\u{FE0F}" },
        .{ "\u{1F468}\u{200D}", .normal, .{ 0, 0 }, .{ 0, 2 }, "\u{1F468}\u{200D}" },
        .{ "a\x1b[8mbc\x1b[28md", .normal, .{ 0, 0 }, .{ 0, 4 }, "abcd" }, // concealed: xterm copies it as well
        // OSC 8 as a Markdown link, in <> when the address holds a ')',
        // whether it closes within the selection or at its end.
        .{ link, .normal, .{ 0, 0 }, .{ 0, 9 }, "[link](https://example.com) tail" },
        .{ odd_link, .normal, .{ 0, 0 }, .{ 0, 9 }, "[link](<https://example.com/a_(b)>) tail" },
        .{ odd_link, .normal, .{ 0, 0 }, .{ 0, 4 }, "[link](<https://example.com/a_(b)>)" },
    }) |case| {
        const bytes, const mode, const from, const to, const text = case;
        const h = try Harness.open(10, 3);
        defer h.close();
        h.feed(bytes);
        try h.expectSelection("");
        h.screen.selection.start(from[0], from[1], mode);
        h.screen.selection.extend(to[0], to[1]);
        try h.expectSelection(text);
    }
}

test "selection follows its text into scrollback" {
    const h = try Harness.open(5, 3);
    defer h.close();
    h.feed("one\r\ntwo\r\nthree");
    h.select(1, 0, 2, 5);
    h.feed("\r\nfour\r\nfive");
    try h.expectSelection("two\nthree");
}

test "selection evicted from a full ring is dropped, a partly evicted one is cut" {
    const h = try Harness.open(5, 2);
    defer h.close();
    try h.screen.setScrollbackCapacity(2);
    h.feed("one\r\ntwo");
    h.select(0, 1, 1, 3);
    h.feed("\r\n3\r\n4\r\n5");
    try h.expectSelection("two");
    h.feed("\r\n6");
    try std.testing.expect(!h.screen.selection.isActive());
}

test "a scroll region keeps a selection below it and drops one across its edge" {
    const h = try Harness.open(5, 4);
    defer h.close();
    h.feed("a\r\nb\r\nc\r\nstat\x1b[1;3r\x1b[3;1H");
    h.select(3, 0, 3, 4);
    h.feed("\n");
    try h.expectSelection("stat");
    h.select(2, 0, 3, 4);
    h.feed("\n");
    try std.testing.expect(!h.screen.selection.isActive());
}

test "a scrolled-back view stays on its text while output arrives" {
    const h = try Harness.open(5, 2);
    defer h.close();
    try h.screen.setScrollbackCapacity(4);
    h.feed("1\r\n2\r\n3\r\n4");
    h.screen.view_offset = 1;
    try std.testing.expectEqual(@as(u32, '2'), h.screen.visibleCells(0)[0].rune);
    h.feed("\r\n5\r\n6");
    try std.testing.expectEqual(@as(u32, '2'), h.screen.visibleCells(0)[0].rune);
    // The ring is full: the view rests on its oldest line.
    h.feed("\r\n7\r\n8\r\n9");
    try std.testing.expectEqual(@as(u32, 4), h.screen.view_offset);
    try std.testing.expectEqual(@as(u32, '4'), h.screen.visibleCells(0)[0].rune);
    // The live view keeps following output, and so does scroll_on_output.
    h.screen.view_offset = 0;
    h.feed("\r\na");
    try std.testing.expectEqual(@as(u32, 0), h.screen.view_offset);
    h.screen.view_offset = 2;
    h.screen.scroll_on_output = true;
    h.feed("\r\nb");
    try std.testing.expectEqual(@as(u32, 0), h.screen.view_offset);
}

test "the copy-mode cursor follows its text and holds the view" {
    const h = try Harness.open(5, 2);
    defer h.close();
    // Copy mode outranks scroll_on_output: the cursor must stay in view.
    h.screen.scroll_on_output = true;
    try h.screen.setScrollbackCapacity(3);
    h.feed("1\r\n2");
    h.screen.copy_cursor = .{ .row = 1, .col = 0 };
    h.feed("\r\n3");
    try std.testing.expectEqual(@as(i32, 0), h.screen.copy_cursor.?.row);
    try std.testing.expectEqual(@as(u32, 0), h.screen.view_offset);
    h.feed("\r\n4\r\n5");
    try std.testing.expectEqual(@as(i32, -2), h.screen.copy_cursor.?.row);
    try std.testing.expectEqual(@as(u32, 2), h.screen.view_offset);
    // Evicted: it rests on the oldest line there is.
    h.feed("\r\n6\r\n7\r\n8");
    try std.testing.expectEqual(@as(i32, -3), h.screen.copy_cursor.?.row);
    try std.testing.expectEqual(@as(u32, 3), h.screen.view_offset);
}

test "search highlights follow their text" {
    const h = try Harness.open(5, 4);
    defer h.close();
    h.feed("hit\r\nb\r\nhit\r\nhit\x1b[1;3r\x1b[3;1H");
    const matches = try h.screen.search(std.testing.allocator, "hit");
    defer std.testing.allocator.free(matches);
    try std.testing.expectEqual(@as(usize, 3), matches.len);
    h.screen.setSearchHighlights(matches);
    // The last match sits below the region and does not move.
    h.feed("\n\n");
    h.screen.settleSearchRows();
    for (h.screen.search_highlights) |m| {
        const cells = h.screen.lineCellsAt(m.row).?;
        try std.testing.expectEqual(@as(u32, 'h'), cells[m.col].rune);
    }
}
