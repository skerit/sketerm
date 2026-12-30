//! How this computer is doing, for the `.list` reply (`wire.Machine`).
//!
//! A window polls it every few seconds and the broker has one thread for everything, so nothing
//! here waits for a disk, a server or another process; what the system does not say at once is
//! null.

const std = @import("std");
const c = @import("../c.zig").c;
const atomicwrite = @import("../util/atomicwrite.zig");
const clock = @import("../util/clock.zig");
const env = @import("../util/env.zig");
const mounts = @import("../util/mounts.zig");
const platform = @import("../util/platform.zig");
const publicaddr = @import("../util/publicaddr.zig");
const publicdial = @import("../util/publicdial.zig");
const strz = @import("../util/strz.zig");
const wire = @import("wire.zig");

/// The least time between two samples of the processors.
const CPU_EVERY_MS: i64 = 1000;
/// The least time between two looks at what seldom changes: the disk, each of which reads the
/// mount table, and the network.
const SELDOM_MS: i64 = 10_000;

/// What a broker keeps between two replies.
pub const Sampler = struct {
    boot_ms: ?i64 = null,
    cpu: Cpu = .{},
    disk: Space = .{},
    ip: ?Ip = null,
    /// Monotonic ms of the last look at `disk` and `ip`; 0 = never.
    seldom_ms: i64 = 0,

    /// The computer now. Its strings live in `arena`.
    /// @param daemon_ms wall ms this broker started, 0 = unknown.
    pub fn read(self: *Sampler, arena: std.mem.Allocator, sock_path: []const u8, daemon_ms: i64) wire.Machine {
        const now = clock.nowMs();
        if (self.boot_ms == null) self.boot_ms = keptBootMs(sock_path);
        if (self.seldom_ms == 0 or now - self.seldom_ms >= SELDOM_MS) {
            self.disk = homeSpace();
            self.ip = ownAddress();
            self.seldom_ms = now;
        }
        const cores = c.sysconf(c._SC_NPROCESSORS_ONLN);
        const mem = memory();
        return .{
            .hostname = hostname(arena),
            .os = osName(arena),
            .boot_ms = self.boot_ms,
            .daemon_ms = if (daemon_ms != 0) daemon_ms else null,
            .cores = if (cores > 0) @intCast(cores) else null,
            .load_x100 = load(),
            .cpu_pct = self.cpu.sample(now, cpuTicks),
            .mem_total = mem.total,
            .mem_available = mem.available,
            .swap_total = mem.swap_total,
            .swap_free = mem.swap_free,
            .disk_total = self.disk.total,
            .disk_free = self.disk.free,
            .ip = if (self.ip) |ip| ipText(arena, ip) else "",
        };
    }
};

// ── names ────────────────────────────────────────────────────────

fn hostname(arena: std.mem.Allocator) []const u8 {
    var buf: [256]u8 = undefined;
    if (c.gethostname(&buf, buf.len) != 0) return "";
    return textOf(arena, std.mem.sliceTo(&buf, 0));
}

fn osName(arena: std.mem.Allocator) []const u8 {
    var buf: [4096]u8 = undefined;
    var name: [256]u8 = undefined;
    if (platform.is_macos) {
        const release = sysctl("kern.osproductversion", &buf) orelse return "macOS";
        return textOf(arena, std.fmt.bufPrint(&name, "macOS {s}", .{std.mem.sliceTo(release, 0)}) catch "macOS");
    }
    const text = platform.readFileStart("/etc/os-release", &buf) orelse
        platform.readFileStart("/usr/lib/os-release", &buf) orelse return "";
    return textOf(arena, releaseName(&name, text));
}

fn textOf(arena: std.mem.Allocator, bytes: []const u8) []const u8 {
    const buf = arena.alloc(u8, bytes.len) catch return "";
    return strz.displayText(buf, bytes);
}

/// The readable name an os-release file gives, into `buf`; "" when it gives none.
fn releaseName(buf: []u8, text: []const u8) []const u8 {
    for ([_][]const u8{ "PRETTY_NAME=", "NAME=" }) |key| {
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, key)) continue;
            const name = assignedValue(buf, line[key.len..]);
            if (name.len > 0) return name;
        }
    }
    return "";
}

/// The value of a shell assignment, its quotes and backslashes taken away.
fn assignedValue(buf: []u8, raw: []const u8) []const u8 {
    const value = std.mem.trim(u8, raw, " \t");
    const quoted = value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0];
    const inner = if (quoted) value[1 .. value.len - 1] else value;
    const literal = quoted and value[0] == '\'';
    var used: usize = 0;
    var i: usize = 0;
    while (i < inner.len and used < buf.len) : (i += 1) {
        if (!literal and inner[i] == '\\' and i + 1 < inner.len) i += 1;
        buf[used] = inner[i];
        used += 1;
    }
    return buf[0..used];
}

// ── when it started ──────────────────────────────────────────────

/// `bootMs`, the same for every daemon that serves `sock_path` until the computer starts again:
/// setting the wall clock moves the answer, and a moved one would read as a restart.
fn keptBootMs(sock_path: []const u8) ?i64 {
    var run_buf: [96]u8 = undefined;
    var path_buf: [4096:0]u8 = undefined;
    const run = runId(&run_buf) orelse return bootMs();
    if (sock_path.len == 0) return bootMs();
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}.boot", .{sock_path}, 0) catch return bootMs();
    var line_buf: [160]u8 = undefined;
    if (platform.readFileStart(path, &line_buf)) |line| if (bootMsOf(line, run)) |kept| return kept;
    const ms = bootMs() orelse return null;
    if (std.fmt.bufPrint(&line_buf, "{s} {d}\n", .{ run, ms })) |line| {
        atomicwrite.writeCacheFile(path, line, 0o600) catch {};
    } else |_| {}
    return ms;
}

