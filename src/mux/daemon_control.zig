//! The broker <-> worker control channel: worker-side datagram
//! handling ('A' handoff, 'K', 'R', 'n'), broker-side handling ('Y',
//! 'E', 'M', 'N'), the worker's metadata pushes, the datagram
//! primitives with SCM_RIGHTS, and the worker process entry. Split
//! out of daemon_serve.zig; functions take the owning *Daemon and are
//! aliased back into Daemon.

const std = @import("std");
const c = @import("../c.zig").c;
const wire = @import("wire.zig");
const platform = @import("../util/platform.zig");
const pulse = @import("pulse.zig");
const snapshot = @import("snapshot.zig");
const wlvcodec = @import("../wlhost/vcodec.zig");
const dmod = @import("daemon.zig");
const testdaemon = @import("testdaemon.zig");
const Daemon = dmod.Daemon;
const Client = dmod.Client;
const Worker = dmod.Worker;
const SpawnReq = dmod.SpawnReq;
const WorkerReady = dmod.WorkerReady;
const WorkerMeta = dmod.WorkerMeta;
const nowMs = @import("../util/clock.zig").nowMs;
const cwdOfPid = dmod.cwdOfPid;
const daemon_adopt = @import("daemon_adopt.zig");
const lifetime = @import("../util/lifetime.zig");
const daemon_peers = @import("daemon_peers.zig");
const daemon_hostlist = @import("daemon_hostlist.zig");
const reflect = @import("../util/reflect.zig");

// ── broker ↔ worker control channel (process isolation) ─────────
//
// A worker process owns one session and receives its clients as fds
// passed by the broker over a datagram control socketpair (SEQPACKET on
// Linux, DGRAM on Darwin — see platform.controlSocketpair). Each
// control message is one datagram: [opcode][payload], with at most one
// fd in SCM_RIGHTS. A non-positive recv means the channel is gone —
// test `n <= 0`, never `n == 0`, since Darwin reports a closed peer as
// -1/ECONNRESET. Worker-handled opcodes (workerOnControl): 'A' attach
// (payload is PassedClient's append-only byte encoding + the client fd),
// 'K' kill, 'R' broker-authoritative rename, 'n' result of a rename this
// worker forwarded, 'S' the peer running in the session's process tree
// (`daemon_peers.SessionPeer`). Broker-handled opcodes
// (brokerOnWorkerControl): 'Y' ready, 'E' spawn-failure reason, 'M'
// metadata push, 'N' an attached client's rename forwarded by the worker,
// 'T' why the session ends (`tombstones.End`, sent before the session
// goes), 'P' an attached client's `peer_subject` (`peermail.SubjectReq`),
// 'W' what the session's peer runs besides its main turn, read off its
// screen (`peermail.WorkReport`, `peerwork.zig`). 'L' asks the broker for
// its list of the whole computer and 'l' brings it (`daemon_hostlist.zig`).
// 'H' the oldest client handed over has arrived (only where
// `platform.sockets_die_in_transit`).

/// Longest control datagram a worker reads. An older worker reads 1024
/// bytes, so only an answer to its own question may be longer.
const WORKER_CONTROL_BUF: usize = daemon_hostlist.DATAGRAM_MAX;

/// Graceful worker stop, shared by the broker's 'K' and control EOF: close
/// panel scopes, tell live clients it is intentional, and leave the loop.
fn workerShutdown(self: *Daemon) void {
    for (self.sessions.items) |s| self.panelSessionClosed(s);
    for (self.clients.items) |cl| if (!cl.dead) cl.queueFrame(.gone, "");
    self.running = false;
}

/// Worker side: drain one control datagram and act on it.
pub fn workerOnControl(self: *Daemon) void {
    var buf: [WORKER_CONTROL_BUF]u8 = undefined;
    var passed: c_int = -1;
    const n = controlRecv(self.control_fd, &buf, &passed);
    if (n <= 0) {
        // Broker closed the control channel. An adoptable worker keeps
        // its session for the next broker (daemon_adopt.zig); one that
        // cannot be found again has no supervisor left and exits.
        if (passed >= 0) _ = c.close(passed);
        if (self.adopt_fd >= 0) {
            daemon_adopt.workerOrphaned(self);
            return;
        }
        workerShutdown(self);
        return;
    }
    switch (buf[0]) {
        'A' => {
            if (passed < 0) return;
            // The broker holds a copy of the socket until it hears this.
            if (comptime platform.sockets_die_in_transit) _ = controlTrySend(self.control_fd, "H", -1);
            addPassedClient(self, passed, PassedClient.decode(buf[1..@intCast(n)]));
        },
        'K' => workerShutdown(self),
        'R' => {
            if (passed >= 0) _ = c.close(passed);
            workerApplyRename(self, buf[0..@intCast(n)]);
        },
        'n' => {
            if (passed >= 0) _ = c.close(passed);
            workerRenameResult(self, buf[0..@intCast(n)]);
        },
        'S' => {
            if (passed >= 0) _ = c.close(passed);
            daemon_peers.workerApplyPeer(self, buf[1..@intCast(n)]);
        },
        'l' => {
            if (passed >= 0) _ = c.close(passed);
            daemon_hostlist.receive(self, buf[0..@intCast(n)]);
        },
        else => if (passed >= 0) {
            _ = c.close(passed);
        },
    }
}

/// The broker is the routing authority: it has already renamed its own record
/// and is telling us the new name. Nothing to negotiate.
fn workerApplyRename(self: *Daemon, payload: []const u8) void {
    if (payload.len <= 1 or self.sessions.items.len == 0) return;
    const session = self.sessions.items[0];
    session.renameTo(payload[1..]) catch return;
    @import("daemon_sessions.zig").nameWorker(session.name);
    self.broadcastSessionIdentity(session);
}

/// Forward an attached client's rename to the broker and answer that client
/// when the broker reports back.
pub fn workerRequestRename(self: *Daemon, cl: *Client, new_name: []const u8) void {
    if (self.worker_rename_request != null) {
        cl.queueErr("session rename already in progress");
        return;
    }
    if (self.sessions.items.len == 0) {
        cl.queueErr("no such session");
        return;
    }
    const session = self.sessions.items[0];
    if (std.mem.eql(u8, session.name, new_name)) {
        cl.queueJson(.ok, .{ .ok = true, .name = session.name });
        return;
    }
    const request_id = self.next_worker_rename_request;
    self.next_worker_rename_request +%= 1;
    if (self.next_worker_rename_request == 0) self.next_worker_rename_request = 1;
    var msg: [9 + dmod.MAX_SESSION_NAME]u8 = undefined;
    msg[0] = 'N';
    std.mem.writeInt(u64, msg[1..9], request_id, .little);
    @memcpy(msg[9..][0..new_name.len], new_name);
    if (!controlTrySend(self.control_fd, msg[0 .. 9 + new_name.len], -1)) {
        cl.queueErr("session rename could not reach the broker");
        return;
    }
    self.worker_rename_request = .{ .request_id = request_id, .requester_id = cl.id };
}

fn workerRenameResult(self: *Daemon, payload: []const u8) void {
    if (payload.len < 10) return;
    const request_id = std.mem.readInt(u64, payload[1..9], .little);
    const pending = self.worker_rename_request orelse return;
    if (pending.request_id != request_id) return;
    self.worker_rename_request = null;
    const ok = payload[9] != 0;
    const detail = payload[10..];
    for (self.clients.items) |candidate| {
        if (candidate.id != pending.requester_id or candidate.dead) continue;
        if (ok)
            candidate.queueJson(.ok, .{ .ok = true, .name = detail })
        else
            candidate.queueErr(if (detail.len > 0) detail else "broker refused session rename");
        return;
    }
}

