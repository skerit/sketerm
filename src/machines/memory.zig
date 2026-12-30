//! What sketerm remembers of the computers it works on: which sessions ran
//! on each when it was last seen, in which folder, with which program and
//! under which name. A restart empties a computer's own list; this is what
//! still knows.
//!
//! One JSON file in the state directory. A computer's record is replaced as
//! a whole (`learn`), and `save` takes the records it did not touch from the
//! file as it is then, so two running programs keep each other's news.
//!
//! GTK-free, so it lives in both test roots.

const std = @import("std");
const atomicwrite = @import("../util/atomicwrite.zig");
const hosts = @import("hosts.zig");
const readfile = @import("../util/readfile.zig");
const sessname = @import("../mux/sessname.zig");
const strz = @import("../util/strz.zig");
const xdg = @import("../util/xdg.zig");
const mux_cli = @import("../ipc/mux_cli.zig");

const MAX_FILE_BYTES = 4 * 1024 * 1024;
/// A session lost in a restart is offered this long.
pub const LOST_KEEP_MS: i64 = 60 * 24 * 3600 * 1000;
/// One that ended with its window is offered this long: that happens every
/// day, a restart does not.
pub const QUIT_KEEP_MS: i64 = 7 * 24 * 3600 * 1000;
/// And at most this many of them per computer, the newest.
pub const LOST_MAX = 64;
/// Small news (what a program writes in its title bar, that a computer was
/// seen again) is written down at most this often: it comes all day.
const SMALL_SAVE_MS: i64 = 10 * 60 * 1000;
/// Two start times closer together than this are the same start: a clock
/// that is set right in between moves the reported one.
const SAME_START_MS: i64 = 90 * 1000;
/// A shell this young may still be running its profile, or not be a shell yet: until it
/// is one, the daemon's own program is what runs there.
const PROFILE_MS: i64 = 10 * 1000;

pub const Session = struct {
    name: []const u8 = "",
    origin_id: []const u8 = "",
    /// The name a person gave it or its tab.
    title: []const u8 = "",
    /// What its program last wrote in the title bar.
    doing: []const u8 = "",
    cwd: []const u8 = "",
    program: []const u8 = "",
    /// The command line its person typed and that still ran.
    command: []const u8 = "",
    /// "claude", "opencode", ... while one ran in it.
    assistant: []const u8 = "",
    /// What that assistant's conversation is resumed by.
    conversation: []const u8 = "",
    /// What its person said that assistant works on, and what it is called
    /// among the others.
    subject: []const u8 = "",
    alias: []const u8 = "",
    argv: []const []const u8 = &.{},
    started_ms: i64 = 0,
    /// When it was ended without anybody closing it; 0 = it still ran when
    /// last seen.
    lost_ms: i64 = 0,
    /// It ended with the window that showed it, and not by a restart.
    quit: bool = false,
    /// A crash of its computer's daemon ended it, and no restart.
    crashed: bool = false,
    /// The session is there again since, as an empty shell: what `lost_ms`
    /// ended is only what ran in it.
    back: bool = false,

    /// How it ended, seen from a daemon that a restart ended at `ended_ms`
    /// (0 = that ran on): a window that closed for a restart is no news of
    /// its own.
    fn endingAt(self: *const Session, ended_ms: i64) Ending {
        if (ended_ms != 0 and (self.lost_ms == 0 or self.quit)) return .{ .ms = ended_ms, .news = true };
        return .{ .ms = self.lost_ms, .quit = self.quit, .crashed = self.crashed };
    }

    fn expired(self: *const Session, now_ms: i64) bool {
        return self.lost_ms != 0 and now_ms - self.lost_ms > @as(i64, if (self.quit) QUIT_KEEP_MS else LOST_KEEP_MS);
    }

    /// Whether something ran in it that can be started again.
    fn hadWork(self: *const Session) bool {
        return self.command.len > 0 or self.program.len > 0 or self.assistant.len > 0;
    }
};

const Ending = struct { ms: i64, quit: bool = false, crashed: bool = false, news: bool = false };

/// The text fields of a session, for whoever copies or compares one.
const SESSION_TEXT = .{ "name", "origin_id", "title", "doing", "cwd", "program", "command", "assistant", "conversation", "subject", "alias" };

pub const Machine = struct {
    /// As it was last dialled ("box", "ssh:me@box"); "" = this computer.
    host: []const u8 = "",
    hostname: []const u8 = "",
    os: []const u8 = "",
    /// When its daemon last answered; 0 = never.
    seen_ms: i64 = 0,
    boot_ms: i64 = 0,
    daemon_ms: i64 = 0,
    daemon_pid: i32 = 0,
    /// When this record last changed: of two programs' the newer one stays.
    changed_ms: i64 = 0,
    sessions: []const Session = &.{},
};

const File = struct {
    version: u32 = 1,
    machines: []const Machine = &.{},
};

/// A session a program sees for itself, because it shows it (`learnOpen`).
pub const Open = struct {
    name: []const u8,
    origin_id: []const u8 = "",
    title: []const u8 = "",
    doing: []const u8 = "",
    cwd: []const u8 = "",
};

pub const News = struct {
    /// The record says something new.
    changed: bool = false,
    /// Sessions that a restart ended since the last look, and what restarted.
    lost: usize = 0,
    restart: Restart = .none,
};

/// One computer's record, in an arena of its own: `learn` builds the next
/// one beside it and drops this one whole.
const Record = struct {
    arena: std.heap.ArenaAllocator,
    machine: Machine,
    /// The file should have it.
    dirty: bool = false,
    forgotten: bool = false,
    /// `machine.changed_ms` as the file has it.
    saved_ms: i64 = 0,

    /// Note news of `kind` at `now_ms`.
    fn note(self: *Record, kind: Change, now_ms: i64) void {
        self.machine.changed_ms = now_ms;
        if (kind == .real or now_ms - self.saved_ms > SMALL_SAVE_MS) self.dirty = true;
    }
};

