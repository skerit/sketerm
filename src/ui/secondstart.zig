//! A start of sketerm while the program that should open its window is closing: the second one waits until the first
//! is gone and then opens the window itself.
//!
//! GLib sends a second start to whoever owns the application's name on the session bus, and a program owns that name
//! until its state is written. Its main loop has ended by then, so GDBus's own thread answers for it (`onMessage`).

const std = @import("std");
const c = @import("../c.zig").c;

/// "I am closing", as the exit status of a command line. Above every real exit code, so no answer looks like it.
pub const CLOSING: c_int = 0x100 + 75;
/// How long a second start waits for the first program to be gone before it opens beside it.
const GONE_MS = 5000;
const STARTS = 3;

var closing: std.atomic.Value(bool) = .init(false);

/// This program opens no window any more. Each start that still arrives is told so, however long closing takes.
pub fn beginClose() void {
    closing.store(true, .release);
}

pub fn isClosing() bool {
    return closing.load(.acquire);
}

/// Closing takes as long as a test wants it to.
pub fn holdForTest() void {
    const ms = @import("../util/env.zig").nonEmpty("SKETERM_TEST_SLOW_CLOSE_MS") orelse return;
    _ = c.usleep((std.fmt.parseInt(c_uint, ms, 10) catch return) * 1000);
}

/// Run the application that `make` builds, in this process or in the one that already runs. `make` is called again
/// when that one turns out to be closing, at most `STARTS` times; the last is not unique, so it cannot be sent on.
pub fn run(id: [*:0]const u8, make: *const fn ([*:0]const u8, c.GApplicationFlags) *c.GApplication, argc: c_int, argv: [*c][*c]u8) c_int {
    var alone = false;
    var start: u8 = 1;
    while (true) : (start += 1) {
        const flags = c.G_APPLICATION_HANDLES_COMMAND_LINE | if (alone) c.G_APPLICATION_NON_UNIQUE else 0;
        const app = make(id, @intCast(flags));
        defer c.g_object_unref(app);
        var err: [*c]c.GError = null;
        var hangs = false;
        if (c.g_application_register(app, null, &err) == 0) {
            defer c.g_error_free(err);
            if (alone) {
                std.debug.print("sketerm: could not start: {s}\n", .{std.mem.span(@as([*:0]const u8, @ptrCast(err.*.message)))});
                return 1;
            }
            hangs = c.g_error_matches(err, c.g_io_error_quark(), c.G_IO_ERROR_TIMED_OUT) != 0;
        } else {
            const here = c.g_application_get_is_remote(app) == 0;
            const bus = c.g_application_get_dbus_connection(app);
            if (here and bus != null) _ = c.g_dbus_connection_add_filter(bus, &onMessage, null, null);
            const status = c.g_application_run(app, argc, argv);
            if (here or !lost(status, nameOwned(id))) return status;
        }
        alone = hangs or start + 1 == STARTS or !waitGone(id);
    }
}

/// Whether nobody acted on a command line that was sent on. GLib reports a program that ended without an answer as
/// status 1, which is also what a refusal looks like, but a program that refuses is still there.
fn lost(status: c_int, owned: bool) bool {
    return status == CLOSING or (status == 1 and !owned);
}

fn waitGone(id: [*:0]const u8) bool {
    var waited: u32 = 0;
    while (nameOwned(id)) : (waited += 20) {
        if (waited >= GONE_MS) return false;
        _ = c.usleep(20_000);
    }
    return true;
}

fn nameOwned(id: [*:0]const u8) bool {
    const bus = c.g_bus_get_sync(c.G_BUS_TYPE_SESSION, null, null) orelse return false;
    defer c.g_object_unref(bus);
    const reply = c.g_dbus_connection_call_sync(
        bus,
        "org.freedesktop.DBus",
        "/org/freedesktop/DBus",
        "org.freedesktop.DBus",
        "NameHasOwner",
        c.g_variant_new("(s)", id),
        @ptrCast("(b)"),
        c.G_DBUS_CALL_FLAGS_NONE,
        1000,
        null,
        null,
    ) orelse return false;
    defer c.g_variant_unref(reply);
    var owned: c.gboolean = 0;
    c.g_variant_get(reply, "(b)", &owned);
    return owned != 0;
}

/// On GDBus's thread. A second start first asks for the actions, and waits 25 seconds for them; the error ends that.
fn onMessage(bus: ?*c.GDBusConnection, message: ?*c.GDBusMessage, incoming: c.gboolean, _: ?*anyopaque) callconv(.c) ?*c.GDBusMessage {
    if (incoming == 0 or !isClosing() or c.g_dbus_message_get_message_type(message) != c.G_DBUS_MESSAGE_TYPE_METHOD_CALL) return message;
    const iface = c.g_dbus_message_get_interface(message);
    if (iface == null or !std.mem.startsWith(u8, std.mem.span(iface), "org.gtk.")) return message;
    const reply = if (std.mem.eql(u8, std.mem.span(c.g_dbus_message_get_member(message)), "CommandLine")) blk: {
        const r = c.g_dbus_message_new_method_reply(message);
        c.g_dbus_message_set_body(r, c.g_variant_new("(i)", CLOSING));
        break :blk r;
    } else c.g_dbus_message_new_method_error_literal(message, "dev.sker.sketerm.Closing", "sketerm is closing");
    _ = c.g_dbus_connection_send_message(bus, reply, c.G_DBUS_SEND_MESSAGE_FLAGS_NONE, null, null);
    c.g_object_unref(reply);
    c.g_object_unref(message);
    return null;
}

test "a start is lost when the first program was closing or ended without an answer" {
    const t = std.testing;
    try t.expect(lost(CLOSING, true));
    try t.expect(lost(CLOSING, false));
    try t.expect(lost(1, false));
    // A refusal, an exit code, a window that opened.
    try t.expect(!lost(1, true));
    try t.expect(!lost(2, false));
    try t.expect(!lost(0, false));
    try t.expect(CLOSING > 255);
}
