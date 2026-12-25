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
const rig = @import("smoke/guirig.zig");
const c = @import("c.zig").c;
const clock = @import("util/clock.zig");
const unsetEnv = @import("util/env.zig").unset;

pub fn main(init: std.process.Init.Minimal) !u8 {
    return rig.main(init, "drives", run);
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
        self.calls.appendSlice(rig.arena, method) catch return;
        self.calls.append(rig.arena, ' ') catch return;
        self.calls.appendSlice(rig.arena, std.fs.path.basename(path)) catch return;
        self.calls.append(rig.arena, ';') catch return;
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
        rig.say("bad variant: {s}", .{std.mem.span(@as([*:0]const u8, @ptrCast(err.*.message)))});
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
        rig.say("bus: {s}", .{std.mem.span(@as([*:0]const u8, @ptrCast(err.*.message)))});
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

/// The sidebar as it is now.
fn places() Places {
    const r = rig.ask(struct { places: Places = .{} }, .{ .cmd = "browser-places", .pane = 1 }) orelse return .{};
    return r.places;
}

fn row(p: Places, label: []const u8) ?Place {
    for (p.rows) |r| if (std.mem.eql(u8, r.label, label)) return r;
    return null;
}

/// Wait until `ok(sidebar)` holds.
fn reaches(what: []const u8, ok: *const fn (Places) bool) !void {
    const t0 = clock.nowMs();
    var wait = rig.within(10_000);
    while (wait.more()) if (ok(places())) return rig.say("{s} ({d} ms)", .{ what, clock.nowMs() - t0 });
    rig.say("the sidebar: {s}", .{rig.answer});
    return rig.fail("never happened: {s} (calls \"{s}\")", .{ what, fake.calls.items });
}

/// Click a row, or its eject button, once it is laid out: a row rebuilt a
/// moment ago has no place yet.
fn click(label: []const u8, eject: bool) !void {
    var wait = rig.within(10_000);
    while (wait.more()) {
        const r = row(places(), label) orelse continue;
        const x, const y = if (eject) .{ r.eject_x, r.eject_y } else .{ r.x, r.y };
        if (x != 0) return rig.app.click(rig.win, x, y, 1);
    }
    return rig.fail("{s} has no {s} to click", .{ label, if (eject) "eject button" else "row" });
}

fn called(want: []const u8) !void {
    if (!std.mem.eql(u8, fake.calls.items, want)) return rig.fail("calls were \"{s}\", wanted \"{s}\"", .{ fake.calls.items, want });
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

/// Type into the passphrase window that came after `than`. @return that window.
fn passphrase(than: u32, text: []const u8) !u32 {
    var wait = rig.within(10_000);
    const window = while (wait.more()) {
        if (rig.newWindow(than)) |w| break w;
    } else return rig.fail("no passphrase window", .{});
    rig.settle();
    rig.shotOf(window, "5-passphrase", .{});
    try rig.app.typeText(window, text);
    try rig.app.pressKey(window, "Return");
    return window;
}

fn run() !void {
    if (c.system("command -v dbus-daemon >/dev/null 2>&1") != 0) return rig.skip("dbus-daemon is not installed");
    _ = c.setenv("HOME", try rig.folder("home"), 1);
    _ = unsetEnv("XDG_DATA_HOME");
    fake.disk_dir = try rig.folder("archive");
    fake.stick_dir = try rig.folder("stick");
    _ = try rig.file("stick/holiday photo.txt", "beach\n");
    _ = try rig.file("sketerm/places.json", "{\"sidebar_open\":true}");
    const table = try rig.file("mounts", "/dev/root / btrfs rw 0 0\n//nas/share /mnt/nas/share cifs rw 0 0\n");

    const addr = try std.fmt.allocPrintSentinel(rig.arena, "unix:path={s}/bus", .{rig.dir}, 0);
    const bus = try rig.spawn(&.{ "dbus-daemon", "--session", "--nofork", "--nopidfile", try std.fmt.allocPrintSentinel(rig.arena, "--address={s}", .{addr}, 0) }, &.{});
    try rig.waitFile(rig.path("bus", .{}), "the private bus");
    if (!startService(addr)) return rig.fail("the fake UDisks2 did not start", .{});

    try rig.open("1400x900");
    try rig.start(.{ .env = &.{ .{ "DBUS_SYSTEM_BUS_ADDRESS", addr }, .{ "SKETERM_MOUNT_TABLE", table } } });
    try rig.resize(1100, 760);
    try rig.tell(.{ .cmd = "browser-here", .pane = 1, .data = fake.disk_dir });
    // Clicks need a view that has been drawn.
    rig.settle();

    // ── 1. what is there without a stick ──────────────────────────
    try reaches("the data disk and the network share are listed", &is.listed);
    if (row(places(), "SYSTEM") != null) return rig.fail("the system disk got a row next to File System", .{});
    if (row(places(), "ARCHIVE").?.eject_x != 0) return rig.fail("an internal disk offers to be unplugged", .{});

    // ── 2. plugged in: there without touching anything ────────────
    plug(false);
    try reaches("a plugged-in stick appears", &is.stickOffered);
    rig.settle();
    rig.shot("1-plugged", .{});

    // ── 3. one click mounts and opens it ──────────────────────────
    try click("HOLIDAY", false);
    try reaches("one click mounts and opens it", &is.stickOpen);
    try called("Mount sda1;");
    rig.settle();
    rig.shot("2-open", .{});

    // ── 4. in use: it says so and stays ───────────────────────────
    fake.in_use = true;
    try click("HOLIDAY", true);
    try reaches("a stick in use says so and stays", &is.stickInUse);
    fake.in_use = false;

    // ── 5. eject: waits for the writes, then powers off ───────────
    fake.calls.clearRetainingCapacity();
    fake.slow = true;
    try click("HOLIDAY", true);
    try reaches("it shows that writes are still going out", &is.stickBusy);
    // Time enough for a call that must not come.
    rig.pump(1500);
    rig.shot("3-ejecting", .{});
    try called("Unmount sda1;");
    fake.slow = false;
    const held = fake.held orelse return rig.fail("no Unmount is waiting", .{});
    fake.held = null;
    unmounted(held);
    try reaches("ejected: the row is gone, the tab is home", &is.stickGone);
    try called("Unmount sda1;PowerOff stick;");
    rig.settle();
    rig.shot("4-ejected", .{});

    // ── 6. pulled out without asking ──────────────────────────────
    plug(false);
    try reaches("plugged in again", &is.stickOffered);
    unplug();
    try reaches("pulled out: the row goes too", &is.stickPulled);

    // ── 7. an encrypted stick ─────────────────────────────────────
    plug(true);
    try reaches("an encrypted stick appears", &is.lockedOffered);
    try click(LOCKED_NAME, false);
    const first = try passphrase(rig.win, "wrong");
    try reaches("a wrong passphrase says so", &is.refusedPassphrase);
    _ = try passphrase(first, PASSPHRASE);
    try reaches("the right one unlocks, mounts and opens it", &is.secretsOpen);
    rig.settle();
    rig.shot("6-unlocked", .{});
    fake.calls.clearRetainingCapacity();
    try click("SECRETS", true);
    try reaches("ejecting it locks it first", &is.secretsGone);
    try called("Unmount dm_2d9;Lock sda1;PowerOff stick;");

    // ── 8. the service, then the whole bus, goes away ─────────────
    c.g_bus_unown_name(fake.name_id);
    try reaches("without UDisks2 the mount table still lists the share", &is.serviceGone);
    ownName();
    try reaches("and it comes back with the service", &is.listed);
    rig.stop(bus);
    try reaches("a dead system bus leaves the terminal running", &is.serviceGone);
    // GIO's default is to end the process a moment after that.
    rig.pump(1000);
    if (!is.serviceGone(places())) return rig.fail("the terminal went down with the system bus", .{});
    rig.say("PASS: sticks appear, open, eject and unlock from the sidebar", .{});
}
