//! "Save this login in KeePassXC?", asked above a page after a login that was
//! typed into it by hand (capability "login-watch"; the helper side is
//! `src/web/cefhost/loginwatch.zig`). Split out of `webface.zig` like the
//! other questions.
//!
//! The password is in memory from here until it is answered, or for five
//! minutes, and nowhere else. Whether KeePassXC has the login already is only
//! asked after Save: that question can bring up its window. So a login that
//! KeePassXC filled in, or that was answered before, is known by a keyed hash
//! and not offered again.

const std = @import("std");
const c = @import("../../c.zig").c;
const cast = @import("../../util/cast.zig");
const keepassclient = @import("../keepassclient.zig");
const proto = @import("../../web/protocol.zig");
const secrets = @import("../secrets.zig");
const webstore = @import("../webstore.zig");
const host_mod = @import("../webface.zig");
const WebFace = host_mod.WebFace;

const KEEP_MS: c.guint = 5 * 60 * 1000;

/// `web_offer_save_login`.
pub var enabled = true;

const Offer = struct {
    origin: []u8,
    password: []u8,
};

pub const State = struct {
    bar: *c.GtkWidget = undefined,
    label: *c.GtkWidget = undefined,
    name: *c.GtkWidget = undefined,
    offer: ?Offer = null,
    timer: c.guint = 0,
    /// What the helper was told last for this view.
    watching: bool = false,
};

const Hash = std.crypto.hash.Blake3;
const Mark = [16]u8;

/// Passwords by site that need no offer. A ring, like short-term memory.
const Known = struct {
    key: [Hash.key_length]u8 = undefined,
    ready: bool = false,
    marks: [64]Mark = undefined,
    n: usize = 0,

    fn mark(self: *Known, origin: []const u8, password: []const u8) ?Mark {
        if (!self.ready) {
            if (c.getentropy(&self.key, self.key.len) != 0) return null;
            self.ready = true;
        }
        var h = Hash.init(.{ .key = self.key });
        h.update(origin);
        h.update("\x00");
        h.update(password);
        var out: Mark = undefined;
        h.final(&out);
        return out;
    }

    fn add(self: *Known, origin: []const u8, password: []const u8) void {
        if (self.has(origin, password)) return;
        self.marks[self.n % self.marks.len] = self.mark(origin, password) orelse return;
        self.n += 1;
    }

    fn has(self: *Known, origin: []const u8, password: []const u8) bool {
        return self.find(self.mark(origin, password) orelse return false) != null;
    }

    fn find(self: *Known, m: Mark) ?*Mark {
        return for (self.marks[0..@min(self.n, self.marks.len)]) |*k| {
            if (std.mem.eql(u8, k, &m)) break k;
        } else null;
    }

    fn drop(self: *Known, m: Mark) void {
        if (self.find(m)) |k| k.* = @splat(0);
    }
};

var known: Known = .{};
/// The login KeePassXC was last asked to save.
var saving: Mark = @splat(0);

/// This password came from where logins are kept.
pub fn noteKnown(origin: []const u8, password: []const u8) void {
    known.add(origin, password);
}

/// Build the hidden strip into the face's root box.
pub fn build(self: *WebFace) void {
    const bar = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    self.save.bar = bar;
    c.gtk_widget_add_css_class(bar, "sketerm-web-fedcm");
    self.save.label = c.gtk_label_new("");
    c.gtk_label_set_wrap(@ptrCast(self.save.label), 1);
    c.gtk_label_set_xalign(@ptrCast(self.save.label), 0);
    c.gtk_box_append(@ptrCast(bar), self.save.label);

    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8);
    self.save.name = c.gtk_entry_new();
    c.gtk_entry_set_placeholder_text(@ptrCast(self.save.name), "User name");
    c.gtk_editable_set_width_chars(@ptrCast(self.save.name), 8);
    c.gtk_editable_set_max_width_chars(@ptrCast(self.save.name), 40);
    c.gtk_widget_set_hexpand(self.save.name, 1);
    _ = c.g_signal_connect_data(@ptrCast(self.save.name), "activate", @ptrCast(&onSave), self, null, 0);
    self.track(self.save.name);
    c.gtk_box_append(@ptrCast(row), self.save.name);
    inline for (.{ .{ "Never Here", &onNever }, .{ "Not Now", &onNotNow }, .{ "Save", &onSave } }) |spec| {
        const btn = c.gtk_button_new_with_label(spec[0]);
        _ = c.g_signal_connect_data(@ptrCast(btn), "clicked", @ptrCast(spec[1]), self, null, 0);
        self.track(btn);
        c.gtk_box_append(@ptrCast(row), btn);
    }
    c.gtk_box_append(@ptrCast(bar), row);
    c.gtk_widget_set_visible(bar, 0);
    c.gtk_box_append(@ptrCast(self.root_box), bar);
}

