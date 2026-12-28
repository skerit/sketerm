//! Per-session AT-SPI accessibility bridge, daemon-side so it works
//! wherever the session runs (local or SSH/UDP remote — the daemon
//! is always on the app's machine). Spawns a private D-Bus session
//! bus for the app; the app auto-activates org.a11y.Bus on it, so
//! GTK/Qt publish their widget tree there. On demand the daemon
//! connects as a pure-Zig D-Bus client (mux/dbus.zig — no libdbus,
//! musl-clean) and serializes the tree to JSON for the MCP layer.
//!
//! Degrades gracefully: if dbus-daemon is missing the session still
//! runs, just without an a11y tree.

const std = @import("std");
const c = @import("../c.zig").c;
const dbus = @import("dbus.zig");
const dbusconn = @import("dbusconn.zig");
const env = @import("../util/env.zig");
const pathz = @import("../util/pathz.zig");
const platform = @import("../util/platform.zig");

const nowMs = @import("../util/clock.zig").nowMs;
const appendJsonString = @import("../util/jsonstr.zig").append;

const ATSPI_ACCESSIBLE = "org.a11y.atspi.Accessible";
const ATSPI_REGISTRY_DEST = "org.a11y.atspi.Registry";
const REGISTRY_ROOT = "/org/a11y/atspi/accessible/root";
const MAX_NODES = 4000;
const MAX_DEPTH = 40;

/// at-spi2-registryd is not on $PATH; these are the usual install dirs.
const REGISTRYD_PATHS = [_][*:0]const u8{
    "/usr/lib/at-spi2-registryd",
    "/usr/libexec/at-spi2-registryd",
    "/usr/lib/at-spi2-core/at-spi2-registryd",
    "/usr/lib64/at-spi2-registryd",
};

/// Whether a `Hub` can be set up here (dbus-daemon and at-spi2-registryd
/// installed); a rig without them skips its a11y assertions.
pub fn toolingPresent() bool {
    if (c.system("command -v dbus-daemon >/dev/null 2>&1") != 0) return false;
    for (REGISTRYD_PATHS) |p| if (c.access(p, c.X_OK) == 0) return true;
    return false;
}

