//! `sketerm mount <host>[:/path] <mountpoint>` — pure-Zig FUSE
//! client: local apps open
//! remote files through the kernel, backed by the mux file service.
//! No libfuse: the /dev/fuse fd comes from the fusermount3 setuid
//! helper (SCM_RIGHTS over a socketpair — the unprivileged path),
//! and the kernel protocol is spoken directly via <linux/fuse.h>.
//!
//! Shape: two threads. The front (`fsmount/desk.zig`) reads the kernel's requests and never
//! waits for the other computer; the worker here answers them in order, each with bounded
//! fsdrive round trips. Reads are RANGED — streaming the head of a huge video never downloads
//! the tail. Writes go straight through (fs_write at explicit offsets).
//!
//! SETATTR size maps to the wire `truncate` op (any length), with
//! cached ranges invalidated afterward.
//!
//! **A lost connection is not the end of the mount** (`fsmount/outage.zig` holds the rules). The
//! worker connects again, at first without a pause, then ever more slowly, and asks reads,
//! listings and attributes again. A change (write, create, rename, delete, chmod) whose answer
//! was lost is looked up on the other side first: it is reported as done when it is there, sent
//! again when it provably is not, and is an I/O error when nobody can tell; a new file or folder
//! that is there now is "File exists", because another program may have made it. An open file
//! goes on only when its path still leads to the same device, inode, size and change time;
//! otherwise it gives I/O errors until it is opened again, never the contents of another file.
//! Meanwhile a program at work waits up to two minutes and one that only asks five seconds, then
//! both get "Connection timed out"; a signal that ends the program ends the wait, and the free
//! space and the mounted folder itself are answered from memory at once.
//!
//! Silence is not a lost connection: a change that was sent waits for its answer on the
//! connection that carried it, because that connection may still deliver it. One that stays
//! silent for the two minutes is set aside, and until it ends its file takes no other change.
//!
//! A new file or folder has the permissions the program asked for from its first moment. A
//! daemon without `fs_create_mode` makes it with its own, so there it is made empty, narrowed,
//! and taken away again with an error when that fails, before the program can write to it.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("c.zig").c;
const muxclient = @import("mux/client.zig");
const sshroute = @import("mux/sshroute.zig");
const fsdrive = @import("ipc/fsdrive.zig");
const platform = @import("util/platform.zig");
const Backoff = @import("util/backoff.zig").Backoff;
const fscache = @import("filebrowser/cache.zig");
const outage = @import("fsmount/outage.zig");
const desk_mod = @import("fsmount/desk.zig");

const Desk = desk_mod.Desk;
const Request = desk_mod.Request;
const Ident = outage.Ident;
const Limits = outage.Limits;
const replyErr = desk_mod.replyErr;
const replyBytes = desk_mod.replyBytes;
const replyStruct = desk_mod.replyStruct;

const is_linux = builtin.os.tag == .linux;

/// A signal asked the helper to end.
var g_stop: std.atomic.Value(bool) = .init(false);
/// Wakes the front: the signal may land on another thread.
var g_stop_wake: ?platform.Wakeup = null;

fn onSignal(_: @TypeOf(std.posix.SIG.INT)) callconv(.c) void {
    g_stop.store(true, .release);
    if (g_stop_wake) |wake| wake.signal();
}

/// Errno (positive) from an fsdrive error + lastErr text.
fn errnoOf(err: fsdrive.Error, last: []const u8) i32 {
    switch (err) {
        error.Timeout, error.NotConnected => return c.EIO,
        error.OutOfMemory => return c.ENOMEM,
        error.BadReply => return c.EIO,
        error.BadRequest => return c.EINVAL,
        // Only an atomic install can conflict, which the mount never
        // issues; the honest translation is "the file moved on".
        error.Conflict => return c.ESTALE,
        error.FsOpFailed => {},
    }
    var start: usize = 0;
    while (start < last.len) {
        if (!std.ascii.isAlphanumeric(last[start]) and last[start] != '_') {
            start += 1;
            continue;
        }
        var end = start + 1;
        while (end < last.len and (std.ascii.isAlphanumeric(last[end]) or last[end] == '_')) end += 1;
        const token = last[start..end];
        // Darwin names these aliases differently from Linux.
        if (std.mem.eql(u8, token, "NOTSUP")) return c.ENOTSUP;
        if (std.mem.eql(u8, token, "WOULDBLOCK")) return c.EAGAIN;
        if (std.meta.stringToEnum(std.posix.E, token)) |code| {
            if (code != .SUCCESS) return @intCast(@intFromEnum(code));
        }
        start = end;
    }
    return c.EIO;
}

const Node = struct {
    path: []u8,
    nlookup: u64,
    /// What the other side last said about the path. An open file goes on after an outage only if it still says so.
    seen: ?Ident = null,
    /// The connection `seen` holds for (`Mount.gen`).
    gen: u32 = 0,
    opens: u32 = 0,
    /// The path may lead to another file since an outage; a new lookup gets a new node, with a page cache of its own.
    stale: bool = false,
};

const File = struct {
    nodeid: u64,
    /// Written to since the last fsync.
    wrote: bool = false,
    /// Nobody can prove any more that this is the file the program opened.
    lost: bool = false,
    /// This descriptor made the file, so it writes even when the file was made read-only.
    made: bool = false,
};

const DirH = struct {
    listing: fsdrive.Listing,
    path: []u8,
    view_id: u32,
    stale: bool = false,
    /// The daemon we are connected to sends changes for `view_id`.
    live: bool = true,

    fn refresh(self: *DirH, fs: anytype, offset: u64) fsdrive.Error!void {
        if (offset != 0 or !self.stale) return;
        const listing = if (self.live) try fs.list(self.path) else try fs.openView(self.view_id, self.path);
        self.listing.deinit();
        self.listing = listing;
        self.stale = false;
        self.live = true;
    }
};

/// Retries of a pin that failed: 1 s doubling to 60 s.
const PIN_RETRY = Backoff{ .min_ms = 1000, .max_ms = 60_000 };

const PendingPin = struct {
    path: []u8,
    retry: Backoff = PIN_RETRY,
};

/// How the helper reaches the other computer, each time it has to.
pub const Dialer = struct {
    /// As `Conn.connectRemote` takes it; null is the local daemon.
    host: ?[]const u8 = null,
    options: muxclient.ConnectOptions = .{},

    /// @param fresh log in anew: a shared SSH connection of before the outage may lead nowhere (another
    /// network), and everything sent through it would wait for the quarter of an hour until it breaks.
    pub fn dial(self: *const Dialer, allocator: std.mem.Allocator, fresh: bool) !muxclient.Conn {
        var options = self.options;
        if (fresh) options.ssh_master.fresh = true;
        if (self.host) |h| return muxclient.Conn.connectRemote(allocator, h, options);
        return muxclient.Conn.connectLocalAutostart(allocator);
    }

    fn name(self: *const Dialer) []const u8 {
        return self.host orelse "the local daemon";
    }

    /// The last failure will not go away by itself.
    fn refused() bool {
        return sshroute.loginRefused(muxclient.sshSaid()) or sshroute.loginRefused(muxclient.routeFailure());
    }
};

/// A silent connection that carried a change nobody heard of again.
const Late = struct {
    fs: fsdrive.Fs,
    paths: [2]?[]u8 = .{ null, null },

    fn deinit(self: *Late, allocator: std.mem.Allocator) void {
        for (self.paths) |p| if (p) |path| allocator.free(path);
        self.fs.deinit();
    }

    /// The change was made or refused, or can no longer arrive.
    fn settled(self: *Late) bool {
        const alive = self.fs.conn.fillAvailable();
        self.fs.awaitLast(0) catch |err| return err != error.Timeout or !alive;
        return true;
    }
};

/// Lost within a round trip: `Mount.execute` connects again and comes back.
const Lost = error{LinkLost};

fn linkGone(err: fsdrive.Error) bool {
    return err == error.NotConnected or err == error.Timeout;
}

fn unit(result: anytype) fsdrive.Error!void {
    _ = try result;
}

