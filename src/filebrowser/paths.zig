//! GTK-free location and path predicates shared by the file browser:
//! spec parsing, network-mount bypass, trash/archive/media
//! classification and destination-name uniquing.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("../c.zig").c;
const model = @import("model.zig");
const fsserve = @import("../mux/fsserve.zig");
const mounts = @import("../util/mounts.zig");
const strz = @import("../util/strz.zig");

/// A parsed location spec. Bare "/path" keeps the CURRENT host
/// (current = local when there is no current tab); "local:/path"
/// forces local; "host:/path", "user@host:/path" and "udp:host:/path"
/// use the terminal host-string convention.
pub const Loc = struct {
    /// null = local, .current = keep the tab's host.
    host: ?[]const u8,
    current_host: bool,
    path: []const u8,
};

pub fn parseSpec(spec: []const u8) Loc {
    if (spec.len == 0) return .{ .host = null, .current_host = false, .path = "/" };
    if (spec[0] == '/') return .{ .host = null, .current_host = true, .path = spec };
    if (model.hostLen(spec)) |i| {
        const host = spec[0..i];
        const local = host.len == 0 or std.mem.eql(u8, host, "local");
        return .{ .host = if (local) null else host, .current_host = false, .path = model.pathAfter(spec, i) };
    }
    return .{ .host = null, .current_host = true, .path = spec };
}

/// Buffer size a caller must provide to hold any spec `formatSpec`
/// can produce (host + ':' + a PATH_MAX-class path).
pub const SPEC_BUF_LEN = 4300;

/// The inverse of `parseSpec`: render (host, path) as an unambiguous
/// spec. Local paths are host-qualified as "local:" so a round trip
/// never picks up a "current host". Falls back to the bare path when
/// `buf` is too small, so the result is NOT always a slice of `buf`.
pub fn formatSpec(buf: []u8, host: ?[]const u8, path: []const u8) []const u8 {
    const absolute = if (path.len == 0) "/" else path;
    if (host) |h| return std.fmt.bufPrint(buf, "{s}:{s}", .{ h, absolute }) catch absolute;
    return std.fmt.bufPrint(buf, "local:{s}", .{absolute}) catch absolute;
}

/// Allocate an unambiguous spec without the fixed-buffer fallback.
pub fn formatSpecAlloc(allocator: std.mem.Allocator, host: ?[]const u8, path: []const u8) ![]u8 {
    const absolute = if (path.len == 0) "/" else path;
    if (host) |h| return std.fmt.allocPrint(allocator, "{s}:{s}", .{ h, absolute });
    return std.fmt.allocPrint(allocator, "local:{s}", .{absolute});
}

/// Whether `name` is offered as a path-bar completion for `prefix`
/// (dotfiles are never suggested; matching is case-insensitive).
pub fn completionMatches(name: []const u8, prefix: []const u8) bool {
    if (name.len > 0 and name[0] == '.') return false;
    if (prefix.len > name.len) return false;
    return std.ascii.eqlIgnoreCase(prefix, name[0..prefix.len]);
}

/// A network-mount bypass hit: (mountpoint under `path`) rewritten
/// to direct mux access on the mount's source host. Detection only;
/// whether the reroute happens is `filebrowser/bypass.zig`'s call.
pub const BypassHit = mounts.Hit;

/// Detect an sshfs/NFS mount covering `p` and rewrite to direct mux
/// access: the mount source ("user@host:/remote") names both the ssh
/// host and the remote prefix. Longest mountpoint wins.
pub fn mountBypass(p: []const u8, out: *BypassHit) bool {
    return mounts.detect(p, out);
}

/// Host identity comparison: an unset host is "local", and equal to
/// nothing but another unset host.
pub const hostEq = strz.eqOpt;

/// The browser host identity for a terminal session's host string.
/// Transport prefixes are stripped so the spec reads `host:/path` and
/// shares its connection with a typed `host:` location (bare = auto
/// transport, which reuses SSH multiplexing where available); a
/// `sock:` session's filesystem is local; forced Tor remains prefixed so a
/// derived file-browser connection cannot downgrade to auto transport.
pub fn browserHost(host: ?[]const u8) ?[]const u8 {
    const h = host orelse return null;
    if (std.mem.startsWith(u8, h, "sock:")) return null;
    const bare = for ([_][]const u8{ "ssh:", "udp:" }) |prefix| {
        if (std.mem.startsWith(u8, h, prefix)) break h[prefix.len..];
    } else h;
    return if (bare.len == 0) null else bare;
}

