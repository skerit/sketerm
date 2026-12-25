//! GUI post-mortem: a fatal-signal handler that records WHAT the process
//! was doing when it died, plus SIGPIPE neutering.
//!
//! A GUI death is worse than a daemon death here: every attached durable
//! session loses its viewer at once, and a bare SIGSEGV/SIGPIPE in a
//! stripped ReleaseFast build leaves no trace anywhere - the only evidence
//! is the daemon's "client gone" lines on the far side, which cannot say
//! what the GUI was doing. So every risky operation drops a breadcrumb
//! (`set`/`clear`) and the handler appends it to
//! `$XDG_STATE_HOME/sketerm/crash.log` next to the daemon's mux.log.
//!
//! Async-signal-safe by construction: the log fd is opened at install
//! time, the record is formatted into a fixed buffer (no allocator, no
//! printf) and written with one `write`. The instruction that failed and
//! its callers follow it (`writeTrace`), as module and offset: `addr2line
//! -fe MODULE 0xOFFSET` names the function, a caller's offset being one
//! past its call. The handler then re-raises the signal with the default
//! disposition, so core dumps still happen.
//!
//! libc only, no allocator - same constraints as mux/log.zig.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("../c.zig").c;
const platform = @import("platform.zig");

/// Longest breadcrumb kept. Truncation is fine; the leading words carry
/// the operation ("ipc attach-session 'X' @ host").
pub const CRUMB_MAX: usize = 240;

const State = struct {
    fd: c_int = -1,
    installed: bool = false,
    crumb: [CRUMB_MAX]u8 = undefined,
    crumb_len: usize = 0,
    /// Monotonic ms at install, so the record can state process uptime
    /// without touching localtime in the handler.
    start_ms: i64 = 0,
};
var g: State = .{};

/// Install the fatal-signal post-mortem handler and neuter SIGPIPE.
/// Idempotent; never fails (a log file it cannot open degrades to
/// stderr-only). Call as early as possible in main.
pub fn install() void {
    if (g.installed) return;
    g.installed = true;
    g.start_ms = nowMs();

    var buf: [4096]u8 = undefined;
    if (defaultPath(&buf)) |p| g.fd = openLog(p);
    // The first call loads the unwinder, which a signal handler must not do.
    if (has_backtrace) {
        var warm: [1]?*anyopaque = undefined;
        _ = backtrace(&warm, warm.len);
    }

    var sa = std.mem.zeroes(c.struct_sigaction);
    platform.setSigAction(&sa, &onFatal);
    // RESETHAND: entering the handler restores the default disposition, so
    // the re-raise below dumps core and a fault INSIDE the handler cannot
    // loop forever. SA_RESETHAND does not fit a positive c_int, so the
    // flags are assembled unsigned.
    const flags: u32 = @as(u32, @intCast(c.SA_SIGINFO)) |
        @as(u32, @intCast(c.SA_NODEFER)) |
        @as(u32, @intCast(c.SA_RESETHAND));
    sa.sa_flags = @bitCast(flags);
    for (fatal_signals) |sig| _ = c.sigaction(sig, &sa, null);

    // SIGPIPE: a no-op handler rather than SIG_IGN (the SIG_IGN macro
    // translates to a bogus fn pointer - see mux_main.zig). Without this,
    // any write to a socket/pipe whose peer just exited kills the whole
    // GUI silently, taking every attached session's viewer with it. The
    // daemon, mcp server and fs jobs have always done this; the GUI never
    // did.
    _ = c.signal(c.SIGPIPE, sig_ign);
}

const fatal_signals = [_]c_int{ c.SIGSEGV, c.SIGBUS, c.SIGILL, c.SIGFPE, c.SIGABRT, c.SIGTRAP };

fn sigNoop(_: c_int) callconv(.c) void {}
const sig_ign = &sigNoop;

