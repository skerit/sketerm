# HANDOFF: EDITOR-1 (LSP client and editing correctness) -- written by the orchestrator 2026-09-23

Status: WORK IN PROGRESS, UNVERIFIED. The agent was stopped (machine move) right after resuming. This
branch holds its 2 real commits plus ONE snapshot commit ("WIP snapshot") of everything that was
uncommitted. Nothing in the snapshot is known to compile. Before merging: split the snapshot into
logical commits (or redo them), delete this HANDOFF.md, rebase onto master, verify.

## Rules for whoever continues (Opus 5.5 only, no sub-agents)
- See CLEANUP-PLAN.md on branch `wip/cleanup-plan` for the shared rules (compat, connection reuse,
  verification bar with a stop condition, git/commit rules, test-rig safety).
- Verification: `zig build test`, `zig build test-core`, smoke-editor, smoke-lsp-gui, and the editor
  stages of smoke-e2e via their `_ONLY` filters. Never the FULL smoke-e2e. Max 2 attempts per red.

## Base and conflicts
- Base f865463b. Master has moved a lot. Expect conflicts when rebasing:
  - EDITOR-2 (editor languages) changed editorview.zig (per-tab language, indentation/status/save/load
    hooks), editor/commands.zig (six indentation commands; the registry test allows commands without a
    default chord), editorlsp.zig (languageId from the tab), lsp/servers.zig (basenameOf ALREADY
    deduped via the language registry -> drop this branch's duplicate dedupe in 735b29ff if redundant).
  - Terminal core: ONE action vocabulary/dispatch (menu.Action gone), config.zig is ONE declarative key
    table (new config keys = rows in that table), prefs.zig.
  - Fix package: src/terminal.zig (Terminal.FsLease), ui/picker.zig, ui/browser/conn.zig.

## Commits on this branch
- e5bce21a 🔥 editor: delete the spike-editor-text rig (task 10)
- 735b29ff 🔥 editor: drop dead helpers and keep one spec basename (task 11)
- WIP snapshot (see file list below)

## Snapshot contents (uncommitted work at stop time; purpose inferred from file names)
Modified: src/config.zig, src/editor/{commands,diff,document,journal,psearch,search,unicode}.zig,
src/lsp/{servers,session,session_test}.zig (src/lsp/pending.zig DELETED), src/smoke_editor.zig,
src/smoke_editor_lsp.zig, src/tests.zig, src/tests_core.zig, src/ui/{editorlsp,editormenu,editorproj,
editorview}.zig.
New: src/editor/deferred.zig, src/lsp/progress.zig ($/progress + workDoneProgress, task 2),
src/lsp/stderrtail.zig (server stderr capture, task 8), src/ui/editorfind.zig (find/replace split,
task 12), src/ui/editorio.zig (IO jobs/probe/banner split, task 12), src/ui/editorjournal.zig (crash
recovery off the main thread, tasks 9/12), src/ui/editorkeys.zig (hardcoded chords -> commands, task 4),
src/ui/editorlsp_conn.zig + src/ui/editorlsp_link.zig (per-(server,root) manager / RemoteLink split and
reconnect, tasks 5/8/12).
Last reported activity: "markDead progress reset, dispatch, server-request answering" and "the
editorview config-off path". Diff it against 735b29ff to see exactly what exists.

## The original task list (all still owed unless the snapshot shows otherwise)
1. Completion: apply additionalTextEdits (session.zig ~615 advertises it; editorlsp.zig acceptCompletion
   ~2184-2215 ignores them, resolve keeps only docs ~2148), sort by sortText before the MAX_ROWS=300 cap
   (~2095), local filtering on filterText + isIncomplete (handleText ~4307, 120ms re-request ~4372), correct
   triggerKind/triggerCharacter (~2038-2040, ~4385), fix the docblock ~4014-4019. Tests via lsp_stub +
   smoke-lsp-gui.
2. Honour advertised capabilities: publishDiagnostics.relatedInformation (parse + show in hover with
   navigable locations), inlay label.location/command click-to-navigate, workspace/configuration answered
   from per-server config settings (session.zig ~302-321 answers nulls), window/showMessage,
   window/logMessage, workDoneProgress/create, $/progress surfaced in the status line.
3. Dirty flag: make "saved" a position in the undo history (document.zig ~306 is revision-based).
4. ~35 hardcoded chords (editorview.zig ~5539-5700, ~5753-5770) -> commands in the one command table,
   rebindable, in the palette; docs/editor-commands.md.
5. One LSP Manager per (server, root) per process (today one per editor view, editorlsp.zig ~1069-1079).
6. One replace-expansion helper (editorview ~3997-4013, editorproj ~1061-1076, psearch ~438-463 drift).
7. Project replace: no direct-to-disk writes without undo (editorproj ~942-983); same policy as LSP rename
   in docs/lsp.md ~388-391.
8. Remote: reconnect a dead remote link on demand (editorlsp ~1438-1440), capture remote AND local server
   stderr and show it on failure (lsp/proc.zig ~195-197, editorlsp ~1550), REUSE one connection per host
   for remote load/save/probe/gutter/search (editorview ~286-294 dials connectRemote each time) --
   connection reuse is a standing rule.
9. Crash-recovery journal off the main thread (journal.zig ~99, editorview ~4981-5002), skip unchanged.
10. DONE: spike_editor_text deleted.
11. DONE-ish: dead code; basenameOf (check against EDITOR-2's registry copy).
12. Split editorview.zig (IO/probe/banner/recovery ~1,150 lines; find/replace ~3808-4146) and RemoteLink
    out of editorlsp.zig; unit tests for extracted pieces.
13. Docs: lsp.md ~282 (Ctrl+Shift+O = outline), ~46 stderr, ~589 per-(server,root), layering table
    (symbols.zig, pending.zig), journal.zig ~51 "not wired yet".
14. Rigs: project Replace apply, find-bar Replace All, folds, crash-recovery offer/restore UI, Save As,
    go-to-line, column-selection drag, IME preedit, a rebound command via config.
