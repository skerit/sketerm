//! What the editor's own window had open, kept so the next start brings it back (GTK-free half;
//! `ui/editorsession.zig` collects and restores it).
//!
//! The file holds names and places only. Unsaved text stays where it already is, in the crash journal
//! (`editor/journal.zig`): a tab names its record in `FileState.text`, and records written with
//! `Header.kept` belong to this session even when the file never came to name them, so a lost or
//! unreadable session file costs the arrangement and no text.
//!
//! One window at a time owns the session, by an exclusive `flock` on a file of its own (the session file
//! itself is replaced on every write, and a lock would stay on the old one).

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("../c.zig").c;
const pathz = @import("../util/pathz.zig");
const atomicwrite = @import("../util/atomicwrite.zig");
const model = @import("model.zig");

pub const VERSION: u32 = 1;
/// More than this is not a session: a thousand long paths fit in a tenth of it.
const MAX_BYTES: usize = 8 * 1024 * 1024;

pub const State = struct {
    version: u32 = VERSION,
    /// Size of the window when it is not maximized; 0 = never known.
    width: u32 = 0,
    height: u32 = 0,
    maximized: bool = false,
    /// The halves in reading order: one, or two when the window is split.
    halves: []const model.PaneState = &.{},
    /// Two halves stand one above the other rather than side by side.
    stacked: bool = false,
    /// Share of the room the first half has, 0..1.
    share: f64 = 0.5,
    /// The half that had the keyboard.
    focused: u64 = 0,
};

/// Whether a half beside `nth` has the document `f` too: both show one text then.
pub fn inOtherHalf(halves: []const model.PaneState, nth: usize, f: model.FileState) bool {
    for (halves, 0..) |half, i| if (i != nth) for (half.files) |g| {
        if (if (f.text.len > 0) std.mem.eql(u8, f.text, g.text) else f.spec.len > 0 and std.mem.eql(u8, f.spec, g.spec)) return true;
    };
    return false;
}

pub const Error = error{
    /// Written by a newer sketerm: neither read nor replaced.
    Newer,
    /// Not a session file. It was moved aside.
    Damaged,
    Unreadable,
    NoStateDir,
};

fn statePath(alloc: Allocator, name: []const u8) ![]u8 {
    if (getenv("XDG_STATE_HOME")) |base| return std.fmt.allocPrint(alloc, "{s}/sketerm/{s}", .{ base, name });
    const home = getenv("HOME") orelse return Error.NoStateDir;
    return std.fmt.allocPrint(alloc, "{s}/.local/state/sketerm/{s}", .{ home, name });
}

fn getenv(name: [*:0]const u8) ?[]const u8 {
    const s = std.mem.span(c.getenv(name) orelse return null);
    return if (s.len == 0) null else s;
}

/// Where the session is written.
pub fn filePath(alloc: Allocator) ![]u8 {
    return statePath(alloc, "editor-session.json");
}

/// Ownership of the session, held as long as its window is open.
pub const Lock = struct {
    fd: c_int,

    /// Null when another window or another program has it.
    pub fn take(alloc: Allocator) ?Lock {
        const path = statePath(alloc, "editor-session.lock") catch return null;
        defer alloc.free(path);
        pathz.makeParentDirs(path) catch return null;
        var z: [4096]u8 = undefined;
        const p = pathz.pathZ(&z, path) catch return null;
        const fd = c.open(p, c.O_RDWR | c.O_CREAT | c.O_CLOEXEC, @as(c_uint, 0o600));
        if (fd < 0) return null;
        if (c.flock(fd, c.LOCK_EX | c.LOCK_NB) != 0) {
            _ = c.close(fd);
            return null;
        }
        return .{ .fd = fd };
    }

    pub fn release(self: Lock) void {
        _ = c.close(self.fd);
    }
};

/// The session as last written, null when there is none. The caller holds the `Lock`.
pub fn load(alloc: Allocator) !?std.json.Parsed(State) {
    const path = try filePath(alloc);
    defer alloc.free(path);
    const bytes = try readFile(alloc, path) orelse return null;
    defer alloc.free(bytes);
    if (parse(alloc, bytes)) |state| return state else |err| {
        if (err == Error.Damaged) setAside(alloc, path);
        return err;
    }
}

fn parse(alloc: Allocator, bytes: []const u8) !std.json.Parsed(State) {
    // The version alone first: a newer file may not fit `State` at all, and must not read as damage.
    const probe = std.json.parseFromSlice(struct { version: u32 = 0 }, alloc, bytes, .{ .ignore_unknown_fields = true }) catch |err|
        return if (err == error.OutOfMemory) err else Error.Damaged;
    defer probe.deinit();
    if (probe.value.version > VERSION) return Error.Newer;
    return std.json.parseFromSlice(State, alloc, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| if (err == error.OutOfMemory) err else Error.Damaged;
}

fn readFile(alloc: Allocator, path: []const u8) !?[]u8 {
    var z: [4096]u8 = undefined;
    const fp = c.fopen(try pathz.pathZ(&z, path), "rb") orelse
        return if (std.posix.errno(@as(c_int, -1)) == .NOENT) null else Error.Unreadable;
    defer _ = c.fclose(fp);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        const n = c.fread(&chunk, 1, chunk.len, fp);
        if (n == 0) break;
        if (out.items.len + n > MAX_BYTES) return Error.Damaged;
        try out.appendSlice(alloc, chunk[0..n]);
    }
    if (c.ferror(fp) != 0) return Error.Unreadable;
    return try out.toOwnedSlice(alloc);
}

