//! `pixfilter.zig` behind C names, for programs the self-hosted compiler makes.

const pixfilter = @import("pixfilter.zig");

export fn sk_pixfilter_apply(filter: u8, buf: [*]u8, len: usize, row_stride: usize) void {
    pixfilter.applyFilter(@enumFromInt(filter), buf[0..len], row_stride);
}

/// @return false for a filter this build does not know.
export fn sk_pixfilter_unapply(filter: u8, buf: [*]u8, len: usize, row_stride: usize) bool {
    pixfilter.unapplyFilter(@enumFromInt(filter), buf[0..len], row_stride) catch return false;
    return true;
}

export fn sk_pixfilter_costs(buf: [*]const u8, len: usize, stride: usize, out: *[pixfilter.candidates.len]u64) void {
    out.* = pixfilter.filterCosts(buf[0..len], stride);
}
