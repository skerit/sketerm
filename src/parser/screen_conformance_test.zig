//! Tests ported from kitty/kitty_tests/screen.py — the most
//! comprehensive Screen-behavior battery in their suite. Skips
//! tests that depend on Kitty-specific machinery (PagerHist,
//! semantic_type, render-layer features) and tests that exercise
//! features we explicitly don't implement (DECDHL/DECDWL,
//! VT52, DECCOLM).

const std = @import("std");
const cell_mod = @import("../grid/cell.zig");
const Harness = @import("test_harness.zig").Harness;
const version = @import("../version.zig");

// ── test_char_manipulation ────────────────────────────────────────

test "screen.py: insert_characters shifts right + pads with blanks" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("abcde\x1b[H"); // cursor home
    h.feed("\x1b[C"); // CUF 1 → col 1
    h.feed("\x1b[2@"); // ICH 2
    try h.expectLine(0, "a  bc");
}

test "screen.py: insert_characters with huge n empties row" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("abcde\x1b[H");
    h.feed("\x1b[20@");
    try h.expectLine(0, "");
}

test "screen.py: delete_characters shifts remainder left" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("abcde\x1b[H");
    h.feed("\x1b[C"); // col 1
    h.feed("\x1b[2P");
    try h.expectLine(0, "ade");
}

test "screen.py: erase_characters fills with blanks (preserves trailing)" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("abcde\x1b[H");
    h.feed("\x1b[C"); // col 1
    h.feed("\x1b[2X");
    try h.expectLine(0, "a  de");
}

test "screen.py: erase_in_line modes 0/1/2" {
    // Mode 0 (default): cursor → end.
    {
        var h = try Harness.init(std.testing.allocator, 5, 1);
        defer h.deinit();
        h.arm();
        h.feed("abcde\x1b[H\x1b[C\x1b[K");
        try h.expectLine(0, "a");
    }
    // Mode 1: start → cursor (inclusive).
    {
        var h = try Harness.init(std.testing.allocator, 5, 1);
        defer h.deinit();
        h.arm();
        h.feed("abcde\x1b[H\x1b[C\x1b[C\x1b[1K");
        try h.expectLine(0, "   de");
    }
    // Mode 2: whole line.
    {
        var h = try Harness.init(std.testing.allocator, 5, 1);
        defer h.deinit();
        h.arm();
        h.feed("abcde\x1b[2K");
        try h.expectLine(0, "");
    }
}

// ── test_erase_in_screen ──────────────────────────────────────────

test "screen.py: ED 0 erases cursor → end-of-screen" {
    var h = try Harness.init(std.testing.allocator, 5, 5);
    defer h.deinit();
    h.arm();
    var i: u8 = 0;
    while (i < 5) : (i += 1) {
        h.feed("12345");
        if (i < 4) h.feed("\r\n");
    }
    h.feed("\x1b[2;3H"); // row 1 col 2
    h.feed("\x1b[J"); // ED 0
    try h.expectLine(0, "12345");
    try h.expectLine(1, "12");
    try h.expectLine(2, "");
}

test "screen.py: ED 1 erases start → cursor" {
    var h = try Harness.init(std.testing.allocator, 5, 5);
    defer h.deinit();
    h.arm();
    var i: u8 = 0;
    while (i < 5) : (i += 1) {
        h.feed("12345");
        if (i < 4) h.feed("\r\n");
    }
    h.feed("\x1b[2;3H");
    h.feed("\x1b[1J");
    try h.expectLine(0, "");
    try h.expectLine(1, "   45");
    try h.expectLine(2, "12345");
}

test "screen.py: ED 2 erases entire screen" {
    var h = try Harness.init(std.testing.allocator, 5, 3);
    defer h.deinit();
    h.arm();
    h.feed("12345\r\n12345\r\n123");
    h.feed("\x1b[2J");
    var r: u16 = 0;
    while (r < 3) : (r += 1) {
        try h.expectLine(r, "");
    }
}

// ── test_cursor_movement ──────────────────────────────────────────

