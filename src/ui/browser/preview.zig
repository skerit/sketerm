//! Preview pane, Quick Look overlay and thumbnails.
//!
//! Nothing here ever blocks the GLib loop: local probe/decode/save
//! runs on a worker thread; remote thumbnails ride the nonblocking fs
//! wire.
//!
//! Host-side thumbnail caching is the DAEMON's job, not this module's:
//! the LOCAL daemon's `thumbnail` op installs the spec 128px PNG into
//! the freedesktop cache and serves that path, so the entry is shared
//! with the desktop's other file managers and survives our restarts; a
//! REMOTE daemon (asked with `wire_cache`) keeps the codec bytes it
//! sends under its own ~/.cache/sketerm/thumbs instead. This side
//! never writes a second copy of a LOCAL entry — but thumbnails
//! fetched from a REMOTE host persist their transport sidecar bytes in
//! a private local cache (see "local persistent cache" below), because
//! the daemon's cache lives on the wrong machine to save a revisit the
//! round trip.
//!
//! The side panel and the Quick Look overlay are two views of ONE
//! pipeline: `previewers.resolve` picks a handler for the entry, one
//! `PreviewRead` fetches it over the fs wire, the result lands in a
//! bounded cache and is painted into whichever of the two is live.
//! A user handler's `host <command>` needs no new daemon verb: the
//! daemon already runs an arbitrary host-side command as a job
//! (`panelize`) and already serves ranged reads, so a previewer is
//! exactly "run this there, then read what it made".

const std = @import("std");
const rawname = @import("../../util/rawname.zig");
const c = @import("../../c.zig").c;
const atomicwrite = @import("../../util/atomicwrite.zig");
const clock = @import("../../util/clock.zig");
const wire = @import("../../mux/wire.zig");
const colkeys = @import("../../filebrowser/colkeys.zig");
const iconload = @import("../iconload.zig");
const hexdump = @import("../../filebrowser/hexdump.zig");
const textenc = @import("../../util/textenc.zig");
const mediacols = @import("mediacols.zig");
const previewers = @import("../../filebrowser/previewers.zig");
const thumbs_mod = @import("../../filebrowser/thumbs.zig");
const imagecodec = @import("../../util/imagecodec.zig");
const image_canvas = @import("../image_canvas.zig");
const image_decoder = @import("../image_decoder.zig");
const viewer_ui = @import("../viewer.zig");
const paths_mod = @import("../../filebrowser/paths.zig");
const pdflocal = @import("../../filebrowser/pdflocal.zig");
const fsjob = @import("../../mux/fsjob.zig");

const BTab = @import("types.zig").BTab;
const BrowserView = @import("view.zig").BrowserView;
const Dir = @import("types.zig").Dir;
const Entry = @import("types.zig").Entry;
const HostConn = @import("types.zig").HostConn;
const WireJobEv = @import("types.zig").WireJobEv;
const WireReply = @import("types.zig").WireReply;
const entryForPath = @import("nav.zig").entryForPath;
const errorPhrase = @import("../../filebrowser/format.zig").errorPhrase;
const fmtModeZ = @import("../../filebrowser/format.zig").fmtModeZ;
const fmtSize = @import("../../filebrowser/format.zig").fmtSize;
const fmtTimeZ = @import("../../filebrowser/format.zig").fmtTimeZ;
const guessMime = @import("open.zig").guessMime;
const open_mod = @import("open.zig");
const viewer_model = @import("../../viewer.zig");
const dirsweep = @import("../../util/dirsweep.zig");
const render_mod = @import("render.zig");
const fileicon = @import("../../filebrowser/fileicon.zig");
const isImageName = @import("../../filebrowser/paths.zig").isImageName;
const isPreviewMediaName = @import("../../filebrowser/paths.zig").isPreviewMediaName;
const isWorkerImageName = @import("../../filebrowser/paths.zig").isWorkerImageName;
const cast = @import("../../util/cast.zig");

/// Shared context between a BrowserView and its thumbnail worker
/// thread. Refcounted: the thread holds one ref, every in-flight
/// idle handback holds one; the view's deinit orphans it so late
/// results are dropped, never applied to a dead view.
pub const ThumbCtx = struct {
    view: *BrowserView,
    /// pthread via libc: Zig 0.16 std.Thread has no Mutex.
    mutex: c.pthread_mutex_t = undefined,
    cond: c.pthread_cond_t = undefined,
    queue: std.ArrayList(ThumbReq) = .empty,
    shutdown: bool = false,
    orphaned: bool = false,
    refs: u32 = 1,
    /// LOCAL cache dir (owned, c_allocator).
    cache_dir: []u8,

    pub fn lock(self: *ThumbCtx) void {
        _ = c.pthread_mutex_lock(&self.mutex);
    }
    pub fn unlock(self: *ThumbCtx) void {
        _ = c.pthread_mutex_unlock(&self.mutex);
    }

    pub fn ref(self: *ThumbCtx) void {
        self.lock();
        defer self.unlock();
        self.refs += 1;
    }

    pub fn unref(self: *ThumbCtx) void {
        self.lock();
        self.refs -= 1;
        const dead = self.refs == 0;
        self.unlock();
        if (dead) {
            const a = std.heap.c_allocator;
            for (self.queue.items) |*q| q.deinitReq();
            self.queue.deinit(a);
            a.free(self.cache_dir);
            _ = c.pthread_mutex_destroy(&self.mutex);
            _ = c.pthread_cond_destroy(&self.cond);
            a.destroy(self);
        }
    }
};

/// What a decode is for: a 128px row icon or a large preview image.
pub const ThumbKind = enum { row_thumb, preview };

/// One worker task: probe/generate a LOCAL thumbnail, or decode
/// remote SOURCE bytes into a spec-compliant thumbnail PNG.
pub const ThumbReq = struct {
    /// Absolute path on its OWNING host (key material).
    path: []u8,
    mtime_ms: i64,
    /// Remote-source bytes to decode (null = local file probe).
    data: ?[]u8 = null,
    /// Viewer-memory identity includes host; disk identity deliberately
    /// remains path-only because each host owns a separate cache.
    cache_key: []u8,
    kind: ThumbKind = .row_thumb,
    /// Preview-only: `data` is an ORIGINAL animated-capable image;
    /// decode every frame (multi-frame handback) instead of one
    /// bounded still.
    animate: bool = false,
    /// The view generation allowed to DISPLAY this result; 0 means
    /// cache-only (a preload must never paint over a newer selection).
    preview_generation: u64 = 0,
    remote_id: u64 = 0,

    pub fn deinitReq(self: *ThumbReq) void {
        const a = std.heap.c_allocator;
        a.free(self.path);
        a.free(self.cache_key);
        if (self.data) |d| a.free(d);
    }
};

/// Worker -> main-thread handback.
pub const ThumbResult = struct {
    ctx: *ThumbCtx,
    /// In-memory cache key ("path\x00mtime", owned by c_allocator).
    key: []u8,
    pixbuf: ?*c.GdkPixbuf,
    /// Multi-frame decode of an animated preview (c_allocator-owned
    /// raw RGBA; textures are minted on the main thread only).
    animation: ?image_decoder.Decoded = null,
    rgba: ?[]u8 = null,
    width: u32 = 0,
    height: u32 = 0,
    /// Original path (owned); identifies the row the result belongs to.
    path: []u8,
    mtime_ms: i64,
    kind: ThumbKind = .row_thumb,
    preview_generation: u64 = 0,
    remote_id: u64 = 0,
};

/// How long the pipeline tolerates SILENCE on the fetch in flight
/// before abandoning it.
///
/// The clock is reset by every frame that belongs to the fetch, so a
/// slow host-side generation is never killed mid-work; only a reply
/// that never comes is. Generous because the worst legitimate wait is
/// a decode queued behind a backlog of local thumbnails.
///
/// Without this the pipeline had ONE slot and no way out of it: an
/// unanswered read left `remote_thumb` set, `pumpRemoteThumbs`
/// returned immediately forever, and remote thumbnails were dead for
/// the life of the view.
pub const REMOTE_THUMB_SILENCE_MS: i64 = 60_000;

/// How often the silence deadline is checked while a fetch is in
/// flight. The source runs only then; it disarms itself once the
/// pipeline is idle.
const REMOTE_THUMB_TICK_MS: c.guint = 1000;

/// How many remote thumbnail fetches run at once. Each one costs a
/// host-side generator job plus a bounded sidecar read; serial was
/// the whole reason a folder of photos took minutes to fill in over
/// a far link (one job-spawn round trip per file, back to back).
pub const REMOTE_THUMB_CONCURRENCY = 4;

/// One remote thumbnail fetch in flight.
pub const RemoteThumb = struct {
    id: u64,
    hc: *HostConn,
    path: []u8,
    mtime_ms: i64,
    /// The entry's size; gates rendering a PDF here (pdflocal.zig).
    size: u64 = 0,
    /// `fetch_source` pulls a PDF its host cannot render, `local_wait`
    /// waits for the local daemon that renders it instead.
    phase: enum { start_job, wait_job, read_thumb, fetch_source, local_wait } = .start_job,
    req: u32 = 0,
    job: u64 = 0,
    buf: std.ArrayList(u8) = .empty,
    /// JXL/WebP sidecar on the file-owning host. Ephemeral unless
    /// `keep` (a wire-cache daemon answered with its persistent
    /// cache file, which must survive us).
    asset: []u8 = &.{},
    keep: bool = false,
    /// Monotonic ms of the last frame that belonged to this fetch;
    /// what REMOTE_THUMB_SILENCE_MS is measured from.
    last_ms: i64 = 0,
    /// The local daemon rendering a staged copy of this PDF instead of
    /// `hc`; every op and frame after the staging rides it, while `hc`
    /// and `path` stay the entry's identity.
    via: ?*HostConn = null,
    /// The staged local copy `via` renders (owned).
    staged: []u8 = &.{},

    pub fn destroy(self: *RemoteThumb, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        if (self.asset.len > 0) allocator.free(self.asset);
        if (self.staged.len > 0) allocator.free(self.staged);
        self.buf.deinit(allocator);
        allocator.destroy(self);
    }

    /// The connection this fetch's ops and frames currently use.
    pub fn wire(self: *const RemoteThumb) *HostConn {
        return self.via orelse self.hc;
    }

    /// A frame for this fetch arrived: the host is alive on it.
    fn touch(self: *RemoteThumb) void {
        self.last_ms = clock.nowMs();
    }

    pub fn silent(self: *const RemoteThumb, now_ms: i64) bool {
        return now_ms -| self.last_ms >= REMOTE_THUMB_SILENCE_MS;
    }
};

/// One in-flight preview fetch (chunked fs read, optionally behind a
/// generator job). The same struct serves the foreground target and
/// the preloader; `preload` decides whether its result may paint.
pub const PreviewRead = struct {
    req: u32,
    hc: *HostConn,
    /// Source file on `hc`'s host (owned).
    path: []u8,
    /// Cache identity, "host\x00path\x00mtime" (owned).
    key: []u8,
    /// The entry's size and mtime (0 = unknown); a PDF its host cannot
    /// render is fetched and rendered here only up to pdflocal's cap.
    size: u64 = 0,
    mtime_ms: i64 = 0,
    /// Host-side scratch file to unlink once read (owned; empty for
    /// producers that read the source or the thumbnail cache).
    temp: []u8 = &.{},
    /// `temp` is a wire-cache daemon's persistent cache file — never
    /// unlink it after reading.
    keep: bool = false,
    output: previewers.Output,
    /// Always render as hex, whatever the bytes look like.
    force_hex: bool = false,
    /// Render the bytes as asciicast header metadata; falls back to
    /// the plain text renderer when they do not parse as a cast.
    cast_meta: bool = false,
    /// This read fetches the ORIGINAL bytes of an animated-capable
    /// image (chunked, capped at PREVIEW_ANIM_CAP) for a multi-frame
    /// decode; its result bypasses the preview cache.
    animate: bool = false,
    /// Bytes buffered when the previous animate chunk was requested;
    /// a chunk reply that grew nothing aborts instead of looping.
    last_len: usize = 0,
    preload: bool,
    /// Generation allowed to paint this result; 0 for a preload.
    generation: u64,
    /// `job_start` waits for the id, `job_wait` for its events,
    /// `read_file` streams the bytes to show. `fetch_source` pulls a
    /// PDF its host cannot render and `local_wait` waits for the local
    /// daemon that renders it instead (pdflocal.zig).
    phase: enum { job_start, job_wait, read_file, fetch_source, local_wait } = .job_start,
    job: u64 = 0,
    /// Metadata the generator reported alongside its image (owned).
    note: []u8 = &.{},
    buf: std.ArrayList(u8) = .empty,
    /// A host-command image needs one second job to resize/transcode it.
    needs_transport: bool = false,
    /// The local daemon rendering a staged copy of this PDF instead of
    /// `hc`; every op and frame after the staging rides it, while the
    /// key stays the entry's.
    via: ?*HostConn = null,
    /// The staged local copy `via` renders (owned).
    staged: []u8 = &.{},

    pub fn destroy(self: *PreviewRead, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.key);
        if (self.temp.len > 0) allocator.free(self.temp);
        if (self.note.len > 0) allocator.free(self.note);
        if (self.staged.len > 0) allocator.free(self.staged);
        self.buf.deinit(allocator);
        allocator.destroy(self);
    }

    /// The connection this read's ops and frames currently use.
    pub fn wire(self: *const PreviewRead) *HostConn {
        return self.via orelse self.hc;
    }
};

/// One finished preview, kept so arrowing back is instant. Exactly
/// one of `texture`/`text` is set unless the fetch failed, in which
/// case `note` carries the honest reason.
pub const CacheItem = struct {
    key: []u8,
    texture: ?*c.GdkTexture = null,
    text: ?[]u8 = null,
    note: ?[]u8 = null,
    failed: bool = false,
    /// The text is a hex dump: its columns only line up unwrapped.
    hex: bool = false,

    /// A generator's metadata is parked under the key before its
    /// image finishes decoding; until then the entry is not yet a
    /// cache HIT, or arrowing back would show the note alone forever.
    fn complete(self: *const CacheItem) bool {
        return self.failed or self.texture != null or self.text != null;
    }

    fn deinit(self: *CacheItem, allocator: std.mem.Allocator) void {
        allocator.free(self.key);
        if (self.texture) |t| c.g_object_unref(@ptrCast(t));
        if (self.text) |s| allocator.free(s);
        if (self.note) |s| allocator.free(s);
    }
};

/// One queued neighbour to warm.
pub const PreloadItem = struct {
    hc: *HostConn,
    path: []u8,
    key: []u8,
    mtime_ms: i64,
    size: u64 = 0,

    fn deinit(self: *PreloadItem, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.key);
    }
};

/// Everything the preview feature owns beyond the side panel's
/// widgets. One BrowserView field instead of a scalar per concern.
pub const State = struct {
    /// User previewer rules, loaded on first use.
    rules: ?previewers.Rules = null,
    cache: std.ArrayList(CacheItem) = .empty,
    /// Neighbours still to warm (bounded by PRELOAD_QUEUE_CAP).
    preload_queue: std.ArrayList(PreloadItem) = .empty,
    /// The one preload fetch in flight, behind the foreground one.
    preload_read: ?*PreviewRead = null,
    /// The Quick Look host: a shared ViewerWindow opened on Space.
    /// Cleared by the window's own destroy handler; every path that
    /// frees the view closes the window FIRST (Space toggle, tab
    /// switch, BrowserView.deinit), so the raw back-pointer in that
    /// handler can never outlive the view.
    quick_look: ?*viewer_ui.ViewerWindow = null,
    /// Nonce source for host-side scratch file names.
    temp_seq: u64 = 0,

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        if (self.preload_read) |pr| pr.destroy(allocator);
        for (self.preload_queue.items) |*it| it.deinit(allocator);
        self.preload_queue.deinit(allocator);
        for (self.cache.items) |*it| it.deinit(allocator);
        self.cache.deinit(allocator);
        if (self.rules) |*r| r.deinit();
    }

    fn cacheFind(self: *State, key: []const u8) ?*CacheItem {
        for (self.cache.items) |*it| {
            if (std.mem.eql(u8, it.key, key)) return it;
        }
        return null;
    }

    /// Insert (replacing any same-key entry), dropping the oldest
    /// once the cache is full. Takes ownership of `item`.
    /// @return the stored entry, or null when it could not be kept
    /// (the item is released in that case).
    fn cachePut(self: *State, allocator: std.mem.Allocator, item: CacheItem) ?*CacheItem {
        if (self.cacheFind(item.key)) |old| {
            var replaced = old.*;
            replaced.deinit(allocator);
            old.* = item;
            return old;
        }
        if (self.cache.items.len >= PREVIEW_CACHE_CAP) {
            var oldest = self.cache.orderedRemove(0);
            oldest.deinit(allocator);
        }
        self.cache.append(allocator, item) catch {
            var dead = item;
            dead.deinit(allocator);
            return null;
        };
        return &self.cache.items[self.cache.items.len - 1];
    }
};

/// Content caps: whole image (bounded) vs a text head.
/// A built-in preview is at most 512x512 before JXL/WebP encoding,
/// so 2 MiB leaves ample framing/compression headroom.
pub const PREVIEW_IMAGE_CAP: usize = 2 << 20;

/// Source-byte cap under which an animated-capable image is fetched
/// WHOLE (chunked ranged reads, no host-side generator job) so the
/// sidebar can play it. 4x the transport image cap and the same
/// figure as THUMB_FILE_CAP: real-world animated GIFs routinely pass
/// 2 MiB, while an 8 MiB plain read is still only four MAX_READ
/// round trips and no decode has started yet. Over the cap the entry
/// keeps today's daemon-rendered 512px still exactly.
pub const PREVIEW_ANIM_CAP: usize = 8 << 20;

/// Per-frame pixel budget for the animated decode (the viewer's
/// preview budget); one 4MP frame is 16 MiB of RGBA.
const PREVIEW_ANIM_PIXELS: usize = 4 << 20;

/// Total decoded-RGBA budget across all frames. Exceeding it falls
/// back to a single still frame rather than failing the preview.
const PREVIEW_ANIM_RGBA_CAP: usize = 64 << 20;

