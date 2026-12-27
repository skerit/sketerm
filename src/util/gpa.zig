//! The process allocator, created once in each binary's `main`.
//!
//! Safe builds (the dev profile every smoke rig runs) get Zig's
//! `DebugAllocator` for its leak and double-free checks. Release builds
//! get libc malloc: with those checks compiled out `DebugAllocator` still
//! never reuses a slot and maps and unmaps whole buckets, which measured
//! 3.3 us per small allocation or free against 6 ns, and 530 MB resident
//! for 6.6 MB of live data when one allocation in 64 outlived its
//! neighbours. malloc is also safe in the daemon's forked children that
//! never exec, which `std.heap.smp_allocator` is not.

const std = @import("std");
const builtin = @import("builtin");

/// Whether this build pays for allocation checking.
pub const checked = std.debug.runtime_safety;

pub const Process = struct {
    debug: if (checked) std.heap.DebugAllocator(.{}) else void = if (checked) .{} else {},

    pub fn allocator(self: *Process) std.mem.Allocator {
        return if (checked) self.debug.allocator() else std.heap.c_allocator;
    }

    /// Reports leaks in a checked build; nothing to do otherwise.
    pub fn deinit(self: *Process) void {
        if (checked) _ = self.debug.deinit();
    }
};

/// `allocator.destroy(ptr)` for what GTK callbacks point at. Freed memory
/// keeps its content, so a callback that comes too late finds everything in
/// order; in a checked build it finds nonsense and the rigs see it end.
pub fn destroy(allocator: std.mem.Allocator, ptr: anytype) void {
    if (checked) @memset(std.mem.asBytes(ptr), 0xaa);
    allocator.destroy(ptr);
}

/// Give every buffer over 1 MiB back to the kernel when it is freed. A
/// long-lived session worker builds a snapshot of tens of MB per attach,
/// and glibc otherwise raises its own threshold after the first one and
/// keeps up to twice the largest (measured: 47 MB idle against 24 MB).
/// musl always does this and has no `mallopt`.
pub fn returnLargeBuffers() void {
    if (checked or !builtin.target.isGnuLibC()) return;
    const M_MMAP_THRESHOLD = -3;
    _ = struct {
        extern "c" fn mallopt(param: c_int, value: c_int) c_int;
    }.mallopt(M_MMAP_THRESHOLD, 1 << 20);
}

test "the process allocator is libc malloc unless the build checks allocations" {
    var gpa: Process = .{};
    defer gpa.deinit();
    const a = gpa.allocator();
    const buf = try a.alloc(u8, 100);
    defer a.free(buf);
    try std.testing.expectEqual(!checked, a.vtable == std.heap.c_allocator.vtable);
}
