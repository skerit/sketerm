//! The `cross_copy` job: a durable copy or move between two hosts,
//! coordinated by the daemon whose helper runs it.
//!
//! Each side is an fsdrive client of that host's daemon; the bytes
//! are pipelined through a bounded read/write window (`transferBytes`)
//! and never touch the client machine. A dropped link is redialled
//! in-helper from the exact byte offset; a move stages the destination
//! and quarantines the source so a crash at any phase resumes from the
//! journal. The helper runtime it shares with every other job --
//! progress emission, the journal, the durable-outcome state -- stays
//! in fsjob.zig and is reached through the aliases below.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("../c.zig").c;
const fsserve = @import("fsserve.zig");
const tagindex = @import("tagindex.zig");
const fsjournal = @import("fsjournal.zig");
const muxclient = @import("client.zig");
const fsdrive = @import("../ipc/fsdrive.zig");
const fsjob = @import("fsjob.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;

const Spec = fsjob.Spec;
const CrossDurable = fsjob.CrossDurable;
const Progress = fsjob.Progress;
const PART_SUFFIX = fsjob.PART_SUFFIX;
const LINK_PART_SUFFIX = fsjob.LINK_PART_SUFFIX;
const emit = fsjob.emit;
const emitError = fsjob.emitError;
const emitErrorKind = fsjob.emitErrorKind;
const emitCanceled = fsjob.emitCanceled;
const saveCrossPhase = fsjob.saveCrossPhase;
const emitCrossPhase = fsjob.emitCrossPhase;
const persistCrossPhase = fsjob.persistCrossPhase;
const emitCopyDone = fsjob.emitCopyDone;
const stampEntry = @import("jobs/copy.zig").stampEntry;
const timesOf = @import("jobs/copy.zig").timesOf;
const movetree = @import("jobs/movetree.zig");
const settling = @import("jobs/settle.zig");
const hashFile = @import("jobs/hash.zig").hashFile;
const cancelRequested = fsjob.cancelRequested;
const sleepMs = fsjob.sleepMs;
const delayForTest = @import("jobs/common.zig").delayForTest;
const Backoff = @import("../util/backoff.zig").Backoff;
const nowMs = @import("../util/clock.zig").nowMs;
const wallMs = @import("../util/clock.zig").wallMs;
const strz = @import("../util/strz.zig");
const pathz = @import("../util/pathz.zig");
const platform = @import("../util/platform.zig");
const mounts = @import("../util/mounts.zig");
const OnlyIf = @import("../filebrowser/transfer.zig").OnlyIf;

fn connectHostFs(allocator: std.mem.Allocator, host: []const u8) !fsdrive.Fs {
    const conn = if (host.len == 0)
        try muxclient.Conn.connectLocalAutostart(allocator)
    else blk: {
        // The daemon host's own config governs its outbound UDP;
        // journal-resumed jobs read the CURRENT value, not a stale
        // copy journaled at submission time.
        var cfg = @import("../config.zig").Config.load(allocator);
        defer cfg.deinit();
        break :blk try muxclient.Conn.connectRemote(allocator, host, cfg.muxConnectOptions());
    };
    return fsdrive.Fs.initConn(allocator, conn);
}

/// Is this failure the LINK dying rather than the filesystem refusing?
/// Only that class is worth reconnecting for; a permission error or a
/// full disk will answer the same way forever.
fn isTransportError(err: fsdrive.Error) bool {
    return err == fsdrive.Error.Timeout or err == fsdrive.Error.NotConnected;
}

fn needsCleanupRetry(move: bool, retryable_transport: bool, phase: []const u8) bool {
    return move and retryable_transport and
        fsjournal.phaseRank(phase) >= fsjournal.phaseRank("copied");
}

fn moveDeletionStarted(delete_src: bool, phase: []const u8) bool {
    return delete_src and fsjournal.phaseRank(phase) >= fsjournal.phaseRank("deleting");
}

/// The one cancellation probe: sticky once seen, and never true after
/// the deletion boundary (cancel can no longer restore the source).
pub fn durableCancelRequested(journal_dir: []const u8, job_id: u64) bool {
    if (fsjob.durable_state.delete_started) return false;
    if (fsjob.durable_state.cancel_requested) return true;
    if (job_id == 0 or journal_dir.len == 0) return false;
    fsjob.durable_state.cancel_requested = fsjournal.cancelRequested(journal_dir, job_id);
    return fsjob.durable_state.cancel_requested;
}

/// Redials of a cancellation's cleanup: three, 5 s then 10 s apart.
const CLEANUP_RECONNECT = Backoff{ .min_ms = 5_000, .max_ms = 20_000, .limit = 3 };

/// Reconnect budget for ONE cross-host copy attempt. A multi-GB
/// transfer over a home link legitimately outlives several drops, so
/// the ceiling is generous; it exists only so a permanently dead host
/// ends the attempt instead of spinning on it forever. Exhaustion
/// fails with kind "transport", so the client ledger's own retry
/// policy still applies on top.
const RECONNECT_ATTEMPTS: u32 = 6;
const RECONNECT_BUDGET: u32 = 200;
/// Waits between those attempts: 1 s doubling to 30 s.
const RECONNECT = Backoff{ .min_ms = 1_000, .max_ms = 30_000, .limit = RECONNECT_ATTEMPTS };

const Side = enum {
    src,
    dst,

    fn label(self: Side) []const u8 {
        return switch (self) {
            .src => "source",
            .dst => "destination",
        };
    }
};

const CrossCopy = struct {
    allocator: std.mem.Allocator,
    src: *fsdrive.Fs,
    dst: *fsdrive.Fs,
    journal_dir: []const u8 = "",
    job_id: u64 = 0,
    /// Host strings the two sides were opened with, so a dropped link
    /// can be dialled again.
    src_host: []const u8,
    dst_host: []const u8,
    no_replace: bool = false,
    progress: Progress = .{},
    /// Why the copy stopped. Empty until something fails; the error
    /// line reports it verbatim, because "cross-host copy failed" told
    /// a user with a half-transferred 3 GB file exactly nothing.
    fail_buf: [320]u8 = undefined,
    fail_len: usize = 0,
    /// Reconnects spent so far, across every file in the job.
    reconnects: u32 = 0,
    retryable_transport: bool = false,
    /// What the failure is to a client that is no transport one (`failKind`).
    fail_kind: []const u8 = "permanent",
    conflict_buf: [OnlyIf.max_len]u8 = undefined,
    /// The destination does not hold the copy, whatever phase was reached.
    unproven: bool = false,
    /// Replace the destination file only while it is this version.
    only_if: ?OnlyIf = null,
    /// Whether the last `mkdirDst` made the folder, else which one it found.
    made: bool = false,
    found: [2]u64 = .{ 0, 0 },
    /// The destination's folders as `verifyDestination` last saw them, by
    /// their place in the manifest.
    folders: std.ArrayListUnmanaged(Folder) = .empty,
    /// Whether the last `copyFile` found the file there instead of writing it.
    found_file: bool = false,
    /// Whether it wrote it in the place of another name of the source file.
    replaced_own: bool = false,
    /// Those files and the folders they are in, by their place in the manifest, the root last (`wasFound`).
    trusted: ?std.DynamicBitSetUnmanaged = null,
    /// The files go to a hidden folder of this job, where it wrote whatever is there.
    staged: bool = false,
    /// Whether `oneFile` changed the entry of the last source file, to see whether another one changes with it.
    touched: bool = false,
    /// The last folder that `mayCopyAgain` found to be none of the source's.
    apart_buf: [4096]u8 = undefined,
    apart_len: usize = 0,
    /// The files that this job wrote into a folder which was there, also in earlier attempts (`fsjournal.wrotePath`):
    /// they are not the source, where nobody could tell that of a file found there.
    wrote: std.StringHashMapUnmanaged(void) = .empty,
    wrote_names: std.ArrayListUnmanaged(u8) = .empty,
    wrote_fd: c_int = -1,
    /// Whether something left the source without a copy.
    moved_by_name: bool = false,
    /// Set while a reconnect is being reported, so the notice reaches
    /// the panel on the next progress line.
    notice_buf: [160]u8 = undefined,
    notice_len: usize = 0,
    /// This job is a MOVE — drives the "copy already installed" note
    /// on failures past the copied boundary.
    move: bool = false,
    /// Content digests proven THIS run, keyed on stat identity. ctime
    /// deliberately participates: an in-place edit with restored mtime
    /// must never authorize deletion through a stale digest, and ctime
    /// is the one timestamp such an edit cannot forge. Our OWN
    /// quarantine/install renames also bump ctime without touching
    /// content; hashRefreshAfterRename restamps the entry there, so
    /// the guard costs no multi-GB rehash at those boundaries.
    hash_seen: HashSeen.Map = .empty,
    /// The folder whose disk is synced as a whole when everything is copied,
    /// empty where each entry is synced by itself (`Settle`).
    settle_at: []const u8 = "",
    settle_dev: u64 = 0,
    /// That disk, if it is one of this computer. Any other its daemon keeps open for us, by side: a sync
    /// tells of a write that failed only to who had the disk open when it did.
    disk: ?settling.Settle = null,
    held: [2]Held = .{ .{}, .{} },
    /// The folders that the source and the copy are in, by side.
    home: [2][]const u8 = .{ "/", "/" },
    /// The folder being copied and how many of its entries are begun, how many a sync vouched for, and how many
    /// were begun when a connection was lost, and with it `held`: nobody heard whether those got to the disk.
    tree: ?Tree = null,
    begun: usize = 0,
    sure: usize = 0,
    doubt: usize = 0,
    lost: u32 = 0,
    /// How much of the copy was on the disk at the last sync, and when that was.
    settled: u64 = 0,
    settled_ms: i64 = 0,
    /// Whether something was removed since that a sync has to make last.
    unsettled: bool = false,
    /// Folders at the destination that are on another disk than `settle_at`.
    far: std.ArrayListUnmanaged([]const u8) = .empty,

    const Held = struct { at: []const u8 = "", id: u32 = 0, dev: u64 = 0, kind: platform.Disk.Kind = .other, refused: bool = false };
    const Tree = struct { manifest: *const Manifest, src: []const u8, dst: []const u8 };
    const Folder = struct { id: [2]u64 = .{ 0, 0 }, atime_ms: i64 = 0, mtime_ms: i64 = 0 };

    const HashSeen = struct {
        size: u64,
        mtime_ns: i64,
        ctime_ns: i64,
        digest: [64]u8,

        const Key = struct { side: Side, dev: u64, ino: u64 };
        const Map = std.AutoHashMapUnmanaged(Key, HashSeen);

        fn keyOf(side: Side, e: fsdrive.Entry) Key {
            return .{ .side = side, .dev = e.dev, .ino = e.ino };
        }

        fn matches(self: HashSeen, e: fsdrive.Entry) bool {
            return self.size == e.size and self.mtime_ns == e.mtime_ns and self.ctime_ns == e.ctime_ns;
        }
    };
    /// Cache cap: a tree larger than this restarts the cache rather
    /// than growing without bound.
    const HASH_SEEN_MAX: usize = 200_000;

    fn deinitCaches(self: *CrossCopy) void {
        for (self.far.items) |path| self.allocator.free(path);
        self.far.deinit(self.allocator);
        if (self.disk) |*disk| disk.end();
        self.hash_seen.deinit(self.allocator);
        self.folders.deinit(self.allocator);
        if (self.trusted) |*set| set.deinit(self.allocator);
        if (self.wrote_fd >= 0) _ = c.close(self.wrote_fd);
        self.wrote.deinit(self.allocator);
        self.wrote_names.deinit(self.allocator);
    }

    fn canceled(self: *CrossCopy) bool {
        return durableCancelRequested(self.journal_dir, self.job_id);
    }

    /// hash() through the per-run digest cache. Trust level: a cache
    /// hit means the inode, size and both change timestamps still match.
    fn hashCached(self: *CrossCopy, side: Side, path: []const u8) ?[64]u8 {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const before = self.fail_len;
        const e = self.statProbe(side, arena.allocator(), path) orelse {
            self.fail_len = before;
            return self.hash(side, path, false);
        };
        if (!std.mem.eql(u8, e.kind, "file")) return self.hash(side, path, false);
        if (self.hash_seen.get(HashSeen.keyOf(side, e))) |seen| if (seen.matches(e)) return seen.digest;
        const digest = self.hash(side, path, false) orelse return null;
        self.hashRemember(side, e, &digest);
        return digest;
    }

    /// After WE renamed `path`, adopt its fresh ctime into any cached
    /// digest for the same inode. A rename changes only ctime; every
    /// other identity drift means someone else touched the file, and
    /// the entry is dropped so the next use rehashes. Best effort with
    /// no reconnect: it can run under the control lock, and a skipped
    /// restamp only costs a rehash later.
    fn hashRefreshAfterRename(self: *CrossCopy, side: Side, path: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const e = self.look(side, arena.allocator(), path) catch return;
        if (!std.mem.eql(u8, e.kind, "file")) return;
        hashRestampRenamed(&self.hash_seen, side, e);
    }

    fn hashRestampRenamed(map: *HashSeen.Map, side: Side, e: fsdrive.Entry) void {
        const seen = map.getPtr(HashSeen.keyOf(side, e)) orelse return;
        if (seen.size == e.size and seen.mtime_ns == e.mtime_ns)
            seen.ctime_ns = e.ctime_ns
        else
            _ = map.remove(HashSeen.keyOf(side, e));
    }

    fn hashRemember(self: *CrossCopy, side: Side, e: fsdrive.Entry, digest: *const [64]u8) void {
        if (self.hash_seen.count() >= HASH_SEEN_MAX) self.hash_seen.clearRetainingCapacity();
        self.hash_seen.put(self.allocator, HashSeen.keyOf(side, e), .{
            .size = e.size,
            .mtime_ns = e.mtime_ns,
            .ctime_ns = e.ctime_ns,
            .digest = digest.*,
        }) catch {};
    }

    fn fsOf(self: *CrossCopy, side: Side) *fsdrive.Fs {
        return switch (side) {
            .src => self.src,
            .dst => self.dst,
        };
    }

    fn hostOf(self: *CrossCopy, side: Side) []const u8 {
        return switch (side) {
            .src => self.src_host,
            .dst => self.dst_host,
        };
    }

    fn hostLabel(self: *CrossCopy, side: Side) []const u8 {
        const h = self.hostOf(side);
        return if (h.len == 0) "local" else h;
    }

    /// Record the first failure; later ones are consequences of it.
    fn fail(self: *CrossCopy, comptime fmt: []const u8, args: anytype) void {
        if (self.fail_len > 0) return;
        var w = std.Io.Writer.fixed(&self.fail_buf);
        w.print(fmt, args) catch {};
        self.fail_len = w.buffered().len;
    }

    fn failOp(self: *CrossCopy, side: Side, what: []const u8, path: []const u8, err: fsdrive.Error) void {
        const detail = self.fsOf(side).lastErr();
        if (err == fsdrive.Error.FsOpFailed and detail.len > 0) {
            self.fail("{s} {s} on {s}: {s}", .{
                what,
                tailOf(path),
                self.hostLabel(side),
                @import("../filebrowser/format.zig").errorPhrase(detail),
            });
        } else {
            self.fail("{s} {s} on {s}: {s}", .{ what, tailOf(path), self.hostLabel(side), @errorName(err) });
        }
    }

    /// `fail` with a cause a client can act on: "exists" (a no-replace
    /// destination is taken) or `OnlyIf.asConflict`.
    fn failKind(self: *CrossCopy, kind: []const u8, comptime fmt: []const u8, args: anytype) void {
        if (self.fail_len > 0) return;
        self.fail_kind = kind;
        self.fail(fmt, args);
    }

    fn failedReason(self: *const CrossCopy) []const u8 {
        if (self.fail_len == 0) return "cross-host copy failed";
        return self.fail_buf[0..self.fail_len];
    }

    fn emitFailure(self: *const CrossCopy) u8 {
        const phase = fsjob.durable_state.progress.phase.slice();
        _ = durableCancelRequested(self.journal_dir, self.job_id);
        if (fsjob.durable_state.cancel_requested and fsjournal.phaseRank(phase) < fsjournal.phaseRank("deleting")) {
            return cancelCleanupRetry("cancel requested; resolving the durable source state");
        }
        if (needsCleanupRetry(self.move, self.retryable_transport, phase)) {
            return cancelCleanupRetry(self.failedReason());
        }
        if (self.move and !self.unproven and fsjournal.phaseRank(phase) >= fsjournal.phaseRank("copied")) {
            // Past "copied" the destination is verified and installed
            // under its final name; only source cleanup remains. A bare
            // "failed" here reads as data loss, which it is not.
            var buf: [400]u8 = undefined;
            var w = std.Io.Writer.fixed(&buf);
            w.print("the copy is complete and installed; {s}", .{self.failedReason()}) catch
                return emitError(self.failedReason());
            return emitErrorKind(if (self.retryable_transport) "transport" else "permanent", w.buffered());
        }
        return emitErrorKind(if (self.retryable_transport) "transport" else self.fail_kind, self.failedReason());
    }

    /// Emit a progress line carrying a human note. The daemon keeps the
    /// last message on the job, so the panel shows "reconnecting…"
    /// while it happens instead of a row that silently stalls.
    fn notice(self: *CrossCopy, comptime fmt: []const u8, args: anytype) void {
        var w = std.Io.Writer.fixed(&self.notice_buf);
        w.print(fmt, args) catch {};
        self.notice_len = w.buffered().len;
        var shown: [@sizeOf(@FieldType(CrossCopy, "notice_buf"))]u8 = undefined;
        emit(.{
            .ev = "progress",
            .done = self.progress.done,
            .total = self.progress.total,
            .resumed_from = self.progress.resumed,
            .message = strz.displayText(&shown, self.notice_buf[0..self.notice_len]),
            .files_done = self.progress.entries_done,
            .files_total = self.progress.entries_total,
        });
    }

    /// Shared failure policy of every remote call in the copy: a
    /// transport error reconnects that side and asks the caller to try
    /// the same operation again; anything else records the reason and
    /// ends the job.
    /// @return true when the operation should be retried.
    fn recoverOrFail(self: *CrossCopy, side: Side, what: []const u8, path: []const u8, err: fsdrive.Error) bool {
        if (!isTransportError(err)) {
            self.failOp(side, what, path, err);
            return false;
        }
        return self.reconnect(side);
    }

    /// Re-establish ONE side's connection. The transfer itself needs no
    /// other repair: every read and write names an explicit offset, and
    /// the staged `.skpart` on the destination already holds everything
    /// acknowledged so far. Giving up marks the attempt retryable, so
    /// the client ledger's transport policy takes over.
    fn reconnect(self: *CrossCopy, side: Side) bool {
        if (self.reconnects >= RECONNECT_BUDGET) {
            self.retryable_transport = true;
            self.fail("{s} host {s} kept dropping ({d} reconnects)", .{
                side.label(), self.hostLabel(side), self.reconnects,
            });
            return false;
        }
        var backoff = RECONNECT;
        while (!backoff.exhausted()) {
            // A cancel request must not wait out up to a minute of
            // backoff; the retryable failure routes it to recovery.
            if (self.canceled()) break;
            self.reconnects += 1;
            const wait_ms = backoff.fail(nowMs());
            self.notice("{s} {s} unreachable -- reconnecting in {d}s (attempt {d}/{d})", .{
                side.label(), self.hostLabel(side), @divTrunc(wait_ms, 1000), backoff.attempts, backoff.limit,
            });
            sleepMs(@intCast(wait_ms));
            const fresh = connectHostFs(self.allocator, self.hostOf(side)) catch continue;
            const fs = self.fsOf(side);
            const lazy = fs.lazy;
            fs.deinit();
            fs.* = fresh;
            fs.lazy = lazy;
            const held = &self.held[@intFromEnum(side)];
            if (held.id != 0) {
                if (side == .dst) {
                    self.doubt = self.begun;
                    self.lost += 1;
                }
                const again = fs.holdDisk(held.at) catch continue;
                held.* = if (again) |disk| .{ .at = held.at, .id = disk.id, .dev = disk.dev, .kind = disk.kind } else .{ .at = held.at };
                if (side == .dst) self.settle_dev = if (again) |disk| disk.dev else {
                    self.retryable_transport = true;
                    self.fail("{s} is back, but not the disk of {s}", .{ self.hostLabel(side), tailOf(held.at) });
                    return false;
                };
            }
            self.notice("reconnected to {s}; resuming at {d} MB", .{
                self.hostLabel(side), self.progress.done >> 20,
            });
            return true;
        }
        self.retryable_transport = true;
        self.fail("cannot reconnect to {s} host {s}", .{ side.label(), self.hostLabel(side) });
        return false;
    }

    /// Offset-addressed write that survives a dropped link. Replaying
    /// the same offset after a reconnect is idempotent, so a write that
    /// half-landed before the drop costs nothing.
    fn writeChunk(self: *CrossCopy, path: []const u8, off: u64, data: []const u8, flags: fsdrive.WriteFlags) bool {
        while (true) {
            const written = self.dst.write(path, off, data, flags) catch |err| {
                if (!self.recoverOrFail(.dst, "write", path, err)) return false;
                continue;
            };
            if (written != data.len) {
                self.fail("write {s} on {s}: {d} of {d} bytes accepted", .{
                    tailOf(path), self.hostLabel(.dst), written, data.len,
                });
                return false;
            }
            return true;
        }
    }

    /// The entry at `path`, asked of its daemon or, on this computer, looked at
    /// here: dozens of looks for each small file add up.
    fn look(self: *CrossCopy, side: Side, arena: std.mem.Allocator, path: []const u8) fsdrive.Error!fsdrive.Entry {
        const fs = self.fsOf(side);
        if (self.hostOf(side).len != 0) return fs.statPath(arena, path);
        return fsserve.statPath(arena, path, false) orelse {
            fs.setErr(fsserve.errnoName(@as(c_int, -1)));
            return fsdrive.Error.FsOpFailed;
        };
    }

    /// stat whose "not there" is an ordinary answer (the resume probes
    /// and the metadata copy), so it records no failure reason. A dead
    /// link still reconnects rather than reading as absence.
    fn statProbe(self: *CrossCopy, side: Side, arena: std.mem.Allocator, path: []const u8) ?fsdrive.Entry {
        while (true) {
            return self.look(side, arena, path) catch |err| {
                if (!isTransportError(err)) return null;
                if (!self.reconnect(side)) return null;
                continue;
            };
        }
    }

    /// stat the job cannot continue without: its failure IS the job's.
    fn statRequired(self: *CrossCopy, side: Side, arena: std.mem.Allocator, path: []const u8) ?fsdrive.Entry {
        while (true) {
            return self.look(side, arena, path) catch |err| {
                if (!self.recoverOrFail(side, "stat", path, err)) return null;
                continue;
            };
        }
    }

    /// Whether what is made at `path` may wait for the one sync at the end.
    fn waits(self: *const CrossCopy, path: []const u8) bool {
        if (self.settle_at.len == 0) return false;
        for (self.far.items) |far| {
            if (std.mem.startsWith(u8, path, far) and (path.len == far.len or path[far.len] == '/')) return false;
        }
        return true;
    }

    /// Let everything below the folder `at` wait for one sync, where its disk can do that.
    fn settleLater(self: *CrossCopy, at: []const u8) void {
        if (self.dst_host.len == 0) {
            var z: [4096]u8 = undefined;
            self.disk = settling.Settle.begin(pathz.pathZ(&z, at) catch return) orelse return;
            self.settle_dev = @intCast(self.disk.?.dev);
        } else self.settle_dev = self.hold(.dst, at) orelse return;
        self.settle_at = at;
        self.settled = self.progress.done;
        self.settled_ms = nowMs();
    }

    /// Have the daemon of that side open the disk of the folder `at`. Returns the number of the disk.
    fn hold(self: *CrossCopy, side: Side, at: []const u8) ?u64 {
        while (true) {
            const disk = (self.fsOf(side).holdDisk(at) catch |err| {
                if (!isTransportError(err) or !self.reconnect(side)) return null;
                continue;
            }) orelse {
                self.held[@intFromEnum(side)].refused = true;
                return null;
            };
            self.held[@intFromEnum(side)] = .{ .at = at, .id = disk.id, .dev = disk.dev, .kind = disk.kind };
            return disk.dev;
        }
    }

    /// Everything that was copied is on the disk of the destination.
    fn settle(self: *CrossCopy) bool {
        if (self.settle_at.len == 0) return true;
        if (self.disk) |*disk| {
            if (!disk.flush(self.progress.done)) {
                self.fail("sync {s} on local: {s}", .{ tailOf(self.settle_at), fsserve.errnoName(@as(c_int, -1)) });
                return false;
            }
        } else while (true) {
            const lost = self.lost;
            if (!self.syncHeld(.dst) or !self.readBack()) return false;
            if (lost == self.lost) break;
        }
        self.sure = self.begun;
        self.unsettled = false;
        self.settled = self.progress.done;
        self.settled_ms = nowMs();
        return true;
    }

    /// A daemon that is back may have lost what it wrote before, if its computer restarted, and no longer knows
    /// of a write that failed. What no sync vouched for by then has to be on the disk now.
    fn readBack(self: *CrossCopy) bool {
        const tree = self.tree orelse return true;
        if (self.sure >= self.doubt) return true;
        self.notice("checking what {s} has after the lost connection", .{self.hostLabel(.dst)});
        for (tree.manifest.items.items[self.sure..self.doubt]) |*item| {
            if (self.canceled()) return false;
            var sbuf: [4096]u8 = undefined;
            var dbuf: [4096]u8 = undefined;
            var folder: Folder = .{};
            const sp = treePath(&sbuf, tree.src, item.rel) orelse return false;
            const dp = treePath(&dbuf, tree.dst, item.rel) orelse return false;
            if (self.verifyEntry(item, sp, dp, true, &folder)) continue;
            if (self.retryable_transport) return false;
            self.retryable_transport = true;
            self.fail_len = 0;
            self.fail("{s} got lost on {s} together with the connection", .{ tailOf(dp), self.hostLabel(.dst) });
            return false;
        }
        return true;
    }

    /// `settle` once in a while (`Settle.step`).
    fn settleStep(self: *CrossCopy) bool {
        if (self.settle_at.len == 0) return true;
        if (self.progress.done -| self.settled < settling.MAX_BYTES and nowMs() - self.settled_ms < settling.MAX_MS) return true;
        return self.settle();
    }

    /// Sync the disk that `hold` opened.
    fn syncHeld(self: *CrossCopy, side: Side) bool {
        const path = self.held[@intFromEnum(side)].at;
        again: while (true) {
            const fs = self.fsOf(side);
            const job = fs.startSettle(path, self.held[@intFromEnum(side)].id) catch |err| {
                if (!self.recoverOrFail(side, "sync", path, err)) return false;
                continue;
            };
            // A slow stick may need minutes for what waits in memory.
            const deadline = nowMs() + SYNC_TIMEOUT_MS;
            const end = while (true) {
                break fs.waitJobEnd(job, 1_000) catch |err| {
                    if (self.canceled()) return false;
                    if (err == fsdrive.Error.Timeout and nowMs() < deadline) continue;
                    if (!self.recoverOrFail(side, "sync", path, err)) return false;
                    continue :again;
                };
            };
            if (!end.ok) self.fail("sync {s} on {s}: {s}", .{ tailOf(path), self.hostLabel(side), end.messageText() });
            return end.ok;
        }
    }

    const SYNC_TIMEOUT_MS: i64 = 15 * 60 * 1000;

    /// The digest of a copy that an earlier attempt or somebody else made: read
    /// from the disk, since after a failed write only the memory has it whole.
    fn hashFound(self: *CrossCopy, path: []const u8) ?[64]u8 {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const e = self.statProbe(.dst, arena.allocator(), path) orelse return null;
        const digest = self.hash(.dst, path, true) orelse return null;
        if (std.mem.eql(u8, e.kind, "file")) self.hashRemember(.dst, e, &digest);
        return digest;
    }

    fn hash(self: *CrossCopy, side: Side, path: []const u8, from_disk: bool) ?[64]u8 {
        if (self.hostOf(side).len == 0) return self.hashHere(path, from_disk);
        while (true) {
            const fs = self.fsOf(side);
            const job = fs.startHashOnce(path, from_disk) catch |err| {
                if (!self.recoverOrFail(side, "hash", path, err)) return null;
                continue;
            };
            const end = fs.waitJobAlive(job, 120_000) catch |err| {
                if (!self.recoverOrFail(side, "hash", path, err)) return null;
                continue;
            };
            if (!end.ok or !end.has_hash) {
                self.fail("hash {s} on {s}: {s}", .{
                    tailOf(path),                                                               self.hostLabel(side),
                    if (end.messageText().len > 0) end.messageText() else "no digest returned",
                });
                return null;
            }
            return end.hash;
        }
    }

    /// The files of this computer are read here: a job for each of thousands takes longer than the rest.
    fn hashHere(self: *CrossCopy, path: []const u8, from_disk: bool) ?[64]u8 {
        var st: c.struct_stat = undefined;
        var z: [4096]u8 = undefined;
        const ok = if (pathz.pathZ(&z, path)) |p| c.stat(p, &st) == 0 else |_| false;
        const digest = (if (ok) hashFile(path, @intCast(@max(st.st_size, 0)), if (from_disk) .disk else .memory, null) else null) orelse {
            self.fail("hash {s} on local: {s}", .{ tailOf(path), fsserve.errnoName(@as(c_int, -1)) });
            return null;
        };
        return std.fmt.bytesToHex(digest, .lower);
    }

    /// `fresh` is for a folder that this attempt made: nothing is at the destination, and nobody is asked.
    fn copyFile(self: *CrossCopy, src_path: []const u8, wanted: []const u8, size: u64, allow_resume: bool, no_replace: bool, fresh: bool) bool {
        self.progress.setFile(src_path);
        self.found_file = false;
        self.replaced_own = false;
        self.touched = false;
        var arena_links = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_links.deinit();
        var real_buf: [4096]u8 = undefined;
        const dst_path = if (self.only_if == null) wanted else while (true) {
            break (self.dst.followLinks(arena_links.allocator(), &real_buf, wanted) catch |err| {
                if (!self.recoverOrFail(.dst, "follow", wanted, err)) return false;
                continue;
            }).path;
        };
        if (!self.mayReplace(src_path, dst_path)) return false;
        const waiting = self.waits(dst_path);
        self.dst.lazy = waiting;
        defer self.dst.lazy = false;
        var replaces: ?bool = if (fresh) false else null;
        if (allow_resume and !no_replace and !fresh) {
            var arena_final = std.heap.ArenaAllocator.init(self.allocator);
            defer arena_final.deinit();
            if (self.statProbe(.dst, arena_final.allocator(), dst_path)) |e| {
                replaces = true;
                if (std.mem.eql(u8, e.kind, "file") and e.size == size) {
                    // A destination that already matches is the whole
                    // point of resume; a digest that cannot be taken
                    // just means "copy it again", never a job failure.
                    const before = self.fail_len;
                    const sh = self.hashCached(.src, src_path);
                    const dh = self.hashFound(dst_path);
                    const same = sh != null and dh != null and std.mem.eql(u8, &sh.?, &dh.?);
                    const own = same and self.isOwnFile(src_path, dst_path, e);
                    if (own and e.nlink == 1 and self.oneHost()) return self.nothingMoved("the source", dst_path, true);
                    self.replaced_own = own;
                    if (same and !own and self.move and !self.staged) {
                        if (self.oneFile(src_path, dst_path)) |one| {
                            if (one) return self.ownFound(src_path, dst_path, self.surely(self.oneFolder(parentOf(src_path), parentOf(dst_path))));
                        } else {
                            if (self.retryable_transport or !self.mayCopyAgain(src_path, dst_path)) return false;
                            const tree = self.tree;
                            self.replaced_own = tree == null or !self.wrote.contains(src_path[tree.?.src.len + 1 ..]);
                        }
                    }
                    if (same and !self.replaced_own) {
                        self.fail_len = before;
                        self.found_file = true;
                        if (self.move and !waiting and !self.simpleDst("fsync", dst_path, fsdrive.Fs.fsync)) return false;
                        self.progress.resumed = std.math.add(u64, self.progress.resumed, size) catch {
                            self.fail("progress overflow while copying {s}", .{tailOf(dst_path)});
                            return false;
                        };
                        if (!self.progress.add(size) or !self.progress.entryDone()) {
                            self.fail("progress overflow while copying {s}", .{tailOf(dst_path)});
                            return false;
                        }
                        return self.carryAttrs(src_path, dst_path, true);
                    }
                    self.fail_len = before;
                }
            }
        }
        var part_buf: [4096]u8 = undefined;
        const part = std.fmt.bufPrint(&part_buf, "{s}" ++ PART_SUFFIX, .{dst_path}) catch {
            self.fail("destination path too long: {s}", .{tailOf(dst_path)});
            return false;
        };
        var off: u64 = 0;
        if (allow_resume and !fresh) {
            var arena_part = std.heap.ArenaAllocator.init(self.allocator);
            defer arena_part.deinit();
            if (self.statProbe(.dst, arena_part.allocator(), part)) |e| {
                if (std.mem.eql(u8, e.kind, "file") and e.size <= size) off = e.size;
                // One that got its final permissions already may be read-only.
                if (e.mode != 0o600) self.dst.chmod(part, 0o600) catch {};
            }
        } else if (!fresh) self.dst.deletePath(part) catch {};
        const resumed_from = off;
        self.progress.done = std.math.add(u64, self.progress.done, off) catch {
            self.fail("progress overflow while copying {s}", .{tailOf(dst_path)});
            return false;
        };
        self.progress.resumed = std.math.add(u64, self.progress.resumed, off) catch {
            self.fail("progress overflow while copying {s}", .{tailOf(dst_path)});
            return false;
        };
        // The daemon saves its record of the job with every report: not one for each file.
        if (off > 0) self.progress.emitNow();
        if (size > 0 and !self.transferBytes(src_path, part, size, off)) return false;
        if (size == 0) {
            const flags = self.partFlags(part, 0) orelse return false;
            if (!self.writeChunk(part, 0, &.{}, flags)) return false;
        }
        // The version whose text was just sent, if the two hashes agree. Asked
        // later, a source saved again would lend its time to the older text.
        var arena_meta = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_meta.deinit();
        const sent = self.statProbe(.src, arena_meta.allocator(), src_path);
        if (sent) |e| self.dst.utimens(part, e.atime_ms, e.mtime_ms) catch {};
        // The text of a file that is replaced must not be lost to a power cut
        // before the new one is on the disk.
        if (!waiting or replaces orelse self.present(.dst, dst_path) orelse true) {
            if (!self.simpleDst("fsync", part, fsdrive.Fs.fsync)) return false;
        }
        const sh = self.hashCached(.src, src_path) orelse return false;
        const dh = (if (resumed_from > 0) self.hashFound(part) else self.hashCached(.dst, part)) orelse return false;
        if (!std.mem.eql(u8, &sh, &dh)) {
            // A network mount says nothing when its server is full, or only later.
            const room = self.dst.statFs(parentOf(part)) catch null;
            const full = room != null and room.?.bavail *| room.?.frsize < size;
            self.dst.deletePath(part) catch {};
            if (resumed_from > 0 or (allow_resume and self.begun > 0 and self.doubt == self.begun)) {
                // The staged prefix did not belong to this source after
                // all, or its computer lost what it got before a restart.
                // Start it over from zero rather than fail.
                self.progress.done -|= size;
                self.progress.resumed -|= resumed_from;
                self.notice("staged partial for {s} did not verify -- restarting the file", .{tailOf(dst_path)});
                return self.copyFile(src_path, dst_path, size, false, no_replace, false);
            }
            if (full) {
                self.fail("{s}: no space left at the destination", .{tailOf(src_path)});
            } else self.fail("{s}: checksum mismatch after transfer", .{tailOf(dst_path)});
            return false;
        }
        if (!self.mayReplace(src_path, dst_path)) {
            self.dst.deletePath(part) catch {};
            return false;
        }
        if (!self.carryAttrs(src_path, part, false)) return false;
        if (sent) |e| if (!self.giveRights(src_path, part, e.mode, e.mode_alone)) self.loseAccess(src_path);
        // Verification precedes replacement: a corrupt transfer can
        // never destroy the destination that existed before this job.
        if (!self.renameDstClaimed(part, dst_path, no_replace, &dh, size)) {
            if (no_replace) self.dst.deletePath(part) catch {};
            return false;
        }
        // Rebind the proven digest to what a later verify pass will stat
        // under the final name, so it does not reread the whole file.
        _ = arena_meta.reset(.retain_capacity);
        if (self.statProbe(.dst, arena_meta.allocator(), dst_path)) |e| {
            if (std.mem.eql(u8, e.kind, "file") and e.size == size)
                self.hashRemember(.dst, e, &dh);
            if (sent) |from| self.checkRights(src_path, from.mode, e.mode);
            if (waiting and e.dev != self.settle_dev) {
                self.fail("another disk was mounted at {s} during the copy", .{tailOf(std.fs.path.dirname(dst_path) orelse "/")});
                return false;
            }
        }
        if (!self.progress.entryDone()) {
            self.fail("file-count overflow while copying {s}", .{tailOf(dst_path)});
            return false;
        }
        return self.settleStep();
    }

    /// Whether a move finds the source file itself at the destination, by a hard
    /// link or mounted there: only a real copy outlives the source then. Whether
    /// the folders are one is asked elsewhere, and not answered by this.
    fn isOwnFile(self: *CrossCopy, src_path: []const u8, dst_path: []const u8, there: fsdrive.Entry) bool {
        if (!self.move) return false;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const e = self.statProbe(.src, arena.allocator(), src_path) orelse return true;
        if (e.dev != there.dev or e.ino != there.ino) return false;
        const from = self.statProbe(.src, arena.allocator(), std.fs.path.dirname(src_path) orelse "/") orelse return true;
        const to = self.statProbe(.dst, arena.allocator(), std.fs.path.dirname(dst_path) orelse "/") orelse return true;
        return from.dev != to.dev or from.ino != to.ino;
    }

    const Tell = enum { numbers, src, dst, nothing };

    /// How to tell whether a file found at the destination is the source file. The numbers of both do, unless a
    /// mount shows one of them: that side is touched then, and the other one looked at. Only a disk of its own that
    /// notes when an entry changed can be looked at, since a mount answers from memory.
    fn tellBy(self: *CrossCopy, src_path: []const u8, dst_path: []const u8) Tell {
        const src = self.diskOf(.src, src_path);
        const dst = self.diskOf(.dst, dst_path);
        if (src.kind != .other and dst.kind != .other) return .numbers;
        const touch: Side = if (dst.kind == .other) .dst else .src;
        // Another computer sets times in whole milliseconds only.
        if ((if (touch == .dst) src else dst).kind != .journaled or self.hostOf(touch).len != 0) return .nothing;
        // Touched, a file in an overlay may become one of its own, but with the content of the other.
        if (touch == .dst and dst.overlay) return .nothing;
        return if (touch == .dst) .dst else .src;
    }

    /// The disk that `path` is on. One of another computer is `other` unless its daemon says what it is.
    fn diskOf(self: *CrossCopy, side: Side, path: []const u8) platform.Disk {
        if (self.hostOf(side).len == 0) {
            var z: [4096]u8 = undefined;
            return platform.diskAt(pathz.pathZ(&z, path) catch return .{});
        }
        const held = &self.held[@intFromEnum(side)];
        if (held.id == 0 and (held.refused or self.hold(side, self.home[@intFromEnum(side)]) == null)) return .{};
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const e = self.statProbe(side, arena.allocator(), path) orelse return .{};
        return if (e.dev == held.dev) .{ .kind = held.kind } else .{};
    }

    /// Whether the file found at the destination is the source file. Null when nobody can tell: a mount may also
    /// refuse to set times, and a file with more names than one may be there under another.
    fn oneFile(self: *CrossCopy, src_path: []const u8, dst_path: []const u8) ?bool {
        const touch: Side, const see: Side = switch (self.tellBy(src_path, dst_path)) {
            .numbers => return false, // compared when it was found
            .nothing => return null,
            .src => .{ .src, .dst },
            .dst => .{ .dst, .src },
        };
        const paths = [2][]const u8{ src_path, dst_path };
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const seen = paths[@intFromEnum(see)];
        const times: ?[2]c.struct_timespec = if (self.hostOf(see).len == 0) timesAt(seen) else null;
        const before = self.statProbe(see, arena.allocator(), seen) orelse return null;
        // Two changes within one tick of the kernel's clock have one time.
        if (@abs(wallMs() - @divFloor(before.ctime_ns, 1_000_000)) < 50) sleepMs(50);
        const same = timesAt(paths[@intFromEnum(touch)]) orelse return null;
        if (!setTimes(paths[@intFromEnum(touch)], &same)) return null;
        if (touch == .src) self.touched = true;
        const after = self.statProbe(see, arena.allocator(), seen) orelse return null;
        for ([_]Side{ .src, .dst }, paths) |side, path| self.hashRefreshAfterRename(side, path);
        if (after.ctime_ns == before.ctime_ns) return false;
        // It may have shown whole seconds only, and those are the times of the source now.
        if (after.mtime_ns <= before.mtime_ns and before.mtime_ns - after.mtime_ns < std.time.ns_per_s) {
            if (times) |*exact| _ = setTimes(seen, exact) else self.fsOf(see).utimens(seen, before.atime_ms, before.mtime_ms) catch {};
        }
        return if (before.nlink > 1) null else true;
    }

    /// Whether two folders are one: a new one in that of the destination is then in the other too. No mount has seen
    /// its name before, so none answers from memory. Null, with the reason, when nobody can tell.
    fn oneFolder(self: *CrossCopy, src_dir: []const u8, dst_dir: []const u8) ?bool {
        var buf: [2][4096]u8 = undefined;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const was = self.statRequired(.dst, arena.allocator(), dst_dir) orelse return null;
        if (!self.dropLooks(dst_dir)) return null;
        const mark = hiddenName(LOOK_PREFIX, dst_dir, self.job_id, &buf[0]) orelse return null;
        while (true) {
            break self.dst.mkdir(mark) catch |err| {
                if (!self.recoverOrFail(.dst, "write", dst_dir, err)) return null;
                continue;
            };
        }
        defer {
            self.dropMark(mark);
            self.dst.utimens(dst_dir, was.atime_ms, was.mtime_ms) catch {};
        }
        const there = treePath(&buf[1], src_dir, std.fs.path.basename(mark)) orelse return null;
        const one = self.present(.src, there);
        if (one == null) self.fail("cannot look into {s} on {s}", .{ tailOf(src_dir), self.hostLabel(.src) });
        return one;
    }

    /// Remove what an attempt that was killed in `oneFolder` left in this folder.
    fn dropLooks(self: *CrossCopy, dst_dir: []const u8) bool {
        var own: [64]u8 = undefined;
        const prefix = std.fmt.bufPrint(&own, LOOK_PREFIX ++ "{d}-", .{self.job_id}) catch return true;
        var listing = self.listSide(.dst, dst_dir) orelse return false;
        defer listing.deinit();
        for (listing.entries) |e| {
            var buf: [4096]u8 = undefined;
            if (std.mem.startsWith(u8, e.name, prefix) and std.mem.eql(u8, e.kind, "dir")) self.dropMark(treePath(&buf, dst_dir, e.name) orelse continue);
        }
        return true;
    }

    /// An answer where a clear yes is all that counts: without one the copy goes on.
    fn surely(self: *CrossCopy, answer: ?bool) bool {
        if (answer == null and !self.retryable_transport) self.fail_len = 0;
        return answer orelse false;
    }

    /// Read what earlier attempts wrote, and let this one add to it. Without it more is copied again, no less asked.
    fn rememberWritten(self: *CrossCopy) void {
        if (self.job_id == 0 or self.journal_dir.len == 0 or self.wrote_fd >= 0) return;
        var z: [4096]u8 = undefined;
        const path = fsjournal.wrotePath(&z, self.journal_dir, self.job_id) catch return;
        self.wrote_fd = c.open(path, c.O_RDWR | c.O_CREAT | c.O_APPEND | c.O_CLOEXEC, @as(c.mode_t, 0o600));
        if (self.wrote_fd < 0) return;
        var chunk: [16384]u8 = undefined;
        while (true) {
            const n = c.read(self.wrote_fd, &chunk, chunk.len);
            if (n <= 0) break;
            self.wrote_names.appendSlice(self.allocator, chunk[0..@intCast(n)]) catch return;
        }
        // The last one may be a part of a name after a power cut. With a slash it is that of no file.
        var rest: []const u8 = self.wrote_names.items;
        while (std.mem.indexOfScalar(u8, rest, 0)) |end| : (rest = rest[end + 1 ..]) self.wrote.put(self.allocator, rest[0..end], {}) catch return;
        if (rest.len > 0) _ = c.write(self.wrote_fd, "/\x00", 2);
    }

    /// Whether a copy may take the place of the file found at `dst_path`, of which nobody can tell whether it is
    /// the source: not where that folder is the source's own, since the source would be replaced.
    fn mayCopyAgain(self: *CrossCopy, src_path: []const u8, dst_path: []const u8) bool {
        const folder = parentOf(dst_path);
        if (std.mem.eql(u8, folder, self.apart_buf[0..self.apart_len])) return true;
        if (self.oneFolder(parentOf(src_path), folder) orelse return false) return self.ownFound(src_path, dst_path, true);
        @memcpy(self.apart_buf[0..folder.len], folder);
        self.apart_len = folder.len;
        return true;
    }

    /// Refuse because the file found at `dst_path` is the source file, or its `folder` that of the source.
    fn ownFound(self: *CrossCopy, src_path: []const u8, dst_path: []const u8, folder: bool) bool {
        const tree = self.tree orelse return self.nothingMoved("the source", dst_path, true);
        const own = if (folder) parentOf(src_path) else src_path;
        if (own.len <= tree.src.len) return self.nothingMoved("the source", tree.dst, true);
        return self.nothingMoved("a part of the source", own[tree.src.len + 1 ..], true);
    }

    fn oneHost(self: *const CrossCopy) bool {
        return std.mem.eql(u8, self.src_host, self.dst_host);
    }

    /// Whether the file at `dst_path` is still the version this copy was made
    /// from. A missing one, or one that already holds the source's bytes, is
    /// nobody's loss.
    fn mayReplace(self: *CrossCopy, src_path: []const u8, dst_path: []const u8) bool {
        const base = self.only_if orelse return true;
        if (base.mtime_ms == 0) return true;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const before = self.fail_len;
        const e = self.statProbe(.dst, arena.allocator(), dst_path) orelse {
            if (self.retryable_transport) return false;
            if (isNoEnt(self.dst)) return true;
            self.fail("cannot inspect {s} on {s}", .{ tailOf(dst_path), self.hostLabel(.dst) });
            return false;
        };
        var kind: []const u8 = "conflict";
        if (std.mem.eql(u8, e.kind, "file")) {
            kind = (OnlyIf{ .size = e.size, .mtime_ms = e.mtime_ms }).asConflict(&self.conflict_buf);
            if (base.allows(e.size, e.mtime_ms)) return true;
            const sh = self.hashCached(.src, src_path);
            const dh = self.hashCached(.dst, dst_path);
            if (self.retryable_transport) return false;
            self.fail_len = before;
            if (sh != null and dh != null and std.mem.eql(u8, &sh.?, &dh.?)) return true;
        }
        self.failKind(kind, "{s} was changed on {s} meanwhile; nothing was overwritten", .{ tailOf(dst_path), self.hostLabel(.dst) });
        return false;
    }

    const Chunk = struct {
        start: u64,
        len: u32,
        filled: u32 = 0,
        req: u32 = 0,
        buf: std.ArrayList(u8) = .empty,
    };

    /// Chunks in flight per side. The old loop was strict stop-and-wait
    /// (one chunk per source round trip, then one per destination round
    /// trip), which capped WAN throughput at chunk-size/RTT and never
    /// overlapped disk reads with the network. Memory cost per file:
    /// XFER_WINDOW read buffers.
    const XFER_WINDOW: usize = 4;
    const XFER_CHUNK: u32 = @min(fsserve.MAX_READ, 1 << 20);

    /// Move [resume_off, size) of src_path into the staged partial with
    /// a bounded pipeline on both sides. Progress counts a chunk when
    /// its WRITE is acknowledged; a reconnect on either side restarts
    /// the window from the acknowledged contiguous prefix (offset
    /// writes are idempotent, so redoing an unacknowledged chunk is
    /// safe).
    fn transferBytes(self: *CrossCopy, src_path: []const u8, part: []const u8, size: u64, resume_off: u64) bool {
        const InFlightWrite = struct { req: u32, len: u32, end: u64 };
        var off = resume_off;
        const create = self.partFlags(part, resume_off) orelse return false;
        restart: while (true) {
            var next = off;
            var reads: std.ArrayList(Chunk) = .empty;
            var writes: std.ArrayList(InFlightWrite) = .empty;
            var unacked_bytes: u64 = 0;
            var failed_side: ?Side = null;
            defer {
                for (reads.items) |*chunk| chunk.buf.deinit(self.allocator);
                reads.deinit(self.allocator);
                writes.deinit(self.allocator);
            }
            engine: while (true) {
                if (self.canceled()) return false;
                while (reads.items.len < XFER_WINDOW and next < size) {
                    const want: u32 = @intCast(@min(@as(u64, XFER_CHUNK), size - next));
                    const req = self.src.readSubmit(src_path, next, want) catch |err| {
                        if (!isTransportError(err)) {
                            self.failOp(.src, "read", src_path, err);
                            return false;
                        }
                        failed_side = .src;
                        break :engine;
                    };
                    reads.append(self.allocator, Chunk{ .start = next, .len = want, .req = req }) catch {
                        self.fail("out of memory while copying {s}", .{tailOf(src_path)});
                        return false;
                    };
                    next += want;
                }
                if (reads.items.len == 0 and writes.items.len == 0) return true;
                if (reads.items.len > 0) {
                    // Oldest chunk first: the daemon answers in order,
                    // so awaiting out of order would gain nothing.
                    const chunk = &reads.items[0];
                    while (chunk.filled < chunk.len) {
                        var p = self.src.awaitSubmitted(chunk.req, fsdrive.OP_TIMEOUT_MS) catch |err| {
                            if (!isTransportError(err)) {
                                self.failOp(.src, "read", src_path, err);
                                return false;
                            }
                            failed_side = .src;
                            break :engine;
                        };
                        defer p.data.deinit(self.allocator);
                        if (p.data.items.len == 0) {
                            self.fail("read {s} on {s}: short read at offset {d}", .{
                                tailOf(src_path), self.hostLabel(.src), chunk.start + chunk.filled,
                            });
                            return false;
                        }
                        chunk.buf.appendSlice(self.allocator, p.data.items) catch {
                            self.fail("out of memory while copying {s}", .{tailOf(src_path)});
                            return false;
                        };
                        chunk.filled += @intCast(p.data.items.len);
                        if (chunk.filled < chunk.len) {
                            // Short mid-file read: fetch the remainder
                            // before this chunk may be written.
                            chunk.req = self.src.readSubmit(src_path, chunk.start + chunk.filled, chunk.len - chunk.filled) catch |err| {
                                if (!isTransportError(err)) {
                                    self.failOp(.src, "read", src_path, err);
                                    return false;
                                }
                                failed_side = .src;
                                break :engine;
                            };
                        }
                    }
                    var flags = create;
                    flags.truncate = chunk.start == 0 and resume_off == 0;
                    const wreq = self.dst.writeSubmit(part, chunk.start, chunk.buf.items, flags) catch |err| {
                        if (!isTransportError(err)) {
                            self.failOp(.dst, "write", part, err);
                            return false;
                        }
                        failed_side = .dst;
                        break :engine;
                    };
                    writes.append(self.allocator, .{ .req = wreq, .len = chunk.len, .end = chunk.start + chunk.len }) catch {
                        self.fail("out of memory while copying {s}", .{tailOf(src_path)});
                        return false;
                    };
                    unacked_bytes += chunk.len;
                    var sent = reads.orderedRemove(0);
                    sent.buf.deinit(self.allocator);
                }
                if (writes.items.len >= XFER_WINDOW or (reads.items.len == 0 and next >= size and writes.items.len > 0)) {
                    const w = writes.orderedRemove(0);
                    const idle = fsdrive.OP_TIMEOUT_MS + fsdrive.uploadBudgetMs(unacked_bytes);
                    const p = self.dst.awaitSubmitted(w.req, idle) catch |err| {
                        if (!isTransportError(err)) {
                            self.failOp(.dst, "write", part, err);
                            return false;
                        }
                        failed_side = .dst;
                        break :engine;
                    };
                    unacked_bytes -= w.len;
                    if (p.written != w.len) {
                        self.fail("write {s} on {s}: {d} of {d} bytes accepted", .{
                            tailOf(part), self.hostLabel(.dst), p.written, w.len,
                        });
                        return false;
                    }
                    // FIFO awaits keep this contiguous: everything up
                    // to w.end is acknowledged on the destination.
                    off = w.end;
                    if (!self.progress.add(w.len)) {
                        self.fail("progress overflow while copying {s}", .{tailOf(part)});
                        return false;
                    }
                }
            }
            // A link died. Everything in flight is void; the staged
            // partial holds the acknowledged prefix, so the window
            // restarts there after the reconnect.
            self.src.cancelSubmitted();
            self.dst.cancelSubmitted();
            if (!self.reconnect(failed_side.?)) return false;
            continue :restart;
        }
    }

    /// renameDst that disambiguates a lost acknowledgment: when a
    /// retried rename answers EXIST or NOENT but the staged file is
    /// gone and the destination carries the verified digest, the first
    /// attempt committed and only its reply died. no_replace stays
    /// collision-safe — nothing but our own proven bytes is claimed.
    fn renameDstClaimed(self: *CrossCopy, from: []const u8, to: []const u8, no_replace: bool, expected: *const [64]u8, size: u64) bool {
        while (true) {
            const result = if (no_replace) self.dst.renameNoReplace(from, to) else self.dst.rename(from, to);
            result catch |err| {
                if (isTransportError(err)) {
                    if (!self.reconnect(.dst)) return false;
                    if (self.renameCommitted(from, to, expected, size)) return true;
                    continue;
                }
                const detail = self.dst.lastErr();
                if (err == fsdrive.Error.FsOpFailed and
                    (std.mem.indexOf(u8, detail, "EXIST") != null or noEntDetail(detail)) and
                    self.renameCommitted(from, to, expected, size)) return true;
                self.failOp(.dst, "rename", to, err);
                return false;
            };
            // No digest restamp here: copyFile rebinds the proven
            // digest to the final name anyway.
            return true;
        }
    }

    fn renameCommitted(self: *CrossCopy, from: []const u8, to: []const u8, expected: *const [64]u8, size: u64) bool {
        const before = self.fail_len;
        defer self.fail_len = before;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        if (self.statProbe(.dst, arena.allocator(), from) != null) return false;
        const final = self.statProbe(.dst, arena.allocator(), to) orelse return false;
        if (!std.mem.eql(u8, final.kind, "file") or final.size != size) return false;
        const dh = self.hashCached(.dst, to) orelse return false;
        return std.mem.eql(u8, &dh, expected);
    }

    /// A no-argument destination verb (fsync) with the same
    /// reconnect-and-retry treatment as the byte path.
    fn simpleDst(
        self: *CrossCopy,
        what: []const u8,
        path: []const u8,
        comptime call: fn (*fsdrive.Fs, []const u8) fsdrive.Error!void,
    ) bool {
        while (true) {
            call(self.dst, path) catch |err| {
                if (!self.recoverOrFail(.dst, what, path, err)) return false;
                continue;
            };
            return true;
        }
    }

    fn renameDst(self: *CrossCopy, from: []const u8, to: []const u8, no_replace: bool) bool {
        while (true) {
            const result = if (no_replace) self.dst.renameNoReplace(from, to) else self.dst.rename(from, to);
            result catch |err| {
                if (!self.recoverOrFail(.dst, "rename", to, err)) return false;
                continue;
            };
            return true;
        }
    }

    /// Make sure of a folder at the destination. One that this makes gets the
    /// source's permissions and attributes; one that was there keeps its own,
    /// and its tags are joined with those of the source.
    /// Null when it failed, else whether it was made.
    fn folderDst(self: *CrossCopy, src_path: []const u8, path: []const u8, source: fsdrive.Entry) ?bool {
        self.dst.lazy = self.waits(path);
        defer self.dst.lazy = false;
        if (!self.mkdirDst(path)) return null;
        if (!self.made and self.settle_at.len > 0 and self.found[0] != self.settle_dev) {
            const far = self.allocator.dupe(u8, path) catch return null;
            self.far.append(self.allocator, far) catch {
                self.allocator.free(far);
                return null;
            };
        }
        // At once, since a later attempt no longer knows whose folder it is.
        if (self.made and !self.giveRights(src_path, path, source.mode | 0o700, if (source.mode_alone) |alone| alone | 0o700 else null)) self.loseAccess(src_path);
        const made = self.made;
        return if (self.carryAttrs(src_path, path, !made)) made else null;
    }

    /// Give what this made the rights of its source. Between two disks of this
    /// computer a move takes the access lists along, and false says that one was
    /// lost; `carryAttrs` names those that would go to another computer.
    fn giveRights(self: *CrossCopy, src_path: []const u8, dst_path: []const u8, mode: u32, alone: ?u32) bool {
        var buf: [2][4096]u8 = undefined;
        const kept = !self.move or !self.here() or blk: {
            const from = pathz.pathZ(&buf[0], src_path) catch break :blk false;
            const to = pathz.pathZ(&buf[1], dst_path) catch break :blk false;
            if (!fsserve.copyAccessLists(from, to)) break :blk false;
            self.dst.chmod(dst_path, mode) catch {};
            return true;
        };
        self.dst.chmodExact(dst_path, alone orelse mode) catch {};
        return kept;
    }

    /// Say it when a copy is open to more people than its source, as on a disk
    /// that knows no permissions.
    fn checkRights(self: *CrossCopy, src_path: []const u8, asked: u32, got: u32) void {
        if (fsjob.opensMore(asked, got)) self.progress.lose("the permissions of {s} were not kept", .{std.fs.path.basename(src_path)});
    }

    /// The flags for a write to the partial at `off`, which nobody else can read
    /// until it is whole. Null when it failed.
    fn partFlags(self: *CrossCopy, part: []const u8, off: u64) ?fsdrive.WriteFlags {
        const flags = fsdrive.WriteFlags{ .create = true, .truncate = off == 0 };
        while (true) {
            return self.dst.privateFlags(part, flags) catch |err| {
                if (!self.recoverOrFail(.dst, "write", part, err)) return null;
                continue;
            };
        }
    }

    fn loseAccess(self: *CrossCopy, src_path: []const u8) void {
        self.progress.lose("the access list of {s} was not kept", .{std.fs.path.basename(src_path)});
    }

    fn here(self: *const CrossCopy) bool {
        return self.src_host.len == 0 and self.dst_host.len == 0;
    }

    /// The attributes of one entry, null when the link is gone.
    fn attrsOf(self: *CrossCopy, side: Side, arena: std.mem.Allocator, path: []const u8) ?fsdrive.Reply {
        while (true) {
            if (self.hostOf(side).len == 0) {
                var z: [4096]u8 = undefined;
                const p = pathz.pathZ(&z, path) catch return .{};
                return .{ .attrs = @constCast(fsserve.listAttrs(arena, p)), .acl = fsserve.hasAccessList(p) };
            }
            return self.fsOf(side).attrList(arena, path) catch |err| {
                if (!isTransportError(err)) return .{};
                if (!self.reconnect(side)) return null;
                continue;
            };
        }
    }

    /// A move takes the `user.` attributes of its source along (tags, where a
    /// download came from): nothing else keeps them. An entry that was there
    /// before keeps its own, and gets the tags of both. What the destination
    /// cannot hold is told when the move is done.
    fn carryAttrs(self: *CrossCopy, src_path: []const u8, dst_path: []const u8, was_there: bool) bool {
        if (!self.move) return true;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const from = self.attrsOf(.src, arena.allocator(), src_path) orelse return false;
        if (from.acl and !was_there and !self.here()) self.loseAccess(src_path);
        const own: fsdrive.Reply = if (was_there and from.attrs.len > 0)
            self.attrsOf(.dst, arena.allocator(), dst_path) orelse return false
        else
            .{};
        for (from.attrs) |attr| {
            const tags = std.mem.eql(u8, attr.name, fsserve.TAGS_XATTR);
            const binary = std.mem.eql(u8, attr.value, "(binary)");
            const there: ?[]const u8 = for (own.attrs) |o| {
                if (std.mem.eql(u8, o.name, attr.name)) break o.value;
            } else null;
            if (!binary and there != null and std.mem.eql(u8, there.?, attr.value)) continue;
            const value: ?[]const u8 = if (binary)
                null
            else if (tags)
                tagindex.joinTags(arena.allocator(), there orelse "", attr.value) catch null
            else if (there == null) attr.value else null;
            const kept = while (value) |text| {
                (if (tags) self.dst.tagSet(dst_path, text) else self.dst.attrSet(dst_path, attr.name, text)) catch |err| {
                    if (err != fsdrive.Error.Timeout and err != fsdrive.Error.NotConnected) break false;
                    if (!self.reconnect(.dst)) return false;
                    continue;
                };
                break true;
            } else false;
            if (!kept) self.progress.lose("{s} of {s} was not kept", .{ if (tags) "a tag" else attr.name, std.fs.path.basename(src_path) });
        }
        return true;
    }

    fn mkdirDst(self: *CrossCopy, path: []const u8) bool {
        self.made = false;
        while (true) {
            self.dst.mkdirPrivate(path) catch |err| {
                if (err == fsdrive.Error.FsOpFailed and
                    std.mem.indexOf(u8, self.dst.lastErr(), "EXIST") != null)
                {
                    var arena = std.heap.ArenaAllocator.init(self.allocator);
                    defer arena.deinit();
                    const existing = self.statProbe(.dst, arena.allocator(), path) orelse {
                        self.fail("cannot inspect existing destination directory {s}", .{tailOf(path)});
                        return false;
                    };
                    self.found = .{ existing.dev, existing.ino };
                    if (std.mem.eql(u8, existing.kind, "dir")) return true;
                    self.fail("destination path is not a directory: {s}", .{tailOf(path)});
                    return false;
                }
                if (!self.recoverOrFail(.dst, "mkdir", path, err)) return false;
                continue;
            };
            self.made = true;
            return true;
        }
    }

    fn listSide(self: *CrossCopy, side: Side, path: []const u8) ?fsdrive.Listing {
        while (true) {
            return self.fsOf(side).listRaw(path) catch |err| {
                if (!self.recoverOrFail(side, "list", path, err)) return null;
                continue;
            };
        }
    }

    fn symlinkDst(self: *CrossCopy, target: []const u8, path: []const u8) bool {
        while (true) {
            self.dst.symlink(target, path) catch |err| {
                if (!self.recoverOrFail(.dst, "symlink", path, err)) return false;
                continue;
            };
            return true;
        }
    }

    /// What `movetree` tells while it moves the names of one folder into another.
    const Mover = struct {
        cc: *CrossCopy,
        manifest: *const Manifest,
        src_root: []const u8,

        pub fn canceled(self: Mover) bool {
            return self.cc.canceled();
        }

        pub fn joinTags(self: Mover, src_path: []const u8, dst_path: []const u8) bool {
            return self.cc.carryAttrs(src_path, dst_path, true);
        }

        pub fn fail(self: Mover, comptime fmt: []const u8, args: anytype) void {
            self.cc.fail(fmt, args);
        }

        pub fn moved(self: Mover, src_path: []const u8) void {
            self.cc.moved_by_name = true;
            self.cc.progress.setFile(src_path);
            const rel = src_path[@min(src_path.len, self.src_root.len + 1)..];
            const items = self.manifest.items.items;
            var i = self.manifest.indexOf(rel) orelse return;
            if (items[i].kind == .dir) i = std.sort.lowerBound(ManifestItem, items, rel, struct {
                fn order(folder: []const u8, item: ManifestItem) std.math.Order {
                    const len = @min(folder.len, item.rel.len);
                    return switch (std.mem.order(u8, folder[0..len], item.rel[0..len])) {
                        .eq => if (item.rel.len <= folder.len) .gt else std.math.order('/', item.rel[folder.len]),
                        else => |o| o,
                    };
                }
            }.order);
            while (i < items.len and std.mem.startsWith(u8, items[i].rel, rel)) : (i += 1) {
                if (items[i].rel.len > rel.len and items[i].rel[rel.len] != '/') break;
                if (items[i].kind != .file) continue;
                _ = self.cc.progress.add(items[i].size);
                _ = self.cc.progress.entryDone();
            }
        }
    };

    /// On one disk nothing needs copying: move the names of the source into the folder that is there.
    fn mergeByName(self: *CrossCopy, manifest: *const Manifest, src_root: []const u8, dst_root: []const u8, root: fsdrive.Entry) movetree.Outcome {
        var own: Folders = .empty;
        defer own.deinit(self.allocator);
        if (!self.ownFolders(&own, manifest, root)) return .failed;
        return movetree.into(self.allocator, Mover{ .cc = self, .manifest = manifest, .src_root = src_root }, &own, src_root, dst_root);
    }

    const RenameMove = enum { moved, copy_fallback, failed };

    /// Same-host moves keep rename's atomic fast path. XDEV and
    /// destination collisions fall through to verified copy/delete;
    /// every other refusal remains an error rather than being hidden.
    fn tryRenameMove(self: *CrossCopy, src_path: []const u8, dst_path: []const u8, durable: CrossDurable) RenameMove {
        while (true) {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const dst_current = self.statProbe(.src, arena.allocator(), dst_path);
            const src_current = self.statProbe(.src, arena.allocator(), src_path);
            if (src_current) |current| {
                if (!durableMatchesRoot(durable, current)) {
                    if (dst_current) |dest| {
                        if (durableMatchesRoot(durable, dest)) return .moved;
                    }
                    self.fail("same-host move source was replaced; retained it: {s}", .{tailOf(src_path)});
                    return .failed;
                }
            } else {
                if (dst_current) |dest| {
                    if (durableMatchesRoot(durable, dest)) return .moved;
                }
                self.fail("cannot resolve same-host move source identity: {s}", .{tailOf(src_path)});
                return .failed;
            }
            const result = if (self.no_replace) self.src.renameNoReplace(src_path, dst_path) else self.src.rename(src_path, dst_path);
            result catch |err| {
                if (isTransportError(err)) {
                    if (!self.reconnect(.src)) return .failed;
                    continue;
                }
                const detail = self.src.lastErr();
                // Of a folder that is not empty sshfs says only that it could not be done.
                const folder = if (dst_current) |dest| std.mem.eql(u8, dest.kind, "dir") else false;
                if (err == fsdrive.Error.FsOpFailed and
                    (folder or std.mem.indexOf(u8, detail, "XDEV") != null or
                        std.mem.indexOf(u8, detail, "EXIST") != null or
                        std.mem.indexOf(u8, detail, "NOTEMPTY") != null or
                        std.mem.indexOf(u8, detail, "ISDIR") != null))
                    return .copy_fallback;
                self.failOp(.src, "rename", src_path, err);
                return .failed;
            };
            return .moved;
        }
    }

    const ManifestKind = enum { file, dir, link, other };

    const ManifestItem = struct {
        rel: []u8,
        kind: ManifestKind,
        size: u64,
        mode: u32,
        mode_alone: ?u32 = null,
        mtime_ns: i64,
        ctime_ns: i64,
        dev: u64,
        ino: u64,
        atime_ms: i64,
        mtime_ms: i64,
        target: []u8,

        fn deinit(self: *ManifestItem, allocator: std.mem.Allocator) void {
            allocator.free(self.rel);
            allocator.free(self.target);
        }

        fn matches(self: *const ManifestItem, e: fsdrive.Entry) bool {
            if (self.kind != manifestKind(e.kind) or self.mode != e.mode or self.dev != e.dev or
                self.ino != e.ino or self.mtime_ns != e.mtime_ns or
                (self.rel.len != 0 and self.ctime_ns != e.ctime_ns))
                return false;
            return self.sameContent(e);
        }

        /// `matches` without the time of the last change to the entry itself,
        /// which the deletion of another name of the same file moves too.
        fn matchesTwin(self: *const ManifestItem, e: fsdrive.Entry) bool {
            return self.kind == manifestKind(e.kind) and self.mode == e.mode and self.dev == e.dev and
                self.ino == e.ino and self.mtime_ns == e.mtime_ns and self.sameContent(e);
        }

        fn sameContent(self: *const ManifestItem, e: fsdrive.Entry) bool {
            if (self.kind == .file and self.size != e.size) return false;
            if (self.kind == .link)
                return std.mem.eql(u8, self.target, e.target orelse "");
            return true;
        }
    };

    const Manifest = struct {
        allocator: std.mem.Allocator,
        items: std.ArrayList(ManifestItem) = .empty,
        total: u64 = 0,
        files: u64 = 0,

        fn deinit(self: *Manifest) void {
            for (self.items.items) |*item| item.deinit(self.allocator);
            self.items.deinit(self.allocator);
        }

        fn sort(self: *Manifest) void {
            std.mem.sort(ManifestItem, self.items.items, {}, struct {
                fn lessThan(_: void, a: ManifestItem, b: ManifestItem) bool {
                    return std.mem.lessThan(u8, a.rel, b.rel);
                }
            }.lessThan);
        }

        /// Of a sorted manifest: where `rel` is in it.
        fn indexOf(self: *const Manifest, rel: []const u8) ?usize {
            return std.sort.binarySearch(ManifestItem, self.items.items, rel, struct {
                fn order(wanted: []const u8, item: ManifestItem) std.math.Order {
                    return std.mem.order(u8, wanted, item.rel);
                }
            }.order);
        }

        /// The entries that may have one place with another on a disk that
        /// ignores case. What such a disk makes of other letters than ASCII is
        /// its own matter: they all count.
        fn twins(self: *const Manifest) error{OutOfMemory}!std.DynamicBitSetUnmanaged {
            const items = self.items.items;
            const order = try self.allocator.alloc(usize, items.len);
            defer self.allocator.free(order);
            for (order, 0..) |*o, i| o.* = i;
            std.mem.sort(usize, order, items, struct {
                fn lessThan(all: []const ManifestItem, a: usize, b: usize) bool {
                    return std.ascii.lessThanIgnoreCase(all[a].rel, all[b].rel);
                }
            }.lessThan);
            var found = try std.DynamicBitSetUnmanaged.initEmpty(self.allocator, items.len);
            for (order, 0..) |o, i| {
                for (items[o].rel) |byte| if (byte >= 0x80) found.set(o);
                if (i == 0 or !std.ascii.eqlIgnoreCase(items[o].rel, items[order[i - 1]].rel)) continue;
                found.set(o);
                found.set(order[i - 1]);
            }
            return found;
        }

        fn kindOf(self: *const Manifest, rel: []const u8) ?ManifestKind {
            return self.items.items[self.indexOf(rel) orelse return null].kind;
        }

        /// Whether the folder `rel` holds anything; "" is the root.
        fn occupied(self: *const Manifest, rel: []const u8) bool {
            if (rel.len == 0) return self.items.items.len > 0;
            for (self.items.items) |*item| {
                if (item.rel.len > rel.len and item.rel[rel.len] == '/' and std.mem.startsWith(u8, item.rel, rel)) return true;
            }
            return false;
        }

        /// Whether a stage may hold `item`: the source has it, or it is the
        /// beginning of a file that the source has.
        fn wants(self: *const Manifest, item: *const ManifestItem) bool {
            if (self.kindOf(item.rel) == item.kind) return true;
            return std.mem.endsWith(u8, item.rel, PART_SUFFIX) and
                self.kindOf(item.rel[0 .. item.rel.len - PART_SUFFIX.len]) == .file;
        }

        fn append(self: *Manifest, rel: []const u8, e: fsdrive.Entry) !void {
            const rel_owned = try self.allocator.dupe(u8, rel);
            errdefer self.allocator.free(rel_owned);
            const target_owned = try self.allocator.dupe(u8, e.target orelse "");
            errdefer self.allocator.free(target_owned);
            const kind = manifestKind(e.kind);
            if (kind == .file) {
                self.total = try std.math.add(u64, self.total, e.size);
                self.files = try std.math.add(u64, self.files, 1);
            }
            try self.items.append(self.allocator, .{
                .rel = rel_owned,
                .kind = kind,
                .size = e.size,
                .mode = e.mode,
                .mtime_ns = e.mtime_ns,
                .ctime_ns = e.ctime_ns,
                .dev = e.dev,
                .ino = e.ino,
                .atime_ms = e.atime_ms,
                .mtime_ms = e.mtime_ms,
                .target = target_owned,
            });
        }
    };

    fn manifestKind(kind: []const u8) ManifestKind {
        if (std.mem.eql(u8, kind, "file")) return .file;
        if (std.mem.eql(u8, kind, "dir")) return .dir;
        if (std.mem.eql(u8, kind, "link")) return .link;
        return .other;
    }

    fn buildManifestSide(self: *CrossCopy, side: Side, manifest: *Manifest, src_dir: []const u8, rel_dir: []const u8) bool {
        var listing = self.listSide(side, src_dir) orelse return false;
        defer listing.deinit();
        if (listing.truncated) {
            self.fail("{s} on {s}: directory too large to enumerate", .{
                tailOf(src_dir), self.hostLabel(.src),
            });
            return false;
        }
        for (listing.entries) |e| {
            var rel_buf: [4096]u8 = undefined;
            const rel = std.fmt.bufPrint(&rel_buf, "{s}{s}{s}", .{
                rel_dir,
                if (rel_dir.len == 0) "" else "/",
                e.name,
            }) catch {
                self.fail("source path too long under {s}", .{tailOf(src_dir)});
                return false;
            };
            manifest.append(rel, e) catch {
                self.fail("source tree is too large to manifest", .{});
                return false;
            };
            if (manifestKind(e.kind) == .dir) {
                var child_buf: [4096]u8 = undefined;
                const child = treePath(&child_buf, src_dir, e.name) orelse {
                    self.fail("source path too long under {s}", .{tailOf(src_dir)});
                    return false;
                };
                if (!self.buildManifestSide(side, manifest, child, rel)) return false;
            }
        }
        return true;
    }

    fn buildManifest(self: *CrossCopy, manifest: *Manifest, src_dir: []const u8, rel_dir: []const u8) bool {
        return self.buildManifestSide(.src, manifest, src_dir, rel_dir);
    }

    fn treePath(buf: []u8, root: []const u8, rel: []const u8) ?[]const u8 {
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ if (root.len == 1) "" else root, rel }) catch null;
    }

    fn copyLink(self: *CrossCopy, target: []const u8, dst_path: []const u8, no_replace: bool) bool {
        var temp_buf: [4096]u8 = undefined;
        const temp_id: u64 = if (self.job_id != 0) self.job_id else @intCast(c.getpid());
        const temp = std.fmt.bufPrint(&temp_buf, "{s}" ++ LINK_PART_SUFFIX ++ "-{d}", .{ dst_path, temp_id }) catch {
            self.fail("destination path too long: {s}", .{tailOf(dst_path)});
            return false;
        };
        self.dst.lazy = self.waits(dst_path);
        defer self.dst.lazy = false;
        self.dst.deletePath(temp) catch {};
        if (!self.symlinkDst(target, temp)) return false;
        if (!self.renameDst(temp, dst_path, no_replace)) {
            self.dst.deletePath(temp) catch {};
            return false;
        }
        return true;
    }

    /// Whether none of the source's own folders is where one of its folders goes. Asked before anything is
    /// copied, or "nothing was moved" would not be true.
    fn ownNotBelow(self: *CrossCopy, manifest: *const Manifest, own: *const Folders, dst_root: []const u8) bool {
        var absent: []const u8 = "";
        for (manifest.items.items) |*item| {
            if (item.kind != .dir) continue;
            if (absent.len > 0 and std.mem.startsWith(u8, item.rel, absent) and item.rel[absent.len] == '/') continue;
            var buf: [4096]u8 = undefined;
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const there = self.statProbe(.dst, arena.allocator(), treePath(&buf, dst_root, item.rel) orelse continue) orelse {
                if (self.retryable_transport) return false;
                absent = item.rel;
                continue;
            };
            if (own.contains(.{ there.dev, there.ino })) return self.nothingMoved("a part of the source", item.rel, true);
        }
        return true;
    }

    fn copyManifest(self: *CrossCopy, manifest: *Manifest, src_root: []const u8, dst_root: []const u8, root: fsdrive.Entry, allow_resume: bool, claim_root: bool, private: bool) bool {
        var ours = std.DynamicBitSetUnmanaged.initFull(self.allocator, manifest.items.items.len) catch {
            self.fail("cannot list the folders of {s}", .{tailOf(src_root)});
            return false;
        };
        defer ours.deinit(self.allocator);
        var twins = manifest.twins() catch {
            self.fail("cannot compare the names in {s}", .{tailOf(src_root)});
            return false;
        };
        defer twins.deinit(self.allocator);
        // What stands where so far: the second of two names with one place would
        // silently replace the first.
        var placed: std.AutoHashMapUnmanaged([2]u64, []const u8) = .empty;
        defer placed.deinit(self.allocator);
        // Numbers of folders say something only on one computer.
        var own: Folders = .empty;
        defer own.deinit(self.allocator);
        if (self.move and self.oneHost() and !self.ownFolders(&own, manifest, root)) return false;
        var root_ours = true;
        if (claim_root) {
            self.dst.mkdirPrivate(dst_root) catch |err| {
                self.fail("create destination {s}: {s}", .{ tailOf(dst_root), if (err == fsdrive.Error.FsOpFailed) self.dst.lastErr() else @errorName(err) });
                return false;
            };
        } else root_ours = self.folderDst(src_root, dst_root, root) orelse return false;
        if (!root_ours and own.contains(self.found)) return self.nothingMoved("the source", dst_root, true);
        if (!root_ours and own.count() > 0 and !self.ownNotBelow(manifest, &own, dst_root)) return false;
        // Files that lost a name to their own copy, with the time of that. All
        // names of one file change then, and nothing else about it.
        var unlinked: std.AutoHashMapUnmanaged([2]u64, i64) = .empty;
        defer unlinked.deinit(self.allocator);
        const root_at = manifest.items.items.len;
        if (self.trusted) |*set| set.deinit(self.allocator);
        self.trusted = std.DynamicBitSetUnmanaged.initEmpty(self.allocator, root_at + 1) catch null;
        self.tree = .{ .manifest = manifest, .src = src_root, .dst = dst_root };
        if (self.move and !self.staged and self.tellBy(src_root, dst_root) != .numbers) {
            if (!root_ours and self.surely(self.oneFolder(src_root, dst_root))) return self.nothingMoved("the source", dst_root, true);
            if (self.retryable_transport) return false;
            self.rememberWritten();
        }
        for (manifest.items.items, 0..) |*item, at| {
            self.begun = at + 1;
            var sbuf: [4096]u8 = undefined;
            var dbuf: [4096]u8 = undefined;
            const sp = treePath(&sbuf, src_root, item.rel) orelse {
                self.fail("source path too long under {s}", .{tailOf(src_root)});
                return false;
            };
            const dp = treePath(&dbuf, dst_root, item.rel) orelse {
                self.fail("destination path too long under {s}", .{tailOf(dst_root)});
                return false;
            };
            var stat_arena = std.heap.ArenaAllocator.init(self.allocator);
            defer stat_arena.deinit();
            const current = self.statRequired(.src, stat_arena.allocator(), sp) orelse return false;
            item.mode_alone = current.mode_alone;
            if (unlinked.get(.{ item.dev, item.ino })) |ctime| item.ctime_ns = ctime;
            if (!item.matches(current)) {
                self.fail("source changed while copying: {s}", .{tailOf(sp)});
                return false;
            }
            const name = std.fs.path.basename(item.rel);
            if (twins.isSet(at)) if (self.statProbe(.dst, stat_arena.allocator(), dp)) |there| {
                const alone = there.nlink == 1 or manifestKind(there.kind) == .dir;
                if (if (alone) placed.get(.{ there.dev, there.ino }) else null) |other| {
                    self.fail("{s} and {s} are the same name on that disk, nothing more was copied", .{ other, name });
                    return false;
                }
            };
            switch (item.kind) {
                .dir => if (!(self.folderDst(sp, dp, current) orelse return false)) {
                    if (own.contains(self.found)) return self.nothingMoved("a part of the source", item.rel, true);
                    ours.unset(at);
                },
                .file => {
                    const fresh = if (std.fs.path.dirname(item.rel)) |rel| if (manifest.indexOf(rel)) |i| ours.isSet(i) else false else root_ours;
                    if (!self.copyFile(sp, dp, item.size, allow_resume, false, fresh)) return false;
                    if (self.wrote_fd >= 0 and !self.found_file) {
                        var name_buf: [4096]u8 = undefined;
                        const line = std.fmt.bufPrint(&name_buf, "{s}\x00", .{item.rel}) catch "";
                        _ = c.write(self.wrote_fd, line.ptr, line.len);
                    }
                    if (!self.staged and (self.found_file or self.replaced_own)) if (self.trusted) |*set| {
                        if (self.found_file) set.set(at);
                        set.set(if (std.fs.path.dirname(item.rel)) |rel| manifest.indexOf(rel) orelse root_at else root_at);
                    };
                    _ = stat_arena.reset(.retain_capacity);
                    const after = self.statRequired(.src, stat_arena.allocator(), sp) orelse return false;
                    if ((self.replaced_own or self.touched) and item.matchesTwin(after)) {
                        item.ctime_ns = after.ctime_ns;
                        unlinked.put(self.allocator, .{ item.dev, item.ino }, after.ctime_ns) catch {
                            self.fail("cannot list the files of the source", .{});
                            return false;
                        };
                    }
                    if (!item.matches(after)) {
                        self.fail("source changed while copying: {s}", .{tailOf(sp)});
                        return false;
                    }
                },
                .link => if (!self.copyLink(item.target, dp, false)) return false,
                .other => {
                    self.fail("unsupported source entry was not copied: {s}", .{tailOf(sp)});
                    return false;
                },
            }
            if (twins.isSet(at)) if (self.statProbe(.dst, stat_arena.allocator(), dp)) |there| {
                placed.put(self.allocator, .{ there.dev, there.ino }, name) catch {
                    self.fail("cannot compare the names in {s}", .{tailOf(src_root)});
                    return false;
                };
            };
        }
        if (unlinked.count() > 0) for (manifest.items.items) |*item| {
            if (unlinked.get(.{ item.dev, item.ino })) |ctime| item.ctime_ns = ctime;
        };
        var i = manifest.items.items.len;
        while (i > 0) {
            i -= 1;
            const item = &manifest.items.items[i];
            if (item.kind != .dir or !(private or ours.isSet(i))) continue;
            var sbuf: [4096]u8 = undefined;
            var dbuf: [4096]u8 = undefined;
            const sp = treePath(&sbuf, src_root, item.rel) orelse continue;
            const dp = treePath(&dbuf, dst_root, item.rel) orelse continue;
            _ = self.giveRights(sp, dp, item.mode, item.mode_alone);
            self.dst.utimens(dp, item.atime_ms, item.mtime_ms) catch {};
        }
        if (!private and !root_ours) return true;
        _ = self.giveRights(src_root, dst_root, root.mode, root.mode_alone);
        self.dst.utimens(dst_root, root.atime_ms, root.mtime_ms) catch {};
        return true;
    }

    /// Copy everything, have it on the disk, and see that the source is still what was copied.
    fn copyAll(self: *CrossCopy, spec: Spec, manifest: *Manifest, root: *fsdrive.Entry, src_root: []const u8, dst_root: []const u8, many: bool) bool {
        if (many) self.settleLater(if (!self.staged and self.present(.dst, dst_root) orelse true) dst_root else self.home[1]);
        // What was moved by name already is done.
        self.progress.total = self.progress.done + if (std.mem.eql(u8, root.kind, "file")) root.size else manifest.total;
        self.progress.entries_total = self.progress.entries_done + if (std.mem.eql(u8, root.kind, "dir")) manifest.files else 1;
        self.progress.emitNow();
        const no_replace = spec.no_replace and !self.staged;
        const copied = switch (manifestKind(root.kind)) {
            .file => self.copyFile(src_root, dst_root, root.size, spec.@"resume", no_replace, false),
            .link => self.copyLink(root.target orelse {
                self.fail("source symlink has no readable target: {s}", .{tailOf(src_root)});
                return false;
            }, dst_root, no_replace) and self.progress.entryDone(),
            else => self.copyManifest(manifest, src_root, dst_root, root.*, spec.@"resume", no_replace, self.staged),
        };
        if (copied) delayForTest("SKETERM_FSJOB_PRE_SYNC_DELAY_MS");
        if (!copied or !self.settle()) return false;
        if (std.mem.eql(u8, root.kind, "dir")) return self.validateManifest(manifest, src_root, root.*);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const current = self.statRequired(.src, arena.allocator(), src_root) orelse return false;
        if ((self.replaced_own or self.touched) and manifest.items.items[0].matchesTwin(current)) root.ctime_ns = current.ctime_ns;
        if (rootMatches(root.*, current)) return true;
        self.fail("source changed while it was copied: {s}", .{tailOf(src_root)});
        return false;
    }

    fn rootMatches(expected: fsdrive.Entry, current: fsdrive.Entry) bool {
        if (manifestKind(expected.kind) != manifestKind(current.kind) or expected.mode != current.mode or
            expected.dev != current.dev or expected.ino != current.ino or
            expected.mtime_ns != current.mtime_ns or expected.ctime_ns != current.ctime_ns)
            return false;
        if (std.mem.eql(u8, expected.kind, "file") and expected.size != current.size) return false;
        if (std.mem.eql(u8, expected.kind, "link"))
            return std.mem.eql(u8, expected.target orelse "", current.target orelse "");
        return true;
    }

    fn validateManifest(self: *CrossCopy, expected: *const Manifest, src_root: []const u8, root: fsdrive.Entry) bool {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const current_root = self.statRequired(.src, arena.allocator(), src_root) orelse return false;
        if (!rootMatches(root, current_root)) {
            self.fail("source root changed while it was copied: {s}", .{tailOf(src_root)});
            return false;
        }
        var current = Manifest{ .allocator = self.allocator };
        defer current.deinit();
        if (!self.buildManifest(&current, src_root, "")) return false;
        current.sort();
        if (current.items.items.len != expected.items.items.len) {
            self.fail("source tree changed while it was copied: entry count differs", .{});
            return false;
        }
        for (expected.items.items, current.items.items) |*want, *got| {
            if (!std.mem.eql(u8, want.rel, got.rel) or want.kind != got.kind or want.size != got.size or
                want.mode != got.mode or want.mtime_ns != got.mtime_ns or want.ctime_ns != got.ctime_ns or
                want.dev != got.dev or want.ino != got.ino or !std.mem.eql(u8, want.target, got.target))
            {
                self.fail("source tree changed while it was copied near {s}", .{tailOf(want.rel)});
                return false;
            }
        }
        return true;
    }

    fn fingerprint(root: fsdrive.Entry, manifest: *const Manifest) [Sha256.digest_length * 2]u8 {
        var hasher = Sha256.init(.{});
        // Renaming the root itself updates ctime on Linux. Identity,
        // content/target, mode, and mtime remain stable across the
        // quarantine rename and still detect a captured replacement.
        stampEntry(&hasher, "", root.kind, root.size, root.mode, root.mtime_ns, 0, root.dev, root.ino, root.target orelse "");
        for (manifest.items.items) |*item| {
            if (item.rel.len == 0) continue;
            stampEntry(&hasher, item.rel, @tagName(item.kind), item.size, item.mode, item.mtime_ns, item.ctime_ns, item.dev, item.ino, item.target);
        }
        var digest: [Sha256.digest_length]u8 = undefined;
        hasher.final(&digest);
        var hex: [Sha256.digest_length * 2]u8 = undefined;
        for (digest, 0..) |b, i|
            _ = std.fmt.bufPrint(hex[i * 2 ..][0..2], "{x:0>2}", .{b}) catch unreachable;
        return hex;
    }

    fn durableMatchesRoot(durable: CrossDurable, root: fsdrive.Entry) bool {
        return durable.source_kind.len > 0 and
            std.mem.eql(u8, durable.source_kind, root.kind) and
            durable.source_dev == root.dev and durable.source_ino == root.ino;
    }

    fn snapshotMatches(self: *CrossCopy, path: []const u8, durable: CrossDurable) bool {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const root = self.statProbe(.src, arena.allocator(), path) orelse return false;
        if (!durableMatchesRoot(durable, root)) return false;
        var manifest = Manifest{ .allocator = self.allocator };
        defer manifest.deinit();
        if (std.mem.eql(u8, root.kind, "dir")) {
            if (!self.buildManifest(&manifest, path, "")) return false;
            manifest.sort();
        } else manifest.append("", root) catch return false;
        const got = fingerprint(root, &manifest);
        return durable.fingerprint.len == got.len and std.mem.eql(u8, durable.fingerprint, &got);
    }

    fn verifyDestination(self: *CrossCopy, manifest: *const Manifest, src_root: []const u8, dst_root: []const u8, root: fsdrive.Entry) bool {
        if (std.mem.eql(u8, root.kind, "file")) {
            const sh = self.hashCached(.src, src_root) orelse return false;
            const dh = self.hashCached(.dst, dst_root) orelse return false;
            if (!std.mem.eql(u8, &sh, &dh)) {
                self.fail("destination no longer proves copied file {s}", .{tailOf(dst_root)});
                return false;
            }
            return true;
        }
        if (std.mem.eql(u8, root.kind, "link")) {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const dest = self.statRequired(.dst, arena.allocator(), dst_root) orelse return false;
            if (!std.mem.eql(u8, dest.kind, "link") or
                !std.mem.eql(u8, dest.target orelse "", root.target orelse ""))
            {
                self.fail("destination no longer proves copied link {s}", .{tailOf(dst_root)});
                return false;
            }
            return true;
        }
        var root_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer root_arena.deinit();
        const dst_root_stat = self.statRequired(.dst, root_arena.allocator(), dst_root) orelse return false;
        if (!std.mem.eql(u8, dst_root_stat.kind, "dir")) {
            self.fail("destination no longer proves copied directory {s}", .{tailOf(dst_root)});
            return false;
        }
        self.folders.clearRetainingCapacity();
        for (manifest.items.items) |*item| {
            var sbuf: [4096]u8 = undefined;
            var dbuf: [4096]u8 = undefined;
            const sp = treePath(&sbuf, src_root, item.rel) orelse return false;
            const dp = treePath(&dbuf, dst_root, item.rel) orelse return false;
            const folder = self.folders.addOne(self.allocator) catch return false;
            folder.* = .{};
            if (!self.verifyEntry(item, sp, dp, false, folder)) return false;
        }
        return true;
    }

    /// One entry of `verifyDestination`; `from_disk` does not believe what is only in memory there.
    fn verifyEntry(self: *CrossCopy, item: *const ManifestItem, sp: []const u8, dp: []const u8, from_disk: bool, folder: *Folder) bool {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        switch (item.kind) {
            .file => {
                const sh = self.hashCached(.src, sp) orelse return false;
                const dh = (if (from_disk) self.hashFound(dp) else self.hashCached(.dst, dp)) orelse return false;
                if (!std.mem.eql(u8, &sh, &dh)) {
                    self.fail("destination no longer proves copied file {s}", .{tailOf(dp)});
                    return false;
                }
            },
            .link => {
                const dest = self.statRequired(.dst, arena.allocator(), dp) orelse return false;
                if (!std.mem.eql(u8, dest.kind, "link") or
                    !std.mem.eql(u8, dest.target orelse "", item.target))
                {
                    self.fail("destination no longer proves copied link {s}", .{tailOf(dp)});
                    return false;
                }
            },
            .dir => {
                const dest = self.statRequired(.dst, arena.allocator(), dp) orelse return false;
                if (!std.mem.eql(u8, dest.kind, "dir")) {
                    self.fail("destination no longer proves copied directory {s}", .{tailOf(dp)});
                    return false;
                }
                folder.* = .{ .id = .{ dest.dev, dest.ino }, .atime_ms = dest.atime_ms, .mtime_ms = dest.mtime_ms };
            },
            .other => return false,
        }
        return true;
    }

    fn destinationShapeMatches(self: *CrossCopy, expected: *const Manifest, dst_root: []const u8) bool {
        var actual = Manifest{ .allocator = self.allocator };
        defer actual.deinit();
        if (!self.buildManifestSide(.dst, &actual, dst_root, "")) return false;
        actual.sort();
        if (actual.items.items.len != expected.items.items.len) return false;
        for (expected.items.items, actual.items.items) |*want, *got| {
            if (!std.mem.eql(u8, want.rel, got.rel) or want.kind != got.kind) return false;
            if (want.kind == .file and want.size != got.size) return false;
            if (want.kind == .link and !std.mem.eql(u8, want.target, got.target)) return false;
        }
        return true;
    }

    fn quarantineSource(self: *CrossCopy, src_path: []const u8, durable: CrossDurable) bool {
        while (true) {
            self.src.renameNoReplace(src_path, durable.quarantine) catch |err| {
                if (isTransportError(err)) {
                    if (!self.reconnect(.src)) return false;
                } else if (err == fsdrive.Error.BadRequest) {
                    self.fail("source host cannot atomically quarantine a move source", .{});
                    return false;
                } else {
                    const detail = self.src.lastErr();
                    if (std.mem.indexOf(u8, detail, "EXIST") == null and
                        std.mem.indexOf(u8, detail, "NOENT") == null)
                    {
                        self.failOp(.src, "quarantine", src_path, err);
                        return false;
                    }
                }
                // Rename may have committed before its reply was lost.
                // Only the persisted source snapshot can claim the
                // quarantine; an unrelated collision is never removed.
                if (self.snapshotMatches(durable.quarantine, durable)) {
                    self.hashRefreshAfterRename(.src, durable.quarantine);
                    return true;
                }
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                if (self.statProbe(.src, arena.allocator(), durable.quarantine) != null) {
                    self.fail("source quarantine collision; retained both paths", .{});
                    return false;
                }
                _ = arena.reset(.retain_capacity);
                if (self.statProbe(.src, arena.allocator(), src_path) == null) {
                    self.fail("source disappeared before it could be quarantined", .{});
                    return false;
                }
                continue;
            };
            self.hashRefreshAfterRename(.src, durable.quarantine);
            return true;
        }
    }

    fn restoreQuarantine(self: *CrossCopy, src_path: []const u8, quarantine: []const u8) bool {
        while (true) {
            self.src.renameNoReplace(quarantine, src_path) catch |err| {
                if (isTransportError(err)) {
                    if (!self.reconnect(.src)) return false;
                    continue;
                }
                self.fail("could not restore source; retained it at {s}", .{quarantine});
                return false;
            };
            return true;
        }
    }

    /// Whether something is at `path`; null when that cannot be told.
    fn present(self: *CrossCopy, side: Side, path: []const u8) ?bool {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        if (self.statProbe(side, arena.allocator(), path) != null) return true;
        return if (isNoEnt(self.fsOf(side))) false else null;
    }

    /// Whether the destination is the source itself, reached another way: over a
    /// network mount or under another host name. Deleting the source deletes the
    /// copy then. Such a mount answers from memory about whatever it saw before,
    /// so only names it never saw can tell: the one the source has now, beside
    /// the destination, and a new one inside a destination that is the root of
    /// its disk, with nothing of that disk beside it. Null when it cannot be told.
    fn isSource(self: *CrossCopy, src_path: []const u8, quarantine: []const u8, dst_path: []const u8) ?bool {
        const hidden = std.fs.path.basename(quarantine);
        const parent = std.fs.path.dirname(dst_path) orelse return null;
        var buf: [4096]u8 = undefined;
        // Under another name in the same folder it is a second file.
        if (std.ascii.eqlIgnoreCase(std.fs.path.basename(dst_path), std.fs.path.basename(src_path)) and
            (self.present(.dst, treePath(&buf, parent, hidden) orelse return null) orelse return null)) return true;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const root = self.statProbe(.dst, arena.allocator(), dst_path) orelse return null;
        const above = self.statProbe(.dst, arena.allocator(), parent) orelse return null;
        if (!std.mem.eql(u8, root.kind, "dir")) return false;
        if (root.dev == above.dev and !self.wasFound(null)) return false;
        const mark = treePath(&buf, dst_path, hidden) orelse return null;
        if (!self.putMark(mark)) return null;
        defer self.dropMark(mark);
        var there: [4096]u8 = undefined;
        return self.present(.src, treePath(&there, quarantine, hidden) orelse return null);
    }

    /// Whether the entry `at` of the manifest (null: the root) was at the destination already, or is a folder with a
    /// file that was. Without `trusted` an earlier attempt copied, and nothing can have been where none may be replaced.
    fn wasFound(self: *const CrossCopy, at: ?usize) bool {
        const set = self.trusted orelse return !self.no_replace;
        return set.isSet(at orelse set.bit_length - 1);
    }

    /// Make the folder `mark`. One that a killed attempt left there does as well.
    fn putMark(self: *CrossCopy, mark: []const u8) bool {
        const lazy = self.dst.lazy;
        self.dst.lazy = self.waits(mark);
        defer self.dst.lazy = lazy;
        self.dst.mkdir(mark) catch |err|
            return err == fsdrive.Error.FsOpFailed and std.mem.indexOf(u8, self.dst.lastErr(), "EXIST") != null;
        return true;
    }

    /// Remove it, for good once the disk is synced: `rmdir` alone would let a power cut bring it back.
    fn dropMark(self: *CrossCopy, mark: []const u8) void {
        const lazy = self.dst.lazy;
        self.dst.lazy = self.waits(mark);
        defer self.dst.lazy = lazy;
        self.dst.deletePath(mark) catch {};
        self.unsettled = self.unsettled or self.dst.lazy;
    }

    /// Whether the source can be deleted after the copy. A disk mounted in it
    /// would be emptied too; a read-only snapshot would stay, half moved. Of
    /// another computer the mount table is not known, but a folder that begins
    /// another device and is not the top of a btrfs volume is mounted.
    fn mayMove(self: *CrossCopy, manifest: *const Manifest, root: fsdrive.Entry, src_root: []const u8) bool {
        const name = std.fs.path.basename(src_root);
        var buf: [4096]u8 = undefined;
        if (self.src_host.len == 0 and !std.mem.eql(u8, root.kind, "link")) if (mounts.within(pathz.pathZ(&buf, src_root) catch return true, &buf)) |mounted|
            return self.cannotMove(std.fs.path.basename(mounted), "a disk of its own");
        if (std.mem.eql(u8, root.kind, "dir") and root.ino == fsserve.BTRFS_VOLUME_INO and self.readOnlySource(src_root))
            return self.cannotMove(name, "a read-only snapshot");
        if (self.readOnlySource(std.fs.path.dirname(src_root) orelse "/")) {
            self.fail("{s} is in a read-only snapshot or disk; copy it instead, nothing was moved", .{name});
            return false;
        }
        for (manifest.items.items) |*item| {
            if (item.kind != .dir) continue;
            const above = if (std.fs.path.dirname(item.rel)) |rel| manifest.items.items[manifest.indexOf(rel) orelse continue].dev else root.dev;
            if (item.dev == above) continue;
            if (self.src_host.len != 0 and item.ino != fsserve.BTRFS_VOLUME_INO) return self.cannotMove(tailOf(item.rel), "a disk of its own");
            if (self.readOnlySource(treePath(&buf, src_root, item.rel) orelse continue)) return self.cannotMove(tailOf(item.rel), "a read-only snapshot");
        }
        return true;
    }

    fn cannotMove(self: *CrossCopy, name: []const u8, what: []const u8) bool {
        self.fail("{s} is {s}; copy the folder instead, nothing was moved", .{ name, what });
        return false;
    }

    fn readOnlySource(self: *CrossCopy, path: []const u8) bool {
        self.src.access(path, @intCast(c.W_OK)) catch |err|
            return err == fsdrive.Error.FsOpFailed and std.mem.indexOf(u8, self.src.lastErr(), "ROFS") != null;
        return false;
    }

    const Folders = movetree.Folders;

    fn ownFolders(self: *CrossCopy, own: *Folders, manifest: *const Manifest, root: fsdrive.Entry) bool {
        const ok = blk: {
            own.put(self.allocator, .{ root.dev, root.ino }, {}) catch break :blk false;
            for (manifest.items.items) |*item| {
                if (item.kind == .dir) own.put(self.allocator, .{ item.dev, item.ino }, {}) catch break :blk false;
            }
            break :blk true;
        };
        if (!ok) self.fail("cannot list the folders of the source", .{});
        return ok;
    }

    fn nothingMoved(self: *CrossCopy, what: []const u8, where: []const u8, sure: bool) bool {
        self.fail("nothing was moved: {s} {s} {s} itself, reached another way", .{ if (where.len > 0 and where[0] == '/') std.fs.path.basename(where) else tailOf(where), if (sure) "is" else "may be", what });
        return false;
    }

    const Overlap = struct { rel: []const u8, sure: bool };

    /// Something in the destination that is a part of the source, so that deleting the source would delete it: a
    /// folder mounted there, or the source seen from above. Of a file `copyFile` asked when it found it. This asks
    /// only about folders that begin another disk, have the number of a source folder or hold a file that this did
    /// not write, since a server can show a folder twice; and by names that no mount has seen before.
    fn folderWithin(self: *CrossCopy, manifest: *const Manifest, root: fsdrive.Entry, src_path: []const u8, quarantine: []const u8, dst_path: []const u8) ?Overlap {
        const hidden = std.fs.path.basename(quarantine);
        const name = std.fs.path.basename(src_path);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const top = self.statProbe(.dst, a, dst_path) orelse return .{ .rel = name, .sure = false };
        // A server may show the file that a link leads to. Whether that is the source
        // shows when it is opened; what it was before is only remembered.
        for (manifest.items.items, 0..) |*item, i| {
            if (item.kind != .file or !self.wasFound(i)) continue;
            var path: [2][4096]u8 = undefined;
            const there = treePath(&path[0], dst_path, item.rel) orelse continue;
            if (self.here() and platform.pathOnOwnDisk(pathz.pathZ(&path[1], there) catch continue)) continue;
            while (true) {
                var byte: std.ArrayList(u8) = .empty;
                defer byte.deinit(self.dst.allocator);
                _ = self.dst.read(there, 0, 1, &byte) catch |err| {
                    if (isTransportError(err) and self.reconnect(.dst)) continue;
                    return .{ .rel = item.rel, .sure = isNoEnt(self.dst) };
                };
                break;
            }
        }
        var own: Folders = .empty;
        defer own.deinit(self.allocator);
        if (!self.ownFolders(&own, manifest, root)) return .{ .rel = name, .sure = false };
        var buf: [4096]u8 = undefined;
        var sub: [4096]u8 = undefined;
        var marked: std.ArrayListUnmanaged(usize) = .empty;
        // The folder is as old as before: a later look at it compares times.
        defer for (marked.items) |i| {
            const rel = manifest.items.items[i].rel;
            self.dropMark(treePath(&buf, treePath(&sub, dst_path, rel) orelse continue, hidden) orelse continue);
            self.dst.utimens(treePath(&buf, dst_path, rel) orelse continue, self.folders.items[i].atime_ms, self.folders.items[i].mtime_ms) catch {};
        };
        // All of these before the first mark, which has the same name.
        for (manifest.items.items) |*item| {
            if (item.kind != .dir or !std.ascii.eqlIgnoreCase(std.fs.path.basename(item.rel), name)) continue;
            const maybe = Overlap{ .rel = item.rel, .sure = false };
            const beside = if (std.fs.path.dirname(item.rel)) |parent| treePath(&sub, dst_path, parent) orelse return maybe else dst_path;
            const seen = treePath(&buf, beside, hidden) orelse return maybe;
            // An empty one is a mark that a killed attempt left; the source has at least this folder in it.
            self.dropMark(seen);
            if (self.present(.dst, seen) orelse return maybe) return .{ .rel = item.rel, .sure = true };
        }
        for (manifest.items.items, self.folders.items, 0..) |*item, folder, i| {
            if (item.kind != .dir) continue;
            const maybe = Overlap{ .rel = item.rel, .sure = false };
            const parent = std.fs.path.dirname(item.rel) orelse "";
            const above = if (parent.len == 0) top.dev else self.folders.items[manifest.indexOf(parent) orelse return maybe].id[0];
            if (folder.id[0] == above and !own.contains(folder.id) and !self.wasFound(i)) continue;
            marked.append(a, i) catch return maybe;
            if (!self.putMark(treePath(&buf, treePath(&sub, dst_path, item.rel) orelse return maybe, hidden) orelse return maybe)) return maybe;
        }
        if (marked.items.len == 0) return null;
        const first = manifest.items.items[marked.items[0]].rel;
        if (self.present(.src, treePath(&buf, quarantine, hidden) orelse return .{ .rel = first, .sure = false }) orelse
            return .{ .rel = first, .sure = false }) return .{ .rel = first, .sure = true };
        for (manifest.items.items) |*item| {
            if (item.kind != .dir) continue;
            const maybe = Overlap{ .rel = first, .sure = false };
            const there = treePath(&buf, treePath(&sub, quarantine, item.rel) orelse return maybe, hidden) orelse return maybe;
            if (self.present(.src, there) orelse return maybe) return .{ .rel = first, .sure = true };
        }
        return null;
    }

    fn deleteOwnedDestinationPath(self: *CrossCopy, path: []const u8) bool {
        while (true) {
            self.dst.deletePath(path) catch |err| {
                if (err == fsdrive.Error.FsOpFailed and isNoEnt(self.dst)) return true;
                if (isTransportError(err)) {
                    if (!self.reconnect(.dst)) return false;
                    continue;
                }
                self.failOp(.dst, "remove canceled staging path", path, err);
                return false;
            };
            return true;
        }
    }

    /// Take from a stage an earlier attempt left what the source no longer has,
    /// or has as something else: the copy only adds, and an entry too many
    /// would fail every later attempt at the final check.
    ///
    /// A disk that is not mounted leaves an empty folder, or another one than
    /// the copy began with (`same_source`): what came from it is not dropped for
    /// that. The disk may also be back under other numbers, so another folder
    /// that has everything is fine; its content is compared like any other.
    fn pruneStage(self: *CrossCopy, manifest: *const Manifest, src_root: []const u8, stage: []const u8, same_source: bool) bool {
        if (!same_source and !manifest.occupied("")) return self.sourceGone(src_root, same_source);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const root = self.statProbe(.dst, arena.allocator(), stage) orelse return !self.retryable_transport;
        if (!std.mem.eql(u8, root.kind, "dir")) return self.deleteOwnedDestinationPath(stage);
        var have = Manifest{ .allocator = self.allocator };
        defer have.deinit();
        if (!self.buildManifestSide(.dst, &have, stage, "")) return false;
        have.sort();
        for (have.items.items) |*item| {
            if (manifest.wants(item)) continue;
            const parent = std.fs.path.dirname(item.rel) orelse "";
            if (parent.len != 0 and manifest.kindOf(parent) != .dir) continue; // goes, or stays, with that
            if (!same_source) return self.sourceGone(src_root, same_source);
            if (!manifest.occupied(parent)) return self.sourceGone(if (parent.len == 0) src_root else parent, same_source);
        }
        // Children sort after their folder, so backwards empties it first.
        var i = have.items.items.len;
        while (i > 0) {
            i -= 1;
            const item = &have.items.items[i];
            if (manifest.wants(item)) continue;
            var path_buf: [4096]u8 = undefined;
            const path = treePath(&path_buf, stage, item.rel) orelse {
                self.fail("destination staging path is too long: {s}", .{tailOf(stage)});
                return false;
            };
            if (!self.deleteOwnedDestinationPath(path)) return false;
        }
        return true;
    }

    fn sourceGone(self: *CrossCopy, path: []const u8, same_source: bool) bool {
        self.fail("{s} is {s}; is its disk mounted? What has arrived is kept. To copy it as it is now, dismiss this and copy again", .{
            std.fs.path.basename(path), if (same_source) "empty now" else "not the folder this copy began with",
        });
        return false;
    }

    /// Remove the journaled no-replace stage without following symlinks.
    fn removeDestinationStage(self: *CrossCopy, stage: []const u8) bool {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const before = self.fail_len;
        if (self.statProbe(.dst, arena.allocator(), stage)) |root| {
            if (std.mem.eql(u8, root.kind, "dir")) {
                var manifest = Manifest{ .allocator = self.allocator };
                defer manifest.deinit();
                if (!self.buildManifestSide(.dst, &manifest, stage, "")) return false;
                var i = manifest.items.items.len;
                while (i > 0) {
                    i -= 1;
                    var child_buf: [4096]u8 = undefined;
                    const child = treePath(&child_buf, stage, manifest.items.items[i].rel) orelse {
                        self.fail("destination staging path is too long: {s}", .{tailOf(stage)});
                        return false;
                    };
                    if (!self.deleteOwnedDestinationPath(child)) return false;
                }
            }
            if (!self.deleteOwnedDestinationPath(stage)) return false;
        } else if (isNoEnt(self.dst)) {
            self.fail_len = before;
        } else return false;

        // A root file is copied through this sibling before it is
        // renamed to `stage`; cancellation can arrive between those two.
        var part_buf: [4096]u8 = undefined;
        const part = std.fmt.bufPrint(&part_buf, "{s}" ++ PART_SUFFIX, .{stage}) catch {
            self.fail("destination staging path is too long: {s}", .{tailOf(stage)});
            return false;
        };
        if (!self.deleteOwnedDestinationPath(part)) return false;
        const link_part = std.fmt.bufPrint(&part_buf, "{s}" ++ LINK_PART_SUFFIX ++ "-{d}", .{ stage, self.job_id }) catch return false;
        if (!self.deleteOwnedDestinationPath(link_part)) return false;
        const legacy_link_part = std.fmt.bufPrint(&part_buf, "{s}" ++ LINK_PART_SUFFIX, .{stage}) catch return false;
        return self.deleteOwnedDestinationPath(legacy_link_part);
    }

    fn removeCanceledPartials(self: *CrossCopy, src_root: []const u8, dst_root: []const u8) bool {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const root = self.statRequired(.src, arena.allocator(), src_root) orelse return false;
        var manifest = Manifest{ .allocator = self.allocator };
        defer manifest.deinit();
        if (std.mem.eql(u8, root.kind, "dir")) {
            if (!self.buildManifest(&manifest, src_root, "")) return false;
        } else {
            manifest.append("", root) catch {
                self.fail("cannot enumerate canceled transfer staging", .{});
                return false;
            };
        }
        for (manifest.items.items) |*item| {
            var dst_buf: [4096]u8 = undefined;
            const destination = if (item.rel.len == 0)
                dst_root
            else
                treePath(&dst_buf, dst_root, item.rel) orelse {
                    self.fail("destination staging path is too long: {s}", .{tailOf(dst_root)});
                    return false;
                };
            var part_buf: [4096]u8 = undefined;
            const part = switch (item.kind) {
                .file => std.fmt.bufPrint(&part_buf, "{s}" ++ PART_SUFFIX, .{destination}),
                .link => std.fmt.bufPrint(&part_buf, "{s}" ++ LINK_PART_SUFFIX ++ "-{d}", .{ destination, self.job_id }),
                else => continue,
            } catch {
                self.fail("destination staging path is too long: {s}", .{tailOf(destination)});
                return false;
            };
            if (!self.deleteOwnedDestinationPath(part)) return false;
            if (item.kind == .link) {
                const legacy = std.fmt.bufPrint(&part_buf, "{s}" ++ LINK_PART_SUFFIX, .{destination}) catch return false;
                if (!self.deleteOwnedDestinationPath(legacy)) return false;
            }
        }
        return true;
    }

    const InstallRename = enum { installed, transport, canceled, failed };

    /// The exclusive final rename, serialized against cancellation when
    /// the job is journaled.
    fn installRename(self: *CrossCopy, spec: Spec, stage: []const u8, dst_root: []const u8) InstallRename {
        if (spec.job_id != 0 and spec.journal_dir.len > 0) {
            const guard = fsjournal.lockControl(spec.journal_dir, spec.job_id) catch {
                self.fail("cannot lock staged destination install: {s}", .{tailOf(dst_root)});
                return .failed;
            };
            defer guard.release();
            if (fsjournal.cancelRequested(spec.journal_dir, spec.job_id)) {
                fsjob.durable_state.cancel_requested = true;
                return .canceled;
            }
            return self.installRenameOnce(stage, dst_root);
        }
        return self.installRenameOnce(stage, dst_root);
    }

    fn installRenameOnce(self: *CrossCopy, stage: []const u8, dst_root: []const u8) InstallRename {
        self.dst.lazy = self.waits(dst_root); // `run` has it synced
        defer self.dst.lazy = false;
        self.dst.renameNoReplace(stage, dst_root) catch |err| {
            if (isTransportError(err)) return .transport;
            if (std.mem.indexOf(u8, self.dst.lastErr(), "EXIST") != null)
                self.failKind("exists", "destination exists: {s}", .{tailOf(dst_root)});
            self.failOp(.dst, "install", dst_root, err);
            return .failed;
        };
        self.hashRefreshAfterRename(.dst, dst_root);
        return .installed;
    }

    fn installStagedRoot(self: *CrossCopy, spec: Spec, manifest: *const Manifest, src_root: []const u8, stage: []const u8, dst_root: []const u8, root: fsdrive.Entry) bool {
        while (true) {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const staged = self.statProbe(.dst, arena.allocator(), stage);
            const final = self.statProbe(.dst, arena.allocator(), dst_root);
            if (staged) |staged_root| {
                if (!std.mem.eql(u8, staged_root.kind, root.kind) or
                    (std.mem.eql(u8, root.kind, "dir") and !self.destinationShapeMatches(manifest, stage)) or
                    !self.verifyDestination(manifest, src_root, stage, root))
                {
                    self.fail("staged destination changed before install: {s}", .{tailOf(stage)});
                    return false;
                }
                if (final != null) {
                    self.failKind("exists", "destination exists: {s}", .{tailOf(dst_root)});
                    return false;
                }
                switch (self.installRename(spec, stage, dst_root)) {
                    .installed => return true,
                    .transport => {
                        // Reconnect outside the control lock: backoff can
                        // take a minute and cancellation must stay
                        // persistable meanwhile.
                        if (!self.reconnect(.dst)) return false;
                        continue;
                    },
                    .canceled, .failed => return false,
                }
            }
            if (final != null and
                (!std.mem.eql(u8, root.kind, "dir") or self.destinationShapeMatches(manifest, dst_root)) and
                self.verifyDestination(manifest, src_root, dst_root, root)) return self.installedApart(src_root, dst_root, root);
            self.fail("staged destination vanished before install: {s}", .{tailOf(stage)});
            return false;
        }
    }

    /// Whether the hidden folder, or the copy that became of it, is the whole source as it is now, as the record says.
    /// Null when that cannot be told.
    fn stageHolds(self: *CrossCopy, manifest: *const Manifest, src_root: []const u8, dst_root: []const u8, durable: CrossDurable, root: fsdrive.Entry) ?bool {
        if (durable.fingerprint.len == 0 or (self.move and !durableMatchesRoot(durable, root))) return false;
        const at = for ([_][]const u8{ durable.destination_stage, dst_root }) |path| {
            if (self.present(.dst, path) orelse {
                self.fail("cannot inspect {s} on {s}", .{ tailOf(path), self.hostLabel(.dst) });
                return null;
            }) break path;
        } else return false;
        if (at.ptr == dst_root.ptr and std.mem.eql(u8, root.kind, "dir")) _ = self.dropLooks(at);
        const holds = (!std.mem.eql(u8, root.kind, "dir") or self.destinationShapeMatches(manifest, at)) and
            self.verifyDestination(manifest, src_root, at, root);
        if (self.retryable_transport) return null;
        self.fail_len = 0;
        return holds;
    }

    /// A program that saves a file puts another one in its place, and a cut that is tried again takes that one: what
    /// is deleted is what was copied, whatever its number. Not where the number may tell that the file was moved.
    /// @return false when that could not be saved.
    fn adoptSaved(self: *CrossCopy, spec: Spec, durable: *CrossDurable) bool {
        if (!std.mem.eql(u8, durable.source_kind, "file") or (self.oneHost() and !self.no_replace)) return true;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const now = self.statProbe(.src, arena.allocator(), spec.src) orelse return true;
        if (!std.mem.eql(u8, now.kind, "file") or durableMatchesRoot(durable.*, now)) return true;
        if (self.statProbe(.dst, arena.allocator(), spec.dst)) |there| if (durableMatchesRoot(durable.*, there)) return true;
        durable.source_dev = now.dev;
        durable.source_ino = now.ino;
        return persistCrossPhase(spec, spec.phase, &self.progress, durable.*);
    }

    /// Whether the copy found at its final name, with the stage gone, is not the source reached another way. The
    /// rename of this job left it so, which is why only a clear yes counts against it.
    fn installedApart(self: *CrossCopy, src_root: []const u8, dst_root: []const u8, root: fsdrive.Entry) bool {
        if (!self.move) return true;
        if (self.surely(switch (manifestKind(root.kind)) {
            .dir => self.oneFolder(src_root, dst_root),
            .file => self.oneFile(src_root, dst_root),
            else => false,
        })) return self.nothingMoved("the source", dst_root, true);
        return !self.retryable_transport;
    }

    fn isNoEnt(fs: *const fsdrive.Fs) bool {
        return noEntDetail(fs.lastErr());
    }

    fn noEntDetail(detail: []const u8) bool {
        return std.mem.indexOf(u8, detail, "NOENT") != null;
    }

    /// A transport can die after the source daemon applied deletion but
    /// before its reply arrived. Retrying then returns NOENT, which is
    /// the successful idempotent outcome rather than data loss.
    fn deleteSourcePath(self: *CrossCopy, path: []const u8, kind: ManifestKind, dev: u64, ino: u64) bool {
        while (true) {
            self.src.deletePath(path) catch |err| {
                if (err == fsdrive.Error.FsOpFailed and isNoEnt(self.src)) return true;
                if (!isTransportError(err)) {
                    self.failOp(.src, "delete", path, err);
                    return false;
                }
                if (!self.reconnect(.src)) return false;
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                const current = self.statProbe(.src, arena.allocator(), path) orelse {
                    if (isNoEnt(self.src)) return true;
                    self.fail("cannot resolve ambiguous source deletion: {s}", .{tailOf(path)});
                    return false;
                };
                if (manifestKind(current.kind) != kind or current.dev != dev or current.ino != ino) {
                    self.fail("source deletion encountered replacement content; retained it: {s}", .{tailOf(path)});
                    return false;
                }
                continue;
            };
            return true;
        }
    }

    fn deleteCopiedFile(self: *CrossCopy, item: *const ManifestItem, src_path: []const u8, dst_path: []const u8) bool {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const current = self.statProbe(.src, arena.allocator(), src_path) orelse {
            if (isNoEnt(self.src)) return true;
            self.fail("cannot prove source before deletion: {s}", .{tailOf(src_path)});
            return false;
        };
        // The content is compared below, whatever changed the entry.
        if (!item.matchesTwin(current)) {
            self.fail("source changed after it was copied; left in place: {s}", .{tailOf(src_path)});
            return false;
        }
        const changed_ns = current.ctime_ns;
        if (item.kind == .file) {
            const sh = self.hashCached(.src, src_path) orelse return false;
            const dh = self.hashCached(.dst, dst_path) orelse return false;
            if (!std.mem.eql(u8, &sh, &dh)) {
                self.fail("source changed after it was copied; left in place: {s}", .{tailOf(src_path)});
                return false;
            }
        } else if (item.kind == .link) {
            var dst_arena = std.heap.ArenaAllocator.init(self.allocator);
            defer dst_arena.deinit();
            const dest = self.statRequired(.dst, dst_arena.allocator(), dst_path) orelse return false;
            if (!std.mem.eql(u8, dest.kind, "link") or
                !std.mem.eql(u8, dest.target orelse "", item.target))
            {
                self.fail("destination does not prove copied link {s}", .{tailOf(dst_path)});
                return false;
            }
        }
        _ = arena.reset(.retain_capacity);
        const final_source = self.statProbe(.src, arena.allocator(), src_path) orelse {
            if (isNoEnt(self.src)) return true;
            self.fail("cannot re-check source before deletion: {s}", .{tailOf(src_path)});
            return false;
        };
        if (!item.matchesTwin(final_source) or final_source.ctime_ns != changed_ns) {
            self.fail("source changed after it was copied; left in place: {s}", .{tailOf(src_path)});
            return false;
        }
        return self.deleteSourcePath(src_path, item.kind, item.dev, item.ino);
    }

    fn deleteManifest(self: *CrossCopy, manifest: *const Manifest, src_root: []const u8, dst_root: []const u8, root: fsdrive.Entry) bool {
        var i = manifest.items.items.len;
        while (i > 0) {
            i -= 1;
            const item = &manifest.items.items[i];
            var sbuf: [4096]u8 = undefined;
            var dbuf: [4096]u8 = undefined;
            const sp = treePath(&sbuf, src_root, item.rel) orelse return false;
            const dp = treePath(&dbuf, dst_root, item.rel) orelse return false;
            if (item.kind == .dir) {
                // rmdir refuses unexpected content created after the
                // manifest validation, preserving it and failing the job.
                if (!self.deleteSourcePath(sp, item.kind, item.dev, item.ino)) return false;
            } else if (!self.deleteCopiedFile(item, sp, dp)) return false;
        }
        return self.deleteSourcePath(src_root, manifestKind(root.kind), root.dev, root.ino);
    }
};

