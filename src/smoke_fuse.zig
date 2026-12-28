//! FUSE-mount end-to-end smoke (headless): a real broker, the mount helper
//! and the programs that use the mount, each a process of its own, forked
//! by a rig that never starts a thread. `zig build smoke-fuse`. SKIPs
//! (exit 0) when fusermount3 or /dev/fuse is unavailable (containers, CI).
//!
//! After the ordinary file operations come the outages (`fsmount/outage.zig`):
//! daemons that hand over, are killed, fall silent or stay away under programs
//! that read and write, and single answers lost at a relay. What the programs
//! were told is then compared with the files byte by byte.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("c.zig").c;
const lifetime = @import("util/lifetime.zig");
const platform = @import("util/platform.zig");
const muxrig = @import("smoke/muxrig.zig");
const cutrelay = @import("smoke/cutrelay.zig");
const patience = @import("smoke/patience.zig");
const parts = @import("smoke/parts.zig");
const client_mod = @import("mux/client.zig");
const fsmount = @import("fsmount.zig");
const desk = @import("fsmount/desk.zig");
const outage = @import("fsmount/outage.zig");
const pathz = @import("util/pathz.zig");
const userns = @import("util/userns.zig");
const nowMs = @import("util/clock.zig").nowMs;

const RIG = "smoke-fuse";
/// Read-only, past the page cache: every read asks the mount.
const DIRECT: c_int = @bitCast(std.posix.O{ .DIRECT = true, .CLOEXEC = true });
const WAIT_MS = patience.wait(10_000);

/// Where the mount is, so that a failed rig takes it down: whoever deletes the folder later must not find files behind it.
var g_mnt: ?[:0]const u8 = null;

fn fail(comptime msg: []const u8) noreturn {
    std.debug.print(RIG ++ ": FAIL: " ++ msg ++ " (errno {d})\n", .{platform.currentErrno()});
    if (g_mnt) |mnt| fsmount.unmount(mnt.ptr);
    std.process.exit(1);
}

fn stage(comptime name: []const u8) void {
    std.debug.print(RIG ++ ": stage " ++ name ++ "\n", .{});
}

/// A path as C takes it, in one of a few buffers that take turns.
fn at(dir: []const u8, name: []const u8) [:0]const u8 {
    const Ring = struct {
        var bufs: [8][512:0]u8 = undefined;
        var next: usize = 0;
    };
    Ring.next = (Ring.next + 1) % Ring.bufs.len;
    return std.fmt.bufPrintSentinel(&Ring.bufs[Ring.next], "{s}/{s}", .{ dir, name }, 0) catch fail("path too long");
}

fn errno() c_int {
    return platform.currentErrno();
}

fn writeFile(dir: []const u8, name: []const u8, content: []const u8) void {
    var z: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir, name }) catch fail("path");
    const f = c.fopen(pathz.pathZ(&z, p) catch fail("pathz"), "wb") orelse fail("fopen w");
    defer _ = c.fclose(f);
    if (content.len > 0 and c.fwrite(content.ptr, 1, content.len, f) != content.len) fail("fwrite");
}

fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    var z: [4096]u8 = undefined;
    const f = c.fopen(pathz.pathZ(&z, path) catch return null, "rb") orelse return null;
    defer _ = c.fclose(f);
    var out: std.ArrayList(u8) = .empty;
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = c.fread(&buf, 1, buf.len, f);
        if (n == 0) break;
        out.appendSlice(allocator, buf[0..n]) catch {
            out.deinit(allocator);
            return null;
        };
    }
    return out.toOwnedSlice(allocator) catch {
        out.deinit(allocator);
        return null;
    };
}

