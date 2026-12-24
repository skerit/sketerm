//! Spacing for libadwaita's widgets where its stylesheet is not loaded.
//!
//! libadwaita keeps every margin of its rows, preference pages, status
//! pages, sheets and toasts in that stylesheet. It is off when GTK_THEME
//! is set, and always in builds patched to leave the desktop's GTK theme
//! alone (Arch's `libadwaita-without-adwaita`). GTK's theme then draws
//! the rest, but knows none of these widgets: icons touched the text,
//! text touched the frame, and a description looked like its title.
//!
//! So this adds only what such a theme cannot: distances, sizes, dimming,
//! and the classes that give a word the theme's colour for "look here" or
//! "this failed". It sits right above the theme, so the user's own gtk.css
//! still has the last word.

const std = @import("std");
const c = @import("../c.zig").c;
const profile = @import("../util/profile.zig");

/// The theme libadwaita selects on the display's settings when it loads
/// its own stylesheet over it.
const LOADED = "Adwaita-empty";

/// The colours `CSS` asks for by name, for a theme that does not name them:
/// this goes below the theme, whose own ones win.
const COLORS: [:0]const u8 =
    \\@define-color accent_color mix(@theme_selected_bg_color, @theme_fg_color, 0.25);
    \\@define-color success_color #26a269;
    \\@define-color warning_color #cd9309;
    \\@define-color error_color #e01b24;
;

const CSS: [:0]const u8 =
    // ── words that stand out ──
    // Not on what a theme draws for these classes itself.
    \\.accent:not(entry):not(button) { color: @accent_color; }
    \\.success:not(entry):not(button):not(infobar):not(spinbutton) { color: @success_color; }
    \\.warning:not(entry):not(button):not(infobar):not(spinbutton) { color: @warning_color; }
    \\.error:not(entry):not(button):not(infobar):not(spinbutton) { color: @error_color; }
    // ── rows ──
    \\row > box.header { margin: 0 12px; border-spacing: 6px; min-height: 48px; }
    \\row > box.header > .icon:dir(ltr), row > box.header > .prefixes:dir(ltr) { margin-right: 6px; }
    \\row > box.header > .icon:dir(rtl), row > box.header > .prefixes:dir(rtl) { margin-left: 6px; }
    \\row > box.header > .prefixes, row > box.header > .suffixes { border-spacing: 6px; }
    \\row > box.header > box.title { margin: 6px 0; border-spacing: 3px; }
    \\row > box.header > box.title > .subtitle { font-size: smaller; opacity: 0.65; }
    \\row:selected > box.header > box.title > .subtitle { opacity: 0.85; }
    \\row.property > box.header > box.title > .title { font-size: smaller; opacity: 0.65; }
    \\row.property > box.header > box.title > .subtitle { font-size: inherit; opacity: 1; }
    \\row.button > box { margin: 0 12px; border-spacing: 6px; min-height: 40px; }
    // ── rows one types in ──
    \\row.entry > box.header { margin: 0 6px; border-spacing: 0; }
    \\row.entry > box.header > .editable-area { padding: 0 6px; }
    \\row.entry > box.header > .editable-area > .edit-icon,
    \\row.entry > box.header > .editable-area > .indicator { min-width: 24px; min-height: 24px; padding: 5px; }
    \\row.entry > box.header > .prefixes:dir(ltr), row.entry > box.header > .suffixes:dir(rtl) { margin-left: 6px; }
    \\row.entry > box.header > .suffixes:dir(ltr), row.entry > box.header > .prefixes:dir(rtl) { margin-right: 6px; }
    \\row.entry.monospace text { font-family: monospace; }
    \\row.spin spinbutton { background: none; border-color: transparent; box-shadow: none; outline: none; }
    // ── rows that open ──
    \\row.expander { padding: 0; }
    \\row.expander > box > list { background: none; }
    \\row.expander list.nested { background-color: alpha(currentColor, 0.04); }
    \\row.expander image.expander-row-arrow { opacity: 0.55; -gtk-icon-transform: rotate(0.5turn); }
    \\row.expander:checked image.expander-row-arrow { opacity: 1; -gtk-icon-transform: rotate(0turn); }
    \\row.combo popover > contents { min-width: 120px; padding: 6px; }
    \\row.combo popover listview, row.combo listview.inline { background: none; color: inherit; }
    \\row.combo popover listview > row { padding: 6px 10px; border-radius: 6px; }
    \\row.combo popover listview > row > box { border-spacing: 10px; }
    \\row.combo popover > contents .combo-searchbar { margin: 6px; }
    // ── pages ──
    \\preferencespage > scrolledwindow > viewport > clamp > box { margin: 24px 12px; border-spacing: 24px; }
    \\preferencesgroup > box, preferencesgroup > box .labels { border-spacing: 6px; }
    \\preferencesgroup > box > box.header:not(.single-line) { margin-bottom: 6px; }
    \\preferencesgroup > box > box.single-line { min-height: 34px; }
    // Title and text share a box of their own since libadwaita 1.10.
    \\statuspage > scrolledwindow > viewport > box { margin: 36px 12px; border-spacing: 36px; }
    \\statuspage > scrolledwindow > viewport > box > clamp > box,
    \\statuspage > scrolledwindow > viewport > box > clamp > box > box { border-spacing: 12px; }
    \\statuspage > scrolledwindow > viewport > box > clamp > box > .icon { -gtk-icon-size: 96px; opacity: 0.55; }
    \\statuspage > scrolledwindow > viewport > box > clamp > box > .icon:not(:last-child) { margin-bottom: 24px; }
    \\statuspage > scrolledwindow > viewport > box > clamp .title { font-weight: 800; font-size: 181%; }
    // ── a sidebar beside a page ──
    \\.sidebar-pane { background-color: @theme_base_color; }
    \\.sidebar-pane .navigation-sidebar { background: none; }
    // ── dialogs in the window ──
    \\floating-sheet > dimming { background-color: rgba(0, 0, 0, 0.35); }
    \\floating-sheet > sheet { border-radius: 12px; box-shadow: 0 2px 8px 2px rgba(0, 0, 0, 0.12), 0 3px 20px 10px rgba(0, 0, 0, 0.09), 0 0 0 1px alpha(currentColor, 0.12); }
    \\dialog.alert .message-area { padding: 32px 0 9px; border-spacing: 24px; }
    \\dialog.alert .message-area.has-heading.has-body { border-spacing: 10px; }
    \\dialog.alert .message-area.has-heading.has-body > .child { margin-top: 8px; }
    \\dialog.alert .message-area > .heading-bin, dialog.alert .message-area > .body,
    \\dialog.alert .message-area > .child { padding-left: 24px; padding-right: 24px; }
    \\dialog.alert .response-area { padding: 12px 24px 24px; border-spacing: 12px; }
    \\dialog.alert .response-area > button { min-width: 60px; padding: 6px 16px; }
    // ── toasts ──
    \\toast { margin: 12px 12px 24px; padding: 6px; border-spacing: 6px; border-radius: 150px;
    \\  color: @theme_fg_color; background-color: @theme_bg_color;
    \\  box-shadow: 0 0 0 1px alpha(currentColor, 0.25), 0 2px 10px 2px rgba(0, 0, 0, 0.35); }
    \\toast:dir(ltr) { padding-left: 12px; }
    \\toast:dir(rtl) { padding-right: 12px; }
    \\toast > widget { margin: 0 6px; }