/// Record the operation in flight. Overwrites the previous breadcrumb.
/// Oversized text is TRUNCATED rather than dropped - the leading words are
/// the ones that identify the operation.
pub fn set(comptime fmt: []const u8, args: anytype) void {
    var w = std.Io.Writer.fixed(&g.crumb);
    w.print(fmt, args) catch {};
    g.crumb_len = w.end;
}

/// Operation finished cleanly - a later crash must not blame it.
pub fn clear() void {
    g.crumb_len = 0;
}

pub fn breadcrumb() []const u8 {
    return g.crumb[0..g.crumb_len];
}

fn onFatal(sig: c_int, info: [*c]c.siginfo_t, context: ?*anyopaque) callconv(.c) void {
    var buf: [512]u8 = undefined;
    const addr: usize = faultAddr(info);
    const code: c_int = if (info != null) info.*.si_code else 0;
    const rec = formatRecord(&buf, .{
        .sig = sig,
        .code = code,
        .addr = addr,
        .pid = c.getpid(),
        .uptime_ms = nowMs() - g.start_ms,
        .crumb = g.crumb[0..g.crumb_len],
    });
    if (g.fd >= 0) _ = c.write(g.fd, rec.ptr, rec.len);
    _ = c.write(2, rec.ptr, rec.len);
    writeTrace(&.{ g.fd, 2 }, sig, context);
    // SA_RESETHAND already restored the default action.
    _ = c.raise(sig);
}

/// glibc and Darwin have this in libc; musl (the portable builds) has not.
const has_backtrace = builtin.os.tag == .macos or (builtin.os.tag == .linux and builtin.abi.isGnu());
extern "c" fn backtrace(buffer: [*]?*anyopaque, size: c_int) c_int;

const MAX_FRAMES = 64;

/// Where the signal struck, then who called it. libc's unwinder needs unwind tables, which Zig's own backend (every
/// dev build) does not write in full, and a walk along the frame pointers needs those: the longer of the two is taken.
fn writeTrace(fds: []const c_int, sig: c_int, context: ?*const anyopaque) void {
    const at = interrupted(context) orelse return;
    var place: Place = .{};
    // On disk before anything that could fail a second time.
    writeFrame(fds, "#0", at.pc, &place);

    const peek = Peek.init() orelse return;
    defer peek.deinit();
    var walked: [MAX_FRAMES]usize = undefined;
    const w = walk(&peek, at.fp, &walked);
    // Code without a frame yet (or a call to nowhere) has its caller only here.
    const caller = at.link orelse if (peek.words(at.sp)) |words| words[0] else 0;
    if (caller != 0 and (w == 0 or caller != walked[0]) and place.find(caller) and place.exec)
        writeFrame(fds, "caller, if it has no frame:", caller, &place);

    var raw: [MAX_FRAMES]?*anyopaque = undefined;
    var unwound: [MAX_FRAMES]usize = undefined;
    var u: usize = 0;
    if (has_backtrace) {
        spare = .{ .fds = fds, .frames = walked[0..w], .sig = sig };
        onNextFault(&onSecondFault);
        const n: usize = @intCast(@max(0, backtrace(&raw, raw.len)));
        onNextFault(null);
        // The first few are this handler's own.
        for (raw[0..n], 0..) |r, i| if (@intFromPtr(r) == at.pc) {
            for (raw[i + 1 .. n]) |up| {
                unwound[u] = @intFromPtr(up);
                u += 1;
            }
            break;
        };
    }
    writeCallers(fds, if (u >= w) unwound[0..u] else walked[0..w]);
}

fn writeCallers(fds: []const c_int, callers: []const usize) void {
    var place: Place = .{};
    for (callers, 1..) |pc, i| {
        var buf: [8]u8 = undefined;
        writeFrame(fds, std.fmt.bufPrint(&buf, "#{d}", .{i}) catch "#", pc, &place);
    }
}

/// What the walk found, written when libc's unwinder faults: at an address without an unwind table it reads the code
/// there, and after a call to nowhere there is none.
var spare: struct { fds: []const c_int = &.{}, frames: []const usize = &.{}, sig: c_int = 0 } = .{};

