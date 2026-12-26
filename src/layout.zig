//! Layout — save/restore window topology + per-pane cwd/command.
//!
//! Schema v2: tabs each carry a Tree (pane | split), recursive. v1
//! was never released, so v2 is the oldest shape on disk; later
//! fields are all optional so older v2 files keep parsing.

const std = @import("std");
const c = @import("c.zig").c;
const browser_model = @import("filebrowser/model.zig");
const editor_model = @import("editor/model.zig");
const web_model = @import("web/model.zig");
const atomicwrite = @import("util/atomicwrite.zig");
const readfile = @import("util/readfile.zig");

/// Ceiling for a serialized layout, both on save and on load. It is
/// deliberately far above any plausible session: at 1MB a big session
/// (many tabs, long titles, browser/editor state per pane) could reach
/// it, and the auto-save at the end (`winsession.finish`) then
/// dropped the user's whole session with one stderr line. The refusal
/// past this point stays — the serialize is in-memory, so a runaway is
/// cheap to refuse and expensive to write. Note `atomicwrite` reserves
/// this many bytes up front for the bounded serialize.
pub const MAX_FILE_BYTES: usize = 16 * 1024 * 1024;

pub const Orient = enum { horizontal, vertical };

pub const PaneSpec = struct {
    cwd: []const u8,
    command: []const []const u8,
    /// Optional per-pane font override — set when the user has
    /// changed the font size for this pane via Ctrl+= / Ctrl+-.
    font_size: ?u16 = null,
    /// Optional profile name to spawn this pane under. Empty = no
    /// profile (use global Config). Default keeps older JSON files
    /// parseable via `ignore_unknown_fields`.
    profile: []const u8 = "",
    /// Explicit per-pane shader pick (path). Empty = none saved
    /// (profile/global resolution applies on restore).
    custom_shader: []const u8 = "",
    /// Shader preset bound to the pane (shader_preset.zig). Restore
    /// re-resolves it by name; the custom_shader path above is the
    /// fallback when the preset file has since been deleted.
    shader_preset: []const u8 = "",
    /// User explicitly cleared this pane's shader (sticky "off").
    /// Persisted so the clear survives a restart, mirroring how an
    /// explicit pick does.
    shader_cleared: bool = false,
    /// Durable mux pane: session name on the daemon. Empty = a
    /// plain local PTY pane. On restore the session is attached if
    /// it still exists, or recreated under the same name.
    mux_session: []const u8 = "",
    /// Transport host for mux panes ("" = local, bare = automatic,
    /// "udp:"/"ssh:" = forced transport).
    mux_host: []const u8 = "",
    /// File-browser face: paths of the browser's internal tabs (in
    /// order). Empty = the pane has no browser. Restore reattaches
    /// the browser with the same tabs; older files parse via
    /// ignore_unknown_fields.
    browser_tabs: []const []const u8 = &.{},
    /// Versioned full browser state. `browser_tabs` remains as the
    /// compatibility reader for layouts written by the first prototype.
    browser: ?browser_model.PaneState = null,
    /// Text-editor face: open file specs + active index + cursors.
    /// Dirty (unsaved) buffers are NOT persisted — see editor/model.zig.
    editor: ?editor_model.PaneState = null,
    /// Web (browser) face: address + page zoom. Null = the pane wears
    /// no web face; older layout files parse into that.
    web: ?web_model.PaneState = null,
    /// Written for a restart only (`Kept.running`): `mux_session` is the
    /// pane's own and ends with it, unlike a durable one.
    owned: bool = false,
    /// Its shell has the number in $SKETERM_PANE_ID. 0 = any.
    pane_id: u32 = 0,
    zoomed: bool = false,
    /// The one of its tab that had the keys last.
    focused: bool = false,
    /// The daemon records the session, and tells nobody who attaches.
    recording: bool = false,
};

/// Whether the panes' own sessions are over when this is read, as after a
/// logout, or still run, as across a restart of the program alone.
pub const Kept = enum { ended, running };

