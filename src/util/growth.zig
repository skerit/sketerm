//! For tests that guard a cost. How long something takes says little on a
//! busy machine; how much longer it takes on a bigger input does.

const std = @import("std");
const c = @import("../c.zig").c;

/// CPU time of this thread for `work(ctx)`: the least of five runs.
fn cost(ctx: anytype, comptime work: fn (@TypeOf(ctx)) anyerror!void) !u64 {
    var least: u64 = std.math.maxInt(u64);
    for (0..5) |_| {
        const before = threadNs();
        try work(ctx);
        least = @min(least, threadNs() - before);
    }
    return @max(least, 1);
}

fn threadNs() u64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_THREAD_CPUTIME_ID, &ts);
    return @as(u64, @intCast(ts.tv_sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.tv_nsec));
}

/// `work` on `big` may cost at most `times` what it costs on `small`.
pub fn expect(comptime work: anytype, small: anytype, big: @TypeOf(small), times: u64) !void {
    const a = try cost(small, work);
    const b = try cost(big, work);
    if (b <= a * times) return;
    std.debug.print("{d} us on the small input, {d} us on the big one: more than {d} times\n", .{ a / 1000, b / 1000, times });
    return error.GrowsTooFast;
}
