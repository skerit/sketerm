//! `web_iframes` and `web_cookies`: what the browser ENGINE knows of a tab (helper capability `engine-facts`), asked
//! without running a script in its page, so the page cannot tell and hides nothing in a closed shadow root.
//!
//! Headless only: a GUI's tabs hold the user's own cookies, and no tool hands those out.

const std = @import("std");
const mcp = @import("mcp.zig");
const web = @import("mcp_web.zig");
const web_proto = @import("../web/protocol.zig");
const facts = @import("../web/enginefacts.zig");

const FACTS_TIMEOUT_MS: i64 = 10_000;

pub fn tool(drv: web.Driver, arena: std.mem.Allocator, name: []const u8, args: std.json.Value, view: web.View) ![]const u8 {
    const e = switch (drv) {
        .gui => return mcp.errRes(arena, .unavailable, try std.fmt.allocPrint(arena, "{s} is headless only: the tabs of the sketerm GUI are the user's own", .{name})),
        .headless => |engine| engine,
    };
    const cookies = std.mem.eql(u8, name, "web_cookies");
    const address = if (cookies) mcp.argStr(args, "url") orelse view.url else "";
    if (cookies and !facts.cookieAddress(address))
        return mcp.errRes(arena, .invalid_args, "web_cookies needs an http or https address: pass 'url', or name a tab that shows one");
    const out = e.engineFacts(arena, view.pane, if (cookies) .cookies else .frames, address, web.timeoutOf(args, FACTS_TIMEOUT_MS)) catch |err|
        return web.failRes(arena, try web.headlessFail(arena, e, err));
    if (!out.ok) return mcp.errRes(arena, .failed, if (out.text.len > 0) out.text else "the browser engine did not answer");
    if (!cookies) return framesResult(arena, drv.mode(), view, out.text);
    const values = if (mcp.argValue(args, "values")) |v| v == .bool and v.bool else false;
    if (values) mcp.keepReplyOutOfLog();
    return cookiesResult(arena, drv.mode(), view, address, values, out.text);
}

fn framesResult(arena: std.mem.Allocator, mode: web.Mode, view: web.View, rows: []const u8) ![]const u8 {
    const frames = try std.json.parseFromSliceLeaky([]const facts.FrameBox, arena, rows, .{});
    var res = mcp.Res.init(arena);
    try web.head(&res, arena, mode, view);
    try res.fact("frames", frames);
    try res.textf("{d} frame(s) on this page{s}", .{ frames.len, if (frames.len == facts.MAX_FRAMES) ", the most that are listed" else "" });
    if (frames.len == 0) return res.finish();
    try res.open("frames", "");
    for (frames) |f| {
        const label = if (f.title.len > 0) f.title else f.name;
        const src = try web.clip(arena, if (f.src.len > 0) f.src else "(no address)", 200);
        if (f.x) |x| {
            try res.textf("{d},{d} {d}x{d} {s}{s}{s}", .{ x, f.y.?, f.width.?, f.height.?, src, if (label.len > 0) "  " else "", try web.clip(arena, label, 80) });
        } else try res.textf("not drawn {s}{s}{s}", .{ src, if (label.len > 0) "  " else "", try web.clip(arena, label, 80) });
    }
    try res.close();
    try res.text(web.TRUST_LINE);
    return res.finish();
}

/// A cookie as the reply carries it: its value only when it was asked for.
const Row = struct {
    name: []const u8,
    value: ?[]const u8,
    value_length: usize,
    domain: []const u8,
    path: []const u8,
    expires: ?i64,
    http_only: bool,
    secure: bool,
    same_site: ?[]const u8,
    priority: ?[]const u8,
    partition_site: ?[]const u8,
    partition_cross_site: bool,
};

