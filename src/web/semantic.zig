//! Semantic layer bookkeeping for the browser helper: the shadow tree,
//! stable protocol ids, delta computation and the agent-facing text
//! format the `sem_*` frames of protocol.zig carry.
//!
//! CEF-FREE by construction (std only), because the whole point of the
//! design is that an engine which can only produce FULL trees still
//! yields the same deltas: the injected script re-walks the DOM and
//! sends everything it sees, and every "what changed" answer is computed
//! here. A future Servo/Ladybird helper reuses this file untouched.
//!
//! Engine-local ids (`InNode.id`) belong to one document: the injected
//! script's WeakMap counter restarts whenever a fresh V8 context is
//! created. Stable ids are allocated here, never reused within a view,
//! and CARRIED across a navigation by bottom-up subtree fingerprinting.
//! The same fingerprint match runs WITHIN a document, anchored to a
//! matched parent, so a page that rebuilds identical rows under fresh
//! DOM nodes keeps their ids instead of minting churn.
//!
//! ## Live tree vs consumed base
//!
//! `apply` folds EVERY walk (solicited or the MutationObserver's) into
//! the LIVE tree, so ids, engine-id routing and queries stay fresh —
//! but nothing is sent for a spontaneous walk. What the client has
//! actually SEEN is the separate `base` copy, advanced only by
//! `consume`: a snapshot request answers with ONE delta from the base
//! straight to the live tree, so churn that appeared and vanished in
//! between cancels out instead of being replayed revision by revision.
//! The replay is still available on request (`Mode.history`) from the
//! bounded per-revision `hist` buffer.

const std = @import("std");

/// A carry ratio below this after a navigation means the two documents
/// have little in common and a delta would be noise: send a full tree.
const carry_full_num = 1;
const carry_full_den = 4;

/// Bound on the stored per-revision replay; past it the oldest content
/// is already gone, so a marker says so instead of lying by omission.
const MAX_HISTORY = 64 * 1024;
pub const HISTORY_OVERFLOW = "... earlier changes dropped (history buffer full); ask for mode=full\n";

/// One node exactly as the injected script reports it; field names are
/// the JSON keys on the wire between helper and script.
pub const InNode = struct {
    id: u32,
    parent: u32 = 0,
    role: []const u8 = "",
    name: []const u8 = "",
    value: []const u8 = "",
    states: []const u8 = "",
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    /// Length of the untruncated name text, so truncation is visible.
    full: u32 = 0,
    /// Resolved link target (anchors only, absent otherwise). Not part
    /// of the fingerprint or the delta comparison: a href swap under
    /// identical text keeps the id, and hints/new-tab read the LIVE
    /// tree anyway.
    url: []const u8 = "",
    /// Bounded renderer-local token changed whenever an anchor's exact
    /// raw href changes, kept separate from the display URL clamp.
    guard: []const u8 = "",
};

/// A whole DOM walk; `doc` is the script's per-V8-context token, which
/// changes on every navigation and is how a new document is detected.
pub const InTree = struct {
    doc: u32 = 0,
    url: []const u8 = "",
    nodes: []const InNode = &.{},
    /// Which walk of its document this is, for `View.walk`.
    walk: u32 = 0,
};

pub const Kind = enum(u8) { full = 0, delta = 1 };

/// What a `consume` answers with. Mirrors `proto.SnapMode` values.
pub const Mode = enum(u8) { auto = 0, full = 1, history = 2 };

/// The result of consuming the view state; `text` is owned by the
/// caller.
pub const Update = struct {
    kind: Kind,
    doc_gen: u32,
    rev: u32,
    text: []u8,
    changes: usize,
    carried: usize,
};

/// One page-side reader entity before its engine-local id is rewritten
/// into this view's stable semantic identity space.
pub const InReaderEntity = struct {
    eid: u32,
    kind: []const u8 = "",
    text: []const u8 = "",
    url: []const u8 = "",
};

pub const InReader = struct {
    doc: u32,
    md: []const u8 = "",
    entities: []const InReaderEntity = &.{},
};

/// A revision-stamped reader result. Entity strings borrow from the
/// parsed page reply; only the entity slice is owned by the caller.
pub const ReaderResult = struct {
    doc_gen: u32,
    rev: u32,
    markdown: []const u8,
    entities: []ReaderEntity,
};

pub const ReaderEntity = struct {
    id: u32,
    guard: u64,
    kind: []const u8,
    text: []const u8,
    url: []const u8,
};

/// A node of the live tree.
const Node = struct {
    sid: u32,
    eid: u32,
    parent_sid: u32,
    depth: u16,
    role: []u8,
    name: []u8,
    value: []u8,
    states: []u8,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    /// Untruncated name length and the number of characters actually
    /// sent — the per-node verbosity state the no-duplicates rule needs.
    full: u32,
    sent: u32,
    fp: u64,
    nchildren: u32,
    /// Resolved link target; empty for everything but anchors.
    url: []u8,
    guard: []u8,
};

/// A node as the CLIENT last received it: enough to diff against, to
/// describe a removal, and to recognise a node that LEFT the tree and
/// came back unchanged (`present` false = seen earlier, gone since).
const BaseNode = struct {
    sid: u32,
    parent_sid: u32,
    role: []u8,
    name: []u8,
    value: []u8,
    states: []u8,
    present: bool,
    /// Document generation the node was last present in; absent
    /// entries older than the previous document are purged.
    doc_gen: u32,
};

/// Absent base entries kept for a long-lived document before the
/// oldest are dropped; past this a restored node reads as added.
const ABSENT_CAP = 20_000;

/// How a live node compares with the client's copy of it.
const Cls = enum { add, same, mod, restored, restored_mod };

/// A subtree a coalesced delta is bounded to, as the live index range
/// of `root_sid` (`View.subtreeOf`).
const Bound = struct { root_sid: u32, lo: usize, hi: usize };

/// Where a scope id stands when a scoped answer is rendered; the scope
/// line (`writeScopeLine`) names it, and `mcp_web.zig` parses it back.
pub const ScopeState = enum { live, replaced, ancestor, gone };

/// A scoped follow-up: `sid` is the subtree the text describes (the
/// root, its replacement or its ancestor), 0 for the whole page.
pub const ScopedUpdate = struct {
    kind: Kind,
    state: ScopeState,
    sid: u32,
    text: []u8,
};

/// Roles whose text is an announcement (ARIA live regions): what
/// heads every delta when it changed, wherever it sits on the page.
pub const LIVE_ROLES = [_][]const u8{ "alert", "status", "log" };

/// Bytes of one live region's text on its `live:` line.
const LIVE_TEXT_MAX = 300;

pub fn isLiveRole(role: []const u8) bool {
    for (LIVE_ROLES) |r| {
        if (std.mem.eql(u8, r, role)) return true;
    }
    return false;
}

/// A live region's text: the names in its subtree, in document order,
/// joined by " / " and skipping one its predecessors already contain
/// (a text role's name IS its content, so a parent repeats its
/// children). Cut on a UTF-8 boundary with "..." when it overflows.
fn liveText(buf: *[LIVE_TEXT_MAX]u8, nodes: []const Node) []const u8 {
    const ellipsis = "...";
    const cap = buf.len - ellipsis.len;
    var len: usize = 0;
    for (nodes) |nd| {
        if (nd.name.len == 0 or std.mem.indexOf(u8, buf[0..len], nd.name) != null) continue;
        const sep: []const u8 = if (len == 0) "" else " / ";
        for ([_][]const u8{ sep, nd.name }) |part| {
            if (len + part.len <= cap) {
                @memcpy(buf[len..][0..part.len], part);
                len += part.len;
                continue;
            }
            var keep = cap - len;
            while (keep > 0 and (part[keep] & 0xC0) == 0x80) keep -= 1;
            @memcpy(buf[len..][0..keep], part[0..keep]);
            len += keep;
            @memcpy(buf[len..][0..ellipsis.len], ellipsis);
            return buf[0 .. len + ellipsis.len];
        }
    }
    return buf[0..len];
}

/// The machine prefixes of a scope line; `mcp_web.zig` parses exactly
/// these (anything after them is page text and never read back).
pub const SCOPE_REPLACED_FMT = "scope [{d}] replaced by [{d}]";
pub const SCOPE_ANCESTOR_FMT = "scope [{d}] gone, ancestor [{d}]";
pub const SCOPE_GONE_FMT = "scope [{d}] gone";

/// The second line of a scoped answer whose root did not survive: what
/// happened to it, what the client last saw there and what follows.
/// Nothing for a live root. `delta`: the answer goes on to show what
/// changed (an action's follow-up) rather than nothing (an explicit
/// scoped snapshot, which never widens itself).
fn writeScopeLine(w: *std.Io.Writer, root_sid: u32, res: View.Resolved, delta: bool) !void {
    switch (res.state) {
        .live => return,
        .replaced => try w.print(SCOPE_REPLACED_FMT, .{ root_sid, res.sid }),
        .ancestor => try w.print(SCOPE_ANCESTOR_FMT, .{ root_sid, res.sid }),
        .gone => try w.print(SCOPE_GONE_FMT, .{root_sid}),
    }
    if (res.was_role.len != 0) {
        try w.print("; it was {s}", .{res.was_role});
        if (res.was_name.len != 0) try w.print(" \"{s}\"", .{res.was_name});
    }
    switch (res.state) {
        .live => unreachable,
        .replaced => try w.writeAll("; showing the replacement\n"),
        .ancestor => if (delta)
            try w.writeAll("; showing what changed under the ancestor\n")
        else
            try w.print("; nothing shown: snapshot scope [{d}] or the whole page\n", .{res.sid}),
        .gone => try w.writeAll(if (delta)
            "; showing what changed on the page\n"
        else
            "; nothing shown: snapshot the whole page\n"),
    }
}

pub const ScopeLine = struct { state: ScopeState, sid: u32 };

/// Read a scope line back: what became of `root_sid` and the node the
/// answer shows (0 when gone). Null when `line` is not a scope line
/// about that root. Only the fixed prefix is read; page text follows.
pub fn parseScopeLine(line: []const u8, root_sid: u32) ?ScopeLine {
    var buf: [32]u8 = undefined;
    const head = std.fmt.bufPrint(&buf, "scope [{d}] ", .{root_sid}) catch return null;
    if (!std.mem.startsWith(u8, line, head)) return null;
    const rest = line[head.len..];
    const Prefix = struct { text: []const u8, state: ScopeState };
    for ([_]Prefix{
        .{ .text = "replaced by [", .state = .replaced },
        .{ .text = "gone, ancestor [", .state = .ancestor },
    }) |p| {
        if (!std.mem.startsWith(u8, rest, p.text)) continue;
        const tail = rest[p.text.len..];
        const end = std.mem.indexOfScalar(u8, tail, ']') orelse return null;
        const sid = std.fmt.parseInt(u32, tail[0..end], 10) catch return null;
        return .{ .state = p.state, .sid = sid };
    }
    if (std.mem.startsWith(u8, rest, "gone")) return .{ .state = .gone, .sid = 0 };
    return null;
}

test "parseScopeLine reads back every scope line format" {
    var buf: [96]u8 = undefined;
    const rep = try std.fmt.bufPrint(&buf, SCOPE_REPLACED_FMT ++ "; it was region \"x ] y\"", .{ 4, 312 });
    try std.testing.expectEqual(ScopeLine{ .state = .replaced, .sid = 312 }, parseScopeLine(rep, 4).?);
    const anc = try std.fmt.bufPrint(&buf, SCOPE_ANCESTOR_FMT, .{ 1478, 12 });
    try std.testing.expectEqual(ScopeLine{ .state = .ancestor, .sid = 12 }, parseScopeLine(anc, 1478).?);
    const gone = try std.fmt.bufPrint(&buf, SCOPE_GONE_FMT ++ "; showing", .{9});
    try std.testing.expectEqual(ScopeLine{ .state = .gone, .sid = 0 }, parseScopeLine(gone, 9).?);
    // Another root's line, or a page's text, is not a scope line.
    try std.testing.expect(parseScopeLine(anc, 147) == null);
    try std.testing.expect(parseScopeLine("[5] cell \"scope [4] gone\"", 4) == null);
}

/// `text` with the delta-flavoured scope line after its header line.
fn spliceScopeLine(w: *std.Io.Writer, text: []const u8, root_sid: u32, res: View.Resolved) !void {
    const nl = if (std.mem.indexOfScalar(u8, text, '\n')) |i| i + 1 else text.len;
    try w.writeAll(text[0..nl]);
    try writeScopeLine(w, root_sid, res, true);
    try w.writeAll(text[nl..]);
}

/// Parse a walk emitted by the injected script.
pub fn parseTree(gpa: std.mem.Allocator, json: []const u8) !std.json.Parsed(InTree) {
    return std.json.parseFromSlice(InTree, gpa, json, .{ .ignore_unknown_fields = true });
}

/// The shadow tree of one protocol view.
/// The exact header a query answers with when its root id is not in the
/// live tree; `mcp_web.zig` anchors its unknown-id detection on it, so
/// the two must never drift.
pub const QUERY_UNKNOWN_ID_FMT = "query {s} [{d}] unknown id";

