//! Platform abstraction — the small set of OS-specific primitives
//! sketerm needs. Everything else in the tree is POSIX-portable;
//! anything Linux-vs-macOS lives HERE, keyed on `builtin.os.tag` at
//! comptime so dead branches never reference missing C decls.
//!
//! Importable from both dependency sets (GUI cbindings and the lean
//! mux core set) — only libc symbols, no GTK/GLib.

const std = @import("std");
const builtin = @import("builtin");
// `cbindings` directly, as pathz.zig does: env.zig imports this file, and
// modules rooted inside src/util cannot reach `../c.zig`.
const c = @import("cbindings");

pub const is_linux = builtin.os.tag == .linux;
pub const is_macos = builtin.os.tag == .macos;

extern fn _NSGetEnviron() [*c][*c][*c]u8;

/// libc's `environ` variable itself, so a caller can repoint it (Darwin exports it only through `_NSGetEnviron`).
pub fn environSlot() *[*c][*c]u8 {
    if (is_linux) return @ptrCast(&std.c.environ);
    return @ptrCast(_NSGetEnviron());
}

var empty_environ = [_][*c]u8{null};

/// Empty the process environment without depending on Darwin's missing clearenv declaration.
/// Darwin repoints `environ` rather than writing into the array, which may be the startup one std still reads.
pub fn clearEnvironment() void {
    if (is_linux) {
        _ = c.clearenv();
    } else {
        environSlot().* = &empty_environ;
    }
}

/// Drop every `NAME=VALUE` entry that `drop` names, in place, with no allocation and no libc lock.
/// Compacting in place breaks std's fixed-length view of the startup environment, so ONLY a forked child about to exec may call it.
pub fn dropEnvironment(drop: *const fn ([]const u8) bool) void {
    const env = environSlot().*;
    if (env == null) return;
    var r: usize = 0;
    var w: usize = 0;
    while (env[r] != null) : (r += 1) {
        if (drop(std.mem.span(@as([*:0]const u8, @ptrCast(env[r]))))) continue;
        env[w] = env[r];
        w += 1;
    }
    env[w] = null;
}

/// Clears libc's thread-local errno before an API whose sentinel is ambiguous.
pub fn clearErrno() void {
    if (is_linux)
        c.__errno_location().* = 0
    else
        c.__error().* = 0;
}

/// Returns libc's current thread-local errno value.
pub fn currentErrno() c_int {
    return if (is_linux) c.__errno_location().* else c.__error().*;
}

pub const RenameNoReplaceResult = union(enum) {
    ok,
    exists,
    cross_device,
    failed: std.posix.E,
};
pub const RenameExchangeResult = enum { ok, unsupported, cross_device, failed };

/// True when `new_path` names `old_path` itself or something beneath
/// it — the one ordinary mistake that also answers EINVAL, and the
/// reason `renameNoReplace` cannot map EINVAL to `unsupported` blindly
/// the way `renameExchange` does.
fn movesIntoOwnSubtree(old_path: [*:0]const u8, new_path: [*:0]const u8) bool {
    const old = std.mem.span(old_path);
    const new = std.mem.span(new_path);
    if (std.mem.eql(u8, old, new)) return true;
    if (new.len <= old.len or !std.mem.startsWith(u8, new, old)) return false;
    return (old.len == 1 and old[0] == '/') or new[old.len] == '/';
}

/// Classify the answer shared by "this filesystem has no such flag" and
/// "these arguments are wrong". `renameExchange` below collapses both
/// into `unsupported`; here the caller acts on the difference, so the
/// one case that is genuinely EINVAL is separated out first.
fn noReplaceUnsupported(old_path: [*:0]const u8, new_path: [*:0]const u8, err: std.posix.E) RenameNoReplaceResult {
    if (movesIntoOwnSubtree(old_path, new_path)) return .{ .failed = err };
    return renameNoReplaceCompat(old_path, new_path);
}

/// Install `old_path` at a destination that must not exist.
///
/// Flagged rename first: RENAME_NOREPLACE on Linux, RENAME_EXCL on
/// Darwin. A filesystem without it is ordinary, not exotic: NFS, CIFS,
/// a pre-4.x overlayfs upper, ZFS before 2.2 (EINVAL, which is what a
/// Proxmox host answers) and a pre-3.15 kernel (no renameat2 at all).
/// Those get `renameNoReplaceCompat`, the closest no-clobber the
/// filesystem offers; refusing them outright meant no file could ever
/// be moved on such a host.
pub fn renameNoReplace(old_path: [*:0]const u8, new_path: [*:0]const u8) RenameNoReplaceResult {
    if (is_linux) {
        const linux = std.os.linux;
        return switch (linux.errno(linux.renameat2(c.AT_FDCWD, old_path, c.AT_FDCWD, new_path, .{ .NOREPLACE = true }))) {
            .SUCCESS => .ok,
            .EXIST => .exists,
            .XDEV => .cross_device,
            .NOSYS, .OPNOTSUPP => renameNoReplaceCompat(old_path, new_path),
            .INVAL => noReplaceUnsupported(old_path, new_path, .INVAL),
            else => |err| .{ .failed = err },
        };
    }
    const rc = c.renamex_np(old_path, new_path, @intCast(c.RENAME_EXCL));
    if (rc == 0) return .ok;
    return switch (std.posix.errno(rc)) {
        .EXIST => .exists,
        .XDEV => .cross_device,
        .NOSYS, .OPNOTSUPP => renameNoReplaceCompat(old_path, new_path),
        .INVAL => noReplaceUnsupported(old_path, new_path, .INVAL),
        else => |err| .{ .failed = err },
    };
}

/// No-clobber rename for a filesystem without a flagged rename.
///
/// A non-directory goes `link` then `unlink`: `link` refuses an existing
/// target atomically, so this is exactly RENAME_NOREPLACE spelled out
/// (the source briefly has two names; a crash there leaves both, never
/// neither). Directories cannot be hard-linked, and some filesystems
/// (CIFS, FAT) refuse `link` for files too; both fall to `lstat` then
/// plain `rename`, whose window between the two calls is the same one
/// every other file manager accepts on such a filesystem.
pub fn renameNoReplaceCompat(old_path: [*:0]const u8, new_path: [*:0]const u8) RenameNoReplaceResult {
    var st: c.struct_stat = undefined;
    if (c.lstat(old_path, &st) != 0) return .{ .failed = std.posix.errno(@as(c_int, -1)) };
    if ((st.st_mode & c.S_IFMT) != c.S_IFDIR) {
        const lrc = c.link(old_path, new_path);
        if (lrc == 0) {
            // The new name exists; losing the old one now is the only
            // failure that leaves work behind, and it is a duplicate,
            // not a loss.
            if (c.unlink(old_path) != 0) return .{ .failed = std.posix.errno(@as(c_int, -1)) };
            return .ok;
        }
        switch (std.posix.errno(lrc)) {
            .EXIST => return .exists,
            .XDEV => return .cross_device,
            // No hard links here (CIFS, FAT, some FUSE): stat-then-rename.
            .PERM, .OPNOTSUPP, .NOSYS, .ACCES, .MLINK => {},
            else => |err| return .{ .failed = err },
        }
    }
    var target: c.struct_stat = undefined;
    if (c.lstat(new_path, &target) == 0) return .exists;
    const rc = c.rename(old_path, new_path);
    if (rc == 0) return .ok;
    return switch (std.posix.errno(rc)) {
        .EXIST, .NOTEMPTY => .exists,
        .XDEV => .cross_device,
        else => |err| .{ .failed = err },
    };
}

test "renameNoReplaceCompat moves files and directories and refuses an existing target" {
    const t = std.testing;
    var dir_buf: [64]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&dir_buf, "/tmp/sk-noreplace-{d}", .{c.getpid()}, 0) catch unreachable;
    _ = c.mkdir(dir, 0o700);
    defer {
        var p: [96]u8 = undefined;
        for ([_][]const u8{ "b", "c/f", "c", "d", "e" }) |n| {
            const z = std.fmt.bufPrintSentinel(&p, "{s}/{s}", .{ dir, n }, 0) catch unreachable;
            _ = c.unlink(z);
            _ = c.rmdir(z);
        }
        _ = c.rmdir(dir);
    }
    var pa: [96]u8 = undefined;
    var pb: [96]u8 = undefined;
    var pc: [96]u8 = undefined;
    var pd: [96]u8 = undefined;
    var pe: [96]u8 = undefined;
    const a = std.fmt.bufPrintSentinel(&pa, "{s}/a", .{dir}, 0) catch unreachable;
    const b = std.fmt.bufPrintSentinel(&pb, "{s}/b", .{dir}, 0) catch unreachable;
    const cdir = std.fmt.bufPrintSentinel(&pc, "{s}/c", .{dir}, 0) catch unreachable;
    const d = std.fmt.bufPrintSentinel(&pd, "{s}/d", .{dir}, 0) catch unreachable;
    const e = std.fmt.bufPrintSentinel(&pe, "{s}/e", .{dir}, 0) catch unreachable;

    // File: link+unlink path.
    const fd = c.open(a, c.O_WRONLY | c.O_CREAT | c.O_EXCL, @as(c_uint, 0o600));
    try t.expect(fd >= 0);
    _ = c.close(fd);
    try t.expect(renameNoReplaceCompat(a, b) == .ok);
    var st: c.struct_stat = undefined;
    try t.expect(c.lstat(a, &st) != 0);
    try t.expect(c.lstat(b, &st) == 0);
    // An existing target is refused, and the source is untouched.
    try t.expect(renameNoReplaceCompat(b, b) == .exists);
    try t.expect(c.lstat(b, &st) == 0);
    // A missing source is a plain errno.
    try t.expect(renameNoReplaceCompat(a, e) == .failed);

    // Directory: lstat+rename path, with a file inside surviving.
    try t.expect(c.mkdir(cdir, 0o700) == 0);
    var pf: [96]u8 = undefined;
    const f = std.fmt.bufPrintSentinel(&pf, "{s}/f", .{cdir}, 0) catch unreachable;
    const ffd = c.open(f, c.O_WRONLY | c.O_CREAT | c.O_EXCL, @as(c_uint, 0o600));
    try t.expect(ffd >= 0);
    _ = c.close(ffd);
    try t.expect(c.mkdir(e, 0o700) == 0);
    try t.expect(renameNoReplaceCompat(cdir, e) == .exists);
    try t.expect(c.lstat(f, &st) == 0);
    try t.expect(renameNoReplaceCompat(cdir, d) == .ok);
    var pg: [96]u8 = undefined;
    const g = std.fmt.bufPrintSentinel(&pg, "{s}/f", .{d}, 0) catch unreachable;
    try t.expect(c.lstat(g, &st) == 0);
    _ = c.unlink(g);
}

test "a no-replace rename into its own subtree is EINVAL, not an unsupported filesystem" {
    const t = std.testing;
    try t.expect(movesIntoOwnSubtree("/srv/dir", "/srv/dir/inner"));
    try t.expect(movesIntoOwnSubtree("/srv/dir", "/srv/dir"));
    try t.expect(movesIntoOwnSubtree("/", "/anything"));
    // A byte prefix is not a path prefix.
    try t.expect(!movesIntoOwnSubtree("/srv/dir", "/srv/dir2"));
    try t.expect(!movesIntoOwnSubtree("/srv/dir", "/srv/other"));
    try t.expect(!movesIntoOwnSubtree("/srv/dir/inner", "/srv/dir"));
}

