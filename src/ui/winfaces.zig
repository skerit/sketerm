//! Tabs and splits that open on a face -- file browser, web, editor
//! -- plus the browser face's window hooks and the shared transfer
//! service, split out of window.zig. Functions keep the owning *Window
//! receiver and are aliased back into Window.

const std = @import("std");
const rawname = @import("../util/rawname.zig");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const winmod = @import("window.zig");
const Window = winmod.Window;
const Pane = @import("pane.zig").Pane;
const file_transfers = @import("file_transfers.zig");
const webgroup = @import("webgroup.zig");
const Terminal = @import("../terminal.zig").Terminal;
const files_entry = @import("../filebrowser/entry.zig");
const BrowserView = @import("browser.zig").BrowserView;
const remotectl = @import("remotectl.zig");
const browser_commands = @import("browser/commands.zig");
const input = @import("input.zig");
const logActionError = winmod.logActionError;
const showToast = winmod.showToast;
const tabPageForPane = winmod.tabPageForPane;
const paneBrowserSpec = Window.paneBrowserSpec;

/// New tab whose pane wears the file-browser face (the shell
/// session underneath stays one toolbar click away).
pub fn newBrowserTab(self: *Window) !void {
    try newBrowserTabAt(self, null);
}

/// Browser tab starting at `spec` (host-qualified allowed); null
/// = the focused pane's location.
fn newBrowserTabAt(self: *Window, spec: ?[]const u8) !void {
    try self.newBrowserTabFrom(self.focusedPane(), spec);
}

/// Browser tab starting at `spec`, else at `origin`'s host-qualified
/// location. `origin` is the pane the request came FROM (the
/// invoking pane for `sketerm files --tab`), never the pane that
/// ends up wearing the browser face.
pub fn newBrowserTabFrom(self: *Window, origin: ?*Pane, spec: ?[]const u8) !void {
    return self.newBrowserTabFromReveal(origin, spec, null);
}

pub fn newBrowserTabFromReveal(self: *Window, origin: ?*Pane, spec: ?[]const u8, reveal: ?[]const u8) !void {
    return self.newBrowserTabOn(origin, if (spec) |s| &.{s} else &.{}, reveal);
}

/// `newBrowserTabFromReveal` with a folder tab for each of `specs`, the first in front.
pub fn newBrowserTabOn(self: *Window, origin: ?*Pane, specs: []const []const u8, reveal: ?[]const u8) !void {
    var spec_buf: [@import("browser.zig").SPEC_BUF_LEN]u8 = undefined;
    const start_spec: ?[]const u8 = if (specs.len > 0)
        files_entry.parentIfFile(&spec_buf, specs[0])
    else if (origin) |p|
        paneBrowserSpec(p, &spec_buf)
    else
        null;
    const pane = try newFilesPane(self);
    const bv = @import("browser.zig").BrowserView.attach(self.allocator, pane, start_spec) catch |err| {
        logActionError("new_browser_tab attach", err);
        return err;
    };
    self.installBrowserHooks(bv);
    if (specs.len > 1) openBehind(bv, &.{}, specs[1..]);
    if (reveal) |target| bv.queueReveal(target);
}

/// A folder tab in `bv` for each of `specs`, behind the one on screen. One
/// that has a tab already, in `bv` or in a window of `wins`, gets no second:
/// the other window shows it, and a tab of `bv` that could not open its
/// folder tries again.
fn openBehind(bv: *BrowserView, wins: []const *Window, specs: []const []const u8) void {
    const front = bv.currentTab() orelse return;
    for (specs) |spec| {
        var spec_buf: [@import("browser.zig").SPEC_BUF_LEN]u8 = undefined;
        const folder = files_entry.parentIfFile(&spec_buf, spec);
        const here = bv.tabOn(folder);
        if (here) |index| if (bv.tabs.items[index].root.load_error == null) continue;
        const there = if (here == null) browserOn(wins, folder) else null;
        (there orelse bv).showFolder(folder) catch |err| logActionError("open a folder", err);
    }
    const index = std.mem.indexOfScalar(@TypeOf(front), bv.tabs.items, front) orelse return;
    @import("browser/tabs.zig").showTabAt(bv, index);
    bv.focusListing();
}

