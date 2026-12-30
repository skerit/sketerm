//! The session names sketerm mints for a session nobody named, and the
//! tests that recognise one: the ONE home of their shapes. A minted name
//! is never taken for one somebody gave: no peer alias is made of it
//! (`daemon_peers.sessionNames`), and no window shows it as what the
//! session is called (`called`).

const std = @import("std");
const reflect = @import("../util/reflect.zig");
const ids = @import("../util/ids.zig");

/// Who mints a name, which fixes its prefix: `<prefix><pid>-<seq>`.
pub const Minter = enum {
    /// A GUI pane, or `sketerm mux` run without a name.
    shell,
    /// A `term_open` headless terminal.
    mcpterm,
    /// A `launch_app` headless app session.
    mcpapp,

    pub fn prefix(self: Minter) []const u8 {
        return switch (self) {
            .shell => "s",
            .mcpterm => "mcpterm-",
            .mcpapp => "mcpapp-",
        };
    }
};

/// The name `minter` gives the `seq`th session of process `pid`, into `buf`.
pub fn print(buf: []u8, minter: Minter, pid: i64, seq: u64) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, "{s}{d}-{d}", .{ minter.prefix(), pid, seq });
}

/// As `print`, allocated.
pub fn alloc(allocator: std.mem.Allocator, minter: Minter, pid: i64, seq: u64) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(allocator, "{s}{d}-{d}", .{ minter.prefix(), pid, seq });
}

/// Whether `name` has the shape some `Minter` gives.
pub fn isMinted(name: []const u8) bool {
    inline for (reflect.fields(Minter)) |f| {
        const p = @as(Minter, @enumFromInt(f.value)).prefix();
        if (std.mem.startsWith(u8, name, p) and pidSeq(name[p.len..])) return true;
    }
    return false;
}

/// Whether `name` is what sketerm calls the session of a sub-agent: its id
/// (`agent-claude-k3f9`, and `-server` for the one an API agent talks to).
/// The agent's own name, if it has one, is the session's title.
pub fn isAgentId(name: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, name, "agent-") orelse return false;
    const id = std.mem.cutSuffix(u8, rest, "-server") orelse rest;
    const dash = std.mem.lastIndexOfScalar(u8, id, '-') orelse return false;
    const tail = id[dash + 1 ..];
    if (dash == 0 or tail.len != AGENT_ID_CHARS) return false;
    for (tail) |ch| if (std.mem.indexOfScalar(u8, ids.ALPHABET, ch) == null) return false;
    return true;
}

/// Random characters of an agent's id (`ipc/agentindex.zig` mints them).
pub const AGENT_ID_CHARS = 4;

/// What is known of what a session is called; "" = nothing.
pub const Known = struct {
    /// The title a person gave its pane or tab, or its spawner gave it.
    title: []const u8 = "",
    /// Its name in the daemon, unique on its computer.
    name: []const u8 = "",
    /// What its user says its assistant works on.
    subject: []const u8 = "",
    /// What its program writes in the title bar.
    program: []const u8 = "",
};

/// Which of `Known` a session goes by.
pub const By = enum { title, name, subject, program };

/// The ONE order of what a session is called, for the tab, the title bar of
/// its pane, the window and "Computers and Sessions" alike: what somebody
/// chose comes first, and a name sketerm made up never counts. Null = none
/// of it is known.
pub fn called(k: Known) ?By {
    if (k.title.len > 0) return .title;
    if (k.name.len > 0 and !isMinted(k.name)) return .name;
    if (k.subject.len > 0) return .subject;
    if (k.program.len > 0) return .program;
    return null;
}

/// `<digits>-<digits>`.
fn pidSeq(rest: []const u8) bool {
    const dash = std.mem.indexOfScalar(u8, rest, '-') orelse return false;
    return allDigits(rest[0..dash]) and allDigits(rest[dash + 1 ..]);
}

fn allDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

const t = std.testing;

test "every minted shape is recognised; names a user gives are not" {
    var buf: [48]u8 = undefined;
    inline for (reflect.fields(Minter)) |f| {
        const m: Minter = @enumFromInt(f.value);
        try t.expect(isMinted(try print(&buf, m, 85382, 27)));
        const owned = try alloc(t.allocator, m, 7, 1);
        defer t.allocator.free(owned);
        try t.expect(isMinted(owned));
    }
    try t.expectEqualStrings("s85382-27", try print(&buf, .shell, 85382, 27));
    for ([_][]const u8{ "zenit", "Qq", "s85382", "s-1-2", "mcpterm-a-1", "agent-claude-k3f9", "build-2024", "s1-", "" }) |n| {
        try t.expect(!isMinted(n));
    }
}

test "an agent's session is known by its id; a name that only begins like one is not" {
    for ([_][]const u8{ "agent-claude-k3f9", "agent-opencode-0a1z", "agent-opencode-0a1z-server" }) |n| try t.expect(isAgentId(n));
    // `i`, `l`, `o` and `u` are in no id.
    for ([_][]const u8{ "agent-smith", "agent-claude-k3f", "agent-claude-tool", "agent--k3f9", "claude-k3f9", "agent-", "" }) |n| try t.expect(!isAgentId(n));
}

test "what a session is called: title, name, subject, program title; never a minted name" {
    const all: Known = .{ .title = "Shop", .name = "work", .subject = "Checkout", .program = "vim" };
    try t.expectEqual(By.title, called(all).?);
    try t.expectEqual(By.name, called(.{ .name = "work", .subject = "Checkout", .program = "vim" }).?);
    try t.expectEqual(By.subject, called(.{ .name = "s85382-27", .subject = "Checkout", .program = "vim" }).?);
    try t.expectEqual(By.program, called(.{ .name = "s85382-27", .program = "vim" }).?);
    try t.expect(called(.{ .name = "s85382-27" }) == null);
    try t.expect(called(.{}) == null);
}