fn timesAt(path: []const u8) ?[2]c.struct_timespec {
    var z: [4096]u8 = undefined;
    var st: c.struct_stat = undefined;
    return if (c.lstat(pathz.pathZ(&z, path) catch return null, &st) == 0) timesOf(&st) else null;
}

fn setTimes(path: []const u8, times: *const [2]c.struct_timespec) bool {
    var z: [4096]u8 = undefined;
    return c.utimensat(c.AT_FDCWD, pathz.pathZ(&z, path) catch return false, times, c.AT_SYMLINK_NOFOLLOW) == 0;
}

fn parentOf(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse "/";
}

/// Last path component plus enough parent to identify it, for error
/// text that has to fit on one line.
fn tailOf(path: []const u8) []const u8 {
    if (path.len <= 72) return path;
    return path[path.len - 72 ..];
}

/// Test hook that widens the durable deletion boundary for crash injection.
fn delayDeletingForTest() void {
    delayForTest("SKETERM_FSJOB_DELETE_DELAY_MS");
}

/// Open one side, retrying the dial itself: the destination daemon may
/// still be starting, or the route may be flapping at exactly the wrong
/// moment. `max_tries` caps the attempts (0 = the full reconnect
/// budget; direct remote-to-remote submissions set a small cap so an
/// unreachable peer fails in seconds). No sleep follows the final
/// failed attempt — the caller reports it immediately.
fn connectHostFsRetrying(allocator: std.mem.Allocator, host: []const u8, side: Side, max_tries: u32, spec: Spec, allow_canceled: bool) ?fsdrive.Fs {
    var backoff = RECONNECT;
    if (max_tries != 0) backoff.limit = @min(max_tries, RECONNECT_ATTEMPTS);
    while (true) {
        if (!allow_canceled and cancelRequested(spec)) return null;
        if (connectHostFs(allocator, host)) |fs| return fs else |_| {}
        const wait_ms = backoff.fail(nowMs());
        if (backoff.exhausted()) break;
        var buf: [160]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        w.print("{s} host {s} unreachable -- retrying in {d}s", .{
            side.label(), if (host.len == 0) "local" else host, @divTrunc(wait_ms, 1000),
        }) catch {};
        emit(.{ .ev = "progress", .message = w.buffered() });
        sleepMs(@intCast(wait_ms));
    }
    return null;
}

