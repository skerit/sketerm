//! The drives of this machine, live: UDisks2 over the system bus plus the
//! mount table, turned into rows by `filebrowser/drives.zig`.
//!
//! One watch for the process, on the GTK thread, started by the first
//! sidebar that shows the Devices section and stopped with the last file
//! view. Nothing here blocks: every bus call is asynchronous, because
//! mounting can wait for a password dialog and unmounting for a slow
//! stick to take its last writes.
//!
//! Callbacks carry `generation`, never a pointer into the watch: a reply
//! that arrives after `stop` finds another number and goes away. A mount
//! or an eject in progress (`Op`) owns all it needs and runs to its end
//! regardless, since half an eject is not a state to leave a stick in.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const drives = @import("../filebrowser/drives.zig");
const mounts = @import("../util/mounts.zig");

pub const Row = drives.Row;

const SERVICE = "org.freedesktop.UDisks2";
const ROOT_PATH = "/org/freedesktop/UDisks2";
const JOBS_PATH = ROOT_PATH ++ "/jobs/";
const IFACE_BLOCK = SERVICE ++ ".Block";
const IFACE_FILESYSTEM = SERVICE ++ ".Filesystem";
const IFACE_ENCRYPTED = SERVICE ++ ".Encrypted";
const IFACE_DRIVE = SERVICE ++ ".Drive";
const OBJECT_MANAGER = "org.freedesktop.DBus.ObjectManager";
const PROPERTIES = "org.freedesktop.DBus.Properties";

/// Who asked for a mount or an eject, handed back with the outcome. Plain
/// numbers: the view and the tab may both be gone by then, and only their
/// owner can tell (`places.zig`).
pub const Asker = struct {
    view: u64 = 0,
    tab: usize = 0,
    navigation: u64 = 0,
    new_tab: bool = false,
};

pub const Outcome = union(enum) {
    /// Mounted here, by this call or one before it.
    mounted: []const u8,
    /// Unmounted, and `gone` when the drive was switched off or ejected
    /// too. `mountpoints` no longer lead anywhere.
    released: struct { gone: bool, mountpoints: []const []const u8 },
    /// The passphrase does not open it.
    wrong_passphrase,
    /// Why not, in words.
    failed: []const u8,
};

/// Called on the GTK thread. The slices live until it returns.
pub const Done = *const fn (asker: Asker, block: []const u8, name: []const u8, outcome: Outcome) void;

/// What UDisks2 last reported.
const Model = struct {
    arena: std.heap.ArenaAllocator,
    blocks: []const drives.Block = &.{},
    drives: []const drives.Drive = &.{},
};

const Watch = struct {
    allocator: std.mem.Allocator,
    on_change: *const fn () void,
    cancel: *c.GCancellable,
    conn: ?*c.GDBusConnection = null,
    name_watch: c.guint = 0,
    subs: [2]c.guint = .{ 0, 0 },
    mounts_fd: c_int = -1,
    mounts_source: c.guint = 0,
    /// Null while UDisks2 has not answered, or when it is not there.
    model: ?Model = null,
    /// It has answered or is known to be absent. Until then `/dev` mounts
    /// are left out, or they would flash up under their other names.
    settled: bool = false,
    /// A GetManagedObjects is under way; `stale` asks for another after.
    fetching: bool = false,
    stale: bool = false,
    rows_arena: std.heap.ArenaAllocator,
    rows: []const Row = &.{},
    /// Object paths of the blocks a mount or an eject is working on.
    busy: std.ArrayList([]u8) = .empty,
};

var watch: ?Watch = null;
var generation: usize = 0;

fn token() c.gpointer {
    return @ptrFromInt(generation);
}

/// The running watch, when `user` is the token of this one.
fn current(user: ?*anyopaque) ?*Watch {
    if (@intFromPtr(user) != generation) return null;
    return if (watch) |*w| w else null;
}

