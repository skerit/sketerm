//! Mux daemon end-to-end smoke (headless, no display needed): a real
//! broker + a real client over a temp socket, in parts (`Parts`) with a
//! broker each. BASE exercises spawn, attach (snapshot), live event
//! stream applied to a client-side Screen, detach/reattach with content
//! intact, resize, list, kill. `zig build smoke-mux`.

const std = @import("std");
const c = @import("c.zig").c;
const platform = @import("util/platform.zig");
const client_mod = @import("mux/client.zig");
const muxrig = @import("smoke/muxrig.zig");
const patience = @import("smoke/patience.zig");
const rigparts = @import("smoke/parts.zig");
const wlscript = @import("smoke/wlscript.zig");
const clock = @import("util/clock.zig");
const pathz = @import("util/pathz.zig");
const lifetime = @import("util/lifetime.zig");
const wire = @import("mux/wire.zig");
const wlwire = @import("wlhost/wire.zig");
const wlpipe = @import("wlhost/pipe.zig");
const wlpixcodec = @import("wlhost/pixcodec.zig");
const wlprotocol = @import("wlhost/protocol.zig");
const wldmabuf = @import("wlhost/dmabuf.zig");
const Compositor = @import("wlhost/compositor.zig").Compositor;
const native_endian = @import("builtin").cpu.arch.endian();
const snapshot = @import("mux/snapshot.zig");

fn fail(comptime msg: []const u8) noreturn {
    std.debug.print("smoke-mux: FAIL: " ++ msg ++ "\n", .{});
    std.process.exit(1);
}

const RIG = "smoke-mux";
const MARKER = "mux-smoke-7311";

fn negotiationStage(allocator: std.mem.Allocator, sock_path: []const u8) void {
    // A future client with no shared core can still list sessions; attach is
    // refused without mutating the daemon or its sessions.
    var future = client_mod.Conn.connect(allocator, sock_path) catch fail("neg future connect");
    defer future.deinit();
    future.sendJson(.hello, .{
        .proto = @as(u32, wire.PROTO_VERSION + 3),
        .min_proto = @as(u32, wire.PROTO_VERSION + 1),
        .negotiation = @as(u8, 1),
        .snapshot_max = snapshot.SNAPSHOT_VERSION,
    }) catch fail("neg future hello");
    expectReply(&future, .welcome, "\"proto\":0", "neg future overlap");
    future.sendFrame(.list, "") catch fail("neg future list");
    expectReply(&future, .welcome, "\"smoke\"", "neg future list lost sessions");
    muxrig.tell(RIG, &future, .attach, .{ .name = "smoke" }, .err, "neg future");

    var legacy_future = client_mod.Conn.connect(allocator, sock_path) catch fail("neg legacy future connect");
    defer legacy_future.deinit();
    legacy_future.sendJson(.hello, .{ .proto = wire.PROTO_VERSION + 3 }) catch fail("neg legacy future hello");
    expectReply(&legacy_future, .welcome, "\"proto\":0", "neg legacy future clamped");
    legacy_future.sendFrame(.shutdown, "") catch fail("neg legacy future shutdown send");
    expectReply(&legacy_future, .err, "", "neg legacy future shutdown not refused");

    // Protocol 1 cannot identify which historical snapshot revision it reads.
    // Keep discovery available, but do not guess and corrupt its stream.
    var v1 = client_mod.Conn.connect(allocator, sock_path) catch fail("neg v1 connect");
    defer v1.deinit();
    v1.sendJson(.hello, .{ .proto = @as(u32, 1) }) catch fail("neg v1 hello");
    expectReply(&v1, .welcome, "\"proto\":0", "neg v1 ambiguity");
    muxrig.tell(RIG, &v1, .attach, .{ .name = "smoke" }, .err, "neg v1");

    // Optional-format negotiation can select an older snapshot body while
    // keeping the current core protocol.
    var legacy = client_mod.Conn.connect(allocator, sock_path) catch fail("neg legacy connect");
    defer legacy.deinit();
    legacy.sendJson(.hello, .{
        .proto = wire.PROTO_VERSION,
        .min_proto = @as(u32, 1),
        .negotiation = @as(u8, 1),
        .snapshot_max = @as(u8, 3),
        .native_state_max = @as(u8, 0),
        .audio = false,
        .winstream = false,
    }) catch fail("neg legacy hello");
    expectReply(&legacy, .welcome, "\"snapshot\":3", "neg snapshot max ignored");
    legacy.sendJson(.attach, .{ .name = "smoke" }) catch fail("neg legacy attach");
    const snap = legacy.recvExpect(&.{.snapshot}) catch fail("neg legacy snapshot");
    const envelope = snapshot.peelEnvelope(snap.payload) catch fail("neg legacy envelope");
    if (std.mem.readInt(u32, envelope.body[0..4], .little) != 3) fail("neg legacy snapshot body");
    snap.deinit(allocator);
}

/// A client that never sends a hello (the quick CLI send/get-text/kill
/// connections of every released build) is served with the documented
/// legacy defaults — spawn, kill, and attach must all work, and the
/// snapshot body must be the legacy revision its decoders accept.
/// Runs late: its extra session must not shift the Wayland display
/// ordinals earlier stages hard-code.
fn noHelloStage(allocator: std.mem.Allocator, sock_path: []const u8) void {
    var nohello = client_mod.Conn.connect(allocator, sock_path) catch fail("nohello connect");
    defer nohello.deinit();
    muxrig.tell(RIG, &nohello, .spawn, .{
        .name = "nohello",
        .argv = [_][]const u8{ "/bin/sleep", "30" },
        .rows = @as(u16, 24),
        .cols = @as(u16, 80),
    }, .ok, "nohello");
    nohello.sendJson(.attach, .{ .name = "nohello" }) catch fail("nohello attach");
    const nh_snap = nohello.recvExpect(&.{.snapshot}) catch fail("nohello attach refused");
    const nh_env = snapshot.peelEnvelope(nh_snap.payload) catch fail("nohello envelope");
    if (std.mem.readInt(u32, nh_env.body[0..4], .little) != 3) fail("nohello snapshot body");
    nh_snap.deinit(allocator);
    nohello.sendJson(.detach, .{}) catch fail("nohello detach");
    muxrig.tell(RIG, &nohello, .kill, .{ .name = "nohello" }, .ok, "nohello");
    std.debug.print("smoke-mux: no-hello legacy client served ok\n", .{});
}

/// 2x2 solid-red RGBA file for the t=f image stage.
fn writeRedRgba(path: []const u8) !void {
    var z_buf: [4096]u8 = undefined;
    const p = try pathz.pathZ(&z_buf, path);
    const fp = c.fopen(p, "wb") orelse return error.OpenFailed;
    defer _ = c.fclose(fp);
    const px = std.mem.asBytes(&@as([4][4]u8, @splat(.{ 0xff, 0, 0, 0xff })));
    if (c.fwrite(px, 1, px.len, fp) != px.len) return error.WriteFailed;
}

