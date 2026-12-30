//! smoke-e2e stage: a browser driven by its keys alone, through the real
//! seat, and read back with `web-list`.
//!
//! In a window of `sketerm web`: the reload keys load the page again,
//! Ctrl+= and Ctrl+0 are the page's zoom, Ctrl+L and F6 reach the address
//! bar, from where the page's keys work too (Ctrl+Shift+T, which reopens
//! a closed tab, is one a GtkText keeps for itself), Ctrl+W closes one
//! page, the main menu has the keyboard once a click opened it, Ctrl+Tab
//! goes through the pages in the tree sidebar and on to the window's next
//! tab, and Ctrl+Shift+N and Ctrl+N open an incognito tab and a window. A
//! middle click on a link opens it behind the page, and a private page's
//! as a private one. In a terminal window Ctrl+Shift+R reloads where it
//! would split a terminal, and Ctrl+W on the only page leaves no shell
//! nobody asked for.

const std = @import("std");
const appdrive = @import("../ipc/appdrive.zig");
const clock = @import("../util/clock.zig");
const ctlsock = @import("ctlsock.zig");
const rigwin = @import("rigwin.zig");

/// Says in its title which document it is and how wide it is, in CSS
/// pixels: zooming in makes that fewer. Its lower half is two links, the right one for a new tab, and a
/// click above them puts it on full screen. "dark" comes first on a dark
/// desktop, and the last key the page heard of follows the word "keys"; it
/// keeps Ctrl+H for itself. "away" says that it has not the keyboard. The first link has three words to look for, in
/// the colour of the page.
pub const PAGE = "<html><head><title>-</title></head><body onclick=\"event.target==document.body&&document.body.requestFullscreen()\" style=\"margin:0;background:#20c020\"><script>" ++
    "let k='';function say(){document.title=(matchMedia('(prefers-color-scheme: dark)').matches?'dark ':'')+(document.hasFocus()?'':'away ')+'keys '+k+location.pathname+' w'+innerWidth+'.'}for(let t of ['resize','focus','blur','pageshow'])addEventListener(t,say);say();" ++
    "onkeydown=e=>{if(e.key.length==1&&(!e.ctrlKey||e.key=='h'))k=e.key;if(e.ctrlKey&&e.key=='h')e.preventDefault();say()}" ++
    "</script><style>a{position:fixed;bottom:0;width:50%;height:50%;color:#20c020}</style><a href=\"/link\" style=\"left:0\">otter otter otter</a>" ++
    "<a href=\"/blank\" target=_blank style=\"right:0\"></a></body></html>";

const WAIT_MS = 60_000;
const FAIL_SHOT = "zig-out/smoke-e2e-webkeys.png";

const Row = struct {
    pane: u32 = 0,
    view: u32 = 0,
    parent: ?u32 = null,
    url: []const u8 = "",
    title: []const u8 = "",
    focused: bool = false,
    private: bool = false,
    load_seq: u32 = 0,
    loading: bool = false,

    /// Whether it shows `path`, and is done loading it: a page has its title
    /// before it hears its first key.
    fn at(self: Row, path: []const u8) bool {
        if (self.loading) return false;
        if (path.len == 0) return self.url.len == 0 or std.mem.eql(u8, self.url, "about:blank");
        return std.mem.endsWith(u8, self.url, path) and std.mem.indexOf(u8, self.title, path) != null;
    }

    fn width(self: Row) ?u32 {
        const w = std.mem.lastIndexOf(u8, self.title, " w") orelse return null;
        return std.fmt.parseInt(u32, std.mem.trimEnd(u8, self.title[w + 2 ..], "."), 10) catch null;
    }
};

