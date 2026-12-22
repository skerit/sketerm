//! Path helpers shared by GUI and mux targets.
//!
//! Both live in libc-land: Zig 0.16 dropped `std.fs.Dir`, and every
//! file/socket syscall we make goes through C, which wants
//! NUL-terminated paths.

const std = @import("std");
// `cbindings` directly rather than through `../c.zig`, which is a bare
// re-export of it: every target that compiles this file already imports
// the module under that name, the browser helper included.
const c = @import("cbindings");

pub const Error = error{ PathTooLong, MkdirFailed };

/// The last `/`-separated component of `path`, all of it when there is no `/`, and "" after a trailing `/`.
pub fn baseName(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash|
        path[slash + 1 ..]
    else
        path;
}

/// `cwd` with a leading `home` folded to `~`; `cwd` itself when it is not
/// under `home`, `home` is null or empty, or the result does not fit `buf`.
pub fn abbreviateHome(cwd: []const u8, home: ?[]const u8, buf: []u8) []const u8 {
    const h = std.mem.trimEnd(u8, home orelse return cwd, "/");
    if (h.len == 0 or !std.mem.startsWith(u8, cwd, h)) return cwd;
    const after = cwd[h.len..];
    if (after.len != 0 and after[0] != '/') return cwd;
    const total = 1 + after.len;
    if (total > buf.len) return cwd;
    buf[0] = '~';
    @memcpy(buf[1..total], after);
    return buf[0..total];
}

test "abbreviateHome folds only a whole home prefix" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("~/src/zenit", abbreviateHome("/home/u/src/zenit", "/home/u", &buf));
    try std.testing.expectEqualStrings("~", abbreviateHome("/home/u", "/home/u/", &buf));
    try std.testing.expectEqualStrings("/home/user2/x", abbreviateHome("/home/user2/x", "/home/u", &buf));
    try std.testing.expectEqualStrings("/tmp/x", abbreviateHome("/tmp/x", null, &buf));
    try std.testing.expectEqualStrings("/home/u/x", abbreviateHome("/home/u/x", "", &buf));
}

/// NUL-terminate `path` into the caller's stack buffer.
/// @return pointer into `buf`, valid only while `buf` lives.
pub fn pathZ(buf: *[4096]u8, path: []const u8) Error![*:0]const u8 {
    if (path.len >= buf.len) return error.PathTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return @ptrCast(buf);
}

/// Create missing components, accepting existing directories and links to directories.
pub fn makeDirs(path: []const u8, mode: u32) Error!void {
    if (path.len == 0) return error.MkdirFailed;
    var path_z: [4096]u8 = undefined;
    if (path.len >= path_z.len) return error.PathTooLong;
    var i: usize = 0;
    while (i < path.len) {
        // Walk to the next '/' (or end), then mkdir the prefix. Skips
        // the leading '/' of absolute paths and empty "//" components.
        const start = i;
        while (i < path.len and path[i] != '/') i += 1;
        if (i == start) {
            i += 1;
            continue;
        }
        const slice_len = i;
        @memcpy(path_z[0..slice_len], path[0..slice_len]);
        path_z[slice_len] = 0;
        if (c.mkdir(@ptrCast(&path_z), @intCast(mode)) != 0) {
            if (std.c._errno().* != c.EEXIST) return error.MkdirFailed;
            var st: c.struct_stat = undefined;
            if (c.stat(@ptrCast(&path_z), &st) != 0 or (st.st_mode & c.S_IFMT) != c.S_IFDIR)
                return error.MkdirFailed;
        }
        i += 1;
    }
}

