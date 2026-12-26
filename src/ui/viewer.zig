//! Standalone Sketerm Viewer window and shared daemon-backed image loader.

const std = @import("std");
const c = @import("../c.zig").c;
const model = @import("../viewer.zig");
const cmds = @import("../viewer_commands.zig");
const paths = @import("../filebrowser/paths.zig");
const decoder = @import("image_decoder.zig");
const image_canvas = @import("image_canvas.zig");
const hostmount = @import("hostmount.zig");
const hexdump = @import("../filebrowser/hexdump.zig");
const textenc = @import("../util/textenc.zig");
const cast = @import("../util/cast.zig");
const fsdrive = @import("../ipc/fsdrive.zig");
const muxclient = @import("../mux/client.zig");
const Config = @import("../config.zig").Config;
const dirsweep = @import("../util/dirsweep.zig");
const dragspecs = @import("dragspecs.zig");
const filedrop = @import("filedrop.zig");
const castbox = @import("castbox.zig");
const Terminal = @import("../terminal.zig").Terminal;
const Playbar = @import("playbar.zig").Playbar;
const input = @import("input.zig");
const browser_openwith = @import("browser/openwith.zig");
const format = @import("../filebrowser/format.zig");
const chrome = @import("viewerchrome.zig");
const confirm = @import("confirm.zig");
const siblingapp = @import("siblingapp.zig");
const OwnSettings = @import("ownsettings.zig").OwnSettings;
const mediaretire = @import("mediaretire.zig");
const remotestream = @import("remotestream.zig");
const crashlog = @import("../util/crashlog.zig");
const imagepolicy = @import("../util/imagepolicy.zig");
const pdflocal = @import("../filebrowser/pdflocal.zig");
const fsjob = @import("../mux/fsjob.zig");

pub const Variant = enum { preview, original, external_copy, head };
const PREVIEW_BYTES_MAX: usize = 2 << 20;
/// Bounded head fetched for text/hex content (`.head` loads).
pub const HEAD_BYTES_MAX: usize = 256 << 10;
const ORIGINAL_BYTES_MAX: usize = 128 << 20;
/// A sized preview may be `imagepolicy.MAX_BOUND` on its longest side.
const PREVIEW_PIXELS_MAX: usize = @as(usize, imagepolicy.MAX_BOUND) * imagepolicy.MAX_BOUND;
const ORIGINAL_PIXELS_MAX: usize = 64 * 1024 * 1024;
const ORIGINAL_ANIMATION_BYTES_MAX: usize = 256 << 20;
const LOAD_TIMEOUT_MS: i64 = 120_000;

/// What a `.head` load's bytes ARE: file content to classify as text
/// or hex, or a listing the loader already rendered as text (a folder's
/// entries, an archive's member table) that must never be hex-dumped.
pub const HeadKind = enum { bytes, directory, archive };

pub const LoadResult = struct {
    variant: Variant,
    decoded: ?decoder.Decoded = null,
    /// Raw head bytes for a `.head` load (c_allocator-owned).
    head: ?[]u8 = null,
    head_kind: HeadKind = .bytes,
    /// One-line summary of a listing head ("3 folders, 12 files").
    summary: [96]u8 = undefined,
    summary_len: usize = 0,
    source_bytes: usize = 0,
    message: [320]u8 = undefined,
    message_len: usize = 0,
    metadata: [1024]u8 = undefined,
    metadata_len: usize = 0,
    materialized: [4096:0]u8 = @splat(0),
    materialized_len: usize = 0,
    /// A quick low-resolution stand-in shown while this load's real
    /// preview is still on its way; it never chains further loads.
    interim: bool = false,
    /// The host's preview job failed because its generator is not
    /// installed (`fsjob.NO_GENERATOR_KIND`).
    no_generator: bool = false,

    pub fn messageText(self: *const LoadResult) []const u8 {
        return self.message[0..self.message_len];
    }

    pub fn metadataText(self: *const LoadResult) []const u8 {
        return self.metadata[0..self.metadata_len];
    }

    pub fn summaryText(self: *const LoadResult) []const u8 {
        return self.summary[0..self.summary_len];
    }

    fn setError(self: *LoadResult, err: anyerror) void {
        self.setMessage(@errorName(err));
    }

    fn setMessage(self: *LoadResult, text: []const u8) void {
        self.message_len = @min(text.len, self.message.len);
        @memcpy(self.message[0..self.message_len], text[0..self.message_len]);
    }

    fn deinit(self: *LoadResult) void {
        if (self.decoded) |*image| image.deinit(std.heap.c_allocator);
        if (self.head) |bytes| std.heap.c_allocator.free(bytes);
        self.head = null;
        if (self.materialized_len > 0) _ = c.unlink(&self.materialized);
    }
};

pub const LoadCallback = *const fn (?*anyopaque, *LoadResult) void;

/// A daemon connection kept between loads (see LoadTarget.takeConn).
const CachedConn = struct {
    host: ?[]u8,
    fs: fsdrive.Fs,

    fn destroy(self: *CachedConn) void {
        self.fs.deinit();
        if (self.host) |h| std.heap.c_allocator.free(h);
    }
};

/// Refcounted liveness fence shared by detached loader workers and a UI owner.
pub const LoadTarget = struct {
    mutex: c.pthread_mutex_t = undefined,
    refs: u32 = 1,
    alive: bool = true,
    generation: u64 = 0,
    active_fd: c_int = -1,
    active: bool = false,
    pending: ?*LoadWork = null,
    callback: LoadCallback,
    context: ?*anyopaque,
    /// The connection the last load used, kept for the next load on
    /// the same host: Quick Look steps through a remote folder with
    /// arrow keys, and a fresh ssh dial per keystroke WAS the latency.
    /// Under the mutex; the worker takes it out for one load and puts
    /// it back afterwards (`takeConn`/`giveConn`).
    cached: ?CachedConn = null,
    /// A cancel shut the active fd down while the worker held the
    /// connection out, so the put-back must drop it rather than cache
    /// a dead socket.
    conn_poisoned: bool = false,
    /// Longest side (device px) of the area images are shown in, sent
    /// as a sized preview's bound; 0 = not allocated yet. Under the mutex.
    display_bound: u32 = 0,

    pub fn create(callback: LoadCallback, context: ?*anyopaque) ?*LoadTarget {
        const allocator = std.heap.c_allocator;
        const self = allocator.create(LoadTarget) catch return null;
        self.* = .{ .callback = callback, .context = context };
        if (c.pthread_mutex_init(&self.mutex, null) != 0) {
            allocator.destroy(self);
            return null;
        }
        return self;
    }

    fn lock(self: *LoadTarget) void {
        _ = c.pthread_mutex_lock(&self.mutex);
    }

    fn unlock(self: *LoadTarget) void {
        _ = c.pthread_mutex_unlock(&self.mutex);
    }

    fn unref(self: *LoadTarget) void {
        self.lock();
        self.refs -= 1;
        const destroy = self.refs == 0;
        self.unlock();
        if (destroy) {
            _ = c.pthread_mutex_destroy(&self.mutex);
            std.heap.c_allocator.destroy(self);
        }
    }

    /// Abort the in-flight load's socket. Under the lock; the worker
    /// learns of it when it puts the connection back.
    fn shutdownActive(self: *LoadTarget) void {
        if (self.active_fd >= 0) {
            _ = c.shutdown(self.active_fd, c.SHUT_RDWR);
            self.conn_poisoned = true;
        }
        self.active_fd = -1;
    }

    pub fn close(self: *LoadTarget) void {
        self.lock();
        self.alive = false;
        self.generation +%= 1;
        self.shutdownActive();
        const pending = self.pending;
        self.pending = null;
        var cached = self.cached;
        self.cached = null;
        self.unlock();
        if (cached) |*conn| conn.destroy();
        if (pending) |work| discardWork(work);
        self.unref();
    }

    pub fn cancel(self: *LoadTarget) void {
        self.lock();
        self.generation +%= 1;
        if (self.generation == 0) self.generation = 1;
        self.shutdownActive();
        const pending = self.pending;
        self.pending = null;
        self.unlock();
        if (pending) |work| discardWork(work);
    }

    /// The kept connection for `host`, if any. Worker thread only; a
    /// kept connection for another host is dropped, since a viewer
    /// batch lives on one host.
    fn takeConn(self: *LoadTarget, host: ?[]const u8) ?fsdrive.Fs {
        self.lock();
        var cached = self.cached orelse {
            self.unlock();
            return null;
        };
        self.cached = null;
        self.conn_poisoned = false;
        self.unlock();
        if (!paths.hostEq(cached.host, host)) {
            cached.destroy();
            return null;
        }
        if (cached.host) |h| std.heap.c_allocator.free(h);
        return cached.fs;
    }

    /// Put a load's connection back for the next load, or close it:
    /// `reusable` is false after a transport failure, and a cancel that
    /// shut the socket down meanwhile poisons it.
    fn giveConn(self: *LoadTarget, host: ?[]const u8, fs: *fsdrive.Fs, reusable: bool) void {
        self.lock();
        const keep = reusable and self.alive and !self.conn_poisoned;
        self.conn_poisoned = false;
        var stale = self.cached;
        self.cached = null;
        if (keep) {
            const owned: ?[]u8 = if (host) |h| (std.heap.c_allocator.dupe(u8, h) catch null) else null;
            if (host == null or owned != null) {
                self.cached = .{ .host = owned, .fs = fs.* };
                self.unlock();
                if (stale) |*old| old.destroy();
                return;
            }
        }
        self.unlock();
        if (stale) |*old| old.destroy();
        fs.deinit();
    }

    fn registerFd(self: *LoadTarget, generation: u64, fd: c_int) bool {
        self.lock();
        defer self.unlock();
        if (!self.alive or self.generation != generation) return false;
        self.active_fd = fd;
        return true;
    }

    fn clearFd(self: *LoadTarget, generation: u64, fd: c_int) void {
        self.lock();
        if (self.generation == generation and self.active_fd == fd) self.active_fd = -1;
        self.unlock();
    }

    fn current(self: *LoadTarget, generation: u64) bool {
        self.lock();
        defer self.unlock();
        return self.alive and self.generation == generation;
    }

    /// Record the image area's size for the next loads' sized previews.
    pub fn setDisplayBound(self: *LoadTarget, bound: u32) void {
        self.lock();
        defer self.unlock();
        self.display_bound = bound;
    }

    pub fn start(self: *LoadTarget, spec: []const u8, variant: Variant) bool {
        const allocator = std.heap.c_allocator;
        const work = allocator.create(LoadWork) catch return false;
        work.* = .{
            .target = self,
            .generation = 0,
            .spec = allocator.dupe(u8, spec) catch {
                allocator.destroy(work);
                return false;
            },
            .variant = variant,
        };
        self.lock();
        work.display_bound = self.display_bound;
        if (!self.alive) {
            self.unlock();
            allocator.free(work.spec);
            allocator.destroy(work);
            return false;
        }
        self.generation +%= 1;
        if (self.generation == 0) self.generation = 1;
        self.shutdownActive();
        work.generation = self.generation;
        const superseded = self.pending;
        self.pending = null;
        self.refs += 1; // the queued/running work's reference
        if (self.active) {
            self.pending = work;
            self.unlock();
            if (superseded) |old| discardWork(old);
            return true;
        }
        self.active = true;
        const thread = std.Thread.spawn(.{}, loadThread, .{work}) catch {
            self.active = false;
            self.refs -= 1;
            self.unlock();
            allocator.free(work.spec);
            allocator.destroy(work);
            return false;
        };
        thread.detach();
        self.unlock();
        return true;
    }
};

const LoadWork = struct {
    target: *LoadTarget,
    generation: u64,
    spec: []u8,
    variant: Variant,
    /// Copied from the target at start (see LoadTarget.display_bound).
    display_bound: u32 = 0,
    /// A `.preview` load that fetched the original directly and could
    /// not decode it retries as a real preview with this set.
    no_direct: bool = false,
    result: LoadResult = undefined,
};

fn discardWork(work: *LoadWork) void {
    const target = work.target;
    std.heap.c_allocator.free(work.spec);
    std.heap.c_allocator.destroy(work);
    target.unref();
}

pub fn connectFs(host: ?[]const u8) !fsdrive.Fs {
    const allocator = std.heap.c_allocator;
    const conn = if (host) |remote| blk: {
        var config = Config.load(allocator);
        defer config.deinit();
        break :blk try muxclient.Conn.connectRemote(allocator, remote, config.muxConnectOptions());
    } else try muxclient.Conn.connectLocalAutostart(allocator);
    return fsdrive.Fs.initWindow(allocator, conn);
}

/// Read a whole file in MAX_READ chunks. No stat probe first: the first
/// reply carries the size, so a file under MAX_READ costs one round trip.
fn readAll(fs: *fsdrive.Fs, path: []const u8, cap: usize) ![]u8 {
    const allocator = std.heap.c_allocator;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var size: ?u64 = null;
    while (true) {
        const before = out.items.len;
        // One byte past the cap is how an over-cap file shows itself.
        const requested: u32 = @intCast(@min(cap + 1 - before, fsdrive.fsserve.MAX_READ));
        const info = try fs.read(path, before, requested, &out);
        if (size == null) {
            if (info.size > cap) return error.SourceTooLarge;
            size = info.size;
            try out.ensureTotalCapacity(allocator, @intCast(info.size));
        }
        if (out.items.len > cap) return error.SourceTooLarge;
        if (info.eof) break;
        if (out.items.len == before) return error.ShortRead;
    }
    if (out.items.len != size.?) return error.ShortRead;
    return out.toOwnedSlice(allocator);
}