pub const View = struct {
    gpa: std.mem.Allocator,
    nodes: std.ArrayList(Node) = .empty,
    doc_gen: u32 = 0,
    rev: u32 = 0,
    next_sid: u32 = 1,
    /// The script's context token for the document the shadow holds.
    doc_token: u32 = 0,
    url: []u8 = &.{},
    has_tree: bool = false,
    /// `InTree.walk` of the walk last applied: what the page compares with
    /// its own count, so a walk that got lost is asked for again.
    walk: u32 = 0,
    /// Engine-local id -> stable id for the CURRENT document, kept for
    /// the document's lifetime rather than only while the node is in
    /// the tree: an element a modal makes inert (aria-hidden) leaves
    /// the walk and comes back as the same element, and must keep its
    /// id instead of reading as removed-then-added.
    eid_sids: std.AutoHashMap(u32, u32),
    /// The PREVIOUS document's final tree, kept as carry candidates for
    /// every walk of the new document (not only its first): an app
    /// that renders its shell a moment after the context is created
    /// has nothing else to carry from. `prev_used` marks claimed nodes
    /// so two look-alikes cannot inherit one id.
    prev: std.ArrayList(Node) = .empty,
    prev_used: []bool = &.{},

    /// The tree as last CONSUMED (sent to the client); the diff base.
    base: std.ArrayList(BaseNode) = .empty,
    base_rev: u32 = 0,
    base_doc_gen: u32 = 0,
    base_ok: bool = false,
    /// Rendered per-revision deltas since the last consume, oldest
    /// first — today's replay, kept for `Mode.history`.
    hist: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator) View {
        return .{ .gpa = gpa, .eid_sids = std.AutoHashMap(u32, u32).init(gpa) };
    }

    pub fn deinit(self: *View) void {
        for (self.nodes.items) |*n| self.freeNode(n);
        self.nodes.deinit(self.gpa);
        self.dropPrev();
        self.eid_sids.deinit();
        for (self.base.items) |*b| self.freeBase(b);
        self.base.deinit(self.gpa);
        self.hist.deinit(self.gpa);
        if (self.url.len != 0) self.gpa.free(self.url);
        self.url = &.{};
    }

    fn dropPrev(self: *View) void {
        for (self.prev.items) |*n| self.freeNode(n);
        self.prev.deinit(self.gpa);
        self.prev = .empty;
        if (self.prev_used.len != 0) self.gpa.free(self.prev_used);
        self.prev_used = &.{};
    }

    /// Forget the current document without reusing its stable ids or
    /// document generation when the browser later produces a new one.
    pub fn invalidateDocument(self: *View) void {
        const next_sid = self.next_sid;
        const doc_gen = self.doc_gen;
        const gpa = self.gpa;
        self.deinit();
        self.* = init(gpa);
        self.next_sid = next_sid;
        self.doc_gen = doc_gen;
    }

    fn freeNode(self: *View, n: *Node) void {
        self.gpa.free(n.role);
        self.gpa.free(n.name);
        self.gpa.free(n.value);
        self.gpa.free(n.states);
        self.gpa.free(n.url);
        self.gpa.free(n.guard);
    }

    fn freeBase(self: *View, b: *BaseNode) void {
        self.gpa.free(b.role);
        self.gpa.free(b.name);
        self.gpa.free(b.value);
        self.gpa.free(b.states);
    }

    /// Engine-local id backing `sid`, for routing an action to the
    /// script; 0 when the id is not in the live tree. A truncation
    /// marker (role `more`) answers 0 too: no element exists behind
    /// it, so acting on one must refuse as "unknown id" rather than
    /// as a missing box.
    pub fn eidFor(self: *const View, sid: u32) u32 {
        for (self.nodes.items) |n| {
            if (n.sid == sid) return if (std.mem.eql(u8, n.role, "more")) 0 else n.eid;
        }
        return 0;
    }

    /// Role and name behind `sid`, so an action result can say WHAT it
    /// resolved to rather than only where it clicked. Slices borrow the
    /// live tree: use before the next apply.
    pub fn describe(self: *const View, sid: u32) ?struct { role: []const u8, name: []const u8 } {
        for (self.nodes.items) |n| {
            if (n.sid == sid) return .{ .role = n.role, .name = n.name };
        }
        return null;
    }

    /// Stable id of an engine-local id, or 0 when unseen.
    pub fn sidFor(self: *const View, eid: u32) u32 {
        for (self.nodes.items) |n| {
            if (n.eid == eid) return n.sid;
        }
        return 0;
    }

    /// Give each element in an eval result (`{"__kind":"node","eid":N,...}`,
    /// `nodeRef` in semantic.js) the stable id `sem_act` takes, or null for one
    /// the current tree does not hold; null when there is none. A quote inside
    /// a JSON string is escaped, so the marker is never part of one, and a
    /// result of megabytes needs no tree.
    pub fn rewriteNodeRefs(self: *const View, gpa: std.mem.Allocator, json: []const u8) !?[]u8 {
        const marker = "{\"__kind\":\"node\",\"eid\":";
        var at = std.mem.indexOf(u8, json, marker) orelse return null;
        var out: std.Io.Writer.Allocating = try .initCapacity(gpa, json.len + 256);
        errdefer out.deinit();
        const w = &out.writer;
        var done: usize = 0;
        while (true) {
            const digits = at + marker.len;
            const end = std.mem.indexOfNonePos(u8, json, digits, "0123456789") orelse json.len;
            const eid = std.fmt.parseInt(u32, json[digits..end], 10) catch 0;
            const sid = if (eid != 0) self.sidFor(eid) else 0;
            try w.writeAll(json[done..at]);
            if (sid != 0) {
                try w.print("{{\"semantic_id\":{d}", .{sid});
                // The row it sits in, so a caller can fall back to web_act
                // within_text instead of an index when the page re-renders
                // the element before the act.
                if (self.describeContext(sid)) |cx| {
                    const context = try std.fmt.allocPrint(gpa, "{s} \"{s}\"", .{ cx.role, cx.name });
                    defer gpa.free(context);
                    try w.print(",\"context\":{f}", .{std.json.fmt(context, .{})});
                }
            } else try w.writeAll("{\"semantic_id\":null,\"note\":\"this element is not in the current snapshot; take a web_snapshot to act on it\"");
            done = end;
            at = std.mem.indexOfPos(u8, json, end, marker) orelse break;
        }
        try w.writeAll(json[done..]);
        return try out.toOwnedSlice();
    }

    pub fn count(self: *const View) usize {
        return self.nodes.items.len;
    }

    /// Rewrite a page-side reader reply into stable ids from the live
    /// shadow tree. A reply from any other document is stale and refused.
    pub fn readerResult(self: *const View, gpa: std.mem.Allocator, in: InReader) !ReaderResult {
        if (!self.has_tree or in.doc != self.doc_token) return error.StaleReaderDocument;
        var entities: std.ArrayList(ReaderEntity) = .empty;
        defer entities.deinit(gpa);
        try entities.ensureTotalCapacity(gpa, in.entities.len);
        for (in.entities) |entity| {
            const sid = self.sidFor(entity.eid);
            if (sid == 0) continue;
            entities.appendAssumeCapacity(.{
                .id = sid,
                .guard = self.actionGuard(sid),
                .kind = entity.kind,
                .text = entity.text,
                .url = entity.url,
            });
        }
        return .{
            .doc_gen = self.doc_gen,
            .rev = self.rev,
            .markdown = in.md,
            .entities = try gpa.dupe(ReaderEntity, entities.items),
        };
    }

    pub fn revisionMatches(self: *const View, doc_gen: u32, rev: u32) bool {
        return self.has_tree and self.doc_gen == doc_gen and self.rev == rev;
    }

    /// Action-sensitive identity for a stable id. Unlike the ordinary
    /// semantic fingerprint this includes a link's resolved target, so
    /// an href swap cannot pass a reader action guard.
    pub fn actionGuard(self: *const View, sid: u32) u64 {
        const nd = self.findSid(sid) orelse return 0;
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&nd.eid));
        h.update(nd.role);
        h.update(nd.name);
        h.update(nd.value);
        h.update(nd.url);
        h.update(nd.guard);
        return h.final();
    }

    /// Fold one walk into the LIVE tree. Nothing is rendered for the
    /// wire here: `consume` does that against the base on request. The
    /// per-revision delta is appended to the bounded `hist` buffer so
    /// `Mode.history` can still replay it.
    ///
    /// `rev` advances only when the walk actually changed something (or
    /// switched documents) — a re-walk of an unchanged page is free,
    /// which is also what lets a rev-polling idle wait settle.
    pub fn apply(self: *View, in: InTree) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const n = in.nodes.len;
        errdefer self.walk = 0;
        self.walk = in.walk;
        const new_doc = !self.has_tree or in.doc != self.doc_token;

        // Index the walk by engine-local id: parents are referenced by
        // id and, being a document-order walk, always precede children.
        var by_eid = std.AutoHashMap(u32, usize).init(arena);
        for (in.nodes, 0..) |nd, i| try by_eid.put(nd.id, i);

        const parents = try arena.alloc(usize, n); // n = no parent
        const depths = try arena.alloc(u16, n);
        const nkids = try arena.alloc(u32, n);
        @memset(nkids, 0);
        for (in.nodes, 0..) |nd, i| {
            const p = by_eid.get(nd.parent);
            if (p != null and p.? < i) {
                parents[i] = p.?;
                depths[i] = depths[p.?] +| 1;
                nkids[p.?] += 1;
            } else {
                parents[i] = n;
                depths[i] = 0;
            }
        }

        const fps = try arena.alloc(u64, n);
        try fingerprints(arena, in.nodes, parents, fps);

        // A new document retires the live tree into the carry pool: the
        // old document's nodes stay pairable for every walk of the new
        // one, and its engine-id bindings are meaningless now.
        if (new_doc and self.has_tree) {
            self.dropPrev();
            self.prev = self.nodes;
            self.nodes = .empty;
            self.prev_used = try self.gpa.alloc(bool, self.prev.items.len);
            @memset(self.prev_used, false);
            self.eid_sids.clearRetainingCapacity();
        }
        // What the delta is computed against: the tree the client's
        // ids currently name (the pool, on the first walk of a new
        // document).
        const old_nodes: []const Node = if (new_doc) self.prev.items else self.nodes.items;

        // Stable-id assignment.
        const sids = try arena.alloc(u32, n);
        @memset(sids, 0);
        var carried: usize = 0;
        if (!new_doc) {
            for (in.nodes, 0..) |nd, i| sids[i] = self.eid_sids.get(nd.id) orelse 0;
            // Fresh DOM nodes with old content: a re-render of the same
            // rows must keep their ids (anchored, so it cannot pair a
            // node into a different part of the page).
            if (self.has_tree) _ = try self.carryIntraDoc(arena, in.nodes, parents, fps, sids);
        }
        if (self.prev.items.len != 0) {
            carried = try self.carrySubtrees(arena, in.nodes, parents, fps, sids);
        }
        // One id names one element per walk. A hidden element whose id
        // was meanwhile carried to a re-rendered look-alike, then both
        // show up together: the first in document order keeps the id.
        var claimed = std.AutoHashMap(u32, void).init(arena);
        for (sids) |*s| {
            if (s.* == 0) continue;
            const gop = try claimed.getOrPut(s.*);
            if (gop.found_existing) s.* = 0;
        }
        for (sids) |*s| {
            if (s.* != 0) continue;
            s.* = self.next_sid;
            self.next_sid += 1;
        }
        for (in.nodes, 0..) |nd, i| try self.eid_sids.put(nd.id, sids[i]);

        // Delta records, captured against the OLD live tree before it
        // goes.
        var added: std.ArrayList(usize) = .empty; // index into in.nodes
        var changed: std.ArrayList(Change) = .empty;
        var removed: std.ArrayList(Gone) = .empty;
        var carry_lo: u32 = 0;
        var carry_hi: u32 = 0;

        var old_by_sid = std.AutoHashMap(u32, usize).init(arena);
        for (old_nodes, 0..) |o, j| try old_by_sid.put(o.sid, j);

        for (in.nodes, 0..) |nd, i| {
            const oj = old_by_sid.get(sids[i]);
            if (oj == null) {
                try added.append(arena, i);
                continue;
            }
            const o = old_nodes[oj.?];
            if (new_doc) {
                if (carry_lo == 0 or sids[i] < carry_lo) carry_lo = sids[i];
                if (sids[i] > carry_hi) carry_hi = sids[i];
            }
            var ch = Change{ .index = i, .sid = sids[i] };
            ch.role = !std.mem.eql(u8, o.role, nd.role);
            ch.name = !std.mem.eql(u8, o.name, nd.name);
            ch.value = !std.mem.eql(u8, o.value, nd.value);
            ch.states = !std.mem.eql(u8, o.states, nd.states);
            if (ch.role or ch.name or ch.value or ch.states) try changed.append(arena, ch);
        }
        for (old_nodes) |o| {
            if (claimed.contains(o.sid)) continue;
            try removed.append(arena, .{
                .sid = o.sid,
                .role = try arena.dupe(u8, o.role),
                .name = try arena.dupe(u8, o.name),
            });
        }

        const changes = added.items.len + changed.items.len + removed.items.len;
        const from_rev = self.rev;
        if (changes != 0 or new_doc) self.rev += 1;
        if (new_doc) {
            self.doc_gen += 1;
            self.doc_token = in.doc;
        }
        const new_url = try self.gpa.dupe(u8, in.url);
        if (self.url.len != 0) self.gpa.free(self.url);
        self.url = new_url;

        // Swap the live tree in even when nothing changed: the walk may
        // carry fresh engine ids for identical content, and actions
        // route through them.
        const fresh = try self.buildNodes(in, sids, parents, depths, nkids, fps, n);
        for (self.nodes.items) |*old| self.freeNode(old);
        self.nodes.deinit(self.gpa);
        self.nodes = fresh;
        self.has_tree = true;

        if (changes == 0 and !new_doc) return;

        // Append this revision to the replay buffer. A navigation that
        // carried too little (or a delta as large as the tree) restates
        // the world, exactly as the old per-walk push did.
        var fold_full = false;
        if (new_doc and carried * carry_full_den < n * carry_full_num) {
            fold_full = true;
        } else if (n != 0 and changes >= n) {
            fold_full = true;
        }
        const text = if (fold_full)
            try self.renderFull()
        else
            try self.renderDelta(from_rev, in.nodes, sids, added.items, changed.items, removed.items, if (new_doc) carried else 0, carry_lo, carry_hi);
        defer self.gpa.free(text);
        if (fold_full) self.hist.clearRetainingCapacity();
        if (self.hist.items.len + text.len <= MAX_HISTORY) {
            try self.hist.appendSlice(self.gpa, text);
        } else if (!std.mem.endsWith(u8, self.hist.items, HISTORY_OVERFLOW)) {
            try self.hist.appendSlice(self.gpa, HISTORY_OVERFLOW);
        }
    }

    /// Render what the client is owed and advance the base to the live
    /// tree. `auto` is ONE coalesced delta base->live (never a replay of
    /// intermediate revisions); `history` is the stored replay;
    /// `full` — and any state where the client has never consumed this
    /// view — restates the whole tree.
    pub fn consume(self: *View, mode: Mode) !Update {
        var kind: Kind = .full;
        var text: ?[]u8 = null;
        errdefer if (text) |t| self.gpa.free(t);
        var changes: usize = self.nodes.items.len;
        var carried: usize = 0;

        if (mode != .full and self.base_ok) {
            switch (mode) {
                .history => {
                    kind = .delta;
                    text = if (self.hist.items.len != 0)
                        try self.gpa.dupe(u8, self.hist.items)
                    else
                        try std.fmt.allocPrint(self.gpa, "delta rev {d}->{d}\n", .{ self.base_rev, self.rev });
                    changes = 0;
                },
                else => {
                    const co = try self.renderCoalesced(null);
                    self.gpa.free(co.live);
                    changes = co.changes;
                    carried = co.carried;
                    if (!co.full) {
                        kind = .delta;
                        text = co.text;
                    } else {
                        self.gpa.free(co.text);
                    }
                },
            }
        }
        const out = text orelse try self.renderFull();
        try self.commitBase();
        return .{
            .kind = kind,
            .doc_gen = self.doc_gen,
            .rev = self.rev,
            .text = out,
            .changes = changes,
            .carried = carried,
        };
    }

    /// Advance the base to the live tree and drop the replay: the
    /// client is now up to date with everything before this point.
    /// Entries for nodes that LEFT the tree are kept (marked absent)
    /// so a node that comes back unchanged is recognised as restored
    /// rather than re-sent; they are purged once a document older than
    /// the previous one, or past `ABSENT_CAP`.
    fn commitBase(self: *View) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        var index = try self.baseIndex(arena_state.allocator());
        for (self.base.items) |*b| b.present = false;
        for (self.nodes.items) |nd| try self.upsertBase(&index, nd);
        try self.purgeAbsent();
        self.base_rev = self.rev;
        self.base_doc_gen = self.doc_gen;
        self.base_ok = true;
        self.hist.clearRetainingCapacity();
    }

    /// sid -> position in `base`, so a commit is linear in the tree.
    fn baseIndex(self: *const View, arena: std.mem.Allocator) !std.AutoHashMap(u32, usize) {
        var index = std.AutoHashMap(u32, usize).init(arena);
        for (self.base.items, 0..) |b, i| try index.put(b.sid, i);
        return index;
    }

    fn upsertBase(self: *View, index: *std.AutoHashMap(u32, usize), nd: Node) !void {
        const role = try self.gpa.dupe(u8, nd.role);
        errdefer self.gpa.free(role);
        const name = try self.gpa.dupe(u8, nd.name);
        errdefer self.gpa.free(name);
        const value = try self.gpa.dupe(u8, nd.value);
        errdefer self.gpa.free(value);
        const states = try self.gpa.dupe(u8, nd.states);
        errdefer self.gpa.free(states);
        const entry = BaseNode{
            .sid = nd.sid,
            .parent_sid = nd.parent_sid,
            .role = role,
            .name = name,
            .value = value,
            .states = states,
            .present = true,
            .doc_gen = self.doc_gen,
        };
        if (index.get(nd.sid)) |i| {
            self.freeBase(&self.base.items[i]);
            self.base.items[i] = entry;
            return;
        }
        try index.put(nd.sid, self.base.items.len);
        try self.base.append(self.gpa, entry);
    }

    fn purgeAbsent(self: *View) !void {
        var absent: usize = 0;
        for (self.base.items) |b| {
            if (!b.present) absent += 1;
        }
        var keep: std.ArrayList(BaseNode) = .empty;
        errdefer keep.deinit(self.gpa);
        try keep.ensureTotalCapacity(self.gpa, self.base.items.len);
        // The list is in first-seen order, so dropping from the front
        // drops the oldest absent entries first.
        var over = absent -| ABSENT_CAP;
        for (self.base.items) |*b| {
            const stale = !b.present and b.doc_gen + 1 < self.doc_gen;
            if (stale or (!b.present and over > 0)) {
                if (!stale) over -= 1;
                self.freeBase(b);
                continue;
            }
            keep.appendAssumeCapacity(b.*);
        }
        self.base.deinit(self.gpa);
        self.base = keep;
    }

    /// A scoped snapshot: the subtree under `root_sid` rendered in
    /// full, and the base advanced for THAT subtree only — the caller
    /// saw those nodes, not the rest of the page, so a later delta
    /// still reports everything outside it. A root that left the tree
    /// is resolved (`resolveScope`): a unique replacement is rendered
    /// instead, anything else answers the header and the scope line
    /// only and consumes nothing — never the whole page.
    pub fn consumeScoped(self: *View, root_sid: u32) ![]u8 {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const res = try self.resolveScope(arena, root_sid);
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        const w = &out.writer;
        const shown = if (res.state == .live or res.state == .replaced) res.sid else root_sid;
        try w.print("doc {d} rev {d} url {s} scope [{d}]\n", .{ self.doc_gen, self.rev, self.url, shown });
        try writeScopeLine(w, root_sid, res, false);
        if (res.state != .live and res.state != .replaced) return self.gpa.dupe(u8, out.written());

        const b = self.subtreeOf(res.sid).?;
        try self.writeSubtree(w, b);
        try self.commitSubtree(b, &.{});
        if (res.state == .replaced) try self.markAbsentUnder(root_sid);
        // `base_ok` is left alone: a first-ever consume that is scoped
        // has not shown the rest of the page, and the next unscoped
        // snapshot restates it in full through that gate.
        return self.gpa.dupe(u8, out.written());
    }

    /// The scoped follow-up of an action: what changed under `root_sid`
    /// since the caller last saw it, as a coalesced delta (or the
    /// subtree in full when the delta would not be shorter), headed by
    /// every live region (`LIVE_ROLES`) that changed ANYWHERE on the
    /// page — a toast outside the scope is usually the action's answer.
    /// A root that left the tree is resolved rather than dropped: a
    /// unique replacement is diffed instead, else the nearest surviving
    /// ancestor, else (or when that is the document) the whole page's
    /// ordinary delta. The scope line says which.
    pub fn consumeScopedDelta(self: *View, root_sid: u32) !ScopedUpdate {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const res = try self.resolveScope(arena, root_sid);
        const bound: ?Bound = if (res.sid != 0) self.subtreeOf(res.sid) else null;
        // An ancestor that is a document root bounds nothing: the page's
        // own delta handles a document change, which a bounded one cannot.
        const whole = bound == null or (res.state == .ancestor and self.nodes.items[bound.?.lo].depth == 0);
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        if (whole) {
            const up = try self.consume(.auto);
            defer self.gpa.free(up.text);
            try spliceScopeLine(&out.writer, up.text, root_sid, res);
            return .{ .kind = up.kind, .state = res.state, .sid = res.sid, .text = try self.gpa.dupe(u8, out.written()) };
        }
        const co = try self.renderCoalesced(bound.?);
        defer self.gpa.free(co.live);
        defer self.gpa.free(co.text);
        try spliceScopeLine(&out.writer, co.text, root_sid, res);
        const text = try self.gpa.dupe(u8, out.written());
        errdefer self.gpa.free(text);
        try self.commitSubtree(bound.?, co.live);
        if (res.state == .replaced) try self.markAbsentUnder(root_sid);
        return .{ .kind = if (co.full) .full else .delta, .state = res.state, .sid = res.sid, .text = text };
    }

    const Resolved = struct {
        state: ScopeState,
        /// The node the answer is about: the root itself, its
        /// replacement or its ancestor; 0 when nothing survived.
        sid: u32,
        /// What the client last saw at the lost root, when it saw it.
        was_role: []const u8 = "",
        was_name: []const u8 = "",
    };

    /// Where a scope id stands in the live tree. A lost root's
    /// REPLACEMENT is a live node the client has never seen with the
    /// same role and non-empty name, and only a unique one counts — a
    /// server re-render of a region mints fresh ids for identical-role
    /// content, and two candidates would be a guess.
    fn resolveScope(self: *const View, arena: std.mem.Allocator, root_sid: u32) !Resolved {
        if (self.findSid(root_sid) != null) return .{ .state = .live, .sid = root_sid };
        const base_by_sid = try self.baseIndex(arena);
        const bi = base_by_sid.get(root_sid) orelse return .{ .state = .gone, .sid = 0 };
        const was = self.base.items[bi];
        var res = Resolved{ .state = .gone, .sid = 0, .was_role = was.role, .was_name = was.name };
        if (was.name.len != 0) {
            var match: u32 = 0;
            var matches: usize = 0;
            for (self.nodes.items) |nd| {
                if (!std.mem.eql(u8, nd.role, was.role) or !std.mem.eql(u8, nd.name, was.name)) continue;
                if (base_by_sid.get(nd.sid)) |j| {
                    if (self.base.items[j].present) continue;
                }
                match = nd.sid;
                matches += 1;
            }
            if (matches == 1) {
                res.state = .replaced;
                res.sid = match;
                return res;
            }
        }
        var cur = was.parent_sid;
        var guard: usize = 0;
        while (cur != 0 and guard < 512) : (guard += 1) {
            if (self.findSid(cur) != null) {
                res.state = .ancestor;
                res.sid = cur;
                return res;
            }
            const pi = base_by_sid.get(cur) orelse break;
            cur = self.base.items[pi].parent_sid;
        }
        return res;
    }

    /// The live index range of `sid`'s subtree: the walk is a preorder,
    /// so a subtree is the node plus every following deeper node.
    fn subtreeOf(self: *const View, sid: u32) ?Bound {
        for (self.nodes.items, 0..) |nd, i| {
            if (nd.sid != sid) continue;
            var hi = i + 1;
            while (hi < self.nodes.items.len and self.nodes.items[hi].depth > nd.depth) hi += 1;
            return .{ .root_sid = sid, .lo = i, .hi = hi };
        }
        return null;
    }

    fn writeSubtree(self: *const View, w: *std.Io.Writer, b: Bound) !void {
        try writeListing(self.gpa, w, self.nodes.items[b.lo..b.hi], self.nodes.items[b.lo].depth);
    }

    /// Whether a base entry sat under `root_sid` by the base's own
    /// parent chain (the client's view of the tree, not the live one).
    fn baseUnder(self: *const View, index: *const std.AutoHashMap(u32, usize), b: BaseNode, root_sid: u32) bool {
        var cur = b.parent_sid;
        var guard: usize = 0;
        while (cur != 0 and guard < 512) : (guard += 1) {
            if (cur == root_sid) return true;
            const bi = index.get(cur) orelse return false;
            cur = self.base.items[bi].parent_sid;
        }
        return false;
    }

    /// Advance the base for one subtree, plus the live regions a delta
    /// listed outside it: the client saw those and nothing else.
    fn commitSubtree(self: *View, b: Bound, live: []const u32) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var in_scope = std.AutoHashMap(u32, void).init(arena);
        for (self.nodes.items[b.lo..b.hi]) |nd| try in_scope.put(nd.sid, {});
        var base_by_sid = try self.baseIndex(arena);
        // Base nodes that sat under the root and are no longer live in
        // the subtree are absent now.
        for (self.base.items) |*bn| {
            if (!bn.present or in_scope.contains(bn.sid)) continue;
            if (self.baseUnder(&base_by_sid, bn.*, b.root_sid)) bn.present = false;
        }
        for (self.nodes.items[b.lo..b.hi]) |nd| try self.upsertBase(&base_by_sid, nd);
        for (live) |sid| {
            const lb = self.subtreeOf(sid) orelse continue;
            if (lb.lo >= b.lo and lb.hi <= b.hi) continue;
            for (self.nodes.items[lb.lo..lb.hi]) |nd| try self.upsertBase(&base_by_sid, nd);
        }
    }

    /// The client was told `root_sid` is gone: its whole base subtree
    /// is absent, so the next delta does not report it again.
    fn markAbsentUnder(self: *View, root_sid: u32) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const index = try self.baseIndex(arena_state.allocator());
        for (self.base.items) |*bn| {
            if (bn.sid == root_sid or self.baseUnder(&index, bn.*, root_sid)) bn.present = false;
        }
    }

    /// `live` holds the live-region roots the delta listed (gpa-owned),
    /// so a bounded commit can advance them too.
    const Coalesced = struct { text: []u8, changes: usize, carried: usize, full: bool, live: []u32 };

    /// Whether the client's copy of a node still describes the live one.
    fn sameContent(b: BaseNode, nd: Node) bool {
        return std.mem.eql(u8, b.role, nd.role) and std.mem.eql(u8, b.name, nd.name) and
            std.mem.eql(u8, b.value, nd.value) and std.mem.eql(u8, b.states, nd.states);
    }

    /// One delta from the base straight to the live tree. Falls back to
    /// a full restatement (`full = true`, text still owned) when a
    /// document change carried too little or the delta would not be
    /// shorter than the tree itself.
    ///
    /// A node the client saw earlier, then lost (a modal made it
    /// inert, a route hid it), then got back UNCHANGED is not re-sent:
    /// its subtree root is named on one `restored unchanged:` line.
    /// Removals are folded to subtree roots with a descendant count,
    /// and a superseded document's nodes to a single count — the
    /// client is never handed a page it has already left.
    ///
    /// With a `bound` only that subtree is diffed (removals by the
    /// base's own parent chain), and the full fallback is the subtree.
    /// Either way, once the client holds a base, every live region that
    /// changed anywhere on the page heads the text as a `live:` line.
    fn renderCoalesced(self: *View, bound: ?Bound) !Coalesced {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var base_by_sid = std.AutoHashMap(u32, usize).init(arena);
        for (self.base.items, 0..) |b, i| try base_by_sid.put(b.sid, i);
        var live_by_sid = std.AutoHashMap(u32, usize).init(arena);
        for (self.nodes.items, 0..) |nd, i| try live_by_sid.put(nd.sid, i);

        const n = self.nodes.items.len;
        const lo = if (bound) |b| b.lo else 0;
        const hi = if (bound) |b| b.hi else n;
        const cls = try arena.alloc(Cls, n);
        var adds: usize = 0;
        var mods: usize = 0;
        var shared: usize = 0;
        var carry_lo: u32 = 0;
        var carry_hi: u32 = 0;
        for (self.nodes.items, 0..) |nd, i| {
            const counted = i >= lo and i < hi;
            const bi = base_by_sid.get(nd.sid) orelse {
                cls[i] = .add;
                if (counted) adds += 1;
                continue;
            };
            const b = self.base.items[bi];
            const same = sameContent(b, nd);
            if (b.present) {
                cls[i] = if (same) .same else .mod;
            } else {
                cls[i] = if (same) .restored else .restored_mod;
            }
            if (!counted) continue;
            shared += 1;
            if (carry_lo == 0 or nd.sid < carry_lo) carry_lo = nd.sid;
            if (nd.sid > carry_hi) carry_hi = nd.sid;
            if (!same) mods += 1;
        }

        // Removals: base nodes that were present and are not live,
        // folded to the roots of removed subtrees. `all_gone` is the
        // page-wide set the live-region check reads.
        var all_gone = std.AutoHashMap(u32, void).init(arena);
        var gone_set = std.AutoHashMap(u32, void).init(arena);
        for (self.base.items) |b| {
            if (!b.present or live_by_sid.contains(b.sid)) continue;
            try all_gone.put(b.sid, {});
            if (bound) |bd| {
                if (!self.baseUnder(&base_by_sid, b, bd.root_sid)) continue;
            }
            try gone_set.put(b.sid, {});
        }

        var live_out: std.Io.Writer.Allocating = .init(arena);
        var live: std.ArrayList(u32) = .empty;
        defer live.deinit(self.gpa);
        if (self.base_ok) try self.writeLiveRegions(&live_out.writer, &live, cls, &all_gone, &base_by_sid);
        const live_text = live_out.written();
        var gone_desc = std.AutoHashMap(u32, usize).init(arena); // root sid -> descendants
        var gone_total: usize = 0;
        for (self.base.items) |b| {
            if (!gone_set.contains(b.sid)) continue;
            gone_total += 1;
            var root = b.sid;
            var cur = b.parent_sid;
            var guard: usize = 0;
            while (cur != 0 and gone_set.contains(cur) and guard < 512) : (guard += 1) {
                root = cur;
                const pi = base_by_sid.get(cur) orelse break;
                cur = self.base.items[pi].parent_sid;
            }
            const gop = try gone_desc.getOrPut(root);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            if (root != b.sid) gop.value_ptr.* += 1;
        }
        const gone_roots = gone_desc.count();

        // Restored-unchanged subtrees, rooted where the live parent is
        // not itself restored unchanged.
        var restored_desc = std.AutoHashMap(u32, usize).init(arena);
        for (self.nodes.items[lo..hi], lo..) |nd, i| {
            if (cls[i] != .restored) continue;
            var root = nd.sid;
            var cur = nd.parent_sid;
            var guard: usize = 0;
            while (cur != 0 and guard < 512) : (guard += 1) {
                const pi = live_by_sid.get(cur) orelse break;
                if (cls[pi] != .restored or pi < lo or pi >= hi) break;
                root = cur;
                cur = self.nodes.items[pi].parent_sid;
            }
            const gop = try restored_desc.getOrPut(root);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            if (root != nd.sid) gop.value_ptr.* += 1;
        }
        const restored_roots = restored_desc.count();

        // Full only when the delta would not be SHORTER than the tree.
        // There is deliberately no carry-ratio rule here any more: a new
        // document that carried only its chrome still saves every one
        // of those lines, and a delta never re-sends a carried node. A
        // bounded delta never speaks for the document as a whole.
        const doc_moved = bound == null and self.doc_gen != self.base_doc_gen;
        const changes = adds + mods + gone_roots;
        var delta_lines = adds + mods;
        delta_lines += if (doc_moved) @intFromBool(gone_total != 0) else gone_roots;
        delta_lines += @intFromBool(restored_roots != 0);
        const span = hi - lo;
        if (span != 0 and delta_lines >= span) {
            var full: std.Io.Writer.Allocating = .init(self.gpa);
            defer full.deinit();
            if (bound) |bd| {
                try full.writer.print("doc {d} rev {d} url {s} scope [{d}]\n", .{ self.doc_gen, self.rev, self.url, bd.root_sid });
                try full.writer.writeAll(live_text);
                try self.writeSubtree(&full.writer, bd);
            } else {
                const whole = try self.renderFull();
                defer self.gpa.free(whole);
                const nl = std.mem.indexOfScalar(u8, whole, '\n').? + 1;
                try full.writer.writeAll(whole[0..nl]);
                try full.writer.writeAll(live_text);
                try full.writer.writeAll(whole[nl..]);
            }
            return .{
                .text = try self.gpa.dupe(u8, full.written()),
                .changes = changes,
                .carried = shared,
                .full = true,
                .live = try live.toOwnedSlice(self.gpa),
            };
        }

        var out: std.Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        const w = &out.writer;
        if (bound) |bd| {
            try w.print("delta scope [{d}] rev {d}\n", .{ bd.root_sid, self.rev });
        } else {
            try w.print("delta rev {d}->{d}\n", .{ self.base_rev, self.rev });
        }
        try w.writeAll(live_text);
        if (doc_moved and shared != 0) {
            try w.print("carried [{d}..{d}] {d} nodes\n", .{ carry_lo, carry_hi, shared });
        }
        if (doc_moved and gone_total != 0) {
            try w.print("previous document dropped ({d} nodes)\n", .{gone_total});
        }
        if (restored_roots != 0) {
            try w.writeAll("restored unchanged:");
            var first = true;
            for (self.nodes.items) |nd| {
                const desc = restored_desc.get(nd.sid) orelse continue;
                try w.writeAll(if (first) " " else ", ");
                first = false;
                try w.print("[{d}] {s}", .{ nd.sid, nd.role });
                if (nd.name.len != 0) try w.print(" \"{s}\"", .{nd.name});
                try w.print(" ({d} nodes)", .{desc + 1});
            }
            try w.writeByte('\n');
        }
        // Added nodes nest under an added parent by indentation, the
        // way the full tree does; `under` names only a parent the client
        // already has, once per run of siblings.
        var last_parent: u32 = 0;
        var add_indent = std.AutoHashMap(u32, usize).init(arena);
        const el = try Elision.of(self.gpa, self.nodes.items[lo..hi], false);
        defer el.deinit(self.gpa);
        for (self.nodes.items[lo..hi], lo..) |nd, i| {
            if (cls[i] != .add or el.skip[i - lo]) continue;
            var indent: usize = 0;
            const parent_added = if (live_by_sid.get(nd.parent_sid)) |pi| cls[pi] == .add else false;
            if (parent_added) {
                indent = (add_indent.get(nd.parent_sid) orelse 0) + 2;
            } else if (nd.parent_sid != 0 and nd.parent_sid != last_parent) {
                if (live_by_sid.get(nd.parent_sid)) |pi| {
                    const p = self.nodes.items[pi];
                    try w.print("under [{d}] {s} \"{s}\"\n", .{ p.sid, p.role, p.name });
                }
                last_parent = nd.parent_sid;
            }
            try add_indent.put(nd.sid, indent);
            try w.writeAll("+ ");
            try w.splatByteAll(' ', indent);
            try writeNodeLineAs(w, nd, !el.unnamed[i - lo], el.listed[i - lo]);
            try w.writeByte('\n');
        }
        if (!doc_moved) {
            for (self.base.items) |b| {
                const desc = gone_desc.get(b.sid) orelse continue;
                try w.print("- [{d}] {s} \"{s}\"", .{ b.sid, b.role, b.name });
                if (desc != 0) try w.print(" (+{d} descendants)", .{desc});
                try w.writeByte('\n');
            }
        }
        for (self.nodes.items[lo..hi], lo..) |nd, i| {
            if (cls[i] != .mod and cls[i] != .restored_mod) continue;
            const b = self.base.items[base_by_sid.get(nd.sid).?];
            const d_role = !std.mem.eql(u8, b.role, nd.role);
            const d_name = !std.mem.eql(u8, b.name, nd.name);
            const d_value = !std.mem.eql(u8, b.value, nd.value);
            const d_states = !std.mem.eql(u8, b.states, nd.states);
            try w.print("~ [{d}] {s} \"{s}\"", .{ nd.sid, nd.role, nd.name });
            if (d_role) try w.print(" role={s}", .{nd.role});
            if (d_name) try w.print(" name=\"{s}\"", .{nd.name});
            if (d_value) try w.print(" value=\"{s}\"", .{nd.value});
            if (d_states) try w.print(" states=({s})", .{nd.states});
            if (cls[i] == .restored_mod) try w.writeAll(" (restored)");
            try w.writeByte('\n');
        }
        return .{
            .text = try self.gpa.dupe(u8, out.written()),
            .changes = changes,
            .carried = shared,
            .full = false,
            .live = try live.toOwnedSlice(self.gpa),
        };
    }

    /// One `live:` line per outermost live region whose subtree the
    /// client has not seen in this form (a node added, changed, back
    /// from absence, or removed under it) and which still has text: a
    /// toast saying what an action did. Each listed root goes to `live`.
    fn writeLiveRegions(
        self: *const View,
        w: *std.Io.Writer,
        live: *std.ArrayList(u32),
        cls: []const Cls,
        all_gone: *const std.AutoHashMap(u32, void),
        base_by_sid: *const std.AutoHashMap(u32, usize),
    ) !void {
        const nodes = self.nodes.items;
        var i: usize = 0;
        while (i < nodes.len) {
            const nd = nodes[i];
            if (!isLiveRole(nd.role)) {
                i += 1;
                continue;
            }
            var end = i + 1;
            while (end < nodes.len and nodes[end].depth > nd.depth) end += 1;
            defer i = end;
            var changed = false;
            for (cls[i..end]) |c| {
                if (c != .same) changed = true;
            }
            if (!changed) {
                var it = all_gone.keyIterator();
                while (it.next()) |sid| {
                    const b = self.base.items[base_by_sid.get(sid.*).?];
                    if (self.baseUnder(base_by_sid, b, nd.sid)) {
                        changed = true;
                        break;
                    }
                }
            }
            if (!changed) continue;
            var buf: [LIVE_TEXT_MAX]u8 = undefined;
            const text = liveText(&buf, nodes[i..end]);
            if (text.len == 0) continue;
            try w.print("live: [{d}] {s} \"{s}\"\n", .{ nd.sid, nd.role, text });
            try live.append(self.gpa, nd.sid);
        }
    }

    fn findSid(self: *const View, sid: u32) ?Node {
        if (sid == 0) return null;
        for (self.nodes.items) |n| {
            if (n.sid == sid) return n;
        }
        return null;
    }

    fn buildNodes(
        self: *View,
        in: InTree,
        sids: []const u32,
        parents: []const usize,
        depths: []const u16,
        nkids: []const u32,
        fps: []const u64,
        n: usize,
    ) !std.ArrayList(Node) {
        var out: std.ArrayList(Node) = .empty;
        errdefer {
            for (out.items) |*x| self.freeNode(x);
            out.deinit(self.gpa);
        }
        try out.ensureTotalCapacity(self.gpa, n);
        for (in.nodes, 0..) |nd, i| {
            const sent: u32 = @intCast(nd.name.len);
            out.appendAssumeCapacity(.{
                .sid = sids[i],
                .eid = nd.id,
                .parent_sid = if (parents[i] < n) sids[parents[i]] else 0,
                .depth = depths[i],
                .role = try self.gpa.dupe(u8, nd.role),
                .name = try self.gpa.dupe(u8, nd.name),
                .value = try self.gpa.dupe(u8, nd.value),
                .states = try self.gpa.dupe(u8, nd.states),
                .x = nd.x,
                .y = nd.y,
                .w = nd.w,
                .h = nd.h,
                .full = @max(nd.full, sent),
                .sent = sent,
                .fp = fps[i],
                .nchildren = nkids[i],
                .url = try self.gpa.dupe(u8, nd.url),
                .guard = try self.gpa.dupe(u8, nd.guard),
            });
        }
        return out;
    }

    /// Parent indices and child lists of an OLD tree, in document
    /// order; shared by both carry passes.
    fn oldChildLists(arena: std.mem.Allocator, old: []const Node) ![][]const usize {
        const m = old.len;
        var by_sid = std.AutoHashMap(u32, usize).init(arena);
        for (old, 0..) |o, j| try by_sid.put(o.sid, j);
        const old_parents = try arena.alloc(usize, m);
        for (old, 0..) |o, i| {
            old_parents[i] = m;
            if (o.parent_sid == 0) continue;
            if (by_sid.get(o.parent_sid)) |j| old_parents[i] = j;
        }
        return childLists(arena, m, old_parents, m);
    }

    /// Carry stable ids onto identical subtrees of a NEW document, from
    /// the previous document's pool.
    ///
    /// Matching is by fingerprint and top-down: the first (outermost)
    /// unused pool node with the same fingerprint wins, and its children
    /// pair positionally — equal fingerprints mean equal subtrees, so
    /// the pairing cannot drift. A claimed pool node stays claimed for
    /// the pool's lifetime. Returns the number of nodes carried.
    fn carrySubtrees(
        self: *View,
        arena: std.mem.Allocator,
        nodes: []const InNode,
        parents: []const usize,
        fps: []const u64,
        sids: []u32,
    ) !usize {
        const n = nodes.len;
        const old = self.prev.items;
        const used = self.prev_used;

        const new_kids = try childLists(arena, n, parents, n);
        const old_kids = try oldChildLists(arena, old);

        var carried: usize = 0;
        for (0..n) |i| {
            if (sids[i] != 0) continue;
            var match: ?usize = null;
            for (0..old.len) |j| {
                if (used[j] or old[j].fp != fps[i]) continue;
                match = j;
                break;
            }
            const j = match orelse continue;
            carried += pair(old, i, j, sids, used, new_kids, old_kids);
        }
        return carried;
    }

    /// Carry stable ids onto re-rendered subtrees WITHIN a document: a
    /// walk node with a fresh engine id keeps its predecessor's id when
    /// an identical (same fingerprint) old subtree sat under the SAME
    /// matched parent and is not claimed by a surviving engine id.
    ///
    /// The parent anchor is the safety property: two look-alike nodes
    /// in different parts of the page can never swap ids, so an action
    /// routed through a carried id cannot land elsewhere. Look-alikes
    /// under one parent pair in document order, and equal fingerprints
    /// mean equal subtrees, so whichever pairing is chosen names the
    /// same content.
    fn carryIntraDoc(
        self: *View,
        arena: std.mem.Allocator,
        nodes: []const InNode,
        parents: []const usize,
        fps: []const u64,
        sids: []u32,
    ) !usize {
        const n = nodes.len;
        const old = self.nodes.items;
        const m = old.len;
        if (m == 0) return 0;
        const used = try arena.alloc(bool, m);
        @memset(used, false);
        var old_by_sid = std.AutoHashMap(u32, usize).init(arena);
        for (old, 0..) |o, j| try old_by_sid.put(o.sid, j);
        // An old node whose engine id survived is spoken for.
        for (sids) |s| {
            if (s == 0) continue;
            if (old_by_sid.get(s)) |j| used[j] = true;
        }

        const new_kids = try childLists(arena, n, parents, n);
        const old_kids = try oldChildLists(arena, old);

        var carried: usize = 0;
        for (0..n) |i| {
            if (sids[i] != 0) continue;
            const pi = parents[i];
            if (pi >= n or sids[pi] == 0) continue; // anchor required
            const oj = old_by_sid.get(sids[pi]) orelse continue;
            for (old_kids[oj]) |cand| {
                if (used[cand] or old[cand].fp != fps[i]) continue;
                carried += pair(old, i, cand, sids, used, new_kids, old_kids);
                break;
            }
        }
        return carried;
    }

    fn pair(
        old: []const Node,
        i: usize,
        j: usize,
        sids: []u32,
        used: []bool,
        new_kids: []const []const usize,
        old_kids: []const []const usize,
    ) usize {
        sids[i] = old[j].sid;
        used[j] = true;
        var carried: usize = 1;
        const nk = new_kids[i];
        const ok = old_kids[j];
        const shared = @min(nk.len, ok.len);
        for (0..shared) |k| {
            carried += pair(old, nk[k], ok[k], sids, used, new_kids, old_kids);
        }
        return carried;
    }

    // -- rendering -----------------------------------------------------

    /// The full-tree text format: header plus one indented line per node.
    pub fn renderFull(self: *const View) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        const w = &out.writer;
        try w.print("doc {d} rev {d} url {s}\n", .{ self.doc_gen, self.rev, self.url });
        try writeListing(self.gpa, w, self.nodes.items, 0);
        return self.gpa.dupe(u8, out.written());
    }

    /// The link-hints answer: every interactive node of the LIVE tree
    /// whose box intersects the `vw` x `vh` viewport, one per line in a
    /// fixed tab-separated format the GUI overlay parses:
    ///
    ///   hints <count> vw <vw> vh <vh>
    ///   <sid>\t<x>\t<y>\t<w>\t<h>\t<role>\t<url>\t<name>
    ///
    /// Rects are the walk's viewport-relative CSS px. `url`/`name` are
    /// page-authored (untrusted), so any byte that would break the
    /// line/field framing is flattened to a space. Reads the live tree
    /// only — the caller is responsible for having folded a FRESH walk
    /// first, because scrolling moves every rect without a single DOM
    /// mutation. Does not touch the consumed base.
    pub fn renderHints(self: *const View, vw: i32, vh: i32) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        const w = &out.writer;
        var n_hints: usize = 0;
        for (self.nodes.items) |nd| {
            if (hintableInViewport(nd, vw, vh)) n_hints += 1;
        }
        try w.print("hints {d} vw {d} vh {d}\n", .{ n_hints, vw, vh });
        for (self.nodes.items) |nd| {
            if (!hintableInViewport(nd, vw, vh)) continue;
            try w.print("{d}\t{d}\t{d}\t{d}\t{d}\t", .{ nd.sid, nd.x, nd.y, nd.w, nd.h });
            try writeSanitized(w, nd.role);
            try w.writeByte('\t');
            try writeSanitized(w, nd.url);
            try w.writeByte('\t');
            try writeSanitized(w, nd.name);
            try w.writeByte('\n');
        }
        return self.gpa.dupe(u8, out.written());
    }

    fn renderDelta(
        self: *const View,
        from_rev: u32,
        nodes: []const InNode,
        sids: []const u32,
        added: []const usize,
        changed: []const Change,
        removed: []const Gone,
        carried: usize,
        carry_lo: u32,
        carry_hi: u32,
    ) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        const w = &out.writer;
        try w.print("delta rev {d}->{d}\n", .{ from_rev, self.rev });
        if (carried != 0) {
            try w.print("carried [{d}..{d}] {d} nodes\n", .{ carry_lo, carry_hi, carried });
        }
        var last_parent: u32 = 0;
        for (added) |i| {
            const nd = self.findSid(sids[i]) orelse continue;
            if (nd.parent_sid != 0 and nd.parent_sid != last_parent) {
                if (self.findSid(nd.parent_sid)) |p| {
                    try w.print("under [{d}] {s} \"{s}\"\n", .{ p.sid, p.role, p.name });
                }
                last_parent = nd.parent_sid;
            }
            try w.writeAll("+ ");
            try writeNodeLine(w, nd);
            try w.writeByte('\n');
        }
        for (removed) |g| {
            try w.print("- [{d}] {s} \"{s}\"\n", .{ g.sid, g.role, g.name });
        }
        for (changed) |ch| {
            const nd = nodes[ch.index];
            try w.print("~ [{d}] {s} \"{s}\"", .{ ch.sid, nd.role, nd.name });
            if (ch.role) try w.print(" role={s}", .{nd.role});
            if (ch.name) try w.print(" name=\"{s}\"", .{nd.name});
            if (ch.value) try w.print(" value=\"{s}\"", .{nd.value});
            if (ch.states) try w.print(" states=({s})", .{nd.states});
            try w.writeByte('\n');
        }
        return self.gpa.dupe(u8, out.written());
    }

    /// Answer a `sem_query` from the LIVE tree — deliberately not a
    /// fresh DOM walk, so a query never costs a traversal. The live
    /// tree may be ahead of what the client has consumed; ids it names
    /// are stable and actionable either way.
    pub fn query(self: *const View, kind: u8, arg: []const u8) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        const w = &out.writer;
        if (!self.has_tree) {
            try w.writeAll("query no snapshot yet\n");
            return self.gpa.dupe(u8, out.written());
        }
        switch (kind) {
            1 => {
                const root_sid = std.fmt.parseInt(u32, std.mem.trim(u8, arg, " \t"), 10) catch 0;
                const root = self.findSid(root_sid) orelse {
                    try w.print(QUERY_UNKNOWN_ID_FMT ++ "\n", .{ "subtree", root_sid });
                    return self.gpa.dupe(u8, out.written());
                };
                try w.print("query subtree [{d}]\n", .{root_sid});
                var emitted: usize = 0;
                for (self.nodes.items) |nd| {
                    if (nd.sid != root_sid and !self.descends(nd, root_sid)) continue;
                    const rel = nd.depth -| root.depth;
                    try w.splatByteAll(' ', @as(usize, rel) * 2);
                    try writeNodeLine(w, nd);
                    try w.writeByte('\n');
                    emitted += 1;
                }
                if (emitted == 0) try w.writeAll("no nodes\n");
            },
            4 => try self.queryWithinText(w, arg),
            5 => try self.queryForm(w, arg),
            2 => {
                try w.writeAll("query focused\n");
                var found = false;
                for (self.nodes.items) |nd| {
                    if (!hasState(nd.states, "focused")) continue;
                    try writeNodeLine(w, nd);
                    try w.writeByte('\n');
                    found = true;
                }
                if (!found) try w.writeAll("no focused node\n");
            },
            else => {
                var hits: usize = 0;
                var body: std.Io.Writer.Allocating = .init(self.gpa);
                defer body.deinit();
                for (self.nodes.items) |nd| {
                    if (!containsFold(nd.name, arg) and !containsFold(nd.value, arg)) continue;
                    try writeNodeLine(&body.writer, nd);
                    try body.writer.writeByte('\n');
                    hits += 1;
                }
                try w.print("query find \"{s}\" {d} matches\n", .{ arg, hits });
                try w.writeAll(body.written());
            },
        }
        return self.gpa.dupe(u8, out.written());
    }

    const WithinArgs = struct { text: []const u8 = "", name: []const u8 = "", role: []const u8 = "" };

    /// `within_text`: the candidates named `name` (role optional) that
    /// sit under the SMALLEST node whose subtree text contains `text`
    /// along with them — the Edit button "in the row that says
    /// 10.47.1.106" — with no row role needed anywhere. For every
    /// candidate the nearest ancestor-or-self containing the text is
    /// its anchor; the candidates whose anchor is the smallest win.
    /// Two DIFFERENT anchors of that same size (the text in two rows,
    /// or "10.47.1.3" inside "10.47.1.30") are ambiguous, and the
    /// answer says so instead of picking one.
    fn queryWithinText(self: *const View, w: *std.Io.Writer, arg: []const u8) !void {
        const parsed = std.json.parseFromSlice(WithinArgs, self.gpa, arg, .{ .ignore_unknown_fields = true }) catch {
            try w.writeAll("query within: bad arguments\n");
            return;
        };
        defer parsed.deinit();
        const a = parsed.value;
        const nodes = self.nodes.items;
        var idx = std.AutoHashMap(u32, usize).init(self.gpa);
        defer idx.deinit();
        for (nodes, 0..) |nd, i| try idx.put(nd.sid, i);
        const has = try self.gpa.alloc(bool, nodes.len);
        defer self.gpa.free(has);
        const size = try self.gpa.alloc(u32, nodes.len);
        defer self.gpa.free(size);
        for (nodes, 0..) |nd, i| {
            has[i] = containsFold(nd.name, a.text) or containsFold(nd.value, a.text);
            size[i] = 1;
        }
        // Document order lists children after their parent, so one
        // reverse pass folds each subtree into its parent.
        var i = nodes.len;
        var anywhere = false;
        while (i > 0) {
            i -= 1;
            if (has[i]) anywhere = true;
            if (nodes[i].parent_sid == 0) continue;
            const p = idx.get(nodes[i].parent_sid) orelse continue;
            if (has[i]) has[p] = true;
            size[p] += size[i];
        }
        if (!anywhere) {
            try w.print("query within \"{s}\" 0 matches: that text is nowhere on the page\n", .{a.text});
            return;
        }
        const Cand = struct { index: usize, anchor: usize };
        var cands: std.ArrayList(Cand) = .empty;
        defer cands.deinit(self.gpa);
        var best_size: u32 = std.math.maxInt(u32);
        var best_anchor: ?usize = null;
        var tie = false;
        for (nodes, 0..) |nd, ci| {
            if (!containsFold(nd.name, a.name)) continue;
            if (a.role.len > 0 and !std.ascii.eqlIgnoreCase(nd.role, a.role)) continue;
            var cur = ci;
            var guard: usize = 0;
            var found: ?usize = null;
            while (guard < 512) : (guard += 1) {
                if (has[cur]) {
                    found = cur;
                    break;
                }
                if (nodes[cur].parent_sid == 0) break;
                cur = idx.get(nodes[cur].parent_sid) orelse break;
            }
            const anchor = found orelse continue;
            try cands.append(self.gpa, .{ .index = ci, .anchor = anchor });
            if (size[anchor] < best_size) {
                best_size = size[anchor];
                best_anchor = anchor;
                tie = false;
            } else if (size[anchor] == best_size and best_anchor != null and anchor != best_anchor.?) {
                tie = true;
            }
        }
        if (cands.items.len == 0) {
            try w.print("query within \"{s}\" no candidate named \"{s}\"\n", .{ a.text, a.name });
            return;
        }
        if (tie) {
            try w.print("query within \"{s}\" ambiguous: the text sits in more than one place at the same depth\n", .{a.text});
            var listed: usize = 0;
            var seen_anchor: ?usize = null;
            for (cands.items) |cd| {
                if (size[cd.anchor] != best_size) continue;
                if (seen_anchor != null and seen_anchor.? == cd.anchor) continue;
                seen_anchor = cd.anchor;
                try w.writeAll("  in ");
                try writeNodeLine(w, nodes[cd.anchor]);
                try w.writeByte('\n');
                listed += 1;
                if (listed >= 8) break;
            }
            return;
        }
        const anchor_nd = nodes[best_anchor.?];
        var hits: usize = 0;
        for (cands.items) |cd| {
            if (cd.anchor != best_anchor.?) continue;
            hits += 1;
        }
        try w.print("query within \"{s}\" anchor [{d}] {s} \"{s}\" {d} matches\n", .{ a.text, anchor_nd.sid, anchor_nd.role, anchor_nd.name, hits });
        for (cands.items) |cd| {
            if (cd.anchor != best_anchor.?) continue;
            try writeNodeLine(w, nodes[cd.index]);
            try w.writeByte('\n');
        }
    }

    /// `form`: every control with its value and states, each with the
    /// row or group it sits in, under `arg` (a node id) or the whole
    /// tree. What a caller wants to read before clicking Apply on
    /// somebody's router; hand-rolled twice as a DOM script before this.
    fn queryForm(self: *const View, w: *std.Io.Writer, arg: []const u8) !void {
        const root_sid = std.fmt.parseInt(u32, std.mem.trim(u8, arg, " \t"), 10) catch 0;
        if (root_sid != 0 and self.findSid(root_sid) == null) {
            try w.print(QUERY_UNKNOWN_ID_FMT ++ "\n", .{ "form", root_sid });
            return;
        }
        var body: std.Io.Writer.Allocating = .init(self.gpa);
        defer body.deinit();
        var n_controls: usize = 0;
        for (self.nodes.items) |nd| {
            if (!isFormRole(nd.role)) continue;
            if (root_sid != 0 and nd.sid != root_sid and !self.descends(nd, root_sid)) continue;
            try writeNodeLine(&body.writer, nd);
            if (self.describeContext(nd.sid)) |cx| try body.writer.print("  in {s} \"{s}\"", .{ cx.role, cx.name });
            try body.writer.writeByte('\n');
            n_controls += 1;
        }
        if (root_sid != 0)
            try w.print("query form [{d}] {d} controls\n", .{ root_sid, n_controls })
        else
            try w.print("query form {d} controls\n", .{n_controls});
        try w.writeAll(body.written());
    }

    /// The nearest NAMED ancestor of `sid` with a context role, for an
    /// action echo: two identical buttons in two rows must read
    /// differently, and bare coordinates cannot do that. Null at the
    /// document, or when no ancestor on the way up carries a name.
    pub fn describeContext(self: *const View, sid: u32) ?struct { role: []const u8, name: []const u8 } {
        var cur = (self.findSid(sid) orelse return null).parent_sid;
        var guard: usize = 0;
        while (cur != 0 and guard < 512) : (guard += 1) {
            const p = self.findSid(cur) orelse return null;
            if (isContextRole(p.role) and p.name.len > 0) return .{ .role = p.role, .name = p.name };
            cur = p.parent_sid;
        }
        return null;
    }

    /// Why `eidFor` answered 0: each case wants a different next move,
    /// and a bare "unknown id" reads as "you made that number up" when
    /// the page simply re-rendered the row between two calls.
    pub fn unknownReason(self: *const View, sid: u32) []const u8 {
        if (sid == 0 or sid >= self.next_sid) return "unknown id: never issued for this view";
        if (self.findSid(sid)) |nd| {
            if (std.mem.eql(u8, nd.role, "more")) return "unknown id: a truncation marker, nothing to act on (scope the snapshot to the container to list the rest)";
        }
        for (self.base.items) |b| {
            if (b.sid != sid) continue;
            if (b.doc_gen < self.doc_gen) return "unknown id: it belonged to the previous document; take a web_snapshot of this page and use its ids";
            return "unknown id: the element left the page since it was listed (re-rendered or removed); take a web_snapshot and act on the fresh id, or use web_act name/within_text";
        }
        return "unknown id: not in the live tree (the page replaced that element since it was listed); take a web_snapshot and act on the fresh id, or use web_act name/within_text";
    }

    fn descends(self: *const View, nd: Node, root_sid: u32) bool {
        var cur = nd.parent_sid;
        var guard: usize = 0;
        while (cur != 0 and guard < 512) : (guard += 1) {
            if (cur == root_sid) return true;
            const p = self.findSid(cur) orelse return false;
            cur = p.parent_sid;
        }
        return false;
    }
};

