//! Tests ported from kitty/kitty_tests/screen.py — the most
//! comprehensive Screen-behavior battery in their suite. Skips
//! tests that depend on Kitty-specific machinery (PagerHist,
//! semantic_type, render-layer features) and tests that exercise
//! features we explicitly don't implement (DECDHL/DECDWL,
//! VT52, DECCOLM).

const std = @import("std");
const cell_mod = @import("../grid/cell.zig");
const harness = @import("test_harness.zig");
const Harness = harness.Harness;
const version = @import("../version.zig");

test "inserting, deleting, erasing and repeating characters" {
    try harness.expectCases(5, 2, &.{
        // ICH
        .{ "abcdefgh\x1b[1;2H\x1b[2@", "a··bc\nfgh", .{ 0, 1 } },
        .{ "abcde\x1b[Hx\x1b[2@y", "xy·bc", .{ 0, 2 } },
        .{ "abcde\x1b[H\x1b[20@", "", .{ 0, 0 } },
        // DCH
        .{ "abcde\x1b[2G\x1b[2P", "ade", .{ 0, 1 } },
        .{ "abcde\x1b[2G\x1b[P", "acde", .{ 0, 1 } },
        .{ "\x1b[40m\x1b[Kfoo\x1b[H\x1b[2P", "o", .{ 0, 0 } }, // wezterm issue 789
        // ECH
        .{ "abcde\x1b[2G\x1b[2X", "a··de", .{ 0, 1 } },
        .{ "abcde\x1b[2G\x1b[65535X", "a", .{ 0, 1 } },
        // EL
        .{ "abcde\x1b[2G\x1b[K", "a", .{ 0, 1 } },
        .{ "abcde\x1b[3G\x1b[1K", "···de", .{ 0, 2 } },
        .{ "abcde\x1b[2K", "", .{ 0, 4 } },
        // IRM
        .{ "abcde\x1b[2G\x1b[4hX", "aXbcd", .{ 0, 2 } },
        .{ "ab\x1b[H\x1b[4hXYZ", "XYZab", .{ 0, 3 } },
        // REP: what was printed last, which is no tab, and nothing after a reset
        .{ "x\x1b[3b", "xxxx", .{ 0, 4 } },
        .{ "h\x1b[1;2H\x1b[2ba", "hhha", .{ 0, 4 } },
        .{ "\x1b[5b", "", .{ 0, 0 } },
        .{ "\t\x1b[3b", "", .{ 0, 4 } },
        .{ "x\x1bc\x1b[3b", "", .{ 0, 0 } },
    });
}

test "erasing the screen" {
    const full = "12345\r\n12345\r\n12345";
    try harness.expectCases(5, 3, &.{
        .{ full ++ "\x1b[2;3H\x1b[J", "12345\n12", .{ 1, 2 } },
        .{ full ++ "\x1b[2;3H\x1b[1J", "\n···45\n12345", .{ 1, 2 } },
        .{ full ++ "\x1b[2;3H\x1b[2J", "", .{ 1, 2 } },
        .{ "\x1b#8", "EEEEE\nEEEEE\nEEEEE", .{ 0, 0 } }, // DECALN
    });
}

test "ED 3 wipes the scrollback alone" {
    const h = try Harness.open(3, 2);
    defer h.close();
    h.feed("a\r\nb\r\nc\r\nd\r\ne\r\nf");
    try std.testing.expect(h.screen.scrollbackCount() > 0);
    h.feed("\x1b[3J");
    try std.testing.expectEqual(0, h.screen.scrollbackCount());
    try h.expectScreen("e\nf");
    try h.expectCursor(1, 1);
}

