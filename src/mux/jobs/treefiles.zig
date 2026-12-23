//! `tree_files`: the names of the files somebody works on below a
//! folder, for the editor's quick file picker and its file tree.
//!
//! In a git work tree git says which they are: tracked or new, not
//! ignored, not deleted. Anywhere else the folder is walked without the
//! folders `quickopen.skipsDir` names. Names go out in batches as
//! `files` events, paths below the root, one per line in `text`: an
//! event per file made 20,000 files a second of JSON.

const std = @import("std");
const c = @import("../../c.zig").c;
const pathz = @import("../../util/pathz.zig");
const quickopen = @import("../../editor/quickopen.zig");
const fsjob = @import("../fsjob.zig");
const Job = fsjob.Job;
const common = @import("common.zig");

/// Fits an event line with every byte of it escaped to two.
const BATCH_BYTES: usize = 12 * 1024;
/// Read from git before it is cut off: room for `MAX_FILES` long paths.
const GIT_BYTES: usize = 32 << 20;
/// Folders inside folders; a link never leads into one, so only a tree
/// that really is this deep stops here.
const MAX_DEPTH: usize = 64;

const Out = struct {
    job: *const Job,
    buf: [BATCH_BYTES]u8 = undefined,
    len: usize = 0,
    count: u64 = 0,
    truncated: bool = false,

    fn full(self: *Out) bool {
        if (self.count < quickopen.MAX_FILES) return false;
        self.truncated = true;
        return true;
    }

    fn add(self: *Out, path: []const u8) void {
        if (path.len == 0 or path.len >= self.buf.len or !sendable(path)) return;
        if (self.len + path.len + 1 > self.buf.len) self.flush();
        @memcpy(self.buf[self.len..][0..path.len], path);
        self.buf[self.len + path.len] = '\n';
        self.len += path.len + 1;
        self.count += 1;
    }

    fn flush(self: *Out) void {
        if (self.len == 0) return;
        self.job.emit(.{ .ev = "files", .text = self.buf[0..self.len] });
        self.len = 0;
    }
};

/// A name JSON can carry and a line can hold.
fn sendable(path: []const u8) bool {
    for (path) |ch| {
        if (ch < ' ') return false;
    }
    return std.unicode.utf8ValidateSlice(path);
}

pub fn run(job: *const Job) u8 {
    const root = job.spec.src;
    var st: c.struct_stat = undefined;
    if (!common.statOf(root, &st, true)) return job.emitErrno("stat root");
    if ((st.st_mode & c.S_IFMT) != c.S_IFDIR) return job.emitError("not a directory");

    var out = Out{ .job = job };
    // A folder git ignores as a whole has no files as far as git is
    // concerned, and is walked like one outside a repository.
    if (!(fromGit(job.allocator, root, &out) catch return job.emitError("out of memory")) or out.count == 0) {
        var path: std.ArrayList(u8) = .empty;
        defer path.deinit(job.allocator);
        walk(job.allocator, root, &path, 0, &out) catch return job.emitError("out of memory");
    }
    out.flush();
    job.emit(.{ .ev = "done", .done = out.count, .total = out.count, .matches = out.count, .truncated = out.truncated });
    return 0;
}

/// @return false when `root` is in no work tree, or there is no git.
fn fromGit(gpa: std.mem.Allocator, root: []const u8, out: *Out) error{OutOfMemory}!bool {
    var cmd: [9000:0]u8 = undefined;
    const line = gitCommand(&cmd, root) orelse return false;
    const fp = c.popen(line.ptr, "r") orelse return false;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    defer _ = c.pclose(fp);
    var buf: [32 * 1024]u8 = undefined;
    while (true) {
        const n = c.fread(&buf, 1, buf.len, fp);
        if (n == 0) break;
        try text.appendSlice(gpa, buf[0..n]);
        if (text.items.len > GIT_BYTES) {
            out.truncated = true;
            break;
        }
    }
    // \x01 ends the names of files that are deleted but still tracked.
    // The one before it is only there inside a work tree.
    if (text.items.len == 0 or text.items[0] != 1) return false;
    const rest = text.items[1..];
    const end = std.mem.indexOfScalar(u8, rest, 1) orelse return false;

    var gone: std.StringHashMapUnmanaged(void) = .empty;
    defer gone.deinit(gpa);
    var it = std.mem.tokenizeScalar(u8, rest[0..end], 0);
    while (it.next()) |p| try gone.put(gpa, p, {});

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    it = std.mem.tokenizeScalar(u8, rest[end + 1 ..], 0);
    while (it.next()) |p| {
        // A repository inside this one that git was not told about
        // comes as a folder.
        if (p[p.len - 1] == '/' or gone.contains(p)) continue;
        try names.append(gpa, p);
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);
    var last: []const u8 = "";
    for (names.items) |p| {
        // A file with a merge conflict is there once per side.
        if (std.mem.eql(u8, p, last)) continue;
        last = p;
        if (out.full()) break;
        out.add(p);
    }
    return true;
}

