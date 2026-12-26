//! Client-mediated cross-host file transfer: the client reads from the SOURCE host's
//! daemon (fs_op read → fs_data) and writes to the DESTINATION host's
//! daemon (fs_write), so two hosts that cannot see each other still
//! transfer through the client. Single files and whole trees.
//!
//! Resume model mirrors fsjob: data lands in `<dst>.skpart` and is
//! renamed into place only when complete, so the staged partial IS
//! the journal. A resumed file continues from the partial's size.
//!
//! Verification is both-ends: the client hashes every byte it
//! forwards (SHA-256) and compares against a daemon-side hash job on
//! the final destination file. A resumed file (where the client never
//! saw the partial's bytes) falls back to hash jobs on BOTH ends.
//! Mismatch = destination deleted + honest failure, never silence.
//!
//! Pure state machine over two caller-owned Conns: the caller pumps
//! both sockets and offers every frame via feed(); no thread, no GTK,
//! no blocking wait lives here (the no-hang invariant is the
//! caller's poll loop). Every send QUEUES (queueFrame/queueJson) —
//! the caller must also flush each Conn's wbuf when its fd turns
//! writable (POLLOUT watch or pump tick), or a chunk that outgrew
//! the socket buffer stalls the transfer.

const std = @import("std");
const c = @import("../c.zig").c;
const client = @import("../mux/client.zig");
const wire = @import("../mux/wire.zig");
const fsserve = @import("../mux/fsserve.zig");
const fsjob = @import("../mux/fsjob.zig");
const errorPhrase = @import("../filebrowser/format.zig").errorPhrase;

const Sha256 = std.crypto.hash.sha2.Sha256;

fn queueErrorIsTransport(err: anyerror) bool {
    return err == error.WriteFailed;
}

/// Fail `self` after a queue attempt on `side`, shared by Transfer and Xfer.
///
/// A transport error is marked transient so the client may retry it; any
/// other error names itself, because it is a bug rather than a lost link.
fn failQueue(self: anytype, side: Side, err: anyerror) void {
    if (queueErrorIsTransport(err)) return self.failTransport(switch (side) {
        .src => "source connection lost",
        .dst => "destination connection lost",
    });
    const who: []const u8 = switch (side) {
        .src => "source",
        .dst => "destination",
    };
    self.failFmt("{s} request setup failed: {s}", .{ who, @errorName(err) });
}

/// Read/write chunk size. Under fsserve.MAX_READ and comfortably
/// inside one wire frame with the fs_write header.
pub const CHUNK: u32 = 1 << 20;

pub const Side = enum { src, dst };

const Reply = struct {
    req: u32 = 0,
    ok: bool = false,
    @"error": []const u8 = "",
    entries: []fsserve.Entry = &.{},
    more: bool = false,
    truncated: bool = false,
    entry: ?fsserve.Entry = null,
    size: u64 = 0,
    eof: bool = false,
    written: u64 = 0,
    job: u64 = 0,
};

const JobEv = struct {
    job: u64 = 0,
    ev: []const u8 = "",
    hash: []const u8 = "",
    message: []const u8 = "",
};