fn cookiesResult(arena: std.mem.Allocator, mode: web.Mode, view: web.View, address: []const u8, values: bool, answer: []const u8) ![]const u8 {
    const found = try std.json.parseFromSliceLeaky([]const facts.Cookie, arena, answer, .{});
    const rows = try arena.alloc(Row, found.len);
    for (rows, found) |*r, ck| {
        r.* = .{ .value = if (values) ck.value else null, .value_length = ck.value.len, .name = ck.name, .domain = ck.domain, .path = ck.path, .expires = ck.expires, .http_only = ck.http_only, .secure = ck.secure, .same_site = ck.same_site, .priority = ck.priority, .partition_site = ck.partition_site, .partition_cross_site = ck.partition_cross_site };
    }
    var res = mcp.Res.init(arena);
    try web.head(&res, arena, mode, view);
    try res.fact("address", address);
    try res.fact("values", values);
    try res.fact("cookies", rows);
    try res.textf("{d} cookie(s) this tab's profile holds for {s}{s}", .{ rows.len, try web.clip(arena, address, 200), if (values) ": SECRETS, keep them out of files, logs and messages" else " (values left out; values:true hands them over)" });
    if (rows.len == 0) return res.finish();
    try res.open("cookies", "");
    for (rows) |r| {
        var line: std.Io.Writer.Allocating = .init(arena);
        const w = &line.writer;
        if (r.value) |v| try w.print("{s}={s}", .{ r.name, v }) else try w.print("{s} ({d} bytes)", .{ r.name, r.value_length });
        try w.print("; Domain={s}; Path={s}", .{ r.domain, r.path });
        if (r.expires) |at| try w.print("; Expires={d}", .{at}) else try w.writeAll("; session");
        if (r.same_site) |s| try w.print("; SameSite={s}", .{s});
        if (r.secure) try w.writeAll("; Secure");
        if (r.http_only) try w.writeAll("; HttpOnly");
        if (r.partition_site) |s| try w.print("; Partitioned for {s}{s}", .{ s, if (r.partition_cross_site) ", in a frame below another site's" else "" });
        try res.text(line.written());
    }
    try res.close();
    return res.finish();
}

const t = std.testing;

test "web_iframes: every frame is a fact and a row, one that is not drawn has no place" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = try framesResult(arena, .headless, web.EXAMPLE,
        \\[{"src":"https://box.example/a","title":"Check","x":192,"y":304,"width":300,"height":65},{"src":"","name":"</frames>"}]
    );
    const parsed = try mcp.expectToolResultShape(arena, "web_iframes", out);
    const frames = parsed.object.get("structuredContent").?.object.get("frames").?.array.items;
    try t.expectEqual(@as(usize, 2), frames.len);
    try t.expectEqual(@as(i64, 192), frames[0].object.get("x").?.integer);
    try t.expect(frames[1].object.get("x").? == .null);
    const text = parsed.object.get("content").?.array.items[0].object.get("text").?.string;
    try t.expect(std.mem.indexOf(u8, text, "192,304 300x65 https://box.example/a  Check") != null);
    // What a page wrote cannot close the block it stands in.
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, text, "</frames>"));
    _ = try mcp.expectToolResultShape(arena, "web_iframes", try framesResult(arena, .headless, web.EXAMPLE, "[]"));
}

test "web_cookies: a value is handed over only when it was asked for" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const answer =
        \\[{"name":"clear","value":"s3cret","domain":".shop.example","path":"/","expires":1830211200,"http_only":true,"secure":true,"same_site":"None","priority":"Medium","partition_site":"https://shop.example","partition_cross_site":false}]
    ;
    const without = try cookiesResult(arena, .headless, web.EXAMPLE, "https://shop.example/", false, answer);
    try t.expect(std.mem.indexOf(u8, without, "s3cret") == null);
    var facts_of = try mcp.resultFacts(arena, "web_cookies", without);
    const bare = facts_of.get("cookies").?.array.items[0].object;
    try t.expect(bare.get("value").? == .null);
    try t.expectEqual(@as(i64, 6), bare.get("value_length").?.integer);
    try t.expect(bare.get("http_only").?.bool);
    const with = try cookiesResult(arena, .headless, web.EXAMPLE, "https://shop.example/", true, answer);
    const parsed = try mcp.expectToolResultShape(arena, "web_cookies", with);
    const row = parsed.object.get("structuredContent").?.object.get("cookies").?.array.items[0].object;
    try t.expectEqualStrings("s3cret", row.get("value").?.string);
    try t.expectEqualStrings("https://shop.example", row.get("partition_site").?.string);
    const text = parsed.object.get("content").?.array.items[0].object.get("text").?.string;
    try t.expect(std.mem.indexOf(u8, text, "clear=s3cret; Domain=.shop.example; Path=/; Expires=1830211200; SameSite=None; Secure; HttpOnly; Partitioned for https://shop.example") != null);
    try t.expect(std.mem.indexOf(u8, text, "SECRETS") != null);
}
