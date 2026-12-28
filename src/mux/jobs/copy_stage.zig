//! Private copy receipts keyed by job and destination, independent of tree walk order.

const std = @import("std");
const c = @import("../../c.zig").c;
const platform = @import("../../util/platform.zig");
const atomicwrite = @import("../../util/atomicwrite.zig");
const fsjournal = @import("../fsjournal.zig");
const putAway = @import("trash.zig").putAway;
const Away = @import("trash.zig").Away;
pub const marker = "user.sketerm.copy-owner";
/// How the hidden names of unfinished copies begin.
pub const prefix = ".sketerm-copy-";
const tree_receipt = "tree";
const max_record = 32 * 1024;

/// What to say about an old folder that the trash did not take.
pub const Kept = struct {
    buf: [600]u8 = undefined,
    len: usize = 0,

    pub fn set(self: *Kept, name: []const u8) void {
        self.len = (std.fmt.bufPrint(&self.buf, "the trash did not take the old folder: it is kept as {s}", .{name}) catch return).len;
    }

    pub fn text(self: *const Kept) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Journal = struct {
    dir: []const u8 = "",
    id: u64 = 0,
    /// A failed attempt leaves its stage for a later job to `inherit`.
    keep: bool = false,

    pub fn enabled(self: Journal) bool {
        return self.dir.len != 0 and self.id != 0;
    }

    pub fn lock(self: Journal) !?fsjournal.ControlLock {
        if (!self.enabled()) return null;
        return try fsjournal.tryLockControl(self.dir, self.id) orelse return error.CopyBusy;
    }

    fn directory(self: Journal, buf: []u8) ![:0]u8 {
        const root = try std.fmt.bufPrintSentinel(buf, "{s}/{d}.copy", .{ self.dir, self.id }, 0);
        var st: c.struct_stat = undefined;
        const rc = c.lstat(root, &st);
        if (rc == 0) {
            if (st.st_mode & c.S_IFMT != c.S_IFDIR) return error.InvalidReceiptDirectory;
        } else if (std.posix.errno(rc) != .NOENT) return error.StatReceipts;
        return root;
    }

    /// Whether an attempt of this job left stages behind.
    pub fn staged(self: Journal) bool {
        var buf: [4096]u8 = undefined;
        return self.enabled() and c.access(self.directory(&buf) catch return false, c.F_OK) == 0;
    }

    /// Take over the stages job `from` left. Receipts name no job, so moving
    /// their directory is the whole transfer; what they stage is verified
    /// against the source before use like this job's own. Best effort: a copy
    /// that inherits nothing starts from zero.
    pub fn inherit(self: Journal, from: u64) void {
        const old = Journal{ .dir = self.dir, .id = from };
        const guard = (old.lock() catch return) orelse return;
        defer guard.release();
        var from_buf: [4096]u8 = undefined;
        var to_buf: [4096]u8 = undefined;
        _ = c.rename(old.directory(&from_buf) catch return, self.directory(&to_buf) catch return);
    }

    /// Name the folder a Replace builds beside `dst`. The two swap names once
    /// it is whole, so the old one may be found under the stage's.
    pub fn recordTree(self: Journal, dst: []const u8, stage: [:0]const u8, st: *const c.struct_stat) !void {
        if (!self.enabled()) return;
        var buf: [4096]u8 = undefined;
        try self.write(try self.treePath(&buf), .{
            .dst = dst,
            .nonce = stage[stage.len - 32 ..],
            .dev = platform.devNumber(st.st_dev),
            .ino = @intCast(st.st_ino),
        });
    }

    pub fn forgetTree(self: Journal) void {
        var buf: [4096]u8 = undefined;
        if (self.enabled()) removeReceipt(self.treePath(&buf) catch return) catch {};
    }

    /// Settle what a killed Replace left beside its destination: an old folder
    /// that lost its name gets it back, or is put away once another has it. A
    /// half-built new one is returned, for the caller to delete since it can be
    /// large. The record stays until nothing of this is left, also while the
    /// disk is away. Caller holds the job control lock.
    ///
    /// The names hold 128 random bits, so what has one is from this Replace,
    /// also when its disk was mounted again and counts its files anew.
    pub fn settleTree(self: Journal, out: []u8, kept: ?*Kept) !?[:0]const u8 {
        if (!self.enabled()) return null;
        var buf: [4096]u8 = undefined;
        const p = try self.treePath(&buf);
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const receipt = try readReceipt(p, arena.allocator()) orelse return null;
        const dst = try arena.allocator().dupeSentinel(u8, receipt.dst, 0);
        const stage = try sibling(receipt.dst, receipt.nonce, out);
        var aside_buf: [4096]u8 = undefined;
        var name_buf: [512]u8 = undefined;
        const aside = try asideOf(stage, &aside_buf);
        if (try numbersOf(aside) != null) switch (platform.renameNoReplace(aside, dst)) {
            .ok => {},
            .exists => tell(kept, putAway(aside, dst, &name_buf) orelse return error.OldFolderKept),
            else => return error.OldFolderKept,
        };
        if (try numbersOf(stage)) |numbers| {
            if (receipt.made(numbers)) return stage;
            tell(kept, putAway(stage, dst, &name_buf) orelse return error.OldFolderKept);
        }
        if (try numbersOf(dst) == null) {
            const parent = try numbersOf(try arena.allocator().dupeSentinel(u8, std.fs.path.dirname(dst) orelse ".", 0));
            if (parent == null or parent.?.dev != receipt.dev) return error.DiskAway;
        }
        try removeReceipt(p);
        return null;
    }

    fn tell(kept: ?*Kept, away: Away) void {
        if (kept) |it| if (away == .beside) it.set(away.beside);
    }

    /// Whether what a killed attempt made is at `dst` already. Then it was
    /// killed after the last thing that counts, and `dst` is new.
    pub fn installed(self: Journal, dst: []const u8) bool {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        if (!self.enabled()) return false;
        for ([_]enum { tree, file, link }{ .tree, .file, .link }) |what| {
            var buf: [4096]u8 = undefined;
            const p = switch (what) {
                .tree => self.treePath(&buf),
                .file, .link => self.path(what == .link, dst, &buf),
            } catch continue;
            const receipt = (readReceipt(p, arena.allocator()) catch continue) orelse continue;
            if (!std.mem.eql(u8, receipt.dst, dst)) continue;
            var stage_buf: [4096]u8 = undefined;
            const z = arena.allocator().dupeSentinel(u8, dst, 0) catch continue;
            if (!receipt.made(numbersOf(z) catch continue)) continue;
            if (what == .file) unmark(z, sibling(dst, receipt.nonce, &stage_buf) catch continue, .{ .dev = receipt.dev, .ino = receipt.ino });
            return true;
        }
        return false;
    }

    fn treePath(self: Journal, buf: []u8) ![:0]u8 {
        const root = try self.directory(buf);
        const name = try std.fmt.bufPrintSentinel(buf[root.len..], "/" ++ tree_receipt, .{}, 0);
        return buf[0 .. root.len + name.len :0];
    }

    /// Forget a receipt directory that holds nothing, so `staged` means a stage.
    pub fn dropEmpty(self: Journal) void {
        var buf: [4096]u8 = undefined;
        if (self.enabled()) _ = c.rmdir(self.directory(&buf) catch return);
    }

    fn path(self: Journal, link: bool, dst: []const u8, buf: []u8) ![:0]u8 {
        const root = try self.directory(buf);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(dst, &digest, .{});
        const name = try std.fmt.bufPrintSentinel(buf[root.len..], "/{s}", .{if (link) "link" else &std.fmt.bytesToHex(digest, .lower)}, 0);
        return buf[0 .. root.len + name.len :0];
    }

    pub fn forget(self: Journal, link: bool, dst: []const u8) !void {
        if (!self.enabled()) return;
        var buf: [4096]u8 = undefined;
        try removeReceipt(try self.path(link, dst, &buf));
    }

    fn removeReceipt(p: [:0]const u8) !void {
        const rc = c.unlink(p);
        if (rc != 0 and std.posix.errno(rc) != .NOENT) return error.RemoveReceipt;
    }

    /// Caller holds the job control lock, including after SIGKILL.
    pub fn cleanup(self: Journal) !void {
        if (!self.enabled()) return;
        var dir_buf: [4096]u8 = undefined;
        const root = try self.directory(&dir_buf);
        const dir = c.opendir(root) orelse {
            if (std.posix.errno(@as(c_int, -1)) == .NOENT) return;
            return error.OpenReceipts;
        };
        defer _ = c.closedir(dir);
        while (c.readdir(dir)) |entry| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.*.d_name)));
            if (std.mem.eql(u8, name, tree_receipt)) {
                // What it names outlives this job, and so does the record then.
                var tree_buf: [4096]u8 = undefined;
                _ = self.settleTree(&tree_buf, null) catch null;
                continue;
            }
            const link = std.mem.eql(u8, name, "link");
            if (!link and name.len != 64) continue;
            var buf: [4096]u8 = undefined;
            const p = try std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ root, name }, 0);
            var stage_buf: [4096]u8 = undefined;
            _ = try self.resolve(p, link, null, &stage_buf);
        }
        const rc = c.rmdir(root);
        if (rc != 0 and std.posix.errno(rc) != .NOTEMPTY) return error.RemoveReceipts;
    }

    pub fn record(self: Journal, link: bool, dst: []const u8, stage: [:0]const u8, st: *const c.struct_stat, mark: bool) !void {
        if (!self.enabled()) return;
        const nonce = stage[stage.len - 32 ..];
        const receipt = Receipt{
            .dst = dst,
            .nonce = nonce,
            .dev = platform.devNumber(st.st_dev),
            .ino = @intCast(st.st_ino),
            .marked = mark and platform.lsetxattr(stage, marker, nonce),
        };
        var buf: [4096]u8 = undefined;
        try self.write(try self.path(link, dst, &buf), receipt);
    }

    fn write(self: Journal, p: [:0]const u8, receipt: Receipt) !void {
        var bytes: [max_record]u8 = undefined;
        var writer = std.Io.Writer.fixed(&bytes);
        try std.json.Stringify.value(receipt, .{}, &writer);
        var buf: [4096]u8 = undefined;
        const rc = c.mkdir(try self.directory(&buf), 0o700);
        if (rc != 0 and std.posix.errno(rc) != .EXIST) return error.CreateReceipts;
        // Not durable: power loss can only orphan an unsynced stage, and two
        // extra fsyncs per file doubled the cost of small-file tree copies.
        try atomicwrite.writeCacheFile(p, writer.buffered(), 0o600);
    }

    /// Never adopt or remove a name that no longer identifies our stage.
    pub fn recover(self: Journal, link: bool, dst: []const u8, allow_resume: bool, out: []u8) !?Owned {
        if (!self.enabled()) return null;
        var buf: [4096]u8 = undefined;
        return self.resolve(try self.path(link, dst, &buf), link, if (allow_resume) dst else null, out);
    }

    fn resolve(self: Journal, p: [:0]const u8, link: bool, dst: ?[]const u8, out: []u8) !?Owned {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const receipt = try readReceipt(p, arena.allocator()) orelse return null;
        var expected: [4096]u8 = undefined;
        if (!std.mem.eql(u8, p, try self.path(link, receipt.dst, &expected))) return error.InvalidReceipt;
        const stage = try sibling(receipt.dst, receipt.nonce, out);
        var st: c.struct_stat = undefined;
        const rc = c.lstat(stage, &st);
        if (rc != 0) {
            if (std.posix.errno(rc) != .NOENT) return error.StatStage;
        } else if (receipt.owns(stage, &st, link)) {
            if (dst) |wanted| {
                if (!std.mem.eql(u8, receipt.dst, wanted)) return error.InvalidReceipt;
                return .{ .path = stage, .st = st };
            }
            if (c.unlink(stage) != 0) return error.RemoveStage;
        }
        try removeReceipt(p);
        return null;
    }
};

