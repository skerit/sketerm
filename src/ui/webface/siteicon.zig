//! The icon of the site a page is at, in memory only: the helper hands it
//! over as pixels (`src/web/cefhost/siteicon.zig`), and it goes with the page.
//! A page has none until its own came, except that it keeps the one of the
//! page before it at the same site, or every click there would flicker.

const std = @import("std");
const c = @import("../../c.zig").c;
const cast = @import("../../util/cast.zig");
const proto = @import("../../web/protocol.zig");
const urlhost = @import("../../web/urlhost.zig");
const WebFace = @import("../webface.zig").WebFace;

/// A page that animates its icon gets one picture in this time.
const PAUSE_MS = 1000;

pub const State = struct {
    texture: ?*c.GdkTexture = null,
    /// The site `texture` is of, hashed.
    site: u64 = 0,
    /// Runs for `PAUSE_MS` after a request.
    pause: c.guint = 0,
    /// The page named another icon in the pause.
    again: bool = false,

    /// Stops the clock, which has the face for its data.
    pub fn sever(self: *State) void {
        if (self.pause != 0) _ = c.g_source_remove(self.pause);
        self.pause = 0;
        self.again = false;
    }

    pub fn deinit(self: *State) void {
        self.sever();
        if (self.texture) |t| c.g_object_unref(t);
        self.texture = null;
    }
};

/// A document started to load at `url`.
pub fn onDocument(self: *WebFace, url: []const u8) void {
    self.icon.sever();
    const site = std.hash.Wyhash.hash(0, urlhost.hostOf(url, urlhost.prose));
    if (self.icon.site == site) return;
    self.icon.site = site;
    show(self, null);
}

/// `ev_favicon`: the page has one, or another one.
pub fn onNamed(self: *WebFace) void {
    if (self.widgets_dead or !self.view_live or self.borrowed() or !self.cl.has(.site_icon)) return;
    if (self.icon.pause != 0) {
        self.icon.again = true;
        return;
    }
    self.cl.post(proto.SiteIconReq{ .view = self.view });
    self.icon.pause = c.g_timeout_add(PAUSE_MS, @ptrCast(&onPauseOver), self);
}

fn onPauseOver(user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(WebFace, user);
    self.icon.pause = 0;
    if (self.icon.again) {
        self.icon.again = false;
        onNamed(self);
    }
    return 0;
}

/// `ev_site_icon`
pub fn onPicture(self: *WebFace, ev: proto.EvSiteIcon) void {
    const texture = if (ev.valid()) textureOf(ev) else null;
    defer if (texture) |t| c.g_object_unref(t);
    show(self, texture);
}

fn textureOf(ev: proto.EvSiteIcon) ?*c.GdkTexture {
    const bytes = c.g_bytes_new(ev.pixels.ptr, ev.pixels.len);
    defer c.g_bytes_unref(bytes);
    return c.gdk_memory_texture_new(ev.w, ev.h, c.GDK_MEMORY_B8G8R8A8_PREMULTIPLIED, bytes, @as(usize, ev.w) * 4);
}

fn show(self: *WebFace, texture: ?*c.GdkTexture) void {
    if (self.icon.texture == null and texture == null) return;
    if (texture) |t| _ = c.g_object_ref(t);
    if (self.icon.texture) |old| c.g_object_unref(old);
    self.icon.texture = texture;
    if (self.widgets_dead) return;
    self.applyPaneFaceTitle();
    if (self.group()) |g| g.noteIcon(self);
}
