# HANDOFF: FILES-1 (file manager: safety, structure, dedup) -- written by the Fable agent 2026-09-23

ORCHESTRATOR NOTES (read first):
- The next agent must be Opus 5.5, spawn NO sub-agents, and follow the original FILES-1 brief's rules
  (zb wrapper, no stash, explicit git add, no trailers, never kill by name).
- Compat policy: old daemons must keep working with newer GUIs (and reverse). The agent kept all compat
  (item 6). Keep incomplete.zig as a READ-ONLY legacy reader, as planned below.
- src/mux/daemon.zig and daemon_serve.zig also have big uncommitted changes in the MUX-1 worktree
  (daemon_serve was split into 8 modules there; `homedir` reply lives in one of them after the split).
  The FILES tiny hunks there will need re-applying at merge time; coordinate via the orchestrator.

## 1. Worktree and state

- Worktree: `/home/skerit/projects/sketerm/.claude/worktrees/agent-a3e2f170d30a086e1`
- Branch: `worktree-agent-a3e2f170d30a086e1`, base `f865463b`. Zero commits. Uncommitted: 43 modified,
  8 new files (`git diff --stat`: +1481/-3680).
- A `zb test` (pid 2441761, log /tmp/claude-1000/files1-test2.log) may still be queued/running or done.
  Read its log first; kill by exact pid before a rebuild if still alive.

### New files
- src/util/xdg.zig (item 7): the ONE state-dir rule (stateDir, statePath(allocator, rel);
  $XDG_STATE_HOME/sketerm else $HOME/.local/state/sketerm, NO /tmp fallback, error.NoStateDir). Test
  included. Registered in both test roots.
- src/util/dirsweep.zig (item 7): the one "delete our old files" walk (sweep(dir, Policy{prefix,
  suffix, max_age_secs, max_files, trim_extra}), only own regular files). Test (cap 3). Both roots.
- src/mux/crosscopy.zig (item 8): cross-host copy engine cut out of fsjob.zig (old lines 2320-4552,
  runCrossCopy -> pub fn run, durableCancelRequested pub) + its six tests. Reaches fsjob's runtime via
  aliases (fsjob.durable_state, emit*, Progress, Spec, CrossDurable, saveCrossPhase, emitCopyDone,
  stampEntry, cancelRequested, sleepMs). Both roots.
- src/ui/browser/prompts.zig (item 8): three popover prompts (entryDialog/onEntryDialogActivate,
  onMenuTags/onTagsActivate, onMenuBatchRename/onBatchRenameApply) moved out of ops.zig; ops.zig gained
  pure verbs createEntry(kind, name), setTags, batchRenameSelected. view.zig aliases and menu.zig imports
  repointed.
- src/filebrowser/bypass.zig (item 3): GTK-free rules (Identity/sameFile: mtime-to-the-second + size for
  files, bareHost, resolve(source, known, remembered) -> host|ambiguous, hostPath/mountPath/within).
  Tests; both roots.
- src/ui/browser/mountbypass.zig (item 3): GTK side. begin (probe: dial host, stat both sides through
  the LOCAL and the remote daemon), askHost (AdwAlertDialog with candidates + "Remember for this mount"),
  feed (consumes stat replies), settle (reroutes via navigateMode(.reroute) and linkTab),
  hostReady/hostDied (fallback to mount path), verifiedFor cache, onNavigated (drops link when leaving
  the export).
- src/filebrowser/selection_set.zig (item 5): SelectionSet (ordered owned paths + StringHashMap index,
  add/remove/toggle/clear/replace/retain/removeWithin/contains/last/generation), 3 tests incl a 60k-row
  linear-time check. NOT registered in tests.zig/tests_core.zig and NOT wired into BTab.
- src/filebrowser/transfer.zig (item 4): State = transfers.State, active(), legal(from,to) transition
  table, Liveness{state,claimed,retired}.live()/driven(), admissible(own, foreign_running_dest_keys,
  scratch, out) wrapping xferqueue. 3 tests. NOT registered and NOT wired.

