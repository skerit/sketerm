//! What kind of work a daemon job is, from the wire verb that started
//! it. The transfers button, its popover and the status line phrase a job by this,
//! and it decides whether the job's `done`/`total` are bytes or items.
//!
//! The verb vocabulary is `fsjob.Op`; the switch below is exhaustive
//! over it, so a verb added to the helper does not compile until this
//! module says what the browser shows for it.

const std = @import("std");
const fsjob = @import("../mux/fsjob.zig");

pub const JobOp = enum {
    copy,
    move,
    trash,
    restore,
    delete,
    /// A search, live query or panelize stream: it fills a tab of its
    /// own and never belongs in the transfers popover.
    query,
    other,

    /// Classify a wire verb. `delete_src` is the cross_copy move flag;
    /// the plain `copy` verb never moves (a same-host move is a rename,
    /// not a job). The inline `delete` fs op is not a job verb but is
    /// phrased like one when a row carries it.
    pub fn fromWire(op: []const u8, delete_src: bool) JobOp {
        if (std.mem.eql(u8, op, "delete")) return .delete;
        const verb = std.meta.stringToEnum(fsjob.Op, op) orelse return .other;
        return switch (verb) {
            .copy, .cross_copy => if (delete_src) .move else .copy,
            .trash => .trash,
            .trash_restore => .restore,
            .delete_tree, .secure_delete => .delete,
            .find, .grep, .panelize, .live_find, .tag_find, .tree_files => .query,
            .hash,
            .extract,
            .archive_create,
            .archive_list,
            .archive_extract,
            .thumbnail,
            .preview,
            .dir_size,
            .perm_tree,
            .media_meta,
            .preview_transport,
            .preview_stream,
            .git_status,
            .diff,
            .split,
            .combine,
            .git_diff,
            .disk_usage,
            .settle,
            => .other,
        };
    }

    /// Whether the job's `done`/`total` counters are bytes (a copy or
    /// move) rather than entries handled (trash, delete, restore).
    pub fn countsBytes(self: JobOp) bool {
        return self == .copy or self == .move;
    }

    /// Whether the job shows in the transfers button and popover at all.
    pub fn inTransfers(self: JobOp) bool {
        return self != .query;
    }

    /// The present-tense verb for a running job of this kind.
    pub fn activeVerb(self: JobOp) []const u8 {
        return switch (self) {
            .copy => "Copying",
            .move => "Moving",
            .trash => "Trashing",
            .restore => "Restoring",
            .delete => "Deleting",
            .query => "Searching",
            .other => "Working on",
        };
    }

    /// The past-tense verb for a finished job of this kind.
    pub fn doneVerb(self: JobOp) []const u8 {
        return switch (self) {
            .copy => "Copied",
            .move => "Moved",
            .trash => "Trashed",
            .restore => "Restored",
            .delete => "Deleted",
            .query => "Searched",
            .other => "Finished",
        };
    }
};

test "wire verbs classify, and only copies count bytes" {
    const t = std.testing;
    try t.expectEqual(JobOp.copy, JobOp.fromWire("copy", false));
    try t.expectEqual(JobOp.move, JobOp.fromWire("cross_copy", true));
    try t.expectEqual(JobOp.copy, JobOp.fromWire("cross_copy", false));
    try t.expectEqual(JobOp.trash, JobOp.fromWire("trash", false));
    try t.expectEqual(JobOp.restore, JobOp.fromWire("trash_restore", false));
    try t.expectEqual(JobOp.delete, JobOp.fromWire("delete_tree", false));
    try t.expectEqual(JobOp.delete, JobOp.fromWire("secure_delete", false));
    try t.expectEqual(JobOp.delete, JobOp.fromWire("delete", false));
    try t.expectEqual(JobOp.query, JobOp.fromWire("find", false));
    try t.expectEqual(JobOp.query, JobOp.fromWire("live_find", false));
    try t.expectEqual(JobOp.query, JobOp.fromWire("panelize", false));
    try t.expectEqual(JobOp.other, JobOp.fromWire("hash", false));
    try t.expectEqual(JobOp.other, JobOp.fromWire("perm_tree", false));
    try t.expectEqual(JobOp.other, JobOp.fromWire("archive_create", false));
    try t.expectEqual(JobOp.other, JobOp.fromWire("flat", false));
    try t.expect(JobOp.copy.countsBytes());
    try t.expect(!JobOp.trash.countsBytes());
    try t.expect(!JobOp.query.inTransfers());
    try t.expectEqualStrings("Copying", JobOp.copy.activeVerb());
    try t.expectEqualStrings("Moved", JobOp.move.doneVerb());
}
