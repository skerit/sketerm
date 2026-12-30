//! Mux socket-path policy + sockaddr_un fill, shared by daemon and
//! client so the client graph needs no daemon import. libc only.

const std = @import("std");
const c = @import("../c.zig").c;
const pathz = @import("../util/pathz.zig");
const platform = @import("../util/platform.zig");

/// Fill a sockaddr_un for bind/connect.
pub fn fillSockaddrUn(addr: *c.struct_sockaddr_un, path: []const u8) error{BadPath}!void {
    addr.* = std.mem.zeroes(c.struct_sockaddr_un);
    addr.sun_family = c.AF_UNIX;
    const fits = if (path.len < addr.sun_path.len) path else shorterSpelling(path);
    if (fits.len >= addr.sun_path.len) return error.BadPath;
    @memcpy(addr.sun_path[0..fits.len], fits);
}

/// macOS: `/var` and `/tmp` are links into `/private`, so what `realpath`
/// says is 8 bytes longer than it has to be. The user's temporary folder is
/// so long that a session's own socket in it passed the limit by 5.
fn shorterSpelling(path: []const u8) []const u8 {
    if (platform.is_macos) inline for (.{ "/private/var/", "/private/tmp/" }) |real| {
        if (std.mem.startsWith(u8, path, real)) return path["/private".len..];
    };
    return path;
}

test "a socket path over the limit is taken by its shorter name where it has one" {
    const t = std.testing;
    var addr: c.struct_sockaddr_un = undefined;
    const session = "/private/var/folders/ll/z5s8dzys60zg3p6y7l795c800000gn/T/sketerm/mux.sock.w/0123456789abcdef0123456789abcdef";
    try t.expectEqual(@as(usize, 108), session.len);
    if (platform.is_macos) {
        try fillSockaddrUn(&addr, session);
        try t.expectEqualStrings(session["/private".len..], std.mem.sliceTo(&addr.sun_path, 0));
    } else try t.expectError(error.BadPath, fillSockaddrUn(&addr, session));
    // One that fits is left as it is; one too long under any name is refused.
    try fillSockaddrUn(&addr, "/private/var/run/x.sock");
    try t.expectEqualStrings("/private/var/run/x.sock", std.mem.sliceTo(&addr.sun_path, 0));
    try t.expectError(error.BadPath, fillSockaddrUn(&addr, "/private/var/" ++ &@as([120:0]u8, @splat('x'))));
    try t.expectError(error.BadPath, fillSockaddrUn(&addr, "/private/etc/" ++ &@as([95:0]u8, @splat('x'))));
}

/// The per-user daemon's default socket path.
pub fn defaultSocketPath(allocator: std.mem.Allocator) ![]u8 {
    return socketPathIn(allocator, platform.runtimeDir());
}

/// The default socket path under runtime directory `rt`, as `platform.runtimeDirFrom` resolves it.
pub fn socketPathIn(allocator: std.mem.Allocator, rt: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/sketerm/mux.sock", .{rt});
}

/// Absolute (cwd-joined) but otherwise verbatim spelling of a socket path,
/// length-checked against sockaddr_un; `canonicalSocketPath`'s first step,
/// which still has to resolve the dots and symlinks preserved here.
fn absoluteSocketSpelling(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (path.len == 0) return error.BadPath;
    const absolute = if (path[0] == '/')
        try allocator.dupe(u8, path)
    else blk: {
        var cwd_buf: [4096]u8 = undefined;
        if (c.getcwd(&cwd_buf, cwd_buf.len) == null) return error.BadPath;
        const cwd = std.mem.sliceTo(&cwd_buf, 0);
        break :blk try std.fmt.allocPrint(allocator, "{s}/{s}", .{ cwd, path });
    };
    errdefer allocator.free(absolute);
    var addr: c.struct_sockaddr_un = undefined;
    try fillSockaddrUn(&addr, absolute);
    return absolute;
}

/// Resolve equivalent listener spellings to one physical path while allowing
/// the socket leaf itself not to exist yet.
pub fn canonicalSocketPath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const absolute = try absoluteSocketSpelling(allocator, path);
    defer allocator.free(absolute);

    const leaf_slash = std.mem.lastIndexOfScalar(u8, absolute, '/') orelse return error.BadPath;
    const leaf = absolute[leaf_slash + 1 ..];
    if (leaf.len == 0 or std.mem.eql(u8, leaf, ".") or std.mem.eql(u8, leaf, ".."))
        return error.BadPath;
    const parent = if (leaf_slash == 0) absolute[0..1] else absolute[0..leaf_slash];

    // Resolve the parent with its original component order. In particular,
    // realpath("link/..") must walk to the symlink target and only then go up;
    // lexically deleting both components first changes POSIX path semantics.
    var prefix_end = parent.len;
    while (prefix_end > 0) {
        var prefix_z_buf: [4096]u8 = undefined;
        const prefix_z = pathz.pathZ(&prefix_z_buf, parent[0..prefix_end]) catch return error.BadPath;
        var real_buf: [4096]u8 = undefined;
        if (c.realpath(prefix_z, &real_buf)) |resolved_z| {
            const resolved = std.mem.span(resolved_z);
            const suffix = parent[prefix_end..];
            const unresolved_parent = if (std.mem.eql(u8, resolved, "/"))
                try std.fmt.allocPrint(allocator, "/{s}", .{std.mem.trimStart(u8, suffix, "/")})
            else
                try std.fmt.allocPrint(allocator, "{s}{s}", .{ resolved, suffix });
            defer allocator.free(unresolved_parent);

            // Components after the deepest existing prefix cannot be
            // symlinks yet, so lexical normalization is safe only here.
            var parts: std.ArrayList([]const u8) = .empty;
            defer parts.deinit(allocator);
            var it = std.mem.splitScalar(u8, unresolved_parent, '/');
            while (it.next()) |part| {
                if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
                if (std.mem.eql(u8, part, "..")) {
                    if (parts.items.len > 0) _ = parts.pop();
                    continue;
                }
                try parts.append(allocator, part);
            }
            var canonical_list: std.ArrayList(u8) = .empty;
            defer canonical_list.deinit(allocator);
            for (parts.items) |part| {
                try canonical_list.append(allocator, '/');
                try canonical_list.appendSlice(allocator, part);
            }
            try canonical_list.append(allocator, '/');
            try canonical_list.appendSlice(allocator, leaf);
            const canonical = try canonical_list.toOwnedSlice(allocator);
            errdefer allocator.free(canonical);
            var addr: c.struct_sockaddr_un = undefined;
            try fillSockaddrUn(&addr, canonical);
            return canonical;
        }
        const slash = std.mem.lastIndexOfScalar(u8, parent[0..prefix_end], '/') orelse return error.BadPath;
        prefix_end = if (slash == 0) 1 else slash;
        if (prefix_end == 1) {
            var root_buf: [4096]u8 = undefined;
            if (c.realpath("/", &root_buf) == null) return error.BadPath;
        }
    }
    return error.BadPath;
}

/// Whether two spellings name one socket, bound or not. A daemon exports its own
/// as `canonicalSocketPath`, and a process that worked the path out from its
/// environment has the plain one: they differ when a directory above is a link,
/// as macOS's $TMPDIR (under /var) and /tmp are.
pub fn sameSocket(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    var mem: [16384]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&mem);
    const left = canonicalSocketPath(fba.allocator(), a) catch return false;
    const right = canonicalSocketPath(fba.allocator(), b) catch return false;
    return std.mem.eql(u8, left, right);
}