/// The time a kept line gives when it is of this `run`.
fn bootMsOf(line: []const u8, run: []const u8) ?i64 {
    if (!std.mem.startsWith(u8, line, run) or line.len <= run.len or line[run.len] != ' ') return null;
    if (line[line.len - 1] != '\n') return null;
    return std.fmt.parseInt(i64, line[run.len + 1 .. line.len - 1], 10) catch null;
}

/// What tells this run of the computer from every other one. A container that starts again has
/// the same kernel and only a new first process.
fn runId(buf: []u8) ?[]const u8 {
    if (platform.is_macos) return std.mem.sliceTo(sysctl("kern.bootsessionuuid", buf) orelse return null, 0);
    var id_buf: [64]u8 = undefined;
    const id = std.mem.trimEnd(u8, platform.readFileStart("/proc/sys/kernel/random/boot_id", &id_buf) orelse return null, "\n");
    const first = platform.briefOf(1);
    return std.fmt.bufPrint(buf, "{s}-{d}", .{ id, if (first) |f| f.started else 0 }) catch null;
}

/// Wall ms this computer started; for a container, when that started.
fn bootMs() ?i64 {
    if (platform.is_macos) {
        var tv: c.struct_timeval = undefined;
        const got = sysctl("kern.boottime", std.mem.asBytes(&tv)) orelse return null;
        if (got.len != @sizeOf(c.struct_timeval)) return null;
        return @as(i64, tv.tv_sec) * 1000 + @divTrunc(@as(i64, tv.tv_usec), 1000);
    }
    // This clock counts from the kernel's start, sleep included.
    var up: c.struct_timespec = undefined;
    if (c.clock_gettime(c.CLOCK_BOOTTIME, &up) != 0) return null;
    const kernel = clock.wallMs() - (@as(i64, @intCast(up.tv_sec)) * 1000 + @divTrunc(@as(i64, @intCast(up.tv_nsec)), 1_000_000));
    const hz = c.sysconf(c._SC_CLK_TCK);
    const first = platform.briefOf(1) orelse return kernel;
    return if (hz > 0) kernel + @as(i64, @intCast(first.started * 1000 / @as(u64, @intCast(hz)))) else kernel;
}

// ── processors ───────────────────────────────────────────────────

/// The load averages of 1, 5 and 15 minutes, times 100.
fn load() ?[3]u32 {
    var avg: [3]f64 = undefined;
    if (c.getloadavg(&avg, avg.len) != avg.len) return null;
    var out: [3]u32 = undefined;
    for (avg, &out) |a, *o| o.* = if (a > 0) @intFromFloat(@min(@round(a * 100), 4e9)) else 0;
    return out;
}

/// macOS counts in 32 bits, which run over after weeks.
const Count = if (platform.is_macos) u32 else u64;

/// How long all processors together were busy and idle since the computer started.
const Ticks = struct { busy: Count, idle: Count };

const Cpu = struct {
    last: ?Ticks = null,
    /// Monotonic ms of `last`.
    at_ms: i64 = 0,
    pct: ?u8 = null,

    /// The busy share between the last two samples; within `CPU_EVERY_MS` of the last one,
    /// what it was then.
    fn sample(self: *Cpu, now_ms: i64, read: *const fn () ?Ticks) ?u8 {
        if (self.last != null and now_ms - self.at_ms < CPU_EVERY_MS) return self.pct;
        const ticks = read();
        if (self.last) |old| self.pct = if (ticks) |new| busyShare(old, new) orelse self.pct else null;
        self.last = ticks;
        self.at_ms = now_ms;
        return self.pct;
    }
};

/// How much of the time between two samples was busy, 0..100; null when none passed.
fn busyShare(old: Ticks, new: Ticks) ?u8 {
    const busy = grown(old.busy, new.busy);
    const total = busy + grown(old.idle, new.idle);
    if (total == 0) return null;
    return @intCast((busy * 100 + total / 2) / total);
}

/// Linux's time waiting for disks, part of the idle time, may run backwards.
fn grown(old: Count, new: Count) u64 {
    return if (platform.is_macos) new -% old else new -| old;
}

fn cpuTicks() ?Ticks {
    if (platform.is_macos) {
        // user, system, idle, nice
        var states: [4]c_uint = undefined;
        var count: c_uint = states.len;
        if (mach.host == 0) mach.host = mach.mach_host_self();
        if (mach.host_statistics(mach.host, mach.HOST_CPU_LOAD_INFO, &states, &count) != 0 or count < states.len) return null;
        return .{ .busy = @truncate(@as(u64, states[0]) + states[1] + states[3]), .idle = states[2] };
    }
    var buf: [1024]u8 = undefined;
    return parseCpuTicks(platform.readFileStart("/proc/stat", &buf) orelse return null);
}

/// <mach/mach_host.h>, which the translated headers leave out.
const mach = struct {
    const HOST_CPU_LOAD_INFO: c_int = 3;
    /// Asked for once: every call takes another reference to the same port.
    var host: c_uint = 0;
    extern "c" fn mach_host_self() c_uint;
    extern "c" fn host_statistics(host: c_uint, flavor: c_int, info: *[4]c_uint, count: *c_uint) c_int;
};