fn makeSourceQuarantine(src: []const u8, job_id: u64, out: []u8) ?[]const u8 {
    return hiddenName(".sketerm-move-", std.fs.path.dirname(src) orelse return null, job_id, out);
}

fn makeDestinationStage(dst: []const u8, job_id: u64, out: []u8) ?[]const u8 {
    return hiddenName(".sketerm-copy-", std.fs.path.dirname(dst) orelse return null, job_id, out);
}

/// The empty folder with which `oneFolder` looks.
const LOOK_PREFIX = ".sketerm-look-";

/// A name in `folder` that nothing had before.
fn hiddenName(prefix: []const u8, folder: []const u8, job_id: u64, out: []u8) ?[]const u8 {
    var random: [16]u8 = undefined;
    if (c.getentropy(&random, random.len) != 0) return null;
    return std.fmt.bufPrint(out, "{s}/{s}{d}-{s}", .{
        if (folder.len == 1) "" else folder, prefix, job_id, &std.fmt.bytesToHex(random, .lower),
    }) catch null;
}

fn durableFromSpec(spec: Spec) CrossDurable {
    return .{
        .quarantine = spec.source_quarantine,
        .destination_stage = spec.destination_stage,
        .fingerprint = spec.source_fingerprint,
        .source_kind = spec.source_kind,
        .source_dev = spec.source_dev,
        .source_ino = spec.source_ino,
    };
}

