<!-- Moved out of the root CLAUDE.md so it loads only when working in this
directory. The root file keeps a pointer and the non-negotiable invariants. -->

# File browser (`sketerm files`)

UI in `src/ui/browser/` (BrowserView per pane, `BTab` tabs on a GtkNotebook), pure helpers in
`src/filebrowser/`. **The GUI never touches the disk**: every file op (list/trash/delete/copy jobs)
goes to the daemon via `sendOp`/`startDaemonJob` — so env-isolation in tests must isolate the
DAEMON's env too (trash resolves against the daemon's `$HOME`, not the GUI's).

**Listings stream.** The daemon stats entries in time-boxed batches from a tick pump
(`pumpFsListings`, never inside the fs_op callback — one slow NFS dir must not stall the poll loop)
and ships them as the `fs_reply more:true` chunk run; the GUI renders every chunk as it lands and
commits a navigation on the FIRST one. Child counts ("N items") are deliberately NOT in listings —
they follow as upsert deltas on the open view. Don't reintroduce synchronous whole-directory work
into `handleFsOp`. **close_view aborts an in-flight listing** (terminator reply with `aborted:true`;
every closeViewOf call site cancels its pending FIRST, so the terminator never lands on a live
accumulator) — statting on for a dead view queues bytes AHEAD of the client's next request, which is
dead-UI on slow links. GUI side: socket-driven renders go through `scheduleListingRender` (120ms
leading-edge throttle, render.zig), count deltas take the `Dir.countOnlyIndex` fast path (in-place
write + `colview.refreshEntryRow` single-row resplice — `children` is never a sort input) instead of
the full-model rebuild, and remote thumbnails fetch `REMOTE_THUMB_CONCURRENCY`-wide (pool in
`BrowserView.remote_thumbs`, queue purged on navigation). **renderList splices a WINDOW, not the
whole store**: unchanged rows (identity = path/depth/zebra-parity, minus `BTab.changed_paths`) keep
their exact GObjects so GTK never rebinds them — that is what makes a delta storm hover-stable;
content mutations outside the delta path MUST call `tab.noteChangedFull` (mediacols.applyToDir
change-detects for meta) or their rows show stale cells. **Navigation commits INSTANTLY**
(`navigateMode` calls `commitNavigation` with the empty streaming candidate at click time;
`p.navigation` nulled so pending ownership is already the tab's; a refused listing lands as
`setLoadError` on the visible dir). Icons view keeps tiles by host/path and a presentation stamp
(name/kind, thumbnail identity, zoom, and git badge); count-only deltas never replace them.
Reordering moves existing widgets, and each tile owns its RowCtx path so listing storage cannot
dangle. Remote thumbnails also persist their transport sidecar bytes locally
(`$XDG_CACHE_HOME/sketerm/remote-thumbs/`, md5(host:path) + mtime header, lazy oldest-first sweep —
preview.zig "local persistent cache" section): a revisit decodes from disk with zero remote traffic.
Local hosts must never land there (their daemon cache is this disk). **Thumbnail cache format is
split by host kind**: the LOCAL daemon installs spec freedesktop PNGs (shared with the desktop's
other file managers/pickers — keep it), while remote requests send `wire_cache:true` and the remote
daemon caches the codec bytes themselves (`~/.cache/sketerm/thumbs/<md5>.jxl|webp` for 128px thumbs,
`thumbs/xl/` for 512px previews — both tiers, no PNG anywhere; freshness = file mtime equals the
source's, freedesktop-PNG read-through on miss, media metadata still computed per fetch) and serves
that file with `keep:true` — consumers must not unlink a kept asset, and `FsJob.done_kept` keeps
daemon job-reaping from unlinking it either (`mux/jobs/preview.zig` `runWireThumb`). A full
renderList per delta is the storm that ate clicks and flickered hover for minutes on big remote
folders — don't reintroduce it.

**Retry identity is two-tier: `client_token` rotates per attempt, `transfer_token` (the ledger
intent token) is stable for the logical transfer.** Every cross_copy submission carries both; a
daemon that finds a FAILED job with the same transfer_token RESTARTS it from its journal under the
same job id — same `.skpart`s, same `.sketerm-copy-*` destination stage, same quarantine/phase —
instead of minting a fresh job whose randomized stage orphans the old data (the bug that left 6 GB
`.sketerm-copy-47`/`-50` twins behind). ALL no_replace cross copies stage (not just moves), so an
interrupted no-replace tree copy resumes instead of colliding with its own partial root. Fs-job
journals live under `$XDG_STATE_HOME/sketerm/fsjobs/<sock-hash>/` (reboot-durable;
`Daemon.fsJobsDirAlloc` is the one path rule — it canonicalizes the socket path itself, so every
spelling of one listener maps to one journal dir, and smoke_fs uses it too), NOT the runtime dir. A
move that fails after the `copied` phase reports "the copy is complete and installed; …" and its
retry copies nothing: what was changed since stays on both sides (`CrossCopy.again`), and the rest
of the source goes. The cross-copy helper pipelines a bounded read/write window
(`CrossCopy.transferBytes`) and caches verified digests per run (`hashCached`, stat-identity keyed)
— do not reintroduce stop-and-wait chunking or per-phase full re-hashes of unchanged files. Small
files go many at a time and looks are asked ahead: **a step that waits for one file by itself costs
a round trip per file** (`docs/internals/files.md`, "A step of a copy between computers").

**The transfers UI is a header button plus the Transfer Center** (`jobpanel.zig`; pure rules in
`filebrowser/xferlist.zig`): a toolbar menu button beside Search whose ring is the aggregate of LIVE
rows (hidden while there are no rows, so an idle toolbar is unchanged; pulses once per new transfer,
never auto-opens; a dot when a failure hides behind live work or a name conflict waits), opening a
popover of cards (live first, then failures, newest first; Ctrl+Shift+J toggles it) whose "Show All
Transfers" opens the Transfer Center at the bottom of the browser (also the View menu's "Transfer
Center" check). No idle redraw: the 500 ms tick runs only while a row is active, and the popover's
cards are built only while it is open. The Transfer Center (cards: name-first head, custom byte bar
with the RESUMED prefix shaded dimmer, "resumed at N" chip, current-file line, area sparkline;
right-click copies full endpoint paths). Cards sort by their meter's first-seen order — state
changes must never reshuffle the list under the cursor. Progress seeds from a job journal apply ONLY
when the byte copy is skipped (`resume_phase > 0` in crosscopy) — seeding a re-copying restart once
SUMMED a dead attempt's counter with the fresh run. A re-paste of the same command on endpoints an
older non-running intent holds ADOPTS that intent in the ledger (same token → the daemon restarts
the old job, staged data included) and retires other stale duplicates as superseded — that adoption
is what killed the "two identical Copy N items rows" class; don't reintroduce fresh-mint-per-paste.
A restarted no_replace job may claim an existing destination ONLY with a journaled prior attempt and
full shape+hash proof; a fresh job never claims (the collision smoke pins this for moves).

**Transfers are daemon-owned cross_copy jobs, never the GUI's.** Same-host copy = a job on that
host's daemon; cross-host picks a COORDINATOR (`jobs.pickCoordinator`): remote-to-remote prefers the
DESTINATION host's daemon, whose `--job` helper dials the source itself — the bytes never route
through the client machine. That needs the `cross_move` welcome capability (delete_src + dial_tries
honored, dial failures stamped `kind:"unreachable"`), and moves/no-replace copies additionally need
`durable_copy_v2` (journaled staging, cancellation election, restart adoption) — against an older
daemon such jobs DEFER with a "restart the daemon" message rather than run with weaker semantics;
host strings on the wire are COORDINATOR-relative ("" = its own disk, the peer resolved through ITS
ssh/UDP config). An unreachable peer costs one fast capped-dial failure and `fallbackDirectCopy`
resubmits through the local daemon as the next bounded automatic attempt (same staged `.skpart`; a
still-connecting local conn rides the retry timer). Cross-host MOVES are `delete_src` on the
cross_copy spec — journaled, or a daemon-restart respawn silently degrades the move to a copy; the
delete runs strictly after the verified rename (a failed delete retries with a cheap hash-skip
re-verify). The client-mediated fstransfer path remains only for download-to-open, edit sync-back,
and the no-capable-daemon fallback. **Failure kinds drive retries**: every `fs_reply` error carries
`kind` — only `"transport"`/`"unreachable"` earn AUTOMATIC retries (3 attempts, 5s apart, one shared
budget across daemon and mediated routes); `"permanent"` (ACCES, NOENT, NOSPC, ...), `"exists"` (a
no-replace name is taken) and `"conflict"` (below) fail immediately, and manual Retry on a failed
row is NEVER gated on the kind. A dropped link during a running attempt is first resumed IN-HELPER
(`reconnect`, exact byte offset, per-drop backoff, generous job-wide budget) — only exhaustion
charges a transport attempt. The daemon's cancellation-election lock is nonblocking in the poll loop
(`tryRequestCancel`); helpers may block on it, the daemon never does.

**Design locks** (from the retired roadmap; each still holds): a directory listing is a SUBSCRIPTION
(open_view keeps pushing deltas until close/collapse), never a one-shot reply; listing entries and
every other wire shape stay extensible so an OLDER daemon stays usable (its missing fields default,
its missing verbs get a fallback); the browser model is plain Zig data and GTK is only its view.

**Wire shapes have one home**: `ipc/fsdrive.zig` declares `Reply`, `Entry`, `DeltaWire`,
`JobEventWire`, `WireApp`, `WireUserDir`; `types.zig` only aliases them (`WireReply`, …) and
`JobEvent` is drift-checked against `JobEventWire` at comptime. The job verb vocabulary is
`mux/fsjob.zig`'s `Op` enum (the daemon's `FsJob.Op` and `filebrowser/jobop.zig` switch on it
exhaustively); `.skpart` names are `fsjob.PART_SUFFIX`/`LINK_PART_SUFFIX`.