const Change = struct {
    index: usize,
    sid: u32,
    role: bool = false,
    name: bool = false,
    value: bool = false,
    states: bool = false,
};

const Gone = struct { sid: u32, role: []u8, name: []u8 };

/// `[id] role "name" (states) value="..." {n children}`, with the
/// truncation marker when the script clamped the name.
fn writeNodeLine(w: *std.Io.Writer, nd: Node) !void {
    try writeNodeLineAs(w, nd, true, nd.nchildren);
}

/// `writeNodeLine` with the name left out when `name` is false and
/// `children` as the count (0 prints none).
fn writeNodeLineAs(w: *std.Io.Writer, nd: Node, name: bool, children: u32) !void {
    try w.print("[{d}] {s}", .{ nd.sid, nd.role });
    if (name and (nd.name.len != 0 or nd.full > nd.sent)) {
        if (nd.full > nd.sent) {
            try w.print(" \"{s}...\" (+{d} chars, expand [{d}])", .{ nd.name, nd.full - nd.sent, nd.sid });
        } else {
            try w.print(" \"{s}\"", .{nd.name});
        }
    }
    if (nd.states.len != 0) try w.print(" ({s})", .{nd.states});
    if (nd.value.len != 0) try w.print(" value=\"{s}\"", .{nd.value});
    if (children != 0) try w.print(" {{{d} children}}", .{children});
}

