//! Raw fd write loops.
//!
//! `write(2)` is allowed to write less than it was given and to fail
//! with EINTR, so "write these bytes" is always a loop. This is the
//! BLOCKING one: it is for fds that block (a regular file, a pipe, a
//! socket left in blocking mode), where a short write means only that
//! the kernel took part of the buffer.
//!
//! The non-blocking sibling lives in `mux/dbusconn.zig`: it waits on
//! POLLOUT against a deadline and belongs to the clients that have a
//! deadline to wait against. Do not use this one on a non-blocking fd
//! -- EAGAIN would read as a hard failure.

const std = @import("std");
const c = @import("cbindings");

/// Write every byte of `bytes` to `fd`, retrying EINTR.
/// @return false on the first real write error, with an unknown number
/// of bytes already written -- the caller's stream is then unusable.
pub fn writeAll(fd: c_int, bytes: []const u8) bool {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = c.write(fd, bytes.ptr + off, bytes.len - off);
        if (n <= 0) {
            if (n < 0 and std.posix.errno(n) == .INTR) continue;
            return false;
        }
        off += @intCast(n);
    }
    return true;
}

/// Pump bytes `in` -> `sock` and `sock` -> `out` until either side ends. What
/// the peer said before it closed still gets out, also when a request to it
/// was on its way: a daemon that stops takes leave of its clients.
pub fn bridge(in: c_int, out: c_int, sock: c_int, delay_us: c_uint) void {
    var fds = [_]c.struct_pollfd{
        .{ .fd = in, .events = c.POLLIN, .revents = 0 },
        .{ .fd = sock, .events = c.POLLIN, .revents = 0 },
    };
    var buf: [32768]u8 = undefined;
    while (true) {
        if (c.poll(&fds, fds.len, -1) < 0) continue;
        if (fds[0].revents & (c.POLLIN | c.POLLHUP) != 0) {
            const n = c.read(in, &buf, buf.len);
            if (n <= 0) return;
            if (delay_us != 0) _ = c.usleep(delay_us);
            if (!writeAll(sock, buf[0..@intCast(n)])) return drain(sock, out, &buf);
        }
        if (fds[1].revents & c.POLLERR != 0) return drain(sock, out, &buf);
        if (fds[1].revents & (c.POLLIN | c.POLLHUP) != 0) {
            const n = c.read(sock, &buf, buf.len);
            if (n <= 0) return;
            if (delay_us != 0) _ = c.usleep(delay_us);
            if (!writeAll(out, buf[0..@intCast(n)])) return;
        }
        if (fds[0].revents & c.POLLERR != 0) return;
    }
}

/// Copy what a closed `sock` still holds; its end is EOF or ECONNRESET.
fn drain(sock: c_int, out: c_int, buf: []u8) void {
    while (true) {
        const n = c.read(sock, buf.ptr, buf.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0 or !writeAll(out, buf[0..@intCast(n)])) return;
    }
}

test "writeAll writes everything, and reports a closed fd" {
    const t = std.testing;
    var fds: [2]c_int = undefined;
    if (c.pipe(&fds) != 0) return error.SkipZigTest;
    defer _ = c.close(fds[0]);

    try t.expect(writeAll(fds[1], "hello"));
    try t.expect(writeAll(fds[1], ""));
    var buf: [8]u8 = undefined;
    const n = c.read(fds[0], &buf, buf.len);
    try t.expectEqual(@as(isize, 5), n);
    try t.expectEqualStrings("hello", buf[0..5]);

    _ = c.close(fds[1]);
    try t.expect(!writeAll(fds[1], "gone"));
}

test "bridge: the peer's last words get out past a request that came too late" {
    const t = std.testing;
    const platform = @import("platform.zig");
    platform.ignoreSigpipe();
    const last_words = @as([40_000]u8, @splat('g'));
    for ([_]bool{ false, true }) |unread| {
        var sock: [2]c_int = undefined;
        var in: [2]c_int = undefined;
        var out: [2]c_int = undefined;
        if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &sock) != 0) return error.SkipZigTest;
        if (c.pipe(&in) != 0 or c.pipe(&out) != 0) return error.SkipZigTest;
        // Nobody reads until the peer has closed.
        platform.roomyStream(sock[1]);
        // Closed over an unread request, the peer's end reads as a reset.
        if (unread) try t.expect(writeAll(sock[0], "asked before"));
        try t.expect(writeAll(sock[1], &last_words));
        _ = c.close(sock[1]);
        try t.expect(writeAll(in[1], "asked after"));
        // Read meanwhile: a pipe holds 8 KB only when its user has many of them.
        var got: usize = 0;
        const reader = try std.Thread.spawn(.{}, countBytes, .{ out[0], &got });
        bridge(in[0], out[1], sock[0], 0);
        for ([_]c_int{ sock[0], in[0], in[1], out[1] }) |fd| _ = c.close(fd);
        reader.join();
        _ = c.close(out[0]);
        try t.expectEqual(last_words.len, got);
    }
}

/// Test helper: how many bytes come out of `fd` until its end.
fn countBytes(fd: c_int, total: *usize) void {
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n <= 0) return;
        total.* += @intCast(n);
    }
}
