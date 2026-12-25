//! The browser's commands: every verb of a web page's pane that has a
//! key or a place in its menu, with its name, icon and keys, and the
//! menu made of them.
//!
//! One list feeds the key handler, the menus, the toolbar's tooltips
//! and the Keyboard Shortcuts window, so a command has one name and one
//! key wherever it appears. `ui/webface/commands.zig` runs them and
//! says which can act right now.
//!
//! What needs something clicked (a link, a picture, a selection) stays
//! in the page's own context menu.
//!
//! GTK-free, so it lives in both test roots.

const std = @import("std");
const reflect = @import("../util/reflect.zig");

pub const Command = enum {
    // Getting somewhere.
    address,
    back,
    forward,
    reload,
    reload_no_cache,
    // Tabs and windows.
    new_tab,
    new_incognito_tab,
    new_window,
    close_tab,
    reopen_tab,
    // The page.
    find,
    zoom_in,
    zoom_out,
    zoom_reset,
    full_screen,
    reader,
    print,
    print_pdf,
    copy_address,
    bookmark,
    fill_password,
    allow_popups,
    site_style,
    // What is kept, and what works on every page.
    bookmarks,
    history,
    downloads,
    containers,
    extensions,
    userscripts,
    filter_lists,
    devtools,
    show_shell,
};

pub const COMMAND_COUNT: usize = reflect.fields(Command).len;

pub const Info = struct {
    /// A trailing ellipsis means it asks something before it acts.
    label: [:0]const u8,
    /// Themed icon name. A row with a check mark shows that instead.
    icon: [:0]const u8,
    /// In GTK accel-string form; menus and tooltips show the first.
    accels: []const []const u8 = &.{},
    /// A page that has a use for the key keeps it: its own search on
    /// Ctrl+F, its own print on Ctrl+P. What opens, closes and leaves pages
    /// is never the page's.
    page_first: bool = false,
};

pub fn info(cmd: Command) Info {
    return switch (cmd) {
        .address => .{ .label = "Type an Address", .icon = "document-edit-symbolic", .accels = &.{ "<Control>l", "F6" } },
        .back => .{ .label = "Back", .icon = "go-previous-symbolic", .accels = &.{"<Alt>Left"} },
        .forward => .{ .label = "Forward", .icon = "go-next-symbolic", .accels = &.{"<Alt>Right"} },
        .reload => .{ .label = "Reload", .icon = "view-refresh-symbolic", .accels = &.{ "<Control>r", "F5" } },
        .reload_no_cache => .{ .label = "Reload Without Cache", .icon = "view-refresh-symbolic", .accels = &.{ "<Control><Shift>r", "<Control>F5" } },

        .new_tab => .{ .label = "New Tab", .icon = "tab-new-symbolic", .accels = &.{"<Control>t"} },
        .new_incognito_tab => .{ .label = "New Incognito Tab", .icon = "view-private-symbolic", .accels = &.{"<Control><Shift>n"} },
        .new_window => .{ .label = "New Window", .icon = "window-new-symbolic", .accels = &.{"<Control>n"} },
        .close_tab => .{ .label = "Close Tab", .icon = "window-close-symbolic", .accels = &.{"<Control>w"} },
        .reopen_tab => .{ .label = "Reopen Closed Tab", .icon = "edit-undo-symbolic", .accels = &.{"<Control><Shift>t"} },

        .find => .{ .label = "Find in Page\u{2026}", .icon = "edit-find-symbolic", .accels = &.{"<Control>f"}, .page_first = true },
        .zoom_in => .{ .label = "Zoom In", .icon = "zoom-in-symbolic", .accels = &.{ "<Control>plus", "<Control>equal", "<Control>KP_Add" } },
        .zoom_out => .{ .label = "Zoom Out", .icon = "zoom-out-symbolic", .accels = &.{ "<Control>minus", "<Control>KP_Subtract" } },
        .zoom_reset => .{ .label = "Reset Zoom", .icon = "zoom-original-symbolic", .accels = &.{ "<Control>0", "<Control>KP_0" } },
        .full_screen => .{ .label = "Full Screen", .icon = "view-fullscreen-symbolic", .accels = &.{"F11"} },
        .reader => .{ .label = "Reader View", .icon = "sketerm-reader-symbolic" },
        .print => .{ .label = "Print\u{2026}", .icon = "document-print-symbolic", .accels = &.{"<Control>p"}, .page_first = true },
        .print_pdf => .{ .label = "Print to PDF\u{2026}", .icon = "document-save-as-symbolic" },
        .copy_address => .{ .label = "Copy Page URL", .icon = "edit-copy-symbolic" },
        .bookmark => .{ .label = "Bookmark This Page", .icon = "sketerm-starred-symbolic", .accels = &.{"<Control>d"}, .page_first = true },
        .fill_password => .{ .label = "Fill Password", .icon = "dialog-password-symbolic", .accels = &.{"<Alt><Shift>u"} },
        .allow_popups => .{ .label = "Allow Popups on This Site", .icon = "window-new-symbolic" },
        .site_style => .{ .label = "Edit Site Style\u{2026}", .icon = "applications-graphics-symbolic" },

        .bookmarks => .{ .label = "Bookmarks", .icon = "sketerm-starred-symbolic" },
        .history => .{ .label = "History", .icon = "document-open-recent-symbolic", .accels = &.{"<Control>h"}, .page_first = true },
        .downloads => .{ .label = "Downloads", .icon = "folder-download-symbolic", .accels = &.{"<Control>j"}, .page_first = true },
        .containers => .{ .label = "Containers\u{2026}", .icon = "system-users-symbolic" },
        .extensions => .{ .label = "Extensions\u{2026}", .icon = "application-x-addon-symbolic" },
        .userscripts => .{ .label = "Userscripts\u{2026}", .icon = "text-x-script-symbolic" },
        .filter_lists => .{ .label = "Filter Lists\u{2026}", .icon = "security-high-symbolic" },
        .devtools => .{ .label = "Open DevTools", .icon = "applications-engineering-symbolic", .accels = &.{ "F12", "<Control><Shift>i" } },
        .show_shell => .{ .label = "Show Shell", .icon = "sketerm-terminal-symbolic" },
    };
}

