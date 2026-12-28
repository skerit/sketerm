//! Locating the `sketerm-webengine` helper binary — shared by the GUI
//! face (src/ui/webface.zig) and the headless MCP driver
//! (src/ipc/webdrive.zig), so the two can never disagree on which
//! helper they run. GTK-free: libc + platform only.

const std = @import("std");
const c = @import("../c.zig").c;
const platform = @import("../util/platform.zig");

pub const HELPER_NAME = "sketerm-webengine";

/// The helper to run in a source checkout after `zig build web`. A Mac runs
/// only the bundle (docs/cef-macos.md), not the loose binary in `zig-out/bin`.
pub const CHECKOUT_BIN = if (platform.is_macos) "zig-out/" ++ BUNDLED else "zig-out/bin/" ++ HELPER_NAME;
const BUNDLED = HELPER_NAME ++ ".app/Contents/MacOS/" ++ HELPER_NAME;

/// Where it is looked for, relative to the directory of our own executable:
/// the installed layout and a `zig build` tree, then a dev run straight out
/// of a source checkout, where the GUI was started from somewhere else in
/// the tree.
const beside_exe = if (platform.is_macos)
    [_][]const u8{ "../lib/sketerm/" ++ BUNDLED, "../" ++ BUNDLED, "../" ++ CHECKOUT_BIN }
else
    [_][]const u8{ HELPER_NAME, "../" ++ CHECKOUT_BIN };

/// Switch Chromium puts on every subprocess it launches from the helper image.
pub const SUBPROCESS_SWITCH = "--type=";

/// The helper next to our own executable (installed layout and
/// `zig build` trees both), then the dev build tree, then the cwd.
/// `$SKETERM_WEB_BIN` pins it outright, which is what test rigs use —
/// AUTHORITATIVELY: a set-but-unusable pin fails the lookup rather
/// than silently falling through to a differently-built helper.
pub fn find(buf: *[4096:0]u8) ?[*:0]const u8 {
    if (c.getenv("SKETERM_WEB_BIN")) |p| {
        return if (c.access(p, c.X_OK) == 0) p else null;
    }
    if (platform.exePathZ(buf)) |exe_path| {
        if (std.mem.lastIndexOfScalar(u8, exe_path, '/')) |slash| {
            const dir = exe_path[0 .. slash + 1];
            for (beside_exe) |rel| if (writeCandidate(buf, dir, rel)) |p| return p;
        }
    }
    if (c.access(CHECKOUT_BIN, c.X_OK) == 0) return CHECKOUT_BIN;
    return null;
}

fn writeCandidate(buf: *[4096:0]u8, dir: []const u8, name: []const u8) ?[*:0]const u8 {
    if (dir.len + name.len + 1 >= buf.len) return null;
    // `dir` aliases `buf`; only the tail after it is written.
    @memcpy(buf[dir.len .. dir.len + name.len], name);
    buf[dir.len + name.len] = 0;
    if (c.access(buf, c.X_OK) != 0) return null;
    return @ptrCast(buf);
}