/// Watch the drives; a second call while running does nothing.
/// `on_change` runs whenever `rows` or `isBusy` answers differently,
/// always from the main loop and never from inside a call made here.
pub fn start(allocator: std.mem.Allocator, on_change: *const fn () void) void {
    if (watch != null) return;
    const cancel = c.g_cancellable_new() orelse return;
    generation += 1;
    watch = .{
        .allocator = allocator,
        .on_change = on_change,
        .cancel = cancel,
        .rows_arena = .init(allocator),
    };
    const w = &watch.?;
    if (comptime builtin.os.tag == .linux) {
        // The kernel flags a change of the table as POLLPRI|POLLERR on an
        // open descriptor of it, once per change.
        w.mounts_fd = c.open("/proc/self/mounts", c.O_RDONLY | c.O_CLOEXEC);
        if (w.mounts_fd >= 0)
            w.mounts_source = c.g_unix_fd_add(w.mounts_fd, c.G_IO_PRI | c.G_IO_ERR, @ptrCast(&onMountTable), token());
        c.g_bus_get(c.G_BUS_TYPE_SYSTEM, w.cancel, @ptrCast(&onBus), token());
    } else w.settled = true;
    _ = recompute(w);
}

pub fn stop() void {
    const w = if (watch) |*w| w else return;
    generation += 1;
    c.g_cancellable_cancel(w.cancel);
    c.g_object_unref(@ptrCast(w.cancel));
    if (w.mounts_source != 0) _ = c.g_source_remove(w.mounts_source);
    if (w.mounts_fd >= 0) _ = c.close(w.mounts_fd);
    if (w.name_watch != 0) c.g_bus_unwatch_name(w.name_watch);
    if (w.conn) |conn| {
        for (w.subs) |id| if (id != 0) c.g_dbus_connection_signal_unsubscribe(conn, id);
        c.g_object_unref(@ptrCast(conn));
    }
    if (w.model) |*m| m.arena.deinit();
    w.rows_arena.deinit();
    for (w.busy.items) |b| w.allocator.free(b);
    w.busy.deinit(w.allocator);
    watch = null;
}

/// The rows of the section, borrowed until the next `on_change`.
pub fn rows() []const Row {
    return if (watch) |w| w.rows else &.{};
}

pub fn rowFor(block: []const u8) ?Row {
    if (block.len == 0) return null;
    for (rows()) |r| if (std.mem.eql(u8, r.block, block)) return r;
    return null;
}

/// A mount or an eject of `block` is under way.
pub fn isBusy(block: []const u8) bool {
    const w = watch orelse return false;
    for (w.busy.items) |b| if (std.mem.eql(u8, b, block)) return true;
    return false;
}

/// Rebuild the rows; true when they differ from the ones shown.
fn recompute(w: *Watch) bool {
    var arena = std.heap.ArenaAllocator.init(w.allocator);
    const next = build(w, arena.allocator()) catch {
        arena.deinit();
        return false;
    };
    if (drives.sameRows(w.rows, next)) {
        arena.deinit();
        return false;
    }
    w.rows_arena.deinit();
    w.rows_arena = arena;
    w.rows = next;
    return true;
}

fn build(w: *Watch, arena: std.mem.Allocator) ![]const Row {
    var out: std.ArrayList(Row) = .empty;
    if (w.model) |m| try out.appendSlice(arena, try drives.blockRows(arena, m.blocks, m.drives));
    var table: drives.MountRows = .{ .arena = arena, .disks = w.settled and w.model == null };
    mounts.forEach(&table);
    try out.appendSlice(arena, table.finish());
    return out.items[0..@min(out.items.len, drives.MAX_ROWS)];
}

fn refresh(w: *Watch) void {
    if (recompute(w)) w.on_change();
}

fn onMountTable(_: c_int, _: c.GIOCondition, user: ?*anyopaque) callconv(.c) c.gboolean {
    const w = current(user) orelse return 0;
    refresh(w);
    return 1;
}

