//! smoke-drives: a USB stick shows up in the file manager's sidebar when
//! it is plugged in, opens with one click and can be ejected, on the REAL
//! GUI and sketerm's own compositor (CLAUDE.md "Headless GUI testing";
//! never X).
//!
//! The drives are not real. The rig runs a private message bus, answers on
//! it as `org.freedesktop.UDisks2`, and points the GUI there with
//! `DBUS_SYSTEM_BUS_ADDRESS`; "mounting" the stick means naming a folder
//! that is already there. So nothing on this machine is mounted, unmounted
//! or powered off. SKIPs when dbus-daemon is not installed.
//!
//! Screenshots land in zig-out/smoke-drives-*.png.

const std = @import("std");
const bindir = @import("smoke/bindir.zig");
const c = @import("c.zig").c;
const unsetEnv = @import("util/env.zig").unset;
const platform = @import("util/platform.zig");
const appdrive = @import("ipc/appdrive.zig");
const clock = @import("util/clock.zig");
const smokecli = @import("smoke/displaycli.zig");
const ctlsock = @import("smoke/ctlsock.zig");

const TTL = "240";
const SESSION = "drivesmoke";

var g_alloc: std.mem.Allocator = undefined;
var g_mux_sock: []const u8 = "";
var g_gui_sock: [:0]const u8 = "";
var g_win: u32 = 0;
var drive: ?*appdrive.App = null;
var child_pid: c.pid_t = 0;
var daemon_pid: c.pid_t = 0;
var bus_pid: c.pid_t = 0;
var display_ready = false;

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, "smoke-drives: " ++ fmt ++ "\n", args, 0) catch return;
    _ = c.fprintf(platform.stdout(), "%s", s.ptr);
    _ = c.fflush(platform.stdout());
}

fn reap(pid: *c.pid_t, sig: c_int) void {
    if (pid.* <= 0) return;
    _ = c.kill(pid.*, sig);
    var status: c_int = 0;
    _ = c.waitpid(pid.*, &status, 0);
    pid.* = 0;
}

fn teardown() void {
    if (drive) |app| {
        app.detach();
        drive = null;
    }
    reap(&child_pid, c.SIGKILL);
    if (display_ready and g_mux_sock.len > 0) {
        const r = smokecli.runDisplayCli(g_alloc, &.{ "destroy", SESSION, "--socket", g_mux_sock });
        g_alloc.free(r.out);
        display_ready = false;
    }
    reap(&daemon_pid, c.SIGTERM);
    reap(&bus_pid, c.SIGTERM);
}

fn fail(comptime fmt: []const u8, args: anytype) u8 {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, "smoke-drives: FAIL - " ++ fmt ++ "\n", args, 0) catch "FAIL\n";
    _ = c.fprintf(platform.stderr(), "%s", s.ptr);
    teardown();
    return 1;
}

/// One turn for both sides: the GUI's compositor and the fake service.
fn pump(app: *appdrive.App) void {
    _ = app.pumpOnce(20);
    while (c.g_main_context_iteration(null, 0) != 0) {}
}

fn pumpFor(app: *appdrive.App, ms: i64) void {
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < ms) pump(app);
}

fn savePng(app: *appdrive.App, stem: []const u8) void {
    saveWin(app, g_win, stem);
}

fn saveWin(app: *appdrive.App, win: u32, stem: []const u8) void {
    const png = app.screenshotPng(win, 1600, null, 0) catch return;
    defer g_alloc.free(png.png);
    var path_buf: [256]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "zig-out/smoke-drives-{s}.png", .{stem}, 0) catch return;
    const f = c.fopen(path.ptr, "wb") orelse return;
    defer _ = c.fclose(f);
    _ = c.fwrite(png.png.ptr, 1, png.png.len, f);
}

// ── the fake UDisks2 ────────────────────────────────────────────

const ROOT = "/org/freedesktop/UDisks2";
const DISK = ROOT ++ "/block_devices/data";
const STICK = ROOT ++ "/block_devices/sda1";
const INNER = ROOT ++ "/block_devices/dm_2d9";
const STICK_DRIVE = ROOT ++ "/drives/stick";
const PASSPHRASE = "open sesame";