/// An indented tree listing of a contiguous preorder run, `Elision`
/// applied. No `{n children}` counts: the children are the lines below.
fn writeListing(gpa: std.mem.Allocator, w: *std.Io.Writer, nodes: []const Node, top: u16) !void {
    const el = try Elision.of(gpa, nodes, true);
    defer el.deinit(gpa);
    for (nodes, 0..) |nd, i| {
        if (el.skip[i]) continue;
        try w.splatByteAll(' ', @as(usize, nd.depth -| top) * 2);
        try writeNodeLineAs(w, nd, !el.unnamed[i], 0);
        try w.writeByte('\n');
    }
}

/// What a tree listing leaves out because the line next to it already
/// says it: a `text` leaf repeating its parent's name, a `label` leaf
/// repeating the form control right after it, and the name of a
/// non-interactive container whose one listed child carries the same
/// name. The model keeps every node (ids stay valid for web_act); only
/// the listing omits them. `listed` is each node's count of children
/// still listed.
const Elision = struct {
    skip: []bool,
    unnamed: []bool,
    listed: []u32,

    /// `keep_root` keeps the first node's name, which names the scope.
    fn of(gpa: std.mem.Allocator, nodes: []const Node, keep_root: bool) !Elision {
        const n = nodes.len;
        const skip = try gpa.alloc(bool, n);
        errdefer gpa.free(skip);
        const unnamed = try gpa.alloc(bool, n);
        errdefer gpa.free(unnamed);
        const listed = try gpa.alloc(u32, n);
        errdefer gpa.free(listed);
        @memset(skip, false);
        @memset(unnamed, false);
        @memset(listed, 0);
        var index = std.AutoHashMap(u32, usize).init(gpa);
        defer index.deinit();
        for (nodes, 0..) |nd, i| try index.put(nd.sid, i);

        for (nodes, 0..) |nd, i| {
            if (!std.mem.eql(u8, nd.role, "text") or subtreeEnd(nodes, i) != i + 1) continue;
            const p = index.get(nd.parent_sid) orelse continue;
            if (sameName(nodes[p], nd)) skip[i] = true;
        }
        for (nodes, 0..) |nd, i| {
            if (!std.mem.eql(u8, nd.role, "label")) continue;
            const end = subtreeEnd(nodes, i);
            if (end >= n or std.mem.indexOfScalar(bool, skip[i + 1 .. end], false) != null) continue;
            const control = nodes[end];
            if (control.parent_sid != nd.parent_sid or !isFormRole(control.role) or !sameName(nd, control)) continue;
            @memset(skip[i..end], true);
        }
        const only = try gpa.alloc(usize, n);
        defer gpa.free(only);
        for (nodes, 0..) |nd, i| {
            if (skip[i]) continue;
            const p = index.get(nd.parent_sid) orelse continue;
            listed[p] += 1;
            only[p] = i;
        }
        for (nodes, 0..) |nd, i| {
            if (skip[i] or listed[i] != 1 or (keep_root and i == 0)) continue;
            if (hintableRole(nd.role) or isFormRole(nd.role) or nd.url.len != 0 or std.mem.eql(u8, nd.role, "document")) continue;
            if (sameName(nd, nodes[only[i]])) unnamed[i] = true;
        }
        return .{ .skip = skip, .unnamed = unnamed, .listed = listed };
    }

    fn deinit(self: Elision, gpa: std.mem.Allocator) void {
        gpa.free(self.skip);
        gpa.free(self.unnamed);
        gpa.free(self.listed);
    }

    /// One past the last node of `i`'s subtree in a preorder run.
    fn subtreeEnd(nodes: []const Node, i: usize) usize {
        var end = i + 1;
        while (end < nodes.len and nodes[end].depth > nodes[i].depth) end += 1;
        return end;
    }

    /// Both names whole (never clamped) and equal, ignoring surrounding space.
    fn sameName(a: Node, b: Node) bool {
        const an = std.mem.trim(u8, a.name, " \t\n");
        return an.len != 0 and a.full <= a.sent and b.full <= b.sent and std.mem.eql(u8, an, std.mem.trim(u8, b.name, " \t\n"));
    }
};

