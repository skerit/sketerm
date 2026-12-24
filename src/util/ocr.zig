//! OCR for app screenshots: libtesseract probed at runtime with
//! dlopen (the opuscodec.zig pattern), so text extraction works
//! wherever tesseract is installed without adding an ELF dependency.
//! Missing library or language data degrades to a described error,
//! never a build-time requirement.
//!
//! Gotcha: one TessBaseAPI is cached per process and re-inited only
//! when the language changes — Init3 reloads traineddata (~100 ms),
//! recognition itself is the cheap part, on ONE thread (`OneThread`).

const std = @import("std");
const c = @import("cbindings");
const platform = @import("platform.zig");

pub const Error = error{ Unavailable, InitFailed, RecognizeFailed, OutOfMemory };

pub const Word = struct {
    /// Allocated with the recognize() allocator.
    text: []u8,
    /// Box in the coordinate space of the image handed to recognize().
    x: u32,
    y: u32,
    w: u32,
    h: u32,
    /// Tesseract confidence 0..100.
    conf: f64,
};

pub const Result = struct {
    /// Full recognized text (tesseract's UTF-8 output, trailing
    /// whitespace trimmed). Allocated with the recognize() allocator.
    text: []u8,
    words: []Word,

    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        for (self.words) |w| allocator.free(w.text);
        allocator.free(self.words);
    }
};

pub const Options = struct {
    /// Tesseract language code(s), e.g. "eng" or "eng+deu".
    lang: []const u8 = "eng",
    /// Page segmentation mode: 6 = uniform text block (dialogs),
    /// 11 = sparse text (scattered UI labels), 3 = full auto.
    psm: i32 = 6,
    /// Source resolution hint; upscaled game pixels are fine at 96.
    ppi: i32 = 96,
    back: Back = .white,
};

/// What stands in for the transparent parts of a frame (see `toGray`).
/// Neither reads everything: over white, a small dark popover lost the
/// one dim line in it; over its average, a narrow titlebar lost its chip.
pub const Back = enum {
    white,
    /// The average colour of what the frame does show.
    average,
};

// DO NOT add a "dark image? invert it" pre-pass here. It is the obvious
// idea — tesseract is trained on dark text over a light page — and it
// MEASURABLY MAKES THINGS WORSE, because tesseract already detects and
// handles inverted text itself; a global invert leaves it inverting a
// second time. Measured 2026-08-12 on a real dark GTK panel: the frame
// as captured reads "cannot load /LEFTFAILURE cannot load /RIGHTFAILURE",
// and the same frame inverted reads "- -". Both through the same
// tesseract build, the pixels otherwise identical.

/// Whether recognized `text` shows `needle`, spacing aside: tesseract
/// drops and invents spaces in small UI fonts (a Files strip's "Trashed
/// 1 item" reads as "Trashed 1item" at 1x and 2x, in both page modes).
pub fn shows(text: []const u8, needle: []const u8) bool {
    for (0..text.len) |start| {
        var t = start;
        var n: usize = 0;
        while (n < needle.len) {
            if (std.ascii.isWhitespace(needle[n])) {
                n += 1;
                continue;
            }
            while (t < text.len and std.ascii.isWhitespace(text[t])) t += 1;
            if (t >= text.len or text[t] != needle[n]) break;
            t += 1;
            n += 1;
        }
        if (n == needle.len) return true;
    }
    return false;
}