test "moving the cursor" {
    try harness.expectCursorPath(80, 24, &.{
        .{ "\x1b[4H", .{ 3, 0 } },
        .{ "\x1b[3;2H", .{ 2, 1 } },
        .{ "\x1b[H", .{ 0, 0 } },
        .{ "\x1b[00000000003;0000000000000002H", .{ 2, 1 } },
        .{ "\x1b[999;999H", .{ 23, 79 } },
        .{ "\x1b[2A", .{ 21, 79 } }, // CUU
        .{ "\x1b[F", .{ 20, 0 } }, // CPL
        .{ "\x1b[3C", .{ 20, 3 } }, // CUF
        .{ "\x1b[3G", .{ 20, 2 } }, // CHA
        .{ "\x1b[G", .{ 20, 0 } },
        .{ "\x1b[B", .{ 21, 0 } }, // CUD
        .{ "\x1b[5G\x1b[2D", .{ 21, 2 } }, // CUB
        .{ "\x1b[5E", .{ 23, 0 } }, // CNL
        .{ "ab\x1b[100D", .{ 23, 0 } },
        .{ "\x1b[100A", .{ 0, 0 } },
        .{ "ab\x1b[2d", .{ 1, 2 } }, // VPA
        .{ "\x1b[d", .{ 0, 2 } },
        .{ "\r", .{ 0, 0 } },
        .{ "\x08", .{ 0, 0 } },
        .{ "ab\x08", .{ 0, 1 } },
        .{ "\n", .{ 1, 1 } },
        .{ "\x1bD", .{ 2, 1 } }, // IND
        .{ "\x1bM", .{ 1, 1 } }, // RI
        .{ "\x1bE", .{ 2, 0 } }, // NEL
        .{ "ab\x1b[20h\n", .{ 3, 0 } }, // LNM: LF returns as well
        .{ "\x1b[2;4H\x1b7\x1b[H\x1b8", .{ 1, 3 } }, // DECSC, DECRC
        .{ "\x1bcab\n", .{ 1, 2 } }, // RIS: from the top again, LNM off
    });
}

test "tab stops" {
    try harness.expectCursorPath(30, 2, &.{
        .{ "\t", .{ 0, 8 } },
        .{ "\t", .{ 0, 16 } },
        .{ "\t", .{ 0, 24 } },
        .{ "\t", .{ 0, 29 } }, // the last column
        .{ "\t", .{ 0, 29 } },
        .{ "\x1b[18G\x1b[2Z", .{ 0, 8 } }, // CBT
        .{ "\rboo\x1bH\r\n\t", .{ 1, 3 } }, // HTS sets one at the cursor
        .{ "\t", .{ 1, 8 } },
        .{ "\x1b[3g\x1b[6G\x1bH\r\t", .{ 1, 5 } }, // TBC took the others away
        .{ "\t", .{ 1, 29 } },
    });
}

test "scrolling, whole and between margins" {
    const full = "a\r\nb\r\nc\r\nd\r\ne";
    try harness.expectCases(3, 5, &.{
        .{ full ++ "\x1bD", "b\nc\nd\ne", .{ 4, 1 } },
        .{ full ++ "\x1b[H\x1bM", "\na\nb\nc\nd", .{ 0, 0 } },
        .{ full ++ "\x1b[2;1H\x1b[M", "a\nc\nd\ne", .{ 1, 0 } },
        .{ full ++ "\x1b[2;4r\x1b[4H\n", "a\nc\nd\n\ne", .{ 3, 0 } },
        .{ "\x1b[1;4r0\r\n1\r\n2\r\n3\r\n4\r\n5\r\n", "3\n4\n5", .{ 3, 0 } },
        // DL and IL on the bottom margin erase that row.
        .{ full ++ "\r\x1b[M", "a\nb\nc\nd", .{ 4, 0 } },
        .{ full ++ "\r\x1b[L", "a\nb\nc\nd", .{ 4, 0 } },
    });
}

test "screen.py: cursor_visible state survives alt screen toggle" {
    const h = try Harness.open(10, 5);
    defer h.close();
    // 1049 saves and restores the cursor's place; whether it shows stays
    // as last set, as in kitty.
    h.feed("\x1b[?1049h\x1b[?25l");
    try std.testing.expect(!h.screen.cursor_visible);
    h.feed("\x1b[?1049l");
    try std.testing.expect(!h.screen.cursor_visible);
}

test "screen.py: drawing marks its lines dirty, a cursor move none" {
    const h = try Harness.open(5, 3);
    defer h.close();
    for (h.screen.active) |*line| line.dirty = false;
    h.feed("\x1b[2;3H\x1b[3;5H\x1b[H");
    for (h.screen.active) |line| try std.testing.expect(!line.dirty);
    h.feed("aaaaaaaaa"); // wraps row 0 → 1
    for ([_]bool{ true, true, false }, h.screen.active) |dirty, line| try std.testing.expectEqual(dirty, line.dirty);
}

