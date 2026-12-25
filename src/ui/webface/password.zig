//! Password fill, from a running KeePassXC (`keepassclient.zig`) or else the
//! Secret Service (`secrets.zig`). Split out of `webface.zig`; the `WebFace`
//! methods are free functions taking `*WebFace`, re-exported from `WebFace` by
//! name.
//!
//! Nothing is filled in on its own: the passwords are read when the user asks
//! for them. Saving one is `savelogin.zig`'s.
//!
//! The page's own script (`login.js`) says which field is which and puts the
//! cursor there. The password goes in as key presses, never as a script, so
//! no log and no eval result has it, and only while the page is still the
//! site it was asked for.

const std = @import("std");
const c = @import("../../c.zig").c;
const cast = @import("../../util/cast.zig");
const classicmenu = @import("../browser/classicmenu.zig");
const keepassclient = @import("../keepassclient.zig");
const keepassxc = @import("../../web/keepassxc.zig");
const savelogin = @import("savelogin.zig");
const secrets = @import("../secrets.zig");
const webstore = @import("../../mux/webstore.zig");
const host_mod = @import("../webface.zig");
const WebFace = host_mod.WebFace;

/// A login on its way into the page.
pub const Fill = struct {
    /// Of the script that is looking for a field.
    script: u32,
    /// The site it is for.
    origin: []u8,
    /// Emptied once it is typed.
    login: []u8,
    password: []u8,
    /// What KeePassXC calls the login if it has one-time codes for it, else "".
    uuid: []u8,
    /// The code, once it was asked for.
    code: []u8 = &.{},
    typed: enum { nothing, login, password } = .nothing,
};

/// The logins offered in one menu, owned by its Root. Those of the keyring
/// have no secret yet: it is read for the row the user picks.
const Offer = struct {
    allocator: std.mem.Allocator,
    view: u32,
    url: []u8,
    from: union(enum) {
        keyring: secrets.Matches,
        keepassxc: []Login,
    },
    rows: []Row = &.{},

    const Login = struct { login: []u8, password: []u8, uuid: []u8 };
    /// One row's user-data, borrowed from its Offer.
    const Row = struct { offer: *Offer, index: usize };

    fn create(gpa: std.mem.Allocator, view: u32, url: []const u8, from: @FieldType(Offer, "from"), n: usize) !*Offer {
        const self = try gpa.create(Offer);
        errdefer gpa.destroy(self);
        const own_url = try gpa.dupe(u8, url);
        errdefer gpa.free(own_url);
        self.* = .{ .allocator = gpa, .view = view, .url = own_url, .from = from, .rows = try gpa.alloc(Row, n) };
        for (self.rows, 0..) |*row, i| row.* = .{ .offer = self, .index = i };
        return self;
    }

    fn label(self: *const Offer, i: usize, buf: []u8) []const u8 {
        return switch (self.from) {
            .keyring => |m| fillRowLabel(buf, m.items[i]),
            .keepassxc => |logins| if (logins[i].login.len != 0) logins[i].login else "(no user name)",
        };
    }

    fn free(user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(Offer, user);
        const gpa = self.allocator;
        switch (self.from) {
            .keyring => |*m| m.deinit(),
            .keepassxc => |logins| freeLogins(gpa, logins),
        }
        gpa.free(self.rows);
        gpa.free(self.url);
        gpa.destroy(self);
    }
};

fn copyLogins(gpa: std.mem.Allocator, from: []const keepassxc.Login) ![]Offer.Login {
    const out = try gpa.alloc(Offer.Login, from.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |l| freeLogin(gpa, l);
        gpa.free(out);
    }
    for (out, from) |*to, l| {
        const name = try gpa.dupe(u8, l.login);
        errdefer gpa.free(name);
        const password = try gpa.dupe(u8, l.password);
        errdefer secrets.zeroFree(gpa, password);
        to.* = .{ .login = name, .password = password, .uuid = try gpa.dupe(u8, codeOf(l)) };
        n += 1;
    }
    return out;
}

/// The login to ask a one-time code by, "" when it has none.
fn codeOf(l: keepassxc.Login) []const u8 {
    return if (l.totp.len != 0) l.uuid else "";
}

fn freeLogin(gpa: std.mem.Allocator, l: Offer.Login) void {
    gpa.free(l.login);
    gpa.free(l.uuid);
    secrets.zeroFree(gpa, l.password);
}