/// The newest version of every negotiated `PassedClient` value a worker's
/// build can serve. Field names and types match the `PassedClient` fields
/// they cap. An adopted worker keeps running its OLD binary, so a broker
/// must never hand it a value its build rejects (a snapshot version past
/// its own once dropped every client of nine durable sessions).
///
/// The defaults are the values at e991f1b0, where adoption shipped: the
/// oldest build a broker can ever adopt. They are what a record without
/// `limits` reads as, and what a field added here later reads as for a
/// worker built before it, which is safe as long as each value only grows.
pub const WorkerLimits = struct {
    /// `wire.PROTO_VERSION` at e991f1b0.
    proto: u32 = 6,
    /// `wire.NATIVE_STATE_VERSION` at e991f1b0.
    native_state_max: u8 = 11,
    /// `snapshot.SNAPSHOT_VERSION` at e991f1b0; its `serializeVersion`
    /// rejects anything higher and the client is dropped after ten retries.
    snapshot_version: u8 = 11,
    /// `wire.PANEL_RPC_VERSION` at e991f1b0.
    panel_rpc: u8 = 2,

    /// What the oldest adoptable build serves.
    pub const oldest: WorkerLimits = .{};
    /// What this build serves; a forked worker runs this very binary.
    pub const this_build: WorkerLimits = .{
        .proto = wire.PROTO_VERSION,
        .native_state_max = wire.NATIVE_STATE_VERSION,
        .snapshot_version = snapshot.SNAPSHOT_VERSION,
        .panel_rpc = wire.PANEL_RPC_VERSION,
    };

    /// The field-wise minimum of two limit sets.
    pub fn meet(a: WorkerLimits, b: WorkerLimits) WorkerLimits {
        var out = a;
        inline for (comptime reflect.fields(WorkerLimits)) |f| {
            @field(out, f.name) = @min(@field(a, f.name), @field(b, f.name));
        }
        return out;
    }

    /// The limits an adoption record vouches for, never above this build's.
    /// `flat_snapshot_max` is the lone key workers built at 2a35649f sent
    /// (0 = absent); `limits` supersedes it.
    pub fn reported(limits: ?WorkerLimits, flat_snapshot_max: u8) WorkerLimits {
        var out = limits orelse oldest;
        if (limits == null and flat_snapshot_max != 0) out.snapshot_version = flat_snapshot_max;
        return out.meet(this_build);
    }

    comptime {
        for (reflect.fields(WorkerLimits)) |f| {
            if (@field(oldest, f.name) > @field(this_build, f.name))
                @compileError("WorkerLimits." ++ f.name ++ " fell below its e991f1b0 fallback; a fallback must never exceed what the oldest adoptable build serves");
        }
    }
};

/// How a broker treats each `PassedClient` field when the worker it hands
/// the client to may run an older build.
pub const HandoffClass = enum {
    /// A negotiated version, capped to the `WorkerLimits` field of the same name.
    capped,
    /// Something the client CAN receive; a worker sends only what its own
    /// build produces, so a newer capability is inert there.
    worker_filtered,
    /// A per-attach request or identity; a worker that predates its byte
    /// ignores it.
    request,
};

/// Every `PassedClient` field, classified. An unclassified field fails the
/// build: a new negotiated value must decide whether it needs a cap.
pub const handoff_policy = [_]struct { name: []const u8, class: HandoffClass }{
    .{ .name = "proto", .class = .capped },
    .{ .name = "native_state_max", .class = .capped },
    .{ .name = "snapshot_version", .class = .capped },
    .{ .name = "panel_rpc", .class = .capped },
    .{ .name = "video_codecs", .class = .worker_filtered },
    .{ .name = "audio_channels", .class = .worker_filtered },
    .{ .name = "winstream_channels", .class = .worker_filtered },
    .{ .name = "answers_paste", .class = .worker_filtered },
    .{ .name = "kind", .class = .request },
    .{ .name = "read_only", .class = .request },
    .{ .name = "want_control", .class = .request },
    .{ .name = "panel_only", .class = .request },
    .{ .name = "identity_first", .class = .request },
    .{ .name = "view_only", .class = .request },
};

fn handoffClassOf(comptime name: []const u8) ?HandoffClass {
    for (handoff_policy) |p| {
        if (std.mem.eql(u8, p.name, name)) return p.class;
    }
    return null;
}

fn hasField(comptime T: type, comptime name: []const u8) bool {
    for (reflect.fields(T)) |f| {
        if (std.mem.eql(u8, f.name, name)) return true;
    }
    return false;
}

comptime {
    @setEvalBranchQuota(20_000);
    for (reflect.fields(PassedClient)) |f| {
        const class = handoffClassOf(f.name) orelse
            @compileError("PassedClient." ++ f.name ++ " is not classified in daemon_control.zig handoff_policy:" ++
                " a negotiated version is .capped (and gets a WorkerLimits field), else .worker_filtered or .request");
        if ((class == .capped) != hasField(WorkerLimits, f.name))
            @compileError("PassedClient." ++ f.name ++ ": .capped fields and WorkerLimits fields must match one to one");
        if (class == .capped and f.type != @FieldType(WorkerLimits, f.name))
            @compileError("PassedClient." ++ f.name ++ " and WorkerLimits." ++ f.name ++ " differ in type");
    }
    for (handoff_policy) |p| {
        if (!hasField(PassedClient, p.name))
            @compileError("handoff_policy classifies PassedClient." ++ p.name ++ ", which no longer exists");
    }
    for (reflect.fields(WorkerLimits)) |f| {
        if (handoffClassOf(f.name) != .capped)
            @compileError("WorkerLimits." ++ f.name ++ " caps no .capped PassedClient field");
    }
}

/// Decoded 'A' worker-handoff datagram. A struct rather than a
/// parameter list because every new attach-time client property has
/// to travel here: a field left out of this hop makes the worker see a
/// DEFAULT and the whole feature silently never engage, which is why
/// smoke-broker drives the real handoff.
pub const PassedClient = struct {
    proto: u32,
    /// The client's decodable video codecs (hello `video_codecs`). Byte 1
    /// keeps the historical `video` bool (= decodes H.264) for a worker
    /// that predates the list; the list itself rides the tail (12..).
    video_codecs: wlvcodec.CodecList = .{},
    kind: Client.Kind,
    native_state_max: u8,
    snapshot_version: u8,
    audio_channels: bool,
    winstream_channels: bool,
    read_only: bool = false,
    want_control: bool = false,
    panel_only: bool = false,
    panel_rpc: u8 = 0,
    identity_first: bool = false,
    /// Hello `paste_request`: the client answers paste_request units.
    answers_paste: bool = false,
    /// `AttachReq.view_only`. An older worker ignores the byte, which is
    /// why the GUI trusts only the worker's `control_state` echo.
    view_only: bool = false,

    const CODECS_END: usize = 12 + wlvcodec.CodecList.wire_size;
    const VIEW_ONLY_AT: usize = CODECS_END + 1;
    pub const WIRE_SIZE: usize = VIEW_ONLY_AT + 1;

    /// Append-only broker handoff encoding; old workers ignore tail bytes.
    pub fn encode(self: PassedClient) [WIRE_SIZE]u8 {
        var out: [WIRE_SIZE]u8 = @splat(0);
        out[0] = @truncate(self.proto);
        out[1] = @intFromBool(self.video_codecs.contains(.h264));
        out[2] = @intFromEnum(self.kind);
        out[3] = self.native_state_max;
        out[4] = self.snapshot_version;
        out[5] = @intFromBool(self.audio_channels);
        out[6] = @intFromBool(self.winstream_channels);
        out[7] = @intFromBool(self.read_only);
        out[8] = @intFromBool(self.want_control);
        out[9] = @intFromBool(self.panel_only);
        out[10] = self.panel_rpc;
        out[11] = @intFromBool(self.identity_first);
        out[12..CODECS_END].* = self.video_codecs.encode();
        out[CODECS_END] = @intFromBool(self.answers_paste);
        out[VIEW_ONLY_AT] = @intFromBool(self.view_only);
        return out;
    }

    /// This request with every negotiated version capped to `limits`.
    pub fn cappedTo(self: PassedClient, limits: WorkerLimits) PassedClient {
        var out = self;
        inline for (comptime reflect.fields(WorkerLimits)) |f| {
            @field(out, f.name) = @min(@field(self, f.name), @field(limits, f.name));
        }
        return out;
    }

    /// Decode every historical prefix and default only fields not present.
    /// Negotiated versions are clamped to this build: a newer broker that
    /// misjudged this worker is served at the newest version we have
    /// rather than dropped.
    pub fn decode(bytes: []const u8) PassedClient {
        return decodeRaw(bytes).cappedTo(.this_build);
    }

    fn decodeRaw(bytes: []const u8) PassedClient {
        const proto: u32 = if (bytes.len >= 1) bytes[0] else 1;
        return .{
            .proto = proto,
            // A pre-list broker sent only the bool: {h264} or nothing.
            .video_codecs = if (bytes.len > 12)
                wlvcodec.CodecList.decode(bytes[12..])
            else
                wlvcodec.CodecList.fromLegacy(bytes.len >= 2 and bytes[1] != 0),
            .kind = if (bytes.len >= 3) std.enums.fromInt(Client.Kind, bytes[2]) orelse .unknown else .unknown,
            .native_state_max = if (bytes.len >= 4)
                bytes[3]
            else if (proto >= wire.NATIVE_STATE_PROTO_VERSION)
                wire.NATIVE_STATE_VERSION
            else if (proto >= 5)
                wire.LEGACY_NATIVE_STATE_VERSION
            else
                0,
            .snapshot_version = if (bytes.len >= 5)
                bytes[4]
            else
                snapshot.negotiateVersion(proto, 0, false),
            .audio_channels = if (bytes.len >= 6) bytes[5] != 0 else proto >= 5,
            .winstream_channels = if (bytes.len >= 7) bytes[6] != 0 else proto >= wire.WINSTREAM_PROTO_VERSION,
            .read_only = bytes.len >= 8 and bytes[7] != 0,
            .want_control = bytes.len >= 9 and bytes[8] != 0,
            .panel_only = bytes.len >= 10 and bytes[9] != 0,
            .panel_rpc = if (bytes.len >= 11) bytes[10] else 0,
            .identity_first = bytes.len >= 12 and bytes[11] != 0,
            .answers_paste = bytes.len > CODECS_END and bytes[CODECS_END] != 0,
            .view_only = bytes.len > VIEW_ONLY_AT and bytes[VIEW_ONLY_AT] != 0,
        };
    }
};

