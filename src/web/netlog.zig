//! One view's log of its newest requests (`net_log`, `intercept_log`): a ring
//! of fixed size, written on the browser's IO thread under a spinlock, so
//! nothing here allocates once the ring exists. No CEF, no lock of its own.

const std = @import("std");
const filter = @import("filter.zig");
const proto = @import("protocol.zig");

/// Rows a view keeps.
pub const NLOG = proto.NET_LOG_ENTRIES;

/// Main-document rows kept out of the overwrite order.
pub const DOC_PINS = 8;

/// Longest URL kept in a row: the gate's own read bound and the untrusted
/// broker's cap, so every url a request could be refused on is logged whole
/// (OAuth/SAML and tracking redirects run to several KB). A longer one keeps
/// its head and is flagged `url_cut`, reported as `url_truncated`; the VERDICT
/// always sees the full url.
pub const LOG_URL_MAX = proto.LOG_URL_MAX;
/// What every row has room for; a longer url takes one of `LONG_URLS` places,
/// whose newest owners win. A row that loses its place keeps this head.
const URL_HEAD = 512;
const LONG_URLS = 128;
/// Longest content type / status text a row keeps (`net-log-detail`).
pub const LOG_MIME_MAX = 64;
pub const LOG_STEXT_MAX = 48;

pub const LogEntry = struct {
    seq: u32 = 0,
    req_id: u64 = 0,
    start_ms: i64 = 0,
    dur_ms: u32 = 0,
    status: u16 = 0,
    size: u32 = 0,
    rtype: u8 = 0,
    blocked: bool = false,
    done: bool = false,
    /// `proto.NetReason` byte; nonzero only on blocked entries.
    reason: u8 = 0,
    /// This hop ended in a server redirect (`done` with the redirect's
    /// status); `continued` once the next hop's entry names it.
    redirect: bool = false,
    continued: bool = false,
    /// Net error the load ended with; 0 = none.
    err: i32 = 0,
    /// Seq of the hop this one continues; 0 = the request's first.
    prev_seq: u32 = 0,
    method_len: u8 = 0,
    method: [8]u8 = @splat(0),
    /// Borrows from the ring, until the row is taken for another request.
    url: []const u8 = "",
    /// `url` is only the head of the request's.
    url_cut: bool = false,
    mime_len: u8 = 0,
    mime: [LOG_MIME_MAX]u8 = @splat(0),
    stext_len: u8 = 0,
    stext: [LOG_STEXT_MAX]u8 = @splat(0),

    pub fn setResponse(e: *LogEntry, status: u16, mime: []const u8, stext: []const u8) void {
        if (status != 0) e.status = status;
        if (mime.len > 0) {
            e.mime_len = @intCast(@min(mime.len, LOG_MIME_MAX));
            @memcpy(e.mime[0..e.mime_len], mime[0..e.mime_len]);
        }
        if (stext.len > 0) {
            e.stext_len = @intCast(@min(stext.len, LOG_STEXT_MAX));
            @memcpy(e.stext[0..e.stext_len], stext[0..e.stext_len]);
        }
    }
};

