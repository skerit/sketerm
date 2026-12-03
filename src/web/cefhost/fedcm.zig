//! Federated sign-in (FedCM, capability "fedcm", frames 0x59-0x5B): the
//! account chooser of `navigator.credentials.get({identity})`, presented by
//! the client instead of by a Chrome window this engine does not have. The
//! `Host` methods are free functions taking `*Host`, re-exported from `Host`.
//!
//! An Alloy windowless view has no browser window, and Chrome's own chooser
//! dereferences that null window (SIGSEGV, CEF 158). `cefargs` therefore
//! starts the engine with Chromium's content-layer dialog controller, which
//! shows nothing and waits, and this module answers it through the view's
//! DevTools session: `FedCm.enable` makes the engine report each dialog
//! (`FedCm.dialogShown`), and `FedCm.selectAccount` / `dismissDialog` /
//! `clickDialogButton` are the user's answer. Every network step and the
//! token stay inside the engine; only "which account" leaves it.
//!
//! Nothing here can sign anybody in by itself: the controller selects an
//! account only when its switch carries one (`cefargs.isFedcmUiSwitch`
//! drops an inherited value), so a request nobody answers WAITS until its
//! page navigates. That is the fail-closed outcome for a view without an
//! agent, a client without the capability and a dialog kind this build does
//! not know.
//!
//! The provider's own sign-in page is the one step with a window: the
//! controller asks the embedder for a popup (`on_open_urlfrom_tab`, new
//! popup disposition). CEF would load it in the ASKING page, destroying the
//! request, and then close that page when the sign-in ends, so the handler
//! cancels and `pump` opens an engine page popup instead (`ev_page_popup`,
//! the OAuth popup path). While the engine waits on that popup it exposes
//! no dialog, and `FedCm.enable` then hits a NOTREACHED in its handler, so
//! an agent that detached is not re-enabled until the wait is over.

const std = @import("std");
const cef = @import("cef");
const proto = @import("../protocol.zig");
const host_mod = @import("../cefhost.zig");
const devtools = @import("devtools_session.zig");
const host_obs = @import("observe.zig");
const host_icpt = @import("intercept.zig");
const clock = @import("../../util/clock.zig");
const Host = host_mod.Host;
const View = host_mod.View;

const method_timeout_ms: i64 = 10_000;
/// How long a closed sign-in popup may precede the engine's account list before it counts as abandoned: the
/// provider's page often closes itself the moment it reports the sign-in, a fetch ahead of the list.
const abandon_grace_ms: i64 = 3_000;
/// The provider sign-in popup's logical size, Chrome's own for this dialog.
const login_w: u16 = 500;
const login_h: u16 = 600;

/// Dialog ids are unique per helper process, so an answer can never name another view's dialog.
var next_dialog: u32 = 0;

/// One view's federated sign-in state.
pub const State = struct {
    /// The session the FedCm domain is enabled on, with its detach count then.
    on: ?*devtools.Session = null,
    detaches_seen: u32 = 0,
    /// The dialog the client was told about; 0 = none.
    dialog: u32 = 0,
    kind: proto.FedcmKind = .accounts,
    accounts: u32 = 0,
    /// One dialog takes one answer.
    answered: bool = false,
    /// The engine's own id of `dialog`, owned; empty for `login_abandoned`, which the engine knows nothing of.
    engine_id: []u8 = &.{},
    /// The provider sign-in page the engine asked for, owned; kept so an abandoned sign-in can be reopened.
    login_url: []u8 = &.{},
    /// `pump` opens the popup: `on_open_urlfrom_tab` is a CEF callback and creating a browser pumps the engine.
    login_wanted: bool = false,
    /// The engine waits on the sign-in popup and exposes no dialog: `FedCm.enable` must not be sent.
    login_pending: bool = false,
    login_view: u32 = 0,
    /// `pump` closes the popup: the list arrived, or the page left.
    login_close: bool = false,
    /// When the popup went away with the engine still waiting; 0 = it has not.
    login_gone_ms: i64 = 0,

    /// Free what is owned; the view is going away.
    pub fn clear(self: *State, gpa: std.mem.Allocator) void {
        if (self.engine_id.len != 0) gpa.free(self.engine_id);
        if (self.login_url.len != 0) gpa.free(self.login_url);
        self.* = .{};
    }
};

