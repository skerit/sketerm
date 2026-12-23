const std = @import("std");
const c = @import("../c.zig").c;
const launch = @import("../agent/launch.zig");
const pathz = @import("../util/pathz.zig");
const strz = @import("../util/strz.zig");

/// Return the daemon account's configured login shell instead of its inherited environment hint.
pub fn accountLoginShell() []const u8 {
    if (c.getpwuid(c.geteuid())) |pw| {
        if (pw.*.pw_shell) |raw| {
            const shell = std.mem.span(raw);
            if (shell.len > 0) return shell;
        }
    }
    if (c.getenv("SHELL")) |raw| {
        const shell = std.mem.span(raw);
        if (shell.len > 0) return shell;
    }
    return "/bin/sh";
}

/// Account-shell launcher understood by old daemons that lack passwd lookup.
pub const remote_login_argv = [_][]const u8{
    "/bin/sh",
    "-c",
    \\shell=''
    \\if [ -n "${SKETERM_REMOTE_SHELL:-}" ] && [ -x "$SKETERM_REMOTE_SHELL" ]; then
    \\  shell=$SKETERM_REMOTE_SHELL
    \\elif command -v getent >/dev/null 2>&1; then
    \\  shell=$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f7)
    \\elif command -v dscl >/dev/null 2>&1; then
    \\  shell=$(dscl . -read "/Users/$USER" UserShell 2>/dev/null | cut -d' ' -f2-)
    \\fi
    \\if [ -z "$shell" ] || [ ! -x "$shell" ]; then shell=${SHELL:-/bin/sh}; fi
    \\if [ ! -x "$shell" ]; then shell=/bin/sh; fi
    \\login=${SKETERM_REMOTE_LOGIN:-1}
    \\unset SKETERM_REMOTE_SHELL
    \\unset SKETERM_REMOTE_LOGIN
    \\export SHELL="$shell"
    \\if [ "$login" = 0 ]; then exec "$shell"; fi
    \\exec "$shell" -l
};

/// The most bytes of a command that `list` shows. A worker's whole adoption record, this
/// command in it, has to fit one control datagram of a broker as old as adoption.
pub const LISTED_ARGV_MAX: usize = 4096;
const CUT = "\u{2026}";

/// The command a session was spawned with, as its `list` entry shows it and owned by
/// `allocator` (`freeArgv`): empty for the account's own shell in whatever way a client asked for
/// it, and without the wrapper sketerm starts an agent under.
/// @param accountShell asked only when `argv` could name that shell.
pub fn listedArgv(allocator: std.mem.Allocator, argv: []const []const u8, accountShell: *const fn () []const u8) error{OutOfMemory}![]const []const u8 {
    const own = launch.appArgv(argv);
    if (own.len == 0 or opensRemoteShell(own)) return &.{};
    if (own.len == 1 and sameShell(own[0], accountShell())) return &.{};
    return clipArgv(allocator, own);
}

/// `argv` as valid UTF-8 and within `LISTED_ARGV_MAX`, owned by `allocator` (`freeArgv`). One
/// that is longer ends in an ellipsis: it is there to be read, not to be run again.
pub fn clipArgv(allocator: std.mem.Allocator, argv: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |arg| allocator.free(arg);
        out.deinit(allocator);
    }
    var room = LISTED_ARGV_MAX;
    for (argv) |arg| {
        const whole = arg.len <= room;
        const text = if (whole) arg else strz.clipUtf8(arg, room -| CUT.len);
        const copy = try allocator.alloc(u8, text.len + if (whole) 0 else CUT.len);
        errdefer allocator.free(copy);
        _ = strz.displayText(copy, text);
        if (!whole) @memcpy(copy[text.len..], CUT);
        try out.append(allocator, copy);
        if (!whole) break;
        room -= arg.len;
    }
    return out.toOwnedSlice(allocator);
}

pub fn freeArgv(allocator: std.mem.Allocator, argv: []const []const u8) void {
    for (argv) |arg| allocator.free(arg);
    allocator.free(argv);
}

/// `remote_login_argv`, or what an older client sent for it.
fn opensRemoteShell(argv: []const []const u8) bool {
    return argv.len == remote_login_argv.len and std.mem.eql(u8, argv[0], remote_login_argv[0]) and
        std.mem.eql(u8, argv[1], remote_login_argv[1]) and isLauncher(argv[2]);
}

/// Whether the command line `text` of an `sh -c`, or its start, is that launcher at work.
pub fn isLauncher(text: []const u8) bool {
    return std.mem.indexOf(u8, text, "SKETERM_REMOTE_SHELL") != null;
}

/// Whether `given` starts the shell `account`: `/usr/bin/bash` is `/bin/bash` where one folder
/// links to the other. A busybox shares one file between shells, so the name counts too.
fn sameShell(given: []const u8, account: []const u8) bool {
    if (std.mem.eql(u8, given, account)) return true;
    if (!std.mem.eql(u8, pathz.baseName(given), pathz.baseName(account))) return false;
    // A bare name is looked up in PATH.
    if (std.mem.indexOfScalar(u8, given, '/') == null) return true;
    var a: c.struct_stat = undefined;
    var b: c.struct_stat = undefined;
    var z: [4096]u8 = undefined;
    if (c.stat(pathz.pathZ(&z, given) catch return false, &a) != 0) return false;
    if (c.stat(pathz.pathZ(&z, account) catch return false, &b) != 0) return false;
    return a.st_dev == b.st_dev and a.st_ino == b.st_ino;
}