test "what the terminal answers" {
    for ([_][2][]const u8{
        // DA1: VT220 (62), sixel (4), ANSI color (22); DECID asks the same.
        .{ "\x1b[c", "\x1b[?62;4;22c" },
        .{ "\x1bZ", "\x1b[?62;4;22c" },
        // XTVERSION. Derived from build.zig.zon, never spelled out: a
        // literal here is what let it report 0.1.0 for three releases.
        .{ "\x1b[>q", "\x1bP>|sketerm " ++ version.string ++ "\x1b\\" },
        .{ "\x05", "" }, // ENQ: the answerback is empty
        // DSR
        .{ "\x1b[5n", "\x1b[0n" },
        .{ "\x1b[6n", "\x1b[1;1R" },
        .{ "12345\x1b[6n", "\x1b[1;6R" },
        .{ "\x1b[3;5r\x1b[?6h\x1b[4G\x1b[2d\x1b[6n", "\x1b[2;4R" }, // within the margins
        // DECRQM: 1 is set, 2 reset
        .{ "\x1b[?7$p", "\x1b[?7;1$y" },
        .{ "\x1b[?25$p", "\x1b[?25;1$y" },
        .{ "\x1b[?25l\x1b[?25$p", "\x1b[?25;2$y" },
        .{ "\x1b[?1015h\x1b[?1015$p", "\x1b[?1015;1$y" },
        .{ "\x1b[?1015h\x1b[?1006$p", "\x1b[?1006;2$y" },
        // DECRQSS: margins, cursor shape, no such setting (SGR has its own tests)
        .{ "\x1b[3;20r\x1bP$qr\x1b\\", "\x1bP1$r3;20r\x1b\\" },
        .{ "\x1b[5 q\x1bP$q q\x1b\\", "\x1bP1$r5 q\x1b\\" },
        .{ "\x1bP$qx\x1b\\", "\x1bP0$r\x1b\\" },
        // The window: not iconified, its size in pixels, a cell's, the
        // size in cells, the icon's and the window's title
        .{ "\x1b[11t", "\x1b[1t" },
        .{ "\x1b[14t", "\x1b[4;432;720t" },
        .{ "\x1b[16t", "\x1b[6;18;9t" },
        .{ "\x1b[18t", "\x1b[8;24;80t" },
        .{ "\x1b]0;hello world\x07\x1b[20t", "\x1b]Lhello world\x1b\\" },
        .{ "\x1b]0;hello world\x07\x1b[21t", "\x1b]lhello world\x1b\\" },
        .{ "\x1b]1337;ReportCellSize\x07", "\x1b]1337;ReportCellSize=18;9;1.0\x1b\\" },
        .{ "\x1b]50;?\x07", "\x1b]50;/usr/share/fonts/Hack-Regular.ttf\x1b\\" },
        // Colours: each byte twice, so ff is ffff
        .{ "\x1b]4;1;rgb:ff/80/00\x07\x1b]4;1;?\x07", "\x1b]4;1;rgb:ffff/8080/0000\x1b\\" },
        .{ "\x1b]10;rgb:ff/00/80\x07\x1b]10;?\x07", "\x1b]10;rgb:ffff/0000/8080\x1b\\" },
        .{ "\x1b]11;rgb:00/00/00\x07\x1b]11;?\x07", "\x1b]11;rgb:0000/0000/0000\x1b\\" },
        .{ "\x1b]10;rgb:80/40/20\x07\x1b]112\x07\x1b]12;?\x07", "\x1b]12;rgb:8080/4040/2020\x1b\\" }, // no cursor colour: the text's
        .{ "\x1b]17;rgb:ffff/0000/0000\x07\x1b]17;?\x07", "\x1b]17;rgb:ffff/0000/0000\x1b\\" },
        .{ "\x1b]21;background=#000000\x07\x1b]21;background=?\x07", "\x1b]21;background=rgb:0000/0000/0000\x1b\\" },
        // kitty: keyboard flags, graphics, and graphics asked to be quiet
        .{ "\x1b[=5;1u\x1b[?u", "\x1b[?5u" },
        .{ "\x1b_Gi=42,a=q\x1b\\", "\x1b_Gi=42;OK\x1b\\" },
        .{ "\x1b_Gi=42,a=q,q=1\x1b\\", "" },
        // XTGETTCAP: "TN" and "sketerm-256color" in hex, then "ZZZ", unknown
        .{ "\x1bP+q544E\x1b\\", "\x1bP1+r544E=736B657465726D2D323536636F6C6F72\x1b\\" },
        .{ "\x1bP+q5A5A5A\x1b\\", "\x1bP0+r5A5A5A\x1b\\" },
    }) |case| {
        const h = try Harness.open(80, 24);
        defer h.close();
        h.screen.cell_pixel_w = 9;
        h.screen.cell_pixel_h = 18;
        h.screen.font_name = "/usr/share/fonts/Hack-Regular.ttf";
        h.feed(case[0]);
        try h.expectReply(case[1]);
    }
}

