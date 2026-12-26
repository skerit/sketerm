//! `background.page` — the MV2 form where the background is an
//! author-provided HTML document rather than a list of scripts. Three of
//! the four tier-1 extensions (uBlock Origin, Dark Reader, Stylus) use
//! it, and only Violentmonkey uses `background.scripts`.
//!
//! Two jobs, both pure text and both unit-tested in either test root:
//!
//! - `bootstrapOffset` finds where to splice our own inline script into
//!   the served HTML. It must land BEFORE every author script, because
//!   that script is what defines `browser`/`chrome` and the author's
//!   first statement already uses them.
//! - `scan` lists the document's `<script>` elements in order. That is
//!   the FALLBACK path, used when no `chrome-extension://` origin could
//!   be registered: the scripts are then evaluated by us instead of by
//!   the engine. It cannot run ES modules (a static `import` is a
//!   SyntaxError outside a module), which is exactly why the origin is
//!   the real fix and this is only a fallback.
//!
//! The scanner is deliberately tolerant and deliberately NOT a parser:
//! it only has to be right about `<script>` elements in documents that
//! Chromium will also parse, and it never rewrites anything it did not
//! recognise.

const std = @import("std");

pub const Script = struct {
    /// `src` attribute value, a slice of the input. Empty for an inline
    /// script, in which case `body` holds the source.
    src: []const u8 = "",
    /// Inline source, a slice of the input. Empty when `src` is set.
    body: []const u8 = "",
    /// `type="module"`. Such a script can only be run by the engine, at
    /// a real origin — never through `new Function`.
    is_module: bool = false,
    /// `defer` or `async` were present. Recorded because it changes
    /// ordering, not because the fallback can honour it.
    deferred: bool = false,
};

/// Byte offset at which to insert content that must run before every
/// script in the document.
///
/// Right after `<head>` when there is one, else right after `<html…>`,
/// else 0. Never inside a comment or a doctype — a `<head>` that appears
/// only inside a comment is ignored, since Chromium would ignore it too.
pub fn bootstrapOffset(html: []const u8) usize {
    if (findTagEnd(html, "head")) |off| return off;
    if (findTagEnd(html, "html")) |off| return off;
    // No structural tags: after a doctype if present, else the very top.
    if (findTagEnd(html, "!doctype")) |off| return off;
    return 0;
}

/// Offset just past the `>` of the first `<name…>` open tag, skipping
/// comments.
fn findTagEnd(html: []const u8, name: []const u8) ?usize {
    var i: usize = 0;
    while (i < html.len) {
        if (html[i] != '<') {
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, html[i..], "<!--")) {
            const end = std.mem.indexOfPos(u8, html, i, "-->") orelse return null;
            i = end + 3;
            continue;
        }
        const rest = html[i + 1 ..];
        if (rest.len >= name.len and std.ascii.eqlIgnoreCase(rest[0..name.len], name)) {
            // The next byte must end the name, or this is `<header>`
            // matching `<head>`.
            const after = if (rest.len > name.len) rest[name.len] else '>';
            if (after == '>' or after == ' ' or after == '\t' or after == '\n' or after == '\r' or after == '/') {
                const close = std.mem.indexOfScalarPos(u8, html, i, '>') orelse return null;
                return close + 1;
            }
        }
        i += 1;
    }
    return null;
}

/// List the document's `<script>` elements in source order. Writes into
/// `out` and returns the used prefix; extra elements are dropped rather
/// than overflowing.
pub fn scan(html: []const u8, out: []Script) []Script {
    var n: usize = 0;
    var i: usize = 0;
    while (i < html.len and n < out.len) {
        if (html[i] != '<') {
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, html[i..], "<!--")) {
            const end = std.mem.indexOfPos(u8, html, i, "-->") orelse break;
            i = end + 3;
            continue;
        }
        const rest = html[i + 1 ..];
        if (!(rest.len >= 6 and std.ascii.eqlIgnoreCase(rest[0..6], "script"))) {
            i += 1;
            continue;
        }
        const after = if (rest.len > 6) rest[6] else '>';
        if (!(after == '>' or after == ' ' or after == '\t' or after == '\n' or after == '\r' or after == '/')) {
            i += 1;
            continue;
        }
        const tag_end = std.mem.indexOfScalarPos(u8, html, i, '>') orelse break;
        const attrs = html[i + 7 .. tag_end];
        var s = Script{};
        s.src = attrValue(attrs, "src");
        const ty = attrValue(attrs, "type");
        s.is_module = std.ascii.eqlIgnoreCase(std.mem.trim(u8, ty, " \t\r\n"), "module");
        s.deferred = hasAttr(attrs, "defer") or hasAttr(attrs, "async");
        // A `type` naming anything other than JS is data, not code.
        const is_js = ty.len == 0 or s.is_module or isJsType(ty);
        // `</script>` always closes it — a self-closing `<script/>` is
        // not a thing in HTML, so look for the close tag either way.
        const body_start = tag_end + 1;
        const close = indexOfClose(html, body_start);
        const body_end = close orelse html.len;
        if (s.src.len == 0) s.body = html[body_start..body_end];
        if (is_js and (s.src.len != 0 or std.mem.trim(u8, s.body, " \t\r\n").len != 0)) {
            out[n] = s;
            n += 1;
        }
        i = if (close) |cl| cl + "</script>".len else html.len;
    }
    return out[0..n];
}