fn readReceipt(p: [:0]const u8, arena: std.mem.Allocator) !?Receipt {
    const fd = c.open(p, c.O_RDONLY | c.O_NOFOLLOW | c.O_NONBLOCK | c.O_CLOEXEC);
    if (fd < 0) {
        if (std.posix.errno(fd) == .NOENT) return null;
        return error.OpenReceipt;
    }
    defer _ = c.close(fd);
    const bytes = try arena.alloc(u8, max_record);
    const n = c.read(fd, bytes.ptr, bytes.len);
    if (n <= 0 or n == bytes.len) return error.ReadReceipt;
    const receipt = try std.json.parseFromSliceLeaky(Receipt, arena, bytes[0..@intCast(n)], .{});
    if (receipt.nonce.len != 32 or std.mem.indexOfScalar(u8, receipt.dst, 0) != null) return error.InvalidReceipt;
    for (receipt.nonce) |b| if (!std.ascii.isHex(b)) return error.InvalidReceipt;
    return receipt;
}

/// What tells one file or folder from another while its disk stays mounted.
pub const Numbers = struct { dev: u64, ino: u64 };

/// Null when nothing is there; what cannot be looked at is an error.
fn numbersOf(p: [*:0]const u8) !?Numbers {
    var st: c.struct_stat = undefined;
    const rc = c.lstat(p, &st);
    if (rc == 0) return .{ .dev = platform.devNumber(st.st_dev), .ino = @intCast(st.st_ino) };
    return switch (std.posix.errno(rc)) {
        .NOENT, .NOTDIR => null,
        else => error.StatStage,
    };
}