pub const Hub = struct {
    allocator: std.mem.Allocator,
    /// Session bus socket path (also the child's
    /// DBUS_SESSION_BUS_ADDRESS = "unix:path=<this>").
    bus_path: []u8,
    /// NUL-terminated "unix:path=..." for env export.
    bus_addr_z: [:0]u8,
    dbus_pid: c_int = -1,
    /// at-spi2-registryd, started BEFORE the app so its GTK/Qt a11y
    /// init finds the registry and publishes its tree (the registry's
    /// on-demand systemd activation is unreliable in a bare session).
    registry_pid: c_int = -1,
    /// org.a11y.Status.IsEnabled was set (apps told to publish).
    enabled: bool = false,

    /// Create the private session bus. `dir` is the session aux dir
    /// (same place the Wayland socket lives), `id` disambiguates.
    /// Null if dbus-daemon is unavailable / spawn failed.
    /// Private XDG_RUNTIME_DIR for the a11y bus processes, so
    /// at-spi-bus-launcher's a11y-bus socket (derived from
    /// XDG_RUNTIME_DIR) is per-session, not shared. Removed on
    /// teardown.
    rt_dir: ?[:0]u8 = null,

    pub fn setup(allocator: std.mem.Allocator, dir: []const u8, id: []const u8) ?Hub {
        const bus_path = std.fmt.allocPrint(allocator, "{s}/dbus-{s}", .{ dir, id }) catch return null;
        var ok = false;
        defer if (!ok) allocator.free(bus_path);

        // Private runtime dir for the bus processes' a11y socket.
        const rt_dir = std.fmt.allocPrintSentinel(allocator, "{s}/a11y-{s}", .{ dir, id }, 0) catch return null;
        var ok_rt = false;
        defer if (!ok_rt) {
            removeFolder(rt_dir);
            allocator.free(rt_dir);
        };
        _ = c.mkdir(rt_dir.ptr, 0o700);

        var zbuf: [4096]u8 = undefined;
        if (bus_path.len + 1 > zbuf.len) return null;
        @memcpy(zbuf[0..bus_path.len], bus_path);
        zbuf[bus_path.len] = 0;
        _ = c.unlink(@ptrCast(&zbuf));

        const addr_z = std.fmt.allocPrintSentinel(allocator, "unix:path={s}", .{bus_path}, 0) catch return null;
        var ok2 = false;
        defer if (!ok2) allocator.free(addr_z);

        // Fork + exec dbus-daemon bound to our address. --nofork so
        // the pid we get IS the bus (killable on teardown).
        const pid = c.fork();
        if (pid < 0) return null;
        if (pid == 0) {
            // `deinit` ends it, unless this process crashes or is killed. What the
            // bus started goes when the bus does.
            platform.dieWithParent();
            // Child: silence output, exec the bus.
            const devnull = c.open("/dev/null", c.O_WRONLY);
            if (devnull >= 0) {
                _ = c.dup2(devnull, 1);
                _ = c.dup2(devnull, 2);
            }
            _ = c.setenv("XDG_RUNTIME_DIR", rt_dir.ptr, 1);
            // What the bus starts has no display. Named KDE, the desktop
            // portal tries KDE's part of it, which aborts, over and over:
            // 8 s and ten core dumps for the first app that asks a portal
            // for anything, 0.4 s without the name.
            _ = env.unset("XDG_CURRENT_DESKTOP");
            var abuf: [4096]u8 = undefined;
            const a = std.fmt.bufPrintSentinel(&abuf, "--address=unix:path={s}", .{bus_path}, 0) catch c.abort();
            const argv = [_:null]?[*:0]const u8{
                "dbus-daemon", "--session", "--nofork", "--nopidfile", a.ptr, null,
            };
            _ = c.execvp("dbus-daemon", @ptrCast(&argv));
            c._exit(127);
        }

        // Wait (bounded) for the bus socket to appear.
        var tries: usize = 0;
        while (tries < 100) : (tries += 1) {
            if (c.access(@ptrCast(&zbuf), c.F_OK) == 0) break;
            // Reap an early-exiting dbus-daemon (missing binary).
            var st: c_int = 0;
            if (c.waitpid(pid, &st, c.WNOHANG) == pid) {
                return null;
            }
            var ts = c.struct_timespec{ .tv_sec = 0, .tv_nsec = 10 * 1000 * 1000 };
            _ = c.nanosleep(&ts, null);
        }
        if (c.access(@ptrCast(&zbuf), c.F_OK) != 0) {
            _ = c.kill(pid, c.SIGTERM);
            var st: c_int = 0;
            _ = c.waitpid(pid, &st, 0);
            return null;
        }

        // Start the AT-SPI registry on this bus now, so the app's
        // toolkit a11y init (at startup) finds it and registers. Its
        // env DBUS_SESSION_BUS_ADDRESS must be OUR session bus; it
        // discovers the a11y bus itself via org.a11y.Bus.
        const reg_pid = spawnRegistry(addr_z, rt_dir);

        var hub = Hub{
            .allocator = allocator,
            .bus_path = bus_path,
            .bus_addr_z = addr_z,
            .dbus_pid = pid,
            .registry_pid = reg_pid,
            .rt_dir = rt_dir,
        };
        // Block (bounded) until the registry owns its name on the
        // a11y bus, so the app we're about to spawn finds it at
        // startup and publishes its tree. Toolkits don't retry a11y
        // registration, so this ordering is load-bearing.
        if (reg_pid > 0) hub.waitRegistryReady(2_500);
        // Announce accessibility ON before the app initializes —
        // GTK/Qt check org.a11y.Status.IsEnabled at startup and only
        // build their tree when it's set.
        hub.enableStatus();

        ok = true;
        ok2 = true;
        ok_rt = true;
        return hub;
    }

    /// Poll the a11y bus until org.a11y.atspi.Registry is reachable
    /// or `budget_ms` elapses.
    fn waitRegistryReady(self: *Hub, budget_ms: i64) void {
        const deadline = nowMs() + budget_ms;
        while (nowMs() < deadline) {
            if (self.registryOwned()) return;
            var ts = c.struct_timespec{ .tv_sec = 0, .tv_nsec = 100 * 1000 * 1000 };
            _ = c.nanosleep(&ts, null);
        }
    }

    /// Set org.a11y.Status IsEnabled + ScreenReaderEnabled on the
    /// session bus (best-effort).
    fn enableStatus(self: *Hub) void {
        var sess = Conn.connect(self.allocator, self.bus_path) catch return;
        defer sess.deinit();
        sess.authAndHello() catch return;
        setStatus(self.allocator, &sess, "IsEnabled", true) catch {};
        setStatus(self.allocator, &sess, "ScreenReaderEnabled", true) catch {};
        self.enabled = true;
    }

    fn registryOwned(self: *Hub) bool {
        const a = self.allocator;
        var sess = Conn.connect(a, self.bus_path) catch return false;
        defer sess.deinit();
        sess.authAndHello() catch return false;
        const ga = sess.call(.{
            .mtype = .method_call,
            .path = "/org/a11y/bus",
            .interface = "org.a11y.Bus",
            .member = "GetAddress",
            .destination = "org.a11y.Bus",
        }) catch return false;
        defer a.free(ga.body);
        var gr = dbus.Reader.init(ga.body);
        const a11y_addr = gr.string() catch return false;
        var a11y_path_buf: [256]u8 = undefined;
        const a11y_path = dbusconn.parseUnixPath(a11y_addr, &a11y_path_buf) orelse return false;
        var bus = Conn.connect(a, a11y_path) catch return false;
        defer bus.deinit();
        bus.authAndHello() catch return false;
        // NameHasOwner(org.a11y.atspi.Registry) on the a11y bus.
        var bw = dbus.Writer.init(a);
        defer bw.deinit();
        bw.putString("org.a11y.atspi.Registry") catch return false;
        const r = bus.call(.{
            .mtype = .method_call,
            .path = "/org/freedesktop/DBus",
            .interface = "org.freedesktop.DBus",
            .member = "NameHasOwner",
            .destination = "org.freedesktop.DBus",
            .signature = "s",
            .body = bw.buf.items,
        }) catch return false;
        defer a.free(r.body);
        var rd = dbus.Reader.init(r.body);
        return (rd.u32v() catch 0) != 0;
    }

    /// Fork + exec at-spi2-registryd against session bus `addr`
    /// ("unix:path=..."). Not on $PATH — try the usual install dirs.
    /// Returns -1 if none exists (a11y then just yields empty trees).
    fn spawnRegistry(addr: [:0]const u8, rt_dir: [:0]const u8) c_int {
        const pid = c.fork();
        if (pid < 0) return -1;
        if (pid == 0) {
            platform.dieWithParent(); // it does not notice that its bus is gone
            const devnull = c.open("/dev/null", c.O_WRONLY);
            if (devnull >= 0) {
                _ = c.dup2(devnull, 1);
                _ = c.dup2(devnull, 2);
            }
            _ = c.setenv("DBUS_SESSION_BUS_ADDRESS", addr.ptr, 1);
            _ = c.setenv("ATSPI_DBUS_IMPLEMENTATION", "dbus-daemon", 1);
            _ = c.setenv("XDG_RUNTIME_DIR", rt_dir.ptr, 1);
            const argv = [_:null]?[*:0]const u8{ "at-spi2-registryd", null };
            for (REGISTRYD_PATHS) |path| _ = c.execv(path, @ptrCast(&argv));
            c._exit(127);
        }
        return pid;
    }

    pub fn deinit(self: *Hub) void {
        var st: c_int = 0;
        if (self.registry_pid > 0) {
            _ = c.kill(self.registry_pid, c.SIGTERM);
            _ = c.waitpid(self.registry_pid, &st, 0);
        }
        if (self.dbus_pid > 0) {
            _ = c.kill(self.dbus_pid, c.SIGTERM);
            _ = c.waitpid(self.dbus_pid, &st, 0);
        }
        var zbuf: [4096]u8 = undefined;
        if (self.bus_path.len + 1 <= zbuf.len) {
            @memcpy(zbuf[0..self.bus_path.len], self.bus_path);
            zbuf[self.bus_path.len] = 0;
            _ = c.unlink(@ptrCast(&zbuf));
        }
        if (self.rt_dir) |dir| {
            removeFolder(dir);
            self.allocator.free(dir);
        }
        self.allocator.free(self.bus_path);
        self.allocator.free(self.bus_addr_z);
    }

    /// Take away the bus's runtime folder, once the bus has ended.
    pub fn removeFolder(dir: []const u8) void {
        waitGvfsGone(dir);
        pathz.removeTree(dir);
    }

    /// gvfsd mounts `gvfs` in the bus's runtime folder and takes it away
    /// when the bus is gone, a moment after it: the folder is only empty,
    /// and removable, then. Bounded; a mount that stays is left alone.
    fn waitGvfsGone(dir: []const u8) void {
        var buf: [4096]u8 = undefined;
        const mount = std.fmt.bufPrintSentinel(&buf, "{s}/gvfs", .{dir}, 0) catch return;
        var outer: c.struct_stat = undefined;
        var dir_buf: [4096]u8 = undefined;
        if (c.stat(pathz.pathZ(&dir_buf, dir) catch return, &outer) != 0) return;
        const deadline = nowMs() + 1_000;
        while (nowMs() < deadline) {
            var inner: c.struct_stat = undefined;
            // A mount whose server just died fails with ENOTCONN.
            const rc = c.lstat(mount.ptr, &inner);
            if (rc == 0 and inner.st_dev == outer.st_dev) return;
            if (rc != 0 and std.posix.errno(rc) == .NOENT) return;
            _ = c.usleep(10_000);
        }
    }

    /// Connect to the a11y bus and serialize the tree from the
    /// registry root to JSON (arena/caller-owned). Null on any
    /// failure (bus down, no apps registered, toolkit without AT-SPI).
    /// Connect to the session's a11y bus (enabling toolkit a11y on
    /// first use). Caller deinits the returned Conn.
    fn openA11yBus(self: *Hub, allocator: std.mem.Allocator) ?Conn {
        var sess = Conn.connect(allocator, self.bus_path) catch return null;
        defer sess.deinit();
        sess.authAndHello() catch return null;

        // GTK/Qt build their AT-SPI tree lazily — only once an
        // assistive tech signals interest via org.a11y.Status. Set
        // IsEnabled + ScreenReaderEnabled = true so the apps publish;
        // give newly-notified apps a moment on the first enable.
        const first_enable = !self.enabled;
        setStatus(allocator, &sess, "IsEnabled", true) catch {};
        setStatus(allocator, &sess, "ScreenReaderEnabled", true) catch {};
        self.enabled = true;
        if (first_enable) {
            var ts = c.struct_timespec{ .tv_sec = 0, .tv_nsec = 600 * 1000 * 1000 };
            _ = c.nanosleep(&ts, null);
        }

        // org.a11y.Bus.GetAddress on the session bus → a11y bus.
        const ga = sess.call(.{
            .mtype = .method_call,
            .path = "/org/a11y/bus",
            .interface = "org.a11y.Bus",
            .member = "GetAddress",
            .destination = "org.a11y.Bus",
        }) catch return null;
        defer allocator.free(ga.body);
        var gr = dbus.Reader.init(ga.body);
        const a11y_addr = gr.string() catch return null;
        var a11y_path_buf: [256]u8 = undefined;
        const a11y_path = dbusconn.parseUnixPath(a11y_addr, &a11y_path_buf) orelse return null;

        var bus = Conn.connect(allocator, a11y_path) catch return null;
        bus.authAndHello() catch {
            bus.deinit();
            return null;
        };
        return bus;
    }

    pub fn treeJson(self: *Hub, allocator: std.mem.Allocator) ?[]u8 {
        return self.treeWithin(allocator, null);
    }

    /// `treeJson` for a caller that waits for `wait_ms`: a little before that
    /// is over it is answered with what is known, the rest is marked `unanswered`.
    pub fn treeWithin(self: *Hub, allocator: std.mem.Allocator, wait_ms: ?i64) ?[]u8 {
        const began = nowMs();
        var bus = self.openA11yBus(allocator) orelse return null;
        defer bus.deinit();
        if (wait_ms) |ms| bus.deadline_ms = @min(bus.deadline_ms, began + @divTrunc(std.math.clamp(ms, 0, 60_000) * 4, 5));

        // No errdefer: this returns `?[]u8`, so one would never run.
        // Every failure below releases `out` explicitly.
        var out: std.ArrayList(u8) = .empty;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var w = Walker{ .arena = arena.allocator(), .allocator = allocator, .conn = &bus, .out = &out, .count = 0 };
        w.tree(.{ .dest = ATSPI_REGISTRY_DEST, .path = REGISTRY_ROOT }) catch {
            out.deinit(allocator);
            return null;
        };
        return out.toOwnedSlice(allocator) catch {
            out.deinit(allocator);
            return null;
        };
    }

    /// org.a11y.atspi.Action.DoAction(index) on the node `id` (a tree
    /// "id" value). Index 0 is the toolkit's default action (press /
    /// activate / toggle). False on any failure, and when the toolkit
    /// answers that it did not act (an insensitive widget, no such index).
    pub fn doAction(self: *Hub, allocator: std.mem.Allocator, id: []const u8, index: i32) bool {
        var path_buf: [256]u8 = undefined;
        const ref = splitId(id, &path_buf) orelse return false;
        var bus = self.openA11yBus(allocator) orelse return false;
        defer bus.deinit();
        var bw = dbus.Writer.init(allocator);
        defer bw.deinit();
        bw.putI32(index) catch return false;
        return bus.accepted(.{
            .mtype = .method_call,
            .path = ref.path,
            .interface = "org.a11y.atspi.Action",
            .member = "DoAction",
            .destination = ref.dest,
            .signature = "i",
            .body = bw.buf.items,
        });
    }

    /// org.a11y.atspi.EditableText.SetTextContents on node `id` —
    /// replaces a text field's whole content. False on failure (node
    /// not editable, gone, ...).
    pub fn setTextContents(self: *Hub, allocator: std.mem.Allocator, id: []const u8, text: []const u8) bool {
        var path_buf: [256]u8 = undefined;
        const ref = splitId(id, &path_buf) orelse return false;
        var bus = self.openA11yBus(allocator) orelse return false;
        defer bus.deinit();
        var bw = dbus.Writer.init(allocator);
        defer bw.deinit();
        bw.putString(text) catch return false;
        return bus.accepted(.{
            .mtype = .method_call,
            .path = ref.path,
            .interface = "org.a11y.atspi.EditableText",
            .member = "SetTextContents",
            .destination = ref.dest,
            .signature = "s",
            .body = bw.buf.items,
        });
    }

    /// org.a11y.atspi.Text state of node `id`: full text (owned by the
    /// caller) + caret offset in characters. Null when the node has no
    /// Text interface or the bus is down.
    pub const TextState = struct { text: []u8, caret: i32 };

    pub fn textState(self: *Hub, allocator: std.mem.Allocator, id: []const u8) ?TextState {
        var path_buf: [256]u8 = undefined;
        const ref = splitId(id, &path_buf) orelse return null;
        var bus = self.openA11yBus(allocator) orelse return null;
        defer bus.deinit();
        const count = textIntProp(allocator, &bus, ref, "CharacterCount") orelse return null;
        var bw = dbus.Writer.init(allocator);
        defer bw.deinit();
        bw.putI32(0) catch return null;
        bw.putI32(count) catch return null;
        const r = bus.call(.{
            .mtype = .method_call,
            .path = ref.path,
            .interface = "org.a11y.atspi.Text",
            .member = "GetText",
            .destination = ref.dest,
            .signature = "ii",
            .body = bw.buf.items,
        }) catch return null;
        defer allocator.free(r.body);
        var rd = dbus.Reader.init(r.body);
        const s = rd.string() catch return null;
        const text = allocator.dupe(u8, s) catch return null;
        const caret = textIntProp(allocator, &bus, ref, "CaretOffset") orelse {
            allocator.free(text);
            return null;
        };
        return .{ .text = text, .caret = caret };
    }

    /// org.a11y.atspi.Text.GetNSelections on node `id`. Null on failure.
    pub fn textNSelections(self: *Hub, allocator: std.mem.Allocator, id: []const u8) ?i32 {
        var path_buf: [256]u8 = undefined;
        const ref = splitId(id, &path_buf) orelse return null;
        var bus = self.openA11yBus(allocator) orelse return null;
        defer bus.deinit();
        const r = bus.call(.{
            .mtype = .method_call,
            .path = ref.path,
            .interface = "org.a11y.atspi.Text",
            .member = "GetNSelections",
            .destination = ref.dest,
        }) catch return null;
        defer allocator.free(r.body);
        var rd = dbus.Reader.init(r.body);
        return rd.i32v() catch null;
    }

    /// org.a11y.atspi.Text.GetSelection(0) on node `id` → [start, end)
    /// character offsets. Null when there is no selection.
    pub fn textSelection(self: *Hub, allocator: std.mem.Allocator, id: []const u8) ?[2]i32 {
        var path_buf: [256]u8 = undefined;
        const ref = splitId(id, &path_buf) orelse return null;
        var bus = self.openA11yBus(allocator) orelse return null;
        defer bus.deinit();
        var bw = dbus.Writer.init(allocator);
        defer bw.deinit();
        bw.putI32(0) catch return null;
        const r = bus.call(.{
            .mtype = .method_call,
            .path = ref.path,
            .interface = "org.a11y.atspi.Text",
            .member = "GetSelection",
            .destination = ref.dest,
            .signature = "i",
            .body = bw.buf.items,
        }) catch return null;
        defer allocator.free(r.body);
        var rd = dbus.Reader.init(r.body);
        const a = rd.i32v() catch return null;
        const b = rd.i32v() catch return null;
        return .{ a, b };
    }

    /// org.a11y.atspi.Component.GetAccessibleAtPoint(x, y, coord) on
    /// node `id`: the object path of the hit (owned by the caller; the
    /// null path when nothing is there). Null on failure.
    pub fn accessibleAtPoint(self: *Hub, allocator: std.mem.Allocator, id: []const u8, x: i32, y: i32, coord: u32) ?[]u8 {
        var path_buf: [256]u8 = undefined;
        const ref = splitId(id, &path_buf) orelse return null;
        var bus = self.openA11yBus(allocator) orelse return null;
        defer bus.deinit();
        var bw = dbus.Writer.init(allocator);
        defer bw.deinit();
        bw.putI32(x) catch return null;
        bw.putI32(y) catch return null;
        bw.putU32(coord) catch return null;
        const r = bus.call(.{
            .mtype = .method_call,
            .path = ref.path,
            .interface = "org.a11y.atspi.Component",
            .member = "GetAccessibleAtPoint",
            .destination = ref.dest,
            .signature = "iiu",
            .body = bw.buf.items,
        }) catch return null;
        defer allocator.free(r.body);
        var rd = dbus.Reader.init(r.body);
        rd.structStart() catch return null;
        _ = rd.string() catch return null;
        const path = rd.string() catch return null;
        return allocator.dupe(u8, path) catch null;
    }

    /// org.a11y.atspi.Text.GetAttributeRun(offset, false) on node `id`:
    /// the run [start, end) around `offset` and the value of attribute
    /// `name` in it ("" when the run does not carry it). The value is
    /// owned by the caller. Null on failure.
    pub const AttrRun = struct { start: i32, end: i32, value: []u8 };

    pub fn textAttributeRun(self: *Hub, allocator: std.mem.Allocator, id: []const u8, offset: i32, name: []const u8) ?AttrRun {
        var path_buf: [256]u8 = undefined;
        const ref = splitId(id, &path_buf) orelse return null;
        var bus = self.openA11yBus(allocator) orelse return null;
        defer bus.deinit();
        var bw = dbus.Writer.init(allocator);
        defer bw.deinit();
        bw.putI32(offset) catch return null;
        bw.putBool(false) catch return null;
        const r = bus.call(.{
            .mtype = .method_call,
            .path = ref.path,
            .interface = "org.a11y.atspi.Text",
            .member = "GetAttributeRun",
            .destination = ref.dest,
            .signature = "ib",
            .body = bw.buf.items,
        }) catch return null;
        defer allocator.free(r.body);
        var rd = dbus.Reader.init(r.body);
        var value: []const u8 = "";
        var sub = rd.array(8) catch return null; // a{ss}
        while (!sub.atEnd()) {
            sub.structStart() catch return null;
            const k = sub.string() catch return null;
            const v = sub.string() catch return null;
            if (std.mem.eql(u8, k, name)) value = v;
        }
        const start = rd.i32v() catch return null;
        const end = rd.i32v() catch return null;
        return .{ .start = start, .end = end, .value = allocator.dupe(u8, value) catch return null };
    }

    /// Listen for AT-SPI object events on the a11y bus. This is the
    /// only way to prove a provider EMITTED something rather than
    /// merely being willing to answer a poll, which is the whole
    /// difference between a reader being told and a reader re-walking.
    /// Caller deinits.
    pub fn watchEvents(self: *Hub, allocator: std.mem.Allocator) ?EventWatch {
        // `?EventWatch`, so an errdefer would never run: both bail-outs
        // close the bus by hand. Leaking it here leaked the connection
        // AND its socket fd, and a few retries exhausted the daemon's
        // fd table.
        var bus = self.openA11yBus(allocator) orelse return null;
        var bw = dbus.Writer.init(allocator);
        defer bw.deinit();
        bw.putString("type='signal',interface='org.a11y.atspi.Event.Object'") catch {
            bus.deinit();
            return null;
        };
        const r = bus.call(.{
            .mtype = .method_call,
            .path = "/org/freedesktop/DBus",
            .interface = "org.freedesktop.DBus",
            .member = "AddMatch",
            .destination = "org.freedesktop.DBus",
            .signature = "s",
            .body = bw.buf.items,
        }) catch {
            bus.deinit();
            return null;
        };
        allocator.free(r.body);
        return .{ .conn = bus, .allocator = allocator };
    }

    pub const EventWatch = struct {
        conn: Conn,
        allocator: std.mem.Allocator,

        /// One received signal, copied into fixed buffers so the
        /// caller never holds a slice into the read buffer.
        pub const Event = struct {
            member_buf: [64]u8 = @splat(0),
            member_len: usize = 0,
            detail_buf: [64]u8 = @splat(0),
            detail_len: usize = 0,
            path_buf: [128]u8 = @splat(0),
            path_len: usize = 0,
            detail1: i32 = 0,
            detail2: i32 = 0,

            pub fn member(self: *const Event) []const u8 {
                return self.member_buf[0..self.member_len];
            }
            pub fn detail(self: *const Event) []const u8 {
                return self.detail_buf[0..self.detail_len];
            }
            pub fn path(self: *const Event) []const u8 {
                return self.path_buf[0..self.path_len];
            }
        };

        pub fn deinit(self: *EventWatch) void {
            self.conn.deinit();
        }

        /// Next object event, or null on timeout. Non-signal traffic
        /// is discarded.
        pub fn next(self: *EventWatch, timeout_ms: i64) ?Event {
            const deadline = nowMs() + timeout_ms;
            while (true) {
                while (dbus.unmarshal(self.conn.client.rbuf.items) catch return null) |got| {
                    const m = got.msg;
                    var ev: ?Event = null;
                    if (m.mtype == .signal) ev = decodeEvent(m);
                    self.conn.client.rbuf.replaceRange(self.allocator, 0, got.consumed, &.{}) catch return null;
                    if (ev) |e| return e;
                }
                self.conn.waitFd(c.POLLIN, deadline) catch return null;
                var tmp: [8192]u8 = undefined;
                const n = c.read(self.conn.client.fd, &tmp, tmp.len);
                if (n > 0) {
                    self.conn.client.rbuf.appendSlice(self.allocator, tmp[0..@intCast(n)]) catch return null;
                    continue;
                }
                if (n == 0) return null;
                const e = std.posix.errno(n);
                if (e == .INTR or e == .AGAIN) continue;
                return null;
            }
        }

        fn decodeEvent(m: dbus.Message) ?Event {
            var ev = Event{};
            const mem = m.member orelse return null;
            const p = m.path orelse "";
            if (mem.len > ev.member_buf.len or p.len > ev.path_buf.len) return null;
            @memcpy(ev.member_buf[0..mem.len], mem);
            ev.member_len = mem.len;
            @memcpy(ev.path_buf[0..p.len], p);
            ev.path_len = p.len;
            // Body is siiv a{sv}; only the first three are needed here.
            var rd = dbus.Reader.init(m.body);
            const d = rd.string() catch return ev;
            if (d.len <= ev.detail_buf.len) {
                @memcpy(ev.detail_buf[0..d.len], d);
                ev.detail_len = d.len;
            }
            ev.detail1 = rd.i32v() catch return ev;
            ev.detail2 = rd.i32v() catch return ev;
            return ev;
        }
    };

    /// Set org.a11y.atspi.Value.CurrentValue (sliders, spinners,
    /// scrollbars) on node `id`. False on failure.
    pub fn setCurrentValue(self: *Hub, allocator: std.mem.Allocator, id: []const u8, value: f64) bool {
        var path_buf: [256]u8 = undefined;
        const ref = splitId(id, &path_buf) orelse return false;
        var bus = self.openA11yBus(allocator) orelse return false;
        defer bus.deinit();
        var bw = dbus.Writer.init(allocator);
        defer bw.deinit();
        bw.putString("org.a11y.atspi.Value") catch return false;
        bw.putString("CurrentValue") catch return false;
        bw.putSig("d") catch return false;
        bw.putF64(value) catch return false;
        const r = bus.call(.{
            .mtype = .method_call,
            .path = ref.path,
            .interface = "org.freedesktop.DBus.Properties",
            .member = "Set",
            .destination = ref.dest,
            .signature = "ssv",
            .body = bw.buf.items,
        }) catch return false;
        allocator.free(r.body);
        return true;
    }
};

