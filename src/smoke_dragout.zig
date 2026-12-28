//! smoke-dragout: file-browser entries dragged out of sketerm, or copied
//! with Ctrl+C / Ctrl+X, arrive as FILES, on the REAL GUI and sketerm's
//! own compositor (CLAUDE.md "Headless GUI testing"; never X).
//!
//! The drag receiver is the `dnd-probe` verification window, a second
//! toplevel of the GUI. Its left zone reads a drop the way a foreign
//! application (Chromium/Electron, a GTK app) does: raw text/uri-list
//! bytes, which runs the drag's own content provider, the remote fetch
//! and GTK's serializer. Its right zone lists the gtypes sketerm's own
//! file-list targets list and records which one GTK picked. What the
//! probe cannot be is another process: the compositor does within-app
//! dnd only, so the bytes travel GDK's in-process pipe rather than a
//! wl_data_offer fd. Everything up to the pipe is the real path.
//!
//! The clipboard receiver IS another process: the rig itself asks the
//! GUI's selection for a MIME type over `wl_data_source.send`
//! (`appdrive.getClipboardMime`), the request a paste in Slack, Nautilus
//! or Dolphin makes.
//!
//! Drag stages: a local file (percent-encoded URI, CRLF, readable
//! content); the same drop on the sketerm zone gets specs and fetches
//! nothing; a remote file over a fake-ssh host (no fetch for the sketerm
//! zone, a staged copy with the original name and content for the
//! external one); a remote directory, recursively; a re-drag reusing the
//! finished copy; and an unreadable remote file failing the drop instead
//! of hanging it. A terminal pane is a receiver as well: what is dropped
//! there arrives at its bash or fish as the bytes of the name.
//! Clipboard stages: a local copy (CRLF URI list, GNOME
//! copied-files, path text); a remote copy fetched only when its URI
//! list is read; sketerm's own paste of it transferring host to host
//! without staging anything; a remote cut announced as a copy whose
//! original survives the external paste; and a remote file over the
//! clipboard cap offered as its path only.

const std = @import("std");
const rig = @import("smoke/guirig.zig");
const findbin = @import("web/findbin.zig");
const c = @import("c.zig").c;
const clock = @import("util/clock.zig");

const HOST = "rbox";
const LOCAL_NAME = "local note #1 é.txt";
const LOCAL_BODY = "local bytes\n";
const REMOTE_NAME = "remote report.txt";
const REMOTE_BODY = "remote bytes, fetched on demand\n";
const GONE_NAME = "unreadable.txt";
const CLIP_NAME = "clip remote.txt";
const CLIP_BODY = "copied on one host, pasted as a file\n";
const CUT_NAME = "cut me.txt";
const CUT_BODY = "a cut must not take this away\n";
const BIG_NAME = "big.bin";
const WEB_NAME = "web upload.txt";
const WEB_BODY = "remote bytes, dropped on a page\n";

/// The probe's window.
var probe_win: u32 = 0;
/// The folders with the files, here and on the host, and where the staged
/// copies of remote ones go.
var local: [:0]const u8 = "";
var remote: [:0]const u8 = "";
var staging: [:0]const u8 = "";

const PARTS = rig.Parts("dragout", &.{ .{ "DRAGS", dragPart }, .{ "COPIES", copyPart }, .{ "SHELLS", shellPart }, .{ "WEB", webPart }, .{ "EDITOR", editorPart } });
pub const SUITE = PARTS.suite;

pub fn main(init: std.process.Init.Minimal) !u8 {
    return rig.mainOf(init, PARTS);
}

// ── the receivers ─────────────────────────────────────────────────

const Drop = struct { state: []const u8 = "", mime: []const u8 = "", data: []const u8 = "", err: []const u8 = "" };
const Probe = struct { drops: u32 = 0, external: Drop = .{}, internal: Drop = .{}, fetches: u64 = 0 };
const Zone = enum { external, internal };

fn probe() !Probe {
    const r = rig.ask(struct { probe: Probe = .{} }, .{ .cmd = "dnd-probe" }) orelse return rig.fail("dnd-probe: {s}", .{rig.answer});
    return r.probe;
}

fn fetches() !u64 {
    return (try probe()).fetches;
}

/// The pane whose file view is dragged from.
var files_pane: u32 = 1;

