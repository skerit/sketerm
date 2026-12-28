//! The transfers UI: a header button whose ring shows aggregate
//! progress, its popover of transfer cards, and the fuller Transfer
//! Center at the bottom of the browser ("Show All Transfers").
//!
//! Three sources feed one list: daemon jobs this view started, the
//! client-mediated transfers it drives itself, and the window-level
//! durable transfer service. Each row's measurement state (a
//! progress.Sampler plus its rate history) lives in a Meter that
//! OUTLIVES the widgets, so a rebuild never resets a rate.
//!
//! Rebuild vs refresh: renderJobs hashes the structural shape of each
//! surface (identities, states, which controls apply). An unchanged
//! shape only rewrites label text and queues redraws, so a progress
//! event costs no widget churn. A 500 ms tick samples the same rows
//! while anything is active -- that is what makes a stall visible
//! even though the daemon emits progress only every 4 MB -- and stops
//! when nothing is, so an idle browser never redraws.

const std = @import("std");
const c = @import("../../c.zig").c;
const clipboard = @import("../clipboard.zig");
const progress = @import("../../filebrowser/progress.zig");
const xferlist = @import("../../filebrowser/xferlist.zig");
const transfer = @import("../../filebrowser/transfer.zig");
const file_transfers = @import("../file_transfers.zig");

const ActiveTransfer = @import("types.zig").ActiveTransfer;
const BrowserView = @import("view.zig").BrowserView;
const HostConn = @import("types.zig").HostConn;
const JobOp = @import("types.zig").JobOp;
const classicmenu = @import("classicmenu.zig");
const pointAt = @import("colview.zig").Controls.center;
const cssutil = @import("../cssutil.zig");
const copyZ = @import("../../filebrowser/format.zig").copyZN;
const clipUtf8 = @import("../../util/strz.zig").clipUtf8;
const fmtSize = @import("../../filebrowser/format.zig").fmtSize;
const jobs = @import("jobs.zig");
const cast = @import("../../util/cast.zig");

/// Panel refresh cadence while any row is active.
const TICK_MS: c.guint = 500;
/// Bounded Transfer Center height; the cards scroll inside it.
const CENTER_MAX_HEIGHT = 340;
/// The popover's card column width and its scroll bound.
const POP_WIDTH = 380;
const POP_MAX_HEIGHT = 420;
/// How long the header button pulses when a new transfer starts.
const PULSE_MS: c.guint = 1700;
const SPARK_W = 110;
const SPARK_H = 16;

const Kind = enum { batch, pending, conflict, probe, daemon, xfer, durable, copy, deferred };

/// Stable identity of a panel row across rebuilds.
const Key = struct {
    kind: Kind,
    /// *HostConn for daemon jobs, *ActiveTransfer for client-mediated
    /// ones, unused for durable rows.
    ptr: usize = 0,
    job: u64 = 0,
    /// Durable/retry token (owned by the Meter, borrowed by a Row).
    token: []const u8 = "",

    fn eql(a: Key, b: Key) bool {
        if (a.kind != b.kind) return false;
        return switch (a.kind) {
            .batch => a.job == b.job,
            .durable => std.mem.eql(u8, a.token, b.token),
            .daemon => if (a.token.len > 0 or b.token.len > 0)
                a.token.len > 0 and b.token.len > 0 and std.mem.eql(u8, a.token, b.token)
            else
                a.ptr == b.ptr and a.job == b.job,
            .pending, .conflict, .probe, .xfer, .copy, .deferred => a.ptr == b.ptr,
        };
    }

    fn hash(self: Key, h: *std.hash.Wyhash) void {
        h.update(std.mem.asBytes(&@intFromEnum(self.kind)));
        if ((self.kind == .daemon or self.kind == .durable) and self.token.len > 0) {
            h.update(self.token);
        } else {
            h.update(std.mem.asBytes(&self.ptr));
            h.update(std.mem.asBytes(&self.job));
        }
    }
};

const RowState = xferlist.State;

/// Which controls this row's underlying job actually supports. A
/// control that cannot work is never rendered, rather than rendered
/// inert.
const Controls = struct {
    pause: bool = false,
    unpause: bool = false,
    cancel: bool = false,
    reorder: bool = false,
    dismiss: bool = false,
    /// Only a cross-host copy offers it: the staged partial on the
    /// destination is what makes a retry a RESUME rather than a
    /// three-gigabyte transfer starting over.
    retry: bool = false,
};

/// One row as collected from its source; arena-lived, rebuilt per
/// render.
const Row = struct {
    key: Key,
    label: []const u8,
    /// Name-first presentation: the thing being moved leads the card;
    /// the destination is host + parent directory, dimmed. The full
    /// paths stay in `src`/`dst` for tooltips and the context menu.
    name: []const u8 = "",
    dest_host: []const u8 = "",
    dest_dir: []const u8 = "",
    state: RowState,
    done: u64 = 0,
    total: u64 = 0,
    resumed_from: u64 = 0,
    /// Batch fallback fraction when byte totals are only partially
    /// known: finished members plus the running members' own byte
    /// fractions, over the member count. 0 = unset.
    frac_hint: f64 = 0,
    src: []const u8 = "",
    dst: []const u8 = "",
    /// Null when the source cannot report the file in flight.
    current_file: ?[]const u8 = null,
    files_done: usize = 0,
    files_total: usize = 0,
    message: []const u8 = "",
    retry_attempt: u8 = 0,
    retry_max: u8 = 0,
    retry_due_ms: i64 = 0,
    controls: Controls = .{},
    /// Shared presentation identity of one paste/drop command.
    batch_id: u64 = 0,
    batch_total: usize = 0,
    /// Durable item identity used to collapse predecessor/successor
    /// rows while an automatic retry changes queue representation.
    batch_item: []const u8 = "",
    move: bool = false,
    /// What the job does. Transfer rows (downloads, queued copies,
    /// mediated transfers) are copies unless `move` says otherwise;
    /// daemon rows carry the verb that started them.
    op: JobOp = .copy,
    /// Expanded batch members are indented under their synthetic row.
    batch_child: bool = false,
    /// Daemon-job rows carry their HostConn, transfer rows their
    /// transfer, queued cross-host copies their queue item: the button
    /// handlers act on these.
    hc: ?*HostConn = null,
    transfer: ?*ActiveTransfer = null,
    copy: ?*jobs.CopyItem = null,
    deferred: ?*jobs.DeferredTransfer = null,

    fn active(self: Row) bool {
        return self.state.active();
    }

    /// The operation this row performs; a transfer row's `move` flag
    /// turns its default copy into a move.
    fn kind(self: Row) JobOp {
        return if (self.op == .copy and self.move) .move else self.op;
    }
};

/// The verbs of one set of rows: a single kind speaks for itself, a
/// mixture falls back to the neutral phrasing.
const OpMix = struct {
    first: ?JobOp = null,
    mixed: bool = false,

    fn add(self: *OpMix, op: JobOp) void {
        if (self.first) |f| {
            if (f != op) self.mixed = true;
        } else self.first = op;
    }

    fn activeVerb(self: OpMix) []const u8 {
        if (self.mixed) return "Working on";
        return (self.first orelse JobOp.other).activeVerb();
    }

    fn doneVerb(self: OpMix) []const u8 {
        if (self.mixed) return "Finished";
        return (self.first orelse JobOp.other).doneVerb();
    }
};

/// The sparkline's own copy of the samples, owned by its drawing area
/// (freed by the widget's GDestroyNotify). The draw callback must
/// never reach into a Meter: a rebuild can drop meters while GTK still
/// holds the widget.
const Spark = struct {
    allocator: std.mem.Allocator,
    len: usize = 0,
    peak: u32 = 0,
    values: [progress.HISTORY_LEN]u32 = @splat(0),

    fn take(self: *Spark, sampler: *const progress.Sampler) void {
        const samples = sampler.samples();
        self.len = samples.len;
        @memcpy(self.values[0..samples.len], samples);
        self.peak = sampler.peak();
    }
};

/// Segment-aware progress bar model, owned by its drawing area (freed
/// by the widget's GDestroyNotify — same lifetime rule as Spark).
const BarData = struct {
    allocator: std.mem.Allocator,
    fraction: f64 = 0,
    /// Leading portion that was RESUMED rather than transferred this
    /// run, drawn dimmer: a continued transfer visibly starts where it
    /// left off instead of lying with 0%.
    resumed: f64 = 0,
    kind: PaintKind = .accent,
};

/// Progress ring (the header button, a running popover card), same
/// ownership rule.
const RingData = struct {
    allocator: std.mem.Allocator,
    fraction: f64 = 0,
    indeterminate: bool = false,
    kind: PaintKind = .accent,
    /// A dot on the ring when something needs the user.
    attention: ?PaintKind = null,
};

const PaintKind = xferlist.Tone;

fn paintColor(kind: PaintKind, cr: ?*c.cairo_t, alpha: f64) void {
    switch (kind) {
        .accent => c.cairo_set_source_rgba(cr, 0.22, 0.53, 0.90, alpha),
        .ok => c.cairo_set_source_rgba(cr, 0.20, 0.75, 0.50, alpha),
        .err => c.cairo_set_source_rgba(cr, 0.94, 0.38, 0.33, alpha),
        .warn => c.cairo_set_source_rgba(cr, 0.90, 0.66, 0.10, alpha),
        .dim => c.cairo_set_source_rgba(cr, 0.55, 0.55, 0.60, alpha),
    }
}

/// The widgets of one card on one surface; all borrowed from the
/// widget tree of the current build.
const Card = struct {
    state_icon: ?*c.GtkWidget = null,
    ring: ?*c.GtkWidget = null,
    ring_data: ?*RingData = null,
    title_label: ?*c.GtkLabel = null,
    name_label: ?*c.GtkLabel = null,
    dest_label: ?*c.GtkLabel = null,
    route_label: ?*c.GtkLabel = null,
    stats_label: ?*c.GtkLabel = null,
    badge_label: ?*c.GtkLabel = null,
    chip_resumed: ?*c.GtkWidget = null,
    cur_label: ?*c.GtkLabel = null,
    msg_label: ?*c.GtkLabel = null,
    bar: ?*c.GtkWidget = null,
    /// Borrowed: owned by the drawing areas.
    bar_data: ?*BarData = null,
    spark: ?*c.GtkWidget = null,
    spark_data: ?*Spark = null,
    /// The X of a transfer that is over.
    dismiss: ?*c.GtkWidget = null,
};

/// Per-row measurement plus the widgets of each surface's current build.
const Meter = struct {
    key: Key,
    /// Owned copy of a token-bearing row's token (Key.token points at it).
    token: []u8 = &.{},
    sampler: progress.Sampler = .{},
    status: progress.Status = .{},
    expanded: bool = false,
    seen: bool = false,
    /// Presentation order, assigned once at first sight: a Transfer
    /// Center card keeps its position for its lifetime; state changes
    /// never reshuffle that list under the cursor.
    order: u64 = 0,
    /// First seen running / first seen settled — the finished card's
    /// honest "1.1 GB in 3:12".
    started_ms: i64 = 0,
    settled_ms: i64 = 0,
    /// Sticky: the daemon reports it only on the terminal event.
    resumed_from: u64 = 0,
    center: Card = .{},
    pop: Card = .{},

    fn destroy(self: *Meter, allocator: std.mem.Allocator) void {
        if (self.token.len > 0) allocator.free(self.token);
        allocator.destroy(self);
    }
};

/// The panel's own state, owned by the BrowserView through one field.
pub const Panel = struct {
    meters: std.ArrayList(*Meter) = .empty,
    tick: c.guint = 0,
    /// Guards the tick source against being removed from inside its
    /// own dispatch.
    in_tick: bool = false,
    /// Monotonic source for Meter.order.
    next_order: u64 = 1,
    /// A top-level row appeared since the last render: pulse the button.
    fresh: bool = false,

    /// The Transfer Center, opened by "Show All Transfers" or the View
    /// menu. Session-local.
    center_open: bool = false,
    /// Structural shape of the last Transfer Center build.
    center_signature: u64 = 0,
    center_built: bool = false,
    summary: ?*c.GtkLabel = null,
    center_clear: ?*c.GtkWidget = null,
    center_note: ?*c.GtkLabel = null,
    scroller: ?*c.GtkWidget = null,
    scroll_restore: c.guint = 0,
    scroll_state: ?ScrollState = null,

    /// The header button and its popover; null in view harnesses
    /// without a toolbar. Owned by the widget tree.
    button: ?*c.GtkWidget = null,
    button_ring: ?*c.GtkWidget = null,
    /// Borrowed: owned by the ring drawing area.
    button_ring_data: ?*RingData = null,
    popover: ?*c.GtkWidget = null,
    pop_rows: ?*c.GtkWidget = null,
    pop_summary: ?*c.GtkLabel = null,
    pop_clear: ?*c.GtkWidget = null,
    pop_note: ?*c.GtkLabel = null,
    pop_show_all: ?*c.GtkWidget = null,
    pop_scroller: ?*c.GtkWidget = null,
    pop_signature: u64 = 0,
    pop_built: bool = false,
    pulse_src: c.guint = 0,
    /// Why the last click on an X or on "Clear Finished" left something in the
    /// list, or what went with an entry: said below the heading, where he looks.
    note_buf: [900:0]u8 = @splat(0),

    /// Disarm the rate/stall tick and the pulse timer. Idempotent, and
    /// the one to call when the widget tree dies: both end in widgets.
    pub fn cancelSources(self: *Panel) void {
        if (self.tick != 0) {
            _ = c.g_source_remove(self.tick);
            self.tick = 0;
        }
        if (self.pulse_src != 0) {
            _ = c.g_source_remove(self.pulse_src);
            self.pulse_src = 0;
        }
    }

    pub fn deinit(self: *Panel, allocator: std.mem.Allocator) void {
        self.cancelSources();
        if (self.scroll_restore != 0) {
            _ = c.g_source_remove(self.scroll_restore);
            self.scroll_restore = 0;
        }
        self.scroll_state = null;
        for (self.meters.items) |m| m.destroy(allocator);
        self.meters.deinit(allocator);
    }

    fn find(self: *Panel, key: Key) ?*Meter {
        for (self.meters.items) |m| {
            if (m.key.eql(key)) return m;
        }
        return null;
    }

    fn popoverOpen(self: *const Panel) bool {
        const popover = self.popover orelse return false;
        return c.gtk_widget_get_visible(popover) != 0;
    }
};

const nowMs = @import("../../util/clock.zig").nowMs;

// ── row collection ──────────────────────────────────────────────

fn hostQualified(arena: std.mem.Allocator, host: []const u8, path: []const u8) []const u8 {
    if (host.len == 0) return path;
    return std.fmt.allocPrint(arena, "{s}:{s}", .{ host, path }) catch path;
}

/// Host string for display: the transport prefix is plumbing, not a
/// place ("ssh:mercer" reads worse than "mercer").
fn displayHost(host: []const u8) []const u8 {
    return @import("../../filebrowser/paths.zig").browserHost(host) orelse host;
}

/// The parent directory of a destination path, with a trailing slash
/// so it reads as a place rather than a file.
fn destDirOf(arena: std.mem.Allocator, path: []const u8) []const u8 {
    const dir = std.fs.path.dirname(path) orelse return path;
    if (dir.len <= 1) return "/";
    return std.fmt.allocPrint(arena, "{s}/", .{dir}) catch dir;
}