pub const SplitSpec = struct {
    orientation: Orient,
    ratio: f32,
    children: []const Tree, // length must be 2
};

pub const Tree = union(enum) {
    pane: PaneSpec,
    split: SplitSpec,
};

pub const TabSpec = struct {
    title: []const u8,
    tree: Tree,
    /// Whether the tab was pinned at save time. Defaults to false so
    /// older layout files still parse via `ignore_unknown_fields`.
    pinned: bool = false,
    /// Tab colour swatch as "#RRGGBB"; null = none.
    color: ?[]const u8 = null,
    /// Whether the user explicitly renamed the tab (OSC titles must
    /// not overwrite it after restore). null = the file predates the
    /// field; restore treats those titles as renamed, matching the
    /// old behaviour where restored titles never followed OSC.
    title_locked: ?bool = null,
    /// Per-tab "show activity glow" toggle. Defaults true (the new-tab
    /// default) so older layout files restore with the glow on.
    show_activity: bool = true,
    /// Per-tab "warn when inactive" toggle. Defaults false.
    warn_inactive: bool = false,
    /// Tree-style tabs: index (into this layout's `tabs` array) of the
    /// tab this one nests under. null = a root tab — and every tab of
    /// an older layout file, which therefore restores flat.
    tree_parent: ?u32 = null,
    /// Tree-style tabs: whether this tab's subtree was collapsed.
    collapsed: bool = false,
};

pub const Layout = struct {
    version: u32 = 2,
    tabs: []const TabSpec,
    /// Index among saved tabs, independent of pinning and skipped transient tabs.
    selected_tab: ?u32 = null,
};

/// One window of several, as a session of windows is written. `dropdown` is
/// true when a file does not say: what wrote it knew one window only.
pub const SavedWindow = struct {
    width: i32 = 0,
    height: i32 = 0,
    maximized: bool = false,
    dropdown: bool = true,
    hidden: bool = false,
    /// Apps that show their own windows and have no tab. Restart only.
    apps: []const AppSpec = &.{},
    layout: Layout,
};

pub const AppSpec = struct { session: []const u8, host: []const u8 = "" };

/// `last.json`: a `Layout` with the first window's tabs, which is all that an
/// older version writes or reads, and the other windows beside it.
const SessionFile = struct {
    version: u32 = 2,
    tabs: []const TabSpec,
    selected_tab: ?u32 = null,
    width: i32 = 0,
    height: i32 = 0,
    maximized: bool = false,
    dropdown: bool = true,
    hidden: bool = false,
    apps: []const AppSpec = &.{},
    windows: []const SavedWindow = &.{},
};

/// The windows of a file. `list` is never empty and lives in `file`.
pub const Session = struct {
    file: std.json.Parsed(SessionFile),
    list: []const SavedWindow,

    pub fn deinit(self: Session) void {
        self.file.deinit();
    }
};

/// The bytes of a session file; `windows` has at least one.
pub fn sessionBytes(allocator: std.mem.Allocator, windows: []const SavedWindow) ![]u8 {
    const first = windows[0];
    const file: SessionFile = .{
        .tabs = first.layout.tabs,
        .selected_tab = first.layout.selected_tab,
        .width = first.width,
        .height = first.height,
        .maximized = first.maximized,
        .dropdown = first.dropdown,
        .hidden = first.hidden,
        .apps = first.apps,
        .windows = windows[1..],
    };
    return std.json.Stringify.valueAlloc(allocator, file, .{ .whitespace = .indent_2 });
}

/// Write what `sessionBytes` or its like made: private, whole or not at all.
pub fn writeBytes(path: []const u8, bytes: []const u8) !void {
    if (bytes.len > MAX_FILE_BYTES) return error.TooLarge;
    try makeParentDirs(path);
    try atomicwrite.writeFileExact(path, bytes, 0o600);
}

