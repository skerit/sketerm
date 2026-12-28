//! Terminal-to-Window sink callbacks — bell, titles, cwd, command
//! status, notifications, progress, transfers, activity, broadcast —
//! split out of window.zig. These are the functions wirePaneSinks
//! installs on every pane terminal.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const platform = @import("../util/platform.zig");
const Screen = @import("../grid/screen.zig").Screen;
const Terminal = @import("../terminal.zig").Terminal;
const Pane = @import("pane.zig").Pane;
const clipboard = @import("clipboard.zig");
const ExitAction = @import("../config.zig").ExitAction;
const Config = @import("../config.zig").Config;
const winmod = @import("window.zig");
const Window = winmod.Window;
const tabPageForPane = winmod.tabPageForPane;
const showToast = winmod.showToast;
const tab_effects = @import("tab_effects.zig");
const tabchrome = @import("tabchrome.zig");
const remotectl = @import("remotectl.zig");
const titlefmt = @import("../util/titlefmt.zig");
const strz = @import("../util/strz.zig");
const sessname = @import("../mux/sessname.zig");

/// A pane's file transfer (upload or download) changed state: drive
/// the tab progress ring and, on completion/failure, a toast. Mirrors
/// onTermProgress' ownership.
pub fn onTermTransfer(ctx: ?*anyopaque, pane: *Pane, ev: Terminal.TransferEvent) void {
    const self = cast.userData(Window, ctx);
    const page = tabPageForPane(self, pane);
    const spec = if (pane.terminal.remote) |r| (if (r.host) |h| h else "local") else "remote";
    const host = if (self.config.domainForSpec(spec)) |d| d.name else spec;
    switch (ev.phase) {
        .started => if (page) |p| self.setTabProgress(p, 3, 0), // indeterminate
        .progress => if (page) |p| {
            const pct: u8 = if (ev.total > 0)
                @intCast(@min(@as(u64, 100), ev.sent * 100 / ev.total))
            else
                0;
            self.setTabProgress(p, if (ev.total > 0) @as(u8, 1) else @as(u8, 3), pct);
        },
        .done => {
            if (page) |p| self.setTabProgress(p, 0, 0);
            var buf: [768]u8 = undefined;
            // Upload dest is a remote path (show host); download dest is
            // the local file it saved to.
            const msg = switch (ev.dir) {
                .upload => std.fmt.bufPrint(&buf, "Uploaded {s} → {s}:{s}", .{ ev.name, host, ev.dest }) catch return,
                .download => std.fmt.bufPrint(&buf, "Downloaded {s} → {s}", .{ ev.name, ev.dest }) catch return,
            };
            showToast(self, msg);
        },
        .failed => {
            if (page) |p| self.setTabProgress(p, 0, 0);
            var buf: [768]u8 = undefined;
            const verb = switch (ev.dir) {
                .upload => "Upload",
                .download => "Download",
            };
            const msg = std.fmt.bufPrint(&buf, "{s} of {s} failed: {s}", .{ verb, ev.name, ev.message }) catch return;
            showToast(self, msg);
        },
    }
}

/// The tab label of a mux session: `⌁ name @ host`, the host by its
/// `[domain.<name>]` when one resolves to that spec (every command
/// resolves a domain before the GUI sees it, so the spec alone would
/// show `user@address` for a host its user calls by name).
/// @return null when the label does not fit `buf`.
pub fn sessionLabel(self: *Window, buf: []u8, name: []const u8, host: ?[]const u8) ?[:0]const u8 {
    return sessionLabelFor(&self.config, buf, name, host);
}

fn sessionLabelFor(config: *const Config, buf: []u8, name: []const u8, host: ?[]const u8) ?[:0]const u8 {
    const spec = host orelse return std.fmt.bufPrintSentinel(buf, "⌁ {s}", .{name}, 0) catch null;
    const shown = if (config.domainForSpec(spec)) |d| d.name else spec;
    return std.fmt.bufPrintSentinel(buf, "⌁ {s} @ {s}", .{ name, shown }, 0) catch null;
}

test "a session label names the host by its domain, else by its spec" {
    const t = std.testing;
    var cfg = try Config.loadFromBytes(t.allocator, "[domain.archdev]\nhost = skerit@10.47.1.70\n");
    defer cfg.deinit();
    var buf: [SESSION_LABEL_MAX:0]u8 = undefined;
    try t.expectEqualStrings("⌁ Hohenheim @ archdev", sessionLabelFor(&cfg, &buf, "Hohenheim", "skerit@10.47.1.70").?);
    try t.expectEqualStrings("⌁ work @ udp:skerit@10.47.1.70", sessionLabelFor(&cfg, &buf, "work", "udp:skerit@10.47.1.70").?);
    try t.expectEqualStrings("⌁ work", sessionLabelFor(&cfg, &buf, "work", null).?);
    var small: [8]u8 = undefined;
    try t.expect(sessionLabelFor(&cfg, &small, "Hohenheim", "box") == null);
}