fn durableRows(self: *BrowserView, arena: std.mem.Allocator, out: *std.ArrayList(Row)) void {
    const service = self.transfer_service orelse return;
    const rows = service.rows(arena, @ptrCast(self)) catch return;
    for (rows) |d| {
        var represented = false;
        for (self.jobs.items) |job| if (job.retry) |retry| {
            if (std.mem.eql(u8, retry.token, d.token)) {
                represented = true;
                break;
            }
        };
        if (represented) continue;
        const terminal = d.state == .done or d.state == .failed or d.state == .canceled;
        const state: RowState = switch (d.state) {
            .queued, .submitting => if (d.paused) .paused else .queued,
            .waiting_retry => if (d.paused) .paused else .waiting_retry,
            .running => if (d.paused) .paused else .running,
            .done => .finished,
            .failed => .failed,
            .canceled => .canceled,
        };
        const verb = if (d.kind == .upload) (if (d.delete_src_after) "save download" else "sync back") else "download";
        out.append(arena, .{
            .key = .{ .kind = .durable, .token = d.token },
            .label = std.fmt.allocPrint(arena, "{s} {s}", .{ verb, d.label }) catch d.label,
            .name = d.label,
            .dest_host = d.dst_host,
            .dest_dir = destDirOf(arena, d.dst_path),
            .state = state,
            .done = d.done,
            .total = d.total,
            .resumed_from = d.resumed_from,
            .src = hostQualified(arena, d.src_host, d.src_path),
            .dst = hostQualified(arena, d.dst_host, d.dst_path),
            .message = d.message,
            .retry_attempt = d.attempts,
            .retry_max = @import("../file_transfers.zig").AUTO_RETRIES,
            .retry_due_ms = d.retry_due_ms,
            .batch_id = d.batch_id,
            .batch_total = @intCast(d.batch_total),
            .batch_item = d.token,
            .move = d.delete_src_after,
            .controls = .{
                .pause = !terminal and !d.paused,
                .unpause = !terminal and d.paused,
                .cancel = !terminal,
                // moveQueued only reorders queued intents.
                .reorder = d.state == .queued,
                .dismiss = terminal,
                .retry = d.state == .failed,
            },
        }) catch return;
    }
}

fn transferRows(self: *BrowserView, arena: std.mem.Allocator, out: *std.ArrayList(Row)) void {
    for (self.transfers.items) |t| {
        const p = t.x.progress();
        const counts = t.x.fileCounts();
        const terminal = t.x.isTerminal();
        const state: RowState = if (terminal) switch (t.x.state) {
            .done => .finished,
            .failed => .failed,
            else => .canceled,
        } else if (t.paused)
            .paused
        else if (!t.started)
            .queued
        else
            .running;
        out.append(arena, .{
            .key = .{ .kind = .xfer, .ptr = @intFromPtr(t) },
            .label = t.label,
            .name = t.label,
            .dest_host = t.dst_hc.host orelse "",
            .dest_dir = destDirOf(arena, t.x.dst_root),
            .state = state,
            .done = p.done,
            .total = p.total,
            .resumed_from = t.x.resumed_bytes,
            .src = hostQualified(arena, t.src_hc.host orelse "", t.x.src_root),
            .dst = hostQualified(arena, t.dst_hc.host orelse "", t.x.dst_root),
            .current_file = t.x.currentFile(),
            .files_done = counts.done,
            .files_total = counts.total,
            .message = if (state == .failed) t.x.errMsg() else "",
            .batch_id = t.batch_id,
            .batch_total = t.batch_total,
            .batch_item = t.token orelse "",
            .move = t.delete_src_after,
            // A terminal one is reaped rather than dismissed by hand.
            // Pause stops the pumping at the next chunk boundary; the
            // staged partial is the checkpoint it resumes from.
            .controls = .{
                .pause = !terminal and !t.paused,
                .unpause = !terminal and t.paused,
                .cancel = !terminal,
                .reorder = !t.started and !t.paused,
            },
            .transfer = t,
        }) catch return;
    }
}

fn daemonRows(self: *BrowserView, arena: std.mem.Allocator, out: *std.ArrayList(Row)) void {
    for (self.jobs.items) |j| {
        const successor_active = jobs.copySuccessorActive(self, j);
        const state: RowState = if (j.retry_scheduled)
            .waiting_retry
        else switch (j.state) {
            .running => .running,
            .paused => .paused,
            .finished => .finished,
            .failed => .failed,
            .canceled => .canceled,
        };
        // The real transfer endpoints live on the retry record; the
        // HostConn is only the COORDINATOR, whose host string renders
        // a remote destination as a local-looking path.
        const dest_host = if (j.retry) |retry| retry.dst_hc.host orelse "" else j.hc.host orelse "";
        const dest_path = if (j.retry) |retry| retry.dst_path else j.paths.dstPath();
        out.append(arena, .{
            .key = .{
                .kind = .daemon,
                .ptr = @intFromPtr(j.hc),
                .job = j.job,
                .token = if (j.retry) |retry| retry.token else "",
            },
            .label = std.fmt.allocPrint(arena, "{s} on {s}", .{ j.label, j.hc.label() }) catch j.label,
            .name = j.label,
            .dest_host = dest_host,
            .dest_dir = destDirOf(arena, dest_path),
            .state = state,
            .done = j.done,
            .total = j.total,
            .resumed_from = j.resumed_from,
            .src = hostQualified(arena, j.hc.host orelse "", j.paths.srcPath()),
            .dst = hostQualified(arena, j.hc.host orelse "", j.paths.dstPath()),
            .current_file = if (j.currentFile().len > 0) j.currentFile() else null,
            .files_done = @intCast(j.files_done),
            .files_total = @intCast(j.files_total),
            .message = j.messageText(),
            .retry_attempt = if (j.retry) |retry| retry.attempts else 0,
            .retry_max = @import("../file_transfers.zig").AUTO_RETRIES,
            .retry_due_ms = j.retry_due_ms,
            .batch_id = j.batch_id,
            .batch_total = j.batch_total,
            .batch_item = if (j.retry) |retry| retry.token else "",
            .move = if (j.retry) |retry| retry.move else false,
            .op = j.op,
            .controls = daemonControls(j, successor_active),
            .hc = j.hc,
        }) catch return;
    }
}

fn daemonControls(job: *const @import("types.zig").JobRow, successor_active: bool) Controls {
    return .{
        .pause = !job.terminal() and job.state != .paused,
        .unpause = job.state == .paused,
        .cancel = !job.terminal() or job.retry_scheduled,
        .dismiss = job.terminal() and !job.retry_scheduled and !successor_active,
        .retry = job.state == .failed and job.retry != null and !job.retry_scheduled and !successor_active,
    };
}

/// Batched start requests waiting for the daemon's job id. They are
/// hidden under the collapsed batch row, but keep its full count and
/// waiting state visible before the first reply arrives.
fn pendingBatchRows(self: *BrowserView, arena: std.mem.Allocator, out: *std.ArrayList(Row)) void {
    for (self.pending_jobs.items) |pending| {
        if (pending.batch_id == 0) continue;
        out.append(arena, .{
            .key = .{ .kind = .pending, .ptr = @intFromPtr(pending) },
            .label = pending.label,
            .name = pending.label,
            .dest_host = if (pending.retry) |retry| retry.dst_hc.host orelse "" else "",
            .dest_dir = destDirOf(arena, pending.paths.dstPath()),
            .state = .queued,
            .src = pending.paths.srcPath(),
            .dst = pending.paths.dstPath(),
            .batch_id = pending.batch_id,
            .batch_total = pending.batch_total,
            .batch_item = if (pending.retry) |retry| retry.token else "",
            .move = if (pending.retry) |retry| retry.move else false,
            .message = "waiting for the daemon to start the job",
        }) catch return;
    }
}

fn conflictRows(self: *BrowserView, arena: std.mem.Allocator, out: *std.ArrayList(Row)) void {
    for (self.conflicts.queue.items) |item| {
        if (item.batch_id == 0) continue;
        out.append(arena, .{
            .key = .{ .kind = .conflict, .ptr = @intFromPtr(item) },
            .label = std.fs.path.basename(item.src),
            .name = std.fs.path.basename(item.src),
            .dest_host = item.dst_hc.host orelse "",
            .dest_dir = destDirOf(arena, item.dst),
            .state = .queued,
            .src = hostQualified(arena, item.src_hc.host orelse "", item.src),
            .dst = hostQualified(arena, item.dst_hc.host orelse "", item.dst),
            .message = "waiting for a name-conflict decision",
            .batch_id = item.batch_id,
            .batch_total = item.batch_total,
            .move = item.cut,
        }) catch return;
    }
}

fn dropProbeRows(self: *BrowserView, arena: std.mem.Allocator, out: *std.ArrayList(Row)) void {
    for (self.drop_probes.items) |probe| {
        if (probe.batch_id == 0) continue;
        out.append(arena, .{
            .key = .{ .kind = .probe, .ptr = @intFromPtr(probe) },
            .label = std.fs.path.basename(probe.src),
            .name = std.fs.path.basename(probe.src),
            .dest_host = probe.dst_hc.host orelse "",
            .dest_dir = destDirOf(arena, probe.dst),
            .state = .queued,
            .src = hostQualified(arena, probe.src_hc.host orelse "", probe.src),
            .dst = hostQualified(arena, probe.dst_hc.host orelse "", probe.dst),
            .message = "checking for a name conflict",
            .batch_id = probe.batch_id,
            .batch_total = probe.batch_total,
            .move = probe.cut,
        }) catch return;
    }
}

/// Cross-host copies the queue policy has not admitted yet. They have
/// no daemon job, hence no bytes and no controls beyond order/cancel.
fn copyQueueRows(self: *BrowserView, arena: std.mem.Allocator, out: *std.ArrayList(Row)) void {
    for (self.copy_queue.items.items) |item| {
        out.append(arena, .{
            .key = .{ .kind = .copy, .ptr = @intFromPtr(item) },
            .label = item.label,
            .name = item.label,
            .dest_host = item.dst_hc.host orelse "",
            .dest_dir = destDirOf(arena, item.dst_path),
            .state = .queued,
            .src = hostQualified(arena, item.src_hc.host orelse "", item.src_path),
            .dst = hostQualified(arena, item.dst_hc.host orelse "", item.dst_path),
            .message = "waiting for the destination to be free",
            .batch_id = item.batch_id,
            .batch_total = item.batch_total,
            .batch_item = item.token,
            .move = item.move,
            .controls = .{ .cancel = true, .reorder = true },
            .copy = item,
        }) catch return;
    }
}

fn deferredRows(self: *BrowserView, arena: std.mem.Allocator, out: *std.ArrayList(Row)) void {
    for (self.deferred_transfers.items) |item| {
        const waiting = if (item.wait_for_coordinator)
            "waiting for a durable coordinator"
        else if (item.src_hc.state != .ready)
            "waiting for the source host"
        else
            "waiting for the destination host";
        out.append(arena, .{
            .key = .{ .kind = .deferred, .ptr = @intFromPtr(item) },
            .label = std.fmt.allocPrint(arena, "{s} -> {s}", .{ std.fs.path.basename(item.src_path), item.dst_hc.label() }) catch item.src_path,
            .name = std.fs.path.basename(item.src_path),
            .dest_host = item.dst_hc.host orelse "",
            .dest_dir = destDirOf(arena, item.dst_path),
            .state = .queued,
            .src = hostQualified(arena, item.src_hc.host orelse "", item.src_path),
            .dst = hostQualified(arena, item.dst_hc.host orelse "", item.dst_path),
            .message = waiting,
            .batch_id = item.batch_id,
            .batch_total = item.batch_total,
            .batch_item = item.token orelse "",
            .move = item.delete_src_after,
            .controls = .{ .cancel = true },
            .deferred = item,
        }) catch return;
    }
}

fn collectRows(self: *BrowserView, arena: std.mem.Allocator) []Row {
    var rows: std.ArrayList(Row) = .empty;
    durableRows(self, arena, &rows);
    transferRows(self, arena, &rows);
    pendingBatchRows(self, arena, &rows);
    conflictRows(self, arena, &rows);
    dropProbeRows(self, arena, &rows);
    copyQueueRows(self, arena, &rows);
    deferredRows(self, arena, &rows);
    daemonRows(self, arena, &rows);
    return dedupeByToken(rows.items);
}

/// One row per logical transfer. A ledger token names the transfer
/// across attempts, so a failed attempt's daemon row and the retry
/// that replaced it (queued, deferred, or a newer daemon job) are the
/// SAME transfer and must not show as two cards. The live row wins;
/// between rows of equal liveness the first collected one does.
/// Rows without a token are all distinct. Compacts `rows` in place.
fn dedupeByToken(rows: []Row) []Row {
    var n: usize = 0;
    outer: for (rows) |row| {
        const token = row.batch_item;
        if (token.len > 0) {
            for (rows[0..n]) |*kept| {
                if (!std.mem.eql(u8, kept.batch_item, token)) continue;
                if (row.active() and !kept.active()) kept.* = row;
                continue :outer;
            }
        }
        rows[n] = row;
        n += 1;
    }
    return rows[0..n];
}

test "panel rows collapse to one card per transfer token" {
    const t = std.testing;
    var rows = [_]Row{
        .{ .key = .{ .kind = .daemon, .token = "A" }, .label = "old attempt", .state = .failed, .batch_item = "A" },
        .{ .key = .{ .kind = .copy }, .label = "untracked", .state = .running },
        .{ .key = .{ .kind = .daemon, .token = "A" }, .label = "retry", .state = .running, .batch_item = "A" },
        .{ .key = .{ .kind = .durable, .token = "B" }, .label = "b1", .state = .queued, .batch_item = "B" },
        .{ .key = .{ .kind = .deferred }, .label = "b2", .state = .queued, .batch_item = "B" },
        .{ .key = .{ .kind = .copy }, .label = "untracked 2", .state = .finished },
    };
    const out = dedupeByToken(&rows);
    try t.expectEqual(@as(usize, 4), out.len);
    // The live retry replaced the failed attempt in the first slot.
    try t.expectEqualStrings("retry", out[0].label);
    try t.expectEqualStrings("untracked", out[1].label);
    try t.expectEqualStrings("b1", out[2].label);
    try t.expectEqualStrings("untracked 2", out[3].label);
}

const BatchAgg = struct {
    id: u64,
    expected: usize = 0,
    admitting: bool = false,
    admission_done: usize = 0,
    children: usize = 0,
    running: usize = 0,
    queued: usize = 0,
    paused: usize = 0,
    finished: usize = 0,
    failed: usize = 0,
    canceled: usize = 0,
    done: u64 = 0,
    total: u64 = 0,
    resumed_from: u64 = 0,
    totals_known: bool = true,
    move: bool = false,
    dst: []const u8 = "",
    dest_host: []const u8 = "",
    dest_dir: []const u8 = "",
    /// Sum of the active members' own byte fractions — drives the bar
    /// when some members have no byte total yet (a single big file no
    /// longer sits at 0% because a queued sibling reports no size).
    active_frac: f64 = 0,
    current_file: ?[]const u8 = null,
};

fn satAdd(a: u64, b: u64) u64 {
    return a +| b;
}

fn batchState(batch: BatchAgg) RowState {
    if (batch.running > 0) return .running;
    if (batch.admitting or batch.queued > 0) return .queued;
    if (batch.paused > 0) return .paused;
    if (batch.failed > 0) return .failed;
    if (batch.finished > 0) return .finished;
    if (batch.canceled > 0) return .canceled;
    return .queued;
}

fn batchMessage(arena: std.mem.Allocator, batch: BatchAgg) []const u8 {
    var w: std.Io.Writer.Allocating = .init(arena);
    var has_text = false;
    if (batch.admitting) {
        w.writer.print("queuing {d} of {d}", .{ batch.admission_done, batch.expected }) catch {};
        has_text = true;
    }
    const absent = if (!batch.admitting and batch.expected > batch.children)
        batch.expected - batch.children
    else
        0;
    const counts = [_]struct { n: usize, label: []const u8 }{
        .{ .n = batch.running, .label = "running" },
        .{ .n = batch.queued, .label = "waiting" },
        .{ .n = batch.paused, .label = "paused" },
        .{ .n = batch.finished, .label = "finished" },
        .{ .n = batch.failed, .label = "failed" },
        .{ .n = batch.canceled, .label = "canceled" },
        .{ .n = absent, .label = "not active" },
    };
    for (counts) |part| {
        if (part.n == 0) continue;
        if (has_text) w.writer.writeAll(", ") catch {};
        w.writer.print("{d} {s}", .{ part.n, part.label }) catch {};
        has_text = true;
    }
    return w.written();
}

