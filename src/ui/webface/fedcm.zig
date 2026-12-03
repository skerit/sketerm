//! Federated sign-in, the face half: the account chooser a page asks for
//! with `navigator.credentials.get({identity})` (capability "fedcm", see
//! `src/web/cefhost/fedcm.zig` for why the engine cannot show its own).
//! Split out of `webface.zig`; the `WebFace` methods are free functions
//! taking `*WebFace`, re-exported from `WebFace` by name.
//!
//! The helper HOLDS the page's request and names what it waits on; this
//! face shows it as a strip in the pane's own chrome, above the page and
//! out of its reach, and posts the person's one answer. Nothing is
//! remembered: an account choice belongs to that one request, so there is
//! no Allow-always here, no site setting and nothing written anywhere.
//! The engine keeps the token; this face only ever sees names and
//! addresses, and only of a page it owns (an observed page's chooser goes
//! to its owner).

const std = @import("std");
const c = @import("../../c.zig").c;
const cast = @import("../../util/cast.zig");
const proto = @import("../../web/protocol.zig");
const host_mod = @import("../webface.zig");
const WebFace = host_mod.WebFace;

/// The dialog on show and the strip's widgets, built once per face.
pub const State = struct {
    /// The helper's id of the dialog on show; 0 = none.
    dialog: u32 = 0,
    kind: proto.FedcmKind = .accounts,
    accounts: u32 = 0,
    /// The site's own policy links for a first-time account, owned.
    terms_url: []u8 = &.{},
    privacy_url: []u8 = &.{},
    bar: *c.GtkWidget = undefined,
    title: *c.GtkWidget = undefined,
    list: *c.GtkWidget = undefined,
    note: *c.GtkWidget = undefined,
    privacy_btn: *c.GtkWidget = undefined,
    terms_btn: *c.GtkWidget = undefined,
    proceed_btn: *c.GtkWidget = undefined,
    reload_btn: *c.GtkWidget = undefined,
    cancel_btn: *c.GtkWidget = undefined,
};

/// What one dialog kind says and offers.
pub const Wording = struct {
    title: []const u8,
    note: []const u8,
    /// The button that opens the provider's sign-in page; empty = none.
    proceed: []const u8 = "",
    cancel: []const u8 = "Cancel",
    /// What the cancel button tells the helper.
    cancel_act: proto.FedcmAct = .close,
    reload: bool = false,
};

/// The fixed wording of the kinds that carry no account; null for the two that are worded from their accounts.
pub fn wording(kind: proto.FedcmKind) ?Wording {
    return switch (kind) {
        .confirm_login => .{
            .title = "Sign in to your account provider to continue",
            .note = "This site signs you in through an account provider you are not signed in to here.",
            .proceed = "Continue",
        },
        .failed => .{
            .title = "Sign-in failed",
            .note = "The account provider refused the sign-in.",
            .cancel = "Close",
            .cancel_act = .dismiss,
        },
        .login_abandoned => .{
            .title = "Sign-in was not completed",
            .note = "The page is still waiting for it. Open the provider's sign-in page again, or reload the page to start over.",
            .proceed = "Sign in again",
            .cancel = "Close",
            .cancel_act = .dismiss,
            .reload = true,
        },
        else => null,
    };
}

/// Whether a policy link from the site may be opened as a tab: only a web address, never another scheme.
pub fn linkAllowed(url: []const u8) bool {
    return std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://");
}