pub const PREVIEW_TEXT_CAP: usize = 4096;

/// Bytes fetched for the head/hex producers.
pub const PREVIEW_HEAD_CAP: u64 = 4096;

/// Finished previews kept in memory. Small on purpose: each image
/// entry holds a decoded texture.
pub const PREVIEW_CACHE_CAP: usize = 12;

/// Tallest the info-panel preview stage may get. A portrait image is
/// letterboxed sideways at this height rather than growing the panel.
pub const PREVIEW_STAGE_MAX_H: c_int = 240;

/// Stage width assumed before the panel has ever been allocated (the
/// 220px panel minimum minus the inner box's 10px side margins).
const PREVIEW_STAGE_FALLBACK_W: c_int = 200;

/// Fixed lookahead around the current entry. The inventory's number
/// one remote pain point is thumbnail storms, so this never grows
/// with the directory: at most PRELOAD_QUEUE_CAP entries are queued
/// and exactly one is fetched at a time, behind the foreground read.
pub const PRELOAD_BEHIND: usize = 1;

pub const PRELOAD_AHEAD: usize = 2;

pub const PRELOAD_QUEUE_CAP: usize = PRELOAD_BEHIND + PRELOAD_AHEAD;

/// Row thumbnails decode local images up to this size.
pub const THUMB_FILE_CAP: u64 = 8 << 20;

pub const THUMB_CACHE_CAP: usize = 256;

pub fn ensureThumbWorker(self: *BrowserView) ?*ThumbCtx {
    if (self.thumb_ctx) |tc| return tc;
    const a = std.heap.c_allocator;
    const cache_root = c.g_get_user_cache_dir();
    const cd = std.mem.span(@as([*:0]const u8, @ptrCast(cache_root)));
    const tc = a.create(ThumbCtx) catch return null;
    tc.* = .{
        .view = self,
        .refs = 2, // worker thread + this view
        .cache_dir = a.dupe(u8, cd) catch {
            a.destroy(tc);
            return null;
        },
    };
    _ = c.pthread_mutex_init(&tc.mutex, null);
    _ = c.pthread_cond_init(&tc.cond, null);
    const th = std.Thread.spawn(.{}, thumbWorkerMain, .{tc}) catch {
        a.free(tc.cache_dir);
        a.destroy(tc);
        return null;
    };
    th.detach();
    self.thumb_ctx = tc;
    return tc;
}

pub fn thumbWorkerMain(tc: *ThumbCtx) void {
    defer tc.unref();
    while (true) {
        tc.lock();
        while (tc.queue.items.len == 0 and !tc.shutdown)
            _ = c.pthread_cond_wait(&tc.cond, &tc.mutex);
        if (tc.shutdown) {
            tc.unlock();
            return;
        }
        var req = tc.queue.orderedRemove(0);
        tc.unlock();
        thumbProcess(tc, &req);
        req.deinitReq();
    }
}

/// Codecs to advertise for images fetched over `hc`: the local
/// daemon's sidecar never crosses a network, so plain PNG skips the
/// transcode and keeps local previews independent of libjxl/libwebp.
/// Remote hosts get PNG as the last resort — a host without
/// libjxl/libwebp (or a static mux-portable, whose dlopen can never
/// load them) still previews, just with fatter transfers.
fn wireImageCodecs(hc: *HostConn) []const u8 {
    if (hc.host == null) return "png";
    const caps = imagecodec.capabilities();
    if (caps.len == 0) return "png";
    if (std.mem.eql(u8, caps, "jxl,webp")) return "jxl,webp,png";
    if (std.mem.eql(u8, caps, "jxl")) return "jxl,png";
    return "webp,png";
}

/// Decode + bound non-JXL/WebP wire data (the local daemon's PNG
/// sidecars) on the worker via gdk-pixbuf.
fn wirePixbuf(data: []const u8, kind: ThumbKind) ?*c.GdkPixbuf {
    const loader = c.gdk_pixbuf_loader_new();
    defer c.g_object_unref(loader); // drops the full-size pixbuf with it
    var loaded = false;
    if (c.gdk_pixbuf_loader_write(loader, data.ptr, data.len, null) != 0)
        loaded = c.gdk_pixbuf_loader_close(loader, null) != 0
    else
        _ = c.gdk_pixbuf_loader_close(loader, null);
    if (!loaded) return null;
    const full = c.gdk_pixbuf_loader_get_pixbuf(loader) orelse return null;
    const w: f64 = @floatFromInt(c.gdk_pixbuf_get_width(full));
    const h: f64 = @floatFromInt(c.gdk_pixbuf_get_height(full));
    if (w < 1 or h < 1) return null;
    const bound: f64 = if (kind == .preview) 1024.0 else 128.0;
    const scale = @max(w / bound, h / bound);
    const nw: c_int = if (scale > 1) @intFromFloat(@max(1.0, w / scale)) else @intFromFloat(w);
    const nh: c_int = if (scale > 1) @intFromFloat(@max(1.0, h / scale)) else @intFromFloat(h);
    return c.gdk_pixbuf_scale_simple(full, nw, nh, c.GDK_INTERP_BILINEAR);
}

/// Worker-side: probe the freedesktop cache, else decode +
/// save (local) / encode for write-back (remote bytes).
pub fn thumbProcess(tc: *ThumbCtx, req: *ThumbReq) void {
    const a = std.heap.c_allocator;
    var pixbuf: ?*c.GdkPixbuf = null;
    var animation: ?image_decoder.Decoded = null;
    var decoded_rgba: ?[]u8 = null;
    var decoded_width: u32 = 0;
    var decoded_height: u32 = 0;

    // The cache is every program's, keyed by the name as the disk has it.
    var path_buf: [4300]u8 = undefined;
    const path = rawname.bytesZ(&path_buf, req.path) orelse return;
    var ubuf: [4096 * 3 + 8]u8 = undefined;
    const uri = thumbs_mod.fileUri(path, &ubuf) orelse return;
    var mstr: [24:0]u8 = undefined;
    const msec = std.fmt.bufPrintSentinel(&mstr, "{d}", .{@divTrunc(req.mtime_ms, 1000)}, 0) catch return;

    if (req.data == null) {
        // LOCAL: cached thumbnail first (validated by MTime).
        var tp_buf: [4300:0]u8 = undefined;
        const tp = thumbs_mod.thumbPath(tc.cache_dir, path, tp_buf[0 .. tp_buf.len - 1]) orelse return;
        tp_buf[tp.len] = 0;
        if (c.gdk_pixbuf_new_from_file(&tp_buf, null)) |cached| {
            const mt = c.gdk_pixbuf_get_option(cached, "tEXt::Thumb::MTime");
            const ur = c.gdk_pixbuf_get_option(cached, "tEXt::Thumb::URI");
            if (mt != null and ur != null and std.mem.eql(u8, std.mem.span(mt), msec) and std.mem.eql(u8, std.mem.span(ur), uri)) {
                pixbuf = cached;
            } else {
                c.g_object_unref(cached);
            }
        }
        if (pixbuf == null) {
            var pz: [4300:0]u8 = undefined;
            const pp = std.fmt.bufPrintSentinel(&pz, "{s}", .{path}, 0) catch return;
            pixbuf = c.gdk_pixbuf_new_from_file_at_size(pp.ptr, 128, 128, null);
            if (pixbuf != null) saveLocalThumbRecoverable(tc, pixbuf.?, &tp_buf, tp.len, uri, msec);
        }
    } else if (req.animate) {
        // Original bytes of an animated-capable image: decode every
        // frame. Runs on this worker exactly like the viewer's load
        // thread runs decodeBytes -- glycin's load call is
        // synchronous and thread-safe. Any failure (or an animation
        // whose RGBA total busts the budget) degrades to a single
        // bounded still instead of a failure note.
        if (image_decoder.decodeBytes(a, req.data.?, .{
            .max_pixels = PREVIEW_ANIM_PIXELS,
            .max_animation_bytes = PREVIEW_ANIM_RGBA_CAP,
        })) |decoded| {
            var d = decoded;
            if (d.frames.len > 1) {
                animation = d;
            } else if (wirePixbuf(req.data.?, .preview)) |pb| {
                // A still after all: the bounded pixbuf decode keeps
                // the cached texture small, like every other still.
                pixbuf = pb;
                d.deinit(a);
            } else if (d.frames.len == 1) {
                // No pixbuf loader for this codec; keep the decoded
                // frame (ownership of the rgba moves out of `d`).
                decoded_rgba = d.frames[0].rgba;
                decoded_width = d.frames[0].width;
                decoded_height = d.frames[0].height;
                a.free(d.frames);
            } else {
                d.deinit(a);
            }
        } else |_| {
            pixbuf = wirePixbuf(req.data.?, .preview);
        }
    } else {
        // Wire images are bounded JXL/WebP transport data from remote
        // hosts, or plain PNG when the daemon is the local one.
        const max_pixels: usize = if (req.kind == .preview) 512 * 512 else 128 * 128;
        if (imagecodec.decode(a, req.data.?, max_pixels)) |decoded| {
            decoded_rgba = decoded.rgba;
            decoded_width = decoded.width;
            decoded_height = decoded.height;
        } else |_| {
            pixbuf = wirePixbuf(req.data.?, req.kind);
        }
    }

    // Hand the result to the main thread.
    const key = std.fmt.allocPrint(a, "{s}\x00{d}", .{ req.cache_key, req.mtime_ms }) catch {
        if (pixbuf) |pb| c.g_object_unref(pb);
        if (animation) |*anim| anim.deinit(a);
        if (decoded_rgba) |rgba| a.free(rgba);
        return;
    };
    const res = a.create(ThumbResult) catch {
        a.free(key);
        if (pixbuf) |pb| c.g_object_unref(pb);
        if (animation) |*anim| anim.deinit(a);
        if (decoded_rgba) |rgba| a.free(rgba);
        return;
    };
    res.* = .{
        .ctx = tc,
        .key = key,
        .pixbuf = pixbuf,
        .animation = animation,
        .rgba = decoded_rgba,
        .width = decoded_width,
        .height = decoded_height,
        .path = a.dupe(u8, req.path) catch {
            a.free(key);
            a.destroy(res);
            if (pixbuf) |pb| c.g_object_unref(pb);
            if (animation) |*anim| anim.deinit(a);
            if (decoded_rgba) |rgba| a.free(rgba);
            return;
        },
        .mtime_ms = req.mtime_ms,
        .kind = req.kind,
        .preview_generation = req.preview_generation,
        .remote_id = req.remote_id,
    };
    tc.ref();
    _ = c.g_idle_add(@ptrCast(&onThumbIdle), @ptrCast(res));
}

/// Atomically install a rebuildable local thumbnail without durability syncs.
pub fn saveLocalThumbRecoverable(tc: *ThumbCtx, pb: *c.GdkPixbuf, tp_buf: *[4300:0]u8, tp_len: usize, uri: []const u8, msec: [:0]const u8) void {
    var dbuf: [4300]u8 = undefined;
    const dir1 = std.fmt.bufPrint(&dbuf, "{s}/thumbnails", .{tc.cache_dir}) catch return;
    var z: [4300:0]u8 = undefined;
    if (std.fmt.bufPrintSentinel(&z, "{s}", .{dir1}, 0)) |d1| {
        _ = c.mkdir(d1.ptr, 0o700);
    } else |_| return;
    if (std.fmt.bufPrintSentinel(&z, "{s}/normal", .{dir1}, 0)) |d2| {
        _ = c.mkdir(d2.ptr, 0o700);
    } else |_| return;
    // gdk_pixbuf_save needs a path of its own, so this cannot go through
    // atomicwrite; it must still stage under atomicwrite's name so the
    // shared thumbnail directory's sweepers recognise an orphan, and so
    // two saves through one context cannot collide on a single path.
    var tmp: atomicwrite.StageBuf = undefined;
    const tmps = atomicwrite.stagePath(&tmp, tp_buf[0..tp_len]) catch return;
    var uz: [4096 * 3 + 8:0]u8 = undefined;
    @memcpy(uz[0..uri.len], uri);
    uz[uri.len] = 0;
    var installed = false;
    defer {
        if (!installed) _ = c.unlink(tmps.ptr);
    }
    if (c.gdk_pixbuf_save(pb, tmps.ptr, "png", null, "tEXt::Thumb::URI", &uz, "tEXt::Thumb::MTime", msec.ptr, @as(?*anyopaque, null)) == 0) return;
    if (c.chmod(tmps.ptr, 0o600) != 0) return;
    if (c.rename(tmps.ptr, tp_buf) != 0) return;
    installed = true;
}

pub fn onThumbIdle(user: ?*anyopaque) callconv(.c) c.gboolean {
    const res = cast.userData(ThumbResult, user);
    const a = std.heap.c_allocator;
    const tc = res.ctx;
    defer {
        a.free(res.key);
        a.free(res.path);
        // Frames were copied into textures (or the result was
        // dropped) by now; either way the raw RGBA dies here.
        if (res.animation) |*anim| anim.deinit(a);
        if (res.rgba) |rgba| a.free(rgba);
        a.destroy(res);
        tc.unref();
    }
    tc.lock();
    const orphaned = tc.orphaned;
    tc.unlock();
    if (orphaned) {
        if (res.pixbuf) |pb| c.g_object_unref(pb);
        return 0;
    }
    const self = tc.view;
    self.applyThumbResult(res);
    return 0;
}

fn resultTexture(res: *const ThumbResult) ?*c.GdkTexture {
    if (res.pixbuf) |pb| return c.gdk_texture_new_for_pixbuf(pb);
    const rgba = res.rgba orelse return null;
    if (res.width == 0 or res.height == 0) return null;
    const bytes = c.g_bytes_new(rgba.ptr, rgba.len) orelse return null;
    defer c.g_bytes_unref(bytes);
    return @ptrCast(@alignCast(c.gdk_memory_texture_new(
        @intCast(res.width),
        @intCast(res.height),
        c.GDK_MEMORY_R8G8B8A8,
        bytes,
        @intCast(res.width * 4),
    )));
}

pub fn applyThumbResult(self: *BrowserView, res: *ThumbResult) void {
    if (res.kind == .preview) {
        defer if (res.pixbuf) |pb| c.g_object_unref(pb);
        storePreviewImage(self, res);
        // The decode was the last step of a fetch; the next
        // neighbour may start now.
        self.pumpPreload();
        return;
    }
    if (resultTexture(res)) |tex| {
        defer if (res.pixbuf) |pb| c.g_object_unref(pb);
        if (self.thumbs.count() >= THUMB_CACHE_CAP) self.clearThumbCache();
        const owned = self.allocator.dupe(u8, res.key) catch {
            c.g_object_unref(@as(?*anyopaque, @ptrCast(tex)));
            return;
        };
        self.thumbs.put(owned, tex) catch {
            self.allocator.free(owned);
            c.g_object_unref(@as(?*anyopaque, @ptrCast(tex)));
            return;
        };
        // Swap the texture into the live rows directly; a full
        // rebuild only when no row was waiting for it (rare: the
        // listing was rebuilt without the pending-thumb marker).
        if (!self.applyThumbTexture(res.key, tex)) self.scheduleCoalescedRender();
    } else {
        if (self.thumb_failed.count() >= THUMB_CACHE_CAP) {
            var it = self.thumb_failed.iterator();
            while (it.next()) |kv| self.allocator.free(kv.key_ptr.*);
            self.thumb_failed.clearRetainingCapacity();
        }
        const owned = self.allocator.dupe(u8, res.key) catch return;
        self.thumb_failed.put(owned, {}) catch self.allocator.free(owned);
    }
    // A remote decode holds the pipeline slot until now.
    self.releaseRemoteThumbFor(res.remote_id);
}

/// Forget remembered preview/thumbnail FAILURES so an explicit
/// reload re-asks the host — fixing "installed the codec/previewer
/// on the remote, retried, still refused" without restarting
/// anything. Successful entries stay cached.
pub fn clearFailureCaches(self: *BrowserView) void {
    var i: usize = 0;
    while (i < self.preview_state.cache.items.len) {
        if (self.preview_state.cache.items[i].failed) {
            var dead = self.preview_state.cache.orderedRemove(i);
            dead.deinit(self.allocator);
        } else i += 1;
    }
    var it = self.thumb_failed.iterator();
    while (it.next()) |kv| self.allocator.free(kv.key_ptr.*);
    self.thumb_failed.clearRetainingCapacity();
}

/// The render-time lookup: cached texture, or a queued async
/// request (local worker / remote pipeline) and null for now.
pub fn thumbLookup(self: *BrowserView, hc: *HostConn, full: []const u8, e: Entry) ?*c.GdkTexture {
    if (!std.mem.eql(u8, e.kind, "file") or !isPreviewMediaName(e.name)) return null;
    if (isImageName(e.name) and e.size > THUMB_FILE_CAP) return null;
    var identity_buf: [4600]u8 = undefined;
    const identity = if (hc.host) |host|
        std.fmt.bufPrint(&identity_buf, "{s}:{s}", .{ host, full }) catch return null
    else
        full;
    var key_buf: [4700]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "{s}\x00{d}", .{ identity, e.mtime_ms }) catch return null;
    if (self.thumbs.get(key)) |t| return t;
    if (self.thumb_failed.contains(key)) return null;
    if (hc.host == null and isWorkerImageName(e.name)) {
        const tc = self.ensureThumbWorker() orelse return null;
        const a = std.heap.c_allocator;
        tc.lock();
        defer tc.unlock();
        for (tc.queue.items) |q| {
            if (std.mem.eql(u8, q.path, full)) return null; // queued
        }
        if (tc.queue.items.len > 512) return null; // bounded
        const owned = a.dupe(u8, full) catch return null;
        const cache_key = a.dupe(u8, full) catch {
            a.free(owned);
            return null;
        };
        tc.queue.append(a, .{ .path = owned, .cache_key = cache_key, .mtime_ms = e.mtime_ms }) catch {
            a.free(owned);
            a.free(cache_key);
            return null;
        };
        _ = c.pthread_cond_signal(&tc.cond);
    } else {
        // A remote entry may already be on the local disk cache from
        // an earlier visit: decode that instead of paying the wire.
        if (hc.host != null and remoteThumbFromDisk(self, full, identity, e.mtime_ms)) return null;
        self.enqueueRemoteThumb(hc, full, e.mtime_ms, e.size);
    }
    return null;
}