fn indexOfClose(html: []const u8, from: usize) ?usize {
    var i = from;
    while (i + 8 < html.len) {
        if (html[i] == '<' and std.ascii.eqlIgnoreCase(html[i .. i + 9], "</script>")) return i;
        i += 1;
    }
    return null;
}

fn isJsType(ty: []const u8) bool {
    const trimmed = std.mem.trim(u8, ty, " \t\r\n");
    const ok = [_][]const u8{
        "text/javascript",        "application/javascript", "text/ecmascript",
        "application/ecmascript", "module",
    };
    for (ok) |o| {
        if (std.ascii.eqlIgnoreCase(trimmed, o)) return true;
    }
    return false;
}

fn hasAttr(attrs: []const u8, name: []const u8) bool {
    var i: usize = 0;
    while (i < attrs.len) {
        while (i < attrs.len and isSpace(attrs[i])) i += 1;
        const start = i;
        while (i < attrs.len and !isSpace(attrs[i]) and attrs[i] != '=') i += 1;
        if (i > start and std.ascii.eqlIgnoreCase(attrs[start..i], name)) return true;
        // Skip a value if present.
        while (i < attrs.len and isSpace(attrs[i])) i += 1;
        if (i < attrs.len and attrs[i] == '=') {
            i += 1;
            i = skipValue(attrs, i);
        }
    }
    return false;
}

/// Value of `name=` in an open tag's attribute run, a slice of `attrs`.
fn attrValue(attrs: []const u8, name: []const u8) []const u8 {
    var i: usize = 0;
    while (i < attrs.len) {
        while (i < attrs.len and isSpace(attrs[i])) i += 1;
        const start = i;
        while (i < attrs.len and !isSpace(attrs[i]) and attrs[i] != '=') i += 1;
        const key = attrs[start..i];
        while (i < attrs.len and isSpace(attrs[i])) i += 1;
        if (i >= attrs.len or attrs[i] != '=') {
            if (key.len == 0) i += 1;
            continue;
        }
        i += 1;
        while (i < attrs.len and isSpace(attrs[i])) i += 1;
        const vstart = i;
        var vend = i;
        if (i < attrs.len and (attrs[i] == '"' or attrs[i] == '\'')) {
            const q = attrs[i];
            i += 1;
            const s = i;
            while (i < attrs.len and attrs[i] != q) i += 1;
            vend = i;
            if (i < attrs.len) i += 1;
            if (std.ascii.eqlIgnoreCase(key, name)) return attrs[s..vend];
            continue;
        }
        while (i < attrs.len and !isSpace(attrs[i])) i += 1;
        vend = i;
        if (std.ascii.eqlIgnoreCase(key, name)) return attrs[vstart..vend];
    }
    return "";
}

fn skipValue(attrs: []const u8, from: usize) usize {
    var i = from;
    while (i < attrs.len and isSpace(attrs[i])) i += 1;
    if (i < attrs.len and (attrs[i] == '"' or attrs[i] == '\'')) {
        const q = attrs[i];
        i += 1;
        while (i < attrs.len and attrs[i] != q) i += 1;
        if (i < attrs.len) i += 1;
        return i;
    }
    while (i < attrs.len and !isSpace(attrs[i])) i += 1;
    return i;
}

fn isSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == '/';
}

// ─── tests ──────────────────────────────────────────────────────────

const t = std.testing;

