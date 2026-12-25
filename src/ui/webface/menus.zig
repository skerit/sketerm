//! The face's menus: the page context menu (with the clipboard verbs it
//! offers) and the toolbar's main menu. Split out of `webface.zig`; the
//! `WebFace` methods are free functions taking `*WebFace`, re-exported
//! from `WebFace` by name. The rows that act on the page as a whole are
//! commands (`commands.zig`).

const std = @import("std");
const appmenu = @import("../appmenu.zig");
const c = @import("../../c.zig").c;
const cast = @import("../../util/cast.zig");
const classicmenu = @import("../browser/classicmenu.zig");
const clipboard = @import("../clipboard.zig");
const cmds = @import("../../web/commands.zig");
const commands = @import("commands.zig");
const proto = @import("../../web/protocol.zig");
const suggest = @import("../../util/suggest.zig");
const tabchrome = @import("../tabchrome.zig");
const host_mod = @import("../webface.zig");
const PasteCtx = host_mod.PasteCtx;
const WebFace = host_mod.WebFace;
const containerForHost = host_mod.containerForHost;
const containers = host_mod.containers;
const hostOfUrl = host_mod.hostOfUrl;
const onWebPasteRead = host_mod.onWebPasteRead;
const searchTemplate = host_mod.searchTemplate;
const setSiteContainer = host_mod.setSiteContainer;

// ---- context menu ----------------------------------------------

/// What a menu's rows act on; owned by the menu Root (freed when the
/// popover dies), never by the rows.
pub const MenuCtx = struct {
    allocator: std.mem.Allocator,
    face: *WebFace,
    link: ?[]u8 = null,
    image: ?[]u8 = null,
    sel: ?[]u8 = null,
    /// Where the click was, in the page.
    x: i32 = 0,
    y: i32 = 0,
};

pub fn freeMenuCtx(user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    if (ctx.link) |l| ctx.allocator.free(l);
    if (ctx.image) |i| ctx.allocator.free(i);
    if (ctx.sel) |s| ctx.allocator.free(s);
    ctx.allocator.destroy(ctx);
}