/// The line of /proc/stat for all processors: user, nice, system, idle, iowait, irq, softirq,
/// steal. What a later column counts is counted in user already.
fn parseCpuTicks(text: []const u8) ?Ticks {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    const line = while (lines.next()) |l| {
        if (std.mem.startsWith(u8, l, "cpu ")) break l;
    } else return null;
    var out = Ticks{ .busy = 0, .idle = 0 };
    var columns = std.mem.tokenizeScalar(u8, line["cpu ".len..], ' ');
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        const n = std.fmt.parseInt(Count, columns.next() orelse break, 10) catch return null;
        if (i == 3 or i == 4) out.idle +|= n else out.busy +|= n;
    }
    return if (i < 4) null else out;
}

// ── memory ───────────────────────────────────────────────────────

const Memory = struct { total: ?u64 = null, available: ?u64 = null, swap_total: ?u64 = null, swap_free: ?u64 = null };

fn memory() Memory {
    if (platform.is_macos) {
        var out = Memory{ .total = sysctlNumber("hw.memsize") };
        // What Activity Monitor counts as free: unused pages, cached files, and pages an app
        // has marked as ones it can do without.
        const page = c.sysconf(c._SC_PAGESIZE);
        const free = sysctlNumber("vm.page_free_count");
        const files = sysctlNumber("vm.page_pageable_external_count");
        const purgeable = sysctlNumber("vm.page_purgeable_count");
        if (page > 0 and free != null and files != null and purgeable != null)
            out.available = (free.? + files.? + purgeable.?) * @as(u64, @intCast(page));
        var swap: c.struct_xsw_usage = undefined;
        if (sysctl("vm.swapusage", std.mem.asBytes(&swap))) |got| if (got.len == @sizeOf(c.struct_xsw_usage)) {
            out.swap_total = swap.xsu_total;
            out.swap_free = swap.xsu_avail;
        };
        return out;
    }
    var buf: [8192]u8 = undefined;
    return parseMeminfo(platform.readFileStart("/proc/meminfo", &buf) orelse return .{});
}

fn parseMeminfo(text: []const u8) Memory {
    return .{
        .total = meminfoBytes(text, "MemTotal"),
        .available = meminfoBytes(text, "MemAvailable"),
        .swap_total = meminfoBytes(text, "SwapTotal"),
        .swap_free = meminfoBytes(text, "SwapFree"),
    };
}

/// The amount a /proc/meminfo line gives for `key`; null when there is none to read.
fn meminfoBytes(text: []const u8, key: []const u8) ?u64 {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key) or line.len == key.len or line[key.len] != ':') continue;
        var words = std.mem.tokenizeAny(u8, line[key.len + 1 ..], " \t");
        const n = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null;
        const unit = words.next() orelse return n;
        return if (std.mem.eql(u8, unit, "kB")) std.math.mul(u64, n, 1024) catch null else null;
    }
    return null;
}

// ── disk ─────────────────────────────────────────────────────────

const Space = struct { total: ?u64 = null, free: ?u64 = null };

/// File systems this kernel answers for by itself. Any other, a network mount above all, may
/// leave the caller waiting for a server that is gone, for minutes.
const LOCAL_FS = [_][]const u8{
    "ext2",  "ext3",   "ext4",    "xfs",      "btrfs",   "zfs",   "bcachefs", "f2fs", "jfs",  "reiserfs", "nilfs2",
    "tmpfs", "ramfs",  "overlay", "ecryptfs", "vfat",    "exfat", "ntfs3",    "hfs",  "apfs", "hfsplus",  "ufs",
    "msdos", "rootfs", "erofs",   "squashfs", "iso9660",
};

/// The file system that holds the user's home; unknown when that is not a local one.
fn homeSpace() Space {
    const home = env.nonEmpty("HOME") orelse blk: {
        const pw = c.getpwuid(c.geteuid()) orelse return .{};
        break :blk std.mem.span(pw.*.pw_dir orelse return .{});
    };
    var buf: [4096:0]u8 = undefined;
    const st = platform.statvfs(localPath(&buf, home) orelse return .{}) orelse return .{};
    const block = if (st.frsize != 0) st.frsize else st.bsize;
    return .{ .total = st.blocks *| block, .free = st.bavail *| block };
}

/// `path` with its links followed, or null when a part of it is on no `LOCAL_FS`. Each part is
/// checked before it is touched: a lookup inside a dead mount waits as long as any other call.
fn localPath(out: *[4096:0]u8, path: []const u8) ?[:0]const u8 {
    if (path.len == 0 or path[0] != '/' or path.len >= 4096) return null;
    var rest_buf: [4096]u8 = undefined;
    @memcpy(rest_buf[0..path.len], path);
    var rest: []const u8 = rest_buf[0..path.len];
    var len: usize = 0;
    var links: usize = 0;
    if (!onLocalFs("/")) return null;
    while (true) {
        rest = std.mem.trimStart(u8, rest, "/");
        if (rest.len == 0) break;
        const part = rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];
        rest = rest[part.len..];
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            len = std.mem.lastIndexOfScalar(u8, out[0..len], '/') orelse 0;
            continue;
        }
        const end = len + 1 + part.len;
        if (end >= out.len) return null;
        out[len] = '/';
        @memcpy(out[len + 1 .. end], part);
        out[end] = 0;
        if (!onLocalFs(out[0..end])) return null;
        var target: [4096]u8 = undefined;
        const n = c.readlink(out[0..end :0], &target, target.len);
        if (n <= 0) {
            len = end;
            continue;
        }
        links += 1;
        const to = target[0..@intCast(n)];
        if (links > 40 or to.len + rest.len > target.len) return null;
        @memcpy(target[to.len..][0..rest.len], rest);
        rest = rest_buf[0 .. to.len + rest.len];
        @memcpy(rest_buf[0..rest.len], target[0..rest.len]);
        if (to[0] == '/') len = 0;
    }
    if (len == 0) {
        out[0] = '/';
        len = 1;
    }
    out[len] = 0;
    return out[0..len :0];
}