pub const Mount = struct {
    allocator: std.mem.Allocator,
    /// Valid while `fs_open`.
    fs: fsdrive.Fs = undefined,
    fs_open: bool = false,
    /// Connected, and not silent in the middle of a request.
    up: bool = false,
    /// Counts the connections. What was learned on an older one is proved again before it is used.
    gen: u32 = 0,
    checked: u32 = 0,
    /// When the request at hand began to use the connection.
    step_ms: i64 = 0,
    dialer: Dialer = .{},
    late: std.ArrayList(Late) = .empty,
    desk: Desk,
    fuse_fd: c_int,
    /// Remote root this mount exposes ("/" or a prefix, no trailing
    /// slash unless root itself).
    root: []u8,
    nodes: std.ArrayList(?Node) = .empty,
    free_ids: std.ArrayList(usize) = .empty,
    by_path: std.StringHashMap(u64),
    files: std.AutoHashMap(u64, File),
    dirs: std.AutoHashMap(u64, *DirH),
    next_fh: u64 = 1,
    next_view: u32 = 1,
    pin_queue: std.ArrayList(PendingPin) = .empty,
    uid: u32,
    gid: u32,
    cache: fscache.Cache,
    /// Write end of the notifier pipe; -1 = notifications disabled.
    inval_wr: c_int = -1,

    fn init(allocator: std.mem.Allocator, root: []const u8, namespace: []const u8, fuse_fd: c_int, limits: Limits) !*Mount {
        const self = try allocator.create(Mount);
        errdefer allocator.destroy(self);
        const root_owned = try allocator.dupe(u8, root);
        errdefer allocator.free(root_owned);
        var desk = try Desk.init(allocator, fuse_fd, limits);
        errdefer desk.deinit();
        self.* = .{
            .allocator = allocator,
            .desk = desk,
            .fuse_fd = fuse_fd,
            .root = root_owned,
            .by_path = std.StringHashMap(u64).init(allocator),
            .files = std.AutoHashMap(u64, File).init(allocator),
            .dirs = std.AutoHashMap(u64, *DirH).init(allocator),
            .uid = @intCast(c.getuid()),
            .gid = @intCast(c.getgid()),
            .cache = try fscache.Cache.init(allocator, namespace),
        };
        errdefer self.cache.deinit();
        errdefer self.dirs.deinit();
        errdefer self.by_path.deinit();
        // nodeid 1 = the root.
        const node_root = try allocator.dupe(u8, root);
        errdefer allocator.free(node_root);
        try self.nodes.append(allocator, .{ .path = node_root, .nlookup = 1 });
        errdefer self.nodes.deinit(allocator);
        try self.by_path.put(node_root, 1);
        if (self.cache.pinnedKeys(allocator)) |keys| {
            defer {
                for (keys) |key| allocator.free(key);
                allocator.free(keys);
            }
            for (keys) |key| self.queuePin(key);
        } else |_| {}
        return self;
    }

    fn deinit(self: *Mount) void {
        self.hangUp();
        for (self.late.items) |*l| l.deinit(self.allocator);
        self.late.deinit(self.allocator);
        for (self.nodes.items) |n| {
            if (n) |held| self.allocator.free(held.path);
        }
        self.nodes.deinit(self.allocator);
        self.free_ids.deinit(self.allocator);
        self.by_path.deinit();
        self.files.deinit();
        var it = self.dirs.valueIterator();
        while (it.next()) |dh| self.freeDir(dh.*);
        self.dirs.deinit();
        for (self.pin_queue.items) |pin| self.allocator.free(pin.path);
        self.pin_queue.deinit(self.allocator);
        self.cache.deinit();
        self.allocator.free(self.root);
        self.desk.deinit();
        self.allocator.destroy(self);
    }

    fn freeDir(self: *Mount, dh: *DirH) void {
        dh.listing.deinit();
        self.allocator.free(dh.path);
        self.allocator.destroy(dh);
    }

    fn nodeAt(self: *Mount, nodeid: u64) ?*Node {
        if (nodeid == 0 or nodeid > self.nodes.items.len) return null;
        return if (self.nodes.items[@intCast(nodeid - 1)]) |*n| n else null;
    }

    fn pathOf(self: *Mount, nodeid: u64) ?[]const u8 {
        if (nodeid == 0 or nodeid > self.nodes.items.len) return null;
        const n = self.nodes.items[@intCast(nodeid - 1)] orelse return null;
        if (self.by_path.get(n.path) != nodeid) return null;
        return n.path;
    }

    /// nodeid for `path`, creating (nlookup 0) when new. The caller
    /// bumps nlookup for LOOKUP/CREATE-style replies.
    fn ensureNode(self: *Mount, path: []const u8) !u64 {
        if (self.by_path.get(path)) |id| return id;
        const owned = try self.allocator.dupe(u8, path);
        var id: u64 = undefined;
        if (self.free_ids.getLastOrNull()) |slot| {
            id = slot + 1;
            self.by_path.put(owned, id) catch {
                self.allocator.free(owned);
                return error.OutOfMemory;
            };
            _ = self.free_ids.pop();
            self.nodes.items[slot] = .{ .path = owned, .nlookup = 0 };
        } else {
            id = self.nodes.items.len;
            id += 1;
            self.by_path.put(owned, id) catch {
                self.allocator.free(owned);
                return error.OutOfMemory;
            };
            self.nodes.append(self.allocator, .{ .path = owned, .nlookup = 0 }) catch {
                _ = self.by_path.remove(owned);
                self.allocator.free(owned);
                return error.OutOfMemory;
            };
        }
        return id;
    }

    fn forget(self: *Mount, nodeid: u64, n: u64) void {
        if (nodeid <= 1) return;
        const held = self.nodeAt(nodeid) orelse return;
        held.nlookup -|= n;
        if (held.nlookup == 0) {
            const slot: usize = @intCast(nodeid - 1);
            self.unmapNode(nodeid, held.path);
            self.allocator.free(held.path);
            self.nodes.items[slot] = null;
            self.desk.forgetSpace(nodeid);
            self.free_ids.append(self.allocator, slot) catch {};
        }
    }

    fn unmapNode(self: *Mount, id: u64, path: []const u8) void {
        if (self.by_path.get(path) == id) _ = self.by_path.remove(path);
    }

    fn within(path: []const u8, root: []const u8) bool {
        return std.mem.startsWith(u8, path, root) and
            (path.len == root.len or path[root.len] == '/');
    }

    const RenamePaths = struct {
        const Change = struct { slot: usize, path: []u8 };
        target: []const u8,
        changes: std.ArrayList(Change) = .empty,

        fn deinit(self: *RenamePaths, allocator: std.mem.Allocator) void {
            for (self.changes.items) |change| allocator.free(change.path);
            self.changes.deinit(allocator);
        }

        fn commit(self: *RenamePaths, mount: *Mount) void {
            // Overwritten nodes remain allocated until FORGET, but no longer
            // resolve to the replacement's path or own its hash-table key.
            for (mount.nodes.items, 0..) |maybe, i| {
                const node = maybe orelse continue;
                if (within(node.path, self.target)) mount.unmapNode(i + 1, node.path);
            }
            for (self.changes.items) |change| {
                const node = &mount.nodes.items[change.slot].?;
                mount.unmapNode(change.slot + 1, node.path);
            }
            for (self.changes.items) |*change| {
                const node = &mount.nodes.items[change.slot].?;
                mount.allocator.free(node.path);
                node.path = change.path;
                // Every inserted node had an entry removed above, so the
                // original map capacity suffices without a fallible commit.
                mount.by_path.putAssumeCapacity(node.path, change.slot + 1);
                change.path = &.{};
            }
        }
    };

    /// Allocate every replacement before the remote rename can commit.
    fn prepareRenamePaths(self: *Mount, old: []const u8, new: []const u8) !RenamePaths {
        var prepared: RenamePaths = .{ .target = new };
        errdefer prepared.deinit(self.allocator);
        for (self.nodes.items, 0..) |maybe, i| {
            const node = maybe orelse continue;
            if (self.by_path.get(node.path) != i + 1 or !within(node.path, old)) continue;
            const owned = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ new, node.path[old.len..] });
            errdefer self.allocator.free(owned);
            try prepared.changes.append(self.allocator, .{ .slot = i, .path = owned });
        }
        return prepared;
    }

    /// A successful rename leaves its source present when both names already refer to the same inode.
    fn keptSource(source: ?fsdrive.Entry, target: ?fsdrive.Entry) bool {
        const s = source orelse return false;
        const n = target orelse return false;
        return s.ino != 0 and s.dev == n.dev and s.ino == n.ino;
    }

    fn renameDirHandles(self: *Mount, old: []const u8, new: []const u8) void {
        var it = self.dirs.valueIterator();
        while (it.next()) |dh_ptr| {
            const dh = dh_ptr.*;
            const hit = std.mem.startsWith(u8, dh.path, old) and
                (dh.path.len == old.len or dh.path[old.len] == '/');
            if (!hit) continue;
            const replacement = std.fmt.allocPrint(self.allocator, "{s}{s}", .{ new, dh.path[old.len..] }) catch continue;
            self.allocator.free(dh.path);
            dh.path = replacement;
            dh.stale = true;
            const old_view = dh.view_id;
            const was_live = dh.live;
            dh.view_id = self.newView();
            dh.live = false;
            if (self.fs.openView(dh.view_id, replacement)) |opened| {
                var listing = opened;
                listing.deinit();
                dh.live = true;
            } else |err| if (linkGone(err)) self.linkDown(err);
            if (was_live and self.up) self.fs.closeView(old_view) catch {};
        }
    }

    fn newView(self: *Mount) u32 {
        const id = self.next_view;
        self.next_view +%= 1;
        if (self.next_view == 0) self.next_view = 1;
        return id;
    }

    fn renameCachedPaths(self: *Mount, old: []const u8, new: []const u8) void {
        _ = self.cache.rename(old, new);
        if (self.cache.pinnedKeys(self.allocator)) |keys| {
            defer {
                for (keys) |key| self.allocator.free(key);
                self.allocator.free(keys);
            }
            for (keys) |key| {
                const hit = std.mem.startsWith(u8, key, old) and
                    key.len > old.len and key[old.len] == '/';
                if (!hit) continue;
                const replacement = std.fmt.allocPrint(self.allocator, "{s}{s}", .{ new, key[old.len..] }) catch continue;
                defer self.allocator.free(replacement);
                _ = self.cache.rename(key, replacement);
            }
        } else |_| {}
        for (self.nodes.items) |maybe_node| {
            const node = maybe_node orelse continue;
            const hit = std.mem.startsWith(u8, node.path, old) and
                node.path.len > old.len and node.path[old.len] == '/';
            if (!hit) continue;
            if (!self.cache.has(node.path)) continue;
            var buf: [4096]u8 = undefined;
            const replacement = std.fmt.bufPrint(&buf, "{s}{s}", .{ new, node.path[old.len..] }) catch continue;
            _ = self.cache.rename(node.path, replacement);
        }
        self.renameQueuedPins(old, new);
    }

    fn queuePin(self: *Mount, path: []const u8) void {
        for (self.pin_queue.items) |*queued| {
            if (std.mem.eql(u8, queued.path, path)) {
                queued.retry.reset();
                return;
            }
        }
        const owned = self.allocator.dupe(u8, path) catch return;
        self.pin_queue.append(self.allocator, .{ .path = owned }) catch self.allocator.free(owned);
    }

    fn removeQueuedPin(self: *Mount, index: usize) void {
        self.allocator.free(self.pin_queue.items[index].path);
        _ = self.pin_queue.orderedRemove(index);
    }

    fn retryQueuedPin(self: *Mount, index: usize) void {
        const pin = &self.pin_queue.items[index];
        _ = pin.retry.fail(nowMs());
    }

    fn renameQueuedPins(self: *Mount, old: []const u8, new: []const u8) void {
        for (self.pin_queue.items) |*pin| {
            const hit = std.mem.startsWith(u8, pin.path, old) and
                (pin.path.len == old.len or pin.path[old.len] == '/');
            if (!hit) continue;
            const replacement = std.fmt.allocPrint(self.allocator, "{s}{s}", .{ new, pin.path[old.len..] }) catch continue;
            self.allocator.free(pin.path);
            pin.path = replacement;
            pin.retry.reset();
        }
    }

    fn removeQueuedPins(self: *Mount, path: []const u8) void {
        var i: usize = 0;
        while (i < self.pin_queue.items.len) {
            const queued = self.pin_queue.items[i].path;
            const hit = std.mem.startsWith(u8, queued, path) and
                (queued.len == path.len or queued[path.len] == '/');
            if (hit) self.removeQueuedPin(i) else i += 1;
        }
    }

    fn joinChild(buf: []u8, parent: []const u8, name: []const u8) ?[]const u8 {
        return std.fmt.bufPrint(buf, "{s}/{s}", .{
            if (parent.len == 1 and parent[0] == '/') "" else parent, name,
        }) catch null;
    }

    // ── answers ─────────────────────────────────────────────────

    fn deny(m: *Mount, req: *Request, errno: i32) void {
        if (m.desk.claim(req)) replyErr(m.fuse_fd, req.head().unique, errno);
    }

    fn answerBytes(m: *Mount, req: *Request, bytes: []const u8) void {
        if (m.desk.claim(req)) replyBytes(m.fuse_fd, req.head().unique, bytes);
    }

    fn answer(m: *Mount, req: *Request, value: anytype) void {
        if (m.desk.claim(req)) replyStruct(m.fuse_fd, req.head().unique, value);
    }

    /// Something that may be asked twice failed: the program hears of a refusal, `execute` of a lost connection.
    fn failed(m: *Mount, req: *Request, err: fsdrive.Error) Lost!void {
        if (linkGone(err)) return m.lost(err);
        m.deny(req, m.refusal(req, err));
    }

    /// The errno for a program whose request the other side refused.
    fn refusal(m: *Mount, req: *Request, err: fsdrive.Error) i32 {
        const errno = errnoOf(err, m.fs.lastErr());
        return if (errno == c.ENOENT) m.missing(req, .deleted) else errno;
    }

    /// What a program hears about a file that is gone. The kernel asks by the node it found earlier, even while a
    /// program opens a name to make a file there. ESTALE makes it look the name up again; ENOENT ends the matter.
    /// So ENOENT is for whoever asked about the file itself, and for every folder: `rm` and `rsync` go on after it.
    fn missing(m: *Mount, req: *const Request, how: enum { deleted, replaced }) i32 {
        const hdr = req.head();
        const held = m.nodeAt(hdr.nodeid) orelse return c.ENOENT;
        const folder = hdr.nodeid == 1 or (held.seen != null and held.seen.?.dir);
        if (folder) return c.ENOENT;
        const by_name = switch (hdr.opcode) {
            // O_TRUNC cuts the file without its descriptor, ftruncate with it. The permissions and the times say neither.
            c.FUSE_SETATTR => blk: {
                const in: *const c.struct_fuse_setattr_in = @ptrCast(req.body().ptr);
                break :blk in.valid & c.FATTR_FH == 0 and (how == .replaced or in.valid & c.FATTR_SIZE != 0);
            },
            c.FUSE_OPEN => true,
            // The first question of an open, of a stat and of an fstat, all alike. An fstat needs an open file.
            c.FUSE_GETATTR => how == .replaced or held.opens == 0,
            c.FUSE_READ, c.FUSE_WRITE, c.FUSE_FSYNC => false,
            // Its name leads to the file that took its place.
            else => how == .replaced,
        };
        return if (by_name) c.ESTALE else c.ENOENT;
    }

    /// The path of a node, or null when the program was told that it has none.
    fn pathFor(m: *Mount, req: *Request, nodeid: u64) ?[]const u8 {
        if (m.pathOf(nodeid)) |path| return path;
        // After an outage nobody can prove that it is the same file: whoever asks has to look the name up again.
        const unproved = if (m.nodeAt(nodeid)) |n| n.stale else false;
        m.deny(req, if (unproved) c.ESTALE else m.missing(req, .replaced));
        return null;
    }

    fn childFor(m: *Mount, req: *Request, buf: *[4096]u8, nodeid: u64, name: []const u8) ?[]const u8 {
        const parent = m.pathFor(req, nodeid) orelse return null;
        return joinChild(buf, parent, name) orelse {
            m.deny(req, c.ENAMETOOLONG);
            return null;
        };
    }

    /// LOOKUP-style reply for `full` (stat + node + entry_out).
    fn replyEntry(m: *Mount, req: *Request, full: []const u8) Lost!void {
        var arena = std.heap.ArenaAllocator.init(m.allocator);
        defer arena.deinit();
        const e = m.fs.statPath(arena.allocator(), full) catch |err| return m.failed(req, err);
        const id = m.ensureNode(full) catch return m.deny(req, c.ENOMEM);
        m.note(id, e);
        if (!m.desk.claim(req)) return m.forget(id, 0);
        m.nodeAt(id).?.nlookup += 1;
        var out = std.mem.zeroes(c.struct_fuse_entry_out);
        out.nodeid = id;
        out.entry_valid = 1;
        out.attr_valid = 1;
        m.fillAttr(id, e, &out.attr);
        replyStruct(m.fuse_fd, req.head().unique, out);
    }

    // ── open files ──────────────────────────────────────────────

    fn openFile(m: *Mount, nodeid: u64) !u64 {
        const fh = m.next_fh;
        try m.files.put(fh, .{ .nodeid = nodeid });
        m.next_fh += 1;
        m.nodeAt(nodeid).?.opens += 1;
        m.desk.opened(nodeid);
        return fh;
    }

    fn closeFile(m: *Mount, fh: u64) void {
        const kv = m.files.fetchRemove(fh) orelse return;
        m.desk.closed(kv.value.nodeid);
        if (m.nodeAt(kv.value.nodeid)) |n| n.opens -|= 1;
    }

    /// @return false when the file of `fh` is no longer the one the program opened, and it was told.
    fn holds(m: *Mount, req: *Request, fh: u64) bool {
        const file = m.files.get(fh) orelse return true;
        if (file.lost) m.deny(req, c.EIO);
        return !file.lost;
    }

    /// Take what the other side just said about a node.
    fn note(m: *Mount, id: u64, e: fsdrive.Entry) void {
        const held = m.nodeAt(id) orelse return;
        const now = Ident.of(e);
        if (held.opens > 0 and held.gen != m.gen) {
            if (held.seen == null or !held.seen.?.unchanged(now)) return m.lose(id);
        }
        m.accept(id, now);
    }

    fn accept(m: *Mount, id: u64, now: Ident) void {
        const held = m.nodeAt(id) orelse return;
        held.seen = now;
        held.gen = m.gen;
    }

    /// Nobody can prove that `id`'s path still leads to the file that is open.
    fn lose(m: *Mount, id: u64) void {
        const held = m.nodeAt(id) orelse return;
        held.stale = true;
        held.gen = m.gen;
        m.unmapNode(id, held.path);
        var it = m.files.valueIterator();
        while (it.next()) |file| {
            if (file.nodeid == id) file.lost = true;
        }
        const parent = m.by_path.get(std.fs.path.dirname(held.path) orelse "/") orelse return;
        queueInvalEntry(m, parent, std.fs.path.basename(held.path));
    }

    // ── the connection ──────────────────────────────────────────

    fn lost(m: *Mount, err: fsdrive.Error) Lost {
        m.linkDown(err);
        return error.LinkLost;
    }

    fn linkDown(m: *Mount, err: fsdrive.Error) void {
        if (!m.up) return;
        m.up = false;
        // Silence was noticed at its end.
        m.desk.setLink(.{ .up = false, .since_ms = if (err == error.Timeout) m.step_ms else nowMs() });
    }

    fn linkUp(m: *Mount) void {
        m.up = true;
        m.desk.setLink(.{});
    }

    fn hangUp(m: *Mount) void {
        if (!m.fs_open) return;
        m.desk.setConn(-1);
        m.fs.deinit();
        m.fs_open = false;
    }

    fn adopt(m: *Mount, conn: muxclient.Conn) void {
        m.fs = fsdrive.Fs.initConn(m.allocator, conn);
        // A send to a computer that takes nothing more must end at its deadline.
        m.fs.conn.setNonBlocking();
        m.fs_open = true;
        m.gen += 1;
        m.desk.setConn(m.fs.pollFd());
        var it = m.dirs.valueIterator();
        while (it.next()) |dh| {
            dh.*.live = false;
            dh.*.stale = true;
        }
        m.linkUp();
    }

    /// Connect again, however long that takes. @return false when the mount is ending.
    fn redial(m: *Mount) bool {
        m.hangUp();
        const since = m.desk.link.since_ms; // only this thread writes it
        const name = m.dialer.name();
        say("sketerm mount: lost the connection to {s}, connecting again\n", .{name});
        var redials: outage.Redial = .{};
        var failure: anyerror = undefined;
        var told = false;
        while (!m.desk.isEnding()) {
            m.desk.clearAsked();
            if (m.dialer.dial(m.allocator, nowMs() - since >= m.desk.limits.handover_ms)) |conn| {
                m.adopt(conn);
                var buf: [32]u8 = undefined;
                say("sketerm mount: connected to {s} again after {s}\n", .{ name, clock.span(&buf, nowMs() - since, .long) });
                return true;
            } else |err| {
                failure = err;
            }
            const now = nowMs();
            if (now - since >= m.desk.limits.give_up_ms) {
                m.desk.giveUp();
                return false;
            }
            if (!told and now - since >= m.desk.limits.handover_ms) {
                told = true;
                var buf: [32]u8 = undefined;
                say("sketerm mount: {s} is away ({s}); programs that use it wait {s} at most, and it is tried again until it is back\n", .{ name, @errorName(failure), clock.span(&buf, m.desk.limits.work_ms, .long) });
            }
            const refused = Dialer.refused();
            m.nap(redials.pause(m.desk.limits, since, now, refused), !refused);
        }
        return false;
    }

    /// @param eager a program that asks for something ends the pause.
    fn nap(m: *Mount, ms: i64, eager: bool) void {
        const from = nowMs();
        while (!m.desk.isEnding()) {
            const span = if (eager and m.desk.dialAsked()) @min(ms, outage.EAGER_MS) else ms;
            const left = from + span - nowMs();
            if (left <= 0) return;
            var pfd = c.struct_pollfd{ .fd = m.desk.to_worker.read_fd, .events = c.POLLIN, .revents = 0 };
            if (c.poll(&pfd, 1, @intCast(left)) > 0) desk_mod.drain(m.desk.to_worker);
        }
    }

    /// After a new connection: which open files are still the same, and what the desk answers from memory.
    fn recheck(m: *Mount) Lost!void {
        m.step_ms = nowMs();
        var gone: usize = 0;
        for (0..m.nodes.items.len) |i| {
            const id: u64 = i + 1;
            const held = m.nodeAt(id) orelse continue;
            if (held.opens == 0 or held.gen == m.gen) continue;
            const path = m.pathOf(id) orelse continue;
            var arena = std.heap.ArenaAllocator.init(m.allocator);
            defer arena.deinit();
            switch (try m.look(arena.allocator(), path)) {
                .there => |e| m.note(id, e),
                .absent, .unknown => m.lose(id),
            }
            if (held.stale) gone += 1;
        }
        if (gone > 0) say("sketerm mount: {d} open file(s) changed on {s} meanwhile and must be opened again\n", .{ gone, m.dialer.name() });
        try m.learnLandmarks();
        m.checked = m.gen;
    }

    fn learnLandmarks(m: *Mount) Lost!void {
        var arena = std.heap.ArenaAllocator.init(m.allocator);
        defer arena.deinit();
        switch (try m.look(arena.allocator(), m.root)) {
            .there => |e| m.rememberRoot(e),
            else => {},
        }
        if (m.fs.statFs(m.root)) |st| m.desk.rememberSpace(1, spaceOut(st)) else |err| if (linkGone(err)) return m.lost(err);
    }

    fn rememberRoot(m: *Mount, e: fsdrive.Entry) void {
        var out = std.mem.zeroes(c.struct_fuse_attr_out);
        out.attr_valid = 1;
        m.fillAttr(1, e, &out.attr);
        m.desk.rememberRoot(out);
    }

    // ── changes ─────────────────────────────────────────────────

    const Now = union(enum) {
        there: fsdrive.Entry,
        absent,
        unknown,

        fn ident(self: Now) ?Ident {
            return if (self == .there) Ident.of(self.there) else null;
        }

        fn entry(self: Now) ?fsdrive.Entry {
            return if (self == .there) self.there else null;
        }
    };

    /// What is at `path`, the proof for or against a change.
    fn look(m: *Mount, arena: std.mem.Allocator, path: []const u8) Lost!Now {
        const e = m.fs.statPath(arena, path) catch |err| {
            if (linkGone(err)) return m.lost(err);
            return if (err == error.FsOpFailed and errnoOf(err, m.fs.lastErr()) == c.ENOENT) .absent else .unknown;
        };
        return .{ .there = e };
    }

    /// @return false when the program was told what became of its change.
    fn resolve(m: *Mount, req: *Request, verdict: outage.Verdict) bool {
        switch (verdict) {
            .done => req.phase = .made,
            .again => req.phase = .fresh,
            .taken => m.deny(req, c.EEXIST),
            .unsure => m.deny(req, c.EIO),
        }
        return verdict == .done or verdict == .again;
    }

    /// Before a change is sent. @return false when one of its paths takes none now.
    fn begin(m: *Mount, req: *Request, paths: []const []const u8) bool {
        for (paths) |path| if (m.isLate(path)) {
            m.deny(req, c.EIO);
            return false;
        };
        req.phase = .sent;
        return true;
    }

    /// Take the answer to a change. @return false when it was refused, and the program told.
    fn settle(m: *Mount, req: *Request, paths: []const []const u8, result: fsdrive.Error!void) Lost!bool {
        const err = if (result) |_| return true else |e| e;
        if (!linkGone(err)) return m.nothingToDo(err) or m.refuse(req, err);
        if (!m.fs.usable()) {
            // Half a frame is never carried out.
            req.phase = .fresh;
            return m.lost(err);
        }
        if (err != error.Timeout) return m.lost(err);
        const waited = if (m.waitOut(paths)) |_| return true else |e| e;
        return if (linkGone(waited)) m.lost(waited) else m.nothingToDo(waited) or m.refuse(req, waited);
    }

    /// A program may rename one name of a file to another; the daemon refuses, since a person has to know.
    fn nothingToDo(m: *Mount, err: fsdrive.Error) bool {
        return err == error.FsOpFailed and std.mem.eql(u8, m.fs.lastErr(), fsdrive.fsserve.ONE_FILE);
    }

    /// The other side makes files and folders with the permissions we name.
    fn takesModes(m: *Mount) bool {
        return m.fs.conn.caps.fs_create_mode;
    }

    /// Take from what an older daemon just made at `path` the permissions nobody asked for.
    /// @return false when that failed, and the program told: what it made is gone then.
    fn narrow(m: *Mount, req: *Request, a: std.mem.Allocator, path: []const u8, asked: u32, folder: bool) Lost!bool {
        if (!req.wide) return true;
        const e = (try m.look(a, path)).entry() orelse {
            m.deny(req, c.EIO);
            return false;
        };
        const now = Ident.of(e);
        const mine = req.made_gen == m.gen or if (req.before) |made| made.sameInode(now) else false;
        if (mine) req.before = now;
        const mode = outage.narrowed(e.mode, asked, mine, folder);
        if (mode != e.mode) {
            const set = m.fs.chmod(path, mode);
            if (set) |_| {} else |err| if (!linkGone(err)) {
                const errno = errnoOf(err, m.fs.lastErr());
                if (mine) m.unmake(path, folder);
                m.deny(req, errno);
                return false;
            }
            // How far the create came stays as it was, when this is asked again over the next connection.
            const phase = req.phase;
            const narrowed = m.settle(req, &.{path}, set) catch |err| {
                req.phase = phase;
                return err;
            };
            if (!narrowed) {
                if (mine) m.unmake(path, folder);
                return false;
            }
        }
        req.wide = false;
        return true;
    }

    fn unmake(m: *Mount, path: []const u8, folder: bool) void {
        (if (folder) m.fs.rmdir(path) else m.fs.unlink(path)) catch |err| if (linkGone(err)) m.linkDown(err);
    }

    fn refuse(m: *Mount, req: *Request, err: fsdrive.Error) bool {
        req.phase = .fresh;
        m.deny(req, m.refusal(req, err));
        return false;
    }

    /// The link fell silent after a change was sent on it. Only this connection can say what became of it, and
    /// as long as it lives it may still deliver it, after whatever a new connection writes.
    fn waitOut(m: *Mount, paths: []const []const u8) fsdrive.Error!void {
        m.linkDown(error.Timeout);
        const until = m.step_ms + m.desk.limits.work_ms;
        while (!m.desk.isEnding()) {
            m.fs.awaitLast(2_000) catch |err| {
                if (err != error.Timeout) {
                    if (!linkGone(err)) m.linkUp();
                    return err;
                }
                if (nowMs() < until or !m.setAside(paths)) continue;
                break;
            };
            m.linkUp();
            return;
        }
        return error.NotConnected;
    }

    /// Keep the silent connection, so that its end is seen, and go on without it.
    fn setAside(m: *Mount, paths: []const []const u8) bool {
        if (m.late.items.len == MAX_LATE) return false;
        var held: Late = .{ .fs = m.fs };
        for (paths, 0..) |path, i| held.paths[i] = m.allocator.dupe(u8, path) catch {
            for (held.paths) |p| if (p) |copy| m.allocator.free(copy);
            return false;
        };
        m.late.append(m.allocator, held) catch {
            for (held.paths) |p| if (p) |copy| m.allocator.free(copy);
            return false;
        };
        m.desk.setConn(-1);
        m.fs_open = false;
        return true;
    }

    fn reapLate(m: *Mount) void {
        var i: usize = m.late.items.len;
        while (i > 0) {
            i -= 1;
            if (!m.late.items[i].settled()) continue;
            var over = m.late.swapRemove(i);
            over.deinit(m.allocator);
        }
    }

    /// A change to `path` may still arrive on a silent connection.
    fn isLate(m: *Mount, path: []const u8) bool {
        if (m.late.items.len == 0) return false;
        m.reapLate();
        for (m.late.items) |l| {
            for (l.paths) |p| if (p) |held| if (std.mem.eql(u8, held, path)) return true;
        }
        return false;
    }

    fn fillAttr(self: *Mount, nodeid: u64, e: fsdrive.Entry, out: *c.struct_fuse_attr) void {
        out.* = std.mem.zeroes(c.struct_fuse_attr);
        out.ino = nodeid;
        out.size = e.size;
        out.blocks = e.blocks;
        setFuseTime(&out.atime, &out.atimensec, e.atime_ms);
        setFuseTime(&out.mtime, &out.mtimensec, e.mtime_ms);
        setFuseTime(&out.ctime, &out.ctimensec, e.ctime_ms);
        const ifmt: u32 = if (std.mem.eql(u8, e.kind, "dir"))
            c.S_IFDIR
        else if (std.mem.eql(u8, e.kind, "link"))
            c.S_IFLNK
        else
            c.S_IFREG;
        out.mode = ifmt | e.mode;
        out.nlink = @intCast(@min(e.nlink, std.math.maxInt(u32)));
        out.uid = self.uid;
        out.gid = self.gid;
        out.blksize = 4096;
    }
};

