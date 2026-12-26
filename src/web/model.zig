//! GTK-free persisted state of a web pane face (layout.zig's
//! `PaneSpec.web`).
//!
//! Scroll used to be absent here because the helper protocol reported no
//! offset. It does now (`ev_scroll` / `scroll_to`, capability `scroll`),
//! straight from Chromium's own `OnScrollOffsetChanged`, and the numbers
//! are carried through UNINTERPRETED: whatever the engine reported is
//! what goes back, so a restore lands where the save happened without
//! our arithmetic having to agree with the engine's units.

const std = @import("std");
const navhistory = @import("navhistory.zig");

/// One page of a browser pane. A pane holds several (src/ui/webgroup.zig).
pub const PageState = struct {
    /// Address shown at save time, "" for a blank tab (the page then
    /// restores with an empty, focused address bar).
    url: []const u8 = "",
    /// What the tab is called until the page loads again.
    title: []const u8 = "",
    /// Page zoom as a CEF zoom LEVEL x100 (log scale, 0 = unzoomed,
    /// one Ctrl+= step = 100), matching WebFace.zoom_x100 — NOT a
    /// percentage. Range the face enforces is -700..800.
    zoom_level_x100: i16 = 0,
    /// Index of this page's parent in the same array (tree-style
    /// nesting), or -1 for a root page.
    parent: i32 = -1,
    /// Where the page was scrolled, in the engine's own units. Absent
    /// (0,0) in a layout written before scroll was on the wire, which
    /// restores at the top exactly as it used to.
    scroll_x: i32 = 0,
    scroll_y: i32 = 0,
    /// Identity container this page lives in, 0 = the shared default.
    ///
    /// The id is meaningful ACROSS runs only because the daemon store
    /// persists it (`mux/webstore.zig`); the engine derives the jar
    /// path from it, so a layout naming container 7 lands back in the
    /// same cookie jar. A container the store no longer has resolves to
    /// nothing and the page restores in the default jar — the safe
    /// direction, since the alternative is a stranger's identity.
    container: u32 = 0,
    /// The route the user gave this tab (web/route.zig text), "" for none
    /// of its own. A tab on Tor must not come back outside it.
    route: []const u8 = "",
    /// Where the tab has been and could go forward to, `history[history_at]`
    /// being `url`. Empty when that is all there is.
    history: []const navhistory.Visit = &.{},
    history_at: u32 = 0,
};

pub const PaneState = struct {
    /// The ACTIVE page's address, duplicated out of `pages`. Kept as a
    /// top-level field so a layout written by this version still opens
    /// on the right page in a build that only knows about one.
    url: []const u8 = "",
    zoom_level_x100: i16 = 0,
    /// Every page, in strip order. Empty in a layout written before a
    /// browser pane could hold more than one — the `url` above is then
    /// the whole story, which is why the restore path falls back to it.
    pages: []const PageState = &.{},
    /// Index into `pages` of the page that was showing.
    active_page: u32 = 0,
    /// The ACTIVE page's container, duplicated out of `pages` for the
    /// same reason `url` is: a build that only knows about one page
    /// still restores that page into the right identity.
    container: u32 = 0,
};

test "web PaneState keeps every field through JSON" {
    try @import("../util/testjson.zig").expectKeepsAll(PaneState);
}

test "an older layout restores its page: one url before there was a list, no scroll or container yet" {
    const testjson = @import("../util/testjson.zig");
    try testjson.expectReads(PaneState, "{\"url\":\"https://old.example/\",\"zoom_level_x100\":200}", .{
        .url = "https://old.example/",
        .zoom_level_x100 = 200,
        .pages = &.{},
        .active_page = 0,
        .container = 0,
    });
    // Container 0 is the shared default jar: never a stale id that might
    // now name somebody else's identity.
    try testjson.expectReads(PaneState, "{\"pages\":[{\"url\":\"https://a.example/\"}]}", .{
        .pages = &.{.{ .url = "https://a.example/", .zoom_level_x100 = 0, .parent = -1, .scroll_x = 0, .scroll_y = 0, .container = 0 }},
    });
}