fn onLocalFs(path: []const u8) bool {
    var walk = Holder{ .path = path };
    mounts.forEach(&walk);
    return walk.local;
}

/// Finds the mount a path is on.
const Holder = struct {
    path: []const u8,
    mountpoint_len: usize = 0,
    local: bool = false,

    pub fn visit(self: *Holder, e: mounts.Entry) bool {
        const m = e.mountpoint;
        const holds = std.mem.startsWith(u8, self.path, m) and
            (std.mem.eql(u8, m, "/") or self.path.len == m.len or self.path[m.len] == '/');
        // Of two mounts on one point, the later one is what a lookup finds.
        if (m.len == 0 or !holds or m.len < self.mountpoint_len) return true;
        self.mountpoint_len = m.len;
        self.local = strz.contains(&LOCAL_FS, e.fstype);
        return true;
    }
};

// ── address ──────────────────────────────────────────────────────

const Ip = publicaddr.Ip;

/// Where others on its network reach this computer: the address of the interface its default route
/// uses, IPv4 before IPv6; null when it has none. This only reads what the kernel keeps.
fn ownAddress() ?Ip {
    if (platform.is_macos) return routedFrom(c.AF_INET) orelse routedFrom(c.AF_INET6);
    var text: [64 * 1024]u8 = undefined;
    var name: [64]u8 = undefined;
    const on = defaultInterface(&text, &name) orelse return null;
    if (ipv4On(on)) |ip| return .{ .v4 = ip };
    const list = platform.readFileStart("/proc/net/if_inet6", &text) orelse return null;
    return .{ .v6 = ipv6On(list, on) orelse return null };
}

/// The interface of the default route, that of IPv4 first, into `name`; `text` is room to read.
fn defaultInterface(text: []u8, name: *[64]u8) ?[]const u8 {
    for ([_]struct { [*:0]const u8, Routes }{ .{ "/proc/net/route", .v4 }, .{ "/proc/net/ipv6_route", .v6 } }) |file| {
        const on = defaultRoute(platform.readFileStart(file[0], text) orelse continue, file[1]) orelse continue;
        if (on.len > name.len) continue;
        @memcpy(name[0..on.len], on);
        return name[0..on.len];
    }
    return null;
}

/// Where the kernel's two lists of routes have what is asked of a route.
const Routes = struct {
    to: usize,
    /// The mask of `to`, or its length.
    mask: usize,
    metric: usize,
    metric_base: u8,
    flags: usize,
    on: usize,

    const v4: Routes = .{ .on = 0, .to = 1, .flags = 3, .metric = 6, .metric_base = 10, .mask = 7 };
    const v6: Routes = .{ .to = 0, .mask = 1, .metric = 5, .metric_base = 16, .flags = 8, .on = 9 };
};

/// The interface of the default route in `text`, of several the one with the lowest metric.
fn defaultRoute(text: []const u8, at: Routes) ?[]const u8 {
    const UP = 0x1;
    const REJECT = 0x200;
    var best: ?struct { on: []const u8, metric: u32 } = null;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var row: [10][]const u8 = undefined;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        var n: usize = 0;
        while (n < row.len) : (n += 1) row[n] = words.next() orelse break;
        if (n <= @max(at.on, at.mask)) continue;
        if (std.mem.indexOfNone(u8, row[at.to], "0") != null or std.mem.indexOfNone(u8, row[at.mask], "0") != null) continue;
        const flags = std.fmt.parseInt(u32, row[at.flags], 16) catch continue;
        if (flags & UP == 0 or flags & REJECT != 0) continue;
        const metric = std.fmt.parseInt(u32, row[at.metric], at.metric_base) catch continue;
        if (best == null or metric < best.?.metric) best = .{ .on = row[at.on], .metric = metric };
    }
    return if (best) |b| b.on else null;
}

/// The first IPv4 address of an interface.
fn ipv4On(on: []const u8) ?[4]u8 {
    var own = publicdial.Own.read();
    defer own.deinit();
    var it: ?*c.struct_ifaddrs = @ptrCast(own.list);
    while (it) |i| : (it = i.ifa_next) {
        if (!std.mem.eql(u8, std.mem.span(i.ifa_name orelse continue), on)) continue;
        const ip = publicdial.ipOf(@ptrCast(@alignCast(i.ifa_addr orelse continue))) orelse continue;
        if (ip == .v4 and reachable(ip)) return ip.v4;
    }
    return null;
}

