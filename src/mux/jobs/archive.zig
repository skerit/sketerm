//! Archive jobs: extract, create, list and single-member extract, all through bsdtar.

const std = @import("std");
const c = @import("../../c.zig").c;
const pathz = @import("../../util/pathz.zig");
const fsjob = @import("../fsjob.zig");
const Job = fsjob.Job;
const common = @import("common.zig");
const paths = @import("../../filebrowser/paths.zig");
const platform = @import("../../util/platform.zig");
const tree = @import("tree.zig");
const MAX_MATCHES = common.MAX_MATCHES;
const statOf = common.statOf;
const runArgv = common.runArgv;

// ── archives ─────────────────────────────────────────────────────

fn unsafeArchiveMember(name_in: []const u8) bool {
    var name = name_in;
    while (std.mem.startsWith(u8, name, "./")) name = name[2..];
    if (name.len == 0 or name[0] == '/') return true;
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return true;
    }
    return false;
}

/// List through bsdtar without a shell and reject archive members that
/// could escape the selected extraction directory.
fn archiveMembersSafe(archive: []const u8) bool {
    var az: [4096:0]u8 = undefined;
    const ap = std.fmt.bufPrintSentinel(&az, "{s}", .{archive}, 0) catch return false;
    var pipefd: [2]c_int = undefined;
    if (c.pipe(&pipefd) != 0) return false;
    const pid = c.fork();
    if (pid < 0) {
        _ = c.close(pipefd[0]);
        _ = c.close(pipefd[1]);
        return false;
    }
    if (pid == 0) {
        _ = c.dup2(pipefd[1], 1);
        _ = c.close(pipefd[0]);
        _ = c.close(pipefd[1]);
        const argv = [_:null]?[*:0]const u8{ "bsdtar", "-tf", ap.ptr, "--passphrase", "-", null };
        _ = c.execvp("bsdtar", @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    _ = c.close(pipefd[1]);
    var line: [4096]u8 = undefined;
    var len: usize = 0;
    var safe = true;
    var buf: [8192]u8 = undefined;
    read_loop: while (true) {
        const n = c.read(pipefd[0], &buf, buf.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) break;
        for (buf[0..@intCast(n)]) |ch| {
            if (ch == '\n') {
                if (unsafeArchiveMember(line[0..len])) {
                    safe = false;
                    break :read_loop;
                }
                len = 0;
            } else if (len < line.len) {
                line[len] = ch;
                len += 1;
            } else {
                safe = false;
                break :read_loop;
            }
        }
    }
    if (safe and len > 0) safe = !unsafeArchiveMember(line[0..len]);
    _ = c.close(pipefd[0]);
    if (!safe) _ = c.kill(pid, c.SIGKILL);
    var st: c_int = 0;
    while (c.waitpid(pid, &st, 0) < 0 and std.posix.errno(@as(c_int, -1)) == .INTR) {}
    return safe and c.WIFEXITED(st) and c.WEXITSTATUS(st) == 0;
}

pub fn runExtract(job: *const Job) u8 {
    const spec = job.spec;
    if (std.mem.eql(u8, spec.pattern, fsjob.ONE_FOLDER)) return runExtractFolder(job);
    if (spec.dst.len == 0) return job.emitError("extract needs destination directory");
    if (!archiveMembersSafe(spec.src)) return job.emitError("archive is unreadable or contains unsafe paths");
    var dz: [4096]u8 = undefined;
    const dp = pathz.pathZ(&dz, spec.dst) catch return job.emitError("destination path too long");
    if (c.mkdir(dp, 0o755) != 0 and std.posix.errno(@as(c_int, -1)) != .EXIST)
        return job.emitErrno("mkdir destination");
    var az: [4096:0]u8 = undefined;
    const ap = std.fmt.bufPrintSentinel(&az, "{s}", .{spec.src}, 0) catch return job.emitError("archive path too long");
    job.emit(.{ .ev = "progress", .done = @as(u64, 0), .total = @as(u64, 0) });
    const argv = [_:null]?[*:0]const u8{
        "bsdtar", "-xf", ap.ptr, "-C", dp, "--no-same-owner", "--safe-writes", null,
    };
    if (!runArgv(&argv)) return job.emitError("archive extraction failed (bsdtar required)");
    job.emit(.{ .ev = "done", .done = @as(u64, 1), .total = @as(u64, 1) });
    return 0;
}

/// Stream an archive's member list as match events (bsdtar handles
/// tar/tar.*/zip/7z alike). Only the member table crosses the wire.
pub fn runArchiveList(job: *const Job) u8 {
    const spec = job.spec;
    var az: [4096:0]u8 = undefined;
    const ap = std.fmt.bufPrintSentinel(&az, "{s}", .{spec.src}, 0) catch return job.emitError("archive path too long");
    var pipefd: [2]c_int = undefined;
    if (c.pipe(&pipefd) != 0) return job.emitErrno("pipe");
    const pid = c.fork();
    if (pid < 0) return job.emitErrno("fork");
    if (pid == 0) {
        _ = c.dup2(pipefd[1], 1);
        _ = c.close(pipefd[0]);
        _ = c.close(pipefd[1]);
        const argv = [_:null]?[*:0]const u8{ "bsdtar", "-tf", ap.ptr, null };
        _ = c.execvp("bsdtar", @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    _ = c.close(pipefd[1]);
    var line: [4096]u8 = undefined;
    var len: usize = 0;
    var matches: u64 = 0;
    var truncated = false;
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = c.read(pipefd[0], &buf, buf.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) break;
        for (buf[0..@intCast(n)]) |ch| {
            if (ch == '\n') {
                if (len > 0 and matches < MAX_MATCHES) {
                    const member = line[0..len];
                    const is_dir = member[member.len - 1] == '/';
                    job.emit(.{
                        .ev = "match",
                        .path = if (is_dir) member[0 .. member.len - 1] else member,
                        .kind = if (is_dir) "dir" else "file",
                        .size = @as(u64, 0),
                    });
                    matches += 1;
                } else if (len > 0) {
                    truncated = true;
                }
                len = 0;
            } else if (len < line.len) {
                line[len] = ch;
                len += 1;
            }
        }
    }
    _ = c.close(pipefd[0]);
    var wstatus: c_int = 0;
    _ = c.waitpid(pid, &wstatus, 0);
    if (matches == 0 and (wstatus != 0)) return job.emitError("cannot list archive (bsdtar required)");
    job.emit(.{ .ev = "done", .done = matches, .total = matches, .matches = matches, .truncated = truncated });
    return 0;
}

/// Extract ONE member host-side (into `dst`, or a fresh private tmp
/// dir) and report the extracted path in the done event.
pub fn runArchiveExtractMember(job: *const Job) u8 {
    const spec = job.spec;
    const member = spec.pattern;
    if (member.len == 0) return job.emitError("archive_extract needs a member");
    if (unsafeArchiveMember(member)) return job.emitError("unsafe archive member path");
    var dir_buf: [4096]u8 = undefined;
    var dir: []const u8 = undefined;
    if (spec.dst.len > 0) {
        dir = spec.dst;
        var dz: [4096]u8 = undefined;
        const dp = pathz.pathZ(&dz, dir) catch return job.emitError("destination too long");
        if (c.mkdir(dp, 0o755) != 0 and std.posix.errno(@as(c_int, -1)) != .EXIST)
            return job.emitErrno("mkdir destination");
    } else {
        const tmpl = "/tmp/sketerm-arx-XXXXXX";
        @memcpy(dir_buf[0..tmpl.len], tmpl);
        dir_buf[tmpl.len] = 0;
        const made = c.mkdtemp(@ptrCast(&dir_buf)) orelse return job.emitErrno("mkdtemp");
        dir = std.mem.span(@as([*:0]u8, @ptrCast(made)));
    }
    var az: [4096:0]u8 = undefined;
    const ap = std.fmt.bufPrintSentinel(&az, "{s}", .{spec.src}, 0) catch return job.emitError("archive path too long");
    var dz2: [4096:0]u8 = undefined;
    const dp2 = std.fmt.bufPrintSentinel(&dz2, "{s}", .{dir}, 0) catch return job.emitError("destination too long");
    var mz: [4096:0]u8 = undefined;
    const mp = std.fmt.bufPrintSentinel(&mz, "{s}", .{member}, 0) catch return job.emitError("member too long");
    const argv = [_:null]?[*:0]const u8{
        "bsdtar", "-xf", ap.ptr, "-C", dp2.ptr, "--no-same-owner", "--safe-writes", mp.ptr, null,
    };
    if (!runArgv(&argv)) return job.emitError("member extraction failed (bsdtar required)");
    var out_buf: [4096]u8 = undefined;
    const out = std.fmt.bufPrint(&out_buf, "{s}/{s}", .{ dir, member }) catch return job.emitError("path too long");
    var st: c.struct_stat = undefined;
    if (!statOf(out, &st, false)) return job.emitError("member not found after extraction");
    job.emit(.{ .ev = "done", .done = @as(u64, 1), .total = @as(u64, 1), .path = out });
    return 0;
}

pub fn runArchiveCreate(job: *const Job) u8 {
    const spec = job.spec;
    if (spec.dst.len == 0) return job.emitError("archive_create needs destination archive");
    var st: c.struct_stat = undefined;
    if (!statOf(spec.src, &st, false)) return job.emitErrno("stat source");
    const parent = std.fs.path.dirname(spec.src) orelse "/";
    const base = std.fs.path.basename(spec.src);
    var pz: [4096:0]u8 = undefined;
    var bz: [4096:0]u8 = undefined;
    var dz: [4096:0]u8 = undefined;
    const pp = std.fmt.bufPrintSentinel(&pz, "{s}", .{parent}, 0) catch return job.emitError("source path too long");
    const bp = std.fmt.bufPrintSentinel(&bz, "{s}", .{base}, 0) catch return job.emitError("source path too long");
    const dp = std.fmt.bufPrintSentinel(&dz, "{s}", .{spec.dst}, 0) catch return job.emitError("archive path too long");
    job.emit(.{ .ev = "progress", .done = @as(u64, 0), .total = @as(u64, 0) });
    const argv = [_:null]?[*:0]const u8{ "bsdtar", "-caf", dp.ptr, "-C", pp.ptr, bp.ptr, null };
    if (!runArgv(&argv)) return job.emitError("archive creation failed (bsdtar required or format unsupported)");
    job.emit(.{ .ev = "done", .done = @as(u64, 1), .total = @as(u64, 1) });
    return 0;
}

// ── one archive, one folder ──────────────────────────────────────

/// Extract into a new folder of `dst`, and nowhere else: named after the
/// archive, or, when the archive holds one folder and nothing beside it, that
/// folder itself. The new folder is there first, under a name that was free,
/// so two archives never write into the same one, and the single folder is
/// lifted out of it at the end. A job that is killed on the way leaves what
/// it has under a name that is seen.
fn runExtractFolder(job: *const Job) u8 {
    const spec = job.spec;
    if (spec.dst.len == 0) return job.emitError("extract needs destination directory");
    if (!archiveMembersSafe(spec.src)) return job.emitError("archive is unreadable or contains unsafe paths");
    var az: [4096]u8 = undefined;
    const archive = pathz.pathZ(&az, spec.src) catch return job.emitError("archive path too long");
    const stem = paths.archiveStem(std.fs.path.basename(spec.src));
    var box_buf: [4096]u8 = undefined;
    const box = newFolder(spec.dst, stem, &box_buf) orelse return job.emitErrno("make a folder for the archive");
    job.emit(.{ .ev = "progress", .done = @as(u64, 0), .total = @as(u64, 0) });
    switch (unpack(archive, box)) {
        .done => {},
        .locked => {
            drop(box);
            return job.emitError("it needs a password");
        },
        .failed => {
            if (isHollow(box, 0)) {
                drop(box);
                return job.emitError("it could not be read");
            }
            var msg: [512]u8 = undefined;
            return job.emitError(std.fmt.bufPrint(&msg, "damaged, and what came out is in {s}", .{std.fs.path.basename(box)}) catch "archive is damaged");
        },
    }
    var out_buf: [4096]u8 = undefined;
    const out = lift(spec.dst, stem, box, &out_buf) orelse kept: {
        // Whoever watches `dst` counted what was in it when it was made.
        var st: c.struct_stat = undefined;
        if (statOf(box, &st, false)) _ = c.chmod(box, st.st_mode & 0o7777);
        break :kept box;
    };
    job.emit(.{ .ev = "done", .done = @as(u64, 1), .total = @as(u64, 1), .path = out });
    return 0;
}

const Unpacked = enum { done, locked, failed };

/// bsdtar asks a terminal or its input for a password, again and again. It
/// gets a wrong one, which archives without any do not look at.
fn unpack(archive: [*:0]const u8, into: [*:0]const u8) Unpacked {
    var pipefd: [2]c_int = undefined;
    if (c.pipe(&pipefd) != 0) return .failed;
    const pid = c.fork();
    if (pid < 0) {
        _ = c.close(pipefd[0]);
        _ = c.close(pipefd[1]);
        return .failed;
    }
    if (pid == 0) {
        _ = c.dup2(pipefd[1], 2);
        _ = c.close(pipefd[0]);
        _ = c.close(pipefd[1]);
        const argv = [_:null]?[*:0]const u8{ "bsdtar", "-xf", archive, "-C", into, "--no-same-owner", "--safe-writes", "--passphrase", "-", null };
        _ = c.execvp("bsdtar", @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    _ = c.close(pipefd[1]);
    var locked = false;
    var line: [1024]u8 = undefined;
    var len: usize = 0;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = c.read(pipefd[0], &buf, buf.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) break;
        for (buf[0..@intCast(n)]) |ch| {
            if (ch == '\n') {
                locked = locked or saysLocked(line[0..len]);
                len = 0;
            } else if (len < line.len) {
                line[len] = ch;
                len += 1;
            }
        }
    }
    locked = locked or saysLocked(line[0..len]);
    _ = c.close(pipefd[0]);
    var st: c_int = 0;
    while (c.waitpid(pid, &st, 0) < 0 and std.posix.errno(@as(c_int, -1)) == .INTR) {}
    if (c.WIFEXITED(st) and c.WEXITSTATUS(st) == 0) return .done;
    return if (locked) .locked else .failed;
}

/// "a.txt: Incorrect passphrase", "The file content is encrypted, but currently
/// not supported": the end of the line, as its start is a name from the archive.
fn saysLocked(line: []const u8) bool {
    const why = line[(std.mem.indexOf(u8, line, ": ") orelse return false)..];
    return std.mem.indexOf(u8, why, "passphrase") != null or std.mem.indexOf(u8, why, "encrypted") != null;
}

/// The names of a folder, for `paths.uniqueName`.
const Names = struct {
    dir: []const u8,

    pub fn contains(self: Names, name: []const u8) bool {
        var buf: [4096]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ self.dir, name }) catch return true;
        var st: c.struct_stat = undefined;
        return statOf(path, &st, false);
    }

    /// The path of `name` in the folder, or of the first free name after it.
    fn free(self: Names, name: []const u8, buf: []u8) ?[:0]const u8 {
        var alt: [1024]u8 = undefined;
        const pick = if (!self.contains(name)) name else paths.uniqueName(name, true, &alt, self) orelse return null;
        return std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ if (self.dir.len == 1) "" else self.dir, pick }, 0) catch null;
    }
};

