//! The one transfer state machine.
//!
//! A transfer is identified by its ledger token for its whole life,
//! across attempts, coordinators, daemon restarts and browser faces.
//! Its phase vocabulary is the ledger's `State` (transfers.zig owns
//! that, since it is on disk); THIS module owns which phase changes
//! are legal, what "still in flight" means, and how admission is
//! decided once for the whole process rather than once per view.
//! The GUI's lists (queue, deferred, pending, jobs, retries) are
//! working sets that each hold a token in ONE phase; the answer to
//! "where is transfer X" is the ledger record, never a scan of them.

const std = @import("std");
const store = @import("transfers.zig");
const xferqueue = @import("xferqueue.zig");

pub const State = store.State;

/// A transfer that has not reached a terminal phase.
pub fn active(s: State) bool {
    return switch (s) {
        .queued, .submitting, .running, .waiting_retry => true,
        .done, .failed, .canceled => false,
    };
}

/// Whether a record may move from `from` to `to`. Same-phase writes
/// are legal no-ops (a repeated loss keeps `waiting_retry`); the only
/// ways out of a terminal phase are the user's Retry (`failed` →
/// `queued`/`waiting_retry`), dismissal (`failed` → `canceled`) and
/// a re-paste adopting a canceled record (`canceled` → `queued`).
pub fn legal(from: State, to: State) bool {
    if (from == to) return true;
    return switch (from) {
        .queued => to == .submitting or to == .running or to == .waiting_retry or to == .failed or to == .canceled,
        // A resubmitted idempotent token can answer with a job that
        // already finished: the reply's phase lands directly.
        .submitting => to == .running or to == .done or to == .waiting_retry or to == .failed or to == .canceled or to == .queued,
        // A relay fallback re-submits a running transfer through
        // another coordinator: it passes through `submitting` again.
        .running => to == .submitting or to == .done or to == .failed or to == .canceled or to == .waiting_retry,
        .waiting_retry => to == .queued or to == .submitting or to == .running or to == .failed or to == .canceled,
        .failed => to == .queued or to == .waiting_retry or to == .canceled,
        .canceled => to == .queued,
        .done => false,
    };
}

/// An edit that goes back to where its file came from: the version of that file
/// it may replace, since anything newer was written by somebody else, and
/// through a link to it rather than instead of the link. No time = any version.
/// Travels as the copy's `conflict` policy, which a daemon without
/// `copy_only_if` ignores.
pub const OnlyIf = struct {
    size: u64 = 0,
    mtime_ms: i64 = 0,
    /// What an earlier attempt sent and may have left there. No time = none.
    sent_size: u64 = 0,
    sent_mtime_ms: i64 = 0,

    const prefix = "only_if:";
    pub const max_len = prefix.len + 4 * 21;

    pub fn format(self: OnlyIf, buf: *[max_len]u8) []const u8 {
        return std.fmt.bufPrint(buf, prefix ++ "{d}:{d}:{d}:{d}", .{ self.size, self.mtime_ms, self.sent_size, self.sent_mtime_ms }) catch unreachable;
    }

    pub fn parse(policy: []const u8) ?OnlyIf {
        if (!std.mem.startsWith(u8, policy, prefix)) return null;
        var it = std.mem.splitScalar(u8, policy[prefix.len..], ':');
        var parts: [4]i64 = undefined;
        for (&parts) |*part| part.* = std.fmt.parseInt(i64, it.next() orelse return null, 10) catch return null;
        return .{
            .size = std.math.cast(u64, parts[0]) orelse return null,
            .mtime_ms = parts[1],
            .sent_size = std.math.cast(u64, parts[2]) orelse return null,
            .sent_mtime_ms = parts[3],
        };
    }

    pub fn allows(self: OnlyIf, size: u64, mtime_ms: i64) bool {
        if (self.mtime_ms == 0) return true;
        if (size == self.size and sameTime(self.mtime_ms, mtime_ms)) return true;
        return self.sent_mtime_ms != 0 and size == self.sent_size and sameTime(self.sent_mtime_ms, mtime_ms);
    }

    const conflict = "conflict";

    /// The error kind of a copy that found this version instead, which a Retry
    /// may then replace.
    pub fn asConflict(self: OnlyIf, buf: *[max_len]u8) []const u8 {
        return std.fmt.bufPrint(buf, conflict ++ ":{d}:{d}", .{ self.size, self.mtime_ms }) catch unreachable;
    }

    /// Null for any other error kind; no time when what was found is no file.
    pub fn ofConflict(kind: []const u8) ?OnlyIf {
        if (!std.mem.startsWith(u8, kind, conflict)) return null;
        var it = std.mem.splitScalar(u8, kind[conflict.len..], ':');
        _ = it.next();
        const size = std.fmt.parseInt(u64, it.next() orelse "", 10) catch return .{};
        return .{ .size = size, .mtime_ms = std.fmt.parseInt(i64, it.next() orelse "", 10) catch return .{} };
    }

    /// A filesystem that keeps whole seconds (or two) rounds what we set.
    pub fn sameTime(ours: i64, theirs: i64) bool {
        return theirs == ours or (@mod(theirs, 1000) == 0 and @abs(theirs - ours) <= 2000);
    }
};