const XML =
    \\<node>
    \\ <interface name='org.freedesktop.DBus.ObjectManager'>
    \\  <method name='GetManagedObjects'><arg type='a{oa{sa{sv}}}' direction='out'/></method>
    \\ </interface>
    \\ <interface name='org.freedesktop.UDisks2.Filesystem'>
    \\  <method name='Mount'><arg type='a{sv}' direction='in'/><arg type='s' direction='out'/></method>
    \\  <method name='Unmount'><arg type='a{sv}' direction='in'/></method>
    \\ </interface>
    \\ <interface name='org.freedesktop.UDisks2.Encrypted'>
    \\  <method name='Unlock'><arg type='s' direction='in'/><arg type='a{sv}' direction='in'/><arg type='o' direction='out'/></method>
    \\  <method name='Lock'><arg type='a{sv}' direction='in'/></method>
    \\ </interface>
    \\ <interface name='org.freedesktop.UDisks2.Drive'>
    \\  <method name='PowerOff'><arg type='a{sv}' direction='in'/></method>
    \\  <method name='Eject'><arg type='a{sv}' direction='in'/></method>
    \\ </interface>
    \\</node>
;

const Fake = struct {
    conn: ?*c.GDBusConnection = null,
    info: [*c]c.GDBusNodeInfo = null,
    name_id: c.guint = 0,
    disk_dir: []const u8 = "",
    stick_dir: []const u8 = "",
    plugged: bool = false,
    encrypted: bool = false,
    unlocked: bool = false,
    mounted: bool = false,
    /// Refuse the next Unmount the way a volume in use does.
    in_use: bool = false,
    /// Keep Unmount waiting, as a slow stick does while it writes.
    slow: bool = false,
    held: ?*c.GDBusMethodInvocation = null,
    /// Filesystem interface of the unlocked volume: registered late, as
    /// the real service recognizes it only after a moment.
    inner_fs: c.guint = 0,
    /// Every call that acts on a drive, in order.
    calls: std.ArrayList(u8) = .empty,

    fn log(self: *Fake, method: []const u8, path: []const u8) void {
        self.calls.appendSlice(g_alloc, method) catch return;
        self.calls.append(g_alloc, ' ') catch return;
        self.calls.appendSlice(g_alloc, std.fs.path.basename(path)) catch return;
        self.calls.append(g_alloc, ';') catch return;
    }
};

var fake: Fake = .{};

const VTABLE = c.GDBusInterfaceVTable{
    .method_call = @ptrCast(&onCall),
    .get_property = null,
    .set_property = null,
};

fn register(path: [*:0]const u8, iface: [*:0]const u8) c.guint {
    return c.g_dbus_connection_register_object(fake.conn, path, c.g_dbus_node_info_lookup_interface(fake.info, iface), &VTABLE, null, null, null);
}

/// `text` as a GVariant (GVariant text format), or null with a message.
fn variant(comptime fmt: []const u8, args: anytype) ?*c.GVariant {
    var buf: [8192]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, fmt, args, 0) catch return null;
    var err: [*c]c.GError = null;
    const v = c.g_variant_parse(null, text.ptr, null, null, &err);
    if (v == null) {
        say("bad variant: {s}", .{std.mem.span(@as([*:0]const u8, @ptrCast(err.*.message)))});
        c.g_error_free(err);
    }
    return v;
}

fn objects() ?*c.GVariant {
    var buf: [6000]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    // This machine's own disk: the system, and a second one for data.
    w.print("({{objectpath '" ++ ROOT ++ "/drives/ssd': {{'org.freedesktop.UDisks2.Drive': {{'Model': <'Internal'>}}}}", .{}) catch return null;
    w.print(", objectpath '" ++ ROOT ++ "/block_devices/root': {{'org.freedesktop.UDisks2.Block': {{'Drive': <objectpath '" ++ ROOT ++ "/drives/ssd'>, 'IdLabel': <'SYSTEM'>, 'Size': <uint64 500000000000>}}, 'org.freedesktop.UDisks2.Filesystem': {{'MountPoints': <[b'/', b'/home']>}}}}", .{}) catch return null;
    w.print(", objectpath '" ++ DISK ++ "': {{'org.freedesktop.UDisks2.Block': {{'Drive': <objectpath '" ++ ROOT ++ "/drives/ssd'>, 'IdLabel': <'ARCHIVE'>, 'Size': <uint64 2000000000000>}}, 'org.freedesktop.UDisks2.Filesystem': {{'MountPoints': <[b'{s}']>}}}}", .{fake.disk_dir}) catch return null;
    if (fake.plugged) {
        w.print(", objectpath '" ++ STICK_DRIVE ++ "': {{'org.freedesktop.UDisks2.Drive': {{'Vendor': <'SanDisk'>, 'Model': <'Ultra'>, 'ConnectionBus': <'usb'>, 'Media': <'thumb'>, 'Removable': <true>, 'MediaRemovable': <true>, 'Ejectable': <true>, 'CanPowerOff': <true>}}}}", .{}) catch return null;
        w.print(", objectpath '" ++ STICK ++ "': {{'org.freedesktop.UDisks2.Block': {{'Drive': <objectpath '" ++ STICK_DRIVE ++ "'>, 'IdLabel': <'{s}'>, 'Size': <uint64 30752636928>}}", .{if (fake.encrypted) "" else "HOLIDAY"}) catch return null;
        if (fake.encrypted) {
            w.print(", 'org.freedesktop.UDisks2.Encrypted': {{'CleartextDevice': <objectpath '{s}'>}}}}", .{if (fake.unlocked) INNER else "/"}) catch return null;
            if (fake.unlocked) {
                w.print(", objectpath '" ++ INNER ++ "': {{'org.freedesktop.UDisks2.Block': {{'Drive': <objectpath '/'>, 'CryptoBackingDevice': <objectpath '" ++ STICK ++ "'>, 'IdLabel': <'SECRETS'>, 'Size': <uint64 30700000000>}}, 'org.freedesktop.UDisks2.Filesystem': ", .{}) catch return null;
                mountPoints(&w) catch return null;
            }
        } else {
            w.print(", 'org.freedesktop.UDisks2.Filesystem': ", .{}) catch return null;
            mountPoints(&w) catch return null;
        }
    }
    w.print("}},)", .{}) catch return null;
    return variant("{s}", .{w.buffered()});
}