fn parseReply(arena: std.mem.Allocator, payload: []const u8) ?Reply {
    return std.json.parseFromSliceLeaky(Reply, arena, payload, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch null;
}

/// One file moving between hosts. Owned by Xfer (or used standalone).
pub const Transfer = struct {
    allocator: std.mem.Allocator,
    src: *client.Conn,
    dst: *client.Conn,
    /// Shared request-nonce counter (the owner may multiplex other
    /// fs traffic on the same connections).
    next_req: *u32,
    src_path: []u8,
    dst_path: []u8,
    staged: []u8,
    resumable: bool,
    /// The final destination name must still be absent at install.
    no_replace: bool = false,
    /// Tree-resume semantics: a destination that already exists with
    /// the source's size is skipped without hashing (fsjob parity).
    skip_if_same_size: bool = false,

    state: State = .idle,
    size: u64 = 0,
    /// The source's permissions.
    mode: u32 = 0o600,
    off: u64 = 0,
    resumed_from: u64 = 0,
    chunk: std.ArrayList(u8) = .empty,
    req_src: u32 = 0,
    req_dst: u32 = 0,
    hasher: Sha256 = Sha256.init(.{}),
    /// Hash job bookkeeping for the verify phase.
    job_src: u64 = 0,
    job_dst: u64 = 0,
    hash_src: [64]u8 = undefined,
    have_hash_src: bool = false,
    hash_dst: [64]u8 = undefined,
    have_hash_dst: bool = false,
    /// Same-size tree entries are hash-verified before being skipped.
    verifying_skip: bool = false,
    /// Making the staged file for a daemon that cannot make it private.
    making: bool = false,
    /// A corrupt resumed partial is discarded and copied once from zero.
    verify_retried: bool = false,
    /// User-held. Honored at the chunk boundary in `requestRead`, the
    /// only point where nothing is in flight: the staged partial and
    /// `off` are then a consistent checkpoint that the ordinary resume
    /// path (stat the `.skpart`, continue, hash-verify) picks up, in
    /// this session or after a restart.
    paused: bool = false,
    err_buf: [192]u8 = undefined,
    err_len: usize = 0,
    transient_failure: bool = false,

    pub const State = enum {
        idle,
        stat_src,
        stat_final,
        stat_staged,
        /// Making the staged file private, before anything is in it.
        narrow,
        paused,
        read,
        write,
        /// Giving it the source's permissions, now that it is whole.
        rights,
        rename,
        hash_start_dst,
        hash_start_src,
        hash_wait,
        cleanup_fail,
        done,
        skipped,
        failed,
        canceled,
    };

    pub fn init(
        allocator: std.mem.Allocator,
        src: *client.Conn,
        dst: *client.Conn,
        next_req: *u32,
        src_path: []const u8,
        dst_path: []const u8,
        resumable: bool,
    ) !*Transfer {
        const self = try allocator.create(Transfer);
        errdefer allocator.destroy(self);
        const sp = try allocator.dupe(u8, src_path);
        errdefer allocator.free(sp);
        const dp = try allocator.dupe(u8, dst_path);
        errdefer allocator.free(dp);
        const st = try std.fmt.allocPrint(allocator, "{s}" ++ fsjob.PART_SUFFIX, .{dst_path});
        self.* = .{
            .allocator = allocator,
            .src = src,
            .dst = dst,
            .next_req = next_req,
            .src_path = sp,
            .dst_path = dp,
            .staged = st,
            .resumable = resumable,
        };
        return self;
    }

    pub fn deinit(self: *Transfer) void {
        self.chunk.deinit(self.allocator);
        self.allocator.free(self.src_path);
        self.allocator.free(self.dst_path);
        self.allocator.free(self.staged);
        self.allocator.destroy(self);
    }

    pub fn errMsg(self: *const Transfer) []const u8 {
        return self.err_buf[0..self.err_len];
    }

    pub fn isTerminal(self: *const Transfer) bool {
        return switch (self.state) {
            .done, .skipped, .failed, .canceled => true,
            else => false,
        };
    }

    pub fn ok(self: *const Transfer) bool {
        return self.state == .done or self.state == .skipped;
    }

    fn nr(self: *Transfer) u32 {
        const r = self.next_req.*;
        self.next_req.* +%= 1;
        if (self.next_req.* == 0) self.next_req.* = 1;
        return r;
    }

    fn fail(self: *Transfer, msg: []const u8) void {
        const n = @min(msg.len, self.err_buf.len);
        @memcpy(self.err_buf[0..n], msg[0..n]);
        self.err_len = n;
        self.state = .failed;
    }

    fn failTransport(self: *Transfer, msg: []const u8) void {
        self.transient_failure = true;
        self.fail(msg);
    }

    fn failFmt(self: *Transfer, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.bufPrint(&self.err_buf, fmt, args) catch fmt;
        self.err_len = msg.len;
        self.state = .failed;
    }

    fn sendSrcOp(self: *Transfer, args: anytype) bool {
        self.src.queueJson(.fs_op, args) catch |err| {
            failQueue(self, .src, err);
            return false;
        };
        return true;
    }

    fn sendDstOp(self: *Transfer, args: anytype) bool {
        self.dst.queueJson(.fs_op, args) catch |err| {
            failQueue(self, .dst, err);
            return false;
        };
        return true;
    }

    pub fn start(self: *Transfer) void {
        self.req_src = self.nr();
        self.state = .stat_src;
        _ = self.sendSrcOp(.{ .req = self.req_src, .op = "stat", .path = self.src_path });
    }

    /// Best-effort cancel: drops the staged partial only when resume
    /// is off (a resumable partial is worth keeping for later).
    pub fn cancel(self: *Transfer) void {
        if (self.isTerminal()) return;
        const staging = switch (self.state) {
            .narrow, .read, .write, .rights, .rename => true,
            else => false,
        };
        if (!self.resumable and staging) {
            _ = self.sendDstOp(.{ .req = self.nr(), .op = "delete", .path = self.staged });
        }
        self.state = .canceled;
    }

    /// Offer a frame that arrived on `side`'s connection. Returns
    /// true when the frame belonged to this transfer.
    pub fn feed(self: *Transfer, side: Side, ftype: wire.FrameType, payload: []const u8) bool {
        if (self.isTerminal()) return false;
        switch (ftype) {
            .fs_data => {
                if (side != .src or payload.len < 12) return false;
                if (std.mem.readInt(u32, payload[0..4], .little) != self.req_src) return false;
                if (self.state == .read)
                    self.chunk.appendSlice(self.allocator, payload[12..]) catch self.fail("out of memory");
                return true;
            },
            .fs_reply => {
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                const rep = parseReply(arena.allocator(), payload) orelse return false;
                const mine = (side == .src and rep.req == self.req_src and self.req_src != 0) or
                    (side == .dst and rep.req == self.req_dst and self.req_dst != 0);
                if (!mine) return false;
                self.onReply(side, rep);
                return true;
            },
            .fs_job => {
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                const ev = std.json.parseFromSliceLeaky(JobEv, arena.allocator(), payload, .{
                    .ignore_unknown_fields = true,
                    .allocate = .alloc_always,
                }) catch return false;
                const mine = (side == .src and ev.job == self.job_src and self.job_src != 0) or
                    (side == .dst and ev.job == self.job_dst and self.job_dst != 0);
                if (!mine) return false;
                self.onJobEvent(side, ev);
                return true;
            },
            else => return false,
        }
    }

    fn onReply(self: *Transfer, side: Side, rep: Reply) void {
        switch (self.state) {
            .stat_src => {
                if (!rep.ok) return self.failFmt("source: {s}", .{errorPhrase(rep.@"error")});
                const e = rep.entry orelse return self.fail("source: bad stat reply");
                if (!std.mem.eql(u8, e.kind, "file"))
                    return self.fail("source is not a regular file");
                self.size = e.size;
                self.mode = e.mode_alone orelse e.mode;
                if (self.skip_if_same_size) {
                    self.req_dst = self.nr();
                    self.state = .stat_final;
                    _ = self.sendDstOp(.{ .req = self.req_dst, .op = "stat", .path = self.dst_path });
                    return;
                }
                self.afterFinalStat();
            },
            .stat_final => {
                if (rep.ok) {
                    if (rep.entry) |e| {
                        if (std.mem.eql(u8, e.kind, "file") and e.size == self.size) {
                            self.verifying_skip = true;
                            self.req_dst = self.nr();
                            self.state = .hash_start_dst;
                            _ = self.sendDstOp(.{ .req = self.req_dst, .op = "hash", .path = self.dst_path });
                            return;
                        }
                    }
                }
                self.afterFinalStat();
            },
            .stat_staged => {
                if (rep.ok) {
                    if (rep.entry) |e| {
                        if (self.resumable and std.mem.eql(u8, e.kind, "file") and e.size <= self.size) {
                            self.off = e.size;
                            self.resumed_from = e.size;
                        }
                    }
                    self.narrow();
                } else if (self.dst.caps.fs_create_mode) {
                    self.beginData();
                } else {
                    // Its daemon makes a file only as any other, so an empty one first.
                    self.req_dst = self.nr();
                    self.state = .narrow;
                    self.making = true;
                    self.sendWriteFrame(&.{}) catch |err| return failQueue(self, .dst, err);
                }
            },
            .narrow => {
                if (self.making) {
                    self.making = false;
                    if (!rep.ok) return self.failFmt("write: {s}", .{errorPhrase(rep.@"error")});
                    return self.narrow();
                }
                self.beginData();
            },
            .read => {
                if (side != .src) return;
                if (!rep.ok) return self.failFmt("read: {s}", .{errorPhrase(rep.@"error")});
                if (self.chunk.items.len == 0 and self.off < self.size)
                    return self.fail("source shrank during copy");
                self.hasher.update(self.chunk.items);
                self.sendChunk();
            },
            .write => {
                if (side != .dst) return;
                if (!rep.ok) return self.failFmt("write: {s}", .{errorPhrase(rep.@"error")});
                self.off += self.chunk.items.len;
                self.chunk.clearRetainingCapacity();
                if (self.off >= self.size) {
                    self.req_dst = self.nr();
                    self.state = .rights;
                    _ = self.sendDstOp(.{ .req = self.req_dst, .op = "chmod", .path = self.staged, .mode = self.mode, .exact = true });
                    return;
                }
                self.requestRead();
            },
            .rights => {
                // Refused, it stays its owner's alone, or the disk has none.
                self.req_dst = self.nr();
                self.state = .rename;
                _ = self.sendDstOp(.{
                    .req = self.req_dst,
                    .op = "rename",
                    .path = self.staged,
                    .to = self.dst_path,
                    .no_replace = self.no_replace,
                });
            },
            .rename => {
                if (!rep.ok) {
                    if (self.no_replace and std.mem.indexOf(u8, rep.@"error", "EXIST") != null)
                        self.dst.queueJson(.fs_op, .{ .req = self.nr(), .op = "delete", .path = self.staged }) catch {};
                    return self.failFmt("finalize: {s}", .{errorPhrase(rep.@"error")});
                }
                self.req_dst = self.nr();
                self.state = .hash_start_dst;
                _ = self.sendDstOp(.{ .req = self.req_dst, .op = "hash", .path = self.dst_path });
            },
            .hash_start_dst => {
                if (!rep.ok or rep.job == 0) return self.failFmt("verify: {s}", .{errorPhrase(rep.@"error")});
                self.job_dst = rep.job;
                if (self.resumed_from > 0 or self.verifying_skip) {
                    // The client never saw the partial's bytes — hash
                    // the source daemon-side instead of locally.
                    self.req_src = self.nr();
                    self.state = .hash_start_src;
                    _ = self.sendSrcOp(.{ .req = self.req_src, .op = "hash", .path = self.src_path });
                    return;
                }
                var out: [32]u8 = undefined;
                self.hasher.final(&out);
                const hex = std.fmt.bytesToHex(out, .lower);
                @memcpy(&self.hash_src, &hex);
                self.have_hash_src = true;
                self.state = .hash_wait;
            },
            .hash_start_src => {
                if (!rep.ok or rep.job == 0) return self.failFmt("verify: {s}", .{errorPhrase(rep.@"error")});
                self.job_src = rep.job;
                self.state = .hash_wait;
            },
            .cleanup_fail => {
                if (self.resumed_from > 0 and !self.verify_retried) {
                    self.verify_retried = true;
                    self.resumed_from = 0;
                    self.off = 0;
                    self.job_src = 0;
                    self.job_dst = 0;
                    self.have_hash_src = false;
                    self.have_hash_dst = false;
                    self.hasher = Sha256.init(.{});
                    self.beginData();
                } else {
                    self.fail("verify failed: content hash mismatch");
                }
            },
            else => {},
        }
    }

    fn onJobEvent(self: *Transfer, side: Side, ev: JobEv) void {
        if (std.mem.eql(u8, ev.ev, "progress")) return;
        const done_ok = std.mem.eql(u8, ev.ev, "done") and ev.hash.len == 64;
        if (!done_ok) {
            if (std.mem.eql(u8, ev.ev, "done")) return; // ignore stray
            return self.failFmt("verify job failed: {s}", .{ev.message});
        }
        switch (side) {
            .src => {
                @memcpy(&self.hash_src, ev.hash[0..64]);
                self.have_hash_src = true;
            },
            .dst => {
                @memcpy(&self.hash_dst, ev.hash[0..64]);
                self.have_hash_dst = true;
            },
        }
        if (self.state != .hash_wait or !self.have_hash_src or !self.have_hash_dst) return;
        if (std.mem.eql(u8, &self.hash_src, &self.hash_dst)) {
            self.state = if (self.verifying_skip) .skipped else .done;
            if (self.verifying_skip) self.off = self.size;
            return;
        }
        if (self.verifying_skip) {
            self.verifying_skip = false;
            self.job_src = 0;
            self.job_dst = 0;
            self.have_hash_src = false;
            self.have_hash_dst = false;
            self.afterFinalStat();
            return;
        }
        // Never leave a corrupt file wearing the final name.
        self.req_dst = self.nr();
        self.state = .cleanup_fail;
        _ = self.sendDstOp(.{ .req = self.req_dst, .op = "delete", .path = self.dst_path });
    }

    fn afterFinalStat(self: *Transfer) void {
        self.req_dst = self.nr();
        self.state = .stat_staged;
        _ = self.sendDstOp(.{ .req = self.req_dst, .op = "stat", .path = self.staged });
    }

    fn narrow(self: *Transfer) void {
        self.req_dst = self.nr();
        self.state = .narrow;
        _ = self.sendDstOp(.{ .req = self.req_dst, .op = "chmod", .path = self.staged, .mode = @as(u32, 0o600) });
    }

    fn beginData(self: *Transfer) void {
        if (self.off >= self.size) {
            // Empty file, or a staged partial that already holds every
            // byte: (re)create/complete the staged file, then rename.
            self.req_dst = self.nr();
            self.state = .write;
            self.chunk.clearRetainingCapacity();
            self.sendWriteFrame(&.{}) catch |err| return failQueue(self, .dst, err);
            return;
        }
        self.requestRead();
    }

    /// Hold this transfer at the next chunk boundary. At most one
    /// already-requested chunk still lands.
    pub fn pause(self: *Transfer) void {
        if (self.isTerminal()) return;
        self.paused = true;
    }

    /// Continue a held transfer from its staged partial.
    pub fn unpause(self: *Transfer) void {
        if (!self.paused) return;
        self.paused = false;
        if (self.state == .paused) self.requestRead();
    }

    fn requestRead(self: *Transfer) void {
        if (self.paused) {
            // Nothing is in flight here: the staged partial holds
            // exactly `off` bytes and no reply is owed.
            self.state = .paused;
            return;
        }
        self.req_src = self.nr();
        self.state = .read;
        const want: u32 = @intCast(@min(@as(u64, CHUNK), self.size - self.off));
        _ = self.sendSrcOp(.{
            .req = self.req_src,
            .op = "read",
            .path = self.src_path,
            .off = self.off,
            .len = want,
        });
    }

    fn sendChunk(self: *Transfer) void {
        self.req_dst = self.nr();
        self.state = .write;
        self.sendWriteFrame(self.chunk.items) catch |err| return failQueue(self, .dst, err);
    }

    fn sendWriteFrame(self: *Transfer, data: []const u8) !void {
        if (self.staged.len > std.math.maxInt(u16)) return error.PathTooLong;
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.allocator);
        var hdr: [15]u8 = undefined;
        std.mem.writeInt(u32, hdr[0..4], self.req_dst, .little);
        std.mem.writeInt(u64, hdr[4..12], self.off, .little);
        // create always; truncate only on a from-scratch first chunk
        // (a resumed partial must keep its bytes).
        hdr[12] = if (self.off == 0 and self.resumed_from == 0) 0b011 else 0b001;
        const private = self.dst.caps.fs_create_mode;
        if (private) hdr[12] |= 0b10000;
        std.mem.writeInt(u16, hdr[13..15], @intCast(self.staged.len), .little);
        try payload.appendSlice(self.allocator, &hdr);
        try payload.appendSlice(self.allocator, self.staged);
        if (private) try payload.appendSlice(self.allocator, &std.mem.toBytes(std.mem.nativeToLittle(u32, 0o600)));
        try payload.appendSlice(self.allocator, data);
        try self.dst.queueFrame(.fs_write, payload.items);
    }
};

