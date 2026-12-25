//! Image pipeline integration tests — feed real kitty/iterm/sixel
//! escapes through Parser → Screen and confirm the on_image sink
//! fires with usable RGBA. No GL involvement; this proves the
//! "receive + decode" half of the path independently of rendering.

const std = @import("std");
const Harness = @import("../parser/test_harness.zig").Harness;

// Pixels and files as the protocols carry them, in base64.
const red_rgba = "/wAA/w==";
const red_green_rgb = "/wAAAP8A";
/// 2x2 RGBA: (0,0)=red (1,0)=green (0,1)=blue (1,1)=white.
const quad_rgba = "/wAA/wD/AP8AAP///////w==";
/// 1x1 truecolour PNG, red.
const red_png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVQI12P4z8AAAAADAAFa0hj4AAAAAElFTkSuQmCC";
/// 4x2 truecolour PNG — a 2:1 aspect, so a sizing request that keeps
/// the aspect is visible in the resulting cell counts.
const png_4x2 = "iVBORw0KGgoAAAANSUhEUgAAAAQAAAACCAIAAADwyuo0AAAAGElEQVR4nGNgsKnY8kEnY8kDmYgpDMgcAIlCCvFSXmBnAAAAAElFTkSuQmCC";

/// Both of its rows.
const png_4x2_row = "\x00\x3c\x78\xff\xb4\xf0\x2c\xff\x68\xa4\xe0\xff\x1c\x58\x94\xff";

/// The image that reached the sink since the last call: its id, pixel
/// size, the cells it is scaled to (0 is its own size) and its RGBA.
fn expectImage(h: *Harness, id: u32, size: [2]u32, cells: [2]u32, rgba: []const u8) !void {
    try std.testing.expect(h.image.fired);
    h.image.fired = false;
    const got = h.image;
    try std.testing.expectEqual([5]u32{ id, size[0], size[1], cells[0], cells[1] }, .{ got.image_id, got.width, got.height, got.cells_wide, got.cells_high });
    try std.testing.expectEqualSlices(u8, rgba, got.rgba.?);
}

test "kitty: a transmit-and-place reaches the sink decoded, with its cell scale" {
    for ([_]struct { []const u8, u32, [2]u32, [2]u32, []const u8 }{
        .{ "\x1b_Gi=42,a=T,f=32,s=1,v=1;" ++ red_rgba ++ "\x1b\\", 42, .{ 1, 1 }, .{ 0, 0 }, "\xff\x00\x00\xff" },
        .{ "\x1b_Gi=88,a=T,f=32,s=1,v=1,c=8,r=4;" ++ red_rgba ++ "\x1b\\", 88, .{ 1, 1 }, .{ 8, 4 }, "\xff\x00\x00\xff" },
        .{ "\x1b_Gi=7,a=T,f=24,s=2,v=1;" ++ red_green_rgb ++ "\x1b\\", 7, .{ 2, 1 }, .{ 0, 0 }, "\xff\x00\x00\xff\x00\xff\x00\xff" },
        .{ "\x1b_Gi=99,a=T,f=100,m=0;" ++ red_png ++ "\x1b\\", 99, .{ 1, 1 }, .{ 0, 0 }, "\xff\x00\x00\xff" },
    }) |case| {
        const bytes, const id, const size, const cells, const rgba = case;
        const h = try Harness.open(80, 24);
        defer h.close();
        h.feed(bytes);
        try expectImage(h, id, size, cells, rgba);
    }
}

test "kitty: an image in pieces is shown after the last one, which may omit i=" {
    const h = try Harness.open(80, 24);
    defer h.close();
    h.feed("\x1b_Gi=11,a=T,f=100,m=1;" ++ red_png[0..40] ++ "\x1b\\");
    try std.testing.expect(!h.image.fired);
    h.feed("\x1b_Gi=11,m=0;" ++ red_png[40..] ++ "\x1b\\");
    try expectImage(h, 11, .{ 1, 1 }, .{ 0, 0 }, "\xff\x00\x00\xff");

    // EmberGlyph: a=t (transmit only) on the first chunk, then a bare
    // `m=`, then a=p to place. The kitty spec allows this; we route to
    // the active in-progress transmit by id.
    h.feed("\x1b_Gi=77,a=t,f=32,s=2,v=2,m=1;" ++ quad_rgba[0..12] ++ "\x1b\\");
    h.feed("\x1b_Gm=0;" ++ quad_rgba[12..] ++ "\x1b\\");
    try std.testing.expect(!h.image.fired);
    h.feed("\x1b_Ga=p,i=77,p=1,c=2,r=2,C=1\x1b\\");
    try expectImage(h, 77, .{ 2, 2 }, .{ 2, 2 }, "\xff\x00\x00\xff\x00\xff\x00\xff\x00\x00\xff\xff\xff\xff\xff\xff");
}