const FetchPayload = struct {
    bytes: []u8,
    source_size: usize,
    /// What `bytes` are: a `.preview` load may have fetched the original.
    variant: ?Variant = null,
    metadata: [1024]u8 = undefined,
    metadata_len: usize = 0,
    head_kind: HeadKind = .bytes,
    summary: [96]u8 = undefined,
    summary_len: usize = 0,

    fn setSummary(self: *FetchPayload, text: []const u8) void {
        self.summary_len = @min(text.len, self.summary.len);
        @memcpy(self.summary[0..self.summary_len], text[0..self.summary_len]);
    }
};

/// Timeout for the archive member listing: bsdtar reads a compressed
/// tarball end to end to enumerate it, which on a large remote file
/// is seconds, not milliseconds.
const ARCHIVE_LIST_TIMEOUT_MS: i64 = 60_000;
/// Members past this stay behind a "truncated" line.
const ARCHIVE_ROWS_MAX: usize = 20_000;

/// A folder as text: the daemon listing, sorted and tabulated by the
/// GTK-free model renderer.
fn fetchDirectory(fs: *fsdrive.Fs, path: []const u8, size_hint: u64) !FetchPayload {
    const allocator = std.heap.c_allocator;
    var listing = try fs.list(path);
    defer listing.deinit();
    const rows = try allocator.alloc(model.DirRow, listing.entries.len);
    defer allocator.free(rows);
    for (listing.entries, 0..) |e, i| {
        rows[i] = .{
            .name = e.name,
            .is_dir = std.mem.eql(u8, e.kind, "dir"),
            .size = e.size,
            .mtime_ms = e.mtime_ms,
        };
    }
    const text = try model.renderDirectoryListing(allocator, rows);
    var payload = FetchPayload{ .source_size = @intCast(size_hint), .bytes = text, .head_kind = .directory };
    var buf: [96]u8 = undefined;
    payload.setSummary(model.directorySummary(&buf, rows));
    return payload;
}

/// An archive as its member table, listed where the file lives.
/// @return null when the host cannot list it (no bsdtar, not an
/// archive after all), so the caller falls back to the byte head.
fn fetchArchive(fs: *fsdrive.Fs, path: []const u8, size_hint: u64) !?FetchPayload {
    const allocator = std.heap.c_allocator;
    const job = fs.startArchiveList(path) catch return null;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var rows: std.ArrayList(model.ArchiveRow) = .empty;
    var truncated = false;
    var listed = false;
    while (true) {
        var event = (try fs.waitJobEvent(job, ARCHIVE_LIST_TIMEOUT_MS)) orelse return fsdrive.Error.Timeout;
        defer event.deinit();
        if (std.mem.eql(u8, event.ev, "match")) {
            if (rows.items.len >= ARCHIVE_ROWS_MAX) {
                truncated = true;
                continue;
            }
            try rows.append(arena.allocator(), .{
                .path = try arena.allocator().dupe(u8, event.path),
                .is_dir = std.mem.eql(u8, event.kind, "dir"),
            });
            continue;
        }
        if (!event.terminal()) continue;
        listed = std.mem.eql(u8, event.ev, "done");
        if (event.truncated) truncated = true;
        break;
    }
    if (!listed) return null;
    const text = try model.renderArchiveListing(allocator, rows.items, truncated);
    var payload = FetchPayload{ .source_size = @intCast(size_hint), .bytes = text, .head_kind = .archive };
    var buf: [96]u8 = undefined;
    payload.setSummary(model.archiveSummary(&buf, rows.items, truncated));
    return payload;
}

/// Ask the host for `resource`'s metadata without waiting, so it is
/// worked out while the image bytes are fetched. Null: no metadata.
fn submitMetadata(fs: *fsdrive.Fs, resource: model.Resource) ?u32 {
    const dir = std.fs.path.dirname(resource.path) orelse "/";
    const names = [_][]const u8{std.fs.path.basename(resource.path)};
    return fs.mediaMetaSubmit(dir, &names) catch null;
}

/// Collect a `submitMetadata` request's answer into `payload`.
fn finishMetadata(fs: *fsdrive.Fs, req: ?u32, payload: *FetchPayload) void {
    const job = fs.awaitJob(req orelse return) catch return;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const results = fs.mediaMetaResults(arena.allocator(), job, 15_000) catch return;
    if (results.len == 0) return;
    const interesting = [_]struct { key: []const u8, label: []const u8 }{
        .{ .key = "media.format", .label = "Format" },
        .{ .key = "media.bit_depth", .label = "Bit depth" },
        .{ .key = "image.orientation", .label = "Orientation" },
        .{ .key = "exif.datetime_original", .label = "Captured" },
        .{ .key = "exif.make", .label = "Camera maker" },
        .{ .key = "exif.model", .label = "Camera" },
        .{ .key = "exif.lens", .label = "Lens" },
        .{ .key = "exif.exposure_time", .label = "Exposure" },
        .{ .key = "exif.f_number", .label = "Aperture" },
        .{ .key = "exif.iso", .label = "ISO" },
        .{ .key = "exif.focal_length", .label = "Focal length" },
    };
    var writer = std.Io.Writer.fixed(payload.metadata[0 .. payload.metadata.len - 1]);
    for (interesting) |field| {
        const value = results[0].get(field.key) orelse continue;
        if (writer.buffered().len > 0) writer.writeByte('\n') catch break;
        writer.print("{s}: {s}", .{ field.label, value }) catch break;
    }
    payload.metadata_len = writer.buffered().len;
    payload.metadata[payload.metadata_len] = 0;
}

fn fetch(work: *LoadWork) !FetchPayload {
    const spec = work.spec;
    const resource = model.Resource.parse(spec);
    if (resource.host == null) {
        if (paths.isSketermMount(resource.path)) return error.SketermFusePathNotSupported;
        var path_buf: [4096:0]u8 = undefined;
        const path_z = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{resource.path}, 0) catch return error.PathTooLong;
        var real_buf: [4096:0]u8 = undefined;
        if (c.realpath(path_z.ptr, &real_buf)) |resolved| {
            if (paths.isSketermMount(std.mem.span(resolved))) return error.SketermFusePathNotSupported;
        }
    }
    const host = resource.host;
    if (work.target.takeConn(host)) |kept| {
        var fs = kept;
        const kept_result = fetchOn(work, &fs, resource);
        const transport_loss = if (kept_result) |_| false else |err| isTransportError(err);
        work.target.giveConn(host, &fs, !transport_loss);
        // A kept connection that died between loads (daemon restart,
        // idle exit) costs one fresh dial, not a failed load.
        if (!transport_loss or !work.target.current(work.generation)) return kept_result;
    }
    var fs = try connectFs(host);
    const result = fetchOn(work, &fs, resource);
    work.target.giveConn(host, &fs, if (result) |_| true else |err| !isTransportError(err));
    return result;
}

fn isTransportError(err: anyerror) bool {
    return err == fsdrive.Error.NotConnected or err == fsdrive.Error.Timeout;
}

/// One load over an open connection.
fn fetchOn(work: *LoadWork, fs: *fsdrive.Fs, resource: model.Resource) !FetchPayload {
    const variant = work.variant;
    if (!work.target.registerFd(work.generation, fs.conn.fd)) return error.Canceled;
    defer work.target.clearFd(work.generation, fs.conn.fd);
    if (variant == .head) {
        // A folder or an archive is shown as a listing, never read as
        // bytes: the daemon refuses to read a directory, and the head
        // of a tarball is a hex dump nobody learns anything from.
        var stat_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer stat_arena.deinit();
        const st = fs.statFollow(stat_arena.allocator(), resource.path) catch |err| return fsError(work, fs, err);
        if (std.mem.eql(u8, st.kind, "dir"))
            return fetchDirectory(fs, resource.path, st.size) catch |err| return fsError(work, fs, err);
        if (paths.isArchivePath(resource.path)) {
            const listed = fetchArchive(fs, resource.path, st.size) catch |err| return fsError(work, fs, err);
            if (listed) |payload| return payload;
        }
    }
    var probe_bytes: std.ArrayList(u8) = .empty;
    defer probe_bytes.deinit(std.heap.c_allocator);
    const source = fs.read(resource.path, 0, 0, &probe_bytes) catch |err| return fsError(work, fs, err);
    if (variant == .head) {
        // No size ceiling: a huge binary still gets its bounded head.
        const allocator = std.heap.c_allocator;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        const cap: u64 = @min(@as(u64, HEAD_BYTES_MAX), source.size);
        var offset: u64 = 0;
        while (offset < cap) {
            const before = out.items.len;
            const requested: u32 = @intCast(@min(cap - offset, fsdrive.fsserve.MAX_READ));
            const info = try fs.read(resource.path, offset, requested, &out);
            const received = out.items.len - before;
            if (received == 0) break;
            offset += received;
            if (info.eof) break;
        }
        if (out.items.len > HEAD_BYTES_MAX) out.shrinkRetainingCapacity(HEAD_BYTES_MAX);
        return FetchPayload{
            .source_size = @intCast(source.size),
            .bytes = try out.toOwnedSlice(allocator),
        };
    }
    // Metadata is asked for up front, on every path below, so the host
    // works it out while the image crosses the link: collected last, it
    // used to cost a round trip plus the host's time after the image.
    // A failed load drops the outstanding requests with it.
    errdefer fs.cancelSubmitted();
    if (variant == .original or variant == .external_copy) {
        // The ceiling belongs to whole-file reads only: a preview of a
        // multi-GB video is a small daemon-rendered poster.
        if (source.size > ORIGINAL_BYTES_MAX) return error.SourceTooLarge;
        const meta = submitMetadata(fs, resource);
        const bytes = try readAll(fs, resource.path, ORIGINAL_BYTES_MAX);
        var payload = FetchPayload{ .source_size = bytes.len, .bytes = bytes };
        finishMetadata(fs, meta, &payload);
        return payload;
    }

    // A small original IS the preview, at full resolution and with no
    // host decode/re-encode; anything bigger is rendered host-side at
    // the size the window shows it (imagepolicy.planLoad has the why).
    const plan = imagepolicy.planLoad(.{
        .source_bytes = source.size,
        .client_decodes_original = !work.no_direct and !posterOnly(resource.name()),
        .sized_previews = fs.conn.caps.preview_bound,
        .display_bound = if (work.display_bound > 0) work.display_bound else imagepolicy.UNKNOWN_DISPLAY_BOUND,
        .remote = resource.host != null,
    });
    const preview = switch (plan) {
        .original => {
            const meta = submitMetadata(fs, resource);
            const bytes = try readAll(fs, resource.path, ORIGINAL_BYTES_MAX);
            var payload = FetchPayload{ .source_size = bytes.len, .bytes = bytes, .variant = .original };
            finishMetadata(fs, meta, &payload);
            return payload;
        },
        .preview => |p| p,
    };
    // A remote PDF whose host is known to lack pdftoppm is rendered
    // here without asking it first (filebrowser/pdflocal.zig).
    const remote = resource.host != null;
    const host_pdf = pdflocal.hostPdf(fs.conn.caps.preview_tools, fs.conn.pdf_preview);
    switch (pdflocal.routeBefore(remote, resource.name(), host_pdf, source.size)) {
        .host => {},
        .local => return renderPdfHere(work, fs, resource, source),
        .too_large => return pdfTooLarge(work, resource, source.size),
    }
    // Every job starts in one round trip: the host renders the previews
    // on parallel helpers, and the quick one is on screen while the
    // sized one crosses the link.
    const quick_req: ?u32 = if (preview.quick_first)
        fs.previewSubmit(resource.path, preview.codecs, imagepolicy.DEFAULT_BOUND) catch null
    else
        null;
    const job_req = try fs.previewSubmit(resource.path, preview.codecs, preview.bound);
    const meta = submitMetadata(fs, resource);
    const quick_job: ?u64 = if (quick_req) |r| fs.awaitJob(r) catch |err| blk: {
        if (isTransportError(err)) return err;
        break :blk null;
    } else null;
    const job = try fs.awaitJob(job_req);
    if (quick_job) |quick| {
        // Best effort: a failed stand-in only means waiting for the real one.
        if (fetchSidecar(fs, quick, null)) |bytes| deliverInterim(work, bytes) else |err| {
            if (isTransportError(err)) return err;
        }
    }
    const bytes = fetchSidecar(fs, job, &work.result) catch |err| {
        const kind: []const u8 = if (work.result.no_generator) fsjob.NO_GENERATOR_KIND else "";
        const route = if (err == error.PreviewFailed) pdflocal.routeAfterFailure(remote, resource.name(), kind, source.size) else null;
        switch (route orelse return err) {
            .host => return err,
            .local => {
                fs.cancelSubmitted();
                work.result.message_len = 0;
                work.result.no_generator = false;
                return renderPdfHere(work, fs, resource, source);
            },
            .too_large => return pdfTooLarge(work, resource, source.size),
        }
    };
    var payload = FetchPayload{ .source_size = @intCast(source.size), .bytes = bytes };
    finishMetadata(fs, meta, &payload);
    return payload;
}

/// A remote PDF its host cannot render, over the size fetched to render here.
fn pdfTooLarge(work: *LoadWork, resource: model.Resource, size: u64) error{PreviewFailed} {
    var buf: [320]u8 = undefined;
    work.result.setMessage(pdflocal.tooLargeMessage(&buf, resource.host orelse "the host", size));
    return error.PreviewFailed;
}