/// The helper suppressed the engine's menu and reported the hit
/// test; show ours at the reported page position.
pub fn onContextMenu(self: *WebFace, ev: proto.EvContextMenu) void {
    if (self.widgets_dead) return;
    // Not on an inspector pane: our menu's verbs (Back, Reload,
    // Copy Page URL) would act on the DEVTOOLS browser, which is
    // never what a right-click inside the inspector means. An
    // observed page under control is the assistant's page driven
    // by this user, and those verbs mean exactly that.
    if (self.borrowed() and !self.observed) return;
    const root = classicmenu.Root.create(self.allocator) orelse return;
    const ctx = self.allocator.create(MenuCtx) catch {
        root.destroy();
        return;
    };
    ctx.* = .{ .allocator = self.allocator, .face = self, .x = ev.x, .y = ev.y };
    if (ev.flags & proto.ctx_flag_link != 0 and ev.link_url.len != 0)
        ctx.link = self.allocator.dupe(u8, ev.link_url) catch null;
    if (ev.flags & proto.ctx_flag_image != 0 and ev.src_url.len != 0)
        ctx.image = self.allocator.dupe(u8, ev.src_url) catch null;
    if (ev.flags & proto.ctx_flag_selection != 0 and ev.selection_text.len != 0)
        ctx.sel = self.allocator.dupe(u8, ev.selection_text) catch null;
    root.own(freeMenuCtx, ctx);

    const m = root.top();
    const field = ev.flags & proto.ctx_flag_editable != 0;
    const targeted = ctx.link != null or ctx.image != null or ctx.sel != null or field;
    const can_save = canSave(self);
    if (!targeted) {
        // Plain page: Firefox's icon-only navigation strip up top.
        // A targeted menu (link / image / selection) instead LEADS
        // with what was clicked, exactly like Firefox.
        m.custom(buildNavStrip(self, root));
    }
    if (ctx.link != null) {
        const links = m.section();
        links.itemIcon("Open Link in New Tab", .{ .name = "tab-new-symbolic" }, &onMenuOpenLink, ctx);
        if (@import("../window.zig").Window.webIdentity()) links.itemIcon("Open Link in New Window", .{ .name = "window-new-symbolic" }, &onMenuOpenLinkWindow, ctx);
        if (hasContainers()) addContainerTabs(self, links.submenuIcon("Open Link in Container", CONTAINER_ICON), ctx.link);
        links.itemIconEnabled("Save Link As\u{2026}", .{ .name = "document-save-symbolic" }, can_save, &onMenuSaveLink, ctx);
        links.itemIcon("Copy Link URL", .{ .name = "edit-copy-symbolic" }, &onMenuCopyLink, ctx);
    }
    if (ctx.image != null) {
        const imgs = m.section();
        imgs.itemIcon("Open Image in New Tab", .{ .name = "image-x-generic-symbolic" }, &onMenuOpenImage, ctx);
        imgs.itemIconEnabled("Save Image As\u{2026}", .{ .name = "document-save-symbolic" }, can_save, &onMenuSaveImage, ctx);
        imgs.itemIcon("Copy Image URL", .{ .name = "edit-copy-symbolic" }, &onMenuCopyImage, ctx);
    }
    if (field) {
        const edit = m.section();
        const can = self.cl.has(.clipboard);
        edit.itemIconEnabled("Cut", .{ .name = "edit-cut-symbolic" }, can and ctx.sel != null, &onMenuCut, ctx);
        edit.itemIconEnabled("Copy", .{ .name = "edit-copy-symbolic" }, ctx.sel != null, &onMenuCopySelection, ctx);
        edit.itemIconEnabled("Paste", .{ .name = "edit-paste-symbolic" }, can, &onMenuPaste, ctx);
        commands.addRow(edit, self, .fill_password);
    }
    if (ctx.sel) |sel| {
        const seln = m.section();
        if (!field) seln.itemIcon("Copy", .{ .name = "edit-copy-symbolic" }, &onMenuCopySelection, ctx);
        // `Search the Web for "…"`, quoting a short prefix of the
        // selection the way Firefox does.
        var lbuf: [96]u8 = undefined;
        var short = sel;
        if (short.len > 32) {
            var end: usize = 32;
            while (end > 0 and (short[end] & 0xC0) == 0x80) end -= 1;
            short = short[0..end];
        }
        const label: [*:0]const u8 = if (std.fmt.bufPrintSentinel(
            &lbuf,
            "Search the Web for \"{s}{s}\"",
            .{ short, if (short.len < sel.len) "\u{2026}" else "" },
            0,
        )) |l| l.ptr else |_| "Search the Web for Selection";
        seln.itemIcon(label, .{ .name = "edit-find-symbolic" }, &onMenuSearchSelection, ctx);
    }
    // What the page as a whole has is a click beside it away, and in the
    // main menu.
    if (!targeted) {
        for (CONTEXT) |section| {
            _ = m.section();
            for (section) |cmd| commands.addRow(m, self, cmd);
        }
        if (hasContainers()) addContainerTabs(self, m.submenuIcon("New Tab in Container", CONTAINER_ICON), null);
        commands.addRow(m, self, .containers);
        if (keptContainers(self)) addAlwaysOpen(self, m.submenuIcon("Always Open This Site In", CONTAINER_ICON), .bare);
    }
    m.section().itemIconEnabled("Inspect", .{ .name = cmds.info(.devtools).icon.ptr }, self.devToolsRefusal() == null, &onMenuInspect, ctx);

    const x: f64 = @floatFromInt(ev.x + @as(i32, self.snap_dx));
    const y: f64 = @floatFromInt(ev.y + @as(i32, self.snap_dy));
    _ = root.popup(self.view_area, x, y);
}

