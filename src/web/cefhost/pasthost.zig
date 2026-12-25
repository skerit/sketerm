//! A view's back and forward history beyond what its engine browser has
//! (capability "nav-history"): of a reopened tab, a page that was discarded,
//! or a page whose helper is another one now. See `../navhistory.zig`.
//!
//! The engine's own history comes first. Only where that ends is a kept page
//! loaded, as a new document at its address, and the engine's list is emptied
//! then (`Page.resetNavigationHistory`), so that the page left behind is not
//! in it a second time.

const std = @import("std");
const cef = @import("cef");
const navhistory = @import("../navhistory.zig");
const proto = @import("../protocol.zig");
const host_mod = @import("../cefhost.zig");
const Host = host_mod.Host;
const View = host_mod.View;
const List = navhistory.List;

const METHOD_MS: i64 = 10_000;

pub const State = struct {
    /// The client keeps the list, and hears when it changes.
    told: bool = false,
    book: navhistory.Book = .{},
    /// What the list will be once the kept page that is loading is there.
    plan: navhistory.Owned = .{},
    /// What the client heard last.
    last: navhistory.Owned = .{},
    /// The engine's own entries when we last looked.
    n: usize = 0,
    at: usize = 0,

    pub fn deinit(self: *State) void {
        self.book.deinit();
        self.plan.deinit();
        self.last.deinit();
    }
};

/// Whether a kept page is on its way: the engine's own list means nothing then.
pub fn going(v: *const View) bool {
    return v.past.plan.list.visits.len != 0;
}

/// @param engine  whether the engine can.
pub fn canBack(v: *const View, engine: bool) bool {
    return if (going(v)) v.past.plan.list.at > 0 else engine or v.past.book.older().len != 0;
}

pub fn canForward(v: *const View, engine: bool) bool {
    const plan = v.past.plan.list;
    return if (going(v)) plan.at + 1 < plan.visits.len else engine or v.past.book.newer().len != 0;
}

pub fn navHistorySet(self: *Host, req: proto.NavHistorySet) void {
    const v = self.find(req.view) orelse return;
    v.past.told = true;
    v.past.book.take(self.gpa, .{ .visits = req.visits, .at = req.at }) catch return;
    self.postNavState(v);
    look(self, v, .other);
}

/// Go one step beyond the engine's own list.
/// @return the address to load, null when there is none.
pub fn step(self: *Host, v: *View, back: bool) ?[]const u8 {
    if (if (back) !canBack(v, false) else !canForward(v, false)) return null;
    if (!going(v)) {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const all = whole(v, arena.allocator()) catch return null;
        v.past.plan.set(self.gpa, all) catch return null;
    }
    const plan = &v.past.plan.list;
    if (back) plan.at -= 1 else plan.at += 1;
    return plan.visits[plan.at].url;
}

/// The view is sent somewhere else than where `step` said.
pub fn elsewhere(v: *View) void {
    v.past.plan.deinit();
}

/// The view's browser goes away and the view stays: what the engine had is
/// kept in its place.
pub fn keep(self: *Host, v: *View) void {
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    if (going(v)) {
        v.past.book.take(self.gpa, v.past.plan.list) catch {};
    } else if (whole(v, arena.allocator())) |all| {
        v.past.book.take(self.gpa, all) catch {};
    } else |_| {}
    v.past.plan.deinit();
    v.past.n = 0;
    v.past.at = 0;
}

/// A view without a browser goes to a new address: the page it held is behind
/// it, without ever being loaded again.
pub fn leaveAsleep(self: *Host, v: *View) void {
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const all = whole(v, a) catch return;
    if (all.visits.len == 0) return;
    const on = std.mem.concat(a, navhistory.Visit, &.{ all.visits[0 .. all.at + 1], &.{.{}} }) catch return;
    v.past.book.take(self.gpa, .{ .visits = on, .at = all.at + 1 }) catch {};
}

fn whole(v: *View, arena: std.mem.Allocator) !List {
    return v.past.book.whole(arena, try entries(v, arena));
}

/// How the view came where it is.
pub const Came = enum { new_document, history, other };