**Selection is one `SelectionSet`** (`filebrowser/selection_set.zig`, `BTab.selected`): ordered
owned paths plus a hash index. Every verb reads it; the column view's and the icon FlowBox's GTK
selections are DERIVED from it (`colview.syncSelectionFromPaths`, the icons restore loop — one
`contains` per row) and written back only on a user gesture (`syncSelectedMirror`,
`onGridSelectionChanged`). `items` is a read-only view; mutate through
`add`/`remove`/`clear`/`retain`/`removeWithin`. "Does this verb act on the whole selection?" is
`actsOnAll(clicked)` — never re-scan.

**Transfer phases have one table**: a ledger intent (`ui/file_transfers.zig` `Intent`, keyed by its
token) IS the transfer; every phase change goes through `Service.setState`, checked against
`filebrowser/transfer.zig` `legal` (an illegal one is counted in `illegal_transitions`, logged, and
still applied). A claim records its driver view (`Intent.claimant`), and admission is process-wide:
`jobs.pumpCopyQueue` admits against `Service.foreignRunningDests` (other windows' submitted copies
plus the service's own downloads), and `Service.pump` counts claimed mediated copies, so two windows
pasting onto one disk take turns.

**What is there stays until its successor is complete.** Replacing a folder (`dir_mode=replace`, on
one host, never for a cut: that merges) builds the new one beside it and swaps the names
(`mux/jobs/copy.zig` `replaceTree`); what a killed one left the daemon settles (`sweepCopyTrees`,
`Journal.settleTree`). Somebody who writes into the old folder meanwhile stops it: its listing is
compared before and after the swap. The old folder is never deleted: it goes to the trash, or, where
the trash refuses it, stays beside the new one as "name (old)" and the result says so
(`trash.putAway`). A daemon without the capability `replace_keeps_old` does delete it, and the
conflict dialog says that instead (`conflict.Item.replaceWords`). An edit sync-back carries the
version it was opened from (`transfer.OnlyIf`, in the job's `conflict`, capability `copy_only_if`;
with an older daemon the window looks first, `file_transfers.Look`): a file changed there meanwhile
fails with kind `"conflict:SIZE:MTIME"`, and the Retry of a user who was told that is against this
version (`OnlyIf.asConflict`): a still later one is reported again. More rules keep the only copy of
something, each with a test in `mux/jobs/oddfs_test.zig` or `smoke_fs`:
- A failed transfer is continued only by a command that asks the same, move and no-replace included
  (`sameTransfer` in the daemon, `materializeUserBatchItemState` here).
- Nothing that deletes a folder enters a mount in it (`tree.Obstacle`, from the mount table):
  refused by name before anything is deleted, as a read-only btrfs snapshot is. Any other btrfs
  subvolume is a folder like the rest; its device number differs, so never tell a mount by that
  alone.
- A move never deletes what may be the source itself, reached another way (`CrossCopy.sourceWithin`,
  asked before the copy and once more when the source has its hidden name). Numbers tell on disks of
  this computer. A network mount makes them up and answers from memory, so there each folder that
  both sides have gets a new folder with a name nobody saw, and, once the source is aside, a file
  that was there already must take another name for a moment (`ownEntry`): a mounted one cannot, and
  an overlay makes its own. What fails that stays in the source, and the job is done with a note
  (`leave`). Never replace an equal file at the target: its rights, tags, twin or a fresh edit would
  go.
- The name for that moment, `.NAME.skwas-XXXXXXXX`, says the real one. Every later attempt, a drop
  and the daemon's start give it back (`tidy`), and none deletes it, unless the real name has the
  same text again. If somebody saved another file under the real name meanwhile, both stay, the
  older one as `NAME.old-XXXXXXXX` (`keepBoth`).
- Behind a mount and on FAT no inode or device number is compared with one from before
  (`isTheSource`): a new mount deals new ones. The first record has the size and the time of the
  source for that (`asItWas`). At a computer whose daemon is too old to name its disk the numbers
  have to agree.
- A cut that breaks off after its copy looks at everything again and copies nothing (`again`): equal
  files are only put on the disk, one that differs was changed by somebody since and stays on both
  sides, and one that is missing stops the cut. From the hidden name on, each file is compared once
  more just before it goes (`deleteCopied`).
- A job that goes on, maybe by itself while the daemon starts, has to find the disk of the target
  where it was mounted, with what had arrived (`stillThere`), and the folder of the source on its
  disk (`sourceDiskThere`). A disk that is not mounted leaves an empty folder, or another one of
  that name: the copy would go below the mount and the source would be deleted. So the first record,
  before anything is counted, says where that disk was (`writeFirst`, `began.disk`). A missing
  hidden folder says nothing until a byte arrived. A record without `began` is of an older version
  and keeps the older rule.
- Dismiss changes nothing on the disk, so nothing may happen after it: a job that is `failed` came
  to its end and said why, and only a Retry starts it again (`phaseNeedsSafetyRecovery`).
- "Clear Finished" and the X take off whatever is over, a failed one too, also when its record says
  that somebody asked it to stop (`Service.dismissMediated`). What only an entry tells the user
  (`transfer.Owed`) goes with that entry's own X alone, which repeats it. A click that leaves
  something in the list says why, below its heading (`jobpanel.setNote`): `docs/internals/files.md`.
- What only the helper knows is in the record alone. The daemon writes over the record that is there
  (`saveFsJob`) and never makes a new one from what it knows.
- "Not there" counts only as the answer to the question just asked: `reconnect` forgets the last
  answer of a computer that does not come back.
- That the source is not there never means that it was moved: its disk may be away on the server, or
  somebody renamed it. What is at the target has to be the source (`movedHere`), and once the record
  says that a cut copies (`began.copying`) nothing there can be. A source that vanishes while it is
  deleted has its copy, and the note at the end says where to look for the rest (`tellVanished`).
- A cut that fails gives the source its name back, or once something may be deleted says its hidden
  one. That is `CrossCopy.emitFailure`, so no exit after `quarantineSource` may go around it.
- The last rename is not on a server's disk until something there is synced, and a network mount
  syncs no folder: a small new file is (`seal`), before the source goes. A plain rename syncs the
  new name before the old one, for FAT.
- A resumed copy drops nothing because its source is suddenly empty or another folder
  (`pruneStage`): that is what an unmounted disk looks like.
- A record that says `destination_staged` is believed only while the hidden folder, or the copy that
  became of it, is the whole source as it is now (`CrossCopy.stageHolds`). Else the copy begins
  again over what is left there, and the record loses its fingerprint: without one no later attempt
  may claim what stands at the target.
- From 20 files on nothing is synced by itself: one sync of the disk (`mux/jobs/settle.zig`; for a
  daemon the capability `fs_settle` and `lazy` requests) comes before the copy is called done,
  before a Replace swaps and before a source is deleted. Whoever syncs must have had the disk open
  since before the first write (`Settle.begin`, `hold_disk` at a daemon, which keeps it for that one
  connection): to anybody else Linux does not tell that a write failed, if another program heard of
  it first. What was written before a connection was lost is read back from the disk
  (`CrossCopy.readBack`): the other computer may have restarted without it. A cut that was told of
  a refused write deletes nothing any more (`docs/internals/files.md`). A file that replaces
  another is synced before its rename all the same, and so is everything on another disk below the
  target. `skip` and `keep_both` sync each file: a later attempt trusts names. The other files have
  their final names before that sync, so a power cut can leave them empty; `skip` knows those by the
  time of the source (`copy.unfinished`), and a Retry compares contents.
- A copy is its owner's alone until it is whole: the partial is 0600, a folder 0700, and the rights
  of the source come before the final name (`Fs.privateFlags`, which also knows what an older daemon
  needs).

A cut into a folder that is there copies nothing on one disk: `mux/jobs/movetree.zig` moves the
names, whole folders at once, and leaves to the copy what cannot be moved so. A cancel leaves on
each side what is there then. A copy that succeeds but left something behind says so in the `text`
of its `done` event (`Progress.lose`) and of its record, since a helper may outlive the daemon that
listens. What was in the target of a merge keeps its rights and attributes; only tags are joined
(`CrossCopy.carryAttrs`).

**A command on many entries goes through `opbatch.zig`**, which says once which entries stayed
behind and why; `transfer_test.zig` runs these rules against two real daemons without a window, also
with a folder tab that changes windows while a cut to it runs, is paused or waits for an answer.

**Mount bypass is never silent** (`filebrowser/bypass.zig` rules, `mountbypass.zig` plumbing). A
local path under an sshfs/NFS mount lands on the MOUNT; a probe then stats it through the local
daemon AND the source host's daemon and reroutes (NavigationIntent `.reroute`, history untouched,
"<host> via sketerm" in the location bar) only when `bypass.sameFile` agrees (kind, mtime to the
second, size for files). Several known host strings naming one machine ask once ("Remember for this
mount" → `places.json` `mount_aliases`); a mismatch or an unreachable host keeps the mount, and a
host dying later puts rerouted tabs back on it. `SKETERM_MOUNT_TABLE=<file in /proc/mounts format>`
replaces the real mount table (the `FILES_BYPASS` e2e stage uses it).

**Trash is per host**: the daemon names its trash in the `homedir` reply (`fsserve.trashFilesDir`,
the one rule); `HostConn.trashSpec` opens it, and a daemon too old to say gets the same rule applied
to the home it reported. No program makes the trash's folder before something is thrown away, so the
daemon answers a view of its own trash that is not there with an empty listing, watches the nearest
folder above it and sends `resync` when it comes (`FsView.waits`). A trash that is there and cannot
be read stays an error, and so does one whose folder for data is away (`fsserve.isOwnTrash`).
**The daemon keeps no view of a folder that it refused to open** (`Dir.unopened`): `refreshDir`
subscribes it anew, as a `list` would show it once and never again. **Templates are listed through
the daemon** (`templates.Cache` on each `HostConn`, refreshed on every New-menu open); the GUI's own
opendir survives only for a daemon that reports no templates dir. **Compare/Sync never deletes
silently**: every mirror deletion is listed in one confirmation and goes to that host's trash.

State files live in the state dir, resolved ONLY through `util/xdg.zig` (`$XDG_STATE_HOME/sketerm`,
else `~/.local/state/sketerm`, never a `/tmp` fallback): `places.json` (bookmarks+labels, recent,
saved queries, section order/hidden, widget sections, sidebar px, `mount_aliases` — user-global,
last save wins), `viewmem.json` (per-folder view/sort/columns), `registers.json`,
`file-transfers.d/` (one locked record per transfer; the single-file `file-transfers.json` it
replaced is still migrated), and the legacy `incomplete-copies.json` (interrupted copies that offer
Continue in the conflict dialog). `config.conf` `files_*` keys are defaults for new tabs. Our own
scratch files (viewer open-copies and manifests, the remote thumbnail cache, remote PDFs staged for
a local render by `filebrowser/pdflocal.zig`) are swept only by `util/dirsweep.zig`.

**The Devices section lists drives, not mounts** (`ui/drivewatch.zig` asks UDisks2 over the system
bus and watches `/proc/self/mounts`; `filebrowser/drives.zig` holds the rules). A plugged-in stick
has a row before anything mounts it; a click mounts (or asks the passphrase) and opens it, eject
unmounts every volume on the drive, locks, then powers it off. Every bus call is asynchronous and
untimed: polkit may ask for a password and Unmount waits for the last writes. The shared bus
connection must keep `exit_on_close` off, or a restart of the system bus ends the GUI. Without
UDisks2 the section falls back to the mount table. An unmounted drive's row has an empty `spec` and
a `block`: never invent a `drive:` spec, that is a path on a host. `zig build smoke-drives` drives
all of it against a fake UDisks2 on a private bus (`DBUS_SYSTEM_BUS_ADDRESS`).

**Dragging entries out offers files** (`dnd.provider`, `browser/dragout.zig`, pure rules in
`filebrowser/dragout.zig`). The drag is a union of four flavors and the ORDER is load-bearing:
quoted-spec text first (the browser's own targets and text drops), GStrv, the specs flavor
(`ui/dragspecs.zig`, mime `application/x-sketerm-drag-specs`: kind + host-qualified spec per entry,
with registered (de)serializers so it crosses sketerm processes), then the file export, which offers
only the MIME types a GdkFileList serializes to minus text/plain (text/uri-list, plus the document
portal's types when the portal runs) and answers them through `gdk_content_serialize_async` on a
real GdkFileList. Every sketerm target that lists GdkFileList (pane, editor, viewer, webface, wlapp)
must list `dragspecs.gtype()` FIRST, or GTK picks the file list and a remote entry gets fetched for
an in-sketerm drop; the export's in-process `get_value` refuses remote entries for the same reason.
Remote entries are fetched only when a receiver asks for one of those types: a `submitDelivery` into
`$XDG_CACHE_HOME/sketerm/dnd/drag-*/<name>` (visible and cancellable in the Transfer Center), and
the pending request completes when every entry landed. A requested fetch runs to completion even
after the drag ends, and a finished copy of an unchanged FILE is reused for an hour (receivers with
short read timeouts get it on the retry); staged trees are swept after 24 h (`dirsweep.sweepTrees`,
detached worker). A failed fetch fails the write, which every receiver sees as an empty offer -- DnD
has no error channel. `zig build smoke-dragout` drives all of it through the `dnd-probe`
verification window.

Gotchas that bite:
- `renderPlaces` destroys and rebuilds EVERY sidebar row on any change. A row/menu handler must copy
  its ctx string to a stack buffer BEFORE calling anything that re-renders
  (savePlaces/navigate/toggle) — the ctx dies mid-handler otherwise. Same pattern throughout
  `places.zig`.
- Context menus are `classicmenu.zig` (hand-built popover rows, NOT GMenuModel — model menus can't
  do per-item icons). Submenus only off the TOP menu (depth limit); per-item heap ctxs register with
  `root.own(cb, ctx)`; the popover pops down BEFORE the handler runs. `itemIconEnabled` builds a row
  insensitive rather than hiding it.
- The per-TAB menu is NOT the browser's own: `ui/tabhost.zig` owns the close/duplicate/new-window
  rows for both inner-tab consumers and asks `tabs.tabMenuSpec()`'s predicates at popup time. Add a
  browser-only row in `tabs.menuExtra`, never a second gesture on the label box.
- **A file name is text in every window and bytes on the wire** (`util/rawname.zig`). A name that is
  no UTF-8 has a wrong byte written as U+FFFD plus an invisible selector that names it. Replies come
  in through `rawname.read`/`readOwned` (never `std.json.parseFromSlice` on one), fs_op requests
  leave through `conn.sendOp`/`sendOpResult` or an `Fs` of `initWindow`; a path handed to anything
  else on this machine (a URI, an argv, a GTK file) goes through `rawname.toBytes` first.
- `classicmenu` short menus disable vertical scrollbar negotiation after measuring; an unused
  `GTK_POLICY_AUTOMATIC` scrollbar changes height during popup realization under desktop themes.
  Longer menus keep automatic scrolling.
- **Every verb of the pane is a command** in `filebrowser/commands.zig` (name, explanation, icon,
  keys); `commands.zig` here runs it and says whether it can act. The menu bar (each command in
  exactly one menu, tested), the toolbar menu, the palette, the key handler and the Keyboard
  Shortcuts window all read that list: add a verb there, never a row with a label of its own. A verb
  that a window action does too is paired with it in `commandcat.windowAction`, so the palette
  offers it once, with that action's key. `nav.browser_chords` keeps only the chords that are no
  command. An audit test checks both against `input.default_bindings`: a key that shadows a global
  action must be named in `nav.shadowedAction`.
- **In `sketerm files` a tab is a folder.** `winfaces.folderTabAction` hands the window's tab
  actions ("+", Ctrl+Shift+T, Alt+1..9, Ctrl+Tab) to the folder tabs, whose row shows from the
  second one on (`refreshStrip`); the window's own row shows only while a terminal is open beside
  them (`Window.refreshTabRow`). There is no ☰ there: the menu bar has everything. The last folder
  closes the window. `zig build smoke-files` drives it.
- **No row is drawn anew while a name is typed in one**: `renderTab` asks `ops.renameHoldsRender`,
  and the render comes when the rename ends. A new way to draw rows has to ask it too. Whatever
  shows another folder in the tab ends the rename first (`commitNavigation`).
- **A row names its file by path and keeps no entry.** GTK binds rows whenever it likes, also
  between news of a folder, or another order of it, and the render that follows. So a cell factory
  asks `colview.listedRow`: a kept entry was that of another file by then, and the cell read it for
  good, as the render reuses a row that did not change.
- **A folder tab moves to another window alive** (`tabmove.zig`: the `BTab` itself goes, on another
  pane's lease of the same process-wide link, so nothing is dialled or read again). Two rules keep
  that possible. A callback, dialog or timer that belongs to a tab has the TAB as its user data and
  asks it for its view, never the view itself. And a new `BrowserView` field that leads to a tab or
  a `HostConn` gets an answer in `tabmove.zig`: what goes along, or why it stays; a test there names
  the field that has none. Work without a tab of its own (jobs, undo, transfers) goes with the
  nearest folder (`filebrowser/tabmoves.zig` `takes`), a copy between two computers by where it goes
  to, whichever computer runs it (`placeOfJob`), or its line and its next try part. GTK scrolls a
  list that comes into a window (`colview.holdPlace` puts it back), and a notebook hands the focus
  on to the next widget of a page that comes, which moved the cursor, and the selection of icons:
  the page takes no focus while `carry` puts it in. The e2e rig shows the first, only a real KWin
  the second.
- **What a drag's end means differs per desktop** (`tabdrag.zig`, `tabmoves.becomesWindow`): KWin
  sends drop-performed and cancelled together for a drop that nobody wanted and only cancelled for
  Escape, Plasma's desktop takes every drag that is not called a Firefox tab, and every GTK window
  takes a root window drop, our own included. The e2e rig's compositor has none of this: try a
  change under a real KWin (`kwin_wayland --virtual`, input through its `org_kde_kwin_fake_input`).
- **A rig asks the window where things are.** `browser-rows` reports the rows, the box of each name
  and the controls around them (`colview.Controls`), `browser-places` the sidebar, the status line
  and a toast. The e2e stages do it through `smoke/filespane.zig`: a fixed height is wrong again
  after the next change of layout.
- Danger verbs (trash/delete) act on the whole selection when the clicked row is in it
  (`ops.menuTargets`, same rule as copy) — keep new verbs consistent.
- **A mutation selects what it produced** (`BTab.pending_select`, queued by
  `BrowserView.queueSelectOnHost`, applied by `render.applyPendingSelect` at the end of every render
  and once at queue time). The undo-record reply (mkdir/new file/rename/link) and a copy/move job's
  `done` (`JobRow.select_dst`, set only by the paste/drop copy paths) are the hooks; the entry's
  watch delta may land before or after that reply, which is why the list persists across renders
  under a 15s grace instead of being applied once. Same `batch_id` accumulates (a five-file paste
  ends with five selected), a new batch replaces the selection. A cross-host row's destination host
  is `retry.dst_hc`, never `row.hc` (the coordinator). Hand a new mutating verb its produced path
  through the same queue; do not select from the verb's own reply handler.
- **Ctrl+C / Ctrl+X hand other apps files** (`ops.exportClipToGdk`): path text (newline-separated; a
  remote entry's path on its host), the specs flavor (`formatSpec` records + `dragout.CUT_RECORD`,
  read FIRST by another sketerm process's External Paste so its remote entries transfer host to host
  instead of being staged), and, through the drag's own `SketermFileExport` (`newProvider(.., .{
  .gnome_cut })`), text/uri-list + portal types + GNOME copied-files, plus KDE's cut flag. Remote
  entries are fetched into the drag staging cache only when a receiver reads a file type, and only
  when `dragout.clipOffer` says `.files`: no remote directory, listing facts known, at most
  `CLIP_STAGE_MAX_BYTES` (64 MiB) in total -- clipboard managers (Klipper) read text/uri-list on
  EVERY clipboard change, so without the cap a plain Ctrl+C of a huge remote file would download it.
  Over the cap the copy is path text only and the status line says to drag instead. A remote CUT is
  announced to other apps as a copy (`dragout.externalCut`): they get a staged copy, so the original
  is never deleted; only sketerm's own paste moves. Sketerm's own paste in the same process uses the
  process-wide board while GDK still owns this export and never reads those types. External Paste
  accepts only explicit file MIME formats, never arbitrary text. `filebrowser/clipboard.zig`
  validates the whole bounded list (`parseExternal` local URIs, `parseSpecs` one host);
  `ops.ExternalPaste` reads asynchronously, fences clipboard/destination changes, and survives
  cancellation until its final callback. A consumed internal cut must not be re-imported from its
  own remaining GDK export. `zig build smoke-dragout` reads the clipboard as another Wayland client
  (`appdrive.getClipboardMime`).
- Visual selection is positional: `colview.renderList` commits it before ordered structural
  identities change, not on content-only refreshes. Visibility pruning aggregates duplicate search
  hits by path (any visible hit keeps selection); authoritative delete deltas clear the selection
  and visual baseline, whereas absence from a partial listing does not prove deletion.
- Refresh goes through `conn.refreshTab`: retry a dead host without changing history, refresh
  ancestor subscriptions as well as expanded subdirectories, and never replace query results with a
  directory listing. `TabQuery.queued` holds unsent query intent until readiness; reconnect must not
  replay a command query that was already submitted.
- `beginPaste` returns complete admission, not "at least one queued": partial batches keep their cut
  clipboard. Failed conflict decisions stay queued for Retry or Skip, and Apply to All stops at the
  first refusal rather than discarding the remaining intentions.
- Column widths: `colview.applyExpandPolicy` — auto Name expands, explicit Name = NO expander
  (surplus stays blank, Nemo-style); `fittedNameWidth` clamps to the viewport so splits never grow a
  horizontal scrollbar. Every other column is fitted by `filebrowser/colfit.zig`: a width above its
  default is a preference that gives its excess back until Name has `nameReserve` (a quarter of the
  viewport, min 80), and a grip drag is capped at that in `onColumnWidthChanged`. GtkColumnView's
  edge autoscroll widens a grip-dragged column EVERY FRAME while the pointer rests near the edge, so
  never store a GTK-reported width unclamped. `zig build smoke-columns` drives it.
- **Tree expand/collapse keeps the toggled row's GObject** (`nav.toggleExpand`): only the children
  splice in or out, the chevron flips in place (`colview.refreshExpander`) and the row is made GTK's
  scroll anchor first (`colview.anchorRow`; GtkListBase derives the scroll offset from its anchor,
  which is otherwise the last CLICKED row). Never `noteChangedFull` the toggled row: replacing the
  focused item drops GTK's focus tracker, `refocusListingIfLost` regrabs at row 0, and the listing
  (and the next Up/Down) goes to the top. Any splice that still replaces or removes the cursor's row
  goes through `colview.FocusKeep` (same path, else nearest ancestor row, else same position; no
  scrolling). Zebra parity is NOT a reuse criterion (kept rows are restamped), and chevron presses
  are claimed in `onListStickyPressed` so they never move the cursor. A collapse that hides selected
  rows hands their selection to the folder (`SelectionSet.collapseInto`, Nemo's rule: visible
  selected rows stay, the folder is added) and `colview.takeCursor` puts cursor, selection AND GTK's
  Shift-range anchor on it -- the anchor moves only through `GTK_LIST_SCROLL_SELECT`, never through
  the selection model. `zig build smoke-tree` drives all of it through the `browser-rows`
  verification command.
- **The disk-usage analyzer (`diskusage.zig`) syncs its rows, it never rebuilds them.** Every
  generic `renderTab` of the tab (listing deltas on the folder underneath, git overlays, tab
  switches) lands on `State.render`, and results stream in at 160ms; each used to tear down and
  recreate every GtkListBoxRow, so the clicked row vanished mid-click, selection and focus dropped
  and the list jumped to the top. Rows are keyed by node index (`State.rows`), ordered by a sort
  func over `RowCtx.order`, rewritten only when their `filebrowser/diskusage.zig` `RowFace` changes;
  selection is kept by PATH (`selected_path`, survives a rescan, and going up re-selects the folder
  you came from); the scroll of each folder drilled through is restored from `Trail`. The list's
  GtkViewport has scroll-to-focus OFF: it runs at the next allocation against rows a folder change
  just inserted and lands at the top (the list box keeps its cursor row in view itself). `zig build
  smoke-usage` drives it through the `browser-usage` verification command (rows built/dropped
  counters).
- **Version-control badges never run git in the GUI.** Local AND remote roots submit the daemon's
  `git_status` job (`gitstat.zig`); all parsing, precedence, rollup and badge decisions live in
  `filebrowser/gitstatus.zig` so both test roots cover them -- and the DAEMON scans with the same
  `gitstatus.Scanner`, so producer and consumer cannot drift. The verb runs `git status
  --porcelain=v2 --branch --ignored -z` and emits per record `path` + `text` (the pre-v2 collapsed
  character, still the only field an old client reads) + `xy` (both columns) + `orig` (rename
  source) + `kind:"submodule"`, then one `repo` event with the branch header. **`--ignored` is
  unconditional**: its default `traditional` mode collapses a wholly ignored directory into ONE
  record, so a 50k-file build tree costs one line. Caps are 4096 change records, 8192 total, ignored
  emitted in a SECOND pass so truncation loses ignored first. **The `repo` event is what tells a
  clean repository from a non-repo**: `repo:false` (and no event yet) = no version-control phrase at
  all; `repo:true` + an empty overlay = a clean repository. A result landing must `noteChangedFull`
  the rows it touches or the windowed splice keeps stale chips. Changes DEEPER than the watched
  views raise no delta, so `gitstat.ensurePoll` re-polls a repo root on a timer paced at 40x the
  last job's cost (20s floor, 5min ceiling) and only while the window is active.
- **Batch Rename** is planned by `filebrowser/batchrename.zig` (deepest first; collisions, slashes
  and empty names refused before anything is sent; the dialog previews the same plan live) and
  executed as one `RenameRun`: its count comes from the REPLIES, and it pushes ONE `rename_batch`
  undo record (NUL-separated path lists) that undoes in reverse order. F2 over a multi-row selection
  opens it. Undo/redo results are selected like any other mutation (`UndoOp.produced`).
- **Verbs that type into the pane's shell** (Open in Terminal, Export Selection, Batch Rename in
  $EDITOR) go through `ops.typeIntoShell`, which asks `filebrowser/shellverb.zig`: a live session on
  the TAB'S host with no full-screen program up, else a status line and nothing typed. Never
  `pane.terminal.writeRaw` from a verb directly.
- **Tags** live in the `user.sketerm.tags` xattr (the truth, travels with the file). `#tag` in the
  search bar is a `tag_find` job (a walk); the daemon's `tags.idx` (`mux/tagindex.zig`, updated by
  `tag_set`, verified and pruned on every `tag_list`) only answers "which tags are in use". An older
  daemon answers both verbs with an error, never wrong data.
- **User actions** (`$XDG_CONFIG_HOME/sketerm/actions/*.action`) are parsed, matched and expanded by
  `filebrowser/useractions.zig` (Kind / Selection / Match / Ext / Hosts conditions, %f %F %n %d %h
  tokens, shell-quoted). A file without the new keys keeps its old meaning.
- **Every dial is a login, and a server locks out who fails too often** (`mux/logins.zig`). A dial
  that nobody asked for goes through `hostConnBy(.., .itself)`: after a refusal there is one more of
  those, then only the user's. What would dial on the side (the completion of a typed address, the
  look behind a mount, a late acknowledgement) says `.aside` and gets no connection after any failed
  dial. Refresh, navigation and Retry always dial: a transfer handed to a window says who wants it
  (`MediatedRec.who`), and since a copy starts again only when the computer that ran it knows that
  its end was seen, Retry asks that one at once (`jobs.retryAfterAck`).