/// Fetch a remote PDF its host cannot render into the staging cache
/// (unless an identical copy is already there) and have the LOCAL daemon
/// render its poster.
fn renderPdfHere(work: *LoadWork, remote: *fsdrive.Fs, resource: model.Resource, source: fsdrive.ReadInfo) !FetchPayload {
    const allocator = std.heap.c_allocator;
    const host = resource.host orelse "the host";
    const cache = c.g_get_user_cache_dir() orelse return error.NoCacheDirectory;
    var staged_buf: [4096]u8 = undefined;
    const mtime_ms = @divTrunc(source.mtime_ns, std.time.ns_per_ms);
    const staged = pdflocal.stagedPath(&staged_buf, std.mem.span(cache), host, resource.path, source.size, mtime_ms) orelse
        return error.PathTooLong;
    if (!pdflocal.isStaged(staged, source.size)) {
        const bytes = readAll(remote, resource.path, pdflocal.LOCAL_RENDER_MAX_BYTES) catch |err| return fsError(work, remote, err);
        defer allocator.free(bytes);
        pdflocal.stage(staged, bytes) catch |err| {
            work.result.setMessage("cannot stage the PDF to preview it on this computer");
            return err;
        };
    }
    if (!work.target.current(work.generation)) return error.Canceled;
    var local = try connectFs(null);
    defer local.deinit();
    // The local socket is what a cancel must shut down now; the remote
    // one is handed back for whatever this load still asks of it.
    if (!work.target.registerFd(work.generation, local.conn.fd)) return error.Canceled;
    defer {
        work.target.clearFd(work.generation, local.conn.fd);
        _ = work.target.registerFd(work.generation, remote.conn.fd);
    }
    const job = try local.awaitJob(try local.previewSubmit(staged, "png", 0));
    const bytes = fetchSidecar(&local, job, &work.result) catch |err| {
        if (work.result.no_generator) {
            var buf: [320]u8 = undefined;
            work.result.setMessage(pdflocal.neitherMessage(&buf, host));
        }
        return err;
    };
    return .{ .source_size = @intCast(source.size), .bytes = bytes };
}

/// Wait for a preview job and read (then release) its sidecar; a job
/// that ends without one leaves the host's reason in `result`.
fn fetchSidecar(fs: *fsdrive.Fs, job: u64, result: ?*LoadResult) ![]u8 {
    var event = try fs.waitJobTerminal(job, LOAD_TIMEOUT_MS);
    defer event.deinit();
    if (!std.mem.eql(u8, event.ev, "done") or event.path.len == 0) {
        if (result) |r| {
            r.no_generator = std.mem.eql(u8, event.kind, fsjob.NO_GENERATOR_KIND);
            r.setMessage(if (event.message.len > 0)
                event.message
            else if (std.mem.eql(u8, event.ev, "done"))
                "the host produced no preview image"
            else
                "the host's preview job failed");
        }
        return error.PreviewFailed;
    }
    // Released without waiting: the reply is not worth a round trip
    // before the image is shown.
    defer if (!event.keep) fs.unlinkNoWait(event.path) catch {};
    return readAll(fs, event.path, PREVIEW_BYTES_MAX);
}

/// Decode a quick stand-in on this worker and hand it to the UI as an
/// interim result of the same generation, ahead of the real one.
fn deliverInterim(work: *LoadWork, bytes: []u8) void {
    const allocator = std.heap.c_allocator;
    const interim = allocator.create(LoadWork) catch {
        allocator.free(bytes);
        return;
    };
    interim.* = .{
        .target = work.target,
        .generation = work.generation,
        .spec = &.{},
        .variant = .preview,
        .result = .{ .variant = .preview, .interim = true },
    };
    deliverImage(interim, bytes);
    const target = work.target;
    target.lock();
    const deliver = interim.result.decoded != null and target.alive and target.generation == work.generation;
    // The idle handback owns one reference, exactly like a finished load.
    if (deliver) target.refs += 1;
    target.unlock();
    if (!deliver) {
        interim.result.deinit();
        allocator.destroy(interim);
        return;
    }
    _ = c.g_idle_add(@ptrCast(&loadIdle), @ptrCast(interim));
}

/// Keep the daemon's own reason for a refused operation: "FsOpFailed"
/// tells the user nothing, "path is not a regular file" does. The
/// error itself still propagates; `loadThread` only falls back to the
/// error name when no reason was recorded.
fn fsError(work: *LoadWork, fs: *fsdrive.Fs, err: anyerror) anyerror {
    if (err == fsdrive.Error.FsOpFailed) {
        const why = fs.lastErr();
        if (why.len > 0) work.result.setMessage(why);
    }
    return err;
}

fn loadThread(first: *LoadWork) void {
    const allocator = std.heap.c_allocator;
    var work = first;
    while (true) {
        work.result = .{ .variant = work.variant };
        if (fetch(work)) |payload| {
            if (payload.variant) |v| work.result.variant = v;
            work.result.source_bytes = payload.source_size;
            work.result.metadata_len = payload.metadata_len;
            @memcpy(work.result.metadata[0..payload.metadata_len], payload.metadata[0..payload.metadata_len]);
            work.result.metadata[payload.metadata_len] = 0;
            work.result.head_kind = payload.head_kind;
            work.result.summary_len = payload.summary_len;
            @memcpy(work.result.summary[0..payload.summary_len], payload.summary[0..payload.summary_len]);
            if (work.variant == .head) {
                // The head bytes move into the result whole; the UI
                // classifies and renders them on the main thread.
                if (work.target.current(work.generation)) {
                    work.result.head = payload.bytes;
                } else {
                    allocator.free(payload.bytes);
                    work.result.setError(error.Canceled);
                }
            } else deliverImage(work, payload.bytes);
        } else |err| if (work.result.message_len == 0) work.result.setError(err);
        // A directly fetched original this client cannot decode (over
        // the pixel ceiling, an unsupported variant of its format):
        // the host's preview may still show it.
        if (work.variant == .preview and work.result.variant == .original and work.result.decoded == null and
            !work.no_direct and work.target.current(work.generation))
        {
            work.no_direct = true;
            work.result.deinit();
            continue;
        }
        allocator.free(work.spec);
        work.spec = &.{};

        const target = work.target;
        target.lock();
        const deliver = target.alive and target.generation == work.generation;
        const next = if (target.alive) target.pending else null;
        target.pending = null;
        if (next == null) target.active = false;
        target.unlock();

        if (deliver) {
            _ = c.g_idle_add(@ptrCast(&loadIdle), @ptrCast(work));
        } else {
            work.result.deinit();
            allocator.destroy(work);
            target.unref();
        }
        work = next orelse return;
    }
}

/// Decode or materialize fetched image bytes into `work.result`
/// (every non-`.head` variant).
fn deliverImage(work: *LoadWork, bytes: []u8) void {
    const allocator = std.heap.c_allocator;
    defer allocator.free(bytes);
    if (work.target.current(work.generation) and work.variant == .external_copy) {
        materializeOpenCopy(work, bytes, &work.result) catch |err| work.result.setError(err);
    } else if (work.target.current(work.generation)) {
        const preview = work.result.variant == .preview;
        const max_pixels = if (preview) PREVIEW_PIXELS_MAX else ORIGINAL_PIXELS_MAX;
        work.result.decoded = decoder.decodeBytes(allocator, bytes, .{
            .max_pixels = max_pixels,
            .max_animation_bytes = if (preview) PREVIEW_PIXELS_MAX * 4 else ORIGINAL_ANIMATION_BYTES_MAX,
            .max_frames = if (preview) 1 else 240,
            .cancel_context = @ptrCast(work),
            .should_cancel = &decodeStillCurrent,
        }) catch |err| blk: {
            work.result.setError(err);
            break :blk null;
        };
    } else work.result.setError(error.Canceled);
}

fn materializeOpenCopy(work: *LoadWork, bytes: []const u8, result: *LoadResult) !void {
    const resource = model.Resource.parse(work.spec);
    const cache = c.g_get_user_cache_dir() orelse return error.NoCacheDirectory;
    var dir_buf: [4096:0]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}/sketerm/viewer-open", .{std.mem.span(cache)}, 0) catch return error.PathTooLong;
    if (c.g_mkdir_with_parents(dir.ptr, 0o700) != 0) return error.CacheDirectoryFailed;
    var dir_stat: c.struct_stat = undefined;
    if (c.lstat(dir.ptr, &dir_stat) != 0 or dir_stat.st_uid != c.geteuid() or
        (dir_stat.st_mode & c.S_IFMT) != c.S_IFDIR)
        return error.UnsafeCacheDirectory;
    if ((dir_stat.st_mode & 0o777) != 0o700 and c.chmod(dir.ptr, @as(c.mode_t, 0o700)) != 0)
        return error.UnsafeCacheDirectory;
    sweepOpenCopies(dir);
    const name = resource.name();
    const safe_name = if (name.len > 0 and name.len < 512) name else "remote-image";
    const path = std.fmt.bufPrintSentinel(&result.materialized, "{s}/" ++ OPEN_COPY_PREFIX ++ "{d}-{d}-{s}", .{
        dir,
        c.getpid(),
        c.g_get_monotonic_time(),
        safe_name,
    }, 0) catch return error.PathTooLong;
    const fd = c.open(path.ptr, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c.mode_t, 0o600));
    if (fd < 0) return error.OpenCopyFailed;
    var installed = false;
    defer {
        _ = c.close(fd);
        if (!installed) _ = c.unlink(path.ptr);
    }
    var at: usize = 0;
    while (at < bytes.len) {
        if (!work.target.current(work.generation)) return error.Canceled;
        const written = c.write(fd, bytes.ptr + at, bytes.len - at);
        if (written < 0 and std.posix.errno(written) == .INTR) continue;
        if (written <= 0) return error.OpenCopyFailed;
        at += @intCast(written);
    }
    installed = true;
    result.materialized_len = path.len;
}

/// Open-copies are handed to an external app and unlinked when the
/// viewer moves on; one older than this belongs to a viewer that died.
const OPEN_COPY_MAX_AGE_SECS = 3600;
const OPEN_COPY_PREFIX = "open-";

fn sweepOpenCopies(directory: [:0]const u8) void {
    dirsweep.sweep(directory.ptr, .{ .prefix = OPEN_COPY_PREFIX, .max_age_secs = OPEN_COPY_MAX_AGE_SECS });
}

fn decodeStillCurrent(user: ?*anyopaque) bool {
    const work = cast.userData(LoadWork, user);
    return !work.target.current(work.generation);
}

fn loadIdle(user: ?*anyopaque) callconv(.c) c.gboolean {
    const work = cast.userData(LoadWork, user);
    const target = work.target;
    target.lock();
    const deliver = target.alive and target.generation == work.generation;
    const callback = target.callback;
    const context = target.context;
    target.unlock();
    if (deliver) callback(context, &work.result);
    work.result.deinit();
    std.heap.c_allocator.destroy(work);
    target.unref();
    return 0;
}

const VIEWER_QDATA = "sketerm-viewer-window";

/// What the viewer window currently shows. `.image` routes to the
/// window-owned canvas/loader pipeline, which persists across items
/// (LoadTargets, canvas, session all live for the window's whole
/// life); `.text` routes to the window-owned text view fed by `.head`
/// loads on the SAME LoadTarget, so navigation fencing is exactly the
/// image discipline; `.cast` carries a per-item playback controller
/// that is torn down completely on every navigation (its ephemeral
/// daemon session dies with it).
pub const Content = union(enum) {
    image,
    text,
    cast: *castbox.CastPlayerBox,
    /// Video/audio playback: the window's one GtkVideo shows this
    /// per-item media stream (owned reference), released on navigation.
    video: *c.GtkMediaStream,
};