/// The IPv6 address of an interface that lasts longest, in /proc/net/if_inet6, whose order says
/// nothing: one it was given before one it made up for a day, one of the internet before one of
/// this network alone.
fn ipv6On(text: []const u8, on: []const u8) ?[16]u8 {
    const TEMPORARY = 0x01;
    const REFUSED = 0x08;
    const DEPRECATED = 0x20;
    const TENTATIVE = 0x40;
    const Found = struct { rank: u8, ip: [16]u8 };
    var best: ?Found = null;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var row: [6][]const u8 = undefined;
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        var n: usize = 0;
        while (n < row.len) : (n += 1) row[n] = words.next() orelse break;
        if (n < row.len or !std.mem.eql(u8, row[5], on)) continue;
        var found: Found = .{ .rank = 0, .ip = undefined };
        if (row[0].len != 32) continue;
        _ = std.fmt.hexToBytes(&found.ip, row[0]) catch continue;
        const flags = std.fmt.parseInt(u32, row[4], 16) catch continue;
        if (!reachable(.{ .v6 = found.ip }) or flags & (REFUSED | TENTATIVE) != 0) continue;
        if (flags & (TEMPORARY | DEPRECATED) != 0) found.rank += 2;
        if (found.ip[0] & 0xfe == 0xfc) found.rank += 1;
        if (best) |b| if (b.rank < found.rank or (b.rank == found.rank and std.mem.order(u8, &b.ip, &found.ip) != .gt)) continue;
        best = found;
    }
    return if (best) |b| b.ip else null;
}

/// Whether another computer can have a use for `ip`: it is no loopback and no link-local one.
fn reachable(ip: Ip) bool {
    return switch (ip) {
        .v4 => |b| b[0] != 0 and b[0] != 127 and !(b[0] == 169 and b[1] == 254),
        .v6 => |b| !std.mem.allEqual(u8, b[0..15], 0) and !(b[0] == 0xfe and b[1] & 0xc0 == 0x80),
    };
}

/// The address what goes to the internet leaves from. A datagram socket sends nothing when it is
/// connected; the kernel only looks for the way.
fn routedFrom(family: c_int) ?Ip {
    const fd = c.socket(family, c.SOCK_DGRAM, 0);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var to: extern union { any: c.struct_sockaddr, v4: c.struct_sockaddr_in, v6: c.struct_sockaddr_in6 } = undefined;
    @memset(std.mem.asBytes(&to), 0);
    to.any.sa_family = @intCast(family);
    // Addresses kept for documentation, which nobody has.
    if (family == c.AF_INET) {
        to.v4.sin_port = std.mem.nativeToBig(u16, 9);
        std.mem.asBytes(&to.v4.sin_addr)[0..4].* = .{ 192, 0, 2, 1 };
    } else {
        to.v6.sin6_port = std.mem.nativeToBig(u16, 9);
        std.mem.asBytes(&to.v6.sin6_addr)[0..16].* = publicaddr.ipLiteral("2001:db8::1").?.v6;
    }
    var len: c.socklen_t = if (family == c.AF_INET) @sizeOf(c.struct_sockaddr_in) else @sizeOf(c.struct_sockaddr_in6);
    if (c.connect(fd, &to.any, len) != 0 or c.getsockname(fd, &to.any, &len) != 0) return null;
    const ip = publicdial.ipOf(@ptrCast(&to.any)) orelse return null;
    return if (reachable(ip)) ip else null;
}

fn ipText(arena: std.mem.Allocator, ip: Ip) []const u8 {
    var buf: [64]u8 = undefined;
    const text = switch (ip) {
        .v4 => |*b| c.inet_ntop(c.AF_INET, b, &buf, buf.len),
        .v6 => |*b| c.inet_ntop(c.AF_INET6, b, &buf, buf.len),
    } orelse return "";
    return textOf(arena, std.mem.span(@as([*:0]const u8, @ptrCast(text))));
}

// ── macOS ────────────────────────────────────────────────────────

/// macOS: the value of a sysctl, into `buf`.
fn sysctl(name: [*:0]const u8, buf: []u8) ?[]u8 {
    var len = buf.len;
    if (c.sysctlbyname(name, buf.ptr, &len, null, 0) != 0 or len == 0 or len > buf.len) return null;
    return buf[0..len];
}

/// macOS: a sysctl that is a number, of 32 or 64 bits.
fn sysctlNumber(name: [*:0]const u8) ?u64 {
    var buf: [8]u8 = undefined;
    const got = sysctl(name, &buf) orelse return null;
    return switch (got.len) {
        4 => std.mem.readInt(u32, buf[0..4], .little),
        8 => std.mem.readInt(u64, &buf, .little),
        else => null,
    };
}

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;

test "the processors' line of /proc/stat is busy and idle time; a short or strange one is unknown" {
    if (platform.is_macos) return error.SkipZigTest;
    const real = "cpu  100 5 45 800 50 1 2 3 7 0\ncpu0 1 1 1 1 1 1 1 1 0 0\nintr 12345 0 9\nctxt 1\nbtime 1790000000\n";
    try t.expectEqual(Ticks{ .busy = 156, .idle = 850 }, parseCpuTicks(real).?);
    // A line it does not know in front, and a kernel with four columns.
    try t.expectEqual(Ticks{ .busy = 3, .idle = 4 }, parseCpuTicks("later 1 2 3\ncpu 1 1 1 4\n").?);
    try t.expectEqual(@as(?Ticks, null), parseCpuTicks("cpu  1 2 3\n"));
    try t.expectEqual(@as(?Ticks, null), parseCpuTicks("cpu  1 2 x 4\n"));
    try t.expectEqual(@as(?Ticks, null), parseCpuTicks("cpu0 1 2 3 4\n"));
    try t.expectEqual(@as(?Ticks, null), parseCpuTicks(""));
}