/// The pane of a new tab for a file browser.
fn newFilesPane(self: *Window) !*Pane {
    // Take the pane the tab spawn APPENDED, exactly like
    // newBrowserSplit: focus does not reliably sit on the fresh
    // pane, and attaching to the focused one turned a PRE-EXISTING
    // pane into a browser while the new tab kept an unused shell.
    const before = self.panes.items.len;
    try self.newShellTab("Files");
    if (self.panes.items.len <= before) return error.TabSpawnFailed;
    return self.panes.items[self.panes.items.len - 1];
}

/// A new window with a file browser that waits for a folder tab to be moved
/// into it (`browser/tabmove.zig`).
pub fn openBareFilesWindow(self: *Window) !*BrowserView {
    const win = self.spawnSecondaryWindow() orelse return error.WindowSpawnFailed;
    errdefer win.destroyToplevel();
    const bv = try BrowserView.attachBare(win.allocator, try newFilesPane(win));
    installBrowserHooks(win, bv);
    return bv;
}

/// The file browser on screen in `win`: the pane used last, else another one
/// of the tab in front. Null while that tab has none.
pub fn shownBrowser(win: *Window) ?*BrowserView {
    const pane = win.selectedTabPane() orelse return null;
    return BrowserView.fromPane(pane) orelse browserBeside(win, pane);
}

/// The file browser `win` has in front, else one of its others.
pub fn frontBrowser(win: *Window) ?*BrowserView {
    if (shownBrowser(win)) |bv| return bv;
    for (win.panes.items) |pane| if (BrowserView.fromPane(pane)) |bv| return bv;
    return null;
}

/// Folders another program hands to the running file manager: for the first
/// the tab that shows it already, whichever window has that, else a new one in
/// the window used last, and the others behind it. The window comes forward.
pub fn openFolders(self: *Window, specs: []const []const u8, reveal: ?[]const u8) !void {
    const wins = try remotectl.liveWindows(self.allocator, c.gtk_window_get_application(@ptrCast(self.app_window)));
    defer self.allocator.free(wins);
    var spec_buf: [@import("browser.zig").SPEC_BUF_LEN]u8 = undefined;
    const folder = files_entry.parentIfFile(&spec_buf, specs[0]);
    const bv = browserOn(wins, folder) orelse for (wins) |win| {
        if (win.destroying) continue;
        if (frontBrowser(win)) |bv| break bv;
    } else {
        _ = try self.openFilesWindow(specs, reveal);
        return;
    };
    try bv.showFolder(folder);
    openBehind(bv, wins, specs[1..]);
    if (reveal) |target| bv.queueReveal(target);
    showBrowser(bv);
}

/// The browser with a tab on `folder`, in the window used last if there are more.
fn browserOn(wins: []const *Window, folder: []const u8) ?*BrowserView {
    for (wins) |win| {
        if (win.destroying) continue;
        if (frontBrowser(win)) |bv| if (bv.tabOn(folder) != null) return bv;
        for (win.panes.items) |pane| if (BrowserView.fromPane(pane)) |bv| if (bv.tabOn(folder) != null) return bv;
    }
    return null;
}

/// Bring `bv` to the front: its face in the pane, the pane's tab, the window.
pub fn showBrowser(bv: *BrowserView) void {
    const win = bv.ownerWindow() orelse return;
    const pane = bv.pane orelse return;
    if (tabPageForPane(win, pane)) |page| c.adw_tab_view_set_selected_page(win.tab_view, page);
    if (!pane.browserFaceVisible()) pane.setBrowserVisible(true);
    win.present();
    bv.focusListing();
}