/// Row geometry for the entry named `name` in that pane's current tab.
fn findRow(name: []const u8) !struct { x: f64, y: f64 } {
    const Listing = struct { listing: struct { frame: i64 = 0, rows: []const struct { path: []const u8, y: f64, label_x: f64 } = &.{} } = .{} };
    // A listing that was not laid out yet says nonsense: the place counts once it is the same a frame later.
    var before: struct { x: f64 = 0, y: f64 = 0, frame: i64 = std.math.maxInt(i64) } = .{};
    var wait = rig.within(15_000);
    while (wait.more()) {
        const l = rig.ask(Listing, .{ .cmd = "browser-rows", .pane = files_pane }) orelse continue;
        for (l.listing.rows) |r| if (std.mem.eql(u8, std.fs.path.basename(r.path), name)) {
            if (l.listing.frame > before.frame and r.label_x == before.x and r.y == before.y) return .{ .x = r.label_x + 20, .y = r.y };
            before = .{ .x = r.label_x, .y = r.y, .frame = l.listing.frame };
        };
    }
    return rig.fail("no row named '{s}' in the listing", .{name});
}

/// Point its file view at `spec` and let it list.
fn browse(comptime prefix: []const u8, folder: []const u8) !void {
    try rig.tell(.{ .cmd = "browser-here", .pane = files_pane, .data = try std.fmt.allocPrint(rig.arena, prefix ++ "{s}", .{folder}) });
    rig.settle();
}

/// Drag the row named `name` onto window `to` at the given fractions of its size.
fn dragRow(name: []const u8, to: u32, fx: f64, fy: f64) !void {
    const row = try findRow(name);
    const w = rig.app.winById(to) orelse return rig.fail("the window to drop on is gone", .{});
    try rig.app.dragDndBetween(rig.win, row.x, row.y, to, @as(f64, @floatFromInt(w.w)) * fx, @as(f64, @floatFromInt(w.h)) * fy, 1);
}

/// Drag the row named `name` onto a probe zone. @return what the probe then has.
fn dragTo(name: []const u8, zone: Zone) !Probe {
    try rig.tell(.{ .cmd = "dnd-probe", .data = "reset" });
    rig.say("dragging '{s}' onto the {s} zone", .{ name, @tagName(zone) });
    try dragRow(name, probe_win, if (zone == .external) 0.3 else 0.7, 0.6);
    var wait = rig.within(30_000);
    while (wait.more()) {
        const p = try probe();
        const state = if (zone == .external) p.external.state else p.internal.state;
        if (std.mem.eql(u8, state, "done") or std.mem.eql(u8, state, "failed")) return p;
    }
    return rig.fail("the {s} zone never finished reading the drop of {s}", .{ @tagName(zone), name });
}

/// What the external zone read of `name`.
fn dropped(name: []const u8) !Probe {
    const p = try dragTo(name, .external);
    if (!std.mem.eql(u8, p.external.state, "done")) return rig.fail("the drop of {s}: {s} ({s})", .{ name, p.external.state, p.external.err });
    return p;
}

/// The GUI's selection in `mime`, read as another client would.
fn clip(mime: []const u8) ![]const u8 {
    const got = rig.app.getClipboardMime(mime, 90_000) catch |err| return rig.fail("clipboard read of {s}: {s}", .{ mime, @errorName(err) });
    defer rig.allocator.free(got);
    return rig.arena.dupe(u8, got);
}

/// Select the row named `name`, press `chord`, and wait until the GUI's
/// selection reads as its path in `folder`.
fn copyRow(folder: []const u8, name: []const u8, chord: []const u8) !void {
    const text = try std.fmt.allocPrint(rig.arena, "{s}/{s}", .{ folder, name });
    for (0..2) |_| {
        const row = try findRow(name);
        try rig.app.click(rig.win, row.x, row.y, 1);
        rig.settle();
        rig.say("{s} on '{s}'", .{ chord, name });
        try rig.app.pressKey(rig.win, chord);
        var wait = rig.within(5_000);
        while (wait.more()) {
            const got = rig.app.getClipboardMime("text/plain;charset=utf-8", 5_000) catch continue;
            defer rig.allocator.free(got);
            if (std.mem.eql(u8, got, text)) return;
        }
    }
    return rig.fail("{s} on {s} never reached the clipboard", .{ chord, name });
}

// ── the files ─────────────────────────────────────────────────────

/// The one local path a single-URI uri-list names.
fn singlePath(data: []const u8) ![:0]const u8 {
    if (std.mem.endsWith(u8, data, "\r\n") and std.mem.indexOf(u8, data[0 .. data.len - 2], "\r\n") == null) {
        if (c.g_filename_from_uri(try rig.arena.dupeSentinel(u8, data[0 .. data.len - 2], 0), null, null)) |raw| {
            defer c.g_free(raw);
            return rig.arena.dupeSentinel(u8, std.mem.span(@as([*:0]const u8, @ptrCast(raw))), 0);
        }
    }
    return rig.fail("not exactly one CRLF-terminated file:// URI: {s}", .{data});
}

