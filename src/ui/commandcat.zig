//! The command catalogue: every command the palette and the address bar
//! can offer, as data. A row says what has to be in front of the user
//! for it to mean anything, in which applications it exists and under
//! which heading it is listed; `build` picks the rows of one moment.
//!
//! GTK-free, so it lives in BOTH test roots. Icon names are carried as
//! strings and resolved by whichever view draws them.

const std = @import("std");
const reflect = @import("../util/reflect.zig");
const Action = @import("action.zig").Action;
const ecmd = @import("../editor/commands.zig");
const fcmd = @import("../filebrowser/commands.zig");
const suggest = @import("../util/suggest.zig");

pub const Kind = enum {
    /// Dispatched through `Window.dispatchAction`.
    action,
    /// Run against the editor of the pane in front.
    editor,
    /// Run against the file browser of the pane in front.
    file,
    /// Opens a durable tab on a configured `[domain.<name>]` host.
    domain,
};

/// The application a window belongs to: a process of `sketerm files` or
/// `sketerm web` has no other windows than its own kind.
pub const App = enum { terminal, files, web };

/// What the pane shows.
pub const Front = enum {
    terminal,
    files,
    web,
    editor,
    panel,

    /// The heading of the commands that are about it.
    pub fn title(self: Front) [:0]const u8 {
        return switch (self) {
            .terminal => "Terminal",
            .files => "Files",
            .web => "Web page",
            .editor => "Editor",
            .panel => "Panel",
        };
    }
};

pub const Apps = std.EnumSet(App);
pub const Fronts = std.EnumSet(Front);
pub const Actions = std.EnumSet(Action);

/// The headings of the bare list, in the order they come in.
pub const Group = enum {
    /// What is about the thing in front, whose name heads it.
    front,
    tabs,
    panes,
    sessions,
    web,
    layouts,
    sketerm,

    pub fn title(self: Group, front: Front) [:0]const u8 {
        return switch (self) {
            .front => front.title(),
            .tabs => "Tabs",
            .panes => "Panes",
            .sessions => "Sessions",
            .web => "Web",
            .layouts => "Layouts",
            .sketerm => "Sketerm",
        };
    }
};

pub const Row = struct {
    icon: [:0]const u8,
    title: [:0]const u8,
    desc: [:0]const u8,
    /// Other words that find it. They are not on screen.
    also: []const u8 = "",
    group: Group,
    kind: Kind = .action,
    /// Meaningful for `.action` (and left at a harmless default for
    /// the other kinds, which dispatch through their own field).
    action: Action = .command_palette,
    /// What has to be in front.
    on: Fronts = .full,
    /// The applications that have it.
    in: Apps = .full,
    /// What the pane must have besides what is in front: a swap says
    /// what it brings up, so it needs that to be there.
    behind: ?Front = null,
    /// Whether a toggle is on; null for a row that is no toggle.
    checked: ?bool = null,
    /// `.domain`: the transport-prefixed host spec `newDurableTab`
    /// takes. Borrowed from the caller's arena.
    host: []const u8 = "",
    editor_cmd: ?ecmd.Command = null,
    file_cmd: ?fcmd.Command = null,
};

/// The moment a catalogue is built for.
pub const Context = struct {
    app: App = .terminal,
    front: Front = .terminal,
    /// What the pane can swap to.
    behind: Fronts = .empty,
    /// The actions with nothing to act on right now.
    cannot: Actions = .empty,
    /// The commands of the file browser in front that can act.
    files: []const FileRow = &.{},
    domains: []const DomainRow = &.{},
};

/// One command of the file browser in front, as it is called right now.
pub const FileRow = struct {
    cmd: fcmd.Command,
    title: [:0]const u8,
    checked: ?bool = null,
};

/// A configured `[domain.<name>]`, flattened by the caller so this
/// module needs no `config.zig` import (and no allocator to resolve
/// `hostSpec`).
pub const DomainRow = struct {
    name: []const u8,
    /// Transport-prefixed, as `Config.Domain.hostSpec` renders it.
    host_spec: []const u8,
    /// Title and subtitle, pre-formatted by the caller because they
    /// need an allocator and this module takes none.
    title: [:0]const u8,
    desc: [:0]const u8,
};

/// The window action that does the same as the file browser's `cmd`: its
/// key works there too, and only one of the two is offered.
pub fn windowAction(app: App, cmd: fcmd.Command) ?Action {
    return switch (cmd) {
        .search => .search_open,
        .show_shell => .toggle_browser_face,
        .split_right => .new_browser_split,
        .close_pane => .close_pane,
        .preferences => .prefs_open,
        // Only the file manager's own windows give their folder tabs
        // the window's tab keys (`winfaces.folderTabAction`).
        .new_tab => if (app == .files) .new_tab else null,
        .close_tab => if (app == .files) .close_tab else null,
        .reopen_tab => if (app == .files) .restore_closed_tab else null,
        else => null,
    };
}

const terminal_front: Fronts = .initOne(.terminal);
const files_front: Fronts = .initOne(.files);
const page_front: Fronts = .initOne(.web);
const editor_front: Fronts = .initOne(.editor);
const panel_front: Fronts = .initOne(.panel);
const text_front: Fronts = .initMany(&.{ .terminal, .web });
const not_files: Fronts = files_front.complement();

const terminal_app: Apps = .initOne(.terminal);
const files_app: Apps = .initOne(.files);
const web_app: Apps = .initOne(.web);
const not_files_app: Apps = files_app.complement();
const not_web_app: Apps = web_app.complement();