fn haveFuse() bool {
    if (comptime builtin.os.tag != .linux) return false;
    if (c.access("/dev/fuse", c.F_OK) != 0) return false;
    // fusermount3 findable?
    const pid = c.fork();
    if (pid == 0) {
        _ = c.close(1);
        _ = c.close(2);
        const argv = [_:null]?[*:0]const u8{ "fusermount3", "--version", null };
        _ = c.execvp("fusermount3", @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    var st: c_int = 0;
    _ = c.waitpid(pid, &st, 0);
    return c.WIFEXITED(st) and c.WEXITSTATUS(st) == 0;
}

// ── the processes ───────────────────────────────────────────────

const Rig = struct {
    allocator: std.mem.Allocator,
    dir: []const u8,
    sock: []const u8,
    src: []const u8,
    mnt: [:0]const u8,
    broker: c.pid_t = -1,
    helper: c.pid_t = -1,

    fn startBroker(self: *Rig) void {
        self.broker = muxrig.forkBroker(RIG, self.sock);
    }

    fn killBroker(self: *Rig) void {
        _ = c.kill(self.broker, c.SIGKILL);
        var status: c_int = 0;
        _ = c.waitpid(self.broker, &status, 0);
    }

    /// The upgrade of a running daemon, as a newer client asks for it.
    fn retireBroker(self: *Rig) void {
        var conn = client_mod.Conn.connectProbed(self.allocator, self.sock) catch fail("connect for the handover");
        defer conn.deinit();
        conn.sendJson(.quit_idle, .{ .handover = true, .version = "999.0.0", .build_time = @as(i64, 1) }) catch fail("ask for the handover");
        const reply = conn.recvExpectFor(&.{.ok}, WAIT_MS) catch fail("no answer to the handover");
        defer reply.deinit(self.allocator);
        if (std.mem.indexOf(u8, reply.payload, "\"ok\":true") == null) fail("the daemon refused to hand over");
        muxrig.waitBroker(RIG, self.broker, WAIT_MS);
    }

    fn stopBroker(self: *Rig) void {
        var conn = client_mod.Conn.connect(self.allocator, self.sock) catch fail("shutdown connect");
        defer conn.deinit();
        conn.sendFrame(.shutdown, "") catch fail("shutdown send");
        muxrig.waitBroker(RIG, self.broker, WAIT_MS);
    }

    /// Mount over `sock`. @return false when this machine does not let us.
    fn mount(self: *Rig, sock: []const u8, asked: outage.Limits) bool {
        var limits = asked;
        // Whoever runs beside this rig may hold a copy of the mount, and an unmount here waits for the helper's end.
        if (limits.linger_ms == (outage.Limits{}).linger_ms) limits.linger_ms = 500;
        self.helper = c.fork();
        if (self.helper < 0) fail("fork the mount helper");
        if (self.helper == 0) c._exit(helperMain(sock, self.src, self.mnt, limits));
        const until = nowMs() + WAIT_MS;
        while (!isMounted(self.mnt)) {
            var status: c_int = 0;
            if (c.waitpid(self.helper, &status, c.WNOHANG) == self.helper) {
                if (exited(status, NO_MOUNT)) return false;
                fail("the mount helper ended at once");
            }
            if (nowMs() > until) fail("the mount never came up");
            _ = c.usleep(2_000);
        }
        return true;
    }

    /// The helper ends by itself once the mount is gone.
    fn unmount(self: *Rig) void {
        fsmount.unmount(self.mnt.ptr);
        if (isMounted(self.mnt)) fail("the mount is still there after the unmount");
        self.awaitHelper(0);
    }

    fn awaitHelper(self: *Rig, code: u8) void {
        const status = awaitExit(self.helper, "the mount helper did not end");
        if (!exited(status, code)) {
            std.debug.print(RIG ++ ": helper status {x}\n", .{status});
            fail("the mount helper ended badly (a leak, or an error above)");
        }
    }

    fn state(self: *Rig, buf: []u8) []const u8 {
        const n = platform.lgetxattr(self.mnt.ptr, desk.connection_xattr, buf);
        if (n <= 0) fail("the mount does not say whether it is connected");
        return buf[0..@intCast(n)];
    }

    fn awaitState(self: *Rig, want: []const u8) void {
        const until = nowMs() + WAIT_MS;
        var buf: [64]u8 = undefined;
        while (!std.mem.startsWith(u8, self.state(&buf), want)) {
            if (nowMs() > until) fail("the mount never came to the expected state");
            _ = c.usleep(2_000);
        }
    }
};

const NO_MOUNT: u8 = 77;
const GAVE_UP: u8 = 9;

fn helperMain(sock: []const u8, src: []const u8, mnt: [:0]const u8, limits: outage.Limits) u8 {
    lifetime.dropWriteEnd();
    platform.dieWithParent();
    var gpa: std.heap.DebugAllocator(.{ .safety = true }) = .{};
    const a = gpa.allocator();
    var host_buf: [256]u8 = undefined;
    const dialer: fsmount.Dialer = .{ .host = std.fmt.bufPrint(&host_buf, "sock:{s}", .{sock}) catch return 1 };
    var conn = dialer.dial(a, false) catch return 1;
    const fd = fsmount.openFuseFd(mnt.ptr) catch {
        // Sandboxes may deny the mount syscall even with the binary
        // present — that is an environment SKIP, not a code failure.
        conn.deinit();
        return NO_MOUNT;
    };
    const end = fsmount.serve(a, conn, fd, .{
        .dialer = dialer,
        .root = src,
        .namespace = src,
        .point = mnt,
        .limits = limits,
    }) catch |err| {
        std.debug.print(RIG ++ ": the helper ends: {s}\n", .{@errorName(err)});
        if (err != error.GaveUp) return 1;
        fsmount.unmount(mnt.ptr);
        _ = c.close(fd);
        return if (gpa.deinit() == .leak) 1 else GAVE_UP;
    };
    _ = c.close(fd);
    if (end == .abandoned) return 0;
    return if (gpa.deinit() == .leak) 1 else 0;
}

fn exited(status: c_int, code: u8) bool {
    return c.WIFEXITED(status) and c.WEXITSTATUS(status) == code;
}

fn awaitExit(pid: c.pid_t, comptime late: []const u8) c_int {
    const until = nowMs() + WAIT_MS;
    var status: c_int = 0;
    while (c.waitpid(pid, &status, c.WNOHANG) != pid) {
        if (nowMs() > until) fail(late);
        _ = c.usleep(1_000);
    }
    return status;
}

fn isMounted(point: []const u8) bool {
    var buf: [64 * 1024]u8 = undefined;
    const f = c.fopen("/proc/self/mounts", "re") orelse fail("read the mounts");
    defer _ = c.fclose(f);
    const n = c.fread(&buf, 1, buf.len, f);
    var want: [256]u8 = undefined;
    return std.mem.indexOf(u8, buf[0..n], std.fmt.bufPrint(&want, " {s} ", .{point}) catch unreachable) != null;
}

// ── the programs ────────────────────────────────────────────────

/// What the programs tell the rig, in memory they share.
const Board = struct {
    stop: std.atomic.Value(bool) = .init(false),
    done: [4]std.atomic.Value(u64) = @splat(.init(0)),
    /// Refused calls, each of which the program made good itself.
    refused: std.atomic.Value(u32) = .init(0),

    fn tick(self: *Board, who: usize) void {
        _ = self.done[who].fetchAdd(1, .acq_rel);
    }

    /// Every program gets something done from now on.
    fn awaitProgress(self: *Board, programs: usize) void {
        const until = nowMs() + WAIT_MS;
        for (self.done[0..programs]) |*count| {
            const from = count.load(.acquire);
            while (count.load(.acquire) < from + 5) {
                if (nowMs() > until) fail("a program does not get on with its work");
                _ = c.usleep(1_000);
            }
        }
    }
};

fn program(comptime run: anytype, args: anytype) c.pid_t {
    const pid = c.fork();
    if (pid < 0) fail("fork a program");
    if (pid == 0) {
        lifetime.dropWriteEnd();
        platform.dieWithParent();
        c._exit(@call(.auto, run, args));
    }
    return pid;
}

/// A program's own failure: which step, and what it was told.
fn trouble(comptime what: []const u8) u8 {
    std.debug.print(RIG ++ ": a program failed: " ++ what ++ " (errno {d})\n", .{errno()});
    return 1;
}

const LINE = 512;

fn lineOf(buf: *[LINE]u8, n: u64) void {
    @memset(buf, @truncate('a' + n % 26));
    _ = std.fmt.bufPrint(buf, "{d:0>10} ", .{n}) catch unreachable;
    buf[LINE - 1] = '\n';
}

/// Appends numbered lines: one that is missing, doubled or torn shows.
fn logProgram(mnt: []const u8, board: *Board) u8 {
    const fd = c.open(at(mnt, "log").ptr, c.O_WRONLY | c.O_CREAT | c.O_APPEND | c.O_CLOEXEC, @as(c_uint, 0o644));
    if (fd < 0) return trouble("open the log");
    var n: u64 = 0;
    while (!board.stop.load(.acquire)) : (n += 1) {
        var line: [LINE]u8 = undefined;
        lineOf(&line, n);
        if (c.write(fd, &line, LINE) != LINE) return trouble("append to the log");
        if (n % 64 == 63 and c.fsync(fd) != 0) return trouble("fsync the log");
        board.tick(0);
    }
    return if (c.close(fd) == 0) 0 else trouble("close the log");
}

fn checkLog(r: *Rig, lines: u64) void {
    const got = readFileAlloc(r.allocator, at(r.src, "log")) orelse fail("read the log");
    defer r.allocator.free(got);
    if (got.len != lines * LINE) fail("the log has not as many lines as were written");
    for (0..lines) |n| {
        var line: [LINE]u8 = undefined;
        lineOf(&line, n);
        if (!std.mem.eql(u8, got[n * LINE ..][0..LINE], &line)) fail("a line of the log is wrong");
    }
}

const BLOCK = 128 * 1024;
const BLOCKS = 16;

fn blockByte(round: u64, i: usize) u8 {
    return @truncate(round *% 31 +% i *% 7 +% (i >> 8));
}

/// Overwrites a ring of blocks. One it was refused it writes again, as any program may.
fn ringProgram(mnt: []const u8, board: *Board) u8 {
    var fd = c.open(at(mnt, "ring").ptr, c.O_WRONLY | c.O_CREAT | c.O_CLOEXEC, @as(c_uint, 0o644));
    if (fd < 0) return trouble("open the ring");
    var block: [BLOCK]u8 = undefined;
    var round: u64 = 0;
    while (!board.stop.load(.acquire)) {
        for (&block, 0..) |*b, i| b.* = blockByte(round, i);
        if (c.pwrite(fd, &block, BLOCK, @intCast((round % BLOCKS) * BLOCK)) == BLOCK) {
            round += 1;
            board.tick(1);
            continue;
        }
        if (errno() != c.EIO) return trouble("write to the ring");
        _ = board.refused.fetchAdd(1, .monotonic);
        _ = c.close(fd);
        fd = c.open(at(mnt, "ring").ptr, c.O_WRONLY | c.O_CLOEXEC);
        if (fd < 0) return trouble("open the ring again");
    }
    return if (c.close(fd) == 0) 0 else trouble("close the ring");
}

fn checkRing(r: *Rig, rounds: u64) void {
    const got = readFileAlloc(r.allocator, at(r.src, "ring")) orelse fail("read the ring");
    defer r.allocator.free(got);
    if (got.len != @as(u64, @min(rounds, BLOCKS)) * BLOCK) fail("the ring has a wrong length");
    var round = rounds - @min(rounds, BLOCKS);
    while (round < rounds) : (round += 1) {
        for (got[(round % BLOCKS) * BLOCK ..][0..BLOCK], 0..) |b, i| {
            if (b != blockByte(round, i)) fail("a block of the ring is wrong");
        }
    }
}

/// Reads one file through one descriptor, past the page cache.
fn readProgram(mnt: []const u8, board: *Board) u8 {
    const fd = c.open(at(mnt, "in.bin").ptr, DIRECT);
    if (fd < 0) return trouble("open the input");
    var block: [BLOCK]u8 align(4096) = undefined;
    var n: usize = 0;
    while (!board.stop.load(.acquire)) : (n += 1) {
        const k = n % BLOCKS;
        if (c.pread(fd, &block, BLOCK, @intCast(k * BLOCK)) != BLOCK) return trouble("read the input");
        for (block, 0..) |b, i| if (b != blockByte(k, i)) return trouble("the input is not what was read");
        board.tick(2);
    }
    return if (c.close(fd) == 0) 0 else trouble("close the input");
}

/// Saves as an editor does: a new file, written, synced and renamed over the old one, which is read back.
fn saveProgram(mnt: []const u8, board: *Board) u8 {
    var n: u32 = 0;
    while (!board.stop.load(.acquire)) : (n += 1) {
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "save.{d}", .{n}) catch unreachable;
        const fd = c.open(at(mnt, name).ptr, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, 0o600));
        // A lost answer: the name may be ours or another program's, so the next one is taken.
        if (fd < 0 and errno() == c.EEXIST) continue;
        if (fd < 0) return trouble("create the new version");
        var text: [3000]u8 = undefined;
        for (&text, 0..) |*b, i| b.* = blockByte(n, i);
        if (c.write(fd, &text, text.len) != text.len) return trouble("write the new version");
        if (c.fsync(fd) != 0 or c.close(fd) != 0) return trouble("sync the new version");
        if (c.rename(at(mnt, name).ptr, at(mnt, "saved").ptr) != 0) return trouble("rename the new version");
        const back = c.open(at(mnt, "saved").ptr, c.O_RDONLY | c.O_CLOEXEC);
        var got: [3001]u8 = undefined;
        if (back < 0 or c.read(back, &got, got.len) != text.len) return trouble("read the saved file");
        _ = c.close(back);
        if (!std.mem.eql(u8, got[0..text.len], &text)) return trouble("the saved file is not the last version");
        if (c.mkdir(at(mnt, "folder").ptr, 0o755) != 0 and errno() != c.EEXIST) return trouble("mkdir");
        if (c.symlink("saved", at(mnt, "folder/link").ptr) != 0) return trouble("symlink");
        if (c.unlink(at(mnt, "folder/link").ptr) != 0) return trouble("unlink");
        if (c.rmdir(at(mnt, "folder").ptr) != 0) return trouble("rmdir");
        board.tick(3);
    }
    return 0;
}

// ── names that lead to another file ─────────────────────────────

/// Until the mount says that a file, deleted on the other side, is gone. The kernel remembers attributes for up to a second.
fn awaitGone(r: *Rig, name: []const u8) void {
    const until = nowMs() + WAIT_MS;
    while (exists(r.mnt, name)) {
        if (nowMs() > until) fail("a deleted file is still there");
        _ = c.usleep(10_000);
    }
    if (errno() != c.ENOENT) fail("a deleted file is not reported as gone");
}

/// The kernel remembers names longer than attributes. A name whose file was deleted on the other side is free, so
/// a program that makes the file must not hear that it does not exist.
fn madeAgain(r: *Rig) void {
    for (0..5) |_| {
        writeFile(r.mnt, "again", "the first file\n");
        if (c.unlink(at(r.src, "again").ptr) != 0) fail("delete a file on the other side");
        awaitGone(r, "again");
        writeFile(r.mnt, "again", "second\n");
        expectFile(r, "again", "second\n", "a file that was made again");
        if (c.unlink(at(r.mnt, "again").ptr) != 0) fail("unlink a file that was made again");
    }
}