fn uriOf(file: [:0]const u8) ![]const u8 {
    const raw = c.g_filename_to_uri(file, null, null) orelse return rig.fail("no URI for {s}", .{file});
    defer c.g_free(raw);
    return rig.arena.dupe(u8, std.mem.span(@as([*:0]const u8, @ptrCast(raw))));
}

fn holds(file: [:0]const u8, want: []const u8) !void {
    const got = rig.read(file) orelse return rig.fail("{s} cannot be read", .{file});
    if (!std.mem.eql(u8, got, want)) return rig.fail("{s} holds \"{s}\", not \"{s}\"", .{ file, got, want });
}

/// `data` hands out the local file itself, percent-encoded.
fn inPlace(data: []const u8) !void {
    for ([_][]const u8{ "%20", "%23", "%C3%A9" }) |code| if (std.mem.indexOf(u8, data, code) == null) return rig.fail("the URI is not percent-encoded: {s}", .{data});
    const path = try singlePath(data);
    const want = try std.fmt.allocPrint(rig.arena, "{s}/{s}", .{ local, LOCAL_NAME });
    if (!std.mem.eql(u8, path, want)) return rig.fail("a local file must be handed out in place, got {s}", .{path});
    try holds(path, LOCAL_BODY);
}

/// `data` hands out a staged copy of the remote file `name`. @return its path.
fn staged(data: []const u8, name: []const u8) ![:0]const u8 {
    const path = try singlePath(data);
    if (!std.mem.startsWith(u8, path, try std.fmt.allocPrint(rig.arena, "{s}/drag-", .{staging}))) return rig.fail("the staged copy is not under the drag cache: {s}", .{path});
    if (!std.mem.eql(u8, std.fs.path.basename(path), name)) return rig.fail("the staged copy lost its name: {s}", .{path});
    return path;
}

/// A drop on sketerm's own zone gives it the quoted spec and fetches nothing.
fn droppedInside(comptime prefix: []const u8, folder: []const u8, name: []const u8) !void {
    const before = try fetches();
    const p = try dragTo(name, .internal);
    if (!std.mem.eql(u8, p.internal.mime, "SketermDragSpecs")) return rig.fail("sketerm's own targets got {s} instead of the specs flavor", .{p.internal.mime});
    const want = try std.fmt.allocPrint(rig.arena, "'" ++ prefix ++ "{s}/{s}'", .{ folder, name });
    if (!std.mem.eql(u8, p.internal.data, want)) return rig.fail("in-sketerm drop text {s}, want {s}", .{ p.internal.data, want });
    if (p.fetches != before) return rig.fail("a drop on a sketerm target fetched the file", .{});
}

/// Staging directories under the drag cache root.
fn stagingDirs() usize {
    const d = c.opendir(staging) orelse return 0;
    defer _ = c.closedir(d);
    var n: usize = 0;
    while (c.readdir(d)) |ent| n += @intFromBool(std.mem.startsWith(u8, std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.*.d_name)), 0), "drag-"));
    return n;
}

fn fetchedSoFar(want: u64, what: []const u8) !void {
    const n = try fetches();
    if (n != want) return rig.fail("{s}: {d} fetches so far, wanted {d}", .{ what, n, want });
}

// ── stages ────────────────────────────────────────────────────────

fn drags() !void {
    try browse("", local);
    const own = try dropped(LOCAL_NAME);
    rig.say("local external drop read {s}: {s}", .{ own.external.mime, std.mem.trimEnd(u8, own.external.data, "\r\n") });
    try inPlace(own.external.data);
    if (own.fetches != 0) return rig.fail("a local drag started {d} fetches", .{own.fetches});
    rig.say("PASS a local file leaves as its own percent-encoded file:// URI", .{});
    try droppedInside("", local, LOCAL_NAME);
    rig.say("PASS a sketerm target still gets the quoted spec", .{});

    try browse(HOST ++ ":", remote);
    try droppedInside(HOST ++ ":", remote, REMOTE_NAME);
    rig.say("PASS a remote drop on a sketerm target fetches nothing", .{});
    const first = try dropped(REMOTE_NAME);
    rig.say("remote external drop read {s}: {s}", .{ first.external.mime, std.mem.trimEnd(u8, first.external.data, "\r\n") });
    const copy = try staged(first.external.data, REMOTE_NAME);
    try holds(copy, REMOTE_BODY);
    if (first.fetches != 1) return rig.fail("expected exactly one fetch, saw {d}", .{first.fetches});
    rig.say("PASS a remote file is fetched on request and leaves as a staged file:// URI", .{});
    const second = try dropped(REMOTE_NAME);
    if (!std.mem.eql(u8, try singlePath(second.external.data), copy)) return rig.fail("the unchanged file was fetched again: {s}", .{second.external.data});
    if (second.fetches != 1) return rig.fail("the re-drag started a fetch ({d} total)", .{second.fetches});
    rig.say("PASS a re-drag of the unchanged file reuses the staged copy", .{});

    const tree = try staged((try dropped("rdir")).external.data, "rdir");
    try holds(try std.fmt.allocPrintSentinel(rig.arena, "{s}/a.txt", .{tree}, 0), "aaa\n");
    try holds(try std.fmt.allocPrintSentinel(rig.arena, "{s}/sub/b.txt", .{tree}, 0), "bbb\n");
    rig.say("PASS a remote directory is staged whole, nested files included", .{});

    // Unreadable on the host: listed, but its copy fails
    // (permanently, so no automatic retry stretches the wait).
    const none = try dragTo(GONE_NAME, .external);
    // DnD has no error channel: a provider that fails its write
    // closes the pipe, and every receiver reads an empty offer.
    if (std.mem.eql(u8, none.external.state, "done") and none.external.data.len != 0)
        return rig.fail("an unreadable remote file was handed out anyway: {s}", .{none.external.data});
    if (none.fetches != 3) return rig.fail("expected the unreadable file's fetch to be the third, saw {d}", .{none.fetches});
    rig.say("PASS a failed fetch ends the drop empty ({s}{s})", .{ none.external.state, none.external.err });
}