/// Bottom-up fingerprints: hash(role, name, value, child fingerprints).
/// A document-order walk lists children after their parent, so a
/// reverse pass sees every child before its parent.
fn fingerprints(arena: std.mem.Allocator, nodes: []const InNode, parents: []const usize, out: []u64) !void {
    const n = nodes.len;
    const kids = try arena.alloc(u64, n);
    @memset(kids, 0);
    var i: usize = n;
    while (i > 0) {
        i -= 1;
        var h = std.hash.Wyhash.init(0);
        h.update(nodes[i].role);
        h.update(nodes[i].name);
        h.update(nodes[i].value);
        h.update(std.mem.asBytes(&kids[i]));
        out[i] = h.final();
        if (parents[i] < n) {
            // Order-sensitive fold: a reordered child list is a change.
            kids[parents[i]] = kids[parents[i]] *% 0x9e3779b97f4a7c15 ^ out[i];
        }
    }
}

/// Children of every node, in document order.
fn childLists(arena: std.mem.Allocator, n: usize, parents: []const usize, none: usize) ![][]const usize {
    const counts = try arena.alloc(usize, n);
    @memset(counts, 0);
    for (parents[0..n]) |p| {
        if (p < none) counts[p] += 1;
    }
    const lists = try arena.alloc([]const usize, n);
    const store = try arena.alloc([]usize, n);
    for (0..n) |i| store[i] = try arena.alloc(usize, counts[i]);
    @memset(counts, 0);
    for (parents[0..n], 0..) |p, i| {
        if (p >= none) continue;
        store[p][counts[p]] = i;
        counts[p] += 1;
    }
    for (0..n) |i| lists[i] = store[i];
    return lists;
}

/// Roles a hint label makes sense on: things a click or focus acts on.
/// A node with a link url qualifies regardless (role=link is derived,
/// but an explicit role attribute can shadow it).
fn hintableRole(role: []const u8) bool {
    const roles = [_][]const u8{
        "link",     "button",      "textbox",          "searchbox",
        "checkbox", "radio",       "combobox",         "listbox",
        "option",   "menuitem",    "menuitemcheckbox", "menuitemradio",
        "slider",   "spinbutton",  "switch",           "tab",
        "summary",  "colorpicker",
    };
    for (roles) |r| {
        if (std.mem.eql(u8, role, r)) return true;
    }
    return false;
}

fn hintableInViewport(nd: Node, vw: i32, vh: i32) bool {
    if (!hintableRole(nd.role) and nd.url.len == 0) return false;
    if (hasState(nd.states, "disabled")) return false;
    if (nd.w <= 0 or nd.h <= 0) return false;
    return nd.x < vw and nd.y < vh and nd.x + nd.w > 0 and nd.y + nd.h > 0;
}

/// Page-authored text into one TSV field: framing bytes become spaces.
fn writeSanitized(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |ch| {
        try w.writeByte(if (ch == '\t' or ch == '\n' or ch == '\r') ' ' else ch);
    }
}

fn hasState(states: []const u8, want: []const u8) bool {
    var it = std.mem.splitScalar(u8, states, ',');
    while (it.next()) |s| {
        if (std.mem.eql(u8, std.mem.trim(u8, s, " "), want)) return true;
    }
    return false;
}

/// ASCII case-insensitive substring test; an empty needle matches.
/// Roles that name the thing a control belongs to: the ancestor an
/// action echo and an eval element result cite. The ONE declaring home.
pub const CONTEXT_ROLES = [_][]const u8{
    "row",        "listitem",    "treeitem", "option",  "menuitem", "tab",
    "dialog",     "alertdialog", "group",    "region",  "article",  "form",
    "navigation", "menu",        "tabpanel", "listbox", "figure",
};

/// Roles that carry a value a form submits. The ONE declaring home for
/// the `form` query.
pub const FORM_ROLES = [_][]const u8{
    "textbox",       "searchbox", "checkbox",   "radio",       "combobox", "listbox",
    "switch",        "slider",    "spinbutton", "colorpicker", "option",   "menuitemcheckbox",
    "menuitemradio",
};

pub fn isFormRole(role: []const u8) bool {
    for (FORM_ROLES) |r| {
        if (std.mem.eql(u8, role, r)) return true;
    }
    return false;
}

pub fn isContextRole(role: []const u8) bool {
    for (CONTEXT_ROLES) |r| {
        if (std.mem.eql(u8, role, r)) return true;
    }
    return false;
}

fn containsFold(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    outer: while (i + needle.len <= hay.len) : (i += 1) {
        for (needle, 0..) |ch, k| {
            if (std.ascii.toLower(hay[i + k]) != std.ascii.toLower(ch)) continue :outer;
        }
        return true;
    }
    return false;
}

// ---------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------

fn tree(doc: u32, url: []const u8, nodes: []const InNode) InTree {
    return .{ .doc = doc, .url = url, .nodes = nodes };
}

/// Fold a walk and consume in one step, the way a solicited snapshot
/// request behaves end to end.
fn applyConsume(v: *View, in: InTree, mode: Mode) !Update {
    try v.apply(in);
    return v.consume(mode);
}

test "full snapshot renders the documented text format" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();

    const nodes = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "heading", .name = "Hello" },
        .{ .id = 3, .parent = 1, .role = "button", .name = "Go", .states = "focused" },
        .{ .id = 4, .parent = 1, .role = "textbox", .name = "Name", .value = "abc" },
    };
    const up = try applyConsume(&v, tree(7, "http://x/", &nodes), .auto);
    defer gpa.free(up.text);
    try std.testing.expectEqual(Kind.full, up.kind);
    try std.testing.expectEqualStrings(
        \\doc 1 rev 1 url http://x/
        \\[1] document "Demo"
        \\  [2] heading "Hello"
        \\  [3] button "Go" (focused)
        \\  [4] textbox "Name" value="abc"
        \\
    , up.text);
}

test "a listing leaves out names its neighbours already carry, and nothing else" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();

    // The shape of a real sign-in page: every label, heading and button
    // holds a text node repeating its own name, and the textbox is named
    // by the label right before it.
    const nodes = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Sign in" },
        .{ .id = 2, .parent = 1, .role = "text", .name = "Arcana" },
        .{ .id = 3, .parent = 1, .role = "heading", .name = "Sign in" },
        .{ .id = 4, .parent = 3, .role = "text", .name = "Sign in" },
        .{ .id = 5, .parent = 1, .role = "form" },
        .{ .id = 6, .parent = 5, .role = "label", .name = "Email" },
        .{ .id = 7, .parent = 6, .role = "text", .name = "Email" },
        .{ .id = 8, .parent = 5, .role = "textbox", .name = "Email", .states = "required,invalid" },
        .{ .id = 9, .parent = 5, .role = "label", .name = "Remember me" },
        .{ .id = 10, .parent = 9, .role = "text", .name = "Remember me" },
        .{ .id = 11, .parent = 5, .role = "button", .name = "Sign in" },
        .{ .id = 12, .parent = 11, .role = "text", .name = "Sign in" },
        .{ .id = 13, .parent = 1, .role = "list" },
        .{ .id = 14, .parent = 13, .role = "listitem", .name = "Forgot your password?" },
        .{ .id = 15, .parent = 14, .role = "link", .name = "Forgot your password?" },
        .{ .id = 16, .parent = 15, .role = "text", .name = "Forgot your password?" },
        .{ .id = 17, .parent = 1, .role = "paragraph", .name = "Need help? Ask" },
        .{ .id = 18, .parent = 17, .role = "text", .name = "Need help?" },
        .{ .id = 19, .parent = 17, .role = "link", .name = "Ask" },
    };
    const up = try applyConsume(&v, tree(7, "http://x/login", &nodes), .auto);
    defer gpa.free(up.text);
    // Kept: a label naming no control after it ("Remember me" precedes a
    // button), a text that is only PART of its parent's name, and every
    // control. Ids are the walk's, so web_act still reaches the hidden ones.
    try std.testing.expectEqualStrings(
        \\doc 1 rev 1 url http://x/login
        \\[1] document "Sign in"
        \\  [2] text "Arcana"
        \\  [3] heading "Sign in"
        \\  [5] form
        \\    [8] textbox "Email" (required,invalid)
        \\    [9] label "Remember me"
        \\    [11] button "Sign in"
        \\  [13] list
        \\    [14] listitem
        \\      [15] link "Forgot your password?"
        \\  [17] paragraph "Need help? Ask"
        \\    [18] text "Need help?"
        \\    [19] link "Ask"
        \\
    , up.text);
    try std.testing.expect(v.eidFor(7) != 0);
    try std.testing.expect(v.eidFor(16) != 0);
}

test "reader entities use live stable ids and carry an exact revision" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    try v.apply(tree(55, "https://example.test/article", &.{
        .{ .id = 1, .role = "document", .name = "Article" },
        .{ .id = 8, .parent = 1, .role = "heading", .name = "Heading" },
        .{ .id = 9, .parent = 1, .role = "link", .name = "Next", .url = "https://example.test/next" },
    }));
    const heading_sid = v.sidFor(8);
    const link_sid = v.sidFor(9);
    const result = try v.readerResult(gpa, .{
        .doc = 55,
        .md = "# Heading\n\n[Next](https://example.test/next)\n",
        .entities = &.{
            .{ .eid = 8, .kind = "heading", .text = "Heading" },
            .{ .eid = 9, .kind = "link", .text = "Next", .url = "https://example.test/next" },
            .{ .eid = 99, .kind = "link", .text = "not in the walk" },
        },
    });
    defer gpa.free(result.entities);
    try std.testing.expect(v.revisionMatches(result.doc_gen, result.rev));
    try std.testing.expectEqual(@as(usize, 2), result.entities.len);
    try std.testing.expectEqual(heading_sid, result.entities[0].id);
    try std.testing.expectEqual(link_sid, result.entities[1].id);
    try std.testing.expectEqual(v.actionGuard(link_sid), result.entities[1].guard);

    const rev = v.rev;
    try v.apply(tree(55, "https://example.test/article", &.{
        .{ .id = 1, .role = "document", .name = "Article" },
        .{ .id = 8, .parent = 1, .role = "heading", .name = "Changed" },
        .{ .id = 9, .parent = 1, .role = "link", .name = "Next", .url = "https://example.test/next" },
    }));
    try std.testing.expect(v.rev > rev);
    try std.testing.expect(!v.revisionMatches(result.doc_gen, result.rev));
    try std.testing.expectError(error.StaleReaderDocument, v.readerResult(gpa, .{ .doc = 99 }));
}

