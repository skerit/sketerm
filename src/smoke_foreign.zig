//! xdg-foreign / xdg-dialog daemon end-to-end smoke (headless):
//! daemon thread + scripted raw-Wayland clients on the session display
//! sockets + a mux viewer running a REAL replica Compositor. Covers
//! what the compositor.zig unit tests cannot: the session-shared
//! handle registry across real connections, the `foreign_parent` pipe
//! unit toward viewers, the idle-brain flush sweep
//! (`Daemon.foreign_flush_pending`), reattach replay of resolved
//! relations, and session scoping of handles. `zig build smoke-foreign`.

const std = @import("std");
const c = @import("c.zig").c;
const client_mod = @import("mux/client.zig");
const muxrig = @import("smoke/muxrig.zig");
const patience = @import("smoke/patience.zig");
const wlscript = @import("smoke/wlscript.zig");
const lifetime = @import("util/lifetime.zig");
const wire = @import("mux/wire.zig");
const wlwire = @import("wlhost/wire.zig");
const wlcomp = @import("wlhost/compositor.zig");

fn fail(comptime msg: []const u8) noreturn {
    std.debug.print("smoke-foreign: FAIL: " ++ msg ++ "\n", .{});
    std.process.exit(1);
}

const RIG = "smoke-foreign";
const App = wlscript.App;

/// Send wl_display.sync(cb) and report whether `destroyed` (event 0) on
/// `watch` arrived BEFORE the callback's done — the deterministic "did
/// the import get revoked or not" probe.
fn destroyedBeforeSync(app: *App, watch: u32, cb: u32) bool {
    app.req(1, 0, .{cb});
    while (true) {
        const e = app.next("the answer to its sync");
        if (e.object == watch and e.opcode == 0) return true;
        if (e.object == cb and e.opcode == 0) return false; // wl_callback.done
    }
}

/// get_registry + wl_compositor(3) + xdg_wm_base(4) binds, then one
/// mapped-role toplevel: wl_surface `sid`, xdg_surface `xid`,
/// xdg_toplevel `tid`.
fn setupBase(app: *App, sid: u32, xid: u32, tid: u32) void {
    app.req(1, 1, .{2}); // wl_display.get_registry(2)
    app.bind(1, "wl_compositor", 4, 3);
    app.bind(5, "xdg_wm_base", 1, 4);
    addToplevel(app, sid, xid, tid);
}

fn addToplevel(app: *App, sid: u32, xid: u32, tid: u32) void {
    app.put(3, 0, .{sid}); // wl_compositor.create_surface
    app.put(4, 2, .{ xid, sid }); // xdg_wm_base.get_xdg_surface
    app.put(xid, 1, .{tid}); // xdg_surface.get_toplevel
    app.flush();
}

/// zxdg_exporter_v2.export_toplevel + wait for the handle event.
/// Returns the handle and proves it is the documented capability
/// format: 16 bytes of entropy as 32 lowercase hex chars.
fn exportToplevel(app: *App, exporter: u32, exported: u32, sid: u32, out: *[wlcomp.foreign_handle_len]u8) []u8 {
    app.req(exporter, 1, .{ exported, sid });
    var args = wlwire.ArgIter.init(app.event(exported, 0, "its handle"), "s");
    const first = (args.next() catch null) orelse fail("handle event body truncated");
    const handle = first.string orelse "";
    if (handle.len != wlcomp.foreign_handle_len) fail("foreign handle is not 32 chars");
    for (handle) |ch| switch (ch) {
        '0'...'9', 'a'...'f' => {},
        else => fail("foreign handle is not lowercase hex — not an entropy capability"),
    };
    @memcpy(out, handle);
    return out;
}

/// zxdg_importer_v2.import_toplevel, then set_parent_of when there is a child.
fn importToplevel(app: *App, importer: u32, imported: u32, handle: []const u8, child: ?u32) void {
    app.req(importer, 1, .{ imported, handle });
    if (child) |sid| app.req(imported, 1, .{sid});
}