/// Extensions the preview pane and row thumbnails treat as images
/// (decodable by gdk-pixbuf).
pub fn isImageName(name: []const u8) bool {
    const exts = [_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp", ".jxl", ".bmp", ".svg", ".ico", ".tif", ".tiff", ".avif", ".heic", ".heif" };
    for (exts) |ext| if (std.ascii.endsWithIgnoreCase(name, ext)) return true;
    return false;
}

/// Terminal recordings (asciicast v2/v3) `sketerm play` can play back.
/// Deliberately NOT part of the image/preview sets: a cast has no
/// thumbnail and no gdk-pixbuf loader.
pub fn isCastName(name: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(name, ".cast");
}

/// Documents the Sketerm Browser renders as a page from disk.
pub fn isWebName(name: []const u8) bool {
    const exts = [_][]const u8{ ".html", ".htm", ".xhtml", ".mhtml" };
    for (exts) |ext| if (std.ascii.endsWithIgnoreCase(name, ext)) return true;
    return false;
}

test "isWebName: html family only" {
    const t = std.testing;
    try t.expect(isWebName("index.html"));
    try t.expect(isWebName("PAGE.HTM"));
    try t.expect(isWebName("/srv/site/a.xhtml"));
    try t.expect(!isWebName("style.css"));
    try t.expect(!isWebName("notes.txt"));
}

/// Resources the Sketerm Viewer can show in a navigable batch: images,
/// video/audio it plays with a GtkMediaStream, plus terminal recordings,
/// which it plays in place. Declared BELOW `isPlayableName` in reading
/// order but not in dependency order — Zig hoists, so this is fine.
pub fn isViewerName(name: []const u8) bool {
    return isImageName(name) or isCastName(name) or isPlayableName(name);
}

/// The coarse content classes every by-name consumer agrees on.
/// `.media` is anything the daemon's preview codecs can rasterize;
/// `.cast` is a terminal recording (playable, never thumbnailable);
/// `.text` is the universal fallback.
pub const ContentClass = enum { cast, media, text };

/// THE single by-name content oracle. The viewer's dispatch, the
/// preview handler picker and the browser's Type labels all route
/// through this so they can never disagree on what a file IS;
/// g_content_type_guess only refines labels within a class.
pub fn classify(name: []const u8) ContentClass {
    if (isCastName(name)) return .cast;
    if (isPreviewMediaName(name)) return .media;
    return .text;
}

pub fn isWorkerImageName(name: []const u8) bool {
    const exts = [_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".svg", ".ico", ".tif", ".tiff" };
    for (exts) |ext| if (std.ascii.endsWithIgnoreCase(name, ext)) return true;
    return false;
}

/// THE video / audio extension vocabularies: the daemon's poster
/// generator, the preview classifier and the viewer's playback route
/// all read these, so a format added here is known everywhere at once.
pub const video_exts = [_][]const u8{ ".mp4", ".mkv", ".webm", ".avi", ".mov", ".m4v", ".mpeg", ".mpg" };
pub const audio_exts = [_][]const u8{ ".mp3", ".flac", ".ogg", ".opus", ".wav", ".m4a", ".aac" };

fn hasExt(name: []const u8, exts: []const []const u8) bool {
    for (exts) |ext| if (std.ascii.endsWithIgnoreCase(name, ext)) return true;
    return false;
}

pub fn isVideoName(name: []const u8) bool {
    return hasExt(name, &video_exts);
}

pub fn isAudioName(name: []const u8) bool {
    return hasExt(name, &audio_exts);
}

/// Anything the viewer can PLAY (GtkMediaStream): video and audio.
pub fn isPlayableName(name: []const u8) bool {
    return isVideoName(name) or isAudioName(name);
}

pub fn isPreviewMediaName(name: []const u8) bool {
    return isImageName(name) or std.ascii.endsWithIgnoreCase(name, ".pdf") or isPlayableName(name);
}

pub fn isArchivePath(path: []const u8) bool {
    const exts = [_][]const u8{ ".zip", ".tar", ".tar.gz", ".tgz", ".tar.bz2", ".tbz2", ".tar.xz", ".txz", ".7z" };
    for (exts) |ext| if (std.ascii.endsWithIgnoreCase(path, ext)) return true;
    return false;
}

/// The folder an archive called `name` is extracted into: `name` without what says that it is one.
pub fn archiveStem(name: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return name;
    const stem = name[0..dot];
    if (stem.len > 4 and std.ascii.endsWithIgnoreCase(stem, ".tar")) return stem[0 .. stem.len - 4];
    return if (stem.len > 0) stem else name;
}

test "archiveStem leaves out the whole ending" {
    const t = std.testing;
    for ([_][]const u8{ "photos.zip", "photos.tar.gz", "photos.TAR.XZ", "photos.tgz", "photos.tar", "photos" }) |name|
        try t.expectEqualStrings("photos", archiveStem(name));
    try t.expectEqualStrings("v1.2", archiveStem("v1.2.7z"));
    try t.expectEqualStrings(".zip", archiveStem(".zip"));
    try t.expectEqualStrings(".tar", archiveStem(".tar.gz"));
}

/// Decode %XX escapes (freedesktop .trashinfo Path values).
pub fn urlUnescape(s: []const u8, buf: []u8) ?[]const u8 {
    var out: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (out >= buf.len) return null;
        if (s[i] == '%' and i + 2 < s.len) {
            const hi = std.fmt.charToDigit(s[i + 1], 16) catch {
                buf[out] = s[i];
                out += 1;
                i += 1;
                continue;
            };
            const lo = std.fmt.charToDigit(s[i + 2], 16) catch {
                buf[out] = s[i];
                out += 1;
                i += 1;
                continue;
            };
            buf[out] = (hi << 4) | lo;
            out += 1;
            i += 3;
        } else {
            buf[out] = s[i];
            out += 1;
            i += 1;
        }
    }
    return buf[0..out];
}