fn entryVersion(e: fsdrive.Entry) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(std.mem.asBytes(&e.dev));
    h.update(std.mem.asBytes(&e.ino));
    h.update(std.mem.asBytes(&e.mtime_ms));
    h.update(std.mem.asBytes(&e.ctime_ms));
    h.update(std.mem.asBytes(&e.mtime_ns));
    h.update(std.mem.asBytes(&e.ctime_ns));
    h.update(std.mem.asBytes(&e.size));
    return h.final();
}

fn setFuseTime(sec: *u64, nsec: *u32, ms: i64) void {
    const nonneg = @max(ms, 0);
    sec.* = @intCast(@divTrunc(nonneg, 1000));
    nsec.* = @intCast(@mod(nonneg, 1000) * 1_000_000);
}

const clock = @import("util/clock.zig");
const wallMs = clock.wallMs;
const nowMs = clock.nowMs;

fn fuseTimeMs(sec: u64, nsec: u32) ?i64 {
    if (nsec >= std.time.ns_per_s) return null;
    const max_sec: u64 = @intCast(@divTrunc(std.math.maxInt(i64), 1000));
    if (sec > max_sec) return null;
    return @as(i64, @intCast(sec)) * 1000 + @divTrunc(@as(i64, @intCast(nsec)), 1_000_000);
}

// ── notifications ───────────────────────────────────────────────

