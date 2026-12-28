//! The copy job: single files, symlinks and whole trees, with resume and verify.

const std = @import("std");
const c = @import("../../c.zig").c;
const pathz = @import("../../util/pathz.zig");
const fsserve = @import("../fsserve.zig");
const platform = @import("../../util/platform.zig");
const uniqueName = @import("../../filebrowser/paths.zig").uniqueName;
const Sha256 = std.crypto.hash.sha2.Sha256;
const fsjob = @import("../fsjob.zig");
const Job = fsjob.Job;
const Spec = fsjob.Spec;
const Progress = fsjob.Progress;
const Name = fsjob.Name;
const CHUNK = fsjob.CHUNK;
const PART_SUFFIX = fsjob.PART_SUFFIX;
const stages = @import("copy_stage.zig");
const Journal = stages.Journal;
const common = @import("common.zig");
const statOf = common.statOf;
const hashPrefix = @import("hash.zig").hashPrefix;
const hashFile = @import("hash.zig").hashFile;
const tree = @import("tree.zig");
const mounts = @import("../../util/mounts.zig");
const putAway = @import("trash.zig").putAway;
const settling = @import("settle.zig");
const OnlyIf = @import("../../filebrowser/transfer.zig").OnlyIf;
const Settle = settling.Settle;

// ── copy ────────────────────────────────────────────────────────

const fsyncParent = pathz.fsyncParent;

pub fn runCopy(job: *const Job) u8 {
    const spec = job.spec;
    const journal = Journal{ .dir = spec.journal_dir, .id = spec.job_id, .keep = spec.keep_partial };
    const lock = journal.lock() catch return job.emitError("cannot claim copy journal");
    defer if (lock) |guard| guard.release();
    if (spec.inherit_job != 0) journal.inherit(spec.inherit_job);
    reclaimTree(journal);
    const result = runLocked(job, journal);
    if (result == 0) journal.cleanup() catch return job.emitError("cannot retire copy stage") else journal.dropEmpty();
    return result;
}

fn runLocked(job: *const Job, journal: Journal) u8 {
    const spec = job.spec;
    if (spec.dst.len == 0) return job.emitError("copy needs dst");
    // dst inside src would recurse into its own output.
    if (spec.dst.len > spec.src.len and
        std.mem.startsWith(u8, spec.dst, spec.src) and spec.dst[spec.src.len] == '/')
        return job.emitError("dst is inside src");

    var st: c.struct_stat = undefined;
    if (!statOf(spec.src, &st, false)) return job.emitErrno("stat src");

    if ((st.st_mode & c.S_IFMT) == c.S_IFDIR) return runCopyTree(job, journal);
    if ((st.st_mode & c.S_IFMT) == c.S_IFLNK) return runCopyRootLink(job, journal);

    var progress = Progress{
        .total = if (st.st_size > 0) @intCast(st.st_size) else 0,
        .entries_total = 1,
    };
    switch (copyOneFile(journal, spec.src, spec.dst, st, spec.@"resume", spec.verify, spec.no_replace, null, &progress)) {
        .ok => if (!progress.entryDone()) return job.emitError("file-count overflow"),
        .err => |m| return job.emitError(m),
        .errno => |what| return job.emitErrno(what),
    }
    job.emitCopyDone(&progress);
    return 0;
}

fn runCopyRootLink(job: *const Job, journal: Journal) u8 {
    const spec = job.spec;
    var src_z: [4096]u8 = undefined;
    const src = pathz.pathZ(&src_z, spec.src) catch return job.emitError("path too long");
    var target_buf: [4096]u8 = undefined;
    const n = c.readlink(src, &target_buf, target_buf.len);
    if (n < 0) return job.emitErrno("readlink");
    switch (copyLink(journal, target_buf[0..@intCast(n)], spec.dst, spec.no_replace, null)) {
        .ok => {},
        .err => |m| return job.emitError(m),
        .errno => |what| return job.emitErrno(what),
    }
    const progress = Progress{ .entries_done = 1, .entries_total = 1 };
    job.emitCopyDone(&progress);
    return 0;
}

const CopyResult = union(enum) { ok, err: []const u8, errno: []const u8 };

/// Why a write failed. A network mount does not say it when its server is full.
fn notWritten(what: []const u8, dst: []const u8) CopyResult {
    const why = std.posix.errno(@as(c_int, -1));
    if (why == .NOSPC or why == .DQUOT) return .{ .err = NO_SPACE };
    var z: [4096]u8 = undefined;
    const room = platform.statvfs(pathz.pathZ(&z, std.fs.path.dirname(dst) orelse "/") catch return .{ .errno = what });
    std.c._errno().* = @intFromEnum(why);
    return if (room != null and room.?.bavail *| room.?.frsize < CHUNK) .{ .err = NO_SPACE } else .{ .errno = what };
}

const NO_SPACE = "no space left at the destination";

/// What a tree copy does about names that already exist at the
/// destination. `replace` is a property of the TOP-level directory
/// only; nested collisions are always resolved per entry.
const CopyOpts = struct {
    journal: Journal = .{},
    allow_resume: bool = false,
    conflict: enum { overwrite, skip, keep_both } = .overwrite,
    replace: bool = false,
    verify: bool = false,
    no_replace: bool = false,
    /// The top-level folder was made for this copy, empty.
    private: bool = false,
    /// Set while new files wait for one sync of the whole disk. Not where a name
    /// that exists is trusted: after a power cut it can be an empty file.
    settle: ?*Settle = null,

    fn fromSpec(spec: Spec) CopyOpts {
        return .{
            .journal = .{ .dir = spec.journal_dir, .id = spec.job_id, .keep = spec.keep_partial },
            .allow_resume = spec.@"resume",
            .verify = spec.verify,
            .conflict = if (std.mem.eql(u8, spec.conflict, "skip"))
                .skip
            else if (std.mem.eql(u8, spec.conflict, "keep_both"))
                .keep_both
            else
                .overwrite,
            .replace = std.mem.eql(u8, spec.dir_mode, "replace"),
            .no_replace = spec.no_replace,
        };
    }
};

fn sameFile(a: *const c.struct_stat, b: *const c.struct_stat) bool {
    return a.st_dev == b.st_dev and a.st_ino == b.st_ino;
}

fn safeStage(stage: *const c.struct_stat, source: *const c.struct_stat) bool {
    return (stage.st_mode & c.S_IFMT) == c.S_IFREG and stage.st_nlink == 1 and !sameFile(stage, source);
}

fn discardStage(path: [:0]const u8, owned: *const c.struct_stat) bool {
    var named: c.struct_stat = undefined;
    const rc = c.lstat(path, &named);
    if (rc != 0) return std.posix.errno(rc) == .NOENT;
    return !sameFile(owned, &named) or c.unlink(path) == 0;
}

fn installStage(path: [:0]const u8, dst: []const u8, no_replace: bool, durable: bool, marked: ?*const c.struct_stat) CopyResult {
    var z: [4096]u8 = undefined;
    const dp = pathz.pathZ(&z, dst) catch return .{ .err = "path too long" };
    if (no_replace) {
        switch (platform.renameNoReplace(path, dp)) {
            .ok => {},
            .exists => return .{ .err = "destination exists" },
            .cross_device => return .{ .err = "install destination crossed filesystems" },
            .failed => return .{ .err = "install destination failed" },
        }
    } else if (c.rename(path, dp) != 0) return .{ .errno = "rename" };
    if (marked) |owned| stages.unmark(dp, path, .{ .dev = platform.devNumber(owned.st_dev), .ino = @intCast(owned.st_ino) });
    if (durable and !(fsyncParent(dst) and platform.syncRenamedOnFat(dp))) return .{ .errno = "fsync destination parent" };
    return .ok;
}

fn copyLink(journal: Journal, target: []const u8, dst: []const u8, no_replace: bool, settle: ?*Settle) CopyResult {
    var z: [4096]u8 = undefined;
    const tgt = pathz.pathZ(&z, target) catch return .{ .err = "symlink target too long" };
    var buf: [4096]u8 = undefined;
    _ = journal.recover(true, dst, false, &buf) catch return .{ .err = "cannot recover symlink stage" };
    const path = stages.fresh(dst, &buf) orelse return .{ .err = "cannot name copy stage" };
    if (c.symlink(tgt, path) != 0) return .{ .errno = "create symlink" };
    var owned: c.struct_stat = undefined;
    if (c.lstat(path, &owned) != 0 or (owned.st_mode & c.S_IFMT) != c.S_IFLNK) return .{ .err = "symlink stage changed" };
    journal.record(true, dst, path, &owned, false) catch {
        _ = discardStage(path, &owned);
        return .{ .err = "cannot journal symlink stage" };
    };
    const result = installStage(path, dst, no_replace, settle == null, null);
    if (result != .ok and !discardStage(path, &owned)) return .{ .err = "cannot discard symlink stage" };
    journal.forget(true, dst) catch return .{ .err = "cannot retire symlink stage" };
    return result;
}

fn writeChunk(fd: c_int, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const w = c.write(fd, data[off..].ptr, data.len - off);
        if (w < 0 and std.posix.errno(w) == .INTR) continue;
        if (w <= 0) return false;
        off += @intCast(w);
    }
    return true;
}

fn hashOpenPrefix(fd: c_int, len: u64, buf: []u8) ?[Sha256.digest_length]u8 {
    var hash = Sha256.init(.{});
    var offset: u64 = 0;
    while (offset < len) {
        const n = c.pread(fd, buf.ptr, @intCast(@min(len - offset, buf.len)), @intCast(offset));
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) return null;
        hash.update(buf[0..@intCast(n)]);
        offset += @intCast(n);
    }
    return hash.finalResult();
}

