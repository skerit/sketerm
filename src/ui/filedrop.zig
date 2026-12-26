//! Files dropped from another application (a GdkFileList), opened by a
//! face only once each is known not to be a folder, without blocking
//! the main loop.
//!
//! The editor and viewer used to ask `g_file_query_file_type` inside
//! their drop handlers: a synchronous stat on the GTK main thread, which
//! froze the window on a hung network mount or a slow FUSE path. A drop
//! now starts one `Job` that asks GIO for each path's `standard::type`
//! asynchronously (GIO's worker pool does the stat), one path at a time
//! in drop order, and hands each non-folder to the face as soon as its
//! answer lands, so files still open in the order they were dropped. A
//! failed query opens the path anyway, exactly as the synchronous call's
//! UNKNOWN answer did: the load then reports why it cannot be read.
//!
//! GIO rather than the daemon: the paths are the GUI host's own, named
//! by GTK, and the daemon serves `stat` inline in its single poll loop,
//! so a hung mount there would freeze every session, and a path on a
//! sketerm FUSE mount this process serves could deadlock against it.
//!
//! Lifetime: a liveness fence (CLAUDE.md mechanism 3). The face owns an
//! `Owner`; every job holds a reference, and each GIO callback resolves
//! the face through `Owner.ctx`, which `sever` clears at the face's
//! teardown while cancelling the in-flight query. GIO always delivers
//! the callback, cancelled or not, and the job frees itself there.

const std = @import("std");
const rawname = @import("../util/rawname.zig");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");

/// `.first` opens only the first non-folder, and a newer drop
/// supersedes an unfinished one (the viewer shows one file); `.all`
/// opens every non-folder and lets drops run side by side (the editor).
pub const Mode = enum { all, first };

/// What the type query said about one path.
pub const Kind = enum { directory, other, unknown };

/// Which dropped path to query next and whether its answer opens it.
pub const Plan = struct {
    len: usize,
    mode: Mode,
    cursor: usize = 0,
    opened: usize = 0,

    pub fn next(self: *const Plan) ?usize {
        if (self.mode == .first and self.opened > 0) return null;
        if (self.cursor >= self.len) return null;
        return self.cursor;
    }

    /// Record the answer for `next()`'s path; true when it opens.
    pub fn record(self: *Plan, kind: Kind) bool {
        self.cursor += 1;
        if (kind == .directory) return false;
        self.opened += 1;
        return true;
    }
};

/// Called for each path that opens; `nth` counts this job's opens from 0.
pub const OnFile = *const fn (ctx: *anyopaque, path: [:0]const u8, nth: usize) void;

pub const Owner = struct {
    allocator: std.mem.Allocator,
    refs: u32 = 1,
    /// The face; null once severed.
    ctx: ?*anyopaque,
    on_file: OnFile,
    mode: Mode,
    /// Cancelled by `sever`, and in `.first` mode replaced by every drop.
    cancellable: *c.GCancellable,

    pub fn create(allocator: std.mem.Allocator, ctx: *anyopaque, on_file: OnFile, mode: Mode) !*Owner {
        const self = try allocator.create(Owner);
        const cancellable = c.g_cancellable_new() orelse {
            allocator.destroy(self);
            return error.OutOfMemory;
        };
        self.* = .{ .allocator = allocator, .ctx = ctx, .on_file = on_file, .mode = mode, .cancellable = cancellable };
        return self;
    }

    /// Release the face's reference and cancel pending drops. Clear its
    /// slot first: without jobs, unref frees this allocation immediately,
    /// so a later destroy/finalize callback must not inspect it again.
    pub fn sever(slot: *?*Owner) void {
        const self = slot.* orelse return;
        slot.* = null;
        self.ctx = null;
        c.g_cancellable_cancel(self.cancellable);
        self.unref();
    }

    /// Retire every pending job: nothing it has not opened yet will be.
    /// False (and nothing retired) only when GIO cannot allocate.
    pub fn cancelPending(self: *Owner) bool {
        const fresh = c.g_cancellable_new() orelse return false;
        c.g_cancellable_cancel(self.cancellable);
        c.g_object_unref(self.cancellable);
        self.cancellable = fresh;
        return true;
    }

    fn unref(self: *Owner) void {
        self.refs -= 1;
        if (self.refs > 0) return;
        c.g_object_unref(self.cancellable);
        self.allocator.destroy(self);
    }
};

/// Live jobs in this process; tests use it to prove every job freed itself.
var live_jobs: usize = 0;

const Job = struct {
    owner: *Owner,
    /// The owner's cancellable when this job started (a `.first` drop
    /// replaces the owner's, cancelling this one).
    cancellable: *c.GCancellable,
    paths: [][:0]u8,
    plan: Plan,

    fn live(self: *const Job) bool {
        return self.owner.ctx != null and c.g_cancellable_is_cancelled(self.cancellable) == 0;
    }

    fn destroy(self: *Job) void {
        const a = self.owner.allocator;
        for (self.paths) |p| a.free(p);
        a.free(self.paths);
        c.g_object_unref(self.cancellable);
        self.owner.unref();
        a.destroy(self);
        live_jobs -= 1;
    }
};