fn notifyInvalInode(fd: c_int, nodeid: u64) void {
    var hdr = std.mem.zeroes(c.struct_fuse_out_header);
    var out = std.mem.zeroes(c.struct_fuse_notify_inval_inode_out);
    hdr.len = @sizeOf(c.struct_fuse_out_header) + @sizeOf(c.struct_fuse_notify_inval_inode_out);
    hdr.@"error" = c.FUSE_NOTIFY_INVAL_INODE;
    out.ino = nodeid;
    out.off = 0;
    out.len = -1;
    var iov = [_]c.struct_iovec{
        .{ .iov_base = @ptrCast(&hdr), .iov_len = @sizeOf(c.struct_fuse_out_header) },
        .{ .iov_base = @ptrCast(&out), .iov_len = @sizeOf(c.struct_fuse_notify_inval_inode_out) },
    };
    _ = c.writev(fd, &iov, iov.len);
}

fn notifyInvalEntry(fd: c_int, parent: u64, name: []const u8) void {
    var hdr = std.mem.zeroes(c.struct_fuse_out_header);
    var out = std.mem.zeroes(c.struct_fuse_notify_inval_entry_out);
    hdr.len = @intCast(@sizeOf(c.struct_fuse_out_header) + @sizeOf(c.struct_fuse_notify_inval_entry_out) + name.len);
    hdr.@"error" = c.FUSE_NOTIFY_INVAL_ENTRY;
    out.parent = parent;
    out.namelen = @intCast(name.len);
    var iov = [_]c.struct_iovec{
        .{ .iov_base = @ptrCast(&hdr), .iov_len = @sizeOf(c.struct_fuse_out_header) },
        .{ .iov_base = @ptrCast(&out), .iov_len = @sizeOf(c.struct_fuse_notify_inval_entry_out) },
        .{ .iov_base = @ptrCast(@constCast(name.ptr)), .iov_len = name.len },
    };
    _ = c.writev(fd, &iov, iov.len);
}

// ── async invalidation ──────────────────────────────────────────
//
// Reverse invalidations (FUSE_NOTIFY_INVAL_INODE/ENTRY) must NEVER be
// written from the request-serving thread: the kernel side takes folio
// and directory locks that an in-flight request's caller already holds
// (a write() holds the target folio lock while it waits for its WRITE
// reply), so a synchronous notify deadlocks the whole mount. All
// notifications therefore go through a pipe to a dedicated thread.

const INVAL_NAME_MAX = 1024;

fn readFull(fd: c_int, out: []u8) bool {
    var off: usize = 0;
    while (off < out.len) {
        const n = c.read(fd, out.ptr + off, out.len - off);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) return false;
        off += @intCast(n);
    }
    return true;
}

fn notifierMain(rd: c_int, fuse_fd: c_int) void {
    var hdr_buf: [11]u8 = undefined;
    var name_buf: [INVAL_NAME_MAX]u8 = undefined;
    while (readFull(rd, &hdr_buf)) {
        const tag = hdr_buf[0];
        const nodeid = std.mem.readInt(u64, hdr_buf[1..9], .little);
        const namelen = std.mem.readInt(u16, hdr_buf[9..11], .little);
        if (namelen > INVAL_NAME_MAX) break;
        if (namelen > 0 and !readFull(rd, name_buf[0..namelen])) break;
        switch (tag) {
            1 => notifyInvalInode(fuse_fd, nodeid),
            2 => notifyInvalEntry(fuse_fd, nodeid, name_buf[0..namelen]),
            else => break,
        }
    }
    _ = c.close(rd);
}

fn sendInval(m: *Mount, rec: []const u8) void {
    if (m.inval_wr < 0) return;
    while (true) {
        const n = c.write(m.inval_wr, rec.ptr, rec.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        // EAGAIN (pipe full) drops the notification. Our own read cache
        // is invalidated synchronously elsewhere; kernel staleness is
        // bounded by the next open.
        return;
    }
}

fn queueInvalInode(m: *Mount, nodeid: u64) void {
    var rec: [11]u8 = undefined;
    rec[0] = 1;
    std.mem.writeInt(u64, rec[1..9], nodeid, .little);
    std.mem.writeInt(u16, rec[9..11], 0, .little);
    sendInval(m, &rec);
}

fn queueInvalEntry(m: *Mount, parent: u64, name: []const u8) void {
    if (name.len == 0 or name.len > INVAL_NAME_MAX) return;
    var rec: [11 + INVAL_NAME_MAX]u8 = undefined;
    rec[0] = 2;
    std.mem.writeInt(u64, rec[1..9], parent, .little);
    std.mem.writeInt(u16, rec[9..11], @intCast(name.len), .little);
    @memcpy(rec[11..][0..name.len], name);
    sendInval(m, rec[0 .. 11 + name.len]);
}

const CacheRef = struct { entry: *fscache.Entry, regular: bool };

fn cacheEntry(m: *Mount, path: []const u8) fsdrive.Error!CacheRef {
    var arena = std.heap.ArenaAllocator.init(m.allocator);
    defer arena.deinit();
    const attr = try m.fs.statPath(arena.allocator(), path);
    const entry = m.cache.get(path, entryVersion(attr), attr.size) catch return error.OutOfMemory;
    if (entry.pinned and entry.ranges.firstMissing(entry.size) != null) m.queuePin(path);
    return .{ .entry = entry, .regular = std.mem.eql(u8, attr.kind, "file") };
}

fn invalidateCached(m: *Mount, path: []const u8) void {
    if (m.cache.invalidate(path)) m.queuePin(path);
}

fn processDeltas(m: *Mount) void {
    while (m.fs.takeDelta()) |delta_value| {
        var delta = delta_value;
        defer delta.deinit();
        var dir_it = m.dirs.valueIterator();
        while (dir_it.next()) |dh_ptr| {
            const dh = dh_ptr.*;
            if (dh.view_id != delta.view) continue;
            const parent = m.by_path.get(dh.path) orelse 1;
            if (delta.resync or delta.gone) {
                queueInvalInode(m, parent);
                for (m.nodes.items) |maybe_node| {
                    const node = maybe_node orelse continue;
                    const node_parent = std.fs.path.dirname(node.path) orelse continue;
                    if (!std.mem.eql(u8, node_parent, dh.path)) continue;
                    invalidateCached(m, node.path);
                    queueInvalEntry(m, parent, std.fs.path.basename(node.path));
                    if (m.by_path.get(node.path)) |nodeid| queueInvalInode(m, nodeid);
                }
            }
            for (delta.changes) |change| {
                queueInvalEntry(m, parent, change.name);
                var path_buf: [4096]u8 = undefined;
                const full = Mount.joinChild(&path_buf, dh.path, change.name) orelse continue;
                invalidateCached(m, full);
                if (m.by_path.get(full)) |nodeid| queueInvalInode(m, nodeid);
            }
            // READDIR cookies index this handle's snapshot until rewind.
            dh.stale = true;
            break;
        }
    }
}

fn servicePinnedCache(m: *Mount) void {
    if (m.pin_queue.items.len == 0) return;
    const now = nowMs();
    var index: ?usize = null;
    for (m.pin_queue.items, 0..) |pin, i| {
        if (pin.retry.due(now)) {
            index = i;
            break;
        }
    }
    const pin_index = index orelse return;
    const path = m.pin_queue.items[pin_index].path;
    var arena = std.heap.ArenaAllocator.init(m.allocator);
    defer arena.deinit();
    const attr = m.fs.statPath(arena.allocator(), path) catch |err| {
        m.retryQueuedPin(pin_index);
        if (linkGone(err)) m.linkDown(err);
        return;
    };
    const entry = m.cache.get(path, entryVersion(attr), attr.size) catch {
        m.retryQueuedPin(pin_index);
        return;
    };
    if (!entry.pinned) {
        m.removeQueuedPin(pin_index);
        return;
    }
    const off = entry.ranges.firstMissing(entry.size) orelse {
        m.removeQueuedPin(pin_index);
        return;
    };
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(m.allocator);
    const want: u32 = @intCast(@min(entry.size - off, fsdrive.fsserve.MAX_READ));
    _ = m.fs.read(path, off, want, &bytes) catch |err| {
        m.retryQueuedPin(pin_index);
        if (linkGone(err)) m.linkDown(err);
        return;
    };
    if (bytes.items.len == 0) {
        m.retryQueuedPin(pin_index);
        return;
    }
    if (!m.cache.store(entry, off, bytes.items)) {
        m.retryQueuedPin(pin_index);
        return;
    }
    if (entry.ranges.firstMissing(entry.size) == null) m.removeQueuedPin(pin_index);
}

fn pinPollTimeout(m: *const Mount) c_int {
    if (m.pin_queue.items.len == 0) return -1;
    const now = nowMs();
    var delay: i64 = std.math.maxInt(c_int);
    for (m.pin_queue.items) |pin| delay = @min(delay, @max(pin.retry.retry_at_ms - now, 0));
    return @intCast(delay);
}

// ── fusermount3 handshake ───────────────────────────────────────

/// Obtain a mounted /dev/fuse fd via the setuid fusermount3 helper
/// (SCM_RIGHTS over a socketpair; the documented unprivileged path).
pub fn openFuseFd(mountpoint: [*:0]const u8) !c_int {
    var sp: [2]c_int = undefined;
    if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &sp) != 0) return error.SocketFailed;

    var opts_buf: [256:0]u8 = undefined;
    const opts = std.fmt.bufPrintSentinel(&opts_buf, "rootmode=40755,user_id={d},group_id={d},default_permissions,fsname=sketerm,subtype=sketerm", .{
        c.getuid(), c.getgid(),
    }, 0) catch return error.SocketFailed;
    var commfd_buf: [32:0]u8 = undefined;
    const commfd = std.fmt.bufPrintSentinel(&commfd_buf, "{d}", .{sp[1]}, 0) catch return error.SocketFailed;

    const pid = c.fork();
    if (pid < 0) {
        _ = c.close(sp[0]);
        _ = c.close(sp[1]);
        return error.ForkFailed;
    }
    if (pid == 0) {
        _ = c.close(sp[0]);
        _ = c.setenv("_FUSE_COMMFD", commfd.ptr, 1);
        const argv = [_:null]?[*:0]const u8{ "fusermount3", "-o", opts.ptr, "--", mountpoint, null };
        _ = c.execvp("fusermount3", @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    _ = c.close(sp[1]);
    defer _ = c.close(sp[0]);

    // Receive the fd (one data byte + SCM_RIGHTS cmsg).
    var data: [8]u8 = undefined;
    var iov = c.struct_iovec{ .iov_base = &data, .iov_len = data.len };
    var cmsg_buf: [64]u8 align(@alignOf(c.struct_cmsghdr)) = undefined;
    var msg = std.mem.zeroes(c.struct_msghdr);
    msg.msg_iov = @ptrCast(&iov);
    msg.msg_iovlen = 1;
    msg.msg_control = &cmsg_buf;
    msg.msg_controllen = cmsg_buf.len;
    var fd: c_int = -1;
    while (true) {
        const n = c.recvmsg(sp[0], &msg, 0);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) break;
        const cm: *c.struct_cmsghdr = @ptrCast(&cmsg_buf);
        if (cm.cmsg_level == c.SOL_SOCKET and cm.cmsg_type == c.SCM_RIGHTS and
            cm.cmsg_len >= @sizeOf(c.struct_cmsghdr) + @sizeOf(c_int))
        {
            const fd_bytes = cmsg_buf[@sizeOf(c.struct_cmsghdr)..][0..@sizeOf(c_int)];
            fd = std.mem.bytesToValue(c_int, fd_bytes);
        }
        break;
    }
    var st: c_int = 0;
    _ = c.waitpid(pid, &st, 0);
    if (fd < 0) return error.FusermountFailed;
    // An ssh or a daemon started by a later attempt to connect must not hold the mount open when we end.
    _ = c.fcntl(fd, c.F_SETFD, c.FD_CLOEXEC);
    return fd;
}