fn onSecondFault(_: c_int) callconv(.c) void {
    onNextFault(null);
    writeCallers(spare.fds, spare.frames);
    _ = c.raise(spare.sig);
}

/// Null is the default action.
fn onNextFault(handler: ?*const fn (c_int) callconv(.c) void) void {
    for ([_]c_int{ c.SIGSEGV, c.SIGBUS }) |sig| _ = c.signal(sig, handler);
}

const Registers = struct { pc: usize, sp: usize, fp: usize, link: ?usize };

/// The registers of the code a signal interrupted, from its handler's third argument.
fn interrupted(context: ?*const anyopaque) ?Registers {
    if (comptime builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) return null;
    const r = std.debug.cpu_context.fromPosixSignalContext(context orelse return null) orelse return null;
    if (comptime builtin.cpu.arch == .aarch64)
        return .{ .pc = r.pc, .sp = r.sp, .fp = r.x[29], .link = unsigned(r.x[30]) };
    return .{ .pc = r.gprs.get(.rip), .sp = r.gprs.get(.rsp), .fp = r.gprs.get(.rbp), .link = null };
}

/// A return address without the signature that aarch64 may keep in its upper bits.
fn unsigned(pc: usize) usize {
    return if (comptime builtin.cpu.arch == .aarch64) pc & ((1 << 48) - 1) else pc;
}

/// Both machines keep the caller's frame pointer and the return address side by side, where the frame pointer points.
fn walk(peek: *const Peek, start: usize, out: *[MAX_FRAMES]usize) usize {
    var fp = start;
    var n: usize = 0;
    while (n < out.len and fp != 0 and fp % @sizeOf(usize) == 0) {
        const frame = peek.words(fp) orelse break;
        if (frame[1] == 0) break;
        out[n] = unsigned(frame[1]);
        n += 1;
        // The stack grows down, so a caller's frame is above.
        if (frame[0] <= fp) break;
        fp = frame[0];
    }
    return n;
}

/// Reads memory that may not be there: `write` answers EFAULT where a load would fault again.
const Peek = struct {
    fds: [2]c_int,

    fn init() ?Peek {
        var self: Peek = undefined;
        return if (c.pipe(&self.fds) == 0) self else null;
    }

    fn deinit(self: *const Peek) void {
        for (self.fds) |fd| _ = c.close(fd);
    }

    fn words(self: *const Peek, addr: usize) ?[2]usize {
        var out: [2]usize = undefined;
        const n = c.write(self.fds[1], @ptrFromInt(addr), @sizeOf(@TypeOf(out)));
        if (n <= 0) return null;
        return if (c.read(self.fds[0], &out, @intCast(n)) == @sizeOf(@TypeOf(out))) out else null;
    }
};

fn writeFrame(fds: []const c_int, label: []const u8, pc: usize, place: *Place) void {
    var buf: [Place.NAME + 80]u8 = undefined;
    const line = (if (place.find(pc))
        std.fmt.bufPrint(&buf, "  {s} {s}+0x{x}\n", .{ label, place.name[0..place.len], pc - place.base })
    else
        std.fmt.bufPrint(&buf, "  {s} 0x{x}\n", .{ label, pc })) catch return;
    for (fds) |fd| if (fd >= 0) {
        _ = c.write(fd, line.ptr, line.len);
    };
}