### Modified files
- src/ipc/fsdrive.zig: item 9 (startCopy* x4 -> startCopy(src,dst,CopyOpts{resumable,client_token,
  conflict,dir_mode,no_replace}); startCrossCopy* x4 -> startCrossCopy(src_host,src,dst_host,dst,
  CrossOpts{resumable,client_token,delete_src,no_replace,dial_tries,transfer_token}); removed dead
  startThumbnail); item 7 (Reply pub = THE fs_reply shape incl kind/state/done/total/file/files_*/apps/
  dirs/trash; new pub WireApp, WireUserDir, DeltaWire, JobEventWire + comptime drift check vs JobEvent;
  stashJobEvent copies fields by inline for); item 2 (HostDirs.trash parsed in hostDirs).
- src/ui/browser/types.zig: wire mirrors -> aliases (WireEntry=fsdrive.Entry, WireReply=fsdrive.Reply,
  WireDelta=fsdrive.DeltaWire, WireJobEv=fsdrive.JobEventWire, WireApp, WireUserDir; two WireReply tests
  kept); HostConn.trash_dir, trashFilesDir(), trashSpec(), templates_cache; NavigationIntent.reroute;
  BypassLink, OwnedAlias; BTab.bypass. terminalEv() callers renamed to .terminal() (gitstat/diffview/
  mediacols/search/props).
- src/mux/fsjob.zig: pub const Op enum (moved here from daemon.zig), PART_SUFFIX/LINK_PART_SUFFIX
  constants, serve dispatches via stringToEnum(Op) + exhaustive switch, engine + 6 tests removed,
  sleepMs/cancelRequested pub, Progress/Str methods and emit helpers pub, trashRoot delegates to fsserve.
- src/mux/daemon.zig (MUX-owned, tiny): FsJob.Op = @import("fsjob.zig").Op; removed fsOpFromName alias.
- src/mux/daemon_fsjobs.zig: removed duplicate fsOpFromName; its two callers use jobOpFor.
- src/mux/daemon_serve.zig (MUX-owned, tiny): homedir reply gains `trash` (fsserve.trashFilesDir).
- src/mux/fsserve.zig: new trashRoot, trashFilesDir, envOpt + test (the one trash rule).
- src/filebrowser/jobop.zig: fromWire is an exhaustive switch over fsjob.Op (drops nonexistent "flat";
  keeps inline "delete"); test extended.
- src/filebrowser/paths.zig: trashFilesDir delegates to fsserve; BypassHit = mounts.Hit; mountBypass =
  mounts.detect; isSketermMount walks mounts.forEach (test hook covers it).
- src/util/mounts.zig: Hit.root(), TABLE_OVERRIDE_ENV = "SKETERM_MOUNT_TABLE" test hook read by forEach;
  test extended.
- src/filebrowser/{places,viewmem,registers,transfers}.zig: paths via xdg.statePath (no /tmp fallback).
  places.zig gained MountAlias + Places.mount_aliases.
- src/ui/browser/places.zig: renderTrashRow (local row spelled local:, remote section gets its own
  Trash row from hc.trashSpec); mount_aliases persisted/merged/installed like searches.
- src/ui/browser/menubar.zig: goTrash uses tab.hc.trashSpec.
- src/ui/browser/conn.zig: stores rep.trash; routes replies to mountbypass.feed; mountbypass.hostReady
  in wireReady, mountbypass.hostDied in hostDied.
- src/ui/browser/nav.zig: dead onTabCloseClicked removed; navigateMode bypass block rewritten (verified
  mount -> reroute + linkTab; else mountbypass.begin); .reroute history intent; commitNavigation calls
  mountbypass.onNavigated.
- src/ui/browser/view.zig: dead aliases removed; mount_aliases, bypass_probes, bypass_verified + deinit;
  prompts aliases.
- src/ui/browser/locbar.zig: host label "<host> via sketerm" + tooltip when tab.bypass is set.
- src/ui/browser/compare.zig (item 1): Execute gathers .delete rows, AdwAlertDialog lists every doomed
  host:path (cap 12), on confirm starts `trash` jobs (never delete_tree) then runs the copies;
  PendingExecute re-resolves the compare window by serial; doc/labels updated.
- src/ui/browser/templates.zig + menu.zig (item 12): HostConn.templates_cache (names listed through the
  daemon, chunk-accumulated, refreshed on every New-menu open); appendTemplateItems renders from cache
  for local AND remote; old opendir path survives only as appendLocalTemplatesFallback for a daemon that
  reports no templates dir.
