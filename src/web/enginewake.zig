//! What Chromium's own message loop waits for, so that ours can wait for it
//! as well instead of looking every few milliseconds.
//!
//! On Linux the engine's UI pump is a source of GLib's default main context:
//! work from another thread or process shows as a readable descriptor there.
//! Its delayed tasks do not show, their times are the engine's own, so a loop
//! that waits here still has to turn it now and then. Only the list of
//! descriptors is read; the context itself is the engine's to run, inside
//! `cefhost.pump`. macOS has no such list and gets none.
//!
//! MEASURED on CEF 158 (2026-12-24): two descriptors, and 0 to 2 wake-ups in
//! 5 s with a still page. GLib comes with libcef, so the helper links nothing
//! for this.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("cbindings");

/// More would be a loop we do not know, which is then turned by the clock.
pub const MAX = 16;

/// `GPollFD` is `struct pollfd` on every Unix.
const QueryFn = *const fn (ctx: *anyopaque, max_priority: c_int, timeout: *c_int, fds: [*]c.struct_pollfd, n: c_int) callconv(.c) c_int;
const DefaultFn = *const fn () callconv(.c) ?*anyopaque;

extern fn dlsym(handle: ?*anyopaque, symbol: [*:0]const u8) ?*anyopaque;

var looked = false;
var query: ?QueryFn = null;
var context: ?*anyopaque = null;

/// Fill `out` with what the engine waits for.
/// @return how many, 0 when it cannot be told.
pub fn pollFds(out: *[MAX]c.struct_pollfd) usize {
    if (builtin.target.os.tag != .linux) return 0;
    if (!looked) {
        looked = true;
        const default: DefaultFn = @ptrCast(@alignCast(dlsym(null, "g_main_context_default") orelse return 0));
        query = @ptrCast(@alignCast(dlsym(null, "g_main_context_query") orelse return 0));
        context = default();
    }
    const ask = query orelse return 0;
    // Its timeout is of the last turn, and means nothing by now.
    var timeout: c_int = -1;
    const n = ask(context orelse return 0, std.math.maxInt(c_int), &timeout, out, MAX);
    if (n <= 0 or n > MAX) return 0;
    for (out[0..@intCast(n)]) |*p| p.revents = 0;
    return @intCast(n);
}