/// A legacy partial is only a read-only seed; hash the actual bytes staged.
fn seedPrefix(sfd: c_int, dst: []const u8, source: *const c.struct_stat, dfd: c_int, buf: []u8) u64 {
    var z: [4096]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&z, "{s}" ++ PART_SUFFIX, .{dst}, 0) catch return 0;
    var pre: c.struct_stat = undefined;
    if (c.lstat(path, &pre) != 0 or !safeStage(&pre, source) or pre.st_size <= 0 or pre.st_size > source.st_size) return 0;
    const fd = c.open(path, c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW | c.O_NONBLOCK);
    if (fd < 0) return 0;
    defer _ = c.close(fd);
    var st: c.struct_stat = undefined;
    if (c.fstat(fd, &st) != 0 or !sameFile(&pre, &st) or !safeStage(&st, source) or st.st_size != pre.st_size) return 0;
    const len: u64 = @intCast(st.st_size);
    var left = len;
    var hash = Sha256.init(.{});
    while (left > 0) {
        const n = c.read(fd, buf.ptr, @as(usize, @intCast(@min(left, buf.len))));
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) return 0;
        const chunk = buf[0..@intCast(n)];
        if (!writeChunk(dfd, chunk)) return 0;
        hash.update(chunk);
        left -= chunk.len;
    }
    const expected = hashOpenPrefix(sfd, len, buf) orelse return 0;
    return if (std.mem.eql(u8, &hash.finalResult(), &expected)) len else 0;
}

fn timesOf(st: *const c.struct_stat) [2]c.struct_timespec {
    return if (@hasField(c.struct_stat, "st_mtim")) .{ st.st_atim, st.st_mtim } else .{ st.st_atimespec, st.st_mtimespec };
}

/// Take the `user.` attributes along (tags, where a download came from); what
/// the destination cannot hold is told when the job is done.
fn copyAttrs(from: [*:0]const u8, to: [*:0]const u8, progress: *Progress) void {
    var names: [16 * 1024]u8 = undefined;
    const n = platform.llistxattr(from, &names);
    if (n <= 0) return;
    var it = std.mem.splitScalar(u8, names[0..@intCast(n)], 0);
    while (it.next()) |name| {
        if (!std.mem.startsWith(u8, name, "user.") or std.mem.eql(u8, name, stages.marker)) continue;
        const name_z: [*:0]const u8 = @ptrCast(name.ptr); // the list ends every name with 0
        var value: [64 * 1024]u8 = undefined;
        const len = platform.lgetxattr(from, name_z, &value);
        if (len >= 0 and platform.lsetxattr(to, name_z, value[0..@intCast(len)])) continue;
        progress.lose("{f} of {f} was not kept", .{ Name{ .path = name }, Name{ .path = std.mem.span(from) } });
    }
}

/// Returns the permissions that go with what `to` got.
fn copyAccessLists(from: [*:0]const u8, to: [*:0]const u8, mode: c.mode_t, progress: *Progress) c.mode_t {
    const plain = mode & 0o7777;
    if (fsserve.copyAccessLists(from, to)) return plain;
    progress.lose("the access list of {f} was not kept", .{Name{ .path = std.mem.span(from) }});
    return @intCast(fsserve.modeAlone(from, @intCast(plain)) orelse return plain);
}

/// Give a folder that this job made the rights, attributes and times of its
/// source, once everything is in it.
fn finishFolder(src: []const u8, dst: []const u8, st: *const c.struct_stat, progress: *Progress) void {
    var from: [4096]u8 = undefined;
    var to: [4096]u8 = undefined;
    const sp = pathz.pathZ(&from, src) catch return;
    const dp = pathz.pathZ(&to, dst) catch return;
    copyAttrs(sp, dp, progress);
    const mode = copyAccessLists(sp, dp, st.st_mode, progress);
    _ = c.utimensat(c.AT_FDCWD, dp, &timesOf(st), c.AT_SYMLINK_NOFOLLOW);
    _ = c.chmod(dp, mode);
}

/// Two files share their content from this size on. Below it a copy is as fast,
/// and does not wait for a source that is not on the disk yet.
const CLONE_FROM = 256 * 1024;

/// Install an exclusively created sibling after checking its identity and size.
fn copyOneFile(journal: Journal, src: []const u8, dst: []const u8, src_st: c.struct_stat, allow_resume: bool, verify: bool, no_replace: bool, settle: ?*Settle, progress: *Progress) CopyResult {
    const src_size: u64 = if (src_st.st_size > 0) @intCast(src_st.st_size) else 0;

    var zs: [4096]u8 = undefined;
    const sp = pathz.pathZ(&zs, src) catch return .{ .err = "path too long" };
    const sfd = c.open(sp, c.O_RDONLY | c.O_CLOEXEC);
    if (sfd < 0) return .{ .errno = "open src" };
    defer _ = c.close(sfd);
    var source: c.struct_stat = undefined;
    if (c.fstat(sfd, &source) != 0) return .{ .errno = "stat open source" };
    if (!sameFile(&source, &src_st)) return .{ .err = "source changed before copy" };

    var part_buf: [4096]u8 = undefined;
    const prior = journal.recover(false, dst, allow_resume, &part_buf) catch return .{ .err = "cannot recover copy stage" };
    const part = if (prior) |old| old.path else stages.fresh(dst, &part_buf) orelse return .{ .err = "cannot name copy stage" };
    // A previous helper may have applied the final read-only mode just
    // before dying. Change only the verified inode, never a pathname.
    if (prior) |old| {
        if (old.st.st_mode & 0o200 == 0) {
            const fd = c.open(part, c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW | c.O_NONBLOCK);
            if (fd < 0) return .{ .errno = "open read-only copy stage" };
            defer _ = c.close(fd);
            var opened: c.struct_stat = undefined;
            if (c.fstat(fd, &opened) != 0 or !sameFile(&opened, &old.st) or !safeStage(&opened, &source))
                return .{ .err = "copy stage changed before resume" };
            if (c.fchmod(fd, 0o600) != 0) return .{ .errno = "reopen copy stage for writing" };
        }
    }
    const create: c_int = if (prior == null) c.O_CREAT | c.O_EXCL else 0;
    const dfd = c.open(part, c.O_RDWR | c.O_CLOEXEC | c.O_NOFOLLOW | c.O_NONBLOCK | create, @as(c.mode_t, 0o600));
    if (dfd < 0) return .{ .errno = "create copy stage" };
    defer _ = c.close(dfd);
    var pst: c.struct_stat = undefined;
    if (c.fstat(dfd, &pst) != 0) return .{ .errno = "stat open stage" };
    if (prior) |old| if (!sameFile(&pst, &old.st)) return .{ .err = "copy stage changed before resume" };
    if (!safeStage(&pst, &source)) return .{ .err = "unsafe copy stage" };
    var retain = false;
    var installed = false;
    defer if (!retain) {
        if (installed or discardStage(part, &pst)) journal.forget(false, dst) catch {};
    };
    // Removing a user xattr after rename requires write permission.
    const mark = journal.enabled() and src_st.st_mode & 0o200 != 0;
    if (prior == null) journal.record(false, dst, part, &pst, mark) catch return .{ .err = "cannot journal copy stage" };
    // Retryable I/O failures preserve an owned partial. A failed verification,
    // size check or destination conflict must never publish or keep bad data.
    retain = journal.enabled() and (allow_resume or journal.keep);
    var buf: [CHUNK]u8 = undefined;
    var start: u64 = 0;
    if (prior != null) {
        if (pst.st_size > 0 and pst.st_size <= src_st.st_size and platform.readFromDisk(dfd)) {
            const len: u64 = @intCast(pst.st_size);
            const expected = hashOpenPrefix(sfd, len, &buf) orelse return .{ .err = "cannot verify source prefix" };
            const actual = hashOpenPrefix(dfd, len, &buf) orelse return .{ .err = "cannot verify copy prefix" };
            if (std.mem.eql(u8, &expected, &actual)) start = len;
        }
    } else if (allow_resume) start = seedPrefix(sfd, dst, &source, dfd, &buf);
    // Cumulative, not assigned: inside a tree copy `done` already
    // carries every earlier file (assigning here made the panel's
    // percentage restart from zero on every file of a tree).
    progress.resumed = std.math.add(u64, progress.resumed, start) catch
        return .{ .err = "copy progress overflow" };
    progress.done = std.math.add(u64, progress.done, start) catch
        return .{ .err = "copy progress overflow" };
    progress.setFile(src);

    if (start > 0) {
        if (c.lseek(dfd, @intCast(start), c.SEEK_SET) < 0) return .{ .errno = "seek dst" };
    } else if (allow_resume) {
        if (c.ftruncate(dfd, 0) != 0 or c.lseek(dfd, 0, c.SEEK_SET) < 0) return .{ .errno = "reset copy stage" };
    }

    const before = progress.done;
    copyAttrs(sp, part, progress);
    // A hole stays one: a disk image may name far more bytes than it holds.
    var pos = start;
    if (start == 0 and src_size >= CLONE_FROM and platform.cloneFile(dfd, sfd)) {
        var got: c.struct_stat = undefined;
        if (c.fstat(dfd, &got) != 0) return .{ .errno = "stat copy stage" };
        pos = @intCast(got.st_size);
        if (!progress.add(pos)) return .{ .err = "copy progress overflow" };
    }
    copying: while (platform.nextData(sfd, pos)) |data| {
        if (data.at > pos) {
            if (c.lseek(dfd, @intCast(data.at), c.SEEK_SET) < 0) return .{ .errno = "seek dst" };
            if (!progress.add(data.at - pos)) return .{ .err = "copy progress overflow" };
            pos = data.at;
        }
        while (pos < data.end) {
            const n = c.read(sfd, &buf, @intCast(@min(buf.len, data.end - pos)));
            if (n < 0 and std.posix.errno(n) == .INTR) continue;
            if (n < 0) return .{ .errno = "read src" };
            if (n == 0) break :copying;
            if (!writeChunk(dfd, buf[0..@intCast(n)])) return notWritten("write dst", dst);
            if (!progress.add(@intCast(n))) return .{ .err = "copy progress overflow" };
            pos += @intCast(n);
        }
    }
    var end: c.struct_stat = undefined;
    if (c.fstat(sfd, &end) == 0 and end.st_size > pos) {
        if (c.ftruncate(dfd, end.st_size) != 0) return .{ .errno = "write dst" };
        if (!progress.add(@as(u64, @intCast(end.st_size)) - pos)) return .{ .err = "copy progress overflow" };
    }

    if (start > src_size or progress.done - before != src_size - start) {
        retain = false;
        return .{ .err = "copy size mismatch" };
    }
    // The text of a file that is replaced must not be lost to a power cut
    // before the new one is on the disk.
    var old: c.struct_stat = undefined;
    if ((settle == null or statOf(dst, &old, false)) and c.fsync(dfd) != 0) return notWritten("fsync", dst);
    // Verify-after-copy: the staged bytes must hash like the source
    // BEFORE the rename installs them; a mismatch leaves the
    // destination untouched and discards the stage.
    if (verify) {
        const part_h = hashOpenPrefix(dfd, src_size, &buf) orelse return .{ .err = "cannot verify copy stage" };
        const src_h = hashOpenPrefix(sfd, src_size, &buf) orelse return .{ .err = "cannot verify copy source" };
        if (!std.mem.eql(u8, &part_h, &src_h)) {
            retain = false;
            return .{ .err = "copy verification failed (checksum mismatch)" };
        }
    }
    retain = false;
    var named: c.struct_stat = undefined;
    if (c.lstat(part, &named) != 0 or !sameFile(&named, &pst) or !safeStage(&named, &source))
        return .{ .err = "copy stage changed during copy" };
    if (named.st_size != src_st.st_size) return .{ .err = "copy size mismatch" };
    // The time belongs to the text that was read, not to one saved meanwhile.
    var read: c.struct_stat = undefined;
    if (c.fstat(sfd, &read) == 0 and fsserve.mtimeNs(&read) == fsserve.mtimeNs(&source))
        _ = c.futimens(dfd, &timesOf(&source));
    const mode = copyAccessLists(sp, part, src_st.st_mode, progress);
    if (c.fchmod(dfd, mode) != 0) return .{ .errno = "set copy mode" };
    if (c.fstat(dfd, &end) == 0 and fsjob.opensMore(@intCast(src_st.st_mode), @intCast(end.st_mode)))
        progress.lose("the permissions of {f} were not kept", .{Name{ .path = src }});
    const result = installStage(part, dst, no_replace, settle == null, if (mark) &pst else null);
    installed = result == .ok;
    if (installed) if (settle) |disk| if (!disk.step(progress.done)) return .{ .errno = "sync" };
    return result;
}