fn copies() !void {
    // "local:" -- a bare path would stay on the tab's current host, rbox.
    try browse("local:", local);
    try copyRow(local, LOCAL_NAME, "ctrl+c");
    const own = try clip("text/uri-list");
    rig.say("local copy text/uri-list: {s}", .{std.mem.trimEnd(u8, own, "\r\n")});
    try inPlace(own);
    try gnomeHas(own);
    try fetchedSoFar(0, "a local copy");
    rig.say("PASS a local copy pastes elsewhere as its own file (CRLF URI list, GNOME, KDE)", .{});

    try browse(HOST ++ ":", remote);
    try copyRow(remote, CLIP_NAME, "ctrl+c");
    // Copying, and reading the path text, fetch nothing.
    rig.pump(300);
    rig.settle();
    try fetchedSoFar(0, "copying a remote file, before anyone asked for files");
    const uris = try clip("text/uri-list");
    rig.say("remote copy text/uri-list: {s}", .{std.mem.trimEnd(u8, uris, "\r\n")});
    try holds(try staged(uris, CLIP_NAME), CLIP_BODY);
    try fetchedSoFar(1, "the first read of the copy");
    // A second reader (GNOME's type) gets the same staged file.
    try gnomeHas(uris);
    try fetchedSoFar(1, "a second read of the same copy");
    rig.say("PASS a remote copy is fetched when a receiver reads files, once", .{});

    try browse("local:", local);
    const before = stagingDirs();
    const row = try findRow(LOCAL_NAME);
    try rig.app.click(rig.win, row.x, row.y, 1);
    rig.settle();
    try rig.app.pressKey(rig.win, "ctrl+v");
    const pasted = rig.path("files/" ++ CLIP_NAME, .{});
    var wait = rig.within(15_000);
    while (wait.more()) {
        if (std.mem.eql(u8, rig.read(pasted) orelse "", CLIP_BODY)) break;
    } else return rig.fail("sketerm's own paste never produced {s}", .{pasted});
    try fetchedSoFar(1, "sketerm's own paste");
    if (stagingDirs() != before) return rig.fail("sketerm's own paste created a staging directory", .{});
    rig.say("PASS sketerm's own paste transfers host to host and stages nothing", .{});

    try browse(HOST ++ ":", remote);
    try copyRow(remote, CUT_NAME, "ctrl+x");
    const gnome = try clip("x-special/gnome-copied-files");
    rig.say("remote cut x-special/gnome-copied-files: {s}", .{gnome});
    const cut = try clip("text/uri-list");
    try gnomeHas(cut);
    const taken = try singlePath(cut);
    try holds(taken, CUT_BODY);
    // What a file manager does with a cut: take the file it was given.
    if (c.unlink(taken) != 0) return rig.fail("removing the staged copy as a mover would", .{});
    rig.pump(500);
    try fetchedSoFar(2, "the cut");

    try copyRow(remote, BIG_NAME, "ctrl+c");
    for ([_][]const u8{ "text/uri-list", "x-special/gnome-copied-files" }) |mime| {
        const got = try clip(mime);
        if (got.len != 0) return rig.fail("a copy over the cap offered {s}: {s}", .{ mime, got });
    }
    rig.pump(300);
    rig.settle();
    try fetchedSoFar(2, "a copy over the cap");
    rig.say("PASS a remote copy over the cap reaches other apps as its path only", .{});
    try holds(rig.path("rfiles/" ++ CUT_NAME, .{}), CUT_BODY);
    rig.say("PASS a remote cut pasted elsewhere hands over a copy and keeps the original", .{});
}