/// In the file manager's windows a tab is a folder, so the tab keys and
/// the "+" button are about the folder tabs of the browser on screen.
/// @return false when the window should handle `action` itself.
pub fn folderTabAction(self: *Window, action: input.Action) bool {
    if (!Window.filesIdentity()) return false;
    switch (action) {
        .new_tab, .new_browser_tab, .close_tab, .next_tab, .prev_tab, .restore_closed_tab, .duplicate_tab => {},
        .goto_tab_1, .goto_tab_2, .goto_tab_3, .goto_tab_4, .goto_tab_5, .goto_tab_6, .goto_tab_7, .goto_tab_8, .goto_tab_9 => {},
        else => return false,
    }
    const pane = self.selectedTabPane() orelse return false;
    const bv = @import("browser.zig").BrowserView.fromPane(pane) orelse {
        // A terminal opened beside the folders: its "New Tab" is still
        // a folder, the rest is about the window's tabs.
        if (action != .new_tab and action != .new_browser_tab) return false;
        newBrowserTabAt(self, null) catch |err| logActionError("new_browser_tab", err);
        return true;
    };
    if (!pane.browserFaceVisible()) switch (action) {
        // Showing its shell: these bring the folders back, and the
        // others must not change what is not on screen.
        .new_tab, .new_browser_tab, .restore_closed_tab => pane.setBrowserVisible(true),
        else => return false,
    };
    const several = bv.tabs.items.len > 1;
    switch (action) {
        .new_tab, .new_browser_tab => bv.newTabHere(),
        .close_tab => browser_commands.run(bv, .close_tab),
        .restore_closed_tab => bv.reopenClosedTab(),
        .duplicate_tab => if (bv.currentTab()) |tab| bv.duplicateTab(tab),
        // With one folder there is nothing to step through, but there
        // may be terminals beside it.
        .next_tab => if (several) bv.stepTab(1) else return false,
        .prev_tab => if (several) bv.stepTab(-1) else return false,
        else => if (several) bv.showTabAt(@intFromEnum(action) - @intFromEnum(input.Action.goto_tab_1)) else return false,
    }
    return true;
}

/// New tab whose pane wears the WEB face (src/ui/webface.zig): a
/// browser view served by the `sketerm-webengine` helper. The shell
/// session underneath stays one toolbar click away, exactly like
/// the file-browser and editor faces.
pub fn newWebTab(self: *Window) !void {
    try self.newWebTabAt(null);
}

/// Web tab opening `url`; null = an empty address bar. Also the
/// landing point for a page's popup request (target=_blank).
pub fn newWebTabAt(self: *Window, url: ?[]const u8) !void {
    // "Always open this site in X" applies to a fresh tab too — a
    // popup or an external link to an assigned site must land in its
    // identity, not in the default jar.
    try newWebTabIn(self, url, @import("webface.zig").containerForUrl(url, 0), null);
}

/// Web tab created inside an identity container (`container` = 0 is
/// the default context).
pub fn newWebTabInContainer(self: *Window, container: u32, url: ?[]const u8) !void {
    try newWebTabIn(self, url, container, null);
}

/// A page of `websession.zig` in a tab of its own.
pub fn newSavedWebTab(self: *Window, saved: @import("../web/model.zig").PageState) !void {
    const before = self.panes.items.len;
    try self.newShellTab("Web");
    if (self.panes.items.len <= before) return error.TabSpawnFailed;
    const pane = self.panes.items[self.panes.items.len - 1];
    const face = try @import("webface.zig").WebFace.attachSaved(self.allocator, pane, saved);
    accentTab(self, pane, face.container);
}

/// Web tab in an identity and, when `route` is given, on that route
/// (src/web/route.zig) from the first request on. The container's
/// accent colors the tab.
pub fn newWebTabIn(self: *Window, url: ?[]const u8, container: u32, route: ?@import("../web/route.zig").Spec) !void {
    const webface = @import("webface.zig");
    // Same appended-pane rule as newBrowserTabFromReveal: focus
    // does not reliably sit on the fresh pane.
    const before = self.panes.items.len;
    try self.newShellTab("Web");
    if (self.panes.items.len <= before) return error.TabSpawnFailed;
    const pane = self.panes.items[self.panes.items.len - 1];
    _ = webface.WebFace.attachIn(self.allocator, pane, url, container, route) catch |err| {
        logActionError("new_web_tab attach", err);
        return err;
    };
    accentTab(self, pane, container);
}

/// Colour the tab of `pane` as its container.
pub fn accentTab(self: *Window, pane: *Pane, container: u32) void {
    const rgb = @import("webface.zig").containerColor(container) orelse return;
    if (tabPageForPane(self, pane)) |page| self.setTabColor(page, rgb);
}

