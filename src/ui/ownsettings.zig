//! The settings of a window that is no `Window`: the editor's and the
//! viewer's own. Its config, the keys bound in it, and a Preferences
//! window whose changes land in both and in config.conf.
//!
//! `prefs.zig` knows a window by an address; here it is this struct's,
//! so it may not move while Preferences can be open.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const clock = @import("../util/clock.zig");
const platform = @import("../util/platform.zig");
const Config = @import("../config.zig").Config;
const debounce = @import("debounce.zig");
const input = @import("input.zig");
const prefs = @import("prefs.zig");
const winconfig = @import("winconfig.zig");

/// What the settings need from the window they belong to.
pub const Host = struct {
    ctx: *anyopaque,
    /// `config` and `bindings` are new ones. Slices of the old config are
    /// freed as soon as this returns. Null for a window that keeps none
    /// and reads a setting when it needs it.
    changed: ?*const fn (ctx: *anyopaque) void = null,
    /// Show `text`: a change was not saved, and Preferences is closed.
    say: *const fn (ctx: *anyopaque, text: [:0]const u8) void,
};

pub const OwnSettings = struct {
    allocator: std.mem.Allocator,
    window: *c.GtkWidget,
    host: Host,
    config: Config,
    bindings: std.ArrayList(input.Binding) = .empty,
    save: debounce.State = .{},
    said: winconfig.ToastGate = .{},
    /// The window is on its way out: nothing can be shown in it.
    closing: bool = false,

    pub fn load(allocator: std.mem.Allocator, window: *c.GtkWidget, host: Host) OwnSettings {
        var self = OwnSettings{
            .allocator = allocator,
            .window = window,
            .host = host,
            .config = Config.loadWithOverride(allocator, winconfig.configPathOverride()),
        };
        input.rebuildBindings(&self.bindings, allocator, self.config.keybinds.items);
        return self;
    }

    /// Called while the window is being destroyed: writes a change that
    /// still waits, and closes Preferences.
    pub fn close(self: *OwnSettings) void {
        self.closing = true;
        const left = self.save.teardown();
        if (left.source != 0) _ = c.g_source_remove(left.source);
        if (left.persist) self.write();
        prefs.closeForWindow(@ptrCast(self));
    }

    pub fn deinit(self: *OwnSettings) void {
        self.bindings.deinit(self.allocator);
        self.config.deinit();
    }

    /// The window action a key is bound to, if any.
    pub fn action(self: *const OwnSettings, keyval: c_uint, state: c.GdkModifierType) ?input.Action {
        return input.matchWithDefaults(self.bindings.items, keyval, state);
    }

    pub fn openPrefs(self: *OwnSettings, page: prefs.Page) void {
        if (!prefs.isOpenForWindow(@ptrCast(self)) and !self.save.pending) self.reread();
        prefs.open(self.allocator, @ptrCast(self.window), @ptrCast(self), self.config, &onApply, page) catch |err|
            std.debug.print("sketerm: prefs dialog: {s}\n", .{@errorName(err)});
    }

    /// Take over what others saved since the window opened. `Config.save`
    /// refuses to write over a file it has not seen.
    fn reread(self: *OwnSettings) void {
        const path = winconfig.resolveActiveConfigPath(self.allocator) catch return;
        defer self.allocator.free(path);
        var fresh = Config.loadFromPath(self.allocator, path) catch return;
        if (std.meta.eql(fresh.disk, self.config.disk)) return fresh.deinit();
        self.adopt(fresh);
    }

    fn adopt(self: *OwnSettings, fresh: Config) void {
        var old = self.config;
        defer old.deinit();
        self.config = fresh;
        input.rebuildBindings(&self.bindings, self.allocator, self.config.keybinds.items);
        if (self.host.changed) |changed| changed(self.host.ctx);
    }

    fn onApply(ptr: *anyopaque, edited: *const Config) void {
        const self: *OwnSettings = @ptrCast(@alignCast(ptr));
        self.adopt(edited.clone(self.allocator) catch |err| {
            std.debug.print("sketerm: config apply failed: {s}\n", .{@errorName(err)});
            return;
        });
        if (self.save.source != 0) _ = c.g_source_remove(self.save.source);
        self.save.scheduled(c.g_timeout_add(winconfig.SAVE_DELAY_MS, @ptrCast(&onSaveTick), @ptrCast(self)));
    }

    fn onSaveTick(user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(OwnSettings, user);
        if (self.save.fired()) self.write();
        return 0;
    }

    fn write(self: *OwnSettings) void {
        const before = self.config.disk;
        const path = winconfig.resolveActiveConfigPath(self.allocator) catch |err| return self.notSaved(err);
        defer self.allocator.free(path);
        self.config.save(self.allocator, path) catch |err| return self.notSaved(err);
        prefs.noteSaved(@ptrCast(self), before, self.config.disk);
    }

    fn notSaved(self: *OwnSettings, err: anyerror) void {
        std.debug.print("sketerm: prefs persist failed: {s}\n", .{@errorName(err)});
        if (self.closing or !self.said.allow(@errorName(err), clock.nowMs())) return;
        const text = whyNotSaved(err);
        if (!prefs.showNotice(@ptrCast(self), text)) self.host.say(self.host.ctx, text);
    }
};