test "invalidating a document preserves id and document monotonicity" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    try v.apply(.{
        .doc = 1,
        .url = "https://old.test",
        .nodes = &.{.{ .id = 1, .parent = 0, .role = "document", .name = "old" }},
    });
    const old_sid = v.nodes.items[0].sid;
    const old_doc = v.doc_gen;
    v.invalidateDocument();
    try std.testing.expect(!v.has_tree);
    try v.apply(.{
        .doc = 2,
        .url = "https://new.test",
        .nodes = &.{.{ .id = 1, .parent = 0, .role = "document", .name = "new" }},
    });
    try std.testing.expect(v.nodes.items[0].sid > old_sid);
    try std.testing.expect(v.doc_gen > old_doc);
}

test "reader action guard notices a retargeted long link" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    const shown = "data:text/html,shared-display-url";
    try v.apply(tree(7, "data:", &.{
        .{ .id = 1, .role = "document" },
        .{ .id = 2, .parent = 1, .role = "link", .name = "Go", .url = shown, .guard = "#one" },
    }));
    const sid = v.sidFor(2);
    const before = v.actionGuard(sid);
    const rev = v.rev;
    try v.apply(tree(7, "data:", &.{
        .{ .id = 1, .role = "document" },
        .{ .id = 2, .parent = 1, .role = "link", .name = "Go", .url = shown, .guard = "#two" },
    }));
    try std.testing.expectEqual(rev, v.rev);
    try std.testing.expect(before != v.actionGuard(sid));
}

test "reader action guard notices an identical replacement element" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    try v.apply(tree(7, "data:", &.{
        .{ .id = 1, .role = "document" },
        .{ .id = 2, .parent = 1, .role = "button", .name = "Go" },
    }));
    const sid = v.sidFor(2);
    const before = v.actionGuard(sid);
    const rev = v.rev;
    try v.apply(tree(7, "data:", &.{
        .{ .id = 1, .role = "document" },
        .{ .id = 9, .parent = 1, .role = "button", .name = "Go" },
    }));
    try std.testing.expectEqual(sid, v.sidFor(9));
    try std.testing.expectEqual(rev, v.rev);
    try std.testing.expect(before != v.actionGuard(sid));
}

test "ids are stable across a delta and a removal never reuses one" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();

    const first = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "heading", .name = "Hello" },
        .{ .id = 3, .parent = 1, .role = "paragraph", .name = "before" },
    };
    var up = try applyConsume(&v, tree(7, "http://x/", &first), .auto);
    gpa.free(up.text);
    const heading = v.sidFor(2);
    const para = v.sidFor(3);
    try std.testing.expect(heading != 0 and para != 0);

    // A changed paragraph: same engine id, so the same stable id, and
    // the delta must mention nothing else.
    const second = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "heading", .name = "Hello" },
        .{ .id = 3, .parent = 1, .role = "paragraph", .name = "after" },
    };
    up = try applyConsume(&v, tree(7, "http://x/", &second), .auto);
    defer gpa.free(up.text);
    try std.testing.expectEqual(Kind.delta, up.kind);
    try std.testing.expectEqual(heading, v.sidFor(2));
    try std.testing.expectEqual(para, v.sidFor(3));
    try std.testing.expect(std.mem.indexOf(u8, up.text, "~ [") != null);
    try std.testing.expect(std.mem.indexOf(u8, up.text, "after") != null);
    try std.testing.expect(std.mem.indexOf(u8, up.text, "Hello") == null);

    // Dropping the paragraph and adding an UNRELATED one back must mint
    // a new id (different content, so no intra-document carry either).
    const third = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "heading", .name = "Hello" },
    };
    const up3 = try applyConsume(&v, tree(7, "http://x/", &third), .auto);
    gpa.free(up3.text);
    const fourth = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "heading", .name = "Hello" },
        .{ .id = 9, .parent = 1, .role = "paragraph", .name = "fresh words" },
    };
    const up4 = try applyConsume(&v, tree(7, "http://x/", &fourth), .auto);
    gpa.free(up4.text);
    try std.testing.expect(v.sidFor(9) != para);
    try std.testing.expectEqual(@as(u32, 0), v.eidFor(para));
}

test "a truncation marker has no engine id to act on" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();

    const nodes = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "list", .name = "" },
        .{ .id = 3, .parent = 2, .role = "listitem", .name = "one" },
        .{ .id = 4, .parent = 2, .role = "more", .name = "\u{2026} and 50 more" },
    };
    const up = try applyConsume(&v, tree(7, "http://x/", &nodes), .auto);
    gpa.free(up.text);
    const item = v.sidFor(3);
    const marker = v.sidFor(4);
    try std.testing.expect(item != 0 and marker != 0);
    // The real item routes; the marker refuses as unknown, because no
    // element exists behind it (semantic.js keeps it out of byId too).
    try std.testing.expectEqual(@as(u32, 3), v.eidFor(item));
    try std.testing.expectEqual(@as(u32, 0), v.eidFor(marker));
}

test "a navigation carries ids for an identical subtree" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();

    // A nav block plus one content node; the nav dominates, so the
    // overlap heuristic keeps the answer a delta.
    const page1 = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "One" },
        .{ .id = 2, .parent = 1, .role = "navigation", .name = "Site" },
        .{ .id = 3, .parent = 2, .role = "link", .name = "Home" },
        .{ .id = 4, .parent = 2, .role = "link", .name = "Docs" },
        .{ .id = 5, .parent = 2, .role = "link", .name = "About" },
        .{ .id = 6, .parent = 1, .role = "paragraph", .name = "page one" },
    };
    var up = try applyConsume(&v, tree(11, "http://x/1", &page1), .auto);
    gpa.free(up.text);
    const nav = v.sidFor(2);
    const home = v.sidFor(3);

    // Same nav block, fresh engine ids (new V8 context), new content.
    const page2 = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "One" },
        .{ .id = 2, .parent = 1, .role = "navigation", .name = "Site" },
        .{ .id = 3, .parent = 2, .role = "link", .name = "Home" },
        .{ .id = 4, .parent = 2, .role = "link", .name = "Docs" },
        .{ .id = 5, .parent = 2, .role = "link", .name = "About" },
        .{ .id = 6, .parent = 1, .role = "paragraph", .name = "page two" },
    };
    up = try applyConsume(&v, tree(12, "http://x/2", &page2), .auto);
    defer gpa.free(up.text);
    try std.testing.expectEqual(Kind.delta, up.kind);
    try std.testing.expectEqual(nav, v.sidFor(2));
    try std.testing.expectEqual(home, v.sidFor(3));
    try std.testing.expect(up.carried >= 4);
    try std.testing.expect(std.mem.indexOf(u8, up.text, "carried [") != null);
    try std.testing.expectEqual(@as(u32, 2), v.doc_gen);
}

test "a navigation with no overlap falls back to a full snapshot" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();

    const page1 = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "One" },
        .{ .id = 2, .parent = 1, .role = "paragraph", .name = "alpha" },
        .{ .id = 3, .parent = 1, .role = "paragraph", .name = "beta" },
        .{ .id = 4, .parent = 1, .role = "paragraph", .name = "gamma" },
    };
    var up = try applyConsume(&v, tree(11, "http://x/1", &page1), .auto);
    gpa.free(up.text);

    const page2 = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "article", .name = "Two" },
        .{ .id = 2, .parent = 1, .role = "heading", .name = "delta" },
        .{ .id = 3, .parent = 1, .role = "link", .name = "epsilon" },
        .{ .id = 4, .parent = 1, .role = "button", .name = "zeta" },
    };
    up = try applyConsume(&v, tree(12, "http://x/2", &page2), .auto);
    defer gpa.free(up.text);
    try std.testing.expectEqual(Kind.full, up.kind);
    try std.testing.expect(std.mem.startsWith(u8, up.text, "doc 2 rev 2 url http://x/2"));
}

test "truncation bookkeeping survives a detail-level change" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();

    const clamped = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "paragraph", .name = "the beginning", .full = 513 },
    };
    const up = try applyConsume(&v, tree(7, "http://x/", &clamped), .auto);
    defer gpa.free(up.text);
    const sid = v.sidFor(2);
    var marker: [64]u8 = undefined;
    const want = try std.fmt.bufPrint(&marker, "(+500 chars, expand [{d}])", .{sid});
    try std.testing.expect(std.mem.indexOf(u8, up.text, want) != null);

    // Re-sent at full-text detail: the marker goes and the delta says
    // the name changed, which is exactly the no-duplicates contract.
    const whole = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "paragraph", .name = "the beginning and the rest" },
    };
    const up2 = try applyConsume(&v, tree(7, "http://x/", &whole), .auto);
    defer gpa.free(up2.text);
    try std.testing.expectEqual(Kind.delta, up2.kind);
    try std.testing.expect(std.mem.indexOf(u8, up2.text, "chars, expand") == null);
    try std.testing.expect(std.mem.indexOf(u8, up2.text, "name=\"the beginning and the rest\"") != null);
}

test "queries read the live tree" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();

    const nodes = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "navigation", .name = "Site" },
        .{ .id = 3, .parent = 2, .role = "link", .name = "Documentation" },
        .{ .id = 4, .parent = 1, .role = "textbox", .name = "Name", .states = "focused" },
    };
    try v.apply(tree(7, "http://x/", &nodes));

    const find = try v.query(0, "docum");
    defer gpa.free(find);
    try std.testing.expect(std.mem.startsWith(u8, find, "query find \"docum\" 1 matches"));
    try std.testing.expect(std.mem.indexOf(u8, find, "Documentation") != null);

    var buf: [16]u8 = undefined;
    const sub = try v.query(1, try std.fmt.bufPrint(&buf, "{d}", .{v.sidFor(2)}));
    defer gpa.free(sub);
    try std.testing.expect(std.mem.indexOf(u8, sub, "Documentation") != null);
    try std.testing.expect(std.mem.indexOf(u8, sub, "textbox") == null);

    const focused = try v.query(2, "");
    defer gpa.free(focused);
    try std.testing.expect(std.mem.indexOf(u8, focused, "textbox \"Name\"") != null);
}

test "within_text finds the control in the row that carries the text, or says why not" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    try v.apply(tree(3, "http://x/", &.{
        .{ .id = 1, .role = "document", .name = "Devices" },
        .{ .id = 2, .parent = 1, .role = "heading", .name = "10.47.1.3 is the gateway" },
        .{ .id = 10, .parent = 1, .role = "list", .name = "" },
        .{ .id = 11, .parent = 10, .role = "row", .name = "PC-3 / LAN 3 / 10.47.1.3 / Edit" },
        .{ .id = 12, .parent = 11, .role = "text", .name = "10.47.1.3" },
        .{ .id = 13, .parent = 11, .role = "button", .name = "Edit" },
        .{ .id = 21, .parent = 10, .role = "row", .name = "PC-5 / LAN 5 / 10.47.1.30 / Edit" },
        .{ .id = 22, .parent = 21, .role = "text", .name = "10.47.1.30" },
        .{ .id = 23, .parent = 21, .role = "button", .name = "Edit" },
        .{ .id = 31, .parent = 10, .role = "row", .name = "PC-7 / LAN 7 / 10.47.1.7 / Edit" },
        .{ .id = 32, .parent = 31, .role = "text", .name = "10.47.1.7" },
        .{ .id = 33, .parent = 31, .role = "button", .name = "Edit" },
    }));
    // Unique: only the row that says 10.47.1.30 anchors an Edit.
    const one = try v.query(4, "{\"text\":\"10.47.1.30\",\"name\":\"Edit\",\"role\":\"button\"}");
    defer gpa.free(one);
    var want: [96]u8 = undefined;
    const head = try std.fmt.bufPrint(&want, "anchor [{d}] row \"PC-5 / LAN 5 / 10.47.1.30 / Edit\" 1 matches\n[{d}] button \"Edit\"\n", .{ v.sidFor(21), v.sidFor(23) });
    try std.testing.expect(std.mem.indexOf(u8, one, head) != null);
    // "10.47.1.3" is also inside "10.47.1.30": two rows of equal size
    // tie, and the heading (a larger anchor: the document) loses.
    const amb = try v.query(4, "{\"text\":\"10.47.1.3\",\"name\":\"Edit\"}");
    defer gpa.free(amb);
    try std.testing.expect(std.mem.indexOf(u8, amb, "ambiguous") != null);
    try std.testing.expect(std.mem.indexOf(u8, amb, "PC-3 / LAN 3") != null);
    try std.testing.expect(std.mem.indexOf(u8, amb, "PC-5 / LAN 5") != null);
    // Text that exists but has no control of that name under it: the
    // document anchors it, and the answer names the document. With no
    // role the rows (named "... / Edit") are candidates beside their
    // buttons; the client's interactive preference sorts that out.
    const doc = try v.query(4, "{\"text\":\"gateway\",\"name\":\"Edit\"}");
    defer gpa.free(doc);
    try std.testing.expect(std.mem.indexOf(u8, doc, "anchor [1] document") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "6 matches") != null);
    const typed = try v.query(4, "{\"text\":\"gateway\",\"name\":\"Edit\",\"role\":\"button\"}");
    defer gpa.free(typed);
    try std.testing.expect(std.mem.indexOf(u8, typed, "3 matches") != null);
    const none = try v.query(4, "{\"text\":\"absent\",\"name\":\"Edit\"}");
    defer gpa.free(none);
    try std.testing.expect(std.mem.indexOf(u8, none, "0 matches") != null);
    const noname = try v.query(4, "{\"text\":\"10.47.1.7\",\"name\":\"Delete\"}");
    defer gpa.free(noname);
    try std.testing.expect(std.mem.indexOf(u8, noname, "no candidate named \"Delete\"") != null);

    // The echo context: the row, not the list.
    const ctx = v.describeContext(v.sidFor(33)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("row", ctx.role);
    try std.testing.expectEqualStrings("PC-7 / LAN 7 / 10.47.1.7 / Edit", ctx.name);
    try std.testing.expect(v.describeContext(v.sidFor(2)) == null);
}

test "the form query lists every control with its value, states and row" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    try v.apply(tree(3, "http://x/", &.{
        .{ .id = 1, .role = "document", .name = "Edit device" },
        .{ .id = 2, .parent = 1, .role = "form", .name = "Device" },
        .{ .id = 3, .parent = 2, .role = "textbox", .name = "Name", .value = "PC-10-47-1-106" },
        .{ .id = 4, .parent = 2, .role = "checkbox", .name = "Always assign the same IPv4 address", .states = "checked" },
        .{ .id = 5, .parent = 2, .role = "button", .name = "Apply" },
        .{ .id = 6, .parent = 1, .role = "textbox", .name = "Search", .value = "" },
    }));
    const all = try v.query(5, "");
    defer gpa.free(all);
    try std.testing.expect(std.mem.startsWith(u8, all, "query form 3 controls\n"));
    var want: [160]u8 = undefined;
    const line = try std.fmt.bufPrint(&want, "[{d}] checkbox \"Always assign the same IPv4 address\" (checked)  in form \"Device\"\n", .{v.sidFor(4)});
    try std.testing.expect(std.mem.indexOf(u8, all, line) != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "value=\"PC-10-47-1-106\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "button") == null);
    var arg: [16]u8 = undefined;
    const scoped = try v.query(5, try std.fmt.bufPrint(&arg, "{d}", .{v.sidFor(2)}));
    defer gpa.free(scoped);
    try std.testing.expect(std.mem.indexOf(u8, scoped, "2 controls") != null);
    try std.testing.expect(std.mem.indexOf(u8, scoped, "Search") == null);
    const bad = try v.query(5, "424242");
    defer gpa.free(bad);
    try std.testing.expect(std.mem.indexOf(u8, bad, "unknown id") != null);
}

test "an element in an eval result gets its stable id, its row and nothing else changed" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    const up = try applyConsume(&v, tree(3, "http://x/", &.{
        .{ .id = 1, .role = "document", .name = "D" },
        .{ .id = 2, .parent = 1, .role = "row", .name = "PC \"one\"" },
        .{ .id = 5, .parent = 2, .role = "button", .name = "Edit" },
    }), .auto);
    gpa.free(up.text);
    try std.testing.expect(try v.rewriteNodeRefs(gpa, "{\"value\":[1.50,\"{\\\"__kind\\\":\\\"node\\\",\\\"eid\\\":5}\"]}") == null);
    const got = (try v.rewriteNodeRefs(gpa, "{\"value\":[1.50,{\"__kind\":\"node\",\"eid\":5,\"role\":\"button\",\"name\":\"Edit\"},{\"__kind\":\"node\",\"eid\":0,\"role\":\"text\",\"name\":\"\"},{\"__kind\":\"node\",\"node_type\":3}]}")).?;
    defer gpa.free(got);
    const want = try std.fmt.allocPrint(gpa, "{{\"value\":[1.50,{{\"semantic_id\":{d},\"context\":\"row \\\"PC \\\"one\\\"\\\"\",\"role\":\"button\",\"name\":\"Edit\"}},{{\"semantic_id\":null,\"note\":\"this element is not in the current snapshot; take a web_snapshot to act on it\",\"role\":\"text\",\"name\":\"\"}},{{\"__kind\":\"node\",\"node_type\":3}}]}}", .{v.sidFor(5)});
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, got);
}

test "the live tree remembers which walk it came from" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    var walked = tree(3, "http://x/", &.{.{ .id = 1, .role = "document", .name = "D" }});
    walked.walk = 7;
    try v.apply(walked);
    try std.testing.expectEqual(@as(u32, 7), v.walk);
    v.invalidateDocument();
    try std.testing.expectEqual(@as(u32, 0), v.walk);
}