test "screen.py: resize preserves content (truncate/pad mode)" {
    const h = try Harness.open(5, 3);
    defer h.close();
    h.feed("abcde\r\n12345");
    try h.screen.resize(7, 3);
    try h.expectLine(0, "abcde");
    try h.expectLine(1, "12345");
}

test "screen.py: resize clamps cursor inside new bounds" {
    const h = try Harness.open(10, 10);
    defer h.close();
    h.feed("\x1b[8;8H"); // cursor at (7,7)
    try h.screen.resize(5, 5);
    try std.testing.expect(h.screen.row < 5);
    try std.testing.expect(h.screen.col < 5);
}

test "screen.py: OSC 8 stamps link_id on cells, a malformed one does not" {
    const h = try Harness.open(10, 1);
    defer h.close();
    h.feed("\x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\X\x1b]8moo\x07X");
    for (0..6) |col| {
        const cell = h.screen.cellAt(0, @intCast(col));
        try std.testing.expectEqual(col < 4, cell.flags & cell_mod.FLAG_HAS_LINK != 0);
        try std.testing.expectEqual(col < 4, cell.linkId() != 0);
    }
}

test "DEC graphics, single shifts and strings that say nothing" {
    try harness.expectCases(5, 1, &.{
        .{ "\x1b(0q\x1b(Bq", "─q", .{ 0, 2 } },
        .{ "\x1b)0\x0e/_q\x0fq", "/ ─q", .{ 0, 4 } }, // SO, SI; '/' is below the translated range, '_' is a blank
        .{ "\x1b(0\x1bNaa", "a▒", .{ 0, 2 } }, // SS2 and SS3 are for one character
        .{ "\x1b(0\x1bOaa", "a▒", .{ 0, 2 } },
        .{ "\x1b(0\x1bcq", "q", .{ 0, 1 } }, // RIS
        .{ "a\x1b^+\\+\x1b\\b", "ab", .{ 0, 2 } }, // PM
        .{ "a\x1b_+\\+\x1b\\b", "ab", .{ 0, 2 } }, // APC
    });
}

test "parser.py: DA2 (CSI > c) reply" {
    const h = try Harness.open(5, 1);
    defer h.close();
    h.feed("\x1b[>c");
    const v = try std.SemanticVersion.parse(version.string);
    var buf: [32]u8 = undefined;
    try h.expectReply(try std.fmt.bufPrint(&buf, "\x1b[>42;{d};0c", .{v.major * 10000 + v.minor * 100 + v.patch}));
}

test "text and wide characters at the last column" {
    try harness.expectCases(4, 3, &.{
        .{ "abcde", "abcd\ne", .{ 1, 1 } },
        .{ "abc中", "abc\n中«", .{ 1, 2 } },
        .{ "\n123\n\r45", "\n123\n45", .{ 2, 2 } },
        // DECAWM off: the last column is overwritten, also when a wrap
        // was pending, and what is wide is dropped.
        .{ "\x1b[?7labcdef", "abcf", .{ 0, 3 } },
        .{ "abcd\x1b[?7lX", "abcX", .{ 0, 3 } },
        .{ "\x1b[?7labc中", "abc", .{ 0, 3 } },
        .{ "\x1b[?7labc中d", "abcd", .{ 0, 3 } },
        // Back on, nothing is pending until the next print there.
        .{ "abcd\x1b[?7lX\x1b[?7hYZ", "abcY\nZ", .{ 1, 1 } },
        .{ "\x1b[?7labc中d\x1b[?7h\x1b[1;4H中", "abcd\n中«", .{ 1, 2 } },
        // DECRC gives back a pending wrap, not just the last column.
        .{ "abcd\x1b7\x1b[H\x1b8!", "abcd\n!", .{ 1, 1 } },
        .{ "abcd\x1b[1;4H\x1b7\x1b[H\x1b8X", "abcX", .{ 0, 3 } },
    });
}

