# Lifecycle

Session lifetime: PTY spawn in the daemon, pane creation and teardown in
the GUI, signal handling on both sides, the browser helper, application
startup and shutdown. Companion to `architecture.md` (read its "Data
flow", "Threading model" and "Deferred callbacks and liveness" sections
first); this document goes deeper on start/stop ordering and on the
hazards that only show up during teardown.

## There is no worker thread. There never is one again.

The GUI process owns no PTY, runs no VT parser and has no per-pane
worker thread. Every terminal, local or remote, is a session owned by
`sketerm-mux`; the GUI attaches to it as a client. `Terminal.initRemote`
(`src/terminal.zig`) is the only constructor, and the module header says
so.

Older revisions of this document, of `docs/plan.md` and of
`docs/milestones.md` describe an in-process design: `pthread_create`
per pane, a 64 KB lock-free SPSC ring, a `drain_pending: Atomic(bool)`
cross-thread wakeup, an `eventfd` shutdown fd, `pthread_join` at close,
"SIGCHLD blocked in workers". **All of that was deleted with the mux
rewrite and must not come back.** Nothing in the tree implements it:
there is no ring, no `drain_pending` field, no `workerMain`, and the
GUI installs no SIGCHLD handler at all. If a plan proposes reintroducing
a per-pane reader thread "for latency", the answer is that the parse
already happens off the GUI's thread, in another process, with process
isolation and session durability as bonuses.

What survived under a similar name is `DrainHandle`, which is not a
drain any more but a liveness fence (see below).

## Daemon processes: one broker, one worker per session

