//! The half of `sketerm mount` that talks to the kernel. It alone reads requests and never waits
//! for the other computer: what needs the connection is queued for the worker (`fsmount.zig`).
//! While the connection is away it answers in the worker's place, as `outage.zig` decides, so an
//! interrupt, an unmount and the free space work at every moment.

const std = @import("std");
const c = @import("../c.zig").c;
const fdio = @import("../util/fdio.zig");
const platform = @import("../util/platform.zig");
const SpinLock = @import("../util/spinlock.zig").SpinLock;
const outage = @import("outage.zig");

const nowMs = @import("../util/clock.zig").nowMs;

pub const MAX_WRITE: u32 = 128 * 1024;

pub const cache_state_xattr = "user.sketerm.cache-state";
pub const cache_pin_xattr = "user.sketerm.pin";
pub const cache_evict_xattr = "user.sketerm.evict";
/// "connected", or how long the helper has been connecting again. Readable on any path, at once.
pub const connection_xattr = "user.sketerm.connection";
const cache_xattrs = cache_state_xattr ++ "\x00" ++ cache_pin_xattr ++ "\x00" ++ cache_evict_xattr ++ "\x00";

const HEADER = @sizeOf(c.struct_fuse_in_header);
/// How often a program that got a harmless signal is looked at for one that ends it: the kernel tells once.
const SIGNAL_MS = 200;

/// One request of the kernel, on its way through the worker.
pub const Request = struct {
    next: ?*Request = null,
    prev: ?*Request = null,
    /// As the kernel wrote it, header first.
    bytes: []align(8) u8,
    /// Null: housekeeping, which nobody waits for.
    class: ?outage.Class,
    arrived_ms: i64,
    // Under the desk's lock:
    answered: bool = false,
    taken: bool = false,
    look_at_ms: ?i64 = null,
    /// When the first outage it saw began. A link that comes and goes does not start its patience anew.
    since_ms: ?i64 = null,
    // The worker's own, kept over a lost connection:
    asked: u8 = 0,
    phase: enum { fresh, sent, made } = .fresh,
    before: ?outage.Ident = null,
    /// A create or mkdir went to a daemon that takes no permissions with it.
    wide: bool = false,
    /// The connection on which the other side said that it was made (`Mount.gen`).
    made_gen: u32 = 0,

    pub fn head(self: *const Request) *const c.struct_fuse_in_header {
        return @ptrCast(self.bytes.ptr);
    }

    pub fn body(self: *const Request) []align(8) u8 {
        return @alignCast(self.bytes[HEADER..]);
    }
};