var fake_ticks: ?Ticks = null;
fn fakeTicks() ?Ticks {
    return fake_ticks;
}

test "cpu_pct is what was busy between two samples a second apart, and null before there are two" {
    var cpu = Cpu{};
    fake_ticks = .{ .busy = 1000, .idle = 9000 };
    try t.expectEqual(@as(?u8, null), cpu.sample(5_000, fakeTicks));
    // Too soon: not even read.
    fake_ticks = .{ .busy = 5000, .idle = 9000 };
    try t.expectEqual(@as(?u8, null), cpu.sample(5_999, fakeTicks));
    fake_ticks = .{ .busy = 1025, .idle = 9075 };
    try t.expectEqual(@as(?u8, 25), cpu.sample(6_000, fakeTicks));
    fake_ticks = .{ .busy = 9999, .idle = 9075 };
    try t.expectEqual(@as(?u8, 25), cpu.sample(6_500, fakeTicks));
    try t.expectEqual(@as(?u8, 100), cpu.sample(7_100, fakeTicks));
    // No time passed on the counters: the last number stands.
    try t.expectEqual(@as(?u8, 100), cpu.sample(8_200, fakeTicks));
    // Idle time that ran backwards costs nothing but itself.
    if (!platform.is_macos) {
        fake_ticks = .{ .busy = 10_099, .idle = 9000 };
        try t.expectEqual(@as(?u8, 100), cpu.sample(9_300, fakeTicks));
    }
    // Unreadable for a moment: unknown, and two samples again after that.
    fake_ticks = null;
    try t.expectEqual(@as(?u8, null), cpu.sample(10_400, fakeTicks));
    fake_ticks = .{ .busy = 0, .idle = 0 };
    try t.expectEqual(@as(?u8, null), cpu.sample(11_500, fakeTicks));
    fake_ticks = .{ .busy = 0, .idle = 70 };
    try t.expectEqual(@as(?u8, 0), cpu.sample(12_600, fakeTicks));
}

test "meminfo gives bytes, and null for a line that is missing or says something else" {
    const real =
        \\MemTotal:       63568952 kB
        \\MemFree:         1942440 kB
        \\MemAvailable:   27614564 kB
        \\Hugetlb:               0 kB
        \\SwapTotal:       8388604 kB
        \\SwapFree:              0 kB
        \\HugePages_Total:       3
        \\
    ;
    const all = parseMeminfo(real);
    try t.expectEqual(@as(?u64, 63568952 * 1024), all.total);
    try t.expectEqual(@as(?u64, 27614564 * 1024), all.available);
    try t.expectEqual(@as(?u64, 8388604 * 1024), all.swap_total);
    // None left is 0, which is known.
    try t.expectEqual(@as(?u64, 0), all.swap_free);
    try t.expectEqual(@as(?u64, 3), meminfoBytes(real, "HugePages_Total"));
    // A kernel without MemAvailable, and lines that are no amount.
    const odd = parseMeminfo("MemTotal: lots\nMemAvailableX: 5 kB\nSwapTotal:\nSwapFree: 7 pages\n");
    try t.expectEqual(Memory{}, odd);
    try t.expectEqual(Memory{}, parseMeminfo("nonsense"));
}

test "the system's name is the pretty one, without its quotes" {
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("Arch Linux", releaseName(&buf, "NAME=\"Arch Linux ARM\"\nPRETTY_NAME=\"Arch Linux\"\nID=arch\n"));
    try t.expectEqualStrings("Debian GNU/Linux 12 (bookworm)", releaseName(&buf, "PRETTY_NAME=\"Debian GNU/Linux 12 (bookworm)\"\r\nID=debian"));
    try t.expectEqualStrings("Alpine", releaseName(&buf, "ID=alpine\nNAME=Alpine\n"));
    try t.expectEqualStrings("A \"B\" $5", releaseName(&buf, "PRETTY_NAME=\"A \\\"B\\\" \\$5\"\n"));
    try t.expectEqualStrings("a\\b", releaseName(&buf, "PRETTY_NAME='a\\b'\n"));
    // Empty, missing, commented out.
    try t.expectEqualStrings("Void", releaseName(&buf, "PRETTY_NAME=\"\"\nNAME=Void\n"));
    try t.expectEqualStrings("", releaseName(&buf, "#PRETTY_NAME=x\nVERSION_ID=1\n"));
    try t.expectEqualStrings("", releaseName(&buf, ""));
}

test "the boot time is asked once for a run of the computer, and again after a restart" {
    var dir_buf: [64:0]u8 = undefined;
    const dir = try std.fmt.bufPrintSentinel(&dir_buf, "/tmp/sk-boot-{d}", .{c.getpid()}, 0);
    _ = c.mkdir(dir.ptr, 0o700);
    defer @import("../util/pathz.zig").removeTree(dir);
    var sock_buf: [96]u8 = undefined;
    const sock = try std.fmt.bufPrint(&sock_buf, "{s}/mux.sock", .{dir});
    const first = keptBootMs(sock) orelse return error.TestUnexpectedResult;
    try t.expect(first > 0 and first <= clock.wallMs());

    // What another daemon on this socket finds, although the clock says otherwise by now.
    var run_buf: [96]u8 = undefined;
    const run = runId(&run_buf) orelse return error.SkipZigTest;
    var path_buf: [128:0]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}.boot", .{sock}, 0);
    var line_buf: [160]u8 = undefined;
    try atomicwrite.writeCacheFile(path, try std.fmt.bufPrint(&line_buf, "{s} {d}\n", .{ run, first - 7 }), 0o600);
    try t.expectEqual(first - 7, keptBootMs(sock).?);
    // Kept by an earlier run, torn, or no file of ours: asked again, and kept.
    for ([_][]const u8{ "another-run-1 5\n", "junk", "" }) |text| {
        try atomicwrite.writeCacheFile(path, text, 0o600);
        const again = keptBootMs(sock).?;
        try t.expect(@abs(again - first) < 1000);
        try t.expectEqual(again, keptBootMs(sock).?);
    }
    try t.expectEqual(@as(?i64, null), bootMsOf("run 12", "run"));
    try t.expectEqual(@as(?i64, null), bootMsOf("run2 12\n", "run"));
    try t.expectEqual(@as(?i64, 12), bootMsOf("run 12\n", "run"));
}