/// One GUI under test, driven by keys and read through `web-list`.
pub const Rig = struct {
    arena: std.heap.ArenaAllocator,
    app: *appdrive.App,
    sock: [:0]const u8,
    win: u32,

    pub fn rows(self: *Rig) []const Row {
        const a = self.arena.allocator();
        const reply = ctlsock.roundtrip(a, self.app, self.sock, "{\"cmd\":\"web-list\"}\n") orelse return &.{};
        const List = struct { views: []const Row = &.{} };
        const list = std.json.parseFromSliceLeaky(List, a, reply, .{ .ignore_unknown_fields = true }) catch return &.{};
        return list.views;
    }

    /// The ids of every pane in the GUI, whatever it shows.
    fn panes(self: *Rig) []const u32 {
        const a = self.arena.allocator();
        const reply = ctlsock.roundtrip(a, self.app, self.sock, "{\"cmd\":\"list\"}\n") orelse return &.{};
        const Pane = struct { id: u32 };
        const List = struct { tabs: []const struct { panes: []const Pane = &.{} } = &.{} };
        const list = std.json.parseFromSliceLeaky(List, a, reply, .{ .ignore_unknown_fields = true }) catch return &.{};
        var ids: std.ArrayList(u32) = .empty;
        for (list.tabs) |tab| for (tab.panes) |pane| ids.append(a, pane.id) catch return &.{};
        return ids.items;
    }

    pub fn pump(self: *Rig, ms: i64) void {
        const until = clock.nowMs() + ms;
        while (clock.nowMs() < until) _ = self.app.pumpOnce(50);
    }

    /// Press a key, and give the page or the browser a moment for it: what
    /// is typed next goes where this one put the keyboard.
    pub fn press(self: *Rig, key: []const u8) void {
        self.tap(key);
        self.pump(150);
    }

    /// The same for a key whose effect is waited for.
    fn tap(self: *Rig, key: []const u8) void {
        self.app.pressKey(self.win, key) catch |err| std.debug.print("smoke-e2e web keys: {s}: {s}\n", .{ key, @errorName(err) });
    }

    /// Wait until `n` pages are open and the keyboard is in the one at
    /// `path` ("" = a blank one), loaded more often than `loads` times.
    pub fn wait(self: *Rig, n: usize, path: []const u8, loads: u32) ?Row {
        const deadline = clock.nowMs() + WAIT_MS;
        while (true) {
            const all = self.rows();
            if (all.len == n) for (all) |row| {
                if (row.focused and row.at(path) and row.load_seq >= loads) return row;
            };
            if (clock.nowMs() >= deadline) {
                std.debug.print("smoke-e2e web keys: want {d} pages with the keyboard at '{s}', have:\n", .{ n, path });
                for (all) |row| std.debug.print("  pane {d} view {d} {s} '{s}' focused={} loading={} loads={d}\n", .{ row.pane, row.view, row.url, row.title, row.focused, row.loading, row.load_seq });
                rigwin.savePng(self.app, self.win, FAIL_SHOT);
                return null;
            }
            self.pump(25);
        }
    }

    /// Wait until `n` pages are open, wherever the keyboard is.
    fn count(self: *Rig, n: usize) bool {
        const deadline = clock.nowMs() + WAIT_MS;
        while (self.rows().len != n) : (self.pump(25)) {
            if (clock.nowMs() >= deadline) return false;
        }
        return true;
    }

    fn widthIs(self: *Rig, want: u32) bool {
        const deadline = clock.nowMs() + WAIT_MS;
        while (clock.nowMs() < deadline) : (self.pump(25)) {
            for (self.rows()) |row| if (row.focused and row.width() == want) return true;
        }
        for (self.rows()) |row| std.debug.print("smoke-e2e web keys: want width {d}, have '{s}'\n", .{ want, row.title });
        rigwin.savePng(self.app, self.win, FAIL_SHOT);
        return false;
    }

    /// Whether the page at `path` comes to know that it has the keyboard, or that it has not.
    fn knows(self: *Rig, path: []const u8, has: bool) bool {
        const deadline = clock.nowMs() + WAIT_MS;
        while (clock.nowMs() < deadline) : (self.pump(25)) {
            for (self.rows()) |row| if (row.focused and row.at(path) and (std.mem.indexOf(u8, row.title, "away ") == null) == has) return true;
        }
        for (self.rows()) |row| std.debug.print("smoke-e2e web keys: want {s} with the keyboard {}, have '{s}'\n", .{ path, has, row.title });
        rigwin.savePng(self.app, self.win, FAIL_SHOT);
        return false;
    }

    /// Whether `key` is the last one a page heard.
    fn heard(self: *Rig, key: []const u8) bool {
        const deadline = clock.nowMs() + 5_000;
        while (clock.nowMs() < deadline) : (self.pump(25)) {
            for (self.rows()) |row| {
                const at = std.mem.indexOf(u8, row.title, "keys ") orelse continue;
                if (std.mem.startsWith(u8, row.title[at + 5 ..], key)) return true;
            }
        }
        return false;
    }

    /// Whether the search bar comes to say `want`.
    fn found(self: *Rig, want: []const u8) bool {
        const a = self.arena.allocator();
        const deadline = clock.nowMs() + WAIT_MS;
        while (true) : (self.pump(25)) {
            const Said = struct { found: []const u8 = "" };
            const reply = ctlsock.roundtrip(a, self.app, self.sock, "{\"cmd\":\"web-found\"}\n") orelse "";
            const said = std.json.parseFromSliceLeaky(Said, a, reply, .{ .ignore_unknown_fields = true }) catch Said{};
            if (std.mem.eql(u8, said.found, want)) return true;
            if (clock.nowMs() < deadline) continue;
            std.debug.print("smoke-e2e web keys: the search bar says '{s}', not '{s}'\n", .{ said.found, want });
            rigwin.savePng(self.app, self.win, FAIL_SHOT);
            return false;
        }
    }

    /// The page is small again before the window has painted itself so.
    fn windowIs(self: *Rig, want: i32) bool {
        const deadline = clock.nowMs() + WAIT_MS;
        while (clock.nowMs() < deadline) : (self.pump(25)) {
            if (self.app.winById(self.win)) |w| if (w.w == want) return true;
        }
        return false;
    }

    fn after(self: *Rig, key: []const u8, n: usize, path: []const u8) ?Row {
        self.tap(key);
        return self.wait(n, path, 0);
    }

    /// Press a key that loads the page at `path` again, among `n` pages.
    fn reloads(self: *Rig, key: []const u8, n: usize, path: []const u8) bool {
        const before = self.wait(n, path, 0) orelse return false;
        self.tap(key);
        return self.wait(n, path, before.load_seq + 1) != null;
    }

    /// Click the last button of the page's toolbar, and wait for the menu
    /// below it.
    /// `bare` is where the page begins without a row of tabs: the row goes a
    /// moment after its second tab, and a click aimed before that lands on
    /// the page.
    fn openMenu(self: *Rig, bare: usize) bool {
        if (!self.rowShown(bare, false)) return false;
        const at = self.menuButton() orelse return false;
        self.app.clickEx(self.win, at[0], at[1], 1, 100, 1) catch |err| {
            std.debug.print("smoke-e2e web keys: the click on the menu button: {s}\n", .{@errorName(err)});
            return false;
        };
        const deadline = clock.nowMs() + WAIT_MS;
        while (clock.nowMs() < deadline) {
            self.pump(25);
            // A tooltip is a popup too, and never this tall.
            for (self.app.windows.items) |popup| if (popup.popup and popup.frames > 0 and popup.h > 200) return true;
        }
        std.debug.print("smoke-e2e web keys: no menu after a click at {d:.0},{d:.0}\n", .{ at[0], at[1] });
        rigwin.savePng(self.app, self.win, FAIL_SHOT);
        return false;
    }

    /// The toolbar ends where the page's green begins.
    fn menuButton(self: *Rig) ?[2]f64 {
        const win = self.app.winById(self.win) orelse return null;
        const w: usize = @intCast(@max(win.w, 0));
        const shadow: usize = @intCast(@max(@divTrunc(win.w - win.geo_w, 2), 0));
        const y = self.pageTop() orelse return null;
        if (y < 20 or w < shadow + 22) return null;
        return .{ @floatFromInt(w - shadow - 22), @floatFromInt(y - 20) };
    }

    /// The first line of the window that is the page's green.
    fn pageTop(self: *Rig) ?usize {
        const win = self.app.winById(self.win) orelse return null;
        const w: usize = @intCast(@max(win.w, 0));
        const h: usize = @intCast(@max(win.h, 0));
        for (0..h) |y| {
            const at = (y * w + w / 2) * 4;
            if (at + 4 > win.pixels.items.len) return null;
            const px = win.pixels.items[at..][0..3];
            if (px[1] > px[0] +| 70 and px[1] > px[2] +| 70) return y;
        }
        return null;
    }

    /// `pageTop` once the page is painted, and the window is done with it.
    fn painted(self: *Rig) ?usize {
        const deadline = clock.nowMs() + WAIT_MS;
        while (self.pageTop() == null) : (self.pump(25)) if (clock.nowMs() >= deadline) return null;
        _ = self.app.waitVisualSettle(self.win, 120, 5_000, 0.1, null);
        return self.pageTop();
    }

    /// Wait until the page begins where it does with a bar more above it (the
    /// window's row of tabs, the search), or without; `bare` is where it does without.
    fn rowShown(self: *Rig, bare: usize, want: bool) bool {
        const deadline = clock.nowMs() + WAIT_MS;
        while (clock.nowMs() < deadline) : (self.pump(25)) {
            const top = self.pageTop() orelse continue;
            if (if (want) top > bare + 15 else top == bare) return true;
        }
        std.debug.print("smoke-e2e web keys: the page begins at {?d}, and at {d} without a bar more\n", .{ self.pageTop(), bare });
        rigwin.savePng(self.app, self.win, FAIL_SHOT);
        return false;
    }

    /// Click the "+" under the last row of the tree sidebar, and wait for
    /// its blank page among `n`. It is the lowest thing there.
    fn plus(self: *Rig, n: usize) ?Row {
        ctlsock.acted(self.arena.allocator(), self.app, self.sock);
        const win = self.app.winById(self.win) orelse return null;
        const x: usize = @intCast(@max(@divTrunc(win.w - win.geo_w, 2), 0) + 120);
        const y = lowestMark(win, x) orelse return null;
        self.app.clickEx(self.win, @floatFromInt(x), @floatFromInt(y), 1, 100, 1) catch return null;
        return self.wait(n, "", 0);
    }

    /// The lowest line of the window, above its bottom edge, that is not
    /// one colour around `x`.
    fn lowestMark(win: *const appdrive.Window, x: usize) ?usize {
        const width: usize = @intCast(win.w);
        const px = win.pixels.items;
        var y: usize = @intCast(@max(win.h - 40, 0));
        while (y > 60) : (y -= 1) {
            const row = (y * width + x - 100) * 4;
            if (row + 200 * 4 > px.len) return null;
            for (1..200) |i| for (0..3) |k| {
                if (@max(px[row + i * 4 + k], px[row + k]) - @min(px[row + i * 4 + k], px[row + k]) > 40) return y;
            };
        }
        return null;
    }

    fn action(self: *Rig, comptime name: []const u8) void {
        _ = ctlsock.roundtrip(self.arena.allocator(), self.app, self.sock, "{\"cmd\":\"action\",\"data\":\"" ++ name ++ "\"}\n");
    }

    /// Middle-click the link of the page at `path`, and wait for it to
    /// open behind that page as the last of `n`.
    fn openBehind(self: *Rig, n: usize, path: []const u8) ?Row {
        self.click(40, 2);
        _ = self.wait(n, path, 0) orelse return null;
        const deadline = clock.nowMs() + WAIT_MS;
        while (clock.nowMs() < deadline) : (self.pump(25)) {
            for (self.rows()) |row| if (row.at("/link")) return row;
        }
        return null;
    }

    /// Click the page's link for a new tab, and wait for it in front.
    fn openInFront(self: *Rig, n: usize) ?Row {
        self.click(85, 1);
        return self.wait(n, "/blank", 0);
    }

    /// Click low in the page, at `percent` of the window's width; the tree
    /// sidebar has less than 40 of them.
    fn click(self: *Rig, percent: i32, button: u32) void {
        self.clickAt(percent, 80, button);
    }

    pub fn clickAt(self: *Rig, across: i32, down: i32, button: u32) void {
        // Where the page is that was shown last, once it is drawn.
        ctlsock.acted(self.arena.allocator(), self.app, self.sock);
        const win = self.app.winById(self.win) orelse return;
        const x: f64 = @floatFromInt(@divTrunc(win.w * across, 100));
        const y: f64 = @floatFromInt(@divTrunc(win.h * down, 100));
        self.app.clickEx(self.win, x, y, button, 100, 1) catch |err| std.debug.print("smoke-e2e web keys: a click: {s}\n", .{@errorName(err)});
    }

    /// Type an address where the keyboard is, and go there.
    fn go(self: *Rig, n: usize, port: u16, path: []const u8) ?Row {
        var buf: [64]u8 = undefined;
        const url = std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}{s}", .{ port, path }) catch return null;
        return self.typed(n, url, path, 50);
    }

    fn typed(self: *Rig, n: usize, address: []const u8, path: []const u8, wait_ms: i64) ?Row {
        self.app.typeText(self.win, address) catch return null;
        ctlsock.acted(self.arena.allocator(), self.app, self.sock);
        self.pump(wait_ms);
        return self.after("Enter", n, path);
    }
};