test "a worker serves a handoff past its own versions at its newest instead of dropping it" {
    const t = std.testing;
    var future = (PassedClient{
        .proto = 1,
        .kind = .gui,
        .native_state_max = 1,
        .snapshot_version = 1,
        .audio_channels = true,
        .winstream_channels = true,
        .panel_rpc = 1,
    }).encode();
    future[0] = 255;
    future[3] = 255;
    future[4] = 255;
    future[10] = 255;
    const got = PassedClient.decode(&future);
    try t.expectEqual(WorkerLimits.this_build.proto, got.proto);
    try t.expectEqual(WorkerLimits.this_build.native_state_max, got.native_state_max);
    try t.expectEqual(WorkerLimits.this_build.snapshot_version, got.snapshot_version);
    try t.expectEqual(WorkerLimits.this_build.panel_rpc, got.panel_rpc);
    // Values at or below this build pass through untouched.
    const low = PassedClient.decode(&(PassedClient{
        .proto = 5,
        .kind = .cli,
        .native_state_max = 7,
        .snapshot_version = 9,
        .audio_channels = false,
        .winstream_channels = false,
        .panel_rpc = 1,
    }).encode());
    try t.expectEqual(@as(u32, 5), low.proto);
    try t.expectEqual(@as(u8, 7), low.native_state_max);
    try t.expectEqual(@as(u8, 9), low.snapshot_version);
    try t.expectEqual(@as(u8, 1), low.panel_rpc);
}

test "broker attach handoff preserves panel-only capability fields" {
    const t = std.testing;
    const original = PassedClient{
        .proto = wire.PROTO_VERSION,
        .video_codecs = wlvcodec.CodecList.fromNames(&.{ "av1", "h264" }),
        .kind = .gui,
        .native_state_max = wire.NATIVE_STATE_VERSION,
        .snapshot_version = snapshot.SNAPSHOT_VERSION,
        .audio_channels = true,
        .winstream_channels = true,
        .read_only = true,
        .want_control = true,
        .panel_only = true,
        .panel_rpc = wire.PANEL_RPC_VERSION,
        .identity_first = true,
        .answers_paste = true,
        .view_only = true,
    };
    const encoded = original.encode();
    const decoded = PassedClient.decode(&encoded);
    try t.expectEqual(original.proto, decoded.proto);
    try t.expectEqualSlices(wlvcodec.Codec, original.video_codecs.items(), decoded.video_codecs.items());
    try t.expectEqual(original.kind, decoded.kind);
    try t.expectEqual(original.native_state_max, decoded.native_state_max);
    try t.expectEqual(original.snapshot_version, decoded.snapshot_version);
    try t.expectEqual(original.audio_channels, decoded.audio_channels);
    try t.expectEqual(original.winstream_channels, decoded.winstream_channels);
    try t.expectEqual(original.read_only, decoded.read_only);
    try t.expectEqual(original.want_control, decoded.want_control);
    try t.expectEqual(original.panel_only, decoded.panel_only);
    try t.expectEqual(original.panel_rpc, decoded.panel_rpc);
    try t.expectEqual(original.identity_first, decoded.identity_first);
    try t.expectEqual(original.answers_paste, decoded.answers_paste);
    try t.expectEqual(original.view_only, decoded.view_only);
    // A handoff from before the paste byte never claims it.
    try t.expect(!PassedClient.decode(encoded[0 .. PassedClient.VIEW_ONLY_AT - 1]).answers_paste);
    // One from before the view-only byte keeps paste and is no watcher.
    const pre_view = PassedClient.decode(encoded[0..PassedClient.VIEW_ONLY_AT]);
    try t.expect(pre_view.answers_paste);
    try t.expect(!pre_view.view_only);

    const historical = PassedClient.decode(encoded[0..9]);
    try t.expect(!historical.panel_only);
    try t.expectEqual(@as(u8, 0), historical.panel_rpc);
    try t.expect(!historical.identity_first);
    const pre_negotiation = PassedClient.decode(&.{6});
    try t.expectEqual(@as(u8, 10), pre_negotiation.snapshot_version);

    // An OLD broker's 12-byte handoff carries only the video bool: the
    // worker must hear {h264} (x264), never AV1 or nothing.
    const old_bytes = encoded[0..12];
    try t.expectEqual(@as(u8, 1), old_bytes[1]);
    try t.expectEqualSlices(wlvcodec.Codec, &.{.h264}, PassedClient.decode(old_bytes).video_codecs.items());
    var no_video = encoded;
    no_video[1] = 0;
    try t.expectEqual(@as(u8, 0), PassedClient.decode(no_video[0..12]).video_codecs.len);
    // And an OLD worker reading a new handoff still finds byte 1 set for
    // an H.264-capable client, cleared for an AV1-only one.
    var av1_only = original;
    av1_only.video_codecs = wlvcodec.CodecList.fromNames(&.{"av1"});
    try t.expectEqual(@as(u8, 0), av1_only.encode()[1]);
}

/// Worker side: adopt a broker-passed client fd as a client of this
/// process, then attach it to our one session through the same tail a
/// direct `.attach` takes.
pub fn addPassedClient(self: *Daemon, fd: c_int, req: PassedClient) void {
    _ = c.fcntl(fd, c.F_SETFD, c.FD_CLOEXEC);
    const fl = c.fcntl(fd, c.F_GETFL, @as(c_int, 0));
    _ = c.fcntl(fd, c.F_SETFL, fl | c.O_NONBLOCK);
    const cl = self.allocator.create(Client) catch {
        _ = c.close(fd);
        return;
    };
    cl.* = .{
        .allocator = self.allocator,
        .fd = fd,
        .id = self.next_client_id,
        .proto = req.proto,
        .snapshot_version = req.snapshot_version,
        .native_state_max = req.native_state_max,
        .audio_channels = req.audio_channels,
        .winstream_channels = req.winstream_channels,
        .video_codecs = req.video_codecs,
        .panel_rpc_support = req.panel_rpc,
        .answers_paste = req.answers_paste,
    };
    self.next_client_id += 1;
    self.clients.append(self.allocator, cl) catch {
        cl.deinit();
        return;
    };
    if (self.sessions.items.len == 0) return;
    const s = self.sessions.items[0];
    cl.resetAttachmentStreamState();
    self.attachClientToSession(cl, s, .{
        .kind = req.kind,
        .read_only = req.read_only,
        .want_control = req.want_control,
        .view_only = req.view_only,
        .panel_only = req.panel_only,
        .panel_rpc = req.panel_rpc,
        .identity_first = req.identity_first,
    }, "broker handoff");
}