fn onBus(_: [*c]c.GObject, res: ?*c.GAsyncResult, user: ?*anyopaque) callconv(.c) void {
    var err: [*c]c.GError = null;
    const conn = c.g_bus_get_finish(res, &err) orelse {
        if (err != null) c.g_error_free(err);
        if (current(user)) |w| {
            w.settled = true;
            refresh(w);
        }
        return;
    };
    // GIO ends the PROCESS when a bus connection from g_bus_get closes,
    // unless told otherwise. A restart of the system bus must not take
    // every terminal with it.
    c.g_dbus_connection_set_exit_on_close(conn, 0);
    const w = current(user) orelse {
        c.g_object_unref(@ptrCast(conn));
        return;
    };
    w.conn = conn;
    w.subs[0] = c.g_dbus_connection_signal_subscribe(conn, SERVICE, OBJECT_MANAGER, null, ROOT_PATH, null, c.G_DBUS_SIGNAL_FLAGS_NONE, @ptrCast(&onObjects), token(), null);
    w.subs[1] = c.g_dbus_connection_signal_subscribe(conn, SERVICE, PROPERTIES, "PropertiesChanged", null, null, c.G_DBUS_SIGNAL_FLAGS_NONE, @ptrCast(&onProperties), token(), null);
    w.name_watch = c.g_bus_watch_name_on_connection(conn, SERVICE, c.G_BUS_NAME_WATCHER_FLAGS_AUTO_START, @ptrCast(&onAppeared), @ptrCast(&onVanished), token(), null);
}

fn onAppeared(_: ?*c.GDBusConnection, _: [*c]const c.gchar, _: [*c]const c.gchar, user: ?*anyopaque) callconv(.c) void {
    if (current(user)) |w| fetch(w);
}

fn onVanished(_: ?*c.GDBusConnection, _: [*c]const c.gchar, user: ?*anyopaque) callconv(.c) void {
    const w = current(user) orelse return;
    if (w.model) |*m| m.arena.deinit();
    w.model = null;
    w.settled = true;
    refresh(w);
}

fn onObjects(_: ?*c.GDBusConnection, _: [*c]const c.gchar, _: [*c]const c.gchar, _: [*c]const c.gchar, _: [*c]const c.gchar, params: ?*c.GVariant, user: ?*anyopaque) callconv(.c) void {
    const w = current(user) orelse return;
    const path = c.g_variant_get_child_value(params, 0) orelse return;
    defer c.g_variant_unref(path);
    // A job object comes and goes with every operation and says nothing
    // about the drives.
    if (std.mem.startsWith(u8, strOf(path), JOBS_PATH)) return;
    fetch(w);
}

fn onProperties(_: ?*c.GDBusConnection, _: [*c]const c.gchar, _: [*c]const c.gchar, _: [*c]const c.gchar, _: [*c]const c.gchar, params: ?*c.GVariant, user: ?*anyopaque) callconv(.c) void {
    const w = current(user) orelse return;
    const iface = c.g_variant_get_child_value(params, 0) orelse return;
    defer c.g_variant_unref(iface);
    for ([_][]const u8{ IFACE_BLOCK, IFACE_FILESYSTEM, IFACE_ENCRYPTED, IFACE_DRIVE }) |known| {
        if (std.mem.eql(u8, strOf(iface), known)) return fetch(w);
    }
}

/// Ask for everything again. One question at a time: a burst of signals
/// while one is under way costs a single further one.
fn fetch(w: *Watch) void {
    if (w.fetching) {
        w.stale = true;
        return;
    }
    const conn = w.conn orelse return;
    w.fetching = true;
    c.g_dbus_connection_call(conn, SERVICE, ROOT_PATH, OBJECT_MANAGER, "GetManagedObjects", null, c.G_VARIANT_TYPE("(a{oa{sa{sv}}})"), c.G_DBUS_CALL_FLAGS_NONE, -1, w.cancel, @ptrCast(&onManaged), token());
}