/// Recursive tree copy. Pass 1 sizes the job (progress totals);
/// pass 2 copies: dirs mkdir'ed, symlinks recreated as symlinks,
/// regular files staged like the single-file path. On resume,
/// completed files are reused only after source/destination hashing;
/// the in-flight partial is likewise prefix-verified before resume.
///
/// A destination directory that already exists is MERGED by default:
/// the walk recurses into it and entries that exist only there are
/// left alone. `dir_mode = "replace"` is `replaceTree`.
fn runCopyTree(job: *const Job, journal: Journal) u8 {
    const allocator = job.allocator;
    const spec = job.spec;
    var progress = Progress{};
    const before = stampTree(allocator, spec.src, &progress.total, &progress.entries_total) orelse
        return job.emitError("cannot size source tree (listing failed or truncated)");

    const opts = CopyOpts.fromSpec(spec);
    if (opts.no_replace and opts.replace)
        return job.emitError("no_replace conflicts with dir_mode=replace");
    if (opts.replace) {
        var old: c.struct_stat = undefined;
        if (statOf(spec.dst, &old, false)) return replaceTree(job, journal, &old, before, &progress);
        if (std.posix.errno(@as(c_int, -1)) != .NOENT) return job.emitErrno("stat destination");
    }
    if (copyWholeTree(job, spec.dst, opts, before, &progress)) |failed| return failed;
    job.emitCopyDone(&progress);
    return 0;
}

/// The disk that `dst` is on or will be on, if it is worth it for `files`.
fn settleFor(dst: []const u8, files: u64) ?Settle {
    if (files < settling.FROM_FILES) return null;
    var z: [4096]u8 = undefined;
    return Settle.begin(pathz.pathZ(&z, dst) catch return null) orelse
        Settle.begin(pathz.pathZ(&z, std.fs.path.dirname(dst) orelse return null) catch return null);
}

/// Copy the source tree to `dst` and prove it did not change meanwhile.
/// A failure is reported, and is the job's exit status.
fn copyWholeTree(job: *const Job, dst: []const u8, asked: CopyOpts, before: Stamp, progress: *Progress) ?u8 {
    const spec = job.spec;
    var opts = asked;
    var settle = if (opts.conflict == .overwrite) settleFor(dst, progress.entries_total) else null;
    defer if (settle) |*disk| disk.end();
    if (settle) |*disk| opts.settle = disk;
    switch (copyTreeDir(job.allocator, spec.src, dst, opts, progress, true)) {
        .ok => {},
        .err => |m| return failedAt(job, progress, "", m),
        .errno => |what| return failedAt(job, progress, what, fsserve.errnoName(@as(c_int, -1))),
    }
    if (progress.done != progress.total or progress.entries_done != progress.entries_total)
        return job.emitError("source tree changed while it was copied; progress manifest drifted");
    if (settle) |*disk| if (!disk.flush(progress.done)) return job.emitErrno("sync destination");
    var after_total: u64 = 0;
    var after_files: u64 = 0;
    const after = stampTree(job.allocator, spec.src, &after_total, &after_files) orelse
        return job.emitError("source tree changed while it was copied; final listing failed");
    if (after_total != progress.total or after_files != progress.entries_total or
        !std.mem.eql(u8, &before, &after))
        return job.emitError("source tree changed while it was copied; source fingerprint drifted");
    return null;
}

/// A folder copy stopped: name the entry it was at.
fn failedAt(job: *const Job, progress: *const Progress, what: []const u8, why: []const u8) u8 {
    var buf: [1200]u8 = undefined;
    const at = progress.file[0..progress.file_len];
    return job.emitError(std.fmt.bufPrint(&buf, "{s}{s}{s}: {s}", .{ what, if (what.len == 0) "" else " ", at, why }) catch why);
}

/// Put a copy of the source where `old` stands. The new folder is built beside
/// it and the two swap names once the copy is complete, so a Replace that
/// fails, is canceled or gets killed leaves the old folder whole, and the
/// source may lie inside the folder it replaces. Needs room for both.
///
/// The user agreed to give up what was there when he was asked: if somebody
/// wrote into the old folder since, nothing is replaced. It goes to the trash
/// or stays beside the new one, and is never deleted: what is written into it
/// at the very last moment is not lost either.
fn replaceTree(job: *const Job, journal: Journal, old: *const c.struct_stat, before: Stamp, progress: *Progress) u8 {
    const spec = job.spec;
    var src: c.struct_stat = undefined;
    if (!statOf(spec.src, &src, false)) return job.emitErrno("stat src");
    if (sameFile(&src, old)) return job.emitError("source and destination are the same folder");
    var at: [4096]u8 = undefined;
    var name_buf: [512]u8 = undefined;
    if (mounts.within(pathz.pathZ(&at, spec.dst) catch return job.emitError("path too long"), &at)) |mounted| {
        var buf: [600]u8 = undefined;
        return job.emitErrorKind("permanent", std.fmt.bufPrint(&buf, "{s}, in the folder to replace, is a disk of its own; nothing was replaced", .{std.fs.path.basename(mounted)}) catch "the folder to replace holds a disk of its own; nothing was replaced");
    }
    const was = stampOf(job.allocator, spec.dst) orelse
        return job.emitError("cannot list the folder to replace completely; nothing was replaced");
    var dst_buf: [4096]u8 = undefined;
    const dst = pathz.pathZ(&dst_buf, spec.dst) catch return job.emitError("path too long");
    var stage_buf: [4096]u8 = undefined;
    const stage = stages.fresh(spec.dst, &stage_buf) orelse return job.emitError("cannot name copy stage");
    if (c.mkdir(stage, 0o700) != 0) return job.emitErrno("create copy stage");
    var owned: c.struct_stat = undefined;
    if (!statOf(stage, &owned, false)) return job.emitErrno("stat copy stage");
    journal.recordTree(spec.dst, stage, &owned) catch {
        _ = c.rmdir(stage);
        return job.emitError("cannot journal copy stage");
    };
    // Private folder, so entries need no receipts and meet no collisions.
    if (copyWholeTree(job, stage, .{ .verify = spec.verify, .private = true }, before, progress)) |failed| return giveUp(journal, stage, failed);

    var aside_buf: [4096]u8 = undefined;
    var replaced = stage;
    common.delayForTest("SKETERM_FSJOB_PRE_INSTALL_DELAY_MS");
    if (!unchanged(was, stampOf(job.allocator, spec.dst))) return giveUp(journal, stage, notReplaced(job, changed, "nothing was replaced"));
    common.delayForTest("SKETERM_FSJOB_PRE_SWAP_DELAY_MS");
    switch (platform.renameExchange(stage, dst)) {
        .ok => if (!unchanged(was, stampOf(job.allocator, stage))) {
            if (platform.renameExchange(stage, dst) == .ok) return giveUp(journal, stage, notReplaced(job, changed, "nothing was replaced"));
            return stranded(job, journal, stage, changed);
        },
        .unsupported => {
            replaced = stages.asideOf(stage, &aside_buf) catch return giveUp(journal, stage, job.emitError("path too long"));
            if (c.rename(dst, replaced) != 0) return giveUp(journal, stage, job.emitErrno("move the old folder aside"));
            const same = unchanged(was, stampOf(job.allocator, replaced));
            if (!same or platform.renameNoReplace(stage, dst) != .ok) {
                const why = if (same) "cannot get its new content" else changed;
                dropTree(stage);
                if (platform.renameNoReplace(replaced, dst) != .ok) return stranded(job, journal, replaced, why);
                journal.forgetTree();
                return notReplaced(job, why, "nothing was replaced");
            }
        },
        .cross_device, .failed => return giveUp(journal, stage, job.emitError("cannot swap in the new folder; the old one is untouched")),
    }
    // Replaced: from here nothing may fail the job or take long, or a cancel
    // would be told that nothing happened.
    common.delayForTest("SKETERM_FSJOB_POST_INSTALL_DELAY_MS");
    _ = fsyncParent(spec.dst);
    const away = putAway(replaced, spec.dst, &name_buf);
    if (away != null) journal.forgetTree();
    if (away == null or away.? != .trash) {
        var kept = stages.Kept{};
        kept.set(if (away) |it| it.beside else std.fs.path.basename(replaced));
        progress.tell("{s}", .{kept.text()});
    }
    job.emitCopyDone(progress);
    return 0;
}

