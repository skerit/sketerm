//! Every rig with the window program's dependencies, as one program
//! (src/smoke/many.zig says why and how it chooses).

const std = @import("std");
const many = @import("smoke/many.zig");

const rigs = struct {
    pub const @"smoke-e2e" = @import("smoke_e2e.zig");
    pub const @"smoke-agents-gui" = @import("smoke_agents_gui.zig");
    pub const @"smoke-atspi" = @import("smoke_atspi.zig");
    pub const @"smoke-cell" = @import("smoke_cell.zig");
    pub const @"smoke-columns" = @import("smoke_columns.zig");
    pub const @"smoke-dragout" = @import("smoke_dragout.zig");
    pub const @"smoke-drives" = @import("smoke_drives.zig");
    pub const @"smoke-editor" = @import("smoke_editor.zig");
    pub const @"smoke-edsession" = @import("smoke_edsession.zig");
    pub const @"smoke-files" = @import("smoke_files.zig");
    pub const @"smoke-gl-core" = @import("smoke_gl_core.zig");
    pub const @"smoke-image" = @import("smoke_image.zig");
    pub const @"smoke-lsp-gui" = @import("smoke_lsp_gui.zig");
    pub const @"smoke-machines" = @import("smoke_machines.zig");
    pub const @"smoke-split" = @import("smoke_split.zig");
    pub const @"smoke-stream" = @import("smoke_stream.zig");
    pub const @"smoke-transparency" = @import("smoke_transparency.zig");
    pub const @"smoke-tree" = @import("smoke_tree.zig");
    pub const @"smoke-unit-screen" = @import("smoke_unit_screen.zig");
    pub const @"smoke-usage" = @import("smoke_usage.zig");
    pub const @"smoke-webax" = @import("smoke_webax.zig");
};

pub fn main(init: std.process.Init.Minimal) u8 {
    return many.main(rigs, init);
}