fn onManaged(source: [*c]c.GObject, res: ?*c.GAsyncResult, user: ?*anyopaque) callconv(.c) void {
    var err: [*c]c.GError = null;
    const reply = c.g_dbus_connection_call_finish(@ptrCast(source), res, &err);
    defer if (reply != null) c.g_variant_unref(reply);
    if (err != null) c.g_error_free(err);
    const w = current(user) orelse return;
    w.fetching = false;
    if (reply != null) {
        if (parse(w.allocator, reply)) |next| {
            if (w.model) |*m| m.arena.deinit();
            w.model = next;
        } else |_| {}
    }
    w.settled = true;
    if (w.stale) {
        w.stale = false;
        fetch(w);
    }
    refresh(w);
}

fn strOf(v: ?*c.GVariant) []const u8 {
    var len: c.gsize = 0;
    const p = c.g_variant_get_string(v, &len);
    if (p == null) return "";
    return p[0..len];
}

const Dict = struct {
    v: ?*c.GVariant,
    arena: std.mem.Allocator,

    fn string(self: Dict, key: [*:0]const u8, kind: [*:0]const u8) ![]const u8 {
        const v = c.g_variant_lookup_value(self.v, key, c.G_VARIANT_TYPE(kind)) orelse return "";
        defer c.g_variant_unref(v);
        return self.arena.dupe(u8, strOf(v));
    }

    fn boolean(self: Dict, key: [*:0]const u8) bool {
        const v = c.g_variant_lookup_value(self.v, key, c.G_VARIANT_TYPE("b")) orelse return false;
        defer c.g_variant_unref(v);
        return c.g_variant_get_boolean(v) != 0;
    }

    fn number(self: Dict, key: [*:0]const u8) u64 {
        const v = c.g_variant_lookup_value(self.v, key, c.G_VARIANT_TYPE("t")) orelse return 0;
        defer c.g_variant_unref(v);
        return c.g_variant_get_uint64(v);
    }

    /// An array of NUL-terminated byte strings (UDisks2 paths are not
    /// necessarily UTF-8, so D-Bus strings cannot carry them).
    fn paths(self: Dict, key: [*:0]const u8) ![]const []const u8 {
        const v = c.g_variant_lookup_value(self.v, key, c.G_VARIANT_TYPE("aay")) orelse return &.{};
        defer c.g_variant_unref(v);
        const n = c.g_variant_n_children(v);
        const out = try self.arena.alloc([]const u8, n);
        for (out, 0..) |*slot, i| {
            const one = c.g_variant_get_child_value(v, i);
            defer c.g_variant_unref(one);
            slot.* = try self.arena.dupe(u8, std.mem.span(c.g_variant_get_bytestring(one)));
        }
        return out;
    }
};