/// Whether the view can host a sign-in at all: a page somebody presents, in a helper that opens popups.
fn eligible(v: *const View) bool {
    return !host_mod.untrusted.enabled and host_obs.presentable(v) and v.browser != null;
}

/// Post to the view's OWNER whatever is being dispatched: account names never ride an observer's reply route.
fn postOwner(host: *Host, value: anytype) void {
    const alias = host.dispatch_alias;
    host.dispatch_alias = 0;
    defer host.dispatch_alias = alias;
    host.post(value);
}

fn mintDialog() u32 {
    next_dialog +%= 1;
    if (next_dialog == 0) next_dialog = 1;
    return next_dialog;
}

/// Withdraw the dialog the client holds, if any.
fn closeDialog(host: *Host, v: *View) void {
    const st = &v.fedcm;
    if (st.dialog == 0) return;
    postOwner(host, proto.EvFedcmClosed{ .view = v.id, .dialog = st.dialog });
    st.dialog = 0;
    st.accounts = 0;
    st.answered = false;
    if (st.engine_id.len != 0) host.gpa.free(st.engine_id);
    st.engine_id = &.{};
}

/// Submit a FedCm method and drop its request slot: measured on CEF 158, this domain's method RESULTS never reach
/// the observer (its events do), so the answer to every method here is the dialog event that follows it.
fn submit(session: *devtools.Session, browser: *cef.cef_browser_t, method: []const u8, params: ?[]const u8) bool {
    const id = session.send(browser, method, params, method_timeout_ms, .memory, "") catch return false;
    session.forget(id);
    return true;
}

/// Enable the FedCm domain on the view's current agent.
fn sync(host: *Host, v: *View) void {
    const st = &v.fedcm;
    if (!eligible(v)) return;
    const browser = v.browser orelse return;
    const session = host.devtoolsFor(v) catch return;
    if (st.on == session and st.detaches_seen == session.detaches) return;
    // A fresh agent while the engine waits on the sign-in popup: enabling now makes it describe a dialog type
    // it cannot (NOTREACHED). The wait ends with a dialog on the old agent, which is gone, or a navigation.
    if (st.login_pending) return;
    // The sink first: a dialog already up is reported from inside the enable.
    session.fedcm = .{ .ctx = v, .on_event = onEvent };
    if (!submit(session, browser, "FedCm.enable", null)) return;
    st.on = session;
    st.detaches_seen = session.detaches;
}

const Shown = struct {
    dialogId: []const u8 = "",
    dialogType: []const u8 = "",
    title: []const u8 = "",
    subtitle: ?[]const u8 = null,
    accounts: []const struct {
        email: []const u8 = "",
        name: []const u8 = "",
        givenName: []const u8 = "",
        pictureUrl: []const u8 = "",
        idpConfigUrl: []const u8 = "",
        loginState: []const u8 = "",
        termsOfServiceUrl: ?[]const u8 = null,
        privacyPolicyUrl: ?[]const u8 = null,
    } = &.{},
};

/// The engine's dialog type as this wire names it; null for one this build does not know.
pub fn kindOf(dialog_type: []const u8) ?proto.FedcmKind {
    const map = [_]struct { []const u8, proto.FedcmKind }{
        .{ "AccountChooser", .accounts },
        .{ "AutoReauthn", .auto_signin },
        .{ "ConfirmIdpLogin", .confirm_login },
        .{ "Error", .failed },
    };
    for (map) |m| if (std.mem.eql(u8, dialog_type, m[0])) return m[1];
    return null;
}