pub const Memory = struct {
    gpa: std.mem.Allocator,
    records: std.ArrayList(*Record) = .empty,

    pub fn init(gpa: std.mem.Allocator) Memory {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Memory) void {
        for (self.records.items) |r| self.destroy(r);
        self.records.deinit(self.gpa);
    }

    fn destroy(self: *Memory, r: *Record) void {
        r.arena.deinit();
        self.gpa.destroy(r);
    }

    fn find(self: *const Memory, host: []const u8) ?*Record {
        for (self.records.items) |r| if (hosts.same(r.machine.host, host)) return r;
        return null;
    }

    /// The record of `host` ("" = this computer), valid until the next
    /// `learn`, `learnOpen`, `forget` or `load`.
    pub fn machine(self: *const Memory, host: []const u8) ?*const Machine {
        const r = self.find(host) orelse return null;
        return if (r.forgotten) null else &r.machine;
    }

    /// Every remembered computer, in the order they were first met.
    pub fn machines(self: *const Memory, arena: std.mem.Allocator) error{OutOfMemory}![]const *const Machine {
        var out: std.ArrayList(*const Machine) = .empty;
        for (self.records.items) |r| if (!r.forgotten) try out.append(arena, &r.machine);
        return out.items;
    }

    /// A daemon's answer: what runs there now, and what a restart ended.
    pub fn learn(self: *Memory, host: []const u8, w: *const mux_cli.Welcome, now_ms: i64) error{OutOfMemory}!News {
        const old = self.machine(host);
        const next = try self.gpa.create(Record);
        errdefer self.gpa.destroy(next);
        next.* = .{ .arena = .init(self.gpa), .machine = undefined };
        errdefer next.arena.deinit();
        const restart: Restart = if (old) |o| restartSince(o, w) else .none;
        const lost = try merge(next.arena.allocator(), &next.machine, host, old, w, restart, now_ms);
        const kind = if (old) |o| (if (o.seen_ms == 0) .real else change(o, &next.machine)) else .real;
        if (kind == .none) {
            const r = self.find(host).?;
            r.machine.seen_ms = now_ms;
            r.note(.small, now_ms);
            self.destroy(next);
            return .{};
        }
        try self.put(next, kind, now_ms);
        return .{ .changed = true, .lost = lost, .restart = restart };
    }

    /// Sessions this program shows, for a daemon that did not answer yet or
    /// is too old to tell their names. Never takes one away.
    pub fn learnOpen(self: *Memory, host: []const u8, open: []const Open, now_ms: i64) error{OutOfMemory}!News {
        const old = self.machine(host);
        const next = try self.gpa.create(Record);
        errdefer self.gpa.destroy(next);
        next.* = .{ .arena = .init(self.gpa), .machine = undefined };
        errdefer next.arena.deinit();
        const a = next.arena.allocator();
        next.machine = if (old) |o| try copied(a, o) else .{ .host = try a.dupe(u8, host) };
        var sessions: std.ArrayList(Session) = .empty;
        try sessions.appendSlice(a, next.machine.sessions);
        for (open) |o| {
            const known: ?*Session = for (sessions.items) |*s| {
                if (sameSession(s, o.name, o.origin_id)) break s;
            } else for (sessions.items) |*s| {
                // Started again under its name, by a layout for one.
                if (s.lost_ms != 0 and std.mem.eql(u8, s.name, o.name)) break s;
            } else null;
            if (known) |s| {
                if (s.lost_ms != 0) {
                    s.back = s.hadWork();
                    if (!s.back) s.lost_ms = 0;
                }
                if (o.origin_id.len > 0) s.origin_id = try a.dupe(u8, o.origin_id);
                if (o.title.len > 0) s.title = try a.dupe(u8, o.title);
                if (o.cwd.len > 0 and !s.back) s.cwd = try a.dupe(u8, o.cwd);
                if (o.doing.len > 0 and !s.back) s.doing = try a.dupe(u8, plainTitle(o.doing));
            } else {
                if (host.len == 0 and o.title.len == 0 and sessname.isMinted(o.name)) continue;
                try sessions.append(a, .{
                    .name = try a.dupe(u8, o.name),
                    .origin_id = try a.dupe(u8, o.origin_id),
                    .title = try a.dupe(u8, o.title),
                    .doing = try a.dupe(u8, plainTitle(o.doing)),
                    .cwd = try a.dupe(u8, o.cwd),
                });
            }
        }
        next.machine.sessions = sessions.items;
        const kind = if (old) |o| change(o, &next.machine) else .real;
        if (kind == .none) {
            self.destroy(next);
            return .{};
        }
        try self.put(next, kind, now_ms);
        return .{ .changed = true };
    }

    /// Take a session that is no longer there off the list: its person said
    /// so, or ended it here.
    pub fn forgetSession(self: *Memory, host: []const u8, name: []const u8, now_ms: i64) error{OutOfMemory}!void {
        const r = self.find(host) orelse return;
        var kept: std.ArrayList(Session) = .empty;
        for (r.machine.sessions) |s| {
            if (!std.mem.eql(u8, s.name, name)) try kept.append(r.arena.allocator(), s);
        }
        if (kept.items.len == r.machine.sessions.len) return;
        r.machine.sessions = kept.items;
        r.note(.real, now_ms);
    }

    /// The window that showed these sessions of this computer closed, and
    /// they ended with it. Nobody closed them: on the way to a restart every
    /// window is closed.
    pub fn endedWithWindow(self: *Memory, names: []const []const u8, now_ms: i64) error{OutOfMemory}!void {
        const r = self.find("") orelse return;
        const all = try r.arena.allocator().dupe(Session, r.machine.sessions);
        var any = false;
        for (all) |*s| for (names) |name| {
            if (s.lost_ms != 0 or !std.mem.eql(u8, s.name, name)) continue;
            s.lost_ms = now_ms;
            s.quit = true;
            any = true;
        };
        if (!any) return;
        r.machine.sessions = all;
        r.note(.real, now_ms);
    }

    /// Forget a computer until it is worked on again.
    pub fn forget(self: *Memory, host: []const u8) void {
        const r = self.find(host) orelse return;
        r.forgotten = true;
        r.dirty = true;
    }

    fn put(self: *Memory, next: *Record, kind: Change, now_ms: i64) error{OutOfMemory}!void {
        for (self.records.items) |*slot| {
            const old = slot.*;
            if (!hosts.same(old.machine.host, next.machine.host)) continue;
            next.dirty = old.dirty;
            next.saved_ms = old.saved_ms;
            next.note(kind, now_ms);
            self.destroy(old);
            slot.* = next;
            return;
        }
        next.note(kind, now_ms);
        try self.records.append(self.gpa, next);
    }

    pub fn unsaved(self: *const Memory) bool {
        for (self.records.items) |r| if (r.dirty) return true;
        return false;
    }

    /// Take over what the file says of computers this program has no news of.
    pub fn load(self: *Memory, path: []const u8) error{OutOfMemory}!void {
        const parsed = readfile.json(File, self.gpa, path, MAX_FILE_BYTES) orelse return;
        defer parsed.deinit();
        // Another program forgot what is saved here and not in the file.
        var i: usize = 0;
        while (i < self.records.items.len) {
            const r = self.records.items[i];
            const there = for (parsed.value.machines) |*m| {
                if (hosts.same(m.host, r.machine.host)) break true;
            } else false;
            if (r.dirty or there) i += 1 else self.destroy(self.records.orderedRemove(i));
        }
        for (parsed.value.machines) |*m| {
            if (self.find(m.host)) |r| if (r.forgotten or r.machine.changed_ms >= m.changed_ms) continue;
            const next = try self.gpa.create(Record);
            errdefer self.gpa.destroy(next);
            next.* = .{ .arena = .init(self.gpa), .machine = undefined };
            errdefer next.arena.deinit();
            next.machine = try copied(next.arena.allocator(), m);
            try self.put(next, .none, m.changed_ms);
            next.dirty = false;
            next.saved_ms = m.changed_ms;
        }
    }

    /// Write the news into the file, beside what others wrote there meanwhile.
    pub fn save(self: *Memory, path: []const u8) !void {
        try self.load(path);
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var out: std.ArrayList(Machine) = .empty;
        for (try self.machines(arena)) |m| try out.append(arena, m.*);
        try atomicwrite.writeJsonExact(self.gpa, path, File{ .machines = out.items }, 0o600);
        var i: usize = 0;
        while (i < self.records.items.len) {
            const r = self.records.items[i];
            if (r.forgotten) {
                self.destroy(self.records.orderedRemove(i));
                continue;
            }
            r.dirty = false;
            r.saved_ms = r.machine.changed_ms;
            i += 1;
        }
    }
};