/// Deleted on the other side as well, but known here from a look alone.
fn madeAgainAfterLook(r: *Rig) void {
    writeFile(r.src, "seen", "theirs\n");
    if (!exists(r.mnt, "seen")) fail("look at a file");
    if (c.unlink(at(r.src, "seen").ptr) != 0) fail("delete a file that was looked at");
    writeFile(r.mnt, "seen", "ours\n");
    expectFile(r, "seen", "ours\n", "a file made again after a look");
    if (c.unlink(at(r.mnt, "seen").ptr) != 0) fail("unlink a file made again after a look");
}

const FOLDER = c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC;

/// Look at `name` in an open folder, or at what is open itself, until the kernel's memory of it is over.
fn expectMissing(fd: c_int, name: ?[:0]const u8) void {
    const until = nowMs() + WAIT_MS;
    var st: c.struct_stat = undefined;
    while ((if (name) |n| c.fstatat(fd, n.ptr, &st, c.AT_SYMLINK_NOFOLLOW) else c.fstat(fd, &st)) == 0) {
        if (nowMs() > until) fail("a part of a deleted tree is still there");
        _ = c.usleep(10_000);
    }
    if (errno() == c.ENOENT) return;
    std.debug.print(RIG ++ ": {s}: errno {d}\n", .{ name orelse "(open)", errno() });
    fail("a part of a deleted tree is not reported as missing");
}

/// `rm`, `du` and `rsync` hold the folders of a tree open and ask for names in them. When the other side deletes
/// the tree meanwhile, they go on after "No such file" and after nothing else.
fn walked(r: *Rig) void {
    if (c.mkdir(at(r.src, "tree").ptr, 0o755) != 0 or c.mkdir(at(r.src, "tree/sub").ptr, 0o755) != 0) fail("make a tree");
    writeFile(r.src, "tree/theirs", "theirs\n");
    const tree = c.open(at(r.mnt, "tree").ptr, FOLDER);
    const sub = c.openat(tree, "sub", FOLDER);
    writeFile(r.mnt, "tree/ours", "ours\n");
    const held = c.openat(tree, "ours", c.O_RDWR | c.O_CLOEXEC);
    if (tree < 0 or sub < 0 or held < 0 or !exists(r.mnt, "tree/theirs")) fail("open the tree");
    for ([_][]const u8{ "tree/theirs", "tree/ours" }) |name| if (c.unlink(at(r.src, name).ptr) != 0) fail("delete a file of the tree");
    for ([_][]const u8{ "tree/sub", "tree" }) |name| if (c.rmdir(at(r.src, name).ptr) != 0) fail("delete a folder of the tree");

    for ([_]c_int{ held, sub, tree }) |fd| expectMissing(fd, null);
    for ([_][:0]const u8{ "theirs", "ours", "sub" }) |name| expectMissing(tree, name);
    if (c.unlinkat(tree, "theirs", 0) != -1 or errno() != c.ENOENT) fail("delete a file that is gone");
    if (c.unlinkat(tree, "sub", c.AT_REMOVEDIR) != -1 or errno() != c.ENOENT) fail("delete a folder that is gone");
    if (c.openat(tree, ".", FOLDER) != -1 or errno() != c.ENOENT) fail("open a folder that is gone");
    if (c.ftruncate(held, 1) != -1 or errno() != c.ENOENT) fail("cut an open file that is gone");
    if (c.fsync(held) != -1 or errno() != c.ENOENT) fail("sync an open file that is gone");
    for ([_]c_int{ held, sub, tree }) |fd| _ = c.close(fd);
}

const Looks = struct {
    stop: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    opened: std.atomic.Value(u32) = .init(0),
    refused: std.atomic.Value(u32) = .init(0),
};

/// Opens and looks at a file by its name, which leads to a file at every moment.
fn lookProgram(mnt: []const u8, name: []const u8, looks: *Looks) u8 {
    while (!looks.stop.load(.acquire)) {
        const fd = c.open(at(mnt, name).ptr, c.O_RDONLY | c.O_CLOEXEC);
        if (fd >= 0) {
            _ = c.close(fd);
            _ = looks.opened.fetchAdd(1, .monotonic);
        }
        if (fd >= 0 and exists(mnt, name)) continue;
        // Replaced again between the kernel's second look at the name and its open, or away for long. Never missing.
        if (errno() != c.ESTALE and errno() != c.ETIMEDOUT) {
            looks.failed.store(true, .release);
            return trouble("look at a file that is always there");
        }
        _ = looks.refused.fetchAdd(1, .monotonic);
    }
    return 0;
}

/// Programs save by a rename over the old file, so its name always leads to a file, for whoever asks at whatever moment.
fn savedOver(r: *Rig) void {
    writeFile(r.mnt, "conf", "0\n");
    const old = c.open(at(r.mnt, "conf").ptr, DIRECT);
    if (old < 0) fail("open the file that is replaced");
    const looks = cutrelay.shared(Looks) orelse fail("shared memory");
    looks.* = .{};
    const looker = program(lookProgram, .{ r.mnt, "conf", looks });
    const until = nowMs() + WAIT_MS;
    var saves: u32 = 0;
    while (saves < 300 or looks.opened.load(.monotonic) < 300) : (saves += 1) {
        if (nowMs() > until or looks.failed.load(.acquire)) break;
        writeFile(r.mnt, "conf.new", "1\n");
        if (c.rename(at(r.mnt, "conf.new").ptr, at(r.mnt, "conf").ptr) != 0) fail("replace a file");
    }
    endLooks(looker, looks);
    var buf: [4096]u8 align(4096) = undefined;
    if (c.pread(old, &buf, buf.len, 0) != -1) fail("the old file, still open, was read as the new one");
    _ = c.close(old);
    if (c.unlink(at(r.mnt, "conf").ptr) != 0) fail("unlink the replaced file");
}

fn endLooks(looker: c.pid_t, looks: *Looks) void {
    looks.stop.store(true, .release);
    if (!exited(awaitExit(looker, "a program that looks at a file hangs"), 0)) fail("a file that is there was reported as missing (above)");
    std.debug.print(RIG ++ ":   opened by name {d} times, {d} refused\n", .{ looks.opened.load(.monotonic), looks.refused.load(.monotonic) });
    if (looks.opened.load(.monotonic) < 20) fail("a file that is there could hardly be opened");
    _ = c.munmap(looks, @sizeOf(Looks));
}

// ── outages under load ──────────────────────────────────────────

/// Four programs work on, and the daemon goes and comes back three times.
fn underLoad(r: *Rig, comptime how: enum { handover, kill }) void {
    for ([_][]const u8{ "log", "ring", "saved" }) |name| {
        _ = c.unlink(at(r.src, name).ptr);
        awaitGone(r, name);
    }
    const board = cutrelay.shared(Board) orelse fail("shared memory");
    board.* = .{};
    const programs = [_]c.pid_t{
        program(logProgram, .{ r.mnt, board }),
        program(ringProgram, .{ r.mnt, board }),
        program(readProgram, .{ r.mnt, board }),
        program(saveProgram, .{ r.mnt, board }),
    };
    // Its computer is away three times, and not once may it look deleted.
    const looks = cutrelay.shared(Looks) orelse fail("shared memory");
    looks.* = .{};
    const looker = program(lookProgram, .{ r.mnt, "in.bin", looks });
    for (0..3) |_| {
        board.awaitProgress(programs.len);
        if (how == .handover) r.retireBroker() else r.killBroker();
        r.startBroker();
    }
    board.awaitProgress(programs.len);
    board.stop.store(true, .release);
    for (programs) |pid| {
        if (!exited(awaitExit(pid, "a program hangs"), 0)) fail("a program was not served well (above)");
    }
    endLooks(looker, looks);
    checkLog(r, board.done[0].load(.acquire));
    checkRing(r, board.done[1].load(.acquire));
    std.debug.print(RIG ++ ":   {d} lines, {d} blocks, {d} reads, {d} saves, {d} refused\n", .{
        board.done[0].load(.acquire), board.done[1].load(.acquire), board.done[2].load(.acquire), board.done[3].load(.acquire), board.refused.load(.acquire),
    });
    if (how == .handover and board.refused.load(.acquire) != 0) fail("a handover refused a write");
    _ = c.munmap(board, @sizeOf(Board));
}

// ── one lost answer at a time ───────────────────────────────────

fn expectFile(r: *Rig, name: []const u8, want: []const u8, comptime what: []const u8) void {
    const got = readFileAlloc(r.allocator, at(r.src, name)) orelse fail(what);
    defer r.allocator.free(got);
    if (!std.mem.eql(u8, got, want)) fail(what);
}

fn exists(dir: []const u8, name: []const u8) bool {
    var st: c.struct_stat = undefined;
    return c.lstat(at(dir, name).ptr, &st) == 0;
}