/// Open a web tab in a fresh throwaway incognito container.
pub fn newIncognitoWebTab(self: *Window) !void {
    const webface = @import("webface.zig");
    const id = webface.createIncognito(self.allocator);
    if (id == 0) return error.ContainerCreateFailed;
    errdefer webface.containerPageGone(self.allocator, id);
    try newWebTabIn(self, null, id, null);
}

/// `new_tor_web_tab`: a blank tab on the Tor route. A missing or
/// malformed `mux_tor_socks_endpoint` is said in a toast rather
/// than becoming a direct tab.
pub fn newTorWebTab(self: *Window) !void {
    const webface = @import("webface.zig");
    const spec = @import("../web/route.zig").Choice.tor.spec("", webface.torEndpoint()) orelse {
        showToast(self, "Tor is not configured: mux_tor_socks_endpoint must be a host:port.");
        return error.InvalidRoute;
    };
    try newWebTabIn(self, null, 0, spec);
}

/// Fill this window with the web tabs a `sketerm web [urls...]`
/// invocation asked for: one tab per address, or a single blank tab
/// (address entry focused) when none were given. `route` is the
/// `--route` text every tab is born on; null = the configured
/// default. Text outside the grammar was refused by the CLI parser,
/// so a null here after a non-null text can only be a Tor endpoint
/// that stopped being valid, and that is refused too.
pub fn openWebTabs(self: *Window, urls: []const []u8, route: ?[]const u8) !void {
    const webroute = @import("../web/route.zig");
    const spec: ?webroute.Spec = if (route) |r|
        webroute.Spec.parse(r, @import("webface.zig").torEndpoint()) orelse {
            showToast(self, "That --route cannot be started: check mux_tor_socks_endpoint.");
            return error.InvalidRoute;
        }
    else
        null;
    if (urls.len == 0) {
        if (spec) |s| return newWebTabIn(self, null, 0, s);
        return self.newWebTabAt(null);
    }
    for (urls) |url| {
        if (spec) |s| try newWebTabIn(self, url, 0, s) else try self.newWebTabAt(url);
    }
}

/// The addresses another program hands to the running browser: pages of the
/// window used last, which comes forward.
pub fn openWebLinks(self: *Window, urls: []const []u8, route: ?[]const u8) !void {
    const active = @import("remotectl.zig").activeOrSelf(self);
    // Not in a login window or whatever else a page opened.
    const win = if (!active.popup_window) active else Window.other(null) orelse {
        _ = try self.openWebWindow(urls, route);
        return;
    };
    const pane = if (route == null and win.browserPagesInSidebar()) win.selectedTabPane() else null;
    if (if (pane) |p| @import("webgroup.zig").Group.fromPane(p) else null) |group| {
        for (urls) |url| group.setActive(try group.newPage(url, null));
    } else try win.openWebTabs(urls, route);
    c.gtk_window_present(@ptrCast(win.app_window));
}

/// `sketerm web` again, with no address: another window, the way a browser
/// behaves.
pub fn openWebWindow(self: *Window, urls: []const []u8, route: ?[]const u8) !*Window {
    const win = self.spawnSecondaryWindow() orelse return error.WindowSpawnFailed;
    try win.openWebTabs(urls, route);
    return win;
}

/// Split the focused pane and give the new pane a web face.
pub fn newWebSplit(self: *Window, orient: c_uint) !void {
    const source = self.focusedPane() orelse return error.SplitFailed;
    try self.newWebSplitOn(source, orient);
}

/// Split a SPECIFIC pane and give the new pane a web face. Remote
/// callers (`web-open` where=split) name the pane, or resolve one
/// deterministically, rather than trusting wherever GTK focus sits
/// at the moment a socket request lands.
pub fn newWebSplitOn(self: *Window, source: *Pane, orient: c_uint) !void {
    const before = self.panes.items.len;
    try self.splitPane(source, orient);
    if (self.panes.items.len <= before) return error.SplitFailed;
    const pane = self.panes.items[self.panes.items.len - 1];
    _ = @import("webface.zig").WebFace.attach(self.allocator, pane, null) catch |err| {
        logActionError("new_web_split attach", err);
        return err;
    };
}

