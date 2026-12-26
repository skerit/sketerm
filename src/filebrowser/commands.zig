//! The file browser's commands: every verb that acts on the pane, its
//! folder or the selection, with its name, icon, explanation and key.
//!
//! One list feeds the menu bar, the toolbar menu, the command palette
//! and the key table (`ui/browser/nav.zig`), so a command has one name
//! and one key wherever it appears. `ui/browser/commands.zig` runs
//! them and says which can act right now.
//!
//! The verbs that need a clicked file (Open With, Compress, Tags…)
//! stay in the entry's own context menu.
//!
//! GTK-free, so it lives in both test roots.

const std = @import("std");
const reflect = @import("../util/reflect.zig");

/// In the order the palette lists them for an empty query: what a
/// folder is usually opened for first, housekeeping last.
pub const Command = enum {
    // Making and reaching things here.
    new_folder,
    new_document,
    terminal_here,
    search,
    filter,
    location,
    jump,
    // Going places.
    back,
    forward,
    up,
    home,
    trash_folder,
    shell_directory,
    bookmark,
    // The selection.
    open_preview,
    cut,
    copy,
    paste,
    rename,
    trash,
    delete,
    copy_to_peer,
    move_to_peer,
    undo,
    redo,
    select_all,
    select_pattern,
    invert_selection,
    visual_select,
    mark,
    properties,
    // How the folder is shown.
    hidden_files,
    view_icons,
    view_details,
    view_compact,
    view_columns,
    flat_view,
    disk_usage,
    reload,
    places_sidebar,
    info_panel,
    transfer_center,
    // Tabs, panes and windows.
    new_tab,
    terminal_tab,
    new_window,
    move_to_new_window,
    move_to_window,
    reopen_tab,
    close_tab,
    split_right,
    split_down,
    show_shell,
    close_pane,
    close_window,
    preferences,
};

pub const COMMAND_COUNT: usize = reflect.fields(Command).len;

/// Everything the UI says about one command.
pub const Info = struct {
    /// A trailing ellipsis means it asks something before it acts.
    label: [:0]const u8,
    describe: [:0]const u8,
    /// Themed icon name. The ones with a check mark show that in a
    /// menu instead, and this only in the palette.
    icon: [:0]const u8,
    /// The browser's own keys for it, in GTK accel-string form; menus
    /// and the palette show the first. A command that a window action
    /// also runs shows that action's key when it has none here.
    accels: []const []const u8 = &.{},
};