/// The label a session named by a person keeps as its title fact, ahead
/// of whatever title its program emits; null for a minted name
/// (`sessname.isMinted`) and for an app session, whose tab follows the app.
fn namedSessionLabel(self: *Window, term: *Terminal, buf: []u8) ?[]const u8 {
    const remote = term.remote orelse return null;
    if (remote.is_app or remote.session.len == 0 or sessname.isMinted(remote.session)) return null;
    return sessionLabel(self, buf, remote.session, remote.host);
}

/// Wired from `Pane.sinks.on_session_renamed` — the daemon confirmed a
/// session rename; rebuild the "⌁ name [@ host]" tab title.
pub fn onTermSessionRenamed(ctx: ?*anyopaque, pane: *Pane, name: []const u8) void {
    const self = cast.userData(Window, ctx);
    const page = tabPageForPane(self, pane) orelse return;
    const remote = pane.terminal.remote orelse return;
    var title_buf: [SESSION_LABEL_MAX:0]u8 = undefined;
    const title_z = sessionLabel(self, &title_buf, name, remote.host) orelse return;
    c.adw_tab_page_set_title(page, title_z.ptr);
    c.adw_tab_page_set_tooltip(page, title_z.ptr);
    // The name is a title fact too (`namedSessionLabel`): templates follow.
    titleFactChanged(self, pane, .title);
    titleFactChanged(self, pane, .session);
}

/// Room for `sessionLabel`: a 64-byte session name and a host spec.
pub const SESSION_LABEL_MAX = 320;

pub fn onTermClipboardSet(ctx: ?*anyopaque, text: []const u8) void {
    const self = cast.userData(Window, ctx);
    clipboard.copyText(self.allocator, self.app_window, text);
}

/// What a pane does when its session's child exits, as pure policy so
/// it is testable without GTK. `onTermChildExit` is the only caller.
pub const ExitDisposition = enum { hold_app_log, close, restart, hold };

/// @param is_app forwarded `sketerm app` session.
/// @param app_window_opened that app showed a window at least once.
pub fn exitDisposition(action: ExitAction, hold_override: bool, is_app: bool, app_window_opened: bool) ExitDisposition {
    // A forwarded app that exited before ever opening a window failed
    // to launch, and its frozen log is the only diagnostic — held
    // regardless of exit_action or --hold.
    if (is_app and !app_window_opened) return .hold_app_log;
    if (hold_override) return .hold;
    return switch (action) {
        .close => .close,
        .restart => .restart,
        .hold => .hold,
    };
}

test "exitDisposition maps config and overrides" {
    const t = std.testing;
    try t.expectEqual(ExitDisposition.hold_app_log, exitDisposition(.close, true, true, false));
    try t.expectEqual(ExitDisposition.close, exitDisposition(.close, false, true, true));
    try t.expectEqual(ExitDisposition.hold, exitDisposition(.close, true, false, false));
    try t.expectEqual(ExitDisposition.hold, exitDisposition(.restart, true, false, false));
    try t.expectEqual(ExitDisposition.restart, exitDisposition(.restart, false, false, false));
    try t.expectEqual(ExitDisposition.hold, exitDisposition(.hold, false, false, false));
}

pub fn onTermChildExit(ctx: ?*anyopaque, pane: *Pane, status: i32) void {
    const self = cast.userData(Window, ctx);
    const remote = pane.terminal.remote;
    const disposition = exitDisposition(
        self.config.exit_action,
        self.hold_override,
        if (remote) |r| r.is_app else false,
        if (remote) |r| r.app_window_opened else false,
    );
    switch (disposition) {
        .hold_app_log => self.holdExitedAppPane(pane, status),
        .close => self.closePane(pane),
        // Every terminal is a daemon session, so restart-in-place is a
        // fresh local shell swapped into the same slot — the same
        // landing detachPaneToShell performs.
        .restart => self.detachPaneToShell(pane),
        // The "[process exited]" banner is already on screen
        // (Screen.onChildEof); the user closes the pane manually.
        .hold => {},
    }
}

