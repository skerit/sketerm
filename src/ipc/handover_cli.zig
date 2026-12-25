//! `sketerm mux [host] handover`: put the daemon of this program in the
//! place of the one that runs, whichever is newer.
//!
//! Windows do this by themselves, but only towards a newer build and only
//! once nothing would be lost. This is for the other direction (an older
//! sketerm was installed again), for two builds that cannot be ordered, and
//! for whoever wants to know now what is in the way.

const std = @import("std");
const c = @import("../c.zig").c;
const platform = @import("../util/platform.zig");
const upgrade = @import("../mux/upgrade.zig");
const build_options = @import("build_options");
const Conn = @import("../mux/client.zig").Conn;
const mux_cli = @import("mux_cli.zig");
const clock = @import("../util/clock.zig");

/// How long the next daemon may take to come up and take the sessions over.
const NEXT_MS: i64 = 15_000;

/// @return the exit status: 0 when the daemon is this program's now.
pub fn run(allocator: std.mem.Allocator, host: ?[]const u8) u8 {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (host) |h| if (std.mem.startsWith(u8, h, "sock:")) {
        say(platform.stderr(), arena, "The daemon at {s} belongs to the program that started it, which replaces it itself.", .{h});
        return 2;
    };
    var conn = mux_cli.muxConnect(allocator, host) orelse return 1;
    const old = nameOf(arena, conn.serverVersion(), conn.serverBuild());
    const mine = nameOf(arena, build_options.version, build_options.commit);
    // On another computer the program installed THERE takes over, and only it knows its build.
    if (host == null and conn.standing() == .same) {
        conn.deinit();
        say(platform.stdout(), arena, "The daemon is the one of this program already ({s}).", .{mine});
        return 0;
    }
    const before = look(allocator, &conn);
    var answer: upgrade.Answer = .{};
    const goes = conn.handOver(allocator, &answer);
    conn.deinit();
    if (!goes) {
        switch (answer.kind) {
            .held => say(platform.stderr(), arena, "The daemon ({s}) stays for now. It has {s}. Try again when that has ended.", .{ old, answer.why() }),
            .refused => say(platform.stderr(), arena, "The daemon ({s}) stays: {s}.", .{ old, answer.why() }),
            .none, .gone => say(platform.stderr(), arena, "The daemon ({s}) stays: it did not answer the request.", .{old}),
        }
        return 1;
    }

    const deadline = clock.nowMs() + NEXT_MS;
    var after: Look = .{};
    var next = while (true) {
        _ = c.usleep(200_000);
        const late = clock.nowMs() >= deadline;
        var found = connectNext(allocator, host) catch {
            if (!late) continue;
            say(platform.stderr(), arena, "The daemon ({s}) has gone, and no other one answers. The sessions still run; a new window finds them.", .{old});
            return 1;
        };
        // Until the old one has left, a connection can still reach it; the new one takes the sessions over one by one.
        after = look(allocator, &found);
        if (late or (after.pid != 0 and after.pid != before.pid and after.sessions >= before.sessions)) break found;
        found.deinit();
    };
    defer next.deinit();
    if (after.pid == before.pid and before.pid != 0) {
        say(platform.stderr(), arena, "The daemon ({s}) agreed to go and is still there.", .{old});
        return 1;
    }
    const new = nameOf(arena, next.serverVersion(), next.serverBuild());
    const over = std.fmt.allocPrint(arena, "{d} of {d} session{s} went over", .{ @min(after.sessions, before.sessions), before.sessions, if (before.sessions == 1) "" else "s" }) catch "";
    if (std.mem.eql(u8, new, old))
        say(platform.stdout(), arena, "The daemon was started again and is the same one as before ({s}): nothing newer or older is installed there. {s}.", .{ new, over })
    else
        say(platform.stdout(), arena, "The daemon is {s} now; it was {s}. {s}.", .{ new, old, over });
    if (host == null and next.standing() != .same) {
        say(platform.stderr(), arena, "That is not the one of this program ({s}): a window of another version started it first, or the sketerm-mux beside this program is another version.", .{mine});
        return 1;
    }
    return if (after.sessions < before.sessions) 1 else 0;
}

fn connectNext(allocator: std.mem.Allocator, host: ?[]const u8) !Conn {
    return if (host) |h| Conn.connectRemote(allocator, h, .{}) else Conn.connectLocalAutostart(allocator);
}

/// Which process a daemon is, and how many sessions it lists that have not ended.
const Look = struct { pid: i64 = 0, sessions: usize = 0 };

fn look(allocator: std.mem.Allocator, conn: *Conn) Look {
    conn.sendFrame(.list, "") catch return .{};
    const f = conn.recvExpectFor(&.{.welcome}, 10_000) catch return .{};
    defer f.deinit(allocator);
    const List = struct { daemon_pid: i64 = 0, sessions: []const struct { exited: bool = false } = &.{} };
    const parsed = std.json.parseFromSlice(List, allocator, f.payload, .{ .ignore_unknown_fields = true }) catch return .{};
    defer parsed.deinit();
    var out: Look = .{ .pid = parsed.value.daemon_pid };
    for (parsed.value.sessions) |s| out.sessions += @intFromBool(!s.exited);
    return out;
}

fn nameOf(arena: std.mem.Allocator, version: []const u8, build: []const u8) []const u8 {
    if (build.len == 0 or std.mem.eql(u8, version, build)) return arena.dupe(u8, version) catch "";
    return std.fmt.allocPrint(arena, "{s}, build {s}", .{ version, build }) catch "";
}

fn say(to: ?*c.FILE, arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
    const line = std.fmt.allocPrintSentinel(arena, fmt ++ "\n", args, 0) catch return;
    _ = c.fputs(line.ptr, to);
}