pub const Desk = struct {
    const Space = struct { nodeid: u64 = 0, out: c.struct_fuse_statfs_out = undefined };

    allocator: std.mem.Allocator,
    fd: c_int,
    limits: outage.Limits,
    to_front: platform.Wakeup,
    to_worker: platform.Wakeup,
    ending: std.atomic.Value(bool) = .init(false),
    worker_ended: std.atomic.Value(bool) = .init(false),
    /// Open files per node, folded. A collision makes a question wait as long as a program at work.
    open_files: [1024]std.atomic.Value(u32) = @splat(.init(0)),
    /// Files and folders that programs have open, here or in a copy of the mount.
    handles: std.atomic.Value(u32) = .init(0),
    /// The front's own: the mount left the file tree, and only the programs in it, or a copy elsewhere, hold it.
    unmounted: bool = false,
    /// The front's own: when a program last asked for something, or the unmount was seen, whichever is later.
    asked_ms: i64 = 0,

    lock: SpinLock = .init,
    // Under the lock:
    first: ?*Request = null,
    last: ?*Request = null,
    link: outage.Link = .{},
    gave_up: bool = false,
    dial_asked: bool = false,
    conn_fd: c_int = -1,
    root: ?c.struct_fuse_attr_out = null,
    spaces: [8]Space = @splat(.{}),
    next_space: usize = 0,

    pub fn init(allocator: std.mem.Allocator, fd: c_int, limits: outage.Limits) !Desk {
        const to_front = try platform.Wakeup.init();
        errdefer to_front.close();
        return .{
            .allocator = allocator,
            .fd = fd,
            .limits = limits,
            .to_front = to_front,
            .to_worker = try platform.Wakeup.init(),
        };
    }

    pub fn deinit(self: *Desk) void {
        while (self.first) |req| {
            self.unlink(req);
            self.destroy(req);
        }
        self.to_front.close();
        self.to_worker.close();
    }

    fn destroy(self: *Desk, req: *Request) void {
        self.allocator.free(req.bytes);
        self.allocator.destroy(req);
    }

    fn unlink(self: *Desk, req: *Request) void {
        if (req.prev) |p| p.next = req.next else self.first = req.next;
        if (req.next) |n| n.prev = req.prev else self.last = req.prev;
    }

    // ── for the worker ──────────────────────────────────────────

    /// The oldest request, which stays the worker's until `finish`.
    pub fn take(self: *Desk) ?*Request {
        self.lock.lock();
        defer self.lock.unlock();
        const req = self.first orelse return null;
        req.taken = true;
        return req;
    }

    pub fn finish(self: *Desk, req: *Request) void {
        self.lock.lock();
        self.unlink(req);
        self.lock.unlock();
        self.destroy(req);
    }

    /// The right to answer. False: the program has its answer already, and what was made for it must be undone.
    pub fn claim(self: *Desk, req: *Request) bool {
        self.lock.lock();
        defer self.lock.unlock();
        if (req.answered) return false;
        req.answered = true;
        return true;
    }

    /// `claim` for the answer that hands a program an open file or folder, which its RELEASE gives back.
    pub fn claimHandle(self: *Desk, req: *Request) bool {
        if (!self.claim(req)) return false;
        _ = self.handles.fetchAdd(1, .monotonic);
        return true;
    }

    pub fn isAnswered(self: *Desk, req: *Request) bool {
        self.lock.lock();
        defer self.lock.unlock();
        return req.answered;
    }

    pub fn isEnding(self: *const Desk) bool {
        return self.ending.load(.acquire);
    }

    pub fn setLink(self: *Desk, link: outage.Link) void {
        self.lock.lock();
        self.link = link;
        var it = if (link.up) null else self.first;
        while (it) |req| : (it = req.next) {
            if (req.since_ms == null) req.since_ms = link.since_ms;
        }
        self.lock.unlock();
        self.to_front.signal();
    }

    pub fn giveUp(self: *Desk) void {
        self.lock.lock();
        self.gave_up = true;
        self.lock.unlock();
        self.to_front.signal();
    }

    /// The connection the worker may be waiting on, for `end` to break off; -1 before it is closed.
    pub fn setConn(self: *Desk, fd: c_int) void {
        self.lock.lock();
        defer self.lock.unlock();
        self.conn_fd = fd;
    }

    /// An attempt to connect starts: only what is asked from now on ends the pause after it.
    pub fn clearAsked(self: *Desk) void {
        self.lock.lock();
        defer self.lock.unlock();
        self.dial_asked = false;
    }

    /// Somebody asked since `clearAsked`, or a program still waits.
    pub fn dialAsked(self: *Desk) bool {
        self.lock.lock();
        defer self.lock.unlock();
        return self.dial_asked or self.anyWaits();
    }

    /// Under the lock.
    fn anyWaits(self: *Desk) bool {
        var it = self.first;
        while (it) |req| : (it = req.next) if (!req.answered and req.class != null) return true;
        return false;
    }

    pub fn rememberRoot(self: *Desk, out: c.struct_fuse_attr_out) void {
        self.lock.lock();
        defer self.lock.unlock();
        self.root = out;
    }

    pub fn rememberSpace(self: *Desk, nodeid: u64, out: c.struct_fuse_statfs_out) void {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.spaceOf(nodeid)) |s| {
            s.out = out;
            return;
        }
        self.spaces[self.next_space] = .{ .nodeid = nodeid, .out = out };
        self.next_space = (self.next_space + 1) % self.spaces.len;
    }

    /// The node number is free for another path.
    pub fn forgetSpace(self: *Desk, nodeid: u64) void {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.spaceOf(nodeid)) |s| s.nodeid = 0;
    }

    fn spaceOf(self: *Desk, nodeid: u64) ?*Space {
        for (&self.spaces) |*s| if (s.nodeid == nodeid) return s;
        return null;
    }

    pub fn opened(self: *Desk, nodeid: u64) void {
        _ = self.open_files[nodeid % self.open_files.len].fetchAdd(1, .monotonic);
    }

    pub fn closed(self: *Desk, nodeid: u64) void {
        _ = self.open_files[nodeid % self.open_files.len].fetchSub(1, .monotonic);
    }

    // ── the front ───────────────────────────────────────────────

    /// Serve the kernel until the mount is gone and nobody works in it, or `stopped` is set.
    /// @throws error.GaveUp when the other computer stayed away for `limits.give_up_ms`.
    pub fn run(self: *Desk, watch: ?MountWatch, stopped: *const std.atomic.Value(bool)) !void {
        // A request can be withdrawn between the poll and the read.
        _ = c.fcntl(self.fd, c.F_SETFL, c.fcntl(self.fd, c.F_GETFL, @as(c_int, 0)) | c.O_NONBLOCK);
        const buf = try self.allocator.alignedAlloc(u8, std.mem.Alignment.of(u64), MAX_WRITE + 64 * 1024);
        defer self.allocator.free(buf);
        while (!stopped.load(.acquire)) {
            var timeout = self.answerDue();
            if (self.gaveUp()) return error.GaveUp;
            if (self.unmounted) {
                const left = self.lingers(nowMs()) orelse return;
                if (timeout < 0 or timeout > left) timeout = left;
            }
            var fds = [_]c.struct_pollfd{
                .{ .fd = self.fd, .events = c.POLLIN, .revents = 0 },
                .{ .fd = self.to_front.read_fd, .events = c.POLLIN, .revents = 0 },
                .{ .fd = if (watch) |w| w.fd else -1, .events = c.POLLPRI, .revents = 0 },
            };
            const ready = c.poll(&fds, fds.len, timeout);
            if (ready < 0) {
                if (std.posix.errno(ready) == .INTR) continue;
                return error.PollFailed;
            }
            if (fds[1].revents != 0) drain(self.to_front);
            if (fds[2].revents != 0) self.noticed(watch.?.listed(self.allocator), nowMs());
            if (fds[0].revents == 0) continue;
            const n = c.read(self.fd, buf.ptr, buf.len);
            if (n < 0) switch (std.posix.errno(n)) {
                // NOENT: withdrawn while it was being read.
                .INTR, .AGAIN, .NOENT => continue,
                else => return, // NODEV: unmounted
            };
            if (n == 0) return;
            self.accept(buf[0..@intCast(n)]);
        }
    }

    /// The list of mounts changed. The wait begins with the unmount: the mount may have been quiet for hours before.
    fn noticed(self: *Desk, listed: bool, now: i64) void {
        if (!listed and !self.unmounted) self.asked_ms = now;
        self.unmounted = !listed;
    }

    /// The kernel ends an unmounted file system when the last copy of the mount is gone, and a container keeps
    /// its copy for as long as it runs. So only programs that work in it count.
    /// @return the ms after which to ask again, null when nobody does.
    fn lingers(self: *Desk, now: i64) ?c_int {
        const quiet = now - self.asked_ms;
        if (quiet < self.limits.linger_ms) return @intCast(self.limits.linger_ms - quiet);
        if (self.handles.load(.monotonic) == 0) {
            self.lock.lock();
            defer self.lock.unlock();
            if (!self.anyWaits()) return null;
        }
        return @intCast(self.limits.linger_ms);
    }

    /// Break off what the worker is doing.
    /// @return whether it ended within `wait_ms`; an attempt to connect cannot be broken off.
    pub fn end(self: *Desk, wait_ms: i64) bool {
        self.ending.store(true, .release);
        self.lock.lock();
        if (self.conn_fd >= 0) _ = c.shutdown(self.conn_fd, c.SHUT_RDWR);
        self.lock.unlock();
        self.to_worker.signal();
        const until = nowMs() + wait_ms;
        while (!self.worker_ended.load(.acquire)) {
            const left = until - nowMs();
            if (left <= 0) return false;
            var pfd = c.struct_pollfd{ .fd = self.to_front.read_fd, .events = c.POLLIN, .revents = 0 };
            if (c.poll(&pfd, 1, @intCast(left)) > 0) drain(self.to_front);
        }
        return true;
    }

    fn gaveUp(self: *Desk) bool {
        self.lock.lock();
        defer self.lock.unlock();
        return self.gave_up;
    }

    fn accept(self: *Desk, raw: []align(8) const u8) void {
        if (raw.len < HEADER) return;
        const hdr: *const c.struct_fuse_in_header = @ptrCast(raw.ptr);
        const rest: []align(8) const u8 = @alignCast(raw[HEADER..]);
        const class: ?outage.Class = switch (hdr.opcode) {
            c.FUSE_INTERRUPT => {
                const in: *const c.struct_fuse_interrupt_in = @ptrCast(rest.ptr);
                return self.interrupted(in.unique);
            },
            c.FUSE_INIT => return self.welcome(hdr.unique, @ptrCast(rest.ptr)),
            c.FUSE_DESTROY => return replyBytes(self.fd, hdr.unique, ""),
            c.FUSE_LISTXATTR => {
                if (rest.len < @sizeOf(c.struct_fuse_getxattr_in)) return replyErr(self.fd, hdr.unique, c.EINVAL);
                const in: *const c.struct_fuse_getxattr_in = @ptrCast(rest.ptr);
                return replyXattr(self.fd, hdr.unique, in.size, cache_xattrs);
            },
            c.FUSE_REMOVEXATTR => return replyErr(self.fd, hdr.unique, c.EOPNOTSUPP),
            c.FUSE_GETXATTR => blk: {
                if (rest.len < @sizeOf(c.struct_fuse_getxattr_in) + 1) return replyErr(self.fd, hdr.unique, c.EINVAL);
                const in: *const c.struct_fuse_getxattr_in = @ptrCast(rest.ptr);
                const name = std.mem.sliceTo(rest[@sizeOf(c.struct_fuse_getxattr_in)..], 0);
                if (std.mem.eql(u8, name, connection_xattr)) {
                    var buf: [64]u8 = undefined;
                    return replyXattr(self.fd, hdr.unique, in.size, self.connection(&buf));
                }
                for ([_][]const u8{ cache_state_xattr, cache_pin_xattr, cache_evict_xattr }) |ours| {
                    if (std.mem.eql(u8, name, ours)) break :blk .question;
                }
                // The kernel asks for security.capability before every write: that must not cost a round trip, or wait.
                return replyErr(self.fd, hdr.unique, c.ENODATA);
            },
            c.FUSE_RELEASE, c.FUSE_RELEASEDIR => blk: {
                _ = self.handles.fetchSub(1, .monotonic);
                break :blk null;
            },
            c.FUSE_FORGET, c.FUSE_BATCH_FORGET => null,
            c.FUSE_STATFS => .landmark,
            c.FUSE_GETATTR => if (hdr.nodeid == 1)
                .landmark
            else if (self.open_files[hdr.nodeid % self.open_files.len].load(.monotonic) > 0)
                .work
            else
                .question,
            c.FUSE_LOOKUP, c.FUSE_ACCESS, c.FUSE_OPENDIR, c.FUSE_READDIR, c.FUSE_READLINK, c.FUSE_OPEN => .question,
            c.FUSE_READ,
            c.FUSE_WRITE,
            c.FUSE_FLUSH,
            c.FUSE_FSYNC,
            c.FUSE_SETATTR,
            c.FUSE_CREATE,
            c.FUSE_MKDIR,
            c.FUSE_UNLINK,
            c.FUSE_RMDIR,
            c.FUSE_RENAME,
            c.FUSE_RENAME2,
            c.FUSE_SYMLINK,
            c.FUSE_SETXATTR,
            => .work,
            else => return replyErr(self.fd, hdr.unique, c.ENOSYS),
        };
        self.enqueue(raw, class) catch if (class != null) replyErr(self.fd, hdr.unique, c.ENOMEM);
    }

    fn enqueue(self: *Desk, raw: []align(8) const u8, class: ?outage.Class) !void {
        const bytes = try self.allocator.alignedAlloc(u8, .@"8", raw.len);
        errdefer self.allocator.free(bytes);
        @memcpy(bytes, raw);
        const req = try self.allocator.create(Request);
        req.* = .{ .bytes = bytes, .class = class, .arrived_ms = nowMs() };
        // What a desktop asks about every mount it sees is no work in this one.
        if (class != null and class.? != .landmark) self.asked_ms = req.arrived_ms;
        self.lock.lock();
        if (!self.link.up) {
            req.since_ms = self.link.since_ms;
            if (class != null and class.? != .landmark) self.dial_asked = true;
        }
        req.prev = self.last;
        if (self.last) |l| l.next = req else self.first = req;
        self.last = req;
        self.lock.unlock();
        self.to_worker.signal();
    }

    fn connection(self: *Desk, buf: []u8) []const u8 {
        self.lock.lock();
        const link = self.link;
        self.lock.unlock();
        if (link.up) return "connected";
        return std.fmt.bufPrint(buf, "connecting again for {d} s", .{@divTrunc(nowMs() - link.since_ms, 1000)}) catch "connecting again";
    }

    fn welcome(self: *Desk, unique: u64, in: *const c.struct_fuse_init_in) void {
        var out = std.mem.zeroes(c.struct_fuse_init_out);
        out.major = c.FUSE_KERNEL_VERSION;
        out.minor = @min(in.minor, 36);
        out.max_readahead = in.max_readahead;
        // Notifications shorten normal kernel cache lifetimes, but do
        // not claim explicit-only invalidation: watches are scoped to
        // open directory handles.
        out.flags = in.flags & @as(u32, @intCast(c.FUSE_BIG_WRITES));
        out.max_background = 16;
        out.congestion_threshold = 12;
        out.max_write = MAX_WRITE;
        out.time_gran = 1;
        replyStruct(self.fd, unique, out);
    }

    /// A signal reached the program that waits for `unique`; `answerDue` looks which.
    fn interrupted(self: *Desk, unique: u64) void {
        self.lock.lock();
        defer self.lock.unlock();
        const req = self.waiting(unique) orelse return;
        req.look_at_ms = 0;
    }

    fn waiting(self: *Desk, unique: u64) ?*Request {
        var it = self.first;
        while (it) |req| : (it = req.next) if (!req.answered and req.head().unique == unique) return req;
        return null;
    }

    /// Answer in the worker's place whoever has waited long enough.
    /// @return the ms until somebody else has, -1 for nobody.
    fn answerDue(self: *Desk) c_int {
        while (true) {
            const now = nowMs();
            var next: i64 = std.math.maxInt(i64);
            const due = self.takeDue(now, &next) orelse
                return if (next == std.math.maxInt(i64)) -1 else @intCast(std.math.clamp(next - now, 0, 60_000));
            switch (due.what) {
                .look => |tid| if (endsOnSignal(tid)) self.refuse(due.unique, c.EINTR),
                .root => |out| replyStruct(self.fd, due.unique, out),
                .space => |out| replyStruct(self.fd, due.unique, out),
                .err => |errno| replyErr(self.fd, due.unique, errno),
            }
        }
    }

    const Due = struct {
        unique: u64,
        what: union(enum) { look: u32, root: c.struct_fuse_attr_out, space: c.struct_fuse_statfs_out, err: i32 },
    };

    fn takeDue(self: *Desk, now: i64, next: *i64) ?Due {
        var gone: ?*Request = null;
        defer if (gone) |req| self.destroy(req);
        self.lock.lock();
        defer self.lock.unlock();
        var it = self.first;
        while (it) |req| : (it = req.next) {
            if (req.answered) continue;
            const class = req.class orelse continue;
            const hdr = req.head();
            if (req.look_at_ms) |at| {
                if (at <= now) {
                    req.look_at_ms = now + SIGNAL_MS;
                    return .{ .unique = hdr.unique, .what = .{ .look = hdr.pid } };
                }
                next.* = @min(next.*, at);
            }
            const memory: ?Due = switch (hdr.opcode) {
                c.FUSE_GETATTR => if (class != .landmark) null else if (self.root) |out| .{ .unique = hdr.unique, .what = .{ .root = out } } else null,
                c.FUSE_STATFS => if (self.spaceOf(hdr.nodeid)) |s| .{ .unique = hdr.unique, .what = .{ .space = s.out } } else null,
                else => null,
            };
            const link: outage.Link = .{ .up = self.link.up, .since_ms = req.since_ms orelse self.link.since_ms };
            var own = outage.answerAt(self.limits, class, memory != null, link, req.arrived_ms) orelse continue;
            if (self.unmounted and !self.link.up) own.at_ms = now;
            if (own.at_ms > now) {
                next.* = @min(next.*, own.at_ms);
                continue;
            }
            self.close(req, &gone);
            const errno: i32 = if (self.unmounted) c.ENOTCONN else c.ETIMEDOUT;
            return if (own.how == .remembered) memory.? else .{ .unique = hdr.unique, .what = .{ .err = errno } };
        }
        return null;
    }

    /// Mark `req` answered, and take it off the queue unless the worker is at it.
    fn close(self: *Desk, req: *Request, gone: *?*Request) void {
        req.answered = true;
        if (req.taken) return;
        self.unlink(req);
        gone.* = req;
    }

    fn refuse(self: *Desk, unique: u64, errno: i32) void {
        var gone: ?*Request = null;
        self.lock.lock();
        const req = self.waiting(unique);
        if (req) |r| self.close(r, &gone);
        self.lock.unlock();
        if (gone) |r| self.destroy(r);
        if (req != null) replyErr(self.fd, unique, errno);
    }
};