test "unknownReason tells a never-issued id from one the page dropped" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    const up = try applyConsume(&v, tree(3, "http://x/", &.{
        .{ .id = 1, .role = "document", .name = "D" },
        .{ .id = 2, .parent = 1, .role = "button", .name = "Edit" },
    }), .auto);
    gpa.free(up.text);
    const gone = v.sidFor(2);
    try std.testing.expect(std.mem.indexOf(u8, v.unknownReason(9999), "never issued") != null);
    // The page re-rendered the button as a NEW element: the old id is
    // no longer live, and the reason says it left.
    const up2 = try applyConsume(&v, tree(3, "http://x/", &.{
        .{ .id = 1, .role = "document", .name = "D" },
        .{ .id = 5, .parent = 1, .role = "button", .name = "Save" },
    }), .auto);
    gpa.free(up2.text);
    try std.testing.expectEqual(@as(u32, 0), v.eidFor(gone));
    try std.testing.expect(std.mem.indexOf(u8, v.unknownReason(gone), "left the page") != null);
}

test "a walk parses from the injected script's JSON" {
    const gpa = std.testing.allocator;
    const json =
        \\{"doc":42,"url":"http://x/","nodes":[
        \\{"id":1,"parent":0,"role":"document","name":"Demo"},
        \\{"id":2,"parent":1,"role":"button","name":"Go","states":"disabled","x":4,"y":8,"w":40,"h":20}]}
    ;
    const parsed = try parseTree(gpa, json);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u32, 42), parsed.value.doc);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.nodes.len);
    try std.testing.expectEqualStrings("disabled", parsed.value.nodes[1].states);
    try std.testing.expectEqual(@as(i32, 40), parsed.value.nodes[1].w);
}

test "renderHints lists visible interactive nodes with rects and urls" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();

    const nodes = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "link", .name = "Docs", .url = "https://x/docs", .x = 10, .y = 20, .w = 60, .h = 16 },
        .{ .id = 3, .parent = 1, .role = "button", .name = "Go", .x = 10, .y = 40, .w = 40, .h = 20 },
        // Scrolled out below the viewport.
        .{ .id = 4, .parent = 1, .role = "link", .name = "Far", .url = "https://x/far", .x = 10, .y = 9000, .w = 60, .h = 16 },
        // Disabled control: no hint.
        .{ .id = 5, .parent = 1, .role = "button", .name = "Nope", .states = "disabled", .x = 10, .y = 60, .w = 40, .h = 20 },
        // Zero-size box: no hint.
        .{ .id = 6, .parent = 1, .role = "link", .name = "Ghost", .url = "https://x/g", .x = 10, .y = 80, .w = 0, .h = 0 },
        // Plain text: never hinted.
        .{ .id = 7, .parent = 1, .role = "paragraph", .name = "words", .x = 0, .y = 100, .w = 100, .h = 20 },
    };
    try v.apply(tree(7, "http://x/", &nodes));

    const text = try v.renderHints(800, 600);
    defer gpa.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "hints 2 vw 800 vh 600\n"));
    const link_sid = v.sidFor(2);
    const btn_sid = v.sidFor(3);
    var buf: [96]u8 = undefined;
    const link_line = try std.fmt.bufPrint(&buf, "{d}\t10\t20\t60\t16\tlink\thttps://x/docs\tDocs\n", .{link_sid});
    try std.testing.expect(std.mem.indexOf(u8, text, link_line) != null);
    var buf2: [96]u8 = undefined;
    const btn_line = try std.fmt.bufPrint(&buf2, "{d}\t10\t40\t40\t20\tbutton\t\tGo\n", .{btn_sid});
    try std.testing.expect(std.mem.indexOf(u8, text, btn_line) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Far") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Nope") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Ghost") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "words") == null);
}

test "renderHints flattens framing bytes in page-authored fields" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    const nodes = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "link", .name = "a\tb\nc", .url = "https://x/\ty", .x = 0, .y = 0, .w = 10, .h = 10 },
    };
    try v.apply(tree(7, "http://x/", &nodes));
    const text = try v.renderHints(100, 100);
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "https://x/ y\ta b c\n") != null);
}

test "spontaneous churn coalesces to one empty delta; history keeps the replay" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();

    const quiet = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "list", .name = "" },
        .{ .id = 3, .parent = 2, .role = "listitem", .name = "row one" },
        .{ .id = 4, .parent = 2, .role = "listitem", .name = "row two" },
    };
    var up = try applyConsume(&v, tree(7, "http://x/", &quiet), .auto);
    gpa.free(up.text);
    const rev0 = v.rev;

    // A popup appears (spontaneous fold, nothing consumed)...
    const with_popup = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "list", .name = "" },
        .{ .id = 3, .parent = 2, .role = "listitem", .name = "row one" },
        .{ .id = 4, .parent = 2, .role = "listitem", .name = "row two" },
        .{ .id = 5, .parent = 1, .role = "alert", .name = "Popup flash" },
    };
    try v.apply(tree(7, "http://x/", &with_popup));
    // ...and vanishes again.
    try v.apply(tree(7, "http://x/", &quiet));
    try std.testing.expect(v.rev > rev0);

    // The replay knows about the popup; the coalesced answer does not.
    const hist = try v.consume(.history);
    defer gpa.free(hist.text);
    try std.testing.expectEqual(Kind.delta, hist.kind);
    try std.testing.expect(std.mem.indexOf(u8, hist.text, "Popup flash") != null);
    try std.testing.expect(std.mem.count(u8, hist.text, "delta rev") >= 2);

    // Same churn again, consumed with the default mode: one delta,
    // nothing in it.
    try v.apply(tree(7, "http://x/", &with_popup));
    try v.apply(tree(7, "http://x/", &quiet));
    up = try v.consume(.auto);
    defer gpa.free(up.text);
    try std.testing.expectEqual(Kind.delta, up.kind);
    try std.testing.expect(std.mem.indexOf(u8, up.text, "Popup") == null);
    try std.testing.expect(std.mem.indexOf(u8, up.text, "+ [") == null);
    try std.testing.expect(std.mem.indexOf(u8, up.text, "- [") == null);
    try std.testing.expectEqual(@as(usize, 0), up.changes);
}

test "an intra-document re-render keeps ids and refreshes engine routing" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();

    const before = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "list", .name = "" },
        .{ .id = 3, .parent = 2, .role = "listitem", .name = "row one" },
        .{ .id = 4, .parent = 2, .role = "listitem", .name = "row two" },
    };
    var up = try applyConsume(&v, tree(7, "http://x/", &before), .auto);
    gpa.free(up.text);
    const row1 = v.sidFor(3);
    const row2 = v.sidFor(4);

    // The page rebuilt the same rows: identical content, fresh engine
    // ids. The stable ids must survive and route to the NEW nodes.
    const rebuilt = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "list", .name = "" },
        .{ .id = 30, .parent = 2, .role = "listitem", .name = "row one" },
        .{ .id = 40, .parent = 2, .role = "listitem", .name = "row two" },
    };
    up = try applyConsume(&v, tree(7, "http://x/", &rebuilt), .auto);
    defer gpa.free(up.text);
    try std.testing.expectEqual(Kind.delta, up.kind);
    try std.testing.expectEqual(@as(usize, 0), up.changes);
    try std.testing.expectEqual(row1, v.sidFor(30));
    try std.testing.expectEqual(row2, v.sidFor(40));
    try std.testing.expectEqual(@as(u32, 30), v.eidFor(row1));
    try std.testing.expectEqual(@as(u32, 40), v.eidFor(row2));
}

test "intra-document carry cannot pair across different parents" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();

    // Two identical "Delete" buttons under two DIFFERENT rows.
    const before = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "listitem", .name = "invoice A" },
        .{ .id = 3, .parent = 2, .role = "button", .name = "Delete" },
        .{ .id = 4, .parent = 1, .role = "listitem", .name = "invoice B" },
        .{ .id = 5, .parent = 4, .role = "button", .name = "Delete" },
    };
    var up = try applyConsume(&v, tree(7, "http://x/", &before), .auto);
    gpa.free(up.text);
    const del_a = v.sidFor(3);
    const del_b = v.sidFor(5);

    // Row A is re-rendered (fresh engine ids); row B keeps its nodes.
    // A's Delete must keep A's id, never steal B's.
    const rebuilt = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 20, .parent = 1, .role = "listitem", .name = "invoice A" },
        .{ .id = 30, .parent = 20, .role = "button", .name = "Delete" },
        .{ .id = 4, .parent = 1, .role = "listitem", .name = "invoice B" },
        .{ .id = 5, .parent = 4, .role = "button", .name = "Delete" },
    };
    up = try applyConsume(&v, tree(7, "http://x/", &rebuilt), .auto);
    defer gpa.free(up.text);
    try std.testing.expectEqual(@as(usize, 0), up.changes);
    try std.testing.expectEqual(del_a, v.sidFor(30));
    try std.testing.expectEqual(del_b, v.sidFor(5));
    try std.testing.expectEqual(@as(u32, 30), v.eidFor(del_a));
    try std.testing.expectEqual(@as(u32, 5), v.eidFor(del_b));
}

test "a document the client never consumed answers full, not a delta" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();

    // The web_open field case: an about:blank tree is consumed, then
    // the real page arrives via spontaneous folds only.
    const blank = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "" },
    };
    var up = try applyConsume(&v, tree(1, "about:blank", &blank), .auto);
    gpa.free(up.text);

    const page = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Real" },
        .{ .id = 2, .parent = 1, .role = "heading", .name = "Welcome" },
        .{ .id = 3, .parent = 1, .role = "paragraph", .name = "body text" },
        .{ .id = 4, .parent = 1, .role = "button", .name = "Go" },
    };
    try v.apply(tree(2, "http://x/", &page));

    up = try v.consume(.auto);
    defer gpa.free(up.text);
    try std.testing.expectEqual(Kind.full, up.kind);
    try std.testing.expect(std.mem.indexOf(u8, up.text, "Welcome") != null);
}

test "a coalesced delta rivaling the tree restates it in full" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();

    const before = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "paragraph", .name = "one" },
        .{ .id = 3, .parent = 1, .role = "paragraph", .name = "two" },
    };
    var up = try applyConsume(&v, tree(7, "http://x/", &before), .auto);
    gpa.free(up.text);

    // Everything changed: a delta would repeat the whole tree.
    const after = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Other" },
        .{ .id = 2, .parent = 1, .role = "paragraph", .name = "three" },
        .{ .id = 3, .parent = 1, .role = "paragraph", .name = "four" },
    };
    up = try applyConsume(&v, tree(7, "http://x/", &after), .auto);
    defer gpa.free(up.text);
    try std.testing.expectEqual(Kind.full, up.kind);
}

test "the history buffer bounds itself with an overflow marker" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();

    var name_buf: [600]u8 = undefined;
    @memset(&name_buf, 'x');
    const first = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "paragraph", .name = "seed" },
    };
    const up = try applyConsume(&v, tree(7, "http://x/", &first), .auto);
    gpa.free(up.text);

    // Each fold changes one long name; enough of them overflow 64KB.
    var i: u32 = 0;
    while (i < 200) : (i += 1) {
        const nodes = [_]InNode{
            .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
            .{ .id = 2, .parent = 1, .role = "paragraph", .name = name_buf[0 .. 590 - (i % 2)] },
        };
        try v.apply(tree(7, "http://x/", &nodes));
    }
    const hist = try v.consume(.history);
    defer gpa.free(hist.text);
    try std.testing.expect(std.mem.endsWith(u8, hist.text, HISTORY_OVERFLOW));
    try std.testing.expect(hist.text.len <= MAX_HISTORY + HISTORY_OVERFLOW.len);
}

test "a modal hiding the page keeps ids; closing it restores them unlisted" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();

    const page = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Hosts" },
        .{ .id = 2, .parent = 1, .role = "banner", .name = "" },
        .{ .id = 3, .parent = 2, .role = "button", .name = "Account" },
        .{ .id = 4, .parent = 1, .role = "navigation", .name = "Main" },
        .{ .id = 5, .parent = 4, .role = "link", .name = "Sites" },
        .{ .id = 6, .parent = 4, .role = "link", .name = "Hosts" },
        .{ .id = 7, .parent = 1, .role = "main", .name = "" },
        .{ .id = 8, .parent = 7, .role = "button", .name = "Delete" },
    };
    var up = try applyConsume(&v, tree(7, "http://x/", &page), .auto);
    gpa.free(up.text);
    const nav = v.sidFor(4);
    const del = v.sidFor(8);

    // The dialog opens and everything else goes aria-hidden: the walk
    // no longer lists it, and the engine ids of the hidden elements
    // survive (WeakMap on the page side).
    const modal = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Hosts" },
        .{ .id = 9, .parent = 1, .role = "alertdialog", .name = "Confirm" },
        .{ .id = 10, .parent = 9, .role = "button", .name = "Cancel", .states = "focused" },
        .{ .id = 11, .parent = 9, .role = "button", .name = "Confirm" },
    };
    up = try applyConsume(&v, tree(7, "http://x/", &modal), .auto);
    gpa.free(up.text);
    try std.testing.expectEqual(Kind.full, up.kind);
    const dlg = v.sidFor(9);

    // Escape: the same elements come back under their old ids, and
    // the client is told so on one line instead of being re-sent the
    // whole page. The dialog's removal is folded to its root.
    up = try applyConsume(&v, tree(7, "http://x/", &page), .auto);
    defer gpa.free(up.text);
    try std.testing.expectEqual(Kind.delta, up.kind);
    try std.testing.expectEqual(nav, v.sidFor(4));
    try std.testing.expectEqual(del, v.sidFor(8));
    try std.testing.expect(std.mem.indexOf(u8, up.text, "+ [") == null);
    try std.testing.expect(std.mem.indexOf(u8, up.text, "restored unchanged:") != null);
    var buf: [64]u8 = undefined;
    const nav_line = try std.fmt.bufPrint(&buf, "[{d}] navigation \"Main\" (3 nodes)", .{nav});
    try std.testing.expect(std.mem.indexOf(u8, up.text, nav_line) != null);
    var buf2: [64]u8 = undefined;
    const gone_line = try std.fmt.bufPrint(&buf2, "- [{d}] alertdialog \"Confirm\" (+2 descendants)\n", .{dlg});
    try std.testing.expect(std.mem.indexOf(u8, up.text, gone_line) != null);
    try std.testing.expect(std.mem.indexOf(u8, up.text, "Cancel") == null);
    try std.testing.expectEqual(@as(usize, 1), up.changes);
}

test "a node that returns changed is reported as a restored change" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    const page = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "region", .name = "panel" },
        .{ .id = 3, .parent = 2, .role = "textbox", .name = "Name", .value = "old" },
        .{ .id = 4, .parent = 2, .role = "button", .name = "Save" },
    };
    var up = try applyConsume(&v, tree(7, "http://x/", &page), .auto);
    gpa.free(up.text);
    const box = v.sidFor(3);
    const hidden_page = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
    };
    up = try applyConsume(&v, tree(7, "http://x/", &hidden_page), .auto);
    gpa.free(up.text);
    const back = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "region", .name = "panel" },
        .{ .id = 3, .parent = 2, .role = "textbox", .name = "Name", .value = "new" },
        .{ .id = 4, .parent = 2, .role = "button", .name = "Save" },
    };
    up = try applyConsume(&v, tree(7, "http://x/", &back), .auto);
    defer gpa.free(up.text);
    try std.testing.expectEqual(Kind.delta, up.kind);
    try std.testing.expectEqual(box, v.sidFor(3));
    var buf: [64]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, "~ [{d}] textbox \"Name\" value=\"new\" (restored)\n", .{box});
    try std.testing.expect(std.mem.indexOf(u8, up.text, line) != null);
    // The region and the Save button came back unchanged, as one line.
    try std.testing.expect(std.mem.indexOf(u8, up.text, "restored unchanged: [") != null);
    try std.testing.expect(std.mem.indexOf(u8, up.text, "+ [") == null);
}

test "a removed subtree is folded to its root" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    const page = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "heading", .name = "keep" },
        .{ .id = 3, .parent = 1, .role = "table", .name = "" },
        .{ .id = 4, .parent = 3, .role = "row", .name = "" },
        .{ .id = 5, .parent = 4, .role = "cell", .name = "a" },
        .{ .id = 6, .parent = 4, .role = "cell", .name = "b" },
        .{ .id = 7, .parent = 3, .role = "row", .name = "" },
        .{ .id = 8, .parent = 7, .role = "cell", .name = "c" },
    };
    var up = try applyConsume(&v, tree(7, "http://x/", &page), .auto);
    gpa.free(up.text);
    const table = v.sidFor(3);
    const smaller = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "heading", .name = "keep" },
        .{ .id = 9, .parent = 1, .role = "paragraph", .name = "empty" },
    };
    up = try applyConsume(&v, tree(7, "http://x/", &smaller), .auto);
    defer gpa.free(up.text);
    try std.testing.expectEqual(Kind.delta, up.kind);
    var buf: [64]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, "- [{d}] table \"\" (+5 descendants)\n", .{table});
    try std.testing.expect(std.mem.indexOf(u8, up.text, line) != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, up.text, "- ["));
    try std.testing.expectEqual(@as(usize, 2), up.changes);
}