/// Native app pipe: a fake Wayland app drives the daemon's display
/// socket directly (registry binds, shm pool over SCM_RIGHTS,
/// buffer, attach+commit) and the attached client must receive the
/// pipe-unit stream: every message relayed, pool mirror announced,
/// committed pixels replicated. Then one event flows back down.
fn nativePipeStage(allocator: std.mem.Allocator, conn: *client_mod.Conn, sock_path: []const u8) void {
    muxrig.limitSilence(conn.fd);
    var disp_buf: [256]u8 = undefined;
    var app = wlscript.App.connect(allocator, muxrig.sessionWlDisplay(RIG, allocator, sock_path, "smoke", &disp_buf));
    defer app.deinit();
    var chan = wlscript.Channel.init(conn);
    defer chan.deinit();

    // The shm "pool": a regular temp file works like a memfd here.
    var pool_bytes: [64]u8 = undefined;
    for (&pool_bytes, 0..) |*b, i| b.* = @intCast(i);
    const pool_fd = unlinkedFile(&pool_bytes);

    app.put(1, 1, .{2}); // wl_display.get_registry(2)
    // The brain resolves binds strictly against the globals it advertises.
    app.put(2, 0, .{ 2, "wl_shm", 1, 3 });
    app.put(2, 0, .{ 1, "wl_compositor", 4, 6 });
    app.flush();
    app.reqFd(3, 0, .{ 4, pool_bytes.len }, pool_fd); // wl_shm.create_pool(4, fd, 64)
    _ = c.close(pool_fd);
    app.put(4, 0, .{ 5, 0, 4, 4, 16, 1 }); // wl_shm_pool.create_buffer(5, 0, 4x4, stride 16, xrgb)
    app.put(6, 0, .{7}); // wl_compositor.create_surface(7)
    app.put(7, 1, .{ 5, 0, 0 }); // wl_surface.attach(5)
    app.put(7, 6, .{}); // wl_surface.commit
    app.flush();
    const sent = 8;

    // The commit is the last of it: everything before was passed on.
    var relayed: usize = 0;
    var pool_meta_ok = false;
    var pixels: std.ArrayList(u8) = .empty;
    defer pixels.deinit(allocator);
    while (true) {
        const unit = chan.next("the app's commit");
        switch (unit.tag) {
            .wl_msg => {
                relayed += 1;
                const h = wlscript.requestOf(unit).?;
                if (h.object == 7 and h.opcode == 6) break;
            },
            .pool_create => {
                const meta = wlpipe.decodePoolMeta(unit.payload) orelse fail("pool meta");
                if (meta.pool == 4 and meta.size == 64) pool_meta_ok = true;
            },
            .pool_update => {
                const upd = wlpipe.decodePoolUpdate(unit.payload) orelse fail("pool update");
                if (upd.pool != 4) fail("pool update id");
                if (upd.offset != pixels.items.len) fail("pool update offset");
                pixels.appendSlice(allocator, upd.bytes) catch fail("oom");
            },
            .pool_update_c => {
                const upd = wlpipe.decodePoolUpdateC(unit.payload) orelse fail("pool update c");
                if (upd.pool != 4) fail("pool update c id");
                if (upd.offset != pixels.items.len) fail("pool update c offset");
                const dst = pixels.addManyAsSlice(allocator, upd.body.raw_len) catch fail("oom");
                wlpixcodec.decodeBody(upd.body, dst) catch fail("pool update c decode");
            },
            else => {},
        }
    }
    if (relayed != sent) fail("native pipe: relayed message count wrong");
    if (!pool_meta_ok) fail("native pipe: pool_create side-band missing");
    if (!std.mem.eql(u8, pixels.items, &pool_bytes)) fail("native pipe: committed pixels wrong");

    // Clipboard, daemon-level. PASTE: the GUI announces an offer,
    // the app receive()s with a pipe fd the daemon must hold until
    // the GUI's clip_data arrives. COPY: the GUI sends clip_send,
    // the daemon pipes a wl_data_source.send to the app, and the
    // app's bytes come back up as a clip_data unit.
    app.bind(6, "wl_data_device_manager", 1, 20);
    app.req(20, 1, .{ 21, 0 }); // get_data_device(21, no seat)
    // Only then does the daemon's tracker know object 21 (the GUI too
    // learns ids from relayed messages).
    chan.request(20, 1, "get_data_device");
    // The viewer announces a host selection; the daemon BRAIN creates the
    // server-side offer and emits data_offer/offer/selection to the app.
    chan.send(.offer_selection, TEXT_MIME);
    paste(&app, &chan, awaitOffer(&app, 21, 5), 1, "PASTE-42");
    app.req(20, 0, .{22}); // create_data_source(22)
    copy(&app, &chan, 22, 1, "COPY-7");
    std.debug.print("smoke-mux: clipboard paste+copy round-trip ok\n", .{});

    // Surface-less clipboard (wlr-data-control): same daemon plumbing,
    // but the `send`/`receive` opcodes differ from wl_data_device and
    // the daemon must pick them by the source's tracked interface.
    app.bind(12, "zwlr_data_control_manager_v1", 1, 30);
    app.req(30, 1, .{ 31, 0 }); // get_data_device(31, no seat)
    chan.request(30, 1, "the data-control get_data_device");
    // No intent needed: the data-control protocol requires the compositor
    // to announce the current selection right after get_data_device.
    paste(&app, &chan, awaitOffer(&app, 31, 1), 0, "DC-PASTE");
    app.req(30, 0, .{32}); // create_data_source(32)
    // The daemon must know that 32 is a data-control source BEFORE
    // clip_send arrives, or it cannot pick the opcode.
    chan.request(30, 0, "the data-control create_data_source");
    copy(&app, &chan, 32, 0, "DC-COPY");
    std.debug.print("smoke-mux: wlr-data-control surfaceless clipboard round-trip ok\n", .{});

    // A raw wl_msg from a viewer must be DROPPED (the daemon brain is the
    // only protocol driver: a replica answering too would double-drive the
    // app). Of the two things sent here only the second may arrive.
    var forged: [64]u8 = undefined;
    chan.send(.wl_msg, wlscript.message(&forged, 3, 0, .{1})); // wl_shm.format(1)
    chan.send(.offer_selection, TEXT_MIME);
    while (true) {
        const e = app.next("the selection sent after the forged event");
        if (e.object == 3) fail("forged viewer wl_msg reached the app (v5 must drop it)");
        if (e.object == 21 and e.opcode == 5) break;
    }
    std.debug.print("smoke-mux: forged viewer event dropped ok\n", .{});

    // An actual non-negotiating protocol-5 viewer must receive the historical
    // v6 state blob, not be silently excluded by the current v7 capability.
    var legacy = client_mod.Conn.connect(allocator, sock_path) catch fail("v5 native connect");
    defer legacy.deinit();
    muxrig.limitSilence(legacy.fd);
    legacy.sendJson(.hello, .{ .proto = @as(u32, 5) }) catch fail("v5 native hello");
    const welcome = legacy.recvExpect(&.{.welcome}) catch fail("v5 native welcome");
    defer welcome.deinit(allocator);
    if (std.mem.indexOf(u8, welcome.payload, "\"native_state\":6") == null) fail("v5 native capability");
    muxrig.tell(RIG, &legacy, .attach, .{ .name = "smoke" }, .snapshot, "v5 native");
    var replay = wlscript.Channel.init(&legacy);
    defer replay.deinit();
    while (true) {
        const unit = replay.next("the state of a protocol-5 viewer");
        if (unit.tag != .state_sync) continue;
        if (unit.payload.len == 0 or unit.payload[0] != 6) fail("v5 native state version");
        break;
    }
    std.debug.print("smoke-mux: protocol-5 native state downgrade ok\n", .{});
}

const TEXT_MIME = "text/plain;charset=utf-8";

/// A file with these bytes and no name; the caller closes it.
fn unlinkedFile(content: []const u8) c_int {
    var buf: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "/tmp/sketerm-mux-smoke-{d}-pool", .{c.getpid()}, 0) catch unreachable;
    const fd = c.open(path.ptr, c.O_RDWR | c.O_CREAT | c.O_TRUNC, @as(c.mode_t, 0o600));
    if (fd < 0) fail("pool file open");
    _ = c.unlink(path.ptr);
    overwrite(fd, content);
    return fd;
}

fn overwrite(fd: c_int, content: []const u8) void {
    if (c.pwrite(fd, content.ptr, content.len, 0) != content.len) fail("pool file write");
}

/// The offer `device` announces before its selection event (`selection`).
fn awaitOffer(app: *wlscript.App, device: u32, selection: u16) u32 {
    var offer: u32 = 0;
    while (true) {
        const e = app.from(device, "a clipboard offer");
        if (e.opcode == 0 and e.body.len >= 4) offer = std.mem.readInt(u32, e.body[0..4], native_endian);
        if (e.opcode != selection) continue;
        if (offer == 0) fail("brain never announced a data offer");
        return offer;
    }
}

/// The app asks for the offer with request `receive`; the viewer answers
/// with `text`, which the app must read to its end.
fn paste(app: *wlscript.App, chan: *wlscript.Channel, offer: u32, receive: u16, comptime text: []const u8) void {
    var ends: [2]c_int = undefined;
    if (c.pipe(&ends) != 0) fail("paste pipe");
    defer _ = c.close(ends[0]);
    app.reqFd(offer, receive, .{TEXT_MIME}, ends[1]);
    _ = c.close(ends[1]);
    chan.request(offer, receive, "the app's paste of " ++ text);
    chan.send(.clip_data, text);
    var got: [32]u8 = undefined;
    const n = c.read(ends[0], &got, got.len);
    if (n != text.len or !std.mem.eql(u8, got[0..text.len], text)) fail("paste bytes wrong: " ++ text);
    if (c.read(ends[0], &got, got.len) != 0) fail("paste fd not closed: " ++ text);
}

/// The viewer asks for what the app's `source` holds; the daemon must ask
/// the app for it with event `send`, and pass on the `text` it writes.
fn copy(app: *wlscript.App, chan: *wlscript.Channel, source: u32, send: u16, comptime text: []const u8) void {
    var ask: [4 + TEXT_MIME.len]u8 = undefined;
    std.mem.writeInt(u32, ask[0..4], source, .little);
    @memcpy(ask[4..], TEXT_MIME);
    chan.send(.clip_send, &ask);
    if (app.from(source, "the request for " ++ text).opcode != send) fail("the source was asked for " ++ text ++ " with the wrong opcode");
    const fd = app.takeFd("the request for " ++ text);
    if (c.write(fd, text.ptr, text.len) != text.len) fail("copy write");
    _ = c.close(fd);
    chan.clip(text, "the copied " ++ text);
}

/// Waits for the advertised linux-dmabuf global and returns the version
/// it was announced at (4 only where the daemon resolved a DRM render
/// node).
fn awaitDmabufGlobal(app: *wlscript.App) u32 {
    while (true) {
        var args = wlwire.ArgIter.init(app.event(2, 0, "the linux-dmabuf global"), "usu");
        const name = arg(&args).uint;
        const interface = arg(&args).string orelse continue;
        const version = arg(&args).uint;
        if (name != 22 or !std.mem.eql(u8, interface, "zwp_linux_dmabuf_v1")) continue;
        if (version < 3) fail("linux-dmabuf announced below v3");
        return version;
    }
}

fn arg(args: *wlwire.ArgIter) wlwire.Arg {
    return (args.next() catch null) orelse fail("an event is shorter than its signature");
}

