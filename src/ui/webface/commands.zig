//! What the browser's commands (`web/commands.zig`) do on a page, which
//! can act right now, and which keys run them. The key handlers, the
//! menus and the toolbar all come here, so a command behaves the same
//! from each.

const std = @import("std");
const c = @import("../../c.zig").c;
const cast = @import("../../util/cast.zig");
const platform = @import("../../util/platform.zig");
const cmds = @import("../../web/commands.zig");
const KeybindEntry = @import("../../config.zig").KeybindEntry;
const classicmenu = @import("../browser/classicmenu.zig");
const commandcat = @import("../commandcat.zig");
const input = @import("../input.zig");
const toolbtn = @import("../toolbtn.zig");
const websession = @import("../websession.zig");
const webfull = @import("../webfull.zig");
const webframe = @import("../webframe.zig");
const webhistory = @import("../webhistory.zig");
const webroute = @import("../../web/route.zig");
const webstore = @import("../webstore.zig");
const webuserscripts = @import("../webuserscripts.zig");
const urlhost = @import("../../web/urlhost.zig");
const window_mod = @import("../window.zig");
const Window = window_mod.Window;
const WebFace = @import("../webface.zig").WebFace;
const focusWithin = @import("../webface.zig").focusWithin;
const logActionError = window_mod.logActionError;

pub const Command = cmds.Command;

/// Run `cmd` on this page. Closing the tab frees the page: nothing may
/// touch `self` afterwards.
pub fn run(self: *WebFace, cmd: Command) void {
    const win = self.ownerWindow() orelse return;
    switch (cmd) {
        .address => focusAddress(self),
        .back, .forward, .reload, .reload_no_cache => {
            leaveAddress(self);
            switch (cmd) {
                .back => self.navAction(.back),
                .forward => self.navAction(.forward),
                .reload_no_cache => self.navAction(.reload_no_cache),
                else => self.reload(),
            }
        },

        .new_tab => newTab(self, win),
        .new_incognito_tab => win.newIncognitoWebTab() catch |err| logActionError("new_incognito_web_tab", err),
        .new_window => _ = win.openWebWindow(&.{}, null) catch |err| return logActionError("open_web_window", err),
        .close_tab => if (self.group()) |g| g.closePage(self, g.closePolicy()),
        .reopen_tab => websession.reopen(win),

        .find => self.openFind(),
        .zoom_in => self.zoomStep(1),
        .zoom_out => self.zoomStep(-1),
        .zoom_reset => self.zoomReset(),
        .full_screen => webfull.toggle(self),
        .reader => self.toggleReader(),
        .print => self.printPage(),
        .print_pdf => self.printToPdf(),
        .copy_address => if (self.url) |u| self.copyText(u),
        .bookmark => self.toggleBookmark(),
        .fill_password => self.fillPassword(),
        .allow_popups => toggleSitePopups(self),
        .site_style => editSiteStyle(self, win),

        .bookmarks => webhistory.openBookmarks(win, self.pane),
        .history => webhistory.openHistory(win, self.pane),
        .downloads => toggleDownloads(self),
        .containers => @import("../webcontainers.zig").openManager(win),
        .extensions => window_mod.dispatchAction(win, .web_extensions),
        .userscripts => window_mod.dispatchAction(win, .web_userscripts),
        .filter_lists => window_mod.dispatchAction(win, .web_filter_lists),
        .devtools => self.openDevTools(),
        .show_shell => self.showShell(),
    }
}

/// Whether `cmd` has something to act on; without it, its row is greyed
/// out: what a browser CAN do stays in sight.
pub fn available(self: *WebFace, cmd: Command) bool {
    return switch (cmd) {
        .back => self.can_back,
        .forward => self.can_fwd,
        .copy_address, .bookmark => self.url != null,
        .reopen_tab => websession.canReopen(),
        // Both are kept for a site, which about:blank is not.
        .allow_popups, .site_style => self.nav_origin != null,
        // The strip shows itself when a download starts; this is how it
        // comes back.
        .downloads => self.downloads.items.len != 0,
        .extensions => self.cl.has(.webext) and !self.cl.isRemote(),
        .show_shell => self.pane != null,
        else => if (windowAction(cmd)) |action| canAct(self, action) else true,
    };
}