fn cancellationSpec(spec: Spec, phase: []const u8, durable: CrossDurable, progress: *const Progress) Spec {
    var out = spec;
    out.phase = phase;
    out.source_quarantine = durable.quarantine;
    out.destination_stage = durable.destination_stage;
    out.source_fingerprint = durable.fingerprint;
    out.source_kind = durable.source_kind;
    out.source_dev = durable.source_dev;
    out.source_ino = durable.source_ino;
    out.done = progress.done;
    out.total = progress.total;
    out.resumed_from = progress.resumed;
    out.files_done = progress.entries_done;
    out.files_total = progress.entries_total;
    return out;
}

const PARTLY_MOVED = "transfer canceled; what was not moved yet is still in its place";

const DeleteCommit = enum { committed, canceled, failed };

fn commitDeleting(spec: Spec, progress: *const Progress, durable: CrossDurable) DeleteCommit {
    if (spec.job_id == 0 or spec.journal_dir.len == 0)
        return if (persistCrossPhase(spec, "deleting", progress, durable)) .committed else .failed;
    const guard = fsjournal.lockControl(spec.journal_dir, spec.job_id) catch return .failed;
    if (fsjournal.cancelRequested(spec.journal_dir, spec.job_id)) {
        guard.release();
        fsjob.durable_state.cancel_requested = true;
        return .canceled;
    }
    const saved = saveCrossPhase(spec, "deleting", progress, durable);
    guard.release();
    if (!saved) return .failed;
    emitCrossPhase("deleting", progress);
    return .committed;
}