test "a copy replaces only the version it names" {
    const t = std.testing;
    var buf: [OnlyIf.max_len]u8 = undefined;
    var base = OnlyIf{ .size = 12, .mtime_ms = 1_798_195_115_620 };
    try t.expectEqual(base, OnlyIf.parse(base.format(&buf)).?);
    try t.expectEqual(@as(?OnlyIf, null), OnlyIf.parse("overwrite"));
    try t.expect(base.allows(12, base.mtime_ms));
    try t.expect(base.allows(12, 1_798_195_116_000) and base.allows(12, 1_798_195_114_000));
    try t.expect(!base.allows(12, base.mtime_ms + 1));
    try t.expect(!base.allows(13, base.mtime_ms) and !base.allows(12, 1_798_195_118_000));
    try t.expect(!base.allows(0, 0));
    try t.expect((OnlyIf{}).allows(13, 5));
    // An earlier attempt may have got through before it was given up.
    base.sent_size = 13;
    base.sent_mtime_ms = base.mtime_ms + 5;
    try t.expectEqual(base, OnlyIf.parse(base.format(&buf)).?);
    try t.expect(base.allows(13, base.mtime_ms + 5) and base.allows(12, base.mtime_ms));
    try t.expect(!base.allows(13, base.mtime_ms) and !base.allows(12, base.mtime_ms + 5));

    const told = OnlyIf{ .size = 13, .mtime_ms = base.mtime_ms };
    try t.expectEqual(told, OnlyIf.ofConflict(told.asConflict(&buf)).?);
    try t.expectEqual(OnlyIf{}, OnlyIf.ofConflict("conflict").?);
    try t.expectEqual(@as(?OnlyIf, null), OnlyIf.ofConflict("exists"));
}

/// What the user still has to see to after a transfer that failed, where only
/// its entry in the list tells him. Such an entry goes when he takes away that
/// one, never with all the others. The worst comes last.
pub const Owed = enum {
    nothing,
    /// An edit or a finished download did not get to where it belongs.
    arrival,
    /// A file, mostly the original of a cut, may still have a hidden name.
    name,
    /// The originals of a cut are his to delete, once he saw the copies.
    originals,

    // What the daemon writes then (`crosscopy.emitFailure`, `daemon_fsjobs.sayBrokenOff`).
    pub const source_is = "the source is called ";
    pub const source_may_be = "the source may be called ";
    pub const without_name = " could not get its name back, and is called ";
    pub const retained = "could not restore source; retained it at ";
    pub const refused = "The disk refused a write, so the originals were kept.";

    /// By the words of the daemon, which are all that an older record has.
    pub fn of(message: []const u8) Owed {
        if (std.mem.indexOf(u8, message, refused) != null) return .originals;
        // The last one is of 0.2.6 and before.
        for ([_][]const u8{ source_is, source_may_be, without_name, retained, "quarantined source" }) |words|
            if (std.mem.indexOf(u8, message, words) != null) return .name;
        return .nothing;
    }

    /// Why an entry stays when the others go.
    pub fn why(self: Owed) []const u8 {
        return switch (self) {
            .nothing => "",
            .arrival => "it did not get to where it belongs",
            .name => "a file of it may still have a hidden name",
            .originals => "its originals are yours to delete",
        };
    }
};

test "what a failed cut left behind is read from the words of the daemon, older ones too" {
    const t = std.testing;
    for ([_][]const u8{
        "the copy is complete and installed; delete /a/b on local: ACCES; the source is called .b.sketerm-move-7 until this is tried again",
        "this broke off three times; the source may be called .b.sketerm-move-7 until it is tried again",
        "/a/b could not get its name back, and is called .b.skwas-0a1b2c3d now: ACCES",
        "could not restore source; retained it at /a/.b.sketerm-move-7",
        "quarantined source identity changed; retained it at /a/.b.sketerm-move-7",
    }) |message| try t.expectEqual(Owed.name, Owed.of(message));
    try t.expectEqual(Owed.originals, Owed.of(Owed.refused ++ " Unmount that disk"));
    for ([_][]const u8{ "", "stat /a/b on box: NOENT", "/a/b: no space left at the destination", "the copy is complete and installed; delete /a/b on local: ACCES" }) |message|
        try t.expectEqual(Owed.nothing, Owed.of(message));
}