/// `web_discard_background`: let go of every web page that is not
/// on screen, right now. The panes keep their last frame; each
/// reloads when it is next looked at.
pub fn discardBackgroundWebTabs(self: *Window) void {
    const webface = @import("webface.zig");
    if (!webface.discardSupported()) {
        showToast(self, "The browser helper in use cannot discard pages.");
        return;
    }
    const n = webface.discardBackground();
    if (n == 0) {
        showToast(self, "No background web pages to discard.");
        return;
    }
    var buf: [96]u8 = undefined;
    const msg = std.fmt.bufPrintSentinel(&buf, "Discarded {d} background web page{s}.", .{
        n,
        if (n == 1) "" else "s",
    }, 0) catch return;
    showToast(self, msg);
}

/// A palette verb that only means something on a pane wearing the
/// WEB face. A pane without one is told so, rather than left
/// wondering why the action did nothing.
pub fn webFaceAction(self: *Window, what: enum { devtools, print, print_pdf, fill_password, site_info, route_menu, route_direct, route_tor }) void {
    const pane = self.focusedPane() orelse return;
    const face = @import("webface.zig").WebFace.fromPane(pane) orelse {
        showToast(self, "This pane has no web page. Use New Web Tab.");
        return;
    };
    switch (what) {
        .devtools => face.openDevTools(),
        .print => face.printPage(),
        .print_pdf => face.printToPdf(),
        .fill_password => face.fillPassword(),
        .site_info => face.showSiteInfo(),
        .route_menu => face.showRouteMenu(face.route_btn),
        .route_direct => face.chooseRoute(.direct),
        .route_tor => face.chooseRoute(.tor),
    }
}

/// Split `source` and give the new pane a web face bound to an
/// EXISTING helper-side view — the inspector `devtools_show`
/// minted for the page in `source` (src/ui/webface.zig).
///
/// `splitPane`, not `splitFocused`: the reply that brings the view
/// id arrives from the socket, by which time focus may sit
/// anywhere, and splitting the wrong pane would put DevTools
/// beside a page it does not inspect.
pub fn openDevToolsSplit(self: *Window, source: *Pane, view: u32) !void {
    // The inspector view lives on the SOURCE face's helper (which
    // may be a remote one); the new face must attach to that same
    // client or its frames would never find it.
    const src_face = @import("webface.zig").WebFace.fromPane(source) orelse return error.NoWebFace;
    const before = self.panes.items.len;
    try self.splitPane(source, @intCast(c.GTK_ORIENTATION_HORIZONTAL));
    if (self.panes.items.len <= before) return error.SplitFailed;
    const pane = self.panes.items[self.panes.items.len - 1];
    _ = @import("webface.zig").WebFace.attachView(self.allocator, pane, view, src_face.cl) catch |err| {
        logActionError("web_devtools attach", err);
        return err;
    };
}

/// New tab whose pane wears the text-editor face (the shell
/// session underneath stays one toolbar click away).
pub fn newEditorTab(self: *Window) !void {
    try self.newEditorTabAt(null);
}

/// Editor tab opening `spec` (host-qualified allowed); null = an
/// empty Untitled buffer.
pub fn newEditorTabAt(self: *Window, spec: ?[]const u8) !void {
    // Same appended-pane rule as newBrowserTabFromReveal.
    const before = self.panes.items.len;
    try self.newShellTab("Editor");
    if (self.panes.items.len <= before) return error.TabSpawnFailed;
    const pane = self.panes.items[self.panes.items.len - 1];
    _ = @import("editorview.zig").EditorView.attach(self.allocator, pane, spec) catch |err| {
        logActionError("new_editor_tab attach", err);
        return err;
    };
}

/// Split the focused pane and give the new pane an editor face,
/// on the same empty Untitled buffer `new_editor_tab` starts from.
pub fn newEditorSplit(self: *Window, orient: c_uint) !void {
    // Take the pane the split APPENDED: focus may still sit on the
    // source pane, and attaching there would turn an existing pane
    // into an editor instead of the new one.
    const before = self.panes.items.len;
    try self.splitFocused(orient);
    if (self.panes.items.len <= before) return error.SplitFailed;
    const pane = self.panes.items[self.panes.items.len - 1];
    _ = @import("editorview.zig").EditorView.attach(self.allocator, pane, null) catch |err| {
        logActionError("new_editor_split attach", err);
        return err;
    };
}

