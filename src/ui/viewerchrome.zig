//! The viewer's commands (`viewer_commands.zig`) on screen: what each
//! does, which are for the file on show, and the header, the menus and
//! the keys that run them.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const cmds = @import("../viewer_commands.zig");
const Viewport = @import("../viewer.zig").Viewport;
const appmenu = @import("appmenu.zig");
const classicmenu = @import("browser/classicmenu.zig");
const cssutil = @import("cssutil.zig");
const input = @import("input.zig");
const toolbtn = @import("toolbtn.zig");
const ViewerWindow = @import("viewer.zig").ViewerWindow;

pub const Command = cmds.Command;

const ZOOM_STEP: f64 = 1.2;

pub fn run(self: *ViewerWindow, cmd: Command) void {
    switch (cmd) {
        .play => self.togglePlay(),
        .restart => self.restart(),
        .seek_back => self.seekBy(-5_000),
        .seek_forward => self.seekBy(5_000),
        .seek_back_far => self.seekBy(-30_000),
        .seek_forward_far => self.seekBy(30_000),
        .skip_silence => if (self.recording()) |box| box.playbar.toggleSkipSilence(),
        .smaller_stream => self.switchVideoRoute(if (self.videoRoute() == .transcode) .direct else .transcode),

        .zoom_in => self.canvas.zoomBy(ZOOM_STEP),
        .zoom_out => self.canvas.zoomBy(1.0 / ZOOM_STEP),
        .fit => self.canvas.fit(),
        .fill => self.canvas.fill(),
        .actual_size => self.canvas.actual(),
        .rotate_left => self.rotate(-1),
        .rotate_right => self.rotate(1),
        .full_resolution => self.loadOriginal(),
        .copy_image => self.copyImage(),

        .open => self.openPicker(),
        .open_with => self.openWith(),
        .show_in_files => self.showInFiles(),
        .reload => self.showCurrent(),
        .properties => self.showProperties(),
        .previous => self.move(-1),
        .next => self.move(1),
        .fullscreen => self.toggleFullscreen(),
    }
}

/// Whether `cmd` is for the file on show. The others are left out of the
/// header and the menus, and their keys go to whoever else wants them.
pub fn offered(self: *ViewerWindow, cmd: Command) bool {
    return cmds.applies(cmd, self.fileKind()) and switch (cmd) {
        .previous, .next => self.batch.specs.len > 1,
        .show_in_files => self.options.show_in_files_action,
        .full_resolution => self.isPreview(),
        .smaller_stream => self.videoIsRemote(),
        else => true,
    };
}

/// Whether an offered command has something to act on; without it, its
/// row or button is greyed out.
pub fn available(self: *ViewerWindow, cmd: Command) bool {
    return switch (cmd) {
        .previous => self.index > 0,
        .next => self.index + 1 < self.batch.specs.len,
        .copy_image => self.session.currentTexture() != null,
        // Greyed out while it is on its way.
        .full_resolution => c.gtk_widget_get_sensitive(self.original_button) != 0,
        else => true,
    };
}

/// Whether what `cmd` turns on is on; null for one that turns on nothing.
pub fn checked(self: *ViewerWindow, cmd: Command) ?bool {
    const view = self.canvas.viewport;
    return switch (cmd) {
        .fit => view.mode == .fit,
        .fill => view.mode == .fill,
        .actual_size => view.mode == .actual or showsPercent(view, 100),
        .skip_silence => if (self.recording()) |box| box.playbar.skipsSilence() else false,
        .smaller_stream => self.videoRoute() == .transcode,
        .fullscreen => self.isFullscreen(),
        else => null,
    };
}

fn showsPercent(view: Viewport, percent: u16) bool {
    return view.mode == .manual and asPercent(view.zoom) == percent;
}

fn asPercent(zoom: f64) u32 {
    return @intFromFloat(@round(zoom * 100));
}

fn label(self: *ViewerWindow, cmd: Command) [:0]const u8 {
    if (cmd != .play) return cmds.label(cmd);
    return if (self.isPlaying()) "Pause" else "Play";
}