/// Replace every nonzero batch id with one synthetic collapsed row.
/// The existing item rows remain the expansion contents and retain all
/// of their individual controls.
fn groupedRows(self: *BrowserView, arena: std.mem.Allocator, raw: []const Row) []Row {
    var batches: std.ArrayList(BatchAgg) = .empty;
    var by_id: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    var seen_items: std.StringHashMapUnmanaged(void) = .empty;
    var members: std.ArrayList(Row) = .empty;

    for (self.paste_runs.items) |run| {
        if (run.batch_id == 0) continue;
        const gop = by_id.getOrPut(arena, run.batch_id) catch continue;
        if (!gop.found_existing) {
            const index = batches.items.len;
            batches.append(arena, .{ .id = run.batch_id }) catch {
                _ = by_id.remove(run.batch_id);
                continue;
            };
            gop.value_ptr.* = index;
        }
        const batch = &batches.items[gop.value_ptr.*];
        batch.expected = run.total;
        batch.admitting = true;
        batch.admission_done = @min(run.total, run.next);
        batch.move = run.cut;
        batch.dst = hostQualified(arena, run.dst_hc.host orelse "", run.dst_dir);
        batch.dest_host = run.dst_hc.host orelse "";
        batch.dest_dir = destDirOf(arena, run.dst_dir);
    }

    for (raw) |row| {
        if (row.batch_id == 0) continue;
        if (row.batch_item.len > 0) {
            const seen = seen_items.getOrPut(arena, row.batch_item) catch continue;
            if (seen.found_existing) continue;
        }
        members.append(arena, row) catch continue;
        const gop = by_id.getOrPut(arena, row.batch_id) catch continue;
        if (!gop.found_existing) {
            const index = batches.items.len;
            batches.append(arena, .{ .id = row.batch_id }) catch {
                _ = by_id.remove(row.batch_id);
                continue;
            };
            gop.value_ptr.* = index;
        }
        const batch = &batches.items[gop.value_ptr.*];
        batch.children += 1;
        batch.expected = @max(batch.expected, row.batch_total);
        batch.move = batch.move or row.move;
        if (batch.dst.len == 0)
            batch.dst = std.fs.path.dirname(row.dst) orelse row.dst;
        // Prefer a member that knows the REAL destination host: the
        // coordinator-relative fallback renders a remote destination
        // as a local-looking path.
        if (batch.dest_dir.len == 0 or (batch.dest_host.len == 0 and row.dest_host.len > 0)) {
            batch.dest_host = row.dest_host;
            batch.dest_dir = row.dest_dir;
        }
        if (batch.current_file == null and row.current_file != null)
            batch.current_file = row.current_file;
        batch.done = satAdd(batch.done, row.done);
        batch.resumed_from = satAdd(batch.resumed_from, row.resumed_from);
        if (row.total == 0 and row.active()) {
            batch.totals_known = false;
        } else {
            batch.total = satAdd(batch.total, row.total);
        }
        if (row.active() and row.total > 0)
            batch.active_frac += @min(1.0, @as(f64, @floatFromInt(row.done)) / @as(f64, @floatFromInt(row.total)));
        switch (row.state) {
            .running => batch.running += 1,
            .queued, .waiting_retry => batch.queued += 1,
            .paused => batch.paused += 1,
            .finished => batch.finished += 1,
            .failed => batch.failed += 1,
            .canceled => batch.canceled += 1,
        }
    }

    var out: std.ArrayList(Row) = .empty;
    for (batches.items) |stored| {
        const batch = stored;
        const count = if (batch.expected > 0) batch.expected else batch.children;
        const label = std.fmt.allocPrint(arena, "{s} {d} items to {s}", .{
            if (batch.move) "Move" else "Copy", count, if (batch.dst.len > 0) batch.dst else "destination",
        }) catch "File operation batch";
        const settled = batch.finished + batch.failed + batch.canceled;
        const key = Key{ .kind = .batch, .job = batch.id };
        out.append(arena, .{
            .key = key,
            .label = label,
            .name = std.fmt.allocPrint(arena, "{s} {d} items", .{
                if (batch.move) "Move" else "Copy", count,
            }) catch "File operation",
            .dest_host = batch.dest_host,
            .dest_dir = if (batch.dest_dir.len > 0) batch.dest_dir else batch.dst,
            .state = batchState(batch),
            .done = batch.done,
            .total = if (batch.totals_known) batch.total else 0,
            .resumed_from = batch.resumed_from,
            .frac_hint = if (count > 0)
                @min(1.0, (@as(f64, @floatFromInt(settled)) + batch.active_frac) / @as(f64, @floatFromInt(count)))
            else
                0,
            .dst = batch.dst,
            .current_file = batch.current_file,
            .files_done = settled,
            .files_total = count,
            .message = batchMessage(arena, batch),
            .move = batch.move,
        }) catch return out.items;
        const expanded = if (self.jobs_panel.find(key)) |meter| meter.expanded else false;
        if (!expanded or batch.admitting) continue;
        for (members.items) |row| {
            if (row.batch_id != batch.id) continue;
            var child = row;
            child.batch_child = true;
            out.append(arena, child) catch return out.items;
        }
    }
    for (raw) |row| {
        if (row.batch_id == 0) out.append(arena, row) catch return out.items;
    }
    return out.items;
}

/// Everything a rebuild depends on: which rows exist, in what order,
/// in what state, with which controls, and which are expanded. Byte
/// counts deliberately stay out -- they only rewrite text.
fn signature(rows: []const Row, panel: *Panel) u64 {
    var h = std.hash.Wyhash.init(0x10b5);
    for (rows) |r| {
        r.key.hash(&h);
        h.update(std.mem.asBytes(&@intFromEnum(r.state)));
        h.update(std.mem.asBytes(&r.controls));
        const expanded = if (panel.find(r.key)) |m| m.expanded else false;
        h.update(std.mem.asBytes(&expanded));
    }
    return h.final();
}

// ── measurement ─────────────────────────────────────────────────

fn syncMeters(self: *BrowserView, rows: []const Row) void {
    const panel = &self.jobs_panel;
    for (panel.meters.items) |m| m.seen = false;
    const now = nowMs();
    for (rows) |r| {
        const meter = panel.find(r.key) orelse blk: {
            const m = self.allocator.create(Meter) catch continue;
            m.* = .{ .key = r.key, .order = panel.next_order };
            panel.next_order += 1;
            if (r.key.token.len > 0) {
                m.token = self.allocator.dupe(u8, r.key.token) catch {
                    self.allocator.destroy(m);
                    continue;
                };
                m.key.token = m.token;
            }
            panel.meters.append(self.allocator, m) catch {
                m.destroy(self.allocator);
                continue;
            };
            // A new top-level row is a transfer the user should notice.
            if (!r.batch_child and r.active() and r.kind().inTransfers()) panel.fresh = true;
            break :blk m;
        };
        meter.seen = true;
        if (r.resumed_from > 0) meter.resumed_from = r.resumed_from;
        if (r.state == .running and meter.started_ms == 0) meter.started_ms = now;
        if (!r.active() and meter.settled_ms == 0) meter.settled_ms = now;
        if (r.state == .running) {
            meter.sampler.observe(now, r.done);
            meter.status = meter.sampler.status(now, r.done, r.total);
        } else {
            // Queued, paused or finished: time spent not running is not
            // a stall, and a rate that is not being achieved right now
            // must not be shown as if it were.
            meter.sampler.idle(now);
            meter.status = .{};
        }
    }
}

fn dropUnseenMeters(self: *BrowserView) void {
    const panel = &self.jobs_panel;
    var i: usize = 0;
    while (i < panel.meters.items.len) {
        const m = panel.meters.items[i];
        if (m.seen) {
            i += 1;
            continue;
        }
        _ = panel.meters.orderedRemove(i);
        m.destroy(self.allocator);
    }
}

// ── row content ─────────────────────────────────────────────────

/// State icon + Adwaita color class for the head of a row.
const StateLook = struct { icon: [*:0]const u8, class: [*:0]const u8 };

fn stateLook(state: RowState, stalled: bool) StateLook {
    return switch (state) {
        .queued => .{ .icon = "document-open-recent-symbolic", .class = "dim-label" },
        .waiting_retry => .{ .icon = "view-refresh-symbolic", .class = "warning" },
        .running => if (stalled)
            .{ .icon = "network-offline-symbolic", .class = "warning" }
        else
            .{ .icon = "network-transmit-receive-symbolic", .class = "accent" },
        .paused => .{ .icon = "media-playback-pause-symbolic", .class = "dim-label" },
        .finished => .{ .icon = "object-select-symbolic", .class = "success" },
        .failed => .{ .icon = "dialog-error-symbolic", .class = "error" },
        .canceled => .{ .icon = "process-stop-symbolic", .class = "dim-label" },
    };
}

/// Link-state pill derived from the job's live message: the free-text
/// "reconnected to gobelijn; resuming…" prose becomes a small colored
/// badge instead of a sentence glued onto the head line.
const Badge = struct { text: [*:0]const u8, class: [*:0]const u8 };

fn linkBadge(row: Row) ?Badge {
    if (!row.active()) return null;
    const m = row.message;
    if (m.len == 0) return null;
    if (std.mem.indexOf(u8, m, "waiting for") != null or
        std.mem.indexOf(u8, m, "connecting") != null)
        return .{ .text = "connecting", .class = "warning" };
    if (std.mem.indexOf(u8, m, "unreachable") != null or
        std.mem.indexOf(u8, m, "reconnecting") != null)
        return .{ .text = "reconnecting", .class = "warning" };
    if (std.mem.indexOf(u8, m, "reconnected") != null or
        std.mem.indexOf(u8, m, "resuming") != null)
        return .{ .text = "reconnected", .class = "success" };
    return null;
}

/// The card's right-aligned numbers: state-appropriate, never padded
/// with placeholders.
fn statsText(buf: []u8, row: Row, meter: *const Meter) []const u8 {
    var a: [48:0]u8 = undefined;
    var b: [48:0]u8 = undefined;
    var rate_buf: [32]u8 = undefined;
    var eta_buf: [32]u8 = undefined;
    var w = std.Io.Writer.fixed(buf);
    switch (row.state) {
        .running => {
            if (row.total > 0) {
                w.print("{s} / {s}", .{ fmtSize(&a, row.done), fmtSize(&b, row.total) }) catch {};
            } else if (row.done > 0) {
                w.print("{s}", .{fmtSize(&a, row.done)}) catch {};
            }
            if (meter.status.stalled) {
                w.print(" · stalled", .{}) catch {};
            } else if (meter.status.rate_bps) |bps| {
                w.print(" · {s}", .{progress.formatRate(&rate_buf, bps)}) catch {};
                if (meter.status.eta_s) |eta|
                    w.print(" · {s} left", .{progress.formatEta(&eta_buf, eta)}) catch {};
            }
        },
        .paused => {
            if (row.total > 0)
                w.print("{s} / {s} · ", .{ fmtSize(&a, row.done), fmtSize(&b, row.total) }) catch {};
            w.print("paused", .{}) catch {};
        },
        .queued => w.print("queued", .{}) catch {},
        .waiting_retry => {
            const seconds: i64 = if (row.retry_due_ms > 0)
                @max(0, @divTrunc(row.retry_due_ms - nowMs() + 999, 1000))
            else
                0;
            if (row.retry_max > 0) {
                if (seconds > 0)
                    w.print("retry {d} of {d} in {d}s", .{ row.retry_attempt, row.retry_max, seconds }) catch {}
                else
                    w.print("retry {d} of {d} shortly", .{ row.retry_attempt, row.retry_max }) catch {};
            } else if (seconds > 0) {
                w.print("retrying in {d}s", .{seconds}) catch {};
            } else {
                w.print("retrying shortly", .{}) catch {};
            }
        },
        .finished => {
            const size = if (row.total > 0) row.total else row.done;
            if (size > 0) w.print("{s}", .{fmtSize(&a, size)}) catch {};
            if (meter.started_ms > 0 and meter.settled_ms > meter.started_ms) {
                const secs: u64 = @intCast(@divTrunc(meter.settled_ms - meter.started_ms, 1000));
                if (secs > 0) w.print(" in {s}", .{progress.formatEta(&eta_buf, secs)}) catch {};
            }
            if (w.buffered().len == 0) w.print("done", .{}) catch {};
        },
        .failed => w.print("failed", .{}) catch {},
        .canceled => w.print("canceled", .{}) catch {},
    }
    return w.buffered();
}

// ── the overview sentence (the header button's tooltip) ─────────

const OverviewMode = enum { hidden, active, queued_only, failed, done };

/// The one-line account of everything in flight, computed from the
/// top-level rows (batch children are detail, not additional
/// operations).
const Overview = struct {
    mode: OverviewMode = .hidden,
    text_buf: [256]u8 = undefined,
    text_len: usize = 0,
    nums_buf: [96]u8 = undefined,
    nums_len: usize = 0,

    fn text(self: *const Overview) []const u8 {
        return self.text_buf[0..self.text_len];
    }
    fn nums(self: *const Overview) []const u8 {
        return self.nums_buf[0..self.nums_len];
    }
};

/// @param percent the ring's aggregate (0..1), printed for active work.
fn overview(rows: []const Row, panel: *Panel, percent: f64) Overview {
    var info = Overview{};
    var counted: usize = 0;
    var running: usize = 0;
    var waiting: usize = 0;
    var failed: usize = 0;
    var finished: usize = 0;
    var stalled = false;
    // The active sentence counts what is still being worked on; the
    // finished one what landed. Rows that finished earlier must not
    // inflate "Copying N items" for the one job that is running now.
    var active_items: usize = 0;
    var done_items: usize = 0;
    var active_ops: OpMix = .{};
    var done_ops: OpMix = .{};
    var rate: u64 = 0;
    var remaining: u64 = 0;
    var remaining_known = true;
    var done_bytes: u64 = 0;
    var done_bytes_all = true;
    var first_name: []const u8 = "";
    var first_host: []const u8 = "";
    var fail_msg: []const u8 = "";
    for (rows) |r| {
        if (r.batch_child) continue;
        const op = r.kind();
        // A query streams into its own tab, whose status line already
        // describes it; here it only ever read as a stalled copy.
        if (!op.inTransfers()) continue;
        const meter = panel.find(r.key);
        const n: usize = if (r.key.kind == .batch) @max(r.files_total, 1) else 1;
        counted += 1;
        switch (r.state) {
            .running, .paused => {
                running += 1;
                active_items += n;
                active_ops.add(op);
                if (first_name.len == 0) {
                    first_name = if (r.current_file) |f| std.fs.path.basename(f) else r.name;
                    first_host = r.dest_host;
                }
                if (meter) |m| {
                    if (m.status.stalled) stalled = true;
                    if (m.status.rate_bps) |bps| rate += bps;
                }
                // Entry counters (a trash of 3 items) are not bytes left.
                if (!op.countsBytes()) {
                    remaining_known = false;
                } else if (r.total > 0) remaining += r.total -| r.done else remaining_known = false;
            },
            .queued, .waiting_retry => {
                waiting += 1;
                active_items += n;
                active_ops.add(op);
            },
            .failed => {
                failed += 1;
                // A batch row's message is member-count bookkeeping
                // ("2 failed"); its name is the sentence.
                if (fail_msg.len == 0)
                    fail_msg = if (r.key.kind != .batch and r.message.len > 0) r.message else r.name;
            },
            .finished => {
                finished += 1;
                done_items += n;
                done_ops.add(op);
                if (op.countsBytes())
                    done_bytes +|= if (r.total > 0) r.total else r.done
                else
                    done_bytes_all = false;
            },
            .canceled => {},
        }
    }
    if (counted == 0) return info;
    var w = std.Io.Writer.fixed(&info.text_buf);
    var nw = std.Io.Writer.fixed(&info.nums_buf);
    const verb = active_ops.activeVerb();
    const items = active_items;
    if (running > 0) {
        info.mode = .active;
        if (items == 1 and first_name.len > 0) {
            w.print("{s} {s}", .{ verb, first_name }) catch {};
        } else {
            w.print("{s} {d} items", .{ verb, items }) catch {};
        }
        if (first_host.len > 0) w.print(" to {s}", .{displayHost(first_host)}) catch {};
        if (items > 1 and first_name.len > 0) w.print(" — {s}", .{first_name}) catch {};
        if (failed > 0) w.print(" · {d} failed", .{failed}) catch {};
        nw.print("{d}%", .{@as(u64, @intFromFloat(std.math.clamp(percent, 0.0, 1.0) * 100.0))}) catch {};
        if (stalled) {
            nw.print(" · stalled", .{}) catch {};
        } else if (rate > 0) {
            var rate_buf: [32]u8 = undefined;
            nw.print(" · {s}", .{progress.formatRate(&rate_buf, rate)}) catch {};
            if (remaining_known and remaining > 0) {
                var eta_buf: [32]u8 = undefined;
                nw.print(" · {s} left", .{progress.formatEta(&eta_buf, remaining / rate)}) catch {};
            }
        }
    } else if (waiting > 0 and failed == 0) {
        info.mode = .queued_only;
        w.print("{d} queued — waiting to start", .{waiting}) catch {};
    } else if (failed > 0) {
        info.mode = .failed;
        if (failed == 1) {
            w.print("1 transfer failed — {s}", .{fail_msg}) catch {};
        } else {
            w.print("{d} transfers failed — {s}", .{ failed, fail_msg }) catch {};
        }
    } else if (finished > 0) {
        info.mode = .done;
        var size_buf: [48:0]u8 = undefined;
        const plural: []const u8 = if (done_items == 1) "" else "s";
        if (done_ops.mixed) {
            w.print("{d} operation{s} finished", .{ done_items, plural }) catch {};
        } else if (done_bytes > 0 and done_bytes_all) {
            // A byte total only when every finished job counted bytes:
            // a trash reports entries handled, and "Trashed 1 item — 1 B"
            // was that count wearing a unit.
            w.print("{s} {d} item{s} — {s}", .{
                done_ops.doneVerb(), done_items, plural, fmtSize(&size_buf, done_bytes),
            }) catch {};
        } else {
            w.print("{s} {d} item{s}", .{ done_ops.doneVerb(), done_items, plural }) catch {};
        }
    } else {
        info.mode = .queued_only;
        w.print("{d} operation{s}", .{ items, if (items == 1) "" else "s" }) catch {};
    }
    info.text_len = w.buffered().len;
    info.nums_len = nw.buffered().len;
    return info;
}