/// @return error.BadFile as `load` does. A plain layout is one window.
pub fn loadSession(allocator: std.mem.Allocator, path: []const u8) !Session {
    const bytes = (try readfile.sized(allocator, path, MAX_FILE_BYTES)) orelse return error.BadFile;
    defer allocator.free(bytes);
    const file = try std.json.parseFromSlice(SessionFile, allocator, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    errdefer file.deinit();
    const v = file.value;
    const list = try file.arena.allocator().alloc(SavedWindow, 1 + v.windows.len);
    list[0] = .{
        .width = v.width,
        .height = v.height,
        .maximized = v.maximized,
        .dropdown = v.dropdown,
        .hidden = v.hidden,
        .apps = v.apps,
        .layout = .{ .version = v.version, .tabs = v.tabs, .selected_tab = v.selected_tab },
    };
    @memcpy(list[1..], v.windows);
    return .{ .file = file, .list = list };
}

// NOTE: a `cwdOfPid` used to live here as well as in the daemon, and the
// two drifted — the daemon's copy never grew a macOS branch, which broke
// every file transfer there. There is now exactly one, in
// `util/platform.zig`. Do not reintroduce a local variant.

pub fn save(allocator: std.mem.Allocator, layout: Layout, path: []const u8) !void {
    try makeParentDirs(path);
    try atomicwrite.writeSerialized(
        allocator,
        path,
        MAX_FILE_BYTES,
        0o600,
        layout,
        serialiseForSave,
    );
}

fn serialiseForSave(layout: Layout, w: *std.Io.Writer) !void {
    try std.json.Stringify.value(layout, .{ .whitespace = .indent_2 }, w);
}

/// @return error.BadFile when the file is absent, empty, over
/// `MAX_FILE_BYTES` or unreadable.
pub fn load(allocator: std.mem.Allocator, path: []const u8) !std.json.Parsed(Layout) {
    const bytes = (try readfile.sized(allocator, path, MAX_FILE_BYTES)) orelse return error.BadFile;
    defer allocator.free(bytes);
    return try std.json.parseFromSlice(Layout, allocator, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}

const pathz_util = @import("util/pathz.zig");
const makeParentDirs = pathz_util.makeParentDirs;

pub fn defaultSavePath(allocator: std.mem.Allocator) ![]u8 {
    if (@import("util/profile.zig").getenv("XDG_STATE_HOME")) |xs| {
        return std.fmt.allocPrint(allocator, "{s}/sketerm/last.json", .{xs});
    }
    if (@import("util/profile.zig").getenv("HOME")) |home| {
        return std.fmt.allocPrint(allocator, "{s}/.local/state/sketerm/last.json", .{home});
    }
    return std.fmt.allocPrint(allocator, "/tmp/sketerm-last.json", .{});
}

/// Path to the user-saved "default layout" — auto-loaded on every
/// startup when no --layout / --restore was passed. Distinct from
/// `defaultSavePath` (last.json), which is the auto-save-on-exit
/// snapshot used by --restore.
pub fn defaultLayoutPath(allocator: std.mem.Allocator) ![]u8 {
    if (@import("util/profile.zig").getenv("XDG_STATE_HOME")) |xs| {
        return std.fmt.allocPrint(allocator, "{s}/sketerm/default.json", .{xs});
    }
    if (@import("util/profile.zig").getenv("HOME")) |home| {
        return std.fmt.allocPrint(allocator, "{s}/.local/state/sketerm/default.json", .{home});
    }
    return std.fmt.allocPrint(allocator, "/tmp/sketerm-default.json", .{});
}

test "a saved layout keeps every field, and an older file gets the defaults of what came later" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var td = pathz_util.TempDir.make("layout") orelse return error.SkipZigTest;
    defer td.remove();
    const path = try std.fmt.allocPrint(a, "{s}/new/layout.json", .{td.path()});

    const full = try @import("util/testjson.zig").filled(TabSpec, a);
    const layout: Layout = .{ .selected_tab = 1, .tabs = &.{ full, .{
        .title = "split",
        .tree = .{ .split = .{ .orientation = .vertical, .ratio = 0.25, .children = &.{
            full.tree,
            .{ .pane = .{ .cwd = "/home", .command = &.{ "nvim", "." } } },
        } } },
    } } };
    try save(a, layout, path);
    const saved = try load(a, path);
    defer saved.deinit();
    try t.expectEqualDeep(layout, saved.value);

    // The oldest shape on disk, with a key ("zoom") the schema never had.
    try atomicwrite.writeFile(path,
        \\{ "version": 2, "tabs": [
        \\  { "title": "t", "tree": { "pane": { "cwd": "/", "command": ["sh"], "zoom": 3 } } }
        \\] }
    , 0o600);
    const old = try load(a, path);
    defer old.deinit();
    try t.expectEqualDeep(Layout{ .version = 2, .selected_tab = null, .tabs = &.{.{
        .title = "t",
        .tree = .{ .pane = .{ .cwd = "/", .command = &.{"sh"}, .profile = "", .browser = null, .editor = null, .web = null } },
        .pinned = false,
        .title_locked = null,
        .show_activity = true,
        .warn_inactive = false,
        .tree_parent = null,
        .collapsed = false,
    }} }, old.value);
}

test "a session file keeps every window, reads as the first one's layout and an old layout is one window" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var td = pathz_util.TempDir.make("session") orelse return error.SkipZigTest;
    defer td.remove();
    const path = try std.fmt.allocPrint(a, "{s}/last.json", .{td.path()});

    const full = try @import("util/testjson.zig").filled(TabSpec, a);
    const windows = [_]SavedWindow{
        .{ .width = 900, .height = 600, .dropdown = false, .apps = &.{.{ .session = "s-1" }}, .layout = .{ .selected_tab = 1, .tabs = &.{ full, full } } },
        .{ .maximized = true, .hidden = true, .apps = &.{.{ .session = "app", .host = "ssh:box" }}, .layout = .{ .selected_tab = 0, .tabs = &.{full} } },
        .{ .dropdown = false, .layout = .{ .tabs = &.{} } },
    };
    try writeBytes(path, try sessionBytes(a, &windows));
    const saved = try loadSession(a, path);
    defer saved.deinit();
    try t.expectEqualDeep(@as([]const SavedWindow, &windows), saved.list);
    // What a version without windows reads in it.
    const first = try load(a, path);
    defer first.deinit();
    try t.expectEqualDeep(windows[0].layout, first.value);

    try save(a, windows[0].layout, path);
    const old = try loadSession(a, path);
    defer old.deinit();
    try t.expectEqual(@as(usize, 1), old.list.len);
    try t.expect(old.list[0].dropdown);
    try t.expectEqualDeep(windows[0].layout, old.list[0].layout);
}

