# Testing strategy

Two unit-test roots, a set of conformance suites ported from other
emulators, headless GL render smokes, and end-to-end rigs that drive
the real GUI on sketerm's own compositor. Parser and grid
correctness is the top project risk; this document is how we contain
it.

Every step below is a real `zig build` step. `zig build --help`
lists all of them with their own descriptions - consult that rather
than a copy here, which will drift.

## Philosophy

- **Tests live next to the code.** Zig `test` blocks in the module
  they cover, plus dedicated `*_test.zig` files for the larger
  conformance suites. There is no separate `tests/` tree.
- **Conformance over invention.** The parser and screen suites are
  ported from kitty's `kitty_tests/*.py` and wezterm's
  `term/src/test/*.rs`, so a disagreement is a real disagreement
  with a shipped emulator rather than with our own assumptions.
- **Real byte streams for the hard cases.** `zig build replay`
  pushes a captured PTY stream through parser + Screen and dumps the
  grid, which is the fastest route from an "app X renders wrong"
  report to a diagnosis.
- **No mocks for GL.** The render smokes create a real surfaceless
  EGL context via Mesa and read pixels back.
- **No mocks for the GUI either.** The end-to-end rigs start a real
  sketerm against a real compositor. See *Never Xvfb* below.

## The two test roots

```bash
zig build test        # everything, GUI included
zig build test-core   # the GTK-free subset
```

- `src/tests.zig` imports every module containing `test` blocks.
  **A new test file must be added here or `zig build test` will not
  see it.**
- `src/tests_core.zig` is the GTK-free subset, built with the same
  lean dependency set as `sketerm-mux`. It exists because
  `zig build test` compiles the GUI: on a host whose GTK predates
  what the GUI calls into, the entire suite is unrunnable, daemon
  logic included.

**A new core-side test file belongs in BOTH roots.** Anything
reaching into `ui/` or `render/` belongs only in `tests.zig` -
putting it in `tests_core.zig` breaks the build for `mux-portable`
users.

**Root assignment is enforced, not trusted.** `dist/test-test-roots.sh` runs as a dependency of
`test`, `test-core`, `check-core` and `test-web`: it finds every `src/**.zig` carrying a `test`
block and fails the build unless the right roots import it: core modules by BOTH `tests.zig` and
`tests_core.zig`, `ui/`/`render/` and the listed GUI-dependency outliers by `tests.zig` only, and
CEF-typed code by `src/webengine.zig` (the `zig build test-web` root, which needs a CEF install)
and by neither other root. Duplicate imports fail too. So a test block in a module nobody imports
is a build error rather than a test that silently never runs, and a GTK-free exception under
`ui/` is one edit to that script's classification lists.

**Before landing, `zig build test check-core` is enough.** Every test of `test-core` also runs in
`test`; `check-core` only builds and links that root without GTK, which `test` cannot show.
`test-core` is for a machine without a recent GTK (Ubuntu 22.04 ships 4.6 vs the 4.16 required),
and for core work, where it is the quicker one.