test "screen.py: cursor_up clamps + cursor_forward + CHA" {
    var h = try Harness.init(std.testing.allocator, 5, 5);
    defer h.deinit();
    h.arm();
    var i: u8 = 0;
    while (i < 5) : (i += 1) {
        h.feed("12345");
        if (i < 4) h.feed("\r\n");
    }
    h.feed("\x1b[2A"); // CUU 2 from (4,4) → row 2
    try h.expectCursor(2, 4);
    h.feed("\x1b[F"); // CPL 1 → row 1 col 0
    try h.expectCursor(1, 0);
    h.feed("\x1b[3C"); // CUF 3
    try std.testing.expectEqual(@as(u16, 3), h.screen.col);
    h.feed("\x1b[3G"); // CHA col 3 → 1-indexed → col 2
    try std.testing.expectEqual(@as(u16, 2), h.screen.col);
    try std.testing.expectEqual(@as(u16, 1), h.screen.row);
    h.feed("\x1b[B"); // CUD 1
    try std.testing.expectEqual(@as(u16, 2), h.screen.row);
    h.feed("\x1b[5E"); // CNL 5 (wraps to last row)
    try h.expectCursor(4, 0);
}

test "screen.py: ESC D (IND) line feed; ESC M (RI) reverse" {
    var h = try Harness.init(std.testing.allocator, 5, 5);
    defer h.deinit();
    h.arm();
    var i: u8 = 0;
    while (i < 5) : (i += 1) {
        h.feed("12345");
        if (i < 4) h.feed("\r\n");
    }
    // After draws, cursor at (4, 5). IND scrolls.
    h.feed("\x1bD");
    try h.expectLine(4, "");
    // RI from row 0 also scrolls down (clears row 0).
    h.feed("12345\x1b[H\x1bM");
    try h.expectLine(0, "");
}

// ── test_backspace ────────────────────────────────────────────────

test "screen.py: backspace at col 0 doesn't move past margin" {
    var h = try Harness.init(std.testing.allocator, 5, 2);
    defer h.deinit();
    h.arm();
    h.feed("abcde"); // cursor wraps logically at right edge
    h.feed("f"); // forces wrap → row 1, col 1
    try h.expectCursor(1, 1);
    h.feed("\x1b[100D"); // CUB huge → clamp to col 0
    try std.testing.expectEqual(@as(u16, 0), h.screen.col);
    try std.testing.expectEqual(@as(u16, 1), h.screen.row);
}

// ── test_tab_stops ────────────────────────────────────────────────

test "screen.py: HT advances to next 8-col stop" {
    var h = try Harness.init(std.testing.allocator, 30, 1);
    defer h.deinit();
    h.arm();
    h.feed("\t"); // → col 8
    try std.testing.expectEqual(@as(u16, 8), h.screen.col);
    h.feed("\t"); // → col 16
    try std.testing.expectEqual(@as(u16, 16), h.screen.col);
    h.feed("\t"); // → col 24
    try std.testing.expectEqual(@as(u16, 24), h.screen.col);
    h.feed("\t"); // → cols-1 = 29 (last col)
    try std.testing.expectEqual(@as(u16, 29), h.screen.col);
}