/// Standard AT-SPI object-path prefix; node ids compress it away.
const ATSPI_PATH_PREFIX = "/org/a11y/atspi/accessible/";

/// Compose a compact node id from a (dest, path) pair: "<dest>#<tail>"
/// where tail is the path with the standard prefix stripped (full
/// paths that don't match keep their leading '/').
fn makeId(out: *std.ArrayList(u8), a: std.mem.Allocator, dest: []const u8, path: []const u8) !void {
    try out.appendSlice(a, dest);
    try out.append(a, '#');
    if (std.mem.startsWith(u8, path, ATSPI_PATH_PREFIX)) {
        try out.appendSlice(a, path[ATSPI_PATH_PREFIX.len..]);
    } else {
        try out.appendSlice(a, path);
    }
}

const IdRef = struct { dest: []const u8, path: []const u8 };

/// Parse a node id back into (dest, path). `path_buf` backs a
/// reconstructed standard path.
fn splitId(id: []const u8, path_buf: *[256]u8) ?IdRef {
    const hash = std.mem.indexOfScalar(u8, id, '#') orelse return null;
    const dest = id[0..hash];
    const tail = id[hash + 1 ..];
    if (dest.len == 0 or tail.len == 0) return null;
    if (tail[0] == '/') return .{ .dest = dest, .path = tail };
    const p = std.fmt.bufPrint(path_buf, ATSPI_PATH_PREFIX ++ "{s}", .{tail}) catch return null;
    return .{ .dest = dest, .path = p };
}