The listening `sketerm-mux` is a BROKER. It holds no session: a
`.spawn` forks a WORKER process that owns exactly one session (PTY,
parser, authoritative `Screen`, the session's Wayland and audio hubs),
and an `.attach` for that session hands the client's socket to the
worker over the broker<->worker control socketpair (`SCM_RIGHTS`), after
which the worker serves that connection directly. `list`, `kill` and
`rename` are answered by the broker from metadata the workers push.
A worker exits when its session ends (the broker reaps it and drops it
from `list`); a worker that crashes takes only its own session with it.
`--idle-exit` retires a broker that has held no worker and no client for
that long. There is no single-process mode any more; `--broker` is
accepted for older clients that still pass it and changes nothing.

On systemd the per-user daemon moves itself out of whatever unit started
it, before its first fork, into `sketerm-mux-<pid>.scope` with
`OOMPolicy=continue` (`src/mux/ownunit.zig`). Left in the launcher's unit
it shared that cgroup with the GUI, and the unit default `OOMPolicy=stop`
answered one kernel OOM kill in any pane by stopping the daemon, every
session and the GUI. A scope with the default policy is no better: both
halves are needed. A daemon with `--socket` or a lifetime fence stays put,
as does one in a login session's scope (an ssh autostart), and a failed
move only logs a warning. `dist/test-mux-oom-unit.sh` proves it against a
real user manager.

## Broker restarts: workers are adopted, not killed

A worker does NOT die with its broker. Replacing the broker binary (an
upgrade) or losing the broker to a crash keeps every session, and the
next broker on the same socket adopts the running workers
(`src/mux/daemon_adopt.zig`; the module header is the reference).

- **Rendezvous.** After its session is up, each worker listens on a
  stream socket `<broker socket>.w/<origin_id>` (directory mode 0700)
  and reports `adopt:true` in its `'Y'` ready datagram. On control EOF
  an adoptable worker becomes an ORPHAN instead of exiting: its session,
  its PTY and every client it already serves keep running; only
  broker-routed operations (a rename from an attached client) fail
  until a broker adopts it. A worker whose listener could not be
  created (a socket path over the `sockaddr_un` limit) keeps the old
  behaviour and exits with its broker. On macOS that was every session
  of the per-user daemon until 30 December 2026: under the temporary folder
  the path has 108 bytes and 103 fit. `sockpath.fillSockaddrUn` leaves out
  the `/private` such a path begins with, which is the same file.
- **Adoption.** A broker scans that directory at startup, and waits up
  to 1.5 s for the answers before serving anyone, so the first `list`
  after a restart shows every session. It rescans every 2 s after that.
  For each listener it does not hold it creates a fresh
  `platform.controlSocketpair` and passes one end over the stream in a
  `'B' <version>` message. The stream is only a doorbell: the control
  channel is the same datagram pair a fork creates. The worker drains
  any pending control EOF first (the old broker's exit races the new
  scan), accepts only while it has no live broker, and answers with one
  `'D'` JSON record (`WorkerAdopt`: name, origin identity, worker and
  child pids, hub paths). The broker lists it from then on; `'M'`
  pushes, attach handoffs, kill and rename work as for a forked worker.
  A name taken in the meantime is suffixed with the origin id and sent
  to the worker as an `'R'` rename. An adopted worker is not the
  broker's child: it is never `waitpid`ed (init reaps it) and control
  EOF alone retires its record. A refused connect removes a listener
  file older than 10 s (its worker is gone).
- **Sockets in transit (macOS).** Darwin shuts down a socket that only a
  queued message still holds as soon as any `AF_UNIX` socket on the
  machine is closed (`platform.sockets_die_in_transit`). There the broker
  keeps its own copy of a client it handed over until the worker answers
  `'H'`, and of an offered control channel until the worker hangs up the
  doorbell. A worker built before `'H'` never answers; its copies are
  dropped after 10 s. A worker refuses an offer that arrives dead (from an
  older broker, which keeps no copy); the next scan offers again. Linux
  needs none of this and sends no `'H'`.
- **Graceful upgrade.** `quit_idle` with `{"handover":true}` (welcome
  flag `worker_handover`) retires a broker that holds sessions: it
  refuses only while something the BROKER itself holds would be lost
  (running jobs, transfers, debugger jobs, open channels) or while a
  worker is still starting or cannot be adopted. It then exits without
  the `'K'` stop byte, so its workers see control EOF and wait for the
  replacement. Only a client whose build is NEWER is heard
  (`src/mux/upgrade.zig`), so windows of an older build that are still
  open after an install cannot take the new daemon down. A person's
  `sketerm mux handover` says `by_hand` and is heard whatever its age.
  `Conn.upgradeStaleIdle` sends it whenever the daemon is older and
  advertises the flag, so the GUI's startup upgrade and the browser's
  remote connect now replace a stale daemon that is busy with
  sessions instead of leaving it serving old code.
- **Stopping is still stopping.** A `.shutdown` frame, SIGTERM/SIGINT
  and a tripped lifetime fence send every worker the `'K'` stop byte:
  those end the sessions, as they always did. Only a handover and an
  uncontrolled broker death (SIGKILL, crash) leave orphans.
- **Version skew.** Control opcodes and the `'A'` handoff encoding are
  append-only, the offer's version byte is informational, and `'D'` is
  parsed with unknown fields ignored, so a new broker adopts workers
  forked by an older binary and vice versa. A record a broker cannot use
  leaves that worker running and serving its clients, never killed.
  An adopted worker keeps running its OLD binary, so every negotiated
  version the broker hands it in an `'A'` handoff (protocol, snapshot,
  native state, panel RPC) is capped to what that build serves:
  `daemon_control.WorkerLimits`, reported as `limits` in `'D'` (records
  without it read as e991f1b0's values, adoption's origin). Every
  `PassedClient` field is classified in `handoff_policy`, and an
  unclassified one fails the build. A worker also clamps a too-new
  handoff to its own build instead of dropping the client.
  Welcome capabilities are the BROKER's: a feature a newer broker
  advertises but an older adopted worker does not serve fails on that
  session with the worker's `.err`. Workers forked before adoption
  existed have no listener and still exit with their broker; that is
  why a handover refuses while such a worker is held, and why an
  upgrade from such a daemon falls back to the old idle-only rule.
- **Backstops.** Nothing PDEATHSIG-kills a worker (workers are
  fork-without-exec children and never armed it), so a broker's death
  cannot take them down. What bounds an orphan under a test harness is
  the lifetime fence: workers keep the inherited `SKETERM_MUX_LIFETIME_FD`
  and exit when it trips. The per-user daemon is never fenced; there an
  orphan lives exactly as long as its session, which is the point.
  `sketerm doctor` shows an adopted worker as such instead of as an
  unreachable daemon.

`zig build smoke-broker` runs the stage (`src/smoke_handover.zig`): a
shell with state in a variable and a `cat`, one client attached
throughout, a graceful handover and then a broker SIGKILL, each followed
by a fresh broker, a reattach and the shell expanding the variable; then
kill and shutdown on adopted workers, and an orphan reaped by its
harness's fence with no broker ever adopting it.

## Runtime-dir removal: a daemon takes its socket path back

With `Linger=no`, logind removes `$XDG_RUNTIME_DIR` when the user's last
login session ends, and `sketerm/mux.sock` with it. The daemon keeps
listening on the unlinked inode, so its sessions live on and nothing can
reach them, and the next client used to autostart a SECOND daemon whose
restored layout minted empty sessions under the old names. Since this
change (`src/mux/relisten.zig`; the module header is the reference):

- **The daemon re-binds.** Every second, and at once on SIGURG, a broker
  compares its socket path with the inode it bound. A missing path is
  bound again, with the same locked routine `Daemon.init` uses, as soon
  as the socket directory's PARENT exists (it re-creates its own
  `sketerm/` directory, never the runtime dir, which is root's). A path
  another live daemon answers is never taken over; it is taken back once
  that daemon stops serving it. Workers re-create their adoption
  listeners the same way, so a later handover still finds them.
- **The capability record.** A broker publishes
  `$XDG_STATE_HOME/sketerm/mux-daemons/<pid>.json` (the state dir
  survives the removal) and holds a POSIX write lock on it for life;
  `F_GETLK` naming that pid is the proof that the process supports this.
- **Clients prompt before autostarting.** Every autostart path (the GUI's
  `connectLocalAutostart*`, `sketerm mcp`'s private brokers, and
  `sketerm-mux --proxy` / `--udp-listen` on a remote host) first runs
  `relisten.reclaim`: it finds daemons that should serve the path but do
  not through `procinv` (what `sketerm doctor` uses), sends SIGURG ONLY to
  those holding a record, and waits up to 3 s for the path to answer.
  SIGURG's default action is to ignore it, so even a misdirected prompt
  cannot end an older daemon's shells. A daemon without a record (any
  build before this one) is never signalled; the client autostarts as
  before and doctor says that daemon cannot recover.
- **Not covered.** The per-session hub sockets (`wl-w<pid>`, `pa-w<pid>`)
  and isolated `rt-w<pid>` dirs live in the removed directory too and are
  not re-created: running apps keep their connections, a NEW Wayland or
  audio client started from a recovered shell finds no display. A
  private instance socket nested deeper (`sketerm/mcp-tmp-<pid>/`) waits
  until something re-creates `sketerm/`.

`zig build smoke-mux` runs the stage (`src/smoke_relisten.zig`,
`SKETERM_SMOKE_MUX_RELISTEN_ONLY=1` alone): removal + immediate
reconnect through the real autostart, the dir absent for 2.5 s, the
remote `--proxy` bootstrap, and a foreign listener on the path.

## PTY spawn (worker side)

`Pty.spawn` in `src/pty.zig` is called only from
`src/mux/daemon_sessions.zig` when a session is created: only daemons own
PTYs, and `src/pty.zig` is free of GLib. Reaping a closed session's child
(`closeAndReap`) is a bounded wait: about 300 ms after the hangup, 200 ms
after SIGTERM, then SIGKILL, both to the whole process group.

Sequence, in `Pty.spawn` order:

1. `openpty(&master, &slave, NULL, NULL, &winsz)` with the requested
   rows/cols.
2. `FD_CLOEXEC` on the master, then `O_NONBLOCK` on the master. The
   non-blocking master is what stops a hung child (one that stopped
   reading its slave) from parking the caller on every keystroke.
