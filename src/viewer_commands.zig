//! The viewer's commands: every verb of its window, with its name, icon,
//! keys and the kinds of file it is for, and the menus made of them.
//!
//! One list feeds the header's buttons, the menus, the key handler and
//! the Keyboard Shortcuts window, so a command has one name and one key
//! wherever it appears. `ui/viewerchrome.zig` runs them and says which can
//! act right now.
//!
//! GTK-free, so it lives in both test roots.

const std = @import("std");
const reflect = @import("util/reflect.zig");

/// What is on show, as far as a command cares.
pub const Kind = enum {
    nothing,
    /// A picture that stands still, and the one a document is shown as.
    picture,
    animation,
    /// Text, a hex dump, or what a folder or an archive holds.
    text,
    /// Video and sound.
    media,
    /// A terminal recording.
    recording,
};

/// A key that two of them have does the first one that applies.
pub const Command = enum {
    // What plays.
    play,
    restart,
    seek_back,
    seek_forward,
    seek_back_far,
    seek_forward_far,
    skip_silence,
    smaller_stream,
    // A picture.
    zoom_in,
    zoom_out,
    fit,
    fill,
    actual_size,
    rotate_left,
    rotate_right,
    full_resolution,
    copy_image,
    // Any file.
    open,
    open_with,
    show_in_files,
    reload,
    properties,
    previous,
    next,
    fullscreen,
};

pub const COMMAND_COUNT: usize = reflect.fields(Command).len;

pub const Group = enum {
    playback,
    picture,
    file,

    /// Its heading in the Keyboard Shortcuts window.
    pub fn title(self: Group) [:0]const u8 {
        return switch (self) {
            .playback => "Video, sound and recordings",
            .picture => "Pictures",
            .file => "Any file",
        };
    }
};

pub const Info = struct {
    /// A trailing ellipsis means it asks something before it acts.
    label: [:0]const u8,
    /// Themed icon name. A row with a check mark shows that instead.
    icon: [:0]const u8,
    /// In GTK accel-string form; menus and tooltips show the first.
    accels: []const []const u8 = &.{},
};

pub fn info(cmd: Command) Info {
    return switch (cmd) {
        .play => .{ .label = "Play or Pause", .icon = "media-playback-start-symbolic", .accels = &.{ "space", "KP_Space", "k" } },
        .restart => .{ .label = "Play from the Start", .icon = "media-skip-backward-symbolic", .accels = &.{"r"} },
        .seek_back => .{ .label = "Back 5 Seconds", .icon = "media-seek-backward-symbolic", .accels = &.{"comma"} },
        .seek_forward => .{ .label = "Forward 5 Seconds", .icon = "media-seek-forward-symbolic", .accels = &.{"period"} },
        .seek_back_far => .{ .label = "Back 30 Seconds", .icon = "media-seek-backward-symbolic", .accels = &.{"less"} },
        .seek_forward_far => .{ .label = "Forward 30 Seconds", .icon = "media-seek-forward-symbolic", .accels = &.{"greater"} },
        .skip_silence => .{ .label = "Skip Silence", .icon = "media-skip-forward-symbolic", .accels = &.{"s"} },
        .smaller_stream => .{ .label = "Stream a Smaller Version", .icon = "network-server-symbolic", .accels = &.{"t"} },

        .zoom_in => .{ .label = "Zoom In", .icon = "zoom-in-symbolic", .accels = &.{ "plus", "equal", "KP_Add" } },
        .zoom_out => .{ .label = "Zoom Out", .icon = "zoom-out-symbolic", .accels = &.{ "minus", "KP_Subtract" } },
        .fit => .{ .label = "Fit to Window", .icon = "zoom-fit-best-symbolic", .accels = &.{"f"} },
        .fill => .{ .label = "Fill Window", .icon = "zoom-fit-best-symbolic", .accels = &.{"c"} },
        .actual_size => .{ .label = "Actual Size", .icon = "zoom-original-symbolic", .accels = &.{ "0", "KP_0" } },
        .rotate_left => .{ .label = "Rotate Left", .icon = "object-rotate-left-symbolic", .accels = &.{"bracketleft"} },
        .rotate_right => .{ .label = "Rotate Right", .icon = "object-rotate-right-symbolic", .accels = &.{"bracketright"} },
        .full_resolution => .{ .label = "View Full Resolution", .icon = "folder-download-symbolic" },
        .copy_image => .{ .label = "Copy Image", .icon = "edit-copy-symbolic", .accels = &.{"<Control>c"} },

        .open => .{ .label = "Open\u{2026}", .icon = "document-open-symbolic", .accels = &.{"<Control>o"} },
        .open_with => .{ .label = "Open With\u{2026}", .icon = "system-run-symbolic" },
        .show_in_files => .{ .label = "Show in Sketerm Files", .icon = "folder-open-symbolic" },
        .reload => .{ .label = "Reload", .icon = "view-refresh-symbolic", .accels = &.{ "F5", "r" } },
        .properties => .{ .label = "Properties\u{2026}", .icon = "document-properties-symbolic", .accels = &.{"<Alt>Return"} },
        .previous => .{ .label = "Previous File", .icon = "go-previous-symbolic", .accels = &.{"Left"} },
        .next => .{ .label = "Next File", .icon = "go-next-symbolic", .accels = &.{"Right"} },
        .fullscreen => .{ .label = "Fullscreen", .icon = "view-fullscreen-symbolic", .accels = &.{"F11"} },
    };
}

pub fn label(cmd: Command) [:0]const u8 {
    return info(cmd).label;
}