test "kitty a=t then a=p places previously-transmitted image" {
    const h = try Harness.open(80, 24);
    defer h.close();
    h.feed("\x1b_Gi=5,a=t,f=32,s=1,v=1;" ++ red_rgba ++ "\x1b\\");
    try std.testing.expect(!h.image.fired); // a=t alone doesn't fire on_image
    h.feed("\x1b_Gi=5,a=p\x1b\\");
    try expectImage(h, 5, .{ 1, 1 }, .{ 0, 0 }, "\xff\x00\x00\xff");

    // Appending the second frame turns the stored image into active
    // playback and must notify the render host before its first tick.
    h.feed("\x1b_Gi=5,a=f,f=32,s=1,v=1;" ++ red_rgba ++ "\x1b\\");
    try std.testing.expectEqual(1, h.image.animation_changes);
    h.feed("\x1b_Gi=5,a=a,c=1\x1b\\");
    try std.testing.expectEqual(2, h.image.animation_changes);
}

// EmberGlyph regression: every frame the renderer sends
// `a=d,d=a` (delete all visible placements) then re-places via
// `a=p,i=N`. Per kitty spec, lowercase `d=a` deletes only the
// placements, NOT the source image data. Earlier code dropped the
// source image too, causing the second `a=p` to silently fail —
// "images don't render in real apps". Uppercase does free it.
test "kitty d=a keeps the image for a re-place, d=A drops it" {
    for ([_][]const u8{ "\x1b_Ga=d,d=a,q=2;\x1b\\", "\x1b_Ga=d,d=A,q=2;\x1b\\" }, [_]bool{ true, false }) |delete, kept| {
        const h = try Harness.open(80, 24);
        defer h.close();
        h.feed("\x1b_Gi=42,a=t,f=32,s=1,v=1;" ++ red_rgba ++ "\x1b\\\x1b_Gi=42,a=p\x1b\\");
        try expectImage(h, 42, .{ 1, 1 }, .{ 0, 0 }, "\xff\x00\x00\xff");
        h.feed(delete);
        try std.testing.expectEqual(kept, h.screen.kitty_images.get(42) != null);
        h.feed("\x1b_Gi=42,a=p\x1b\\");
        try std.testing.expectEqual(kept, h.image.fired);
    }
}

// DCS P2 = 0 (and its omitted-parameter default) means "pixels the
// data never paints take the current background colour"; P2 = 1 means
// leave them alone. Inverting these is the classic sixel bug, so both
// directions are pinned here with an explicit SGR background. The image
// is 2x12 (P1 = 0 doubles the height): a red column, and one that is
// never painted.
test "sixel P2 decides what an unpainted pixel shows" {
    const red_column = "q#1;2;100;0;0#1~?\x1b\\";
    for ([_]struct { []const u8, []const u8 }{
        .{ "\x1b[48;2;0;0;255m\x1bP0;0;0" ++ red_column, "\x00\x00\xff\xff" },
        .{ "\x1b[48;2;0;0;255m\x1bP0;1;0" ++ red_column, "\x00\x00\x00\x00" },
        .{ "\x1b[48;5;46m\x1bP0;2;0" ++ red_column, "\x00\xff\x00\xff" }, // 2 is 0; the colour out of the palette
        // No SGR background: the "current background" is whatever the pane
        // paints, which alpha 0 reproduces exactly.
        .{ "\x1bP0;0;0" ++ red_column, "\x00\x00\x00\x00" },
    }) |case| {
        const h = try Harness.open(80, 24);
        defer h.close();
        h.feed(case[0]);
        try std.testing.expectEqual([2]u32{ 2, 12 }, .{ h.image.width, h.image.height });
        try std.testing.expectEqualStrings("\xff\x00\x00\xff", h.image.rgba.?[0..4]);
        try std.testing.expectEqualStrings(case[1], h.image.rgba.?[4..8]);
    }
}