fn endsOnSignal(tid: u32) bool {
    var path_buf: [64:0]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/status", .{tid}, 0) catch return true;
    var buf: [8192]u8 = undefined;
    return outage.wantsOut(platform.readFileStart(path, &buf) orelse return true);
}

pub fn drain(wake: platform.Wakeup) void {
    var buf: [64]u8 = undefined;
    while (c.read(wake.read_fd, &buf, buf.len) > 0) {}
}

// ── is the mount still in the file tree ─────────────────────────

/// A lazy unmount takes the folder away while programs that wait inside keep the file system alive.
pub const MountWatch = struct {
    fd: c_int,
    device: Device,

    /// @param point the absolute path the kernel lists, its links resolved.
    pub fn init(allocator: std.mem.Allocator, point: []const u8) ?MountWatch {
        const fd = c.open("/proc/self/mountinfo", c.O_RDONLY | c.O_CLOEXEC);
        if (fd < 0) return null;
        const text = readAll(allocator, fd) orelse {
            _ = c.close(fd);
            return null;
        };
        defer allocator.free(text);
        const device = mountOn(text, point) orelse {
            _ = c.close(fd);
            return null;
        };
        return .{ .fd = fd, .device = device };
    }

    pub fn deinit(self: MountWatch) void {
        _ = c.close(self.fd);
    }

    fn listed(self: MountWatch, allocator: std.mem.Allocator) bool {
        if (c.lseek(self.fd, 0, c.SEEK_SET) != 0) return true;
        const text = readAll(allocator, self.fd) orelse return true;
        defer allocator.free(text);
        return hasMount(text, self.device);
    }
};