/// Make a folder in `dir` that was not there, called `name` or the first free name after it.
/// @return its path in `buf`; null with errno set
fn newFolder(dir: []const u8, name: []const u8, buf: []u8) ?[:0]const u8 {
    for (0..100) |_| {
        const path = (Names{ .dir = dir }).free(name, buf) orelse {
            std.c._errno().* = @intFromEnum(std.posix.E.NAMETOOLONG);
            return null;
        };
        if (c.mkdir(path, 0o755) == 0) return path;
        // Somebody was faster.
        if (std.posix.errno(@as(c_int, -1)) != .EXIST) return null;
    }
    return null;
}

/// What the top of an archive holds.
const Top = struct {
    folders: usize = 0,
    others: usize = 0,
    name_buf: [1024]u8 = undefined,
    name_len: usize = 0,

    fn add(self: *Top, name: []const u8, is_dir: bool) void {
        if (isLeftover(name)) return;
        if (!is_dir or name.len > self.name_buf.len) {
            self.others += 1;
            return;
        }
        self.folders += 1;
        @memcpy(self.name_buf[0..name.len], name);
        self.name_len = name.len;
    }

    /// The folder that is all there is.
    fn single(self: *const Top) ?[]const u8 {
        return if (self.folders == 1 and self.others == 0) self.name_buf[0..self.name_len] else null;
    }

    /// macOS puts these beside the folder it packs.
    fn isLeftover(name: []const u8) bool {
        return std.mem.eql(u8, name, "__MACOSX") or std.mem.eql(u8, name, ".DS_Store");
    }
};