/// Create every missing parent directory of `path`, like
/// `mkdir -p $(dirname path)`.
///
/// A component that could not be created is deliberately SWALLOWED
/// here: every caller goes on to open the file itself, and that open is
/// the error the caller can act on. Use `makeDirs` when the directory
/// is the result.
pub fn makeParentDirs(path: []const u8) Error!void {
    const dirname = std.fs.path.dirname(path) orelse return;
    if (dirname.len == 0) return;
    makeDirs(dirname, 0o755) catch |err| switch (err) {
        error.PathTooLong => return error.PathTooLong,
        error.MkdirFailed => {},
    };
}

/// Remove `path` and everything under it, best effort: failures are
/// ignored and a plain file or symlink is unlinked rather than descended.
/// Names are collected BEFORE anything is unlinked: deleting during
/// readdir skips entries and quietly leaves half the tree behind.
///
/// It never enters a directory on another file system. A runtime folder
/// we made for an app can hold mounts of the app's (gvfsd's `gvfs` with
/// its network shares, the document portal's `doc`), and deleting through
/// one deletes the user's files on the other side.
pub fn removeTree(path: []const u8) void {
    removeTreeOn(path, null);
}

fn removeTreeOn(path: []const u8, device: ?c.dev_t) void {
    var z_buf: [4096]u8 = undefined;
    const zpath = pathZ(&z_buf, path) catch return;
    // lstat BEFORE opendir: opendir follows a symlink, and a link to a
    // directory must be unlinked, never emptied.
    var st: c.struct_stat = undefined;
    if (c.lstat(zpath, &st) != 0) return;
    const is_dir = (st.st_mode & c.S_IFMT) == c.S_IFDIR;
    if (!is_dir) {
        _ = c.unlink(zpath);
        return;
    }
    // Directories only: overlayfs reports other devices for plain files.
    if (device) |dev| if (st.st_dev != dev) return;
    if (c.opendir(zpath)) |dir| {
        const a = std.heap.page_allocator;
        var kids: std.ArrayList([]u8) = .empty;
        defer {
            for (kids.items) |k| a.free(k);
            kids.deinit(a);
        }
        while (c.readdir(dir)) |ent| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&ent.*.d_name)));
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            const child = std.fmt.allocPrint(a, "{s}/{s}", .{ path, name }) catch continue;
            kids.append(a, child) catch a.free(child);
        }
        _ = c.closedir(dir);
        for (kids.items) |child| removeTreeOn(child, st.st_dev);
    }
    _ = c.rmdir(zpath);
}

/// Unlink `path`, ignoring every failure (already gone, permissions,
/// oversize path). For the "drop the file we own" call sites, where
/// nothing can be done about a failure and nothing wants to know.
pub fn unlinkPath(path: []const u8) void {
    var z: [4096]u8 = undefined;
    if (pathZ(&z, path)) |p| {
        _ = c.unlink(p);
    } else |_| {}
}

/// Force `path`'s DIRECTORY entry to stable storage, so a crash cannot
/// lose a rename or unlink that already returned.
///
/// A path with no directory component names an entry in the current
/// directory, so that is what gets synced: the two hand-rolled copies
/// this replaced disagreed there (one claimed success without syncing
/// anything, the other reported failure), and both were wrong about
/// the same case.
/// @return false when the parent could not be opened or fsynced.
pub fn fsyncParent(path: []const u8) bool {
    const parent = std.fs.path.dirname(path) orelse ".";
    var z: [4096]u8 = undefined;
    const dfd = c.open(pathZ(&z, parent) catch return false, c.O_RDONLY | c.O_DIRECTORY);
    if (dfd < 0) return false;
    defer _ = c.close(dfd);
    return c.fsync(dfd) == 0;
}

/// Move the regular file `from` to `to`, replacing `to`; across filesystems the bytes go through a hidden
/// `.part` sibling of `to`, so `to` is never seen half-written.
/// @return false when nothing was moved; `from` is then left where it was.
pub fn moveFile(from: [:0]const u8, to: [:0]const u8) bool {
    if (c.rename(from.ptr, to.ptr) == 0) return true;
    if (std.c._errno().* != c.EXDEV) return false;
    return moveByCopy(from, to);
}