/// The file system, which a second mount of it (`mount --bind`) shares.
const Device = struct { major: u32, minor: u32 };

/// One line of /proc/self/mountinfo: "95 30 0:73 / /home/me/box rw,nosuid …".
fn mountOf(line: []const u8) ?struct { device: Device, point: []const u8 } {
    var fields = std.mem.tokenizeScalar(u8, line, ' ');
    for (0..2) |_| _ = fields.next();
    var numbers = std.mem.splitScalar(u8, fields.next() orelse return null, ':');
    const major = std.fmt.parseInt(u32, numbers.first(), 10) catch return null;
    const minor = std.fmt.parseInt(u32, numbers.rest(), 10) catch return null;
    _ = fields.next();
    return .{ .device = .{ .major = major, .minor = minor }, .point = fields.next() orelse return null };
}

fn readAll(allocator: std.mem.Allocator, fd: c_int) ?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n == 0) return out.toOwnedSlice(allocator) catch {
            out.deinit(allocator);
            return null;
        };
        if (n < 0 or std.meta.isError(out.appendSlice(allocator, buf[0..@intCast(n)]))) {
            out.deinit(allocator);
            return null;
        }
    }
}

/// The newest mount on `point`, in the text of /proc/self/mountinfo.
fn mountOn(text: []const u8, point: []const u8) ?Device {
    var found: ?Device = null;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const mount = mountOf(line) orelse continue;
        if (isPoint(mount.point, point)) found = mount.device;
    }
    return found;
}