/// Delete the half-built folder of a Replace that ends as `failed`.
fn giveUp(journal: Journal, stage: [:0]const u8, failed: u8) u8 {
    dropTree(stage);
    journal.forgetTree();
    return failed;
}

const changed = "was changed during the copy";

fn notReplaced(job: *const Job, why: []const u8, outcome: []const u8) u8 {
    var buf: [1200]u8 = undefined;
    return job.emitErrorKind("conflict", std.fmt.bufPrint(&buf, "{s} {s}; {s}", .{ std.fs.path.basename(job.spec.dst), why, outcome }) catch outcome);
}

/// The old folder is under the name `hidden` and cannot get its own back.
fn stranded(job: *const Job, journal: Journal, hidden: [:0]const u8, why: []const u8) u8 {
    var name_buf: [512]u8 = undefined;
    const away = putAway(hidden, job.spec.dst, &name_buf);
    if (away != null) journal.forgetTree();
    if (away) |it| if (it == .trash) return notReplaced(job, why, "what was there is in the trash");
    var buf: [600]u8 = undefined;
    return notReplaced(job, why, std.fmt.bufPrint(&buf, "what was there is kept as {s}", .{if (away) |it| it.beside else std.fs.path.basename(hidden)}) catch unreachable);
}

fn dropTree(path: [:0]const u8) void {
    var st: c.struct_stat = undefined;
    if (!statOf(path, &st, false)) return;
    var quiet = Progress{ .quiet = true };
    if ((st.st_mode & c.S_IFMT) == c.S_IFDIR) _ = tree.deleteTreeDir(path, &quiet) else _ = c.unlink(path);
}

/// Delete what a killed Replace of this job left behind.
fn reclaimTree(journal: Journal) void {
    var buf: [4096]u8 = undefined;
    dropTree((journal.settleTree(&buf, null) catch return) orelse return);
    journal.forgetTree();
}

fn stampU64(hash: *Sha256, value: u64) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, value, .little);
    hash.update(&buf);
}

fn stampEntry(hash: *Sha256, path: []const u8, kind: []const u8, size: u64, mode: u32, mtime_ns: i64, ctime_ns: i64, dev: u64, ino: u64, target: []const u8) void {
    stampU64(hash, path.len);
    hash.update(path);
    stampU64(hash, kind.len);
    hash.update(kind);
    stampU64(hash, size);
    stampU64(hash, mode);
    stampU64(hash, @bitCast(mtime_ns));
    stampU64(hash, @bitCast(ctime_ns));
    stampU64(hash, dev);
    stampU64(hash, ino);
    stampU64(hash, target.len);
    hash.update(target);
}

/// A folder with everything in it, by name, size, times and identity. Equal
/// stamps mean that nobody wrote into it in between.
const Stamp = [Sha256.digest_length]u8;

fn stampTree(allocator: std.mem.Allocator, path: []const u8, total: *u64, files: *u64) ?Stamp {
    var hash = Sha256.init(.{});
    if (!sizeTree(allocator, path, path.len, true, total, files, &hash)) return null;
    return hash.finalResult();
}

/// The same without the inode numbers inside the folder: a mounted computer
/// may hand out new ones at any time, and nobody wrote anything then.
fn stampOf(allocator: std.mem.Allocator, path: []const u8) ?Stamp {
    var total: u64 = 0;
    var files: u64 = 0;
    var hash = Sha256.init(.{});
    return if (sizeTree(allocator, path, path.len, false, &total, &files, &hash)) hash.finalResult() else null;
}

fn unchanged(was: Stamp, is: ?Stamp) bool {
    return if (is) |now| std.mem.eql(u8, &was, &now) else false;
}

/// `root` is how much of the paths names the folder itself. That and its own
/// ctime stay out of the stamp: a rename of the folder changes both.
fn sizeTree(allocator: std.mem.Allocator, dir_path: []const u8, root: usize, inodes: bool, total: *u64, files: *u64, hash: *Sha256) bool {
    var dir_st: c.struct_stat = undefined;
    if (!statOf(dir_path, &dir_st, false)) return false;
    stampEntry(hash, dir_path[root..], "dir", 0, @intCast(dir_st.st_mode & 0o7777), fsserve.mtimeNs(&dir_st), if (dir_path.len == root) 0 else fsserve.ctimeNs(&dir_st), platform.devNumber(dir_st.st_dev), if (inodes or dir_path.len == root) @intCast(dir_st.st_ino) else 0, "");
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    for (fsserve.listWhole(arena_state.allocator(), dir_path) catch return false) |e| {
        var buf: [4096]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        w.print("{s}/{s}", .{ dir_path, e.name }) catch return false;
        const child = w.buffered();
        stampEntry(hash, child[root..], e.kind, e.size, e.mode, e.mtime_ns, e.ctime_ns, e.dev, if (inodes) e.ino else 0, e.target orelse "");
        if (std.mem.eql(u8, e.kind, "dir")) {
            if (!sizeTree(allocator, child, root, inodes, total, files, hash)) return false;
        } else if (std.mem.eql(u8, e.kind, "file")) {
            total.* = std.math.add(u64, total.*, e.size) catch return false;
            files.* = std.math.add(u64, files.*, 1) catch return false;
        }
    }
    return true;
}

/// Whether the file at `path` is what a power cut left of a copy of `e`: files get their names before one sync
/// puts down what is in them. It has the time of the source then, and is empty or, on ext4, one hole of the right
/// size. FAT and exFAT write the time beside the name with the text, so there an empty one may have any time.
/// Nobody loses anything if a file is taken for one by mistake.
fn unfinished(e: *const fsserve.Entry, path: []const u8, there: *const c.struct_stat) bool {
    if (there.st_mode & c.S_IFMT != c.S_IFREG or !std.mem.eql(u8, e.kind, "file") or e.size == 0) return false;
    if (there.st_size != 0 and there.st_size != e.size) return false;
    const ours = @divFloor(e.mtime_ns, 1_000_000);
    const theirs = @divFloor(fsserve.mtimeNs(there), 1_000_000);
    // FAT keeps whole seconds, and exFAT 10 ms.
    const same_time = OnlyIf.sameTime(ours, theirs) or theirs == ours - @mod(ours, 10);
    if (there.st_size == 0 and same_time) return true;
    if (there.st_size != 0 and !same_time) return false;
    var z: [4096]u8 = undefined;
    const fd = c.open(pathz.pathZ(&z, path) catch return false, c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW | c.O_NONBLOCK);
    if (fd < 0) return false;
    defer _ = c.close(fd);
    if (there.st_size == 0) return platform.diskOf(fd).kind == .bare;
    // A hole that somebody has read is in memory, and counts as data then.
    return platform.readFromDisk(fd) and platform.nextData(fd, 0) == null;
}

/// A destination name that is free in `dir`, "name (copy).ext" first —
/// the same scheme the browser's own Keep Both uses.
fn uniqueInDir(dir: []const u8, base: []const u8, is_dir: bool, buf: []u8) ?[]const u8 {
    const OnDisk = struct {
        dir: []const u8,
        pub fn contains(self: @This(), name: []const u8) bool {
            var full: [4096]u8 = undefined;
            var z: [4096]u8 = undefined;
            const p = std.fmt.bufPrint(&full, "{s}/{s}", .{ if (self.dir.len == 1) "" else self.dir, name }) catch return true;
            var st: c.struct_stat = undefined;
            return c.lstat(pathz.pathZ(&z, p) catch return true, &st) == 0;
        }
    };
    return uniqueName(base, is_dir, buf, OnDisk{ .dir = dir });
}

fn numbersOf(st: *const c.struct_stat) [2]u64 {
    return .{ platform.devNumber(st.st_dev), @intCast(st.st_ino) };
}