/// Put an editor face on `pane` itself (the browser's "Edit in
/// Sketerm Editor"). A pane already wearing one gains a document
/// tab instead (attach handles that).
pub fn openEditorOn(self: *Window, pane: *Pane, spec: ?[]const u8) !void {
    _ = try @import("editorview.zig").EditorView.attach(self.allocator, pane, spec);
}

/// Unsaved editor tabs on one pane.
pub fn paneDirtyCount(pane: *Pane) usize {
    const ev = @import("editorview.zig").EditorView.fromPane(pane) orelse return 0;
    return ev.dirtyCount();
}

/// What closing this window ends. `shells` counts the ones the user knows of
/// (`Pane.shellKnown`): closing two folders side by side asked about "2 shells".
pub const CloseToll = struct { shells: usize = 0, dirty: usize = 0 };

pub fn closeToll(self: *Window) CloseToll {
    var toll: CloseToll = .{};
    for (self.panes.items) |p| {
        toll.shells += @intFromBool(p.shellKnown());
        toll.dirty += paneDirtyCount(p);
    }
    return toll;
}

/// Put a browser face on `pane` itself (`sketerm files --here`), with a
/// folder tab for each of `specs` and the first in front, or on the pane's
/// own folder: the pane's shell stays alive underneath, one toolbar click
/// away. A pane that ALREADY wears a browser face gains the tabs instead
/// -- re-attaching is a no-op that would silently drop the
/// requested location -- and shows it.
pub fn openBrowserHere(self: *Window, pane: *Pane, specs: []const []const u8) !void {
    const browser_mod = @import("browser.zig");
    var spec_buf: [browser_mod.SPEC_BUF_LEN]u8 = undefined;
    const start_spec: ?[]const u8 = if (specs.len > 0)
        files_entry.parentIfFile(&spec_buf, specs[0])
    else
        paneBrowserSpec(pane, &spec_buf);
    const bv = if (browser_mod.BrowserView.fromPane(pane)) |bv| blk: {
        if (specs.len > 0) try bv.showFolder(start_spec.?) else if (start_spec) |s| _ = bv.newTabSpec(s);
        if (!pane.browserFaceVisible()) pane.setBrowserVisible(true);
        break :blk bv;
    } else blk: {
        const bv = try browser_mod.BrowserView.attach(self.allocator, pane, start_spec);
        self.installBrowserHooks(bv);
        break :blk bv;
    };
    if (specs.len > 1) openBehind(bv, &.{}, specs[1..]);
}

/// Split the focused pane and give the new pane a browser face:
/// the way a dual-pane (source/target) layout is created.
pub fn newBrowserSplit(self: *Window, orient: c_uint) !void {
    // Outlives the block: currentSpec writes into the caller's buffer.
    var spec_buf: [@import("browser.zig").SPEC_BUF_LEN]u8 = undefined;
    const start_cwd: ?[]const u8 = blk: {
        const focused = self.focusedPane() orelse break :blk null;
        if (@import("browser.zig").BrowserView.fromPane(focused)) |bv| break :blk bv.currentSpec(&spec_buf);
        break :blk paneBrowserSpec(focused, &spec_buf);
    };
    // Take the pane the split APPENDED: focus may still sit on the
    // source pane's browser widget, and attaching there would be a
    // no-op on the pane that already has a browser.
    const before = self.panes.items.len;
    try self.splitFocused(orient);
    if (self.panes.items.len <= before) return error.SplitFailed;
    const pane = self.panes.items[self.panes.items.len - 1];
    const bv = @import("browser.zig").BrowserView.attach(self.allocator, pane, start_cwd) catch |err| {
        logActionError("new_browser_split attach", err);
        return err;
    };
    self.installBrowserHooks(bv);
}

/// The process-shared durable transfer service, acquired on first
/// use. Null only when the ledger directory is unusable.
pub fn transferService(self: *Window) ?*file_transfers.Service {
    if (self.file_transfer_service == null) {
        self.file_transfer_service = file_transfers.acquire(
            self.allocator,
            @ptrCast(self),
            &browserTransferNotify,
        ) catch null;
    }
    return self.file_transfer_service;
}