/// Viewer-side observer for ONE app channel: a REAL replica Compositor
/// fed the exact stream the GUI would feed wlapp, with the same view
/// callbacks wlapp registers — so assertions run against what the GUI
/// parents windows from, not against a re-reading of the wire.
///
/// Latching (`cb_*`) mirrors wlapp's `foreign_parents` map: within one
/// daemon read batch the `foreign_parent` unit is emitted DURING the
/// brain feed while that batch's wl_msg relays are queued after it, so
/// a live replica can legitimately hear the relation before it has
/// re-parsed the child's create_surface. wlapp therefore latches the
/// callback and applies it in winFor; asserting on the latch is
/// asserting the real consumer contract. The replica SURFACE fields
/// are ordering-safe only on the reattach path (state_sync restores
/// surfaces before the replayed units) and are asserted there.
const Watch = struct {
    chan: u32,
    replica: wlcomp.Compositor,
    /// Latched from view.toplevel_foreign_parent (wlapp's contract).
    cb_sid: u32 = 0,
    cb_conn: u32 = 0,
    cb_parent: u32 = 0,
    cb_count: usize = 0,
    /// Raw foreign_parent pipe unit (the daemon's own statement).
    fp_sid: u32 = 0,
    fp_conn: u32 = 0,
    fp_parent: u32 = 0,
    units: wlscript.Units,

    fn init(allocator: std.mem.Allocator, chan: u32) Watch {
        var replica = wlcomp.Compositor.init(allocator, .{}) catch fail("replica init");
        replica.lenient = true;
        replica.conn_id = chan;
        return .{ .chan = chan, .replica = replica, .units = .{ .allocator = allocator } };
    }

    /// Register the view callbacks. Separate from init because the
    /// ctx pointer must be the struct's FINAL address.
    fn bind(self: *Watch) void {
        self.replica.view = .{ .ctx = self, .toplevel_foreign_parent = onForeignParent };
    }

    fn onForeignParent(ctx: ?*anyopaque, surface: u32, conn: u32, parent: u32) void {
        const self: *Watch = @ptrCast(@alignCast(ctx.?));
        self.cb_sid = surface;
        self.cb_conn = conn;
        self.cb_parent = parent;
        self.cb_count += 1;
    }

    fn deinit(self: *Watch) void {
        self.replica.deinit();
        self.units.deinit();
    }

    /// One chan_data frame payload ([chan_id u32][units...]).
    fn feedFrame(self: *Watch, payload: []const u8) void {
        if (payload.len < 4) return;
        if ((wire.decodeChanId(payload) orelse return) != self.chan) return;
        const units = payload[4..];
        self.units.add(units);
        while (self.units.next()) |unit| if (unit.tag == .foreign_parent and unit.payload.len >= 12) {
            self.fp_sid = std.mem.readInt(u32, unit.payload[0..4], .little);
            self.fp_conn = std.mem.readInt(u32, unit.payload[4..8], .little);
            self.fp_parent = std.mem.readInt(u32, unit.payload[8..12], .little);
        };
        // Replicas swallow their own queued output (nobody drains it
        // here); clear it so a long run cannot look like a leak.
        self.replica.feed(units) catch fail("replica feed");
        self.replica.clearOut();
    }

    fn surf(self: *Watch, sid: u32) ?wlcomp.Surface {
        return self.replica.surfaces.get(sid);
    }
};

/// pumpUntil context for "the latched relation reached (conn, parent)
/// via at least `min_count` callbacks".
const FpWant = struct { min_count: usize, conn: u32, parent: u32 };

fn condFp(want: FpWant, w: *Watch) bool {
    return w.cb_count >= want.min_count and w.cb_sid == 16 and
        w.cb_conn == want.conn and w.cb_parent == want.parent;
}

fn isModal(want: bool, w: *Watch) bool {
    const s = w.surf(16) orelse return false;
    return s.modal == want;
}

/// Drain viewer frames (feeding `watch`) until chan_open, whose id is
/// returned.
fn awaitChanOpen(allocator: std.mem.Allocator, conn: *client_mod.Conn, watch: ?*Watch) u32 {
    while (true) {
        const f = conn.recvFrame() catch fail("chan_open never arrived");
        defer f.deinit(allocator);
        switch (f.ftype) {
            .chan_open => {
                const open = wire.decodeChanOpen(f.payload) orelse fail("bad chan_open");
                if (open.kind != .wayland_native) continue;
                return open.id;
            },
            .chan_data => if (watch) |w| w.feedFrame(f.payload),
            else => {},
        }
    }
}