fn parse(allocator: std.mem.Allocator, reply: ?*c.GVariant) !Model {
    var model: Model = .{ .arena = .init(allocator) };
    errdefer model.arena.deinit();
    const a = model.arena.allocator();
    var blocks: std.ArrayList(drives.Block) = .empty;
    var found: std.ArrayList(drives.Drive) = .empty;
    const objects = c.g_variant_get_child_value(reply, 0);
    defer c.g_variant_unref(objects);
    for (0..c.g_variant_n_children(objects)) |i| {
        const entry = c.g_variant_get_child_value(objects, i);
        defer c.g_variant_unref(entry);
        const path_v = c.g_variant_get_child_value(entry, 0);
        defer c.g_variant_unref(path_v);
        const ifaces = c.g_variant_get_child_value(entry, 1);
        defer c.g_variant_unref(ifaces);
        const path = strOf(path_v);
        if (interfaceOf(ifaces, IFACE_BLOCK)) |v| {
            defer c.g_variant_unref(v);
            const d: Dict = .{ .v = v, .arena = a };
            var block: drives.Block = .{
                .path = try a.dupe(u8, path),
                .drive = try d.string("Drive", "o"),
                .crypto_backing = try d.string("CryptoBackingDevice", "o"),
                .label = try d.string("IdLabel", "s"),
                .hint_name = try d.string("HintName", "s"),
                .size = d.number("Size"),
                .ignore = d.boolean("HintIgnore"),
            };
            if (interfaceOf(ifaces, IFACE_FILESYSTEM)) |f| {
                defer c.g_variant_unref(f);
                block.filesystem = true;
                block.mountpoints = try (Dict{ .v = f, .arena = a }).paths("MountPoints");
            }
            if (interfaceOf(ifaces, IFACE_ENCRYPTED)) |e| {
                defer c.g_variant_unref(e);
                block.encrypted = true;
                block.cleartext = try (Dict{ .v = e, .arena = a }).string("CleartextDevice", "o");
            }
            try blocks.append(a, block);
        }
        if (interfaceOf(ifaces, IFACE_DRIVE)) |v| {
            defer c.g_variant_unref(v);
            const d: Dict = .{ .v = v, .arena = a };
            try found.append(a, .{
                .path = try a.dupe(u8, path),
                .vendor = try d.string("Vendor", "s"),
                .model = try d.string("Model", "s"),
                .bus = try d.string("ConnectionBus", "s"),
                .media = try d.string("Media", "s"),
                .removable = d.boolean("Removable"),
                .media_removable = d.boolean("MediaRemovable"),
                .ejectable = d.boolean("Ejectable"),
                .can_power_off = d.boolean("CanPowerOff"),
                .optical = d.boolean("Optical"),
            });
        }
    }
    model.blocks = blocks.items;
    model.drives = found.items;
    return model;
}

fn interfaceOf(ifaces: ?*c.GVariant, name: [*:0]const u8) ?*c.GVariant {
    return c.g_variant_lookup_value(ifaces, name, c.G_VARIANT_TYPE("a{sv}"));
}

// ── mounting and ejecting ───────────────────────────────────────