pub fn info(cmd: Command) Info {
    return switch (cmd) {
        .new_folder => .{
            .label = "Create New Folder\u{2026}",
            .describe = "Make a folder in the one you are looking at.",
            .icon = "folder-new-symbolic",
            .accels = &.{"<Control><Shift>n"},
        },
        .new_document => .{
            .label = "Create New Document\u{2026}",
            .describe = "Make an empty file in this folder.",
            .icon = "document-new-symbolic",
        },
        .terminal_here => .{
            .label = "Open in Terminal",
            .describe = "Change this pane's shell to this folder and show it.",
            .icon = "sketerm-terminal-symbolic",
        },
        .terminal_tab => .{
            .label = "Open Terminal Tab Here",
            .describe = "Open a new terminal tab in this folder, on the machine it is on.",
            .icon = "sketerm-terminal-symbolic",
        },
        .search => .{
            .label = "Search\u{2026}",
            .describe = "Find files by name or by content, in this folder and everything below it.",
            .icon = "system-search-symbolic",
            .accels = &.{"<Control>f"},
        },
        .filter => .{
            .label = "Filter This Folder\u{2026}",
            .describe = "Show only the names that contain what you type.",
            .icon = "edit-find-symbolic",
            .accels = &.{"<Control>i"},
        },
        .location => .{
            .label = "Location\u{2026}",
            .describe = "Type a path to go to, or host:/path for a folder on another machine.",
            .icon = "document-edit-symbolic",
            .accels = &.{"<Control>l"},
        },
        .jump => .{
            .label = "Jump to Folder\u{2026}",
            .describe = "Type part of a name to go to a folder you visit often.",
            .icon = "go-jump-symbolic",
            .accels = &.{"<Control>j"},
        },
        .back => .{ .label = "Back", .describe = "Return to the folder you came from.", .icon = "go-previous-symbolic", .accels = &.{"<Alt>Left"} },
        .forward => .{ .label = "Forward", .describe = "Undo one step back.", .icon = "go-next-symbolic", .accels = &.{"<Alt>Right"} },
        .up => .{ .label = "Up One Folder", .describe = "Go to the folder this one is in.", .icon = "go-up-symbolic", .accels = &.{"<Alt>Up"} },
        .home => .{ .label = "Home", .describe = "Go to your home folder on the machine this tab shows.", .icon = "user-home-symbolic", .accels = &.{"<Alt>Home"} },
        .trash_folder => .{ .label = "Trash", .describe = "Look in the trash of the machine this tab shows.", .icon = "user-trash-symbolic" },
        .shell_directory => .{
            .label = "Go to Shell Directory",
            .describe = "Show the folder this pane's shell is in.",
            .icon = "sketerm-terminal-symbolic",
        },
        .bookmark => .{
            .label = "Add Bookmark",
            .describe = "Keep this folder in the Places sidebar and the Bookmarks menu.",
            .icon = "bookmark-new-symbolic",
            .accels = &.{"<Control>d"},
        },
        .open_preview => .{
            .label = "Quick Look",
            .describe = "Look at the selected file without opening an application.",
            .icon = "view-reveal-symbolic",
            .accels = &.{ "space", "KP_Space" },
        },
        .cut => .{ .label = "Cut", .describe = "Move the selected files where you paste them.", .icon = "edit-cut-symbolic", .accels = &.{"<Control>x"} },
        .copy => .{ .label = "Copy", .describe = "Copy the selected files where you paste them.", .icon = "edit-copy-symbolic", .accels = &.{"<Control>c"} },
        .paste => .{ .label = "Paste", .describe = "Put the files you cut or copied in this folder.", .icon = "edit-paste-symbolic", .accels = &.{"<Control>v"} },
        .rename => .{
            .label = "Rename\u{2026}",
            .describe = "Rename the selected file, or several at once by a pattern.",
            .icon = "document-edit-symbolic",
            .accels = &.{"F2"},
        },
        .trash => .{ .label = "Move to Trash", .describe = "Throw the selected files away. Undo brings them back.", .icon = "user-trash-symbolic", .accels = &.{ "Delete", "KP_Delete" } },
        .delete => .{
            .label = "Delete Permanently\u{2026}",
            .describe = "Remove the selected files for good, past the trash.",
            .icon = "edit-delete-symbolic",
            .accels = &.{ "<Shift>Delete", "<Shift>KP_Delete" },
        },
        .copy_to_peer => .{ .label = "Copy to Other Pane", .describe = "Copy the selected files to the folder in the pane beside this one.", .icon = "edit-copy-symbolic", .accels = &.{"F5"} },
        .move_to_peer => .{ .label = "Move to Other Pane", .describe = "Move the selected files to the folder in the pane beside this one.", .icon = "edit-cut-symbolic", .accels = &.{"F6"} },
        .undo => .{ .label = "Undo", .describe = "Take back the last rename, copy, move or trash.", .icon = "edit-undo-symbolic", .accels = &.{"<Control>z"} },
        .redo => .{ .label = "Redo", .describe = "Do again what Undo took back.", .icon = "edit-redo-symbolic", .accels = &.{"<Control>y"} },
        .select_all => .{ .label = "Select All", .describe = "Select everything in this folder.", .icon = "edit-select-all-symbolic", .accels = &.{"<Control>a"} },
        .select_pattern => .{
            .label = "Select by Pattern\u{2026}",
            .describe = "Select the names that match a pattern like *.jpg.",
            .icon = "edit-select-all-symbolic",
            .accels = &.{"<Control>s"},
        },
        .invert_selection => .{
            .label = "Invert Selection",
            .describe = "Select what is not selected, and drop what is.",
            .icon = "edit-select-all-symbolic",
            .accels = &.{"<Control><Shift>a"},
        },
        .visual_select => .{
            .label = "Visual Select Mode",
            .describe = "Select with the arrow keys alone, until Enter or Escape.",
            .icon = "edit-select-all-symbolic",
            .accels = &.{"<Control><Shift>x"},
        },
        .mark => .{
            .label = "Mark in Register\u{2026}",
            .describe = "Add the selected files to a named list that spans folders and machines.",
            .icon = "sketerm-starred-symbolic",
            .accels = &.{"<Control>m"},
        },
        .properties => .{
            .label = "Properties\u{2026}",
            .describe = "Size, dates, permissions and tags of the selected file, or of this folder.",
            .icon = "document-properties-symbolic",
            .accels = &.{"<Alt>Return"},
        },
        .hidden_files => .{
            .label = "Show Hidden Files",
            .describe = "Show or hide the names that start with a dot.",
            .icon = "view-reveal-symbolic",
            .accels = &.{"<Control>h"},
        },
        .view_icons => .{ .label = "Icon Grid", .describe = "Show this folder as large icons and thumbnails.", .icon = "view-grid-symbolic", .accels = &.{"<Control>1"} },
        .view_details => .{ .label = "Details List", .describe = "Show this folder as a list with sizes, dates and other columns.", .icon = "view-list-symbolic", .accels = &.{"<Control>2"} },
        .view_compact => .{ .label = "Compact List", .describe = "Show this folder as a list of names, close together.", .icon = "view-list-symbolic", .accels = &.{"<Control>3"} },
        .view_columns => .{ .label = "Miller Columns", .describe = "Show the folders above this one beside it, a column each.", .icon = "view-dual-symbolic", .accels = &.{"<Control>4"} },
        .flat_view => .{
            .label = "Flat View",
            .describe = "List the files of every folder below this one together.",
            .icon = "view-list-symbolic",
            .accels = &.{"<Control>b"},
        },
        .disk_usage => .{ .label = "Analyze Disk Usage", .describe = "See which folders and files take the most space here.", .icon = "drive-harddisk-symbolic" },
        .reload => .{ .label = "Reload", .describe = "Read this folder again.", .icon = "view-refresh-symbolic", .accels = &.{"<Control>r"} },
        .places_sidebar => .{ .label = "Places Sidebar", .describe = "Show or hide bookmarks, recent folders and drives at the side.", .icon = "sidebar-show-symbolic", .accels = &.{"F9"} },
        .info_panel => .{ .label = "Information Panel", .describe = "Show or hide a preview and the details of the selected file.", .icon = "sketerm-preview-pane-symbolic" },
        .transfer_center => .{ .label = "Transfer Center", .describe = "Show or hide everything being copied, moved or unpacked.", .icon = "folder-download-symbolic" },
        .new_tab => .{ .label = "New Tab", .describe = "Open another tab on this folder.", .icon = "tab-new-symbolic", .accels = &.{"<Control>t"} },
        .new_window => .{ .label = "New Window", .describe = "Open another window on this folder.", .icon = "window-new-symbolic", .accels = &.{"<Control>n"} },
        .move_to_new_window => .{ .label = "Move Tab to New Window", .describe = "Take this folder tab out into a window of its own, with its history and what runs in it.", .icon = "window-new-symbolic" },
        .move_to_window => .{ .label = "Move Tab to Window", .describe = "Take this folder tab to another open window, with its history and what runs in it.", .icon = "send-to-symbolic" },
        .reopen_tab => .{ .label = "Reopen Closed Tab", .describe = "Bring back the folder tab you closed last, with its history.", .icon = "document-open-recent-symbolic" },
        .close_tab => .{ .label = "Close Tab", .describe = "Close this folder tab.", .icon = "window-close-symbolic", .accels = &.{"<Control>w"} },
        .split_right => .{ .label = "Split Left / Right", .describe = "Put a second file browser beside this one, to copy or move between the two.", .icon = "sketerm-split-left-right-symbolic" },
        .split_down => .{ .label = "Split Top / Bottom", .describe = "Put a second file browser below this one, to copy or move between the two.", .icon = "sketerm-split-top-bottom-symbolic" },
        .show_shell => .{ .label = "Show Shell", .describe = "Swap this file browser for the pane's shell. The browser stays as it is.", .icon = "sketerm-terminal-symbolic" },
        .close_pane => .{ .label = "Close Pane", .describe = "Close this file browser and give its space back.", .icon = "window-close-symbolic" },
        .close_window => .{ .label = "Close Window", .describe = "Close this window with all its tabs.", .icon = "window-close-symbolic" },
        .preferences => .{ .label = "Preferences\u{2026}", .describe = "Change how sketerm looks and works.", .icon = "preferences-system-symbolic" },
    };
}