/// A whole (host,path) → (host,path) operation: one file OR a tree.
/// Walks the source (rich listings), recreates directories and
/// symlinks, then streams files one at a time through Transfer.
pub const Xfer = struct {
    allocator: std.mem.Allocator,
    src: *client.Conn,
    dst: *client.Conn,
    next_req: *u32,
    src_root: []u8,
    dst_root: []u8,
    resumable: bool,
    /// The top-level destination must be created atomically as absent.
    no_replace: bool = false,

    state: State = .idle,
    /// Relative dir paths ("" = root) still to list during the walk.
    walk_queue: std.ArrayList([]u8) = .empty,
    /// All discovered relative dir paths, walk order (parents first).
    dirs: std.ArrayList(Dir) = .empty,
    files: std.ArrayList(Item) = .empty,
    links: std.ArrayList(Link) = .empty,
    list_req: u32 = 0,
    /// Dir currently being listed (owned; freed when its run ends).
    listing_rel: ?[]u8 = null,
    setup_req: u32 = 0,
    setup_idx: usize = 0,
    /// Whether the current folder was made and gets its permissions now.
    dir_made: bool = false,
    /// Whether the current symlink's destination name has been cleared
    /// (the unlink half of the replace).
    link_cleared: bool = false,
    cur: ?*Transfer = null,
    cur_idx: usize = 0,
    total_bytes: u64 = 0,
    done_bytes: u64 = 0,
    files_done: usize = 0,
    /// Bytes NOT re-sent thanks to staged partials (proof of resume).
    resumed_bytes: u64 = 0,
    /// Files skipped whole (destination already complete).
    files_skipped: usize = 0,
    single_file: bool = false,
    /// User-held: the file in flight stops at its next chunk boundary
    /// and no further file is started.
    paused: bool = false,
    err_buf: [192]u8 = undefined,
    err_len: usize = 0,
    transient_failure: bool = false,

    const Item = struct { rel: []u8, size: u64 };
    const Dir = struct { rel: []u8, mode: u32 };
    const Link = struct { rel: []u8, target: []u8 };

    pub const State = enum { idle, stat_root, walking, mkdirs, symlinks, copying, done, failed, canceled };

    pub fn init(
        allocator: std.mem.Allocator,
        src: *client.Conn,
        dst: *client.Conn,
        next_req: *u32,
        src_root: []const u8,
        dst_root: []const u8,
        resumable: bool,
    ) !*Xfer {
        const self = try allocator.create(Xfer);
        errdefer allocator.destroy(self);
        const sr = try allocator.dupe(u8, src_root);
        errdefer allocator.free(sr);
        const dr = try allocator.dupe(u8, dst_root);
        self.* = .{
            .allocator = allocator,
            .src = src,
            .dst = dst,
            .next_req = next_req,
            .src_root = sr,
            .dst_root = dr,
            .resumable = resumable,
        };
        return self;
    }

    pub fn deinit(self: *Xfer) void {
        const a = self.allocator;
        for (self.walk_queue.items) |p| a.free(p);
        self.walk_queue.deinit(a);
        for (self.dirs.items) |d| a.free(d.rel);
        self.dirs.deinit(a);
        for (self.files.items) |f| a.free(f.rel);
        self.files.deinit(a);
        for (self.links.items) |l| {
            a.free(l.rel);
            a.free(l.target);
        }
        self.links.deinit(a);
        if (self.listing_rel) |p| a.free(p);
        if (self.cur) |t| t.deinit();
        a.free(self.src_root);
        a.free(self.dst_root);
        a.destroy(self);
    }

    pub fn errMsg(self: *const Xfer) []const u8 {
        return self.err_buf[0..self.err_len];
    }

    pub fn retryable(self: *const Xfer) bool {
        return self.transient_failure;
    }

    pub fn isTerminal(self: *const Xfer) bool {
        return switch (self.state) {
            .done, .failed, .canceled => true,
            else => false,
        };
    }

    pub fn ok(self: *const Xfer) bool {
        return self.state == .done;
    }

    /// The source file currently in flight, or null between files.
    /// The client drives every byte, so this is exact -- unlike a
    /// daemon-side job, whose progress events carry no file name.
    pub fn currentFile(self: *const Xfer) ?[]const u8 {
        const t = self.cur orelse return null;
        return t.src_path;
    }

    /// Files finished over files discovered (0 total while walking).
    pub fn fileCounts(self: *const Xfer) struct { done: usize, total: usize } {
        return .{ .done = self.files_done, .total = self.files.items.len };
    }

    /// Bytes transferred (completed files + current file position)
    /// over total. Total is 0 until the walk finishes.
    pub fn progress(self: *const Xfer) struct { done: u64, total: u64 } {
        var d = self.done_bytes;
        if (self.cur) |t| d += t.off;
        return .{ .done = d, .total = self.total_bytes };
    }

    fn nr(self: *Xfer) u32 {
        const r = self.next_req.*;
        self.next_req.* +%= 1;
        if (self.next_req.* == 0) self.next_req.* = 1;
        return r;
    }

    fn fail(self: *Xfer, msg: []const u8) void {
        const n = @min(msg.len, self.err_buf.len);
        @memcpy(self.err_buf[0..n], msg[0..n]);
        self.err_len = n;
        self.state = .failed;
    }

    fn failTransport(self: *Xfer, msg: []const u8) void {
        self.transient_failure = true;
        self.fail(msg);
    }

    fn failFmt(self: *Xfer, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.bufPrint(&self.err_buf, fmt, args) catch fmt;
        self.err_len = msg.len;
        self.state = .failed;
    }

    pub fn start(self: *Xfer) void {
        if (self.no_replace and !self.dst.caps.copy_no_replace) {
            self.fail("destination daemon lacks safe no-replace support");
            return;
        }
        self.list_req = self.nr();
        self.state = .stat_root;
        self.src.queueJson(.fs_op, .{ .req = self.list_req, .op = "stat", .path = self.src_root }) catch |err|
            failQueue(self, .src, err);
    }

    pub fn cancel(self: *Xfer) void {
        if (self.isTerminal()) return;
        if (self.cur) |t| t.cancel();
        self.state = .canceled;
    }

    /// Hold the whole operation. The walk (a metadata-only phase)
    /// still runs to completion; the copying does not.
    pub fn pause(self: *Xfer) void {
        if (self.isTerminal()) return;
        self.paused = true;
        if (self.cur) |t| t.pause();
    }

    pub fn unpause(self: *Xfer) void {
        if (!self.paused) return;
        self.paused = false;
        if (self.cur) |t| {
            t.unpause();
            return;
        }
        if (self.state == .copying) self.startNextFile();
    }

    /// Held, and not merely between requests.
    pub fn isPaused(self: *const Xfer) bool {
        if (self.isTerminal()) return false;
        return self.paused;
    }

    /// True once pause has reached a boundary with no request in flight.
    pub fn pauseSettled(self: *const Xfer) bool {
        if (!self.paused or self.isTerminal()) return false;
        if (self.cur) |t| return t.state == .paused;
        return self.state == .copying;
    }

    fn srcAbs(self: *Xfer, buf: []u8, rel: []const u8) ?[]const u8 {
        if (rel.len == 0) return self.src_root;
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ self.src_root, rel }) catch null;
    }

    fn dstAbs(self: *Xfer, buf: []u8, rel: []const u8) ?[]const u8 {
        if (rel.len == 0) return self.dst_root;
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ self.dst_root, rel }) catch null;
    }

    pub fn feed(self: *Xfer, side: Side, ftype: wire.FrameType, payload: []const u8) bool {
        if (self.isTerminal()) return false;
        if (self.cur) |t| {
            if (t.feed(side, ftype, payload)) {
                self.afterCurFeed();
                return true;
            }
        }
        if (ftype != .fs_reply) return false;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const rep = parseReply(arena.allocator(), payload) orelse return false;
        const mine = (side == .src and self.list_req != 0 and rep.req == self.list_req) or
            (side == .dst and self.setup_req != 0 and rep.req == self.setup_req);
        if (!mine) return false;
        self.onReply(side, rep);
        return true;
    }

    fn onReply(self: *Xfer, side: Side, rep: Reply) void {
        _ = side;
        switch (self.state) {
            .stat_root => {
                if (!rep.ok) return self.failFmt("source: {s}", .{errorPhrase(rep.@"error")});
                const e = rep.entry orelse return self.fail("source: bad stat reply");
                if (std.mem.eql(u8, e.kind, "file")) {
                    self.single_file = true;
                    self.total_bytes = e.size;
                    self.files.append(self.allocator, .{
                        .rel = self.allocator.dupe(u8, "") catch return self.fail("out of memory"),
                        .size = e.size,
                    }) catch return self.fail("out of memory");
                    self.state = .copying;
                    self.startNextFile();
                    return;
                }
                if (std.mem.eql(u8, e.kind, "link")) {
                    const target = e.target orelse return self.fail("source symlink has no readable target");
                    const rel = self.allocator.dupe(u8, "") catch return self.fail("out of memory");
                    const owned_target = self.allocator.dupe(u8, target) catch {
                        self.allocator.free(rel);
                        return self.fail("out of memory");
                    };
                    self.links.append(self.allocator, .{ .rel = rel, .target = owned_target }) catch {
                        self.allocator.free(rel);
                        self.allocator.free(owned_target);
                        return self.fail("out of memory");
                    };
                    self.state = .symlinks;
                    self.setupNext();
                    return;
                }
                if (!std.mem.eql(u8, e.kind, "dir")) return self.fail("source is neither file, link, nor directory");
                self.enqueueDir("", e.mode_alone orelse e.mode) catch return self.fail("out of memory");
                self.state = .walking;
                self.listNext();
            },
            .walking => {
                if (!rep.ok) return self.failFmt("list: {s}", .{errorPhrase(rep.@"error")});
                if (rep.truncated) return self.fail("directory too large (listing truncated)");
                const rel = self.listing_rel orelse return self.fail("walk state lost");
                for (rep.entries) |e| {
                    var relbuf: [4096]u8 = undefined;
                    const crel = if (rel.len == 0)
                        e.name
                    else
                        std.fmt.bufPrint(&relbuf, "{s}/{s}", .{ rel, e.name }) catch continue;
                    if (std.mem.eql(u8, e.kind, "dir")) {
                        self.enqueueDir(crel, e.mode_alone orelse e.mode) catch return self.fail("out of memory");
                    } else if (std.mem.eql(u8, e.kind, "file")) {
                        const owned = self.allocator.dupe(u8, crel) catch return self.fail("out of memory");
                        self.files.append(self.allocator, .{ .rel = owned, .size = e.size }) catch {
                            self.allocator.free(owned);
                            return self.fail("out of memory");
                        };
                        self.total_bytes += e.size;
                    } else if (std.mem.eql(u8, e.kind, "link")) {
                        const t = e.target orelse continue;
                        const orel = self.allocator.dupe(u8, crel) catch return self.fail("out of memory");
                        const otgt = self.allocator.dupe(u8, t) catch {
                            self.allocator.free(orel);
                            return self.fail("out of memory");
                        };
                        self.links.append(self.allocator, .{ .rel = orel, .target = otgt }) catch
                            return self.fail("out of memory");
                    }
                    // "other" (sockets, fifos, devices) deliberately skipped.
                }
                if (rep.more) return; // chunk run continues
                self.allocator.free(rel);
                self.listing_rel = null;
                self.listNext();
            },
            .mkdirs => {
                // An existing directory is the whole point of a merge
                // copy; every other error is fatal.
                if (rep.ok and !self.dir_made) {
                    // What was there keeps its own permissions.
                    self.dir_made = true;
                    return self.setupNext();
                }
                if (!rep.ok and !self.dir_made) {
                    const root = self.dirs.items[self.setup_idx].rel.len == 0;
                    if ((self.no_replace and root) or std.mem.indexOf(u8, rep.@"error", "EXIST") == null)
                        return self.failFmt("destination setup: {s}", .{errorPhrase(rep.@"error")});
                }
                self.dir_made = false;
                self.setup_idx += 1;
                self.setupNext();
            },
            .symlinks => {
                if (!self.link_cleared and !(self.no_replace and self.links.items[self.setup_idx].rel.len == 0)) {
                    // The clearing unlink: nothing there (NOENT) is the
                    // normal case, and anything it could not remove
                    // surfaces on the symlink itself.
                    self.link_cleared = true;
                    return self.setupNext();
                }
                // EXIST is NOT tolerable here — it was, because this
                // branch was shared with mkdir, so a stale link kept its
                // old target while the transfer reported itself done.
                if (!rep.ok)
                    return self.failFmt("destination setup: {s}", .{errorPhrase(rep.@"error")});
                self.link_cleared = false;
                self.setup_idx += 1;
                self.setupNext();
            },
            else => {},
        }
    }

    fn enqueueDir(self: *Xfer, rel: []const u8, mode: u32) !void {
        const q = try self.allocator.dupe(u8, rel);
        errdefer self.allocator.free(q);
        try self.walk_queue.append(self.allocator, q);
        const d = try self.allocator.dupe(u8, rel);
        errdefer self.allocator.free(d);
        try self.dirs.append(self.allocator, .{ .rel = d, .mode = mode });
    }

    fn listNext(self: *Xfer) void {
        if (self.walk_queue.items.len == 0) {
            self.state = .mkdirs;
            self.setup_idx = 0;
            self.setupNext();
            return;
        }
        const rel = self.walk_queue.orderedRemove(0);
        self.listing_rel = rel;
        var buf: [4096]u8 = undefined;
        const abs = self.srcAbs(&buf, rel) orelse return self.fail("path too long");
        self.list_req = self.nr();
        self.src.queueJson(.fs_op, .{ .req = self.list_req, .op = "list", .path = abs }) catch |err|
            failQueue(self, .src, err);
    }

    fn setupNext(self: *Xfer) void {
        switch (self.state) {
            .mkdirs => {
                if (self.setup_idx >= self.dirs.items.len) {
                    self.state = .symlinks;
                    self.setup_idx = 0;
                    return self.setupNext();
                }
                var buf: [4096]u8 = undefined;
                const dir = self.dirs.items[self.setup_idx];
                const abs = self.dstAbs(&buf, dir.rel) orelse
                    return self.fail("path too long");
                self.setup_req = self.nr();
                (if (self.dir_made)
                    self.dst.queueJson(.fs_op, .{ .req = self.setup_req, .op = "chmod", .path = abs, .mode = dir.mode | 0o700, .exact = true })
                else
                    self.dst.queueJson(.fs_op, .{ .req = self.setup_req, .op = "mkdir", .path = abs, .create_mode = @as(u32, 0o700) })) catch |err|
                    failQueue(self, .dst, err);
            },
            .symlinks => {
                if (self.setup_idx >= self.links.items.len) {
                    self.link_cleared = false;
                    self.state = .copying;
                    self.cur_idx = 0;
                    return self.startNextFile();
                }
                const l = self.links.items[self.setup_idx];
                var buf: [4096]u8 = undefined;
                const abs = self.dstAbs(&buf, l.rel) orelse return self.fail("path too long");
                self.setup_req = self.nr();
                // `symlink(2)` has no replace mode, so a stale link is
                // removed first — regular files are staged and renamed
                // over, and a tree copied twice must not keep pointing
                // at the old target. The root under `no_replace` is
                // exempt: it must be created as ABSENT.
                if (!self.link_cleared and !(self.no_replace and l.rel.len == 0)) {
                    self.dst.queueJson(.fs_op, .{
                        .req = self.setup_req,
                        .op = "unlink",
                        .path = abs,
                    }) catch |err| failQueue(self, .dst, err);
                    return;
                }
                self.dst.queueJson(.fs_op, .{
                    .req = self.setup_req,
                    .op = "symlink",
                    .path = abs,
                    .to = l.target,
                }) catch |err| failQueue(self, .dst, err);
            },
            else => {},
        }
    }

    fn startNextFile(self: *Xfer) void {
        if (self.cur) |t| {
            t.deinit();
            self.cur = null;
        }
        if (self.cur_idx >= self.files.items.len) {
            self.state = .done;
            return;
        }
        // Held between files: the state stays .copying with nothing in
        // flight, and unpause() starts this same file.
        if (self.paused) return;
        const f = self.files.items[self.cur_idx];
        var sbuf: [4096]u8 = undefined;
        var dbuf: [4096]u8 = undefined;
        const sabs = self.srcAbs(&sbuf, f.rel) orelse return self.fail("path too long");
        const dabs = self.dstAbs(&dbuf, f.rel) orelse return self.fail("path too long");
        const t = Transfer.init(self.allocator, self.src, self.dst, self.next_req, sabs, dabs, self.resumable) catch
            return self.fail("out of memory");
        // Tree resume: completed files (final name, same size) skip.
        t.skip_if_same_size = self.resumable and !self.single_file;
        t.no_replace = self.no_replace and self.single_file;
        self.cur = t;
        t.start();
        self.afterCurFeed();
    }

    fn afterCurFeed(self: *Xfer) void {
        const t = self.cur orelse return;
        if (!t.isTerminal()) return;
        if (!t.ok()) {
            if (t.state == .canceled) {
                self.state = .canceled;
                return;
            }
            var buf: [256]u8 = undefined;
            const base = std.fs.path.basename(t.src_path);
            const msg = std.fmt.bufPrint(&buf, "{s}: {s}", .{ base, t.errMsg() }) catch t.errMsg();
            self.transient_failure = t.transient_failure;
            return self.fail(msg);
        }
        self.done_bytes += self.files.items[self.cur_idx].size;
        self.files_done += 1;
        self.resumed_bytes += t.resumed_from;
        if (t.state == .skipped) self.files_skipped += 1;
        self.cur_idx += 1;
        self.startNextFile();
    }
};