test "layout save accepts the load limit and preserves the old file on rejection" {
    const t = std.testing;
    var tmpl = "/tmp/sketerm-layout-size-XXXXXX".*;
    const dir = c.mkdtemp(&tmpl) orelse return error.SkipZigTest;
    defer _ = c.rmdir(dir);
    const base = std.mem.span(@as([*:0]u8, @ptrCast(dir)));
    var path_buf: [512:0]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/layout.json", .{base}, 0);
    defer _ = c.unlink(path.ptr);

    const command = [_][]const u8{"sh"};
    var tabs = [_]TabSpec{.{
        .title = "",
        .tree = .{ .pane = .{ .cwd = "/", .command = &command } },
    }};
    var overhead_buf: [1024]u8 = undefined;
    var overhead_writer = std.Io.Writer.fixed(&overhead_buf);
    try serialiseForSave(.{ .tabs = &tabs }, &overhead_writer);
    const overhead = overhead_writer.buffered().len;

    const targets = [_]usize{
        16 * 1024,
        16 * 1024 + 1,
        MAX_FILE_BYTES,
    };
    for (targets) |target| {
        const title = try t.allocator.alloc(u8, target - overhead);
        defer t.allocator.free(title);
        @memset(title, 'x');
        tabs[0].title = title;
        try save(t.allocator, .{ .tabs = &tabs }, path);

        var st: c.struct_stat = undefined;
        try t.expect(c.stat(path.ptr, &st) == 0);
        try t.expectEqual(target, @as(usize, @intCast(st.st_size)));
        const parsed = try load(t.allocator, path);
        defer parsed.deinit();
        try t.expect(std.mem.eql(u8, title, parsed.value.tabs[0].title));
    }
    var before: c.struct_stat = undefined;
    try t.expect(c.stat(path.ptr, &before) == 0);

    const too_large_title = try t.allocator.alloc(u8, MAX_FILE_BYTES + 1 - overhead);
    defer t.allocator.free(too_large_title);
    @memset(too_large_title, 'y');
    tabs[0].title = too_large_title;
    try t.expectError(error.OutputTooLarge, save(t.allocator, .{ .tabs = &tabs }, path));

    var allocator_config: t.FailingAllocator.Config = .{};
    allocator_config.fail_index = 0;
    var failing = t.FailingAllocator.init(t.allocator, allocator_config);
    try t.expectError(error.OutOfMemory, save(failing.allocator(), .{ .tabs = &tabs }, path));
    try t.expect(failing.has_induced_failure);

    // Still the same file: a save puts a new one in its place.
    var after: c.struct_stat = undefined;
    try t.expect(c.stat(path.ptr, &after) == 0);
    try t.expectEqual(before.st_ino, after.st_ino);
    try t.expectEqual(before.st_size, after.st_size);
}