/// The Transfer Center's header summary.
fn centerSummary(buf: []u8, rows: []const Row, panel: *Panel) []const u8 {
    var running: usize = 0;
    var waiting: usize = 0;
    var rate: u64 = 0;
    for (rows) |r| {
        if (r.batch_child) continue;
        switch (r.state) {
            .running, .paused => running += 1,
            .queued, .waiting_retry => waiting += 1,
            else => {},
        }
        if (panel.find(r.key)) |m| {
            if (m.status.rate_bps) |bps| rate += bps;
        }
    }
    var w = std.Io.Writer.fixed(buf);
    w.print("{d} active · {d} queued", .{ running, waiting }) catch {};
    if (rate > 0) {
        var rate_buf: [32]u8 = undefined;
        w.print(" · {s} total", .{progress.formatRate(&rate_buf, rate)}) catch {};
    }
    return w.buffered();
}

// ── widgets ─────────────────────────────────────────────────────

/// Heap context for one jobs-panel button, freed with the button.
/// It carries the row's identity, so the same three fields locate the
/// target job and its meter.
pub const JobBtnCtx = struct {
    allocator: std.mem.Allocator,
    view: *BrowserView,
    /// Daemon job target (hc+job).
    hc: ?*HostConn = null,
    job: u64 = 0,
    /// Client-mediated transfer target.
    transfer: ?*ActiveTransfer = null,
    /// Queued cross-host copy target.
    copy: ?*jobs.CopyItem = null,
    deferred: ?*jobs.DeferredTransfer = null,
    /// Durable ledger token (owned).
    service_token: ?[]u8 = null,
    meter_key: Key,
    /// Owned storage when meter_key carries a durable token.
    meter_token: ?[]u8 = null,
    kind: enum { pause, resume_, cancel, dismiss, move_up, move_down, expand, retry, close_center, show_all, clear_done },

    fn free(user: ?*anyopaque, closure: ?*anyopaque) callconv(.c) void {
        _ = closure;
        const ctx = cast.userData(JobBtnCtx, user);
        if (ctx.service_token) |token| ctx.allocator.free(token);
        if (ctx.meter_token) |token| ctx.allocator.free(token);
        ctx.allocator.destroy(ctx);
    }
};

pub fn jobsButton(self: *BrowserView, row: *c.GtkWidget, icon: [*:0]const u8, ctx_in: JobBtnCtx) void {
    _ = jobsButtonIn(self, row, icon, ctx_in);
}

/// `jobsButton` returning the button, or null when its context could
/// not be allocated (then no button exists at all).
fn jobsButtonIn(self: *BrowserView, row: *c.GtkWidget, icon: [*:0]const u8, ctx_in: JobBtnCtx) ?*c.GtkWidget {
    const btn = c.gtk_button_new_from_icon_name(icon) orelse return null;
    c.gtk_button_set_has_frame(@ptrCast(btn), 0);
    if (!wireJobsButton(self, btn, ctx_in)) {
        _ = c.g_object_ref_sink(@ptrCast(btn));
        c.g_object_unref(@ptrCast(btn));
        return null;
    }
    c.gtk_box_append(@ptrCast(row), btn);
    return btn;
}

/// Give `btn` its tooltip and click handler; the handler owns a heap
/// copy of `ctx_in`, freed with the connection. @return false when the
/// copy could not be made (`ctx_in`'s owned strings are freed then).
fn wireJobsButton(self: *BrowserView, btn: *c.GtkWidget, ctx_in: JobBtnCtx) bool {
    const ctx = self.allocator.create(JobBtnCtx) catch {
        if (ctx_in.service_token) |token| ctx_in.allocator.free(token);
        if (ctx_in.meter_token) |token| ctx_in.allocator.free(token);
        return false;
    };
    ctx.* = ctx_in;
    const tip: [*:0]const u8 = switch (ctx_in.kind) {
        .pause => "Pause",
        .resume_ => "Resume",
        .cancel => "Cancel",
        .dismiss => "Dismiss: take it off this list; no file is changed",
        .move_up => "Move up in the queue",
        .move_down => "Move down in the queue",
        .expand => "Show details",
        .retry => "Retry this transfer using its saved progress; completed items stay completed",
        .close_center => "Close the Transfer Center",
        .show_all => "Open the Transfer Center",
        .clear_done => "Clear Finished: take all that is done, canceled or failed off this list; no file is changed",
    };
    c.gtk_widget_set_tooltip_text(btn, tip);
    _ = c.g_signal_connect_data(btn, "clicked", @ptrCast(&onJobBtn), @ptrCast(ctx), @ptrCast(&JobBtnCtx.free), c.G_CONNECT_DEFAULT);
    return true;
}

pub fn onJobBtn(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(JobBtnCtx, user);
    const self = ctx.view;
    // What was said about the click before this one is over.
    if (ctx.kind == .dismiss or ctx.kind == .clear_done or ctx.kind == .retry) setNote(self, "");
    if (ctx.kind == .expand) {
        // Expansion is view state, kept on the meter so it survives the
        // rebuild that repaints the expander icon.
        const meter = meterOf(ctx, self) orelse return;
        meter.expanded = !meter.expanded;
        self.renderJobs();
        return;
    }
    if (ctx.kind == .close_center) {
        self.jobs_panel.center_open = false;
        self.renderJobs();
        // The focused close button just died with the center.
        self.focusListing();
        return;
    }
    if (ctx.kind == .show_all) {
        // The popover's way to the Transfer Center: it closes itself so
        // the full list is what the user is looking at.
        if (self.jobs_panel.button) |btn| c.gtk_menu_button_popdown(@ptrCast(btn));
        self.jobs_panel.center_open = true;
        self.renderJobs();
        return;
    }
    if (ctx.kind == .clear_done) {
        clearFinished(self);
        return;
    }
    if (ctx.service_token) |token| {
        const service = self.transfer_service orelse return;
        switch (ctx.kind) {
            .move_up => service.moveQueued(token, -1),
            .move_down => service.moveQueued(token, 1),
            .cancel => if (!service.cancel(token)) {
                self.setStatus("could not persist transfer cancellation");
                return;
            },
            .dismiss => _ = dismissToken(self, service, token),
            .pause => service.setPaused(token, true),
            .resume_ => service.setPaused(token, false),
            .retry => if (!jobs.retryAfterAck(self, token)) service.retryMediated(token),
            else => {},
        }
        self.renderJobs();
        return;
    }
    if (ctx.transfer) |t| {
        switch (ctx.kind) {
            .move_up => self.moveTransfer(t, -1),
            .move_down => self.moveTransfer(t, 1),
            .cancel => {
                if (t.token) |token| {
                    const service = self.transfer_service orelse return;
                    if (!service.requestMediatedCancel(token)) {
                        self.setStatus("could not persist transfer cancellation");
                        return;
                    }
                }
                t.x.cancel();
                self.reapTransfers();
            },
            .pause => self.setTransferPaused(t, true),
            .resume_ => self.setTransferPaused(t, false),
            else => {},
        }
        self.renderJobs();
        return;
    }
    if (ctx.copy) |item| {
        switch (ctx.kind) {
            .move_up => self.moveQueuedCopy(item, -1),
            .move_down => self.moveQueuedCopy(item, 1),
            .cancel => self.cancelQueuedCopy(item),
            else => {},
        }
        self.renderJobs();
        return;
    }
    if (ctx.deferred) |item| {
        if (ctx.kind == .cancel) self.cancelDeferredTransfer(item);
        self.renderJobs();
        return;
    }
    const hc = ctx.hc orelse return;
    switch (ctx.kind) {
        .pause => {
            for (self.jobs.items) |j| {
                if (j.hc == hc and j.job == ctx.job) if (j.retry) |retry| {
                    if (self.transfer_service) |service| if (!service.setMediatedPaused(retry.token, true)) {
                        self.setStatus("could not persist transfer pause state");
                        return;
                    };
                };
            }
            self.sendOp(hc, .{ .req = self.nextReq(), .op = "job_pause", .job = ctx.job });
            self.markJob(hc, ctx.job, .paused);
        },
        .resume_ => {
            for (self.jobs.items) |j| {
                if (j.hc == hc and j.job == ctx.job) if (j.retry) |retry| {
                    if (self.transfer_service) |service| if (!service.setMediatedPaused(retry.token, false)) {
                        self.setStatus("could not persist transfer pause state");
                        return;
                    };
                };
            }
            self.sendOp(hc, .{ .req = self.nextReq(), .op = "job_resume", .job = ctx.job });
            self.markJob(hc, ctx.job, .running);
        },
        .cancel => {
            for (self.jobs.items, 0..) |j, i| {
                if (j.hc != hc or j.job != ctx.job) continue;
                if (j.retry) |retry| {
                    const service = self.transfer_service orelse return;
                    if (j.retry_scheduled) {
                        if (!service.cancel(retry.token)) {
                            self.setStatus("could not persist transfer cancellation recovery");
                            return;
                        }
                        self.cancelScheduledRetry(retry.token);
                        jobs.removeJobRow(self, i);
                        self.setStatus("canceling transfer safely; cleaning destination staging data");
                        self.renderJobs();
                        return;
                    }
                    if (!service.requestMediatedCancel(retry.token)) {
                        self.setStatus("could not persist transfer cancellation");
                        return;
                    }
                }
                break;
            }
            self.sendOp(hc, .{ .req = self.nextReq(), .op = "job_cancel", .job = ctx.job });
        },
        .retry => {
            for (self.jobs.items) |j| {
                if (j.hc == hc and j.job == ctx.job) {
                    self.retryCopyJob(j);
                    break;
                }
            }
        },
        .dismiss => for (self.jobs.items, 0..) |j, i| {
            if (j.hc != hc or j.job != ctx.job) continue;
            dismissJob(self, i);
            break;
        },
        .move_up, .move_down, .expand, .close_center, .show_all, .clear_done => {},
    }
    self.renderJobs();
}

/// Say what a click on an X or on "Clear Finished" came to, or take that back.
fn setNote(self: *BrowserView, text: []const u8) void {
    const panel = &self.jobs_panel;
    _ = copyZ(&panel.note_buf, clipUtf8(text, panel.note_buf.len - 1));
    for ([_]?*c.GtkLabel{ panel.pop_note, panel.center_note }) |label| showNote(panel, label orelse continue);
    // The popover may close with the click.
    if (text.len > 0) self.setStatus(std.mem.sliceTo(&panel.note_buf, 0));
}

fn showNote(panel: *const Panel, label: *c.GtkLabel) void {
    c.gtk_label_set_text(label, &panel.note_buf);
    c.gtk_widget_set_visible(@ptrCast(@alignCast(label)), @intFromBool(panel.note_buf[0] != 0));
}

/// Take one entry off the list for good, and say what it was the only word on.
pub fn dismissToken(self: *BrowserView, service: *file_transfers.Service, token: []const u8) file_transfers.Service.Dismissed {
    var words_buf: [700]u8 = undefined;
    const words = service.lastWords(&words_buf, token);
    const came_to = service.dismissMediated(token);
    var buf: [900]u8 = undefined;
    setNote(self, switch (came_to) {
        .gone => if (words.len == 0) "" else std.fmt.bufPrint(&buf, "Taken off the list. {s}", .{words}) catch words,
        .canceling => "Not taken off the list: it is still being canceled, and goes when that is done.",
        .unsaved => "Not taken off the list: its record cannot be written. Is the disk full?",
    });
    return came_to;
}

fn dismissJob(self: *BrowserView, index: usize) void {
    const j = self.jobs.items[index];
    if (j.retry) |retry| {
        if (self.transfer_service) |service| if (dismissToken(self, service, retry.token) != .gone) return;
        self.cancelScheduledRetry(retry.token);
    } else if (j.state == .failed and transfer.Owed.of(j.messageText()) != .nothing) {
        var buf: [900]u8 = undefined;
        setNote(self, std.fmt.bufPrint(&buf, "Taken off the list. {s}", .{j.messageText()}) catch j.messageText());
    }
    jobs.removeJobRow(self, index);
}

/// What "Clear Finished" did with the entries, and why some are still there.
const Cleared = struct {
    gone: usize = 0,
    canceling: usize = 0,
    unsaved: usize = 0,
    owed: usize = 0,
    /// The one that is named of those left for the user. Its record stays.
    name: []const u8 = "",
    worst: transfer.Owed = .nothing,

    fn count(self: *Cleared, came_to: file_transfers.Service.Dismissed) void {
        switch (came_to) {
            .gone => self.gone += 1,
            .canceling => self.canceling += 1,
            .unsaved => self.unsaved += 1,
        }
    }

    fn leave(self: *Cleared, name: []const u8, owed: transfer.Owed) void {
        if (@intFromEnum(owed) > @intFromEnum(self.worst)) {
            self.name = name;
            self.worst = owed;
        }
        self.owed += 1;
    }

    fn note(self: Cleared, buf: []u8) []const u8 {
        var w = std.Io.Writer.fixed(buf);
        if (self.owed == 1) w.print("{s} stays in the list: {s}. Retry it, or take it off with its X. ", .{ self.name, self.worst.why() }) catch {};
        if (self.owed > 1) w.print("{d} stay in the list because they need you. {s}: {s}. Retry them, or take each off with its X. ", .{ self.owed, self.name, self.worst.why() }) catch {};
        if (self.canceling > 0) w.print("{d} still being canceled. ", .{self.canceling}) catch {};
        if (self.unsaved > 0) w.print("{d} not taken off: the records cannot be written. Is the disk full? ", .{self.unsaved}) catch {};
        if (w.buffered().len == 0 and self.gone == 0) w.writeAll("Nothing in the list is over yet.") catch {};
        return std.mem.trimEnd(u8, w.buffered(), " ");
    }
};

/// Take everything that is over off the list in one go, save what the user has
/// to see to and only its entry tells him.
pub fn clearFinished(self: *BrowserView) void {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cleared: Cleared = .{};
    if (self.transfer_service) |service| {
        for (service.rows(a, @ptrCast(self)) catch &.{}) |d| {
            if (transfer.active(d.state)) continue;
            if (d.owed != .nothing) cleared.leave(d.label, d.owed) else cleared.count(service.dismissMediated(d.token));
        }
    }
    var i: usize = 0;
    while (i < self.jobs.items.len) {
        const j = self.jobs.items[i];
        if (!j.terminal() or j.retry_scheduled or jobs.copySuccessorActive(self, j)) {
            i += 1;
            continue;
        }
        var owed: transfer.Owed = if (j.state == .failed) .of(j.messageText()) else .nothing;
        var came_to: file_transfers.Service.Dismissed = .gone;
        if (j.retry) |retry| if (self.transfer_service) |service| {
            if (owed == .nothing) owed = service.owedTo(retry.token);
            if (owed == .nothing) came_to = service.dismissMediated(retry.token);
        };
        if (owed != .nothing) cleared.leave(j.label, owed) else cleared.count(came_to);
        if (owed != .nothing or came_to != .gone) {
            i += 1;
            continue;
        }
        if (j.retry) |retry| self.cancelScheduledRetry(retry.token);
        jobs.removeJobRow(self, i);
    }
    if (cleared.gone > 0) self.setStatusFmt("{d} taken off the list of transfers", .{cleared.gone});
    var buf: [900]u8 = undefined;
    setNote(self, cleared.note(&buf));
    self.renderJobs();
}