pub fn onTermBell(ctx: ?*anyopaque, pane: *Pane) void {
    const self = cast.userData(Window, ctx);

    // Audible bell — system beep through GdkDisplay (DE/portal aware).
    if (self.config.bell_audible) {
        const display = c.gtk_widget_get_display(self.app_window);
        if (display != null) c.gdk_display_beep(display);
    }

    // Visible flash — Pane.onBellEvent already records bell_at_us
    // and the renderer paints a brief tint. Just disable that path
    // when the user opted out.
    if (!self.config.bell_visible) {
        pane.terminal.screen.bell_at_us = 0;
    }

    if (!self.config.bell_urgent) return;

    // Mark the containing tab needs-attention (unless it's the
    // currently selected one).
    const page = tabPageForPane(self, pane) orelse return;
    if (page == c.adw_tab_view_get_selected_page(self.tab_view)) return;
    c.adw_tab_page_set_needs_attention(page, 1);
}

/// OSC 133 command lifecycle → tab status dot, plus needs-attention
/// and a desktop notification when a long-running command finishes
/// in a pane the user isn't watching.
pub fn onTermCmdStatus(ctx: ?*anyopaque, pane: *Pane, running: bool, exit: i32, duration_ms: i64) void {
    const self = cast.userData(Window, ctx);
    const page = tabPageForPane(self, pane) orelse return;
    if (running) {
        self.setTabCmdStatus(page, 1);
        return;
    }
    const selected = page == c.adw_tab_view_get_selected_page(self.tab_view);
    const win_active = c.gtk_window_is_active(@ptrCast(self.app_window)) != 0;
    if (selected and win_active) {
        // The user watched it finish — the prompt already tells the
        // story; a lingering dot would be noise.
        self.setTabCmdStatus(page, 0);
        return;
    }
    self.setTabCmdStatus(page, if (exit == 0) 2 else 3);

    const min_s = self.config.notify_command_secs;
    if (min_s == 0 or duration_ms < @as(i64, min_s) * 1000) return;
    c.adw_tab_page_set_needs_attention(page, 1);

    const app = c.gtk_window_get_application(@ptrCast(self.app_window));
    if (app == null) return;
    var title_buf: [64]u8 = undefined;
    const title_z = if (exit == 0)
        std.fmt.bufPrintSentinel(&title_buf, "Command finished", .{}, 0) catch return
    else
        std.fmt.bufPrintSentinel(&title_buf, "Command failed (exit {d})", .{exit}, 0) catch return;
    const notif = c.g_notification_new(title_z.ptr);
    if (notif == null) return;
    defer c.g_object_unref(notif);
    const tab_title = c.adw_tab_page_get_title(page);
    const secs = @divTrunc(duration_ms, 1000);
    var body_buf: [256]u8 = undefined;
    if (std.fmt.bufPrintSentinel(&body_buf, "{s} ({d}m {d}s)", .{
        // The body holds this much and the time behind it.
        if (tab_title != null) strz.clipUtf8(std.mem.span(tab_title), 200) else "sketerm",
        @divTrunc(secs, 60),
        @mod(secs, 60),
    }, 0)) |body_z| {
        c.g_notification_set_body(notif, body_z.ptr);
    } else |_| {}
    if (exit != 0) c.g_notification_set_priority(notif, c.G_NOTIFICATION_PRIORITY_HIGH);
    sendNotification(@ptrCast(app), null, notif.?);
}

/// OSC 7 cwd updated for `pane`. Find its AdwTabPage and rewrite
/// the tooltip to include the live cwd, so hovering tells the user
/// where each tab actually is. Format: "<title>\n<cwd>".
/// OSC 1337 ; SetProfile=<name> — an app asked to restyle its pane.
/// Untrusted input: applyProfileToPane maps unknown/empty names to the
/// Default profile, so a hostile sequence can only swap between the
/// user's own configured profiles, never inject arbitrary settings.
pub fn onTermSetProfile(ctx: ?*anyopaque, pane: *Pane, name: []const u8) void {
    const self = cast.userData(Window, ctx);
    self.applyProfileToPane(pane, name);
}

pub fn onTermCwdChanged(ctx: ?*anyopaque, pane: *Pane, cwd: []const u8) void {
    const self = cast.userData(Window, ctx);
    {
        const page = tabPageForPane(self, pane) orelse return;

        // A cwd-bearing template must re-render before we read the
        // title back for the tooltip, or the tooltip lags one change.
        if (titlefmt.uses(self.config.tab_title_template).contains(.absolute_path) or
            titlefmt.uses(self.config.tab_title_template).contains(.relative_path))
            refreshTabTitle(self, pane);
        if (pane == self.focusedPane()) {
            const wm = titlefmt.uses(self.config.window_title_template);
            if (wm.contains(.absolute_path) or wm.contains(.relative_path))
                refreshWindowTitle(self);
        }

        // Abbreviate $HOME → ~ so the tooltip stays compact for the
        // common case of working under your home directory.
        var abbrev_buf: [512]u8 = undefined;
        const display_cwd = abbreviateHome(cwd, &abbrev_buf);

        const title_c = c.adw_tab_page_get_title(page);
        const title_str: []const u8 = if (title_c != null)
            std.mem.span(@as([*:0]const u8, @ptrCast(title_c)))
        else
            "";
        const total_len = if (title_str.len > 0) title_str.len + 1 + display_cwd.len else display_cwd.len;
        const tip = self.allocator.allocSentinel(u8, total_len, 0) catch return;
        defer self.allocator.free(tip);
        if (title_str.len > 0) {
            @memcpy(tip[0..title_str.len], title_str);
            tip[title_str.len] = '\n';
            @memcpy(tip[title_str.len + 1 .. total_len], display_cwd);
        } else {
            @memcpy(tip[0..display_cwd.len], display_cwd);
        }
        c.adw_tab_page_set_tooltip(page, tip.ptr);
        return;
    }
}