/// What the page's own menu has.
const CONTEXT = [_][]const cmds.Command{
    &.{ .reader, .copy_address, .bookmark, .allow_popups },
    &.{ .history, .bookmarks, .userscripts, .filter_lists, .site_style },
    &.{ .print, .print_pdf, .fill_password },
    &.{ .new_incognito_tab, .extensions },
};

// ---- containers --------------------------------------------------

const CONTAINER_ICON: classicmenu.Icon = .{ .name = "system-users-symbolic" };

const ContainerRowCtx = struct {
    allocator: std.mem.Allocator,
    face: *WebFace,
    container: u32,
    /// What to open there, borrowed from the menu; null = nothing yet.
    url: ?[]const u8 = null,

    fn make(m: classicmenu.Menu, face: *WebFace, container: u32) ?*ContainerRowCtx {
        const ctx = face.allocator.create(ContainerRowCtx) catch return null;
        ctx.* = .{ .allocator = face.allocator, .face = face, .container = container };
        m.root.own(cast.destroyCtx(ContainerRowCtx), @ptrCast(ctx));
        return ctx;
    }
};

fn hasContainers() bool {
    return containers().len > 0;
}

/// Whether there is a container this page's site can be tied to.
fn keptContainers(self: *WebFace) bool {
    if (siteHost(self) == null) return false;
    for (containers()) |*ctn| if (!ctn.ephemeral) return true;
    return false;
}

fn siteHost(self: *WebFace) ?[]const u8 {
    return hostOfUrl(self.url orelse return null);
}

/// A new tab in each container, which its colour tells apart like the
/// tabs themselves. An incognito tab is one too: its row opens another
/// tab with the same cookies.
fn addContainerTabs(self: *WebFace, m: classicmenu.Menu, url: ?[]const u8) void {
    for (containers()) |*ctn| {
        const ctx = ContainerRowCtx.make(m, self, ctn.id) orelse continue;
        ctx.url = url;
        var buf: [128]u8 = undefined;
        const disc = if (ctn.ephemeral) null else tabchrome.colorDisc(ctn.color);
        defer if (disc) |d| c.g_object_unref(d);
        const icon: classicmenu.Icon = if (disc) |d| .{ .gicon = @ptrCast(@alignCast(d)) } else .{ .name = "view-private-symbolic" };
        m.itemIcon(classicmenu.escapeLabel(ctn.name, &buf), icon, &onOpenInContainer, @ptrCast(ctx));
    }
}

fn onOpenInContainer(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(ContainerRowCtx, user);
    const win = ctx.face.ownerWindow() orelse return;
    win.newWebTabInContainer(ctx.container, ctx.url) catch |err| @import("../window.zig").logActionError("open_in_container", err);
}

/// A row for each container this page's site can always open in, with a
/// mark on the one it has. The rule is about the HOST, and about tabs
/// opened from now on (`containerForUrl`).
fn addAlwaysOpen(self: *WebFace, m: classicmenu.Menu, names: enum { bare, in_a_sentence }) void {
    const assigned = containerForHost(siteHost(self) orelse return);
    for (containers()) |*ctn| {
        if (ctn.ephemeral) continue;
        const ctx = ContainerRowCtx.make(m, self, ctn.id) orelse continue;
        var name_buf: [128]u8 = undefined;
        const name = classicmenu.escapeLabel(ctn.name, &name_buf);
        var buf: [160]u8 = undefined;
        const text = if (names == .bare) name else (std.fmt.bufPrintSentinel(&buf, "Always Open in {s}", .{std.mem.span(name)}, 0) catch continue).ptr;
        m.check(text, ctn.id == assigned, &onAlwaysOpen, @ptrCast(ctx));
    }
}

/// Choosing the container the site has already takes the rule away.
fn onAlwaysOpen(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(ContainerRowCtx, user);
    const host = siteHost(ctx.face) orelse return;
    setSiteContainer(ctx.face.allocator, host, if (containerForHost(host) == ctx.container) 0 else ctx.container);
}

// ---- clipboard ---------------------------------------------------

pub fn copyText(self: *WebFace, text: []const u8) void {
    if (self.widgets_dead) return;
    clipboard.copyText(self.allocator, self.root_box, text);
}