- src/ui/viewer.zig (item 11): LoadTarget.cached: ?CachedConn + conn_poisoned; takeConn/giveConn; fetch
  reuses the kept connection, redials once on transport error; fetchOn is the per-connection body.
  sweepOpenCopies -> dirsweep; dead textureFromDecoded removed.
- src/ui/browser/open.zig, preview.zig: sweeps -> dirsweep (REMOTE_THUMB_EXT constant).
- src/ui/browser/{render,sidewidgets}.zig, src/filebrowser/{colkeys,gitstatus,model}.zig,
  src/ui/file_transfers.zig (submitUpload), src/ipc/fstransfer.zig: item 10 dead code removed;
  fstransfer uses fsjob.PART_SUFFIX.
- src/ipc/mcp.zig (MCP-owned, one line): fs.startCopy(src, dst, .{ .resumable = ... }).
- src/smoke_fs.zig: call sites rewritten to the collapsed copy API and fsjob.PART_SUFFIX/LINK_PART_SUFFIX.
- src/tests.zig, src/tests_core.zig: registered mux/crosscopy.zig, util/xdg.zig, util/dirsweep.zig,
  filebrowser/bypass.zig.
Out of ownership: src/mux/daemon.zig, src/mux/daemon_serve.zig (tiny), src/ipc/mcp.zig (one line),
src/tests.zig, src/tests_core.zig.

## 2. Per item status

1. DONE in code (compare confirmation + trash + doc). Not green-compiled; no e2e stage.
2. DONE in code (daemon trash in homedir; HostConn.trashSpec; local row local:; remote Trash row;
   Go>Trash host-aware; old-daemon fallback derives from the host's reported home). No e2e stage.
3. PARTIAL: rules + GTK plumbing written; never compiled. Missing: fake-SSH rig test (smoke_fs stage with
   a mount-table file whose mountpoint IS the host root dir since the fake host is localhost, plus a
   mismatch and an unreachable case; and/or an e2e stage).
4. PARTIAL: only filebrowser/transfer.zig exists (unwired, unregistered). Design in section 5.
5. PARTIAL: only filebrowser/selection_set.zig exists (unwired, unregistered). 144 `tab.selected` uses
   remain on the old ArrayList.
6. DONE by construction (all compat intact).
7. PARTIAL: done: shared wire structs + drift check, one job-op home, .skpart constants, xdg helper,
   three sweeps -> dirsweep. NOT done: two sync-back watch impls (file_transfers.Watch vs
   types.EditWatch) and two retry timers (fold into item 4).
8. DONE in code: crosscopy.zig and prompts.zig splits (test-core compiled fsjob/crosscopy green once).
9. DONE (test-core green).
10. DONE (14 symbols removed after zero-caller greps).
11. DONE in code; untested at runtime.
12. DONE in code; untested.
13. NOT STARTED (CLAUDE.md rewrite, git rm docs/filebrowser-roadmap.md, inventory fold-in, preview.zig
    ~17-20 comment, viewer.zig naming). compare.zig header already fixed.
14. NOT STARTED (unit tests for menu/props/view/compare/open/templates/ui/portal; e2e stages; smoke-fs).

## 3. Build/test state

- zb test-core (log /tmp/claude-1000/files1-testcore2.log): 2712 pass, 6 skip, 1 fail (dirsweep cap
  test, since fixed to cap 3).
- zb test #1 (files1-test1.log): 3 compile errors, ALL FIXED (viewer.zig unused `variant`; compare.zig
  text.writer() -> std.Io.Writer.Allocating + toOwnedSliceSentinel(0); paths.zig
  SketermMountWalk.visit made pub).
- zb test #2 (files1-test2.log): result unknown; first compile of mountbypass.zig, prompts.zig,
  templates cache, viewer conn reuse, bypass wiring, places mount_aliases. Expect more compile errors.
- Never run: zb mux-portable (+ aarch64-macos), ldd, zb smoke-fs, any smoke-e2e stage.

## 4. Half-edited / inconsistent now

- selection_set.zig and transfer.zig are unregistered: dist/test-test-roots.sh FAILS the build until both
  are added to tests.zig AND tests_core.zig (both GTK-free).
- mountbypass.zig never compiled; likely nits: confirm.Response.label wants [*:0]const u8 (passing
  &labels[i], a [300:0]u8 array pointer, OK); Ask.hosts is [MAX][]u8 with count; check self.tabAlive exists
  on BrowserView (ops.zig alias).