/// Worst-case 'M' JSON: every audio stream at the metadata string cap
/// with every byte \uXXXX-escaped (6x), plus generous room for the
/// title/cwd/path fields. Derived from the pulse constants so growing
/// either one grows this buffer instead of silently truncating the
/// datagram (a truncated push fails to parse FOREVER — the hash matches
/// so it is never resent).
pub const WORKER_META_BUF: usize =
    dmod.Daemon.MAX_AUDIO_STREAMS * (4 * pulse.META_STRING_MAX * 6 + 256) + 32768;

/// Broker side: read one control datagram from a worker. 'Y' = ready
/// (resolve the deferred spawn `.ok`), 'M' = metadata push; n<=0 means the
/// worker exited (before 'Y' = spawn failed → resolve spawn `.err`).
pub fn brokerOnWorkerControl(self: *Daemon, w: *Worker) void {
    var buf: [WORKER_META_BUF]u8 = undefined;
    var passed: c_int = -1;
    const n = controlRecv(w.control_fd, &buf, &passed);
    if (passed >= 0) _ = c.close(passed); // workers never pass fds up
    if (n <= 0) {
        if (!w.ready) replyPendingSpawn(self, w, false); // died before ready
        w.dead = true;
        return;
    }
    switch (buf[0]) {
        'Y' => {
            const ready_ok = if (n > 1) applyWorkerReady(self, w, buf[1..@intCast(n)]) else true;
            w.ready = ready_ok;
            replyPendingSpawn(self, w, ready_ok);
            if (!ready_ok) {
                _ = c.kill(w.pid, c.SIGKILL);
                w.dead = true;
            }
        },
        'E' => {
            // Spawn-failure reason; the control EOF that follows
            // triggers the actual `.err` reply.
            if (self.allocator.dupe(u8, buf[1..@intCast(n)])) |e| {
                if (w.spawn_err) |old| self.allocator.free(old);
                w.spawn_err = e;
            } else |_| {}
        },
        'M' => {
            var parsed = std.json.parseFromSlice(WorkerMeta, self.allocator, buf[1..@intCast(n)], .{
                .ignore_unknown_fields = true,
            }) catch return;
            defer parsed.deinit();
            const m = parsed.value;
            w.rows = m.rows;
            w.cols = m.cols;
            w.n_clients = m.clients;
            w.exited = m.exited;
            w.app = m.app;
            w.last_activity_ms = m.activity;
            if (m.child_pid != 0) w.child_pid = m.child_pid;
            w.display = m.display;
            w.xwayland = m.xwayland;
            w.gpu = m.gpu;
            w.output_width = m.output_width;
            w.output_height = m.output_height;
            w.ttl_secs = m.ttl_secs;
            w.viewers = m.viewers;
            w.audio = m.audio;
            w.setAudioInfos(m.audio_streams);
            // These can become empty again.
            w.replaceOwned(&w.title, m.title);
            w.replaceOwned(&w.cwd, m.cwd);
            w.replaceOwned(&w.program, m.program);
            w.replaceOwned(&w.command, m.command);
            w.replaceOwned(&w.user_title, m.user_title);
            // A dropped lease must clear the cached label, so this
            // one assigns even for "" (unlike setOwned's keep-old).
            if (self.allocator.dupe(u8, m.controller)) |ctrl| {
                if (w.controller) |old| self.allocator.free(old);
                w.controller = if (ctrl.len > 0) ctrl else blk: {
                    self.allocator.free(ctrl);
                    break :blk null;
                };
            } else |_| {}
            w.setOwned(&w.wl_display, m.wl);
            w.setOwned(&w.pulse_server, m.pa);
            w.setOwned(&w.runtime_dir, m.rt);
            w.setOwned(&w.x_display, m.x);
            w.setOwned(&w.xauthority, m.xa);
        },
        'T' => {
            const parsed = std.json.parseFromSlice(dmod.tombstones.End, self.allocator, buf[1..@intCast(n)], .{
                .ignore_unknown_fields = true,
            }) catch return;
            defer parsed.deinit();
            w.end = parsed.value;
        },
        'N' => self.brokerWorkerRename(w, buf[0..@intCast(n)]),
        'D' => daemon_adopt.brokerOnAdoptRecord(self, w, buf[1..@intCast(n)]),
        'P' => daemon_peers.workerSubject(self, w, buf[1..@intCast(n)]),
        'W' => daemon_peers.workerWork(self, w, buf[1..@intCast(n)]),
        'L' => daemon_hostlist.answer(self, w, buf[0..@intCast(n)]),
        'H' => w.landed(),
        else => {},
    }
}