/// What a record says about its own liveness, independent of any
/// view's working set.
pub const Liveness = struct {
    state: State,
    /// A browser face currently drives it (owns the attempt).
    claimed: bool,
    /// Finished; kept only to carry a pending acknowledgment.
    retired: bool,

    /// Still in flight somewhere: the logical transfer is not over.
    pub fn live(self: Liveness) bool {
        return !self.retired and active(self.state);
    }

    /// In flight AND owned by a face: starting it again would run
    /// the same copy twice.
    pub fn driven(self: Liveness) bool {
        return self.live() and self.claimed;
    }
};

/// One process-wide admission decision: the caller's own slots (its
/// queued items plus the transfers it runs) merged with every OTHER
/// running transfer in the process, keyed by destination. The result
/// indexes the caller's `own` slice, so a queued item is admitted only
/// when no window anywhere is already writing to its destination.
pub fn admissible(own: []const xferqueue.Slot, foreign_running: []const u64, scratch: []xferqueue.Slot, out: []usize) []usize {
    const total = own.len + foreign_running.len;
    if (scratch.len < total) return out[0..0];
    @memcpy(scratch[0..own.len], own);
    for (foreign_running, own.len..) |dest, i| scratch[i] = .{ .dest = dest, .state = .running };
    const admitted = xferqueue.admissible(scratch[0..total], out);
    // Foreign slots are all running and therefore never admitted, so
    // every index already refers to `own`.
    return admitted;
}

test "phases: active vs terminal, and the legal moves" {
    const t = std.testing;
    try t.expect(active(.queued) and active(.running) and active(.waiting_retry) and active(.submitting));
    try t.expect(!active(.done) and !active(.failed) and !active(.canceled));
    try t.expect(legal(.queued, .submitting));
    try t.expect(legal(.submitting, .running));
    try t.expect(legal(.running, .waiting_retry));
    try t.expect(legal(.waiting_retry, .queued));
    try t.expect(legal(.failed, .queued));
    try t.expect(legal(.canceled, .queued));
    try t.expect(legal(.waiting_retry, .waiting_retry));
    try t.expect(!legal(.done, .running));
    try t.expect(!legal(.done, .queued));
    try t.expect(!legal(.canceled, .running));
    try t.expect(!legal(.queued, .done));
    try t.expect(!legal(.failed, .running));
    try t.expect(legal(.running, .submitting));
    try t.expect(legal(.submitting, .done));
    try t.expect(!legal(.canceled, .done));
}

test "liveness: a claimed active record is driven, a retired one is not live" {
    const t = std.testing;
    try t.expect((Liveness{ .state = .running, .claimed = true, .retired = false }).driven());
    try t.expect(!(Liveness{ .state = .running, .claimed = false, .retired = false }).driven());
    try t.expect((Liveness{ .state = .waiting_retry, .claimed = false, .retired = false }).live());
    try t.expect(!(Liveness{ .state = .done, .claimed = true, .retired = false }).live());
    try t.expect(!(Liveness{ .state = .running, .claimed = true, .retired = true }).live());
    try t.expect(!(Liveness{ .state = .failed, .claimed = true, .retired = false }).live());
}

test "admission: another window's running copy to the same disk blocks ours" {
    const t = std.testing;
    var scratch: [8]xferqueue.Slot = undefined;
    var out: [8]usize = undefined;
    const own = [_]xferqueue.Slot{
        .{ .dest = 1, .state = .queued },
        .{ .dest = 2, .state = .queued },
    };
    // Nothing foreign: both start.
    try t.expectEqualSlices(usize, &.{ 0, 1 }, admissible(&own, &.{}, &scratch, &out));
    // A foreign copy already writes to disk 1: only disk 2 starts.
    try t.expectEqualSlices(usize, &.{1}, admissible(&own, &.{1}, &scratch, &out));
    // The foreign run fills the global ceiling: nothing starts.
    const busy = [_]u64{ 10, 11, 12, 13 };
    try t.expectEqual(@as(usize, 0), admissible(&own, &busy, &scratch, &out).len);
    // Scratch too small: refuse rather than mis-decide.
    var tiny: [1]xferqueue.Slot = undefined;
    try t.expectEqual(@as(usize, 0), admissible(&own, &.{}, &tiny, &out).len);
}