/// Rec. 601 luma over `back`, one byte per pixel, tightly packed.
///
/// The source is straight R,G,B,A — verified by dumping a real window
/// snapshot: a panel painted `rgb(51,31,31)` arrives with 51 in byte 0.
/// It matters only for saturated colour (a pure red and a pure blue
/// glyph would otherwise swap luma and could land on the wrong side of
/// a threshold), since glyphs are usually neutral.
///
/// The alpha composite is NOT cosmetic. A real window is transparent
/// wherever its shadow and rounded corners are — 7% of a measured
/// 928x709 panel snapshot. Dropping alpha turns all of that into pure
/// BLACK, which is not a colour anything on screen had, and tesseract's
/// default global Otsu then splits "black vs the rest" and puts the
/// actual text on the background side of the threshold. That is the
/// whole reason a frame the tesseract CLI read perfectly came back as
/// "- -" through this module: the PNG we dumped to compare against
/// CARRIED its alpha, so leptonica blended it over white and the CLI
/// never saw the fabricated black. Compositing over white is that same
/// blend, and it restores the CLI's exact reading.
///
/// The input carries STRAIGHT alpha, not premultiplied: the compositor
/// hands out premultiplied ARGB8888 but `png.shmToRgba` un-premultiplies
/// on the way here, and it is the only producer for every caller. The
/// blend is therefore `(luma*a + back*(255-a)) / 255`, which cannot
/// exceed 255. A premultiplied `luma + back*(255-a)/255` agrees at a=0
/// and a=255 — the two cases the panel frame happened to contain — and
/// over-brightens everything between.
fn toGray(allocator: std.mem.Allocator, rgba: []const u8, w: u32, h: u32, back: Back) Error![]u8 {
    const px = @as(usize, w) * h;
    const out = allocator.alloc(u8, px) catch return Error.OutOfMemory;
    const have = @min(px, rgba.len / 4);
    const fill: u32 = switch (back) {
        .white => 255,
        .average => average(rgba[0 .. have * 4]),
    };
    for (0..have) |i| {
        const p = rgba[i * 4 ..][0..4];
        const a: u32 = p[3];
        out[i] = @intCast((luma(p) * a + fill * (255 - a)) / 255);
    }
    // A short source leaves the tail as background, never the
    // uninitialized bytes `alloc` hands back.
    @memset(out[have..], @intCast(fill));
    return out;
}

/// Mean luma, each pixel counting for as much as it covers.
fn average(rgba: []const u8) u32 {
    var sum: u64 = 0;
    var cover: u64 = 0;
    for (0..rgba.len / 4) |i| {
        const p = rgba[i * 4 ..][0..4];
        sum += @as(u64, luma(p)) * p[3];
        cover += p[3];
    }
    return if (cover == 0) 255 else @intCast(sum / cover);
}

fn luma(p: *const [4]u8) u32 {
    return (@as(u32, p[0]) * 77 + @as(u32, p[1]) * 150 + @as(u32, p[2]) * 29) >> 8;
}

const Create = *const fn () callconv(.c) ?*anyopaque;
const Delete = *const fn (?*anyopaque) callconv(.c) void;
const Init3 = *const fn (?*anyopaque, ?[*:0]const u8, [*:0]const u8) callconv(.c) c_int;
const End = *const fn (?*anyopaque) callconv(.c) void;
const SetImage = *const fn (?*anyopaque, [*]const u8, c_int, c_int, c_int, c_int) callconv(.c) void;
const SetSourceResolution = *const fn (?*anyopaque, c_int) callconv(.c) void;
const SetPageSegMode = *const fn (?*anyopaque, c_int) callconv(.c) void;
const GetUTF8Text = *const fn (?*anyopaque) callconv(.c) ?[*:0]u8;
const GetTsvText = *const fn (?*anyopaque, c_int) callconv(.c) ?[*:0]u8;
const DeleteText = *const fn (?[*:0]u8) callconv(.c) void;

const Api = struct {
    create: Create,
    delete: Delete,
    init3: Init3,
    end: End,
    set_image: SetImage,
    set_resolution: SetSourceResolution,
    set_psm: SetPageSegMode,
    get_text: GetUTF8Text,
    get_tsv: GetTsvText,
    delete_text: DeleteText,
};

extern fn dlopen(filename: [*:0]const u8, flags: c_int) ?*anyopaque;
extern fn dlsym(handle: ?*anyopaque, symbol: [*:0]const u8) ?*anyopaque;
extern fn dlclose(handle: ?*anyopaque) c_int;
extern fn atexit(callback: ?*const fn () callconv(.c) void) c_int;

const RTLD_LAZY: c_int = 0x1;
var load_attempted = false;
var loaded_api: ?Api = null;

/// Live TessBaseAPI handle + the language it was inited for.
var tess: ?*anyopaque = null;
var tess_lang_buf: [64]u8 = undefined;
var tess_lang_len: usize = 0;
var cleanup_registered = false;

fn cleanup() callconv(.c) void {
    const t = tess orelse return;
    const api = if (loaded_api) |*value| value else return;
    api.end(t);
    api.delete(t);
    tess = null;
}

fn sym(comptime T: type, handle: *anyopaque, name: [*:0]const u8) ?T {
    return @ptrCast(@alignCast(dlsym(handle, name) orelse return null));
}