/// One mount or eject, from the click to its outcome. It owns its
/// strings and its own reference to the bus.
const Op = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    conn: *c.GDBusConnection,
    asker: Asker,
    done: Done,
    /// The row's block, which `isBusy` answers for.
    block: []const u8,
    name: []const u8,
    /// The object the call under way went to.
    object: [:0]const u8 = "",
    stage: enum { unlock, mount, eject } = .mount,
    /// Mounting a volume that was unlocked a moment ago: its filesystem
    /// may take a moment to be recognized.
    retries: u8 = 0,
    steps: []const drives.Step = &.{},
    step: usize = 0,
    mountpoints: []const []const u8 = &.{},

    fn begin(row: Row, asker: Asker, done: Done) ?*Op {
        const w = if (watch) |*w| w else return null;
        const conn = w.conn orelse return null;
        if (isBusy(row.block)) return null;
        const self = w.allocator.create(Op) catch return null;
        self.* = .{
            .allocator = w.allocator,
            .arena = .init(w.allocator),
            .conn = conn,
            .asker = asker,
            .done = done,
            .block = "",
            .name = "",
        };
        const a = self.arena.allocator();
        self.block = a.dupe(u8, row.block) catch return self.abandon();
        self.name = a.dupe(u8, row.name) catch return self.abandon();
        const mark = w.allocator.dupe(u8, row.block) catch return self.abandon();
        w.busy.append(w.allocator, mark) catch {
            w.allocator.free(mark);
            return self.abandon();
        };
        _ = c.g_object_ref(@ptrCast(conn));
        return self;
    }

    fn abandon(self: *Op) ?*Op {
        self.arena.deinit();
        self.allocator.destroy(self);
        return null;
    }

    /// Report and free. The rows are redrawn afterwards, without the
    /// spinner: an outcome that navigates must find them unchanged.
    fn finish(self: *Op, outcome: Outcome) void {
        if (watch) |*w| {
            for (w.busy.items, 0..) |b, i| {
                if (!std.mem.eql(u8, b, self.block)) continue;
                w.allocator.free(b);
                _ = w.busy.orderedRemove(i);
                break;
            }
        }
        self.done(self.asker, self.block, self.name, outcome);
        c.g_object_unref(@ptrCast(self.conn));
        self.arena.deinit();
        self.allocator.destroy(self);
        changed();
    }

    fn call(self: *Op, object: []const u8, interface: [*:0]const u8, method: [*:0]const u8, params: ?*c.GVariant, reply: ?[*:0]const u8) void {
        self.object = self.arena.allocator().dupeSentinel(u8, object, 0) catch {
            c.g_variant_unref(c.g_variant_ref_sink(params));
            return self.finish(.{ .failed = "out of memory" });
        };
        // No timeout: the call waits for the user's password, or for a
        // slow stick to take what is still in memory.
        c.g_dbus_connection_call(
            self.conn,
            SERVICE,
            self.object.ptr,
            interface,
            method,
            params,
            if (reply) |r| c.G_VARIANT_TYPE(r) else null,
            c.G_DBUS_CALL_FLAGS_ALLOW_INTERACTIVE_AUTHORIZATION,
            std.math.maxInt(c_int),
            null,
            @ptrCast(&onReply),
            @ptrCast(self),
        );
    }

    fn mount(self: *Op, object: []const u8) void {
        self.stage = .mount;
        self.call(object, IFACE_FILESYSTEM, "Mount", noOptions(), "(s)");
    }

    /// The next step of an eject, or its end.
    fn advance(self: *Op) void {
        self.stage = .eject;
        if (self.step >= self.steps.len) {
            const last = if (self.steps.len > 0) self.steps[self.steps.len - 1].verb else .unmount;
            return self.released(last == .eject or last == .power_off);
        }
        const s = self.steps[self.step];
        switch (s.verb) {
            .unmount => self.call(s.object, IFACE_FILESYSTEM, "Unmount", noOptions(), null),
            .lock => self.call(s.object, IFACE_ENCRYPTED, "Lock", noOptions(), null),
            .eject => self.call(s.object, IFACE_DRIVE, "Eject", noOptions(), null),
            .power_off => self.call(s.object, IFACE_DRIVE, "PowerOff", noOptions(), null),
        }
    }

    fn released(self: *Op, gone: bool) void {
        self.finish(.{ .released = .{ .gone = gone, .mountpoints = self.mountpoints } });
    }

    fn onReply(source: [*c]c.GObject, res: ?*c.GAsyncResult, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(Op, user);
        var err: [*c]c.GError = null;
        const reply = c.g_dbus_connection_call_finish(@ptrCast(source), res, &err);
        defer if (reply != null) c.g_variant_unref(reply);
        defer if (err != null) c.g_error_free(err);
        if (err != null) return self.refused(err);
        switch (self.stage) {
            .unlock => {
                const v = c.g_variant_get_child_value(reply, 0);
                defer c.g_variant_unref(v);
                self.retries = 10;
                self.mount(strOf(v));
            },
            .mount => {
                const v = c.g_variant_get_child_value(reply, 0);
                defer c.g_variant_unref(v);
                self.finish(.{ .mounted = strOf(v) });
            },
            .eject => {
                self.step += 1;
                self.advance();
            },
        }
    }

    fn refused(self: *Op, err: [*c]c.GError) void {
        const remote = c.g_dbus_error_get_remote_error(err);
        defer c.g_free(remote);
        const name = if (remote != null) std.mem.span(@as([*:0]const u8, @ptrCast(remote))) else "";
        _ = c.g_dbus_error_strip_remote_error(err);
        const message = std.mem.span(@as([*:0]const u8, @ptrCast(err.*.message)));
        const why = drives.errorPhrase(name) orelse message;
        switch (self.stage) {
            .unlock => {
                const wrong = std.mem.endsWith(u8, name, ".Failed") and
                    (std.mem.indexOf(u8, message, "assphrase") != null or std.mem.indexOf(u8, message, "not permitted") != null);
                self.finish(if (wrong) .wrong_passphrase else .{ .failed = why });
            },
            .mount => {
                // Not there yet, or never: unlocked, but not a filesystem.
                const unknown = std.mem.startsWith(u8, name, "org.freedesktop.DBus.Error.Unknown");
                if (unknown and self.retries > 0) {
                    self.retries -= 1;
                    _ = c.g_timeout_add(200, @ptrCast(&onRetry), @ptrCast(self));
                    return;
                }
                self.finish(.{ .failed = if (unknown) "it holds no filesystem" else why });
            },
            .eject => {
                const verb = self.steps[self.step].verb;
                if (verb != .unmount) return self.released(false);
                // Somebody else was faster.
                if (std.mem.endsWith(u8, name, ".NotMounted")) {
                    self.step += 1;
                    return self.advance();
                }
                self.finish(.{ .failed = why });
            },
        }
    }

    fn onRetry(user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(Op, user);
        self.mount(self.object);
        return 0;
    }
};

