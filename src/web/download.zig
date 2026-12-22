//! Download presentation policy shared by browser clients. Values are CEF's
//! download interrupt reasons, carried as integers so this stays CEF-free.
const std = @import("std");
const c = @import("cbindings");
const pathz = @import("../util/pathz.zig");
const platform = @import("../util/platform.zig");

pub fn failureReason(code: i32) []const u8 {
    return switch (code) {
        1 => "Could not write the file. Check the destination and retry.",
        2 => "Permission denied. Choose a writable destination.",
        3 => "The destination is out of disk space. Free space, then retry.",
        5 => "The file name is too long. Choose a shorter name.",
        6 => "The file is too large for the destination filesystem.",
        7, 11, 12 => "The browser blocked this download after a safety check.",
        10 => "A temporary file error interrupted the download. Retry to start again.",
        13, 14 => "The downloaded file is incomplete or failed verification. Retry to start again.",
        15 => "The download source and destination are the same file.",
        20, 21, 22, 23 => "The network connection was interrupted. Reconnect, then retry.",
        24 => "The browser could not make this request. Try the page's download link again.",
        30, 31, 33, 37 => "The server could not deliver the file. Retry or use the page's download link.",
        34, 36 => "The server refused access. Sign in on the page, then try its download link again.",
        35 => "The server's certificate could not be verified. Open the page to inspect the error.",
        38 => "The server content changed during download. Retry to start again.",
        40 => "The download was canceled.",
        41 => "The browser stopped before the download finished. Reload the page and retry.",
        else => "The download was interrupted. Retry to start again, or use the page's download link.",
    };
}

/// The leaf a page-suggested download name may become.
///
/// The suggestion reaching a client is engine-derived, hence
/// page-controlled, and the auto-accept path JOINS it to a directory —
/// so a separator in it picks the destination instead of the user.
/// Both separators are stripped: a name is never a path here, whichever
/// platform's shape it arrived in. "download" when nothing is left.
pub fn safeName(name: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, name, 0) != null) return "download";
    var s = name;
    while (s.len != 0 and (s[s.len - 1] == '/' or s[s.len - 1] == '\\')) s = s[0 .. s.len - 1];
    if (std.mem.lastIndexOfAny(u8, s, "/\\")) |i| s = s[i + 1 ..];
    if (s.len == 0 or std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return "download";
    return s;
}

/// Fill `buf` with `<dir>/<name>`, or with " (n)" before the extension for the first n below `tries` whose path is free, so a download never overwrites a file the user already has.
pub fn uniquePath(buf: []u8, dir: []const u8, name: []const u8, tries: u32) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, name, 0) != null) return null;
    const dot = blk: {
        const at = std.mem.lastIndexOfScalar(u8, name, '.') orelse break :blk name.len;
        break :blk if (at == 0) name.len else at;
    };
    var n: u32 = 0;
    while (n < tries) : (n += 1) {
        const candidate = if (n == 0)
            std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, name }) catch return null
        else
            std.fmt.bufPrint(buf, "{s}/{s} ({d}){s}", .{ dir, name[0..dot], n, name[dot..] }) catch return null;
        var z: [4096]u8 = undefined;
        const zp = pathz.pathZ(&z, candidate) catch return null;
        var st: c.struct_stat = undefined;
        const rc = c.lstat(zp, &st);
        if (rc != 0) return if (std.posix.errno(rc) == .NOENT) candidate else null;
    }
    return null;
}

/// The next free name for an auto-accepted delivery of `name` when `wanted` has been taken; null when it has not.
pub fn nextFree(buf: []u8, wanted: []const u8, name: []const u8) ?[]const u8 {
    const dir = std.fs.path.dirname(wanted) orelse return null;
    var z: [4096]u8 = undefined;
    const wanted_z = pathz.pathZ(&z, wanted) catch return null;
    var st: c.struct_stat = undefined;
    if (c.lstat(wanted_z, &st) != 0) return null;
    return uniquePath(buf, dir, name, 100);
}

fn sameInode(fd: c_int, path: [*:0]const u8, named: *c.struct_stat) bool {
    var held: c.struct_stat = undefined;
    return fd >= 0 and c.fstat(fd, &held) == 0 and c.lstat(path, named) == 0 and
        named.st_dev == held.st_dev and named.st_ino == held.st_ino;
}

