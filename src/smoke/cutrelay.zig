//! A relay between a mux client and its daemon that cuts the connection at one exact request:
//! after the daemon carried it out but before its answer is passed on, or before the daemon has
//! it. Or it lets the connection fall silent there and delivers the request much later. Killing
//! or stopping a daemon hits these cases by luck only.
//!
//! It runs as a process of its own, forked before the rig starts any thread, and is told what
//! to do through shared memory.

const std = @import("std");
const c = @import("../c.zig").c;
const lifetime = @import("../util/lifetime.zig");
const platform = @import("../util/platform.zig");
const sockpath = @import("../mux/sockpath.zig");
const wire = @import("../mux/wire.zig");
const nowMs = @import("../util/clock.zig").nowMs;

/// `refuse` cuts nothing: the daemon gets a verb it does not know, and says so.
pub const Cut = enum(u8) { none, lose_answer, lose_request, hold, refuse };

const Control = struct {
    cut: std.atomic.Value(u8) = .init(0),
    /// Nobody can connect after the next cut, until this is cleared.
    closed: std.atomic.Value(bool) = .init(false),
    /// The relay listens, which tells that a cleared `closed` was seen.
    listening: std.atomic.Value(bool) = .init(false),
    cuts: std.atomic.Value(u32) = .init(0),
    /// Cuts still to come, one per request.
    left: std.atomic.Value(u32) = .init(0),
    /// Deliver what `hold` kept back.
    release: std.atomic.Value(bool) = .init(false),
    /// The next connections lead to a daemon that does not know `fs_create_mode`.
    old: std.atomic.Value(bool) = .init(false),
    op: [32]u8 = undefined,
    op_len: usize = 0,
};

/// Memory that a forked child and its parent both see.
pub fn shared(comptime T: type) ?*T {
    const p = c.mmap(null, @sizeOf(T), c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED | c.MAP_ANONYMOUS, -1, 0);
    if (p == c.MAP_FAILED) return null;
    return @ptrCast(@alignCast(p));
}

pub const Relay = struct {
    control: *Control,
    pid: c.pid_t,

    /// @param front where clients connect; @param back the daemon's socket.
    pub fn start(front: []const u8, back: []const u8) !Relay {
        const control = shared(Control) orelse return error.NoMemory;
        control.* = .{};
        const pid = c.fork();
        if (pid < 0) return error.Fork;
        if (pid == 0) {
            lifetime.dropWriteEnd();
            platform.dieWithParent();
            platform.ignoreSigpipe();
            serve(control, front, back) catch c._exit(1);
            c._exit(0);
        }
        const until = nowMs() + 10_000;
        while (!control.listening.load(.acquire)) {
            if (nowMs() > until) return error.NotListening;
            _ = c.usleep(1_000);
        }
        return .{ .control = control, .pid = pid };
    }

    pub fn stop(self: Relay) void {
        _ = c.kill(self.pid, c.SIGKILL);
        var status: c_int = 0;
        _ = c.waitpid(self.pid, &status, 0);
    }

    /// Cut at the next request for `op` ("write" is an fs_write frame, anything else an fs_op's name).
    pub fn arm(self: Relay, cut: Cut, op: []const u8, closed: bool) void {
        self.armTimes(cut, op, closed, 1);
    }

    pub fn armTimes(self: Relay, cut: Cut, op: []const u8, closed: bool, times: u32) void {
        @memcpy(self.control.op[0..op.len], op);
        self.control.op_len = op.len;
        self.control.closed.store(closed, .release);
        self.control.left.store(times, .release);
        self.control.cut.store(@intFromEnum(cut), .release);
    }

    pub fn cuts(self: Relay) u32 {
        return self.control.cuts.load(.acquire);
    }

    pub fn release(self: Relay) void {
        self.control.release.store(true, .release);
    }

    pub fn setOld(self: Relay, old: bool) void {
        self.control.old.store(old, .release);
    }

    pub fn open(self: Relay) void {
        self.control.closed.store(false, .release);
    }
};

fn listenAt(path: []const u8) !c_int {
    const fd = platform.socketCloexec(c.AF_UNIX, c.SOCK_STREAM, 0);
    if (fd < 0) return error.Socket;
    var addr: c.struct_sockaddr_un = undefined;
    try sockpath.fillSockaddrUn(&addr, path);
    _ = c.unlink(@ptrCast(&addr.sun_path));
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) != 0 or c.listen(fd, 8) != 0) return error.Bind;
    return fd;
}

fn dial(path: []const u8) c_int {
    const fd = platform.socketCloexec(c.AF_UNIX, c.SOCK_STREAM, 0);
    var addr: c.struct_sockaddr_un = undefined;
    sockpath.fillSockaddrUn(&addr, path) catch return -1;
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) == 0) return fd;
    _ = c.close(fd);
    return -1;
}

fn sendAll(fd: c_int, bytes: []const u8) bool {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = c.write(fd, bytes.ptr + off, bytes.len - off);
        if (n <= 0) return false;
        off += @intCast(n);
    }
    return true;
}

fn asks(control: *Control, frame: wire.Frame) bool {
    const op = control.op[0..control.op_len];
    if (std.mem.eql(u8, op, "write")) return frame.ftype == .fs_write;
    if (frame.ftype != .fs_op) return false;
    var buf: [64]u8 = undefined;
    const want = std.fmt.bufPrint(&buf, "\"op\":\"{s}\"", .{op}) catch return false;
    return std.mem.indexOf(u8, frame.payload, want) != null;
}

