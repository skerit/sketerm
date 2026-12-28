//! A fatal-signal handler for every sketerm program that records WHAT the
//! process was and did when it died.
//!
//! A GUI death takes every attached session's viewer at once, a session
//! worker's death takes the shell with it, and a bare SIGSEGV in a stripped
//! ReleaseFast build leaves no trace anywhere. So every process says what it
//! is (`install`, `identify`), the GUI drops a breadcrumb around risky
//! operations (`set`/`clear`), and the handler appends all of it to
//! `$XDG_STATE_HOME/sketerm/crash.log` next to the daemon's mux.log, which
//! gets the first line too. `sketerm doctor` reads it back (`parseRecord`).
//!
//! Async-signal-safe by construction: the log's path is made at install
//! time, the record is formatted into a fixed buffer (no allocator, no
//! printf) and written with one `write`. The instruction that failed and
//! its callers follow it (`writeTrace`), as module and offset: `addr2line
//! -fe MODULE 0xOFFSET` names the function, a caller's offset being one
//! past its call. Then the signal strikes again with the default
//! disposition, so core dumps still happen. The log is opened only then: a
//! daemon runs for weeks, and one that held it open would write into a file
//! that somebody has thrown away since.
//!
//! libc only, no allocator - same constraints as mux/log.zig.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("../c.zig").c;
const build_options = @import("build_options");
const platform = @import("platform.zig");

/// Longest breadcrumb kept. Truncation is fine; the leading words carry
/// the operation ("ipc attach-session 'X' @ host").
pub const CRUMB_MAX: usize = 240;

const State = struct {
    installed: bool = false,
    path: [4096:0]u8 = undefined,
    path_len: usize = 0,
    /// The process `who` is about: a forked child is somebody else until it says so.
    pid: c.pid_t = 0,
    who: [160]u8 = undefined,
    who_len: usize = 0,
    crumb: [CRUMB_MAX]u8 = undefined,
    crumb_len: usize = 0,
    start_ms: i64 = 0,
    /// Taken once, because localtime takes a lock.
    utc_offset_s: i32 = 0,
};
var g: State = .{};

/// The daemon's own log, set by `mux/log.zig`: it gets the record's first line, and all of it when crash.log does not open.
pub var log_fd: c_int = -1;

/// A stack overflow leaves the handler no stack of its own.
var signal_stack: [64 * 1024]u8 align(16) = undefined;

/// Install the fatal-signal post-mortem handler.
/// Idempotent; never fails (a log file it cannot open degrades to
/// stderr-only). Call as early as possible in main.
pub fn install(comptime who: []const u8) void {
    if (g.installed) return;
    g.installed = true;
    identify(who, .{});

    if (defaultPath(&g.path)) |p| {
        g.path_len = p.len;
        g.path[p.len] = 0;
        mkdirParents(&g.path);
    }
    var secs: c.time_t = @intCast(@divTrunc(wallMs(), 1000));
    var tm = std.mem.zeroes(c.struct_tm);
    if (c.localtime_r(&secs, &tm) != null) g.utc_offset_s = @intCast(tm.tm_gmtoff);
    // The first call loads the unwinder, which a signal handler must not do.
    if (has_backtrace) {
        var warm: [1]?*anyopaque = undefined;
        _ = backtrace(&warm, warm.len);
    }

    var stack = std.mem.zeroes(c.stack_t);
    stack.ss_sp = &signal_stack;
    stack.ss_size = signal_stack.len;
    _ = c.sigaltstack(&stack, null);
    var sa = std.mem.zeroes(c.struct_sigaction);
    platform.setSigAction(&sa, &onFatal);
    // RESETHAND: entering the handler restores the default disposition, so
    // the second strike dumps core and a fault INSIDE the handler cannot
    // loop forever (`onFatal` completes it on Darwin). SA_RESETHAND does not
    // fit a positive c_int, so the flags are assembled unsigned.
    const flags: u32 = @as(u32, @intCast(c.SA_SIGINFO)) |
        @as(u32, @intCast(c.SA_NODEFER)) |
        @as(u32, @intCast(c.SA_ONSTACK)) |
        @as(u32, @intCast(c.SA_RESETHAND));
    sa.sa_flags = @bitCast(flags);
    for (fatal_signals) |sig| _ = c.sigaction(sig, &sa, null);
}