/// GNOME's type and KDE's flag announce the same files, as a copy.
fn gnomeHas(uris: []const u8) !void {
    const gnome = try clip("x-special/gnome-copied-files");
    const want = try std.fmt.allocPrint(rig.arena, "copy\n{s}", .{std.mem.trimEnd(u8, uris, "\r\n")});
    if (!std.mem.eql(u8, gnome, want)) return rig.fail("GNOME copied-files {s}, want {s}", .{ gnome, want });
    const kde = try clip("application/x-kde-cutselection");
    if (!std.mem.eql(u8, kde, "0")) return rig.fail("a copy announced KDE cut flag {s}", .{kde});
}

/// A page whose LEFT half is a drop zone recording every dropped file's
/// name and content in the title; its right half handles nothing, so a
/// drop there is the engine's own (a browser opens the file).
const DROP_PAGE =
    \\<!doctype html><html><head><meta charset="utf-8"><title>ready</title>
    \\<style>html,body{margin:0;height:100%}#z{position:fixed;left:0;top:0;width:50%;height:100%;background:#cfc}</style>
    \\</head><body><div id="z">drop here</div><script>
    \\const z = document.getElementById('z'); let n = 0;
    \\z.addEventListener('dragover', e => e.preventDefault());
    \\z.addEventListener('drop', async e => {
    \\  e.preventDefault(); n++;
    \\  const out = [];
    \\  for (const f of e.dataTransfer.files) out.push(f.name + '=' + (await f.text()).trim());
    \\  document.title = 'drop' + n + ':' + out.join('|');
    \\});
    \\</script></body></html>
    \\
;

const View = struct { pane: u32 = 0, url: []const u8 = "", title: []const u8 = "" };

fn webView(pane: u32) ?View {
    const r = rig.ask(struct { views: []const View = &.{} }, .{ .cmd = "web-list" }) orelse return null;
    for (r.views) |v| if (v.pane == pane) return v;
    return null;
}

/// Drop `name` on the page's own zone: its title then has the file's name and content.
fn droppedOnPage(pane: u32, window: u32, name: []const u8, body: []const u8) !void {
    const before = if (webView(pane)) |v| v.title else "";
    rig.say("dragging '{s}' onto the web page's drop zone", .{name});
    try dragRow(name, window, 0.25, 0.6);
    const want = try std.fmt.allocPrint(rig.arena, ":{s}={s}", .{ name, std.mem.trimEnd(u8, body, "\n") });
    var last: []const u8 = "";
    var wait = rig.within(30_000);
    while (wait.more()) {
        last = (webView(pane) orelse continue).title;
        if (!std.mem.eql(u8, last, before) and std.mem.endsWith(u8, last, want)) return;
    }
    return rig.fail("the page never received {s}: its title is \"{s}\"", .{ name, last });
}

/// Files from the file browser dropped on a web page: the page's own
/// drop handler receives them as DOM files (a remote one fetched at the
/// drop, a local one in place), and a drop the page does not handle
/// opens the file as a browser does.
fn webPage() !void {
    const page = try rig.file("drop page.html", DROP_PAGE);
    const opened = rig.ask(struct { pane: u32 = 0 }, .{ .cmd = "web-open", .target = "window", .data = try uriOf(page) }) orelse return rig.fail("web-open: {s}", .{rig.answer});
    const pane = opened.pane;
    var wait = rig.within(20_000);
    const window = while (wait.more()) {
        if (rig.newWindow(probe_win)) |w| break w;
    } else return rig.fail("the web window never appeared", .{});
    try rig.app.resizeWindow(window, 900, 700);
    wait = rig.within(30_000);
    while (wait.more()) {
        if (webView(pane)) |v| if (std.mem.eql(u8, v.title, "ready")) break;
    } else return rig.fail("the drop page never loaded", .{});
    rig.settle();
    rig.say("drop page is up in window {d} (pane {d})", .{ window, pane });

    // A remote file: fetched once, at the drop, and read by the page.
    try browse(HOST ++ ":", remote);
    const before = try fetches();
    try droppedOnPage(pane, window, WEB_NAME, WEB_BODY);
    try fetchedSoFar(before + 1, "a remote file dropped on a page");
    rig.say("PASS a remote file dropped on a page's drop zone arrives as a DOM file, fetched at the drop", .{});
    // A local file, in place.
    try browse("local:", local);
    try droppedOnPage(pane, window, LOCAL_NAME, LOCAL_BODY);
    try fetchedSoFar(before + 1, "a local file dropped on a page");
    rig.say("PASS a local file dropped on a page's drop zone arrives as a DOM file", .{});
    // Where the page handles nothing, the engine opens the file.
    rig.say("dragging '{s}' onto the rest of the page", .{LOCAL_NAME});
    try dragRow(LOCAL_NAME, window, 0.75, 0.6);
    const uri = try uriOf(rig.path("files/" ++ LOCAL_NAME, .{}));
    wait = rig.within(15_000);
    while (wait.more()) {
        if (webView(pane)) |v| if (std.mem.indexOf(u8, v.url, uri) != null) break;
    } else return rig.fail("a drop the page ignored did not open the file", .{});
    rig.say("PASS a drop the page does not handle opens the file, as a browser does", .{});
}

