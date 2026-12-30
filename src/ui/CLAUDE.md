# src/ui: windows, panes, faces, widgets

Everything GTK. The file browser has its own rules on top of these (`src/ui/browser/CLAUDE.md`),
GL areas, their contexts and shaders theirs (`src/render/CLAUDE.md`: read it before
touching `terminal_surface.zig` or any `GtkGLArea`). Start, stop and teardown in full:
`docs/lifecycle.md`.

## Pane and TerminalSurface

`src/ui/pane.zig` is the interactive workspace cell: input, menus, faces as `pane.faces` slots in
`src/ui/paneface.zig`, Window sinks as ONE `pane.sinks` owner wired by `Window.wirePaneSinks`,
split-tree participation. The terminal RENDERER (GtkGLArea + GL lifecycle, the
GridPass/CellPass/ImagePass/BgPass/shader/linear-light passes, ImageStore,
cursor-blink/trail/bell/tick visual timers) is `TerminalSurface` in
`src/ui/terminal_surface.zig`, composed by value inside Pane (`pane.surface`) and usable without
Pane (cast-playback viewer).

The surface owns the presentation-geometry policy `TerminalSurface.Geometry`: `live_terminal`
(allocation drives the grid + resize propagation; what panes use) vs `fixed_grid` (letterboxed
fixed cols x rows, never propagates geometry). What the surface's tick/resize notice but only the
session owner can act on (child exit, IME caret placement, grid COUNT changes) goes out through
its `host_ctx`/`on_child_exit`/`on_before_redraw`/`on_grid_geometry` hooks.

## The tab/pane tree is plain Zig data

GTK widgets are the view. The model is `src/ui/tree.zig` (`Window.PaneTree`), one per tab,
attached to the AdwTabPage as qdata (`sketerm-tree`) so it travels with cross-window tab drags.

**Every widget-tree mutation (split / pane close / mux takeover / restore-build) must update the
model in the same function**: `splitLeaf`/`removeLeaf`/`replaceLeaf`. Queries (`tabPageForPane`,
layout collection, duplicate-tab) read the model, which stays correct while a pane is zoomed
(zoom only reparents widgets). `SKETERM_VERIFY_TREE=1` cross-checks model vs widgets after each
mutation and aborts on divergence; smoke-e2e runs with it set.

Layout persistence (`src/layout.zig`) serializes the model to JSON; widgets and model rebuild
from the tree on load. `src/ui/winsession.zig` writes every open window to
`$XDG_STATE_HOME/sketerm/last.json` when the last window closes, when the program is told to end
and on the `save_layout` action; `--restore` opens it, `--layout <path>` any other
(`docs/layout.md`).

This is step 1 of de-GTK-ing `src/ui` (goal: a future native AppKit frontend reusing core +
model).

## Faces and pane teardown

**`Pane.severFaces()` is the single pre-teardown entry point**: IM, browser, editor, panel, web
and app-embed faces, the surface's callbacks and the AT-SPI bridge, all idempotent, called by
every path that is about to destroy a pane's widgets (`Window.unlistPane`, `closePane`,
`swapPaneInPlace`, the tab-close sweep) and once more as a last resort from `Pane.deinit`. It
replaced hand-copied detach lists that the editor face was never added to. Add a new face as a
`paneface.Faces` slot and to `severFaces`, never to the call sites;
`paneface.Slot.take`/`teardown` is the one copy of the two-phase detach order. A face's
prepare-destroy is handed the pane's `widgets_dead` so the last-resort call cannot touch
finalized widgets.

**The widgets of a face can go after the face was freed.** GTK holds every widget from the target
of a key or a click up until that event is dealt with, so a pane closed by a key in it is disposed
after `Slot.teardown` returned. Notebooks, lists and column views report while they go (another
page, a lost selection, an unbound row). A face or a tab with such widgets calls `sever.tree`
(`src/ui/sever.zig`) in its prepare-destroy: it disconnects every handler below a widget that has
the face as its data, and needs no list. Free the struct with `gpa.destroy`, which fills it with
nonsense in the build the rigs run: otherwise a callback that comes too late reads what still
looks right, and no test sees it.

## Widgets and their contexts