/// Whether the page's helper can fetch an address into a file here.
fn canSave(self: *const WebFace) bool {
    return self.view_live and !self.cl.observer and self.cl.has(.downloads) and self.cl.has(.download_start);
}

/// Download `url` like a link the page itself offers for it.
fn save(self: *WebFace, url: []const u8) void {
    if (canSave(self)) self.cl.post(proto.DownloadStart{ .view = self.view, .req = 0, .url = url });
}

/// Read the system clipboard and push the TEXT to the helper.
///
/// The engine cannot read the session selection itself (see
/// `CAP_CLIPBOARD`), so the client is the only one who can. The
/// read is async, and this face may be gone a main-loop turn later:
/// the context therefore carries `(*Client, view id)` and NEVER a
/// `*WebFace`, resolved through `faceByViewOn` when the text lands.
/// The client is the fence — it is never freed.
/// @return false when no helper can take it, so the pane binding
/// falls through to the terminal exactly as before.
pub fn pasteFromClipboard(self: *WebFace) bool {
    if (!self.view_live or !self.cl.has(.clipboard)) return false;
    const ctx = self.allocator.create(PasteCtx) catch return false;
    ctx.* = .{ .allocator = self.allocator, .cl = self.cl, .view = self.view };
    if (!clipboard.readFrom(
        self.allocator,
        clipboard.clipboardFor(self.root_box, .clipboard),
        onWebPasteRead,
        @ptrCast(ctx),
    )) {
        // readFrom's contract: a false return means the callback
        // never runs, so the context is ours to undo.
        self.allocator.destroy(ctx);
        return false;
    }
    return true;
}

/// Ask the helper for the page selection; the answer arrives as
/// `ev_clipboard_text` and is written to the system clipboard there.
/// `cut` also deletes the selection, helper-side and after the
/// answer, so the text cannot be lost to a racing delete.
pub fn copyToClipboard(self: *WebFace, cut: bool) bool {
    if (!self.view_live or !self.cl.has(.clipboard)) return false;
    self.clip_seq +%= 1;
    self.cl.post(proto.ClipboardRead{
        .view = self.view,
        .seq = self.clip_seq,
        .mode = @intFromEnum(@as(proto.ClipboardMode, if (cut) .cut else .copy)),
    });
    return true;
}

/// Firefox's icon-only Back / Forward / Reload strip: the plain
/// page menu's first row. Custom widget (classicmenu rows are
/// label rows), so its buttons pop the menu down themselves.
fn buildNavStrip(self: *WebFace, root: *classicmenu.Root) *c.GtkWidget {
    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0).?;
    c.gtk_box_set_homogeneous(@ptrCast(row), 1);
    c.gtk_widget_set_margin_top(row, 2);
    c.gtk_widget_set_margin_bottom(row, 2);
    for ([_]cmds.Command{ .back, .forward, .reload }) |cmd| {
        const ctx = self.allocator.create(NavCtx) catch continue;
        ctx.* = .{ .allocator = self.allocator, .face = self, .root = root, .cmd = cmd };
        root.own(cast.destroyCtx(NavCtx), @ptrCast(ctx));
        const btn = c.gtk_button_new_from_icon_name(cmds.info(cmd).icon.ptr);
        c.gtk_button_set_has_frame(@ptrCast(btn), 0);
        c.gtk_widget_add_css_class(btn, "flat");
        c.gtk_widget_set_hexpand(btn, 1);
        var buf: [96]u8 = undefined;
        c.gtk_widget_set_tooltip_text(btn, commands.tip(self, &buf, cmd, cmds.label(cmd)).ptr);
        c.gtk_widget_set_sensitive(btn, @intFromBool(commands.available(self, cmd)));
        _ = c.g_signal_connect_data(btn, "clicked", @ptrCast(&onNavStrip), @ptrCast(ctx), null, c.G_CONNECT_DEFAULT);
        c.gtk_box_append(@ptrCast(row), btn);
    }
    return row;
}

