//! Keeps GTK's icon cache from handing out an icon that is being freed.
//!
//! GTK loads icons in worker threads, and each load pushes the oldest of the 100 icons it keeps alive out. When that
//! was the last reference, the icon is freed in the worker, and it leaves the cache only in its finalizer: a lookup
//! on the main thread in between finds it, `g_object_ref` answers NULL and GTK reads the size of that (seen once as
//! SIGSEGV at 0x50 with "object_already_finalized"; GTK 4.24.2 and its main branch of December 2026, GTK issue 6885).
//! So the last reference of an icon is only ever dropped on the main thread, where every lookup is.

const std = @import("std");
const c = @import("../c.zig").c;

/// A worker is still inside its own `g_object_unref` when it hands an icon over; by now it is out of it.
const AFTER_MS = if (@import("builtin").is_test) 50 else 1000;

const Dispose = @FieldType(c.GObjectClass, "dispose");

var main_thread: ?*c.GThread = null;
var original: Dispose = null;

/// Call on the main thread, once GTK is initialized. More than once does nothing.
pub fn install() void {
    if (main_thread != null) return;
    const class: *c.GObjectClass = @ptrCast(@alignCast(c.g_type_class_ref(c.gtk_icon_paintable_get_type()) orelse return));
    main_thread = c.g_thread_self();
    original = class.dispose;
    class.dispose = &dispose;
}

fn dispose(icon: [*c]c.GObject) callconv(.c) void {
    if (c.g_thread_self() == main_thread) return original.?(icon);
    _ = c.g_timeout_add(AFTER_MS, &release, c.g_object_ref(icon));
}

fn release(icon: ?*anyopaque) callconv(.c) c.gboolean {
    c.g_object_unref(icon);
    return 0;
}

test "an icon whose last reference a worker drops is freed on the main thread" {
    const t = std.testing;
    const Seen = struct {
        var freed_on: std.atomic.Value(?*c.GThread) = .init(null);
        fn drop(icon: ?*anyopaque) callconv(.c) ?*anyopaque {
            c.g_object_unref(icon);
            return null;
        }
        fn freed(_: ?*anyopaque, _: [*c]c.GObject) callconv(.c) void {
            freed_on.store(c.g_thread_self(), .release);
        }
    };
    install();
    const file = c.g_file_new_for_path("/no-such-icon.svg");
    defer c.g_object_unref(file);
    const icon = c.gtk_icon_paintable_new_for_file(file, 16, 1) orelse return error.TestUnexpectedResult;
    c.g_object_weak_ref(@ptrCast(@alignCast(icon)), &Seen.freed, null);
    _ = c.g_thread_join(c.g_thread_new("drop", &Seen.drop, @ptrCast(icon)));
    try t.expectEqual(@as(?*c.GThread, null), Seen.freed_on.load(.acquire));
    while (Seen.freed_on.load(.acquire) == null) _ = c.g_main_context_iteration(null, 1);
    try t.expectEqual(c.g_thread_self(), Seen.freed_on.load(.acquire).?);
}
