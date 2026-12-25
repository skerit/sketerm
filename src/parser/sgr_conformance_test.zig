//! SGR conformance: the `4:N` underline styles and the DECRQSS `m`
//! report, both driven through the parser/apply path.
//!
//! The report is `screen_ops.sgrParams`, the inverse of `screen_ops.sgr`.
//! The two share no table, so the proof that they agree is the
//! round trip below: feed a sequence, ask DECRQSS, feed the answer to
//! a fresh screen, and expect the same style entry back.

const std = @import("std");
const Harness = @import("test_harness.zig").Harness;
const screen_ops = @import("../grid/screen_ops.zig");
const style_pool = @import("../grid/style_pool.zig");
const Entry = style_pool.Entry;
const Attrs = style_pool.Attrs;

const DECRQSS_SGR = "\x1bP$qm\x1b\\";

fn currentEntry(h: *const Harness) Entry {
    return h.pool.get(h.screen.cur_style);
}

/// Feed `sgr_seq` and expect these parameters in the answer to DECRQSS.
fn expectReport(sgr_seq: []const u8, expected_params: []const u8) !void {
    const h = try Harness.open(10, 2);
    defer h.close();
    h.feed(sgr_seq);
    h.feed(DECRQSS_SGR);
    const expected = try std.fmt.allocPrint(std.testing.allocator, "\x1bP1$r{s}m\x1b\\", .{expected_params});
    defer std.testing.allocator.free(expected);
    try h.expectReply(expected);
}

fn underlined(style: Attrs.UnderlineStyle) Attrs {
    var attrs: Attrs = .{};
    attrs.setUnderlineStyle(style);
    return attrs;
}

test "what SGR gives the next character" {
    for ([_]struct { []const u8, Entry }{
        .{ "\x1b[1m", .{ .attrs = .{ .bold = true } } },
        .{ "\x1b[0;1;5;37;42m", .{ .fg = .{ .palette = 7 }, .bg = .{ .palette = 2 }, .attrs = .{ .bold = true, .blink = true } } },
        .{ "\x1b[38;5;196m", .{ .fg = .{ .palette = 196 } } },
        .{ "\x1b[38;2;255;128;0;48;2;1;2;3m", .{ .fg = .{ .rgb = .{ .r = 255, .g = 128, .b = 0 } }, .bg = .{ .rgb = .{ .r = 1, .g = 2, .b = 3 } } } },
        // With colons, without and with a place for the colour space.
        .{ "\x1b[38:2:0:255:9;1m", .{ .fg = .{ .rgb = .{ .r = 0, .g = 255, .b = 9 } }, .attrs = .{ .bold = true } } },
        .{ "\x1b[38:2::1:2:3m", .{ .fg = .{ .rgb = .{ .r = 1, .g = 2, .b = 3 } } } },
        // The underline's colour, and 59 without one.
        .{ "\x1b[4;58;2;255;0;128m", .{ .underline_color = .{ .rgb = .{ .r = 255, .g = 0, .b = 128 } }, .attrs = .{ .underline = true } } },
        .{ "\x1b[4;58;2;255;0;128m\x1b[59m", .{ .attrs = .{ .underline = true } } },
        .{ "\x1b[58:2::10:20:30;1m", .{ .underline_color = .{ .rgb = .{ .r = 10, .g = 20, .b = 30 } }, .attrs = .{ .bold = true } } },
        .{ "\x1b[58:5:196m", .{ .underline_color = .{ .palette = 196 } } },
        // 4:3 is one style, 4;3 an underline and italic; the last style wins.
        .{ "\x1b[4;3m", .{ .attrs = .{ .underline = true, .italic = true } } },
        .{ "\x1b[4:2m\x1b[4:3m", .{ .attrs = .{ .curly_underline = true } } },
        .{ "\x1b[4:3m\x1b[4:4m", .{ .attrs = underlined(.dotted) } },
        .{ "\x1b[4:4m\x1b[4:5m", .{ .attrs = underlined(.dashed) } },
        .{ "\x1b[4:5m\x1b[4m", .{ .attrs = .{ .underline = true } } },
        .{ "\x1b[4m\x1b[21m", .{ .attrs = .{ .double_underline = true } } },
        .{ "\x1b[1;31m\x1b[0m", .{} },
        .{ "\x1b[1;31m\x1b[m", .{} },
        .{ "\x1b[1;31m\x1bc", .{} }, // RIS
    }) |case| {
        const h = try Harness.open(10, 2);
        defer h.close();
        h.feed(case[0]);
        h.feed("x");
        try std.testing.expectEqual(case[1], h.pool.get(h.screen.cellAt(0, 0).style_ref));
    }
}