pub fn label(cmd: Command) [:0]const u8 {
    return info(cmd).label;
}

/// The window a page is in: one of `sketerm web`, or a terminal window.
pub const Place = enum { browser, terminal };

/// The keys of `cmd` in such a window.
pub fn accels(cmd: Command, place: Place) []const []const u8 {
    if (place == .terminal and (cmd == .new_incognito_tab or !belongs(cmd, place))) return &.{};
    return info(cmd).accels;
}

/// Whether `cmd` means anything in such a window.
pub fn belongs(cmd: Command, place: Place) bool {
    return switch (cmd) {
        // A terminal window reopens its tabs, shells and all, by its own key.
        .new_window, .reopen_tab => place == .browser,
        // Nobody asked for the shell under a page of `sketerm web`.
        .show_shell => place == .terminal,
        else => true,
    };
}

/// What the toolbar has beside the menu, and a tab on itself. None of it
/// goes away in a narrow window, so the menu does not repeat it.
pub const ON_BUTTONS = [_]Command{ .address, .back, .forward, .reload, .reader, .bookmark, .close_tab, .reopen_tab };

/// A run of menu rows.
pub const Section = struct {
    rows: []const Command,
    /// The rows are a submenu of this name.
    submenu: ?[:0]const u8 = null,
    icon: [:0]const u8 = "",
    /// No separator before it.
    joined: bool = false,
    /// What it has for each of the user's containers.
    each_container: enum { none, new_tab, always_open } = .none,
};

/// The main menu, down to Preferences.
pub const MENU = [_]Section{
    .{ .rows = &.{ .new_tab, .new_incognito_tab, .new_window } },
    .{
        .joined = true,
        .submenu = "New Tab in Container",
        .icon = "system-users-symbolic",
        .rows = &.{.containers},
        .each_container = .new_tab,
    },
    .{ .rows = &.{ .bookmarks, .history, .downloads } },
    .{ .rows = &.{.find} },
    .{
        .joined = true,
        .submenu = "Zoom",
        .icon = "zoom-in-symbolic",
        .rows = &.{ .zoom_in, .zoom_out, .zoom_reset, .full_screen },
    },
    .{ .joined = true, .rows = &.{.print} },
    .{
        .joined = true,
        .submenu = "This Site",
        .icon = "web-browser-symbolic",
        .rows = &.{ .copy_address, .fill_password, .site_style, .allow_popups },
        .each_container = .always_open,
    },
    .{
        .joined = true,
        .submenu = "Tools",
        .icon = "applications-utilities-symbolic",
        .rows = &.{ .extensions, .userscripts, .filter_lists, .print_pdf, .reload_no_cache, .devtools },
    },
    .{ .rows = &.{.show_shell} },
};

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;

test "web commands: every one says what it is, once" {
    for (0..COMMAND_COUNT) |i| {
        const a = info(@enumFromInt(i));
        try t.expect(a.label.len > 0 and a.icon.len > 0);
        for (0..i) |j| try t.expect(!std.ascii.eqlIgnoreCase(a.label, info(@enumFromInt(j)).label));
    }
}

test "web commands: no key belongs to two of them" {
    for (0..COMMAND_COUNT) |i| for (info(@enumFromInt(i)).accels, 0..) |ka, n| {
        for (0..i + 1) |j| for (info(@enumFromInt(j)).accels, 0..) |kb, m| {
            if (i == j and m >= n) break;
            try t.expect(!std.ascii.eqlIgnoreCase(ka, kb));
        };
    };
}

test "web commands: every one is in the menu or on a button, once" {
    var seen: [COMMAND_COUNT]u8 = @splat(0);
    for (ON_BUTTONS) |cmd| seen[@intFromEnum(cmd)] += 1;
    for (MENU) |section| {
        try t.expect((section.submenu == null) == (section.icon.len == 0));
        for (section.rows) |cmd| seen[@intFromEnum(cmd)] += 1;
    }
    for (seen, 0..) |n, i| {
        errdefer std.debug.print("{s}: {d} times\n", .{ @tagName(@as(Command, @enumFromInt(i))), n });
        try t.expectEqual(@as(u8, 1), n);
    }
}

test "web commands: the menu's top level stays short" {
    for ([_]Place{ .browser, .terminal }) |place| {
        var rows: usize = 0;
        for (MENU) |section| {
            if (section.submenu != null) {
                rows += 1;
            } else for (section.rows) |cmd| {
                rows += @intFromBool(belongs(cmd, place));
            }
        }
        // Preferences and Help come after these.
        try t.expect(rows <= 12);
    }
}

test "web commands: a terminal window keeps the keys for a window and a private tab" {
    try t.expect(accels(.new_window, .browser).len == 1 and accels(.new_window, .terminal).len == 0);
    try t.expect(accels(.new_incognito_tab, .browser).len == 1 and accels(.new_incognito_tab, .terminal).len == 0);
    try t.expect(belongs(.new_incognito_tab, .terminal) and !belongs(.new_window, .terminal));
    try t.expect(belongs(.show_shell, .terminal) and !belongs(.show_shell, .browser));
    try t.expectEqual(@as(usize, 2), accels(.reload, .terminal).len);
}