pub const ViewerWindow = struct {
    /// Host policy for an embedding shell (the Files Quick Look host in
    /// particular). Standalone invocations pass `.{}`, which changes
    /// nothing user-visible.
    pub const Options = struct {
        /// Parent window the viewer attaches to as a transient.
        transient_for: ?*c.GtkWindow = null,
        /// Space CLOSES the window (quick-look semantics) in every
        /// content mode; cast play/pause moves to K.
        close_on_space: bool = false,
        /// Offer "Show in Sketerm Files".
        show_in_files_action: bool = true,
        /// Enter on the current item; receives the host-qualified spec.
        /// `activate_ctx` must OUTLIVE the window — no fence exists,
        /// which is safe because the callback only ever fires from the
        /// window's own key controller and that dies with the window.
        on_activate: ?*const fn (?*anyopaque, []const u8) void = null,
        activate_ctx: ?*anyopaque = null,
    };

    /// Which content family owns the window chrome right now.
    const Mode = enum { image, text, cast, video };

    allocator: std.mem.Allocator,
    window: *c.GtkWidget,
    batch: model.Batch,
    index: usize = 0,
    canvas: image_canvas.Canvas,
    session: image_canvas.Session = .{},
    target: *LoadTarget,
    open_target: *LoadTarget,
    header: chrome.Header,
    status: *c.GtkLabel,
    /// Under a preview, while there is something better to load.
    original_button: *c.GtkWidget,
    /// What is known about the file, for Properties.
    facts: [1400:0]u8 = @splat(0),
    content: Content = .image,
    /// Transport bar under the canvas for animated images; hidden for
    /// stills and in every non-image content mode.
    anim_bar: *Playbar,
    /// Vertical box the cast surface + transport bar mount into;
    /// hidden (and empty) while an image is showing.
    cast_slot: *c.GtkWidget,
    /// Scroller hosting the read-only text/hex view; hidden unless
    /// text content is showing.
    text_slot: *c.GtkWidget,
    text_view: *c.GtkTextView,
    /// The playback surface: a GtkPicture painting the media stream
    /// plus the viewer's own transport bar, in one box hidden unless
    /// video/audio content is showing. Our own bar (not GtkVideo's)
    /// because a transcoded remote stream seeks by RESTARTING the host
    /// encode at a time offset, which GStreamer's byte seek cannot do.
    video_slot: *c.GtkWidget,
    video_picture: *c.GtkWidget,
    video_bar: *Playbar,
    /// The remote input stream behind the current media stream (our own
    /// reference), null for local files.
    video_input: ?*c.GInputStream = null,
    /// Where the current (transcoded) segment starts in the source; the
    /// bar shows offset + stream timestamp.
    video_offset_ms: u64 = 0,
    /// A route the user picked in this window (menu / T) overriding
    /// the config default; sticks across items until the window closes.
    video_forced: ?remotestream.Policy = null,
    /// The policy the current stream was opened with.
    video_policy: remotestream.Policy = .direct,
    /// The current item already fell back from direct to transcode
    /// once (a second failure shows the poster instead of looping).
    video_retried: bool = false,
    /// A native seek to run once a re-opened DIRECT stream is prepared
    /// (a route switch keeps the position; a transcode restarts at the
    /// offset itself).
    video_pending_seek_ms: u64 = 0,
    /// 200ms position push into the transport bar (0 = none).
    video_tick: c.guint = 0,
    options: Options,
    /// Latest recording title (cast header / OSC title / basename).
    cast_title: [512]u8 = undefined,
    cast_title_len: usize = 0,
    pending_mount: ?*MountOpen = null,
    /// Dropped files waiting on their type query (`filedrop.zig`).
    drops: ?*filedrop.Owner,
    settings: OwnSettings,

    /// A window as a restart writes it down (`restart.zig`).
    pub const Saved = struct {
        files: []const []const u8,
        shown: u64 = 0,
        width: u32 = 0,
        height: u32 = 0,
        maximized: bool = false,
    };

    /// The viewer window that `window` is, if it is one.
    pub fn of(window: *c.GtkWidget) ?*ViewerWindow {
        return @ptrCast(@alignCast(c.g_object_get_data(@ptrCast(window), VIEWER_QDATA) orelse return null));
    }

    pub fn saved(self: *ViewerWindow, arena: std.mem.Allocator) !Saved {
        const files = try arena.alloc([]const u8, self.batch.specs.len);
        for (files, self.batch.specs) |*file, spec| file.* = try arena.dupe(u8, spec);
        var w: c_int = 0;
        var h: c_int = 0;
        c.gtk_window_get_default_size(@ptrCast(self.window), &w, &h);
        return .{
            .files = files,
            .shown = self.index,
            .width = @intCast(@max(w, 0)),
            .height = @intCast(@max(h, 0)),
            .maximized = c.gtk_window_is_maximized(@ptrCast(self.window)) != 0,
        };
    }

    pub fn openSaved(allocator: std.mem.Allocator, app: ?*c.GtkApplication, was: Saved) !void {
        var batch: model.Batch = .empty(allocator);
        errdefer batch.deinit();
        batch.specs = try allocator.alloc([]u8, was.files.len);
        for (batch.specs) |*spec| spec.* = &.{};
        for (batch.specs, was.files) |*spec, file| spec.* = try allocator.dupe(u8, file);
        batch.initial_index = @intCast(@min(was.shown, was.files.len -| 1));
        const self = try open(allocator, app, batch, .{});
        if (was.width >= 200 and was.height >= 150)
            c.gtk_window_set_default_size(@ptrCast(self.window), @intCast(@min(was.width, 16384)), @intCast(@min(was.height, 16384)));
        if (was.maximized) c.gtk_window_maximize(@ptrCast(self.window));
    }

    pub fn open(allocator: std.mem.Allocator, app: ?*c.GtkApplication, batch: model.Batch, options: Options) !*ViewerWindow {
        const self = try allocator.create(ViewerWindow);
        errdefer allocator.destroy(self);
        const window = c.adw_application_window_new(app) orelse return error.OutOfMemory;
        errdefer c.gtk_window_destroy(@ptrCast(window));
        c.gtk_window_set_title(@ptrCast(window), model.APP_NAME);
        c.gtk_window_set_default_size(@ptrCast(window), 1100, 760);
        if (options.transient_for) |parent| c.gtk_window_set_transient_for(@ptrCast(window), parent);

        const toolbar = c.adw_toolbar_view_new().?;
        var canvas = image_canvas.Canvas.init();
        const content = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
        c.gtk_widget_set_vexpand(canvas.widget(), 1);
        c.gtk_box_append(@ptrCast(content), canvas.widget());
        // Animated-image transport bar, mounted under the canvas like
        // the cast bar mounts under its surface. Image seeks are local
        // frame jumps, so no throttle and no guard.
        const anim_bar = try Playbar.create(allocator, .{
            .ctx = @ptrCast(self),
            .toggle = &srcAnimToggle,
            .restart = &srcAnimRestart,
            .seek_to_ms = &srcAnimSeekToMs,
        }, .{ .restart_button = true, .speed_dropdown = false });
        errdefer anim_bar.destroy();
        c.gtk_widget_set_visible(anim_bar.widget(), 0);
        c.gtk_box_append(@ptrCast(content), anim_bar.widget());
        const cast_slot = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
        c.gtk_widget_set_vexpand(cast_slot, 1);
        c.gtk_widget_set_visible(cast_slot, 0);
        c.gtk_box_append(@ptrCast(content), cast_slot);
        const video_slot = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
        c.gtk_widget_set_vexpand(video_slot, 1);
        c.gtk_widget_set_visible(video_slot, 0);
        const video_picture = c.gtk_picture_new().?;
        c.gtk_picture_set_content_fit(@ptrCast(video_picture), c.GTK_CONTENT_FIT_CONTAIN);
        c.gtk_widget_set_vexpand(video_picture, 1);
        c.gtk_widget_set_hexpand(video_picture, 1);
        c.gtk_box_append(@ptrCast(video_slot), video_picture);
        const video_bar = try Playbar.create(allocator, .{
            .ctx = @ptrCast(self),
            .toggle = &srcVideoToggle,
            .restart = &srcVideoRestart,
            .seek_to_ms = &srcVideoSeekTo,
        }, .{ .restart_button = true, .speed_dropdown = false, .seek_throttle_ms = 200, .seek_guard_us = 2_000_000 });
        errdefer video_bar.destroy();
        c.gtk_widget_set_tooltip_text(video_bar.scale, "Seek (,/. 5s, </> 30s)");
        c.gtk_box_append(@ptrCast(video_slot), video_bar.widget());
        c.gtk_box_append(@ptrCast(content), video_slot);
        const text_slot = c.gtk_scrolled_window_new().?;
        c.gtk_scrolled_window_set_policy(@ptrCast(text_slot), c.GTK_POLICY_AUTOMATIC, c.GTK_POLICY_AUTOMATIC);
        c.gtk_widget_set_vexpand(text_slot, 1);
        c.gtk_widget_set_visible(text_slot, 0);
        const text_view = c.gtk_text_view_new().?;
        c.gtk_text_view_set_editable(@ptrCast(text_view), 0);
        c.gtk_text_view_set_cursor_visible(@ptrCast(text_view), 0);
        c.gtk_text_view_set_monospace(@ptrCast(text_view), 1);
        c.gtk_text_view_set_wrap_mode(@ptrCast(text_view), c.GTK_WRAP_NONE);
        c.gtk_text_view_set_left_margin(@ptrCast(text_view), 12);
        c.gtk_text_view_set_right_margin(@ptrCast(text_view), 12);
        c.gtk_text_view_set_top_margin(@ptrCast(text_view), 8);
        c.gtk_text_view_set_bottom_margin(@ptrCast(text_view), 8);
        c.gtk_scrolled_window_set_child(@ptrCast(text_slot), text_view);
        c.gtk_box_append(@ptrCast(content), text_slot);
        const footer = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 10).?;
        c.gtk_widget_set_margin_start(footer, 12);
        c.gtk_widget_set_margin_end(footer, 12);
        c.gtk_widget_set_margin_top(footer, 6);
        c.gtk_widget_set_margin_bottom(footer, 8);
        const status = c.gtk_label_new("").?;
        // An error says what is wrong at its end: it wraps, and only what
        // is longer than three lines is cut.
        c.gtk_label_set_wrap(@ptrCast(status), 1);
        c.gtk_label_set_wrap_mode(@ptrCast(status), c.PANGO_WRAP_WORD_CHAR);
        c.gtk_label_set_lines(@ptrCast(status), 3);
        c.gtk_label_set_ellipsize(@ptrCast(status), c.PANGO_ELLIPSIZE_END);
        c.gtk_label_set_xalign(@ptrCast(status), 0);
        c.gtk_widget_set_hexpand(status, 1);
        const original = c.gtk_button_new_with_label(cmds.label(.full_resolution).ptr).?;
        c.gtk_widget_set_visible(original, 0);
        c.gtk_box_append(@ptrCast(footer), status);
        c.gtk_box_append(@ptrCast(footer), original);
        c.gtk_box_append(@ptrCast(content), footer);
        c.adw_toolbar_view_set_content(@ptrCast(toolbar), content);
        c.adw_application_window_set_content(@ptrCast(window), toolbar);

        const target = LoadTarget.create(&onLoaded, @ptrCast(self)) orelse return error.OutOfMemory;
        errdefer target.close();
        const open_target = LoadTarget.create(&onOpenCopyLoaded, @ptrCast(self)) orelse return error.OutOfMemory;
        errdefer open_target.close();
        var drops: ?*filedrop.Owner = try filedrop.Owner.create(allocator, @ptrCast(self), onDroppedFile, .first);
        errdefer filedrop.Owner.sever(&drops);
        self.* = .{
            .allocator = allocator,
            .window = window,
            .settings = OwnSettings.load(allocator, window, .{ .ctx = @ptrCast(self), .say = &onSettingsSay }),
            .batch = batch,
            .index = batch.initial_index,
            .canvas = canvas,
            .target = target,
            .open_target = open_target,
            .drops = drops,
            .status = @ptrCast(@alignCast(status)),
            .header = undefined,
            .original_button = original,
            .anim_bar = anim_bar,
            .cast_slot = cast_slot,
            .text_slot = text_slot,
            .text_view = @ptrCast(@alignCast(text_view)),
            .video_slot = video_slot,
            .video_picture = video_picture,
            .video_bar = video_bar,
            .options = options,
        };
        errdefer self.settings.deinit();
        self.header = chrome.Header.create(self);
        c.adw_toolbar_view_add_top_bar(@ptrCast(toolbar), self.header.bar);
        self.canvas.enableInput();
        self.canvas.on_zoom = &onCanvasZoom;
        self.canvas.zoom_ctx = @ptrCast(self);
        self.canvas.on_navigate = &onCanvasNavigate;
        self.canvas.navigate_ctx = @ptrCast(self);
        self.canvas.on_rotate = &onCanvasRotate;
        self.canvas.rotate_ctx = @ptrCast(self);
        try self.session.attach(allocator, &self.canvas);
        self.session.setPlaybackCallback(@ptrCast(self), &onSessionPlaybackChanged);

        c.g_object_set_data_full(@ptrCast(window), VIEWER_QDATA, @ptrCast(self), @ptrCast(&destroyViewer));
        // Cast content's surface timers and terminal sinks reach into
        // widgets; fence them the moment the window starts dying, not
        // at finalize (same contract as castview.zig).
        _ = c.g_signal_connect_data(window, "close-request", @ptrCast(&onWindowCloseRequest), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(window, "destroy", @ptrCast(&onWindowDestroy), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(window, "notify::fullscreened", @ptrCast(&onFullscreened), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(original, "clicked", @ptrCast(&onOriginal), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        const keys = c.gtk_event_controller_key_new();
        c.gtk_event_controller_set_propagation_phase(@ptrCast(keys), c.GTK_PHASE_CAPTURE);
        _ = c.g_signal_connect_data(keys, "key-pressed", @ptrCast(&onKey), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(window, @ptrCast(keys));

        // File drag & drop anywhere on the window shows the dropped
        // file, exactly as the Open dialog would. Several files: the
        // first one with a local path wins. A sketerm browser drag
        // shows its first file natively, remote ones included.
        const drop = c.gtk_drop_target_new(c.G_TYPE_INVALID, @intCast(c.GDK_ACTION_COPY));
        var drop_types = [_]c.GType{ dragspecs.gtype(), c.gdk_file_list_get_type() };
        c.gtk_drop_target_set_gtypes(drop, &drop_types, drop_types.len);
        _ = c.g_signal_connect_data(drop, "drop", @ptrCast(&onFileDrop), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(window, @ptrCast(drop));

        chrome.attachContext(self);
        self.showCurrent();
        c.gtk_window_present(@ptrCast(window));
        return self;
    }

    fn destroyViewer(user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(ViewerWindow, user);
        // The widget tree is already gone. The close request normally
        // retired video; direct destruction still has its stream to clear
        // here without touching the picture.
        switch (self.content) {
            .cast => |box| box.destroy(),
            .video => |stream| self.retireStream(stream),
            else => {},
        }
        if (self.video_tick != 0) _ = c.g_source_remove(self.video_tick);
        self.video_tick = 0;
        self.video_bar.destroy();
        if (self.pending_mount) |pending| pending.viewer = null;
        self.pending_mount = null;
        self.anim_bar.destroy();
        filedrop.Owner.sever(&self.drops);
        self.open_target.close();
        self.target.close();
        self.session.deinit(self.allocator);
        self.batch.deinit();
        self.settings.deinit();
        self.allocator.destroy(self);
    }

    /// What Properties says: `what` the file is, and `more` lines the
    /// loader found in it.
    fn setFacts(self: *ViewerWindow, what: []const u8, more: []const u8) void {
        const gap = if (more.len > 0) "\n" else "";
        _ = std.fmt.bufPrintSentinel(&self.facts, "{s}{s}{s}", .{ what, gap, more }, 0) catch {
            self.facts[0] = 0;
        };
    }

    fn onSettingsSay(ctx: *anyopaque, text: [:0]const u8) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(ctx));
        c.gtk_label_set_text(self.status, text.ptr);
    }

    pub fn current(self: *ViewerWindow) ?model.Resource {
        if (self.index >= self.batch.specs.len) return null;
        return model.Resource.parse(self.batch.specs[self.index]);
    }

    pub fn fileKind(self: *ViewerWindow) cmds.Kind {
        if (self.current() == null) return .nothing;
        return switch (self.content) {
            .image => if (self.session.animated()) .animation else .picture,
            .text => .text,
            .cast => .recording,
            .video => .media,
        };
    }

    pub fn recording(self: *ViewerWindow) ?*castbox.CastPlayerBox {
        return switch (self.content) {
            .cast => |box| box,
            else => null,
        };
    }

    /// Whether the file has a better version than the one shown.
    pub fn isPreview(self: *ViewerWindow) bool {
        return c.gtk_widget_get_visible(self.original_button) != 0;
    }

    pub fn isFullscreen(self: *ViewerWindow) bool {
        return c.gtk_window_is_fullscreen(@ptrCast(self.window)) != 0;
    }

    fn onWindowCloseRequest(_: *c.GtkWindow, user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(ViewerWindow, user);
        // The picture is still alive here; detach it before GTK begins
        // disposing the window and its children.
        if (self.content == .video) self.releaseVideoStream();
        return 0;
    }

    fn onWindowDestroy(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(ViewerWindow, user);
        self.anim_bar.sever();
        self.video_bar.sever();
        switch (self.content) {
            .cast => |box| box.severLive(),
            // A direct gtk_window_destroy bypasses close-request. Its
            // picture is already gone; the finalizer clears our stream.
            .video => |stream| c.gtk_media_stream_pause(stream),
            else => {},
        }
        if (self.video_tick != 0) _ = c.g_source_remove(self.video_tick);
        self.video_tick = 0;
        // Opening a dropped file now would touch widgets on their way out.
        filedrop.Owner.sever(&self.drops);
        self.settings.close();
    }

    /// Show exactly one content surface, and the header for it.
    fn setContentMode(self: *ViewerWindow, mode: Mode) void {
        const image = mode == .image;
        c.gtk_widget_set_visible(self.canvas.widget(), @intFromBool(image));
        c.gtk_widget_set_visible(self.anim_bar.widget(), @intFromBool(image and self.session.animated()));
        c.gtk_widget_set_visible(self.cast_slot, @intFromBool(mode == .cast));
        c.gtk_widget_set_visible(self.text_slot, @intFromBool(mode == .text));
        c.gtk_widget_set_visible(self.video_slot, @intFromBool(mode == .video));
        if (!image) c.gtk_widget_set_visible(self.original_button, 0);
        self.header.sync(self);
    }

    /// Tear down the outgoing cast controller COMPLETELY: fence the
    /// timers/sinks, let the widgets die (removal from the slot is
    /// their last reference), then kill the ephemeral session and free
    /// the controller. Safe to call in any content mode.
    fn closeCast(self: *ViewerWindow) void {
        const box = switch (self.content) {
            .cast => |b| b,
            else => return,
        };
        self.content = .image;
        box.severLive();
        c.gtk_box_remove(@ptrCast(self.cast_slot), box.surfaceWidget());
        c.gtk_box_remove(@ptrCast(self.cast_slot), box.barWidget());
        box.destroy();
        self.cast_title_len = 0;
        self.setContentMode(.image);
    }

    /// Release the outgoing item's media stream: detach it from the
    /// picture (which stops playback) and drop our references. Safe in
    /// any content mode.
    fn closeVideo(self: *ViewerWindow) void {
        self.releaseVideoStream();
        if (self.content == .video) self.content = .image;
        self.setContentMode(.image);
    }

    /// Drop the current media stream and its input, keeping the video
    /// content mode (a time seek replaces the stream in place).
    fn releaseVideoStream(self: *ViewerWindow) void {
        const stream = switch (self.content) {
            .video => |st| st,
            else => return,
        };
        // Dropping the last reference finalizes the GStreamer pipeline
        // from inside this call, so a fatal fault here would otherwise
        // be recorded as an idle process with no operation in flight.
        crashlog.set("viewer video teardown remote={} policy={s}", .{ self.video_input != null, @tagName(self.video_policy) });
        defer crashlog.clear();
        if (self.video_tick != 0) _ = c.g_source_remove(self.video_tick);
        self.video_tick = 0;
        c.gtk_picture_set_paintable(@ptrCast(self.video_picture), null);
        self.retireStream(stream);
        self.content = .image;
    }

    /// Hand one media stream and its input over to be ended. Called after
    /// the picture has released its paintable reference, while our own
    /// stream reference is still held. Every stream here is a GtkMediaFile,
    /// from either constructor.
    fn retireStream(self: *ViewerWindow, stream: *c.GtkMediaStream) void {
        _ = c.g_signal_handlers_disconnect_matched(@ptrCast(stream), c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, @ptrCast(self));
        mediaretire.retire(self.allocator, stream, self.video_input);
        self.video_input = null;
    }

    /// The policy a remote item opens with: audio always streams as-is
    /// (its bitrate is the whole point), video follows the window's
    /// override or the config default.
    fn remotePolicy(self: *const ViewerWindow, resource: model.Resource) remotestream.Policy {
        if (!paths.isVideoName(resource.name())) return .direct;
        return self.video_forced orelse self.settings.config.files_remote_video;
    }

    /// Whether the current item is a remote video, i.e. has a route to
    /// show and to switch.
    pub fn videoIsRemote(self: *ViewerWindow) bool {
        if (self.content != .video) return false;
        const resource = self.current() orelse return false;
        return resource.host != null and paths.isVideoName(resource.name());
    }

    /// Play a video/audio resource in place. A LOCAL file is a plain
    /// GtkMediaFile; a remote one streams through the daemon
    /// (`remotestream.zig`: the original over the link, or a host
    /// transcode, by policy). Playback failure (missing GStreamer
    /// plugins, unreadable file) falls back to the daemon poster so the
    /// item still shows something.
    fn showVideo(self: *ViewerWindow, resource: model.Resource) void {
        self.target.cancel();
        self.setFacts(if (paths.isVideoName(resource.name())) "Video" else "Sound", "");
        self.video_retried = false;
        var buf: [600:0]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buf, "Opening {s}...", .{resource.name()}, 0) catch "Opening...";
        c.gtk_label_set_text(self.status, text.ptr);
        self.canvas.setAccessible(resource.name(), "Playing", false);
        self.startVideoStream(resource, self.remotePolicy(resource), 0);
    }

    /// Open (or, on a time seek, re-open) the media stream for
    /// `resource` from `start_ms`. Only a transcoded remote stream
    /// honours a nonzero start; the others start at 0 and seek natively.
    fn startVideoStream(self: *ViewerWindow, resource: model.Resource, policy: remotestream.Policy, start_ms: u64) void {
        self.releaseVideoStream();
        // Opening a stream runs decoder discovery and GL setup inside
        // this call; name it so a fatal fault there is attributable.
        crashlog.set("viewer video open '{s}' policy={s} start={d}ms", .{ resource.name(), @tagName(policy), start_ms });
        defer crashlog.clear();
        self.video_offset_ms = start_ms;
        self.video_policy = policy;
        const stream: *c.GtkMediaStream = blk: {
            if (resource.host == null) {
                var z: [4096:0]u8 = undefined;
                const path_z = std.fmt.bufPrintSentinel(&z, "{s}", .{resource.path}, 0) catch break :blk null;
                break :blk c.gtk_media_file_new_for_filename(path_z.ptr);
            }
            const remote = remotestream.new(resource.host, resource.path, policy, start_ms) orelse break :blk null;
            self.video_input = remote;
            break :blk c.gtk_media_file_new_for_input_stream(remote);
        } orelse {
            c.gtk_label_set_text(self.status, "Unable to start playback; showing the poster");
            return self.showPoster(resource);
        };
        self.content = .{ .video = stream };
        _ = c.g_signal_connect_data(@ptrCast(stream), "notify::error", @ptrCast(&onVideoError), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(@ptrCast(stream), "notify::prepared", @ptrCast(&onVideoPrepared), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(@ptrCast(stream), "notify::ended", @ptrCast(&onVideoEnded), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_picture_set_paintable(@ptrCast(self.video_picture), @ptrCast(stream));
        self.setContentMode(.video);
        c.gtk_media_stream_play(stream);
        self.video_tick = c.g_timeout_add(200, @ptrCast(&onVideoTick), @ptrCast(self));
        self.syncVideoBar();
    }

    /// The remote stream's settled route, null for a local file or
    /// before its first touch decided it.
    pub fn videoRoute(self: *ViewerWindow) ?remotestream.Route {
        if (self.content != .video) return null;
        const vin = self.video_input orelse return null;
        const d = remotestream.decision(vin) orelse return null;
        return d.route;
    }

    /// Whether a seek on the current item must restart the host encode.
    fn videoSeeksByRestart(self: *ViewerWindow) bool {
        return (self.videoRoute() orelse return false) == .transcode;
    }

    /// Re-open the current remote video on `policy` from where it is,
    /// for the menu row and T. A transcode restarts at the offset; a
    /// direct stream seeks natively once prepared.
    pub fn switchVideoRoute(self: *ViewerWindow, policy: remotestream.Policy) void {
        if (!self.videoIsRemote()) return;
        const resource = self.current() orelse return;
        const position = self.videoPositionMs();
        self.video_forced = policy;
        self.video_retried = false;
        self.video_pending_seek_ms = if (policy == .direct) position else 0;
        c.gtk_label_set_text(self.status, switch (policy) {
            .direct => "Playing the original over the link...",
            else => "Transcoding on the host...",
        });
        self.startVideoStream(resource, policy, if (policy == .direct) 0 else position);
    }

    /// An `.auto` stream whose playback proved the link cannot carry the original moves
    /// to a host transcode from where it is. Not `switchVideoRoute`: that records a
    /// choice for the whole window, and the next item may well fit the link.
    /// @return true when the stream, and with it the tick calling this, was replaced.
    fn degradeStarvedVideo(self: *ViewerWindow) bool {
        if (self.video_policy != .auto) return false;
        const vin = self.video_input orelse return false;
        if (!remotestream.wantsTranscode(vin)) return false;
        const resource = self.current() orelse return false;
        const position = self.videoPositionMs();
        c.gtk_label_set_text(self.status, "The link cannot carry the original; transcoding on the host...");
        self.startVideoStream(resource, .transcode, position);
        return true;
    }

    /// Absolute time seek in source ms.
    fn seekVideoTo(self: *ViewerWindow, target_ms: u64) void {
        const stream = switch (self.content) {
            .video => |st| st,
            else => return,
        };
        var target = target_ms;
        if (self.videoDurationMs()) |d| target = @min(target, d);
        if (self.videoSeeksByRestart()) {
            const resource = self.current() orelse return;
            self.startVideoStream(resource, self.video_policy, target);
            return;
        }
        if (c.gtk_media_stream_is_seekable(stream) == 0) return;
        c.gtk_media_stream_seek(stream, @intCast(target * 1000));
    }

    /// The source duration the transport bar shows: the host's probe for
    /// a transcoded stream (its own timeline starts at the seek offset),
    /// the stream's for everything else. Null while unknown.
    fn videoDurationMs(self: *ViewerWindow) ?u64 {
        const stream = switch (self.content) {
            .video => |st| st,
            else => return null,
        };
        if (self.videoSeeksByRestart()) {
            const d = remotestream.durationMs(self.video_input.?);
            return if (d > 0) d else null;
        }
        const d = c.gtk_media_stream_get_duration(stream);
        return if (d > 0) @intCast(@divTrunc(d, 1000)) else null;
    }

    fn videoPositionMs(self: *ViewerWindow) u64 {
        const stream = switch (self.content) {
            .video => |st| st,
            else => return 0,
        };
        const ts = c.gtk_media_stream_get_timestamp(stream);
        const local: u64 = if (ts > 0) @intCast(@divTrunc(ts, 1000)) else 0;
        return self.video_offset_ms + local;
    }

    /// "  direct, link 940 Mbit/s" / "  transcoded on host (vaapi)" for
    /// the status line; empty for a local file or an undecided stream.
    fn videoRouteText(self: *ViewerWindow, buf: []u8) []const u8 {
        if (!self.videoIsRemote()) return "";
        const vin = self.video_input orelse return "";
        const d = remotestream.decision(vin) orelse return "";
        return switch (d.route) {
            .direct => if (d.link_kbps > 0)
                std.fmt.bufPrint(buf, "  original over the link ({d}.{d} Mbit/s, file {d}.{d} Mbit/s)", .{
                    d.link_kbps / 1000,    (d.link_kbps % 1000) / 100,
                    d.bitrate_kbps / 1000, (d.bitrate_kbps % 1000) / 100,
                }) catch ""
            else
                "  original over the link",
            .transcode => std.fmt.bufPrint(buf, "  transcoded on the host ({s})", .{d.encoderName()}) catch "  transcoded on the host",
        };
    }

    fn syncVideoBar(self: *ViewerWindow) void {
        const stream = switch (self.content) {
            .video => |st| st,
            else => return,
        };
        const kind: Playbar.Kind = if (c.gtk_media_stream_get_ended(stream) != 0)
            .finished
        else if (c.gtk_media_stream_get_playing(stream) != 0)
            .playing
        else
            .paused;
        self.video_bar.setState(.{
            .kind = kind,
            .position_ms = self.videoPositionMs(),
            .duration_ms = self.videoDurationMs(),
        });
    }

    /// The image pipeline: a daemon-rendered preview (poster for
    /// video/audio/pdf), then for images the full-resolution chain.
    fn showPoster(self: *ViewerWindow, resource: model.Resource) void {
        self.setContentMode(.image);
        c.gtk_label_set_text(self.status, "Loading preview...");
        self.canvas.setAccessible(resource.name(), "Loading preview", true);
        const area = self.canvas.widget();
        self.target.setDisplayBound(imagepolicy.displayBound(
            c.gtk_widget_get_width(area),
            c.gtk_widget_get_height(area),
            c.gtk_widget_get_scale_factor(area),
        ));
        if (!self.target.start(resource.spec, .preview)) c.gtk_label_set_text(self.status, "Could not start preview loader");
    }

    fn showCast(self: *ViewerWindow, resource: model.Resource) void {
        // A still-running image load must not deliver into cast mode.
        self.target.cancel();
        self.setFacts("Terminal recording", "");
        c.gtk_label_set_text(self.status, "Loading recording...");
        const box = castbox.CastPlayerBox.create(self.allocator, resource.spec, "sketerm view", .{
            .ctx = @ptrCast(self),
            .on_title = &onCastTitle,
            .on_state = &onCastState,
        }) catch |err| {
            var buf: [256:0]u8 = undefined;
            const text = std.fmt.bufPrintSentinel(&buf, "Unable to play {s}: {s}", .{
                resource.name(), @errorName(err),
            }, 0) catch "Unable to play the recording";
            c.gtk_label_set_text(self.status, text.ptr);
            return;
        };
        self.content = .{ .cast = box };
        c.gtk_widget_set_tooltip_text(box.playbar.scale, "Seek (,/. 5s, </> 30s)");
        c.gtk_box_append(@ptrCast(self.cast_slot), box.surfaceWidget());
        c.gtk_box_append(@ptrCast(self.cast_slot), box.barWidget());
        self.setContentMode(.cast);
    }

    /// Bounded universal fallback: any non-media, non-cast file shows
    /// as UTF-8 text or a hex dump of its head. The `.head` load rides
    /// the window's main LoadTarget, so navigating away supersedes it
    /// by generation exactly like an image load.
    fn showText(self: *ViewerWindow, resource: model.Resource) void {
        self.target.cancel();
        self.content = .text;
        self.setContentMode(.text);
        setTextViewContent(self, "");
        c.gtk_label_set_text(self.status, "Loading file...");
        if (!self.target.start(resource.spec, .head)) c.gtk_label_set_text(self.status, "Could not start the file loader");
    }

    pub fn showCurrent(self: *ViewerWindow) void {
        crashlog.set("viewer show item {d}/{d}", .{ self.index + 1, self.batch.specs.len });
        defer crashlog.clear();
        self.closeCast();
        self.closeVideo();
        self.content = .image;
        self.session.clear();
        self.canvas.fit();
        self.setFacts("Loading...", "");
        c.gtk_widget_set_visible(self.original_button, 0);
        const resource = self.current() orelse {
            self.setContentMode(.image);
            self.setTitle("");
            c.gtk_label_set_text(self.status, "Open a file to begin");
            self.canvas.setAccessible("Image viewer", "No image open", false);
            return;
        };
        self.setTitle(resource.name());
        // Route by classification BEFORE any image load starts.
        switch (model.contentKind(resource.name())) {
            .cast => return self.showCast(resource),
            .text => return self.showText(resource),
            .image => {},
        }
        if (paths.isPlayableName(resource.name())) return self.showVideo(resource);
        self.showPoster(resource);
    }

    /// The window is called after what it shows; "" is nothing.
    fn setTitle(self: *ViewerWindow, name: []const u8) void {
        var buf: [600:0]u8 = undefined;
        const long = std.fmt.bufPrintSentinel(&buf, "{s} - {s}", .{ name, model.APP_NAME }, 0) catch model.APP_NAME;
        c.gtk_window_set_title(@ptrCast(self.window), if (name.len > 0) long.ptr else model.APP_NAME);
        const short = std.fmt.bufPrintSentinel(&buf, "{s}", .{if (name.len > 0) name else model.APP_NAME}, 0) catch model.APP_NAME;
        self.header.setName(short);
    }

    pub fn loadOriginal(self: *ViewerWindow) void {
        const resource = self.current() orelse return;
        c.gtk_widget_set_sensitive(self.original_button, 0);
        c.gtk_label_set_text(self.status, "Loading full resolution through the file service...");
        self.canvas.setAccessible(resource.name(), "Loading full resolution", true);
        if (!self.target.start(resource.spec, .original)) {
            c.gtk_widget_set_sensitive(self.original_button, 1);
            c.gtk_label_set_text(self.status, "Could not start full-resolution loader");
        }
    }

    pub fn move(self: *ViewerWindow, delta: isize) void {
        if (self.batch.specs.len == 0) return;
        const next = @as(isize, @intCast(self.index)) + delta;
        if (next < 0 or next >= @as(isize, @intCast(self.batch.specs.len))) return;
        self.index = @intCast(next);
        self.showCurrent();
    }

    fn replaceWithLocal(self: *ViewerWindow, path: []const u8) void {
        var buf: [paths.SPEC_BUF_LEN]u8 = undefined;
        self.replaceWithSpec(paths.formatSpec(&buf, null, path));
    }

    /// Show a host-qualified spec as the whole batch. The viewer is
    /// remote-capable end to end (`showCurrent` dispatches on
    /// `resource.host`), so a picked `user@box:/path` needs no local
    /// copy up front.
    fn replaceWithSpec(self: *ViewerWindow, spec_in: []const u8) void {
        const drops = self.drops orelse return;
        const loc = paths.parseSpec(spec_in);
        if (loc.host == null and paths.isSketermMount(loc.path)) {
            c.gtk_label_set_text(self.status, "Sketerm mount paths are refused; open the original host:/path resource instead");
            return;
        }
        const spec = self.allocator.dupe(u8, spec_in) catch return;
        // Whatever replaces the batch also retires a file-list drop still
        // waiting on its type query, so it cannot land on top later.
        _ = drops.cancelPending();
        const one = self.allocator.alloc([]u8, 1) catch {
            self.allocator.free(spec);
            return;
        };
        one[0] = spec;
        self.batch.deinit();
        self.batch = .{ .allocator = self.allocator, .specs = one };
        self.index = 0;
        self.showCurrent();
    }

    pub fn togglePlay(self: *ViewerWindow) void {
        switch (self.content) {
            .image => self.session.togglePlayback(),
            .text => {},
            .cast => |box| box.togglePlay(),
            .video => |stream| {
                if (self.isPlaying()) c.gtk_media_stream_pause(stream) else c.gtk_media_stream_play(stream);
                self.syncVideoBar();
            },
        }
    }

    pub fn isPlaying(self: *ViewerWindow) bool {
        return switch (self.content) {
            .image => self.session.isPlaying(),
            .text => false,
            .cast => |box| box.isPlaying(),
            .video => |stream| c.gtk_media_stream_get_playing(stream) != 0,
        };
    }

    pub fn restart(self: *ViewerWindow) void {
        if (self.recording()) |box| box.restart() else self.seekVideoTo(0);
    }

    pub fn seekBy(self: *ViewerWindow, delta_ms: i64) void {
        if (self.recording()) |box| box.seekRelative(delta_ms) else self.video_bar.seekRelative(delta_ms);
    }

    pub fn rotate(self: *ViewerWindow, delta: i8) void {
        self.session.rotate(delta);
        self.updateAccessibleState();
    }

    pub fn copyImage(self: *ViewerWindow) void {
        const texture = self.session.currentTexture() orelse return;
        const clipboard = c.gtk_widget_get_clipboard(self.window) orelse return;
        c.gdk_clipboard_set_texture(clipboard, texture);
        c.gtk_label_set_text(self.status, "Image copied to clipboard");
    }

    pub fn toggleFullscreen(self: *ViewerWindow) void {
        if (self.isFullscreen())
            c.gtk_window_unfullscreen(@ptrCast(self.window))
        else
            c.gtk_window_fullscreen(@ptrCast(self.window));
    }

    pub fn openWith(self: *ViewerWindow) void {
        const resource = self.current() orelse return;
        if (resource.host) |host| return openWithRemote(self, host, resource.path);
        showAppChooser(self, resource.path);
    }

    pub fn showInFiles(self: *ViewerWindow) void {
        const resource = self.current() orelse return;
        c.gtk_label_set_text(self.status, if (siblingapp.showInFiles(resource.spec))
            "Showing the file in Sketerm Files"
        else
            "Could not open Sketerm Files");
    }

    /// Where the file is and what the loader found out about it.
    pub fn showProperties(self: *ViewerWindow) void {
        const resource = self.current() orelse return;
        const raw = std.fmt.allocPrintSentinel(self.allocator, "{s}{s}{s}\n\n{s}", .{
            resource.host orelse "",
            if (resource.host != null) ":" else "",
            resource.path,
            std.mem.sliceTo(&self.facts, 0),
        }, 0) catch return;
        defer self.allocator.free(raw);
        // A file name is bytes; a label takes only text.
        const text = c.g_utf8_make_valid(raw.ptr, @intCast(raw.len));
        const name = c.g_utf8_make_valid(resource.name().ptr, @intCast(resource.name().len));
        defer c.g_free(name);
        const lines = c.gtk_label_new(text).?;
        c.gtk_label_set_xalign(@ptrCast(lines), 0);
        c.gtk_label_set_wrap(@ptrCast(lines), 1);
        c.gtk_label_set_wrap_mode(@ptrCast(lines), c.PANGO_WRAP_WORD_CHAR);
        // For the mouse. With the keyboard on it GTK would select it all.
        c.gtk_label_set_selectable(@ptrCast(lines), 1);
        c.gtk_widget_set_focusable(lines, 0);
        if (confirm.present(self.window, .{
            .heading = name,
            .responses = &.{
                .{ .id = "copy", .label = "Copy" },
                .{ .id = "close", .label = "Close", .is_default = true, .is_close = true },
            },
            .extra_child = lines,
        }, .{ .allocator = self.allocator, .cb = &onPropertiesClosed, .ctx = @ptrCast(text) }) == null) {
            _ = c.g_object_ref_sink(@ptrCast(lines));
            c.g_object_unref(@ptrCast(lines));
            c.g_free(text);
        }
    }

    pub fn openPicker(self: *ViewerWindow) void {
        // The ref keeps the window (and the qdata that resolves back to
        // `self`) alive until the one-shot callback runs.
        _ = c.g_object_ref(@ptrCast(self.window));
        _ = @import("picker.zig").PickerWindow.open(
            self.allocator,
            @ptrCast(@alignCast(self.window)),
            .{
                .mode = .open_file,
                .title = "Open File",
                .filters = &.{
                    .{ .label = "Images", .patterns = &.{
                        "*.png",  "*.jpg",  "*.jpeg", "*.gif",  "*.webp",
                        "*.jxl",  "*.bmp",  "*.svg",  "*.ico",  "*.tif",
                        "*.tiff", "*.avif", "*.heic", "*.heif",
                    } },
                    .{ .label = "Recordings", .patterns = &.{"*.cast"} },
                },
            },
            &onOpenDone,
            @ptrCast(self.window),
        ) catch {
            c.g_object_unref(@ptrCast(self.window));
            return;
        };
    }

    /// A picture turned out to move, or it started or stopped.
    fn syncPlayback(self: *ViewerWindow) void {
        const animated = self.session.animated();
        c.gtk_widget_set_visible(self.anim_bar.widget(), @intFromBool(animated and self.content == .image));
        if (animated) self.syncAnimBar();
    }

    /// Push the animation session's current transport state into the
    /// image playbar.
    fn syncAnimBar(self: *ViewerWindow) void {
        self.anim_bar.setState(.{
            .kind = if (self.session.isPlaying())
                .playing
            else if (self.session.finished())
                .finished
            else
                .paused,
            .position_ms = self.session.positionMs(),
            .duration_ms = self.session.durationMs(),
        });
    }

    fn updateAccessibleState(self: *ViewerWindow) void {
        const resource = self.current() orelse return;
        var detail: [256:0]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&detail, "Item {d} of {d}; rotation {d} degrees{s}", .{
            self.index + 1,
            self.batch.specs.len,
            self.session.rotationDegrees(),
            if (self.session.animated()) if (self.session.isPlaying()) "; animation playing" else "; animation paused" else "",
        }, 0) catch "Image loaded";
        self.canvas.setAccessible(resource.name(), text, false);
    }
};

fn setTextViewContent(self: *ViewerWindow, text: []const u8) void {
    const buffer = c.gtk_text_view_get_buffer(self.text_view);
    const ptr: [*c]const u8 = if (text.len == 0) "" else text.ptr;
    c.gtk_text_buffer_set_text(buffer, ptr, @intCast(text.len));
}

/// Head bytes arrived for text content: classify (same heuristic as
/// the Files preview, UTF-16 included) and render on the main thread.
fn onHeadLoaded(self: *ViewerWindow, result: *LoadResult) void {
    // The generation fence already dropped stale deliveries; this only
    // guards a head that raced a same-item mode change.
    if (self.content != .text) return;
    const head = result.head orelse {
        var message: [512:0]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&message, "Unable to load the file: {s}", .{result.messageText()}, 0) catch
            "Unable to load the file";
        c.gtk_label_set_text(self.status, text.ptr);
        return;
    };
    if (result.head_kind != .bytes) return onListingLoaded(self, result, head);
    // A UTF-16 head is text even though half its bytes are NUL.
    const enc = textenc.detect(head, result.source_bytes <= head.len);
    const wide: ?[]u8 = if (enc.encoding == .utf8)
        null
    else
        textenc.decodeAlloc(std.heap.c_allocator, head, enc.encoding, true) catch null;
    defer if (wide) |w| std.heap.c_allocator.free(w);
    const text_bytes = wide orelse head;
    const binary = wide == null and hexdump.looksBinary(head);
    if (text_bytes.len == 0) {
        // An empty slice's pointer is not safe to hand to C.
        setTextViewContent(self, "");
    } else if (!binary) {
        // Truncation can split a UTF-8 sequence; make_valid patches it
        // (and stray invalid bytes) with U+FFFD, as Files does.
        const valid = c.g_utf8_make_valid(text_bytes.ptr, @intCast(text_bytes.len));
        defer c.g_free(valid);
        setTextViewContent(self, std.mem.span(@as([*:0]const u8, @ptrCast(valid))));
    } else {
        var out: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
        defer out.deinit();
        hexdump.write(&out.writer, head, 0) catch {
            c.gtk_label_set_text(self.status, "Unable to format the hex dump");
            return;
        };
        const dump = out.toOwnedSlice() catch {
            c.gtk_label_set_text(self.status, "Unable to format the hex dump");
            return;
        };
        defer std.heap.c_allocator.free(dump);
        setTextViewContent(self, dump);
    }
    var kind_buf: [32]u8 = undefined;
    const kind: []const u8 = if (binary)
        "Binary (hex dump)"
    else
        std.fmt.bufPrint(&kind_buf, "{s} text", .{(if (wide != null) enc.encoding else textenc.Encoding.utf8).label()}) catch "Text";
    var status_buf: [256:0]u8 = undefined;
    var head_buf: [48:0]u8 = undefined;
    var total_buf: [48:0]u8 = undefined;
    const text = if (result.source_bytes > head.len)
        std.fmt.bufPrintSentinel(&status_buf, "{s}  showing first {s} of {s}", .{
            kind,
            format.fmtSize(&head_buf, head.len),
            format.fmtSize(&total_buf, result.source_bytes),
        }, 0) catch "File loaded"
    else
        std.fmt.bufPrintSentinel(&status_buf, "{s}  {s}", .{
            kind,
            format.fmtSize(&total_buf, result.source_bytes),
        }, 0) catch "File loaded";
    c.gtk_label_set_text(self.status, text.ptr);
    self.setFacts(text, "");
}

/// A folder's entries or an archive's members, already rendered as
/// text by the loader: shown verbatim with a listing-shaped status.
fn onListingLoaded(self: *ViewerWindow, result: *LoadResult, text: []const u8) void {
    if (text.len == 0) {
        setTextViewContent(self, "");
    } else {
        const valid = c.g_utf8_make_valid(text.ptr, @intCast(text.len));
        defer c.g_free(valid);
        setTextViewContent(self, std.mem.span(@as([*:0]const u8, @ptrCast(valid))));
    }
    var status_buf: [256:0]u8 = undefined;
    var total_buf: [48:0]u8 = undefined;
    const status = switch (result.head_kind) {
        .directory => std.fmt.bufPrintSentinel(&status_buf, "Folder  {s}", .{result.summaryText()}, 0) catch "Folder",
        .archive => std.fmt.bufPrintSentinel(&status_buf, "Archive  {s}  {s}", .{
            result.summaryText(),
            format.fmtSize(&total_buf, result.source_bytes),
        }, 0) catch "Archive",
        .bytes => unreachable,
    };
    c.gtk_label_set_text(self.status, status.ptr);
    self.setFacts(status, "");
}

fn onLoaded(user: ?*anyopaque, result: *LoadResult) void {
    const self = cast.userData(ViewerWindow, user);
    if (result.variant == .head) return onHeadLoaded(self, result);
    const image = if (result.decoded) |*decoded_image| decoded_image else {
        // Only an IMAGE has an original worth decoding client-side; a
        // failed video/audio/pdf poster must not chain into downloading
        // the whole file to fail again as "not an image".
        if (result.variant == .preview) {
            if (self.current()) |resource| if (!posterOnly(resource.name())) {
                c.gtk_label_set_text(self.status, "Preview unavailable; loading the original image...");
                if (self.target.start(resource.spec, .original)) return;
            };
        }
        var message: [512:0]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&message, "Unable to load {s}: {s}", .{
            if (result.variant == .preview) "preview" else "full resolution",
            result.messageText(),
        }, 0) catch "Unable to load image";
        c.gtk_label_set_text(self.status, text.ptr);
        if (self.current()) |resource| self.canvas.setAccessible(resource.name(), text, false);
        if (result.variant == .original) {
            c.gtk_widget_set_sensitive(self.original_button, 1);
            c.gtk_widget_set_visible(self.original_button, 1);
        }
        return;
    };
    self.session.setDecoded(self.allocator, image) catch {
        c.gtk_label_set_text(self.status, "Unable to create image textures");
        if (self.current()) |resource| self.canvas.setAccessible(resource.name(), "Unable to create image textures", false);
        return;
    };
    const first = image.first();
    self.syncPlayback();
    if (result.interim) {
        // The real preview is still crossing the link; it replaces this
        // and decides the metadata, buttons and any original chain.
        var quick: [128:0]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&quick, "Quick preview  {d} x {d}; loading a sharper one...", .{ first.width, first.height }, 0) catch "Quick preview";
        c.gtk_label_set_text(self.status, text.ptr);
        self.updateAccessibleState();
        return;
    }
    var status: [256:0]u8 = undefined;
    const backend = switch (image.backend) {
        .glycin => "Glycin",
        .gdk_pixbuf => "GdkPixbuf",
    };
    var size_buf: [48:0]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&status, "{s}  {d} x {d}  {s}  {s}{s}", .{
        if (result.variant == .preview) "Preview" else "Full resolution",
        first.width,
        first.height,
        backend,
        format.fmtSize(&size_buf, result.source_bytes),
        if (image.animated()) "  Animated" else "",
    }, 0) catch "Image loaded";
    c.gtk_label_set_text(self.status, text.ptr);
    self.setFacts(text, result.metadataText());
    const local_kind: LocalPreviewKind = if (result.variant != .preview) .not_local else if (self.current()) |resource|
        localPreviewKind(resource)
    else
        .not_local;
    // A poster (video/audio/pdf) has no client-side decoder, local OR
    // remote: the full-resolution button would download the whole file
    // only to fail decoding it as an image. Hide it there.
    const poster = if (self.current()) |resource| posterOnly(resource.name()) else false;
    c.gtk_widget_set_visible(
        self.original_button,
        @intFromBool(result.variant == .preview and !poster),
    );
    c.gtk_widget_set_sensitive(self.original_button, 1);
    self.updateAccessibleState();
    if (local_kind == .decodable) {
        if (self.current()) |resource| {
            c.gtk_widget_set_sensitive(self.original_button, 0);
            c.gtk_label_set_text(self.status, if (mayAnimate(resource.name()))
                "Preview ready; loading animation and full resolution..."
            else
                "Preview ready; loading full resolution...");
            if (self.target.start(resource.spec, .original)) return;
            c.gtk_widget_set_sensitive(self.original_button, 1);
        }
    }
}

