//! A scripted Wayland app on a session's display socket, and its viewer.
//!
//! `App` asks for things with `req` (or `put`s several and sends them in
//! one write with `flush`) and waits for an answer with `event`. `Channel`
//! is the other end: the pipe units a mux client gets of that app,
//! whatever frames they came in. Both end the rig when nothing comes.

const std = @import("std");
const c = @import("../c.zig").c;
const platform = @import("../util/platform.zig");
const sockpath = @import("../mux/sockpath.zig");
const client_mod = @import("../mux/client.zig");
const wire = @import("../mux/wire.zig");
const wlwire = @import("../wlhost/wire.zig");
const wlpipe = @import("../wlhost/pipe.zig");
const Compositor = @import("../wlhost/compositor.zig").Compositor;
const muxrig = @import("muxrig.zig");
const unixsock = @import("unixsock.zig");

fn fail(comptime msg: []const u8) noreturn {
    std.debug.print("smoke scripted app: FAIL: " ++ msg ++ "\n", .{});
    std.process.exit(1);
}

pub const App = struct {
    allocator: std.mem.Allocator,
    fd: c_int,
    out: std.ArrayList(u8) = .empty,
    in: std.ArrayList(u8) = .empty,
    /// How much of `in` was handed out.
    taken: usize = 0,
    /// Came with the last bytes read, -1 without one; `takeFd` hands it over.
    fd_in: c_int = -1,

    pub const Event = struct {
        object: u32,
        opcode: u16,
        /// Gone at the next read.
        body: []const u8,
    };

    /// `display` is the socket as the daemon lists it (`muxrig.sessionWlDisplay`).
    pub fn connect(allocator: std.mem.Allocator, display: []const u8) App {
        const fd = platform.socketCloexec(c.AF_UNIX, c.SOCK_STREAM, 0);
        if (fd < 0) fail("socket");
        var addr: c.struct_sockaddr_un = undefined;
        sockpath.fillSockaddrUn(&addr, display) catch fail("display path too long");
        if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) != 0) fail("connect (session display socket missing?)");
        muxrig.limitSilence(fd);
        return .{ .allocator = allocator, .fd = fd };
    }

    pub fn deinit(self: *App) void {
        self.vanish();
        if (self.fd_in >= 0) _ = c.close(self.fd_in);
        self.out.deinit(self.allocator);
        self.in.deinit(self.allocator);
    }

    /// Close the socket without a word, as an app that crashed.
    pub fn vanish(self: *App) void {
        if (self.fd >= 0) _ = c.close(self.fd);
        self.fd = -1;
    }

    /// Queue a request. Its arguments: numbers and object ids, or a string.
    pub fn put(self: *App, object: u32, opcode: u16, args: anytype) void {
        var buf: [256]u8 = undefined;
        self.out.appendSlice(self.allocator, message(&buf, object, opcode, args)) catch fail("oom");
    }

    /// Send what was queued.
    pub fn flush(self: *App) void {
        var sent: usize = 0;
        while (sent < self.out.items.len) {
            const n = c.write(self.fd, self.out.items.ptr + sent, self.out.items.len - sent);
            if (n <= 0) fail("write (the daemon dropped its app)");
            sent += @intCast(n);
        }
        self.out.clearRetainingCapacity();
    }

    pub fn req(self: *App, object: u32, opcode: u16, args: anytype) void {
        self.put(object, opcode, args);
        self.flush();
    }

    /// `req` with a file descriptor attached to its bytes.
    pub fn reqFd(self: *App, object: u32, opcode: u16, args: anytype, fd: c_int) void {
        var buf: [256]u8 = undefined;
        unixsock.sendWithFd(self.fd, message(&buf, object, opcode, args), fd) catch fail("sendmsg");
    }

    /// wl_registry.bind(`name`) as object `id`, on the registry 2.
    pub fn bind(self: *App, name: u32, interface: []const u8, version: u32, id: u32) void {
        self.req(2, 0, .{ name, interface, version, id });
    }

    /// The next event of any object. `what` is what the caller waits for.
    pub fn next(self: *App, comptime what: []const u8) Event {
        while (true) {
            const rest = self.in.items[self.taken..];
            if (wlwire.parseHeader(rest) catch fail("bad event header, awaiting " ++ what)) |h| if (rest.len >= h.size) {
                self.taken += h.size;
                return .{ .object = h.object, .opcode = h.opcode, .body = rest[wlwire.header_size..h.size] };
            };
            std.mem.copyForwards(u8, self.in.items, rest);
            self.in.shrinkRetainingCapacity(rest.len);
            self.taken = 0;
            var chunk: [4096]u8 = undefined;
            const n = unixsock.recvWithFd(self.fd, &chunk, &self.fd_in);
            if (n <= 0) fail("the app never got " ++ what);
            self.in.appendSlice(self.allocator, chunk[0..@intCast(n)]) catch fail("oom");
        }
    }

    /// The next event of `object`, past those of all others.
    pub fn from(self: *App, object: u32, comptime what: []const u8) Event {
        while (true) {
            const e = self.next(what);
            if (e.object == object) return e;
        }
    }

    /// The body of the next event `opcode` of `object`.
    pub fn event(self: *App, object: u32, opcode: u16, comptime what: []const u8) []const u8 {
        while (true) {
            const e = self.from(object, what);
            if (e.opcode == opcode) return e.body;
        }
    }

    /// The file descriptor that came with the event just read; the caller closes it.
    pub fn takeFd(self: *App, comptime what: []const u8) c_int {
        const fd = self.fd_in;
        if (fd < 0) fail(what ++ " came without its file descriptor");
        self.fd_in = -1;
        return fd;
    }
};

