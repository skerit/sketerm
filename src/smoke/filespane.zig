//! A file browser pane under test, as its own window describes it.
//!
//! The `browser-rows` verification command says where every row and
//! control is, so a stage clicks the thing it means wherever the layout
//! has put it, and a row's name is read off the picture inside its own
//! box: out of a whole window tesseract misses rows that are plainly
//! there, and a still picture reads the same way every time.

const std = @import("std");
const appdrive = @import("../ipc/appdrive.zig");
const clock = @import("../util/clock.zig");
const patience = @import("patience.zig");
const ocr = @import("../util/ocr.zig");
const png = @import("../util/png.zig");
const ctlsock = @import("ctlsock.zig");

pub const Point = struct { x: f64, y: f64 };

/// The controls around the rows, by their names in the report.
pub const Control = enum { back, info, transfers, filter, folder_tab };

/// In the window surface's coordinates, spelled the way GTK spells one.
const Box = struct {
    origin: Point,
    size: struct { width: f64, height: f64 },

    fn region(self: Box) ?appdrive.App.Region {
        if (self.origin.x < 0 or self.origin.y < 0 or self.size.width < 1 or self.size.height < 1) return null;
        return .{
            .x = @intFromFloat(self.origin.x),
            .y = @intFromFloat(self.origin.y),
            .w = @intFromFloat(self.size.width),
            .h = @intFromFloat(self.size.height),
        };
    }
};

const Row = struct {
    path: []const u8,
    /// Where a click on the row's name lands.
    label_x: f64,
    y: f64,
    /// Null while the name has no place yet.
    name: ?Box = null,
    /// The version-control mark, and what its tooltip says.
    git: []const u8 = "",
    git_tip: []const u8 = "",
    reads: []const u8 = "",
};

const Listing = struct {
    path: []const u8 = "",
    rows: []const Row = &.{},
    selected: []const []const u8 = &.{},
    /// How many folder tabs the pane has, and which one this is.
    folders: usize = 0,
    folder: usize = 0,
    frame: i64 = 0,
    renaming: []const u8 = "",
    render_waits: bool = false,
    sort: []const u8 = "",
    binds: u64 = 0,
    strayed: u64 = 0,
    band: ?bool = null,
    bar: [4]?Point = @splat(null),
    controls: struct {
        back: ?Point = null,
        info: ?Point = null,
        transfers: ?Point = null,
        filter: ?Point = null,
        folder_tab: ?Point = null,
    } = .{},

    fn find(self: Listing, name: []const u8) ?Row {
        for (self.rows) |r| if (std.mem.eql(u8, std.fs.path.basename(r.path), name)) return r;
        return null;
    }
};

const Rows = struct { ok: bool = false, listing: Listing = .{} };
const Said = struct { ok: bool = false, places: struct { status: []const u8 = "", toast: []const u8 = "", undos: usize = 0, redos: usize = 0 } = .{} };