/// Scripted linux-dmabuf v4 feedback: bind v4, ask for the default
/// feedback and prove the daemon materialized a real format-table fd
/// whose contents are the tranche the tranche_formats indices point
/// at. This is the mpv/mesa path (they bind v4 and block on `done`),
/// and the fd side-band it needs cannot be covered by unit tests.
fn feedbackStage(app: *wlscript.App) void {
    app.bind(22, "zwp_linux_dmabuf_v1", 4, 100);
    app.req(100, 2, .{101}); // get_default_feedback(101)

    var table_fd: c_int = -1;
    defer if (table_fd >= 0) {
        _ = c.close(table_fd);
    };
    var table_size: u32 = 0;
    var main_device: u64 = 0;
    var indices: usize = 0;
    var saw_tranche_done = false;
    while (true) {
        const e = app.from(101, "the end of the dmabuf feedback");
        switch (e.opcode) {
            0 => break, // done
            1 => { // format_table(fd, size)
                if (table_fd >= 0) fail("more than one feedback fd");
                table_fd = app.takeFd("format_table");
                var args = wlwire.ArgIter.init(e.body, "u");
                table_size = arg(&args).uint;
            },
            2, 4 => { // main_device / tranche_target_device
                var args = wlwire.ArgIter.init(e.body, "a");
                const arr = arg(&args).array;
                if (arr.len != 8) fail("device array is not a dev_t");
                const dev = std.mem.readInt(u64, arr[0..8], native_endian);
                if (dev == 0) fail("feedback announced a null main device");
                if (e.opcode == 2) main_device = dev else if (dev != main_device)
                    fail("tranche targets a device other than the main one");
            },
            3 => saw_tranche_done = true,
            5 => { // tranche_formats
                var args = wlwire.ArgIter.init(e.body, "a");
                const arr = arg(&args).array;
                if (arr.len % 2 != 0) fail("tranche_formats is not a u16 array");
                indices = arr.len / 2;
                for (0..indices) |i| {
                    if (std.mem.readInt(u16, arr[i * 2 ..][0..2], native_endian) != i) fail("tranche index does not address the table");
                }
            },
            else => {},
        }
    }

    if (!saw_tranche_done) fail("feedback done without a tranche");
    if (table_fd < 0) fail("format_table arrived without an fd");
    if (table_size == 0 or table_size % wldmabuf.table_entry_size != 0)
        fail("format_table size is not a whole number of entries");
    if (indices != table_size / wldmabuf.table_entry_size)
        fail("tranche does not cover the table");

    const mapped = c.mmap(null, table_size, c.PROT_READ, c.MAP_PRIVATE, table_fd, 0);
    if (mapped == c.MAP_FAILED) fail("format_table fd is not mappable");
    defer _ = c.munmap(mapped, table_size);
    const bytes = @as([*]const u8, @ptrCast(mapped))[0..table_size];
    const saw_linear_xrgb = for (0..indices) |entry| {
        const at = entry * wldmabuf.table_entry_size;
        const format = std.mem.readInt(u32, bytes[at..][0..4], native_endian);
        const modifier = std.mem.readInt(u64, bytes[at + 8 ..][0..8], native_endian);
        if (format == wldmabuf.DRM_FORMAT_XRGB8888 and modifier == wldmabuf.DRM_FORMAT_MOD_LINEAR) break true;
    } else false;
    if (!saw_linear_xrgb) fail("format table lacks the guaranteed LINEAR XRGB tuple");
    std.debug.print(
        "smoke-mux: linux-dmabuf v4 feedback ok ({d} table entries, main_device {d})\n",
        .{ indices, main_device },
    );
}

/// Scripted linux-dmabuf import through the daemon, including durable replay.
fn dmabufStage(allocator: std.mem.Allocator, conn: *client_mod.Conn, sock_path: []const u8) void {
    var disp_buf: [256]u8 = undefined;
    var app = wlscript.App.connect(allocator, muxrig.sessionWlDisplay(RIG, allocator, sock_path, "smoke", &disp_buf));
    defer app.deinit();
    var chan = wlscript.Channel.init(conn);
    defer chan.deinit();

    app.req(1, 1, .{2}); // get_registry(2), then prove gpu=true really exposed global 22.
    const version = awaitDmabufGlobal(&app);
    // v4 feedback rides its own object; check it before the v3
    // import script below re-uses id 3 for a v3 bind.
    if (version >= 4) feedbackStage(&app) else std.debug.print("smoke-mux: linux-dmabuf v3 (no DRM render node) — feedback stage skipped\n", .{});

    app.bind(1, "wl_compositor", 4, 3);
    app.bind(22, "zwp_linux_dmabuf_v1", 3, 4);
    app.bind(2, "wl_shm", 1, 8);
    app.req(4, 1, .{5}); // create_params(5)

    // Offset 4, 8 bytes of pixels per row, and 4 bytes of padding.
    const first = PaddedImage.of(.{ 0x11, 0x12, 0x13, 0xff, 0x21, 0x22, 0x23, 0xff, 0x31, 0x32, 0x33, 0xff, 0x41, 0x42, 0x43, 0xff });
    const second = PaddedImage.of(.{ 0x51, 0x52, 0x53, 0xff, 0x61, 0x62, 0x63, 0xff, 0x71, 0x72, 0x73, 0xff, 0x81, 0x82, 0x83, 0xff });
    const poison: [first.bytes.len]u8 = @splat(0xdd);
    const pool_fd = unlinkedFile(&first.bytes);
    defer _ = c.close(pool_fd);

    // Keep a buffer from destroyed shm pool id 6 alive, receive delete_id,
    // then legally reuse 6 for the dmabuf wl_buffer. The daemon must orphan
    // the old pool incarnation rather than rejecting the synthetic pool id.
    app.reqFd(8, 0, .{ 6, 16 }, pool_fd); // wl_shm.create_pool(6)
    app.put(6, 0, .{ 9, 0, 1, 1, 4, 1 }); // create_buffer(9)
    app.put(6, 1, .{}); // destroy pool 6
    app.flush();
    _ = app.event(1, 1, "delete_id(6)");
    app.reqFd(5, 1, .{ 0, 4, 12, 0, 0 }, pool_fd); // add(fd, plane 0, offset 4, stride 12, LINEAR)
    app.put(5, 3, .{ 6, 2, 2, wlprotocol.DRM_FORMAT_XRGB8888, 0 }); // create_immed(buffer 6, 2x2 XR24)
    app.put(3, 0, .{7}); // create_surface(7)
    showDmabuf(&app);

    // Live stream: tight pixel units must precede the relayed commit.
    var saw_create = false;
    var saw_update = false;
    while (true) {
        const unit = chan.next("the dmabuf commit");
        switch (unit.tag) {
            .wl_msg => {
                const h = wlscript.requestOf(unit).?;
                if (h.object == 5 and h.opcode == 3) {
                    var expected: [64]u8 = undefined;
                    if (!std.mem.eql(u8, unit.payload, wlscript.message(&expected, 5, 3, .{ 6, 2, 2, wlprotocol.DRM_FORMAT_XRGB8888, 0 })))
                        fail("dmabuf create_immed metadata wrong");
                    saw_create = true;
                }
                if (h.object == 7 and h.opcode == 6) break;
            },
            .pool_create => {
                const meta = wlpipe.decodePoolMeta(unit.payload) orelse fail("dmabuf live pool meta");
                if (meta.pool == 6 and meta.size != 16) fail("dmabuf live synthetic pool size");
            },
            .pool_update_c => {
                const upd = wlpipe.decodePoolUpdateC(unit.payload) orelse fail("dmabuf live update");
                if (upd.pool != 6) continue;
                if (upd.offset != 0 or upd.body.raw_len != 16 or upd.body.row_stride != 8) fail("dmabuf live pool is not tight");
                var pixels: [16]u8 = undefined;
                wlpixcodec.decodeBody(upd.body, &pixels) catch fail("dmabuf live pixel decode");
                if (!std.mem.eql(u8, &pixels, &first.pixels)) fail("dmabuf live pixels include offset/padding");
                saw_update = true;
            },
            else => {},
        }
    }
    if (!saw_create) fail("dmabuf create_immed was not relayed");
    if (!saw_update) fail("dmabuf commit preceded its pixel units, or they never came");
    _ = app.event(6, 0, "the release of the dmabuf buffer");

    // A damage-only commit after release must not reread producer storage.
    // Poison the source and require the relayed commit to carry no pixels.
    overwrite(pool_fd, &poison);
    app.put(7, 2, .{ 0, 0, 2, 2 }); // damage without attach
    app.put(7, 6, .{}); // commit
    app.flush();
    while (true) {
        const unit = chan.next("the dmabuf commit without attach");
        if (unit.tag == .pool_update_c) {
            const upd = wlpipe.decodePoolUpdateC(unit.payload) orelse fail("dmabuf no-attach update");
            if (upd.pool == 6) fail("dmabuf reread a released buffer without attach");
        }
        const h = wlscript.requestOf(unit) orelse continue;
        if (h.object == 7 and h.opcode == 6) break;
    }

    // Prove headless commits are captured before release and replay never
    // rereads producer storage. Detach the only viewer, commit a second image,
    // wait for release, then overwrite the source before attaching a viewer.
    muxrig.tell(RIG, conn, .detach, .{}, .ok, "dmabuf headless");
    overwrite(pool_fd, &second.bytes);
    showDmabuf(&app);
    _ = app.event(6, 0, "the release of the buffer committed without a viewer");
    overwrite(pool_fd, &poison);

    // A fresh viewer must rebuild the tight synthetic pool before state_sync.
    var viewer = muxrig.connect(RIG, allocator, sock_path, "dmabuf replay");
    defer viewer.deinit();
    muxrig.tell(RIG, &viewer, .attach, .{ .name = "smoke" }, .snapshot, "dmabuf replay");
    var replay = wlscript.Channel.init(&viewer);
    defer replay.deinit();
    var pixels: [16]u8 = @splat(0);
    var filled: usize = 0;
    var saw_pool = false;
    while (true) {
        const unit = replay.next("the state after the dmabuf replay");
        switch (unit.tag) {
            .pool_create => {
                const meta = wlpipe.decodePoolMeta(unit.payload) orelse fail("dmabuf replay pool meta");
                if (meta.pool != 6) continue;
                if (meta.size != 16) fail("dmabuf replay synthetic pool is not tight");
                saw_pool = true;
            },
            .pool_update_c => {
                const upd = wlpipe.decodePoolUpdateC(unit.payload) orelse fail("dmabuf replay update");
                if (upd.pool != 6) continue;
                if (!saw_pool or upd.offset + upd.body.raw_len > pixels.len) fail("dmabuf replay update bounds/order");
                wlpixcodec.decodeBody(upd.body, pixels[upd.offset..][0..upd.body.raw_len]) catch fail("dmabuf replay pixel decode");
                filled += upd.body.raw_len;
            },
            .state_sync => break,
            else => {},
        }
    }
    if (replay.id != chan.id) fail("dmabuf replay channel missing");
    if (!saw_pool or filled != 16 or !std.mem.eql(u8, &pixels, &second.pixels))
        fail("dmabuf replay pixels were not rebuilt before state_sync");
    muxrig.tell(RIG, &viewer, .detach, .{}, .ok, "dmabuf replay");
    muxrig.tell(RIG, conn, .attach, .{ .name = "smoke" }, .snapshot, "dmabuf original viewer");
    std.debug.print("smoke-mux: linux-dmabuf id reuse + tight pre-release headless replay ok\n", .{});
}