/// Public entry for the View menu's Transfer Center check.
pub fn toggleTransferCenter(self: *BrowserView) void {
    self.jobs_panel.center_open = !self.jobs_panel.center_open;
    self.renderJobs();
}

/// Ctrl+Shift+J: open or close the header popover. The button shows
/// for as long as the popover is open, even with nothing in it.
pub fn togglePopover(self: *BrowserView) void {
    const panel = &self.jobs_panel;
    // A face without the header button keeps the chord useful.
    const btn = panel.button orelse return toggleTransferCenter(self);
    if (panel.popoverOpen()) {
        c.gtk_menu_button_popdown(@ptrCast(btn));
        return;
    }
    c.gtk_widget_set_visible(btn, 1);
    c.gtk_menu_button_popup(@ptrCast(btn));
}

/// The meter a button belongs to, from the identity it carries.
fn meterOf(ctx: *JobBtnCtx, self: *BrowserView) ?*Meter {
    return self.jobs_panel.find(ctx.meter_key);
}

fn identityCtx(self: *BrowserView, row: Row, kind: @FieldType(JobBtnCtx, "kind")) JobBtnCtx {
    var ctx: JobBtnCtx = .{
        .allocator = self.allocator,
        .view = self,
        .hc = row.hc,
        .job = row.key.job,
        .transfer = row.transfer,
        .copy = row.copy,
        .deferred = row.deferred,
        .service_token = if (row.key.kind == .durable) (self.allocator.dupe(u8, row.key.token) catch null) else null,
        .meter_key = row.key,
        .kind = kind,
    };
    if (row.key.token.len > 0) {
        ctx.meter_token = self.allocator.dupe(u8, row.key.token) catch null;
        if (ctx.meter_token) |token| ctx.meter_key.token = token;
    }
    return ctx;
}

fn drawSpark(_: ?*c.GtkDrawingArea, cr: ?*c.cairo_t, width: c_int, height: c_int, user: c.gpointer) callconv(.c) void {
    const spark: *Spark = @ptrCast(@alignCast(user.?));
    const samples = spark.values[0..spark.len];
    const peak = spark.peak;
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    // Baseline so an idle spark still reads as a chart, not a box.
    c.cairo_set_line_width(cr, 1.0);
    c.cairo_set_source_rgba(cr, 0.5, 0.5, 0.55, 0.35);
    c.cairo_move_to(cr, 0, h - 0.5);
    c.cairo_line_to(cr, w, h - 0.5);
    c.cairo_stroke(cr);
    if (samples.len < 2 or peak == 0) return;
    const step = w / @as(f64, @floatFromInt(progress.HISTORY_LEN - 1));
    const top: f64 = @floatFromInt(peak);
    // Area fill under the line, then the line with its newest point
    // emphasized.
    c.cairo_move_to(cr, 0, h - 1);
    for (samples, 0..) |value, i| {
        const x = @as(f64, @floatFromInt(i)) * step;
        const y = h - 1 - (@as(f64, @floatFromInt(value)) / top) * (h - 3);
        c.cairo_line_to(cr, x, y);
    }
    c.cairo_line_to(cr, @as(f64, @floatFromInt(samples.len - 1)) * step, h - 1);
    c.cairo_close_path(cr);
    paintColor(.accent, cr, 0.18);
    c.cairo_fill(cr);
    paintColor(.accent, cr, 0.9);
    for (samples, 0..) |value, i| {
        const x = @as(f64, @floatFromInt(i)) * step;
        const y = h - 1 - (@as(f64, @floatFromInt(value)) / top) * (h - 3);
        if (i == 0) c.cairo_move_to(cr, x, y) else c.cairo_line_to(cr, x, y);
    }
    c.cairo_stroke(cr);
}

fn roundedRect(cr: ?*c.cairo_t, x: f64, y: f64, w: f64, h: f64, r: f64) void {
    const rr = @min(r, @min(w, h) / 2);
    c.cairo_new_sub_path(cr);
    c.cairo_arc(cr, x + w - rr, y + rr, rr, -std.math.pi / 2.0, 0);
    c.cairo_arc(cr, x + w - rr, y + h - rr, rr, 0, std.math.pi / 2.0);
    c.cairo_arc(cr, x + rr, y + h - rr, rr, std.math.pi / 2.0, std.math.pi);
    c.cairo_arc(cr, x + rr, y + rr, rr, std.math.pi, std.math.pi * 1.5);
    c.cairo_close_path(cr);
}

fn drawBar(_: ?*c.GtkDrawingArea, cr: ?*c.cairo_t, width: c_int, height: c_int, user: c.gpointer) callconv(.c) void {
    const bar: *BarData = @ptrCast(@alignCast(user.?));
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    // Track.
    c.cairo_set_source_rgba(cr, 0.5, 0.5, 0.55, 0.22);
    roundedRect(cr, 0, 0, w, h, h / 2);
    c.cairo_fill(cr);
    const frac = std.math.clamp(bar.fraction, 0.0, 1.0);
    if (frac <= 0) return;
    const fill_w = @max(h, w * frac);
    // Resumed prefix, dimmer: the part this run did not have to move.
    const resumed = std.math.clamp(bar.resumed, 0.0, frac);
    if (resumed > 0.01) {
        paintColor(bar.kind, cr, 0.45);
        roundedRect(cr, 0, 0, @max(h, w * resumed), h, h / 2);
        c.cairo_fill(cr);
        paintColor(bar.kind, cr, 1.0);
        // Fresh progress continues from the resumed prefix; keep one
        // rounded capsule by overdrawing from just before it.
        roundedRect(cr, @max(0, w * resumed - h), 0, fill_w - @max(0, w * resumed - h), h, h / 2);
        c.cairo_fill(cr);
    } else {
        paintColor(bar.kind, cr, 1.0);
        roundedRect(cr, 0, 0, fill_w, h, h / 2);
        c.cairo_fill(cr);
    }
}

fn drawRing(_: ?*c.GtkDrawingArea, cr: ?*c.cairo_t, width: c_int, height: c_int, user: c.gpointer) callconv(.c) void {
    const ring: *RingData = @ptrCast(@alignCast(user.?));
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    const cx = w / 2;
    const cy = h / 2;
    const radius = @min(w, h) / 2 - 1.5;
    c.cairo_set_line_width(cr, 2.5);
    c.cairo_set_source_rgba(cr, 0.5, 0.5, 0.55, 0.25);
    c.cairo_arc(cr, cx, cy, radius, 0, std.math.pi * 2);
    c.cairo_stroke(cr);
    paintColor(ring.kind, cr, 1.0);
    const start = -std.math.pi / 2.0;
    if (ring.indeterminate) {
        c.cairo_arc(cr, cx, cy, radius, start, start + std.math.pi * 0.6);
        c.cairo_stroke(cr);
    } else {
        const frac = std.math.clamp(ring.fraction, 0.0, 1.0);
        if (frac > 0.005) {
            c.cairo_arc(cr, cx, cy, radius, start, start + std.math.pi * 2 * frac);
            c.cairo_stroke(cr);
        }
    }
    if (ring.attention) |kind| {
        // The dot sits on the ring's upper-right shoulder, inside the box.
        const dot = @max(2.0, radius * 0.38);
        paintColor(kind, cr, 1.0);
        c.cairo_arc(cr, w - dot, dot, dot, 0, std.math.pi * 2);
        c.cairo_fill(cr);
    }
}

/// One-time CSS for the cards, the badge pill and the button's pulse.
fn ensurePanelCss() void {
    const css =
        ".job-badge { padding: 1px 8px; border-radius: 10px; font-size: 0.85em; " ++
        "background: alpha(currentColor, 0.12); }\n" ++
        ".xfer-card { background: alpha(currentColor, 0.05); border-radius: 8px; " ++
        "border: 1px solid alpha(currentColor, 0.08); padding: 6px 10px 5px 10px; }\n" ++
        ".xfer-card-dim { background: transparent; border-color: transparent; " ++
        "padding-top: 1px; padding-bottom: 1px; }\n" ++
        ".xfer-name { font-weight: 600; }\n" ++
        "@keyframes xfer-pulse { from { background-color: alpha(@accent_bg_color, 0.55); } " ++
        "to { background-color: transparent; } }\n" ++
        "menubutton.xfer-pulse > button { animation: xfer-pulse 0.8s ease-out 2; }\n";
    cssutil.install("browser_jobpanel", null, css);
}

/// Swap the Adwaita color class on a widget (the classes are mutually
/// exclusive, so all candidates are cleared first).
fn setColorClass(widget: *c.GtkWidget, class: [*:0]const u8) void {
    const candidates = [_][*:0]const u8{ "success", "warning", "error", "accent", "dim-label" };
    for (candidates) |cl| c.gtk_widget_remove_css_class(widget, cl);
    c.gtk_widget_add_css_class(widget, class);
}

/// The bar/ring paint for a row's state.
fn barKind(row: Row, meter: *const Meter) PaintKind {
    return switch (row.state) {
        .failed => .err,
        .paused, .queued, .waiting_retry => .dim,
        .running => if (meter.status.stalled) .warn else .accent,
        else => .accent,
    };
}

/// Whether the row can say how far along it is.
fn progressKnown(row: Row) bool {
    return !row.active() or row.total > 0 or row.frac_hint > 0 or row.files_total > 0;
}

/// A popover card's sentence ("Copying 312 items to archdev").
fn rowTitle(buf: []u8, row: Row) []const u8 {
    const items: usize = if (row.key.kind == .batch) row.files_total else 1;
    // A daemon job's name carries its own verb ("copy big-video.bin");
    // the source's basename is the thing being moved.
    const name = if (row.key.kind != .batch and row.src.len > 0)
        std.fs.path.basename(row.src)
    else if (row.name.len > 0) row.name else row.label;
    return xferlist.title(buf, row.kind(), row.state, name, items, displayHost(row.dest_host));
}

/// Write every dynamic part of a card into `card`'s widgets (one
/// surface's build of `meter`). Shared by every build and refresh of
/// both surfaces, so they can never drift.
fn applyRow(row: Row, meter: *Meter, card: *Card) void {
    const look = stateLook(row.state, meter.status.stalled);
    if (card.title_label) |label| {
        var buf: [256]u8 = undefined;
        var z: [256:0]u8 = undefined;
        c.gtk_label_set_text(label, copyZ(&z, rowTitle(&buf, row)));
    }
    if (card.name_label) |label| {
        var z: [512:0]u8 = undefined;
        c.gtk_label_set_text(label, copyZ(&z, if (row.name.len > 0) row.name else row.label));
    }
    if (card.dest_label) |label| {
        var buf: [512]u8 = undefined;
        var z: [512:0]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        if (row.dest_dir.len > 0) {
            if (row.dest_host.len > 0) {
                w.print("→ {s}:{s}", .{ displayHost(row.dest_host), row.dest_dir }) catch {};
            } else {
                w.print("→ This computer:{s}", .{row.dest_dir}) catch {};
            }
        }
        c.gtk_label_set_text(label, copyZ(&z, w.buffered()));
    }
    if (card.route_label) |label| {
        var buf: [1024]u8 = undefined;
        var z: [1024:0]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        if (row.src.len > 0) w.print("{s} ", .{row.src}) catch {};
        if (row.dst.len > 0) w.print("→ {s}", .{row.dst}) catch {};
        c.gtk_label_set_text(label, copyZ(&z, w.buffered()));
        c.gtk_widget_set_visible(@ptrCast(@alignCast(label)), if (w.buffered().len > 0) 1 else 0);
    }
    if (card.state_icon) |icon| {
        c.gtk_image_set_from_icon_name(@ptrCast(icon), look.icon);
        setColorClass(icon, look.class);
    }
    if (card.ring_data) |data| {
        data.fraction = fraction(row);
        data.indeterminate = !progressKnown(row);
        data.kind = barKind(row, meter);
        if (card.ring) |ring| c.gtk_widget_queue_draw(ring);
    }
    if (card.badge_label) |badge| {
        if (linkBadge(row)) |bd| {
            c.gtk_label_set_text(badge, bd.text);
            setColorClass(@ptrCast(@alignCast(badge)), bd.class);
            c.gtk_widget_add_css_class(@ptrCast(@alignCast(badge)), "job-badge");
            c.gtk_widget_set_visible(@ptrCast(@alignCast(badge)), 1);
        } else {
            c.gtk_widget_set_visible(@ptrCast(@alignCast(badge)), 0);
        }
    }
    if (card.stats_label) |label| {
        var buf: [160]u8 = undefined;
        var z: [192:0]u8 = undefined;
        c.gtk_label_set_text(label, copyZ(&z, statsText(&buf, row, meter)));
        setColorClass(@ptrCast(@alignCast(label)), switch (row.state) {
            .running => if (meter.status.stalled) "warning" else "dim-label",
            .waiting_retry => "warning",
            .failed => "error",
            else => "dim-label",
        });
    }
    if (card.bar_data) |bar| {
        bar.fraction = fraction(row);
        const resumed = @max(meter.resumed_from, row.resumed_from);
        bar.resumed = if (row.total > 0 and resumed > 0)
            @as(f64, @floatFromInt(resumed)) / @as(f64, @floatFromInt(row.total))
        else
            0;
        bar.kind = barKind(row, meter);
        if (card.bar) |bar_widget| c.gtk_widget_queue_draw(bar_widget);
    }
    if (card.chip_resumed) |chip| {
        const resumed = @max(meter.resumed_from, row.resumed_from);
        if (resumed > 0 and row.active()) {
            var size_buf: [48:0]u8 = undefined;
            var z: [64:0]u8 = undefined;
            var buf: [64]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "resumed at {s}", .{fmtSize(&size_buf, resumed)}) catch "resumed";
            c.gtk_label_set_text(@ptrCast(@alignCast(chip)), copyZ(&z, text));
            c.gtk_widget_set_visible(chip, 1);
        } else {
            c.gtk_widget_set_visible(chip, 0);
        }
    }
    if (card.cur_label) |label| {
        var buf: [512]u8 = undefined;
        var z: [512:0]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        if (row.state == .running) {
            if (row.current_file) |file| {
                if (row.files_total > 1 or row.key.kind == .batch) {
                    w.print("{d} of {d} — {s}", .{
                        @min(row.files_done + 1, row.files_total), row.files_total, std.fs.path.basename(file),
                    }) catch {};
                } else if (!std.mem.eql(u8, std.fs.path.basename(file), row.name)) {
                    w.print("{s}", .{std.fs.path.basename(file)}) catch {};
                }
            } else if (row.files_total > 1) {
                w.print("{d} of {d} files", .{ @min(row.files_done + 1, row.files_total), row.files_total }) catch {};
            }
        }
        const text = w.buffered();
        c.gtk_label_set_text(label, copyZ(&z, text));
        c.gtk_widget_set_visible(@ptrCast(@alignCast(label)), if (text.len > 0) 1 else 0);
    }
    if (card.msg_label) |label| {
        var z: [512:0]u8 = undefined;
        c.gtk_label_set_text(label, copyZ(&z, row.message));
        c.gtk_widget_set_visible(@ptrCast(@alignCast(label)), if (row.message.len > 0) 1 else 0);
        c.gtk_widget_set_tooltip_text(@ptrCast(@alignCast(label)), if (row.message.len > 0) &z else null);
    }
    if (card.spark_data) |data| data.take(&meter.sampler);
    if (card.spark) |spark| c.gtk_widget_queue_draw(spark);
}