/// Build the hidden strip into the face's root box.
pub fn build(self: *WebFace) void {
    const st = &self.fedcm;
    st.bar = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    c.gtk_widget_add_css_class(st.bar, "sketerm-web-fedcm");

    st.title = c.gtk_label_new("");
    c.gtk_widget_add_css_class(st.title, "who");
    c.gtk_label_set_wrap(@ptrCast(st.title), 1);
    c.gtk_label_set_xalign(@ptrCast(st.title), 0);
    c.gtk_box_append(@ptrCast(st.bar), st.title);

    st.list = c.gtk_list_box_new();
    c.gtk_list_box_set_selection_mode(@ptrCast(st.list), c.GTK_SELECTION_NONE);
    c.gtk_list_box_set_activate_on_single_click(@ptrCast(st.list), 1);
    _ = c.g_signal_connect_data(@ptrCast(st.list), "row-activated", @ptrCast(&onRow), self, null, 0);
    self.track(st.list);
    c.gtk_box_append(@ptrCast(st.bar), st.list);

    st.note = c.gtk_label_new("");
    c.gtk_widget_add_css_class(st.note, "sub");
    c.gtk_label_set_wrap(@ptrCast(st.note), 1);
    c.gtk_label_set_xalign(@ptrCast(st.note), 0);
    c.gtk_box_append(@ptrCast(st.bar), st.note);

    const actions = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8);
    st.privacy_btn = button(self, actions, "Privacy policy", &onPrivacy);
    st.terms_btn = button(self, actions, "Terms of service", &onTerms);
    const gap = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_set_hexpand(gap, 1);
    c.gtk_box_append(@ptrCast(actions), gap);
    st.proceed_btn = button(self, actions, "Continue", &onProceed);
    c.gtk_widget_add_css_class(st.proceed_btn, "suggested-action");
    st.reload_btn = button(self, actions, "Reload page", &onReload);
    st.cancel_btn = button(self, actions, "Cancel", &onCancel);
    c.gtk_box_append(@ptrCast(st.bar), actions);

    c.gtk_widget_set_visible(st.bar, 0);
    c.gtk_box_append(@ptrCast(self.root_box), st.bar);
}

fn button(self: *WebFace, box: *c.GtkWidget, label: [*:0]const u8, handler: *const fn (*c.GtkWidget, ?*anyopaque) callconv(.c) void) *c.GtkWidget {
    const btn = c.gtk_button_new_with_label(label);
    _ = c.g_signal_connect_data(@ptrCast(btn), "clicked", @ptrCast(handler), self, null, 0);
    self.track(btn);
    c.gtk_box_append(@ptrCast(box), btn);
    return btn;
}

/// `text` cut to at most `max` bytes on a character boundary: a name is the provider's to choose, and half a
/// character is not text GTK accepts.
pub fn clip(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var n = max;
    while (n > 0 and text[n] & 0xC0 == 0x80) n -= 1;
    return text[0..n];
}

fn setText(label: *c.GtkWidget, text: []const u8) void {
    var buf: [512]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{clip(text, buf.len - 1)}, 0) catch return;
    c.gtk_label_set_text(@ptrCast(label), z.ptr);
}

fn keep(self: *WebFace, slot: *[]u8, url: []const u8) void {
    if (slot.len != 0) self.allocator.free(slot.*);
    slot.* = &.{};
    if (!linkAllowed(url)) return;
    slot.* = self.allocator.dupe(u8, url) catch &.{};
}

fn clearRows(st: *State) void {
    while (c.gtk_widget_get_first_child(st.list)) |row| c.gtk_list_box_remove(@ptrCast(st.list), row);
}

fn addRow(st: *State, a: proto.FedcmAccount) void {
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    const who = c.gtk_label_new("");
    c.gtk_widget_add_css_class(who, "who");
    c.gtk_label_set_xalign(@ptrCast(who), 0);
    c.gtk_label_set_ellipsize(@ptrCast(who), c.PANGO_ELLIPSIZE_END);
    setText(who, if (a.name.len != 0) a.name else a.email);
    c.gtk_box_append(@ptrCast(box), who);
    var buf: [400]u8 = undefined;
    const idp = host_mod.hostOf(a.idp);
    const sub = if (a.name.len != 0 and a.email.len != 0)
        std.fmt.bufPrint(&buf, "{s}  ({s})", .{ clip(a.email, 200), clip(idp, 150) }) catch ""
    else
        std.fmt.bufPrint(&buf, "{s}", .{clip(idp, 150)}) catch "";
    const line = c.gtk_label_new("");
    c.gtk_widget_add_css_class(line, "sub");
    c.gtk_label_set_xalign(@ptrCast(line), 0);
    c.gtk_label_set_ellipsize(@ptrCast(line), c.PANGO_ELLIPSIZE_END);
    setText(line, sub);
    c.gtk_box_append(@ptrCast(box), line);
    c.gtk_list_box_append(@ptrCast(st.list), box);
}

