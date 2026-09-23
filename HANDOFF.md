# HANDOFF: MUX-1 (session daemon package) -- written by the Fable agent 2026-09-23

ORCHESTRATOR NOTES (read first):
- The next agent must be Opus 5.5, spawn NO sub-agents, and follow the original MUX-1 brief's rules
  (zb wrapper, no stash, explicit git add, no trailers, never kill by name).
- CORRECTION: item 6 removed `migrateLegacyFsJournals` (it had ONE caller in Daemon.init) citing an
  outdated "no backwards compat" memory. That policy was withdrawn on 2026-09-22: state written by
  older daemons must keep working. RESTORE migrateLegacyFsJournals + copyJournalFile and its caller
  (and the CLAUDE.md sentence), unless it is provably dead for every on-disk layout a still-running
  or previously-run daemon could have written.
- Also double-check: `--broker` kept as no-op and still passed by autostart (good for old installed
  binaries); procinv merges broker/monolith into .daemon, but doctor must still recognize OLD monolith
  daemons that are still running. Clients must still work against an old monolith daemon.

## 1. Worktree and state

- Worktree: `/home/skerit/projects/sketerm/.claude/worktrees/agent-a5c7ee74b138d6e1b`
- Branch: `worktree-agent-a5c7ee74b138d6e1b`, base `f865463b` (master). Zero commits made. Everything
  uncommitted: 57 modified files, 11 new files.
- Two zb jobs may still be queued/finished: pid 2430722 = `zb mux` (log /tmp/claude-1000/mux1-mux.log),
  pid 2456493 = `zb mux-portable` (log /tmp/claude-1000/mux1-portable.log). Read their logs before
  relaunching; kill by exact pid if relaunching.

### What each uncommitted change is for

- src/mux/daemon.zig (items 1,3,5,6,8,10): `Daemon.role: Role = .broker` (enum broker/worker) replaces
  `is_broker`; `worker_entry: WorkerEntry`, `worker_failures`; `next_wl_id/next_pa_id/next_rt_id`
  removed; handleList/Kill/Rename dispatch `if (!self.isWorker()) return self.brokerX`, worker rename
  tail simplified (broker is authority); `reap` counts/logs worker exit status (`noteWorkerExit`);
  `idleExitCheck` counts workers only; dmabuf `!isWorker()` LINEAR-only guard removed; `dmabufSync`
  returns enum {synced, not_dmabuf, failed}; `DmabufMirror.linear_file` + `preadDmabufRows` + `capture`
  pread branch; `Session.installScreenSink` + `sinkDecanm` (VT52); migrateLegacyFsJournals/copyJournalFile
  deleted with their caller in init (SEE CORRECTION); long-path test chdirs to /tmp/sk-canon-<pid>; new
  tests: VT52, file-backed dmabuf shrink, forward_open; alias block re-pointed to split modules;
  `attachClientToSession` aliased.
- src/mux/daemon_serve.zig (1,2,4,7): now ONLY client IO + handleFrame dispatch + retire/busyReason/
  handleQuitIdle (+ test) + findChannel + WelcomeBase. Welcome built via
  `capabilities.withFlags(WelcomeBase{..}, capabilities.all)`. `.shutdown` uses `retire`.
- NEW src/mux/daemon_control.zig, daemon_udp.zig, daemon_transfer.zig, daemon_apps.zig,
  daemon_browse.zig, daemon_fsops.zig, daemon_web.zig, daemon_webengine.zig (item 7): script-generated
  split of old daemon_serve by section banners (each = same import prelude + alias lines + moved code).
  openChecked/OpenKind/Opened + test moved to daemon_fsops; `runWorker` returns u8
  (WORKER_EXIT_RUN_FAILED = 4, spawn-phase failures exit 0 since reported via 'E'); initWorker sets
  .role = .worker; addPassedClient calls the shared attach tail. New tests in control (datagram/fd
  round trip), udp (validTicketRange, refusal frame), transfer (uploadBaseName, openUploadDest,
  fileReply), browse (listingError, a real handleFileList), web (rgbFromU32, webReplyErr, worker refuses
  profile store), webengine (selfInstanceKey, engineLingerMs).
