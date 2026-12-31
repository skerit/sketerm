//! `engine_facts_req` (capability "engine-facts"): ask the engine about a view over its DevTools session.
//!
//! No script runs in the page and no domain that a page can notice is enabled: `Runtime.enable` and
//! `Debugger.enable` stay out here as everywhere (docs/internals/web.md, "The DevTools session"). One question a view
//! at a time; every one is answered, also when its browser goes away.

const std = @import("std");
const cef = @import("cef");
const proto = @import("../protocol.zig");
const facts = @import("../enginefacts.zig");
const host_mod = @import("../cefhost.zig");
const devtools = @import("devtools_session.zig");

const Host = host_mod.Host;
const View = host_mod.View;

const method_timeout_ms: i64 = 10_000;
/// Box requests in flight at once: a session tracks `devtools.MAX_REQUESTS` for everybody.
const BATCH = 8;

const Job = struct {
    arena: std.heap.ArenaAllocator,
    req: u32,
    what: proto.EngineFact,
    /// The first method, whose answer names the frames or the cookies.
    asked: c_int,
    /// frames: what the first answer named; null while it is awaited.
    found: ?facts.Found = null,
    /// The frame each box request in flight is for.
    boxes: [BATCH]struct { id: c_int, frame: usize } = undefined,
    in_flight: usize = 0,
    /// The next frame to ask the box of.
    next: usize = 0,
};

/// Per view; lives as long as the question.
pub const State = ?*Job;

fn answer(host: *Host, view: u32, req: u32, what: u8, ok: bool, text: []const u8) void {
    host.post(proto.EvEngineFacts{ .view = view, .req = req, .what = what, .ok = @intFromBool(ok), .text = .{ .s = text } });
}

/// Serve one `engine_facts_req`; every request is answered exactly once.
pub fn request(host: *Host, req: proto.EngineFactsReq) void {
    const refuse = struct {
        fn f(h: *Host, r: proto.EngineFactsReq, why: []const u8) void {
            answer(h, r.view, r.req, r.what, false, why);
        }
    }.f;
    const v = host.find(req.view) orelse return refuse(host, req, "no such view");
    const browser = v.browser orelse return refuse(host, req, "the view has no live browser (discarded or closing)");
    const what: proto.EngineFact = @enumFromInt(req.what);
    switch (what) {
        .frames => {},
        .cookies => if (!facts.cookieAddress(req.arg)) return refuse(host, req, "cookies need an http or https address"),
        _ => return refuse(host, req, "unknown engine fact"),
    }
    if (v.engine_facts != null) return refuse(host, req, "the view is still answering an earlier question of this kind");
    const session = host.devtoolsFor(v) catch return refuse(host, req, "the engine refused a DevTools session for this view");
    const job = host.gpa.create(Job) catch return refuse(host, req, "out of memory");
    job.* = .{ .arena = .init(host.gpa), .req = req.req, .what = what, .asked = 0 };
    job.asked = ask(session, browser, job.arena.allocator(), what, req.arg) catch {
        free(host, job);
        return refuse(host, req, "the engine refused the question");
    };
    v.engine_facts = job;
}

/// Send the first method.
fn ask(session: *devtools.Session, browser: *cef.cef_browser_t, arena: std.mem.Allocator, what: proto.EngineFact, arg: []const u8) !c_int {
    switch (what) {
        .frames => {
            // Its own answer is of no interest: it fails only where the question after it does.
            session.forget(try session.send(browser, "DOM.enable", null, method_timeout_ms, .memory, ""));
            errdefer quiet(session, browser);
            return try session.send(browser, "DOM.getFlattenedDocument", "{\"depth\":-1,\"pierce\":true}", method_timeout_ms, .memory, "");
        },
        // AIDEV-NOTE: never `Storage.getCookies`: it answers from the engine's DEFAULT profile whatever tab asks, so it
        // would hand out another identity's cookies. This one reads the store of the tab it is asked on, and matches
        // the address as a request would; of the partitioned ones it knows those of the tab's own site.
        .cookies => {
            const params = try std.json.Stringify.valueAlloc(arena, .{ .urls = [_][]const u8{arg} }, .{});
            return session.send(browser, "Network.getCookies", params, method_timeout_ms, .memory, "");
        },
        _ => unreachable,
    }
}

