//! A daemon from before 23 December 2026 lists its sessions without the
//! assistants in them. The daemon of this computer may know them all the
//! same: assistants of linked computers are each other's peers. This puts the
//! two together.
//!
//! GTK-free, so it lives in both test roots.

const std = @import("std");
const mux_cli = @import("../ipc/mux_cli.zig");
const peer_cli = @import("../ipc/peer_cli.zig");
const peeraddr = @import("../ipc/peeraddr.zig");
const peermail = @import("../mux/peermail.zig");

/// Whether `w` comes from a daemon that does not tell of the assistants in
/// its sessions.
pub fn wants(w: *const mux_cli.Welcome) bool {
    return w.machine == null;
}

/// Put those of `peers` that run in the sessions of `w` into its list, when it
/// `wants` that. Their texts are borrowed: fill it in again before `peers` goes.
/// @return what `peers` call that computer; "" = not known.
pub fn fill(w: *mux_cli.Welcome, peers: []const peermail.PeerInfo) []const u8 {
    if (!wants(w)) return "";
    var called: []const u8 = "";
    for (w.sessions) |*s| {
        s.assistant = null;
        const p = peerIn(s.origin_id, peers) orelse continue;
        if (std.mem.eql(u8, p.app, peer_cli.APP_DEFAULT)) continue;
        s.assistant = assistantOf(p);
        if (peeraddr.Address.parse(p.address)) |address| called = address.host orelse "" else |_| {}
    }
    return called;
}

/// The peer that registered from the session `origin_id`; null too when that
/// cannot be told.
fn peerIn(origin_id: []const u8, peers: []const peermail.PeerInfo) ?*const peermail.PeerInfo {
    var buf: [peeraddr.PANE_NAME_LEN]u8 = undefined;
    const name = peeraddr.paneName(&buf, origin_id) orelse return null;
    var found: ?*const peermail.PeerInfo = null;
    for (peers) |*p| {
        const address = peeraddr.Address.parse(p.address) catch continue;
        if (!std.mem.eql(u8, address.name, name)) continue;
        if (found != null) return null;
        found = p;
    }
    return found;
}

fn assistantOf(p: *const peermail.PeerInfo) mux_cli.SessionAssistant {
    const linked = p.link == null or p.link.? == .up;
    const now = linked and p.live;
    return .{
        // One that left its session is only what was worked on there.
        .app = if (linked and !p.live and !p.no_mcp) "" else p.app,
        // What was heard before the link broke may be over by now.
        .state = @tagName(if (now) p.state else .unknown),
        .alias = p.alias,
        .subject = p.subject,
        .note = if (now) p.note else "",
        .model = p.model,
    };
}

const t = std.testing;

const ID = "c6e3c1b5000000000000000000000001";
const OTHER = "0a0b0c0d000000000000000000000002";

test "an older daemon's sessions get the assistants its peer link tells of" {
    var sessions = [_]mux_cli.SessionInfo{ .{ .name = "s1-1", .origin_id = ID }, .{ .name = "s1-2", .origin_id = OTHER }, .{ .name = "s1-3" } };
    var older: mux_cli.Welcome = .{ .sessions = &sessions };
    var peers = [_]peermail.PeerInfo{
        .{ .address = "p-c6e3c1b6", .app = "claude-code", .live = true, .subject = "Here" },
        .{ .address = "attic/p-c6e3c1b5", .app = "claude-code", .live = true, .state = .waiting_user, .link = .up, .subject = "Blog", .alias = "blog", .note = "tests" },
        .{ .address = "attic/p-0a0b0c0d", .app = peer_cli.APP_DEFAULT, .live = true, .link = .up },
    };
    try t.expectEqualStrings("attic", fill(&older, &peers));
    const blog = sessions[0].assistant.?;
    try t.expectEqualStrings("claude-code", blog.app);
    try t.expectEqualStrings("waiting_user", blog.state);
    try t.expectEqualStrings("Blog", blog.subject);
    try t.expectEqualStrings("tests", blog.note);
    // A program that only reads mail is none.
    try t.expect(sessions[1].assistant == null);

    // The link broke: what it does now is not known.
    peers[1].link = .down;
    _ = fill(&older, &peers);
    try t.expectEqualStrings("claude-code", sessions[0].assistant.?.app);
    try t.expectEqualStrings("unknown", sessions[0].assistant.?.state);
    try t.expectEqualStrings("", sessions[0].assistant.?.note);
    // It left its session, which is still about the same.
    peers[1].link = .up;
    peers[1].live = false;
    peers[1].state = .gone;
    _ = fill(&older, &peers);
    try t.expectEqualStrings("", sessions[0].assistant.?.app);
    try t.expectEqualStrings("Blog", sessions[0].assistant.?.subject);
    // Two of one address: neither is believed.
    peers[0].address = "lab/p-c6e3c1b5";
    try t.expectEqualStrings("", fill(&older, &peers));
    try t.expect(sessions[0].assistant == null);
}

test "a daemon that tells of its assistants itself is believed" {
    var sessions = [_]mux_cli.SessionInfo{ .{ .name = "s1-1", .origin_id = ID }, .{ .name = "s1-2", .origin_id = OTHER, .assistant = .{ .app = "claude", .subject = "Its own" } } };
    var current: mux_cli.Welcome = .{ .sessions = &sessions, .machine = .{} };
    const peers = [_]peermail.PeerInfo{ .{ .address = "attic/p-c6e3c1b5", .subject = "Blog" }, .{ .address = "attic/p-0a0b0c0d", .subject = "Old" } };
    try t.expectEqualStrings("", fill(&current, &peers));
    try t.expect(sessions[0].assistant == null);
    try t.expectEqualStrings("Its own", sessions[1].assistant.?.subject);
}