/// Atomically exchange two existing paths on the same filesystem.
pub fn renameExchange(first: [*:0]const u8, second: [*:0]const u8) RenameExchangeResult {
    if (is_linux) {
        const linux = std.os.linux;
        return switch (linux.errno(linux.renameat2(c.AT_FDCWD, first, c.AT_FDCWD, second, .{ .EXCHANGE = true }))) {
            .SUCCESS => .ok,
            .NOSYS, .INVAL, .OPNOTSUPP => .unsupported,
            .XDEV => .cross_device,
            else => .failed,
        };
    }
    const rc = c.renamex_np(first, second, @intCast(c.RENAME_SWAP));
    if (rc == 0) return .ok;
    return switch (std.posix.errno(rc)) {
        .NOSYS, .INVAL, .OPNOTSUPP => .unsupported,
        .XDEV => .cross_device,
        else => .failed,
    };
}

/// macOS: dyld's path-of-this-binary call (libc, always present).
extern fn _NSGetExecutablePath(buf: [*]u8, bufsize: *u32) c_int;

/// Absolute path of the running executable, written into `buf`.
/// Linux: /proc/self/exe. macOS: _NSGetExecutablePath + realpath
/// (the dyld path may contain symlinks/"..").
pub fn exePath(buf: *[4096]u8) ?[]const u8 {
    if (is_macos) {
        var raw: [4096]u8 = undefined;
        var size: u32 = raw.len;
        if (_NSGetExecutablePath(&raw, &size) != 0) return null;
        // realpath(3) needs its own out buffer of PATH_MAX.
        if (c.realpath(@ptrCast(&raw), @ptrCast(buf)) == null) {
            // Unresolvable (deleted dir?) — fall back to the raw path.
            const len = std.mem.len(@as([*:0]const u8, @ptrCast(&raw)));
            if (len >= buf.len) return null;
            @memcpy(buf[0..len], raw[0..len]);
            return buf[0..len];
        }
        return std.mem.sliceTo(buf, 0);
    }
    const n = c.readlink("/proc/self/exe", buf, buf.len - 1);
    if (n <= 0) return null;
    return buf[0..@intCast(n)];
}

/// Path to exec THIS process's own image, for self-spawn sites
/// (job helpers, keepers, daemon autostart).
/// Linux: the literal "/proc/self/exe" symlink — readlink of it
/// grows a " (deleted)" suffix once a package upgrade replaces the
/// binary on disk, and execv of that string fails (the long-running
/// daemon then reports "job helper died" for every job). Execing
/// the symlink itself always runs the caller's own (consistent)
/// image. macOS has no such symlink; the resolved path is the best
/// available there.
pub fn selfExecPathZ(buf: *[4096:0]u8) ?[:0]const u8 {
    if (is_linux) {
        const p = "/proc/self/exe";
        @memcpy(buf[0..p.len], p);
        buf[p.len] = 0;
        return buf[0..p.len :0];
    }
    return exePathZ(buf);
}

/// socket(2) with close-on-exec. SOCK_CLOEXEC as a type flag is a
/// Linux extension; Darwin sets the flag post-hoc via fcntl (the
/// fork window race is acceptable — children exec immediately).
pub fn socketCloexec(domain: c_int, sock_type: c_int, proto: c_int) c_int {
    if (is_linux) return c.socket(domain, sock_type | c.SOCK_CLOEXEC, proto);
    const fd = c.socket(domain, sock_type, proto);
    if (fd >= 0) _ = c.fcntl(fd, c.F_SETFD, c.FD_CLOEXEC);
    return fd;
}

/// socketpair(2) with close-on-exec on BOTH ends, same Linux-vs-Darwin
/// split as socketCloexec. Returns 0 on success (libc convention).
pub fn socketpairCloexec(pair: *[2]c_int) c_int {
    if (is_linux) return c.socketpair(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0, pair);
    const r = c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, pair);
    if (r == 0) {
        _ = c.fcntl(pair[0], c.F_SETFD, c.FD_CLOEXEC);
        _ = c.fcntl(pair[1], c.F_SETFD, c.FD_CLOEXEC);
    }
    return r;
}

/// PID on the other end of a connected Unix socket, when the OS exposes it.
pub fn unixPeerPid(fd: c_int) ?c.pid_t {
    if (is_linux) {
        const Cred = extern struct { pid: c.pid_t, uid: c.uid_t, gid: c.gid_t };
        var cred: Cred = undefined;
        var len: c.socklen_t = @sizeOf(Cred);
        if (c.getsockopt(fd, c.SOL_SOCKET, c.SO_PEERCRED, &cred, &len) != 0) return null;
        return if (cred.pid > 0) cred.pid else null;
    }
    if (is_macos) {
        // Darwin's LOCAL_PEERPID is stable but absent from Zig's bundled
        // cross-target headers. SOL_LOCAL=0 and LOCAL_PEERPID=2 are the XNU ABI.
        var pid: c.pid_t = 0;
        var len: c.socklen_t = @sizeOf(c.pid_t);
        if (c.getsockopt(fd, 0, 2, &pid, &len) != 0) return null;
        return if (pid > 0) pid else null;
    }
    return null;
}

/// The handler slot of `struct sigaction` is a union whose name AND
/// member spellings differ: glibc calls it `__sigaction_handler` with
/// `.sa_handler`/`.sa_sigaction` (musl: `__sa_handler`, same members),
/// Darwin calls it `__sigaction_u` with
/// `.__sa_handler`/`.__sa_sigaction`. These two setters are the only
/// place either spelling appears — callers just pass the function.
pub fn setSigHandler(sa: *c.struct_sigaction, handler: *const fn (c_int) callconv(.c) void) void {
    if (is_macos) {
        sa.__sigaction_u = .{ .__sa_handler = handler };
    } else if (@hasField(c.struct_sigaction, "__sa_handler")) {
        sa.__sa_handler = .{ .sa_handler = handler };
    } else {
        sa.__sigaction_handler = .{ .sa_handler = handler };
    }
}

/// SA_SIGINFO form of `setSigHandler` (three-argument handler).
pub fn setSigAction(
    sa: *c.struct_sigaction,
    handler: *const fn (c_int, [*c]c.siginfo_t, ?*anyopaque) callconv(.c) void,
) void {
    if (is_macos) {
        sa.__sigaction_u = .{ .__sa_sigaction = handler };
    } else if (@hasField(c.struct_sigaction, "__sa_handler")) {
        sa.__sa_handler = .{ .sa_sigaction = handler };
    } else {
        sa.__sigaction_handler = .{ .sa_sigaction = handler };
    }
}

/// True when ECONNRESET on a connected AF_UNIX stream socket proves the
/// peer closed with bytes we sent still unread: Linux sets it on the
/// survivor only when the closing end's receive queue was non-empty
/// (`unix_release_sock`), and a peer that read everything gives EOF.
/// Unproven elsewhere, so no other platform claims it.
pub const unix_reset_means_unread = is_linux;

/// Control socketpair for the broker↔worker channel: every control
/// message is ONE message carrying at most one SCM_RIGHTS fd, and
/// messages as large as `capacity` bytes have to survive the trip.
///
/// Linux uses SOCK_SEQPACKET. Darwin's AF_UNIX has no SEQPACKET at all —
/// socketpair() fails outright with EPROTONOSUPPORT — so it uses
/// SOCK_DGRAM, which preserves the same message boundaries. Two Darwin
/// consequences, both of which callers must handle:
///   * a closed peer surfaces as recv() == -1/ECONNRESET, NOT 0, so
///     "channel gone" has to be tested as `n <= 0`, never `n == 0`,
///     and a send may get to that error first (`controlPeerGone`);
///   * the per-message size limit comes from the SOCKET BUFFER, and
///     net.local.dgram.maxdgram is only 2048 — well under one worker
///     metadata push. The buffers are raised here to fit `capacity`,
///     because a message over the limit is refused with EMSGSIZE and
///     the sender's change-hash has already moved on, so it is never
///     resent (the same permanent-staleness trap the truncation note
///     on WORKER_META_BUF describes).
/// Returns 0 on success (libc convention).
pub fn controlSocketpair(pair: *[2]c_int, capacity: usize) c_int {
    if (is_linux) return c.socketpair(c.AF_UNIX, c.SOCK_SEQPACKET, 0, pair);
    const r = c.socketpair(c.AF_UNIX, c.SOCK_DGRAM, 0, pair);
    if (r != 0) return r;
    // Ask for headroom over the payload: the buffer also has to cover
    // per-message bookkeeping, so an exactly-sized one can still refuse
    // a full-capacity message. Capped well under kern.ipc.maxsockbuf.
    const want: c_int = @intCast(@min(capacity *| 2, 4 << 20));
    for (pair) |fd| {
        for ([_]c_int{ c.SO_SNDBUF, c.SO_RCVBUF }) |opt| {
            _ = c.setsockopt(fd, c.SOL_SOCKET, opt, &want, @sizeOf(c_int));
        }
    }
    return 0;
}

/// Whether nobody holds the other end of a `controlSocketpair` any more.
/// Messages it sent before may still be queued.
///
/// Darwin reports a closed peer ONCE, to whichever call comes first. When
/// that is a send, `poll` stays silent about this end for good and a recv
/// waits forever, so whoever polls a control channel asks this as well. Nor
/// does the close wake a poll or a recv that waits already: a wait on such a
/// channel needs an end, and the next one hears of it. On Linux the hangup
/// stays readable and the answer is always false.
pub fn controlPeerGone(fd: c_int) bool {
    if (!is_macos or fd < 0) return false;
    var peer: c.struct_sockaddr_un = undefined;
    var len: c.socklen_t = @sizeOf(c.struct_sockaddr_un);
    return c.getpeername(fd, @ptrCast(&peer), &len) != 0;
}

/// Give the writing end of a connected AF_UNIX stream the room it has on
/// Linux. Darwin starts one at 8 KiB, so a video frame or a snapshot takes a
/// wake-up of both ends for every 8 KiB of it.
pub fn roomyStream(fd: c_int) void {
    if (!is_macos) return;
    const want: c_int = 256 << 10;
    _ = c.setsockopt(fd, c.SOL_SOCKET, c.SO_SNDBUF, &want, @sizeOf(c_int));
}

/// Whether a socket sent in SCM_RIGHTS dies unless its sender keeps a copy
/// open until the receiver has it.
///
/// Darwin's collector for descriptors in transit looks at nothing but other
/// descriptors in transit. A socket held only by a queued message therefore
/// counts as unreachable, and the next AF_UNIX socket anybody closes while it
/// is queued has it shut down: it arrives, and reads EOF. TCP sockets too;
/// pipes, files and shared memory survive.
pub const sockets_die_in_transit = is_macos;

/// Let any same-uid process attach a debugger to the CALLING process.
///
/// Linux Yama (`kernel.yama.ptrace_scope=1`, the distro default) allows
/// ptrace only from an ancestor. A daemon-hosted app therefore cannot be
/// traced by a gdb the daemon spawns — gdb is the app's SIBLING — which
/// is why `gdb -p` against one returns EPERM even to its own user. The
/// relaxation survives `execve`, so this is called once in the forked
/// child before exec and holds for the app's whole life.
///
/// Deliberately scoped: only sessions whose spawn request asked to be
/// debuggable (headless automation) call it. No-op off Linux, and a
/// no-op on a kernel without Yama, where the prctl simply fails.
pub fn allowAnyPtracer() void {
    if (!is_linux) return;
    // PR_SET_PTRACER_ANY, spelled out: musl's header defines it as
    // `(unsigned long)-1` and translate-c turns that into a negation of
    // an unsigned type, which does not compile (the mux-portable build
    // is where this surfaces).
    const ptracer_any: c_ulong = std.math.maxInt(c_ulong);
    _ = c.prctl(c.PR_SET_PTRACER, ptracer_any, @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0));
}

// ── runtime library probing ─────────────────────────────────────