/// Lift the single folder in `box` out of it, into `dst`, and remove `box`.
/// @return its path in `buf`, null when `box` stays
fn lift(dst: []const u8, stem: []const u8, box: [:0]const u8, buf: []u8) ?[]const u8 {
    var top: Top = .{};
    const dir = c.opendir(box) orelse return null;
    while (c.readdir(dir)) |de| {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        var path: [4096]u8 = undefined;
        var st: c.struct_stat = undefined;
        const full = std.fmt.bufPrint(&path, "{s}/{s}", .{ box, name }) catch "";
        top.add(name, statOf(full, &st, false) and (st.st_mode & c.S_IFMT) == c.S_IFDIR);
    }
    _ = c.closedir(dir);
    const name = top.single() orelse return null;

    var from_buf: [4096]u8 = undefined;
    const from = std.fmt.bufPrintSentinel(&from_buf, "{s}/{s}", .{ box, name }, 0) catch return null;
    var st: c.struct_stat = undefined;
    if (!statOf(from, &st, false)) return null;
    // A folder that may not be written to cannot be moved either.
    const shut = st.st_mode & 0o200 == 0;
    if (shut) _ = c.chmod(from, (st.st_mode & 0o7777) | 0o700);
    const there = moveFree(from, dst, name, buf) orelse {
        if (shut) _ = c.chmod(from, st.st_mode & 0o7777);
        return null;
    };
    dropBox(box);
    // `box` stood on the name of what was in it.
    var out: []const u8 = there;
    if (std.mem.eql(u8, name, stem) and platform.renameNoReplace(there, box) == .ok) {
        @memcpy(buf[0..box.len], box);
        buf[box.len] = 0;
        out = buf[0..box.len];
    }
    if (shut) {
        var z: [4096]u8 = undefined;
        if (pathz.pathZ(&z, out)) |path| _ = c.chmod(path, st.st_mode & 0o7777) else |_| {}
    }
    return out;
}