/// Every window action worth finding by name. What only makes sense at a
/// pointer (Open Link) or as a key (go to tab 1..9) is left out. The
/// first rows of a group are the ones wanted most, and the very first
/// one of `.front` is harmless: Enter on the bare list runs it.
pub const curated = [_]Row{
    // What is in front: text.
    .{ .group = .front, .icon = "edit-find-symbolic", .title = "Search…", .desc = "Find text in this terminal, also in what has scrolled away.", .action = .search_open, .on = terminal_front },
    .{ .group = .front, .icon = "edit-find-symbolic", .title = "Find in Page…", .desc = "Find text on this page.", .action = .search_open, .on = page_front },
    .{ .group = .front, .icon = "edit-copy-symbolic", .title = "Copy", .desc = "Copy the selected text.", .action = .copy_selection, .on = text_front },
    .{ .group = .front, .icon = "edit-paste-symbolic", .title = "Paste", .desc = "Insert the text you copied.", .action = .paste_clipboard, .on = text_front },
    .{ .group = .front, .icon = "edit-select-all-symbolic", .title = "Select All", .desc = "Select everything in this terminal, also what has scrolled away.", .action = .select_all, .on = terminal_front },
    .{ .group = .front, .icon = "find-location-symbolic", .title = "Keyboard Hints", .desc = "Label the links, paths and codes on screen, and type a label to open or copy one. Tab collects several.", .action = .hints_open, .on = terminal_front },
    .{ .group = .front, .icon = "input-keyboard-symbolic", .title = "Link Hints", .desc = "Label every link and button on this page, and type a label to click it. Shift opens a link in a new tab.", .action = .web_hints, .on = page_front },
    .{ .group = .front, .icon = "edit-select-all-symbolic", .title = "Copy Mode", .desc = "Move and select with the keyboard, with the keys of vi.", .action = .copy_mode, .on = terminal_front },
    .{ .group = .front, .icon = "utilities-terminal-symbolic", .title = "Copy Command Output", .desc = "Copy what the last command printed.", .action = .copy_command_output, .on = terminal_front },
    .{ .group = .front, .icon = "edit-select-all-symbolic", .title = "Select Command Output", .desc = "Select what the last command printed.", .action = .select_command_output, .on = terminal_front },
    .{ .group = .front, .icon = "edit-select-all-symbolic", .title = "Copy Screen", .desc = "Copy what this terminal shows now.", .action = .copy_screen, .on = terminal_front },
    .{ .group = .front, .icon = "document-save-symbolic", .title = "Copy Scrollback", .desc = "Copy everything this terminal remembers, from the oldest line on.", .action = .copy_scrollback, .on = terminal_front },

    // Moving through a terminal.
    .{ .group = .front, .icon = "go-up-symbolic", .title = "Previous Prompt", .desc = "Go back to the command before this one.", .action = .prompt_prev, .on = terminal_front },
    .{ .group = .front, .icon = "go-down-symbolic", .title = "Next Prompt", .desc = "Go to the next command.", .action = .prompt_next, .on = terminal_front },
    .{ .group = .front, .icon = "go-top-symbolic", .title = "Scroll to Top", .desc = "Go to the oldest line this terminal remembers.", .action = .scrollback_top, .on = terminal_front },
    .{ .group = .front, .icon = "go-bottom-symbolic", .title = "Scroll to Bottom", .desc = "Go back to the newest line.", .action = .scrollback_bottom, .on = terminal_front },
    .{ .group = .front, .icon = "go-up-symbolic", .title = "Page Up", .desc = "Scroll back one screen.", .action = .scrollback_page_up, .on = terminal_front },
    .{ .group = .front, .icon = "go-down-symbolic", .title = "Page Down", .desc = "Scroll forward one screen.", .action = .scrollback_page_down, .on = terminal_front },
    .{ .group = .front, .icon = "view-list-symbolic", .title = "Show Scrollback in Pager", .desc = "Read everything this terminal remembers in a new tab, with less or your own $PAGER.", .action = .show_scrollback, .on = terminal_front },
    .{ .group = .front, .icon = "edit-clear-all-symbolic", .title = "Clear Scrollback", .desc = "Forget what has scrolled away. What is on screen stays.", .action = .clear_scrollback, .on = terminal_front },
    .{ .group = .front, .icon = "edit-clear-all-symbolic", .title = "Clear Screen and Scrollback", .desc = "Forget what this terminal shows and all that has scrolled away.", .action = .clear_and_scrollback, .on = terminal_front },

    // A web page.
    .{ .group = .front, .icon = "sketerm-reader-symbolic", .title = "Reader View", .desc = "Show only the article of this page, or go back to the page.", .action = .web_reader, .on = page_front },
    .{ .group = .front, .icon = "zoom-in-symbolic", .title = "Zoom In", .desc = "Show this page larger.", .action = .font_inc, .on = page_front },
    .{ .group = .front, .icon = "zoom-out-symbolic", .title = "Zoom Out", .desc = "Show this page smaller.", .action = .font_dec, .on = page_front },
    .{ .group = .front, .icon = "zoom-original-symbolic", .title = "Reset Zoom", .desc = "Show this page at its normal size.", .action = .font_reset, .on = page_front },
    .{ .group = .front, .icon = "document-print-symbolic", .title = "Print…", .desc = "Print this page on paper.", .action = .web_print, .on = page_front },
    .{ .group = .front, .icon = "document-save-as-symbolic", .title = "Print to PDF…", .desc = "Save this page as a PDF file.", .action = .web_print_pdf, .on = page_front },
    .{ .group = .front, .icon = "dialog-password-symbolic", .title = "Fill Password", .desc = "Type the login or the one-time code that KeePassXC or your keyring has for this site.", .action = .web_fill_password, .on = page_front },
    .{ .group = .front, .icon = "channel-secure-symbolic", .title = "Site Information", .desc = "See what this site may do and what it has stored, and undo it.", .action = .web_site_info, .on = page_front },
    .{ .group = .front, .icon = "sketerm-route-via-symbolic", .title = "Route…", .desc = "Choose how this tab reaches the internet: directly, through Tor or through one of your servers.", .action = .web_route_menu, .on = page_front },
    .{ .group = .front, .icon = "sketerm-route-tor-symbolic", .title = "Route Through Tor", .desc = "Load this page again through Tor, and keep this tab on it.", .action = .web_route_tor, .on = page_front },
    .{ .group = .front, .icon = "sketerm-route-direct-symbolic", .title = "Route Directly", .desc = "Load this page again over this computer's own connection.", .action = .web_route_direct, .on = page_front },
    .{ .group = .front, .icon = "applications-engineering-symbolic", .title = "Open DevTools", .desc = "Look inside this page with the browser engine's developer tools.", .action = .web_devtools, .on = page_front },

    // The rest of what a terminal pane can do.
    .{ .group = .front, .icon = "zoom-in-symbolic", .title = "Increase Font Size", .desc = "Make the text in this pane larger.", .action = .font_inc, .on = terminal_front.unionWith(editor_front) },
    .{ .group = .front, .icon = "zoom-out-symbolic", .title = "Decrease Font Size", .desc = "Make the text in this pane smaller.", .action = .font_dec, .on = terminal_front.unionWith(editor_front) },
    .{ .group = .front, .icon = "zoom-original-symbolic", .title = "Reset Font Size", .desc = "Go back to the font size from Preferences.", .action = .font_reset, .on = terminal_front.unionWith(editor_front) },
    .{ .group = .front, .icon = "folder-open-symbolic", .title = "Browse Files Here", .desc = "Show this terminal's folder as a file browser in this pane.", .action = .files_browse_here, .on = terminal_front },
    .{ .group = .front, .icon = "system-file-manager-symbolic", .title = "Open in Sketerm Files", .desc = "Open this terminal's folder in the file manager: as a tab of its open window, or in a new one when there is none.", .action = .files_open_app, .on = terminal_front },
    .{ .group = .front, .icon = "window-new-symbolic", .title = "Open in New Sketerm Files Window", .desc = "Open this terminal's folder in a file manager window of its own.", .action = .files_open_window, .on = terminal_front },
    .{ .group = .front, .icon = "document-send-symbolic", .title = "Upload File…", .desc = "Send a file to the computer this terminal runs on.", .action = .upload_file, .on = terminal_front },
    .{ .group = .front, .icon = "folder-download-symbolic", .title = "Download File…", .desc = "Fetch a file from the computer this terminal runs on.", .action = .download_file, .on = terminal_front },
    .{ .group = .front, .icon = "camera-photo-symbolic", .title = "Screenshot Pane…", .desc = "Save what this terminal shows as a picture.", .action = .screenshot_pane, .on = terminal_front },
    .{ .group = .front, .icon = "document-edit-symbolic", .title = "Set Subject…", .desc = "Say what the assistant in this pane works on, for its tab and for other assistants.", .action = .set_peer_subject, .on = terminal_front },
    .{ .group = .front, .icon = "input-keyboard-symbolic", .title = "Broadcast Mode", .desc = "Type in several panes at once. Goes from off to this pane's group, to all panes, and back to off.", .action = .broadcast_cycle, .on = terminal_front },
    .{ .group = .front, .icon = "preferences-other-symbolic", .title = "Apply Profile to Pane…", .desc = "Give this pane the font, colours and history length of another profile.", .action = .apply_profile, .on = terminal_front },
    .{ .group = .front, .icon = "sketerm-rendering-symbolic", .title = "Pane Shader…", .desc = "Pick a shader file to draw over this pane.", .action = .shader_pick, .on = terminal_front },
    .{ .group = .front, .icon = "sketerm-starred-symbolic", .title = "Shader Preset…", .desc = "Use or delete a shader you saved with its settings.", .action = .shader_preset_pick, .on = terminal_front },
    .{ .group = .front, .icon = "preferences-other-symbolic", .title = "Configure Shader…", .desc = "Change the settings of this pane's shader.", .action = .configure_shader, .on = terminal_front },
    .{ .group = .front, .icon = "edit-clear-symbolic", .title = "Clear Pane Shader", .desc = "Draw this pane without a shader.", .action = .shader_clear, .on = terminal_front },
    .{ .group = .front, .icon = "open-menu-symbolic", .title = "Context Menu", .desc = "Open this pane's menu at the text cursor.", .action = .context_menu, .on = terminal_front },
    .{ .group = .front, .icon = "view-refresh-symbolic", .title = "Reset Terminal", .desc = "Clear this terminal's screen and put its colours and cursor back to normal.", .action = .reset_terminal, .on = terminal_front },

    // Swapping what the pane shows. A file browser's own Show Shell is
    // one of its commands.
    .{ .group = .front, .icon = "sketerm-terminal-symbolic", .title = "Show Shell", .desc = "Show the shell of this pane. The page stays open behind it.", .action = .toggle_web_face, .on = page_front, .behind = .terminal },
    .{ .group = .front, .icon = "sketerm-terminal-symbolic", .title = "Show Shell", .desc = "Show the shell of this pane. The editor stays open behind it.", .action = .toggle_editor_face, .on = editor_front, .behind = .terminal },
    .{ .group = .front, .icon = "sketerm-terminal-symbolic", .title = "Show Shell", .desc = "Show the shell of this pane. The panel stays open behind it.", .action = .toggle_panel_face, .on = panel_front, .behind = .terminal },
    .{ .group = .front, .icon = "folder-symbolic", .title = "Show File Browser", .desc = "Go back to the file browser of this pane.", .action = .toggle_browser_face, .on = not_files, .behind = .files },
    .{ .group = .front, .icon = "document-edit-symbolic", .title = "Show Editor", .desc = "Go back to the editor of this pane.", .action = .toggle_editor_face, .on = editor_front.complement(), .behind = .editor },
    .{ .group = .front, .icon = "web-browser-symbolic", .title = "Show Web Page", .desc = "Go back to the web page of this pane.", .action = .toggle_web_face, .on = page_front.complement(), .behind = .web },
    .{ .group = .front, .icon = "view-paged-symbolic", .title = "Show Panel", .desc = "Go back to the panel of this pane.", .action = .toggle_panel_face, .on = panel_front.complement(), .behind = .panel },
    .{ .group = .front, .icon = "window-close-symbolic", .title = "Close Panel", .desc = "Take this panel away. A shell that was behind it comes back.", .action = .panel_close, .on = panel_front },

    // Tabs. Over a file browser "tab" is a folder, so the window's own
    // tabs say what they are.
    .{ .group = .tabs, .icon = "tab-new-symbolic", .title = "New Tab", .desc = "Open another tab in this window.", .action = .new_tab, .on = not_files },
    .{ .group = .tabs, .icon = "tab-new-symbolic", .title = "New Terminal Tab", .desc = "Open a terminal in a new tab.", .action = .new_tab, .on = files_front, .in = terminal_app },
    .{ .group = .tabs, .icon = "tab-new-symbolic", .title = "New Tab as Profile…", .desc = "Pick a profile, and open a terminal tab with its font, colours and shell.", .action = .new_tab_as_profile, .in = terminal_app },
    .{ .group = .tabs, .icon = "folder-symbolic", .title = "New File Browser Tab", .desc = "Browse files in a new tab.", .action = .new_browser_tab, .in = terminal_app },
    .{ .group = .tabs, .icon = "document-edit-symbolic", .title = "New Editor Tab", .desc = "Edit text in a new tab.", .action = .new_editor_tab, .in = terminal_app },
    .{ .group = .tabs, .icon = "edit-copy-symbolic", .title = "Duplicate Tab", .desc = "Open another terminal tab in the same folder, with the same profile.", .action = .duplicate_tab, .on = terminal_front, .in = terminal_app },
    .{ .group = .tabs, .icon = "edit-copy-symbolic", .title = "Duplicate Tab", .desc = "Open another tab on this folder, with the same view and history.", .action = .duplicate_tab, .on = files_front, .in = files_app },
    .{ .group = .tabs, .icon = "document-edit-symbolic", .title = "Rename Tab…", .desc = "Give this tab a name of its own.", .action = .rename_tab, .in = terminal_app },
    .{ .group = .tabs, .icon = "color-select-symbolic", .title = "Set Tab Colour…", .desc = "Mark this tab with a colour.", .action = .color_tab, .in = terminal_app },
    .{ .group = .tabs, .icon = "view-pin-symbolic", .title = "Pin / Unpin Tab", .desc = "Keep this tab at the start of the row, or let it go.", .action = .toggle_pin_tab, .in = terminal_app },
    .{ .group = .tabs, .icon = "window-new-symbolic", .title = "Move Tab to New Window", .desc = "Give this tab a window of its own.", .action = .detach_tab, .on = not_files, .in = not_files_app },
    .{ .group = .tabs, .icon = "window-new-symbolic", .title = "Move Window Tab to New Window", .desc = "Give this window's tab, with everything in it, a window of its own.", .action = .detach_tab, .on = files_front, .in = not_files_app },
    .{ .group = .tabs, .icon = "window-close-symbolic", .title = "Close Tab", .desc = "Close this tab.", .action = .close_tab, .on = not_files },
    .{ .group = .tabs, .icon = "window-close-symbolic", .title = "Close Window Tab", .desc = "Close this window's tab with everything in it.", .action = .close_tab, .on = files_front, .in = not_files_app },
    .{ .group = .tabs, .icon = "edit-undo-symbolic", .title = "Restore Closed Tab", .desc = "Bring back the tab you closed last.", .action = .restore_closed_tab, .on = not_files, .in = not_web_app },
    .{ .group = .tabs, .icon = "edit-undo-symbolic", .title = "Reopen Closed Tab", .desc = "Bring back the page or the window you closed last.", .action = .restore_closed_tab, .on = page_front, .in = web_app },
    .{ .group = .tabs, .icon = "edit-undo-symbolic", .title = "Restore Closed Window Tab", .desc = "Bring back the window tab you closed last.", .action = .restore_closed_tab, .on = files_front, .in = terminal_app },
    .{ .group = .tabs, .icon = "go-next-symbolic", .title = "Next Tab", .desc = "Go to the next tab.", .action = .next_tab },
    .{ .group = .tabs, .icon = "go-previous-symbolic", .title = "Previous Tab", .desc = "Go to the previous tab.", .action = .prev_tab },
    .{ .group = .tabs, .icon = "go-next-symbolic", .title = "Next Tab (Tree Order)", .desc = "Go to the next tab in the tree at the side, past what is folded.", .action = .tab_tree_next, .in = not_files_app },
    .{ .group = .tabs, .icon = "go-previous-symbolic", .title = "Previous Tab (Tree Order)", .desc = "Go to the previous tab in the tree at the side, past what is folded.", .action = .tab_tree_prev, .in = not_files_app },
    .{ .group = .tabs, .icon = "sidebar-show-symbolic", .title = "Toggle Tab Tree Sidebar", .desc = "Show or hide the tabs as a tree at the side.", .action = .toggle_tab_sidebar, .in = not_files_app },
    .{ .group = .tabs, .icon = "pan-end-symbolic", .title = "Collapse Tab Subtree", .desc = "Fold the tabs that were opened from this one.", .action = .tab_collapse, .in = not_files_app },
    .{ .group = .tabs, .icon = "pan-down-symbolic", .title = "Expand Tab Subtree", .desc = "Unfold the tabs that were opened from this one.", .action = .tab_expand, .in = not_files_app },
    .{ .group = .tabs, .icon = "view-grid-symbolic", .title = "Toggle Tab Bar", .desc = "Show or hide the row of tabs.", .action = .toggle_tab_bar, .in = not_files_app },

    // Panes
    .{ .group = .panes, .icon = "sketerm-split-left-right-symbolic", .title = "Split Left / Right", .desc = "Put a terminal beside this pane.", .action = .split_h, .on = not_files, .in = terminal_app },
    .{ .group = .panes, .icon = "sketerm-split-top-bottom-symbolic", .title = "Split Top / Bottom", .desc = "Put a terminal below this pane.", .action = .split_v, .on = not_files, .in = terminal_app },
    .{ .group = .panes, .icon = "sketerm-split-left-right-symbolic", .title = "Split Left / Right (Terminal)", .desc = "Put a terminal beside this file browser.", .action = .split_h, .on = files_front, .in = terminal_app },
    .{ .group = .panes, .icon = "sketerm-split-top-bottom-symbolic", .title = "Split Top / Bottom (Terminal)", .desc = "Put a terminal below this file browser.", .action = .split_v, .on = files_front, .in = terminal_app },
    .{ .group = .panes, .icon = "folder-symbolic", .title = "New File Browser Pane (Split)", .desc = "Put a file browser beside this pane.", .action = .new_browser_split, .on = not_files, .in = terminal_app },
    .{ .group = .panes, .icon = "document-edit-symbolic", .title = "New Editor Pane (Split)", .desc = "Put a text editor beside this pane.", .action = .new_editor_split, .in = terminal_app },
    .{ .group = .panes, .icon = "go-next-symbolic", .title = "Next Pane", .desc = "Go to the next pane of this tab.", .action = .pane_next },
    .{ .group = .panes, .icon = "go-previous-symbolic", .title = "Previous Pane", .desc = "Go to the previous pane of this tab.", .action = .pane_prev },
    .{ .group = .panes, .icon = "view-fullscreen-symbolic", .title = "Zoom Pane", .desc = "Let this pane fill the tab, or put the other panes back.", .action = .zoom_pane },
    .{ .group = .panes, .icon = "document-edit-symbolic", .title = "Set Pane Title…", .desc = "Give this pane a name of its own.", .action = .set_pane_title, .in = terminal_app },
    .{ .group = .panes, .icon = "view-paged-symbolic", .title = "Open Saved Panel…", .desc = "Open a panel that was saved for this session.", .action = .panel_open, .in = terminal_app },
    .{ .group = .panes, .icon = "window-new-symbolic", .title = "Open Saved Panel in Window…", .desc = "Open a saved panel in a window of its own.", .action = .panel_open_window, .in = terminal_app },
    .{ .group = .panes, .icon = "window-close-symbolic", .title = "Close Panel", .desc = "Take the panel in this tab away. A shell that was behind it comes back.", .action = .panel_close, .on = panel_front.complement() },
    .{ .group = .panes, .icon = "window-close-symbolic", .title = "Close Pane", .desc = "Close this pane, and its tab when it is the only one.", .action = .close_pane },

    // Sessions. The configured `[domain.<name>]` hosts follow.
    .{ .group = .sessions, .icon = "network-workgroup-symbolic", .title = "Computers and Sessions…", .desc = "Every computer you work on, how busy it is and what runs there. Go to a session, start one again or end it.", .also = "session overview, hosts, servers, machines", .action = .app_windows, .in = terminal_app },
    .{ .group = .sessions, .icon = "network-server-symbolic", .title = "New Durable Tab", .desc = "Open a terminal tab that goes on running when sketerm is closed.", .action = .new_durable_tab, .in = terminal_app },
    .{ .group = .sessions, .icon = "system-search-symbolic", .title = "Search All Sessions…", .desc = "Find text in every session on this computer.", .action = .cross_search, .in = terminal_app },
    .{ .group = .sessions, .icon = "view-restore-symbolic", .title = "Attach All Sessions", .desc = "Open a tab for every session that has none here.", .action = .attach_all, .in = terminal_app },
    .{ .group = .sessions, .icon = "application-x-executable-symbolic", .title = "Launch App…", .desc = "Start an application on the computer this pane is on, and show its window here.", .action = .launch_app, .in = terminal_app },
    .{ .group = .sessions, .icon = "media-record-symbolic", .title = "Record Session (asciicast)…", .desc = "Record this terminal to a file that can be played back.", .action = .record_session, .on = terminal_front },
    .{ .group = .sessions, .icon = "media-playback-stop-symbolic", .title = "Stop Session Recording", .desc = "Stop recording this terminal and keep the file.", .action = .record_session_stop, .on = terminal_front },
    .{ .group = .sessions, .icon = "network-offline-symbolic", .title = "Detach Session", .desc = "Let this session go on without this pane, which gets a new shell.", .action = .mux_detach, .on = terminal_front, .in = terminal_app },
    .{ .group = .sessions, .icon = "document-edit-symbolic", .title = "Rename Session…", .desc = "Give this session another name.", .action = .mux_rename, .on = terminal_front, .in = terminal_app },
    .{ .group = .sessions, .icon = "document-properties-symbolic", .title = "Names and Subject…", .desc = "See and change what this session is called, its pane's title and what its assistant works on.", .also = "alias, note, rename, title", .action = .session_names, .on = terminal_front, .in = terminal_app },
    .{ .group = .sessions, .icon = "process-stop-symbolic", .title = "Kill Session", .desc = "End this session and everything that runs in it.", .action = .mux_kill, .on = terminal_front, .in = terminal_app },

    // Web. In a browser window New Tab opens a page already.
    .{ .group = .web, .icon = "web-browser-symbolic", .title = "New Web Tab", .desc = "Open a web page in a new tab.", .action = .new_web_tab, .in = terminal_app },
    .{ .group = .web, .icon = "web-browser-symbolic", .title = "New Web Tab", .desc = "Open a web page in a new tab.", .action = .new_web_tab, .on = files_front, .in = web_app },
    .{ .group = .web, .icon = "web-browser-symbolic", .title = "New Web Pane (Split)", .desc = "Put a web page beside this pane.", .action = .new_web_split, .in = not_files_app },
    .{ .group = .web, .icon = "view-private-symbolic", .title = "New Incognito Web Tab", .desc = "Browse without history. Cookies and stored data go when the tab closes.", .action = .new_incognito_web_tab, .in = not_files_app },
    .{ .group = .web, .icon = "sketerm-route-tor-symbolic", .title = "New Tor Web Tab", .desc = "Browse through Tor in a new tab.", .action = .new_tor_web_tab, .in = not_files_app },
    .{ .group = .web, .icon = "document-open-recent-symbolic", .title = "History (Web)…", .desc = "Search the pages you visited, and open or forget them.", .action = .web_history, .in = not_files_app },
    .{ .group = .web, .icon = "sketerm-starred-symbolic", .title = "Bookmarks (Web)…", .desc = "Open, rename and sort your web bookmarks.", .action = .web_bookmarks, .in = not_files_app },
    .{ .group = .web, .icon = "application-x-addon-symbolic", .title = "Extensions (Web)…", .desc = "Install, switch off or remove browser extensions.", .action = .web_extensions, .in = not_files_app },
    .{ .group = .web, .icon = "text-x-script-symbolic", .title = "Userscripts (Web)…", .desc = "Add, switch off or remove scripts that change web pages.", .action = .web_userscripts, .in = not_files_app },
    .{ .group = .web, .icon = "security-high-symbolic", .title = "Filter Lists (Web)…", .desc = "Choose the lists that block ads, and add your own.", .action = .web_filter_lists, .in = not_files_app },
    .{ .group = .web, .icon = "web-browser-symbolic", .title = "Discard Background Web Tabs", .desc = "Free the memory of the web pages that are not on screen. They load again when you look at them.", .action = .web_discard_background, .in = not_files_app },
    .{ .group = .web, .icon = "input-mouse-symbolic", .title = "Record Motion Pack…", .desc = "Record how you move the mouse, type and scroll, for an assistant's browser to imitate.", .action = .motion_trainer, .in = not_files_app },

    // Layouts
    .{ .group = .layouts, .icon = "document-save-symbolic", .title = "Save Layout", .desc = "Save the tabs and panes now, for the next start with --restore.", .action = .save_layout, .in = terminal_app },
    .{ .group = .layouts, .icon = "document-save-as-symbolic", .title = "Save Layout As…", .desc = "Save the tabs and panes of this window in a file.", .action = .save_layout_as, .in = terminal_app },
    .{ .group = .layouts, .icon = "sketerm-starred-symbolic", .title = "Save Default Layout", .desc = "Start with these tabs and panes from now on.", .action = .save_default_layout, .in = terminal_app },
    .{ .group = .layouts, .icon = "document-open-symbolic", .title = "Load Layout…", .desc = "Open the tabs of a saved layout in a new window.", .action = .load_layout, .in = terminal_app },

    // Sketerm
    .{ .group = .sketerm, .icon = "preferences-system-symbolic", .title = "Preferences…", .desc = "Settings for how sketerm looks and works.", .action = .prefs_open },
    .{ .group = .sketerm, .icon = "view-refresh-symbolic", .title = "Reload Config", .desc = "Read the configuration file again.", .action = .reload_config },
    .{ .group = .sketerm, .icon = "system-reboot-symbolic", .title = "Restart Sketerm", .also = "update upgrade new version", .desc = "Start it anew, after an update for instance. Windows, tabs and running shells come back.", .action = .restart, .in = terminal_app },
    .{ .group = .sketerm, .icon = "system-reboot-symbolic", .title = "Restart Sketerm Files", .also = "update upgrade new version", .desc = "Start the file manager anew, after an update for instance. Its windows and folders come back.", .action = .restart, .in = files_app },
    .{ .group = .sketerm, .icon = "system-reboot-symbolic", .title = "Restart Sketerm Web", .also = "update upgrade new version", .desc = "Start the browser anew, after an update for instance. Its windows and pages come back.", .action = .restart, .in = web_app },
    .{ .group = .sketerm, .icon = "help-about-symbolic", .title = "Welcome Tour…", .desc = "See once more what sketerm can do.", .action = .welcome_open },
};

