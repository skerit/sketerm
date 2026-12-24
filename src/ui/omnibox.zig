//! Omnibox — the web face's as-you-type address-bar dropdown.
//!
//! A GtkPopover under the address entry, and one of the two views over
//! the shared suggestion model (`src/util/suggest.zig`); the command
//! palette is the other. Sources, in weight order: the typed input's
//! URL/search reading, open web tabs (switch, don't navigate), cached
//! bookmarks, daemon-side history (async), and the command catalogue
//! the palette is built from — so an action can be run from the address
//! bar without a second ranking implementation existing anywhere.
//!
//! The entry is NEVER blocked: history rides the webstore's
//! non-blocking socket and the dropdown re-renders when a reply lands.
//!
//! Staleness and liveness are separate mechanisms here, deliberately.
//! A superseded history reply is dropped by the model's GENERATION
//! (`Model.accepts`), which used to be hand-rolled against two anchor
//! bytes. `webstore.cancelFor` stays, but for the other problem: it
//! stops a reply dispatching into freed user-data after `sever`. The
//! generation could not do that and dropping the cancel would be a
//! use-after-free, so both remain and neither is redundant.
//!
//! Lifetime is the webreader shape: created by WebFace, `sever`ed at
//! the face's prepare-destroy choke point (mechanism 2 — one
//! disconnect for everything carrying this omnibox as user-data, plus
//! the debounce timer), destroyed from WebFace.deinit. Webstore
//! replies resolve through two distinct anchor bytes so cancelling a
//! superseded history query never drops the bookmark fetch.

const std = @import("std");
const c = @import("../c.zig").c;
const autofill = @import("../util/autofill.zig");
const cast = @import("../util/cast.zig");
const suggest = @import("../util/suggest.zig");
const commandcat = @import("commandcat.zig");
const iconload = @import("iconload.zig");
const palette = @import("palette.zig");
const webstore = @import("webstore.zig");
const webface = @import("webface.zig");
const window_mod = @import("window.zig");
const WebFace = webface.WebFace;

const DEBOUNCE_MS: c_uint = 120;
const MAX_ROWS: usize = 10;
const HISTORY_MAX: u32 = 8;
/// Pages the bar completes from, those gone to most.
const PAGES_MAX: u32 = 200;

