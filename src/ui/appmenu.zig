//! How every main menu in the suite ends: Preferences, then Keyboard
//! Shortcuts and About.
//!
//! Six surfaces have a main menu (the terminal window, the file
//! manager, a web page, an editor in a terminal window, and the
//! editor's and the viewer's own windows). What it ends with, and the
//! two windows Help opens, live here once.
//!
//! Both windows are separate transient NON-MODAL toplevels, never
//! attached `AdwDialog` sheets — the same rule the file browser's
//! Preferences and About already follow (`src/ui/browser/CLAUDE.md`).
//! That is why this builds an `AdwAboutWindow` and not the newer
//! `AdwAboutDialog`.

const std = @import("std");
const reflect = @import("../util/reflect.zig");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const classicmenu = @import("browser/classicmenu.zig");
const managerwin = @import("managerwin.zig");
const cssutil = @import("cssutil.zig");
const input = @import("input.zig");
const menu = @import("menu.zig");
const version = @import("../version.zig");
const build_options = @import("build_options");
const Config = @import("../config.zig").Config;
const file_commands = @import("../filebrowser/commands.zig");
const editor_commands = @import("../editor/commands.zig");
const viewer_commands = @import("../viewer_commands.zig");
const web_commands = @import("../web/commands.zig");
const editorkeys = @import("editorkeys.zig");
const EditorWindow = @import("editorwin.zig").EditorWindow;

/// Which application the About window should name itself after. Each
/// mode is its own application identity (own desktop entry, own icon),
/// so the About window follows the identity rather than the binary.
pub const Identity = enum {
    terminal,
    files,
    web,
    editor,
    viewer,

    fn appName(self: Identity) [*:0]const u8 {
        return switch (self) {
            .terminal => "Sketerm",
            .files => "Sketerm Files",
            .web => "Sketerm Web",
            .editor => "Sketerm Editor",
            .viewer => "Sketerm Viewer",
        };
    }

    /// Every identity ships its own icon, named after its app id.
    fn iconName(self: Identity) [*:0]const u8 {
        return switch (self) {
            .terminal => "dev.sker.sketerm",
            .files => "dev.sker.sketerm.files",
            .web => "dev.sker.sketerm.web",
            .editor => "dev.sker.sketerm.editor",
            .viewer => "dev.sker.sketerm.viewer",
        };
    }
};

/// Version, commit and commit date, all from build time.
pub fn showAbout(parent: ?*c.GtkWindow, identity: Identity) void {
    const about = c.adw_about_window_new() orelse return;
    c.adw_about_window_set_application_name(@ptrCast(about), identity.appName());
    c.adw_about_window_set_application_icon(@ptrCast(about), identity.iconName());
    c.adw_about_window_set_developer_name(@ptrCast(about), "Jelle De Loecker");
    c.adw_about_window_set_license_type(@ptrCast(about), c.GTK_LICENSE_GPL_3_0);
    var vz: [192:0]u8 = undefined;
    const ver = std.fmt.bufPrintSentinel(&vz, "{s} ({s}, {s})", .{
        version.string,
        build_options.commit,
        build_options.commit_date,
    }, 0) catch "0";
    c.adw_about_window_set_version(@ptrCast(about), ver.ptr);
    var cz: [256:0]u8 = undefined;
    const info = std.fmt.bufPrintSentinel(&cz, "Commit {s}, built from source dated {s}.", .{
        build_options.commit,
        build_options.commit_date,
    }, 0) catch "";
    c.adw_about_window_set_comments(@ptrCast(about), info.ptr);
    if (parent) |p| c.gtk_window_set_transient_for(@ptrCast(about), p);
    c.gtk_window_present(@ptrCast(about));
}