/// Whether `action` has something to act on in this page now. The menu of
/// the pane around it and the palette ask here too.
pub fn canAct(self: *const WebFace, action: input.Action) bool {
    const route = webroute.Choice.fromKind(self.routeSpec().kind);
    return switch (action) {
        .copy_selection, .paste_clipboard => self.view_live and self.cl.has(.clipboard),
        .font_reset => self.zoom_x100 != 0,
        .web_hints => self.view_live,
        .web_reader => self.view_live or self.reader_active,
        .web_devtools => self.devToolsRefusal() == null,
        .web_print => self.canPrint(),
        .web_print_pdf => self.canPrintPdf(),
        .web_fill_password => self.view_live and self.url != null,
        // An inspector and an assistant's page cannot move.
        .web_route_menu => !self.borrowed(),
        .web_route_direct => !self.borrowed() and route != .direct,
        .web_route_tor => !self.borrowed() and route != .tor,
        else => true,
    };
}

/// Whether what `cmd` turns on is on; null for one that turns on nothing.
pub fn checked(self: *WebFace, cmd: Command) ?bool {
    return switch (cmd) {
        .reader => self.reader_active,
        .full_screen => webfull.isOn(self),
        .bookmark => self.bookmark_id != 0,
        .allow_popups => self.site_popup == .allow,
        // A mark while the strip shows; the row that finds it has its icon.
        .downloads => if (c.gtk_widget_get_visible(self.dl_strip) != 0) true else null,
        else => null,
    };
}

fn label(self: *WebFace, cmd: Command) [:0]const u8 {
    if (cmd == .extensions and self.cl.isRemote()) return "Extensions (local browsers only)";
    return cmds.label(cmd);
}

/// Whether `cmd` is for this page's window at all. A menu leaves the
/// others out.
fn offered(self: *WebFace, cmd: Command) bool {
    if (!cmds.belongs(cmd, place())) return false;
    return switch (cmd) {
        // A popup is one page in a window without tabs.
        .new_tab, .new_incognito_tab, .reopen_tab, .containers => if (self.ownerWindow()) |win| !win.popup_window else false,
        else => true,
    };
}

/// Whether the keys of an offered command are the browser's. An inspector
/// and a page this window only watches have no address bar: the keys for
/// that go to what they show.
fn takesKeys(self: *WebFace, cmd: Command) bool {
    return switch (cmd) {
        .address, .back, .forward, .reload, .reload_no_cache, .bookmark => !self.borrowed(),
        else => true,
    };
}

pub fn place() cmds.Place {
    return if (Window.webIdentity()) .browser else .terminal;
}

// ── keys ─────────────────────────────────────────────────────────

const Key = struct { keyval: c_uint, mods: c_uint, cmd: Command };

const MAX_KEYS = 40;
var key_table: [MAX_KEYS]Key = undefined;
var key_count: usize = 0;

/// Every key the command list names, parsed once.
fn keys() []const Key {
    if (key_count == 0) {
        for (0..cmds.COMMAND_COUNT) |i| {
            const cmd: Command = @enumFromInt(i);
            for (cmds.accels(cmd, .browser)) |accel| {
                const parsed = input.parseAccel(accel) orelse continue;
                if (key_count == MAX_KEYS) break;
                key_table[key_count] = .{ .keyval = parsed.keyval, .mods = parsed.mods & input.SIGNIFICANT_MODS, .cmd = cmd };
                key_count += 1;
            }
        }
    }
    return key_table[0..key_count];
}

/// The command a key runs in such a window. Shift does not count with a
/// digit or a sign: on many keyboards it is what types them.
pub fn forKey(where: cmds.Place, keyval: c_uint, state: c.GdkModifierType) ?Command {
    const lower = c.gdk_keyval_to_lower(keyval);
    const has_case = lower != c.gdk_keyval_to_upper(keyval);
    var held = state & input.SIGNIFICANT_MODS;
    if (!has_case and c.gdk_keyval_to_unicode(keyval) != 0) held &= ~@as(c_uint, c.GDK_SHIFT_MASK);
    for (keys()) |k| {
        if (k.keyval == lower and k.mods == held and cmds.accels(k.cmd, where).len > 0) return k.cmd;
    }
    return null;
}