/// `moveFile`'s cross-filesystem branch; a symlink `from` is refused, the copy keeps `from`'s permission bits.
fn moveByCopy(from: [:0]const u8, to: [:0]const u8) bool {
    var part_buf: [4096]u8 = undefined;
    const dir = std.fs.path.dirname(to) orelse ".";
    const part = std.fmt.bufPrintSentinel(&part_buf, "{s}/.{s}.{d}.part", .{ dir, baseName(to), c.getpid() }, 0) catch
        return false;
    const in = c.open(from.ptr, c.O_RDONLY | c.O_NOFOLLOW | c.O_CLOEXEC);
    if (in < 0) return false;
    defer _ = c.close(in);
    var st: c.struct_stat = undefined;
    if (c.fstat(in, &st) != 0 or (st.st_mode & c.S_IFMT) != c.S_IFREG) return false;
    _ = c.unlink(part.ptr);
    const out = c.open(part.ptr, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, @intCast(st.st_mode & 0o777)));
    if (out < 0) return false;
    var ok = copyFd(in, out);
    if (c.close(out) != 0) ok = false;
    if (!ok or c.rename(part.ptr, to.ptr) != 0) {
        _ = c.unlink(part.ptr);
        return false;
    }
    _ = c.unlink(from.ptr);
    return true;
}

fn copyFd(in: c_int, out: c_int) bool {
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = c.read(in, &buf, buf.len);
        if (n < 0) {
            if (std.c._errno().* == c.EINTR) continue;
            return false;
        }
        if (n == 0) return true;
        var rest = buf[0..@intCast(n)];
        while (rest.len > 0) {
            const w = c.write(out, rest.ptr, rest.len);
            if (w < 0) {
                if (std.c._errno().* == c.EINTR) continue;
                return false;
            }
            rest = rest[@intCast(w)..];
        }
    }
}

/// Whether `path` names a directory, following symlinks; an unstatable or oversize path is not one.
pub fn isDir(path: []const u8) bool {
    var buf: [4096]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return false;
    var st: c.struct_stat = undefined;
    return c.stat(z.ptr, &st) == 0 and (st.st_mode & c.S_IFMT) == c.S_IFDIR;
}

/// Links followed before a chain is called a loop; Linux's own limit.
pub const MAX_LINK_HOPS = 40;

/// The path a symlink at `link` holding `target` names, unresolved; null when it does not fit `buf`.
pub fn linkTarget(buf: []u8, link: []const u8, target: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, target, "/")) return std.fmt.bufPrint(buf, "{s}", .{target}) catch null;
    const dir = std.fs.path.dirname(link) orelse return std.fmt.bufPrint(buf, "{s}", .{target}) catch null;
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ std.mem.trimEnd(u8, dir, "/"), target }) catch null;
}

/// The path to stage beside and rename over when replacing the file `path` names, so that a symlink stays one.
/// A dangling link gives the target it names, a path with nothing at it gives itself.
pub fn resolveLinks(buf: *[4096:0]u8, path: []const u8) error{ PathTooLong, LinkLoop }![:0]const u8 {
    var cur = std.fmt.bufPrintSentinel(buf, "{s}", .{path}, 0) catch return error.PathTooLong;
    for (0..MAX_LINK_HOPS + 1) |_| {
        var held: [4096]u8 = undefined;
        const n = c.readlink(cur.ptr, &held, held.len);
        // Not a link, or nothing there: any other problem is the write's to report.
        if (n < 0) return cur;
        var next_buf: [4096]u8 = undefined;
        const next = linkTarget(&next_buf, cur, held[0..@intCast(n)]) orelse return error.PathTooLong;
        cur = std.fmt.bufPrintSentinel(buf, "{s}", .{next}, 0) catch return error.PathTooLong;
    }
    return error.LinkLoop;
}