/// Every kind of change, its answer lost after it was made, and the request lost before.
fn lostAnswers(r: *Rig, relay: cutrelay.Relay) void {
    for ([_]cutrelay.Cut{ .lose_answer, .lose_request }) |cut| {
        const made = cut == .lose_answer;
        writeFile(r.src, "text", "one two three\n");
        const fd = c.open(at(r.mnt, "text").ptr, c.O_RDWR | c.O_CLOEXEC);
        if (fd < 0) fail("open text");
        var before = relay.cuts();
        const cutAt = struct {
            fn go(rl: cutrelay.Relay, how: cutrelay.Cut, op: []const u8, count: *u32) void {
                if (rl.cuts() != count.*) fail("the relay cut something else");
                rl.arm(how, op, false);
                count.* += 1;
            }
        }.go;

        cutAt(relay, cut, "write", &before);
        if (c.pwrite(fd, "TWO", 3, 4) != 3) fail("overwrite with a lost answer");
        expectFile(r, "text", "one TWO three\n", "overwrite");
        cutAt(relay, cut, "write", &before);
        if (c.pwrite(fd, "four\n", 5, 14) != 5) fail("append with a lost answer");
        expectFile(r, "text", "one TWO three\nfour\n", "append");
        cutAt(relay, cut, "truncate", &before);
        if (c.ftruncate(fd, 8) != 0) fail("truncate with a lost answer");
        expectFile(r, "text", "one TWO ", "truncate");
        cutAt(relay, cut, "chmod", &before);
        if (c.fchmod(fd, 0o600) != 0) fail("chmod with a lost answer");
        // The descriptor went through four outages and is still the file.
        cutAt(relay, cut, "fsync", &before);
        if (c.fsync(fd) != 0) fail("fsync with a lost answer");
        var got: [16]u8 = undefined;
        if (c.pread(fd, &got, got.len, 0) != 8 or !std.mem.eql(u8, got[0..8], "one TWO ")) fail("the file after five outages");

        cutAt(relay, cut, "rename", &before);
        if (c.rename(at(r.mnt, "text").ptr, at(r.mnt, "moved").ptr) != 0) fail("rename with a lost answer");
        if (exists(r.src, "text")) fail("the old name is still there");
        expectFile(r, "moved", "one TWO ", "rename");
        // A renamed file stays open under its new name, over one more outage.
        cutAt(relay, cut, "write", &before);
        if (c.pwrite(fd, "ONE", 3, 0) != 3) fail("write after the rename");
        expectFile(r, "moved", "ONE TWO ", "write after the rename");
        if (c.close(fd) != 0) fail("close after all that");
        cutAt(relay, cut, "unlink", &before);
        if (c.unlink(at(r.mnt, "moved").ptr) != 0) fail("unlink with a lost answer");
        if (exists(r.src, "moved")) fail("the deleted file is still there");

        cutAt(relay, cut, "symlink", &before);
        if (c.symlink("me@here.12", at(r.mnt, "lock").ptr) != 0) fail("symlink with a lost answer");
        if (c.unlink(at(r.mnt, "lock").ptr) != 0) fail("unlink the symlink");
        // Who made a folder or an exclusive file cannot be told afterwards, so it counts as another's.
        cutAt(relay, cut, "mkdir", &before);
        const folder = c.mkdir(at(r.mnt, "new").ptr, 0o755);
        if (if (made) folder == 0 or errno() != c.EEXIST else folder != 0) fail("mkdir with a lost answer");
        cutAt(relay, cut, "rmdir", &before);
        if (c.rmdir(at(r.mnt, "new").ptr) != 0 or exists(r.src, "new")) fail("rmdir with a lost answer");
        cutAt(relay, cut, "write", &before);
        const alone = c.open(at(r.mnt, "alone").ptr, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, 0o600));
        if (if (made) alone >= 0 or errno() != c.EEXIST else alone < 0) fail("exclusive create with a lost answer");
        if (alone >= 0) _ = c.close(alone);
        cutAt(relay, cut, "write", &before);
        const plain = c.open(at(r.mnt, "plain").ptr, c.O_WRONLY | c.O_CREAT | c.O_CLOEXEC, @as(c_uint, 0o600));
        if (plain < 0 or c.write(plain, "x", 1) != 1 or c.close(plain) != 0) fail("create with a lost answer");
        expectFile(r, "plain", "x", "create");
        if (relay.cuts() != before) fail("a cut did not happen");
        for ([_][]const u8{ "alone", "plain" }) |name| if (c.unlink(at(r.mnt, name).ptr) != 0) fail("tidy up");
    }
}

fn oneWrite(path: [:0]const u8, flags: c_int, text: []const u8, off: c.off_t) u8 {
    const fd = c.open(path.ptr, flags | c.O_CLOEXEC, @as(c_uint, 0o600));
    if (fd < 0) return @intCast(errno());
    if (c.pwrite(fd, text.ptr, text.len, off) != @as(isize, @intCast(text.len))) {
        const err = errno();
        _ = c.close(fd);
        return @intCast(err);
    }
    return if (c.close(fd) == 0) 0 else @intCast(errno());
}

fn awaitCut(relay: cutrelay.Relay, before: u32) void {
    const until = nowMs() + WAIT_MS;
    while (relay.cuts() == before) {
        if (nowMs() > until) fail("the request never came to the relay");
        _ = c.usleep(500);
    }
}

/// A request that ends the connection each time is not asked for ever: it may be what kills the daemon.
fn poison(r: *Rig, relay: cutrelay.Relay) void {
    writeFile(r.src, "odd", "odd\n");
    const before = relay.cuts();
    relay.armTimes(.lose_request, "chmod", false, 100);
    if (c.chmod(at(r.mnt, "odd").ptr, 0o600) != -1 or errno() != c.EIO) fail("a request that is never answered");
    if (relay.cuts() != before + 3) fail("a request was not asked three times");
    relay.arm(.none, "", false);
    var st: c.struct_stat = undefined;
    if (c.stat(at(r.mnt, "odd").ptr, &st) != 0 or st.st_mode & 0o777 != 0o644) fail("the mount after a request that is never answered");
}

fn modeOf(dir: []const u8, name: []const u8) c_uint {
    var st: c.struct_stat = undefined;
    if (c.lstat(at(dir, name).ptr, &st) != 0) fail("stat for the permissions");
    return @intCast(st.st_mode & 0o7777);
}

fn expectMode(r: *Rig, name: []const u8, want: c_uint, comptime what: []const u8) void {
    const got = modeOf(r.src, name);
    if (got == want) return;
    std.debug.print(RIG ++ ": {s} is {o} instead of {o}\n", .{ name, got, want });
    fail(what);
}

const FRESH = c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC;

/// A new file is never open to more people than the program asked for, not even while it is empty.
/// @param old over a daemon that cannot make a file with given permissions.
fn permissions(r: *Rig, relay: cutrelay.Relay, old: bool) void {
    relay.setOld(old);
    var before = relay.cuts();
    relay.arm(.lose_request, "statfs", false);
    if (oneStatfs(r.mnt) != 0) fail("statfs for a new connection");
    awaitCut(relay, before);
    defer _ = c.umask(0o022);

    const Made = struct { name: []const u8, mask: c.mode_t, ask: c_uint, want: c_uint };
    for ([_]Made{
        .{ .name = "secret", .mask = 0o022, .ask = 0o600, .want = 0o600 },
        .{ .name = "group", .mask = 0o007, .ask = 0o666, .want = 0o660 },
        .{ .name = "script", .mask = 0o022, .ask = 0o777, .want = 0o755 },
        // Its own program still writes to it. An older daemon would not let it, so the owner's part stays.
        .{ .name = "object", .mask = 0o022, .ask = 0o444, .want = if (old) 0o644 else 0o444 },
    }) |m| {
        _ = c.umask(m.mask);
        const fd = c.open(at(r.mnt, m.name).ptr, FRESH, m.ask);
        if (fd < 0) fail("create a file with permissions");
        expectMode(r, m.name, m.want, "a new file, still empty");
        if (c.write(fd, "text", 4) != 4 or c.ftruncate(fd, 3) != 0 or c.close(fd) != 0) fail("write to a file made with permissions");
        expectMode(r, m.name, m.want, "a new file with its text");
        expectFile(r, m.name, "tex", "the text of a file made with permissions");
        if (c.unlink(at(r.mnt, m.name).ptr) != 0) fail("unlink a file made with permissions");
    }
    if (c.mkdir(at(r.src, "team").ptr, 0o755) != 0 or c.chmod(at(r.src, "team").ptr, 0o2775) != 0) fail("make the shared folder");
    for ([_]Made{
        .{ .name = "private", .mask = 0o022, .ask = 0o700, .want = 0o700 },
        .{ .name = "common", .mask = 0, .ask = 0o1777, .want = 0o1777 },
        // The group of a shared folder is handed down by the other computer.
        .{ .name = "team/part", .mask = 0o007, .ask = 0o777, .want = 0o2770 },
    }) |m| {
        _ = c.umask(m.mask);
        if (c.mkdir(at(r.mnt, m.name).ptr, m.ask) != 0) fail("make a folder with permissions");
        expectMode(r, m.name, m.want, "a new folder");
        if (c.rmdir(at(r.mnt, m.name).ptr) != 0) fail("remove a folder made with permissions");
    }
    if (c.rmdir(at(r.mnt, "team").ptr) != 0) fail("remove the shared folder");
    _ = c.umask(0o022);

    // The daemon made the file, and the helper has not heard of it: what does everybody else see?
    before = relay.cuts();
    relay.arm(.lose_answer, "write", true);
    var maker = program(oneWrite, .{ at(r.mnt, "key"), c.O_WRONLY | c.O_CREAT, "secret", 0 });
    awaitCut(relay, before);
    if (!old) expectMode(r, "key", 0o600, "a new file nobody has heard of");
    expectFile(r, "key", "", "a new file nobody has heard of");
    relay.open();
    if (!exited(awaitExit(maker, "the maker of a key hangs"), 0)) fail("create a key with a lost answer");
    expectMode(r, "key", 0o600, "a key whose create had no answer");
    expectFile(r, "key", "secret", "the key");

    // Another program made it meanwhile, for itself.
    if (c.unlink(at(r.mnt, "key").ptr) != 0) fail("unlink the key");
    before = relay.cuts();
    relay.arm(.lose_request, "write", true);
    maker = program(oneWrite, .{ at(r.mnt, "key"), c.O_WRONLY | c.O_CREAT, "secret", 0 });
    awaitCut(relay, before);
    writeFile(r.src, "key", "");
    if (c.chmod(at(r.src, "key").ptr, 0o640) != 0) fail("chmod the other key");
    relay.open();
    if (!exited(awaitExit(maker, "the second maker hangs"), 0)) fail("open the other program's empty key");
    // Over an older daemon nobody can tell who made it, so it is narrowed. It is never widened.
    expectMode(r, "key", if (old) 0o600 else 0o640, "the other program's key");

    // Deleted on the other side while a program has it open.
    const fd = c.open(at(r.mnt, "key").ptr, c.O_WRONLY | c.O_CLOEXEC);
    if (fd < 0) fail("open the key");
    if (c.unlink(at(r.src, "key").ptr) != 0) fail("unlink the open key");
    const wrote = c.pwrite(fd, "again", 5, 0);
    if (old) {
        if (wrote != -1 or errno() != c.ENOENT or exists(r.src, "key")) fail("a deleted key came back over an older daemon");
    } else {
        if (wrote != 5) fail("write to the deleted key");
        expectMode(r, "key", 0o640, "a deleted key that was written again");
    }
    _ = c.close(fd);
    // The kernel here still knows the name, until it hears otherwise.
    _ = c.unlink(at(r.mnt, "key").ptr);

    before = relay.cuts();
    relay.arm(.lose_answer, "mkdir", false);
    if (c.mkdir(at(r.mnt, "drawer").ptr, 0o700) == 0 or errno() != c.EEXIST or relay.cuts() != before + 1) fail("mkdir without an answer");
    expectMode(r, "drawer", 0o700, "a folder whose mkdir had no answer");
    if (c.rmdir(at(r.mnt, "drawer").ptr) != 0) fail("remove the drawer");
}