/// Read an i32 org.a11y.atspi.Text property (CharacterCount,
/// CaretOffset) off node `ref`. Null when absent or not an int.
fn textIntProp(allocator: std.mem.Allocator, conn: *Conn, ref: IdRef, prop: []const u8) ?i32 {
    var bw = dbus.Writer.init(allocator);
    defer bw.deinit();
    bw.putString("org.a11y.atspi.Text") catch return null;
    bw.putString(prop) catch return null;
    const r = conn.call(.{
        .mtype = .method_call,
        .path = ref.path,
        .interface = "org.freedesktop.DBus.Properties",
        .member = "Get",
        .destination = ref.dest,
        .signature = "ss",
        .body = bw.buf.items,
    }) catch return null;
    defer allocator.free(r.body);
    var rd = dbus.Reader.init(r.body);
    const vsig = rd.sig() catch return null;
    if (vsig.len != 1 or vsig[0] != 'i') return null;
    return rd.i32v() catch null;
}

/// Set a boolean org.a11y.Status property on /org/a11y/bus (session
/// bus) via org.freedesktop.DBus.Properties.Set(ssv). This is how an
/// AT tells toolkits "accessibility is on, publish your tree".
fn setStatus(allocator: std.mem.Allocator, conn: *Conn, prop: []const u8, val: bool) !void {
    var bw = dbus.Writer.init(allocator);
    defer bw.deinit();
    try bw.putString("org.a11y.Status");
    try bw.putString(prop);
    try bw.putSig("b"); // variant signature
    try bw.putBool(val);
    const r = try conn.call(.{
        .mtype = .method_call,
        .path = "/org/a11y/bus",
        .interface = "org.freedesktop.DBus.Properties",
        .member = "Set",
        .destination = "org.a11y.Bus",
        .signature = "ssv",
        .body = bw.buf.items,
    });
    allocator.free(r.body);
}