pub const Omnibox = struct {
    allocator: std.mem.Allocator,
    face: *WebFace,
    entry: *c.GtkWidget,
    popover: *c.GtkWidget,
    listbox: *c.GtkWidget,

    /// Per-merge strings. Reset from the model's `on_before_merge`,
    /// because an async reply starts a merge without the view asking.
    render_arena: std.heap.ArenaAllocator,
    /// History hits for the CURRENT query, duplicated out of the reply
    /// payload (the payload dies with the dispatch).
    hist_arena: std.heap.ArenaAllocator,
    hits: std.ArrayList(webstore.HistoryHit) = .empty,
    /// Bookmark cache: fetched once per dropdown session, filtered
    /// locally per keystroke.
    bm_arena: std.heap.ArenaAllocator,
    bookmarks: std.ArrayList(webstore.BookmarkEntry) = .empty,
    bm_state: enum { empty, loading, ready } = .empty,
    /// What the palette would offer over this page (`loadCommands`).
    cat_arena: std.heap.ArenaAllocator,
    catalog: std.ArrayList(commandcat.Row) = .empty,
    feed: commandcat.Feed = .{},

    /// Stable storage: `model` borrows this slice for its lifetime.
    sources: [5]suggest.Source = undefined,
    model: suggest.Model = undefined,
    /// Rows currently shown, parallel to the listbox children.
    shown: std.ArrayList(suggest.Candidate) = .empty,

    /// What the user typed: the bar may show more (`filled`).
    typed_buf: [suggest.query_max]u8 = undefined,
    typed_len: usize = 0,
    /// The rest of an address the bar wrote after it, selected, so that the
    /// next key takes its place.
    filled: ?struct { text: []const u8, url: []const u8 } = null,
    fill_arena: std.heap.ArenaAllocator,
    /// The user's last change added to the text, so the bar may as well.
    may_fill: bool = false,
    fill_id: c.guint = 0,
    /// Pages of the history to complete from, asked for once per visit to
    /// the bar.
    pages_arena: std.heap.ArenaAllocator,
    pages: []const autofill.Page = &.{},
    pages_asked: bool = false,

    debounce_id: c.guint = 0,
    /// Distinct webstore-callback anchors: cancelling one class of
    /// pending reply must not drop the other.
    hist_anchor: u8 = 0,
    bm_anchor: u8 = 0,
    pages_anchor: u8 = 0,
    /// Model generation the outstanding history request answers.
    hist_gen: u64 = 0,
    severed: bool = false,

    pub fn create(allocator: std.mem.Allocator, face: *WebFace, entry: *c.GtkWidget) !*Omnibox {
        const self = try allocator.create(Omnibox);
        self.* = .{
            .allocator = allocator,
            .face = face,
            .entry = entry,
            .popover = undefined,
            .listbox = undefined,
            .render_arena = std.heap.ArenaAllocator.init(allocator),
            .hist_arena = std.heap.ArenaAllocator.init(allocator),
            .bm_arena = std.heap.ArenaAllocator.init(allocator),
            .cat_arena = std.heap.ArenaAllocator.init(allocator),
            .fill_arena = std.heap.ArenaAllocator.init(allocator),
            .pages_arena = std.heap.ArenaAllocator.init(allocator),
        };
        errdefer allocator.destroy(self);

        // Autohide OFF: the popover must never grab focus away from
        // the entry the user is typing into.
        const pop = c.gtk_popover_new();
        c.gtk_popover_set_autohide(@ptrCast(pop), 0);
        c.gtk_popover_set_has_arrow(@ptrCast(pop), 0);
        c.gtk_popover_set_position(@ptrCast(pop), c.GTK_POS_BOTTOM);
        c.gtk_widget_set_parent(pop, entry);
        self.popover = pop;

        const scroller = c.gtk_scrolled_window_new();
        c.gtk_scrolled_window_set_policy(@ptrCast(scroller), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
        c.gtk_scrolled_window_set_propagate_natural_height(@ptrCast(scroller), 1);
        c.gtk_scrolled_window_set_max_content_height(@ptrCast(scroller), 360);
        c.gtk_widget_set_size_request(scroller, 480, -1);

        const listbox = c.gtk_list_box_new();
        c.gtk_list_box_set_selection_mode(@ptrCast(listbox), c.GTK_SELECTION_SINGLE);
        c.gtk_widget_set_can_focus(listbox, 0);
        _ = c.g_signal_connect_data(@ptrCast(listbox), "row-activated", @ptrCast(&onRowActivated), self, null, 0);
        self.listbox = listbox;
        c.gtk_scrolled_window_set_child(@ptrCast(scroller), listbox);
        c.gtk_popover_set_child(@ptrCast(pop), scroller);

        self.sources = .{
            .{ .ctx = self, .query = inputSource, .activate = &activateNavigate },
            .{ .ctx = self, .weight = 0.9, .query = tabsSource, .activate = &activateTab },
            .{ .ctx = self, .weight = 0.85, .query = bookmarksSource, .activate = &activateUrl },
            .{
                .ctx = self,
                .normalize = true,
                .weight = 0.8,
                .query = historySource,
                .refresh = &historyRefresh,
                .activate = &activateUrl,
            },
            // Well below every navigating source: an address bar is for
            // addresses first. A command has to be named almost exactly
            // before it outranks what the typed text already means.
            self.feed.source(&activateCommand, self, 0.5),
        };
        self.model = suggest.Model.init(allocator, &self.sources, MAX_ROWS);
        self.model.view_ctx = self;
        self.model.on_before_merge = &resetRenderArena;
        self.model.on_changed = &onRanked;

        // As-you-type refresh, debounced. `changed` also fires for the
        // programmatic address rewrite on navigation, which only ever
        // touches an UNFOCUSED entry — the focus gate filters it out.
        _ = c.g_signal_connect_data(@ptrCast(entry), "changed", @ptrCast(&onChanged), self, null, 0);

        // CAPTURE phase, the palette's trick: the entry's inner
        // GtkText swallows Return at the target phase.
        const keys = c.gtk_event_controller_key_new();
        c.gtk_event_controller_set_propagation_phase(@ptrCast(keys), c.GTK_PHASE_CAPTURE);
        _ = c.g_signal_connect_data(@ptrCast(keys), "key-pressed", @ptrCast(&onKeyPressed), self, null, 0);
        c.gtk_widget_add_controller(entry, @ptrCast(keys));

        // Focus leaving the entry dismisses the dropdown (rows are
        // not focusable, so clicking one never counts as leaving).
        const focus = c.gtk_event_controller_focus_new();
        _ = c.g_signal_connect_data(@ptrCast(focus), "leave", @ptrCast(&onFocusLeave), self, null, 0);
        c.gtk_widget_add_controller(entry, @ptrCast(focus));

        return self;
    }

    /// The face's prepare-destroy choke point: disconnect everything
    /// resolving to this omnibox, stop the timer, drop pending
    /// webstore replies, unparent the popover while the entry still
    /// exists. Idempotent.
    pub fn sever(self: *Omnibox, widgets_dead: bool) void {
        if (self.severed) return;
        self.severed = true;
        if (self.debounce_id != 0) {
            _ = c.g_source_remove(self.debounce_id);
            self.debounce_id = 0;
        }
        if (self.fill_id != 0) _ = c.g_source_remove(self.fill_id);
        self.fill_id = 0;
        webstore.cancelFor(@ptrCast(&self.pages_anchor));
        webstore.cancelFor(@ptrCast(&self.hist_anchor));
        webstore.cancelFor(@ptrCast(&self.bm_anchor));
        if (!widgets_dead) {
            // The key/focus controllers live ON the entry; matching by
            // data severs their handlers, and the controllers
            // themselves die with the widget.
            inline for (.{ self.entry, self.listbox }) |w| {
                _ = c.g_signal_handlers_disconnect_matched(
                    @ptrCast(w),
                    c.G_SIGNAL_MATCH_DATA,
                    0,
                    0,
                    null,
                    null,
                    @ptrCast(self),
                );
            }
            if (c.gtk_widget_get_parent(self.popover) != null)
                c.gtk_widget_unparent(self.popover);
        }
    }

    pub fn destroy(self: *Omnibox) void {
        self.sever(true);
        self.model.deinit();
        self.shown.deinit(self.allocator);
        self.hits.deinit(self.allocator);
        self.bookmarks.deinit(self.allocator);
        self.render_arena.deinit();
        self.hist_arena.deinit();
        self.bm_arena.deinit();
        self.cat_arena.deinit();
        self.fill_arena.deinit();
        self.pages_arena.deinit();
        self.allocator.destroy(self);
    }

    // ---- input ------------------------------------------------------

    fn onChanged(_: *c.GtkEditable, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(Omnibox, user);
        if (c.getenv("SKETERM_DEBUG_OMNI") != null)
            std.debug.print("omni: changed severed={} focus={}\n", .{ self.severed, webface.focusWithin(self.entry) });
        if (self.severed) return;
        // Programmatic rewrites only touch an unfocused entry.
        // (`focusWithin`, not `has_focus`: an entry's focus lives on
        // its inner GtkText, so `has_focus` on the entry never fires
        // and the dropdown would never open.)
        if (!webface.focusWithin(self.entry)) return;
        self.noteTyped();
        if (self.debounce_id != 0) _ = c.g_source_remove(self.debounce_id);
        self.debounce_id = c.g_timeout_add(DEBOUNCE_MS, &onDebounce, self);
    }

    fn onDebounce(user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(Omnibox, user);
        self.debounce_id = 0;
        if (self.severed) return 0;
        const text = self.typed_buf[0..self.typed_len];
        if (text.len == 0) {
            self.model.setQuery("");
            self.hide();
            return 0;
        }
        if (self.bm_state == .empty) {
            self.bm_state = .loading;
            if (!webstore.bookmarkList(self.allocator, @ptrCast(&self.bm_anchor), &onBookmarksReply))
                self.bm_state = .empty; // degraded daemon: filter nothing
        }
        self.loadCommands();
        self.model.setQuery(text);
        return 0; // one-shot
    }

    fn barText(self: *Omnibox) []const u8 {
        const text = c.gtk_editable_get_text(@ptrCast(self.entry)) orelse return "";
        return std.mem.span(@as([*:0]const u8, @ptrCast(text)));
    }

    /// The text of the bar changed. A deletion at its end leaves less than
    /// was typed, and must not be filled up again.
    fn noteTyped(self: *Omnibox) void {
        const text = self.barText();
        // Our own change, or the same text again.
        if (self.filled) |f| if (std.mem.eql(u8, text, f.text)) return;
        self.filled = null;
        const before = self.typed_buf[0..self.typed_len];
        self.may_fill = !std.mem.startsWith(u8, before, text) and text.len <= self.typed_buf.len;
        self.typed_len = @min(text.len, self.typed_buf.len);
        std.mem.copyForwards(u8, self.typed_buf[0..self.typed_len], text[0..self.typed_len]);
        if (!self.pages_asked)
            self.pages_asked = webstore.historyQuery(self.allocator, "", PAGES_MAX, @ptrCast(&self.pages_anchor), &onPagesReply);
        // The entry puts its cursor after the typed key once this returns.
        // Before the next key, which would find the rest unselected.
        if (self.may_fill and self.fill_id == 0)
            self.fill_id = c.g_idle_add_full(c.G_PRIORITY_HIGH, @ptrCast(&onFill), self, null);
    }

    fn onFill(user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(Omnibox, user);
        self.fill_id = 0;
        if (!self.severed) self.fillIn();
        return 0;
    }

    /// Write the rest of the address after what was typed.
    fn fillIn(self: *Omnibox) void {
        const typed = self.typed_buf[0..self.typed_len];
        if (!self.may_fill or self.filled != null or !webface.focusWithin(self.entry) or !std.mem.eql(u8, typed, self.barText())) return;
        const bar: *c.GtkEditable = @ptrCast(self.entry);
        const chars = c.g_utf8_strlen(typed.ptr, @intCast(typed.len));
        if (c.gtk_editable_get_position(bar) != chars or c.gtk_editable_get_selection_bounds(bar, null, null) != 0) return;
        _ = self.fill_arena.reset(.retain_capacity);
        const arena = self.fill_arena.allocator();
        const pages = arena.alloc(autofill.Page, self.pages.len + self.bookmarks.items.len) catch return;
        @memcpy(pages[0..self.pages.len], self.pages);
        for (pages[self.pages.len..], self.bookmarks.items) |*page, bm| page.* = .{ .url = bm.url, .visits = autofill.ENOUGH, .score = 1 };
        const fill = autofill.complete(typed, pages) orelse return;
        self.filled = .{
            .text = std.mem.concat(arena, u8, &.{ typed, fill.rest }) catch return,
            .url = arena.dupe(u8, fill.url) catch return,
        };
        var at: c_int = @intCast(chars);
        c.gtk_editable_insert_text(bar, fill.rest.ptr, @intCast(fill.rest.len), &at);
        c.gtk_editable_select_region(bar, @intCast(chars), -1);
    }

    /// Read again which commands can act here. The rows on screen point
    /// into the list, so only just before the model ranks a new query.
    fn loadCommands(self: *Omnibox) void {
        self.feed.rows = &.{};
        self.catalog = .empty;
        _ = self.cat_arena.reset(.retain_capacity);
        const arena = self.cat_arena.allocator();
        const win = self.face.ownerWindow() orelse return;
        var moment = palette.momentOf(arena, win, self.face.pane) catch return;
        // `activateCommand` runs actions only.
        moment.domains = &.{};
        commandcat.build(arena, moment, &self.catalog) catch return;
        self.feed.rows = self.catalog.items;
    }

    fn onKeyPressed(
        _: *c.GtkEventControllerKey,
        keyval: c_uint,
        _: c_uint,
        _: c.GdkModifierType,
        user: ?*anyopaque,
    ) callconv(.c) c.gboolean {
        const self = cast.userData(Omnibox, user);
        if (self.severed) return 0;
        const shown = c.gtk_widget_get_visible(self.popover) != 0;
        switch (keyval) {
            c.GDK_KEY_Down, c.GDK_KEY_KP_Down => {
                if (!shown) return 0;
                self.moveSelection(1);
                return 1;
            },
            c.GDK_KEY_Up, c.GDK_KEY_KP_Up => {
                if (!shown) return 0;
                self.moveSelection(-1);
                return 1;
            },
            c.GDK_KEY_Return, c.GDK_KEY_KP_Enter => {
                if (shown) if (c.gtk_list_box_get_selected_row(@ptrCast(self.listbox))) |row| {
                    self.activateRow(row);
                    return 1;
                };
                // Without one, the entry's own Enter goes to its text.
                const f = self.filled orelse return 0;
                if (!std.mem.eql(u8, self.barText(), f.text)) return 0;
                self.hide();
                self.navigateTo(f.url);
                return 1;
            },
            c.GDK_KEY_Escape => {
                if (!shown) return 0;
                self.hide();
                return 1;
            },
            else => return 0,
        }
    }

    fn onFocusLeave(_: *c.GtkEventControllerFocus, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(Omnibox, user);
        if (self.severed) return;
        self.hide();
        self.filled = null;
        self.typed_len = 0;
        self.pages_asked = false;
    }

    fn onRowActivated(_: *c.GtkListBox, row: *c.GtkListBoxRow, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(Omnibox, user);
        if (self.severed) return;
        self.activateRow(row);
    }

    fn moveSelection(self: *Omnibox, delta: i32) void {
        const lb: *c.GtkListBox = @ptrCast(@alignCast(self.listbox));
        const cur = c.gtk_list_box_get_selected_row(lb);
        const cur_idx: i32 = if (cur == null) -1 else c.gtk_list_box_row_get_index(cur);
        const total: i32 = @intCast(self.shown.items.len);
        if (total == 0) return;
        var next = cur_idx + delta;
        if (next < 0) next = total - 1;
        if (next >= total) next = 0;
        const row = c.gtk_list_box_get_row_at_index(lb, next) orelse return;
        c.gtk_list_box_select_row(lb, row);
    }

    /// Dispatch is the candidate's own: the framework stamped each row
    /// with its source's activation, so there is no per-kind switch.
    fn activateRow(self: *Omnibox, row: *c.GtkListBoxRow) void {
        const idx = c.gtk_list_box_row_get_index(row);
        if (idx < 0 or @as(usize, @intCast(idx)) >= self.shown.items.len) return;
        const cand = self.shown.items[@intCast(idx)];
        self.hide();
        _ = cand.fire();
    }

    fn hide(self: *Omnibox) void {
        c.gtk_popover_popdown(@ptrCast(self.popover));
    }

    // ---- async replies ----------------------------------------------

    /// Kick the daemon-side history query for a new model generation.
    /// Hits belong to the query they answered, so a new one starts from
    /// none and the reply fills them back in.
    fn historyRefresh(ctx: ?*anyopaque, q: []const u8, gen: u64) void {
        const self: *Omnibox = @ptrCast(@alignCast(ctx.?));
        if (self.severed) return;
        self.hits.clearRetainingCapacity();
        _ = self.hist_arena.reset(.retain_capacity);
        self.hist_gen = gen;
        webstore.cancelFor(@ptrCast(&self.hist_anchor));
        if (q.len == 0) return;
        _ = webstore.historyQuery(self.allocator, q, HISTORY_MAX, @ptrCast(&self.hist_anchor), &onHistoryReply);
    }

    fn onHistoryReply(ctx: ?*anyopaque, ok: bool, payload: []const u8) void {
        const self: *Omnibox = @alignCast(@fieldParentPtr("hist_anchor", @as(*u8, @ptrCast(ctx.?))));
        if (self.severed or !ok) return;
        // Gate on staleness BEFORE storing: keeping a superseded
        // payload would rank answers to a question nobody asked.
        if (!self.model.accepts(self.hist_gen)) return;
        // The payload dies with this dispatch: keep our own copies.
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const parsed = webstore.parseHits(scratch.allocator(), payload);
        const arena = self.hist_arena.allocator();
        self.hits.clearRetainingCapacity();
        for (parsed) |hit| {
            self.hits.append(self.allocator, .{
                .url = arena.dupe(u8, hit.url) catch continue,
                .title = arena.dupe(u8, hit.title) catch continue,
                .visits = hit.visits,
                .last_ms = hit.last_ms,
                .score = hit.score,
            }) catch break;
        }
        self.model.remerge();
    }

    fn onPagesReply(ctx: ?*anyopaque, ok: bool, payload: []const u8) void {
        const self: *Omnibox = @alignCast(@fieldParentPtr("pages_anchor", @as(*u8, @ptrCast(ctx.?))));
        if (self.severed or !ok) return;
        _ = self.pages_arena.reset(.retain_capacity);
        self.pages = &.{};
        const arena = self.pages_arena.allocator();
        const hits = webstore.parseHits(arena, arena.dupe(u8, payload) catch return);
        const pages = arena.alloc(autofill.Page, hits.len) catch return;
        for (pages, hits) |*page, hit| page.* = .{ .url = hit.url, .visits = hit.visits, .score = hit.score };
        self.pages = pages;
        self.fillIn();
        // The dropdown was ranked without it.
        if (self.filled != null and self.model.query().len != 0) self.model.remerge();
    }

    /// Bookmarks are fetched once and filtered locally, so unlike
    /// history this reply answers no particular query and needs no
    /// generation check.
    fn onBookmarksReply(ctx: ?*anyopaque, ok: bool, payload: []const u8) void {
        const self: *Omnibox = @alignCast(@fieldParentPtr("bm_anchor", @as(*u8, @ptrCast(ctx.?))));
        if (self.severed) return;
        if (!ok) {
            self.bm_state = .empty;
            return;
        }
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const parsed = webstore.parseBookmarks(scratch.allocator(), payload);
        const arena = self.bm_arena.allocator();
        self.bookmarks.clearRetainingCapacity();
        for (parsed) |bm| {
            self.bookmarks.append(self.allocator, .{
                .id = bm.id,
                .url = arena.dupe(u8, bm.url) catch continue,
                .title = arena.dupe(u8, bm.title) catch continue,
                .folder = "",
            }) catch break;
        }
        self.bm_state = .ready;
        self.model.remerge();
    }

    // ---- sources ----------------------------------------------------

    /// The typed input itself: its URL/host reading (top-ranked when
    /// it has one) and its web-search reading (top-ranked otherwise,
    /// a low-scored fallback when the input already looks like an
    /// address).
    fn inputSource(ctx: ?*anyopaque, q: []const u8, gpa: std.mem.Allocator, out: *std.ArrayList(suggest.Candidate)) void {
        const self: *Omnibox = @ptrCast(@alignCast(ctx.?));
        if (q.len == 0) return;
        const arena = self.render_arena.allocator();
        const class = suggest.classify(q);
        // What Enter does comes first.
        if (self.filled) |f| out.append(gpa, .{
            .title = arena.dupe(u8, f.url) catch return,
            .detail = "Open address",
            .kind = .url,
            .score = 1.1,
            .key = arena.dupe(u8, f.url) catch return,
        }) catch {};
        if (class != .search) {
            var buf: [2048]u8 = undefined;
            if (suggest.normalizeUrl(&buf, q, webface.searchTemplate())) |url| {
                const owned = arena.dupe(u8, url) catch return;
                out.append(gpa, .{
                    .title = owned,
                    .detail = "Open address",
                    .kind = .url,
                    .score = 1.0,
                    .key = owned,
                }) catch {};
            }
        }
        out.append(gpa, .{
            .title = arena.dupe(u8, q) catch return,
            .detail = "Web search",
            .kind = .search,
            .score = if (class == .search) 1.0 else 0.35,
        }) catch {};
    }

    /// Open web tabs across every window of this process; activating
    /// one switches to it instead of loading the page twice.
    fn tabsSource(ctx: ?*anyopaque, q: []const u8, gpa: std.mem.Allocator, out: *std.ArrayList(suggest.Candidate)) void {
        const self: *Omnibox = @ptrCast(@alignCast(ctx.?));
        const arena = self.render_arena.allocator();
        var faces = webface.ownFaces();
        while (faces.next()) |f| {
            if (f == self.face or f.borrowed() or f.widgets_dead) continue;
            // A private tab is offered only to private tabs and never
            // shows up in an ordinary tab's suggestions.
            if (f.isPrivate() != self.face.isPrivate()) continue;
            const url = f.url orelse continue;
            const title: []const u8 = f.title orelse url;
            const score = suggest.fieldsScore(q, title, url);
            if (score <= 0) continue;
            // Duped: a face can navigate between merges, and the rows
            // hold these strings until the next one.
            out.append(gpa, .{
                .title = arena.dupe(u8, title) catch continue,
                .detail = arena.dupe(u8, url) catch continue,
                .kind = .open_tab,
                .score = score,
                .payload = f.view,
            }) catch {};
        }
    }

    fn bookmarksSource(ctx: ?*anyopaque, q: []const u8, gpa: std.mem.Allocator, out: *std.ArrayList(suggest.Candidate)) void {
        const self: *Omnibox = @ptrCast(@alignCast(ctx.?));
        for (self.bookmarks.items) |bm| {
            const score = suggest.fieldsScore(q, bm.title, bm.url);
            if (score <= 0) continue;
            out.append(gpa, .{
                .title = if (bm.title.len > 0) bm.title else bm.url,
                .detail = bm.url,
                .kind = .bookmark,
                .score = score,
                .key = bm.url,
            }) catch {};
        }
    }

    /// Daemon-ranked history for the current query: frecency scores
    /// are unbounded, so this source runs normalized.
    fn historySource(ctx: ?*anyopaque, q: []const u8, gpa: std.mem.Allocator, out: *std.ArrayList(suggest.Candidate)) void {
        _ = q; // the daemon already filtered on it
        const self: *Omnibox = @ptrCast(@alignCast(ctx.?));
        for (self.hits.items) |hit| {
            out.append(gpa, .{
                .title = if (hit.title.len > 0) hit.title else hit.url,
                .detail = hit.url,
                .kind = .history,
                .score = @floatFromInt(hit.score +| 1),
                .key = hit.url,
            }) catch {};
        }
    }

    // ---- activation --------------------------------------------------

    /// Navigating rows whose target is the TITLE (the typed input's own
    /// readings). navigate() normalizes: URLs pass through, raw queries
    /// become a search on the configured engine.
    fn activateNavigate(ctx: ?*anyopaque, cand: suggest.Candidate) void {
        const self: *Omnibox = @ptrCast(@alignCast(ctx.?));
        self.navigateTo(cand.title);
    }

    /// Rows whose target is the DETAIL column (history, bookmarks).
    fn activateUrl(ctx: ?*anyopaque, cand: suggest.Candidate) void {
        const self: *Omnibox = @ptrCast(@alignCast(ctx.?));
        self.navigateTo(cand.detail);
    }

    fn activateTab(_: ?*anyopaque, cand: suggest.Candidate) void {
        // Resolved at click time so a face that died in between is a
        // no-op, not a stale pointer.
        if (webface.faceByView(@intCast(cand.payload))) |target| target.reveal();
    }

    fn activateCommand(ctx: ?*anyopaque, cand: suggest.Candidate) void {
        const self: *Omnibox = @ptrCast(@alignCast(ctx.?));
        const idx: usize = @intCast(cand.payload);
        if (idx >= self.catalog.items.len) return;
        const row = self.catalog.items[idx];
        if (row.kind != .action) return;
        commandcat.used(row);
        const win = self.face.ownerWindow() orelse return;
        window_mod.dispatchAction(win, row.action);
    }

    /// Stack-copy the spec first: navigate() can trigger a merge that
    /// resets the arena the candidate's strings live in.
    fn navigateTo(self: *Omnibox, spec: []const u8) void {
        var spec_buf: [2048]u8 = undefined;
        const n = @min(spec.len, spec_buf.len);
        @memcpy(spec_buf[0..n], spec[0..n]);
        self.face.navigate(spec_buf[0..n]);
        _ = c.gtk_widget_grab_focus(self.face.view_area);
    }

    // ---- rendering --------------------------------------------------

    /// The model's pre-merge hook. Sources build candidate strings in
    /// this arena, so it can only be reset where a merge is known to be
    /// starting — including the merges an async reply triggers.
    fn resetRenderArena(user: ?*anyopaque) void {
        const self = cast.userData(Omnibox, user);
        _ = self.render_arena.reset(.retain_capacity);
    }

    fn onRanked(user: ?*anyopaque) void {
        const self = cast.userData(Omnibox, user);
        if (c.getenv("SKETERM_DEBUG_OMNI") != null)
            std.debug.print("omni: ranked severed={} n={}\n", .{ self.severed, self.model.items.items.len });
        if (self.severed) return;

        const lb: *c.GtkListBox = @ptrCast(@alignCast(self.listbox));
        while (c.gtk_widget_get_first_child(self.listbox)) |child|
            c.gtk_list_box_remove(lb, @ptrCast(child));

        self.shown.clearRetainingCapacity();
        const arena = self.render_arena.allocator();
        for (self.model.items.items) |cand| {
            self.shown.append(self.allocator, cand) catch break;

            const row_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8).?;
            c.gtk_widget_set_margin_start(row_box, 8);
            c.gtk_widget_set_margin_end(row_box, 8);
            c.gtk_widget_set_margin_top(row_box, 4);
            c.gtk_widget_set_margin_bottom(row_box, 4);
            const site = if (cand.kind != .open_tab) null else if (webface.faceByView(@intCast(cand.payload))) |f| f.icon.texture else null;
            const icon = if (site) |t| c.gtk_image_new_from_paintable(@ptrCast(t)) else iconload.newImageIcon(row_box, kindIcon(cand.kind), iconload.NORMAL_PX);
            c.gtk_box_append(@ptrCast(row_box), icon);

            const title = c.gtk_label_new(null);
            setLabel(title, cand.title, arena);
            c.gtk_label_set_xalign(@ptrCast(title), 0);
            c.gtk_label_set_ellipsize(@ptrCast(title), c.PANGO_ELLIPSIZE_END);
            c.gtk_box_append(@ptrCast(row_box), title);

            const detail = c.gtk_label_new(null);
            setLabel(detail, cand.detail, arena);
            c.gtk_label_set_xalign(@ptrCast(detail), 1);
            c.gtk_label_set_ellipsize(@ptrCast(detail), c.PANGO_ELLIPSIZE_MIDDLE);
            c.gtk_widget_set_hexpand(detail, 1);
            c.gtk_widget_add_css_class(detail, "dim-label");
            c.gtk_box_append(@ptrCast(row_box), detail);

            const row = c.gtk_list_box_row_new();
            c.gtk_widget_set_focusable(row, 0);
            c.gtk_list_box_row_set_child(@ptrCast(row), row_box);
            c.gtk_list_box_append(lb, row);
        }

        // Arrow keys opt into a row; plain Enter keeps meaning "go to
        // what I typed" (the entry's own activate).
        c.gtk_list_box_unselect_all(lb);

        if (c.getenv("SKETERM_DEBUG_OMNI") != null)
            std.debug.print("omni: show shown={} qlen={} focus={}\n", .{ self.shown.items.len, self.model.query().len, webface.focusWithin(self.entry) });
        if (self.shown.items.len == 0 or
            self.model.query().len == 0 or
            !webface.focusWithin(self.entry))
        {
            self.hide();
            return;
        }
        if (c.gtk_widget_get_visible(self.popover) == 0)
            c.gtk_popover_popup(@ptrCast(self.popover))
        else // An entry never gives its popover the size of the new rows.
            c.gtk_popover_present(@ptrCast(self.popover));
    }

    fn setLabel(label: *c.GtkWidget, text: []const u8, arena: std.mem.Allocator) void {
        const z = arena.dupeSentinel(u8, text, 0) catch return;
        c.gtk_label_set_text(@ptrCast(label), z.ptr);
    }

    fn kindIcon(kind: suggest.Kind) [*:0]const u8 {
        return switch (kind) {
            .url => "web-browser-symbolic",
            .search => "system-search-symbolic",
            .history => "document-open-recent-symbolic",
            .bookmark => "sketerm-starred-symbolic",
            .open_tab => "tab-new-symbolic",
            .command => "utilities-terminal-symbolic",
            .session => "go-jump-symbolic",
        };
    }
};
