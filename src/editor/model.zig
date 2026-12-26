//! GTK-free persisted state of an editor pane face (layout.zig's
//! `PaneSpec.editor`), and of one half of the editor's own window
//! (`editor/session.zig`). A LAYOUT leaves unsaved text out: it reopens
//! the files from disk, as it starts new shells. The window's session
//! names the journal record holding it in `FileState.text`.

const std = @import("std");

pub const FileState = struct {
    /// Host-qualified location spec ("/path" or "host:/path").
    spec: []const u8 = "",
    /// Primary caret byte offset at save time (clamped on restore).
    cursor: u64 = 0,
    /// First VISIBLE line at save time. A line, not the editor's
    /// (line, wrapped row, px) anchor: the wrapped row depends on the
    /// window width and the soft-wrap flag, so it is meaningless in a
    /// file that is reopened in a different pane.
    top_line: u64 = 0,
    /// Host-qualified root of the project the document belonged to
    /// (`editor/project.zig`), or "" for a loose file.
    ///
    /// The association is RE-DERIVED from the path on restore, which is
    /// the authoritative answer; this is what the face shows until that
    /// round trip lands, so a restored window does not flash "no
    /// project" at every tab.
    project: []const u8 = "",
    /// Journal record (`editor/journal.zig`) with this document's unsaved
    /// text, "" when it has none. With an empty `spec`: a note that was
    /// never saved to a file.
    text: []const u8 = "",
    /// Order of last use within the window, higher = more recent.
    used: u64 = 0,
};

pub const PaneState = struct {
    files: []const FileState = &.{},
    /// Index into `files` of the active tab.
    active: u64 = 0,
};

test "editor PaneState keeps every field, and an older layout gets the defaults" {
    const testjson = @import("../util/testjson.zig");
    try testjson.expectKeepsAll(PaneState);
    try testjson.expectReads(PaneState, "{\"files\":[{\"spec\":\"/x.txt\",\"cursor\":3}]}", .{
        .files = &.{.{ .spec = "/x.txt", .cursor = 3, .top_line = 0, .project = "", .text = "", .used = 0 }},
        .active = 0,
    });
}
