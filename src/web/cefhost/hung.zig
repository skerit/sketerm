//! A page that does not answer any more (capability "page-hung").
//!
//! The engine has a monitor of its own (`on_render_process_unresponsive`),
//! which never speaks here: Chromium ignores a hang while a DevTools session
//! is attached, and every page somebody presents has one (`fedcm.zig`). So
//! after a click, a key or a scroll the page is asked something small over
//! that session, which its main thread answers when it gets to it.
//!
//! Stop first ends the script (`Runtime.terminateExecution` interrupts a busy
//! renderer), and the page stays with all that is in it. If it still does not
//! answer, or hangs a second time, its process is ended (`Page.crash`).

const clock = @import("../../util/clock.zig");
const proto = @import("../protocol.zig");
const host_mod = @import("../cefhost.zig");
const Host = host_mod.Host;
const View = host_mod.View;

/// Firefox speaks up after as long; a page that is only slow is done by then.
pub const HUNG_MS: i64 = 10_000;
/// `host_mod.waitsReadEnv` changes it.
pub var hung_ms: i64 = HUNG_MS;
/// What the page has to answer in once its script was ended.
const STOP_MS: i64 = 3_000;
/// At most one question per this long.
const ASK_EVERY_MS: i64 = 1_000;
/// The question travels another way than the input and may get there first,
/// so the page is asked again until one was sent this long after the input.
const OVERTAKES_MS: i64 = 2_000;
/// Longer than anybody looks at a hanging page.
const ANSWER_MS: i64 = 3_600_000;

pub const State = struct {
    /// Input arrived that no question surely came after.
    touched: bool = false,
    input_ms: i64 = 0,
    /// The DevTools id of the question the page has, 0 = none.
    question: c_int = 0,
    asked_ms: i64 = 0,
    /// The client was told, and has not been told otherwise.
    told: bool = false,
    /// When the page's process is ended if it still does not answer; 0 = never.
    crash_ms: i64 = 0,
    /// A script of this document was ended before.
    stopped_once: bool = false,
};

fn ask(v: *View, now: i64) void {
    // Never open a session for this: a page an assistant drives has none.
    const session = v.devtools orelse return;
    const browser = v.browser orelse return;
    v.hung.question = session.send(browser, "Page.getLayoutMetrics", null, ANSWER_MS, .memory, "") catch return;
    v.hung.asked_ms = now;
    v.hung.touched = now - v.hung.input_ms < OVERTAKES_MS;
}

/// The page gets a click, a key or a scroll.
pub fn input(v: *View) void {
    v.hung.touched = true;
    v.hung.input_ms = clock.nowMs();
}

pub fn pump(self: *Host, now: i64) void {
    for (self.views.items) |v| {
        if (v.hung.question == 0) {
            if (v.hung.touched and now - v.hung.asked_ms >= ASK_EVERY_MS) ask(v, now);
            continue;
        }
        const session = v.devtools orelse {
            answered(self, v);
            continue;
        };
        // A refusal is an answer too: another document is there.
        if (session.outcome(v.hung.question) != .pending) {
            session.forget(v.hung.question);
            answered(self, v);
        } else if (v.hung.crash_ms != 0) {
            if (now >= v.hung.crash_ms) end(v);
        } else if (!v.hung.told and now - v.hung.asked_ms >= hung_ms) {
            v.hung.told = true;
            self.post(proto.EvPageHung{ .view = v.id, .hung = 1 });
        }
    }
}

fn answered(self: *Host, v: *View) void {
    v.hung.question = 0;
    v.hung.crash_ms = 0;
    if (!v.hung.told) return;
    v.hung.told = false;
    self.post(proto.EvPageHung{ .view = v.id, .hung = 0 });
}

/// End the page's process; `on_render_process_terminated` reports it.
fn end(v: *View) void {
    v.hung.crash_ms = 0;
    const session = v.devtools orelse return;
    session.forget(session.send(v.browser orelse return, "Page.crash", null, ANSWER_MS, .memory, "") catch return);
}

/// An answer for a page that is not hung any more is ignored.
pub fn pageHungAnswer(self: *Host, req: proto.PageHungAnswer) void {
    const v = self.find(req.view) orelse return;
    if (!v.hung.told) return;
    const now = clock.nowMs();
    if (req.stop == 0) {
        v.hung.told = false;
        v.hung.asked_ms = now;
        return;
    }
    if (v.hung.stopped_once) return end(v);
    v.hung.stopped_once = true;
    v.hung.crash_ms = now + STOP_MS;
    const session = v.devtools orelse return;
    session.forget(session.send(v.browser orelse return, "Runtime.terminateExecution", null, ANSWER_MS, .memory, "") catch return);
}

/// Another document, or none.
pub fn reset(self: *Host, v: *View) void {
    const told = v.hung.told;
    gone(v);
    if (told) self.post(proto.EvPageHung{ .view = v.id, .hung = 0 });
}

/// The page's process ended: `ev_crashed` says so, and nobody hears that the
/// page answers again.
pub fn gone(v: *View) void {
    if (v.hung.question != 0) if (v.devtools) |session| session.forget(v.hung.question);
    v.hung = .{};
}