3. `fork()`. On failure both fds are closed and `error.Fork` is
   returned.
4. Child (`childExec`, `noreturn`):
   `setsid()` -> `ioctl(slave, TIOCSCTTY, 0)` -> `dup2` slave over
   0/1/2 -> close slave and master -> Yama relaxation when
   `debuggable` (must precede exec; it survives execve) -> clear the
   signal mask -> `setenv` the terminal identity (`TERM`, `COLORTERM`,
   `TERM_PROGRAM`, `TERM_PROGRAM_VERSION`, `KITTY_WINDOW_ID`) and the
   session identity (`SKETERM_PANE_ID`, `SKETERM_SESSION`,
   `SKETERM_SESSION_ORIGIN_ID`, `SKETERM_MUX_SOCKET`, `SKETERM_SOCKET`)
   -> optional Wayland/PulseAudio/runtime-dir/a11y-bus overrides ->
   caller-supplied `env` last, so it wins -> `chdir` -> `execvp`. On
   exec failure it writes a diagnostic to fd 2 and `_exit(127)`.
5. Parent closes the slave and keeps `{master_fd, child_pid}`.

Gotchas that are easy to undo:

- **`chdir` is skipped, never truncated.** A cwd longer than the 4096-byte
  stack buffer would otherwise chdir somewhere else entirely, silently.
- **`login_shell` rewrites argv[0] to `-<basename>`**, which is what makes
  the child source the login files. The bash shell-integration path
  instead injects `--rcfile <shim>` and only for a bare shell spawn:
  extra argv means a script or `-c` invocation, where trailing options
  would become the script's arguments.
- **The daemon sets `O_NONBLOCK` on the master a second time**, in
  `daemon_sessions.zig`, right after spawn. Its poll loop does bounded
  read rounds and cannot afford a blocking master.
- **`writeAll` never blocks or spins.** The per-Pty write queue
  (`WRITE_QUEUE_CAP`, 1 MiB) is drained by `flushQueue` when the
  daemon's poll loop sees POLLOUT on the session entry (`Daemon.tick` ->
  `flushSessionInput`). The only refusal is the cap, reported through
  `WriteResult.first_drop` / `Flush.drained` so the daemon logs it (a
  spin-then-drop fallback silently truncated pastes into a slow child
  once).

## Window-size propagation

The GUI does not `ioctl` anything: it owns no master fd. The chain is

1. The pane's `GtkGLArea` allocation changes; `TerminalSurface` computes
   `{cols, rows}` from logical size and cell metrics.
2. `Terminal.requestResize(rows, cols)` stores `pending_rows/cols` and
   sends a `.resize` frame (4 bytes, little-endian u16 pair). If the
   transport is down the values stay pending and `sendPendingResize`
   replays them from `installReattachedConn` after a reconnect.
3. The worker (`src/mux/daemon_serve.zig`, `.resize` case) validates the
   pair with `wire.validateTerminalSize` (each axis 1..4096 and at most
   1024*1024 cells; a rejection is answered with a tagged `.err`), calls
   `Screen.resize` on the authoritative screen, `pty.setSize` (which is
   the `TIOCSWINSZ`), tells the cast recorder, and then **broadcasts a
   fresh snapshot to every attached client** because event streams
   assume a fixed grid.
4. The kernel delivers `SIGWINCH` to the pty's foreground process group.

Consequence worth remembering: the GUI deliberately does NOT resize its
mirror `Screen` locally. The snapshot that comes back replaces the grid
wholesale, so a local reflow would only be thrown away.

The GUI window and the daemon install no `SIGWINCH` handler: the GUI is
not a tty client, and the daemon's sizes are pushed to it, not
signalled. The one place that does is `sketerm mux attach` on a foreign
terminal (`src/ipc/mux_tty.zig`), which IS a tty client and turns the
signal into a `.resize` frame.

## Pane creation (GUI side)

A local tab or split goes through `Window.daemonSpawnPane`
(`src/ui/window.zig`):

1. Allocate a pane id and mint a session name.
2. `muxConnect(null)` -> `mux_client.Conn.connectLocalAutostart`: connect
   to `$XDG_RUNTIME_DIR/sketerm/mux.sock`, and if nothing answers, fork
   a detached `sketerm-mux --broker`, then retry the connect for up to
   two seconds. The child `setsid`s and redirects stdio to `/dev/null`
   before exec **because the daemon outlives the client that started
   it** - inheriting the client's stdout wedges any pipeline that client
   sits in forever.
3. Send `.spawn` (JSON: name, argv, cwd, 24x80 seed geometry, pane id,
   IPC socket, TERM, shell integration, `local: true`, the GUI's own
   `WAYLAND_DISPLAY`), await `.ok`.
4. `sendAttach` with `kind: "gui"`, then `recvGuiAttach` for the first
   snapshot. All of this blocking IO happens BEFORE any `Terminal`
   exists, which is exactly why `initRemote` can be non-blocking.
5. `makeRemotePaneFromSnap` builds the Pane + Terminal from that
   snapshot.
6. `r.ephemeral = true` marks the session GUI-owned, and
   `r.predictor.force = .never` disables predictive echo (there is no
   round-trip latency worth hiding on a local socket).

`Terminal.initRemote` then: restores the snapshot into a mirror `Screen`,
sets `screen.mute_responses = true` (the daemon's authoritative screen
already answers DSR/DA/DECRQM; a second reply would double every
response the app sees), sets the connection fd non-blocking, installs
the `g_unix_fd_add` watch, and posts **one idle kick**. That kick exists
because `recvExpect` may have buffered frames past the snapshot into
`conn.rbuf`, and an fd watch only fires on NEW socket bytes: without it
a quiet session could sit on already-received frames forever. The kick
is routed through the `DrainHandle`, not through the `Terminal`, so a
teardown before the idle runs cannot dangle.