/// Tell the helper whether to say which logins are typed into the page: only
/// while a KeePassXC is there, or a password would leave the page for nothing.
/// Asked again at every page, as it can start and end meanwhile.
pub fn pushLoginWatch(self: *WebFace) void {
    if (!self.view_live or self.borrowed() or !self.cl.has(.login_watch)) return;
    const on = enabled and !self.isPrivate() and keepassclient.running();
    if (on == self.save.watching) return;
    self.save.watching = on;
    self.cl.post(proto.LoginWatch{ .view = self.view, .on = @intFromBool(on) });
}

pub fn onLoginUsed(self: *WebFace, ev: proto.EvLoginUsed) void {
    if (self.widgets_dead or !enabled or self.observed or self.isPrivate()) return;
    if (known.has(ev.origin, ev.password) or self.rememberedSetting(ev.origin, webstore.perm_save_login) == false) return;
    if (!keepassclient.running()) return;
    self.dropSave();
    offerIt(self, ev) catch return;
}

fn offerIt(self: *WebFace, ev: proto.EvLoginUsed) !void {
    const gpa = self.allocator;
    const origin = try gpa.dupe(u8, ev.origin);
    errdefer gpa.free(origin);
    const name = try gpa.dupeSentinel(u8, ev.login, 0);
    defer gpa.free(name);
    self.save.offer = .{ .origin = origin, .password = try gpa.dupe(u8, ev.password) };
    var buf: [400]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, "Save this login for {s} in KeePassXC?", .{secrets.hostOf(origin)}, 0) catch "Save this login in KeePassXC?";
    c.gtk_label_set_text(@ptrCast(self.save.label), text.ptr);
    c.gtk_editable_set_text(@ptrCast(self.save.name), name.ptr);
    c.gtk_widget_set_visible(self.save.bar, 1);
    self.save.timer = c.g_timeout_add(KEEP_MS, @ptrCast(&onOld), self);
}

/// Forget the login on offer. The strip survives a navigation: the page after
/// a login is another one.
pub fn dropSave(self: *WebFace) void {
    if (self.save.timer != 0) _ = c.g_source_remove(self.save.timer);
    self.save.timer = 0;
    if (!self.widgets_dead) c.gtk_widget_set_visible(self.save.bar, 0);
    const offer = self.save.offer orelse return;
    self.save.offer = null;
    self.allocator.free(offer.origin);
    secrets.zeroFree(self.allocator, offer.password);
}

fn onOld(user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(WebFace, user);
    self.save.timer = 0;
    self.dropSave();
    return 0;
}

fn onSave(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(WebFace, user);
    const offer = self.save.offer orelse return;
    defer self.dropSave();
    const name = std.mem.span(@as([*:0]const u8, c.gtk_editable_get_text(@ptrCast(self.save.name))));
    // The page's path can hold a token, and every page of the site has the login.
    if (!keepassclient.ask(self.allocator, self.view, offer.origin, .{ .save = .{ .login = name, .password = offer.password } }, &onKeepassxc))
        return self.toast("KeePassXC is not running any more, so the login was not saved.");
    known.add(offer.origin, offer.password);
    saving = known.mark(offer.origin, offer.password) orelse return;
}

fn onNotNow(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(WebFace, user);
    if (self.save.offer) |offer| known.add(offer.origin, offer.password);
    self.dropSave();
}

fn onNever(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(WebFace, user);
    if (self.save.offer) |offer| self.rememberSetting(offer.origin, webstore.perm_save_login, false);
    self.dropSave();
}

fn onKeepassxc(view: u32, _: []const u8, answer: keepassclient.Answer) void {
    switch (answer) {
        .naming, .locked, .saved, .already => {},
        // It may be offered again.
        else => known.drop(saving),
    }
    const self = host_mod.findFaceGlobal(view) orelse return;
    if (self.widgets_dead) return;
    self.toast(switch (answer) {
        .naming => "KeePassXC asks you to name this browser, once. Do that in its window.",
        .locked => "KeePassXC is locked. The login is saved when you unlock it.",
        .saved => "KeePassXC saved the login.",
        .already => "KeePassXC has this login already.",
        .refused => "KeePassXC takes no logins from this browser until you name it.",
        else => "KeePassXC did not save the login.",
    });
}

test "savelogin: what was answered is known, by site and password" {
    const t = std.testing;
    var k: Known = .{};
    try t.expect(!k.has("https://a.example", "one"));
    k.add("https://a.example", "one");
    try t.expect(k.has("https://a.example", "one"));
    try t.expect(!k.has("https://a.example", "two") and !k.has("https://b.example", "one"));
    k.drop(k.mark("https://a.example", "one").?);
    try t.expect(!k.has("https://a.example", "one"));
    k.add("https://a.example", "one");
    // The oldest makes room.
    for (0..k.marks.len) |i| {
        var buf: [32]u8 = undefined;
        k.add("https://c.example", try std.fmt.bufPrint(&buf, "{d}", .{i}));
    }
    try t.expect(!k.has("https://a.example", "one") and k.has("https://c.example", "0"));
}