/// The daemon cannot make a file private, so the helper narrows it before the program gets to write.
fn narrowing(r: *Rig, relay: cutrelay.Relay) void {
    for ([_]cutrelay.Cut{ .lose_answer, .lose_request }) |cut| {
        const before = relay.cuts();
        relay.arm(cut, "chmod", false);
        if (oneWrite(at(r.mnt, "key"), FRESH, "secret", 0) != 0 or relay.cuts() != before + 1) fail("create, with an outage while it is narrowed");
        expectMode(r, "key", 0o600, "a file narrowed over an outage");
        expectFile(r, "key", "secret", "the text of a file narrowed over an outage");
        if (c.unlink(at(r.mnt, "key").ptr) != 0) fail("unlink the narrowed key");
    }
    var before = relay.cuts();
    relay.arm(.refuse, "chmod", false);
    if (oneWrite(at(r.mnt, "key"), FRESH, "secret", 0) == 0) fail("a file that cannot be private was written");
    if (relay.cuts() != before + 1 or exists(r.src, "key")) fail("a file that cannot be private was left");
    before = relay.cuts();
    relay.arm(.refuse, "chmod", false);
    if (c.mkdir(at(r.mnt, "drawer").ptr, 0o700) == 0) fail("a folder that cannot be private was made");
    if (relay.cuts() != before + 1 or exists(r.src, "drawer")) fail("a folder that cannot be private was left");

    // The update comes between the create and its answer: the new daemon finds what the old one made.
    before = relay.cuts();
    relay.arm(.lose_answer, "write", true);
    const maker = program(oneWrite, .{ at(r.mnt, "key"), c.O_WRONLY | c.O_CREAT, "secret", 0 });
    awaitCut(relay, before);
    relay.setOld(false);
    relay.open();
    if (!exited(awaitExit(maker, "the maker hangs over an update"), 0)) fail("create a key over an update");
    expectMode(r, "key", 0o600, "a key made during an update");
    expectFile(r, "key", "secret", "the key made during an update");
}

/// While the connection is away somebody else changes the files.
fn meanwhile(r: *Rig, relay: cutrelay.Relay) void {
    // A write whose answer is lost, on a file that is another one now.
    writeFile(r.src, "shared", "their old text\n");
    var before = relay.cuts();
    relay.arm(.lose_request, "write", true);
    const writer = program(oneWrite, .{ at(r.mnt, "shared"), c.O_WRONLY, "ours", 0 });
    awaitCut(relay, before);
    writeFile(r.src, "shared.new", "their new text\n");
    if (c.rename(at(r.src, "shared.new").ptr, at(r.src, "shared").ptr) != 0) fail("replace shared");
    relay.open();
    if (!exited(awaitExit(writer, "the writer hangs"), c.EIO)) fail("a write to a replaced file was not refused");
    expectFile(r, "shared", "their new text\n", "the other program's file");

    // Two open files: one is replaced, the other is not.
    writeFile(r.src, "kept", "kept text\n");
    const flags = DIRECT;
    const replaced = c.open(at(r.mnt, "shared").ptr, flags);
    const kept = c.open(at(r.mnt, "kept").ptr, flags);
    if (replaced < 0 or kept < 0) fail("open the two files");
    before = relay.cuts();
    relay.arm(.lose_request, "statfs", true);
    const asker = program(oneStatfs, .{r.mnt});
    awaitCut(relay, before);
    writeFile(r.src, "shared.new", "their third text\n");
    if (c.rename(at(r.src, "shared.new").ptr, at(r.src, "shared").ptr) != 0) fail("replace shared again");
    relay.open();
    var buf: [64]u8 align(4096) = undefined;
    if (c.pread(kept, &buf, buf.len, 0) != 10 or !std.mem.eql(u8, buf[0..10], "kept text\n")) fail("the untouched file");
    if (c.pread(replaced, &buf, buf.len, 0) != -1 or errno() != c.EIO) fail("a replaced file was read through an old descriptor");
    _ = c.close(kept);
    _ = c.close(replaced);
    const again = readFileAlloc(r.allocator, at(r.mnt, "shared")) orelse fail("open the replaced file again");
    defer r.allocator.free(again);
    if (!std.mem.eql(u8, again, "their third text\n")) fail("the replaced file, opened again");
    if (!exited(awaitExit(asker, "statfs hangs"), 0)) fail("statfs over an outage");

    // A new file that another program was faster to write.
    before = relay.cuts();
    relay.arm(.lose_request, "write", true);
    const maker = program(oneWrite, .{ at(r.mnt, "both"), c.O_WRONLY | c.O_CREAT, "ours", 0 });
    awaitCut(relay, before);
    writeFile(r.src, "both", "theirs\n");
    relay.open();
    if (!exited(awaitExit(maker, "the maker hangs"), c.EIO)) fail("a create over another program's file was not refused");
    expectFile(r, "both", "theirs\n", "the file of the faster program");
}

fn oneStatfs(mnt: [:0]const u8) u8 {
    var st: c.struct_statvfs = undefined;
    return if (c.statvfs(mnt.ptr, &st) == 0) 0 else @intCast(errno());
}

// ── a daemon that is away ───────────────────────────────────────

var g_signals: c_int = 0;

fn countSignal(_: c_int) callconv(.c) void {
    g_signals += 1;
}

/// Waits in a read; @return 0 when a signal broke it off, the errno of the read otherwise.
fn waitingRead(path: [:0]const u8, ready: *std.atomic.Value(bool)) u8 {
    // No SA_RESTART, as a program that wants to stop on Ctrl+C sets it up.
    var sa = std.mem.zeroes(c.struct_sigaction);
    platform.setSigHandler(&sa, &countSignal);
    _ = c.sigaction(c.SIGINT, &sa, null);
    _ = c.sigaction(c.SIGWINCH, &sa, null);
    const fd = c.open(path.ptr, DIRECT);
    if (fd < 0) return 200;
    ready.store(true, .release);
    var buf: [4096]u8 align(4096) = undefined;
    // From memory only as long as the connection is there.
    while (true) {
        if (c.pread(fd, &buf, buf.len, 0) >= 0) continue;
        const err = errno();
        return if (err == c.EINTR and g_signals > 0) 0 else @intCast(err);
    }
}

fn startReader(r: *Rig, ready: *std.atomic.Value(bool)) c.pid_t {
    ready.store(false, .release);
    const pid = program(waitingRead, .{ at(r.mnt, "in.bin"), ready });
    awaitFlag(ready, "a reader never started");
    return pid;
}

fn isRunning(pid: c.pid_t) bool {
    var status: c_int = 0;
    return c.waitpid(pid, &status, c.WNOHANG) == 0;
}

/// The process sleeps in the kernel, in the call that waits for the mount.
fn awaitBlocked(pid: c.pid_t) void {
    var path_buf: [64:0]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/wchan", .{pid}, 0) catch unreachable;
    const until = nowMs() + WAIT_MS;
    while (nowMs() < until) {
        var buf: [128]u8 = undefined;
        const where = platform.readFileStart(path, &buf) orelse "";
        if (std.mem.indexOf(u8, where, "request_wait") != null or std.mem.indexOf(u8, where, "fuse") != null) return;
        _ = c.usleep(1_000);
    }
    fail("a program does not wait for the mount");
}

