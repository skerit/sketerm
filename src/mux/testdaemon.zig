//! What the daemon's tests share: a daemon on a socket with one client
//! connected (`TestDaemon`), or one without sockets (`bare`) whose clients
//! keep what they are sent (`client`, `answer`).

const std = @import("std");
const c = @import("../c.zig").c;
const dmod = @import("daemon.zig");
const muxclient = @import("client.zig");
const snapshot = @import("snapshot.zig");
const pathz = @import("../util/pathz.zig");
const wire = @import("wire.zig");

const t = std.testing;
const Client = dmod.Client;
const Daemon = dmod.Daemon;
const Session = dmod.Session;
const Worker = dmod.Worker;

/// A daemon that listens nowhere, the shape of a broker's worker. `deinit`
/// frees it with every client, session and channel it still lists.
pub fn bare(role: Daemon.Role) !*Daemon {
    const d = try t.allocator.create(Daemon);
    d.* = .{ .allocator = t.allocator, .listen_fd = -1, .sock_path = &.{}, .role = role };
    return d;
}

/// A client of a bare daemon, which owns it. Set `fd` for a real peer.
pub fn client(d: *Daemon, id: u32) !*Client {
    const cl = try d.allocator.create(Client);
    cl.* = .{ .allocator = d.allocator, .fd = -1, .id = id, .proto = wire.PROTO_VERSION, .snapshot_version = snapshot.SNAPSHOT_VERSION };
    try d.clients.append(d.allocator, cl);
    return cl;
}

/// Starts a session in a bare daemon, which owns it.
pub fn spawn(d: *Daemon, req: dmod.SpawnReq) !*Session {
    const s = try d.spawnSession(req);
    try d.sessions.append(d.allocator, s);
    return s;
}

/// What a broker knows of a worker that hosts `name`; the broker owns it and
/// closes `control_fd`. A test sets what else it needs.
pub fn hosted(broker: *Daemon, name: []const u8, control_fd: c_int) !*Worker {
    const w = try t.allocator.create(Worker);
    w.* = .{
        .allocator = t.allocator,
        .name = try t.allocator.dupe(u8, name),
        .origin_name = try t.allocator.dupe(u8, name),
        .origin_id = "10000000000000000000000000000001".*,
        .pid = 1, // nobody a test may signal
        .control_fd = control_fd,
    };
    try broker.workers.append(t.allocator, w);
    return w;
}

/// The payload of the one frame queued for `cl`, which has to be of this
/// type. The queue is empty after it; the payload lives until the next frame.
pub fn answer(cl: *Client, ftype: wire.FrameType) ![]const u8 {
    const p = (try wire.peelFrame(cl.wbuf.items)) orelse return error.NothingQueued;
    try t.expectEqual(ftype, p.frame.ftype);
    try t.expectEqual(cl.wbuf.items.len, p.consumed);
    cl.wbuf.clearRetainingCapacity();
    return p.frame.payload;
}

/// The same for an answer that has `words` in it.
pub fn expectAnswer(cl: *Client, ftype: wire.FrameType, words: []const u8) !void {
    try expectWords(words, try answer(cl, ftype));
}

pub fn expectWords(words: []const u8, text: []const u8) !void {
    if (std.mem.indexOf(u8, text, words) != null) return;
    std.debug.print("no \"{s}\" in: {s}\n", .{ words, text });
    return error.TestUnexpectedResult;
}

pub const TestDaemon = struct {
    /// The socket's folder, removed whole at the end.
    dir: pathz.TempDir,
    sock: [:0]u8,
    d: *Daemon,
    conn: muxclient.Conn,

    pub fn init() !TestDaemon {
        const dir = pathz.TempDir.make("daemon") orelse return error.SkipZigTest;
        errdefer dir.remove();
        const sock = try std.fmt.allocPrintSentinel(t.allocator, "{s}/mux.sock", .{dir.path()}, 0);
        errdefer t.allocator.free(sock);
        const d = try Daemon.init(t.allocator, sock);
        errdefer d.deinit();
        return .{ .dir = dir, .sock = sock, .d = d, .conn = try muxclient.Conn.connect(t.allocator, sock) };
    }

    pub fn deinit(self: *TestDaemon) void {
        self.conn.deinit();
        self.d.deinit();
        t.allocator.free(self.sock);
        self.dir.remove();
    }

    /// The next frame the client gets while the daemon runs.
    pub fn next(self: *TestDaemon) !muxclient.Conn.OwnedFrame {
        for (0..4000) |_| {
            try self.d.tick(0);
            if (!self.conn.fillAvailable()) return error.Disconnected;
            if (try self.conn.takeFrame()) |f| return f;
            _ = c.usleep(1000);
        }
        return error.Timeout;
    }

    /// The next frame, read as the JSON answer it has to be.
    pub fn reply(self: *TestDaemon, comptime T: type, ftype: wire.FrameType) !std.json.Parsed(T) {
        const f = try self.next();
        defer f.deinit(t.allocator);
        try t.expectEqual(ftype, f.ftype);
        return std.json.parseFromSlice(T, t.allocator, f.payload, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    }

    /// The next frame, which opens a channel of this kind; its id.
    pub fn opened(self: *TestDaemon, kind: wire.ChannelKind) !u32 {
        const f = try self.next();
        defer f.deinit(t.allocator);
        try t.expectEqual(wire.FrameType.chan_open, f.ftype);
        const open = wire.decodeChanOpen(f.payload).?;
        try t.expectEqual(kind, open.kind);
        return open.id;
    }

    /// Runs the daemon until no channel is left and every child is reaped.
    pub fn settle(self: *TestDaemon) !void {
        for (0..4000) |_| {
            try self.d.tick(0);
            if (self.d.channels.items.len == 0 and self.d.lsp_reaps.items.len == 0) return;
            _ = c.usleep(1000);
        }
        return error.ChannelsLeft;
    }
};