/// Fold `$HOME` to `~` for `{{ RELATIVE_PATH }}` and the tab tooltip.
/// Falls through to the raw path when HOME isn't set, doesn't prefix
/// it, or the result wouldn't fit. `HOMEextra` is a different
/// directory, so only an exact match or a `HOME/` prefix folds.
pub fn abbreviateHome(cwd: []const u8, buf: []u8) []const u8 {
    return @import("../util/pathz.zig").abbreviateHome(cwd, @import("../util/profile.zig").getenv("HOME"), buf);
}

/// Everything a title template can substitute, gathered for one pane.
///
/// `title` comes from facts upstream of the label (a face, the peer
/// subject, a person's session name, `Screen.last_title` — the RAW OSC
/// 0/2 string), never from `adw_tab_page_get_title`. Reading back the rendered
/// label would make a template like `"{{ TITLE }} !"` append a `!` on
/// every render and grow without bound; sourcing the fact upstream of
/// the label is what makes re-rendering idempotent.
///
/// `rel_buf` and `label_buf` must outlive the returned Facts:
/// `relative_path` and `title` borrow them.
pub fn paneFacts(self: *Window, pane: *Pane, rel_buf: []u8, label_buf: []u8) titlefmt.Facts {
    const term = pane.terminal;
    const cwd: []const u8 = if (term.cwd) |p| p else "";
    // A face covering the terminal (the file browser's folder, an
    // editor's document, a web page) titles the tab; the shell behind
    // it has nothing to say about what the user is looking at. Else the
    // subject its user set on the peer running in the session does,
    // then the name a person gave the session, each ahead of whatever
    // title that app emits itself.
    var facts = titlefmt.Facts{
        .title = if (pane.shownFaceTitle()) |ft| ft else if (pane.shownSubject()) |sj| sj else if (namedSessionLabel(self, term, label_buf)) |nl| nl else if (term.screen.last_title) |t| t else "",
        .program = term.program(),
        .absolute_path = cwd,
        .relative_path = if (cwd.len > 0) abbreviateHome(cwd, rel_buf) else "",
        .columns = term.screen.cols,
        .lines = term.screen.rows,
        .profile = if (pane.active_profile) |p| p else "",
        .zoomed = self.zoom.pane == pane,
    };
    if (term.remote) |r| facts.session = r.session;
    if (tabPageForPane(self, pane)) |page| {
        const pos = c.adw_tab_view_get_page_position(self.tab_view, page);
        if (pos >= 0) facts.index = @intCast(pos + 1);
    }
    return facts;
}

/// Re-render `pane`'s tab label from `tab_title_template`.
///
/// Safe to call as often as facts move: it allocates nothing beyond
/// the NUL-terminated copy GTK needs, and it cannot feed itself —
/// every fact is read from Terminal/Screen/the pane tree, never from
/// the label being written. `adw_tab_page_set_title` emits
/// `notify::title`, which `tabbar.zig` handles by copying the string
/// into a GtkLabel; that path never re-enters rendering.
pub fn refreshTabTitle(self: *Window, pane: *Pane) void {
    const page = tabPageForPane(self, pane) orelse return;
    if (c.g_object_get_data(@ptrCast(@alignCast(page)), "sketerm-title-locked") != null) return;
    var rel_buf: [512]u8 = undefined;
    var label_buf: [SESSION_LABEL_MAX]u8 = undefined;
    var out: [titlefmt.MAX]u8 = undefined;
    const facts = paneFacts(self, pane, &rel_buf, &label_buf);
    const rendered = titlefmt.render(&out, self.config.tab_title_template, facts);
    // A template with nothing to say must not WIPE a label somebody
    // else set. Mux session tabs ("⌁ work @ host") and the initial
    // "Tab N" carry no OSC title, so the default `{{ TITLE }}` renders
    // empty for them — before templates existed, only a real OSC title
    // could overwrite those, and that must stay true.
    if (rendered.len == 0) return;
    setTabPageTitleFromUtf8(self.allocator, page, rendered);
}