/// Adopt a worker's 'Y' ready payload. Parsed DEFENSIVELY: the JSON
/// form is current, a bare decimal pid is what pre-JSON workers
/// sent, and anything else leaves the record untouched (a spawn
/// still succeeds — only the returned paths would be missing).
pub fn applyWorkerReady(self: *Daemon, w: *Worker, payload: []const u8) bool {
    if (payload.len > 0 and payload[0] == '{') {
        var parsed = std.json.parseFromSlice(WorkerReady, self.allocator, payload, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch return false;
        defer parsed.deinit();
        if (parsed.value.origin_id.len > 0 and
            (!dmod.validSessionOriginId(parsed.value.origin_id) or
                !std.mem.eql(u8, parsed.value.origin_id, &w.origin_id)))
        {
            w.setOwned(&w.spawn_err, "worker session origin identity mismatch");
            return false;
        }
        w.child_pid = parsed.value.pid;
        w.setOwned(&w.wl_display, parsed.value.wl);
        w.setOwned(&w.pulse_server, parsed.value.pa);
        w.setOwned(&w.runtime_dir, parsed.value.rt);
        w.setOwned(&w.x_display, parsed.value.x);
        w.setOwned(&w.xauthority, parsed.value.xa);
        w.xwayland = parsed.value.xwayland;
        w.gpu = parsed.value.gpu;
        w.output_width = parsed.value.output_width;
        w.output_height = parsed.value.output_height;
        w.adoptable = parsed.value.adopt;
        w.setOrigin(parsed.value.argv, parsed.value.started_ms);
        return true;
    }
    w.child_pid = std.fmt.parseInt(i32, payload, 10) catch 0;
    return true;
}

test "a ready worker says what it was started with; an older one's record leaves that unknown" {
    const t = std.testing;
    const broker = try testdaemon.bare(.broker);
    defer broker.deinit();
    const w = try testdaemon.hosted(broker, "n", -1);
    try t.expect(applyWorkerReady(broker, w,
        \\{"pid":7,"argv":["nvim","a b"],"started_ms":1790000000123,"later":{"a":1}}
    ));
    try t.expectEqual(@as(i64, 1790000000123), w.started_ms);
    try t.expectEqual(@as(usize, 2), w.argv.len);
    try t.expectEqualStrings("a b", w.argv[1]);
    try t.expect(applyWorkerReady(broker, w, "{\"pid\":8}"));
    try t.expectEqual(@as(i32, 8), w.child_pid);
    try t.expectEqual(@as(usize, 0), w.argv.len);
    try t.expectEqual(@as(i64, 0), w.started_ms);
}

/// Resolve a worker's deferred spawn reply. `ok` = session up (`.ok`),
/// else spawn failed (`.err`). Validates the waiting client is still a live
/// connection (the GUI could have vanished while the worker came up).
pub fn replyPendingSpawn(self: *Daemon, w: *Worker, ok: bool) void {
    const cl = w.pending_client orelse return;
    w.pending_client = null;
    for (self.clients.items) |c2| {
        if (c2 == cl and !c2.dead) {
            if (ok) {
                c2.queueJson(.ok, .{
                    .ok = true,
                    .name = w.name,
                    .origin_name = w.origin_name,
                    .origin_id = &w.origin_id,
                    .pid = w.child_pid,
                    .wl_display = if (w.wl_display) |p| p else "",
                    .pulse_server = if (w.pulse_server) |p| p else "",
                    .runtime_dir = if (w.runtime_dir) |p| p else "",
                    .xwayland = w.xwayland,
                    .x_display = if (w.x_display) |p| p else "",
                    .xauthority = if (w.xauthority) |p| p else "",
                    .gpu = w.gpu,
                    .output_width = w.output_width,
                    .output_height = w.output_height,
                });
            } else if (w.spawn_err) |reason| {
                var ebuf: [192]u8 = undefined;
                const msg = std.fmt.bufPrint(&ebuf, "spawn failed: {s}", .{reason}) catch "spawn failed";
                c2.queueErr(msg);
            } else {
                c2.queueErr("spawn failed (worker died during session setup)");
            }
            return;
        }
    }
}

/// Worker side: push current session metadata to the broker if it changed
/// since the last push. Structural changes go immediately; activity-only
/// advances, and retries of a push the full channel refused, are
/// rate-limited to ~5/s.
pub fn maybePushMeta(self: *Daemon) void {
    // An orphan has nobody to tell; adoption resets `wpush`.
    if (self.sessions.items.len == 0 or self.control_fd < 0) return;
    const s = self.sessions.items[0];
    var n_clients: u32 = 0;
    for (self.clients.items) |cl| {
        if (!cl.dead) n_clients += 1;
    }
    const title = s.listTitle();
    const viewers = self.viewerCount(s);
    const user_title = s.peerTitle();
    const th = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, title), user_title);
    const program = s.listProgram();
    const ph = std.hash.Wyhash.hash(0, program);
    const command = s.listCommand();
    const command_hash = std.hash.Wyhash.hash(0, command);
    var ctrl_buf: [32]u8 = undefined;
    const controller = self.controllerLabel(s, &ctrl_buf);
    const ch = std.hash.Wyhash.hash(0, controller);
    const audio = self.sessionAudioRunning(s, null);
    const audio_streams = self.sessionAudioInfos(s, self.allocator);
    defer self.allocator.free(audio_streams);
    var audio_hash: u64 = 0;
    for (audio_streams) |info| {
        audio_hash = std.hash.Wyhash.hash(audio_hash, info.application);
        audio_hash = std.hash.Wyhash.hash(audio_hash, info.binary);
        audio_hash = std.hash.Wyhash.hash(audio_hash, info.media);
        audio_hash = std.hash.Wyhash.hash(audio_hash, info.icon);
        audio_hash = std.hash.Wyhash.hash(audio_hash, std.mem.asBytes(&info.pid));
        audio_hash = std.hash.Wyhash.hash(audio_hash, std.mem.asBytes(&info.running));
    }
    const structural = !self.wpush.inited or
        n_clients != self.wpush.clients or
        viewers != self.wpush.viewers or
        s.exited != self.wpush.exited or
        s.screen.rows != self.wpush.rows or
        s.screen.cols != self.wpush.cols or
        th != self.wpush.title_hash or
        ph != self.wpush.program_hash or
        command_hash != self.wpush.command_hash or
        ch != self.wpush.controller_hash or
        audio != self.wpush.audio or
        audio_hash != self.wpush.audio_hash;
    const activity_moved = s.last_activity_ms != self.wpush.activity;
    const now = nowMs();
    if (!structural and !activity_moved) return;
    if ((!structural or self.wpush.refused) and now - self.wpush.last_push_ms < 200) return;

    var cwd: []const u8 = "";
    var scratch: [4096]u8 = undefined;
    if (cwdOfPid(s.childPid(), &scratch)) |cw| cwd = cw;
    const meta = WorkerMeta{
        .rows = s.screen.rows,
        .cols = s.screen.cols,
        .clients = n_clients,
        .exited = s.exited,
        .app = s.app,
        .activity = s.last_activity_ms,
        .child_pid = s.childPid(),
        // Bounded so one JSON datagram stays well under the broker's
        // recv buffer (an over-long datagram is truncated, and on Darwin
        // refused outright once it passes the socket buffer).
        .title = title[0..@min(title.len, 256)],
        .cwd = cwd[0..@min(cwd.len, 1024)],
        .program = program,
        .command = command,
        .user_title = user_title[0..@min(user_title.len, 256)],
        .display = s.display,
        .xwayland = s.xwayland != null,
        .gpu = s.gpu,
        .output_width = s.output_width,
        .output_height = s.output_height,
        .ttl_secs = @intCast(@divTrunc(s.ttl_ms, 1000)),
        .viewers = viewers,
        .controller = controller,
        .audio = audio,
        .audio_streams = audio_streams,
        .wl = if (s.wl_display_path) |p| p else "",
        .pa = if (s.pa_socket_path) |p| p else "",
        .rt = if (s.runtime_dir_path) |p| p else "",
        .x = if (s.xwayland) |*xwl| xwl.display_name else "",
        .xa = if (s.xwayland) |*xwl| xwl.auth_path else "",
    };
    var aw: std.Io.Writer.Allocating = .init(self.allocator);
    defer aw.deinit();
    aw.writer.writeByte('M') catch return;
    std.json.Stringify.value(meta, .{}, &aw.writer) catch return;
    if (!controlTrySend(self.control_fd, aw.written(), -1)) {
        self.wpush.refused = true;
        self.wpush.last_push_ms = now;
        return;
    }

    self.wpush = .{
        .inited = true,
        .clients = n_clients,
        .viewers = viewers,
        .exited = s.exited,
        .rows = s.screen.rows,
        .cols = s.screen.cols,
        .title_hash = th,
        .program_hash = ph,
        .command_hash = command_hash,
        .controller_hash = ch,
        .activity = s.last_activity_ms,
        .audio = audio,
        .audio_hash = audio_hash,
        .last_push_ms = now,
    };
}

/// recvmsg one control datagram: data into `buf`, the first SCM_RIGHTS fd
/// (or -1) into `fd_out`. Returns datagram length (0 = peer closed).
pub fn controlRecv(fd: c_int, buf: []u8, fd_out: *c_int) isize {
    fd_out.* = -1;
    var iov = c.struct_iovec{ .iov_base = buf.ptr, .iov_len = buf.len };
    var cbuf: [64]u8 align(@alignOf(c.struct_cmsghdr)) = std.mem.zeroes([64]u8);
    var mh = std.mem.zeroes(c.struct_msghdr);
    mh.msg_iov = @ptrCast(&iov);
    mh.msg_iovlen = 1;
    mh.msg_control = &cbuf;
    mh.msg_controllen = cbuf.len;
    // Closing a SEQPACKET socket with unread worker metadata can report
    // ECONNRESET *before* the broker's queued 'K'. Drain that datagram
    // before treating the reset as a handover. Never wait for a retry,
    // nor for a peer that is gone.
    var flags: c_int = if (platform.controlPeerGone(fd)) c.MSG_DONTWAIT else 0;
    var reset = false;
    const n = while (true) {
        const got = c.recvmsg(fd, &mh, flags);
        if (got >= 0) break got;
        switch (std.posix.errno(got)) {
            .INTR => continue,
            .CONNRESET => if (!reset) {
                reset = true;
                flags = c.MSG_DONTWAIT;
                continue;
            },
            else => {},
        }
        return got;
    };
    if (n <= 0) return n;
    const hdr_size: usize = @sizeOf(c.struct_cmsghdr);
    if (@as(usize, @intCast(mh.msg_controllen)) >= hdr_size) {
        const hdr: *const c.struct_cmsghdr = @ptrCast(@alignCast(&cbuf));
        if (hdr.cmsg_level == c.SOL_SOCKET and hdr.cmsg_type == c.SCM_RIGHTS and
            @as(usize, @intCast(hdr.cmsg_len)) >= hdr_size + @sizeOf(c_int))
        {
            var passed: c_int = undefined;
            @memcpy(std.mem.asBytes(&passed), cbuf[hdr_size..][0..@sizeOf(c_int)]);
            fd_out.* = passed;
        }
    }
    return n;
}