// ── local persistent cache of remote thumbnails ──────────────────
//
// The daemon's freedesktop cache lives on the file-owning host, so a
// fresh browser process used to re-fetch every remote thumbnail over
// the wire: one generator-job round trip plus a transfer per file,
// per visit. The bounded transport sidecar that comes back (JXL/WebP,
// 3-6x smaller than the spec PNG) is therefore persisted locally,
// keyed by md5 of the "host:path" identity and validated against the
// entry's mtime; a render-time hit hands the bytes straight to the
// decode worker with zero remote traffic. LOCAL hosts never land
// here — their daemon cache is already on this disk. Stale entries
// overwrite in place (same identity, same filename); growth from
// distinct files is bounded by a lazy oldest-first sweep.

pub const REMOTE_THUMB_HDR: usize = 12;
const REMOTE_THUMB_MAGIC = "SKT1";
/// Sweep threshold: at the typical 5-20KB per sidecar this caps the
/// cache around 20-80MB.
const REMOTE_THUMB_CACHE_MAX_FILES: usize = 4096;
/// How many the sweep removes once over the cap: enough slack that
/// one sweep per process start is plenty.
const REMOTE_THUMB_CACHE_SWEEP: usize = 1024;

pub fn packRemoteThumbHeader(out: *[REMOTE_THUMB_HDR]u8, mtime_ms: i64) void {
    out[0..4].* = REMOTE_THUMB_MAGIC.*;
    std.mem.writeInt(i64, out[4..12], mtime_ms, .little);
}

pub fn remoteThumbHeaderMtime(bytes: []const u8) ?i64 {
    if (bytes.len < REMOTE_THUMB_HDR) return null;
    if (!std.mem.eql(u8, bytes[0..4], REMOTE_THUMB_MAGIC)) return null;
    return std.mem.readInt(i64, bytes[4..12], .little);
}

/// The extension every file in the remote thumbnail cache carries;
/// the sweep selects candidates by it.
const REMOTE_THUMB_EXT = ".thumb";

/// Cache basename for one host-qualified identity: 32 hex chars of
/// md5 plus REMOTE_THUMB_EXT. Pure (unit-tested); md5 is key
/// derivation here, not integrity.
pub fn remoteThumbCacheName(identity: []const u8) [32 + REMOTE_THUMB_EXT.len]u8 {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(identity, &digest, .{});
    var out: [32 + REMOTE_THUMB_EXT.len]u8 = undefined;
    const hexd = "0123456789abcdef";
    for (digest, 0..) |b, i| {
        out[i * 2] = hexd[b >> 4];
        out[i * 2 + 1] = hexd[b & 15];
    }
    out[32..].* = REMOTE_THUMB_EXT.*;
    return out;
}

fn remoteThumbCacheDir(buf: []u8) ?[]const u8 {
    const base = c.g_get_user_cache_dir() orelse return null;
    return std.fmt.bufPrint(buf, "{s}/sketerm/remote-thumbs", .{
        std.mem.span(@as([*:0]const u8, @ptrCast(base))),
    }) catch null;
}

fn remoteThumbCachePath(z: *[4096:0]u8, identity: []const u8) ?[*:0]const u8 {
    var dbuf: [4096]u8 = undefined;
    const dir = remoteThumbCacheDir(&dbuf) orelse return null;
    const name = remoteThumbCacheName(identity);
    const s = std.fmt.bufPrintSentinel(z, "{s}/{s}", .{ dir, name }, 0) catch return null;
    return s.ptr;
}

/// Queue a worker decode from the local disk cache. True = the row's
/// thumbnail is on its way (or already queued) — no wire fetch owed.
fn remoteThumbFromDisk(self: *BrowserView, full: []const u8, identity: []const u8, mtime_ms: i64) bool {
    var z: [4096:0]u8 = undefined;
    const p = remoteThumbCachePath(&z, identity) orelse return false;
    const f = c.fopen(p, "rb") orelse return false;
    defer _ = c.fclose(f);
    var hdr: [REMOTE_THUMB_HDR]u8 = undefined;
    if (c.fread(&hdr, 1, hdr.len, f) != hdr.len) return false;
    const mt = remoteThumbHeaderMtime(&hdr) orelse return false;
    // Stale: the file changed since this was cached. Fall through to
    // the wire fetch, whose success overwrites this same filename.
    if (mt != mtime_ms) return false;
    const a = std.heap.c_allocator;
    const buf = a.alloc(u8, PREVIEW_IMAGE_CAP + 1) catch return false;
    const n = c.fread(buf.ptr, 1, buf.len, f);
    if (n == 0 or n > PREVIEW_IMAGE_CAP) {
        a.free(buf);
        return false;
    }
    const tc = self.ensureThumbWorker() orelse {
        a.free(buf);
        return false;
    };
    tc.lock();
    defer tc.unlock();
    for (tc.queue.items) |q| {
        if (std.mem.eql(u8, q.cache_key, identity)) {
            a.free(buf);
            return true; // already on its way
        }
    }
    if (tc.queue.items.len > 512) {
        a.free(buf);
        return false;
    }
    const path_owned = a.dupe(u8, full) catch {
        a.free(buf);
        return false;
    };
    const key_owned = a.dupe(u8, identity) catch {
        a.free(buf);
        a.free(path_owned);
        return false;
    };
    const data = a.realloc(buf, n) catch buf[0..n];
    tc.queue.append(a, .{
        .path = path_owned,
        .cache_key = key_owned,
        .mtime_ms = mtime_ms,
        .data = data,
    }) catch {
        a.free(data);
        a.free(path_owned);
        a.free(key_owned);
        return false;
    };
    _ = c.pthread_cond_signal(&tc.cond);
    return true;
}

/// One sweep per process: only counts (and prunes) when over the cap.
var remote_thumb_cache_swept = false;

fn writeRemoteThumbCache(host: []const u8, path: []const u8, mtime_ms: i64, bytes: []const u8) void {
    if (bytes.len == 0 or bytes.len > PREVIEW_IMAGE_CAP) return;
    var ibuf: [4600]u8 = undefined;
    const identity = std.fmt.bufPrint(&ibuf, "{s}:{s}", .{ host, path }) catch return;
    var dbuf: [4096]u8 = undefined;
    const dir = remoteThumbCacheDir(&dbuf) orelse return;
    var dz: [4096:0]u8 = undefined;
    const dirz = std.fmt.bufPrintSentinel(&dz, "{s}", .{dir}, 0) catch return;
    if (c.g_mkdir_with_parents(dirz.ptr, 0o700) != 0) return;
    if (!remote_thumb_cache_swept) {
        remote_thumb_cache_swept = true;
        sweepRemoteThumbCache(dirz.ptr);
    }
    var z: [4096:0]u8 = undefined;
    const final = remoteThumbCachePath(&z, identity) orelse return;
    // Recoverable cache: complete readers matter, persistence across a power
    // cut does not. The named cache API keeps unique staging and cleanup while
    // deliberately omitting data and parent fsyncs.
    var hdr: [REMOTE_THUMB_HDR]u8 = undefined;
    packRemoteThumbHeader(&hdr, mtime_ms);
    const payload = std.heap.c_allocator.alloc(u8, hdr.len + bytes.len) catch return;
    defer std.heap.c_allocator.free(payload);
    @memcpy(payload[0..hdr.len], &hdr);
    @memcpy(payload[hdr.len..], bytes);
    atomicwrite.writeCacheFile(std.mem.span(final), payload, 0o600) catch return;
}

/// Oldest-first prune, run at most once per process and only when
/// the cache exceeds its file cap.
fn sweepRemoteThumbCache(dirz: [*:0]const u8) void {
    dirsweep.sweep(dirz, .{
        .suffix = REMOTE_THUMB_EXT,
        .max_files = REMOTE_THUMB_CACHE_MAX_FILES,
        .trim_extra = REMOTE_THUMB_CACHE_SWEEP,
    });
}

pub fn enqueueRemoteThumb(self: *BrowserView, hc: *HostConn, path: []const u8, mtime_ms: i64, size: u64) void {
    for (self.remote_thumbs.items) |rt| {
        if (rt.hc == hc and std.mem.eql(u8, rt.path, path)) return;
    }
    for (self.remote_thumb_queue.items) |rt| {
        if (rt.hc == hc and std.mem.eql(u8, rt.path, path)) return;
    }
    if (self.remote_thumb_queue.items.len > 128) return;
    const rt = self.allocator.create(RemoteThumb) catch return;
    const id = self.next_remote_thumb_id;
    self.next_remote_thumb_id +%= 1;
    if (self.next_remote_thumb_id == 0) self.next_remote_thumb_id = 1;
    rt.* = .{
        .id = id,
        .hc = hc,
        .path = self.allocator.dupe(u8, path) catch {
            self.allocator.destroy(rt);
            return;
        },
        .mtime_ms = mtime_ms,
        .size = size,
    };
    self.remote_thumb_queue.append(self.allocator, rt) catch {
        rt.destroy(self.allocator);
        return;
    };
    self.pumpRemoteThumbs();
}

pub fn pumpRemoteThumbs(self: *BrowserView) void {
    while (self.remote_thumbs.items.len < REMOTE_THUMB_CONCURRENCY and
        self.remote_thumb_queue.items.len > 0)
    {
        const rt = self.remote_thumb_queue.orderedRemove(0);
        if (rt.hc.state != .ready) {
            rt.destroy(self.allocator);
            continue;
        }
        const route = pdflocal.routeBefore(rt.hc.host != null, std.fs.path.basename(rt.path), hostPdfOf(rt.hc), rt.size);
        if (route == .too_large) {
            // Thumbnails stay silent: no fetch, no note, just no picture.
            self.markThumbFailed(rt.hc, rt.path, rt.mtime_ms);
            rt.destroy(self.allocator);
            continue;
        }
        rt.req = self.nextReq();
        rt.phase = .start_job;
        rt.touch();
        self.remote_thumbs.append(self.allocator, rt) catch {
            rt.destroy(self.allocator);
            return;
        };
        armRemoteThumbWatch(self);
        if (route == .local) {
            startLocalThumb(self, rt);
            continue;
        }
        // Generation happens on the file-owning host. Only the
        // bounded JXL/WebP sidecar returns over the wire. Remote
        // hosts cache the codec bytes themselves (wire_cache) —
        // their freedesktop PNG serves nobody we care about there;
        // the LOCAL daemon keeps the spec PNG cache, which this
        // desktop's other file managers and pickers share.
        self.sendOp(rt.hc, .{
            .req = rt.req,
            .op = "thumbnail",
            .path = rt.path,
            .image_codecs = wireImageCodecs(rt.hc),
            .wire_cache = rt.hc.host != null,
        });
    }
}

/// What `hc`'s daemon said about rendering PDFs.
fn hostPdfOf(hc: *HostConn) pdflocal.HostPdf {
    const conn = hc.io();
    return pdflocal.hostPdf(conn.caps.preview_tools, conn.pdf_preview);
}

/// The staged local copy of `hc`'s PDF at `path` (pdflocal.stagedPath).
fn stagedPdfPath(buf: []u8, hc: *HostConn, path: []const u8, size: u64, mtime_ms: i64) ?[]const u8 {
    const cache = c.g_get_user_cache_dir() orelse return null;
    return pdflocal.stagedPath(buf, std.mem.span(@as([*:0]const u8, @ptrCast(cache))), hc.host orelse return null, path, size, mtime_ms);
}

/// The local daemon's connection for rendering a staged PDF, or null
/// when it cannot be reached.
fn localDaemon(self: *BrowserView) ?*HostConn {
    const local = self.hostConnFor(null) orelse return null;
    return if (local.state == .dead) null else local;
}

fn failThumb(self: *BrowserView, rt: *RemoteThumb) void {
    self.markThumbFailed(rt.hc, rt.path, rt.mtime_ms);
    self.finishRemoteThumb(rt);
}

/// Render the thumbnail of a PDF its host cannot render on the local
/// daemon: from the staged copy when there is one, else fetch it first.
fn startLocalThumb(self: *BrowserView, rt: *RemoteThumb) void {
    var buf: [4096]u8 = undefined;
    const staged = stagedPdfPath(&buf, rt.hc, rt.path, rt.size, rt.mtime_ms) orelse return failThumb(self, rt);
    rt.staged = self.allocator.dupe(u8, staged) catch return failThumb(self, rt);
    if (pdflocal.isStaged(rt.staged, rt.size)) return renderStagedThumb(self, rt);
    // One read carries the whole PDF (pdflocal's cap is one MAX_READ).
    rt.phase = .fetch_source;
    rt.req = self.nextReq();
    rt.buf.clearRetainingCapacity();
    self.sendOp(rt.hc, .{ .req = rt.req, .op = "read", .path = rt.path, .off = @as(u64, 0), .len = pdflocal.LOCAL_RENDER_MAX_BYTES });
}

fn renderStagedThumb(self: *BrowserView, rt: *RemoteThumb) void {
    rt.via = localDaemon(self) orelse return failThumb(self, rt);
    if (rt.via.?.state != .ready) {
        rt.phase = .local_wait;
        return;
    }
    sendLocalThumb(self, rt);
}

fn sendLocalThumb(self: *BrowserView, rt: *RemoteThumb) void {
    rt.phase = .start_job;
    rt.req = self.nextReq();
    rt.touch();
    self.sendOp(rt.via.?, .{ .req = rt.req, .op = "thumbnail", .path = rt.staged, .image_codecs = "png", .wire_cache = false });
}

/// A connection came up: start the local renders that waited for it.
pub fn previewHostReady(self: *BrowserView, hc: *HostConn) void {
    for (self.remote_thumbs.items) |rt| {
        if (rt.phase == .local_wait and rt.via == hc) sendLocalThumb(self, rt);
    }
    inline for (.{ &self.preview_read, &self.preview_state.preload_read }) |slot| {
        if (slot.*) |pr| if (pr.phase == .local_wait and pr.via == hc) sendLocalPreview(self, pr);
    }
}

/// A landed navigation obsoletes every QUEUED thumbnail fetch: the
/// rows that wanted them are gone, and the new folder's visible rows
/// re-queue theirs at first render (thumbLookup). Fetches already in
/// flight finish — there are at most REMOTE_THUMB_CONCURRENCY and
/// their results cache for a return visit.
pub fn dropQueuedThumbs(self: *BrowserView) void {
    for (self.remote_thumb_queue.items) |rt| rt.destroy(self.allocator);
    self.remote_thumb_queue.clearRetainingCapacity();
}

/// Start the silence watch, if it is not already running.
fn armRemoteThumbWatch(self: *BrowserView) void {
    if (self.remote_thumb_watch != 0) return;
    self.remote_thumb_watch = c.g_timeout_add(
        REMOTE_THUMB_TICK_MS,
        @ptrCast(&onRemoteThumbWatch),
        @ptrCast(self),
    );
}

/// Abandon the fetch in flight once the daemon has gone quiet on it,
/// freeing the pipeline's one slot for the rest of the queue.
///
/// Deliberately silent in the UI: a missing thumbnail is not worth
/// clobbering the status line, and the entry is marked failed so the
/// row is not re-queued in a loop.
pub fn onRemoteThumbWatch(user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(BrowserView, user);
    const now = clock.nowMs();
    var i: usize = 0;
    while (i < self.remote_thumbs.items.len) {
        const rt = self.remote_thumbs.items[i];
        if (!rt.silent(now)) {
            i += 1;
            continue;
        }
        if (rt.phase == .wait_job and rt.job != 0 and rt.wire().state == .ready)
            self.sendOp(rt.wire(), .{ .req = @as(u32, 0), .op = "job_cancel", .job = rt.job });
        self.markThumbFailed(rt.hc, rt.path, rt.mtime_ms);
        // Removed WITHOUT pumping: the pump below runs once, after
        // every timed-out slot is gone.
        _ = self.remote_thumbs.orderedRemove(i);
        if (rt.asset.len > 0 and !rt.keep and rt.wire().state == .ready)
            self.sendOp(rt.wire(), .{ .req = @as(u32, 0), .op = "unlink", .path = rt.asset });
        rt.destroy(self.allocator);
    }
    self.pumpRemoteThumbs();
    if (self.remote_thumbs.items.len > 0) return 1;
    // Idle: the next pump re-arms.
    self.remote_thumb_watch = 0;
    return 0;
}

/// Release one finished (or failed) fetch: its slot frees, its
/// host-side sidecar is unlinked, and the queue advances.
pub fn finishRemoteThumb(self: *BrowserView, rt: *RemoteThumb) void {
    for (self.remote_thumbs.items, 0..) |x, i| {
        if (x == rt) {
            _ = self.remote_thumbs.orderedRemove(i);
            break;
        }
    }
    if (rt.asset.len > 0 and !rt.keep and rt.wire().state == .ready)
        self.sendOp(rt.wire(), .{ .req = @as(u32, 0), .op = "unlink", .path = rt.asset });
    rt.destroy(self.allocator);
    self.pumpRemoteThumbs();
}

