//! The PNG filters of `pixcodec.zig` and the pass that scores them. They run
//! over every damaged byte of every window picture, so a dev build, whose
//! compiler does not optimize, links them from an object that LLVM made
//! (`pixfilter_object.zig`, `addZstd` in build.zig): unoptimized they were half
//! of the processor time of smoke-e2e.

/// BGRA — the predictor's left neighbour is one pixel (4 bytes) back.
pub const bpp = 4;

/// Spatial predictor applied before the coder (PNG filter types, bpp=4,
/// per row). Append-only.
pub const Filter = enum(u8) {
    none = 0,
    /// delta from the pixel to the left.
    sub = 1,
    /// delta from the pixel above.
    up = 2,
    /// PNG Paeth predictor of (left, above, up-left).
    paeth = 3,
    _,
};

// ─── PNG predictors ─────────────────────────────────────────────

pub inline fn paethPredictor(a: u8, b: u8, c: u8) u8 {
    const ia: i32 = a;
    const ib: i32 = b;
    const ic: i32 = c;
    const p = ia + ib - ic;
    const pa = @abs(p - ia);
    const pb = @abs(p - ib);
    const pc = @abs(p - ic);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

/// Predicted value for byte `x` of row `cur`, given `up`, the row above
/// (ignored without `has_up`); missing neighbours read as 0, per PNG.
/// Row-wise with the filter comptime because the filters run over every
/// damaged byte on the daemon's poll loop: a per-byte `i % stride` and
/// filter switch cost a third of each encode.
inline fn predictAt(comptime filter: Filter, comptime has_up: bool, cur: []const u8, up: []const u8, x: usize) u8 {
    return switch (filter) {
        .sub => if (x >= bpp) cur[x - bpp] else 0,
        .up => if (has_up) up[x] else 0,
        .paeth => paethPredictor(
            if (x >= bpp) cur[x - bpp] else 0,
            if (has_up) up[x] else 0,
            if (has_up and x >= bpp) up[x - bpp] else 0,
        ),
        else => 0,
    };
}

pub fn effStride(buf_len: usize, row_stride: usize) usize {
    return if (row_stride == 0) buf_len else row_stride;
}

fn Row(comptime Bytes: type) type {
    return struct { cur: Bytes, up: []const u8 };
}

/// The row starting at `start` (the last may be short) and the row above it.
fn rowAt(buf: anytype, stride: usize, start: usize) Row(@TypeOf(buf)) {
    const cur = buf[start..@min(start + stride, buf.len)];
    return .{ .cur = cur, .up = if (start >= stride) buf[start - stride ..][0..cur.len] else &.{} };
}

/// Forward filter, IN PLACE. Bottom row first, each right-to-left, so
/// every predictor reads ORIGINAL neighbours (not yet rewritten).
pub fn applyFilter(filter: Filter, buf: []u8, row_stride: usize) void {
    if (buf.len == 0) return;
    switch (filter) {
        inline .sub, .up, .paeth => |f| {
            const stride = effStride(buf.len, row_stride);
            var start = (buf.len - 1) / stride * stride;
            while (true) : (start -= stride) {
                const row = rowAt(buf, stride, start);
                if (start == 0) return filterRow(f, false, row.cur, row.up);
                filterRow(f, true, row.cur, row.up);
            }
        },
        else => {},
    }
}

fn filterRow(comptime filter: Filter, comptime has_up: bool, cur: []u8, up: []const u8) void {
    var x = cur.len;
    while (x > 0) {
        x -= 1;
        cur[x] -%= predictAt(filter, has_up, cur, up, x);
    }
}

/// Inverse filter, IN PLACE. Top row first, each left-to-right, so every
/// predictor reads already-RECONSTRUCTED neighbours.
pub fn unapplyFilter(filter: Filter, buf: []u8, row_stride: usize) error{UnknownFilter}!void {
    switch (filter) {
        .none => return,
        inline .sub, .up, .paeth => |f| {
            if (buf.len == 0) return;
            const stride = effStride(buf.len, row_stride);
            var start: usize = 0;
            while (start < buf.len) : (start += stride) {
                const row = rowAt(buf, stride, start);
                if (start == 0) unfilterRow(f, false, row.cur, row.up) else unfilterRow(f, true, row.cur, row.up);
            }
        },
        else => return error.UnknownFilter,
    }
}

fn unfilterRow(comptime filter: Filter, comptime has_up: bool, cur: []u8, up: []const u8) void {
    for (0..cur.len) |x| cur[x] +%= predictAt(filter, has_up, cur, up, x);
}

/// The filters `pickFilter` scores, in tie-break order (the first wins).
pub const candidates = [_]Filter{ .none, .sub, .up, .paeth };

/// PNG minimum-sum-of-absolute-differences score of one filtered byte:
/// min(v, 256-v), since small deltas are cheap to entropy-code.
inline fn msad(residual: u8) u64 {
    const r: u16 = residual;
    return @min(r, 256 - r);
}

/// Every candidate's MSAD score in ONE pass over `buf`, read-only.
pub fn filterCosts(buf: []const u8, stride: usize) [candidates.len]u64 {
    var sums: [candidates.len]u64 = @splat(0);
    var start: usize = 0;
    while (start < buf.len) : (start += stride) {
        const row = rowAt(buf, stride, start);
        if (start == 0) rowCosts(false, row.cur, row.up, &sums) else rowCosts(true, row.cur, row.up, &sums);
    }
    return sums;
}

fn rowCosts(comptime has_up: bool, cur: []const u8, up: []const u8, sums: *[candidates.len]u64) void {
    var s = sums.*;
    for (cur, 0..) |v, x| {
        inline for (candidates, 0..) |f, k| s[k] += msad(v -% predictAt(f, has_up, cur, up, x));
    }
    sums.* = s;
}