/// The module that an address belongs to. Read from /proc/self/maps, which takes no lock; Darwin has only `dladdr`.
const Place = struct {
    const NAME = 256;

    /// The mapping last found, so that neighbours need no second look.
    lo: usize = 0,
    hi: usize = 0,
    /// What the module's own addresses count from; 0 for a program that is not position-independent.
    base: usize = 0,
    exec: bool = false,
    name: [NAME]u8 = undefined,
    len: usize = 0,

    fn find(self: *Place, addr: usize) bool {
        if (addr >= self.lo and addr < self.hi) return self.len > 0;
        self.* = .{};
        return switch (builtin.os.tag) {
            .linux => self.findMapping(addr),
            .macos => self.findImage(addr),
            else => false,
        };
    }

    fn findMapping(self: *Place, addr: usize) bool {
        const fd = c.open("/proc/self/maps", c.O_RDONLY | c.O_CLOEXEC);
        if (fd < 0) return false;
        defer _ = c.close(fd);
        var buf: [4096]u8 = undefined;
        var have: usize = 0;
        while (true) {
            const n = c.read(fd, buf[have..].ptr, buf.len - have);
            if (n <= 0) return false;
            have += @intCast(n);
            var rest: []const u8 = buf[0..have];
            while (std.mem.indexOfScalar(u8, rest, '\n')) |end| : (rest = rest[end + 1 ..]) {
                if (self.takeMapping(rest[0..end], addr)) return self.len > 0;
            }
            // A longer line than the buffer has no end in it.
            if (rest.len == buf.len) return false;
            std.mem.copyForwards(u8, &buf, rest);
            have = rest.len;
        }
    }

    /// One line, `lo-hi perms offset dev inode   path`; true once it is the one `addr` lies in. The mappings of a
    /// module follow each other, its file header first.
    fn takeMapping(self: *Place, line: []const u8, addr: usize) bool {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const range = it.next() orelse return false;
        const dash = std.mem.indexOfScalar(u8, range, '-') orelse return false;
        const lo = std.fmt.parseInt(usize, range[0..dash], 16) catch return false;
        const hi = std.fmt.parseInt(usize, range[dash + 1 ..], 16) catch return false;
        const perms = it.next() orelse return false;
        for (0..3) |_| _ = it.next();
        const path = std.mem.trimStart(u8, it.rest(), " ");
        const name = path[0..@min(path.len, NAME)];
        if (!std.mem.eql(u8, name, self.name[0..self.len])) {
            @memcpy(self.name[0..name.len], name);
            self.len = name.len;
            self.base = lo;
        }
        if (addr < lo or addr >= hi) return false;
        self.lo = lo;
        self.hi = hi;
        self.exec = perms.len > 2 and perms[2] == 'x';
        if (self.len > 0 and self.name[0] == '/' and isFixed(self.base)) self.base = 0;
        return true;
    }

    fn findImage(self: *Place, addr: usize) bool {
        const Info = extern struct { file: ?[*:0]const u8, base: ?*anyopaque, symbol: ?[*:0]const u8, at: ?*anyopaque };
        const dladdr = @extern(*const fn (?*const anyopaque, *Info) callconv(.c) c_int, .{ .name = "dladdr" });
        var info: Info = undefined;
        if (dladdr(@ptrFromInt(addr), &info) == 0) return false;
        const file = std.mem.span(info.file orelse return false);
        self.len = @min(file.len, NAME);
        @memcpy(self.name[0..self.len], file[0..self.len]);
        self.base = @intFromPtr(info.base);
        self.lo = addr;
        self.hi = addr + 1;
        self.exec = true;
        return self.len > 0;
    }
};

/// Whether the ELF file mapped at `base` runs where it was linked to (ET_EXEC).
fn isFixed(base: usize) bool {
    const peek = Peek.init() orelse return false;
    defer peek.deinit();
    const head = peek.words(base + 16) orelse return false;
    const kind: u16 = @truncate(head[0]);
    return kind == 2;
}

/// si_addr for the fault signals. `_sifields` (musl: `__si_fields`) is an
/// unnamed union in the translated header, and si_addr is its first member on
/// Linux - read it positionally rather than not reporting the address at all.
fn faultAddr(info: [*c]c.siginfo_t) usize {
    if (comptime builtin.os.tag != .linux) return 0;
    if (info == null) return 0;
    const fields = if (@hasField(c.siginfo_t, "__si_fields")) &info.*.__si_fields else &info.*._sifields;
    const p: *const usize = @ptrCast(@alignCast(fields));
    return p.*;
}

