//! `zig build smoke-unit-screen`: the unit tests that need a screen, on one of their own.
//!
//! Menus, popovers and the clipboard cannot be tested without a display, and a test must not
//! put things on the user's: such a test asks for a variable of `ASKS` and is skipped without
//! it. Here the test program runs with all of them, in a display session with a viewer. Only
//! what lies below `ui`: the rest has nothing to gain from a screen.

const std = @import("std");
const c = @import("c.zig").c;
const rig = @import("smoke/guirig.zig");

const ASKS = [_][*:0]const u8{
    "SKETERM_TEST_BROWSER_UI",
    "SKETERM_TEST_FILE_CLIPBOARD",
    "SKETERM_TEST_FILE_CONFLICT",
    "SKETERM_TEST_POPOVER_LIFETIME",
    "SKETERM_TEST_TAB_ACTIVITY",
};

var tests: ?[*:0]const u8 = null;

pub fn main(init: std.process.Init.Minimal) !u8 {
    const argv = init.args.vector;
    for (argv, 0..) |arg, i| {
        if (i + 1 < argv.len and std.mem.eql(u8, std.mem.span(arg), "--tests")) tests = argv[i + 1];
    }
    return rig.main(init, "unit-screen", run);
}

fn run() !void {
    const program = tests orelse return rig.fail("--tests names no test program", .{});
    try rig.open("1280x800");
    for (ASKS) |ask| _ = c.setenv(ask, "1", 1);
    const child = try rig.spawn(&.{ program, "--only=ui." }, &.{});
    var status: c_int = 0;
    var wait = rig.within(90_000);
    while (wait.more()) {
        if (rig.isOver(child, &status)) break;
    } else return rig.fail("the tests did not end", .{});
    if (status != 0) return rig.fail("the tests ended with status {d}", .{status});
    rig.say("PASS: the unit tests that need a screen", .{});
}