/// Feed frames into the remote-thumbnail pipeline. Frames are keyed
/// to a specific in-flight fetch by req (fs_data/fs_reply) or job id
/// (fs_job); anything that matches none of them is not ours.
pub fn feedRemoteThumb(self: *BrowserView, hc: *HostConn, ftype: wire.FrameType, payload: []const u8) bool {
    if (self.remote_thumbs.items.len == 0) return false;
    switch (ftype) {
        .fs_data => {
            if (payload.len < 12) return false;
            const req = std.mem.readInt(u32, payload[0..4], .little);
            const rt = thumbByReq(self, hc, req) orelse return false;
            // The fetch is alive: restart its silence deadline before
            // anything below can free it.
            rt.touch();
            rt.buf.appendSlice(self.allocator, payload[12..]) catch {};
            return true;
        },
        .fs_reply => {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const rep = rawname.read(WireReply, arena.allocator(), payload) catch return false;
            const rt = thumbByReq(self, hc, rep.req) orelse return false;
            rt.touch();
            switch (rt.phase) {
                .start_job => {
                    if (!rep.ok or rep.job == 0) {
                        self.markThumbFailed(rt.hc, rt.path, rt.mtime_ms);
                        self.finishRemoteThumb(rt);
                        return true;
                    }
                    rt.job = rep.job;
                    rt.phase = .wait_job;
                    return true;
                },
                .read_thumb => {
                    if (!rep.ok or !rep.eof or rep.size > PREVIEW_IMAGE_CAP or rt.buf.items.len == 0) {
                        self.markThumbFailed(rt.hc, rt.path, rt.mtime_ms);
                        self.finishRemoteThumb(rt);
                        return true;
                    }
                    // Persist the sidecar bytes so the next visit (or
                    // process) decodes from local disk instead of
                    // re-fetching. Local-daemon fetches skip this:
                    // their freedesktop cache is already on this disk.
                    if (rt.hc.host) |host|
                        writeRemoteThumbCache(host, rt.path, rt.mtime_ms, rt.buf.items);
                    // Deliberately NOT finishRemoteThumb: the worker
                    // handback needs rt's host + path, so
                    // releaseRemoteThumbFor owns the release and
                    // pumps the next queue entry. If the handoff
                    // failed there is no handback, and leaving the
                    // slot occupied would wedge it for the life of
                    // the view.
                    if (!self.queueRemoteDecode(rt)) {
                        self.markThumbFailed(rt.hc, rt.path, rt.mtime_ms);
                        self.finishRemoteThumb(rt);
                    }
                    return true;
                },
                .fetch_source => {
                    if (!rep.ok or !rep.eof or rep.size > pdflocal.LOCAL_RENDER_MAX_BYTES or rt.buf.items.len != rep.size) {
                        failThumb(self, rt);
                        return true;
                    }
                    pdflocal.stage(rt.staged, rt.buf.items) catch {
                        failThumb(self, rt);
                        return true;
                    };
                    rt.buf.clearRetainingCapacity();
                    renderStagedThumb(self, rt);
                    return true;
                },
                .wait_job, .local_wait => return false,
            }
        },
        .fs_job => {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const ev = rawname.read(WireJobEv, arena.allocator(), payload) catch return false;
            const rt = thumbByJob(self, hc, ev.job) orelse return false;
            rt.touch();
            if (std.mem.eql(u8, ev.ev, "done") and ev.path.len > 0) {
                rt.keep = ev.keep;
                rt.asset = self.allocator.dupe(u8, ev.path) catch {
                    self.markThumbFailed(rt.hc, rt.path, rt.mtime_ms);
                    self.finishRemoteThumb(rt);
                    return true;
                };
                rt.req = self.nextReq();
                rt.phase = .read_thumb;
                rt.buf.clearRetainingCapacity();
                self.sendOp(rt.wire(), .{ .req = rt.req, .op = "read", .path = ev.path, .off = @as(u64, 0), .len = @as(u64, 2 << 20) });
            } else if (std.mem.eql(u8, ev.ev, "error") or std.mem.eql(u8, ev.ev, "canceled")) {
                // A host without the PDF generator: render it here.
                const route = if (rt.via == null)
                    pdflocal.routeAfterFailure(rt.hc.host != null, std.fs.path.basename(rt.path), ev.kind, rt.size)
                else
                    null;
                if (route == .local) {
                    rt.job = 0;
                    startLocalThumb(self, rt);
                } else failThumb(self, rt);
            }
            return true;
        },
        else => return false,
    }
}

fn thumbByReq(self: *BrowserView, hc: *HostConn, req: u32) ?*RemoteThumb {
    for (self.remote_thumbs.items) |rt| {
        if (rt.wire() == hc and rt.req == req) return rt;
    }
    return null;
}

fn thumbByJob(self: *BrowserView, hc: *HostConn, job: u64) ?*RemoteThumb {
    if (job == 0) return null;
    for (self.remote_thumbs.items) |rt| {
        if (rt.wire() == hc and rt.phase == .wait_job and rt.job == job) return rt;
    }
    return null;
}

/// The host's bounded JXL/WebP transport image arrived: hand it to the
/// worker to decode off the loop. The daemon keeps its spec PNG local.
/// @return false when the job was NOT handed off, in which case no
/// handback will ever arrive and the caller owns `rt`'s release.
pub fn queueRemoteDecode(self: *BrowserView, rt: *RemoteThumb) bool {
    const tc = self.ensureThumbWorker() orelse return false;
    const a = std.heap.c_allocator;
    const path = a.dupe(u8, rt.path) catch return false;
    const key = if (rt.hc.host) |host|
        std.fmt.allocPrint(a, "{s}:{s}", .{ host, rt.path }) catch {
            a.free(path);
            return false;
        }
    else
        a.dupe(u8, rt.path) catch {
            a.free(path);
            return false;
        };
    const data = a.dupe(u8, rt.buf.items) catch {
        a.free(path);
        a.free(key);
        return false;
    };
    tc.lock();
    defer tc.unlock();
    tc.queue.append(a, .{ .path = path, .cache_key = key, .mtime_ms = rt.mtime_ms, .data = data, .remote_id = rt.id }) catch {
        a.free(path);
        a.free(key);
        a.free(data);
        return false;
    };
    _ = c.pthread_cond_signal(&tc.cond);
    return true;
}

pub fn releaseRemoteThumbFor(self: *BrowserView, remote_id: u64) void {
    if (remote_id == 0) return;
    for (self.remote_thumbs.items) |rt| {
        if (rt.id == remote_id) {
            self.finishRemoteThumb(rt);
            return;
        }
    }
}

pub fn markThumbFailed(self: *BrowserView, hc: *HostConn, path: []const u8, mtime_ms: i64) void {
    var identity_buf: [4600]u8 = undefined;
    const identity = if (hc.host) |host|
        std.fmt.bufPrint(&identity_buf, "{s}:{s}", .{ host, path }) catch return
    else
        path;
    var key_buf: [4300]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "{s}\x00{d}", .{ identity, mtime_ms }) catch return;
    const owned = self.allocator.dupe(u8, key) catch return;
    self.thumb_failed.put(owned, {}) catch self.allocator.free(owned);
}

/// Give `to` the pictures this window has of the files below `path`.
pub fn shareThumbs(self: *BrowserView, to: *BrowserView, path: []const u8) void {
    var it = self.thumbs.iterator();
    while (it.next()) |kv| {
        if (to.thumbs.count() >= THUMB_CACHE_CAP) return;
        if (std.mem.indexOf(u8, kv.key_ptr.*, path) == null or to.thumbs.contains(kv.key_ptr.*)) continue;
        const key = to.allocator.dupe(u8, kv.key_ptr.*) catch return;
        to.thumbs.put(key, kv.value_ptr.*) catch return to.allocator.free(key);
        _ = c.g_object_ref(@ptrCast(kv.value_ptr.*));
    }
}

pub fn clearThumbCache(self: *BrowserView) void {
    var it = self.thumbs.iterator();
    while (it.next()) |kv| {
        c.g_object_unref(@ptrCast(kv.value_ptr.*));
        self.allocator.free(kv.key_ptr.*);
    }
    self.thumbs.clearRetainingCapacity();
}

// ── the preview pipeline (side panel + Quick Look) ──────────────

pub fn clearPreviewContent(self: *BrowserView) void {
    self.preview_image.clear();
    setStageHeight(self, null);
    showPanelPic(self, false);
    c.gtk_label_set_text(self.preview_text, "");
}

/// The browser's widgets are gone but the view is not: stop the
/// animated preview WITHOUT publishing into the dead widget tree.
///
/// An animated sidebar preview is the only thing here that ticks on a
/// GLib timer, and `Session`'s timer holds a pointer into the view,
/// which outlives the widgets -- so the pointer never dangles, but a
/// tick landing after the GtkPicture's last reference dropped would
/// call into freed GTK. Detaching the canvas first empties the
/// publish list, so the clear that stops the timer touches nothing.
/// Idempotent: every teardown path may call it, and `deinit` still
/// stops the timer for the case where no widget teardown ran at all.
pub fn severPreviewAnimation(self: *BrowserView) void {
    if (self.preview_canvas) |*canvas| self.preview_image.detach(canvas);
    self.preview_image.clear();
}

/// Drop everything this host owed the preview pipeline.
pub fn previewHostDied(self: *BrowserView, hc: *HostConn) void {
    if (self.preview_read) |pr| {
        if (pr.hc == hc or pr.via == hc) self.abandonPreviewRead();
    }
    if (self.preview_state.preload_read) |pr| {
        if (pr.hc == hc or pr.via == hc) self.abandonPreload();
    }
    var i: usize = 0;
    while (i < self.preview_state.preload_queue.items.len) {
        if (self.preview_state.preload_queue.items[i].hc == hc) {
            var it = self.preview_state.preload_queue.orderedRemove(i);
            it.deinit(self.allocator);
        } else i += 1;
    }
}

pub fn abandonPreviewRead(self: *BrowserView) void {
    endRead(self, &self.preview_read);
}

pub fn abandonPreload(self: *BrowserView) void {
    endRead(self, &self.preview_state.preload_read);
}

/// Cancel and release the read in `slot`. A generator job that may
/// still be running is canceled fire-and-forget: the helper is
/// ephemeral and may already have been reaped, and that "no such
/// job" reply is not a user-facing failure.
fn endRead(self: *BrowserView, slot: *?*PreviewRead) void {
    const pr = slot.* orelse return;
    slot.* = null;
    if (pr.phase == .job_wait and pr.job != 0 and pr.wire().state == .ready)
        self.sendOp(pr.wire(), .{ .req = @as(u32, 0), .op = "job_cancel", .job = pr.job });
    if (pr.temp.len > 0 and !pr.keep and pr.wire().state == .ready)
        self.sendOp(pr.wire(), .{ .req = @as(u32, 0), .op = "unlink", .path = pr.temp });
    pr.destroy(self.allocator);
}

/// Cancel and release host-side preview assets while connections still live.
pub fn shutdownTransfers(self: *BrowserView) void {
    endRead(self, &self.preview_read);
    endRead(self, &self.preview_state.preload_read);
    if (self.remote_thumb_watch != 0) {
        _ = c.g_source_remove(self.remote_thumb_watch);
        self.remote_thumb_watch = 0;
    }
    for (self.remote_thumbs.items) |rt| {
        if (rt.phase == .wait_job and rt.job != 0 and rt.wire().state == .ready)
            self.sendOp(rt.wire(), .{ .req = @as(u32, 0), .op = "job_cancel", .job = rt.job });
        if (rt.asset.len > 0 and !rt.keep and rt.wire().state == .ready)
            self.sendOp(rt.wire(), .{ .req = @as(u32, 0), .op = "unlink", .path = rt.asset });
        rt.destroy(self.allocator);
    }
    self.remote_thumbs.clearRetainingCapacity();
    for (self.remote_thumb_queue.items) |rt| rt.destroy(self.allocator);
    self.remote_thumb_queue.clearRetainingCapacity();
}

/// The entry the preview is about: the last-selected row.
fn previewTargetPath(tab: *BTab) ?[]const u8 {
    if (tab.selected.items.len == 0) return null;
    return tab.selected.items[tab.selected.items.len - 1];
}

/// Cache identity for one entry: host, path and mtime, so an edited
/// file is never shown from a stale entry.
fn cacheKey(buf: []u8, hc: *HostConn, path: []const u8, mtime_ms: i64) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}\x00{s}\x00{d}", .{
        hc.host orelse "", path, mtime_ms,
    }) catch null;
}

// ── the Information panel (Dolphin-style) ───────────────────────

/// Build the Information panel and wire its widgets onto the view.
/// The caller (buildUi) parents the returned root into the paned
/// whose divider gives the panel its width.
pub fn buildInfoPanel(self: *BrowserView) *c.GtkWidget {
    const panel = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_widget_set_size_request(panel, 220, -1);

    const sw = c.gtk_scrolled_window_new();
    c.gtk_scrolled_window_set_policy(@ptrCast(sw), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_widget_set_vexpand(sw, 1);

    const inner = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 8);
    c.gtk_widget_set_margin_start(inner, 10);
    c.gtk_widget_set_margin_end(inner, 10);
    c.gtk_widget_set_margin_top(inner, 10);
    c.gtk_widget_set_margin_bottom(inner, 10);

    // The preview stage is CAPPED at PREVIEW_STAGE_MAX_H: images scale
    // into it, so selecting a huge photo can never blow the panel's
    // geometry open. A decoded image then shrinks the stage to its
    // aspect-fitted height (setStageHeight) so a wide picture does not
    // sit between two slabs of canvas background.
    const stage = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_widget_set_size_request(stage, -1, PREVIEW_STAGE_MAX_H);
    // The stage's own height is the whole point, so it must not inherit
    // its children's vexpand: an expanding stage swallows the panel's
    // leftover height and the size request stops meaning anything.
    c.gtk_widget_set_vexpand(stage, 0);
    c.gtk_widget_set_valign(stage, c.GTK_ALIGN_START);
    self.preview_canvas = image_canvas.Canvas.init();
    const ppic = self.preview_canvas.?.widget();
    c.gtk_widget_set_vexpand(ppic, 1);
    c.gtk_widget_set_visible(ppic, 0);
    const picon = c.gtk_image_new();
    c.gtk_image_set_pixel_size(@ptrCast(picon), 128);
    c.gtk_widget_set_vexpand(picon, 1);
    c.gtk_box_append(@ptrCast(stage), ppic);
    c.gtk_box_append(@ptrCast(stage), picon);
    c.gtk_box_append(@ptrCast(inner), stage);

    // Bold, centered, selectable name that wraps anywhere.
    const pname = c.gtk_label_new("");
    c.gtk_widget_add_css_class(pname, "heading");
    c.gtk_label_set_wrap(@ptrCast(pname), 1);
    c.gtk_label_set_wrap_mode(@ptrCast(pname), c.PANGO_WRAP_WORD_CHAR);
    c.gtk_label_set_justify(@ptrCast(pname), c.GTK_JUSTIFY_CENTER);
    // FILL + max_width_chars, not CENTER: the label must wrap at the
    // panel's width, never report the whole filename as its natural
    // width (a huge natural/minimum forces the paned divider open).
    c.gtk_widget_set_halign(pname, c.GTK_ALIGN_FILL);
    c.gtk_label_set_max_width_chars(@ptrCast(pname), 1);
    c.gtk_label_set_selectable(@ptrCast(pname), 1);
    c.gtk_box_append(@ptrCast(inner), pname);

    c.gtk_box_append(@ptrCast(inner), c.gtk_separator_new(c.GTK_ORIENTATION_HORIZONTAL));

    // Two-column key/value grid in the small caption font, exactly
    // Dolphin's metadata list.
    const grid = c.gtk_grid_new();
    c.gtk_grid_set_row_spacing(@ptrCast(grid), 3);
    c.gtk_grid_set_column_spacing(@ptrCast(grid), 10);
    c.gtk_box_append(@ptrCast(inner), grid);

    // Free-form note: no-selection text, directory summaries,
    // generator metadata, failure notes.
    const pmeta = c.gtk_label_new("");
    c.gtk_label_set_xalign(@ptrCast(pmeta), 0);
    c.gtk_label_set_wrap(@ptrCast(pmeta), 1);
    // WORD_CHAR: a long unbreakable token (path, URL) must not set the
    // label's minimum width — that is what let content widen the panel.
    c.gtk_label_set_wrap_mode(@ptrCast(pmeta), c.PANGO_WRAP_WORD_CHAR);
    c.gtk_label_set_max_width_chars(@ptrCast(pmeta), 1);
    c.gtk_label_set_selectable(@ptrCast(pmeta), 1);
    c.gtk_widget_add_css_class(pmeta, "dim-label");
    c.gtk_widget_add_css_class(pmeta, "caption");
    c.gtk_box_append(@ptrCast(inner), pmeta);

    // Content head (text/hex). Vertical growth belongs to the outer
    // scroller; this inner one only ever scrolls a hexdump sideways.
    const ptext_scroll = c.gtk_scrolled_window_new();
    c.gtk_scrolled_window_set_policy(@ptrCast(ptext_scroll), c.GTK_POLICY_NEVER, c.GTK_POLICY_NEVER);
    const ptext = c.gtk_label_new("");
    c.gtk_label_set_xalign(@ptrCast(ptext), 0);
    c.gtk_label_set_yalign(@ptrCast(ptext), 0);
    c.gtk_label_set_wrap(@ptrCast(ptext), 1);
    c.gtk_label_set_wrap_mode(@ptrCast(ptext), c.PANGO_WRAP_WORD_CHAR);
    c.gtk_label_set_max_width_chars(@ptrCast(ptext), 1);
    c.gtk_label_set_selectable(@ptrCast(ptext), 1);
    c.gtk_widget_add_css_class(ptext, "monospace");
    c.gtk_widget_add_css_class(ptext, "caption");
    c.gtk_scrolled_window_set_child(@ptrCast(ptext_scroll), ptext);
    c.gtk_box_append(@ptrCast(inner), ptext_scroll);

    c.gtk_scrolled_window_set_child(@ptrCast(sw), inner);
    c.gtk_box_append(@ptrCast(panel), sw);

    self.preview_box = panel.?;
    self.preview_pic = ppic;
    self.preview_icon = picon.?;
    self.preview_name = @ptrCast(@alignCast(pname));
    self.preview_grid = grid.?;
    self.preview_text = @ptrCast(@alignCast(ptext));
    self.preview_text_scroll = ptext_scroll.?;
    self.preview_meta = @ptrCast(@alignCast(pmeta));
    if (self.preview_canvas) |*canvas| self.preview_image.attach(self.allocator, canvas) catch {};
    return panel.?;
}