/// True when a LOCAL path sits on a sketerm FUSE mount (whose pin/
/// evict xattrs control the hydration cache).
fn mountCovers(path: []const u8, mountpoint: []const u8) bool {
    if (std.mem.eql(u8, mountpoint, "/")) return path.len > 0 and path[0] == '/';
    return std.mem.startsWith(u8, path, mountpoint) and
        (path.len == mountpoint.len or path[mountpoint.len] == '/');
}

pub fn isSketermMount(path: []const u8) bool {
    // The sketerm FUSE filesystem is Linux-only -- both `fsmount.zig`
    // and `hostmount.zig` gate on that -- so a host with no /proc can
    // have no such mount and `false` is the CORRECT answer, not a
    // failed read misreported as one. Said here so the next reader
    // does not have to re-derive it from two other files.
    if (comptime builtin.os.tag != .linux) return false;
    var walk: SketermMountWalk = .{ .path = path };
    mounts.forEach(&walk);
    return walk.found;
}

/// The one mount-table reader (util/mounts.zig) serves this consumer
/// too, so the test hook that presents a fake table covers it.
const SketermMountWalk = struct {
    path: []const u8,
    found: bool = false,

    pub fn visit(self: *SketermMountWalk, e: mounts.Entry) bool {
        if (std.mem.eql(u8, e.fstype, "fuse.sketerm") and e.mountpoint.len > 0 and mountCovers(self.path, e.mountpoint)) {
            self.found = true;
            return false;
        }
        return true;
    }
};

/// The local freedesktop trash "files" directory.
pub fn trashFilesDir(buf: []u8) ?[]const u8 {
    return fsserve.trashFilesDir(fsserve.envOpt("XDG_DATA_HOME"), fsserve.envOpt("HOME"), buf);
}

/// True when `path` is inside a freedesktop trash "files" dir —
/// the home trash (…/Trash/files) or a topdir one (…/.Trash-UID/files).
pub fn isTrashPath(path: []const u8) bool {
    if (std.mem.indexOf(u8, path, "/Trash/files") != null) return true;
    if (std.mem.indexOf(u8, path, "/.Trash-")) |i| {
        return std.mem.indexOf(u8, path[i..], "/files") != null;
    }
    return false;
}

