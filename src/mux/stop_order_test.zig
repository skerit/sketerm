//! What a session worker reads when its broker is told to stop.

const std = @import("std");
const c = @import("../c.zig").c;
const platform = @import("../util/platform.zig");
const daemon_control = @import("daemon_control.zig");
const dmod = @import("daemon.zig");
const t = std.testing;

/// A broker about to leave its run loop, with one worker; `end` is the worker's.
const Leaving = struct {
    broker: dmod.Daemon,
    end: c_int,

    fn init(sock: []u8) !Leaving {
        var pair: [2]c_int = undefined;
        try t.expectEqual(@as(c_int, 0), platform.controlSocketpair(&pair, daemon_control.WORKER_META_BUF));
        var self: Leaving = .{ .broker = .{ .allocator = t.allocator, .listen_fd = -1, .sock_path = sock, .running = false }, .end = pair[1] };
        const w = try t.allocator.create(dmod.Worker);
        w.* = .{
            .allocator = t.allocator,
            .name = try t.allocator.dupe(u8, "work"),
            .origin_name = try t.allocator.dupe(u8, "work"),
            .origin_id = "0123456789abcdef0123456789abcdef".*,
            .pid = -1,
            .control_fd = pair[0],
        };
        try self.broker.workers.append(t.allocator, w);
        return self;
    }

    /// The loop's end and the closing of every descriptor.
    fn leave(self: *Leaving) !void {
        try self.broker.run();
        for (self.broker.workers.items) |w| w.deinit();
        self.broker.workers.deinit(t.allocator);
    }

    /// One plain read, as a worker from before `controlRecv` read on does it.
    fn oldWorkerReads(self: *Leaving, buf: []u8) ?[]const u8 {
        const n = c.recv(self.end, buf.ptr, buf.len, c.MSG_DONTWAIT);
        return if (n > 0) buf[0..@intCast(n)] else null;
    }
};

test "a stopping broker's order arrives although the worker's last words went unread" {
    var empty: [0]u8 = .{};
    var l = try Leaving.init(&empty);
    defer _ = c.close(l.end);
    try t.expect(daemon_control.controlTrySend(l.end, "M{}", -1));
    try l.leave();
    var buf: [16]u8 = undefined;
    try t.expectEqualStrings("K", l.oldWorkerReads(&buf) orelse "(lost)");
}

test "a broker that hands over gives its workers no order" {
    var empty: [0]u8 = .{};
    var l = try Leaving.init(&empty);
    defer _ = c.close(l.end);
    l.broker.handing_over = true;
    try t.expect(daemon_control.controlTrySend(l.end, "M{}", -1));
    try l.leave();
    var buf: [16]u8 = undefined;
    try t.expectEqual(null, l.oldWorkerReads(&buf));
    try t.expectEqual(null, l.oldWorkerReads(&buf));
}