/// Put buffer 6 on surface 7, all of it damaged.
fn showDmabuf(app: *wlscript.App) void {
    app.put(7, 1, .{ 6, 0, 0 }); // attach
    app.put(7, 2, .{ 0, 0, 2, 2 }); // damage
    app.put(7, 6, .{}); // commit
    app.flush();
}

/// 2x2 pixels, and the same in producer storage: 4 bytes in front of them
/// and 4 behind each row.
const PaddedImage = struct {
    pixels: [16]u8,
    bytes: [28]u8,

    fn of(comptime pixels: [16]u8) PaddedImage {
        const pad: [4]u8 = @splat(0xa0);
        return .{ .pixels = pixels, .bytes = pad ++ pixels[0..8].* ++ pad ++ pixels[8..16].* ++ pad };
    }
};

/// The real-client milestone: a stock Wayland app (weston-terminal)
/// spawned in a native-pipe session, with the wlhost Compositor on
/// this end answering the protocol. Pass = a committed toplevel
/// frame with plausible dimensions reaches the view. Skipped when
/// weston-terminal isn't installed.
fn realAppStage(allocator: std.mem.Allocator, sock_path: []const u8) void {
    if (c.access("/usr/bin/weston-terminal", c.X_OK) != 0) {
        std.debug.print("smoke-mux: real-app stage SKIPPED (no weston-terminal)\n", .{});
        return;
    }
    var view = View{};
    {
        var conn = muxrig.connect(RIG, allocator, sock_path, "app-stage");
        defer conn.deinit(); // without a detach, as a GUI that crashed
        muxrig.tell(RIG, &conn, .spawn, .{
            .name = "wlapp",
            .argv = [_][]const u8{"/usr/bin/weston-terminal"},
            .rows = @as(u16, 10),
            .cols = @as(u16, 60),
            .app = true,
        }, .ok, "app-stage");
        muxrig.tell(RIG, &conn, .attach, .{ .name = "wlapp" }, .snapshot, "app-stage");
        var chan = wlscript.Channel.init(&conn);
        defer chan.deinit();

        // This compositor is a passive REPLICA: the daemon brain answers the
        // app, and input travels as seat-intent units.
        var replica = view.replica(allocator);
        defer replica.deinit();
        while (view.frames == 0) chan.feed(&replica, "a frame of weston-terminal");
        if (view.w < 100 or view.h < 100) fail("implausible toplevel size");
        if (!view.nonzero_px) fail("toplevel frame is all zeros");
        std.debug.print("smoke-mux: real app frame {d}x{d}\n", .{ view.w, view.h });

        // Keyboard input through the full pipe; expect echo redraws (frames).
        const before = view.frames;
        var units: std.ArrayList(u8) = .empty;
        defer units.deinit(allocator);
        wlpipe.appendSeatKbdEnter(&units, allocator, view.sid) catch fail("oom");
        wlpipe.appendSeatMods(&units, allocator, 0, 0, 0, 0) catch fail("oom");
        for ([_]u32{ 38, 31 }) |key| { // evdev l, s
            wlpipe.appendSeatKey(&units, allocator, key, true) catch fail("oom");
            wlpipe.appendSeatKey(&units, allocator, key, false) catch fail("oom");
        }
        chan.sendUnits(units.items);
        while (view.frames == before) chan.feed(&replica, "a redraw for the typed keys");
        std.debug.print("smoke-mux: input echo ok ({d} frames after typing)\n", .{view.frames});
    }

    // ── durability: the app must survive this client dying ──────
    // The daemon replays chan_open + pool bytes + state_sync, and the
    // replica's windows come back with pixels.
    var conn = muxrig.connect(RIG, allocator, sock_path, "reattach");
    defer conn.deinit();
    muxrig.tell(RIG, &conn, .attach, .{ .name = "wlapp" }, .snapshot, "reattach");
    var chan = wlscript.Channel.init(&conn);
    defer chan.deinit();
    view = .{};
    var replica = view.replica(allocator);
    defer replica.deinit();
    while (view.frames == 0) chan.feed(&replica, "a replayed frame (did the app die with its client, or state_sync go missing?)");
    if (!view.nonzero_px) fail("replayed frame is all zeros");
    if (view.w < 100 or view.h < 100) fail("replayed frame has implausible size");
    std.debug.print("smoke-mux: durable reattach ok ({d}x{d} replayed)\n", .{ view.w, view.h });

    // Tear the session down; the daemon must survive the app dying.
    conn.sendJson(.kill, .{ .name = "wlapp" }) catch fail("app-stage kill");
}