/// About 0.4 MB, and up to 1 MB more once that many long urls have come by.
pub const Ring = struct {
    rows: [NLOG]LogEntry,
    /// The row the next request takes.
    next: usize,
    /// Seqs of the newest main-document rows, which are never overwritten: a
    /// navigation's own row must outlive the hundreds of subresources a busy
    /// page loads after it, or a client reading what the navigation produced
    /// finds nothing.
    docs: [DOC_PINS]u32,
    docs_w: usize,
    heads: [NLOG][URL_HEAD]u8,
    long: [LONG_URLS][LOG_URL_MAX]u8,
    /// Whose url a long place holds; null = free.
    long_row: [LONG_URLS]?u16,
    long_w: usize,

    pub fn create(gpa: std.mem.Allocator) ?*Ring {
        const self = gpa.create(Ring) catch return null;
        self.rows = @splat(.{});
        self.next = 0;
        self.docs = @splat(0);
        self.docs_w = 0;
        self.long_row = @splat(null);
        self.long_w = 0;
        return self;
    }

    /// The row for request `seq`, everything but its number, class and url
    /// still blank.
    pub fn add(self: *Ring, seq: u32, rtype: filter.RType, url: []const u8) *LogEntry {
        // Step over pinned document rows; DOC_PINS < NLOG, so a free one
        // always exists within one lap.
        var laps: usize = 0;
        while (laps < NLOG and self.pinned(&self.rows[self.next])) : (laps += 1) self.next = (self.next + 1) % NLOG;
        const i = self.next;
        self.next = (self.next + 1) % NLOG;
        if (rtype == .document) {
            self.docs[self.docs_w] = seq;
            self.docs_w = (self.docs_w + 1) % DOC_PINS;
        }
        const e = &self.rows[i];
        if (e.url.len > URL_HEAD) for (&self.long_row) |*owner| {
            if (owner.* == @as(u16, @intCast(i))) owner.* = null;
        };
        e.* = .{ .seq = seq, .rtype = @intFromEnum(rtype), .url_cut = url.len > LOG_URL_MAX };
        const head = url[0..@min(url.len, URL_HEAD)];
        @memcpy(self.heads[i][0..head.len], head);
        e.url = self.heads[i][0..head.len];
        if (url.len > URL_HEAD) {
            const place = self.longPlace();
            const kept = url[0..@min(url.len, LOG_URL_MAX)];
            @memcpy(self.long[place][0..kept.len], kept);
            self.long_row[place] = @intCast(i);
            e.url = self.long[place][0..kept.len];
        }
        return e;
    }

    fn pinned(self: *const Ring, e: *const LogEntry) bool {
        if (e.seq == 0 or e.rtype != @intFromEnum(filter.RType.document)) return false;
        return std.mem.indexOfScalar(u32, &self.docs, e.seq) != null;
    }

    /// The oldest long place not held by a pinned document, taken from its row.
    fn longPlace(self: *Ring) usize {
        comptime std.debug.assert(DOC_PINS < LONG_URLS);
        while (true) {
            const place = self.long_w;
            self.long_w = (self.long_w + 1) % LONG_URLS;
            const row = self.long_row[place] orelse return place;
            const e = &self.rows[row];
            if (self.pinned(e)) continue;
            e.url = &self.heads[row];
            e.url_cut = true;
            return place;
        }
    }

    /// The entry a request with `req_id` is currently on: its newest entry
    /// while that is still open, or ended in a redirect no later hop has taken
    /// up yet. CEF keeps the request identifier across a server redirect chain
    /// (measured on CEF 151), so a re-entry of `on_before_resource_load` that
    /// finds one IS the redirected re-issue.
    pub fn hopOf(self: *Ring, req_id: u64) ?*LogEntry {
        var best: ?*LogEntry = null;
        for (&self.rows) |*e| {
            if (e.seq == 0 or e.req_id != req_id) continue;
            if (best == null or e.seq > best.?.seq) best = e;
        }
        const e = best orelse return null;
        if (e.blocked) return null;
        if (!e.done or (e.redirect and !e.continued)) return e;
        return null;
    }

    /// The newest still-open entry of `req_id`, the one a response or
    /// completion belongs to (a redirect chain leaves several entries with the
    /// same id; the OLDEST is long finished).
    pub fn openEntry(self: *Ring, req_id: u64) ?*LogEntry {
        var best: ?*LogEntry = null;
        for (&self.rows) |*e| {
            if (e.seq == 0 or e.req_id != req_id or e.done) continue;
            if (best == null or e.seq > best.?.seq) best = e;
        }
        return best;
    }

    /// The newest hop of `req_id` that asked for `url`, refused ones aside.
    pub fn hopFor(self: *Ring, req_id: u64, url: []const u8) ?*LogEntry {
        var best: ?*LogEntry = null;
        for (&self.rows) |*e| {
            if (e.seq == 0 or e.req_id != req_id or e.blocked) continue;
            if (!std.mem.eql(u8, e.url, url[0..@min(url.len, e.url.len)])) continue;
            if (best == null or e.seq > best.?.seq) best = e;
        }
        return best;
    }

    /// The view's newest main document, while its request is still open.
    pub fn openDocument(self: *Ring) ?*LogEntry {
        const e = self.newestDocument() orelse return null;
        return if (e.done) null else e;
    }

    /// The view's newest main document, when it ended in a server redirect
    /// whose target has no row yet.
    pub fn openRedirect(self: *Ring) ?*LogEntry {
        const e = self.newestDocument() orelse return null;
        return if (e.redirect and !e.continued) e else null;
    }

    fn newestDocument(self: *Ring) ?*LogEntry {
        var best: ?*LogEntry = null;
        for (&self.rows) |*e| {
            if (e.seq == 0 or e.rtype != @intFromEnum(filter.RType.document)) continue;
            if (best == null or e.seq > best.?.seq) best = e;
        }
        return best;
    }
};