/// What this process is, as its record names it. A forked child that stays (a session worker) must call this, or its
/// crash is not recorded: until then it counts as one that is about to exec something else.
pub fn identify(comptime fmt: []const u8, args: anytype) void {
    var w = std.Io.Writer.fixed(&g.who);
    w.print(fmt, args) catch {};
    // A record is one line, whatever a session is called.
    for (g.who[0..w.end]) |*ch| if (ch.* < ' ' or ch.* == 0x7f) {
        ch.* = '?';
    };
    g.who_len = w.end;
    const pid = c.getpid();
    if (pid == g.pid) return;
    g.pid = pid;
    g.start_ms = nowMs();
    clear();
}

const fatal_signals = [_]c_int{ c.SIGSEGV, c.SIGBUS, c.SIGILL, c.SIGFPE, c.SIGABRT, c.SIGTRAP };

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
    // Darwin leaves SIGILL and SIGTRAP out of SA_RESETHAND: this would be entered again without end.
    if (comptime builtin.os.tag == .macos) _ = c.signal(sig, platform.sig_dfl);
    const code: c_int = if (info != null) info.*.si_code else 0;
    if (c.getpid() == g.pid) record(sig, code, info, context);
    if (comptime builtin.os.tag == .macos) {
        // A SIGSEGV that `kill` sent has the code of a fault there, so every signal is sent again. It waits until this
        // handler has returned, and Apple's crash report then shows the place where it struck.
        var only: c.sigset_t = undefined;
        _ = c.sigemptyset(&only);
        _ = c.sigaddset(&only, sig);
        _ = c.pthread_sigmask(c.SIG_BLOCK, &only, null);
    } else {
        // SA_RESETHAND already restored the default action. What the processor refused it refuses again, and then the
        // core dump shows the place itself; what was sent, and a breakpoint that is behind us, has to be sent again.
        if (code > 0 and sig != c.SIGTRAP) return;
    }
    _ = c.raise(sig);
}

/// The process that sent the signal, by `kill`, `raise` or `abort`; null for a fault. Darwin tells it of SIGABRT and
/// SIGTRAP only.
fn sender(info: [*c]c.siginfo_t, code: c_int) ?c_int {
    if (info == null or code > 0) return null;
    if (comptime builtin.os.tag == .macos) return if (info.*.si_pid != 0) info.*.si_pid else null;
    // It is where a fault has its address.
    return @truncate(@as(isize, @bitCast(faultAddr(info))));
}

fn record(sig: c_int, code: c_int, info: [*c]c.siginfo_t, context: ?*const anyopaque) void {
    var buf: [1024]u8 = undefined;
    const rec = formatRecord(&buf, .{
        .at_s = @divTrunc(wallMs(), 1000),
        .utc_offset_s = g.utc_offset_s,
        .who = g.who[0..g.who_len],
        .sig = sig,
        .code = code,
        .addr = faultAddr(info),
        .from = sender(info, code),
        .pid = g.pid,
        .uptime_ms = nowMs() - g.start_ms,
        .crumb = g.crumb[0..g.crumb_len],
    });
    const own = if (g.path_len > 0) openLog(&g.path) else -1;
    const fd = if (own >= 0) own else log_fd;
    put(fd, rec);
    if (log_fd != fd) put(log_fd, rec);
    put(2, rec);
    writeTrace(&.{ fd, 2 }, sig, context);
    if (own >= 0) _ = c.close(own);
}

/// Standard error may be a pipe that nobody empties, and a crash must not wait for it.
fn put(fd: c_int, text: []const u8) void {
    if (fd < 0) return;
    if (fd == 2) {
        var p = c.struct_pollfd{ .fd = fd, .events = c.POLLOUT, .revents = 0 };
        if (c.poll(&p, 1, 0) <= 0 or p.revents & c.POLLOUT == 0) return;
    }
    _ = c.write(fd, text.ptr, text.len);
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
    for (fds) |fd| put(fd, line);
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
    if (info == null) return 0;
    if (comptime builtin.os.tag == .macos) return @intFromPtr(info.*.si_addr);
    if (comptime builtin.os.tag != .linux) return 0;
    const fields = if (@hasField(c.siginfo_t, "__si_fields")) &info.*.__si_fields else &info.*._sifields;
    const p: *const usize = @ptrCast(@alignCast(fields));
    return p.*;
}