/// Owned by the card's right-click gesture: the full endpoint paths a
/// poweruser copies out. The menu items get their own root-owned copy
/// so a mid-popup rebuild cannot dangle them.
const CardMenuCtx = struct {
    allocator: std.mem.Allocator,
    view: *BrowserView,
    card: *c.GtkWidget,
    src: []u8,
    dst: []u8,

    fn free(user: ?*anyopaque, closure: ?*anyopaque) callconv(.c) void {
        _ = closure;
        const ctx = cast.userData(CardMenuCtx, user);
        ctx.allocator.free(ctx.src);
        ctx.allocator.free(ctx.dst);
        ctx.allocator.destroy(ctx);
    }
};

/// One menu invocation's payload, owned by the classicmenu Root.
const CardMenuItemCtx = struct {
    allocator: std.mem.Allocator,
    path: []u8,
    card: *c.GtkWidget,

    fn cleanup(user: ?*anyopaque) callconv(.c) void {
        const ctx = cast.userData(CardMenuItemCtx, user);
        ctx.allocator.free(ctx.path);
        ctx.allocator.destroy(ctx);
    }
};

fn onCardCopyPath(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx: *CardMenuItemCtx = @ptrCast(@alignCast(user.?));
    clipboard.copyText(ctx.allocator, ctx.card, ctx.path);
}

fn cardMenuItem(root: *classicmenu.Root, m: classicmenu.Menu, ctx: *const CardMenuCtx, label: [*:0]const u8, path: []const u8) void {
    if (path.len == 0) return;
    const item_ctx = ctx.allocator.create(CardMenuItemCtx) catch return;
    const path_owned = ctx.allocator.dupe(u8, path) catch {
        ctx.allocator.destroy(item_ctx);
        return;
    };
    item_ctx.* = .{ .allocator = ctx.allocator, .path = path_owned, .card = ctx.card };
    root.own(&CardMenuItemCtx.cleanup, @ptrCast(item_ctx));
    m.item(label, &onCardCopyPath, @ptrCast(item_ctx));
}

fn onCardMenu(gesture: ?*c.GtkGestureClick, _: c.gint, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
    _ = gesture;
    const ctx = cast.userData(CardMenuCtx, user);
    const root = ctx.view.newMenu() orelse return;
    const m = root.top();
    cardMenuItem(root, m, ctx, "Copy Source Path", ctx.src);
    cardMenuItem(root, m, ctx, "Copy Destination Path", ctx.dst);
    _ = root.popupVia(ctx.card, ctx.view.root_box, x, y);
}

/// Full endpoints stay reachable from a card: a tooltip, plus (when
/// `menu`) the right-click copy menu.
fn attachEndpoints(self: *BrowserView, card: *c.GtkWidget, row: Row, menu: bool) void {
    if (row.src.len == 0 and row.dst.len == 0) return;
    var tip_buf: [1024]u8 = undefined;
    var tip_z: [1024:0]u8 = undefined;
    var w = std.Io.Writer.fixed(&tip_buf);
    if (row.src.len > 0) w.print("{s}", .{row.src}) catch {};
    if (row.dst.len > 0) w.print("\n→ {s}", .{row.dst}) catch {};
    c.gtk_widget_set_tooltip_text(card, copyZ(&tip_z, w.buffered()));
    if (!menu) return;
    const ctx = self.allocator.create(CardMenuCtx) catch return;
    const src_owned = self.allocator.dupe(u8, row.src) catch {
        self.allocator.destroy(ctx);
        return;
    };
    const dst_owned = self.allocator.dupe(u8, row.dst) catch {
        self.allocator.free(src_owned);
        self.allocator.destroy(ctx);
        return;
    };
    ctx.* = .{ .allocator = self.allocator, .view = self, .card = card, .src = src_owned, .dst = dst_owned };
    const click = c.gtk_gesture_click_new();
    c.gtk_gesture_single_set_button(@ptrCast(click), 3);
    _ = c.g_signal_connect_data(click, "pressed", @ptrCast(&onCardMenu), @ptrCast(ctx), @ptrCast(&CardMenuCtx.free), c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(card, @ptrCast(click));
}

/// One Transfer Center card: name-first head line, byte-driven bar
/// with the resumed prefix shaded, a live second line for tree
/// progress and throughput, and a full-sentence message when the row
/// has something to say.
fn buildCard(self: *BrowserView, parent: *c.GtkWidget, row: Row, meter: *Meter) void {
    ensurePanelCss();
    const card = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2);
    c.gtk_widget_add_css_class(card, "xfer-card");
    const settled = row.state == .finished or row.state == .canceled;
    if (settled) c.gtk_widget_add_css_class(card, "xfer-card-dim");
    if (row.batch_child) c.gtk_widget_set_margin_start(card, 26);
    attachEndpoints(self, card.?, row, true);

    const head = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 7);
    if (row.key.kind == .batch)
        jobsButton(self, head, if (meter.expanded) "pan-down-symbolic" else "pan-end-symbolic", identityCtx(self, row, .expand));

    const icon = c.gtk_image_new();
    c.gtk_box_append(@ptrCast(head), icon);

    const name = c.gtk_label_new("");
    c.gtk_label_set_xalign(@ptrCast(name), 0);
    c.gtk_label_set_ellipsize(@ptrCast(name), c.PANGO_ELLIPSIZE_END);
    c.gtk_widget_add_css_class(name, "xfer-name");
    c.gtk_box_append(@ptrCast(head), name);

    const dest = c.gtk_label_new("");
    c.gtk_label_set_xalign(@ptrCast(dest), 0);
    c.gtk_widget_set_hexpand(dest, 1);
    c.gtk_label_set_ellipsize(@ptrCast(dest), c.PANGO_ELLIPSIZE_MIDDLE);
    c.gtk_widget_add_css_class(dest, "dim-label");
    c.gtk_box_append(@ptrCast(head), dest);

    const badge = c.gtk_label_new("");
    c.gtk_widget_add_css_class(badge, "job-badge");
    c.gtk_widget_set_valign(badge, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_visible(badge, 0);
    c.gtk_box_append(@ptrCast(head), badge);

    const stats = c.gtk_label_new("");
    c.gtk_label_set_xalign(@ptrCast(stats), 1);
    c.gtk_widget_add_css_class(stats, "numeric");
    c.gtk_widget_add_css_class(stats, "dim-label");
    c.gtk_box_append(@ptrCast(head), stats);

    if (row.controls.reorder) {
        jobsButton(self, head, "go-up-symbolic", identityCtx(self, row, .move_up));
        jobsButton(self, head, "go-down-symbolic", identityCtx(self, row, .move_down));
    }
    if (row.controls.unpause)
        jobsButton(self, head, "media-playback-start-symbolic", identityCtx(self, row, .resume_));
    if (row.controls.pause)
        jobsButton(self, head, "media-playback-pause-symbolic", identityCtx(self, row, .pause));
    if (row.controls.retry)
        jobsButton(self, head, "view-refresh-symbolic", identityCtx(self, row, .retry));
    if (row.controls.cancel)
        jobsButton(self, head, "process-stop-symbolic", identityCtx(self, row, .cancel));
    const dismiss = if (row.controls.dismiss) jobsButtonIn(self, head.?, "window-close-symbolic", identityCtx(self, row, .dismiss)) else null;
    c.gtk_box_append(@ptrCast(card), head);

    var bar: ?*c.GtkWidget = null;
    var bar_data: ?*BarData = null;
    if (row.active()) {
        bar = c.gtk_drawing_area_new();
        c.gtk_widget_set_size_request(bar, -1, 5);
        c.gtk_widget_set_hexpand(bar, 1);
        c.gtk_widget_set_margin_top(bar, 1);
        c.gtk_widget_set_margin_bottom(bar, 1);
        bar_data = self.allocator.create(BarData) catch null;
        if (bar_data) |data| {
            data.* = .{ .allocator = self.allocator };
            c.gtk_drawing_area_set_draw_func(@ptrCast(bar), @ptrCast(&drawBar), @ptrCast(data), @ptrCast(cast.destroyCtx(BarData)));
        }
        c.gtk_box_append(@ptrCast(card), bar);
    }

    var chip_resumed: ?*c.GtkWidget = null;
    var cur: ?*c.GtkWidget = null;
    var spark: ?*c.GtkWidget = null;
    var spark_data: ?*Spark = null;
    if (row.active()) {
        const detail = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 10);
        chip_resumed = c.gtk_label_new("");
        c.gtk_widget_add_css_class(chip_resumed, "job-badge");
        c.gtk_widget_add_css_class(chip_resumed, "accent");
        c.gtk_widget_add_css_class(chip_resumed, "caption");
        c.gtk_widget_set_valign(chip_resumed, c.GTK_ALIGN_CENTER);
        c.gtk_widget_set_visible(chip_resumed, 0);
        c.gtk_box_append(@ptrCast(detail), chip_resumed);

        cur = c.gtk_label_new("");
        c.gtk_label_set_xalign(@ptrCast(@alignCast(cur)), 0);
        c.gtk_widget_set_hexpand(cur, 1);
        c.gtk_label_set_ellipsize(@ptrCast(@alignCast(cur)), c.PANGO_ELLIPSIZE_START);
        c.gtk_widget_add_css_class(cur, "dim-label");
        c.gtk_widget_add_css_class(cur, "caption");
        c.gtk_widget_add_css_class(cur, "numeric");
        c.gtk_box_append(@ptrCast(detail), cur);

        if (row.state == .running) {
            spark = c.gtk_drawing_area_new();
            c.gtk_widget_set_size_request(spark, SPARK_W, SPARK_H);
            c.gtk_widget_set_valign(spark, c.GTK_ALIGN_CENTER);
            c.gtk_widget_set_tooltip_text(spark, "Recent throughput");
            spark_data = self.allocator.create(Spark) catch null;
            if (spark_data) |data| {
                data.* = .{ .allocator = self.allocator };
                data.take(&meter.sampler);
                c.gtk_drawing_area_set_draw_func(@ptrCast(spark), @ptrCast(&drawSpark), @ptrCast(data), @ptrCast(cast.destroyCtx(Spark)));
            }
            c.gtk_box_append(@ptrCast(detail), spark);
        }
        c.gtk_box_append(@ptrCast(card), detail);
    }

    var msg: ?*c.GtkWidget = null;
    if (row.state == .failed or row.state == .canceled or
        (row.state == .queued and row.message.len > 0))
    {
        msg = c.gtk_label_new("");
        c.gtk_label_set_xalign(@ptrCast(@alignCast(msg)), 0);
        c.gtk_label_set_ellipsize(@ptrCast(@alignCast(msg)), c.PANGO_ELLIPSIZE_END);
        c.gtk_label_set_selectable(@ptrCast(@alignCast(msg)), 1);
        c.gtk_widget_add_css_class(msg, "caption");
        c.gtk_widget_add_css_class(msg, if (row.state == .failed) "error" else "dim-label");
        c.gtk_widget_set_visible(msg, 0);
        c.gtk_box_append(@ptrCast(card), msg);
    }

    c.gtk_box_append(@ptrCast(parent), card);

    meter.center = .{
        .state_icon = icon,
        .name_label = @ptrCast(@alignCast(name)),
        .dest_label = @ptrCast(@alignCast(dest)),
        .stats_label = @ptrCast(@alignCast(stats)),
        .badge_label = @ptrCast(@alignCast(badge)),
        .chip_resumed = chip_resumed,
        .cur_label = if (cur) |widget| @ptrCast(@alignCast(widget)) else null,
        .msg_label = if (msg) |widget| @ptrCast(@alignCast(widget)) else null,
        .bar = bar,
        .bar_data = bar_data,
        .spark = spark,
        .spark_data = spark_data,
        .dismiss = dismiss,
    };
    applyRow(row, meter, &meter.center);
}

/// A drawing area painting `drawRing`, with its data owned by the area.
fn newRing(self: *BrowserView, px: c_int) struct { widget: *c.GtkWidget, data: ?*RingData } {
    const ring = c.gtk_drawing_area_new().?;
    c.gtk_widget_set_size_request(ring, px, px);
    c.gtk_widget_set_valign(ring, c.GTK_ALIGN_CENTER);
    const data = self.allocator.create(RingData) catch return .{ .widget = ring, .data = null };
    data.* = .{ .allocator = self.allocator };
    c.gtk_drawing_area_set_draw_func(@ptrCast(ring), @ptrCast(&drawRing), @ptrCast(data), @ptrCast(cast.destroyCtx(RingData)));
    return .{ .widget = ring, .data = data };
}

/// A bar drawing area painting `drawBar`, its data owned by the area.
fn newBar(self: *BrowserView) struct { widget: *c.GtkWidget, data: ?*BarData } {
    const bar = c.gtk_drawing_area_new().?;
    c.gtk_widget_set_size_request(bar, -1, 5);
    c.gtk_widget_set_hexpand(bar, 1);
    c.gtk_widget_set_margin_top(bar, 1);
    c.gtk_widget_set_margin_bottom(bar, 1);
    const data = self.allocator.create(BarData) catch return .{ .widget = bar, .data = null };
    data.* = .{ .allocator = self.allocator };
    c.gtk_drawing_area_set_draw_func(@ptrCast(bar), @ptrCast(&drawBar), @ptrCast(data), @ptrCast(cast.destroyCtx(BarData)));
    return .{ .widget = bar, .data = data };
}

/// A caption label: left-aligned, dim unless the caller recolors it.
fn captionLabel(ellipsize: c.PangoEllipsizeMode) *c.GtkWidget {
    const label = c.gtk_label_new("").?;
    c.gtk_label_set_xalign(@ptrCast(label), 0);
    c.gtk_label_set_ellipsize(@ptrCast(label), ellipsize);
    c.gtk_widget_add_css_class(label, "caption");
    c.gtk_widget_add_css_class(label, "dim-label");
    return label;
}

/// One popover card: state icon (a progress ring while running), the
/// title and the row's controls; the route; a bar for live and failed
/// work; the numbers; and the row's message when it has one.
fn buildPopCard(self: *BrowserView, parent: *c.GtkWidget, row: Row, meter: *Meter) void {
    ensurePanelCss();
    const card = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 3).?;
    c.gtk_widget_add_css_class(card, "xfer-card");
    if (row.state == .finished or row.state == .canceled) c.gtk_widget_add_css_class(card, "xfer-card-dim");
    // The copy menu stays in the Transfer Center: a menu popped from
    // inside this autohide popover would close it.
    attachEndpoints(self, card, row, false);
    var out: Card = .{};

    const head = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 7);
    if (row.state == .running) {
        const ring = newRing(self, 16);
        out.ring = ring.widget;
        out.ring_data = ring.data;
        c.gtk_box_append(@ptrCast(head), ring.widget);
    } else {
        const icon = c.gtk_image_new();
        out.state_icon = icon;
        c.gtk_box_append(@ptrCast(head), icon);
    }
    const title = c.gtk_label_new("");
    c.gtk_label_set_xalign(@ptrCast(title), 0);
    c.gtk_widget_set_hexpand(title, 1);
    c.gtk_label_set_ellipsize(@ptrCast(title), c.PANGO_ELLIPSIZE_END);
    c.gtk_widget_add_css_class(title, "xfer-name");
    c.gtk_box_append(@ptrCast(head), title);
    out.title_label = @ptrCast(@alignCast(title));
    const badge = c.gtk_label_new("");
    c.gtk_widget_add_css_class(badge, "job-badge");
    c.gtk_widget_set_valign(badge, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_visible(badge, 0);
    c.gtk_box_append(@ptrCast(head), badge);
    out.badge_label = @ptrCast(@alignCast(badge));
    // Reordering stays in the Transfer Center; the popover carries the
    // controls that change what a transfer is doing.
    if (row.controls.unpause)
        jobsButton(self, head, "media-playback-start-symbolic", identityCtx(self, row, .resume_));
    if (row.controls.pause)
        jobsButton(self, head, "media-playback-pause-symbolic", identityCtx(self, row, .pause));
    if (row.controls.retry)
        jobsButton(self, head, "view-refresh-symbolic", identityCtx(self, row, .retry));
    if (row.controls.cancel)
        jobsButton(self, head, "process-stop-symbolic", identityCtx(self, row, .cancel));
    if (row.controls.dismiss)
        out.dismiss = jobsButtonIn(self, head.?, "window-close-symbolic", identityCtx(self, row, .dismiss));
    c.gtk_box_append(@ptrCast(card), head);

    const route = captionLabel(c.PANGO_ELLIPSIZE_MIDDLE);
    c.gtk_box_append(@ptrCast(card), route);
    out.route_label = @ptrCast(@alignCast(route));

    if (row.active() or row.state == .failed) {
        const bar = newBar(self);
        out.bar = bar.widget;
        out.bar_data = bar.data;
        c.gtk_box_append(@ptrCast(card), bar.widget);
    }

    const stats = captionLabel(c.PANGO_ELLIPSIZE_END);
    c.gtk_widget_add_css_class(stats, "numeric");
    c.gtk_box_append(@ptrCast(card), stats);
    out.stats_label = @ptrCast(@alignCast(stats));

    if (row.state == .failed or row.state == .canceled or
        (row.state == .queued and row.message.len > 0))
    {
        const msg = captionLabel(c.PANGO_ELLIPSIZE_END);
        c.gtk_label_set_wrap(@ptrCast(msg), 1);
        c.gtk_label_set_wrap_mode(@ptrCast(msg), c.PANGO_WRAP_WORD_CHAR);
        c.gtk_label_set_lines(@ptrCast(msg), 3);
        c.gtk_label_set_selectable(@ptrCast(msg), 1);
        if (row.state == .failed) setColorClass(msg, "error");
        c.gtk_widget_set_visible(msg, 0);
        c.gtk_box_append(@ptrCast(card), msg);
        out.msg_label = @ptrCast(@alignCast(msg));
    }

    c.gtk_box_append(@ptrCast(parent), card);
    meter.pop = out;
    applyRow(row, meter, &meter.pop);
}

