//! Shared smoke stage: MCP-client backlog gap + live-mirror resync.
//!
//! Regression for the stale-screenshot bug (SDL2 apps under MCP): an
//! "mcp"-kind client that stops draining while the app keeps
//! committing must (a) stop being streamed to once its queue crosses
//! the backlog cap — marked by a `native_gap` frame — instead of
//! accumulating a mile of stale frames, and (b) on draining, receive
//! a replay of the LIVE pool mirror terminated by `native_sync`, so
//! its next capture shows "now", not a whole-screens-old frame.
//!
//! Run by BOTH smoke-mux AND smoke-broker (a real broker process,
//! exec'd or forked): the original fix tested clean in-process while
//! broker mode — the mode `sketerm mcp` isolation actually uses —
//! dropped the client's attach kind in the worker handoff, so the
//! whole mcp-gated policy silently never engaged.

const std = @import("std");
const c = @import("c.zig").c;
const muxrig = @import("smoke/muxrig.zig");
const patience = @import("smoke/patience.zig");
const wlscript = @import("smoke/wlscript.zig");
const wire = @import("mux/wire.zig");
const wlpipe = @import("wlhost/pipe.zig");
const wlpixcodec = @import("wlhost/pixcodec.zig");

const RIG = "smoke backlog stage";

fn fail(comptime msg: []const u8) noreturn {
    std.debug.print(RIG ++ ": FAIL: " ++ msg ++ "\n", .{});
    std.process.exit(1);
}

/// Return once the brain has done all the app asked for so far. The
/// answer is told from what else waits on this socket by its object.
fn synced(app: *wlscript.App, callback: u32) void {
    app.req(1, 0, .{callback}); // wl_display.sync
    _ = app.event(callback, 0, "the answer to its sync (daemon stalled)");
}

/// Bytes that do not deflate, the same for the same `seed`.
fn fillRandom(buf: []u8, seed: u64) void {
    var rng = seed;
    for (buf) |*b| {
        rng ^= rng << 13;
        rng ^= rng >> 7;
        rng ^= rng << 17;
        b.* = @truncate(rng);
    }
}