pub fn accels(cmd: Command) []const []const u8 {
    return info(cmd).accels;
}

pub fn group(cmd: Command) Group {
    return switch (cmd) {
        .play,
        .restart,
        .seek_back,
        .seek_forward,
        .seek_back_far,
        .seek_forward_far,
        .skip_silence,
        .smaller_stream,
        => .playback,
        .zoom_in,
        .zoom_out,
        .fit,
        .fill,
        .actual_size,
        .rotate_left,
        .rotate_right,
        .full_resolution,
        .copy_image,
        => .picture,
        .open,
        .open_with,
        .show_in_files,
        .reload,
        .properties,
        .previous,
        .next,
        .fullscreen,
        => .file,
    };
}

/// Whether `cmd` means anything for this kind of file.
pub fn applies(cmd: Command, kind: Kind) bool {
    return switch (group(cmd)) {
        .file => cmd == .open or kind != .nothing,
        .picture => kind == .picture or kind == .animation,
        .playback => switch (cmd) {
            .play => kind == .animation or kind == .media or kind == .recording,
            .skip_silence => kind == .recording,
            .smaller_stream => kind == .media,
            else => kind == .media or kind == .recording,
        },
    };
}

/// A run of menu rows.
pub const Section = struct {
    rows: []const Command,
    /// The rows are a submenu of this name, unless only one of them is
    /// for the file on show.
    submenu: ?[:0]const u8 = null,
    icon: [:0]const u8 = "",
    /// No separator before it.
    joined: bool = false,
};

/// The main menu, down to Preferences. It has every command once.
pub const MENU = [_]Section{
    .{ .rows = &.{ .open, .open_with, .show_in_files, .copy_image, .reload, .properties } },
    .{ .rows = &.{ .previous, .next } },
    .{
        .submenu = "Zoom",
        .icon = "zoom-in-symbolic",
        .rows = &.{ .zoom_in, .zoom_out, .fit, .fill, .actual_size },
    },
    .{ .joined = true, .rows = &.{ .rotate_left, .rotate_right, .full_resolution } },
    .{
        .joined = true,
        .submenu = "Playback",
        .icon = "media-playback-start-symbolic",
        .rows = &.{ .play, .restart, .seek_back, .seek_forward, .seek_back_far, .seek_forward_far, .skip_silence, .smaller_stream },
    },
    .{ .joined = true, .rows = &.{.fullscreen} },
};

/// The right-click menu of a picture.
pub const CONTEXT = [_]Section{
    .{ .rows = &.{ .copy_image, .open_with, .show_in_files, .reload, .properties } },
    .{ .rows = &.{ .fit, .fill, .actual_size, .zoom_in, .zoom_out } },
    .{ .rows = &.{ .rotate_left, .rotate_right, .full_resolution, .play } },
    .{ .rows = &.{ .previous, .next } },
    .{ .rows = &.{.fullscreen} },
};

/// The menu behind the percentage: three ways to choose a size by
/// itself, of which one or none is on, and fixed ones.
pub const SIZES = [_]Command{ .fit, .fill, .actual_size };
pub const PERCENTAGES = [_]u16{ 25, 50, 200, 400 };

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;

test "viewer commands: every one says what it is, once" {
    for (0..COMMAND_COUNT) |i| {
        const a = info(@enumFromInt(i));
        try t.expect(a.label.len > 0 and a.icon.len > 0);
        for (0..i) |j| try t.expect(!std.ascii.eqlIgnoreCase(a.label, info(@enumFromInt(j)).label));
    }
}

test "viewer commands: a key does one thing for a kind of file" {
    for (std.enums.values(Kind)) |kind| {
        for (0..COMMAND_COUNT) |i| {
            const a: Command = @enumFromInt(i);
            if (!applies(a, kind)) continue;
            for (0..i) |j| {
                const b: Command = @enumFromInt(j);
                if (!applies(b, kind)) continue;
                for (accels(a)) |ka| for (accels(b)) |kb| {
                    if (!std.ascii.eqlIgnoreCase(ka, kb)) continue;
                    // R reloads a file and starts one that plays again.
                    try t.expect(b == .restart and a == .reload);
                };
            }
            // The key a menu shows is never the shared one.
            if (a == .reload) try t.expect(!std.mem.eql(u8, accels(a)[0], accels(.restart)[0]));
        }
    }
}

test "viewer commands: the main menu has every one once" {
    var seen: [COMMAND_COUNT]u8 = @splat(0);
    for (MENU) |section| for (section.rows) |cmd| {
        seen[@intFromEnum(cmd)] += 1;
    };
    for (seen, 0..) |n, i| {
        if (n != 1) std.debug.print("{s} is in the menu {d} times\n", .{ @tagName(@as(Command, @enumFromInt(i))), n });
        try t.expectEqual(@as(u8, 1), n);
    }
}

test "viewer commands: a file is offered only what it can do" {
    for (std.enums.values(Kind)) |kind| {
        try t.expect(applies(.open, kind));
        try t.expectEqual(kind != .nothing, applies(.fullscreen, kind));
        try t.expectEqual(kind == .picture or kind == .animation, applies(.zoom_in, kind));
        try t.expectEqual(applies(.zoom_in, kind), applies(.rotate_left, kind));
    }
    try t.expect(applies(.play, .animation) and !applies(.play, .picture) and !applies(.play, .text));
    // An animation has a frame to step to, not five seconds to go back.
    try t.expect(!applies(.seek_back, .animation) and applies(.seek_back, .media));
    try t.expect(applies(.skip_silence, .recording) and !applies(.skip_silence, .media));
}