/// Build the compact sidebar info card ("now playing" style): a
/// thumbnail beside a name and two fact lines, pinned under the
/// places list. Hidden until the user opts in (side_info).
pub fn buildSideCard(self: *BrowserView) *c.GtkWidget {
    const card = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8);
    c.gtk_widget_add_css_class(card, "card");
    c.gtk_widget_set_margin_start(card, 6);
    c.gtk_widget_set_margin_end(card, 6);
    c.gtk_widget_set_margin_top(card, 6);
    c.gtk_widget_set_margin_bottom(card, 6);
    const pad = 8;
    const img = c.gtk_image_new();
    c.gtk_image_set_pixel_size(@ptrCast(img), 48);
    c.gtk_widget_set_margin_start(img, pad);
    c.gtk_widget_set_margin_top(img, pad);
    c.gtk_widget_set_margin_bottom(img, pad);
    c.gtk_box_append(@ptrCast(card), img);
    const col = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 1);
    c.gtk_widget_set_hexpand(col, 1);
    c.gtk_widget_set_valign(col, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_margin_end(col, pad);
    c.gtk_widget_set_margin_top(col, pad);
    c.gtk_widget_set_margin_bottom(col, pad);
    const title = c.gtk_label_new("");
    c.gtk_label_set_xalign(@ptrCast(title), 0);
    c.gtk_label_set_ellipsize(@ptrCast(title), c.PANGO_ELLIPSIZE_MIDDLE);
    c.gtk_widget_add_css_class(title, "caption-heading");
    c.gtk_box_append(@ptrCast(col), title);
    const sub = c.gtk_label_new("");
    c.gtk_label_set_xalign(@ptrCast(sub), 0);
    c.gtk_label_set_ellipsize(@ptrCast(sub), c.PANGO_ELLIPSIZE_END);
    c.gtk_widget_add_css_class(sub, "caption");
    c.gtk_widget_add_css_class(sub, "dim-label");
    c.gtk_box_append(@ptrCast(col), sub);
    const sub2 = c.gtk_label_new("");
    c.gtk_label_set_xalign(@ptrCast(sub2), 0);
    c.gtk_label_set_ellipsize(@ptrCast(sub2), c.PANGO_ELLIPSIZE_END);
    c.gtk_widget_add_css_class(sub2, "caption");
    c.gtk_widget_add_css_class(sub2, "dim-label");
    c.gtk_box_append(@ptrCast(col), sub2);
    c.gtk_box_append(@ptrCast(card), col);
    c.gtk_widget_set_visible(card, 0);

    self.side_card = card.?;
    self.side_card_img = img.?;
    self.side_card_title = @ptrCast(@alignCast(title));
    self.side_card_sub = @ptrCast(@alignCast(sub));
    self.side_card_sub2 = @ptrCast(@alignCast(sub2));
    return card.?;
}

fn setCardLabel(label: *c.GtkLabel, text: []const u8) void {
    var z: [512:0]u8 = undefined;
    const n = @min(text.len, z.len - 1);
    @memcpy(z[0..n], text[0..n]);
    z[n] = 0;
    c.gtk_label_set_text(label, &z);
}

const SelectionSummary = struct {
    files: usize = 0,
    dirs: usize = 0,
    missing: usize = 0,
    bytes: u64 = 0,
    overflowed: bool = false,
};

fn addSelectionEntry(summary: *SelectionSummary, entry: ?*const Entry) void {
    const e = entry orelse {
        summary.missing += 1;
        return;
    };
    if (e.tdir) {
        summary.dirs += 1;
        return;
    }
    summary.files += 1;
    if (std.math.maxInt(u64) - summary.bytes < e.size) summary.overflowed = true;
    summary.bytes +|= e.size;
}

fn selectionSummarySlow(tab: *BTab) SelectionSummary {
    var summary = SelectionSummary{};
    for (tab.selected.items) |path| addSelectionEntry(&summary, entryForPath(tab, path));
    return summary;
}

fn collectSelectedDir(summary: *SelectionSummary, wanted: *std.StringHashMapUnmanaged(void), dir: *Dir) void {
    var path_buf: [4096]u8 = undefined;
    for (dir.entries.items) |*entry| {
        const path = dir.fullPath(entry.*, &path_buf) orelse continue;
        if (!wanted.remove(path)) continue;
        addSelectionEntry(summary, entry);
    }
}

fn selectionSummary(tab: *BTab) SelectionSummary {
    var wanted: std.StringHashMapUnmanaged(void) = .empty;
    defer wanted.deinit(tab.view.allocator);
    for (tab.selected.items) |path|
        wanted.put(tab.view.allocator, path, {}) catch return selectionSummarySlow(tab);

    var summary = SelectionSummary{};
    collectSelectedDir(&summary, &wanted, tab.root);
    for (tab.subdirs.items) |dir| collectSelectedDir(&summary, &wanted, dir);
    for (tab.ancestors.items) |dir| collectSelectedDir(&summary, &wanted, dir);
    summary.missing = wanted.count();
    return summary;
}

test "selection summary totals files without pretending folders are sized" {
    var summary = SelectionSummary{};
    const file = Entry{
        .name = @constCast("a"),
        .kind = @constCast("file"),
        .size = 42,
        .mode = 0,
        .mtime_ms = 0,
        .target = null,
        .tdir = false,
    };
    const folder = Entry{
        .name = @constCast("dir"),
        .kind = @constCast("directory"),
        .size = 4096,
        .mode = 0,
        .mtime_ms = 0,
        .target = null,
        .tdir = true,
    };
    addSelectionEntry(&summary, &file);
    addSelectionEntry(&summary, &folder);
    addSelectionEntry(&summary, null);
    try std.testing.expectEqual(@as(usize, 1), summary.files);
    try std.testing.expectEqual(@as(usize, 1), summary.dirs);
    try std.testing.expectEqual(@as(usize, 1), summary.missing);
    try std.testing.expectEqual(@as(u64, 42), summary.bytes);
}

/// Refresh the sidebar card from the current selection. Cheap and
/// fetch-free: cached row thumbnail or themed icon, stat facts only.
pub fn updateSideCard(self: *BrowserView) void {
    if (!self.side_info) return;
    const tab = self.currentTab() orelse return;
    const summary = if (tab.selected.items.len > 1) selectionSummary(tab) else null;
    updateSideCardSummary(self, tab, summary);
}

fn updateSideCardSummary(self: *BrowserView, tab: *BTab, multi_summary: ?SelectionSummary) void {
    if (!self.side_info) return;
    var type_buf: [256:0]u8 = undefined;
    var sz: [48:0]u8 = undefined;
    var tz: [40:0]u8 = undefined;
    var line: [128]u8 = undefined;
    if (tab.selected.items.len > 1) {
        const summary = multi_summary orelse selectionSummary(tab);
        setCardLabel(self.side_card_title, std.fmt.bufPrint(&line, "{d} items selected", .{tab.selected.items.len}) catch "");
        if (summary.files > 0) {
            setCardLabel(self.side_card_sub, std.fmt.bufPrint(&line, "{s} in {d} file(s)", .{
                fmtSize(&sz, summary.bytes), summary.files,
            }) catch "");
        } else {
            setCardLabel(self.side_card_sub, "");
        }
        if (summary.overflowed) {
            setCardLabel(self.side_card_sub2, "size exceeds the supported range; displayed total is a lower bound");
        } else if (summary.dirs > 0 and summary.missing > 0) {
            setCardLabel(self.side_card_sub2, std.fmt.bufPrint(&line, "{d} folder(s) not included; {d} size(s) unavailable", .{
                summary.dirs, summary.missing,
            }) catch "some sizes unavailable");
        } else if (summary.dirs > 0) {
            setCardLabel(self.side_card_sub2, std.fmt.bufPrint(&line, "{d} folder(s) - contents not included", .{summary.dirs}) catch "folder contents not included");
        } else if (summary.missing > 0) {
            setCardLabel(self.side_card_sub2, std.fmt.bufPrint(&line, "{d} item size(s) unavailable", .{summary.missing}) catch "some sizes unavailable");
        } else {
            setCardLabel(self.side_card_sub2, "");
        }
        c.gtk_image_set_from_icon_name(@ptrCast(@alignCast(self.side_card_img)), "dialog-information-symbolic");
        return;
    }
    const path = if (tab.selected.items.len == 1) tab.selected.items[0] else tab.root.path;
    const entry = entryForPath(tab, path);
    const base = std.fs.path.basename(path);
    setCardLabel(self.side_card_title, if (base.len > 0) base else path);
    if (entry) |e| {
        const type_s = std.mem.span(render_mod.coarseTypeZ(e.*, &type_buf));
        if (e.tdir) {
            var items: [32]u8 = undefined;
            setCardLabel(self.side_card_sub, std.fmt.bufPrint(&line, "{s}  {s}", .{ type_s, fileicon.fmtItems(&items, e.children) }) catch type_s);
        } else {
            setCardLabel(self.side_card_sub, std.fmt.bufPrint(&line, "{s}  {s}", .{ type_s, fmtSize(&sz, e.size) }) catch type_s);
        }
        setCardLabel(self.side_card_sub2, if (e.mtime_ms != 0) std.mem.span(fmtTimeZ(&tz, e.mtime_ms)) else "");
        if (self.thumbLookup(tab.hc, path, e.*)) |tex| {
            c.gtk_image_set_from_paintable(@ptrCast(@alignCast(self.side_card_img)), @ptrCast(tex));
        } else {
            setImageEntryIcon(self.side_card_img, e.name, e.tdir);
        }
    } else {
        // The current folder (no selection): honest folder facts.
        var items: [32]u8 = undefined;
        setCardLabel(self.side_card_sub, std.fmt.bufPrint(&line, "Folder  {s}", .{
            fileicon.fmtItems(&items, @intCast(tab.root.entries.items.len)),
        }) catch "Folder");
        setCardLabel(self.side_card_sub2, "");
        setImageEntryIcon(self.side_card_img, "", true);
    }
}

/// Themed icon for name/kind into an existing GtkImage. The image's
/// pixel size is preserved (iconload sets it, so it is read first).
fn setImageEntryIcon(img: *c.GtkWidget, name: []const u8, is_dir: bool) void {
    const px = c.gtk_image_get_pixel_size(@ptrCast(@alignCast(img)));
    if (is_dir) return iconload.setImageIcon(img, img, "folder", px);
    var nz: [512:0]u8 = undefined;
    const n = @min(name.len, nz.len - 1);
    @memcpy(nz[0..n], name[0..n]);
    nz[n] = 0;
    var uncertain: c.gboolean = 0;
    const ctype = c.g_content_type_guess(&nz, null, 0, &uncertain);
    if (ctype != null) {
        defer c.g_free(ctype);
        if (c.g_content_type_get_icon(ctype)) |gicon| {
            defer c.g_object_unref(gicon);
            return iconload.setImageGicon(img, img, @ptrCast(gicon), px);
        }
    }
    iconload.setImageIcon(img, img, "text-x-generic", px);
}

/// The card view toggle (View options menu).
pub fn onSideInfoToggled(check: *c.GtkCheckButton, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(BrowserView, user);
    const want = c.gtk_check_button_get_active(check) != 0;
    if (want == self.side_info) return;
    self.side_info = want;
    c.gtk_widget_set_visible(self.side_card, @intFromBool(want));
    if (want) updateSideCard(self);
    _ = self.savePlaces();
}

fn clearInfoGrid(self: *BrowserView) void {
    while (c.gtk_widget_get_first_child(self.preview_grid)) |child|
        c.gtk_grid_remove(@ptrCast(@alignCast(self.preview_grid)), child);
    self.preview_grid_rows = 0;
}

/// One key/value row; a valueless row is simply not shown.
fn addInfoRow(self: *BrowserView, key: [*:0]const u8, value: []const u8) void {
    if (value.len == 0) return;
    const k = c.gtk_label_new(key);
    c.gtk_label_set_xalign(@ptrCast(k), 1);
    c.gtk_widget_set_halign(k, c.GTK_ALIGN_END);
    c.gtk_widget_set_valign(k, c.GTK_ALIGN_START);
    c.gtk_widget_add_css_class(k, "dim-label");
    c.gtk_widget_add_css_class(k, "caption");
    var vz: [512:0]u8 = undefined;
    const n = @min(value.len, vz.len - 1);
    @memcpy(vz[0..n], value[0..n]);
    vz[n] = 0;
    const v = c.gtk_label_new(&vz);
    c.gtk_label_set_xalign(@ptrCast(v), 0);
    c.gtk_widget_set_hexpand(v, 1);
    c.gtk_label_set_wrap(@ptrCast(v), 1);
    c.gtk_label_set_wrap_mode(@ptrCast(v), c.PANGO_WRAP_WORD_CHAR);
    c.gtk_label_set_max_width_chars(@ptrCast(v), 1);
    c.gtk_label_set_selectable(@ptrCast(v), 1);
    c.gtk_widget_add_css_class(v, "caption");
    c.gtk_grid_attach(@ptrCast(@alignCast(self.preview_grid)), k, 0, self.preview_grid_rows, 1, 1);
    c.gtk_grid_attach(@ptrCast(@alignCast(self.preview_grid)), v, 1, self.preview_grid_rows, 1, 1);
    self.preview_grid_rows += 1;
}

fn setPanelName(self: *BrowserView, text: []const u8) void {
    var z: [512:0]u8 = undefined;
    const n = @min(text.len, z.len - 1);
    @memcpy(z[0..n], text[0..n]);
    z[n] = 0;
    c.gtk_label_set_text(self.preview_name, &z);
    c.gtk_widget_set_visible(@ptrCast(@alignCast(self.preview_name)), @intFromBool(n > 0));
}

fn setPanelIconName(self: *BrowserView, name: [*:0]const u8) void {
    const px = c.gtk_image_get_pixel_size(@ptrCast(@alignCast(self.preview_icon)));
    iconload.setImageIcon(self.preview_icon, self.preview_icon, name, px);
}

/// Themed stage icon for an entry (used until/unless a real preview
/// texture lands).
fn setPanelIcon(self: *BrowserView, name: []const u8, is_dir: bool) void {
    setImageEntryIcon(self.preview_icon, name, is_dir);
}

/// Current stage width, read from the live allocation so a widened
/// panel is honoured on the next paint without a size-allocate hook.
fn stageWidth(self: *BrowserView) c_int {
    if (c.gtk_widget_get_parent(self.preview_pic)) |stage| {
        const w = c.gtk_widget_get_width(stage);
        if (w > 0) return w;
    }
    const panel = c.gtk_widget_get_width(self.preview_box);
    if (panel > 20) return panel - 20;
    return PREVIEW_STAGE_FALLBACK_W;
}

/// Size the stage to the image's aspect-fitted height (capped at
/// PREVIEW_STAGE_MAX_H) so a wide picture hugs its own bounds instead
/// of floating in dark canvas background. Icon and text previews keep
/// the full fixed stage, which is what stops the panel jumping.
/// Called on EVERY paint: a cached texture repainted on re-selection
/// must re-shrink the stage a text preview just reset.
fn setStageHeight(self: *BrowserView, texture: ?*c.GdkTexture) void {
    const stage = c.gtk_widget_get_parent(self.preview_pic) orelse return;
    var h = PREVIEW_STAGE_MAX_H;
    if (texture) |tex| {
        const tw = c.gdk_texture_get_width(tex);
        const th = c.gdk_texture_get_height(tex);
        if (tw > 0 and th > 0) {
            const fitted = @round(@as(f64, @floatFromInt(stageWidth(self))) *
                @as(f64, @floatFromInt(th)) / @as(f64, @floatFromInt(tw)));
            h = @intFromFloat(std.math.clamp(fitted, 1, @as(f64, @floatFromInt(PREVIEW_STAGE_MAX_H))));
        }
    }
    c.gtk_widget_set_size_request(stage, -1, h);
}

/// Exactly one of texture/icon shows in the stage.
fn showPanelPic(self: *BrowserView, has_pic: bool) void {
    c.gtk_widget_set_visible(self.preview_pic, @intFromBool(has_pic));
    c.gtk_widget_set_visible(self.preview_icon, @intFromBool(!has_pic));
}

/// The single-entry metadata rows: stat facts first, then whatever
/// media fields the columns already cached. Never a fetch.
fn fillEntryPanel(self: *BrowserView, tab: *BTab, path: []const u8, entry: ?*Entry) void {
    setPanelName(self, std.fs.path.basename(path));
    const e = entry orelse {
        setPanelIcon(self, std.fs.path.basename(path), false);
        return;
    };
    setPanelIcon(self, e.name, e.tdir);
    var buf: [256:0]u8 = undefined;
    var sz: [48:0]u8 = undefined;
    var tz: [40:0]u8 = undefined;
    var mz: [16:0]u8 = undefined;
    addInfoRow(self, "Type", std.mem.span(render_mod.coarseTypeZ(e.*, &buf)));
    if (e.tdir) {
        var items: [32]u8 = undefined;
        addInfoRow(self, "Items", fileicon.fmtItems(&items, e.children));
    } else {
        addInfoRow(self, "Size", fmtSize(&sz, e.size));
    }
    if (e.mtime_ms != 0) addInfoRow(self, "Modified", std.mem.span(fmtTimeZ(&tz, e.mtime_ms)));
    if (e.btime_ms != 0) addInfoRow(self, "Created", std.mem.span(fmtTimeZ(&tz, e.btime_ms)));
    if (e.owner.len > 0) {
        addInfoRow(self, "Owner", e.owner);
    } else {
        addInfoRow(self, "Owner", std.fmt.bufPrint(buf[0..64], "{d}", .{e.uid}) catch "");
    }
    if (e.group.len > 0) addInfoRow(self, "Group", e.group);
    // Dolphin's combined permissions form: symbolic (octal).
    var perm: [32]u8 = undefined;
    const perm_s = std.fmt.bufPrint(&perm, "{s} ({o:0>3})", .{
        std.mem.span(fmtModeZ(&mz, e.mode, e.tdir)), e.mode,
    }) catch "";
    addInfoRow(self, "Permissions", perm_s);
    if (e.target) |t| addInfoRow(self, "Links to", t);
    if (e.tags.len > 0) addInfoRow(self, "Tags", e.tags);

    const interesting = [_][]const u8{
        "media.format",           "media.width", "media.height", "media.duration_ms",
        "media.bitrate_kbps",     "tag.title",   "tag.artist",   "tag.album",
        "exif.datetime_original", "exif.model",  "doc.pages",    "doc.author",
    };
    const estimated = if (mediacols.lookup(self, tab.hc, path, e.mtime_ms, "media.duration_estimated")) |v|
        std.mem.eql(u8, v, "1")
    else
        false;
    for (interesting) |key| {
        const raw = mediacols.lookup(self, tab.hc, path, e.mtime_ms, key) orelse continue;
        var disp: [192]u8 = undefined;
        var kz: [64:0]u8 = undefined;
        const label_z = std.fmt.bufPrintSentinel(&kz, "{s}", .{colkeys.label(key)}, 0) catch continue;
        addInfoRow(self, label_z, colkeys.display(key, raw, estimated, false, &disp));
    }
}