/// Re-render the window title. A `window_title_template` renders from
/// the focused pane's facts; without one the title is
/// `base | tab | pane` (`titlefmt.composeWindowTitle`) for the selected
/// tab and its focused pane.
pub fn refreshWindowTitle(self: *Window) void {
    var out: [titlefmt.MAX]u8 = undefined;
    if (self.config.window_title_template.len > 0) {
        const pane = self.focusedPane() orelse return;
        var rel_buf: [512]u8 = undefined;
        var label_buf: [SESSION_LABEL_MAX]u8 = undefined;
        const facts = paneFacts(self, pane, &rel_buf, &label_buf);
        self.setWindowTitleText(titlefmt.render(&out, self.config.window_title_template, facts));
        return;
    }
    const page = c.adw_tab_view_get_selected_page(self.tab_view);
    const tab: []const u8 = if (page) |pg| std.mem.span(c.adw_tab_page_get_title(pg)) else "";
    // Focus can briefly sit in another tab while a tab switch settles;
    // the window's focus-widget notify refreshes again once it lands.
    const pane_title: []const u8 = blk: {
        const pane = self.focusedPane() orelse break :blk "";
        if (page == null or tabPageForPane(self, pane) != page) break :blk "";
        break :blk pane.displayTitle() orelse "";
    };
    self.setWindowTitleText(titlefmt.composeWindowTitle(&out, self.title_base, tab, pane_title));
}

/// Wired from `TabBar.on_title`: a tab label changed.
pub fn onTabTitleChanged(ctx: ?*anyopaque, page: *c.AdwTabPage) void {
    const self = cast.userData(Window, ctx);
    if (self.config.window_title_template.len > 0) return;
    if (c.adw_tab_view_get_selected_page(self.tab_view) != page) return;
    refreshWindowTitle(self);
}

/// One fact moved for `pane`; refresh the titles that depend on it.
/// `field` is what changed, so a template that never mentions it costs
/// a bitmask test rather than a re-render.
pub fn titleFactChanged(self: *Window, pane: *Pane, field: titlefmt.Field) void {
    // Unzoom and face teardown can publish facts after the toplevel is gone.
    if (self.destroying) return;
    if (titlefmt.uses(self.config.tab_title_template).contains(field))
        refreshTabTitle(self, pane);
    // Without a template the default title shows the pane's title.
    const window_reads = if (self.config.window_title_template.len > 0)
        titlefmt.uses(self.config.window_title_template).contains(field)
    else
        field == .title;
    if (window_reads and pane == self.focusedPane()) refreshWindowTitle(self);
}

/// True when either configured template reads `field`.
pub fn titlefmtUses(self: *Window, field: titlefmt.Field) bool {
    return titlefmt.uses(self.config.tab_title_template).contains(field) or
        titlefmt.uses(self.config.window_title_template).contains(field);
}

/// Re-render every pane's tab label and the window title. For changes
/// that move facts for all panes at once: a config reload, or a tab
/// reorder (which shifts `{{ INDEX }}`).
pub fn refreshAllTitles(self: *Window) void {
    for (self.panes.items) |p| refreshTabTitle(self, p);
    refreshWindowTitle(self);
}

/// Wired from `Pane.sinks.on_title`. Updates the AdwTabPage's title from
/// OSC 0/1/2 events emitted by the shell, but only while the page
/// hasn't been user-renamed. The "user-locked" flag lives on the
/// page as `g_object_set_data(page, "sketerm-title-locked")`.
pub fn onTermTitleChanged(ctx: ?*anyopaque, pane: *Pane, _: []const u8) void {
    const self = cast.userData(Window, ctx);
    // The raw title is ignored: `paneFacts` reads it back from
    // `screen.last_title`, which the Screen has already stored by the
    // time this fires, so both paths agree on one source.
    titleFactChanged(self, pane, .title);
    if (self.destroying) return;
    if (tabPageForPane(self, pane)) |page| tabchrome.setTabFaceIcon(page, pane.shownFaceIcon());
}

/// Wired from `Pane.sinks.on_program`.
pub fn onTermProgramChanged(ctx: ?*anyopaque, pane: *Pane, _: []const u8) void {
    const self = cast.userData(Window, ctx);
    titleFactChanged(self, pane, .program);
}

/// Wired from `Pane.sinks.on_geometry`: the pane's grid was laid out anew,
/// or its text was cleared.
pub fn onPaneGeometryChanged(ctx: ?*anyopaque, pane: *Pane) void {
    const self = cast.userData(Window, ctx);
    @import("modes.zig").relayout(self, pane);
    titleFactChanged(self, pane, .columns);
    titleFactChanged(self, pane, .lines);
}