fn icon(self: *ViewerWindow, cmd: Command) [:0]const u8 {
    if (cmd == .play and self.isPlaying()) return "media-playback-pause-symbolic";
    return cmds.info(cmd).icon;
}

// ── keys ─────────────────────────────────────────────────────────

const Key = struct { keyval: c_uint, mods: c_uint, cmd: Command };

const MAX_KEYS = 48;
var key_table: [MAX_KEYS]Key = undefined;
var key_count: usize = 0;

/// Every key the command list names, parsed once.
fn keys() []const Key {
    if (key_count == 0) {
        for (0..cmds.COMMAND_COUNT) |i| {
            const cmd: Command = @enumFromInt(i);
            for (cmds.accels(cmd)) |accel| {
                const parsed = input.parseAccel(accel) orelse continue;
                if (key_count == MAX_KEYS) break;
                key_table[key_count] = .{ .keyval = parsed.keyval, .mods = parsed.mods & input.SIGNIFICANT_MODS, .cmd = cmd };
                key_count += 1;
            }
        }
    }
    return key_table[0..key_count];
}

/// The command a key runs for this kind of file. Shift does not count
/// with a plain key: it is what types `<`, `+` and a capital.
pub fn forKey(kind: cmds.Kind, keyval: c_uint, state: c.GdkModifierType) ?Command {
    const held = state & input.SIGNIFICANT_MODS;
    const lower = c.gdk_keyval_to_lower(keyval);
    for (keys()) |k| {
        if (k.keyval != keyval and k.keyval != lower) continue;
        const mods = if (k.mods == 0) held & ~@as(c_uint, c.GDK_SHIFT_MASK) else held;
        if (mods == k.mods and cmds.applies(k.cmd, kind)) return k.cmd;
    }
    return null;
}

/// The command for a key the user bound to the same thing in a terminal
/// window: text size is zoom here, and what there is to copy the picture.
pub fn forAction(action: input.Action) ?Command {
    return switch (action) {
        .font_inc => .zoom_in,
        .font_dec => .zoom_out,
        .font_reset => .actual_size,
        .copy_selection, .interrupt_or_copy => .copy_image,
        else => null,
    };
}

/// `cmd`'s key, as text for a menu or a tooltip. Space is left out where
/// it closes the window. Caller frees.
pub fn keyLabel(allocator: std.mem.Allocator, cmd: Command, closes_on_space: bool) ?[:0]u8 {
    for (cmds.accels(cmd)) |accel| {
        const parsed = input.parseAccel(accel) orelse continue;
        if (closes_on_space and (parsed.keyval == c.GDK_KEY_space or parsed.keyval == c.GDK_KEY_KP_Space)) continue;
        return input.accelLabel(allocator, parsed.keyval, parsed.mods);
    }
    return null;
}

// ── buttons ──────────────────────────────────────────────────────

/// What a button or a menu row runs. Owned by whichever of them it is.
const CommandCtx = struct {
    allocator: std.mem.Allocator,
    win: *ViewerWindow,
    cmd: Command,

    fn make(win: *ViewerWindow, cmd: Command) ?*CommandCtx {
        const ctx = win.allocator.create(CommandCtx) catch return null;
        ctx.* = .{ .allocator = win.allocator, .win = win, .cmd = cmd };
        return ctx;
    }
};

fn onCommand(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(CommandCtx, user);
    run(ctx.win, ctx.cmd);
}

fn button(win: *ViewerWindow, cmd: Command, icon_name: [*:0]const u8) *c.GtkWidget {
    const btn = iconButton(icon_name, cmds.label(cmd));
    setTip(win, btn, cmd, cmds.label(cmd));
    if (CommandCtx.make(win, cmd)) |ctx|
        _ = c.g_signal_connect_data(btn, "clicked", @ptrCast(&onCommand), @ptrCast(ctx), @ptrCast(cast.destroyCtx(CommandCtx)), c.G_CONNECT_DEFAULT);
    return btn;
}

/// A click leaves the keyboard where it is, so that Space after it does
/// not press the button again.
fn iconButton(icon_name: [*:0]const u8, text: [*:0]const u8) *c.GtkWidget {
    const btn = c.gtk_button_new().?;
    c.gtk_widget_add_css_class(btn, "image-button");
    toolbtn.setIcon(btn, btn, icon_name, text);
    c.gtk_widget_set_focus_on_click(btn, 0);
    return btn;
}