/// The helper is holding a sign-in of this face's page on the person.
pub fn onFedcmDialog(self: *WebFace, ev: proto.EvFedcmDialog) void {
    const st = &self.fedcm;
    const kind: proto.FedcmKind = @enumFromInt(ev.kind);
    const fixed = wording(kind);
    const listed = kind == .accounts or kind == .auto_signin;
    // A dialog nobody here can answer is handed back, so the page is not left waiting on a strip that never shows.
    if (self.widgets_dead or (fixed == null and !listed) or (listed and ev.accounts.len == 0)) {
        post(self, ev.dialog, .dismiss, 0);
        return;
    }
    st.dialog = ev.dialog;
    st.kind = kind;
    st.accounts = @intCast(ev.accounts.len);
    keep(self, &st.terms_url, "");
    keep(self, &st.privacy_url, "");
    clearRows(st);

    var buf: [512]u8 = undefined;
    var note_buf: [512]u8 = undefined;
    var title: []const u8 = "";
    var note: []const u8 = "";
    if (fixed) |w| {
        title = w.title;
        note = w.note;
    } else if (kind == .auto_signin) {
        const a = ev.accounts[0];
        const who = if (a.email.len != 0) a.email else a.name;
        title = std.fmt.bufPrint(&buf, "Signing in as {s}", .{clip(who, 300)}) catch "Signing in";
        const idp = host_mod.hostOf(a.idp);
        note = std.fmt.bufPrint(&note_buf, "{s} is signing you in to this site.", .{clip(idp, 200)}) catch "";
    } else {
        title = if (ev.title.len == 0)
            "Choose an account to sign in"
        else if (ev.subtitle.len == 0)
            ev.title
        else
            std.fmt.bufPrint(&buf, "{s} {s}", .{ clip(ev.title, 240), clip(ev.subtitle, 240) }) catch ev.title;
        for (ev.accounts) |a| {
            addRow(st, a);
            if (a.flags & proto.fedcm_account_new == 0 or note.len != 0) continue;
            // The disclosure a first-time account is owed before it is chosen.
            const idp = host_mod.hostOf(a.idp);
            note = std.fmt.bufPrint(&note_buf, "To continue, {s} will share your name, email address and profile picture with this site.", .{clip(idp, 200)}) catch "";
            keep(self, &st.terms_url, a.terms_url);
            keep(self, &st.privacy_url, a.privacy_url);
        }
    }
    setText(st.title, title);
    setText(st.note, note);
    c.gtk_widget_set_visible(st.note, @intFromBool(note.len != 0));
    c.gtk_widget_set_visible(st.list, @intFromBool(kind == .accounts));
    c.gtk_widget_set_visible(st.privacy_btn, @intFromBool(st.privacy_url.len != 0));
    c.gtk_widget_set_visible(st.terms_btn, @intFromBool(st.terms_url.len != 0));
    const w: Wording = fixed orelse .{ .title = "", .note = "" };
    c.gtk_widget_set_visible(st.proceed_btn, @intFromBool(w.proceed.len != 0));
    if (w.proceed.len != 0) setButton(st.proceed_btn, w.proceed);
    c.gtk_widget_set_visible(st.reload_btn, @intFromBool(w.reload));
    setButton(st.cancel_btn, w.cancel);
    c.gtk_widget_set_visible(st.bar, 1);
}

fn setButton(btn: *c.GtkWidget, label: []const u8) void {
    var buf: [64]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{label}, 0) catch return;
    c.gtk_button_set_label(@ptrCast(btn), z.ptr);
}

/// The helper withdrew a dialog: answered, ended by a navigation, or replaced.
pub fn onFedcmClosed(self: *WebFace, ev: proto.EvFedcmClosed) void {
    if (ev.dialog != self.fedcm.dialog) return;
    hide(self);
}

/// Drop the strip without answering: the helper that held the request is gone.
pub fn clearFedcm(self: *WebFace) void {
    hide(self);
}