/// Git must take no lock: see `git.runGitStatus`.
fn gitCommand(buf: *[9000:0]u8, root: []const u8) ?[:0]const u8 {
    var w = std.Io.Writer.fixed(buf);
    w.writeAll("cd '") catch return null;
    for (root) |ch| {
        if (ch == '\'') w.writeAll("'\\''") catch return null else w.writeByte(ch) catch return null;
    }
    w.writeAll("' 2>/dev/null || exit 0; export GIT_OPTIONAL_LOCKS=0; " ++
        "[ \"$(git rev-parse --is-inside-work-tree 2>/dev/null)\" = true ] || exit 0; printf '\\001'; " ++
        "git ls-files -z -d 2>/dev/null; printf '\\001'; " ++
        "git ls-files -z -c -o --exclude-standard 2>/dev/null") catch return null;
    const len = w.buffered().len;
    if (len >= buf.len) return null;
    buf[len] = 0;
    return buf[0..len :0];
}

/// A folder's own files come before what is in the folders below it.
fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    while (true) {
        const an = nextPart(a, i);
        const bn = nextPart(b, i);
        if (an.last != bn.last) return an.last;
        const x = a[i..an.end];
        const y = b[i..bn.end];
        switch (std.ascii.orderIgnoreCase(x, y)) {
            .lt => return true,
            .gt => return false,
            .eq => switch (std.mem.order(u8, x, y)) {
                .lt => return true,
                .gt => return false,
                .eq => {},
            },
        }
        if (an.last) return false;
        i = an.end + 1;
    }
}

fn nextPart(path: []const u8, from: usize) struct { end: usize, last: bool } {
    if (std.mem.indexOfScalarPos(u8, path, from, '/')) |slash| return .{ .end = slash, .last = false };
    return .{ .end = path.len, .last = true };
}

/// List `root`/`rel` into `out`. A folder that cannot be read is one
/// without files, as in every other listing.
fn walk(gpa: std.mem.Allocator, root: []const u8, rel: *std.ArrayList(u8), depth: usize, out: *Out) error{OutOfMemory}!void {
    if (depth > MAX_DEPTH or out.full()) return;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var files: std.ArrayList([]const u8) = .empty;
    var dirs: std.ArrayList([]const u8) = .empty;
    {
        const full = try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ root, if (rel.items.len == 0) "" else "/", rel.items });
        var zbuf: [4096]u8 = undefined;
        const dir = c.opendir(pathz.pathZ(&zbuf, full) catch return) orelse return;
        defer _ = c.closedir(dir);
        while (c.readdir(dir)) |de| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            switch (kindOf(dir, name, de.*.d_type)) {
                .file => try files.append(arena, try arena.dupe(u8, name)),
                .dir => if (!quickopen.skipsDir(name)) try dirs.append(arena, try arena.dupe(u8, name)),
                .other => {},
            }
        }
    }
    const byName = struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return lessThan({}, a, b);
        }
    }.lt;
    std.mem.sort([]const u8, files.items, {}, byName);
    std.mem.sort([]const u8, dirs.items, {}, byName);

    const base = rel.items.len;
    for (files.items) |name| {
        if (out.full()) return;
        try pushName(gpa, rel, name);
        out.add(rel.items);
        rel.shrinkRetainingCapacity(base);
    }
    for (dirs.items) |name| {
        try pushName(gpa, rel, name);
        try walk(gpa, root, rel, depth + 1, out);
        rel.shrinkRetainingCapacity(base);
    }
}

fn pushName(gpa: std.mem.Allocator, rel: *std.ArrayList(u8), name: []const u8) error{OutOfMemory}!void {
    if (rel.items.len > 0) try rel.append(gpa, '/');
    try rel.appendSlice(gpa, name);
}

/// A link to a file is a file. A link to a folder is nothing: it may
/// lead back up.
fn kindOf(dir: *c.DIR, name: [:0]const u8, d_type: anytype) enum { file, dir, other } {
    if (d_type == c.DT_REG) return .file;
    if (d_type == c.DT_DIR) return .dir;
    if (d_type != c.DT_LNK and d_type != c.DT_UNKNOWN) return .other;
    var st: c.struct_stat = undefined;
    if (c.fstatat(c.dirfd(dir), name.ptr, &st, 0) != 0) return .other;
    return switch (st.st_mode & c.S_IFMT) {
        c.S_IFREG => .file,
        c.S_IFDIR => if (d_type == c.DT_LNK) .other else .dir,
        else => .other,
    };
}

test "tree_files: a folder's own files come first, whatever the letter case" {
    var names = [_][]const u8{ "src/b.zig", "Zed", "src/a/x", "src/B.zig", "a.txt", "docs/x" };
    std.mem.sort([]const u8, &names, {}, lessThan);
    const want = [_][]const u8{ "a.txt", "Zed", "docs/x", "src/B.zig", "src/b.zig", "src/a/x" };
    for (want, names) |w, n| try std.testing.expectEqualStrings(w, n);
}

test "tree_files: the root is one word to the shell" {
    var buf: [9000:0]u8 = undefined;
    const cmd = gitCommand(&buf, "/tmp/it's; rm").?;
    try std.testing.expect(std.mem.startsWith(u8, cmd, "cd '/tmp/it'\\''s; rm' "));
}

test "tree_files: names that break a line are not sent" {
    try std.testing.expect(sendable("caf\u{e9}/a b.txt"));
    try std.testing.expect(!sendable("a\nb") and !sendable("a\xff"));
}