/// Wired from `Pane.sinks.on_notice`.
pub fn onPaneNotice(ctx: ?*anyopaque, text: []const u8) void {
    showToast(cast.userData(Window, ctx), text);
}

pub fn setTabPageTitleFromUtf8(allocator: std.mem.Allocator, page: *c.AdwTabPage, title: []const u8) void {
    // Tabs render single-line — drop empty titles to a fallback so a
    // tab never goes blank.
    const effective = if (title.len > 0) title else "sketerm";
    const z = allocator.allocSentinel(u8, effective.len, 0) catch return;
    defer allocator.free(z);
    @memcpy(z, effective);
    c.adw_tab_page_set_title(page, z.ptr);
    c.adw_tab_page_set_tooltip(page, z.ptr);
}

/// Stable GNotification tag for an OSC 99 identifier, so a repeated
/// id replaces the previous notification and p=close can withdraw
/// it. Null (untagged) when the app supplied no id.
pub fn notifyTag(buf: []u8, id: []const u8) ?[*:0]const u8 {
    if (id.len == 0) return null;
    const z = std.fmt.bufPrintSentinel(buf, "sketerm-osc99-{s}", .{id}, 0) catch return null;
    return z.ptr;
}

/// Without a session bus GLib has nobody to hand a notification to and logs a
/// critical error for each one; the mark on the tab has to do then. macOS has
/// no session bus and shows them by itself.
fn sendNotification(app: *c.GApplication, id: ?[*:0]const u8, notif: *c.GNotification) void {
    if (!platform.is_macos and c.g_application_get_dbus_connection(app) == null) return;
    c.g_application_send_notification(app, id, notif);
}

pub fn onTermNotification(ctx: ?*anyopaque, pane: *Pane, ev: Screen.NotificationEvent) void {
    const self = cast.userData(Window, ctx);
    const app = c.gtk_window_get_application(@ptrCast(self.app_window));
    if (app == null) return;
    var tag_buf: [96]u8 = undefined;

    if (ev.close) {
        if (notifyTag(&tag_buf, ev.id)) |tag| {
            c.g_application_withdraw_notification(@ptrCast(app), tag);
        }
        return;
    }

    // Occasion gate: `unfocused` = skip while this window is active;
    // `invisible` additionally requires the pane's tab to be the
    // selected one (i.e. the pane is actually on screen).
    const win_active = c.gtk_window_is_active(@ptrCast(self.app_window)) != 0;
    switch (ev.occasion) {
        .always => {},
        .unfocused => if (win_active) return,
        .invisible => if (win_active) {
            const page = tabPageForPane(self, pane);
            if (page != null and page == c.adw_tab_view_get_selected_page(self.tab_view)) return;
        },
    }

    const effective_title = if (ev.title.len > 0) ev.title else "sketerm";
    const title_z = self.allocator.allocSentinel(u8, effective_title.len, 0) catch return;
    defer self.allocator.free(title_z);
    _ = strz.displayText(title_z, effective_title);
    const notif = c.g_notification_new(title_z.ptr);
    if (notif == null) return;
    defer c.g_object_unref(notif);

    if (ev.body.len > 0) {
        const body_z = self.allocator.allocSentinel(u8, ev.body.len, 0) catch return;
        defer self.allocator.free(body_z);
        _ = strz.displayText(body_z, ev.body);
        c.g_notification_set_body(notif, body_z.ptr);
    }

    // Icon: themed name wins when the theme has it; otherwise the
    // transmitted image bytes (PNG/JPEG/GIF — the notification daemon
    // decodes them from the serialized GBytesIcon).
    if (ev.icon_name.len > 0) {
        var name_buf: [128]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&name_buf, "{s}", .{ev.icon_name}, 0)) |name_z| {
            const icon = c.g_themed_icon_new(name_z.ptr);
            c.g_notification_set_icon(notif, @ptrCast(icon));
            c.g_object_unref(icon);
        } else |_| {}
    } else if (ev.icon_data.len > 0) {
        const bytes = c.g_bytes_new(ev.icon_data.ptr, ev.icon_data.len);
        const icon = c.g_bytes_icon_new(bytes);
        c.g_bytes_unref(bytes);
        c.g_notification_set_icon(notif, @ptrCast(icon));
        c.g_object_unref(icon);
    }

    if (ev.urgency) |u| {
        c.g_notification_set_priority(notif, switch (u) {
            0 => c.G_NOTIFICATION_PRIORITY_LOW,
            2 => c.G_NOTIFICATION_PRIORITY_URGENT,
            else => c.G_NOTIFICATION_PRIORITY_NORMAL,
        });
    }

    // Activation slot — needed for reports AND for focusing the
    // originating pane. Plain notifications skip the bookkeeping.
    const interactive = ev.want_report or ev.buttons_raw.len > 0 or ev.want_focus;
    var token: u32 = 0;
    if (interactive) {
        token = remotectl.registerNotifySlot(self, pane, ev) orelse 0;
    }
    if (token != 0) {
        c.g_notification_set_default_action_and_target(
            notif,
            "app.notify-act",
            "(uu)",
            token,
            @as(c_uint, 0),
        );
        // Buttons: U+2028-separated labels, numbered from 1 in
        // activation reports. Cap at 8 — desktop daemons show 2-3.
        var n_btn: c_uint = 0;
        var bit = std.mem.splitSequence(u8, ev.buttons_raw, "\xe2\x80\xa8");
        while (bit.next()) |label| {
            if (label.len == 0) continue;
            if (n_btn >= 8) break;
            n_btn += 1;
            const label_z = self.allocator.allocSentinel(u8, label.len, 0) catch break;
            defer self.allocator.free(label_z);
            _ = strz.displayText(label_z, label);
            c.g_notification_add_button_with_target(
                notif,
                label_z.ptr,
                "app.notify-act",
                "(uu)",
                token,
                n_btn,
            );
        }
    }

    sendNotification(@ptrCast(app), notifyTag(&tag_buf, ev.id), notif.?);
}