/// Start resolving `flist`'s local paths for `owner`'s face. Returns
/// whether there was anything to resolve (non-local URIs have no path
/// and are skipped); nothing opens before this returns.
pub fn start(owner: *Owner, flist: ?*c.GdkFileList) bool {
    if (owner.ctx == null) return false;
    // get_files is transfer-container: free the list, not the GFiles.
    const files = c.gdk_file_list_get_files(flist);
    defer c.g_slist_free(files);
    var list: std.ArrayList([:0]u8) = .empty;
    var node = files;
    while (node != null) : (node = node.*.next) {
        const path_c = c.g_file_get_path(@ptrCast(node.*.data)) orelse continue;
        defer c.g_free(path_c);
        const path = std.mem.span(@as([*:0]const u8, @ptrCast(path_c)));
        if (path.len == 0) continue;
        const owned = owner.allocator.dupeSentinel(u8, path, 0) catch continue;
        list.append(owner.allocator, owned) catch owner.allocator.free(owned);
    }
    return startPaths(owner, &list);
}

/// `start` over already-collected paths; takes ownership of `list`.
fn startPaths(owner: *Owner, list: *std.ArrayList([:0]u8)) bool {
    const a = owner.allocator;
    const paths = list.toOwnedSlice(a) catch {
        for (list.items) |p| a.free(p);
        list.deinit(a);
        return false;
    };
    if (paths.len == 0) {
        a.free(paths);
        return false;
    }
    const job = a.create(Job) catch {
        for (paths) |p| a.free(p);
        a.free(paths);
        return false;
    };
    // In `.first` mode the newest drop wins.
    if (owner.mode == .first and !owner.cancelPending()) {
        for (paths) |p| a.free(p);
        a.free(paths);
        a.destroy(job);
        return false;
    }
    owner.refs += 1;
    live_jobs += 1;
    job.* = .{
        .owner = owner,
        .cancellable = @ptrCast(@alignCast(c.g_object_ref(owner.cancellable))),
        .paths = paths,
        .plan = .{ .len = paths.len, .mode = owner.mode },
    };
    queryNext(job);
    return true;
}

fn queryNext(job: *Job) void {
    if (!job.live()) return job.destroy();
    const i = job.plan.next() orelse return job.destroy();
    const file = c.g_file_new_for_path(job.paths[i].ptr);
    // The task holds its own reference to the file.
    defer c.g_object_unref(file);
    c.g_file_query_info_async(
        file,
        c.G_FILE_ATTRIBUTE_STANDARD_TYPE,
        c.G_FILE_QUERY_INFO_NONE,
        c.G_PRIORITY_DEFAULT,
        job.cancellable,
        @ptrCast(&onInfo),
        job,
    );
}

fn onInfo(source: ?*c.GObject, result: ?*c.GAsyncResult, user: ?*anyopaque) callconv(.c) void {
    const job = cast.userData(Job, user);
    var err: ?*c.GError = null;
    const info = c.g_file_query_info_finish(@ptrCast(source), result, @ptrCast(&err));
    var kind: Kind = .unknown;
    if (info) |i| {
        kind = if (c.g_file_info_get_file_type(i) == c.G_FILE_TYPE_DIRECTORY) .directory else .other;
        c.g_object_unref(i);
    }
    if (err) |e| c.g_error_free(e);
    if (!job.live()) return job.destroy();
    const i = job.plan.cursor;
    if (job.plan.record(kind)) {
        // From here on the name is shown and stored.
        if (rawname.toTextZ(job.owner.allocator, job.paths[i])) |text| {
            defer job.owner.allocator.free(text);
            job.owner.on_file(job.owner.ctx.?, text, job.plan.opened - 1);
        } else |_| {}
    }
    queryNext(job);
}

// ======================================================================
// Tests
// ======================================================================

const pathz = @import("../util/pathz.zig");

test "Plan: drop order, folders skipped, failed queries still open" {
    var plan: Plan = .{ .len = 4, .mode = .all };
    var opened: [4]usize = undefined;
    var n: usize = 0;
    const answers = [_]Kind{ .other, .directory, .unknown, .other };
    while (plan.next()) |i| {
        if (plan.record(answers[i])) {
            opened[n] = i;
            n += 1;
        }
    }
    try std.testing.expectEqualSlices(usize, &.{ 0, 2, 3 }, opened[0..n]);
}

