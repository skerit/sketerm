// sketerm — terminal emulator entry point.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("c.zig").c;
const platform = @import("util/platform.zig");
const Window = @import("ui/window.zig").Window;
const viewer = @import("viewer.zig");

comptime {
    // macOS: emit the NSAccessibility bridge's export callbacks into the
    // GUI binary so the ObjC shim (linked via build.zig addNsaxBridge)
    // resolves them; ui/pane.zig attachA11y attaches a per-pane element
    // through a11y/nsax.zig on every macOS window. No-op on Linux,
    // where panes use the GtkAccessibleText (atspi.zig) bridge instead.
    if (builtin.os.tag == .macos) _ = @import("a11y/nsax.zig");
}

const APP_ID: [*:0]const u8 = "dev.sker.sketerm";
/// `sketerm files` registers its OWN application identity, appended to
/// whichever base id applies. On Wayland the toplevel app_id and on X11
/// the WM_CLASS come from the process identity, not from any per-window
/// call, so a distinct GApplication is the only way the file manager
/// gets its own taskbar group, icon and window list. It also keeps the
/// two single-instance identities from competing for one window list.
const FILES_ID_SUFFIX = ".files";
const VERSION = @import("version.zig").string;
const files_entry = @import("filebrowser/entry.zig");
const editor_app = @import("editor_app.zig");
const web_app = @import("web_app.zig");
const restart = @import("ui/restart.zig");
const secondstart = @import("ui/secondstart.zig");

const App = struct {
    const Mode = enum { terminal, files, viewer, editor, web };

    allocator: std.mem.Allocator,
    restore: bool = false,
    layout_path: ?[]const u8 = null,
    no_save: bool = false,
    hold: bool = false,
    debug_events: bool = false,
    debug_images: bool = false,
    config_path: ?[]const u8 = null,
    /// This process was launched as `sketerm files`: it serves the
    /// dedicated file-manager identity. Says nothing about browser
    /// FACES: a browser pane inside a terminal window is unrelated.
    mode: Mode = .terminal,
    /// Where the file manager's next window or tab starts.
    files_request: ?files_entry.Request = null,
    /// Ordered resource batch for the next standalone Viewer window.
    viewer_batch: ?viewer.Batch = null,
    /// Cast files (`sketerm play`) to open on the next activate, each
    /// in its own playback window. Owned specs.
    play_specs: ?[][]u8 = null,
    /// Documents (and optional caret) for the next standalone Editor
    /// window.
    editor_request: ?editor_app.Request = null,
    /// Addresses for the next standalone Web window.
    web_request: ?web_app.Request = null,
};

const TREE_SHORTCUT_HELP = if (builtin.os.tag == .macos)
    \\
    \\  Cmd+Shift+Option+B   Show / hide the tree-style tab sidebar
    \\  Cmd+Shift+Option+H/E Collapse / expand the visible tree node
    \\  Cmd+Option+PgDn/PgUp Next / previous visible tree node
    \\
else
    \\
    \\  Ctrl+Shift+Alt+B      Show / hide the tree-style tab sidebar
    \\  Ctrl+Shift+Alt+H/E    Collapse / expand the visible tree node
    \\  Ctrl+Alt+PgDn/PgUp    Next / previous visible tree node
    \\
;

/// The `sketerm files` block of the global help. It is a named const
/// because `sketerm files --help` prints it on its own (see
/// FILES_USAGE); the one text keeps the two answers from drifting.
const FILES_HELP =
    \\  sketerm files [spec]   File browser as its OWN application
    \\                         ("Sketerm Files", own icon and taskbar
    \\                         entry, id dev.sker.sketerm.files), never
    \\                         touching a running terminal. With a spec
    \\                         the folder becomes a tab of the window
    \\                         used last (or the tab that shows it
    \\                         already comes forward); without one, and
    \\                         with --new-window, a window opens.
    \\                         spec = a path, host:/path,
    \\                         udp:host:/path, local:/path or a file://
    \\                         URI (a file opens its parent directory;
    \\                         --select=<file> also selects it). A path
    \\                         without a slash in front starts at the
    \\                         current folder: `.`, `..`, `src/ui`, and
    \\                         `./box:` for a folder of that name.
    \\  sketerm files --here [spec]
    \\                         Turn the pane you typed this in INTO a
    \\                         browser (its shell stays underneath, one
    \\                         toolbar click away). Talks to the running
    \\                         terminal over its socket; needs to be run
    \\                         from inside a sketerm pane.
    \\  sketerm files --tab [spec]
    \\                         Browser tab in the WINDOW that owns the
    \\                         pane you typed this in. Same requirement.
    \\                         Both default to the pane's own directory,
    \\                         on the pane's own host. Both need a LOCAL
    \\                         pane: inside a durable REMOTE shell the
    \\                         window's socket is on the other machine,
    \\                         and they say so instead of guessing.
    \\
;

/// The `sketerm edit` block of the global help; see FILES_HELP.
const EDIT_HELP =
    \\  sketerm edit [files...] Text editor as its OWN application
    \\                         ("Sketerm Editor", own icon and taskbar
    \\                         entry, id dev.sker.sketerm.editor): each
    \\                         invocation opens an editor window with
    \\                         those documents. Files may be /path,
    \\                         host:/path or file:// URIs; remote files
    \\                         load and save through the daemon.
    \\                         --line N[:col] places the caret. While an
    \\                         editor window is open the files become
    \\                         tabs of it; --new-window opens another.
    \\  sketerm edit --here|--tab [files...]
    \\                         Editor face in the pane you typed this
    \\                         in (--here) or a new tab of that pane's
    \\                         window (--tab), like `sketerm files`.
    \\                         Needs to be run from inside a pane.
    \\
;

/// The `sketerm web` block of the global help; see FILES_HELP.
const WEB_HELP =
    \\  sketerm web [urls...]  Web browser as its OWN application
    \\                         ("Sketerm Web", own icon and taskbar
    \\                         entry, id dev.sker.sketerm.web): opens a
    \\                         window of web tabs, one per address, and
    \\                         a blank tab with the address bar focused
    \\                         when no address is given. Needs the
    \\                         opt-in browser helper (zig build
    \\                         fetch-cef && zig build web); without it
    \\                         the window still opens and says so.
    \\                         --route <route> (direct, tor, via:<host>,
    \\                         on:<host>, proxy:<url>) picks the tabs'
    \\                         network route (see
    \\                         `sketerm web --help`).
    \\
;

/// `sketerm files --help`: the global help's files block plus the flags
/// only this subcommand takes.
const FILES_USAGE =
    \\Usage: sketerm files [--window | --here | --tab] [--new-window]
    \\                     [--select=<file>] [spec]
    \\
    \\
++ FILES_HELP ++
    \\
    \\  --window               Dedicated file-manager window (the default)
    \\  --select=<file>        Select <file> once its parent directory has
    \\                         streamed in (dedicated windows only)
    \\  --help, -h             Show this message
    \\
;

/// `sketerm edit --help`; see FILES_USAGE.
const EDIT_USAGE =
    \\Usage: sketerm edit [--window | --here | --tab] [--line N[:col]] [files...]
    \\
    \\
++ EDIT_HELP ++
    \\
    \\  --window               Dedicated editor window (the default)
    \\  --line N[:col]         Place the caret in the FIRST document
    \\  --                     Treat every later argument as a file name
    \\  --help, -h             Show this message
    \\
;

/// `sketerm web --help`; see FILES_USAGE.
const WEB_USAGE =
    \\Usage: sketerm web [--route <route>] [urls...]
    \\
    \\
++ WEB_HELP ++
    \\
    \\  --route <route>        Network route every tab of this invocation
    \\                         is born on: direct | tor | via:<host> |
    \\                         on:<host> | proxy:<url>. `tor` dials
    \\                         mux_tor_socks_endpoint (127.0.0.1:9050 by
    \\                         default); via:<host> egresses through that
    \\                         mux/SSH host; on:<host> runs the browser
    \\                         there; proxy:socks5h://<host>:<port> or
    \\                         proxy:http://<host>:<port> sends every
    \\                         request through your own forward proxy,
    \\                         which resolves every host. The page is never
    \\                         loaded directly first. Default: web_route
    \\                         from config, or the container's route. The
    \\                         same choices are on the toolbar's route
    \\                         button once the tab is open.
    \\  --help, -h             Show this message
    \\
;