/// The editor commands wanted most, listed before the others; the first
/// one changes nothing in the text.
const editor_first = [_]ecmd.Command{
    .find, .quick_open, .replace, .goto_line, .undo, .redo, .cut, .copy, .paste, .select_all, .save, .save_as, .open_file,
};

/// Every row for `ctx`, group by group. `out` is cleared first.
pub fn build(gpa: std.mem.Allocator, ctx: Context, out: *std.ArrayList(Row)) error{OutOfMemory}!void {
    out.clearRetainingCapacity();
    var left_out = ctx.cannot;
    if (ctx.front == .files) {
        for (ctx.files) |f| if (windowAction(ctx.app, f.cmd)) |same| left_out.insert(same);
    }
    for (std.enums.values(Group)) |group| {
        if (group == .front) switch (ctx.front) {
            .files => for (ctx.files) |f| try out.append(gpa, .{
                .group = .front,
                .icon = fcmd.icon(f.cmd),
                .title = f.title,
                .desc = fcmd.describe(f.cmd),
                .kind = .file,
                .file_cmd = f.cmd,
                .checked = f.checked,
            }),
            .editor => {
                for (editor_first) |cmd| try out.append(gpa, editorRow(cmd));
                for (std.enums.values(ecmd.Command)) |cmd| {
                    if (ecmd.needsOwnWindow(cmd)) continue;
                    if (std.mem.indexOfScalar(ecmd.Command, &editor_first, cmd) == null) try out.append(gpa, editorRow(cmd));
                }
            },
            .terminal, .web, .panel => {},
        };
        for (&curated) |*row| {
            if (row.group != group or left_out.contains(row.action)) continue;
            if (!row.on.contains(ctx.front) or !row.in.contains(ctx.app)) continue;
            if (row.behind) |face| if (!ctx.behind.contains(face)) continue;
            try out.append(gpa, row.*);
        }
        if (group == .sessions) for (ctx.domains) |dom| try out.append(gpa, .{
            .group = .sessions,
            .icon = "network-server-symbolic",
            .title = dom.title,
            .desc = dom.desc,
            .kind = .domain,
            .action = .new_durable_tab,
            .host = dom.host_spec,
        });
    }
}

