//! End-to-end reflow tests via Screen.resize. The reflow.zig
//! module has unit tests for build/trim/rechunk/positionInLogicals;
//! this file exercises the integration: Screen ingests bytes,
//! resize() is called with new cols, the result must preserve
//! soft-wrapped text correctly.

const std = @import("std");
const cell_mod = @import("cell.zig");
const Harness = @import("../parser/test_harness.zig").Harness;
const Screen = @import("screen.zig").Screen;
/// The life of a screen: "4x3" is a size in columns and rows (the first
/// one creates it), anything else is what a program prints. Then all of
/// the screen (see `Harness.expectScreen`), the cursor's row and column,
/// and how many lines are in the scrollback.
const Life = struct { []const []const u8, []const u8, [2]u16, u32 };

fn expectLives(lives: []const Life) !void {
    for (lives) |case| {
        const life, const screen, const cursor, const scrollback = case;
        errdefer for (life) |step| std.debug.print("  \"{f}\"\n", .{std.ascii.hexEscape(step, .lower)});
        const first = sizeOf(life[0]).?;
        const h = try Harness.open(first[0], first[1]);
        defer h.close();
        for (life[1..]) |step| {
            if (sizeOf(step)) |size| try h.screen.resize(size[0], size[1]) else h.feed(step);
        }
        try h.expectScreen(screen);
        try h.expectCursor(cursor[0], cursor[1]);
        try std.testing.expectEqual(scrollback, h.screen.scrollbackCount());
    }
}

fn sizeOf(step: []const u8) ?[2]u16 {
    const x = std.mem.indexOfScalar(u8, step, 'x') orelse return null;
    return .{
        std.fmt.parseInt(u16, step[0..x], 10) catch return null,
        std.fmt.parseInt(u16, step[x + 1 ..], 10) catch return null,
    };
}

test "a new width wraps lines anew, and the cursor stays on its text" {
    try expectLives(&.{
        .{ &.{ "5x4", "hellowor", "10x4" }, "hellowor", .{ 0, 8 }, 0 },
        .{ &.{ "10x4", "hellowor", "5x4" }, "hello\nwor", .{ 1, 3 }, 0 },
        .{ &.{ "5x4", "hellowor", "5x6" }, "hello\nwor", .{ 1, 3 }, 0 },
        .{ &.{ "5x3", "abcde\r\n12345", "7x3" }, "abcde\n12345", .{ 1, 5 }, 0 }, // two lines stay two
        .{ &.{ "10x10", "\x1b[8;8H", "5x5" }, "", .{ 4, 4 }, 3 },
        // What had scrolled off joins again, and comes back into view.
        .{ &.{ "5x2", "abcdefghij\r\n", "10x2" }, "abcdefghij", .{ 1, 0 }, 0 },
        // The alternate screen is not wrapped anew.
        .{ &.{ "5x4", "\x1b[?1049hhellowor", "10x4" }, "hello\nwor", .{ 1, 3 }, 0 },
    });
}

test "a new width keeps wide characters whole" {
    try expectLives(&.{
        .{ &.{ "4x6", "ab界", "6x6" }, "ab界«", .{ 0, 4 }, 0 },
        // One column is left at the end of the row: it wraps, and comes
        // back when there are two.
        .{ &.{ "5x6", "abcd界x", "6x6" }, "abcd界«\nx", .{ 1, 1 }, 0 },
        .{ &.{ "5x6", "abcd界x", "6x6", "5x6" }, "abcd\n界«x", .{ 1, 3 }, 0 },
        .{ &.{ "8x6", "ab界c", "4x6" }, "ab界«\nc", .{ 1, 1 }, 0 },
        .{ &.{ "8x6", "ab界c", "4x6", "3x6" }, "ab\n界«c", .{ 1, 2 }, 0 },
        .{ &.{ "8x6", "ab界c", "4x6", "3x6", "5x6" }, "ab界«c", .{ 0, 4 }, 0 },
        // A single column holds it as a narrow cell.
        .{ &.{ "4x2", "界", "1x2" }, "界", .{ 0, 0 }, 0 },
    });
}