/// After the last order to a worker, before the channel is closed: receive
/// nothing more and drop what came. Closing over an unread datagram makes the
/// worker's next read fail BEFORE the order, and one from before `controlRecv`
/// read on takes that for a lost broker and keeps its session.
pub fn controlDrain(fd: c_int) void {
    _ = c.shutdown(fd, c.SHUT_RD);
    var byte: [1]u8 = undefined;
    while (c.recv(fd, &byte, byte.len, c.MSG_DONTWAIT) > 0) {}
}

/// Send one broker/worker control datagram (+ optional fd), waiting for
/// room. Returns false if the kernel refused it. Only for a worker that is
/// starting or ending, which has nothing else to do.
pub fn controlSend(fd: c_int, bytes: []const u8, pass_fd: c_int) bool {
    return sendDatagram(fd, bytes, pass_fd, 0);
}

/// `controlSend` that fails instead of waiting. A side stuck on a dead
/// mount must not stop the other: not the shell of a worker, and not the
/// broker every other session and new tab depends on (`Worker.tell`).
pub fn controlTrySend(fd: c_int, bytes: []const u8, pass_fd: c_int) bool {
    return sendDatagram(fd, bytes, pass_fd, c.MSG_DONTWAIT);
}

fn sendDatagram(fd: c_int, bytes: []const u8, pass_fd: c_int, extra_flags: c_int) bool {
    var iov = c.struct_iovec{ .iov_base = @constCast(bytes.ptr), .iov_len = bytes.len };
    var cbuf: [64]u8 align(@alignOf(c.struct_cmsghdr)) = std.mem.zeroes([64]u8);
    var mh = std.mem.zeroes(c.struct_msghdr);
    mh.msg_iov = @ptrCast(&iov);
    mh.msg_iovlen = 1;
    if (pass_fd >= 0) {
        mh.msg_control = &cbuf;
        mh.msg_controllen = @intCast(@import("../util/scmrights.zig").pack(&cbuf, &.{pass_fd}));
    }
    var flags: c_int = extra_flags;
    if (comptime @hasDecl(c, "MSG_NOSIGNAL")) flags |= c.MSG_NOSIGNAL;
    return c.sendmsg(fd, &mh, flags) == @as(isize, @intCast(bytes.len));
}

/// Construct a worker-mode daemon (no listen socket; clients arrive over
/// `control_fd`). `base_dir` is the runtime dir for the session's Wayland /
/// isolated-rt sockets (the broker's socket dir). The caller spawns the one
/// session and runs the loop.
pub fn initWorker(allocator: std.mem.Allocator, control_fd: c_int, base_dir: []const u8, broker_sock: []const u8) !*Daemon {
    _ = c.fcntl(control_fd, c.F_SETFD, c.FD_CLOEXEC);
    const self = try allocator.create(Daemon);
    self.* = .{
        .allocator = allocator,
        .listen_fd = -1,
        .sock_path = try allocator.dupe(u8, ""),
        .role = .worker,
        .control_fd = control_fd,
        .base_dir = if (base_dir.len > 0) try allocator.dupe(u8, base_dir) else null,
        .broker_sock = if (broker_sock.len > 0) try allocator.dupe(u8, broker_sock) else null,
    };
    return self;
}

/// Exit status of a worker whose poll loop failed; a spawn-phase failure
/// exits 0 because it was already reported through the 'E' datagram.
pub const WORKER_EXIT_RUN_FAILED: u8 = 4;

/// Worker process entry: own one session (from `req`), serve clients the
/// broker hands over `control_fd`, until killed or the broker goes away.
/// Returns the process exit status.
pub fn runWorker(
    allocator: std.mem.Allocator,
    control_fd: c_int,
    req: SpawnReq,
    origin_id: dmod.SessionOriginId,
    base_dir: []const u8,
    broker_sock: []const u8,
) u8 {
    runWorkerInner(allocator, control_fd, req, origin_id, base_dir, broker_sock) catch |err| return switch (err) {
        error.RunFailed => WORKER_EXIT_RUN_FAILED,
        else => 0,
    };
    return 0;
}

fn runWorkerInner(
    allocator: std.mem.Allocator,
    control_fd: c_int,
    req: SpawnReq,
    origin_id: dmod.SessionOriginId,
    base_dir: []const u8,
    broker_sock: []const u8,
) !void {
    wire.validateTerminalSize(req.rows, req.cols) catch |err| {
        var ebuf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&ebuf, "E{s}", .{@errorName(err)}) catch "E?";
        _ = controlSend(control_fd, msg, -1);
        return err;
    };
    const self = try initWorker(allocator, control_fd, base_dir, broker_sock);
    defer self.deinit();
    // If spawnSession fails, report WHY over the control channel ('E' +
    // error name) before dying — the broker folds it into the deferred
    // spawn `.err` so the client sees the reason, not a generic "spawn
    // failed". Then the caller `_exit`s → control EOF → `.err` sent.
    // On success, signal 'Y' (ready) so the broker sends the spawn
    // `.ok` only once the session truly exists.
    const s = self.spawnSessionWithOrigin(req, origin_id) catch |err| {
        var ebuf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&ebuf, "E{s}", .{@errorName(err)}) catch "E?";
        _ = controlSend(control_fd, msg, -1);
        return err;
    };
    try self.sessions.append(allocator, s);
    // Outlive the broker: listen for the next one (daemon_adopt.zig),
    // and keep the inherited lifetime fence, which is what bounds an
    // orphan under a test harness.
    self.lifetime_fd = lifetime.inherited() catch -1;
    daemon_adopt.workerListen(self, &s.origin_id);
    // 'Y' carries the session's child pid (a debugger-attachable
    // handle) AND the hub paths it just created — the broker owns
    // neither, and the spawn `.ok` must return them so an external
    // renderer never has to guess a wl-w<pid> path.
    var yaw: std.Io.Writer.Allocating = .init(allocator);
    defer yaw.deinit();
    if (yaw.writer.writeByte('Y')) |_| {
        if (std.json.Stringify.value(WorkerReady{
            .pid = s.childPid(),
            .wl = if (s.wl_display_path) |p| p else "",
            .pa = if (s.pa_socket_path) |p| p else "",
            .rt = if (s.runtime_dir_path) |p| p else "",
            .x = if (s.xwayland) |*xwl| xwl.display_name else "",
            .xa = if (s.xwayland) |*xwl| xwl.auth_path else "",
            .xwayland = s.xwayland != null,
            .gpu = s.gpu,
            .output_width = s.output_width,
            .output_height = s.output_height,
            .adopt = self.adopt_fd >= 0,
            .origin_id = &s.origin_id,
            .argv = s.argv,
            .started_ms = s.started_ms,
        }, .{}, &yaw.writer)) |_| {
            _ = controlSend(control_fd, yaw.written(), -1);
        } else |_| _ = controlSend(control_fd, "Y", -1);
    } else |_| _ = controlSend(control_fd, "Y", -1);
    self.run() catch return error.RunFailed;
}

/// Tick `d` until `done(d)` or `ms` pass; false on timeout.
fn testTickUntil(d: *Daemon, ms: i64, comptime done: fn (*Daemon) bool) !bool {
    const deadline = nowMs() + ms;
    while (!done(d)) {
        if (nowMs() > deadline) return false;
        try d.tick(20);
    }
    return true;
}

fn testSessionExited(d: *Daemon) bool {
    return d.sessions.items.len > 0 and d.sessions.items[0].exited;
}

fn testWorkerRetired(d: *Daemon) bool {
    return !d.running;
}

fn testMarkedPrompt(d: *Daemon) bool {
    return d.sessions.items.len > 0 and d.sessions.items[0].command.at_prompt;
}

