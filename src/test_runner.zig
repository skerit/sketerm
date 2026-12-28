//! Zig's own test runner for a share of the tests, with folders of its own.
//! `--share=2/4` leaves every fourth test, from the second on: build.zig starts
//! one process per share, side by side. `--only=ui.` leaves those whose names
//! begin so. The compiler's runner does everything
//! else, so leak checks, seeds and what a failure or a crash says are standard.
const std = @import("std");
const builtin = @import("builtin");
const standard = @import("standard_test_runner");

pub const std_options = standard.std_options;
pub const fuzz = standard.fuzz;

pub fn main(init: std.process.Init.Minimal) void {
    @disableInstrumentation();
    var rest = init;
    // The standard runner refuses an argument it does not know.
    var args: [16][*:0]const u8 = undefined;
    var count: usize = 0;
    for (init.args.vector) |arg| {
        const share = "--share=";
        const only = "--only=";
        if (std.mem.startsWith(u8, std.mem.span(arg), share)) {
            take(std.mem.span(arg)[share.len..]);
        } else if (std.mem.startsWith(u8, std.mem.span(arg), only)) {
            takeNamed(std.mem.span(arg)[only.len..]);
        } else {
            args[count] = arg;
            count += 1;
        }
    }
    rest.args.vector = args[0..count];
    ownFolders();
    standard.main(rest);
}

fn take(text: []const u8) void {
    const slash = std.mem.indexOfScalar(u8, text, '/') orelse wrong(text);
    const share = std.fmt.parseUnsigned(usize, text[0..slash], 10) catch wrong(text);
    const shares = std.fmt.parseUnsigned(usize, text[slash + 1 ..], 10) catch wrong(text);
    if (share == 0 or share > shares) wrong(text);
    const all = builtin.test_functions;
    const mine = std.heap.page_allocator.alloc(@TypeOf(all[0]), all.len / shares + 1) catch @panic("OOM");
    var count: usize = 0;
    var i = share - 1;
    while (i < all.len) : (i += shares) {
        mine[count] = all[i];
        count += 1;
    }
    builtin.test_functions = mine[0..count];
}

/// None at all is an error: a prefix that no longer fits would pass unseen.
fn takeNamed(prefix: []const u8) void {
    const all = builtin.test_functions;
    const mine = std.heap.page_allocator.alloc(@TypeOf(all[0]), all.len) catch @panic("OOM");
    var count: usize = 0;
    for (all) |it| if (std.mem.startsWith(u8, it.name, prefix)) {
        mine[count] = it;
        count += 1;
    };
    if (count == 0) std.process.fatal("--only={s}: no test has such a name", .{prefix});
    builtin.test_functions = mine[0..count];
}

fn wrong(text: []const u8) noreturn {
    std.process.fatal("--share={s}: expected something like 2/4", .{text});
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
extern "c" fn atexit(function: *const fn () callconv(.c) void) c_int;
extern "c" fn kill(pid: c_int, sig: c_int) c_int;
extern "c" fn remove(path: [*:0]const u8) c_int;
extern "c" fn nftw(path: [*:0]const u8, visit: *const fn ([*:0]const u8, *const anyopaque, c_int, *anyopaque) callconv(.c) c_int, open_max: c_int, flags: c_int) c_int;

const io = std.Io.Threaded.global_single_threaded.io();
var folder_buf: [64]u8 = undefined;
var folder: [:0]u8 = undefined;
var owner: c_int = 0;

/// The daemons, locks and records of a test must meet neither those of another
/// share nor the user's: the runtime and state folders are this process's own,
/// there is no session bus, and the shells a test starts write no history.
fn ownFolders() void {
    sweepCrashed();
    owner = std.c.getpid();
    folder = std.fmt.bufPrintSentinel(&folder_buf, "/tmp/sktest-{d}-XXXXXX", .{owner}, 0) catch unreachable;
    if (mkdtemp(folder.ptr) == null) std.process.fatal("no test folder in /tmp", .{});
    _ = setenv("XDG_RUNTIME_DIR", folder.ptr, 1);
    _ = setenv("XDG_STATE_HOME", folder.ptr, 1);
    _ = setenv("DBUS_SESSION_BUS_ADDRESS", "disabled:", 1);
    _ = setenv("HISTFILE", "", 1);
    _ = atexit(removeFolder);
}

/// The empty folders of test processes that crashed; rmdir takes no other.
fn sweepCrashed() void {
    var tmp = std.Io.Dir.openDirAbsolute(io, "/tmp", .{ .iterate = true }) catch return;
    defer tmp.close(io);
    var it = tmp.iterate();
    while (it.next(io) catch null) |entry| {
        var parts = std.mem.splitScalar(u8, entry.name, '-');
        if (!std.mem.eql(u8, parts.first(), "sktest")) continue;
        const pid = std.fmt.parseInt(c_int, parts.next() orelse continue, 10) catch continue;
        if (pid <= 0 or std.posix.errno(kill(pid, 0)) != .SRCH) continue;
        tmp.deleteDir(io, entry.name) catch {};
    }
}

/// A test may have mounted something below its folder, and here that can be the
/// user's own disk: nothing is removed then. Should /proc/mounts miss one, the
/// walk itself stays on the folder's file system.
fn removeFolder() callconv(.c) void {
    if (std.c.getpid() != owner) return; // a fork that left through exit()
    if (mountedInside()) return std.debug.print("test runner: something is, or may be, mounted in {s}: left as it is\n", .{folder});
    const phys = 1;
    const mount = 2;
    const depth = if (builtin.os.tag.isDarwin()) 4 else 8;
    _ = nftw(folder.ptr, removeOne, 16, phys | mount | depth);
    if (std.posix.errno(std.c.access(folder.ptr, 0)) != .NOENT) std.debug.print("test runner: could not remove all of {s}\n", .{folder});
}

fn removeOne(path: [*:0]const u8, _: *const anyopaque, _: c_int, _: *anyopaque) callconv(.c) c_int {
    _ = remove(path);
    return 0;
}

/// Also when it cannot be told. Not through std's `readFileAlloc`: a file of
/// /proc says it holds 0 bytes, and that is what one gets.
fn mountedInside() bool {
    if (builtin.os.tag != .linux) return false;
    const file = std.c.fopen("/proc/mounts", "r") orelse return true;
    defer _ = std.c.fclose(file);
    const buf = std.heap.page_allocator.alloc(u8, 4 << 20) catch return true;
    const mounts = buf[0..std.c.fread(buf.ptr, 1, buf.len, file)];
    return mounts.len == 0 or mounts.len == buf.len or std.mem.indexOf(u8, mounts, folder["/tmp".len..]) != null;
}