fn away(r: *Rig) void {
    const ready = cutrelay.shared(std.atomic.Value(bool)) orelse fail("shared memory");
    // Programs wait long here: what ends their wait is a signal or the unmount.
    if (!r.mount(r.sock, .{ .question_ms = 300, .work_ms = 600_000 })) fail("mount again");
    var before: c.struct_statvfs = undefined;
    if (c.statvfs(r.mnt.ptr, &before) != 0) fail("statfs");
    var readers: [4]c.pid_t = undefined;
    for (&readers) |*pid| pid.* = startReader(r, ready);
    r.killBroker();
    r.awaitState("connecting");
    for (readers) |pid| awaitBlocked(pid);

    stage("away: the desktop is not kept waiting");
    const from = nowMs();
    var after: c.struct_statvfs = undefined;
    var st: c.struct_stat = undefined;
    if (c.statvfs(r.mnt.ptr, &after) != 0 or after.f_blocks != before.f_blocks) fail("the free space is not remembered");
    if (c.stat(r.mnt.ptr, &st) != 0) fail("the mounted folder itself is not remembered");
    if (nowMs() - from > 1_000) fail("the free space took a second");
    if (c.stat(at(r.mnt, "nested/other").ptr, &st) != -1 or errno() != c.ETIMEDOUT) fail("a question was not given up");

    stage("away: signals");
    _ = c.kill(readers[0], c.SIGWINCH);
    _ = c.kill(readers[1], c.SIGINT);
    _ = c.kill(readers[2], c.SIGKILL);
    if (!exited(awaitExit(readers[1], "Ctrl+C does not end a wait"), 0)) fail("a reader was not interrupted");
    if (!c.WIFSIGNALED(awaitExit(readers[2], "a killed program stays"))) fail("a reader was not killed");
    if (!isRunning(readers[0])) fail("a harmless signal ended a wait");
    // The kernel tells of a program's first signal only.
    _ = c.kill(readers[0], c.SIGINT);
    if (!exited(awaitExit(readers[0], "Ctrl+C after another signal does not end a wait"), 0)) fail("a reader was not interrupted after another signal");

    stage("away: unmount while a program waits");
    if (!isRunning(readers[3])) fail("the last reader does not wait");
    fsmount.unmount(r.mnt.ptr);
    if (isMounted(r.mnt)) fail("the mount is still there");
    if (!exited(awaitExit(readers[3], "an unmount leaves a program waiting"), c.ENOTCONN)) fail("the waiting program got another error");
    r.awaitHelper(0);
    r.startBroker();

    stage("away: the limit");
    if (!r.mount(r.sock, .{ .question_ms = 300, .work_ms = 1_500, .handover_ms = 200 })) fail("mount for the limit");
    const patient = startReader(r, ready);
    r.killBroker();
    if (!exited(awaitExit(patient, "the limit does not end a wait"), c.ETIMEDOUT)) fail("a program that waited too long got another error");
    // Somebody asks, so the helper connects soon although its pauses have grown.
    r.startBroker();
    const until = nowMs() + WAIT_MS;
    while (c.stat(at(r.mnt, "in.bin").ptr, &st) != 0) {
        if (errno() != c.ETIMEDOUT) fail("another error while it comes back");
        if (nowMs() > until) fail("the mount does not come back");
        _ = c.usleep(20_000);
    }
    r.awaitState("connected");
    r.unmount();

    stage("away: the end");
    if (!r.mount(r.sock, .{ .question_ms = 100, .work_ms = 200, .handover_ms = 100, .give_up_ms = 400 })) fail("mount for the end");
    r.killBroker();
    r.awaitHelper(GAVE_UP);
    if (isMounted(r.mnt)) fail("a mount that gave up is still there");
    r.startBroker();
    _ = c.munmap(ready, @sizeOf(std.atomic.Value(bool)));
}

/// Opens, tells so, and writes when it is told to.
fn heldWrite(path: [:0]const u8, text: []const u8, off: c.off_t, open: *std.atomic.Value(bool), go: *std.atomic.Value(bool)) u8 {
    const fd = c.open(path.ptr, c.O_WRONLY | c.O_CLOEXEC);
    if (fd < 0) return @intCast(errno());
    open.store(true, .release);
    while (!go.load(.acquire)) _ = c.usleep(1_000);
    if (c.pwrite(fd, text.ptr, text.len, off) != @as(isize, @intCast(text.len))) {
        const err = errno();
        _ = c.close(fd);
        return @intCast(err);
    }
    return if (c.close(fd) == 0) 0 else @intCast(errno());
}

fn awaitFlag(flag: *std.atomic.Value(bool), comptime late: []const u8) void {
    const until = nowMs() + WAIT_MS;
    while (!flag.load(.acquire)) {
        if (nowMs() > until) fail(late);
        _ = c.usleep(1_000);
    }
}

/// What a descriptor of a process is, "socket:[12]" for one.
fn descriptor(buf: *[64]u8, pid: c.pid_t, name: []const u8) []const u8 {
    var dir_buf: [64]u8 = undefined;
    const fds = std.fmt.bufPrint(&dir_buf, "/proc/{d}/fd", .{pid}) catch unreachable;
    const n = c.readlink(at(fds, name).ptr, buf, buf.len);
    return if (n > 0) buf[0..@intCast(n)] else "";
}

/// An ssh or a daemon that the helper starts later must not inherit what the helper opened: a mount whose
/// /dev/fuse somebody else holds hangs every program for ever once the helper is gone.
fn noneInherited(r: *Rig) void {
    for (3..64) |fd| {
        var name_buf: [8]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "{d}", .{fd}) catch unreachable;
        var theirs_buf: [64]u8 = undefined;
        var ours_buf: [64]u8 = undefined;
        const theirs = descriptor(&theirs_buf, r.helper, name);
        // The rig forked the helper, so what both have came from the rig.
        if (theirs.len == 0 or std.mem.eql(u8, theirs, descriptor(&ours_buf, c.getpid(), name))) continue;
        var info_buf: [512]u8 = undefined;
        var path_buf: [64:0]u8 = undefined;
        const info = platform.readFileStart(std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/fdinfo/{d}", .{ r.helper, fd }, 0) catch unreachable, &info_buf) orelse continue;
        var fields = std.mem.tokenizeAny(u8, info[(std.mem.indexOf(u8, info, "flags:") orelse fail("fdinfo without flags")) + 6 ..], " \t\n");
        const flags = std.fmt.parseInt(u32, fields.next().?, 8) catch fail("fdinfo flags");
        if (flags & @as(u32, @intCast(c.O_CLOEXEC)) != 0) continue;
        std.debug.print(RIG ++ ": descriptor {d} is {s}\n", .{ fd, theirs });
        fail("the helper hands a descriptor on to what it starts");
    }
}

const Copy = struct {
    state: std.atomic.Value(enum(u8) { starting, no_namespace, holds, was_served }) = .init(.starting),
    read: std.atomic.Value(bool) = .init(false),
};

/// Has the mount in a namespace of its own, where nobody unmounts it, and a file open in it until it is told to read that.
fn holdCopy(mnt: []const u8, copy: *Copy) u8 {
    const linux = std.os.linux;
    // Private: an unmount on the machine is not repeated here.
    if (!userns.enter() or linux.errno(linux.mount(null, "/", null, linux.MS.REC | linux.MS.PRIVATE, 0)) != .SUCCESS) {
        copy.state.store(.no_namespace, .release);
        return 0;
    }
    const fd = c.open(at(mnt, "in.bin").ptr, DIRECT);
    if (fd < 0) return trouble("open a file in the copy");
    copy.state.store(.holds, .release);
    while (!copy.read.load(.acquire)) _ = c.usleep(1_000);
    var block: [4096]u8 align(4096) = undefined;
    if (c.pread(fd, &block, block.len, 0) != block.len or block[1] != blockByte(0, 1)) return trouble("read in the copy after the unmount");
    _ = c.close(fd);
    copy.state.store(.was_served, .release);
    while (true) _ = c.pause();
}

/// A container may keep a copy of the mount for as long as it runs. The helper ends all the same once nobody there works with it.
fn copied(r: *Rig) void {
    const LINGER_MS = 200;
    if (!r.mount(r.sock, .{ .linger_ms = LINGER_MS })) fail("mount to be copied");
    const copy = cutrelay.shared(Copy) orelse fail("shared memory");
    copy.* = .{};
    const holder = program(holdCopy, .{ r.mnt, copy });
    const until = nowMs() + WAIT_MS;
    while (copy.state.load(.acquire) == .starting) {
        if (nowMs() > until or !isRunning(holder)) fail("the copy was never made");
        _ = c.usleep(1_000);
    }
    if (copy.state.load(.acquire) == .no_namespace) {
        std.debug.print(RIG ++ ":   not run: this machine gives no namespace\n", .{});
        _ = awaitExit(holder, "a program without a namespace hangs");
        return r.unmount();
    }
    fsmount.unmount(r.mnt.ptr);
    if (isMounted(r.mnt)) fail("the mount is still there after the unmount");
    _ = c.usleep(4 * LINGER_MS * 1_000);
    if (!isRunning(r.helper)) fail("the helper left a program with an open file");
    copy.read.store(true, .release);
    r.awaitHelper(0);
    if (copy.state.load(.acquire) != .was_served) fail("the helper ended before the program in the copy was served");
    if (!isRunning(holder)) fail("the copy went before the helper");
    _ = c.kill(holder, c.SIGKILL);
    _ = awaitExit(holder, "the holder of the copy stays");
    _ = c.munmap(copy, @sizeOf(Copy));
}