/// The executable `name` resolves to, NUL-terminated in `buf`: `name` itself when it contains a '/', otherwise
/// the first `$PATH` entry holding it. Only a regular file passing X_OK counts; a searchable directory never does.
///
/// Empty `$PATH` entries are SKIPPED rather than read as ".": every
/// caller is probing for an optional helper binary, and picking one up
/// out of the current directory is not what any of them mean.
pub fn findExecutable(buf: []u8, name: []const u8) ?[:0]const u8 {
    if (name.len == 0) return null;
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        const z = std.fmt.bufPrintSentinel(buf, "{s}", .{name}, 0) catch return null;
        return if (isExecutableFile(z)) z else null;
    }
    const path_env = c.getenv("PATH") orelse return null;
    var it = std.mem.splitScalar(u8, std.mem.span(@as([*:0]const u8, @ptrCast(path_env))), ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const z = std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ dir, name }, 0) catch continue;
        if (isExecutableFile(z)) return z;
    }
    return null;
}

fn isExecutableFile(z: [:0]const u8) bool {
    var st: c.struct_stat = undefined;
    return c.access(z.ptr, c.X_OK) == 0 and c.stat(z.ptr, &st) == 0 and (st.st_mode & c.S_IFMT) == c.S_IFREG;
}

/// Whether `name` resolves to an executable, by `findExecutable`'s rules.
pub fn executableOnPath(name: []const u8) bool {
    var buf: [4096]u8 = undefined;
    return findExecutable(&buf, name) != null;
}

/// A `mkdtemp` scratch directory for tests, removed whole by `remove`.
/// Tests that forget the `defer td.remove()` leave one per run in /tmp.
pub const TempDir = struct {
    buf: [64:0]u8 = undefined,
    len: usize = 0,

    /// @return null when mkdtemp fails (callers `return error.SkipZigTest`).
    pub fn make(comptime stem: []const u8) ?TempDir {
        const tmpl = "/tmp/sketerm-" ++ stem ++ "-XXXXXX";
        var self = TempDir{};
        @memcpy(self.buf[0..tmpl.len], tmpl);
        self.buf[tmpl.len] = 0;
        if (c.mkdtemp(@ptrCast(&self.buf)) == null) return null;
        self.len = tmpl.len;
        return self;
    }

    pub fn path(self: *const TempDir) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn pathZ(self: *const TempDir) [*:0]const u8 {
        return @ptrCast(&self.buf);
    }

    pub fn remove(self: *const TempDir) void {
        removeTree(self.path());
    }
};

test "baseName takes the last component only" {
    try std.testing.expectEqualStrings("sketerm-web", baseName("sketerm-web"));
    try std.testing.expectEqualStrings("sketerm-web", baseName("/usr/bin/sketerm-web"));
    try std.testing.expectEqualStrings("sketerm", baseName("/opt/sketerm-web/bin/sketerm"));
    try std.testing.expectEqualStrings("", baseName("/usr/bin/"));
}

test "pathZ round-trips and rejects oversize" {
    var buf: [4096]u8 = undefined;
    const z = try pathZ(&buf, "/tmp/x");
    try std.testing.expectEqualStrings("/tmp/x", std.mem.span(z));
    const big = @as([4096]u8, @splat('a'));
    try std.testing.expectError(error.PathTooLong, pathZ(&buf, &big));
}

test "makeParentDirs creates nested dirs" {
    const td = TempDir.make("pathz") orelse return error.SkipZigTest;
    defer td.remove();
    const base = td.path();
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try w.print("{s}/a/b/c/file", .{base});
    const target = w.buffered();
    try makeParentDirs(target);
    var z_buf: [4096]u8 = undefined;
    var st: c.struct_stat = undefined;
    const dir_path = target[0 .. target.len - "/file".len];
    try std.testing.expect(c.stat(try pathZ(&z_buf, dir_path), &st) == 0);
    try std.testing.expect(st.st_mode & c.S_IFDIR != 0);
}

