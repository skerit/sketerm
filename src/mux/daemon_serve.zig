//! Client serving: reading and writing client sockets, the per-frame
//! dispatch (`handleFrame`) that routes every wire frame to its
//! service module, and the daemon's own retirement (`shutdown`,
//! `quit_idle`). The services themselves live in their own modules
//! (daemon_control, daemon_udp, daemon_transfer, daemon_apps,
//! daemon_browse, daemon_fsops, daemon_web, daemon_webengine);
//! functions take the owning *Daemon and are aliased back into Daemon.

const std = @import("std");
const c = @import("../c.zig").c;
const log = @import("log.zig");
const wire = @import("wire.zig");
const platform = @import("../util/platform.zig");
const testdaemon = @import("testdaemon.zig");
const daemon_peers = @import("daemon_peers.zig");
const Screen = @import("../grid/screen.zig").Screen;
const snapshot = @import("snapshot.zig");
const dmod = @import("daemon.zig");
const Daemon = dmod.Daemon;
const Client = dmod.Client;
const Worker = dmod.Worker;
const Session = dmod.Session;
const Channel = dmod.Channel;
const nowMs = @import("../util/clock.zig").nowMs;
const version = @import("../version.zig");
const opuscodec = @import("opuscodec.zig");
const build_options = @import("build_options");
const wsproto = @import("../winstream/proto.zig");
const capabilities = @import("capabilities.zig");
const daemon_adopt = @import("daemon_adopt.zig");
const upgrade = @import("upgrade.zig");
const wlvcodec = @import("../wlhost/vcodec.zig");
const pathz = @import("../util/pathz.zig");

const daemon_apps = @import("daemon_apps.zig");
const daemon_browse = @import("daemon_browse.zig");
const daemon_control = @import("daemon_control.zig");
const daemon_fsops = @import("daemon_fsops.zig");
const daemon_stream = @import("daemon_stream.zig");
const daemon_transfer = @import("daemon_transfer.zig");
const daemon_udp = @import("daemon_udp.zig");
const daemon_web = @import("daemon_web.zig");
const handleAppA11y = daemon_apps.handleAppA11y;
const handleAppList = daemon_apps.handleAppList;
const handleFileClose = daemon_transfer.handleFileClose;
const handleFileData = daemon_transfer.handleFileData;
const handleFileGet = daemon_transfer.handleFileGet;
const handleFileList = daemon_browse.handleFileList;
const handleFileOpen = daemon_transfer.handleFileOpen;
const handleFsOp = daemon_fsops.handleFsOp;
const handleFsWrite = daemon_fsops.handleFsWrite;
const handleRecStart = daemon_apps.handleRecStart;
const handleUdpTicketReq = daemon_udp.handleUdpTicketReq;
const handleWebOp = daemon_web.handleWebOp;

pub fn clientReadable(self: *Daemon, cl: *Client) void {
    var tmp: [16384]u8 = undefined;
    const n_raw = c.read(cl.fd, &tmp, tmp.len);
    if (n_raw < 0) {
        // fd is O_NONBLOCK: EAGAIN just means "nothing right now".
        if (std.posix.errno(n_raw) != .AGAIN) cl.dead = true;
        return;
    }
    if (n_raw == 0) {
        cl.dead = true; // EOF
        return;
    }
    const n: usize = @intCast(n_raw);
    cl.rbuf.appendSlice(cl.allocator, tmp[0..n]) catch {
        cl.dead = true;
        return;
    };
    while (true) {
        const peeled = wire.peelFrame(cl.rbuf.items[cl.rhead..]) catch {
            cl.dead = true;
            return;
        } orelse break;
        // Taken before handling: the payload stays valid in place, and
        // sliding the tail down per frame made a read of N small frames
        // cost O(N * buffered bytes).
        cl.rhead += peeled.consumed;
        handleFrame(self, cl, peeled.frame);
        if (cl.dead) return;
    }
    wire.dropTaken(&cl.rbuf, cl.allocator, &cl.rhead);
}

pub fn clientWritable(self: *Daemon, cl: *Client) void {
    cl.writePending();
    if (cl.dead or cl.write_closed) return;
    // Events were withheld while this client was backlogged; it has
    // caught up, so hand it a fresh snapshot (stamped with the
    // current seq) and resume streaming. Sent even for an exited
    // session — the final screen is exactly what a crash-flood
    // post-mortem needs.
    const fully_drained = cl.queuedBytes() == 0 and cl.write_lane == .none;
    // A client whose retry budget ran out is already carrying its
    // give-up notice; `retryPendingSnapshots` drops it once that drains.
    if (fully_drained and cl.needs_resync and !cl.resync_gave_up) {
        if (cl.attached) |s| {
            log.debug("resync snapshot toward drained client (session '{s}')", .{s.name});
            self.queueSnapshot(cl, s);
        }
    }
    // App frames were withheld (native_gap); the client has caught
    // up — rebuild its replicas from the LIVE mirrors and close
    // the replay with native_sync so its capture paths know the
    // stream is current again.
    if (fully_drained and cl.needs_native_resync) {
        cl.needs_native_resync = false;
        if (cl.attached) |s| {
            if (!Daemon.terminalViewer(cl, s)) return;
            log.debug("native resync toward drained mcp client (session '{s}')", .{s.name});
            // A rebuilt replica has no video reference frames.
            for (self.channels.items) |ch| {
                if (ch.session != s) continue;
                if (ch.native) |nv| {
                    var vit = nv.vstate.valueIterator();
                    while (vit.next()) |v| v.needs_kf = true;
                }
            }
            self.replayNativeChannels(cl, s);
            if (!cl.dead and Daemon.terminalViewer(cl, s)) cl.queueFrame(.native_sync, "");
        }
    }
}

/// The welcome's non-flag fields; `capabilities.WithFlags` appends
/// one bool per advertised capability, flat, as the wire has always
/// carried them.
const WelcomeBase = struct {
    proto: u32,
    daemon_pid: c.pid_t,
    server_proto: u32,
    min_proto: u32,
    negotiation: u8,
    snapshot: u8,
    native_state: u8,
    audio: bool,
    winstream: bool,
    version: []const u8,
    build: []const u8,
    build_time: i64,
    build_count: i64,
    audio_opus: bool,
    video: bool,
    video_codecs: []const []const u8,
    panel_rpc: u8,
    /// pdftoppm is on this host's PATH (see `capabilities.preview_tools`).
    pdf_preview: bool,
};