fn mountPoints(w: *std.Io.Writer) !void {
    if (fake.mounted)
        try w.print("{{'MountPoints': <[b'{s}']>}}}}", .{fake.stick_dir})
    else
        try w.print("{{'MountPoints': <@aay []>}}}}", .{});
}

fn emit(path: [*:0]const u8, iface: [*:0]const u8, signal: [*:0]const u8, params: ?*c.GVariant) void {
    _ = c.g_dbus_connection_emit_signal(fake.conn, null, path, iface, signal, params, null);
}

fn emitChanged(path: [*:0]const u8, comptime iface: []const u8) void {
    emit(path, "org.freedesktop.DBus.Properties", "PropertiesChanged", variant("('" ++ iface ++ "', @a{{sv}} {{}}, @as [])", .{}));
}

fn plug(encrypted: bool) void {
    fake.plugged = true;
    fake.encrypted = encrypted;
    fake.unlocked = false;
    fake.mounted = false;
    fake.calls.clearRetainingCapacity();
    emit(ROOT, "org.freedesktop.DBus.ObjectManager", "InterfacesAdded", variant("(objectpath '" ++ STICK ++ "', @a{{sa{{sv}}}} {{}})", .{}));
}

fn unplug() void {
    fake.plugged = false;
    emit(ROOT, "org.freedesktop.DBus.ObjectManager", "InterfacesRemoved", variant("(objectpath '" ++ STICK ++ "', @as [])", .{}));
}

fn unmounted(inv: ?*c.GDBusMethodInvocation) void {
    fake.mounted = false;
    emitChanged(if (fake.encrypted) INNER else STICK, "org.freedesktop.UDisks2.Filesystem");
    c.g_dbus_method_invocation_return_value(inv, null);
}

fn refuse(inv: ?*c.GDBusMethodInvocation, comptime name: []const u8, message: [*:0]const u8) void {
    c.g_dbus_method_invocation_return_dbus_error(inv, "org.freedesktop.UDisks2.Error." ++ name, message);
}

fn onInnerReady(_: ?*anyopaque) callconv(.c) c.gboolean {
    if (fake.inner_fs == 0) fake.inner_fs = register(INNER, "org.freedesktop.UDisks2.Filesystem");
    return 0;
}

