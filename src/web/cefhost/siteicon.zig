//! The icon of a site (capability "site-icon"), fetched when a client asks:
//! nobody looks at a headless page's.
//!
//! The page's own renderer fetches and decodes it: over the page's route, in
//! its identity, without cookies, and with a site's picture in no process but
//! that site's. What leaves it is `proto.SITE_ICON_PX` square at most and
//! goes to the client as pixels, so nobody decodes it again.

const std = @import("std");
const cef = @import("cef");
const proto = @import("../protocol.zig");
const host_mod = @import("../cefhost.zig");

const Host = host_mod.Host;
const View = host_mod.View;

/// Addresses tried for one page: the first may be of a kind Chromium cannot
/// draw, or not be there.
const MAX_TRIES = 4;
/// Of all of them together; a `data:` one holds the picture.
const MAX_URLS = 256 * 1024;

/// Twice the size it is shown at. MEASURED on CEF 158: a picture up to twice
/// this large comes as it is, a larger one is made this large.
const WANTED_PX = 32;

/// The icons a document named.
pub const State = struct {
    /// Each ends with a NUL.
    urls: std.ArrayList(u8) = .empty,
    /// What is left of `urls` to try for the request under way.
    left: usize = 0,
    /// A fetch of another number answers a question that is over.
    serial: u32 = 0,

    pub fn deinit(self: *State, gpa: std.mem.Allocator) void {
        self.urls.deinit(gpa);
        self.* = .{ .serial = self.serial +% 1 };
    }

    fn next(self: *State) ?[]const u8 {
        const rest = self.urls.items[self.urls.items.len - self.left ..];
        const len = std.mem.indexOfScalar(u8, rest, 0) orelse return null;
        self.left -= len + 1;
        return rest[0..len];
    }
};

/// A document names its icons anew, or a script changed them. An address
/// that does not fit is as good as none.
pub fn named(host: *Host, v: *View, list: cef.cef_string_list_t) void {
    v.icon.deinit(host.gpa);
    var i: usize = 0;
    var first_len: usize = 0;
    while (i < @min(cef.cef_string_list_size(list), MAX_TRIES)) : (i += 1) {
        var raw = std.mem.zeroes(cef.cef_string_t);
        defer cef.cef_string_utf16_clear(&raw);
        if (cef.cef_string_list_value(list, i, &raw) != 1) continue;
        var url = host_mod.Utf8.init(&raw);
        defer url.free();
        const text = url.slice();
        if (text.len == 0 or v.icon.urls.items.len + text.len >= MAX_URLS) continue;
        v.icon.urls.ensureUnusedCapacity(host.gpa, text.len + 1) catch return;
        v.icon.urls.appendSliceAssumeCapacity(text);
        v.icon.urls.appendAssumeCapacity(0);
        if (first_len == 0) first_len = text.len;
    }
    if (first_len == 0) return;
    // Longer is a picture, not an address.
    const url = if (first_len <= 8192) v.icon.urls.items[0..first_len] else "data:";
    host.post(proto.EvFavicon{ .view = v.id, .url = url });
}

/// `site_icon_req`. Always answered, unless the page or a later request
/// makes the answer pointless.
pub fn request(self: *Host, req: proto.SiteIconReq) void {
    const v = self.find(req.view) orelse return;
    v.icon.serial +%= 1;
    v.icon.left = v.icon.urls.items.len;
    tryNext(self, v);
}

fn tryNext(host: *Host, v: *View) void {
    while (v.icon.next()) |url| if (Fetch.start(host.gpa, v, url)) return;
    host.post(proto.EvSiteIcon{ .view = v.id, .w = 0, .h = 0, .pixels = "" });
}

const Fetch = struct {
    callback: cef.cef_download_image_callback_t,
    refs: std.atomic.Value(u32) = .init(1),
    gpa: std.mem.Allocator,
    view: u32,
    serial: u32,

    pub fn destroyOwned(self: *Fetch) void {
        self.gpa.destroy(self);
    }

    /// Our reference goes to the engine.
    fn start(gpa: std.mem.Allocator, v: *View, url: []const u8) bool {
        const bh = host_mod.browserHost(v) orelse return false;
        defer host_mod.release(&bh.base);
        const download = bh.download_image orelse return false;
        const self = gpa.create(Fetch) catch return false;
        self.* = .{
            .callback = std.mem.zeroes(cef.cef_download_image_callback_t),
            .gpa = gpa,
            .view = v.id,
            .serial = v.icon.serial,
        };
        self.callback.base = Ref.base();
        self.callback.on_download_image_finished = onFinished;
        var text = std.mem.zeroes(cef.cef_string_t);
        host_mod.setStr(url, &text);
        defer cef.cef_string_utf16_clear(&text);
        download(bh, &text, 1, WANTED_PX, 0, &self.callback);
        return true;
    }
};
const Ref = host_mod.HeapRef(Fetch, "callback");

fn onFinished(
    cb: [*c]cef.cef_download_image_callback_t,
    _: [*c]const cef.cef_string_t,
    _: c_int,
    image: [*c]cef.cef_image_t,
) callconv(.c) void {
    defer host_mod.releaseArg(image);
    const fetch = Ref.owner(@ptrCast(cb));
    const host = host_mod.g_host orelse return;
    const v = host.find(fetch.view) orelse return;
    if (v.icon.serial != fetch.serial) return;
    var px: [proto.SITE_ICON_PX * proto.SITE_ICON_PX * 4]u8 = undefined;
    const icon = pixelsOf(image, &px) orelse return tryNext(host, v);
    host.post(proto.EvSiteIcon{ .view = v.id, .w = icon.w, .h = icon.h, .pixels = icon.bytes });
}

const Pixels = struct { w: u16, h: u16, bytes: []const u8 };

fn pixelsOf(image: [*c]cef.cef_image_t, buf: []u8) ?Pixels {
    const img: *cef.cef_image_t = image orelse return null;
    if ((img.is_empty orelse return null)(img) != 0) return null;
    var w: c_int = 0;
    var h: c_int = 0;
    const get = img.get_as_bitmap orelse return null;
    const value: *cef.cef_binary_value_t = get(img, 1, cef.CEF_COLOR_TYPE_BGRA_8888, cef.CEF_ALPHA_TYPE_PREMULTIPLIED, &w, &h) orelse return null;
    defer host_mod.release(&value.base);
    // The engine was asked for no more; it is not taken on trust.
    if (w <= 0 or h <= 0 or w > proto.SITE_ICON_PX or h > proto.SITE_ICON_PX) return null;
    const size: usize = @intCast(w * h * 4);
    if ((value.get_size orelse return null)(value) != size) return null;
    if ((value.get_data orelse return null)(value, buf.ptr, size, 0) != size) return null;
    return .{ .w = @intCast(w), .h = @intCast(h), .bytes = buf[0..size] };
}

test "the icons of a page are tried one after the other" {
    const t = std.testing;
    var state: State = .{};
    defer state.deinit(t.allocator);
    try t.expectEqual(@as(?[]const u8, null), state.next());
    try state.urls.appendSlice(t.allocator, "https://a/i.svg\x00https://a/i.png\x00");
    state.left = state.urls.items.len;
    try t.expectEqualStrings("https://a/i.svg", state.next().?);
    try t.expectEqualStrings("https://a/i.png", state.next().?);
    try t.expectEqual(@as(?[]const u8, null), state.next());
    // A new document: what is under way answers nobody.
    const before = state.serial;
    state.deinit(t.allocator);
    try t.expect(state.serial != before);
    try t.expectEqual(@as(?[]const u8, null), state.next());
}