/// The window action that does the same as `cmd`, whose key then works
/// here too.
fn windowAction(cmd: Command) ?input.Action {
    return switch (cmd) {
        .new_tab => .new_web_tab,
        .new_incognito_tab => .new_incognito_web_tab,
        .reopen_tab => .restore_closed_tab,
        .find => .search_open,
        .zoom_in => .font_inc,
        .zoom_out => .font_dec,
        .zoom_reset => .font_reset,
        .reader => .web_reader,
        .print => .web_print,
        .print_pdf => .web_print_pdf,
        .fill_password => .web_fill_password,
        .bookmarks => .web_bookmarks,
        .history => .web_history,
        .extensions => .web_extensions,
        .userscripts => .web_userscripts,
        .filter_lists => .web_filter_lists,
        .devtools => .web_devtools,
        .show_shell => .toggle_web_face,
        else => null,
    };
}

/// The window action whose default key `cmd` takes over a page: these are
/// the keys of every browser, and what they lose has its menu row.
fn shadowed(cmd: Command) ?input.Action {
    return switch (cmd) {
        .reload_no_cache => .split_v,
        .reopen_tab => .new_tab,
        .devtools => .toggle_pin_tab,
        else => null,
    };
}

/// The key table of the window around a page.
pub const WindowKeys = struct {
    bindings: []const input.Binding = &.{},
    /// The entries of `bindings` the user wrote himself.
    configured: []const KeybindEntry = &.{},

    fn of(self: *WebFace) WindowKeys {
        const win = self.ownerWindow() orelse return .{};
        return .{ .bindings = win.bindings.items, .configured = win.config.keybinds.items };
    }

    /// The window action that gets a key before `cmd` does, or before
    /// the page when no command has that key.
    fn claim(self: WindowKeys, cmd: ?Command, keyval: c_uint, state: c.GdkModifierType) ?input.Action {
        const action = input.matchWithDefaults(self.bindings, keyval, state) orelse return null;
        if (cmd == null or shadowed(cmd.?) != action) return action;
        for (self.configured) |kb| if (input.actionFromName(kb.name) == action) return action;
        return null;
    }

    /// Whether pressing this key of `cmd` does what `cmd` does.
    pub fn works(self: WindowKeys, cmd: Command, keyval: c_uint, mods: c_uint) bool {
        const action = self.claim(cmd, keyval, mods) orelse return true;
        return action == windowAction(cmd);
    }
};

/// A key pressed on the page, in its reader or in one of its bars.
/// @return null for a key that is not ours. Else the page may have been
///         closed and freed: touch nothing of `self`.
pub fn pressed(self: *WebFace, keyval: c_uint, state: c.GdkModifierType) ?c.gboolean {
    if (keyval == c.GDK_KEY_Escape and webfull.escape(self)) return 1;
    const cmd: ?Command = if (forKey(place(), keyval, state)) |found|
        (if (offered(self, found) and takesKeys(self, found)) found else null)
    else
        null;
    if (WindowKeys.of(self).claim(cmd, keyval, state)) |action| {
        if (inFocusedText(self, action)) return 1;
        if (self.pane) |pane| if (pane.input_ctx) |ictx| return input.runAction(ictx, action);
    }
    run(self, cmd orelse return null);
    return 1;
}

/// Whether the page is asked about a key pressed on it before `pressed`
/// runs its command, which `keyUnused` then does.
pub fn pageFirst(self: *WebFace, keyval: c_uint, state: c.GdkModifierType) bool {
    if (!self.view_live or !self.cl.has(.key_unused)) return false;
    const cmd = forKey(place(), keyval, state) orelse return false;
    if (!cmds.info(cmd).page_first or !offered(self, cmd)) return false;
    // A key the user gave to a window action is that action's.
    return WindowKeys.of(self).works(cmd, keyval, state);
}

/// The page left a key of `pageFirst` alone.
pub fn keyUnused(self: *WebFace, keyval: c_uint, mods: u32) void {
    if (self.widgets_dead or focusWidget(self) != self.view_area) return;
    _ = pressed(self, keyval, webframe.stateFromMods(mods));
}