/// Nothing selected: the panel describes the folder itself (Dolphin's
/// behavior), so it is never a dead box.
fn showFolderSummary(self: *BrowserView, tab: *BTab) void {
    const path = tab.root.path;
    const base = std.fs.path.basename(path);
    setPanelName(self, if (base.len > 0) base else path);
    setPanelIcon(self, "", true);
    addInfoRow(self, "Type", "Folder");
    var items: [32]u8 = undefined;
    addInfoRow(self, "Items", fileicon.fmtItems(&items, @intCast(tab.root.entries.items.len)));
    addInfoRow(self, "Location", path);
    startPreview(self, tab.hc, path, 0, 0, true, false);
}

/// N entries selected: an aggregate, like Dolphin's "N items".
fn showMultiSummary(self: *BrowserView, tab: *BTab, summary: SelectionSummary) void {
    var nb: [64]u8 = undefined;
    setPanelName(self, std.fmt.bufPrint(&nb, "{d} items selected", .{tab.selected.items.len}) catch "");
    setPanelIconName(self, "dialog-information-symbolic");
    var b: [48]u8 = undefined;
    if (summary.files > 0) addInfoRow(self, "Files", std.fmt.bufPrint(&b, "{d}", .{summary.files}) catch "");
    var b2: [48]u8 = undefined;
    if (summary.dirs > 0) addInfoRow(self, "Folders", std.fmt.bufPrint(&b2, "{d}", .{summary.dirs}) catch "");
    var sz: [48:0]u8 = undefined;
    if (summary.files > 0) addInfoRow(self, if (summary.dirs == 0 and summary.missing == 0 and !summary.overflowed) "Total size" else "Known file size", fmtSize(&sz, summary.bytes));
    if (summary.dirs > 0) addInfoRow(self, "Size note", "folder contents are not included");
    if (summary.overflowed) addInfoRow(self, "Size limit", "the displayed value is a lower bound");
    if (summary.missing > 0) addInfoRow(self, "Unavailable", std.fmt.bufPrint(&b, "{d} item(s)", .{summary.missing}) catch "some items");
}

/// Refresh the Information panel from the current target. Every call
/// is a new generation: results from the previous one are dropped
/// rather than painted over the new entry.
pub fn updatePreview(self: *BrowserView) void {
    // Every selection/navigation change funnels through here, so
    // the picker's selection hook rides it.
    if (self.picker) |pk| pk.on_selection_changed(pk.ctx);
    // The sidebar card follows every selection change, even with the
    // full panel off; it is deliberately fetch-free.
    const selected_tab = self.currentTab();
    const panel_visible = self.preview_on;
    const multi_summary: ?SelectionSummary = if (selected_tab) |tab|
        (if (tab.selected.items.len > 1 and (self.side_info or panel_visible)) selectionSummary(tab) else null)
    else
        null;
    if (self.side_info) if (selected_tab) |tab| updateSideCardSummary(self, tab, multi_summary);
    if (!panel_visible) return;
    self.preview_generation +%= 1;
    if (self.preview_generation == 0) self.preview_generation = 1;
    self.abandonPreviewRead();
    self.clearPreviewContent();
    clearInfoGrid(self);
    setPanelName(self, "");
    showPanelPic(self, false);
    setPanelIconName(self, "text-x-generic");

    const tab = self.currentTab() orelse return;
    // A multi-selection gets an aggregate panel.
    if (tab.selected.items.len > 1) {
        showMultiSummary(self, tab, multi_summary orelse selectionSummary(tab));
        return;
    }
    const path = previewTargetPath(tab) orelse {
        showFolderSummary(self, tab);
        return;
    };
    const entry = entryForPath(tab, path);
    fillEntryPanel(self, tab, path, entry);

    const is_dir = if (entry) |e| e.tdir else false;
    startPreview(self, tab.hc, path, if (entry) |e| e.mtime_ms else 0, if (entry) |e| e.size else 0, is_dir, false);
    self.schedulePreload(tab, path);
}

/// The user's previewer rules, loaded once per view.
fn userRules(self: *BrowserView) []const previewers.Rule {
    if (self.preview_state.rules == null)
        self.preview_state.rules = previewers.load(self.allocator);
    return self.preview_state.rules.?.list;
}

/// Sidebar animation POLICY, not a content class (paths.classify
/// stays the type oracle): which names the panel fetches original
/// bytes for so they loop in place. Without glycin only GIF
/// qualifies -- the gdk-pixbuf fallback animates nothing else
/// (usually no WebP/AVIF/JXL loader at all), and a failed animated
/// decode would trade today's daemon still for a note. Every name
/// here must ALSO be one `paths.classify` calls `.media`, or the
/// entry never reaches the thumbnail producer in the first place --
/// which is why bare `.apng` is absent (an animated PNG in the wild
/// is named `.png`, and no extension can promise a PNG animates).
fn animatedPreviewName(name: []const u8) bool {
    if (std.ascii.endsWithIgnoreCase(name, ".gif")) return true;
    if (!image_decoder.glycinAvailable()) return false;
    const exts = [_][]const u8{ ".webp", ".avif", ".jxl" };
    for (exts) |ext| if (std.ascii.endsWithIgnoreCase(name, ext)) return true;
    return false;
}

/// True when the FOREGROUND preview of this entry would take the
/// animated original-bytes path. The preloader must skip exactly
/// these (a preloaded still cached under the same key would win the
/// cache lookup and the entry would never animate), so both callers
/// share this one predicate rather than restating its conditions.
/// `local` is false for an entry on a remote host, whose bounded,
/// disk-cached thumbnail contract the whole-original fetch would
/// break.
fn wouldAnimatePreview(name: []const u8, size: u64, local: bool) bool {
    return local and size > 0 and size <= PREVIEW_ANIM_CAP and animatedPreviewName(name);
}

test "animated preview policy: local gif under the cap only" {
    const t = std.testing;
    try t.expect(wouldAnimatePreview("clip.gif", 1024, true));
    try t.expect(wouldAnimatePreview("CLIP.GIF", PREVIEW_ANIM_CAP, true));
    try t.expect(!wouldAnimatePreview("clip.gif", PREVIEW_ANIM_CAP + 1, true));
    try t.expect(!wouldAnimatePreview("clip.gif", 0, true)); // unknown size
    try t.expect(!wouldAnimatePreview("photo.png", 1024, true));
    try t.expect(!wouldAnimatePreview("clip.mkv", 1024, true)); // video is out of scope
    // A remote entry keeps its bounded, disk-cached still: the
    // animated path pulls the whole original and is never cached, so
    // every re-selection would re-pull it over the link.
    try t.expect(!wouldAnimatePreview("clip.gif", 1024, false));
    // The glycin-gated set is environment-dependent; both outcomes
    // are legitimate, so only pin the coupling itself.
    try t.expectEqual(image_decoder.glycinAvailable(), wouldAnimatePreview("anim.webp", 1024, true));
    try t.expect(!animatedPreviewName("still.apng")); // never reaches .media
}

/// What one `read` reply means for an in-flight animated original
/// fetch. Pure so the loop's exit conditions are testable without a
/// daemon: `fetch_more` asks for the next chunk, `demote` gives up on
/// animating and falls back to the daemon's 512px still, `finish`
/// hands the buffer to the shared completion path (which reports a
/// failed read as a note like any other).
const AnimateStep = enum { fetch_more, demote, finish };

fn animateStep(ok: bool, eof: bool, size: u64, have: usize, last: usize) AnimateStep {
    if (!ok) return .finish;
    // The file outgrew the budget since it was statted, or read back
    // empty: both are exactly the over-cap case.
    if (size > PREVIEW_ANIM_CAP or have == 0) return .demote;
    if (eof) return .finish;
    // One daemon read caps at MAX_READ, so a non-eof reply means more
    // to pull -- unless the chunk grew nothing (or overran the stated
    // size), which would loop forever.
    if (have <= last or have >= size) return .demote;
    return .fetch_more;
}

test "animated preview chunk loop terminates" {
    const t = std.testing;
    const cap = PREVIEW_ANIM_CAP;
    // 6 MiB file: two full MAX_READ chunks, then the tail.
    try t.expectEqual(AnimateStep.fetch_more, animateStep(true, false, 6 << 20, 2 << 20, 0));
    try t.expectEqual(AnimateStep.fetch_more, animateStep(true, false, 6 << 20, 4 << 20, 2 << 20));
    try t.expectEqual(AnimateStep.finish, animateStep(true, true, 6 << 20, 6 << 20, 4 << 20));
    // Single-chunk file.
    try t.expectEqual(AnimateStep.finish, animateStep(true, true, 1024, 1024, 0));
    // Grew past the cap between the stat and the read.
    try t.expectEqual(AnimateStep.demote, animateStep(true, false, cap + 1, 2 << 20, 0));
    // A chunk that delivered nothing must not re-request forever.
    try t.expectEqual(AnimateStep.demote, animateStep(true, false, 6 << 20, 2 << 20, 2 << 20));
    try t.expectEqual(AnimateStep.demote, animateStep(true, false, 1024, 0, 0));
    // A reply that claims no eof yet already holds the whole file.
    try t.expectEqual(AnimateStep.demote, animateStep(true, false, 1024, 1024, 512));
    // A refused read goes to the shared failure path, not a demotion.
    try t.expectEqual(AnimateStep.finish, animateStep(false, false, 0, 0, 0));
}

/// Start (or serve from cache) the preview of one entry. A preload
/// only fills the cache; the foreground fetch also paints. `size` is
/// the entry's byte size (0 = unknown), which gates the animated
/// original-bytes path.
fn startPreview(
    self: *BrowserView,
    hc: *HostConn,
    path: []const u8,
    mtime_ms: i64,
    size: u64,
    is_dir: bool,
    preload: bool,
) void {
    var key_buf: [4700]u8 = undefined;
    const key = cacheKey(&key_buf, hc, path, mtime_ms) orelse return;
    if (self.preview_state.cacheFind(key)) |item| {
        if (item.complete()) {
            if (!preload) paintPreview(self, item);
            return;
        }
    }
    if (hc.state != .ready) {
        if (!preload) showPreviewNote(self, "host is not connected");
        return;
    }

    const name = std.fs.path.basename(path);
    var mime_buf: [256]u8 = undefined;
    const handler = previewers.resolve(
        userRules(self),
        name,
        guessMime(&mime_buf, name),
        is_dir,
    );
    if (handler.producer == .builtin and handler.producer.builtin == .metadata) {
        // Directories: the header block is the whole summary. Say so
        // rather than leaving an empty box.
        if (!preload) showPreviewNote(self, directorySummary(self, path));
        return;
    }

    // Animate only where it is cheap and correct: the default
    // thumbnail handler applies (a user previewer rule always wins),
    // this is the foreground fetch (preloads never decode
    // animations), and the entry itself qualifies -- local, sized,
    // and an animated format. A remote animation stays one click
    // away in the Viewer, where the user has asked for it.
    const animate = !preload and !is_dir and
        handler.producer == .builtin and handler.producer.builtin == .thumbnail and
        wouldAnimatePreview(name, size, hc.host == null);

    const pr = self.allocator.create(PreviewRead) catch return;
    pr.* = .{
        .req = self.nextReq(),
        .hc = hc,
        .path = self.allocator.dupe(u8, path) catch {
            self.allocator.destroy(pr);
            return;
        },
        .key = self.allocator.dupe(u8, key) catch {
            self.allocator.free(pr.path);
            self.allocator.destroy(pr);
            return;
        },
        .size = size,
        .mtime_ms = mtime_ms,
        .output = handler.output,
        .force_hex = handler.producer == .builtin and handler.producer.builtin == .hex,
        .cast_meta = handler.producer == .builtin and handler.producer.builtin == .cast,
        .animate = animate,
        .preload = preload,
        .generation = if (preload) 0 else self.preview_generation,
        .needs_transport = handler.producer == .host_command and handler.output == .image,
    };
    const slot = if (preload) &self.preview_state.preload_read else &self.preview_read;
    endRead(self, slot);
    slot.* = pr;
    if (!preload) c.gtk_label_set_text(self.preview_text, "loading...");

    switch (handler.producer) {
        .builtin => |b| switch (b) {
            .thumbnail => if (pr.animate) {
                // Original bytes instead of the 512px still; the
                // daemon caps one read at MAX_READ, so feedReadSlot
                // keeps pulling chunks until eof.
                pr.phase = .read_file;
                self.sendOp(hc, .{
                    .req = pr.req,
                    .op = "read",
                    .path = pr.path,
                    .off = @as(u64, 0),
                    .len = @as(u64, PREVIEW_ANIM_CAP),
                });
            } else switch (pdflocal.routeBefore(hc.host != null, name, hostPdfOf(hc), size)) {
                .host => self.sendOp(hc, .{ .req = pr.req, .op = "preview", .path = pr.path, .image_codecs = wireImageCodecs(hc), .wire_cache = hc.host != null }),
                .local => startLocalPreview(self, pr),
                .too_large => failPdfTooLarge(self, pr, size),
            },
            .head, .hex, .cast => {
                pr.phase = .read_file;
                self.sendOp(hc, .{
                    .req = pr.req,
                    .op = "read",
                    .path = pr.path,
                    .off = @as(u64, 0),
                    .len = PREVIEW_HEAD_CAP,
                });
            },
            .metadata => unreachable, // handled above
        },
        .host_command => |cmd| startHostPreviewer(self, pr, cmd, handler.output),
    }
}

/// Rewrite the preview generator's raw metadata (ffprobe `duration=…`
/// and `TAG:name=…` lines) into readable "Label: value" lines.
/// Unrecognized lines (pdfinfo output is already labelled) pass
/// through unchanged.
/// @return null when nothing was rewritten (caller keeps the raw
/// text) or on allocation failure.
fn prettifyGeneratorNote(allocator: std.mem.Allocator, raw: []const u8) ?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var rewrote = false;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0) continue;
        if (out.items.len > 0) out.append(allocator, '\n') catch return null;
        if (std.mem.startsWith(u8, line, "duration=")) {
            if (std.fmt.parseFloat(f64, line["duration=".len..])) |secs| {
                var msbuf: [24]u8 = undefined;
                var dbuf: [64]u8 = undefined;
                const ms = std.fmt.bufPrint(&msbuf, "{d}", .{
                    @as(u64, @intFromFloat(@max(secs, 0) * 1000.0)),
                }) catch "";
                out.appendSlice(allocator, "Duration: ") catch return null;
                out.appendSlice(allocator, colkeys.display("media.duration_ms", ms, false, false, &dbuf)) catch return null;
                rewrote = true;
                continue;
            } else |_| {}
        } else if (std.mem.startsWith(u8, line, "TAG:")) {
            const rest = line["TAG:".len..];
            if (std.mem.indexOfScalar(u8, rest, '=')) |eq| {
                if (eq > 0 and rest.len > eq + 1) {
                    for (rest[0..eq], 0..) |ch, i| {
                        const chr: u8 = if (ch == '_') ' ' else if (i == 0) std.ascii.toUpper(ch) else ch;
                        out.append(allocator, chr) catch return null;
                    }
                    out.appendSlice(allocator, ": ") catch return null;
                    out.appendSlice(allocator, rest[eq + 1 ..]) catch return null;
                    rewrote = true;
                    continue;
                }
            }
        }
        out.appendSlice(allocator, line) catch return null;
    }
    if (!rewrote) return null;
    return allocator.dupe(u8, out.items) catch null;
}

test "prettifyGeneratorNote formats ffprobe output and keeps pdfinfo" {
    const t = std.testing;
    const pretty = prettifyGeneratorNote(t.allocator, "duration=1440.410000\nTAG:title=My Video\nTAG:album_artist=Someone\n").?;
    defer t.allocator.free(pretty);
    try t.expectEqualStrings("Duration: 24:00\nTitle: My Video\nAlbum artist: Someone", pretty);
    // pdfinfo output is already labelled: nothing rewritten, keep raw.
    try t.expect(prettifyGeneratorNote(t.allocator, "Pages: 3\nProducer: LibreOffice\n") == null);
}

/// An honest one-line summary for a directory: the metadata header
/// plus the item count when this view already has the listing (an
/// unexpanded directory is not worth a recursive scan).
fn directorySummary(self: *BrowserView, path: []const u8) []const u8 {
    const tab = self.currentTab() orelse return "Directory";
    const dir = if (std.mem.eql(u8, tab.root.path, path))
        tab.root
    else
        tab.subdirByPath(path) orelse return "Directory (open it to list its contents)";
    if (!dir.loaded) return "Directory (listing...)";
    var buf: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "Directory - {d} items", .{dir.entries.items.len}) catch "Directory";
    return previewNoteScratch(self, text);
}

/// Copy a transient note into the view's scratch so callers can hand
/// out a slice that outlives their own stack frame.
fn previewNoteScratch(self: *BrowserView, text: []const u8) []const u8 {
    const n = @min(text.len, self.note_scratch.len);
    @memcpy(self.note_scratch[0..n], text[0..n]);
    return self.note_scratch[0..n];
}

/// Run a user previewer on the file's host. `panelize` is the
/// daemon's existing "run this command there" job; the wrapper
/// prints the scratch path it produced, which comes back as the
/// job's one match and is then read and unlinked.
fn startHostPreviewer(self: *BrowserView, pr: *PreviewRead, cmd: []const u8, output: previewers.Output) void {
    self.preview_state.temp_seq +%= 1;
    var nonce: [8]u8 = undefined;
    if (c.getentropy(&nonce, nonce.len) != 0)
        std.mem.writeInt(u64, &nonce, self.preview_state.temp_seq, .little);
    var temp_buf: [96]u8 = undefined;
    const temp = std.fmt.bufPrint(&temp_buf, "/tmp/.sketerm-preview-{x}{s}", .{
        std.mem.readInt(u64, &nonce, .little),
        if (output == .image) ".png" else ".txt",
    }) catch return failRead(self, pr, "cannot name a scratch file");
    pr.temp = self.allocator.dupe(u8, temp) catch return failRead(self, pr, "out of memory");
    const script = previewers.hostScript(self.allocator, cmd, pr.path, temp, output) orelse
        return failRead(self, pr, "previewer command is unusable");
    defer self.allocator.free(script);
    const dir = std.fs.path.dirname(pr.path) orelse "/";
    self.sendOp(pr.hc, .{
        .req = pr.req,
        .op = "panelize",
        .path = dir,
        .to = pr.temp,
        .pattern = script,
        .delete_destination = true,
    });
}

