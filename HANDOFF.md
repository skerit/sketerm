# HANDOFF: MCP-1 (MCP server, remote control, panels, accessibility) -- written by the orchestrator 2026-09-23

Status: WORK IN PROGRESS, UNVERIFIED. The agent was stopped twice (usage limit, then a pause) and never
committed. This branch holds ONE snapshot commit ("WIP snapshot") of everything that was uncommitted.
Nothing in it is known to compile. Before merging: split the snapshot into logical commits (or redo
them), delete this HANDOFF.md, rebase onto master, verify.

## Rules for whoever continues (Opus 5.5 only, no sub-agents)
- See CLEANUP-PLAN.md on branch `wip/cleanup-plan` for the shared rules (compat, connection reuse,
  verification bar with a stop condition, git/commit rules, test-rig safety). Do NOT call mcp__sketerm__*
  tools (they drive the live install).
- Verification: `zig build test`, `zig build test-core`, smoke-mcp, smoke-panel-relay, smoke-atspi,
  smoke-webax as relevant. Never the FULL smoke-e2e. Max 2 attempts per red.

## Base and conflicts
- Base f865463b. Master moved: terminal core changed ui/remotectl.zig (one action vocabulary; remotectl
  routes action names), config.zig (declarative key table); the browser package added a `web-close`
  control verb (remotectl) and touched ipc/protocol.zig, mcp_tools.zig, socksbridge.zig and
  src/ipc/CLAUDE.md; the fix package touched ipc/appdrive.zig; the MUX package (not merged) renames
  Conn capability fields to `conn.caps.X` across ipc/*. Expect conflicts in mcp.zig/remotectl.zig.

## Snapshot contents (uncommitted work at stop time; purpose inferred from file names)
Modified: dist/test-test-roots.sh, src/ipc/{client,mcp,mcp_app,mcp_term,mcp_tools,protocol,server,
termdrive}.zig, src/tests.zig, src/tests_core.zig, src/ui/panelhost.zig, src/ui/remotectl.zig.
New: src/ipc/ctlclient.zig (the ONE JSON-line GUI socket client, task 4), src/ipc/mcp_caps.zig,
mcp_files.zig, mcp_panes.zig, mcp_ui.zig (mcp.zig split, task 11), mcp_testkit.zig (shared test
backend). Last reported activity: "termdrive stopRecording" (panes tools over termdrive, task 3).

## The original task list (all still owed unless the snapshot shows otherwise)
1. ui_wait_event: switch from destructive `panel-events` (mcp.zig ~5582) to `panel-events-reliable`
   (ack+epoch; GUI side panelhost.zig ~769/~3076); old verb only as fallback for older GUIs.
2. run_command output_only: zone-identity check (mcp.zig ~5929-5956) like term_run wait_for:"command";
   fix description (mcp_tools.zig ~209).
3. panes tools in isolated mode (12 of 13 fail NoGuiSocket, StubBackend ~989): drive the pane's daemon
   session via termdrive, one implementation for panes/term twins; intrinsically-GUI tools return a
   structured `unavailable` code.
4. One GUI-socket JSON-line client (client.zig ~596-630, RealBackend.talk ~1016, talkFor ~1069).
5. Structured error codes in remotectl replies; text matching (uiFailCode ~5050, paneIpcErr ~6047) only as
   fallback for older GUIs.
6. Dead code: findBrowserBinary + BROWSER_CANDIDATES (~3659-3678), mcp_webgui.spawnCount.
7. file_rename/file_copy refuse to overwrite by default with explicit `overwrite` (mcp.zig ~4309).
8. Panels: implement checkbox + table/list components end to end (panel/doc.zig ~108 "Dropped for now";
   panelvocab append-only + drift test; renderer switch; events; docs); GUI entry points (menu item +
   bindable action for panel window; use the ONE action vocabulary); render every component kind in a rig.
9. a11y: real getAttributes/getDefaultAttributes (a11y/atspi.zig ~508-528), web GetAccessibleAtPoint
   (a11y/webproj.zig ~873), atspi unit tests, scrollback if feasible; macOS nsax selection + range-frame
   Zig logic with unit tests (ObjC unverifiable here), smoke_a11y_macos drives `attach`; fix stale
   "future frontend" comments (nsax.zig ~21, smoke_a11y_macos.zig ~14, main.zig ~13, build.zig ~139).
   The macOS NSAccessibility bridge is LIVE and must stay.
10. (see 11)
11. Split mcp.zig into coherent modules; table-driven dispatch (not name prefix ~5798-5824) + a test that
    every tool-table entry reaches a handler.
12. KEEP all older-peer compat (mcp_registry scanLegacy, panel transport legacy_daemon/default_compat/
    by-session/direct fallbacks, appdrive nonce-less replies, mcp_app older-daemon warnings).
13. Long-path test "paneldrive origin prefers exact environment..." (ipc/paneldrive.zig ~507): root its
    socket in /tmp.
14. Docs: README must not hardcode the tool count (124 now); mcp_tools.zig ~35-36 "over CDP"; docs/mcp.md
    complete per-group reference (ideally generated from the tool table + drift test);
    mcp-structured-results.md stale details; fold the two implemented "BINDING plan" docs into mcp.md and
    git rm them.
15. Smoke coverage for app_* tools via MCP against a real app on a headless display, fixed panes tools,
    port_forward_*/scp_get via fake ssh ($SKETERM_SSH).
16. Measure the tools/list payload size and report it (do not trim descriptions).