/// The pane with the editor.
var editor: u32 = 0;

/// The documents open in the editor, as names joined by '|' (untitled
/// tabs left out).
fn editorTabs() ![]const u8 {
    const r = rig.ask(struct { tabs: []const ?[]const u8 = &.{} }, .{ .cmd = "editor-tabs", .pane = editor }) orelse return rig.fail("editor-tabs: {s}", .{rig.answer});
    var names: std.ArrayList([]const u8) = .empty;
    for (r.tabs) |t| if (t) |spec| try names.append(rig.arena, std.fs.path.basename(spec));
    return std.mem.join(rig.arena, "|", names.items);
}

/// Drag the probe's source strip, offering `paths` as a foreign file manager
/// does (a GdkFileList and nothing else), onto the main window, `fx` of its width from the left.
fn dropForeign(paths: []const []const u8, fx: f64) !void {
    try rig.tell(.{ .cmd = "dnd-probe", .data = try std.mem.concat(rig.arena, u8, &.{ "source:", try std.mem.join(rig.arena, "\n", paths) }) });
    const from = rig.app.winById(probe_win) orelse return rig.fail("the probe window is gone", .{});
    const to = rig.app.winById(rig.win) orelse return rig.fail("the main window is gone", .{});
    const w: f64 = @floatFromInt(to.w);
    const h: f64 = @floatFromInt(to.h);
    try rig.app.dragDndBetween(probe_win, @as(f64, @floatFromInt(from.w)) * 0.5, @as(f64, @floatFromInt(from.h)) - 25, rig.win, w * fx, h * 0.6, 1);
}

/// A file list from another application dropped on an editor opens its
/// files as tabs in drop order and skips the folder, the folder check
/// running as an async type query.
fn onEditor() !void {
    _ = try rig.folder("edrop/a folder");
    // Drop order deliberately not alphabetical; the folder sits between.
    const paths = [_][]const u8{ try rig.file("edrop/second.txt", "text\n"), rig.path("edrop/a folder", .{}), try rig.file("edrop/first.txt", "text\n") };
    const opened = rig.ask(struct { created: struct { pane: u32 = 0 } = .{} }, .{ .cmd = "new-editor-tab", .pane = 1 }) orelse return rig.fail("new-editor-tab: {s}", .{rig.answer});
    editor = opened.created.pane;
    rig.settle();
    var got: []const u8 = "";
    for ([_][]const u8{ "", " (again: nothing opened)" }) |again| {
        rig.say("dragging a foreign file list onto the editor (pane {d}){s}", .{ editor, again });
        try dropForeign(&paths, 0.5);
        var wait = rig.within(5_000);
        while (wait.more()) {
            got = try editorTabs();
            if (std.mem.eql(u8, got, "second.txt|first.txt")) return rig.say("PASS a foreign file list opens in the editor in drop order, its folder skipped", .{});
            if (got.len > 0 and !std.mem.eql(u8, got, "second.txt")) return rig.fail("the editor opened {s}", .{got});
        }
        if (got.len > 0) break;
    }
    return rig.fail("the dropped files never opened: {s}", .{got});
}