/// A request or event, written into `buf`.
pub fn message(buf: []u8, object: u32, opcode: u16, args: anytype) []const u8 {
    var b = wlwire.Builder.init(buf, object, opcode);
    inline for (args) |arg| switch (@typeInfo(@TypeOf(arg))) {
        .int, .comptime_int => b.putUint(@intCast(arg)),
        else => b.putString(arg),
    };
    return b.finish() catch unreachable;
}

/// Pipe units, whatever pieces they came in.
pub const Units = struct {
    allocator: std.mem.Allocator,
    raw: std.ArrayList(u8) = .empty,
    taken: usize = 0,

    pub fn deinit(self: *Units) void {
        self.raw.deinit(self.allocator);
    }

    pub fn add(self: *Units, bytes: []const u8) void {
        const rest = self.raw.items[self.taken..];
        std.mem.copyForwards(u8, self.raw.items, rest);
        self.raw.shrinkRetainingCapacity(rest.len);
        self.taken = 0;
        self.raw.appendSlice(self.allocator, bytes) catch fail("oom");
    }

    /// The next whole unit; its payload is gone at the next `add`.
    pub fn next(self: *Units) ?wlpipe.Unit {
        const p = (wlpipe.peelUnit(self.raw.items[self.taken..]) catch fail("bad pipe unit")) orelse return null;
        self.taken += p.consumed;
        return p.unit;
    }
};

/// The channel of one app on an attached connection.
pub const Channel = struct {
    conn: *client_mod.Conn,
    /// 0 until the daemon opened it: the first one that opens is ours.
    id: u32 = 0,
    units: Units,
    frame: ?client_mod.Conn.OwnedFrame = null,

    pub fn init(conn: *client_mod.Conn) Channel {
        return .{ .conn = conn, .units = .{ .allocator = conn.allocator } };
    }

    pub fn deinit(self: *Channel) void {
        if (self.frame) |f| f.deinit(self.conn.allocator);
        self.units.deinit();
    }

    /// The next bytes of the channel, gone at the next call.
    pub fn bytes(self: *Channel, comptime what: []const u8) []const u8 {
        while (true) {
            if (self.frame) |f| f.deinit(self.conn.allocator);
            self.frame = null;
            const f = self.conn.recvFrame() catch fail("the viewer never got " ++ what);
            self.frame = f;
            switch (f.ftype) {
                .chan_open => {
                    const open = wire.decodeChanOpen(f.payload) orelse fail("bad chan_open");
                    if (open.kind != .wayland_native) fail("the app's channel is no wayland_native one");
                    if (self.id == 0) self.id = open.id;
                },
                .chan_data => if (self.id != 0 and wire.decodeChanId(f.payload) == self.id) return f.payload[4..],
                .exit => fail("the session ended before the viewer got " ++ what),
                else => {},
            }
        }
    }

    /// The next unit; its payload is gone at the next call.
    pub fn next(self: *Channel, comptime what: []const u8) wlpipe.Unit {
        while (true) {
            if (self.units.next()) |unit| return unit;
            self.units.add(self.bytes(what));
        }
    }

    /// Wait until the daemon passed on request `opcode` of the app's `object`.
    pub fn request(self: *Channel, object: u32, opcode: u16, comptime what: []const u8) void {
        while (true) {
            const h = requestOf(self.next(what)) orelse continue;
            if (h.object == object and h.opcode == opcode) return;
        }
    }

    /// Wait for clipboard bytes of the app, which must be `want`.
    pub fn clip(self: *Channel, want: []const u8, comptime what: []const u8) void {
        while (true) {
            const unit = self.next(what);
            if (unit.tag == .clip_data and std.mem.eql(u8, unit.payload, want)) return;
        }
    }

    /// Send one unit to the daemon.
    pub fn send(self: *Channel, tag: wlpipe.Tag, payload: []const u8) void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.conn.allocator);
        wlpipe.appendUnit(&out, self.conn.allocator, tag, payload) catch fail("oom");
        self.sendUnits(out.items);
    }

    pub fn sendUnits(self: *Channel, units: []const u8) void {
        const frame = std.mem.concat(self.conn.allocator, u8, &.{ std.mem.asBytes(&std.mem.nativeToLittle(u32, self.id)), units }) catch fail("oom");
        defer self.conn.allocator.free(frame);
        self.conn.sendFrame(.chan_data, frame) catch fail("the viewer cannot send to its channel");
    }

    /// Give `replica`, a passive copy of the daemon's compositor, the next
    /// bytes. What it would answer the app is dropped: the daemon does that.
    pub fn feed(self: *Channel, replica: *Compositor, comptime what: []const u8) void {
        replica.feed(self.bytes(what)) catch fail("the replica cannot read what it is fed, awaiting " ++ what);
        replica.clearOut();
        if (replica.dead) fail("the replica saw a protocol error, awaiting " ++ what);
    }
};

/// The app's request a unit passes on, null for any other unit.
pub fn requestOf(unit: wlpipe.Unit) ?wlwire.Header {
    if (unit.tag != .wl_msg) return null;
    return (wlwire.parseHeader(unit.payload) catch null) orelse fail("a passed-on request has no header");
}