/// Move `from` into `dir` as `name` or the first free name after it. @return its new path in `buf`
fn moveFree(from: [:0]const u8, dir: []const u8, name: []const u8, buf: []u8) ?[:0]const u8 {
    for (0..100) |_| {
        const to = (Names{ .dir = dir }).free(name, buf) orelse return null;
        switch (platform.renameNoReplace(from, to)) {
            .ok => return to,
            .exists => {},
            else => return null,
        }
    }
    return null;
}

fn drop(path: []const u8) void {
    var quiet = fsjob.Progress{ .quiet = true };
    _ = tree.deleteTreeDir(path, &quiet);
}

/// Remove `box` with what `Top` left out. It stays when anything else is in it by now.
fn dropBox(box: [:0]const u8) void {
    for ([_][]const u8{ "__MACOSX", ".DS_Store" }) |name| {
        var buf: [4096]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ box, name }, 0) catch continue;
        if (c.unlink(path) != 0) drop(path);
    }
    _ = c.rmdir(box);
}

/// Whether there is not one byte in `dir`: folders and empty files only.
fn isHollow(dir_path: []const u8, depth: usize) bool {
    var z: [4096]u8 = undefined;
    const dir = c.opendir(pathz.pathZ(&z, dir_path) catch return false) orelse return false;
    defer _ = c.closedir(dir);
    while (c.readdir(dir)) |de| {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        var buf: [4096]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir_path, name }) catch return false;
        var st: c.struct_stat = undefined;
        if (!statOf(path, &st, false)) return false;
        switch (st.st_mode & c.S_IFMT) {
            c.S_IFDIR => if (depth == 32 or !isHollow(path, depth + 1)) return false,
            c.S_IFREG => if (st.st_size > 0) return false,
            else => return false,
        }
    }
    return true;
}