test "makeDirs is idempotent and reports an uncreatable component" {
    const td = TempDir.make("mkdirs") orelse return error.SkipZigTest;
    defer td.remove();
    const base = td.path();
    var buf: [4096]u8 = undefined;
    const nested = try std.fmt.bufPrint(&buf, "{s}/a/b/c", .{base});
    try makeDirs(nested, 0o700);
    try makeDirs(nested, 0o700);
    var z_buf: [4096]u8 = undefined;
    var st: c.struct_stat = undefined;
    try std.testing.expect(c.stat(try pathZ(&z_buf, nested), &st) == 0);
    try std.testing.expect(st.st_mode & c.S_IFDIR != 0);

    try std.testing.expectError(error.MkdirFailed, makeDirs("", 0o700));
    try std.testing.expectError(error.MkdirFailed, makeDirs("/proc/definitely/not/creatable", 0o700));
}

test "makeDirs rejects files but accepts symlinks to directories" {
    const td = TempDir.make("mkdirs-kind") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [4096:0]u8 = undefined;
    const file = try std.fmt.bufPrintSentinel(&buf, "{s}/file", .{td.path()}, 0);
    const fp = c.fopen(file.ptr, "wb") orelse return error.SkipZigTest;
    _ = c.fclose(fp);
    try std.testing.expectError(error.MkdirFailed, makeDirs(file, 0o700));
    var nested_buf: [4096]u8 = undefined;
    const nested = try std.fmt.bufPrint(&nested_buf, "{s}/child", .{file});
    try std.testing.expectError(error.MkdirFailed, makeDirs(nested, 0o700));
    var link_buf: [4096:0]u8 = undefined;
    const link = try std.fmt.bufPrintSentinel(&link_buf, "{s}/link", .{td.path()}, 0);
    try std.testing.expect(c.symlink(file.ptr, link.ptr) == 0);
    try std.testing.expectError(error.MkdirFailed, makeDirs(link, 0o700));
    try std.testing.expect(c.unlink(link.ptr) == 0);
    try std.testing.expect(c.symlink(td.pathZ(), link.ptr) == 0);
    try makeDirs(link, 0o700);
}

test "removeTree takes a nested tree, a lone file and a missing path in stride" {
    const td = TempDir.make("rmtree") orelse return error.SkipZigTest;
    var buf: [4096]u8 = undefined;
    const nested = try std.fmt.bufPrint(&buf, "{s}/a/b/c", .{td.path()});
    try makeDirs(nested, 0o700);
    var fbuf: [4096:0]u8 = undefined;
    const file = try std.fmt.bufPrintSentinel(&fbuf, "{s}/a/b/c/f", .{td.path()}, 0);
    const fp = c.fopen(file.ptr, "wb") orelse return error.SkipZigTest;
    _ = c.fclose(fp);
    var z_buf: [4096]u8 = undefined;
    var st: c.struct_stat = undefined;
    // A file path is unlinked, not descended.
    removeTree(file);
    try std.testing.expect(c.stat(file.ptr, &st) != 0);
    // A symlink to a directory OUTSIDE the tree is unlinked, never
    // followed: the target keeps its contents.
    const keep = TempDir.make("rmtree-keep") orelse return error.SkipZigTest;
    defer keep.remove();
    var kbuf: [4096:0]u8 = undefined;
    const kept = try std.fmt.bufPrintSentinel(&kbuf, "{s}/kept", .{keep.path()}, 0);
    const kf = c.fopen(kept.ptr, "wb") orelse return error.SkipZigTest;
    _ = c.fclose(kf);
    var lbuf: [4096:0]u8 = undefined;
    const link = try std.fmt.bufPrintSentinel(&lbuf, "{s}/a/link", .{td.path()}, 0);
    try std.testing.expect(c.symlink(keep.pathZ(), link.ptr) == 0);
    td.remove();
    try std.testing.expect(c.stat(try pathZ(&z_buf, td.path()), &st) != 0);
    try std.testing.expect(c.stat(kept.ptr, &st) == 0);
    // Already gone: a no-op, not a crash.
    td.remove();
}

