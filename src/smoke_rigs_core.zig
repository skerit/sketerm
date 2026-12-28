//! Every rig with the daemon's dependencies, as one program (src/smoke/many.zig
//! says why and how it chooses).

const std = @import("std");
const many = @import("smoke/many.zig");

const rigs = struct {
    pub const @"smoke-broker" = @import("smoke_broker.zig");
    pub const @"smoke-foreign" = @import("smoke_foreign.zig");
    pub const @"smoke-fs" = @import("smoke_fs.zig");
    pub const @"smoke-fuse" = @import("smoke_fuse.zig");
    pub const @"smoke-mcp" = @import("smoke_mcp.zig");
    pub const @"smoke-mux" = @import("smoke_mux.zig");
    pub const @"smoke-udp" = @import("smoke_udp.zig");
    pub const @"smoke-video" = @import("smoke_video.zig");
    pub const @"test-skew" = @import("smoke_skew.zig");
};

pub fn main(init: std.process.Init.Minimal) u8 {
    return many.main(rigs, init);
}