/// True when `path` is itself such a "files" dir, what a Trash place opens.
pub fn isTrashDir(path: []const u8) bool {
    if (!std.mem.eql(u8, std.fs.path.basename(path), "files")) return false;
    const root = std.fs.path.basename(std.fs.path.dirname(path) orelse return false);
    return std.mem.eql(u8, root, "Trash") or std.mem.startsWith(u8, root, ".Trash-");
}

/// True when directory `dir` IS `path` or lies inside it.
///
/// The "a folder cannot be dropped into itself" rule. Both are
/// absolute; comparing prefixes alone would call "/a/bc" a child of
/// "/a/b", so the byte after the prefix has to be the separator.
pub fn dirWithin(dir: []const u8, path: []const u8) bool {
    if (path.len == 0 or dir.len < path.len) return false;
    if (!std.mem.startsWith(u8, dir, path)) return false;
    if (dir.len == path.len) return true;
    // Root is the prefix of everything, and carries its own separator.
    if (path.len == 1 and path[0] == '/') return true;
    return dir[path.len] == '/';
}

/// Where a view of folder `shown` belongs once `path` is called `to`, or
/// is gone (null): the same folder below its new name, or the one that held
/// it. Null when `shown` is not in `path`, or its new path does not fit.
pub fn followed(buf: []u8, shown: []const u8, path: []const u8, to: ?[]const u8) ?[]const u8 {
    if (path.len < 2 or !dirWithin(shown, path)) return null;
    const name = to orelse return std.fmt.bufPrint(buf, "{s}", .{std.fs.path.dirname(path) orelse "/"}) catch null;
    return std.fmt.bufPrint(buf, "{s}{s}", .{ name, shown[path.len..] }) catch null;
}

test "a view goes along with the folder it is in" {
    const t = std.testing;
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("/a/new", followed(&buf, "/a/b", "/a/b", "/a/new").?);
    try t.expectEqualStrings("/a/new/c/d", followed(&buf, "/a/b/c/d", "/a/b", "/a/new").?);
    try t.expectEqualStrings("/a", followed(&buf, "/a/b/c", "/a/b", null).?);
    try t.expectEqualStrings("/", followed(&buf, "/a", "/a", null).?);
    // A longer name is another folder, and so is the one above.
    try t.expectEqual(@as(?[]const u8, null), followed(&buf, "/a/bc", "/a/b", "/x"));
    try t.expectEqual(@as(?[]const u8, null), followed(&buf, "/a", "/a/b", null));
    try t.expectEqual(@as(?[]const u8, null), followed(&buf, "/a/b/c", "/a/b", "/" ++ &@as([32]u8, @splat('x'))));
}

/// The child name inside `ancestor` on the way toward `root`, or
/// null when root is not under ancestor.
pub fn millerNextSegment(ancestor: []const u8, root: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, root, ancestor)) return null;
    var rest = root[ancestor.len..];
    if (rest.len > 0 and rest[0] == '/') rest = rest[1..];
    if (rest.len == 0) return null;
    const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    return rest[0..end];
}

pub const NameParts = struct { stem: []const u8, ext: []const u8 };

/// Split a name so a copy marker can go BEFORE its extension: "a.txt"
/// is ("a", ".txt"), "a.tar.gz" keeps both parts as the extension, a
/// leading or trailing dot is no extension at all, and a directory is
/// never split (its dots are part of the name, "v1.0").
pub fn copyNameParts(base: []const u8, is_dir: bool) NameParts {
    if (is_dir) return .{ .stem = base, .ext = "" };
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return .{ .stem = base, .ext = "" };
    if (dot == 0 or dot == base.len - 1) return .{ .stem = base, .ext = "" };
    var split = dot;
    const before = base[0..dot];
    if (std.ascii.endsWithIgnoreCase(before, ".tar") and before.len > 4) split = dot - 4;
    return .{ .stem = base[0..split], .ext = base[split..] };
}

