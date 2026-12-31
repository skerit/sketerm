//! What the ENGINE says about a view (capability "engine-facts"): the frames
//! of its page with the place they stand at, and the cookies its profile holds
//! for an address. `cefhost/enginefacts.zig` asks over the view's DevTools
//! session; this reads the answers and chooses. The rows below are what crosses
//! the wire, so helper and client share one shape.

const std = @import("std");
const urlhost = @import("urlhost.zig");

/// Frames one answer describes; a page with more is not one a client points at.
pub const MAX_FRAMES = 64;

/// A frame of the page. `src`, `name` and `title` are what the page wrote.
pub const FrameBox = struct {
    src: []const u8,
    name: []const u8 = "",
    title: []const u8 = "",
    /// Where the frame's own content begins in the viewport, and its size, in
    /// logical px; null when it is not drawn. It may lie outside the viewport.
    x: ?i32 = null,
    y: ?i32 = null,
    width: ?i32 = null,
    height: ?i32 = null,
};

/// The frames `DOM.getFlattenedDocument` names, and the node to ask the box of.
pub const Found = struct { boxes: []FrameBox, nodes: []i64 };

/// Read the frames out of a flattened document. The nested form
/// (`DOM.getDocument`) is no use: a page some 150 elements deep makes the
/// engine refuse to write it.
pub fn framesOf(arena: std.mem.Allocator, flat: []const u8) !Found {
    const Node = struct {
        nodeName: []const u8 = "",
        backendNodeId: i64 = 0,
        frameId: ?[]const u8 = null,
        attributes: []const []const u8 = &.{},
    };
    const doc = try std.json.parseFromSliceLeaky(struct { nodes: []const Node }, arena, flat, .{ .ignore_unknown_fields = true });
    var boxes: std.ArrayList(FrameBox) = .empty;
    var nodes: std.ArrayList(i64) = .empty;
    for (doc.nodes) |n| {
        // An <object> may hold a picture, and a document's own root element has a frame id too.
        if (n.frameId == null or !holdsFrames(n.nodeName)) continue;
        if (boxes.items.len == MAX_FRAMES) break;
        try boxes.append(arena, .{
            .src = attribute(n.attributes, "src"),
            .name = attribute(n.attributes, "name"),
            .title = attribute(n.attributes, "title"),
        });
        try nodes.append(arena, n.backendNodeId);
    }
    return .{ .boxes = boxes.items, .nodes = nodes.items };
}

fn holdsFrames(element: []const u8) bool {
    for ([_][]const u8{ "iframe", "frame", "object", "embed", "fencedframe" }) |name|
        if (std.ascii.eqlIgnoreCase(element, name)) return true;
    return false;
}

/// DevTools lists attributes as name, value, name, value.
fn attribute(list: []const []const u8, name: []const u8) []const u8 {
    var i: usize = 0;
    while (i + 1 < list.len) : (i += 2) if (std.mem.eql(u8, list[i], name)) return list[i + 1];
    return "";
}

/// Set the place of `frame` from a `DOM.getBoxModel` answer: the content quad,
/// or the rectangle around it when the page turned or skewed the frame.
pub fn place(arena: std.mem.Allocator, frame: *FrameBox, model: []const u8) void {
    const Model = struct { model: struct { content: []const f64 } };
    const m = std.json.parseFromSliceLeaky(Model, arena, model, .{ .ignore_unknown_fields = true }) catch return;
    const q = m.model.content;
    if (q.len != 8) return;
    var low = [2]f64{ q[0], q[1] };
    var high = low;
    for (q, 0..) |v, i| {
        // A page can name any number; one that fits no viewport is no place.
        if (!(@abs(v) < 1e6)) return;
        low[i % 2] = @min(low[i % 2], v);
        high[i % 2] = @max(high[i % 2], v);
    }
    frame.x = @intFromFloat(@round(low[0]));
    frame.y = @intFromFloat(@round(low[1]));
    frame.width = @intFromFloat(@round(high[0] - low[0]));
    frame.height = @intFromFloat(@round(high[1] - low[1]));
}

/// One cookie, whole. `value` is a secret.
pub const Cookie = struct {
    name: []const u8,
    value: []const u8,
    /// With a leading dot it is also the subdomains'; without, this host's alone.
    domain: []const u8,
    path: []const u8,
    /// Seconds since 1970; null for a cookie that ends with the browser.
    expires: ?i64,
    http_only: bool,
    secure: bool,
    /// Strict, Lax or None; null when the site named none.
    same_site: ?[]const u8,
    priority: ?[]const u8,
    /// A partitioned cookie: the site in the address bar it belongs to.
    partition_site: ?[]const u8,
    /// Partitioned for a frame below a frame of another site.
    partition_cross_site: bool,
};

/// Whether `address` is one cookies are kept for.
pub fn cookieAddress(address: []const u8) bool {
    const http = std.ascii.startsWithIgnoreCase(address, "https://") or std.ascii.startsWithIgnoreCase(address, "http://");
    return http and urlhost.hostOf(address, urlhost.filtering).len > 0;
}

