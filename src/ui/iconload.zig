//! Icon loading that survives a corrupt icon-theme cache.
//!
//! A theme whose `icon-theme.cache` disagrees with the files on disk
//! (shipped stale by the theme's installer) makes GTK pick a file
//! that does not exist and silently render the missing-image icon --
//! `gtk_image_set_from_icon_name` has no failure path. Every themed
//! icon a face shows goes through here instead: the lookup's
//! chosen file is stat'ed, and when the cache lied, other sizes and
//! scales, Adwaita's icon of that name and the non-symbolic name
//! variant are tried until one resolves to a real file.
//!
//! `anchor` supplies the display/theme; it does not have to be
//! rooted (the validation scale comes from the monitors, see
//! `scaleOf`).

const std = @import("std");
const c = @import("../c.zig").c;
const platform = @import("../util/platform.zig");

/// Sizes tried (after the requested one) when the cache lies. Covers
/// the directory sizes real themes ship.
const FALLBACK_SIZES = [_]i32{ 64, 48, 32, 24, 22, 16 };

/// What GTK draws an icon at when nobody gives a size (menu rows, lists),
/// and libadwaita the icon of a status page.
pub const NORMAL_PX: i32 = 16;
const STATUS_PX: i32 = 128;

fn themeOf(widget: *c.GtkWidget) ?*c.GtkIconTheme {
    return c.gtk_icon_theme_get_for_display(c.gtk_widget_get_display(widget));
}

/// The scale the lookup must be validated at. An unrooted widget
/// reports 1, so the display's largest monitor scale wins: GTK will
/// re-look the icon up at the real scale once mapped, and THAT lookup
/// is the one the corrupt cache breaks.
fn scaleOf(widget: *c.GtkWidget) i32 {
    var scale = c.gtk_widget_get_scale_factor(widget);
    const display = c.gtk_widget_get_display(widget);
    if (display != null) {
        const mons = c.gdk_display_get_monitors(display);
        const n = c.g_list_model_get_n_items(mons);
        var i: c_uint = 0;
        while (i < n) : (i += 1) {
            const mon = c.g_list_model_get_item(mons, i) orelse continue;
            defer c.g_object_unref(mon);
            const s = c.gdk_monitor_get_scale_factor(@ptrCast(@alignCast(mon)));
            if (s > scale) scale = s;
        }
    }
    return if (scale < 1) 1 else scale;
}

/// Does the paintable's backing file actually exist? Resource-backed
/// and file-less paintables count as fine -- only a real path that
/// fails access(2) is the cache-lie case.
fn paintableOk(p: *c.GtkIconPaintable) bool {
    const f = c.gtk_icon_paintable_get_file(p) orelse return true;
    defer c.g_object_unref(@as(?*anyopaque, @ptrCast(f)));
    const path = c.g_file_get_path(f) orelse return true;
    defer c.g_free(path);
    return c.access(path, c.F_OK) == 0;
}

/// Adwaita, beside the user's theme, for as long as the process runs:
/// GTK's own inheritance stops at the theme whose cache claims the name.
var g_adwaita: ?*c.GtkIconTheme = null;

fn adwaita(th: *c.GtkIconTheme) ?*c.GtkIconTheme {
    if (g_adwaita) |t| return t;
    const t = c.gtk_icon_theme_new() orelse return null;
    if (c.gtk_icon_theme_get_search_path(th)) |path| {
        defer c.g_strfreev(path);
        c.gtk_icon_theme_set_search_path(t, @ptrCast(path));
    }
    c.gtk_icon_theme_set_theme_name(t, "Adwaita");
    g_adwaita = t;
    return t;
}

var g_lie_noted = false;

/// Say once per run which file the theme lists and does not have: the fix
/// is one command, and it helps every GTK program.
fn noteLie(p: *c.GtkIconPaintable) void {
    if (g_lie_noted) return;
    const f = c.gtk_icon_paintable_get_file(p) orelse return;
    defer c.g_object_unref(@as(?*anyopaque, @ptrCast(f)));
    const path = c.g_file_get_path(f) orelse return;
    defer c.g_free(path);
    g_lie_noted = true;
    _ = c.fprintf(platform.stderr(), "sketerm: the icon theme lists %s, which does not exist; its icon-theme.cache is out of date (gtk4-update-icon-cache -f <theme folder> rebuilds it)\n", path);
}

fn tryLookup(th: *c.GtkIconTheme, name: [*:0]const u8, px: i32, scale: i32) ?*c.GtkIconPaintable {
    const p = c.gtk_icon_theme_lookup_icon(th, name, null, px, scale, c.GTK_TEXT_DIR_NONE, 0) orelse return null;
    if (paintableOk(p)) return p;
    c.g_object_unref(@as(?*anyopaque, @ptrCast(p)));
    return null;
}