/// The client's hello. Every field defaults to what a client predating
/// it meant, and unknown fields are ignored (a newer client's extras).
pub const HelloReq = struct {
    proto: u32 = 1,
    min_proto: u32 = 1,
    negotiation: u8 = 0,
    snapshot_max: u8 = 0,
    native_state_max: u8 = 0,
    audio: bool = false,
    winstream: bool = false,
    /// Pre-negotiation video capability: "I decode H.264".
    video: bool = false,
    /// Codecs the client decodes, in its preference order (vcodec
    /// names). Present = authoritative, even when empty (a user who
    /// chose lossless); absent = an older client, fall back to `video`.
    video_codecs: ?[]const []const u8 = null,
    panel_rpc: u8 = 0,
    /// The client renders forwarded apps and answers the daemon's
    /// paste_request units with its host clipboard.
    paste_request: bool = false,

    pub fn videoCodecs(self: HelloReq) wlvcodec.CodecList {
        if (self.video_codecs) |names| return wlvcodec.CodecList.fromNames(names);
        return wlvcodec.CodecList.fromLegacy(self.video);
    }
};

test "an old GUI's hello (video bool only) negotiates x264, never AV1" {
    const t = std.testing;
    const old = try std.json.parseFromSlice(HelloReq, t.allocator,
        \\{"proto":6,"min_proto":1,"negotiation":1,"audio":true,"winstream":true,"video":true}
    , .{ .ignore_unknown_fields = true });
    defer old.deinit();
    const list = old.value.videoCodecs();
    try t.expectEqualSlices(wlvcodec.Codec, &.{.h264}, list.items());
    // Even against a daemon that could encode AV1 too.
    const both = wlvcodec.CodecList.fromNames(&.{ "av1", "h264" });
    try t.expectEqual(@as(?wlvcodec.Codec, .h264), wlvcodec.negotiate(&.{list}, both));

    const none = try std.json.parseFromSlice(HelloReq, t.allocator, "{\"proto\":6}", .{ .ignore_unknown_fields = true });
    defer none.deinit();
    try t.expectEqual(@as(u8, 0), none.value.videoCodecs().len);

    // A new GUI's explicit list wins over its compatibility bool, and an
    // explicit EMPTY list (lossless by choice) stays empty.
    const new = try std.json.parseFromSlice(HelloReq, t.allocator,
        \\{"proto":6,"video":true,"video_codecs":["av1","h264","vp9"]}
    , .{ .ignore_unknown_fields = true });
    defer new.deinit();
    try t.expectEqualSlices(wlvcodec.Codec, &.{ .av1, .h264 }, new.value.videoCodecs().items());
    const off = try std.json.parseFromSlice(HelloReq, t.allocator,
        \\{"proto":6,"video":false,"video_codecs":[]}
    , .{ .ignore_unknown_fields = true });
    defer off.deinit();
    try t.expectEqual(@as(u8, 0), off.value.videoCodecs().len);
}