/// The name of a command with its key, for a button that has no text.
fn setTip(win: *ViewerWindow, btn: *c.GtkWidget, cmd: Command, text: [:0]const u8) void {
    const key = keyLabel(win.allocator, cmd, win.options.close_on_space);
    defer if (key) |k| win.allocator.free(k);
    var buf: [96:0]u8 = undefined;
    const tip = if (key) |k| std.fmt.bufPrintSentinel(&buf, "{s} ({s})", .{ text, k }, 0) catch text else text;
    c.gtk_widget_set_tooltip_text(btn, tip.ptr);
}

/// The header bar. It shows only what the file on show can do (`sync`).
pub const Header = struct {
    bar: *c.GtkWidget,
    /// The file's name, and under it which of the files it is. Not an
    /// AdwWindowTitle: that keeps room for five letters, which a narrow
    /// window does not have.
    name: *c.GtkLabel,
    which: *c.GtkLabel,
    /// For a window without a file, where there is nothing else to do.
    open: *c.GtkWidget,
    steps: *c.GtkWidget,
    previous: *c.GtkWidget,
    next: *c.GtkWidget,
    zoom: *c.GtkWidget,
    size: *c.GtkLabel,
    fullscreen: *c.GtkWidget,

    pub fn create(win: *ViewerWindow) Header {
        const bar = c.adw_header_bar_new().?;
        installCss(bar);
        const title = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
        c.gtk_widget_set_valign(title, c.GTK_ALIGN_CENTER);
        c.gtk_widget_add_css_class(title, "sketerm-viewer-title");
        const name = titleLabel(title, "title");
        const which = titleLabel(title, "subtitle");
        c.adw_header_bar_set_title_widget(@ptrCast(bar), title);

        const open = button(win, .open, cmds.info(.open).icon);
        const steps = linkedBox();
        const previous = button(win, .previous, cmds.info(.previous).icon);
        const next = button(win, .next, cmds.info(.next).icon);
        c.gtk_box_append(@ptrCast(steps), previous);
        c.gtk_box_append(@ptrCast(steps), next);
        c.adw_header_bar_pack_start(@ptrCast(bar), open);
        c.adw_header_bar_pack_start(@ptrCast(bar), steps);

        const menu = iconButton("open-menu-symbolic", "Menu");
        c.gtk_widget_set_tooltip_text(menu, "Main Menu");
        _ = c.g_signal_connect_data(menu, "clicked", @ptrCast(&onMenuClicked), @ptrCast(win), null, c.G_CONNECT_DEFAULT);
        const fullscreen = button(win, .fullscreen, cmds.info(.fullscreen).icon);

        // Around a number, a minus and a plus say it better than two
        // magnifying glasses that differ in one stroke.
        const zoom = linkedBox();
        const size = c.gtk_label_new("Fit").?;
        c.gtk_widget_add_css_class(size, "numeric");
        c.gtk_label_set_width_chars(@ptrCast(size), 4);
        const size_btn = c.gtk_button_new().?;
        c.gtk_widget_add_css_class(size_btn, "text-button");
        c.gtk_button_set_child(@ptrCast(size_btn), size);
        c.gtk_widget_set_focus_on_click(size_btn, 0);
        c.gtk_widget_set_tooltip_text(size_btn, "Choose a Size");
        _ = c.g_signal_connect_data(size_btn, "clicked", @ptrCast(&onSizeClicked), @ptrCast(win), null, c.G_CONNECT_DEFAULT);
        c.gtk_box_append(@ptrCast(zoom), button(win, .zoom_out, "list-remove-symbolic"));
        c.gtk_box_append(@ptrCast(zoom), size_btn);
        c.gtk_box_append(@ptrCast(zoom), button(win, .zoom_in, "list-add-symbolic"));

        // From the end inwards.
        c.adw_header_bar_pack_end(@ptrCast(bar), menu);
        c.adw_header_bar_pack_end(@ptrCast(bar), fullscreen);
        c.adw_header_bar_pack_end(@ptrCast(bar), zoom);

        return .{
            .bar = bar,
            .name = name,
            .which = which,
            .open = open,
            .steps = steps,
            .previous = previous,
            .next = next,
            .zoom = zoom,
            .size = @ptrCast(@alignCast(size)),
            .fullscreen = fullscreen,
        };
    }

    /// Follow what is on show.
    pub fn sync(self: *const Header, win: *ViewerWindow) void {
        c.gtk_widget_set_visible(self.open, @intFromBool(win.current() == null));
        c.gtk_widget_set_visible(self.steps, @intFromBool(offered(win, .next)));
        c.gtk_widget_set_sensitive(self.previous, @intFromBool(available(win, .previous)));
        c.gtk_widget_set_sensitive(self.next, @intFromBool(available(win, .next)));
        c.gtk_widget_set_visible(self.zoom, @intFromBool(offered(win, .zoom_in)));
        c.gtk_widget_set_visible(self.fullscreen, @intFromBool(offered(win, .fullscreen)));
        var buf: [48:0]u8 = undefined;
        const which: [:0]const u8 = if (offered(win, .next))
            std.fmt.bufPrintSentinel(&buf, "{d} of {d}", .{ win.index + 1, win.batch.specs.len }, 0) catch ""
        else
            "";
        c.gtk_label_set_text(self.which, which.ptr);
        c.gtk_widget_set_visible(@ptrCast(@alignCast(self.which)), @intFromBool(which.len > 0));
    }

    pub fn setName(self: *const Header, name: [:0]const u8) void {
        c.gtk_label_set_text(self.name, name.ptr);
        c.gtk_widget_set_tooltip_text(@ptrCast(@alignCast(self.name)), name.ptr);
    }

    pub fn syncFullscreen(self: *const Header, win: *ViewerWindow) void {
        const on = win.isFullscreen();
        const text: [:0]const u8 = if (on) "Leave Fullscreen" else cmds.label(.fullscreen);
        toolbtn.setIcon(self.fullscreen, self.fullscreen, if (on) "view-restore-symbolic" else cmds.info(.fullscreen).icon, text);
        setTip(win, self.fullscreen, .fullscreen, text);
    }

    pub fn setSize(self: *const Header, zoom: f64, mode: Viewport.Mode) void {
        var buf: [16:0]u8 = undefined;
        const text: [:0]const u8 = switch (mode) {
            .fit => "Fit",
            .fill => "Fill",
            .actual, .manual => std.fmt.bufPrintSentinel(&buf, "{d}%", .{asPercent(zoom)}, 0) catch "",
        };
        c.gtk_label_set_text(self.size, text.ptr);
    }
};