test "sixel P1 is an aspect ratio a raster attribute overrides, P3 nothing" {
    const h = try Harness.open(80, 24);
    defer h.close();
    for ([_]struct { []const u8, [2]u32 }{
        // P1 = 2 -> 5:1, no raster attribute: 6 sixel rows -> 30 pixels.
        .{ "\x1bP2;1;0q#1;2;100;0;0#1~\x1b\\", .{ 1, 30 } },
        // Same P1, but the body states 1:1 — the raster attribute wins.
        .{ "\x1bP2;1;0q\"1;1;1;6#1;2;100;0;0#1~\x1b\\", .{ 1, 6 } },
        .{ "\x1bP7;1;0q\"1;1;2;6#1;2;100;0;0#1~?\x1b\\", .{ 2, 6 } },
        .{ "\x1bP7;1;9999q\"1;1;2;6#1;2;100;0;0#1~?\x1b\\", .{ 2, 6 } },
        .{ "\x1bPq\"1;1;2;2#0;2;100;100;100!2~-!2~\x1b\\", .{ 2, 2 } },
    }) |case| {
        h.feed(case[0]);
        try std.testing.expectEqual(case[1], .{ h.image.width, h.image.height });
    }
}

test "iterm2: which files are shown, and in how many cells" {
    // `png_4x2` in a window of 640x384 pixels, a cell being 8x16.
    inline for (.{
        // A bare number is cells: 4 = 32px wide, so 16px = 1 cell high.
        .{ "inline=1;width=4", .{ 4, 1 } },
        .{ "inline=1;width=64px", .{ 8, 2 } },
        .{ "inline=1;width=50%", .{ 40, 10 } }, // of the window
        // No size, or auto on both axes, is the image's own size.
        .{ "inline=1;name=dC5wbmc=", .{ 0, 0 } },
        .{ "inline=1;width=auto;height=auto", .{ 0, 0 } },
        // A box of 8x8 cells is 64x128px: the image fits as 64x32px, or
        // fills it when its aspect is waived.
        .{ "inline=1;width=8;height=8", .{ 8, 2 } },
        .{ "inline=1;width=8;height=8;preserveAspectRatio=0", .{ 8, 8 } },
        // A file transfer, which is also what no inline= means.
        .{ "inline=0;width=4", null },
        .{ "name=dC5wbmc=;size=81", null },
    }) |case| {
        const attrs, const cells = case;
        const h = try Harness.open(80, 24);
        defer h.close();
        h.screen.cell_pixel_w = 8;
        h.screen.cell_pixel_h = 16;
        h.feed("\x1b]1337;File=" ++ attrs ++ ":" ++ png_4x2 ++ "\x1b\\");
        if (@TypeOf(cells) == @TypeOf(null)) {
            try std.testing.expect(!h.image.fired);
        } else {
            try expectImage(h, 0, .{ 4, 2 }, cells, png_4x2_row ++ png_4x2_row);
        }
    }
}

const kitty_ph = @import("kitty_placeholder.zig");

/// `quad_rgba` as image `id` with a 2x2-cell virtual placement.
inline fn quadImage(comptime id: []const u8) []const u8 {
    return comptime "\x1b_Gi=" ++ id ++ ",a=T,U=1,f=32,s=2,v=2,c=2,r=2;" ++ quad_rgba ++ "\x1b\\";
}

const placeholder = std.fmt.comptimePrint("{u}", .{kitty_ph.PLACEHOLDER});

/// The diacritic that says row or column `n` of an image.
inline fn nth(comptime n: usize) []const u8 {
    return comptime std.fmt.comptimePrint("{u}", .{kitty_ph.diacritics[n]});
}

/// A placeholder cell for one tile of the image whose id is the text
/// colour. The next event is what completes the last one printed.
inline fn tile(comptime row: usize, comptime col: usize) []const u8 {
    return comptime placeholder ++ nth(row) ++ nth(col);
}

/// The tiles of a row of the screen as `image@row,col`, `-` for none, up
/// to its last one.
fn expectTiles(h: *Harness, row: u16, expected: []const u8) !void {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    for (0..h.screen.cols) |col| {
        if (h.screen.placeholderTileAt(&h.screen.active[row], @intCast(col))) |t| {
            try out.print(a, "{d}@{d},{d} ", .{ t.image_id, t.img_row, t.img_col });
        } else try out.appendSlice(a, "- ");
    }
    try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, out.items, "- "));
}