pub fn handleFrame(self: *Daemon, cl: *Client, frame: wire.Frame) void {
    if (cl.proto == 0 and frame.ftype != .hello and frame.ftype != .list and
        !(cl.panel_rpc_support > 0 and (frame.ftype == .attach or frame.ftype == .detach or
            frame.ftype == .panel_request or frame.ftype == .panel_reply)))
    {
        cl.queueErr("no shared terminal profile; daemon and sessions preserved");
        return;
    }
    if (cl.panel_only and frame.ftype != .hello and frame.ftype != .detach and
        frame.ftype != .panel_request and frame.ftype != .panel_reply)
    {
        cl.queueErr("panel-only attachment accepts panel RPC only");
        return;
    }
    switch (frame.ftype) {
        .hello => {
            if (std.json.parseFromSlice(HelloReq, self.allocator, frame.payload, .{
                .ignore_unknown_fields = true,
            })) |p| {
                const negotiated = p.value.negotiation > 0;
                cl.proto = if (negotiated)
                    wire.negotiateProtocol(p.value.min_proto, p.value.proto)
                else if (p.value.proto >= wire.MIN_SERVER_PROTO and p.value.proto <= wire.PROTO_VERSION)
                    p.value.proto
                else
                    0;
                cl.snapshot_version = snapshot.negotiateVersion(cl.proto, p.value.snapshot_max, negotiated);
                cl.native_state_max = if (cl.proto == 0)
                    0
                else if (negotiated)
                    @min(p.value.native_state_max, wire.NATIVE_STATE_VERSION)
                else if (cl.proto >= wire.NATIVE_STATE_PROTO_VERSION)
                    wire.NATIVE_STATE_VERSION
                else if (cl.proto >= 5)
                    wire.LEGACY_NATIVE_STATE_VERSION
                else
                    0;
                cl.audio_channels = cl.proto != 0 and if (negotiated) p.value.audio else cl.proto >= 5;
                cl.winstream_channels = cl.proto != 0 and if (negotiated) p.value.winstream else cl.proto >= wire.WINSTREAM_PROTO_VERSION;
                cl.video_codecs = p.value.videoCodecs();
                cl.panel_rpc_support = @min(p.value.panel_rpc, wire.PANEL_RPC_VERSION);
                cl.answers_paste = cl.proto != 0 and p.value.paste_request;
                p.deinit();
            } else |_| {}
            // Every boolean capability rides `capabilities.all`: one
            // table advertises, parses and resets them, and a frame an
            // old daemon would `.err` on is gated client-side by its flag
            // (misattributable on a multiplexed connection otherwise).
            var codec_names: [wlvcodec.CodecList.cap][]const u8 = undefined;
            cl.queueJson(.welcome, capabilities.withFlags(WelcomeBase{
                .proto = cl.proto,
                .daemon_pid = c.getpid(),
                .server_proto = wire.PROTO_VERSION,
                .min_proto = wire.MIN_SERVER_PROTO,
                .negotiation = 1,
                .snapshot = cl.snapshot_version,
                .native_state = cl.native_state_max,
                .audio = cl.audio_channels,
                .winstream = cl.winstream_channels,
                .version = version.string,
                // Build identity (git describe) and its place in the
                // order of builds: a NEWER client may upgrade-restart
                // this daemon when it is idle (Conn.upgradeStaleIdle).
                .build = build_options.commit,
                .build_time = build_options.commit_time,
                .build_count = build_options.commit_count,
                .audio_opus = opuscodec.available(),
                // Pre-negotiation meaning ("this daemon encodes H.264"),
                // kept for old clients; `video_codecs` is the full
                // runtime-probed encode set, informational (the daemon
                // picks from the client's hello list, see HelloReq).
                .video = wlvcodec.canEncode(.h264),
                .video_codecs = wlvcodec.encodableHere().names(&codec_names),
                // Correlated native-panel relay, a version rather than
                // a flag: independent of the terminal profile, so
                // future clients may share it with no snapshot/event
                // profile overlap.
                .panel_rpc = wire.PANEL_RPC_VERSION,
                .pdf_preview = pathz.executableOnPath("pdftoppm"),
            }, capabilities.all));
        },
        .spawn => self.handleSpawn(cl, frame.payload),
        .attach => self.handleAttach(cl, frame.payload),
        .detach => {
            const req = std.json.parseFromSlice(wire.DetachReq, self.allocator, frame.payload, .{ .ignore_unknown_fields = true }) catch null;
            defer if (req) |r| r.deinit();
            const unseen = if (req) |r| r.value.panels_unseen else false;
            self.detachClientAttachment(cl, "panel presenter detached after request delivery; delivery is uncertain, the mutation may have applied, and the request was NOT resent", unseen);
            cl.queueJson(.ok, .{ .ok = true });
        },
        .control_req => self.handleControlReq(cl, frame.payload),
        .input => {
            // A watcher's keys, pastes and mouse reports all arrive here.
            if (!cl.drivesTerminal()) return;
            const s = cl.attached orelse {
                cl.queueErr("not attached");
                return;
            };
            // Cast playback has no child to type at: dropped inside.
            s.typeToChild(frame.payload);
        },
        .resize => {
            // Last resize wins among the clients that drive the session;
            // a watcher's window never decides the agent's terminal size.
            if (!cl.drivesTerminal()) return;
            const s = cl.attached orelse return;
            // Client geometry must never overwrite a cast's recorded
            // dimensions — only cast resize events change the grid.
            const pty = s.ptyPtr() orelse return;
            if (frame.payload.len < 4) return;
            const rows = std.mem.readInt(u16, frame.payload[0..2], .little);
            const cols = std.mem.readInt(u16, frame.payload[2..4], .little);
            wire.validateTerminalSize(rows, cols) catch {
                // Tagged: an untagged rejection was dropped by the GUI (or
                // charged to an unrelated pending rename/record) and the
                // user just kept a mis-sized grid with no message.
                cl.queueErrFor(wire.TERMINAL_SIZE_PROTOCOL_ERROR, "resize");
                return;
            };
            // A reattaching client replays its size. It may wait for the
            // answer; for everyone else nothing changed.
            if (rows == s.screen.rows and cols == s.screen.cols) return self.offerSnapshot(cl, s);
            s.screen.resize(cols, rows) catch return;
            pty.setSize(rows, cols);
            if (s.cast_recorder) |*rec| rec.resize(nowMs(), cols, rows);
            // Geometry changed: every attached client needs a
            // fresh snapshot (event streams assume fixed grids).
            self.broadcastSnapshot(s);
        },
        .list => self.handleList(cl, frame.payload),
        .kill => self.handleKill(cl, frame.payload),
        .rename => self.handleRename(cl, frame.payload),
        .shutdown => {
            retire(self, cl);
            cl.queueJson(.ok, .{ .ok = true });
        },
        .quit_idle => handleQuitIdle(self, cl, frame.payload),
        .udp_ticket_req => handleUdpTicketReq(self, cl, frame.payload),
        .fs_op => handleFsOp(self, cl, frame.payload),
        // NOT attach-scoped (like fs_op): the web store belongs to the
        // daemon host, served by whichever process owns the connection.
        .web_op => handleWebOp(self, cl, frame.payload),
        .fs_write => handleFsWrite(self, cl, frame.payload),
        .file_open => handleFileOpen(self, cl, frame.payload),
        .file_data => handleFileData(self, cl, frame.payload),
        .file_close => handleFileClose(self, cl, frame.payload),
        .file_get => handleFileGet(self, cl, frame.payload),
        .file_list => handleFileList(self, cl, frame.payload),
        .app_list => handleAppList(self, cl),
        .app_a11y => handleAppA11y(self, cl, frame.payload),
        .app_debug => self.handleAppDebug(cl, frame.payload),
        .rec_start => handleRecStart(self, cl, frame.payload),
        .play_control => self.handlePlayControl(cl, frame.payload),
        .panel_request => self.handlePanelRequest(cl, frame.payload),
        .panel_reply => self.handlePanelReply(cl, frame.payload),
        .search => self.handleSearch(cl, frame.payload),
        .log_get => self.handleLogGet(cl, frame.payload),
        .forward_open => self.handleForward(cl, frame.payload),
        .stream_open => daemon_stream.handleStream(self, cl, frame.payload),
        // NOT attach-scoped (like fs_op): served by whichever process
        // owns the client connection — the broker, in broker mode.
        .lsp_open => self.handleLspOpen(cl, frame.payload),
        // NOT attach-scoped either: the helper renders on the daemon's
        // host and belongs to the client connection, not to a session.
        .web_helper_open => self.handleWebHelperOpen(cl, frame.payload),
        .web_helper_connect => self.handleWebHelperConnect(cl, frame.payload),
        // NOT attach-scoped: the broker keeps the tombstones.
        .tombstone_get => self.handleTombstoneGet(cl, frame.payload),
        .fg_signal => self.handleFgSignal(cl, frame.payload),
        .reset_terminal => {
            if (cl.drivesTerminal()) if (cl.attached) |s| self.resetTerminal(s);
        },
        .clear_text => if (cl.drivesTerminal() and frame.payload.len == 1) {
            const what = std.enums.fromInt(Screen.ClearWhat, frame.payload[0]) orelse return;
            if (cl.attached) |s| self.clearText(s, what);
        },
        // NOT attach-scoped: the broker keeps the peer table; a worker
        // refuses these, naming why.
        .peer_register => daemon_peers.handleRegister(self, cl, frame.payload),
        .peer_list_req => daemon_peers.handleListReq(self, cl, frame.payload),
        .peer_send => daemon_peers.handleSend(self, cl, frame.payload),
        .peer_ack => daemon_peers.handleAck(self, cl, frame.payload),
        .peer_retract => daemon_peers.handleRetract(self, cl, frame.payload),
        .peer_recalled => daemon_peers.handleRecalled(self, cl, frame.payload),
        .peer_hook_presence => daemon_peers.handleHookPresence(self, cl, frame.payload),
        .peer_reload => daemon_peers.handleReload(self, cl),
        // Federation: a hub's link (the broker keeps the routes).
        .peer_hub_hello => daemon_peers.handleHubHello(self, cl, frame.payload),
        // A call-in member's link (on a hub).
        .peer_member_hello => daemon_peers.handleMemberHello(self, cl, frame.payload),
        .peer_hub_relay, .peer_member_relay => daemon_peers.handleRelay(self, cl, frame.ftype, frame.payload),
        // A federation link's beat: liveness only, never answered.
        .peer_link_beat => daemon_peers.handleBeat(self, cl),
        // The broker keeps subjects; on an attached session the worker
        // hands it to the broker for that session's peer.
        .peer_subject => daemon_peers.handleSubject(self, cl, frame.payload),
        .rec_stop => {
            const s = cl.attached orelse {
                cl.queueErr("not attached");
                return;
            };
            if (s.cast_recorder) |*rec| {
                rec.finish();
                s.cast_recorder = null;
                cl.queueJson(.ok, .{ .ok = true });
            } else cl.queueErr("session is not recording");
        },
        .chan_data => {
            const id = wire.decodeChanId(frame.payload) orelse return;
            const ch = findChannel(self, id) orelse return;
            if (ch.dead) return;
            if (ch.native != null) {
                if (!dmod.Daemon.nativeViewer(cl, ch.session.?)) return;
                // Input-shaped units are gated on the controller
                // lease INSIDE nativeClientData (data-transfer
                // replies must keep flowing for every viewer).
                return self.nativeClientData(cl, ch, frame.payload[4..]);
            }
            if (ch.pa != null) {
                if (!dmod.Daemon.audioViewer(cl, ch.session.?)) return;
                return self.paClientData(cl, ch, frame.payload[4..]);
            }
            if (ch.client != cl) return;
            if (ch.tcp) {
                // Raw bytes toward the forward target; the
                // writable path drains `pending` (EAGAIN-safe).
                ch.pending.appendSlice(self.allocator, frame.payload[4..]) catch {
                    self.closeChannel(ch, true);
                    return;
                };
                self.channelWritable(ch);
                return;
            }
            const chs = ch.session orelse return;
            if (chs.winstream) |ws| {
                var pos: usize = 0;
                const bytes = frame.payload[4..];
                while (wsproto.peelUnit(bytes[pos..]) catch null) |p| {
                    ws.handleInput(p.unit);
                    pos += p.consumed;
                }
            }
        },
        .chan_close => {
            const id = wire.decodeChanId(frame.payload) orelse return;
            const ch = findChannel(self, id) orelse return;
            // A viewer dropping its side of a NATIVE (or audio)
            // channel is just that viewer going away — the app is
            // durable and keeps running for everyone else (and
            // for a later reattach). Only winstream dies with its
            // client.
            if (ch.native != null or ch.pa != null) return;
            if (ch.client != cl) return;
            ch.dead = true;
        },
        else => cl.queueErr("unknown frame type"),
    }
}

