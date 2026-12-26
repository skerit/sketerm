//! For tests of state that is saved as JSON: `filled` sets every field to
//! something else than its default, so a field that is added later is covered
//! without a line for it in any test.

const std = @import("std");
const reflect = @import("reflect.zig");

/// A `T` with no field at its default: texts carry the name of their field,
/// lists have two elements, a union is its first variant.
pub fn filled(comptime T: type, arena: std.mem.Allocator) !T {
    return fill(T, arena, @typeName(T), null);
}

fn fill(comptime T: type, arena: std.mem.Allocator, name: []const u8, default: ?T) !T {
    switch (@typeInfo(T)) {
        .bool => return !(default orelse false),
        .int => return (default orelse 0) + 1,
        .float => return (default orelse 0) + 0.5,
        .optional => |o| return try fill(o.child, arena, name, if (default) |d| d else null),
        .@"enum" => {
            for (std.enums.values(T)) |v| if (default == null or v != default.?) return v;
            unreachable;
        },
        .pointer => |p| {
            if (p.child == u8) return name;
            const list = try arena.alloc(p.child, 2);
            for (list) |*item| item.* = try fill(p.child, arena, name, null);
            return list;
        },
        .@"struct" => {
            var out: T = undefined;
            inline for (reflect.fields(T)) |f| @field(out, f.name) = try fill(f.type, arena, f.name, f.defaultValue());
            return out;
        },
        .@"union" => {
            const first = reflect.fields(T)[0];
            return @unionInit(T, first.name, try fill(first.type, arena, first.name, null));
        },
        else => @compileError("testjson: no sample for " ++ @typeName(T)),
    }
}

/// Every field of a `T` comes back from its JSON.
pub fn expectKeepsAll(comptime T: type) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try filled(T, arena.allocator());
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try std.json.Stringify.value(value, .{}, &out.writer);
    try expectReads(T, out.written(), value);
}

/// `json`, as an older or newer build may have written it, is read as `want`.
pub fn expectReads(comptime T: type, json: []const u8, want: T) !void {
    const parsed = try std.json.parseFromSlice(T, std.testing.allocator, json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    defer parsed.deinit();
    try std.testing.expectEqualDeep(want, parsed.value);
}