fn copyTreeDir(allocator: std.mem.Allocator, src_dir: []const u8, dst_dir: []const u8, above: CopyOpts, progress: *Progress, root: bool) CopyResult {
    var opts = above;
    var src_st: c.struct_stat = undefined;
    var made = false;
    if (!statOf(src_dir, &src_st, true)) return .{ .errno = "stat dir" };
    {
        var z: [4096]u8 = undefined;
        const dp = pathz.pathZ(&z, dst_dir) catch return .{ .err = "path too long" };
        const rc = c.mkdir(dp, 0o700);
        if (rc == 0) {
            made = true;
            // At once, since a later attempt no longer knows whose folder it is.
            var from: [4096]u8 = undefined;
            var quiet = Progress{ .quiet = true };
            const sp = pathz.pathZ(&from, src_dir) catch return .{ .err = "path too long" };
            _ = c.chmod(dp, copyAccessLists(sp, dp, src_st.st_mode, &quiet) | 0o700);
            if (opts.settle == null and !fsyncParent(dst_dir)) return .{ .errno = "fsync directory parent" };
        } else if (std.posix.errno(@as(c_int, -1)) == .EXIST) {
            if (root and opts.no_replace) return .{ .err = "destination exists" };
            var st2: c.struct_stat = undefined;
            if (c.stat(dp, &st2) != 0 or (st2.st_mode & c.S_IFMT) != c.S_IFDIR) return .{ .errno = "mkdir" };
            // Another disk, which the one sync at the end does not reach.
            if (opts.settle) |disk| if (st2.st_dev != disk.dev) {
                opts.settle = null;
            };
        } else return .{ .errno = "mkdir" };
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const entries = fsserve.listWhole(arena_state.allocator(), src_dir) catch
        return .{ .err = "cannot list source dir completely" };

    // What this folder got so far. A disk that ignores case gives two names one
    // place, and the second would silently replace the first.
    var placed: std.AutoHashMapUnmanaged([2]u64, []const u8) = .empty;
    for (entries) |e| {
        var sbuf: [4096]u8 = undefined;
        var sw = std.Io.Writer.fixed(&sbuf);
        sw.print("{s}/{s}", .{ src_dir, e.name }) catch return .{ .err = "path too long" };
        const spath = sw.buffered();
        var dbuf: [4096]u8 = undefined;
        var dw = std.Io.Writer.fixed(&dbuf);
        dw.print("{s}/{s}", .{ dst_dir, e.name }) catch return .{ .err = "path too long" };
        var dpath = dw.buffered();
        progress.setFile(spath);
        var there: c.struct_stat = undefined;
        if (opts.conflict != .keep_both and statOf(dpath, &there, false) and
            (there.st_nlink == 1 or (there.st_mode & c.S_IFMT) == c.S_IFDIR))
        {
            if (placed.get(numbersOf(&there))) |other|
                return .{ .err = progress.reason("{s} and {s} are the same name on that disk, nothing more was copied", .{ other, e.name }) };
        }

        // Per-entry collision policy. Directories are exempt: merging
        // recurses into them, which is what makes merge a merge.
        var unique_buf: [4096]u8 = undefined;
        if (opts.conflict != .overwrite and !std.mem.eql(u8, e.kind, "dir")) {
            var exist_st: c.struct_stat = undefined;
            if (statOf(dpath, &exist_st, false) and !(opts.conflict == .skip and unfinished(&e, dpath, &exist_st))) {
                if (opts.conflict == .skip) {
                    // Counted as handled: `total` already includes it,
                    // so not counting it would strand the bar short.
                    if (std.mem.eql(u8, e.kind, "file") and !progress.add(e.size))
                        return .{ .err = "copy progress overflow" };
                    if (!progress.entryDone()) return .{ .err = "file-count overflow" };
                    continue;
                }
                const name = uniqueInDir(dst_dir, e.name, std.mem.eql(u8, e.kind, "dir"), &unique_buf) orelse
                    return .{ .err = "no free destination name" };
                var rw = std.Io.Writer.fixed(&dbuf);
                rw.print("{s}/{s}", .{ dst_dir, name }) catch return .{ .err = "path too long" };
                dpath = rw.buffered();
            }
        }

        if (std.mem.eql(u8, e.kind, "dir")) {
            switch (copyTreeDir(allocator, spath, dpath, opts, progress, false)) {
                .ok => {},
                else => |r| return r,
            }
        } else if (std.mem.eql(u8, e.kind, "link")) {
            switch (copyLink(opts.journal, e.target orelse return .{ .err = "symlink target missing" }, dpath, false, opts.settle)) {
                .ok => {},
                else => |r| return r,
            }
        } else if (std.mem.eql(u8, e.kind, "file")) {
            if (opts.allow_resume) {
                var dst_st: c.struct_stat = undefined;
                if (statOf(dpath, &dst_st, false) and (dst_st.st_mode & c.S_IFMT) == c.S_IFREG and
                    @as(u64, @intCast(dst_st.st_size)) == e.size)
                {
                    const src_h = hashPrefix(spath, e.size, null);
                    const dst_h = hashFile(dpath, e.size, .disk, null) catch null;
                    if (src_h != null and dst_h != null and std.mem.eql(u8, &src_h.?, &dst_h.?)) {
                        progress.resumed = std.math.add(u64, progress.resumed, e.size) catch
                            return .{ .err = "copy progress overflow" };
                        if (!progress.add(e.size) or !progress.entryDone())
                            return .{ .err = "copy progress overflow" };
                        placed.put(arena_state.allocator(), numbersOf(&dst_st), e.name) catch return .{ .err = "out of memory" };
                        continue;
                    }
                }
            }
            var fst: c.struct_stat = undefined;
            if (!statOf(spath, &fst, true)) return .{ .errno = "stat source file" };
            // Only regular files are counted: `entries_total` comes
            // from sizeTree, which counts exactly those.
            switch (copyOneFile(opts.journal, spath, dpath, fst, opts.allow_resume, opts.verify, false, opts.settle, progress)) {
                .ok => if (!progress.entryDone()) return .{ .err = "file-count overflow" },
                else => |r| return r,
            }
        } else {
            // Nothing in a pipe, a socket or a device can be copied.
            progress.lose("{f} is not a file and was left out", .{Name{ .path = e.name }});
            continue;
        }
        if (statOf(dpath, &there, false))
            placed.put(arena_state.allocator(), numbersOf(&there), e.name) catch return .{ .err = "out of memory" };
    }
    if (made or (root and opts.private)) finishFolder(src_dir, dst_dir, &src_st, progress);
    return .ok;
}

test "CopyOpts maps the wire strings, defaulting to merge + overwrite" {
    const t = std.testing;
    const plain = CopyOpts.fromSpec(.{});
    try t.expectEqual(@as(@FieldType(CopyOpts, "conflict"), .overwrite), plain.conflict);
    try t.expect(!plain.replace);
    const skip = CopyOpts.fromSpec(.{ .conflict = "skip", .dir_mode = "merge" });
    try t.expectEqual(@as(@FieldType(CopyOpts, "conflict"), .skip), skip.conflict);
    try t.expect(!skip.replace);
    const both = CopyOpts.fromSpec(.{ .conflict = "keep_both", .dir_mode = "replace", .@"resume" = true });
    try t.expectEqual(@as(@FieldType(CopyOpts, "conflict"), .keep_both), both.conflict);
    try t.expect(both.replace and both.allow_resume);
    // An unknown policy is not an error: it falls back to what the
    // verb did before the option existed.
    try t.expectEqual(@as(@FieldType(CopyOpts, "conflict"), .overwrite), CopyOpts.fromSpec(.{ .conflict = "nonsense" }).conflict);
}

test "uniqueInDir walks past every name already on disk" {
    const t = std.testing;
    const td = pathz.TempDir.make("fsjob-uniq") orelse return error.SkipZigTest;
    defer td.remove();
    const dir = td.path();
    var buf: [512]u8 = undefined;
    // Nothing taken yet.
    try t.expectEqualStrings("a (copy).txt", uniqueInDir(dir, "a.txt", false, &buf).?);
    for ([_][]const u8{ "a (copy).txt", "a (copy 2).txt" }) |name| {
        var z: [4096]u8 = undefined;
        var pb: [4096]u8 = undefined;
        const p = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir, name });
        const f = c.fopen(try pathz.pathZ(&z, p), "wb") orelse return error.SkipZigTest;
        _ = c.fclose(f);
    }
    try t.expectEqualStrings("a (copy 3).txt", uniqueInDir(dir, "a.txt", false, &buf).?);
    // A directory keeps every dot of its name.
    try t.expectEqualStrings("v1.0 (copy)", uniqueInDir(dir, "v1.0", true, &buf).?);
}

test "copyOneFile resumes only on matching prefix hash" {
    const t = std.testing;
    const td = pathz.TempDir.make("fsjob") orelse return error.SkipZigTest;
    defer td.remove();
    const dir = td.path();

    var src_buf: [4096]u8 = undefined;
    var sw = std.Io.Writer.fixed(&src_buf);
    try sw.print("{s}/src.bin", .{dir});
    const src = sw.buffered();
    var dst_buf: [4096]u8 = undefined;
    var dw2 = std.Io.Writer.fixed(&dst_buf);
    try dw2.print("{s}/dst.bin", .{dir});
    const dst = dw2.buffered();
    var part_buf: [4096]u8 = undefined;
    var pw = std.Io.Writer.fixed(&part_buf);
    try pw.print("{s}/dst.bin" ++ PART_SUFFIX, .{dir});
    const part = pw.buffered();

    // 1MB deterministic source.
    const data = try t.allocator.alloc(u8, 1 << 20);
    defer t.allocator.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i *% 13 +% 5);
    {
        var z: [4096]u8 = undefined;
        const f = c.fopen(try pathz.pathZ(&z, src), "wb") orelse return error.SkipZigTest;
        defer _ = c.fclose(f);
        try t.expect(c.fwrite(data.ptr, 1, data.len, f) == data.len);
    }
    // Seed a VALID partial: first 256KB.
    {
        var z: [4096]u8 = undefined;
        const f = c.fopen(try pathz.pathZ(&z, part), "wb") orelse return error.SkipZigTest;
        defer _ = c.fclose(f);
        try t.expect(c.fwrite(data.ptr, 1, 256 * 1024, f) == 256 * 1024);
    }
    var st: c.struct_stat = undefined;
    try t.expect(statOf(src, &st, true));
    // Quiet, and NOT optionally: progress lines go to fd 1, which
    // under `zig build test --listen=-` is the build runner's IPC
    // pipe. Emitting into it corrupts the protocol and wedges the
    // run -- the "test runner hangs" this file caused for a while.
    var progress = Progress{ .total = data.len, .quiet = true };
    switch (copyOneFile(.{}, src, dst, st, true, false, false, null, &progress)) {
        .ok => {},
        else => return error.TestUnexpectedResult,
    }
    try t.expectEqual(@as(u64, 256 * 1024), progress.resumed);
    try t.expect(statOf(part, &st, false));
    try t.expectEqual(256 * 1024, st.st_size);
    try t.expect(statOf(src, &st, true));
    const out_h = hashPrefix(dst, data.len, null).?;
    var expect_h: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(data, &expect_h, .{});
    try t.expectEqualSlices(u8, &expect_h, &out_h);

    // Seed a CORRUPT partial → restart from 0.
    {
        var z: [4096]u8 = undefined;
        const f = c.fopen(try pathz.pathZ(&z, part), "wb") orelse return error.SkipZigTest;
        defer _ = c.fclose(f);
        var junk: [1024]u8 = @splat(0xAA);
        try t.expect(c.fwrite(&junk, 1, junk.len, f) == junk.len);
    }
    var progress2 = Progress{ .total = data.len, .quiet = true };
    switch (copyOneFile(.{}, src, dst, st, true, false, false, null, &progress2)) {
        .ok => {},
        else => return error.TestUnexpectedResult,
    }
    try t.expectEqual(@as(u64, 0), progress2.resumed);
    const out_h2 = hashPrefix(dst, data.len, null).?;
    try t.expectEqualSlices(u8, &expect_h, &out_h2);
    try t.expect(statOf(part, &st, false));
    try t.expectEqual(1024, st.st_size);
}