test "Plan: first mode stops querying at the first file" {
    var plan: Plan = .{ .len = 4, .mode = .first };
    var queried: usize = 0;
    const answers = [_]Kind{ .directory, .other, .other, .other };
    var first: ?usize = null;
    while (plan.next()) |i| {
        queried += 1;
        if (plan.record(answers[i])) first = i;
    }
    try std.testing.expectEqual(@as(?usize, 1), first);
    try std.testing.expectEqual(@as(usize, 2), queried);
}

test "Plan: nothing but folders opens nothing" {
    var plan: Plan = .{ .len = 2, .mode = .first };
    while (plan.next()) |_| try std.testing.expect(!plan.record(.directory));
    try std.testing.expectEqual(@as(usize, 0), plan.opened);
}

/// A face that only remembers what it got, and a folder with `b.txt`,
/// `a.txt` and `folder/` to drop from.
const Rig = struct {
    dir: pathz.TempDir,
    /// `nth:name ` for each file it was given.
    got: std.ArrayList(u8) = .empty,
    owner: ?*Owner,

    fn init(self: *Rig, mode: Mode) !void {
        self.* = .{ .dir = pathz.TempDir.make("filedrop") orelse return error.SkipZigTest, .owner = null };
        errdefer self.dir.remove();
        for ([_][]const u8{ "b.txt", "a.txt", "folder/x" }) |name| {
            const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/{s}", .{ self.dir.path(), name });
            defer std.testing.allocator.free(path);
            try pathz.makeParentDirs(path);
            var z: [4096]u8 = undefined;
            _ = c.fclose(c.fopen(try pathz.pathZ(&z, path), "wb") orelse return error.SkipZigTest);
        }
        self.owner = try Owner.create(std.testing.allocator, @ptrCast(self), onFile, mode);
    }

    fn deinit(self: *Rig) void {
        Owner.sever(&self.owner);
        self.got.deinit(std.testing.allocator);
        self.dir.remove();
    }

    fn onFile(ctx: *anyopaque, path: [:0]const u8, nth: usize) void {
        cast.userData(Rig, ctx).got.print(std.testing.allocator, "{d}:{s} ", .{ nth, std.fs.path.basename(path) }) catch {};
    }

    fn drop(self: *Rig, names: []const []const u8) !void {
        var list: std.ArrayList([:0]u8) = .empty;
        for (names) |name|
            try list.append(std.testing.allocator, try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/{s}", .{ self.dir.path(), name }, 0));
        try std.testing.expect(startPaths(self.owner.?, &list));
    }

    fn expectGot(self: *Rig, want: []const u8) !void {
        try settle();
        try std.testing.expectEqualStrings(want, self.got.items);
    }
};

/// Run the default main context until every job freed itself.
fn settle() !void {
    var spins: usize = 0;
    while (live_jobs > 0) : (spins += 1) {
        if (spins > 20_000) return error.Timeout;
        if (c.g_main_context_iteration(null, 0) == 0) _ = c.usleep(500);
    }
}

test "Owner.sever: repeated teardown without pending drops" {
    var rig: Rig = undefined;
    try rig.init(.first);
    defer rig.deinit();
    Owner.sever(&rig.owner);
    try std.testing.expect(rig.owner == null);
    Owner.sever(&rig.owner);
}

test "start: opens files in drop order off the main loop, folders skipped" {
    var rig: Rig = undefined;
    try rig.init(.all);
    defer rig.deinit();
    try rig.drop(&.{ "b.txt", "folder", "a.txt", "missing.txt" });
    // The drop handler returned without one type known: no stat ran on
    // the calling (main) thread.
    try std.testing.expectEqualStrings("", rig.got.items);
    // A path whose query fails opens anyway; its load reports why.
    try rig.expectGot("0:b.txt 1:a.txt 2:missing.txt ");
}

test "start: a severed face gets nothing and every job frees itself" {
    var rig: Rig = undefined;
    try rig.init(.all);
    // GTK finalization can run after the last cancelled job freed the owner.
    defer rig.deinit();
    try rig.drop(&.{ "b.txt", "a.txt" });
    Owner.sever(&rig.owner);
    try std.testing.expect(rig.owner == null);
    try rig.expectGot("");
}

test "start: first mode opens one file and a newer drop supersedes" {
    var rig: Rig = undefined;
    try rig.init(.first);
    defer rig.deinit();
    try rig.drop(&.{ "b.txt", "a.txt" });
    try rig.drop(&.{ "folder", "a.txt", "b.txt" });
    try rig.expectGot("0:a.txt ");
}

test "cancelPending: a batch replaced meanwhile wins over a pending drop" {
    var rig: Rig = undefined;
    try rig.init(.first);
    defer rig.deinit();
    try rig.drop(&.{"a.txt"});
    try std.testing.expect(rig.owner.?.cancelPending());
    try rig.expectGot("");
    // The owner still serves the next drop.
    try rig.drop(&.{"b.txt"});
    try rig.expectGot("0:b.txt ");
}