test "DECRQSS m: a reset style reports a bare 0" {
    try expectReport("\x1b[0m", "0");
}

test "SGR trailing omitted parameters keep their reset semantics" {
    try expectReport("\x1b[1;31;m", "0");
    try expectReport("\x1b[31;4:3m\x1b[4:m", "0;31");
}

test "DECRQSS m: every attribute is reported in xterm order" {
    try expectReport("\x1b[1;2;3;4;5;6;7;8;9;53m", "0;1;2;3;4;5;6;7;8;9;53");
}

test "DECRQSS m: underline styles report in the 4:N form, single as 4" {
    try expectReport("\x1b[4m", "0;4");
    try expectReport("\x1b[4:1m", "0;4");
    try expectReport("\x1b[4:2m", "0;4:2");
    try expectReport("\x1b[21m", "0;4:2");
    try expectReport("\x1b[4:3m", "0;4:3");
    try expectReport("\x1b[4:4m", "0;4:4");
    try expectReport("\x1b[4:5m", "0;4:5");
    try expectReport("\x1b[4:9m", "0;4");
}

test "DECRQSS m: colours use the short palette forms, 38/48/58 otherwise" {
    try expectReport("\x1b[31m", "0;31");
    try expectReport("\x1b[91m", "0;91");
    try expectReport("\x1b[38;5;7m", "0;37");
    try expectReport("\x1b[38;5;15m", "0;97");
    try expectReport("\x1b[38;5;200m", "0;38;5;200");
    try expectReport("\x1b[38;2;1;2;3m", "0;38;2;1;2;3");
    try expectReport("\x1b[38:2::1:2:3m", "0;38;2;1;2;3");
    try expectReport("\x1b[42m", "0;42");
    try expectReport("\x1b[102m", "0;102");
    try expectReport("\x1b[48;5;16m", "0;48;5;16");
    try expectReport("\x1b[48;2;4;5;6m", "0;48;2;4;5;6");
    // SGR 58 has no short palette form, so 0-15 stay `58;5;n`.
    try expectReport("\x1b[58;5;1m", "0;58;5;1");
    try expectReport("\x1b[58;5;9m", "0;58;5;9");
    try expectReport("\x1b[58;2;7;8;9m", "0;58;2;7;8;9");
    try expectReport("\x1b[31;42;58;5;9m", "0;31;42;58;5;9");
}

test "DECRQSS m: the reply is the longest in the worst case and fits its buffer" {
    const h = try Harness.open(10, 2);
    defer h.close();
    // Every attribute, then every colour as truecolor (three SGRs so
    // no single one exceeds the parser's 16 parameters).
    h.feed("\x1b[1;2;3;4:3;5;6;7;8;8:7;9;53m\x1b[38;2;255;255;255;48;2;255;255;255m\x1b[58;2;255;255;255m");
    const worst = "0;1;2;3;4:3;5;6;7;8;8:7;9;53;38;2;255;255;255;48;2;255;255;255;58;2;255;255;255";
    var buf: [screen_ops.sgr_params_max_len]u8 = undefined;
    const params = try screen_ops.sgrParams(currentEntry(h), h.screen.overstrike, &buf);
    try std.testing.expectEqualStrings(worst, params);
    try std.testing.expectEqual(screen_ops.sgr_params_max_len, params.len);
    // And the DECRQSS path itself does not truncate it.
    h.feed(DECRQSS_SGR);
    try h.expectReply("\x1bP1$r" ++ worst ++ "m\x1b\\");
}

test "SGR 8:7 is overstrike alone; 8;7 stays conceal + reverse" {
    const h = try Harness.open(10, 2);
    defer h.close();
    for ([_]struct { []const u8, bool, Attrs }{
        .{ "\x1b[8:7m", true, .{} },
        .{ "\x1b[0;8;7m", false, .{ .invisible = true, .reverse = true } },
        // Another `8:N` is ignored whole, its sub-parameters included.
        .{ "\x1b[0;8:3:7;1m", false, .{ .bold = true } },
    }) |step| {
        h.feed(step[0]);
        try std.testing.expectEqual(step[1], h.screen.overstrike);
        try std.testing.expectEqual(step[2], currentEntry(h).attrs);
    }
}