pub const Record = struct {
    sig: c_int,
    code: c_int,
    addr: usize,
    pid: c_int,
    uptime_ms: i64,
    crumb: []const u8,
};

/// Format one crash line. Pure (no fd, no clock) so it is unit-testable
/// and provably allocation-free. Always ends in a newline.
pub fn formatRecord(buf: []u8, r: Record) []const u8 {
    const line = std.fmt.bufPrint(
        buf,
        "sketerm: FATAL {s} (signal {d} code {d}) at 0x{x} pid {d} after {d}ms while: {s}\n",
        .{
            signalName(r.sig),
            r.sig,
            r.code,
            r.addr,
            r.pid,
            r.uptime_ms,
            if (r.crumb.len > 0) r.crumb else "(idle: no operation in flight)",
        },
    ) catch {
        // Truncating fallback: the signal name alone still beats silence.
        // The number's width is platform-dependent (SIGBUS is 7 on Linux
        // but 10 on Darwin), so a buffer that holds the short form on one
        // OS can overflow it on the other — degrade to a numberless
        // notice, clipped to whatever room there is, rather than to the
        // empty string this used to return.
        const short = std.fmt.bufPrint(buf, "sketerm: FATAL signal {d}\n", .{r.sig}) catch {
            const notice = "sketerm: FATAL signal\n";
            const n = @min(buf.len, notice.len);
            @memcpy(buf[0..n], notice[0..n]);
            return buf[0..n];
        };
        return short;
    };
    return line;
}

pub fn signalName(sig: c_int) []const u8 {
    return switch (sig) {
        c.SIGSEGV => "SIGSEGV",
        c.SIGBUS => "SIGBUS",
        c.SIGILL => "SIGILL",
        c.SIGFPE => "SIGFPE",
        c.SIGABRT => "SIGABRT",
        c.SIGTRAP => "SIGTRAP",
        c.SIGPIPE => "SIGPIPE",
        else => "signal",
    };
}

const nowMs = @import("clock.zig").nowMs;

/// $XDG_STATE_HOME/sketerm/crash.log (fallback ~/.local/state/...) -
/// deliberately beside the daemon's mux.log so a post-mortem has both
/// halves of the story in one directory.
fn defaultPath(buf: []u8) ?[]const u8 {
    if (std.c.getenv("XDG_STATE_HOME")) |sh| {
        const s = std.mem.span(sh);
        if (s.len > 0)
            return std.fmt.bufPrint(buf, "{s}/sketerm/crash.log", .{s}) catch null;
    }
    const home = std.c.getenv("HOME") orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.local/state/sketerm/crash.log", .{std.mem.span(home)}) catch null;
}

fn openLog(path: []const u8) c_int {
    var z_buf: [4096]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&z_buf, "{s}", .{path}, 0) catch return -1;
    mkdirParents(z);
    return c.open(z, c.O_WRONLY | c.O_CREAT | c.O_APPEND | c.O_CLOEXEC, @as(c.mode_t, 0o600));
}

fn mkdirParents(z: [*:0]u8) void {
    const s = std.mem.span(z);
    var i: usize = 1;
    while (i < s.len) : (i += 1) {
        if (s[i] != '/') continue;
        s[i] = 0;
        _ = c.mkdir(z, 0o700);
        s[i] = '/';
    }
}

// --- tests ------------------------------------------------------

const t = std.testing;

