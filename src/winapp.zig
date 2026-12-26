//! GUI host for window-stream channels (GUI-only; GTK): the render
//! half of "macOS apps on Linux". One WsHost per `winstream`
//! channel; each remote window becomes a GtkWindow + GtkPicture fed
//! by full BGRA frames (winstream/proto.zig). Input goes back as
//! input_* units — evdev key codes and window-local pixels; the
//! remote agent translates. No compositor brain here: the remote
//! end is pixels, not protocol.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("c.zig").c;
const cast = @import("util/cast.zig");
const proto = @import("winstream/proto.zig");
const rw = @import("remote_window.zig");
const vcodec = @import("wlhost/vcodec.zig");
const build_options = @import("build_options");
const rmenu = @import("remote_menu.zig");

pub const WsHost = struct {
    allocator: std.mem.Allocator,
    windows: std.AutoHashMapUnmanaged(u32, *Win) = .empty,
    inbuf: std.ArrayList(u8) = .empty,
    out: std.ArrayList(u8) = .empty,
    zbuf: std.ArrayList(u8) = .empty,
    /// Scratch for a decoded video tile's BGRA before blitting (-Dvideo).
    vscratch: std.ArrayList(u8) = .empty,
    dead: bool = false,
    on_flush: ?*const fn (ctx: ?*anyopaque) void = null,
    flush_ctx: ?*anyopaque = null,
    /// Fired the first time a remote window actually appears. The
    /// session counts as having shown a window only from here —
    /// channel-open alone must not, or an app that dies before
    /// presenting anything takes the wrong exit path and the user
    /// never sees why. Mirrors the native side's first-toplevel-frame
    /// signal.
    on_window: ?*const fn (ctx: ?*anyopaque) void = null,
    window_ctx: ?*anyopaque = null,

    const Win = struct {
        host: *WsHost,
        id: u32,
        window: *c.GtkWindow,
        picture: *c.GtkWidget,
        /// Last size applied to the GtkWindow, in points. The remote
        /// window resizes (e.g. Calculator Basic↔Scientific) by sending
        /// frames at a new resolution; we resize the window to match.
        w: i32 = 0,
        h: i32 = 0,
        /// macOS opaque-resize workaround (shared with the Wayland
        /// backend); inert on every other platform.
        opaque_resize: rw.OpaqueResize = .{},

        /// Draggable (title-bar) rects measured by the remote daemon's
        /// Accessibility hit-test (proto win_drag), in the window's point
        /// space (ref_w/ref_h). A primary press inside one moves THIS
        /// window locally instead of forwarding the click — a forwarded
        /// title-bar drag moves the window on the Mac, not here.
        drag_rects: []proto.DragRect = &.{},
        drag_ref_w: i16 = 0,
        drag_ref_h: i16 = 0,
        /// False between a title-bar press (which began a local move) and
        /// its release, so the release isn't forwarded either. Mirrors
        /// wlapp.zig's fwd_press for the host-resize band.
        fwd_press: bool = true,
        /// A primary press landed in a drag region; we're deciding click
        /// vs window-drag. The WM move is deferred until the pointer moves
        /// past a threshold, so a plain CLICK forwards to the app (so
        /// title-bar buttons work) instead of being eaten as a 0-distance
        /// drag. Resolved on motion (→ move) or release (→ forward click).
        pending_drag: bool = false,
        press_x: f64 = 0,
        press_y: f64 = 0,
        press_btn: c_uint = 0,
        /// The click gesture, so a deferred move can claim its sequence.
        click_gesture: ?*anyopaque = null,

        /// Persistent BGRA backing (w*h*4). Full frames fill it,
        /// damaged patches (win_patch_c) blit into it, and every
        /// present re-wraps it as a texture — so a damaged-rect source
        /// only has to ship the rect, not the whole window.
        backing: std.ArrayList(u8) = .empty,
        /// Active recording of this window (host menu): GIF or WebM.
        /// Same state and same start/stop/save rules as the Wayland
        /// backend — rmenu.WindowRec is shared, not copied.
        rec: rmenu.WindowRec = .{},
        /// The win_vtile stream decoder (build_options.video).
        vdec: vcodec.StreamDecoder = .{},

        /// Release the state this Win owns, never its widgets; the one copy every teardown path runs.
        fn releaseOwned(win: *Win, allocator: std.mem.Allocator) void {
            win.opaque_resize.cancel();
            win.rec.abort();
            allocator.free(win.drag_rects);
            win.drag_rects = &.{};
            win.backing.deinit(allocator);
            win.backing = .empty;
            win.vdec.deinit();
        }

        /// Release, destroy the GtkWindow and free the Win itself.
        fn destroy(win: *Win, allocator: std.mem.Allocator) void {
            win.releaseOwned(allocator);
            _ = c.g_object_set_data(@ptrCast(win.window), "sketerm-winapp", null);
            c.gtk_window_destroy(win.window);
            allocator.destroy(win);
        }

        /// Is (x,y) — picture-local — inside a draggable region? Rects are
        /// in point space; scale to the current frame size so the test
        /// matches the press coordinates.
        fn inDragRegion(win: *Win, x: f64, y: f64) bool {
            if (win.drag_rects.len == 0 or win.drag_ref_w <= 0 or win.drag_ref_h <= 0) return false;
            const sx = @as(f64, @floatFromInt(win.w)) / @as(f64, @floatFromInt(win.drag_ref_w));
            const sy = @as(f64, @floatFromInt(win.h)) / @as(f64, @floatFromInt(win.drag_ref_h));
            for (win.drag_rects) |r| {
                const bx = @as(f64, @floatFromInt(r.x)) * sx;
                const by = @as(f64, @floatFromInt(r.y)) * sy;
                const bw = @as(f64, @floatFromInt(r.w)) * sx;
                const bh = @as(f64, @floatFromInt(r.h)) * sy;
                if (x >= bx and x < bx + bw and y >= by and y < by + bh) return true;
            }
            return false;
        }

        /// Queue a pointer unit for this window and flush. `detail`
        /// is the X11 button for press/release, ignored otherwise.
        fn sendPtr(win: *Win, kind: u8, x: f64, y: f64, detail: u32) void {
            proto.appendInputPtr(&win.host.out, win.host.allocator, .{ .win = win.id, .kind = kind, .x = x, .y = y, .detail = detail }) catch return;
            win.host.flush();
        }

        /// Queue a key unit (evdev code + X11-order mods) and flush.
        fn sendKey(win: *Win, key: u32, pressed: bool, state: c.GdkModifierType) void {
            proto.appendInputKey(&win.host.out, win.host.allocator, .{ .win = win.id, .key = key, .pressed = pressed, .mods = @as(u32, @intCast(state)) & 0xff }) catch return;
            win.host.flush();
        }

        /// Re-wrap the backing buffer as a texture and show it.
        fn present(win: *Win) void {
            if (win.w <= 0 or win.h <= 0) return;
            const need: usize = @as(usize, @intCast(win.w)) * @as(usize, @intCast(win.h)) * 4;
            if (win.backing.items.len < need) return;
            // 0 = premultiplied BGRA — what the winstream agent sends.
            const tex = rw.newTexture(win.w, win.h, 0, win.backing.items[0..need]) orelse return;
            defer c.g_object_unref(tex);
            c.gtk_picture_set_paintable(@ptrCast(win.picture), @ptrCast(tex));
            // 0 = premultiplied BGRA, the format the backing holds.
            win.rec.addFrame(win.backing.items[0..need], @intCast(win.w), @intCast(win.h), 0);
        }

        /// Ctrl+right-click host menu: the winstream backend's half of
        /// the shared host-menu contract (rmenu.popupHostMenu). No
        /// pop-out / show-in-tab rows: a streamed window is always a
        /// floating toplevel, there is no embedded mode to leave.
        fn showHostMenu(win: *Win, x: f64, y: f64) void {
            var plan_buf: [rmenu.MAX_HOST_MENU_ROWS]rmenu.HostMenuItem = undefined;
            // `embedded` / `can_embed` stay false: a streamed window is
            // always a floating toplevel, there is no embedded mode to
            // leave. `hostMenuPlan` therefore never yields the two
            // embedding rows here — pinned by a unit test in wlapp.zig,
            // since the skip below would otherwise drop them silently.
            const plan = rmenu.hostMenuPlan(.{ .recording = win.rec.active() }, &plan_buf);
            var rows: [rmenu.MAX_HOST_MENU_ROWS]rmenu.HostMenuRow = undefined;
            var n: usize = 0;
            for (plan) |item| {
                const cb = switch (item) {
                    .screenshot => &onMenuScreenshot,
                    .record_webm, .stop_recording => &onMenuRecordWebm,
                    .record_gif => &onMenuRecordGif,
                    .pop_out, .show_in_tab => continue,
                    .close => &onMenuClose,
                };
                rows[n] = .{ .label = rmenu.hostMenuLabel(item), .cb = cb, .ctx = win };
                n += 1;
            }
            rmenu.popupHostMenu(win.picture, x, y, rows[0..n]);
        }

        fn onMenuScreenshot(btn: ?*c.GtkButton, user: ?*anyopaque) callconv(.c) void {
            const win = cast.userData(Win, user);
            rmenu.popdownHostMenu(btn);
            rmenu.screenshotPicture(win.host.allocator, win.window, win.picture);
        }

        fn onMenuRecordGif(btn: ?*c.GtkButton, user: ?*anyopaque) callconv(.c) void {
            const win = cast.userData(Win, user);
            rmenu.popdownHostMenu(btn);
            win.rec.toggle(win.host.allocator, win.window, .gif);
        }

        fn onMenuRecordWebm(btn: ?*c.GtkButton, user: ?*anyopaque) callconv(.c) void {
            const win = cast.userData(Win, user);
            rmenu.popdownHostMenu(btn);
            win.rec.toggle(win.host.allocator, win.window, .webm);
        }

        /// Ask the remote app to close, the same request the window
        /// manager's close button sends (onCloseRequest).
        fn onMenuClose(btn: ?*c.GtkButton, user: ?*anyopaque) callconv(.c) void {
            const win = cast.userData(Win, user);
            rmenu.popdownHostMenu(btn);
            c.gtk_window_close(win.window);
        }
    };

    pub fn create(allocator: std.mem.Allocator) !*WsHost {
        const self = try allocator.create(WsHost);
        self.* = .{ .allocator = allocator };
        return self;
    }

    pub fn destroy(self: *WsHost) void {
        var it = self.windows.valueIterator();
        while (it.next()) |w| w.*.destroy(self.allocator);
        self.windows.deinit(self.allocator);
        self.inbuf.deinit(self.allocator);
        self.out.deinit(self.allocator);
        self.zbuf.deinit(self.allocator);
        self.vscratch.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// A streamed window as the switcher sees it -- the same shape the
    /// Wayland backend reports, with the Wayland-only fields left at
    /// their defaults (a streamed window is always floating and ships
    /// no app identity).
    pub const WinInfo = rw.WinInfo;

    /// How `remote_window.zig` reads a streamed window. No app_id and
    /// no embedding accessor: this backend has neither concept.
    const win_ops: rw.Ops(Win) = .{
        .idOf = struct {
            fn f(win: *Win) u32 {
                return win.id;
            }
        }.f,
        .windowOf = struct {
            fn f(win: *Win) *c.GtkWindow {
                return win.window;
            }
        }.f,
        .previewOf = struct {
            fn f(win: *Win) *c.GtkWidget {
                return win.picture;
            }
        }.f,
    };

    /// Snapshot of open streamed windows; each paintable must be unrefed.
    pub fn windowInfos(self: *WsHost, allocator: std.mem.Allocator) []WinInfo {
        return rw.windowInfos(Win, win_ops, allocator, &self.windows);
    }

    pub fn presentWindow(self: *WsHost, id: u32) void {
        const win = self.windows.get(id) orelse return;
        c.gtk_window_present(win.window);
    }

    pub fn windowCount(self: *const WsHost) usize {
        return self.windows.count();
    }

    /// Stable overview metadata hash; pixel commits deliberately do not count.
    pub fn overviewHash(self: *const WsHost, seed: u64) u64 {
        return rw.overviewHash(Win, win_ops, seed, &self.windows);
    }

    /// How many of its windows are being recorded.
    pub fn recordings(self: *const WsHost) usize {
        var n: usize = 0;
        var it = self.windows.valueIterator();
        while (it.next()) |w| n += @intFromBool(w.*.rec.active());
        return n;
    }

    pub fn takeOut(self: *WsHost) []const u8 {
        return self.out.items;
    }

    pub fn clearOut(self: *WsHost) void {
        self.out.clearRetainingCapacity();
    }

    /// One chan_data payload. Errors are fatal (caller closes).
    pub fn feed(self: *WsHost, bytes: []const u8) !void {
        if (self.dead) return;
        try self.inbuf.appendSlice(self.allocator, bytes);
        var pos: usize = 0;
        while (proto.peelUnit(self.inbuf.items[pos..]) catch return error.Protocol) |p| {
            self.unit(p.unit) catch return error.Protocol;
            pos += p.consumed;
        }
        if (pos > 0) {
            const rem = self.inbuf.items.len - pos;
            std.mem.copyForwards(u8, self.inbuf.items[0..rem], self.inbuf.items[pos..]);
            self.inbuf.shrinkRetainingCapacity(rem);
        }
    }

    fn unit(self: *WsHost, u: proto.Unit) !void {
        switch (u.tag) {
            .win_open => {
                const wo = proto.decodeWinOpen(u.payload) orelse return error.Protocol;
                _ = self.winFor(wo.win, wo.w, wo.h, wo.title);
            },
            .win_frame, .win_frame_z => {
                const fr = (proto.decodeFrameAny(u.tag, u.payload, &self.zbuf, self.allocator) catch return error.Protocol) orelse return error.Protocol;
                self.showFrame(fr.win, fr.w, fr.h, fr.pixels);
            },
            .win_frame_c => {
                const fr = (proto.decodeFrameC(u.payload, &self.zbuf, self.allocator) catch return error.Protocol) orelse return error.Protocol;
                self.showFrame(fr.win, fr.w, fr.h, fr.pixels);
            },
            .win_patch_c => {
                const p = (proto.decodePatchC(u.payload, &self.zbuf, self.allocator) catch return error.Protocol) orelse return error.Protocol;
                self.showPatch(p);
            },
            .win_vtile => if (comptime build_options.video) {
                const wv = proto.decodeWinVtile(u.payload) orelse return error.Protocol;
                const peeled = (vcodec.peelTile(wv.blob) catch return error.Protocol) orelse return error.Protocol;
                const tile = peeled.tile;
                if (tile.w <= 0 or tile.h <= 0) return error.Protocol;
                const win = self.windows.get(wv.win) orelse return;
                if (win.backing.items.len == 0) return; // need a base frame first
                // Undecodable tiles are dropped (the backing keeps the
                // previous frame; the next keyframe recovers), never a
                // protocol fault — same rule as compositor.zig pool_vtile.
                if (try win.vdec.decode(self.allocator, tile, &self.vscratch) != .decoded) return;
                rw.blitRect(win.backing.items, win.w, win.h, self.vscratch.items, tile.x, tile.y, tile.w, tile.h);
                win.present();
            },
            .win_title => {
                if (u.payload.len < 4) return error.Protocol;
                const id = std.mem.readInt(u32, u.payload[0..4], .little);
                const win = self.windows.get(id) orelse return;
                var buf: [256:0]u8 = undefined;
                const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{u.payload[4..]}, 0) catch return;
                c.gtk_window_set_title(win.window, z.ptr);
            },
            .win_close => {
                if (u.payload.len < 4) return error.Protocol;
                const id = std.mem.readInt(u32, u.payload[0..4], .little);
                const win = self.windows.get(id) orelse return;
                _ = self.windows.remove(id);
                win.destroy(self.allocator);
            },
            .win_drag => {
                const wd = proto.decodeWinDrag(u.payload) orelse return error.Protocol;
                const win = self.windows.get(wd.win) orelse return;
                self.allocator.free(win.drag_rects);
                win.drag_rects = &.{};
                if (wd.n > 0) {
                    const buf = self.allocator.alloc(proto.DragRect, wd.n) catch return;
                    for (0..wd.n) |i| buf[i] = proto.dragRectAt(wd.body, i);
                    win.drag_rects = buf;
                }
                win.drag_ref_w = wd.ref_w;
                win.drag_ref_h = wd.ref_h;
            },
            else => {},
        }
    }

    fn showFrame(self: *WsHost, id: u32, w: i32, h: i32, pixels: []const u8) void {
        const win = self.winFor(id, w, h, "remote window") orelse return;
        const need: usize = @as(usize, @intCast(w)) * @as(usize, @intCast(h)) * 4;
        if (pixels.len < need) return;
        win.backing.resize(self.allocator, need) catch return;
        @memcpy(win.backing.items, pixels[0..need]);
        win.present();
    }

    /// Apply a damaged sub-rect into the window's backing, then present.
    /// Dropped if no full frame has established the backing yet.
    fn showPatch(self: *WsHost, p: proto.Patch) void {
        const win = self.windows.get(p.win) orelse return;
        if (win.backing.items.len == 0) return;
        rw.blitRect(win.backing.items, win.w, win.h, p.pixels, p.x, p.y, p.w, p.h);
        win.present();
    }

    fn winFor(self: *WsHost, id: u32, w: i32, h: i32, title: []const u8) ?*Win {
        if (self.windows.get(id)) |win| {
            // Remote window changed size — track it and resize the
            // GtkWindow so the picture isn't scaled into a stale box.
            if (w > 0 and h > 0 and (win.w != w or win.h != h)) {
                win.w = w;
                win.h = h;
                c.gtk_window_set_default_size(win.window, w, h);
                if (builtin.os.tag == .macos) win.opaque_resize.arm();
            }
            return win;
        }
        const win = self.allocator.create(Win) catch return null;
        // Same free-floating chrome as a Wayland app window —
        // undecorated (the macOS title bar is in the captured
        // pixels), transparent, taskbar-joined. See remote_window.zig.
        var tbuf: [256:0]u8 = undefined;
        const tz: [:0]const u8 = std.fmt.bufPrintSentinel(&tbuf, "{s}", .{title}, 0) catch "remote app";
        const widgets = rw.create(tz, w, h, false) orelse {
            self.allocator.destroy(win);
            return null;
        };
        const window = widgets.window;
        const picture = widgets.picture;
        win.* = .{
            .host = self,
            .id = id,
            .window = window,
            .picture = picture,
            .w = w,
            .h = h,
            .opaque_resize = rw.OpaqueResize.init(window, null, null),
        };
        self.windows.put(self.allocator, id, win) catch {
            c.gtk_window_destroy(window);
            self.allocator.destroy(win);
            return null;
        };
        _ = c.g_object_set_data(@ptrCast(window), "sketerm-winapp", win);
        _ = c.g_signal_connect_data(@ptrCast(window), "close-request", @ptrCast(&onCloseRequest), win, null, 0);

        const motion = c.gtk_event_controller_motion_new();
        _ = c.g_signal_connect_data(@ptrCast(motion), "motion", @ptrCast(&onMotion), win, null, 0);
        c.gtk_widget_add_controller(picture, motion);
        const click = c.gtk_gesture_click_new();
        win.click_gesture = @ptrCast(click);
        c.gtk_gesture_single_set_button(@ptrCast(click), 0);
        _ = c.g_signal_connect_data(@ptrCast(click), "pressed", @ptrCast(&onPress), win, null, 0);
        _ = c.g_signal_connect_data(@ptrCast(click), "released", @ptrCast(&onRelease), win, null, 0);
        c.gtk_widget_add_controller(picture, @ptrCast(click));
        const scroll = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES);
        _ = c.g_signal_connect_data(@ptrCast(scroll), "scroll", @ptrCast(&onScroll), win, null, 0);
        c.gtk_widget_add_controller(picture, @ptrCast(scroll));
        const key = c.gtk_event_controller_key_new();
        _ = c.g_signal_connect_data(@ptrCast(key), "key-pressed", @ptrCast(&onKeyPress), win, null, 0);
        _ = c.g_signal_connect_data(@ptrCast(key), "key-released", @ptrCast(&onKeyRelease), win, null, 0);
        c.gtk_widget_add_controller(@ptrCast(window), key);

        c.gtk_window_present(window);
        // Announce only once the window is fully built and mapped, so a
        // failure above never counts as "a window was shown".
        if (self.on_window) |f| f(self.window_ctx);
        return win;
    }

    fn flush(self: *WsHost) void {
        if (self.on_flush) |f| f(self.flush_ctx);
    }

    fn onCloseRequest(_: ?*c.GtkWindow, user: ?*anyopaque) callconv(.c) c.gboolean {
        const win = cast.userData(Win, user);
        if (win.host.dead) return 0;
        var p: [4]u8 = undefined;
        std.mem.writeInt(u32, &p, win.id, .little);
        proto.appendUnit(&win.host.out, win.host.allocator, .close_req, &p) catch return 0;
        win.host.flush();
        return 1;
    }

    /// Squared pointer travel (px²) past which a title-bar press becomes a
    /// window-move rather than a click.
    const drag_threshold_sq: f64 = 5 * 5;

    fn onMotion(_: ?*c.GtkEventControllerMotion, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
        const win = cast.userData(Win, user);
        if (win.pending_drag) {
            // Deciding click vs window-drag: only once the pointer travels
            // past the threshold do we hand the move to the WM. Until then
            // suppress motion forwarding (it's a potential window drag, not
            // app input).
            const dx = x - win.press_x;
            const dy = y - win.press_y;
            if (dx * dx + dy * dy > drag_threshold_sq) {
                win.pending_drag = false;
                // Claim the gesture so it resolves cleanly when the WM takes
                // the grab (the gesture then never sees the release).
                if (win.click_gesture) |g| _ = c.gtk_gesture_set_state(@ptrCast(g), c.GTK_EVENT_SEQUENCE_CLAIMED);
                rw.beginMove(win.window, win.press_btn, x, y);
            }
            return;
        }
        win.sendPtr(0, x, y, 0);
    }

    fn onPress(g: ?*c.GtkGestureClick, _: c_int, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
        const win = cast.userData(Win, user);
        const btn = c.gtk_gesture_single_get_current_button(@ptrCast(g));
        // Ctrl+right-click is the HOST menu (screenshot / record /
        // close) — the same chord and the same rows the Wayland
        // backend answers with; every other press goes to the app.
        const state = c.gtk_event_controller_get_current_event_state(@ptrCast(g));
        if (btn == 3 and (state & c.GDK_CONTROL_MASK) != 0) {
            _ = c.gtk_gesture_set_state(@ptrCast(g), c.GTK_EVENT_SEQUENCE_CLAIMED);
            win.fwd_press = false;
            win.showHostMenu(x, y);
            return;
        }
        // A primary press on a title-bar region MIGHT start a local
        // window-move — but defer that until the pointer actually moves
        // (see onMotion). A press+release with no movement is a real click
        // and is forwarded (onRelease), so title-bar buttons work.
        if (btn == 1 and win.inDragRegion(x, y)) {
            win.pending_drag = true;
            win.press_x = x;
            win.press_y = y;
            win.press_btn = btn;
            win.fwd_press = false;
            return;
        }
        win.pending_drag = false;
        win.fwd_press = true;
        win.sendPtr(1, x, y, btn);
    }

    fn onRelease(g: ?*c.GtkGestureClick, _: c_int, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
        const win = cast.userData(Win, user);
        const btn = c.gtk_gesture_single_get_current_button(@ptrCast(g));
        if (win.pending_drag) {
            // Released without dragging → it was a click on title-bar
            // chrome (button/title). Forward the whole click to the app.
            win.pending_drag = false;
            win.sendPtr(1, win.press_x, win.press_y, win.press_btn);
            win.sendPtr(2, x, y, btn);
            return;
        }
        if (!win.fwd_press) return; // a window-move consumed the press
        win.sendPtr(2, x, y, btn);
    }

    fn onScroll(ctl: ?*c.GtkEventControllerScroll, dx: f64, dy: f64, user: ?*anyopaque) callconv(.c) c.gboolean {
        // Wheel events arrive as ±1 notches; touchpads report
        // surface pixels — normalize to wheel-line-ish units so the
        // agent can treat x/y as scroll lines.
        const surface = c.gtk_event_controller_scroll_get_unit(ctl) == c.GDK_SCROLL_UNIT_SURFACE;
        const scale: f64 = if (surface) 40.0 else 1.0;
        cast.userData(Win, user).sendPtr(3, dx / scale, dy / scale, 0);
        return 1;
    }

    fn onKeyPress(_: ?*c.GtkEventControllerKey, _: c_uint, keycode: c_uint, state: c.GdkModifierType, user: ?*anyopaque) callconv(.c) c.gboolean {
        if (rw.evdevCode(keycode)) |key| cast.userData(Win, user).sendKey(key, true, state);
        return 1;
    }

    fn onKeyRelease(_: ?*c.GtkEventControllerKey, _: c_uint, keycode: c_uint, state: c.GdkModifierType, user: ?*anyopaque) callconv(.c) void {
        if (rw.evdevCode(keycode)) |key| cast.userData(Win, user).sendKey(key, false, state);
    }
};