test "archive member validation rejects traversal and absolute paths" {
    try std.testing.expect(!unsafeArchiveMember("dir/file.txt"));
    try std.testing.expect(!unsafeArchiveMember("./dir/file.txt"));
    try std.testing.expect(unsafeArchiveMember("../escape"));
    try std.testing.expect(unsafeArchiveMember("dir/../../escape"));
    try std.testing.expect(unsafeArchiveMember("/absolute"));
}

test "the top of an archive is one folder, or not" {
    const t = std.testing;
    const Case = struct { names: []const []const u8, single: ?[]const u8 };
    // A name with a slash behind it is a folder.
    for ([_]Case{
        .{ .names = &.{"photos/"}, .single = "photos" },
        .{ .names = &.{ "__MACOSX/", "photos/", ".DS_Store" }, .single = "photos" },
        .{ .names = &.{}, .single = null },
        .{ .names = &.{"notes.txt"}, .single = null },
        .{ .names = &.{ "photos/", "notes.txt" }, .single = null },
        .{ .names = &.{ "photos/", "music/" }, .single = null },
        .{ .names = &.{"__MACOSX/"}, .single = null },
    }) |case| {
        var top: Top = .{};
        for (case.names) |name| {
            const plain = std.mem.trimEnd(u8, name, "/");
            top.add(plain, plain.len < name.len);
        }
        if (case.single) |name| try t.expectEqualStrings(name, top.single().?) else try t.expect(top.single() == null);
    }
}