const LocalPreviewKind = enum {
    /// Remote resource, or not a preview load: keep the button flow.
    not_local,
    /// Local file the client image decoder handles: auto-chain to `.original`.
    decodable,
    /// Local video/audio/pdf: the daemon poster is all we can ever show.
    poster_only,
};

/// A name whose only client-side representation is the daemon's poster.
fn posterOnly(name: []const u8) bool {
    return !(paths.isImageName(name) or mayAnimate(name));
}

fn localPreviewKind(resource: model.Resource) LocalPreviewKind {
    if (resource.host != null) return .not_local;
    return if (posterOnly(resource.name())) .poster_only else .decodable;
}

test "localPreviewKind separates local images from posters and remotes" {
    const t = std.testing;
    try t.expectEqual(LocalPreviewKind.decodable, localPreviewKind(model.Resource.parse("/tmp/a.jpg")));
    try t.expectEqual(LocalPreviewKind.decodable, localPreviewKind(model.Resource.parse("/tmp/a.apng")));
    try t.expectEqual(LocalPreviewKind.poster_only, localPreviewKind(model.Resource.parse("/tmp/a.mp4")));
    try t.expectEqual(LocalPreviewKind.poster_only, localPreviewKind(model.Resource.parse("/tmp/a.pdf")));
    try t.expectEqual(LocalPreviewKind.not_local, localPreviewKind(model.Resource.parse("box:/tmp/a.jpg")));
}

