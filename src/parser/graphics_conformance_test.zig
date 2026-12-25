//! Kitty graphics protocol conformance tests, ported from
//! kitty/kitty_tests/parser.py::test_graphics_command and a slice
//! of kitty_tests/graphics.py: the commands that reach the window. How
//! a command is parsed is tested beside src/parser/kitty_image.zig.

const std = @import("std");
const Harness = @import("test_harness.zig").Harness;
const Screen = @import("../grid/screen.zig").Screen;
const DelEv = Screen.ImageDeleteEvent;

test "graphics: a delete request reaches the sink with its ids and coordinates" {
    const Capture = struct {
        var got: ?DelEv = null;
        fn sink(_: ?*anyopaque, ev: DelEv) void {
            got = ev;
        }
    };
    const h = try Harness.open(20, 5);
    defer h.close();
    h.screen.sink.on_image_delete_full = Capture.sink;
    // What, image, placement, x, y. The protocol's coordinates are 1-based,
    // everything inside is 0-based; `d=c` means "wherever the cursor is".
    for ([_]struct { []const u8, [5]u32 }{
        .{ "\x1b_Ga=d,d=p,x=4,y=2\x1b\\", .{ 'p', 0, 0, 3, 1 } },
        .{ "\x1b[3;8H\x1b_Ga=d,d=c\x1b\\", .{ 'c', 0, 0, 7, 2 } },
        .{ "\x1b_Ga=d,d=p,i=7,p=11\x1b\\", .{ 'p', 7, 11, 0, 0 } },
        .{ "\x1bc", .{ 'A', 0, 0, 0, 0 } }, // RIS: every image
    }) |case| {
        Capture.got = null;
        h.feed(case[0]);
        const got = Capture.got.?;
        try std.testing.expectEqual(case[1], [_]u32{ got.what, got.image_id, got.placement_id, got.x, got.y });
    }
}

/// One placement to judge selectors against: image 5 / placement 9 /
/// number 3 / z 2, occupying cells (10,4)..(13,6).
fn selectsSample(ev: DelEv) bool {
    return ev.selects(5, 9, 3, 2, 10, 4, 4, 3);
}

test "graphics: which placements a delete selects" {
    for ([_]struct { DelEv, bool }{
        .{ .{ .what = 'i', .image_id = 5 }, true },
        .{ .{ .what = 'i', .image_id = 6 }, false },
        // With a placement id, only that placement.
        .{ .{ .what = 'i', .image_id = 5, .placement_id = 9 }, true },
        .{ .{ .what = 'i', .image_id = 5, .placement_id = 8 }, false },
        // By image NUMBER, which is not the id.
        .{ .{ .what = 'n', .image_number = 3 }, true },
        .{ .{ .what = 'n', .image_number = 5 }, false },
        // Inclusive id range.
        .{ .{ .what = 'r', .id_lo = 4, .id_hi = 6 }, true },
        .{ .{ .what = 'r', .id_lo = 5, .id_hi = 5 }, true },
        .{ .{ .what = 'r', .id_lo = 6, .id_hi = 9 }, false },
        // A cell inside the placement, and two outside it.
        .{ .{ .what = 'p', .x = 11, .y = 5 }, true },
        .{ .{ .what = 'p', .x = 14, .y = 5 }, false },
        .{ .{ .what = 'p', .x = 11, .y = 7 }, false },
        // Same cell, plus a z-index that has to match.
        .{ .{ .what = 'q', .x = 11, .y = 5, .z = 2 }, true },
        .{ .{ .what = 'q', .x = 11, .y = 5, .z = 3 }, false },
        // Whole column, whole row, z-index alone.
        .{ .{ .what = 'x', .x = 12 }, true },
        .{ .{ .what = 'x', .x = 20 }, false },
        .{ .{ .what = 'y', .y = 6 }, true },
        .{ .{ .what = 'y', .y = 3 }, false },
        .{ .{ .what = 'z', .z = 2 }, true },
        .{ .{ .what = 'z', .z = 0 }, false },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case[0]});
        try std.testing.expectEqual(case[1], selectsSample(case[0]));
        // Upper case only means "free the source data too"; both cases
        // must pick out the same placements, or a `d=I` would leave the
        // image on screen with its pixels gone.
        var upper = case[0];
        upper.what = std.ascii.toUpper(upper.what);
        try std.testing.expectEqual(case[1], selectsSample(upper));
    }
}

test "graphics: sub-cell offsets reach the placement" {
    const Capture = struct {
        var got: ?Screen.ImageEvent = null;
        fn sink(_: ?*anyopaque, ev: Screen.ImageEvent) void {
            got = ev;
        }
    };
    const h = try Harness.open(20, 5);
    defer h.close();
    h.screen.sink.on_image = Capture.sink;
    // 2x2 RGBA, placed with a 3,5 pixel offset inside its cell.
    h.feed("\x1b_Ga=T,f=32,s=2,v=2,i=1,X=3,Y=5;AAAAAAAAAAAAAAAAAAAAAA==\x1b\\");
    try std.testing.expectEqual(3, Capture.got.?.cell_x_offset);
    try std.testing.expectEqual(5, Capture.got.?.cell_y_offset);
}