fn editorRow(cmd: ecmd.Command) Row {
    return .{
        .group = .front,
        .icon = "document-edit-symbolic",
        .title = ecmd.label(cmd),
        .desc = ecmd.describe(cmd),
        .kind = .editor,
        .editor_cmd = cmd,
    };
}

// ── recency ──────────────────────────────────────────────────────

/// A row's identity ACROSS palette openings: what it does, because where
/// it sits changes with what is in front.
pub const Key = struct {
    kind: Kind,
    id: u32,

    pub fn eql(a: Key, b: Key) bool {
        return a.kind == b.kind and a.id == b.id;
    }
};

pub fn keyOf(row: Row) Key {
    return .{
        .kind = row.kind,
        .id = switch (row.kind) {
            .action => @intFromEnum(row.action),
            .editor => if (row.editor_cmd) |cmd| @intFromEnum(cmd) else 0,
            .file => if (row.file_cmd) |cmd| @intFromEnum(cmd) else 0,
            // Domains have no enum to key on; the host spec is what makes
            // one distinct from another.
            .domain => std.hash.Crc32.hash(row.host),
        },
    };
}

/// How many commands are remembered: more than are shown, since most of
/// them may belong to another kind of pane.
pub const mru_cap = 16;
/// How many the bare list starts with.
pub const recent_max = 4;