test "after a resize the next print goes where it would have gone" {
    try expectLives(&.{
        // After a full line: on the next one, or behind it if that is
        // where the new width has room.
        .{ &.{ "4x3", "abcd", "4x4", "e" }, "abcd\ne", .{ 1, 1 }, 0 },
        .{ &.{ "4x3", "abcd", "4x4", "e", "5x4", "f" }, "abcde\nf", .{ 1, 1 }, 0 },
        .{ &.{ "4x3", "abcd", "4x4", "e", "5x4", "f", "3x4", "8x4", "g" }, "abcdefg", .{ 0, 7 }, 0 },
        .{ &.{ "4x3", "ab界", "7x3", "!" }, "ab界«!", .{ 0, 5 }, 0 },
        .{ &.{ "4x3", "\x1b[?1049hab界", "7x3", "!" }, "ab界«!", .{ 0, 5 }, 0 },
        // The full line had text wrapped behind it.
        .{ &.{ "4x4", "abcdef\x1b[1;4HD", "2x4", "\rX" }, "ab\nXD\nef", .{ 1, 1 }, 0 },
        .{ &.{ "4x4", "abcdef\x1b[1;3H界", "2x4", "!" }, "ab\n界«\n!f", .{ 2, 1 }, 0 },
        .{ &.{ "4x4", "abcdef\x1b[1;3H界", "2x4", "1x6", "!" }, "a\nb\n界\n!\nf", .{ 3, 0 }, 0 },
        .{ &.{ "4x4", "abcd界\x1b[1;4HD", "5x4", "X" }, "abcDX\n界«", .{ 0, 4 }, 0 },
        // On a blank line below output, which it must not overwrite.
        .{ &.{ "6x5", "hello\r\n\r\n  \r\x1b[3G", "4x5" }, "hell\no\n\n  ", .{ 3, 2 }, 0 },
        .{ &.{ "6x5", "hello\r\n\r\n  \r\x1b[3G", "4x5", "ok\r\n", "10x5", "next" }, "hello\n\n  ok\nnext", .{ 3, 4 }, 0 },
        // Where the main screen was when the alternate one was resized.
        .{ &.{ "4x4", "\x1b[3;1Hab界\x1b[?1049hfoo", "7x2", "\x1b[?1049l!" }, "\nab界«!", .{ 1, 5 }, 1 },
    });
}

test "a saved cursor follows its text through a resize" {
    try expectLives(&.{
        .{ &.{ "8x5", "abcdef\x1b7\r\nnext", "3x5", "\x1b8!" }, "abc\ndef\n!ex\nt", .{ 2, 1 }, 0 },
        // Also into the scrollback and back; without a save, DECRC is home.
        .{ &.{ "8x2", "abcdefghi\x1b[1;5H\x1b7", "4x2" }, "efgh\ni", .{ 0, 0 }, 1 },
        .{ &.{ "8x2", "abcdefghi\x1b[1;5H\x1b7", "4x2", "8x2", "\x1b8X" }, "abcdXfgh\ni", .{ 0, 5 }, 0 },
        .{ &.{ "8x2", "abcdefghi\x1b[1;5H", "4x2", "8x2", "\x1b8X" }, "Xbcdefgh\ni", .{ 0, 1 }, 0 },
        // Below the text it cannot push live text into history.
        .{ &.{ "8x4", "\x1b[4;2H\x1b7\x1b[Habcdef", "3x4", "\x1b8" }, "abc\ndef", .{ 3, 1 }, 0 },
        .{ &.{ "4x6", "\n\n\n\x1b7\n$", "4x4", "\x1b8" }, "\n\n\n$", .{ 2, 0 }, 1 },
    });
}

test "reflow: CJK emoji and combining clusters survive round trips" {
    const text = "a界\u{301}\u{1F642}\u{FE0F}b";
    const h = try Harness.open(8, 10);
    defer h.close();
    h.feed(text);
    for ([_]u16{ 4, 6, 3, 5, 8, 4, 7, 3, 8 }) |width| {
        try h.screen.resize(width, 10);
        try h.expectWidePairsWellFormed();
        const extracted = try h.screen.extractScrollback(std.testing.allocator);
        defer std.testing.allocator.free(extracted);
        try std.testing.expect(std.mem.startsWith(u8, extracted, text));
    }
}