test "SGR 28 clears conceal and overstrike, SGR 0 and a bare CSI m overstrike" {
    // The last one: other SGRs leave it alone.
    for ([_][]const u8{ "\x1b[28m", "\x1b[0m", "\x1b[m", "\x1b[31;22;27m" }, [_]bool{ false, false, false, true }) |bytes, stays| {
        const h = try Harness.open(10, 2);
        defer h.close();
        h.feed("\x1b[8;8:7;1m");
        try std.testing.expect(h.screen.overstrike and currentEntry(h).attrs.invisible);
        h.feed(bytes);
        try std.testing.expectEqual(stays, h.screen.overstrike);
        try std.testing.expectEqual(stays, currentEntry(h).attrs.invisible);
    }
}

test "DECRQSS m reports overstrike as 8:7 and round-trips it" {
    try expectReport("\x1b[8:7m", "0;8:7");
    try expectReport("\x1b[?20h", "0;8:7");
    try expectReport("\x1b[8;8:7;31m", "0;8;8:7;31");
    try expectRoundTrip("\x1b[8:7;1;31m");
}

/// Feed `seq` to one screen, replay its DECRQSS answer as a CSI m
/// into another, and expect both to hold the same style entry and to
/// give the same answer again (the report is a fixed point).
fn expectRoundTrip(seq: []const u8) !void {
    const a = try Harness.open(10, 2);
    defer a.close();
    a.feed(seq);
    a.feed(DECRQSS_SGR);
    const reply = a.wtc.items;
    const prefix = "\x1bP1$r";
    const suffix = "\x1b\\";
    try std.testing.expect(std.mem.startsWith(u8, reply, prefix));
    try std.testing.expect(std.mem.endsWith(u8, reply, "m" ++ suffix));

    const b = try Harness.open(10, 2);
    defer b.close();
    b.feed("\x1b[");
    b.feed(reply[prefix.len .. reply.len - suffix.len]);
    b.feed(DECRQSS_SGR);
    try std.testing.expect(Entry.equal(currentEntry(a), currentEntry(b)));
    try b.expectReply(reply);
}

test "DECRQSS m round-trips every attribute through sgr" {
    try expectRoundTrip("\x1b[0m");
    try expectRoundTrip("\x1b[1;2;3;5;6;7;8;9;53m");
    // Each attribute alone, so a bit that the report drops or the
    // parser misreads cannot hide behind the others.
    inline for (.{ "1", "2", "3", "4", "4:2", "4:3", "4:4", "4:5", "5", "6", "7", "8", "9", "21", "53" }) |p| {
        try expectRoundTrip("\x1b[" ++ p ++ "m");
    }
}

test "DECRQSS m round-trips every colour form through sgr" {
    inline for (.{
        "31",                        "37",               "91",            "97",
        "38;5;0",                    "38;5;15",          "38;5;16",       "38;5;255",
        "38;2;0;0;0",                "38;2;255;255;255", "38;2;12;34;56", "42",
        "47",                        "102",              "107",           "48;5;3",
        "48;5;231",                  "48;2;9;8;7",       "58;5;1",        "58;5;9",
        "58;5;200",                  "58;2;1;2;3",       "31;42;58;5;4",  "38;5;100;48;5;200",
        "1;7;38;2;1;2;3;48;2;4;5;6",
    }) |p| {
        try expectRoundTrip("\x1b[" ++ p ++ "m");
    }
}

test "SGR 24 and 4:0 clear every underline style" {
    for ([_][]const u8{ "\x1b[4m", "\x1b[4:2m", "\x1b[4:3m", "\x1b[4:4m", "\x1b[4:5m", "\x1b[21m" }) |set| {
        for ([_][]const u8{ "\x1b[24m", "\x1b[4:0m" }) |clear| {
            const h = try Harness.open(10, 2);
            defer h.close();
            h.feed(set);
            h.feed(clear);
            try std.testing.expectEqual(Attrs{}, currentEntry(h).attrs);
        }
    }
}