pub const Record = struct {
    at_s: i64 = 0,
    utc_offset_s: i32 = 0,
    who: []const u8 = "sketerm",
    sig: c_int,
    code: c_int,
    addr: usize = 0,
    from: ?c_int = null,
    pid: c_int,
    uptime_ms: i64,
    crumb: []const u8 = "",
};

const FATAL = ": FATAL ";

/// Format one crash line. Pure (no fd, no clock) so it is unit-testable
/// and provably allocation-free. Always ends in a newline.
pub fn formatRecord(buf: []u8, r: Record) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    writeRecord(&w, r) catch {
        // Truncating fallback: the signal name alone still beats silence.
        // The number's width is platform-dependent (SIGBUS is 7 on Linux
        // but 10 on Darwin), so a buffer that holds the short form on one
        // OS can overflow it on the other — degrade to a numberless
        // notice, clipped to whatever room there is, rather than to the
        // empty string this used to return.
        return std.fmt.bufPrint(buf, "sketerm: FATAL signal {d}\n", .{r.sig}) catch {
            const notice = "sketerm: FATAL signal\n";
            const n = @min(buf.len, notice.len);
            @memcpy(buf[0..n], notice[0..n]);
            return buf[0..n];
        };
    };
    return w.buffered();
}

fn writeRecord(w: *std.Io.Writer, r: Record) std.Io.Writer.Error!void {
    try writeTime(w, r.at_s, r.utc_offset_s);
    try w.print(" [{d}] {s}" ++ FATAL ++ "{s} (signal {d} code {d}) ", .{ r.pid, r.who, signalName(r.sig), r.sig, r.code });
    if (r.from) |from| {
        if (from == r.pid) try w.writeAll("from itself") else try w.print("from pid {d}", .{from});
    } else {
        try w.print("at 0x{x}", .{r.addr});
        // What Darwin says of a SIGSEGV or SIGBUS that was sent.
        if (builtin.os.tag == .macos and r.addr == 0) try w.writeAll(" or sent");
    }
    const minutes = @divTrunc(r.uptime_ms, 60_000);
    if (minutes < 60) try w.print(" after {d}ms", .{r.uptime_ms}) else try w.print(" after {d}h{d}m", .{ @divTrunc(minutes, 60), @mod(minutes, 60) });
    try w.print(", build {s}", .{build_options.commit});
    if (r.crumb.len > 0) try w.print(" while: {s}", .{r.crumb});
    try w.writeByte('\n');
}

/// Local time with its distance from UTC, `2026-12-25T21:14:03+01:00`: the daemon may have started in another season.
fn writeTime(w: *std.Io.Writer, at_s: i64, offset_s: i32) std.Io.Writer.Error!void {
    const secs: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, at_s + offset_s)) };
    const year = secs.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const day = secs.getDaySeconds();
    const off = @abs(offset_s) / 60;
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}{c}{d:0>2}:{d:0>2}", .{
        year.year,                               month.month.numeric(),    month.day_index + 1,
        day.getHoursIntoDay(),                   day.getMinutesIntoHour(), day.getSecondsIntoMinute(),
        @as(u8, if (offset_s < 0) '-' else '+'), off / 60,                 off % 60,
    });
}

/// The seconds since 1970 that `writeTime` wrote.
fn parseTime(text: []const u8) ?i64 {
    if (text.len != 25 or text[4] != '-' or text[7] != '-' or text[10] != 'T' or text[13] != ':' or text[16] != ':' or text[22] != ':') return null;
    var n: [8]i64 = undefined;
    for ([_][2]usize{ .{ 0, 4 }, .{ 5, 7 }, .{ 8, 10 }, .{ 11, 13 }, .{ 14, 16 }, .{ 17, 19 }, .{ 20, 22 }, .{ 23, 25 } }, &n) |at, *out|
        out.* = std.fmt.parseInt(u16, text[at[0]..at[1]], 10) catch return null;
    // Days since 1970, counting years from March so that the leap day is the last.
    const y = if (n[1] <= 2) n[0] - 1 else n[0];
    const m = @mod(n[1] + 9, 12);
    const days = 365 * y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) + @divFloor(153 * m + 2, 5) + n[2] - 1 - 719468;
    const local = ((days * 24 + n[3]) * 60 + n[4]) * 60 + n[5];
    const off = (n[6] * 60 + n[7]) * 60;
    return if (text[19] == '-') local + off else local - off;
}