fn titleLabel(box: *c.GtkWidget, class: [*:0]const u8) *c.GtkLabel {
    const text = c.gtk_label_new("").?;
    c.gtk_widget_add_css_class(text, class);
    c.gtk_label_set_ellipsize(@ptrCast(text), c.PANGO_ELLIPSIZE_END);
    c.gtk_label_set_single_line_mode(@ptrCast(text), 1);
    c.gtk_box_append(@ptrCast(box), text);
    return @ptrCast(@alignCast(text));
}

/// Narrow enough for a window of 500 pixels, with large letters and
/// three window buttons too.
fn installCss(any_widget: *c.GtkWidget) void {
    cssutil.install("viewerchrome", any_widget,
        \\box.sketerm-viewer-group > button { padding-left: 2px; padding-right: 2px; }
        \\box.sketerm-viewer-group > button.text-button { padding-left: 6px; padding-right: 6px; }
        \\box.sketerm-viewer-title > label { padding-left: 2px; padding-right: 2px; }
    );
}

fn linkedBox() *c.GtkWidget {
    const box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0).?;
    c.gtk_widget_add_css_class(box, "linked");
    c.gtk_widget_add_css_class(box, "sketerm-viewer-group");
    return box;
}

// ── menus ────────────────────────────────────────────────────────