/// Pick a name that collides with nothing in `taken`: "base (copy)",
/// then "base (copy 2)"..., the marker placed before the extension so
/// the copy keeps its type ("a (copy).txt", never "a.txt-copy").
/// `taken` is anything with a `contains([]const u8) bool` method (the
/// live target listing, in the browser's case).
/// @return null when `buf` is too small or 999 names are all taken.
pub fn uniqueName(base: []const u8, is_dir: bool, buf: []u8, taken: anytype) ?[]const u8 {
    const parts = copyNameParts(base, is_dir);
    var candidate = std.fmt.bufPrint(buf, "{s} (copy){s}", .{ parts.stem, parts.ext }) catch return null;
    var n: u32 = 2;
    while (taken.contains(candidate)) : (n += 1) {
        if (n > 999) return null;
        candidate = std.fmt.bufPrint(buf, "{s} (copy {d}){s}", .{ parts.stem, n, parts.ext }) catch return null;
    }
    return candidate;
}

test "isImageName recognizes previewable extensions" {
    const t = std.testing;
    try t.expect(isImageName("photo.JPG"));
    try t.expect(isImageName("a.webp"));
    try t.expect(isImageName("a.jxl"));
    try t.expect(!isImageName("notes.txt"));
    try t.expect(!isImageName("jpg"));
}

test "isCastName matches only the recording extension" {
    const t = std.testing;
    try t.expect(isCastName("session.cast"));
    try t.expect(isCastName("SESSION.CAST"));
    try t.expect(!isCastName("cast"));
    try t.expect(!isCastName("a.cast.gz"));
    // A cast is not an image and never gets a thumbnail.
    try t.expect(!isImageName("a.cast"));
    try t.expect(!isPreviewMediaName("a.cast"));
}

test "classify is the single oracle: cast beats media beats text" {
    const t = std.testing;
    try t.expectEqual(ContentClass.cast, classify("session.cast"));
    try t.expectEqual(ContentClass.cast, classify("SESSION.CAST"));
    try t.expectEqual(ContentClass.media, classify("photo.JPG"));
    try t.expectEqual(ContentClass.media, classify("manual.pdf"));
    try t.expectEqual(ContentClass.media, classify("clip.mkv"));
    try t.expectEqual(ContentClass.media, classify("album.flac"));
    try t.expectEqual(ContentClass.text, classify("notes.txt"));
    try t.expectEqual(ContentClass.text, classify("a.out"));
    try t.expectEqual(ContentClass.text, classify("a.cast.gz"));
}

test "isViewerName covers images, casts and playable media but nothing else" {
    const t = std.testing;
    try t.expect(isViewerName("photo.JPG"));
    try t.expect(isViewerName("session.cast"));
    try t.expect(isViewerName("clip.mp4"));
    try t.expect(isViewerName("song.FLAC"));
    try t.expect(!isViewerName("notes.txt"));
    try t.expect(!isViewerName("paper.pdf"));
    // Every playable resource is a viewer resource; the viewer routes
    // them to its media stream (viewer.zig `isPlayableName` branch).
    for (video_exts ++ audio_exts) |ext| try t.expect(isViewerName(ext));
}

test "formatSpecAlloc preserves resources larger than the fixed scratch buffer" {
    const a = std.testing.allocator;
    const host = try a.alloc(u8, 300);
    defer a.free(host);
    @memset(host, 'h');
    const path = try a.alloc(u8, SPEC_BUF_LEN);
    defer a.free(path);
    path[0] = '/';
    @memset(path[1..], 'p');
    const spec = try formatSpecAlloc(a, host, path);
    defer a.free(spec);
    try std.testing.expectEqual(host.len + 1 + path.len, spec.len);
    try std.testing.expectEqualStrings(host, spec[0..host.len]);
    try std.testing.expectEqualStrings(path, spec[host.len + 1 ..]);
}

test "isPreviewMediaName includes document video and audio formats" {
    const t = std.testing;
    try t.expect(isPreviewMediaName("manual.PDF"));
    try t.expect(isPreviewMediaName("clip.webm"));
    try t.expect(isPreviewMediaName("album.flac"));
    try t.expect(!isPreviewMediaName("source.zig"));
}