fn hide(self: *WebFace) void {
    self.fedcm.dialog = 0;
    if (!self.widgets_dead) c.gtk_widget_set_visible(self.fedcm.bar, 0);
}

/// Free what the strip owns; the helper ends whatever it still holds for a destroyed view.
pub fn deinitFedcm(self: *WebFace) void {
    keep(self, &self.fedcm.terms_url, "");
    keep(self, &self.fedcm.privacy_url, "");
}

fn post(self: *WebFace, dialog: u32, action: proto.FedcmAct, account: u32) void {
    if (!self.cl.has(.fedcm) or !self.view_live) return;
    self.cl.post(proto.FedcmDecision{
        .view = self.view,
        .dialog = dialog,
        .action = @intFromEnum(action),
        .account = account,
    });
}

/// The person's one answer to the dialog on show.
pub fn answerFedcm(self: *WebFace, action: proto.FedcmAct, account: u32) void {
    const dialog = self.fedcm.dialog;
    if (dialog == 0) return;
    // Hidden at once: the strip must not take a second answer while the helper's withdrawal is on its way.
    hide(self);
    post(self, dialog, action, account);
}

fn onRow(_: *c.GtkWidget, row: ?*c.GtkListBoxRow, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(WebFace, user);
    const index = c.gtk_list_box_row_get_index(row orelse return);
    if (self.fedcm.kind != .accounts or index < 0 or @as(u32, @intCast(index)) >= self.fedcm.accounts) return;
    answerFedcm(self, .select, @intCast(index));
}

fn onProceed(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    answerFedcm(cast.userData(WebFace, user), .proceed, 0);
}

fn onCancel(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(WebFace, user);
    const act: proto.FedcmAct = if (wording(self.fedcm.kind)) |w| w.cancel_act else .close;
    answerFedcm(self, act, 0);
}

fn onReload(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(WebFace, user);
    answerFedcm(self, .dismiss, 0);
    // The navigation is what ends the page's request; the engine has no other way out of an abandoned sign-in.
    self.navAction(.reload);
}

fn onPrivacy(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(WebFace, user);
    if (self.fedcm.privacy_url.len != 0) self.openInNewTab(self.fedcm.privacy_url);
}

fn onTerms(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(WebFace, user);
    if (self.fedcm.terms_url.len != 0) self.openInNewTab(self.fedcm.terms_url);
}

test "every dialog kind without accounts has its wording, and only a failed or abandoned one is dismissed quietly" {
    const t = std.testing;
    try t.expect(wording(.accounts) == null);
    try t.expect(wording(.auto_signin) == null);
    try t.expect(wording(@enumFromInt(200)) == null);
    const confirm = wording(.confirm_login).?;
    try t.expectEqualStrings("Continue", confirm.proceed);
    try t.expectEqual(proto.FedcmAct.close, confirm.cancel_act);
    try t.expect(!confirm.reload);
    try t.expectEqual(proto.FedcmAct.dismiss, wording(.failed).?.cancel_act);
    try t.expectEqualStrings("", wording(.failed).?.proceed);
    const abandoned = wording(.login_abandoned).?;
    try t.expect(abandoned.reload);
    try t.expectEqualStrings("Sign in again", abandoned.proceed);
}

test "a site's policy link opens only as a web address" {
    const t = std.testing;
    try t.expect(linkAllowed("https://rp.example/privacy"));
    try t.expect(linkAllowed("http://localhost:8801/tos"));
    try t.expect(!linkAllowed("javascript:alert(1)"));
    try t.expect(!linkAllowed("file:///etc/passwd"));
    try t.expect(!linkAllowed("sketerm-extension://x/"));
    try t.expect(!linkAllowed(""));
}

test "a long name is cut between characters, never inside one" {
    const t = std.testing;
    try t.expectEqualStrings("abc", clip("abc", 8));
    try t.expectEqualStrings("ab", clip("abc", 2));
    // U+00E9 is two bytes; a cut that would land inside it backs off.
    try t.expectEqualStrings("a", clip("a\xc3\xa9b", 2));
    try t.expectEqualStrings("a\xc3\xa9", clip("a\xc3\xa9b", 3));
}
