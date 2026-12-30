# CLAUDE.md

Rules for Claude Code and other assistants in this repository.

**Before you change anything in a folder, read its `CLAUDE.md` and those of the folders above
it.** Only Claude Code's own Read shows them by itself: nib's tools, grep and the shell do not.
These folders have one: `src/filebrowser`, `src/grid`, `src/ipc`, `src/lsp`, `src/mux`,
`src/render`, `src/ui`, `src/ui/browser`, `src/web`.

This file holds what is expensive to break. A new rule for one folder goes in that folder's file,
new detail in `docs/` (for ipc, mux and web in `docs/internals/`): a `CLAUDE.md` is read in full
every time. Wrap both under 100 columns (tools cut long lines).

## Project

`sketerm` is a native GTK4 terminal emulator written from scratch in Zig. No vendored terminal
cores, no wrapper crates: parser, screen, atlas and renderer are all in-tree.

Three binaries ship: `sketerm` (the GUI and its subcommands), `sketerm-mux` (the session daemon)
and `sketerm-webengine` (the optional CEF browser helper: the ONLY one that links CEF, in its own
process for crash isolation). The headless release bundle adds `sketerm-mcp`, the MCP server
without GTK (`zig build mcp-standalone`). `sketerm-web` and `sketerm-files` are not binaries but
argv0 identity hardlinks to the GUI.