- places.zig capturePlaces calls cloneAliases(allocator, self, &.{}); captureMergedPlaces passes
  sources.mount_aliases (optional). Unbuilt.
- menu.zig buildCreateNew: "From Template..." row shows only while the cache is cold; verify
  hc.dirs_known/templates_dir semantics compile.
- types.zig imports templates.zig which imports types.zig (circular, fine in Zig).
- src/ui/browser/CLAUDE.md is stale (item 13).

## 5. Design decisions

- Wire shapes: fsdrive.Reply/JobEventWire/DeltaWire/Entry are the declaring home; browser aliases them.
  JobEvent (arena-owning) drift-checked vs JobEventWire at comptime; stashJobEvent copies by field
  iteration. Rejected: @Type-generated JobEvent (loses methods used by MCP files).
- Job-op vocabulary lives in fsjob.Op; daemon's FsJob.Op and jobop.fromWire derive from it.
- Trash: fsserve.trashRoot/trashFilesDir(data_home, home) is the one rule; daemon reports it in
  homedir; GUI fallback for old daemons applies the same rule to the host's reported home.
- Mount bypass: never silent. First visit lands on the mount; a probe stats the path through BOTH
  daemons and reroutes only on bypass.sameFile (kind + mtime-to-the-second + size). Ambiguity = several
  known host strings naming the same machine (bareHost strips transport/user); asked once, remembered in
  places.json mount_aliases. Verified mounts cached per view; dead host -> tabs fall back to
  bypass.mountPath via NavigationIntent.reroute (history untouched). Test hook:
  SKETERM_MOUNT_TABLE=<file in /proc/mounts format>.
- Transfer state machine (item 4) PLANNED design, not implemented beyond transfer.zig:
  - The ledger Intent (file_transfers.zig) IS the one record keyed by token; transfer.zig owns legality
    (legal(from,to)), liveness (Liveness.live/driven) and process-wide admission (admissible).
  - Add Service.setState(it, new) validating with transfer.legal (log illegal, still apply first pass);
    convert the ~50 `it.state = .X;` sites to it. Add Intent.claimant: ?*anyopaque set wherever
    claimed = true is set with a known driver (newUserCopy needs an owner param; handIntentTo,
    materializeUserBatchItemState, adoption paths). Add Service.liveness(token) ?transfer.Liveness.
  - Replace jobs.copyTokenActive (double-start guard) with liveness.driven() and copySuccessorActive
    (panel buttons on a dead row) with liveness.live(). Caveat: newUserCopy creates intents already
    .running and startBatchTransfer calls materializeUserBatchItem (claimed=true) BEFORE the guard, so
    claimant must be assigned after the guard; the guard tests claimant != null.
  - Admission: pumpCopyQueue adds service.foreignRunningDests(self) (running/submitting intents with
    dest_key != 0 whose claimant != this view, incl service-driven downloads); Service.pump counts
    mediated running intents. Two windows copying to one disk then serialize.
  - Interrupted copy: replace incomplete.record/clear writes in jobs.zig with a service query
    interruptedCopyExists(src_host,src,dst_host,dst) over failed/canceled/waiting_retry intents; keep
    incomplete.zig READ-ONLY as legacy fallback; delete only its writers.
  - Retry timers: Service.onTransferRetry becomes the only transfer-retry timer; for CLAIMED intents it
    calls a new driver callback retry_due(ctx, token) that the view maps to submitRetry on its
    retry_pending entry; mediated_retry_tokens disappears; the view timer shrinks to the ack re-send
    (copy_acks).
  - Panel: give every Row a token (conflict/probe rows via the batch item token) and dedup once by token
    in groupedRows; the 9 kinds stay (collapsing to one row kind is a larger UI rewrite; report PARTIAL
    or do it if time allows).
  - Rejected: a separate in-memory TransferTable beside the ledger; fail-closed illegal transitions on
    the first pass.