- src/mux/daemon_sessions.zig (1,5): SpawnEntry removed; prepareSpawnRequest(self, payload, shell)
  broker-only; handleSpawn = worker refuses / broker spawns; WorkerEntry + defaultWorkerEntry;
  brokerSpawn child calls self.worker_entry(...) and _exits its return; isWorker = role == .worker; hub
  sockets always hubSocketName = wl-w<pid>/pa-w<pid>/rt-w<pid>, a11y id w<pid>; clientKindNamed,
  AttachSpec, attachClientToSession (ONE tail for worker .attach and broker handoff, includes video
  needs_kf reset); handleAttach = broker->brokerAttach, worker validates then tail; tests rewritten;
  imports from daemon_control.
- src/mux/daemon_native.zig (3): LINEAR plane classified via dmod.dmabufSync: .synced -> mmap,
  .not_dmabuf -> mirror.linear_file = true (pread per commit), .failed -> importer/refusal; commit path
  turns error.BufferShrunk into wl_display.error + CloseAfterFlush.
- NEW src/mux/capabilities.zig (2,4): Flag enum (17 flags incl quit_idle), Set = EnumFieldStruct, all,
  WithFlags/withFlags (flat JSON via @Struct), flagsOf, parse, drift test. Registered in both test roots.
- src/mux/client.zig (1,2,4): Conn.caps: capabilities.Set replaces 16 bool fields
  (udp_tickets->caps.udp_ticket, lsp_support->caps.lsp); applyWelcome parses flags separately
  (malformed flag no longer poisons proto); upgradeStaleIdle sends quit_idle when advertised else old
  probe path; SKETERM_NO_BROKER removed, autostart always passes --broker (for OLD installed binaries);
  new test "stale-idle upgrade asks quit_idle when advertised and probes old daemons otherwise" (skips
  when build commit is "unknown").
- Consumers renamed to conn.caps.X (small out-of-ownership hunks): src/ipc/appdrive.zig, fsdrive.zig,
  launch_cleanup.zig, launch_cleanup_test.zig, socksbridge.zig, termdrive.zig, webprofilesremote.zig,
  src/terminal.zig, ui/browser/conflict.zig, jobs.zig, ops.zig, ui/castbox.zig, ui/editorlsp.zig,
  ui/file_transfers.zig, ui/remotectl.zig, ui/webremote.zig, ui/webstore.zig; src/mux/display.zig,
  smoke_ticket.zig, smoke_udp.zig. Mechanical rename only.
- src/mux_main.zig (1,9): broker_mode removed; --broker accepted as no-op; HELP describes broker model.
- src/procinv.zig, src/doctor.zig (1): Role.broker+Role.monolith merged into Role.daemon (label
  "daemon"); worker = daemon-mode child of a daemon-mode process; hasArg/BROKER_FLAG classification
  removed; tests updated.
- src/mux/log.zig (debugOn deleted), src/wlhost/pipe.zig (appendPoolUpdateZ deleted; decoder kept):
  dead code, zero callers.
- src/mux/daemon_cast.zig, wire.zig, daemon_fsjobs.zig, panel_relay_test.zig (.role = .worker on 9
  Daemon literals): installScreenSink at the two cast sink sites; monolith comment fixes; fsjobs imports
  FsOpReq/fsReplyErr from daemon_fsops.
- NEW src/smoke/muxrig.zig (1): forkBroker(rig, sock) forks a real broker BEFORE any thread
  (leak-checked GPA in broker, leakCheckedWorker entry per worker, Exit enum),
  SKETERM_SMOKE_BROKER_BIN=<path> execs a real binary instead; waitBroker; sessionWlDisplay (by-name
  list lookup of wl_display).