extern fn dlopen(filename: [*:0]const u8, flags: c_int) ?*anyopaque;
const RTLD_LAZY: c_int = 0x1;

/// Prefixes to try in front of a bare soname on Darwin, in order.
/// Empty string first = the plain soname (system libraries, and any
/// DYLD_LIBRARY_PATH the user set).
const dl_prefixes = [_][]const u8{
    "",
    "/opt/homebrew/lib/", // Homebrew, Apple Silicon
    "/usr/local/lib/", // Homebrew, Intel
    "/opt/local/lib/", // MacPorts
};

/// The library called `name` when this process has it loaded already, null
/// otherwise. The handle keeps it loaded; nothing is loaded here.
pub fn ifLoaded(name: [*:0]const u8) ?*anyopaque {
    return dlopen(name, @bitCast(std.c.RTLD{ .LAZY = true, .NOLOAD = true }));
}

/// dlopen the first of `names` that resolves, trying the prefixes a
/// package manager may have installed it under.
///
/// On Linux a bare soname is enough: ld.so's cache covers every
/// library directory the distro configured. **dyld has no equivalent
/// for third-party prefixes** — it searches `/usr/lib` and the shared
/// cache only — so a Homebrew library is invisible by soname alone.
/// Every runtime-probed optional feature then reports itself absent on
/// a Mac that has the library installed: no WebP/JXL preview codecs
/// (remote thumbnails degrade), no Opus compression, no OCR.
/// `$SKETERM_LIB_DIR` is honoured first for unusual prefixes.
pub fn dlopenAny(names: []const [*:0]const u8) ?*anyopaque {
    for (names) |name| {
        if (dlopen(name, RTLD_LAZY)) |h| return h;
        if (!is_macos) continue;
        const soname = std.mem.span(name);
        // A .so name on Darwin is a Linux entry in the same list; skip
        // the prefix expansion rather than build paths that cannot exist.
        if (std.mem.indexOf(u8, soname, ".dylib") == null) continue;
        var buf: [512]u8 = undefined;
        if (c.getenv("SKETERM_LIB_DIR")) |dir| {
            const d = std.mem.span(@as([*:0]const u8, @ptrCast(dir)));
            if (std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ std.mem.trimEnd(u8, d, "/"), soname }, 0)) |p| {
                if (dlopen(p.ptr, RTLD_LAZY)) |h| return h;
            } else |_| {}
        }
        for (dl_prefixes[1..]) |prefix| {
            const p = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ prefix, soname }, 0) catch continue;
            if (dlopen(p.ptr, RTLD_LAZY)) |h| return h;
        }
    }
    return null;
}

// ── extended attributes ─────────────────────────────────────────
//
// All four act on the LINK itself, never following a symlink. Linux
// spells that with an `l` prefix; Darwin has no such variants and takes
// XATTR_NOFOLLOW as an options flag, plus a `position` argument that is
// only meaningful for resource forks (always 0 here). Both platforms
// return the name list as NUL-separated strings.
//
// The `user.` namespace the callers require is a Linux rule (only that
// namespace is writable unprivileged). It is not required on Darwin but
// is kept there anyway: it keeps the browser away from `com.apple.*`
// attributes like quarantine and FinderInfo, and keeps one tag spelling
// across both platforms.

pub fn lgetxattr(path: [*:0]const u8, name: [*:0]const u8, buf: []u8) isize {
    if (is_linux) return c.lgetxattr(path, name, buf.ptr, buf.len);
    return c.getxattr(path, name, buf.ptr, buf.len, 0, c.XATTR_NOFOLLOW);
}

pub fn lsetxattr(path: [*:0]const u8, name: [*:0]const u8, value: []const u8) bool {
    if (is_linux) return c.lsetxattr(path, name, value.ptr, value.len, 0) == 0;
    return c.setxattr(path, name, value.ptr, value.len, 0, c.XATTR_NOFOLLOW) == 0;
}

pub fn lremovexattr(path: [*:0]const u8, name: [*:0]const u8) void {
    if (is_linux) {
        _ = c.lremovexattr(path, name);
        return;
    }
    _ = c.removexattr(path, name, c.XATTR_NOFOLLOW);
}

var open_files_before: c.struct_rlimit = undefined;

extern "c" fn pthread_atfork(prepare: ?*const fn () callconv(.c) void, parent: ?*const fn () callconv(.c) void, child: ?*const fn () callconv(.c) void) c_int;

/// Let this process have as many files open as it is allowed to ask for. Every child gets the old limit back, whoever
/// forks it: a program that uses `select` breaks above 1024 files, and others close as many as there can be.
/// Not on macOS, where `fsserve.raiseFileLimit` does it for what watches folders.
pub fn raiseOpenFiles() void {
    if (!is_linux) return;
    var limit: c.struct_rlimit = undefined;
    if (c.getrlimit(c.RLIMIT_NOFILE, &limit) != 0 or limit.rlim_cur >= limit.rlim_max) return;
    open_files_before = limit;
    if (pthread_atfork(null, null, &struct {
        fn child() callconv(.c) void {
            _ = c.setrlimit(c.RLIMIT_NOFILE, &open_files_before);
        }
    }.child) != 0) return;
    limit.rlim_cur = limit.rlim_max;
    _ = c.setrlimit(c.RLIMIT_NOFILE, &limit);
}

test "a process that may open more files gives its children the old limit back" {
    if (!is_linux) return error.SkipZigTest;
    const pid = c.fork(); // the test itself keeps its limit
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        var limit: c.struct_rlimit = undefined;
        if (c.getrlimit(c.RLIMIT_NOFILE, &limit) != 0) c._exit(1);
        limit.rlim_cur = 64;
        if (c.setrlimit(c.RLIMIT_NOFILE, &limit) != 0) c._exit(2);
        raiseOpenFiles();
        var now: c.struct_rlimit = undefined;
        if (c.getrlimit(c.RLIMIT_NOFILE, &now) != 0 or now.rlim_cur != limit.rlim_max) c._exit(3);
        const child = c.fork();
        if (child == 0) c._exit(if (c.getrlimit(c.RLIMIT_NOFILE, &now) == 0 and now.rlim_cur == 64) 0 else 4);
        var st: c_int = -1;
        _ = c.waitpid(child, &st, 0);
        c._exit(if (st == 0) 0 else 5);
    }
    var st: c_int = -1;
    try std.testing.expect(c.waitpid(pid, &st, 0) == pid);
    try std.testing.expectEqual(@as(c_int, 0), st);
}

/// Whether `fd` is on an ordinary disk of this computer: two different (dev,
/// ino) are two files there, and one `syncfs` puts down everything written.
/// False when in doubt, as for a network mount, FUSE or an overlay.
pub fn onOwnDisk(fd: c_int) bool {
    return diskOf(fd).kind != .other;
}

pub const Disk = struct {
    pub const Kind = enum {
        other,
        journaled,
        /// FAT, exFAT and ntfs3: a power cut can undo one half of a rename, and lose the file. FAT has one time for
        /// the text of a file and the last change of its entry.
        bare,
    };

    kind: Kind = .other,
    fat: bool = false,
    /// What it shows may still be a file of the disk below it.
    overlay: bool = false,
    read_only: bool = false,
};

pub fn diskOf(fd: c_int) Disk {
    if (!is_linux) return .{};
    var st: [32]u64 = @splat(0); // struct statfs: the type comes first, the mount flags eleventh
    const rc = std.os.linux.syscall2(.fstatfs, @as(usize, @bitCast(@as(isize, fd))), @intFromPtr(&st));
    if (rc != 0) return .{};
    return .{
        .kind = switch (st[0]) {
            0xEF53, 0x9123683E, 0x58465342, 0xF2F52010, 0x01021994, 0xCA451A4E, 0x2FC12FC1 => .journaled, // ext, btrfs, xfs, f2fs, tmpfs, bcachefs, zfs
            0x7366746E, 0x2011BAB0, 0x4D44 => .bare, // ntfs3, exfat, fat
            else => .other,
        },
        .fat = st[0] == 0x4D44,
        .overlay = st[0] == 0x794C7630,
        .read_only = st[10] & 1 != 0,
    };
}

/// Whether `syncDisk` can take the place of an `fsync` for each file: on a disk
/// of this computer, and only since Linux 5.17 does it tell of everything that
/// failed. Older ones that got this as a correction cannot be told by number.
pub fn syncsWholeDisk(fd: c_int) bool {
    if (!is_linux) return false;
    var uts: std.os.linux.utsname = undefined;
    if (std.os.linux.errno(std.os.linux.uname(&uts)) != .SUCCESS) return false;
    return releaseAtLeast(std.mem.sliceTo(&uts.release, 0), 5, 17) and onOwnDisk(fd);
}

fn releaseAtLeast(release: []const u8, major: u32, minor: u32) bool {
    var it = std.mem.tokenizeAny(u8, release, ".-+");
    const a = std.fmt.parseInt(u32, it.next() orelse return false, 10) catch return false;
    const b = std.fmt.parseInt(u32, it.next() orelse return false, 10) catch return false;
    return a > major or (a == major and b >= minor);
}

test "a kernel release is compared by its numbers" {
    const t = std.testing;
    for ([_][]const u8{ "5.17.0", "5.19.0-21-amd64", "6.1", "7.3.6-zen1-2-zen" }) |new| try t.expect(releaseAtLeast(new, 5, 17));
    for ([_][]const u8{ "5.4.0-200-generic", "4.19.1", "5", "", "x.y" }) |old| try t.expect(!releaseAtLeast(old, 5, 17));
}

/// Put everything that was written to the disk of `fd` on it.
/// @return false when that failed, also for a write since `fd` was opened.
pub fn syncDisk(fd: c_int) bool {
    if (!is_linux) return false;
    const err = std.os.linux.errno(std.os.linux.syncfs(fd));
    if (err != .SUCCESS) std.c._errno().* = @intFromEnum(err);
    // FAT, exFAT and ntfs3 tell the disk to empty its cache only for an `fsync`.
    if (err != .SUCCESS or c.fsync(fd) != 0) return false;
    // After an error a disk may only be read, and then there is nothing to sync.
    if (!diskOf(fd).read_only) return true;
    std.c._errno().* = c.EROFS;
    return false;
}

/// FAT keeps the length of a file and where it begins beside its name, but
/// writes them with the file: after a rename the name alone leads nowhere.
/// The folder tells whether it is one: a look at the file would make a network
/// mount forget what it remembers of it, which a move compares.
pub fn syncRenamedOnFat(path: [*:0]const u8) bool {
    if (!is_linux) return true;
    var buf: [4096]u8 = undefined;
    const parent = std.fmt.bufPrintSentinel(&buf, "{s}", .{std.fs.path.dirname(std.mem.span(path)) orelse "."}, 0) catch return true;
    const dir = c.open(parent, c.O_RDONLY | c.O_CLOEXEC | c.O_DIRECTORY);
    if (dir < 0) return true;
    defer _ = c.close(dir);
    if (!diskOf(dir).fat) return true;
    const fd = c.open(path, c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW | c.O_NONBLOCK);
    if (fd < 0) return true;
    defer _ = c.close(fd);
    return c.fsync(fd) == 0;
}

/// Let the next read of `fd` come from the disk. After a write that failed the
/// good text is still in memory, for everybody who asks, until a restart.
/// @return false when `fd` cannot be put on the disk.
pub fn readFromDisk(fd: c_int) bool {
    if (c.fsync(fd) != 0) return false;
    if (is_linux) _ = std.os.linux.fadvise(fd, 0, 0, std.os.linux.POSIX_FADV.DONTNEED);
    return true;
}