/// A dropped file whose type query HANGS (a path on the GUI's FUSE mount
/// of the fake host while that host's daemon is stopped) must not freeze
/// the GUI: its control socket keeps answering promptly the whole time,
/// and the file opens once the host answers again.
fn hung(host: c.pid_t) !void {
    // A look at the host mounts it.
    try rig.tell(.{ .cmd = "browser-here", .pane = files_pane, .data = HOST ++ ":" ++ "/" });
    const mount = rig.path("sketerm/mnt/{d}/" ++ HOST, .{rig.pid});
    if (c.access("/dev/fuse", c.R_OK | c.W_OK) != 0) return rig.say("SKIP the hung-mount drop stage (no FUSE here)", .{});
    var up = rig.within(15_000);
    while (std.mem.indexOf(u8, rig.read("/proc/mounts") orelse "", mount) == null)
        if (!up.more()) return rig.fail("no mount of " ++ HOST ++ " at {s}", .{mount});
    try rig.tell(.{ .cmd = "focus", .pane = editor });
    rig.settle();
    // A file the kernel has never looked up, so the type query must ask
    // the mount (and so the stopped host) rather than a cached entry.
    const late = try rig.file("rfiles/hung.txt", "late\n");
    rig.say("stopping the " ++ HOST ++ " daemon (pid {d}) and dropping a file on its mount", .{host});
    if (c.kill(host, c.SIGSTOP) != 0) return rig.fail("SIGSTOP of the remote daemon", .{});
    defer _ = c.kill(host, c.SIGCONT);
    try dropForeign(&.{try std.mem.concat(rig.arena, u8, &.{ mount, late })}, 0.5);
    var worst: i64 = 0;
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < 4_000) {
        rig.pump(150);
        const asked = clock.nowMs();
        _ = try rig.tabs();
        worst = @max(worst, clock.nowMs() - asked);
    }
    const during = try editorTabs();
    _ = c.kill(host, c.SIGCONT);
    rig.say("slowest control round trip while the type query hung: {d} ms", .{worst});
    if (worst > 1_000) return rig.fail("the GUI stopped answering while a dropped file's type query hung", .{});
    if (std.mem.indexOf(u8, during, "hung.txt") != null) return rig.fail("the file opened before its type query could have answered", .{});
    var wait = rig.within(30_000);
    while (wait.more()) if (std.mem.indexOf(u8, try editorTabs(), "hung.txt") != null)
        return rig.say("PASS a drop whose type query hangs leaves the GUI responsive, and opens once it answers", .{});
    return rig.fail("the file never opened after the host came back", .{});
}

/// A name each shell reads something else into, and one that needs no quotes.
const ODD = "it's \\\\two $HOME! 5%\\";
const PLAIN = "plain.txt";

/// What stands in the terminal `pane`.
fn shown(pane: u32) []const u8 {
    return (rig.ask(struct { text: []const u8 = "" }, .{ .cmd = "get-text", .pane = pane }) orelse return "").text;
}

/// Files dropped on a local shell are typed as its own words, from another application's list and from a file view
/// beside it, and nothing is copied into its folder.
fn onTerminal(program: []const u8, args: []const u8) !void {
    const shell = std.fs.path.basename(program);
    const from = try rig.folder("tdrop");
    const plain = try rig.file("tdrop/" ++ PLAIN, "p\n");
    const odd = try rig.file("tdrop/" ++ ODD, "o\n");
    const here = try rig.folder(try std.mem.concat(rig.arena, u8, &.{ "in-", shell }));
    const got = try std.mem.concatWithSentinel(rig.arena, u8, &.{ here, "/got" }, 0);

    const made = rig.ask(struct { created: struct { pane: u32 = 0 } = .{} }, .{ .cmd = "new-tab", .cwd = here }) orelse return rig.fail("new-tab: {s}", .{rig.answer});
    const term = made.created.pane;
    try rig.tell(.{ .cmd = "send-text", .pane = term, .data = try std.mem.concat(rig.arena, u8, &.{ "exec ", program, args, "\n" }) });
    try rig.tell(.{ .cmd = "split", .pane = term });
    var wait = rig.within(10_000);
    files_pane = find: while (wait.more()) {
        for (try rig.tabs()) |tab| if (tab.selected) for (tab.panes) |p| if (p.id > term) break :find p.id;
    } else return rig.fail("the split never came", .{});
    try browse("", from);

    for ([_]struct { []const u8, []const u8 }{
        .{ "another application", try std.mem.concat(rig.arena, u8, &.{ plain, "\n", odd, "\n" }) },
        .{ "the file view", try std.mem.concat(rig.arena, u8, &.{ odd, "\n" }) },
    }, 0..) |case, i| {
        // The window hears a moment later which program runs in the pane, so the first look may be too early.
        var bytes: []const u8 = "";
        wait = rig.within(30_000);
        while (wait.more()) {
            _ = c.unlink(got);
            try rig.tell(.{ .cmd = "send-text", .pane = term, .data = "\x15printf '%s\\n' >got " });
            var look = rig.within(3_000);
            while (look.more()) if (std.mem.indexOf(u8, shown(term), ">got") != null) break;
            // fish may still add what it remembers of an earlier try.
            rig.settle();
            const before = shown(term);
            if (i == 0) try dropForeign(&.{ plain, odd }, 0.25) else try dragRow(ODD, rig.win, 0.25, 0.6);
            look = rig.within(3_000);
            while (look.more()) if (!std.mem.eql(u8, shown(term), before)) break;
            try rig.tell(.{ .cmd = "send-text", .pane = term, .data = "\n" });
            look = rig.within(3_000);
            while (look.more()) {
                bytes = rig.read(got) orelse "";
                if (std.mem.eql(u8, bytes, case[1])) break;
            }
            if (c.access(try std.mem.concatWithSentinel(rig.arena, u8, &.{ here, "/" ++ PLAIN }, 0), c.F_OK) == 0)
                return rig.fail("a file dropped on a local {s} was copied into its folder", .{shell});
            if (std.mem.eql(u8, bytes, case[1])) break;
        } else return rig.fail("dropped from {s} on {s}: \"{s}\"", .{ case[0], shell, bytes });
        rig.say("PASS dropped from {s} on {s}: every byte of the names, and no copy", .{ case[0], shell });
    }
    for ([_]u32{ files_pane, term }) |pane| try rig.tell(.{ .cmd = "close-pane", .pane = pane });
    files_pane = 1;
    _ = try rig.tabsReach(1);
}