pub const Seen = struct {
    at_s: i64,
    /// The same as text, in local time.
    when: []const u8,
    who: []const u8,
    /// The signal and what follows it.
    what: []const u8,
    pid: c_int,
    sig: c_int,
};

/// A line of crash.log that starts a record. Null for the lines of its trace, and for records without a date, as
/// older versions wrote them.
pub fn parseRecord(line: []const u8) ?Seen {
    const date = std.mem.indexOfScalar(u8, line, ' ') orelse return null;
    const at_s = parseTime(line[0..date]) orelse return null;
    const pid = std.mem.indexOfPos(u8, line, date, "] ") orelse return null;
    const fatal = std.mem.indexOfPos(u8, line, pid, FATAL) orelse return null;
    const what = line[fatal + FATAL.len ..];
    var words = std.mem.tokenizeAny(u8, what, "( )");
    _ = words.next();
    if (!std.mem.eql(u8, words.next() orelse "", "signal")) return null;
    return .{
        .at_s = at_s,
        .when = line[0..date],
        .who = line[pid + 2 .. fatal],
        .what = what,
        .pid = std.fmt.parseInt(c_int, std.mem.trimStart(u8, line[date..pid], " ["), 10) catch return null,
        .sig = std.fmt.parseInt(c_int, words.next() orelse "", 10) catch return null,
    };
}

/// The signal that ended process `pid` just now by its own record in `text`, the end of a crash log: for one that
/// saw it end and is not its parent, whom `waitpid` would tell.
pub fn recordedSignal(text: []const u8, pid: c_int, now_s: i64) ?c_int {
    var lines = std.mem.splitBackwardsScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const seen = parseRecord(line) orelse continue;
        // The core dump of a large process takes a while, and it only ends after that.
        if (now_s - seen.at_s > 10 * 60) return null;
        if (seen.pid == pid) return seen.sig;
    }
    return null;
}