/// Give the empty file `to` the content of `from` without copying it, where the
/// disk can let two files share one. @return false when nothing was done.
pub fn cloneFile(to: c_int, from: c_int) bool {
    if (!is_linux) return false;
    const FICLONE = 0x40049409;
    return std.os.linux.errno(std.os.linux.ioctl(to, FICLONE, @as(usize, @intCast(from)))) == .SUCCESS;
}

pub fn pathOnOwnDisk(path: [*:0]const u8) bool {
    return diskAt(path).kind != .other;
}

pub fn diskAt(path: [*:0]const u8) Disk {
    const fd = c.open(path, c.O_RDONLY | c.O_CLOEXEC | c.O_NONBLOCK | c.O_NOFOLLOW);
    if (fd < 0) return .{};
    defer _ = c.close(fd);
    return diskOf(fd);
}

/// The next stretch of `fd` from `from` on that is not a hole, null when only a
/// hole or the end is left. Where the disk cannot tell, everything is a stretch
/// without an end. The next read of `fd` begins with it.
pub fn nextData(fd: c_int, from: u64) ?struct { at: u64, end: u64 } {
    const seek_data: c_int = if (is_linux) 3 else 4;
    const seek_hole: c_int = if (is_linux) 4 else 3;
    const all: u64 = std.math.maxInt(i64);
    const at = c.lseek(fd, @intCast(from), seek_data);
    if (at < 0) {
        if (std.posix.errno(at) == .NXIO) return null;
        _ = c.lseek(fd, @intCast(from), c.SEEK_SET);
        return .{ .at = from, .end = all };
    }
    const end = c.lseek(fd, at, seek_hole);
    _ = c.lseek(fd, at, c.SEEK_SET);
    return .{ .at = @intCast(at), .end = if (end > at) @intCast(end) else all };
}

pub fn llistxattr(path: [*:0]const u8, buf: []u8) isize {
    if (is_linux) return c.llistxattr(path, buf.ptr, buf.len);
    return c.listxattr(path, buf.ptr, buf.len, c.XATTR_NOFOLLOW);
}

/// macOS: facts about a process via libproc, whose own header
/// <libproc.h> cannot be translated; the structs it fills can.
extern fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: ?*anyopaque, buffersize: c_int) c_int;

/// Working directory of a live process, written into `buf`; null when
/// it cannot be determined (dead pid, permission, no answer).
///
/// Linux reads the /proc/<pid>/cwd symlink. macOS has no /proc at all —
/// libproc's PROC_PIDVNODEPATHINFO carries the same answer. Layout of
/// `struct proc_vnodepathinfo`: two `vnode_info_path` entries, each
/// { struct vnode_info (152 bytes), char vip_path[MAXPATHLEN] }, so
/// pvi_cdir.vip_path sits at offset 152. VERIFIED on hardware (arm64,
/// macOS 26 SDK): sizeof(vnode_info)=152, offsetof(vip_path)=152,
/// flavor 9, live call matches getcwd().
///
/// This is the ONE implementation: the daemon resolves an upload's
/// destination directory through it, and a /proc-only version there is
/// what made every file transfer on macOS fail with "cannot determine
/// session directory".
pub fn cwdOfPid(pid: c.pid_t, buf: []u8) ?[]const u8 {
    if (pid <= 0) return null;
    if (is_macos) {
        const VNODE_INFO_SIZE = 152;
        const MAXPATHLEN = 1024;
        const PROC_PIDVNODEPATHINFO: c_int = 9;
        var info: [2 * (VNODE_INFO_SIZE + MAXPATHLEN)]u8 align(8) = undefined;
        const n = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, info.len);
        if (n <= VNODE_INFO_SIZE) return null;
        const path_bytes = info[VNODE_INFO_SIZE .. VNODE_INFO_SIZE + MAXPATHLEN];
        const len = std.mem.indexOfScalar(u8, path_bytes, 0) orelse MAXPATHLEN;
        if (len == 0 or len > buf.len) return null;
        @memcpy(buf[0..len], path_bytes[0..len]);
        return buf[0..len];
    }
    var path_buf: [64]u8 = undefined;
    const link = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/cwd", .{pid}, 0) catch return null;
    const n = c.readlink(link.ptr, buf.ptr, buf.len);
    if (n <= 0) return null;
    return buf[0..@intCast(n)];
}

/// macOS: short process name for a pid (libproc). Preferred over
/// picking `pbi_comm` out of `proc_bsdinfo` by offset, which we have no
/// hardware here to verify.
extern fn proc_name(pid: c_int, buffer: ?*anyopaque, buffersize: u32) c_int;

/// macOS: the pids whose parent is `ppid`; the number written.
extern fn proc_listchildpids(ppid: c.pid_t, buffer: ?*anyopaque, buffersize: c_int) c_int;

/// A process as the system's process table lists it.
pub const ProcessBrief = struct {
    name_buf: [64]u8 = undefined,
    name_len: u8 = 0,
    parent: c.pid_t,
    pgrp: c.pid_t,
    /// It ended and waits to be reaped.
    ended: bool,
    /// In a wait not even a signal ends, for a disk or a server.
    stuck: bool,
    /// When it started: on Linux in clock ticks since the kernel booted, on macOS in
    /// microseconds of wall time.
    started: u64,
    /// Changes when the process becomes another program (exec) and keeps its pid and start time.
    /// 0 where the system does not say: macOS, and a process that is closed to us.
    image: u64 = 0,

    /// What the system calls it: Linux cuts it at 15 bytes, and a program may change it.
    pub fn name(self: *const ProcessBrief) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    fn setName(self: *ProcessBrief, text: []const u8) void {
        const n = @min(text.len, self.name_buf.len);
        @memcpy(self.name_buf[0..n], text[0..n]);
        self.name_len = @intCast(n);
    }
};

/// What the process table says of `pid`; null when it is gone or hidden from us.
/// Never waits: unlike a command line, it is not read out of the process's own memory.
pub fn briefOf(pid: c.pid_t) ?ProcessBrief {
    if (pid <= 0) return null;
    if (is_macos) {
        const info = kinfoOf(pid) orelse return null;
        const at = info.kp_proc.p_un.__p_starttime;
        var out = ProcessBrief{
            .parent = info.kp_eproc.e_ppid,
            .pgrp = info.kp_eproc.e_pgid,
            .ended = info.kp_proc.p_stat == c.SZOMB,
            .stuck = false,
            .started = @intCast(@as(i64, at.tv_sec) * 1_000_000 + @as(i64, at.tv_usec)),
        };
        var raw: [256]u8 = undefined;
        const n = proc_name(pid, &raw, raw.len);
        if (n > 0) out.setName(raw[0..@min(@as(usize, @intCast(n)), raw.len)]);
        return out;
    }
    var buf: [2048]u8 = undefined;
    const fields = parseProcStat(readProcBlock(pid, "stat", &buf) orelse return null) orelse return null;
    var out = ProcessBrief{
        .parent = fields.ppid,
        .pgrp = fields.pgrp,
        .ended = fields.state == 'Z' or fields.state == 'X',
        .stuck = fields.state == 'D',
        .started = fields.start_ticks,
        .image = fields.stack,
    };
    out.setName(fields.comm);
    return out;
}

/// The processes `pid` started that are still its children, into `buf`, in no promised order.
/// Linux: those of its main thread, and none from a kernel without CONFIG_PROC_CHILDREN.
pub fn childrenOf(pid: c.pid_t, buf: []c.pid_t) []c.pid_t {
    if (pid <= 0 or buf.len == 0) return buf[0..0];
    if (is_macos) {
        const n = proc_listchildpids(pid, buf.ptr, @intCast(buf.len * @sizeOf(c.pid_t)));
        return if (n <= 0) buf[0..0] else buf[0..@min(@as(usize, @intCast(n)), buf.len)];
    }
    var path_buf: [64:0]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/task/{d}/children", .{ pid, pid }, 0) catch return buf[0..0];
    var text: [4096]u8 = undefined;
    return parsePids(readFileStart(path, &text) orelse return buf[0..0], text.len, buf);
}

/// The pids of a /proc `children` file read into a buffer of `room` bytes; one the buffer cut
/// off is no pid.
fn parsePids(text: []const u8, room: usize, buf: []c.pid_t) []c.pid_t {
    const whole = if (text.len < room) text else text[0 .. std.mem.lastIndexOfScalar(u8, text, ' ') orelse 0];
    var used: usize = 0;
    var it = std.mem.tokenizeAny(u8, whole, " \n");
    while (it.next()) |token| {
        if (used == buf.len) break;
        buf[used] = std.fmt.parseInt(c.pid_t, token, 10) catch break;
        used += 1;
    }
    return buf[0..used];
}

/// macOS: every pid on the system, in one libproc call.
extern fn proc_listallpids(buffer: ?*anyopaque, buffersize: c_int) c_int;

/// macOS: raw sysctl. Used for KERN_PROCARGS2, the only way to read
/// another process's environment on a system with no /proc.
extern fn sysctl(
    name: [*]c_int,
    namelen: c_uint,
    oldp: ?*anyopaque,
    oldlenp: *usize,
    newp: ?*anyopaque,
    newlen: usize,
) c_int;

/// Every live pid, written into `buf`; returns the slice that fit.
///
/// Exists so a test rig can find the processes ONE of its runs started
/// by looking at their environments — see `environOfPid`. Enumerating
/// pids is the part with no portable spelling: Linux lists /proc,
/// Darwin asks libproc.
pub fn listPids(buf: []c.pid_t) []c.pid_t {
    if (buf.len == 0) return buf[0..0];
    if (is_macos) {
        const bytes: c_int = @intCast(@min(buf.len * @sizeOf(c.pid_t), std.math.maxInt(c_int)));
        const n = proc_listallpids(buf.ptr, bytes);
        if (n <= 0) return buf[0..0];
        return buf[0..@min(@as(usize, @intCast(n)), buf.len)];
    }
    const d = c.opendir("/proc") orelse return buf[0..0];
    defer _ = c.closedir(d);
    var used: usize = 0;
    while (c.readdir(d)) |ent| {
        if (used == buf.len) break;
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&ent.*.d_name)));
        buf[used] = std.fmt.parseInt(c.pid_t, name, 10) catch continue;
        used += 1;
    }
    return buf[0..used];
}

/// A live process's environment block, NUL-separated, written into
/// `buf`. Null when it cannot be read — a dead pid, another user's
/// process, or a buffer too small to hold the answer.
///
/// **Null means "cannot establish ownership", and every caller must
/// treat that as "not mine".** A sweep that kills what it cannot
/// identify is a sweep that eventually kills the user's real daemon.
///
/// Linux reads /proc/<pid>/environ. macOS has no /proc: KERN_PROCARGS2
/// returns one block laid out as `int argc`, the exec path, NUL
/// padding, `argc` argv strings, and THEN the environment — so the
/// environ block is found by stepping over the first two parts. What
/// comes back is byte-identical in shape to Linux's file (NUL-separated
/// `KEY=VALUE`), which is what lets both callers share one parser.
///
/// The whole args+environ region is copied, so `buf` must be big enough
/// for both; 64 KiB covers any ordinary process. A short buffer fails
/// closed (`procArgsBlock`) rather than returning a truncated block that
/// a substring search could read as a miss.
///
/// **On macOS this is the environment AS OF execve, not the current
/// one** — MEASURED, not assumed: a `setenv` after start is invisible
/// through KERN_PROCARGS2, while the same variable inherited across an
/// exec is right there. Linux's /proc/<pid>/environ has the same
/// property for the same reason, so the two agree. Every caller here
/// marks a child by calling `setenv` in the forked child BEFORE it
/// execs, which is exactly the case that survives; do not switch a
/// caller to marking itself after startup and expect a sweep to see it.
///
/// **macOS discloses the environment only for ORDINARY binaries.** An
/// Apple platform binary (/bin/sleep and friends) comes back as a
/// ~29-byte block holding argc and argv and NO environment at all,
/// however the call is made — also measured. Our own locally built,
/// ad-hoc-signed binaries disclose normally, which is all a sweep for
/// sketerm's own processes needs. A caller that must identify a SYSTEM
/// process this way cannot, and must not read that null as "no match".
pub fn environOfPid(pid: c.pid_t, buf: []u8) ?[]u8 {
    if (pid <= 0 or buf.len == 0) return null;
    if (is_macos) {
        const args = splitProcArgs(procArgsBlock(pid, buf) orelse return null) orelse return null;
        return if (args.environ.len > 0) args.environ else null;
    }

    return readProcBlock(pid, "environ", buf);
}