const Crash = struct {
    var fd: c_int = -1;

    fn onSignal(sig: c_int, _: [*c]c.siginfo_t, context: ?*anyopaque) callconv(.c) void {
        writeTrace(&.{ -1, fd }, sig, context);
        c._exit(7);
    }

    /// What a process that calls `run` with `addr` writes about its end.
    fn trace(run: *const fn (usize) void, addr: usize, buf: []u8) ![]const u8 {
        var fds: [2]c_int = undefined;
        try t.expectEqual(@as(c_int, 0), c.pipe(&fds));
        defer _ = c.close(fds[0]);
        const pid = c.fork();
        if (pid == 0) {
            fd = fds[1];
            var sa = std.mem.zeroes(c.struct_sigaction);
            platform.setSigAction(&sa, &onSignal);
            sa.sa_flags = c.SA_SIGINFO | c.SA_NODEFER;
            for ([_]c_int{ c.SIGSEGV, c.SIGBUS }) |sig| _ = c.sigaction(sig, &sa, null);
            run(addr);
            c._exit(0);
        }
        _ = c.close(fds[1]);
        try t.expect(pid > 0);
        var have: usize = 0;
        while (true) {
            const n = c.read(fds[0], buf[have..].ptr, buf.len - have);
            if (n <= 0) break;
            have += @intCast(n);
        }
        var status: c_int = 0;
        try t.expectEqual(pid, c.waitpid(pid, &status, 0));
        return buf[0..have];
    }

    noinline fn inner(addr: usize) void {
        @as(*volatile u32, @ptrFromInt(addr)).* = 1;
    }

    noinline fn outer(addr: usize) void {
        inner(addr);
        // Keeps the call from becoming a jump.
        std.mem.doNotOptimizeAway(addr);
    }

    noinline fn nowhere(addr: usize) void {
        var to: *const fn () callconv(.c) void = @ptrFromInt(addr);
        std.mem.doNotOptimizeAway(&to);
        to();
        std.mem.doNotOptimizeAway(addr);
    }

    noinline fn above(addr: usize) void {
        nowhere(addr);
        std.mem.doNotOptimizeAway(addr);
    }

    /// The offset on the trace line that starts with `label`, which must name the same module as `place`.
    fn offset(text: []const u8, label: []const u8, place: *const Place) !usize {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, label)) continue;
            const plus = std.mem.lastIndexOf(u8, line, "+0x") orelse return error.TestUnexpectedResult;
            try t.expectEqualStrings(place.name[0..place.len], line[label.len..plus]);
            return std.fmt.parseInt(usize, line[plus + 3 ..], 16);
        }
        std.debug.print("no line \"{s}\" in:\n{s}", .{ label, text });
        return error.TestUnexpectedResult;
    }
};

test "crashlog: the trace leads to the instruction that failed and to its caller" {
    if (interruptedIsUnknown()) return error.SkipZigTest;
    var buf: [32768]u8 = undefined;
    const text = try Crash.trace(&Crash.outer, 0x50, &buf);

    var place: Place = .{};
    const inner = @intFromPtr(&Crash.inner);
    try t.expect(place.find(inner) and place.exec);
    const at = try Crash.offset(text, "  #0 ", &place) + place.base;
    try t.expect(at >= inner and at < inner + 256);
    const outer = @intFromPtr(&Crash.outer);
    const from = try Crash.offset(text, "  #1 ", &place) + place.base;
    try t.expect(from > outer and from < outer + 256);
}

test "crashlog: a call to nowhere leads to who made it, and to its callers" {
    if (interruptedIsUnknown()) return error.SkipZigTest;
    var buf: [32768]u8 = undefined;
    const text = try Crash.trace(&Crash.above, 0x40, &buf);
    try t.expect(std.mem.startsWith(u8, text, "  #0 0x40\n"));
    var place: Place = .{};
    const nowhere = @intFromPtr(&Crash.nowhere);
    try t.expect(place.find(nowhere));
    const from = try Crash.offset(text, "  caller, if it has no frame: ", &place) + place.base;
    try t.expect(from > nowhere and from < nowhere + 256);
    const above = @intFromPtr(&Crash.above);
    const up = try Crash.offset(text, "  #1 ", &place) + place.base;
    try t.expect(up > above and up < above + 256);
}

fn interruptedIsUnknown() bool {
    return builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64;
}