/// A toast shows one line of about 45 letters.
fn whyNotSaved(err: anyerror) [:0]const u8 {
    return switch (err) {
        error.ConfigChanged => "Not saved. Reopen Preferences and try again.",
        error.ConfigUnreadable, error.ConfigNotLoaded => "Not saved: cannot read the settings file.",
        else => "Not saved: cannot write the settings file.",
    };
}

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;

/// Settings on a config file of their own, and another window's copy of it.
const Rig = struct {
    dir: @import("../util/pathz.zig").TempDir,
    path_buf: [96]u8,
    path: []const u8,
    override: ?[]const u8,
    other: Config,
    own: OwnSettings,
    changes: u32,
    said: [:0]const u8,

    fn start(self: *Rig) !void {
        self.dir = @import("../util/pathz.zig").TempDir.make("own-settings") orelse return error.SkipZigTest;
        self.path = try std.fmt.bufPrint(&self.path_buf, "{s}/config.conf", .{self.dir.path()});
        self.override = winconfig.configPathOverride();
        winconfig.setConfigPathOverride(self.path);
        self.changes = 0;
        self.said = "";
        self.other = Config.loadWithOverride(t.allocator, self.path);
        self.own = OwnSettings.load(t.allocator, undefined, .{ .ctx = self, .changed = &changed, .say = &say });
    }

    fn stop(self: *Rig) void {
        self.own.deinit();
        self.other.deinit();
        winconfig.setConfigPathOverride(self.override);
        self.dir.remove();
    }

    fn changed(ctx: *anyopaque) void {
        const self: *Rig = @ptrCast(@alignCast(ctx));
        self.changes += 1;
    }

    fn say(ctx: *anyopaque, text: [:0]const u8) void {
        const self: *Rig = @ptrCast(@alignCast(ctx));
        self.said = text;
    }
};

test "own settings: a change is in use at once, and saved over what others saved before" {
    var rig: Rig = undefined;
    try rig.start();
    defer rig.stop();

    rig.other.editor_tab_width = 3;
    try rig.other.save(t.allocator, rig.path);
    rig.own.reread();
    try t.expectEqual(@as(u32, 1), rig.changes);
    try t.expectEqual(@as(u16, 3), rig.own.config.editor_tab_width);
    // The same file again is no change.
    rig.own.reread();
    try t.expectEqual(@as(u32, 1), rig.changes);

    var edited = try rig.own.config.clone(t.allocator);
    edited.editor_soft_wrap = .always;
    rig.own.adopt(edited);
    try t.expectEqual(@as(u32, 2), rig.changes);
    // The window closes before the change was written.
    rig.own.save.scheduled(0);
    rig.own.close();
    try t.expectEqualStrings("", rig.said);

    var saved = try Config.loadFromPath(t.allocator, rig.path);
    defer saved.deinit();
    try t.expectEqual(@as(u16, 3), saved.editor_tab_width);
    try t.expectEqual(.always, saved.editor_soft_wrap);
}

test "own settings: a change that cannot be saved is said, once" {
    var rig: Rig = undefined;
    try rig.start();
    defer rig.stop();

    rig.other.editor_tab_width = 3;
    try rig.other.save(t.allocator, rig.path);
    rig.own.write();
    try t.expectEqualStrings(whyNotSaved(error.ConfigChanged), rig.said);
    rig.said = "";
    rig.own.write();
    try t.expectEqualStrings("", rig.said);

    // What the other window saved stands.
    var saved = try Config.loadFromPath(t.allocator, rig.path);
    defer saved.deinit();
    try t.expectEqual(@as(u16, 3), saved.editor_tab_width);
}

test "own settings: a key follows the config" {
    var rig: Rig = undefined;
    try rig.start();
    defer rig.stop();
    const main_mod = if (platform.is_macos) c.GDK_META_MASK else c.GDK_CONTROL_MASK;
    try t.expectEqual(input.Action.prefs_open, rig.own.action(c.GDK_KEY_comma, main_mod) orelse return error.NoAction);

    rig.own.adopt(try Config.loadFromBytes(t.allocator, "keybind.prefs_open = <Control><Alt>p\n"));
    try t.expect(rig.own.action(c.GDK_KEY_comma, main_mod) == null);
    try t.expectEqual(input.Action.prefs_open, rig.own.action(c.GDK_KEY_p, c.GDK_CONTROL_MASK | c.GDK_ALT_MASK).?);
}