/// Leave the run loop on a client's request, telling every OTHER client
/// it is intentional (`.gone`) so nobody paints a crash face on the EOF.
/// A worker's clients are on the WORKER, not here, and a bare control-fd
/// close would read as a crash to them: each worker gets a graceful 'K'
/// so it flushes its own `.gone` before exiting (the buffered datagram is
/// delivered even though this process is about to stop).
fn retire(self: *Daemon, cl: *Client) void {
    for (self.clients.items) |other| {
        if (other != cl and !other.dead) other.queueFrame(.gone, "");
    }
    // A handover leaves the workers running for the next broker to
    // adopt: no 'K', and the control-fd close at exit orphans them.
    if (!self.handing_over) {
        for (self.workers.items) |w| {
            if (!w.dead and !w.adopting) w.stop();
        }
    }
    self.running = false;
}

/// Why this daemon may not retire right now, or null when it holds
/// nothing anyone would lose. Clients merely connected do not count:
/// they get `.gone` and reconnect to the replacement.
fn busyReason(self: *Daemon, buf: []u8) ?[]const u8 {
    var workers: usize = 0;
    for (self.workers.items) |w| {
        if (!w.dead) workers += 1;
    }
    var jobs: usize = 0;
    for (self.fs_jobs.items) |j| {
        if (j.state == .running or j.state == .paused) jobs += 1;
    }
    const sessions = self.sessions.items.len + workers;
    const transfers = self.uploads.items.len + self.downloads.items.len;
    if (sessions == 0 and jobs == 0 and transfers == 0 and self.debug_jobs.items.len == 0 and self.channels.items.len == 0)
        return null;
    return std.fmt.bufPrint(buf, "busy: {d} session(s), {d} running job(s), {d} transfer(s), {d} debugger job(s), {d} open channel(s)", .{
        sessions, jobs, transfers, self.debug_jobs.items.len, self.channels.items.len,
    }) catch "busy";
}

/// `quit_idle`: retire ONLY if nothing is held at this very moment. The
/// check and the exit happen in one frame dispatch, so a session
/// spawned between a client's probe and its request is refused rather
/// than killed (the `.shutdown` path old daemons need is unconditional).
/// `{"handover":true}` (welcome flag `worker_handover`) retires a broker
/// that holds SESSIONS too: its workers are left running and the next
/// broker adopts them (daemon_adopt.zig). Old daemons ignore the field
/// and keep refusing a busy retire, which is the safe answer.
/// Only a client of a newer build is heard: one of 0.2.6 or before asks at
/// every connect and says nothing about itself. `by_hand` is a person who
/// wants the daemon of an older program back.
pub fn handleQuitIdle(self: *Daemon, cl: *Client, payload: []const u8) void {
    if (self.isWorker()) {
        cl.queueJson(.ok, .{ .ok = false, .@"error" = "a session worker never retires on request; ask the broker" });
        return;
    }
    var buf: [192]u8 = undefined;
    const Req = struct { handover: bool = false, version: []const u8 = "", build_time: ?i64 = null, build_count: i64 = 0, by_hand: bool = false };
    var handover = false;
    var newer = false;
    if (std.json.parseFromSlice(Req, self.allocator, payload, .{ .ignore_unknown_fields = true })) |parsed| {
        defer parsed.deinit();
        handover = parsed.value.handover;
        newer = (upgrade.Build{ .version = parsed.value.version, .time = parsed.value.build_time, .count = parsed.value.build_count }).newerThan(.mine) or parsed.value.by_hand;
    } else |_| {}
    if (!newer) {
        log.info("stays: asked to retire by a client that is not a newer build", .{});
        cl.queueJson(.ok, .{ .ok = false, .@"error" = "not asked by a newer build; `" ++ upgrade.HANDOVER_COMMAND ++ "` replaces it anyway" });
        return;
    }
    if (handover) {
        if (daemon_adopt.handoverBlocker(self, &buf)) |reason| {
            cl.queueJson(.ok, .{ .ok = false, .@"error" = reason });
            return;
        }
        var kept: usize = 0;
        for (self.workers.items) |w| {
            if (!w.dead) kept += 1;
        }
        self.handing_over = true;
        log.info("handing over {d} session worker(s) to the next broker", .{kept});
        retire(self, cl);
        cl.queueJson(.ok, .{ .ok = true, .handover = true, .sessions = kept });
        return;
    }
    if (busyReason(self, &buf)) |reason| {
        cl.queueJson(.ok, .{ .ok = false, .@"error" = reason });
        return;
    }
    retire(self, cl);
    cl.queueJson(.ok, .{ .ok = true });
}

/// `quit_idle` as a client of a newer build sends it.
const TEST_NEWER = "{\"version\":\"999.0.0\"}";

