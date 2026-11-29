//! `frame_repaint` (capability "frame-repaint"): tell a client once its view's current content is in its frame buffer.
//!
//! AIDEV-NOTE: the fence is the engine's own forced redraw, reached through the view's DevTools session.
//! `Page.captureScreenshot` makes the renderer commit and draw a NEW frame after it received the method
//! (Chromium's `ForceRedraw`) and answers once that frame was presented; with software compositing the
//! presentation waits for the browser's `OnPaint` of it, which is where `onPaint` copies the pixels into the
//! view's buffer and posts `frame_damage`. So the answer, posted after that, trails the pixels on the one
//! ordered stream to the client. The captured picture itself is thrown away (a tiny JPEG).
//! `invalidate(PET_VIEW)` is NOT a fence: it re-delivers the frame the display drew LAST, which misses a DOM
//! change whose frame is still on its way through the renderer (measured, see src/web/CLAUDE.md).

const proto = @import("../protocol.zig");
const host_mod = @import("../cefhost.zig");

const Host = host_mod.Host;
const View = host_mod.View;

/// Deadline for the engine's answer; a renderer busy for longer is a client's timeout to judge.
const method_timeout_ms: i64 = 10_000;
/// The smallest picture the method can produce; every option here is the cheap one.
const capture_params = "{\"format\":\"jpeg\",\"quality\":0,\"optimizeForSpeed\":true,\"fromSurface\":true,\"captureBeyondViewport\":false}";

/// Repaints in flight on one view; more are answered `failed` rather than queued.
pub const MAX_PENDING = 4;

/// Per-view repaints awaiting the engine.
pub const State = struct {
    pending: [MAX_PENDING]?Pending = @splat(null),
};

const Pending = struct {
    token: u32,
    /// The DevTools message id of the forced redraw.
    id: c_int,
};

fn answer(host: *Host, view: u32, token: u32, outcome: proto.RepaintOutcome) void {
    host.post(proto.EvFrameRepainted{ .view = view, .token = token, .outcome = @intFromEnum(outcome) });
}

/// Serve one `frame_repaint`; every request is answered exactly once.
pub fn request(host: *Host, req: proto.FrameRepaint) void {
    const v = host.find(req.view) orelse return answer(host, req.view, req.token, .no_view);
    if (v.hidden or v.discarded) return answer(host, v.id, req.token, .not_drawing);
    const browser = v.browser orelse return answer(host, v.id, req.token, .not_drawing);
    // In-band frames leave on the flush's schedule, not at the paint, so the answer could overtake them.
    if (host.viewInline(v)) return answer(host, v.id, req.token, .in_band);
    const slot = for (&v.repaint.pending) |*s| {
        if (s.* == null) break s;
    } else return answer(host, v.id, req.token, .failed);
    const session = host.devtoolsFor(v) catch return answer(host, v.id, req.token, .failed);
    const id = session.send(browser, "Page.captureScreenshot", capture_params, method_timeout_ms, .memory, "") catch
        return answer(host, v.id, req.token, .failed);
    slot.* = .{ .token = req.token, .id = id };
}

/// Answer every repaint the engine finished; called from the host watchdog after the sessions expired.
pub fn pump(host: *Host) void {
    for (host.views.items) |v| {
        const session = v.devtools orelse continue;
        for (&v.repaint.pending) |*entry| {
            const p = entry.* orelse continue;
            const outcome: proto.RepaintOutcome = switch (session.outcome(p.id)) {
                .pending => continue,
                .ok => .painted,
                .failed => .failed,
            };
            session.forget(p.id);
            entry.* = null;
            answer(host, v.id, p.token, outcome);
        }
    }
}

/// The view's browser is going away: nothing it still owes will be drawn.
pub fn browserGone(host: *Host, v: *View) void {
    for (&v.repaint.pending) |*entry| {
        const p = entry.* orelse continue;
        entry.* = null;
        if (v.devtools) |session| session.forget(p.id);
        answer(host, v.id, p.token, .not_drawing);
    }
}