/// The commands run last, by every surface that offers them. "Recently
/// used" is a property of the user, not of one window.
///
/// Main-loop state, mutated only from the GTK thread. Tests construct
/// their own `Mru` rather than touching this.
pub var recent: Mru = .{};

/// Remember `row` as run, unless it ends or throws away something: the
/// next Enter on the bare list runs what is on top.
pub fn used(row: Row) void {
    if (!loses(row)) recent.note(keyOf(row));
}

fn loses(row: Row) bool {
    return switch (row.kind) {
        .action => switch (row.action) {
            .close_tab, .close_pane, .panel_close, .mux_kill, .clear_scrollback, .clear_and_scrollback, .shader_clear => true,
            else => false,
        },
        .file => switch (row.file_cmd orelse return false) {
            .trash, .delete, .close_tab, .close_pane, .close_window => true,
            else => false,
        },
        .editor => row.editor_cmd == .close_tab or row.editor_cmd == .close_half,
        .domain => false,
    };
}

/// Most-recently-activated commands, newest first, for one sitting.
pub const Mru = struct {
    keys: [mru_cap]Key = @splat(.{ .kind = .action, .id = 0 }),
    /// Occupied prefix of `keys`.
    n: usize = 0,

    /// Move-to-front. A repeat does not grow the list.
    pub fn note(self: *Mru, key: Key) void {
        var at: usize = self.n;
        for (self.keys[0..self.n], 0..) |k, i| {
            if (k.eql(key)) {
                at = i;
                break;
            }
        }
        if (at == self.n and self.n < mru_cap) self.n += 1;
        // Shift everything above the hit (or the whole list when the
        // key is new and the list is full) down one slot.
        var i: usize = @min(at, self.n - 1);
        while (i > 0) : (i -= 1) self.keys[i] = self.keys[i - 1];
        self.keys[0] = key;
    }

    /// The `recent_max` rows used last, newest first, as indices into
    /// `rows`. What the moment does not offer is passed over.
    pub fn pick(self: *const Mru, rows: []const Row, buf: *[recent_max]usize) []const usize {
        var n: usize = 0;
        for (self.keys[0..self.n]) |key| {
            const at = for (rows, 0..) |row, i| {
                if (keyOf(row).eql(key)) break i;
            } else continue;
            buf[n] = at;
            n += 1;
            if (n == buf.len) break;
        }
        return buf[0..n];
    }
};

