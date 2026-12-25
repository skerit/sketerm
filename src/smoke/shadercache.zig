//! One folder for the shaders Mesa has compiled. A rig gives its programs a
//! cache folder of their own, and every window then compiled GTK's shaders
//! and ours again in software: a third to a half of the time until its first
//! picture.

const c = @import("../c.zig").c;

const DIR = "zig-out/smoke-shaders";

/// Call before the first program that draws starts; without the folder each
/// compiles its own, as before.
pub fn share() void {
    _ = c.mkdir("zig-out", 0o755);
    _ = c.mkdir(DIR, 0o755);
    var buf: [4096]u8 = undefined;
    const path = c.realpath(DIR, &buf) orelse return;
    _ = c.setenv("MESA_SHADER_CACHE_DIR", path, 1);
}
