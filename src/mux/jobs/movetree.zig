//! A folder moved into one that is there already, on one disk of this computer: name by name, so
//! nothing is copied. What cannot be moved so stays where it is, for the copy to deal with.

const std = @import("std");
const c = @import("../../c.zig").c;
const pathz = @import("../../util/pathz.zig");
const platform = @import("../../util/platform.zig");
const mounts = @import("../../util/mounts.zig");
const fsserve = @import("../fsserve.zig");
const CHUNK = @import("../fsjob.zig").CHUNK;
const common = @import("common.zig");
const statOf = common.statOf;

/// Folders by device and number.
pub const Folders = std.AutoHashMapUnmanaged([2]u64, void);

pub const Outcome = enum {
    /// Everything is in the target and the source folder is empty, but still there.
    moved,
    /// Something is left in the source, maybe everything.
    rest,
    canceled,
    /// `fail` said why. What was moved until then stays moved.
    failed,
};

fn kind(st: *const c.struct_stat) c_uint {
    return @as(c_uint, st.st_mode) & c.S_IFMT;
}

fn numbers(st: *const c.struct_stat) [2]u64 {
    return .{ platform.devNumber(st.st_dev), @intCast(st.st_ino) };
}

/// Move what is in `src` into `dst`. Of two files with one name and the same content the one in the target
/// stays; any other file, or link, is replaced by the one from the source.
/// `own` has every folder of the source. `owner` has `canceled()`, `joinTags(src, dst) bool`,
/// `moved(src)` for each entry that is gone from the source, `fail(fmt, args)`, and `refused(path)` for a file that the
/// disk refused to sync: nothing more is moved then.
pub fn into(allocator: std.mem.Allocator, owner: anytype, own: *const Folders, src: []const u8, dst: []const u8) Outcome {
    var z: [2][4096]u8 = undefined;
    const s = pathz.pathZ(&z[0], src) catch return .rest;
    const d = pathz.pathZ(&z[1], dst) catch return .rest;
    // On any other a power cut could leave a file under neither name.
    if (platform.diskAt(s).kind != .journaled or platform.diskAt(d).kind != .journaled) return .rest;
    var buf: [4096]u8 = undefined;
    if (mounts.within(s, &buf) != null or mounts.within(d, &buf) != null) return .rest;
    var mover = Mover(@TypeOf(owner)){ .allocator = allocator, .owner = owner, .own = own };
    switch (mover.look(src, dst)) {
        .fits => {},
        .not => return .rest,
        .failed => return .failed,
    }
    const all = mover.merge(src, dst) catch |err| return switch (err) {
        error.Canceled => .canceled,
        error.Failed => .failed,
    };
    return if (all) .moved else .rest;
}