test "reflow: scrollback past 65535 rows keeps cursor and clusters placed" {
    // Regression: reflowMain used to hand `positionInLogicals` a u16 row
    // index. `scrollback` is a u32 config key, so once scrollback + rows
    // exceeds 65535 the index truncated (illegal behaviour under
    // ReleaseFast) and both the cursor and every cluster key were
    // remapped against the wrong logical line.
    const Cell = @import("cell.zig").Cell;
    const h = try Harness.open(5, 4);
    defer h.close();
    const sb_lines: usize = 65_600;
    h.screen.scrollback_capacity = sb_lines;
    try h.screen.reserveScrollbackPushes(sb_lines);
    var pushed: usize = 0;
    while (pushed < sb_lines) : (pushed += 1) {
        const cells = try std.testing.allocator.alloc(Cell, h.screen.cols);
        @memset(cells, .{});
        switch (h.screen.pushScrollbackTakeOld(cells, h.screen.nextLineId(), false)) {
            .retained => {},
            .caller_owned => |old| std.testing.allocator.free(old),
        }
    }
    try std.testing.expectEqual(@as(u32, sb_lines), h.screen.scrollbackCount());

    // "hellowor" wraps to rows 0-1; the combining acute attaches to 'r'.
    h.feed("hellowor\xcc\x81");
    try h.expectCursor(1, 3);
    try std.testing.expectEqual(@as(usize, 1), h.screen.clusterAt(1, 2).len);

    try h.screen.resize(10, 4);

    // The blanks stay their own logical lines, so the rejoined
    // "hellowor" is the last of sb_lines + 1 rows: active row 3.
    try h.expectCursor(3, 8);
    try std.testing.expectEqual(@as(u32, 'r'), h.screen.cellAt(3, 7).rune);
    try std.testing.expectEqual(@as(usize, 1), h.screen.clusterAt(3, 7).len);
}

test "a height shrink gives up blank rows first, then scrolls text away" {
    const shell = "one\r\ntwo\r\nthree\r\n$ ";
    // The reflow path (another width) and the height-only path must agree.
    inline for (.{ .{ "10x12", "10x4", "10x3" }, .{ "12x12", "14x4", "12x3" } }) |to| {
        try expectLives(&.{
            .{ &.{ "10x24", shell, to[0] }, "one\ntwo\nthree\n$ ", .{ 3, 2 }, 0 },
            // Two rows more than fit: exactly those two scroll out.
            .{ &.{ "10x24", shell, to[0], "x\r\nfour\r\nfive", to[1] }, "three\n$ x\nfour\nfive", .{ 3, 4 }, 2 },
            // Text below the cursor: the cursor's row stays in view.
            .{ &.{ "10x6", "a\r\nb\r\nc\r\nd\r\ne\r\nf\x1b[2;2H", to[2] }, "b\nc\nd", .{ 0, 1 }, 1 },
        });
    }
    try expectLives(&.{
        .{ &.{ "4x6", "\n\n\n\n$", "4x4" }, "\n\n\n$", .{ 3, 1 }, 1 },
        .{ &.{ "4x6", "\x1b[?1049h\n\n\n\nx", "4x4" }, "\n\nx", .{ 2, 1 }, 0 },
        // An alt-screen app leaves the shell's text in place.
        .{ &.{ "10x24", "one\r\ntwo\r\n$ \x1b[?1049hvim", "10x12", "\x1b[?1049l" }, "one\ntwo\n$ ", .{ 2, 2 }, 0 },
    });
}

test "a width change keeps the command zones on their output" {
    const h = try Harness.open(12, 8);
    defer h.close();
    h.feed("\x1b]133;A\x07$ one\r\n\x1b]133;C\x07first output line\r\n\x1b]133;D;3\x07");
    h.feed("\x1b]133;A\x07$ two\r\n\x1b]133;C\x07second\r\n");
    try h.screen.resize(30, 8);
    // The zone completed before the resize still covers its one row.
    const zone = h.screen.cmdZone(0).?;
    try std.testing.expectEqual(@as(?i32, 1), h.screen.rowForLineId(zone.start_id));
    try std.testing.expectEqual(@as(?i32, 2), h.screen.rowForLineId(zone.end_id));
    try std.testing.expect(h.screen.lastCommandOutputAvailable());

    // The one open across the resize closes around its output.
    h.feed("third\r\n\x1b]133;D;0\x07");
    const out = (try h.screen.extractLastCommandOutput(std.testing.allocator)) orelse return error.NoZone;
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("second\nthird\n", out);

    // Prompt marks follow too.
    try std.testing.expectEqual(@as(?i32, 0), h.screen.rowForLineId(h.screen.prompt_marks[0]));
    try std.testing.expectEqual(@as(?i32, 2), h.screen.rowForLineId(h.screen.prompt_marks[1]));
}