/// Keep the inode alive across retries so even unlink plus inode reuse cannot fool a path check.
const StagePin = struct {
    fd: c_int = -1,
    completed_size: ?u64 = null,

    fn close(self: *StagePin) void {
        if (self.fd >= 0) _ = c.close(self.fd);
        self.* = .{};
    }

    fn sameFile(self: *const StagePin, path: [*:0]const u8, size: ?u64) bool {
        var named: c.struct_stat = undefined;
        return sameInode(self.fd, path, &named) and named.st_mode & c.S_IFMT == c.S_IFREG and
            (size == null or named.st_size == size.?);
    }

    fn matches(self: *const StagePin, path: [*:0]const u8) bool {
        return self.sameFile(path, self.completed_size);
    }

    /// Bind once at completion, never again on retry.
    fn complete(self: *StagePin, path: [*:0]const u8, received: u64) bool {
        if (self.completed_size == null) {
            const fd = c.open(path, c.O_RDONLY | c.O_NOFOLLOW | c.O_NONBLOCK | c.O_CLOEXEC);
            if (fd < 0) return false;
            self.close();
            self.fd = fd;
            self.completed_size = received;
        }
        return self.completed_size == received and self.matches(path);
    }
};

/// Where the engine writes one download: a file in a directory only this stage made, owned with the proof of both.
///
/// Chromium names, renames and abandons files by rules of its own: an existing target makes it write
/// "name (1)" beside it and gives that target's mode to the finished file, and an interruption leaves a
/// partial file it could resume. So it is told a name that does not exist, in a directory of its own, and
/// until the file is complete whatever is in there is ours to remove. Afterwards only that inode is.
pub const Stage = struct {
    path: ?[:0]u8 = null,
    /// The directory; -1 once the file left it.
    dir: c_int = -1,
    pin: StagePin = .{},

    const leaf = "/data";
    /// What `settle` ends the name of the file it leaves with.
    const settled_ext = ".data";

    /// Make a fresh directory `<prefix>-XXXXXX` for the engine to write `path` in.
    pub fn begin(self: *Stage, a: std.mem.Allocator, prefix: []const u8) !void {
        const tmp = try std.fmt.allocPrintSentinel(a, "{s}-XXXXXX" ++ leaf, .{prefix}, 0);
        errdefer a.free(tmp);
        const cut = tmp.len - leaf.len;
        tmp[cut] = 0;
        if (c.mkdtemp(tmp.ptr) == null) return error.CreateFailed;
        const fd = c.open(tmp.ptr, c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC);
        if (fd < 0) {
            _ = c.rmdir(tmp.ptr);
            return error.CreateFailed;
        }
        tmp[cut] = '/';
        self.dir = fd;
        self.path = tmp;
    }

    /// `begin` in the directory of `destination`, so `publish` is a rename.
    pub fn beginBeside(self: *Stage, a: std.mem.Allocator, destination: []const u8) !void {
        const dir = std.fs.path.dirname(destination) orelse return error.BadDestination;
        const prefix = try std.fmt.allocPrint(a, "{s}/.sketerm-download", .{dir});
        defer a.free(prefix);
        try self.begin(a, prefix);
    }

    /// The engine finished: a file of `received` bytes is at `path`, and from here on it is the one we own.
    pub fn complete(self: *Stage, received: u64) bool {
        const p = self.path orelse return false;
        return self.pin.complete(p.ptr, received);
    }

    pub fn matches(self: *const Stage) bool {
        const p = self.path orelse return false;
        return self.pin.matches(p.ptr);
    }

    /// `complete`, then move the file out beside its directory, so whoever consumes it leaves nothing behind
    /// even after this stage is gone. `mode` replaces the file's own.
    pub fn settle(self: *Stage, a: std.mem.Allocator, received: u64, mode: ?c.mode_t) !void {
        const p = self.path orelse return error.MissingStage;
        if (!self.complete(received)) return error.Incomplete;
        if (self.dir < 0) return;
        if (mode) |m| if (c.fchmod(self.pin.fd, m) != 0) return error.PublishFailed;
        const out = try std.fmt.allocPrintSentinel(a, "{s}" ++ settled_ext, .{p[0 .. p.len - leaf.len]}, 0);
        errdefer a.free(out);
        if (platform.renameNoReplace(p.ptr, out.ptr) != .ok) return error.PublishFailed;
        self.dropDir(true);
        a.free(p);
        self.path = out;
    }

    fn dropDir(self: *Stage, finished: bool) void {
        const p = self.path orelse return;
        if (self.dir < 0) return;
        const cut = p.len - leaf.len;
        p[cut] = 0;
        var named: c.struct_stat = undefined;
        if (sameInode(self.dir, p.ptr, &named)) {
            if (finished) _ = c.rmdir(p.ptr) else pathz.removeTree(p[0..cut]);
        }
        p[cut] = '/';
        _ = c.close(self.dir);
        self.dir = -1;
    }

    /// Let go of the file and leave it where it is.
    pub fn release(self: *Stage, a: std.mem.Allocator) void {
        self.pin.close();
        if (self.dir >= 0) _ = c.close(self.dir);
        self.dir = -1;
        if (self.path) |p| a.free(p);
        self.path = null;
    }

    pub fn discard(self: *Stage, a: std.mem.Allocator) void {
        const p = self.path orelse return;
        const finished = self.pin.fd >= 0;
        if (self.pin.sameFile(p.ptr, null)) _ = c.unlink(p.ptr);
        self.dropDir(finished);
        self.release(a);
    }

    /// Move the completed file to the first free `name` beside the stage; the name chosen at offer time is not a reservation.
    pub fn publish(self: *Stage, a: std.mem.Allocator, name: []const u8, received: u64) ![]u8 {
        const tmp = self.path orelse return error.MissingStage;
        if (!self.complete(received)) return error.Incomplete;
        const own = std.fs.path.dirname(tmp) orelse return error.BadDestination;
        const dir = std.fs.path.dirname(own) orelse return error.BadDestination;
        var buf: [4096]u8 = undefined;
        var z: [4096]u8 = undefined;
        for (0..100) |_| {
            const target = uniquePath(&buf, dir, name, 100) orelse return error.NoDestination;
            const target_z = try pathz.pathZ(&z, target);
            const owned = try a.dupe(u8, target);
            if (!self.matches()) {
                a.free(owned);
                return error.Incomplete;
            }
            switch (platform.renameNoReplace(tmp.ptr, target_z)) {
                .ok => {
                    self.dropDir(true);
                    self.release(a);
                    return owned;
                },
                .exists => a.free(owned),
                else => {
                    a.free(owned);
                    return error.PublishFailed;
                },
            }
        }
        return error.NoDestination;
    }
};