Pane creation does not touch GL. Shaders, VBOs and the atlas are built
on the `GtkGLArea`'s `realize`, and every realize is treated as a
possible re-realize (see `docs/gpu.md`).

## Session end, and the kill-vs-detach asymmetry

This is the durability guarantee, and it is asymmetric on purpose:

| How the GUI goes away | What happens to the session |
| --- | --- |
| User closes the tab/pane/window, or quits cleanly | `Terminal.deinit` runs; an `ephemeral` session is KILLED, a durable one is DETACHED |
| GUI crashes (SIGSEGV, SIGKILL, power loss) | No teardown runs at all; every session survives in the daemon for reattach |

Both halves live in `Terminal.retireAttachmentForTeardown`
(`src/terminal.zig`), called by `closePanelOrigin` during `clearSinks`
or, at the latest, `deinit`. On a live connection it tries to flush the
queue. If empty, it sends a kill for an ephemeral session or a detach
otherwise; if still blocked, it closes without appending a frame. So closing a
local tab does not leak a daemon session, and killing -9 the GUI does
not lose the user's work. Do not "simplify" this into always-detach
(sessions pile up) or always-kill (durability gone).

`daemonSpawnPane` is what sets `ephemeral`; an explicit durable/remote
attach leaves it false. `layout.zig` persistence follows the same line:
`winlayout.zig` saves `mux_session`/`mux_host` only for NON-ephemeral
panes, because saving an ephemeral name would make restore recreate it
as a durable session (a leak, plus lost env parity). Ephemeral panes
restore as a plain command+cwd pane routed back through
`daemonSpawnPane`, which re-marks them ephemeral.

On the daemon side a session ends when the PTY read hits EOF or a
non-EAGAIN error (`src/mux/daemon.zig`, around the session read round)
and `sessionExited` runs: it clears the controller, then **retries
`pty.reap()` for up to 50 x 1 ms**. A single `WNOHANG` try races the
scheduler and ships exit status 0 for a child that actually died of
SIGSEGV - that was a real bug report ("segfault exited 0"). Then the
final log tail and, for a backlogged client, the resync snapshot go out
BEFORE the `.exit` frame, because clients stop pumping once they see
`.exit`.

