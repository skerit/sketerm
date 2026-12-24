//! Find in page (capability "find"). The engine marks the matches and counts
//! them; that the page scrolls to the one it is at is ours (`find.js`).
//!
//! MEASURED on CEF 158 with a windowless page: on a busy machine the page
//! stays where it is, on a calm one the engine scrolls it, a moment AFTER it
//! has told the match's rectangle. So the rectangle may be old, and `find.js`
//! goes by the number of the match first.

const std = @import("std");
const cef = @import("cef");
const proto = @import("../protocol.zig");
const host_mod = @import("../cefhost.zig");

const Host = host_mod.Host;
const View = host_mod.View;

/// The search of a view.
pub const State = struct {
    text: []u8 = &.{},
    /// A client searched this document. The one that loads next is searched
    /// again by the engine on its own, which must not scroll it. It stays
    /// set: quick steps are answered late, one after the other.
    asked: bool = false,

    pub fn deinit(self: *State, gpa: std.mem.Allocator) void {
        if (self.text.len != 0) gpa.free(self.text);
        self.* = .{};
    }
};

pub fn findInPage(self: *Host, req: proto.Find) void {
    const v = self.find(req.view) orelse return;
    // No page, no matches — and a silent no-op would leave a client
    // waiting for a result frame that can never come.
    if (v.discarded) {
        self.post(proto.EvFindResult{ .view = v.id, .count = 0, .active = 0, .final = 1 });
        return;
    }
    if (!std.mem.eql(u8, v.finding.text, req.text)) {
        v.finding.deinit(self.gpa);
        v.finding.text = self.gpa.dupe(u8, req.text) catch &.{};
    }
    v.finding.asked = true;
    var text = std.mem.zeroes(cef.cef_string_t);
    host_mod.setStr(req.text, &text);
    defer cef.cef_string_utf16_clear(&text);
    host_mod.withHostArgs(v, struct {
        fn f(host: *cef.cef_browser_host_t, t: *const cef.cef_string_t, fw: c_int, mc: c_int, next: c_int) void {
            if (host.find) |ff| ff(host, t, fw, mc, next);
        }
    }.f, .{
        &text,
        @as(c_int, if (req.forward != 0) 1 else 0),
        @as(c_int, if (req.match_case != 0) 1 else 0),
        @as(c_int, if (req.find_next != 0) 1 else 0),
    });
}

pub fn findStop(self: *Host, req: proto.FindStop) void {
    const v = self.find(req.view) orelse return;
    v.finding.deinit(self.gpa);
    host_mod.withHostArgs(v, struct {
        fn f(host: *cef.cef_browser_host_t, clear: c_int) void {
            if (host.stop_finding) |sf| sf(host, clear);
        }
    }.f, .{@as(c_int, if (req.clear_selection != 0) 1 else 0)});
}

pub fn onResult(self: *Host, v: *View, count: c_int, active: c_int, rect: cef.cef_rect_t, final: bool) void {
    self.post(proto.EvFindResult{ .view = v.id, .count = count, .active = active, .final = @intFromBool(final) });
    if (final and v.finding.asked and active > 0 and rect.height > 0) scrollTo(self, v, rect, active, count) catch {};
}

/// `rect` is in the view's coordinates. The page can see the text it is given,
/// which is its own: there is a match.
fn scrollTo(self: *Host, v: *View, rect: cef.cef_rect_t, active: c_int, count: c_int) !void {
    const size = host_mod.viewPoint(v, v.w, v.h);
    if (size.x <= 0 or size.y <= 0) return;
    const code = try std.fmt.allocPrint(self.gpa, "{s}({d},{d},{f},{d},{d})", .{
        @embedFile("../find.js"),
        (@as(f64, @floatFromInt(rect.x)) + @as(f64, @floatFromInt(rect.width)) / 2) / @as(f64, @floatFromInt(size.x)),
        (@as(f64, @floatFromInt(rect.y)) + @as(f64, @floatFromInt(rect.height)) / 2) / @as(f64, @floatFromInt(size.y)),
        std.json.fmt(v.finding.text, .{}),
        active,
        count,
    });
    defer self.gpa.free(code);
    const browser = v.browser orelse return;
    const frame: *cef.cef_frame_t = (browser.get_main_frame orelse return)(browser) orelse return;
    defer host_mod.release(&frame.base);
    host_mod.runJs(frame, code);
}