pub fn unmount(mountpoint: [*:0]const u8) void {
    const pid = c.fork();
    if (pid == 0) {
        const argv = [_:null]?[*:0]const u8{ "fusermount3", "-u", "-z", "--", mountpoint, null };
        _ = c.execvp("fusermount3", @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    if (pid > 0) {
        var st: c_int = 0;
        _ = c.waitpid(pid, &st, 0);
    }
}

// ── the worker ──────────────────────────────────────────────────

/// Silent connections that still hold an unanswered change. With all of them taken the worker waits.
const MAX_LATE = 8;
/// How many connections one request may outlive.
const MAX_ASKED = 3;
/// How long the end of the mount waits for the worker. Only an attempt to connect takes longer.
const END_MS = 2_000;

pub const Options = struct {
    dialer: Dialer,
    /// The remote path the mount shows.
    root: []const u8,
    /// Names the cache of this mount.
    namespace: []const u8,
    /// The mountpoint, absolute and with its links resolved; null: a lazy unmount goes unnoticed.
    point: ?[]const u8 = null,
    limits: Limits = .{},
};

pub const End = enum {
    clean,
    /// The worker is still trying to connect and holds what it uses: the process must exit without cleaning up.
    abandoned,
};

/// Serve FUSE requests until unmount (ENODEV) or a signal.
/// @param conn the first connection; ownership moves.
/// @param fuse_fd stays the caller's.
/// @throws error.GaveUp when the other computer stayed away too long.
pub fn serve(allocator: std.mem.Allocator, conn: muxclient.Conn, fuse_fd: c_int, options: Options) !End {
    if (comptime !is_linux) return error.Unsupported;
    const m = Mount.init(allocator, options.root, options.namespace, fuse_fd, options.limits) catch |err| {
        var unused = conn;
        unused.deinit();
        return err;
    };
    m.dialer = options.dialer;
    m.adopt(conn);
    var abandoned = false;
    defer if (!abandoned) m.deinit();

    var inval_pipe: [2]c_int = undefined;
    if (c.pipe(&inval_pipe) != 0) return error.PipeFailed;
    for (inval_pipe) |fd| _ = c.fcntl(fd, c.F_SETFD, c.FD_CLOEXEC);
    _ = c.fcntl(inval_pipe[1], c.F_SETFL, c.fcntl(inval_pipe[1], c.F_GETFL, @as(c_int, 0)) | c.O_NONBLOCK);
    const notifier = std.Thread.spawn(.{}, notifierMain, .{ inval_pipe[0], fuse_fd }) catch {
        _ = c.close(inval_pipe[0]);
        _ = c.close(inval_pipe[1]);
        return error.ThreadFailed;
    };
    m.inval_wr = inval_pipe[1];
    defer if (!abandoned) {
        m.inval_wr = -1;
        _ = c.close(inval_pipe[1]);
        notifier.join();
    };

    const watch: ?desk_mod.MountWatch = if (options.point) |point| desk_mod.MountWatch.init(allocator, point) else null;
    defer if (watch) |w| w.deinit();
    const worker = std.Thread.spawn(.{}, workerMain, .{m}) catch return error.ThreadFailed;
    g_stop_wake = m.desk.to_front;
    const served = m.desk.run(watch, &g_stop);
    g_stop_wake = null;
    if (m.desk.end(END_MS)) {
        worker.join();
    } else {
        worker.detach();
        abandoned = true;
    }
    if (abandoned) return .abandoned;
    try served;
    return .clean;
}

fn workerMain(m: *Mount) void {
    while (!m.desk.isEnding()) {
        if (!m.up and !m.redial()) break;
        if (m.checked != m.gen) m.recheck() catch continue;
        if (m.desk.take()) |req| {
            execute(m, req);
            m.desk.finish(req);
            if (m.up) processDeltas(m);
        } else rest(m);
    }
    m.desk.worker_ended.store(true, .release);
    m.desk.to_front.signal();
}

/// Nothing to do: watch the connections, and fill the pinned files.
fn rest(m: *Mount) void {
    var fds: [2 + MAX_LATE]c.struct_pollfd = undefined;
    fds[0] = .{ .fd = m.desk.to_worker.read_fd, .events = c.POLLIN, .revents = 0 };
    fds[1] = .{ .fd = m.fs.pollFd(), .events = c.POLLIN, .revents = 0 };
    for (m.late.items, fds[2..][0..m.late.items.len]) |*l, *fd| fd.* = .{ .fd = l.fs.pollFd(), .events = c.POLLIN, .revents = 0 };
    const ready = c.poll(&fds, @intCast(2 + m.late.items.len), pinPollTimeout(m));
    if (ready == 0) return servicePinnedCache(m);
    if (ready < 0) return;
    if (fds[0].revents != 0) desk_mod.drain(m.desk.to_worker);
    if (fds[1].revents != 0) {
        const alive = m.fs.conn.fillAvailable();
        processDeltas(m);
        if (!alive) m.linkDown(error.NotConnected);
    }
    m.reapLate();
}

/// Answer one request, over as many connections as that takes.
fn execute(m: *Mount, req: *Request) void {
    if (req.class == null) return housekeep(m, req);
    while (!m.desk.isEnding()) {
        // Nobody waits any more, so a change that was not made is not made now.
        if (m.desk.isAnswered(req)) return;
        if (!m.up and !m.redial()) return;
        // What an unanswered change did to its file is asked before the file counts as another one.
        if (m.checked != m.gen and req.phase != .sent) m.recheck() catch continue;
        // It may be this very request that ends the daemon each time.
        if (req.asked == MAX_ASKED) return m.deny(req, c.EIO);
        req.asked += 1;
        m.step_ms = nowMs();
        handle(m, req) catch continue;
        return;
    }
}

fn housekeep(m: *Mount, req: *Request) void {
    const hdr = req.head();
    const body = req.body();
    switch (hdr.opcode) {
        c.FUSE_FORGET => {
            const in: *const c.struct_fuse_forget_in = @ptrCast(body.ptr);
            m.forget(hdr.nodeid, in.nlookup);
            // No reply, by protocol.
        },
        c.FUSE_BATCH_FORGET => {
            const in: *const c.struct_fuse_batch_forget_in = @ptrCast(body.ptr);
            const ones: [*]const c.struct_fuse_forget_one = @ptrCast(@alignCast(body.ptr + @sizeOf(c.struct_fuse_batch_forget_in)));
            for (ones[0..in.count]) |one| m.forget(one.nodeid, one.nlookup);
        },
        c.FUSE_RELEASE => {
            const in: *const c.struct_fuse_release_in = @ptrCast(body.ptr);
            m.closeFile(in.fh);
            m.answerBytes(req, "");
        },
        c.FUSE_RELEASEDIR => {
            const in: *const c.struct_fuse_release_in = @ptrCast(body.ptr);
            if (m.dirs.fetchRemove(in.fh)) |kv| {
                dropDir(m, kv.value);
            }
            m.answerBytes(req, "");
        },
        else => {},
    }
}

fn dropDir(m: *Mount, dh: *DirH) void {
    if (dh.live and m.up) m.fs.closeView(dh.view_id) catch |err| if (linkGone(err)) m.linkDown(err);
    m.freeDir(dh);
}

fn handle(m: *Mount, req: *Request) Lost!void {
    const hdr = req.head();
    const body = req.body();
    var arena = std.heap.ArenaAllocator.init(m.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var pbuf: [4096]u8 = undefined;

    switch (hdr.opcode) {
        c.FUSE_GETATTR => {
            const path = m.pathFor(req, hdr.nodeid) orelse return;
            const e = m.fs.statPath(a, path) catch |err| return m.failed(req, err);
            m.note(hdr.nodeid, e);
            if (hdr.nodeid == 1) m.rememberRoot(e);
            replyAttr(m, req, e);
        },
        c.FUSE_LOOKUP => {
            const full = m.childFor(req, &pbuf, hdr.nodeid, std.mem.sliceTo(body, 0)) orelse return;
            return m.replyEntry(req, full);
        },
        c.FUSE_OPENDIR => return serveOpendir(m, req),
        c.FUSE_READDIR => return serveReaddir(m, req),
        c.FUSE_OPEN => return serveOpen(m, req, a),
        c.FUSE_READ => return serveRead(m, req, a),
        c.FUSE_WRITE => return serveWrite(m, req, a),
        c.FUSE_FLUSH => {
            const in: *const c.struct_fuse_flush_in = @ptrCast(body.ptr);
            // What was written before the connection was lost may be gone with the other computer's memory.
            const file = m.files.get(in.fh);
            if (file != null and file.?.lost and file.?.wrote) return m.deny(req, c.EIO);
            m.answerBytes(req, "");
        },
        c.FUSE_FSYNC => {
            const in: *const c.struct_fuse_fsync_in = @ptrCast(body.ptr);
            if (!m.holds(req, in.fh)) return;
            const path = m.pathFor(req, hdr.nodeid) orelse return;
            m.fs.fsync(path) catch |err| return m.failed(req, err);
            if (m.files.getPtr(in.fh)) |file| file.wrote = false;
            m.answerBytes(req, "");
        },
        c.FUSE_ACCESS => {
            const path = m.pathFor(req, hdr.nodeid) orelse return;
            const in: *const c.struct_fuse_access_in = @ptrCast(body.ptr);
            m.fs.access(path, in.mask) catch |err| return m.failed(req, err);
            m.answerBytes(req, "");
        },
        c.FUSE_SETATTR => return serveSetattr(m, req, a),
        c.FUSE_CREATE => return serveCreate(m, req, a),
        c.FUSE_MKDIR => {
            const in: *const c.struct_fuse_mkdir_in = @ptrCast(body.ptr);
            const full = m.childFor(req, &pbuf, hdr.nodeid, std.mem.sliceTo(body[@sizeOf(c.struct_fuse_mkdir_in)..], 0)) orelse return;
            if (req.phase == .sent) {
                const now = try m.look(a, full);
                const verdict = if (now == .unknown) .unsure else outage.judgeMkdir(now.entry());
                // The program may use the folder all the same, and it may be the one we asked for.
                if (verdict == .taken and now.ident().?.dir and !try m.narrow(req, a, full, in.mode, true)) return;
                if (!m.resolve(req, verdict)) return;
            }
            if (req.phase == .fresh) {
                req.wide = !m.takesModes();
                if (!m.begin(req, &.{full})) return;
                if (!try m.settle(req, &.{full}, if (req.wide) m.fs.mkdir(full) else m.fs.mkdirMode(full, in.mode & 0o7777))) return;
                req.phase = .made;
                req.made_gen = m.gen;
            }
            if (!try m.narrow(req, a, full, in.mode, true)) return;
            return m.replyEntry(req, full);
        },
        c.FUSE_SYMLINK => {
            const name = std.mem.sliceTo(body, 0);
            const target = std.mem.sliceTo(body[name.len + 1 ..], 0);
            const full = m.childFor(req, &pbuf, hdr.nodeid, name) orelse return;
            if (req.phase == .sent) {
                const now = try m.look(a, full);
                if (!m.resolve(req, if (now == .unknown) .unsure else outage.judgeSymlink(now.entry(), target))) return;
            }
            if (req.phase == .fresh) {
                if (!m.begin(req, &.{full})) return;
                if (!try m.settle(req, &.{full}, m.fs.symlink(target, full))) return;
                req.phase = .made;
            }
            return m.replyEntry(req, full);
        },
        c.FUSE_UNLINK, c.FUSE_RMDIR => {
            const name = std.mem.sliceTo(body, 0);
            const full = m.childFor(req, &pbuf, hdr.nodeid, name) orelse return;
            const folder = hdr.opcode == c.FUSE_RMDIR;
            if (req.phase == .sent) {
                const now = try m.look(a, full);
                const judged = if (folder) outage.judgeRmdir(req.before, now.ident()) else outage.judgeUnlink(req.before, now.ident());
                if (!m.resolve(req, if (now == .unknown) .unsure else judged)) return;
            }
            if (req.phase == .fresh) {
                req.before = seenAt(m, full);
                if (!m.begin(req, &.{full})) return;
                if (!try m.settle(req, &.{full}, if (folder) m.fs.rmdir(full) else m.fs.unlink(full))) return;
                req.phase = .made;
            }
            m.cache.remove(full);
            m.removeQueuedPins(full);
            queueInvalEntry(m, hdr.nodeid, name);
            m.answerBytes(req, "");
        },
        c.FUSE_RENAME, c.FUSE_RENAME2 => return serveRename(m, req, a),
        c.FUSE_READLINK => {
            const path = m.pathFor(req, hdr.nodeid) orelse return;
            const e = m.fs.statPath(a, path) catch |err| return m.failed(req, err);
            m.answerBytes(req, e.target orelse return m.deny(req, c.EINVAL));
        },
        c.FUSE_STATFS => {
            const path = m.pathFor(req, hdr.nodeid) orelse return;
            const out = spaceOut(m.fs.statFs(path) catch |err| return m.failed(req, err));
            m.desk.rememberSpace(hdr.nodeid, out);
            m.answer(req, out);
        },
        c.FUSE_GETXATTR => {
            const path = m.pathFor(req, hdr.nodeid) orelse return;
            const in: *const c.struct_fuse_getxattr_in = @ptrCast(body.ptr);
            const name = std.mem.sliceTo(body[@sizeOf(c.struct_fuse_getxattr_in)..], 0);
            const cached = cacheEntry(m, path) catch |err| return m.failed(req, err);
            const value: []const u8 = if (std.mem.eql(u8, name, desk_mod.cache_state_xattr))
                fscache.stateName(cached.entry.state())
            else if (std.mem.eql(u8, name, desk_mod.cache_pin_xattr))
                (if (cached.entry.pinned) "1" else "0")
            else if (std.mem.eql(u8, name, desk_mod.cache_evict_xattr))
                "0"
            else
                return m.deny(req, c.ENODATA);
            if (m.desk.claim(req)) desk_mod.replyXattr(m.fuse_fd, hdr.unique, in.size, value);
        },
        c.FUSE_SETXATTR => return serveSetxattr(m, req),
        else => m.deny(req, c.ENOSYS),
    }
}

fn replyAttr(m: *Mount, req: *Request, e: fsdrive.Entry) void {
    var out = std.mem.zeroes(c.struct_fuse_attr_out);
    out.attr_valid = 1;
    m.fillAttr(req.head().nodeid, e, &out.attr);
    m.answer(req, out);
}

fn spaceOut(st: fsdrive.StatFs) c.struct_fuse_statfs_out {
    var out = std.mem.zeroes(c.struct_fuse_statfs_out);
    out.st.bsize = @intCast(st.bsize);
    out.st.frsize = @intCast(st.frsize);
    out.st.namelen = @intCast(st.namemax);
    out.st.blocks = st.blocks;
    out.st.bfree = st.bfree;
    out.st.bavail = st.bavail;
    out.st.files = st.files;
    out.st.ffree = st.ffree;
    return out;
}

/// What the kernel's lookup before a change found at `path`.
fn seenAt(m: *Mount, path: []const u8) ?Ident {
    const held = m.nodeAt(m.by_path.get(path) orelse return null) orelse return null;
    return held.seen;
}

fn serveOpendir(m: *Mount, req: *Request) Lost!void {
    const path = m.pathFor(req, req.head().nodeid) orelse return;
    const view_id = m.newView();
    const dh = m.allocator.create(DirH) catch return m.deny(req, c.ENOMEM);
    dh.* = .{
        .listing = undefined,
        .path = m.allocator.dupe(u8, path) catch {
            m.allocator.destroy(dh);
            return m.deny(req, c.ENOMEM);
        },
        .view_id = view_id,
    };
    dh.listing = m.fs.openView(view_id, path) catch |err| {
        m.allocator.free(dh.path);
        m.allocator.destroy(dh);
        return m.failed(req, err);
    };
    const fh = m.next_fh;
    m.next_fh += 1;
    m.dirs.put(fh, dh) catch {
        dropDir(m, dh);
        return m.deny(req, c.ENOMEM);
    };
    if (!m.desk.claimHandle(req)) {
        _ = m.dirs.remove(fh);
        return dropDir(m, dh);
    }
    var out = std.mem.zeroes(c.struct_fuse_open_out);
    out.fh = fh;
    replyStruct(m.fuse_fd, req.head().unique, out);
}

fn serveReaddir(m: *Mount, req: *Request) Lost!void {
    const in: *const c.struct_fuse_read_in = @ptrCast(req.body().ptr);
    const dh = m.dirs.get(in.fh) orelse return m.deny(req, c.EBADF);
    dh.refresh(&m.fs, in.offset) catch |err| return m.failed(req, err);
    var out_buf: [64 * 1024]u8 align(8) = undefined;
    var w: usize = 0;
    var idx: u64 = in.offset;
    const total: u64 = dh.listing.entries.len + 2; // ".", ".."
    while (idx < total) : (idx += 1) {
        var name: []const u8 = undefined;
        var mode_type: u32 = c.S_IFDIR >> 12;
        var ino: u64 = req.head().nodeid;
        if (idx == 0) {
            name = ".";
        } else if (idx == 1) {
            name = "..";
            ino = 1;
        } else {
            const e = dh.listing.entries[@intCast(idx - 2)];
            name = e.name;
            mode_type = if (std.mem.eql(u8, e.kind, "dir"))
                c.S_IFDIR >> 12
            else if (std.mem.eql(u8, e.kind, "link"))
                c.S_IFLNK >> 12
            else
                c.S_IFREG >> 12;
            ino = idx; // stable-enough synthetic ino for listings
        }
        const rec = @sizeOf(c.struct_fuse_dirent) + name.len;
        const padded = (rec + 7) & ~@as(usize, 7);
        if (w + padded > @min(out_buf.len, in.size)) break;
        const de: *c.struct_fuse_dirent = @ptrCast(@alignCast(out_buf[w..].ptr));
        de.ino = ino;
        de.off = idx + 1;
        de.namelen = @intCast(name.len);
        de.type = mode_type;
        @memcpy(out_buf[w + @sizeOf(c.struct_fuse_dirent) ..][0..name.len], name);
        @memset(out_buf[w + rec .. w + padded], 0);
        w += padded;
    }
    m.answerBytes(req, out_buf[0..w]);
}

/// The kernel then sends no FLUSH, so closing a file that was only read never waits. Linux 5.16; ignored before.
const FOPEN_NOFLUSH: u32 = 1 << 5;

fn openOut(fh: u64, flags: u32) c.struct_fuse_open_out {
    var out = std.mem.zeroes(c.struct_fuse_open_out);
    out.fh = fh;
    if (flags & @as(u32, @intCast(c.O_ACCMODE)) == @as(u32, @intCast(c.O_RDONLY))) out.open_flags = FOPEN_NOFLUSH;
    return out;
}

fn serveOpen(m: *Mount, req: *Request, a: std.mem.Allocator) Lost!void {
    const in: *const c.struct_fuse_open_in = @ptrCast(req.body().ptr);
    const id = req.head().nodeid;
    const path = m.pathFor(req, id) orelse return;
    // The kernel truncates with SETATTR: O_TRUNC comes here only for a client that negotiated it, and we do not.
    if (in.flags & @as(u32, @intCast(c.O_TRUNC)) != 0) return m.deny(req, c.EINVAL);
    const held = m.nodeAt(id).?;
    if (held.seen == null or held.gen != m.gen) {
        const e = m.fs.statPath(a, path) catch |err| return m.failed(req, err);
        m.note(id, e);
    }
    const fh = m.openFile(id) catch return m.deny(req, c.ENOMEM);
    if (!m.desk.claimHandle(req)) return m.closeFile(fh);
    replyStruct(m.fuse_fd, req.head().unique, openOut(fh, in.flags));
}

fn serveRead(m: *Mount, req: *Request, a: std.mem.Allocator) Lost!void {
    const in: *const c.struct_fuse_read_in = @ptrCast(req.body().ptr);
    if (!m.holds(req, in.fh)) return;
    const path = m.pathFor(req, req.head().nodeid) orelse return;
    const attr = m.fs.statPath(a, path) catch |err| return m.failed(req, err);
    m.note(req.head().nodeid, attr);
    const ce = m.cache.get(path, entryVersion(attr), attr.size) catch return m.deny(req, c.ENOMEM);
    if (ce.pinned and ce.ranges.firstMissing(ce.size) != null) m.queuePin(path);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(m.allocator);
    if (m.cache.read(ce, in.offset, in.size, &out)) return m.answerBytes(req, out.items);
    var got: usize = 0;
    // One kernel read may exceed a single fs round trip's cap.
    while (got < in.size) {
        const want: u32 = @intCast(@min(in.size - got, fsdrive.fsserve.MAX_READ));
        const info = m.fs.read(path, in.offset + got, want, &out) catch |err| return m.failed(req, err);
        if (out.items.len == got) break; // EOF
        got = out.items.len;
        if (info.eof) break;
    }
    _ = m.cache.store(ce, in.offset, out.items);
    m.answerBytes(req, out.items);
}

fn serveWrite(m: *Mount, req: *Request, a: std.mem.Allocator) Lost!void {
    const in: *const c.struct_fuse_write_in = @ptrCast(req.body().ptr);
    const id = req.head().nodeid;
    if (!m.holds(req, in.fh)) return;
    const path = m.pathFor(req, id) orelse return;
    const data = req.body()[@sizeOf(c.struct_fuse_write_in)..][0..in.size];
    if (req.phase == .sent) {
        const verdict = try judgeWrite(m, req, a, path, in.offset, data);
        if (verdict == .unsure) m.lose(id);
        if (!m.resolve(req, verdict)) return;
    }
    if (req.phase == .fresh) {
        const file = m.files.getPtr(in.fh);
        if (file) |f| f.wrote = true;
        req.before = m.nodeAt(id).?.seen;
        if (!m.begin(req, &.{path})) return;
        if (!try sendWrite(m, req, a, path, in.offset, data, file != null and file.?.made)) return;
        req.phase = .made;
    }
    var out = std.mem.zeroes(c.struct_fuse_write_out);
    out.size = in.size;
    invalidateCached(m, path);
    queueInvalInode(m, id);
    m.answer(req, out);
}

/// Write, and ask in the same round trip what the file is now: that is what an outage is judged by.
/// @return false when the write was refused, and the program told.
fn sendWrite(m: *Mount, req: *Request, a: std.mem.Allocator, path: []const u8, off: u64, data: []const u8, held: bool) Lost!bool {
    const id = req.head().nodeid;
    // A file that was deleted meanwhile comes back, but only with the permissions it had.
    const flags: fsdrive.WriteFlags = if (m.takesModes()) .{
        .create = true,
        .mode = if (req.before) |seen| seen.mode else 0o600,
        .held = held,
    } else .{};
    const submitted = m.fs.writeSubmit(path, off, data, flags) catch |err| {
        req.phase = .fresh;
        return if (linkGone(err)) m.lost(err) else m.refuse(req, err);
    };
    // The daemon answers in order: when this reply is here, the write's is too.
    if (statBehind(m, a, path)) |e| m.note(id, e) else |err| {
        if (linkGone(err)) return m.lost(err);
        if (m.nodeAt(id)) |node| node.seen = null;
    }
    _ = m.fs.awaitSubmitted(submitted, fsdrive.OP_TIMEOUT_MS) catch |err|
        return if (linkGone(err)) m.lost(err) else m.refuse(req, err);
    return true;
}

/// Stat right after a change that nobody has waited for yet.
fn statBehind(m: *Mount, a: std.mem.Allocator, path: []const u8) fsdrive.Error!fsdrive.Entry {
    return m.fs.statPath(a, path) catch |err| {
        if (err != error.Timeout or !m.fs.usable()) return err;
        try m.waitOut(&.{path});
        return m.fs.statPath(a, path);
    };
}

fn judgeWrite(m: *Mount, req: *Request, a: std.mem.Allocator, path: []const u8, off: u64, data: []const u8) Lost!outage.Verdict {
    const now = (try m.look(a, path)).ident();
    const verdict = outage.judgeWrite(req.before, now, off, data.len, null) orelse blk: {
        var there: std.ArrayList(u8) = .empty;
        defer there.deinit(m.allocator);
        while (there.items.len < data.len) {
            const had = there.items.len;
            const want: u32 = @intCast(@min(data.len - had, fsdrive.fsserve.MAX_READ));
            const info = m.fs.read(path, off + had, want, &there) catch |err|
                return if (linkGone(err)) m.lost(err) else .unsure;
            if (info.eof or there.items.len == had) break;
        }
        const same = std.mem.findDiff(u8, there.items, data) orelse data.len;
        break :blk outage.judgeWrite(req.before, now, off, data.len, .{ .read = there.items.len, .matched = @min(same, there.items.len) }).?;
    };
    if (verdict != .unsure) m.accept(req.head().nodeid, now.?);
    return verdict;
}

fn serveSetattr(m: *Mount, req: *Request, a: std.mem.Allocator) Lost!void {
    const in: *const c.struct_fuse_setattr_in = @ptrCast(req.body().ptr);
    const id = req.head().nodeid;
    if (in.valid & c.FATTR_FH != 0 and !m.holds(req, in.fh)) return;
    const path = m.pathFor(req, id) orelse return;
    const supported = c.FATTR_MODE | c.FATTR_UID | c.FATTR_GID | c.FATTR_SIZE |
        c.FATTR_ATIME | c.FATTR_MTIME | c.FATTR_FH | c.FATTR_ATIME_NOW |
        c.FATTR_MTIME_NOW | c.FATTR_LOCKOWNER | c.FATTR_KILL_SUIDGID;
    if (in.valid & ~@as(u32, @intCast(supported)) != 0) return m.deny(req, c.EOPNOTSUPP);
    const sizes = in.valid & c.FATTR_SIZE != 0;
    if (req.phase == .sent) {
        const now = (try m.look(a, path)).ident();
        const sets_mtime = in.valid & (c.FATTR_MTIME | c.FATTR_MTIME_NOW) != 0;
        const verdict = outage.judgeAttrs(req.before, now, if (sizes) in.size else null, sets_mtime);
        if (verdict == .unsure) m.lose(id) else m.accept(id, now.?);
        if (!m.resolve(req, verdict)) return;
    }
    if (req.phase == .fresh) {
        req.before = m.nodeAt(id).?.seen;
        const paths = [_][]const u8{path};
        if (!m.begin(req, &paths)) return;
        if (sizes) {
            const file = if (in.valid & c.FATTR_FH != 0) m.files.getPtr(in.fh) else null;
            if (file) |f| f.wrote = true;
            const held = file != null and file.?.made and m.takesModes();
            if (!try m.settle(req, &paths, if (held) m.fs.truncateHeld(path, in.size) else m.fs.truncate(path, in.size))) return;
            invalidateCached(m, path);
            queueInvalInode(m, id);
        }
        if (in.valid & c.FATTR_MODE != 0 and !try m.settle(req, &paths, m.fs.chmod(path, in.mode))) return;
        if (in.valid & (c.FATTR_UID | c.FATTR_GID) != 0) {
            const uid: ?u32 = if (in.valid & c.FATTR_UID != 0) in.uid else null;
            const gid: ?u32 = if (in.valid & c.FATTR_GID != 0) in.gid else null;
            if (!try m.settle(req, &paths, m.fs.chown(path, uid, gid))) return;
        }
        if (in.valid & (c.FATTR_ATIME | c.FATTR_MTIME | c.FATTR_ATIME_NOW | c.FATTR_MTIME_NOW) != 0) {
            const now = wallMs();
            const atime: ?i64 = if (in.valid & c.FATTR_ATIME_NOW != 0)
                now
            else if (in.valid & c.FATTR_ATIME != 0)
                fuseTimeMs(in.atime, in.atimensec) orelse return m.deny(req, c.EOVERFLOW)
            else
                null;
            const mtime: ?i64 = if (in.valid & c.FATTR_MTIME_NOW != 0)
                now
            else if (in.valid & c.FATTR_MTIME != 0)
                fuseTimeMs(in.mtime, in.mtimensec) orelse return m.deny(req, c.EOVERFLOW)
            else
                null;
            if (!try m.settle(req, &paths, m.fs.utimens(path, atime, mtime))) return;
        }
        req.phase = .made;
    }
    const e = m.fs.statPath(a, path) catch |err| return m.failed(req, err);
    m.note(id, e);
    replyAttr(m, req, e);
}

fn serveCreate(m: *Mount, req: *Request, a: std.mem.Allocator) Lost!void {
    const in: *const c.struct_fuse_create_in = @ptrCast(req.body().ptr);
    var pbuf: [4096]u8 = undefined;
    const name = std.mem.sliceTo(req.body()[@sizeOf(c.struct_fuse_create_in)..], 0);
    const full = m.childFor(req, &pbuf, req.head().nodeid, name) orelse return;
    const exclusive = in.flags & @as(u32, @intCast(c.O_EXCL)) != 0;
    if (req.phase == .sent) {
        const now = try m.look(a, full);
        if (!m.resolve(req, if (now == .unknown) .unsure else outage.judgeCreate(now.entry(), exclusive))) return;
    }
    if (req.phase == .fresh) {
        req.wide = !m.takesModes();
        if (!m.begin(req, &.{full})) return;
        // A file that another program made since the lookup is emptied only for a program that asks for it.
        const truncate = in.flags & @as(u32, @intCast(c.O_TRUNC)) != 0;
        var made = m.fs.write(full, 0, &.{}, .{
            .create = true,
            .truncate = truncate,
            // An older daemon must say whether it made the file, or somebody else's would be narrowed.
            .exclusive = exclusive or req.wide,
            .mode = if (req.wide) null else in.mode & 0o7777,
        });
        if (made) |_| {} else |err| if (!exclusive and req.wide and err == error.FsOpFailed and errnoOf(err, m.fs.lastErr()) == c.EEXIST) {
            req.wide = false;
            made = m.fs.write(full, 0, &.{}, .{ .truncate = truncate });
        }
        if (!try m.settle(req, &.{full}, unit(made))) return;
        req.phase = .made;
        req.made_gen = m.gen;
    }
    if (!try m.narrow(req, a, full, in.mode, false)) return;
    // entry_out + open_out in one payload.
    const e = m.fs.statPath(a, full) catch |err| return m.failed(req, err);
    const id = m.ensureNode(full) catch return m.deny(req, c.ENOMEM);
    m.note(id, e);
    const fh = m.openFile(id) catch return m.deny(req, c.ENOMEM);
    m.files.getPtr(fh).?.made = true;
    if (!m.desk.claimHandle(req)) {
        m.closeFile(fh);
        return m.forget(id, 0);
    }
    m.nodeAt(id).?.nlookup += 1;
    var pair: extern struct {
        entry: c.struct_fuse_entry_out,
        open: c.struct_fuse_open_out,
    } = undefined;
    pair.entry = std.mem.zeroes(c.struct_fuse_entry_out);
    pair.entry.nodeid = id;
    pair.entry.entry_valid = 1;
    pair.entry.attr_valid = 1;
    m.fillAttr(id, e, &pair.entry.attr);
    pair.open = openOut(fh, in.flags);
    replyStruct(m.fuse_fd, req.head().unique, pair);
}

fn serveRename(m: *Mount, req: *Request, a: std.mem.Allocator) Lost!void {
    const hdr = req.head();
    const body = req.body();
    var newdir: u64 = undefined;
    var names: []const u8 = undefined;
    if (hdr.opcode == c.FUSE_RENAME2) {
        const in: *const c.struct_fuse_rename2_in = @ptrCast(body.ptr);
        if (in.flags != 0) return m.deny(req, c.EOPNOTSUPP);
        newdir = in.newdir;
        names = body[@sizeOf(c.struct_fuse_rename2_in)..];
    } else {
        const in: *const c.struct_fuse_rename_in = @ptrCast(body.ptr);
        newdir = in.newdir;
        names = body[@sizeOf(c.struct_fuse_rename_in)..];
    }
    const old_name = std.mem.sliceTo(names, 0);
    const new_name = std.mem.sliceTo(names[old_name.len + 1 ..], 0);
    var b1: [4096]u8 = undefined;
    var b2: [4096]u8 = undefined;
    const oldp = m.childFor(req, &b1, hdr.nodeid, old_name) orelse return;
    const newp = m.childFor(req, &b2, newdir, new_name) orelse return;
    var renamed = m.prepareRenamePaths(oldp, newp) catch return m.deny(req, c.ENOMEM);
    defer renamed.deinit(m.allocator);

    if (req.phase == .sent) {
        const old_now = try m.look(a, oldp);
        const new_now = try m.look(a, newp);
        const known = old_now != .unknown and new_now != .unknown;
        if (!m.resolve(req, if (known) outage.judgeRename(req.before, old_now.ident(), new_now.ident()) else .unsure)) return;
    }
    if (req.phase == .fresh) {
        req.before = seenAt(m, oldp);
        if (!m.begin(req, &.{ oldp, newp })) return;
        if (!try m.settle(req, &.{ oldp, newp }, m.fs.rename(oldp, newp))) return;
        req.phase = .made;
    }
    const target = (try m.look(a, newp)).entry();
    const kept = std.mem.eql(u8, oldp, newp) or Mount.keptSource((try m.look(a, oldp)).entry(), target);
    queueInvalEntry(m, hdr.nodeid, old_name);
    queueInvalEntry(m, newdir, new_name);
    // Our node ids are per path, so the kernel cannot detect remote
    // hardlink aliases itself; preserve both handles on that no-op.
    if (!kept) {
        m.renameCachedPaths(oldp, newp);
        m.renameDirHandles(oldp, newp);
        renamed.commit(m);
        // The rename itself moved the change time.
        if (target) |e| if (m.by_path.get(newp)) |id| m.accept(id, Ident.of(e));
    }
    m.answerBytes(req, "");
}

fn serveSetxattr(m: *Mount, req: *Request) Lost!void {
    const hdr = req.head();
    const body = req.body();
    const compat_size: usize = @intCast(c.FUSE_COMPAT_SETXATTR_IN_SIZE);
    if (body.len < compat_size + 1) return m.deny(req, c.EINVAL);
    const path = m.pathFor(req, hdr.nodeid) orelse return;
    const in: *const c.struct_fuse_setxattr_in = @ptrCast(body.ptr);
    const after = body[compat_size..];
    const name = std.mem.sliceTo(after, 0);
    const value_start = name.len + 1;
    if (value_start + in.size > after.len) return m.deny(req, c.EINVAL);
    const value = after[value_start..][0..in.size];
    const pins = std.mem.eql(u8, name, desk_mod.cache_pin_xattr);
    if (!pins and !std.mem.eql(u8, name, desk_mod.cache_evict_xattr)) return m.deny(req, c.EOPNOTSUPP);
    const allowed_flags: u32 = @intCast(c.XATTR_CREATE | c.XATTR_REPLACE);
    if (in.flags & ~allowed_flags != 0 or
        in.flags & c.XATTR_CREATE != 0 and in.flags & c.XATTR_REPLACE != 0)
        return m.deny(req, c.EINVAL);
    if (in.flags & c.XATTR_CREATE != 0) return m.deny(req, c.EEXIST);
    const cached = cacheEntry(m, path) catch |err| return m.failed(req, err);
    if (!cached.regular) return m.deny(req, c.EINVAL);
    if (pins) {
        const pinned = std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true");
        if (!pinned and !std.mem.eql(u8, value, "0") and !std.ascii.eqlIgnoreCase(value, "false")) return m.deny(req, c.EINVAL);
        if (!m.cache.setPinned(cached.entry, pinned)) return m.deny(req, c.EIO);
        if (pinned) m.queuePin(path);
    } else {
        if (!std.mem.eql(u8, value, "1")) return m.deny(req, c.EINVAL);
        if (!m.cache.evict(cached.entry)) return m.deny(req, c.EBUSY);
        queueInvalInode(m, hdr.nodeid);
    }
    m.answerBytes(req, "");
}

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
    _ = c.write(2, text.ptr, text.len);
}

// ── CLI entry (`sketerm mount`) ─────────────────────────────────

/// `host` null is the local daemon.
const Spec = struct { host: ?[]const u8, root: []const u8 };

fn parseSpec(spec: []const u8) Spec {
    // `sock:/run/mux.sock:/home` names a socket, whose own path holds the separator.
    const from: usize = if (std.mem.startsWith(u8, spec, "sock:/")) "sock:/".len else 0;
    const cut = if (std.mem.indexOf(u8, spec[from..], ":/")) |i| from + i else spec.len;
    const host = spec[0..cut];
    return .{
        .host = if (host.len == 0 or std.mem.eql(u8, host, "local")) null else host,
        .root = if (cut < spec.len) spec[cut + 1 ..] else "/",
    };
}

/// `sketerm mount <host>[:/path] <mountpoint>`. Foreground; Ctrl-C
/// or `fusermount3 -u <mountpoint>` ends it.
pub fn run(allocator: std.mem.Allocator, args: []const []const u8) u8 {
    if (comptime !is_linux) {
        _ = c.fprintf(platform.stderr(), "sketerm mount: Linux only (FUSE)\n");
        return 1;
    }
    if (args.len < 2) {
        // An explicit --help is a successful request and prints on
        // stdout; a missing operand is an error and stays on stderr.
        const help = @import("util/invocation.zig").helpRequested(args);
        _ = c.fprintf(if (help) platform.stdout() else platform.stderr(), "usage: sketerm mount <host>[:/path] <mountpoint>\n" ++
            "       host 'local' mounts the local daemon's view (testing)\n" ++
            "       getfattr -n user.sketerm.connection <mountpoint>   tells whether it is connected\n");
        return if (help) 0 else 2;
    }
    const spec = parseSpec(args[0]);
    var mp_z: [4096:0]u8 = undefined;
    const mp = std.fmt.bufPrintSentinel(&mp_z, "{s}", .{args[1]}, 0) catch return 2;

    var cfg = @import("config.zig").Config.load(allocator);
    defer cfg.deinit();
    const dialer: Dialer = .{ .host = spec.host, .options = cfg.muxConnectOptions() };
    var conn = dialer.dial(allocator, false) catch |err| {
        if (spec.host == null)
            say("sketerm mount: local daemon unreachable: {s}\n", .{@errorName(err)})
        else
            say("sketerm mount: cannot connect: {s}\n", .{@errorName(err)});
        return 1;
    };

    // Before the mount: afterwards this would ask ourselves.
    var real_buf: [4096]u8 = undefined;
    const real = c.realpath(mp.ptr, &real_buf);
    const fuse_fd = openFuseFd(mp.ptr) catch |err| {
        say("sketerm mount: fusermount3 failed: {s} (is fuse3 installed?)\n", .{@errorName(err)});
        conn.deinit();
        return 1;
    };
    defer _ = c.close(fuse_fd);

    const act = std.posix.Sigaction{
        .handler = .{ .handler = &onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &act, null);
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);

    say("sketerm mount: {s} serving on {s} (Ctrl-C or fusermount3 -u to stop)\n", .{ dialer.host orelse "local", mp });
    const end = serve(allocator, conn, fuse_fd, .{
        .dialer = dialer,
        .root = spec.root,
        .namespace = args[0],
        .point = if (real != null) std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&real_buf)), 0) else null,
    }) catch |err| {
        if (err == error.GaveUp)
            say("sketerm mount: {s} stayed away, so {s} is unmounted\n", .{ dialer.name(), mp })
        else
            say("sketerm mount: serve failed: {s}\n", .{@errorName(err)});
        unmount(mp.ptr);
        return 1;
    };
    if (g_stop.load(.acquire)) unmount(mp.ptr);
    // An attempt to connect still runs on its thread; the mount is gone, so nothing is worth waiting for.
    if (end == .abandoned) c._exit(0);
    return 0;
}