test "screen.py: HTS sets stop, CSI g clears" {
    var h = try Harness.init(std.testing.allocator, 30, 1);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[3g"); // clear all
    h.feed("\x1b[6G"); // CHA 6 → col 5
    h.feed("\x1bH"); // HTS at col 5
    h.feed("\r");
    h.feed("\t"); // → col 5
    try std.testing.expectEqual(@as(u16, 5), h.screen.col);
}

// ── test_sgr ──────────────────────────────────────────────────────

test "screen.py: SGR bold + blink + 256-color palette" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[0;1;5;37;42mA");
    const c = h.screen.cellAt(0, 0);
    const style = h.screen.pool.get(c.style_ref);
    try std.testing.expect(style.attrs.bold);
    try std.testing.expect(style.attrs.blink);
    try std.testing.expect(style.fg == .palette);
    try std.testing.expectEqual(@as(u8, 7), style.fg.palette);
    try std.testing.expect(style.bg == .palette);
    try std.testing.expectEqual(@as(u8, 2), style.bg.palette);
}

test "screen.py: SGR 0 resets" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[1;31mA\x1b[0mB");
    const a = h.screen.cellAt(0, 0);
    const sa = h.screen.pool.get(a.style_ref);
    try std.testing.expect(sa.attrs.bold);
    const b = h.screen.cellAt(0, 1);
    const sb = h.screen.pool.get(b.style_ref);
    try std.testing.expect(!sb.attrs.bold);
    try std.testing.expect(sb.fg == .default);
}

test "screen.py: SGR empty == SGR 0" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[1mA\x1b[mB");
    const b = h.screen.cellAt(0, 1);
    const sb = h.screen.pool.get(b.style_ref);
    try std.testing.expect(!sb.attrs.bold);
}

// ── test_cursor_hidden (mode 25 with alt screen) ──────────────────

test "screen.py: cursor_visible state survives alt screen toggle" {
    var h = try Harness.init(std.testing.allocator, 10, 5);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[?1049h"); // → alt
    h.feed("\x1b[?25l"); // hide
    try std.testing.expect(!h.screen.cursor_visible);
    h.feed("\x1b[?1049l"); // → main
    // Kitty's behavior: cursor_visible state persists. Our 1049
    // does cursor save/restore but cursor_visible isn't part of
    // the saved set — it stays as last-set.
    try std.testing.expect(!h.screen.cursor_visible);
}

// ── test_dirty_lines (subset — we have row-level dirty bit) ───────

test "screen.py: drawing marks affected lines dirty" {
    var h = try Harness.init(std.testing.allocator, 5, 5);
    defer h.deinit();
    h.arm();
    // Reset all dirty bits to start clean.
    var r: u16 = 0;
    while (r < 5) : (r += 1) h.screen.line(r).dirty = false;
    h.feed("aaaaaaaaa"); // wraps row 0 → 1
    try std.testing.expect(h.screen.line(0).dirty);
    try std.testing.expect(h.screen.line(1).dirty);
    try std.testing.expect(!h.screen.line(2).dirty);
}

// ── test_da1 ──────────────────────────────────────────────────────

test "screen.py: DA1 reply mentions VT220 + ANSI color (we add sixel)" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[c");
    // We advertise VT220 (62), sixel (4), ANSI color (22).
    try std.testing.expectEqualStrings("\x1b[?62;4;22c", h.wtc.items);
}

// ── test_resize (truncate-pad behavior; we don't reflow yet) ──────

test "screen.py: resize preserves content (truncate/pad mode)" {
    var h = try Harness.init(std.testing.allocator, 5, 3);
    defer h.deinit();
    h.arm();
    h.feed("abcde\r\n12345");
    try h.screen.resize(7, 3);
    try h.expectLine(0, "abcde");
    try h.expectLine(1, "12345");
}

test "screen.py: resize clamps cursor inside new bounds" {
    var h = try Harness.init(std.testing.allocator, 10, 10);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[8;8H"); // cursor at (7,7)
    try h.screen.resize(5, 5);
    try std.testing.expect(h.screen.row < 5);
    try std.testing.expect(h.screen.col < 5);
}

// ── test_hyperlinks (OSC 8) ───────────────────────────────────────

test "screen.py: OSC 8 stamps link_id on cells" {
    var h = try Harness.init(std.testing.allocator, 10, 1);
    defer h.deinit();
    h.arm();
    h.feed("\x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\");
    var col: u16 = 0;
    while (col < 4) : (col += 1) {
        const cell = h.screen.cellAt(0, col);
        try std.testing.expect(cell.flags & cell_mod.FLAG_HAS_LINK != 0); // has link
        try std.testing.expect(cell.linkId() != 0);
    }
    // After end-link, no link on subsequent cells.
    h.feed("X");
    const c = h.screen.cellAt(0, 4);
    try std.testing.expect(c.flags & cell_mod.FLAG_HAS_LINK == 0);
}

// ── test_charsets (DEC special graphics) ──────────────────────────

test "parser.py: ESC ( 0 + 0x0e (SO) translates ASCII to box-drawing" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("\x1b)0\x0e/_"); // designate G1 = dec_graphics, then SO
    // '/' (0x2F) is below 0x5F → unchanged, '_' (0x5F) → space.
    const c0 = h.screen.cellAt(0, 0);
    try std.testing.expectEqual(@as(u32, '/'), c0.rune);
    const c1 = h.screen.cellAt(0, 1);
    // '_' maps to space (rune 0x20).
    try std.testing.expectEqual(@as(u32, 0x20), c1.rune);
}

test "parser.py: ESC ( 0 designates G0; print 'q' as ─" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("\x1b(0q"); // G0 ← dec_graphics, then 'q' → ─
    const c0 = h.screen.cellAt(0, 0);
    try std.testing.expectEqual(@as(u32, 0x2500), c0.rune);
}

// ── test_osc_codes (subset we implement) ──────────────────────────

test "parser.py: OSC 0 / OSC 2 set title (BEL terminated)" {
    var h = try Harness.init(std.testing.allocator, 10, 1);
    defer h.deinit();
    h.arm();
    h.feed("a\x1b]2;hello\x07b");
    try std.testing.expect(h.titles.items.len > 0);
    try std.testing.expectEqualStrings("hello", h.titles.items[0]);
}

test "parser.py: OSC 2 with ST terminator" {
    var h = try Harness.init(std.testing.allocator, 10, 1);
    defer h.deinit();
    h.arm();
    h.feed("\x1b]2;world\x1b\\");
    try std.testing.expect(h.titles.items.len > 0);
    try std.testing.expectEqualStrings("world", h.titles.items[0]);
}

test "parser.py: OSC 8 malformed (no second ;) ignored" {
    var h = try Harness.init(std.testing.allocator, 10, 1);
    defer h.deinit();
    h.arm();
    h.feed("\x1b]8moo\x07X");
    // No link should be active; the 'X' has no link flag.
    const c = h.screen.cellAt(0, 0);
    try std.testing.expect(c.flags & cell_mod.FLAG_HAS_LINK == 0);
}

// ── test_csi_code_rep (REP) ───────────────────────────────────────

test "parser.py: REP repeats last printed glyph" {
    var h = try Harness.init(std.testing.allocator, 10, 1);
    defer h.deinit();
    h.arm();
    h.feed("x\x1b[7b"); // print x, REP 7 → x repeated 7 more
    try h.expectLine(0, "xxxxxxxx");
}

test "parser.py: REP without prior print is a no-op" {
    var h = try Harness.init(std.testing.allocator, 10, 1);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[5b"); // no last-printed → nothing
    try h.expectLine(0, "");
}

test "parser.py: REP after a TAB is a no-op (TAB isn't a glyph)" {
    var h = try Harness.init(std.testing.allocator, 10, 1);
    defer h.deinit();
    h.arm();
    h.feed("\t\x1b[3b");
    const r = try h.line(std.testing.allocator, 0);
    defer std.testing.allocator.free(r);
    // Tab moves cursor; REP has no glyph to repeat. No printed
    // characters appear on the line.
    try std.testing.expectEqualStrings("", r);
}

// ── test_oth_codes (PM / SOS unrecognized) ────────────────────────

test "parser.py: PM (ESC ^ ... ESC \\) is silently consumed" {
    var h = try Harness.init(std.testing.allocator, 10, 1);
    defer h.deinit();
    h.arm();
    h.feed("a\x1b^+\\+\x1b\\b");
    try h.expectLine(0, "ab");
}

test "parser.py: APC with unrecognized command consumed silently" {
    var h = try Harness.init(std.testing.allocator, 10, 1);
    defer h.deinit();
    h.arm();
    h.feed("a\x1b_+\\+\x1b\\b");
    try h.expectLine(0, "ab");
}

// ── test_bottom_margin / test_top_and_bottom_margin (DECSTBM) ─────

test "screen.py: DECSTBM bottom-margin scroll" {
    var h = try Harness.init(std.testing.allocator, 10, 6);
    defer h.deinit();
    h.arm();
    // CSI 1;5 r — top=1, bottom=5 (1-indexed) → 0..4 inclusive.
    h.feed("\x1b[1;5r");
    var i: u8 = 0;
    while (i < 6) : (i += 1) {
        var b: [1]u8 = .{'0' + i};
        h.feed(&b);
        h.feed("\r\n");
    }
    // Inside-region rows scroll while writing more.
    var j: u8 = 6;
    while (j < 8) : (j += 1) {
        var b: [1]u8 = .{'0' + j};
        h.feed(&b);
        h.feed("\r\n");
    }
    // Row 5 (outside region) should still hold whatever was there
    // when we last touched it. Inside-region rows show '4','5','6','7'.
    try h.expectLine(0, "4");
    try h.expectLine(1, "5");
    try h.expectLine(2, "6");
    try h.expectLine(3, "7");
}

// ── test_osc_52 (more thorough, from screen.py) ───────────────────

test "screen.py: OSC 52 with non-base64 chars rejected" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    // Capture the clipboard set sink.
    const Spy = struct {
        var captured: [16]u8 = undefined;
        var captured_len: usize = 0;
        fn cb(_: ?*anyopaque, t: []const u8) void {
            const n = @min(t.len, captured.len);
            @memcpy(captured[0..n], t[0..n]);
            captured_len = n;
        }
    };
    Spy.captured_len = 0;
    h.screen.sink.on_clipboard_set = Spy.cb;
    h.feed("\x1b]52;c;@@@@@\x07");
    try std.testing.expectEqual(@as(usize, 0), Spy.captured_len);
}

// ── test_dirty_lines: cursor-only moves don't dirty rows ──────────

test "screen.py: cursor-only moves don't dirty unaffected rows" {
    var h = try Harness.init(std.testing.allocator, 5, 5);
    defer h.deinit();
    h.arm();
    // Reset all dirty bits.
    var r: u16 = 0;
    while (r < 5) : (r += 1) h.screen.line(r).dirty = false;
    // Cursor moves only — no draw.
    h.feed("\x1b[3;3H\x1b[5;5H");
    // None of the rows should have been marked dirty by cursor moves.
    r = 0;
    while (r < 5) : (r += 1) {
        try std.testing.expect(!h.screen.line(r).dirty);
    }
}

// ── DECRQM private mode query ────────────────────────────────────

test "parser.py: DECRQM (CSI ? Pa $ p) reports cursor visible" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[?25$p");
    // Reply: ESC [ ? 25 ; Ps $ y where Ps=1 (set, default visible).
    try std.testing.expectEqualStrings("\x1b[?25;1$y", h.wtc.items);
    h.wtc.clearRetainingCapacity();
    h.feed("\x1b[?25l");
    h.feed("\x1b[?25$p");
    try std.testing.expectEqualStrings("\x1b[?25;2$y", h.wtc.items);
}

// ── test_da1 with DECID (ESC Z) ──────────────────────────────────

test "parser.py: DECID (ESC Z) emits DA1 reply" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("\x1bZ");
    try std.testing.expectEqualStrings("\x1b[?62;4;22c", h.wtc.items);
}

// ── ENQ (0x05) — answerback (we send empty) ──────────────────────

test "parser.py: ENQ (0x05) is silently consumed" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("\x05");
    // No response bytes from us (answerback string is empty).
    try std.testing.expectEqual(@as(usize, 0), h.wtc.items.len);
}

// ── test_dcs_codes (DECRQSS subset) ──────────────────────────────

test "parser.py: DECRQSS m (SGR query) replies with current SGR" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("\x1bP$qm\x1b\\");
    // We reply DCS 1 $ r 0m ST regardless of current SGR (v1 stub).
    try std.testing.expectEqualStrings("\x1bP1$r0m\x1b\\", h.wtc.items);
}

test "parser.py: DECRQSS r (DECSTBM query) replies with margins" {
    var h = try Harness.init(std.testing.allocator, 10, 24);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[3;20r"); // top=3 bottom=20
    h.wtc.clearRetainingCapacity();
    h.feed("\x1bP$qr\x1b\\");
    try std.testing.expectEqualStrings("\x1bP1$r3;20r\x1b\\", h.wtc.items);
}

test "parser.py: DECRQSS \" q (DECSCUSR query) replies with shape" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[5 q"); // DECSCUSR 5 = bar_blink
    h.wtc.clearRetainingCapacity();
    h.feed("\x1bP$q q\x1b\\");
    try std.testing.expectEqualStrings("\x1bP1$r5 q\x1b\\", h.wtc.items);
}

test "parser.py: DECRQSS unknown selector replies negative" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("\x1bP$qx\x1b\\");
    // Negative reply: DCS 0 $ r ST.
    try std.testing.expectEqualStrings("\x1bP0$r\x1b\\", h.wtc.items);
}

// ── XTVERSION + DA2 ──────────────────────────────────────────────

test "parser.py: XTVERSION (CSI > q) reply" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[>q");
    // Derived from build.zig.zon, never spelled out: a literal here is
    // what let XTVERSION report 0.1.0 for three releases.
    try std.testing.expectEqualStrings("\x1bP>|sketerm " ++ version.string ++ "\x1b\\", h.wtc.items);
}

test "parser.py: DA2 (CSI > c) reply" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[>c");
    const v = try std.SemanticVersion.parse(version.string);
    var buf: [32]u8 = undefined;
    const want = try std.fmt.bufPrint(&buf, "\x1b[>42;{d};0c", .{v.major * 10000 + v.minor * 100 + v.patch});
    try std.testing.expectEqualStrings(want, h.wtc.items);
}

// ── window-state queries (CSI t) ─────────────────────────────────

test "parser.py: CSI 18 t reports cell-size in rows;cols" {
    var h = try Harness.init(std.testing.allocator, 80, 24);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[18t");
    try std.testing.expectEqualStrings("\x1b[8;24;80t", h.wtc.items);
}

test "parser.py: CSI 11 t reports window state (not iconified)" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[11t");
    try std.testing.expectEqualStrings("\x1b[1t", h.wtc.items);
}

// ── xterm reference behaviour (charproc.c / util.c) ──────────────

test "xterm: DECAWM reset while a wrap is pending drops the wrap; the print overwrites the last column" {
    var h = try Harness.init(std.testing.allocator, 4, 3);
    defer h.deinit();
    h.feed("abcd");
    try std.testing.expect(h.screen.pending_wrap);
    h.feed("\x1b[?7lX");
    try h.expectLine(0, "abcX");
    try h.expectLine(1, "");
    try h.expectCursor(0, 3);
    try std.testing.expect(!h.screen.pending_wrap);
    // DECAWM back on: a pending wrap set from here on wraps again.
    h.feed("\x1b[?7hYZ");
    try h.expectLine(0, "abcY");
    try h.expectLine(1, "Z");
    try std.testing.expect(h.screen.line(1).continues_above);
}

test "xterm: with DECAWM reset a wide char that does not fit at the last column is dropped" {
    var h = try Harness.init(std.testing.allocator, 4, 2);
    defer h.deinit();
    h.feed("\x1b[?7labc\xe4\xb8\xad");
    try h.expectLine(0, "abc");
    try h.expectLine(1, "");
    try h.expectCursor(0, 3);
    try std.testing.expect(!h.screen.pending_wrap);
    // The column it would have overwritten stays, and the next narrow print lands there.
    h.feed("d");
    try h.expectLine(0, "abcd");
    // DECAWM on: the same wide char wraps to the next line instead.
    h.feed("\x1b[?7h\x1b[1;4H\xe4\xb8\xad");
    try h.expectLine(0, "abcd");
    try h.expectCursor(1, 2);
}

test "xterm: DL at the top row, LF and SU at a full-height region all feed scrollback" {
    var h = try Harness.init(std.testing.allocator, 4, 3);
    defer h.deinit();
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
    var h = try Harness.init(std.testing.allocator, 8, 1);
    defer h.deinit();
    h.feed("a\x1b[8mbc\x1b[28md");
    h.select(0, 0, 0, 4);
    try h.expectSelection("abcd");
}

test "visibleLine: scrollback rows first while scrolled back, clamped, never on the alt screen" {
    var h = try Harness.init(std.testing.allocator, 4, 2);
    defer h.deinit();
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
    var h = try Harness.init(std.testing.allocator, 4, 2);
    defer h.deinit();
    h.feed("a\r\nb\r\nc\r\nd\x1b[?1049hz");
    h.screen.view_offset = 2;
    const text = try h.screen.extractScreen(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "z"));
    try std.testing.expect(std.mem.indexOfScalar(u8, text, 'a') == null);
}

test "DECRC distinguishes a pending wrap from positioning on the last column" {
    var h = try Harness.init(std.testing.allocator, 4, 3);
    defer h.deinit();
    h.arm();
    h.feed("abcd\x1b7\x1b[H\x1b8!");
    try h.expectLine(0, "abcd");
    try h.expectLine(1, "!");
    h.feed("\x1b[1;4H\x1b7\x1b[H\x1b8X");
    try h.expectLine(0, "abcX");
}

test "DECRC restoring origin mode respects changed scrolling margins" {
    var h = try Harness.init(std.testing.allocator, 8, 6);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[?6h\x1b[6;2H\x1b7\x1b[?6l\x1b[2;4r\x1b8");
    try h.expectCursor(3, 1);
    h.feed("\x1b[H\x1b7\x1b[4;6r\x1b8");
    try h.expectCursor(3, 0);
}

test "RIS retires saved cursor, charset and link state" {
    var h = try Harness.init(std.testing.allocator, 8, 4);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[3;4H\x1b(0\x1b]8;;https://example.org\x1b\\\x1b7\x1bc\x1b8q");
    try h.expectLine(0, "q");
    try std.testing.expectEqual(@as(u8, 0), h.screen.current_link_id);
}

test "DECSC and 1048 on the alternate buffer leave the 1049 return position intact" {
    for ([_][]const u8{ "\x1b7", "\x1b[?1048h", "\x1b[s" }) |save| {
        var h = try Harness.init(std.testing.allocator, 8, 4);
        defer h.deinit();
        h.arm();
        h.feed("main\x1b[?1049h\x1b[3;2H");
        h.feed(save);
        h.feed("\x1b[H\x1b8");
        try h.expectCursor(2, 1);
        h.feed("\x1b[?1049l!");
        try h.expectLine(0, "main!");
    }
}

test "saved cursors resize with their own buffers and RIS clears both" {
    var h = try Harness.init(std.testing.allocator, 4, 4);
    defer h.deinit();
    h.arm();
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
            var h = try Harness.init(std.testing.allocator, 8, 1);
            defer h.deinit();
            h.arm();
            if (whole) {
                h.feed("a");
                h.feed(bytes);
                h.feed("b");
            } else {
                h.feed("a");
                for (bytes) |b| h.feed(&.{b});
                h.feed("b");
            }
            try std.testing.expectEqual(@as(u32, 0xFFFD), h.screen.cellAt(0, 1).rune);
            try std.testing.expectEqual(@as(u32, 'b'), h.screen.cellAt(0, 2).rune);
        }
    }
}

test "OSC 8: a repeated link keeps its id, so older links keep their target" {
    var h = try Harness.init(std.testing.allocator, 40, 4);
    defer h.deinit();
    h.arm();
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
    var h = try Harness.init(std.testing.allocator, 40, 2);
    defer h.deinit();
    h.arm();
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
    var h = try Harness.init(std.testing.allocator, 10, 2);
    defer h.deinit();
    h.arm();
    h.feed("\x1b]8;;https://cjk\x07\xe4\xb8\xad\xe6\x96\x87\x1b]8;;\x07.");
    for (0..4) |col| try std.testing.expectEqualStrings("https://cjk", h.screen.linkUri(h.screen.cellAt(0, @intCast(col)).linkId()).?);
    try std.testing.expectEqual(0, h.screen.cellAt(0, 4).linkId());
}

test "OSC 8: an oversized target links nothing" {
    var h = try Harness.init(std.testing.allocator, 40, 2);
    defer h.deinit();
    h.arm();
    const uri = "https://e/" ++ @import("../util/repeat.zig").repeat("x", 9000);
    h.feed("\x1b]8;;https://ok\x07a\x1b]8;;" ++ uri ++ "\x07b");
    try std.testing.expect(h.screen.cellAt(0, 0).linkId() != 0);
    try std.testing.expectEqual(0, h.screen.cellAt(0, 1).linkId());
    try std.testing.expectEqual(@as(usize, 1), h.screen.links.count());
}

test "a reset ends a synchronized update, insert mode and newline mode" {
    for ([_][]const u8{ "\x1bc", "\x1b[!p" }) |reset| {
        var h = try Harness.init(std.testing.allocator, 8, 2);
        defer h.deinit();
        h.arm();
        h.feed("\x1b[?2026h\x1b[4h\x1b[20h");
        try std.testing.expect(h.screen.sync_output and h.screen.insert_mode and h.screen.line_feed_mode);
        h.feed(reset);
        try std.testing.expect(!h.screen.sync_output);
        try std.testing.expect(!h.screen.insert_mode);
        try std.testing.expect(!h.screen.line_feed_mode);
        try std.testing.expect(h.screen.dirty);
    }
}