test "the default route is the one with the lowest metric that leads somewhere" {
    const real = "Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n" ++
        "tun0\t00000000\t00000000\t0001\t0\t0\t900\t00000000\t0\t0\t0\n" ++
        "wlan0\t00000000\t010200C0\t0003\t0\t0\t600\t00000000\t0\t0\t0\n" ++
        // Down, a refusal, a network, and half of the internet, as a tunnel takes it.
        "eth1\t00000000\t010200C0\t0002\t0\t0\t1\t00000000\t0\t0\t0\n" ++
        "*\t00000000\t00000000\t0201\t0\t0\t5\t00000000\t0\t0\t0\n" ++
        "docker0\t000011AC\t00000000\t0001\t0\t0\t0\t0000FFFF\t0\t0\t0\n" ++
        "tun1\t00000000\t010200C0\t0003\t0\t0\t0\t00000080\t0\t0\t0\n";
    try t.expectEqualStrings("wlan0", defaultRoute(real, .v4).?);
    try t.expectEqual(@as(?[]const u8, null), defaultRoute("Iface\tDestination\n", .v4));
    try t.expectEqual(@as(?[]const u8, null), defaultRoute("wlan0\t00000000\t0\t0003\n", .v4));

    const none = &@as([32]u8, @splat('0'));
    const routes = "2a020578000000000000000000000000 40 " ++ none ++ " 00 " ++ none ++ " 00000100 00000001 00000000 00000001    wlan0\n" ++
        none ++ " 00 " ++ none ++ " 00 fe800000000000000000000000000001 00000400 00000003 00000000 00000003     eth0\n" ++
        none ++ " 00 " ++ none ++ " 00 fe800000000000000000000000000002 00000064 00000003 00000000 00000003     eth1\n" ++
        none ++ " 00 " ++ none ++ " 00 " ++ none ++ " 00000001 00000001 00000000 00200200       lo\n";
    try t.expectEqualStrings("eth1", defaultRoute(routes, .v6).?);
}

test "of an interface's IPv6 addresses the one that stays, and never one of the link or this computer only" {
    const LINK = "fe800000000000000cb03afffe97e53e 02 40 20 80     eth0\n";
    const NETWORK = "fd7cff7cdf790000a2551678d8a40498 02 40 00 00     eth0\n";
    const FOR_A_DAY = "20010db8000400070000000000000099 02 40 00 01     eth0\n";
    const OLD = "20010db8000400070000000000000001 02 40 00 20     eth0\n";
    const TAKEN = "20010db8000400070000000000000002 02 40 00 c8     eth0\n";
    const STAYS = "20010db8000400070000000000000014 02 40 00 80     eth0\n";
    const OTHER = "20010db8000400070000000000000003 03 40 00 80     eth1\n";
    const ALONE = "00000000000000000000000000000001 01 80 10 80       lo\n";
    const all = LINK ++ NETWORK ++ FOR_A_DAY ++ OLD ++ TAKEN ++ STAYS ++ OTHER ++ ALONE;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try t.expectEqualStrings("2001:db8:4:7::14", ipText(arena, .{ .v6 = ipv6On(all, "eth0").? }));
    try t.expectEqualStrings("fd7c:ff7c:df79:0:a255:1678:d8a4:498", ipText(arena, .{ .v6 = ipv6On(LINK ++ FOR_A_DAY ++ NETWORK, "eth0").? }));
    try t.expectEqualStrings("2001:db8:4:7::99", ipText(arena, .{ .v6 = ipv6On(LINK ++ FOR_A_DAY, "eth0").? }));
    try t.expectEqual(@as(?[16]u8, null), ipv6On(LINK ++ TAKEN ++ OTHER, "eth0"));
    try t.expectEqual(@as(?[16]u8, null), ipv6On(all, "lo"));
    try t.expectEqual(@as(?[16]u8, null), ipv6On("junk\n\n1 2 3 4 5 eth0\n", "eth0"));
    // A last line that is cut says nothing, whatever the one before it was.
    for ([_][]const u8{ "20010db8000400070000000000000015", "20010db8000400070000000000000015 02 40 00 80" }) |cut| {
        const text = try std.mem.concat(arena, u8, &.{ OLD, cut });
        try t.expectEqualStrings("2001:db8:4:7::1", ipText(arena, .{ .v6 = ipv6On(text, "eth0").? }));
    }

    try t.expect(reachable(.{ .v4 = .{ 192, 0, 2, 14 } }));
    for ([_][4]u8{ .{ 127, 0, 0, 1 }, .{ 169, 254, 7, 7 }, .{ 0, 0, 0, 0 } }) |ip| try t.expect(!reachable(.{ .v4 = ip }));
}