/// Feed preview-fetch frames; true when consumed.
pub fn feedPreview(self: *BrowserView, hc: *HostConn, ftype: wire.FrameType, payload: []const u8) bool {
    if (feedReadSlot(self, &self.preview_read, hc, ftype, payload)) return true;
    return feedReadSlot(self, &self.preview_state.preload_read, hc, ftype, payload);
}

fn feedReadSlot(
    self: *BrowserView,
    slot: *?*PreviewRead,
    hc: *HostConn,
    ftype: wire.FrameType,
    payload: []const u8,
) bool {
    const pr = slot.* orelse return false;
    if (pr.wire() != hc) return false;
    switch (ftype) {
        .fs_data => {
            if (payload.len < 12) return false;
            if (std.mem.readInt(u32, payload[0..4], .little) != pr.req) return false;
            const byte_cap: usize = if (pr.animate) PREVIEW_ANIM_CAP else PREVIEW_IMAGE_CAP;
            if (pr.buf.items.len < byte_cap)
                pr.buf.appendSlice(self.allocator, payload[12..]) catch {};
            return true;
        },
        .fs_reply => {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const rep = rawname.read(WireReply, arena.allocator(), payload) catch return false;
            if (rep.req != pr.req) return false;
            switch (pr.phase) {
                .job_start => {
                    if (!rep.ok or rep.job == 0) {
                        failRead(self, pr, if (rep.@"error".len > 0) rep.@"error" else "preview unavailable");
                        endSlot(self, slot);
                    } else {
                        pr.job = rep.job;
                        pr.phase = .job_wait;
                    }
                    return true;
                },
                .read_file => {
                    if (pr.animate) switch (animateStep(rep.ok, rep.eof, rep.size, pr.buf.items.len, pr.last_len)) {
                        .fetch_more => {
                            pr.last_len = pr.buf.items.len;
                            pr.req = self.nextReq();
                            self.sendOp(pr.wire(), .{
                                .req = pr.req,
                                .op = "read",
                                .path = pr.path,
                                .off = @as(u64, pr.buf.items.len),
                                .len = @as(u64, PREVIEW_ANIM_CAP - pr.buf.items.len),
                            });
                            return true;
                        },
                        .demote => {
                            restartAsThumbnail(self, pr);
                            return true;
                        },
                        .finish => {},
                    };
                    if (!rep.ok) {
                        // The daemon answers with the errno TAG, so an
                        // unreadable file used to preview as the word
                        // "ACCES".
                        failRead(self, pr, errorPhrase(rep.@"error"));
                    } else if (pr.buf.items.len == 0 and pr.output == .image) {
                        failRead(self, pr, "the preview is empty");
                    } else if (pr.output == .image and !pr.animate and (!rep.eof or rep.size > PREVIEW_IMAGE_CAP)) {
                        failRead(self, pr, "preview output exceeds the 2 MiB transfer limit");
                    } else {
                        deliverRead(self, pr);
                    }
                    endSlot(self, slot);
                    return true;
                },
                .fetch_source => {
                    if (!rep.ok) {
                        failRead(self, pr, errorPhrase(rep.@"error"));
                    } else if (!rep.eof or rep.size > pdflocal.LOCAL_RENDER_MAX_BYTES or pr.buf.items.len != rep.size) {
                        // Grown past the cap since it was listed.
                        failPdfTooLarge(self, pr, @max(rep.size, pr.buf.items.len));
                        return true;
                    } else if (pdflocal.stage(pr.staged, pr.buf.items)) |_| {
                        pr.buf.clearRetainingCapacity();
                        renderStagedPreview(self, pr);
                        return true;
                    } else |_| {
                        failRead(self, pr, "cannot stage the PDF to preview it on this computer");
                    }
                    endSlot(self, slot);
                    return true;
                },
                .job_wait, .local_wait => return false,
            }
        },
        .fs_job => {
            if (pr.phase != .job_wait) return false;
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const ev = rawname.read(WireJobEv, arena.allocator(), payload) catch return false;
            if (ev.job != pr.job) return false;
            if (std.mem.eql(u8, ev.ev, "match")) {
                // A host previewer names its scratch file; the wrapper
                // prints exactly one path. Image previewers are exempt:
                // transport authorization is keyed to the registered
                // %o temp, and a multi-statement command's stray
                // stdout must not repoint the read at an unowned path.
                if (!pr.needs_transport and pr.temp.len > 0 and ev.path.len > 0 and !std.mem.eql(u8, pr.temp, ev.path)) {
                    const replacement = self.allocator.dupe(u8, ev.path) catch {
                        failRead(self, pr, "out of memory while receiving the preview path");
                        endSlot(self, slot);
                        return true;
                    };
                    self.allocator.free(pr.temp);
                    pr.temp = replacement;
                }
                return true;
            }
            if (std.mem.eql(u8, ev.ev, "done")) {
                // The generator's own metadata (ffprobe/pdfinfo output)
                // is worth showing next to its image — formatted, not
                // as the raw key=value dump.
                if (ev.text.len > 0 and pr.note.len == 0)
                    pr.note = prettifyGeneratorNote(self.allocator, ev.text) orelse
                        (self.allocator.dupe(u8, ev.text) catch &.{});
                // Transport-authorized image previews may only consume
                // the registered %o temp (see the match arm).
                const asset = if (ev.path.len > 0 and !pr.needs_transport) ev.path else pr.temp;
                if (asset.len == 0) {
                    if (pr.note.len > 0) deliverRead(self, pr) else failRead(self, pr, "the previewer produced no output");
                    endSlot(self, slot);
                    return true;
                }
                if (!pr.needs_transport and ev.path.len > 0 and !std.mem.eql(u8, pr.temp, ev.path)) {
                    const replacement = self.allocator.dupe(u8, ev.path) catch {
                        failRead(self, pr, "out of memory while receiving the preview path");
                        endSlot(self, slot);
                        return true;
                    };
                    if (pr.temp.len > 0) {
                        if (!pr.keep) self.sendOp(pr.wire(), .{ .req = @as(u32, 0), .op = "unlink", .path = pr.temp });
                        self.allocator.free(pr.temp);
                    }
                    pr.temp = replacement;
                    pr.keep = ev.keep;
                }
                if (pr.needs_transport) {
                    pr.needs_transport = false;
                    pr.phase = .job_start;
                    pr.req = self.nextReq();
                    self.sendOp(pr.wire(), .{
                        .req = pr.req,
                        .op = "preview_transport",
                        .path = asset,
                        .image_codecs = wireImageCodecs(pr.wire()),
                        .delete_source = true,
                    });
                    self.allocator.free(pr.temp);
                    pr.temp = &.{};
                    return true;
                }
                pr.phase = .read_file;
                pr.req = self.nextReq();
                pr.buf.clearRetainingCapacity();
                self.sendOp(pr.wire(), .{
                    .req = pr.req,
                    .op = "read",
                    .path = asset,
                    .off = @as(u64, 0),
                    .len = @as(u64, if (pr.output == .image) PREVIEW_IMAGE_CAP else PREVIEW_TEXT_CAP),
                });
                return true;
            }
            if (std.mem.eql(u8, ev.ev, "error") or std.mem.eql(u8, ev.ev, "canceled")) {
                // A host without the PDF generator: render it here.
                const route = if (pr.via == null and std.mem.eql(u8, ev.ev, "error"))
                    pdflocal.routeAfterFailure(pr.hc.host != null, std.fs.path.basename(pr.path), ev.kind, pr.size)
                else
                    null;
                if (route) |r| switch (r) {
                    .local => {
                        pr.job = 0;
                        startLocalPreview(self, pr);
                        return true;
                    },
                    .too_large => {
                        failPdfTooLarge(self, pr, pr.size);
                        return true;
                    },
                    .host => {},
                };
                if (pr.via != null and std.mem.eql(u8, ev.kind, fsjob.NO_GENERATOR_KIND)) {
                    var buf: [320]u8 = undefined;
                    failRead(self, pr, pdflocal.neitherMessage(&buf, pr.hc.label()));
                } else failRead(self, pr, if (ev.message.len > 0) ev.message else "preview unavailable");
                endSlot(self, slot);
            }
            return true;
        },
        else => return false,
    }
}

/// The slot `pr` occupies.
fn readSlot(self: *BrowserView, pr: *PreviewRead) *?*PreviewRead {
    return if (pr.preload) &self.preview_state.preload_read else &self.preview_read;
}

/// Show and cache `message` for `pr`, then release its slot.
fn failSlot(self: *BrowserView, pr: *PreviewRead, message: []const u8) void {
    failRead(self, pr, message);
    endSlot(self, readSlot(self, pr));
}

/// A PDF its host cannot render is over the size fetched to render here.
fn failPdfTooLarge(self: *BrowserView, pr: *PreviewRead, size: u64) void {
    var buf: [320]u8 = undefined;
    failSlot(self, pr, pdflocal.tooLargeMessage(&buf, pr.hc.label(), size));
}

/// Render the preview of a PDF its host cannot render on the local
/// daemon: from the staged copy when there is one, else fetch it first.
fn startLocalPreview(self: *BrowserView, pr: *PreviewRead) void {
    var buf: [4096]u8 = undefined;
    const staged = stagedPdfPath(&buf, pr.hc, pr.path, pr.size, pr.mtime_ms) orelse
        return failSlot(self, pr, "cannot name a local copy of the PDF");
    pr.staged = self.allocator.dupe(u8, staged) catch return failSlot(self, pr, "out of memory");
    if (pdflocal.isStaged(pr.staged, pr.size)) return renderStagedPreview(self, pr);
    // One read carries the whole PDF (pdflocal's cap is one MAX_READ).
    pr.phase = .fetch_source;
    pr.req = self.nextReq();
    pr.buf.clearRetainingCapacity();
    self.sendOp(pr.hc, .{ .req = pr.req, .op = "read", .path = pr.path, .off = @as(u64, 0), .len = pdflocal.LOCAL_RENDER_MAX_BYTES });
}

fn renderStagedPreview(self: *BrowserView, pr: *PreviewRead) void {
    pr.via = localDaemon(self) orelse
        return failSlot(self, pr, "the local daemon is unreachable, so the PDF cannot be previewed on this computer");
    if (pr.via.?.state != .ready) {
        pr.phase = .local_wait;
        return;
    }
    sendLocalPreview(self, pr);
}

fn sendLocalPreview(self: *BrowserView, pr: *PreviewRead) void {
    pr.phase = .job_start;
    pr.req = self.nextReq();
    self.sendOp(pr.via.?, .{ .req = pr.req, .op = "preview", .path = pr.staged, .image_codecs = "png", .wire_cache = false });
}

/// Demote an in-flight animated original fetch to the ordinary
/// daemon-rendered still (the "preview" job), reusing the same
/// PreviewRead so the pipeline keeps exactly one foreground slot.
fn restartAsThumbnail(self: *BrowserView, pr: *PreviewRead) void {
    pr.animate = false;
    pr.last_len = 0;
    pr.phase = .job_start;
    pr.req = self.nextReq();
    pr.buf.clearRetainingCapacity();
    self.sendOp(pr.wire(), .{
        .req = pr.req,
        .op = "preview",
        .path = pr.path,
        .image_codecs = wireImageCodecs(pr.wire()),
        .wire_cache = pr.wire().host != null,
    });
}

/// Release a finished read (its scratch file is already accounted
/// for) and let the preloader take the freed slot.
fn endSlot(self: *BrowserView, slot: *?*PreviewRead) void {
    endRead(self, slot);
    self.pumpPreload();
}

/// Cache and show an honest failure so the same entry is not retried
/// on every arrow key.
fn failRead(self: *BrowserView, pr: *PreviewRead, message: []const u8) void {
    const key = self.allocator.dupe(u8, pr.key) catch return;
    const note = self.allocator.dupe(u8, message) catch {
        self.allocator.free(key);
        return;
    };
    const stored = self.preview_state.cachePut(self.allocator, .{
        .key = key,
        .note = note,
        .failed = true,
    }) orelse return;
    if (!pr.preload and pr.generation == self.preview_generation) paintPreview(self, stored);
}

/// The bytes arrived: text is rendered here, an image goes to the
/// worker so no decode ever runs in the fd callback.
fn deliverRead(self: *BrowserView, pr: *PreviewRead) void {
    if (pr.animate and pr.buf.items.len > 0) {
        // Animated originals go straight to the worker and their
        // frames are NEVER cached: one animation can outweigh the
        // whole 12-entry texture cache by an order of magnitude, so
        // arrowing back re-fetches instead (see PREVIEW_CACHE_CAP).
        self.queuePreviewDecode(pr);
        return;
    }
    const key = self.allocator.dupe(u8, pr.key) catch return;
    const note: ?[]u8 = if (pr.note.len > 0) (self.allocator.dupe(u8, pr.note) catch null) else null;
    if (pr.output == .image and pr.buf.items.len > 0) {
        // The generator's metadata is ready now; the image follows
        // from the worker and merges into this same entry.
        _ = self.preview_state.cachePut(self.allocator, .{ .key = key, .note = note });
        self.queuePreviewDecode(pr);
        return;
    }
    // A cast renders its header as metadata; bytes that turn out not
    // to be an asciicast after all fall back to the plain renderer.
    const rendered: RenderedText = blk: {
        if (pr.cast_meta) {
            if (previewers.renderCastMeta(self.allocator, pr.buf.items)) |meta|
                break :blk .{ .text = meta, .hex = false };
        }
        break :blk renderText(self.allocator, pr.buf.items, pr.force_hex) orelse {
            self.allocator.free(key);
            if (note) |n| self.allocator.free(n);
            return;
        };
    };
    const stored = self.preview_state.cachePut(self.allocator, .{
        .key = key,
        .text = rendered.text,
        .note = note,
        .hex = rendered.hex,
    }) orelse return;
    if (!pr.preload and pr.generation == self.preview_generation) paintPreview(self, stored);
}

/// Text preview bytes as the user should see them: as text when they
/// read as text (UTF-16 included), as a bounded hex dump otherwise.
/// This is what makes hex the fallback for any type without a handler.
const RenderedText = struct { text: []u8, hex: bool };

fn renderText(allocator: std.mem.Allocator, bytes: []const u8, force_hex: bool) ?RenderedText {
    if (bytes.len == 0) {
        const empty = allocator.dupe(u8, "(empty file)") catch return null;
        return .{ .text = empty, .hex = false };
    }
    // The read may be a head, so a split unit at the end is not an error.
    const enc = if (force_hex) textenc.Detected{} else textenc.detect(bytes, false);
    const wide: ?[]u8 = if (enc.encoding == .utf8)
        null
    else
        textenc.decodeAlloc(allocator, bytes, enc.encoding, true) catch null;
    defer if (wide) |w| allocator.free(w);
    if (wide != null or (!force_hex and !hexdump.looksBinary(bytes))) {
        const src = wide orelse bytes;
        const n = @min(src.len, PREVIEW_TEXT_CAP);
        var z: [PREVIEW_TEXT_CAP + 1:0]u8 = undefined;
        @memcpy(z[0..n], src[0..n]);
        z[n] = 0;
        const valid = c.g_utf8_make_valid(&z, @intCast(n));
        defer c.g_free(valid);
        const text = allocator.dupe(u8, std.mem.span(@as([*:0]const u8, @ptrCast(valid)))) catch return null;
        return .{ .text = text, .hex = false };
    }
    const n = @min(bytes.len, hexdump.DEFAULT_CAP);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    hexdump.write(&out.writer, bytes[0..n], 0) catch return null;
    const text = out.toOwnedSlice() catch return null;
    return .{ .text = text, .hex = true };
}

/// Hand image bytes to the worker thread for decode + scale.
pub fn queuePreviewDecode(self: *BrowserView, pr: *PreviewRead) void {
    const tc = self.ensureThumbWorker() orelse return;
    const a = std.heap.c_allocator;
    const path = a.dupe(u8, pr.path) catch return;
    // The worker appends "\x00<mtime>" to cache_key; the read's key
    // already carries the mtime, so this one stays identity-only and
    // the result key matches what the cache is looked up with.
    const key = a.dupe(u8, pr.key) catch {
        a.free(path);
        return;
    };
    const data = a.dupe(u8, pr.buf.items) catch {
        a.free(path);
        a.free(key);
        return;
    };
    tc.lock();
    defer tc.unlock();
    tc.queue.append(a, .{
        .path = path,
        .cache_key = key,
        .mtime_ms = 0,
        .data = data,
        .kind = .preview,
        .animate = pr.animate,
        .preview_generation = if (pr.preload) 0 else pr.generation,
    }) catch {
        a.free(path);
        a.free(key);
        a.free(data);
        return;
    };
    _ = c.pthread_cond_signal(&tc.cond);
}

