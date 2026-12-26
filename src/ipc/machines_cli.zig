//! `sketerm mux list --all`: every computer sketerm works with and what runs
//! on it, the way the "Computers and Sessions" window tells it, for a
//! terminal or a script. It asks them all at once and remembers what they
//! answered, so a run from cron keeps the memory current without a window.

const std = @import("std");
const c = @import("../c.zig").c;
const clock = @import("../util/clock.zig");
const fdio = @import("../util/fdio.zig");
const hosts = @import("../machines/hosts.zig");
const memory = @import("../machines/memory.zig");
const mux_cli = @import("mux_cli.zig");
const mux_client = @import("../mux/client.zig");
const peerclient = @import("../mux/peerclient.zig");
const peers = @import("../machines/peers.zig");
const reflect = @import("../util/reflect.zig");
const strz = @import("../util/strz.zig");
const view = @import("../machines/view.zig");
const Config = @import("../config.zig").Config;

/// How long an answer is waited for once a computer is connected.
const ANSWER_MS: i64 = 10_000;

/// One computer, asked on a thread of its own.
const Ask = struct {
    host: hosts.Host,
    listing: ?std.json.Parsed(mux_cli.Welcome) = null,
    /// The assistants this computer knows, elsewhere too; only it is asked.
    known: ?std.json.Parsed(peerclient.peermail.ListReply) = null,

    fn run(self: *Ask) void {
        const gpa = std.heap.c_allocator;
        var conn = dial(gpa, self.host.spec) catch return;
        defer conn.deinit();
        conn.sendFrame(.list, "") catch return;
        const f = conn.recvExpectFor(&.{.welcome}, ANSWER_MS) catch return;
        defer f.deinit(gpa);
        self.listing = std.json.parseFromSlice(mux_cli.Welcome, gpa, f.payload, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch null;
        if (self.host.spec.len > 0) return;
        var peer: peerclient.Peer = .init(&conn);
        defer peer.deinit();
        self.known = peer.list(gpa, ANSWER_MS) catch null;
    }

    fn dial(gpa: std.mem.Allocator, spec: []const u8) !mux_client.Conn {
        if (spec.len == 0) return mux_client.Conn.connectLocalExisting(gpa);
        var cfg = Config.load(gpa);
        defer cfg.deinit();
        return mux_client.Conn.connectRemote(gpa, spec, cfg.muxConnectOptions());
    }
};

pub fn run(gpa: std.mem.Allocator, json: bool) u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    return listAll(gpa, arena_state.allocator(), json) catch {
        _ = fdio.writeAll(2, "sketerm mux: out of memory\n");
        return 1;
    };
}

fn listAll(gpa: std.mem.Allocator, arena: std.mem.Allocator, json: bool) error{ OutOfMemory, WriteFailed }!u8 {
    var cfg = Config.load(gpa);
    defer cfg.deinit();
    var mem: memory.Memory = .init(gpa);
    defer mem.deinit();
    const path = memory.defaultPath(arena) catch null;
    if (path) |p| try mem.load(p);

    const wanted = try hosts.list(arena, &cfg, &.{}, try mem.machines(arena));
    const asks = try arena.alloc(Ask, wanted.len);
    const threads = try arena.alloc(?std.Thread, wanted.len);
    for (asks, wanted, threads) |*ask, host, *thread| {
        ask.* = .{ .host = host };
        thread.* = std.Thread.spawn(.{}, Ask.run, .{ask}) catch null;
    }
    for (asks, threads) |*ask, thread| if (thread) |th| th.join() else ask.run();
    defer for (asks) |*ask| {
        if (ask.listing) |*l| l.deinit();
        if (ask.known) |*k| k.deinit();
    };
    // This computer is the first of them.
    const known_peers: []const peerclient.peermail.PeerInfo = if (asks[0].known) |*k| k.value.peers else &.{};

    const now = clock.wallMs();
    const asked = try arena.alloc(view.Asked, asks.len);
    for (asks, asked) |*ask, *a| {
        const listing = if (ask.listing) |*l| &l.value else null;
        const called = if (ask.listing) |*l| peers.fill(&l.value, known_peers) else "";
        if (listing) |w| _ = try mem.learn(ask.host.spec, w, now);
        a.* = .{ .host = ask.host.spec, .label = ask.host.label, .listing = listing, .failed = listing == null, .called = called };
    }
    if (path) |p| if (mem.unsaved()) mem.save(p) catch {};

    const machines = try view.build(arena, asked, try mem.machines(arena), &.{});
    var out: std.Io.Writer.Allocating = .init(arena);
    if (json) {
        try writeJson(arena, &out.writer, machines);
        try out.writer.writeByte('\n');
    } else try writeText(arena, &out.writer, machines, now, c.isatty(1) != 0);
    return if (fdio.writeAll(1, out.written())) 0 else 1;
}