/// The placeholder runs in view: `row:col+cells image@row,col`, a line each.
fn expectRuns(h: *Harness, expected: []const u8) !void {
    const a = std.testing.allocator;
    var runs: std.ArrayList(@import("screen.zig").PlaceholderRun) = .empty;
    defer runs.deinit(a);
    try h.screen.collectPlaceholderRuns(a, &runs);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    for (runs.items) |r| {
        try out.print(a, "{d}:{d}+{d} {d}@{d},{d}\n", .{ r.display_row, r.col, r.len, r.image_id, r.img_row, r.img_col });
    }
    try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, out.items, "\n"));
}

// Kitty Unicode placeholder: a U=1 virtual placement registers without
// drawing; U+10EEEE cells then name their image cell, which the renderer
// resolves. Nothing reaches the placement sink.
test "kitty unicode placeholder records the tile its cell shows" {
    const h = try Harness.open(80, 24);
    defer h.close();
    h.feed(quadImage("5"));
    try std.testing.expect(!h.image.fired);
    try std.testing.expect(h.screen.kitty_images.get(5) != null);

    h.feed("\x1b[38;5;5m" ++ tile(0, 0) ++ "\n");
    try std.testing.expect(!h.image.fired);
    try expectTiles(h, 0, "5@0,0");
    try std.testing.expectEqual([2]u32{ 2, 2 }, gridOf(h, 5).?);
    try expectRuns(h, "0:0+1 5@0,0");
}

/// How many cells the image is laid out over, columns first.
fn gridOf(h: *Harness, id: u32) ?[2]u32 {
    const grid = h.screen.placeholderGrid(id, 10, 20) orelse return null;
    return .{ grid.cols, grid.rows };
}

// Column auto-increment: a second placeholder cell to the right with
// only a row diacritic continues to the next image column, so the two
// cells form one run.
test "kitty unicode placeholder auto-increments the column" {
    const h = try Harness.open(80, 24);
    defer h.close();
    h.feed(quadImage("6") ++ "\x1b[38;5;6m" ++ tile(0, 0) ++ placeholder ++ nth(0) ++ "\n");
    try expectTiles(h, 0, "6@0,0 6@0,1");
    try expectRuns(h, "0:0+2 6@0,0");
}

test "pending placeholder and its auto-increment source follow reflow together" {
    const h = try Harness.open(10, 3);
    defer h.close();
    h.feed("abcdef\x1b[38;5;6m" ++ tile(1, 0) ++ placeholder);
    try h.screen.resize(5, 3);
    h.feed(nth(1) ++ "\r");
    try expectTiles(h, 1, "- 6@1,0 6@1,1");
    try std.testing.expectEqualSlices(u32, &.{kitty_ph.diacritics[1]}, h.screen.clusterAt(1, 2));

    // Replacing the left neighbor with text breaks auto-increment.
    h.feed("\x1b[3GX" ++ placeholder ++ "\r");
    try expectTiles(h, 1, "- 6@1,0 - 6@0,0");
}

// The order opencode's TUI uses: the frame's cells (with placeholders)
// are written BEFORE the upload and the U=1 placement. The tile must
// resolve once the image arrives, without the cells being printed again
// (the diff renderer never reprints unchanged cells), and the transmit
// itself must ask for a redraw.
test "placeholder cells printed before their image resolve when it arrives" {
    const h = try Harness.open(20, 4);
    defer h.close();
    h.feed("\x1b[38;2;0;0;9m" ++ tile(0, 0) ++ tile(0, 1) ++ "\x1b[m");
    try expectTiles(h, 0, "9@0,0 9@0,1");
    try std.testing.expectEqual(null, gridOf(h, 9));
    h.screen.dirty = false;
    h.feed("\x1b_Ga=t,f=32,s=2,v=2,i=9,q=2;" ++ quad_rgba ++ "\x1b\\");
    try std.testing.expect(h.screen.dirty);
    h.feed("\x1b_Ga=p,U=1,i=9,p=1,c=2,r=2,q=2\x1b\\");
    try std.testing.expectEqual([2]u32{ 2, 2 }, gridOf(h, 9).?);
    try expectRuns(h, "0:0+2 9@0,0");
}