- **The keyboard goes back to the files through `focusListing`**, never by a grab on `tab.colview`:
  icons hide it.
- **The menu bar acts on the pane used last** (`winfaces.shownBrowser`). It takes the keyboard
  itself, so `termsinks.rememberFocusedPane` follows every move of the keyboard in the window. What
  selects in a listing by itself (a copy that ended) leaves the keyboard where it is when another
  pane is used (`render.usedElsewhere`).
- **One press drags files or draws the rubber band, never both** (`selection.onBandBegin`). GTK's
  band begins with the first motion and its drag source after a tenth of a second, so on a file the
  band is refused, and the refused gesture is reset when the drag begins (`dropBand`), or it
  swallows the next press. A tile is as high as what it shows, so that the space below it is blank;
  only while a band is drawn it fills its row (`onGridBandUpdate`), as GtkFlowBox selects no tile
  that the pointer goes past below. The part `FILES_ICONS` tests bands too, but no whole run has it:
  `SKETERM_SMOKE_E2E_FILES_ICONS_ONLY=1`.
- **A folder of the address bar has the menu of a listed folder** (`menu.showBarMenu`,
  `MenuCtx.bar`), but it is no row and never selected: a verb takes its path from the context, puts
  things into `ctx.into()`, and asks the computer (`props.askFolder`) for what a listing would know.