const Inside = struct {
    there: std.atomic.Value(bool) = .init(false),
    ask: std.atomic.Value(bool) = .init(false),
};

/// Is in the mounted folder with nothing open, as a build between two steps, and asks for a file when it is told to.
fn askLater(mnt: []const u8, inside: *Inside) u8 {
    if (c.chdir(at(mnt, "").ptr) != 0) return trouble("go into the mounted folder");
    inside.there.store(true, .release);
    while (!inside.ask.load(.acquire)) _ = c.usleep(1_000);
    const fd = c.open("hello.txt", c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return trouble("open a file after the unmount");
    return if (c.close(fd) == 0) 0 else trouble("close a file after the unmount");
}

/// The time a program has after an unmount begins with the unmount, however long the mount was quiet before.
fn unmountedInUse(r: *Rig) void {
    // Nobody has asked this mount for anything yet, which is as quiet as it gets.
    if (!r.mount(r.sock, .{ .linger_ms = 10_000 })) fail("mount to be worked in");
    const inside = cutrelay.shared(Inside) orelse fail("shared memory");
    inside.* = .{};
    const worker = program(askLater, .{ r.mnt, inside });
    awaitFlag(&inside.there, "a program never came into the mounted folder");
    fsmount.unmount(r.mnt.ptr);
    if (isMounted(r.mnt)) fail("the mount is still there after the unmount");
    // For a helper that counts from before.
    _ = c.usleep(300_000);
    inside.ask.store(true, .release);
    if (!exited(awaitExit(worker, "a program in an unmounted folder hangs"), 0)) fail("a program was cut off right after the unmount (above)");
    r.awaitHelper(0);
    _ = c.munmap(inside, @sizeOf(Inside));
}

/// The daemon stops for a while without going away: a full disk that spins up, a network that is gone.
fn silent(r: *Rig) void {
    stage("silent: a write waits on its own connection");
    writeFile(r.src, "slow", "0123456789");
    if (!r.mount(r.sock, .{ .question_ms = 300, .work_ms = 600_000 })) fail("mount for the silence");
    const flags = cutrelay.shared([2]std.atomic.Value(bool)) orelse fail("shared memory");
    flags.* = @splat(.init(false));
    const patient = program(heldWrite, .{ at(r.mnt, "slow"), "ABC", 10, &flags[0], &flags[1] });
    awaitFlag(&flags[0], "the writer never opened its file");
    _ = c.kill(r.broker, c.SIGSTOP);
    flags[1].store(true, .release);
    r.awaitState("connecting");
    if (!isRunning(patient)) fail("a write was given up in a silence");
    _ = c.kill(r.broker, c.SIGCONT);
    if (!exited(awaitExit(patient, "the write hangs after the silence"), 0)) fail("the write failed after the silence");
    expectFile(r, "slow", "0123456789ABC", "the write after a silence");
    r.awaitState("connected");
    r.unmount();
}

/// A write that the program was told had failed reaches the daemon after all, behind the back of the new connection.
fn lateWrite(r: *Rig, relay: cutrelay.Relay) void {
    stage("silent: a write that comes late does not undo a newer one");
    writeFile(r.src, "slow", "0123456789");
    const fd = c.open(at(r.mnt, "slow").ptr, c.O_WRONLY | c.O_CLOEXEC);
    if (fd < 0) fail("open slow");
    relay.arm(.hold, "write", false);
    if (c.pwrite(fd, "late", 4, 0) != -1 or errno() != c.ETIMEDOUT) fail("a silent write did not time out");
    _ = c.close(fd);
    r.awaitState("connected");
    // The old connection may still deliver, so the file takes no change yet, and other files do.
    const slow = at(r.mnt, "slow");
    if (oneWrite(slow, c.O_WRONLY, "new!", 0) != c.EIO) fail("a file took a write that an older one could undo");
    if (oneWrite(at(r.mnt, "quick"), c.O_WRONLY | c.O_CREAT, "quick", 0) != 0) fail("a silent write holds up other files");
    expectFile(r, "slow", "0123456789", "the file while a write is under way");
    relay.release();
    const until = nowMs() + WAIT_MS;
    while (oneWrite(slow, c.O_WRONLY, "new!", 0) != 0) {
        if (nowMs() > until) fail("the file never takes a write again");
        _ = c.usleep(10_000);
    }
    expectFile(r, "slow", "new!456789", "the newer write");
}

fn basics(allocator: std.mem.Allocator, src: []const u8, mnt: []const u8) void {
    // ── readdir sees the source tree ───────────────────────────
    std.debug.print("smoke-fuse: stage readdir\n", .{});
    {
        var found_hello = false;
        var found_sub = false;
        var z: [4096]u8 = undefined;
        const dir = c.opendir(pathz.pathZ(&z, mnt) catch unreachable) orelse fail("opendir mnt");
        while (c.readdir(dir)) |de| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
            if (std.mem.eql(u8, name, "hello.txt")) found_hello = true;
            if (std.mem.eql(u8, name, "subdir")) found_sub = true;
        }
        _ = c.closedir(dir);
        if (!found_hello or !found_sub) fail("readdir missing entries");
    }

    // Long names force multiple READDIR pages while each unlink produces a delta.
    std.debug.print("smoke-fuse: stage readdir-unlink\n", .{});
    {
        var source_buf: [4096:0]u8 = undefined;
        const source_dir = std.fmt.bufPrintSentinel(&source_buf, "{s}/enumerate", .{src}, 0) catch unreachable;
        if (c.mkdir(source_dir.ptr, 0o700) != 0) fail("enumeration fixture mkdir");
        const padding = @as([96]u8, @splat('x'));
        for (0..500) |i| {
            var name_buf: [128]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "file-{d:0>4}-{s}", .{ i, padding }) catch unreachable;
            writeFile(source_dir, name, "");
        }
        var mounted_buf: [4096:0]u8 = undefined;
        const mounted_dir = std.fmt.bufPrintSentinel(&mounted_buf, "{s}/enumerate", .{mnt}, 0) catch unreachable;
        const dir = c.opendir(mounted_dir.ptr) orelse fail("enumeration fixture opendir");
        defer _ = c.closedir(dir);
        var removed: usize = 0;
        while (c.readdir(dir)) |entry| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.*.d_name)));
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            var file_buf: [4096:0]u8 = undefined;
            const file = std.fmt.bufPrintSentinel(&file_buf, "{s}/{s}", .{ mounted_dir, name }, 0) catch unreachable;
            if (c.unlink(file.ptr) != 0) fail("unlink enumerated file");
            removed += 1;
        }
        if (removed != 500) fail("readdir skipped entries after an unlink");
        c.rewinddir(dir);
        while (c.readdir(dir)) |entry| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.*.d_name)));
            if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, ".."))
                fail("rewind did not refresh the directory snapshot");
        }
        if (c.rmdir(mounted_dir.ptr) != 0) fail("enumerated directory was not emptied");
    }

    // ── read content (small + multi-chunk) ─────────────────────
    std.debug.print("smoke-fuse: stage read\n", .{});
    {
        var pb: [4096]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "{s}/hello.txt", .{mnt}) catch unreachable;
        const got = readFileAlloc(allocator, p) orelse fail("read hello");
        defer allocator.free(got);
        if (!std.mem.eql(u8, got, "content over fuse\n")) fail("hello content");

        const pb2 = std.fmt.bufPrint(&pb, "{s}/big.bin", .{mnt}) catch unreachable;
        const big = readFileAlloc(allocator, pb2) orelse fail("read big");
        defer allocator.free(big);
        if (big.len != 256 * 1024) fail("big size");
        for (big, 0..) |b, i| {
            if (b != @as(u8, @truncate(i *% 7 +% 3))) fail("big content");
        }
    }

    // ── nested lookup ──────────────────────────────────────────
    std.debug.print("smoke-fuse: stage nested\n", .{});
    {
        var pb: [4096]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "{s}/subdir/nested.txt", .{mnt}) catch unreachable;
        const got = readFileAlloc(allocator, p) orelse fail("read nested");
        defer allocator.free(got);
        if (!std.mem.eql(u8, got, "deep\n")) fail("nested content");
    }

    // ── write through the mount → appears in the source dir ───
    std.debug.print("smoke-fuse: stage write\n", .{});
    {
        writeFile(mnt, "written.txt", "written through fuse\n");
        var pb: [4096]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "{s}/written.txt", .{src}) catch unreachable;
        const got = readFileAlloc(allocator, p) orelse fail("written missing in src");
        defer allocator.free(got);
        if (!std.mem.eql(u8, got, "written through fuse\n")) fail("written content");
    }

    // ── mkdir / rename / unlink / symlink+readlink ─────────────
    std.debug.print("smoke-fuse: stage verbs\n", .{});
    {
        var z: [4096]u8 = undefined;
        var pb: [4096]u8 = undefined;
        const nd = std.fmt.bufPrint(&pb, "{s}/newdir", .{mnt}) catch unreachable;
        if (c.mkdir(pathz.pathZ(&z, nd) catch unreachable, 0o755) != 0) fail("mkdir via fuse");
        var pb2: [4096]u8 = undefined;
        const rd = std.fmt.bufPrint(&pb2, "{s}/renamed", .{mnt}) catch unreachable;
        var z2: [4096]u8 = undefined;
        if (c.rename(pathz.pathZ(&z, nd) catch unreachable, pathz.pathZ(&z2, rd) catch unreachable) != 0)
            fail("rename via fuse");
        var pb3: [4096]u8 = undefined;
        const srcrd = std.fmt.bufPrint(&pb3, "{s}/renamed", .{src}) catch unreachable;
        var st: c.struct_stat = undefined;
        if (c.stat(pathz.pathZ(&z, srcrd) catch unreachable, &st) != 0) fail("renamed dir missing in src");

        const ln = std.fmt.bufPrint(&pb3, "{s}/lnk", .{mnt}) catch unreachable;
        if (c.symlink("hello.txt", pathz.pathZ(&z, ln) catch unreachable) != 0) fail("symlink via fuse");
        var tgt: [256]u8 = undefined;
        const tn = c.readlink(pathz.pathZ(&z, ln) catch unreachable, &tgt, tgt.len);
        if (tn <= 0 or !std.mem.eql(u8, tgt[0..@intCast(tn)], "hello.txt")) fail("readlink via fuse");
        if (c.unlink(pathz.pathZ(&z, ln) catch unreachable) != 0) fail("unlink via fuse");
        if (c.rmdir(pathz.pathZ(&z2, rd) catch unreachable) != 0) fail("rmdir via fuse");
    }

    std.debug.print("smoke-fuse: stage hardlink-rename\n", .{});
    {
        writeFile(src, "hardlink-a", "hardlink content\n");
        var source_a: [4096:0]u8 = undefined;
        var source_b: [4096:0]u8 = undefined;
        const a = std.fmt.bufPrintSentinel(&source_a, "{s}/hardlink-a", .{src}, 0) catch unreachable;
        const b = std.fmt.bufPrintSentinel(&source_b, "{s}/hardlink-b", .{src}, 0) catch unreachable;
        if (c.link(a.ptr, b.ptr) != 0) fail("hardlink fixture");
        var mount_a: [4096:0]u8 = undefined;
        var mount_b: [4096:0]u8 = undefined;
        const ma = std.fmt.bufPrintSentinel(&mount_a, "{s}/hardlink-a", .{mnt}, 0) catch unreachable;
        const mb = std.fmt.bufPrintSentinel(&mount_b, "{s}/hardlink-b", .{mnt}, 0) catch unreachable;
        const fa = c.open(ma.ptr, c.O_RDONLY | c.O_CLOEXEC);
        if (fa < 0) fail("open first hardlink");
        defer _ = c.close(fa);
        const fb = c.open(mb.ptr, c.O_RDONLY | c.O_CLOEXEC);
        if (fb < 0) fail("open second hardlink");
        defer _ = c.close(fb);
        if (c.rename(ma.ptr, mb.ptr) != 0) fail("rename hardlink onto alias");
        for ([_]c_int{ fa, fb }) |file| {
            var buf: [32]u8 = undefined;
            const n = c.pread(file, &buf, buf.len, 0);
            if (n != "hardlink content\n".len or !std.mem.eql(u8, buf[0..@intCast(n)], "hardlink content\n"))
                fail("hardlink rename invalidated a live handle");
        }
        var sa: c.struct_stat = undefined;
        var sb: c.struct_stat = undefined;
        if (c.stat(a.ptr, &sa) != 0 or c.stat(b.ptr, &sb) != 0 or sa.st_ino != sb.st_ino)
            fail("hardlink rename changed the backing paths");
        // Attribute revalidation must still resolve each old node id.
        if (c.fstat(fa, &sa) != 0 or c.fstat(fb, &sb) != 0)
            fail("hardlink rename lost an open node");
    }

    // ── O_TRUNC rewrite keeps content coherent ─────────────────
    std.debug.print("smoke-fuse: stage trunc\n", .{});
    {
        writeFile(mnt, "hello.txt", "replaced\n");
        var pb: [4096]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "{s}/hello.txt", .{src}) catch unreachable;
        const got = readFileAlloc(allocator, p) orelse fail("replaced missing");
        defer allocator.free(got);
        if (!std.mem.eql(u8, got, "replaced\n")) fail("replaced content");
    }
}

