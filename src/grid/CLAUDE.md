# src/grid: cells, Screen, scrollback, selection

GTK-free and compiled into `sketerm-mux`: no GTK or GLib here. A new `Screen` field is classified
in `src/mux/snapshot.zig`'s `field_policy`, or the build fails (`src/mux/CLAUDE.md`).

## `Cell` is `extern struct`, 8 bytes flat

Heavy data (OSC 8 links, multi-codepoint clusters, styles, Glyph Protocol glyphs) lives in side
tables on `Screen` (`pool`, `links`, `clusters`, `glyphs`); image placements live in the pane's
`ImageStore`. `comptime` asserts pin the size at 8.

## Viewer state on a `Screen` follows its text

- Anything that names display rows (selection, copy cursor, view offset, search matches) moves in
  `Screen.followIntoScrollback` when lines scroll out.
- A resize or a snapshot lays the text out anew, and `viewplace.zig` finds the scroll position,
  selection and copy cursor again by the text around them (`Window` repeats the search and leaves
  hint mode, `modes.relayout`). Anything that holds line ids is remapped in `reflowMain`
  (`shellLineIds`).
- Search matches are set with `setSearchHighlights` and read after `settleSearchRows`.
- Use `clampedViewOffset()`, never `view_offset`, to turn a pointer or cursor position into a
  row.
- A config value pushed into a `Screen` that snapshots do not carry goes in
  `snapshot.keepViewerSettings`, or the next snapshot resets it.
- New state that is drawn over the text (hints, a cursor) also needs a field in GridPass's
  `Snapshot`, or the screen is not redrawn (`src/render/CLAUDE.md`).
- A synchronized update (`?2026h`) holds painting for at most 150 ms (`Terminal.capSyncHold`).

## CSI handling is split

`Screen.csi()` (`screen_ops.zig`) is a small dispatcher that routes by `params.private` to
`csiPrivate` (`?`), `csiAux` (`>`), `csiKittyKbd` (`=`/`<`), or `csiPublic`. Don't fold logic
back into one giant function. CSI params are u16; `Event.Csi` carries colon sub-params via
`setSub(idx)`/`isSub`.
