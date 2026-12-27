//! Config-aware SSH connection helpers for headless IPC clients.

const std = @import("std");
const Config = @import("../config.zig").Config;
const muxclient = @import("../mux/client.zig");
const logins = @import("../mux/logins.zig");

pub fn connectSsh(allocator: std.mem.Allocator, host: []const u8) !muxclient.Conn {
    var cfg = Config.load(allocator);
    defer cfg.deinit();
    return muxclient.Conn.connectSshWith(allocator, host, cfg.muxConnectOptions());
}

/// `who`: whether somebody asked, or a lost link is to come back by itself.
pub fn connectSshOnce(allocator: std.mem.Allocator, host: []const u8, who: logins.Who) !muxclient.Conn {
    var cfg = Config.load(allocator);
    defer cfg.deinit();
    var options = cfg.muxConnectOptions();
    options.who = who;
    return muxclient.Conn.connectSshOnceWith(allocator, host, options);
}