fn Mover(comptime Owner: type) type {
    return struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        owner: Owner,
        own: *const Folders,

        /// Before anything moves: whether the folders that both sides have are two folders of one disk, and
        /// no folder would have to give way to something else.
        fn look(self: *Self, src: []const u8, dst: []const u8) enum { fits, not, failed } {
            var from: c.struct_stat = undefined;
            var to: c.struct_stat = undefined;
            if (!statOf(src, &from, false) or !statOf(dst, &to, false)) return .not;
            if (kind(&from) != c.S_IFDIR or kind(&to) != c.S_IFDIR or from.st_dev != to.st_dev or
                self.own.contains(numbers(&to))) return .not;
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            for (names(arena.allocator(), src) orelse return .not) |name| {
                var buf: [2][4096]u8 = undefined;
                const sp = join(&buf[0], src, name) orelse return .not;
                const dp = join(&buf[1], dst, name) orelse return .not;
                if (!statOf(dp, &to, false)) {
                    if (std.posix.errno(@as(c_int, -1)) == .NOENT) continue;
                    return .not;
                }
                if (!statOf(sp, &from, false)) return .not;
                const dir = kind(&from) == c.S_IFDIR;
                if (dir != (kind(&to) == c.S_IFDIR)) {
                    self.owner.fail("{s} is a folder on one side only, nothing was moved", .{name});
                    return .failed;
                }
                if (!dir) continue;
                const below = self.look(sp, dp);
                if (below != .fits) return below;
            }
            return .fits;
        }

        /// Returns whether `src` is empty now.
        fn merge(self: *Self, src: []const u8, dst: []const u8) error{ Canceled, Failed }!bool {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            // A disk that ignores case gives two names one place, and the second would replace the first.
            var placed: std.AutoHashMapUnmanaged([2]u64, []const u8) = .empty;
            var all = true;
            for (names(arena.allocator(), src) orelse return false) |name| {
                if (self.owner.canceled()) return error.Canceled;
                var buf: [2][4096]u8 = undefined;
                const sp = join(&buf[0], src, name) orelse return false;
                const dp = join(&buf[1], dst, name) orelse return false;
                var here: c.struct_stat = undefined;
                var there: c.struct_stat = undefined;
                if (!statOf(sp, &here, false)) continue;
                var moved: ?bool = switch (platform.renameNoReplace(sp, dp)) {
                    .ok => true,
                    .exists => null,
                    else => false,
                };
                if (moved == null) {
                    if (!statOf(dp, &there, false)) {
                        all = false;
                        continue;
                    }
                    const dir = kind(&there) == c.S_IFDIR;
                    if (if (dir or there.st_nlink == 1) placed.get(numbers(&there)) else null) |other| {
                        self.owner.fail("{s} and {s} are the same name on that disk, nothing more was moved", .{ other, name });
                        return error.Failed;
                    }
                    if (dir and kind(&here) == c.S_IFDIR) {
                        if (!self.owner.joinTags(sp, dp)) return error.Failed;
                        if (!try self.merge(sp, dp) or c.rmdir(sp) != 0) all = false;
                        continue;
                    }
                    if (!dir and kind(&here) != c.S_IFDIR) switch (try self.settle(sp, dp, &here, &there)) {
                        .replaced => moved = true,
                        .was_there => {
                            moved = true;
                            here = there;
                        },
                        .left => {},
                    };
                }
                if (!(moved orelse false)) {
                    all = false;
                    continue;
                }
                self.owner.moved(sp);
                placed.put(arena.allocator(), numbers(&here), name) catch return error.Failed;
            }
            return all;
        }

        const Settled = enum { replaced, was_there, left };

        /// Both sides have a file, or a link, of this name.
        fn settle(self: *Self, sp: [:0]const u8, dp: [:0]const u8, here: *const c.struct_stat, there: *const c.struct_stat) error{ Canceled, Failed }!Settled {
            const file = kind(here) == c.S_IFREG;
            const one = std.meta.eql(numbers(here), numbers(there));
            const same = one or if (kind(here) != kind(there)) false else if (file) try self.sameContent(sp, dp, here, there) else sameTarget(sp, dp);
            if (same) {
                if (!self.owner.joinTags(sp, dp)) return error.Failed;
                if (file and !try self.flush(dp)) return .left;
                var now: [2]c.struct_stat = undefined;
                if (!statOf(sp, &now[0], false) or !statOf(dp, &now[1], false)) return .left;
                if (!sameVersion(here, &now[0]) or !sameVersion(there, &now[1])) return .left;
                return if (c.unlink(sp) == 0) .was_there else .left;
            }
            // Else a power cut could leave neither the old text nor the new one.
            if (file and !try self.flush(sp)) return .left;
            return if (c.rename(sp, dp) == 0) .replaced else .left;
        }

        fn sameContent(self: *Self, sp: [:0]const u8, dp: [:0]const u8, here: *const c.struct_stat, there: *const c.struct_stat) error{ Canceled, Failed }!bool {
            if (here.st_size != there.st_size) return false;
            const a = openFile(sp, here) orelse return false;
            defer _ = c.close(a);
            const b = openFile(dp, there) orelse return false;
            defer _ = c.close(b);
            if (!platform.readFromDisk(b)) return self.refused(dp);
            var bufs: [2][CHUNK]u8 = undefined;
            var at: u64 = 0;
            while (at < here.st_size) {
                if (self.owner.canceled()) return error.Canceled;
                const want: usize = @intCast(@min(CHUNK, @as(u64, @intCast(here.st_size)) - at));
                if (!readAt(a, bufs[0][0..want], at) or !readAt(b, bufs[1][0..want], at)) return false;
                if (!std.mem.eql(u8, bufs[0][0..want], bufs[1][0..want])) return false;
                at += want;
            }
            var end: c.struct_stat = undefined;
            return c.fstat(a, &end) == 0 and sameVersion(here, &end) and fsserve.ctimeNs(here) == fsserve.ctimeNs(&end);
        }

        fn flush(self: *Self, path: [:0]const u8) error{Failed}!bool {
            const fd = c.open(path, c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW | c.O_NONBLOCK);
            if (fd < 0) return false;
            defer _ = c.close(fd);
            return if (c.fsync(fd) == 0) true else self.refused(path);
        }

        fn refused(self: *Self, path: []const u8) error{Failed} {
            self.owner.refused(path);
            return error.Failed;
        }
    };
}

fn join(buf: []u8, dir: []const u8, name: []const u8) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ if (dir.len == 1) "" else dir, name }, 0) catch null;
}