test "unlinkPath drops a file and shrugs at a missing one" {
    const td = TempDir.make("unlinkp") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [4096:0]u8 = undefined;
    const file = try std.fmt.bufPrintSentinel(&buf, "{s}/gone", .{td.path()}, 0);
    const fp = c.fopen(file.ptr, "wb") orelse return error.SkipZigTest;
    _ = c.fclose(fp);
    var st: c.struct_stat = undefined;
    try std.testing.expect(c.stat(file.ptr, &st) == 0);
    unlinkPath(file);
    try std.testing.expect(c.stat(file.ptr, &st) != 0);
    // Absent path, oversize path and a directory: all silent.
    unlinkPath(file);
    unlinkPath(&(@as([5000]u8, @splat('a'))));
    unlinkPath(td.path());
    try std.testing.expect(c.stat(td.pathZ(), &st) == 0);
}

test "moveFile renames within a filesystem and copies through a part file across them" {
    const td = TempDir.make("movef") orelse return error.SkipZigTest;
    defer td.remove();
    var a_buf: [4096:0]u8 = undefined;
    var b_buf: [4096:0]u8 = undefined;
    var d_buf: [4096:0]u8 = undefined;
    const a = try std.fmt.bufPrintSentinel(&a_buf, "{s}/a", .{td.path()}, 0);
    const b = try std.fmt.bufPrintSentinel(&b_buf, "{s}/b", .{td.path()}, 0);
    const d = try std.fmt.bufPrintSentinel(&d_buf, "{s}/d", .{td.path()}, 0);
    const fd = c.open(a.ptr, c.O_WRONLY | c.O_CREAT | c.O_EXCL, @as(c_uint, 0o600));
    if (fd < 0) return error.SkipZigTest;
    try std.testing.expectEqual(@as(isize, 5), c.write(fd, "bytes", 5));
    _ = c.close(fd);
    var st: c.struct_stat = undefined;

    try std.testing.expect(moveFile(a, b));
    try std.testing.expect(c.stat(a.ptr, &st) != 0);
    // The copy branch, as EXDEV takes it: content and mode kept, source and part gone, `to` replaced.
    const old = c.open(d.ptr, c.O_WRONLY | c.O_CREAT | c.O_EXCL, @as(c_uint, 0o644));
    _ = c.close(old);
    try std.testing.expect(moveByCopy(b, d));
    try std.testing.expect(c.stat(b.ptr, &st) != 0);
    try std.testing.expectEqual(@as(c_int, 0), c.stat(d.ptr, &st));
    try std.testing.expectEqual(@as(i64, 5), @as(i64, st.st_size));
    try std.testing.expectEqual(@as(c_uint, 0o600), @as(c_uint, @intCast(st.st_mode)) & 0o777);
    const dir = c.opendir(td.pathZ()) orelse return error.SkipZigTest;
    defer _ = c.closedir(dir);
    var names: usize = 0;
    while (c.readdir(dir)) |ent| {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&ent.*.d_name)));
        if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) names += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), names);

    // A symlink source is never followed, and a missing one moves nothing.
    try std.testing.expect(c.symlink(d.ptr, a.ptr) == 0);
    try std.testing.expect(!moveByCopy(a, b));
    try std.testing.expect(c.stat(b.ptr, &st) != 0);
    try std.testing.expect(!moveFile(b, a));
}

test "fsyncParent syncs a real parent and reports an unopenable one" {
    const td = TempDir.make("fsyncp") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [4096]u8 = undefined;
    const file = try std.fmt.bufPrint(&buf, "{s}/f", .{td.path()});
    try std.testing.expect(fsyncParent(file));
    // No directory component: the current directory is the parent.
    try std.testing.expect(fsyncParent("f"));
    try std.testing.expect(!fsyncParent("/definitely/not/a/directory/f"));
}