/// A working paintable for `name`, or null when the plain icon-name
/// path is already fine (or nothing at all resolves -- either way the
/// caller should just use the name).
fn fallbackPaintable(th: *c.GtkIconTheme, name: [*:0]const u8, px: i32, scale: i32) ?*c.GtkIconPaintable {
    const first = c.gtk_icon_theme_lookup_icon(th, name, null, px, scale, c.GTK_TEXT_DIR_NONE, 0) orelse return null;
    if (paintableOk(first)) {
        c.g_object_unref(@as(?*anyopaque, @ptrCast(first)));
        return null;
    }
    noteLie(first);
    c.g_object_unref(@as(?*anyopaque, @ptrCast(first)));
    // The cache lied. Try the name at other sizes/scales, then
    // Adwaita's, then the non-symbolic variant (a theme that ships
    // user-bookmarks.svg but whose cache claims the -symbolic one exists).
    var plain_buf: [64:0]u8 = undefined;
    const span = std.mem.span(name);
    var plain: ?[*:0]const u8 = null;
    if (std.mem.endsWith(u8, span, "-symbolic") and span.len - 9 < plain_buf.len) {
        @memcpy(plain_buf[0 .. span.len - 9], span[0 .. span.len - 9]);
        plain_buf[span.len - 9] = 0;
        plain = @ptrCast(&plain_buf);
    }
    if (anySize(th, name, scale)) |p| return p;
    if (adwaita(th)) |ad| if (anySize(ad, name, scale)) |p| return p;
    return if (plain) |nm| anySize(th, nm, scale) else null;
}

/// `name` from a file that exists, at whatever size `th` has it; null for a
/// name it does not know, which would resolve to the placeholder.
fn anySize(th: *c.GtkIconTheme, name: [*:0]const u8, scale: i32) ?*c.GtkIconPaintable {
    if (c.gtk_icon_theme_has_icon(th, name) == 0) return null;
    for ([_]i32{ scale, 1 }) |s| {
        for (FALLBACK_SIZES) |sz| if (tryLookup(th, name, sz, s)) |p| return p;
    }
    return null;
}

/// Like fallbackPaintable but for a GIcon (content-type icons). A type's
/// icon is a list of names, best first; GTK takes the first one the cache
/// claims, at every size, so the next names have to be tried one by one.
fn fallbackPaintableGicon(th: *c.GtkIconTheme, gicon: *c.GIcon, px: i32, scale: i32) ?*c.GtkIconPaintable {
    const first = c.gtk_icon_theme_lookup_by_gicon(th, gicon, px, scale, c.GTK_TEXT_DIR_NONE, 0) orelse return null;
    const fine = paintableOk(first);
    if (!fine) noteLie(first);
    c.g_object_unref(@as(?*anyopaque, @ptrCast(first)));
    if (fine or c.g_type_check_instance_is_a(@ptrCast(@alignCast(gicon)), c.g_themed_icon_get_type()) == 0) return null;
    const names = c.g_themed_icon_get_names(@ptrCast(gicon)) orelse return null;
    var i: usize = 0;
    while (names[i]) |name| : (i += 1) if (anySize(th, name, scale)) |p| return p;
    const ad = adwaita(th) orelse return null;
    i = 0;
    while (names[i]) |name| : (i += 1) if (anySize(ad, name, scale)) |p| return p;
    return null;
}

/// Set a named icon on a GtkImage, dodging cache lies.
pub fn setImageIcon(img: *c.GtkWidget, anchor: *c.GtkWidget, name: [*:0]const u8, px: i32) void {
    c.gtk_image_set_pixel_size(@ptrCast(@alignCast(img)), px);
    if (themeOf(anchor)) |th| {
        const scale = scaleOf(anchor);
        if (fallbackPaintable(th, name, px, scale)) |p| {
            c.gtk_image_set_from_paintable(@ptrCast(@alignCast(img)), @ptrCast(p));
            c.g_object_unref(@as(?*anyopaque, @ptrCast(p)));
            return;
        }
    }
    c.gtk_image_set_from_icon_name(@ptrCast(@alignCast(img)), name);
}

/// Set a GIcon on a GtkImage, dodging cache lies.
pub fn setImageGicon(img: *c.GtkWidget, anchor: *c.GtkWidget, gicon: *c.GIcon, px: i32) void {
    c.gtk_image_set_pixel_size(@ptrCast(@alignCast(img)), px);
    if (themeOf(anchor)) |th| {
        const scale = scaleOf(anchor);
        if (fallbackPaintableGicon(th, gicon, px, scale)) |p| {
            c.gtk_image_set_from_paintable(@ptrCast(@alignCast(img)), @ptrCast(p));
            c.g_object_unref(@as(?*anyopaque, @ptrCast(p)));
            return;
        }
    }
    c.gtk_image_set_from_gicon(@ptrCast(@alignCast(img)), gicon);
}

/// Set the big icon of an AdwStatusPage, dodging cache lies.
pub fn setStatusIcon(page: *c.GtkWidget, name: [*:0]const u8) void {
    if (themeOf(page)) |th| {
        if (fallbackPaintable(th, name, STATUS_PX, scaleOf(page))) |p| {
            defer c.g_object_unref(@as(?*anyopaque, @ptrCast(p)));
            return c.adw_status_page_set_paintable(@ptrCast(page), @ptrCast(p));
        }
    }
    c.adw_status_page_set_icon_name(@ptrCast(page), name);
}

/// A fresh GtkImage showing a named icon, dodging cache lies.
pub fn newImageIcon(anchor: *c.GtkWidget, name: [*:0]const u8, px: i32) *c.GtkWidget {
    const img = c.gtk_image_new().?;
    setImageIcon(img, anchor, name, px);
    return img;
}

/// A fresh GtkImage showing a GIcon, dodging cache lies.
pub fn newImageGicon(anchor: *c.GtkWidget, gicon: *c.GIcon, px: i32) *c.GtkWidget {
    const img = c.gtk_image_new().?;
    setImageGicon(img, anchor, gicon, px);
    return img;
}