/// The window's copy and paste, on the text the keyboard is in when that
/// is not the page: the address, a search, the reader's article.
fn inFocusedText(self: *WebFace, action: input.Action) bool {
    const name: [*:0]const u8 = switch (action) {
        .paste_clipboard => "clipboard.paste",
        .copy_selection, .interrupt_or_copy => "clipboard.copy",
        .select_all => "selection.select-all",
        else => return false,
    };
    const focus = focusWidget(self) orelse return false;
    if (focus == self.view_area) return false;
    return c.gtk_widget_activate_action(focus, name, null) != 0;
}

fn focusWidget(self: *WebFace) ?*c.GtkWidget {
    return c.gtk_root_get_focus(c.gtk_widget_get_root(self.root_box) orelse return null);
}

/// Whether the keyboard is on the page or in one of its bars. An open
/// menu or popover has it to itself.
fn hasKeyboard(self: *WebFace) bool {
    const focus = focusWidget(self) orelse return false;
    return c.gtk_widget_get_native(focus) == c.gtk_widget_get_native(self.root_box);
}

/// A key that nothing under the page's box used: one typed in a bar, or
/// one the page itself could not take. In BUBBLE phase, so that a text
/// field has its own keys first.
pub fn onBarKey(
    _: *c.GtkEventControllerKey,
    keyval: c_uint,
    _: c_uint,
    state: c.GdkModifierType,
    user: ?*anyopaque,
) callconv(.c) c.gboolean {
    const self: *WebFace = @ptrCast(@alignCast(user.?));
    if (!hasKeyboard(self)) return 0;
    // The suggestions under the bar have had their Escape by now.
    if (keyval == c.GDK_KEY_Escape and focusWithin(self.entry)) {
        leaveAddress(self);
        return 1;
    }
    return pressed(self, keyval, state) orelse 0;
}

/// The window's tab keys, in CAPTURE phase: a text field would keep
/// Ctrl+Shift+T, which turns its writing direction round.
pub fn onTabKey(
    _: *c.GtkEventControllerKey,
    keyval: c_uint,
    _: c_uint,
    state: c.GdkModifierType,
    user: ?*anyopaque,
) callconv(.c) c.gboolean {
    const self: *WebFace = @ptrCast(@alignCast(user.?));
    // Link hints own the keyboard outright.
    if (self.hints_active or !hasKeyboard(self)) return 0;
    const pane = self.pane orelse return 0;
    const ictx = pane.input_ctx orelse return 0;
    const action = input.matchWithDefaults(ictx.bindings, keyval, state) orelse return 0;
    if (forKey(place(), keyval, state)) |cmd| {
        if (cmd == .reopen_tab and offered(self, cmd) and WindowKeys.of(self).claim(cmd, keyval, state) == null) {
            run(self, cmd);
            return 1;
        }
    }
    return switch (action) {
        .new_tab, .close_tab, .next_tab, .prev_tab => input.runAction(ictx, action),
        else => 0,
    };
}

/// The key that runs `cmd` on this page, as text for a menu or a
/// tooltip. Caller frees.
pub fn keyLabel(self: *WebFace, cmd: Command) ?[:0]u8 {
    const table = WindowKeys.of(self);
    for (cmds.accels(cmd, place())) |accel| {
        const key = input.parseAccel(accel) orelse continue;
        if (table.works(cmd, key.keyval, key.mods)) return input.accelLabel(self.allocator, key.keyval, key.mods);
    }
    return input.actionKey(self.allocator, table.bindings, windowAction(cmd) orelse return null);
}

/// The key that does what `action` does while this page is in front, as
/// the page's own menu shows it. Caller frees.
pub fn actionKeyLabel(self: *WebFace, action: input.Action) ?[:0]u8 {
    for (std.enums.values(Command)) |cmd| if (windowAction(cmd) == action) return keyLabel(self, cmd);
    return input.actionKey(self.allocator, WindowKeys.of(self).bindings, action);
}

/// `text` with the key of `cmd` behind it, for a button's tooltip.
pub fn tip(self: *WebFace, buf: []u8, cmd: Command, text: [:0]const u8) [:0]const u8 {
    const key = keyLabel(self, cmd);
    defer if (key) |k| self.allocator.free(k);
    return toolbtn.tipWithKey(buf, text, key);
}