/// Where the memory is kept.
pub fn defaultPath(gpa: std.mem.Allocator) xdg.Error![]u8 {
    return xdg.statePath(gpa, "machines.json");
}

/// Why sessions can be missing from a daemon's list.
pub const Restart = enum { none, daemon, computer };

/// Whether the computer behind `w`, or only its daemon, started again since
/// `old` was written.
pub fn restartSince(old: *const Machine, w: *const mux_cli.Welcome) Restart {
    if (old.seen_ms == 0) return .none;
    if (w.machine) |m| {
        if (m.boot_ms) |boot| if (old.boot_ms != 0 and @abs(boot - old.boot_ms) > SAME_START_MS) return .computer;
        if (m.daemon_ms) |start| if (old.daemon_ms != 0 and @abs(start - old.daemon_ms) > 2000) return .daemon;
        if (m.daemon_ms != null and old.daemon_ms != 0) return .none;
    }
    if (old.daemon_pid != 0 and w.daemon_pid != 0 and old.daemon_pid != w.daemon_pid) return .daemon;
    return .none;
}

/// A session its person would look for again: named, or with something
/// running in it. Without `facts` nobody can tell whether something is, and
/// on another computer nothing starts by itself. Windows of applications are
/// none.
fn worthKeeping(s: *const mux_cli.SessionInfo, here: bool, facts: bool) bool {
    if (s.exited or s.app) return false;
    if (s.user_title.len > 0 or s.program.len > 0 or s.assistant != null or !sessname.isMinted(s.name)) return true;
    return !here and !facts;
}

fn sameSession(s: *const Session, name: []const u8, origin_id: []const u8) bool {
    if (s.origin_id.len > 0 and origin_id.len > 0) return std.mem.eql(u8, s.origin_id, origin_id);
    return std.mem.eql(u8, s.name, name);
}

/// Whether what runs in `s` may come from its shell's own start, before anybody could type there.
fn inProfile(s: *const mux_cli.SessionInfo, now_ms: i64) bool {
    return s.command.len == 0 and s.argv.len == 0 and s.started_ms != 0 and @abs(now_ms - s.started_ms) < PROFILE_MS;
}

/// Whether the empty shell `s` stands where `b` ran before a restart: a
/// remote session keeps its name when a layout makes it anew, a tab of this
/// computer gets a new one and keeps its title and its folder.
fn stands(b: *const Session, s: *const mux_cli.SessionInfo, here: bool) bool {
    if (std.mem.eql(u8, b.name, s.name)) return true;
    return here and b.cwd.len > 0 and std.mem.eql(u8, b.cwd, s.cwd) and std.mem.eql(u8, b.title, s.user_title);
}

/// What `old` knows, with those of its sessions ended that crashed since. One that came and crashed between two looks
/// is in it too.
fn withCrashed(a: std.mem.Allocator, old: ?*const Machine, w: *const mux_cli.Welcome, here: bool, now_ms: i64) error{OutOfMemory}![]Session {
    var out: std.ArrayList(Session) = .empty;
    if (old) |o| try out.appendSlice(a, o.sessions);
    for (w.crashed) |*x| {
        const at_ms = now_ms - x.ago_ms;
        const known: ?*Session = for (out.items) |*b| {
            if (sameSession(b, x.name, x.origin_id)) break b;
        } else null;
        // The daemon goes on telling of it, also after its user took it off the list.
        if (if (known) |b| b.lost_ms != 0 else if (old) |o| at_ms <= o.seen_ms else false) continue;
        // An empty shell is not worth a place.
        if (!worthKeeping(&.{ .name = x.name, .user_title = x.user_title, .program = x.program }, here, true)) continue;
        const s = known orelse try out.addOne(a);
        if (known == null) s.* = .{ .name = x.name, .origin_id = x.origin_id, .started_ms = x.started_ms };
        if (!std.mem.eql(u8, s.program, x.program)) {
            inline for (.{ "assistant", "conversation", "subject", "alias" }) |field| @field(s, field) = "";
        }
        s.program = x.program;
        s.command = x.command;
        s.argv = x.argv;
        if (x.user_title.len > 0) s.title = x.user_title;
        if (x.title.len > 0) s.doing = plainTitle(x.title);
        if (x.cwd.len > 0) s.cwd = x.cwd;
        s.lost_ms = at_ms;
        s.quit = false;
        s.crashed = true;
    }
    return out.items;
}