/// Cancellation cleanup hit transport trouble: keep the durable record
/// recoverable instead of answering permanently.
fn cancelCleanupRetry(msg: []const u8) u8 {
    fsjob.durable_state.retryable_cleanup = true;
    return emitErrorKind("retryable_cleanup", msg);
}

/// The verdict every probe in the cancellation resolver shares:
/// transport trouble stays recoverable, anything else is permanent.
fn cancelOutcome(cc: *const CrossCopy, retry_msg: []const u8, permanent_msg: []const u8) u8 {
    if (cc.retryable_transport) return cancelCleanupRetry(retry_msg);
    return emitErrorKind("permanent", permanent_msg);
}

fn connectCancellationHost(allocator: std.mem.Allocator, host: []const u8) ?fsdrive.Fs {
    var backoff = CLEANUP_RECONNECT;
    while (true) {
        if (connectHostFs(allocator, host)) |fs| return fs else |_| {}
        const wait_ms = backoff.fail(nowMs());
        if (backoff.exhausted()) break;
        sleepMs(@intCast(wait_ms));
    }
    return null;
}

fn emitCanceledAfterStageCleanup(allocator: std.mem.Allocator, spec: Spec, source: *fsdrive.Fs, message: []const u8) u8 {
    if (fsjournal.phaseRank(spec.phase) >= fsjournal.phaseRank("copied"))
        return emitCanceled(message);
    var dst = connectCancellationHost(allocator, spec.dst_host) orelse {
        return cancelCleanupRetry("cancel requested; reconnecting later to remove destination staging data");
    };
    defer dst.deinit();
    var cleanup = CrossCopy{
        .allocator = allocator,
        .src = source,
        .dst = &dst,
        .journal_dir = spec.journal_dir,
        .job_id = spec.job_id,
        .src_host = spec.src_host,
        .dst_host = spec.dst_host,
        .move = true,
    };
    defer cleanup.deinitCaches();
    const cleaned = if (spec.destination_stage.len > 0)
        cleanup.removeDestinationStage(spec.destination_stage)
    else
        cleanup.removeCanceledPartials(spec.src, spec.dst);
    if (!cleaned) {
        if (cleanup.retryable_transport)
            return cancelCleanupRetry("cancel requested; reconnecting later to remove destination staging data");
        var buf: [400]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        w.print("cancel requested; destination staging data retained at {s}: {s}", .{
            spec.destination_stage,
            cleanup.failedReason(),
        }) catch return emitErrorKind("permanent", "cancel requested; destination staging data could not be removed");
        return emitErrorKind("permanent", w.buffered());
    }
    return emitCanceled(message);
}