/// Name the keys on the toolbar. Runs with every change of what the
/// buttons can do: a page is not in its window yet when they are made,
/// and the window's key table has a say in it.
pub fn syncTips(self: *WebFace) void {
    var buf: [96]u8 = undefined;
    c.gtk_widget_set_tooltip_text(self.back_btn, tip(self, &buf, .back, "Back").ptr);
    c.gtk_widget_set_tooltip_text(self.fwd_btn, tip(self, &buf, .forward, "Forward").ptr);
    c.gtk_widget_set_tooltip_text(self.reload_btn, if (self.loading) "Stop" else tip(self, &buf, .reload, "Reload").ptr);
}

// ── menu rows ────────────────────────────────────────────────────

const RowCtx = struct { allocator: std.mem.Allocator, face: *WebFace, cmd: Command };

fn onRow(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(RowCtx, user);
    run(ctx.face, ctx.cmd);
}

/// A row for `cmd`: name, icon or check mark, and key.
pub fn addRow(m: classicmenu.Menu, self: *WebFace, cmd: Command) void {
    if (!offered(self, cmd)) return;
    const ctx = self.allocator.create(RowCtx) catch return;
    ctx.* = .{ .allocator = self.allocator, .face = self, .cmd = cmd };
    m.root.own(cast.destroyCtx(RowCtx), @ptrCast(ctx));
    const key = keyLabel(self, cmd);
    defer if (key) |k| self.allocator.free(k);
    m.row(.{
        .label = label(self, cmd).ptr,
        .icon = .{ .name = cmds.info(cmd).icon.ptr },
        .key = if (key) |k| k.ptr else null,
        .checked = checked(self, cmd),
        .enabled = available(self, cmd),
    }, &onRow, @ptrCast(ctx));
}

// ── what the longer ones do ──────────────────────────────────────

fn focusAddress(self: *WebFace) void {
    webfull.showBars(self);
    _ = c.gtk_widget_grab_focus(self.entry);
    c.gtk_editable_select_region(@ptrCast(self.entry), 0, -1);
}

/// Put the keyboard on the page, as Enter in the address bar does, and
/// the page's address over what was typed there.
fn leaveAddress(self: *WebFace) void {
    if (!focusWithin(self.entry)) return;
    _ = c.gtk_widget_grab_focus(self.view_area);
    self.showAddress();
}

/// A blank tab: a page of this browser while the sidebar lists those,
/// else a tab of the window.
fn newTab(self: *WebFace, win: *Window) void {
    if (win.browserPagesInSidebar()) if (self.group()) |g| {
        _ = g.newBlankPage(self) catch |err| logActionError("new_web_page", err);
        return;
    };
    win.newWebTab() catch |err| logActionError("new_web_tab", err);
}

/// Allow popups on this site, or leave them to the general setting
/// again. The next popup obeys, without a reload.
fn toggleSitePopups(self: *WebFace) void {
    if (self.nav_origin == null) return;
    self.site_popup = if (self.site_popup == .allow) .inherit else .allow;
    self.pushPopupPolicy();
    if (self.storeOrigin()) |origin|
        webstore.siteSetPopup(self.allocator, origin, if (self.site_popup == .allow) "allow" else "");
}

/// A style is kept for the host, so http and https share one.
fn editSiteStyle(self: *WebFace, win: *Window) void {
    const host = urlhost.hostOf(self.nav_origin orelse return, urlhost.site);
    if (host.len > 0) webuserscripts.openSiteStyle(win, host);
}

fn toggleDownloads(self: *WebFace) void {
    c.gtk_widget_set_visible(self.dl_strip, @intFromBool(c.gtk_widget_get_visible(self.dl_strip) == 0));
}

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;

test "web keys: every one is known to GTK, and runs its command" {
    var named: usize = 0;
    for (0..cmds.COMMAND_COUNT) |i| named += cmds.accels(@enumFromInt(i), .browser).len;
    try t.expectEqual(named, keys().len);
    for ([_]cmds.Place{ .browser, .terminal }) |where| for (0..cmds.COMMAND_COUNT) |i| {
        const cmd: Command = @enumFromInt(i);
        for (cmds.accels(cmd, where)) |accel| {
            const key = input.parseAccel(accel).?;
            try t.expectEqual(cmd, forKey(where, key.keyval, key.mods).?);
        }
    };
}