/// Every key that works in the window, as rows of key + what it does.
/// The keys of the program come first, from the list it runs them by;
/// then the ACTIVE binding table of a window with panes, i.e. exactly
/// what `input.zig` dispatches (the defaults overlaid with the user's
/// `keybind.*` config).
pub fn showShortcuts(allocator: std.mem.Allocator, parent: ?*c.GtkWindow, identity: Identity) void {
    // Nothing built here outlives this function: the rows become GTK
    // widgets, and the tables are only read while they are built.
    var config = Config.loadWithOverride(allocator, @import("winconfig.zig").configPathOverride());
    defer config.deinit();
    var list: std.ArrayList(input.Binding) = .empty;
    defer list.deinit(allocator);
    input.rebuildBindings(&list, allocator, config.keybinds.items);

    const window = c.adw_window_new() orelse return;
    c.gtk_window_set_title(@ptrCast(window), "Keyboard Shortcuts");
    c.gtk_window_set_default_size(@ptrCast(window), 620, 720);
    if (parent) |p| c.gtk_window_set_transient_for(@ptrCast(window), p);
    managerwin.closeOnEscape(@ptrCast(@alignCast(window)));

    const toolbar = c.adw_toolbar_view_new().?;
    c.adw_toolbar_view_add_top_bar(@ptrCast(toolbar), c.adw_header_bar_new().?);

    const scroll = c.gtk_scrolled_window_new().?;
    c.gtk_scrolled_window_set_policy(@ptrCast(scroll), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_widget_set_vexpand(scroll, 1);
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2).?;
    c.gtk_widget_set_margin_start(box, 18);
    c.gtk_widget_set_margin_end(box, 18);
    c.gtk_widget_set_margin_top(box, 12);
    c.gtk_widget_set_margin_bottom(box, 18);
    installCss(box);

    // The editor and the viewer have windows of their own, without panes.
    const panes = if (parent) |p| @import("remotectl.zig").windowFromGtk(p) != null else true;
    switch (identity) {
        .terminal => {},
        .files => addFileKeys(box, allocator),
        .web => addWebKeys(box, allocator, &config, list.items),
        .editor => addEditorKeys(box, allocator, &config),
        .viewer => addViewerKeys(box, allocator),
    }
    if (panes) {
        // The heading also says why a key listed twice does the first thing.
        addHeading(box, switch (identity) {
            .files => "Everywhere, unless the file browser uses the key",
            .web => "Everywhere, unless the web page uses the key",
            .editor => "Everywhere, unless the editor uses the key",
            else => "Everywhere",
        });
        for (list.items) |b| addBinding(box, allocator, b);
    } else {
        addHeading(box, "This window");
        if (identity == .editor) for (EditorWindow.KEYS) |k| addAccel(box, allocator, k.accel, k.label);
        for (list.items) |b| if (b.action == .prefs_open) addBinding(box, allocator, b);
    }
    if (identity == .terminal) {
        addFileKeys(box, allocator);
        addWebKeys(box, allocator, &config, list.items);
        addEditorKeys(box, allocator, &config);
    }

    c.gtk_scrolled_window_set_child(@ptrCast(scroll), box);
    c.adw_toolbar_view_set_content(@ptrCast(toolbar), scroll);
    c.adw_window_set_content(@ptrCast(window), toolbar);
    c.gtk_window_present(@ptrCast(window));
}

fn addFileKeys(box: *c.GtkWidget, allocator: std.mem.Allocator) void {
    addHeading(box, "In a file browser");
    for (0..file_commands.COMMAND_COUNT) |i| {
        const cmd: file_commands.Command = @enumFromInt(i);
        if (file_commands.accels(cmd).len == 0) continue;
        const key = @import("browser/commands.zig").keyLabel(allocator, null, cmd) orelse continue;
        defer allocator.free(key);
        addKey(box, key, file_commands.label(cmd));
    }
}

/// Several of these have two well-known keys, so a row names each one
/// that works here.
fn addWebKeys(box: *c.GtkWidget, allocator: std.mem.Allocator, config: *const Config, bindings: []const input.Binding) void {
    const commands = @import("webface/commands.zig");
    const window: commands.WindowKeys = .{ .bindings = bindings, .configured = config.keybinds.items };
    addHeading(box, "On a web page");
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    for (0..web_commands.COMMAND_COUNT) |i| {
        const cmd: web_commands.Command = @enumFromInt(i);
        text.clearRetainingCapacity();
        for (web_commands.accels(cmd, commands.place())) |accel| {
            // The one on the number pad goes without saying.
            if (std.mem.indexOf(u8, accel, "KP_") != null) continue;
            const key = input.parseAccel(accel) orelse continue;
            if (!window.works(cmd, key.keyval, key.mods)) continue;
            const label = input.accelLabel(allocator, key.keyval, key.mods) orelse continue;
            defer allocator.free(label);
            text.print(allocator, "{s}{s}", .{ if (text.items.len == 0) "" else ", ", label }) catch return;
        }
        if (text.items.len == 0) continue;
        text.append(allocator, 0) catch return;
        addKey(box, text.items[0 .. text.items.len - 1 :0], web_commands.label(cmd));
    }
}

