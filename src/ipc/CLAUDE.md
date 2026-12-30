# Remote control (IPC)

Every GUI instance serves a JSON-lines protocol on `$XDG_RUNTIME_DIR/sketerm/<pid>.sock` (a
`GSocketService`, so everything runs on the main loop). `sketerm cli <command>` is the client:
`list`, `send-text`, `send-keys`, `get-text`, `screen-info`, `new-tab`, `split`, `focus`,
`close-pane`, `set-title`, `set-tab-color`, `new-durable-tab`, `attach-session`. Child processes
inherit `SKETERM_SOCKET` and `SKETERM_PANE_ID`, so `--pane self` works from inside any pane.
Code in `src/ipc/` (`protocol.zig`, `server.zig`, `client.zig`, `mux_cli.zig`, `keys.zig` = pure
chord→bytes encoder for send-keys). Socket discovery in `resolveSocket` must skip `mux.sock`.

**`sketerm mux` outside a sketerm pane shows the session IN THAT TERMINAL** (`mux_tty.zig` loop
+ `mux/ttyrender.zig` Screen→ANSI diff renderer, both GTK-free and in both test roots;
`smoke_tty.zig` runs the real loop over a socketpair in smoke-mux). `Placement.inTerminal` is
the one rule: `--new-tab` = GUI, `--alternate` = here, else here iff no `SKETERM_PANE_ID` and a
real tty. The prefix key is `Ctrl-\` or `Ctrl-F12`, read in every encoding that
the renderer switches the host to for the session (`mux_tty.Key`: kitty, modifyOtherKeys);
detaching never kills a session. **A daemon-spawned
shell must NOT inherit the daemon's own pane identity** (`pty.zig` unsets
SKETERM_PANE_ID/SESSION/SOCKET when not exported): before that fix, `sketerm mux attach` typed
into an MCP headless term took over the pane the MCP server had been launched from. When testing
this live, scrub those variables from the environment and use an isolated `--socket` daemon.

**MCP tool results are TEXT by default; `sketerm mcp --structured` adds the facts lane
(`mcp.Res`, `mcp.result_mode`).** Default: a result is its one text block plus image blocks,
tools/list declares NO `outputSchema` (MCP requires `structuredContent` from a tool that
declares one), an error's text starts `error <code>: ` so a text reader can branch, and bytes
the facts lane would carry (base64) ride a payload block instead (`Res.bulk`). The mode is read
only by `Res`, `errResDetails` and tools/list (`mcpfilter.filterToolsJson`), reported as
`capabilities.result_mode`; `sketerm mcp setup` registers the default and the smoke rigs pass
`--structured` (`mcpproc`). The text lane is what agents read: it must carry every fact an agent
needs, compactly (one row per item, `clock.ago`/`clock.span` relative times, `numtext.count`
rounded counts, defaults and empty values left out), and never grow past the JSON it replaces.
With `--structured` every tool answers with `structuredContent` (machine FACTS: a JSON object,
no prose, no `note`/`hint` fields, no "call X next") plus exactly ONE text content block of
short human prose — never JSON, never empty, because older clients render only that lane. Large
payloads (screen text, file content, a11y trees, step transcripts, event lists) ride the text
lane in an xml-like `<name attrs>...</name>` block (`Res.section`/`open`/`close`,
`mcp.writeBlock` for text built outside a `Res`; a `</name` inside the body is escaped as
`<\/name` so page-authored content cannot close its block early). Never write a `--- name ---`
divider again. The no-JSON rule is scoped to the prose BEFORE the first block (`textProse`).
Images stay real MCP image blocks after the text block, with their metadata
(`width`/`height`/`bytes`, via `pngSize`) as facts. Failures are uniform: `errRes(arena, code,
msg)` writes `{"error":{code,message,retryable}}` with `isError:true`, and `ErrCode` in mcp.zig
is THE code vocabulary (`invalid_args not_found unavailable timeout refused conflict io_failed
unknown_tool failed not_delivered`; `retryable()` is a fact on the member). Soft outcomes stay
`isError:false` and report themselves as facts instead: an `fsAwaitJob` timeout is
`status:running, timed_out:true`, a `ui_wait_event` timeout is `timed_out:true`,
`commandCompletionResult` and `app_actions` step failures likewise. Every tool DECLARES its
result: `output_schema` on its `mcp_tools.TOOLS` entry, emitted as `outputSchema` in tools/list,
and three tests refuse a tool without one. Shared property sets (`APP_STATE_PROPS`,
`SHOT_PROPS`, `INPUT_PROPS`, `SCREEN_PROPS`) are spliced comptime so a schema cannot drift from
the facts its writer emits. Tests assert results with `mcp.expectToolResultShape` (both lanes
present, prose brace-free, structuredContent matching the declared schema exactly — every
`required` key present, no undeclared key). Design: `docs/mcp-structured-results.md`.

**Every new server-side capability ships as a `capabilities` fact in the SAME commit.**
`capabilities` (`capabilitiesTool` in mcp.zig) is the one preflight a consumer has; a behaviour
that can only be detected by trying it gets fingerprinted from side effects (the broker-owned
browser engine was inferred through `supportsProfiles()` behaviour by a consumer's old-binary
guard for a whole phase before `web_engine_broker`/`web_engine_owner` existed). So: a new lane,
backend, mode or optional dependency adds a boolean or an enum fact there, names it in the
tool's output schema, and where the values are a Zig enum the schema enum is drift-tested
against it (`webdrive.Owner` is the worked example). Consumers are told to read the fact, never
to probe.

**A call's arguments are checked against the tool's own `input_schema` before the handler runs**
(`argcheck.zig`, from `callTool`): required, scalar type, enum, minimum/maximum; null counts as
absent. So the schema is ENFORCED: it must list every form the handler takes, and a test of one
bad argument has to supply the other required ones. `Res` and `errRes` replace bytes that are
not UTF-8 (file names, program output) in text and in a fact that IS a string; a string nested
inside a structured fact is the caller's to clean, or `std.json` writes it as an array.

**Forwarded-app input encoding.** `src/ipc/evkeys.zig` = char/chord→evdev encoder;
`src/ipc/xkblayout.zig` parses the session's compiled-xkb keymap (`src/wlhost/keymaps.zig`:
us/gb/fr/be/de) so MCP typing matches the session keymap (spawn `kb_layout`, config
`app_keyboard_layout`). The compositor's `keymap` field must match whoever drives the seat.

## Reference: `docs/internals/ipc.md`

The measured detail, wire behaviour and hard-won reasons live there, one
section per title below. **Read the section before changing the code it
covers** (`grep -n '^## ' docs/internals/ipc.md`, then read that range), and
put new detail there rather than here.

- The `sketerm mcp` server: modules, tools, backends, the serve loop
- MCP tool exposure policy (`src/ipc/mcpfilter.zig`)
- MCP app observability (freshness, events, honest verdicts)
- MCP panels (`ui_*`, `src/ipc/mcp.zig` + `panelstore.zig`)
- Panel transport
- Panel transport precedence and one deadline
- Panel persistence scope
- Panel routing: the one panel-capable attachment, validated replies
- MCP terminal completion
- Busy terminals, interrupts and exec output bounds
- MCP remote ops (SSH sessions, transfers, forwards)
- MCP web tools (the GUI's own browser views)
- `web_fetch` is a DEFERRED tool, and so is every waiting web call on a headless browser (below)
- Web calls on different tabs run concurrently (`mcp_webjobs.zig`, pure ordering in `webjobs.zig`, fact `web_concurrent_tabs`)
- Closing stdin ends the server at once, a call in flight included (`stdinrelay.zig`, `Watchdog.hangup`, fact `stdin_eof_ends_session`)
- Request-log facts consumers build on
- An action's follow-up is bounded, and never a page dump
- A headless `web_screenshot` is a frame drawn after the call began (`webdrive.Engine.screenshotPng`, fact `web_screenshot_repaint`, result fact `repainted`)
- Web downloads and result size: the two ways bytes leave a page
- `web_download` and the other result-size rules
- MCP web routes and watch-along
- MCP web profiles (headless identities)
- MCP enforced network policy (headless only)
- MCP response-body capture (headless only)
- MCP isolation (default)
- MCP sub-agents (`agent_*`, `src/ipc/mcp_agent.zig` and its `mcp_agent_*.zig` siblings)
- Relaunch, hosts, interrupts (2026-10-03)
- Stall alarm
- Side questions (`agent_ask`)
- Agent brief templates
- AT-SPI accessibility (`app_a11y_tree`)
- smoke-mcp: short timers, and waits that prove something

`zig build smoke-e2e` uses this to drive a real GUI instance end-to-end. For manual testing:
`SKETERM_APP_ID=dev.sker.sketerm.test ./zig-out/bin/sketerm --no-save &`, then
`./zig-out/bin/sketerm cli --socket /run/user/$(id -u)/sketerm/<pid>.sock ...`.