/// The keys of a `sketerm web` window that shows /one from `port`.
pub fn ownWindow(allocator: std.mem.Allocator, app: *appdrive.App, win: u32, sock: [:0]const u8, port: u16, sidebar_key: []const u8) ?[]const u8 {
    var rig: Rig = .{ .arena = .init(allocator), .app = app, .sock = sock, .win = win };
    defer rig.arena.deinit();
    const first = rig.wait(1, "/one", 1) orelse return "the page of the browser window never had the keyboard";
    const bare = rig.painted() orelse return "the browser window never painted its page";
    if (!rig.knows("/one", true)) return "the first page of a browser window does not know that it has the keyboard";

    for ([_][]const u8{ "F5", "ctrl+r", "ctrl+shift+r", "ctrl+F5" }) |key| {
        if (rig.reloads(key, 1, "/one")) continue;
        std.debug.print("smoke-e2e web keys: {s} did not reload\n", .{key});
        return "a reload key did not load the page again";
    }

    if (!rig.knows("/one", true)) return "a page that was loaded again does not know that it has the keyboard";

    const plain = first.width() orelse return "the page did not say how wide it is";
    if (!waitWidth(&rig, plain, "ctrl+=", .narrower)) return "Ctrl+= did not zoom the page in";
    if (!waitWidth(&rig, plain, "ctrl+0", .same)) return "Ctrl+0 did not put the zoom back";

    if (!std.mem.startsWith(u8, first.title, "dark ")) return "a page of a browser on a dark desktop was not told so";
    // A key the page wants is the page's; the browser's search, which it
    // does not want, takes what is typed next.
    rig.press("ctrl+h");
    if (!rig.heard("h")) return "the page's own Ctrl+H did not reach it";
    rig.tap("ctrl+f");
    if (!rig.rowShown(bare, true)) return "Ctrl+F showed no search bar above the page";
    ctlsock.acted(rig.arena.allocator(), app, sock);
    app.typeText(win, "otter") catch return "typing in the search bar failed";
    if (!rig.found("1 of 3")) return "the search bar did not count the page's three matches";
    rig.tap("Return");
    if (!rig.found("2 of 3")) return "Enter in the search bar did not go to the second match";
    rig.tap("Escape");
    if (!rig.rowShown(bare, false)) return "Escape did not take the search bar away";
    // The page had the keyboard back for as long as a key takes to get to it.
    rig.pump(300);
    if (!rig.heard("h")) return "what was typed after Ctrl+F went to the page";

    // Full screen, first the page's and then the browser's: the page is as
    // wide as the screen, and a second one right after the first ends too.
    const screen = 1920;
    // A driver attached to a display was not told how large it is.
    app.output_width = screen;
    app.output_height = 1080;
    const small = if (app.winById(win)) |w| w.w else return "the browser window is gone";
    for (0..2) |_| {
        rig.clickAt(50, 40, 1);
        if (!rig.widthIs(screen)) return "a page that asked for full screen did not get the whole screen";
        rig.press("Escape");
        if (!rig.widthIs(plain)) return "Escape did not end the page's full screen";
        if (!rig.windowIs(small)) return "Escape left the window as large as the screen";
    }
    rig.press("F11");
    if (!rig.widthIs(screen)) return "F11 did not give the page the whole screen";
    rig.press("F11");
    if (!rig.widthIs(plain)) return "a second F11 did not bring the window back";

    // The address bar, and the page's keys from there.
    rig.press("ctrl+l");
    _ = rig.go(1, port, "/two") orelse return "an address typed after Ctrl+L did not load";
    if (!rig.knows("/two", true)) return "a page gone to by its address does not know that it has the keyboard";
    _ = rig.after("alt+Left", 1, "/one") orelse return "Alt+Left did not go back";
    if (!rig.knows("/one", true)) return "a page gone back to does not know that it has the keyboard";
    rig.press("F6");
    if (!rig.knows("/one", false)) return "a page thinks it has the keyboard, which is in the address bar";
    _ = rig.after("alt+Right", 1, "/two") orelse return "Alt+Right in the address bar did not go forward";
    if (!rig.knows("/two", true)) return "a page gone forward to does not know that it has the keyboard";

    const behind = rig.openBehind(2, "/two") orelse return "a middle click on a link did not open it behind the page";
    if (behind.private) return "the link of an ordinary page opened as a private one";
    _ = rig.after("ctrl+Tab", 2, "/link") orelse return "Ctrl+Tab did not go to the link's tab";
    _ = rig.after("ctrl+w", 1, "/two") orelse return "Ctrl+W did not close the link's tab";

    // A new tab opens with the keyboard in its address bar.
    _ = rig.after("ctrl+t", 2, "") orelse return "Ctrl+T opened no tab";
    _ = rig.after("ctrl+w", 1, "/two") orelse return "Ctrl+W did not close the new tab";
    rig.press("ctrl+l");
    _ = rig.after("ctrl+shift+t", 2, "/link") orelse return "Ctrl+Shift+T in the address bar did not reopen the link's tab";
    _ = rig.after("ctrl+w", 1, "/two") orelse return "Ctrl+W did not close the reopened tab";

    // The menu has the keyboard once it is open, on its first row: New Tab.
    if (!rig.openMenu(bare)) return "the browser's main menu did not open";
    _ = rig.after("Enter", 2, "") orelse return "Enter in the browser's main menu did not open a tab";
    const two = rig.after("ctrl+w", 1, "/two") orelse return "Ctrl+W did not close the tab of the main menu";

    // With the tree sidebar, a tab is a page of the one browser.
    rig.press(sidebar_key);
    const blank = rig.after("ctrl+t", 2, "") orelse return "Ctrl+T beside the sidebar opened no page";
    if (blank.pane != two.pane) return "Ctrl+T beside the sidebar opened a window tab instead of a page";
    _ = rig.go(2, port, "/three") orelse return "the page beside the sidebar did not load";
    // A reopened page knows where it was before and after.
    rig.press("ctrl+l");
    _ = rig.go(2, port, "/four") orelse return "the next page beside the sidebar did not load";
    _ = rig.after("ctrl+w", 1, "/two") orelse return "Ctrl+W did not close the page beside the sidebar";
    _ = rig.after("ctrl+shift+t", 2, "/four") orelse return "Ctrl+Shift+T did not reopen the page beside the sidebar";
    _ = rig.after("alt+Left", 2, "/three") orelse return "Alt+Left in a reopened page did not go to the one before it";
    _ = rig.after("alt+Right", 2, "/four") orelse return "Alt+Right did not go back to the reopened page";
    const three = rig.after("alt+Left", 2, "/three") orelse return "a second Alt+Left in a reopened page did not go back";
    if (three.pane != two.pane) return "the page beside the sidebar came back as a window tab";
    _ = rig.after("ctrl+Tab", 2, "/two") orelse return "Ctrl+Tab on a page did not go to the next page";
    rig.press("F6");
    _ = rig.after("ctrl+Tab", 2, "/three") orelse return "Ctrl+Tab in the address bar did not go to the next page";

    const private = rig.after("ctrl+shift+n", 3, "") orelse return "Ctrl+Shift+N opened no incognito tab";
    if (private.pane == two.pane) return "the incognito tab is a page of the ordinary browser";
    if (!private.private) return "the incognito tab is not a private one";
    _ = rig.go(3, port, "/secret") orelse return "the incognito tab did not load its page";
    const secret = rig.openBehind(4, "/secret") orelse return "a middle click in the incognito tab did not open the link";
    if (!secret.private) return "the link of an incognito tab opened outside it";
    _ = rig.after("ctrl+Tab", 4, "/link") orelse return "Ctrl+Tab did not go to the incognito link's tab";
    _ = rig.after("ctrl+w", 3, "/secret") orelse return "Ctrl+W did not close the incognito link's tab";
    const blank_link = rig.openInFront(4) orelse return "a link for a new tab did not open one in front, with the keyboard";
    if (!blank_link.private) return "the new tab a link of an incognito tab opened is outside it";
    _ = rig.after("ctrl+w", 3, "/secret") orelse return "Ctrl+W did not close the new tab of the incognito link";
    _ = rig.after("ctrl+Tab", 3, "/two") orelse return "Ctrl+Tab did not go round from the last tab to the first page";
    _ = rig.after("ctrl+shift+Tab", 3, "/secret") orelse return "Ctrl+Shift+Tab did not go back to the last tab";
    _ = rig.after("ctrl+w", 2, "/two") orelse return "Ctrl+W did not close the incognito tab";

    // The start of a name goes where its site is, once it was gone to twice.
    for ([_][]const u8{ "/one", "/two" }) |path| {
        var buf: [64]u8 = undefined;
        const address = std.fmt.bufPrint(&buf, "rigkeys.localhost:{d}{s}", .{ port, path }) catch return "web-keys address";
        rig.press("ctrl+l");
        const row = rig.typed(2, address, path, 50) orelse return "a named address did not load";
        if (std.mem.indexOf(u8, row.url, "rigkeys") == null) return "a named address went to another page";
    }
    rig.press("ctrl+l");
    // The rest of the name comes from the history, which is asked for it.
    const filled = rig.typed(2, "rigk", "/", 400) orelse return "the start of a known address did not go there";
    if (!std.mem.startsWith(u8, filled.url, "http://rigkeys.localhost:")) return "the start of a known address went elsewhere";

    rig.press("ctrl+n");
    if (!rig.count(3)) return "Ctrl+N opened no window with a page in it";
    return null;
}