fn free(host: *Host, job: *Job) void {
    job.arena.deinit();
    host.gpa.destroy(job);
}

/// Switch the DOM domain off again: left on, it reports every change of the page.
fn quiet(session: *devtools.Session, browser: *cef.cef_browser_t) void {
    if (session.send(browser, "DOM.disable", null, method_timeout_ms, .memory, "")) |id| session.forget(id) else |_| {}
}

/// Answer the view's question and forget it, with whatever is still in flight.
fn finish(host: *Host, v: *View, ok: bool, text: []const u8) void {
    const job = v.engine_facts orelse return;
    v.engine_facts = null;
    defer free(host, job);
    if (v.devtools) |session| {
        if (job.asked != 0) session.forget(job.asked);
        for (job.boxes[0..job.in_flight]) |b| session.forget(b.id);
        if (job.what == .frames) if (v.browser) |browser| quiet(session, browser);
    }
    answer(host, v.id, job.req, @intFromEnum(job.what), ok, text);
}

/// The view's browser is going away.
pub fn browserGone(host: *Host, v: *View) void {
    finish(host, v, false, "the view's browser went away (closed, discarded or crashed)");
}

/// Advance every view's question; called from the host watchdog, after `perf.pump` expired what is overdue.
pub fn pump(host: *Host) void {
    for (host.views.items) |v| {
        const job = v.engine_facts orelse continue;
        const session = v.devtools orelse {
            finish(host, v, false, "the DevTools session of this view ended");
            continue;
        };
        step(host, v, session, job) catch finish(host, v, false, "the engine's answer could not be read");
    }
}

fn step(host: *Host, v: *View, session: *devtools.Session, job: *Job) !void {
    const arena = job.arena.allocator();
    if (job.asked != 0) switch (session.outcome(job.asked)) {
        .pending => return,
        .failed => |why| return finish(host, v, false, try arena.dupe(u8, why)),
        .ok => |payload| switch (job.what) {
            .cookies => {
                const rows = try facts.cookiesOf(arena, payload);
                return finish(host, v, true, try std.json.Stringify.valueAlloc(arena, rows, .{}));
            },
            .frames => {
                // The answer is freed with its request, and the rows live on.
                job.found = try facts.framesOf(arena, try arena.dupe(u8, payload));
                session.forget(job.asked);
                job.asked = 0;
            },
            _ => unreachable,
        },
    };
    const found = job.found.?;
    var i: usize = 0;
    while (i < job.in_flight) {
        const b = job.boxes[i];
        switch (session.outcome(b.id)) {
            .pending => {
                i += 1;
                continue;
            },
            // A frame that is not drawn, or has gone since, has no box.
            .failed => {},
            .ok => |payload| facts.place(arena, &found.boxes[b.frame], payload),
        }
        session.forget(b.id);
        job.in_flight -= 1;
        job.boxes[i] = job.boxes[job.in_flight];
    }
    const browser = v.browser orelse return;
    while (job.next < found.nodes.len and job.in_flight < BATCH) : (job.next += 1) {
        var buf: [48]u8 = undefined;
        const params = std.fmt.bufPrint(&buf, "{{\"backendNodeId\":{d}}}", .{found.nodes[job.next]}) catch unreachable;
        const id = session.send(browser, "DOM.getBoxModel", params, method_timeout_ms, .memory, "") catch |err| switch (err) {
            // Others fill the session: the rest goes out on a later turn.
            error.TooManyRequests => if (job.in_flight == 0) return finish(host, v, false, "too many DevTools requests in flight on this view") else return,
            else => return err,
        };
        job.boxes[job.in_flight] = .{ .id = id, .frame = job.next };
        job.in_flight += 1;
    }
    if (job.in_flight == 0) finish(host, v, true, try std.json.Stringify.valueAlloc(arena, found.boxes, .{}));
}