pub const FilesPane = struct {
    allocator: std.mem.Allocator,
    app: *appdrive.App,
    win: u32,
    pane: u32,
    /// Remote-control socket of the window's process, which answers these
    /// questions only under SKETERM_VERIFY_TREE.
    sock: [108:0]u8 = @splat(0),

    pub fn init(allocator: std.mem.Allocator, app: *appdrive.App, win: u32, pane: u32, sock_path: []const u8) FilesPane {
        var self: FilesPane = .{ .allocator = allocator, .app = app, .win = win, .pane = pane };
        const n = @min(sock_path.len, self.sock.len);
        @memcpy(self.sock[0..n], sock_path[0..n]);
        return self;
    }

    /// `ctlsock.acted` for this window.
    pub fn acted(self: *const FilesPane) void {
        ctlsock.acted(self.allocator, self.app, std.mem.sliceTo(&self.sock, 0));
    }

    /// Wait until the row called `name` is on screen and reads so there.
    /// @return where to click it. Null at the deadline, and what was
    /// there instead is on stderr.
    pub fn row(self: *const FilesPane, name: []const u8, timeout_ms: i64) ?Point {
        const stem = std.fs.path.stem(name);
        const deadline = clock.nowMs() + patience.wait(timeout_ms);
        // A row that just moved is reported where it was, and the picture
        // agrees, until the listing is laid out again: its place counts once
        // the window has drawn a frame and the row still stands there.
        var before: ?struct { at: Point, frame: i64 } = null;
        while (true) {
            if (self.report()) |rep| {
                defer rep.deinit();
                if (rep.value.listing.find(name)) |r| {
                    const at: Point = .{ .x = r.label_x, .y = r.y };
                    const frame = rep.value.listing.frame;
                    if (before) |b| if (frame > b.frame and std.meta.eql(b.at, at)) {
                        var text: [256]u8 = undefined;
                        // Without tesseract the window's word is all there is.
                        if (!ocr.available() or ocr.shows(self.read(r, stem, &text), stem)) return at;
                    };
                    before = .{ .at = at, .frame = frame };
                } else before = null;
            }
            if (clock.nowMs() >= deadline) break;
            self.pump(30);
        }
        self.explain(name);
        return null;
    }

    /// Wait until a row on screen is called `name`, whether or not its
    /// column is wide enough to read that.
    pub fn listed(self: *const FilesPane, name: []const u8, timeout_ms: i64) bool {
        return self.reaches(name, timeout_ms, struct {
            fn done(listing: Listing, wanted: []const u8) bool {
                return listing.find(wanted) != null;
            }
        }.done);
    }

    /// Wait until no row on screen is called `name`.
    pub fn rowGone(self: *const FilesPane, name: []const u8, timeout_ms: i64) bool {
        return self.reaches(name, timeout_ms, struct {
            fn done(listing: Listing, wanted: []const u8) bool {
                return listing.find(wanted) == null;
            }
        }.done);
    }

    /// Wait until the row called `name`, and no other, is selected. False
    /// also says on stderr what was selected instead.
    pub fn selectedIs(self: *const FilesPane, name: []const u8, timeout_ms: i64) bool {
        if (self.reaches(name, timeout_ms, struct {
            fn done(listing: Listing, wanted: []const u8) bool {
                return listing.selected.len == 1 and std.mem.eql(u8, std.fs.path.basename(listing.selected[0]), wanted);
            }
        }.done)) return true;
        const rep = self.report() orelse return false;
        defer rep.deinit();
        std.debug.print("smoke: \"{s}\" is not the selection, but these {d}:\n", .{ name, rep.value.listing.selected.len });
        for (rep.value.listing.selected) |path| std.debug.print("smoke:   {s}\n", .{path});
        return false;
    }

    /// Wait until the row called `name` is selected, whatever else is.
    pub fn selects(self: *const FilesPane, name: []const u8, timeout_ms: i64) bool {
        return self.reaches(name, timeout_ms, struct {
            fn done(listing: Listing, wanted: []const u8) bool {
                for (listing.selected) |path| if (std.mem.eql(u8, std.fs.path.basename(path), wanted)) return true;
                return false;
            }
        }.done);
    }

    /// Wait until `text` stands in the row whose name is typed; "" for no such row.
    pub fn renames(self: *const FilesPane, text: []const u8, timeout_ms: i64) bool {
        return self.reaches(text, timeout_ms, struct {
            fn done(listing: Listing, wanted: []const u8) bool {
                return std.mem.eql(u8, listing.renaming, wanted);
            }
        }.done);
    }

    /// Wait until news of the folder waits for the end of a rename.
    pub fn renderWaits(self: *const FilesPane, timeout_ms: i64) bool {
        return self.reaches("", timeout_ms, struct {
            fn done(listing: Listing, _: []const u8) bool {
                return listing.render_waits;
            }
        }.done);
    }

    /// Wait until the rows are sorted by `key`.
    pub fn sortedBy(self: *const FilesPane, key: []const u8, timeout_ms: i64) bool {
        return self.reaches(key, timeout_ms, struct {
            fn done(listing: Listing, wanted: []const u8) bool {
                return std.mem.eql(u8, listing.sort, wanted);
            }
        }.done);
    }

    /// Name cells drawn so far, and how far off the files of their rows were looked for.
    pub fn drawn(self: *const FilesPane) ?struct { binds: u64, strayed: u64 } {
        const rep = self.report() orelse return null;
        defer rep.deinit();
        return .{ .binds = rep.value.listing.binds, .strayed = rep.value.listing.strayed };
    }

    /// Whether every row on screen reads the name of its own file, now. The
    /// ones that do not are on stderr.
    pub fn readsTrue(self: *const FilesPane) bool {
        const rep = self.report() orelse return false;
        defer rep.deinit();
        var wrong: usize = 0;
        for (rep.value.listing.rows) |r| {
            const own = std.fs.path.basename(r.path);
            if (std.mem.eql(u8, r.reads, own)) continue;
            wrong += 1;
            std.debug.print("smoke: the row of {s} reads \"{s}\"\n", .{ own, r.reads });
        }
        return wrong == 0 and rep.value.listing.rows.len > 0;
    }

    /// Wait until the pane shows a folder called `name`.
    pub fn folderIs(self: *const FilesPane, name: []const u8, timeout_ms: i64) bool {
        return self.reaches(name, timeout_ms, struct {
            fn done(listing: Listing, wanted: []const u8) bool {
                return std.mem.eql(u8, std.fs.path.basename(listing.path), wanted);
            }
        }.done);
    }

    /// The same, for the end of its path.
    pub fn pathEnds(self: *const FilesPane, end: []const u8, timeout_ms: i64) bool {
        return self.reaches(end, timeout_ms, struct {
            fn done(listing: Listing, wanted: []const u8) bool {
                return std.mem.endsWith(u8, listing.path, wanted);
            }
        }.done);
    }

    /// Wait until the pane shows a folder called `name`, as tab `at` of `of`.
    pub fn folderTabIs(self: *const FilesPane, name: []const u8, at: usize, of: usize, timeout_ms: i64) bool {
        const deadline = clock.nowMs() + patience.wait(timeout_ms);
        while (true) : (self.pump(25)) {
            const rep = self.report() orelse {
                if (clock.nowMs() >= deadline) return false;
                continue;
            };
            defer rep.deinit();
            const is = rep.value.listing;
            if (is.folder == at and is.folders == of and std.mem.eql(u8, std.fs.path.basename(is.path), name)) return true;
            if (clock.nowMs() < deadline) continue;
            std.debug.print("smoke: pane {d} shows {s}, tab {d} of {d}, and not {s}, tab {d} of {d}\n", .{ self.pane, is.path, is.folder + 1, is.folders, name, at + 1, of });
            return false;
        }
    }

    /// Whether exactly `names` are selected before the deadline; what is selected instead is on stderr.
    pub fn selectsJust(self: *const FilesPane, names: []const []const u8, timeout_ms: i64) bool {
        const deadline = clock.nowMs() + patience.wait(timeout_ms);
        while (true) {
            if (self.report()) |rep| {
                defer rep.deinit();
                const selected = rep.value.listing.selected;
                const all = for (selected) |path| {
                    for (names) |name| {
                        if (std.mem.eql(u8, std.fs.path.basename(path), name)) break;
                    } else break false;
                } else selected.len == names.len;
                if (all) return true;
                if (clock.nowMs() >= deadline) {
                    std.debug.print("smoke: selected, and not {d} files:", .{names.len});
                    for (selected) |path| std.debug.print(" {s}", .{std.fs.path.basename(path)});
                    std.debug.print("\n", .{});
                }
            }
            if (clock.nowMs() >= deadline) return false;
            self.pump(30);
        }
    }

    /// Whether a rubber band is being drawn now; null when the window does not say.
    pub fn banded(self: *const FilesPane) ?bool {
        const rep = self.report() orelse return null;
        defer rep.deinit();
        return rep.value.listing.band;
    }

    /// Wait until `which` is on screen and at rest. @return its centre.
    pub fn control(self: *const FilesPane, comptime which: Control, timeout_ms: i64) ?Point {
        const deadline = clock.nowMs() + patience.wait(timeout_ms);
        var last: ?Point = null;
        while (true) {
            const now: ?Point = if (self.report()) |rep| at: {
                defer rep.deinit();
                break :at @field(rep.value.listing.controls, @tagName(which));
            } else null;
            if (now) |n| if (last) |l| if (n.x == l.x and n.y == l.y) return n;
            last = now;
            if (clock.nowMs() >= deadline) break;
            self.pump(30);
        }
        std.debug.print("smoke: the file browser shows no {s} control\n", .{@tagName(which)});
        return null;
    }

    /// Wait until the folder `up` levels above the one shown stands still in the address bar. @return its centre.
    pub fn folderInBar(self: *const FilesPane, up: usize, timeout_ms: i64) ?Point {
        const deadline = clock.nowMs() + patience.wait(timeout_ms);
        var last: ?Point = null;
        while (true) {
            const now: ?Point = if (self.report()) |rep| at: {
                defer rep.deinit();
                break :at rep.value.listing.bar[up];
            } else null;
            if (now) |n| if (last) |l| if (n.x == l.x and n.y == l.y) return n;
            last = now;
            if (clock.nowMs() >= deadline) return null;
            self.pump(100);
        }
    }

    /// Wait until `which` is not on screen any more.
    pub fn controlGone(self: *const FilesPane, comptime which: Control, timeout_ms: i64) bool {
        return self.reaches("", timeout_ms, struct {
            fn done(listing: Listing, _: []const u8) bool {
                return @field(listing.controls, @tagName(which)) == null;
            }
        }.done);
    }

    /// Wait until the status line or a toast says `text`. Either may be
    /// gone again before a picture of it is read.
    pub fn says(self: *const FilesPane, text: []const u8, timeout_ms: i64) bool {
        const deadline = clock.nowMs() + patience.wait(timeout_ms);
        while (true) {
            if (self.ask(Said, "browser-places")) |rep| {
                defer rep.deinit();
                const said = rep.value.places;
                if (std.mem.indexOf(u8, said.status, text) != null or std.mem.indexOf(u8, said.toast, text) != null) return true;
            }
            if (clock.nowMs() >= deadline) return false;
            self.pump(30);
        }
    }

    /// How many operations the window can take back; null when it does not say.
    pub fn undos(self: *const FilesPane) ?usize {
        const rep = self.ask(Said, "browser-places") orelse return null;
        defer rep.deinit();
        return rep.value.places.undos;
    }

    /// Wait until an operation is finished for the window, not only on the
    /// disk: it can be taken back, which `before` of them could be already.
    pub fn undoable(self: *const FilesPane, before: ?usize, timeout_ms: i64) bool {
        const deadline = clock.nowMs() + patience.wait(timeout_ms);
        while (true) : (self.pump(30)) {
            if (self.undos()) |now| if (now > before orelse return false) return true;
            if (clock.nowMs() >= deadline) return false;
        }
    }

    /// Wait until the row of `name` has the version-control mark `mark`, which `tip` explains.
    pub fn marked(self: *const FilesPane, name: []const u8, mark: []const u8, tip: []const u8, timeout_ms: i64) bool {
        const deadline = clock.nowMs() + patience.wait(timeout_ms);
        while (true) : (self.pump(30)) {
            const last = clock.nowMs() >= deadline;
            if (self.report()) |rep| {
                defer rep.deinit();
                for (rep.value.listing.rows) |r| {
                    if (!std.mem.eql(u8, std.fs.path.basename(r.path), name)) continue;
                    if (std.mem.eql(u8, r.git, mark) and std.mem.eql(u8, r.git_tip, tip)) return true;
                    if (last) std.debug.print("smoke: {s} has the mark \"{s}\" ({s}), not \"{s}\" ({s})\n", .{ name, r.git, r.git_tip, mark, tip });
                }
            }
            if (last) return false;
        }
    }

    /// Like `undoable` for the taking back of one, after which it can be done again.
    pub fn redoable(self: *const FilesPane, timeout_ms: i64) bool {
        const deadline = clock.nowMs() + patience.wait(timeout_ms);
        while (true) : (self.pump(30)) {
            if (self.ask(Said, "browser-places")) |rep| {
                defer rep.deinit();
                if (rep.value.places.redos > 0) return true;
            }
            if (clock.nowMs() >= deadline) return false;
        }
    }

    fn reaches(self: *const FilesPane, wanted: []const u8, timeout_ms: i64, comptime done: fn (Listing, []const u8) bool) bool {
        const deadline = clock.nowMs() + patience.wait(timeout_ms);
        while (true) {
            if (self.report()) |rep| {
                defer rep.deinit();
                if (done(rep.value.listing, wanted)) {
                    // What it says is on screen as well, for a click or a reading.
                    ctlsock.drawn(self.allocator, self.app, std.mem.sliceTo(&self.sock, 0));
                    return true;
                }
            }
            if (clock.nowMs() >= deadline) return false;
            self.pump(30);
        }
    }

    fn report(self: *const FilesPane) ?std.json.Parsed(Rows) {
        return self.ask(Rows, "browser-rows");
    }

    /// The window's answer to `command`; null when it gives none.
    fn ask(self: *const FilesPane, comptime T: type, comptime command: []const u8) ?std.json.Parsed(T) {
        var buf: [96]u8 = undefined;
        const request = std.fmt.bufPrint(&buf, "{{\"cmd\":\"" ++ command ++ "\",\"pane\":{d}}}\n", .{self.pane}) catch return null;
        const reply = ctlsock.roundtrip(self.allocator, self.app, std.mem.sliceTo(&self.sock, 0), request) orelse return null;
        defer self.allocator.free(reply);
        const parsed = std.json.parseFromSlice(T, self.allocator, reply, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return null;
        if (parsed.value.ok) return parsed;
        parsed.deinit();
        return null;
    }

    /// What the picture has in the row's name box: a reading that shows
    /// `want` if any size gives one.
    fn read(self: *const FilesPane, r: Row, want: []const u8, out: *[256]u8) []const u8 {
        const region = (r.name orelse return "").region() orelse return "";
        _ = self.app.drainLive(2_000);
        const shot = self.app.snapshotRgba(self.win, region) catch return "";
        defer self.allocator.free(shot.px);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var text: []const u8 = "";
        for ([_]u32{ 1, 2, 3 }) |scale| {
            const px = if (scale == 1) shot.px else png.upscaleRgba(a, shot.px, shot.w, shot.h, scale) catch continue;
            text = (ocr.recognize(a, px, shot.w * scale, shot.h * scale, .{ .psm = 7 }) catch continue).text;
            if (ocr.shows(text, want)) break;
        }
        const n = @min(text.len, out.len);
        @memcpy(out[0..n], text[0..n]);
        return out[0..n];
    }

    fn explain(self: *const FilesPane, name: []const u8) void {
        const rep = self.report() orelse return std.debug.print("smoke: no row \"{s}\": the window does not describe its file browser\n", .{name});
        defer rep.deinit();
        const listing = rep.value.listing;
        std.debug.print("smoke: no row reads \"{s}\" in {s}, {d} rows on screen\n", .{ name, listing.path, listing.rows.len });
        for (listing.rows) |r| {
            var text: [256]u8 = undefined;
            const own = std.fs.path.basename(r.path);
            std.debug.print("smoke:   {s} at {d:.0},{d:.0} reads \"{s}\"\n", .{ own, r.label_x, r.y, self.read(r, std.fs.path.stem(own), &text) });
        }
    }

    fn pump(self: *const FilesPane, ms: i64) void {
        const until = clock.nowMs() + ms;
        while (clock.nowMs() < until) _ = self.app.pumpOnce(20);
    }
};