fn freeLogins(gpa: std.mem.Allocator, logins: []Offer.Login) void {
    for (logins) |l| freeLogin(gpa, l);
    gpa.free(logins);
}

pub fn fillPassword(self: *WebFace) void {
    if (self.widgets_dead) return;
    if (!self.view_live) return self.toast("This pane has no live web page.");
    const url: []const u8 = self.url orelse "";
    if (secrets.hostOf(url).len == 0) return self.toast("This page has no address to match a saved login against.");
    // Its user keeps his passwords there: the keyring is not asked as well,
    // which could ask him to open a wallet he does not use.
    if (keepassclient.ask(self.allocator, self.view, url, .logins, &onKeepassxc)) return;
    fillFromKeyring(self, url);
}

fn onKeepassxc(view: u32, url: []const u8, answer: keepassclient.Answer) void {
    const self = host_mod.findFaceGlobal(view) orelse return;
    if (self.widgets_dead) return;
    const logins = switch (answer) {
        .naming => return self.toast("KeePassXC asks you to name this browser, once. Do that in its window."),
        .locked => return self.toast("KeePassXC is locked. The login is filled in when you unlock it."),
        .none => return noLogin(self, url),
        .refused => return self.toast("KeePassXC gives this browser no logins until you name it."),
        .logins => |l| l,
        else => return self.toast("KeePassXC did not answer."),
    };
    if (logins.len == 1) return typeLogin(self, url, logins[0].login, logins[0].password, codeOf(logins[0]));
    const own = copyLogins(self.allocator, logins) catch return;
    const offer = Offer.create(self.allocator, view, url, .{ .keepassxc = own }, own.len) catch return freeLogins(self.allocator, own);
    popupOffer(self, offer);
}

fn fillFromKeyring(self: *WebFace, url: []const u8) void {
    var matches = secrets.findForHost(self.allocator, secrets.hostOf(url)) catch |err| return self.toast(switch (err) {
        error.NoBus, error.NoService => "No password manager answered. KeePassXC does once its Browser Integration is switched on.",
        else => "Could not read the keyring.",
    });
    if (matches.items.len == 0) {
        matches.deinit();
        return noLogin(self, url);
    }
    const offer = Offer.create(self.allocator, self.view, url, .{ .keyring = matches }, matches.items.len) catch return matches.deinit();
    popupOffer(self, offer);
}

fn noLogin(self: *WebFace, url: []const u8) void {
    var buf: [320]u8 = undefined;
    self.toast(std.fmt.bufPrint(&buf, "No saved login for {s}.", .{secrets.hostOf(url)}) catch "No saved login for this site.");
}

/// Takes `offer`.
fn popupOffer(self: *WebFace, offer: *Offer) void {
    const root = classicmenu.Root.create(self.allocator) orelse return Offer.free(offer);
    root.own(&Offer.free, offer);
    const menu = root.top();
    var text: [512]u8 = undefined;
    var label: [512]u8 = undefined;
    for (offer.rows) |*row| menu.itemIcon(
        classicmenu.escapeLabel(offer.label(row.index, &text), &label),
        .{ .name = "dialog-password-symbolic" },
        &onPick,
        row,
    );
    const w: f64 = @floatFromInt(c.gtk_widget_get_width(self.view_area));
    _ = root.popup(self.view_area, w / 2, 24);
}

/// "user (label)", or the label alone for an entry with no login
/// name. A locked entry says so: picking it may still fail.
fn fillRowLabel(buf: []u8, m: secrets.Match) []const u8 {
    const lock: []const u8 = if (m.locked) " [locked]" else "";
    if (m.username.len != 0 and m.label.len != 0)
        return std.fmt.bufPrint(buf, "{s} ({s}){s}", .{ m.username, m.label, lock }) catch m.username;
    if (m.username.len != 0)
        return std.fmt.bufPrint(buf, "{s}{s}", .{ m.username, lock }) catch m.username;
    return std.fmt.bufPrint(buf, "{s}{s}", .{ m.label, lock }) catch m.label;
}

fn onPick(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const row = cast.userData(Offer.Row, user);
    const offer = row.offer;
    const self = host_mod.findFaceGlobal(offer.view) orelse return;
    switch (offer.from) {
        .keepassxc => |logins| typeLogin(self, offer.url, logins[row.index].login, logins[row.index].password, logins[row.index].uuid),
        .keyring => |m| fillFrom(self, offer.url, m.items[row.index]),
    }
}