fn onOpenCopyLoaded(user: ?*anyopaque, result: *LoadResult) void {
    const self = cast.userData(ViewerWindow, user);
    if (result.materialized_len == 0) {
        var buf: [256:0]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buf, "Could not prepare the remote image: {s}", .{result.messageText()}, 0) catch
            "Could not prepare the remote image";
        c.gtk_label_set_text(self.status, text.ptr);
        return;
    }
    if (showAppChooserPath(self, result.materialized[0..result.materialized_len], true)) {
        result.materialized_len = 0;
        c.gtk_label_set_text(self.status, "Remote image ready for an external application");
    }
}

fn mayAnimate(name: []const u8) bool {
    const ext = std.fs.path.extension(name);
    return std.ascii.eqlIgnoreCase(ext, ".gif") or std.ascii.eqlIgnoreCase(ext, ".png") or
        std.ascii.eqlIgnoreCase(ext, ".apng") or std.ascii.eqlIgnoreCase(ext, ".webp") or
        std.ascii.eqlIgnoreCase(ext, ".avif") or std.ascii.eqlIgnoreCase(ext, ".jxl");
}

fn onCanvasZoom(user: ?*anyopaque, zoom: f64, mode: model.Viewport.Mode) void {
    const self = cast.userData(ViewerWindow, user);
    self.header.setSize(zoom, mode);
}