// ── D-Bus client over a Unix socket (c.zig sockets) ─────────────

const Conn = struct {
    client: dbusconn.Client,
    /// Total budget for this connection/operation, not a fresh timeout per
    /// tree node. A peer replying just before every per-call timeout must
    /// not monopolize the daemon for MAX_NODES x timeout.
    deadline_ms: i64,

    fn connect(allocator: std.mem.Allocator, path: []const u8) !Conn {
        // Budget sized for a full MAX_NODES tree walk (thousands of local
        // D-Bus round trips) on a healthy bus, while still bounding how
        // long a wedged peer can stall the daemon poll loop.
        return .{
            .client = try dbusconn.Client.connect(allocator, path),
            .deadline_ms = nowMs() + 30_000,
        };
    }

    fn deinit(self: *Conn) void {
        self.client.deinit();
    }

    fn waitFd(self: *Conn, events: c_short, deadline: i64) !void {
        return dbusconn.waitFd(self.client.fd, events, deadline);
    }

    /// SASL EXTERNAL auth (uid as decimal, hex-encoded) + BEGIN, then
    /// the org.freedesktop.DBus.Hello handshake.
    fn authAndHello(self: *Conn) !void {
        return self.client.authAndHello(self.deadline_ms);
    }

    /// Send one method call, return the matching reply (body is
    /// caller-owned). Signals / unrelated replies are discarded.
    fn call(self: *Conn, msg_in: dbus.Message) !dbus.Message {
        return self.client.call(msg_in, self.deadline_ms);
    }

    /// Call a method whose reply is one boolean, "it was done". A reply
    /// without one counts as done.
    fn accepted(self: *Conn, msg: dbus.Message) bool {
        const r = self.call(msg) catch return false;
        defer self.client.allocator.free(r.body);
        var rd = dbus.Reader.init(r.body);
        return (rd.u32v() catch 1) != 0;
    }
};