- Selection (item 5) PLANNED: BTab.selected becomes SelectionSet (reads tab.selected.items ->
  tab.selected.items(), writes via add/remove/clear/replace). One visibility rule =
  views.pruneSelectionToVisible as set.retain over the known-visible map (hidden known rows dropped,
  unknown kept). GTK derive: colview.syncSelectionFromPaths and the icons restore loop become one pass
  with set.contains (O(n)); GTK->model (syncSelectedMirror, onGridSelectionChanged) keep "rebuild from
  GTK" semantics via clear+add; countSelected reads set.count() (colview selmodel is stale in icons mode);
  keepOrSelect/menuTargets/applyPendingSelect use contains. Keep tab.rendering but set it inside the
  derive functions only. forgetDeleted -> set.removeWithin (plus the two other lists).

## 6. Gotchas

- Bash calls are refused when a command mixes $(...)/sed -i -e '..r file'/perl with computed args in ways
  the worktree guard cannot verify; split into plain commands (Read/Edit tools, or perl with literal
  scripts).
- std.ArrayList(u8) has no writer() here; use std.Io.Writer.Allocating (.init(alloc), &a.writer,
  toOwnedSliceSentinel(0)).
- dirsweep.sweep bounds count-trim collection at 2x max_files; tests must use a cap that sees every file.
- confirm.present copies nothing: Response.id/label must outlive only the call, but ctx must outlive the
  dialog (heap).
- smoke_e2e: private daemons are spawned BEFORE SKETERM_SSH is exported, so a local daemon coordinating a
  cross-host paste would call the REAL ssh; export the fake-ssh path before line ~508 for a cross-host
  paste stage. Both e2e daemons trash into the same $XDG_DATA_HOME (HOME not isolated), so a remote-trash
  stage must isolate XDG_DATA_HOME for the remote daemon (respawnRemoteMux env).
- Transfer Center controls are icon-only (no OCR text): pause media-playback-pause-symbolic, resume
  media-playback-start-symbolic, retry view-refresh-symbolic, cancel process-stop-symbolic, dismiss
  window-close-symbolic; tooltips exist. Compare/Sync: Paste Special > "Compare / Sync with Copied..."
  with a copied directory on the clipboard.
- newUserCopy records intents as .running at creation (ledger state lags the GUI phase until item 4).
- adoptMediated's non-user-copy branch scans self.transfers itself; copyTokenActive skips that list (the
  double-start gap the audit named).

## 7. Ordered next steps

1. Kill pid 2441761 if alive (exact pid); read /tmp/claude-1000/files1-test2.log.
2. Register filebrowser/selection_set.zig and filebrowser/transfer.zig in BOTH src/tests.zig and
   src/tests_core.zig (next to filebrowser/bypass.zig).
3. zb test-core, then zb test; fix compile errors (expect some in mountbypass/places/menu/templates/
   viewer). Commit finished pieces in logical commits (1, 2, 7-wire, 7-jobop, 7-skpart, 7-xdg,
   7-dirsweep, 8-crosscopy, 8-prompts, 9, 10, 11, 12, 3).
4. zb mux-portable (+ -Dportable-target=aarch64-macos), ldd zig-out/bin/sketerm-mux; zb smoke-fs.
5. Item 5: wire SelectionSet into BTab per section 5; adjust tests in colview/conn/views/selection/nav;
   zb test.
6. Item 4: setState + claimant + liveness; replace the two scans; process-wide admission;
   interrupted-copy query + incomplete.zig writers removed; single retry timer; panel token dedup. Unit
   tests in file_transfers.zig (foreign admission, liveness after retry/finish, interrupted match).
   zb test + zb smoke-fs.
7. Item 3 test: smoke_fs stage via SKETERM_MOUNT_TABLE (same-machine identity, mismatch, unreachable).
8. Item 13: rewrite src/ui/browser/CLAUDE.md (state files: places.json incl mount_aliases, viewmem.json,
   registers.json, file-transfers.d, legacy incomplete-copies.json read-only; fstransfer role; bypass
   rules; templates via daemon), fold inventory's still-true content in, git rm
   docs/filebrowser-roadmap.md after moving decisions 1/4/5 (drop 2 and 3 as false), fix preview.zig
   ~17-20, decide viewer.zig naming.
9. Item 14: unit tests (menu template rows from cache, props, view, compare deletes/confirm body, open,
   templates Cache chunking, ui/portal); e2e stages with _ONLY filters: cross-host paste, Transfer Center
   pause/resume/cancel/retry, conflict dialog, Compare/Sync + delete confirmation, remote Trash.
10. Final: zb test, zb test-core, zb smoke-fs, own e2e stages, no leftovers; final report + SESSION
    paragraph.
