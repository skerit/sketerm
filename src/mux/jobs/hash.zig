//! The hash job, plus the prefix hash a resumed copy verifies against.

const std = @import("std");
const c = @import("../../c.zig").c;
const pathz = @import("../../util/pathz.zig");
const platform = @import("../../util/platform.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
const fsjob = @import("../fsjob.zig");
const Job = fsjob.Job;
const Progress = fsjob.Progress;
const CHUNK = fsjob.CHUNK;

// ── hash ────────────────────────────────────────────────────────

pub fn hashPrefix(path: []const u8, limit: u64, progress: ?*Progress) ?[Sha256.digest_length]u8 {
    return hashFile(path, limit, .memory, progress) catch null;
}

/// `disk` is for a copy that was found instead of made: what is only in memory is no copy. `NotSynced` when the disk
/// refuses to have it.
pub fn hashFile(path: []const u8, limit: u64, from: enum { memory, disk }, progress: ?*Progress) error{ NotSynced, Unreadable }![Sha256.digest_length]u8 {
    var z: [4096]u8 = undefined;
    const p = pathz.pathZ(&z, path) catch return error.Unreadable;
    const fd = c.open(p, c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return error.Unreadable;
    defer _ = c.close(fd);
    if (from == .disk and !platform.readFromDisk(fd)) return error.NotSynced;
    var h = Sha256.init(.{});
    var buf: [CHUNK]u8 = undefined;
    var left = limit;
    while (left > 0) {
        const want: usize = @intCast(@min(left, buf.len));
        const n = c.read(fd, &buf, want);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) break;
        h.update(buf[0..@intCast(n)]);
        left -= @intCast(n);
        if (progress) |pr| if (!pr.add(@intCast(n))) return error.Unreadable;
    }
    if (left != 0) return error.Unreadable; // short file
    var out: [Sha256.digest_length]u8 = undefined;
    h.final(&out);
    return out;
}

pub fn runHash(job: *const Job) u8 {
    const spec = job.spec;
    var st: c.struct_stat = undefined;
    var z: [4096]u8 = undefined;
    const p = pathz.pathZ(&z, spec.src) catch return job.emitError("path too long");
    if (c.stat(p, &st) != 0) return job.emitErrno("stat");
    const size: u64 = if (st.st_size > 0) @intCast(st.st_size) else 0;
    var progress = Progress{ .total = size };
    const digest = hashFile(spec.src, size, if (spec.verify) .disk else .memory, &progress) catch |err| return job.emitErrno(if (err == error.NotSynced) "sync" else "read");
    var hex: [Sha256.digest_length * 2]u8 = undefined;
    for (digest, 0..) |b, i| {
        _ = std.fmt.bufPrint(hex[i * 2 ..][0..2], "{x:0>2}", .{b}) catch unreachable;
    }
    job.emit(.{ .ev = "done", .done = size, .total = size, .hash = hex[0..] });
    return 0;
}