/// What a helper names its stages by.
pub const HELPER_STAGE = "sketerm-webdl";

/// Whether `path`, reported by a helper, is a finished stage of its own
/// (`Stage.settle`): the one file we may delete there on its word.
pub fn isHelperStage(path: []const u8) bool {
    const name = std.fs.path.basename(path);
    return path.len > 0 and path[0] == '/' and std.mem.startsWith(u8, name, HELPER_STAGE ++ "-") and
        std.mem.endsWith(u8, name, Stage.settled_ext);
}

test "only a helper's finished stage counts as one" {
    const a = std.testing.allocator;
    const td = pathz.TempDir.make("dl-helper-stage") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [512]u8 = undefined;
    var stage: Stage = .{};
    defer stage.discard(a);
    try stage.begin(a, try std.fmt.bufPrint(&buf, "{s}/" ++ HELPER_STAGE, .{td.path()}));
    try std.testing.expect(!isHelperStage(stage.path.?));
    const file = c.fopen(stage.path.?.ptr, "wb") orelse return error.CreateFailed;
    _ = c.fclose(file);
    try stage.settle(a, 0, null);
    try std.testing.expect(isHelperStage(stage.path.?));
    for ([_][]const u8{ "", "/home/u/notes.data", "sketerm-webdl-abc.data", "/tmp/sketerm-webdl-abc/x", "/tmp/sketerm-webdl-abc" }) |other|
        try std.testing.expect(!isHelperStage(other));
}

pub const Retry = enum { unavailable, download, delivery };

pub fn retryAction(downloaded: bool, has_url: bool, can_start: bool) Retry {
    if (downloaded) return .delivery;
    return if (has_url and can_start) .download else .unavailable;
}