/// Write into `m` what `w` says, completed with what `old` still knows.
/// @return how many sessions a restart ended since `old`.
fn merge(a: std.mem.Allocator, m: *Machine, host: []const u8, old: ?*const Machine, w: *const mux_cli.Welcome, restart: Restart, now_ms: i64) error{OutOfMemory}!usize {
    const here = host.len == 0;
    m.* = .{ .host = try a.dupe(u8, host), .seen_ms = now_ms, .daemon_pid = w.daemon_pid };
    if (w.machine) |facts| {
        m.hostname = try a.dupe(u8, facts.hostname);
        m.os = try a.dupe(u8, facts.os);
        m.boot_ms = facts.boot_ms orelse 0;
        m.daemon_ms = facts.daemon_ms orelse 0;
    }
    const before = try withCrashed(a, old, w, here, now_ms);
    const ended_ms: i64 = switch (restart) {
        .none => 0,
        .computer => if (m.boot_ms != 0) m.boot_ms else now_ms,
        .daemon => if (m.daemon_ms != 0) m.daemon_ms else now_ms,
    };
    var lost: usize = 0;
    const settled = try a.alloc(bool, before.len);
    @memset(settled, false);
    // Each one that is still there claims its own record before any of them
    // may stand for one that is not.
    const own = try a.alloc(?usize, w.sessions.len);
    for (w.sessions, own) |*s, *slot| {
        slot.* = for (before, 0..) |*b, i| {
            if (!settled[i] and sameSession(b, s.name, s.origin_id)) break i;
        } else null;
        if (slot.*) |i| settled[i] = true;
    }
    var sessions: std.ArrayList(Session) = .empty;
    for (w.sessions, own) |*s, same| {
        if (s.exited or s.app) continue;
        // Without facts, an empty shell looks like a busy one.
        const idle = w.machine != null and s.assistant == null and (s.program.len == 0 or inProfile(s, now_ms));
        const ran: ?usize = if (same != null and before[same.?].lost_ms != 0) same else for (before, 0..) |*b, i| {
            if (settled[i] or (b.lost_ms == 0 and ended_ms == 0) or !stands(b, s, here)) continue;
            // By title and folder alone, a busy one is another one.
            if (idle or std.mem.eql(u8, b.name, s.name) or std.mem.eql(u8, b.program, s.program)) break i;
        } else null;
        if (ran) |i| settled[i] = true;
        const work: ?*const Session = if (idle) (if (ran) |i| &before[i] else null) else null;
        const has_work = if (work) |b| b.hadWork() and !b.expired(now_ms) else false;
        if (!has_work and !worthKeeping(s, here, w.machine != null)) continue;

        var title = s.user_title;
        var cwd = s.cwd;
        for ([_]?usize{ ran, same }) |i| if (i) |at| {
            if (title.len == 0) title = before[at].title;
            if (cwd.len == 0) cwd = before[at].cwd;
        };
        // Where it worked, not where the new shell happens to be.
        if (has_work and work.?.cwd.len > 0) cwd = work.?.cwd;
        var next: Session = .{
            .name = try a.dupe(u8, s.name),
            .origin_id = try a.dupe(u8, s.origin_id),
            .title = try a.dupe(u8, title),
            .cwd = try a.dupe(u8, cwd),
            .started_ms = s.started_ms,
        };
        if (has_work) {
            const kept = try copiedSession(a, work.?);
            inline for (.{ "doing", "program", "command", "assistant", "conversation", "subject", "alias", "argv" }) |field| @field(next, field) = @field(kept, field);
            const ending = work.?.endingAt(ended_ms);
            next.back = true;
            next.lost_ms = ending.ms;
            next.quit = ending.quit;
            next.crashed = ending.crashed;
            lost += @intFromBool(ending.news);
        } else {
            next.doing = try a.dupe(u8, plainTitle(s.title));
            next.program = try a.dupe(u8, s.program);
            next.command = try a.dupe(u8, s.command);
            next.argv = try dupeAll(a, s.argv);
            if (s.assistant) |*x| {
                next.assistant = try a.dupe(u8, assistantName(x.app));
                next.conversation = try a.dupe(u8, x.conversation);
                next.subject = try a.dupe(u8, x.subject);
                next.alias = try a.dupe(u8, x.alias);
            } else if (same) |i| if (w.machine == null and std.mem.eql(u8, before[i].program, s.program)) {
                // An older daemon tells of no assistant, and who knows of this one has not been asked yet.
                inline for (.{ "assistant", "conversation", "subject", "alias" }) |field| @field(next, field) = try a.dupe(u8, @field(before[i], field));
            };
        }
        try sessions.append(a, next);
    }

    var gone: std.ArrayList(Session) = .empty;
    for (before, settled) |*b, done| {
        // Its daemon ran on: a person ended it.
        if (done or (b.lost_ms == 0 and ended_ms == 0)) continue;
        var s = try copiedSession(a, b);
        const ending = b.endingAt(ended_ms);
        s.back = false;
        s.lost_ms = ending.ms;
        s.quit = ending.quit;
        s.crashed = ending.crashed;
        if (s.expired(now_ms)) continue;
        lost += @intFromBool(ending.news);
        try gone.append(a, s);
    }
    std.sort.insertion(Session, gone.items, {}, lostLater);
    try sessions.appendSlice(a, gone.items[0..@min(gone.items.len, LOST_MAX)]);
    m.sessions = sessions.items;
    return lost;
}

fn lostLater(_: void, x: Session, y: Session) bool {
    return x.lost_ms > y.lost_ms;
}

/// What a record says that the one before it did not.
const Change = enum { none, small, real };

fn change(x: *const Machine, y: *const Machine) Change {
    if (!std.mem.eql(u8, x.hostname, y.hostname) or !std.mem.eql(u8, x.os, y.os)) return .real;
    if (x.boot_ms != y.boot_ms or x.daemon_ms != y.daemon_ms or x.daemon_pid != y.daemon_pid) return .real;
    if (x.sessions.len != y.sessions.len) return .real;
    var kind: Change = .none;
    for (x.sessions, y.sessions) |*s, *r| {
        inline for (SESSION_TEXT) |field| {
            if (!std.mem.eql(u8, @field(s, field), @field(r, field))) {
                if (comptime !std.mem.eql(u8, field, "doing")) return .real;
                kind = .small;
            }
        }
        if (s.lost_ms != r.lost_ms or s.back != r.back or s.quit != r.quit or s.crashed != r.crashed) return .real;
    }
    return kind;
}

fn copied(a: std.mem.Allocator, m: *const Machine) error{OutOfMemory}!Machine {
    var out = m.*;
    out.host = try a.dupe(u8, m.host);
    // A file from before the answers were cleaned (`mux_cli.parseWelcome`).
    out.hostname = strz.withoutControls(try a.alloc(u8, m.hostname.len), m.hostname);
    out.os = strz.withoutControls(try a.alloc(u8, m.os.len), m.os);
    const sessions = try a.alloc(Session, m.sessions.len);
    for (sessions, m.sessions) |*to, *from| to.* = try copiedSession(a, from);
    out.sessions = sessions;
    return out;
}

fn copiedSession(a: std.mem.Allocator, s: *const Session) error{OutOfMemory}!Session {
    var out = s.*;
    inline for (SESSION_TEXT) |field| {
        @field(out, field) = try a.dupe(u8, @field(s, field));
    }
    out.argv = try dupeAll(a, s.argv);
    return out;
}

