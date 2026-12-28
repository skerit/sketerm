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
const logins = @import("logins.zig");
const fsdrive = @import("../ipc/fsdrive.zig");
const fsjob = @import("fsjob.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;

const Spec = fsjob.Spec;
const CrossDurable = fsjob.CrossDurable;
const Progress = fsjob.Progress;
const Name = fsjob.Name;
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
const movetree = @import("jobs/movetree.zig");
const settling = @import("jobs/settle.zig");
const hashFile = @import("jobs/hash.zig").hashFile;
const cancelRequested = fsjob.cancelRequested;
const sleepMs = fsjob.sleepMs;
const delayForTest = @import("jobs/common.zig").delayForTest;
const Backoff = @import("../util/backoff.zig").Backoff;
const nowMs = @import("../util/clock.zig").nowMs;
const strz = @import("../util/strz.zig");
const pathz = @import("../util/pathz.zig");
const platform = @import("../util/platform.zig");
const mounts = @import("../util/mounts.zig");
const transfer = @import("../filebrowser/transfer.zig");
const OnlyIf = transfer.OnlyIf;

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
    /// Whether the last `copyFile` found the file there instead of writing it.
    found_file: bool = false,
    /// Whether that, or a link, is another version than the source, and stays (`again`).
    other_version: bool = false,
    /// What was at the destination already, by its place in the manifest, the root last (`wasThere`).
    already: ?std.DynamicBitSetUnmanaged = null,
    /// What is not moved, by the same places: with each its folders, up to the root (`leave`).
    left: std.DynamicBitSetUnmanaged = .{},
    /// The files go to a hidden folder of this job, where it wrote whatever is there.
    staged: bool = false,
    /// An earlier attempt had everything under its final name, so nothing is copied any more: what differs now was
    /// changed since, by somebody, and stays on both sides.
    again: bool = false,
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
    /// The folders that the source and the copy are in, by side, and the name of the source.
    home: [2][]const u8 = .{ "/", "/" },
    name: []const u8 = "",
    /// The paths of the source and the copy, and the one the source has while its own name is taken away.
    dst_path: []const u8 = "",
    src_path: []const u8 = "",
    hidden: []const u8 = "",
    vanished: bool = false,
    /// The folder being copied and how many of its entries are begun, how many a sync vouched for, and how many
    /// were begun when a connection was lost, and with it `held`: nobody heard whether those got to the disk.
    tree: ?Tree = null,
    begun: usize = 0,
    sure: usize = 0,
    doubt: usize = 0,
    lost: u32 = 0,
    /// The destination does not answer any more.
    dst_gone: bool = false,
    /// How much of the copy was on the disk at the last sync, and when that was.
    settled: u64 = 0,
    settled_ms: i64 = 0,
    /// When the file or folder being copied was changed last, as seen before that.
    seen_ns: i64 = 0,
    /// Whether something was renamed or removed since that a sync has to make last (`seal`).
    unsettled: bool = false,
    /// Folders at the destination that are on another disk than the rest, and which disk.
    far: std.ArrayListUnmanaged(Far) = .empty,
    /// The folder of the last rename on the disk of the rest.
    last_buf: [4096]u8 = undefined,
    last_len: usize = 0,
    /// The files of `startSmall` that are on their way, the oldest first, their size, and `reconnects` when the
    /// first of them began: a connection takes with it what was asked over it.
    small: std.ArrayListUnmanaged(*Small) = .empty,
    small_bytes: u64 = 0,
    small_since: u32 = 0,
    /// Whether the hidden name of the copy was made by this attempt, so that nothing can be there yet.
    fresh_stage: bool = false,
    /// What `look` will be asked for soon, by side (`foresee`).
    foreseen: [2]std.ArrayListUnmanaged(Foreseen) = .{ .empty, .empty },

    const Held = struct { at: []const u8 = "", id: u32 = 0, dev: u64 = 0, kind: platform.Disk.Kind = .other, refused: bool = false };
    const Tree = struct { manifest: *const Manifest, src: []const u8, dst: []const u8 };
    const Far = struct { path: []const u8, dev: u64 };
    const Foreseen = struct { path: []const u8, req: u32 };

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
        self.dropSmall();
        self.small.deinit(self.allocator);
        for ([_]Side{ .src, .dst }) |side| {
            self.unforesee(side);
            self.foreseen[@intFromEnum(side)].deinit(self.allocator);
        }
        for (self.far.items) |far| self.allocator.free(far.path);
        self.far.deinit(self.allocator);
        if (self.disk) |*disk| disk.end();
        self.hash_seen.deinit(self.allocator);
        if (self.already) |*set| set.deinit(self.allocator);
        self.left.deinit(self.allocator);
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
        if (side == .dst and err == fsdrive.Error.FsOpFailed and std.mem.eql(u8, detail, "IO")) self.refuse();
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

    /// End the job with the reason. A source of which nothing is deleted has its own name again then, and of another
    /// the message says which one it has: the next attempt looks for it there.
    fn emitFailure(self: *CrossCopy) u8 {
        const phase = fsjob.durable_state.progress.phase.slice();
        _ = durableCancelRequested(self.journal_dir, self.job_id);
        if (fsjob.durable_state.cancel_requested and fsjournal.phaseRank(phase) < fsjournal.phaseRank("deleting")) {
            return cancelCleanupRetry("cancel requested; resolving the durable source state");
        }
        if (self.move) _ = self.hearSmall(true);
        if (self.move and !self.dst_gone and (self.begun > self.sure + 1 or self.progress.done > self.settled)) {
            // Whatever stopped it: what it wrote until now may have been refused too, and nobody else is told.
            const retryable = self.retryable_transport;
            _ = self.settle();
            self.retryable_transport = retryable;
        }
        const deleting = !refused() and fsjournal.phaseRank(phase) >= fsjournal.phaseRank("quarantined");
        const hidden = self.hidden.len > 0 and !self.retryable_transport and
            (deleting or !self.restoreQuarantine(self.src_path, self.hidden)) and self.present(.src, self.hidden) orelse true;
        if (needsCleanupRetry(self.move, self.retryable_transport, phase)) {
            return cancelCleanupRetry(self.failedReason());
        }
        // Past "copied" the destination is verified and installed
        // under its final name; only source cleanup remains. A bare
        // "failed" here reads as data loss, which it is not.
        const installed = self.move and !self.unproven and fsjournal.phaseRank(phase) >= fsjournal.phaseRank("copied");
        var buf: [fsjob.MESSAGE_MAX]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        w.print("{s}{s}", .{ if (installed) "the copy is complete and installed; " else "", self.failedReason() }) catch {};
        if (hidden) w.print("; " ++ transfer.Owed.source_is ++ "{s} until this is tried again", .{std.fs.path.basename(self.hidden)}) catch {};
        return emitErrorKind(if (self.retryable_transport) "transport" else if (installed) "permanent" else self.fail_kind, w.buffered());
    }

    /// The disk of the destination refused something that this cut wrote. The kernel says so once, and goes on showing
    /// the text from memory: nothing proves the copy any more, so this job deletes nothing of its source, ever.
    fn refuse(self: *CrossCopy) void {
        if (self.move) fsjob.saveRefused(self.allocator, self.journal_dir, self.job_id);
    }

    fn refused() bool {
        return fsjob.durable_state.refused;
    }

    /// A write of `len` bytes to the destination failed. A name that cannot be, or a folder that nobody may change,
    /// says nothing about what was written before, nor does a disk that is full or read-only and says so at once, as
    /// those of a computer do.
    fn writeRefused(self: *CrossCopy, path: []const u8, len: usize, err: fsdrive.Error) void {
        const before = self.fail_len;
        self.failOp(.dst, "write", path, err);
        if (err != fsdrive.Error.FsOpFailed) return;
        const why = std.meta.stringToEnum(std.posix.E, self.dst.lastErr()) orelse return;
        const disk = self.diskOf(.dst, parentOf(path));
        switch (why) {
            .NOENT, .ACCES, .NOTDIR, .ISDIR, .EXIST, .LOOP, .NAMETOOLONG, .INVAL, .ILSEQ, .BADMSG => return,
            .NOSPC, .DQUOT, .FBIG, .ROFS => if (disk.kind != .other or disk.read_only) return,
            .PERM => if (disk.kind != .other or len == 0) return,
            else => {},
        }
        self.refusedText(path, len, before);
    }

    /// `refuse` where the text of a file did not arrive. Of a server that is full a mount says anything.
    fn refusedText(self: *CrossCopy, path: []const u8, len: u64, before: usize) void {
        self.refuse();
        const room = self.dst.statFs(parentOf(path)) catch return;
        if (room.bavail *| room.frsize >= len or self.diskOf(.dst, parentOf(path)).kind != .other) return;
        self.fail_len = before;
        self.fail("{s}: no space left at the destination", .{tailOf(self.progress.file[0..self.progress.file_len])});
    }

    /// End a cut of which `refuse` was said, once everything is copied. `deleted` is how much of its source was, before.
    fn endKept(self: *CrossCopy, deleted: u64) u8 {
        const moved = if (deleted > 0) deleted else if (fsjob.durable_state.began) |*began| began.moved else 0;
        self.unproven = true;
        self.fail_len = 0;
        var buf: [64]u8 = undefined;
        self.fail(transfer.Owed.refused ++ "{s} Unmount that disk and mount it again, on the computer it is in (a stick: take it out and put it back), before you check the copies: until then they can look right without being there. Then delete the originals yourself.", .{
            if (moved == 0) "" else std.fmt.bufPrint(&buf, " {d} file{s} had been moved before that.", .{ moved, if (moved == 1) "" else "s" }) catch "",
        });
        return self.emitFailure();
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
        if (self.redial(side)) return true;
        // Else what was answered to an older question ("not there") would be taken for the answer to this one.
        self.fsOf(side).setErr("");
        return false;
    }

    fn redial(self: *CrossCopy, side: Side) bool {
        self.unforesee(side);
        if (side == .dst) self.dst_gone = true;
        if (side == .dst and !self.hearSmall(false)) return false;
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
            const fresh = connectHostFs(self.allocator, self.hostOf(side)) catch |err| if (err == error.LoginRefused) break else continue;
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
            if (side == .dst) self.dst_gone = false;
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
                if (isTransportError(err)) {
                    if (!self.reconnect(.dst)) return false;
                    continue;
                }
                self.writeRefused(path, data.len, err);
                return false;
            };
            if (written != data.len) {
                self.refuse();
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
        if (self.hostOf(side).len != 0) {
            const asked = &self.foreseen[@intFromEnum(side)];
            for (asked.items, 0..) |one, i| if (std.mem.eql(u8, one.path, path)) {
                self.allocator.free(asked.orderedRemove(i).path);
                return (try fs.answer(arena, one.req, fsdrive.OP_TIMEOUT_MS)).entry orelse fsdrive.Error.BadReply;
            };
            return fs.statPath(arena, path);
        }
        return fsserve.statPath(arena, path, false) orelse {
            fs.setErr(fsserve.errnoName(@as(c_int, -1)));
            return fsdrive.Error.FsOpFailed;
        };
    }

    /// Ask already what `look` will be asked for, so that several looks at another computer take one round trip.
    /// Whoever does so changes nothing there before the last of those looks, and ends with `unforesee`.
    fn foresee(self: *CrossCopy, side: Side, path: []const u8) void {
        if (self.hostOf(side).len == 0) return;
        const own = self.allocator.dupe(u8, path) catch return;
        const fs = self.fsOf(side);
        const req = fs.ask("stat", .{ .path = path }) catch return self.allocator.free(own);
        self.foreseen[@intFromEnum(side)].append(self.allocator, .{ .path = own, .req = req }) catch {
            fs.forget(req);
            self.allocator.free(own);
        };
    }

    fn unforesee(self: *CrossCopy, side: Side) void {
        const asked = &self.foreseen[@intFromEnum(side)];
        for (asked.items) |one| {
            self.fsOf(side).forget(one.req);
            self.allocator.free(one.path);
        }
        asked.clearRetainingCapacity();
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
        return self.settle_at.len > 0 and self.farDisk(path) == null;
    }

    /// The other disk that `path` is on, if a folder at the destination leads to one.
    fn farDisk(self: *const CrossCopy, path: []const u8) ?u64 {
        var at = self.far.items.len;
        while (at > 0) {
            at -= 1;
            if (isWithin(path, self.far.items[at].path)) return self.far.items[at].dev;
        }
        return null;
    }

    /// Remember the disk of a folder that was at the destination, if it is not the one of `main`.
    fn noteDisk(self: *CrossCopy, path: []const u8, dev: u64, main: u64) bool {
        if (dev == self.farDisk(path) orelse main) return true;
        const own = self.allocator.dupe(u8, path) catch return false;
        self.far.append(self.allocator, .{ .path = own, .dev = dev }) catch {
            self.allocator.free(own);
            return false;
        };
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
                self.refuse();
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
            const sp = treePath(&sbuf, tree.src, item.rel) orelse return false;
            const dp = treePath(&dbuf, tree.dst, item.rel) orelse return false;
            if (self.verifyEntry(item, sp, dp, true)) continue;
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
        return !self.settleDue() or self.settle();
    }

    fn settleDue(self: *const CrossCopy) bool {
        return self.settle_at.len > 0 and
            (self.progress.done -| self.settled >= settling.MAX_BYTES or nowMs() - self.settled_ms >= settling.MAX_MS);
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
            if (!end.ok) {
                if (side == .dst) self.refuse();
                self.fail("sync {s} on {s}: {s}", .{ tailOf(path), self.hostLabel(side), end.messageText() });
            }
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
            if ((!end.ok or !end.has_hash) and from_disk and std.mem.startsWith(u8, end.messageText(), "sync")) self.refuse();
            return self.digestOf(side, path, &end);
        }
    }

    fn digestOf(self: *CrossCopy, side: Side, path: []const u8, end: *const fsdrive.JobEnd) ?[64]u8 {
        if (end.ok and end.has_hash) return end.hash;
        self.fail("hash {s} on {s}: {s}", .{
            tailOf(path),                                                               self.hostLabel(side),
            if (end.messageText().len > 0) end.messageText() else "no digest returned",
        });
        return null;
    }

    /// The files of this computer are read here: a job for each of thousands takes longer than the rest.
    fn hashHere(self: *CrossCopy, path: []const u8, from_disk: bool) ?[64]u8 {
        var st: c.struct_stat = undefined;
        var z: [4096]u8 = undefined;
        const ok = if (pathz.pathZ(&z, path)) |p| c.stat(p, &st) == 0 else |_| false;
        const digest = (if (ok) hashFile(path, @intCast(@max(st.st_size, 0)), if (from_disk) .disk else .memory, null) else error.Unreadable) catch |err| {
            self.fail("hash {s} on local: {s}", .{ tailOf(path), fsserve.errnoName(@as(c_int, -1)) });
            if (err == error.NotSynced) self.refuse();
            return null;
        };
        return std.fmt.bytesToHex(digest, .lower);
    }

    /// `fresh` is for a folder that this attempt made: nothing is at the destination, and nobody is asked.
    fn copyFile(self: *CrossCopy, src_path: []const u8, wanted: []const u8, size: u64, allow_resume: bool, fresh: bool) bool {
        self.progress.setFile(src_path);
        self.found_file = false;
        self.other_version = false;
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
        if (allow_resume and !fresh) {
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
                    self.found_file = sh != null and dh != null and std.mem.eql(u8, &sh.?, &dh.?);
                    if (!self.retryable_transport) self.fail_len = before;
                }
            }
            if (self.retryable_transport) return false;
            self.other_version = self.again and !self.found_file;
            if (self.found_file or self.other_version) {
                // Read here it was synced for that already (`hashFound`). An older daemon does not do so.
                if (self.move and self.found_file and !waiting and self.dst_host.len > 0 and !self.syncDst("fsync", dst_path, 0)) return false;
                self.progress.resumed = std.math.add(u64, self.progress.resumed, size) catch {
                    self.fail("progress overflow while copying {s}", .{tailOf(dst_path)});
                    return false;
                };
                if (!self.progress.add(size) or !self.progress.entryDone()) {
                    self.fail("progress overflow while copying {s}", .{tailOf(dst_path)});
                    return false;
                }
                return self.other_version or self.carryAttrs(src_path, dst_path, true);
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
        if (!waiting) delayForTest("SKETERM_FSJOB_WRITTEN_DELAY_MS");
        // The version whose text was just sent, if the two hashes agree. Asked
        // later, a source saved again would lend its time to the older text.
        var arena_meta = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_meta.deinit();
        const sent = self.statProbe(.src, arena_meta.allocator(), src_path);
        if (sent) |e| self.dst.tell("utimens", .{ .path = part, .atime_ms = @as(?i64, e.atime_ms), .mtime_ms = @as(?i64, e.mtime_ms) }) catch {};
        const sh = self.hashCached(.src, src_path) orelse return false;
        const before = self.fail_len;
        // The text of a file that is replaced must not be lost to a power cut
        // before the new one is on the disk.
        const synced = (waiting and !(replaces orelse self.present(.dst, dst_path) orelse true)) or
            self.syncDst("fsync", part, size);
        const found = if (!synced) null else if (resumed_from > 0) self.hashFound(part) else self.hashCached(.dst, part);
        // A part that its disk refused in an earlier attempt may tell of that only now.
        if (found == null and (resumed_from == 0 or self.retryable_transport)) return false;
        self.fail_len = before;
        if (found == null or !std.mem.eql(u8, &sh, &found.?)) {
            const full = self.isFull(part, size);
            if (resumed_from > 0 or (allow_resume and self.begun > 0 and self.doubt == self.begun)) {
                // The staged prefix did not belong to this source after
                // all, or its computer lost what it got before a restart.
                // Start it over from zero rather than fail.
                self.progress.done -|= size;
                self.progress.resumed -|= resumed_from;
                self.notice("staged partial for {s} did not verify -- restarting the file", .{tailOf(dst_path)});
                return self.copyFile(src_path, dst_path, size, false, false);
            }
            self.wrongText(src_path, dst_path, waiting, full);
            return false;
        }
        const dh = found.?;
        if (!self.mayReplace(src_path, dst_path)) {
            self.dst.deletePath(part) catch {};
            return false;
        }
        if (!self.carryAttrs(src_path, part, false)) return false;
        if (sent) |e| if (!self.giveRights(src_path, part, e.mode, e.mode_alone)) self.loseAccess(src_path);
        // Verification precedes replacement: a corrupt transfer can
        // never destroy the destination that existed before this job.
        if (!self.renameDstClaimed(part, dst_path, &dh, size)) return false;
        if (self.statProbe(.dst, arena_meta.allocator(), dst_path)) |e|
            if (!self.arrived(src_path, dst_path, sent, e, &dh, size, waiting)) return false;
        if (!self.progress.entryDone()) {
            self.fail("file-count overflow while copying {s}", .{tailOf(dst_path)});
            return false;
        }
        return self.settleStep();
    }

    /// Whether `size` bytes have no room beside `path`. A network mount says nothing when its server is full, or only later.
    fn isFull(self: *CrossCopy, path: []const u8, size: u64) bool {
        const room = self.dst.statFs(parentOf(path)) catch return false;
        return room.bavail *| room.frsize < size;
    }

    /// Say why the copy of a file is not the text that was sent. `seen_ns` is the source as it was sent.
    fn wrongText(self: *CrossCopy, src_path: []const u8, dst_path: []const u8, waiting: bool, full: bool) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        // Else what was read was changed on the way.
        const now = self.statProbe(.src, arena.allocator(), src_path);
        if (now != null and now.?.ctime_ns == self.seen_ns) self.refuse();
        if (full) {
            self.fail("{s}: no space left at the destination", .{tailOf(src_path)});
        } else if (!waiting or self.settle()) {
            self.fail("{s}: checksum mismatch after transfer", .{tailOf(dst_path)});
        } // Else the disk refused it, and says so, but memory had let go of it before anybody asked.
    }

    /// A file on its way, one of many (`startSmall`).
    const Small = struct {
        arena: std.heap.ArenaAllocator,
        /// Not to be looked at any more once the copy failed: the manifest goes first.
        item: *ManifestItem,
        size: u64,
        src: []const u8,
        dst: []const u8,
        part: []const u8,
        waiting: bool,
        step: enum { read, written, named } = .read,
        /// What was asked and not read yet, each once.
        first: ?u32 = null,
        data: ?u32 = null,
        sent: ?u32 = null,
        sum: [2]?u32 = .{ null, null },
        text: [2]?u32 = .{ null, null },
        empty: ?u32 = null,
        write: ?u32 = null,
        sync: ?u32 = null,
        name: ?u32 = null,
        there: ?u32 = null,
        last: ?u32 = null,
        /// The source as it was when its text was sent, and the digest of the copy.
        entry: ?fsdrive.Entry = null,
        digest: [64]u8 = undefined,
    };

    /// How many files may be on their way at once, and how many bytes. A daemon that knows no `fs_settle` has more to
    /// do for each: a record for each digest, and two syncs.
    const SMALL_FILES: usize = 64;
    const SMALL_FILES_OLD: usize = 16;
    const SMALL_BYTES: u64 = 4 << 20;
    /// Up to this size a daemon without `fs_settle` is asked for the text of a file again and not for its digest: it
    /// keeps a record of each job, on the disk, which takes longer.
    const READ_AGAIN: u64 = 256 << 10;

    /// `lost`: `side` does not answer any more, or nobody knows what was answered.
    const SmallError = error{ Lost, Failed };

    /// Whether `startSmall` may have this file. `fresh` as for `copyFile`: with nothing at the destination there is
    /// nothing to ask, to keep or to go on with.
    fn isSmall(self: *const CrossCopy, item: *const ManifestItem, fresh: bool) bool {
        return fresh and item.kind == .file and item.size <= XFER_CHUNK and !self.again and self.only_if == null and !self.here();
    }

    /// Begin a file, and go on with those before it while there is no room. Each file takes the steps of `copyFile` in
    /// their order, and gets its name only once its text was compared, but many are on their way at once: over a
    /// network the answer to each step takes longer than a small file. It counts when all of it is done
    /// (`finishSmall`). When a connection is lost `copyFile` does what was on its way once more.
    fn startSmall(self: *CrossCopy, item: *ManifestItem, src_path: []const u8, dst_path: []const u8) bool {
        // A cut that has each file synced by itself stops at the first one that the disk refuses, and no other is lost.
        const most = if (self.move and !self.waits(dst_path)) 1 else if (self.knowsSettle(.src) and self.knowsSettle(.dst)) SMALL_FILES else SMALL_FILES_OLD;
        while (self.small.items.len > 0 and (self.small.items.len >= most or self.small_bytes + item.size > SMALL_BYTES))
            if (!self.turnSmall()) return false;
        if (self.small.items.len == 0) self.small_since = self.reconnects;
        self.found_file = false;
        self.other_version = false;
        self.progress.setFile(src_path);
        const file = self.addSmall(item, src_path, dst_path) catch {
            self.fail("out of memory while copying {s}", .{tailOf(src_path)});
            return false;
        };
        self.askSource(file) catch |err| return self.smallFailed(.src, err);
        return true;
    }

    fn knowsSettle(self: *CrossCopy, side: Side) bool {
        return self.hostOf(side).len == 0 or self.fsOf(side).conn.caps.fs_settle;
    }

    fn addSmall(self: *CrossCopy, item: *ManifestItem, src_path: []const u8, dst_path: []const u8) !*Small {
        const file = try self.allocator.create(Small);
        errdefer self.allocator.destroy(file);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const src = try a.dupe(u8, src_path);
        const part = try std.fmt.allocPrint(a, "{s}" ++ PART_SUFFIX, .{dst_path});
        file.* = .{ .arena = arena, .item = item, .size = item.size, .src = src, .dst = part[0..dst_path.len], .part = part, .waiting = self.waits(dst_path) };
        try self.small.append(self.allocator, file);
        self.small_bytes += item.size;
        return file;
    }

    fn askSource(self: *CrossCopy, file: *Small) fsdrive.Error!void {
        const away = self.src_host.len > 0;
        if (away) file.first = try self.src.ask("stat", .{ .path = file.src });
        if (file.size > 0) file.data = try self.src.readSubmit(file.src, 0, @intCast(file.size));
        if (!away) return;
        file.sent = try self.src.ask("stat", .{ .path = file.src });
        try self.askDigest(.src, file, file.src);
    }

    fn askDigest(self: *CrossCopy, side: Side, file: *Small, path: []const u8) fsdrive.Error!void {
        const at = @intFromEnum(side);
        if (self.knowsSettle(side) or file.size > READ_AGAIN) {
            file.sum[at] = try self.fsOf(side).ask("hash", .{ .path = path, .lazy = true });
        } else file.text[at] = try self.fsOf(side).readSubmit(path, 0, @intCast(file.size + 1));
    }

    /// Everything that was begun is copied.
    fn finishSmall(self: *CrossCopy) bool {
        while (self.small.items.len > 0) if (!self.turnSmall()) return false;
        return true;
    }

    /// Each file one step further, the oldest first.
    fn turnSmall(self: *CrossCopy) bool {
        var i: usize = 0;
        while (i < self.small.items.len) {
            if (self.canceled()) return false;
            if (self.reconnects != self.small_since) return self.redoSmall();
            const file = self.small.items[i];
            const step = file.step;
            (switch (step) {
                .read => self.sendSmall(file),
                .written => self.nameSmall(file),
                .named => self.endSmall(file),
            }) catch |err| switch (err) {
                error.Lost => return self.redoSmall(),
                error.Failed => return false,
            };
            if (step == .named) self.freeSmall(self.small.orderedRemove(i)) else i += 1;
        }
        return true;
    }

    fn freeSmall(self: *CrossCopy, file: *Small) void {
        self.small_bytes -= file.size;
        file.arena.deinit();
        self.allocator.destroy(file);
    }

    fn dropSmall(self: *CrossCopy) void {
        for (self.small.items) |file| self.freeSmall(file);
        self.small.clearRetainingCapacity();
    }

    /// An op could not even be sent: true when what was on its way is copied nevertheless.
    fn smallFailed(self: *CrossCopy, side: Side, err: fsdrive.Error) bool {
        if (isTransportError(err) and !self.reconnect(side)) return false;
        return self.redoSmall();
    }

    /// Copy what is on its way one by one, after whatever came of it. What has its name already is found by its text.
    fn redoSmall(self: *CrossCopy) bool {
        if (!self.hearSmall(true)) return false;
        self.unforesee(.src);
        self.unforesee(.dst);
        self.src.cancelSubmitted();
        self.dst.cancelSubmitted();
        defer self.found_file = false;
        while (self.small.items.len > 0) {
            const file = self.small.items[0];
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            self.seen_ns = file.item.ctime_ns;
            if (!self.copyFile(file.src, file.dst, file.size, true, false)) return false;
            if (!self.sourceIs(file, self.statRequired(.src, arena.allocator(), file.src) orelse return false)) return false;
            self.freeSmall(self.small.orderedRemove(0));
        }
        return true;
    }

    /// What the disk said to the files on their way that nobody goes on with: another one failed first, or a connection
    /// was lost. A refusal is told once, so it has to count here too. `wait` for what is not answered yet.
    /// @return false when there was one.
    fn hearSmall(self: *CrossCopy, wait: bool) bool {
        var good = true;
        for (self.small.items) |file| {
            for ([_]*?u32{ &file.empty, &file.write, &file.sync, &file.name }) |asked| {
                const req = asked.* orelse continue;
                if (!self.dst.answered(req) and (!wait or self.dst_gone)) continue;
                const writes = asked == &file.write;
                const reply = self.takeReply(.dst, file, asked) catch |err| {
                    if (isTransportError(err)) return good;
                    continue;
                };
                good = good and reply != null and (!writes or reply.?.written == file.size);
                if (reply) |said| {
                    if (!writes or said.written == file.size) continue;
                    self.refuse();
                    self.fail("write {s} on {s}: {d} of {d} bytes accepted", .{ tailOf(file.part), self.hostLabel(.dst), said.written, file.size });
                } else if (asked == &file.empty or writes) {
                    self.writeRefused(file.part, if (writes) file.size else 0, fsdrive.Error.FsOpFailed);
                } else self.failOp(.dst, if (asked == &file.name) "rename" else "fsync", file.part, fsdrive.Error.FsOpFailed);
            }
        }
        if (self.dst.unsynced) self.refuse();
        return good;
    }

    fn sourceIs(self: *CrossCopy, file: *const Small, now: fsdrive.Entry) bool {
        if (file.item.matches(now)) return true;
        self.fail("source changed while copying: {s}", .{tailOf(file.src)});
        return false;
    }

    /// The reply to one of the asks of a file, null when it was refused.
    fn replyTo(self: *CrossCopy, side: Side, file: *Small, asked: *?u32) SmallError!?fsdrive.Reply {
        return self.takeReply(side, file, asked) catch |err| self.lose(side, err);
    }

    fn takeReply(self: *CrossCopy, side: Side, file: *Small, asked: *?u32) fsdrive.Error!?fsdrive.Reply {
        const req = asked.* orelse return fsdrive.Error.BadRequest;
        asked.* = null;
        const patience = fsdrive.OP_TIMEOUT_MS + fsdrive.uploadBudgetMs(self.small_bytes);
        return self.fsOf(side).answer(file.arena.allocator(), req, patience) catch |err|
            if (err == fsdrive.Error.FsOpFailed) null else err;
    }

    fn lose(self: *CrossCopy, side: Side, err: fsdrive.Error) SmallError {
        return if (isTransportError(err) and !self.reconnect(side)) error.Failed else error.Lost;
    }

    /// The digest of the text that is at `path`, which `askDigest` asked for if that is another computer.
    fn digestFor(self: *CrossCopy, side: Side, file: *Small, path: []const u8) SmallError![64]u8 {
        if (self.hostOf(side).len == 0) return self.hashHere(path, false) orelse error.Failed;
        if (file.text[@intFromEnum(side)]) |req| {
            file.text[@intFromEnum(side)] = null;
            var text = (try self.textOf(side, req, path)).data;
            defer text.deinit(self.allocator);
            var digest: [Sha256.digest_length]u8 = undefined;
            Sha256.hash(text.items, &digest, .{});
            return std.fmt.bytesToHex(digest, .lower);
        }
        const started = try self.replyTo(side, file, &file.sum[@intFromEnum(side)]) orelse {
            self.failOp(side, "hash", path, fsdrive.Error.FsOpFailed);
            return error.Failed;
        };
        const end = self.fsOf(side).waitJobAlive(started.job, 120_000) catch |err| return self.lose(side, err);
        return self.digestOf(side, path, &end) orelse error.Failed;
    }

    fn textOf(self: *CrossCopy, side: Side, req: u32, path: []const u8) SmallError!fsdrive.PendingOp {
        return self.fsOf(side).awaitSubmitted(req, fsdrive.OP_TIMEOUT_MS + fsdrive.uploadBudgetMs(self.small_bytes)) catch |err| {
            if (err != fsdrive.Error.FsOpFailed) return self.lose(side, err);
            self.failOp(side, "read", path, err);
            return error.Failed;
        };
    }

    /// The text is here: send it.
    fn sendSmall(self: *CrossCopy, file: *Small) SmallError!void {
        const a = file.arena.allocator();
        const away = self.src_host.len > 0;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        const seen = if (away) (try self.replyTo(.src, file, &file.first) orelse {
            self.failOp(.src, "stat", file.src, fsdrive.Error.FsOpFailed);
            return error.Failed;
        }).entry orelse return error.Lost else null;
        if (seen) |now| {
            if (!self.sourceIs(file, now)) return error.Failed;
            file.item.mode_alone = now.mode_alone;
        }
        if (file.data) |req| {
            file.data = null;
            text = (try self.textOf(.src, req, file.src)).data;
        }
        // Shorter or longer than it was: `copyFile` has the words for that.
        if (text.items.len != file.size) return error.Lost;
        file.entry = if (away) if (try self.replyTo(.src, file, &file.sent)) |reply| reply.entry else null else self.look(.src, a, file.src) catch null;
        self.askWritten(file, text.items) catch |err| return self.lose(.dst, err);
        file.step = .written;
    }

    fn askWritten(self: *CrossCopy, file: *Small, text: []const u8) fsdrive.Error!void {
        self.dst.lazy = file.waiting;
        defer self.dst.lazy = false;
        var flags = fsdrive.WriteFlags{ .create = true, .truncate = true, .keep = !file.waiting };
        if (self.dst.conn.caps.fs_create_mode) flags.mode = 0o600 else {
            file.empty = try self.dst.askWrite(file.part, 0, "", flags);
            try self.dst.tell("chmod", .{ .path = file.part, .mode = @as(u32, 0o600) });
        }
        file.write = try self.dst.askWrite(file.part, 0, text, flags);
        if (file.entry) |e| try self.dst.tell("utimens", .{ .path = file.part, .atime_ms = @as(?i64, e.atime_ms), .mtime_ms = @as(?i64, e.mtime_ms) });
        if (!file.waiting) {
            delayForTest("SKETERM_FSJOB_WRITTEN_DELAY_MS");
            file.sync = try self.dst.ask("fsync", .{ .path = file.part });
        }
        if (self.dst_host.len > 0) try self.askDigest(.dst, file, file.part);
    }

    /// The text arrived: compare it, and give it its name.
    fn nameSmall(self: *CrossCopy, file: *Small) SmallError!void {
        const size = file.size;
        if (file.empty != null and try self.replyTo(.dst, file, &file.empty) == null) return self.smallRefused(file, 0);
        const wrote = try self.replyTo(.dst, file, &file.write) orelse return self.smallRefused(file, size);
        if (wrote.written != size) {
            self.refuse();
            self.fail("write {s} on {s}: {d} of {d} bytes accepted", .{ tailOf(file.part), self.hostLabel(.dst), wrote.written, size });
            return error.Failed;
        }
        if (!file.waiting and try self.replyTo(.dst, file, &file.sync) == null) {
            const before = self.fail_len;
            self.progress.setFile(file.src);
            self.failOp(.dst, "fsync", file.part, fsdrive.Error.FsOpFailed);
            if (!isNoEnt(self.dst)) self.refusedText(file.part, size, before);
            return error.Failed;
        }
        const sent = if (self.src_host.len == 0) self.hashCached(.src, file.src) orelse return error.Failed else blk: {
            const digest = try self.digestFor(.src, file, file.src);
            if (file.entry) |e| self.hashRemember(.src, e, &digest);
            break :blk digest;
        };
        file.digest = try self.digestFor(.dst, file, file.part);
        if (!std.mem.eql(u8, &sent, &file.digest)) {
            self.seen_ns = file.item.ctime_ns;
            self.wrongText(file.src, file.dst, file.waiting, self.isFull(file.part, size));
            return error.Failed;
        }
        if (!self.carryAttrs(file.src, file.part, false)) return error.Failed;
        if (self.reconnects != self.small_since) return error.Lost;
        self.askNamed(file) catch |err| return self.lose(.dst, err);
        file.step = .named;
    }

    fn smallRefused(self: *CrossCopy, file: *Small, len: usize) SmallError {
        self.progress.setFile(file.src);
        self.writeRefused(file.part, len, fsdrive.Error.FsOpFailed);
        return error.Failed;
    }

    fn askNamed(self: *CrossCopy, file: *Small) fsdrive.Error!void {
        self.dst.lazy = file.waiting;
        defer self.dst.lazy = false;
        if (file.entry) |e| _ = self.giveRights(file.src, file.part, e.mode, e.mode_alone);
        file.name = try self.dst.ask("rename", .{ .path = file.part, .to = file.dst });
        file.there = try self.dst.ask("stat", .{ .path = file.dst });
        if (self.src_host.len > 0) file.last = try self.src.ask("stat", .{ .path = file.src });
    }

    /// It has its name: see that it is there, and that the source is still what was sent.
    fn endSmall(self: *CrossCopy, file: *Small) SmallError!void {
        const a = file.arena.allocator();
        if (try self.replyTo(.dst, file, &file.name) == null) {
            self.failOp(.dst, "rename", file.dst, fsdrive.Error.FsOpFailed);
            return error.Failed;
        }
        self.noteRename(file.dst);
        const there = if (try self.replyTo(.dst, file, &file.there)) |reply| reply.entry else null;
        if (there) |e| if (!self.arrived(file.src, file.dst, file.entry, e, &file.digest, file.size, file.waiting)) return error.Failed;
        const now = if (self.src_host.len > 0) (try self.replyTo(.src, file, &file.last) orelse {
            self.failOp(.src, "stat", file.src, fsdrive.Error.FsOpFailed);
            return error.Failed;
        }).entry orelse return error.Lost else self.statRequired(.src, a, file.src) orelse return error.Failed;
        if (!self.sourceIs(file, now)) return error.Failed;
        if (self.progress.add(file.size) and self.progress.entryDone()) return;
        self.fail("progress overflow while copying {s}", .{tailOf(file.dst)});
        return error.Failed;
    }

    /// The copy `e` has its final name: remember its digest for it, so that a later look does not read the whole file
    /// again, and see what it became.
    fn arrived(self: *CrossCopy, src_path: []const u8, dst_path: []const u8, sent: ?fsdrive.Entry, e: fsdrive.Entry, digest: *const [64]u8, size: u64, waiting: bool) bool {
        if (std.mem.eql(u8, e.kind, "file") and e.size == size) self.hashRemember(.dst, e, digest);
        if (sent) |from| self.checkRights(src_path, from.mode, e.mode);
        if (!waiting or e.dev == self.settle_dev) return true;
        self.fail("another disk was mounted at {s} during the copy", .{tailOf(std.fs.path.dirname(dst_path) orelse "/")});
        return false;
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

    /// Whether the numbers of files at the destination tell what they are. Asked once for all in a row that are on one
    /// disk: over a network the answer takes as long as a small file.
    const Numbers = struct {
        cc: *CrossCopy,
        dev: ?u64 = null,
        tell: bool = false,

        fn told(self: *Numbers, path: []const u8, dev: u64) bool {
            if (self.dev != dev) self.* = .{ .cc = self.cc, .dev = dev, .tell = self.cc.diskOf(.dst, path).kind != .other };
            return self.tell;
        }
    };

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
                            self.writeRefused(part, chunk.len, err);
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
                            self.writeRefused(part, w.len, err);
                            return false;
                        }
                        failed_side = .dst;
                        break :engine;
                    };
                    unacked_bytes -= w.len;
                    if (p.written != w.len) {
                        self.refuse();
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
    /// attempt committed and only its reply died.
    fn renameDstClaimed(self: *CrossCopy, from: []const u8, to: []const u8, expected: *const [64]u8, size: u64) bool {
        while (true) {
            self.dst.rename(from, to) catch |err| {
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
            self.noteRename(to);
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

    /// Have the file on the disk, with the same reconnect-and-retry
    /// treatment as the byte path.
    fn syncDst(self: *CrossCopy, what: []const u8, path: []const u8, size: u64) bool {
        while (true) {
            self.dst.fsync(path) catch |err| {
                const before = self.fail_len;
                if (self.recoverOrFail(.dst, what, path, err)) continue;
                if (!self.retryable_transport and !isNoEnt(self.dst)) self.refusedText(path, size, before);
                return false;
            };
            return true;
        }
    }

    fn renameDst(self: *CrossCopy, from: []const u8, to: []const u8) bool {
        while (true) {
            self.dst.rename(from, to) catch |err| {
                if (!self.recoverOrFail(.dst, "rename", to, err)) return false;
                continue;
            };
            self.noteRename(to);
            return true;
        }
    }

    fn noteRename(self: *CrossCopy, to: []const u8) void {
        if (self.dst.unsynced) self.refuse();
        if (self.farDisk(to) != null) return;
        const folder = parentOf(to);
        @memcpy(self.last_buf[0..folder.len], folder);
        self.last_len = folder.len;
    }

    /// Make sure of a folder at the destination. One that this makes gets the
    /// source's permissions and attributes; one that was there keeps its own,
    /// and its tags are joined with those of the source.
    /// Null when it failed, else whether it was made.
    fn folderDst(self: *CrossCopy, src_path: []const u8, path: []const u8, source: fsdrive.Entry) ?bool {
        self.dst.lazy = self.waits(path);
        defer self.dst.lazy = false;
        if (!self.mkdirDst(path)) return null;
        if (!self.made and self.settle_at.len > 0 and !self.noteDisk(path, self.found[0], self.settle_dev)) return null;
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
        self.dst.tell("chmod", .{ .path = dst_path, .mode = alone orelse mode, .exact = true }) catch {};
        return kept;
    }

    /// Say it when a copy is open to more people than its source, as on a disk
    /// that knows no permissions.
    fn checkRights(self: *CrossCopy, src_path: []const u8, asked: u32, got: u32) void {
        if (fsjob.opensMore(asked, got)) self.progress.lose("the permissions of {f} were not kept", .{Name{ .path = src_path }});
    }

    /// The flags for a write to the partial at `off`, which nobody else can read
    /// until it is whole. Null when it failed.
    fn partFlags(self: *CrossCopy, part: []const u8, off: u64) ?fsdrive.WriteFlags {
        const flags = fsdrive.WriteFlags{ .create = true, .truncate = off == 0, .keep = !self.dst.lazy };
        while (true) {
            return self.dst.privateFlags(part, flags) catch |err| {
                if (!self.recoverOrFail(.dst, "write", part, err)) return null;
                continue;
            };
        }
    }

    fn loseAccess(self: *CrossCopy, src_path: []const u8) void {
        self.progress.lose("the access list of {f} was not kept", .{Name{ .path = src_path }});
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
            if (!kept) self.progress.lose("{f} of {f} was not kept", .{ Name{ .path = if (tags) "a tag" else attr.name }, Name{ .path = src_path } });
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
            if (self.dst.unsynced) self.refuse();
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

        pub fn refused(self: Mover, path: []const u8) void {
            self.cc.fail("sync {s} on local: {s}", .{ tailOf(path), fsserve.errnoName(@as(c_int, -1)) });
            self.cc.refuse();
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
                if (fsjob.durable_state.began) |*began| began.moved += 1;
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
    fn tryRenameMove(self: *CrossCopy, src_path: []const u8, dst_path: []const u8, durable: CrossDurable, resumed: bool) RenameMove {
        // Whether an earlier try may have renamed it without a word.
        var tried = resumed;
        while (true) {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const dst_current = self.statProbe(.src, arena.allocator(), dst_path);
            const src_current = self.statProbe(.src, arena.allocator(), src_path);
            if (tried) if (dst_current) |there| if (self.movedHere(durable, src_path, src_current, dst_path, there)) {
                if (src_current != null) self.progress.tell("what is in {f} now was not moved", .{Name{ .path = src_path }});
                return .moved;
            };
            const current = src_current orelse {
                self.fail("cannot resolve same-host move source identity: {s}", .{tailOf(src_path)});
                return .failed;
            };
            if (!self.isTheSource(durable, src_path, current)) {
                self.fail("same-host move source was replaced; retained it: {s}", .{tailOf(src_path)});
                return .failed;
            }
            // Where no number tells, a file that is there may be the source: moved, and edited since.
            if (tried) if (dst_current) |there| if (!std.mem.eql(u8, there.kind, "dir") and !(asItWas(durable, current) orelse true) and self.diskOf(.src, src_path).kind != .journaled) {
                self.fail("{s} was changed meanwhile, and may have been moved already; nothing was replaced. To begin anew, dismiss this and cut it again", .{std.fs.path.basename(src_path)});
                return .failed;
            };
            const result = if (self.no_replace) self.src.renameNoReplace(src_path, dst_path) else self.src.rename(src_path, dst_path);
            result catch |err| {
                if (isTransportError(err)) {
                    if (!self.reconnect(.src)) return .failed;
                    tried = true;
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

    fn copyLink(self: *CrossCopy, target: []const u8, dst_path: []const u8) bool {
        self.other_version = false;
        if (self.again) {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            if (self.statProbe(.dst, arena.allocator(), dst_path)) |there| {
                if (std.mem.eql(u8, there.kind, "link") and std.mem.eql(u8, there.target orelse "", target)) return true;
            }
            self.other_version = true;
            return !self.retryable_transport;
        }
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
        if (!self.renameDst(temp, dst_path)) {
            self.dst.deletePath(temp) catch {};
            return false;
        }
        return true;
    }

    fn copyManifest(self: *CrossCopy, manifest: *Manifest, src_root: []const u8, dst_root: []const u8, root: fsdrive.Entry, allow_resume: bool) bool {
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
        if (self.move and !self.staged) if (self.sourceWithin(manifest, root, src_root, dst_root, .before)) |overlap| return self.nothingMoved(overlap, dst_root);
        const root_ours = self.folderDst(src_root, dst_root, root) orelse return false;
        const root_at = manifest.items.items.len;
        if (self.already) |*set| set.deinit(self.allocator);
        self.already = std.DynamicBitSetUnmanaged.initEmpty(self.allocator, root_at + 1) catch null;
        if (self.already) |*set| if (!root_ours) set.set(root_at);
        self.tree = .{ .manifest = manifest, .src = src_root, .dst = dst_root };
        for (manifest.items.items, 0..) |*item, at| {
            // Of what is on its way nobody can vouch.
            if (self.settleDue() and !(self.finishSmall() and self.settleStep())) return false;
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
            const fresh = item.kind == .file and if (std.fs.path.dirname(item.rel)) |rel| if (manifest.indexOf(rel)) |i| ours.isSet(i) else false else root_ours;
            const small = !twins.isSet(at) and self.isSmall(item, fresh);
            if (small and self.src_host.len > 0) {
                if (!self.startSmall(item, sp, dp)) return false;
                continue;
            }
            if (!small and item.kind != .dir and !self.finishSmall()) return false;
            var stat_arena = std.heap.ArenaAllocator.init(self.allocator);
            defer stat_arena.deinit();
            const current = self.statRequired(.src, stat_arena.allocator(), sp) orelse return false;
            item.mode_alone = current.mode_alone;
            self.seen_ns = current.ctime_ns;
            if (!item.matches(current)) {
                self.fail("source changed while copying: {s}", .{tailOf(sp)});
                return false;
            }
            if (small) {
                if (!self.startSmall(item, sp, dp)) return false;
                continue;
            }
            // It was there. Either somebody took it away, or this is the folder below a disk that is not mounted.
            if (self.again and !(self.present(.dst, dp) orelse false)) return self.copyGone("{s} is missing", dp);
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
                    ours.unset(at);
                    if (self.already) |*set| set.set(at);
                },
                .file => {
                    if (!self.copyFile(sp, dp, item.size, allow_resume, fresh)) return false;
                    if (self.already) |*set| if (self.found_file) set.set(at);
                    _ = stat_arena.reset(.retain_capacity);
                    const after = self.statRequired(.src, stat_arena.allocator(), sp) orelse return false;
                    if (!item.matches(after)) {
                        self.fail("source changed while copying: {s}", .{tailOf(sp)});
                        return false;
                    }
                },
                .link => if (!self.copyLink(item.target, dp)) return false,
                .other => {
                    self.fail("unsupported source entry was not copied: {s}", .{tailOf(sp)});
                    return false;
                },
            }
            if (item.kind != .dir and self.other_version and !self.leave(manifest, at, CHANGED)) return false;
            if (twins.isSet(at)) if (self.statProbe(.dst, stat_arena.allocator(), dp)) |there| {
                placed.put(self.allocator, .{ there.dev, there.ino }, name) catch {
                    self.fail("cannot compare the names in {s}", .{tailOf(src_root)});
                    return false;
                };
            };
        }
        if (!self.finishSmall()) return false;
        // From the deepest folder up to the root. Nobody waits for each, so a connection that was lost takes some along:
        // those are done once more.
        var i = root_at + 1;
        while (i > 0) {
            const from = i;
            const since = self.reconnects;
            var told: usize = 0;
            while (i > 0 and told < FOLDERS_TOLD) {
                i -= 1;
                if (i == 0) {
                    if (self.staged or root_ours) self.endFolder(src_root, dst_root, root.mode, root.mode_alone, root.atime_ms, root.mtime_ms);
                    break;
                }
                const item = &manifest.items.items[i - 1];
                if (item.kind != .dir or !(self.staged or ours.isSet(i - 1))) continue;
                var sbuf: [4096]u8 = undefined;
                var dbuf: [4096]u8 = undefined;
                const sp = treePath(&sbuf, src_root, item.rel) orelse continue;
                const dp = treePath(&dbuf, dst_root, item.rel) orelse continue;
                self.endFolder(sp, dp, item.mode, item.mode_alone, item.atime_ms, item.mtime_ms);
                told += 1;
            }
            _ = self.present(.dst, dst_root);
            if (self.retryable_transport) return false;
            if (self.reconnects != since) i = from;
        }
        return true;
    }

    const FOLDERS_TOLD: usize = 64;

    /// Nothing is made in this folder any more: give it the rights and the times of its source.
    fn endFolder(self: *CrossCopy, src_path: []const u8, dst_path: []const u8, mode: u32, alone: ?u32, atime_ms: i64, mtime_ms: i64) void {
        _ = self.giveRights(src_path, dst_path, mode, alone);
        self.dst.tell("utimens", .{ .path = dst_path, .atime_ms = @as(?i64, atime_ms), .mtime_ms = @as(?i64, mtime_ms) }) catch {};
    }

    /// Copy everything, have it on the disk, and see that the source is still what was copied.
    fn copyAll(self: *CrossCopy, allow_resume: bool, manifest: *Manifest, root: fsdrive.Entry, src_root: []const u8, dst_root: []const u8, many: bool) bool {
        if (many) self.settleLater(if (!self.staged and self.present(.dst, dst_root) orelse true) dst_root else self.home[1]);
        // What was moved by name already is done.
        self.progress.total = self.progress.done + if (std.mem.eql(u8, root.kind, "file")) root.size else manifest.total;
        self.progress.entries_total = self.progress.entries_done + if (std.mem.eql(u8, root.kind, "dir")) manifest.files else 1;
        self.progress.emitNow();
        self.seen_ns = root.ctime_ns;
        const copied = switch (manifestKind(root.kind)) {
            .file => if (self.isSmall(&manifest.items.items[0], self.fresh_stage))
                self.startSmall(&manifest.items.items[0], src_root, dst_root) and self.finishSmall()
            else
                self.copyFile(src_root, dst_root, root.size, allow_resume, false),
            .link => self.copyLink(root.target orelse {
                self.fail("source symlink has no readable target: {s}", .{tailOf(src_root)});
                return false;
            }, dst_root) and self.progress.entryDone(),
            else => self.copyManifest(manifest, src_root, dst_root, root, allow_resume),
        };
        if (copied) delayForTest("SKETERM_FSJOB_PRE_SYNC_DELAY_MS");
        if (!copied or !self.settle()) return false;
        if (std.mem.eql(u8, root.kind, "dir")) return self.validateManifest(manifest, src_root, root);
        if (self.other_version and !self.leave(manifest, 0, CHANGED)) return false;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const current = self.statRequired(.src, arena.allocator(), src_root) orelse return false;
        if (rootMatches(root, current)) return true;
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

    /// The names, sizes and times of what was copied. The copy has the same, on any disk and after any mount, until
    /// somebody changes it.
    fn fingerprint(manifest: *const Manifest) [Sha256.digest_length * 2]u8 {
        var hasher = Sha256.init(.{});
        for (manifest.items.items) |*item| {
            const file = item.kind == .file;
            var buf: [96]u8 = undefined;
            hasher.update(std.fmt.bufPrint(&buf, "{d} {t} {d} {d} {d} ", .{
                item.rel.len, item.kind, if (file) item.size else 0, if (file) @divFloor(item.mtime_ns, std.time.ns_per_s) else 0, item.target.len,
            }) catch unreachable);
            hasher.update(item.rel);
            hasher.update(item.target);
        }
        return std.fmt.bytesToHex(hasher.finalResult(), .lower);
    }

    fn durableMatchesRoot(durable: CrossDurable, root: fsdrive.Entry) bool {
        return std.mem.eql(u8, durable.source_kind, root.kind) and durable.source_dev == root.dev and durable.source_ino == root.ino;
    }

    /// Whether the entry at the path of the source is still the one of the record. A disk may get another device
    /// number each time it is mounted, and files too on FAT and behind a mount. A daemon that cannot say what disk that
    /// is may stand in the folder below one that is not mounted.
    fn isTheSource(self: *CrossCopy, durable: CrossDurable, path: []const u8, now: fsdrive.Entry) bool {
        if (!std.mem.eql(u8, durable.source_kind, now.kind)) return false;
        if (durable.source_ino == now.ino) return true;
        return (self.src_host.len == 0 or self.src.conn.caps.fs_settle) and self.diskOf(.src, path).kind != .journaled;
    }

    /// Whether an attempt before this one may have renamed the source and could not say so any more. Not once it is
    /// written down that it is copied.
    fn mayHaveRenamed(phase: []const u8) bool {
        if (!std.mem.eql(u8, phase, "rename_planned")) return false;
        return if (fsjob.durable_state.began) |began| !began.copying else true;
    }

    /// Whether the entry at the destination is the source, renamed by such an attempt.
    fn movedHere(self: *CrossCopy, durable: CrossDurable, src_path: []const u8, now: ?fsdrive.Entry, dst_path: []const u8, there: fsdrive.Entry) bool {
        const same_number = durableMatchesRoot(durable, there);
        const e = now orelse {
            // That it is not there proves nothing: its disk may be away, or somebody renamed it.
            if (self.diskOf(.src, dst_path).kind == .journaled) return same_number;
            if (!(asItWas(durable, there) orelse false)) return false;
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const beside = self.statProbe(.src, arena.allocator(), parentOf(src_path)) orelse return false;
            return beside.dev == there.dev;
        };
        // Something has the name of the source. After a new mount its number may be anybody's, but not its size and time.
        const still = asItWas(durable, e) orelse return same_number and !durableMatchesRoot(durable, e);
        if (self.diskOf(.src, dst_path).kind == .journaled) return same_number and !durableMatchesRoot(durable, e);
        return !still and asItWas(durable, there).?;
    }

    /// Whether this has the kind, the size and the time that the source had at first. Null when no record says those.
    fn asItWas(durable: CrossDurable, now: fsdrive.Entry) ?bool {
        const began = fsjob.durable_state.began orelse return null;
        if (began.mtime_ns == 0) return null;
        return std.mem.eql(u8, durable.source_kind, now.kind) and now.size == began.size and now.mtime_ns == began.mtime_ns;
    }

    fn verifyDestination(self: *CrossCopy, manifest: *const Manifest, src_root: []const u8, dst_root: []const u8, root: fsdrive.Entry) bool {
        if (self.isLeft(manifest.items.items.len) and manifest.items.items[0].rel.len == 0) return true;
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
        var asked: usize = 0;
        defer for ([_]Side{ .src, .dst }) |side| self.unforesee(side);
        for (manifest.items.items, 0..) |*item, at| {
            var sbuf: [4096]u8 = undefined;
            var dbuf: [4096]u8 = undefined;
            while (asked < @min(at + LOOKS_AHEAD, manifest.items.items.len)) : (asked += 1) {
                const next = &manifest.items.items[asked];
                if (self.isLeft(asked)) continue;
                if (next.kind == .file) self.foresee(.src, treePath(&sbuf, src_root, next.rel) orelse return false);
                self.foresee(.dst, treePath(&dbuf, dst_root, next.rel) orelse return false);
            }
            const sp = treePath(&sbuf, src_root, item.rel) orelse return false;
            const dp = treePath(&dbuf, dst_root, item.rel) orelse return false;
            if (!self.isLeft(at) and !self.verifyEntry(item, sp, dp, false)) return false;
        }
        return true;
    }

    /// How many entries `verifyDestination` asks for ahead.
    const LOOKS_AHEAD: usize = 64;

    /// One entry of `verifyDestination`; `from_disk` does not believe what is only in memory there.
    fn verifyEntry(self: *CrossCopy, item: *const ManifestItem, sp: []const u8, dp: []const u8, from_disk: bool) bool {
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
                // Nothing else can have its name, which is a random one.
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                if (self.statProbe(.src, arena.allocator(), durable.quarantine) != null) {
                    self.hashRefreshAfterRename(.src, durable.quarantine);
                    return true;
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
                self.fail(transfer.Owed.retained ++ "{s}", .{quarantine});
                return false;
            };
            return true;
        }
    }

    /// Whether the destination is where it was, and has what an earlier attempt put there. Where it has not, its disk
    /// is not mounted, and what goes on would end in the folder below it.
    fn stillThere(self: *CrossCopy, spec: Spec) bool {
        const phase = fsjournal.phaseRank(spec.phase);
        const hidden = spec.no_replace and phase < fsjournal.phaseRank("copied");
        const at = if (hidden and spec.destination_stage.len > 0) spec.destination_stage else spec.dst;
        if (fsjob.durable_state.began) |*began| {
            if (phase > 0 and began.disk.len > 0) {
                const root = self.diskRoot() orelse return self.copyGone("{s} is missing", self.home[1]);
                if (!std.mem.eql(u8, root, began.disk.slice())) return self.copyGone("{s} is on another disk than before", self.home[1]);
            }
            // A step that was only planned may have come to nothing, but bytes that arrived are somewhere.
            if (phase < fsjournal.phaseRank("destination_staged") and spec.done == 0) return true;
        } else if (if (hidden) spec.destination_stage.len == 0 else phase == 0 and spec.done == 0) return true;
        if (self.present(.dst, at) orelse false) {
            if (hidden or phase >= fsjournal.phaseRank("copied")) return true;
            // The place itself may be where a disk belongs.
            var listing = self.dst.listRaw(at) catch return true;
            defer listing.deinit();
            if (listing.entries.len > 0) return true;
        }
        if (phase == fsjournal.phaseRank("destination_staged") and self.present(.dst, spec.dst) orelse false) return true;
        var buf: [4096]u8 = undefined;
        const part = std.fmt.bufPrint(&buf, "{s}" ++ PART_SUFFIX, .{at}) catch at;
        if (phase < fsjournal.phaseRank("copied") and self.present(.dst, part) orelse false) return true;
        return if (hidden) self.copyGone("nothing of the copy is in {s}", parentOf(spec.dst)) else self.copyGone("{s} is missing", spec.dst);
    }

    /// Save the first record, before anything is changed: what the job works on, where the disk of the destination is
    /// mounted, and the hidden folder. Everything that a later attempt has to know, whenever this one breaks off.
    fn writeFirst(self: *CrossCopy, spec: Spec, durable: *CrossDurable, stage_buf: []u8) bool {
        if (self.no_replace) durable.destination_stage = makeDestinationStage(spec.dst, spec.job_id, stage_buf) orelse {
            self.fail("cannot create destination staging path", .{});
            return false;
        };
        var began = fsjob.durable_state.began orelse fsjob.Began{};
        began.setDisk(self.diskRoot() orelse "");
        if (self.retryable_transport) return false;
        fsjob.durable_state.began = began;
        if (persistCrossPhase(spec, "rename_planned", &self.progress, durable.*)) return true;
        self.fail("the record of the job could not be saved", .{});
        return false;
    }

    /// The folder where the disk of the destination is mounted: the last one above it that is on the same disk. Any
    /// daemon can say that, also an old one. Null when nothing is there.
    fn diskRoot(self: *CrossCopy) ?[]const u8 {
        // With "/." after it a link leads to its folder.
        const Look = struct {
            fn place(buf: *[4096]u8, folder: []const u8) ?[]const u8 {
                return std.fmt.bufPrint(buf, "{s}/.", .{if (folder.len == 1) "" else folder}) catch null;
            }

            fn disk(cc: *CrossCopy, folder: []const u8) ?u64 {
                var path: [4096]u8 = undefined;
                var arena = std.heap.ArenaAllocator.init(cc.allocator);
                defer arena.deinit();
                const at = place(&path, folder) orelse return null;
                return (cc.statProbe(.dst, arena.allocator(), at) orelse return null).dev;
            }
        };
        // A folder that is merged into may be where a disk belongs.
        var at = if (self.no_replace) self.home[1] else self.dst_path;
        defer self.unforesee(.dst);
        var above = at;
        while (true) : (above = parentOf(above)) {
            var path: [4096]u8 = undefined;
            if (Look.place(&path, above)) |place| self.foresee(.dst, place);
            if (above.len <= 1) break;
        }
        const disk = Look.disk(self, at) orelse if (self.no_replace) return null else blk: {
            at = self.home[1];
            break :blk Look.disk(self, at) orelse return null;
        };
        if (Look.disk(self, "/") == disk) return "/";
        while (parentOf(at).len > 1 and Look.disk(self, parentOf(at)) == disk) at = parentOf(at);
        return at;
    }

    fn copyGone(self: *CrossCopy, comptime what: []const u8, path: []const u8) bool {
        self.unproven = true;
        self.fail(what ++ "; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and {s} it again", .{
            tailOf(path), if (self.move) "cut" else "copy",
        });
        return false;
    }

    /// Whether the folder that the source was in still is on the disk of the record.
    fn sourceDiskThere(self: *CrossCopy, durable: CrossDurable, src_path: []const u8) bool {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const beside = self.statProbe(.src, arena.allocator(), parentOf(src_path)) orelse return false;
        return beside.dev == durable.source_dev;
    }

    /// Whether the name is taken where nothing may be replaced.
    fn taken(self: *CrossCopy, path: []const u8) bool {
        if (!(self.present(.dst, path) orelse false)) return false;
        self.failKind("exists", "destination exists: {s}", .{tailOf(path)});
        return true;
    }

    /// Whether something is at `path`; null when that cannot be told.
    fn present(self: *CrossCopy, side: Side, path: []const u8) ?bool {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        if (self.statProbe(side, arena.allocator(), path) != null) return true;
        return if (isNoEnt(self.fsOf(side))) false else null;
    }

    /// Whether the entry `at` of the manifest (its length: the root) was at the destination already, as far as is
    /// known. Without `already` an earlier attempt copied, and no job begins where it may not replace.
    fn wasThere(self: *const CrossCopy, at: usize) bool {
        const set = self.already orelse return !self.no_replace or self.again;
        return set.isSet(at);
    }

    /// Make the folder `mark`, whose name nothing had before.
    fn putMark(self: *CrossCopy, mark: []const u8) bool {
        self.dst.lazy = true;
        defer self.dst.lazy = false;
        while (true) {
            self.dst.mkdir(mark) catch |err| {
                if (isTransportError(err) and self.reconnect(.dst)) continue;
                return err == fsdrive.Error.FsOpFailed and std.mem.indexOf(u8, self.dst.lastErr(), "EXIST") != null;
            };
            return true;
        }
    }

    fn dropMark(self: *CrossCopy, mark: []const u8) void {
        self.dst.lazy = true;
        defer self.dst.lazy = false;
        self.removeLook(mark);
        self.unsettled = true;
    }

    fn removeLook(self: *CrossCopy, path: []const u8) void {
        while (true) {
            self.dst.deletePath(path) catch |err| if (isTransportError(err) and !self.retryable_transport and self.reconnect(.dst)) continue;
            return;
        }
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

    fn nothingMoved(self: *CrossCopy, overlap: Overlap, dst_root: []const u8) bool {
        const top = overlap.rel.len == 0;
        self.fail("nothing was moved: {s} {s} {s} itself, reached another way", .{
            if (top) std.fs.path.basename(dst_root) else tailOf(overlap.rel),
            if (overlap.sure) "is" else "may be",
            if (top) "the source" else "a part of the source",
        });
        return false;
    }

    /// Not `sure` when nobody could tell. An empty `rel` is the root.
    const Overlap = struct { rel: []const u8, sure: bool };

    /// Something at the destination that is a part of the source, reached another way. What replaces a file there
    /// replaces it in the source, and deleting the source deletes the copy. Numbers tell, but not those that a mount
    /// makes up. There a folder that is in both gets a new folder, which the other one shows too then: no mount has
    /// seen its name, so none answers from memory. Files are asked once the source is `aside` (`ownEntry`).
    fn sourceWithin(self: *CrossCopy, manifest: *const Manifest, root: fsdrive.Entry, src_root: []const u8, dst_root: []const u8, when: enum { before, aside }) ?Overlap {
        const items = manifest.items.items;
        var own: Folders = .empty;
        defer own.deinit(self.allocator);
        if (!self.ownFolders(&own, manifest, root)) return .{ .rel = "", .sure = false };
        const Mark = struct { rel: []const u8, atime_ms: i64, mtime_ms: i64 };
        var marked: std.ArrayListUnmanaged(Mark) = .empty;
        defer marked.deinit(self.allocator);
        var bufs: [3][4096]u8 = undefined;
        var name_buf: [4096]u8 = undefined;
        const name = std.fs.path.basename(hiddenName(LOOK_PREFIX, "", self.job_id, &name_buf) orelse return .{ .rel = "", .sure = false });
        defer for (marked.items) |mark| {
            const folder = placeOf(&bufs[0], dst_root, mark.rel) orelse continue;
            self.dropMark(placeOf(&bufs[1], folder, name) orelse continue); // no room for its name: never made
            self.dst.utimens(folder, mark.atime_ms, mark.mtime_ms) catch {};
        };
        const told = self.diskOf(.src, src_root).kind != .other;
        var numbers = Numbers{ .cc = self };
        var main: u64 = 0;
        var absent: ?[]const u8 = null;
        for (0..items.len + 1) |n| {
            const at = if (n == 0) items.len else n - 1;
            const rel = if (n == 0) "" else items[at].rel;
            if ((if (n == 0) manifestKind(root.kind) else items[at].kind) != .dir or !self.wasThere(at)) continue;
            if (absent) |gone| if (isWithin(rel, gone)) continue;
            const maybe = Overlap{ .rel = rel, .sure = false };
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const folder = placeOf(&bufs[0], dst_root, rel) orelse return maybe;
            const there = self.statProbe(.dst, arena.allocator(), folder) orelse {
                if (!isNoEnt(self.dst)) return maybe;
                if (n == 0) return null;
                absent = rel;
                continue;
            };
            if (n == 0) main = there.dev;
            if (!std.mem.eql(u8, there.kind, "dir")) continue;
            if (!self.noteDisk(folder, there.dev, main)) return maybe;
            const mine = own.contains(.{ there.dev, there.ino });
            if (mine and self.oneHost()) return .{ .rel = rel, .sure = true };
            if (!mine and told and numbers.told(folder, there.dev)) continue;
            marked.append(self.allocator, .{ .rel = rel, .atime_ms = there.atime_ms, .mtime_ms = there.mtime_ms }) catch return maybe;
            if (self.putMark(placeOf(&bufs[1], folder, name) orelse return maybe)) continue;
            if (self.retryable_transport) return maybe;
            _ = marked.pop();
            // Nothing can be written there either: only files that are there already count.
            if (when == .aside) for (items, 0..) |*item, i| {
                if (item.kind == .file and std.mem.eql(u8, std.fs.path.dirname(item.rel) orelse "", rel) and !self.leave(manifest, i, SAME)) return maybe;
            };
        }
        if (marked.items.len > 0) for (0..items.len + 1) |n| {
            if (n > 0 and items[n - 1].kind != .dir) continue;
            const folder = placeOf(&bufs[2], src_root, if (n == 0) "" else items[n - 1].rel) orelse return .{ .rel = marked.items[0].rel, .sure = false };
            const maybe = Overlap{ .rel = marked.items[0].rel, .sure = false };
            if (!(self.present(.src, placeOf(&bufs[1], folder, name) orelse return maybe) orelse return maybe)) continue;
            return .{ .rel = self.whichShows(folder, dst_root, marked.items) orelse maybe.rel, .sure = true };
        };
        return if (when == .aside) self.askFiles(manifest, src_root, dst_root, told) else null;
    }

    /// Which of these folders at the destination `folder` of the source is.
    fn whichShows(self: *CrossCopy, folder: []const u8, dst_root: []const u8, marked: anytype) ?[]const u8 {
        for (marked) |mark| {
            var bufs: [3][4096]u8 = undefined;
            const there = hiddenName(LOOK_PREFIX, placeOf(&bufs[0], dst_root, mark.rel) orelse continue, self.job_id, &bufs[1]) orelse continue;
            if (!self.putMark(there)) continue;
            defer self.dropMark(there);
            if (self.present(.src, placeOf(&bufs[2], folder, std.fs.path.basename(there)) orelse continue) orelse false) return mark.rel;
        }
        return null;
    }

    /// `leave` each file that was at the destination and may go with the source.
    fn askFiles(self: *CrossCopy, manifest: *const Manifest, src_root: []const u8, dst_root: []const u8, told: bool) ?Overlap {
        var numbers = Numbers{ .cc = self };
        for (manifest.items.items, 0..) |*item, at| {
            if (item.kind != .file or !self.wasThere(at) or self.isLeft(at)) continue;
            const maybe = Overlap{ .rel = item.rel, .sure = false };
            var buf: [4096]u8 = undefined;
            var src_buf: [4096]u8 = undefined;
            const there = placeOf(&buf, dst_root, item.rel) orelse return maybe;
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            if (self.statProbe(.dst, arena.allocator(), there)) |e| {
                if ((e.dev != item.dev or e.ino != item.ino) and told and numbers.told(there, e.dev)) continue;
                self.progress.setFile(there);
                if (self.canceled()) return maybe;
                if (self.ownEntry(there, if (item.rel.len == 0) null else placeOf(&src_buf, src_root, std.fs.path.dirname(item.rel) orelse "")) orelse return maybe) continue;
            } else if (self.retryable_transport) return maybe else if (isNoEnt(self.dst) and item.rel.len > 0) {
                if (!self.leave(manifest, at, CHANGED)) return maybe;
                continue;
            }
            if (item.rel.len == 0) return maybe;
            if (!self.leave(manifest, at, SAME)) return maybe;
        }
        return null;
    }

    /// Whether the file found at `path` stays when the source goes. It does if it can have another name for a moment,
    /// which `folder` of the source does not show: one that is mounted there cannot, and a disk made of several shows
    /// the source's own. A second name of the source's file stays as well. Null when the job cannot go on.
    fn ownEntry(self: *CrossCopy, path: []const u8, folder: ?[]const u8) ?bool {
        // Opened for writing, a layer over the source gets a copy of its own, of the text too. A link that the server
        // follows leads nowhere now that the source is aside; it could not even get its name back.
        _ = self.dst.write(path, 0, "", .{}) catch |err|
            if (!isTransportError(err) and (isNoEnt(self.dst) or self.diskOf(.dst, path).overlay)) return false;
        var buf: [2][4096]u8 = undefined;
        const hidden = asideName(path, &buf[0]) orelse return false;
        self.dst.lazy = true;
        defer self.dst.lazy = false;
        self.unsettled = true;
        // Not `renameNoReplace`, which may make a second name first that it cannot remove.
        while (true) {
            self.dst.rename(path, hidden) catch |err| {
                if (!isTransportError(err)) return false;
                if (!self.reconnect(.dst)) return null;
                if (!(self.present(.dst, hidden) orelse return null)) continue;
            };
            break;
        }
        self.noteRename(path);
        const shown = if (folder) |at| self.present(.src, placeOf(&buf[1], at, std.fs.path.basename(hidden)) orelse "") orelse true else false;
        delayForTest("SKETERM_FSJOB_ASIDE_DELAY_MS");
        if (!self.putBack(hidden, path)) return null;
        self.hashRefreshAfterRename(.dst, path);
        return !shown;
    }

    /// Give a file its name back. When somebody saved another one under it meanwhile, both stay.
    fn putBack(self: *CrossCopy, hidden: []const u8, path: []const u8) bool {
        while (true) {
            self.dst.renameNoReplace(hidden, path) catch |err| {
                if (isTransportError(err)) {
                    if (!self.reconnect(.dst)) return false;
                    continue;
                }
                const gone = isNoEnt(self.dst);
                if (self.present(.dst, path)) |there| {
                    // Another job, or this one before its connection was lost, was faster.
                    if (gone) return there or self.copyGone("{s} is missing", path);
                    if (there) return self.keepBoth(hidden, path);
                    // sshfs gives the new name first and then takes the old one. Not every server allows that.
                    if (self.dst.rename(hidden, path)) |_| return true else |_| {}
                }
                self.fail("{s}" ++ transfer.Owed.without_name ++ "{s} now: {s}", .{ tailOf(path), std.fs.path.basename(hidden), self.dst.lastErr() });
                return false;
            };
            return true;
        }
    }

    fn keepBoth(self: *CrossCopy, hidden: []const u8, path: []const u8) bool {
        const one = self.hash(.dst, hidden, false) orelse return false;
        const other = self.hash(.dst, path, false) orelse return false;
        if (std.mem.eql(u8, &one, &other)) return self.deleteOwnedDestinationPath(hidden);
        var buf: [4096]u8 = undefined;
        // Not a name that `tidy` takes for a hidden one, as that of a dotfile would be.
        const shown = std.fmt.bufPrint(&buf, "{s}.old-{s}", .{ path, hidden[hidden.len - 8 ..] }) catch return false;
        self.dst.renameNoReplace(hidden, shown) catch |err| {
            self.failOp(.dst, "rename", hidden, err);
            return false;
        };
        self.progress.tell("{f} was saved by somebody meanwhile; the older one is now {f}", .{ Name{ .path = path }, Name{ .path = shown } });
        return true;
    }

    /// Give back the names that a killed attempt took for `ownEntry`, and remove what it looked with.
    fn tidy(self: *CrossCopy, manifest: *const Manifest, dst_root: []const u8, tree: bool) bool {
        var own: [64]u8 = undefined;
        const prefix = std.fmt.bufPrint(&own, LOOK_PREFIX ++ "{d}-", .{self.job_id}) catch return true;
        for (0..if (tree) manifest.items.items.len + 2 else 1) |n| {
            if (n > 1 and manifest.items.items[n - 2].kind != .dir) continue;
            var bufs: [2][4096]u8 = undefined;
            const folder = if (n == 0) parentOf(dst_root) else placeOf(&bufs[0], dst_root, if (n == 1) "" else manifest.items.items[n - 2].rel) orelse continue;
            if (!(self.present(.dst, folder) orelse return !self.retryable_transport)) continue;
            var listing = self.listSide(.dst, folder) orelse {
                if (self.retryable_transport) return false;
                self.fail_len = 0;
                continue;
            };
            defer listing.deinit();
            for (listing.entries) |e| {
                const path = placeOf(&bufs[1], folder, e.name) orelse continue;
                if (std.mem.startsWith(u8, e.name, prefix)) {
                    self.dropMark(path);
                } else if (nameAside(e.name)) |name| {
                    var real: [4096]u8 = undefined;
                    if (!self.putBack(path, placeOf(&real, folder, name) orelse continue)) return false;
                }
            }
        }
        return true;
    }

    const SAME = "it may be the same file as the one there";
    const CHANGED = "it or its copy was changed meanwhile";

    /// Do not move the entry `at` of the manifest (its length: the root).
    fn leave(self: *CrossCopy, manifest: *const Manifest, at: usize, why: []const u8) bool {
        const items = manifest.items.items;
        if (self.left.bit_length == 0) self.left = std.DynamicBitSetUnmanaged.initEmpty(self.allocator, items.len + 1) catch {
            self.fail("cannot list what is not moved", .{});
            return false;
        };
        if (self.left.isSet(at)) return true;
        self.left.set(at);
        self.left.set(items.len);
        const rel = if (at == items.len) "" else items[at].rel;
        self.progress.stay(if (rel.len == 0) self.name else rel, why);
        var up = rel;
        while (std.fs.path.dirname(up)) |folder| : (up = folder) self.left.set(manifest.indexOf(folder) orelse continue);
        return true;
    }

    fn isLeft(self: *const CrossCopy, at: usize) bool {
        return at < self.left.bit_length and self.left.isSet(at);
    }

    /// Make what was renamed at the destination outlast a power cut there, before the source goes. A network mount
    /// syncs no folder, but its server syncs a new file, and with it all that was done on that disk before.
    fn seal(self: *CrossCopy, folder: []const u8) bool {
        if (self.unsettled and self.settle_at.len == 0) self.settleLater(folder);
        if (self.settle_at.len > 0) {
            if (self.unsettled and !self.settle()) return false;
        } else if (self.unsettled or self.diskOf(.dst, folder).kind == .other) {
            const written = self.last_len > 0;
            if (!self.syncNew(if (written) self.last_buf[0..self.last_len] else folder) and (written or self.retryable_transport)) {
                const room = if (self.retryable_transport) null else self.dst.statFs(folder) catch null;
                if (room != null and room.?.bavail == 0) {
                    self.fail_len = 0;
                    self.fail("{s}: no space left at the destination", .{tailOf(folder)});
                }
                return false;
            }
        }
        for (self.far.items) |far| {
            if (self.diskOf(.dst, far.path).kind == .other and !self.syncNew(far.path) and self.retryable_transport) return false;
        }
        if (self.dst.unsynced) self.refuse();
        if (refused()) return false;
        self.fail_len = 0; // of a folder that may not be written to
        return true;
    }

    /// Whether the folders of the copy list all of it, after the last sync. exFAT tells only the first who syncs that
    /// the disk refused a name, and goes on opening what has it: that it is gone shows in a listing and nowhere else.
    /// Not asked of a network mount, where the folder that one file goes to may take seconds to list.
    fn listed(self: *CrossCopy, manifest: *const Manifest, dst_root: []const u8, tree: bool) bool {
        if (self.diskOf(.dst, parentOf(dst_root)).kind != .bare or (!tree and self.isLeft(manifest.items.items.len))) return true;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        if (!self.lists(a, parentOf(dst_root), &.{std.fs.path.basename(dst_root)})) return false;
        if (!tree) return true;
        var folders: std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)) = .empty;
        for (manifest.items.items, 0..) |*item, at| {
            // A folder is left with any file in it, and can be lost all the same.
            if (self.isLeft(at) and item.kind != .dir) continue;
            const folder = folders.getOrPutValue(a, std.fs.path.dirname(item.rel) orelse "", .empty) catch return false;
            folder.value_ptr.append(a, std.fs.path.basename(item.rel)) catch return false;
        }
        var buf: [4096]u8 = undefined;
        for (folders.keys(), folders.values()) |folder, names| {
            if (!self.lists(a, placeOf(&buf, dst_root, folder) orelse return false, names.items)) return false;
        }
        return true;
    }

    /// Whether `folder` lists what of `names` can be opened there. What cannot was renamed or deleted by somebody, and
    /// its source stays when it comes to that.
    fn lists(self: *CrossCopy, a: std.mem.Allocator, folder: []const u8, names: []const []const u8) bool {
        // Twice, as a listing may miss a name that goes to another file just then.
        for (0..2) |_| {
            const found = while (true) break self.namesIn(a, folder, names) catch |err| {
                // Gone like a name: what was in it is asked for one by one.
                if (err == fsdrive.Error.FsOpFailed and (isNoEnt(self.dst) or std.mem.eql(u8, self.dst.lastErr(), "NOTDIR"))) return true;
                if (!self.recoverOrFail(.dst, "list", folder, err)) return false;
                continue;
            } orelse return true; // nobody can tell which are missing
            var there: std.StringHashMapUnmanaged(void) = .empty;
            var alike: std.StringHashMapUnmanaged(std.ArrayList([]const u8)) = .empty;
            var loose: [1024]u8 = undefined;
            for (found) |name| {
                there.put(a, name, {}) catch return false;
                const same = alike.getOrPutValue(a, a.dupe(u8, fsserve.looseName(&loose, name)) catch return false, .empty) catch return false;
                same.value_ptr.append(a, name) catch return false;
            }
            var bufs: [2][4096]u8 = undefined;
            for (names) |name| {
                const path = treePath(&bufs[0], folder, name) orelse return false;
                const part = std.fmt.bufPrint(&bufs[1], "{s}" ++ PART_SUFFIX, .{path}) catch return false;
                if (there.contains(std.fs.path.basename(part))) {
                    // The disk refused the rename to `name`, which may have its old text again. Memory still has the
                    // new one under it, so both names lead to one file for whoever asks now, and once at the most.
                    const whole = self.statProbe(.dst, a, path) orelse continue;
                    const half = self.statProbe(.dst, a, part) orelse break;
                    if (half.dev == whole.dev and half.ino == whole.ino) {
                        self.refuse();
                        return false;
                    }
                }
                if (there.contains(name)) continue;
                const whole = self.statProbe(.dst, a, path) orelse continue;
                const others = alike.get(fsserve.looseName(&loose, name)) orelse break;
                for (others.items) |other| {
                    const e = self.statProbe(.dst, a, treePath(&bufs[0], folder, other) orelse return false) orelse continue;
                    if (e.dev == whole.dev and e.ino == whole.ino) break;
                } else break;
            } else return !self.retryable_transport;
        }
        if (!self.retryable_transport) self.refuse();
        return false;
    }

    /// What `folder` lists of `names`, of their parts, and of all that a disk without rights may take for one of them.
    /// Nothing is asked about any file: in a big folder that is not in memory exFAT and FAT search it anew for each.
    /// Null when the folder has more than a listing can hold.
    fn namesIn(self: *CrossCopy, a: std.mem.Allocator, folder: []const u8, names: []const []const u8) fsdrive.Error!?[]const []const u8 {
        const asked = try a.alloc([]const u8, names.len * 2);
        for (names, 0..) |name, at| {
            asked[at * 2] = name;
            asked[at * 2 + 1] = try std.fmt.allocPrint(a, "{s}" ++ PART_SUFFIX, .{name});
        }
        if (self.dst_host.len == 0) {
            var set: fsserve.NameSet = .empty;
            var loose: [1024]u8 = undefined;
            for (asked) |name| try set.put(a, try a.dupe(u8, fsserve.looseName(&loose, name)), {});
            var why: []const u8 = "";
            const found = fsserve.readNames(a, folder, std.math.maxInt(usize), .{ .only = &set }, &why) catch {
                self.dst.setErr(why);
                return fsdrive.Error.FsOpFailed;
            };
            return if (found.truncated) fsdrive.Error.OutOfMemory else found.names;
        }
        var found = try self.dst.listNames(folder, asked);
        defer found.deinit();
        if (found.truncated or found.skipped_names > 0) return null;
        const there = try a.alloc([]const u8, found.entries.len);
        for (found.entries, there) |e, *name| name.* = try a.dupe(u8, e.name);
        return there;
    }

    fn syncNew(self: *CrossCopy, folder: []const u8) bool {
        var buf: [4096]u8 = undefined;
        const path = hiddenName(LOOK_PREFIX, folder, self.job_id, &buf) orelse return false;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const was = self.statProbe(.dst, arena.allocator(), folder);
        self.dst.lazy = true;
        defer self.dst.lazy = false;
        defer if (was) |e| self.dst.utimens(folder, e.atime_ms, e.mtime_ms) catch {};
        defer self.removeLook(path);
        return self.writeChunk(path, 0, "", .{ .create = true }) and self.syncDst("sync", path, 0);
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
            // A part beside the whole file is of no use to that, and nobody would take it away later.
            const whole = if (std.mem.endsWith(u8, item.rel, PART_SUFFIX)) item.rel[0 .. item.rel.len - PART_SUFFIX.len] else "";
            const idle = whole.len > 0 and have.indexOf(whole) != null and manifest.indexOf(item.rel) == null;
            if (manifest.wants(item) and !idle) continue;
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

    /// Remove what a canceled merge has not finished. From its last step on (`tidy`) there is no such file.
    fn removeCanceledPartials(self: *CrossCopy, src_root: []const u8, dst_root: []const u8, copied: bool) bool {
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
        manifest.sort();
        if (!self.tidy(&manifest, dst_root, std.mem.eql(u8, root.kind, "dir"))) return false;
        if (!copied) for (manifest.items.items) |*item| {
            var dst_buf: [4096]u8 = undefined;
            const destination = placeOf(&dst_buf, dst_root, item.rel) orelse {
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
        };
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
        self.noteRename(dst_root);
        self.hashRefreshAfterRename(.dst, dst_root);
        return .installed;
    }

    fn installStagedRoot(self: *CrossCopy, spec: Spec, manifest: *const Manifest, src_root: []const u8, stage: []const u8, dst_root: []const u8, root: fsdrive.Entry) bool {
        while (true) {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            defer self.unforesee(.dst);
            // The last is for `verifyDestination`.
            for ([_][]const u8{ stage, dst_root, stage }) |path| self.foresee(.dst, path);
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
                self.verifyDestination(manifest, src_root, dst_root, root)) return true;
            self.fail("staged destination vanished before install: {s}", .{tailOf(stage)});
            return false;
        }
    }

    /// Where the whole source is as it is now, as the record says. `.final` may also be somebody else's copy of it.
    /// Null when that cannot be told.
    fn stageHolds(self: *CrossCopy, manifest: *const Manifest, src_root: []const u8, dst_root: []const u8, durable: CrossDurable, root: fsdrive.Entry) ?enum { hidden, final, nowhere } {
        if (durable.fingerprint.len == 0) return .nowhere;
        const at = for ([_][]const u8{ durable.destination_stage, dst_root }) |path| {
            if (self.present(.dst, path) orelse {
                self.fail("cannot inspect {s} on {s}", .{ tailOf(path), self.hostLabel(.dst) });
                return null;
            }) break path;
        } else return .nowhere;
        const holds = (!std.mem.eql(u8, root.kind, "dir") or self.destinationShapeMatches(manifest, at)) and
            self.verifyDestination(manifest, src_root, at, root);
        if (self.retryable_transport) return null;
        self.fail_len = 0;
        return if (!holds) .nowhere else if (at.ptr == dst_root.ptr) .final else .hidden;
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
        if (refused()) return false;
        var again = false;
        while (true) : (again = true) {
            self.src.deletePath(path) catch |err| {
                if (err == fsdrive.Error.FsOpFailed and isNoEnt(self.src)) {
                    if (!again) self.tellVanished();
                    return true;
                }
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

    /// Something of the hidden source was gone before it was deleted here. Its copy is there, but it may still be on a
    /// disk that went away.
    fn tellVanished(self: *CrossCopy) void {
        if (self.vanished or self.hidden.len == 0) return;
        self.vanished = true;
        self.progress.tell("the source was gone before it was deleted; if its disk went away, look for {s} on it", .{std.fs.path.basename(self.hidden)});
    }

    /// Delete a file or link of the source whose copy is there now, and leave any other.
    fn deleteCopied(self: *CrossCopy, manifest: *const Manifest, at: usize, src_path: []const u8, dst_path: []const u8) bool {
        const item = &manifest.items.items[at];
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const before = self.statProbe(.src, arena.allocator(), src_path) orelse {
            if (isNoEnt(self.src)) {
                self.tellVanished();
                return true;
            }
            self.fail("cannot prove source before deletion: {s}", .{tailOf(src_path)});
            return false;
        };
        const proven = item.matchesTwin(before) and self.verifyEntry(item, src_path, dst_path, false);
        if (self.retryable_transport) return false;
        const now = if (proven) self.statProbe(.src, arena.allocator(), src_path) else null;
        if (now) |e| if (item.matchesTwin(e) and e.ctime_ns == before.ctime_ns)
            return self.deleteSourcePath(src_path, item.kind, item.dev, item.ino);
        self.fail_len = 0;
        return self.leave(manifest, at, CHANGED);
    }

    /// Delete a folder of the source, unless something is in it that was not when it was copied.
    fn deleteFolder(self: *CrossCopy, manifest: *const Manifest, at: usize, path: []const u8, dev: u64, ino: u64) bool {
        if (self.isLeft(at)) return true;
        const before = self.fail_len;
        if (self.deleteSourcePath(path, .dir, dev, ino)) return true;
        if (self.retryable_transport) return false;
        var listing = self.src.listRaw(path) catch return false;
        defer listing.deinit();
        if (listing.entries.len == 0) return false;
        self.fail_len = before;
        return self.leave(manifest, at, CHANGED);
    }

    fn deleteManifest(self: *CrossCopy, manifest: *const Manifest, src_root: []const u8, dst_root: []const u8, root: fsdrive.Entry) bool {
        var i = manifest.items.items.len;
        while (i > 0) {
            i -= 1;
            const item = &manifest.items.items[i];
            var sbuf: [4096]u8 = undefined;
            var dbuf: [4096]u8 = undefined;
            const sp = placeOf(&sbuf, src_root, item.rel) orelse return false;
            const dp = placeOf(&dbuf, dst_root, item.rel) orelse return false;
            if (self.isLeft(i)) continue;
            if (!(if (item.kind == .dir) self.deleteFolder(manifest, i, sp, item.dev, item.ino) else self.deleteCopied(manifest, i, sp, dp))) return false;
        }
        return !std.mem.eql(u8, root.kind, "dir") or self.deleteFolder(manifest, manifest.items.items.len, src_root, root.dev, root.ino);
    }
};

/// The entry `rel` of a tree; the root is "".
fn placeOf(buf: []u8, root: []const u8, rel: []const u8) ?[]const u8 {
    return if (rel.len == 0) root else CrossCopy.treePath(buf, root, rel);
}

/// Whether `path` is `folder` or lies in it. Both may be names relative to one folder, so only "/" ends in a slash.
fn isWithin(path: []const u8, folder: []const u8) bool {
    return std.mem.startsWith(u8, path, folder) and (path.len == folder.len or std.mem.endsWith(u8, folder, "/") or path[folder.len] == '/');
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
        if (connectHostFs(allocator, host)) |fs| return fs else |err| if (err == error.LoginRefused) return null;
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

/// What a move makes for a moment at the destination, to see where it appears or to have it synced.
const LOOK_PREFIX = ".sketerm-look-";
const ASIDE = ".skwas-";

/// The name that the file at `path` has while `ownEntry` looks: hidden, and it says what the real one is.
fn asideName(path: []const u8, out: []u8) ?[]const u8 {
    var random: [4]u8 = undefined;
    if (c.getentropy(&random, random.len) != 0) return null;
    const folder = parentOf(path);
    return std.fmt.bufPrint(out, "{s}/.{s}" ++ ASIDE ++ "{s}", .{
        if (folder.len == 1) "" else folder, std.fs.path.basename(path), &std.fmt.bytesToHex(random, .lower),
    }) catch null;
}

/// The real name in one of `asideName`.
fn nameAside(name: []const u8) ?[]const u8 {
    const end = std.mem.lastIndexOf(u8, name, ASIDE) orelse return null;
    return if (end > 1 and name[0] == '.' and name.len == end + ASIDE.len + 8) name[1..end] else null;
}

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
        if (connectHostFs(allocator, host)) |fs| return fs else |err| if (err == error.LoginRefused) return null;
        const wait_ms = backoff.fail(nowMs());
        if (backoff.exhausted()) break;
        sleepMs(@intCast(wait_ms));
    }
    return null;
}

fn emitCanceledAfterStageCleanup(allocator: std.mem.Allocator, spec: Spec, source: *fsdrive.Fs, message: []const u8) u8 {
    const copied = fsjournal.phaseRank(spec.phase) >= fsjournal.phaseRank("copied");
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
    const cleaned = if (spec.destination_stage.len > 0 and !copied)
        cleanup.removeDestinationStage(spec.destination_stage)
    else
        cleanup.removeCanceledPartials(spec.src, spec.dst, copied);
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
        fsjob.emitMoveDone(allocator, spec);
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
        .home = .{ parentOf(spec.src), parentOf(spec.dst) },
    };
    defer cc.deinitCaches();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const durable = durableFromSpec(spec);
    if (phase < fsjournal.phaseRank("copied") or spec.source_quarantine.len == 0) {
        if (cc.statProbe(.src, arena.allocator(), spec.src) != null)
            return emitCanceledAfterStageCleanup(allocator, spec, &src, if (cc.here() and !spec.no_replace and spec.dst_host.len == 0) PARTLY_MOVED else "transfer canceled; source left in place");
        if (phase == fsjournal.phaseRank("rename_planned") and
            std.mem.eql(u8, spec.src_host, spec.dst_host))
        {
            // The atomic rename and its phase write are separate syscalls.
            // If cancellation won the lock after the rename but before the
            // journal write, destination identity proves completion.
            cc.fail_len = 0;
            _ = arena.reset(.retain_capacity);
            if (CrossCopy.mayHaveRenamed(spec.phase)) if (cc.statProbe(.src, arena.allocator(), spec.dst)) |destination| {
                if (cc.movedHere(durable, spec.src, null, spec.dst, destination)) {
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
            };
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
        if (cc.restoreQuarantine(spec.src, spec.source_quarantine))
            return emitCanceledAfterStageCleanup(allocator, spec, &src, "move canceled; source restored and completed destination retained");
        if (cc.retryable_transport)
            return cancelCleanupRetry("cancel requested; reconnecting later to restore the source");
        // rename-no-replace may have committed before an error reply.
        cc.fail_len = 0;
        _ = arena.reset(.retain_capacity);
        if (cc.present(.src, spec.src) orelse false and !(cc.present(.src, spec.source_quarantine) orelse true))
            return emitCanceledAfterStageCleanup(allocator, spec, &src, "move canceled; source restored and completed destination retained");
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
    if (cc.statProbe(.src, arena.allocator(), spec.src) != null)
        return emitCanceledAfterStageCleanup(allocator, spec, &src, "move canceled; source left in place and completed destination retained");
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
    // Only another key or the user helps, and the daemon's next helper for a
    // cut would be one more refused login. A direct copy is tried by way of
    // this computer first, which has keys of its own.
    const to = if (side == .src) spec.src_host else spec.dst_host;
    if (spec.dial_tries == 0 and logins.turnedDown(to)) {
        var why: [320]u8 = undefined;
        var said: [fsjob.MESSAGE_MAX]u8 = undefined;
        const sentence = logins.sentence(&why, to, host);
        if (!spec.delete_src or spec.source_quarantine.len == 0) return emitErrorKind("permanent", sentence);
        return emitErrorKind("permanent", std.fmt.bufPrint(&said, "{s}; the source may be called {s} until it is tried again", .{
            sentence, std.fs.path.basename(spec.source_quarantine),
        }) catch sentence);
    }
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
        fsjob.emitMoveDone(allocator, spec);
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
        .home = .{ parentOf(spec.src), parentOf(spec.dst) },
        .name = std.fs.path.basename(spec.src),
        .src_path = spec.src,
        .dst_path = spec.dst,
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
    var destination_stage_buf: [4096]u8 = undefined;
    if ((spec.delete_src or spec.no_replace) and journal_phase == 0) {
        var move_arena = std.heap.ArenaAllocator.init(allocator);
        defer move_arena.deinit();
        const move_root = cc.statRequired(.src, move_arena.allocator(), spec.src) orelse return cc.emitFailure();
        const kind_len = @min(move_root.kind.len, move_kind_buf.len);
        @memcpy(move_kind_buf[0..kind_len], move_root.kind[0..kind_len]);
        move_durable.source_kind = move_kind_buf[0..kind_len];
        move_durable.source_dev = move_root.dev;
        move_durable.source_ino = move_root.ino;
        fsjob.durable_state.began = .{ .size = move_root.size, .mtime_ns = move_root.mtime_ns };
        // Said early, since the next copy may begin once this one is known to be small (`xferqueue`).
        if (!spec.delete_src and std.mem.eql(u8, move_root.kind, "file")) emit(.{ .ev = "progress", .total = move_root.size, .files_total = 1 });
        if (!cc.writeFirst(spec, &move_durable, &destination_stage_buf)) return cc.emitFailure();
    } else if (spec.delete_src and std.mem.eql(u8, spec.phase, "rename_planned") and
        (move_durable.source_kind.len == 0 or move_durable.source_ino == 0))
    {
        return emitError("move recovery record has no source identity");
    }
    if (spec.delete_src and journal_phase != 0 and journal_phase <= fsjournal.phaseRank("destination_staged") and !cc.adoptSaved(spec, &move_durable))
        return emitError("move could not persist its source identity");
    if (journal_phase < fsjournal.phaseRank("copied") and !cc.stillThere(spec)) return cc.emitFailure();
    const refused = CrossCopy.refused;
    if (spec.delete_src and !refused() and std.mem.eql(u8, spec.src_host, spec.dst_host) and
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
        // The versions that wrote this before they tried a rename have no `began`.
        if (emptied and fsjob.durable_state.began != null) {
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
        const rename_result = cc.tryRenameMove(spec.src, spec.dst, move_durable, CrossCopy.mayHaveRenamed(spec.phase));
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
            cc.hidden = durable.quarantine;
            captured = true;
            _ = arena.reset(.retain_capacity);
        } else if (refused()) {
            // What was left has its own name again.
        } else if (resume_phase >= fsjournal.phaseRank("quarantined") and CrossCopy.isNoEnt(cc.src)) {
            // Cleanup completed before its final phase write. What
            // is at the original path is what was left, or something new.
            if (!cc.sourceDiskThere(durable, spec.src)) {
                cc.unproven = true;
                cc.fail("what is left of {s} is not there; is its disk mounted? If it is, all of it was moved: dismiss this", .{cc.name});
                return cc.emitFailure();
            }
            if (cc.present(.src, spec.src) orelse false) cc.progress.tell("what is in {f} now was not moved", .{Name{ .path = cc.name }});
            // Behind a mount the folder beside it says nothing about a disk of the server.
            cc.hidden = durable.quarantine;
            if (cc.diskOf(.src, parentOf(spec.src)).kind == .other) cc.tellVanished();
            if (!persistCrossPhase(spec, "source_deleted", &cc.progress, durable))
                return emitError("move completed but its durable phase could not be saved");
            emitCopyDone(&cc.progress);
            return 0;
        } else if (resume_phase >= fsjournal.phaseRank("quarantined")) {
            cc.fail("cannot confirm quarantined source cleanup: {s}", .{tailOf(durable.quarantine)});
            return cc.emitFailure();
        }
    }
    const copied = spec.delete_src and resume_phase >= fsjournal.phaseRank("copied");
    // A single file may have its other name there (`ownEntry`).
    if (copied and !cc.tidy(&.{ .allocator = allocator }, spec.dst, false)) return cc.emitFailure();
    if (copied and !refused() and !cc.stillThere(spec)) {
        if (cc.retryable_transport or !captured or resume_phase == fsjournal.phaseRank("copied")) return cc.emitFailure();
        if (!cc.restoreQuarantine(spec.src, durable.quarantine)) return cc.emitFailure();
        // A part of it may be deleted, and nobody can say of what is left whether that has a copy.
        cc.progress.tell("the rest of {f} was not moved: its copy is gone; is its disk mounted?", .{Name{ .path = cc.name }});
        if (!persistCrossPhase(spec, "source_deleted", &cc.progress, durable))
            return emitError("move stopped but its durable phase could not be saved");
        emitCopyDone(&cc.progress);
        return 0;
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
    if (spec.no_replace and resume_phase == 0) {
        // What an earlier attempt installed is recognized below (`stageHolds`). Anything else at that name is somebody
        // else's, also when it is the same: an identical file is no proof that this job put it there.
        if (cc.taken(spec.dst)) return cc.emitFailure();
        // Versions before this one named the hidden folder only when it was made.
        if (durable.destination_stage.len == 0 and !cc.writeFirst(spec, &durable, &destination_stage_buf)) return cc.emitFailure();
    }
    if (spec.delete_src and cc.oneHost() and resume_phase == 0) if (fsjob.durable_state.began) |*began| if (!began.copying) {
        began.copying = true;
        if (!persistCrossPhase(spec, "rename_planned", &cc.progress, durable)) return emitError("move could not persist that it copies");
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
    delayForTest("SKETERM_FSJOB_COUNTED_DELAY_MS");
    const tree = std.mem.eql(u8, root.kind, "dir");
    // A file may have been saved anew meanwhile, and is compared.
    if (spec.delete_src and tree and !captured and !refused() and resume_phase == fsjournal.phaseRank("copied") and !cc.isTheSource(durable, active_src, root)) {
        cc.unproven = true;
        _ = cc.sourceGone(active_src, false);
        return cc.emitFailure();
    }
    if (spec.delete_src and (tree or !copied) and journal_phase >= fsjournal.phaseRank(if (spec.no_replace) "destination_staged" else "rename_planned") and
        !cc.tidy(&manifest, spec.dst, tree)) return cc.emitFailure();
    const deleted = if (resume_phase >= fsjournal.phaseRank("quarantined")) spec.files_total -| manifest.files else 0;
    if (copied and refused()) return cc.endKept(deleted);
    // Everything had its final name: it is only looked at.
    var again = spec.delete_src and resume_phase == fsjournal.phaseRank("copied");
    if (spec.no_replace and resume_phase == fsjournal.phaseRank("destination_staged")) switch (cc.stageHolds(&manifest, active_src, spec.dst, durable, root) orelse return cc.emitFailure()) {
        .hidden => {},
        .final => again = true,
        .nowhere => {
            if (cancelRequested(spec)) return finishMoveCancellation(allocator, spec);
            if (cc.taken(spec.dst)) return cc.emitFailure();
            // Copied again, over what is still good in the hidden folder. The record keeps its phase, and says without
            // a fingerprint that the folder is not whole.
            resume_phase = 0;
            cc.progress = .{};
            durable.fingerprint = "";
            if (!persistCrossPhase(spec, "destination_staged", &cc.progress, durable))
                return emitError("transfer could not persist that it begins again");
        },
    };
    if (spec.delete_src and resume_phase == 0 and !cc.isTheSource(durable, active_src, root)) {
        cc.fail("move source was replaced before copy fallback; retained it: {s}", .{tailOf(active_src)});
        return cc.emitFailure();
    }
    if (spec.delete_src and resume_phase == 0 and !cc.mayMove(&manifest, root, active_src)) return cc.emitFailure();
    if (spec.delete_src and resume_phase == 0 and !spec.no_replace and cc.here() and tree and !refused()) {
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

    var stage_fingerprint_buf: [Sha256.digest_length * 2]u8 = undefined;
    // EVERY no_replace transfer stages: the exclusive final-name claim
    // otherwise makes the job's own partial root read as a collision on
    // retry, so an interrupted no-replace copy could never resume.
    const staged_root = spec.no_replace and !again and
        resume_phase < fsjournal.phaseRank("copied");
    cc.staged = staged_root;
    cc.fresh_stage = staged_root and spec.destination_stage.len == 0;
    var copy_dst = spec.dst;
    if (staged_root) {
        copy_dst = durable.destination_stage;
        if (resume_phase == 0 and spec.destination_stage.len != 0 and tree) {
            const same_source = cc.isTheSource(durable, spec.src, root);
            // Another folder, and on another disk: the one below a disk that is not mounted.
            if (!same_source and durable.source_ino != 0 and root.dev != durable.source_dev) _ = cc.sourceGone(spec.src, false);
            if (cc.fail_len > 0 or !cc.pruneStage(&manifest, spec.src, copy_dst, same_source)) return cc.emitFailure();
        }
    }
    // A few files are synced one by one: a sync of the disk also waits for others.
    const many = tree and manifest.files >= settling.FROM_FILES;
    if (again) {
        cc.progress = .{};
        cc.again = true;
        if (!cc.copyAll(true, &manifest, root, active_src, spec.dst, many)) {
            cc.unproven = true;
            return cc.emitFailure();
        }
    } else if (resume_phase == 0 and !cc.copyAll(spec.@"resume", &manifest, root, active_src, copy_dst, many)) {
        return cc.emitFailure();
    }
    if (staged_root and many and cc.settle_at.len == 0) cc.settleLater(cc.home[1]);
    if (staged_root) {
        stage_fingerprint_buf = CrossCopy.fingerprint(&manifest);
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
    if (refused()) {
        // The next attempt finds that nothing is left to do.
        _ = persistCrossPhase(spec, "copied", &cc.progress, durable);
        return cc.endKept(deleted);
    }

    // From here on nothing is deleted but what is compared once more just before that, and the rest gets its name back.
    const late = resume_phase >= fsjournal.phaseRank("quarantined");
    var fingerprint_buf: [Sha256.digest_length * 2]u8 = undefined;
    if (!late) {
        fingerprint_buf = CrossCopy.fingerprint(&manifest);
        durable.fingerprint = &fingerprint_buf;
        durable.source_kind = root.kind;
        durable.source_dev = root.dev;
        durable.source_ino = root.ino;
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
        active_src = durable.quarantine;
        cc.hidden = durable.quarantine;
    }
    // Test hook: hold the captured quarantine observable (journal still
    // "copied") so a rig can land a durable cancel deterministically
    // instead of racing the verify-then-commit gap.
    delayForTest("SKETERM_FSJOB_QUARANTINE_DELAY_MS");
    if (cc.canceled())
        return finishMoveCancellation(allocator, cancellationSpec(spec, "copied", durable, &cc.progress));
    if (!late and !(cc.present(.dst, spec.dst) orelse false)) {
        cc.unproven = true;
        // Two host names or paths can lead to one folder, and then taking the
        // source away took the copy too. Nothing is deleted yet: give it back.
        if (!cc.retryable_transport) {
            cc.fail_len = 0;
            cc.fail("nothing was moved: {s} does not keep the copy; is it the source under another name?", .{tailOf(spec.dst)});
        }
        return cc.emitFailure();
    }
    if (cc.sourceWithin(&manifest, root, active_src, spec.dst, .aside)) |overlap| {
        cc.unproven = true;
        if (cc.retryable_transport) return cc.emitFailure();
        if (!late) {
            _ = cc.nothingMoved(overlap, spec.dst);
            return cc.emitFailure();
        }
        // A part of it may be deleted already. What is left gets its name back.
        for (manifest.items.items, 0..) |*item, at| if (item.kind != .dir and !cc.leave(&manifest, at, CrossCopy.SAME)) return cc.emitFailure();
    }
    if (!cc.seal(if (tree and !spec.no_replace) spec.dst else cc.home[1]) or !cc.listed(&manifest, spec.dst, tree)) return if (refused() and !cc.retryable_transport) cc.endKept(deleted) else cc.emitFailure();
    if (!late) {
        if (!persistCrossPhase(spec, "quarantined", &cc.progress, durable)) {
            cc.fail("the record of the job could not be saved", .{});
            return cc.emitFailure();
        }
    }
    if (cc.canceled())
        return finishMoveCancellation(allocator, cancellationSpec(spec, "quarantined", durable, &cc.progress));
    if (resume_phase < fsjournal.phaseRank("deleting")) {
        switch (commitDeleting(spec, &cc.progress, durable)) {
            .committed => {},
            .canceled => return finishMoveCancellation(allocator, cancellationSpec(spec, "quarantined", durable, &cc.progress)),
            .failed => {
                cc.fail("the record of the job could not be saved", .{});
                return cc.emitFailure();
            },
        }
    }
    // Past this durable boundary a tree may be partially removed. A
    // later cancellation must finish cleanup, never restore a partial
    // quarantine under the original source name.
    fsjob.durable_state.delete_started = true;
    delayDeletingForTest();
    src.lazy = many and cc.hold(.src, cc.home[0]) != null;
    if (!cc.deleteManifest(&manifest, active_src, spec.dst, root)) return cc.emitFailure();
    if (cc.isLeft(manifest.items.items.len) and !cc.restoreQuarantine(spec.src, durable.quarantine)) return cc.emitFailure();
    // Else a power cut could bring the source back under its hidden name.
    if (src.lazy) _ = cc.syncHeld(.src);
    if (!persistCrossPhase(spec, "source_deleted", &cc.progress, durable))
        return emitError("source was deleted but the durable move phase could not be saved");
    delayForTest("SKETERM_FSJOB_DONE_DELAY_MS");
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

test "a computer that does not answer any more has not said that something is gone" {
    const t = std.testing;
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    _ = c.close(pair[1]);
    var src = fsdrive.Fs.initConn(t.allocator, .{ .allocator = t.allocator, .fd = pair[0] });
    defer src.deinit();
    src.setErr("NOENT");
    var copy = CrossCopy{ .allocator = t.allocator, .src = &src, .dst = undefined, .src_host = "box", .dst_host = "", .reconnects = RECONNECT_BUDGET };
    try t.expectEqual(null, copy.present(.src, "/f"));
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

test "a copy that is refused the login is not tried again by itself, and says why" {
    const t = std.testing;
    const saved = fsjob.durable_state;
    defer fsjob.durable_state = saved;
    logins.reset();
    defer logins.reset();
    try t.expect(logins.begin("box", .user));
    logins.end("box", .refused, "Permission denied (publickey)");
    // One that goes from computer to computer is tried by way of this one.
    for ([_]u32{ 0, 2 }, [_][2][]const u8{
        .{ "permanent", "box refused the login: Permission denied (publickey)" },
        .{ "unreachable", "cannot reach source host box" },
    }) |tries, want| {
        fsjob.durable_state = .{ .defer_terminal = true };
        try t.expectEqual(@as(u8, 1), emitCrossDialFailure(.{ .src_host = "box", .dial_tries = tries }, .src, "box"));
        try t.expectEqualStrings(want[0], fsjob.durable_state.error_kind.slice());
        try t.expectEqualStrings(want[1], fsjob.durable_state.message.slice());
    }
    // A cut that broke off is not begun again by the daemon either, and says where its source is.
    for ([_][]const u8{ "", "/src/.old" }, [_][]const u8{
        "box refused the login: Permission denied (publickey)",
        "box refused the login: Permission denied (publickey); the source may be called .old until it is tried again",
    }) |hidden, want| {
        fsjob.durable_state = .{ .defer_terminal = true };
        const cut: Spec = .{ .dst_host = "box", .delete_src = true, .phase = "destination_staged", .source_quarantine = hidden };
        _ = emitCrossDialFailure(cut, .dst, "box");
        try t.expect(!fsjob.durable_state.retryable_cleanup);
        try t.expectEqualStrings("permanent", fsjob.durable_state.error_kind.slice());
        try t.expectEqualStrings(want, fsjob.durable_state.message.slice());
        // One that is only out of reach goes on by itself.
        logins.reset();
        fsjob.durable_state = .{ .defer_terminal = true };
        _ = emitCrossDialFailure(cut, .dst, "box");
        try t.expect(fsjob.durable_state.retryable_cleanup);
        try t.expect(logins.begin("box", .user));
        logins.end("box", .refused, "Permission denied (publickey)");
    }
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