const OPENMP = [_][*:0]const u8{ "libgomp.so.1", "libomp.so.5", "libomp.so", "libomp.dylib" };
const SetLevels = *const fn (c_int) callconv(.c) void;
const GetLevels = *const fn () callconv(.c) c_int;

/// Keeps the calling thread's OpenMP regions on that thread while it is open.
/// Tesseract asks for four threads, which wait for each other by spinning: on
/// a free machine they gain nothing (0.53 s for a window either way), on a
/// busy one a window took up to two minutes. `OMP_THREAD_LIMIT` does not do,
/// OpenMP reads it when it is loaded, and the video decoder (libavcodec,
/// through libsoxr) may have brought it in before tesseract.
const OneThread = struct {
    set: ?SetLevels = null,
    before: c_int = 0,

    fn begin() OneThread {
        for (OPENMP) |name| {
            const h = platform.ifLoaded(name) orelse continue;
            // Tesseract holds the library itself, so this is not the last handle.
            defer _ = dlclose(h);
            const set = sym(SetLevels, h, "omp_set_max_active_levels") orelse continue;
            const get = sym(GetLevels, h, "omp_get_max_active_levels") orelse continue;
            const before = get();
            set(0);
            return .{ .set = set, .before = before };
        }
        return .{};
    }

    fn end(self: OneThread) void {
        if (self.set) |set| set(self.before);
    }
};

fn loadApi() ?Api {
    const names = [_][*:0]const u8{
        "libtesseract.so.5",
        "libtesseract.so.4",
        "libtesseract.so",
        "libtesseract.5.dylib",
        "libtesseract.dylib",
    };
    const handle: ?*anyopaque = platform.dlopenAny(&names);
    const h = handle orelse return null;
    const api = Api{
        .create = sym(Create, h, "TessBaseAPICreate") orelse return bail(h),
        .delete = sym(Delete, h, "TessBaseAPIDelete") orelse return bail(h),
        .init3 = sym(Init3, h, "TessBaseAPIInit3") orelse return bail(h),
        .end = sym(End, h, "TessBaseAPIEnd") orelse return bail(h),
        .set_image = sym(SetImage, h, "TessBaseAPISetImage") orelse return bail(h),
        .set_resolution = sym(SetSourceResolution, h, "TessBaseAPISetSourceResolution") orelse return bail(h),
        .set_psm = sym(SetPageSegMode, h, "TessBaseAPISetPageSegMode") orelse return bail(h),
        .get_text = sym(GetUTF8Text, h, "TessBaseAPIGetUTF8Text") orelse return bail(h),
        .get_tsv = sym(GetTsvText, h, "TessBaseAPIGetTsvText") orelse return bail(h),
        .delete_text = sym(DeleteText, h, "TessDeleteText") orelse return bail(h),
    };
    return api;
}

fn bail(h: *anyopaque) ?Api {
    _ = dlclose(h);
    return null;
}

fn getApi() ?*const Api {
    if (!load_attempted) {
        load_attempted = true;
        loaded_api = loadApi();
    }
    return if (loaded_api) |*api| api else null;
}

/// Whether tesseract can be loaded on this machine (says nothing
/// about language data — Init may still fail without traineddata).
pub fn available() bool {
    return getApi() != null;
}

/// Cached-handle init: reuses the live TessBaseAPI when the language
/// matches, else re-inits (traineddata reload).
fn ensureInit(api: *const Api, lang: []const u8) Error!*anyopaque {
    if (lang.len == 0 or lang.len >= tess_lang_buf.len - 1) return Error.InitFailed;
    if (tess) |t| {
        if (std.mem.eql(u8, tess_lang_buf[0..tess_lang_len], lang)) return t;
        api.end(t);
        api.delete(t);
        tess = null;
    }
    const t = api.create() orelse return Error.InitFailed;
    var lang_z: [64]u8 = undefined;
    @memcpy(lang_z[0..lang.len], lang);
    lang_z[lang.len] = 0;
    if (api.init3(t, null, lang_z[0..lang.len :0]) != 0) {
        api.delete(t);
        return Error.InitFailed;
    }
    @memcpy(tess_lang_buf[0..lang.len], lang);
    tess_lang_len = lang.len;
    tess = t;
    if (!cleanup_registered and atexit(cleanup) == 0) cleanup_registered = true;
    return t;
}