fn hasMount(text: []const u8, device: Device) bool {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const mount = mountOf(line) orelse continue;
        if (std.meta.eql(mount.device, device)) return true;
    }
    return false;
}

/// The kernel writes a space, a tab, a newline and a backslash as `\040`.
fn isPoint(listed: []const u8, point: []const u8) bool {
    var i: usize = 0;
    for (point) |want| {
        if (i >= listed.len) return false;
        var got = listed[i];
        i += 1;
        if (got == '\\' and i + 3 <= listed.len) {
            got = std.fmt.parseInt(u8, listed[i..][0..3], 8) catch return false;
            i += 3;
        }
        if (got != want) return false;
    }
    return i == listed.len;
}

// ── replies ─────────────────────────────────────────────────────

pub fn replyErr(fd: c_int, unique: u64, errno_pos: i32) void {
    var hdr = std.mem.zeroes(c.struct_fuse_out_header);
    hdr.len = @sizeOf(c.struct_fuse_out_header);
    hdr.@"error" = -errno_pos;
    hdr.unique = unique;
    _ = fdio.writeAll(fd, std.mem.asBytes(&hdr));
}

pub fn replyBytes(fd: c_int, unique: u64, payload: []const u8) void {
    var buf: [8192]u8 align(8) = undefined;
    const total = @sizeOf(c.struct_fuse_out_header) + payload.len;
    if (total <= buf.len) {
        var hdr: *c.struct_fuse_out_header = @ptrCast(&buf);
        hdr.* = std.mem.zeroes(c.struct_fuse_out_header);
        hdr.len = @intCast(total);
        hdr.unique = unique;
        @memcpy(buf[@sizeOf(c.struct_fuse_out_header)..][0..payload.len], payload);
        _ = fdio.writeAll(fd, buf[0..total]);
        return;
    }
    // Large read replies: header + payload in one writev.
    var hdr = std.mem.zeroes(c.struct_fuse_out_header);
    hdr.len = @intCast(total);
    hdr.unique = unique;
    var iov = [_]c.struct_iovec{
        .{ .iov_base = @ptrCast(&hdr), .iov_len = @sizeOf(c.struct_fuse_out_header) },
        .{ .iov_base = @ptrCast(@constCast(payload.ptr)), .iov_len = payload.len },
    };
    while (true) {
        const n = c.writev(fd, &iov, 2);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        break;
    }
}