test "copyOneFile can copy a source named like a legacy stage without consuming it" {
    const t = std.testing;
    const td = pathz.TempDir.make("copy-source") orelse return error.SkipZigTest;
    defer td.remove();
    var db: [4096]u8 = undefined;
    var sb: [4096]u8 = undefined;
    const dst = try std.fmt.bufPrintSentinel(&db, "{s}/file", .{td.path()}, 0);
    const src = try std.fmt.bufPrintSentinel(&sb, "{s}" ++ PART_SUFFIX, .{dst}, 0);
    try seedCopyFile(src, "original");
    var st: c.struct_stat = undefined;
    try t.expect(statOf(src, &st, false));
    for ([_]bool{ false, true }) |resume_copy| {
        var progress = Progress{ .quiet = true };
        const result = copyOneFile(.{}, src, dst, st, resume_copy, false, false, null, &progress);
        try t.expect(result == .ok);
        try t.expectEqual(hashPrefix(src, 8, null).?, hashPrefix(dst, 8, null).?);
        try t.expectEqual(0, progress.resumed);
    }
}

fn seedCopyFile(path: [:0]const u8, data: []const u8) !void {
    const f = c.fopen(path, "wb") orelse return error.TestUnexpectedResult;
    defer _ = c.fclose(f);
    try std.testing.expectEqual(data.len, c.fwrite(data.ptr, 1, data.len, f));
}

test "copyOneFile no_replace preserves a destination linked to the stage" {
    const t = std.testing;
    const td = pathz.TempDir.make("copy-linked") orelse return error.SkipZigTest;
    defer td.remove();
    var db: [4096]u8 = undefined;
    var sb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const dst = try std.fmt.bufPrintSentinel(&db, "{s}/file", .{td.path()}, 0);
    const src = try std.fmt.bufPrintSentinel(&sb, "{s}/src", .{td.path()}, 0);
    const part = try std.fmt.bufPrintSentinel(&pb, "{s}" ++ PART_SUFFIX, .{dst}, 0);
    try seedCopyFile(src, "prefix plus more");
    try seedCopyFile(dst, "prefix");
    var st: c.struct_stat = undefined;
    try t.expect(statOf(src, &st, false));
    for ([_]bool{ false, true }) |hard| {
        try t.expect((if (hard) c.link(dst, part) else c.symlink(dst, part)) == 0);
        defer _ = c.unlink(part);
        for ([_]bool{ true, false }) |resume_copy| {
            var progress = Progress{ .quiet = true };
            try t.expect(copyOneFile(.{}, src, dst, st, resume_copy, true, true, null, &progress) != .ok);
            var after: c.struct_stat = undefined;
            try t.expect(statOf(dst, &after, false));
            try t.expectEqual(6, after.st_size);
        }
    }
}

test "copyOneFile refuses a short source before replacing the destination without verify" {
    const t = std.testing;
    const td = pathz.TempDir.make("copy-short") orelse return error.SkipZigTest;
    defer td.remove();
    var db: [4096]u8 = undefined;
    var sb: [4096]u8 = undefined;
    const dst = try std.fmt.bufPrintSentinel(&db, "{s}/file", .{td.path()}, 0);
    const src = try std.fmt.bufPrintSentinel(&sb, "{s}/src", .{td.path()}, 0);
    try seedCopyFile(dst, "original");
    try seedCopyFile(src, "complete");
    var st: c.struct_stat = undefined;
    try t.expect(statOf(src, &st, false));
    try seedCopyFile(src, "short");
    var progress = Progress{ .quiet = true };
    try t.expect(copyOneFile(.{}, src, dst, st, false, false, false, null, &progress) != .ok);
    try t.expect(hashPrefix(dst, 8, null) != null);
    try t.expectEqual(0, try countStages(td.path()));
}

fn countStages(dir: []const u8) !usize {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const listing = try fsserve.listDir(arena.allocator(), dir, 32);
    var count: usize = 0;
    for (listing.entries) |e| {
        if (std.mem.startsWith(u8, e.name, ".sketerm-copy-")) count += 1;
    }
    return count;
}

test "copyOneFile parallel copy and cancellation leave other work and legacy files intact" {
    const t = std.testing;
    const td = pathz.TempDir.make("copy-parallel") orelse return error.SkipZigTest;
    defer td.remove();
    var paths: [4][256]u8 = undefined;
    const src = try std.fmt.bufPrintSentinel(&paths[0], "{s}/src", .{td.path()}, 0);
    const dst = try std.fmt.bufPrintSentinel(&paths[1], "{s}/file", .{td.path()}, 0);
    const legacy = try std.fmt.bufPrintSentinel(&paths[2], "{s}" ++ PART_SUFFIX, .{dst}, 0);
    const fifo = try std.fmt.bufPrintSentinel(&paths[3], "{s}/pipe", .{td.path()}, 0);
    try seedCopyFile(src, "winner");
    try seedCopyFile(legacy, "personal");
    var original: c.struct_stat = undefined;
    try t.expect(statOf(legacy, &original, false));
    const digest = hashPrefix(legacy, 8, null).?;

    // Hold the first real copy in read(2) until the daemon-style SIGKILL.
    try t.expect(c.mkfifo(fifo, 0o600) == 0);
    const hold = c.open(fifo, c.O_RDWR | c.O_NONBLOCK);
    try t.expect(hold >= 0);
    defer _ = c.close(hold);
    try t.expect(writeChunk(hold, "in flight"));
    var st: c.struct_stat = undefined;
    try t.expect(statOf(fifo, &st, false));
    const journal = Journal{ .dir = td.path(), .id = 17 };
    const pid = c.fork();
    if (pid == 0) {
        if (c.setpgid(0, 0) != 0) c._exit(3);
        _ = c.close(hold);
        var progress = Progress{ .quiet = true };
        _ = journal.lock() catch c._exit(2);
        _ = copyOneFile(journal, fifo, dst, st, true, false, false, null, &progress);
        c._exit(1);
    }
    try t.expect(pid > 0);
    var reaped = false;
    defer if (!reaped) {
        _ = c.kill(pid, c.SIGKILL);
        _ = c.waitpid(pid, null, 0);
    };
    {
        for (0..2000) |_| {
            var buf: [4096]u8 = undefined;
            if (try journal.recover(false, dst, true, &buf)) |partial| {
                if (partial.st.st_size == "in flight".len) break;
            }
            _ = c.usleep(1000);
        } else return error.StageTimeout;
        try t.expectError(error.CopyBusy, journal.lock());
        const other = Journal{ .dir = td.path(), .id = 18 };
        try t.expect(!statOf(dst, &st, false));
        try t.expect(statOf(src, &st, false));
        var progress = Progress{ .quiet = true };
        try t.expect(copyOneFile(other, src, dst, st, false, true, true, null, &progress) == .ok);
        try t.expectEqual(6, progress.done);
        try t.expect(copyOneFile(other, src, dst, st, true, true, true, null, &progress) != .ok);
        try t.expectEqual(1, try countStages(td.path()));
    }
    const daemon = @import("../daemon.zig");
    const jobs = @import("../daemon_fsjobs.zig");
    var empty: [0]u8 = .{};
    var d = daemon.Daemon{ .allocator = t.allocator, .listen_fd = -1, .sock_path = &empty, .fs_job_dir = @constCast(td.path()) };
    defer d.fs_jobs.deinit(t.allocator);
    var client = daemon.Client{ .allocator = t.allocator, .fd = -1, .id = 1 };
    defer client.wbuf.deinit(t.allocator);
    const job = jobs.restoredFsJob(&d, .{ .op = "copy", .id = journal.id, .src = fifo, .dst = dst, .pid = pid }, .copy, .running) orelse return error.OutOfMemory;
    defer job.deinit(false);
    job.out_fd = c.dup(hold);
    try t.expect(job.out_fd >= 0);
    jobs.fsJobOp(&d, &client, .{ .req = 1, .op = "job_cancel", .job = job.id });
    try t.expect(job.state == .canceled and job.terminal_pending);
    jobs.fsJobLine(&d, job, "{\"ev\":\"error\",\"message\":\"queued before cancellation\"}");
    jobs.fsJobExited(&d, job);
    reaped = true;
    try t.expect(job.state == .canceled and !job.terminal_pending);
    var receipt_buf: [4096]u8 = undefined;
    try t.expect(try journal.recover(false, dst, true, &receipt_buf) == null);
    try t.expectEqual(0, try countStages(td.path()));
    try t.expectEqual(hashPrefix(src, 6, null).?, hashPrefix(dst, 6, null).?);
    try t.expect(statOf(legacy, &st, false) and sameFile(&original, &st));
    try t.expectEqual(digest, hashPrefix(legacy, 8, null).?);
}