test "a suggested download name cannot escape the directory it is joined to" {
    const t = std.testing;
    // The engine's suggested name is derived from page-controlled data
    // (Content-Disposition, the url tail). Auto-accept joins it to the
    // XDG download directory, so a separator in it would write anywhere
    // the user can write.
    try t.expectEqualStrings("passwd", safeName("../../../etc/passwd"));
    try t.expectEqualStrings("x", safeName("/tmp/x"));
    try t.expectEqualStrings("evil.desktop", safeName("..\\..\\evil.desktop"));
    // Nothing usable is left: the caller still needs a name.
    try t.expectEqualStrings("download", safeName(""));
    try t.expectEqualStrings("download", safeName(".."));
    try t.expectEqualStrings("download", safeName("."));
    try t.expectEqualStrings("download", safeName("/"));
    try t.expectEqualStrings("download", safeName("../"));
    // An ordinary name is handed back untouched, dots and all.
    try t.expectEqualStrings("report.final.pdf", safeName("report.final.pdf"));
    try t.expectEqualStrings(".bashrc", safeName(".bashrc"));
}

test "completed downloads retry delivery without reissuing the web request" {
    try std.testing.expectEqual(Retry.delivery, retryAction(true, false, false));
    try std.testing.expectEqual(Retry.download, retryAction(false, true, true));
    try std.testing.expectEqual(Retry.unavailable, retryAction(false, true, false));
    try std.testing.expectEqual(Retry.unavailable, retryAction(false, false, true));
    try std.testing.expect(std.mem.indexOf(u8, failureReason(3), "disk space") != null);
    try std.testing.expect(std.mem.indexOf(u8, failureReason(34), "Sign in") != null);
    try std.testing.expect(failureReason(9999).len != 0);
}

test "uniquePath never hands back an existing file" {
    const td = pathz.TempDir.make("dl-uniq") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [512]u8 = undefined;
    const first = uniquePath(&buf, td.path(), "f.bin", 100).?;
    try std.testing.expect(std.mem.endsWith(u8, first, "/f.bin"));
    var fz: [512:0]u8 = undefined;
    const fzp = std.fmt.bufPrintSentinel(&fz, "{s}", .{first}, 0) catch unreachable;
    const f = c.fopen(fzp.ptr, "wb") orelse return error.SkipZigTest;
    _ = c.fclose(f);
    const second = uniquePath(&buf, td.path(), "f.bin", 100).?;
    try std.testing.expect(std.mem.endsWith(u8, second, "/f (1).bin"));
    // A leading-dot name has no extension to keep apart.
    try std.testing.expect(std.mem.endsWith(u8, uniquePath(&buf, td.path(), ".rc", 100).?, "/.rc"));
}

test "competing auto-saves keep both files and skip a dangling link" {
    const t = std.testing;
    const td = pathz.TempDir.make("dl-publish") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [512]u8 = undefined;
    const target = try std.fmt.bufPrintSentinel(&buf, "{s}/a.bin", .{td.path()}, 0);
    var first: Stage = .{};
    var second: Stage = .{};
    try first.beginBeside(t.allocator, target);
    defer first.discard(t.allocator);
    try second.beginBeside(t.allocator, target);
    defer second.discard(t.allocator);
    for ([_]*Stage{ &first, &second }) |save| {
        var engine: TestEngine = .{};
        try engine.start(save.path.?);
        try engine.finish(save.path.?);
    }
    try t.expect(c.symlink("missing", target.ptr) == 0);
    const one = try first.publish(t.allocator, "a.bin", 4);
    defer t.allocator.free(one);
    const two = try second.publish(t.allocator, "a.bin", 4);
    defer t.allocator.free(two);
    try t.expect(std.mem.endsWith(u8, one, "/a (1).bin"));
    try t.expect(std.mem.endsWith(u8, two, "/a (2).bin"));
    try t.expectEqualStrings("download", safeName("a\x00.bin"));
}

fn expectBytes(path: [*:0]const u8, expected: *const [4]u8) !void {
    const fd = c.open(path, c.O_RDONLY | c.O_NOFOLLOW | c.O_CLOEXEC);
    try std.testing.expect(fd >= 0);
    defer _ = c.close(fd);
    var bytes: [5]u8 = undefined;
    try std.testing.expect(c.read(fd, &bytes, bytes.len) == 4);
    try std.testing.expectEqualStrings(expected, bytes[0..4]);
}