const HELP_TEXT =
    \\sketerm — native GTK4 terminal emulator
    \\
    \\Usage: sketerm [OPTIONS]
    \\
    \\Remote control:
    \\  sketerm cli <command>  Script the running instance over its
    \\                         Unix socket (list, send-text, get-text,
    \\                         new-tab, split, focus, close-pane,
    \\                         set-title). `sketerm cli --help` for
    \\                         details. Inside a sketerm pane,
    \\                         $SKETERM_SOCKET/$SKETERM_PANE_ID are
    \\                         preset; `--pane self` self-addresses.
    \\  sketerm mcp            Model Context Protocol server on stdio:
    \\                         lets an AI assistant drive terminals in
    \\                         the running instance (read screens, type,
    \\                         press keys, run commands). Register in an
    \\                         MCP client as command "sketerm", args
    \\                         ["mcp"]. `sketerm mcp --help` for details.
    \\  sketerm peer list|send|read|subject [--follow] [--json] [--name NAME]
    \\                         take part in peer messaging between
    \\                         assistants' sessions from any program.
    \\                         `sketerm peer --help` for details.
    \\
    \\Durable sessions (sketerm-mux):
    \\  sketerm mux [host]     TUI picker: attach / spawn / kill
    \\                         daemon-backed sessions that survive
    \\                         GUI restarts. With a host, manages the
    \\                         REMOTE daemon over UDP when reachable,
    \\                         with automatic SSH fallback. Also: mux
    \\                         [host] list / attach <name> / new /
    \\                         kill <name>.
    \\  sketerm ssh <host>     durable remote shell on
    \\                         <host> as a tab in the running window.
    \\                         Needs key auth + sketerm-mux on the
    \\                         host; survives disconnects (reattach
    \\                         with `sketerm mux <host>`).
    \\  sketerm run [--size WxH] <command...>
    \\                         Run a GUI app headlessly against a
    \\                         private Wayland display (no screen
    \\                         needed) — the Xvfb/xvfb-run
    \\                         replacement. Inherits stdio, waits,
    \\                         exits with the command's status;
    \\                         rootless X11 via Xwayland when
    \\                         installed. Sugar for `sketerm-mux
    \\                         display run -- <command...>`; see
    \\                         `sketerm-mux display --help` for
    \\                         persistent displays.
    \\  sketerm app [-u] <host> <command...>
    \\                         Run a GUI app on <host> (localhost
    \\                         works) with its windows on this
    \\                         desktop (this sketerm window renders
    \\                         them); with no window open it keeps
    \\                         running headlessly for a later attach.
    \\                         Needs key auth and sketerm-mux on the
    \\                         remote.
    \\                         -u: force encrypted roaming UDP instead
    \\                         of automatic UDP/SSH selection.
    \\
++ FILES_HELP ++ EDIT_HELP ++ WEB_HELP ++
    \\  sketerm play <file.cast> Play back an asciicast v2/v3 recording
    \\                         in a terminal-rendered window with a
    \\                         transport bar (pause/seek/speed).
    \\                         host:/path plays a recording that lives
    \\                         on a remote host's daemon. Keyboard:
    \\                         Space pause, Left/Right seek 5s (Shift:
    \\                         30s), ,/. step one frame back/forward,
    \\                         S skip silence, R restart, Q close.
    \\  sketerm view [images...] Image viewer as its OWN application
    \\                         ("Sketerm Viewer", own icon and taskbar
    \\                         entry). Local, file:// and host:/path
    \\                         resources share the daemon preview and
    \\                         ranged-read pipeline; no FUSE mount.
    \\  sketerm mount <host>[:/path] <mountpoint>
    \\                         FUSE-mount a host's files so LOCAL apps
    \\                         open them via the kernel (ranged reads,
    \\                         write-through; fusermount3 -u to stop).
    \\  sketerm portal         xdg-desktop-portal FileChooser backend
    \\                         serving the native sketerm picker to any
    \\                         portal-using app. OPT-IN: see docs/portal.md
    \\                         (portals.conf + the shipped .portal file);
    \\                         normally D-Bus-activated, not run by hand.
    \\  sketerm doctor [host]  Health check: daemon PID/version skew,
    \\                         active MCP servers, sockets, terminfo.
    \\                         With a host, also probes the REMOTE
    \\                         daemon (SSH/UDP) for skew.
    \\
    \\Options:
    \\  --restore             Open the windows of $XDG_STATE_HOME/sketerm/last.json
    \\  --layout <path>       Load tabs from a layout file (.json or .layout)
    \\                        (Without either flag, sketerm auto-loads
    \\                        $XDG_STATE_HOME/sketerm/default.json if
    \\                        present — see save_default_layout action.)
    \\  --no-save             Don't write last.json on exit
    \\  --hold                Keep panes open after their command exits
    \\                        (overrides exit_action from config; handy
    \\                        with --layout one-shot commands)
    \\  --config <path>       Load config from <path> instead of XDG default
    \\  --toggle              Show/hide the running instance (Quake mode).
    \\                        Bind your compositor's keyboard shortcut to
    \\                        `sketerm --toggle`. KWin: System Settings →
    \\                        Shortcuts → Custom Shortcuts. With quake_enabled
    \\                        on a wlr-layer-shell compositor (KWin, wlroots)
    \\                        the window is a layer surface placed by
    \\                        quake_edge/quake_monitor; elsewhere it is a
    \\                        plain window, and focus-stealing prevention may
    \\                        delay the raise.
    \\  --debug-events        Print each applied daemon event and snapshot
    \\                        swap to stderr
    \\  --debug-images        Print image upload + draw diagnostics to stderr
    \\  --help                Show this message
    \\  --version             Show version
    \\
    \\Keyboard shortcuts (built-in):
    \\  Ctrl+Shift+T          New tab
    \\  Ctrl+Shift+W          Close tab / pane
    \\  Ctrl+Tab              Next tab
    \\  Ctrl+Shift+Tab        Previous tab
    \\  Alt+1 .. Alt+9        Jump to tab N
    \\  Ctrl+Shift+D          Split left / right
    \\  Ctrl+Shift+R          Split top / bottom
    \\  Ctrl+Shift+C          Copy selection
    \\  Ctrl+Shift+V          Paste
    \\  Ctrl+Shift+A          Copy whole visible screen
    \\                        (bind keybind.copy_scrollback for the
    \\                        full scrollback ring)
    \\  Ctrl+Shift+K          Clear screen + scrollback
    \\  Ctrl+Shift+F          Search what the pane shows
    \\  Ctrl+I (in search)    Toggle case-insensitive override
    \\                          (default: smart-case — uppercase → CS)
    \\  Ctrl+R (in search)    Toggle regex mode (POSIX ERE)
    \\  Ctrl+Shift+S          Save current layout (last.json)
    \\  Ctrl+Shift+Alt+S      Save Layout As… (file picker)
    \\  (no default)          Save layout as default (auto-loads on
    \\                        next start, no --restore needed). Bind
    \\                        via keybind.save_default_layout.
    \\  Ctrl+Shift+Z          Re-open most recently closed tab
    \\  Ctrl+Shift+P          Open command palette
    \\  Ctrl+Shift+Y          Computers and Sessions: what runs where
    \\  Ctrl+Shift+I          Pin / unpin current tab
    \\  Ctrl+Shift+Up/Down    Jump to prev/next OSC 133 prompt mark
    \\  Ctrl+Shift+Left/Right Cycle focus between panes in the tab
++ TREE_SHORTCUT_HELP ++
    \\  Ctrl+= / Ctrl+-       Increase / decrease font size
    \\  Ctrl+0                Reset font size
    \\  Ctrl+,                Open Preferences (also: right-click menu)
    \\  Shift+PgUp / PgDn     Scroll back / forward by one screenful
    \\  Ctrl+Shift+Home/End   Jump to scrollback top / live bottom
    \\
    \\Right-click for context menu (split / new tab / etc).
    \\Mouse wheel scrolls scrollback (10k lines default).
    \\
    \\Saving config.conf applies it immediately (config_auto_reload).
    \\With that off, reload on demand:
    \\    kill -USR1 $(pidof sketerm)
    \\
    \\Config: $XDG_CONFIG_HOME/sketerm/config.conf (or
    \\        ~/.config/sketerm/config.conf). See data/sample.conf.
    \\        Env vars below override values from the file.
    \\
    \\Environment:
    \\  SKETERM_FONT          Override font (absolute path to .ttf/.otf)
    \\  SKETERM_SCROLLBACK    Scrollback line capacity (default 10000)
    \\
    \\Layout file (.layout) — one tab per top-level line, 2-space indent.
    \\Inside a tab, use `pane <command...> [@ <cwd>]` for a single pane,
    \\or `hsplit` / `vsplit` followed by two indented children for splits
    \\(splits can nest). Lines beginning with `#` are comments. Example:
    \\
    \\    Dev
    \\      hsplit
    \\        pane bash @ /tmp
    \\        pane fish @ /home
    \\    Logs
    \\      pane less /var/log/syslog
    \\
    \\See data/sample.layout for a fuller example.
    \\