/// The rows of a `Network.getCookies` answer, in the engine's order.
pub fn cookiesOf(arena: std.mem.Allocator, answer: []const u8) ![]Cookie {
    const Raw = struct {
        name: []const u8,
        value: []const u8,
        domain: []const u8,
        path: []const u8 = "/",
        expires: f64 = -1,
        session: bool = false,
        httpOnly: bool = false,
        secure: bool = false,
        sameSite: ?[]const u8 = null,
        priority: ?[]const u8 = null,
        partitionKey: ?struct { topLevelSite: []const u8 = "", hasCrossSiteAncestor: bool = false } = null,
    };
    const all = try std.json.parseFromSliceLeaky(struct { cookies: []const Raw }, arena, answer, .{ .ignore_unknown_fields = true });
    const rows = try arena.alloc(Cookie, all.cookies.len);
    for (rows, all.cookies) |*row, r| row.* = .{
        .name = r.name,
        .value = r.value,
        .domain = r.domain,
        .path = r.path,
        .expires = if (r.session or !(r.expires >= 0 and r.expires < 1e15)) null else @intFromFloat(r.expires),
        .http_only = r.httpOnly,
        .secure = r.secure,
        .same_site = r.sameSite,
        .priority = r.priority,
        .partition_site = if (r.partitionKey) |k| k.topLevelSite else null,
        .partition_cross_site = if (r.partitionKey) |k| k.hasCrossSiteAncestor else false,
    };
    return rows;
}

const t = std.testing;

test "frames come out of a flattened document, and only elements that hold one" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const found = try framesOf(arena,
        \\{"nodes":[{"nodeId":1,"backendNodeId":2,"nodeType":9,"nodeName":"#document","frameId":"R"},
        \\{"nodeId":7,"backendNodeId":4,"nodeType":1,"nodeName":"HTML","frameId":"R"},
        \\{"nodeId":2,"backendNodeId":3,"nodeType":1,"nodeName":"DIV","attributes":["id","h"],"shadowRoots":[{"nodeId":9}]},
        \\{"nodeId":3,"backendNodeId":18,"nodeType":1,"nodeName":"IFRAME","frameId":"A","attributes":["width","300","src","https://box.example/a","title","Check"]},
        \\{"nodeId":4,"backendNodeId":19,"nodeType":1,"nodeName":"iframe","frameId":"B"}]}
    );
    try t.expectEqualSlices(i64, &.{ 18, 19 }, found.nodes);
    try t.expectEqualStrings("https://box.example/a", found.boxes[0].src);
    try t.expectEqualStrings("Check", found.boxes[0].title);
    try t.expectEqualStrings("", found.boxes[1].src);
    place(arena, &found.boxes[0], "{\"model\":{\"content\":[192,304.4,492,304.4,492,369.4,192,369.4],\"width\":300}}");
    try t.expectEqual(@as(?i32, 192), found.boxes[0].x);
    try t.expectEqual(@as(?i32, 304), found.boxes[0].y);
    try t.expectEqual(@as(?i32, 300), found.boxes[0].width);
    try t.expectEqual(@as(?i32, 65), found.boxes[0].height);
    // A quarter turn leaves a corner that is not the first point.
    place(arena, &found.boxes[1], "{\"model\":{\"content\":[100,10,100,60,80,60,80,10]}}");
    try t.expectEqual(@as(?i32, 80), found.boxes[1].x);
    try t.expectEqual(@as(?i32, 20), found.boxes[1].width);
    // No box, or one no viewport has: the frame has no place.
    var lost = FrameBox{ .src = "" };
    for ([_][]const u8{ "", "{\"model\":{\"content\":[1,2]}}", "{\"model\":{\"content\":[1e300,0,0,0,0,0,0,0]}}" }) |bad| {
        place(arena, &lost, bad);
        try t.expectEqual(@as(?i32, null), lost.x);
    }
}

test "cookies: a partitioned and an HttpOnly one are there whole, and one without an end has none" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const rows = try cookiesOf(arena_state.allocator(),
        \\{"cookies":[{"name":"clear","value":"s3","domain":".shop.example","path":"/","expires":1830211200.5,"size":7,"session":false,"httpOnly":true,"secure":true,"sameSite":"None","priority":"Medium","sourceScheme":"Secure","partitionKey":{"topLevelSite":"https://shop.example","hasCrossSiteAncestor":true}},
        \\{"name":"host","value":"","domain":"www.shop.example","path":"/cart","expires":-1,"session":true,"httpOnly":false,"secure":false}]}
    );
    try t.expectEqualDeep(Cookie{ .name = "clear", .value = "s3", .domain = ".shop.example", .path = "/", .expires = 1830211200, .http_only = true, .secure = true, .same_site = "None", .priority = "Medium", .partition_site = "https://shop.example", .partition_cross_site = true }, rows[0]);
    try t.expectEqualDeep(Cookie{ .name = "host", .value = "", .domain = "www.shop.example", .path = "/cart", .expires = null, .http_only = false, .secure = false, .same_site = null, .priority = null, .partition_site = null, .partition_cross_site = false }, rows[1]);
    for ([_][]const u8{ "", "shop.example", "about:blank", "https://", "file:///etc" }) |bad| try t.expect(!cookieAddress(bad));
    try t.expect(cookieAddress("http://localhost:8080"));
}