test "xterm: DL at the top row, LF and SU at a full-height region all feed scrollback" {
    const h = try Harness.open(4, 3);
    defer h.close();
    // Deliberate: xterm and alacritty save a line deleted at row 0; do not "fix" it.
    h.feed("a\r\nb\r\nc\x1b[1;1H\x1b[M");
    try std.testing.expectEqual(@as(usize, 1), h.screen.scrollbackCount());
    try h.expectLine(0, "b");
    // DL below the top row saves nothing.
    h.feed("\x1b[2;1H\x1b[M");
    try std.testing.expectEqual(@as(usize, 1), h.screen.scrollbackCount());
    h.feed("\x1b[3;1Hx\r\ny\r\nz\x1b[S");
    try std.testing.expectEqual(@as(usize, 4), h.screen.scrollbackCount());
    try h.expectLine(0, "y");
    // Inside a region that does not start at row 0 nothing is saved.
    h.feed("\x1b[2;3r\x1b[3;1H\n\x1b[S");
    try std.testing.expectEqual(@as(usize, 4), h.screen.scrollbackCount());
}

test "xterm: concealed text is still copied" {
    const h = try Harness.open(8, 1);
    defer h.close();
    h.feed("a\x1b[8mbc\x1b[28md");
    h.select(0, 0, 0, 4);
    try h.expectSelection("abcd");
}

test "visibleLine: scrollback rows first while scrolled back, clamped, never on the alt screen" {
    const h = try Harness.open(4, 2);
    defer h.close();
    h.feed("a\r\nb\r\nc\r\nd");
    const s = h.screen;
    s.view_offset = 1;
    try std.testing.expectEqual(@as(u32, 'b'), s.visibleCells(0)[0].rune);
    try std.testing.expectEqual(@as(u32, 'c'), s.visibleCells(1)[0].rune);
    s.view_offset = 99;
    try std.testing.expectEqual(@as(u32, 2), s.clampedViewOffset());
    try std.testing.expectEqual(@as(u32, 'a'), s.visibleLine(0).cells[0].rune);
    h.feed("\x1b[?1049hz");
    try std.testing.expectEqual(@as(u32, 0), s.clampedViewOffset());
    try std.testing.expectEqual(@as(u32, 'z'), s.visibleCells(0)[0].rune);
    try std.testing.expectEqual(@as(usize, 4), s.visibleCells(1).len);
}

test "a scroll offset left over on the alt screen does not shift the dump or image anchors' view" {
    const h = try Harness.open(4, 2);
    defer h.close();
    h.feed("a\r\nb\r\nc\r\nd\x1b[?1049hz");
    h.screen.view_offset = 2;
    const text = try h.screen.extractScreen(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "z"));
    try std.testing.expect(std.mem.indexOfScalar(u8, text, 'a') == null);
}

test "VPA, CUP and DECRC within origin mode's margins" {
    try harness.expectCursorPath(8, 6, &.{
        .{ "\x1b[3;5r\x1b[?6h\x1b[4G\x1b[2d", .{ 3, 3 } },
        .{ "\x1b[65535d", .{ 4, 3 } },
        .{ "\x1b[d", .{ 2, 3 } },
    });
    try harness.expectCursorPath(8, 6, &.{
        .{ "\x1b[?6h\x1b[6;2H\x1b7\x1b[?6l\x1b[2;4r\x1b8", .{ 3, 1 } },
        .{ "\x1b[H\x1b7\x1b[4;6r\x1b8", .{ 3, 0 } },
    });
}

test "RIS retires saved cursor, charset and link state" {
    const h = try Harness.open(8, 4);
    defer h.close();
    h.feed("\x1b[3;4H\x1b(0\x1b]8;;https://example.org\x1b\\\x1b7\x1bc\x1b8q");
    try h.expectScreen("q");
    try std.testing.expectEqual(0, h.screen.current_link_id);
}

test "DECSC and 1048 on the alternate buffer leave the 1049 return position intact" {
    for ([_][]const u8{ "\x1b7", "\x1b[?1048h", "\x1b[s" }) |save| {
        const h = try Harness.open(8, 4);
        defer h.close();
        h.feed("main\x1b[?1049h\x1b[3;2H");
        h.feed(save);
        h.feed("\x1b[H\x1b8");
        try h.expectCursor(2, 1);
        h.feed("\x1b[?1049l!");
        try h.expectLine(0, "main!");
    }
}