/// The tree sidebar of a `sketerm web` window that shows /one: a tab the
/// user opens is a root whatever is in front, and is as private as that;
/// one a page opens is its child. The window's own row of tabs is there
/// from the second window tab on, or when it is asked for.
pub fn treeWindow(allocator: std.mem.Allocator, app: *appdrive.App, win: u32, sock: [:0]const u8, port: u16, sidebar_key: []const u8) ?[]const u8 {
    var rig: Rig = .{ .arena = .init(allocator), .app = app, .sock = sock, .win = win };
    defer rig.arena.deinit();
    const one = rig.wait(1, "/one", 1) orelse return "the page of the browser window never had the keyboard";
    const bare = rig.painted() orelse return "the browser window never painted its page";
    rig.action("toggle_tab_bar");
    if (!rig.rowShown(bare, true)) return "toggle_tab_bar did not show the row of the only tab: is it there already?";
    rig.action("toggle_tab_bar");
    if (!rig.rowShown(bare, false)) return "a second toggle_tab_bar did not hide the row again";

    rig.press(sidebar_key);
    const link = rig.openBehind(2, "/one") orelse return "a middle click on a link did not open it behind the page";
    if (link.pane != one.pane or link.parent != one.view) return "a link's page is not the child of the page it is on";
    _ = rig.after("ctrl+Tab", 2, "/link") orelse return "Ctrl+Tab did not go to the link's page";
    const plus_page = rig.plus(3) orelse return "the sidebar's + opened no page";
    if (plus_page.pane != one.pane) return "the sidebar's + opened a window tab instead of a page";
    if (plus_page.parent != null) return "the sidebar's + opened its page as a child of the one in front";
    _ = rig.after("ctrl+w", 2, "/link") orelse return "Ctrl+W on the new page did not go back to the link's";
    const key_page = rig.after("ctrl+t", 3, "") orelse return "Ctrl+T beside the sidebar opened no page";
    if (key_page.parent != null) return "Ctrl+T opened its page as a child of the one in front";
    _ = rig.after("ctrl+w", 2, "/link") orelse return "Ctrl+W on the page of Ctrl+T did not go back to the link's";
    const target = rig.openInFront(3) orelse return "a link for a new tab did not open one in front";
    if (target.parent != link.view) return "the page a nested page opened is not its child";
    if (!rig.rowShown(bare, false)) return "the row of tabs is there with one window tab";

    const private = rig.after("ctrl+shift+n", 4, "") orelse return "Ctrl+Shift+N opened no incognito tab";
    if (private.pane == one.pane) return "the incognito tab is a page of the ordinary browser";
    _ = rig.go(4, port, "/secret") orelse return "the incognito tab did not load its page";
    if (!rig.rowShown(bare, true)) return "the second window tab did not bring the row of tabs";
    _ = rig.openBehind(5, "/secret") orelse return "a middle click in the incognito tab did not open the link";
    _ = rig.after("ctrl+Tab", 5, "/link") orelse return "Ctrl+Tab did not go to the incognito link's page";
    const secret = rig.plus(6) orelse return "the sidebar's + opened no page in the incognito tab";
    if (secret.pane != private.pane or secret.parent != null) return "the sidebar's + in the incognito tab opened no root there";
    if (!secret.private) return "the sidebar's + in an incognito tab opened an ordinary page";
    for ([_]usize{ 5, 4, 3 }) |left| {
        rig.press("ctrl+w");
        if (!rig.count(left)) return "Ctrl+W did not close the incognito tab's pages one by one";
    }
    if (!rig.rowShown(bare, false)) return "the row of tabs stayed when one window tab was left";
    _ = rig.wait(3, "/blank", 0) orelse return "the ordinary browser's page did not come back with the keyboard";
    const plain = rig.plus(4) orelse return "the sidebar's + opened no page after the incognito tab went";
    if (plain.private or plain.parent != null) return "the page after the incognito tab is private or a child";

    // The browser quits with a page on full screen.
    app.output_width = 1920;
    app.output_height = 1080;
    rig.press("F11");
    return if (rig.windowIs(1920)) null else "F11 did not give a page beside the sidebar the whole screen";
}

