//! smoke-agents-gui: the sub-agent glance on the REAL GUI, on sketerm's
//! own Wayland compositor (CLAUDE.md "Headless GUI testing"; never X).
//!
//! The rig plays an MCP server: it registers a record with the
//! registry's own writer (`mcp_registry.Lease`, held flock and all)
//! whose `session`/`session_socket` name the GUI pane's session, and
//! asserts on pixels and OCR that
//!
//!   1. the titlebar appears on its own with "2 agents working";
//!   2. after one agent turns `needs_input` the chip shows the amber
//!      "1 needs input" pill and the tab badge turns amber;
//!   3. clicking the chip opens the popover listing both agent ids;
//!   4. removing the record hides the chip, the badge and the titlebar;
//!   5. (light theme only: it is not about colours) the user titles the
//!      pane through Set Pane Title…, a real `sketerm mcp` starts in the
//!      pane's shell, and `sketerm peer list` shows it at the address
//!      `p-<the session's origin id>` with an alias made of the pane's
//!      title and no subject; the subject the user sets is left alone when
//!      the pane is titled anew, and so is the alias; and the card behind
//!      "Names and Subject…" tells all of that and the assistant's note.
//!
//! The chip's and the popover's text must also READ: each word's glyphs
//! against the background behind them, at WCAG AA. There is one part
//! per `Theme` (libadwaita light, dark, and GTK's built-in dark theme that
//! `GTK_THEME` selects).
//!
//! Screenshots of every state land in zig-out/smoke-agents-gui-<theme>-*.png.

const std = @import("std");
const rig = @import("smoke/guirig.zig");
const bindir = @import("smoke/bindir.zig");
const c = @import("c.zig").c;
const appdrive = @import("ipc/appdrive.zig");
const env = @import("util/env.zig");
const glance = @import("ipc/agentglance.zig");
const mcp_registry = @import("ipc/mcp_registry.zig");
const mux_cli = @import("ipc/mux_cli.zig");
const mux_client = @import("mux/client.zig");
const ocr = @import("util/ocr.zig");
const peeraddr = @import("ipc/peeraddr.zig");
const pixels = @import("smoke/pixels.zig");
const png_util = @import("util/png.zig");

/// The default `title_active_bg` (config.zig): the bar's own colour.
const BAR_RGB = [3]u8{ 200, 0, 3 };
const AMBER = glance.swatch(.needs_input).bg;
const RING = glance.glyphOnChip(.working);

/// The colour setup the GUI runs under: libadwaita light or dark, or GTK's
/// built-in dark theme (`GTK_THEME` set, libadwaita's stylesheet off), which
/// painted the chip's white pill over with a dark button image.
const Theme = enum { light, dark, @"gtk-dark" };
var theme: Theme = .light;

const PARTS = rig.Parts("agents-gui", &.{ .{ "LIGHT", under(.light) }, .{ "DARK", under(.dark) }, .{ "GTK_DARK", under(.@"gtk-dark") } });
pub const SUITE = PARTS.suite;

pub fn main(init: std.process.Init.Minimal) !u8 {
    return rig.mainOf(init, PARTS);
}

fn under(comptime which: Theme) *const fn () anyerror!void {
    return struct {
        fn go() !void {
            theme = which;
            return run();
        }
    }.go;
}

fn shotOf(window: u32, comptime stem: []const u8) void {
    rig.shotOf(window, "{s}-" ++ stem, .{@tagName(theme)});
}

/// The least contrast a popover word's glyphs may have against the
/// background around them (WCAG AA for body text).
const MIN_TEXT_CONTRAST: f64 = 4.5;

fn linear(v: u8) f64 {
    const x = @as(f64, @floatFromInt(v)) / 255.0;
    return if (x <= 0.04045) x / 12.92 else std.math.pow(f64, (x + 0.055) / 1.055, 2.4);
}

fn luminance(px: []const u8, i: usize) f64 {
    return 0.2126 * linear(px[i]) + 0.7152 * linear(px[i + 1]) + 0.0722 * linear(px[i + 2]);
}

