# Mux (durable sessions)

`sketerm-mux` is a single-threaded poll-loop daemon owning one PTY + Parser + authoritative
`Screen` per session. The wire protocol (`src/mux/wire.zig`) carries **parsed events, never
re-encoded escape sequences** — append-only FrameType/EventTag bytes, every parser `Event`
round-trips losslessly. Attach = sequence-stamped `Screen` snapshot (`src/mux/snapshot.zig`) +
live event stream. **Every `Screen` field is classified `carried` / `derived` / `transient` by
`snapshot.zig`'s `field_policy`, and a field that is not classified fails the build.**
Serialize, restore and the test comparator each hand-enumerate their own subset of a 130-field
struct, which is how persistent app-driven state twice ended up silently dropped on every
reattach; the table is the declaring home that makes the omission a compile error instead.

**Process model: one broker, one worker per session, nothing else.** The listening process
(`Daemon.role == .broker`, what `Daemon.init` creates) holds no session: `spawn` forks a WORKER
(`role == .worker`, `initWorker`/`runWorker`) that owns exactly one session and receives its
clients as fds passed over the broker<->worker control socketpair (`'A'` datagram,
`PassedClient`), so a crashing shell or app takes down only its own worker. There is no third,
single-process role any more: every session-hosting branch runs in a worker, and both arrival
paths of a client (`.attach` on a worker-owned connection, the broker handoff) end in the ONE
`attachClientToSession` tail, so a step added there (the video keyframe reset, identity-first,
the controller lease) cannot be missed by either. Per-session sockets are named by the OWNING
PROCESS (`wl-w<pid>`, `pa-w<pid>`, `rt-w<pid>`, `hubSocketName`); nothing derives them, the
spawn `.ok` and `list` carry them. `sketerm-mux --broker` is accepted and changes nothing; the
client autostart still passes it so an OLDER installed binary comes up isolated too, and clients
keep working against an old single-process daemon (the wire is the same). The forked child runs
`Daemon.worker_entry` (`WorkerEntry`; the default is `runWorker` on the broker's allocator),
which is how the rigs give every worker a leak-checked allocator of its own; the broker counts
nonzero worker exits in `worker_failures` and logs signal deaths. `fork` from a process with
other threads is a latent deadlock, so a rig never hosts a daemon in a thread:
`src/smoke/muxrig.zig` forks the broker as its own process before any thread exists (or execs
`SKETERM_SMOKE_BROKER_BIN`, how the static-musl build is driven through
spawn/attach/echo/list/kill), and its exit status carries the daemon-side leak verdict. `sketerm
doctor` (`procinv.zig`) classifies every daemon-mode process as `.daemon` and a daemon-mode
child of one as `.worker`, so an old single-process daemon is still listed and still resolves as
its sessions' holder. **Spawn and attach are two round trips, so a short-lived child can exit
before its spawner's attach reaches the worker**: a session that exits with no terminal viewer
EVER attached is held for `Daemon.exit_hold_ms` (10s), and an attach to it gets the final
snapshot, the log push and `.exit` through `attachClientToSession`/`deliverExit`. Reaping it at
once turned every quick command that beat its attach into "spawn failed" (scp_put targets);
clients of a daemon without the hold read the exit from its tombstone instead
(`launch_cleanup.Guard.ended`).

**Two shared primitives the daemon side keeps re-reaching for.** `channel_pump.zig` is the
libc-only nonblocking local-fd <-> byte-channel pump behind port forwarding, the SOCKS bridge,
the remote web helper and the exported mux-client SDK. `Local.enqueue` is all-or-nothing against
`out_limit`: a payload that does not fit returns `error.QueueLimit` and leaves the queue
byte-identical, because half a payload is a corrupted stream — the caller applies backpressure,
it never drops the tail. Every poll goes through `wait`, which retries EINTR itself and reports
a cancel-fd wakeup as `.cancelled`, distinct from `.timeout`/`.failed`; a caller that treats
those alike hangs or spins. `fs_boundary.zig` orders streamed file-service snapshots against
live deltas. Daemon side, `Server` coalesces mutation NAMES (re-statted after the fact, so a
name is a fact and a stale payload impossible) and counts overlapping snapshots rather than
stacking them; client side, `Client` buffers delta payloads under a generation stamp minted per
`begin`, so a superseded snapshot's final chunk is ignored instead of applied. Both are BOUNDED
(128 names / 512 payloads / 1MB) and EVERY overflow, allocation failure included, degrades to
`resync` — buffer discarded, consumer re-lists. Keep it that way: a busy directory must cost a
re-list, never the daemon's memory.

**Nothing a peer does may block the loop or grow a queue without end.** A worker's messages to
its broker go through `daemon_control.controlTrySend`, and the caller handles a refusal; a
redial from inside a server loop is bounded by `REDIAL_MS` (1 s). An EVENTS batch larger than
`wire.MAX_EVENTS_BODY` is sent as a snapshot instead, a viewer with a backlog gets ONE snapshot
once it drained, and a resize to the size a session already has answers only its sender. A
`Client`'s queue is consumed by moving `wbuf_head`; sliding `wbuf` on every write made a large
snapshot quadratic.
**A snapshot is no backlog.** What decides that a viewer fell behind counts only what waits after
its newest snapshot (`Client.queuedSinceSnapshot`): a snapshot may be larger than `EVENTS_BACKLOG`,
and counted as one it called for the next, without end on a slow link while the session printed.
**A worker with nothing timed to do sleeps 5 s, everything else ticks at 500 ms** (`Daemon.restMs`,
`quietWorker`). Whatever `tick` or `reap` does by the CLOCK, rather than because a descriptor is
ready, must be in `quietWorker`'s list or clamp the poll timeout itself as `castTick` and
`framesTick` do; missing from both it runs up to 5 s late, and only on an idle session.
**macOS: a closed peer of a control channel is reported ONCE**, to whichever call comes first, a
send included. Whoever polls one also asks `platform.controlPeerGone`. The close does not wake a
poll or recv that waits already, so a wait on one needs a timeout.
**macOS: a passed socket can die unread** once its sender has closed its own copy
(`platform.sockets_die_in_transit`). Keep one until the receiver has the socket:
`Worker.holdInTransit`, or a pipe's end sent along as `daemon_stream.answer` does.
**macOS: a poll that asks for nothing hears no hangup.** Ask for `POLLHUP`, never `events = 0`.
**One socket has two spellings.** A daemon exports the resolved path, an environment gives the plain
one, and on macOS they always differ (`$TMPDIR` is behind the `/var` link). Compare two of them
with `sockpath.sameSocket`, never byte by byte.

**A copy resumed by path is a NEW job** under the request's own policy, which takes over the
failed job's stage (`<id>.copy`; `keep_partial` is what keeps one) and starts again when the
source changed. A helper process is adopted after a restart by its `--job` argv, never by pid
alone: pids are reused.

GUI side: `Terminal.initRemote` has no PTY/worker — the socket is watched via `g_unix_fd_add`,
EVENTS apply directly, SNAPSHOT swaps `terminal.screen` wholesale and re-wires the sink.
`writeRaw`/`requestResize` send frames; the GUI holds no `Pty` at all. In the daemon `Pty.reap`
sets `child_pid = -1`, and `Pty.reap`/`Pty.closeAndReap` guard on `child_pid <= 0`: do not
remove that, or a reaped pty calls `waitpid(-1)` and reaps another child. Host strings: `null`
= local, `"user@box"` = automatic, `"ssh:box"` = SSH, `"udp:box"` = UDP, `"tor:box"` = forced
Tor-routed SSH, `"route:a/b#key"` = a route (above), `"sock:/path"` = a local daemon socket.

User entry points: `sketerm ssh [-u] <host>`, `sketerm mux [host] [list|attach <name>|new|kill
<name>]`, bare `sketerm mux` = TUI picker, "New Durable Tab" in the palette.

**Every connect to another computer is a login, and a server locks out who fails too often.**
`Conn.login` notes what comes of each one in `logins.zig`, and no ssh follows a `LoginRefused`.
A timer, a poll or a restore says who it is (`ConnectOptions.who`, never `.user`) and dials on a
worker thread, since it may have to wait for another dial there (`.unattended_now` never waits).
A shared connection that is up takes no login: the deployment check rides it (`Leg.ride`), since a
refused check ends the connect.

**Welcome capabilities have ONE declaring table**, `src/mux/capabilities.zig`: `Flag` lists
every boolean flag with its meaning and the client-side fallback for its absence,
`capabilities.all` is what the daemon advertises (`WithFlags` appends the flags FLAT to the
welcome's other fields — old clients read top-level keys), `Conn.caps: Set` is the client's
declaration, and `capabilities.parse` is the reset-and-parse every welcome applies. Adding a
flag is one enum member; the drift test proves it is advertised, parsed and reset. Keep every
flag forever: old daemons lack the ones they predate, and a client gates each gated frame on its
flag.

A cut whose target's disk refused a write deletes no source any more, ever: `CrossCopy.refuse`, and
`docs/internals/files.md` before you change how a cut syncs, compares or ends.

## Reference: `docs/internals/mux.md`

The measured detail, wire behaviour and hard-won reasons live there, one
section per title below. **Read the section before changing the code it
covers** (`grep -n '^## ' docs/internals/mux.md`, then read that range), and
put new detail there rather than here.

- Transports, all speaking the same protocol
- Browser helper bridges
- Streams to any host (`stream_open`, `src/mux/daemon_stream.zig`)
- Debugger access is a daemon privilege (`app_debug`)
- Wayland app forwarding (proto v2)
- Forwarded apps draw at 60 per second
- Forwarded-app video (`pool_vtile`, see `docs/app-video.md`)
- shm pools are never mapped
- Rootless Xwayland for external displays
- External display sessions + the controller lease
- Host clipboard paste into forwarded apps
- Cast playback sessions
- Stale daemons self-upgrade when idle
- The per-user daemon runs in its own systemd scope (`src/mux/ownunit.zig`, docs/lifecycle.md "Daemon processes")
- A daemon whose socket path was removed binds it again (`src/mux/relisten.zig`, docs/lifecycle.md "Runtime-dir removal")
- Tombstones (`src/mux/tombstones.zig`, capability `tombstones`)
- Foreground signals (`fg_signal`/`fg_signal_reply`, 37/100, capability `fg_signal`)
- The computer and its sessions in the `.list` reply (capability `machine_facts`)
- Peers (`src/mux/peermail.zig` store + wire bodies, `daemon_peers.zig` wiring, capability `peers`)
- Session identity and durable-job namespace compatibility
- Panel routing is one compatible presenter per session attachment, no binding
