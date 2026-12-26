//! One sync of a whole disk in the place of two for each file: what a copy of many files spends its
//! time on otherwise. Nothing that was copied so counts before `flush` said yes.

const std = @import("std");
const c = @import("../../c.zig").c;
const platform = @import("../../util/platform.zig");
const nowMs = @import("../../util/clock.zig").nowMs;

/// A sync of the disk also waits for what others wrote: a few files are faster one by one.
pub const FROM_FILES = 20;
/// How much may be lost by a power cut, to be copied again.
const MAX_BYTES: u64 = 1 << 30;
const MAX_MS: i64 = 30_000;

pub const Settle = struct {
    /// Open since before the first write: `syncfs` reports the errors from then on.
    fd: c_int,
    dev: c.dev_t,
    done: u64 = 0,
    last_ms: i64,

    /// For what is written below the folder `path`. Null where the disk has no sync that can be trusted:
    /// each file needs its own then.
    pub fn begin(path: [*:0]const u8) ?Settle {
        const fd = c.open(path, c.O_RDONLY | c.O_CLOEXEC | c.O_DIRECTORY);
        if (fd < 0) return null;
        var st: c.struct_stat = undefined;
        if (platform.syncsWholeDisk(fd) and c.fstat(fd, &st) == 0) return .{ .fd = fd, .dev = st.st_dev, .last_ms = nowMs() };
        _ = c.close(fd);
        return null;
    }

    pub fn end(self: *Settle) void {
        _ = c.close(self.fd);
    }

    /// Everything written so far is on the disk.
    pub fn flush(self: *Settle, done: u64) bool {
        if (!platform.syncDisk(self.fd)) return false;
        self.done = done;
        self.last_ms = nowMs();
        return true;
    }

    /// `flush` once in a while, so that a copy which is broken off finds its beginning again.
    pub fn step(self: *Settle, done: u64) bool {
        if (done -| self.done < MAX_BYTES and nowMs() - self.last_ms < MAX_MS) return true;
        return self.flush(done);
    }
};

test "a disk that syncs as a whole says so, and a folder that is not there does not" {
    const t = std.testing;
    try t.expect(Settle.begin("/definitely/not/a/folder") == null);
    var td = @import("../../util/pathz.zig").TempDir.make("settle") orelse return error.SkipZigTest;
    defer td.remove();
    var disk = Settle.begin(td.pathZ()) orelse return error.SkipZigTest;
    defer disk.end();
    try t.expect(disk.step(1) and disk.done == 0);
    try t.expect(disk.step(MAX_BYTES) and disk.done == MAX_BYTES);
}