test "an action the toolkit answers false to was not performed" {
    const t = std.testing;
    for ([_]struct { body: []const u8, done: bool }{
        .{ .body = &.{ 0, 0, 0, 0 }, .done = false },
        .{ .body = &.{ 1, 0, 0, 0 }, .done = true },
        .{ .body = &.{}, .done = true },
    }) |case| {
        var pair: [2]c_int = undefined;
        try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
        defer _ = c.close(pair[1]);
        var conn = Conn{ .client = .{ .allocator = t.allocator, .fd = pair[0] }, .deadline_ms = nowMs() + 2_000 };
        defer conn.deinit();
        // The reply waits in the socket: the call's serial is the client's next.
        const reply = try dbus.marshal(t.allocator, .{
            .mtype = .method_return,
            .serial = 1,
            .reply_serial = conn.client.serial,
            .signature = if (case.body.len > 0) "b" else null,
            .body = case.body,
        });
        defer t.allocator.free(reply);
        try t.expectEqual(@as(isize, @intCast(reply.len)), c.write(pair[1], reply.ptr, reply.len));
        try t.expectEqual(case.done, conn.accepted(.{ .mtype = .method_call, .path = "/a", .member = "DoAction" }));
    }
}

// ── recursive tree serializer ───────────────────────────────────

const Ref = struct { dest: []const u8, path: []const u8 };

