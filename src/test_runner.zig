//! Zig's own test runner for a share of the tests, with folders of its own.
//! `--share=2/4` leaves every fourth test, from the second on: build.zig starts
//! one process per share, side by side. The compiler's runner does everything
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
        const flag = "--share=";
        if (std.mem.startsWith(u8, std.mem.span(arg), flag)) {
            take(std.mem.span(arg)[flag.len..]);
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

fn wrong(text: []const u8) noreturn {
    std.process.fatal("--share={s}: expected something like 2/4", .{text});
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
extern "c" fn atexit(function: *const fn () callconv(.c) void) c_int;

var folder = "/tmp/sktest-XXXXXX".*;
var owner: std.c.pid_t = 0;

/// The daemons, locks and records of a test must meet neither those of another
/// share nor the user's: the runtime and state folders are this process's own,
/// there is no session bus, and the shells a test starts write no history.
fn ownFolders() void {
    if (mkdtemp(&folder) == null) std.process.fatal("no test folder in /tmp", .{});
    owner = std.c.getpid();
    _ = setenv("XDG_RUNTIME_DIR", &folder, 1);
    _ = setenv("XDG_STATE_HOME", &folder, 1);
    _ = setenv("DBUS_SESSION_BUS_ADDRESS", "disabled:", 1);
    _ = setenv("HISTFILE", "", 1);
    _ = atexit(removeFolders);
}

fn removeFolders() callconv(.c) void {
    if (std.c.getpid() != owner) return; // a fork that left through exit()
    std.Io.Dir.cwd().deleteTree(std.Io.Threaded.global_single_threaded.io(), &folder) catch {};
}