/// Resolve a durable move cancellation without ever resuming source deletion.
fn finishMoveCancellation(allocator: std.mem.Allocator, spec: Spec) u8 {
    fsjob.durable_state.cancel_requested = true;
    const phase = fsjournal.phaseRank(spec.phase);
    if (!spec.delete_src) {
        if (spec.destination_stage.len == 0)
            return emitCanceled("transfer canceled; source left in place");
        var dst = connectCancellationHost(allocator, spec.dst_host) orelse {
            return cancelCleanupRetry("cancel requested; reconnecting later to remove destination staging data");
        };
        defer dst.deinit();
        var cleanup = CrossCopy{
            .allocator = allocator,
            .src = &dst,
            .dst = &dst,
            .journal_dir = spec.journal_dir,
            .job_id = spec.job_id,
            .src_host = spec.dst_host,
            .dst_host = spec.dst_host,
        };
        defer cleanup.deinitCaches();
        if (cleanup.removeDestinationStage(spec.destination_stage))
            return emitCanceled("transfer canceled; destination staging data removed");
        return cancelOutcome(
            &cleanup,
            "cancel requested; reconnecting later to remove destination staging data",
            "cancel requested; destination staging data could not be removed",
        );
    }
    if (phase >= fsjournal.phaseRank("source_deleted")) {
        fsjob.durable_state.progress.phase.set("source_deleted");
        emitCopyDone(&.{
            .done = spec.done,
            .total = spec.total,
            .resumed = spec.resumed_from,
            .entries_done = spec.files_done,
            .entries_total = spec.files_total,
        });
        return 0;
    }

    var src = connectCancellationHost(allocator, spec.src_host) orelse {
        return cancelCleanupRetry("cancel requested; cannot reconnect to restore the source");
    };
    defer src.deinit();
    var cc = CrossCopy{
        .allocator = allocator,
        .src = &src,
        .dst = &src,
        .journal_dir = spec.journal_dir,
        .job_id = spec.job_id,
        .src_host = spec.src_host,
        .dst_host = spec.src_host,
        .move = true,
    };
    defer cc.deinitCaches();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const durable = durableFromSpec(spec);
    if (phase < fsjournal.phaseRank("copied") or spec.source_quarantine.len == 0) {
        if (cc.statProbe(.src, arena.allocator(), spec.src)) |root| {
            if (phase >= fsjournal.phaseRank("rename_planned") and !CrossCopy.durableMatchesRoot(durable, root))
                return emitErrorKind("permanent", "source identity changed before cancellation completed");
            if (phase >= fsjournal.phaseRank("copied")) {
                if (durable.fingerprint.len == 0)
                    return emitErrorKind("permanent", "move recovery record cannot prove the copied source");
                if (!cc.snapshotMatches(spec.src, durable))
                    return cancelOutcome(
                        &cc,
                        "cancel requested; reconnecting later to prove the source",
                        "source no longer matches the copied snapshot; cancellation remains pending",
                    );
            }
            return emitCanceledAfterStageCleanup(allocator, spec, &src, if (cc.here() and !spec.no_replace and spec.dst_host.len == 0) PARTLY_MOVED else "transfer canceled; source left in place");
        }
        if (phase == fsjournal.phaseRank("rename_planned") and
            std.mem.eql(u8, spec.src_host, spec.dst_host))
        {
            // The atomic rename and its phase write are separate syscalls.
            // If cancellation won the lock after the rename but before the
            // journal write, destination identity proves completion.
            cc.fail_len = 0;
            _ = arena.reset(.retain_capacity);
            if (cc.statProbe(.src, arena.allocator(), spec.dst)) |destination| {
                if (CrossCopy.durableMatchesRoot(durable, destination)) {
                    var progress = Progress{
                        .done = @max(spec.done, 1),
                        .total = @max(spec.total, 1),
                        .resumed = spec.resumed_from,
                        .entries_done = @max(spec.files_done, 1),
                        .entries_total = @max(spec.files_total, 1),
                    };
                    _ = saveCrossPhase(spec, "source_deleted", &progress, durable);
                    emitCopyDone(&progress);
                    return 0;
                }
            }
        }
        return cancelOutcome(
            &cc,
            "cancel requested; source could not be inspected",
            if (CrossCopy.isNoEnt(cc.src))
                "source is missing before deletion committed; cancellation remains unresolved"
            else
                "source could not be inspected; cancellation remains unresolved",
        );
    }
    if (cc.statProbe(.src, arena.allocator(), spec.source_quarantine)) |_| {
        if (!cc.snapshotMatches(spec.source_quarantine, durable))
            return cancelOutcome(
                &cc,
                "cancel requested; reconnecting later to prove the source quarantine",
                "source quarantine no longer matches the copied source; retained it for recovery",
            );
        if (cc.restoreQuarantine(spec.src, spec.source_quarantine))
            return emitCanceledAfterStageCleanup(allocator, spec, &src, "move canceled; source restored and completed destination retained");
        if (cc.retryable_transport)
            return cancelCleanupRetry("cancel requested; reconnecting later to restore the source");
        // rename-no-replace may have committed before an error reply.
        cc.fail_len = 0;
        _ = arena.reset(.retain_capacity);
        if (cc.snapshotMatches(spec.src, durable)) {
            _ = arena.reset(.retain_capacity);
            if (cc.statProbe(.src, arena.allocator(), spec.source_quarantine) == null and CrossCopy.isNoEnt(cc.src))
                return emitCanceledAfterStageCleanup(allocator, spec, &src, "move canceled; source restored and completed destination retained");
        }
        return cancelOutcome(
            &cc,
            "cancel requested; reconnecting later to confirm source restoration",
            cc.failedReason(),
        );
    }
    if (!CrossCopy.isNoEnt(cc.src))
        return cancelOutcome(
            &cc,
            "cancel requested; source quarantine could not be inspected",
            "source quarantine could not be inspected; cancellation remains pending",
        );
    cc.fail_len = 0;
    _ = arena.reset(.retain_capacity);
    if (cc.statProbe(.src, arena.allocator(), spec.src)) |_| {
        if (cc.snapshotMatches(spec.src, durable))
            return emitCanceledAfterStageCleanup(allocator, spec, &src, "move canceled; source left in place and completed destination retained");
        return cancelOutcome(
            &cc,
            "cancel requested; reconnecting later to prove the source",
            "source path contains replacement content; quarantine retained for recovery",
        );
    }
    if (!CrossCopy.isNoEnt(cc.src))
        return cancelOutcome(
            &cc,
            "cancel requested; source location could not be inspected",
            "source location could not be inspected; cancellation remains pending",
        );
    return emitErrorKind("permanent", "source and quarantine are both missing before deletion committed; cancellation remains unresolved");
}