test "copy cleanup leaves a replacement at the former stage name intact" {
    const t = std.testing;
    const td = pathz.TempDir.make("copy-replaced") orelse return error.SkipZigTest;
    defer td.remove();
    var paths: [2][256]u8 = undefined;
    const journal = Journal{ .dir = td.path(), .id = 42 };
    const guard = (try journal.lock()).?;
    defer guard.release();
    const other = try std.fmt.bufPrintSentinel(&paths[1], "{s}/other", .{td.path()}, 0);
    const stage = stages.fresh(other, &paths[0]) orelse return error.NoStage;
    try seedCopyFile(stage, "ours");
    try seedCopyFile(other, "theirs");
    var owned: c.struct_stat = undefined;
    try t.expect(statOf(stage, &owned, false));
    try journal.record(false, other, stage, &owned, true);
    try t.expect(c.rename(other, stage) == 0);
    try t.expect(discardStage(stage, &owned));
    try journal.cleanup();
    try t.expect(hashPrefix(stage, 6, null) != null);
}

test "copyLink preserves existing PID siblings and honors no_replace" {
    const t = std.testing;
    const td = pathz.TempDir.make("copy-link") orelse return error.SkipZigTest;
    defer td.remove();
    var paths: [2][256]u8 = undefined;
    const dst = try std.fmt.bufPrintSentinel(&paths[0], "{s}/file", .{td.path()}, 0);
    const legacy = try std.fmt.bufPrintSentinel(&paths[1], "{s}" ++ fsjob.LINK_PART_SUFFIX ++ "-{d}", .{ dst, c.getpid() }, 0);
    try seedCopyFile(legacy, "personal");
    try t.expect(copyLink(.{}, "first", dst, true, null) == .ok);
    try t.expect(copyLink(.{}, "second", dst, true, null) != .ok);
    var target: [32]u8 = undefined;
    try t.expectEqual(5, c.readlink(dst, &target, target.len));
    try t.expectEqualStrings("first", target[0..5]);
    try t.expect(hashPrefix(legacy, 8, null) != null);
    try t.expectEqual(0, try countStages(td.path()));
}

test "copyOneFile resumes interrupted and write-failed regular files only after prefix verification" {
    const t = std.testing;
    const td = pathz.TempDir.make("copy-interrupt") orelse return error.SkipZigTest;
    defer td.remove();
    var paths: [2][256]u8 = undefined;
    const src = try std.fmt.bufPrintSentinel(&paths[0], "{s}/src", .{td.path()}, 0);
    const dst = try std.fmt.bufPrintSentinel(&paths[1], "{s}/dst", .{td.path()}, 0);
    const journal = Journal{ .dir = td.path(), .id = 41 };
    const data = try t.allocator.alloc(u8, 512 * 1024);
    defer t.allocator.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i *% 37);
    try seedCopyFile(src, data);
    var st: c.struct_stat = undefined;
    try t.expect(statOf(src, &st, false));
    // Limit only the child. One run dies mid-write and one receives EFBIG.
    // The GUI test root does not translate sys/resource.h (see fsserve).
    const Limit = struct {
        const Pair = extern struct { cur: u64, max: u64 };
        extern "c" fn setrlimit(resource: c_int, limit: *const Pair) c_int;
        fn interrupt(_: c_int) callconv(.c) void {
            c._exit(73);
        }
    };
    const prefix = 96 * 1024;
    for ([_]bool{ true, false }) |interrupt| {
        try seedCopyFile(dst, "original");
        const pid = c.fork();
        if (pid == 0) {
            _ = c.signal(c.SIGXFSZ, if (interrupt) &Limit.interrupt else &platform.sigNoop);
            if (Limit.setrlimit(1, &.{ .cur = prefix, .max = prefix }) != 0) c._exit(2);
            _ = journal.lock() catch c._exit(3);
            var progress = Progress{ .quiet = true };
            const result = copyOneFile(journal, src, dst, st, true, true, false, null, &progress);
            c._exit(if (result == .errno) 74 else 4);
        }
        try t.expect(pid > 0);
        var status: c_int = 0;
        try t.expectEqual(pid, c.waitpid(pid, &status, 0));
        try t.expect(c.WIFEXITED(status));
        try t.expectEqual(@as(c_int, if (interrupt) 73 else 74), c.WEXITSTATUS(status));
        const guard = (try journal.lock()).?;
        defer guard.release();
        var buf: [4096]u8 = undefined;
        const prior = (try journal.recover(false, dst, true, &buf)) orelse return error.NoPartial;
        try t.expectEqual(prefix, prior.st.st_size);
        try t.expectEqual(hashPrefix(src, prefix, null).?, hashPrefix(prior.path, prefix, null).?);
        try t.expect(hashPrefix(dst, 9, null) == null);
        // A different enumeration order visits another incomplete entry
        // first. Completing that copy must leave this receipt recoverable.
        var other_buf: [256]u8 = undefined;
        const other = try std.fmt.bufPrintSentinel(&other_buf, "{s}/other", .{td.path()}, 0);
        var earlier = Progress{ .quiet = true };
        try t.expect(copyOneFile(journal, src, other, st, true, true, false, null, &earlier) == .ok);
        var kept: c.struct_stat = undefined;
        try t.expect(statOf(prior.path, &kept, false) and sameFile(&kept, &prior.st));
        if (!interrupt) try seedCopyFile(prior.path, "bad prefix");
        var progress = Progress{ .quiet = true };
        try t.expect(copyOneFile(journal, src, dst, st, true, true, false, null, &progress) == .ok);
        try t.expectEqual(@as(u64, if (interrupt) prefix else 0), progress.resumed);
        try t.expectEqual(data.len, progress.done);
        try t.expectEqual(hashPrefix(src, data.len, null).?, hashPrefix(dst, data.len, null).?);
        try t.expectEqual(0, try countStages(td.path()));
    }
}

test "another job continues a failed copy's stage under its own policy, and only on the same source" {
    const t = std.testing;
    const td = pathz.TempDir.make("copy-inherit") orelse return error.SkipZigTest;
    defer td.remove();
    var paths: [3][256]u8 = undefined;
    const src = try std.fmt.bufPrintSentinel(&paths[0], "{s}/src", .{td.path()}, 0);
    const dst = try std.fmt.bufPrintSentinel(&paths[1], "{s}/dst", .{td.path()}, 0);
    const dir = try std.fmt.bufPrintSentinel(&paths[2], "{s}/jobs", .{td.path()}, 0);
    try t.expect(c.mkdir(dir, 0o700) == 0);
    const data = try t.allocator.alloc(u8, 512 * 1024);
    defer t.allocator.free(data);
    const Limit = struct {
        const Pair = extern struct { cur: u64, max: u64 };
        extern "c" fn setrlimit(resource: c_int, limit: *const Pair) c_int;
    };
    const prefix = 96 * 1024;
    const Case = struct { keep: bool = true, changed: bool = false, busy: bool = false };
    for ([_]Case{ .{}, .{ .changed = true }, .{ .busy = true }, .{ .keep = false } }, 0..) |case, i| {
        const first: u64 = 50 + 2 * @as(u64, i);
        for (data, 0..) |*b, k| b.* = @truncate(k *% 37);
        try seedCopyFile(src, data);
        _ = c.unlink(dst);
        const pid = c.fork();
        if (pid == 0) {
            _ = c.signal(c.SIGXFSZ, &platform.sigNoop);
            if (Limit.setrlimit(1, &.{ .cur = prefix, .max = prefix }) != 0) c._exit(2);
            c._exit(runCopy(&.{ .allocator = t.allocator, .spec = .{ .src = src, .dst = dst, .journal_dir = dir, .job_id = first, .no_replace = true, .keep_partial = case.keep } }));
        }
        var status: c_int = 0;
        try t.expectEqual(pid, c.waitpid(pid, &status, 0));
        try t.expectEqual(@as(c_int, 1), c.WEXITSTATUS(status));
        const old = Journal{ .dir = dir, .id = first };
        try t.expectEqual(case.keep, old.staged());
        try t.expectEqual(@as(usize, @intFromBool(case.keep)), try countStages(td.path()));
        var buf: [4096]u8 = undefined;
        const stage_ino = if (try old.recover(false, dst, true, &buf)) |stage| stage.st.st_ino else 0;

        if (case.changed) {
            data[7] ^= 0xff;
            try seedCopyFile(src, data);
        }
        const held = if (case.busy) try old.lock() else null;
        defer if (held) |guard| guard.release();
        const job = Job{ .allocator = t.allocator, .spec = .{ .src = src, .dst = dst, .journal_dir = dir, .job_id = first + 1, .@"resume" = true, .verify = true, .inherit_job = first } };
        try t.expectEqual(@as(u8, 0), runCopy(&job));
        var installed: c.struct_stat = undefined;
        try t.expect(statOf(dst, &installed, false));
        // The same inode means the old stage became the destination.
        try t.expectEqual(case.keep and !case.busy, installed.st_ino == stage_ino);
        try t.expectEqual(hashPrefix(src, data.len, null).?, hashPrefix(dst, data.len, null).?);
        // A stage its own job still holds is left to that job.
        try t.expectEqual(case.busy, old.staged());
        try t.expectEqual(@as(usize, @intFromBool(case.busy)), try countStages(td.path()));
        if (case.busy) try old.cleanup();
    }
}

test "copyOneFile resumes a stage interrupted after applying read-only source permissions" {
    const t = std.testing;
    const td = pathz.TempDir.make("copy-readonly") orelse return error.SkipZigTest;
    defer td.remove();
    const journal = Journal{ .dir = td.path(), .id = 43 };
    const guard = (try journal.lock()).?;
    defer guard.release();
    var paths: [3][256]u8 = undefined;
    const src = try std.fmt.bufPrintSentinel(&paths[0], "{s}/src", .{td.path()}, 0);
    const dst = try std.fmt.bufPrintSentinel(&paths[1], "{s}/dst", .{td.path()}, 0);
    const part = stages.fresh(dst, &paths[2]) orelse return error.NoStage;
    try seedCopyFile(src, "complete");
    try seedCopyFile(part, "complete");
    try t.expect(c.chmod(src, 0o444) == 0);
    var source: c.struct_stat = undefined;
    var owned: c.struct_stat = undefined;
    try t.expect(statOf(src, &source, false) and statOf(part, &owned, false));
    try journal.record(false, dst, part, &owned, false);
    try t.expect(c.chmod(part, 0o444) == 0);
    var progress = Progress{ .quiet = true };
    try t.expect(copyOneFile(journal, src, dst, source, true, true, true, null, &progress) == .ok);
    try t.expectEqual(8, progress.resumed);
    var installed: c.struct_stat = undefined;
    try t.expect(statOf(dst, &installed, false) and sameFile(&installed, &owned));
    try t.expectEqual(0o444, installed.st_mode & 0o7777);
    try t.expectEqual(hashPrefix(src, 8, null).?, hashPrefix(dst, 8, null).?);
}