test "auto-save retry and dismissal leave a same-size replacement alone" {
    const t = std.testing;
    const td = pathz.TempDir.make("dl-replaced") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [512]u8 = undefined;
    const dest = try std.fmt.bufPrintSentinel(&buf, "{s}/save.bin", .{td.path()}, 0);
    for ([_]bool{ false, true }) |retry| {
        var save: Stage = .{};
        try save.beginBeside(t.allocator, dest);
        defer save.discard(t.allocator);
        const tmp = try t.allocator.dupeSentinel(u8, save.path.?, 0);
        defer t.allocator.free(tmp);
        var engine: TestEngine = .{};
        try engine.start(tmp);
        try engine.finish(tmp);
        var failing = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
        try t.expectError(error.OutOfMemory, save.publish(failing.allocator(), "save.bin", 4));
        try t.expect(c.unlink(tmp.ptr) == 0);
        const other = c.fopen(tmp.ptr, "wb") orelse return error.CreateFailed;
        try t.expect(c.fwrite("KEEP", 1, 4, other) == 4);
        try t.expect(c.fclose(other) == 0);
        if (retry) try t.expectError(error.Incomplete, save.publish(t.allocator, "save.bin", 4));
        save.discard(t.allocator);
        try t.expect(save.pin.fd < 0 and save.path == null);
        try t.expect(c.access(dest.ptr, c.F_OK) != 0);
        try expectBytes(tmp.ptr, "KEEP");
    }
}

test "auto-save retry publishes the original completed file and releases its pin" {
    const t = std.testing;
    const td = pathz.TempDir.make("dl-retry") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [512]u8 = undefined;
    const dest = try std.fmt.bufPrintSentinel(&buf, "{s}/save.bin", .{td.path()}, 0);
    var save: Stage = .{};
    try save.beginBeside(t.allocator, dest);
    defer save.discard(t.allocator);
    var engine: TestEngine = .{};
    try engine.start(save.path.?);
    try engine.finish(save.path.?);
    var failing = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, save.publish(failing.allocator(), "save.bin", 4));
    const path = try save.publish(t.allocator, "save.bin", 4);
    defer t.allocator.free(path);
    try t.expectEqualStrings(dest, path);
    try t.expect(save.pin.fd < 0 and save.path == null);
    try expectBytes(dest.ptr, "DATA");
}

test "unfinished and completed auto-save cleanup removes only the owned file" {
    const t = std.testing;
    const td = pathz.TempDir.make("dl-cleanup") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [512]u8 = undefined;
    const dest = try std.fmt.bufPrintSentinel(&buf, "{s}/save.bin", .{td.path()}, 0);
    for ([_]bool{ false, true }) |completed| {
        var save: Stage = .{};
        try save.beginBeside(t.allocator, dest);
        defer save.discard(t.allocator);
        const tmp = try t.allocator.dupeSentinel(u8, save.path.?, 0);
        defer t.allocator.free(tmp);
        var engine: TestEngine = .{};
        try engine.start(tmp);
        try engine.finish(tmp);
        if (completed) {
            var failing = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
            try t.expectError(error.OutOfMemory, save.publish(failing.allocator(), "save.bin", 4));
        } else try t.expectError(error.Incomplete, save.publish(t.allocator, "save.bin", 5));
        const fd = save.pin.fd;
        save.discard(t.allocator);
        try t.expect(c.fcntl(fd, c.F_GETFD) < 0);
        try t.expect(c.access(tmp.ptr, c.F_OK) != 0 and c.access(dest.ptr, c.F_OK) != 0);
        const dir = try std.fmt.bufPrintSentinel(&buf, "{s}", .{std.fs.path.dirname(tmp).?}, 0);
        try t.expect(c.access(dir.ptr, c.F_OK) != 0);
    }
}