pub fn run(allocator: std.mem.Allocator, sock_path: []const u8) void {
    var conn = muxrig.connect(RIG, allocator, sock_path, "viewer");
    defer conn.deinit();
    muxrig.tell(RIG, &conn, .spawn, .{
        .name = "bkapp",
        .argv = [_][]const u8{ "/bin/sleep", "60" },
        .rows = @as(u16, 10),
        .cols = @as(u16, 40),
        .app = true,
    }, .ok, "viewer");
    // The attach KIND is the load-bearing bit: only "mcp" clients get
    // the gap/resync policy, and broker mode must carry it through
    // the worker handoff.
    muxrig.tell(RIG, &conn, .attach, .{ .name = "bkapp", .kind = "mcp" }, .snapshot, "viewer");

    // Fake Wayland app on the session's display socket.
    var disp_buf: [256]u8 = undefined;
    var app = wlscript.App.connect(allocator, muxrig.sessionWlDisplay(RIG, allocator, sock_path, "bkapp", &disp_buf));
    defer app.deinit();

    // 128x128 XRGB buffer = 64KB per full-copy commit; the pool file
    // stays open so content can be rewritten between commits.
    const POOL_SIZE: usize = 64 * 1024;
    var tmp_buf: [128]u8 = undefined;
    const tmp_path = std.fmt.bufPrintSentinel(&tmp_buf, "/tmp/sketerm-bk-smoke-{d}-pool", .{c.getpid()}, 0) catch unreachable;
    const pool_fd = c.open(tmp_path.ptr, c.O_RDWR | c.O_CREAT | c.O_TRUNC, @as(c.mode_t, 0o600));
    if (pool_fd < 0) fail("pool open");
    defer _ = c.close(pool_fd);
    _ = c.unlink(tmp_path.ptr);
    // Incompressible content: the flood must defeat the pixel codec,
    // or 250 commits of constant pixels would deflate under the cap.
    const pool_random = allocator.alloc(u8, POOL_SIZE) catch fail("oom");
    defer allocator.free(pool_random);
    fillRandom(pool_random, 0x9e3779b97f4a7c15);
    if (c.pwrite(pool_fd, pool_random.ptr, POOL_SIZE, 0) != POOL_SIZE) fail("pool fill");

    app.put(1, 1, .{2}); // get_registry(2)
    app.put(2, 0, .{ 2, "wl_shm", 1, 3 });
    app.put(2, 0, .{ 1, "wl_compositor", 4, 6 });
    app.flush();
    app.reqFd(3, 0, .{ 4, POOL_SIZE }, pool_fd); // create_pool(4)
    app.put(4, 0, .{ 5, 0, 128, 128, 512, 1 }); // create_buffer(5, 0, 128x128, stride 512, xrgb)
    app.put(6, 0, .{7}); // create_surface(7)
    app.put(7, 1, .{ 5, 0, 0 }); // attach(5)
    app.put(7, 6, .{}); // commit
    app.flush();

    // Streaming sanity: the first commit reaches the mcp client.
    {
        var chan = wlscript.Channel.init(&conn);
        defer chan.deinit();
        chan.request(7, 6, "the first commit");
    }

    // FLOOD while the client stalls: 250 x 64KB incompressible full
    // copies ≈ 16MB — far past the mcp backlog cap.
    for (0..250) |_| app.put(7, 6, .{});
    app.flush();
    // Barrier BEFORE swapping content: the daemon must have processed
    // (and encoded) the flood against the random bytes, or the pool
    // would already hold the final pattern when it reads the commits
    // and every "flood" copy would deflate under the cap.
    synced(&app, 99);

    // The FINAL content ("what the app shows now") — also
    // incompressible, but a DIFFERENT deterministic sequence — then
    // one more commit and a second barrier.
    const final_pat = allocator.alloc(u8, POOL_SIZE) catch fail("oom");
    defer allocator.free(final_pat);
    fillRandom(final_pat, 0x2545f4914f6cdd1d);
    if (c.pwrite(pool_fd, final_pat.ptr, POOL_SIZE, 0) != POOL_SIZE) fail("final fill");
    app.put(7, 6, .{});
    synced(&app, 100);

    // Drain. Expect: (stale frames…) native_gap, then NOTHING more of
    // the flood; once we've caught up, the replay: chan_open again,
    // pool bytes == FINAL pattern, a state_sync unit, native_sync.
    var saw_gap = false;
    var saw_sync = false;
    var saw_reopen = false;
    var saw_state_sync = false;
    var replay = wlscript.Units{ .allocator = allocator };
    defer replay.deinit();
    var shadow = allocator.alloc(u8, POOL_SIZE) catch fail("oom");
    defer allocator.free(shadow);
    @memset(shadow, 0);
    while (!saw_sync) {
        const f = conn.recvFrame() catch fail("drain read (native_sync never arrived)");
        defer f.deinit(allocator);
        switch (f.ftype) {
            .native_gap => saw_gap = true,
            .native_sync => saw_sync = true,
            .chan_open => {
                if (saw_gap) {
                    const open = wire.decodeChanOpen(f.payload) orelse fail("reopen decode");
                    if (open.kind == .wayland_native) saw_reopen = true;
                }
            },
            .chan_data => {
                if (!saw_reopen) continue; // pre-gap stale frames
                replay.add(f.payload[4..]);
                while (replay.next()) |unit| switch (unit.tag) {
                    .pool_update_c => {
                        const upd = wlpipe.decodePoolUpdateC(unit.payload) orelse fail("replay update");
                        if (upd.pool == 4 and upd.offset + upd.body.raw_len <= POOL_SIZE) {
                            const dst = shadow[upd.offset..][0..upd.body.raw_len];
                            wlpixcodec.decodeBody(upd.body, dst) catch fail("replay decode");
                        }
                    },
                    .state_sync => saw_state_sync = true,
                    else => {},
                };
            },
            else => {},
        }
    }
    if (!saw_gap) fail("native_gap never sent (backlog cap not enforced for mcp client — kind lost?)");
    if (!saw_reopen) fail("replay chan_open missing after drain");
    if (!saw_state_sync) fail("replay state_sync missing");
    if (!std.mem.eql(u8, shadow, final_pat)) fail("replay pool bytes are not the LIVE mirror (stale screenshot regression)");
    std.debug.print("smoke backlog stage: mcp gap + live-mirror resync ok\n", .{});

    // Tear the session down over a FRESH connection (in broker mode
    // the attached conn is served by the worker, which owns no
    // routing); the attached client still gets `gone`.
    muxrig.once(RIG, allocator, sock_path, .kill, .{ .name = "bkapp" }, .ok, "kill");
    (conn.recvExpectFor(&.{.gone}, patience.wait(15_000)) catch fail("gone never arrived after kill")).deinit(allocator);
}