/// Room for a name in the list a person reads; a subject may be a paragraph.
const NAME_MAX = 60;

/// A list a person reads: a computer and how it is doing, its sessions
/// below it in columns.
fn writeText(arena: std.mem.Allocator, w: *std.Io.Writer, machines: []const view.Machine, now: i64, bold: bool) !void {
    for (machines, 0..) |*m, i| {
        if (i > 0) try w.writeByte('\n');
        var buf: [160]u8 = undefined;
        try w.print("{s}{s}{s}", .{ if (bold) "\x1b[1m" else "", m.label, if (bold) "\x1b[0m" else "" });
        const how = view.machineText(&buf, m, now);
        if (how.len > 0) try w.print("  {s}", .{how});
        if (m.facts) |*f| for (try view.meters(arena, f)) |*meter| {
            try w.print("  {s} {s}", .{ meter.label, meter.text });
        };
        try w.writeByte('\n');

        const rows = try arena.alloc([4][]const u8, m.rows.len);
        for (m.rows, rows) |*r, *row| {
            const program = if (r.assistant.len == 0 and r.command.len > 0) r.command else r.program;
            var at: std.ArrayList(u8) = .empty;
            try at.appendSlice(arena, program);
            for ([_][]const u8{ r.subject, r.about }) |text| {
                if (text.len == 0 or std.ascii.eqlIgnoreCase(text, r.name)) continue;
                if (at.items.len > 0) try at.appendSlice(arena, if (at.items.len == program.len) ": " else ", ");
                try at.appendSlice(arena, text);
            }
            row.* = .{
                if (columns(r.name) > NAME_MAX) try std.fmt.allocPrint(arena, "{s}\u{2026}", .{strz.clipUtf8(r.name, NAME_MAX)}) else r.name,
                try arena.dupe(u8, view.stateText(&buf, r, now)),
                r.folder,
                at.items,
            };
        }
        try writeColumns(w, rows);
        if (m.rows.len == 0 and m.link == .answers) try w.writeAll("  nothing is running here\n");
    }
}

/// `rows` in columns as wide as what stands in them, up to a point: one long
/// name must not push the rest off the screen.
fn writeColumns(w: *std.Io.Writer, rows: []const [4][]const u8) !void {
    var widths: [4]usize = @splat(0);
    for (rows) |*row| for (&widths, row) |*width, text| {
        width.* = @max(width.*, @min(columns(text), 36));
    };
    for (rows) |*row| {
        var gap: usize = 0;
        for (row, widths) |text, width| {
            if (width == 0) continue;
            if (text.len == 0) {
                gap += width + 2;
                continue;
            }
            try w.splatByteAll(' ', gap + 2);
            try w.writeAll(text);
            gap = width -| columns(text);
        }
        try w.writeByte('\n');
    }
}