fn onOriginal(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    cast.userData(ViewerWindow, user).loadOriginal();
}

fn srcVideoToggle(ctx: ?*anyopaque) void {
    cast.userData(ViewerWindow, ctx).togglePlay();
}

fn srcVideoRestart(ctx: ?*anyopaque) void {
    cast.userData(ViewerWindow, ctx).seekVideoTo(0);
}

fn srcVideoSeekTo(ctx: ?*anyopaque, target_ms: u64) void {
    cast.userData(ViewerWindow, ctx).seekVideoTo(target_ms);
}

fn onVideoTick(user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(ViewerWindow, user);
    if (self.content != .video) {
        self.video_tick = 0;
        return 0;
    }
    self.syncVideoBar();
    return @intFromBool(!self.degradeStarvedVideo());
}

fn onVideoEnded(stream: *c.GtkMediaStream, _: ?*c.GParamSpec, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(ViewerWindow, user);
    switch (self.content) {
        .video => |current_stream| if (current_stream != stream) return,
        else => return,
    }
    self.syncVideoBar();
}

/// The stream failed (no decoder, unreadable file, dropped host): say
/// why and fall back to the daemon poster.
fn onVideoError(stream: *c.GtkMediaStream, _: ?*c.GParamSpec, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(ViewerWindow, user);
    switch (self.content) {
        .video => |current_stream| if (current_stream != stream) return,
        else => return,
    }
    const err = c.gtk_media_stream_get_error(stream);
    const reason: []const u8 = if (err != null and err.*.message != null) std.mem.span(err.*.message) else "unknown error";
    var buf: [512:0]u8 = undefined;
    // The original over the link is the local decoder's to refuse (no
    // plugin for the codec, a container it cannot demux): the host
    // transcode is the rung below, tried once before giving up.
    if (self.videoIsRemote() and !self.video_retried and (self.videoRoute() orelse .direct) == .direct) {
        const resource = self.current() orelse return;
        const position = self.videoPositionMs();
        self.video_retried = true;
        const text = std.fmt.bufPrintSentinel(&buf, "Local playback failed ({s}); transcoding on the host", .{reason}, 0) catch "Local playback failed; transcoding on the host";
        c.gtk_label_set_text(self.status, text.ptr);
        self.startVideoStream(resource, .transcode, position);
        return;
    }
    const text = std.fmt.bufPrintSentinel(&buf, "Playback failed: {s}; showing the poster", .{reason}, 0) catch "Playback failed; showing the poster";
    self.closeVideo();
    if (self.current()) |resource| self.showPoster(resource);
    c.gtk_label_set_text(self.status, text.ptr);
}