// ── tests (pure bookkeeping; the kernel loop needs /dev/fuse) ───

/// A mount makes its cache folder at once; a test's is not the user's.
const TestCache = struct {
    const TempDir = @import("util/pathz.zig").TempDir;

    dir: TempDir,
    saved: @import("util/env.zig").Saved = .{},

    fn start(self: *TestCache) !void {
        self.* = .{ .dir = TempDir.make("fsmount") orelse return error.SkipZigTest };
        errdefer self.dir.remove();
        try self.saved.override("XDG_CACHE_HOME", self.dir.pathZ());
    }

    fn stop(self: *TestCache) void {
        self.saved.restore();
        self.dir.remove();
    }
};

test "node table: ensure, lookup-count, forget, slot reuse" {
    const t = std.testing;
    if (comptime !is_linux) return error.SkipZigTest;
    var cache: TestCache = undefined;
    try cache.start();
    defer cache.stop();
    const m = try Mount.init(t.allocator, "/root", "test-root", -1, .{});
    defer m.deinit();

    const a = try m.ensureNode("/root/a");
    try t.expectEqual(@as(u64, 2), a);
    try t.expectEqual(a, try m.ensureNode("/root/a")); // stable
    m.nodes.items[@intCast(a - 1)].?.nlookup += 1;

    const b = try m.ensureNode("/root/b");
    try t.expectEqual(@as(u64, 3), b);
    m.nodes.items[@intCast(b - 1)].?.nlookup += 1;

    m.forget(a, 1);
    try t.expect(m.nodes.items[@intCast(a - 1)] == null);
    // Freed slot is reused for the next new path.
    const cid = try m.ensureNode("/root/c");
    try t.expectEqual(a, cid);
}