- **A folder that was renamed, moved or thrown away takes its tabs along** (`nav.follow`, called by
  `opbatch` when a request of any verb succeeded, and by undo and redo of a rename), in every
  window. Give `opbatch.track` the new path of a new verb that has one.
- **Extract Here makes one new folder for each archive and replaces nothing** (`extract.zig`). The
  computer that has the archive decides what that folder is, after extracting
  (`mux/jobs/archive.zig` `runExtractFolder`, pattern `fsjob.ONE_FOLDER`): the archive's own single
  folder, else one named after it. `path` of the `done` event names it. The tools' `file_extract`
  sends no pattern and extracts into the folder it is given, over what is there.
- **A row of the entry menu is about everything that is selected** (`menu.kinds`, `menu.each`,
  `ops.menuTargets`). A verb that can only take one entry is left out for several, never done for
  the clicked one alone.
- **A tile gets the keyboard through `render.focusTile`.** GtkFlowBox (4.24) has a cursor of its own
  that a plain grab leaves behind and that goes on pointing at a tile that was taken out: the next
  arrow key read freed memory and crashed. `settleGridCursor` puts it right before GTK answers such
  a key.
- **A tile leaves the grid only through `render.dropTile`**: a rubber band is drawn from tiles that
  GtkFlowBox does not let go of when they are taken out.
- `BrowserView.ownerWindow()` is the route to `Window`/`Config` (browser code must not cache Window
  pointers).
- Informational windows such as Preferences and About are separate, transient, non-modal toplevels
  (`AdwPreferencesWindow` / `AdwAboutWindow`), never attached `AdwDialog` sheets.