fn dupeAll(a: std.mem.Allocator, list: []const []const u8) error{OutOfMemory}![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (out, list) |*to, from| to.* = try a.dupe(u8, from);
    return out;
}

/// The command an assistant goes by, for the name its server registers.
pub fn assistantName(app: []const u8) []const u8 {
    return if (std.mem.eql(u8, app, "claude-code")) "claude" else app;
}

/// A title bar's text without the symbol it starts with: programs animate
/// one there while they work ("◐ Fix the login"), and sketerm marks a tab on
/// another computer with one.
pub fn plainTitle(title: []const u8) []const u8 {
    const text = std.mem.trim(u8, title, " ");
    const len = std.unicode.utf8ByteSequenceLength(if (text.len > 0) text[0] else return text) catch return text;
    if (len < 3 or text.len <= len or text[len] != ' ') return text;
    const cp = std.unicode.utf8Decode(text[0..len]) catch return text;
    // Arrows, technical signs, shapes, dingbats, braille, pictographs.
    const symbol = (cp >= 0x2190 and cp <= 0x2BFF) or (cp >= 0x1F000 and cp <= 0x1FAFF);
    return if (symbol) std.mem.trim(u8, text[len..], " ") else text;
}

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;

const DAY: i64 = 24 * 3600 * 1000;

fn listing(sessions: []mux_cli.SessionInfo, boot_ms: i64, daemon_ms: i64) mux_cli.Welcome {
    return .{ .daemon_pid = 7, .sessions = sessions, .machine = .{ .hostname = "box", .os = "Arch Linux", .boot_ms = boot_ms, .daemon_ms = daemon_ms } };
}

/// How many sessions of `m` are remembered as lost.
fn lostOn(m: *const Machine) usize {
    var n: usize = 0;
    for (m.sessions) |s| n += @intFromBool(s.lost_ms != 0);
    return n;
}

fn named(m: *const Machine, name: []const u8) ?*const Session {
    for (m.sessions) |*s| if (std.mem.eql(u8, s.name, name)) return s;
    return null;
}

test "a restart keeps what ran, an ended session goes" {
    var mem: Memory = .init(t.allocator);
    defer mem.deinit();
    var both = [_]mux_cli.SessionInfo{
        .{ .name = "s1-1", .origin_id = "a", .user_title = "Login", .cwd = "/home/u/app", .title = "\u{25d0} Fix the login", .command = "cc app --continue", .assistant = .{ .app = "claude", .conversation = "0f3a" } },
        .{ .name = "logs", .origin_id = "b", .cwd = "/var/log", .program = "journalctl" },
    };
    const first = try mem.learn("box", &listing(&both, 1000 * DAY, 1000 * DAY), 1001 * DAY);
    try t.expect(first.changed);
    try t.expectEqual(@as(usize, 0), first.lost);

    // Its daemon ran on and "logs" is gone: somebody closed it.
    _ = try mem.learn("box", &listing(both[0..1], 1000 * DAY, 1000 * DAY), 1002 * DAY);
    try t.expectEqual(@as(usize, 1), mem.machine("box").?.sessions.len);

    // The computer started again: the login session is remembered as lost.
    var none = [_]mux_cli.SessionInfo{};
    const after = try mem.learn("box", &listing(&none, 1003 * DAY, 1003 * DAY), 1003 * DAY + 5000);
    try t.expectEqual(@as(usize, 1), after.lost);
    try t.expectEqual(Restart.computer, after.restart);
    const lost = named(mem.machine("box").?, "s1-1").?;
    try t.expectEqual(1003 * DAY, lost.lost_ms);
    try t.expectEqualStrings("Login", lost.title);
    try t.expectEqualStrings("Fix the login", lost.doing);
    try t.expectEqualStrings("/home/u/app", lost.cwd);
    try t.expectEqualStrings("claude", lost.assistant);
    try t.expectEqualStrings("cc app --continue", lost.command);
    try t.expectEqualStrings("0f3a", lost.conversation);

    // Asked again, it is no news and still there.
    const again = try mem.learn("box", &listing(&none, 1003 * DAY, 1003 * DAY), 1004 * DAY);
    try t.expect(!again.changed);
    try t.expectEqual(1004 * DAY, mem.machine("box").?.seen_ms);
    try t.expect(named(mem.machine("box").?, "s1-1") != null);

    // Started again under its name and put to use, it is no longer lost.
    var back = [_]mux_cli.SessionInfo{.{ .name = "s1-1", .origin_id = "c", .cwd = "/home/u/app", .program = "claude" }};
    _ = try mem.learn("box", &listing(&back, 1003 * DAY, 1003 * DAY), 1005 * DAY);
    const live = named(mem.machine("box").?, "s1-1").?;
    try t.expectEqual(@as(i64, 0), live.lost_ms);
    try t.expectEqual(@as(usize, 1), mem.machine("box").?.sessions.len);

    // And months later nobody is asked about it any more.
    _ = try mem.learn("box", &listing(&none, 1006 * DAY, 1006 * DAY), 1006 * DAY);
    try t.expectEqual(@as(usize, 1), lostOn(mem.machine("box").?));
    _ = try mem.learn("box", &listing(&none, 1006 * DAY, 1006 * DAY), 1007 * DAY + LOST_KEEP_MS);
    try t.expectEqual(@as(usize, 0), mem.machine("box").?.sessions.len);
}