test "quit_idle retires an idle daemon in one step and refuses a busy one" {
    const t = std.testing;
    const d = try testdaemon.bare(.broker);
    defer d.deinit();
    const requester = try testdaemon.client(d, 1);
    const bystander = try testdaemon.client(d, 2);

    // A live worker (the broker's view of a session) is the race the
    // frame exists to close: refused, and the daemon keeps running.
    const worker = try testdaemon.hosted(d, "late", -1);
    handleQuitIdle(d, requester, TEST_NEWER);
    try t.expect(d.running);
    const refusal = try testdaemon.answer(requester, .ok);
    try testdaemon.expectWords("\"ok\":false", refusal);
    try testdaemon.expectWords("1 session(s)", refusal);
    try t.expectEqual(@as(usize, 0), bystander.wbuf.items.len);

    // A dead worker is on its way out and holds nothing.
    worker.dead = true;
    // The clients of 0.2.6 and before say nothing about their build, this
    // build itself is not newer, and nothing gives a daemon to an older one.
    for ([_][]const u8{ "", "{}", "{\"handover\":true}", "{\"handover\":true,\"version\":\"0.0.1\",\"build_time\":9000000000}", "nonsense" }) |asked| {
        handleQuitIdle(d, requester, asked);
        try t.expect(d.running and !d.handing_over);
        try testdaemon.expectAnswer(requester, .ok, "\"ok\":false");
        try t.expectEqual(@as(usize, 0), bystander.wbuf.items.len);
    }
    // Except when a person says so.
    handleQuitIdle(d, requester, "{\"version\":\"0.0.1\",\"by_hand\":true}");
    try t.expect(!d.running);
    try testdaemon.expectAnswer(requester, .ok, "\"ok\":true");
    _ = try testdaemon.answer(bystander, .gone);
    d.running = true;
    handleQuitIdle(d, requester, TEST_NEWER);
    try t.expect(!d.running);
    try testdaemon.expectAnswer(requester, .ok, "\"ok\":true");
    // The other client learns the exit is intentional.
    _ = try testdaemon.answer(bystander, .gone);

    // A worker never answers for its broker.
    d.running = true;
    d.role = .worker;
    handleQuitIdle(d, requester, TEST_NEWER);
    try t.expect(d.running);
    try testdaemon.expectAnswer(requester, .ok, "\"ok\":false");
}

test "a frame the peer sent before closing is still served after a write to it fails" {
    // The interleaving smoke-mux's app-flag stage hit: the daemon writes
    // the snapshot, the client reads it, sends `kill` and closes; the
    // daemon's next write (the snapshot's tail) fails EPIPE before it
    // polls the client readable. Dying there dropped the queued `kill`.
    const t = std.testing;
    const a = t.allocator;
    platform.ignoreSigpipe();
    var fds: [2]c_int = undefined;
    try t.expect(c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &fds) == 0);
    try t.expect(c.fcntl(fds[0], c.F_SETFL, @as(c_int, c.O_NONBLOCK)) == 0);
    const d = try testdaemon.bare(.broker);
    defer d.deinit();
    const cl = try testdaemon.client(d, 1);
    cl.fd = fds[0];

    // 1. The peer's last frame is in flight, and the peer is gone.
    var last: std.ArrayList(u8) = .empty;
    defer last.deinit(a);
    try wire.appendFrame(&last, a, .quit_idle, TEST_NEWER);
    try t.expectEqual(@as(isize, @intCast(last.items.len)), c.write(fds[1], last.items.ptr, last.items.len));
    _ = c.close(fds[1]);

    // 2. Output still queued for it fails to write: the client lives on,
    // holding nothing more to send.
    cl.queueFrame(.events, "tail");
    cl.writePending();
    try t.expect(!cl.dead);
    try t.expect(cl.write_closed);
    try t.expectEqual(@as(usize, 0), cl.queuedBytes());

    // 3. Its input is still read and served: the idle daemon retires.
    try t.expect(d.running);
    clientReadable(d, cl);
    try t.expect(!d.running);
    try t.expect(!cl.dead);
    // A reply to a reader that is gone is dropped, not queued.
    try t.expectEqual(@as(usize, 0), cl.queuedBytes());

    // 4. The end of its input is what ends it.
    clientReadable(d, cl);
    try t.expect(cl.dead);
}

test "a read of many small frames is served in order without losing a split frame" {
    const t = std.testing;
    const a = t.allocator;
    var fds: [2]c_int = undefined;
    try t.expect(c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &fds) == 0);
    defer _ = c.close(fds[1]);
    platform.roomyStream(fds[1]); // the writes below block, and nobody else reads
    try t.expect(c.fcntl(fds[0], c.F_SETFL, @as(c_int, c.O_NONBLOCK)) == 0);
    const d = try testdaemon.bare(.broker);
    defer d.deinit();
    const cl = try testdaemon.client(d, 1);
    cl.fd = fds[0];

    // Unattached keystrokes (each refused or dropped, never fatal), then the
    // frame whose effect is visible, split across two reads.
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(a);
    for (0..3000) |_| try wire.appendFrame(&stream, a, .input, "k");
    try wire.appendFrame(&stream, a, .quit_idle, TEST_NEWER);
    const split = stream.items.len - 2;
    var off: usize = 0;
    while (off < split) {
        const n = c.write(fds[1], stream.items.ptr + off, split - off);
        try t.expect(n > 0);
        off += @intCast(n);
        // Each call reads at most 16 KiB: drain until nothing is pending.
        var pfd = c.struct_pollfd{ .fd = fds[0], .events = c.POLLIN, .revents = 0 };
        while (!cl.dead and c.poll(&pfd, 1, 0) > 0) clientReadable(d, cl);
    }
    try t.expect(!cl.dead);
    try t.expect(d.running);
    // Only the split frame is still buffered, without its last 2 bytes.
    try t.expectEqual(@as(usize, wire.header_size + TEST_NEWER.len - 2), cl.rbuf.items.len - cl.rhead);
    try t.expectEqual(@as(isize, 2), c.write(fds[1], stream.items.ptr + split, 2));
    clientReadable(d, cl);
    try t.expect(!cl.dead);
    try t.expect(!d.running);
    try t.expectEqual(@as(usize, 0), cl.rbuf.items.len);
    try t.expectEqual(@as(usize, 0), cl.rhead);
}

/// The session's child, a `cat`, has to give back `line` and nothing else:
/// whatever was typed before it would come back before it.
fn testEchoes(s: *Session, line: []const u8) !void {
    // Once as the terminal's echo, once from `cat`.
    var want_buf: [64]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "{s}\r\n{s}\r\n", .{ line, line });
    const fd = s.ptyPtr().?.master_fd;
    var buf: [256]u8 = undefined;
    var got: usize = 0;
    var pfd = c.struct_pollfd{ .fd = fd, .events = c.POLLIN, .revents = 0 };
    while (!std.mem.endsWith(u8, buf[0..got], want)) {
        if (c.poll(&pfd, 1, 2000) <= 0) return error.NothingEchoed;
        const n = c.read(fd, buf[got..].ptr, buf.len - got);
        if (n <= 0) return error.NothingEchoed;
        got += @intCast(n);
    }
    try std.testing.expectEqualStrings(want, buf[0..got]);
}