;

var g_app: App = undefined;

pub fn main(init: std.process.Init.Minimal) u8 {
    const status = run(init);
    // Asked to start anew: everything of this program is gone by now.
    if (restart.isWanted()) restart.exec(restart_argv[0..restart_argc :null]);
    return status;
}

/// The command line of the program that takes this one's place: its mode and
/// the options that hold for as long as it runs. Its windows are in a file.
var restart_argv: [12:null]?[*:0]const u8 = @splat(null);
var restart_argc: usize = 0;

fn noteRestartArgs() void {
    const Args = struct {
        fn add(arg: [*:0]const u8) void {
            restart_argv[restart_argc] = arg;
            restart_argc += 1;
        }
    };
    Args.add("sketerm");
    switch (g_app.mode) {
        .terminal => {},
        .files => Args.add("files"),
        .web => Args.add("web"),
        .editor => Args.add("edit"),
        .viewer => Args.add("view"),
    }
    if (g_app.config_path) |path| {
        const kept = std.heap.c_allocator.dupeSentinel(u8, path, 0) catch return;
        Args.add("--config");
        Args.add(kept.ptr);
    }
    if (g_app.no_save) Args.add("--no-save");
    if (g_app.hold) Args.add("--hold");
    if (g_app.debug_events) Args.add("--debug-events");
    if (g_app.debug_images) Args.add("--debug-images");
}