const Receipt = struct {
    dst: []const u8,
    nonce: []const u8,
    dev: u64,
    ino: u64,
    marked: bool = false,

    fn made(self: Receipt, numbers: ?Numbers) bool {
        return std.meta.eql(numbers, Numbers{ .dev = self.dev, .ino = self.ino });
    }

    fn owns(self: Receipt, path: [:0]const u8, st: *const c.struct_stat, link: bool) bool {
        const kind: c_uint = if (link) c.S_IFLNK else c.S_IFREG;
        if (st.st_mode & c.S_IFMT != kind or platform.devNumber(st.st_dev) != self.dev or st.st_ino != self.ino or st.st_nlink != 1) return false;
        // Where supported, reject even immediate reuse of a deleted inode.
        if (!self.marked) return true;
        var value: [32]u8 = undefined;
        return platform.lgetxattr(path, marker, &value) == value.len and std.mem.eql(u8, &value, self.nonce);
    }
};

pub const Owned = struct { path: [:0]const u8, st: c.struct_stat };

fn sibling(dst: []const u8, nonce: []const u8, buf: []u8) ![:0]const u8 {
    const parent = std.fs.path.dirname(dst) orelse ".";
    return std.fmt.bufPrintSentinel(buf, "{s}/" ++ prefix ++ "{s}", .{ if (std.mem.eql(u8, parent, "/")) "" else parent, nonce }, 0);
}

/// Where a Replace keeps the old folder on a filesystem that cannot swap names.
pub fn asideOf(stage: []const u8, buf: []u8) ![:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}-old", .{stage}, 0);
}

pub fn fresh(dst: []const u8, buf: []u8) ?[:0]const u8 {
    var nonce: u128 = undefined;
    if (c.getentropy(&nonce, @sizeOf(u128)) != 0) return null;
    var hex: [32]u8 = undefined;
    return sibling(dst, std.fmt.bufPrint(&hex, "{x:0>32}", .{nonce}) catch unreachable, buf) catch null;
}

/// Keep the ownership marker until rename so SIGKILL never strands a full stage.
pub fn unmark(dst: [*:0]const u8, stage: [:0]const u8, owned: Numbers) void {
    var value: [32]u8 = undefined;
    if (std.meta.eql(numbersOf(dst) catch null, owned) and
        platform.lgetxattr(dst, marker, &value) == value.len and std.mem.eql(u8, &value, stage[stage.len - 32 ..]))
        platform.lremovexattr(dst, marker);
}