// Text written over a placeholder cell takes its tile with it. Before
// tiles were resolved per frame, every placeholder cell became a pinned
// placement that nothing ever removed.
test "text over a placeholder cell retires its tile" {
    const h = try Harness.open(20, 4);
    defer h.close();
    h.feed(quadImage("5") ++ "\x1b[38;5;5m" ++ tile(0, 0) ++ tile(0, 1) ++ "\x1b[m\x1b[1;2HX");
    try expectTiles(h, 0, "5@0,0");
    // A placeholder of ANOTHER image printed over a recorded cell shows
    // the new tile, never the old one.
    h.feed("\x1b[1;1H\x1b[38;5;7m" ++ tile(1, 1) ++ "\x1b[m");
    try expectTiles(h, 0, "7@1,1");
}

// The reported bug, end to end: a TUI on the alternate screen scrolls its
// content by redrawing, so the image's placeholder cells move up a row
// and the cells they left are rewritten as blanks. Only the new position
// may show the image; the old rows show nothing.
test "a redrawn alt-screen frame leaves no stale placeholder rows" {
    const h = try Harness.open(10, 6);
    defer h.close();
    // Frame 1: the image's top row only, on the bottom row.
    h.feed(quadImage("5") ++ "\x1b[?1049h\x1b[6;3H\x1b[38;5;5m" ++ tile(0, 0) ++ tile(0, 1) ++ "\x1b[m");
    // Frame 2: scrolled by one row, so the image starts a row higher and
    // shows both rows.
    h.feed("\x1b[5;3H\x1b[38;5;5m" ++ tile(0, 0) ++ tile(0, 1) ++ "\x1b[6;3H" ++ tile(1, 0) ++ tile(1, 1) ++ "\x1b[m");
    try expectRuns(h, "4:2+2 5@0,0\n5:2+2 5@1,0");
    // Frame 3: the image scrolled off the top entirely (blanked rows).
    h.feed("\x1b[5;1H\x1b[2K\x1b[6;1H\x1b[2K");
    try expectRuns(h, "");
}

// Lines that scroll keep their tiles (they are keyed by the line's id),
// including into scrollback on the main screen.
test "placeholder tiles scroll with their line" {
    const h = try Harness.open(10, 3);
    defer h.close();
    h.feed(quadImage("5") ++ "\x1b[3;1H\x1b[38;5;5m" ++ tile(0, 0) ++ "\x1b[m\r\n");
    try expectRuns(h, "1:0+1 5@0,0");
    h.feed("\r\n\r\n");
    try expectRuns(h, "");
    // Scrolled back into view, it shows again.
    h.screen.view_offset = 1;
    try expectRuns(h, "0:0+1 5@0,0");
}

// ICH/DCH move cells sideways; their tiles move with them, and the tile
// of a deleted cell goes.
test "insert and delete characters carry placeholder tiles with their cells" {
    const h = try Harness.open(10, 3);
    defer h.close();
    h.feed(quadImage("5") ++ "\x1b[38;5;5m" ++ tile(0, 0) ++ tile(0, 1) ++ "\x1b[m\x1b[1;1H\x1b[2@");
    try expectTiles(h, 0, "- - 5@0,0 5@0,1");
    h.feed("\x1b[1;3H\x1b[P");
    try expectTiles(h, 0, "- - 5@0,1");
}

// A main-screen resize reflows text; a placeholder cell keeps its tile
// on whatever line and column the reflow moved it to.
test "reflow carries a placeholder tile to its cell's new position" {
    const h = try Harness.open(10, 3);
    defer h.close();
    h.feed(quadImage("5") ++ "abcdefgh\x1b[38;5;5m" ++ tile(1, 1) ++ "\x1b[m");
    try expectRuns(h, "0:8+1 5@1,1");
    try h.screen.resize(5, 3);
    try expectRuns(h, "1:3+1 5@1,1");
}

// Re-entering the alternate screen starts a new alt session: the tiles
// of the previous one are dropped, not left to accumulate.
test "re-entering the alternate screen drops the previous session's tiles" {
    const h = try Harness.open(10, 3);
    defer h.close();
    h.feed(quadImage("5") ++ "\x1b[?1049h\x1b[38;5;5m" ++ tile(0, 0) ++ "\x1b[m\x1b[?1049l");
    try std.testing.expectEqual(1, h.screen.ph_tiles.count());
    h.feed("\x1b[?1049h");
    try std.testing.expectEqual(0, h.screen.ph_tiles.count());
}