// ── the source ───────────────────────────────────────────────────

/// The catalogue wired up as a `suggest.Source`. Embed one in whatever
/// context owns the surface.
///
/// Recency takes no part in the ranking: a command would change places
/// under a query the user has learned to type blind.
pub const Feed = struct {
    rows: []const Row = &.{},

    /// `act` is the consumer's dispatch and `act_ctx` the object it
    /// needs (a Window, say) — the feed itself is only the row store,
    /// which is why `suggest.Source.activate_ctx` exists.
    pub fn source(self: *Feed, act: ?suggest.ActivateFn, act_ctx: ?*anyopaque, weight: f32) suggest.Source {
        return .{
            .ctx = self,
            .query = query,
            .activate = act,
            .activate_ctx = act_ctx,
            .weight = weight,
        };
    }

    fn query(ctx: ?*anyopaque, q: []const u8, gpa: std.mem.Allocator, out: *std.ArrayList(suggest.Candidate)) void {
        const self: *Feed = @ptrCast(@alignCast(ctx.?));
        for (self.rows, 0..) |row, i| {
            const score = @max(suggest.fieldsScore(q, row.title, row.desc), suggest.fieldsScore(q, "", row.also));
            if (score <= 0) continue;
            // A title typed out in full outranks the longer titles it
            // prefixes ("Save" over "Save Layout"), which tie otherwise.
            const whole: f32 = if (q.len > 0 and std.ascii.eqlIgnoreCase(q, row.title)) 0.01 else 0;
            out.append(gpa, .{
                .title = row.title,
                .detail = row.desc,
                .kind = .command,
                .score = score + whole,
                .payload = i,
            }) catch {};
        }
    }
};

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;

const every_file_cmd = blk: {
    var rows: [fcmd.COMMAND_COUNT]FileRow = undefined;
    for (&rows, 0..) |*row, i| {
        const cmd: fcmd.Command = @enumFromInt(i);
        row.* = .{ .cmd = cmd, .title = fcmd.label(cmd) };
    }
    break :blk rows;
};

const a_domain = [_]DomainRow{.{
    .name = "box",
    .host_spec = "ssh:box.example",
    .title = "New Tab on box",
    .desc = "Open a terminal on box.example that goes on running there (ssh).",
}};

/// Every application with everything in front, over every set of things
/// the pane may have behind it.
const Contexts = struct {
    i: usize = 0,

    const apps = std.enums.values(App);
    const fronts = std.enums.values(Front);
    const sets = 1 << fronts.len;

    fn next(self: *Contexts) ?Context {
        if (self.i == apps.len * fronts.len * sets) return null;
        defer self.i += 1;
        const front = fronts[self.i / sets % fronts.len];
        var ctx: Context = .{ .app = apps[self.i / sets / fronts.len], .front = front, .domains = &a_domain };
        for (fronts, 0..) |face, bit| {
            if (face != front and self.i >> @intCast(bit) & 1 == 1) ctx.behind.insert(face);
        }
        if (front == .files) ctx.files = &every_file_cmd;
        return ctx;
    }
};

/// The rows of one moment, for the tests that look at only one.
const Moment = struct {
    rows: std.ArrayList(Row) = .empty,

    fn init(ctx: Context) !Moment {
        var self: Moment = .{};
        errdefer self.deinit();
        try build(t.allocator, ctx, &self.rows);
        return self;
    }

    fn deinit(self: *Moment) void {
        self.rows.deinit(t.allocator);
    }

    fn find(self: *const Moment, title: []const u8) ?Row {
        for (self.rows.items) |row| if (std.mem.eql(u8, row.title, title)) return row;
        return null;
    }

    fn has(self: *const Moment, title: []const u8) bool {
        return self.find(title) != null;
    }

    /// What typing `q` puts first.
    fn best(self: *const Moment, q: []const u8) ![]const u8 {
        var feed: Feed = .{ .rows = self.rows.items };
        const sources = [_]suggest.Source{feed.source(null, null, 1.0)};
        var out: std.ArrayList(suggest.Candidate) = .empty;
        defer out.deinit(t.allocator);
        try suggest.merge(t.allocator, &sources, q, 1, &out);
        return if (out.items.len > 0) out.items[0].title else "";
    }
};

/// Fails when two rows read the same or do the same.
fn expectDistinct(ctx: Context, rows: []const Row) !void {
    for (rows, 0..) |row, i| for (rows[0..i]) |other| {
        errdefer std.debug.print("{s} window, {s} in front: \"{s}\" beside \"{s}\"\n", .{
            @tagName(ctx.app), @tagName(ctx.front), row.title, other.title,
        });
        try t.expect(!std.ascii.eqlIgnoreCase(row.title, other.title));
        try t.expect(!keyOf(row).eql(keyOf(other)));
    };
}