/// Fetch one entry's secret and type it. The buffer is wiped by
/// `zeroFree` on every path, and the secret is never formatted
/// into a toast, a title or a log line.
fn fillFrom(self: *WebFace, url: []const u8, m: secrets.Match) void {
    if (self.widgets_dead or !self.view_live) return;
    const secret = secrets.fetchSecret(self.allocator, m.path, m.locked) catch |err| {
        self.toast(switch (err) {
            error.Locked => "That entry is locked. Unlock the keyring, then try again.",
            error.NoBus, error.NoService => "The password manager stopped answering.",
            else => "Could not read that entry's password.",
        });
        return;
    };
    defer secrets.zeroFree(self.allocator, secret);
    typeLogin(self, url, m.username, secret, "");
}

/// Type a login into the form of the page, which must still be the site of
/// `url`. `uuid` is as in `Fill`.
fn typeLogin(self: *WebFace, url: []const u8, login: []const u8, password: []const u8, uuid: []const u8) void {
    if (self.widgets_dead or !self.view_live) return;
    self.dropFill();
    if (!typeable(login) or !typeable(password)) return self.toast("That entry's password is not text that can be typed.");
    var buf: [512]u8 = undefined;
    const origin = webstore.originOf(&buf, url) orelse return;
    // The menu, or the address bar, had the keyboard.
    _ = c.gtk_widget_grab_focus(self.view_area);
    savelogin.noteKnown(origin, password);
    startFill(self, origin, login, password, uuid) catch self.toast("Could not look for the login form of this page. Try again.");
}

fn startFill(self: *WebFace, origin: []const u8, login: []const u8, password: []const u8, uuid: []const u8) !void {
    const gpa = self.allocator;
    const own_origin = try gpa.dupe(u8, origin);
    errdefer gpa.free(own_origin);
    const own_login = try gpa.dupe(u8, login);
    errdefer gpa.free(own_login);
    const own_password = try gpa.dupe(u8, password);
    errdefer secrets.zeroFree(gpa, own_password);
    const own_uuid = try gpa.dupe(u8, uuid);
    errdefer gpa.free(own_uuid);
    const script = try findField(self, if (login.len != 0) "user" else "password", "");
    self.fill = .{ .script = script, .origin = own_origin, .login = own_login, .password = own_password, .uuid = own_uuid };
}

pub fn dropFill(self: *WebFace) void {
    const fill = self.fill orelse return;
    self.fill = null;
    self.allocator.free(fill.origin);
    self.allocator.free(fill.login);
    self.allocator.free(fill.uuid);
    self.allocator.free(fill.code);
    secrets.zeroFree(self.allocator, fill.password);
}

/// Run `login.js`; `onScript` has its answer.
/// @param typed  the name, or the length of the password.
fn findField(self: *WebFace, step: []const u8, typed: anytype) !u32 {
    const gpa = self.allocator;
    const args = try std.json.Stringify.valueAlloc(gpa, .{ step, typed }, .{});
    defer gpa.free(args);
    const code = try std.fmt.allocPrint(gpa, "({s})(...{s})", .{ @embedFile("login.js"), args });
    defer gpa.free(code);
    return self.autoEval(code, true, 4000, 0, false) orelse error.Busy;
}

/// An eval of this page is done.
/// @return whether it was the script that looks for a login field.
pub fn onScript(self: *WebFace) bool {
    const fill = self.fill orelse return false;
    const result = self.autoTake(fill.script) orelse return false;
    defer self.allocator.free(result.text);
    const Said = struct { value: []const u8 };
    const said = std.json.parseFromSlice(Said, self.allocator, result.text, .{ .ignore_unknown_fields = true }) catch {
        self.dropFill();
        self.toast("Could not look for the login form of this page.");
        return true;
    };
    defer said.deinit();
    // A page can put its own function in the place of `eval` and answer with
    // anything, so the browser is asked where it is as well: whoever opened
    // this tab could have sent it to another site meanwhile.
    var buf: [512]u8 = undefined;
    const here = webstore.originOf(&buf, self.url orelse "") orelse "";
    fillField(self, if (std.mem.eql(u8, here, fill.origin)) Found.parse(said.value.value, fill.origin) else .elsewhere);
    return true;
}