fn onCall(
    _: ?*c.GDBusConnection,
    _: [*c]const c.gchar,
    path_z: [*c]const c.gchar,
    _: [*c]const c.gchar,
    method_z: [*c]const c.gchar,
    params: ?*c.GVariant,
    inv: ?*c.GDBusMethodInvocation,
    _: c.gpointer,
) callconv(.c) void {
    const method = std.mem.span(@as([*:0]const u8, @ptrCast(method_z)));
    const path = std.mem.span(@as([*:0]const u8, @ptrCast(path_z)));
    if (std.mem.eql(u8, method, "GetManagedObjects"))
        return c.g_dbus_method_invocation_return_value(inv, objects());
    fake.log(method, path);
    if (std.mem.eql(u8, method, "Mount")) {
        fake.mounted = true;
        emitChanged(path_z, "org.freedesktop.UDisks2.Filesystem");
        c.g_dbus_method_invocation_return_value(inv, variant("('{s}',)", .{fake.stick_dir}));
    } else if (std.mem.eql(u8, method, "Unmount")) {
        if (fake.in_use) return refuse(inv, "DeviceBusy", "Error unmounting /dev/sda1: target is busy");
        if (fake.slow) {
            fake.held = inv;
            return;
        }
        unmounted(inv);
    } else if (std.mem.eql(u8, method, "Unlock")) {
        const v = c.g_variant_get_child_value(params, 0);
        defer c.g_variant_unref(v);
        const given = std.mem.span(@as([*:0]const u8, @ptrCast(c.g_variant_get_string(v, null))));
        if (!std.mem.eql(u8, given, PASSPHRASE))
            return refuse(inv, "Failed", "Error unlocking /dev/sda1: Failed to activate device: Operation not permitted");
        fake.unlocked = true;
        emitChanged(STICK, "org.freedesktop.UDisks2.Encrypted");
        _ = c.g_timeout_add(500, @ptrCast(&onInnerReady), null);
        c.g_dbus_method_invocation_return_value(inv, variant("(objectpath '" ++ INNER ++ "',)", .{}));
    } else if (std.mem.eql(u8, method, "Lock")) {
        fake.unlocked = false;
        if (fake.inner_fs != 0) _ = c.g_dbus_connection_unregister_object(fake.conn, fake.inner_fs);
        fake.inner_fs = 0;
        emitChanged(STICK, "org.freedesktop.UDisks2.Encrypted");
        c.g_dbus_method_invocation_return_value(inv, null);
    } else if (std.mem.eql(u8, method, "PowerOff")) {
        c.g_dbus_method_invocation_return_value(inv, null);
        unplug();
    } else refuse(inv, "NotSupported", "the rig does not do that");
}

fn ownName() void {
    fake.name_id = c.g_bus_own_name_on_connection(fake.conn, "org.freedesktop.UDisks2", c.G_BUS_NAME_OWNER_FLAGS_NONE, null, null, null, null);
}

fn startService(addr: [:0]const u8) bool {
    var err: [*c]c.GError = null;
    fake.conn = c.g_dbus_connection_new_for_address_sync(addr.ptr, c.G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT | c.G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION, null, null, &err) orelse {
        say("bus: {s}", .{std.mem.span(@as([*:0]const u8, @ptrCast(err.*.message)))});
        c.g_error_free(err);
        return false;
    };
    fake.info = c.g_dbus_node_info_new_for_xml(XML, &err);
    if (fake.info == null) return false;
    if (register(ROOT, "org.freedesktop.DBus.ObjectManager") == 0) return false;
    if (register(STICK, "org.freedesktop.UDisks2.Filesystem") == 0) return false;
    if (register(STICK, "org.freedesktop.UDisks2.Encrypted") == 0) return false;
    if (register(STICK_DRIVE, "org.freedesktop.UDisks2.Drive") == 0) return false;
    ownName();
    return true;
}

// ── what the sidebar shows ──────────────────────────────────────

const Place = struct {
    label: []const u8 = "",
    spec: []const u8 = "",
    block: []const u8 = "",
    busy: bool = false,
    x: f64 = 0,
    y: f64 = 0,
    eject_x: f64 = 0,
    eject_y: f64 = 0,
};
const Places = struct { status: []const u8 = "", toast: []const u8 = "", path: []const u8 = "", rows: []Place = &.{} };
const Reply = struct { ok: bool = false, places: Places = .{} };

var last: ?std.json.Parsed(Reply) = null;

/// The sidebar as it is now; the previous answer is freed.
fn places(app: *appdrive.App) Places {
    const reply = ctlsock.roundtrip(g_alloc, app, g_gui_sock, "{\"cmd\":\"browser-places\",\"pane\":1}\n") orelse return .{};
    defer g_alloc.free(reply);
    const parsed = std.json.parseFromSlice(Reply, g_alloc, reply, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return .{};
    if (last) |old| old.deinit();
    last = parsed;
    return parsed.value.places;
}

fn row(p: Places, label: []const u8) ?Place {
    for (p.rows) |r| if (std.mem.eql(u8, r.label, label)) return r;
    return null;
}

fn dump(app: *appdrive.App) void {
    const p = places(app);
    say("status \"{s}\", toast \"{s}\", folder {s}, calls \"{s}\"", .{ p.status, p.toast, p.path, fake.calls.items });
    for (p.rows) |r| say("  {s} [{s}] block {s}{s}", .{ r.label, r.spec, r.block, if (r.busy) " busy" else "" });
}

/// Wait until `ok(sidebar)` holds; false after ten seconds, with a dump.
fn waitFor(app: *appdrive.App, what: []const u8, ok: *const fn (Places) bool) bool {
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < 10_000) {
        if (ok(places(app))) {
            say("{s} ({d} ms)", .{ what, clock.nowMs() - t0 });
            return true;
        }
        pumpFor(app, 60);
    }
    say("never happened: {s}", .{what});
    dump(app);
    savePng(app, "failed");
    return false;
}