/// Inside one OCR word box: the background is its most common colour,
/// the glyph core its pixel least like it. @return their WCAG contrast.
fn boxContrast(shot: appdrive.App.RgbaShot, x0: u32, y0: u32, w: u32, h: u32) f64 {
    var counts: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer counts.deinit(rig.allocator);
    var y = y0;
    while (y < @min(y0 + h, shot.h)) : (y += 1) {
        var x = x0;
        while (x < @min(x0 + w, shot.w)) : (x += 1) {
            const i = (@as(usize, y) * shot.w + x) * 4;
            const key = @as(u32, shot.px[i]) << 16 | @as(u32, shot.px[i + 1]) << 8 | shot.px[i + 2];
            const gop = counts.getOrPut(rig.allocator, key) catch return 0;
            gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
        }
    }
    var bg: u32 = 0;
    var best: u32 = 0;
    var it = counts.iterator();
    while (it.next()) |e| if (e.value_ptr.* > best) {
        best = e.value_ptr.*;
        bg = e.key_ptr.*;
    };
    const bg_px = [4]u8{ @truncate(bg >> 16), @truncate(bg >> 8), @truncate(bg), 255 };
    const bg_l = luminance(&bg_px, 0);
    var most: f64 = 1;
    y = y0;
    while (y < @min(y0 + h, shot.h)) : (y += 1) {
        var x = x0;
        while (x < @min(x0 + w, shot.w)) : (x += 1) {
            const l = luminance(shot.px, (@as(usize, y) * shot.w + x) * 4);
            most = @max(most, (@max(l, bg_l) + 0.05) / (@min(l, bg_l) + 0.05));
        }
    }
    return most;
}

/// The words of `window` (or a part of it) that contain any of `words` have
/// glyphs that stand out from the background right behind them.
fn readable(what: []const u8, window: u32, region: ?appdrive.App.Region, words: []const []const u8) !void {
    const shot = try rig.app.snapshotRgba(window, region);
    defer rig.allocator.free(shot.px);
    const up: u32 = 3;
    const px = try png_util.upscaleRgba(rig.allocator, shot.px, shot.w, shot.h, up);
    defer rig.allocator.free(px);
    var res = try ocr.recognize(rig.allocator, px, shot.w * up, shot.h * up, .{ .psm = 11 });
    defer res.deinit(rig.allocator);
    var lowest: ?f64 = null;
    for (res.words) |word| for (words) |needle| if (containsIgnoreCase(word.text, needle)) {
        const ratio = boxContrast(shot, word.x / up, word.y / up, word.w / up + 1, word.h / up + 1);
        lowest = @min(lowest orelse ratio, ratio);
    };
    const ratio = lowest orelse return rig.fail("OCR found none of {s}'s words", .{what});
    rig.say("{s} text: lowest glyph contrast {d:.2}", .{ what, ratio });
    if (ratio < MIN_TEXT_CONTRAST) return rig.fail("{s}'s text is hard to read: contrast {d:.2} < {d:.1}", .{ what, ratio, MIN_TEXT_CONTRAST });
}

/// The pane titlebar's rows: where the bar colour fills most of a row.
fn barRows(shot: appdrive.App.RgbaShot) ?[2]u32 {
    var lo: ?u32 = null;
    var hi: u32 = 0;
    var y: u32 = 0;
    while (y < shot.h) : (y += 1) {
        var n: u32 = 0;
        var x: u32 = 0;
        while (x < shot.w) : (x += 1) {
            if (pixels.near(shot.px[(@as(usize, y) * shot.w + x) * 4 ..], BAR_RGB, 6)) n += 1;
        }
        if (n * 3 > shot.w) {
            if (lo == null) lo = y;
            hi = y + 1;
        }
    }
    return if (lo) |l| .{ l, hi } else null;
}