fn run(init: std.process.Init.Minimal) u8 {
    // Before GTK/GLib run: they unsetenv on their own (an inherited
    // DESKTOP_STARTUP_ID / XDG_ACTIVATION_TOKEN), past env.unset.
    @import("util/env.zig").detachEnviron();
    restart.begin();
    const argv = init.args.vector;
    // Internal OpenSSH ProxyCommand. It is intentionally absent from help;
    // dispatch before application initialization, then discard the environment.
    if (argv.len == 5 and @import("mux/selfexec.zig").Mode.socks5_connect.is(std.mem.span(argv[1]))) {
        return @import("mux/socks5_client.zig").serve(
            std.mem.span(argv[2]),
            std.mem.span(argv[3]),
            std.mem.span(argv[4]),
        );
    }

    var gpa_state: @import("util/gpa.zig").Process = .{};
    defer gpa_state.deinit();
    const allocator = gpa_state.allocator();

    @import("util/profile.zig").init();
    // A GUI death takes every attached session's viewer with it, and a
    // stripped ReleaseFast build otherwise leaves NO evidence anywhere of
    // what it was doing.
    @import("util/crashlog.zig").install("sketerm");
    // A write to a peer that just left would end every window without a word.
    platform.ignoreSigpipe();

    g_app = .{ .allocator = allocator };

    // --help and --version exit before reaching GApplication so the
    // user gets output even with no display. Everything else is
    // forwarded to the primary instance via "command-line" so a
    // second `sketerm --toggle` invocation reaches the running app.
    // `sketerm cli ...` is the remote-control client: pure socket
    // talk, never enters GApplication (no display, no D-Bus
    // round-trip to the primary instance).
    if (argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "cli")) {
        const cli_args = allocator.alloc([]const u8, argv.len - 2) catch return 1;
        defer allocator.free(cli_args);
        for (argv[2..], 0..) |a, n| cli_args[n] = std.mem.span(a);
        return @import("ipc/client.zig").run(allocator, cli_args);
    }

    // `sketerm mcp` — Model Context Protocol server on stdio; lets an
    // AI assistant drive the running instance through the same socket
    // the cli uses. Blocking stdio loop, no GApplication.
    if (argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "mcp")) {
        const mcp_args = allocator.alloc([]const u8, argv.len - 2) catch return 1;
        defer allocator.free(mcp_args);
        for (argv[2..], 0..) |a, n| mcp_args[n] = std.mem.span(a);
        return @import("ipc/mcp.zig").run(allocator, mcp_args);
    }

    // `sketerm peer ...` — a non-MCP program as a peer (socket-only).
    if (argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "peer")) {
        const peer_args = allocator.alloc([]const u8, argv.len - 2) catch return 1;
        defer allocator.free(peer_args);
        for (argv[2..], 0..) |a, n| peer_args[n] = std.mem.span(a);
        return @import("ipc/peer_cli.zig").cli(allocator, peer_args);
    }

    // `sketerm app <host> <command...>` — run a remote GUI app with
    // its windows on this desktop (Wayland forwarding). No
    // GApplication; the process becomes the forwarder.
    if (argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "app")) {
        const app_args = allocator.alloc([]const u8, argv.len - 2) catch return 1;
        defer allocator.free(app_args);
        for (argv[2..], 0..) |a, n| app_args[n] = std.mem.span(a);
        const remoteapp = @import("remoteapp.zig");
        // `run` answers --help itself (usage on stdout, exit 0).
        return remoteapp.run(allocator, app_args);
    }

    // `sketerm mux ...` — durable-session manager (TUI picker with
    // no further arguments). Also socket-only; no GApplication.
    if (argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "mux")) {
        const mux_args = allocator.alloc([]const u8, argv.len - 2) catch return 1;
        defer allocator.free(mux_args);
        for (argv[2..], 0..) |a, n| mux_args[n] = std.mem.span(a);
        return @import("ipc/mux_cli.zig").run(allocator, mux_args);
    }

    // `sketerm mount <host>[:/path] <mountpoint>` — FUSE mount of a
    // host's files (local apps open remote files through the kernel).
    // Foreground; no GApplication.
    if (argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "mount")) {
        const m_args = allocator.alloc([]const u8, argv.len - 2) catch return 1;
        defer allocator.free(m_args);
        for (argv[2..], 0..) |a, n| m_args[n] = std.mem.span(a);
        // `run` answers --help itself (usage on stdout, exit 0).
        return @import("fsmount.zig").run(allocator, m_args);
    }

    // `sketerm run [opts] <command...>` — xvfb-run-shaped synchronous
    // headless GUI run: sugar for `sketerm-mux display run [opts] --
    // <command...>` (the `--` is inserted when absent). No
    // GApplication; exits with the command's status.
    if (argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "run")) {
        const rest = allocator.alloc([]const u8, argv.len - 2) catch return 1;
        defer allocator.free(rest);
        for (argv[2..], 0..) |a, n| rest[n] = std.mem.span(a);
        const display = @import("mux/display.zig");
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(allocator);
        full.append(allocator, "run") catch return 1;
        if (display.runCommandStart(rest)) |start| {
            full.appendSlice(allocator, rest[0..start]) catch return 1;
            full.append(allocator, "--") catch return 1;
            full.appendSlice(allocator, rest[start..]) catch return 1;
        } else {
            full.appendSlice(allocator, rest) catch return 1;
        }
        return display.run(allocator, full.items);
    }

    // `sketerm portal` — opt-in xdg-desktop-portal FileChooser backend:
    // its own hold()-ed GApplication owning the impl.portal bus name,
    // serving the native picker to sandboxed/portal-using apps. Never
    // selected unless the user lists it in portals.conf (docs/portal.md).
    if (argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "portal")) {
        // `run` takes no argv, so nothing below it can answer a flag:
        // without this, `sketerm portal --help` silently started the
        // D-Bus service and blocked forever with no output.
        for (argv[2..]) |raw| {
            const a = std.mem.span(raw);
            if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
                _ = c.fputs(HELP_TEXT, platform.stdout());
                return 0;
            }
        }
        if (argv.len > 2) {
            const a = std.mem.span(argv[2]);
            _ = c.fprintf(platform.stderr(), "sketerm portal: unrecognised argument '%.*s'\n", @as(c_int, @intCast(a.len)), a.ptr);
            _ = c.fputs("usage: sketerm portal   (takes no arguments; see docs/portal.md)\n", platform.stderr());
            return 2;
        }
        return @import("ui/portal.zig").run(allocator);
    }

    // `sketerm doctor [host]` — health check; socket-only, no
    // GApplication.
    if (argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "doctor")) {
        const doc_args = allocator.alloc([]const u8, argv.len - 2) catch return 1;
        defer allocator.free(doc_args);
        for (argv[2..], 0..) |a, n| doc_args[n] = std.mem.span(a);
        return @import("doctor.zig").run(allocator, doc_args);
    }

    // `sketerm motion ...`: motion packs. `record` opens the GTK
    // trainer as its own short-lived app; the rest is file management.
    if (argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "motion")) {
        const m_args = allocator.alloc([]const u8, argv.len - 2) catch return 1;
        defer allocator.free(m_args);
        for (argv[2..], 0..) |a, n| m_args[n] = std.mem.span(a);
        const mcli = @import("motion/cli.zig");
        const req = mcli.parse(m_args);
        return switch (req) {
            .record => |r| @import("ui/motiontrainer.zig").runStandalone(allocator, .{ .name = r.name, .out = r.out }),
            else => mcli.run(allocator, req),
        };
    }

    // `sketerm ssh [-u] <host>` — open a durable remote
    // shell on <host> as a tab in the running window. Sugar for
    // `sketerm mux [udp:|ssh:]<host> new`. Bare hosts automatically
    // probe UDP then fall back to SSH; -u forces encrypted UDP.
    if (argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "ssh")) {
        const use_udp = argv.len >= 3 and std.mem.eql(u8, std.mem.span(argv[2]), "-u");
        if (argv.len < @as(usize, if (use_udp) 4 else 3)) {
            _ = c.fputs("usage: sketerm ssh [-u] <host>\n", platform.stderr());
            return 2;
        }
        var host_raw: []const u8 = std.mem.span(argv[if (use_udp) 3 else 2]);
        // [domain.<name>] resolution: a bare name from config.conf
        // expands to its host (transport prefix included).
        var cfg = @import("config.zig").Config.load(allocator);
        defer cfg.deinit();
        const domain_spec = cfg.resolveDomain(host_raw, allocator);
        defer if (domain_spec) |s| allocator.free(s);
        if (domain_spec) |s| host_raw = s;
        var host_buf: [300]u8 = undefined;
        const host: []const u8 = if (use_udp) blk: {
            const remote = @import("mux/client.zig").RemoteSpec.parse(host_raw);
            // `-u` may not override a transport the spec already forced.
            // A `[domain.x] transport = tor` entry resolves to `tor:host`,
            // and rewriting that to `udp:host` would dial the real host
            // directly over UDP with no proxy at all.
            if (remote.mode == .tor or remote.mode == .ssh) {
                _ = c.fprintf(platform.stderr(), "sketerm ssh: -u conflicts with the forced transport of '%.*s'\n", @as(c_int, @intCast(host_raw.len)), host_raw.ptr);
                return 2;
            }
            break :blk std.fmt.bufPrint(&host_buf, "udp:{s}", .{remote.host}) catch return 2;
        } else host_raw;
        const ssh_args = [_][]const u8{ host, "new" };
        return @import("ipc/mux_cli.zig").run(allocator, &ssh_args);
    }

    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a = std.mem.span(argv[i]);
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            // A --help that FOLLOWS `files` / `edit` / `web` belongs to
            // that subcommand, which answers it with its own usage
            // below; anything else (`sketerm --help`, `sketerm --help
            // files`) is ours, and --version always is.
            if (subcommandOwnsHelp(allocator, argv)) continue;
            _ = c.fputs(HELP_TEXT, platform.stdout());
            return 0;
        } else if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-V")) {
            _ = c.fprintf(platform.stdout(), "sketerm %s\n", @as([*:0]const u8, VERSION));
            return 0;
        }
    }

    // What goes to the program that opens the window, when it is not `argv`.
    var sent_arena: std.heap.ArenaAllocator = .init(allocator);
    defer sent_arena.deinit();
    var sent: ?[:null]?[*:0]u8 = null;

    // `sketerm files ...`: three different programs behind one word.
    if (filesRequest(allocator, argv) catch |err| {
        _ = c.fputs(filesRefusal(err), platform.stderr());
        return 1;
    }) |parsed| {
        var req = parsed;
        defer req.deinit();
        if (req.help) {
            _ = c.fputs(FILES_USAGE, platform.stdout());
            return 0;
        }
        switch (req.mode) {
            // --here / --tab act on an EXISTING terminal pane: pure
            // socket clients over the running terminal's control socket.
            // They must never register a GApplication: a second app
            // identity would open a window of its own instead of
            // touching the pane the user asked about.
            .here, .tab => {
                if (req.reveal != null) {
                    _ = c.fputs("sketerm files: --select is only supported for dedicated Files windows\n", platform.stderr());
                    return 2;
                }
                return @import("ipc/client.zig").browserInPane(
                    allocator,
                    req.mode == .here,
                    if (req.specs.len > 0) req.specs[0] else null,
                );
            },
            // The dedicated file manager: its own identity, from here on
            // an ordinary GApplication run.
            .window => {
                g_app.mode = .files;
                Window.setFilesIdentity();
                sent = filesForwarded(sent_arena.allocator(), argv) catch |err| {
                    _ = c.fputs(filesRefusal(err), platform.stderr());
                    return 1;
                };
            },
        }
    }

    // `sketerm edit ...`: the same three-programs-behind-one-word shape
    // as `sketerm files`.
    if (editorRequest(allocator, argv)) |parsed| {
        var req = parsed;
        defer req.deinit();
        if (req.help) {
            _ = c.fputs(EDIT_USAGE, platform.stdout());
            return 0;
        }
        switch (req.mode) {
            // --here / --tab act on an EXISTING pane: pure socket
            // clients over the running terminal's control socket, never
            // a second app identity of our own.
            .here, .tab => {
                if (req.specs.len > 1)
                    _ = c.fputs("sketerm edit: --here/--tab open ONE file; opening the first (use plain `sketerm edit` for several)\n", platform.stderr());
                if (req.position != null)
                    _ = c.fputs("sketerm edit: --line applies to standalone editor windows only\n", platform.stderr());
                return @import("ipc/client.zig").editorInPane(
                    allocator,
                    req.mode == .here,
                    if (req.specs.len > 0) req.specs[0] else null,
                );
            },
            // The dedicated editor: its own identity, an ordinary
            // GApplication run from here on.
            .window => g_app.mode = .editor,
        }
    }

    if (viewerRequest(allocator, argv)) {
        g_app.mode = .viewer;
    }

    // `sketerm web [urls...]`: the dedicated browser identity. No
    // --here/--tab twin — the palette's new_web_tab/new_web_split
    // already put a web face in a terminal window, and this is only a
    // wrapper around the same face.
    if (webRequest(allocator, argv)) |parsed| {
        var req = parsed;
        if (req.help) {
            req.deinit();
            _ = c.fputs(WEB_USAGE, platform.stdout());
            return 0;
        }
        // A route outside the grammar must not run on the default one:
        // the whole point of `--route tor` is that nothing goes direct.
        if (req.bad_route) |bad| {
            var msg: [512]u8 = undefined;
            const line = std.fmt.bufPrintSentinel(&msg, "sketerm web: --route {s}: expected {s}\n", .{ bad, web_app.ROUTE_GRAMMAR }, 0) catch "sketerm web: bad --route\n";
            _ = c.fputs(line.ptr, platform.stderr());
            req.deinit();
            return 2;
        }
        g_app.mode = .web;
        g_app.web_request = req;
        Window.setWebIdentity();
    }

    // Before anything starts: a word nothing above answered would open a
    // terminal window and say nothing.
    if (g_app.mode == .terminal and argv.len >= 2) {
        const cmdword = @import("cmdword.zig");
        if (cmdword.check(std.mem.span(argv[1]))) |stray| {
            var msg: [512]u8 = undefined;
            _ = c.fputs(cmdword.message(&msg, stray).ptr, platform.stderr());
            return 2;
        }
    }

    // A local daemon from before an upgrade would serve old code for as
    // long as its sessions live. Before this GUI starts one of its own it
    // is asked to hand them over to the daemon of this build; what cannot
    // be handed over (a running copy, a language server) keeps it, and the
    // window says so and asks again.
    @import("ui/daemonnotice.zig").atStart(allocator);

    // GApplication parses argv inside the "command-line" signal
    // handler (our `onCommandLine`). With HANDLES_COMMAND_LINE the
    // primary instance's signal fires for both its own startup
    // (is_remote=false) and any subsequent invocation
    // (is_remote=true) — that's what makes `sketerm --toggle`
    // reach a running window.
    const c_argv: [*c][*c]u8 = if (sent) |own| @ptrCast(own.ptr) else @ptrCast(@alignCast(@constCast(argv.ptr)));
    const argc: c_int = @intCast(argv.len);

    // SKETERM_APP_ID overrides the GApplication ID so a second instance
    // can run alongside the primary one (debug / profiling). Must be a
    // valid reverse-DNS-style name; GLib aborts otherwise. Files mode
    // appends its suffix to whichever base applies, so a test rig's
    // isolated id keeps isolating both identities.
    var app_id_buf: [256:0]u8 = undefined;
    const app_id: [*:0]const u8 = blk: {
        var base: []const u8 = std.mem.span(APP_ID);
        if (c.getenv("SKETERM_APP_ID")) |raw| {
            const env = std.mem.span(raw);
            const longest_suffix = @max(
                FILES_ID_SUFFIX.len,
                @max(viewer.ID_SUFFIX.len, @max(editor_app.ID_SUFFIX.len, web_app.ID_SUFFIX.len)),
            );
            if (env.len > 0 and env.len < app_id_buf.len - longest_suffix) base = env;
        }
        const suffix: []const u8 = switch (g_app.mode) {
            .terminal => "",
            .files => FILES_ID_SUFFIX,
            .viewer => viewer.ID_SUFFIX,
            .editor => editor_app.ID_SUFFIX,
            .web => web_app.ID_SUFFIX,
        };
        const id = std.fmt.bufPrintSentinel(&app_id_buf, "{s}{s}", .{ base, suffix }, 0) catch break :blk APP_ID;
        break :blk id.ptr;
    };

    // Keep every fallback identity channel aligned with GApplication.
    // GTK normally gets the Wayland app_id from GApplication, while
    // AT-SPI Name and X11 WM_CLASS still follow the program name.
    c.g_set_prgname(app_id);
    c.g_set_application_name(switch (g_app.mode) {
        .terminal => "sketerm",
        .files => "Sketerm Files",
        .viewer => viewer.APP_NAME,
        .editor => editor_app.APP_NAME,
        .web => web_app.APP_NAME,
    });

    restart.init(std.mem.span(app_id), switch (g_app.mode) {
        .terminal => "Sketerm",
        .files => "Sketerm Files",
        .viewer => viewer.APP_NAME,
        .editor => editor_app.APP_NAME,
        .web => web_app.APP_NAME,
    });
    const status = secondstart.run(app_id, &makeApp, argc, c_argv);
    if (restart.isWanted()) noteRestartArgs();
    releaseRequests();
    @import("ui/browser/ops.zig").shutdownClipboard();
    @import("ui/webext.zig").resetRegistry();
    @import("ui/webface.zig").releaseAtExit(allocator);
    @import("ui/panelhost.zig").releaseAtExit(allocator);
    return @intCast(status & 0xff);
}