/// Whether a frame uses what only a daemon with `fs_create_mode` understands.
fn needsMode(frame: wire.Frame) bool {
    if (frame.ftype == .fs_write) return frame.payload[12] & ~@as(u8, 15) != 0;
    if (frame.ftype != .fs_op) return false;
    return std.mem.indexOf(u8, frame.payload, "\"create_mode\":null") == null or std.mem.indexOf(u8, frame.payload, "\"held\":true") != null;
}

fn serve(control: *Control, front: []const u8, back: []const u8) !void {
    const a = std.heap.page_allocator;
    var listener: c_int = -1;
    var client: c_int = -1;
    var daemon: c_int = -1;
    var asked: std.ArrayList(u8) = .empty;
    var old = false;
    var welcomed = false;
    // A connection that fell silent, and the request it still owes its daemon.
    var held: struct { client: c_int = -1, daemon: c_int = -1, frame: []const u8 = "" } = .{};
    var buf: [256 * 1024]u8 = undefined;
    while (true) {
        if (listener < 0 and !control.closed.load(.acquire)) {
            listener = try listenAt(front);
            control.listening.store(true, .release);
        }
        var fds = [_]c.struct_pollfd{
            .{ .fd = if (client < 0) listener else -1, .events = c.POLLIN, .revents = 0 },
            .{ .fd = client, .events = c.POLLIN, .revents = 0 },
            .{ .fd = daemon, .events = c.POLLIN, .revents = 0 },
            .{ .fd = held.daemon, .events = c.POLLIN, .revents = 0 },
            .{ .fd = if (held.frame.len == 0) held.client else -1, .events = c.POLLIN, .revents = 0 },
        };
        // The short timeout is for `closed` and `release`, which wake nobody.
        const ready = c.poll(&fds, fds.len, 5);
        if (held.frame.len > 0 and control.release.load(.acquire)) {
            if (!sendAll(held.daemon, held.frame)) return error.Held;
            held.frame = "";
        }
        if (ready <= 0) continue;
        for ([_]c_int{ held.daemon, held.client }, [_]c_int{ held.client, held.daemon }, fds[3..5]) |from, to, fd| {
            if (fd.revents == 0) continue;
            const n = c.read(from, &buf, buf.len);
            if (n > 0 and sendAll(to, buf[0..@intCast(n)])) continue;
            _ = c.close(held.client);
            _ = c.close(held.daemon);
            held = .{};
            break;
        }
        var over = false;
        if (fds[0].revents != 0) {
            client = c.accept(listener, null, null);
            daemon = dial(back);
            asked.clearRetainingCapacity();
            old = control.old.load(.acquire);
            welcomed = false;
            over = daemon < 0;
        }
        if (fds[2].revents != 0) {
            const n = c.read(daemon, &buf, buf.len);
            if (n > 0 and old and !welcomed) {
                const flag = std.mem.indexOf(u8, buf[0..@intCast(n)], "\"fs_create_mode\"") orelse return error.NoFlagToHide;
                buf[flag + 1] = 'x';
            }
            welcomed = true;
            over = n <= 0 or !sendAll(client, buf[0..@intCast(n)]);
        }
        if (!over and fds[1].revents != 0) {
            const n = c.read(client, &buf, buf.len);
            if (n <= 0) over = true else try asked.appendSlice(a, buf[0..@intCast(n)]);
            var taken: usize = 0;
            while (!over) {
                const peeled = (wire.peelFrame(asked.items[taken..]) catch return error.Framing) orelse break;
                const cut: Cut = @enumFromInt(control.cut.load(.acquire));
                const here = cut != .none and asks(control, peeled.frame);
                if (old and needsMode(peeled.frame)) return error.TooNewForThisDaemon;
                if (here and cut == .refuse) {
                    const frame = asked.items[taken..][0..peeled.consumed];
                    frame[std.mem.indexOf(u8, frame, "\"op\":\"").? + 6] = 'x';
                }
                if (!here or cut == .lose_answer or cut == .refuse) over = !sendAll(daemon, asked.items[taken..][0..peeled.consumed]);
                taken += peeled.consumed;
                if (!here) continue;
                if (cut == .hold) {
                    held = .{ .client = client, .daemon = daemon, .frame = try a.dupe(u8, asked.items[taken - peeled.consumed ..]) };
                    control.cut.store(@intFromEnum(Cut.none), .release);
                    client = -1;
                    daemon = -1;
                    taken = asked.items.len;
                    _ = control.cuts.fetchAdd(1, .acq_rel);
                    break;
                }
                if (cut == .lose_answer) {
                    // Its answer is the proof that the daemon is done with it.
                    var pfd = c.struct_pollfd{ .fd = daemon, .events = c.POLLIN, .revents = 0 };
                    if (c.poll(&pfd, 1, 10_000) <= 0) return error.NoAnswer;
                }
                if (control.left.fetchSub(1, .acq_rel) == 1) control.cut.store(@intFromEnum(Cut.none), .release);
                if (cut == .refuse) {
                    _ = control.cuts.fetchAdd(1, .acq_rel);
                    continue;
                }
                if (control.closed.load(.acquire)) {
                    control.listening.store(false, .release);
                    _ = c.close(listener);
                    listener = -1;
                }
                _ = control.cuts.fetchAdd(1, .acq_rel);
                over = true;
            }
            asked.replaceRange(a, 0, taken, &.{}) catch unreachable;
        }
        if (over) {
            _ = c.close(client);
            if (daemon >= 0) _ = c.close(daemon);
            client = -1;
            daemon = -1;
        }
    }
}