/// One row of tesseract's TSV output (level 5 = word).
/// Columns: level page block par line word left top width height conf text.
pub const TsvWord = struct {
    left: u32,
    top: u32,
    width: u32,
    height: u32,
    conf: f64,
    text: []const u8,
};

/// Parse level-5 rows out of TSV text; `cb` receives each word.
/// Split out from recognize() so the parsing is testable without the
/// library. Malformed rows are skipped.
pub fn parseTsv(tsv: []const u8, ctx: anytype, cb: fn (@TypeOf(ctx), TsvWord) void) void {
    var lines = std.mem.splitScalar(u8, tsv, '\n');
    while (lines.next()) |line| {
        var cols = std.mem.splitScalar(u8, line, '\t');
        const level = cols.next() orelse continue;
        if (!std.mem.eql(u8, level, "5")) continue;
        var skip: usize = 0;
        while (skip < 5) : (skip += 1) _ = cols.next() orelse continue;
        const left = std.fmt.parseInt(u32, cols.next() orelse continue, 10) catch continue;
        const top = std.fmt.parseInt(u32, cols.next() orelse continue, 10) catch continue;
        const width = std.fmt.parseInt(u32, cols.next() orelse continue, 10) catch continue;
        const height = std.fmt.parseInt(u32, cols.next() orelse continue, 10) catch continue;
        const conf = std.fmt.parseFloat(f64, cols.next() orelse continue) catch continue;
        const text = std.mem.trimEnd(u8, cols.rest(), "\r");
        if (text.len == 0 or conf < 0) continue; // conf -1 = non-text row
        cb(ctx, .{ .left = left, .top = top, .width = width, .height = height, .conf = conf, .text = text });
    }
}

/// Recognize text in a tightly-packed RGBA image. Word boxes are in
/// the image's own pixel space (the caller undoes any upscale).
pub fn recognize(
    allocator: std.mem.Allocator,
    rgba: []const u8,
    w: u32,
    h: u32,
    opts: Options,
) Error!Result {
    if (w == 0 or h == 0 or rgba.len < @as(usize, w) * h * 4) return Error.RecognizeFailed;
    const api = getApi() orelse return Error.Unavailable;
    const t = try ensureInit(api, opts.lang);
    api.set_psm(t, opts.psm);
    // GRAYSCALE, 1 byte per pixel — not the raw RGBA.
    //
    // `TessBaseAPISetImage` with bytes_per_pixel = 4 documents its input
    // as R,G,B,A in memory and ignores the fourth byte entirely, so the
    // 4bpp path cannot composite the alpha our frames carry (see
    // `toGray` — that composite is what makes a real window frame
    // readable at all). Luma is what tesseract thresholds anyway, so
    // converting here settles the byte-order and alpha questions
    // instead of leaving them to the library, and costs a quarter of
    // the data.
    const gray = try toGray(allocator, rgba, w, h, opts.back);
    defer allocator.free(gray);
    const alone = OneThread.begin();
    defer alone.end();
    api.set_image(t, gray.ptr, @intCast(w), @intCast(h), 1, @intCast(w));
    api.set_resolution(t, opts.ppi);

    const raw = api.get_text(t) orelse return Error.RecognizeFailed;
    defer api.delete_text(raw);
    const text = allocator.dupe(u8, std.mem.trimEnd(u8, std.mem.span(raw), " \t\n")) catch
        return Error.OutOfMemory;
    errdefer allocator.free(text);

    var words: std.ArrayList(Word) = .empty;
    errdefer {
        for (words.items) |word| allocator.free(word.text);
        words.deinit(allocator);
    }
    const tsv = api.get_tsv(t, 0);
    if (tsv) |tv| {
        defer api.delete_text(tv);
        const Collect = struct {
            list: *std.ArrayList(Word),
            allocator: std.mem.Allocator,
            failed: *bool,
        };
        var failed = false;
        const collect = Collect{ .list = &words, .allocator = allocator, .failed = &failed };
        parseTsv(std.mem.span(tv), collect, struct {
            fn add(cx: Collect, tw: TsvWord) void {
                if (cx.failed.*) return;
                const copy = cx.allocator.dupe(u8, tw.text) catch {
                    cx.failed.* = true;
                    return;
                };
                cx.list.append(cx.allocator, .{
                    .text = copy,
                    .x = tw.left,
                    .y = tw.top,
                    .w = tw.width,
                    .h = tw.height,
                    .conf = tw.conf,
                }) catch {
                    cx.allocator.free(copy);
                    cx.failed.* = true;
                };
            }
        }.add);
        if (failed) return Error.OutOfMemory;
    }
    return .{
        .text = text,
        .words = words.toOwnedSlice(allocator) catch return Error.OutOfMemory,
    };
}