/// Fill a browser that shows /one: a tab /link nobody looked at, a private
/// tab, and a second window.
pub fn fillSession(allocator: std.mem.Allocator, app: *appdrive.App, win: u32, sock: [:0]const u8, port: u16) ?[]const u8 {
    var rig: Rig = .{ .arena = .init(allocator), .app = app, .sock = sock, .win = win };
    defer rig.arena.deinit();
    _ = rig.wait(1, "/one", 1) orelse return "the page of the browser window never had the keyboard";
    for ([_][]const u8{ "/zero", "/one" }) |path| {
        rig.press("ctrl+l");
        _ = rig.go(1, port, path) orelse return "the page of the browser window went nowhere";
    }
    _ = rig.openBehind(2, "/one") orelse return "a middle click on a link did not open it behind the page";
    _ = rig.after("ctrl+shift+n", 3, "") orelse return "Ctrl+Shift+N opened no incognito tab";
    _ = rig.go(3, port, "/secret") orelse return "the incognito tab did not load its page";
    _ = rig.after("ctrl+Tab", 3, "/one") orelse return "Ctrl+Tab did not go round to the first page";
    rig.press("ctrl+n");
    if (!rig.count(4)) return "Ctrl+N opened no window with a page in it";
    return null;
}

/// What `fillSession` made is there after a new start.
pub fn sessionReturned(allocator: std.mem.Allocator, app: *appdrive.App, sock: [:0]const u8) ?[]const u8 {
    var rig: Rig = .{ .arena = .init(allocator), .app = app, .sock = sock, .win = 0 };
    defer rig.arena.deinit();
    if (!rig.count(3)) return "the last session did not come back with its three tabs";
    // The window with pages in it has the front page's name.
    const deadline = clock.nowMs() + WAIT_MS;
    while (rig.win == 0) : (rig.pump(25)) {
        for (app.windows.items) |w| if (!w.popup) if (w.title) |title| {
            if (std.mem.indexOf(u8, title, "keys /one") != null) rig.win = w.id;
        };
        if (clock.nowMs() >= deadline) return "no window shows the page that was in front";
    }
    var asleep = false;
    for (rig.rows()) |row| {
        if (row.private or std.mem.endsWith(u8, row.url, "/secret")) return "the private tab came back";
        // Its title is the one it had: nothing loaded it.
        if (row.at("/link")) asleep = row.load_seq == 0;
    }
    if (!asleep) return "the tab behind the front page is not there with its name, or loaded before anybody looked";
    app.focusWindow(rig.win) catch return "the window of the last session could not be activated";
    _ = rig.wait(3, "/one", 1) orelse return "the front page did not load again";
    _ = rig.after("alt+Left", 3, "/zero") orelse return "Alt+Left did not go to the page of before the browser ended";
    _ = rig.after("alt+Right", 3, "/one") orelse return "Alt+Right did not go forward again after a restart";
    rig.press("ctrl+Tab");
    _ = rig.wait(3, "/link", 1) orelse return "the tab behind it did not load when it was looked at";
    return null;
}