test "a notification without a session bus is dropped, not an error" {
    if (platform.is_macos) return error.SkipZigTest;
    const t = std.testing;
    const Seen = struct {
        var errors: u32 = 0;
        fn log(_: [*c]const u8, _: c.GLogLevelFlags, _: [*c]const u8, _: ?*anyopaque) callconv(.c) void {
            errors += 1;
        }
    };
    const app = c.g_application_new("dev.sker.sketerm.test.nobus", c.G_APPLICATION_NON_UNIQUE).?;
    defer c.g_object_unref(app);
    try t.expect(c.g_application_register(app, null, null) != 0);
    // src/test_runner.zig sees to it.
    try t.expect(c.g_application_get_dbus_connection(app) == null);
    const notif = c.g_notification_new("Command finished").?;
    defer c.g_object_unref(notif);
    const handler = c.g_log_set_handler("GLib-GIO", c.G_LOG_LEVEL_CRITICAL, Seen.log, null);
    defer c.g_log_remove_handler("GLib-GIO", handler);
    sendNotification(app, null, notif);
    try t.expectEqual(0, Seen.errors);
}

/// Activation report / focus dispatch for "app.notify-act". Fired by
/// the desktop when the user clicks an OSC 99 notification (button 0)
/// or one of its buttons (1-based).
pub fn onNotifyActivate(_: *c.GSimpleAction, param: ?*c.GVariant, _: ?*anyopaque) callconv(.c) void {
    if (param == null) return;
    var token: c_uint = 0;
    var button: c_uint = 0;
    c.g_variant_get(param, "(uu)", &token, &button);

    // The action is app-scoped with no window behind it; the token is
    // process-unique, so it names exactly one window's slot. The slot
    // table holds a raw *Pane and the desktop can hold a notification
    // for hours, so the pane is validated against that window's live
    // list before anything dereferences it -- the fence
    // `Tree.last_focused` gets, made the table's own business in
    // `liveNotifySlot` rather than a rule every pane-removal path has to
    // remember. A slot whose pane is gone is dropped there.
    const live = remotectl.liveNotifySlotAnyWindow(@intCast(token)) orelse return;
    const self = live.win;
    const slot = self.notify_slots.items[live.idx];

    if (slot.want_focus) {
        c.gtk_window_present(@ptrCast(self.app_window));
        if (tabPageForPane(self, slot.pane)) |page| {
            c.adw_tab_view_set_selected_page(self.tab_view, page);
        }
        // Not a bare grab_focus on the GLArea: a pane wearing a
        // browser/editor/web face keeps that area hidden, and a hidden
        // widget cannot hold GTK focus.
        slot.pane.focusFace();
    }
    if (slot.want_report) {
        // Spec: OSC 99 ; i=<id> ; <button-or-empty>. id was sanitized
        // at parse time, so it can't smuggle escape bytes.
        var buf: [96]u8 = undefined;
        const id: []const u8 = if (slot.id.len > 0) slot.id else "0";
        const out = if (button == 0)
            std.fmt.bufPrint(&buf, "\x1b]99;i={s};\x1b\\", .{id}) catch return
        else
            std.fmt.bufPrint(&buf, "\x1b]99;i={s};{d}\x1b\\", .{ id, button }) catch return;
        slot.pane.terminal.writeRaw(out);
    }
}