;

var installed = false;

/// Add the rules to the default display, once, where they are missing.
/// Needs libadwaita initialised: that is when it picks its theme.
pub fn install() void {
    if (installed) return;
    const display = c.gdk_display_get_default() orelse return;
    const settings = c.gtk_settings_get_for_display(display) orelse return;
    var name: ?[*:0]u8 = null;
    c.g_object_get(@as(?*anyopaque, @ptrCast(settings)), "gtk-theme-name", &name, @as(?*anyopaque, null));
    defer if (name) |n| c.g_free(n);
    if (!missing(if (name) |n| std.mem.span(n) else "")) return;
    installed = true;
    // GTK adds the theme itself at SETTINGS, not at THEME.
    add(display, COLORS, c.GTK_STYLE_PROVIDER_PRIORITY_FALLBACK);
    add(display, CSS, c.GTK_STYLE_PROVIDER_PRIORITY_SETTINGS + 1);
    const forced = profile.getenv("GTK_THEME") orelse "";
    const own = if (name) |n| std.mem.span(n) else "";
    if (!knowsOpaque(if (forced.len > 0) forced[0 .. std.mem.indexOfScalar(u8, forced, ':') orelse forced.len] else own))
        add(display, OPAQUE, c.GTK_STYLE_PROVIDER_PRIORITY_SETTINGS + 1);
}

/// `button.opaque` keeps the colour of the program. A theme that has not heard of it paints its key over that.
const OPAQUE: [:0]const u8 =
    \\button.opaque { background-image: none; }
    \\button.opaque:hover { filter: brightness(1.1); }
    \\button.opaque:active { filter: brightness(0.85); }
;

fn knowsOpaque(theme: []const u8) bool {
    if (theme.len == 0) return false;
    const home = profile.getenv("HOME") orelse "";
    const bases = [_][2][]const u8{ .{ home, "/.themes" }, .{ home, "/.local/share/themes" }, .{ "", "/usr/local/share/themes" }, .{ "", "/usr/share/themes" } };
    var path_buf: [1024]u8 = undefined;
    for (bases) |base| {
        const path = std.fmt.bufPrintSentinel(&path_buf, "{s}{s}/{s}/gtk-4.0/gtk.css", .{ base[0], base[1], theme }, 0) catch continue;
        var text: [*c]u8 = null;
        var len: usize = 0;
        if (c.g_file_get_contents(path.ptr, &text, &len, null) == 0) continue;
        defer c.g_free(text);
        return std.mem.indexOf(u8, text[0..len], "button.opaque") != null;
    }
    return false;
}

fn add(display: *c.GdkDisplay, css: [:0]const u8, priority: c_uint) void {
    const provider = c.gtk_css_provider_new();
    defer c.g_object_unref(provider);
    c.gtk_css_provider_load_from_string(provider, css.ptr);
    c.gtk_style_context_add_provider_for_display(display, @ptrCast(@alignCast(provider)), priority);
}

fn missing(theme: []const u8) bool {
    return !std.mem.eql(u8, theme, LOADED);
}

test "the rules go in for any theme but libadwaita's own" {
    try std.testing.expect(!missing("Adwaita-empty"));
    // GTK_THEME, a patched libadwaita under a desktop's theme, no name.
    for ([_][]const u8{ "Adwaita", "Breeze", "Default", "" }) |name| try std.testing.expect(missing(name));
}

test "every rule is closed, so none swallows the next" {
    var depth: i32 = 0;
    for (CSS) |ch| {
        if (ch == '{') depth += 1;
        if (ch == '}') depth -= 1;
        try std.testing.expect(depth == 0 or depth == 1);
    }
    try std.testing.expectEqual(@as(i32, 0), depth);
}