test "a Replace keeps the old folder until the new one is complete" {
    const t = std.testing;
    const td = pathz.TempDir.make("copy-replace") orelse return error.SkipZigTest;
    defer td.remove();
    var data_home: @import("../../util/env.zig").Saved = .{};
    try data_home.override("XDG_DATA_HOME", td.pathZ());
    defer data_home.restore();
    const Limit = struct {
        const Pair = extern struct { cur: u64, max: u64 };
        extern "c" fn setrlimit(resource: c_int, limit: *const Pair) c_int;
        fn die(_: c_int) callconv(.c) void {
            c._exit(73);
        }
    };
    const Rig = struct {
        root: []const u8,

        fn at(self: @This(), buf: *[256]u8, name: []const u8) [:0]const u8 {
            return std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ self.root, name }, 0) catch unreachable;
        }
        fn dir(self: @This(), name: []const u8) !void {
            var buf: [256]u8 = undefined;
            try t.expect(c.mkdir(self.at(&buf, name), 0o700) == 0);
        }
        fn put(self: @This(), name: []const u8, data: []const u8) !void {
            var buf: [256]u8 = undefined;
            try seedCopyFile(self.at(&buf, name), data);
        }
        fn has(self: @This(), name: []const u8, data: []const u8) bool {
            var buf: [256]u8 = undefined;
            var st: c.struct_stat = undefined;
            const path = self.at(&buf, name);
            if (!statOf(path, &st, false) or st.st_size != data.len) return false;
            var want: [Sha256.digest_length]u8 = undefined;
            Sha256.hash(data, &want, .{});
            return std.mem.eql(u8, &want, &(hashPrefix(path, data.len, null) orelse return false));
        }
        fn replace(self: @This(), src: []const u8, dst: []const u8) u8 {
            var bufs: [3][256]u8 = undefined;
            return runCopy(&.{ .allocator = t.allocator, .spec = .{ .src = self.at(&bufs[0], src), .dst = self.at(&bufs[1], dst), .dir_mode = "replace", .journal_dir = self.at(&bufs[2], "jobs"), .job_id = 9 } });
        }
    };
    const rig = Rig{ .root = td.path() };
    const big = try t.allocator.alloc(u8, 256 * 1024);
    defer t.allocator.free(big);
    @memset(big, 'n');
    for ([_][]const u8{ "jobs", "new", "old", "old/new" }) |name| try rig.dir(name);
    try rig.put("new/a", "fits");
    // A folder comes before the files, so this one is there when they fail.
    var locked_buf: [3][256]u8 = undefined;
    try rig.dir("new/locked");
    try rig.put("new/locked/a", "fits");
    const locked = [_][:0]const u8{
        rig.at(&locked_buf[0], "new/locked"), rig.at(&locked_buf[1], "old/locked"), rig.at(&locked_buf[2], "Trash/files/old.2/locked"),
    };
    try t.expect(c.chmod(locked[0], 0o500) == 0);
    defer for (locked) |path| {
        _ = c.chmod(path, 0o700);
    };
    try rig.put("new/big", big);
    try rig.put("old/mine", "kept");
    try rig.put("old/new/inner", "inner");

    // A full disk, then a helper killed half way.
    var jobs_buf: [256]u8 = undefined;
    const journal = Journal{ .dir = rig.at(&jobs_buf, "jobs"), .id = 9 };
    for ([_]bool{ false, true }) |killed| {
        const pid = c.fork();
        if (pid == 0) {
            _ = c.signal(c.SIGXFSZ, if (killed) &Limit.die else &platform.sigNoop);
            if (Limit.setrlimit(1, &.{ .cur = 96 * 1024, .max = 96 * 1024 }) != 0) c._exit(2);
            c._exit(rig.replace("new", "old"));
        }
        var status: c_int = 0;
        try t.expectEqual(pid, c.waitpid(pid, &status, 0));
        try t.expectEqual(@as(c_int, if (killed) 73 else 1), c.WEXITSTATUS(status));
        try t.expect(rig.has("old/mine", "kept") and rig.has("old/new/inner", "inner"));
        try t.expectEqual(@as(usize, @intFromBool(killed)), try countStages(td.path()));
        try t.expectEqual(killed, journal.staged());
    }

    // The same folder under two names is no replacement at all.
    var bufs: [2][256]u8 = undefined;
    try t.expect(c.symlink(td.pathZ(), rig.at(&bufs[0], "alias")) == 0);
    try t.expectEqual(@as(u8, 1), rig.replace("alias/old", "old"));
    try t.expect(rig.has("old/mine", "kept"));

    // The source may lie inside what it replaces.
    try t.expectEqual(@as(u8, 0), rig.replace("old/new", "old"));
    try t.expect(rig.has("old/inner", "inner") and !rig.has("old/mine", "kept"));
    try t.expect(rig.has("Trash/files/old/mine", "kept") and rig.has("Trash/files/old/new/inner", "inner"));
    try t.expectEqual(@as(u8, 0), rig.replace("new", "old"));
    try t.expect(rig.has("old/big", big) and rig.has("old/a", "fits") and !rig.has("old/inner", "inner"));
    try t.expectEqual(@as(usize, 0), try countStages(td.path()));
    try t.expect(!journal.staged());

    // A write-protected folder goes to the trash as it is. What the trash
    // refuses stays beside the new one, under a name to read.
    if (c.geteuid() != 0) {
        var trash_buf: [256]u8 = undefined;
        const files = rig.at(&trash_buf, "Trash/files");
        try rig.dir("small");
        try rig.put("small/a", "fits");
        for ([_]c.mode_t{ 0o700, 0o500, 0o500 }) |trash_mode| {
            try rig.dir("guarded");
            try rig.put("guarded/mine", "kept");
            var at_buf: [256]u8 = undefined;
            try t.expect(c.chmod(rig.at(&at_buf, "guarded"), 0o555) == 0 and c.chmod(files, trash_mode) == 0);
            defer _ = c.chmod(files, 0o700);
            fsjob.durable_state = .{ .defer_terminal = true };
            try t.expectEqual(@as(u8, 0), rig.replace("small", "guarded"));
            try t.expect(rig.has("guarded/a", "fits"));
            dropTree(rig.at(&at_buf, "guarded"));
        }
        var st: c.struct_stat = undefined;
        for ([_][]const u8{ "Trash/files/guarded", "guarded (old)", "guarded (old 2)" }) |name| {
            var at_buf: [256]u8 = undefined;
            const kept = rig.at(&at_buf, name);
            try t.expect(statOf(kept, &st, false) and st.st_mode & 0o7777 == 0o555);
        }
        try t.expect(rig.has("guarded (old 2)/mine", "kept"));
        // Its space can be freed there, and nowhere else by this.
        for ([_][]const u8{ "Trash/files/guarded", "guarded (old)", "guarded (old 2)" }, 0..) |name, i| {
            var at_buf: [256]u8 = undefined;
            const kept = rig.at(&at_buf, name);
            dropTree(kept);
            try t.expectEqual(i > 0, statOf(kept, &st, false));
            _ = c.chmod(kept, 0o700);
        }
        try t.expect(std.mem.indexOf(u8, fsjob.durable_state.terminal_event.slice(), "it is kept as guarded (old 2)") != null);
        try t.expect(!journal.staged());
    }

    // Killed on a filesystem that cannot swap names: the old folder was only
    // moved aside, and gets its name back.
    var stage_buf: [4096]u8 = undefined;
    const old = rig.at(&bufs[0], "old");
    const stage = stages.fresh(old, &stage_buf) orelse return error.NoStage;
    try t.expect(c.mkdir(stage, 0o700) == 0);
    var made: c.struct_stat = undefined;
    try t.expect(statOf(stage, &made, false));
    try journal.recordTree(old, stage, &made);
    var aside_buf: [4096]u8 = undefined;
    const aside = try stages.asideOf(stage, &aside_buf);
    try t.expect(c.rename(old, aside) == 0);
    var left_buf: [4096]u8 = undefined;
    try t.expectEqualStrings(stage, (try journal.settleTree(&left_buf, null)).?);
    try t.expect(rig.has("old/a", "fits"));

    // Somebody else has the name by then: the old folder is in the trash.
    try t.expect(c.rename(old, aside) == 0);
    try rig.dir("old");
    try rig.put("old/theirs", "newer");
    try t.expectEqualStrings(stage, (try journal.settleTree(&left_buf, null)).?);
    try t.expect(rig.has("old/theirs", "newer") and rig.has("Trash/files/old.2/a", "fits"));
    reclaimTree(journal);
    try t.expectEqual(@as(usize, 0), try countStages(td.path()));

    // The disk is away, or back with other numbers: the record waits.
    made.st_dev += 1;
    try journal.recordTree(rig.at(&bufs[1], "gone"), stage, &made);
    try t.expectError(error.DiskAway, journal.settleTree(&left_buf, null));
    try journal.cleanup();
    try t.expect(journal.staged());
    try t.expect(c.mkdir(stage, 0o700) == 0 and c.rename(old, try stages.asideOf(stage, &aside_buf)) == 0);
    try t.expectEqual(@as(?[:0]const u8, null), try journal.settleTree(&left_buf, null));
    try journal.cleanup();
    try t.expect(rig.has("gone/theirs", "newer") and !journal.staged());
}