/// Tick `d` and give its pushes to `record` until that says `program` and `command`.
fn testRunArrives(d: *Daemon, broker: *Daemon, record: *Worker, program: []const u8, command: []const u8) !void {
    const deadline = nowMs() + 10_000;
    while (nowMs() < deadline) {
        // Half a second goes by in every tick, so each looks again.
        d.sessions.items[0].fg.looked_ms -= 500;
        try d.tick(20);
        var pfd = c.struct_pollfd{ .fd = record.control_fd, .events = c.POLLIN, .revents = 0 };
        while (c.poll(&pfd, 1, 0) > 0) brokerOnWorkerControl(broker, record);
        const p = record.program orelse continue;
        if (std.mem.eql(u8, p, program) and std.mem.eql(u8, record.command orelse "", command)) return;
    }
    std.debug.print("the broker heard '{s}' and '{s}', wanted '{s}' and '{s}'\n", .{ record.program orelse "(nothing)", record.command orelse "", program, command });
    return error.RunNeverArrived;
}

/// A worker without a session; `pair[0]` is its broker's end of the channel.
fn testWorker(pair: *[2]c_int) !*Daemon {
    try std.testing.expectEqual(@as(c_int, 0), platform.controlSocketpair(pair, WORKER_META_BUF));
    return initWorker(std.testing.allocator, pair[1], "", "");
}

test "the program in front and the line typed for it reach the broker, and are gone once the shell waits again" {
    const t = std.testing;
    var pair: [2]c_int = undefined;
    const worker = try testWorker(&pair);
    defer worker.deinit();
    // A plain sh that marks its prompt, and lines that mark themselves.
    const s = try testdaemon.spawn(worker, .{ .name = "front", .argv = &.{ "/bin/sh", "-i" }, .env = &.{"PS1=\x1b]133;A\x07$ "}, .local = true, .rows = 24, .cols = 80 });
    const broker = try testdaemon.bare(.broker);
    defer broker.deinit();
    const record = try testdaemon.hosted(broker, "front", pair[0]);
    record.origin_id = s.origin_id;

    try testRunArrives(worker, broker, record, "", "");
    try t.expect(try testTickUntil(worker, 10_000, testMarkedPrompt));
    s.typeToChild("printf '\\033]133;C;cmdline_url=sleep%%2030\\007'; sleep 30\n");
    try testRunArrives(worker, broker, record, "sleep", "sleep 30");
    // An app session's terminal is its log, and an ended session has none.
    s.app = true;
    try t.expectEqualStrings("", s.listProgram());
    try t.expectEqualStrings("", s.listCommand());
    s.app = false;
    s.exited = true;
    try t.expectEqualStrings("", s.listProgram());
    try t.expectEqualStrings("", s.listCommand());
    s.exited = false;
    s.typeToChild("\x03");
    try testRunArrives(worker, broker, record, "", "");
    // One that says nothing of itself.
    s.typeToChild("printf '\\033]133;C\\007'; sleep 31\n");
    try testRunArrives(worker, broker, record, "sleep", "");
}

test "a worker rests long only while nothing it does by the clock is pending" {
    const t = std.testing;
    var pair: [2]c_int = undefined;
    const worker = try testWorker(&pair);
    defer _ = c.close(pair[0]);
    defer worker.deinit();
    const s = try testdaemon.spawn(worker, .{ .name = "quiet", .argv = &.{ "/bin/sh", "-c", "read x" }, .local = true, .rows = 24, .cols = 80 });
    // The broker has not heard of the session yet.
    try t.expectEqual(Daemon.TICK_MS, worker.restMs());
    try worker.tick(0);
    // Its terminal was looked at before what was printed last could show.
    try t.expectEqual(Daemon.TICK_MS, worker.restMs());
    s.fg.looked_ms = s.last_activity_ms + 1000;
    try t.expectEqual(Daemon.QUIET_TICK_MS, worker.restMs());

    // Output the throttled push still owes the broker.
    s.last_activity_ms += 1;
    try t.expectEqual(Daemon.TICK_MS, worker.restMs());
    s.last_activity_ms -= 1;
    // A session that expires, and one held for its spawner after its exit.
    s.ttl_ms = 1000;
    try t.expectEqual(Daemon.TICK_MS, worker.restMs());
    s.ttl_ms = 0;
    s.exited = true;
    try t.expectEqual(Daemon.TICK_MS, worker.restMs());
    s.exited = false;
    // A viewer that came or went since the last push.
    worker.wpush.clients = 1;
    try t.expectEqual(Daemon.TICK_MS, worker.restMs());
    worker.wpush.clients = 0;
    // An assistant in the session: its screen is read on a timer.
    worker.peers.session_peer = .{};
    try t.expectEqual(Daemon.TICK_MS, worker.restMs());
    worker.peers.session_peer = null;
    try t.expectEqual(Daemon.QUIET_TICK_MS, worker.restMs());

    // An orphan has no broker to owe anything.
    s.last_activity_ms += 1;
    const control = worker.control_fd;
    worker.control_fd = -1;
    try t.expectEqual(Daemon.QUIET_TICK_MS, worker.restMs());
    worker.control_fd = control;
    s.last_activity_ms -= 1;

    // A broker keeps its pace: links, tickets and scans all count on it.
    worker.role = .broker;
    try t.expectEqual(Daemon.TICK_MS, worker.restMs());
    worker.role = .worker;
}

test "a child that exits before the broker hands its spawner over still delivers screen, log and exit" {
    const t = std.testing;
    const a = t.allocator;
    var pair: [2]c_int = undefined;
    const worker = try testWorker(&pair);
    defer worker.deinit();
    const s = try testdaemon.spawn(worker, .{ .name = "quick", .argv = &.{ "/bin/sh", "-c", "echo QUICK-OUT; exit 3" }, .local = true, .rows = 24, .cols = 80 });
    const origin = s.origin_id;

    // The exact order scp_put lost: the child is gone and reaped before
    // the spawner's attach reaches the worker. The session is held.
    try t.expect(try testTickUntil(worker, 5_000, testSessionExited));
    try worker.tick(0);
    try worker.tick(0);
    try t.expectEqual(@as(usize, 1), worker.sessions.items.len);
    try t.expect(worker.running);

    // The broker routes the attach through the real 'A' handoff.
    const broker = try testdaemon.bare(.broker);
    defer broker.deinit();
    const record = try testdaemon.hosted(broker, "quick", pair[0]);
    record.origin_id = origin;
    record.ready = true;
    var conn: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&conn));
    platform.roomyStream(conn[0]); // nobody reads until the worker retired
    defer _ = c.close(conn[1]);
    const spawner = try testdaemon.client(broker, 1);
    spawner.fd = conn[0];
    var attach_buf: [160]u8 = undefined;
    const attach = try std.fmt.bufPrint(&attach_buf, "{{\"name\":\"quick\",\"origin_id\":\"{s}\",\"kind\":\"mcp\"}}", .{&origin});
    broker.handleAttach(spawner, attach);
    try t.expect(spawner.dead); // handed off, nothing queued on the broker side
    try t.expectEqual(@as(usize, 0), spawner.wbuf.items.len);
    _ = c.close(conn[0]);
    spawner.fd = -1;

    // The worker answers it with the final screen, the log and the exit,
    // then retires.
    try t.expect(try testTickUntil(worker, 5_000, testWorkerRetired));
    try t.expectEqual(@as(usize, 0), worker.sessions.items.len);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(a);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = c.recv(conn[1], &chunk, chunk.len, c.MSG_DONTWAIT);
        if (n <= 0) break;
        try got.appendSlice(a, chunk[0..@intCast(n)]);
    }
    var pos: usize = 0;
    var saw_snapshot = false;
    var saw_log = false;
    var status: ?i32 = null;
    while (try wire.peelFrame(got.items[pos..])) |p| {
        pos += p.consumed;
        switch (p.frame.ftype) {
            .snapshot => saw_snapshot = status == null,
            .log_data => saw_log = std.mem.indexOf(u8, p.frame.payload, "QUICK-OUT") != null,
            .exit => status = std.mem.readInt(i32, p.frame.payload[0..4], .little),
            else => {},
        }
    }
    try t.expect(saw_snapshot);
    try t.expect(saw_log);
    try t.expectEqual(@as(?i32, 3), status);
}