fn makeApp(app_id: [*:0]const u8, flags: c.GApplicationFlags) *c.GApplication {
    const app = c.adw_application_new(app_id, flags);
    _ = c.g_signal_connect_data(app, "startup", @ptrCast(&onStartup), null, null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(
        app,
        "command-line",
        @ptrCast(&onCommandLine),
        null,
        null,
        c.G_CONNECT_DEFAULT,
    );
    _ = c.g_signal_connect_data(
        app,
        "activate",
        @ptrCast(&onActivate),
        null,
        null,
        c.G_CONNECT_DEFAULT,
    );
    _ = c.g_signal_connect_data(app, "activate", @ptrCast(&@import("ui/daemonnotice.zig").onActivate), null, null, c.G_CONNECT_AFTER);
    _ = c.g_signal_connect_data(
        app,
        "shutdown",
        @ptrCast(&onShutdown),
        null,
        null,
        c.G_CONNECT_DEFAULT,
    );

    // Register the `toggle` GAction on the application — second
    // instance's command-line handler invokes it via D-Bus when
    // --toggle is passed.
    const toggle_action = c.g_simple_action_new("toggle", null);
    _ = c.g_signal_connect_data(
        toggle_action,
        "activate",
        @ptrCast(&onToggleAction),
        null,
        null,
        c.G_CONNECT_DEFAULT,
    );
    c.g_action_map_add_action(@ptrCast(app), @ptrCast(toggle_action));
    c.g_object_unref(toggle_action);
    return @ptrCast(app);
}

/// Only in the program that opens the windows: one that waits for another
/// runs no main loop, and a signal has to end it.
fn onStartup(app: ?*c.GApplication, _: ?*anyopaque) callconv(.c) void {
    // Graceful shutdown on SIGTERM / SIGHUP / SIGINT — these
    // call g_application_quit which fires our "shutdown" signal,
    // which saves the windows before exit.
    _ = c.g_unix_signal_add(c.SIGTERM, onSignalQuit, @ptrCast(app));
    _ = c.g_unix_signal_add(c.SIGHUP, onSignalQuit, @ptrCast(app));
    _ = c.g_unix_signal_add(c.SIGINT, onSignalQuit, @ptrCast(app));
    // SIGUSR1 → reload config — useful for `kill -USR1 $(pidof sketerm)`
    // from a script after editing config.conf. Same effect as the
    // reload_config keybind but from outside the app.
    _ = c.g_unix_signal_add(c.SIGUSR1, onSignalReloadConfig, null);
}

/// This process's current folder, null when it was deleted.
fn currentFolder(buf: *[4096:0]u8) ?[]const u8 {
    return if (c.getcwd(buf, buf.len) != null) std.mem.span(@as([*:0]const u8, buf)) else null;
}

/// Parse argv as a `sketerm files ...` invocation typed in this process's
/// folder, or null when it is not one. The caller owns the request.
fn filesRequest(allocator: std.mem.Allocator, argv: []const [*:0]const u8) !?files_entry.Request {
    const args = try allocator.alloc([]const u8, argv.len);
    defer allocator.free(args);
    for (argv, 0..) |a, n| args[n] = std.mem.span(a);
    // `files_entry.collect` accepts a bare `files` ANYWHERE in argv, so a
    // `sketerm web files` would otherwise start the file manager on top
    // of the browser identity. The first word wins.
    if (web_app.invocationStart(args) != null) return null;
    var cwd_buf: [4096:0]u8 = undefined;
    return files_entry.collect(allocator, args, currentFolder(&cwd_buf));
}

/// The command line of a files invocation for the program that opens the window.
fn filesForwarded(arena: std.mem.Allocator, argv: []const [*:0]const u8) ![:null]?[*:0]u8 {
    const args = try arena.alloc([]const u8, argv.len);
    for (argv, args) |a, *to| to.* = std.mem.span(a);
    var cwd_buf: [4096:0]u8 = undefined;
    return files_entry.forwarded(arena, args, currentFolder(&cwd_buf));
}

/// Why a files invocation opens nothing.
fn filesRefusal(err: anyerror) [*:0]const u8 {
    return switch (err) {
        error.NoFolder => "sketerm files: the current folder does not exist any more, so a relative path leads nowhere\n",
        else => "sketerm files: out of memory\n",
    };
}

/// Parse argv as a `sketerm edit ...` invocation, or null when it is
/// not one. Relative file arguments resolve against the invoking
/// shell's cwd (this process's, at this point in startup); the
/// forwarded-invocation path in onCommandLine re-parses against the
/// cwd GApplication hands it instead.
fn editorRequest(allocator: std.mem.Allocator, argv: []const [*:0]const u8) ?editor_app.Request {
    const args = allocator.alloc([]const u8, argv.len) catch return null;
    defer allocator.free(args);
    for (argv, 0..) |a, n| args[n] = std.mem.span(a);
    // Same first-word-wins rule the file manager applies: under the
    // `sketerm-web` identity, `edit` is a URL to open, not a mode.
    if (web_app.invocationStart(args) != null) return null;
    var cwd_buf: [4096:0]u8 = undefined;
    return editor_app.collect(allocator, args, currentFolder(&cwd_buf)) catch null;
}

/// Parse argv as a `sketerm web ...` invocation, or null when it is
/// not one. The caller owns the returned request.
fn webRequest(allocator: std.mem.Allocator, argv: []const [*:0]const u8) ?web_app.Request {
    const args = allocator.alloc([]const u8, argv.len) catch return null;
    defer allocator.free(args);
    for (argv, 0..) |a, n| args[n] = std.mem.span(a);
    return (web_app.collect(allocator, args) catch null) orelse null;
}

/// True when a `--help` in this argv belongs to the `files` / `edit` /
/// `web` subcommand rather than to sketerm itself, so the generic scan
/// in `main` leaves it for the focused usage those blocks print. Asking
/// the three parsers is what keeps the answer right: each sets `help`
/// only for a flag that FOLLOWS its own word, so `sketerm --help files`
/// stays a request for the global text.
fn subcommandOwnsHelp(allocator: std.mem.Allocator, argv: []const [*:0]const u8) bool {
    if (filesRequest(allocator, argv) catch null) |parsed| {
        var req = parsed;
        defer req.deinit();
        if (req.help) return true;
    }
    if (editorRequest(allocator, argv)) |parsed| {
        var req = parsed;
        defer req.deinit();
        if (req.help) return true;
    }
    if (webRequest(allocator, argv)) |parsed| {
        var req = parsed;
        defer req.deinit();
        if (req.help) return true;
    }
    return false;
}

fn viewerRequest(allocator: std.mem.Allocator, argv: []const [*:0]const u8) bool {
    const args = allocator.alloc([]const u8, argv.len) catch return false;
    defer allocator.free(args);
    for (argv, 0..) |arg, index| args[index] = std.mem.span(arg);
    if (web_app.invocationStart(args) != null) return false;
    return viewer.invocationStart(args) != null;
}

fn onSignalQuit(user: ?*anyopaque) callconv(.c) c.gboolean {
    const app: *c.GApplication = @ptrCast(@alignCast(user.?));
    secondstart.beginClose();
    c.g_application_quit(app);
    return 0; // remove source
}

fn onSignalReloadConfig(_: ?*anyopaque) callconv(.c) c.gboolean {
    // g_unix_signal_add dispatches on the main thread; safe to
    // reach into Window from here. Every window has its own Config, so
    // every window reloads.
    const app: ?*c.GtkApplication = @ptrCast(@alignCast(c.g_application_get_default()));
    if (Window.liveWindows(g_app.allocator, app)) |wins| {
        defer g_app.allocator.free(wins);
        for (wins) |w| w.reloadConfigFromDisk();
    } else |_| {}
    return 1; // keep source — reload should be re-armable
}

/// HANDLES_COMMAND_LINE handler. Fires both for the primary instance
/// (with `is_remote=false`) and for every subsequent invocation
/// (`is_remote=true`). We parse argv either way.
fn onCommandLine(app: ?*c.GApplication, cmdline: ?*c.GApplicationCommandLine, _: ?*anyopaque) callconv(.c) c_int {
    // Its last window is gone and the main loop ends with this turn: a
    // window opened now would hang on the dead one.
    if (secondstart.isClosing()) return secondstart.CLOSING;
    var argc: c_int = 0;
    const argv_raw = c.g_application_command_line_get_arguments(cmdline, &argc);
    defer c.g_strfreev(argv_raw);

    var saw_toggle = false;
    // They belong to the start that names them: this may be a later one, in
    // a program whose windows of its own are all closed.
    g_app.restore = false;
    if (g_app.layout_path) |old| g_app.allocator.free(old);
    g_app.layout_path = null;
    var n: c_int = 0;
    while (n < argc) : (n += 1) {
        const a_raw = argv_raw[@intCast(n)];
        if (a_raw == null) break;
        const a = std.mem.span(@as([*:0]const u8, @ptrCast(a_raw)));
        if (std.mem.eql(u8, a, "--toggle")) {
            saw_toggle = true;
        } else if (std.mem.eql(u8, a, "--restore")) {
            g_app.restore = true;
        } else if (std.mem.eql(u8, a, "--layout") and n + 1 < argc) {
            n += 1;
            const v = std.mem.span(@as([*:0]const u8, @ptrCast(argv_raw[@intCast(n)])));
            if (g_app.layout_path) |old| g_app.allocator.free(old);
            g_app.layout_path = g_app.allocator.dupe(u8, v) catch null;
        } else if (std.mem.eql(u8, a, "--no-save")) {
            g_app.no_save = true;
        } else if (std.mem.eql(u8, a, "--hold")) {
            g_app.hold = true;
        } else if (std.mem.eql(u8, a, "--debug-events")) {
            g_app.debug_events = true;
        } else if (std.mem.eql(u8, a, "--debug-images")) {
            g_app.debug_images = true;
        } else if (std.mem.eql(u8, a, "--config") and n + 1 < argc) {
            n += 1;
            const v = std.mem.span(@as([*:0]const u8, @ptrCast(argv_raw[@intCast(n)])));
            if (g_app.config_path) |old| g_app.allocator.free(old);
            g_app.config_path = g_app.allocator.dupe(u8, v) catch null;
            // Every later re-read (reload_config, SIGUSR1, the file
            // watcher) must go to the same file this flag names.
            @import("ui/winconfig.zig").setConfigPathOverride(g_app.config_path);
        }
    }

    // A `sketerm files [spec]` forwarded into the running FILE-MANAGER
    // instance: remember the requested location so activate opens it
    // there. Only this identity ever grows a browser window from
    // the command line -- a terminal instance is left alone.
    if (g_app.mode == .files) {
        const args = g_app.allocator.alloc([]const u8, @intCast(argc)) catch return 1;
        defer g_app.allocator.free(args);
        for (0..@intCast(argc)) |index| {
            const raw = argv_raw[index] orelse break;
            args[index] = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
        }
        const cwd_raw = c.g_application_command_line_get_cwd(cmdline);
        const cwd: ?[]const u8 = if (cwd_raw != null) std.mem.span(@as([*:0]const u8, @ptrCast(cwd_raw))) else null;
        if (g_app.files_request) |*old| old.deinit();
        g_app.files_request = files_entry.collect(g_app.allocator, args, cwd) catch |err| {
            g_app.files_request = null;
            c.g_application_command_line_printerr_literal(cmdline, filesRefusal(err));
            return 1;
        };
    } else if (g_app.mode == .editor) {
        const args = g_app.allocator.alloc([]const u8, @intCast(argc)) catch return 1;
        defer g_app.allocator.free(args);
        for (0..@intCast(argc)) |index| {
            const raw = argv_raw[index] orelse break;
            args[index] = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
        }
        const cwd_raw = c.g_application_command_line_get_cwd(cmdline);
        const cwd: ?[]const u8 = if (cwd_raw != null) std.mem.span(@as([*:0]const u8, @ptrCast(cwd_raw))) else null;
        if (g_app.editor_request) |*old| old.deinit();
        g_app.editor_request = editor_app.collect(g_app.allocator, args, cwd) catch |err| {
            g_app.editor_request = null;
            var message: [192:0]u8 = undefined;
            const text = std.fmt.bufPrintSentinel(&message, "sketerm: cannot open Editor documents: {s}\n", .{@errorName(err)}, 0) catch
                "sketerm: cannot open Editor documents\n";
            c.g_application_command_line_printerr_literal(cmdline, text.ptr);
            return 1;
        };
    } else if (g_app.mode == .web) {
        // A forwarded `sketerm web <url>` into the running browser
        // identity: remember the addresses so activate opens a window
        // on them. A terminal instance is left alone.
        const args = g_app.allocator.alloc([]const u8, @intCast(argc)) catch return 1;
        defer g_app.allocator.free(args);
        for (0..@intCast(argc)) |index| {
            const raw = argv_raw[index] orelse break;
            args[index] = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
        }
        if (web_app.collect(g_app.allocator, args) catch null) |parsed| {
            var req = parsed;
            // Same refusal as the first instance's: a route outside
            // the grammar opens nothing, on the invoker's stderr.
            if (req.bad_route) |bad| {
                var msg: [512]u8 = undefined;
                const line = std.fmt.bufPrintSentinel(&msg, "sketerm web: --route {s}: expected {s}\n", .{ bad, web_app.ROUTE_GRAMMAR }, 0) catch "sketerm web: bad --route\n";
                c.g_application_command_line_printerr(cmdline, "%s", line.ptr);
                req.deinit();
                return 2;
            }
            if (g_app.web_request) |*old| old.deinit();
            g_app.web_request = req;
        }
    } else if (g_app.mode == .viewer) {
        const args = g_app.allocator.alloc([]const u8, @intCast(argc)) catch return 1;
        defer g_app.allocator.free(args);
        for (0..@intCast(argc)) |index| {
            const raw = argv_raw[index] orelse break;
            args[index] = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
        }
        const cwd_raw = c.g_application_command_line_get_cwd(cmdline);
        const cwd: ?[]const u8 = if (cwd_raw != null) std.mem.span(@as([*:0]const u8, @ptrCast(cwd_raw))) else null;
        if (viewer.collect(g_app.allocator, args, cwd)) |batch| {
            if (g_app.viewer_batch) |*old| old.deinit();
            g_app.viewer_batch = batch;
        } else |err| {
            if (g_app.viewer_batch) |*old| old.deinit();
            g_app.viewer_batch = null;
            var message: [192:0]u8 = undefined;
            const text = std.fmt.bufPrintSentinel(&message, "sketerm: cannot open Viewer resources: {s}\n", .{@errorName(err)}, 0) catch
                "sketerm: cannot open Viewer resources\n";
            c.g_application_command_line_printerr_literal(cmdline, text.ptr);
            return 1;
        }
    }

    // `sketerm play <file.cast> ...`: queue cast-playback windows for
    // this activate. Terminal identity (no suffix), so a forwarded
    // invocation opens its window in the running instance.
    if (g_app.mode == .terminal and argc >= 2) {
        const first = argv_raw[1];
        if (first != null and std.mem.eql(u8, std.mem.span(@as([*:0]const u8, @ptrCast(first))), "play")) {
            const cwd_raw = c.g_application_command_line_get_cwd(cmdline);
            const cwd: ?[]const u8 = if (cwd_raw != null) std.mem.span(@as([*:0]const u8, @ptrCast(cwd_raw))) else null;
            var specs: std.ArrayList([]u8) = .empty;
            var n2: usize = 2;
            while (n2 < @as(usize, @intCast(argc))) : (n2 += 1) {
                const raw = argv_raw[n2] orelse break;
                const arg = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
                if (arg.len == 0 or arg[0] == '-') continue;
                const owned = resolvePlaySpec(g_app.allocator, arg, cwd) catch continue;
                specs.append(g_app.allocator, owned) catch {
                    g_app.allocator.free(owned);
                    continue;
                };
            }
            if (specs.items.len == 0) {
                specs.deinit(g_app.allocator);
                c.g_application_command_line_printerr_literal(cmdline, "usage: sketerm play <file.cast>\n");
                return 1;
            }
            freePlaySpecs();
            g_app.play_specs = specs.toOwnedSlice(g_app.allocator) catch null;
        }
    }

    if (saw_toggle) {
        // Activate the toggle action if a window already exists; if
        // we are the primary and no window yet, fall through to
        // activate so the first --toggle launches and shows.
        const has_window = c.g_application_get_is_registered(app) != 0 and Window.any() != null;
        if (has_window) {
            c.g_action_group_activate_action(@ptrCast(app), "toggle", null);
            return 0;
        }
    }

    // No --toggle (or first run): proceed with the normal activate
    // path so the window is created.
    c.g_application_activate(app);
    return 0;
}

fn onToggleAction(_: *c.GSimpleAction, _: ?*c.GVariant, _: ?*anyopaque) callconv(.c) void {
    if (Window.dropdown) |win| return win.toggleQuake();
    // It was closed, and the others are ordinary windows: this makes a new one.
    const beside = Window.any() orelse return;
    const win = Window.initWithConfig(g_app.allocator, c.gtk_window_get_application(@ptrCast(beside.app_window)), beside.config.clone(g_app.allocator) catch null, true) catch |err| {
        std.debug.print("sketerm: window failed: {s}\n", .{@errorName(err)});
        return;
    };
    fillFirstWindow(win) catch |err| {
        std.debug.print("sketerm: window failed: {s}\n", .{@errorName(err)});
        return win.destroyToplevel();
    };
    win.present();
}

/// What a window of this program has in it when nothing else was asked for.
fn fillFirstWindow(win: *Window) !void {
    switch (g_app.mode) {
        .files => try win.newBrowserTabFromReveal(null, null, null),
        .web => try win.openWebTabs(&.{}, null),
        else => try win.newShellTab(null),
    }
}

fn onActivate(app: ?*c.GtkApplication, _: ?*anyopaque) callconv(.c) void {
    // Make the bundled symbolic icons (sketerm-split-*-symbolic) resolvable.
    // Installed builds find them under /usr/share/icons/hicolor (a default
    // search path); for `zig build run` the CWD is the repo root, so add
    // data/icons too. A non-existent path is harmless.
    if (c.gdk_display_get_default()) |display| {
        // GtkGLArea supplies GL textures. Compositing them with Vulkan can
        // download pane pixels on the UI thread and upload them again. Set
        // GSK's per-display preference before the first window is realized;
        // unlike setting GSK_RENDERER, this won't affect apps run in a pane.
        const obj: *c.GObject = @ptrCast(@alignCast(display));
        if (builtin.os.tag == .linux and (g_app.mode == .terminal or g_app.mode == .editor) and
            c.getenv("GSK_RENDERER") == null and c.g_object_get_data(obj, "gsk-renderer") == null)
        {
            // GTK 4.14 called its modern OpenGL renderer "ngl".
            const renderer: [*:0]const u8 = if (c.gtk_get_minor_version() < 18) "ngl" else "gl";
            c.g_object_set_data(obj, "gsk-renderer", @ptrCast(@constCast(renderer)));
        }

        const theme = c.gtk_icon_theme_get_for_display(display);
        c.gtk_icon_theme_add_search_path(theme, "data/icons");
        @import("ui/adwstyle.zig").install();
        @import("ui/iconguard.zig").install();
    }

    if (g_app.mode == .editor) {
        var req = takeEditorRequest();
        defer req.deinit();
        const EditorWindow = @import("ui/editorwin.zig").EditorWindow;
        const first = EditorWindow.find(app) == null;
        if (first and restart.openEditors(g_app.allocator, app) and req.specs.len == 0) return;
        // Documents named on a repeat launch join the window that is
        // already open, the way one editor behaves; only a bare launch
        // or an explicit --new-window makes another.
        if (req.specs.len > 0 and !req.new_window) {
            if (EditorWindow.find(app)) |existing| {
                existing.openMore(req);
                return;
            }
        }
        _ = EditorWindow.open(g_app.allocator, app, req) catch |err|
            std.debug.print("sketerm: editor window failed: {s}\n", .{@errorName(err)});
        return;
    }

    if (g_app.mode == .viewer) {
        var batch = takeViewerBatch();
        const first = c.gtk_application_get_windows(app) == null;
        if (first and restart.openViewers(g_app.allocator, app) and batch.specs.len == 0) return batch.deinit();
        if (@import("ui/viewer.zig").ViewerWindow.open(g_app.allocator, app, batch, .{})) |_| {
            // Ownership moved into the window.
        } else |err| {
            batch.deinit();
            std.debug.print("sketerm: viewer window failed: {s}\n", .{@errorName(err)});
        }
        return;
    }

    // `sketerm play`: cast-playback windows only — never a terminal
    // window of their own, whether or not one already exists.
    if (takePlaySpecs()) |specs| {
        defer {
            for (specs) |s| g_app.allocator.free(s);
            g_app.allocator.free(specs);
        }
        for (specs) |spec| {
            _ = @import("ui/castview.zig").CastView.open(g_app.allocator, app, spec) catch |err|
                std.debug.print("sketerm play: could not open '{s}': {s}\n", .{ spec, @errorName(err) });
        }
        return;
    }

    // Launching an already-running identity again = one more window,
    // the normal GApplication behaviour. A folder or an address that
    // comes along goes to the window that is open.
    if (Window.any()) |beside| {
        if (g_app.mode == .files) {
            var req = takeFilesRequest();
            defer req.deinit();
            const spec: ?[]const u8 = if (req.specs.len > 0) req.specs[0] else null;
            const opened = if (req.joins()) beside.openFolder(spec.?, req.reveal) else if (beside.openFilesWindow(spec, req.reveal)) |_| {} else |err| err;
            opened catch |err| std.debug.print("sketerm: the file manager could not open it: {s}\n", .{@errorName(err)});
        } else if (g_app.mode == .web) {
            var req = takeWebRequest();
            defer req.deinit();
            const opened = if (req.urls.len != 0) beside.openWebLinks(req.urls, req.route) else if (beside.openWebWindow(&.{}, req.route)) |_| {} else |err| err;
            opened catch |err| std.debug.print("sketerm: the browser could not open it: {s}\n", .{@errorName(err)});
        } else {
            _ = beside.openShellWindow() catch |err|
                std.debug.print("sketerm: window failed: {s}\n", .{@errorName(err)});
        }
        return;
    }

    // Honour --config path if provided, otherwise let Window.init use
    // the default XDG-search loader.
    const Config = @import("config.zig").Config;
    const cfg_override: ?Config = if (g_app.config_path) |p|
        Config.loadWithOverride(g_app.allocator, p)
    else
        null;
    // The file manager never touches the terminal's saved layout:
    // last.json / default.json belong to the terminal identity. So files
    // mode neither saves nor restores a layout; its own state (per-folder
    // view memory, registers, saved queries) is the browser's, and
    // persists already. The browser keeps its session in its own file.
    const winsession = @import("ui/winsession.zig");
    const layout_mod = @import("layout.zig");
    const terminal = g_app.mode == .terminal;
    const resumed: ?layout_mod.Session = if (g_app.layout_path == null) restart.take(g_app.allocator) else null;
    const last: winsession.Last = if (resumed) |session| .{ .session = session } else if (terminal and g_app.restore and g_app.layout_path == null) blk: {
        const path = layout_mod.defaultSavePath(g_app.allocator) catch break :blk .none;
        defer g_app.allocator.free(path);
        break :blk .read(g_app.allocator, path);
    } else .none;
    defer last.deinit();
    const window = Window.initWithConfig(g_app.allocator, app, cfg_override, last.dropdown()) catch |err| {
        std.debug.print("sketerm: window init failed: {s}\n", .{@errorName(err)});
        return;
    };
    window.debug_events = g_app.debug_events;
    window.debug_images = g_app.debug_images;
    window.hold_override = g_app.hold;
    if (terminal and !g_app.no_save) winsession.keep(g_app.allocator);

    var loaded = false;
    var shown = false;
    if (resumed) |session| {
        const restored = restart.open(window, session);
        loaded = restored.first;
        shown = restored.shown;
    } else if (!terminal) {
        // no layout in files/web mode -- see above
    } else if (g_app.layout_path) |path| {
        loaded = window.loadLayoutFromPath(path) catch false;
    } else if (g_app.restore) {
        const restored = last.open(window);
        loaded = restored.first;
        shown = restored.shown;
    } else {
        // No explicit flag: try the user's saved default.json. Silent
        // no-op when the file isn't there (fresh install).
        loaded = window.loadDefaultLayoutIfPresent() catch false;
    }

    if (g_app.mode == .files) {
        // The browser tab IS the window's content: no stray shell tab.
        var req = takeFilesRequest();
        defer req.deinit();
        const first: ?[]const u8 = if (req.specs.len > 0) req.specs[0] else null;
        const opened = if (!loaded) window.newBrowserTabFromReveal(null, first, req.reveal) else if (first) |spec| window.openFolder(spec, req.reveal) else {};
        opened catch |err| {
            std.debug.print("sketerm: files tab failed: {s}\n", .{@errorName(err)});
            return;
        };
    } else if (g_app.mode == .web) {
        // The web tabs ARE the window's content: no stray shell tab.
        var req = takeWebRequest();
        defer req.deinit();
        const websession = @import("ui/websession.zig");
        const restored = if (resumed != null and !g_app.no_save) blk: {
            websession.resumed(g_app.allocator);
            break :blk loaded;
        } else !g_app.no_save and websession.start(g_app.allocator, window);
        if (!restored or req.urls.len > 0) window.openWebTabs(req.urls, req.route) catch |err| {
            std.debug.print("sketerm: web tab failed: {s}\n", .{@errorName(err)});
            return;
        };
    } else if (!loaded) {
        window.newShellTab(null) catch |err| {
            std.debug.print("sketerm: spawn first tab failed: {s}\n", .{@errorName(err)});
            return;
        };
    }

    // Restored windows are on the screen already, in their own order.
    if (!shown) window.present();
    if (g_app.mode == .terminal) @import("ui/machinewatch.zig").start(g_app.allocator, app.?);
}

/// Take the pending `sketerm files [spec]` request OUT of the app
/// state: ownership moves to the caller (which frees it), so a later
/// invocation with no spec cannot inherit this one's.
fn takeFilesRequest() files_entry.Request {
    const req = g_app.files_request orelse return .{ .allocator = g_app.allocator };
    g_app.files_request = null;
    return req;
}

fn takeWebRequest() web_app.Request {
    const req = g_app.web_request orelse return web_app.Request.empty(g_app.allocator);
    g_app.web_request = null;
    return req;
}

fn takeEditorRequest() editor_app.Request {
    const req = g_app.editor_request orelse return editor_app.Request.empty(g_app.allocator);
    g_app.editor_request = null;
    return req;
}

/// Resolve one `sketerm play` argument: host:/path specs pass through,
/// relative local paths resolve against the invoking cwd.
fn resolvePlaySpec(allocator: std.mem.Allocator, arg: []const u8, cwd: ?[]const u8) ![]u8 {
    const loc = @import("filebrowser/paths.zig").parseSpec(arg);
    if (loc.host != null or !loc.current_host) return allocator.dupe(u8, arg);
    if (loc.path.len > 0 and (loc.path[0] == '/' or loc.path[0] == '~'))
        return allocator.dupe(u8, loc.path);
    const base = cwd orelse ".";
    if (std.mem.eql(u8, base, "/")) return std.fmt.allocPrint(allocator, "/{s}", .{loc.path});
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, loc.path });
}