/// A copy of a ring's newest rows, to be made under the ring's lock and read
/// after it. On the heap: its text store is as large as a ring's can be.
pub const Snapshot = struct {
    rows: [NLOG]proto.NetEntry2,
    details: [NLOG]proto.NetDetail,
    method: [NLOG][8]u8,
    mime: [NLOG][LOG_MIME_MAX]u8,
    stext: [NLOG][LOG_STEXT_MAX]u8,
    n: usize,
    next_seq: u32,
    text_len: usize,
    text: [NLOG * URL_HEAD + LONG_URLS * LOG_URL_MAX]u8,

    pub fn create(gpa: std.mem.Allocator) ?*Snapshot {
        const self = gpa.create(Snapshot) catch return null;
        self.reset(0);
        return self;
    }

    pub fn reset(self: *Snapshot, since: u32) void {
        self.n = 0;
        self.text_len = 0;
        self.next_seq = since;
    }

    /// The newest `max` rows (0 = all) with seq > `since`, oldest first. Each
    /// row's text is copied once at most, which is what `text` has room for.
    pub fn take(self: *Snapshot, ring: *const Ring, since: u32, max: u16) void {
        const cap: usize = @min(@as(usize, if (max == 0) NLOG else max), NLOG);
        // From the oldest on: only a pinned document is out of order.
        for (0..NLOG) |k| {
            const e = &ring.rows[(ring.next + k) % NLOG];
            if (e.seq == 0 or e.seq <= since) continue;
            if (self.n < cap) {
                self.put(self.n, e);
                self.n += 1;
                continue;
            }
            var oldest: usize = 0;
            for (self.rows[0..self.n], 0..) |held, i| {
                if (held.entry.seq < self.rows[oldest].entry.seq) oldest = i;
            }
            if (e.seq > self.rows[oldest].entry.seq) self.put(oldest, e);
        }
    }

    /// Ascending by seq. Rows and details move together; their strings stay
    /// where the slices already point.
    pub fn sort(self: *Snapshot) void {
        var i: usize = 1;
        while (i < self.n) : (i += 1) {
            var j = i;
            while (j > 0 and self.rows[j - 1].entry.seq > self.rows[j].entry.seq) : (j -= 1) {
                std.mem.swap(proto.NetEntry2, &self.rows[j], &self.rows[j - 1]);
                std.mem.swap(proto.NetDetail, &self.details[j], &self.details[j - 1]);
            }
        }
    }

    fn put(self: *Snapshot, i: usize, e: *const LogEntry) void {
        const url = self.text[self.text_len..][0..e.url.len];
        @memcpy(url, e.url);
        self.text_len += url.len;
        @memcpy(self.method[i][0..e.method_len], e.method[0..e.method_len]);
        @memcpy(self.mime[i][0..e.mime_len], e.mime[0..e.mime_len]);
        @memcpy(self.stext[i][0..e.stext_len], e.stext[0..e.stext_len]);
        self.rows[i] = .{ .reason = e.reason, .entry = .{
            .seq = e.seq,
            .blocked = if (e.blocked) 1 else 0,
            .rtype = e.rtype,
            .done = if (e.done) 1 else 0,
            .status = e.status,
            .dur_ms = e.dur_ms,
            .size = e.size,
            .method = self.method[i][0..e.method_len],
            .url = url,
        } };
        self.details[i] = .{
            .flags = (if (e.redirect) proto.NetDetail.REDIRECT else 0) | (if (e.url_cut) proto.NetDetail.URL_TRUNCATED else 0),
            .err = e.err,
            .prev_seq = e.prev_seq,
            .mime = self.mime[i][0..e.mime_len],
            .status_text = self.stext[i][0..e.stext_len],
        };
    }
};