fn waitWidth(rig: *Rig, plain: u32, key: []const u8, want: enum { narrower, same }) bool {
    rig.press(key);
    const deadline = clock.nowMs() + WAIT_MS;
    while (clock.nowMs() < deadline) : (rig.pump(25)) {
        for (rig.rows()) |row| {
            const width = row.width() orelse continue;
            if (if (want == .same) width == plain else width < plain) return true;
        }
    }
    return false;
}

/// The keys of a web tab in a terminal window: `pane` shows /one.
pub fn terminalWindow(allocator: std.mem.Allocator, app: *appdrive.App, win: u32, sock: [:0]const u8, pane: u32) ?[]const u8 {
    var rig: Rig = .{ .arena = .init(allocator), .app = app, .sock = sock, .win = win };
    defer rig.arena.deinit();
    const panes = rig.panes().len;
    if (!rig.reloads("ctrl+shift+r", rig.rows().len, "/one")) return "Ctrl+Shift+R on a page in a terminal window did not reload it";
    if (rig.panes().len != panes) return "Ctrl+Shift+R on a page split its tab";
    rig.press("ctrl+w");
    const deadline = clock.nowMs() + WAIT_MS;
    while (std.mem.indexOfScalar(u32, rig.panes(), pane) != null) {
        if (clock.nowMs() >= deadline) return "Ctrl+W on a web tab's only page left its shell behind";
        rig.pump(25);
    }
    if (rig.panes().len != panes - 1) return "Ctrl+W on a web tab closed more than that tab";
    return null;
}
