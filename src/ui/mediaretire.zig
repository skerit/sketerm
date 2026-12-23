//! Letting go of a media stream that may not have opened yet.
//!
//! GTK's GStreamer backend (4.24, `gtkgstmediafile.c`) gets its source from a
//! thread of the pipeline and drops it when the file is cleared. Cleared
//! before that thread came by, it drops a pointer nobody set; cleared at the
//! same moment, the thread writes into a stream that is gone, which killed a
//! viewer that stepped quickly past a few videos. A stream that is prepared,
//! or failed, is past that point: one that is not is kept, silent and out of
//! sight, until it is.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");

/// A stream that says nothing for this long is let go of all the same.
const GIVE_UP_MS: c_uint = 15_000;

const Waiting = struct {
    allocator: std.mem.Allocator,
    stream: *c.GtkMediaStream,
    input: ?*anyopaque,
    timer: c_uint = 0,
    /// The timer has become the idle that ends it: the backend is still
    /// inside the call that told us.
    leaving: bool = false,
};

/// Stop `stream` and give up both references: its own, and the one on the
/// `input` it reads from. The caller has disconnected its own handlers.
pub fn retire(allocator: std.mem.Allocator, stream: *c.GtkMediaStream, input: ?*anyopaque) void {
    c.gtk_media_stream_pause(stream);
    if (settled(stream)) return finish(stream, input);
    c.gtk_media_stream_set_muted(stream, 1);
    const w = allocator.create(Waiting) catch return finish(stream, input);
    w.* = .{ .allocator = allocator, .stream = stream, .input = input };
    for ([_][*:0]const u8{ "notify::prepared", "notify::error" }) |signal|
        _ = c.g_signal_connect_data(@ptrCast(stream), signal, @ptrCast(&onSettled), @ptrCast(w), null, c.G_CONNECT_DEFAULT);
    w.timer = c.g_timeout_add(GIVE_UP_MS, @ptrCast(&onLeave), @ptrCast(w));
}

fn settled(stream: *c.GtkMediaStream) bool {
    return c.gtk_media_stream_is_prepared(stream) != 0 or c.gtk_media_stream_get_error(stream) != null;
}

/// `gtk_media_file_clear` first, while the object is whole: without it the
/// last reference ends a live pipeline from inside whatever let go of it.
fn finish(stream: *c.GtkMediaStream, input: ?*anyopaque) void {
    c.gtk_media_file_clear(@ptrCast(stream));
    c.g_object_unref(@ptrCast(stream));
    if (input) |in| c.g_object_unref(@ptrCast(@alignCast(in)));
}

fn onSettled(_: ?*anyopaque, _: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const w = cast.userData(Waiting, user);
    if (w.leaving or !settled(w.stream)) return;
    w.leaving = true;
    _ = c.g_source_remove(w.timer);
    w.timer = c.g_idle_add(@ptrCast(&onLeave), @ptrCast(w));
}

fn onLeave(user: ?*anyopaque) callconv(.c) c.gboolean {
    const w = cast.userData(Waiting, user);
    _ = c.g_signal_handlers_disconnect_matched(@ptrCast(w.stream), c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, @ptrCast(w));
    finish(w.stream, w.input);
    w.allocator.destroy(w);
    return 0;
}