test "resolveLinks follows chains and dangling links and refuses a loop" {
    const t = std.testing;
    var td = TempDir.make("links") orelse return error.SkipZigTest;
    defer td.remove();
    var z: [6][128:0]u8 = undefined;
    const real = try std.fmt.bufPrintSentinel(&z[0], "{s}/sub/real", .{td.path()}, 0);
    const rel = try std.fmt.bufPrintSentinel(&z[1], "{s}/rel", .{td.path()}, 0);
    const chain = try std.fmt.bufPrintSentinel(&z[2], "{s}/chain", .{td.path()}, 0);
    const loop = try std.fmt.bufPrintSentinel(&z[3], "{s}/loop", .{td.path()}, 0);
    const plain = try std.fmt.bufPrintSentinel(&z[4], "{s}/plain", .{td.path()}, 0);
    try t.expect(c.symlink("sub/real", rel.ptr) == 0);
    try t.expect(c.symlink(rel.ptr, chain.ptr) == 0);
    try t.expect(c.symlink("loop", loop.ptr) == 0);
    var buf: [4096:0]u8 = undefined;
    // `sub` does not exist: a dangling link still names where the bytes belong.
    try t.expectEqualStrings(real, try resolveLinks(&buf, rel));
    try t.expectEqualStrings(real, try resolveLinks(&buf, chain));
    try t.expectEqualStrings(plain, try resolveLinks(&buf, plain));
    try t.expectError(error.LinkLoop, resolveLinks(&buf, loop));
    var small: [8]u8 = undefined;
    try t.expectEqualStrings("/x", linkTarget(&small, "/link", "x").?);
    try t.expect(linkTarget(&small, "/link", "far too long") == null);
}

test "isDir tells a directory from a file and a missing path" {
    try std.testing.expect(isDir("/"));
    try std.testing.expect(!isDir("/proc/self/status"));
    try std.testing.expect(!isDir("/nonexistent-sketerm-path"));
}

test "findExecutable: PATH entries, direct paths, and never a directory" {
    var saved: @import("env.zig").Saved = .{};
    saved.take("PATH") catch return error.SkipZigTest;
    defer saved.restore();

    const td = TempDir.make("onpath") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [4096:0]u8 = undefined;
    const bin = try std.fmt.bufPrintSentinel(&buf, "{s}/sketerm-fake-tool", .{td.path()}, 0);
    const fp = c.fopen(bin.ptr, "wb") orelse return error.SkipZigTest;
    _ = c.fclose(fp);
    try std.testing.expect(c.chmod(bin.ptr, 0o755) == 0);

    // An empty entry and a trailing colon are both skipped, never read
    // as the current directory.
    var path_buf: [4096:0]u8 = undefined;
    const path_env = try std.fmt.bufPrintSentinel(&path_buf, "::{s}:", .{td.path()}, 0);
    try std.testing.expect(c.setenv("PATH", path_env.ptr, 1) == 0);
    try std.testing.expect(executableOnPath("sketerm-fake-tool"));
    try std.testing.expect(!executableOnPath("sketerm-no-such-tool"));
    try std.testing.expect(!executableOnPath("/nonexistent/path/binary"));
    try std.testing.expect(!executableOnPath(""));
    var found: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(bin, findExecutable(&found, "sketerm-fake-tool").?);
    // A name with a '/' is checked as given, never searched along PATH.
    try std.testing.expectEqualStrings(bin, findExecutable(&found, bin).?);
    try std.testing.expect(findExecutable(&found, "bin/sketerm-fake-tool") == null);
    try std.testing.expect(findExecutable(&found, td.path()) == null);
    // Too small a buffer for the joined path is a miss, not a truncated hit.
    var tiny: [8]u8 = undefined;
    try std.testing.expect(findExecutable(&tiny, "sketerm-fake-tool") == null);

    // Non-executable file on PATH is not a hit.
    try std.testing.expect(c.chmod(bin.ptr, 0o644) == 0);
    try std.testing.expect(!executableOnPath("sketerm-fake-tool"));

    // Searchable directories are not executable programs.
    try std.testing.expect(c.unlink(bin.ptr) == 0);
    try std.testing.expect(c.mkdir(bin.ptr, 0o755) == 0);
    try std.testing.expect(!executableOnPath("sketerm-fake-tool"));
    try std.testing.expect(findExecutable(&found, bin) == null);

    // Empty PATH: nothing resolves, and "." is not consulted.
    try std.testing.expect(c.setenv("PATH", "", 1) == 0);
    try std.testing.expect(!executableOnPath("sketerm-fake-tool"));
}