test "an empty shell where something ran keeps what ran there" {
    var mem: Memory = .init(t.allocator);
    defer mem.deinit();
    const claude: mux_cli.SessionAssistant = .{ .app = "claude", .conversation = "0f3a" };
    var ran = [_]mux_cli.SessionInfo{
        .{ .name = "s1-1", .origin_id = "a", .user_title = "Shop", .cwd = "/w", .program = "claude", .command = "cc shop", .assistant = claude, .title = "Basket" },
        .{ .name = "s1-2", .origin_id = "b", .user_title = "Shop", .cwd = "/w/docs", .program = "nvim", .command = "nvim ." },
        .{ .name = "s1-3", .origin_id = "c", .user_title = "Site", .cwd = "/w", .program = "claude", .command = "cc site", .assistant = claude },
    };
    _ = try mem.learn("", &listing(&ran, DAY, DAY), DAY);

    // After a restart the layout made its tabs anew, one is busy already.
    var again = [_]mux_cli.SessionInfo{
        .{ .name = "s2-1", .origin_id = "d", .user_title = "Shop", .cwd = "/w" },
        .{ .name = "s2-2", .origin_id = "e", .user_title = "Shop", .cwd = "/w/docs", .program = "nvim" },
        .{ .name = "s2-3", .origin_id = "f", .cwd = "/w" },
    };
    try t.expectEqual(@as(usize, 2), (try mem.learn("", &listing(&again, 2 * DAY, 2 * DAY), 2 * DAY)).lost);
    const here = mem.machine("").?;
    const shop = named(here, "s2-1").?;
    try t.expect(shop.back);
    try t.expectEqual(2 * DAY, shop.lost_ms);
    try t.expectEqualStrings("cc shop", shop.command);
    try t.expectEqualStrings("Basket", shop.doing);
    try t.expectEqual(@as(i64, 0), named(here, "s2-2").?.lost_ms);
    // Another tab in that folder is not it: it stays gone.
    const site = named(here, "s1-3").?;
    try t.expect(!site.back and site.lost_ms != 0);
    try t.expectEqual(@as(usize, 3), here.sessions.len);

    // It stays offered while the shell is idle, and goes once it is used.
    _ = try mem.learn("", &listing(&again, 2 * DAY, 2 * DAY), 3 * DAY);
    try t.expect(named(mem.machine("").?, "s2-1").?.back);
    again[0].program = "claude";
    _ = try mem.learn("", &listing(&again, 2 * DAY, 2 * DAY), 3 * DAY);
    try t.expectEqual(@as(i64, 0), named(mem.machine("").?, "s2-1").?.lost_ms);

    // What its shell starts with is no use of it, for as long as that may take.
    var young = [_]mux_cli.SessionInfo{.{ .name = "s1-1", .origin_id = "g", .program = "dircolors", .started_ms = 2 * DAY }};
    for ([_]struct { []const u8, i64, []const u8 }{ .{ "soon", 500, "cc shop" }, .{ "late", 60_000, "" } }) |look| {
        _ = try mem.learn(look[0], &listing(ran[0..1], DAY, DAY), DAY);
        _ = try mem.learn(look[0], &listing(&young, 2 * DAY, 2 * DAY), 2 * DAY + look[1]);
        const s = named(mem.machine(look[0]).?, "s1-1").?;
        try t.expectEqual(look[2].len > 0, s.back);
        try t.expectEqualStrings(look[2], s.command);
    }

    // On another computer a session keeps its name.
    _ = try mem.learn("box", &listing(&ran, DAY, DAY), DAY);
    var anew = [_]mux_cli.SessionInfo{.{ .name = "s1-3", .origin_id = "x", .cwd = "/home/me" }};
    _ = try mem.learnOpen("box", &.{.{ .name = "s1-3", .origin_id = "x" }}, 2 * DAY);
    try t.expectEqual(@as(usize, 3), (try mem.learn("box", &listing(&anew, 2 * DAY, 2 * DAY), 2 * DAY)).lost);
    const remote = named(mem.machine("box").?, "s1-3").?;
    try t.expect(remote.back);
    try t.expectEqualStrings("cc site", remote.command);
    try t.expectEqualStrings("Site", remote.title);
    try t.expectEqualStrings("/w", remote.cwd);

    // Its person does not want that back: it is a shell like any other now.
    try mem.forgetSession("box", "s1-3", 3 * DAY);
    _ = try mem.learn("box", &listing(&anew, 2 * DAY, 2 * DAY), 3 * DAY);
    try t.expect(named(mem.machine("box").?, "s1-3") == null);
    try t.expectEqual(@as(usize, 2), lostOn(mem.machine("box").?));
}

test "what ended with its window is offered for a while, and is a restart's when one follows" {
    var mem: Memory = .init(t.allocator);
    defer mem.deinit();
    var ran = [_]mux_cli.SessionInfo{
        .{ .name = "s1-1", .origin_id = "a", .user_title = "Shop", .cwd = "/w", .program = "claude" },
        .{ .name = "work", .origin_id = "b", .program = "make" },
    };
    _ = try mem.learn("", &listing(&ran, DAY, DAY), DAY);
    // Closing the window ends its own shell; the other session runs on.
    try mem.endedWithWindow(&.{"s1-1"}, 2 * DAY);
    const after = try mem.learn("", &listing(ran[1..], DAY, DAY), 2 * DAY);
    try t.expectEqual(@as(usize, 0), after.lost);
    const shop = named(mem.machine("").?, "s1-1").?;
    try t.expect(shop.quit and shop.lost_ms == 2 * DAY);

    // The window closed because the computer was about to restart.
    var none = [_]mux_cli.SessionInfo{};
    const restarted = try mem.learn("", &listing(&none, 3 * DAY, 3 * DAY), 3 * DAY);
    try t.expectEqual(@as(usize, 2), restarted.lost);
    try t.expect(!named(mem.machine("").?, "s1-1").?.quit);

    // Otherwise it is gone after a week.
    _ = try mem.learn("", &listing(ran[0..1], 3 * DAY, 3 * DAY), 4 * DAY);
    try mem.endedWithWindow(&.{"s1-1"}, 4 * DAY);
    _ = try mem.learn("", &listing(&none, 3 * DAY, 3 * DAY), 5 * DAY + QUIT_KEEP_MS);
    try t.expect(named(mem.machine("").?, "s1-1") == null);
    try t.expect(named(mem.machine("").?, "work") != null);
}