fn onVideoPrepared(stream: *c.GtkMediaStream, _: ?*c.GParamSpec, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(ViewerWindow, user);
    switch (self.content) {
        .video => |current_stream| if (current_stream != stream) return,
        else => return,
    }
    if (c.gtk_media_stream_is_prepared(stream) == 0) return;
    if (self.video_pending_seek_ms > 0 and c.gtk_media_stream_is_seekable(stream) != 0) {
        c.gtk_media_stream_seek(stream, @intCast(self.video_pending_seek_ms * 1000));
    }
    self.video_pending_seek_ms = 0;
    self.syncVideoBar();
    const resource = self.current() orelse return;
    const duration_ms: u64 = self.videoDurationMs() orelse 0;
    var route_buf: [96]u8 = undefined;
    var buf: [700:0]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, "{s}  {d}:{d:0>2}{s}{s}", .{
        resource.name(),
        duration_ms / 60_000,
        (duration_ms / 1000) % 60,
        if (c.gtk_media_stream_has_video(stream) != 0) "" else "  audio only",
        self.videoRouteText(&route_buf),
    }, 0) catch "Playing";
    c.gtk_label_set_text(self.status, text.ptr);
    self.setFacts(if (c.gtk_media_stream_has_video(stream) != 0) "Video" else "Sound", text);
}

fn onCastTitle(user: ?*anyopaque, name: []const u8) void {
    const self = cast.userData(ViewerWindow, user);
    const n = @min(name.len, self.cast_title.len);
    @memcpy(self.cast_title[0..n], name[0..n]);
    self.cast_title_len = n;
    self.setTitle(name);
}

/// Status line for casts: recording title + position/duration, where
/// images show dimensions.
fn onCastState(user: ?*anyopaque, st: Terminal.PlayState) void {
    const self = cast.userData(ViewerWindow, user);
    const title = self.cast_title[0..self.cast_title_len];
    var buf: [700:0]u8 = undefined;
    const suffix: []const u8 = switch (st.state) {
        .paused => "  Paused",
        .finished => "  Finished",
        .seeking => "  Seeking...",
        .playing => "",
    };
    const text = if (st.duration_ms) |d|
        std.fmt.bufPrintSentinel(&buf, "{s}  {d}:{d:0>2} / {d}:{d:0>2}{s}", .{
            title,
            st.position_ms / 60_000,
            (st.position_ms / 1000) % 60,
            d / 60_000,
            (d / 1000) % 60,
            suffix,
        }, 0) catch return
    else
        std.fmt.bufPrintSentinel(&buf, "{s}  {d}:{d:0>2} / --:--{s}", .{
            title, st.position_ms / 60_000, (st.position_ms / 1000) % 60, suffix,
        }, 0) catch return;
    c.gtk_label_set_text(self.status, text.ptr);
}

fn onSessionPlaybackChanged(user: ?*anyopaque, event: image_canvas.Session.PlaybackEvent) void {
    const self = cast.userData(ViewerWindow, user);
    switch (event) {
        .state => {
            self.syncPlayback();
            self.updateAccessibleState();
        },
        // Per-frame ticks and seeks only move the transport bar — the
        // accessible description tracks state transitions, not every
        // frame.
        .position => if (self.session.animated() and self.content == .image) self.syncAnimBar(),
    }
}

// ── animated-image playbar source ────────────────────────────────

fn srcAnimToggle(ctx: ?*anyopaque) void {
    const self = cast.userData(ViewerWindow, ctx);
    self.session.togglePlayback();
}

fn srcAnimRestart(ctx: ?*anyopaque) void {
    const self = cast.userData(ViewerWindow, ctx);
    if (!self.session.animated()) return;
    self.session.seekToFrame(0);
    if (!self.session.isPlaying()) self.session.togglePlayback();
}

fn srcAnimSeekToMs(ctx: ?*anyopaque, target_ms: u64) void {
    const self = cast.userData(ViewerWindow, ctx);
    self.session.seekToMs(target_ms);
}

fn onCanvasNavigate(user: ?*anyopaque, delta: isize) void {
    const self = cast.userData(ViewerWindow, user);
    self.move(delta);
}

fn onCanvasRotate(user: ?*anyopaque, delta: i8) void {
    const self = cast.userData(ViewerWindow, user);
    self.rotate(delta);
}

/// `text` is what the dialog showed, from GLib.
fn onPropertiesClosed(text: ?*anyopaque, response: []const u8) void {
    defer c.g_free(text);
    if (!std.mem.eql(u8, response, "copy")) return;
    const display = c.gdk_display_get_default() orelse return;
    c.gdk_clipboard_set_text(c.gdk_display_get_clipboard(display), @ptrCast(text));
}

/// The compositor can put a window out of fullscreen by itself.
fn onFullscreened(window: *c.GtkWidget, _: ?*c.GParamSpec, user: ?*anyopaque) callconv(.c) void {
    if (c.gtk_widget_in_destruction(window) != 0) return;
    const self = cast.userData(ViewerWindow, user);
    self.header.syncFullscreen(self);
}

/// A dropped file replaces the batch, the same way a pick from the
/// Open dialog does. Non-local URIs (sftp://, trash://) carry no path
/// and are skipped; the first file that has one wins, once the async
/// type query (`filedrop.zig`) says it is not a folder.
fn onFileDrop(_: *c.GtkDropTarget, value: [*c]const c.GValue, _: f64, _: f64, user: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *ViewerWindow = @ptrCast(@alignCast(user.?));
    const drops = self.drops orelse return 0;
    if (dragspecs.holds(value)) {
        var it = dragspecs.Iter.init(value);
        while (it.next()) |rec| {
            if (rec.kind == .dir) continue;
            if (rec.spec.len > 0 and rec.spec[0] == '/')
                self.replaceWithLocal(rec.spec)
            else
                self.replaceWithSpec(rec.spec);
            return 1;
        }
        return 0;
    }
    if (c.g_type_check_value_holds(value, c.gdk_file_list_get_type()) == 0) return 0;
    return @intFromBool(filedrop.start(drops, @ptrCast(c.g_value_get_boxed(value))));
}

fn onDroppedFile(ctx: *anyopaque, path: [:0]const u8, _: usize) void {
    const self = cast.userData(ViewerWindow, ctx);
    self.replaceWithLocal(path);
}

fn onOpenDone(user: ?*anyopaque, result: ?@import("../filebrowser/picker.zig").Result) void {
    const window = cast.userData(c.GtkWidget, user);
    defer c.g_object_unref(@ptrCast(window));
    const res = result orelse return;
    if (res.specs.len == 0) return;
    const data = c.g_object_get_data(@ptrCast(window), VIEWER_QDATA) orelse return;
    const self: *ViewerWindow = @ptrCast(@alignCast(data));
    // Remote picks are PASSED THROUGH: the viewer loads `host:/path`
    // resources natively (daemon-backed), so refusing them here would
    // remove a capability it already has.
    self.replaceWithSpec(res.specs[0]);
}

/// In CAPTURE phase on the window: what this takes, no widget sees.
fn onKey(_: *c.GtkEventControllerKey, keyval: c_uint, _: c_uint, state: c.GdkModifierType, user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(ViewerWindow, user);
    // A dialog in the window has the keyboard.
    if (c.adw_application_window_get_visible_dialog(@ptrCast(self.window)) != null) return 0;
    const mods = state & input.SIGNIFICANT_MODS;
    if (keyval == c.GDK_KEY_Menu or (keyval == c.GDK_KEY_F10 and mods == c.GDK_SHIFT_MASK)) {
        if (self.content != .image) return 0; // the menu is the picture's
        chrome.showContextCentred(self);
        return 1;
    }
    const action = self.settings.action(keyval, state);
    if (action == .prefs_open) {
        self.settings.openPrefs(.files);
        return 1;
    }
    if (action == .restart) {
        @import("restart.zig").ask();
        return 1;
    }
    // A plain key is the viewer's, whatever a terminal window does with it.
    const plain = mods & ~@as(c_uint, c.GDK_SHIFT_MASK) == 0;
    if (plain and hostKey(self, keyval)) return 1;
    const bound = if (plain) null else if (action) |a| chrome.forAction(a) else null;
    const cmd = bound orelse chrome.forKey(self.fileKind(), keyval, state) orelse return 0;
    if (!chrome.offered(self, cmd)) return 0;
    chrome.run(self, cmd);
    return 1;
}

/// The keys that come before any command: what the host of a quick look
/// wants of Enter and Space, whatever is on show, and the way out of
/// fullscreen.
fn hostKey(self: *ViewerWindow, keyval: c_uint) bool {
    switch (keyval) {
        c.GDK_KEY_Return, c.GDK_KEY_KP_Enter => {
            const activate = self.options.on_activate orelse return false;
            const resource = self.current() orelse return false;
            activate(self.options.activate_ctx, resource.spec);
        },
        c.GDK_KEY_space, c.GDK_KEY_KP_Space => {
            if (!self.options.close_on_space) return false;
            c.gtk_window_close(@ptrCast(self.window));
        },
        c.GDK_KEY_Escape => {
            if (!self.isFullscreen()) return false;
            self.toggleFullscreen();
        },
        else => return false,
    }
    return true;
}

fn showAppChooser(self: *ViewerWindow, path: []const u8) void {
    _ = showAppChooserPath(self, path, false);
}

const ChooserCopy = struct {
    path: [:0]u8,
};

fn freeChooserCopy(user: ?*anyopaque) callconv(.c) void {
    const copy = cast.userData(ChooserCopy, user);
    _ = c.unlink(copy.path.ptr);
    std.heap.c_allocator.free(copy.path);
    std.heap.c_allocator.destroy(copy);
}

fn delayedChooserCopyCleanup(user: ?*anyopaque) callconv(.c) c.gboolean {
    freeChooserCopy(user);
    return 0;
}

/// GDestroyNotify on the chooser dialog: begin the delayed unlink of
/// the materialized temp copy once the dialog is gone, so an app the
/// user just launched still has 60 seconds to open the file (the same
/// grace the old dialog gave after its launch).
fn chooserCopyDialogGone(user: ?*anyopaque) callconv(.c) void {
    if (c.g_timeout_add_seconds(60, @ptrCast(&delayedChooserCopyCleanup), user) == 0)
        freeChooserCopy(user);
}

/// Show the file manager's local-app chooser for `path`. With
/// `owned_copy`, a returned `true` transfers ownership of the temp
/// file to the chooser (unlinked 60s after the dialog closes);
/// `false` leaves ownership with the caller.
fn showAppChooserPath(self: *ViewerWindow, path: []const u8, owned_copy: bool) bool {
    var copy: ?*ChooserCopy = null;
    if (owned_copy) {
        const allocator = std.heap.c_allocator;
        const cp = allocator.create(ChooserCopy) catch return false;
        cp.* = .{ .path = allocator.dupeSentinel(u8, path, 0) catch {
            allocator.destroy(cp);
            return false;
        } };
        copy = cp;
    }
    const dialog = browser_openwith.present(.{
        .allocator = std.heap.c_allocator,
        .parent = self.window,
        .path = path,
    }) orelse {
        if (copy) |cp| {
            // No unlink here: on failure the temp file stays owned by
            // the caller's LoadResult, which removes it itself.
            std.heap.c_allocator.free(cp.path);
            std.heap.c_allocator.destroy(cp);
        }
        c.gtk_label_set_text(self.status, "Could not open the application chooser");
        return false;
    };
    if (copy) |cp|
        c.g_object_set_data_full(@ptrCast(dialog), "sketerm-viewer-open-copy", @ptrCast(cp), @ptrCast(&chooserCopyDialogGone));
    return true;
}

const MountOpen = struct {
    viewer: ?*ViewerWindow,
    host: []u8,
    path: []u8,
};

fn openWithRemote(self: *ViewerWindow, host: []const u8, path: []const u8) void {
    if (self.pending_mount != null) {
        c.gtk_label_set_text(self.status, "An external application handoff is already being prepared");
        return;
    }
    const allocator = std.heap.c_allocator;
    const pending = allocator.create(MountOpen) catch return;
    pending.* = .{
        .viewer = self,
        .host = allocator.dupe(u8, host) catch {
            allocator.destroy(pending);
            return;
        },
        .path = allocator.dupe(u8, path) catch {
            allocator.free(pending.host);
            allocator.destroy(pending);
            return;
        },
    };
    self.pending_mount = pending;
    c.gtk_label_set_text(self.status, "Preparing the remote file for an external application...");
    hostmount.whenReady(allocator, host, @ptrCast(pending), &onOpenWithMountReady);
}

fn onOpenWithMountReady(user: ?*anyopaque, mounted: bool) void {
    const pending = cast.userData(MountOpen, user);
    defer {
        const allocator = std.heap.c_allocator;
        allocator.free(pending.host);
        allocator.free(pending.path);
        allocator.destroy(pending);
    }
    const self = pending.viewer orelse return;
    if (self.pending_mount == pending) self.pending_mount = null;
    if (!mounted) {
        startOpenCopy(self, pending.host, pending.path);
        return;
    }
    var path_buf: [8192]u8 = undefined;
    const local = hostmount.localPath(&path_buf, pending.host, pending.path) orelse {
        startOpenCopy(self, pending.host, pending.path);
        return;
    };
    showAppChooser(self, local);
}

fn startOpenCopy(self: *ViewerWindow, host: []const u8, path: []const u8) void {
    const spec = paths.formatSpecAlloc(self.allocator, host, path) catch return;
    defer self.allocator.free(spec);
    c.gtk_label_set_text(self.status, "Mount unavailable; downloading a temporary copy...");
    if (!self.open_target.start(spec, .external_copy))
        c.gtk_label_set_text(self.status, "Could not start the temporary-copy download");
}
