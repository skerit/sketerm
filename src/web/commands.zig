//! The browser's commands: every verb of a web page's pane that has a
//! key or a place in its menu, with its name, icon and keys.
//!
//! One list feeds the key handler, the toolbar's tooltips and the
//! Keyboard Shortcuts window, so a command has one name and one key
//! wherever it appears. `ui/webface/commands.zig` runs them.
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
    // The page.
    find,
    zoom_in,
    zoom_out,
    zoom_reset,
    reader,
    print,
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

        .find => .{ .label = "Find in Page\u{2026}", .icon = "edit-find-symbolic", .accels = &.{"<Control>f"} },
        .zoom_in => .{ .label = "Zoom In", .icon = "zoom-in-symbolic", .accels = &.{ "<Control>plus", "<Control>equal", "<Control>KP_Add" } },
        .zoom_out => .{ .label = "Zoom Out", .icon = "zoom-out-symbolic", .accels = &.{ "<Control>minus", "<Control>KP_Subtract" } },
        .zoom_reset => .{ .label = "Reset Zoom", .icon = "zoom-original-symbolic", .accels = &.{ "<Control>0", "<Control>KP_0" } },
        .reader => .{ .label = "Reader View", .icon = "sketerm-reader-symbolic" },
        .print => .{ .label = "Print to PDF\u{2026}", .icon = "document-print-symbolic" },
        .copy_address => .{ .label = "Copy Page URL", .icon = "edit-copy-symbolic" },
        .bookmark => .{ .label = "Bookmark This Page", .icon = "sketerm-starred-symbolic", .accels = &.{"<Control>d"} },
        .fill_password => .{ .label = "Fill Password\u{2026}", .icon = "dialog-password-symbolic" },
        .allow_popups => .{ .label = "Allow Popups on This Site", .icon = "window-new-symbolic" },
        .site_style => .{ .label = "Edit Site Style\u{2026}", .icon = "applications-graphics-symbolic" },

        .bookmarks => .{ .label = "Bookmarks", .icon = "sketerm-starred-symbolic" },
        .history => .{ .label = "History", .icon = "document-open-recent-symbolic" },
        .downloads => .{ .label = "Downloads", .icon = "folder-download-symbolic" },
        .containers => .{ .label = "Containers\u{2026}", .icon = "system-users-symbolic" },
        .extensions => .{ .label = "Extensions\u{2026}", .icon = "application-x-addon-symbolic" },
        .userscripts => .{ .label = "Userscripts\u{2026}", .icon = "text-x-script-symbolic" },
        .filter_lists => .{ .label = "Filter Lists\u{2026}", .icon = "security-high-symbolic" },
        .devtools => .{ .label = "Open DevTools", .icon = "applications-engineering-symbolic" },
        .show_shell => .{ .label = "Show This Pane's Shell", .icon = "sketerm-terminal-symbolic" },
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
        .new_window => place == .browser,
        // Nobody asked for the shell under a page of `sketerm web`.
        .show_shell => place == .terminal,
        else => true,
    };
}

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

test "web commands: a terminal window keeps the keys for a window and a private tab" {
    try t.expect(accels(.new_window, .browser).len == 1 and accels(.new_window, .terminal).len == 0);
    try t.expect(accels(.new_incognito_tab, .browser).len == 1 and accels(.new_incognito_tab, .terminal).len == 0);
    try t.expect(belongs(.new_incognito_tab, .terminal) and !belongs(.new_window, .terminal));
    try t.expect(belongs(.show_shell, .terminal) and !belongs(.show_shell, .browser));
    try t.expectEqual(@as(usize, 2), accels(.reload, .terminal).len);
}