/// A row for `cmd`, unless the file on show has no use for it.
fn addRow(m: classicmenu.Menu, win: *ViewerWindow, cmd: Command) void {
    if (!offered(win, cmd)) return;
    const ctx = CommandCtx.make(win, cmd) orelse return;
    m.root.own(cast.destroyCtx(CommandCtx), @ptrCast(ctx));
    const key = keyLabel(win.allocator, cmd, win.options.close_on_space);
    defer if (key) |k| win.allocator.free(k);
    m.row(.{
        .label = label(win, cmd).ptr,
        .icon = .{ .name = icon(win, cmd).ptr },
        .key = if (key) |k| k.ptr else null,
        .checked = checked(win, cmd),
        .enabled = available(win, cmd),
    }, &onCommand, @ptrCast(ctx));
}

fn addSections(m: classicmenu.Menu, win: *ViewerWindow, sections: []const cmds.Section) void {
    for (sections) |section| {
        const at = if (section.joined) m else m.section();
        var n: usize = 0;
        for (section.rows) |cmd| n += @intFromBool(offered(win, cmd));
        const into = if (section.submenu != null and n > 1) at.submenuIcon(section.submenu.?.ptr, .{ .name = section.icon.ptr }) else at;
        for (section.rows) |cmd| addRow(into, win, cmd);
    }
}

fn onMenuClicked(btn: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const win = cast.userData(ViewerWindow, user);
    const root = newMenu(win) orelse return;
    const m = root.top();
    addSections(m, win, &cmds.MENU);
    appmenu.appendTail(m.section(), win.allocator, @ptrCast(@alignCast(win.window)), .viewer, .{
        .bindings = win.settings.bindings.items,
        .open = &onPreferences,
        .ctx = user,
    });
    _ = appmenu.popupUnder(root, @ptrCast(@alignCast(btn)));
}

fn onPreferences(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    // The viewer has no page of its own: its settings are in Files.
    cast.userData(ViewerWindow, user).settings.openPrefs(.files);
}

const PercentCtx = struct {
    allocator: std.mem.Allocator,
    win: *ViewerWindow,
    percent: u16,
};

fn onPercent(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(PercentCtx, user);
    ctx.win.canvas.zoomTo(@as(f64, @floatFromInt(ctx.percent)) / 100);
}

fn onSizeClicked(btn: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const win = cast.userData(ViewerWindow, user);
    const root = newMenu(win) orelse return;
    const m = root.top();
    for (cmds.SIZES) |cmd| addRow(m, win, cmd);
    const fixed = m.section();
    for (cmds.PERCENTAGES) |percent| {
        const ctx = win.allocator.create(PercentCtx) catch continue;
        ctx.* = .{ .allocator = win.allocator, .win = win, .percent = percent };
        root.own(cast.destroyCtx(PercentCtx), @ptrCast(ctx));
        var buf: [8:0]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buf, "{d}%", .{percent}, 0) catch continue;
        fixed.check(text.ptr, showsPercent(win.canvas.viewport, percent), &onPercent, @ptrCast(ctx));
    }
    const anchor: *c.GtkWidget = @ptrCast(@alignCast(btn));
    _ = root.popup(anchor, 0, @floatFromInt(c.gtk_widget_get_height(anchor)));
}