test "web keys: Shift types a sign, and is part of a key with a letter" {
    const ctrl = c.GDK_CONTROL_MASK;
    const shift = c.GDK_SHIFT_MASK;
    try t.expectEqual(Command.zoom_in, forKey(.terminal, c.GDK_KEY_plus, ctrl | shift).?);
    try t.expectEqual(Command.zoom_reset, forKey(.terminal, c.GDK_KEY_0, ctrl | shift).?);
    try t.expectEqual(Command.reload, forKey(.terminal, c.GDK_KEY_r, ctrl).?);
    try t.expectEqual(Command.reload_no_cache, forKey(.terminal, c.GDK_KEY_R, ctrl | shift).?);
    try t.expectEqual(Command.reload_no_cache, forKey(.terminal, c.GDK_KEY_F5, ctrl).?);
    try t.expect(forKey(.terminal, c.GDK_KEY_F5, shift) == null);
    // Caps Lock is no modifier we bind on.
    try t.expectEqual(Command.new_tab, forKey(.terminal, c.GDK_KEY_T, ctrl | c.GDK_LOCK_MASK).?);
    try t.expect(forKey(.browser, c.GDK_KEY_t, 0) == null);
    try t.expect(forKey(.browser, c.GDK_KEY_t, ctrl | c.GDK_ALT_MASK) == null);
    // A terminal window has no such window to open.
    try t.expectEqual(Command.new_window, forKey(.browser, c.GDK_KEY_n, ctrl).?);
    try t.expect(forKey(.terminal, c.GDK_KEY_n, ctrl) == null);
}

test "web keys: a default of the window takes one only to do the same" {
    for ([_][]const input.Binding{ &input.linux_default_bindings, &input.macos_default_bindings }) |table| {
        const window: WindowKeys = .{ .bindings = table };
        for (keys()) |k| {
            errdefer std.debug.print("{s}\n", .{@tagName(k.cmd)});
            try t.expect(window.works(k.cmd, k.keyval, k.mods));
        }
    }
}

test "web keys: one the user gave to the window is the window's" {
    var bindings: std.ArrayList(input.Binding) = .empty;
    defer bindings.deinit(t.allocator);
    const configured = [_]KeybindEntry{
        .{ .name = "split_v", .accel = "<Control><Shift>r" },
        .{ .name = "command_palette", .accel = "<Control>l" },
    };
    input.rebuildBindings(&bindings, t.allocator, &configured);
    const window: WindowKeys = .{ .bindings = bindings.items, .configured = &configured };
    const ctrl = c.GDK_CONTROL_MASK;
    try t.expectEqual(input.Action.split_v, window.claim(.reload_no_cache, c.GDK_KEY_r, ctrl | c.GDK_SHIFT_MASK).?);
    try t.expectEqual(input.Action.command_palette, window.claim(.address, c.GDK_KEY_l, ctrl).?);
    try t.expect(!window.works(.address, c.GDK_KEY_l, ctrl) and window.works(.address, c.GDK_KEY_F6, 0));
    try t.expect(window.claim(.reload_no_cache, c.GDK_KEY_F5, ctrl) == null);
    // A key of no command is the window's, or the page's.
    const close_mods = if (platform.is_macos) c.GDK_META_MASK else ctrl | c.GDK_SHIFT_MASK;
    try t.expectEqual(input.Action.close_tab, window.claim(null, c.GDK_KEY_W, close_mods) orelse return error.NoAction);
    try t.expect(window.claim(null, c.GDK_KEY_a, ctrl) == null);
}

test "web commands: the palette calls them what the menu calls them" {
    var rows: usize = 0;
    for (0..cmds.COMMAND_COUNT) |i| {
        const cmd: Command = @enumFromInt(i);
        const action = windowAction(cmd) orelse continue;
        for (commandcat.curated) |row| {
            if (row.kind != .action or row.action != action or !row.on.eql(.initOne(.web))) continue;
            try t.expectEqualStrings(cmds.label(cmd), row.title);
            try t.expectEqualStrings(cmds.info(cmd).icon, row.icon);
            rows += 1;
        }
    }
    try t.expect(rows >= 9);
}