/// OSC 9;4 progress from `pane`: drive the tab's indicator ring and
/// re-aggregate the window-level taskbar progress.
pub fn onTermProgress(ctx: ?*anyopaque, pane: *Pane, state: u8, percent: u8) void {
    const self = cast.userData(Window, ctx);
    const page = tabPageForPane(self, pane) orelse return;

    // One pane owns the tab's progress slot at a time: two builds in
    // split panes would otherwise overwrite each other's ring (and
    // wobble the taskbar aggregate) on every OSC update. The owner
    // releases by clearing (state 0) or by going quiet for 3s.
    const now_ms: usize = @intCast(@divTrunc(c.g_get_monotonic_time(), 1000));
    const owner: u32 = @truncate(@intFromPtr(c.g_object_get_data(@ptrCast(@alignCast(page)), "sketerm-progress-owner")));
    const stamp: usize = @intFromPtr(c.g_object_get_data(@ptrCast(@alignCast(page)), "sketerm-progress-stamp"));
    if (owner != 0 and owner != pane.id and now_ms -% stamp < 3000) return;
    if (state == 0) {
        c.g_object_set_data(@ptrCast(@alignCast(page)), "sketerm-progress-owner", null);
    } else {
        c.g_object_set_data(@ptrCast(@alignCast(page)), "sketerm-progress-owner", @ptrFromInt(@as(usize, pane.id)));
        c.g_object_set_data(@ptrCast(@alignCast(page)), "sketerm-progress-stamp", @ptrFromInt(now_ms));
    }

    self.setTabProgress(page, state, percent);
    self.updateTaskbarProgress();
}

/// Move keyboard focus into the newly selected tab's pane so
/// typing immediately reaches that PTY.
/// Record the pane that just gained focus as its tab's last-focused, so
/// re-selecting the tab restores it (instead of the first pane).
pub fn onPaneFocused(ctx: ?*anyopaque, pane: *Pane) void {
    const self = cast.userData(Window, ctx);
    @import("webface.zig").tabsChanged();
    const page = tabPageForPane(self, pane) orelse return;
    if (Window.tabTreeOf(page)) |t| t.last_focused = pane;
    // The tree sidebar shows the FOCUSED pane's browser pages when that
    // pane is a browser, so moving focus can change what it lists.
    self.sidebarRefresh();
}

/// A pane's place in a split is the last one used, for the style sheets.
pub const FRONT_CLASS = "sketerm-pane-front";

/// The pane that has the keyboard is the one its tab was used in last,
/// whatever it shows: `onPaneFocused` hears of the terminal only, which a
/// file browser, a page or an editor covers. The menu bar takes the
/// keyboard and asks for this pane, so a face that was left out here had
/// its commands run on the first pane of the split.
pub fn rememberFocusedPane(self: *Window) void {
    const pane = self.focusedPane() orelse return;
    const page = tabPageForPane(self, pane) orelse return;
    const tree = Window.tabTreeOf(page) orelse return;
    var leaves: std.ArrayList(*Pane) = .empty;
    defer leaves.deinit(self.allocator);
    tree.appendLeaves(self.allocator, &leaves) catch {};
    for (leaves.items) |leaf| if (leaf != pane) c.gtk_widget_remove_css_class(leaf.widget(), FRONT_CLASS);
    c.gtk_widget_add_css_class(pane.widget(), FRONT_CLASS);
    if (tree.last_focused == pane) return;
    tree.last_focused = pane;
    self.sidebarRefresh();
}

/// A pane's visible grid changed (true content change, not just bytes).
/// Stamp the tab with a monotonic-us timestamp; the tab bar reads it to
/// drive the activity glow and decays it once output stops. The tab
/// you're already looking at is trivially "active", so skip it.
pub fn onTermActivity(ctx: ?*anyopaque, pane: *Pane) void {
    const self = cast.userData(Window, ctx);
    const page = tabPageForPane(self, pane) orelse return;
    if (page == c.adw_tab_view_get_selected_page(self.tab_view)) return;
    tab_effects.recordActivity(page);
    self.tabbar.ensureTick();
    // Reset the silence timer that drives this tab's inactive-warning.
    self.tabbar.armWarn(page);
}

/// Wired into Terminal.broadcast_sink. Routes back to the Window
/// `broadcastBytes` for the actual fan-out logic.
pub fn broadcastSinkFn(ctx: ?*anyopaque, source: *Terminal, bytes: []const u8) void {
    const self = cast.userData(Window, ctx);
    self.broadcastBytes(source, bytes);
}