test "bootstrapOffset lands right after <head>, else <html>, else a doctype, else at the top" {
    // The document, and what the bootstrap goes in front of.
    const cases = [_][2][]const u8{
        .{ "<!DOCTYPE html><html><head><script src=\"a.js\"></script></head></html>", "<script src=\"a.js\">" },
        .{ "<html><body><script src=\"a.js\"></script></body></html>", "<body>" },
        .{ "<!doctype html><script src=\"a.js\"></script>", "<script" },
        // A <head> in a comment, and <header>, are neither.
        .{ "<!-- <head> --><html><head><script></script></head></html>", "<script>" },
        .{ "<html><header>hi</header><head><b></b></head></html>", "<b>" },
    };
    for (cases) |case| try t.expectStringStartsWith(case[0][bootstrapOffset(case[0])..], case[1]);
    try t.expectEqual(@as(usize, 0), bootstrapOffset("<script src=\"a.js\"></script>"));
}

/// `html` holds exactly these scripts, in this order.
fn expectScripts(want: []const Script, html: []const u8) !void {
    errdefer std.debug.print("in {s}\n", .{html});
    var buf: [8]Script = undefined;
    const got = scan(html, &buf);
    try t.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try t.expectEqualStrings(w.src, g.src);
        try t.expectEqualStrings(w.body, g.body);
        try t.expectEqual(w.is_module, g.is_module);
        try t.expectEqual(w.deferred, g.deferred);
    }
}

test "scan: the three real tier-1 background documents, verbatim" {
    // uBlock Origin 1.73.0 background.html, byte for byte. Note the
    // scripts live in <body> while the bootstrap goes in <head>, and
    // `type="module"` follows `src` rather than preceding it.
    const ubo =
        "<!DOCTYPE html>\n<html>\n<head>\n<meta charset=\"utf-8\">\n" ++
        "<title>uBlock Origin Background Page</title>\n</head>\n<body>\n" ++
        "<script src=\"lib/lz4/lz4-block-codec-any.js\"></script>\n" ++
        "<script src=\"js/vapi.js\"></script>\n" ++
        "<script src=\"js/start.js\" type=\"module\"></script>\n</body>\n</html>";
    try expectScripts(&.{
        .{ .src = "lib/lz4/lz4-block-codec-any.js" },
        .{ .src = "js/vapi.js" },
        .{ .src = "js/start.js", .is_module = true },
    }, ubo);
    try t.expect(bootstrapOffset(ubo) < std.mem.indexOf(u8, ubo, "<body>").?);

    // Dark Reader 4.9.129 background/index.html — one deferred script.
    const dr =
        "<!doctype html>\n<html>\n    <head>\n        <meta charset=\"utf-8\" />\n" ++
        "        <title>Dark Reader background</title>\n" ++
        "        <script src=\"index.js\" defer></script>\n    </head>\n\n    <body></body>\n</html>\n";
    try expectScripts(&.{.{ .src = "index.js", .deferred = true }}, dr);

    // Stylus 2.4.10 background.html — no <head>, no <html>, a <link>
    // first. The bootstrap must land at offset 0, before everything.
    const st =
        "<link href=\"/css/common.css\" rel=\"stylesheet\"><script src=\"/js/common.js\"></script>" ++
        "<script src=\"/js/vendors-node_modules_pnpm_db-to-cloud_0_8_1.js\"></script>" ++
        "<script src=\"/js/background.js\"></script>";
    try expectScripts(&.{
        .{ .src = "/js/common.js" },
        .{ .src = "/js/vendors-node_modules_pnpm_db-to-cloud_0_8_1.js" },
        .{ .src = "/js/background.js" },
    }, st);
    try t.expectEqual(@as(usize, 0), bootstrapOffset(st));
}

test "scan: how a script may be written, and what is none" {
    try expectScripts(&.{
        .{ .body = "var a = 1;" },
        .{ .src = "b.js", .deferred = true },
        .{ .src = "c.js", .deferred = true },
        .{ .src = "d.js", .is_module = true },
    },
        \\<head>
        \\<script>var a = 1;</script>
        \\<script src='b.js' defer></script>
        \\<!-- <script src="never.js"></script> -->
        \\<script src=c.js async></script>
        \\<script>   </script>
        \\<script type="application/json">{"not":"code"}</script>
        \\<script type="module" src="d.js"></script>
        \\</head>
    );
    // An unterminated script takes the rest of the document.
    try expectScripts(&.{.{ .body = "var a=1;" }}, "<head><script>var a=1;");
}

test "scan: overflow drops rather than overruns" {
    var buf: [2]Script = undefined;
    const got = scan("<script src=a.js></script><script src=b.js></script><script src=c.js></script>", &buf);
    try t.expectEqual(@as(usize, 2), got.len);
    try t.expectEqualStrings("b.js", got[1].src);
}