test "removeTree leaves a mounted file system alone" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const t = std.testing;
    const td = TempDir.make("rmtree-mount") orelse return error.SkipZigTest;
    defer td.remove();
    var b1: [256]u8 = undefined;
    var b2: [256]u8 = undefined;
    var b3: [256]u8 = undefined;
    var b4: [256]u8 = undefined;
    const tree = try std.fmt.bufPrintSentinel(&b1, "{s}/tree", .{td.path()}, 0);
    const own = try std.fmt.bufPrintSentinel(&b2, "{s}/tree/own", .{td.path()}, 0);
    const share = try std.fmt.bufPrintSentinel(&b3, "{s}/tree/share", .{td.path()}, 0);
    const file = try std.fmt.bufPrintSentinel(&b4, "{s}/tree/share/report.txt", .{td.path()}, 0);
    for ([_][:0]const u8{ tree, own, share }) |d| try t.expectEqual(@as(c_int, 0), c.mkdir(d.ptr, 0o700));

    // A tmpfs stands in for the share, in a mount namespace of a child.
    const SKIP = 77;
    const uid = c.getuid();
    const gid = c.getgid();
    const pid = c.fork();
    try t.expect(pid >= 0);
    if (pid == 0) {
        if (linux.errno(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS)) != .SUCCESS) c._exit(SKIP);
        // Both ids need a mapping, or no file can be made on the tmpfs.
        var map: [2][32]u8 = undefined;
        for ([_]struct { [*:0]const u8, []const u8 }{
            .{ "/proc/self/setgroups", "deny" },
            .{ "/proc/self/uid_map", std.fmt.bufPrint(&map[0], "0 {d} 1", .{uid}) catch unreachable },
            .{ "/proc/self/gid_map", std.fmt.bufPrint(&map[1], "0 {d} 1", .{gid}) catch unreachable },
        }) |w| {
            const fd = c.open(w[0], c.O_WRONLY);
            if (fd < 0 or c.write(fd, w[1].ptr, w[1].len) != w[1].len) c._exit(SKIP);
            _ = c.close(fd);
        }
        if (linux.errno(linux.mount("tmpfs", share.ptr, "tmpfs", 0, 0)) != .SUCCESS) c._exit(SKIP);
        const f = c.fopen(file.ptr, "w") orelse c._exit(2);
        _ = c.fclose(f);
        removeTree(tree);
        c._exit(if (c.access(file.ptr, c.F_OK) == 0 and c.access(own.ptr, c.F_OK) != 0) 0 else 1);
    }
    var status: c_int = 0;
    try t.expectEqual(pid, c.waitpid(pid, &status, 0));
    if (c.WIFEXITED(status) and c.WEXITSTATUS(status) == SKIP) return error.SkipZigTest;
    try t.expectEqual(@as(c_int, 0), status);
    // Unmounted, the same call takes the rest.
    removeTree(tree);
    try t.expect(c.access(tree.ptr, c.F_OK) != 0);
}