/// Whether a process ended by `sig` crashed, and has a record of it (`install`).
pub fn isCrash(sig: c_int) bool {
    return std.mem.indexOfScalar(c_int, &fatal_signals, sig) != null;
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
const wallMs = @import("clock.zig").wallMs;

/// $XDG_STATE_HOME/sketerm/crash.log (fallback ~/.local/state/...) -
/// deliberately beside the daemon's mux.log so a post-mortem has both
/// halves of the story in one directory.
pub fn defaultPath(buf: []u8) ?[]const u8 {
    if (std.c.getenv("XDG_STATE_HOME")) |sh| {
        const s = std.mem.span(sh);
        if (s.len > 0)
            return std.fmt.bufPrint(buf, "{s}/sketerm/crash.log", .{s}) catch null;
    }
    const home = std.c.getenv("HOME") orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.local/state/sketerm/crash.log", .{std.mem.span(home)}) catch null;
}

fn openLog(path: [*:0]const u8) c_int {
    return c.open(path, c.O_WRONLY | c.O_CREAT | c.O_APPEND | c.O_CLOEXEC, @as(c.mode_t, 0o600));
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

test "crashlog: a record says who, when, where, which build and what was going on, and doctor reads it back" {
    var buf: [512]u8 = undefined;
    const rec = formatRecord(&buf, .{
        .at_s = 1798229643,
        .utc_offset_s = 3600,
        .who = "sketerm-mux session 'Chess [2] @ attic'",
        .sig = c.SIGSEGV,
        .code = 1,
        .addr = 0xdeadbeef,
        .pid = 4242,
        .uptime_ms = 1234,
        .crumb = "ipc attach-session 'Chess' @ attic: connecting transport",
    });
    const rec_text = "2026-12-25T21:14:03+01:00 [4242] sketerm-mux session 'Chess [2] @ attic': FATAL SIGSEGV (signal 11 code 1) at " ++
        "0xdeadbeef after 1234ms, build " ++ build_options.commit ++ " while: ipc attach-session 'Chess' @ attic: connecting transport\n";
    try t.expectEqualStrings(rec_text, rec);
    const seen = parseRecord(rec[0 .. rec.len - 1]).?;
    try t.expectEqual(@as(i64, 1798229643), seen.at_s);
    try t.expectEqualStrings("sketerm-mux session 'Chess [2] @ attic'", seen.who);
    try t.expect(std.mem.startsWith(u8, seen.what, "SIGSEGV (signal 11 code 1) at 0xdeadbeef after 1234ms"));
    try t.expectEqual(@as(c_int, 4242), seen.pid);
    // Between the lines of its trace and another's, and only while it is fresh: a pid is used again.
    const log = "2026-12-25T21:14:01+01:00 [7] sketerm: FATAL SIGABRT (signal 6 code -6) from itself\n" ++ rec_text ++ "  #0 /usr/bin/x+0x1\n";
    try t.expectEqual(@as(?c_int, 11), recordedSignal(log, 4242, 1798229643 + 5));
    try t.expectEqual(@as(?c_int, 6), recordedSignal(log, 7, 1798229643 + 5));
    try t.expectEqual(@as(?c_int, null), recordedSignal(log, 8, 1798229643 + 5));
    try t.expectEqual(@as(?c_int, null), recordedSignal(log, 4242, 1798229643 + 3600));
    try t.expect(isCrash(c.SIGSEGV) and !isCrash(c.SIGKILL));
    for ([_][]const u8{
        "",
        "  #0 /usr/lib/libc.so.6+0x27781",
        "  caller, if it has no frame: /usr/bin/sketerm+0x40",
        "sketerm: FATAL SIGSEGV (signal 11 code 1) at 0x50 pid 7 after 3396ms while: (idle: no operation in flight)",
        "2026-13-xxT21:14:03+01:00 [4242] sketerm: FATAL SIGSEGV",
        "2026-12-25T21:14:03+01:00 [4242] a line of another kind",
    }) |line| try t.expectEqual(@as(?Seen, null), parseRecord(line));
}

test "crashlog: a signal that was sent has a sender and no address, and a long life is told in hours" {
    var buf: [512]u8 = undefined;
    var r: Record = .{ .sig = c.SIGABRT, .code = -6, .from = 77, .pid = 77, .uptime_ms = 3 * 60 * 60_000 + 61_000 };
    try t.expect(std.mem.indexOf(u8, formatRecord(&buf, r), "SIGABRT (signal 6 code -6) from itself after 3h1m,") != null);
    r.from = 78;
    try t.expect(std.mem.indexOf(u8, formatRecord(&buf, r), " from pid 78 ") != null);
}

test "crashlog: a time is read back as it was, on either side of UTC and round a leap day" {
    for ([_]i64{ 0, 951_782_399, 951_782_400, 951_868_800, 1_709_164_800, 1_798_229_643, 4_107_542_399 }) |at| {
        for ([_]i32{ 0, 3600, -12_600, 45_900 }) |offset| {
            if (at + offset < 0) continue;
            var buf: [64]u8 = undefined;
            var w = std.Io.Writer.fixed(&buf);
            try writeTime(&w, at, offset);
            try t.expectEqual(@as(?i64, at), parseTime(w.buffered()));
        }
    }
}

/// A process with the real handler, and what it left in its crash.log.
const Dying = struct {
    dir: [:0]const u8,
    end: c_int,

    /// `body` runs in a child that is installed as a broker; its return ends the child.
    fn run(dir: [:0]const u8, body: *const fn () void) !Dying {
        const pid = c.fork();
        if (pid == 0) {
            _ = c.setenv("XDG_STATE_HOME", dir.ptr, 1);
            // One byte: the kernel then does not even start its core dump program.
            const RLimit = extern struct { cur: u64, max: u64 };
            const setrlimit = @extern(*const fn (c_int, *const RLimit) callconv(.c) c_int, .{ .name = "setrlimit" });
            _ = setrlimit(4, &.{ .cur = 1, .max = 1 });
            // RLIMIT_CPU: one that does not die of its signal may enter the handler for ever.
            _ = setrlimit(0, &.{ .cur = 2, .max = 2 });
            g = .{};
            log_fd = -1;
            const null_fd = c.open("/dev/null", c.O_WRONLY);
            _ = c.dup2(null_fd, 2);
            install("sketerm-mux broker");
            body();
            c._exit(0);
        }
        try t.expect(pid > 0);
        var status: c_int = 0;
        try t.expectEqual(pid, c.waitpid(pid, &status, 0));
        return .{ .dir = dir, .end = status };
    }

    fn text(self: *const Dying, buf: []u8) []const u8 {
        var path: [512]u8 = undefined;
        const fd = c.open((std.fmt.bufPrintSentinel(&path, "{s}/sketerm/crash.log", .{self.dir}, 0) catch unreachable).ptr, c.O_RDONLY);
        if (fd < 0) return "";
        defer _ = c.close(fd);
        const n = c.read(fd, buf.ptr, buf.len);
        return buf[0..@intCast(@max(0, n))];
    }

    fn died(self: *const Dying, sig: c_int) !void {
        try t.expect(c.WIFSIGNALED(self.end));
        try t.expectEqual(sig, c.WTERMSIG(self.end));
    }

    /// Ends with 3 when a child of its own died of `sig` in `body`.
    fn forked(comptime identified: bool, body: *const fn () void, sig: c_int) void {
        const pid = c.fork();
        if (pid == 0) {
            if (identified) identify("sketerm-mux session '{s}'", .{"two\nlines"});
            body();
            c._exit(0);
        }
        var status: c_int = 0;
        _ = c.waitpid(pid, &status, 0);
        if (c.WIFSIGNALED(status) and c.WTERMSIG(status) == sig) c._exit(3);
    }

    fn worker() void {
        forked(true, &broker, c.SIGSEGV);
    }

    fn onItsWayToExec() void {
        forked(false, &broker, c.SIGSEGV);
    }

    fn sentOnItsWayToExec() void {
        forked(false, &send, sent);
    }

    fn broker() void {
        Crash.outer(0x50);
    }

    var sent: c_int = 0;

    fn send() void {
        _ = c.raise(sent);
    }

    fn trap() void {
        @trap();
    }

    fn breakpoint() void {
        @breakpoint();
    }

    fn onThread(comptime body: fn () void) *const fn () void {
        return &struct {
            fn run() void {
                (std.Thread.spawn(.{}, body, .{}) catch return).join();
            }
        }.run;
    }

    fn overflow() void {
        std.mem.doNotOptimizeAway(deeper(1));
    }

    fn deeper(n: usize) usize {
        var room: [4096]u8 = undefined;
        @memset(&room, @truncate(n));
        std.mem.doNotOptimizeAway(&room);
        if (n == 0) return 0;
        return deeper(n + 1) + room[n % room.len];
    }

    /// 4 when a program it starts has none of the signals of a crash caught, ignored or blocked.
    fn execs() void {
        const argv = [_:null]?[*:0]const u8{
            "sh", "-c",
            \\while read k v; do case $k in SigBlk:|SigIgn:|SigCgt:) [ $((0x$v & 0x4f8)) = 0 ] || exit 9;; esac; done < /proc/$$/status; exit 4
        };
        _ = c.execv("/bin/sh", @ptrCast(@constCast(&argv)));
    }
};

test "crashlog: the broker, its workers and an overflowing stack leave a record, a child before its exec does not" {
    if (interruptedIsUnknown()) return error.SkipZigTest;
    var dir_buf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrintSentinel(&dir_buf, "/tmp/sketerm-crashlog-end-{d}", .{c.getpid()}, 0);
    _ = c.mkdir(dir.ptr, 0o700);
    defer @import("pathz.zig").removeTree(dir);
    var buf: [32768]u8 = undefined;

    const child = try Dying.run(dir, &Dying.onItsWayToExec);
    try t.expectEqual(@as(c_int, 3 << 8), child.end);
    try t.expectEqualStrings("", child.text(&buf));
    if (builtin.os.tag == .linux) try t.expectEqual(@as(c_int, 4 << 8), (try Dying.run(dir, &Dying.execs)).end);

    const worker = try Dying.run(dir, &Dying.worker);
    try t.expectEqual(@as(c_int, 3 << 8), worker.end);
    const first = worker.text(&buf);
    try t.expect(std.mem.indexOf(u8, first, "] sketerm-mux session 'two?lines': FATAL SIGSEGV") != null);
    const before = first.len;

    const broker = try Dying.run(dir, &Dying.broker);
    try broker.died(c.SIGSEGV);
    const both = broker.text(&buf);
    const second = parseRecord(std.mem.sliceTo(both[before..], '\n')).?;
    try t.expectEqualStrings("sketerm-mux broker", second.who);
    try t.expect(@abs(second.at_s - @divTrunc(wallMs(), 1000)) < 60);
    try t.expect(std.mem.indexOf(u8, both[before..], "\n  #1 ") != null);
    const twice = both.len;

    const deep = try Dying.run(dir, &Dying.overflow);
    try deep.died(c.SIGSEGV);
    const all = deep.text(&buf);
    try t.expect(std.mem.indexOf(u8, all[twice..], "sketerm-mux broker: FATAL SIGSEGV") != null);
    try t.expect(std.mem.indexOf(u8, all[twice..], "\n  #2 ") != null);
}

test "crashlog: a process dies of its signal, sent or not, on any thread, and leaves one record" {
    if (interruptedIsUnknown()) return error.SkipZigTest;
    var td = @import("pathz.zig").TempDir.make("crash-dies") orelse return error.SkipZigTest;
    defer td.remove();
    const dir = std.mem.span(td.pathZ());
    var log_buf: [128]u8 = undefined;
    const log = try std.fmt.bufPrintSentinel(&log_buf, "{s}/sketerm/crash.log", .{dir}, 0);
    var buf: [32768]u8 = undefined;

    const Case = struct { sig: c_int, body: *const fn () void };
    // A trap is an instruction that does not exist on the one, a breakpoint on the other.
    const trapped = if (builtin.cpu.arch == .x86_64) c.SIGILL else c.SIGTRAP;
    var cases: [2 * fatal_signals.len + 4]Case = undefined;
    for (fatal_signals, 0..) |sig, i| {
        cases[2 * i] = .{ .sig = sig, .body = &Dying.send };
        cases[2 * i + 1] = .{ .sig = sig, .body = Dying.onThread(Dying.send) };
    }
    cases[2 * fatal_signals.len ..].* = .{
        .{ .sig = trapped, .body = &Dying.trap },
        .{ .sig = trapped, .body = Dying.onThread(Dying.trap) },
        .{ .sig = c.SIGTRAP, .body = &Dying.breakpoint },
        .{ .sig = c.SIGSEGV, .body = Dying.onThread(Dying.broker) },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}, {s}\n", .{ i, signalName(case.sig) });
        Dying.sent = case.sig;
        const dead = try Dying.run(dir, case.body);
        try dead.died(case.sig);
        const text = dead.text(&buf);
        try t.expectEqual(@as(usize, 1), std.mem.count(u8, text, FATAL));
        const seen = parseRecord(std.mem.sliceTo(text, '\n')).?;
        try t.expectEqual(case.sig, seen.sig);
        const was_sent = i < 2 * fatal_signals.len;
        const says_so = std.mem.indexOf(u8, seen.what, " from itself after ") != null;
        if (builtin.os.tag == .linux or case.sig == c.SIGABRT or case.sig == c.SIGTRAP) try t.expectEqual(was_sent, says_so);
        _ = c.unlink(log.ptr);
    }
    for (fatal_signals) |sig| {
        Dying.sent = sig;
        try t.expectEqual(@as(c_int, 3 << 8), (try Dying.run(dir, &Dying.sentOnItsWayToExec)).end);
    }
    try t.expect(c.access(log.ptr, c.F_OK) != 0);
}

test "crashlog: a too-small buffer still reports the signal" {
    var buf: [24]u8 = undefined;
    const rec = formatRecord(&buf, .{ .sig = c.SIGBUS, .code = 0, .addr = 0, .pid = 1, .uptime_ms = 0 });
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
    buf[path.len] = 0;
    mkdirParents(buf[0..path.len :0]);
    const fd = openLog(buf[0..path.len :0]);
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