fn addEditorKeys(box: *c.GtkWidget, allocator: std.mem.Allocator, config: *const Config) void {
    var table: editorkeys.Table = .{};
    defer table.deinit(allocator);
    table.rebuild(allocator, config.editor_keybinds.items);
    addHeading(box, "In an editor");
    for (0..editor_commands.COMMAND_COUNT) |i| {
        const cmd: editor_commands.Command = @enumFromInt(i);
        const chord = table.chordOf(cmd) orelse continue;
        const key = input.accelLabel(allocator, chord.keyval, chord.mods) orelse continue;
        defer allocator.free(key);
        addKey(box, key, editor_commands.label(cmd));
    }
}

fn addViewerKeys(box: *c.GtkWidget, allocator: std.mem.Allocator) void {
    for ([_]viewer_commands.Group{ .file, .picture, .playback }) |group| {
        addHeading(box, group.title());
        for (0..viewer_commands.COMMAND_COUNT) |i| {
            const cmd: viewer_commands.Command = @enumFromInt(i);
            const accels = viewer_commands.accels(cmd);
            if (viewer_commands.group(cmd) == group and accels.len > 0) addAccel(box, allocator, accels[0], viewer_commands.label(cmd));
        }
    }
}

fn addAccel(box: *c.GtkWidget, allocator: std.mem.Allocator, accel: []const u8, does: [:0]const u8) void {
    const parsed = input.parseAccel(accel) orelse return;
    const key = input.accelLabel(allocator, parsed.keyval, parsed.mods) orelse return;
    defer allocator.free(key);
    addKey(box, key, does);
}

fn addBinding(box: *c.GtkWidget, allocator: std.mem.Allocator, b: input.Binding) void {
    const key = input.accelLabel(allocator, b.keyval, b.mods) orelse return;
    defer allocator.free(key);
    var zbuf: [160:0]u8 = undefined;
    addKey(box, key, std.fmt.bufPrintSentinel(&zbuf, "{s}", .{input.actionLabel(b.action)}, 0) catch return);
}

fn addHeading(box: *c.GtkWidget, text: [*:0]const u8) void {
    const label = c.gtk_label_new(text).?;
    c.gtk_label_set_xalign(@ptrCast(label), 0);
    c.gtk_widget_add_css_class(label, "heading");
    c.gtk_widget_set_margin_top(label, if (c.gtk_widget_get_first_child(box) == null) 0 else 18);
    c.gtk_widget_set_margin_bottom(label, 6);
    c.gtk_box_append(@ptrCast(box), label);
}

fn addKey(box: *c.GtkWidget, key: [:0]const u8, does: [:0]const u8) void {
    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12).?;
    const accel = c.gtk_label_new(key.ptr).?;
    c.gtk_label_set_xalign(@ptrCast(accel), 1);
    c.gtk_widget_set_size_request(accel, 240, -1);
    c.gtk_widget_add_css_class(accel, "sketerm-shortcut-accel");
    c.gtk_box_append(@ptrCast(row), accel);
    const desc = c.gtk_label_new(does.ptr).?;
    c.gtk_label_set_xalign(@ptrCast(desc), 0);
    c.gtk_widget_set_hexpand(desc, 1);
    c.gtk_box_append(@ptrCast(row), desc);
    c.gtk_box_append(@ptrCast(box), row);
}

fn installCss(any_widget: *c.GtkWidget) void {
    const css =
        \\label.sketerm-shortcut-accel {
        \\  font-family: monospace;
        \\  opacity: 0.75;
        \\}
    ;
    cssutil.install("appmenu", any_widget, css);
}

/// Per-row state for the two rows below. One allocation serves both
/// rows and is owned by the menu Root (mechanism 1: the popover frees
/// it), exactly like every other classicmenu per-item context.
const HelpCtx = struct {
    allocator: std.mem.Allocator,
    /// Transient parent for the windows the rows open. Borrowed: it is
    /// only read while the popover is up, and the popover dies with
    /// its parent widget.
    parent: ?*c.GtkWindow,
    identity: Identity,
};

fn onShortcuts(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(HelpCtx, user);
    showShortcuts(ctx.allocator, ctx.parent, ctx.identity);
}

fn onAbout(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(HelpCtx, user);
    showAbout(ctx.parent, ctx.identity);
}