test "crashlog: a mapping line gives the module, what its addresses count from, and nothing for a gap" {
    var place: Place = .{};
    const lines = [_][]const u8{
        "7f0000000000-7f0000001000 r--p 00000000 00:1a 77    /nowhere/lib one.so",
        "7f0000001000-7f0000003000 r-xp 00001000 00:1a 77    /nowhere/lib one.so",
        "7f0000004000-7f0000005000 rw-p 00000000 00:00 0 ",
        "7f0000005000-7f0000006000 r-xp 00000000 00:1a 78    /nowhere/two.so",
    };
    try t.expect(!place.takeMapping(lines[0], 0x7f0000002010));
    try t.expect(place.takeMapping(lines[1], 0x7f0000002010));
    try t.expectEqualStrings("/nowhere/lib one.so", place.name[0..place.len]);
    try t.expectEqual(@as(usize, 0x7f0000000000), place.base);
    try t.expect(place.exec);
    try t.expect(place.takeMapping(lines[2], 0x7f0000004008) and place.len == 0);
    try t.expect(place.takeMapping(lines[3], 0x7f0000005008) and place.base == 0x7f0000005000);
    try t.expect(!place.takeMapping("garbage", 1));
}

test "crashlog: record names the signal and the breadcrumb" {
    var buf: [512]u8 = undefined;
    const rec = formatRecord(&buf, .{
        .sig = c.SIGSEGV,
        .code = 1,
        .addr = 0xdeadbeef,
        .pid = 4242,
        .uptime_ms = 1234,
        .crumb = "ipc attach-session 'ST:AFU' @ archdev: connecting transport",
    });
    try t.expect(std.mem.indexOf(u8, rec, "SIGSEGV") != null);
    try t.expect(std.mem.indexOf(u8, rec, "0xdeadbeef") != null);
    try t.expect(std.mem.indexOf(u8, rec, "pid 4242") != null);
    try t.expect(std.mem.indexOf(u8, rec, "attach-session 'ST:AFU' @ archdev") != null);
    try t.expectEqual(@as(u8, '\n'), rec[rec.len - 1]);
}

test "crashlog: an empty breadcrumb says so instead of trailing nothing" {
    var buf: [512]u8 = undefined;
    const rec = formatRecord(&buf, .{ .sig = c.SIGABRT, .code = 0, .addr = 0, .pid = 1, .uptime_ms = 0, .crumb = "" });
    try t.expect(std.mem.indexOf(u8, rec, "no operation in flight") != null);
}

test "crashlog: a too-small buffer still reports the signal" {
    var buf: [24]u8 = undefined;
    const rec = formatRecord(&buf, .{ .sig = c.SIGBUS, .code = 0, .addr = 0, .pid = 1, .uptime_ms = 0, .crumb = "x" });
    try t.expect(std.mem.indexOf(u8, rec, "FATAL signal") != null);
}

test "crashlog: the log path resolves under XDG_STATE_HOME and opens" {
    var dir_buf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrintSentinel(&dir_buf, "/tmp/sketerm-crashlog-test-{d}", .{c.getpid()}, 0);
    _ = c.mkdir(dir.ptr, 0o700);
    defer @import("pathz.zig").removeTree(dir);
    // Restore the ambient value: later tests in this binary read it too.
    var saved: @import("env.zig").Saved = .{};
    try saved.override("XDG_STATE_HOME", dir.ptr);
    defer saved.restore();
    var buf: [4096]u8 = undefined;
    const path = defaultPath(&buf) orelse return error.NoPath;
    try t.expect(std.mem.endsWith(u8, path, "/sketerm/crash.log"));
    const fd = openLog(path);
    try t.expect(fd >= 0);
    _ = c.close(fd);
}

test "crashlog: set truncates an oversized breadcrumb instead of overflowing" {
    defer clear();
    const long = &@as([(CRUMB_MAX * 2):0]u8, @splat('z'));
    set("{s}", .{long});
    try t.expectEqual(CRUMB_MAX, breadcrumb().len);
    set("ipc {s}", .{"list"});
    try t.expectEqualStrings("ipc list", breadcrumb());
    clear();
    try t.expectEqual(@as(usize, 0), breadcrumb().len);
}