/// The most KERN_PROCARGS2 returns, and the largest buffer it accepts (ARG_MAX).
const PROCARGS_MAX = 1 << 20;

/// macOS: a live process's KERN_PROCARGS2 block (see `splitProcArgs`) in `buf`; null when it
/// cannot be read or may not have fit. Handed a short buffer the kernel does not fail: it
/// fills it with the wrong end of the block and reports success (measured, macOS 26).
fn procArgsBlock(pid: c.pid_t, buf: []u8) ?[]u8 {
    var mib = [3]c_int{ c.CTL_KERN, c.KERN_PROCARGS2, pid };
    const room = @min(buf.len, PROCARGS_MAX);
    var len: usize = room;
    if (sysctl(&mib, mib.len, buf.ptr, &len, null, 0) != 0 or len >= room) return null;
    return buf[0..len];
}

const ProcArgs = struct {
    /// NUL-separated, without the final NUL.
    argv: []u8,
    /// NUL-separated `KEY=VALUE`; empty where the kernel withholds it.
    environ: []u8,
};

/// Split a KERN_PROCARGS2 block: `int argc`, the exec path, padding, argv, the environment.
/// Null when it holds fewer than argc arguments.
fn splitProcArgs(block: []u8) ?ProcArgs {
    if (block.len <= @sizeOf(c_int)) return null;
    var argc: c_int = undefined;
    @memcpy(std.mem.asBytes(&argc), block[0..@sizeOf(c_int)]);
    if (argc < 0) return null;
    const strings = block[@sizeOf(c_int)..];
    const path_len = std.mem.indexOfScalar(u8, strings, 0) orelse return null;
    // NULs pad the path to a pointer boundary, and no further: one after that is an empty argv[0].
    const argv_at = std.mem.alignForward(usize, path_len + 1, 8);
    var at = argv_at;
    var left = argc;
    while (left > 0) : (left -= 1) {
        if (at > strings.len) return null;
        at = (std.mem.indexOfScalarPos(u8, strings, at, 0) orelse return null) + 1;
    }
    if (at > strings.len) return null;
    return .{ .argv = strings[argv_at..if (argc > 0) at - 1 else argv_at], .environ = strings[at..] };
}

test "splitProcArgs finds argv and the environment whatever the path's padding" {
    const t = std.testing;
    const argc3 = std.mem.toBytes(@as(c_int, 3));
    // "/bin/x" is 6 bytes and gets 2 NULs, "/bin/xy" gets 1, "/bin/xyz" gets 8.
    inline for (.{ "/bin/x\x00\x00", "/bin/xy\x00", "/bin/xyz" ++ "\x00\x00\x00\x00\x00\x00\x00\x00" }) |path| {
        var plain = (argc3 ++ path ++ "x\x00a b\x00\x00HOME=/h\x00Z=1\x00").*;
        const args = splitProcArgs(&plain).?;
        try t.expectEqualStrings("x\x00a b\x00", args.argv);
        try t.expectEqualStrings("/h", environBlockValue(args.environ, "HOME").?);
        try t.expectEqualStrings("1", environBlockValue(args.environ, "Z").?);

        // An empty argv[0] is an argument, not padding.
        var unnamed = (argc3 ++ path ++ "\x00--job\x00y\x00HOME=/h\x00").*;
        try t.expectEqualStrings("\x00--job\x00y", splitProcArgs(&unnamed).?.argv);

        // An Apple binary's environment is withheld; its last argument ends the block.
        var bare = (argc3 ++ path ++ "x\x00y\x00z\x00").*;
        try t.expectEqualStrings("x\x00y\x00z", splitProcArgs(&bare).?.argv);
        try t.expectEqual(@as(usize, 0), splitProcArgs(&bare).?.environ.len);

        var cut = (argc3 ++ path ++ "x\x00y\x00").*;
        try t.expect(splitProcArgs(&cut) == null);
    }
    var short = argc3;
    try t.expect(splitProcArgs(&short) == null);
    var headless = argc3 ++ "/bin/x".*;
    try t.expect(splitProcArgs(&headless) == null);
}

/// Value of `key` in an environment block shaped like `environOfPid`'s answer.
pub fn environBlockValue(block: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, block, 0);
    while (it.next()) |entry| {
        if (entry.len > key.len and entry[key.len] == '=' and std.mem.startsWith(u8, entry, key))
            return entry[key.len + 1 ..];
    }
    return null;
}

test "environBlockValue matches whole keys only" {
    const block = "A=1\x00XDG=no\x00XDG_RUNTIME_DIR=/run/user/7\x00EMPTY=\x00";
    try std.testing.expectEqualStrings("/run/user/7", environBlockValue(block, "XDG_RUNTIME_DIR").?);
    try std.testing.expectEqualStrings("no", environBlockValue(block, "XDG").?);
    try std.testing.expectEqualStrings("", environBlockValue(block, "EMPTY").?);
    try std.testing.expect(environBlockValue(block, "XDG_RUNTIME_DI") == null);
    try std.testing.expect(environBlockValue(block, "B") == null);
}

/// Whole `/proc/<pid>/<name>` into `buf`; see `readFileBlock`.
fn readProcBlock(pid: c.pid_t, name: []const u8, buf: []u8) ?[]u8 {
    var path_buf: [64:0]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/{s}", .{ pid, name }, 0) catch return null;
    return readFileBlock(path, buf);
}

/// A whole small file into `buf`; null when unreadable, empty, or larger than `buf`.
/// A partial block is never returned: a substring search would misread it as a miss.
fn readFileBlock(path: [*:0]const u8, buf: []u8) ?[]u8 {
    return readFile(path, buf, .whole);
}

/// The start of a file, as much as fits `buf`; null when unreadable or empty.
pub fn readFileStart(path: [*:0]const u8, buf: []u8) ?[]u8 {
    return readFile(path, buf, .start);
}

fn readFile(path: [*:0]const u8, buf: []u8, want: enum { whole, start }) ?[]u8 {
    if (buf.len == 0) return null;
    const fd = c.open(path, c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var used: usize = 0;
    while (used < buf.len) {
        const n = c.read(fd, buf.ptr + used, buf.len - used);
        if (n <= 0) break;
        used += @intCast(n);
    }
    if (used == 0) return null;
    if (want == .whole and used == buf.len) {
        var probe: [1]u8 = undefined;
        if (c.read(fd, &probe, 1) > 0) return null;
    }
    return buf[0..used];
}

/// Whether `argvOfPid`, `exeOfPid` and `infoOfPid` can describe processes here. On macOS the
/// first two answer for the caller's own processes only (all of them for root), as
/// `environOfPid` does.
pub const can_inspect_processes = is_linux or is_macos;

/// What Linux appends to a process's exe link once its file was replaced or removed on disk,
/// and `exeOfPid` appends on macOS.
pub const deleted_exe_suffix = " (deleted)";

/// macOS: a live process's argv (see `ProcArgs`), as much of it as fits `buf`; its whole length,
/// or null when it cannot be read. The environment comes along, so a buffer sized for arguments
/// is too small to read into.
fn copyArgv(pid: c.pid_t, buf: []u8) ?usize {
    const scratch: [*]u8 = @ptrCast(c.malloc(PROCARGS_MAX) orelse return null);
    defer c.free(scratch);
    const args = splitProcArgs(procArgsBlock(pid, scratch[0..PROCARGS_MAX]) orelse return null) orelse return null;
    const n = @min(args.argv.len, buf.len);
    @memcpy(buf[0..n], args.argv[0..n]);
    return args.argv.len;
}

/// A live process's argv, NUL-separated without the final NUL; null when it cannot be read,
/// does not fit `buf`, or belongs to a kernel thread.
pub fn argvOfPid(pid: c.pid_t, buf: []u8) ?[]u8 {
    if (!can_inspect_processes or pid <= 0) return null;
    if (is_macos) {
        const len = copyArgv(pid, buf) orelse return null;
        return if (len == 0 or len > buf.len) null else buf[0..len];
    }
    const block = readProcBlock(pid, "cmdline", buf) orelse return null;
    return if (block[block.len - 1] == 0) block[0 .. block.len - 1] else block;
}

/// The start of a live process's command line, NUL-separated, as much as fits `buf`; null when
/// it cannot be read.
///
/// Reading it waits for the lock on the process's memory map, which a program holds for as long
/// as it maps a file of a network mount whose server is gone: ask once, never on a timer.
pub fn argvStartOfPid(pid: c.pid_t, buf: []u8) ?[]const u8 {
    if (pid <= 0) return null;
    if (is_macos) {
        const len = copyArgv(pid, buf) orelse return null;
        if (len >= buf.len) return buf;
        // Linux keeps the last argument's NUL.
        buf[len] = 0;
        return buf[0 .. len + 1];
    }
    var path_buf: [64:0]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/cmdline", .{pid}, 0) catch return null;
    return readFileStart(path, buf);
}

/// Executable path of a live process, possibly ending in `deleted_exe_suffix`; null when it
/// cannot be read (another user's process, a kernel thread) or does not fit `buf`.
pub fn exeOfPid(pid: c.pid_t, buf: []u8) ?[]const u8 {
    if (!can_inspect_processes or pid <= 0) return null;
    if (is_macos) {
        // The lowest mapping backed by a file is the program. `proc_pidpath` would name it too,
        // but keeps answering the old path once another file took it over, and nothing once it
        // is gone; the mapped file has no links left in either case.
        var region: c.struct_proc_regionwithpathinfo = undefined;
        const size: c_int = @sizeOf(c.struct_proc_regionwithpathinfo);
        if (proc_pidinfo(pid, c.PROC_PIDREGIONPATHINFO, 0, &region, size) != size) return null;
        const file = &region.prp_vip;
        const path = std.mem.sliceTo(&file.vip_path, 0);
        if (path.len == 0) return null;
        const suffix = if (file.vip_vi.vi_stat.vst_nlink == 0) deleted_exe_suffix else "";
        return std.fmt.bufPrint(buf, "{s}{s}", .{ path, suffix }) catch null;
    }
    var path_buf: [64:0]u8 = undefined;
    const link = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/exe", .{pid}, 0) catch return null;
    const n = c.readlink(link.ptr, buf.ptr, buf.len);
    if (n <= 0 or @as(usize, @intCast(n)) >= buf.len) return null;
    return buf[0..@intCast(n)];
}

pub const ProcessInfo = struct {
    ppid: c.pid_t,
    /// The effective uid; on Linux it is the owner of /proc/<pid>, so root for a process that
    /// made itself non-dumpable.
    uid: c.uid_t,
    /// Milliseconds since the process started.
    age_ms: i64,
};

/// Parent, owner and age of a live process; null when it is gone or unreadable.
pub fn infoOfPid(pid: c.pid_t) ?ProcessInfo {
    if (!can_inspect_processes or pid <= 0) return null;
    if (is_macos) {
        const info = kinfoOf(pid) orelse return null;
        const started = info.kp_proc.p_un.__p_starttime;
        var now: c.struct_timeval = undefined;
        if (c.gettimeofday(&now, null) != 0) return null;
        const age_us = @as(i64, now.tv_sec - started.tv_sec) * 1_000_000 + now.tv_usec - started.tv_usec;
        return .{
            .ppid = info.kp_eproc.e_ppid,
            .uid = info.kp_eproc.e_ucred.cr_uid,
            .age_ms = @max(0, @divTrunc(age_us, 1000)),
        };
    }
    var dir_buf: [64:0]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&dir_buf, "/proc/{d}", .{pid}, 0) catch return null;
    var st: c.struct_stat = undefined;
    if (c.stat(dir.ptr, &st) != 0) return null;
    var stat_buf: [2048]u8 = undefined;
    const fields = parseProcStat(readProcBlock(pid, "stat", &stat_buf) orelse return null) orelse return null;
    var uptime_buf: [256]u8 = undefined;
    const uptime_ms = parseUptimeMs(readFileBlock("/proc/uptime", &uptime_buf) orelse return null) orelse return null;
    const hz = c.sysconf(c._SC_CLK_TCK);
    if (hz <= 0) return null;
    const started_ms: i64 = @intCast(fields.start_ticks * 1000 / @as(u64, @intCast(hz)));
    return .{ .ppid = fields.ppid, .uid = st.st_uid, .age_ms = @max(0, uptime_ms - started_ms) };
}