/// The `view_only` field of the newest `control_state` queued for `cl`.
fn testViewOnlyEcho(cl: *Client) !?bool {
    var pos: usize = 0;
    var echo: ?bool = null;
    while (try wire.peelFrame(cl.wbuf.items[pos..])) |p| {
        pos += p.consumed;
        if (p.frame.ftype != .control_state) continue;
        const parsed = try std.json.parseFromSlice(struct { view_only: ?bool = null }, std.testing.allocator, p.frame.payload, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        echo = parsed.value.view_only;
    }
    cl.wbuf.clearRetainingCapacity();
    return echo;
}

/// A window's attachment.
const WINDOW: @import("daemon_sessions.zig").AttachSpec = .{ .kind = .gui, .read_only = false, .want_control = false, .panel_only = false, .panel_rpc = 0, .identity_first = false };
/// The same of one that only watches.
const WATCHING: @import("daemon_sessions.zig").AttachSpec = .{ .kind = .gui, .read_only = true, .want_control = false, .view_only = true, .panel_only = false, .panel_rpc = 0, .identity_first = false };

test "attach after a fast exit preserves negotiated identity and final screen ordering" {
    const t = std.testing;
    const d = try testdaemon.bare(.worker);
    defer d.deinit();
    const s = try testdaemon.spawn(d, .{ .name = "brief", .argv = &.{ "/bin/sh", "-c", "exit 7" }, .local = true, .rows = 2, .cols = 8 });
    s.exited = true;
    s.exit_status = 7;
    for ([_]bool{ true, false }) |identity_first| {
        const cl = try testdaemon.client(d, if (identity_first) 1 else 2);
        d.attachClientToSession(cl, s, .{ .kind = .gui, .read_only = false, .want_control = false, .panel_only = false, .panel_rpc = 1, .identity_first = identity_first }, "test");
        var frames = cl.wbuf.items;
        if (identity_first) {
            const meta = (try wire.peelFrame(frames)).?;
            try t.expectEqual(wire.FrameType.session_meta, meta.frame.ftype);
            try t.expect(std.mem.indexOf(u8, meta.frame.payload, &s.origin_id) != null);
            frames = frames[meta.consumed..];
        }
        const snap = (try wire.peelFrame(frames)).?;
        try t.expectEqual(wire.FrameType.snapshot, snap.frame.ftype);
        frames = frames[snap.consumed..];
        while (try wire.peelFrame(frames)) |p| {
            frames = frames[p.consumed..];
            if (p.frame.ftype == .exit) {
                try t.expectEqual(@as(i32, 7), std.mem.readInt(i32, p.frame.payload[0..4], .little));
                break;
            }
        } else return error.MissingExit;
    }
}

test "a resize drag queues no more than a backlog and ends on the final size" {
    const t = std.testing;
    const d = try testdaemon.bare(.worker);
    defer d.deinit();
    const s = try testdaemon.spawn(d, .{ .name = "drag", .argv = &.{"/bin/cat"}, .local = true, .rows = 50, .cols = 300 });
    var batch = d.ingestBegin(s);
    for (0..1200) |_| dmod.ingestBytes(s, &batch, "line\r\n");
    d.ingestFinish(s, &batch, true);
    const viewer = try testdaemon.client(d, 1);
    const sender = try testdaemon.client(d, 2);
    for ([_]*Client{ viewer, sender }) |cl|
        d.attachClientToSession(cl, s, WINDOW, "test");
    // The six of the drag are far more than the 8 MiB that may wait.
    const one = viewer.queuedBytes();
    try t.expect(one > 2 << 20);

    var rz: [4]u8 = undefined;
    std.mem.writeInt(u16, rz[0..2], 50, .little);
    for (0..6) |step| {
        std.mem.writeInt(u16, rz[2..4], @intCast(299 - step), .little);
        handleFrame(d, sender, .{ .ftype = .resize, .payload = &rz });
    }
    for ([_]*Client{ viewer, sender }) |cl| {
        try t.expect(!cl.dead);
        try t.expect(cl.queuedBytes() < (8 << 20) + one);
        cl.wbuf.clearRetainingCapacity();
    }
    // Once drained, one snapshot brings each to the size the drag ended on.
    try d.tick(0);
    for ([_]*Client{ viewer, sender }) |cl| {
        const p = (try wire.peelFrame(cl.wbuf.items)) orelse return error.TestUnexpectedResult;
        try t.expectEqual(wire.FrameType.snapshot, p.frame.ftype);
        const body = (try snapshot.peelEnvelope(p.frame.payload)).body;
        try t.expectEqual(@as(u16, 294), std.mem.readInt(u16, body[4..6], .little));
        cl.wbuf.clearRetainingCapacity();
    }
}

/// The far end of a viewer's socket on a slow link: it takes a little at a
/// time, and an event that does not follow what it has is an error.
const SlowViewer = struct {
    fd: c_int,
    bytes: std.ArrayList(u8) = .empty,
    at: usize = 0,
    snapshots: usize = 0,
    seq: u64 = 0,

    fn deinit(self: *SlowViewer) void {
        _ = c.close(self.fd);
        self.bytes.deinit(std.testing.allocator);
    }

    /// Whether there was anything to read.
    fn read(self: *SlowViewer) !bool {
        var buf: [32 << 10]u8 = undefined;
        const n = c.recv(self.fd, &buf, buf.len, c.MSG_DONTWAIT);
        if (n <= 0) return false;
        try self.bytes.appendSlice(std.testing.allocator, buf[0..@intCast(n)]);
        while (try wire.peelFrame(self.bytes.items[self.at..])) |p| {
            self.at += p.consumed;
            switch (p.frame.ftype) {
                .snapshot => {
                    self.snapshots += 1;
                    self.seq = std.mem.readInt(u64, p.frame.payload[0..8], .little);
                },
                .events => {
                    try std.testing.expectEqual(self.seq, std.mem.readInt(u64, p.frame.payload[0..8], .little));
                    self.seq += std.mem.readInt(u32, p.frame.payload[8..12], .little);
                },
                else => {},
            }
        }
        return true;
    }

    /// Reads all that the daemon still has for `cl`.
    fn catchUp(self: *SlowViewer, d: *Daemon, cl: *Client) !void {
        for (0..50_000) |_| {
            try d.tick(0);
            if (!try self.read() and cl.queuedBytes() == 0) return;
        }
        return error.NeverCaughtUp;
    }
};

fn printTo(d: *Daemon, s: *Session, text: []const u8, times: usize) void {
    var batch = d.ingestBegin(s);
    for (0..times) |_| dmod.ingestBytes(s, &batch, text);
    d.ingestFinish(s, &batch, true);
}

test "a snapshot larger than the backlog is sent once while its session keeps printing" {
    const t = std.testing;
    const d = try testdaemon.bare(.worker);
    defer d.deinit();
    const s = try testdaemon.spawn(d, .{ .name = "big", .argv = &.{"/bin/cat"}, .local = true, .rows = 50, .cols = 300 });
    printTo(d, s, "line\r\n", 5000);

    var ends: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&ends));
    var viewer = SlowViewer{ .fd = ends[1] };
    defer viewer.deinit();
    const cl = try testdaemon.client(d, 1);
    cl.fd = ends[0];
    try t.expect(c.fcntl(cl.fd, c.F_SETFL, c.O_NONBLOCK) == 0);
    d.attachClientToSession(cl, s, WINDOW, "test");
    try t.expect(cl.queuedBytes() > 10 << 20);

    // Every look of the viewer finds the session at work, as a program with
    // a spinner is. What it prints follows the snapshot, none of it lost.
    for (0..50_000) |_| {
        if (viewer.snapshots > 0) break;
        printTo(d, s, ".", 1);
        try d.tick(0);
        _ = try viewer.read();
    }
    try viewer.catchUp(d, cl);
    try t.expectEqual(@as(usize, 1), viewer.snapshots);
    try t.expectEqual(s.seq, viewer.seq);

    // What waits BEHIND a snapshot is a backlog as ever: the session's
    // output is held back, and one more snapshot makes up for it.
    d.queueSnapshot(cl, s);
    const other = try t.allocator.alloc(u8, (8 << 20) + 1);
    defer t.allocator.free(other);
    @memset(other, 'x');
    cl.queueFrame(.log_data, other);
    printTo(d, s, "missed", 1);
    try t.expect(cl.needs_resync);
    try viewer.catchUp(d, cl);
    try t.expectEqual(@as(usize, 3), viewer.snapshots);
    try t.expectEqual(s.seq, viewer.seq);
    try t.expect(!cl.needs_resync);
}