- src/smoke_mux.zig, smoke_foreign.zig, smoke_broker.zig, smoke_backlog.zig (1): converted to
  muxrig.forkBroker + sessionWlDisplay; newestWlDisplay deleted. smoke_fs.zig: only `bd.is_broker = true`
  removed + 3 comments (FILES-owned, minimal).
- NEW src/smoke_quit_idle.zig (2): probe idle, spawn late-spawn in the window, quit_idle refused,
  session survives; wired into smoke_mux (after smoke2 kill) and smoke_broker (after killing survivor).
- src/winapp.zig, src/winstream/sck.zig, src/wlhost/requests.zig (10): new tests (drag-region hit test;
  emitOne lifecycle units + odd-dim video refusal; registry bind validation, lenient unknown object,
  wl_display.sync). dist/test-test-roots.sh: winapp.zig added to GUI outlier list. tests.zig/
  tests_core.zig: registrations.
- src/mux/CLAUDE.md, docs/REMOTE.md, lifecycle.md, macos.md, display.md, mux-design.md,
  src/remoteapp.zig (header + USAGE), other smoke_* comments (9): doc rewrites.

## 2. Per item status

1. Broker everywhere / monolith removal: PARTIAL, not yet compiled. Missing: green build, all rigs
   (smoke-mux/broker/udp/tty/foreign/fuse/fs), the mux-portable x86_64 broker proof (plan:
   `SKETERM_SMOKE_BROKER_BIN=$PWD/zig-out/bin/sketerm-mux-portable /tmp/claude-1000/zb smoke-broker`;
   zb inherits env), aarch64-macos cross build (report-only), `ldd zig-out/bin/sketerm-mux`.
2. quit_idle: PARTIAL (code complete, uncompiled). Daemon handler + unit test in daemon_serve.zig,
   client path + unit test in client.zig, capability flag, rig stage in both rigs.
3. dmabuf memfd SIGBUS: PARTIAL (code complete, uncompiled). Unit test "a file-backed LINEAR dmabuf is
   read, never mapped, and a shrunk one fails the capture" ftruncates a memfd under capture.
   smoke-mux's dmabufStage uses a regular file -> exercises the pread path end to end.
4. Capability table: PARTIAL (code complete, uncompiled). Drift test in capabilities.zig.
5. VT52: PARTIAL (code complete, uncompiled). Test "DECANM switches the daemon's own parser into and
   out of VT52" in daemon.zig.
6. Dead code: DONE pending compile (SEE CORRECTION about migrateLegacyFsJournals).
7. daemon_serve split: PARTIAL. Files generated and AST-clean (zig ast-check passes; test-test-roots.sh
   passes: 379 modules). daemon.zig not yet split (candidates: controller lease section ~line 4318,
   tick fd-set building, lsp bridge, channels). Not compiled.
8. Long-path test: DONE pending compile.
9. Docs: DONE (see list above).
10. Tests for untested logic: DONE pending compile.
11. macOS remote audio: NOT DONE, BLOCKED (needs a Mac to build and verify). docs/REMOTE.md states audio
    is consumed but not played on a macOS client.

## 3. Build/test state

- Last completed build: `zb mux` FAILED with one error (runWorker returning void where u8 expected);
  FIXED since. Nothing has compiled since. No zb test/test-core on this tree yet.
- zig ast-check passes on every touched file; dist/test-test-roots.sh passes.

## 4. Half-edited / check first

- handleAppList docblock cut: FIXED (moved into daemon_apps.zig). Verify other split boundaries
  compile: daemon_fsops.zig concatenates two ranges, daemon_transfer.zig two ranges; every new module
  carries the FULL old import prelude.
- daemon.zig alias block (~line 3458) was rewritten by script: declares all nine daemon_* module consts
  inside Daemon; check `pub const initWorker/runWorker` still resolve.