pub fn replyStruct(fd: c_int, unique: u64, value: anytype) void {
    replyBytes(fd, unique, std.mem.asBytes(&value));
}

pub fn replyXattr(fd: c_int, unique: u64, requested: u32, value: []const u8) void {
    if (requested == 0) {
        var out = std.mem.zeroes(c.struct_fuse_getxattr_out);
        out.size = @intCast(value.len);
        return replyStruct(fd, unique, out);
    }
    if (requested < value.len) return replyErr(fd, unique, c.ERANGE);
    replyBytes(fd, unique, value);
}

// ── tests ───────────────────────────────────────────────────────

const t = std.testing;
const is_linux = @import("builtin").os.tag == .linux;

test "the mount is found by its point and missed once it is gone" {
    const text =
        "24 30 0:22 / /proc rw - proc proc rw\n" ++
        "90 30 0:71 / /home/me/my\\040box rw,nosuid - fuse.sketerm sketerm rw\n" ++
        "91 30 0:72 / /home/me/box rw,nosuid - fuse.sketerm sketerm rw\n" ++
        "95 30 0:73 / /home/me/box rw,nosuid - fuse.sketerm sketerm rw\n";
    try t.expectEqual(@as(?Device, .{ .major = 0, .minor = 71 }), mountOn(text, "/home/me/my box"));
    // Mounted twice: the newer one hides the other.
    const newest = mountOn(text, "/home/me/box").?;
    try t.expectEqual(@as(u32, 73), newest.minor);
    try t.expect(mountOn(text, "/home/me/bo") == null);
    try t.expect(mountOn(text, "/home/me/box/in") == null);
    try t.expect(hasMount(text, newest) and !hasMount(text, .{ .major = 0, .minor = 7 }));
    // Unmounted there, but still in the file tree at another place.
    try t.expect(hasMount("99 30 0:73 / /srv/box rw - fuse.sketerm sketerm rw\n", newest));
}