`Pty.reap` and `Pty.closeAndReap` both bail on `child_pid <= 0`. That
guard is not decoration: `waitpid(-1)` there would reap an arbitrary
unrelated child (another session's, or a GUI child). `signalTree`
signals `-pid` first so a wrapper script's real payload dies with the
session, falling back to the bare pid when the group is gone, and
`closeAndReap` escalates nothing -> SIGTERM -> SIGKILL with a final
group sweep after the leader is reaped.

Once its session is gone a worker drains what it still owes its
clients (the post-mortem log push and `.exit` can sit behind an MCP
client's between-tool-calls backlog; bounded by a 10 s grace) and then
leaves its poll loop, which the broker sees as control-channel EOF and
reaps.

## What the GUI does when a session ends

The daemon's `.exit` (clean child exit, carries the i32 status) and
`.gone` (killed, or daemon shutting down) both land in
`Terminal.handleRemoteFrame` -> `remoteClosed(reason, null)`,
which sets `screen.child_exited`. Two things end the connection for good
while the session may run on, and neither is a crash: a frame that cannot
be read (state `.garbled`), and a lost connection to a daemon from before
session ids (`.unproven`), where a later session of that name could not be
told from this one. The pane keeps its text below a strip that says which
(`Pane.showOver`), and "Open Again" attaches to the session, or starts a
shell under its name when it has ended.

A transport that dies without either frame is `transportLost`, and the
session is looked for again (below). When its daemon no longer has it, the
reconnect worker asks why (`tombstone_get`): a `worker_signal` in the answer
means that a crash of the session's worker, or a kill, ended it. The state is
then `.crashed` instead of `.unavailable`: the strip says so and names the
crash log, and "New Shell Here" puts a shell of the same computer, in the
same folder, in its place (`Window.onBeginAgain`). Closing such a pane does not take the session off
the list of Computers and Sessions.

`TerminalSurface`'s tick notices `child_exited`, and the pane forwards it
through `on_child_exit` -> `Window.onTermChildExit`
(`src/ui/termsinks.zig`), which applies `exitDisposition` (pure,
unit-tested): a forwarded app (`remote.is_app`) that exited before ever
opening a window is HELD with its log visible regardless of
configuration - that log is the only diagnostic a failed launch
produces. Otherwise `--hold`, then `config.exit_action`, decide:
`close` (the default) closes the pane, `restart` swaps a fresh local
shell into the same slot (`Window.detachPaneToShell` - restart-in-place,
since every terminal is a daemon session), and `hold` leaves the frozen
grid with its "[process exited]" banner for the user to close.

The frame loop has one ordering rule that is easy to break: after
dispatching a frame, `remoteSocketCb` re-checks `remote.closed` and
returns `G_SOURCE_REMOVE` immediately. `remoteClosed` zeroes `watch_id`
on the assumption that the callback is about to remove itself, and
`detachPaneToShell` is about to free this `Terminal` - returning
`G_SOURCE_CONTINUE` there leaves a live fd watch on freed memory.

## Reconnect

Transport loss on a still-running session is not session death.
`transportLost` tears down the watches, cancels every in-flight
operation (uploads, downloads, ranged reads, ticket requests, app
channels), bumps the panel generation, and starts a reconnect: a
DETACHED `std.Thread` running `reconnectThreadMain`, which does the
blocking connect+attach and hands back through `g_idle_add`
(`reconnectHandback` -> `reconnectDone`). Backoff doubles from 1 s and
caps at 30 s (`RECONNECT`, a `util/backoff.zig` `Backoff`, unit-tested).

A failed write says that the peer closed, not why. `writeFailed` reads what
is still in the socket first: with an `.exit` or `.gone` among it the reader
ends the session as it always does, and only without one is the transport
lost.

Three fences make that safe, and all three are needed:

- The worker copies `drain: DrainHandle`. On the GUI thread, `reconnectDone`
  resolves it and destroys the job even if the terminal is already gone.
- `reconnect_generation`, bumped on every new attempt, so a stale job
  losing a race cannot install its connection. A transport lost
  mid-upgrade genuinely has two jobs in flight at once.
- `origin_id` (the session's lifetime-unique incarnation id). A daemon
  too old to report one cannot prove that a same-name session is the
  same shell, so the pane goes `.unavailable` instead of reattaching to
  something else. Session names are reusable; identities are not.

Destructive lifecycle owners use the same identity for kill. The daemon
advertises `kill_origin_fence:true` only when it enforces `KillReq.origin_id`;
`Conn.sendKill` refuses a fenced request when that capability is absent instead
of sending an additive field that an older daemon would silently ignore. Only
callers that genuinely have no lifetime identity use the legacy name-only kill.

The same machinery does the SSH -> UDP transport upgrade
(`startTransportUpgrade` / `finishTransportUpgrade`), which is refused
while an upload, download or recording is in flight.

**A mount connects again on its own** (`sketerm mount`, also the ones the
file browser starts). Its head comment in `src/fsmount.zig` says what a
program sees meanwhile, `src/fsmount/outage.zig` holds the rules and their
limits, and `getfattr -n user.sketerm.connection <mountpoint>` answers
`connected` or how long it has been trying, at every moment. The process
has two threads besides the notifier: the front reads the kernel's requests
and never waits for the other computer, the worker owns the connection. A
helper that finds its worker inside an attempt to connect when the mount
ends exits without joining it. `zig build smoke-fuse` runs the outages: a
handover and a killed daemon under load, single answers cut at a relay
(`src/smoke/cutrelay.zig`), a stopped daemon and one that stays away.

A program is never told that a file does not exist because its computer is
away. A file that is really gone is missing (ENOENT) to whoever asks, and so
is a folder: `rm` and `rsync` go on after that. Only a request that may
belong to a program opening the name gets ESTALE, on which the kernel looks
the name up again: it may be free, or lead to the file that took its place
(`Mount.missing`). The kernel's question at an open looks like the one of a
stat or an inotify watch, so those get it too; a stat then ends as ENOENT, a
watch on a file deleted within the last second as ESTALE.

After an unmount a container may still hold a copy of the mount, which keeps
the file system alive in the kernel. The helper ends all the same once no
program has a file open in it and nobody asked for anything for a minute,
counted from the unmount at the earliest.

## Pane teardown

`Pane.severFaces()` is THE pre-teardown entry point. It severs, in
order, the IM context, browser, editor, panel, web and app-embed faces,
plus the AT-SPI bridge, and it is idempotent. Every path that is about
to destroy a pane's widgets calls it: `Window.unlistPane`,
`Window.closePane`, `Window.swapPaneInPlace`, the tab-close sweep in
`collectAndFreePanes`, and once more as a last resort from
`Pane.deinit`. **A new face is added to `severFaces`, never to the call
sites** - it used to be a hand-copied `detachIm(); detachBrowser();`
list at four sites, and the editor face, added later, reached none of
them.

The last-resort call from `Pane.deinit` passes the pane's
`widgets_dead` flag down to each face's prepare-destroy hook, so a face
cannot touch a widget subtree GTK has already finalized.

Teardown order for a closing pane:

1. `severFaces()` while the widgets are still alive. It frees the faces.
   Their widgets may live on until the key or click that closed the pane
   is dealt with, so a face whose widgets report as they go cuts them off
   first (`src/ui/sever.zig`).
2. `Terminal.clearSinks()` calls `closePanelOrigin` to retire the
   attachment and panel work, then `clearSinksForRewire` to disconnect
   pane callbacks. The terminal token still resolves at this point.
3. `schedulePaneTeardown` -> `g_idle_add(deferredPaneTeardown)`, which
   frees Terminal then Pane. The defer is not cosmetic: the widget
   destroy chain must finish firing its controller and signal-closure
   cleanups first, or callbacks from that same subtree observe a
   half-freed Pane. The holder is allocated from `c_allocator` so its
   lifetime is independent of the app GPA; OOM falls back to a
   synchronous teardown (accepting the crash risk over a guaranteed
   leak).
4. `Terminal.deinit` calls `closePanelOrigin` again, fails any pending
   UDP ticket and ends the file-service lease. It then retires the token,
   removes remaining watches and timers, cancels reads and transfers,
   destroys channels and frees the connection state, mirror screen,
   style pool and terminal.
5. `Pane.deinit` stops the surface's visual timer sources (the
   frame-clock tick is widget-owned and dies with the GLArea; the
   `g_timeout` ones are not), detaches a11y, calls `severFaces` again,
   disconnects the wrapper-destroy fence if the widgets somehow outlived
   the pane, and deinits the surface.

`Window.collectAndFreePanes` additionally retires panel relay origins
first (closing one can close a panel tab and mutate the pane arrays
mid-iteration) and closes any window-level UI still pointing at the
dying pane - search bar, hints, copy mode, zoom - because those hold raw
`*Pane` pointers and slices into it.

## Deferred callbacks and liveness

`DrainHandle` (`src/terminal.zig`) is a copyable, nonzero `usize` token.
Only the GUI thread accesses the registry mapping live tokens to
`*Terminal`. `initRemote` registers before publishing callbacks. Allocation
failure leaves no new entry; an `errdefer` retires a successful registration
if snapshot restoration fails. Removing the last entry frees the table
without resetting the serial. Exhaustion returns `error.DrainHandleExhausted`
instead of wrapping, so even a reused terminal address cannot revive a token.

Detached workers only copy tokens. On the GUI thread, `resolve()` returns
a borrowed terminal or null in one lookup. A stale handback still releases
its job and results. For GLib, `userData()` and `resolveUser()` round-trip
the integer as opaque pointer-sized data. Never align or dereference it.

The attach idle kick, socket write watch, ranged-read timer and reconnect
timer use this encoding. The socket **read** watch and prediction expiry
timer instead receive a raw `*Terminal`; teardown removes any remaining
sources before freeing it. Other token users include clipboard paste and
OSC 52 replies, UDP ticket timeouts, file-service leases, download pickers,
reconnect handbacks and panel jobs.

Terminal liveness is separate from attachment and panel liveness.
`closePanelOrigin` clears `Terminal.panel_assets_live` before cancelling
panel work. Neither transport loss nor `clearSinksForRewire` clears it,
so committed local hydration can survive reconnect or sink rewiring.
`panel_generation` still rejects work tied to a lost transport.

For widget-attached callbacks `DrainHandle` is the WRONG tool; the three
mechanisms (widget-owned `GDestroyNotify`, disconnect at teardown,
liveness fence) are alternatives and never layers. `src/ui/CLAUDE.md`,
"Widgets and their contexts", is the reference, and `src/ui/panel/canary.zig`
is a detector for when the choice was made wrong, not a fourth
mechanism.

## Threads

The GUI's only threads are short-lived DETACHED workers doing blocking
IO, or a long parse, that touches no GTK, GL, `Screen` or `ImageStore`
state:

- reconnect / transport upgrade (`src/terminal.zig`),
- panel transport setup, panel asset reads and cache jobs, panel
  session opens (`src/ui/panelhost.zig`), panel picker store jobs
  (`src/ui/panelpicker.zig`),
- gdk-pixbuf decode and file-browser thumbnailing
  (`src/ui/browser/preview.zig`): a `GdkPixbuf` decode is a
  self-contained pixel-buffer operation, not widget or render state, so
  it may run off the main thread,
- dialling the host of a file browser, a language server or a picker
  (`src/ui/hostlink.zig`), and the look at a remote file before an edit
  goes back to it (`src/ui/file_transfers.zig`),
- sweeping old staging folders of files dragged out
  (`src/ui/browser/dragout.zig`),
- editor file load, save and remote-host probes (`src/ui/editorio.zig`),
  a syntax parse over its time budget (`src/ui/editorview.zig`), recovery
  records (`src/ui/editorjournal.zig`) and the list of open tabs
  (`src/ui/editorsession.zig`),
- viewer file loads (`src/ui/viewer.zig`), and the read-ahead of a remote
  video (`src/ui/remotestream.zig`): that one runs as long as the video
  is open, and it and the stream share a counted `Fetch` that the last of
  the two frees,
- durable-tab restore and mux tab listing (`src/ui/muxtabs.zig`),
- asking other computers what runs there, asking the daemon here which
  assistants it knows on them, and ending a session
  (`src/ui/machinewatch.zig`),
- assistant roster fetches (`src/ui/assistants.zig`),
- asking a leftover local daemon (`src/ui/daemonnotice.zig`),
- the remote-browser bridge worker (`src/ui/webremote.zig`), the web
  face's AT-SPI connect (`src/ui/webface/a11y.zig`), removing a
  download's remote copy (`src/ui/webface/downloads.zig`) and reading a
  Firefox profile (`src/ui/webimport.zig`).

One with something to report hands back through `g_idle_add`, and **only
the idle handback frees the job**, so a cancelled worker can never race its own
teardown. A worker that needs GTK is a bug, not a pattern to copy. The
list above is what a grep for `std.Thread.spawn` outside tests finds;
add to it when adding a worker.

The daemon is single-threaded per process: one `poll()` loop
(`Daemon.run` -> `tick`) drives PTY reads, parsing, client IO, channels
and timers in each worker, and client accept, worker control channels
and file jobs in the broker. Nothing in `src/mux` may start a thread:
the broker forks, and a fork from a process with other threads is a
latent deadlock (the smoke rigs host their daemon as a separate process
for exactly that reason, `src/smoke/muxrig.zig`).

## Signal handling

GUI (`src/main.zig`, `src/util/crashlog.zig`):

| Signal | Handler |
| --- | --- |
| `SIGTERM`, `SIGHUP`, `SIGINT` | `g_unix_signal_add` -> `g_application_quit`, so the "shutdown" handler runs, the layout is saved and unsaved editor text is written out for recovery (nobody was asked about it) |
| `SIGUSR1` | Reload config from disk in every live window (`kill -USR1` from a script) |
| `SIGPIPE` | Neutered with a no-op handler, NOT `SIG_IGN` (the `SIG_IGN` macro translates to a bogus fn pointer here) |
| `SIGSEGV`, `SIGBUS`, `SIGILL`, `SIGFPE`, `SIGABRT`, `SIGTRAP` | Post-mortem record, then re-raise with the default disposition so the core dump still happens |
| `SIGCHLD` | No handler. The GUI owns no pty child; its only child is the browser helper, reaped with `waitpid(WNOHANG)` from the web client |

`g_unix_signal_add` dispatches on the main thread, so those handlers may
touch GTK state; the fatal handler may not, and is async-signal-safe by
construction (path made at install, fixed buffer, one `write`, a stack of
its own, `SA_RESETHAND | SA_NODEFER | SA_ONSTACK | SA_SIGINFO`).

Every sketerm program records its own crash in
`$XDG_STATE_HOME/sketerm/crash.log`, the daemon's processes too: when, which
process ("sketerm-mux session 'build'", "sketerm-mux broker", a file job, a
display keeper), the signal, the address, the build, and for the GUI the
breadcrumb that `crashlog.set`/`clear` leave around risky operations. mux.log
gets that line as well, and `sketerm doctor` lists the crashes of the last
week. The instruction that failed and its callers follow in crash.log as
module and offset, in dev builds too: `addr2line -fe MODULE 0xOFFSET` names
the function. A stripped program has no names, and an unstripped build of
the same commit has other addresses: find the same instructions in it.

A forked child is not recorded until it says what it is
(`crashlog.identify`, a session worker does), so a child that fails before
its exec does not look like a crash of its parent; the exec resets the
handlers, and a session's program starts with default signal handling. After
the record the signal strikes again with the default action: same exit
status, and a core dump (on macOS Apple's crash report) of the place itself.
macOS gives a `SIGSEGV` or `SIGBUS` that `kill` sent the code of a fault and no
sender, so the record of one at address 0 says "at 0x0 or sent" there.

Daemon (`src/mux_main.zig`): `SIGTERM`/`SIGINT` set the run loop's
`running = false` for a clean shutdown (socket unlink, child reap);
`SIGPIPE` gets the same no-op handler, so writing to a client that
vanished cannot kill the daemon. It installs no `SIGCHLD` handler
either - children (session shells in a worker, workers and file jobs in
the broker) are reaped from the poll loop. A broker asked to shut down
sends each worker a graceful control byte first, so the workers flush
`.gone` to their own clients before exiting; a `quit_idle` frame is the
same exit, granted only when the broker holds no worker, job, transfer
or channel at that instant, and `quit_idle` with `handover` is the one
exit that leaves the workers running for the next broker (see "Broker
restarts" above).

## Browser helper (optional)

`sketerm-webengine` is a third process, the only binary linking CEF, and
its lifecycle is independent of both the daemon and any session. See
`src/web/CLAUDE.md` for the engine-side invariants (the re-exec with
`LD_PRELOAD`, the `cef_api_hash`-first rule, ozone platform selection)
and `src/ui/webface.zig`'s header for presentation and pacing.

GUI-side lifecycle (`Client` in `src/ui/webface.zig`), all of it
non-blocking:

- **One helper per GUI process**, module-level (`g_client`) and never
  freed; several web faces share it and are routed to by view id.
- **Started lazily** on the first `ensure`: locate the binary
  (`$SKETERM_WEB_BIN`, then a sibling of our own exe, then the dev tree,
  then `$PATH`), unlink any stale socket, `fork` + `execv` with stdio on
  `/dev/null` so the helper can never wedge a pipeline the GUI sits in.
- **Connected by a retry timer**, which each tick also `waitpid`s the
  child: a helper that died during startup (missing libcef, broken CEF
  deployment) reports "exited during startup" instead of timing out.
- **Degrades gracefully.** A missing binary, a helper that never answers
  and a crashed helper all end in `state = .unavailable` with a static
  reason string pushed to every face. `reason_retryable` is false only
  for "not installed", where a retry can only fail identically; the
  overlay's Reload button calls `restart`, which SIGTERMs and reaps the
  old helper and starts over.
- The socket fd is watched with `g_unix_fd_add` and reaped
  non-blockingly (`waitpid(WNOHANG)`), because the helper is our own
  child and an unreaped exit would be a zombie for the GUI's lifetime.

Frame buffers arrive as file descriptors over `SCM_RIGHTS`; the client
holds them in arrival order and a `frame_buffer` frame pops the front
one. `teardownConnection` closes all of them, which is the one place a
lost connection could otherwise leak fds.

## Application startup

`main(init: std.process.Init.Minimal)` in `src/main.zig`:

1. Profiling init and `crashlog.install()` - as early as possible, so a
   crash during startup is still recorded.
2. **Subcommand dispatch before GApplication.** `cli`, `mcp`, `app`,
   `mux`, `mount`, `run`, `portal`, `doctor` never enter GApplication:
   they are socket or stdio programs and must work with no display.
   `--help`/`--version` also exit here.
3. Identity selection: `files` / `edit` / `web` / viewer / play
   invocations set `g_app.mode`, which picks the GApplication id suffix,
   `g_set_prgname` and the application name. The prgname must match the
   desktop entry's `StartupWMClass` (see `docs/packaging.md`).
   `SKETERM_APP_ID` overrides the base id so a test instance cannot
   coalesce into the user's running one.
4. `daemonnotice.atStart`: a leftover local daemon from before a binary
   upgrade would keep serving old code forever, so a daemon of an OLDER
   build (`src/mux/upgrade.zig`) is asked to make room, and startup then
   waits, bounded, for a fresh one to answer. Sessions do not keep it: they go over to the next daemon. A
   running file job, a transfer, a debugger or an open byte channel (a
   language server, a forwarded port) does, because it would be lost; the
   window then says what it is and asks again every 15 to 60 s
   (`src/ui/daemonnotice.zig`). `sketerm mux handover` asks by hand, also
   for a program that is OLDER than the daemon.
5. `adw_application_new(app_id, G_APPLICATION_HANDLES_COMMAND_LINE)`,
   plus the `command-line` / `activate` / `shutdown` handlers, the
   `toggle` action, and the signal sources above.
6. `g_application_run`.

`onCommandLine` fires for the primary instance AND for every later
invocation (which is what makes `sketerm --toggle` reach a running
window), so it must be re-entrant: `--layout` and `--config` free the
previous dupe before storing a new one, or a repeated `--toggle` leaks
one path per call.

`onActivate` builds the window and its content:

- If a window already exists, this launch is one MORE window beside it.
- Otherwise: `Window.initWithConfig`, then content from exactly one
  source - `--layout <path>`, else `--restore`
  (`$XDG_STATE_HOME/sketerm/last.json`), else the user's saved
  `default.json` if present, else one fresh shell tab. Files and web
  identities skip layouts entirely and open their own tab.

## Application shutdown

The `shutdown` signal handler (`onShutdown`) runs while the windows are
still alive; GTK destroys them afterwards. Order matters:

1. Free the pending request objects (viewer batch, play specs, editor
   and web requests).
2. Save the windows (below), then for every live window
   `detachWindowSignals()` and `Window.deinit()`. Handlers are detached
   first, or GTK's later destroy calls back into freed Window state.
   Every window owns real panes and GUI-owned sessions; skipping one
   leaked both.
3. `hostmount.shutdownAll()` last, because a FUSE mount can still be
   serving a file a pane opened.

The windows are written to `$XDG_STATE_HOME/sketerm/last.json`
(`layout.defaultSavePath`; `$HOME/.local/state/...` then
`/tmp/sketerm-last.json` as fallbacks) by `src/ui/winsession.zig`, when the
last one closes or the program is told to end. `default.json`
(`layout.defaultLayoutPath`) is the separate, user-saved layout of one
window that is auto-loaded when no flag is given. `--no-save` suppresses
the save at the end.

### Windows are equals

Closing a window closes that window; the program ends with its last one,
of whatever kind (`onWindowDestroyed`: a cast being played keeps it too).
What there is one of belongs to the process and not to a window:

- **The control socket** (`Window.control`) is there from the first window
  to the end, and `Window.any()` answers it: the window used last. Every
  window's shells get it as `$SKETERM_SOCKET`.
- **The drop-down window** (`Window.dropdown`) is the first window. `--toggle`
  shows and hides it, and only it is placed by the `quake_*` settings. No
  other window takes that over when it closes; the next toggle opens a new
  one.
- **`last.json`** holds every window with its size. One the user closed is
  not in it, but the last one is, and with it every window closed in the 5
  seconds before (`winsession.Series`): a logout closes the windows one
  after the other.

Closing the last tab closes its window, except the only terminal window,
which gets a fresh shell. The lists and managers opened from a window hold
a pointer to it and close with it (`Window.closeTools`); a web popup is a
window of its own and stays.

### Restarting the program

"Restart Sketerm" (`src/ui/restart.zig`) ends the program and starts the
one that is installed now, so that an update costs no shell. It restarts
the program it is used in: the terminal, the files, the web, the editor
and the viewer are separate ones.

1. The installed file is asked for its `--version`. When it is missing or
   does not answer, nothing closes and a dialog says so.
2. What would be lost is counted: incognito tabs, downloads of the
   browser, files on their way from or to a terminal, running recordings
   of windows, unsaved text that cannot be kept. Only then is there a
   question. Copies of the file manager and the recording of a session are
   the daemon's work and go on; pages load again.
3. The windows are written to `$XDG_STATE_HOME/sketerm/restart-<app id>.json`
   and every pane lets go of its session (`Remote.ephemeral = false`): the
   teardown detaches instead of ending the shells.
4. The program closes as at a logout, and the last thing `main` does is
   `execv` the installed file **in the same process**. The old program is
   gone by then, so there is no name on the session bus to wait for, and
   the pid in `$SKETERM_SOCKET` stays right for the shells. The names of
   new sessions have that pid in them too, which is why the count goes on
   (`SKETERM_RESTART_SEQ`).
5. The new program opens the file and removes it, attaches to the sessions
   and owns them again. A daemon of an older build is handed over as at any
   start (`daemonnotice.atStart`).

When the new program does not come up, the file is still there and the
sessions still run: the next start of that program brings all of it back,
and Computers and Sessions lists the shells meanwhile.

## Crash posture

- Fatal signals are recorded and re-raised, so core dumps still happen.
- The kernel reclaims fds, memory and pty masters. Children of a killed
  GUI are not its children at all - they belong to the daemon.
- **Sessions survive**, because teardown never ran and therefore never
  sent kill or detach. Reattach restores screen and scrollback exactly.
- The last clean layout save is on disk; `--restore` brings the tabs
  back.
- An OOM kill in a pane costs that program only: the daemon's own scope
  does not stop for it (see "Daemon processes"). The GUI's unit is a
  separate matter, and a CEF renderer killed there still stops the GUI on
  systemd's default policy; sessions survive that like any GUI crash.
- A BROKER death is not a session boundary: workers outlive it and the
  next broker adopts them. A WORKER death (or an explicit daemon stop)
  is: its PTY is gone and the children get SIGHUP.
- Daemon lifecycle events and warnings go to
  `$XDG_STATE_HOME/sketerm/mux.log` (all instances share it, `[pid]`
  attributes lines, rotated at 2 MB).

## Invariants

| Invariant | Enforced by |
| --- | --- |
| GUI owns no PTY and no parser thread | `Terminal.initRemote` is the only constructor; `deinit`'s non-remote branch is `unreachable` |
| Slave fd closed in the parent before the child runs | `Pty.spawn` parent path |
| Master has `FD_CLOEXEC` and `O_NONBLOCK` | `Pty.spawn`, plus a second `O_NONBLOCK` in `daemon_sessions.zig` |
| `waitpid(-1)` is never reachable from a session | `child_pid <= 0` bail in `Pty.reap` and `Pty.closeAndReap` |
| A closed GUI-owned tab kills its session; a crashed GUI does not | `closePanelOrigin` calls `retireAttachmentForTeardown` (kill on `ephemeral`, detach otherwise) |
| A restart of the GUI ends no session | `restart.go` clears `ephemeral` on every pane before anything closes; smoke-e2e's RESTART compares the shells' pids |
| No socket read ever blocks the main loop | `g_unix_fd_add` + `O_NONBLOCK` on the daemon conn and the web helper conn |
| Every face is severed while its widgets are alive | `Pane.severFaces` from all five teardown paths |
| Pane/Terminal are freed after the widget destroy chain | `schedulePaneTeardown` -> `g_idle_add` |
| A stale token cannot resolve a dead Terminal | `Terminal.deinit` retires the registry entry; `DrainHandle.resolve()` never sees a reused token |
| A stale reconnect cannot install its connection | `reconnect_generation` + `origin_id` checks in `reconnectDone` |
| GL resources are created and destroyed on the main thread | `realize` / `unrealize` on the `GtkGLArea` |
| `TIOCSWINSZ` follows every grid geometry change | daemon `.resize` handler calls `pty.setSize` unconditionally |
| A session never shares a process with another session | `Daemon.role`: the listening broker forks a worker per `.spawn`; a worker refuses `.spawn` |
| A broker restart loses no session | adoptable workers orphan on control EOF (`daemon_adopt.workerOrphaned`); brokers scan `<socket>.w/` at startup; smoke-broker's handover stage |
| A daemon stop still ends sessions | `'K'` to every worker on `.shutdown`, SIGTERM and a tripped fence, unless `handing_over` |
| A rig never forks a daemon from a threaded process | `src/smoke/muxrig.zig` forks the broker before any thread exists |