/// What a replica compositor shows of an app. Must not move while its replica lives.
const View = struct {
    toplevels: usize = 0,
    frames: usize = 0,
    sid: u32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    px0: u8 = 0,
    nonzero_px: bool = false,
    title_buf: [64]u8 = undefined,
    title_len: usize = 0,

    fn title(self: *const View) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    fn replica(self: *View, allocator: std.mem.Allocator) Compositor {
        var comp = Compositor.init(allocator, .{
            .ctx = self,
            .toplevel_new = onNew,
            .toplevel_title = onTitle,
            .toplevel_frame = onFrame,
        }) catch fail("replica init");
        comp.lenient = true;
        return comp;
    }

    fn of(ctx: ?*anyopaque) *View {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn onNew(ctx: ?*anyopaque, _: u32) void {
        of(ctx).toplevels += 1;
    }

    fn onTitle(ctx: ?*anyopaque, _: u32, text: []const u8) void {
        const self = of(ctx);
        self.title_len = @min(text.len, self.title_buf.len);
        @memcpy(self.title_buf[0..self.title_len], text[0..self.title_len]);
    }

    fn onFrame(ctx: ?*anyopaque, surface: u32, w: i32, h: i32, _: i32, _: i32, _: i32, _: u32, pixels: []const u8) void {
        const self = of(ctx);
        self.frames += 1;
        self.sid = surface;
        self.w = w;
        self.h = h;
        if (pixels.len > 0) self.px0 = pixels[0];
        if (std.mem.indexOfNone(u8, pixels, &.{0}) != null) self.nonzero_px = true;
    }
};

/// Window-stream pipeline (the macOS-apps-on-Linux transport) with
/// the stub capture source: spawn an app session, expect win_open +
/// frames on a winstream channel, send a key, expect the tint to
/// change (input round-trip).
fn winstreamStage(allocator: std.mem.Allocator, sock_path: []const u8) void {
    const wsproto = @import("winstream/proto.zig");

    // This stage asserts the STUB test pattern; on macOS builds
    // with the ScreenCaptureKit backend, the winstream session
    // would otherwise capture for real. Scoped to this stage —
    // a process-wide value would steal the Wayland hub from the
    // earlier app sessions (winstream excludes wayland).
    _ = c.setenv("SKETERM_WINSTREAM", "stub", 1);
    defer _ = c.setenv("SKETERM_WINSTREAM", "off", 1); // restore the suite default

    var conn = muxrig.connect(RIG, allocator, sock_path, "ws");
    defer conn.deinit();
    muxrig.tell(RIG, &conn, .spawn, .{
        .name = "wsapp",
        .argv = [_][]const u8{ "/bin/sleep", "60" },
        .rows = @as(u16, 10),
        .cols = @as(u16, 40),
        .app = true,
        .winstream = true,
    }, .ok, "ws");
    conn.sendJson(.attach, .{ .name = "wsapp" }) catch fail("ws attach");

    var chan_id: u32 = 0;
    var saw_open = false;
    var tint_before: ?u8 = null;
    var tint_after: ?u8 = null;
    var sent_key = false;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(allocator);
    var rounds: usize = 0;
    while (tint_after == null and rounds < 600) : (rounds += 1) {
        const f = conn.recvFrame() catch fail("ws stream read");
        defer f.deinit(allocator);
        switch (f.ftype) {
            .chan_open => {
                const open = wire.decodeChanOpen(f.payload) orelse fail("ws chan_open");
                if (open.kind != .winstream) fail("ws channel kind");
                chan_id = open.id;
            },
            .chan_data => {
                if ((wire.decodeChanId(f.payload) orelse 0) != chan_id) continue;
                raw.appendSlice(allocator, f.payload[4..]) catch fail("oom");
                var pos: usize = 0;
                while (wsproto.peelUnit(raw.items[pos..]) catch fail("ws unit")) |p| {
                    switch (p.unit.tag) {
                        .win_open => {
                            const wo = wsproto.decodeWinOpen(p.unit.payload) orelse fail("ws open dec");
                            if (wo.w != 320 or wo.h != 240) fail("ws open size");
                            saw_open = true;
                        },
                        .win_frame_c => {
                            const fc = wsproto.decodeWinFrameC(p.unit.payload) orelse fail("ws frame_c dec");
                            const scratch = allocator.alloc(u8, fc.body.raw_len) catch fail("oom");
                            defer allocator.free(scratch);
                            wlpixcodec.decodeBody(fc.body, scratch) catch fail("ws frame_c decode");
                            const red = scratch[2];
                            if (!sent_key) {
                                tint_before = red;
                            } else if (red != tint_before.?) {
                                tint_after = red;
                            }
                        },
                        else => {},
                    }
                    pos += p.consumed;
                }
                const rem = raw.items.len - pos;
                std.mem.copyForwards(u8, raw.items[0..rem], raw.items[pos..]);
                raw.shrinkRetainingCapacity(rem);
                if (saw_open and tint_before != null and !sent_key) {
                    sent_key = true;
                    var ub: std.ArrayList(u8) = .empty;
                    defer ub.deinit(allocator);
                    ub.appendSlice(allocator, std.mem.asBytes(&std.mem.nativeToLittle(u32, chan_id))) catch fail("oom");
                    wsproto.appendInputKey(&ub, allocator, .{ .win = 1, .key = 30, .pressed = true, .mods = 0 }) catch fail("oom");
                    conn.sendFrame(.chan_data, ub.items) catch fail("ws key send");
                }
            },
            else => {},
        }
    }
    if (!saw_open) fail("winstream window never opened");
    if (tint_after == null) fail("winstream input never changed the frame");
    conn.sendJson(.kill, .{ .name = "wsapp" }) catch fail("ws kill");
    std.debug.print("smoke-mux: winstream stub round-trip ok\n", .{});
}

/// The snapshot header's app byte: an attaching client must be able to
/// tell a forwarded GUI app (`sketerm app`, spawn app=true) from a plain
/// shell session, so it can hold the pane open on app exit. Proto v4
/// widened the header to [seq:u64][app:u8].
fn appFlagStage(allocator: std.mem.Allocator, sock_path: []const u8) void {
    const cases = [_]struct { name: []const u8, app: bool }{
        .{ .name = "flag-app", .app = true },
        .{ .name = "flag-shell", .app = false },
    };
    for (cases) |cse| {
        var conn = muxrig.connect(RIG, allocator, sock_path, "flag");
        defer conn.deinit();
        muxrig.tell(RIG, &conn, .spawn, .{
            .name = cse.name,
            .argv = [_][]const u8{ "/bin/sleep", "60" },
            .rows = @as(u16, 10),
            .cols = @as(u16, 40),
            .app = cse.app,
        }, .ok, "flag");
        conn.sendJson(.attach, .{ .name = cse.name }) catch fail("flag attach");
        const snap = conn.recvExpect(&.{.snapshot}) catch fail("flag snapshot");
        defer snap.deinit(allocator);
        if (snap.payload.len < 9) fail("flag snapshot header too short");
        if (snap.payload[8] != @intFromBool(cse.app)) fail("flag snapshot app byte wrong");
        conn.sendJson(.kill, .{ .name = cse.name }) catch fail("flag kill");
    }
    std.debug.print("smoke-mux: snapshot app-flag header ok\n", .{});
}

/// Headless + durable apps (proto v5): the daemon brain must answer
/// an app with ZERO clients attached; a later attach must replay
/// chan_open + pool bytes + state_sync so a replica rebuilds the
/// window with pixels; and the app must survive its client dying.
fn pendingAppStage(allocator: std.mem.Allocator, sock_path: []const u8) void {
    muxrig.once(RIG, allocator, sock_path, .spawn, .{
        .name = "pend",
        .argv = [_][]const u8{ "/bin/sleep", "60" },
        .rows = @as(u16, 10),
        .cols = @as(u16, 40),
    }, .ok, "pend");

    // The scripted app connects BEFORE anyone attached and runs the
    // full xdg dance. The daemon brain must answer immediately.
    var disp_buf: [256]u8 = undefined;
    var app = wlscript.App.connect(allocator, muxrig.sessionWlDisplay(RIG, allocator, sock_path, "pend", &disp_buf));
    defer app.deinit();
    app.req(1, 1, .{2}); // get_registry(2) — globals must come back with NO client attached
    const first = app.next("an answer without any client (headless regression)");
    if (first.object != 2 or first.opcode != 0) fail("expected wl_registry.global from the brain");
    std.debug.print("smoke-mux: headless brain answered pre-attach ok\n", .{});

    // Bind + surface + toplevel + title + pixels (2x2, values 100..115).
    app.bind(1, "wl_compositor", 4, 3);
    app.bind(2, "wl_shm", 1, 4);
    app.bind(5, "xdg_wm_base", 2, 5);
    app.put(3, 0, .{6}); // create_surface(6)
    app.put(5, 2, .{ 7, 6 }); // get_xdg_surface(7, 6)
    app.put(7, 1, .{8}); // get_toplevel(8)
    app.put(8, 2, .{"DUR"}); // set_title
    app.put(6, 6, .{}); // commit (xdg dance)
    app.flush();
    var pool_bytes: [16]u8 = undefined;
    for (&pool_bytes, 100..) |*b, v| b.* = @intCast(v);
    const pool_fd = unlinkedFile(&pool_bytes);
    app.reqFd(4, 0, .{ 9, pool_bytes.len }, pool_fd); // create_pool(9, fd, 16)
    _ = c.close(pool_fd);
    app.put(9, 0, .{ 10, 0, 2, 2, 8, 1 }); // create_buffer(10, 0, 2x2, 8, xrgb)
    app.put(6, 1, .{ 10, 0, 0 }); // attach(10)
    app.put(6, 6, .{}); // commit
    synced(&app, 11);

    {
        var conn = muxrig.connect(RIG, allocator, sock_path, "pend viewer");
        defer conn.deinit(); // without a detach, as a GUI that crashed
        var chan = wlscript.Channel.init(&conn);
        defer chan.deinit();
        expectReplay(allocator, &chan, "DUR");
    }
    std.debug.print("smoke-mux: attach replay rebuilt window + pixels ok\n", .{});

    // The app must stay alive once its viewer is gone: a title change must
    // be accepted and visible to the NEXT viewer's state_sync.
    awaitNoViewer(allocator, sock_path, "pend");
    app.put(8, 2, .{"AGAIN"}); // set_title
    synced(&app, 12);
    var conn2 = muxrig.connect(RIG, allocator, sock_path, "pend second viewer");
    defer conn2.deinit();
    var chan2 = wlscript.Channel.init(&conn2);
    defer chan2.deinit();
    expectReplay(allocator, &chan2, "AGAIN");
    std.debug.print("smoke-mux: durable headless app survived viewer crash ok\n", .{});

    // Multi-viewer fan-out: with a SECOND live viewer attached, a
    // fresh app request must reach BOTH viewers' unit streams.
    var conn3 = muxrig.connect(RIG, allocator, sock_path, "pend third viewer");
    defer conn3.deinit();
    // The broker hands this connection to the session's worker
    // asynchronously; the attach is complete (and fan-out reaches it)
    // once the worker's snapshot arrives. Act on the app only then.
    muxrig.tell(RIG, &conn3, .attach, .{ .name = "pend" }, .snapshot, "pend third viewer");
    var chan3 = wlscript.Channel.init(&conn3);
    defer chan3.deinit();
    app.req(8, 2, .{"BOTH"}); // set_title
    var buf: [32]u8 = undefined;
    const both = wlscript.message(&buf, 8, 2, .{"BOTH"});
    inline for (.{ &chan2, &chan3 }, .{ "second", "third" }) |chan, which| {
        while (!std.mem.eql(u8, chan.next("the title two viewers must see (the " ++ which ++ " missed it)").payload, both)) {}
    }
    conn2.sendJson(.kill, .{ .name = "pend" }) catch fail("pend kill");
    std.debug.print("smoke-mux: two-viewer fan-out ok\n", .{});
}

/// Return once the daemon has done all the app asked for so far.
fn synced(app: *wlscript.App, callback: u32) void {
    app.req(1, 0, .{callback}); // wl_display.sync
    _ = app.event(callback, 0, "the answer to its sync");
}

fn awaitNoViewer(allocator: std.mem.Allocator, sock_path: []const u8, name: []const u8) void {
    var conn = muxrig.connect(RIG, allocator, sock_path, "count viewers");
    defer conn.deinit();
    const deadline = clock.nowMs() + patience.wait(5_000);
    while (true) {
        const listed = muxrig.list(struct { sessions: []struct { name: []const u8, clients: u32 = 0 } }, RIG, &conn);
        defer listed.deinit();
        for (listed.value.sessions) |s| {
            if (std.mem.eql(u8, s.name, name) and s.clients == 0) return;
        }
        if (clock.nowMs() > deadline) fail("the daemon still counts a viewer that is gone");
        _ = c.usleep(20_000);
    }
}

/// Attach to "pend"; the replay must rebuild its window, pixels included.
fn expectReplay(allocator: std.mem.Allocator, chan: *wlscript.Channel, comptime title: []const u8) void {
    muxrig.tell(RIG, chan.conn, .attach, .{ .name = "pend" }, .snapshot, "pend " ++ title);
    var view = View{};
    var replica = view.replica(allocator);
    defer replica.deinit();
    while (view.frames == 0) chan.feed(&replica, "the replayed window " ++ title ++ " (state_sync missing?)");
    if (view.toplevels != 1) fail("replay did not rebuild the toplevel " ++ title);
    if (!std.mem.eql(u8, view.title(), title)) fail("replay lost the title " ++ title);
    if (view.w != 2 or view.h != 2) fail("replayed frame size wrong");
    if (view.px0 != 100) fail("replayed pixels wrong");
}

/// Isolated app session (`sketerm app -i`): the child must run under a
/// private XDG_RUNTIME_DIR with the inherited D-Bus session bus dropped,
/// and that dir — contents and all — must be recursively removed when
/// the session dies. Exercises spawnSession's isolation path and the
/// removeTree recursion.
fn isolatedStage(allocator: std.mem.Allocator, sock_path: []const u8) void {
    // Seed a bogus session bus so "dropped" is observable, not merely
    // "was already unset". The forked child unsets it; this process
    // keeps it (nothing here reads DBUS).
    _ = c.setenv("DBUS_SESSION_BUS_ADDRESS", "unix:path=/tmp/iso-fake-bus", 1);
    muxrig.once(RIG, allocator, sock_path, .spawn, .{
        .name = "iso",
        .argv = [_][]const u8{"/bin/sh"},
        .rows = @as(u16, 10),
        .cols = @as(u16, 80),
        .app = true,
        .isolated = true,
    }, .ok, "iso");
    const viewer = muxrig.Viewer(RIG).attach(allocator, sock_path, "iso");
    defer viewer.deinit();

    // Drop a file + subdir under the private runtime dir so teardown
    // has a tree to recurse through, then echo the env we ended up with.
    // The typed line itself holds neither "RT=/" nor "DONE".
    viewer.expect("mkdir -p \"$XDG_RUNTIME_DIR/sub\" && : > \"$XDG_RUNTIME_DIR/sub/f\" && : > \"$XDG_RUNTIME_DIR/g\"; " ++
        "echo \"RT=$XDG_RUNTIME_DIR DB=${DBUS_SESSION_BUS_ADDRESS:-none}\"; echo D\"ONE\"\n", "DONE", "iso: env line");
    const txt = viewer.mirror.text() catch fail("iso extract");
    defer allocator.free(txt);
    // App sessions get a PRIVATE a11y bus when dbus-daemon exists, else
    // the bus is dropped; both isolate, only the inherited one must not leak.
    if (std.mem.indexOf(u8, txt, "iso-fake-bus") != null) fail("iso: shared D-Bus bus leaked into child");
    const at = (std.mem.indexOf(u8, txt, "RT=/") orelse fail("iso: no runtime dir in the env line")) + "RT=".len;
    const rt = txt[at..std.mem.indexOfAnyPos(u8, txt, at, " \n").?];
    if (std.mem.indexOf(u8, rt, "/rt-") == null) fail("iso: runtime dir not a private rt- path");

    // Private dir + contents exist on disk while the session lives.
    var z_buf: [4096]u8 = undefined;
    const rt_z = pathz.pathZ(&z_buf, rt) catch fail("iso pathz");
    var st: c.struct_stat = undefined;
    if (c.stat(rt_z, &st) != 0) fail("iso: private runtime dir missing while session alive");
    if (st.st_mode & c.S_IFDIR == 0) fail("iso: runtime dir is not a directory");

    // Kill → the daemon recursively removes the dir (g + sub/f + sub).
    muxrig.tell(RIG, &viewer.conn, .kill, .{ .name = "iso" }, .ok, "iso");
    const deadline = clock.nowMs() + patience.wait(5_000);
    while (c.stat(rt_z, &st) == 0) {
        if (clock.nowMs() > deadline) fail("iso: private runtime dir not removed on teardown");
        _ = c.usleep(20_000);
    }
    std.debug.print("smoke-mux: isolated session env + recursive dir cleanup ok\n", .{});
}

fn uploadMode(dir: []const u8) u32 {
    var buf: [256]u8 = undefined;
    var st: c.struct_stat = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "{s}/up.txt", .{dir}, 0) catch unreachable;
    if (c.stat(path, &st) != 0) fail("up: no uploaded file");
    return @intCast(st.st_mode & 0o7777);
}