test "a session far larger than any real one stays inside the size ceiling" {
    // The ceiling exists to refuse a runaway, not to lose a session: the
    // auto-save at the end (winsession.finish) cannot report a
    // refusal beyond one stderr line, so the headroom must be provable
    // rather than assumed. 200 tabs x 8 durable panes with long paths,
    // commands, titles and session names is already implausible.
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const tab_count = 200;
    const panes_per_tab = 8;
    const command = [_][]const u8{ "/usr/bin/env", "bash", "-lc", "cd \"$PWD\" && exec \"$SHELL\" -l" };

    const tabs = try a.alloc(TabSpec, tab_count);
    for (tabs, 0..) |*tab, i| {
        var tree: Tree = undefined;
        for (0..panes_per_tab) |p| {
            const pane: Tree = .{ .pane = .{
                .cwd = try std.fmt.allocPrint(a, "/home/username/projects/some-long-monorepo/services/backend/src/tab{d}/pane{d}", .{ i, p }),
                .command = &command,
                .profile = "a-profile-name",
                .custom_shader = "/home/username/.config/sketerm/shaders/crt-with-a-long-name.glsl",
                .shader_preset = "crt-with-a-long-name",
                .mux_session = try std.fmt.allocPrint(a, "durable-session-tab{d}-pane{d}", .{ i, p }),
                .mux_host = "udp:build-box.internal.example.com",
            } };
            if (p == 0) {
                tree = pane;
                continue;
            }
            const children = try a.alloc(Tree, 2);
            children[0] = tree;
            children[1] = pane;
            tree = .{ .split = .{ .orientation = .horizontal, .ratio = 0.5, .children = children } };
        }
        tab.* = .{
            .title = try std.fmt.allocPrint(a, "tab {d}: a reasonably long human-written tab title", .{i}),
            .tree = tree,
            .color = "#ff8800",
        };
    }

    var out = std.Io.Writer.Allocating.init(a);
    defer out.deinit();
    try serialiseForSave(.{ .tabs = tabs }, &out.writer);
    const size = out.written().len;
    try t.expect(size > 1024 * 1024); // past the ceiling this used to have
    try t.expect(size < MAX_FILE_BYTES / 2); // and still half the cap away
}