const NavCtx = struct {
    allocator: std.mem.Allocator,
    face: *WebFace,
    root: *classicmenu.Root,
    cmd: cmds.Command,
};

fn onNavStrip(_: ?*c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(NavCtx, user);
    // Close first, like every classicmenu row does.
    if (ctx.root.pop) |pop| c.gtk_popover_popdown(@ptrCast(pop));
    commands.run(ctx.face, ctx.cmd);
}

fn onMenuOpenImage(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    if (ctx.image) |u| ctx.face.openElsewhere(u, .link_background);
}

fn onMenuCopyImage(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    if (ctx.image) |u| ctx.face.copyText(u);
}

fn onMenuSaveImage(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    if (ctx.image) |u| save(ctx.face, u);
}

/// `ctx.sel` is the start of a long selection.
fn onMenuCopySelection(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    if (!ctx.face.copyToClipboard(false)) if (ctx.sel) |s| ctx.face.copyText(s);
}

fn onMenuCut(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    _ = cast.userData(MenuCtx, user).face.copyToClipboard(true);
}

fn onMenuPaste(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    _ = cast.userData(MenuCtx, user).face.pasteFromClipboard();
}

fn onMenuInspect(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    ctx.face.inspect(ctx.x, ctx.y);
}

fn onMenuSearchSelection(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const sel = ctx.sel orelse return;
    var buf: [2048]u8 = undefined;
    const url = suggest.searchUrl(&buf, searchTemplate(), sel) orelse return;
    ctx.face.openInNewTab(url);
}

fn onMenuCopyLink(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    if (ctx.link) |l| ctx.face.copyText(l);
}

fn onMenuOpenLink(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const link = ctx.link orelse return;
    ctx.face.openElsewhere(link, .link_background);
}

fn onMenuOpenLinkWindow(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    if (ctx.link) |link| ctx.face.openElsewhere(link, .link_window);
}

fn onMenuSaveLink(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    if (ctx.link) |link| save(ctx.face, link);
}

// ---- main menu ---------------------------------------------------

pub fn onBurger(btn: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    showBurgerMenu(cast.userData(WebFace, user), btn);
}

/// The toolbar's main menu: the browser's commands as `cmds.MENU` groups
/// them, and the end every main menu has.
pub fn showBurgerMenu(self: *WebFace, anchor: *c.GtkWidget) void {
    const win = self.ownerWindow() orelse return;
    const root = classicmenu.Root.create(self.allocator) orelse return;
    root.focus_home = .{ .cb = &focusPage, .ctx = @ptrCast(self) };
    const m = root.top();
    for (cmds.MENU) |section| addSection(self, if (section.joined) m else m.section(), section);
    // In a terminal window the last section has the shell's row already.
    appmenu.appendTail(m, self.allocator, @ptrCast(@alignCast(win.app_window)), .web, .{
        .bindings = win.bindings.items,
        .open = &onPreferences,
        .ctx = @ptrCast(self),
    });
    _ = appmenu.popupUnder(root, anchor);
}

fn addSection(self: *WebFace, m: classicmenu.Menu, section: cmds.Section) void {
    const tabs = section.each_container == .new_tab;
    // Without any container that submenu would have one row.
    const name = if (tabs and !hasContainers()) null else section.submenu;
    const into = if (name) |n| m.submenuIcon(n.ptr, .{ .name = section.icon.ptr }) else m;
    if (tabs and hasContainers()) {
        addContainerTabs(self, into, null);
        _ = into.section();
    }
    for (section.rows) |cmd| commands.addRow(into, self, cmd);
    if (section.each_container == .always_open and keptContainers(self)) addAlwaysOpen(self, into.section(), .in_a_sentence);
}

fn focusPage(ctx: ?*anyopaque) void {
    cast.userData(WebFace, ctx).focusFace();
}

fn onPreferences(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const win = cast.userData(WebFace, user).ownerWindow() orelse return;
    win.openPrefsAt(.browser);
}