/// Characters, which is close enough to columns for lining up names.
fn columns(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

/// The same for a script, here and on the control socket of a window. Times
/// are wall clock milliseconds; what is not known is left out.
pub fn writeJson(arena: std.mem.Allocator, w: *std.Io.Writer, machines: []const view.Machine) !void {
    const Session = struct {
        session: []const u8,
        name: []const u8,
        /// What its assistant works on, in its person's words, and what
        /// that is called among the others.
        subject: ?[]const u8,
        alias: ?[]const u8,
        about: ?[]const u8,
        cwd: ?[]const u8,
        program: ?[]const u8,
        command: ?[]const u8,
        assistant: ?[]const u8,
        state: []const u8,
        alive: bool,
        lost_ms: ?i64,
        /// What ended it: "restart", "crash" or "window".
        ended_by: ?[]const u8,
        idle_ms: ?i64,
        context_pct: ?u8,
        playing: ?[]const u8,
        /// What would be typed to go on with what ran in it.
        again: ?[]const u8,
    };
    const Computer = struct {
        host: []const u8,
        label: []const u8,
        link: []const u8,
        seen_ms: ?i64,
        machine: ?mux_cli.Machine,
        sessions: []const Session,
    };
    const out = try arena.alloc(Computer, machines.len);
    for (machines, out) |*m, *to| {
        const sessions = try arena.alloc(Session, m.rows.len);
        for (m.rows, sessions) |*r, *s| s.* = .{
            .session = r.session,
            .name = r.name,
            .subject = known(r.subject),
            .alias = known(r.alias),
            .about = known(r.about),
            .cwd = known(r.cwd),
            .program = known(r.program),
            .command = known(r.command),
            .assistant = known(r.assistant),
            .state = @tagName(r.state),
            .alive = r.alive,
            .lost_ms = if (r.state == .lost) r.ms else null,
            .ended_by = if (r.state != .lost) null else if (r.crashed) "crash" else if (r.quit) "window" else "restart",
            .idle_ms = if (r.state == .quiet) r.ms else null,
            .context_pct = r.context_pct,
            .playing = known(r.playing),
            .again = if (r.state == .lost) known(try view.resumeLine(arena, r)) else null,
        };
        to.* = .{
            .host = m.host,
            .label = m.label,
            .link = @tagName(m.link),
            .seen_ms = if (m.seen_ms != 0) m.seen_ms else null,
            .machine = m.facts,
            .sessions = sessions,
        };
    }
    try std.json.Stringify.value(out, .{ .emit_null_optional_fields = false }, w);
}

fn known(text: []const u8) ?[]const u8 {
    return if (text.len > 0) text else null;
}

const t = std.testing;

test "the list reads in columns, and as JSON with what is known" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const HOUR = 3600 * 1000;
    const NOW = 1000 * HOUR;
    const rows = [_]view.Row{
        .{ .name = "Magpie", .subject = "The index", .about = "Speed it up", .alias = "magpie", .folder = "~/magpie", .program = "claude", .assistant = "claude", .state = .waiting, .session = "s1-1", .alive = true },
        .{ .name = "sh\u{f6}p", .folder = "~/shop", .program = "node", .command = "npm run dev", .state = .lost, .ms = NOW - 2 * HOUR, .session = "s1-2" },
        .{ .name = "logs", .state = .quiet, .session = "logs", .alive = true },
    };
    const machines = [_]view.Machine{
        .{ .host = "", .label = "This computer", .here = true, .link = .answers, .rows = &rows, .facts = .{ .os = "Arch Linux", .boot_ms = NOW - 3 * HOUR, .cpu_pct = 12 } },
        .{ .host = "box", .label = "box", .here = false, .link = .silent },
        .{ .host = "lab", .label = "lab", .here = false, .link = .answers },
        .{ .host = "den", .label = "den", .here = false, .link = .answers, .rows = &.{
            .{ .name = &@as([70:0]u8, @splat('x')), .program = "vi", .state = .quiet, .session = "s1-3", .alive = true },
        } },
    };
    var text: std.Io.Writer.Allocating = .init(arena);
    try writeText(arena, &text.writer, &machines, NOW, false);
    try t.expectEqualStrings(
        \\This computer  Arch Linux, restarted 3 hours ago  Processor 12%
        \\  Magpie  waiting for you    ~/magpie  claude: The index, Speed it up
        \\  shöp    ended 2 hours ago  ~/shop    npm run dev
        \\  logs    quiet
        \\
        \\box  not reachable
        \\
        \\lab
        \\  nothing is running here
        \\
        \\den
        \\  xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx…  quiet  vi
        \\
    , text.written());

    var json: std.Io.Writer.Allocating = .init(arena);
    try writeJson(arena, &json.writer, &machines);
    const back = try std.json.parseFromSliceLeaky(std.json.Value, arena, json.written(), .{});
    try t.expectEqualStrings("The index", back.array.items[0].object.get("sessions").?.array.items[0].object.get("subject").?.string);
    const shop = back.array.items[0].object.get("sessions").?.array.items[1].object;
    try t.expectEqualStrings("npm run dev", shop.get("again").?.string);
    try t.expectEqual(@as(i64, NOW - 2 * HOUR), shop.get("lost_ms").?.integer);
    try t.expectEqualStrings("restart", shop.get("ended_by").?.string);
    try t.expect(shop.get("about") == null);
    try t.expectEqualStrings("silent", back.array.items[1].object.get("link").?.string);
}

test "every computer is asked: the entry point compiles" {
    _ = &run;
}