/// Stream a file to the attached "smoke" session over the file_*
/// frames and verify it lands on disk in the shell's cwd — plus the
/// daemon's non-clobber rename on a repeated name.
fn uploadStage(allocator: std.mem.Allocator, conn: *client_mod.Conn, mirror: *muxrig.Mirror) void {
    var z_buf: [4096]u8 = undefined;
    var dir_buf: [128]u8 = undefined;
    const dir = std.fmt.bufPrint(&dir_buf, "/tmp/sketerm-mux-smoke-{d}-up", .{c.getpid()}) catch unreachable;
    _ = c.mkdir(pathz.pathZ(&z_buf, dir) catch fail("up mkdir pathz"), 0o700);
    defer pathz.removeTree(dir);

    // Move the shell into the temp dir; the echo tells that chdir ran (so
    // /proc/<pid>/cwd is updated before we upload).
    var cmd_buf: [256]u8 = undefined;
    const cmd = std.fmt.bufPrint(&cmd_buf, "cd {s} && echo UPCWDOK\n", .{dir}) catch unreachable;
    typeUntil(conn, mirror, cmd, "UPCWDOK", 2, "up: cd confirmation never appeared");

    const contents = "hello sketerm upload\n";
    conn.sendJson(.file_open, .{ .xfer = @as(u32, 1), .name = "up.txt", .size = @as(u32, contents.len), .mode = @as(u32, 0o640) }) catch fail("up file_open");
    expectReply(conn, .file_reply, "\"status\":\"ready\"", "up: open not ready");
    conn.sendFrame(.file_data, "\x01\x00\x00\x00" ++ contents) catch fail("up file_data");
    expectReply(conn, .file_reply, "\"status\":\"progress\"", "up: data not progress");
    if (uploadMode(dir) != 0o600) fail("up: others can read the file before it is whole");
    conn.sendFrame(.file_close, "\x01\x00\x00\x00") catch fail("up file_close");
    expectReply(conn, .file_reply, "\"status\":\"done\"", "up: close not done");

    // The file must exist in the shell cwd with the exact contents.
    {
        var fpath_buf: [256]u8 = undefined;
        const fpath = std.fmt.bufPrint(&fpath_buf, "{s}/up.txt", .{dir}) catch unreachable;
        const fd = c.open(pathz.pathZ(&z_buf, fpath) catch fail("up open pathz"), c.O_RDONLY, @as(c_uint, 0));
        if (fd < 0) fail("up: uploaded file missing");
        defer _ = c.close(fd);
        var rd: [64]u8 = undefined;
        const n = c.read(fd, &rd, rd.len);
        if (n != contents.len or !std.mem.eql(u8, rd[0..@intCast(n)], contents)) fail("up: contents mismatch");
        if (uploadMode(dir) & ~@as(u32, 0o640) != 0) fail("up: the file gives more rights than its source did");
    }

    // A second upload of the same name must NOT clobber: the daemon
    // renames it to "up (1).txt" and reports that path.
    conn.sendJson(.file_open, .{ .xfer = @as(u32, 2), .name = "up.txt", .size = @as(u32, 0) }) catch fail("up2 open");
    expectReply(conn, .file_reply, "up (1).txt", "up: clobber not avoided");
    conn.sendFrame(.file_close, "\x02\x00\x00\x00") catch fail("up2 close");
    expectReply(conn, .file_reply, "", "up2: close");

    // Download the file back (relative to cwd): daemon streams it as
    // reverse file_data; verify we reassemble the exact contents.
    conn.sendJson(.file_get, .{ .xfer = @as(u32, 3), .path = "up.txt" }) catch fail("dl file_get");
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(allocator);
    var ready = false;
    while (true) {
        const f = conn.recvExpect(&.{ .file_reply, .file_data }) catch fail("dl: never completed");
        defer f.deinit(allocator);
        if (f.ftype == .file_data) {
            if (wire.decodeChanId(f.payload) == 3) got.appendSlice(allocator, f.payload[4..]) catch fail("dl oom");
            continue;
        }
        if (std.mem.indexOf(u8, f.payload, "\"status\":\"error\"") != null) fail("dl: daemon error");
        if (std.mem.indexOf(u8, f.payload, "\"status\":\"ready\"") != null) ready = true;
        if (std.mem.indexOf(u8, f.payload, "\"status\":\"done\"") != null) break;
    }
    if (!ready) fail("dl: never got ready");
    if (!std.mem.eql(u8, got.items, contents)) fail("dl: contents mismatch");

    // A missing file must fail cleanly, not hang.
    conn.sendJson(.file_get, .{ .xfer = @as(u32, 4), .path = "nope-not-here.txt" }) catch fail("dl miss get");
    expectReply(conn, .file_reply, "\"status\":\"error\"", "dl: missing file not refused");

    // Directory browse: list the cwd (path="") and find the uploaded file.
    conn.sendJson(.file_list, .{ .xfer = @as(u32, 5), .path = "" }) catch fail("ls send");
    const ls = conn.recvExpect(&.{.file_listing}) catch fail("ls reply");
    defer ls.deinit(allocator);
    if (std.mem.indexOf(u8, ls.payload, "\"name\":\"up.txt\"") == null) fail("ls: uploaded file not listed");
    if (std.mem.indexOf(u8, ls.payload, "\"dir\":false") == null) fail("ls: file not marked as a file");
    std.debug.print("smoke-mux: file upload + download round-trip + non-clobber ok\n", .{});
}

/// The next frame `want` must hold `text`; `what` says what it means when it does not.
fn expectReply(conn: *client_mod.Conn, want: wire.FrameType, text: []const u8, comptime what: []const u8) void {
    const f = conn.recvExpect(&.{want}) catch fail(what ++ " (no answer)");
    defer f.deinit(conn.allocator);
    if (std.mem.indexOf(u8, f.payload, text) != null) return;
    std.debug.print("smoke-mux: answered {s}\n", .{f.payload});
    fail(what);
}