**`test` and `test-core` run as four processes side by side**, every fourth test each
(`src/test_runner.zig` in front of the compiler's own runner; `-j` limits how many run at once).
A test therefore has three others beside it, and the runs of other trees: a name in `/tmp` holds
the pid or comes from `pathz.TempDir`. `XDG_RUNTIME_DIR` and `XDG_STATE_HOME` are a folder of the
process's own, there is no session bus, and shells a test starts write no history. The
`failed command` line of a failure names its `--share=2/4`; without `--listen=-` it runs that
share again.

On x86_64 Linux both steps deliberately use Zig's self-hosted x86
backend and linker: the monolithic roots then compile in seconds
instead of minutes. `-Dtest-llvm=true` switches to LLVM, for
production-codegen parity or a suspected compiler-specific failure.

`-Dtest-filter=TEXT` builds only the tests with TEXT in their name, which is `FILE.test.NAME`
with dots for slashes: `zig build test -Dtest-filter=grid.screen` runs one file's, in seconds
instead of minutes (the old-daemon check of `test-skew` is left out then).

## The whole round

```bash
python3 dist/round.py             # everything; `zig build round` is the same
python3 dist/round.py rest        # what did not pass last time
python3 dist/round.py --changed   # only what the change can touch
python3 dist/round.py e2e/FILES mux   # parts whose names begin so
python3 dist/round.py --list      # the names, with seconds, cores and memory of last time
```

One `zig build round-build` makes every program in one graph. The rigs are three programs there
(`src/smoke_rigs_{gui,core,web}.zig`, chosen by file name in `src/smoke/many.zig`), so what they
share is compiled once. A part starts as soon as its programs are built, the slowest of last time
first, while there is room: 12 processor threads of which three quarters may be busy, with the
work of others counted, 16 GB, a number of windows and browser helpers. Everything runs in one
systemd scope behind the user's programs and each part in a cgroup of its own, which measures it
and ends whatever it leaves running. Logs are in `zig-out/round/logs/`, the numbers of each part
in `zig-out/round/times.tsv`, and what the scheduler remembers in `~/.cache/sketerm/round/`.

**The round fails when it takes more than 10 minutes**, and prints the ten slowest parts each
time. There is no second try: a part that fails has failed, and `rest` runs it until it passes,
whichever call it failed in. A rig that fails on a busy machine has
a limit that is too short or looks once. A part that MEASURES time goes into `.alone` of its
`SUITE` and then runs with nothing beside it.

What runs once instead of twice, and why nothing is lost: `test-core` is only built, as every test
of it runs in `test`; Zig 0.16 looks at everything (`check-all`: the GUI, the daemon, the MCP
server, the browser helper, both test roots and all rigs) and writes no program, as a compile error
is all that Zig can find there that 0.17 does not; the portable daemon is built for musl and for
macOS in the same graph. A machine without Zig 0.16 fails the round, unless `--no-zig16` asks to
go without; then the last line says so.

A new rig goes into one of the three `smoke_rigs_*.zig` and into `RIGS` of `dist/round.py`; the
round refuses to start when one of the two is missing (`dist/test-round.py` tests that and
`rest`). `SUITE` is `pub`, or the round does not see the parts.

**`--changed` never guesses.** `dist/round.py --map` runs everything with `coverage.c` in every
program and writes down which part runs which function, with a hash of each (`dist/round_map.py`,
which also prints the coverage of all rigs together). Later the hashes of the tree are compared
with those, whatever git says, so an old map runs more and never less. A changed function brings
the parts that run it; a change outside of functions, everything that uses the file; the browser
helper, whose lines are not measured, every part that starts one; `build.zig`, `vendor/`, `data/`
and the like, everything. Unit tests always run. Make a new map when `--changed` runs too much.

## Coverage: which lines the tests run

`zig build coverage` (Linux x86-64 only) runs the unit tests and the window rig as they are, with
a library in them that marks every line at its first run, and prints a table per folder with the
largest files and functions nothing runs. It takes no special build and hardly more time than the
tests themselves, and says below its tables what it leaves out. `dist/coverage.py` and
`dist/coverage.c` are all of it; the output is in `zig-out/coverage/`.

```bash
zig build coverage -Dcoverage=unit         # the unit tests alone (with -Dtest-filter: one file's)
zig build coverage -Dcoverage=FILES,QUAKE  # parts of smoke-e2e
zig build coverage -Dcoverage=tests        # tests.txt: time and lines of each, and lines only it runs
# BEFORE.txt: a copy of lines.txt from before the tests changed
python3 dist/coverage.py lost BEFORE.txt zig-out/coverage/lines.txt
```

A line that ran is not a line that was checked. Before a test goes, put the fault it was for into
the code and see another test fail.

## Conformance suites

Ported suites, all reachable from both roots unless noted:

| File                                        | Covers                                    |
|---------------------------------------------|-------------------------------------------|
| `src/parser/conformance_test.zig`           | VT parsing, CSI/OSC dispatch              |
| `src/parser/screen_conformance_test.zig`    | Screen state after real sequences, wezterm's CSI corpus among them |
| `src/parser/multicell_conformance_test.zig` | wide chars, clusters                      |
| `src/parser/graphics_conformance_test.zig`  | Kitty/sixel/iTerm2 image protocols        |
| `src/parser/clipboard_conformance_test.zig` | OSC 52 paths                              |
| `src/grid/selection_conformance_test.zig`   | selection semantics                       |
| `src/grid/reflow_screen_test.zig`           | reflow across width changes               |
| `src/grid/image_pipeline_test.zig`          | parse -> placement -> store               |
| `src/ui/input_conformance_test.zig`         | key encoding (GUI root only)              |

`src/parser/test_harness.zig` is the shared shape: build a Screen of
known size, feed bytes, assert on observable state and on the
response bytes the screen wrote back to the PTY. Mirrors kitty's
`parse_bytes_dump` pattern.

**Regression discipline**: a parser or grid bug that gets fixed
gains a test in the matching suite.

## Headless GL smokes

Each creates a surfaceless EGL context (no display server needed),
renders, and reads pixels back:

| Step                            | What it proves                                     |
|---------------------------------|----------------------------------------------------|
| `zig build smoke-image`         | ImagePass + ImageStore put the right pixels on screen |
| `zig build smoke-cell`          | the instanced cell pipeline                        |
| `zig build smoke-transparency`  | background alpha                                   |
| `zig build smoke-editor`        | the editor text pipeline                           |
| `zig build smoke-gl-core`       | every shader compiles under desktop GL 3.3 core, i.e. the macOS path, on a Linux box |

`smoke-gl-core` is the cheap guard for the rule that shaders carry
no `#version` line of their own: `gl.zig` injects one per API, and a
shader that hardcodes a version breaks exactly one of the two
platforms.

## Daemon and protocol end-to-end

| Step                       | What it drives                                        |
|----------------------------|-------------------------------------------------------|
| `zig build smoke-mux`      | daemon lifecycle, wire protocol, sessions, peers and federation; the display, paste, panel-relay and ticket stages |
| `zig build smoke-broker`   | per-session workers: exit hold, crash isolation, post-mortem log, broker restart and adoption |
| `zig build smoke-udp`      | UDP transport and hole punching                       |
| `zig build smoke-fs`       | the mux file service                                  |
| `zig build smoke-fuse`     | the FUSE mount                                        |
| `zig build smoke-foreign`  | xdg-foreign cross-connection parenting                |
| `zig build smoke-mcp`      | MCP isolation and headless terminals                  |
| `zig build smoke-web`      | the CEF browser helper end to end                     |
| `zig build mux-portable`   | the musl cross-compile check for the daemon's dep graph |

`zig build smoke-web` needs CEF, which is opt-in: `zig build fetch-cef`
first.

## GUI end-to-end

| Step                       | What it drives                                          |
|----------------------------|---------------------------------------------------------|
| `zig build smoke-e2e`      | the real GUI: input, panes, layout restore, panels, editor, cast playback, dead keys |
| `zig build smoke-lsp-gui`  | the real editor against a real language server          |
| `zig build smoke-atspi`    | terminal-pane accessibility on a private a11y bus       |
| `zig build smoke-unit-screen` | the unit tests of `src/ui` with a screen: `zig build test` skips those that ask for `SKETERM_TEST_BROWSER_UI` and its like |
| `zig build smoke-a11y`     | macOS NSAccessibility round-trip (native macOS only)    |
| `zig build measure-web`    | browser latency and sharpness measurement               |

`smoke-e2e` runs with `SKETERM_VERIFY_TREE=1`, which cross-checks
the `Window.PaneTree` model against the GTK widget tree after every
mutation and aborts on divergence.

### Run the part, not the rig

Most rigs are made of parts, each with a daemon, a window and folders of
its own; four run side by side, and one that fails does not stop the
others. Their names are in each rig's `SUITE`, which `smoke/partlist.zig`
makes of a table (name, function); `smoke-lsp-gui` reads
`SKETERM_SMOKE_LSP_GUI`, and so on.

```bash
SKETERM_SMOKE_E2E=FILES,EDITOR_OPS zig build smoke-e2e   # names that begin so
SKETERM_SMOKE_E2E=rest zig build smoke-e2e               # what did not pass last time
SKETERM_SMOKE_MCP=WEB zig build smoke-mcp                # the same for every other one,
SKETERM_SMOKE_WEB=LOGIN,PAST zig build smoke-web         # and SKETERM_SMOKE_JOBS=2 for all
```

The output of a part is `zig-out/<rig>/<PART>.log`, its pictures are in
`zig-out/`. A part that waits does so through `src/smoke/patience.zig`,
never with one look after a fixed pause: that fails on a busy machine.
Before a click or a picture, `smoke/ctlsock.zig`'s `acted` waits until
the GUI has read all input, answered, and drawn a frame that began after
that (its `painted` command, there under `SKETERM_VERIFY_TREE` only).
A part should stay under half a minute. When one grows, look first at
what it waits out (a delay of the program that has a knob for tests, a
settle time, a program that starts), and then split it.
The rigs build the browser helper they use, so `zig build fetch-cef` is
all they need for the web parts.

### Never Xvfb

**sketerm is its own display.** Do not use Xvfb, do not set
`GDK_BACKEND=x11`, do not reach for xdotool. X11 changes the code
under test: `GtkIMMulticontext` resolves to `GtkIMContextSimple`
there, so IM and dead-key behaviour under Xvfb is not the behaviour
on any Wayland compositor advertising `zwp_text_input_manager_v3`.
An Xvfb run of smoke-e2e once went green while dead keys were broken
everywhere real. Any input- or compositor-related result from an X
session is untrustworthy.

The replacement is an external display session:

```bash
sketerm-mux display create --name <n> --ttl <secs> --json \
    --socket <isolated mux.sock>
```

which returns `{session, environment:{WAYLAND_DISPLAY,
XDG_RUNTIME_DIR, PULSE_SERVER, LIBGL_ALWAYS_SOFTWARE}}`. Export
that to the GUI, set `GDK_BACKEND=wayland`, unset `DISPLAY`, and
never derive `wl-*` paths yourself. The `XDG_RUNTIME_DIR` in it is
the caller's own (unless `--isolated`), so isolate that BEFORE
`display create`: with the real one the GUI joins the user's daemon.
`src/smoke/guirig.zig` does all
of this for a small rig (`src/smoke_columns.zig` is a short one that
starts from it), and `src/ipc/appdrive.zig` gives clicks, keys,
screenshots and pixel diffs from Zig; `sketerm mcp`'s app tools give
the same interactively. `src/smoke_e2e.zig` is the long form: private
daemon, `display create`, `appdrive.App.attachExisting`, GUI child,
`waitFirstWindow`.

Rig rules that cost real debugging time:

- **Attach a viewer BEFORE starting the GUI.** The compositor brain
  is client-side, so an unattended hub never configures the toplevel
  it is handed and nothing ever paints.
- **Isolate `XDG_RUNTIME_DIR`, `XDG_CONFIG_HOME` and `XDG_STATE_HOME`
  and set `SKETERM_APP_ID`.** Otherwise the GUI takes the user's
  daemon, prefs auto-save clobbers the real `config.conf` and
  GApplication uniqueness hands your test to a live instance.
- **Unset `SKETERM_SOCKET`, `SKETERM_MUX_SOCKET`, `SKETERM_SESSION`,
  `SKETERM_SESSION_ORIGIN_ID` and `SKETERM_PANE_ID`.** A shell in a
  sketerm pane hands them on, and they name the user's GUI, daemon and
  pane: a rig's pages once landed in the user's browsing history.
- **End the session by name and kill pids exactly.** `--ttl` is the backstop for what a crashed
  rig leaves behind.

### Dead keys

They are covered end to end (`deadKeyStage` in `src/smoke_e2e.zig`). Two things make it possible:
`sketerm-mux display create --kb-layout <name>` picks the session keymap (us/gb/fr/be/de), and
`appdrive.App.tapKeyCodes` injects raw evdev HARDWARE keycodes on the seat. Use `tapKeyCodes` for
anything with no codepoint of its own: `typeText`/`pressKey` go through `src/ipc/xkblayout.zig`,
which maps CHARACTERS and skips every dead keysym, so `^` is untypable through them. Evdev codes
are keymap-independent and the session keymap does the rest (BE: 26 = `dead_circumflex`, 18 =
`e`, i.e. xkb `<AD11>`/`<AD03>` minus the constant 8).

The stage runs a SECOND display session (a session's keymap is fixed at creation) and a SECOND
GUI instance, the latter deliberately WITHOUT `GTK_IM_MODULE=wayland`: that variable is what puts
the main instance's editor face on a GtkIMMulticontext, and on Wayland a multicontext resolves to
GTK's `wayland` IM module, which has no compose engine (see `src/ui/imhost.zig`). Composing is
`GtkIMContextSimple`'s job. So the two instances test different halves and neither is redundant:
the main one proves the IME/text-input-v3 path exists, the Belgian one proves `^`+`e` -> `ê` in
both the terminal pane and an editor tab. Do not add an X path to "cover" any of this: X would
test a different IM implementation.

### A harness that starts a daemon

One that starts it out of process arms `lifetime.arm()` first (`src/util/lifetime.zig`): a pipe
whose read end is published as `$SKETERM_MUX_LIFETIME_FD` and inherited by every descendant,
while only the harness holds the write end. `sketerm-mux` polls it and shuts down on EOF, so
every broker below the harness (the one it spawned, the one `sketerm mcp` or a GUI autostarted,
their workers) retires when the harness dies by ANY path, SIGKILL and panics included.
`platform.dieWithParent` on exec'd children stays as the SIGKILL backstop for a wedged daemon; a
forked child that does not exec must `dropWriteEnd()`.

### Isolation on macOS

It needs an explicit socket, not just XDG vars. On Darwin the runtime dir derives from `TMPDIR`,
so isolating `XDG_CONFIG_HOME`/`XDG_STATE_HOME`/`SKETERM_APP_ID` is NOT enough: an "isolated" GUI
still autostart-connects to the user's REAL daemon and its durable sessions. Always pass an
explicit short `--socket` path (and point the GUI at it) on macOS.

## Benchmarks and tools

Report-only, except that `bench-editor` fails when opening a long note, a key
in it or a page of it costs many times what it should:

```bash
zig build bench-parser        # parser microbenchmark
zig build bench-editor        # 95 long notes (colours, layout, memory), then rope / document on huge files
zig build bench-editor -- --notes [FILE...]   # the notes alone, or these files instead
zig build bench-cell-upload   # cell upload, GL isolated from GTK
zig build replay -- cap.bin [cols rows]   # PTY bytes -> Screen dump
```

`SKETERM_PROFILE=1` on a real run records per-pass render timings
(`src/util/profile.zig`).

## vttest

`pacman -S vttest`, then run it inside a sketerm pane. We do not
target full VT420. `docs/vttest.md` is the checklist of what we
expect to pass and what we knowingly do not; it is a manual gate,
not automated.

## Looking into a running system

- **Daemon log**: every daemon writes lifecycle + warnings to `$XDG_STATE_HOME/sketerm/mux.log`
  (all instances share it; `[pid]` attributes lines; rotated at 2MB to `.old`).
  `SKETERM_MUX_LOG=debug` adds wlhost tracing: pool mirror lifecycle (mapped/orphaned/reclaimed
  with incarnation serials) and commit pixel-path TRANSITIONS ("commit resolves NO mirror" is the
  silent-black-window failure class). `=off` disables the file, `=<path>` logs there at debug
  level. Warnings always also hit stderr. Module: `src/mux/log.zig` (libc-only, no allocator).
- **"App X renders wrong"**: `zig build replay -- capture.bin [cols rows]` replays raw PTY bytes
  through parser→Screen and dumps the grid. Capture with a small `pty.fork` tee script.
- **`sketerm doctor` lists every sketerm process of the current user** (`src/procinv.zig`):
  daemons with the socket they should serve, session workers with their session name, file jobs,
  keepers, GUI subcommands, browser helpers. It identifies by executable. Every self-exec passes
  argv[0] `sketerm-mux` and `mux_main` renames the process (`src/mux/selfexec.zig`), so the names
  in `ps` are right too. A daemon whose socket file is gone or answered by another daemon is a
  doctor WARNING: its sessions are alive and unreachable, and doctor says whether it takes the
  path back by itself (`src/mux/relisten.zig`) or is an older build that cannot. When hunting rig
  leftovers, start with doctor under the isolated env, then match `/proc/<pid>/environ` against
  the isolated dir.
- **`sketerm doctor` attaches to every listed session once** (view-only, read-only, then detach
  and close; `src/mux/attachprobe.zig`) and warns about each one that refuses, drops, sends no
  snapshot, or sends one that does not restore, naming the worker's pid and build (an adopted
  worker runs its old binary, which is how sessions list fine and attach never). TTL sessions are
  skipped: a viewer would postpone their expiry.

## Known flakes and traps

- The OCR (tesseract) tests can fail spuriously with leak warnings.
  Rerun once before diagnosing.
- A failed `smoke-e2e` run leaks processes that poison the next run,
  and the failures then cascade into unrelated stages. Clean up
  before re-running.
- **Never `pkill` / `killall` / `pgrep -f` on anything named
  "sketerm", including `pkill -x sketerm-mux`.** A by-name kill
  destroys the user's real daemon and their durable sessions. Kill
  test instances by exact pid; for a daemon, list read-only with
  `pgrep -x sketerm-mux` and kill only the pid whose
  `/proc/<pid>/environ` contains your isolated `XDG_RUNTIME_DIR=`.
- A stale test daemon can keep serving an old binary on its socket:
  `sketerm doctor` shows it (above).
- Keep isolated socket paths SHORT (`sockaddr_un` caps at ~108
  bytes). A daemon under a deep scratch path fails to bind and the
  GUI silently autostarts the INSTALLED daemon instead.
- Warm `fc-cache` when isolating `XDG_*`, or GUI tests crash
  randomly inside pango/fontconfig.

## Not covered

- No CI: there is no workflow file and no `scripts/ci.sh`. The
  steps above are run by hand.
- No differential harness against another emulator; the conformance
  suites carry that role, statically.
- No fuzz build step. `src/editor/fuzz.zig` is the only fuzz driver
  and is invoked directly.
- No golden-image regression corpus; the render smokes assert on
  specific pixels instead.
- Cross-platform: macOS is compile-checked
  (`zig build mux-portable -Dportable-target=aarch64-macos`) and has
  `smoke-a11y`, but a green macOS build is not a working macOS
  build. Run the rigs.