/// The parent of a live process; null when it is gone or cannot be read.
pub fn parentOf(pid: c.pid_t) ?c.pid_t {
    if (pid <= 0) return null;
    if (is_macos) return (kinfoOf(pid) orelse return null).kp_eproc.e_ppid;
    var stat_buf: [2048]u8 = undefined;
    const fields = parseProcStat(readProcBlock(pid, "stat", &stat_buf) orelse return null) orelse return null;
    return fields.ppid;
}

/// macOS: the process table's record of `pid`; null when there is none.
fn kinfoOf(pid: c.pid_t) ?c.struct_kinfo_proc {
    var mib = [4]c_int{ c.CTL_KERN, c.KERN_PROC, c.KERN_PROC_PID, pid };
    var info: c.struct_kinfo_proc = undefined;
    var len: usize = @sizeOf(c.struct_kinfo_proc);
    if (sysctl(&mib, mib.len, &info, &len, null, 0) != 0) return null;
    // A pid that does not exist answers 0 bytes, not an error.
    return if (len < @sizeOf(c.struct_kinfo_proc)) null else info;
}

const ProcStatFields = struct { comm: []const u8, state: u8, ppid: c.pid_t, pgrp: c.pid_t, start_ticks: u64, stack: u64 = 0 };

/// The name (field 2), state (3), parent (4), process group (5), start time in clock ticks (22)
/// and address of the stack (28, new with every exec) of a /proc/<pid>/stat line. The name may
/// itself hold spaces and parentheses, so fields are counted from the LAST ')'.
fn parseProcStat(text: []const u8) ?ProcStatFields {
    const open = std.mem.indexOfScalar(u8, text, '(') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    if (close < open) return null;
    var out = ProcStatFields{ .comm = text[open + 1 .. close], .state = 0, .ppid = 0, .pgrp = 0, .start_ticks = 0 };
    var it = std.mem.tokenizeAny(u8, text[close + 1 ..], " \n");
    var field: usize = 3;
    while (it.next()) |token| : (field += 1) switch (field) {
        3 => out.state = token[0],
        4 => out.ppid = std.fmt.parseInt(c.pid_t, token, 10) catch return null,
        5 => out.pgrp = std.fmt.parseInt(c.pid_t, token, 10) catch return null,
        22 => out.start_ticks = std.fmt.parseInt(u64, token, 10) catch return null,
        28 => {
            out.stack = std.fmt.parseInt(u64, token, 10) catch 0;
            break;
        },
        else => {},
    };
    return if (field > 22) out else null;
}

/// Milliseconds of the first field of /proc/uptime ("12345.67 ...").
fn parseUptimeMs(text: []const u8) ?i64 {
    const end = std.mem.indexOfAny(u8, text, " \n") orelse text.len;
    const secs = text[0..end];
    const dot = std.mem.indexOfScalar(u8, secs, '.') orelse secs.len;
    var ms = (std.fmt.parseInt(i64, secs[0..dot], 10) catch return null) * 1000;
    if (dot < secs.len) {
        const frac = secs[dot + 1 .. @min(secs.len, dot + 4)];
        if (frac.len > 0) {
            var scaled = std.fmt.parseInt(i64, frac, 10) catch return null;
            for (frac.len..3) |_| scaled *= 10;
            ms += scaled;
        }
    }
    return ms;
}

test "parseProcStat counts fields from the last parenthesis" {
    const line = "4242 (sk (odd) name) S 17 4240 4242 0 -1 4194560 1234 0 0 0 5 3 0 0 20 0 1 0 987654 12345678 900 184 1 2 140736 0\n";
    const fields = parseProcStat(line) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("sk (odd) name", fields.comm);
    try std.testing.expectEqual(@as(u8, 'S'), fields.state);
    try std.testing.expectEqual(@as(c.pid_t, 17), fields.ppid);
    try std.testing.expectEqual(@as(c.pid_t, 4240), fields.pgrp);
    try std.testing.expectEqual(@as(u64, 987654), fields.start_ticks);
    try std.testing.expectEqual(@as(u64, 140736), fields.stack);
    try std.testing.expect(parseProcStat("4242 (short) S 17\n") == null);
    try std.testing.expect(parseProcStat("no parenthesis") == null);
    try std.testing.expect(parseProcStat("4242 )( S 17") == null);
    try std.testing.expect(parseProcStat("4242 (sleep) S x 1 1 0 -1 0 0 0 0 0 5 3 0 0 20 0 1 0 9 1 1\n") == null);
}

test "parseProcStat takes the parent after a comm holding ') ' and spaces" {
    // A process may name itself anything, including a fake field run.
    const line = "77 (node) S 1 2 3) R 4242 77 77 0 -1 4194560 1 0 0 0 5 3 0 0 20 0 1 0 555 12345678 900\n";
    const fields = parseProcStat(line) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("node) S 1 2 3", fields.comm);
    try std.testing.expectEqual(@as(u8, 'R'), fields.state);
    try std.testing.expectEqual(@as(c.pid_t, 4242), fields.ppid);
    // One that ends before the stack's address.
    try std.testing.expectEqual(@as(u64, 555), fields.start_ticks);
    try std.testing.expectEqual(@as(u64, 0), fields.stack);
}

test "parsePids reads a children file and drops a number the buffer cut in two" {
    var buf: [4]c.pid_t = undefined;
    try std.testing.expectEqualSlices(c.pid_t, &.{ 32803, 32804 }, parsePids("32803 32804 ", 64, &buf));
    try std.testing.expectEqualSlices(c.pid_t, &.{32803}, parsePids("32803 3280", 10, &buf));
    try std.testing.expectEqualSlices(c.pid_t, &.{}, parsePids("32803", 5, &buf));
    try std.testing.expectEqualSlices(c.pid_t, &.{ 1, 2, 3, 4 }, parsePids("1 2 3 4 5 6", 64, &buf));
    try std.testing.expectEqualSlices(c.pid_t, &.{1}, parsePids("1 junk 3", 64, &buf));
}

test "briefOf, childrenOf and argvStartOfPid describe a child, and briefOf that it ended" {
    const t = std.testing;
    const pid = c.fork();
    try t.expect(pid >= 0);
    if (pid == 0) {
        _ = c.execl("/bin/sleep", "sleep", "30", @as([*c]const u8, null));
        c._exit(127);
    }
    var reaped = false;
    defer if (!reaped) {
        _ = c.kill(pid, c.SIGKILL);
        _ = c.waitpid(pid, null, 0);
    };
    // Until the exec it still carries this test's name, and its new arguments come after its new name.
    var argv_buf: [64]u8 = undefined;
    var tries: u32 = 0;
    const brief = while (tries < 500) : (tries += 1) {
        const b = briefOf(pid) orelse return error.TestUnexpectedResult;
        if (std.mem.eql(u8, b.name(), "sleep") and argvStartOfPid(pid, &argv_buf) != null) break b;
        _ = c.usleep(10_000);
    } else return error.ChildNeverNamed;
    try t.expectEqual(c.getpgrp(), brief.pgrp);
    try t.expect(!brief.ended);
    try t.expect(brief.started >= (briefOf(c.getpid()) orelse return error.TestUnexpectedResult).started);

    try t.expectEqualStrings("sleep\x0030\x00", argvStartOfPid(pid, &argv_buf) orelse return error.TestUnexpectedResult);
    try t.expectEqualStrings("slee", argvStartOfPid(pid, argv_buf[0..4]) orelse return error.TestUnexpectedResult);

    var kids_buf: [64]c.pid_t = undefined;
    const kids = childrenOf(c.getpid(), &kids_buf);
    // A Linux kernel may be built without the children file.
    if (kids.len > 0 or c.access("/proc/self/task", c.F_OK) != 0)
        try t.expect(std.mem.indexOfScalar(c.pid_t, kids, pid) != null);

    try t.expectEqual(@as(c_int, 0), c.kill(pid, c.SIGKILL));
    tries = 0;
    while (!(briefOf(pid) orelse return error.TestUnexpectedResult).ended) : (tries += 1) {
        if (tries == 500) return error.ChildNeverEnded;
        _ = c.usleep(10_000);
    }
    try t.expectEqual(pid, c.waitpid(pid, null, 0));
    reaped = true;
    try t.expect(briefOf(pid) == null);
    try t.expect(briefOf(0) == null);
    try t.expect(argvStartOfPid(-1, &argv_buf) == null);
}

test "parentOf answers this process's parent and nothing for a bad pid" {
    try std.testing.expectEqual(@as(?c.pid_t, c.getppid()), parentOf(c.getpid()));
    try std.testing.expectEqual(@as(?c.pid_t, null), parentOf(0));
    try std.testing.expectEqual(@as(?c.pid_t, null), parentOf(-5));
}

test "parseUptimeMs keeps millisecond precision" {
    try std.testing.expectEqual(@as(?i64, 12345670), parseUptimeMs("12345.67 99.00\n"));
    try std.testing.expectEqual(@as(?i64, 5000), parseUptimeMs("5\n"));
    try std.testing.expectEqual(@as(?i64, 1234), parseUptimeMs("1.2345 0\n"));
    try std.testing.expectEqual(@as(?i64, null), parseUptimeMs("x.5 0"));
}

test "argvOfPid, exeOfPid and infoOfPid describe this process" {
    if (!can_inspect_processes) return error.SkipZigTest;
    const self_pid = c.getpid();
    const info = infoOfPid(self_pid) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(c.getppid(), info.ppid);
    try std.testing.expectEqual(c.getuid(), info.uid);
    try std.testing.expect(info.age_ms >= 0);

    var argv_buf: [65536]u8 = undefined;
    const argv = argvOfPid(self_pid, &argv_buf) orelse return error.TestUnexpectedResult;
    try std.testing.expect(argv.len > 0 and argv[argv.len - 1] != 0);
    // Room for the arguments is enough: the environment never counts against the buffer.
    const exact = try std.testing.allocator.alloc(u8, argv.len + 1);
    defer std.testing.allocator.free(exact);
    try std.testing.expectEqualStrings(argv, argvOfPid(self_pid, exact) orelse return error.TestUnexpectedResult);

    var exe_buf: [4096]u8 = undefined;
    var own_buf: [4096]u8 = undefined;
    const own = exePath(&own_buf) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(own, exeOfPid(self_pid, &exe_buf) orelse return error.TestUnexpectedResult);

    try std.testing.expect(infoOfPid(-1) == null);
    var tiny: [1]u8 = undefined;
    try std.testing.expect(argvOfPid(self_pid, &tiny) == null);
}