fn takeSnapshot(conn: *client_mod.Conn, mirror: *muxrig.Mirror, comptime what: []const u8) void {
    const f = conn.recvExpect(&.{.snapshot}) catch fail(what ++ " snapshot");
    defer f.deinit(conn.allocator);
    mirror.apply(f) catch fail(what ++ " snapshot apply");
}

/// Type `line` and follow the screen until `want` is on it `times` times.
fn typeUntil(conn: *client_mod.Conn, mirror: *muxrig.Mirror, line: []const u8, want: []const u8, times: usize, comptime what: []const u8) void {
    conn.sendFrame(.input, line) catch fail(what ++ " (input send)");
    if (!(mirror.awaitText(conn, want, times, 10_000) catch fail(what ++ " (stream)"))) fail(what);
}

pub const SUITE = PARTS.suite;

/// What a part runs, on a broker that serves `sock` or before there is one.
const Part = struct {
    run: *const fn (allocator: std.mem.Allocator, sock: []const u8, mcp: [*:0]const u8) void,
    broker: bool = true,
};

const PARTS = @import("smoke/partlist.zig").Of("mux", Part, &.{
    .{ "PEER_LINKS", .{ .run = peerLinks, .broker = false } },
    .{ "RELISTEN", .{ .run = relisten, .broker = false } },
    .{ "PEERS", .{ .run = peers } },
    .{ "BASE", .{ .run = base } },
    .{ "DISPLAY", .{ .run = display } },
    .{ "PEER_CALLIN", .{ .run = peerCallin, .broker = false } },
    .{ "PEER_RETRACT", .{ .run = peerRetract, .broker = false } },
    .{ "PEER_RETRACT_LINK", .{ .run = peerRetractLink, .broker = false } },
    .{ "FACTS", .{ .run = facts } },
    .{ "PANEL", .{ .run = panel } },
});

/// Runtime-dir removal: a daemon that lost its socket path gets it back
/// and no client starts a second one. Real autostarted daemons.
fn relisten(allocator: std.mem.Allocator, _: []const u8, _: [*:0]const u8) void {
    @import("smoke_relisten.zig").run(allocator);
}

/// The computer and each session's program, command and title in LIST.
fn facts(allocator: std.mem.Allocator, sock: []const u8, _: [*:0]const u8) void {
    @import("smoke_facts.zig").run(allocator, sock);
}

/// External display sessions + the controller lease, and a host paste into
/// real wl-clipboard apps: what an attach asks for (the hub's path, the
/// lease, the paste byte) rides the append-only handoff to the worker.
fn display(allocator: std.mem.Allocator, sock: []const u8, _: [*:0]const u8) void {
    const shell = shellBeside(allocator, sock);
    defer shell.deinit();
    @import("smoke_display.zig").run(allocator, sock);
    @import("smoke_paste.zig").run(allocator, sock);
    shell.expect("echo a$((40 + 2))z\n", "a42z", "a shell does not answer after the display sessions of its daemon");
}

/// Correlated native-panel relay + panel-only attach isolation, and UDP
/// connection tickets: an attached client's is minted by the worker, whose
/// Daemon has an empty sock_path and must aim the listener via `broker_sock`.
fn panel(allocator: std.mem.Allocator, sock: []const u8, _: [*:0]const u8) void {
    const shell = shellBeside(allocator, sock);
    defer shell.deinit();
    @import("smoke_panel_relay.zig").run(allocator, sock);
    @import("smoke_ticket.zig").run(allocator, sock);
    shell.expect("echo a$((40 + 2))z\n", "a42z", "a shell does not answer after the panel sessions of its daemon");
}

/// A shell on the same daemon, attached all along: what the sessions of a
/// part do must not reach it.
fn shellBeside(allocator: std.mem.Allocator, sock: []const u8) *muxrig.Viewer(RIG) {
    muxrig.once(RIG, allocator, sock, .spawn, .{ .name = "beside", .argv = [_][]const u8{"/bin/sh"}, .rows = @as(u16, 10), .cols = @as(u16, 60) }, .ok, "the shell beside");
    const shell = muxrig.Viewer(RIG).attach(allocator, sock, "beside");
    shell.expect("echo a$((20 + 1))z\n", "a21z", "the shell beside does not answer");
    return shell;
}

/// Peer messaging between real MCP servers.
fn peers(allocator: std.mem.Allocator, sock: []const u8, mcp: [*:0]const u8) void {
    @import("smoke_peers.zig").run(allocator, sock, mcp);
}

/// Peer federation: isolated daemons of its own, a hub and its members.
fn peerLinks(allocator: std.mem.Allocator, _: []const u8, mcp: [*:0]const u8) void {
    @import("smoke_peers.zig").runFederation(allocator, mcp, .dialed);
}

fn peerCallin(allocator: std.mem.Allocator, _: []const u8, mcp: [*:0]const u8) void {
    @import("smoke_peers.zig").runFederation(allocator, mcp, .calls_in);
}

/// A sent message taken back, on one computer and over a link.
fn peerRetract(allocator: std.mem.Allocator, _: []const u8, mcp: [*:0]const u8) void {
    @import("smoke_peer_retract.zig").run(allocator, mcp);
}

fn peerRetractLink(allocator: std.mem.Allocator, _: []const u8, mcp: [*:0]const u8) void {
    @import("smoke_peer_retract.zig").runLinked(allocator, mcp);
}