test "a symlink the destination already holds is replaced, never skipped" {
    const t = std.testing;
    const a = t.allocator;
    var req: u32 = 1;
    var fds: [2]c_int = undefined;
    if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &fds) != 0) return error.SkipZigTest;
    defer _ = c.close(fds[1]);
    var conn: client.Conn = .{ .allocator = a, .fd = fds[0], .proto = 1 };
    defer conn.deinit();

    const Peer = struct {
        fn sent(fd: c_int, buf: []u8) []u8 {
            const n = c.recv(fd, buf.ptr, buf.len, c.MSG_DONTWAIT);
            return if (n > 0) buf[0..@intCast(n)] else buf[0..0];
        }
    };
    var pbuf: [4096]u8 = undefined;

    var xfer = Xfer{
        .allocator = a,
        .src = &conn,
        .dst = &conn,
        .next_req = &req,
        .src_root = try a.dupe(u8, "/src"),
        .dst_root = try a.dupe(u8, "/dst"),
        .resumable = false,
    };
    defer {
        a.free(xfer.src_root);
        a.free(xfer.dst_root);
        for (xfer.links.items) |l| {
            a.free(l.rel);
            a.free(l.target);
        }
        xfer.links.deinit(a);
        xfer.dirs.deinit(a);
        xfer.files.deinit(a);
        xfer.walk_queue.deinit(a);
    }
    try xfer.links.append(a, .{
        .rel = try a.dupe(u8, "current"),
        .target = try a.dupe(u8, "v2"),
    });

    // Re-copying a tree onto an older copy is the ordinary case: the
    // stale link must be removed first, exactly as a regular file is
    // staged and renamed over.
    xfer.state = .symlinks;
    xfer.setup_idx = 0;
    xfer.setupNext();
    try t.expect(std.mem.indexOf(u8, Peer.sent(fds[1], &pbuf), "\"op\":\"unlink\"") != null);

    // Nothing was there: ENOENT is normal, and the link still goes down.
    xfer.onReply(.dst, .{ .req = xfer.setup_req, .ok = false, .@"error" = "NOENT" });
    try t.expect(std.mem.indexOf(u8, Peer.sent(fds[1], &pbuf), "\"op\":\"symlink\"") != null);
    try t.expectEqual(@as(usize, 0), xfer.setup_idx);

    // An EXIST the unlink could not clear (a directory sits there) is a
    // FAILURE. It used to be swallowed by the branch mkdir shares, so
    // the destination kept pointing at the old target and the transfer
    // reported itself complete.
    xfer.onReply(.dst, .{ .req = xfer.setup_req, .ok = false, .@"error" = "EXIST" });
    try t.expectEqual(Xfer.State.failed, xfer.state);
}

test "client-mediated retries only connection failures" {
    const empty: []u8 = @constCast(&[_]u8{});
    var xfer = Xfer{
        .allocator = std.testing.allocator,
        .src = undefined,
        .dst = undefined,
        .next_req = undefined,
        .src_root = empty,
        .dst_root = empty,
        .resumable = true,
    };
    xfer.fail("permission denied");
    try std.testing.expect(!xfer.retryable());

    xfer.state = .idle;
    xfer.failTransport("source connection lost");
    try std.testing.expect(xfer.retryable());
    try std.testing.expect(queueErrorIsTransport(error.WriteFailed));
    try std.testing.expect(!queueErrorIsTransport(error.PathTooLong));
    try std.testing.expect(!queueErrorIsTransport(error.OutOfMemory));
}