test "setProcessName renames the calling process" {
    if (!is_linux) return error.SkipZigTest;
    var saved_buf: [64]u8 = undefined;
    const saved = std.mem.trimEnd(u8, readProcBlock(c.getpid(), "comm", &saved_buf) orelse return error.TestUnexpectedResult, "\n");
    var restore: [16:0]u8 = @splat(0);
    @memcpy(restore[0..@min(saved.len, 15)], saved[0..@min(saved.len, 15)]);
    defer setProcessName(&restore);

    setProcessName("sk-name-test");
    var now_buf: [64]u8 = undefined;
    const now = readProcBlock(c.getpid(), "comm", &now_buf) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("sk-name-test", std.mem.trimEnd(u8, now, "\n"));
}

/// A `signal()` handler slot: what libc calls `sig_t`.
pub const SigHandler = ?*const fn (c_int) callconv(.c) void;

/// `SIG_DFL` as a VALUE. <signal.h> defines it as a cast of 0 to a
/// function pointer, and translate-c renders that as a `@compileError`
/// on Darwin — so `c.SIG_DFL` compiles on Linux and breaks the macOS
/// build the moment anything references it. That is not hypothetical:
/// it is what stopped `smoke-e2e` building here at all.
///
/// A null function pointer IS 0, which is what the macro expands to, so
/// this is the same value with a type Zig can carry. `SIG_IGN` gets no
/// twin on purpose — its raw value (1) violates fn-pointer alignment on
/// aarch64-macos; use the no-op handler `sigNoop` instead.
pub const sig_dfl: SigHandler = null;

/// Make the calling process die when its parent does. Called in a
/// forked child, before exec.
///
/// Linux: `prctl(PR_SET_PDEATHSIG, SIGKILL)`. That is a *process
/// attribute* and SURVIVES execve — the only reason it is usable here,
/// since every caller execs immediately afterwards.
///
/// **macOS has no equivalent, and this is deliberately a no-op rather
/// than a kqueue watch.** `EVFILT_PROC`/`NOTE_EXIT` on the parent needs
/// a live kqueue fd and a thread to read it; execve destroys both
/// microseconds later, so the watch would be gone before the child is
/// even the program it is meant to supervise. Covering an exec'd child
/// would take a supervisor process wedged between parent and child.
///
/// Do not add one on the strength of the orphan bug: PDEATHSIG never
/// covered that case on Linux either. The worst orphan a rig leaves is
/// an AUTOSTARTED replacement daemon — double-forked, child of init,
/// nobody's descendant. What catches it on both platforms is the
/// environment sweep built on `listPids` + `environOfPid`.
pub fn dieWithParent() void {
    if (is_linux) {
        const PR_SET_PDEATHSIG: c_long = 1;
        _ = c.syscall(@intFromEnum(std.os.linux.SYS.prctl), PR_SET_PDEATHSIG, @as(c_long, c.SIGKILL));
    }
}

/// Rename the calling process as ps, top and pgrep show it.
///
/// Linux: `prctl(PR_SET_NAME)`, truncated by the kernel to 15 bytes. It names the calling
/// THREAD, which is the process only when called from the main thread. Without it a process
/// exec'd from the literal "/proc/self/exe" is named "exe". macOS: no-op; the name there
/// already comes from the resolved path `selfExecPathZ` execs.
pub fn setProcessName(name: [*:0]const u8) void {
    if (is_linux) {
        const PR_SET_NAME: c_long = 15;
        _ = c.syscall(@intFromEnum(std.os.linux.SYS.prctl), PR_SET_NAME, @as(c_ulong, @intFromPtr(name)));
    }
}

/// memfd_create is in both glibc and musl libc but its declaration
/// hides behind _GNU_SOURCE, which the translate-c pass doesn't
/// define — declare it ourselves (Linux-only; resolved at link).
extern fn memfd_create(name: [*:0]const u8, flags: c_uint) c_int;

/// Anonymous file fd, sized and CLOEXEC — the shm backing for
/// keymaps the mux daemon hands to Wayland apps. Linux: memfd.
/// macOS: shm_open with a throwaway name, unlinked immediately.
///
/// **`size == 0` means "create it, do not size it"**, and that
/// distinction is load-bearing on macOS: a POSIX shared-memory object
/// there accepts `ftruncate` EXACTLY ONCE, and any later call fails
/// with EINVAL. So a caller that sizes the object itself (the browser
/// helper mints a frame buffer, then truncates it to the view's real
/// dimensions) must not have that one chance spent here on a zero-sized
/// truncate. Linux's memfd has no such rule and can be resized freely;
/// passing 0 there simply skips a redundant syscall.
pub fn anonFileFd(size: usize) c_int {
    var fd: c_int = -1;
    if (is_linux) {
        fd = memfd_create("sketerm-anon", 1); // MFD_CLOEXEC
    } else {
        var name_buf: [64]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&name_buf, "/sketerm-anon-{d}", .{c.getpid()}, 0) catch return -1;
        // shm_open is variadic on Darwin — the mode needs a fixed type.
        fd = c.shm_open(name.ptr, c.O_RDWR | c.O_CREAT | c.O_EXCL, @as(c.mode_t, 0o600));
        if (fd >= 0) {
            _ = c.shm_unlink(name.ptr);
            _ = c.fcntl(fd, c.F_SETFD, c.FD_CLOEXEC);
        }
    }
    if (fd < 0) return -1;
    if (size != 0 and c.ftruncate(fd, @intCast(size)) != 0) {
        _ = c.close(fd);
        return -1;
    }
    return fd;
}

/// Tests only: `anonFileFd` for one that plays an app whose memory is read,
/// written and resized through the descriptor. A macOS shared-memory object
/// can only be mapped, so there it is an unlinked file.
pub fn testMemoryFd(size: usize) c_int {
    if (is_linux) return anonFileFd(size);
    var path = "/tmp/sketerm-mem-XXXXXX".*;
    const fd = c.mkstemp(&path);
    if (fd < 0) return -1;
    _ = c.unlink(&path);
    _ = c.fcntl(fd, c.F_SETFD, c.FD_CLOEXEC);
    if (c.ftruncate(fd, @intCast(size)) != 0) {
        _ = c.close(fd);
        return -1;
    }
    return fd;
}

/// exePath with a NUL terminator — for execv/dirname-style callers.
pub fn exePathZ(buf: *[4096:0]u8) ?[:0]const u8 {
    var tmp: [4096]u8 = undefined;
    const p = exePath(&tmp) orelse return null;
    if (p.len >= buf.len) return null;
    @memcpy(buf[0..p.len], p);
    buf[p.len] = 0;
    return buf[0..p.len :0];
}

/// The file this program was started from, which may be another build by now:
/// an upgrade puts a new file in the place of the running one, and Linux then
/// adds " (deleted)" to the name of the old.
pub fn installedPathZ(buf: *[4096:0]u8) ?[:0]const u8 {
    const running = exePathZ(buf) orelse return null;
    const gone = " (deleted)";
    if (!is_linux or !std.mem.endsWith(u8, running, gone)) return running;
    const len = running.len - gone.len;
    buf[len] = 0;
    return buf[0..len :0];
}

/// C stdio streams. glibc exports stdin/stdout/stderr as extern
/// `FILE *` variables, so `c.stdout` is a value. Darwin's <stdio.h>
/// defines them as macros over __stdinp/__stdoutp/__stderrp, which
/// translate-c renders as inline FUNCTIONS — referencing `c.stdout`
/// there yields a function, not a stream. Always go through these.
/// Return type is `?*c.FILE`, not `[*c]c.FILE`: glibc's FILE
/// translates as an opaque struct, and C pointers to opaque types
/// are rejected; Darwin's sized `[*c]FILE` coerces to `?*FILE`.
/// Neuter SIGPIPE process-wide with a no-op handler. The libc `SIG_IGN`
/// macro fails translate-c (function-pointer cast) and its raw value (1)
/// violates fn-pointer alignment on aarch64-macos; a no-op handler is
/// equivalent here: write() still returns EPIPE, the process just does
/// not die. Every entry point that writes to sockets a peer can drop
/// (the daemon, the MCP server, rigs hosting a daemon in-process) calls
/// this once at startup.
pub fn ignoreSigpipe() void {
    _ = c.signal(c.SIGPIPE, &sigNoop);
}

/// To ignore a signal in every build (see `sig_dfl`); unlike an ignored one, it is back to its default after an exec.
pub fn sigNoop(_: c_int) callconv(.c) void {}

/// For a child just before its exec, which itself resets only what is caught: a program started with `&` by a
/// script has SIGINT and SIGQUIT ignored, and would hand that down to everything it starts.
pub fn defaultSignals() void {
    var sig: c_int = 1;
    while (sig < 32) : (sig += 1) _ = c.signal(sig, null);
}

pub inline fn stdin() ?*c.FILE {
    return if (is_macos) c.stdin() else c.stdin;
}
pub inline fn stdout() ?*c.FILE {
    return if (is_macos) c.stdout() else c.stdout;
}
pub inline fn stderr() ?*c.FILE {
    return if (is_macos) c.stderr() else c.stderr;
}

/// Cross-thread wakeup primitive for poll loops. Linux: an eventfd
/// (one fd, kernel-coalesced counter). macOS/other: a non-blocking
/// pipe pair. Poll `read_fd`; `signal()` from any thread.
pub const Wakeup = struct {
    read_fd: c_int,
    write_fd: c_int,

    pub fn init() !Wakeup {
        if (is_linux) {
            const efd = c.eventfd(0, c.EFD_NONBLOCK | c.EFD_CLOEXEC);
            if (efd < 0) return error.WakeupInit;
            return .{ .read_fd = efd, .write_fd = efd };
        }
        var fds: [2]c_int = undefined;
        if (c.pipe(&fds) != 0) return error.WakeupInit;
        for (fds) |fd| {
            _ = c.fcntl(fd, c.F_SETFD, c.FD_CLOEXEC);
            const fl = c.fcntl(fd, c.F_GETFL);
            _ = c.fcntl(fd, c.F_SETFL, fl | c.O_NONBLOCK);
        }
        return .{ .read_fd = fds[0], .write_fd = fds[1] };
    }

    /// Async-signal-safe, callable from any thread. Loops on EINTR;
    /// a full pipe is fine (the reader is already pending wakeup).
    pub fn signal(self: Wakeup) void {
        const one: u64 = 1;
        const n: usize = if (is_linux) 8 else 1;
        while (true) {
            const w = c.write(self.write_fd, &one, n);
            if (w >= 0) break;
            if (std.posix.errno(w) != .INTR) break;
        }
    }

    pub fn close(self: Wakeup) void {
        _ = c.close(self.read_fd);
        if (self.write_fd != self.read_fd) _ = c.close(self.write_fd);
    }
};

/// Per-user runtime directory for sockets: $XDG_RUNTIME_DIR when set,
/// else the OS's private user directory, then $TMPDIR or /tmp. Resolve
/// Linux's /run/user/<uid> even in SSH/agent shells without XDG variables:
/// falling straight back to /tmp starts a second per-user broker, whose
/// federation link repeatedly evicts the desktop broker's link.
pub fn runtimeDir() []const u8 {
    return runtimeDirFrom(envValue("XDG_RUNTIME_DIR"), envValue("TMPDIR"));
}

fn envValue(name: [*:0]const u8) ?[]const u8 {
    const p = c.getenv(name) orelse return null;
    return std.mem.span(@as([*:0]const u8, @ptrCast(p)));
}