/// Sessions, attaches and forwarded apps.
fn base(allocator: std.mem.Allocator, sock_path: []const u8, _: [*:0]const u8) void {
    var conn = muxrig.connect(RIG, allocator, sock_path, "main");
    defer conn.deinit();

    @import("smoke_spawn_limits.zig").runRejected(allocator, sock_path);
    @import("smoke_spawn_limits.zig").runAcceptedMaximum(allocator, sock_path);
    std.debug.print("smoke-mux: spawn dimension limits ok\n", .{});

    // Spawn a session running a shell.
    muxrig.tell(RIG, &conn, .spawn, .{
        .name = "smoke",
        .argv = [_][]const u8{"/bin/sh"},
        .rows = @as(u16, 10),
        .cols = @as(u16, 60),
        .gpu = true,
    }, .ok, "main");

    negotiationStage(allocator, sock_path);

    // Attach → snapshot.
    var mirror = muxrig.Mirror.init(allocator) catch fail("oom");
    defer mirror.deinit();
    conn.sendJson(.attach, .{ .name = "smoke" }) catch fail("attach send");
    takeSnapshot(&conn, &mirror, "attach");

    // Type a marker: once as typed, once as answered.
    typeUntil(&conn, &mirror, "echo " ++ MARKER ++ "\n", MARKER, 2, "marker never appeared via event stream");

    // The daemon must export the STABLE session identity into the shell
    // env — this is what `sketerm cli --pane self` / `sketerm mux` resolve
    // "my pane" by (instead of the GUI's stale-prone pane id).
    typeUntil(&conn, &mirror, "printf 'SESCHK=[%s]\\n' \"$SKETERM_SESSION\"\n", "SESCHK=[smoke]", 1, "SKETERM_SESSION not exported as the session name");

    // File upload (file_* frames) → daemon writes into the shell cwd.
    uploadStage(allocator, &conn, &mirror);

    // Kitty t=f image: the file lives on the DAEMON's host. The
    // daemon must fetch + inline it (t=d rewrite) so the client can
    // decode it without filesystem access, and the snapshot must
    // carry the placement across reattach.
    var img_path_buf: [128]u8 = undefined;
    const img_path = std.fmt.bufPrint(&img_path_buf, "/tmp/sketerm-mux-smoke-{d}-img.rgba", .{c.getpid()}) catch unreachable;
    writeRedRgba(img_path) catch fail("image file write");
    var b64_buf: [256]u8 = undefined;
    const enc = std.base64.standard.Encoder;
    const path_b64 = enc.encode(b64_buf[0..enc.calcSize(img_path.len)], img_path);
    var cmd_buf: [512]u8 = undefined;
    const img_cmd = std.fmt.bufPrint(
        &cmd_buf,
        "printf '\\033_Gf=32,s=2,v=2,t=f,a=T,i=77;{s}\\033\\\\'\n",
        .{path_b64},
    ) catch unreachable;
    conn.sendFrame(.input, img_cmd) catch fail("img input send");
    while (mirror.screen.?.kitty_images.get(77) == null) {
        const f = conn.recvFrameFor(patience.wait(10_000)) catch fail("t=f image never reached the client inline");
        defer f.deinit(allocator);
        mirror.apply(f) catch fail("img events apply");
    }
    {
        // t=f must leave the file in place (only t=t deletes); clean
        // it up ourselves now that the assertion ran.
        var z_buf: [4096]u8 = undefined;
        const p = pathz.pathZ(&z_buf, img_path) catch unreachable;
        if (c.unlink(p) != 0) fail("t=f deleted the source file");
    }

    // Detach, reattach: snapshot alone must already contain the marker.
    muxrig.tell(RIG, &conn, .detach, .{}, .ok, "main");
    conn.sendJson(.attach, .{ .name = "smoke" }) catch fail("reattach send");
    takeSnapshot(&conn, &mirror, "reattach");
    if ((mirror.count(MARKER) catch fail("extract2")) < 2) fail("marker lost across reattach");
    // Image placement restored from the snapshot.
    if (mirror.screen.?.retained_images.items.len < 1) fail("image placement missing from snapshot");
    const ri = mirror.screen.?.retained_images.items[0];
    if (ri.ev.image_id != 77 or ri.owned.len != 16) fail("retained image data wrong");

    // Resize → fresh snapshot broadcast with new geometry.
    var rsz: [4]u8 = undefined;
    std.mem.writeInt(u16, rsz[0..2], 20, .little);
    std.mem.writeInt(u16, rsz[2..4], 80, .little);
    conn.sendFrame(.resize, &rsz) catch fail("resize send");
    takeSnapshot(&conn, &mirror, "resize");
    if (mirror.screen.?.rows != 20 or mirror.screen.?.cols != 80) fail("resize geometry");

    // One cell past the total-cell bound, derived from the constant so
    // raising the limit cannot leave this stage waiting on an .err the
    // daemon now has no reason to send.
    const over_rows: u16 = 1024;
    const over_cols: u16 = @intCast(wire.MAX_TERMINAL_CELLS / over_rows + 1);
    std.mem.writeInt(u16, rsz[0..2], over_rows, .little);
    std.mem.writeInt(u16, rsz[2..4], over_cols, .little);
    conn.sendFrame(.resize, &rsz) catch fail("oversize resize send");
    const resize_err = conn.recvExpect(&.{.err}) catch fail("oversize resize not rejected");
    if (std.mem.indexOf(u8, resize_err.payload, wire.TERMINAL_SIZE_PROTOCOL_ERROR) == null)
        fail("oversize resize error changed");
    // The rejection must name the request it answers, or a client with an
    // unrelated request outstanding charges the error to that one instead.
    if (std.mem.indexOf(u8, resize_err.payload, "\"for\":\"resize\"") == null)
        fail("oversize resize error is not attributable");
    resize_err.deinit(allocator);

    // Native Wayland app pipe end-to-end (scripted client).
    nativePipeStage(allocator, &conn, sock_path);

    // Scripted LINEAR linux-dmabuf import + durable synthetic-pool replay.
    dmabufStage(allocator, &conn, sock_path);

    // Backlogged mcp client: gap + live-mirror resync. The attach kind must
    // survive the handoff to the worker, or the whole mcp streaming policy
    // silently never engages.
    @import("smoke_backlog.zig").run(allocator, sock_path);

    // Native pipe with a REAL Wayland app + the compositor brain.
    realAppStage(allocator, sock_path);

    // Window-stream pipeline (stub capture source).
    winstreamStage(allocator, sock_path);

    // Apps that connect before a renderer attaches are parked.
    pendingAppStage(allocator, sock_path);

    // Snapshot header carries the app flag (drives GUI hold-on-exit).
    appFlagStage(allocator, sock_path);

    // Isolated session: private runtime dir + dropped D-Bus + cleanup.
    isolatedStage(allocator, sock_path);

    // 512 KiB of client input into a child that is not reading: held
    // by the daemon, delivered in order once the child wakes.
    @import("smoke_input_backlog.zig").run(allocator, sock_path);
    // And a keystroke typed while the child floods its terminal.
    @import("smoke_input_backlog.zig").runUnderFlood(allocator, sock_path);

    // Quick CLI connections send no hello and must still be served.
    noHelloStage(allocator, sock_path);

    // `sketerm mux` on a non-sketerm terminal: the in-terminal viewer.
    @import("smoke_tty.zig").run(allocator, sock_path);

    // A second client sees the session in LIST.
    var conn2 = muxrig.connect(RIG, allocator, sock_path, "second client");
    defer conn2.deinit();
    conn2.sendFrame(.list, "") catch fail("list send");
    expectReply(&conn2, .welcome, "\"smoke\"", "list missing session");

    // Rename: duplicate name rejected, fresh name confirmed as the current
    // list identity while the immutable spawn identity remains explicit.
    muxrig.tell(RIG, &conn2, .rename, .{ .name = "smoke", .new_name = "" }, .err, "rename to nothing");
    muxrig.tell(RIG, &conn2, .rename, .{ .name = "smoke", .new_name = "smoke2" }, .ok, "rename");
    const renamed_list = muxrig.list(struct {
        sessions: []const struct { name: []const u8 = "", origin_name: []const u8 = "" } = &.{},
    }, RIG, &conn2);
    defer renamed_list.deinit();
    var saw_renamed = false;
    for (renamed_list.value.sessions) |session| {
        if (std.mem.eql(u8, session.name, "smoke")) fail("old name remained the current list identity");
        if (std.mem.eql(u8, session.name, "smoke2")) {
            saw_renamed = true;
            if (!std.mem.eql(u8, session.origin_name, "smoke"))
                fail("rename lost the immutable spawn identity");
        }
    }
    if (!saw_renamed) fail("rename missing in list");
    muxrig.tell(RIG, &conn2, .rename, .{ .name = "nosuch", .new_name = "other" }, .err, "rename of a ghost");

    // Kill: attached client gets GONE.
    muxrig.tell(RIG, &conn2, .kill, .{ .name = "smoke2" }, .ok, "main");
    (conn.recvExpect(&.{.gone}) catch fail("gone")).deinit(allocator);

    // The daemon is idle now: a session spawned inside an upgrader's
    // probe window must refuse `quit_idle`. The broker answers it from
    // its table of workers, so the race lives here.
    @import("smoke_quit_idle.zig").run(allocator, sock_path);
}

pub fn main(init: std.process.Init.Minimal) u8 {
    // The daemon runs IN-PROCESS here, and its write() to a dropped
    // client (the durability stage does exactly that) must EPIPE, not
    // kill the smoke.
    platform.ignoreSigpipe();
    // This binary HOSTS a daemon (in a thread), so a display session's
    // keeper is spawned as /proc/self/exe --keep = us. Answer it, or
    // the keeper would re-run the whole smoke.
    if (@import("mux/keep.zig").wanted(init.args.vector)) return @import("mux/keep.zig").serve();
    if (rigparts.wanted(SUITE)) return rigparts.run(SUITE, init.args.vector);
    const part = PARTS.mine() orelse fail("no part of that name");
    // The built sketerm-mux binary (argv[1], from build.zig): the
    // ticket stage spawns real --udp-listen / --udp-connect children,
    // which this smoke binary cannot answer itself.
    if (init.args.vector.len > 1)
        _ = c.setenv("SKETERM_MUX_BIN", init.args.vector[1], 1);
    // The built sketerm-mcp (argv[2], from build.zig): the peer stage's
    // servers.
    const mcp_bin: [*:0]const u8 = if (init.args.vector.len > 2) init.args.vector[2] else fail("argv[2] must name the sketerm-mcp binary (zig build smoke-mux passes it)");
    // The broker below is a real process with no exec and no PDEATHSIG,
    // and `fail` exits past every kill: the fence is what retires it and
    // its workers when this harness is gone, by any exit path.
    if (!lifetime.arm()) fail("lifetime fence");
    // safety=true forces allocation tracking even in ReleaseFast (the
    // repo's default optimize mode), where it is off by default — so
    // the leak check below actually runs. It covers this process: the
    // client-side mirrors, replicas and connections. The DAEMON side
    // (unreclaimed pool mirrors, the per-commit pixel-encode scratch
    // that once ballooned an animated forwarded app to 15GB — both
    // exercised by realAppStage) is checked by the broker process and
    // every worker it forks, and surfaces as the broker's exit status
    // at the end (muxrig.waitBroker).
    var gpa_state: std.heap.DebugAllocator(.{ .safety = true }) = .{};
    defer if (gpa_state.deinit() == .leak) {
        std.debug.print("smoke-mux: FAIL — the rig leaked memory (see GPA report above)\n", .{});
        std.process.exit(1);
    };
    const allocator = gpa_state.allocator();

    // On a capture-capable macOS build, the daemon would auto-enable
    // winstream for every app-hosting session — which is correct in
    // production but would divert this smoke's Wayland-pipe stages.
    // Pin "off" so the suite runs the Linux-equivalent paths; the
    // winstream stage opts back in explicitly.
    _ = c.setenv("SKETERM_WINSTREAM", "off", 1);

    // linux-dmabuf v4 feedback needs a main DRM device, and CI hosts
    // (and this repo's own containers) have no /dev/dri. /dev/null is
    // a character device every host has: only its dev_t travels, and
    // the smoke never allocates from it — pinning it here means the
    // feedback stage runs everywhere instead of silently skipping.
    if (c.getenv("SKETERM_MUX_DRM_DEVICE") == null)
        _ = c.setenv("SKETERM_MUX_DRM_DEVICE", "/dev/null", 1);

    var path_buf: [128]u8 = undefined;
    const sock_path = std.fmt.bufPrint(&path_buf, "/tmp/sketerm-mux-smoke-{d}/mux.sock", .{c.getpid()}) catch unreachable;

    // The peer stage's broker settings (mail TTL, state home) are read
    // when the broker starts.
    @import("smoke_peers.zig").prepare();

    // A real broker process, forked before any thread exists (its
    // per-session workers fork from it); reaped after the shutdown
    // frame below, where its exit status carries the daemon-side leak
    // verdict.
    const bpid = if (part.broker) muxrig.forkBroker(RIG, sock_path) else 0;
    if (!part.broker) muxrig.leaveUserHomes(RIG, sock_path);
    part.run(allocator, sock_path, mcp_bin);

    // The shutdown frame retires the broker (reaping its workers), and it
    // must go cleanly: no signal, exit code 0 (`muxrig.waitBroker` decodes
    // the rest).
    if (part.broker) {
        muxrig.shutdown(RIG, allocator, sock_path);
        muxrig.waitBroker(RIG, bpid, 10_000);
        muxrig.expectNoBusFolders(RIG, std.fs.path.dirname(sock_path).?);
        muxrig.tidy(RIG, std.fs.path.dirname(sock_path).?);
    }
    @import("smoke_peers.zig").tidy("smoke-mux");

    std.debug.print("smoke-mux: PASS\n", .{});
    return 0;
}