test "saved cursors resize with their own buffers and RIS clears both" {
    const h = try Harness.open(4, 4);
    defer h.close();
    h.feed("\x1b[2;1Hmain\x1b[?1049h\x1b[4;1Haway\x1b7\x1b[H");
    try h.screen.resize(6, 3);
    h.feed("\x1b[?1048l!");
    try h.expectLine(2, "away!");
    h.feed("\x1b[?1049l!");
    try h.expectLine(1, "main!");
    h.feed("\x1b[?47h\x1bc\x1b8");
    try h.expectCursor(0, 0);
    h.feed("\x1b[?47l\x1b8");
    try h.expectCursor(0, 0);
}

test "ill-formed UTF-8 prints U+FFFD whole or split across reads" {
    for ([_][]const u8{ "\xC0\xAF", "\xE0\x80\xAF", "\xED\xA0\x80", "\xF4\x90\x80\x80" }) |bytes| {
        for ([_]bool{ true, false }) |whole| {
            const h = try Harness.open(8, 1);
            defer h.close();
            h.feed("a");
            if (whole) h.feed(bytes) else for (bytes) |b| h.feed(&.{b});
            h.feed("b");
            try h.expectScreen("a\u{FFFD}b");
        }
    }
}

test "OSC 8: a repeated link keeps its id, so older links keep their target" {
    const h = try Harness.open(40, 4);
    defer h.close();
    h.feed("\x1b]8;;https://first.example\x07a\x1b]8;;\x07\r\n");
    const first = h.screen.cellAt(0, 0).linkId();
    // More opens than there are ids, over two targets.
    for (0..300) |_| {
        h.feed("\x1b]8;;https://b.example\x07b\x1b]8;;\x07");
        h.feed("\x1b]8;;https://c.example\x07c\x1b]8;;\x07\x1b[2;1H");
    }
    try std.testing.expectEqualStrings("https://first.example", h.screen.linkUri(first).?);
    try std.testing.expectEqual(@as(usize, 3), h.screen.links.count());
}

test "OSC 8: links with different id= stay apart, the same id= rejoins" {
    const h = try Harness.open(40, 2);
    defer h.close();
    h.feed("\x1b]8;id=x;https://a\x07a\x1b]8;id=y;https://a\x07b\x1b]8;;https://a\x07c\x1b]8;id=x;https://a\x07d\x1b]8;id=x;https://b\x07e");
    const x = h.screen.cellAt(0, 0).linkId();
    const y = h.screen.cellAt(0, 1).linkId();
    const none = h.screen.cellAt(0, 2).linkId();
    try std.testing.expect(x != y and y != none and x != none);
    try std.testing.expectEqual(x, h.screen.cellAt(0, 3).linkId());
    // The same id= on another target is another link.
    try std.testing.expect(h.screen.cellAt(0, 4).linkId() != x);
    try std.testing.expectEqualStrings("https://b", h.screen.linkUri(h.screen.cellAt(0, 4).linkId()).?);
}

test "OSC 8: both halves of a wide character are the link" {
    const h = try Harness.open(10, 2);
    defer h.close();
    h.feed("\x1b]8;;https://cjk\x07\xe4\xb8\xad\xe6\x96\x87\x1b]8;;\x07.");
    for (0..4) |col| try std.testing.expectEqualStrings("https://cjk", h.screen.linkUri(h.screen.cellAt(0, @intCast(col)).linkId()).?);
    try std.testing.expectEqual(0, h.screen.cellAt(0, 4).linkId());
}

test "OSC 8: an oversized target links nothing" {
    const h = try Harness.open(40, 2);
    defer h.close();
    const uri = "https://e/" ++ @import("../util/repeat.zig").repeat("x", 9000);
    h.feed("\x1b]8;;https://ok\x07a\x1b]8;;" ++ uri ++ "\x07b");
    try std.testing.expect(h.screen.cellAt(0, 0).linkId() != 0);
    try std.testing.expectEqual(0, h.screen.cellAt(0, 1).linkId());
    try std.testing.expectEqual(@as(usize, 1), h.screen.links.count());
}

test "a reset ends a synchronized update, insert mode and newline mode" {
    for ([_][]const u8{ "\x1bc", "\x1b[!p" }) |reset| {
        const h = try Harness.open(8, 2);
        defer h.close();
        h.feed("\x1b[?2026h\x1b[4h\x1b[20h");
        try std.testing.expect(h.screen.sync_output and h.screen.insert_mode and h.screen.line_feed_mode);
        h.feed(reset);
        try std.testing.expect(!h.screen.sync_output);
        try std.testing.expect(!h.screen.insert_mode);
        try std.testing.expect(!h.screen.line_feed_mode);
        try std.testing.expect(h.screen.dirty);
    }
}