test "a navigation summarises the superseded document and carries a late shell" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    const page1 = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "One" },
        .{ .id = 2, .parent = 1, .role = "navigation", .name = "Site" },
        .{ .id = 3, .parent = 2, .role = "link", .name = "Home" },
        .{ .id = 4, .parent = 2, .role = "link", .name = "Docs" },
        .{ .id = 5, .parent = 2, .role = "link", .name = "About" },
        .{ .id = 6, .parent = 1, .role = "paragraph", .name = "page one" },
        .{ .id = 7, .parent = 1, .role = "paragraph", .name = "more one" },
    };
    var up = try applyConsume(&v, tree(11, "http://x/1", &page1), .auto);
    gpa.free(up.text);
    const nav = v.sidFor(2);
    const home = v.sidFor(3);

    // The new document's first walk is the bare shell (a client-side
    // app that has not rendered yet); nothing carries, nothing is sent.
    const bare = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Two" },
    };
    try v.apply(tree(12, "http://x/2", &bare));
    // Its second walk renders the same nav plus new content: the nav
    // still carries from the previous document's pool.
    const page2 = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Two" },
        .{ .id = 2, .parent = 1, .role = "navigation", .name = "Site" },
        .{ .id = 3, .parent = 2, .role = "link", .name = "Home" },
        .{ .id = 4, .parent = 2, .role = "link", .name = "Docs" },
        .{ .id = 5, .parent = 2, .role = "link", .name = "About" },
        .{ .id = 6, .parent = 1, .role = "paragraph", .name = "page two" },
    };
    up = try applyConsume(&v, tree(12, "http://x/2", &page2), .auto);
    defer gpa.free(up.text);
    try std.testing.expectEqual(Kind.delta, up.kind);
    try std.testing.expectEqual(nav, v.sidFor(2));
    try std.testing.expectEqual(home, v.sidFor(3));
    try std.testing.expect(std.mem.indexOf(u8, up.text, "carried [") != null);
    try std.testing.expect(std.mem.indexOf(u8, up.text, "previous document dropped (3 nodes)\n") != null);
    // The old paragraphs are not itemised, the nav is not re-sent.
    try std.testing.expect(std.mem.indexOf(u8, up.text, "- [") == null);
    try std.testing.expect(std.mem.indexOf(u8, up.text, "Home") == null);
    try std.testing.expect(std.mem.indexOf(u8, up.text, "page two") != null);
}

test "a scoped consume advances the base for that subtree only" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    const page = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "region", .name = "left" },
        .{ .id = 3, .parent = 2, .role = "button", .name = "L1" },
        .{ .id = 4, .parent = 1, .role = "region", .name = "right" },
        .{ .id = 5, .parent = 4, .role = "button", .name = "R1" },
    };
    var up = try applyConsume(&v, tree(7, "http://x/", &page), .auto);
    gpa.free(up.text);
    const left = v.sidFor(2);
    // Both regions gain a child; only the left one is peeked at.
    const grown = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "region", .name = "left" },
        .{ .id = 3, .parent = 2, .role = "button", .name = "L1" },
        .{ .id = 6, .parent = 2, .role = "button", .name = "L2" },
        .{ .id = 4, .parent = 1, .role = "region", .name = "right" },
        .{ .id = 5, .parent = 4, .role = "button", .name = "R1" },
        .{ .id = 7, .parent = 4, .role = "button", .name = "R2" },
    };
    try v.apply(tree(7, "http://x/", &grown));
    const scoped = try v.consumeScoped(left);
    defer gpa.free(scoped);
    try std.testing.expect(std.mem.indexOf(u8, scoped, "L2") != null);
    try std.testing.expect(std.mem.indexOf(u8, scoped, "R2") == null);
    // The next unscoped delta owes the caller R2 but not L2.
    up = try v.consume(.auto);
    defer gpa.free(up.text);
    try std.testing.expectEqual(Kind.delta, up.kind);
    try std.testing.expect(std.mem.indexOf(u8, up.text, "R2") != null);
    try std.testing.expect(std.mem.indexOf(u8, up.text, "L2") == null);
}

test "a hidden element returning beside its carried look-alike keeps one id each" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    const page = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "list", .name = "" },
        .{ .id = 3, .parent = 2, .role = "listitem", .name = "row" },
    };
    const up = try applyConsume(&v, tree(7, "http://x/", &page), .auto);
    gpa.free(up.text);
    const row = v.sidFor(3);
    // Row 3 hides while a re-rendered identical row 9 appears: 9
    // inherits the id through the anchored intra-document carry.
    const swapped = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "list", .name = "" },
        .{ .id = 9, .parent = 2, .role = "listitem", .name = "row" },
    };
    try v.apply(tree(7, "http://x/", &swapped));
    try std.testing.expectEqual(row, v.sidFor(9));
    // Then 3 comes back next to 9: both bind to the same id, so the
    // first in document order keeps it and the other is fresh.
    const both = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "list", .name = "" },
        .{ .id = 9, .parent = 2, .role = "listitem", .name = "row" },
        .{ .id = 3, .parent = 2, .role = "listitem", .name = "row" },
    };
    try v.apply(tree(7, "http://x/", &both));
    try std.testing.expectEqual(row, v.sidFor(9));
    try std.testing.expect(v.sidFor(3) != 0 and v.sidFor(3) != row);
    try std.testing.expectEqual(@as(u32, 9), v.eidFor(row));
}

test "added subtrees nest by indentation instead of repeating under lines" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    const page = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "main", .name = "" },
    };
    var up = try applyConsume(&v, tree(7, "http://x/", &page), .auto);
    gpa.free(up.text);
    const main_sid = v.sidFor(2);
    const grown = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "main", .name = "" },
        .{ .id = 3, .parent = 2, .role = "table", .name = "" },
        .{ .id = 4, .parent = 3, .role = "row", .name = "" },
        .{ .id = 5, .parent = 4, .role = "cell", .name = "a" },
        .{ .id = 6, .parent = 3, .role = "row", .name = "" },
        .{ .id = 7, .parent = 6, .role = "cell", .name = "b" },
    };
    up = try applyConsume(&v, tree(7, "http://x/", &grown), .auto);
    defer gpa.free(up.text);
    try std.testing.expectEqual(Kind.delta, up.kind);
    var buf: [256]u8 = undefined;
    const want = try std.fmt.bufPrint(&buf,
        \\delta rev 1->2
        \\under [{d}] main ""
        \\+ [{d}] table {{2 children}}
        \\+   [{d}] row {{1 children}}
        \\+     [{d}] cell "a"
        \\+   [{d}] row {{1 children}}
        \\+     [{d}] cell "b"
        \\
    , .{ main_sid, v.sidFor(3), v.sidFor(4), v.sidFor(5), v.sidFor(6), v.sidFor(7) });
    try std.testing.expectEqualStrings(want, up.text);
}

test "scoped consumes alone never make an unscoped delta claim unchanged" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    const page = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Sign in" },
        .{ .id = 2, .parent = 1, .role = "form", .name = "" },
        .{ .id = 3, .parent = 2, .role = "textbox", .name = "Email" },
        .{ .id = 4, .parent = 2, .role = "button", .name = "Sign in" },
    };
    try v.apply(tree(7, "http://x/", &page));
    const scoped = try v.consumeScoped(v.sidFor(3));
    defer gpa.free(scoped);
    try std.testing.expect(!v.base_ok);
    const up = try v.consume(.auto);
    defer gpa.free(up.text);
    try std.testing.expectEqual(Kind.full, up.kind);
    try std.testing.expect(std.mem.indexOf(u8, up.text, "Sign in") != null);
}

/// The field case behind scoped deltas: a confirm button clicked with
/// the follow-up scoped to its alertdialog, which the click closes.
const confirm_page = [_]InNode{
    .{ .id = 1, .parent = 0, .role = "document", .name = "Admin" },
    .{ .id = 2, .parent = 1, .role = "navigation", .name = "Sidebar" },
    .{ .id = 3, .parent = 2, .role = "link", .name = "Servers" },
    .{ .id = 4, .parent = 2, .role = "link", .name = "Settings" },
    .{ .id = 5, .parent = 1, .role = "main", .name = "" },
    .{ .id = 6, .parent = 5, .role = "heading", .name = "daystrom-incus" },
    .{ .id = 7, .parent = 5, .role = "cell", .name = "certificate: unconfirmed" },
    .{ .id = 8, .parent = 1, .role = "alertdialog", .name = "Confirm certificate fingerprint" },
    .{ .id = 9, .parent = 8, .role = "button", .name = "Confirm" },
    .{ .id = 10, .parent = 8, .role = "button", .name = "Cancel" },
    .{ .id = 11, .parent = 1, .role = "status", .name = "" },
};

const confirmed_page = [_]InNode{
    .{ .id = 1, .parent = 0, .role = "document", .name = "Admin" },
    .{ .id = 2, .parent = 1, .role = "navigation", .name = "Sidebar" },
    .{ .id = 3, .parent = 2, .role = "link", .name = "Servers" },
    .{ .id = 4, .parent = 2, .role = "link", .name = "Settings" },
    .{ .id = 5, .parent = 1, .role = "main", .name = "" },
    .{ .id = 6, .parent = 5, .role = "heading", .name = "daystrom-incus" },
    .{ .id = 7, .parent = 5, .role = "cell", .name = "certificate: confirmed" },
    .{ .id = 11, .parent = 1, .role = "status", .name = "" },
    .{ .id = 12, .parent = 11, .role = "paragraph", .name = "Server certificate of daystrom-incus confirmed." },
};

test "a scoped follow-up whose dialog closed names it and leads with the toast" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    const up = try applyConsume(&v, tree(7, "http://x/", &confirm_page), .auto);
    gpa.free(up.text);
    const dialog = v.sidFor(8);
    const status = v.sidFor(11);
    try v.apply(tree(7, "http://x/", &confirmed_page));

    const su = try v.consumeScopedDelta(dialog);
    defer gpa.free(su.text);
    try std.testing.expectEqual(ScopeState.ancestor, su.state);
    try std.testing.expectEqual(Kind.delta, su.kind);
    var lines = std.mem.splitScalar(u8, su.text, '\n');
    _ = lines.next();
    var buf: [256]u8 = undefined;
    const scope_line = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, scope_line, try std.fmt.bufPrint(&buf, SCOPE_ANCESTOR_FMT, .{ dialog, v.sidFor(1) })));
    try std.testing.expect(std.mem.indexOf(u8, scope_line, "alertdialog \"Confirm certificate fingerprint\"") != null);
    const live_line = lines.next().?;
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(&buf, "live: [{d}] status \"Server certificate of daystrom-incus confirmed.\"", .{status}),
        live_line,
    );
    // What changed, never the unchanged chrome.
    try std.testing.expect(std.mem.indexOf(u8, su.text, "certificate: confirmed") != null);
    try std.testing.expect(std.mem.indexOf(u8, su.text, "Servers") == null);
    try std.testing.expect(std.mem.indexOf(u8, su.text, "Sidebar") == null);
    // The whole page was consumed: nothing is owed afterwards.
    const after = try v.consume(.auto);
    defer gpa.free(after.text);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, std.mem.trimEnd(u8, after.text, "\n"), "\n"));
}

test "a scoped follow-up re-resolves a region the server replaced" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    const page = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Overview" },
        .{ .id = 2, .parent = 1, .role = "navigation", .name = "Sidebar" },
        .{ .id = 3, .parent = 2, .role = "link", .name = "Servers" },
        .{ .id = 4, .parent = 1, .role = "main", .name = "" },
        .{ .id = 5, .parent = 4, .role = "region", .name = "Checks" },
        .{ .id = 6, .parent = 5, .role = "cell", .name = "posture: failing" },
        .{ .id = 7, .parent = 5, .role = "button", .name = "Check again" },
    };
    const up = try applyConsume(&v, tree(7, "http://x/", &page), .auto);
    gpa.free(up.text);
    const old_region = v.sidFor(5);
    // Live-replaced: fresh elements, different content, same region.
    const replaced = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Overview" },
        .{ .id = 2, .parent = 1, .role = "navigation", .name = "Sidebar" },
        .{ .id = 3, .parent = 2, .role = "link", .name = "Servers" },
        .{ .id = 4, .parent = 1, .role = "main", .name = "" },
        .{ .id = 20, .parent = 4, .role = "region", .name = "Checks" },
        .{ .id = 21, .parent = 20, .role = "cell", .name = "posture: passing" },
        .{ .id = 22, .parent = 20, .role = "button", .name = "Check again" },
    };
    try v.apply(tree(7, "http://x/", &replaced));
    const new_region = v.sidFor(20);
    try std.testing.expect(new_region != old_region);

    const su = try v.consumeScopedDelta(old_region);
    defer gpa.free(su.text);
    try std.testing.expectEqual(ScopeState.replaced, su.state);
    try std.testing.expectEqual(new_region, su.sid);
    var buf: [64]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, su.text, try std.fmt.bufPrint(&buf, SCOPE_REPLACED_FMT, .{ old_region, new_region })) != null);
    try std.testing.expect(std.mem.indexOf(u8, su.text, "posture: passing") != null);
    try std.testing.expect(std.mem.indexOf(u8, su.text, "Servers") == null);
    // Neither the old region's removal nor the new one is owed again.
    const after = try v.consume(.auto);
    defer gpa.free(after.text);
    try std.testing.expect(std.mem.indexOf(u8, after.text, "Checks") == null);
    try std.testing.expect(std.mem.indexOf(u8, after.text, "posture") == null);
}

test "a surviving scope answers its own delta plus live regions from outside it" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    const page = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "region", .name = "left" },
        .{ .id = 3, .parent = 2, .role = "button", .name = "L1" },
        .{ .id = 4, .parent = 1, .role = "region", .name = "right" },
        .{ .id = 5, .parent = 4, .role = "button", .name = "R1" },
        .{ .id = 6, .parent = 1, .role = "status", .name = "" },
    };
    var up = try applyConsume(&v, tree(7, "http://x/", &page), .auto);
    gpa.free(up.text);
    const left = v.sidFor(2);
    const grown = [_]InNode{
        .{ .id = 1, .parent = 0, .role = "document", .name = "Demo" },
        .{ .id = 2, .parent = 1, .role = "region", .name = "left" },
        .{ .id = 3, .parent = 2, .role = "button", .name = "L1" },
        .{ .id = 7, .parent = 2, .role = "button", .name = "L2" },
        .{ .id = 4, .parent = 1, .role = "region", .name = "right" },
        .{ .id = 5, .parent = 4, .role = "button", .name = "R1" },
        .{ .id = 8, .parent = 4, .role = "button", .name = "R2" },
        .{ .id = 6, .parent = 1, .role = "status", .name = "" },
        .{ .id = 9, .parent = 6, .role = "text", .name = "Saved" },
    };
    try v.apply(tree(7, "http://x/", &grown));
    const su = try v.consumeScopedDelta(left);
    defer gpa.free(su.text);
    try std.testing.expectEqual(ScopeState.live, su.state);
    try std.testing.expectEqual(Kind.delta, su.kind);
    var buf: [128]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, su.text, try std.fmt.bufPrint(&buf, "delta scope [{d}] rev ", .{left})));
    try std.testing.expect(std.mem.indexOf(u8, su.text, "\"L2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, su.text, "\"L1\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, su.text, "R2") == null);
    try std.testing.expect(std.mem.indexOf(u8, su.text, "live: [") != null);
    try std.testing.expect(std.mem.indexOf(u8, su.text, "\"Saved\"") != null);
    // Outside the scope only R2 is still owed: L2 and the toast were seen.
    up = try v.consume(.auto);
    defer gpa.free(up.text);
    try std.testing.expect(std.mem.indexOf(u8, up.text, "R2") != null);
    try std.testing.expect(std.mem.indexOf(u8, up.text, "L2") == null);
    try std.testing.expect(std.mem.indexOf(u8, up.text, "Saved") == null);
}

test "an explicit scoped snapshot of a vanished root says so and consumes nothing" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    const up = try applyConsume(&v, tree(7, "http://x/", &confirm_page), .auto);
    gpa.free(up.text);
    const dialog = v.sidFor(8);
    try v.apply(tree(7, "http://x/", &confirmed_page));
    const scoped = try v.consumeScoped(dialog);
    defer gpa.free(scoped);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, scoped, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, scoped, "nothing shown") != null);
    try std.testing.expect(std.mem.indexOf(u8, scoped, "Servers") == null);
    // The page's changes are still owed to the next delta.
    const after = try v.consume(.auto);
    defer gpa.free(after.text);
    try std.testing.expect(std.mem.indexOf(u8, after.text, "certificate: confirmed") != null);
}

test "an unscoped delta leads with a changed live region too" {
    const gpa = std.testing.allocator;
    var v = View.init(gpa);
    defer v.deinit();
    var up = try applyConsume(&v, tree(7, "http://x/", &confirm_page), .auto);
    gpa.free(up.text);
    up = try applyConsume(&v, tree(7, "http://x/", &confirmed_page), .auto);
    defer gpa.free(up.text);
    try std.testing.expectEqual(Kind.delta, up.kind);
    var lines = std.mem.splitScalar(u8, up.text, '\n');
    _ = lines.next();
    try std.testing.expect(std.mem.startsWith(u8, lines.next().?, "live: ["));
}

test "liveText joins distinct names and cuts on a character boundary" {
    var nodes = @as([3]Node, @splat(undefined));
    const names = [_][]const u8{ "Saved", "Saved", &@as([290:0]u8, @splat('x')) ++ "\u{00e9}\u{00e9}\u{00e9}" };
    for (&nodes, names) |*nd, nm| {
        nd.* = std.mem.zeroes(Node);
        nd.name = @constCast(nm);
    }
    var buf: [LIVE_TEXT_MAX]u8 = undefined;
    const t = liveText(&buf, &nodes);
    try std.testing.expect(std.mem.startsWith(u8, t, "Saved / xxx"));
    try std.testing.expect(std.mem.endsWith(u8, t, "..."));
    try std.testing.expect(t.len <= LIVE_TEXT_MAX);
    try std.testing.expect(std.unicode.utf8ValidateSlice(t));
}