test "only what bsdtar says of a password counts, not a name" {
    const t = std.testing;
    try t.expect(saysLocked("photos/a: Incorrect passphrase: Unknown error -1"));
    try t.expect(saysLocked("photos/a: The file content is encrypted, but currently not supported"));
    try t.expect(!saysLocked("encrypted/passphrase.txt: Truncated input file"));
    try t.expect(!saysLocked("bsdtar: Error exit delayed from previous errors"));
}

test "a single folder is lifted out of the new one and never onto what is there" {
    const t = std.testing;
    const td = pathz.TempDir.make("extract-lift") orelse return error.SkipZigTest;
    defer td.remove();
    const Tree = struct {
        root: []const u8,
        buf: [4096]u8 = undefined,

        fn at(self: *@This(), name: []const u8) [:0]const u8 {
            return std.fmt.bufPrintSentinel(&self.buf, "{s}/{s}", .{ self.root, name }, 0) catch unreachable;
        }
        fn has(self: *@This(), name: []const u8) bool {
            return c.access(self.at(name), c.F_OK) == 0;
        }
        fn file(self: *@This(), name: []const u8) !void {
            const fd = c.open(self.at(name), c.O_WRONLY | c.O_CREAT, @as(c_uint, 0o600));
            if (fd < 0) return error.SkipZigTest;
            _ = c.close(fd);
        }
    };
    var there: Tree = .{ .root = td.path() };
    var box_buf: [4096]u8 = undefined;
    var out_buf: [4096]u8 = undefined;

    // photos.zip with a folder photos in it, twice: the second beside the first.
    for ([_][]const u8{ "photos", "photos (copy)" }) |want| {
        const box = newFolder(td.path(), "photos", &box_buf).?;
        try t.expectEqualStrings(want, std.fs.path.basename(box));
        var inner: Tree = .{ .root = box };
        // Write-protected, and with what macOS leaves behind.
        for ([_][]const u8{ "photos", "__MACOSX" }) |name| _ = c.mkdir(inner.at(name), 0o755);
        try inner.file("photos/a");
        try inner.file("__MACOSX/._photos");
        _ = c.chmod(inner.at("photos"), 0o555);
        const out = lift(td.path(), "photos", box, &out_buf).?;
        try t.expectEqualStrings(want, std.fs.path.basename(out));
        var got: Tree = .{ .root = out };
        try t.expect(got.has("a") and !got.has("photos") and !got.has("__MACOSX"));
        var st: c.struct_stat = undefined;
        try t.expect(statOf(out, &st, false) and st.st_mode & 0o7777 == 0o555);
        _ = c.chmod(got.at("."), 0o755);
    }

    // A folder of another name takes its own, and the new one is gone.
    const other = newFolder(td.path(), "trip", &box_buf).?;
    var inner: Tree = .{ .root = other };
    _ = c.mkdir(inner.at("photos"), 0o755);
    try t.expectEqualStrings("photos (copy 2)", std.fs.path.basename(lift(td.path(), "trip", other, &out_buf).?));
    try t.expect(!there.has("trip"));

    // Anything beside it keeps the new folder.
    const loose = newFolder(td.path(), "loose", &box_buf).?;
    inner = .{ .root = loose };
    _ = c.mkdir(inner.at("photos"), 0o755);
    try t.expect(isHollow(loose, 0));
    try inner.file("notes.txt");
    try t.expect(lift(td.path(), "loose", loose, &out_buf) == null);
    try t.expect(there.has("loose/notes.txt") and there.has("loose/photos"));
}