fn noOptions() ?*c.GVariant {
    var b: c.GVariantBuilder = undefined;
    c.g_variant_builder_init(&b, c.G_VARIANT_TYPE("a{sv}"));
    return c.g_variant_new("(a{sv})", &b);
}

/// Mount the volume in `row`. False when it cannot be tried (the drive
/// or the service is gone, or it is being worked on already).
pub fn mount(row: Row, asker: Asker, done: Done) bool {
    const op = Op.begin(row, asker, done) orelse return false;
    op.mount(op.block);
    changed();
    return true;
}

/// Unlock the container in `row` with `passphrase`, then mount it.
pub fn unlock(row: Row, passphrase: [:0]const u8, asker: Asker, done: Done) bool {
    const op = Op.begin(row, asker, done) orelse return false;
    op.stage = .unlock;
    var b: c.GVariantBuilder = undefined;
    c.g_variant_builder_init(&b, c.G_VARIANT_TYPE("a{sv}"));
    op.call(op.block, IFACE_ENCRYPTED, "Unlock", c.g_variant_new("(sa{sv})", passphrase.ptr, &b), "(o)");
    changed();
    return true;
}

/// Undo everything mounted from the drive behind `row`, then switch it
/// off when it can be unplugged.
pub fn eject(row: Row, asker: Asker, done: Done) bool {
    const op = Op.begin(row, asker, done) orelse return false;
    plan(op) catch {
        op.finish(.{ .failed = "out of memory" });
        return true;
    };
    op.advance();
    changed();
    return true;
}

fn plan(op: *Op) !void {
    const model = (watch orelse return).model orelse return;
    const a = op.arena.allocator();
    const steps = try drives.ejectSteps(a, model.blocks, model.drives, op.block);
    // The model is replaced while the calls run; keep copies.
    for (steps) |*s| s.object = try a.dupe(u8, s.object);
    var places: std.ArrayList([]const u8) = .empty;
    for (model.blocks) |b| {
        for (steps) |s| {
            if (s.verb != .unmount or !std.mem.eql(u8, s.object, b.path)) continue;
            for (b.mountpoints) |mp| try places.append(a, try a.dupe(u8, mp));
            break;
        }
    }
    op.steps = steps;
    op.mountpoints = places.items;
}

/// Redraw from the main loop: a mount or an eject starts inside a click
/// on a row, and rebuilding the rows there would free what the click
/// handlers are still using.
fn changed() void {
    _ = c.g_idle_add(@ptrCast(&onChanged), token());
}

fn onChanged(user: ?*anyopaque) callconv(.c) c.gboolean {
    if (current(user)) |w| w.on_change();
    return 0;
}
