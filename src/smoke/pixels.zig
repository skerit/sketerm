//! Pixels of one colour in the picture of a window.

const std = @import("std");
const RgbaShot = @import("../ipc/appdrive.zig").App.RgbaShot;

/// The part of a picture to look at, its far edges left out.
pub const Area = struct {
    x0: u32 = 0,
    y0: u32 = 0,
    x1: u32 = std.math.maxInt(u32),
    y1: u32 = std.math.maxInt(u32),
};

/// How many there are, and the box around them (edges included).
pub const Hits = struct {
    n: usize = 0,
    x0: u32 = std.math.maxInt(u32),
    y0: u32 = std.math.maxInt(u32),
    x1: u32 = 0,
    y1: u32 = 0,
};

pub fn near(px: []const u8, want: [3]u8, tol: u8) bool {
    return for (px[0..3], want) |have, w| {
        if (@max(have, w) - @min(have, w) > tol) break false;
    } else true;
}

/// The pixels of `shot` in `area` whose channels are each within `tol` of `want`.
pub fn hits(shot: RgbaShot, want: [3]u8, tol: u8, area: Area) Hits {
    var h: Hits = .{};
    var y = area.y0;
    while (y < @min(area.y1, shot.h)) : (y += 1) {
        var x = area.x0;
        while (x < @min(area.x1, shot.w)) : (x += 1) {
            if (!near(shot.px[(@as(usize, y) * shot.w + x) * 4 ..], want, tol)) continue;
            h.n += 1;
            h.x0 = @min(h.x0, x);
            h.y0 = @min(h.y0, y);
            h.x1 = @max(h.x1, x);
            h.y1 = @max(h.y1, y);
        }
    }
    return h;
}