/// Worker handback for a preview decode: cache the texture, paint it
/// when it still belongs to the entry on screen.
fn storePreviewImage(self: *BrowserView, res: *ThumbResult) void {
    if (res.animation) |*anim| {
        // Animated: paint-only, never cached (the frames dwarf a
        // cache entry). A stale generation means the user has moved
        // on; the frames die in the handback's defer.
        if (res.preview_generation == 0 or res.preview_generation != self.preview_generation)
            return;
        // The sidebar always loops: it is an ambient preview, and the
        // file's own finite play count would leave a frozen last frame
        // with no transport bar to restart it (that is the Viewer's
        // job). Overridden on the Decoded, BEFORE setDecoded copies it
        // into the session -- not on the session afterwards, where it
        // would depend on the order setDecoded happens to assign in.
        anim.plays = 0;
        self.preview_image.setDecoded(self.allocator, anim) catch {
            showPanelPic(self, false);
            showPreviewNote(self, "(cannot decode preview image)");
            return;
        };
        setStageHeight(self, self.preview_image.currentTexture());
        showPanelPic(self, true);
        c.gtk_label_set_text(self.preview_text, "");
        return;
    }
    // The worker's key is "<identity>\x00<mtime>" with mtime 0 for
    // previews; strip that suffix back to the read's cache key.
    const key_end = std.mem.lastIndexOfScalar(u8, res.key, 0) orelse res.key.len;
    const key = res.key[0..key_end];
    const texture = resultTexture(res);
    // deliverRead already parked the generator's metadata under this
    // key; merge the image into it rather than replacing the note.
    const stored = if (self.preview_state.cacheFind(key)) |existing| blk: {
        if (existing.texture) |old| c.g_object_unref(@ptrCast(old));
        existing.texture = texture;
        break :blk existing;
    } else blk: {
        const owned = self.allocator.dupe(u8, key) catch {
            if (texture) |t| c.g_object_unref(@ptrCast(t));
            return;
        };
        break :blk self.preview_state.cachePut(self.allocator, .{
            .key = owned,
            .texture = texture,
        }) orelse return;
    };
    if (stored.texture == null) {
        stored.failed = true;
        if (stored.note == null)
            stored.note = self.allocator.dupe(u8, "(cannot decode preview image)") catch null;
    }
    if (res.preview_generation != 0 and res.preview_generation == self.preview_generation)
        paintPreview(self, stored);
}

/// Paint one finished preview into the side panel and, when it is
/// open, the Quick Look overlay.
fn paintPreview(self: *BrowserView, item: *const CacheItem) void {
    const body: []const u8 = item.text orelse (item.note orelse "");
    // Large enough for either shape of text preview: the UTF-8 head
    // or a full hex dump of the same head.
    var z: [@max(PREVIEW_TEXT_CAP, hexdump.renderedSize(hexdump.DEFAULT_CAP)) + 1:0]u8 = undefined;
    const n = @min(body.len, z.len - 1);
    @memcpy(z[0..n], body[0..n]);
    z[n] = 0;
    self.preview_image.setTexture(self.allocator, item.texture);
    setStageHeight(self, item.texture);
    showPanelPic(self, item.texture != null);
    // A hex dump's columns only survive unwrapped (and scroll
    // sideways in their own card); prose still wraps into the panel.
    c.gtk_label_set_wrap(self.preview_text, @intFromBool(!item.hex));
    c.gtk_scrolled_window_set_policy(
        @ptrCast(@alignCast(self.preview_text_scroll)),
        if (item.hex) c.GTK_POLICY_AUTOMATIC else c.GTK_POLICY_NEVER,
        c.GTK_POLICY_NEVER,
    );
    c.gtk_label_set_text(self.preview_text, &z);
}

/// A note with no content behind it (directory summary, disconnected
/// host): honest text in place of a blank box.
fn showPreviewNote(self: *BrowserView, note: []const u8) void {
    var z: [512:0]u8 = undefined;
    const n = @min(note.len, z.len - 1);
    @memcpy(z[0..n], note[0..n]);
    z[n] = 0;
    c.gtk_label_set_text(self.preview_text, &z);
}

pub fn onPreviewToggled(btn: *c.GtkToggleButton, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(BrowserView, user);
    self.preview_on = c.gtk_toggle_button_get_active(btn) != 0;
    c.gtk_widget_set_visible(self.preview_box, @intFromBool(self.preview_on));
    if (self.preview_on) {
        // GtkPaned forgets a position set while the end child was
        // hidden; re-assert the persisted panel width on every show.
        const total = c.gtk_widget_get_width(self.info_paned);
        if (total > 0)
            c.gtk_paned_set_position(@ptrCast(@alignCast(self.info_paned)), @max(total - self.preview_px, 100));
        self.updatePreview();
    } else {
        self.abandonPreviewRead();
        self.clearPreloadQueue();
        // A hidden panel must not keep an animation ticking into a
        // widget nobody can see; re-showing rebuilds via updatePreview.
        self.clearPreviewContent();
    }
}

// ── preloading ──────────────────────────────────────────────────

/// True when this entry's preview is already finished and warm.
fn previewCached(self: *BrowserView, key: []const u8) bool {
    const item = self.preview_state.cacheFind(key) orelse return false;
    return item.complete();
}

pub fn clearPreloadQueue(self: *BrowserView) void {
    self.abandonPreload();
    for (self.preview_state.preload_queue.items) |*it| it.deinit(self.allocator);
    self.preview_state.preload_queue.clearRetainingCapacity();
}

/// Queue the entries next to `current` so arrowing through them is
/// instant. Cancels the previous lookahead first, so navigation
/// never leaves a growing tail of remote work behind it.
pub fn schedulePreload(self: *BrowserView, tab: *BTab, current: []const u8) void {
    self.clearPreloadQueue();
    if (!self.preview_on) return;
    const list = NavList.of(tab);
    const at = list.indexOf(current) orelse return;
    var offset: isize = -@as(isize, PRELOAD_BEHIND);
    var buf: [4096]u8 = undefined;
    var key_buf: [4700]u8 = undefined;
    while (offset <= @as(isize, PRELOAD_AHEAD)) : (offset += 1) {
        if (offset == 0) continue;
        const idx = @as(isize, @intCast(at)) + offset;
        if (idx < 0) continue;
        const path = list.at(@intCast(idx), &buf) orelse continue;
        const entry = entryForPath(tab, path) orelse continue;
        if (entry.tdir) continue;
        // Neighbours that would ANIMATE are deliberately not warmed:
        // the animated path bypasses the cache, and a preloaded still
        // parked under the same key would shadow the animation on
        // every later selection. Decoding whole animations for
        // entries the user may never select is also exactly the
        // wasteful lookahead the bounded preloader exists to avoid.
        if (wouldAnimatePreview(std.fs.path.basename(path), entry.size, tab.hc.host == null)) continue;
        const key = cacheKey(&key_buf, tab.hc, path, entry.mtime_ms) orelse continue;
        if (previewCached(self, key)) continue;
        if (self.preview_state.preload_queue.items.len >= PRELOAD_QUEUE_CAP) break;
        const owned_path = self.allocator.dupe(u8, path) catch continue;
        const owned_key = self.allocator.dupe(u8, key) catch {
            self.allocator.free(owned_path);
            continue;
        };
        self.preview_state.preload_queue.append(self.allocator, .{
            .hc = tab.hc,
            .path = owned_path,
            .key = owned_key,
            .mtime_ms = entry.mtime_ms,
            .size = entry.size,
        }) catch {
            self.allocator.free(owned_path);
            self.allocator.free(owned_key);
        };
    }
    self.pumpPreload();
}

/// Start the next queued neighbour. Exactly one preload runs, and
/// never while the visible entry is still loading.
pub fn pumpPreload(self: *BrowserView) void {
    if (self.preview_read != null or self.preview_state.preload_read != null) return;
    while (self.preview_state.preload_queue.items.len > 0) {
        var item = self.preview_state.preload_queue.orderedRemove(0);
        defer item.deinit(self.allocator);
        if (item.hc.state != .ready) continue;
        if (previewCached(self, item.key)) continue;
        startPreview(self, item.hc, item.path, item.mtime_ms, item.size, false, true);
        if (self.preview_state.preload_read != null) return;
    }
}

/// The order the preloader warms neighbours in: the current
/// multi-selection when there is one (the user picked those on
/// purpose), otherwise the tab's visible listing.
const NavList = struct {
    tab: *BTab,
    selection: bool,

    fn of(tab: *BTab) NavList {
        return .{ .tab = tab, .selection = tab.selected.items.len > 1 };
    }

    fn visible(tab: *BTab, e: Entry) bool {
        return tab.show_hidden or e.name.len == 0 or e.name[0] != '.';
    }

    fn at(self: NavList, index: usize, buf: []u8) ?[]const u8 {
        if (self.selection) {
            if (index >= self.tab.selected.items.len) return null;
            return self.tab.selected.items[index];
        }
        var n: usize = 0;
        for (self.tab.root.entries.items) |e| {
            if (!visible(self.tab, e)) continue;
            if (n == index) return self.tab.root.fullPath(e, buf);
            n += 1;
        }
        return null;
    }

    fn indexOf(self: NavList, path: []const u8) ?usize {
        var buf: [4096]u8 = undefined;
        var i: usize = 0;
        while (self.at(i, &buf)) |p| : (i += 1) {
            if (std.mem.eql(u8, p, path)) return i;
        }
        return null;
    }

    fn count(self: NavList) usize {
        if (self.selection) return self.tab.selected.items.len;
        var total: usize = 0;
        for (self.tab.root.entries.items) |e| if (visible(self.tab, e)) {
            total += 1;
        };
        return total;
    }
};

// ── Quick Look (hosted shared Viewer) ───────────────────────────

/// Space on a focused entry. @return true when the toggle handled the
/// key (opened or closed a viewer), false when there is nothing to
/// show and the key belongs to type-ahead.
pub fn quickLookToggle(self: *BrowserView) bool {
    if (self.preview_state.quick_look != null) {
        self.quickLookClose();
        return true;
    }
    const tab = self.currentTab() orelse return false;
    const path = if (@import("colview.zig").focusedItem(tab)) |focused|
        if (focused.data.kind == .entry) focused.data.path else return false
    else if (tab.selected.items.len > 0)
        tab.selected.items[tab.selected.items.len - 1]
    else
        return false;
    return self.quickLookOpen(path);
}

/// Every rendered non-directory entry belongs in the quick-look batch:
/// the Viewer displays anything (image, cast, text, hexdump).
fn anyEntryName(_: []const u8) bool {
    return true;
}

/// Open the shared ViewerWindow in quick-look mode on `path`, batched
/// with the tab's rendered listing in display order.
pub fn quickLookOpen(self: *BrowserView, path: []const u8) bool {
    const tab = self.currentTab() orelse return false;
    const allocator = self.allocator;
    var walk: open_mod.SpecWalk = .{};
    open_mod.collectListingSpecs(self, tab, path, &anyEntryName, &walk);
    if (!walk.found_current) {
        const owned = paths_mod.formatSpecAlloc(allocator, tab.hc.host, path) catch {
            walk.deinit(allocator);
            return false;
        };
        walk.initial = walk.specs.items.len;
        walk.specs.append(allocator, owned) catch {
            allocator.free(owned);
            walk.deinit(allocator);
            return false;
        };
    }
    const initial = walk.initial;
    const specs = walk.specs.toOwnedSlice(allocator) catch {
        walk.deinit(allocator);
        return false;
    };
    // The ViewerWindow owns the batch from here (freed at finalize).
    var batch = viewer_model.Batch{
        .allocator = allocator,
        .specs = specs,
        .initial_index = initial,
    };
    const root: ?*c.GtkWindow = if (c.gtk_widget_get_root(self.root_box)) |r|
        @ptrCast(@alignCast(r))
    else
        null;
    const app = if (root) |r| c.gtk_window_get_application(r) else null;
    _ = &root;
    // Deliberately NOT transient for the browser window: GTK's window
    // controls hide the maximize (and minimize) button on a transient
    // toplevel, and a preview that cannot be maximized is the first
    // thing anyone reaching for a bigger look at a file runs into.
    const viewer = viewer_ui.ViewerWindow.open(allocator, app, batch, .{
        .close_on_space = true,
        .show_in_files_action = false,
        .on_activate = &onQuickLookActivate,
        .activate_ctx = @ptrCast(self),
    }) catch {
        batch.deinit();
        return false;
    };
    self.preview_state.quick_look = viewer;
    // Plain connect, no destroy-notify and no disconnect: the window
    // is ALWAYS destroyed before the view frees (Space toggle, tab
    // switch and BrowserView.deinit each close it first), so this
    // closure -- and the raw view pointer it carries -- cannot
    // outlive the view. See State.quick_look.
    _ = c.g_signal_connect_data(viewer.window, "destroy", @ptrCast(&onQuickLookDestroyed), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
    return true;
}

/// Close the quick-look viewer; its destroy handler clears the
/// tracking pointer (Space/Enter/WM closes land there too).
pub fn quickLookClose(self: *BrowserView) void {
    const viewer = self.preview_state.quick_look orelse return;
    // Go through close-request so the viewer stops video before GTK
    // disposes the picture (destroy fires too late for that).
    c.gtk_window_close(@ptrCast(@alignCast(viewer.window)));
}

fn onQuickLookDestroyed(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(BrowserView, user);
    self.preview_state.quick_look = null;
}

/// Enter inside the quick-look viewer: open the entry the way a
/// double-click activation does, then close the viewer. The spec's
/// memory dies with the window, so the path is copied out first.
fn onQuickLookActivate(user: ?*anyopaque, spec: []const u8) void {
    const self = cast.userData(BrowserView, user);
    const resource = viewer_model.Resource.parse(spec);
    var buf: [4096]u8 = undefined;
    if (resource.path.len >= buf.len) return;
    @memcpy(buf[0..resource.path.len], resource.path);
    const path = buf[0..resource.path.len];
    // Tab switches close the viewer, so the current tab is still the
    // one the batch was built from (same host).
    const tab = self.currentTab() orelse return;
    self.quickLookClose();
    render_mod.activatePath(tab, path, false);
}

test "remote-thumb cache header round-trips and rejects foreign bytes" {
    const t = std.testing;
    var hdr: [REMOTE_THUMB_HDR]u8 = undefined;
    packRemoteThumbHeader(&hdr, 1721990000123);
    try t.expectEqual(@as(?i64, 1721990000123), remoteThumbHeaderMtime(&hdr));
    packRemoteThumbHeader(&hdr, -1);
    try t.expectEqual(@as(?i64, -1), remoteThumbHeaderMtime(&hdr));
    // Too short, and a valid-length file that is not ours.
    try t.expectEqual(@as(?i64, null), remoteThumbHeaderMtime(hdr[0..11]));
    var png = [_]u8{ 0x89, 'P', 'N', 'G', 0, 0, 0, 0, 0, 0, 0, 0 };
    try t.expectEqual(@as(?i64, null), remoteThumbHeaderMtime(&png));
}

test "remote-thumb cache names are stable, hex, and identity-distinct" {
    const t = std.testing;
    const a1 = remoteThumbCacheName("box:/pics/cat.jpg");
    const a2 = remoteThumbCacheName("box:/pics/cat.jpg");
    const b = remoteThumbCacheName("otherbox:/pics/cat.jpg");
    try t.expect(std.mem.eql(u8, &a1, &a2));
    try t.expect(!std.mem.eql(u8, &a1, &b));
    try t.expect(std.mem.endsWith(u8, &a1, ".thumb"));
    for (a1[0..32]) |ch| try t.expect(std.ascii.isHex(ch));
}

test "the silence deadline is measured from the last frame, not the start" {
    const t = std.testing;
    var rt = RemoteThumb{ .id = 1, .hc = undefined, .path = &.{}, .mtime_ms = 0, .last_ms = 1000 };
    try t.expect(!rt.silent(1000));
    try t.expect(!rt.silent(1000 + REMOTE_THUMB_SILENCE_MS - 1));
    try t.expect(rt.silent(1000 + REMOTE_THUMB_SILENCE_MS));
    // A frame that belongs to the fetch restarts the clock, so a slow
    // host-side generation is never killed mid-work.
    rt.last_ms = 1000 + REMOTE_THUMB_SILENCE_MS;
    try t.expect(!rt.silent(1000 + REMOTE_THUMB_SILENCE_MS));
    // Saturating subtraction: a clock that reads BEFORE last_ms (the
    // value was taken on a different sample) must not wrap into
    // "expired".
    rt.last_ms = 5_000_000;
    try t.expect(!rt.silent(1000));
}

test "a silent remote thumbnail is abandoned and the queue moves on" {
    const t = std.testing;
    const a = t.allocator;
    const HC = @import("types.zig").HostConn;

    // Only the fields this path touches are initialized; everything
    // else on the view is widget state it never reads.
    const self = try a.create(BrowserView);
    defer a.destroy(self);
    self.allocator = a;
    self.thumb_failed = std.StringHashMap(void).init(a);
    self.remote_thumbs = .empty;
    self.remote_thumb_queue = .empty;
    self.remote_thumb_watch = 0;
    defer {
        var it = self.thumb_failed.iterator();
        while (it.next()) |kv| a.free(kv.key_ptr.*);
        self.thumb_failed.deinit();
        self.remote_thumbs.deinit(a);
        self.remote_thumb_queue.deinit(a);
    }

    var hc = HC{ .view = self, .host = null, .state = .dead };

    const stuck = try a.create(RemoteThumb);
    stuck.* = .{ .id = 7, .hc = &hc, .path = try a.dupe(u8, "/pics/wedged.png"), .mtime_ms = 42, .last_ms = 0 };
    try self.remote_thumbs.append(a, stuck);
    // A second request queued behind it: before the deadline existed,
    // this could never start, because the one slot was never freed.
    const waiting = try a.create(RemoteThumb);
    waiting.* = .{ .id = 8, .hc = &hc, .path = try a.dupe(u8, "/pics/next.png"), .mtime_ms = 43 };
    try self.remote_thumb_queue.append(a, waiting);

    // Not yet silent: nothing moves and the watch keeps running.
    stuck.last_ms = clock.nowMs();
    try t.expectEqual(@as(c.gboolean, 1), onRemoteThumbWatch(@ptrCast(self)));
    try t.expectEqual(@as(usize, 1), self.remote_thumbs.items.len);
    try t.expect(self.remote_thumbs.items[0] == stuck);

    // Past the deadline: the slot is released and the queue drains
    // (this host is dead, so the next entry is dropped rather than
    // sent -- what matters is that the pipeline is no longer wedged).
    stuck.last_ms = clock.nowMs() - REMOTE_THUMB_SILENCE_MS;
    try t.expectEqual(@as(c.gboolean, 0), onRemoteThumbWatch(@ptrCast(self)));
    try t.expectEqual(@as(usize, 0), self.remote_thumbs.items.len);
    try t.expectEqual(@as(usize, 0), self.remote_thumb_queue.items.len);
    // The abandoned entry is remembered as failed, so the row is not
    // re-queued on every render.
    try t.expectEqual(@as(usize, 1), self.thumb_failed.count());
    try t.expect(self.thumb_failed.contains("/pics/wedged.png\x0042"));
}