test "an unmounted file system is served for as long as a program works in it" {
    if (comptime !is_linux) return error.SkipZigTest;
    var b: Bench = try .init(.{ .linger_ms = 1_000 });
    defer b.deinit();
    b.ask(1, c.FUSE_OPEN, 5);
    const now = nowMs();
    // A program between two requests.
    try t.expect(b.desk.lingers(now).? > 0);
    // One that waits for its answer, and one that has a file open.
    try t.expect(b.desk.lingers(now + 60_000) != null);
    const open = b.desk.take().?;
    try t.expect(b.desk.claimHandle(open));
    b.desk.finish(open);
    try t.expect(b.desk.lingers(now + 60_000) != null);
    // Whoever looks at every mount does not keep this one.
    b.ask(2, c.FUSE_RELEASE, 5);
    const before = b.desk.asked_ms;
    b.ask(3, c.FUSE_STATFS, 1);
    try t.expectEqual(before, b.desk.asked_ms);
    b.desk.refuse(3, c.EIO);
    try t.expectEqual(@as(?c_int, null), b.desk.lingers(now + 60_000));
}

test "the wait after an unmount begins with the unmount" {
    if (comptime !is_linux) return error.SkipZigTest;
    var b: Bench = try .init(.{ .linger_ms = 1_000 });
    defer b.deinit();
    b.ask(1, c.FUSE_LOOKUP, 1);
    b.desk.refuse(1, c.EIO);
    const later = nowMs() + 60_000;
    b.desk.noticed(true, later);
    b.desk.noticed(false, later);
    try t.expectEqual(@as(?c_int, 1_000), b.desk.lingers(later));
    // Other mounts that come and go do not make it longer.
    b.desk.noticed(false, later + 600);
    try t.expectEqual(@as(?c_int, 400), b.desk.lingers(later + 600));
    try t.expectEqual(@as(?c_int, null), b.desk.lingers(later + 1_000));
    // A list that was read wrongly once, or a mount that came back.
    b.desk.noticed(true, later + 2_000);
    b.desk.noticed(false, later + 9_000);
    try t.expectEqual(@as(?c_int, 1_000), b.desk.lingers(later + 9_000));
}

/// A desk whose replies land in a pipe instead of the kernel.
const Bench = struct {
    desk: Desk,
    out: c_int,

    fn init(limits: outage.Limits) !Bench {
        var fds: [2]c_int = undefined;
        if (c.pipe(&fds) != 0) return error.Pipe;
        _ = c.fcntl(fds[0], c.F_SETFL, c.O_NONBLOCK);
        return .{ .desk = try .init(t.allocator, fds[1], limits), .out = fds[0] };
    }

    fn deinit(self: *Bench) void {
        _ = c.close(self.desk.fd);
        _ = c.close(self.out);
        self.desk.deinit();
    }

    fn ask(self: *Bench, unique: u64, opcode: u32, nodeid: u64) void {
        var raw: [HEADER + 64]u8 align(8) = @splat(0);
        const hdr: *c.struct_fuse_in_header = @ptrCast(&raw);
        hdr.* = std.mem.zeroes(c.struct_fuse_in_header);
        hdr.len = raw.len;
        hdr.unique = unique;
        hdr.opcode = opcode;
        hdr.nodeid = nodeid;
        hdr.pid = @intCast(c.getpid());
        self.desk.accept(&raw);
    }

    /// The next reply: which request it answers and the errno.
    fn reply(self: *Bench) ?struct { unique: u64, errno: i32 } {
        var hdr: c.struct_fuse_out_header = undefined;
        if (c.read(self.out, &hdr, @sizeOf(@TypeOf(hdr))) != @sizeOf(@TypeOf(hdr))) return null;
        var rest: [4096]u8 = undefined;
        const more = hdr.len - @sizeOf(@TypeOf(hdr));
        if (more > 0) _ = c.read(self.out, &rest, more);
        return .{ .unique = hdr.unique, .errno = -hdr.@"error" };
    }
};