test "renamePaths rewrites the subtree" {
    const t = std.testing;
    if (comptime !is_linux) return error.SkipZigTest;
    var cache: TestCache = undefined;
    try cache.start();
    defer cache.stop();
    const m = try Mount.init(t.allocator, "/", "test-rename", -1, .{});
    defer m.deinit();
    _ = try m.ensureNode("/old");
    _ = try m.ensureNode("/old/child");
    _ = try m.ensureNode("/oldish"); // prefix but NOT under /old
    var renamed = try m.prepareRenamePaths("/old", "/new");
    defer renamed.deinit(t.allocator);
    renamed.commit(m);
    try t.expect(m.by_path.get("/new") != null);
    try t.expect(m.by_path.get("/new/child") != null);
    try t.expect(m.by_path.get("/oldish") != null);
    try t.expect(m.by_path.get("/old") == null);
}

test "errnoOf maps daemon errno names" {
    const t = std.testing;
    if (comptime !is_linux) return error.SkipZigTest;
    try t.expectEqual(@as(i32, c.ENOENT), errnoOf(error.FsOpFailed, "NOENT"));
    try t.expectEqual(@as(i32, c.EACCES), errnoOf(error.FsOpFailed, "open src: ACCES"));
    try t.expectEqual(@as(i32, c.ELOOP), errnoOf(error.FsOpFailed, "open: LOOP"));
    try t.expectEqual(@as(i32, c.EBUSY), errnoOf(error.FsOpFailed, "remove (BUSY)"));
    try t.expectEqual(@as(i32, c.ENOTSUP), errnoOf(error.FsOpFailed, "copy: NOTSUP"));
    try t.expectEqual(@as(i32, c.EOPNOTSUPP), errnoOf(error.FsOpFailed, "copy: OPNOTSUPP"));
    try t.expectEqual(@as(i32, c.EIO), errnoOf(error.FsOpFailed, "NOTPERMITTED"));
    try t.expectEqual(@as(i32, c.EIO), errnoOf(error.FsOpFailed, "NOENT_suffix"));
    try t.expectEqual(@as(i32, c.EIO), errnoOf(error.FsOpFailed, "SUCCESS"));
    try t.expectEqual(@as(i32, c.EIO), errnoOf(error.FsOpFailed, "weird"));
    try t.expectEqual(@as(i32, c.EIO), errnoOf(error.Timeout, ""));
}