test "a session that crashed is offered, one that was ended beside it is not" {
    var mem = Memory.init(t.allocator);
    defer mem.deinit();
    var one = [_]mux_cli.SessionInfo{
        .{ .name = "s1-1", .origin_id = "a", .program = "vim", .cwd = "/src" },
        .{ .name = "s1-2", .origin_id = "b", .program = "top" },
        .{ .name = "s1-3", .origin_id = "c", .program = "make" },
    };
    _ = try mem.learn("", &listing(&one, DAY, DAY), 2 * DAY);
    var two = [_]mux_cli.SessionInfo{one[2]};
    var after = listing(&two, DAY, DAY);
    after.crashed = &.{
        .{ .name = "s1-1", .origin_id = "a", .ago_ms = 5, .program = "node", .command = "npm start", .cwd = "/src/shop" },
        // A name says nothing beside a lifetime: this is another "s1-2", from before the last look.
        .{ .name = "s1-2", .origin_id = "z", .ago_ms = DAY, .program = "top" },
        // Nobody looked while it was there.
        .{ .name = "s1-4", .origin_id = "d", .ago_ms = 7, .program = "sleep", .command = "sleep 5" },
        .{ .name = "s1-5", .origin_id = "e", .ago_ms = 7 },
    };
    const news = try mem.learn("", &after, 2 * DAY + 10);
    try t.expect(news.changed and news.lost == 0);
    const m = mem.machine("").?;
    try t.expectEqual(@as(usize, 3), m.sessions.len);
    const lost = named(m, "s1-1").?;
    try t.expect(lost.crashed and !lost.quit and !lost.back);
    try t.expectEqual(2 * DAY + 5, lost.lost_ms);
    try t.expectEqualStrings("npm start", lost.command);
    try t.expectEqualStrings("/src/shop", lost.cwd);
    try t.expectEqual(2 * DAY + 3, named(m, "s1-4").?.lost_ms);
    // The daemon forgets it, and restarts; how it ended stays.
    _ = try mem.learn("", &listing(&two, DAY, DAY), 3 * DAY);
    _ = try mem.learn("", &listing(&.{}, DAY, 4 * DAY), 4 * DAY);
    const later = named(mem.machine("").?, "s1-1").?;
    try t.expect(later.crashed and later.lost_ms == 2 * DAY + 5);
    // Its user says that it can go, while a daemon still tells of it.
    try mem.forgetSession("", "s1-1", 4 * DAY);
    after.machine.?.daemon_ms = 4 * DAY;
    for ([_]i64{ DAY, 2 * DAY }) |ago_ms| {
        after.crashed = &.{.{ .name = "s1-1", .origin_id = "a", .ago_ms = ago_ms, .program = "node" }};
        _ = try mem.learn("", &after, 4 * DAY + 1);
        try t.expect(named(mem.machine("").?, "s1-1") == null);
    }
}

test "what counts as a restart" {
    var none = [_]mux_cli.SessionInfo{};
    const old: Machine = .{ .seen_ms = 1, .boot_ms = 10 * DAY, .daemon_ms = 11 * DAY, .daemon_pid = 7 };
    try t.expectEqual(Restart.none, restartSince(&old, &listing(&none, 10 * DAY, 11 * DAY)));
    // A clock that was set right moved the start by some seconds.
    try t.expectEqual(Restart.none, restartSince(&old, &listing(&none, 10 * DAY + 30_000, 11 * DAY)));
    try t.expectEqual(Restart.computer, restartSince(&old, &listing(&none, 12 * DAY, 12 * DAY)));
    try t.expectEqual(Restart.daemon, restartSince(&old, &listing(&none, 10 * DAY, 12 * DAY)));
    // A daemon too old to say when it started is told by its process.
    try t.expectEqual(Restart.none, restartSince(&old, &.{ .daemon_pid = 7 }));
    try t.expectEqual(Restart.daemon, restartSince(&old, &.{ .daemon_pid = 8 }));
    try t.expectEqual(Restart.none, restartSince(&.{}, &.{ .daemon_pid = 8 }));
}

test "only sessions a person would look for are remembered" {
    var all = [_]mux_cli.SessionInfo{
        .{ .name = "s9-1" },
        .{ .name = "s9-2", .program = "htop" },
        .{ .name = "s9-3", .user_title = "Notes" },
        .{ .name = "s9-4", .assistant = .{ .app = "claude" } },
        .{ .name = "work" },
        .{ .name = "gimp", .app = true },
        .{ .name = "done", .exited = true },
    };
    var mem: Memory = .init(t.allocator);
    defer mem.deinit();
    _ = try mem.learn("", &listing(&all, 1, 1), DAY);
    const here = mem.machine("").?;
    try t.expectEqual(@as(usize, 4), here.sessions.len);
    try t.expect(named(here, "s9-1") == null);
    _ = try mem.learn("box", &listing(&all, 1, 1), DAY);
    try t.expectEqual(@as(usize, 4), mem.machine("box").?.sessions.len);
    // An older daemon does not tell that the first one is idle.
    _ = try mem.learn("old", &.{ .daemon_pid = 7, .sessions = &all }, DAY);
    try t.expectEqual(@as(usize, 5), mem.machine("old").?.sessions.len);
}

test "one computer has one record, however its address is written" {
    var mem: Memory = .init(t.allocator);
    defer mem.deinit();
    var list = [_]mux_cli.SessionInfo{.{ .name = "work" }};
    _ = try mem.learn("ssh:me@box", &listing(&list, DAY, DAY), DAY);
    _ = try mem.learnOpen("me@box", &.{.{ .name = "work", .title = "Login" }}, DAY);
    try t.expectEqual(@as(usize, 1), mem.records.items.len);
    try t.expectEqualStrings("Login", mem.machine("udp:me@box").?.sessions[0].title);
    try t.expect(mem.machine("box") == null);
}

test "what a window shows completes an older daemon's list" {
    var mem: Memory = .init(t.allocator);
    defer mem.deinit();
    const open = [_]Open{.{ .name = "s1-1", .title = "Login @ box", .doing = "\u{2733} Claude Code", .cwd = "/home/u/app" }};
    try t.expect((try mem.learnOpen("box", &open, DAY)).changed);
    try t.expect(!(try mem.learnOpen("box", &open, DAY)).changed);
    // The daemon knows no titles: the one the window gave stays.
    var list = [_]mux_cli.SessionInfo{.{ .name = "s1-1", .origin_id = "x", .cwd = "/home/u/app/src" }};
    _ = try mem.learn("box", &.{ .daemon_pid = 3, .sessions = &list }, 3 * DAY);
    const s = named(mem.machine("box").?, "s1-1").?;
    try t.expectEqualStrings("Login @ box", s.title);
    try t.expectEqualStrings("/home/u/app/src", s.cwd);
    // Its daemon is another process now and the session is not in the list.
    var none = [_]mux_cli.SessionInfo{};
    try t.expectEqual(@as(usize, 1), (try mem.learn("box", &.{ .daemon_pid = 4, .sessions = &none }, 4 * DAY)).lost);
    // Shown again (a layout made it anew), it is lost no longer.
    _ = try mem.learnOpen("box", &open, 4 * DAY);
    try t.expectEqual(@as(usize, 0), lostOn(mem.machine("box").?));
    // This computer's idle, nameless shells are not worth a line.
    _ = try mem.learnOpen("", &.{.{ .name = "s1-2" }}, 4 * DAY);
    try t.expectEqual(@as(usize, 0), mem.machine("").?.sessions.len);
}

