//! Cell — 8-byte fixed-size grid cell.
//!
//! `extern struct` (C ABI), not `packed struct` — `packed` in Zig
//! has bitfield semantics; we want byte-level layout. The comptime
//! assert locks the size.
//!
//! Heavy data (per-cell image refs, OSC 8 link ids, multi-codepoint
//! grapheme clusters) lives in side tables keyed by cell coord, NOT
//! embedded in the Cell struct. See architecture.md D3.

const std = @import("std");

pub const Cell = extern struct {
    /// Unicode codepoint, or ClusterId in `rune_pool` when
    /// `flags.is_cluster` is set. 0 = blank.
    rune: u32 = 0,

    /// Index into `StylePool`. 0 = default style.
    style_ref: u16 = 0,

    /// Bit-packed flags. See `Flags` for layout.
    flags: u8 = 0,

    /// Low byte of the OSC 8 link id; `Flags.link_hi` has the rest. Read
    /// and write both through `linkId` and `setLink`.
    link_lo: u8 = 0,

    /// The OSC 8 link this cell is part of, 0 = none (`grid/links.zig`).
    pub fn linkId(self: Cell) LinkId {
        if (self.flags & FLAG_HAS_LINK == 0) return 0;
        return @as(LinkId, flagsFromU8(self.flags).link_hi) << 8 | self.link_lo;
    }

    pub fn setLink(self: *Cell, id: LinkId) void {
        self.flags = self.flags & ~FLAGS_LINK | linkFlags(id);
        self.link_lo = @truncate(id);
    }
};

pub const LinkId = u11;

comptime {
    std.debug.assert(@sizeOf(Cell) == 8);
    std.debug.assert(@alignOf(Cell) == 4);
}

pub const Flags = packed struct(u8) {
    /// Wide cell, left half. Cell stores the actual rune.
    is_wide_left: bool = false,
    /// Wide cell, right half. Placeholder; real rune is in left neighbour.
    is_wide_cont: bool = false,
    /// has an OSC 8 hyperlink: `Cell.linkId`.
    has_link: bool = false,
    /// covered by an image placement (see image_store).
    has_image: bool = false,
    /// `rune` is a ClusterId, look up grapheme cluster in rune_pool.
    is_cluster: bool = false,
    /// High bits of the link id.
    link_hi: u3 = 0,
};

/// Raw `Cell.flags` masks, derived from `Flags` so the two cannot drift;
/// callers that mask the u8 directly use these, never a bit literal.
pub const FLAG_WIDE_LEFT: u8 = flagsToU8(.{ .is_wide_left = true });
pub const FLAG_WIDE_CONT: u8 = flagsToU8(.{ .is_wide_cont = true });
pub const FLAG_HAS_LINK: u8 = flagsToU8(.{ .has_link = true });
pub const FLAG_HAS_IMAGE: u8 = flagsToU8(.{ .has_image = true });
pub const FLAG_IS_CLUSTER: u8 = flagsToU8(.{ .is_cluster = true });
/// Every bit `Cell.setLink` owns.
pub const FLAGS_LINK: u8 = flagsToU8(.{ .has_link = true, .link_hi = std.math.maxInt(u3) });

/// The flag bits of a cell in link `id`; none for 0.
pub fn linkFlags(id: LinkId) u8 {
    if (id == 0) return 0;
    return flagsToU8(.{ .has_link = true, .link_hi = @intCast(id >> 8) });
}

comptime {
    std.debug.assert(FLAG_WIDE_LEFT == 1 and FLAG_WIDE_CONT == 2 and FLAG_HAS_LINK == 4);
    std.debug.assert(FLAG_HAS_IMAGE == 8 and FLAG_IS_CLUSTER == 16);
}

pub fn flagsFromU8(v: u8) Flags {
    return @bitCast(v);
}

pub fn flagsToU8(f: Flags) u8 {
    return @bitCast(f);
}

test "Cell is 8 bytes" {
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Cell));
}

test "Cell default is blank" {
    const c: Cell = .{};
    try std.testing.expectEqual(@as(u32, 0), c.rune);
    try std.testing.expectEqual(@as(u16, 0), c.style_ref);
    try std.testing.expectEqual(@as(u8, 0), c.flags);
}

test "a link id survives beside the other flags" {
    var cell = Cell{ .rune = 'x', .flags = FLAG_WIDE_LEFT | FLAG_IS_CLUSTER };
    for ([_]LinkId{ 1, 255, 256, std.math.maxInt(LinkId), 0 }) |id| {
        cell.setLink(id);
        try std.testing.expectEqual(id, cell.linkId());
        try std.testing.expectEqual(id != 0, flagsFromU8(cell.flags).has_link);
        try std.testing.expectEqual(FLAG_WIDE_LEFT | FLAG_IS_CLUSTER, cell.flags & ~FLAGS_LINK);
    }
    try std.testing.expectEqual(@as(u8, 0), cell.link_lo);
}

test "Flags pack/unpack" {
    const f = Flags{ .has_link = true, .has_image = true };
    const u = flagsToU8(f);
    const f2 = flagsFromU8(u);
    try std.testing.expectEqual(true, f2.has_link);
    try std.testing.expectEqual(true, f2.has_image);
    try std.testing.expectEqual(false, f2.is_wide_left);
}
