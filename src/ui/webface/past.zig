//! Back and Forward of a tab beyond this page's own loading (capability
//! "nav-history"): the helper tells where the tab has been, the session file
//! keeps it (`pageState`), and a view that is made again gets it back. Split
//! out of `webface.zig`; the helper side is `src/web/cefhost/pasthost.zig`.

const navhistory = @import("../../web/navhistory.zig");
const proto = @import("../../web/protocol.zig");
const websession = @import("../websession.zig");
const WebFace = @import("../webface.zig").WebFace;

/// Give the view what the tab has been to, which also asks to hear of it.
pub fn pushHistory(self: *WebFace) void {
    if (!self.view_live or self.borrowed() or !self.cl.has(.nav_history)) return;
    const list = self.past.list;
    self.cl.post(proto.NavHistorySet{ .view = self.view, .at = @intCast(list.at), .visits = list.visits });
}

pub fn onNavHistory(self: *WebFace, ev: proto.EvNavHistory) void {
    self.past.set(self.allocator, .{ .visits = ev.visits, .at = ev.at }) catch return;
    websession.touch();
}

/// Where a saved tab has been; before its view is made.
pub fn restoreHistory(self: *WebFace, list: navhistory.List) void {
    if (list.visits.len < 2 or list.at >= list.visits.len) return;
    self.past.set(self.allocator, list) catch return;
    pushHistory(self);
}
