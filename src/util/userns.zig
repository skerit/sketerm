//! A mount namespace of this process's own, for tests and rigs that need a file system the machine does not have
//! at some path: a small `/dev/shm`, a mounted share. Linux only, and for a forked child: there is no way back.

const std = @import("std");
const c = @import("../c.zig").c;
const linux = std.os.linux;

/// Leave the machine's mounts behind. False where the kernel does not allow an unprivileged user namespace.
pub fn enter() bool {
    const uid = c.getuid();
    const gid = c.getgid();
    if (linux.errno(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS)) != .SUCCESS) return false;
    // Both ids need a mapping, or no file can be made on a tmpfs mounted here.
    var map: [2][32]u8 = undefined;
    for ([_]struct { [*:0]const u8, []const u8 }{
        .{ "/proc/self/setgroups", "deny" },
        .{ "/proc/self/uid_map", std.fmt.bufPrint(&map[0], "{d} {d} 1", .{ uid, uid }) catch unreachable },
        .{ "/proc/self/gid_map", std.fmt.bufPrint(&map[1], "{d} {d} 1", .{ gid, gid }) catch unreachable },
    }) |w| {
        const fd = c.open(w[0], c.O_WRONLY);
        if (fd < 0) return false;
        defer _ = c.close(fd);
        if (c.write(fd, w[1].ptr, w[1].len) != w[1].len) return false;
    }
    return true;
}

/// An empty tmpfs over `path`; `options` as mount(8) takes them ("size=64m").
pub fn tmpfs(path: [*:0]const u8, options: ?[*:0]const u8) bool {
    return linux.errno(linux.mount("tmpfs", path, "tmpfs", 0, if (options) |o| @intFromPtr(o) else 0)) == .SUCCESS;
}