/// Append the shared Help section (its own separator, then Keyboard
/// Shortcuts and About) to a menu under construction.
pub fn appendHelp(
    m: classicmenu.Menu,
    allocator: std.mem.Allocator,
    parent: ?*c.GtkWindow,
    identity: Identity,
) void {
    const ctx = allocator.create(HelpCtx) catch return;
    ctx.* = .{ .allocator = allocator, .parent = parent, .identity = identity };
    m.root.own(cast.destroyCtx(HelpCtx), @ptrCast(ctx));
    appendHelpRows(m.section(), ctx);
}

/// The end of a program's main menu: Help as a submenu, which is returned for more rows, and Restart.
pub fn appendHelpFolded(m: classicmenu.Menu, allocator: std.mem.Allocator, parent: ?*c.GtkWindow, identity: Identity) classicmenu.Menu {
    const help = m.submenuIcon("Help", .{ .name = "help-about-symbolic" });
    if (allocator.create(HelpCtx)) |ctx| {
        ctx.* = .{ .allocator = allocator, .parent = parent, .identity = identity };
        m.root.own(cast.destroyCtx(HelpCtx), @ptrCast(ctx));
        appendHelpRows(help, ctx);
    } else |_| {}
    appendRestart(m);
    return help;
}

fn appendHelpRows(help: classicmenu.Menu, ctx: *HelpCtx) void {
    help.itemIcon("Keyboard Shortcuts", .{ .name = "preferences-desktop-keyboard-shortcuts-symbolic" }, &onShortcuts, @ptrCast(ctx));
    var zbuf: [64:0]u8 = undefined;
    const about = std.fmt.bufPrintSentinel(&zbuf, "About {s}", .{ctx.identity.appName()}, 0) catch "About";
    help.itemIcon(about.ptr, .{ .name = "help-about-symbolic" }, &onAbout, @ptrCast(ctx));
}

/// It names the program, which is not the editor or the page in a tab of it.
pub fn appendRestart(m: classicmenu.Menu) void {
    var zbuf: [64:0]u8 = undefined;
    const label = std.fmt.bufPrintSentinel(&zbuf, "Restart {s}", .{@import("restart.zig").name}, 0) catch "Restart";
    m.itemIcon(label.ptr, .{ .name = "system-reboot-symbolic" }, &onRestart, null);
}

fn onRestart(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    @import("restart.zig").ask();
}

/// Open a menu below the button it belongs to. A button that refuses the
/// keyboard refuses it for all that hangs from it (`can-focus`), so its
/// menu hangs from the bar instead: the arrow keys work in it there.
pub fn popupUnder(root: *classicmenu.Root, button: *c.GtkWidget) *c.GtkWidget {
    const host = if (c.gtk_widget_get_can_focus(button) == 0) c.gtk_widget_get_parent(button) else null;
    return root.popupVia(
        button,
        host orelse button,
        @floatFromInt(@divTrunc(c.gtk_widget_get_width(button), 2)),
        @floatFromInt(c.gtk_widget_get_height(button)),
    );
}

/// What "Preferences…" needs from the window its menu is on.
pub const Prefs = struct {
    /// The keys in force there; the row shows the one for Preferences.
    bindings: []const input.Binding,
    open: classicmenu.Handler,
    ctx: ?*anyopaque,
};

/// End a main menu: "Preferences…" as the last row of the section `m` is
/// at, then Help.
pub fn appendTail(
    m: classicmenu.Menu,
    allocator: std.mem.Allocator,
    parent: ?*c.GtkWindow,
    identity: Identity,
    prefs: Prefs,
) void {
    appendPreferences(m, allocator, prefs);
    _ = appendHelpFolded(m, allocator, parent, identity);
}

pub fn appendPreferences(m: classicmenu.Menu, allocator: std.mem.Allocator, prefs: Prefs) void {
    const key = input.actionKey(allocator, prefs.bindings, .prefs_open);
    defer if (key) |k| allocator.free(k);
    m.row(.{
        .label = menu.labelFor(.prefs_open),
        .icon = .{ .name = menu.iconFor(.prefs_open) },
        .key = if (key) |k| k.ptr else null,
    }, prefs.open, prefs.ctx);
}

test "appmenu: every identity names an app and an icon" {
    // A missing arm here is an About window titled after the wrong
    // application, which nobody notices until a bug report shows it.
    inline for (reflect.fields(Identity)) |field| {
        const id: Identity = @enumFromInt(field.value);
        try std.testing.expect(std.mem.span(id.appName()).len != 0);
        try std.testing.expect(std.mem.startsWith(u8, std.mem.span(id.iconName()), "dev.sker.sketerm"));
    }
}