fn emitCrossDialFailure(spec: Spec, side: Side, host: []const u8) u8 {
    var buf: [160]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    w.print("cannot reach {s} host {s}", .{ side.label(), host }) catch
        return emitErrorKind("unreachable", "cannot connect host");
    if (spec.delete_src and
        fsjournal.phaseRank(spec.phase) >= fsjournal.phaseRank("rename_planned") and
        fsjournal.phaseRank(spec.phase) < fsjournal.phaseRank("source_deleted"))
    {
        return cancelCleanupRetry(w.buffered());
    }
    return emitErrorKind("unreachable", w.buffered());
}

pub fn run(allocator: std.mem.Allocator, spec_in: Spec) u8 {
    var spec = spec_in;
    // Older same-host attempts wrote `deleting` before rename reported
    // whether it had to fall back to copy. No quarantine means no copy
    // deletion ever started, so recover from the last honest boundary.
    // `mergeByName` writes it when only the empty source folder is left.
    const emptied = spec.delete_src and std.mem.eql(u8, spec.src_host, spec.dst_host) and
        std.mem.eql(u8, spec.phase, "deleting") and spec.source_quarantine.len == 0;
    if (emptied) spec.phase = "rename_planned";
    if (spec.dst.len == 0) return emitError("cross_copy needs destination");
    if (spec.delete_src and spec.@"resume" and std.mem.eql(u8, spec.phase, "source_deleted")) {
        emit(.{
            .ev = "done",
            .done = spec.done,
            .total = spec.total,
            .resumed_from = spec.resumed_from,
            .files_done = spec.files_done,
            .files_total = spec.files_total,
            .phase = "source_deleted",
        });
        return 0;
    }
    fsjob.durable_state.delete_started = moveDeletionStarted(spec.delete_src, spec.phase);
    const reconcile_staged_install = !spec.delete_src and spec.no_replace and
        fsjournal.phaseRank(spec.phase) >= fsjournal.phaseRank("destination_staged");
    if (cancelRequested(spec) and !reconcile_staged_install) return finishMoveCancellation(allocator, spec);
    const src_label = if (spec.src_host.len == 0) "local" else spec.src_host;
    const dst_label = if (spec.dst_host.len == 0) "local" else spec.dst_host;
    var src = connectHostFsRetrying(allocator, spec.src_host, .src, spec.dial_tries, spec, reconcile_staged_install) orelse
        return if (reconcile_staged_install)
            cancelCleanupRetry("cancel requested; reconnecting later to reconcile the destination install")
        else if (fsjob.durable_state.cancel_requested)
            finishMoveCancellation(allocator, spec)
        else
            emitCrossDialFailure(spec, .src, src_label);
    defer src.deinit();
    var dst = connectHostFsRetrying(allocator, spec.dst_host, .dst, spec.dial_tries, spec, reconcile_staged_install) orelse
        return if (fsjob.durable_state.cancel_requested) finishMoveCancellation(allocator, spec) else emitCrossDialFailure(spec, .dst, dst_label);
    defer dst.deinit();
    const journal_phase = fsjournal.phaseRank(spec.phase);
    var resume_phase = if (std.mem.eql(u8, spec.phase, "rename_planned")) 0 else journal_phase;
    var cc = CrossCopy{
        .allocator = allocator,
        .src = &src,
        .dst = &dst,
        .journal_dir = spec.journal_dir,
        .job_id = spec.job_id,
        .src_host = spec.src_host,
        .dst_host = spec.dst_host,
        .no_replace = spec.no_replace,
        .move = spec.delete_src,
        .only_if = OnlyIf.parse(spec.conflict),
        .home = .{ std.fs.path.dirname(spec.src) orelse "/", std.fs.path.dirname(spec.dst) orelse "/" },
        .progress = .{
            // Seed the journaled counters ONLY when the byte copy is
            // being skipped (resume_phase > 0: cleanup-phase recovery).
            // A rename_planned restart re-runs the copy and re-counts
            // its own bytes — seeding on top of that once SUMMED a
            // dead attempt's progress with the fresh run's (done grew
            // to 1.66x the file's size).
            .done = if (resume_phase > 0) spec.done else 0,
            .total = if (resume_phase > 0) spec.total else 0,
            .resumed = if (resume_phase > 0) spec.resumed_from else 0,
            .entries_done = if (resume_phase > 0) spec.files_done else 0,
            .entries_total = if (resume_phase > 0) spec.files_total else 0,
        },
    };
    defer cc.deinitCaches();
    var move_kind_buf: [16]u8 = undefined;
    var move_durable = durableFromSpec(spec);
    if (spec.delete_src and journal_phase == 0) {
        var move_arena = std.heap.ArenaAllocator.init(allocator);
        defer move_arena.deinit();
        const move_root = cc.statRequired(.src, move_arena.allocator(), spec.src) orelse return cc.emitFailure();
        const kind_len = @min(move_root.kind.len, move_kind_buf.len);
        @memcpy(move_kind_buf[0..kind_len], move_root.kind[0..kind_len]);
        move_durable.source_kind = move_kind_buf[0..kind_len];
        move_durable.source_dev = move_root.dev;
        move_durable.source_ino = move_root.ino;
        if (!persistCrossPhase(spec, "rename_planned", &cc.progress, move_durable))
            return emitError("move could not persist its source identity");
    } else if (spec.delete_src and std.mem.eql(u8, spec.phase, "rename_planned") and
        (move_durable.source_kind.len == 0 or move_durable.source_ino == 0))
    {
        return emitError("move recovery record has no source identity");
    }
    if (spec.delete_src and journal_phase != 0 and journal_phase <= fsjournal.phaseRank("destination_staged") and !cc.adoptSaved(spec, &move_durable))
        return emitError("move could not persist its source identity");
    if (spec.delete_src and std.mem.eql(u8, spec.src_host, spec.dst_host) and
        (journal_phase == 0 or std.mem.eql(u8, spec.phase, "rename_planned")))
    {
        var control: ?fsjournal.ControlLock = null;
        if (spec.job_id != 0 and spec.journal_dir.len != 0) {
            control = fsjournal.lockControl(spec.journal_dir, spec.job_id) catch
                return emitError("move could not lock its atomic rename boundary");
            if (fsjournal.cancelRequested(spec.journal_dir, spec.job_id)) {
                control.?.release();
                fsjob.durable_state.cancel_requested = true;
                return finishMoveCancellation(allocator, cancellationSpec(spec, "rename_planned", move_durable, &cc.progress));
            }
        }
        if (emptied) {
            var gone = std.heap.ArenaAllocator.init(allocator);
            defer gone.deinit();
            if (cc.statProbe(.src, gone.allocator(), spec.src) == null and CrossCopy.isNoEnt(cc.src) and
                cc.statProbe(.dst, gone.allocator(), spec.dst) != null)
            {
                fsjob.durable_state.delete_started = true;
                const saved = saveCrossPhase(spec, "source_deleted", &cc.progress, move_durable);
                if (control) |guard| guard.release();
                if (saved) emitCrossPhase("source_deleted", &cc.progress);
                emitCopyDone(&cc.progress);
                return 0;
            }
        }
        const rename_result = cc.tryRenameMove(spec.src, spec.dst, move_durable);
        if (rename_result == .moved) {
            fsjob.durable_state.delete_started = true;
            cc.progress.done = 1;
            cc.progress.total = 1;
            cc.progress.entries_done = 1;
            cc.progress.entries_total = 1;
            const saved = saveCrossPhase(spec, "source_deleted", &cc.progress, move_durable);
            if (control) |guard| guard.release();
            if (saved) emitCrossPhase("source_deleted", &cc.progress);
        } else if (control) |guard| guard.release();
        switch (rename_result) {
            .moved => {
                emitCopyDone(&cc.progress);
                return 0;
            },
            .copy_fallback => {
                fsjob.durable_state.delete_started = false;
            },
            .failed => return cc.emitFailure(),
        }
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var durable = move_durable;
    var active_src = spec.src;
    var captured = false;
    if (spec.delete_src and resume_phase >= fsjournal.phaseRank("copied") and durable.quarantine.len > 0) {
        if (cc.statProbe(.src, arena.allocator(), durable.quarantine) != null) {
            active_src = durable.quarantine;
            captured = true;
            _ = arena.reset(.retain_capacity);
        } else if (resume_phase >= fsjournal.phaseRank("quarantined") and CrossCopy.isNoEnt(cc.src)) {
            // Cleanup completed before its final phase write. The
            // original path is unrelated once quarantine was durable.
            if (!persistCrossPhase(spec, "source_deleted", &cc.progress, durable))
                return emitError("move completed but its durable phase could not be saved");
            emitCopyDone(&cc.progress);
            return 0;
        } else if (resume_phase >= fsjournal.phaseRank("quarantined")) {
            cc.fail("cannot confirm quarantined source cleanup: {s}", .{tailOf(durable.quarantine)});
            return cc.emitFailure();
        }
    }
    var root = cc.statProbe(.src, arena.allocator(), active_src) orelse {
        // Version-3 journals had no quarantine identity. Preserve their
        // established recovery rule, but new records never infer from
        // the destination while a quarantine path is known.
        if (spec.delete_src and spec.@"resume" and resume_phase >= fsjournal.phaseRank("copied") and
            durable.quarantine.len == 0 and CrossCopy.isNoEnt(cc.src) and
            cc.statProbe(.dst, arena.allocator(), spec.dst) != null)
        {
            if (!persistCrossPhase(spec, "source_deleted", &cc.progress, durable))
                return emitError("move completed but its durable phase could not be saved");
            emitCopyDone(&cc.progress);
            return 0;
        }
        const detail = cc.src.lastErr();
        cc.fail("stat {s} on {s}: {s}", .{ tailOf(active_src), cc.hostLabel(.src), if (detail.len > 0) detail else "source is unavailable" });
        return cc.emitFailure();
    };
    var manifest = CrossCopy.Manifest{ .allocator = allocator };
    defer manifest.deinit();
    if (std.mem.eql(u8, root.kind, "file") or std.mem.eql(u8, root.kind, "link")) {
        manifest.append("", root) catch {
            cc.fail("cannot manifest source root", .{});
            return cc.emitFailure();
        };
    } else if (std.mem.eql(u8, root.kind, "dir")) {
        cc.notice("counting files in {s}", .{tailOf(active_src)});
        if (!cc.buildManifest(&manifest, active_src, "")) return cc.emitFailure();
        manifest.sort();
    } else {
        cc.fail("unsupported source entry: {s}", .{tailOf(active_src)});
        return cc.emitFailure();
    }
    if (spec.no_replace and resume_phase == fsjournal.phaseRank("destination_staged") and
        !(cc.stageHolds(&manifest, active_src, spec.dst, durable, root) orelse return cc.emitFailure()))
    {
        if (cancelRequested(spec)) return finishMoveCancellation(allocator, spec);
        // Copied again, over what is still good in the hidden folder. The record keeps its phase, and says without a
        // fingerprint that the folder is not whole.
        resume_phase = 0;
        cc.progress = .{};
        durable.fingerprint = "";
        if (!persistCrossPhase(spec, "destination_staged", &cc.progress, durable))
            return emitError("transfer could not persist that it begins again");
    }
    if (spec.delete_src and resume_phase == 0 and !CrossCopy.durableMatchesRoot(durable, root)) {
        cc.fail("move source was replaced before copy fallback; retained it: {s}", .{tailOf(active_src)});
        return cc.emitFailure();
    }
    if (spec.delete_src and resume_phase == 0 and !cc.mayMove(&manifest, root, active_src)) return cc.emitFailure();
    if (spec.delete_src and resume_phase == 0 and !spec.no_replace and cc.here() and std.mem.eql(u8, root.kind, "dir")) {
        cc.progress.total = manifest.total;
        cc.progress.entries_total = manifest.files;
        switch (cc.mergeByName(&manifest, active_src, spec.dst, root)) {
            .moved => switch (commitDeleting(spec, &cc.progress, move_durable)) {
                .committed => {
                    fsjob.durable_state.delete_started = true;
                    delayDeletingForTest();
                    if (!cc.deleteSourcePath(active_src, .dir, root.dev, root.ino)) return cc.emitFailure();
                    if (!persistCrossPhase(spec, "source_deleted", &cc.progress, move_durable))
                        return emitError("everything was moved but the durable move phase could not be saved");
                    emitCopyDone(&cc.progress);
                    return 0;
                },
                .canceled => return emitCanceledAfterStageCleanup(allocator, spec, &src, PARTLY_MOVED),
                .failed => return emitError("move could not persist its last step"),
            },
            .canceled => return emitCanceledAfterStageCleanup(allocator, spec, &src, PARTLY_MOVED),
            .failed => return cc.emitFailure(),
            .rest => if (cc.moved_by_name) {
                root = cc.statProbe(.src, arena.allocator(), active_src) orelse {
                    cc.fail("cannot inspect {s} after a part of it was moved", .{tailOf(active_src)});
                    return cc.emitFailure();
                };
                manifest.deinit();
                manifest = .{ .allocator = allocator };
                if (!cc.buildManifest(&manifest, active_src, "")) return cc.emitFailure();
                manifest.sort();
            },
        }
    }

    var destination_stage_buf: [4096]u8 = undefined;
    var stage_fingerprint_buf: [Sha256.digest_length * 2]u8 = undefined;
    // EVERY no_replace transfer stages: the exclusive final-name claim
    // otherwise makes the job's own partial root read as a collision on
    // retry, so an interrupted no-replace copy could never resume.
    const staged_root = spec.no_replace and
        resume_phase < fsjournal.phaseRank("copied");
    cc.staged = staged_root;
    var copy_dst = spec.dst;
    if (staged_root) {
        if (durable.destination_stage.len == 0) {
            durable.destination_stage = makeDestinationStage(spec.dst, spec.job_id, &destination_stage_buf) orelse
                return emitError("cannot create destination staging path");
            if (!spec.delete_src) {
                durable.source_kind = root.kind;
                durable.source_dev = root.dev;
                durable.source_ino = root.ino;
            }
            if (!persistCrossPhase(spec, "rename_planned", &cc.progress, durable))
                return emitError("transfer could not persist its destination staging path");
        }
        copy_dst = durable.destination_stage;
        if (resume_phase == 0 and spec.destination_stage.len != 0 and std.mem.eql(u8, root.kind, "dir") and
            !cc.pruneStage(&manifest, spec.src, copy_dst, CrossCopy.durableMatchesRoot(durable, root))) return cc.emitFailure();
    }
    // What an earlier attempt installed was recognized above (`stageHolds`). Anything else at that name is somebody
    // else's, also when it is the same: an identical file is no proof that this job put it there.
    if (spec.no_replace and resume_phase == 0 and cc.present(.dst, spec.dst) orelse false) {
        cc.failKind("exists", "destination exists: {s}", .{tailOf(spec.dst)});
        return cc.emitFailure();
    }

    // A few files are synced one by one: a sync of the disk also waits for others.
    const many = std.mem.eql(u8, root.kind, "dir") and manifest.files >= settling.FROM_FILES;
    if (resume_phase == 0) {
        if (!cc.copyAll(spec, &manifest, &root, active_src, copy_dst, many)) return cc.emitFailure();
    } else if (spec.delete_src and !spec.no_replace and resume_phase == fsjournal.phaseRank("copied")) {
        // The record does not say which files a merge found there, and only then was asked whether one is the source.
        // The copy finds them again; it is whole, so at most each is replaced by the same text.
        if (cc.verifyDestination(&manifest, active_src, spec.dst, root)) {
            if (!CrossCopy.durableMatchesRoot(durable, root)) {
                cc.fail("source changed after its copy completed; left in place: {s}", .{tailOf(active_src)});
                return cc.emitFailure();
            }
            cc.progress = .{};
            const asked = cc.copyAll(spec, &manifest, &root, active_src, spec.dst, many);
            // Asking changes the entries of some source files, and a cancel compares them.
            var now = CrossCopy.Manifest{ .allocator = allocator };
            defer now.deinit();
            if (std.mem.eql(u8, root.kind, "dir") and cc.buildManifest(&now, active_src, "")) {
                now.sort();
                stage_fingerprint_buf = CrossCopy.fingerprint(root, &now);
                durable.fingerprint = &stage_fingerprint_buf;
                if (!persistCrossPhase(spec, "copied", &cc.progress, durable))
                    return emitError("copy completed but its durable move phase could not be saved");
            }
            if (!asked) {
                cc.unproven = true;
                if (captured and !cc.retryable_transport and !cc.canceled()) _ = cc.restoreQuarantine(spec.src, durable.quarantine);
                return cc.emitFailure();
            }
        } else if (cc.retryable_transport) return cc.emitFailure();
    }
    if (staged_root and many and cc.settle_at.len == 0) cc.settleLater(cc.home[1]);
    if (staged_root) {
        stage_fingerprint_buf = CrossCopy.fingerprint(root, &manifest);
        durable.fingerprint = &stage_fingerprint_buf;
        durable.source_kind = root.kind;
        durable.source_dev = root.dev;
        durable.source_ino = root.ino;
        if (resume_phase == 0) {
            if (!cc.verifyDestination(&manifest, active_src, durable.destination_stage, root)) return cc.emitFailure();
            if (!persistCrossPhase(spec, "destination_staged", &cc.progress, durable))
                return emitError("staged copy could not persist its install boundary");
        }
        delayForTest("SKETERM_FSJOB_PRE_INSTALL_DELAY_MS");
        if (!cc.installStagedRoot(spec, &manifest, active_src, durable.destination_stage, spec.dst, root))
            return if (fsjob.durable_state.cancel_requested)
                finishMoveCancellation(allocator, cancellationSpec(spec, "destination_staged", durable, &cc.progress))
            else
                cc.emitFailure();
        delayForTest("SKETERM_FSJOB_POST_INSTALL_DELAY_MS");
    }
    if (staged_root) {
        // Until its name is on the disk too, a power cut leaves the copy under a hidden one.
        const lost = cc.lost;
        if (!cc.settle()) return cc.emitFailure();
        if (lost != cc.lost and !(cc.present(.dst, spec.dst) orelse false)) {
            cc.retryable_transport = true;
            cc.fail("{s} got lost on {s} together with the connection", .{ tailOf(spec.dst), cc.hostLabel(.dst) });
            return cc.emitFailure();
        }
    }
    if (!spec.delete_src) {
        emitCopyDone(&cc.progress);
        return 0;
    }
    if (cc.canceled()) return finishMoveCancellation(allocator, spec);

    var fingerprint_buf: [Sha256.digest_length * 2]u8 = undefined;
    if (resume_phase < fsjournal.phaseRank("quarantined")) {
        fingerprint_buf = CrossCopy.fingerprint(root, &manifest);
        if (durable.fingerprint.len > 0 and
            (!CrossCopy.durableMatchesRoot(durable, root) or
                !std.mem.eql(u8, durable.fingerprint, &fingerprint_buf)))
        {
            cc.fail("source changed after its copy completed; left in place: {s}", .{tailOf(active_src)});
            return cc.emitFailure();
        }
        durable.fingerprint = &fingerprint_buf;
        durable.source_kind = root.kind;
        durable.source_dev = root.dev;
        durable.source_ino = root.ino;
    } else if (!CrossCopy.durableMatchesRoot(durable, root)) {
        cc.fail("quarantined source identity changed; retained it at {s}", .{tailOf(active_src)});
        return cc.emitFailure();
    }

    var quarantine_buf: [4096]u8 = undefined;
    if (!captured) {
        if (durable.quarantine.len == 0) {
            durable.quarantine = makeSourceQuarantine(spec.src, spec.job_id, &quarantine_buf) orelse
                return emitError("cannot create source quarantine path");
        }
        if (!cc.verifyDestination(&manifest, active_src, spec.dst, root)) {
            cc.unproven = true;
            return cc.emitFailure();
        }
        if (!persistCrossPhase(spec, "copied", &cc.progress, durable))
            return emitError("copy completed but its durable move phase could not be saved");
        if (!cc.quarantineSource(spec.src, durable)) return cc.emitFailure();
        if (!cc.snapshotMatches(durable.quarantine, durable)) {
            _ = cc.restoreQuarantine(spec.src, durable.quarantine);
            if (cc.fail_len == 0)
                cc.fail("source changed during quarantine; restored it", .{});
            return cc.emitFailure();
        }
        active_src = durable.quarantine;
        captured = true;
    }
    if (resume_phase < fsjournal.phaseRank("quarantined")) {
        const same = cc.isSource(spec.src, durable.quarantine, spec.dst);
        if (same orelse true) {
            cc.unproven = true;
            if (!cc.retryable_transport and cc.restoreQuarantine(spec.src, durable.quarantine))
                _ = cc.nothingMoved("the source", spec.dst, same != null);
            return cc.emitFailure();
        }
    }
    // Test hook: hold the captured quarantine observable (journal still
    // "copied") so a rig can land a durable cancel deterministically
    // instead of racing the verify-then-commit gap.
    delayForTest("SKETERM_FSJOB_QUARANTINE_DELAY_MS");
    if (cc.canceled())
        return finishMoveCancellation(allocator, cancellationSpec(spec, "copied", durable, &cc.progress));
    if (!cc.verifyDestination(&manifest, active_src, spec.dst, root)) {
        cc.unproven = true;
        // Two host names or paths can lead to one folder, and then taking the
        // source away took the copy too. Nothing is deleted yet: give it back.
        if (!cc.retryable_transport and resume_phase < fsjournal.phaseRank("quarantined")) {
            cc.fail_len = 0;
            if (cc.restoreQuarantine(spec.src, durable.quarantine))
                cc.fail("nothing was moved: {s} does not keep the copy; is it the source under another name?", .{tailOf(spec.dst)});
        }
        return cc.emitFailure();
    }
    if (resume_phase < fsjournal.phaseRank("quarantined") and std.mem.eql(u8, root.kind, "dir")) {
        if (cc.folderWithin(&manifest, root, spec.src, durable.quarantine, spec.dst)) |overlap| {
            cc.unproven = true;
            if (!cc.retryable_transport and cc.restoreQuarantine(spec.src, durable.quarantine))
                _ = cc.nothingMoved("a part of the source", overlap.rel, overlap.sure);
            return cc.emitFailure();
        }
    }
    if (cc.unsettled and !cc.settle()) return cc.emitFailure();
    if (resume_phase < fsjournal.phaseRank("quarantined")) {
        if (!persistCrossPhase(spec, "quarantined", &cc.progress, durable)) {
            if (captured) _ = cc.restoreQuarantine(spec.src, durable.quarantine);
            return emitError("source quarantined but its durable phase could not be saved");
        }
    }
    if (cc.canceled())
        return finishMoveCancellation(allocator, cancellationSpec(spec, "quarantined", durable, &cc.progress));
    if (resume_phase < fsjournal.phaseRank("deleting")) {
        switch (commitDeleting(spec, &cc.progress, durable)) {
            .committed => {},
            .canceled => return finishMoveCancellation(allocator, cancellationSpec(spec, "quarantined", durable, &cc.progress)),
            .failed => return emitError("source cleanup could not persist its cancellation boundary"),
        }
    }
    // Past this durable boundary a tree may be partially removed. A
    // later cancellation must finish cleanup, never restore a partial
    // quarantine under the original source name.
    fsjob.durable_state.delete_started = true;
    delayDeletingForTest();
    if (std.mem.eql(u8, root.kind, "dir")) {
        src.lazy = many and cc.hold(.src, cc.home[0]) != null;
        if (!cc.deleteManifest(&manifest, active_src, spec.dst, root)) {
            return cc.emitFailure();
        }
        // Else a power cut could bring the source back under its hidden name.
        if (src.lazy) _ = cc.syncHeld(.src);
    } else if (!cc.deleteCopiedFile(&manifest.items.items[0], active_src, spec.dst)) {
        return cc.emitFailure();
    }
    if (!persistCrossPhase(spec, "source_deleted", &cc.progress, durable))
        return emitError("source was deleted but the durable move phase could not be saved");
    if (cc.wrote_fd >= 0) fsjournal.clearWrote(spec.journal_dir, spec.job_id);
    emitCopyDone(&cc.progress);
    return 0;
}

// ── tests ───────────────────────────────────────────────────────

test "cross-copy manifest totals reject overflow" {
    const t = std.testing;
    var manifest = CrossCopy.Manifest{ .allocator = t.allocator };
    defer manifest.deinit();
    try manifest.append("first", .{ .name = "first", .kind = "file", .size = std.math.maxInt(u64) });
    try t.expectError(error.Overflow, manifest.append("second", .{ .name = "second", .kind = "file", .size = 1 }));
    try t.expectEqual(std.math.maxInt(u64), manifest.total);
    try t.expectEqual(@as(u64, 1), manifest.files);
}

test "cross-copy source deletion recognizes idempotent NOENT" {
    try std.testing.expect(CrossCopy.noEntDetail("NOENT"));
    try std.testing.expect(CrossCopy.noEntDetail("delete failed: NOENT"));
    try std.testing.expect(!CrossCopy.noEntDetail("NOTEMPTY"));
}

test "cross-copy terminal errors classify permanent and transport failures" {
    fsjob.durable_state.cancel_requested = false;
    fsjob.durable_state.error_kind.len = 0;
    var copy = CrossCopy{
        .allocator = std.testing.allocator,
        .src = undefined,
        .dst = undefined,
        .src_host = "darkshire",
        .dst_host = "",
    };
    copy.fail("read small.txt on darkshire: permission denied", .{});
    _ = copy.emitFailure();
    try std.testing.expectEqualStrings("permanent", fsjob.durable_state.error_kind.slice());

    fsjob.durable_state.error_kind.len = 0;
    copy.retryable_transport = true;
    _ = copy.emitFailure();
    try std.testing.expectEqualStrings("transport", fsjob.durable_state.error_kind.slice());
}

test "cleanup-only retries and deferred cancellation begin with source deletion" {
    try std.testing.expect(!needsCleanupRetry(false, true, "rename_planned"));
    try std.testing.expect(!needsCleanupRetry(true, true, "rename_planned"));
    try std.testing.expect(needsCleanupRetry(true, true, "copied"));
    try std.testing.expect(!needsCleanupRetry(true, false, "deleting"));
    try std.testing.expect(!moveDeletionStarted(true, "quarantined"));
    try std.testing.expect(moveDeletionStarted(true, "deleting"));
    try std.testing.expect(!moveDeletionStarted(false, "deleting"));
}

test "durable cancellation wins before deleting is committed" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const dir = try std.fmt.allocPrint(arena.allocator(), ".zig-cache/tmp/{s}/jobs", .{&tmp.sub_path});
    try fsjournal.save(dir, .{
        .id = 74,
        .op = "cross_copy",
        .state = "running",
        .delete_src = true,
        .phase = "quarantined",
    });
    try t.expectEqual(fsjournal.CancelResult.requested, (try fsjournal.tryRequestCancel(t.allocator, dir, 74)).?);
    fsjob.durable_state.cancel_requested = false;
    const spec = Spec{ .op = "cross_copy", .job_id = 74, .journal_dir = dir, .delete_src = true };
    const progress = Progress{ .quiet = true };
    try t.expectEqual(DeleteCommit.canceled, commitDeleting(spec, &progress, .{}));

    const path = try std.fmt.allocPrint(arena.allocator(), "{s}/74.json", .{dir});
    const parsed = try fsjournal.load(arena.allocator(), path);
    defer parsed.deinit();
    try t.expectEqualStrings("quarantined", parsed.value.phase);
    try t.expect(fsjournal.cancelRequested(dir, 74));
}