test "no two rows offered together read or do the same" {
    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(t.allocator);
    var some: std.ArrayList(FileRow) = .empty;
    defer some.deinit(t.allocator);
    var it: Contexts = .{};
    while (it.next()) |ctx| {
        try build(t.allocator, ctx, &rows);
        try expectDistinct(ctx, rows.items);
        // A file command that cannot act must not let in a window row
        // that reads like another file command.
        if (ctx.front == .files and ctx.behind.eql(.empty)) for (every_file_cmd) |gone| {
            some.clearRetainingCapacity();
            for (every_file_cmd) |f| if (f.cmd != gone.cmd) try some.append(t.allocator, f);
            var without = ctx;
            without.files = some.items;
            try build(t.allocator, without, &rows);
            try expectDistinct(without, rows.items);
        };
    }
}

test "every row says what it does, and is offered somewhere" {
    var seen: [curated.len]bool = @splat(false);
    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(t.allocator);
    var it: Contexts = .{};
    while (it.next()) |ctx| {
        try build(t.allocator, ctx, &rows);
        for (&curated, &seen) |*row, *offered| {
            // The same text may stand in the catalogue twice, for two places.
            for (rows.items) |r| offered.* = offered.* or
                (r.title.ptr == row.title.ptr and r.desc.ptr == row.desc.ptr and r.on.eql(row.on) and r.in.eql(row.in));
        }
    }
    for (&curated, seen) |*row, offered| {
        errdefer std.debug.print("the row \"{s}\" ({s})\n", .{ row.title, @tagName(row.action) });
        try t.expect(offered);
        try t.expect(row.icon.len > 0 and row.title.len > 0);
        try t.expect(std.mem.endsWith(u8, row.desc, "."));
        // "(Web)" tells a browser row from the others, and over a web
        // page there are no others.
        if (row.on.eql(page_front)) try t.expect(std.mem.indexOf(u8, row.title, "(Web") == null);
    }
}

test "every window action has a row, or is only of use at a pointer or as a key" {
    var without: Actions = .initMany(&.{ .open_link, .copy_link, .interrupt_or_copy, .command_palette });
    for (std.enums.values(Action)) |action| {
        if (std.mem.startsWith(u8, @tagName(action), "goto_tab_")) without.insert(action);
    }
    for (std.enums.values(Action)) |action| {
        errdefer std.debug.print("the action {s}\n", .{@tagName(action)});
        const listed = for (&curated) |*row| {
            if (row.action == action) break true;
        } else false;
        try t.expect(listed != without.contains(action));
    }
}

test "a catalogue starts with what is in front and lists every group once" {
    const firsts = std.EnumArray(Front, []const u8).init(.{
        .terminal = "Search…",
        .files = "Create New Folder…",
        .web = "Find in Page…",
        .editor = "Find…",
        .panel = "Close Panel",
    });
    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(t.allocator);
    var it: Contexts = .{};
    while (it.next()) |ctx| {
        try build(t.allocator, ctx, &rows);
        try t.expectEqual(Group.front, rows.items[0].group);
        if (ctx.behind.eql(.empty)) try t.expectEqualStrings(firsts.get(ctx.front), rows.items[0].title);
        for (rows.items[1..], rows.items[0 .. rows.items.len - 1]) |row, before|
            try t.expect(@intFromEnum(row.group) >= @intFromEnum(before.group));
    }
}

test "a pane is offered what it shows, and nothing about the rest" {
    var shell = try Moment.init(.{});
    defer shell.deinit();
    for ([_][]const u8{ "Copy", "Paste", "Copy Mode", "Reset Terminal", "New Tab", "Split Left / Right", "New Durable Tab", "History (Web)…", "Save Layout" }) |title|
        try t.expect(shell.has(title));
    for ([_][]const u8{ "Link Hints", "Reader View", "Open DevTools", "Zoom In", "Find…", "Create New Folder…", "New Terminal Tab" }) |title|
        try t.expect(!shell.has(title));

    var page = try Moment.init(.{ .app = .web, .front = .web });
    defer page.deinit();
    for ([_][]const u8{ "Copy", "Find in Page…", "Zoom In", "Link Hints", "New Tab", "New Incognito Web Tab", "Preferences…" }) |title|
        try t.expect(page.has(title));
    // A browser window has no sessions, layouts or terminals of its own,
    // and its New Tab is a web tab.
    for ([_][]const u8{ "Search…", "Copy Mode", "Reset Terminal", "New Web Tab", "New Durable Tab", "Save Layout", "Split Left / Right", "Restore Closed Tab" }) |title|
        try t.expect(!page.has(title));
    for (page.rows.items) |row| try t.expect(row.group != .sessions and row.group != .layouts);

    var editor = try Moment.init(.{ .front = .editor });
    defer editor.deinit();
    try t.expectEqual(Kind.editor, editor.find("Copy").?.kind);
    try t.expect(editor.has("Indent Using Tabs") and editor.has("Increase Font Size"));
    try t.expect(!editor.has("Copy Mode") and !editor.has("Copy Screen"));
    // A pane has no halves to go to.
    try t.expect(!editor.has("Go to Other Half"));
    var editor_rows: usize = 0;
    for (editor.rows.items) |row| editor_rows += @intFromBool(row.kind == .editor);
    var own: usize = 0;
    for (std.enums.values(ecmd.Command)) |cmd| own += @intFromBool(ecmd.needsOwnWindow(cmd));
    try t.expectEqual(ecmd.COMMAND_COUNT, editor_rows + own);
}

test "over a file browser its own commands stand in for the window's" {
    var manager = try Moment.init(.{ .app = .files, .front = .files, .files = &every_file_cmd });
    defer manager.deinit();
    for ([_][]const u8{ "New Tab", "Close Tab", "Close Pane", "Preferences…", "Split Left / Right", "Show Shell", "Create New Folder…" }) |title|
        try t.expectEqual(Kind.file, manager.find(title).?.kind);
    for ([_][]const u8{ "Restore Closed Tab", "Close Window Tab", "New Web Tab", "New Durable Tab", "Copy Screen", "Bookmarks (Web)…" }) |title|
        try t.expect(!manager.has(title));
    try t.expect(manager.has("Next Tab") and manager.has("Zoom Pane") and manager.has("Reload Config"));

    // In a terminal window the folder tabs and the window's tabs are two
    // things, and so are a second folder and a terminal beside this one.
    var pane = try Moment.init(.{ .front = .files, .files = &every_file_cmd });
    defer pane.deinit();
    try t.expectEqual(Kind.file, pane.find("New Tab").?.kind);
    try t.expectEqual(Action.new_tab, pane.find("New Terminal Tab").?.action);
    try t.expectEqual(Action.close_tab, pane.find("Close Window Tab").?.action);
    try t.expectEqual(Kind.file, pane.find("Move Tab to New Window").?.kind);
    try t.expectEqual(Action.detach_tab, pane.find("Move Window Tab to New Window").?.action);
    try t.expectEqual(Action.split_h, pane.find("Split Left / Right (Terminal)").?.action);
    try t.expectEqual(Kind.file, pane.find("Split Left / Right").?.kind);
    try t.expect(!pane.has("New File Browser Pane (Split)"));

    // Without the file command, the window's own is there to do it.
    var bare = try Moment.init(.{ .front = .files });
    defer bare.deinit();
    try t.expectEqual(Kind.action, bare.find("Close Pane").?.kind);
}