fn setAside(alloc: Allocator, path: []const u8) void {
    const from = alloc.dupeSentinel(u8, path, 0) catch return;
    defer alloc.free(from);
    const to = std.fmt.allocPrintSentinel(alloc, "{s}.damaged", .{path}, 0) catch return;
    defer alloc.free(to);
    _ = c.rename(from.ptr, to.ptr);
}

/// The file's content for `state`, caller-owned.
pub fn encode(alloc: Allocator, state: State) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try std.json.Stringify.value(state, .{}, &out.writer);
    return out.toOwnedSlice();
}

/// Replace the session durably, readable by its owner only. Safe on any thread.
pub fn write(path: []const u8, bytes: []const u8) !void {
    try pathz.makeParentDirs(path);
    try atomicwrite.writeFileExact(path, bytes, 0o600);
}

/// Forget the session: its owner switched it off.
pub fn forget(alloc: Allocator) void {
    const path = filePath(alloc) catch return;
    defer alloc.free(path);
    atomicwrite.deleteFile(path) catch {};
}

// ======================================================================
// Tests
// ======================================================================

const testing = std.testing;

const Scratch = struct {
    td: pathz.TempDir,
    env: @import("../util/env.zig").Saved = .{},

    fn init(self: *Scratch) !void {
        self.* = .{ .td = pathz.TempDir.make("edsession") orelse return error.SkipZigTest };
        try self.env.override("XDG_STATE_HOME", self.td.pathZ());
    }

    fn deinit(self: *Scratch) void {
        self.env.restore();
        self.td.remove();
    }

    fn put(bytes: []const u8) !void {
        const path = try filePath(testing.allocator);
        defer testing.allocator.free(path);
        try write(path, bytes);
    }
};

test "editor session: a document both halves have is one document" {
    const halves = [_]model.PaneState{
        .{ .files = &.{ .{ .spec = "/a" }, .{ .text = "k1" }, .{ .spec = "/b", .text = "k2" }, .{ .spec = "/c" } } },
        .{ .files = &.{ .{ .spec = "/a", .cursor = 4 }, .{ .text = "k1" }, .{ .spec = "/b", .text = "k2" }, .{ .text = "k3" } } },
    };
    for (halves[0].files, [_]bool{ true, true, true, false }) |f, want| try std.testing.expectEqual(want, inOtherHalf(&halves, 0, f));
    for (halves[1].files, [_]bool{ true, true, true, false }) |f, want| try std.testing.expectEqual(want, inOtherHalf(&halves, 1, f));
}

test "editor session: two halves round trip, readable by the owner only" {
    const a = testing.allocator;
    var s: Scratch = undefined;
    try s.init();
    defer s.deinit();
    try testing.expect(try load(a) == null);

    const left = [_]model.FileState{
        .{ .spec = "/n/a.md", .cursor = 12, .top_line = 3, .used = 2 },
        .{ .text = "00-11", .used = 3 },
    };
    const right = [_]model.FileState{.{ .spec = "box:/n/b.md", .text = "22-33", .used = 1 }};
    const bytes = try encode(a, .{
        .width = 1200,
        .height = 800,
        .halves = &.{ .{ .files = &left, .active = 1 }, .{ .files = &right } },
        .stacked = true,
        .share = 0.25,
        .focused = 1,
    });
    defer a.free(bytes);
    try Scratch.put(bytes);

    const got = (try load(a)).?;
    defer got.deinit();
    try testing.expectEqual(@as(u32, 1200), got.value.width);
    try testing.expect(got.value.stacked);
    try testing.expectEqual(@as(f64, 0.25), got.value.share);
    try testing.expectEqual(@as(usize, 2), got.value.halves.len);
    try testing.expectEqualStrings("00-11", got.value.halves[0].files[1].text);
    try testing.expectEqualStrings("box:/n/b.md", got.value.halves[1].files[0].spec);

    const path = try filePath(a);
    defer a.free(path);
    var z: [4096]u8 = undefined;
    var st: c.struct_stat = undefined;
    try testing.expectEqual(@as(c_int, 0), c.stat(try pathz.pathZ(&z, path), &st));
    try testing.expectEqual(@as(c_uint, 0o600), @as(c_uint, @intCast(st.st_mode & 0o777)));

    forget(a);
    try testing.expect(try load(a) == null);
}

test "editor session: only one window has it at a time" {
    const a = testing.allocator;
    var s: Scratch = undefined;
    try s.init();
    defer s.deinit();
    const first = Lock.take(a).?;
    try testing.expect(Lock.take(a) == null);
    first.release();
    const again = Lock.take(a).?;
    again.release();
}

test "editor session: a damaged file is set aside, a newer one stays" {
    const a = testing.allocator;
    var s: Scratch = undefined;
    try s.init();
    defer s.deinit();

    try Scratch.put("{\"version\":99,\"halves\":\"another shape\"}");
    try testing.expectError(Error.Newer, load(a));
    try testing.expectError(Error.Newer, load(a));

    try Scratch.put("{\"version\":1,\"halv");
    try testing.expectError(Error.Damaged, load(a));
    try testing.expect(try load(a) == null);
    const aside = try statePath(a, "editor-session.json.damaged");
    defer a.free(aside);
    const kept = (try readFile(a, aside)).?;
    defer a.free(kept);
    try testing.expectEqualStrings("{\"version\":1,\"halv", kept);
}