/// `runtimeDir` for another process of THIS USER's environment block.
/// The result borrows an argument or the OS-default path buffer.
pub fn runtimeDirFrom(xdg_runtime_dir: ?[]const u8, tmpdir: ?[]const u8) []const u8 {
    if (xdg_runtime_dir) |s| {
        if (s.len > 0) return s;
    }
    if (is_linux) if (linuxRuntimeDir()) |dir| return dir;
    if (is_macos) {
        // $TMPDIR is the per-user temp dir, but a non-interactive SSH
        // session may not have it in the environment — so a daemon
        // launched at GUI login and a `sketerm-mux --proxy` bridge
        // arriving over SSH would resolve DIFFERENT default sockets
        // and never find each other. confstr returns the same
        // /var/folders/.../T path directly, set or not. The static
        // buffer outlives the slice (same as the env spans above).
        const S = struct {
            var buf: [128]u8 = undefined;
        };
        const n = c.confstr(c._CS_DARWIN_USER_TEMP_DIR, &S.buf, S.buf.len);
        // confstr's count includes the trailing NUL; the path has a
        // trailing slash. Keep it only if it fits Darwin's 104-byte
        // sun_path with room for sketerm/<pid>.sock.
        if (n > 1 and n <= S.buf.len and n < 70) {
            return std.mem.trimEnd(u8, S.buf[0 .. n - 1], "/");
        }
    }
    return runtimeTempDir(tmpdir);
}

/// logind creates this directory independently of whether a particular
/// process inherited XDG_RUNTIME_DIR. Never create it ourselves or select
/// another user's/public directory. Re-check each time: logout can remove it.
fn linuxRuntimeDir() ?[]const u8 {
    const S = struct {
        threadlocal var buf: [64:0]u8 = undefined;
    };
    const uid = c.getuid();
    const path = std.fmt.bufPrintSentinel(&S.buf, "/run/user/{d}", .{uid}, 0) catch return null;
    var st: c.struct_stat = undefined;
    if (c.lstat(path.ptr, &st) != 0 or !privateRuntimeDir(st, uid)) return null;
    return path;
}

fn privateRuntimeDir(st: c.struct_stat, uid: c.uid_t) bool {
    return st.st_uid == uid and (st.st_mode & c.S_IFMT) == c.S_IFDIR and (st.st_mode & 0o777) == 0o700;
}

fn runtimeTempDir(tmpdir: ?[]const u8) []const u8 {
    if (tmpdir) |s| {
        // Unix socket sun_path is 104 bytes on Darwin — a long
        // /var/folders path still leaves room for sketerm/<pid>.sock.
        if (s.len > 0 and s.len < 70) return std.mem.trimEnd(u8, s, "/");
    }
    return "/tmp";
}

test "an explicit runtime stays isolated; a missing XDG uses the OS user directory" {
    const t = std.testing;
    try t.expectEqualStrings("/isolated/runtime", runtimeDirFrom("/isolated/runtime", "/var/tmp/"));
    if (is_linux) {
        if (linuxRuntimeDir()) |dir| {
            // The desktop, an SSH shell and an agent with TMPDIR must
            // all reach the same broker when no explicit XDG overrides it.
            var expected: [64]u8 = undefined;
            const desktop = try std.fmt.bufPrint(&expected, "/run/user/{d}", .{c.getuid()});
            try t.expectEqualStrings(desktop, dir);
            try t.expectEqualStrings(desktop, runtimeDirFrom(null, null));
            try t.expectEqualStrings(desktop, runtimeDirFrom("", "/var/tmp/"));
        } else {
            try t.expectEqualStrings("/var/tmp", runtimeDirFrom("", "/var/tmp/"));
            try t.expectEqualStrings("/tmp", runtimeDirFrom(null, null));
        }
    }
    try t.expectEqualStrings("/var/tmp", runtimeTempDir("/var/tmp/"));
    try t.expectEqualStrings("/tmp", runtimeTempDir(null));
}

test "the Linux runtime fallback accepts only a private directory owned by this user" {
    const t = std.testing;
    var st = std.mem.zeroes(c.struct_stat);
    st.st_uid = 1000;
    st.st_mode = c.S_IFDIR | 0o700;
    try t.expect(privateRuntimeDir(st, 1000));
    try t.expect(!privateRuntimeDir(st, 1001));
    st.st_mode = c.S_IFDIR | 0o755;
    try t.expect(!privateRuntimeDir(st, 1000));
    st.st_mode = c.S_IFREG | 0o700;
    try t.expect(!privateRuntimeDir(st, 1000));
    st.st_mode = c.S_IFLNK | 0o700;
    try t.expect(!privateRuntimeDir(st, 1000));
}

test "runtimeDir returns something usable" {
    const dir = runtimeDir();
    try std.testing.expect(dir.len > 0);
    try std.testing.expect(dir[0] == '/');
}

test "unixPeerPid identifies a Unix socket peer" {
    var pair: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), socketpairCloexec(&pair));
    defer _ = c.close(pair[0]);
    defer _ = c.close(pair[1]);
    try std.testing.expectEqual(@as(?c.pid_t, c.getpid()), unixPeerPid(pair[0]));
}

test "Wakeup signal/read round-trip" {
    const wk = try Wakeup.init();
    defer wk.close();
    wk.signal();
    var pfd = [_]c.struct_pollfd{
        .{ .fd = wk.read_fd, .events = c.POLLIN, .revents = 0 },
    };
    const n = c.poll(&pfd, 1, 1000);
    try std.testing.expect(n == 1);
    try std.testing.expect(pfd[0].revents & c.POLLIN != 0);
}

test "listPids finds this process among the live pids" {
    var buf: [8192]c.pid_t = undefined;
    const pids = listPids(&buf);
    try std.testing.expect(pids.len > 1);
    const self = c.getpid();
    for (pids) |pid| {
        if (pid == self) return;
    }
    return error.SelfNotListed;
}

test "environOfPid returns a well-formed inherited environment" {
    // PATH is inherited across the exec that started this test runner,
    // so it is in the exec-time snapshot on both platforms. (A marker
    // set by THIS process would not be — see the next test.)
    var buf: [64 * 1024]u8 = undefined;
    const env = environOfPid(c.getpid(), &buf) orelse return error.NoEnviron;
    try std.testing.expect(std.mem.indexOf(u8, env, "PATH=") != null);

    // NUL-separated KEY=VALUE, the shape both sweeps parse.
    var it = std.mem.splitScalar(u8, env, 0);
    var pairs: usize = 0;
    while (it.next()) |entry| {
        if (entry.len == 0) continue;
        if (std.mem.indexOfScalar(u8, entry, '=') != null) pairs += 1;
    }
    try std.testing.expect(pairs > 0);
}

test "environOfPid reflects exec time, not the live environment" {
    // Pins the semantic both callers depend on, on BOTH platforms: a
    // process marks a child before exec, never itself afterwards. If
    // this ever starts passing, someone has changed the mechanism and
    // the sweeps' "set it in the child before execv" contract needs
    // rechecking rather than celebrating.
    const key = "SKETERM_PLATFORM_LIVE_ONLY_PROBE";
    try std.testing.expectEqual(@as(c_int, 0), c.setenv(key, "1", 1));
    defer _ = @import("env.zig").unset(key);

    var buf: [64 * 1024]u8 = undefined;
    const env = environOfPid(c.getpid(), &buf) orelse return error.NoEnviron;
    try std.testing.expect(std.mem.indexOf(u8, env, key) == null);
}

test "environOfPid fails closed rather than truncating" {
    // Too small to hold the block: null, never a partial answer a
    // substring search would misread as "this process is not mine".
    var tiny: [16]u8 = undefined;
    try std.testing.expect(environOfPid(c.getpid(), &tiny) == null);
    var buf: [4096]u8 = undefined;
    try std.testing.expect(environOfPid(-1, &buf) == null);
    try std.testing.expect(environOfPid(0, &buf) == null);
}

/// A file system's size and room, counted in blocks of `frsize` bytes.
pub const Statvfs = struct { bsize: u64, frsize: u64, blocks: u64, bfree: u64, bavail: u64, files: u64, ffree: u64, namemax: u64 };

/// musl's `struct statvfs` carries an anonymous bitfield that translate-c
/// turns opaque, so on those targets the (verified, 64-bit LE) layout is
/// declared by hand rather than serving made-up numbers as `bavail = 0`.
const MuslStatvfs = extern struct {
    f_bsize: c_ulong,
    f_frsize: c_ulong,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_favail: u64,
    f_fsid: c_ulong,
    f_flag: c_ulong,
    f_namemax: c_ulong,
    f_type: c_uint,
    __reserved: [5]c_int,
};

/// Null when `path` cannot be reached. Waits as long as the file system's server does.
pub fn statvfs(path: [*:0]const u8) ?Statvfs {
    if (comptime @typeInfo(c.struct_statvfs) == .@"opaque") {
        comptime {
            if (@sizeOf(c_ulong) != 8 or @import("builtin").cpu.arch.endian() != .little)
                @compileError("hand-declared musl statvfs layout is only verified for 64-bit little-endian targets");
            std.debug.assert(@sizeOf(MuslStatvfs) == 112);
            std.debug.assert(@offsetOf(MuslStatvfs, "f_bavail") == 32);
            std.debug.assert(@offsetOf(MuslStatvfs, "f_namemax") == 80);
        }
        const S = struct {
            extern "c" fn statvfs(path: [*:0]const u8, buf: *MuslStatvfs) c_int;
        };
        var st: MuslStatvfs = undefined;
        if (S.statvfs(path, &st) != 0) return null;
        return .{ .bsize = st.f_bsize, .frsize = st.f_frsize, .blocks = st.f_blocks, .bfree = st.f_bfree, .bavail = st.f_bavail, .files = st.f_files, .ffree = st.f_ffree, .namemax = st.f_namemax };
    }
    var st: c.struct_statvfs = undefined;
    if (c.statvfs(path, &st) != 0) return null;
    return .{ .bsize = st.f_bsize, .frsize = st.f_frsize, .blocks = st.f_blocks, .bfree = st.f_bfree, .bavail = st.f_bavail, .files = st.f_files, .ffree = st.f_ffree, .namemax = st.f_namemax };
}

/// An `st_dev` as the unsigned number the daemon keeps and sends. Darwin's
/// is a signed 32-bit one, and negative for a virtual filesystem (`/dev`).
pub fn devNumber(dev: c.dev_t) u64 {
    return if (is_macos) @as(u32, @bitCast(dev)) else dev;
}

/// A stat result's modification time in seconds since the epoch.
pub fn mtimeSecs(st: *const c.struct_stat) i64 {
    return if (@hasField(c.struct_stat, "st_mtim")) st.st_mtim.tv_sec else st.st_mtimespec.tv_sec;
}

test "dropEnvironment removes exactly the entries it is told to" {
    const t = std.testing;
    // This process is no child about to exec: compact a copy, never the startup array.
    @import("env.zig").detachEnviron();
    _ = c.setenv("SKETERM_DROPTEST_GONE", "1", 1);
    _ = c.setenv("SKETERM_DROPTEST_KEPT", "2", 1);
    defer _ = @import("env.zig").unset("SKETERM_DROPTEST_KEPT");
    dropEnvironment(&struct {
        fn drop(entry: []const u8) bool {
            return std.mem.startsWith(u8, entry, "SKETERM_DROPTEST_GONE=");
        }
    }.drop);
    try t.expect(c.getenv("SKETERM_DROPTEST_GONE") == null);
    try t.expectEqualStrings("2", std.mem.span(@as([*:0]const u8, @ptrCast(c.getenv("SKETERM_DROPTEST_KEPT").?))));
    try t.expect(c.getenv("PATH") != null);
}