test "parseSpec forms" {
    const t = std.testing;
    var l = parseSpec("/home/x");
    try t.expect(l.current_host and l.host == null);
    try t.expectEqualStrings("/home/x", l.path);
    l = parseSpec("nas:/srv/data");
    try t.expect(!l.current_host);
    try t.expectEqualStrings("nas", l.host.?);
    try t.expectEqualStrings("/srv/data", l.path);
    l = parseSpec("user@box:/p");
    try t.expectEqualStrings("user@box", l.host.?);
    l = parseSpec("udp:box:/p");
    try t.expectEqualStrings("udp:box", l.host.?);
    try t.expectEqualStrings("/p", l.path);
    l = parseSpec("local:/etc");
    try t.expect(l.host == null and !l.current_host);
    try t.expectEqualStrings("/etc", l.path);
    // An empty spec is the only form that does NOT inherit the host.
    l = parseSpec("");
    try t.expect(l.host == null and !l.current_host);
    try t.expectEqualStrings("/", l.path);
    // A relative word is a path on the current host, not a host name.
    l = parseSpec("docs");
    try t.expect(l.current_host);
    try t.expectEqualStrings("docs", l.path);
    // Old persisted host-only recents name the host root, not a
    // relative path on whichever tab happens to be current.
    l = parseSpec("archdev:");
    try t.expect(!l.current_host);
    try t.expectEqualStrings("archdev", l.host.?);
    try t.expectEqualStrings("/", l.path);
    l = parseSpec("local:");
    try t.expect(l.host == null and !l.current_host);
    try t.expectEqualStrings("/", l.path);
    // A folder may have a colon at the end of its name, or on the way to it.
    l = parseSpec("local:/srv/Notes:");
    try t.expect(l.host == null and !l.current_host);
    try t.expectEqualStrings("/srv/Notes:", l.path);
    l = parseSpec("nas:/srv/Notes:");
    try t.expectEqualStrings("nas", l.host.?);
    try t.expectEqualStrings("/srv/Notes:", l.path);
    l = parseSpec("./box:/srv");
    try t.expect(l.current_host);
    try t.expectEqualStrings("./box:/srv", l.path);
    // Only the host that is a socket has a path of its own.
    l = parseSpec("sock:/run/x.sock:");
    try t.expectEqualStrings("sock:/run/x.sock", l.host.?);
    for ([_][]const u8{ "/", "/srv", "/srv/Notes:" }) |path| {
        var buf: [SPEC_BUF_LEN]u8 = undefined;
        l = parseSpec(formatSpec(&buf, "sock:/run/x.sock", path));
        try t.expectEqualStrings("sock:/run/x.sock", l.host.?);
        try t.expectEqualStrings(path, l.path);
    }
}

test "formatSpec round-trips through parseSpec" {
    const t = std.testing;
    var buf: [SPEC_BUF_LEN]u8 = undefined;

    try t.expectEqualStrings("local:/etc", formatSpec(&buf, null, "/etc"));
    try t.expectEqualStrings("nas:/srv/data", formatSpec(&buf, "nas", "/srv/data"));
    try t.expectEqualStrings("udp:box:/p", formatSpec(&buf, "udp:box", "/p"));
    try t.expectEqualStrings("nas:/", formatSpec(&buf, "nas", ""));

    // The spec a browser tab hands out must parse back to the same
    // (host, path) with no dependence on a "current" host.
    const local = parseSpec(formatSpec(&buf, null, "/etc"));
    try t.expect(local.host == null and !local.current_host);
    try t.expectEqualStrings("/etc", local.path);
    const remote = parseSpec(formatSpec(&buf, "user@box", "/home/x"));
    try t.expectEqualStrings("user@box", remote.host.?);
    try t.expectEqualStrings("/home/x", remote.path);
}

test "formatSpec results in separate buffers do not alias" {
    const t = std.testing;
    // The regression: both specs used to be written into one
    // BrowserView-owned scratch buffer, so the first result was
    // silently rewritten by the second.
    var a_buf: [SPEC_BUF_LEN]u8 = undefined;
    var b_buf: [SPEC_BUF_LEN]u8 = undefined;
    const a = formatSpec(&a_buf, "nas", "/srv/data");
    const b = formatSpec(&b_buf, null, "/etc");
    try t.expectEqualStrings("nas:/srv/data", a);
    try t.expectEqualStrings("local:/etc", b);
}

