//! One request line / one response line on a GUI's remote-control
//! socket, for the rigs that also own the compositor.
//!
//! Shared by smoke-e2e and smoke-atspi, which had identical copies. The
//! `drive` argument is not optional decoration: the rig process IS the
//! compositor brain for the GUI's toplevel, so a stage that talks IPC
//! without pumping the viewer starves configure/frame handling for its
//! whole duration.

const std = @import("std");
const c = @import("../c.zig").c;
const appdrive = @import("../ipc/appdrive.zig");
const clock = @import("../util/clock.zig");
const patience = @import("patience.zig");

/// Connect, write `line`, read one line back. Caller frees. Null on any
/// failure, which every caller treats as "the GUI did not answer".
pub fn roundtrip(
    allocator: std.mem.Allocator,
    drive: ?*appdrive.App,
    sock_path: [:0]const u8,
    line: []const u8,
) ?[]u8 {
    if (drive) |app| app.drain();
    const client = c.g_socket_client_new();
    defer c.g_object_unref(client);
    const addr = c.g_unix_socket_address_new(sock_path.ptr);
    defer c.g_object_unref(addr);
    var gerr: [*c]c.GError = null;
    const conn = c.g_socket_client_connect(client, @ptrCast(@alignCast(addr)), null, &gerr);
    if (conn == null) {
        if (gerr != null) c.g_error_free(gerr);
        return null;
    }
    defer c.g_object_unref(conn);
    const out_stream = c.g_io_stream_get_output_stream(@ptrCast(conn));
    var written: c.gsize = 0;
    if (c.g_output_stream_write_all(out_stream, line.ptr, line.len, &written, null, &gerr) == 0) {
        if (gerr != null) c.g_error_free(gerr);
        return null;
    }
    const din = c.g_data_input_stream_new(c.g_io_stream_get_input_stream(@ptrCast(conn)));
    defer c.g_object_unref(din);
    var rlen: c.gsize = 0;
    const resp = c.g_data_input_stream_read_line(din, &rlen, null, &gerr);
    if (resp == null) {
        if (gerr != null) c.g_error_free(gerr);
        return null;
    }
    defer c.g_free(resp);
    return allocator.dupe(u8, resp[0..rlen]) catch null;
}

/// Until the GUI behind `sock_path` has acted on every key and click sent so
/// far, and has drawn what they changed. What a daemon, a page or a timer
/// answers later is not in it: that needs a wait of its own.
pub fn acted(allocator: std.mem.Allocator, app: *appdrive.App, sock_path: [:0]const u8) void {
    app.awaitIntentsApplied(patience.wait(5_000)) catch {};
    // The answer can come from the round of its main loop that reads the input.
    if (roundtrip(allocator, app, sock_path, "{\"cmd\":\"list\"}\n")) |reply| allocator.free(reply);
    drawn(allocator, app, sock_path);
}

/// Until each window of the GUI has drawn a frame that began after this call,
/// and `app` has it. No pause says so: on a busy machine a frame takes a
/// second, and a click before it goes to what was there before.
pub fn drawn(allocator: std.mem.Allocator, app: *appdrive.App, sock_path: [:0]const u8) void {
    var before = Painted.ask(allocator, app, sock_path) orelse return;
    defer before.deinit();
    if (before.value.painted.len == 0) {
        // It does not say (no SKETERM_VERIFY_TREE), or has no window.
        const until = clock.nowMs() + 50;
        while (clock.nowMs() < until) _ = app.pumpOnce(10);
        return;
    }
    const by = clock.nowMs() + patience.wait(5_000);
    while (clock.nowMs() < by) {
        _ = app.pumpOnce(5);
        var now = Painted.ask(allocator, app, sock_path) orelse return;
        defer now.deinit();
        if (now.value.after(before.value)) break;
    } else std.debug.print("smoke: a window drew nothing for {d} s\n", .{@divTrunc(patience.wait(5_000), 1000)});
    // The daemon has the frame by now, or reads it in the round of the first question.
    for (0..2) |_| app.awaitIntentsApplied(patience.wait(5_000)) catch return;
    _ = app.drainLive(patience.wait(2_000));
}

const Painted = struct {
    painted: []const struct { window: usize, frames: i64 } = &.{},

    fn ask(allocator: std.mem.Allocator, app: *appdrive.App, sock_path: [:0]const u8) ?std.json.Parsed(Painted) {
        const reply = roundtrip(allocator, app, sock_path, "{\"cmd\":\"painted\"}\n") orelse return null;
        defer allocator.free(reply);
        return std.json.parseFromSlice(Painted, allocator, reply, .{ .ignore_unknown_fields = true }) catch null;
    }

    /// A window that is gone, or came in the meantime, holds nothing up.
    fn after(self: Painted, before: Painted) bool {
        for (self.painted) |now| for (before.painted) |was| {
            if (now.window == was.window and now.frames <= was.frames) return false;
        };
        return true;
    }
};
