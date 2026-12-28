//! Several rigs in one program, so that `dist/round.py` compiles the code they
//! share once. The program's own FILE name says which rig it is: the round
//! gives it one hard link per rig, and a rig that starts or hands out
//! `/proc/self/exe` then names itself.

const std = @import("std");
const c = @import("../c.zig").c;
const reflect = @import("../util/reflect.zig");

const Fn = std.builtin.Type.Fn;

/// @param rigs a struct of the rigs' root files, each under the name of its link.
pub fn main(comptime rigs: type, init: std.process.Init.Minimal) u8 {
    if (init.args.vector.len == 2 and std.mem.eql(u8, std.mem.span(init.args.vector[1]), "--list-parts")) {
        inline for (comptime reflect.declNames(rigs)) |rig| listParts(rig, @field(rigs, rig));
        return 0;
    }
    var buf: [4096]u8 = undefined;
    const n = c.readlink("/proc/self/exe", &buf, buf.len);
    const name = std.fs.path.basename(buf[0..@intCast(@max(n, 0))]);
    inline for (comptime reflect.declNames(rigs)) |rig| {
        if (std.mem.eql(u8, name, rig)) return one(@field(rigs, rig), init);
    }
    std.debug.print("no rig is called {s}: start this program through one of its links\n", .{name});
    return 2;
}

/// One line per part: the rig, its variable, the part, and "alone" when nothing may run beside it.
fn listParts(name: [:0]const u8, comptime rig: type) void {
    if (!@hasDecl(rig, "SUITE")) {
        _ = c.printf("%s\n", name.ptr);
        return;
    }
    const suite = rig.SUITE;
    for (suite.parts) |part| {
        const alone = for (suite.alone) |other| {
            if (std.mem.eql(u8, part, other)) break true;
        } else false;
        _ = c.printf("%s %.*s %s %s\n", name.ptr, @as(c_int, suite.env.len), suite.env.ptr, part.ptr, @as([*:0]const u8, if (alone) "alone" else ""));
    }
}

fn one(comptime rig: type, init: std.process.Init.Minimal) u8 {
    const info = @typeInfo(@TypeOf(rig.main)).@"fn";
    const params = if (@hasField(Fn, "params")) info.params.len else info.param_types.len;
    const result = if (params == 0) rig.main() else rig.main(init);
    const value = if (@typeInfo(@TypeOf(result)) == .error_union) result catch |err| {
        std.debug.print("error: {t}\n", .{err});
        return 1;
    } else result;
    return if (@TypeOf(value) == void) 0 else value;
}