/// Right-click on the picture.
pub fn attachContext(win: *ViewerWindow) void {
    const click = c.gtk_gesture_click_new();
    c.gtk_gesture_single_set_button(@ptrCast(click), 3);
    _ = c.g_signal_connect_data(click, "pressed", @ptrCast(&onRightClick), @ptrCast(win), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(win.canvas.widget(), @ptrCast(click));
}

fn onRightClick(g: *c.GtkGestureClick, _: c_int, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
    // Claim before popup — an unclaimed RELEASE reads as a click
    // outside the fresh popover and dismisses it (see menu.zig).
    _ = c.gtk_gesture_set_state(@ptrCast(@alignCast(g)), c.GTK_EVENT_SEQUENCE_CLAIMED);
    showContext(cast.userData(ViewerWindow, user), x, y);
}

/// The picture's menu for the keyboard, in the middle: a picture has no
/// caret to put it at.
pub fn showContextCentred(win: *ViewerWindow) void {
    const host = win.canvas.widget();
    showContext(win, @as(f64, @floatFromInt(c.gtk_widget_get_width(host))) / 2, @as(f64, @floatFromInt(c.gtk_widget_get_height(host))) / 2);
}

fn showContext(win: *ViewerWindow, x: f64, y: f64) void {
    const root = newMenu(win) orelse return;
    // Without a picture the main menu has the one thing left to do, Open.
    addSections(root.top(), win, if (win.current() == null) &cmds.MENU else &cmds.CONTEXT);
    _ = root.popup(win.canvas.widget(), x, y);
}

fn newMenu(win: *ViewerWindow) ?*classicmenu.Root {
    const root = classicmenu.Root.create(win.allocator) orelse return null;
    root.focus_home = .{ .cb = &focusCanvas, .ctx = @ptrCast(win) };
    return root;
}

fn focusCanvas(ctx: ?*anyopaque) void {
    _ = c.gtk_widget_grab_focus(cast.userData(ViewerWindow, ctx).canvas.widget());
}

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;

test "viewer keys: every one is known to GTK, and runs its command" {
    var named: usize = 0;
    for (0..cmds.COMMAND_COUNT) |i| named += cmds.accels(@enumFromInt(i)).len;
    try t.expectEqual(named, keys().len);
    for (std.enums.values(cmds.Kind)) |kind| {
        for (0..cmds.COMMAND_COUNT) |i| {
            const cmd: Command = @enumFromInt(i);
            const all = cmds.accels(cmd);
            if (all.len == 0 or !cmds.applies(cmd, kind)) continue;
            // The one a menu shows.
            const parsed = input.parseAccel(all[0]).?;
            try t.expectEqual(cmd, forKey(kind, parsed.keyval, parsed.mods).?);
        }
    }
}

test "viewer keys: Shift types, and any other modifier is somebody else's key" {
    try t.expectEqual(Command.seek_back_far, forKey(.media, c.GDK_KEY_less, c.GDK_SHIFT_MASK).?);
    try t.expectEqual(Command.zoom_in, forKey(.picture, c.GDK_KEY_plus, c.GDK_SHIFT_MASK).?);
    try t.expectEqual(Command.fit, forKey(.picture, c.GDK_KEY_F, c.GDK_SHIFT_MASK).?);
    // Lock and group bits are noise, not modifiers we bind on.
    try t.expectEqual(Command.fit, forKey(.picture, c.GDK_KEY_f, c.GDK_LOCK_MASK).?);
    try t.expect(forKey(.picture, c.GDK_KEY_f, c.GDK_CONTROL_MASK) == null);
    try t.expect(forKey(.picture, c.GDK_KEY_Left, c.GDK_ALT_MASK) == null);
    try t.expect(forKey(.picture, c.GDK_KEY_c, c.GDK_CONTROL_MASK | c.GDK_SHIFT_MASK) == null);
}

test "viewer keys: a key belongs to the kinds of file that can use it" {
    try t.expectEqual(Command.reload, forKey(.picture, c.GDK_KEY_r, 0).?);
    try t.expectEqual(Command.reload, forKey(.text, c.GDK_KEY_R, c.GDK_SHIFT_MASK).?);
    try t.expectEqual(Command.restart, forKey(.media, c.GDK_KEY_r, 0).?);
    try t.expectEqual(Command.reload, forKey(.media, c.GDK_KEY_F5, 0).?);
    // The text view has a selection of its own to copy.
    try t.expectEqual(Command.copy_image, forKey(.picture, c.GDK_KEY_c, c.GDK_CONTROL_MASK).?);
    try t.expect(forKey(.text, c.GDK_KEY_c, c.GDK_CONTROL_MASK) == null);
    try t.expect(forKey(.picture, c.GDK_KEY_space, 0) == null);
    try t.expect(forKey(.nothing, c.GDK_KEY_F11, 0) == null);
}

test "viewer keys: where Space closes the window, a menu shows the other key" {
    const space = keyLabel(t.allocator, .play, false).?;
    defer t.allocator.free(space);
    try t.expectEqualStrings("Space", space);
    const other = keyLabel(t.allocator, .play, true).?;
    defer t.allocator.free(other);
    try t.expectEqualStrings("K", other);
}