test "a resize to the current size answers only the client that sent it" {
    const t = std.testing;
    const d = try testdaemon.bare(.worker);
    defer d.deinit();
    const s = try testdaemon.spawn(d, .{ .name = "same", .argv = &.{"/bin/cat"}, .local = true, .rows = 24, .cols = 80 });
    const viewer = try testdaemon.client(d, 1);
    const sender = try testdaemon.client(d, 2);
    for ([_]*Client{ viewer, sender }) |cl| {
        d.attachClientToSession(cl, s, WINDOW, "test");
        cl.wbuf.clearRetainingCapacity();
    }
    viewer.wbuf.clearRetainingCapacity();

    var rz: [4]u8 = undefined;
    std.mem.writeInt(u16, rz[0..2], 24, .little);
    std.mem.writeInt(u16, rz[2..4], 80, .little);
    handleFrame(d, sender, .{ .ftype = .resize, .payload = &rz });
    const answer = (try wire.peelFrame(sender.wbuf.items)) orelse return error.TestUnexpectedResult;
    try t.expectEqual(wire.FrameType.snapshot, answer.frame.ftype);
    try t.expectEqual(@as(usize, 0), viewer.queuedBytes());
    std.mem.writeInt(u16, rz[2..4], 81, .little);
    handleFrame(d, sender, .{ .ftype = .resize, .payload = &rz });
    try t.expect(viewer.queuedBytes() > 0);
}

test "reset_terminal resets the session for all who watch it and its program hears nothing" {
    const t = std.testing;
    const Event = @import("../parser/event.zig").Event;
    const d = try testdaemon.bare(.worker);
    defer d.deinit();
    const s = try testdaemon.spawn(d, .{ .name = "mess", .argv = &.{"/bin/cat"}, .local = true, .rows = 24, .cols = 80 });
    const owner = try testdaemon.client(d, 1);
    const watcher = try testdaemon.client(d, 2);
    d.attachClientToSession(owner, s, WINDOW, "test");
    d.attachClientToSession(watcher, s, WATCHING, "test");

    // What a program that died left on, and a title it never finished.
    var batch = d.ingestBegin(s);
    dmod.ingestBytes(s, &batch, "\x1b[?1049h\x1b[?1003h\x1b[2;4r\x1b(0\x1b]0;half a ti");
    d.ingestFinish(s, &batch, true);
    for ([_]*Client{ owner, watcher }) |cl| cl.wbuf.clearRetainingCapacity();
    const seq = s.seq;

    handleFrame(d, watcher, .{ .ftype = .reset_terminal, .payload = "" });
    try t.expectEqual(seq, s.seq);
    try t.expect(s.screen.use_alt);

    handleFrame(d, owner, .{ .ftype = .reset_terminal, .payload = "" });
    try t.expect(!s.screen.use_alt);
    try t.expectEqual(0, s.screen.mouse_mode);
    try t.expectEqual(0, s.screen.scroll_top);
    try t.expectEqual(.ascii, s.screen.charset_g0);
    const Seen = struct {
        resets: u32 = 0,
        fn apply(self: *@This(), ev: Event) void {
            if (ev == .esc_final and ev.esc_final.final == 'c') self.resets += 1;
        }
    };
    for ([_]*Client{ owner, watcher }) |cl| {
        var seen = Seen{};
        try t.expectEqual(seq + 1, try wire.applyEventFrame(try testdaemon.answer(cl, .events), seq, t.allocator, &seen, Seen.apply));
        try t.expectEqual(1, seen.resets);
    }

    // What the program prints next is text, not the rest of that title.
    batch = d.ingestBegin(s);
    dmod.ingestBytes(s, &batch, "ok");
    d.ingestFinish(s, &batch, true);
    try t.expectEqual('o', s.screen.cellAt(0, 0).rune);
    // It gives back what is typed now, and heard nothing before it.
    handleFrame(d, owner, .{ .ftype = .input, .payload = "typed\n" });
    try testEchoes(s, "typed");
}

/// How often the test's key or its link is in what an attach would send.
fn keysSent(screen: *const Screen) !usize {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try snapshot.serialize(screen, &out, a);
    const rune: [4]u8 = @bitCast(@as(u32, '\u{1F511}'));
    return std.mem.count(u8, out.items, &rune) + std.mem.count(u8, out.items, "https://key");
}