test "an exited session nobody attaches to is held only for the hold, and a viewed one not at all" {
    const t = std.testing;
    var pair: [2]c_int = undefined;
    const worker = try testWorker(&pair);
    defer _ = c.close(pair[0]);
    defer worker.deinit();
    _ = try testdaemon.spawn(worker, .{ .name = "gone", .argv = &.{"/bin/true"}, .local = true, .rows = 24, .cols = 80 });
    worker.exit_hold_ms = 100;
    try t.expect(try testTickUntil(worker, 5_000, testSessionExited));
    const exited_at = nowMs();
    try t.expect(try testTickUntil(worker, 5_000, testWorkerRetired));
    try t.expect(nowMs() - exited_at >= 60);

    // A session a viewer already saw exits as before: nobody is owed it,
    // so its worker retires long before the (default) hold would end.
    var pair2: [2]c_int = undefined;
    const viewed = try testWorker(&pair2);
    defer _ = c.close(pair2[0]);
    defer viewed.deinit();
    const s2 = try testdaemon.spawn(viewed, .{ .name = "seen", .argv = &.{"/bin/true"}, .local = true, .rows = 24, .cols = 80 });
    s2.viewed = true;
    try t.expect(try testTickUntil(viewed, @divTrunc(viewed.exit_hold_ms, 2), testWorkerRetired));
    try t.expectEqual(@as(usize, 0), viewed.sessions.items.len);
}

test "explicit shutdown survives a broker close with unread worker metadata" {
    const t = std.testing;
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.controlSocketpair(&pair, 4096));
    defer _ = c.close(pair[1]);
    {
        defer _ = c.close(pair[0]);
        try t.expect(controlSend(pair[1], "M{}", -1));
        try t.expect(controlSend(pair[0], "K", -1));
    }
    var buf: [16]u8 = undefined;
    var passed: c_int = -1;
    try t.expectEqual(@as(isize, 1), controlRecv(pair[1], &buf, &passed));
    try t.expectEqual(@as(u8, 'K'), buf[0]);
    try t.expect(controlRecv(pair[1], &buf, &passed) <= 0);
}

test "a broker that stops reading never blocks its worker, and hears everything once it reads again" {
    const t = std.testing;
    const a = t.allocator;
    var pair: [2]c_int = undefined;
    const worker = try testWorker(&pair);
    defer _ = c.close(pair[0]);
    defer worker.deinit();
    const s = try testdaemon.spawn(worker, .{ .name = "stalled", .argv = &.{"/bin/cat"}, .local = true, .rows = 24, .cols = 80 });
    // Bounds a blocking send, so a regression fails instead of hanging.
    const guard = c.struct_timeval{ .tv_sec = 1, .tv_usec = 0 };
    try t.expectEqual(@as(c_int, 0), c.setsockopt(pair[1], c.SOL_SOCKET, c.SO_SNDTIMEO, &guard, @sizeOf(c.struct_timeval)));

    maybePushMeta(worker);
    while (controlTrySend(pair[1], "Zfiller", -1)) {}
    try s.screen.resize(100, 30);
    const before = nowMs();
    maybePushMeta(worker);
    worker.reportEnd(.{ .reason = .closed });
    try t.expect(nowMs() - before < 500);

    var buf: [WORKER_META_BUF]u8 = undefined;
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(a);
    var cols: u16 = 0;
    for (0..2) |round| {
        var pfd = c.struct_pollfd{ .fd = pair[0], .events = c.POLLIN, .revents = 0 };
        while (c.poll(&pfd, 1, 0) > 0) {
            var passed: c_int = -1;
            const n = controlRecv(pair[0], &buf, &passed);
            try t.expect(n > 0);
            if (buf[0] == 'Z') continue;
            try seen.append(a, buf[0]);
            if (buf[0] != 'M') continue;
            const meta = try std.json.parseFromSlice(WorkerMeta, a, buf[1..@intCast(n)], .{ .ignore_unknown_fields = true });
            defer meta.deinit();
            cols = meta.value.cols;
        }
        if (round == 1) break;
        worker.wpush.last_push_ms -= 1000;
        maybePushMeta(worker);
        worker.flushUnsentEnd();
    }
    // The first push, then the one the full channel refused, then the end.
    try t.expectEqualStrings("MMT", seen.items);
    try t.expectEqual(@as(u16, 100), cols);
}

test "a client handed over survives other sockets closing before its worker reads" {
    const t = std.testing;
    var pair: [2]c_int = undefined;
    const worker = try testWorker(&pair);
    defer worker.deinit();
    const broker = try testdaemon.bare(.broker);
    defer broker.deinit();
    const record = try testdaemon.hosted(broker, "s", pair[0]);
    record.ready = true;
    var conn: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&conn));
    defer _ = c.close(conn[1]);
    const cl = try testdaemon.client(broker, 1);
    cl.fd = conn[0];
    broker.handleAttach(cl, "{\"name\":\"s\"}");
    try t.expect(cl.dead);
    _ = c.close(conn[0]);
    cl.fd = -1;

    // Nobody but the queued datagram (and the broker's copy) holds the
    // client now. Darwin collects sockets in transit on any such close.
    var other: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&other));
    for (other) |fd| _ = c.close(fd);
    _ = c.usleep(20_000);

    workerOnControl(worker);
    try t.expectEqual(@as(usize, 1), worker.clients.items.len);
    const taken = worker.clients.items[0].fd;
    var byte: u8 = 0;
    try t.expectEqual(@as(isize, -1), c.recv(taken, &byte, 1, c.MSG_DONTWAIT));
    try t.expectEqual(@as(isize, 1), c.send(conn[1], "x", 1, 0));
    try t.expectEqual(@as(isize, 1), c.recv(taken, &byte, 1, 0));

    // Once the worker says so the broker lets go: it must not be what
    // keeps the client from seeing the worker hang up.
    if (comptime platform.sockets_die_in_transit) {
        try t.expectEqual(@as(usize, 1), record.in_transit.items.len);
        brokerOnWorkerControl(broker, record);
    }
    try t.expectEqual(@as(usize, 0), record.in_transit.items.len);

    // A worker too old to say so costs a delay, not the hang-up.
    record.holdInTransit(conn[1], -1);
    record.settleInTransit(nowMs());
    try t.expectEqual(@as(usize, if (platform.sockets_die_in_transit) 1 else 0), record.in_transit.items.len);
    record.settleInTransit(nowMs() + 60_000);
    try t.expectEqual(@as(usize, 0), record.in_transit.items.len);
}

test "control datagrams carry their bytes and at most one passed fd" {
    const t = std.testing;
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.controlSocketpair(&pair, 4096));
    defer _ = c.close(pair[0]);
    defer _ = c.close(pair[1]);
    // A client fd to hand over: one end of a stream pair.
    var client: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&client));
    defer _ = c.close(client[0]);
    defer _ = c.close(client[1]);

    const handoff = "A" ++ [_]u8{ 6, 1, 1 };
    try t.expect(controlSend(pair[0], handoff, client[0]));
    var buf: [64]u8 = undefined;
    var passed: c_int = -1;
    const n = controlRecv(pair[1], &buf, &passed);
    try t.expectEqual(@as(isize, handoff.len), n);
    try t.expectEqualStrings(handoff, buf[0..@intCast(n)]);
    // The passed descriptor is a live duplicate of the client socket.
    try t.expect(passed >= 0);
    defer _ = c.close(passed);
    try t.expectEqual(@as(isize, 2), c.send(client[1], "ok", 2, 0));
    var got: [2]u8 = undefined;
    try t.expectEqual(@as(isize, 2), c.recv(passed, &got, 2, 0));
    try t.expectEqualStrings("ok", &got);

    // A plain control byte passes no fd, and the receiver says so.
    try t.expect(controlSend(pair[0], "K", -1));
    passed = 0;
    try t.expectEqual(@as(isize, 1), controlRecv(pair[1], &buf, &passed));
    try t.expectEqual(@as(c_int, -1), passed);
    try t.expectEqual(@as(u8, 'K'), buf[0]);

    // A closed peer reads as "channel gone": non-positive, never a
    // datagram (Linux EOFs, Darwin reports ECONNRESET).
    _ = c.close(pair[0]);
    try t.expect(controlRecv(pair[1], &buf, &passed) <= 0);
}
