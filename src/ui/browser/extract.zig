//! "Extract Here": every archive of a selection into a folder of its own,
//! beside the archive, on the computer that has it (`mux/jobs/archive.zig`
//! `runExtractFolder`).

const std = @import("std");
const fsjob = @import("../../mux/fsjob.zig");
const jobs = @import("jobs.zig");
const nav = @import("nav.zig");
const opbatch = @import("opbatch.zig");
const ops = @import("ops.zig");
const paths = @import("../../filebrowser/paths.zig");
const types = @import("types.zig");
const BTab = types.BTab;
const BrowserView = @import("view.zig").BrowserView;

/// Whether `path`, an entry `tab` lists, is one that can be extracted.
pub fn isArchive(tab: *BTab, path: []const u8) bool {
    if (!paths.isArchivePath(path)) return false;
    const entry = nav.entryForPath(tab, path) orelse return true;
    return !entry.tdir;
}

/// Extract the archives among `selected`, each by itself. One that fails
/// stops no other; `opbatch` names those at the end.
pub fn extractHere(self: *BrowserView, tab: *BTab, selected: []const []const u8) void {
    if (tab.hc.state != .ready) return self.setStatusFmt("not connected to {s}", .{tab.hc.label()});
    var names: Named = .{ .allocator = self.allocator };
    defer names.deinit();
    const batch = ops.newBatchId();
    var started: usize = 0;
    var others: usize = 0;
    opbatch.begin(self, .extracted);
    defer opbatch.end(self);
    for (selected) |path| {
        if (!isArchive(tab, path)) {
            others += 1;
            continue;
        }
        if (start(self, tab, path, &names, batch)) started += 1 else opbatch.refused(self, .extracted, path, "could not be asked");
    }
    var buf: [120]u8 = undefined;
    const ending = if (started == 1) "" else "s";
    if (others == 0) return self.setStatusFmt("extracting {d} archive{s}", .{ started, ending });
    @import("conn.zig").tell(self, std.fmt.bufPrint(&buf, "Extracting {d} archive{s}, {d} other item{s} skipped", .{
        started, ending, others, if (others == 1) "" else "s",
    }) catch return);
}

fn start(self: *BrowserView, tab: *BTab, path: []const u8, names: *Named, batch: u64) bool {
    const dir = std.fs.path.dirname(path) orelse "/";
    var lbl: [300]u8 = undefined;
    const label = std.fmt.bufPrint(&lbl, "extract {s}", .{std.fs.path.basename(path)}) catch "extract archive";
    var to_buf: [4096]u8 = undefined;
    var to = dir;
    const alone = tab.hc.io().caps.extract_one_folder;
    if (!alone) {
        // This daemon extracts over what is there: give it a folder that is not.
        const name = names.next(tab, dir, paths.archiveStem(std.fs.path.basename(path))) orelse return false;
        to = std.fmt.bufPrint(&to_buf, "{s}/{s}", .{ if (dir.len == 1) "" else dir, name }) catch return false;
    }
    const before = self.pending_jobs.items.len;
    if (!self.startDaemonJobUndo(tab.hc, "extract", path, to, label, null, .{
        .pattern = if (alone) fsjob.ONE_FOLDER else "",
        .batch_id = batch,
    })) return false;
    opbatch.track(self, tab.hc, self.pending_jobs.items[before].req, .extracted, path, null);
    return true;
}

/// Free names in the folders of one command, those it handed out included.
const Named = struct {
    allocator: std.mem.Allocator,
    given: std.ArrayList([]u8) = .empty,
    dir: []const u8 = "",
    listing: ?*types.Dir = null,

    fn deinit(self: *Named) void {
        for (self.given.items) |path| self.allocator.free(path);
        self.given.deinit(self.allocator);
    }

    pub fn contains(self: *const Named, name: []const u8) bool {
        if (self.listing) |listing| if (listing.find(name) != null) return true;
        for (self.given.items) |path| {
            if (std.mem.eql(u8, std.fs.path.dirname(path) orelse "/", self.dir) and std.mem.eql(u8, std.fs.path.basename(path), name)) return true;
        }
        return false;
    }

    /// @return a name that lives as long as this
    fn next(self: *Named, tab: *BTab, dir: []const u8, name: []const u8) ?[]const u8 {
        self.dir = dir;
        self.listing = if (std.mem.eql(u8, tab.root.path, dir)) tab.root else tab.subdirByPath(dir);
        var buf: [1024]u8 = undefined;
        const pick = if (!self.contains(name)) name else paths.uniqueName(name, true, &buf, self) orelse return null;
        const path = std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ if (dir.len == 1) "" else dir, pick }) catch return null;
        self.given.append(self.allocator, path) catch {
            self.allocator.free(path);
            return null;
        };
        return std.fs.path.basename(path);
    }
};

test "archives for a daemon that knows no folder of their own each get a free name" {
    const t = std.testing;
    const a = t.allocator;
    var view = BrowserView{ .allocator = a, .widgets_dead = true };
    var hc = types.HostConn{ .view = &view, .host = null, .state = .ready };
    var root = types.Dir{ .allocator = a, .path = @constCast("/d"), .view_id = 1 };
    defer root.entries.deinit(a);
    try root.entries.append(a, .{ .name = @constCast("photos"), .kind = @constCast("dir"), .size = 0, .mode = 0, .mtime_ms = 0, .target = @constCast(""), .tdir = false });
    var tab = BTab{ .view = &view, .hc = &hc, .root = &root, .page = undefined, .listing_box = undefined, .colview = undefined, .tab_label = undefined };

    var names: Named = .{ .allocator = a };
    defer names.deinit();
    try t.expectEqualStrings("photos (copy)", names.next(&tab, "/d", "photos").?);
    try t.expectEqualStrings("photos (copy 2)", names.next(&tab, "/d", "photos").?);
    try t.expectEqualStrings("notes", names.next(&tab, "/d", "notes").?);
    try t.expectEqualStrings("notes (copy)", names.next(&tab, "/d", "notes").?);
    // Another folder, which is not listed: only what was given counts.
    try t.expectEqualStrings("photos", names.next(&tab, "/e", "photos").?);
}