/// Click a row, or its eject button, once it is laid out: a row rebuilt a
/// moment ago has no place yet.
fn clickPlace(app: *appdrive.App, label: []const u8, eject: bool) bool {
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < 10_000) : (pumpFor(app, 60)) {
        const r = row(places(app), label) orelse continue;
        const x, const y = if (eject) .{ r.eject_x, r.eject_y } else .{ r.x, r.y };
        if (x == 0) continue;
        app.click(g_win, x, y, 1) catch return false;
        return true;
    }
    return false;
}

fn callsAre(want: []const u8) bool {
    if (std.mem.eql(u8, fake.calls.items, want)) return true;
    say("calls were \"{s}\", wanted \"{s}\"", .{ fake.calls.items, want });
    return false;
}

const LOCKED_NAME = "31 GB USB drive";

const is = struct {
    fn listed(p: Places) bool {
        return row(p, "ARCHIVE") != null and row(p, "share") != null;
    }
    fn stickOffered(p: Places) bool {
        const r = row(p, "HOLIDAY") orelse return false;
        return r.spec.len == 0 and r.block.len > 0 and r.eject_x == 0;
    }
    fn stickOpen(p: Places) bool {
        const r = row(p, "HOLIDAY") orelse return false;
        return r.eject_x != 0 and std.mem.endsWith(u8, p.path, "/stick") and std.mem.endsWith(u8, r.spec, "/stick");
    }
    fn stickBusy(p: Places) bool {
        const r = row(p, "HOLIDAY") orelse return false;
        return r.busy and r.eject_x == 0 and std.mem.indexOf(u8, p.status, "leave it plugged in") != null;
    }
    fn stickGone(p: Places) bool {
        return row(p, "HOLIDAY") == null and std.mem.endsWith(u8, p.path, "/home") and
            std.mem.eql(u8, p.toast, "HOLIDAY can be unplugged now");
    }
    fn stickInUse(p: Places) bool {
        const r = row(p, "HOLIDAY") orelse return false;
        return !r.busy and r.eject_x != 0 and std.mem.endsWith(u8, p.path, "/stick") and
            std.mem.eql(u8, p.status, "HOLIDAY: something still uses it");
    }
    fn stickPulled(p: Places) bool {
        return row(p, "HOLIDAY") == null;
    }
    fn lockedOffered(p: Places) bool {
        const r = row(p, LOCKED_NAME) orelse return false;
        return r.spec.len == 0;
    }
    fn refusedPassphrase(p: Places) bool {
        const r = row(p, LOCKED_NAME) orelse return false;
        return !r.busy and std.mem.indexOf(u8, p.status, "does not open") != null;
    }
    fn secretsOpen(p: Places) bool {
        const r = row(p, "SECRETS") orelse return false;
        return row(p, LOCKED_NAME) == null and r.eject_x != 0 and std.mem.endsWith(u8, p.path, "/stick");
    }
    fn secretsGone(p: Places) bool {
        return row(p, "SECRETS") == null and row(p, LOCKED_NAME) == null and
            std.mem.eql(u8, p.toast, "SECRETS can be unplugged now");
    }
    fn serviceGone(p: Places) bool {
        return row(p, "ARCHIVE") == null and row(p, "share") != null;
    }
};