// ─── tests ──────────────────────────────────────────────────────

test "parseTsv extracts level-5 word rows and skips the rest" {
    const tsv =
        "level\tpage_num\tblock_num\tpar_num\tline_num\tword_num\tleft\ttop\twidth\theight\tconf\ttext\n" ++
        "1\t1\t0\t0\t0\t0\t0\t0\t640\t480\t-1\t\n" ++
        "5\t1\t1\t1\t1\t1\t100\t50\t80\t20\t96.5\tHello\n" ++
        "5\t1\t1\t1\t1\t2\t190\t50\t90\t20\t91.2\tworld\n" ++
        "5\t1\t1\t1\t2\t1\t100\t80\t40\t20\t-1\t \n" ++
        "5\t1\t1\t1\t2\t2\tBAD\t80\t40\t20\t50\toops\n";
    const Ctx = struct {
        var words: [8]TsvWord = undefined;
        var texts: [8][32]u8 = undefined;
        var n: usize = 0;
        fn add(_: void, tw: TsvWord) void {
            @memcpy(texts[n][0..tw.text.len], tw.text);
            words[n] = tw;
            words[n].text = texts[n][0..tw.text.len];
            n += 1;
        }
    };
    Ctx.n = 0;
    parseTsv(tsv, {}, Ctx.add);
    try std.testing.expectEqual(@as(usize, 2), Ctx.n);
    try std.testing.expectEqualStrings("Hello", Ctx.words[0].text);
    try std.testing.expectEqual(@as(u32, 100), Ctx.words[0].left);
    try std.testing.expectEqual(@as(u32, 50), Ctx.words[0].top);
    try std.testing.expectEqualStrings("world", Ctx.words[1].text);
    try std.testing.expect(Ctx.words[1].conf > 91.0);
}

/// Recognize a 200x60 white image with "HI" drawn as fat black strokes.
fn recognizeHi(a: std.mem.Allocator) !Result {
    if (!available()) return error.SkipZigTest;
    const W = 200;
    const H = 60;
    const img = try a.alloc(u8, W * H * 4);
    defer a.free(img);
    @memset(img, 255);
    // H: two verticals + crossbar; I: one vertical.
    const bars = [_][4]usize{ .{ 40, 10, 8, 40 }, .{ 70, 10, 8, 40 }, .{ 40, 26, 38, 8 }, .{ 100, 10, 8, 40 } };
    for (bars) |b| {
        for (b[1]..b[1] + b[3]) |y| {
            for (b[0]..b[0] + b[2]) |x| @memset(img[(y * W + x) * 4 ..][0..3], 0);
        }
    }
    return recognize(a, img, W, H, .{ .psm = 7 }) catch |err| switch (err) {
        Error.InitFailed => error.SkipZigTest, // no traineddata
        else => err,
    };
}

test "recognize reads synthetic rendered text (skips without tesseract)" {
    const a = std.testing.allocator;
    var res = try recognizeHi(a);
    defer res.deinit(a);
    // Blocky strokes OCR loosely; just require an H to have been seen.
    try std.testing.expect(std.mem.indexOfScalar(u8, res.text, 'H') != null);
}

test "a recognition starts no threads, whoever loaded OpenMP first" {
    if (platform.is_macos or !available()) return error.SkipZigTest;
    const h = platform.ifLoaded(OPENMP[0]) orelse return error.SkipZigTest;
    defer _ = dlclose(h);
    const Fresh = struct {
        result: anyerror!void = {},
        started: usize = 0,

        fn run(self: *@This()) void {
            const before = threadCount();
            var res = recognizeHi(std.testing.allocator) catch |err| {
                self.result = err;
                return;
            };
            res.deinit(std.testing.allocator);
            self.started = threadCount() -| before;
        }
    };
    // OpenMP keeps its helpers per thread that asked: on this one an earlier
    // recognition could have started them already.
    var fresh: Fresh = .{};
    const thread = try std.Thread.spawn(.{}, Fresh.run, .{&fresh});
    thread.join();
    try fresh.result;
    try std.testing.expectEqual(@as(usize, 0), fresh.started);
    // The limit is gone again: it was that call's, not the process's.
    const levels = sym(GetLevels, h, "omp_get_max_active_levels") orelse return error.SkipZigTest;
    try std.testing.expect(levels() > 0);
}