/// `FedCm.dialogShown` / `FedCm.dialogClosed`, from the session's observer.
fn onEvent(ctx: *anyopaque, method: []const u8, params: []const u8) void {
    const v: *View = @ptrCast(@alignCast(ctx));
    const host = host_mod.g_host orelse return;
    if (std.mem.eql(u8, method, "FedCm.dialogShown")) return shown(host, v, params);
    if (std.mem.eql(u8, method, "FedCm.dialogClosed")) {
        const Closed = struct { dialogId: []const u8 = "" };
        const parsed = std.json.parseFromSlice(Closed, host.gpa, params, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();
        if (v.fedcm.engine_id.len != 0 and std.mem.eql(u8, parsed.value.dialogId, v.fedcm.engine_id)) closeDialog(host, v);
    }
}

fn shown(host: *Host, v: *View, params: []const u8) void {
    const st = &v.fedcm;
    const parsed = std.json.parseFromSlice(Shown, host.gpa, params, .{ .ignore_unknown_fields = true }) catch {
        host_mod.logLine("fedcm view {d}: an unreadable dialog was left unanswered", .{v.id});
        return;
    };
    defer parsed.deinit();
    const ev = parsed.value;
    // Whatever the engine shows now, it is past the sign-in popup.
    st.login_pending = false;
    st.login_gone_ms = 0;
    if (st.login_view != 0) st.login_close = true;
    closeDialog(host, v);
    const kind = kindOf(ev.dialogType) orelse {
        host_mod.logLine("fedcm view {d}: dialog type \"{s}\" is unknown and was left unanswered", .{ v.id, ev.dialogType });
        return;
    };
    if (ev.dialogId.len == 0) return;
    const accounts = host.gpa.alloc(proto.FedcmAccount, ev.accounts.len) catch return;
    defer host.gpa.free(accounts);
    for (accounts, ev.accounts) |*out, a| out.* = .{
        .name = a.name,
        .email = a.email,
        .given_name = a.givenName,
        .picture_url = a.pictureUrl,
        .idp = a.idpConfigUrl,
        .terms_url = a.termsOfServiceUrl orelse "",
        .privacy_url = a.privacyPolicyUrl orelse "",
        .flags = if (std.mem.eql(u8, a.loginState, "SignUp")) proto.fedcm_account_new else 0,
    };
    st.engine_id = host.gpa.dupe(u8, ev.dialogId) catch return;
    st.dialog = mintDialog();
    st.kind = kind;
    st.accounts = @intCast(accounts.len);
    st.answered = false;
    postOwner(host, proto.EvFedcmDialog{
        .view = v.id,
        .dialog = st.dialog,
        .kind = @intFromEnum(kind),
        .title = ev.title,
        .subtitle = ev.subtitle orelse "",
        .accounts = accounts,
    });
}

/// The method that carries `action` for a dialog of `kind`; null when the answer does not fit the dialog.
pub fn methodFor(kind: proto.FedcmKind, action: proto.FedcmAct, account: u32, accounts: u32) ?enum { select, proceed, dismiss, close } {
    return switch (action) {
        .select => if (kind == .accounts and account < accounts) .select else null,
        .proceed => if (kind == .confirm_login) .proceed else null,
        .dismiss => .dismiss,
        .close => .close,
        _ => null,
    };
}

/// `fedcm_decision`: the owner's answer to the dialog it names.
pub fn decision(self: *Host, req: proto.FedcmDecision) void {
    const v = self.find(req.view) orelse return;
    const st = &v.fedcm;
    if (req.dialog == 0 or req.dialog != st.dialog or st.answered) return;
    const action: proto.FedcmAct = @enumFromInt(req.action);
    if (st.kind == .login_abandoned) {
        // Ours, not the engine's: its request is still waiting on the popup.
        closeDialog(self, v);
        if (action == .proceed and st.login_url.len != 0) st.login_wanted = true;
        return;
    }
    const what = methodFor(st.kind, action, req.account, st.accounts) orelse return;
    const session = st.on orelse return;
    const browser = v.browser orelse return;
    if (v.devtools != session) return;
    var out: std.Io.Writer.Allocating = .init(self.gpa);
    defer out.deinit();
    const method: []const u8 = switch (what) {
        .select => blk: {
            std.json.Stringify.value(.{ .dialogId = st.engine_id, .accountIndex = req.account }, .{}, &out.writer) catch return;
            break :blk "FedCm.selectAccount";
        },
        .proceed => blk: {
            std.json.Stringify.value(.{ .dialogId = st.engine_id, .dialogButton = "ConfirmIdpLoginContinue" }, .{}, &out.writer) catch return;
            break :blk "FedCm.clickDialogButton";
        },
        .dismiss, .close => blk: {
            std.json.Stringify.value(.{ .dialogId = st.engine_id, .triggerCooldown = what == .close }, .{}, &out.writer) catch return;
            break :blk "FedCm.dismissDialog";
        },
    };
    // Before the send: the engine closes the dialog from INSIDE it, and that event resets this state.
    st.answered = true;
    if (!submit(session, browser, method, out.written())) st.answered = false;
}

/// The engine asked for a popup window through `on_open_urlfrom_tab`. Only the FedCM controller does that here;
/// left alone, CEF loads the url in the asking page and the controller later CLOSES that page.
pub fn onOpenUrlFromTab(
    _: [*c]cef.cef_request_handler_t,
    browser: [*c]cef.cef_browser_t,
    frame: [*c]cef.cef_frame_t,
    target_url: [*c]const cef.cef_string_t,
    disposition: cef.cef_window_open_disposition_t,
    _: c_int,
) callconv(.c) c_int {
    defer host_mod.releaseArg(browser);
    defer host_mod.releaseArg(frame);
    if (disposition != cef.CEF_WOD_NEW_POPUP) return 0;
    const host = host_mod.g_host orelse return 1;
    const v = host_mod.viewOf(browser) orelse return 1;
    // The views `on_before_popup` refuses a popup refuse this one: the request then waits, unanswered.
    if (!eligible(v) or host_icpt.guardedView(v.id)) return 1;
    var url = host_mod.Utf8.init(target_url);
    defer url.free();
    if (url.slice().len == 0) return 1;
    const owned = host.gpa.dupe(u8, url.slice()) catch return 1;
    const st = &v.fedcm;
    if (st.login_url.len != 0) host.gpa.free(st.login_url);
    st.login_url = owned;
    st.login_wanted = true;
    st.login_pending = true;
    st.login_gone_ms = 0;
    return 1;
}

/// A main-frame document committed: the engine ended whatever sign-in the previous one was waiting on.
pub fn onMainLoadStart(host: *Host, v: *View) void {
    const st = &v.fedcm;
    st.login_pending = false;
    st.login_wanted = false;
    st.login_gone_ms = 0;
    if (st.login_view != 0) st.login_close = true;
    // The engine closes its own dialogs with the document; this one it never knew.
    if (st.dialog != 0 and st.kind == .login_abandoned) closeDialog(host, v);
}

/// The view's browser is gone, and its agent with it: nothing held there can be answered any more.
pub fn browserGone(host: *Host, v: *View) void {
    const st = &v.fedcm;
    closeDialog(host, v);
    st.on = null;
    st.login_pending = false;
    st.login_wanted = false;
    st.login_gone_ms = 0;
    // The popup is a page of its own by now and outlives its opener, as a popup does in every browser.
    st.login_view = 0;
    st.login_close = false;
}

fn abandoned(host: *Host, v: *View) void {
    const st = &v.fedcm;
    closeDialog(host, v);
    st.dialog = mintDialog();
    st.kind = .login_abandoned;
    st.accounts = 0;
    st.answered = false;
    postOwner(host, proto.EvFedcmDialog{
        .view = v.id,
        .dialog = st.dialog,
        .kind = @intFromEnum(proto.FedcmKind.login_abandoned),
        .title = "",
        .subtitle = "",
        .accounts = &.{},
    });
}

/// Advance every view: enable the domain on a new agent, open and close the sign-in popup, notice an abandoned
/// one. Called from the host watchdog, outside every CEF callback.
pub fn pump(host: *Host, now_ms: i64) void {
    // Opening or closing a popup changes `host.views`; start over after either.
    var i: usize = 0;
    while (i < host.views.items.len) {
        const v = host.views.items[i];
        i += 1;
        const st = &v.fedcm;
        sync(host, v);
        if (st.login_close) {
            st.login_close = false;
            const popup = st.login_view;
            st.login_view = 0;
            if (popup != 0) if (host.findAny(popup)) |pv| if (pv.page_popup and pv.opener_view == v.id) {
                host.destroyView(popup);
                i = 0;
                continue;
            };
        }
        if (st.login_wanted) {
            st.login_wanted = false;
            // A second request for the same sign-in replaces the first popup.
            if (st.login_view != 0) if (host.findAny(st.login_view)) |pv| if (pv.page_popup and pv.opener_view == v.id) host.destroyView(st.login_view);
            st.login_view = host.openEnginePopup(v, st.login_url, login_w, login_h);
            st.login_gone_ms = if (st.login_view == 0) now_ms - abandon_grace_ms else 0;
            i = 0;
            continue;
        }
        if (st.login_view != 0 and host.findAny(st.login_view) == null) {
            st.login_view = 0;
            if (st.login_pending) st.login_gone_ms = now_ms;
        }
        if (st.login_pending and st.login_gone_ms != 0 and now_ms - st.login_gone_ms >= abandon_grace_ms) {
            st.login_gone_ms = 0;
            abandoned(host, v);
        }
    }
}

test "an engine dialog type maps to the wire kind and an unknown one to nothing" {
    const t = std.testing;
    try t.expectEqual(proto.FedcmKind.accounts, kindOf("AccountChooser").?);
    try t.expectEqual(proto.FedcmKind.auto_signin, kindOf("AutoReauthn").?);
    try t.expectEqual(proto.FedcmKind.confirm_login, kindOf("ConfirmIdpLogin").?);
    try t.expectEqual(proto.FedcmKind.failed, kindOf("Error").?);
    try t.expect(kindOf("SomethingNewer") == null);
    try t.expect(kindOf("") == null);
}

test "an answer is sent only when it fits the dialog it names" {
    const t = std.testing;
    try t.expect(methodFor(.accounts, .select, 1, 2).? == .select);
    // An index past the list, and an account for a dialog that offers none.
    try t.expect(methodFor(.accounts, .select, 2, 2) == null);
    try t.expect(methodFor(.auto_signin, .select, 0, 1) == null);
    try t.expect(methodFor(.confirm_login, .select, 0, 0) == null);
    try t.expect(methodFor(.confirm_login, .proceed, 0, 0).? == .proceed);
    try t.expect(methodFor(.accounts, .proceed, 0, 2) == null);
    try t.expect(methodFor(.failed, .dismiss, 0, 0).? == .dismiss);
    try t.expect(methodFor(.auto_signin, .close, 0, 1).? == .close);
    try t.expect(methodFor(.accounts, @enumFromInt(77), 0, 2) == null);
}

test "the engine's dialog report is read with its optional members absent" {
    const t = std.testing;
    const json = "{\"dialogId\":\"4\",\"dialogType\":\"AccountChooser\",\"title\":\"Sign in to rp.test\"," ++
        "\"accounts\":[{\"accountId\":\"a\",\"email\":\"a@idp.test\",\"name\":\"A\",\"givenName\":\"A\",\"pictureUrl\":\"\"," ++
        "\"idpConfigUrl\":\"https://idp.test/c.json\",\"idpLoginUrl\":\"https://idp.test/l\",\"loginState\":\"SignUp\"," ++
        "\"privacyPolicyUrl\":\"https://rp.test/pp\"}]}";
    const parsed = try std.json.parseFromSlice(Shown, t.allocator, json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try t.expectEqualStrings("4", parsed.value.dialogId);
    try t.expect(parsed.value.subtitle == null);
    try t.expectEqual(@as(usize, 1), parsed.value.accounts.len);
    try t.expectEqualStrings("https://rp.test/pp", parsed.value.accounts[0].privacyPolicyUrl.?);
    try t.expect(parsed.value.accounts[0].termsOfServiceUrl == null);
}