/// Something about the page's place changed: follow it, and tell the client.
pub fn look(self: *Host, v: *View, came: Came) void {
    // Nobody keeps this view's list, and it has none beside the engine's.
    if (!v.past.told and v.past.book.kept.list.visits.len == 0) return;
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const engine = entries(v, a) catch return;
    const st = &v.past;
    if (going(v)) {
        if (came == .other) return report(self, v, a, st.plan.list);
        // The kept page is here.
        st.book.take(self.gpa, st.plan.list) catch {};
        st.plan.deinit();
        reset(self, v);
        // What is there now is no new page.
        st.n = 0;
        self.postNavState(v);
        return look(self, v, .other);
    }
    // The blank page a view starts with is no place to go back to. The engine
    // forgets it by itself only when the first address came soon enough.
    if (st.told and came == .new_document and engine.visits.len == 2 and engine.at == 1 and blank(engine.visits[0].url)) {
        reset(self, v);
        st.n = 0;
        self.postNavState(v);
        return look(self, v, .other);
    }
    const moved = engine.visits.len != st.n or (came == .new_document and engine.at != st.at);
    if (st.n != 0 and moved) st.book.dropNewer();
    st.n = engine.visits.len;
    st.at = engine.at;
    report(self, v, a, st.book.whole(a, engine) catch return);
}

fn report(self: *Host, v: *View, arena: std.mem.Allocator, list: List) void {
    if (!v.past.told) return;
    const kept = navhistory.cut(arena, list) catch return;
    if (v.past.last.same(kept)) return;
    v.past.last.set(self.gpa, kept) catch return;
    self.post(proto.EvNavHistory{ .view = v.id, .at = @intCast(kept.at), .visits = kept.visits });
}

/// Leave the page on show alone in the engine's list. It is before this
/// returns; the method's answer never comes (measured on CEF 158).
fn reset(self: *Host, v: *View) void {
    const browser = v.browser orelse return;
    const session = self.devtoolsFor(v) catch return;
    session.forget(session.send(browser, "Page.resetNavigationHistory", null, METHOD_MS, .memory, "") catch return);
}

// ── the engine's list ────────────────────────────────────────────

const Reader = struct {
    var arena: std.mem.Allocator = undefined;
    var visits: std.ArrayList(navhistory.Visit) = .empty;
    var at: usize = 0;
    var failed = false;
    var visitor: cef.cef_navigation_entry_visitor_t = undefined;

    fn visit(_: [*c]cef.cef_navigation_entry_visitor_t, entry: [*c]cef.cef_navigation_entry_t, current: c_int, _: c_int, _: c_int) callconv(.c) c_int {
        defer host_mod.releaseArg(entry);
        if (entry == null) return 1;
        if (current != 0) at = visits.items.len;
        visits.append(arena, .{
            .url = text(entry, entry.*.get_url),
            .title = text(entry, entry.*.get_title),
        }) catch {
            failed = true;
            return 0;
        };
        return 1;
    }

    fn text(entry: [*c]cef.cef_navigation_entry_t, get: anytype) []const u8 {
        const raw = (get orelse return "")(entry);
        if (raw == null) return "";
        defer cef.cef_string_userfree_utf16_free(raw);
        var s = host_mod.Utf8.init(raw);
        defer s.free();
        return arena.dupe(u8, s.slice()) catch {
            failed = true;
            return "";
        };
    }
};

fn blank(url: []const u8) bool {
    return url.len == 0 or std.mem.eql(u8, url, "about:blank");
}

/// What the engine has; nothing while it has only the blank page every browser
/// starts with, which is no place the user was at. It calls back for each
/// entry before it returns, on this thread.
fn entries(v: *View, arena: std.mem.Allocator) !List {
    const browser = v.browser orelse return .{};
    const get_host = browser.get_host orelse return .{};
    const bh: *cef.cef_browser_host_t = get_host(browser) orelse return .{};
    defer host_mod.release(&bh.base);
    const get = bh.get_navigation_entries orelse return .{};
    Reader.arena = arena;
    Reader.visits = .empty;
    Reader.at = 0;
    Reader.failed = false;
    Reader.visitor = std.mem.zeroes(cef.cef_navigation_entry_visitor_t);
    Reader.visitor.base = host_mod.staticBase(cef.cef_navigation_entry_visitor_t);
    Reader.visitor.visit = Reader.visit;
    get(bh, &Reader.visitor, 0);
    if (Reader.failed) return error.OutOfMemory;
    if (Reader.visits.items.len == 1 and blank(Reader.visits.items[0].url)) return .{};
    return .{ .visits = Reader.visits.items, .at = Reader.at };
}