/// Give a browser face its window-level abilities: durable
/// terminal tabs on any host, and app-forwarded remote opens.
pub fn installBrowserHooks(self: *Window, bv: *@import("browser.zig").BrowserView) void {
    bv.transfer_service = self.transferService();
    // Client-mediated transfers need a browser face with both host
    // connections; the service hands over any whose owner is gone.
    if (self.file_transfer_service) |service|
        service.addMediatedDriver(
            @ptrCast(bv),
            &@import("browser/jobs.zig").adoptMediated,
            &@import("browser/ops.zig").adoptPasteBatch,
            &@import("browser/jobs.zig").refreshJobsPanel,
        );
    bv.hooks_ctx = @ptrCast(self);
    bv.on_peer = &browserPeerCb;
    bv.on_host_term = &browserHostTermCb;
    bv.on_host_open = &browserHostOpenCb;
    bv.on_host_exec = &browserHostExecCb;
}

fn browserPeerCb(ctx: *anyopaque, pane: *Pane) ?*BrowserView {
    return browserBeside(@ptrCast(@alignCast(ctx)), pane);
}

/// The other browser face in `pane`'s tab, from the pane-tree
/// MODEL (correct while a pane is zoomed). Exactly two browser
/// faces make a dual-pane pair; with more, the first other one
/// wins so the destination stays deterministic.
fn browserBeside(self: *Window, pane: *Pane) ?*BrowserView {
    const page = tabPageForPane(self, pane) orelse return null;
    const tree = Window.tabTreeOf(page) orelse return null;
    var leaves: std.ArrayList(*Pane) = .empty;
    defer leaves.deinit(self.allocator);
    tree.appendLeaves(self.allocator, &leaves) catch return null;
    for (leaves.items) |leaf| {
        if (leaf == pane) continue;
        if (BrowserView.fromPane(leaf)) |bv| return bv;
    }
    return null;
}

fn browserTransferNotify(ctx: *anyopaque, text: []const u8) void {
    const self: *Window = @ptrCast(@alignCast(ctx));
    showToast(self, text);
}

fn browserHostTermCb(ctx: *anyopaque, host: []const u8, path: []const u8) void {
    const self: *Window = @ptrCast(@alignCast(ctx));
    const h: ?[]const u8 = if (host.len > 0) host else null;
    var buf: [4096]u8 = undefined;
    self.newDurableSessionAt(h, rawname.bytesZ(&buf, path) orelse return) catch |err|
        logActionError("browser terminal-here", err);
}

fn browserHostExecCb(ctx: *anyopaque, host: []const u8, cmdline: []const u8) void {
    const self: *Window = @ptrCast(@alignCast(ctx));
    const h: ?[]const u8 = if (host.len > 0) host else null;
    const argv = [_][]const u8{ "/bin/sh", "-c", cmdline };
    self.launchRemoteAppSession(h, &argv, false) catch |err|
        logActionError("browser action-exec", err);
}

/// Open a path with the HOST's desktop opener. Which opener that is
/// can only be decided on the host: `host` may be a Mac (`open`) or
/// a Linux box (`xdg-open`), and so may this machine, so the choice
/// cannot be made from our own `builtin.os.tag`. Hardcoding
/// `xdg-open` made this menu item do nothing at all, silently,
/// against every macOS host including localhost.
///
/// The last branch exists so a host with NEITHER opener says so on
/// stderr and exits non-zero, rather than looking like a success.
const host_open_sh =
    \\if command -v xdg-open >/dev/null 2>&1; then exec xdg-open "$1"; fi
    \\if command -v open >/dev/null 2>&1; then exec open "$1"; fi
    \\echo "sketerm: no xdg-open or open on this host" >&2
    \\exit 127
;

fn browserHostOpenCb(ctx: *anyopaque, host: []const u8, path: []const u8) void {
    const self: *Window = @ptrCast(@alignCast(ctx));
    const h: ?[]const u8 = if (host.len > 0) host else null;
    var buf: [4096]u8 = undefined;
    const argv = [_][]const u8{ "/bin/sh", "-c", host_open_sh, "sketerm-open", rawname.bytesZ(&buf, path) orelse return };
    self.launchRemoteAppSession(h, &argv, false) catch |err|
        logActionError("browser open-on-host", err);
}
