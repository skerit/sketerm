//! The parts of a rig (`parts.zig`) as a table of what each runs. `rig` is
//! the rig's without "smoke-", and gives its variables: "lsp-gui" is
//! SKETERM_SMOKE_LSP_GUI, and SKETERM_SMOKE_LSP_GUI_<PART>_ONLY runs one.

const std = @import("std");
const c = @import("../c.zig").c;
const parts = @import("parts.zig");

pub fn Of(comptime rig: []const u8, comptime What: type, comptime list: []const struct { [:0]const u8, What }) type {
    const env = comptime env: {
        var upper: [rig.len]u8 = undefined;
        for (&upper, rig) |*to, from| to.* = if (from == '-') '_' else std.ascii.toUpper(from);
        break :env "SKETERM_SMOKE_" ++ upper;
    };
    return struct {
        pub const name = rig;
        pub const suite = parts.Suite{ .rig = "smoke-" ++ rig, .env = env, .mark = "FAIL: ", .parts = names: {
            var names: []const [:0]const u8 = &.{};
            for (list) |part| names = names ++ &[_][:0]const u8{part[0]};
            break :names names;
        } };

        /// What this process runs; null for a part that is not in the list.
        pub fn mine() ?What {
            inline for (list) |part| if (c.getenv(env ++ "_" ++ part[0] ++ "_ONLY") != null) return part[1];
            return null;
        }
    };
}

test "a rig's variables carry its name, and choose one of its parts" {
    const t = std.testing;
    const Rig = Of("two-words", u8, &.{ .{ "FIRST", 1 }, .{ "SECOND", 2 } });
    try t.expectEqualStrings("SKETERM_SMOKE_TWO_WORDS", Rig.suite.env);
    try t.expectEqualStrings("SECOND", Rig.suite.parts[1]);
    try t.expect(parts.wanted(Rig.suite) and Rig.mine() == null);
    _ = c.setenv("SKETERM_SMOKE_TWO_WORDS_SECOND_ONLY", "1", 1);
    defer _ = @import("../util/env.zig").unset("SKETERM_SMOKE_TWO_WORDS_SECOND_ONLY");
    try t.expect(!parts.wanted(Rig.suite));
    try t.expectEqual(@as(?u8, 2), Rig.mine());
}