test "what an assistant works on is remembered, also from an older daemon that forgets to say" {
    var mem: Memory = .init(t.allocator);
    defer mem.deinit();
    var told = [_]mux_cli.SessionInfo{.{ .name = "s1-1", .origin_id = "x", .assistant = .{ .app = "claude-code", .subject = "Front page", .alias = "front-page" } }};
    var untold = [_]mux_cli.SessionInfo{.{ .name = "s1-1", .origin_id = "x" }};
    _ = try mem.learn("old", &.{ .daemon_pid = 3, .sessions = &told }, DAY);
    try t.expect(!(try mem.learn("old", &.{ .daemon_pid = 3, .sessions = &told }, DAY)).changed);
    _ = try mem.learn("old", &.{ .daemon_pid = 3, .sessions = &untold }, DAY);
    const kept = mem.machine("old").?.sessions[0];
    try t.expectEqualStrings("Front page", kept.subject);
    try t.expectEqualStrings("front-page", kept.alias);
    try t.expectEqualStrings("claude", kept.assistant);
    // Its daemon is another one now: what is started again keeps it too.
    var none = [_]mux_cli.SessionInfo{};
    _ = try mem.learn("old", &.{ .daemon_pid = 4, .sessions = &none }, 2 * DAY);
    try t.expectEqualStrings("Front page", mem.machine("old").?.sessions[0].subject);
    try t.expectEqualStrings("claude", mem.machine("old").?.sessions[0].assistant);
    // Another program is in front now, which some older ones tell.
    untold[0].program = "htop";
    _ = try mem.learn("older", &.{ .daemon_pid = 3, .sessions = &told }, DAY);
    _ = try mem.learn("older", &.{ .daemon_pid = 3, .sessions = &untold }, DAY);
    try t.expectEqualStrings("", mem.machine("older").?.sessions[0].subject);
    // A current one that names no assistant says that there is none.
    _ = try mem.learn("new", &listing(&told, DAY, DAY), DAY);
    _ = try mem.learn("new", &listing(&untold, DAY, DAY), DAY);
    try t.expectEqualStrings("", mem.machine("new").?.sessions[0].subject);
}

test "the file survives another program, a forgotten computer and nonsense" {
    const td = @import("../util/pathz.zig").TempDir.make("machines") orelse return error.SkipZigTest;
    defer td.remove();
    const path = try std.fmt.allocPrint(t.allocator, "{s}/sub/machines.json", .{td.path()});
    defer t.allocator.free(path);
    var list = [_]mux_cli.SessionInfo{.{ .name = "web", .argv = &.{ "npm", "run", "dev" }, .cwd = "/srv" }};

    var one: Memory = .init(t.allocator);
    defer one.deinit();
    _ = try one.learn("box", &listing(&list, DAY, DAY), DAY);
    try one.save(path);
    try t.expect(!one.unsaved());

    var two: Memory = .init(t.allocator);
    defer two.deinit();
    try two.load(path);
    try t.expectEqualStrings("run", two.machine("box").?.sessions[0].argv[1]);
    _ = try two.learn("lab", &listing(&list, DAY, DAY), DAY);
    try two.save(path);

    // The first program saves its own news; the second one's stays.
    _ = try one.learn("box", &listing(list[0..0], DAY, DAY), 2 * DAY);
    try one.save(path);
    try t.expect(one.machine("lab") != null);
    one.forget("box");
    try t.expect(one.machine("box") == null);
    try one.save(path);
    // The second program had it and does not bring it back.
    _ = try two.learn("lab", &listing(list[0..0], DAY, DAY), 2 * DAY);
    try two.save(path);
    try t.expect(two.machine("box") == null);

    var three: Memory = .init(t.allocator);
    defer three.deinit();
    try three.load(path);
    try t.expect(three.machine("box") == null);
    try t.expect(three.machine("lab") != null);

    // A file that is no JSON is no memory, and does not stop the next save.
    try atomicwrite.writeFileExact(path, "{\"machines\": [", 0o600);
    var four: Memory = .init(t.allocator);
    defer four.deinit();
    try four.load(path);
    _ = try four.learn("box", &listing(&list, DAY, DAY), DAY);
    try four.save(path);
    try four.load(path);
    try t.expect(four.machine("box") != null);

    try atomicwrite.writeFileExact(path, "{\"machines\":[{\"host\":\"192.0.2.7\",\"hostname\":\"den\\nreboot\",\"changed_ms\":1}]}", 0o600);
    var five: Memory = .init(t.allocator);
    defer five.deinit();
    try five.load(path);
    try t.expectEqualStrings("denreboot", five.machine("192.0.2.7").?.hostname);
}

test "forgetting one lost session keeps the others" {
    var mem: Memory = .init(t.allocator);
    defer mem.deinit();
    var two = [_]mux_cli.SessionInfo{ .{ .name = "one" }, .{ .name = "two" } };
    _ = try mem.learn("box", &listing(&two, DAY, DAY), DAY);
    var none = [_]mux_cli.SessionInfo{};
    _ = try mem.learn("box", &listing(&none, 3 * DAY, 3 * DAY), 3 * DAY);
    try mem.forgetSession("box", "one", 3 * DAY);
    try t.expectEqual(@as(usize, 1), lostOn(mem.machine("box").?));
    try t.expect(named(mem.machine("box").?, "two") != null);
}

test "plainTitle drops the symbol a program animates, and nothing else" {
    try t.expectEqualStrings("Fix the login", plainTitle("\u{25d0} Fix the login"));
    try t.expectEqualStrings("Claude Code", plainTitle("\u{2733} Claude Code"));
    try t.expectEqualStrings("work @ box", plainTitle("\u{2301} work @ box"));
    try t.expectEqualStrings("thinking", plainTitle("\u{280b} thinking"));
    try t.expectEqualStrings("~/src", plainTitle("~/src"));
    try t.expectEqualStrings("\u{e9}t\u{e9}", plainTitle(" \u{e9}t\u{e9} "));
    try t.expectEqualStrings("\u{65e5}\u{672c} x", plainTitle("\u{65e5}\u{672c} x"));
    try t.expectEqualStrings("\u{25d0}", plainTitle("\u{25d0}"));
    try t.expectEqualStrings("", plainTitle("  "));
}

test "an allocation that fails leaves the memory as it was" {
    try t.checkAllAllocationFailures(@import("../util/testalloc.zig").no_resize, failing, .{});
}

fn failing(gpa: std.mem.Allocator) !void {
    var mem: Memory = .init(gpa);
    defer mem.deinit();
    var two = [_]mux_cli.SessionInfo{ .{ .name = "one", .argv = &.{"make"} }, .{ .name = "two" } };
    _ = try mem.learn("box", &listing(&two, DAY, DAY), DAY);
    _ = try mem.learn("box", &listing(two[0..1], 2 * DAY, 2 * DAY), 2 * DAY);
    _ = try mem.learnOpen("box", &.{.{ .name = "three", .title = "x" }}, 2 * DAY);
    try mem.forgetSession("box", "two", 2 * DAY);
    try t.expect(mem.machine("box") != null);
}