/// The header button: a progress ring that opens the transfers
/// popover. Hidden while there is nothing to show, so an idle toolbar
/// is exactly what it was before transfers existed.
pub fn buildButton(self: *BrowserView, bar: *c.GtkWidget) void {
    ensurePanelCss();
    const panel = &self.jobs_panel;
    const btn = c.gtk_menu_button_new().?;
    c.gtk_menu_button_set_has_frame(@ptrCast(btn), 0);
    c.gtk_widget_add_css_class(btn, "flat");
    c.gtk_widget_set_can_focus(btn, 0);
    c.gtk_widget_set_tooltip_text(btn, "Transfers");
    const ring = newRing(self, 16);
    c.gtk_menu_button_set_child(@ptrCast(btn), ring.widget);

    const popover = c.gtk_popover_new().?;
    const content = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 8);
    c.gtk_widget_set_size_request(content, POP_WIDTH, -1);

    const header = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 10);
    const title = c.gtk_label_new("Transfers");
    c.gtk_widget_add_css_class(title, "heading");
    c.gtk_box_append(@ptrCast(header), title);
    const summary = c.gtk_label_new("");
    c.gtk_label_set_xalign(@ptrCast(summary), 0);
    c.gtk_widget_set_hexpand(summary, 1);
    c.gtk_label_set_ellipsize(@ptrCast(summary), c.PANGO_ELLIPSIZE_END);
    c.gtk_widget_add_css_class(summary, "dim-label");
    c.gtk_box_append(@ptrCast(header), summary);
    const clear = jobsButtonIn(self, header, "edit-clear-all-symbolic", identityCtx(self, .{ .key = .{ .kind = .batch }, .label = "", .state = .finished }, .clear_done));
    c.gtk_box_append(@ptrCast(content), header);
    const note = noteLabel();
    c.gtk_box_append(@ptrCast(content), note);

    const scroller = c.gtk_scrolled_window_new();
    c.gtk_scrolled_window_set_policy(@ptrCast(scroller), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_propagate_natural_height(@ptrCast(scroller), 1);
    c.gtk_scrolled_window_set_max_content_height(@ptrCast(scroller), POP_MAX_HEIGHT);
    const rows = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    c.gtk_scrolled_window_set_child(@ptrCast(scroller), rows);
    c.gtk_box_append(@ptrCast(content), scroller);

    const show_all = c.gtk_button_new_with_label("Show All Transfers").?;
    c.gtk_widget_add_css_class(show_all, "flat");
    if (wireJobsButton(self, show_all, identityCtx(self, .{ .key = .{ .kind = .batch }, .label = "", .state = .running }, .show_all))) {
        c.gtk_box_append(@ptrCast(content), show_all);
        panel.pop_show_all = show_all;
    } else {
        _ = c.g_object_ref_sink(@ptrCast(show_all));
        c.g_object_unref(@ptrCast(show_all));
    }

    c.gtk_popover_set_child(@ptrCast(popover), content);
    c.gtk_menu_button_set_popover(@ptrCast(btn), popover);
    // Cut off by `BrowserView.sever` (mechanism 2).
    _ = c.g_signal_connect_data(popover, "show", @ptrCast(&onPopoverShow), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(popover, "closed", @ptrCast(&onPopoverClosed), @ptrCast(self), null, c.G_CONNECT_DEFAULT);

    c.gtk_widget_set_visible(btn, 0);
    c.gtk_box_append(@ptrCast(bar), btn);
    panel.button = btn;
    panel.button_ring = ring.widget;
    panel.button_ring_data = ring.data;
    panel.popover = popover;
    panel.pop_rows = rows;
    panel.pop_scroller = scroller;
    panel.pop_summary = @ptrCast(@alignCast(summary));
    panel.pop_clear = clear;
    panel.pop_note = @ptrCast(@alignCast(note));
}

fn noteLabel() *c.GtkWidget {
    const label = captionLabel(c.PANGO_ELLIPSIZE_NONE);
    c.gtk_label_set_wrap(@ptrCast(label), 1);
    c.gtk_label_set_wrap_mode(@ptrCast(label), c.PANGO_WRAP_WORD_CHAR);
    c.gtk_label_set_selectable(@ptrCast(label), 1);
    // Names in it must not make the popover wider.
    c.gtk_label_set_max_width_chars(@ptrCast(label), 1);
    c.gtk_widget_set_hexpand(label, 1);
    c.gtk_widget_set_visible(label, 0);
    return label;
}

fn onPopoverShow(_: ?*c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(BrowserView, user);
    // Closed, the cards were not kept current: build them fresh.
    self.jobs_panel.pop_built = false;
    self.renderJobs();
}

fn onPopoverClosed(_: ?*c.GtkPopover, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(BrowserView, user);
    if (!self.jobs_panel.center_open) setNote(self, "");
    // Re-evaluates the button: an empty list hides it again.
    self.renderJobs();
}

/// Briefly flash the header button: a new transfer started. It never
/// opens the popover over the user's work.
fn pulse(self: *BrowserView) void {
    const panel = &self.jobs_panel;
    const btn = panel.button orelse return;
    if (panel.pulse_src != 0) _ = c.g_source_remove(panel.pulse_src);
    c.gtk_widget_add_css_class(btn, "xfer-pulse");
    panel.pulse_src = c.g_timeout_add(PULSE_MS, @ptrCast(&onPulseEnd), @ptrCast(self));
}

fn onPulseEnd(user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(BrowserView, user);
    self.jobs_panel.pulse_src = 0;
    if (!self.widgets_dead) {
        if (self.jobs_panel.button) |btn| c.gtk_widget_remove_css_class(btn, "xfer-pulse");
    }
    return 0;
}

/// A top-level row with its popover-order facts.
const PopRow = struct {
    row: Row,
    item: xferlist.Item,

    fn lessThan(_: void, a: PopRow, b: PopRow) bool {
        return xferlist.lessThan({}, a.item, b.item);
    }
};

/// The header button's ring, tooltip and visibility, and the popover's
/// cards while it is open.
fn renderPopover(self: *BrowserView, arena: std.mem.Allocator, rows: []const Row) void {
    const panel = &self.jobs_panel;
    const btn = panel.button orelse return;
    var list: std.ArrayList(PopRow) = .empty;
    for (rows) |r| {
        if (r.batch_child or !r.kind().inTransfers()) continue;
        const meter = panel.find(r.key);
        list.append(arena, .{ .row = r, .item = .{
            .state = r.state,
            .fraction = fraction(r),
            .known = progressKnown(r),
            .stalled = if (meter) |m| m.status.stalled else false,
            .order = if (meter) |m| m.order else 0,
        } }) catch return;
    }
    std.mem.sort(PopRow, list.items, {}, PopRow.lessThan);
    const items = arena.alloc(xferlist.Item, list.items.len) catch return;
    for (list.items, items) |p, *item| item.* = p.item;

    const ring = xferlist.ring(items);
    if (panel.button_ring_data) |data| {
        data.fraction = ring.fraction;
        data.indeterminate = ring.indeterminate;
        data.kind = ring.tone;
        // A parked name conflict waits for an answer too; its dialog
        // shows itself, the dot says where the batch went.
        data.attention = ring.attention orelse if (self.conflicts.queue.items.len > 0) PaintKind.warn else null;
        if (panel.button_ring) |widget| c.gtk_widget_queue_draw(widget);
    }
    {
        const info = overview(rows, panel, ring.fraction);
        var buf: [400]u8 = undefined;
        var z: [400:0]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        w.writeAll("Transfers") catch {};
        if (info.text().len > 0) w.print("\n{s}", .{info.text()}) catch {};
        if (info.nums().len > 0) w.print(" · {s}", .{info.nums()}) catch {};
        c.gtk_widget_set_tooltip_text(btn, copyZ(&z, w.buffered()));
    }
    const open = panel.popoverOpen();
    c.gtk_widget_set_visible(btn, if (items.len > 0 or open) 1 else 0);
    if (panel.fresh) {
        panel.fresh = false;
        pulse(self);
    }
    if (!open) return;
    // An empty list would leave a blank gap under the header.
    if (panel.pop_scroller) |scroller| c.gtk_widget_set_visible(scroller, if (items.len > 0) 1 else 0);

    if (panel.pop_summary) |label| {
        var buf: [128]u8 = undefined;
        var z: [128:0]u8 = undefined;
        c.gtk_label_set_text(label, copyZ(&z, xferlist.summary(&buf, items)));
    }
    if (panel.pop_clear) |clear| {
        var settled = false;
        for (items) |item| settled = settled or !item.state.active();
        c.gtk_widget_set_sensitive(clear, if (settled) 1 else 0);
    }
    var h = std.hash.Wyhash.init(0x9a3);
    for (list.items) |p| {
        p.row.key.hash(&h);
        h.update(std.mem.asBytes(&@intFromEnum(p.row.state)));
        h.update(std.mem.asBytes(&p.row.controls));
    }
    const sig = h.final();
    if (panel.pop_built and sig == panel.pop_signature) {
        for (list.items) |p| {
            const meter = panel.find(p.row.key) orelse continue;
            applyRow(p.row, meter, &meter.pop);
        }
        return;
    }
    const box = panel.pop_rows orelse return;
    while (c.gtk_widget_get_first_child(box)) |child| c.gtk_box_remove(@ptrCast(box), child);
    for (panel.meters.items) |m| m.pop = .{};
    for (list.items) |p| {
        const meter = panel.find(p.row.key) orelse continue;
        buildPopCard(self, box, p.row, meter);
    }
    panel.pop_built = true;
    panel.pop_signature = sig;
}

fn fraction(row: Row) f64 {
    if (row.state == .finished) return 1.0;
    if (row.total == 0) {
        // Bytes are the honest unit but not always fully known: a
        // batch's in-flight byte fractions still move the bar, so a
        // single large file no longer sits at 0% for minutes.
        if (row.frac_hint > 0) return @min(1.0, row.frac_hint);
        if (row.files_total == 0) return 0.0;
        return @min(1.0, @as(f64, @floatFromInt(row.files_done)) / @as(f64, @floatFromInt(row.files_total)));
    }
    const f = @as(f64, @floatFromInt(row.done)) / @as(f64, @floatFromInt(row.total));
    return @min(1.0, @max(0.0, f));
}

const ScrollState = struct {
    value: f64,
    at_bottom: bool,
};

const ScrollRestore = struct {
    allocator: std.mem.Allocator,
    adjustment: *c.GtkAdjustment,
    panel: *Panel,

    fn destroy(user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(ScrollRestore, user);
        c.g_object_unref(@as(?*anyopaque, @ptrCast(self.adjustment)));
        self.allocator.destroy(self);
    }
};

fn captureScroll(panel: *Panel) ?ScrollState {
    const scroller = panel.scroller orelse return null;
    const adjustment = c.gtk_scrolled_window_get_vadjustment(@ptrCast(@alignCast(scroller))) orelse return null;
    const value = c.gtk_adjustment_get_value(adjustment);
    const lower = c.gtk_adjustment_get_lower(adjustment);
    const bottom = c.gtk_adjustment_get_upper(adjustment) - c.gtk_adjustment_get_page_size(adjustment);
    return .{ .value = value, .at_bottom = bottom > lower + 1.0 and bottom - value <= 1.0 };
}

fn scrollTarget(state: ScrollState, lower: f64, upper: f64, page_size: f64) f64 {
    const bottom = @max(lower, upper - page_size);
    return if (state.at_bottom) bottom else std.math.clamp(state.value, lower, bottom);
}

fn restoreScroll(self: *BrowserView, scroller: *c.GtkWidget, state: ScrollState) void {
    const panel = &self.jobs_panel;
    if (panel.scroll_restore != 0) {
        _ = c.g_source_remove(panel.scroll_restore);
        panel.scroll_restore = 0;
    }
    const adjustment = c.gtk_scrolled_window_get_vadjustment(@ptrCast(@alignCast(scroller))) orelse return;
    const ctx = self.allocator.create(ScrollRestore) catch return;
    _ = c.g_object_ref(@as(?*anyopaque, @ptrCast(adjustment)));
    panel.scroll_state = state;
    ctx.* = .{ .allocator = self.allocator, .adjustment = adjustment, .panel = panel };
    panel.scroll_restore = c.g_idle_add_full(
        c.G_PRIORITY_DEFAULT_IDLE,
        @ptrCast(&restoreScrollIdle),
        @ptrCast(ctx),
        @ptrCast(&ScrollRestore.destroy),
    );
}

fn restoreScrollIdle(user: ?*anyopaque) callconv(.c) c.gboolean {
    const ctx = cast.userData(ScrollRestore, user);
    const adjustment = ctx.adjustment;
    const state = ctx.panel.scroll_state orelse return 0;
    c.gtk_adjustment_set_value(adjustment, scrollTarget(
        state,
        c.gtk_adjustment_get_lower(adjustment),
        c.gtk_adjustment_get_upper(adjustment),
        c.gtk_adjustment_get_page_size(adjustment),
    ));
    ctx.panel.scroll_state = null;
    ctx.panel.scroll_restore = 0;
    return 0;
}

/// Empty the Transfer Center's box; no meter may keep a pointer into
/// the widgets that go with it.
fn clearCenter(self: *BrowserView) void {
    const panel = &self.jobs_panel;
    if (panel.scroll_restore != 0) {
        _ = c.g_source_remove(panel.scroll_restore);
        panel.scroll_restore = 0;
    }
    while (c.gtk_widget_get_first_child(self.jobs_box)) |child| {
        c.gtk_box_remove(@ptrCast(self.jobs_box), child);
    }
    for (panel.meters.items) |m| m.center = .{};
    panel.summary = null;
    panel.scroller = null;
    panel.center_clear = null;
    panel.center_note = null;
    panel.center_built = false;
}

fn rebuildCenter(self: *BrowserView, rows: []const Row) void {
    const panel = &self.jobs_panel;
    const old_scroll = panel.scroll_state orelse captureScroll(panel);
    clearCenter(self);

    // The Transfer Center opens at the bottom of the browser, scrolling
    // inside a bounded height so many cards never push the listing
    // off the pane.
    const center = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    c.gtk_widget_set_margin_start(center, 8);
    c.gtk_widget_set_margin_end(center, 8);
    c.gtk_widget_set_margin_top(center, 6);
    c.gtk_widget_set_margin_bottom(center, 6);

    const header = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 10);
    const title = c.gtk_label_new("Transfers");
    c.gtk_widget_add_css_class(title, "heading");
    c.gtk_box_append(@ptrCast(header), title);
    var sbuf: [128]u8 = undefined;
    var sz: [160:0]u8 = undefined;
    const summary = c.gtk_label_new(copyZ(&sz, centerSummary(&sbuf, rows, panel)));
    c.gtk_label_set_xalign(@ptrCast(summary), 0);
    c.gtk_widget_set_hexpand(summary, 1);
    c.gtk_widget_add_css_class(summary, "dim-label");
    c.gtk_box_append(@ptrCast(header), summary);
    panel.summary = @ptrCast(@alignCast(summary));
    const anchor: Row = .{ .key = .{ .kind = .batch }, .label = "", .state = .finished };
    if (rows.len > 0) panel.center_clear = jobsButtonIn(self, header.?, "edit-clear-all-symbolic", identityCtx(self, anchor, .clear_done));
    jobsButton(self, header, "window-close-symbolic", identityCtx(self, anchor, .close_center));
    c.gtk_box_append(@ptrCast(center), header);
    const note = noteLabel();
    c.gtk_box_append(@ptrCast(center), note);
    panel.center_note = @ptrCast(@alignCast(note));
    showNote(panel, panel.center_note.?);

    if (rows.len == 0) {
        panel.scroll_state = null;
        const empty = c.gtk_label_new("No transfers");
        c.gtk_label_set_xalign(@ptrCast(empty), 0);
        c.gtk_widget_add_css_class(empty, "dim-label");
        c.gtk_box_append(@ptrCast(center), empty);
        c.gtk_box_append(@ptrCast(self.jobs_box), center);
        panel.center_built = true;
        return;
    }

    const scroller = c.gtk_scrolled_window_new();
    c.gtk_scrolled_window_set_policy(@ptrCast(scroller), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_propagate_natural_height(@ptrCast(scroller), 1);
    c.gtk_scrolled_window_set_max_content_height(@ptrCast(scroller), CENTER_MAX_HEIGHT);
    const rows_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    for (rows) |r| {
        const meter = panel.find(r.key) orelse continue;
        buildCard(self, rows_box, r, meter);
    }
    c.gtk_scrolled_window_set_child(@ptrCast(scroller), rows_box);
    c.gtk_box_append(@ptrCast(center), scroller);
    c.gtk_box_append(@ptrCast(self.jobs_box), center);
    panel.scroller = scroller;
    panel.center_built = true;
    if (old_scroll) |state| restoreScroll(self, scroller.?, state);
}

fn refreshCenter(self: *BrowserView, rows: []const Row) void {
    const panel = &self.jobs_panel;
    for (rows) |r| {
        const meter = panel.find(r.key) orelse continue;
        applyRow(r, meter, &meter.center);
    }
    if (panel.summary) |summary| {
        var sbuf: [128]u8 = undefined;
        var sz: [160:0]u8 = undefined;
        c.gtk_label_set_text(summary, copyZ(&sz, centerSummary(&sbuf, rows, panel)));
    }
}

/// The Transfer Center: built only while open, emptied on close.
fn renderCenter(self: *BrowserView, rows: []const Row) void {
    const panel = &self.jobs_panel;
    c.gtk_widget_set_visible(self.jobs_box, if (panel.center_open) 1 else 0);
    if (!panel.center_open) {
        if (panel.center_built) clearCenter(self);
        panel.scroll_state = null;
        return;
    }
    const sig = signature(rows, panel);
    if (panel.center_built and sig == panel.center_signature) {
        refreshCenter(self, rows);
    } else {
        rebuildCenter(self, rows);
        panel.center_signature = sig;
    }
}

/// Run the sampling tick while anything can still move. Rows only
/// change on events, but a rate and a stall are properties of TIME:
/// without this, a job whose daemon went quiet would keep showing the
/// rate it had at its last 4 MB boundary.
fn armTick(self: *BrowserView, rows: []const Row) void {
    const panel = &self.jobs_panel;
    var live = false;
    for (rows) |r| {
        if (r.active()) live = true;
    }
    if (live and panel.tick == 0) {
        panel.tick = c.g_timeout_add(TICK_MS, @ptrCast(&onTick), @ptrCast(self));
    } else if (!live and panel.tick != 0) {
        // Inside its own dispatch the source is torn down by returning
        // G_SOURCE_REMOVE; removing it by id as well is not needed.
        if (!panel.in_tick) _ = c.g_source_remove(panel.tick);
        panel.tick = 0;
    }
}

fn onTick(user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(BrowserView, user);
    self.jobs_panel.in_tick = true;
    self.renderJobs();
    self.jobs_panel.in_tick = false;
    return if (self.jobs_panel.tick != 0) 1 else 0;
}

/// A card keeps its position for its lifetime: top-level rows sort by
/// their meter's first-seen order, and a batch's expanded children
/// follow their parent. Without this, state changes reshuffled the
/// list under the cursor.
fn orderedRows(self: *BrowserView, arena: std.mem.Allocator, rows: []const Row) []Row {
    const panel = &self.jobs_panel;
    const Keyed = struct {
        row: Row,
        ord: u64,

        fn lessThan(_: void, a: @This(), b: @This()) bool {
            return a.ord < b.ord;
        }
    };
    var tops: std.ArrayList(Keyed) = .empty;
    for (rows) |r| {
        if (r.batch_child) continue;
        const ord = if (panel.find(r.key)) |m| m.order else std.math.maxInt(u64);
        tops.append(arena, .{ .row = r, .ord = ord }) catch return @constCast(rows);
    }
    std.mem.sort(Keyed, tops.items, {}, Keyed.lessThan);
    var out: std.ArrayList(Row) = .empty;
    for (tops.items) |top| {
        out.append(arena, top.row) catch return @constCast(rows);
        if (top.row.key.kind != .batch) continue;
        for (rows) |r| {
            if (r.batch_child and r.batch_id == top.row.key.job)
                out.append(arena, r) catch return @constCast(rows);
        }
    }
    return out.items;
}

/// One entry as the `browser-transfers` verification command reports it.
pub const EntryReport = struct {
    name: []const u8,
    state: xferlist.State,
    message: []const u8,
    /// Centre of its X on the surface it is shown on.
    dismiss: ?c.graphene_point_t = null,
};

/// The list of transfers, for a rig: the open popover, else the Transfer
/// Center, with points on that surface.
pub const Report = struct {
    popover: bool,
    clear: ?c.graphene_point_t = null,
    show_all: ?c.graphene_point_t = null,
    note: []const u8,
    entries: []const EntryReport,
};

pub fn report(self: *BrowserView, arena: std.mem.Allocator) Report {
    const panel = &self.jobs_panel;
    const popover = panel.popoverOpen();
    var entries: std.ArrayList(EntryReport) = .empty;
    for (groupedRows(self, arena, collectRows(self, arena))) |r| {
        const meter = panel.find(r.key);
        entries.append(arena, .{
            .name = r.name,
            .state = r.state,
            .message = r.message,
            .dismiss = if (meter) |m| pointAt(if (popover) m.pop.dismiss else m.center.dismiss) else null,
        }) catch break;
    }
    return .{
        .popover = popover,
        .clear = pointAt(if (popover) panel.pop_clear else panel.center_clear),
        .show_all = if (popover) pointAt(panel.pop_show_all) else null,
        .note = std.mem.sliceTo(&panel.note_buf, 0),
        .entries = entries.items,
    };
}

/// Render every transfers surface: the header button (with its popover
/// while open) and the Transfer Center while it is open.
pub fn renderJobs(self: *BrowserView) void {
    if (self.widgets_dead) return;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const raw = collectRows(self, arena.allocator());
    const grouped = groupedRows(self, arena.allocator(), raw);
    syncMeters(self, grouped);
    // Cards hold identities, never meters, so a vanished row's
    // measurement state can go now.
    dropUnseenMeters(self);
    const rows = orderedRows(self, arena.allocator(), grouped);
    renderPopover(self, arena.allocator(), rows);
    renderCenter(self, rows);
    armTick(self, rows);
}

test "the overview aggregates an active transfer into one honest line" {
    var panel = Panel{};
    const rows = [_]Row{
        .{
            .key = .{ .kind = .durable },
            .label = "video-project.bin",
            .name = "video-project.bin",
            .dest_host = "mercer",
            .state = .running,
            .done = 350 << 20,
            .total = 700 << 20,
        },
        .{ .key = .{ .kind = .copy, .ptr = 1 }, .label = "next", .name = "next", .state = .queued },
    };
    const info = overview(&rows, &panel, 0.25);
    try std.testing.expectEqual(OverviewMode.active, info.mode);
    try std.testing.expectEqualStrings("Copying 2 items to mercer — video-project.bin", info.text());
    try std.testing.expectEqualStrings("25%", info.nums());
}

test "a batch card's title counts its items and names a remote destination" {
    var buf: [128]u8 = undefined;
    const batch = Row{
        .key = .{ .kind = .batch, .job = 1 },
        .label = "Copy 312 items to archdev:/srv",
        .name = "Copy 312 items",
        .dest_host = "ssh:archdev",
        .state = .running,
        .files_total = 312,
    };
    try std.testing.expectEqualStrings("Copying 312 items to archdev", rowTitle(&buf, batch));
    var moved = batch;
    moved.key = .{ .kind = .xfer, .ptr = 1 };
    moved.name = "demo.webm";
    moved.dest_host = "";
    moved.move = true;
    try std.testing.expectEqualStrings("Moving demo.webm", rowTitle(&buf, moved));
    // A daemon job's own label carries a verb; the source names it.
    const job = Row{ .key = .{ .kind = .daemon, .job = 3 }, .label = "copy big.bin on this computer", .name = "copy big.bin", .src = "/data/big.bin", .state = .running };
    try std.testing.expectEqualStrings("Copying big.bin", rowTitle(&buf, job));
}

test "overview failure and completion lines" {
    var panel = Panel{};
    const failed = [_]Row{.{
        .key = .{ .kind = .daemon, .ptr = 1, .job = 7 },
        .label = "big.bin",
        .name = "big.bin",
        .state = .failed,
        .message = "the copy is complete and installed; delete failed",
    }};
    const fail_info = overview(&failed, &panel, 1);
    try std.testing.expectEqual(OverviewMode.failed, fail_info.mode);
    try std.testing.expectEqualStrings(
        "1 transfer failed — the copy is complete and installed; delete failed",
        fail_info.text(),
    );
    const done = [_]Row{.{
        .key = .{ .kind = .daemon, .ptr = 1, .job = 8 },
        .label = "big.bin",
        .name = "big.bin",
        .state = .finished,
        .total = 1 << 30,
    }};
    const done_info = overview(&done, &panel, 1);
    try std.testing.expectEqual(OverviewMode.done, done_info.mode);
    try std.testing.expectEqualStrings("Copied 1 item — 1.0 GB", done_info.text());
}

test "the overview names trash, restore and delete jobs, and counts only what is active" {
    var panel = Panel{};
    // A trash job's done/total are ENTRIES, not bytes: it once read
    // "Copied 1 item — 1 B".
    const trashed = [_]Row{.{
        .key = .{ .kind = .daemon, .ptr = 1, .job = 6 },
        .label = "move to trash",
        .name = "move to trash",
        .state = .finished,
        .done = 1,
        .total = 1,
        .op = .trash,
    }};
    try std.testing.expectEqualStrings("Trashed 1 item", overview(&trashed, &panel, 1).text());
    // Trash then restore: two kinds, no byte total, neutral verb.
    const mixed = [_]Row{ trashed[0], .{
        .key = .{ .kind = .daemon, .ptr = 1, .job = 7 },
        .label = "restore from trash",
        .name = "restore from trash",
        .state = .finished,
        .done = 1,
        .total = 1,
        .op = .restore,
    } };
    try std.testing.expectEqualStrings("2 operations finished", overview(&mixed, &panel, 1).text());
    // A finished copy beside a running delete: the active sentence
    // counts the delete alone and phrases it as one.
    const rows = [_]Row{ .{
        .key = .{ .kind = .daemon, .ptr = 1, .job = 8 },
        .label = "big.bin",
        .name = "big.bin",
        .state = .finished,
        .total = 1 << 20,
    }, .{
        .key = .{ .kind = .daemon, .ptr = 1, .job = 9 },
        .label = "delete old",
        .name = "old",
        .state = .running,
        .done = 3,
        .total = 10,
        .op = .delete,
    } };
    const info = overview(&rows, &panel, 0.3);
    try std.testing.expectEqual(OverviewMode.active, info.mode);
    try std.testing.expectEqualStrings("Deleting old", info.text());
    // A live query belongs to its tab, never to the transfers.
    const query = [_]Row{.{
        .key = .{ .kind = .daemon, .ptr = 1, .job = 10 },
        .label = "live \"copy\"",
        .name = "live \"copy\"",
        .state = .running,
        .op = .query,
    }};
    try std.testing.expectEqual(OverviewMode.hidden, overview(&query, &panel, 0).mode);
}

test "batch fraction moves with the running member's bytes" {
    // Two files, byte total unknown for the queued one: the hint keeps
    // the bar honest instead of parking it at 0%.
    try std.testing.expectApproxEqAbs(@as(f64, 0.31), fraction(.{
        .key = .{ .kind = .batch, .job = 1 },
        .label = "batch",
        .state = .running,
        .frac_hint = 0.31,
        .files_total = 2,
    }), 0.0001);
}

test "batch state and progress stay aggregate" {
    try std.testing.expectEqual(RowState.running, batchState(.{ .id = 1, .running = 1, .queued = 399 }));
    try std.testing.expectEqual(RowState.failed, batchState(.{ .id = 1, .finished = 399, .failed = 1 }));
    try std.testing.expectEqual(RowState.finished, batchState(.{ .id = 1, .expected = 10, .children = 8, .finished = 8 }));
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), fraction(.{
        .key = .{ .kind = .batch, .job = 1 },
        .label = "batch",
        .state = .running,
        .files_done = 100,
        .files_total = 400,
    }), 0.0001);
}