test "clear_text takes text from the session, its log and all who watch, and its program hears nothing" {
    const t = std.testing;
    const Harness = @import("../parser/test_harness.zig").Harness;
    const d = try testdaemon.bare(.worker);
    defer d.deinit();
    const s = try testdaemon.spawn(d, .{ .name = "key", .argv = &.{"/bin/cat"}, .local = true, .rows = 2, .cols = 20 });
    const owner = try testdaemon.client(d, 1);
    const watcher = try testdaemon.client(d, 2);
    d.attachClientToSession(owner, s, WINDOW, "test");
    d.attachClientToSession(watcher, s, WATCHING, "test");

    // Left on the alternate screen, scrolled away with a link, and shown.
    const text = "\x1b[?1049h\u{1F511}\x1b[?1049l\x1b]8;;https://key\x07\u{1F511}\x1b]8;;\x07\r\n\r\n\u{1F511}!";
    for ([_]struct { Screen.ClearWhat, usize }{ .{ .scrollback, 1 }, .{ .all, 0 } }) |case| {
        const what, const left = case;
        var batch = d.ingestBegin(s);
        dmod.ingestBytes(s, &batch, text);
        d.ingestFinish(s, &batch, true);
        const seq = s.seq;
        const sent = try keysSent(s.screen);
        try t.expect(sent >= 4);

        // A watcher may not, and an unknown byte asks for nothing.
        handleFrame(d, watcher, .{ .ftype = .clear_text, .payload = &.{@intFromEnum(what)} });
        for ([_][]const u8{ "", "\x09" }) |bad| handleFrame(d, owner, .{ .ftype = .clear_text, .payload = bad });
        try t.expectEqual(seq, s.seq);
        try t.expectEqual(sent, try keysSent(s.screen));

        for ([_]*Client{ owner, watcher }) |cl| cl.wbuf.clearRetainingCapacity();
        handleFrame(d, owner, .{ .ftype = .clear_text, .payload = &.{@intFromEnum(what)} });
        try t.expectEqual(left, try keysSent(s.screen));
        try t.expectEqual(0, s.log.lines.items.len + s.log.cur.items.len);
        for ([_]*Client{ owner, watcher }) |cl| {
            const window = try Harness.open(20, 2);
            defer window.close();
            window.feed(text);
            const p = (try wire.peelFrame(cl.wbuf.items)) orelse return error.TestUnexpectedResult;
            try t.expectEqual(seq + 1, try wire.applyEventFrame(p.frame.payload, seq, t.allocator, window.screen, Screen.apply));
            try t.expectEqual(left, try keysSent(window.screen));
        }
    }

    // `clear` typed at a prompt empties the log too; a server that clears
    // its screen at every build keeps the log an assistant reads.
    for ([_]bool{ true, false }) |app| {
        s.app = app;
        var batch = d.ingestBegin(s);
        dmod.ingestBytes(s, &batch, "built\r\n\x1b[3J");
        d.ingestFinish(s, &batch, true);
        try t.expectEqual(@as(usize, if (app) 1 else 0), s.log.lines.items.len);
    }
    // It gives back what is typed now, and heard nothing before it.
    handleFrame(d, owner, .{ .ftype = .input, .payload = "typed\n" });
    try testEchoes(s, "typed");
}

test "a view-only client cannot type into, paste into or resize a terminal session" {
    const t = std.testing;
    const d = try testdaemon.bare(.worker);
    defer d.deinit();
    const s = try testdaemon.spawn(d, .{ .name = "agent", .argv = &.{"/bin/cat"}, .local = true, .rows = 24, .cols = 80 });

    const watcher = try testdaemon.client(d, 1);
    d.attachClientToSession(watcher, s, WATCHING, "test");
    try t.expect(watcher.view_only and watcher.read_only);
    try t.expectEqual(@as(?bool, true), try testViewOnlyEcho(watcher));

    // Keys, a bracketed paste and an SGR mouse report: all `.input`.
    handleFrame(d, watcher, .{ .ftype = .input, .payload = "typed\n" });
    handleFrame(d, watcher, .{ .ftype = .input, .payload = "\x1b[200~pasted\x1b[201~" });
    handleFrame(d, watcher, .{ .ftype = .input, .payload = "\x1b[<0;5;5M" });
    var rz: [4]u8 = undefined;
    std.mem.writeInt(u16, rz[0..2], 40, .little);
    std.mem.writeInt(u16, rz[2..4], 120, .little);
    handleFrame(d, watcher, .{ .ftype = .resize, .payload = &rz });
    try t.expectEqual(@as(u16, 80), s.screen.cols);
    try t.expectEqual(@as(u16, 24), s.screen.rows);

    // A one-shot `mux send` attach is read_only but NOT a watcher: it types.
    const sender = try testdaemon.client(d, 2);
    d.attachClientToSession(sender, s, .{ .kind = .cli, .read_only = true, .want_control = false, .panel_only = false, .panel_rpc = 0, .identity_first = false }, "test");
    try t.expectEqual(@as(?bool, false), try testViewOnlyEcho(sender));
    handleFrame(d, sender, .{ .ftype = .input, .payload = "sent\n" });
    try testEchoes(s, "sent");

    // Nor kill or rename it, or query its app's accessibility bus; each
    // refusal says why.
    watcher.wbuf.clearRetainingCapacity();
    handleFrame(d, watcher, .{ .ftype = .kill, .payload = "{\"name\":\"agent\"}" });
    handleFrame(d, watcher, .{ .ftype = .rename, .payload = "{\"name\":\"agent\",\"new_name\":\"renamed\"}" });
    handleFrame(d, watcher, .{ .ftype = .app_a11y, .payload = "" });
    try t.expectEqual(@as(usize, 1), d.sessions.items.len);
    try t.expectEqualStrings("agent", s.name);
    var refusals: usize = 0;
    var pos: usize = 0;
    while (try wire.peelFrame(watcher.wbuf.items[pos..])) |p| {
        pos += p.consumed;
        if (std.mem.indexOf(u8, p.frame.payload, "view-only") != null) refusals += 1;
    }
    try t.expectEqual(@as(usize, 3), refusals);
    // A one-shot client that is not a watcher still renames.
    sender.wbuf.clearRetainingCapacity();
    handleFrame(d, sender, .{ .ftype = .rename, .payload = "{\"name\":\"agent\",\"new_name\":\"renamed\"}" });
    try t.expect(std.mem.indexOf(u8, sender.wbuf.items, "view-only") == null);

    // Take control ends the watch: input and resize reach the session.
    watcher.wbuf.clearRetainingCapacity();
    handleFrame(d, watcher, .{ .ftype = .control_req, .payload = "{\"op\":\"takeover\"}" });
    try t.expect(!watcher.view_only);
    try t.expectEqual(@as(?bool, false), try testViewOnlyEcho(watcher));
    handleFrame(d, watcher, .{ .ftype = .input, .payload = "controlled\n" });
    try testEchoes(s, "controlled");
    handleFrame(d, watcher, .{ .ftype = .resize, .payload = &rz });
    try t.expectEqual(@as(u16, 120), s.screen.cols);
    try t.expectEqual(@as(u16, 40), s.screen.rows);
}

pub fn findChannel(self: *Daemon, id: u32) ?*Channel {
    for (self.channels.items) |ch| {
        if (ch.id == id) return ch;
    }
    return null;
}