test "formatSpec falls back to the bare path when the buffer is too small" {
    const t = std.testing;
    var tiny: [4]u8 = undefined;
    // Not a slice of `tiny` - documented in formatSpec's docblock.
    try t.expectEqualStrings("/srv/data", formatSpec(&tiny, "nas", "/srv/data"));
}

test "completionMatches skips dotfiles and matches case-insensitively" {
    const t = std.testing;
    try t.expect(completionMatches("Downloads", "dow"));
    try t.expect(completionMatches("downloads", "Dow"));
    try t.expect(completionMatches("downloads", ""));
    try t.expect(!completionMatches(".config", ""));
    try t.expect(!completionMatches(".config", ".co"));
    try t.expect(!completionMatches("doc", "docs"));
    try t.expect(!completionMatches("etc", "us"));
}

test "isWorkerImageName excludes what gdk-pixbuf may not decode" {
    const t = std.testing;
    // The worker set is a strict subset: these decode everywhere.
    try t.expect(isWorkerImageName("a.PNG"));
    try t.expect(isWorkerImageName("a.svg"));
    // ...while these are preview-only (loader may be missing).
    try t.expect(isImageName("a.avif") and !isWorkerImageName("a.avif"));
    try t.expect(isImageName("a.heic") and !isWorkerImageName("a.heic"));
}

test "isArchivePath matches multi-part suffixes case-insensitively" {
    const t = std.testing;
    try t.expect(isArchivePath("/x/a.TAR.GZ"));
    try t.expect(isArchivePath("/x/a.tbz2"));
    try t.expect(isArchivePath("a.7z"));
    try t.expect(!isArchivePath("/x/a.tar.zst"));
    try t.expect(!isArchivePath("/x/zip"));
}

test "hostEq treats null as local and compares strings otherwise" {
    const t = std.testing;
    try t.expect(hostEq(null, null));
    try t.expect(!hostEq(null, "box"));
    try t.expect(!hostEq("box", null));
    try t.expect(hostEq("user@box", "user@box"));
    try t.expect(!hostEq("user@box", "box"));
}

test "browserHost strips transport prefixes and localizes sock sessions" {
    const t = std.testing;
    try t.expect(browserHost(null) == null);
    try t.expect(browserHost("sock:/run/user/1000/x/mux.sock") == null);
    try t.expect(browserHost("ssh:") == null);
    try t.expectEqualStrings("dalaran", browserHost("dalaran").?);
    try t.expectEqualStrings("dalaran", browserHost("ssh:dalaran").?);
    try t.expectEqualStrings("me@dalaran", browserHost("udp:me@dalaran").?);
    try t.expectEqualStrings("tor:me@dalaran", browserHost("tor:me@dalaran").?);
}

test "mount coverage handles root and path boundaries" {
    const t = std.testing;
    try t.expect(mountCovers("/image.png", "/"));
    try t.expect(mountCovers("/mnt/view/image.png", "/mnt/view"));
    try t.expect(!mountCovers("/mnt/viewer/image.png", "/mnt/view"));
    try t.expect(!mountCovers("relative.png", "/"));
}

test "urlUnescape decodes trashinfo Path values" {
    const t = std.testing;
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("/home/x/a b.txt", urlUnescape("/home/x/a%20b.txt", &buf).?);
    try t.expectEqualStrings("100%", urlUnescape("100%25", &buf).?);
    // A malformed escape is copied through byte by byte.
    try t.expectEqualStrings("a%zz", urlUnescape("a%zz", &buf).?);
    // Overflowing the destination is an error, not a truncation.
    var small: [3]u8 = undefined;
    try t.expect(urlUnescape("abcd", &small) == null);
}

test "isTrashPath recognizes home and topdir trash" {
    const t = std.testing;
    try t.expect(isTrashPath("/home/x/.local/share/Trash/files/a"));
    try t.expect(isTrashPath("/mnt/data/.Trash-1000/files/a"));
    try t.expect(!isTrashPath("/mnt/data/.Trash-1000/info/a.trashinfo"));
    try t.expect(!isTrashPath("/home/x/Documents/a"));
    try t.expect(isTrashDir("/home/x/.local/share/Trash/files"));
    try t.expect(isTrashDir("/mnt/data/.Trash-1000/files"));
    try t.expect(!isTrashDir("/home/x/.local/share/Trash/files/old/files"));
    try t.expect(!isTrashDir("/home/x/.local/share/Trash"));
    try t.expect(!isTrashDir("/files"));
}