test "panel scroll restoration preserves position and bottom following" {
    try std.testing.expectEqual(@as(f64, 75), scrollTarget(.{ .value = 75, .at_bottom = false }, 0, 500, 100));
    try std.testing.expectEqual(@as(f64, 400), scrollTarget(.{ .value = 300, .at_bottom = true }, 0, 500, 100));
    try std.testing.expectEqual(@as(f64, 40), scrollTarget(.{ .value = 75, .at_bottom = false }, 0, 100, 60));
}

test "waiting retry stays active, counted down, and cancelable" {
    const row = Row{
        .key = .{ .kind = .daemon, .job = 9 },
        .label = "small.txt",
        .state = .waiting_retry,
        .retry_attempt = 2,
        .retry_max = 3,
        .retry_due_ms = nowMs() + 5_000,
    };
    var meter = Meter{ .key = row.key };
    var buf: [160]u8 = undefined;
    const text = statsText(&buf, row, &meter);
    try std.testing.expect(row.active());
    try std.testing.expect(std.mem.startsWith(u8, text, "retry 2 of 3 in "));

    const empty: []u8 = @constCast(&[_]u8{});
    const job = @import("types.zig").JobRow{
        // Dangling but aligned: daemonControls never dereferences it,
        // and a ReleaseFast-only build has no poison value for
        // `undefined`.
        .hc = @ptrFromInt(@alignOf(HostConn)),
        .job = 9,
        .label = empty,
        .state = .failed,
        .retry_scheduled = true,
    };
    const controls = daemonControls(&job, false);
    try std.testing.expect(controls.cancel);
    try std.testing.expect(!controls.retry and !controls.dismiss);
}

test "a failed transfer always offers manual retry and dismiss" {
    const empty: []u8 = @constCast(&[_]u8{});
    // Dangling but aligned: daemonControls dereferences neither.
    const dangling: *HostConn = @ptrFromInt(@alignOf(HostConn));
    var retry = @import("types.zig").CopyRetry{
        .coordinator = dangling,
        .src_hc = dangling,
        .dst_hc = dangling,
        .src_path = empty,
        .dst_path = empty,
        .label = empty,
        .token = empty,
        .dest_key = 0,
    };
    // A "permanent" daemon error kind suppresses only the AUTOMATIC
    // attempts: the settled row's own button stays live either way,
    // which is why nothing here depends on the failure kind.
    const job = @import("types.zig").JobRow{
        .hc = dangling,
        .job = 9,
        .label = empty,
        .state = .failed,
        .retry = &retry,
    };
    const controls = daemonControls(&job, false);
    try std.testing.expect(controls.retry and controls.dismiss);
    try std.testing.expect(!controls.pause and !controls.cancel);
}