fn threadCount() usize {
    const d = c.opendir("/proc/self/task") orelse return 0;
    defer _ = c.closedir(d);
    var n: usize = 0;
    while (c.readdir(d) != null) n += 1;
    return n;
}

test "shows ignores the spacing OCR gets wrong, nothing else" {
    try std.testing.expect(shows("O Trashed 1item -", "Trashed 1 item"));
    try std.testing.expect(shows("Tras hed 1 item", "Trashed 1 item"));
    try std.testing.expect(!shows("O Trashed Titem", "Trashed 1 item"));
    try std.testing.expect(!shows("Trashed", "Trashed 1 item"));
}

test "toGray collapses a frame to one byte per pixel" {
    const a = std.testing.allocator;
    // Two pixels: opaque white, then black.
    const src = [_]u8{ 0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0xff };
    const g = try toGray(a, &src, 2, 1, .white);
    defer a.free(g);
    try std.testing.expectEqual(@as(usize, 2), g.len);
    try std.testing.expect(g[0] > 240);
    try std.testing.expectEqual(@as(u8, 0), g[1]);
}

test "toGray composites STRAIGHT alpha over white, not over black" {
    const a = std.testing.allocator;
    // A window's transparent shadow, a half-covered mid-grey pixel, and
    // an opaque black glyph. Ignoring alpha would make the first two
    // read as near-black, fabricating a huge dark region that pulls
    // tesseract's global threshold off the real text.
    const src = [_]u8{
        0x00, 0x00, 0x00, 0x00, // fully transparent -> white
        0x80, 0x80, 0x80, 0x80, // 50% grey at 50% alpha over white
        0x00, 0x00, 0x00, 0xff, // opaque black -> black
    };
    const g = try toGray(a, &src, 3, 1, .white);
    defer a.free(g);
    // (128*128 + 255*127) / 255 = 191. A PREMULTIPLIED blend would say
    // 255 and clip this pixel to white — the reason the model matters
    // even though both agree at the two extremes.
    try std.testing.expectEqualSlices(u8, &.{ 255, 191, 0 }, g);
}

test "toGray over the average adds no colour the frame lacks" {
    const a = std.testing.allocator;
    // A dark popover: its shadow, a half-covered edge, its background
    // twice and one glyph.
    const src = [_]u8{
        0x00, 0x00, 0x00, 0x00,
        0x28, 0x28, 0x28, 0x80,
        0x28, 0x28, 0x28, 0xff,
        0x28, 0x28, 0x28, 0xff,
        0xc8, 0xc8, 0xc8, 0xff,
    };
    const g = try toGray(a, &src, 5, 1, .average);
    defer a.free(g);
    // The shadow: (40*128 + 40*255*2 + 200*255) / (128 + 255*3).
    try std.testing.expectEqualSlices(u8, &.{ 85, 62, 40, 40, 200 }, g);
}

test "toGray leaves a short source background rather than uninitialized" {
    const a = std.testing.allocator;
    // One pixel of data, two claimed: the tail must be background, not
    // whatever the allocator handed back.
    const src = [_]u8{ 0x10, 0x10, 0x10, 0xff };
    const white = try toGray(a, &src, 2, 1, .white);
    defer a.free(white);
    try std.testing.expectEqualSlices(u8, &.{ 0x10, 255 }, white);
    const own = try toGray(a, &src, 2, 1, .average);
    defer a.free(own);
    try std.testing.expectEqualSlices(u8, &.{ 0x10, 0x10 }, own);
    // Nothing visible has no average; white stands in.
    const clear: [4]u8 = @splat(0);
    const none = try toGray(a, &clear, 1, 1, .average);
    defer a.free(none);
    try std.testing.expectEqualSlices(u8, &.{255}, none);
}
