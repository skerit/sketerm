//! The browser helper's rig, started like the others (src/smoke/many.zig).

const std = @import("std");
const many = @import("smoke/many.zig");

const rigs = struct {
    pub const @"smoke-web" = @import("smoke_web.zig");
};

pub fn main(init: std.process.Init.Minimal) u8 {
    return many.main(rigs, init);
}