pub fn label(cmd: Command) [:0]const u8 {
    return info(cmd).label;
}

pub fn describe(cmd: Command) [:0]const u8 {
    return info(cmd).describe;
}

pub fn icon(cmd: Command) [:0]const u8 {
    return info(cmd).icon;
}

/// The keys the browser itself answers with `cmd`.
pub fn accels(cmd: Command) []const []const u8 {
    return info(cmd).accels;
}

/// Whether the file picker offers `cmd`. It is one location in a
/// dialog: no tabs, panes, windows or shell to act on, and nothing
/// that changes a file that is already there.
pub fn inPicker(cmd: Command) bool {
    return switch (cmd) {
        .terminal_here,
        .terminal_tab,
        .shell_directory,
        .cut,
        .paste,
        .rename,
        .trash,
        .delete,
        .copy_to_peer,
        .move_to_peer,
        .undo,
        .redo,
        .disk_usage,
        .transfer_center,
        .new_tab,
        .new_window,
        .move_to_new_window,
        .move_to_window,
        .reopen_tab,
        .close_tab,
        .split_right,
        .split_down,
        .show_shell,
        .close_pane,
        .close_window,
        .preferences,
        => false,
        else => true,
    };
}

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;

test "file commands: every one says what it is, once" {
    for (0..COMMAND_COUNT) |i| {
        const a = info(@enumFromInt(i));
        try t.expect(a.label.len > 0 and a.icon.len > 0);
        // A sentence that adds something to the label.
        try t.expect(std.mem.endsWith(u8, a.describe, "."));
        try t.expect(std.mem.count(u8, a.describe, " ") > std.mem.count(u8, a.label, " "));
        for (0..i) |j| {
            const b = info(@enumFromInt(j));
            try t.expect(!std.ascii.eqlIgnoreCase(a.label, b.label));
        }
    }
}

test "file commands: no key belongs to two of them" {
    for (0..COMMAND_COUNT) |i| {
        for (accels(@enumFromInt(i)), 0..) |a, ai| {
            for (0..COMMAND_COUNT) |j| {
                for (accels(@enumFromInt(j)), 0..) |b, bi| {
                    if (i == j and ai == bi) continue;
                    try t.expect(!std.ascii.eqlIgnoreCase(a, b));
                }
            }
        }
    }
}

test "file commands: the picker offers nothing that changes files or needs a pane" {
    for ([_]Command{ .trash, .delete, .rename, .paste, .undo, .new_tab, .close_pane, .show_shell, .preferences }) |cmd|
        try t.expect(!inPicker(cmd));
    // A save dialog does need these.
    for ([_]Command{ .new_folder, .hidden_files, .location, .search, .view_icons, .home }) |cmd|
        try t.expect(inPicker(cmd));
}