test "a swap says where it goes, and is offered when that is there" {
    var alone = try Moment.init(.{ .front = .web });
    defer alone.deinit();
    for ([_][]const u8{ "Show Shell", "Show File Browser", "Show Editor", "Show Web Page", "Show Panel" }) |title|
        try t.expect(!alone.has(title));

    var page = try Moment.init(.{ .front = .web, .behind = .initMany(&.{ .terminal, .files }) });
    defer page.deinit();
    try t.expectEqual(Action.toggle_web_face, page.find("Show Shell").?.action);
    try t.expectEqual(Action.toggle_browser_face, page.find("Show File Browser").?.action);
    try t.expect(!page.has("Show Web Page") and !page.has("Show Editor"));

    var shell = try Moment.init(.{ .behind = .initOne(.web) });
    defer shell.deinit();
    try t.expectEqual(Action.toggle_web_face, shell.find("Show Web Page").?.action);
    try t.expect(!shell.has("Show Shell"));
}

test "what cannot act is left out" {
    var some = try Moment.init(.{ .cannot = .initMany(&.{ .copy_selection, .mux_kill, .zoom_pane }) });
    defer some.deinit();
    try t.expect(!some.has("Copy") and !some.has("Kill Session") and !some.has("Zoom Pane"));
    try t.expect(some.has("Paste") and some.has("Rename Session…") and some.has("Next Pane"));
}

test "a configured domain is a session row of its own" {
    var with = try Moment.init(.{ .domains = &a_domain });
    defer with.deinit();
    const row = with.find("New Tab on box").?;
    try t.expectEqual(Kind.domain, row.kind);
    try t.expectEqual(Group.sessions, row.group);
    try t.expectEqualStrings("ssh:box.example", row.host);
}

test "typing finds the command that is meant" {
    var shell = try Moment.init(.{});
    defer shell.deinit();
    // Not Keyboard Hints, which comes first and mentions Tab.
    try t.expect(suggest.fieldsScore("tab", "Keyboard Hints", shell.find("Keyboard Hints").?.desc) > 0);
    try t.expectEqualStrings("New Tab", try shell.best("tab"));
    try t.expectEqualStrings("Filter Lists (Web)…", try shell.best("filter lists"));
    try t.expectEqualStrings("Record Motion Pack…", try shell.best("record motion"));
    try t.expectEqualStrings("Preferences…", try shell.best("settings"));
    for ([_][]const u8{ "session", "sessions", "session overview", "computer", "machine", "machines", "host", "hosts", "servers" }) |q|
        try t.expectEqualStrings("Computers and Sessions…", try shell.best(q));

    var page = try Moment.init(.{ .app = .web, .front = .web });
    defer page.deinit();
    try t.expectEqualStrings("New Tab", try page.best("tab"));

    var folder = try Moment.init(.{ .app = .files, .front = .files, .files = &every_file_cmd });
    defer folder.deinit();
    try t.expectEqualStrings("Create New Folder…", try folder.best("folder"));
    try t.expectEqualStrings("Rename…", try folder.best("rename"));
    try t.expectEqualStrings("New Tab", try folder.best("tab"));
}

test "every command comes first when its own name is typed" {
    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(t.allocator);
    var it: Contexts = .{};
    while (it.next()) |ctx| {
        // Swaps are the only rows that depend on what is behind.
        if (!ctx.behind.eql(.empty) and !ctx.behind.eql(Fronts.initOne(ctx.front).complement())) continue;
        try build(t.allocator, ctx, &rows);
        const moment: Moment = .{ .rows = rows };
        for (rows.items) |row| try t.expectEqualStrings(row.title, try moment.best(row.title));
    }
}

test "Mru moves a repeat to the front and forgets past the cap" {
    var mru = Mru{};
    const a = Key{ .kind = .action, .id = 1 };
    const b = Key{ .kind = .action, .id = 2 };
    mru.note(a);
    mru.note(b);
    try t.expect(mru.keys[0].eql(b) and mru.keys[1].eql(a));

    // A repeat re-fronts without growing the list.
    mru.note(a);
    try t.expect(mru.keys[0].eql(a) and mru.keys[1].eql(b));
    try t.expectEqual(@as(usize, 2), mru.n);

    // Overflow drops the oldest.
    var i: u32 = 10;
    while (i < 10 + mru_cap) : (i += 1) mru.note(.{ .kind = .action, .id = i });
    try t.expectEqual(@as(usize, mru_cap), mru.n);
    for (mru.keys) |key| try t.expect(!key.eql(a) and !key.eql(b));

    // Kinds are part of the identity: same id, different kind.
    try t.expect(!a.eql(.{ .kind = .editor, .id = 1 }));
}

test "the recent rows are the newest ones this moment offers" {
    var shell = try Moment.init(.{});
    defer shell.deinit();
    var mru = Mru{};
    var buf: [recent_max]usize = undefined;
    try t.expectEqual(@as(usize, 0), mru.pick(shell.rows.items, &buf).len);

    mru.note(keyOf(shell.find("Zoom Pane").?));
    mru.note(keyOf(shell.find("New Tab").?));
    // Over a file browser this was run, and no terminal offers it.
    mru.note(.{ .kind = .file, .id = @intFromEnum(fcmd.Command.new_folder) });
    mru.note(keyOf(shell.find("Copy Screen").?));
    const picked = mru.pick(shell.rows.items, &buf);
    try t.expectEqual(@as(usize, 3), picked.len);
    for (picked, [_][]const u8{ "Copy Screen", "New Tab", "Zoom Pane" }) |at, title|
        try t.expectEqualStrings(title, shell.rows.items[at].title);

    for ([_][]const u8{ "Paste", "Next Tab", "Next Pane" }) |title| mru.note(keyOf(shell.find(title).?));
    const full = mru.pick(shell.rows.items, &buf);
    try t.expectEqual(@as(usize, recent_max), full.len);
    try t.expectEqualStrings("Next Pane", shell.rows.items[full[0]].title);
}

test "what ends or throws away something is never under the next Enter" {
    const Said = struct {
        fn loss(title: []const u8) bool {
            for ([_][]const u8{ "Close", "Kill", "Clear", "Delete", "Move to Trash" }) |word| {
                if (std.mem.startsWith(u8, title, word)) return true;
            }
            return false;
        }

        fn check(row: Row) !void {
            errdefer std.debug.print("{s}\n", .{row.title});
            try t.expectEqual(loss(row.title), loses(row));
        }
    };
    for (curated) |row| try Said.check(row);
    for (std.enums.values(fcmd.Command)) |cmd|
        try Said.check(.{ .icon = "", .title = fcmd.info(cmd).label, .desc = "", .group = .front, .kind = .file, .file_cmd = cmd });
    for (std.enums.values(ecmd.Command)) |cmd|
        try Said.check(.{ .icon = "", .title = ecmd.label(cmd), .desc = "", .group = .front, .kind = .editor, .editor_cmd = cmd });
}