/// The files here and on the host, the host's daemon, and the program with the probe's window beside it.
/// @return the pid of the host's daemon.
fn world() !c.pid_t {
    staging = rig.path("cache/sketerm/dnd", .{});
    local = try rig.folder("files");
    remote = try rig.folder("rfiles");
    _ = try rig.file("files/" ++ LOCAL_NAME, LOCAL_BODY);
    for ([_][2][]const u8{
        .{ REMOTE_NAME, REMOTE_BODY }, .{ GONE_NAME, "soon gone\n" }, .{ "rdir/a.txt", "aaa\n" }, .{ "rdir/sub/b.txt", "bbb\n" },
        .{ CLIP_NAME, CLIP_BODY },     .{ CUT_NAME, CUT_BODY },       .{ WEB_NAME, WEB_BODY },    .{ BIG_NAME, "" },
    }) |f| _ = try rig.file(try std.mem.concat(rig.arena, u8, &.{ "rfiles/", f[0] }), f[1]);
    // Sparse, just over the clipboard's fetch cap.
    if (c.truncate(rig.path("rfiles/" ++ BIG_NAME, .{}), 65 * 1024 * 1024) != 0) return rig.fail("growing the big file", .{});
    if (c.chmod(rig.path("rfiles/" ++ GONE_NAME, .{}), 0) != 0) return rig.fail("chmod the unreadable file", .{});

    const host = try rig.fakeHost(&.{});
    try rig.open("1600x1000");
    try rig.start(.{});
    try rig.resize(1000, 700);
    try rig.tell(.{ .cmd = "dnd-probe", .data = "reset" });
    var wait = rig.within(20_000);
    probe_win = while (wait.more()) {
        const w = rig.newWindow(rig.win) orelse continue;
        if (std.mem.eql(u8, rig.app.winById(w).?.title orelse "", "sketerm-dnd-probe")) break w;
    } else return rig.fail("the probe window never appeared", .{});
    rig.say("probe window {d} is up next to window {d}", .{ probe_win, rig.win });

    return host;
}

fn dragPart() !void {
    _ = try world();
    try drags();
    rig.say("PASS: dragged files reach other applications as files, local and remote", .{});
}

fn copyPart() !void {
    _ = try world();
    try copies();
    rig.say("PASS: copied files reach other applications as files, local and remote", .{});
}

fn shellPart() !void {
    _ = try world();
    for ([_][2][:0]const u8{ .{ "/usr/bin/bash", " --norc" }, .{ "/usr/bin/fish", " --no-config" } }) |shell|
        if (c.access(shell[0], c.X_OK) == 0) try onTerminal(shell[0], shell[1]) else rig.say("SKIP the drop on {s} (not installed)", .{shell[0]});
    rig.say("PASS: files dropped on a shell are typed as its own words", .{});
}

fn webPart() !void {
    // Authoritative: the program must run THIS tree's helper, never another.
    var web_buf: [4096]u8 = undefined;
    const web = c.realpath(findbin.CHECKOUT_BIN, &web_buf) orelse
        return rig.skip(findbin.CHECKOUT_BIN ++ " is not built: zig build web");
    _ = c.setenv("SKETERM_WEB_BIN", web, 1);
    _ = try world();
    try webPage();
    rig.say("PASS: a web page receives dropped files, local and remote", .{});
}

fn editorPart() !void {
    const host = try world();
    rig.stage = "editor drop";
    try onEditor();
    rig.stage = "hung drop";
    try hung(host);
    rig.say("PASS: files of another application open in the editor, also when their host hangs", .{});
}