test "drag regions are hit-tested in the window's current scale" {
    const t = std.testing;
    var rects = [_]proto.DragRect{
        .{ .x = 0, .y = 0, .w = 100, .h = 10 },
        .{ .x = 60, .y = 40, .w = 20, .h = 10 },
    };
    // Measured against a 100x50 reference, shown at 200x100: every
    // rect doubles. No GTK object is touched by the hit test.
    var win = WsHost.Win{
        .host = undefined,
        .id = 1,
        .window = undefined,
        .picture = undefined,
        .w = 200,
        .h = 100,
        .drag_rects = &rects,
        .drag_ref_w = 100,
        .drag_ref_h = 50,
    };
    try t.expect(win.inDragRegion(0, 0));
    try t.expect(win.inDragRegion(199, 19));
    try t.expect(!win.inDragRegion(199, 20));
    try t.expect(!win.inDragRegion(200, 0));
    try t.expect(win.inDragRegion(120, 80));
    try t.expect(win.inDragRegion(159, 99));
    try t.expect(!win.inDragRegion(119, 80));
    try t.expect(!win.inDragRegion(120, 79));
    // No rects, or no reference size to scale by: never draggable.
    win.drag_rects = &.{};
    try t.expect(!win.inDragRegion(0, 0));
    win.drag_rects = &rects;
    win.drag_ref_w = 0;
    try t.expect(!win.inDragRegion(0, 0));
}

test "forwarded stream window releases an unfinished recording and backing on teardown" {
    const a = std.testing.allocator;
    var win: WsHost.Win = .{
        .host = undefined,
        .id = 1,
        .window = undefined,
        .picture = undefined,
        .drag_rects = try a.alloc(proto.DragRect, 2),
        .rec = .{ .gif = @import("util/gifrec.zig").Rec.init(a, 0) },
    };
    defer win.releaseOwned(a);
    const pixels = @as([(4 * 4 * 4)]u8, @splat(255));
    try win.backing.appendSlice(a, &pixels);
    try win.rec.gif.?.addShmFrame(&pixels, 4, 4, 0, 100);
    try std.testing.expect(win.rec.gif.?.pend != null);
    win.releaseOwned(a);
    try std.testing.expect(!win.rec.active());
    try std.testing.expectEqual(@as(usize, 0), win.backing.items.len);
    try std.testing.expectEqual(@as(usize, 0), win.drag_rects.len);
}