- **`sketerm-mux` links libc only.** Never hard-link GTK/GLib/freetype, EGL/GLES/libdrm,
  gdk-pixbuf, libopus or a video codec (x264, SVT-AV1, libavcodec: all dlopen'd) into it. All it
  imports stays free of GTK and GLib: `src/mux`, `src/parser`, `src/grid`, `src/config.zig`, and
  parts of `src/ipc`, `src/web`, `src/editor` and `src/lsp`. Run `ldd` on it after touching its
  dependency graph; `zig build mux-portable` is the musl check.
- Tree-sitter grammars are downloaded by the build and never committed. What links what:
  `docs/building.md`.

## Toolchain pin

Zig **0.16.x or 0.17.x**: write code that compiles on BOTH. `docs/building.md` has the
std-library quirks, the two codegen profiles, C headers and the build API; read it before
touching `build.zig`, or when a std call you remember does not exist. What bites most:

- **Format with 0.16's `zig fmt`, never 0.17's**: 0.17's rewrites `@intFromEnum`/`@enumFromInt`
  to builtins 0.16 does not have.
- No `**` repetition: `@as([n]T, @splat(v))`, and for a string `&@as([n:0]u8, @splat('x'))`. Keep
  the `:0`: without it the code compiles and C reads past the end.
- Reflection goes through `src/util/reflect.zig`. `std.fmt.bufPrintSentinel`,
  `allocator.dupeSentinel` and `std.ascii.findIgnoreCase` are the spellings both versions have.
  What `@hasDecl` probes must be `pub`.
- Sockets, files and environment go through libc (`@import("c.zig").c`), time through
  `src/util/clock.zig`, a lock through `src/util/spinlock.zig`. An environment variable is
  removed only with `env.unset`.
- No `@cImport`: headers go in `vendor/cimport_root.h`, and for the mux side ALSO in
  `vendor/cimport_core.h`. Grep `.zig-cache/o/*/cimport_root_fixed.zig`
  (`cimport_core_fixed.zig`) for a C symbol before using it.
- `errdefer` in a function that cannot return an error compiles and never runs. When
  `lint-errdefer` flags one, give the function an error return; don't delete the `errdefer`.
- What ships is `ReleaseFast`: `std.debug.assert` checks nothing there.

## Build / run / test

`zig build --help` lists every step. How the tests, rigs and coverage work: `docs/testing.md`.

**Run what the change touches, not everything.** `smoke-e2e`, `smoke-mcp` and `smoke-web` run as
parts, four side by side, each with a daemon and a window of its own:

```bash
zig build test -Dtest-filter=grid.screen                 # one file's unit tests, in seconds
SKETERM_SMOKE_E2E=FILES,EDITOR_OPS zig build smoke-e2e   # parts whose names begin so
SKETERM_SMOKE_E2E=rest zig build smoke-e2e               # only what did not pass last time
SKETERM_SMOKE_MCP=WEB zig build smoke-mcp                # the same for smoke-mcp and smoke-web
```

The names are in each rig's `SUITE`; a part's output is `zig-out/<rig>/<PART>.log`.

**Before a branch lands: `python3 dist/round.py`** (or `zig build round`), the unit tests, every rig
and both Zigs side by side on 12 threads. It FAILS above 10 minutes. `rest` repeats what did not
pass, `--changed` runs only what the change can touch, `e2e/FILES mux` the parts named so. Never
start the rigs one after the other instead. A new rig goes into `src/smoke_rigs_*.zig` and `RIGS`
of `dist/round.py`.

- **A new test file belongs in BOTH roots**, `src/tests.zig` and `src/tests_core.zig`. Only what
  needs the GUI (`ui/`, `render/` and a few listed files) is in `tests.zig` alone, and CEF-typed
  code in `src/webengine.zig` alone. A gate fails the build otherwise.
- Tests run beside each other and beside other trees: a name in `/tmp` holds the pid or comes
  from `pathz.TempDir`.
- A new rig stage gets a part, or a place in one. Its waits go through `src/smoke/patience.zig`:
  a fixed pause followed by ONE look fails on a busy machine. A small new rig with a window
  starts from `src/smoke/guirig.zig`.
- Before a test goes, put the fault it was for into the code and see another test fail.

## Architecture (read `docs/architecture.md` for full detail)

- **The GUI is always a mux client.** Every terminal, local OR remote, is a session owned by the
  `sketerm-mux` daemon, which does the PTY read and the parse. The GUI owns no PTY and has no
  parser or worker thread per pane: `Terminal` is `initRemote` only, applies parsed EVENTS to
  `Screen` and swaps the grid on a SNAPSHOT. Closing a tab kills its session; a crashed GUI
  leaves it running. The old in-process path (worker thread, ring, cross-thread wakeup) was
  removed; don't reintroduce it.
- **Threading rule: never block the GLib main loop.** All GTK/GDK/GL/Screen/ImageStore state
  lives on the main thread; the daemon socket is non-blocking and watched. The one exception is a
  short-lived **detached** worker for blocking IO or a long parse that touches none of that
  state. It hands back through `g_idle_add`, and ONLY the idle handback frees the job, so a
  cancelled worker can never race its own teardown. A worker that needs GTK is a bug, not a
  pattern to copy. `docs/lifecycle.md`, "Threads", lists them; add a new one there.
- **`DrainHandle` is a weak terminal identity.** Deferred work keeps the token, never a
  `*Terminal`. Only the GUI thread registers, resolves or retires one; `resolve()` returns null
  for a stale one. For GLib data use `userData()`/`resolveUser()`, never a pointer cast
  (`docs/lifecycle.md`, "Deferred callbacks and liveness").
- **The tab/pane tree (`src/ui/tree.zig`) is plain Zig data and the widgets are its view.** Every
  widget-tree mutation updates the model in the same function.
- **`Cell` stays 8 bytes flat**; heavy data lives in side tables on `Screen`. What names display
  rows or line ids has to follow its text when lines scroll, reflow or a snapshot lands
  (`src/grid/CLAUDE.md`).
- **Rendering**: reparenting destroys a pane's GL context, so every realize may be a re-realize.
  Shaders carry no `#version`/`precision` line. After an atlas rebuild call
  `surface.onAtlasRebuilt()` (`src/render/CLAUDE.md`).
- **Pane-level settings are `ProfileSettings` bundles.** Resolve a pane's with
  `Config.profileSettings(name)`, never with field-by-field profile-vs-global fallbacks. Config
  slices live in an arena that `applyConfigChange` replaces: re-point what holds one in that loop
  (`src/ui/CLAUDE.md`).
- **Platform layer.** A Linux-vs-macOS primitive that more than one module needs lives in
  `src/util/platform.zig` (exe path, wakeup, runtime dir, cloexec sockets); only what belongs to
  one feature (inotify vs kqueue in `mux/fsserve.zig`) switches on the OS where it is.
  `zig build mux-portable -Dportable-target=aarch64-macos` is the cross-compile check; keep it
  green. **A green macOS build is not a working one**: run the smoke rigs there
  (`docs/macos.md`).

One home per logic, because each HAD been written twice: colours and line decorations in
`src/render/style.zig`, browser frames in `src/ui/webframe.zig`, key bindings in
`src/ui/input.zig` (`matchWithDefaults`, `actionKey`), actions in `src/ui/commandcat.zig`,
delayed writes in `src/ui/debounce.zig`, paths in `src/util/pathz.zig` (`makeParentDirs`), GTK
user-data in `src/util/cast.zig`.

## Subsystem guidance

These hold whether or not you read the folder's file; each was learned by breaking it. The
reference behind them is `docs/internals/{ipc,mux,web}.md`, indexed by section title at the end
of the folder's file: read the sections that cover the code you are about to change.

- **`src/ipc`** (remote control, MCP server, appdrive/termdrive, browser tools)
  - MCP responses stay newline-free (NDJSON framing).
  - Every appdrive/termdrive connection is NON-BLOCKING with deadline recvs; never plain
    `recvFrame`/`recvExpect` on an MCP path.
  - Never always-stream native frames to MCP clients: the backlog cap is what keeps screenshots
    current on busy apps.
  - `resolveSocket` must skip `mux.sock`.
  - A new server-side capability (lane, backend, mode, optional dependency) is a `capabilities`
    fact in the SAME commit, schema included; consumers must never have to fingerprint behaviour.
  - A held certificate error is ANSWERED by every client and reported as a `cert` fact: headless
    fails closed (`accept_cert` opts one fingerprint in), the GUI asks its user. A dropped
    `ev_cert_error` is a load that hangs forever.
- **`src/mux`** (daemon, wire protocol, transports, app forwarding, audio, displays)
  - The wire carries **parsed events, never re-encoded escape sequences**; FrameType/EventTag
    bytes are append-only.
  - The `child_pid <= 0` guard in `Pty.reap`/`Pty.closeAndReap` stays: without it `waitpid(-1)`
    reaps another session's child.
  - Any process hosting a `Daemon` must answer `--keep` (display keepers are spawned as its own
    `/proc/self/exe`).
  - The broker↔worker channel is `platform.controlSocketpair`, NOT a raw `socketpair` (Darwin has
    no AF_UNIX SEQPACKET). A closed peer reads as -1 there, so "channel gone" is `n <= 0`, never
    `n == 0`.
  - Every autostart path runs `relisten.reclaim` first. It signals ONLY a daemon holding a live
    `mux-daemons/<pid>.json` record: an older orphan holds the user's shells and must never be
    signalled or killed.
- **`src/web`** (the CEF helper; `src/ui/webface.zig`'s header is its GUI-side counterpart)
  - Startup order is fixed: `LD_PRELOAD` re-exec, `cef_api_hash` FIRST, our own argv parsed
    BEFORE `cef_execute_process` (Chromium rewrites the argv block in place), same argv to
    execute AND initialize.
  - Only `--ozone-platform=wayland` gives dma-buf frames; a headless run proves nothing about the
    GPU path.
  - CEF paces itself; external begin frames cost a constant ~30 ms of input latency and must not
    become the default again.
  - Frames are `GdkTexture`s in GTK's scene graph, never a `GtkGLArea` (its integer scale factor
    resamples twice on fractional displays).
  - A blocking-webRequest decision is answered by the extension's background page INSIDE the
    helper, never routed to the GUI or over the mux wire. Every held request is answered on every
    exit, and the deadline fails OPEN.
- **`src/ui/browser`** with `src/filebrowser` (the file browser)
  - The GUI never touches the disk: every file op goes to the daemon.
  - `renderList` splices a WINDOW, never the whole store per delta (that ate clicks and flickered
    hover). A content mutation outside the delta path MUST call `tab.noteChangedFull`, or rows
    show stale cells.
- **`src/lsp`** (the editor's language-server client, `docs/lsp.md`)
  - Everything there is GTK-free and in BOTH test roots; the GTK and GLib side is
    `src/ui/editorlsp*.zig`.
  - LSP `character` is UTF-16 code units: never index a rope with one, go through
    `lsp/position.zig`.
  - `didChange` ranges are captured PRE-edit and queued DESCENDING by offset. Responses are
    revision-stamped and dropped when stale; a missing server degrades silently.
- **`src/machines`** and its windows (`docs/computers.md`; rules in `src/ui/CLAUDE.md`): looking
  at other computers must never cost a login, and closing a WINDOW must not forget a session: a
  logout closes every window first.

## Memory ownership

Widget lifetimes in full, with worked examples: `src/ui/CLAUDE.md`.

- Long-lived state uses the process allocator each `main` creates from `src/util/gpa.zig` (libc
  malloc in release builds, the leak-checking `DebugAllocator` in the dev profile). Never name
  `std.heap.DebugAllocator` in a shipped binary: with its checks compiled out it still never
  reuses a slot. The daemon also calls `gpa.returnLargeBuffers()`, or every worker keeps its
  largest attach snapshot resident.
- An `Event`'s OSC/APC/DCS body is a heap slice the event owns; whoever applies or sends it frees
  it with `Event.deinit`. There is no parse arena.
- **Three mechanisms stop a callback firing into freed user-data. Pick exactly ONE per
  allocation; they are not layers:**
  1. the widget owns the data (a `GDestroyNotify`, or `g_object_set_data_full`): preferred
     whenever the data may end with the widget;
  2. disconnect at teardown, only where a single choke point reaches it on EVERY path;
  3. a liveness fence, for idles, timers, socket replies and cross-thread handbacks.

  Don't combine 1 and 2 on one signal connection: the disconnect IS the free, and data meant to
  survive it is gone. Disconnecting in order to free is fine.
- **`Pane.severFaces()` is the single entry point before a pane's widgets are destroyed**, called
  by every path that does so. A new face is a `paneface.Faces` slot plus a line in `severFaces`,
  never code at the call sites.
- A struct that keeps a raw `GtkWidget*` past the widget tree's lifetime must OWN a reference to
  it.
- A heap context of a GTK signal carries its own `allocator` and passes a destroy callback:
  `cast.destroyCtx(T)` when it owns nothing else.
- **Unsaved editor text is dropped only after somebody was asked.** A new path that destroys an
  editor face uses `deferPaneDiscard`, `winfaces.paneDirtyCount` or `winfaces.closeToll`. With
  `editor_restore_session` the editor's own window asks only about what it could not write.
- **A file the USER owns is replaced through `pathz.resolveLinks`**, so a link
  (`~/.zshrc -> dotfiles/zshrc`) stays a link and its target gets the text. App-owned state keeps
  replacing whatever is at the path.

## Debugging tips

The user's real daemon and shells run on this machine. The first four rules protect them.

- **NEVER `pkill`/`killall`/`pgrep -f` on ANY "sketerm" name, including `pkill -x sketerm-mux`.**
  A by-name kill destroys the USER's real daemon and durable sessions (their running work). There
  is no safe `pkill` here. End a test instance by exact PID only: launch it under an isolated
  `XDG_RUNTIME_DIR`, note the GUI's pid at launch and kill just that; for its daemon, list
  read-only with `pgrep -x sketerm-mux` and kill ONLY the pid whose `/proc/<pid>/environ` contains
  YOUR isolated `XDG_RUNTIME_DIR=`. A daemon that looks abandoned may hold the user's shells. When
  unsure, leave it running.
- **ALWAYS isolate `XDG_RUNTIME_DIR`, `XDG_CONFIG_HOME` and `XDG_STATE_HOME`** (Preferences saves
  by itself and would overwrite the real config.conf) **and set `SKETERM_APP_ID`**, or
  GApplication uniqueness reuses a live instance. Do it before `display create`: that hands back
  the caller's `XDG_RUNTIME_DIR`, and with the real one the GUI joins the user's daemon. Unset a
  pane's `SKETERM_SOCKET`, `SKETERM_MUX_SOCKET`, `SKETERM_SESSION` and `SKETERM_PANE_ID`: they
  name the user's own.
- **Keep an isolated socket path SHORT**, like `/tmp/<short>/sketerm/mux.sock`. `sockaddr_un`
  caps at ~108 bytes; a daemon under a deep path fails to bind (`BadPath`) and the GUI then
  silently autostarts the INSTALLED daemon instead.
- **On macOS pass an explicit short `--socket`** and point the GUI at it: the runtime dir derives
  from the user's temp folder there, so isolated config and state alone reach the REAL daemon.
- **Headless GUI testing: sketerm is its own display. NEVER Xvfb, never `GDK_BACKEND=x11`, never
  xdotool.** X11 changes the code under test: GTK picks another input method there, and a run
  went green while dead keys were broken everywhere real. Use `sketerm-mux display create --name
  <n> --ttl <secs> --json --socket <isolated mux.sock>` and export the environment it returns
  (**never derive `wl-*` paths yourself**), with `GDK_BACKEND=wayland` and `DISPLAY` unset.
  **Attach a viewer BEFORE starting the GUI**, or nothing ever paints. `src/smoke/guirig.zig`
  does all of it; the recipe is in `docs/testing.md`, "Never Xvfb".
- A harness that starts a daemon out of process arms `lifetime.arm()` first
  (`src/util/lifetime.zig`), so the daemon ends with it however it dies.
- `zig build replay -- capture.bin [cols rows]` shows what raw PTY bytes do to the grid,
  `sketerm doctor` lists every sketerm process and tries every session, the daemon log is
  `$XDG_STATE_HOME/sketerm/mux.log` (`SKETERM_MUX_LOG=debug` for more): `docs/testing.md`,
  "Looking into a running system".

## Commit style

Gitmoji + scope + short subject (≤70 chars), then a 2-3 line body explaining why:
`🐛 prefs: free row-builder signal contexts via GDestroyNotify`. `🐛` bug fix · `✨` feature · `♻️`
refactor · `✅` tests · `📝` docs/SESSION. `docs/SESSION.md` is a running log of what landed; a
`📝 SESSION:` commit updates it after a sizable feature.

- **Design documents are never committed**: proposals stay untracked in the working tree.
- **The history is linear: there are NO merge commits, ever.** Earlier ones had to be rewritten
  out of the published history. Integrate with `git rebase` (or `git pull --rebase`, or
  `git cherry-pick`), never `git merge`. That includes parallel worktrees: a finished branch is
  rebased onto `master` and fast-forwarded. In a fresh clone set `git config pull.rebase true`
  and `git config merge.ff only`.
- **Commit messages carry no assistant trailers.** No `Co-Authored-By:` line for Claude or any
  other model, and no `Claude-Session:` URL, even when a tool's own instructions say to append
  one. The message ends at the last real sentence of the body.

## Packaging

`docs/packaging.md` has the detail, `docs/release.md` how a release is cut.

- `cd dist && ./install.sh` builds and installs (`--no-install` only builds). **Plain
  `makepkg -si` is a trap**: rebuilding the same commit installs NOTHING and leaves the old
  binary in place.
- **The version is `.version` in `build.zig.zon` and nowhere else.** A new option set in
  `build.zig` must carry `version`, or a target importing `src/version.zig` does not compile.
- `dist/stage.sh` is the one recipe for what a package holds; `dist/test-install.sh` tests it
  without root.
- Each mode is its own application identity: `StartupWMClass` in a desktop entry MUST stay equal
  to its app id. SVG icons are staged by glob, never by a list.
- `dist/PKGBUILD` has no `pkgver()` function: makepkg would write its answer into the file, which
  git then shows as changed after every build.