test "the address of this computer is one it has, asked for in either way" {
    for ([_]?Ip{ ownAddress(), routedFrom(c.AF_INET), routedFrom(c.AF_INET6) }) |found| {
        const ip = found orelse continue;
        try t.expect(reachable(ip));
        var own = publicdial.Own.read();
        defer own.deinit();
        var it: ?*c.struct_ifaddrs = @ptrCast(own.list);
        while (it) |i| : (it = i.ifa_next) {
            if ((publicdial.ipOf(@ptrCast(@alignCast(i.ifa_addr orelse continue))) orelse continue).eql(ip)) break;
        } else return error.TestUnexpectedResult;
    }
}

/// Read `table` instead of the real mount table while `check` runs.
fn withMounts(table: []const u8, check: *const fn (dir: []const u8) anyerror!void) !void {
    var dir_buf: [64:0]u8 = undefined;
    const dir = try std.fmt.bufPrintSentinel(&dir_buf, "/tmp/sk-mounts-{d}", .{c.getpid()}, 0);
    _ = c.mkdir(dir.ptr, 0o700);
    defer @import("../util/pathz.zig").removeTree(dir);
    var path_buf: [96:0]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/mounts", .{dir}, 0);
    try atomicwrite.writeCacheFile(path, table, 0o600);
    var saved: env.Saved = .{};
    defer saved.restore();
    try saved.override(mounts.TABLE_OVERRIDE_ENV, path);
    try check(dir);
}

test "a home on a network mount is never looked into, directly or through a link" {
    if (platform.is_macos) return error.SkipZigTest;
    try withMounts(
        \\/dev/sda2 / ext4 rw 0 0
        \\tmpfs /tmp tmpfs rw 0 0
        \\nas:/home /home nfs4 rw 0 0
        \\/dev/sda3 /home/local ext4 rw 0 0
        \\systemd-1 /auto autofs rw 0 0
        \\systemd-1 /srv autofs rw 0 0
        \\/dev/sda4 /srv xfs rw 0 0
        \\me@box:/ /mnt/my\040box fuse.sshfs rw 0 0
        \\
    , struct {
        fn check(dir: []const u8) !void {
            var buf: [4096:0]u8 = undefined;
            try t.expect(!onLocalFs("/home/me"));
            try t.expect(onLocalFs("/homework"));
            try t.expect(onLocalFs("/srv/me"));
            try t.expect(!onLocalFs("/auto/me"));
            try t.expect(!onLocalFs("/mnt/my box/me"));
            try t.expect(localPath(&buf, "/home/me") == null);
            // Local itself, but only reached through the mount.
            try t.expect(localPath(&buf, "/home/local/me") == null);
            try t.expect(localPath(&buf, "relative") == null);
            try t.expectEqualStrings("/", localPath(&buf, "//.").?);
            try t.expectEqualStrings(dir, localPath(&buf, dir).?);

            var link_buf: [96:0]u8 = undefined;
            const link = try std.fmt.bufPrintSentinel(&link_buf, "{s}/link", .{dir}, 0);
            try t.expectEqual(@as(c_int, 0), c.symlink("/home/me", link.ptr));
            try t.expect(localPath(&buf, link) == null);
            _ = c.unlink(link.ptr);
            // A link that stays, with more of the path behind it.
            try t.expectEqual(@as(c_int, 0), c.symlink("../../tmp/./", link.ptr));
            var through: [128]u8 = undefined;
            var name = std.mem.splitBackwardsScalar(u8, dir, '/');
            try t.expectEqualStrings(dir, localPath(&buf, try std.fmt.bufPrint(&through, "{s}/{s}", .{ link, name.first() })).?);
            _ = c.unlink(link.ptr);
            // One that goes round.
            try t.expectEqual(@as(c_int, 0), c.symlink("link", link.ptr));
            try t.expect(localPath(&buf, link) == null);
        }
    }.check);
    // A table nobody can read tells nothing of any path.
    try withMounts("", struct {
        fn check(dir: []const u8) !void {
            var buf: [4096:0]u8 = undefined;
            try t.expect(localPath(&buf, dir) == null);
        }
    }.check);
}

test "this computer's facts are plausible, and stay in place where they must" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var sampler = Sampler{};
    const m = sampler.read(arena.allocator(), "", 1_790_000_000_000);
    const now = clock.wallMs();
    try t.expect(m.hostname.len > 0);
    try t.expect(m.boot_ms.? > 0 and m.boot_ms.? <= now);
    try t.expectEqual(@as(?i64, 1_790_000_000_000), m.daemon_ms);
    try t.expect(m.cores.? > 0);
    try t.expect(m.load_x100 != null);
    try t.expectEqual(@as(?u8, null), m.cpu_pct);
    try t.expect(m.mem_total.? >= m.mem_available.? and m.mem_available.? > 0);
    try t.expect(m.swap_total.? >= m.swap_free.?);
    if (m.disk_total) |total| try t.expect(total >= m.disk_free.?);
    // A second later there is a share, and the boot time has not moved.
    sampler.cpu.at_ms -= CPU_EVERY_MS;
    _ = c.usleep(30_000);
    const later = sampler.read(arena.allocator(), "", 0);
    if (later.cpu_pct) |pct| try t.expect(pct <= 100);
    try t.expectEqual(m.boot_ms, later.boot_ms);
    try t.expectEqual(@as(?i64, null), later.daemon_ms);
}