/// What has the cursor now.
const Found = enum {
    user,
    password,
    code,
    nothing,
    /// A frame of another site.
    frame,
    /// The page is not the site the login is for.
    elsewhere,

    fn parse(answer: []const u8, origin: []const u8) Found {
        const space = std.mem.lastIndexOfScalar(u8, answer, ' ') orelse return .nothing;
        if (!std.mem.eql(u8, answer[0..space], origin)) return .elsewhere;
        const what = answer[space + 1 ..];
        return for ([_]Found{ .user, .password, .code, .frame }) |f| {
            if (std.mem.eql(u8, what, @tagName(f))) break f;
        } else .nothing;
    }
};

fn fillField(self: *WebFace, found: Found) void {
    const fill = if (self.fill) |*f| f else return;
    switch (found) {
        .user => if (fill.login.len != 0) {
            typeIntoPage(self, fill.login);
            fill.typed = .login;
            fill.script = findField(self, "password", fill.login) catch return self.dropFill();
            self.allocator.free(fill.login);
            fill.login = &.{};
            return;
        },
        .password => {
            typeIntoPage(self, fill.password);
            fill.typed = .password;
            if (fill.uuid.len != 0) {
                fill.script = findField(self, "code", std.unicode.calcUtf16LeLen(fill.password) catch 0) catch return self.dropFill();
                return;
            }
        },
        .code => if (fill.code.len != 0) {
            typeIntoPage(self, fill.code);
        } else if (fill.uuid.len == 0) {
            self.toast("This login has no one-time code in KeePassXC.");
        } else if (keepassclient.ask(self.allocator, self.view, self.url orelse "", .{ .code = fill.uuid }, &onCode)) {
            return;
        } else self.toast("KeePassXC did not answer."),
        // A site that asks for the name first has no field for the password
        // yet, and one for the code comes with the next page.
        .nothing => if (fill.typed == .nothing) self.toast("There is no login form on this page."),
        .frame => self.toast("The login form belongs to another site, shown inside this page. Type the login yourself."),
        .elsewhere => self.toast("This page is not the site the login was for, so nothing was typed."),
    }
    self.dropFill();
}

/// The code of the login on its way into the page. The page may have moved on
/// meanwhile, so it is asked for its field again.
fn onCode(view: u32, _: []const u8, answer: keepassclient.Answer) void {
    const self = host_mod.findFaceGlobal(view) orelse return;
    const fill = if (self.fill) |*f| f else return;
    switch (answer) {
        .naming, .locked => return,
        .code => |code| if (typeable(code)) {
            fill.code = self.allocator.dupe(u8, code) catch return self.dropFill();
            fill.script = findField(self, "code", "") catch return self.dropFill();
            return;
        },
        else => {},
    }
    self.dropFill();
    self.toast("KeePassXC gave no one-time code.");
}

/// Key presses can hold it: a line break would send the form.
fn typeable(text: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |ch| if (ch < 0x20 or ch == 0x7f) return false;
    return true;
}

/// Type `text` as ordinary key presses. `gdk_unicode_to_keyval`
/// round-trips through the helper's `gdk_keyval_to_unicode`, so
/// non-Latin1 characters survive.
fn typeIntoPage(self: *WebFace, text: []const u8) void {
    var it = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
    while (it.nextCodepoint()) |cp| tapKeyval(self, c.gdk_unicode_to_keyval(cp));
}

fn tapKeyval(self: *WebFace, keyval: c.guint) void {
    _ = self.sendKey(.down, keyval, 0, 0);
    _ = self.sendKey(.up, keyval, 0, 0);
}

test "a login is typed only into the site it is for" {
    const t = std.testing;
    try t.expectEqual(Found.user, Found.parse("https://a.example user", "https://a.example"));
    try t.expectEqual(Found.code, Found.parse("https://a.example code", "https://a.example"));
    try t.expectEqual(Found.nothing, Found.parse("https://a.example ", "https://a.example"));
    try t.expectEqual(Found.elsewhere, Found.parse("https://b.example password", "https://a.example"));
    try t.expectEqual(Found.nothing, Found.parse("https://a.example elsewhere", "https://a.example"));
    try t.expect(typeable("p\u{e4}ss w\u{f6}rd") and !typeable("a\nb") and !typeable("\xff"));
}