/// The text of `window` (or a part of it) has all of `wants`. Read at its own
/// size first, then enlarged (small UI fonts).
fn reads(what: []const u8, window: u32, region: ?appdrive.App.Region, wants: []const []const u8) !void {
    const shot = try rig.app.snapshotRgba(window, region);
    defer rig.allocator.free(shot.px);
    const large = try png_util.upscaleRgba(rig.allocator, shot.px, shot.w, shot.h, 3);
    defer rig.allocator.free(large);
    var text: []const u8 = "";
    for ([_][]const u8{ shot.px, large }, [_]u32{ 1, 3 }) |px, up| {
        var res = ocr.recognize(rig.allocator, px, shot.w * up, shot.h * up, .{ .psm = 11 }) catch continue;
        defer res.deinit(rig.allocator);
        text = try std.mem.concat(rig.arena, u8, &.{ text, "\n", res.text });
    }
    for (wants) |want| if (!containsIgnoreCase(text, want)) return rig.fail("{s} does not read \"{s}\" but: {s}", .{ what, want, text });
}

/// Case- and whitespace-insensitive: OCR of an 11px label routinely
/// drops the space between a number and its word ("2agents").
fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    var hb: [4096]u8 = undefined;
    var nb: [128]u8 = undefined;
    return std.ascii.findIgnoreCase(squeeze(&hb, hay), squeeze(&nb, needle)) != null;
}

fn squeeze(buf: []u8, s: []const u8) []const u8 {
    var n: usize = 0;
    for (s) |ch| {
        if (std.ascii.isWhitespace(ch)) continue;
        if (n == buf.len) break;
        buf[n] = ch;
        n += 1;
    }
    return buf[0..n];
}

const Session = std.meta.Elem(@FieldType(mux_cli.Welcome, "sessions"));