/// Drain viewer frames into `watch` until `cond` holds.
fn pumpUntil(
    allocator: std.mem.Allocator,
    conn: *client_mod.Conn,
    watch: *Watch,
    ctx: anytype,
    comptime cond: fn (@TypeOf(ctx), *Watch) bool,
    comptime what: []const u8,
) void {
    while (!cond(ctx, watch)) {
        const f = conn.recvFrame() catch |err| {
            std.debug.print(RIG ++ ": viewer read: {s}; last told: child {d}, conn {d}, parent {d}\n", .{ @errorName(err), watch.fp_sid, watch.fp_conn, watch.fp_parent });
            fail(what);
        };
        defer f.deinit(allocator);
        if (f.ftype == .chan_data) watch.feedFrame(f.payload);
    }
}

fn spawnSession(conn: *client_mod.Conn, name: []const u8) void {
    muxrig.tell(RIG, conn, .spawn, .{
        .name = name,
        .argv = [_][]const u8{ "/bin/sleep", "300" },
        .rows = @as(u16, 10),
        .cols = @as(u16, 40),
    }, .ok, "app session");
}

pub fn main() u8 {
    // The broker below is a real process; the fence retires it and its
    // workers when this harness is gone, by any exit path.
    if (!lifetime.arm()) fail("lifetime fence");
    // safety=true forces allocation tracking even in ReleaseFast so
    // the leak check below actually runs. It covers this process (both
    // replicas and every connection); the daemon side is checked by
    // the broker process and its workers, and surfaces as the broker's
    // exit status at the end (muxrig.waitBroker).
    var gpa_state: std.heap.DebugAllocator(.{ .safety = true }) = .{};
    defer if (gpa_state.deinit() == .leak) {
        std.debug.print("smoke-foreign: FAIL — the rig leaked memory (see GPA report above)\n", .{});
        std.process.exit(1);
    };
    const allocator = gpa_state.allocator();

    // On a capture-capable macOS build the daemon would auto-enable
    // winstream for app-hosting sessions, diverting the Wayland pipe.
    _ = c.setenv("SKETERM_WINSTREAM", "off", 1);

    var path_buf: [128]u8 = undefined;
    const sock_path = std.fmt.bufPrint(&path_buf, "/tmp/sketerm-foreign-smoke-{d}/mux.sock", .{c.getpid()}) catch unreachable;

    const bpid = muxrig.forkBroker(RIG, sock_path);

    // Viewer V1: attached BEFORE any app connects, so chan_open frames
    // arrive live. A plain current-proto hello negotiates the full
    // native-state ceiling (xdg-foreign needs >= 10, xdg-dialog 11).
    var v1 = muxrig.connect(RIG, allocator, sock_path, "v1");
    spawnSession(&v1, "one");
    var one_buf: [256]u8 = undefined;
    const one_disp = muxrig.sessionWlDisplay(RIG, allocator, sock_path, "one", &one_buf);
    muxrig.tell(RIG, &v1, .attach, .{ .name = "one" }, .snapshot, "v1");

    // ── Exporter A: one toplevel, exported ──────────────────────
    var a = App.connect(allocator, one_disp);
    defer a.deinit();
    const chan_a = awaitChanOpen(allocator, &v1, null);
    setupBase(&a, 6, 7, 8);
    a.bind(25, "zxdg_exporter_v2", 1, 5);
    var h1_buf: [wlcomp.foreign_handle_len]u8 = undefined;
    const h1 = exportToplevel(&a, 5, 9, 6, &h1_buf);

    // ── Importer B: a DIFFERENT connection parents onto A ───────
    var b = App.connect(allocator, one_disp);
    defer b.deinit();
    var watch = Watch.init(allocator, 0);
    defer watch.deinit();
    watch.bind();
    const chan_b = awaitChanOpen(allocator, &v1, null);
    if (chan_b == chan_a) fail("second app connection reused a channel id");
    watch.chan = chan_b;
    watch.replica.conn_id = chan_b;
    setupBase(&b, 16, 17, 18);
    b.bind(26, "zxdg_importer_v2", 1, 5);
    b.bind(27, "xdg_wm_dialog_v1", 1, 10);
    importToplevel(&b, 5, 19, h1, 16);
    b.req(10, 1, .{ 11, 18 }); // xdg_wm_dialog_v1.get_xdg_dialog(11, toplevel 18)
    b.req(11, 1, .{}); // set_modal

    // The daemon must resolve the import cross-connection and ship the
    // SESSION-WIDE identity — (exporting channel id, exporting surface
    // id) — as a foreign_parent unit, which the replica hands its view
    // exactly as wlapp latches it. tl_parent staying 0 is the proof
    // this relation came from the foreign path, not from an
    // xdg_toplevel.set_parent the compositor happened to honor (the
    // historical apparently-wired case).
    pumpUntil(allocator, &v1, &watch, FpWant{ .min_count = 1, .conn = chan_a, .parent = 6 }, condFp, "cross-connection foreign_parent never reached the viewer");
    if (watch.fp_sid != 16) fail("foreign_parent unit names the wrong child surface");
    if (watch.fp_conn != chan_a) fail("foreign_parent unit names the wrong exporting channel");
    if (watch.fp_parent != 6) fail("foreign_parent unit names the wrong parent surface");
    pumpUntil(allocator, &v1, &watch, true, isModal, "set_modal never reached the replica");
    if (watch.surf(16).?.tl_parent != 0) fail("relation leaked into tl_parent — set_parent path, not foreign");
    std.debug.print("smoke-foreign: cross-connection import resolved, unit + latched view agree, modal set\n", .{});

    // ── Reattach replay: daemon state, not a transient relay ────
    // A FRESH viewer's replica must rebuild the relation and the
    // modality from the attach replay alone (state_sync v11 + the
    // daemon's retained Native.foreign_parents), proving the daemon
    // holds this durably rather than having merely passed bytes along.
    {
        var v2 = muxrig.connect(RIG, allocator, sock_path, "v2");
        defer v2.deinit();
        muxrig.tell(RIG, &v2, .attach, .{ .name = "one" }, .snapshot, "v2");
        var watch2 = Watch.init(allocator, chan_b);
        defer watch2.deinit();
        watch2.bind();
        const Cond = struct {
            fn f(_: void, w: *Watch) bool {
                const s = w.surf(16) orelse return false;
                return s.foreign_parent != 0 and s.modal;
            }
        };
        pumpUntil(allocator, &v2, &watch2, {}, Cond.f, "reattach replay never rebuilt the foreign relation");
        const s = watch2.surf(16).?;
        if (s.foreign_parent != 6 or s.foreign_parent_conn != chan_a or !s.foreign_parent_remote)
            fail("replayed foreign relation wrong");
        if (!s.modal) fail("replayed modality wrong");
        muxrig.tell(RIG, &v2, .detach, .{}, .ok, "v2");
    }
    std.debug.print("smoke-foreign: reattach replay rebuilt relation + modality in a fresh replica\n", .{});

    // ── Revocation 1: the exported surface dies ─────────────────
    // B is IDLE (sends nothing): its `destroyed` sits queued on a
    // brain nobody feeds unless the daemon's per-tick sweep
    // (foreign_flush_pending → flushPendingBrains) flushes it. The
    // 15s receive timeout turns a regressed sweep into a failure.
    const clear1_count = watch.cb_count + 1;
    a.req(8, 0, .{}); // xdg_toplevel.destroy
    a.req(7, 0, .{}); // xdg_surface.destroy
    a.req(6, 0, .{}); // wl_surface.destroy
    _ = b.event(19, 0, "zxdg_imported_v2.destroyed, though it sends nothing itself");
    pumpUntil(allocator, &v1, &watch, FpWant{ .min_count = clear1_count, .conn = 0, .parent = 0 }, condFp, "surface death never cleared the importer's relation");
    if (watch.fp_sid != 16 or watch.fp_conn != 0 or watch.fp_parent != 0)
        fail("clearing foreign_parent unit wrong");
    std.debug.print("smoke-foreign: exported surface death revoked the idle importer (sweep flushed)\n", .{});

    // ── Revocation 2: the exporting CLIENT vanishes ─────────────
    // A second exporter connection, a fresh handle, a fresh import —
    // then the exporter's socket just closes, no destructors. The
    // idle importer must still be told, again via the sweep.
    {
        var a2 = App.connect(allocator, one_disp);
        const chan_a2 = awaitChanOpen(allocator, &v1, &watch);
        setupBase(&a2, 6, 7, 8);
        a2.bind(25, "zxdg_exporter_v2", 1, 5);
        var h2_buf: [wlcomp.foreign_handle_len]u8 = undefined;
        const h2 = exportToplevel(&a2, 5, 9, 6, &h2_buf);
        const set2_count = watch.cb_count + 1;
        importToplevel(&b, 5, 20, h2, 16);
        pumpUntil(allocator, &v1, &watch, FpWant{ .min_count = set2_count, .conn = chan_a2, .parent = 6 }, condFp, "second cross-connection relation never resolved");
        const clear2_count = watch.cb_count + 1;
        a2.deinit();
        _ = b.event(20, 0, "zxdg_imported_v2.destroyed, when the exporter vanished");
        pumpUntil(allocator, &v1, &watch, FpWant{ .min_count = clear2_count, .conn = 0, .parent = 0 }, condFp, "vanished exporter never cleared the relation");
    }
    std.debug.print("smoke-foreign: exporter vanishing (no destructors) revoked the idle importer\n", .{});

    // ── Modality can be unset ───────────────────────────────────
    b.req(11, 2, .{}); // xdg_dialog_v1.unset_modal
    pumpUntil(allocator, &v1, &watch, false, isModal, "unset_modal never reached the replica");

    // ── Handles are SESSION-scoped capabilities ─────────────────
    // B (session "one") exports a live toplevel; a client of session
    // "two" importing that handle must be answered `destroyed`
    // immediately, while its OWN session's handle resolves fine (the
    // control that proves "two" isn't just refusing everything).
    {
        var ctl = muxrig.connect(RIG, allocator, sock_path, "ctl");
        defer ctl.deinit();
        spawnSession(&ctl, "two");
        var two_buf: [256]u8 = undefined;
        const two_disp = muxrig.sessionWlDisplay(RIG, allocator, sock_path, "two", &two_buf);

        b.bind(25, "zxdg_exporter_v2", 1, 12);
        var h3_buf: [wlcomp.foreign_handle_len]u8 = undefined;
        const h3 = exportToplevel(&b, 12, 13, 16, &h3_buf);

        var cc = App.connect(allocator, two_disp);
        defer cc.deinit();
        setupBase(&cc, 6, 7, 8);
        addToplevel(&cc, 30, 31, 32);
        cc.bind(26, "zxdg_importer_v2", 1, 5);
        cc.bind(25, "zxdg_exporter_v2", 1, 12);
        importToplevel(&cc, 5, 21, h3, null);
        if (!destroyedBeforeSync(&cc, 21, 40))
            fail("a session-one handle resolved in session two — handles leak across sessions");
        var h4_buf: [wlcomp.foreign_handle_len]u8 = undefined;
        const h4 = exportToplevel(&cc, 12, 13, 6, &h4_buf);
        importToplevel(&cc, 5, 22, h4, 30);
        if (destroyedBeforeSync(&cc, 22, 41))
            fail("session two revoked its own live handle — the scope test proves nothing");

        muxrig.tell(RIG, &ctl, .kill, .{ .name = "two" }, .ok, "ctl");
    }
    std.debug.print("smoke-foreign: handles are session-scoped (foreign import refused, own import live)\n", .{});

    // ── Teardown + leak check ───────────────────────────────────
    b.vanish();
    muxrig.once(RIG, allocator, sock_path, .kill, .{ .name = "one" }, .ok, "kill one");
    // V1 was attached: the kill must surface as GONE there.
    (v1.recvExpectFor(&.{.gone}, patience.wait(15_000)) catch fail("kill never surfaced as GONE on the attached viewer")).deinit(allocator);
    muxrig.shutdown(RIG, allocator, sock_path);
    v1.deinit();
    muxrig.waitBroker(RIG, bpid, 10_000);
    muxrig.tidy(RIG, std.fs.path.dirname(sock_path).?);

    std.debug.print("smoke-foreign: PASS\n", .{});
    return 0;
}