test "a file that is gone is missing, unless the kernel has to look at the name again" {
    const t = std.testing;
    if (comptime !is_linux) return error.SkipZigTest;
    var cache: TestCache = undefined;
    try cache.start();
    defer cache.stop();
    var fds: [2]c_int = undefined;
    if (c.pipe(&fds) != 0) return error.Pipe;
    defer for (fds) |fd| {
        _ = c.close(fd);
    };
    const m = try Mount.init(t.allocator, "/", "test-gone", fds[1], .{});
    defer m.deinit();
    const target = try m.ensureNode("/target");
    _ = try m.ensureNode("/source");
    var renamed = try m.prepareRenamePaths("/source", "/target");
    defer renamed.deinit(t.allocator);
    renamed.commit(m);
    var raw: [@sizeOf(c.struct_fuse_in_header) + @sizeOf(c.struct_fuse_setattr_in)]u8 align(8) = @splat(0);
    const hdr: *c.struct_fuse_in_header = @ptrCast(&raw);
    const attrs: *c.struct_fuse_setattr_in = @ptrCast(@alignCast(raw[@sizeOf(c.struct_fuse_in_header)..].ptr));
    var req: Request = .{ .bytes = &raw, .class = .question, .arrived_ms = 0 };
    // The file was replaced here: its name leads to another one.
    hdr.nodeid = target;
    hdr.opcode = c.FUSE_OPEN;
    try t.expect(m.pathFor(&req, target) == null);
    var out: c.struct_fuse_out_header = undefined;
    try t.expectEqual(@as(isize, @sizeOf(@TypeOf(out))), c.read(fds[0], &out, @sizeOf(@TypeOf(out))));
    try t.expectEqual(@as(i32, -c.ESTALE), out.@"error");

    const file = try m.ensureNode("/file");
    const folder = try m.ensureNode("/folder");
    m.note(file, .{ .name = "file", .kind = "file" });
    m.note(folder, .{ .name = "folder", .kind = "dir" });
    const sized: u32 = c.FATTR_SIZE;
    const Case = struct { op: c_int, valid: u32 = 0, deleted: i32 = c.ENOENT, replaced: i32 = c.ENOENT };
    for ([_]Case{
        .{ .op = c.FUSE_OPEN, .deleted = c.ESTALE, .replaced = c.ESTALE },
        .{ .op = c.FUSE_GETATTR, .deleted = c.ESTALE, .replaced = c.ESTALE },
        .{ .op = c.FUSE_SETATTR, .valid = sized, .deleted = c.ESTALE, .replaced = c.ESTALE },
        .{ .op = c.FUSE_SETATTR, .valid = sized | c.FATTR_FH },
        .{ .op = c.FUSE_SETATTR, .valid = c.FATTR_MODE, .replaced = c.ESTALE },
        // `ln -sf` replaces a link, and a path may lead through it at that moment.
        .{ .op = c.FUSE_READLINK, .replaced = c.ESTALE },
        .{ .op = c.FUSE_READ },
        .{ .op = c.FUSE_WRITE },
        .{ .op = c.FUSE_FSYNC },
    }) |case| {
        hdr.opcode = @intCast(case.op);
        attrs.valid = case.valid;
        hdr.nodeid = file;
        try t.expectEqual(case.deleted, m.missing(&req, .deleted));
        try t.expectEqual(case.replaced, m.missing(&req, .replaced));
        // Whoever walks a tree that is deleted meanwhile goes on after ENOENT only.
        for ([_]u64{ folder, 1 }) |id| {
            hdr.nodeid = id;
            try t.expectEqual(@as(i32, c.ENOENT), m.missing(&req, .deleted));
            try t.expectEqual(@as(i32, c.ENOENT), m.missing(&req, .replaced));
        }
    }
    // With the file open it may be an fstat, which has no name to look up.
    const fh = try m.openFile(file);
    hdr.nodeid = file;
    hdr.opcode = c.FUSE_GETATTR;
    try t.expectEqual(@as(i32, c.ENOENT), m.missing(&req, .deleted));
    m.closeFile(fh);

    m.fs.setErr("NOENT");
    try t.expectEqual(@as(i32, c.ESTALE), m.refusal(&req, error.FsOpFailed));
    m.fs.setErr("ACCES");
    try t.expectEqual(@as(i32, c.EACCES), m.refusal(&req, error.FsOpFailed));
}

test "rename-over preserves the replacement node and its owned key after forget" {
    const t = std.testing;
    if (comptime !is_linux) return error.SkipZigTest;
    var cache: TestCache = undefined;
    try cache.start();
    defer cache.stop();
    const m = try Mount.init(t.allocator, "/", "test-rename-over", -1, .{});
    defer m.deinit();
    const target = try m.ensureNode("/target");
    const target_child = try m.ensureNode("/target/old-child");
    const source = try m.ensureNode("/source");
    const source_child = try m.ensureNode("/source/new-child");
    m.nodes.items[@intCast(target - 1)].?.nlookup = 2;
    m.nodes.items[@intCast(source - 1)].?.nlookup = 1;
    var renamed = try m.prepareRenamePaths("/source", "/target");
    defer renamed.deinit(t.allocator);
    renamed.commit(m);
    try t.expectEqual(source, m.by_path.get("/target").?);
    try t.expectEqual(source_child, m.by_path.get("/target/new-child").?);
    try t.expect(m.by_path.get("/target/old-child") == null);
    try t.expect(m.pathOf(target) == null);
    try t.expect(m.pathOf(target_child) == null);
    try t.expect(m.by_path.getEntry("/target").?.key_ptr.ptr == m.nodes.items[@intCast(source - 1)].?.path.ptr);
    m.forget(target, 1);
    try t.expectEqual(@as(u64, 1), m.nodes.items[@intCast(target - 1)].?.nlookup);
    m.forget(target, 1);
    m.forget(target_child, 1);
    try t.expectEqual(source, try m.ensureNode("/target"));
    try t.expectEqualStrings("/target", m.pathOf(source).?);
    const recreated = try m.ensureNode("/target/old-child");
    try t.expectEqualStrings("/target/old-child", m.pathOf(recreated).?);
}

test "rename preparation leaves every old mapping intact on allocation failure" {
    if (comptime !is_linux) return error.SkipZigTest;
    var cache: TestCache = undefined;
    try cache.start();
    defer cache.stop();
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            const t = std.testing;
            const m = try Mount.init(t.allocator, "/", "test-rename-oom", -1, .{});
            defer m.deinit();
            const source = try m.ensureNode("/source");
            const child = try m.ensureNode("/source/child");
            const target = try m.ensureNode("/target");
            m.allocator = allocator;
            defer m.allocator = t.allocator;
            var renamed = m.prepareRenamePaths("/source", "/target") catch |err| {
                try t.expectEqual(source, m.by_path.get("/source").?);
                try t.expectEqual(child, m.by_path.get("/source/child").?);
                try t.expectEqual(target, m.by_path.get("/target").?);
                try t.expectEqualStrings("/source", m.pathOf(source).?);
                return err;
            };
            defer renamed.deinit(allocator);
            renamed.commit(m);
            try t.expectEqual(source, m.by_path.get("/target").?);
            try t.expectEqual(child, m.by_path.get("/target/child").?);
        }
    }.run, .{});
}

test "directory snapshots survive changes until rewind and failed refresh keeps the snapshot" {
    const t = std.testing;
    const Reader = struct {
        calls: usize = 0,
        views: usize = 0,
        fail: bool = false,

        fn openView(self: *@This(), _: u32, path: []const u8) fsdrive.Error!fsdrive.Listing {
            self.views += 1;
            return self.list(path);
        }

        fn list(self: *@This(), path: []const u8) fsdrive.Error!fsdrive.Listing {
            self.calls += 1;
            if (self.fail) return error.NotConnected;
            var listing: fsdrive.Listing = .{ .arena = std.heap.ArenaAllocator.init(t.allocator) };
            errdefer listing.deinit();
            listing.path = try listing.arena.allocator().dupe(u8, path);
            listing.entries = try listing.arena.allocator().alloc(fsdrive.Entry, 1);
            listing.entries[0] = .{ .name = "new", .kind = "file" };
            return listing;
        }
    };
    var reader: Reader = .{};
    var old_entries = [_]fsdrive.Entry{.{ .name = "old", .kind = "file" }};
    var path = "/dir".*;
    var dh: DirH = .{
        .listing = .{ .arena = std.heap.ArenaAllocator.init(t.allocator), .entries = &old_entries },
        .path = &path,
        .view_id = 1,
        .stale = true,
    };
    defer dh.listing.deinit();
    try dh.refresh(&reader, 3);
    try t.expectEqual(@as(usize, 0), reader.calls);
    try t.expectEqualStrings("old", dh.listing.entries[0].name);
    reader.fail = true;
    try t.expectError(error.NotConnected, dh.refresh(&reader, 0));
    try t.expect(dh.stale);
    try t.expectEqualStrings("old", dh.listing.entries[0].name);
    reader.fail = false;
    try dh.refresh(&reader, 0);
    try t.expect(!dh.stale);
    try t.expectEqualStrings("new", dh.listing.entries[0].name);
    try dh.refresh(&reader, 0);
    try t.expectEqual(@as(usize, 2), reader.calls);
    // A new daemon knows nothing of the view: the next listing subscribes again.
    try t.expectEqual(@as(usize, 0), reader.views);
    dh.stale = true;
    dh.live = false;
    try dh.refresh(&reader, 0);
    try t.expectEqual(@as(usize, 1), reader.views);
    try t.expect(dh.live and !dh.stale);
}

test "successful hardlink rename preserves both live node handles" {
    const t = std.testing;
    var source: fsdrive.Entry = .{ .name = "source", .kind = "file", .dev = 7, .ino = 42 };
    var target: fsdrive.Entry = .{ .name = "target", .kind = "file", .dev = 7, .ino = 42 };
    try t.expect(Mount.keptSource(source, target));
    target.dev += 1;
    try t.expect(!Mount.keptSource(source, target));
    target.dev = source.dev;
    source.ino = 0;
    target.ino = 0;
    try t.expect(!Mount.keptSource(source, target));
    try t.expect(!Mount.keptSource(null, target));
}

test "a mount names a computer, the local daemon or a socket" {
    const t = std.testing;
    for ([_]struct { []const u8, ?[]const u8, []const u8 }{
        .{ "local", null, "/" },
        .{ "local:/srv", null, "/srv" },
        .{ "me@box", "me@box", "/" },
        .{ "me@box:/", "me@box", "/" },
        .{ "ssh:box:/home/me", "ssh:box", "/home/me" },
        .{ "sock:/run/a/mux.sock", "sock:/run/a/mux.sock", "/" },
        .{ "sock:/run/a/mux.sock:/home/me", "sock:/run/a/mux.sock", "/home/me" },
    }) |case| {
        const spec = parseSpec(case[0]);
        if (case[1]) |host| try t.expectEqualStrings(host, spec.host.?) else try t.expect(spec.host == null);
        try t.expectEqualStrings(case[2], spec.root);
    }
}

test "after an outage an open file is the same one, or lost, and its path free for the next" {
    const t = std.testing;
    if (comptime !is_linux) return error.SkipZigTest;
    var cache: TestCache = undefined;
    try cache.start();
    defer cache.stop();
    const m = try Mount.init(t.allocator, "/", "test-outage", -1, .{});
    defer m.deinit();
    m.gen = 1;
    const was: fsdrive.Entry = .{ .name = "a", .kind = "file", .dev = 7, .ino = 42, .size = 5, .ctime_ms = 9 };
    const same = try m.ensureNode("/same");
    const other = try m.ensureNode("/other");
    const closed = try m.ensureNode("/closed");
    for ([_]u64{ same, other, closed }) |id| m.note(id, was);
    const kept = try m.openFile(same);
    const lost = try m.openFile(other);

    m.gen = 2;
    var now = was;
    m.note(same, now);
    now.ino = 43;
    m.note(other, now);
    m.note(closed, now);
    try t.expect(!m.files.get(kept).?.lost);
    try t.expectEqual(same, m.by_path.get("/same").?);
    try t.expect(m.files.get(lost).?.lost);
    try t.expect(m.pathOf(other) == null and m.nodeAt(other).?.stale);
    // The program that opens the path again gets the new file under a node of its own.
    const again = try m.ensureNode("/other");
    try t.expect(again != other);
    // Nobody had this one open, so another file there is no loss.
    try t.expectEqual(closed, m.by_path.get("/closed").?);
    // A change on the connection itself is what we or others did while everybody watched.
    now.size = 6;
    m.note(same, now);
    try t.expect(!m.files.get(kept).?.lost);
    m.closeFile(kept);
    m.closeFile(lost);
    try t.expectEqual(@as(u32, 0), m.nodeAt(same).?.opens);
}