/// Walks the tree with one trip over the bus per group of siblings: a
/// window has thousands of facts, and asked one by one they took seconds.
/// A program that hangs or is slow may not cost the others their place: while
/// it owes answers it is asked nothing more, and the others are.
const Walker = struct {
    /// An arena's: what the walk learns lives as long as it.
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    conn: *Conn,
    out: *std.ArrayList(u8),
    count: usize,
    /// All that was asked, in the order of the serials, so that an answer counts however late it comes.
    asked: std.ArrayList(Question) = .empty,
    /// How many of those are open, and of which program.
    open: usize = 0,
    owed: std.StringHashMapUnmanaged(usize) = .empty,
    /// A program gave the last answer it owed: there may be more to ask of it.
    woke: bool = false,
    /// After so long without an answer the others are asked first.
    quiet_ms: i64 = 1_000,

    /// Siblings asked at once.
    const TOGETHER = 16;

    /// What is asked of each node, and the body of the answer to it.
    const Ask = enum { role, name, accessible_id, description, states, extents, value, children };
    const Answers = std.EnumArray(Ask, ?[]const u8);

    const Node = struct {
        ref: Ref,
        asked: bool = false,
        /// What it did not answer yet.
        open: usize = Answers.len,
        answers: Answers = .initFill(null),
        kids: []Node = &.{},
    };

    /// `node` is null once it was answered.
    const Question = struct { node: ?*Node, kind: Ask };

    /// `root` and what is below it. What is not told before the deadline stays empty.
    fn tree(self: *Walker, root: Ref) error{OutOfMemory}!void {
        var nodes = [_]Node{.{ .ref = root }};
        while (true) {
            self.count = 0;
            self.woke = false;
            try self.gather(&nodes, 0);
            while (!self.woke and self.open > 0) _ = try self.take(self.conn.deadline_ms) orelse break;
            if (!self.woke) break;
        }
        self.count = 0;
        try self.siblings(&nodes, 0);
    }

    /// Ask what was not asked yet of `nodes` and what is below them, in the order `siblings` writes it.
    fn gather(self: *Walker, nodes: []Node, depth: usize) error{OutOfMemory}!void {
        var at: usize = 0;
        while (at < nodes.len and self.count < MAX_NODES) : (at += TOGETHER) {
            const some = nodes[at..@min(nodes.len, at + TOGETHER)];
            try self.ask(some);
            for (some) |*one| {
                if (self.count >= MAX_NODES) return;
                self.count += 1;
                if (depth < MAX_DEPTH) try self.gather(one.kids, depth + 1);
            }
        }
    }

    /// Take one answer, which may be to a question of long ago.
    /// @return the place of that in `asked`, or null when none came in time or the bus is gone.
    fn take(self: *Walker, until: i64) error{OutOfMemory}!?usize {
        const client = &self.conn.client;
        while (true) {
            const reply = client.nextReply(self.arena, @min(until, self.conn.deadline_ms)) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else null;
            // The last question has the serial before the client's next.
            const at = reply.to -% (client.serial -% @as(u32, @intCast(self.asked.items.len)));
            if (at >= self.asked.items.len) continue;
            const question = &self.asked.items[at];
            const one = question.node orelse continue;
            question.node = null;
            one.answers.set(question.kind, reply.body);
            if (question.kind == .children) one.kids = try self.children(reply.body);
            one.open -= 1;
            self.open -= 1;
            const owed = self.owed.getPtr(one.ref.dest).?;
            owed.* -= 1;
            if (owed.* == 0) self.woke = true;
            return at;
        }
    }

    /// `nodes` and what is below them, comma-separated.
    fn siblings(self: *Walker, nodes: []const Node, depth: usize) error{OutOfMemory}!void {
        for (nodes, 0..) |*one, i| {
            if (self.count >= MAX_NODES) return;
            if (i > 0) try self.out.append(self.allocator, ',');
            try self.node(one, depth);
        }
    }

    /// Ask everything of those that were not asked yet, unless their program still owes answers.
    fn ask(self: *Walker, nodes: []Node) error{OutOfMemory}!void {
        const from = self.asked.items.len;
        var msgs: std.ArrayList(dbus.Message) = .empty;
        for (nodes) |*one| {
            if (one.asked or (self.owed.get(one.ref.dest) orelse 0) > 0) continue;
            one.asked = true;
            for (std.enums.values(Ask)) |kind| {
                var msg: dbus.Message = switch (kind) {
                    .role => .{ .interface = ATSPI_ACCESSIBLE, .member = "GetRole" },
                    .states => .{ .interface = ATSPI_ACCESSIBLE, .member = "GetState" },
                    .children => .{ .interface = ATSPI_ACCESSIBLE, .member = "GetChildren" },
                    .extents => .{ .interface = "org.a11y.atspi.Component", .member = "GetExtents", .signature = "u", .body = &.{ 0, 0, 0, 0 } }, // coordinate type: screen
                    .name => try self.property(ATSPI_ACCESSIBLE, "Name"),
                    .accessible_id => try self.property(ATSPI_ACCESSIBLE, "AccessibleId"),
                    .description => try self.property(ATSPI_ACCESSIBLE, "Description"),
                    .value => try self.property("org.a11y.atspi.Value", "CurrentValue"),
                };
                msg.path = one.ref.path;
                msg.destination = one.ref.dest;
                try msgs.append(self.arena, msg);
                try self.asked.append(self.arena, .{ .node = one, .kind = kind });
            }
        }
        for (self.asked.items[from..]) |question| {
            const owed = try self.owed.getOrPutValue(self.arena, question.node.?.ref.dest, 0);
            owed.value_ptr.* += 1;
            self.open += 1;
        }
        // A bus that is gone answers nothing either.
        self.conn.client.sendMany(msgs.items, self.conn.deadline_ms) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        var left = msgs.items.len;
        var until = nowMs() + self.quiet_ms;
        while (left > 0) {
            const at = try self.take(until) orelse return;
            if (at < from) continue;
            left -= 1;
            until = nowMs() + self.quiet_ms;
        }
    }

    fn property(self: *Walker, interface: []const u8, name: []const u8) error{OutOfMemory}!dbus.Message {
        var bw = dbus.Writer.init(self.arena);
        bw.putString(interface) catch return error.OutOfMemory;
        bw.putString(name) catch return error.OutOfMemory;
        return .{ .interface = "org.freedesktop.DBus.Properties", .member = "Get", .signature = "ss", .body = bw.buf.items };
    }

    fn node(self: *Walker, one: *const Node, depth: usize) error{OutOfMemory}!void {
        self.count += 1;
        const a = self.allocator;
        const w = self.out;
        const answers = &one.answers;
        const ref = one.ref;
        const st = states(answers.get(.states));
        const desc = text(answers.get(.description));

        try w.appendSlice(a, "{\"id\":\"");
        try makeId(w, a, ref.dest, ref.path);
        try w.appendSlice(a, "\",\"role\":");
        try printInt(w, a, role(answers.get(.role)));
        try w.appendSlice(a, ",\"name\":");
        try appendJsonString(a, w, text(answers.get(.name)));
        try appendAccessibleId(w, a, text(answers.get(.accessible_id)));
        if (desc.len > 0) {
            try w.appendSlice(a, ",\"desc\":");
            try appendJsonString(a, w, desc);
        }
        try w.appendSlice(a, ",\"states\":[");
        try printInt(w, a, st[0]);
        try w.appendSlice(a, ",");
        try printInt(w, a, st[1]);
        try w.appendSlice(a, "]");
        if (extents(answers.get(.extents))) |e| {
            try w.appendSlice(a, ",\"rect\":[");
            for (e, 0..) |v, i| {
                if (i > 0) try w.appendSlice(a, ",");
                try printIntI(w, a, v);
            }
            try w.appendSlice(a, "]");
        }
        // Value.CurrentValue for nodes that expose the Value interface
        // (sliders, spinners, progress, scrollbars) — lets the
        // assistant read a control's setting and confirm set_value.
        if (number(answers.get(.value))) |v| {
            var vbuf: [32]u8 = undefined;
            const vs = std.fmt.bufPrint(&vbuf, "{d}", .{v}) catch "";
            try w.appendSlice(a, ",\"value\":");
            try w.appendSlice(a, vs);
        }
        if (one.open > 0) try w.appendSlice(a, ",\"unanswered\":true");
        const kids = one.kids;
        if (kids.len > 0 and depth < MAX_DEPTH and self.count < MAX_NODES) {
            try w.appendSlice(a, ",\"children\":[");
            try self.siblings(kids, depth + 1);
            try w.appendSlice(a, "]");
        }
        try w.append(a, '}');
    }

    /// GetChildren's a(so); none from an answer that does not read as one.
    fn children(self: *Walker, body: ?[]const u8) error{OutOfMemory}![]Node {
        var rd = dbus.Reader.init(body orelse return &.{});
        var sub = rd.array(8) catch return &.{};
        var list: std.ArrayList(Node) = .empty;
        while (!sub.atEnd() and list.items.len < MAX_NODES) {
            sub.structStart() catch return &.{};
            const dest = sub.string() catch return &.{};
            const path = sub.string() catch return &.{};
            try list.append(self.arena, .{ .ref = .{ .dest = dest, .path = path } });
        }
        return list.items;
    }

    fn role(body: ?[]const u8) u32 {
        var rd = dbus.Reader.init(body orelse return 0);
        return rd.u32v() catch 0;
    }

    /// GetState's au (two u32 bitfields).
    fn states(body: ?[]const u8) [2]u32 {
        var rd = dbus.Reader.init(body orelse return .{ 0, 0 });
        var sub = rd.array(4) catch return .{ 0, 0 };
        var both: [2]u32 = .{ 0, 0 };
        for (&both) |*half| if (!sub.atEnd()) {
            half.* = sub.u32v() catch return .{ 0, 0 };
        };
        return both;
    }

    /// GetExtents' (iiii); null when the node has no Component interface.
    fn extents(body: ?[]const u8) ?[4]i32 {
        var rd = dbus.Reader.init(body orelse return null);
        rd.structStart() catch return null;
        var e: [4]i32 = undefined;
        for (&e) |*v| v.* = rd.i32v() catch return null;
        return e;
    }

    /// A property's double, or null when the node has no Value interface.
    fn number(body: ?[]const u8) ?f64 {
        var rd = dbus.Reader.init(body orelse return null);
        const vsig = rd.sig() catch return null;
        if (vsig.len != 1 or vsig[0] != 'd') return null;
        return rd.f64v() catch null;
    }

    fn text(body: ?[]const u8) []const u8 {
        var rd = dbus.Reader.init(body orelse return "");
        const vsig = rd.sig() catch return "";
        if (vsig.len == 0 or vsig[0] != 's') return "";
        return rd.string() catch "";
    }
};