- smoke_broker.zig: `survivor` (a const in main) is killed before the quit_idle stage; confirm scope.
- smoke_quit_idle.zig uses client_mod.Conn.probe(allocator, conn) (Conn by value, returns Conn).
- daemon_browse.zig new test uses Session alias with `session: Session = undefined; session.exited = false;`.

## 5. Design decisions

- Role enum (not control_fd-keyed): Daemon.role (.broker default from Daemon.init, .worker from
  initWorker) so pure-logic tests can host sessions with .role = .worker and no control socketpair.
- Hub naming by pid only (hubSocketName); rigs must look paths up by session name
  (muxrig.sessionWlDisplay via list.wl_display); smoke_backlog's mtime heuristic replaced.
- Rigs fork the broker as a separate process (fork from a threaded process is a deadlock hazard once
  the broker forks workers). Broker child has its own safety GPA; Daemon.worker_entry hook lets the rig
  run each worker on a fresh GPA; broker counts nonzero worker exits (worker_failures) and exits 6 if
  any (signals only logged since smoke-broker SIGKILLs a worker on purpose).
- --broker kept as a no-op and still passed by client autostart so an older installed binary comes up
  isolated; autostartDaemon (remote --proxy/--udp-listen) execs bare /proc/self/exe (same new binary).
- Merged attach tail attachClientToSession(self, cl, s, AttachSpec, how) fixes the needs_kf bug.
- quit_idle busy = live workers/sessions, running|paused fs jobs, uploads/downloads, debug jobs, open
  byte channels; idle clients do NOT block (they get .gone). Client keeps old probe+.shutdown only for
  daemons without the flag.
- dmabuf: classification by DMA_BUF_IOCTL_SYNC: ENOTTY = not a dma-buf = never map (pread per commit);
  real dma-buf size is immutable so mmap is safe. Shrink = protocol error, like wl_shm. Rejected
  "pread everything" (real dma-bufs have no read op) and "mmap with SIGBUS handler".
- Capability table: Conn.caps: Set (renamed 16 fields across ~20 files). WithFlags uses Zig 0.16 @Struct
  to append flags FLAT (old clients read top-level keys). Flags parsed separately from profile fields.

## 6. Gotchas

- Build queue: 3 slots; with 6 agents every zb waited 20-40 min. ALWAYS setsid nohup zb ... & and poll.
  Use `zig ast-check <file>` (no slot) between builds. (With one agent at a time this is much better.)
- The Bash tool's worktree guard refuses commands with $(git ...), sed with computed args,
  `bash <script>`, or complex pipelines; use plain separate commands or a python script file.
- Client.Kind is enum(u8); wire.peelFrame(cl.wbuf.items) -> ?{frame, consumed} for reply assertions.
- std.enums.EnumFieldStruct and @Struct(layout, backing, names, types, attrs) exist in this Zig.
- smoke_broker's survivor must be killed before the quit_idle stage (asserts idle daemon, waits up to
  4s for worker reaps).

## 7. Ordered next steps

1. Read mux1-mux.log; fix compile errors (expect some in split modules and new tests). zb test-core,
   zb test (background), fix failures.
2. zb mux-portable and zb mux-portable -Dportable-target=aarch64-macos; ldd zig-out/bin/sketerm-mux.
3. Rigs: smoke-mux, smoke-broker, smoke-udp, smoke-tty (check build.zig; may run inside smoke-mux),
   smoke-foreign, smoke-fuse, smoke-fs. Then the portable proof via SKETERM_SMOKE_BROKER_BIN.
4. Optional daemon.zig seam split with unit tests.
5. Commit in logical groups: dead code+long-path+VT52+dmabuf; capability table + consumers; quit_idle;
   broker/monolith + rigs; split; tests; docs. No trailers, gitmoji subjects.
6. Final report + SESSION.md paragraph; list every out-of-ownership file (capability consumer renames,
   dist/test-test-roots.sh, src/tests.zig, src/tests_core.zig, src/smoke_fs.zig, src/terminal.zig).