fn takePlaySpecs() ?[][]u8 {
    const specs = g_app.play_specs;
    g_app.play_specs = null;
    return specs;
}

fn freePlaySpecs() void {
    if (g_app.play_specs) |specs| {
        for (specs) |s| g_app.allocator.free(s);
        g_app.allocator.free(specs);
    }
    g_app.play_specs = null;
}

fn takeViewerBatch() viewer.Batch {
    const batch = g_app.viewer_batch orelse return viewer.Batch.empty(g_app.allocator);
    g_app.viewer_batch = null;
    return batch;
}

/// What was asked for and never opened: all of it when another program did.
fn releaseRequests() void {
    if (g_app.viewer_batch) |*batch| batch.deinit();
    g_app.viewer_batch = null;
    freePlaySpecs();
    if (g_app.editor_request) |*req| req.deinit();
    g_app.editor_request = null;
    if (g_app.web_request) |*req| req.deinit();
    g_app.web_request = null;
    var files = takeFilesRequest();
    files.deinit();
}

fn onShutdown(app: ?*c.GApplication, _: ?*anyopaque) callconv(.c) void {
    secondstart.beginClose();
    secondstart.holdForTest();
    const gtk_app: ?*c.GtkApplication = @ptrCast(@alignCast(app));
    // While the windows still tell what they show.
    @import("ui/machinewatch.zig").stop();
    const journal = @import("ui/editorjournal.zig");
    // A window still up here was never asked about its unsaved files.
    journal.keep_unsaved = true;
    // SIGTERM quits the application without closing its standalone
    // windows. Their destroy and finalize handlers own all view state.
    if (g_app.mode == .editor or g_app.mode == .viewer) {
        while (c.gtk_application_get_windows(gtk_app)) |head| {
            c.gtk_window_destroy(@ptrCast(@alignCast(head.*.data)));
        }
        if (g_app.mode == .editor) return;
    }
    if (g_app.mode == .viewer) {
        @import("ui/hostmount.zig").shutdownAll();
        return;
    }
    @import("ui/websession.zig").finish();
    @import("ui/winsession.zig").finish();
    while (Window.any()) |w| shutdownWindow(w);
    // Closed by their user, dirty files included: GTK does not list them any
    // more, and the idle that frees them will not run.
    journal.keep_unsaved = false;
    Window.flushTeardowns();
    if (Window.control) |server| server.deinit();
    Window.control = null;
    @import("ui/webstore.zig").shutdown();
    // After the windows: a FUSE mount can still be serving a file an
    // application opened from a pane, and the panes are what own those
    // opens. A crash instead leaves the next start's sweep to clean up.
    @import("ui/hostmount.zig").shutdownAll();
}

fn shutdownWindow(w: *Window) void {
    w.detachWindowSignals();
    // Let page-detached release tab trees and widget-owned contexts
    // while their Window and its pane registry are still valid.
    w.destroyToplevel();
    w.deinit();
}