**A struct that keeps a raw `GtkWidget*` past the widget tree's lifetime must OWN a reference to
it.** `src/ui/imhost.zig` is the worked example: `gtk_im_context_set_client_widget(NULL)` on a
multicontext walks the OLD client widget, and GTK's Wayland IM module `g_set_object`s that
widget, so the IM often holds its LAST reference and the widget's `::destroy` (the hook a face
would sever from) cannot fire until the IM lets go. ImHost refs its client widget in `attach` and
unrefs at the END of `detach`, so a detach from ANY teardown path (pane close, standalone editor
window finalize, `wlapp` window teardown) is safe. Do not add an ordering rule ("sever it early
enough") to replace it: that is unkeepable.

**Three mechanisms stop a callback firing into freed user-data. Pick exactly ONE per allocation;
they are not layers.** `g_signal_connect_object` is unavailable here (user-data is a Zig struct,
not a GObject), so the question "does my data outlive this widget's callbacks?" has to be
answered by hand every time. Source comments cite these as "mechanism 1/2/3":

1. **The widget owns the data**: a `GDestroyNotify` as `g_signal_connect_data`'s 5th arg, or
   `g_object_set_data_full`. Correct *by construction*, so **prefer it whenever the data's
   lifetime may legitimately end with the widget**: GObject frees attached data at finalize,
   strictly after `::destroy` has been emitted from dispose, so no handler can run against freed
   memory and nobody has to remember anything. `menu.zig`/`prefs.zig` (notify),
   `panelwin.zig`/`browser/menu.zig`/`viewer.zig` (qdata) are the worked examples.
2. **Disconnect at teardown** (`g_signal_handlers_disconnect_matched` with
   `G_SIGNAL_MATCH_DATA`): for data that must OUTLIVE the widget or is shared by several widgets.
   Correct but *conditional*: it holds only if EVERY teardown path reaches the disconnect, so use
   it only where a single choke point guarantees that (the `severFaces` shape, `Pane.deinit`, a
   face's own `deinit`). `sever.zig` (a whole tree), `panel/view.zig`, `imhost.zig`,
   `remotectl.zig`, `configwatch.zig`.
   Owning a reference to the widget is NOT a substitute: our ref need not be the last one, so the
   widget's `::destroy` can still fire frames after we are freed.
3. **A liveness fence**: for callbacks that are not widget-attached at all and so have no widget
   to hang ownership on: idle callbacks, timers, async socket replies, cross-thread handbacks.
   `DrainHandle` exists for exactly this. The nullable back-pointer variant (`CompCtx.view`,
   severed by `PanelView.deinit`) is the same idea for a context that must survive its owner.

**Do not combine 1 and 2: that combination is worse than either alone.** A `GDestroyNotify` on a
signal connection runs when the CLOSURE is destroyed, and an explicit disconnect destroys the
closure: the disconnect *is* the free. Any code that expected the data to survive the disconnect
then has a use-after-free. Three cases around that rule:

- Qdata-at-finalize plus a disconnect is safely combinable, because there the free is tied to the
  object's finalize, not to the closure (`panelwin.zig` relies on that ordering).
- The rule forbids *expecting the data to outlive the disconnect*, not the disconnect itself.
  Deliberately disconnecting IN ORDER to free is correct and is how `tabsidebar.zig`'s
  `pruneTitleWatches` drops a per-page title watch: the `GDestroyNotify` runs, unregisters the
  context and releases the sidebar ref. Write it that way only where the notify is the single
  owner and the caller treats the context as gone immediately after.
- Where one context is user-data for several connections, exactly one owner: `panel/view.zig`'s
  `Compare` is owned by its qdata notify and *borrowed*, notify-free, by its four gesture
  controllers.

**`src/ui/panel/canary.zig` is a DETECTOR, not a fourth mechanism.** Panel heap contexts carry a
`magic: u32`, poisoned at free; every callback resolves user-data through `canary.live(T, user)`
and bails on a mismatch. It cannot make a wrong lifetime right: it converts an undebuggable
random crash into an immediate, obvious one at the first stale callback. The check must stay an
explicit branch: what ships is ReleaseFast, where `std.debug.assert` compiles away.

**GTK signal contexts allocated on the heap (`*Ctx` types) must carry their own
`allocator: std.mem.Allocator`** and pass a matching destroy callback as
`g_signal_connect_data`'s 5th arg. When the context owns nothing but itself that callback is
`cast.destroyCtx(T)` (`src/util/cast.zig`); do not hand-write another "resolve, then
`allocator.destroy`" fn. Every `add*Row` builder in `prefs.zig`, `menu.zig`'s `ActionSlot` and
`menuchrome.zig`'s `HoverCtx` connections use it. Write a custom `freeXxxCtx` only when the
context also owns slices or references that must be released first (`browser/locbar.zig`'s
`PathCtx.free`). Skip the destroy-notify only when the user-data is the dialog's main `Ctx`
(managed elsewhere) or is a non-heap pointer.

## Unsaved editor text

**It is dropped only after somebody was asked.** A pane close or detach asks through
`deferPaneDiscard` (`window.zig`), a tab close adds up `winfaces.paneDirtyCount` over its panes,
a window close uses `winfaces.closeToll`, a session takeover refuses while the count is not 0. A
new path that destroys an editor face needs one of these. `editorjournal.keep_unsaved` is set
only around windows nobody confirmed closing (a signal, a logout); a release then writes a last
recovery snapshot instead of discarding it.

**The editor's OWN window asks nothing, because it keeps everything** (`editor_restore_session`,
`src/ui/editorsession.zig`): every unsaved text is in the journal and the list of tabs in
`editor-session.json` BEFORE the window goes (`EditorView.closing_keeps`), and only what could
not be written is asked about. Its records carry `journal.Header.kept`: nobody else offers or
prunes them, so a pane must never count them as recovered work. One window owns the session, by
flock; text of any other window goes to the owner or waits for it.

## Settings

- Config lives in an arena: `applyConfigChange` clones into a fresh arena and frees the old one.
  Anything holding config-arena slices (pane `font_path`, `active_profile`, `font_family`, …)
  must be re-pointed in that loop.
- **Pane-level settings are `ProfileSettings` bundles.** `Config.settings` IS the Default
  profile; `[profile.<name>]` sections are COMPLETE copies (seeded from Default at parse time, no
  inherit sentinels). Resolve a pane's bundle with `Config.profileSettings(name)`
  (empty/"default"/unknown → Default); never write field-by-field profile-vs-global fallbacks.
  App-level keys (window, mouse, keybinds, rendering flags, bells, background image/opacity) stay
  flat on `Config`.

## Actions and keys

- `input.matchWithDefaults` is the one binding lookup (pane table or defaults, lowered-then-raw
  keyval) used by every face that dispatches global actions, `viewer.zig` included.
- `input.actionKey` is the one answer to which key an action has, and `Pane.canAct` (with
  `WebFace.canAct`) the one to whether it has something to act on: the pane menu greys by it, the
  command palette leaves the row out.
- A new action gets its row in `src/ui/commandcat.zig` (a test asks for it), which says in front
  of what and in which applications it is offered.

## Computers and Sessions

`docs/computers.md`. `src/machines/` is the GTK-free model (which computers, the memory in
`machines.json`, the words), `machinewatch.zig` asks and remembers for the whole process,
`machineswin.zig` shows it, `sessionopen.zig` opens or starts sessions, `hostpop.zig` is what a
click on the computer in a pane's title bar shows, and `namescard.zig` the card with a session's
names, in there and as a popover of its own.

- **What a session is called has one order**, `sessname.called` (title, name, subject, program
  title): the tab, the title bar, the window and the list all ask it. A face in front of the
  terminal comes before it.

- **Looking must never cost a login**: a computer with an open session is asked over that
  session's connection (`Terminal.requestHostList`).
- What `hostpop.zig` shows comes from `machinewatch.glance`, which never dials: without an open
  session it only tells what was seen last.
- A daemon from before 23 December 2026 does not tell which assistant is in a session. The daemon
  of THIS computer is asked instead (`src/machines/peers.zig`), never the other one a second time.
- An attached connection's plain `.list` answers for ITS SESSION ONLY (the worker does); only a
  reply with `scope: "host"` may replace what is remembered.
- Closing a tab forgets its session, closing a WINDOW must not: a logout closes every window
  first.

## Restart Sketerm

`src/ui/restart.zig` (`docs/lifecycle.md`) replaces the program in its own process and keeps
every shell. State of a window or pane that must come along goes in `SavedWindow`/`PaneSpec`,
written for `Kept.running` only; work that ends with the program is counted in `restart.Lost`,
which asks first.

## Shared helpers

Each of these exists because the logic HAD been written twice.

- `cast.userData(T, user)` in `src/util/cast.zig` collapses `@ptrCast(@alignCast(user.?))` for
  GTK callbacks.
- `webframe.zig` is the one place for browser frame presentation (refcounted `Map`,
  `buildBgraTexture`, `decodeInlineRect`, `cefButton`/`modsOf`/`modsFromState`), shared by
  `webface.zig` and `webaction.zig`.
- `debounce.zig` is the one debounced-write state machine: its `teardown()` FLUSHES a pending
  write instead of dropping it, which is why the tree sidebar and the file browser both keep a
  width changed in the last 400ms before close.