/// The GUI pane's session: the one live terminal session on the daemon.
fn paneSession() !Session {
    var wait = rig.within(10_000);
    while (wait.more()) {
        var conn = mux_client.Conn.connectProbed(rig.allocator, rig.mux_sock) catch continue;
        defer conn.deinit();
        conn.setNonBlocking();
        conn.sendFrame(.list, "") catch continue;
        const f = conn.recvExpectFor(&.{.welcome}, 5000) catch continue;
        defer f.deinit(rig.allocator);
        const all = std.json.parseFromSliceLeaky(mux_cli.Welcome, rig.arena, f.payload, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
        for (all.sessions) |s| if (!s.app and !s.exited) return s;
    }
    return rig.fail("the GUI pane's session never appeared on the daemon", .{});
}

/// The record this rig keeps as an MCP server.
var lease: mcp_registry.Lease = undefined;

fn publish(second_attention: []const u8, second_state: []const u8) !void {
    const agents = [_]mcp_registry.Agent{
        .{ .id = "claude-kilo", .app = "claude", .sessions = &.{"agent-claude-kilo"}, .location = "user", .attention = "working", .state = "working" },
        .{ .id = "claude-mike", .app = "claude", .sessions = &.{"agent-claude-mike"}, .location = "user", .attention = second_attention, .state = second_state },
    };
    try lease.publishAgents(&agents);
}

const Want = struct {
    bar: bool,
    amber_chip: bool = false,
    amber_tab: bool = false,
    ring: bool = false,
};

fn stateHolds(want: Want, shot: appdrive.App.RgbaShot) bool {
    const rows = barRows(shot);
    if ((rows != null) != want.bar) return false;
    const top: u32 = if (rows) |r| r[0] else shot.h / 6;
    // The tab strip is above the pane titlebar (or, with no bar, the
    // top sixth of the window).
    const tab_amber = pixels.hits(shot, AMBER, 6, .{ .y1 = top }).n > 20;
    if (tab_amber != want.amber_tab) return false;
    if (rows) |r| {
        const chip_amber = pixels.hits(shot, AMBER, 6, .{ .y0 = r[0], .y1 = r[1] }).n > 20;
        if (chip_amber != want.amber_chip) return false;
        if (want.ring and pixels.hits(shot, RING, 30, .{ .y0 = r[0], .y1 = r[1] }).n < 4) return false;
    }
    return true;
}

/// Wait until the window looks like `want`, and keep its picture.
/// @return the titlebar's rows.
fn looks(comptime stem: []const u8, comptime what: []const u8, want: Want) !?[2]u32 {
    var wait = rig.within(15_000);
    while (wait.more()) {
        const shot = rig.app.snapshotRgba(rig.win, null) catch continue;
        defer rig.allocator.free(shot.px);
        if (!stateHolds(want, shot)) continue;
        rig.settle();
        shotOf(rig.win, stem);
        return barRows(shot);
    }
    return rig.fail(what, .{});
}

fn barRegion(rows: [2]u32) appdrive.App.Region {
    return .{ .x = 0, .y = rows[0], .w = @intCast(rig.app.winById(rig.win).?.w), .h = rows[1] - rows[0] };
}

fn run() !void {
    rig.say("theme: {s}", .{@tagName(theme)});
    try rig.open("1100x700");
    // One terminal pane, titlebar hidden by default.
    _ = c.setenv("ADW_DEBUG_COLOR_SCHEME", if (theme == .light) "prefer-light" else "prefer-dark", 1);
    _ = env.unset("GTK_THEME");
    if (theme == .@"gtk-dark") _ = c.setenv("GTK_THEME", "Adwaita:dark", 1);
    try rig.start(.{});
    const session = try paneSession();
    rig.say("GUI up, pane session '{s}'", .{session.name});
    rig.settle();
    {
        const shot = try rig.app.snapshotRgba(rig.win, null);
        defer rig.allocator.free(shot.px);
        if (barRows(shot) != null) return rig.fail("the titlebar shows before any agent exists", .{});
    }
    shotOf(rig.win, "0-none");

    // ── 1. two agents working: the titlebar appears with the chip ─
    lease = try .acquire(rig.allocator, .{
        .mode = .isolated,
        .name = "agentsmoke",
        .mux_socket = rig.path("sketerm/mcp-agentsmoke/mux.sock", .{}),
        .session = session.name,
        .session_socket = rig.mux_sock,
    });
    var held = true;
    defer if (held) lease.deinit();
    try publish("working", "working");
    const bar = barRegion((try looks("1-working", "no titlebar with a working chip", .{ .bar = true, .ring = true })).?);
    try reads("the titlebar", rig.win, bar, &.{"2 agents working"});
    // The chip's own pill colours must survive the theme: GTK's
    // built-in theme once covered its white with a dark button image.
    try readable("the chip", rig.win, bar, &.{ "agents", "working" });
    rig.say("PASS 1: titlebar appeared with '2 agents working' -> zig-out/smoke-agents-gui-<theme>-1-working.png", .{});

    // ── 2. one needs input: amber pill on the chip and the tab ────
    try publish("needs_input", "waiting_user");
    const rows = (try looks("2-needs-input", "no amber chip pill + tab badge", .{ .bar = true, .ring = true, .amber_chip = true, .amber_tab = true })).?;
    try reads("the titlebar", rig.win, barRegion(rows), &.{ "needs input", "2 agents" });
    const pill = blk: {
        const shot = try rig.app.snapshotRgba(rig.win, null);
        defer rig.allocator.free(shot.px);
        break :blk pixels.hits(shot, AMBER, 6, .{ .y0 = rows[0], .y1 = rows[1] });
    };
    rig.say("PASS 2: amber '1 needs input' pill and amber tab badge -> zig-out/smoke-agents-gui-<theme>-2-needs-input.png", .{});

    // ── 3. click the chip: the popover lists both agents ──────────
    // Left of the amber pill is the chip's own label.
    try rig.app.click(rig.win, @floatFromInt(if (pill.x0 > 30) pill.x0 - 30 else pill.x0), @floatFromInt((pill.y0 + pill.y1) / 2), 1);
    const popover = try rig.popup("the chip's popover");
    shotOf(popover, "3-popover");
    // Readable in every theme, not merely present for OCR.
    try readable("the popover", popover, null, &.{ "Agents", "claude-kilo", "claude-mike" });
    try reads("the popover", popover, null, &.{ "claude-kilo", "claude-mike" });
    rig.say("PASS 3: the chip's popover lists claude-kilo and claude-mike -> zig-out/smoke-agents-gui-<theme>-3-popover.png", .{});
    try rig.app.pressKey(rig.win, "Escape");
    try rig.noPopup();

    // ── 4. the record goes: chip, badge and titlebar go too ───────
    lease.deinit();
    held = false;
    _ = try looks("4-gone", "titlebar or badge still shown after the record left", .{ .bar = false });
    rig.say("PASS 4: record removed, chip + badge + titlebar hidden -> zig-out/smoke-agents-gui-<theme>-4-gone.png", .{});

    // ── 5. the peer in the pane: its address, alias and subject ──
    if (theme == .light) try peerInPane(session);
    rig.say("all stages passed", .{});
}

const PEER_TITLE = "Zenit work";
const PEER_ALIAS = "zenit-work";
const PEER_RETITLE = "Renamed pane";

/// The user's path: the pane menu's "Set Pane Title…" (dispatched by its
/// action name), the title typed into its popover, Enter. The action
/// names the pane by its session: on this compositor no pane holds GTK
/// focus once the previous popover has closed, so a focus-derived
/// dispatch would find none.
fn setPaneTitle(session: []const u8, title: []const u8) !void {
    // Any earlier popover must be gone first, or it reads as this one.
    try rig.noPopup();
    // The seat keyboard went to the last popover; hand it back to the
    // toplevel as a compositor would.
    try rig.app.focusWindow(rig.win);
    rig.settle();
    try rig.tell(.{ .cmd = "action", .data = "set_pane_title", .session = session });
    const popover = try rig.popup("Set Pane Title…");
    try rig.app.typeText(popover, title);
    rig.settle();
    try rig.app.pressKey(popover, "Enter");
    var wait = rig.within(10_000);
    var now: []const u8 = "";
    while (wait.more()) {
        now = (rig.app.winById(rig.win) orelse break).title orelse "";
        if (std.mem.indexOf(u8, now, title) != null) return rig.say("window title now '{s}'", .{now});
    }
    return rig.fail("the pane never showed the title typed into Set Pane Title…: '{s}'", .{now});
}

/// What `sketerm <args>` prints.
fn sketerm(comptime fmt: []const u8, args: anytype) ![]const u8 {
    const f = c.popen(try std.fmt.allocPrintSentinel(rig.arena, "'{s}' " ++ fmt, .{bindir.path(.sketerm)} ++ args, 0), "r") orelse return rig.fail("cannot run sketerm", .{});
    defer _ = c.pclose(f);
    const buf = try rig.arena.alloc(u8, 64 * 1024);
    return buf[0..c.fread(buf.ptr, 1, buf.len, f)];
}

/// What `sketerm peer list --json` shows of a live peer; "" = none.
const Shown = struct { address: []const u8, live: bool = false, alias: []const u8 = "", subject: []const u8 = "" };

/// The live peer `address`; null while no such one is listed.
fn listed(address: []const u8) !?Shown {
    const List = struct { peers: []const Shown = &.{} };
    const list = std.json.parseFromSliceLeaky(List, rig.arena, try sketerm("peer list --json", .{}), .{ .ignore_unknown_fields = true }) catch return null;
    for (list.peers) |peer| if (peer.live and std.mem.eql(u8, peer.address, address)) return peer;
    return null;
}

fn isShown(s: Shown, alias: []const u8, subject: []const u8) bool {
    return std.mem.eql(u8, s.alias, alias) and std.mem.eql(u8, s.subject, subject);
}

/// Wait until the peer at `address` has `alias` and `subject`.
fn becomes(address: []const u8, alias: []const u8, subject: []const u8) !void {
    var wait = rig.within(10_000);
    var last: Shown = .{ .address = "", .alias = "(no such peer)" };
    while (wait.more()) {
        last = (try listed(address)) orelse continue;
        if (isShown(last, alias, subject)) return;
    }
    return rig.fail("the peer at the pane's address {s} is '{s}' about '{s}', not '{s}' about '{s}'", .{ address, last.alias, last.subject, alias, subject });
}

/// After time enough to change them, both are as they were.
fn stays(address: []const u8, alias: []const u8, subject: []const u8, after: []const u8) !void {
    rig.pump(2_000);
    const now = (try listed(address)) orelse return rig.fail("the pane's peer left after {s}", .{after});
    if (!isShown(now, alias, subject)) return rig.fail("after {s} the peer is '{s}' about '{s}'", .{ after, now.alias, now.subject });
}

fn peerInPane(session: Session) !void {
    var name_buf: [peeraddr.PANE_NAME_LEN]u8 = undefined;
    const address = peeraddr.paneName(&name_buf, session.origin_id) orelse return rig.fail("the pane session reports no valid origin id", .{});

    // 5a. the user titles the pane BEFORE any peer runs in it. A real MCP
    // server then starts in the pane's shell (its stdin held open by sleep),
    // so it inherits the session's origin id and runs in its process tree.
    try setPaneTitle(session.name, PEER_TITLE);
    try rig.tell(.{ .cmd = "send-text", .data = try std.fmt.allocPrint(rig.arena, "sleep 300 | '{s}' mcp --shared --no-record >/dev/null 2>&1\r", .{bindir.path(.sketerm)}) });
    try becomes(address, PEER_ALIAS, "");
    rig.say("PASS 5a: the pane's peer is {s}, '{s}', and its title is no subject", .{ address, PEER_ALIAS });

    // 5b. what the user says it is about stays when the pane is titled anew.
    _ = try sketerm("peer subject --name {s} 'template links'", .{address});
    try becomes(address, PEER_ALIAS, "template links");
    try setPaneTitle(session.name, PEER_RETITLE);
    try stays(address, PEER_ALIAS, "template links", "re-titling the pane");
    rig.say("PASS 5b: re-titled to '{s}', the alias and the subject stayed", .{PEER_RETITLE});

    // 5c. the card with the session's names tells all of it, the note too.
    _ = try sketerm("peer note --name {s} 'landing M015'", .{address});
    try rig.noPopup();
    try rig.tell(.{ .cmd = "action", .data = "session_names", .session = session.name });
    const card = try rig.popup("Names and Subject…");
    try cardReads("template links");
    rig.settle();
    rig.shotOf(card, "names", .{});
    // Its title has the keyboard, and the subject comes after it.
    try rig.app.pressKey(card, "Tab");
    try rig.app.pressKey(card, "ctrl+a");
    try rig.app.typeText(card, "the shop front");
    rig.settle();
    try rig.app.pressKey(card, "Return");
    try cardReads("the shop front");
    try becomes(address, PEER_ALIAS, "the shop front");
    try rig.app.pressKey(card, "Escape");
    try rig.noPopup();
    rig.say("PASS 5c: the card tells alias, subject and note, and the subject was changed there", .{});
    try rig.tell(.{ .cmd = "send-keys", .data = "ctrl+c" });
}

fn cardReads(subject: []const u8) !void {
    const Card = struct { title: []const u8 = "", subject: ?[]const u8 = null, alias: []const u8 = "", note: []const u8 = "" };
    var wait = rig.within(15_000);
    while (wait.more()) {
        const now = (rig.ask(struct { card: ?Card = null }, .{ .cmd = "names-card" }) orelse continue).card orelse continue;
        if (std.mem.eql(u8, now.title, PEER_RETITLE) and std.mem.eql(u8, now.alias, PEER_ALIAS) and std.mem.eql(u8, now.subject orelse "", subject) and
            std.mem.startsWith(u8, now.note, "landing M015 (")) return;
    }
    return rig.fail("the card is not as it should be: {s}", .{rig.answer});
}