test "of programs on one bus, one that hangs is missing, one that is late or slow is not" {
    const t = std.testing;
    const Bus = struct {
        fd: c_int,
        how: How,

        /// What the program "stuck" does: answer nothing ever, all of it late, or only its children, and those late each time.
        const How = enum { hangs, late, slow };
        const Program = struct { path: []const u8, kids: []const Ref = &.{} };
        const programs = [_]Program{
            .{ .path = "/reg", .kids = &.{ .{ .dest = "a", .path = "/a" }, .{ .dest = "stuck", .path = "/stuck" }, .{ .dest = "b", .path = "/b" } } },
            .{ .path = "/a", .kids = &.{.{ .dest = "a", .path = "/a/1" }} },
            .{ .path = "/a/1" },
            .{ .path = "/stuck", .kids = &.{.{ .dest = "stuck", .path = "/stuck/1" }} },
            .{ .path = "/stuck/1" },
            .{ .path = "/b" },
        };
        /// "Late" is once nobody asked anything for so long, which is more than the walk waits.
        const LATE_MS = 150;
        const QUIET_MS = 100;

        fn run(self: @This()) void {
            self.serve() catch {};
            _ = c.shutdown(self.fd, c.SHUT_RDWR);
        }

        fn serve(self: @This()) !void {
            const gpa = std.heap.c_allocator;
            var in: std.ArrayList(u8) = .empty;
            defer in.deinit(gpa);
            var held: std.ArrayList(u8) = .empty;
            defer held.deinit(gpa);
            var told: usize = 0;
            while (true) {
                while (try dbus.unmarshal(in.items)) |got| {
                    const hold = std.mem.eql(u8, got.msg.destination.?, "stuck") and
                        (self.how != .slow or std.mem.eql(u8, got.msg.member.?, "GetChildren"));
                    if (hold) try held.appendSlice(gpa, in.items[0..got.consumed]) else try self.answer(gpa, got.msg);
                    if (!hold and std.mem.eql(u8, got.msg.member.?, "GetChildren")) told += 1;
                    try in.replaceRange(gpa, 0, got.consumed, &.{});
                }
                dbusconn.waitFd(self.fd, c.POLLIN, nowMs() + LATE_MS) catch |err| {
                    if (err != error.Timeout) return err;
                    if (self.how == .hangs) {
                        // The bus ends once the others told all, so that the walk need not reach its deadline.
                        if (told == 4) return;
                        continue;
                    }
                    while (try dbus.unmarshal(held.items)) |got| {
                        try self.answer(gpa, got.msg);
                        try held.replaceRange(gpa, 0, got.consumed, &.{});
                    }
                    continue;
                };
                var buf: [4096]u8 = undefined;
                const n = c.read(self.fd, &buf, buf.len);
                if (n <= 0) return;
                try in.appendSlice(gpa, buf[0..@intCast(n)]);
            }
        }

        /// Its role is 7, its name its path; the rest is refused.
        fn answer(self: @This(), gpa: std.mem.Allocator, m: dbus.Message) !void {
            var bw = dbus.Writer.init(gpa);
            defer bw.deinit();
            var signature: ?[]const u8 = null;
            if (std.mem.eql(u8, m.member.?, "GetRole")) {
                try bw.putU32(7);
                signature = "u";
            } else if (std.mem.eql(u8, m.member.?, "GetChildren")) {
                const array = try bw.beginArray(8);
                for (programs) |program| if (std.mem.eql(u8, program.path, m.path.?)) for (program.kids) |kid| {
                    try bw.pad(8);
                    try bw.putString(kid.dest);
                    try bw.putString(kid.path);
                };
                bw.endArray(array);
                signature = "a(so)";
            } else if (std.mem.eql(u8, m.member.?, "Get")) {
                var rd = dbus.Reader.init(m.body);
                _ = try rd.string();
                if (std.mem.eql(u8, try rd.string(), "Name")) {
                    try bw.putVariantString(m.path.?);
                    signature = "v";
                }
            }
            const bytes = try dbus.marshal(gpa, .{
                .mtype = if (signature == null) .error_reply else .method_return,
                .serial = 1,
                .reply_serial = m.serial,
                .signature = signature,
                .body = bw.buf.items,
            });
            defer gpa.free(bytes);
            try dbusconn.writeAll(self.fd, bytes, nowMs() + 10_000);
        }
    };
    const all = "{\"id\":\"stuck#/stuck\",\"role\":7,\"name\":\"/stuck\",\"states\":[0,0],\"children\":[{\"id\":\"stuck#/stuck/1\",\"role\":7,\"name\":\"/stuck/1\",\"states\":[0,0]}]}";
    for ([_]struct { how: Bus.How, stuck: []const u8 }{
        .{ .how = .hangs, .stuck = "{\"id\":\"stuck#/stuck\",\"role\":0,\"name\":\"\",\"states\":[0,0],\"unanswered\":true}" },
        .{ .how = .late, .stuck = all },
        .{ .how = .slow, .stuck = all },
    }) |case| {
        var pair: [2]c_int = undefined;
        try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
        defer _ = c.close(pair[1]);
        const thread = try std.Thread.spawn(.{}, Bus.run, .{Bus{ .fd = pair[1], .how = case.how }});
        defer thread.join();
        var conn = Conn{ .client = .{ .allocator = t.allocator, .fd = pair[0] }, .deadline_ms = nowMs() + 15_000 };
        defer conn.deinit();
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(t.allocator);
        var w = Walker{ .arena = arena.allocator(), .allocator = t.allocator, .conn = &conn, .out = &out, .count = 0, .quiet_ms = Bus.QUIET_MS };
        try w.tree(.{ .dest = "reg", .path = "/reg" });
        const want = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":\"reg#/reg\",\"role\":7,\"name\":\"/reg\",\"states\":[0,0],\"children\":[" ++
            "{{\"id\":\"a#/a\",\"role\":7,\"name\":\"/a\",\"states\":[0,0],\"children\":[{{\"id\":\"a#/a/1\",\"role\":7,\"name\":\"/a/1\",\"states\":[0,0]}}]}}," ++
            "{s}," ++
            "{{\"id\":\"b#/b\",\"role\":7,\"name\":\"/b\",\"states\":[0,0]}}]}}", .{case.stuck});
        try t.expectEqualStrings(want, out.items);
    }
}

fn printInt(w: *std.ArrayList(u8), a: std.mem.Allocator, v: u32) !void {
    var buf: [16]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{v}) catch return;
    try w.appendSlice(a, s);
}
fn printIntI(w: *std.ArrayList(u8), a: std.mem.Allocator, v: i32) !void {
    var buf: [16]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{v}) catch return;
    try w.appendSlice(a, s);
}

fn appendAccessibleId(w: *std.ArrayList(u8), a: std.mem.Allocator, id: []const u8) !void {
    if (id.len == 0) return;
    try w.appendSlice(a, ",\"accessible_id\":");
    try appendJsonString(a, w, id);
}

test "a bus that cannot start leaves no folder" {
    const t = std.testing;
    const td = pathz.TempDir.make("a11yhub") orelse return error.SkipZigTest;
    defer td.remove();
    var saved: env.SavedSet(&.{"PATH"}) = .{};
    try saved.take();
    defer saved.restore();
    _ = c.setenv("PATH", td.pathZ(), 1);
    try t.expect(Hub.setup(t.allocator, td.path(), "gone") == null);
    var buf: [96]u8 = undefined;
    const left = try std.fmt.bufPrintSentinel(&buf, "{s}/a11y-gone", .{td.path()}, 0);
    try t.expect(c.access(left.ptr, c.F_OK) != 0);
}

test "AT-SPI AccessibleId is not promoted to a desktop app id" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try appendAccessibleId(&out, a, "QApplication");
    try std.testing.expectEqualStrings(",\"accessible_id\":\"QApplication\"", out.items);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\"app_id\"") == null);
}