test "a stage removes only the directory it made, and a settled file outlives it" {
    const t = std.testing;
    const td = pathz.TempDir.make("dl-stage") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [512]u8 = undefined;
    var stage: Stage = .{};
    // Somebody else's directory now has the name: nothing in it is ours.
    try stage.begin(t.allocator, try std.fmt.bufPrint(&buf, "{s}/s", .{td.path()}));
    const path = try t.allocator.dupeSentinel(u8, stage.path.?, 0);
    defer t.allocator.free(path);
    const dir = try t.allocator.dupeSentinel(u8, std.fs.path.dirname(path).?, 0);
    defer t.allocator.free(dir);
    const away = try std.fmt.bufPrintSentinel(&buf, "{s}/away", .{td.path()}, 0);
    try t.expect(c.rename(dir.ptr, away.ptr) == 0 and c.mkdir(dir.ptr, 0o700) == 0);
    var theirs: TestEngine = .{};
    try theirs.start(path);
    stage.discard(t.allocator);
    try expectBytes(path.ptr, "DATA");
    pathz.removeTree(dir);
    try t.expectEqual(@as(c_int, 0), c.rmdir(away.ptr));

    // Settled, the file is all there is, under the mode asked for.
    try stage.begin(t.allocator, try std.fmt.bufPrint(&buf, "{s}/s", .{td.path()}));
    var engine: TestEngine = .{};
    try engine.start(stage.path.?);
    try engine.finish(stage.path.?);
    try t.expectError(error.Incomplete, stage.settle(t.allocator, 5, null));
    stage.discard(t.allocator);
    try stage.begin(t.allocator, try std.fmt.bufPrint(&buf, "{s}/s", .{td.path()}));
    try engine.start(stage.path.?);
    try engine.finish(stage.path.?);
    try stage.settle(t.allocator, 4, 0o600);
    var st: c.struct_stat = undefined;
    try t.expectEqual(@as(c_int, 0), c.stat(stage.path.?.ptr, &st));
    try t.expectEqual(@as(c_uint, 0o600), @as(c_uint, @intCast(st.st_mode)) & 0o777);
    try t.expect(stage.matches());
    const settled = try std.fmt.bufPrintSentinel(&buf, "{s}", .{stage.path.?}, 0);
    stage.release(t.allocator);
    try expectBytes(settled.ptr, "DATA");
    // Its reader consumes it, and nothing is left.
    try t.expect(c.unlink(settled.ptr) == 0);
    try t.expectEqual(@as(c_int, 0), c.rmdir((try std.fmt.bufPrintSentinel(&buf, "{s}", .{td.path()}, 0)).ptr));
}

/// What Chromium 158 does with a target path (`download_file_impl.cc`, `download_file_utils.cc`), for tests:
/// partial data goes to a uniquified sibling when the target exists, and the finished file is renamed over the
/// target and takes the mode of whatever it replaced.
pub const TestEngine = struct {
    buf: [512]u8 = undefined,
    partial: [:0]const u8 = "",

    pub fn start(self: *TestEngine, target: [:0]const u8) !void {
        const taken = c.access(target.ptr, c.F_OK) == 0;
        self.partial = try std.fmt.bufPrintSentinel(&self.buf, "{s}{s}", .{ target, if (taken) " (1)" else "" }, 0);
        const f = c.fopen(self.partial.ptr, "wb") orelse return error.CreateFailed;
        defer _ = c.fclose(f);
        if (c.fwrite("DATA", 1, 4, f) != 4) return error.WriteFailed;
    }

    pub fn finish(self: *TestEngine, target: [:0]const u8) !void {
        var replaced: c.struct_stat = undefined;
        const over = c.stat(target.ptr, &replaced) == 0;
        if (c.rename(self.partial.ptr, target.ptr) != 0) return error.RenameFailed;
        if (over) _ = c.chmod(target.ptr, replaced.st_mode & 0o7777);
    }
};

test "an interrupted download leaves nothing of the engine's behind" {
    const t = std.testing;
    const td = pathz.TempDir.make("dl-partial") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [512]u8 = undefined;
    var save: Stage = .{};
    try save.beginBeside(t.allocator, try std.fmt.bufPrint(&buf, "{s}/save.bin", .{td.path()}));
    var engine: TestEngine = .{};
    try engine.start(save.path.?);
    save.discard(t.allocator);
    // Only an empty directory can be removed.
    const z = try std.fmt.bufPrintSentinel(&buf, "{s}", .{td.path()}, 0);
    try t.expectEqual(@as(c_int, 0), c.rmdir(z.ptr));
}

test "a published download has the mode of any new file" {
    const t = std.testing;
    const td = pathz.TempDir.make("dl-mode") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [512]u8 = undefined;
    const plain = try std.fmt.bufPrintSentinel(&buf, "{s}/plain", .{td.path()}, 0);
    const f = c.fopen(plain.ptr, "wb") orelse return error.CreateFailed;
    _ = c.fclose(f);
    var want: c.struct_stat = undefined;
    try t.expectEqual(@as(c_int, 0), c.stat(plain.ptr, &want));
    var save: Stage = .{};
    try save.beginBeside(t.allocator, plain);
    defer save.discard(t.allocator);
    var engine: TestEngine = .{};
    try engine.start(save.path.?);
    try engine.finish(save.path.?);
    const path = try save.publish(t.allocator, "save.bin", 4);
    defer t.allocator.free(path);
    var got: c.struct_stat = undefined;
    const z = try std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0);
    try t.expectEqual(@as(c_int, 0), c.stat(z.ptr, &got));
    try t.expectEqual(want.st_mode & 0o777, got.st_mode & 0o777);
}