test "millerNextSegment walks one level down toward the root" {
    const t = std.testing;
    try t.expectEqualStrings("b", millerNextSegment("/a", "/a/b/c").?);
    try t.expectEqualStrings("b", millerNextSegment("/a", "/a/b").?);
    try t.expectEqualStrings("a", millerNextSegment("/", "/a/b").?);
    // The root itself has no next segment, and an unrelated ancestor
    // must not produce one.
    try t.expect(millerNextSegment("/a", "/a") == null);
    try t.expect(millerNextSegment("/z", "/a/b") == null);
}

test "uniqueName suffixes until the target listing has room" {
    const t = std.testing;
    const Taken = struct {
        names: []const []const u8,
        fn contains(self: @This(), name: []const u8) bool {
            for (self.names) |n| if (std.mem.eql(u8, n, name)) return true;
            return false;
        }
    };
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("a (copy)", uniqueName("a", false, &buf, Taken{ .names = &.{} }).?);
    try t.expectEqualStrings("a (copy 2)", uniqueName("a", false, &buf, Taken{ .names = &.{"a (copy)"} }).?);
    try t.expectEqualStrings("a (copy 4)", uniqueName("a", false, &buf, Taken{
        .names = &.{ "a (copy)", "a (copy 2)", "a (copy 3)" },
    }).?);
    // Too small a buffer is a refusal, never a truncated name.
    var small: [4]u8 = undefined;
    try t.expect(uniqueName("abc", false, &small, Taken{ .names = &.{} }) == null);
}

test "a kept-both copy keeps its extension" {
    const t = std.testing;
    const Taken = struct {
        names: []const []const u8,
        fn contains(self: @This(), name: []const u8) bool {
            for (self.names) |n| if (std.mem.eql(u8, n, name)) return true;
            return false;
        }
    };
    var buf: [64]u8 = undefined;
    const none = Taken{ .names = &.{} };
    // The marker goes before the extension: "file1.txt-copy" turned a
    // text file into a "-copy" file.
    try t.expectEqualStrings("file1 (copy).txt", uniqueName("file1.txt", false, &buf, none).?);
    try t.expectEqualStrings("file1 (copy 2).txt", uniqueName("file1.txt", false, &buf, Taken{
        .names = &.{"file1 (copy).txt"},
    }).?);
    // Compound archive extensions stay whole.
    try t.expectEqualStrings("site (copy).tar.gz", uniqueName("site.tar.gz", false, &buf, none).?);
    // A leading dot is a hidden name, a trailing dot is no extension.
    try t.expectEqualStrings(".bashrc (copy)", uniqueName(".bashrc", false, &buf, none).?);
    try t.expectEqualStrings("odd. (copy)", uniqueName("odd.", false, &buf, none).?);
    // Directories are never split on their dots.
    try t.expectEqualStrings("v1.0 (copy)", uniqueName("v1.0", true, &buf, none).?);
    try t.expectEqualStrings("", copyNameParts("v1.0", true).ext);
    try t.expectEqualStrings(".tar.gz", copyNameParts("site.tar.gz", false).ext);
}

test "dirWithin is the drop-into-itself rule, not a prefix test" {
    const t = std.testing;
    // Itself and any descendant.
    try t.expect(dirWithin("/a/b", "/a/b"));
    try t.expect(dirWithin("/a/b/sub", "/a/b"));
    try t.expect(dirWithin("/a/b/sub/deeper", "/a/b"));
    // A sibling whose name merely starts the same is NOT inside.
    try t.expect(!dirWithin("/a/bc", "/a/b"));
    try t.expect(!dirWithin("/a", "/a/b"));
    try t.expect(!dirWithin("/x/y", "/a/b"));
    // Root is everyone's ancestor and carries its own separator.
    try t.expect(dirWithin("/a", "/"));
    try t.expect(dirWithin("/", "/"));
    try t.expect(!dirWithin("/a", ""));
}