const PARTS = @import("smoke/partlist.zig").Of("fuse", *const fn (*Rig) void, &.{ .{ "SILENT", silentHost }, .{ "WAITS", waits }, .{ "FILES", files }, .{ "AWAY", hostAway } });
pub const SUITE = PARTS.suite;

pub fn main(init: std.process.Init.Minimal) u8 {
    if (parts.wanted(PARTS.suite)) return parts.run(PARTS.suite, init.args.vector);
    const part = PARTS.mine() orelse fail("no part of that name");
    // Teardown races (daemon gone before the last conn writes) must
    // surface as EPIPE, not kill the smoke. Same idiom as mux_main.
    platform.ignoreSigpipe();
    if (!haveFuse()) {
        std.debug.print("smoke-fuse: SKIP (no fusermount3 / /dev/fuse)\n", .{});
        return 0;
    }
    var gpa_state: std.heap.DebugAllocator(.{ .safety = true }) = .{};
    defer if (gpa_state.deinit() == .leak) {
        std.debug.print("smoke-fuse: FAIL — leaked memory\n", .{});
        std.process.exit(1);
    };

    var dir_buf: [64]u8 = undefined;
    const dir = std.fmt.bufPrint(&dir_buf, "/tmp/sketerm-smoke-fuse-{d}", .{c.getpid()}) catch unreachable;
    var bufs: [3][128:0]u8 = undefined;
    var r: Rig = .{
        .allocator = gpa_state.allocator(),
        .dir = dir,
        .sock = std.fmt.bufPrintSentinel(&bufs[0], "{s}/mux.sock", .{dir}, 0) catch unreachable,
        .src = std.fmt.bufPrintSentinel(&bufs[1], "{s}/src", .{dir}, 0) catch unreachable,
        .mnt = std.fmt.bufPrintSentinel(&bufs[2], "{s}/mnt", .{dir}, 0) catch unreachable,
    };
    _ = c.umask(0o022);
    if (c.mkdir(at(dir, "").ptr, 0o700) != 0) fail("make the folder");
    for ([_][]const u8{ "src", "src/subdir", "mnt" }) |name| if (c.mkdir(at(dir, name).ptr, 0o755) != 0) fail("make a folder");
    g_mnt = r.mnt;
    if (!lifetime.arm()) fail("lifetime fence");
    r.startBroker();

    writeFile(r.src, "hello.txt", "content over fuse\n");
    writeFile(r.src, "subdir/nested.txt", "deep\n");
    // A file bigger than one FUSE read for the ranged-read path.
    {
        var big: [256 * 1024]u8 = undefined;
        for (&big, 0..) |*b, i| b.* = @truncate(i *% 7 +% 3);
        writeFile(r.src, "big.bin", &big);
    }
    {
        const input = r.allocator.alloc(u8, BLOCKS * BLOCK) catch fail("memory");
        defer r.allocator.free(input);
        for (input, 0..) |*b, i| b.* = blockByte(i / BLOCK, i % BLOCK);
        writeFile(r.src, "in.bin", input);
    }

    if (!r.mount(r.sock, .{})) {
        std.debug.print("smoke-fuse: SKIP (fusermount3 present but mount denied)\n", .{});
        r.stopBroker();
        muxrig.tidy(RIG, dir);
        return 0;
    }
    var state_buf: [64]u8 = undefined;
    if (!std.mem.eql(u8, r.state(&state_buf), "connected")) fail("the state of a connected mount");
    part(&r);

    r.stopBroker();
    // Never delete through a mount: what is behind it is not ours.
    if (isMounted(r.mnt)) fail("the mount is still there at the end");
    muxrig.tidy(RIG, dir);
    std.debug.print("smoke-fuse: OK\n", .{});
    return 0;
}

/// Everything that is done to files, on a connection that breaks and one that does not.
fn files(r: *Rig) void {
    noneInherited(r);
    basics(r.allocator, r.src, r.mnt);
    stage("a name whose file was deleted on the other side");
    madeAgain(r);
    madeAgainAfterLook(r);
    stage("a tree that is deleted on the other side while a program is in it");
    walked(r);
    stage("a file that is replaced while others open it");
    savedOver(r);

    stage("handover under load");
    underLoad(r, .handover);
    stage("killed daemon under load");
    underLoad(r, .kill);

    const relay = behindRelay(r, .{});
    stage("lost answers");
    lostAnswers(r, relay);
    poison(r, relay);
    stage("permissions of new files");
    permissions(r, relay, false);
    stage("permissions of new files, older daemon");
    permissions(r, relay, true);
    narrowing(r, relay);
    stage("files changed meanwhile");
    meanwhile(r, relay);
    r.unmount();
    relay.stop();
}

/// A host whose answer to a write does not come, until the connection counts as lost.
fn silentHost(r: *Rig) void {
    const relay = behindRelay(r, .{ .question_ms = 300, .work_ms = 11_000 });
    lateWrite(r, relay);
    r.unmount();
    relay.stop();
}

/// Programs that wait for the mount, and what must not wait for them.
fn waits(r: *Rig) void {
    r.unmount();
    silent(r);
    stage("a copy of the mount in another namespace");
    copied(r);
    stage("an unmount while a program works there");
    unmountedInUse(r);
}

fn hostAway(r: *Rig) void {
    r.unmount();
    away(r);
}

/// Mount again, through a relay that can cut the connection.
fn behindRelay(r: *Rig, limits: outage.Limits) cutrelay.Relay {
    r.unmount();
    const relay = cutrelay.Relay.start(at(r.dir, "relay.sock"), r.sock) catch fail("start the relay");
    if (!r.mount(at(r.dir, "relay.sock"), limits)) fail("mount over the relay");
    return relay;
}