/// The passphrase window: the toplevel that is not the main one.
fn waitPrompt(app: *appdrive.App, not: u32) u32 {
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < 10_000) {
        for (app.windows.items) |w| if (!w.popup and w.id != g_win and w.id != not and w.frames > 0) return w.id;
        pump(app);
    }
    return 0;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var gpa_state: std.heap.DebugAllocator(.{}) = .{};
    defer _ = gpa_state.deinit();
    const allocator = gpa_state.allocator();
    if (!bindir.init(init.args.vector)) return 1;
    g_alloc = allocator;
    defer fake.calls.deinit(allocator);
    defer if (last) |old| old.deinit();

    if (platform.is_macos) {
        say("skipped (no Wayland display sessions on macOS)", .{});
        return 0;
    }
    if (c.system("command -v dbus-daemon >/dev/null 2>&1") != 0) {
        say("SKIP: dbus-daemon is not installed", .{});
        return 0;
    }
    if (!@import("util/lifetime.zig").arm()) return fail("lifetime fence", .{});

    var rt_buf: [128]u8 = undefined;
    const rt = std.fmt.bufPrintSentinel(&rt_buf, "/tmp/skd-{d}", .{c.getpid()}, 0) catch return fail("runtime path", .{});
    _ = c.mkdir(rt.ptr, 0o700);
    defer @import("util/pathz.zig").removeTree(rt);
    var home_buf: [160]u8 = undefined;
    var archive_buf: [160]u8 = undefined;
    var stick_buf: [160]u8 = undefined;
    var state_buf: [160]u8 = undefined;
    const home = std.fmt.bufPrintSentinel(&home_buf, "{s}/home", .{rt}, 0) catch return fail("path", .{});
    const archive = std.fmt.bufPrintSentinel(&archive_buf, "{s}/archive", .{rt}, 0) catch return fail("path", .{});
    const stick = std.fmt.bufPrintSentinel(&stick_buf, "{s}/stick", .{rt}, 0) catch return fail("path", .{});
    const state = std.fmt.bufPrintSentinel(&state_buf, "{s}/sketerm", .{rt}, 0) catch return fail("path", .{});
    for ([_][:0]const u8{ home, archive, stick, state }) |d| _ = c.mkdir(d.ptr, 0o700);
    fake.disk_dir = archive;
    fake.stick_dir = stick;
    var table_buf: [160]u8 = undefined;
    const table = std.fmt.bufPrintSentinel(&table_buf, "{s}/mounts", .{rt}, 0) catch return fail("path", .{});
    for ([_]struct { []const u8, []const u8 }{
        .{ "stick/holiday photo.txt", "beach\n" },
        .{ "sketerm/places.json", "{\"sidebar_open\":true}" },
        .{ "mounts", "/dev/root / btrfs rw 0 0\n//nas/share /mnt/nas/share cifs rw 0 0\n" },
    }) |spec| {
        var p_buf: [256]u8 = undefined;
        const p = std.fmt.bufPrintSentinel(&p_buf, "{s}/{s}", .{ rt, spec[0] }, 0) catch return fail("path", .{});
        const f = c.fopen(p.ptr, "wb") orelse return fail("cannot write {s}", .{p});
        _ = c.fwrite(spec[1].ptr, 1, spec[1].len, f);
        _ = c.fclose(f);
    }
    _ = c.setenv("XDG_RUNTIME_DIR", rt.ptr, 1);
    _ = c.setenv("XDG_CONFIG_HOME", rt.ptr, 1);
    _ = c.setenv("XDG_STATE_HOME", rt.ptr, 1);
    _ = c.setenv("HOME", home.ptr, 1);
    for ([_][*:0]const u8{ "SKETERM_SOCKET", "SKETERM_MUX_SOCKET", "SKETERM_SESSION", "SKETERM_PANE_ID", "SKETERM_SESSION_ORIGIN_ID", "XDG_DATA_HOME" }) |name| _ = unsetEnv(name);
    _ = c.system("fc-cache >/dev/null 2>&1");

    // ── the private bus and its UDisks2 ───────────────────────────
    var addr_buf: [200]u8 = undefined;
    const addr = std.fmt.bufPrintSentinel(&addr_buf, "unix:path={s}/bus", .{rt}, 0) catch return fail("bus address", .{});
    bus_pid = c.fork();
    if (bus_pid < 0) return fail("bus fork", .{});
    if (bus_pid == 0) {
        platform.dieWithParent();
        var arg_buf: [240]u8 = undefined;
        const arg = std.fmt.bufPrintSentinel(&arg_buf, "--address={s}", .{addr}, 0) catch c._exit(127);
        const argv = [_:null]?[*:0]const u8{ "dbus-daemon", "--session", "--nofork", "--nopidfile", arg.ptr, null };
        _ = c.execvp("dbus-daemon", @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    var bus_path_buf: [160]u8 = undefined;
    const bus_path = std.fmt.bufPrintSentinel(&bus_path_buf, "{s}/bus", .{rt}, 0) catch return fail("bus path", .{});
    var waited: u32 = 0;
    while (c.access(bus_path.ptr, c.F_OK) != 0) : (waited += 1) {
        if (waited > 100) return fail("the private bus never appeared", .{});
        _ = c.usleep(50_000);
    }
    if (!startService(addr)) return fail("the fake UDisks2 did not start", .{});

    // ── private daemon ────────────────────────────────────────────
    daemon_pid = c.fork();
    if (daemon_pid < 0) return fail("mux fork", .{});
    if (daemon_pid == 0) {
        platform.dieWithParent();
        const argv = [_:null]?[*:0]const u8{ bindir.path(.@"sketerm-mux"), "--broker", null };
        _ = c.execv(bindir.path(.@"sketerm-mux"), @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    var sock_buf: [256]u8 = undefined;
    const mux_sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/sketerm/mux.sock", .{rt}, 0) catch return fail("sock path", .{});
    waited = 0;
    while (c.access(mux_sock.ptr, c.F_OK) != 0) : (waited += 1) {
        if (waited > 100) return fail("private mux socket never appeared", .{});
        _ = c.usleep(50_000);
    }
    g_mux_sock = mux_sock;

    // ── display session + viewer (BEFORE the GUI) ─────────────────
    var wl_z: [4096:0]u8 = undefined;
    {
        const r = smokecli.runDisplayCli(allocator, &.{ "create", "--name", SESSION, "--ttl", TTL, "--size", "1400x900", "--json", "--socket", mux_sock });
        defer allocator.free(r.out);
        if (r.code != 0) return fail("display create failed", .{});
        display_ready = true;
        var parsed = std.json.parseFromSlice(smokecli.CreateReply, allocator, r.out, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return fail("display create JSON", .{});
        defer parsed.deinit();
        const wl = parsed.value.environment.WAYLAND_DISPLAY;
        if (wl.len == 0 or wl[0] != '/') return fail("no absolute WAYLAND_DISPLAY", .{});
        _ = std.fmt.bufPrintSentinel(&wl_z, "{s}", .{wl}, 0) catch return fail("WAYLAND_DISPLAY too long", .{});
    }
    drive = appdrive.App.attachExisting(allocator, SESSION, null, mux_sock, null) catch
        return fail("could not attach a viewer", .{});
    const app = drive.?;

    // ── the GUI ───────────────────────────────────────────────────
    child_pid = c.fork();
    if (child_pid < 0) return fail("fork", .{});
    if (child_pid == 0) {
        platform.dieWithParent();
        _ = c.setenv("SKETERM_APP_ID", "dev.sker.sketerm.drivesmoke", 1);
        _ = c.setenv("WAYLAND_DISPLAY", &wl_z, 1);
        _ = c.setenv("GDK_BACKEND", "wayland", 1);
        _ = unsetEnv("DISPLAY");
        _ = c.setenv("LIBGL_ALWAYS_SOFTWARE", "1", 1);
        _ = c.setenv("GTK_A11Y", "none", 1);
        _ = c.setenv("SKETERM_WELCOME", "0", 1);
        _ = c.setenv("SKETERM_VERIFY_TREE", "1", 1);
        _ = c.setenv("DBUS_SYSTEM_BUS_ADDRESS", addr.ptr, 1);
        _ = c.setenv("SKETERM_MOUNT_TABLE", table.ptr, 1);
        const argv = [_:null]?[*:0]const u8{ bindir.path(.sketerm), null };
        _ = c.execv(bindir.path(.sketerm), @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    if (!app.waitFirstWindow(60_000)) return fail("the GUI never committed a window", .{});
    for (app.windows.items) |w| if (!w.popup and w.w > 0) {
        g_win = w.id;
        break;
    };
    if (g_win == 0) return fail("no toplevel window", .{});
    var gui_buf: [256]u8 = undefined;
    g_gui_sock = std.fmt.bufPrintSentinel(&gui_buf, "{s}/sketerm/{d}.sock", .{ rt, child_pid }, 0) catch return fail("GUI socket path", .{});
    const t0 = clock.nowMs();
    while (true) {
        pumpFor(app, 200);
        if (ctlsock.roundtrip(allocator, app, g_gui_sock, "{\"cmd\":\"list\"}\n")) |r| {
            defer allocator.free(r);
            if (std.mem.indexOf(u8, r, "\"ok\":true") != null) break;
        }
        if (clock.nowMs() - t0 > 30_000) return fail("the GUI control socket never answered", .{});
    }
    app.resizeWindow(g_win, 1100, 760) catch return fail("sizing the window", .{});
    pumpFor(app, 1000);
    {
        var req_buf: [256]u8 = undefined;
        const req = std.fmt.bufPrint(&req_buf, "{{\"cmd\":\"browser-here\",\"pane\":1,\"data\":\"{s}\"}}\n", .{archive}) catch return fail("browser-here format", .{});
        const r = ctlsock.roundtrip(allocator, app, g_gui_sock, req) orelse return fail("browser-here roundtrip", .{});
        defer allocator.free(r);
        if (std.mem.indexOf(u8, r, "\"ok\":true") == null) return fail("browser-here refused: {s}", .{r});
    }
    // Clicks need a view that has been drawn.
    pumpFor(app, 2500);

    // ── 1. what is there without a stick ──────────────────────────
    if (!waitFor(app, "the data disk and the network share are listed", &is.listed)) return fail("the Devices section", .{});
    if (row(places(app), "SYSTEM") != null) return fail("the system disk got a row next to File System", .{});
    if (row(places(app), "ARCHIVE").?.eject_x != 0) return fail("an internal disk offers to be unplugged", .{});

    // ── 2. plugged in: there without touching anything ────────────
    plug(false);
    if (!waitFor(app, "a plugged-in stick appears", &is.stickOffered)) return fail("a stick did not appear", .{});
    pumpFor(app, 300);
    savePng(app, "1-plugged");

    // ── 3. one click mounts and opens it ──────────────────────────
    if (!clickPlace(app, "HOLIDAY", false)) return fail("clicking the stick", .{});
    if (!waitFor(app, "one click mounts and opens it", &is.stickOpen)) return fail("the stick did not open", .{});
    if (!callsAre("Mount sda1;")) return fail("mounting", .{});
    pumpFor(app, 1500);
    savePng(app, "2-open");

    // ── 4. in use: it says so and stays ───────────────────────────
    fake.in_use = true;
    if (!clickPlace(app, "HOLIDAY", true)) return fail("clicking eject", .{});
    if (!waitFor(app, "a stick in use says so and stays", &is.stickInUse)) return fail("a refused eject", .{});
    fake.in_use = false;

    // ── 5. eject: waits for the writes, then powers off ───────────
    fake.calls.clearRetainingCapacity();
    fake.slow = true;
    if (!clickPlace(app, "HOLIDAY", true)) return fail("clicking eject again", .{});
    if (!waitFor(app, "it shows that writes are still going out", &is.stickBusy)) return fail("a slow eject", .{});
    pumpFor(app, 1500);
    savePng(app, "3-ejecting");
    if (!callsAre("Unmount sda1;")) return fail("it was powered off before its writes were done", .{});
    fake.slow = false;
    const held = fake.held orelse return fail("no Unmount is waiting", .{});
    fake.held = null;
    unmounted(held);
    if (!waitFor(app, "ejected: the row is gone, the tab is home", &is.stickGone)) return fail("the eject", .{});
    if (!callsAre("Unmount sda1;PowerOff stick;")) return fail("ejecting", .{});
    pumpFor(app, 1000);
    savePng(app, "4-ejected");

    // ── 6. pulled out without asking ──────────────────────────────
    plug(false);
    if (!waitFor(app, "plugged in again", &is.stickOffered)) return fail("a second plug", .{});
    unplug();
    if (!waitFor(app, "pulled out: the row goes too", &is.stickPulled)) return fail("a pulled stick stayed", .{});

    // ── 7. an encrypted stick ─────────────────────────────────────
    plug(true);
    if (!waitFor(app, "an encrypted stick appears", &is.lockedOffered)) return fail("an encrypted stick did not appear", .{});
    if (!clickPlace(app, LOCKED_NAME, false)) return fail("clicking the encrypted stick", .{});
    const first = waitPrompt(app, 0);
    if (first == 0) return fail("no passphrase window", .{});
    pumpFor(app, 500);
    saveWin(app, first, "5-passphrase");
    app.typeText(first, "wrong") catch return fail("typing a passphrase", .{});
    app.pressKey(first, "Return") catch return fail("Return", .{});
    if (!waitFor(app, "a wrong passphrase says so", &is.refusedPassphrase)) return fail("a wrong passphrase", .{});
    const second = waitPrompt(app, first);
    if (second == 0) return fail("it did not ask again", .{});
    pumpFor(app, 500);
    app.typeText(second, PASSPHRASE) catch return fail("typing the passphrase", .{});
    app.pressKey(second, "Return") catch return fail("Return", .{});
    if (!waitFor(app, "the right one unlocks, mounts and opens it", &is.secretsOpen)) return fail("unlocking", .{});
    pumpFor(app, 1500);
    savePng(app, "6-unlocked");
    fake.calls.clearRetainingCapacity();
    if (!clickPlace(app, "SECRETS", true)) return fail("clicking eject on the unlocked stick", .{});
    if (!waitFor(app, "ejecting it locks it first", &is.secretsGone)) return fail("ejecting an encrypted stick", .{});
    if (!callsAre("Unmount dm_2d9;Lock sda1;PowerOff stick;")) return fail("ejecting an encrypted stick", .{});

    // ── 8. the service, then the whole bus, goes away ─────────────
    c.g_bus_unown_name(fake.name_id);
    if (!waitFor(app, "without UDisks2 the mount table still lists the share", &is.serviceGone)) return fail("losing UDisks2", .{});
    ownName();
    if (!waitFor(app, "and it comes back with the service", &is.listed)) return fail("UDisks2 coming back", .{});
    reap(&bus_pid, c.SIGTERM);
    if (!waitFor(app, "a dead system bus leaves the terminal running", &is.serviceGone)) return fail("losing the system bus", .{});
    // GIO's default is to end the process a moment after that.
    pumpFor(app, 1000);
    if (!is.serviceGone(places(app))) return fail("the terminal went down with the system bus", .{});

    say("PASS: sticks appear, open, eject and unlock from the sidebar", .{});
    teardown();
    return 0;
}