test "digest cache rejects in-place changes with restored mtime" {
    const seen = CrossCopy.HashSeen{
        .size = 3,
        .mtime_ns = 4,
        .ctime_ns = 5,
        .digest = @as([64]u8, @splat(0)),
    };
    var entry = fsdrive.Entry{
        .name = "file",
        .kind = "file",
        .dev = 1,
        .ino = 2,
        .size = 3,
        .mtime_ns = 4,
        .ctime_ns = 5,
    };
    try std.testing.expect(seen.matches(entry));
    entry.ctime_ns += 1;
    try std.testing.expect(!seen.matches(entry));
}

test "digest cache survives our own rename but drops foreign changes" {
    const t = std.testing;
    var seen: CrossCopy.HashSeen.Map = .empty;
    defer seen.deinit(t.allocator);
    const key = CrossCopy.HashSeen.Key{ .side = .dst, .dev = 1, .ino = 2 };
    try seen.put(t.allocator, key, .{
        .size = 3,
        .mtime_ns = 4,
        .ctime_ns = 5,
        .digest = @as([64]u8, @splat(0)),
    });
    // Our rename moved only ctime: the digest is restamped, not lost.
    CrossCopy.hashRestampRenamed(&seen, .dst, .{
        .name = "f",
        .kind = "file",
        .dev = 1,
        .ino = 2,
        .size = 3,
        .mtime_ns = 4,
        .ctime_ns = 9,
    });
    try t.expectEqual(@as(i64, 9), seen.get(key).?.ctime_ns);
    // Same inode, different size: replacement content forces a rehash.
    CrossCopy.hashRestampRenamed(&seen, .dst, .{
        .name = "f",
        .kind = "file",
        .dev = 1,
        .ino = 2,
        .size = 7,
        .mtime_ns = 4,
        .ctime_ns = 11,
    });
    try t.expectEqual(null, seen.get(key));
}