const t = std.testing;

fn longUrl(buf: *[LOG_URL_MAX + 100]u8, n: usize, len: usize) []const u8 {
    @memset(buf[0..len], 'a');
    _ = std.fmt.bufPrint(buf, "http://h/{d}?", .{n}) catch unreachable;
    return buf[0..len];
}

test "a url is kept whole up to LOG_URL_MAX, and a longer one is flagged, not silently cut" {
    const ring = Ring.create(t.allocator).?;
    defer t.allocator.destroy(ring);
    var buf: [LOG_URL_MAX + 100]u8 = undefined;
    for ([_]usize{ 20, URL_HEAD, URL_HEAD + 1, 3000, LOG_URL_MAX, LOG_URL_MAX + 1 }, 1..) |len, i| {
        const url = longUrl(&buf, i, len);
        const e = ring.add(@intCast(i), .document, url);
        try t.expectEqualStrings(url[0..@min(len, LOG_URL_MAX)], e.url);
        try t.expectEqual(len > LOG_URL_MAX, e.url_cut);
    }
    const snap = Snapshot.create(t.allocator).?;
    defer t.allocator.destroy(snap);
    snap.take(ring, 0, 0);
    try t.expectEqual(@as(usize, 6), snap.n);
    try t.expectEqual(@as(usize, 3000), snap.rows[3].entry.url.len);
    try t.expect(snap.details[4].flags & proto.NetDetail.URL_TRUNCATED == 0);
    try t.expect(snap.details[5].flags & proto.NetDetail.URL_TRUNCATED != 0);
}

test "of many long urls the newest and the pinned documents' stay whole, the others say they were cut" {
    const ring = Ring.create(t.allocator).?;
    defer t.allocator.destroy(ring);
    var buf: [LOG_URL_MAX + 100]u8 = undefined;
    _ = ring.add(1, .document, longUrl(&buf, 1, 4000));
    const last: u32 = 3 * NLOG;
    var seq: u32 = 2;
    while (seq <= last) : (seq += 1) _ = ring.add(seq, .image, longUrl(&buf, seq, if (seq % 2 == 0) 2000 else 40));

    const snap = Snapshot.create(t.allocator).?;
    defer t.allocator.destroy(snap);
    snap.take(ring, 0, 0);
    snap.sort();
    try t.expectEqual(NLOG, snap.n);
    try t.expectEqual(@as(u32, 1), snap.rows[0].entry.seq);
    try t.expectEqual(@as(usize, 4000), snap.rows[0].entry.url.len);
    var whole: usize = 1;
    for (snap.rows[1..], snap.details[1..], 1..) |row, detail, i| {
        try t.expectEqual(last - (NLOG - 1) + i, row.entry.seq);
        const long = row.entry.seq % 2 == 0;
        const cut = detail.flags & proto.NetDetail.URL_TRUNCATED != 0;
        // Every row's address is its own, whole or not.
        const len: usize = if (!long) 40 else if (cut) URL_HEAD else 2000;
        try t.expectEqualStrings(longUrl(&buf, row.entry.seq, len), row.entry.url);
        try t.expect(long or !cut);
        if (long and !cut) whole += 1;
        // The newest win: once one is whole, every later one is.
        if (long and whole > 1) try t.expect(!cut);
    }
    try t.expectEqual(LONG_URLS, whole);

    // The newest few, oldest first, with a cursor.
    snap.reset(0);
    snap.take(ring, last - 3, 2);
    snap.sort();
    try t.expectEqual(@as(usize, 2), snap.n);
    try t.expectEqual(last - 1, snap.rows[0].entry.seq);
    try t.expectEqual(last, snap.rows[1].entry.seq);
}
