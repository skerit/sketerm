# src/render: atlas, passes, shaders

`docs/gpu.md` is the reference. The widget that drives these passes is
`src/ui/terminal_surface.zig`.

## One `GtkGLArea` per pane, nothing shared at the GL level

Each `TerminalSurface` owns its own `Atlas` (`surface.atlas`), built against its own context;
there is no window-level root context or share group. **Reparenting unrealizes the `GtkGLArea`
and destroys its `GdkGLContext`**, so `TerminalSurface`'s realize handler
(`terminal_surface.zig`, `onRealize`) treats every realize as potentially a re-realize:
`Atlas.deinit`, then `forgetGL()` on every pass and on `ImageStore`, so the realize path rebuilds
against the fresh context. Without this, cached non-zero shader IDs from a dead context cause
silent black renders. A new pass needs its own `forgetGL()` call there.

## Renderer invariants

- After ANY atlas rebuild/swap, call `surface.onAtlasRebuilt()`: the single method that does
  `cell_pass.markAllDirty()` plus the GridPass `vbuf_valid`/`vbo_uploaded`/`row_caches_valid`
  resets (generation counters reset to 0 and won't trip eviction detection). Never hand-copy that
  list again.
- GridPass `Snapshot` must gain a hash/field for any new Screen-side overlay state (hints, copy
  cursor, …) or the vbuf won't rebuild.
- Emoji/CJK rows render via CellPass, not GridPass: `rowNeedsBidiOrComplexShape` only routes
  RTL/complex scripts to the overlay. Glyph-rendering changes must hit BOTH shader pairs.

## Shaders carry NO `#version`/`precision` lines

`gl.zig`'s `compileShader` injects a per-API header (`300 es` on Linux/GLES, `330 core` on macOS
desktop GL); adding a version line to a shader source breaks one of the two platforms.
`zig build smoke-gl-core` compiles every shader under desktop GL 3.3 core (the macOS path) via
Mesa. Never call `gtk_gl_area_set_use_es` directly; use `gl.requestArea` + `gl.adoptAreaApi`.

## Colours and line decorations have one home, `style.zig`

- `style.Resolver` is the ONE place a style entry becomes colours (bold-bright, reverse, dim,
  conceal, min-contrast, SGR 58), used by both `cell_pass` and `grid_pass`. Don't copy that logic
  into a third place.
- The same file owns ALL SGR line-decoration geometry: rects
  (`decoThin`/`decoStrip`/`decoDoubleLines`) and the undercurl wave
  (`CURLY_*`/`curlyStripHeight`), plus `DECO_GLSL`, the one GLSL mirror generated from those very
  constants and prepended to BOTH shader pairs (`sk_decoStrip`, `sk_curlyCoverage`).
- CellPass places its strip in-shader while GridPass emits quads on the CPU, so a hand-written
  rect or a second wave formula in either pass is a visible seam on rows that switch passes.
  `smoke-cell`'s deco + curly stages assert per-scanline and per-column parity.