const t = std.testing;

fn binSh() []const u8 {
    return "/bin/sh";
}

fn expectListed(want: []const []const u8, argv: []const []const u8) !void {
    const got = try listedArgv(t.allocator, argv, binSh);
    defer freeArgv(t.allocator, got);
    try t.expectEqual(want.len, got.len);
    for (want, got) |w, g| try t.expectEqualStrings(w, g);
}

test "a listed command is empty for the account's shell, however it was asked for" {
    try expectListed(&.{}, &.{});
    try expectListed(&.{}, &.{"/bin/sh"});
    try expectListed(&.{}, &.{"sh"});
    try expectListed(&.{}, &remote_login_argv);
    // An older client's launcher reads differently and means the same.
    try expectListed(&.{}, &.{ "/bin/sh", "-c", "s=${SKETERM_REMOTE_SHELL:-$SHELL}; exec \"$s\" -l" });
    // The same file under another folder, where /bin is a link.
    var other: [4096]u8 = undefined;
    if (c.realpath("/bin/sh", &other)) |real| {
        const path = std.mem.span(@as([*:0]const u8, @ptrCast(real)));
        const file = pathz.baseName(path);
        if (std.mem.eql(u8, file, "sh")) try expectListed(&.{}, &.{path});
    }
    // Anything else is a command, another shell too.
    try expectListed(&.{"/nowhere/sh"}, &.{"/nowhere/sh"});
    try expectListed(&.{"/usr/bin/fish"}, &.{"/usr/bin/fish"});
    try expectListed(&.{ "/bin/sh", "-c", "make" }, &.{ "/bin/sh", "-c", "make" });
    try expectListed(&.{ "nvim", "a b" }, &.{ "nvim", "a b" });
}

test "a listed command leaves out the wrapper an agent starts under" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const argv = try launch.withUnsetEnv(arena_state.allocator(), &.{"CLAUDE*"}, &.{}, &.{ "claude", "--resume" });
    try t.expect(argv.len > 2);
    try expectListed(&.{ "claude", "--resume" }, argv);
}

test "a listed command stays text and within its size, and says that it was cut" {
    try expectListed(&.{ "vim", "caf?.txt" }, &.{ "vim", "caf\xe9.txt" });
    const long = try t.allocator.alloc(u8, LISTED_ARGV_MAX);
    defer t.allocator.free(long);
    @memset(long, 'x');
    const got = try listedArgv(t.allocator, &.{ "sh", "-c", long, "after" }, binSh);
    defer freeArgv(t.allocator, got);
    try t.expectEqual(@as(usize, 3), got.len);
    try t.expect(std.mem.endsWith(u8, got[2], "x" ++ CUT));
    try t.expectEqual(LISTED_ARGV_MAX, got[0].len + got[1].len + got[2].len);
    // Read back off the wire it is the same again, and exactly full is not cut.
    const again = try clipArgv(t.allocator, got);
    defer freeArgv(t.allocator, again);
    for (got, again) |a, b| try t.expectEqualStrings(a, b);
    const full = try clipArgv(t.allocator, &.{long});
    defer freeArgv(t.allocator, full);
    try t.expectEqualStrings(long, full[0]);
    const over = try clipArgv(t.allocator, &.{ long, "y" });
    defer freeArgv(t.allocator, over);
    try t.expectEqualStrings(CUT, over[1]);
}

test "a listed command frees what it copied when memory runs out" {
    try t.checkAllAllocationFailures(@import("../util/testalloc.zig").no_resize, struct {
        fn run(allocator: std.mem.Allocator) !void {
            const got = try listedArgv(allocator, &.{ "make", "-j8", "all" }, binSh);
            freeArgv(allocator, got);
        }
    }.run, .{});
}

test "remote login launcher resolves the account shell and execs it as login" {
    try std.testing.expectEqualStrings("/bin/sh", remote_login_argv[0]);
    try std.testing.expect(std.mem.indexOf(u8, remote_login_argv[2], "SKETERM_REMOTE_SHELL") != null);
    try std.testing.expect(std.mem.indexOf(u8, remote_login_argv[2], "SKETERM_REMOTE_LOGIN") != null);
    try std.testing.expect(std.mem.indexOf(u8, remote_login_argv[2], "getent passwd") != null);
    try std.testing.expect(std.mem.indexOf(u8, remote_login_argv[2], "exec \"$shell\" -l") != null);
}

test "account login shell comes from passwd when available" {
    if (c.getpwuid(c.geteuid())) |pw| {
        if (pw.*.pw_shell) |raw| {
            const expected = std.mem.span(raw);
            if (expected.len > 0) try std.testing.expectEqualStrings(expected, accountLoginShell());
        }
    }
}