fn names(arena: std.mem.Allocator, dir: []const u8) ?[]const []const u8 {
    var why: []const u8 = "";
    const got = fsserve.readNames(arena, dir, std.math.maxInt(usize), .any, &why) catch return null;
    return if (got.truncated) null else got.names;
}

fn sameVersion(a: *const c.struct_stat, b: *const c.struct_stat) bool {
    return std.meta.eql(numbers(a), numbers(b)) and a.st_size == b.st_size and fsserve.mtimeNs(a) == fsserve.mtimeNs(b);
}

fn openFile(path: [:0]const u8, st: *const c.struct_stat) ?c_int {
    const fd = c.open(path, c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW | c.O_NONBLOCK);
    if (fd < 0) return null;
    var got: c.struct_stat = undefined;
    if (c.fstat(fd, &got) == 0 and sameVersion(st, &got)) return fd;
    _ = c.close(fd);
    return null;
}

fn readAt(fd: c_int, buf: []u8, at: u64) bool {
    var len: usize = 0;
    while (len < buf.len) {
        const n = c.pread(fd, buf[len..].ptr, buf.len - len, @intCast(at + len));
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) return false;
        len += @intCast(n);
    }
    return true;
}

fn sameTarget(a: [:0]const u8, b: [:0]const u8) bool {
    var bufs: [2][4096]u8 = undefined;
    const n = c.readlink(a, &bufs[0], bufs[0].len);
    const m = c.readlink(b, &bufs[1], bufs[1].len);
    return n > 0 and n == m and std.mem.eql(u8, bufs[0][0..@intCast(n)], bufs[1][0..@intCast(n)]);
}

test "a cancel leaves every entry on one side, and a folder that may not change is left to the copy" {
    const t = std.testing;
    var td = pathz.TempDir.make("movetree") orelse return error.SkipZigTest;
    defer td.remove();
    const Fake = struct {
        steps: u32,
        gone: u32 = 0,
        pub fn canceled(self: *@This()) bool {
            self.steps -|= 1;
            return self.steps == 0;
        }
        pub fn joinTags(_: *@This(), _: []const u8, _: []const u8) bool {
            return true;
        }
        pub fn moved(self: *@This(), _: []const u8) void {
            self.gone += 1;
        }
        pub fn fail(_: *@This(), comptime _: []const u8, _: anytype) void {}
        pub fn refused(_: *@This(), _: []const u8) void {}
    };
    var buf: [2][4096]u8 = undefined;
    const src = join(&buf[0], td.path(), "src").?;
    const dst = join(&buf[1], td.path(), "dst").?;
    const make = struct {
        fn file(dir: []const u8, name: []const u8) !void {
            var b: [4096]u8 = undefined;
            const fd = c.open(join(&b, dir, name).?, c.O_CREAT | c.O_WRONLY, @as(c_uint, 0o600));
            try t.expect(fd >= 0);
            defer _ = c.close(fd);
            try t.expect(c.write(fd, name.ptr, name.len) == name.len);
        }
        fn has(dir: []const u8, name: []const u8) bool {
            var st: c.struct_stat = undefined;
            var b: [4096]u8 = undefined;
            return statOf(join(&b, dir, name).?, &st, false) and st.st_size == name.len;
        }
    };
    var sub: [2][4096]u8 = undefined;
    const locked = join(&sub[0], src, "both").?;
    for ([_][:0]const u8{ src, dst, locked, join(&sub[1], dst, "both").? }) |dir| try t.expect(c.mkdir(dir, 0o700) == 0);
    for ([_][]const u8{ "a", "b", "c", "d" }) |name| try make.file(src, name);
    for ([_][]const u8{ "b", "c" }) |name| try make.file(dst, name);
    try make.file(locked, "inside");
    const none: Folders = .empty;
    if (platform.diskAt(src).kind != .journaled) return error.SkipZigTest;

    var fake = Fake{ .steps = 3 };
    try t.expectEqual(Outcome.canceled, into(t.allocator, &fake, &none, src, dst));
    try t.expect(fake.gone > 0);
    for ([_][]const u8{ "a", "b", "c", "d" }) |name| try t.expect(make.has(src, name) or make.has(dst, name));

    if (c.geteuid() == 0) return;
    try t.expect(c.chmod(locked, 0o500) == 0);
    fake.steps = 1000;
    const left = into(t.allocator, &fake, &none, src, dst);
    try t.expect(c.chmod(locked, 0o700) == 0);
    try t.expectEqual(Outcome.rest, left);
    try t.expect(make.has(locked, "inside"));
    for ([_][]const u8{ "a", "b", "c", "d" }) |name| try t.expect(make.has(dst, name) and !make.has(src, name));
    try t.expectEqual(Outcome.moved, into(t.allocator, &fake, &none, src, dst));
}