test "while the connection is away a question is refused, the free space remembered, a write kept" {
    if (comptime !is_linux) return error.SkipZigTest;
    var b: Bench = try .init(.{ .question_ms = 0, .work_ms = 60_000 });
    defer b.deinit();
    b.desk.rememberSpace(1, std.mem.zeroes(c.struct_fuse_statfs_out));
    b.desk.rememberRoot(std.mem.zeroes(c.struct_fuse_attr_out));
    b.ask(1, c.FUSE_LOOKUP, 1);
    try t.expectEqual(@as(c_int, -1), b.desk.answerDue());
    try t.expect(b.reply() == null);

    b.desk.setLink(.{ .up = false, .since_ms = nowMs() });
    b.ask(2, c.FUSE_WRITE, 5);
    b.ask(3, c.FUSE_STATFS, 1);
    b.ask(4, c.FUSE_GETATTR, 1);
    b.ask(5, c.FUSE_STATFS, 7);
    b.desk.opened(5);
    b.ask(6, c.FUSE_GETATTR, 5);
    try t.expect(b.desk.answerDue() > 0);
    try t.expectEqual(@as(i32, c.ETIMEDOUT), b.reply().?.errno);
    for ([_]u64{ 3, 4 }) |unique| {
        const r = b.reply().?;
        try t.expectEqual(unique, r.unique);
        try t.expectEqual(@as(i32, 0), r.errno);
    }
    // The space of a folder nobody asked about before is not guessed.
    const r = b.reply().?;
    try t.expectEqual(@as(u64, 5), r.unique);
    try t.expectEqual(@as(i32, c.ETIMEDOUT), r.errno);
    // The write and the open file's attributes still wait, and the worker sees only them.
    try t.expect(b.reply() == null);
    const write = b.desk.take().?;
    try t.expectEqual(@as(u64, 2), write.head().unique);
    b.desk.finish(write);
    const open = b.desk.take().?;
    try t.expectEqual(@as(u64, 6), open.head().unique);
    // As long as one waits, the pauses between two attempts to connect stay short.
    b.desk.clearAsked();
    try t.expect(b.desk.dialAsked());
    try t.expect(b.desk.claim(open));
    b.desk.finish(open);
    try t.expect(!b.desk.dialAsked());
    b.ask(7, c.FUSE_LOOKUP, 1);
    try t.expect(b.desk.dialAsked());
}

test "a request has one answer, whoever gives it" {
    if (comptime !is_linux) return error.SkipZigTest;
    var b: Bench = try .init(.{ .question_ms = 0, .work_ms = 0 });
    defer b.deinit();
    b.ask(1, c.FUSE_WRITE, 5);
    b.ask(2, c.FUSE_WRITE, 5);
    const first = b.desk.take().?;
    try t.expect(b.desk.claim(first));
    try t.expect(!b.desk.claim(first));
    b.desk.finish(first);
    const second = b.desk.take().?;
    b.desk.setLink(.{ .up = false, .since_ms = nowMs() });
    _ = b.desk.answerDue();
    try t.expectEqual(@as(u64, 2), b.reply().?.unique);
    try t.expect(b.desk.isAnswered(second) and !b.desk.claim(second));
    try t.expect(b.reply() == null);
}

test "a link that comes and goes does not keep a program waiting for ever" {
    if (comptime !is_linux) return error.SkipZigTest;
    var b: Bench = try .init(.{ .work_ms = 50_000 });
    defer b.deinit();
    b.ask(1, c.FUSE_WRITE, 5);
    const now = nowMs();
    b.desk.setLink(.{ .up = false, .since_ms = now - 40_000 });
    try t.expect(b.desk.answerDue() > 0);
    b.desk.setLink(.{});
    b.ask(2, c.FUSE_WRITE, 5);
    b.desk.setLink(.{ .up = false, .since_ms = now });
    try t.expect(b.desk.answerDue() <= 10_000);
    b.desk.setLink(.{});
    b.desk.first.?.since_ms = now - 60_000;
    try t.expectEqual(@as(c_int, -1), b.desk.answerDue());
    b.desk.setLink(.{ .up = false, .since_ms = now });
    _ = b.desk.answerDue();
    try t.expectEqual(@as(u64, 1), b.reply().?.unique);
    try t.expect(b.reply() == null);
}

test "a harmless signal leaves a program waiting, and an unmount lets it go" {
    if (comptime !is_linux) return error.SkipZigTest;
    var b: Bench = try .init(.{});
    defer b.deinit();
    b.desk.setLink(.{ .up = false, .since_ms = nowMs() });
    b.ask(1, c.FUSE_READ, 5);
    // This process has no signal pending, so the interrupt names one that is over.
    b.desk.interrupted(1);
    try t.expect(b.desk.answerDue() <= SIGNAL_MS);
    try t.expect(b.reply() == null);
    b.desk.noticed(false, nowMs());
    _ = b.desk.answerDue();
    try t.expectEqual(@as(i32, c.ENOTCONN), b.reply().?.errno);
}
