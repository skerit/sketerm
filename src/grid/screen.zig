//! Screen: active + alternate screen buffers (DECSET 47/1047/1049),
//! the scrollback ring (capacity-bounded, oldest lines evicted), the
//! cursor, and the apply functions that consume parser events. The
//! daemon's session owns the authoritative Screen; each attached GUI
//! pane holds a mirror fed the same events.

const std = @import("std");
const cell_mod = @import("cell.zig");
const Cell = @import("cell.zig").Cell;
const Flags = @import("cell.zig").Flags;
const flagsToU8 = @import("cell.zig").flagsToU8;
const flagsFromU8 = @import("cell.zig").flagsFromU8;
const Line = @import("line.zig").Line;
const LineScaling = @import("line.zig").Scaling;
const style_pool = @import("style_pool.zig");
const Pool = style_pool.Pool;
const Entry = style_pool.Entry;
const Attrs = style_pool.Attrs;
const Color = style_pool.Color;
const borders = @import("borders.zig");
const overlay = @import("overlay.zig");
const Event = @import("../parser/event.zig").Event;
const utf8 = @import("../util/utf8.zig");
const strz = @import("../util/strz.zig");
const repeat = @import("../util/repeat.zig").repeat;
const palette_default_256 = @import("palette.zig").default_256;
const kitty_ph = @import("kitty_placeholder.zig");
const links_mod = @import("links.zig");
const viewplace = @import("viewplace.zig");
const glyph_protocol = @import("../parser/glyph_protocol.zig");

pub const CMD_ZONE_CAP = 64;

/// How many OSC 133 prompt rows are remembered.
const PROMPT_MARK_CAP = 256;

/// A completed OSC 133 C/D command-output zone. Stored as stable
/// line IDs; 0/0 = empty slot.
pub const CmdZone = extern struct {
    start_id: u64 = 0,
    end_id: u64 = 0,
    exit: i32 = 0,
    _pad: i32 = 0,
};

/// A command zone resolved to display-buffer rows (negative =
/// scrollback). Output rows are [start_row, end_row).
pub const CmdZoneRows = struct {
    start_row: i32,
    end_row: i32,
    exit: i32,
};

/// Upper bound on registered Kitty virtual placements. Bounded like
/// `USER_VAR_CAP` because the map is app-keyed, is carried in every
/// snapshot, and would otherwise grow without limit; past the cap a
/// NEW image id is ignored while existing ones still update.
pub const VIRTUAL_PLACEMENT_CAP = 1024;

/// Upper bound on distinct `OSC 1337 ; SetUserVar` names; keeps a
/// runaway app from growing the store without limit.
pub const USER_VAR_CAP = 64;

/// One iTerm2 user variable. Both slices are GPA-owned.
pub const UserVar = struct {
    name: []u8,
    value: []u8,
};

/// Built-in selection highlight color (RGBA) used when no OSC 17 /
/// OSC 21 override is set. Must match the grid_pass selection quad.
pub const default_selection_bg: [4]f32 = .{ 0.4, 0.55, 0.85, 0.45 };

/// A kitty Unicode-placeholder virtual placement: the image is laid
/// out across `rows` × `cols` cells. 0 = "derive from the image's
/// native pixel size and the cell size".
pub const VirtualPlacement = struct {
    rows: u32 = 0,
    cols: u32 = 0,
    placement_id: u32 = 0,
};

/// The image cell a U+10EEEE placeholder cell shows. Recorded when the
/// cell is printed and resolved against the live grid at draw time, so a
/// tile exists exactly as long as the placeholder cell carrying it: text
/// written over the cell retires it, and an image transmitted after the
/// cells still shows.
pub const PlaceholderTile = struct {
    image_id: u32,
    img_row: u16,
    img_col: u16,
};

/// A placeholder cell's identity: its line's stable id, so the tile
/// scrolls, enters scrollback and survives line moves with its cell.
pub const PlaceholderKey = struct {
    line_id: u64,
    col: u16,
};

/// Upper bound on recorded placeholder tiles (one per cell). Past it the
/// table is pruned of tiles whose cells no longer exist; what still does
/// not fit is not recorded, and that cell draws nothing.
pub const PLACEHOLDER_TILE_CAP = 65536;

/// Consecutive placeholder cells on one display row showing one image
/// row left to right, so the renderer draws them as a single quad.
pub const PlaceholderRun = struct {
    display_row: u16,
    col: u16,
    len: u16,
    image_id: u32,
    img_row: u16,
    /// The image column of the run's first cell.
    img_col: u16,
};

/// A placeholder cell mid-assembly: base char printed at (screen_row,
/// screen_col); up to three diacritics decode the image-cell row,
/// column, and id high-byte.
pub const PendingPlaceholder = struct {
    screen_row: u16,
    screen_col: u16,
    /// Image id from the cell foreground (low 24 bits); the 3rd
    /// diacritic may OR in the high byte at flush time.
    image_id: u32,
    diac: [3]u32 = .{ 0, 0, 0 },
    n_diac: u8 = 0,
};

/// Coordinates of the most recently emitted placeholder tile, for the
/// auto-increment of a following diacritic-less cell.
pub const LastPlaceholder = struct {
    screen_row: u16,
    screen_col: u16,
    image_id: u32,
    img_row: u32,
    img_col: u32,
};

pub const Screen = struct {
    cols: u16,
    rows: u16,

    /// Active screen rows (cols cells each).
    active: []Line,
    /// Alternate screen (lazily allocated).
    alt: ?[]Line = null,
    use_alt: bool = false,

    /// Scrollback ring — receives lines scrolled off the top of the
    /// main screen. Capped at `scrollback_capacity`. Once at cap, new
    /// pushes overwrite the oldest slot in place (O(1) eviction)
    /// rather than shifting the whole ArrayList — that cost was
    /// 50µs per evict on a 10k cap, dominating the parser bench.
    /// `scrollback_head` is the index of the oldest entry; once
    /// `items.len == capacity` the buffer behaves as a ring.
    scrollback: std.ArrayList(Line) = .empty,
    scrollback_head: usize = 0,
    scrollback_capacity: usize = 10_000,
    /// Rendering offset (0 = bottom, > 0 = scrolled up by N lines).
    view_offset: u32 = 0,
    /// When true, any output (printCp / scrollUp / lineFeed) snaps
    /// view_offset back to 0. Off by default — matches xterm.
    /// Mirrors gnome-terminal's "scroll on output" toggle.
    scroll_on_output: bool = false,
    /// Gate for the tab-activity signal (config `track_tab_activity`).
    /// When false, the drain skips the visible-change check entirely.
    track_activity: bool = true,
    /// Punctuation chars considered "part of a word" for double-click
    /// selection. Default is sensible for paths + URLs. Set from
    /// Config.word_chars at pane spawn / applyConfigChange.
    word_chars: []const u8 = "-_.,/?:@&=+%~",
    /// Set by onChildEof when the PTY child has exited. Pane.onTick
    /// reads this on the next frame and acts per Window.exit_action,
    /// then clears the flag (so we don't re-fire). Stays false on
    /// alt-screen swaps.
    child_exited: bool = false,
    child_exit_status: i32 = 0,

    /// Cursor position, 0-indexed.
    row: u16 = 0,
    col: u16 = 0,

    /// Until the first alt save, DECRC sees the main save as in single-slot snapshots.
    saved: SavedCursor = .{},
    alt_saved: ?SavedCursor = null,

    /// Current SGR-derived style index.
    cur_style: u16 = 0,
    /// Overstrike (`CSI 8:7 m`, DECSET 20): prints add a layer on top of
    /// the cell under the cursor instead of replacing it (`overlay.zig`).
    /// Cursor rendition state like `cur_style`, but kept out of the
    /// style entry so it never multiplies entries: SGR 0/28 clear it,
    /// DECSC/DECRC save and restore it.
    overstrike: bool = false,

    /// Scroll region (DECSTBM). Inclusive bounds.
    scroll_top: u16 = 0,
    scroll_bot: u16,

    /// Modes.
    autowrap: bool = true,
    origin_mode: bool = false,
    insert_mode: bool = false,
    /// DECSET 2004 — bracketed paste.
    bracketed_paste: bool = false,
    /// OSC 52 read queries allowed (config `clipboard_read = allow`).
    /// Off by default: any app on the PTY could exfiltrate the
    /// clipboard. Denied queries get an empty reply.
    allow_clipboard_read: bool = false,
    /// Mode 2031 — push a `CSI ? 997 ; 1|2 n` report when the color
    /// scheme flips dark/light (notifyColorScheme).
    mode_2031: bool = false,
    /// Mode 2048 — in-band resize reports: `CSI 48;rows;cols;hpx;wpx t`
    /// immediately on set and after every resize.
    in_band_resize: bool = false,
    /// Current scheme as the GUI last pushed it (bg luminance).
    /// Answers `CSI ? 996 n`; true until the GUI says otherwise.
    color_scheme_dark: bool = true,
    /// Mux mirror screens: the daemon's authoritative Screen answers
    /// every protocol query — a mirror replying too would double
    /// every response the app sees. respond() no-ops when set;
    /// GUI-owned replies (clipboard read, color-scheme) use
    /// respondForce instead.
    mute_responses: bool = false,
    /// Mux daemon screens: skip the queries only the GUI can answer
    /// (OSC 52 read, DSR ?996) so the attached mirror replies alone.
    defer_gui_queries: bool = false,
    /// LNM (mode 20) — when set, LF / VT / FF also perform CR (move
    /// cursor to column 0 in addition to advancing a row). Mostly a
    /// historical mode but a few apps set it explicitly.
    line_feed_mode: bool = false,

    /// xterm window-title stack (CSI 22/23 t). tmux + screen use it
    /// to swap titles when nested. Cap of 8 entries; older pushes
    /// drop. Each entry is an owned UTF-8 byte slice.
    title_stack: [8]?[]u8 = @as([8]?[]u8, @splat(null)),
    title_stack_depth: u8 = 0,
    /// Most recently set title (via OSC 0/2). Owned. Used by the
    /// title-stack save/restore.
    last_title: ?[]u8 = null,
    /// Display name of the active font, surfaced via OSC 50 ; ?
    /// queries. Set externally (Pane.attachFont). Empty string means
    /// "we'll respond with a generic Monospace string".
    font_name: []const u8 = "",
    /// Cell pixel size — set by Pane.onResize. CSI 14t reports
    /// `rows*cell_pixel_h` and `cols*cell_pixel_w`. Zero falls back
    /// to the legacy 8/16 approximation.
    cell_pixel_w: u16 = 0,
    cell_pixel_h: u16 = 0,
    /// DECSET 1004 — focus reporting.
    focus_reports: bool = false,
    /// DECCKM (mode 1) — application cursor keys (arrows emit
    /// `ESC O X` instead of `ESC [ X`).
    app_cursor_keys: bool = false,
    /// DECPAM / DECPNM (ESC = / ESC >) — application keypad mode.
    /// Numpad keys emit `ESC O p..y` instead of digits when set.
    app_keypad: bool = false,
    /// DECSET 25 — cursor visibility.
    cursor_visible: bool = true,
    /// DECSCUSR cursor shape.
    cursor_shape: CursorShape = .block_blink,
    /// Blink phase — true=visible, false=hidden. Toggled by the
    /// rendering layer when the shape is a blinking variant.
    cursor_blink_on: bool = true,
    /// Bumped whenever the whole viewport is replaced under the
    /// cursor: a full erase (ED 2), an alternate-screen swap,
    /// a resize, or a reattach snapshot. Purely advisory — the
    /// cursor trail watches it so it teleports instead of smearing a
    /// diagonal across content that no longer exists. Never
    /// serialised; wrapping is harmless since only inequality is
    /// tested.
    viewport_epoch: u32 = 0,
    /// Mouse mode (1000/1002/1003) — last-set value.
    mouse_mode: u16 = 0,
    /// Mouse encoding (1006/1015 etc).
    mouse_sgr: bool = false,
    /// Mouse-encoding flavour: legacy X10 default; promoted by
    /// DECSET 1005 (UTF-8), 1006 (SGR — kept in sync with mouse_sgr
    /// for back-compat), 1015 (urxvt), 1016 (SGR pixel).
    mouse_enc: MouseEnc = .legacy,
    /// Pending SS2 / SS3 single-shift consumed by the next printCp.
    pending_single_shift: PendingSingleShift = .none,
    /// DECSET 2026 — synchronized output. While on, the renderer
    /// suppresses redraws so the app can stage a multi-step update
    /// and have it appear atomically. Reset triggers an immediate
    /// redraw via the dirty flag.
    sync_output: bool = false,
    /// Counts the synchronized updates begun, so a viewer that gives up
    /// on one that never ends can tell it from the next.
    sync_serial: u32 = 0,

    /// Pending wrap: cursor "logically" past col cols-1, awaiting
    /// next print to actually wrap. Matches xterm semantics.
    pending_wrap: bool = false,

    /// UTF-8 reassembly for `print_byte` events.
    decoder: utf8.Decoder = .{},

    /// Set on any state change; cleared by the renderer after using.
    dirty: bool = true,

    /// Selection (mouse drag).
    selection: @import("selection.zig").Selection = .{},

    /// Copy-mode cursor (keyboard-driven selection). Display-buffer
    /// coordinates: row 0..rows-1 = active screen, negative =
    /// scrollback (-1 = bottom-most line). Window owns the mode and
    /// drives this; null = copy mode inactive. Renderer draws a
    /// hollow amber block at this cell.
    copy_cursor: ?CopyCursor = null,

    /// Scrollback search results — when non-empty, the renderer
    /// overlays a translucent highlight on every match. The Window
    /// owns the SearchMatch buffer, which `settleSearchRows` updates in
    /// place; set it with `setSearchHighlights`. `search_active_idx` is the index
    /// of the currently-selected match (rendered brighter).
    search_highlights: []SearchMatch = &.{},
    /// Rows the text has scrolled up since `search_highlights` was last
    /// settled: a scroll must not walk every match.
    search_scrolled: i32 = 0,
    search_active_idx: i32 = -1,

    /// Keyboard-hints overlays (quick-select mode). When non-empty,
    /// the renderer draws a label badge at each match start plus a
    /// translucent highlight over its range. The Window owns the
    /// buffer; rows are DISPLAY rows captured at collect time.
    hints_overlay: []const HintOverlay = &.{},

    /// Image-placement retention for mux snapshots. The GUI keeps
    /// placements in the per-pane ImageStore; the headless daemon
    /// has no panes, so when `retain_images` is set every on_image
    /// emission is also copied here (capped, oldest evicted) and the
    /// snapshot carries the list so reattach restores images.
    retain_images: bool = false,
    retained_images: std.ArrayList(RetainedImage) = .empty,
    retained_image_bytes: usize = 0,

    /// Predictive-echo overlay (remote panes). Speculative glyphs
    /// drawn underlined at active-screen cells until the real echo
    /// arrives; the Terminal's Predictor owns the buffer and keeps
    /// it empty unless display is warranted.
    predictions_overlay: []const @import("../mux/predict.zig").Cell = &.{},

    pool: *Pool,
    allocator: std.mem.Allocator,

    /// OSC 8 hyperlinks: the targets, and the id stamped on cells
    /// written while a link is open (0 = none).
    links: links_mod.Table,
    current_link_id: links_mod.Id = 0,

    /// IME preedit (composition-in-progress). UTF-8, owned. Empty
    /// when no composition active. Renderer overlays at cursor.
    preedit_text: ?[]u8 = null,

    /// Microsecond timestamp when BEL was last received. Renderer
    /// flashes a translucent white overlay for ~200ms after.
    bell_at_us: i64 = 0,
    /// BELs received by this Screen object, ever: lets a reader driven after
    /// a whole batch count bells the timestamp would merge. Restarts at 0
    /// with a new Screen (a snapshot resync).
    bell_seq: u64 = 0,

    /// Last printed codepoint (for REP, CSI Pn b). 0 = none.
    last_print_cp: u32 = 0,
    /// Position of the cell that received `last_print_cp`. Used by
    /// the cluster store to attach extending codepoints (combining
    /// marks, ZWJ continuations, skin-tone modifiers) to the right
    /// cell. row-encoded as (u32(row) << 16) | u32(col).
    /// maxInt(u32) means the base is gone but REP can still repeat it.
    last_print_key: u32 = 0,
    /// Cluster store: `(row << 16) | col` → list of extending
    /// codepoints stamped onto that cell. Persists until the cell
    /// is overwritten, the line is cleared, or content scrolls off.
    /// Selection extraction reads from here to emit full grapheme
    /// clusters; the renderer ignores them and draws the base only.
    clusters: std.AutoHashMap(u32, std.ArrayList(u32)),

    /// Kitty graphics receive-side state (chunked transmissions,
    /// stored images for separate place actions, PNG decode).
    kitty_images: @import("kitty_images.zig").Manager,

    /// Glyph Protocol glossary (APC `25a1;r` registrations). Side
    /// table like `links`/`clusters` — the cell's rune IS the key.
    /// Deliberately NOT cleared by fullReset (RIS) and shared across
    /// the alt-screen switch, matching Rio.
    glyphs: @import("glyph_glossary.zig").Glossary,

    /// Kitty Unicode-placeholder virtual placements, keyed by image_id.
    /// A `U=1` placement registers here instead of drawing at the
    /// cursor; U+10EEEE cells later tile the image across the grid.
    virtual_placements: std.AutoHashMap(u32, VirtualPlacement),
    /// The placeholder cell currently being assembled (base printed,
    /// diacritics still arriving). Finalized into an image tile by
    /// `flushPlaceholder` when the next base char or non-print event
    /// lands. Null when not mid-placeholder.
    ph_pending: ?PendingPlaceholder = null,
    /// The last finalized placeholder tile — drives auto-increment for
    /// the next cell when it omits row/column diacritics.
    ph_last: ?LastPlaceholder = null,
    /// The tile each placeholder cell shows, keyed by its line id and
    /// column. Entries are only HINTS: `placeholderTileAt` accepts one
    /// only while that cell still holds U+10EEEE in the tile's image
    /// colour, so overwritten cells need no bookkeeping here.
    ph_tiles: std.AutoHashMap(PlaceholderKey, PlaceholderTile),

    /// Default fg / bg / cursor color overrides, RGBA in 0..1.
    /// Set via OSC 10 / 11 / 12, reset via OSC 110 / 111 / 112.
    /// Renderer syncs from these. cursor_color all-zero = use fg.
    default_fg: [4]f32 = .{ 0.92, 0.92, 0.92, 1.0 },
    default_bg: [4]f32 = .{ 0.10, 0.10, 0.10, 1.0 },
    cursor_color: [4]f32 = .{ 0, 0, 0, 0 },
    /// What OSC 110/111 reset to — the CONFIGURED defaults, kept
    /// separate because OSC 10/11 mutate default_fg/bg directly.
    /// The Window sets these alongside default_fg/bg.
    configured_fg: [4]f32 = .{ 0.92, 0.92, 0.92, 1.0 },
    configured_bg: [4]f32 = .{ 0.10, 0.10, 0.10, 1.0 },

    /// Selection (highlight) colors. Set via OSC 17 (bg) / 19 (fg),
    /// reset via OSC 117 / 119. Sentinel alpha=0 = "unset": the
    /// renderer falls back to its built-in translucent highlight and
    /// leaves selected-cell foreground untouched.
    selection_bg: [4]f32 = .{ 0, 0, 0, 0 },
    selection_fg: [4]f32 = .{ 0, 0, 0, 0 },

    /// iTerm2 `OSC 1337 ; SetUserVar=name=<b64value>` store. A small
    /// app→terminal key/value channel (status bars, IPC). Names cap at
    /// USER_VAR_CAP entries; setting an existing name overwrites it,
    /// an empty value clears it. Owned by the GPA, freed in deinit.
    user_vars: std.ArrayList(UserVar) = .empty,

    /// Runtime 256-color palette (overrides the comptime defaults).
    /// Set via OSC 4 ; n ; rgb:... ; reset via OSC 104.
    palette: [256][3]u8 = palette_default_256,

    /// Prompt-mark scrollback rows reported by OSC 133 ; A. Ring
    /// of the last 256 prompt rows for future "jump to previous
    /// prompt" navigation.
    /// Stable line IDs. Incremented at every new-line birth (init,
    /// scroll, scrollback push, alt-screen swap, reflow). prompt_marks
    /// stores IDs (not display rows) so they survive scrolling.
    next_line_id: u64 = 1,
    prompt_marks: [PROMPT_MARK_CAP]u64 = @as([PROMPT_MARK_CAP]u64, @splat(0)),
    prompt_marks_len: u16 = 0,
    prompt_marks_head: u16 = 0,

    /// OSC 133 command-output zones. C captures the line where the
    /// command's output begins; D closes the zone (output rows are
    /// [C-row, D-row), the D row holds the next prompt). Stored as
    /// stable line IDs so the zone survives scrolling into scrollback.
    /// `last_*` describe the most recently COMPLETED command.
    pending_output_start_id: u64 = 0,
    /// C arrived mid-line (bash's DEBUG trap fires before the shell's
    /// accept-line newline is echoed): the zone start is the NEXT
    /// line, captured at the following linefeed so the echoed command
    /// row stays out of the extracted output.
    pending_output_awaits_nl: bool = false,
    last_output_start_id: u64 = 0,
    last_output_end_id: u64 = 0,
    /// Exit status from `OSC 133 ; D ; <code>` (0 when not reported).
    last_cmd_exit: i32 = 0,
    /// Monotonic completed-command identity for mux clients waiting
    /// across snapshots without mistaking output quiescence for exit.
    cmd_completion_seq: u64 = 0,

    /// Ring of completed command zones (command-block UX: gutter
    /// marks, click-to-select, failed-command minimap). extern so the
    /// renderer can hash the raw bytes without padding UB. Zone rows
    /// have line IDs in [start_id, end_id) — IDs are birth-ordered,
    /// so display-row membership is an ID range check.
    cmd_zones: [CMD_ZONE_CAP]CmdZone = @as([CMD_ZONE_CAP]CmdZone, @splat(.{})),
    cmd_zones_len: u16 = 0,
    cmd_zones_head: u16 = 0,

    /// OSC 99 (kitty desktop notifications) accumulator. Chunks with
    /// the same identifier append payload parts until `d` signals
    /// done; a different identifier discards the unfinished one.
    /// Transient — not snapshotted.
    notify_id: [64]u8 = undefined,
    notify_id_len: u8 = 0,
    notify_title: std.ArrayList(u8) = .empty,
    notify_body: std.ArrayList(u8) = .empty,
    /// U+2028-separated button labels (p=buttons payload).
    notify_buttons: std.ArrayList(u8) = .empty,
    /// Raw image bytes for the notification icon (p=icon payload).
    notify_icon_data: std.ArrayList(u8) = .empty,
    /// Decoded themed-icon name (metadata key n, first one kept).
    notify_icon_name: std.ArrayList(u8) = .empty,
    notify_urgency: ?u8 = null,
    notify_report: bool = false,
    notify_focus: bool = true,
    notify_occasion: NotificationEvent.Occasion = .always,

    /// modifyOtherKeys level (CSI > 4 ; Pp m). 0=off, 1=ambiguous
    /// only, 2=all printable. Input encoder hasn't wired this yet.
    modify_other_keys: u8 = 0,

    /// DECSCNM — reverse-video mode. Renderer swaps default fg ↔ bg
    /// (and inverts cells with .default colors) when set. Off resets
    /// to normal.
    reverse_screen: bool = false,

    /// DECSET 40 = "allow 80↔132 column switching". When set,
    /// DECSET/DECRST 3 (DECCOLM) actually resizes the screen to
    /// 132 / 80 columns. xterm-compat default is OFF.
    allow_decolm: bool = false,

    /// Kitty progressive-enhancement keyboard flags. Bitmask:
    /// 0x01 disambiguate, 0x02 events, 0x04 alt-keys, 0x08 all-keys,
    /// 0x10 associated-text. `CSI > N u` pushes, `CSI < N u` pops,
    /// `CSI = N ; M u` sets/ors/clears without touching the stack.
    /// Stack depth 9.
    kitty_kbd_flags: u8 = 0,
    kitty_kbd_stack: [9]u8 = @as([9]u8, @splat(0)),
    kitty_kbd_depth: u8 = 0,
    /// The same three values for the buffer that is NOT active: the
    /// protocol keeps separate stacks per screen, so a full-screen app
    /// cannot leak its flags to the shell it returns to. Swapped by
    /// `toggleAltScreen`.
    kitty_kbd_other_flags: u8 = 0,
    kitty_kbd_other_stack: [9]u8 = @as([9]u8, @splat(0)),
    kitty_kbd_other_depth: u8 = 0,

    /// Custom tab stops. One bool per column, true = stop set.
    /// Default: every 8th column starting at 0.
    tab_stops: std.ArrayList(bool) = .empty,

    /// G0/G1 character-set designations. ASCII or DEC special graphics.
    charset_g0: Charset = .ascii,
    charset_g1: Charset = .ascii,
    /// Which slot is locked-shift active. SO/SI swap this.
    active_charset: ActiveCharset = .g0,

    /// Side-effect sink — optional callbacks invoked by apply.
    sink: Sink = .{},

    pub const CursorShape = enum {
        block_blink,
        block_steady,
        underline_blink,
        underline_steady,
        bar_blink,
        bar_steady,
    };

    pub const Charset = enum { ascii, dec_graphics };
    pub const ActiveCharset = enum { g0, g1 };

    pub const SavedCursor = struct {
        /// A real save can reflow through (0,0); the initial home position cannot.
        explicit: bool = false,
        row: u16 = 0,
        col: u16 = 0,
        pending_wrap: bool = false,
        style: u16 = 0,
        origin: bool = false,
        autowrap: bool = true,
        charset_g0: Charset = .ascii,
        charset_g1: Charset = .ascii,
        active_charset: ActiveCharset = .g0,
        link_id: links_mod.Id = 0,
        overstrike: bool = false,

        fn resizeClipped(self: *SavedCursor, old_cols: u16, cols: u16, rows: u16, dropped: u16) void {
            const kept = self.row >= dropped and self.row - dropped < rows;
            if (self.pending_wrap and kept and cols > old_cols) self.col = old_cols;
            if (cols != old_cols or !kept) self.pending_wrap = false;
            self.row = @min(self.row -| dropped, rows -| 1);
            self.col = @min(self.col, cols -| 1);
        }
    };

    /// SS2 (ESC N) and SS3 (ESC O) single-shift the next printable
    /// codepoint into G2 / G3 respectively. We don't model G2/G3
    /// charsets, so the shift is consumed without effect — but the
    /// flag has to exist so the parser-level escape doesn't leak.
    pub const PendingSingleShift = enum { none, ss2, ss3 };

    /// Mouse-event encoding format. Apps select one via DECSET
    /// 1005/1006/1015/1016 (mutually exclusive in practice — last
    /// set wins). `legacy` is the X10 byte-tuple format.
    pub const MouseEnc = enum {
        legacy, // ESC [ M Cb Cx Cy (3 bytes after M; +32 each)
        utf8, // 1005 — same shape but Cx/Cy UTF-8 to allow >223
        sgr, // 1006 — ESC [ < b ; col ; row M/m (M=press, m=release)
        urxvt, // 1015 — ESC [ b+32 ; col ; row M
        sgr_pixel, // 1016 — like SGR but col/row in pixels
    };

    /// DEC special graphics translation. Only applies to bytes
    /// 0x60..0x7E in the ASCII range; outside that range the byte
    /// passes through unchanged.
    fn decGraphicsCp(b: u8) u32 {
        return switch (b) {
            0x5F => ' ',
            0x60 => 0x25C6, // ◆
            0x61 => 0x2592, // ▒
            0x66 => 0x00B0, // °
            0x67 => 0x00B1, // ±
            0x68 => 0x2424, // ␤
            0x69 => 0x240B, // ␋
            0x6A => 0x2518, // ┘
            0x6B => 0x2510, // ┐
            0x6C => 0x250C, // ┌
            0x6D => 0x2514, // └
            0x6E => 0x253C, // ┼
            0x6F => 0x23BA, // ⎺
            0x70 => 0x23BB, // ⎻
            0x71 => 0x2500, // ─
            0x72 => 0x23BC, // ⎼
            0x73 => 0x23BD, // ⎽
            0x74 => 0x251C, // ├
            0x75 => 0x2524, // ┤
            0x76 => 0x2534, // ┴
            0x77 => 0x252C, // ┬
            0x78 => 0x2502, // │
            0x79 => 0x2264, // ≤
            0x7A => 0x2265, // ≥
            0x7B => 0x03C0, // π
            0x7C => 0x2260, // ≠
            0x7D => 0x00A3, // £
            0x7E => 0x00B7, // ·
            else => b,
        };
    }

    pub const Sink = struct {
        ctx: ?*anyopaque = null,
        on_title: ?*const fn (ctx: ?*anyopaque, title: []const u8) void = null,
        on_bell: ?*const fn (ctx: ?*anyopaque) void = null,
        on_write_pty: ?*const fn (ctx: ?*anyopaque, bytes: []const u8) void = null,
        on_clipboard_set: ?*const fn (ctx: ?*anyopaque, text: []const u8) void = null,
        on_cwd: ?*const fn (ctx: ?*anyopaque, cwd: []const u8) void = null,
        on_image: ?*const fn (ctx: ?*anyopaque, img: ImageEvent) void = null,
        /// Kitty animation/control state changed. Render hosts use this
        /// to install or retire continuous frame-clock work directly.
        on_image_animation: ?*const fn (ctx: ?*anyopaque) void = null,
        on_notification: ?*const fn (ctx: ?*anyopaque, ev: NotificationEvent) void = null,
        /// ConEmu progress report `OSC 9 ; 4 ; st ; pr` (emitted by
        /// zig build, systemd, PowerShell, ...). st: 0 clear,
        /// 1 normal, 2 error, 3 indeterminate, 4 paused; pr 0-100.
        on_progress: ?*const fn (ctx: ?*anyopaque, state: u8, percent: u8) void = null,
        /// Kitty delete dispatch with full delete-action context.
        on_image_delete_full: ?*const fn (ctx: ?*anyopaque, ev: ImageDeleteEvent) void = null,
        /// OSC 22 ; <name> — set X11 / GTK mouse-cursor shape. Names
        /// follow the X cursor font ("hand2", "watch", "crosshair",
        /// "text", "default", etc.); GTK accepts the same set via
        /// `gtk_widget_set_cursor_from_name`.
        on_pointer_shape: ?*const fn (ctx: ?*anyopaque, name: []const u8) void = null,
        /// DECANM toggle (DECSET/DECRST 2). When `set == false`,
        /// the parser switches into VT52 mode; when true, returns to
        /// ANSI/VT100. Terminal wires this to its Parser.vt52_mode.
        on_decanm: ?*const fn (ctx: ?*anyopaque, ansi: bool) void = null,
        /// OSC 52 read query (`OSC 52 ; Pc ; ?`). Only fired when
        /// `allow_clipboard_read` is set; the sink must answer
        /// asynchronously with `OSC 52 ; <sel> ; <base64>` via
        /// write-pty. `selection` is 'c' (clipboard) or 'p' (primary).
        on_clipboard_get: ?*const fn (ctx: ?*anyopaque, selection: u8) void = null,
        /// Glyph Protocol `q` system-coverage probe: does a system
        /// font render `cp` as something other than tofu? Only the
        /// GUI (with its Atlas + fontconfig) can answer; unset means
        /// "no system coverage".
        on_glyph_coverage: ?*const fn (ctx: ?*anyopaque, cp: u32) bool = null,
        /// OSC 1337 ; SetProfile=<name> — app requests this pane adopt
        /// a configured profile. Untrusted: the GUI maps an unknown
        /// name to the Default profile.
        on_set_profile: ?*const fn (ctx: ?*anyopaque, name: []const u8) void = null,
        /// OSC 133/633 `C` — a command's output began (running).
        on_cmd_start: ?*const fn (ctx: ?*anyopaque) void = null,
        /// OSC 133/633 `D` — the command-output zone closed. Only
        /// fires when a matching `C` opened a zone (a bare `D` after
        /// attach mid-command is dropped, like the zone itself).
        on_cmd_end: ?*const fn (ctx: ?*anyopaque, exit: i32) void = null,
    };

    /// Desktop-notification request flowing out of the screen. All
    /// slices are borrowed — valid only for the duration of the sink
    /// call. Simple producers (OSC 9 / 777 / 1337) fill title/body
    /// and leave the rest defaulted; OSC 99 fills everything.
    pub const NotificationEvent = struct {
        pub const Occasion = enum { always, unfocused, invisible };

        /// Sanitized identifier ([A-Za-z0-9_+.-], ≤64) — used to
        /// replace/withdraw and echoed in activation reports.
        id: []const u8 = "",
        title: []const u8 = "",
        body: []const u8 = "",
        /// Themed icon name (OSC 99 metadata key n, decoded).
        icon_name: []const u8 = "",
        /// Raw image bytes (PNG/JPEG/GIF) for the icon (p=icon).
        icon_data: []const u8 = "",
        /// Button labels separated by U+2028 (0xE2 0x80 0xA8).
        buttons_raw: []const u8 = "",
        /// 0 = low, 1 = normal, 2 = critical. Null = unspecified.
        urgency: ?u8 = null,
        /// App asked for an activation report (`a=report`): clicking
        /// the notification (or button N) must echo
        /// `OSC 99 ; i=<id> ; [N]` back to the PTY.
        want_report: bool = false,
        /// Focus the originating pane on activation (default on).
        want_focus: bool = true,
        /// When to actually show (o= key).
        occasion: Occasion = .always,
        /// p=close — withdraw the notification with this id instead
        /// of showing anything.
        close: bool = false,
    };

    /// Keep only the characters the OSC 99 spec allows in
    /// identifiers, so a hostile id can't inject escape data when
    /// echoed in reports. Returns the (possibly shorter) sanitized
    /// prefix written into `out`.
    pub fn sanitizeNotifyId(id: []const u8, out: []u8) []const u8 {
        var n: usize = 0;
        for (id) |ch| {
            if (n >= out.len) break;
            const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or
                (ch >= '0' and ch <= '9') or ch == '_' or ch == '-' or ch == '+' or ch == '.';
            if (ok) {
                out[n] = ch;
                n += 1;
            }
        }
        return out[0..n];
    }

    /// One `a=d` request, with everything the protocol's selectors
    /// can key on. `what` is the `d=` letter; its case decides only
    /// whether the source data is freed as well, so both cases select
    /// the same placements.
    ///
    /// The selectors are: a/A all, i/I by image id, n/N by image
    /// number, c/C intersecting the cursor, p/P intersecting a cell,
    /// q/Q that cell at one z, x/X a column, y/Y a row, z/Z a
    /// z-index, r/R an id range, f/F animation frames.
    pub const ImageDeleteEvent = struct {
        /// 0 = delete-all-images. Otherwise the specific image.
        image_id: u32 = 0,
        /// 0 = any placement of the image. Otherwise specific.
        placement_id: u32 = 0,
        what: u8 = 'a',
        /// Image number for n/N.
        image_number: u32 = 0,
        /// Cell coordinates for c/C, p/P, q/Q, x/X, y/Y — already
        /// resolved to 0-based screen coordinates (the protocol's are
        /// 1-based, and c/C uses the cursor's).
        x: u32 = 0,
        y: u32 = 0,
        /// z-index for q/Q and z/Z.
        z: i32 = 0,
        /// Inclusive image-id range for r/R.
        id_lo: u32 = 0,
        id_hi: u32 = 0,

        /// Does this request select a placement of `image_id` at the
        /// given cell rectangle? The rectangle is in screen cells;
        /// callers that do not track one pass a zero-size rect and get
        /// the id-based selectors only.
        pub fn selects(
            self: ImageDeleteEvent,
            img_id: u32,
            place_id: u32,
            img_number: u32,
            z_index: i32,
            col: i32,
            row: i32,
            cols: i32,
            rows: i32,
        ) bool {
            const covers_cell = struct {
                fn f(cx: i64, cy: i64, c0: i32, r0: i32, cw: i32, rh: i32) bool {
                    if (cw <= 0 or rh <= 0) return false;
                    return cx >= c0 and cx < @as(i64, c0) + cw and
                        cy >= r0 and cy < @as(i64, r0) + rh;
                }
            }.f;
            const matches_placement = self.placement_id == 0 or place_id == self.placement_id;
            return switch (self.what) {
                'a', 'A' => true,
                'i', 'I' => img_id == self.image_id and matches_placement,
                'n', 'N' => img_number != 0 and img_number == self.image_number and matches_placement,
                'c', 'C', 'p', 'P' => covers_cell(self.x, self.y, col, row, cols, rows),
                'q', 'Q' => z_index == self.z and covers_cell(self.x, self.y, col, row, cols, rows),
                'x', 'X' => cols > 0 and @as(i64, self.x) >= col and @as(i64, self.x) < @as(i64, col) + cols,
                'y', 'Y' => rows > 0 and @as(i64, self.y) >= row and @as(i64, self.y) < @as(i64, row) + rows,
                'z', 'Z' => z_index == self.z,
                'r', 'R' => img_id >= self.id_lo and img_id <= self.id_hi,
                // f/F deletes animation frames, not placements.
                else => false,
            };
        }
    };

    /// A placement's cell extent as the signed count `ImageDeleteEvent.selects`
    /// wants. `c=`/`r=` are parsed straight off the escape sequence and
    /// saturate at u32 max, so a plain `@intCast` to i32 is illegal
    /// behaviour on input nothing bounds; 0 means "one cell".
    pub fn cellExtent(v: u32) i32 {
        if (v == 0) return 1;
        return @intCast(@min(v, @as(u32, std.math.maxInt(i32))));
    }

    pub const ImageEvent = struct {
        width: u32,
        height: u32,
        /// Borrowed slice — valid only for the duration of the call.
        /// Sink must copy if it needs the data later.
        rgba: []const u8,
        row: u16,
        col: u16,
        /// Kitty graphics image_id (0 = sixel/iterm2/anonymous).
        image_id: u32 = 0,
        /// Placement selector retained independently of evictable source pixels.
        image_number: u32 = 0,
        /// Kitty graphics placement_id.
        placement_id: u32 = 0,
        /// Z-index for stacking.
        z_index: i32 = 0,
        /// Destination size in cells (Kitty `c=`/`r=`). 0 = render at
        /// native pixel size.
        cells_wide: u32 = 0,
        cells_high: u32 = 0,
        /// Source-rect crop in image-pixel coords (Kitty `x=`,`y=`,
        /// `w=`,`h=`). w==0 or h==0 means "use the whole image".
        src_x: u32 = 0,
        src_y: u32 = 0,
        src_w: u32 = 0,
        src_h: u32 = 0,
        /// Pixel offset inside the starting cell (Kitty `X=`, `Y=`),
        /// so an image can sit off the cell grid. Clamped to the cell
        /// by the sender; the renderer just adds them.
        cell_x_offset: u32 = 0,
        cell_y_offset: u32 = 0,
        /// Stable line id of the placement's top row. The renderer
        /// resolves this to a live display row every frame so the image
        /// scrolls with its content (and into scrollback). 0 = no
        /// anchor: the image stays pinned to `row` (legacy behavior).
        anchor_id: u64 = 0,
    };

    /// An ImageEvent with owned pixels — what `retain_images` keeps
    /// for the mux snapshot.
    pub const RetainedImage = struct {
        ev: ImageEvent,
        /// `ev.rgba` aliases this owned buffer.
        owned: []u8,
    };

    /// Total pixel bytes retained for snapshots; beyond this the
    /// oldest placements are dropped (they reappear when the app
    /// redraws). Must leave room under the 16 MB wire frame cap.
    pub const RETAIN_IMAGE_BUDGET: usize = 12 * 1024 * 1024;
    /// Bound metadata and snapshot overhead even for empty pixel payloads.
    pub const RETAIN_IMAGE_COUNT: usize = 4096;

    /// Emit an image to the sink, retaining a copy when configured.
    fn emitImage(self: *Screen, ev_in: ImageEvent) void {
        var ev = ev_in;
        if (ev.image_number == 0 and ev.image_id != 0)
            ev.image_number = self.kitty_images.numberOf(ev.image_id);
        // Anchor to the stable line id of the placement's top row so the
        // renderer can track it through scroll + scrollback. Guard the
        // row against the buffer bounds; 0 leaves it pinned.
        if (ev.anchor_id == 0) {
            const b = self.buf();
            if (ev.row < b.len) ev.anchor_id = b[ev.row].id;
        }
        if (self.sink.on_image) |f| f(self.sink.ctx, ev);
        if (!self.retain_images) return;
        if (ev.rgba.len > RETAIN_IMAGE_BUDGET) return;
        const owned = self.allocator.dupe(u8, ev.rgba) catch return;
        var copy = ev;
        copy.rgba = owned;
        // Reserve BEFORE evicting the superseded entries, so a failed
        // allocation leaves the retained set exactly as it was.
        self.retained_images.ensureUnusedCapacity(self.allocator, 1) catch {
            self.allocator.free(owned);
            return;
        };
        // A placement REPLACES the one it shares an (image_id, placement_id)
        // with — `image_store.addWithPlacement` marks that one deleting, so
        // replaying both yields exactly what replaying the newest yields.
        // Retaining both is therefore pure waste, and unbounded waste: an
        // app that re-places every frame (a spinner on a status line) fills
        // the whole byte budget with copies of the same cell. One real
        // session held 4,679 placements that collapsed to 243 — 12.00 MiB
        // spent to say 0.63 MiB, which pushed its snapshot past the wire
        // frame limit and made the session unattachable. The `image_id != 0`
        // guard and the placement_id rule mirror that function exactly;
        // anonymous placements (sixel, iTerm2) legitimately stack.
        if (ev.image_id != 0) {
            var kept: usize = 0;
            for (self.retained_images.items) |old| {
                const same_pid = (ev.placement_id == 0 and old.ev.placement_id == 0) or
                    old.ev.placement_id == ev.placement_id;
                if (old.ev.image_id == ev.image_id and same_pid) {
                    self.retained_image_bytes -= old.owned.len;
                    self.allocator.free(old.owned);
                } else {
                    self.retained_images.items[kept] = old;
                    kept += 1;
                }
            }
            self.retained_images.items.len = kept;
        }
        self.retained_images.appendAssumeCapacity(.{ .ev = copy, .owned = owned });
        self.retained_image_bytes += owned.len;
        self.trimRetainedImages();
    }

    fn trimRetainedImages(self: *Screen) void {
        var dropped: usize = 0;
        while (self.retained_image_bytes > RETAIN_IMAGE_BUDGET or
            self.retained_images.items.len - dropped > RETAIN_IMAGE_COUNT)
        {
            const old = self.retained_images.items[dropped];
            self.retained_image_bytes -= old.owned.len;
            self.allocator.free(old.owned);
            dropped += 1;
        }
        if (dropped > 0) {
            const items = self.retained_images.items;
            std.mem.copyForwards(RetainedImage, items, items[dropped..]);
            self.retained_images.items.len -= dropped;
        }
    }

    /// Prune retained placements to mirror a delete command.
    fn pruneRetainedImages(self: *Screen, ev: ImageDeleteEvent) void {
        if (!self.retain_images or self.retained_images.items.len == 0) return;
        // Older snapshots may predate the placement-count cap.
        self.trimRetainedImages();
        var anchor_storage: [RETAIN_IMAGE_COUNT]LineIdRequest = undefined;
        const anchors = anchor_storage[0..self.retained_images.items.len];
        const positional = switch (ev.what) {
            'c', 'C', 'p', 'P', 'q', 'Q', 'x', 'X', 'y', 'Y' => true,
            else => false,
        };
        if (positional) {
            for (self.retained_images.items, anchors) |ri, *request| request.* = .{ .line_id = ri.ev.anchor_id };
            self.resolveLineIdRows(anchors);
        }
        var kept: usize = 0;
        for (self.retained_images.items, 0..) |old, index| {
            const ri = old.ev;
            // Retained images know where they were placed, so every
            // positional selector can be answered here. Cell extent is
            // whatever the placement asked for; a native-size image
            // (cells 0) still occupies its top-left cell.
            const cols: i32 = cellExtent(ri.cells_wide);
            const rows: i32 = cellExtent(ri.cells_high);
            const row: ?i32 = if (!positional or ri.anchor_id == 0) @intCast(ri.row) else anchors[index].row;
            const hit = if (ev.what == 'a' or ev.what == 'A')
                (ev.image_id == 0 or ri.image_id == ev.image_id)
            else
                row != null and ev.selects(
                    ri.image_id,
                    ri.placement_id,
                    ri.image_number,
                    ri.z_index,
                    @intCast(ri.col),
                    row orelse 0,
                    cols,
                    rows,
                );
            if (hit) {
                self.retained_image_bytes -= old.owned.len;
                self.allocator.free(old.owned);
            } else {
                self.retained_images.items[kept] = old;
                kept += 1;
            }
        }
        self.retained_images.items.len = kept;
    }

    pub fn clearRetainedImages(self: *Screen) void {
        for (self.retained_images.items) |ri| self.allocator.free(ri.owned);
        self.retained_images.clearRetainingCapacity();
        self.retained_image_bytes = 0;
    }

    /// Hash of the currently-VISIBLE grid: every cell (rune + style +
    /// flags) of the active/alt buffer, plus the cursor position. Used
    /// to tell "the screen actually changed" from "bytes merely arrived"
    /// — identical output (an app repainting the same frame, keep-alive
    /// traffic, a cursor-position query) yields the same hash and so does
    /// NOT count as activity. Cursor blink and selection are excluded
    /// (not app-driven content).
    pub fn contentHash(self: *Screen) u64 {
        var h = std.hash.Wyhash.init(0);
        for (self.buf()) |ln| {
            h.update(std.mem.sliceAsBytes(ln.cells));
        }
        h.update(std.mem.asBytes(&self.row));
        h.update(std.mem.asBytes(&self.col));
        return h.final();
    }

    /// Where an anchored image should draw right now.
    pub const ImageRow = union(enum) {
        /// Display row (0 = top); may fall outside [0, rows) when the
        /// image straddles an edge — GL clipping handles the overflow.
        visible: i32,
        /// The anchor line still exists but isn't in the current
        /// viewport (scrolled away). Keep the image; don't draw it.
        offscreen,
        /// The anchor line has fallen out of the scrollback ring. The
        /// image can never be shown again — free it.
        evicted,
    };

    /// Resolve an image's stable anchor line id to its live display row,
    /// mirroring grid_pass's row→line mapping (scrollback rows first
    /// under `view_offset`, then the active/alt buffer). Costs at most
    /// one buffer scan plus a bounded scrollback-window scan per call.
    pub fn imageRowForAnchor(self: *Screen, anchor_id: u64) ImageRow {
        if (anchor_id == 0) return .offscreen;
        const b = self.buf();
        const sb_count = self.scrollbackCount();
        const view_off: u32 = self.clampedViewOffset();

        // Current buffer: display row = buffer index + view_off.
        for (b, 0..) |ln, i| {
            if (ln.id == anchor_id) return .{ .visible = @as(i32, @intCast(i)) + @as(i32, @intCast(view_off)) };
        }

        // Visible scrollback window (top `view_off` display rows) plus a
        // margin of one screen height above it, so a tall image whose
        // anchor scrolled just past the top edge still draws its lower
        // rows (GL clips the part above). Bounded by `rows`, so the scan
        // stays cheap regardless of ring size.
        if (sb_count > 0) {
            const win_lo: u32 = (sb_count -| view_off) -| self.rows;
            var i: u32 = win_lo;
            while (i < sb_count) : (i += 1) {
                if (self.scrollbackLine(i).id == anchor_id) {
                    return .{ .visible = @as(i32, @intCast(i)) - @as(i32, @intCast(sb_count)) + @as(i32, @intCast(view_off)) };
                }
            }
        }

        // Not in the buffer or the scanned window. Line ids are assigned
        // in birth order, so anything older than the oldest surviving
        // line has been evicted; otherwise it's simply scrolled away.
        const oldest: u64 = if (sb_count > 0)
            self.scrollbackLine(0).id
        else if (b.len > 0)
            b[0].id
        else
            0;
        if (anchor_id < oldest) return .evicted;
        return .offscreen;
    }

    pub fn init(allocator: std.mem.Allocator, pool: *Pool, cols: u16, rows: u16) !*Screen {
        const self = try allocator.create(Screen);
        errdefer allocator.destroy(self);

        const active = try allocator.alloc(Line, rows);
        errdefer allocator.free(active);
        var initialized: u16 = 0;
        errdefer for (active[0..initialized]) |*l| l.deinit(allocator);
        // Initial line IDs start at 1 and increment as we fill rows.
        var id_counter: u64 = 1;
        for (active) |*l| {
            l.* = try Line.init(allocator, cols);
            l.id = id_counter;
            id_counter += 1;
            initialized += 1;
        }

        self.* = .{
            .cols = cols,
            .rows = rows,
            .active = active,
            .scroll_bot = if (rows > 0) rows - 1 else 0,
            .pool = pool,
            .allocator = allocator,
            .links = .init(allocator),
            .clusters = std.AutoHashMap(u32, std.ArrayList(u32)).init(allocator),
            .kitty_images = @import("kitty_images.zig").Manager.init(allocator),
            .glyphs = @import("glyph_glossary.zig").Glossary.init(allocator),
            .virtual_placements = std.AutoHashMap(u32, VirtualPlacement).init(allocator),
            .ph_tiles = std.AutoHashMap(PlaceholderKey, PlaceholderTile).init(allocator),
            .next_line_id = id_counter,
        };
        try self.resetTabStops();
        return self;
    }

    pub fn deinit(self: *Screen) void {
        self.clearRetainedImages();
        self.retained_images.deinit(self.allocator);
        self.notify_title.deinit(self.allocator);
        self.notify_body.deinit(self.allocator);
        self.notify_buttons.deinit(self.allocator);
        self.notify_icon_data.deinit(self.allocator);
        self.notify_icon_name.deinit(self.allocator);
        for (self.active) |*l| l.deinit(self.allocator);
        self.allocator.free(self.active);
        if (self.alt) |alt| {
            for (alt) |*l| {
                var mut = l.*;
                mut.deinit(self.allocator);
            }
            self.allocator.free(alt);
        }
        for (self.scrollback.items) |*l| l.deinit(self.allocator);
        self.scrollback.deinit(self.allocator);
        self.tab_stops.deinit(self.allocator);
        self.links.deinit();
        // Free grapheme clusters.
        var cl_it = self.clusters.iterator();
        while (cl_it.next()) |entry| entry.value_ptr.deinit(self.allocator);
        self.clusters.deinit();
        self.kitty_images.deinit();
        self.glyphs.deinit();
        self.virtual_placements.deinit();
        self.ph_tiles.deinit();
        for (self.user_vars.items) |uv| {
            self.allocator.free(uv.name);
            self.allocator.free(uv.value);
        }
        self.user_vars.deinit(self.allocator);
        if (self.preedit_text) |t| self.allocator.free(t);
        if (self.last_title) |t| self.allocator.free(t);
        for (&self.title_stack) |*entry| {
            if (entry.*) |t| self.allocator.free(t);
            entry.* = null;
        }
        self.allocator.destroy(self);
    }

    fn cellKey(row: u32, col: u32) u32 {
        return (row << 16) | (col & 0xFFFF);
    }

    /// Losing the base ends mark attachment but REP still needs its codepoint.
    fn movePrintBase(self: *Screen, key: ?u32) void {
        self.last_print_key = key orelse std.math.maxInt(u32);
        if (self.ph_pending) |*pp| {
            if (key) |k| {
                pp.screen_row = @intCast(k >> 16);
                pp.screen_col = @truncate(k);
            } else self.ph_pending = null;
        }
    }

    fn moveLastPlaceholder(self: *Screen, key: ?u32) void {
        const k = key orelse {
            self.ph_last = null;
            return;
        };
        self.ph_last.?.screen_row = @intCast(k >> 16);
        self.ph_last.?.screen_col = @truncate(k);
    }

    /// Drop any cluster attached to (row, col). Called on cell
    /// overwrite + erase + line clear so stale clusters don't
    /// linger.
    fn clearClusterAt(self: *Screen, row: u16, col: u16) void {
        const key = cellKey(row, col);
        if (self.clusters.fetchRemove(key)) |entry| {
            var v = entry.value;
            v.deinit(self.allocator);
        }
    }

    /// Ceiling on the codepoints one cell's grapheme cluster may hold.
    /// Unicode's Stream-Safe Text Format (UAX #15) caps a combining
    /// sequence at 30 non-starters, so no legitimate text reaches this;
    /// unbounded, `printf 'a'; while :; do printf '\xcc\x81'; done`
    /// grows one cell's list until the daemon that owns every session
    /// is out of memory. It also keeps the length inside the `u16` the
    /// mux snapshot encodes it as.
    pub const CLUSTER_CP_MAX: usize = 32;

    /// Append an extending codepoint to the cluster at (row, col),
    /// dropping it once the cluster is `CLUSTER_CP_MAX` long.
    /// Caller has already verified it's an extending codepoint and
    /// that a base glyph exists at that cell.
    fn appendCluster(self: *Screen, row: u16, col: u16, cp: u32) void {
        const key = cellKey(row, col);
        const gop = self.clusters.getOrPut(key) catch |err| {
            std.debug.print("sketerm: appendCluster getOrPut OOM: {s}\n", .{@errorName(err)});
            return;
        };
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        if (gop.value_ptr.items.len >= CLUSTER_CP_MAX) return;
        gop.value_ptr.append(self.allocator, cp) catch |err| {
            std.debug.print("sketerm: appendCluster append OOM: {s}\n", .{@errorName(err)});
        };
    }

    /// Look up the cluster (if any) at (row, col). Returns slice of
    /// extending codepoints; empty if none.
    pub fn clusterAt(self: *const Screen, row: u16, col: u16) []const u32 {
        const key = cellKey(row, col);
        if (self.clusters.get(key)) |list| return list.items;
        return &.{};
    }

    /// Discard the active buffer's combining marks on erase, reset or buffer switch.
    pub fn clearAllClusters(self: *Screen) void {
        if (self.clusters.count() == 0) return;
        var it = self.clusters.iterator();
        while (it.next()) |entry| {
            var v = entry.value_ptr.*;
            v.deinit(self.allocator);
        }
        self.clusters.clearRetainingCapacity();
    }

    /// Drop clusters for cells at (row, lo..hi).
    pub fn clearClustersRange(self: *Screen, row: u16, lo: u16, hi: u16) void {
        if (self.clusters.count() == 0 or lo >= hi) return;
        // Whichever is less to look at: the range, or every cluster.
        if (hi - lo < self.clusters.capacity()) {
            for (lo..hi) |col| self.clearClusterAt(row, @intCast(col));
            return;
        }
        var it = self.clusters.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            if (key < cellKey(row, lo) or key > cellKey(row, hi - 1)) continue;
            entry.value_ptr.deinit(self.allocator);
            self.clusters.removeByPtr(entry.key_ptr);
        }
    }

    fn shiftedKey(key: u32, top: u16, bottom: u16, delta: i32, rows: []const Line) ?u32 {
        const row = key >> 16;
        if (row < top or row > bottom) return key;
        const dest = @as(i32, @intCast(row)) + delta;
        if (dest < top or dest > bottom or dest >= rows.len) return null;
        const cells = rows[@intCast(dest)].cells;
        const col: u16 = @truncate(key);
        if (col >= cells.len or cells[col].rune == 0) return null;
        return cellKey(@intCast(dest), col);
    }

    /// Move only live cluster entries; a scroll must not scan every cell in the grid.
    pub fn shiftClusterRows(self: *Screen, top: u16, bottom: u16, delta: i32, rows: []const Line) void {
        if (self.last_print_cp != 0) self.movePrintBase(shiftedKey(self.last_print_key, top, bottom, delta, rows));
        if (self.ph_last) |last| self.moveLastPlaceholder(shiftedKey(cellKey(last.screen_row, last.screen_col), top, bottom, delta, rows));
        if (self.clusters.count() == 0) return;
        var it = self.clusters.iterator();
        while (it.next()) |entry| {
            if (shiftedKey(entry.key_ptr.*, top, bottom, delta, rows)) |key| {
                entry.key_ptr.* = key;
            } else {
                entry.value_ptr.deinit(self.allocator);
                self.clusters.removeByPtr(entry.key_ptr);
            }
        }
        // No key lookup is valid between the in-place moves and this rebuild.
        if (delta != 0) self.clusters.rehash();
    }

    /// Public wrapper for the wide-char predicate used by the
    /// renderer when laying out preedit text.
    pub fn isWide(cp: u32) bool {
        return isWideCp(cp);
    }

    /// Blank both halves of any wide-char pair overlapping `col`.
    /// Overwriting or erasing one half of a pair must not leave the
    /// other half behind: an orphaned wide-left keeps drawing the old
    /// glyph, an orphaned continuation renders as a permanently blank
    /// cell (ghost cells after CJK is overwritten by narrow text).
    /// `ln` is always the cursor row's line (every call site takes it
    /// from `self.line(self.row)`), which is what lets the cluster keys
    /// of the blanked halves be dropped here: callers only ever clear the
    /// cluster range from the cursor rightwards, so the left half of a
    /// pair straddling that boundary kept a cluster on a now-blank cell.
    pub fn splitWidePair(self: *Screen, ln: *Line, col: u16) void {
        if (col >= self.cols) return;
        const f = ln.cells[col].flags;
        const other: ?u16 = if (f & cell_mod.FLAG_WIDE_LEFT != 0)
            (if (col + 1 < self.cols and (ln.cells[col + 1].flags & cell_mod.FLAG_WIDE_CONT) != 0) col + 1 else null)
        else if (f & cell_mod.FLAG_WIDE_CONT != 0)
            (if (col > 0 and (ln.cells[col - 1].flags & cell_mod.FLAG_WIDE_LEFT) != 0) col - 1 else null)
        else
            return;
        const blank = self.blankStyle();
        ln.cells[col] = .{ .style_ref = blank };
        if (other) |o| ln.cells[o] = .{ .style_ref = blank };
        if (self.clusters.count() == 0) return;
        self.clearClusterAt(self.row, col);
        if (other) |o| self.clearClusterAt(self.row, o);
    }

    /// Word-class membership for double-click word selection.
    /// Shared with copy mode's w/b motions via word_motion.zig.
    fn isWordCell(self: *const Screen, cell: Cell) bool {
        return @import("word_motion.zig").member(.word, self.word_chars, cell);
    }

    /// Set selection to the word containing (row, col). Used by
    /// double-click in the UI layer.
    pub fn selectWordAt(self: *Screen, row: i32, col: i32) void {
        const cells = self.lineCellsAt(row) orelse return;
        if (col < 0 or @as(usize, @intCast(col)) >= cells.len) return;
        const cidx: usize = @intCast(col);
        const here = cells[cidx];
        if (!self.isWordCell(here)) {
            // Non-word cell → select just this column.
            self.selection.start(row, col, .normal);
            self.selection.extend(row, col + 1);
            self.dirty = true;
            return;
        }
        // Walk left.
        var lo: usize = cidx;
        while (lo > 0 and self.isWordCell(cells[lo - 1])) lo -= 1;
        // Walk right.
        var hi: usize = cidx;
        while (hi + 1 < cells.len and self.isWordCell(cells[hi + 1])) hi += 1;
        self.selection.start(row, @intCast(lo), .normal);
        self.selection.extend(row, @intCast(hi + 1));
        self.dirty = true;
    }

    /// Set selection to an entire row.
    pub fn selectLineAt(self: *Screen, row: i32) void {
        const cells = self.lineCellsAt(row) orelse return;
        self.selection.start(row, 0, .normal);
        self.selection.extend(row, @intCast(cells.len));
        self.dirty = true;
    }

    /// Record a prompt-mark at the current row (called from OSC 133).
    fn recordPromptMark(self: *Screen) void {
        const cap: u16 = self.prompt_marks.len;
        const idx = self.prompt_marks_head;
        // Record the current row's *line ID*, not the row number.
        // Display rows scroll, IDs don't.
        const buf_const = if (self.use_alt) self.alt.? else self.active;
        if (self.row >= self.rows) return;
        self.prompt_marks[idx] = buf_const[self.row].id;
        self.prompt_marks_head = (idx + 1) % cap;
        if (self.prompt_marks_len < cap) self.prompt_marks_len += 1;
    }

    /// Allocate a fresh, monotonically-increasing line ID. u64 — won't
    /// wrap in any plausible session (1 ID/ns × 580 years).
    pub fn nextLineId(self: *Screen) u64 {
        const id = self.next_line_id;
        self.next_line_id += 1;
        return id;
    }

    /// Push a completed command zone onto the ring (OSC 133 D).
    fn recordCmdZone(self: *Screen, start_id: u64, end_id: u64, exit: i32) void {
        const cap: u16 = CMD_ZONE_CAP;
        self.cmd_zones[self.cmd_zones_head] = .{ .start_id = start_id, .end_id = end_id, .exit = exit };
        self.cmd_zones_head = (self.cmd_zones_head + 1) % cap;
        if (self.cmd_zones_len < cap) self.cmd_zones_len += 1;
    }

    /// Iterate the zone ring, newest first. idx 0 = most recent.
    pub fn cmdZone(self: *const Screen, idx: u16) ?CmdZone {
        if (idx >= self.cmd_zones_len) return null;
        const cap: u32 = CMD_ZONE_CAP;
        const slot: u16 = @intCast((@as(u32, self.cmd_zones_head) + cap - 1 - @as(u32, idx)) % cap);
        return self.cmd_zones[slot];
    }

    /// Find the zone containing `display_row` (negative = scrollback)
    /// via the line-ID range check: zone rows were born between the
    /// C row and the D row, so their IDs fall in [start_id, end_id).
    pub fn cmdZoneContainingDisplayRow(self: *const Screen, display_row: i32) ?CmdZoneRows {
        if (self.use_alt) return null;
        const ln = self.lineAt(display_row) orelse return null;
        if (ln.id == 0) return null;
        var i: u16 = 0;
        while (i < self.cmd_zones_len) : (i += 1) {
            const z = self.cmdZone(i).?;
            if (ln.id >= z.start_id and ln.id < z.end_id) {
                const start = self.rowForLineIdFast(z.start_id) orelse return null;
                const end = self.rowForLineIdFast(z.end_id) orelse return null;
                if (end <= start) return null;
                return .{ .start_row = start, .end_row = end, .exit = z.exit };
            }
        }
        return null;
    }

    /// Line-wise select a command zone's output rows. Returns true
    /// when a zone covered `display_row` and the selection was set.
    pub fn selectCmdZoneAt(self: *Screen, display_row: i32) bool {
        const z = self.cmdZoneContainingDisplayRow(display_row) orelse return false;
        self.selection.start(z.start_row, 0, .line_select);
        self.selection.extend(z.end_row - 1, @intCast(self.cols));
        self.dirty = true;
        return true;
    }

    /// Binary-search common ordered history, falling back for reordered IDs; use resolveLineIdRows for batches.
    pub fn rowForLineIdFast(self: *const Screen, line_id: u64) ?i32 {
        return self.rowForLineIdOrdered(line_id) orelse self.rowForLineId(line_id);
    }

    /// `rowForLineIdFast` without its walk of all history when the
    /// search misses, which every evicted line does.
    fn rowForLineIdOrdered(self: *const Screen, line_id: u64) ?i32 {
        if (line_id == 0 or self.use_alt) return null;
        for (self.active, 0..) |l, i| {
            if (l.id == line_id) return @intCast(i);
        }
        const sb_count = self.scrollbackCount();
        if (sb_count > 0) {
            var lo: u32 = 0;
            var hi: u32 = sb_count;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const mid_id = self.scrollbackLine(mid).id;
                if (mid_id == line_id) {
                    const from_bottom: i32 = @intCast(sb_count - mid);
                    return -from_bottom;
                }
                if (mid_id < line_id) lo = mid + 1 else hi = mid;
            }
        }
        return null;
    }

    /// The start rows of the failed command zones still in the buffer,
    /// in no particular order.
    pub fn failedZoneRows(self: *const Screen, out: *[CMD_ZONE_CAP]i32) []i32 {
        var n: usize = 0;
        var missed: [CMD_ZONE_CAP]LineIdRequest = undefined;
        var n_missed: usize = 0;
        for (self.cmd_zones[0..self.cmd_zones_len]) |z| {
            if (z.exit == 0) continue;
            if (self.rowForLineIdOrdered(z.start_id)) |row| {
                out[n] = row;
                n += 1;
            } else {
                missed[n_missed] = .{ .line_id = z.start_id };
                n_missed += 1;
            }
        }
        // One walk of history for all of them, not one each.
        self.resolveLineIdRows(missed[0..n_missed]);
        for (missed[0..n_missed]) |request| {
            out[n] = request.row orelse continue;
            n += 1;
        }
        return out[0..n];
    }

    pub const LineIdRequest = struct {
        line_id: u64,
        row: ?i32 = null,
        /// Resolver-owned scratch used to restore caller order.
        input_index: usize = 0,

        fn byId(_: void, a: @This(), b: @This()) bool {
            return a.line_id < b.line_id;
        }

        fn byInput(_: void, a: @This(), b: @This()) bool {
            return a.input_index < b.input_index;
        }
    };

    /// Resolve exact terminal rows in caller order without allocation or assumptions about history ID ordering.
    pub fn resolveLineIdRows(self: *const Screen, requests: []LineIdRequest) void {
        if (requests.len == 0) return;
        for (requests, 0..) |*request, index| {
            request.row = null;
            request.input_index = index;
        }
        std.mem.sort(LineIdRequest, requests, {}, LineIdRequest.byId);
        const lines = if (self.use_alt) self.alt.? else self.active;
        const sb_count = if (self.use_alt) 0 else self.scrollbackCount();
        // Reverse scrolling and partial-region edits can put newer IDs before
        // older ones. Search the sorted requests, not the history, once per row.
        for (0..lines.len + sb_count) |index| {
            const active = index < lines.len;
            const ln = if (active) &lines[index] else self.scrollbackLine(@intCast(index - lines.len));
            if (ln.id < requests[0].line_id or ln.id > requests[requests.len - 1].line_id or ln.id == 0) continue;
            var lo: usize = 0;
            var hi = requests.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (requests[mid].line_id < ln.id) lo = mid + 1 else hi = mid;
            }
            const row: i32 = if (active) @intCast(index) else @intCast(@as(i64, @intCast(index - lines.len)) - sb_count);
            while (lo < requests.len and requests[lo].line_id == ln.id) : (lo += 1) {
                // Match rowForLineId's active-first semantics, including duplicates.
                if (requests[lo].row == null) requests[lo].row = row;
            }
        }
        std.mem.sort(LineIdRequest, requests, {}, LineIdRequest.byInput);
    }

    /// Locate the display row containing `line_id`, including
    /// scrollback (negative result). Returns null if the ID isn't
    /// in either the active buffer or scrollback.
    pub fn rowForLineId(self: *const Screen, line_id: u64) ?i32 {
        if (line_id == 0) return null;
        const buf_const = if (self.use_alt) self.alt.? else self.active;
        for (buf_const, 0..) |l, i| {
            if (l.id == line_id) return @intCast(i);
        }
        if (!self.use_alt) {
            // Walk scrollback in oldest→newest logical order via the ring.
            const sb_count = self.scrollbackCount();
            var i: u32 = 0;
            while (i < sb_count) : (i += 1) {
                if (self.scrollbackLine(i).id == line_id) {
                    // Scrollback: -1 = bottom-most, -sb_count = oldest.
                    const from_bottom: i32 = @intCast(sb_count - i);
                    return -from_bottom;
                }
            }
        }
        return null;
    }

    /// Step to the previous (older) prompt mark visible in the buffer.
    /// Returns the new view_offset after the move, or null if there is
    /// no earlier mark.
    pub fn jumpPrevPrompt(self: *Screen) ?u32 {
        if (self.prompt_marks_len == 0) return null;
        // Iterate marks from most-recent to oldest; pick the first
        // whose row is *strictly above* the current top-of-view.
        const view_top: i32 = -@as(i32, @intCast(self.view_offset));
        var i: u16 = self.prompt_marks_len;
        while (i > 0) {
            i -= 1;
            const slot: u16 = @intCast((@as(u32, self.prompt_marks_head) + @as(u32, self.prompt_marks.len) - 1 - @as(u32, i)) % self.prompt_marks.len);
            const id = self.prompt_marks[slot];
            const row = self.rowForLineId(id) orelse continue;
            if (row < view_top) {
                const dist: u32 = @intCast(-row);
                const sb: u32 = @intCast(self.scrollback.items.len);
                self.view_offset = @min(sb, dist);
                self.dirty = true;
                return self.view_offset;
            }
        }
        return null;
    }

    pub fn jumpNextPrompt(self: *Screen) ?u32 {
        if (self.prompt_marks_len == 0) return null;
        const view_top: i32 = -@as(i32, @intCast(self.view_offset));
        var i: u16 = 0;
        while (i < self.prompt_marks_len) : (i += 1) {
            const slot: u16 = @intCast((@as(u32, self.prompt_marks_head) + @as(u32, self.prompt_marks.len) - @as(u32, self.prompt_marks_len) + @as(u32, i)) % self.prompt_marks.len);
            const id = self.prompt_marks[slot];
            const row = self.rowForLineId(id) orelse continue;
            if (row > view_top) {
                if (row >= 0) {
                    self.view_offset = 0;
                } else {
                    const dist: u32 = @intCast(-row);
                    self.view_offset = dist;
                }
                self.dirty = true;
                return self.view_offset;
            }
        }
        return null;
    }

    /// Clear the visible screen + the scrollback ring + send cursor
    /// home. Used by Ctrl+Shift+K (GNOME convention).
    pub fn clearAndScrollback(self: *Screen) void {
        for (self.buf()) |*l| l.clear();
        for (self.scrollback.items) |*l| l.deinit(self.allocator);
        self.scrollback.clearRetainingCapacity();
        self.scrollback_head = 0;
        self.clearAllClusters();
        self.movePrintBase(null);
        self.ph_last = null;
        self.ph_tiles.clearRetainingCapacity();
        self.row = 0;
        self.col = 0;
        self.view_offset = 0;
        self.pending_wrap = false;
        self.dirty = true;
    }

    /// Wipe only the scrollback ring — visible screen + cursor stay
    /// where they are. Useful when scrollback gets noisy but you
    /// don't want to lose the current screen contents.
    pub fn clearScrollbackOnly(self: *Screen) void {
        for (self.scrollback.items) |*l| l.deinit(self.allocator);
        self.scrollback.clearRetainingCapacity();
        self.scrollback_head = 0;
        // Snap view back to the live screen — the scrollback we were
        // looking at is gone.
        self.view_offset = 0;
        self.dirty = true;
    }

    /// Resize the screen to new dimensions while preserving as much
    /// content as possible. When columns change on the main buffer
    /// we run a full soft-wrap reflow (scrollback + active joined,
    /// re-chunked at new_cols, redistributed). The alt buffer always
    /// truncates/pads — apps that use it (vim, less, htop) handle
    /// their own resize. Cursor is re-placed at its logical position, and
    /// the viewer's scroll position, selection and copy cursor stay on
    /// their text (`viewplace.zig`).
    ///
    /// Failure-atomic: every allocation is staged before anything
    /// observable changes, so an OOM leaves the screen exactly as it
    /// was. It has to be — `cellAt` indexes rows unchecked, so a
    /// half-applied resize (rows at the new width, `cols` still at the
    /// old one, or the two buffers disagreeing) is an out-of-bounds
    /// write on the next print, not a degraded display.
    pub fn resize(self: *Screen, new_cols: u16, new_rows: u16) !void {
        if (new_cols == self.cols and new_rows == self.rows) return;

        const viewer = viewplace.note(self);
        const cols_changed = new_cols != self.cols;
        // reflowMain remaps active (row, col)-keyed clusters itself and
        // is failure-atomic on its own; every other buffer is staged.
        const reflow_main = cols_changed and !self.use_alt;

        // ── Stage ────────────────────────────────────────────────
        const main_drop = self.mainShrinkDrop(new_rows);
        const alt_drop = self.rows -| new_rows;
        var staged_active: ?StagedBuffer = null;
        errdefer if (staged_active) |*s| s.abort(self.allocator);
        if (!reflow_main) {
            staged_active = try StagedBuffer.stage(self.allocator, self.active, main_drop, new_cols, new_rows);
        }

        // Tab stops are the one piece the commit phase cannot roll back,
        // so reserve their storage here: `resizeTabStops` then only moves
        // a length. Swallowing this allocation failure left tab_stops
        // shorter than `cols` forever, which the snapshot encoder used to
        // reject on every attempt.
        try self.tab_stops.ensureTotalCapacity(self.allocator, new_cols);

        var staged_alt: ?StagedBuffer = null;
        errdefer if (staged_alt) |*s| s.abort(self.allocator);
        if (self.alt) |alt_buf| {
            // The alt buffer always truncates/pads — apps that use it
            // handle their own resize.
            staged_alt = try StagedBuffer.stage(self.allocator, alt_buf, alt_drop, new_cols, new_rows);
        }

        // While the alternate screen is active, the main buffer is resized
        // without reflow. Its scrollback must follow the new width too:
        // evicted scrollback cell slices are reused as active rows by the
        // scroll hot path after returning to the main screen.
        const restage_scrollback = cols_changed and self.use_alt and self.scrollback.items.len > 0;
        var staged_sb: [][]Cell = &.{};
        var staged_sb_ready: usize = 0;
        errdefer if (staged_sb.len > 0) {
            for (staged_sb[0..staged_sb_ready]) |cells| self.allocator.free(cells);
            self.allocator.free(staged_sb);
        };
        if (restage_scrollback) {
            staged_sb = try self.allocator.alloc([]Cell, self.scrollback.items.len);
            while (staged_sb_ready < staged_sb.len) : (staged_sb_ready += 1) {
                staged_sb[staged_sb_ready] = try copyCells(
                    self.allocator,
                    self.scrollback.items[staged_sb_ready].cells,
                    new_cols,
                );
            }
        }

        // ── Commit ───────────────────────────────────────────────
        self.viewport_epoch +%= 1;
        // Re-width the existing ring FIRST: the rows the main-buffer
        // commit below pushes onto it are already at `new_cols`, and
        // this paired loop demands the exact ring length it staged
        // against. `restage_scrollback` implies `use_alt`, which implies
        // `!reflow_main`, so nothing below this can still fail.
        if (staged_sb.len > 0) {
            for (self.scrollback.items, staged_sb) |*ln, cells| {
                if (ln.cells.len > 0) self.allocator.free(ln.cells);
                ln.cells = cells;
                ln.dirty = true;
            }
            self.allocator.free(staged_sb);
            staged_sb = &.{};
        }
        if (reflow_main) {
            self.reflowMain(new_cols, new_rows) catch |err| {
                self.viewport_epoch -%= 1;
                return err;
            };
        } else {
            const surviving = if (self.use_alt) staged_alt.?.rows else staged_active.?.rows;
            const drop = if (self.use_alt) alt_drop else main_drop;
            self.shiftClusterRows(0, self.rows -| 1, -@as(i32, drop), surviving);
            // A wider alt buffer exposes the insertion point that used to
            // sit just past the margin. Keep the final glyph intact.
            if (self.pending_wrap and self.row >= drop and new_cols > self.cols) self.col = self.cols;
            if (cols_changed or self.row < drop) self.pending_wrap = false;
            self.saved.resizeClipped(self.cols, new_cols, new_rows, main_drop);
            // Dropped rows leave off the TOP and shift surviving content
            // up — move the cursor with its line, or it ends up pointing
            // rows below the content it was on (the clamp below alone is
            // not enough).
            self.row -|= drop;
            // `self.active` is ALWAYS the main buffer: `toggleAltScreen`
            // flips `use_alt` and reads through `buf()`, it never swaps
            // this slot. So rows shifted off its top belong in scrollback
            // whether or not an alt-screen app happens to be up. Gating
            // the push on `!use_alt` freed the user's shell output every
            // time a resize landed while less/vim/htop was running. The
            // alt commit below still passes false: the alt screen has no
            // scrollback.
            staged_active.?.commit(self, &self.active, true);
            staged_active = null;
        }
        if (staged_alt) |*staged| {
            if (self.alt_saved) |*alt_saved| alt_saved.resizeClipped(self.cols, new_cols, new_rows, alt_drop);
            var alt_mut = self.alt.?;
            staged.commit(self, &alt_mut, false);
            self.alt = alt_mut;
            staged_alt = null;
        }

        self.resizeTabStops(new_cols);
        self.cols = new_cols;
        self.rows = new_rows;
        self.scroll_top = 0;
        self.scroll_bot = if (new_rows > 0) new_rows - 1 else 0;
        if (self.row >= new_rows) self.row = if (new_rows == 0) 0 else new_rows - 1;
        if (self.col >= new_cols) self.col = if (new_cols == 0) 0 else new_cols - 1;
        if (viewer) |place| place.restore(self);
        self.dirty = true;
        if (self.in_band_resize) self.sendResizeReport();
    }

    /// Main-buffer rows a height-only shrink scrolls out at the top: what
    /// no longer fits once the blank rows below the text are given up,
    /// but never the cursor's own row. `reflowMain` keeps the same rows.
    /// Under the alternate screen the main cursor may be unknown (DECSET
    /// 47 saves none), so there all the text is kept.
    fn mainShrinkDrop(self: *const Screen, new_rows: u16) u16 {
        const reflow = @import("reflow.zig");
        const cursor: ?u16 = if (!self.use_alt) self.row else if (self.saved.explicit) self.saved.row else null;
        const min_used: usize = if (cursor) |row| @as(usize, row) + 1 else 0;
        var used = self.active.len;
        while (used > min_used and reflow.isBlankRow(self.active[used - 1].cells, self.pool)) used -= 1;
        const drop: u16 = @intCast(used -| new_rows);
        return if (self.use_alt) drop else @min(drop, self.row);
    }

    /// Soft-wrap reflow of scrollback + active. Assumes self.use_alt
    /// is false. Updates self.scrollback / self.active / self.row /
    /// self.col to match the rebuilt layout.
    fn reflowMain(self: *Screen, new_cols: u16, new_rows: u16) !void {
        const reflow = @import("reflow.zig");

        // Build a single logical-line stream from scrollback, then active.
        // Capture cursor's logical position before rebuilding. Walk the
        // scrollback ring in oldest→newest order via scrollbackLine.
        var combined: std.ArrayList(Line) = .empty;
        defer combined.deinit(self.allocator);
        const sb_count = self.scrollbackCount();
        try combined.ensureTotalCapacity(self.allocator, sb_count + self.active.len);
        var sb_i: u32 = 0;
        while (sb_i < sb_count) : (sb_i += 1) {
            combined.appendAssumeCapacity(self.scrollbackLine(sb_i).*);
        }
        try combined.appendSlice(self.allocator, self.active);

        // A pending wrap belongs to the trailing edge of the margin cell,
        // not the leading edge of a possible soft-wrapped suffix. Map the
        // last cell (the continuation for a wide glyph) before advancing.
        const cursor_pos = reflow.positionInLogicals(
            combined.items,
            @as(usize, sb_count) + self.row,
            if (self.pending_wrap) self.cols -| 1 else self.col,
            self.pool,
        );
        const saved_wrap = self.saved.pending_wrap;
        const saved_pos = if (self.saved.explicit) reflow.positionInLogicals(
            combined.items,
            @as(usize, sb_count) + self.saved.row,
            self.saved.col,
            self.pool,
        ) else null;

        var logicals = try reflow.build(self.allocator, combined.items, false, self.pool);
        defer {
            for (logicals.items) |*ll| ll.cells.deinit(self.allocator);
            logicals.deinit(self.allocator);
        }
        reflow.trimKeeping(&logicals, self.allocator, self.pool, cursor_pos.idx + 1);

        var all_rows = try reflow.rechunk(self.allocator, logicals.items, new_cols);
        defer {
            for (all_rows) |*ln| ln.deinit(self.allocator);
            self.allocator.free(all_rows);
        }

        // Stamp fresh IDs on every reflowed row: the cells got
        // redistributed, so an old ID names no row any more. State that
        // holds IDs is remapped below (`shellLineIds`, images, tiles).
        var next_line_id = self.next_line_id;
        for (all_rows) |*ln| {
            ln.id = next_line_id;
            next_line_id += 1;
        }

        // Compute cursor's new (row, col) within all_rows.
        const new_pos = reflow.cursorAfterRechunk(logicals.items, all_rows, cursor_pos, self.pending_wrap, new_cols);
        // Saved positions in trailing padding follow the last real row,
        // without forcing padding into the scrollback calculation.
        const new_saved = if (saved_pos) |pos| blk: {
            if (pos.idx >= logicals.items.len) break :blk reflow.Position{
                .row = all_rows.len + (pos.idx - logicals.items.len),
                .col = @min(self.saved.col, new_cols -| 1),
            };
            break :blk reflow.cursorAfterRechunk(logicals.items, all_rows, pos, saved_wrap, new_cols);
        } else null;

        // The active screen is the bottom new_rows of all_rows, or fewer
        // from the bottom when the cursor's row would scroll out; pad
        // with blank rows if there are fewer logical rows than fit.
        const sb_rows = @min(all_rows.len -| new_rows, new_pos.row);
        const active_first = sb_rows;

        // Build the complete active replacement before transferring any
        // ownership out of the current Screen.
        const taken = all_rows.len - sb_rows;
        var new_active = try self.allocator.alloc(Line, new_rows);
        var active_initialized: usize = 0;
        errdefer {
            for (new_active[0..active_initialized]) |*ln| ln.deinit(self.allocator);
            self.allocator.free(new_active);
        }
        var i: usize = 0;
        while (i < taken and i < new_rows) : (i += 1) {
            new_active[i] = all_rows[active_first + i];
            all_rows[active_first + i].cells = &.{};
            active_initialized += 1;
        }
        // Pad if we have fewer logical rows than fit. Each new line
        // gets a fresh ID.
        while (i < new_rows) : (i += 1) {
            new_active[i] = try Line.init(self.allocator, new_cols);
            new_active[i].id = next_line_id;
            next_line_id += 1;
            active_initialized += 1;
        }

        // A fresh ring retains the same newest scrollback rows as pushing
        // every reflowed row through the capped ring one at a time.
        var new_scrollback: std.ArrayList(Line) = .empty;
        errdefer {
            for (new_scrollback.items) |*ln| ln.deinit(self.allocator);
            new_scrollback.deinit(self.allocator);
        }
        const keep_sb = @min(sb_rows, self.scrollback_capacity);
        try new_scrollback.ensureTotalCapacity(self.allocator, keep_sb);
        const first_kept = sb_rows - keep_sb;
        for (all_rows[first_kept..sb_rows]) |*ln| {
            new_scrollback.appendAssumeCapacity(ln.*);
            ln.cells = &.{};
        }

        // Map all active metadata together, including a base whose first
        // combining mark may arrive after resize. Never rescan history per mark.
        const count: usize = self.clusters.count();
        var id_storage: [SHELL_LINE_IDS]*u64 = undefined;
        const shell_ids = self.shellLineIds(&id_storage);
        const probes = try self.allocator.alloc(ReflowProbe, count + 2 + shell_ids.len);
        defer self.allocator.free(probes);
        const values = try self.allocator.alloc(std.ArrayList(u32), count);
        defer self.allocator.free(values);
        var cluster_it = self.clusters.iterator();
        for (probes[0..count], values) |*probe, *value| {
            const entry = cluster_it.next().?;
            probe.* = self.activeProbe(entry.key_ptr.*);
            value.* = entry.value_ptr.*;
        }
        var used = count;
        if (self.last_print_cp != 0) {
            probes[used] = self.activeProbe(self.last_print_key);
            used += 1;
        }
        if (self.ph_last) |last| {
            probes[used] = self.activeProbe(cellKey(last.screen_row, last.screen_col));
            used += 1;
        }
        const shell_probes = probes[used..][0..shell_ids.len];
        for (shell_probes, shell_ids) |*probe, id| probe.* = .{ .line_id = id.*, .col = 0 };
        try mapReflowProbes(self.allocator, self.pool, combined.items, logicals.items, all_rows, new_cols, probes[0 .. used + shell_ids.len]);

        // Compute all replacement metadata before the allocation-free commit.
        var replacement_row: u16 = 0;
        var replacement_col: u16 = 0;
        if (new_pos.row >= sb_rows) {
            const new_row = new_pos.row - sb_rows;
            replacement_row = if (new_row >= new_rows) new_rows - 1 else @intCast(new_row);
            replacement_col = @min(new_pos.col, new_cols - 1);
        }

        const old_active = self.active;
        var old_scrollback = self.scrollback;

        // Staged before the retained images are re-anchored in place, so
        // a failure here leaves both exactly as they were.
        var staged_tiles = try self.stageReflowedTiles(combined.items, logicals.items, all_rows, sb_rows, new_rows, new_cols);
        errdefer staged_tiles.deinit();
        try self.reanchorRetainedImages(combined.items, logicals.items, all_rows, sb_rows, new_rows, new_cols);
        self.ph_tiles.deinit();
        self.ph_tiles = staged_tiles;
        self.active = new_active;
        self.scrollback = new_scrollback;
        self.scrollback_head = 0;
        self.row = replacement_row;
        self.col = replacement_col;
        self.pending_wrap = new_pos.row >= sb_rows and new_pos.pending_wrap and (self.autowrap or self.pending_wrap);
        if (new_saved) |pos| {
            self.saved.row = @intCast(@min(pos.row -| sb_rows, new_rows -| 1));
            self.saved.col = if (pos.row < sb_rows) 0 else pos.col;
            self.saved.pending_wrap = pos.row >= sb_rows and pos.row - sb_rows < new_rows and
                pos.pending_wrap and (self.saved.autowrap or saved_wrap);
        }
        if (self.last_print_cp != 0) self.movePrintBase(probes[count].activeKey(new_active, sb_rows));
        if (self.ph_last != null) self.moveLastPlaceholder(probes[used - 1].activeKey(new_active, sb_rows));
        self.next_line_id = next_line_id;
        // An id whose line is gone stays as it is: older than every live
        // row, so a zone that lost its start still covers its rest.
        for (shell_probes, shell_ids) |probe, id| {
            if (probe.dest_row) |row| id.* = all_rows[row].id;
        }

        if (count != 0) {
            self.clusters.clearRetainingCapacity();
            for (probes[0..count], values) |probe, *value| {
                if (probe.activeKey(new_active, sb_rows)) |key| {
                    self.clusters.putAssumeCapacityNoClobber(key, value.*);
                } else value.deinit(self.allocator);
            }
        }
        for (old_active) |*ln| ln.deinit(self.allocator);
        self.allocator.free(old_active);
        for (old_scrollback.items) |*ln| ln.deinit(self.allocator);
        old_scrollback.deinit(self.allocator);
    }

    const SHELL_LINE_IDS = 3 + 2 * CMD_ZONE_CAP + PROMPT_MARK_CAP;

    /// Every line id the shell-integration state holds.
    fn shellLineIds(self: *Screen, out: *[SHELL_LINE_IDS]*u64) []*u64 {
        var list: std.ArrayList(*u64) = .initBuffer(out);
        list.appendSliceAssumeCapacity(&.{
            &self.pending_output_start_id,
            &self.last_output_start_id,
            &self.last_output_end_id,
        });
        for (self.cmd_zones[0..self.cmd_zones_len]) |*z| list.appendSliceAssumeCapacity(&.{ &z.start_id, &z.end_id });
        for (self.prompt_marks[0..self.prompt_marks_len]) |*id| list.appendAssumeCapacity(id);
        return list.items;
    }

    fn activeProbe(self: *const Screen, key: u32) ReflowProbe {
        const row = key >> 16;
        const col: u16 = @truncate(key);
        const live = row < self.rows and col < self.cols and self.active[row].cells[col].rune != 0;
        return .{ .line_id = if (live) self.active[row].id else 0, .col = col };
    }

    /// A cell position carried through `reflowMain`: (line id, column)
    /// before the rechunk, the `all_rows` index and column after it.
    const ReflowProbe = struct {
        line_id: u64,
        col: u16,
        /// Null when the line was not part of the reflow.
        dest_row: ?usize = null,
        dest_col: u16 = 0,

        fn activeKey(self: ReflowProbe, active: []const Line, sb_rows: usize) ?u32 {
            const dest = self.dest_row orelse return null;
            if (dest < sb_rows) return null;
            const row = dest - sb_rows;
            if (row >= active.len or active[row].cells[self.dest_col].rune == 0) return null;
            return cellKey(@intCast(row), self.dest_col);
        }
    };

    /// Map every probe through a rechunk. Touches nothing on the Screen,
    /// so callers can stage on its result before committing the reflow.
    fn mapReflowProbes(
        allocator: std.mem.Allocator,
        pool: *const Pool,
        combined: []const Line,
        logicals: []const @import("reflow.zig").Logical,
        all_rows: []const Line,
        new_cols: u16,
        probes: []ReflowProbe,
    ) !void {
        const reflow = @import("reflow.zig");
        if (probes.len == 0) return;
        const Source = struct { idx: usize = std.math.maxInt(usize), col: u32 = 0, len: usize = 0 };
        var anchors: std.AutoHashMapUnmanaged(u64, Source) = .empty;
        defer anchors.deinit(allocator);
        for (probes) |p| {
            if (p.line_id != 0) try anchors.put(allocator, p.line_id, .{});
        }
        if (anchors.count() == 0) return;
        var source: Source = .{ .idx = 0 };
        for (combined, 0..) |ln, row| {
            if (row > 0 and !ln.continues_above) {
                source.idx += 1;
                source.col = 0;
            }
            source.len = reflow.logicalRowLen(combined, row, pool);
            if (anchors.getPtr(ln.id)) |value| value.* = source;
            source.col += @intCast(source.len);
        }
        const Request = struct {
            probe: usize,
            source: Source,

            fn lessThan(_: void, a: @This(), b: @This()) bool {
                return a.source.idx < b.source.idx or
                    (a.source.idx == b.source.idx and a.source.col < b.source.col);
            }
        };
        const requests = try allocator.alloc(Request, probes.len);
        defer allocator.free(requests);
        for (probes, requests, 0..) |p, *request, index| {
            var pos = anchors.get(p.line_id) orelse Source{};
            pos.col += @intCast(@min(@as(usize, p.col), pos.len));
            request.* = .{ .probe = index, .source = pos };
        }
        std.mem.sort(Request, requests, {}, Request.lessThan);

        // Requests are monotonic in logical position: both row discovery and
        // cell mapping advance only once, even on a single huge wrapped line.
        var logical_idx: usize = 0;
        var start_row: usize = 0;
        var cursor = reflow.PositionCursor{};
        for (requests) |request| {
            const p = &probes[request.probe];
            const pos = request.source;
            if (pos.idx == std.math.maxInt(usize) or all_rows.len == 0) {
                p.dest_row = null;
                continue;
            }
            const dest: reflow.Position = if (pos.idx >= logicals.len)
                .{ .row = all_rows.len - 1, .col = @as(u16, @intCast(@min(new_cols - 1, pos.col))) }
            else dest: {
                while (logical_idx < pos.idx) {
                    start_row += 1;
                    while (start_row < all_rows.len and all_rows[start_row].continues_above) start_row += 1;
                    logical_idx += 1;
                    cursor = .{ .row = start_row };
                }
                break :dest cursor.seek(logicals[pos.idx].cells.items, pos.col, new_cols, all_rows.len);
            };
            p.dest_row = dest.row;
            p.dest_col = dest.col;
        }
    }

    /// The placeholder tile table re-keyed onto the reflowed rows, built
    /// off to the side. Tiles of lines outside the reflow (the alternate
    /// screen) keep their keys; tiles whose line fell out of the kept
    /// scrollback, or off the bottom, are dropped.
    fn stageReflowedTiles(
        self: *Screen,
        combined: []const Line,
        logicals: []const @import("reflow.zig").Logical,
        all_rows: []const Line,
        sb_rows: usize,
        new_rows: u16,
        new_cols: u16,
    ) !std.AutoHashMap(PlaceholderKey, PlaceholderTile) {
        var staged = std.AutoHashMap(PlaceholderKey, PlaceholderTile).init(self.allocator);
        errdefer staged.deinit();
        const n = self.ph_tiles.count();
        if (n == 0) return staged;
        const probes = try self.allocator.alloc(ReflowProbe, n);
        defer self.allocator.free(probes);
        const tiles = try self.allocator.alloc(PlaceholderTile, n);
        defer self.allocator.free(tiles);
        var it = self.ph_tiles.iterator();
        var i: usize = 0;
        while (it.next()) |entry| : (i += 1) {
            probes[i] = .{ .line_id = entry.key_ptr.line_id, .col = entry.key_ptr.col };
            tiles[i] = entry.value_ptr.*;
        }
        try mapReflowProbes(self.allocator, self.pool, combined, logicals, all_rows, new_cols, probes);
        try staged.ensureTotalCapacity(n);
        const first_kept = sb_rows - @min(sb_rows, self.scrollback_capacity);
        for (probes, tiles) |p, tile| {
            const key: PlaceholderKey = if (p.dest_row) |row| key: {
                if (row < first_kept or row >= sb_rows + new_rows) continue;
                break :key .{ .line_id = all_rows[row].id, .col = p.dest_col };
            } else .{ .line_id = p.line_id, .col = p.col };
            staged.putAssumeCapacity(key, tile);
        }
        return staged;
    }

    /// Stage mapping allocations before changing anchors, then compact dead placements in replay order.
    fn reanchorRetainedImages(
        self: *Screen,
        combined: []const Line,
        logicals: []const @import("reflow.zig").Logical,
        all_rows: []const Line,
        sb_rows: usize,
        new_rows: u16,
        new_cols: u16,
    ) !void {
        if (self.retained_images.items.len == 0) return;
        const probes = try self.allocator.alloc(ReflowProbe, self.retained_images.items.len);
        defer self.allocator.free(probes);
        for (self.retained_images.items, probes) |ri, *p| p.* = .{ .line_id = ri.ev.anchor_id, .col = ri.ev.col };
        try mapReflowProbes(self.allocator, self.pool, combined, logicals, all_rows, new_cols, probes);

        const first_kept = sb_rows - @min(sb_rows, self.scrollback_capacity);
        for (self.retained_images.items, probes) |*ri, p| {
            const dest_row = p.dest_row orelse {
                ri.ev.anchor_id = 0;
                continue;
            };
            const kept = dest_row >= first_kept and dest_row < sb_rows + new_rows;
            ri.ev.anchor_id = if (kept) all_rows[dest_row].id else 0;
            ri.ev.col = p.dest_col;
            ri.ev.row = if (kept and dest_row >= sb_rows) @intCast(dest_row - sb_rows) else 0;
        }
        var kept: usize = 0;
        for (self.retained_images.items) |ri| {
            if (ri.ev.anchor_id == 0) {
                self.retained_image_bytes -= ri.owned.len;
                self.allocator.free(ri.owned);
            } else {
                self.retained_images.items[kept] = ri;
                kept += 1;
            }
        }
        self.retained_images.items.len = kept;
    }

    /// A row's cells re-laid at `new_cols`, truncating or blank-padding.
    fn copyCells(allocator: std.mem.Allocator, src: []const Cell, new_cols: u16) ![]Cell {
        const cells = try allocator.alloc(Cell, new_cols);
        @memset(cells, .{});
        const n = @min(src.len, @as(usize, new_cols));
        @memcpy(cells[0..n], src[0..n]);
        if (n > 0 and n < src.len and cells[n - 1].flags & cell_mod.FLAG_WIDE_LEFT != 0) cells[n - 1] = .{};
        return cells;
    }

    /// A complete truncate/pad replacement for one line buffer, built off
    /// to the side.
    ///
    /// `stage` performs every allocation the swap needs and touches
    /// nothing the `Screen` owns, so it can fail freely; `commit` cannot
    /// fail. Note that is a property of `commit`, not an absence of
    /// allocation in it: the scrollback push it makes absorbs its own
    /// failure by dropping the line. Anything added to `commit` has to
    /// keep that property, or a resize that runs out of memory stops
    /// being a no-op and becomes a screen whose rows and `cols` disagree.
    const StagedBuffer = struct {
        /// The replacement buffer, `new_rows` lines at `new_cols`.
        rows: []Line,
        /// Lines shifted off the TOP by a row-count shrink, already at
        /// the new width, awaiting a scrollback push or a free.
        dropped: []Line,
        /// Index in `rows` from which lines are freshly minted padding
        /// and need an ID stamped at commit — IDs come from the Screen's
        /// counter, which staging must not advance.
        fresh_from: usize,

        /// `drop` rows leave off the top; what then still does not fit
        /// is cut off the bottom.
        fn stage(
            allocator: std.mem.Allocator,
            src: []const Line,
            drop: u16,
            new_cols: u16,
            new_rows: u16,
        ) !StagedBuffer {
            const keep = @min(src.len - drop, new_rows);

            const rows = try allocator.alloc(Line, new_rows);
            var rows_ready: usize = 0;
            errdefer {
                for (rows[0..rows_ready]) |*ln| ln.deinit(allocator);
                allocator.free(rows);
            }
            const dropped = try allocator.alloc(Line, drop);
            var dropped_ready: usize = 0;
            errdefer {
                for (dropped[0..dropped_ready]) |*ln| ln.deinit(allocator);
                allocator.free(dropped);
            }

            while (dropped_ready < drop) : (dropped_ready += 1) {
                dropped[dropped_ready] = try stageLine(allocator, src[dropped_ready], new_cols);
            }
            while (rows_ready < keep) : (rows_ready += 1) {
                rows[rows_ready] = try stageLine(allocator, src[drop + rows_ready], new_cols);
            }
            while (rows_ready < new_rows) : (rows_ready += 1) {
                rows[rows_ready] = try Line.init(allocator, new_cols);
            }
            return .{ .rows = rows, .dropped = dropped, .fresh_from = keep };
        }

        fn stageLine(allocator: std.mem.Allocator, src: Line, new_cols: u16) !Line {
            var out = src;
            out.cells = try copyCells(allocator, src.cells, new_cols);
            if (src.cells.len != new_cols) out.dirty = true;
            return out;
        }

        /// Releases the staged buffer without disturbing the Screen.
        fn abort(self: *StagedBuffer, allocator: std.mem.Allocator) void {
            for (self.rows) |*ln| ln.deinit(allocator);
            allocator.free(self.rows);
            for (self.dropped) |*ln| ln.deinit(allocator);
            allocator.free(self.dropped);
        }

        /// Installs the staged buffer into `slot`, freeing what was
        /// there. `push_to_sb` hands rows dropped off the top to
        /// scrollback, which absorbs its own allocation failure by
        /// dropping the line — every step here is infallible.
        fn commit(self: *StagedBuffer, screen: *Screen, slot: *[]Line, push_to_sb: bool) void {
            for (self.rows[self.fresh_from..]) |*ln| ln.id = screen.nextLineId();
            for (slot.*) |*ln| ln.deinit(screen.allocator);
            screen.allocator.free(slot.*);
            slot.* = self.rows;
            for (self.dropped) |*ln| {
                if (push_to_sb) {
                    screen.pushScrollback(ln.cells, ln.id, ln.continues_above);
                    ln.cells = &.{};
                } else {
                    ln.deinit(screen.allocator);
                }
            }
            screen.allocator.free(self.dropped);
        }
    };

    pub const ScrollbackPush = union(enum) {
        /// Scrollback took ownership without returning a buffer.
        retained,
        /// The caller owns this buffer after the transfer.
        caller_owned: []Cell,
    };

    /// Reserves every append needed for an allocation-free batch of scrollback transfers.
    pub fn reserveScrollbackPushes(self: *Screen, count: usize) !void {
        const cap = self.scrollback_capacity;
        const len = self.scrollback.items.len;
        if (count == 0 or cap == 0 or len >= cap) return;
        const needed = len + @min(count, cap - len);
        if (self.scrollback.capacity >= needed) return;

        // Pre-allocate the full ring on first push to avoid the
        // growth-realloc chain (~14 grows from empty to 10k). A small
        // reserve may still succeed if the full-ring request cannot.
        if (self.scrollback.capacity == 0 and needed < cap) {
            self.scrollback.ensureTotalCapacity(self.allocator, cap) catch {
                try self.scrollback.ensureTotalCapacity(self.allocator, needed);
            };
        } else {
            try self.scrollback.ensureTotalCapacity(self.allocator, needed);
        }
    }

    /// Transfers a line after reservation and returns any buffer that remains caller-owned.
    pub fn pushScrollbackTakeOld(self: *Screen, cells: []Cell, line_id: u64, continues_above: bool) ScrollbackPush {
        const cap = self.scrollback_capacity;
        if (cap == 0) return .{ .caller_owned = cells };
        if (self.scrollback.items.len < cap) {
            std.debug.assert(self.scrollback.capacity > self.scrollback.items.len);
            self.scrollback.appendAssumeCapacity(.{ .cells = cells, .id = line_id, .continues_above = continues_above });
            return .retained;
        }
        const head = self.scrollback_head;
        const old_cells = self.scrollback.items[head].cells;
        self.scrollback.items[head] = .{ .cells = cells, .id = line_id, .continues_above = continues_above };
        self.scrollback_head = (head + 1) % cap;
        return .{ .caller_owned = old_cells };
    }

    /// Push helper that frees the evicted cells. Used when the caller
    /// can't reuse the buffer (e.g. width changed during reflow).
    fn pushScrollback(self: *Screen, cells: []Cell, line_id: u64, continues_above: bool) void {
        self.reserveScrollbackPushes(1) catch {
            self.allocator.free(cells);
            return;
        };
        switch (self.pushScrollbackTakeOld(cells, line_id, continues_above)) {
            .retained => {},
            .caller_owned => |old_cells| self.allocator.free(old_cells),
        }
    }

    /// Changes the scrollback limit while retaining the newest lines in logical order.
    pub fn setScrollbackCapacity(self: *Screen, capacity: usize) !void {
        const len = self.scrollback.items.len;
        const keep = @min(len, capacity);

        if (capacity == self.scrollback_capacity and len <= capacity) return;
        if (self.scrollback_head == 0 and keep == len) {
            self.scrollback_capacity = capacity;
            return;
        }

        if (keep == 0) {
            for (self.scrollback.items) |*ln| ln.deinit(self.allocator);
            self.scrollback.clearRetainingCapacity();
            self.scrollback_head = 0;
            self.scrollback_capacity = capacity;
            self.view_offset = 0;
            if (len > 0) self.dirty = true;
            return;
        }

        var replacement: std.ArrayList(Line) = .empty;
        errdefer replacement.deinit(self.allocator);
        try replacement.ensureTotalCapacity(self.allocator, keep);

        const first_kept = len - keep;
        var i: usize = 0;
        while (i < keep) : (i += 1) {
            const old_index = (self.scrollback_head + first_kept + i) % len;
            replacement.appendAssumeCapacity(self.scrollback.items[old_index]);
        }

        i = 0;
        while (i < first_kept) : (i += 1) {
            const old_index = (self.scrollback_head + i) % len;
            self.scrollback.items[old_index].deinit(self.allocator);
        }
        self.scrollback.deinit(self.allocator);
        self.scrollback = replacement;
        self.scrollback_head = 0;
        self.scrollback_capacity = capacity;
        if (keep < len) {
            self.view_offset = @min(self.view_offset, @as(u32, @intCast(keep)));
            self.dirty = true;
        }
    }

    /// Number of scrollback lines currently held.
    pub fn scrollbackCount(self: *const Screen) u32 {
        return @intCast(self.scrollback.items.len);
    }

    /// Get a scrollback line by offset-from-top. 0 = oldest.
    pub fn scrollbackLine(self: *const Screen, idx: u32) *const Line {
        const len = self.scrollback.items.len;
        std.debug.assert(len > 0);
        std.debug.assert(idx < len);
        return &self.scrollback.items[(self.scrollback_head + idx) % len];
    }

    /// Shared cell-run emitter for the four text extractors: OSC 8
    /// link-run bracketing plus rune and combining-cluster UTF-8
    /// output. Every extractor differs only in which rows and column
    /// spans it feeds here and how it decides on newlines.
    const TextRun = struct {
        screen: *const Screen,
        allocator: std.mem.Allocator,
        out: *std.ArrayList(u8),
        /// Currently open OSC 8 link, 0 = none.
        open_link_id: links_mod.Id = 0,

        /// Emits cells [lo, hi) of display row `row`; `links` turns
        /// OSC 8 markdown emission on (extractRowRange wants plain text).
        fn emitRow(self: *TextRun, row: i32, cells: []const Cell, lo: usize, hi: usize, links: bool) !void {
            var col: usize = lo;
            while (col < hi) : (col += 1) {
                const cell = cells[col];
                // Skip wide-char continuation cells (right half of a
                // 2-column glyph). Their rune is 0 by design.
                if (cell.flags & cell_mod.FLAG_WIDE_CONT != 0) continue;

                if (links) {
                    // Run boundaries are link_id changes.
                    const cell_link_id = cell.linkId();
                    if (cell_link_id != self.open_link_id) {
                        try self.closeLink();
                        if (cell_link_id != 0) try self.out.append(self.allocator, '[');
                        self.open_link_id = cell_link_id;
                    }
                }

                const cp = cell.rune;
                if (cp == 0) {
                    try self.out.append(self.allocator, ' ');
                } else if (cp < 0x80) {
                    try self.out.append(self.allocator, @intCast(cp));
                } else {
                    var ub: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(@intCast(cp), &ub) catch continue;
                    try self.out.appendSlice(self.allocator, ub[0..n]);
                }
                // Append any extending codepoints attached to this
                // cell (combining marks, ZWJ continuations, skin-
                // tone modifiers -- stored at print time).
                if (row >= 0 and row < @as(i32, @intCast(self.screen.rows))) {
                    const cluster = self.screen.clusterAt(@intCast(row), @intCast(col));
                    for (cluster) |ext_cp| {
                        var eb: [4]u8 = undefined;
                        const en = std.unicode.utf8Encode(@intCast(ext_cp), &eb) catch continue;
                        try self.out.appendSlice(self.allocator, eb[0..en]);
                    }
                }
            }
        }

        /// Closes an open link run, using the markdown angle-bracket
        /// URI form when the URI contains the one char that would break
        /// the plain `(uri)` form.
        fn closeLink(self: *TextRun) !void {
            if (self.open_link_id == 0) return;
            const a = self.allocator;
            if (self.screen.linkUri(self.open_link_id)) |uri| {
                try self.out.append(a, ']');
                try self.out.append(a, '(');
                const need_angle = std.mem.indexOfScalar(u8, uri, ')') != null;
                if (need_angle) try self.out.append(a, '<');
                try self.out.appendSlice(a, uri);
                if (need_angle) try self.out.append(a, '>');
                try self.out.append(a, ')');
            } else {
                try self.out.append(a, ']');
            }
            self.open_link_id = 0;
        }

        /// Closes any link still open when the extraction ends.
        fn finish(self: *TextRun) !void {
            try self.closeLink();
        }
    };

    /// Trailing index after dropping blank (rune == 0) cells.
    fn trimBlankTail(cells: []const Cell, hi_in: usize) usize {
        var hi = hi_in;
        while (hi > 0 and cells[hi - 1].rune == 0) hi -= 1;
        return hi;
    }

    /// True when the row after `row` is a soft-wrap continuation, i.e.
    /// the two rows are one logical line and no newline separates them.
    pub fn nextRowContinues(self: *const Screen, row: i32) bool {
        return if (self.lineAt(row + 1)) |l| l.continues_above else false;
    }

    /// Extract selection text (UTF-8). Coordinates are *display*
    /// rows: 0..rows-1 reference active screen, negative values
    /// reference scrollback (-1 = bottom-most scrollback line).
    /// Caller frees the returned slice. OSC 8 link spans are emitted
    /// as `[linked-text](uri)` markdown so URIs survive copy/paste.
    pub fn extractSelection(self: *const Screen, allocator: std.mem.Allocator) ![]u8 {
        const sel = self.selection;
        const r = sel.rect() orelse return try allocator.alloc(u8, 0);

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        var run: TextRun = .{ .screen = self, .allocator = allocator, .out = &out };

        const is_rect = sel.mode == .rectangular;
        const rect_lo: i32 = @min(r.top_col, r.bot_col);
        const rect_hi: i32 = @max(r.top_col, r.bot_col);

        var row = r.top_row;
        while (row <= r.bot_row) : (row += 1) {
            const line_cells = self.lineCellsAt(row) orelse continue;
            const start_col: i32 = if (is_rect) rect_lo else if (row == r.top_row) r.top_col else 0;
            const end_col: i32 = if (is_rect) rect_hi else if (row == r.bot_row) r.bot_col else @intCast(line_cells.len);
            const lo: usize = @intCast(@max(@as(i32, 0), start_col));
            const hi: usize = @intCast(@max(@as(i32, 0), end_col));
            const hi_clamped = @min(hi, line_cells.len);
            if (lo >= hi_clamped) continue;

            // Trim trailing blank cells on this line span -- but not
            // in rectangular mode where each row must keep its full
            // width so columns stay aligned in the output.
            const actual_hi = if (is_rect) hi_clamped else @max(lo, trimBlankTail(line_cells, hi_clamped));

            try run.emitRow(row, line_cells, lo, actual_hi, true);

            if (row != r.bot_row) {
                // Rectangular: each row is independent. Otherwise
                // suppress the newline if the next row is a soft-wrap
                // continuation -- we want one logical line.
                if (is_rect or !self.nextRowContinues(row)) try out.append(allocator, '\n');
            }
        }
        try run.finish();
        return try out.toOwnedSlice(allocator);
    }

    /// Extract the entire visible screen as UTF-8 text. Honours
    /// `view_offset` so a scrolled-back view dumps what the user
    /// currently sees. Trailing blank cells per row are trimmed; rows
    /// that are entirely blank still emit a `\n` so paragraph shape
    /// survives. Caller frees the returned slice.
    pub fn extractScreen(self: *const Screen, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        var run: TextRun = .{ .screen = self, .allocator = allocator, .out = &out };

        const view_off: i32 = @intCast(self.clampedViewOffset());

        var r: i32 = 0;
        while (r < @as(i32, @intCast(self.rows))) : (r += 1) {
            const logical_row: i32 = r - view_off;
            if (self.lineCellsAt(logical_row)) |line_cells| {
                try run.emitRow(logical_row, line_cells, 0, trimBlankTail(line_cells, line_cells.len), true);
            }
            try out.append(allocator, '\n');
        }
        try run.finish();
        return try out.toOwnedSlice(allocator);
    }

    /// Whether a completed OSC 133 command-output zone is currently
    /// reachable (both boundary rows still in scrollback/screen and
    /// non-empty). Cheap enough for menu-popup enablement.
    pub fn lastCommandOutputAvailable(self: *const Screen) bool {
        if (self.last_output_start_id == 0 or self.last_output_end_id == 0) return false;
        const start = self.rowForLineId(self.last_output_start_id) orelse return false;
        const end = self.rowForLineId(self.last_output_end_id) orelse return false;
        return end > start;
    }

    /// Extract the output of the last completed command (OSC 133 C/D
    /// zone) as plain UTF-8 text, or null when no zone is reachable.
    /// Caller frees.
    pub fn extractLastCommandOutput(self: *const Screen, allocator: std.mem.Allocator) !?[]u8 {
        if (self.last_output_start_id == 0 or self.last_output_end_id == 0) return null;
        const start = self.rowForLineId(self.last_output_start_id) orelse return null;
        const end = self.rowForLineId(self.last_output_end_id) orelse return null;
        if (end < start) return null;
        // An empty range is a real, completed zone: the command just
        // produced no output (its exit code is still meaningful).
        if (end == start) return try allocator.dupe(u8, "");
        return try self.extractRowRange(allocator, start, end);
    }

    /// Extract display rows [start, end) as plain text (no link
    /// markup). Negative rows index scrollback. Trailing blanks are
    /// trimmed per row; soft-wrapped rows join into one logical line.
    pub fn extractRowRange(self: *const Screen, allocator: std.mem.Allocator, start: i32, end_excl: i32) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        var run: TextRun = .{ .screen = self, .allocator = allocator, .out = &out };

        var r: i32 = start;
        while (r < end_excl) : (r += 1) {
            // A continuation past the requested end still ends the range.
            const joins_next = r + 1 < end_excl and self.nextRowContinues(r);
            if (self.lineCellsAt(r)) |line_cells| {
                try run.emitRow(r, line_cells, 0, trimBlankTail(line_cells, line_cells.len), false);
            }
            if (!joins_next) try out.append(allocator, '\n');
        }
        return try out.toOwnedSlice(allocator);
    }

    /// Extract the FULL scrollback ring + active screen as UTF-8 text.
    /// Honours soft-wrap continuation: rows whose next neighbour has
    /// `continues_above` set don't get a trailing newline, so a long
    /// shell line that wrapped across multiple rows pastes as one
    /// logical line. Useful for "share my whole terminal session"
    /// flows (Ctrl+Shift+End-style copy-all). Caller frees.
    pub fn extractScrollback(self: *const Screen, allocator: std.mem.Allocator) ![]u8 {
        return self.extractScrollbackFrom(allocator, -@as(i32, @intCast(self.scrollbackCount())));
    }

    /// Id of the line under the cursor (0 when it has none).
    pub fn cursorLineId(self: *const Screen) u64 {
        const l = self.lineAt(@intCast(self.row)) orelse return 0;
        return l.id;
    }

    /// The first display row (scrollback rows negative) whose line was
    /// born at or after `id`, or `rows` when none was. Ids follow birth
    /// order, so this is where text written after a `cursorLineId`
    /// reading begins, give or take a scroll region's reshuffle. An
    /// erase keeps a line's id, so a cleared screen still reads as old.
    pub fn firstRowFromLineId(self: *const Screen, id: u64) i32 {
        const rows_i: i32 = @intCast(self.rows);
        var r: i32 = -@as(i32, @intCast(self.scrollbackCount()));
        while (r < rows_i) : (r += 1) {
            const l = self.lineAt(r) orelse continue;
            if (l.id >= id) return r;
        }
        return rows_i;
    }

    /// `extractScrollback` starting at display row `first_row`
    /// (negative = scrollback, clamped to the oldest line held).
    pub fn extractScrollbackFrom(self: *const Screen, allocator: std.mem.Allocator, first_row: i32) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        var run: TextRun = .{ .screen = self, .allocator = allocator, .out = &out };

        const sb_count: i32 = @intCast(self.scrollbackCount());
        const rows_i: i32 = @intCast(self.rows);

        var r: i32 = @max(first_row, -sb_count);
        while (r < rows_i) : (r += 1) {
            if (self.lineCellsAt(r)) |line_cells| {
                try run.emitRow(r, line_cells, 0, trimBlankTail(line_cells, line_cells.len), true);
            }
            // Suppress newline when next row is a soft-wrap continuation.
            // Missing rows follow the same convention.
            if (!self.nextRowContinues(r)) try out.append(allocator, '\n');
        }
        try run.finish();
        return try out.toOwnedSlice(allocator);
    }

    /// Returns the cells slice for a display row, including scrollback
    /// (negative rows). Returns null on out-of-range.
    pub fn lineCellsAt(self: *const Screen, row: i32) ?[]Cell {
        return if (self.lineAt(row)) |l| l.cells else null;
    }

    /// Scrollback rows the viewport can show: none on the alt screen.
    pub fn viewableScrollback(self: *const Screen) u32 {
        return if (self.use_alt) 0 else self.scrollbackCount();
    }

    /// `view_offset` clamped to `viewableScrollback`: how many scrollback
    /// rows sit above the live rows in the viewport. `view_offset` itself
    /// can exceed it, e.g. a Shift+PageUp on the alt screen.
    pub fn clampedViewOffset(self: *const Screen) u32 {
        return @min(self.view_offset, self.viewableScrollback());
    }

    /// The line the viewport shows at `row` (< rows), scrollback rows
    /// first while scrolled back: the one row-to-line mapping every
    /// pass draws through.
    pub fn visibleLine(self: *const Screen, row: u16) *const Line {
        return self.lineAt(@as(i32, row) - @as(i32, @intCast(self.clampedViewOffset()))).?;
    }

    /// `visibleLine(row)`'s cells, clamped to `cols`.
    pub fn visibleCells(self: *const Screen, row: u16) []Cell {
        const ln = self.visibleLine(row);
        return ln.cells[0..@min(ln.cells.len, @as(usize, self.cols))];
    }

    /// The monotonic id of the line at a display row (negative rows index
    /// scrollback), or null when out of range.
    pub fn lineIdAt(self: *const Screen, row: i32) ?u64 {
        return if (self.lineAt(row)) |l| l.id else null;
    }

    /// True iff the row contains a codepoint that needs fribidi
    /// reorder (RTL scripts) or HarfBuzz complex-script shaping
    /// (Indic, Thai, Khmer, Tibetan, Myanmar). Pure ASCII / Latin
    /// extended / Greek / Cyrillic / CJK / emoji / box-drawing /
    /// math symbols all return false — they render correctly in
    /// the fast cell-instance pipeline.
    pub fn rowNeedsBidiOrComplexShape(cells: []const Cell) bool {
        for (cells) |cl| {
            const cp = cl.rune;
            if (cp <= 0x7F) continue;
            if (cp >= 0x0590 and cp <= 0x08FF) return true; // Hebrew/Arabic/Syriac/Thaana/NKo/Samaritan
            if (cp >= 0xFB50 and cp <= 0xFDFF) return true; // Arabic Pres-Forms-A
            if (cp >= 0xFE70 and cp <= 0xFEFF) return true; // Arabic Pres-Forms-B
            if (cp >= 0x0900 and cp <= 0x0DFF) return true; // Indic / Sinhala
            if (cp >= 0x0E00 and cp <= 0x0EFF) return true; // Thai / Lao
            if (cp >= 0x0F00 and cp <= 0x0FFF) return true; // Tibetan
            if (cp >= 0x1000 and cp <= 0x109F) return true; // Myanmar
            if (cp >= 0xAA60 and cp <= 0xAA7F) return true; // Myanmar Extended-A
            if (cp >= 0x1780 and cp <= 0x17FF) return true; // Khmer
        }
        return false;
    }

    /// Map a visual column (what the user clicked at, in left-to-right
    /// pixel order) to a logical column (how the cells live in the
    /// row buffer). For pure-LTR rows the two are identical; bidi
    /// rows differ.
    ///
    /// `allocator` is borrowed for fribidi's transient buffers; on
    /// allocation failure the function returns the input unchanged.
    pub fn visualToLogicalCol(self: *const Screen, allocator: std.mem.Allocator, row: i32, visual_col: u16) u16 {
        const cells = self.lineCellsAt(row) orelse return visual_col;
        if (!rowNeedsBidiOrComplexShape(cells)) return visual_col;
        const bidi = @import("bidi.zig");
        const cps = allocator.alloc(u32, cells.len) catch return visual_col;
        defer allocator.free(cps);
        const lvls = allocator.alloc(u8, cells.len) catch return visual_col;
        defer allocator.free(lvls);
        const idx = allocator.alloc(usize, cells.len) catch return visual_col;
        defer allocator.free(idx);
        for (cells, 0..) |cl, i| {
            cps[i] = if (cl.rune == 0) ' ' else cl.rune;
            idx[i] = i;
        }
        _ = bidi.lineLevels(cps, lvls, .auto);
        bidi.levelsToVisualOrder(lvls, idx);
        const v: usize = visual_col;
        if (v >= idx.len) return visual_col;
        return @intCast(idx[v]);
    }

    /// Inverse of `visualToLogicalCol`. Returns the visual column at
    /// which a logical column will appear after bidi reorder.
    pub fn logicalToVisualCol(self: *const Screen, allocator: std.mem.Allocator, row: i32, logical_col: u16) u16 {
        const cells = self.lineCellsAt(row) orelse return logical_col;
        if (!rowNeedsBidiOrComplexShape(cells)) return logical_col;
        const bidi = @import("bidi.zig");
        const cps = allocator.alloc(u32, cells.len) catch return logical_col;
        defer allocator.free(cps);
        const lvls = allocator.alloc(u8, cells.len) catch return logical_col;
        defer allocator.free(lvls);
        const idx = allocator.alloc(usize, cells.len) catch return logical_col;
        defer allocator.free(idx);
        for (cells, 0..) |cl, i| {
            cps[i] = if (cl.rune == 0) ' ' else cl.rune;
            idx[i] = i;
        }
        _ = bidi.lineLevels(cps, lvls, .auto);
        bidi.levelsToVisualOrder(lvls, idx);
        for (idx, 0..) |logical, visual| if (logical == logical_col) return @intCast(visual);
        return logical_col;
    }

    pub const SearchMatch = struct {
        /// Display-row coordinate. Negative = scrollback (-1 = bottom).
        row: i32,
        col: u32,
        len: u32,
    };

    /// Publish search results, ordered oldest row first.
    pub fn setSearchHighlights(self: *Screen, matches: []SearchMatch) void {
        self.search_highlights = matches;
        self.search_scrolled = 0;
    }

    /// Bring the match rows up to date with the scrolling since.
    pub fn settleSearchRows(self: *Screen) void {
        if (self.search_scrolled == 0) return;
        for (self.search_highlights) |*m| m.row -|= self.search_scrolled;
        self.search_scrolled = 0;
    }

    /// The rows down to `bottom` moved up by `move`, the top ones into
    /// scrollback: carry along whatever points at their text.
    pub fn followIntoScrollback(self: *Screen, move: u16, bottom: u16) void {
        const history = self.scrollbackCount();
        const oldest = -@as(i32, @intCast(history));
        if (self.view_offset > 0) self.view_offset = @min(self.view_offset +| move, history);
        self.selection.scrolled(move, bottom, oldest);
        if (self.copy_cursor) |*cc| {
            if (cc.row <= bottom) cc.row = @max(cc.row - move, oldest);
            if (cc.row < 0) self.view_offset = @max(self.view_offset, @as(u32, @intCast(-cc.row)));
        }
        if (self.search_highlights.len > 0) {
            // Matches below the region stay where they are.
            var i = self.search_highlights.len;
            while (i > 0) : (i -= 1) {
                const m = &self.search_highlights[i - 1];
                if (m.row -| self.search_scrolled <= bottom) break;
                m.row += move;
            }
            self.search_scrolled +|= move;
        }
    }

    pub const HintOverlay = struct {
        /// Display row (0..rows-1).
        row: u16,
        col_start: u16,
        col_end: u16,
        /// Label text + how many of its chars were already typed.
        label: [2]u8,
        label_len: u8,
        typed: u8,
    };

    pub const CopyCursor = struct {
        /// Display-row coordinate. Negative = scrollback (-1 = bottom).
        row: i32,
        col: u16,
    };

    /// Linear scan over scrollback + active (visible) buffer for
    /// `needle`. Case-sensitive, single-line only (no wrap join).
    /// Caller frees the returned slice.
    pub fn search(self: *const Screen, allocator: std.mem.Allocator, needle: []const u8) ![]SearchMatch {
        return self.searchOpts(allocator, needle, false);
    }

    /// Regex variant — uses POSIX Extended Regular Expressions
    /// (regcomp + REG_EXTENDED). Invalid patterns return an empty
    /// match list silently; the caller surface assumes regex-search
    /// can fail without disrupting the UI. `case_insensitive` adds
    /// REG_ICASE to the compile flags.
    pub fn searchOptsRegex(
        self: *const Screen,
        allocator: std.mem.Allocator,
        pattern: []const u8,
        case_insensitive: bool,
    ) ![]SearchMatch {
        var out: std.ArrayList(SearchMatch) = .empty;
        defer out.deinit(allocator);
        if (pattern.len == 0) return try out.toOwnedSlice(allocator);

        // regcomp wants a NUL-terminated pattern.
        const pat_z = try allocator.allocSentinel(u8, pattern.len, 0);
        defer allocator.free(pat_z);
        @memcpy(pat_z, pattern);

        // glibc declares `struct re_pattern_buffer` with bitfields
        // that translate-c can't model — Zig sees regex_t as opaque,
        // so we can't stack-allocate. Heap-alloc with a generous
        // fixed buffer; on x86_64 glibc the real size is ~64 bytes.
        const cre = @import("../c.zig").c;
        const re_buf = std.c.malloc(256) orelse return error.OutOfMemory;
        defer std.c.free(re_buf);
        const re: *cre.regex_t = @ptrCast(@alignCast(re_buf));
        const ci_flag: c_int = if (case_insensitive) cre.REG_ICASE else 0;
        const flags: c_int = cre.REG_EXTENDED | ci_flag;
        if (cre.regcomp(re, pat_z.ptr, flags) != 0) {
            return try out.toOwnedSlice(allocator);
        }
        defer cre.regfree(re);

        var line_buf: std.ArrayList(u8) = .empty;
        defer line_buf.deinit(allocator);
        var col_map: std.ArrayList(u32) = .empty;
        defer col_map.deinit(allocator);
        var width_map: std.ArrayList(u8) = .empty;
        defer width_map.deinit(allocator);

        const sb_count = self.viewableScrollback();
        var i: u32 = 0;
        while (i < sb_count) : (i += 1) {
            const row: i32 = @as(i32, @intCast(i)) - @as(i32, @intCast(sb_count));
            try renderLineForSearch(allocator, self, row, &line_buf, &col_map, &width_map);
            try findRegexMatches(allocator, re, line_buf.items, col_map.items, width_map.items, row, &out);
        }
        var r: u16 = 0;
        while (r < self.rows) : (r += 1) {
            try renderLineForSearch(allocator, self, @intCast(r), &line_buf, &col_map, &width_map);
            try findRegexMatches(allocator, re, line_buf.items, col_map.items, width_map.items, @intCast(r), &out);
        }
        return try out.toOwnedSlice(allocator);
    }

    pub fn searchOpts(
        self: *const Screen,
        allocator: std.mem.Allocator,
        needle: []const u8,
        case_insensitive: bool,
    ) ![]SearchMatch {
        var out: std.ArrayList(SearchMatch) = .empty;
        defer out.deinit(allocator);
        if (needle.len == 0) return try out.toOwnedSlice(allocator);

        // Lowercase the needle once (ASCII-only fold for v1; UTF-8
        // case-folding would need the unicode case table).
        var folded_needle: []u8 = &.{};
        defer if (folded_needle.len > 0) allocator.free(folded_needle);
        const search_needle: []const u8 = if (case_insensitive) blk: {
            const lc = try allocator.alloc(u8, needle.len);
            for (needle, 0..) |b, i| lc[i] = std.ascii.toLower(b);
            folded_needle = lc;
            break :blk lc;
        } else needle;

        var line_buf: std.ArrayList(u8) = .empty;
        defer line_buf.deinit(allocator);
        var col_map: std.ArrayList(u32) = .empty;
        defer col_map.deinit(allocator);
        // Parallel array: width of the cell at col_map[i] (1 or 2).
        // Used to compute visual end column on matches whose last cell
        // is wide (CJK / emoji).
        var width_map: std.ArrayList(u8) = .empty;
        defer width_map.deinit(allocator);

        // Scrollback: rows -1, -2, … walked from oldest (-sb_count) up.
        const sb_count = self.viewableScrollback();
        var i: u32 = 0;
        while (i < sb_count) : (i += 1) {
            const row: i32 = @as(i32, @intCast(i)) - @as(i32, @intCast(sb_count));
            try renderLineForSearch(allocator, self, row, &line_buf, &col_map, &width_map);
            try findMatches(allocator, line_buf.items, col_map.items, width_map.items, search_needle, row, &out, case_insensitive);
        }
        // Active screen.
        var r: u16 = 0;
        while (r < self.rows) : (r += 1) {
            try renderLineForSearch(allocator, self, @intCast(r), &line_buf, &col_map, &width_map);
            try findMatches(allocator, line_buf.items, col_map.items, width_map.items, search_needle, @intCast(r), &out, case_insensitive);
        }
        return try out.toOwnedSlice(allocator);
    }

    /// Returns a *const Line at a display row, or null on OOB.
    pub fn lineAt(self: *const Screen, row: i32) ?*const Line {
        if (row >= 0 and row < @as(i32, @intCast(self.rows))) {
            const buf_const = if (self.use_alt) self.alt.? else self.active;
            return &buf_const[@intCast(row)];
        }
        if (row < 0) {
            const idx_from_end: u32 = @intCast(-row - 1);
            const sb_count = self.scrollbackCount();
            if (idx_from_end >= sb_count) return null;
            // Ring-aware: scrollbackLine(0) = oldest, sb_count-1 = newest.
            return self.scrollbackLine(sb_count - 1 - idx_from_end);
        }
        return null;
    }

    pub fn buf(self: *Screen) []Line {
        return if (self.use_alt) self.alt.? else self.active;
    }

    pub fn line(self: *Screen, r: u16) *Line {
        return &self.buf()[r];
    }

    pub fn cellAt(self: *Screen, r: u16, c: u16) *Cell {
        return &self.line(r).cells[c];
    }

    // ── Apply parser events ──────────────────────────────────────

    pub fn apply(self: *Screen, ev: Event) void {
        self.dirty = true;
        // A pending Unicode placeholder is complete once anything other
        // than more printable text arrives (cursor move, newline, CSI,
        // …). Print events finalize it themselves as the next base char
        // lands, so leave those alone.
        switch (ev) {
            .print, .print_byte, .print_run => {},
            else => if (self.ph_pending != null) self.flushPlaceholder(),
        }
        switch (ev) {
            .print => |cp| self.printCp(cp),
            .print_byte => |b| self.printByte(b),
            .print_run => |run| {
                // Single SIMD scan for ascii-ness, dispatched to the
                // tightest tier the screen state supports:
                //   Tier 1 — fastAsciiSlice path (full run, cell-array
                //            direct write; preconditions cleanest).
                //   Tier 2 — ASCII run but state forbids Tier 1 (e.g.
                //            insert_mode, pending_wrap, charset != ascii)
                //            → printCp per byte.
                //   Tier 2.5 — mixed UTF-8 with lookahead decoding.
                const slice = run.bytes[0..run.len];
                const decoder_idle = self.decoder.expected == 0;
                const ascii_run = decoder_idle and runIsAscii(slice);
                if (ascii_run and self.fastAsciiEligible()) {
                    self.fastAsciiSlice(slice);
                } else if (ascii_run) {
                    // Tier 2: skip UTF-8 decoder; per-byte printCp.
                    var i: usize = 0;
                    while (i < run.len) : (i += 1) self.printCp(run.bytes[i]);
                } else {
                    // Tier 2.5: mixed run. Lookahead-based UTF-8
                    // decoding instead of per-byte Decoder.feed:
                    //   - ASCII bytes via printCp (direct, no decoder).
                    //   - Multi-byte: classify leading byte, read all
                    //     continuation bytes in one shot, decode + print.
                    //   - Falls back to Decoder.feed only when the run
                    //     ends mid-codepoint (decoder retains state for
                    //     the next run).
                    var i: usize = 0;
                    while (i < run.len) {
                        const b0 = run.bytes[i];
                        if (self.decoder.expected == 0) {
                            if (b0 < 0x80) {
                                // ASCII subrange. print_run only carries
                                // bytes the parser already classified as
                                // printable (>=0x20 && !=0x7F), so we
                                // can skip the runIsAscii double-check.
                                const start = i;
                                while (i < run.len and run.bytes[i] < 0x80) : (i += 1) {}
                                if (self.fastAsciiEligible()) {
                                    self.fastAsciiSlice(run.bytes[start..i]);
                                } else {
                                    for (run.bytes[start..i]) |b| self.printCp(b);
                                }
                                continue;
                            }
                            const cp_len: usize = if ((b0 & 0xE0) == 0xC0) 2 else if ((b0 & 0xF0) == 0xE0) 3 else if ((b0 & 0xF8) == 0xF0) 4 else 0;
                            if (cp_len == 0) {
                                // Invalid leading byte — drop.
                                i += 1;
                                continue;
                            }
                            if (i + cp_len <= run.len) {
                                // All bytes present — validate and
                                // decode in one shot, no decoder state.
                                if (decodeUtf8Lookahead(run.bytes[i .. i + cp_len], cp_len)) |c| {
                                    self.printCp(c);
                                    i += cp_len;
                                } else {
                                    // Malformed continuation: resync on
                                    // the NEXT byte (Unicode's maximal
                                    // subpart rule), never past the whole
                                    // would-be sequence. `Decoder.feed`
                                    // resets and re-feeds the offending
                                    // byte as a leading one, and this path
                                    // has to agree with it: skipping
                                    // `cp_len` here made latin-1 bytes
                                    // ("\xE9abc") eat the two bytes after
                                    // them, so the same input rendered
                                    // differently depending on where the
                                    // 64-byte run boundary happened to
                                    // fall.
                                    i += 1;
                                }
                            } else {
                                // Incomplete at run end — let the
                                // stateful decoder hold the partial
                                // bytes for the next run.
                                while (i < run.len) : (i += 1) self.printByte(run.bytes[i]);
                                break;
                            }
                        } else {
                            // Decoder is mid-codepoint from a previous
                            // run — feed continuation bytes until done.
                            self.printByte(b0);
                            i += 1;
                        }
                    }
                }
            },
            .execute => |b| self.execute(b),
            .csi => |c_csi| self.csi(c_csi),
            .esc_final => |ef| self.escFinal(ef),
            .osc => |osc| self.onOsc(osc.bytes),
            .apc => |apc| self.onApc(apc.bytes),
            .dcs => |d| self.onDcs(d),
            .child_eof => |status| self.onChildEof(status),
            .parse_error => |pe| onParseError(pe),
        }
    }

    /// Log a control string the parser refused (over the size cap or failed to allocate) to stderr.
    fn onParseError(pe: Event.ParseError) void {
        const what = switch (pe.kind) {
            .dcs_truncated => "DCS",
            .osc_truncated => "OSC",
            .apc_truncated => "APC",
        };
        std.debug.print("sketerm: {s} payload rejected (size limit or allocation failure)\n", .{what});
    }

    /// Reply current fg/bg/cursor color in xterm `rgb:RRRR/GGGG/BBBB` form.
    fn respondColor(self: *Screen, osc_num: u32) void {
        const rgba = switch (osc_num) {
            10 => self.default_fg,
            11 => self.default_bg,
            12 => if (self.cursor_color[3] > 0) self.cursor_color else self.default_fg,
            else => return,
        };
        const r16: u16 = @intFromFloat(@round(rgba[0] * 65535.0));
        const g16: u16 = @intFromFloat(@round(rgba[1] * 65535.0));
        const b16: u16 = @intFromFloat(@round(rgba[2] * 65535.0));
        var resp_buf: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&resp_buf, "\x1b]{d};rgb:{x:0>4}/{x:0>4}/{x:0>4}\x1b\\", .{
            osc_num, r16, g16, b16,
        }) catch return;
        self.respond(s);
    }

    /// Parse an xterm color spec: `rgb:RRRR/GGGG/BBBB` (or 2-hex
    /// per-component form) or `#RRGGBB`. Returns null on bad input.
    fn parseColor(s: []const u8) ?[4]f32 {
        if (std.mem.startsWith(u8, s, "rgb:")) {
            const rest = s[4..];
            var it = std.mem.splitScalar(u8, rest, '/');
            const r = it.next() orelse return null;
            const g = it.next() orelse return null;
            const b = it.next() orelse return null;
            return .{
                hexToFloat(r),
                hexToFloat(g),
                hexToFloat(b),
                1.0,
            };
        }
        if (s.len >= 7 and s[0] == '#') {
            const r = std.fmt.parseInt(u8, s[1..3], 16) catch return null;
            const g = std.fmt.parseInt(u8, s[3..5], 16) catch return null;
            const b = std.fmt.parseInt(u8, s[5..7], 16) catch return null;
            return .{
                @as(f32, @floatFromInt(r)) / 255.0,
                @as(f32, @floatFromInt(g)) / 255.0,
                @as(f32, @floatFromInt(b)) / 255.0,
                1.0,
            };
        }
        return null;
    }

    /// Convert a 1..4-hex component string into a 0..1 float.
    fn hexToFloat(s: []const u8) f32 {
        if (s.len == 0 or s.len > 4) return 0;
        const v = std.fmt.parseInt(u32, s, 16) catch return 0;
        const max: u32 = (@as(u32, 1) << @intCast(s.len * 4)) - 1;
        return @as(f32, @floatFromInt(v)) / @as(f32, @floatFromInt(max));
    }

    /// OSC 4 — palette query/set. `OSC 4 ; n ; ?` queries; any
    /// other payload after the index is parsed as a color spec.
    /// Parse a ConEmu progress payload: the part after `OSC 9 ;`.
    /// Accepts `4`, `4;st` and `4;st;pr` with digit-only fields and
    /// st 0-4; pr clamps to 100. Anything else returns null so the
    /// caller can fall back to the notification meaning of OSC 9.
    pub fn parseProgress(rest: []const u8) ?struct { state: u8, percent: u8 } {
        if (rest.len == 0 or rest[0] != '4') return null;
        if (rest.len == 1) return .{ .state = 0, .percent = 0 };
        if (rest[1] != ';') return null;
        var it = std.mem.splitScalar(u8, rest[2..], ';');
        const state = std.fmt.parseInt(u8, it.next() orelse return null, 10) catch return null;
        if (state > 4) return null;
        const percent: u8 = if (it.next()) |p|
            @intCast(@min(std.fmt.parseInt(u32, p, 10) catch return null, 100))
        else
            0;
        if (it.next() != null) return null;
        return .{ .state = state, .percent = percent };
    }

    /// Ceiling on the `;`-separated items one OSC 4 / OSC 21 payload may
    /// act on. The OSC body is bounded only by the parser's 16 MiB
    /// `osc_max`, and every `?` item answers, so an unbounded loop is a
    /// ~7x write amplification into the daemon's poll loop. A client can
    /// address the 256 palette slots plus the handful of named colours
    /// and has nothing left to say, so anything past this is redundant.
    const OSC_COLOR_MAX_ITEMS: usize = 264;

    fn handleOsc4(self: *Screen, rest: []const u8) void {
        // xterm form allows MULTIPLE `idx;spec` pairs in one OSC 4
        // (pywal & friends set all 16 ANSI colors in one sequence).
        var pairs: usize = 0;
        var it = std.mem.splitScalar(u8, rest, ';');
        while (it.next()) |idx_str| {
            const data = it.next() orelse return;
            if (pairs >= OSC_COLOR_MAX_ITEMS) return;
            pairs += 1;
            const idx = std.fmt.parseInt(u8, idx_str, 10) catch return;
            if (data.len == 1 and data[0] == '?') {
                const rgb = self.palette[idx];
                var resp_buf: [64]u8 = undefined;
                const s = std.fmt.bufPrint(&resp_buf, "\x1b]4;{d};rgb:{x:0>2}{x:0>2}/{x:0>2}{x:0>2}/{x:0>2}{x:0>2}\x1b\\", .{
                    idx, rgb[0], rgb[0], rgb[1], rgb[1], rgb[2], rgb[2],
                }) catch return;
                self.respond(s);
                continue;
            }
            // Set form.
            if (Screen.parseColor(data)) |rgba| {
                self.palette[idx] = .{
                    @intFromFloat(@round(rgba[0] * 255.0)),
                    @intFromFloat(@round(rgba[1] * 255.0)),
                    @intFromFloat(@round(rgba[2] * 255.0)),
                };
                self.dirty = true;
            }
        }
    }

    fn clearNotifyAccum(self: *Screen) void {
        self.notify_title.clearRetainingCapacity();
        self.notify_body.clearRetainingCapacity();
        self.notify_buttons.clearRetainingCapacity();
        self.notify_icon_data.clearRetainingCapacity();
        self.notify_icon_name.clearRetainingCapacity();
        self.notify_urgency = null;
        self.notify_report = false;
        self.notify_focus = true;
        self.notify_occasion = .always;
        self.notify_id_len = 0;
    }

    /// OSC 99 — kitty desktop-notification protocol.
    /// `metadata ; payload`, metadata COLON-separated k=v. Supported:
    /// `i` id, `d` done, `e=1` base64, `p` title/body/buttons/icon/
    /// close/?, `a` report/focus (− negates), `o` occasion, `u`
    /// urgency, `n` themed-icon name (base64). Not supported (and
    /// omitted from the `p=?` capability reply): `c` close events and
    /// `p=alive` — GNotification gives no closure feedback. `s`
    /// sounds and `w` timeouts likewise.
    fn handleOsc99(self: *Screen, rest: []const u8) void {
        const MAX_TITLE = 512;
        const MAX_BODY = 4096;
        const MAX_BUTTONS = 2048;
        const MAX_ICON = 256 * 1024;
        const Kind = enum { title, body, buttons, icon, close, query, unsupported };

        const semi = std.mem.indexOfScalar(u8, rest, ';');
        const meta = if (semi) |s| rest[0..s] else rest;
        const payload_raw = if (semi) |s| rest[s + 1 ..] else "";

        var id: []const u8 = "0";
        var done = true;
        var kind: Kind = .title;
        var is_b64 = false;
        var urgency: ?u8 = null;
        var report: ?bool = null;
        var focus: ?bool = null;
        var occasion: ?NotificationEvent.Occasion = null;
        var icon_name_b64: []const u8 = "";
        var it = std.mem.splitScalar(u8, meta, ':');
        while (it.next()) |kv| {
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            const k = kv[0..eq];
            const v = kv[eq + 1 ..];
            if (std.mem.eql(u8, k, "i")) {
                id = v;
            } else if (std.mem.eql(u8, k, "d")) {
                done = !std.mem.eql(u8, v, "0");
            } else if (std.mem.eql(u8, k, "p")) {
                kind = blk: {
                    if (std.mem.eql(u8, v, "title")) break :blk .title;
                    if (std.mem.eql(u8, v, "body")) break :blk .body;
                    if (std.mem.eql(u8, v, "buttons")) break :blk .buttons;
                    if (std.mem.eql(u8, v, "icon")) break :blk .icon;
                    if (std.mem.eql(u8, v, "close")) break :blk .close;
                    if (std.mem.eql(u8, v, "?")) break :blk .query;
                    break :blk .unsupported; // alive, future kinds
                };
            } else if (std.mem.eql(u8, k, "e")) {
                is_b64 = std.mem.eql(u8, v, "1");
            } else if (std.mem.eql(u8, k, "u")) {
                const u = std.fmt.parseInt(u8, v, 10) catch continue;
                if (u <= 2) urgency = u;
            } else if (std.mem.eql(u8, k, "a")) {
                var ait = std.mem.splitScalar(u8, v, ',');
                while (ait.next()) |act| {
                    if (std.mem.eql(u8, act, "report")) report = true;
                    if (std.mem.eql(u8, act, "-report")) report = false;
                    if (std.mem.eql(u8, act, "focus")) focus = true;
                    if (std.mem.eql(u8, act, "-focus")) focus = false;
                }
            } else if (std.mem.eql(u8, k, "o")) {
                occasion = std.meta.stringToEnum(NotificationEvent.Occasion, v);
            } else if (std.mem.eql(u8, k, "n")) {
                if (icon_name_b64.len == 0) icon_name_b64 = v;
            }
            // Unknown keys (g, c, s, t, w, f, …): ignore, per spec.
        }

        var id_buf: [64]u8 = undefined;
        const safe_id = sanitizeNotifyId(id, &id_buf);

        if (kind == .query) {
            // Capability reply — advertise only what we honour.
            var resp_buf: [192]u8 = undefined;
            const out = std.fmt.bufPrint(
                &resp_buf,
                "\x1b]99;i={s}:p=?;a=report,focus:o=always,unfocused,invisible:p=title,body,buttons,icon,close:u=0,1,2\x1b\\",
                .{safe_id},
            ) catch return;
            self.respond(out);
            return;
        }
        if (kind == .close) {
            if (self.sink.on_notification) |f| f(self.sink.ctx, .{ .id = safe_id, .close = true });
            return;
        }
        if (kind == .unsupported) return;

        // New identifier discards any unfinished accumulation.
        const cur_id = self.notify_id[0..self.notify_id_len];
        if (!std.mem.eql(u8, cur_id, id)) {
            self.clearNotifyAccum();
            const n: u8 = @intCast(@min(id.len, self.notify_id.len));
            @memcpy(self.notify_id[0..n], id[0..n]);
            self.notify_id_len = n;
        }

        // Metadata flags persist across the chunks of one id.
        if (urgency) |u| self.notify_urgency = u;
        if (report) |r| self.notify_report = r;
        if (focus) |fo| self.notify_focus = fo;
        if (occasion) |o| self.notify_occasion = o;
        if (icon_name_b64.len > 0 and self.notify_icon_name.items.len == 0) {
            var name_buf: [128]u8 = undefined;
            const decoder = std.base64.standard.Decoder;
            const n_len = decoder.calcSizeForSlice(icon_name_b64) catch 0;
            if (n_len > 0 and n_len <= name_buf.len) {
                if (decoder.decode(name_buf[0..n_len], icon_name_b64)) {
                    self.notify_icon_name.appendSlice(self.allocator, name_buf[0..n_len]) catch {};
                } else |_| {}
            }
        }

        // Decode payload (base64 or raw) and append to its part.
        var decode_buf: [4096]u8 = undefined;
        var payload: []const u8 = payload_raw;
        if (is_b64) {
            payload = "";
            const decoder = std.base64.standard.Decoder;
            const out_len = decoder.calcSizeForSlice(payload_raw) catch 0;
            if (out_len > 0 and out_len <= decode_buf.len) {
                if (decoder.decode(decode_buf[0..out_len], payload_raw)) {
                    payload = decode_buf[0..out_len];
                } else |_| {}
            }
        }
        const dst = switch (kind) {
            .title => &self.notify_title,
            .body => &self.notify_body,
            .buttons => &self.notify_buttons,
            .icon => &self.notify_icon_data,
            else => unreachable,
        };
        const cap: usize = switch (kind) {
            .title => MAX_TITLE,
            .body => MAX_BODY,
            .buttons => MAX_BUTTONS,
            .icon => MAX_ICON,
            else => unreachable,
        };
        const room = cap -| dst.items.len;
        const part = if (kind == .icon) payload[0..@min(payload.len, room)] else strz.clipUtf8(payload, room);
        dst.appendSlice(self.allocator, part) catch {};

        if (!done) return;
        const title: []const u8 = if (self.notify_title.items.len > 0)
            self.notify_title.items
        else
            "sketerm";
        if (self.sink.on_notification) |f| f(self.sink.ctx, .{
            .id = safe_id,
            .title = title,
            .body = self.notify_body.items,
            .icon_name = self.notify_icon_name.items,
            .icon_data = self.notify_icon_data.items,
            .buttons_raw = self.notify_buttons.items,
            .urgency = self.notify_urgency,
            .want_report = self.notify_report,
            .want_focus = self.notify_focus,
            .occasion = self.notify_occasion,
        });
        self.clearNotifyAccum();
    }

    /// The target of the link a cell names (`Cell.linkId`).
    pub fn linkUri(self: *const Screen, link_id: links_mod.Id) ?[]const u8 {
        return self.links.get(link_id);
    }

    /// Auto-URL detector lookup at a visible (row, col). Considers
    /// scrollback if `view_offset > 0`. Returns the URL text owned
    /// by the caller via the provided allocator. null = no URL.
    pub fn urlAtVisible(self: *Screen, allocator: std.mem.Allocator, vrow: i32, vcol: i32) !?[]u8 {
        if (vrow < 0 or vrow >= @as(i32, @intCast(self.rows))) return null;
        if (vcol < 0 or vcol >= @as(i32, @intCast(self.cols))) return null;

        const url_scan = @import("url_scan.zig");
        const cells = self.lineCellsAt(vrow) orelse return null;
        var matches: [16]url_scan.Match = undefined;
        const n = url_scan.scanRow(cells, &matches);
        if (n == 0) return null;
        const col_u: u16 = @intCast(vcol);
        for (matches[0..n]) |m| {
            if (col_u >= m.col_start and col_u < m.col_end) {
                // Extract ASCII URL text. URLs are ASCII-only (RFC),
                // so a flat copy of `cell.rune` low byte works.
                var url_buf = try allocator.alloc(u8, m.col_end - m.col_start);
                errdefer allocator.free(url_buf);
                for (m.col_start..m.col_end, 0..) |src, dst| {
                    url_buf[dst] = @intCast(cells[src].rune & 0xFF);
                }
                return url_buf;
            }
        }
        return null;
    }

    /// OSC 1337 — iTerm2 multi-purpose protocol. Two formats:
    ///   File=<attrs>:<base64>  → inline image (existing path)
    ///   <Key>=<Value>          → directive (CursorShape, ClearScrollback,
    ///                            RequestAttention, SetMark,
    ///                            CopyToClipboard, ...)
    ///   <Key>                  → bare directive (ClearScrollback,
    ///                            StealFocus)
    fn handleOsc1337(self: *Screen, rest: []const u8) void {
        // File=...:<b64> still goes to the inline-image decoder.
        if (rest.len >= 5 and std.mem.eql(u8, rest[0..5], "File=")) {
            const iterm = @import("../parser/iterm_image.zig");
            const decoded = iterm.decodePayload(self.allocator, rest) catch return;
            defer self.allocator.free(decoded.rgba);
            if (decoded.format != .png or decoded.rgba.len == 0) return;
            // `inline=0` (the protocol's default) means "transfer this
            // file, don't show it". We have no download side, so those
            // are dropped rather than drawn where the app expects
            // nothing.
            if (!decoded.inline_display) return;
            // The requested box is in cells, pixels, percent or auto;
            // resolve it against this pane's real metrics. Zero cell
            // pixels means Pane.onResize hasn't reported yet — use the
            // CSI 14t fallback, same as ReportCellSize.
            const cw: u32 = if (self.cell_pixel_w > 0) self.cell_pixel_w else 8;
            const ch: u32 = if (self.cell_pixel_h > 0) self.cell_pixel_h else 16;
            const cells = iterm.resolveCells(decoded, cw, ch, self.cols, self.rows);
            self.emitImage(.{
                .width = decoded.width,
                .height = decoded.height,
                .rgba = decoded.rgba,
                .row = self.row,
                .col = self.col,
                .placement_id = 0,
                .z_index = 0,
                .cells_wide = cells[0],
                .cells_high = cells[1],
            });
            return;
        }

        // Directive: split at first '='. If no '=', treat the whole
        // payload as a bare key.
        const eq = std.mem.indexOfScalar(u8, rest, '=');
        const key = if (eq) |e| rest[0..e] else rest;
        const val = if (eq) |e| rest[e + 1 ..] else "";

        if (std.mem.eql(u8, key, "CursorShape")) {
            // 0=block, 1=vertical bar, 2=underline. Map to the
            // closest DECSCUSR variant (steady, not blinking).
            const n = std.fmt.parseInt(u8, val, 10) catch return;
            self.cursor_shape = switch (n) {
                0 => .block_steady,
                1 => .bar_steady,
                2 => .underline_steady,
                else => self.cursor_shape,
            };
            self.dirty = true;
            return;
        }
        if (std.mem.eql(u8, key, "ClearScrollback")) {
            self.clearAndScrollback();
            return;
        }
        if (std.mem.eql(u8, key, "SetMark")) {
            self.recordPromptMark();
            return;
        }
        if (std.mem.eql(u8, key, "RequestAttention")) {
            // Values: yes / fireworks / once / no. We surface as a
            // notification so the WM/desktop applies its needs-attention
            // hint via AdwTabPage / GtkApplication user-attention.
            if (self.sink.on_notification) |f| f(self.sink.ctx, .{ .title = "sketerm", .body = "attention" });
            return;
        }
        if (std.mem.eql(u8, key, "StealFocus")) {
            // Untrusted apps shouldn't steal focus. Drop silently.
            return;
        }
        if (std.mem.eql(u8, key, "CopyToClipboard")) {
            // Empty value = begin capture; non-empty = legacy
            // single-payload form. iTerm2 also pairs this with
            // EndCopy. We treat the inline form as immediate copy.
            if (val.len > 0 and self.sink.on_clipboard_set != null) {
                if (self.sink.on_clipboard_set) |f| f(self.sink.ctx, val);
            }
            return;
        }
        if (std.mem.eql(u8, key, "EndCopy")) {
            // No-op: we don't accumulate streamed copy content.
            return;
        }
        if (std.mem.eql(u8, key, "ReportCellSize")) {
            // Reply `1337 ; ReportCellSize=<height>;<width>;<scale>`.
            // Pixel dims come from Pane.onResize; 0 falls back to the
            // CSI 14t defaults (8x16). Scale is always 1.0 — we report
            // device pixels, not points.
            const cw: u32 = if (self.cell_pixel_w > 0) self.cell_pixel_w else 8;
            const ch: u32 = if (self.cell_pixel_h > 0) self.cell_pixel_h else 16;
            var resp_buf: [64]u8 = undefined;
            const s = std.fmt.bufPrint(&resp_buf, "\x1b]1337;ReportCellSize={d};{d};1.0\x1b\\", .{ ch, cw }) catch return;
            self.respond(s);
            return;
        }
        if (std.mem.eql(u8, key, "SetUserVar")) {
            // `SetUserVar=<name>=<base64-value>`. Empty value clears.
            const veq = std.mem.indexOfScalar(u8, val, '=') orelse return;
            const name = val[0..veq];
            const b64 = val[veq + 1 ..];
            if (name.len == 0) return;
            if (b64.len == 0) {
                self.setUserVar(name, "");
                return;
            }
            const decoder = std.base64.standard.Decoder;
            const out_len = decoder.calcSizeForSlice(b64) catch return;
            if (out_len > 4096) return; // sanity cap per value
            var dec_buf: [4096]u8 = undefined;
            decoder.decode(dec_buf[0..out_len], b64) catch return;
            self.setUserVar(name, dec_buf[0..out_len]);
            return;
        }
        if (std.mem.eql(u8, key, "SetColors")) {
            // `SetColors=<name>=<spec>[ , <name>=<spec> ...]`. Maps the
            // iTerm names we render onto our color state.
            var it = std.mem.splitScalar(u8, val, ',');
            while (it.next()) |pair| {
                const peq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
                self.applyNamedColor(pair[0..peq], pair[peq + 1 ..]);
            }
            self.dirty = true;
            return;
        }
        if (std.mem.eql(u8, key, "SetProfile")) {
            // Request the GUI switch this pane's profile. Untrusted, so
            // the sink decides whether to honor it (unknown name = Default).
            if (self.sink.on_set_profile) |f| f(self.sink.ctx, val);
            return;
        }
        // Unknown key — silently drop (SetBadgeFormat, etc.).
    }

    /// OSC 133 / 633 `C` — mark where the running command's output
    /// begins. No-op on the alt screen. Mid-line C (cursor not at
    /// column 0) means the command-echo line is still current — defer
    /// the capture to the next linefeed so the zone holds only output.
    fn cmdOutputStart(self: *Screen) void {
        if (self.use_alt or self.row >= self.rows) return;
        if (self.col == 0) {
            self.pending_output_start_id = self.active[self.row].id;
            self.pending_output_awaits_nl = false;
        } else {
            self.pending_output_start_id = 0;
            self.pending_output_awaits_nl = true;
        }
        if (self.sink.on_cmd_start) |f| f(self.sink.ctx);
    }

    /// OSC 133 / 633 `D` — close the command-output zone opened by
    /// `cmdOutputStart`. `exit_str` is the optional exit-code field
    /// (empty = unknown → 0).
    fn cmdOutputEnd(self: *Screen, exit_str: []const u8) void {
        if (self.use_alt or self.row >= self.rows) {
            // A dead TUI can leave the alt screen active while the
            // shell prints its next prompt (and this D) into it. No
            // zone to record there, but with an open C the completion
            // signal must still fire or command-mode waiters and the
            // busy check wedge until the whole shell exits.
            if (self.pending_output_start_id != 0 or self.pending_output_awaits_nl) {
                self.pending_output_start_id = 0;
                self.pending_output_awaits_nl = false;
                self.last_cmd_exit = if (exit_str.len > 0) (std.fmt.parseInt(i32, exit_str, 10) catch 0) else 0;
                self.cmd_completion_seq +%= 1;
                if (self.sink.on_cmd_end) |f| f(self.sink.ctx, self.last_cmd_exit);
            }
            return;
        }
        // C deferred to a newline that never came (command printed
        // nothing, D reached first): an empty zone at the current row
        // still carries the exit code.
        if (self.pending_output_awaits_nl) {
            self.pending_output_awaits_nl = false;
            self.pending_output_start_id = self.active[self.row].id;
        }
        const start_id = self.pending_output_start_id;
        if (start_id == 0) return;
        self.pending_output_start_id = 0;
        self.last_output_start_id = start_id;
        self.last_output_end_id = self.active[self.row].id;
        self.last_cmd_exit = if (exit_str.len > 0) (std.fmt.parseInt(i32, exit_str, 10) catch 0) else 0;
        self.cmd_completion_seq +%= 1;
        self.recordCmdZone(start_id, self.last_output_end_id, self.last_cmd_exit);
        if (self.sink.on_cmd_end) |f| f(self.sink.ctx, self.last_cmd_exit);
    }

    /// VS Code shell integration (`OSC 633`). A superset of OSC 133:
    /// the A/B/C/D prompt marks behave identically, plus `E` (command
    /// line text) and `P;key=value` properties (notably `Cwd`).
    fn handleOsc633(self: *Screen, rest: []const u8) void {
        if (rest.len == 0) return;
        switch (rest[0]) {
            'A' => self.recordPromptMark(),
            'C' => self.cmdOutputStart(),
            'D' => self.cmdOutputEnd(if (rest.len > 2 and rest[1] == ';') rest[2..] else ""),
            // `E ; <command-line> [; <nonce>]` — informational; we have
            // no command-history surface yet, so accept and drop.
            'E' => {},
            // `P ; key=value [; key=value …]` — properties. Only Cwd is
            // actionable today.
            'P' => {
                if (rest.len < 2 or rest[1] != ';') return;
                var it = std.mem.splitScalar(u8, rest[2..], ';');
                while (it.next()) |prop| {
                    const eq = std.mem.indexOfScalar(u8, prop, '=') orelse continue;
                    if (std.mem.eql(u8, prop[0..eq], "Cwd")) {
                        if (self.sink.on_cwd) |f| f(self.sink.ctx, prop[eq + 1 ..]);
                    }
                }
            },
            else => {},
        }
    }

    /// Set / overwrite / clear an iTerm2 user variable. Empty value
    /// removes the entry. Caps the store at USER_VAR_CAP names.
    fn setUserVar(self: *Screen, name: []const u8, value: []const u8) void {
        for (self.user_vars.items, 0..) |uv, i| {
            if (!std.mem.eql(u8, uv.name, name)) continue;
            if (value.len == 0) {
                self.allocator.free(uv.name);
                self.allocator.free(uv.value);
                _ = self.user_vars.swapRemove(i);
                return;
            }
            const newval = self.allocator.dupe(u8, value) catch return;
            self.allocator.free(self.user_vars.items[i].value);
            self.user_vars.items[i].value = newval;
            return;
        }
        if (value.len == 0 or self.user_vars.items.len >= USER_VAR_CAP) return;
        const n = self.allocator.dupe(u8, name) catch return;
        const v = self.allocator.dupe(u8, value) catch {
            self.allocator.free(n);
            return;
        };
        self.user_vars.append(self.allocator, .{ .name = n, .value = v }) catch {
            self.allocator.free(n);
            self.allocator.free(v);
        };
    }

    /// Look up a user variable's value (borrowed). Null if unset.
    pub fn userVar(self: *const Screen, name: []const u8) ?[]const u8 {
        for (self.user_vars.items) |uv| {
            if (std.mem.eql(u8, uv.name, name)) return uv.value;
        }
        return null;
    }

    /// Reply to an OSC 17 / 19 selection-color query. Unset (alpha 0)
    /// falls back to the renderer's built-in highlight (bg) or the
    /// default background read as the selected-text color (fg).
    fn respondSelectionColor(self: *Screen, osc_num: u32) void {
        const stored = if (osc_num == 17) self.selection_bg else self.selection_fg;
        const rgba: [4]f32 = if (stored[3] > 0)
            stored
        else if (osc_num == 17)
            default_selection_bg
        else
            self.default_bg;
        const r16: u16 = @intFromFloat(@round(rgba[0] * 65535.0));
        const g16: u16 = @intFromFloat(@round(rgba[1] * 65535.0));
        const b16: u16 = @intFromFloat(@round(rgba[2] * 65535.0));
        var resp_buf: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&resp_buf, "\x1b]{d};rgb:{x:0>4}/{x:0>4}/{x:0>4}\x1b\\", .{ osc_num, r16, g16, b16 }) catch return;
        self.respond(s);
    }

    /// Apply one iTerm2/kitty color name to our color state. Shared by
    /// OSC 1337 SetColors and OSC 21.
    fn applyNamedColor(self: *Screen, name: []const u8, spec: []const u8) void {
        const rgba = Screen.parseColor(spec) orelse return;
        if (std.mem.eql(u8, name, "fg") or std.mem.eql(u8, name, "foreground")) {
            self.default_fg = rgba;
        } else if (std.mem.eql(u8, name, "bg") or std.mem.eql(u8, name, "background")) {
            self.default_bg = rgba;
        } else if (std.mem.eql(u8, name, "cursor") or std.mem.eql(u8, name, "cursor_color")) {
            self.cursor_color = rgba;
        } else if (std.mem.eql(u8, name, "selection_foreground") or std.mem.eql(u8, name, "selection_text")) {
            self.selection_fg = rgba;
        } else if (std.mem.eql(u8, name, "selection_background") or std.mem.eql(u8, name, "selection")) {
            self.selection_bg = rgba;
        } else if (std.fmt.parseInt(u8, name, 10)) |idx| {
            self.palette[idx] = .{
                @intFromFloat(@round(rgba[0] * 255.0)),
                @intFromFloat(@round(rgba[1] * 255.0)),
                @intFromFloat(@round(rgba[2] * 255.0)),
            };
        } else |_| {}
    }

    /// OSC 21 — kitty's unified color query/set. Payload is a
    /// `;`-separated list of `key=spec` (set) or `key=?` (query)
    /// items, capped at `OSC_COLOR_MAX_ITEMS`. Queries are answered in
    /// a single `OSC 21 ; … ST` reply echoing each queried key with its
    /// current rgb value, so an uncapped payload grows one heap buffer
    /// to several times the 16 MiB body rather than flooding the PTY.
    fn handleOsc21(self: *Screen, rest: []const u8) void {
        var resp: std.ArrayList(u8) = .empty;
        defer resp.deinit(self.allocator);
        var it = std.mem.splitScalar(u8, rest, ';');
        var dirty_set = false;
        var items: usize = 0;
        while (it.next()) |item| {
            if (items >= OSC_COLOR_MAX_ITEMS) break;
            items += 1;
            const eq = std.mem.indexOfScalar(u8, item, '=') orelse continue;
            const name = item[0..eq];
            const spec = item[eq + 1 ..];
            if (spec.len == 1 and spec[0] == '?') {
                const rgba = self.namedColorValue(name) orelse continue;
                const r16: u16 = @intFromFloat(@round(rgba[0] * 65535.0));
                const g16: u16 = @intFromFloat(@round(rgba[1] * 65535.0));
                const b16: u16 = @intFromFloat(@round(rgba[2] * 65535.0));
                if (resp.items.len > 0) resp.append(self.allocator, ';') catch {};
                var item_buf: [96]u8 = undefined;
                const piece = std.fmt.bufPrint(&item_buf, "{s}=rgb:{x:0>4}/{x:0>4}/{x:0>4}", .{
                    name, r16, g16, b16,
                }) catch continue;
                resp.appendSlice(self.allocator, piece) catch {};
            } else {
                self.applyNamedColor(name, spec);
                dirty_set = true;
            }
        }
        if (dirty_set) self.dirty = true;
        if (resp.items.len > 0) {
            var hdr: [8]u8 = undefined;
            const h = std.fmt.bufPrint(&hdr, "\x1b]21;", .{}) catch return;
            self.respond(h);
            self.respond(resp.items);
            self.respond("\x1b\\");
        }
    }

    /// Resolve a color name to its current RGBA, for OSC 21 queries.
    fn namedColorValue(self: *const Screen, name: []const u8) ?[4]f32 {
        if (std.mem.eql(u8, name, "fg") or std.mem.eql(u8, name, "foreground")) return self.default_fg;
        if (std.mem.eql(u8, name, "bg") or std.mem.eql(u8, name, "background")) return self.default_bg;
        if (std.mem.eql(u8, name, "cursor") or std.mem.eql(u8, name, "cursor_color"))
            return if (self.cursor_color[3] > 0) self.cursor_color else self.default_fg;
        if (std.mem.eql(u8, name, "selection_foreground") or std.mem.eql(u8, name, "selection_text"))
            return if (self.selection_fg[3] > 0) self.selection_fg else self.default_bg;
        if (std.mem.eql(u8, name, "selection_background") or std.mem.eql(u8, name, "selection"))
            return if (self.selection_bg[3] > 0) self.selection_bg else default_selection_bg;
        if (std.fmt.parseInt(u8, name, 10)) |idx| {
            const p = self.palette[idx];
            return .{
                @as(f32, @floatFromInt(p[0])) / 255.0,
                @as(f32, @floatFromInt(p[1])) / 255.0,
                @as(f32, @floatFromInt(p[2])) / 255.0,
                1.0,
            };
        } else |_| {}
        return null;
    }

    pub fn onApc(self: *Screen, body: []const u8) void {
        // Glyph Protocol: APC bodies prefixed with the literal `25a1`.
        // Dispatched before the kitty check (kitty bodies start 'G',
        // so the prefixes can never collide).
        if (std.mem.startsWith(u8, body, glyph_protocol.PREFIX)) return self.onGlyphApc(body);
        // Kitty graphics protocol: APC G=...
        if (body.len < 1 or body[0] != 'G') return;
        const kitty = @import("../parser/kitty_image.zig");
        const cmd = kitty.parse(body) catch return;

        // q=action — capability probe. Reply OK so apps know we
        // accept kitty graphics; no actual transfer happens.
        // Honour Kitty's `q=` (quiet) flag: q=0 reply normally,
        // q=1 suppress success reply (still reply on error — but
        // a=q can't fail), q=2 suppress all replies.
        if (cmd.action == .query) {
            if (cmd.quiet >= 1) return;
            var resp: [64]u8 = undefined;
            const s = std.fmt.bufPrint(&resp, "\x1b_Gi={d};OK\x1b\\", .{cmd.image_id}) catch return;
            self.respond(s);
            return;
        }

        // Delete action. Per kitty spec, the case of `d=` matters:
        // lowercase deletes only placements (visible images on screen)
        // and KEEPS the source image data so subsequent `a=p` calls
        // can re-place the same image_id without re-transmitting.
        // Uppercase ALSO drops source data. Apps like emberglyph
        // (and kitty's own `kitten icat --hold`) clear placements
        // every frame via `d=a` and rely on the source data sticking
        // around — so dropping it here was the cause of the
        // "images don't render in real apps" report.
        if (cmd.action == .delete) {
            const del_ev = ImageDeleteEvent{
                .image_id = cmd.image_id,
                .placement_id = cmd.placement_id,
                .what = cmd.delete_what,
                .image_number = cmd.image_number,
                // The protocol's cell coordinates are 1-based, and
                // `c/C` means "wherever the cursor is" instead.
                .x = switch (cmd.delete_what) {
                    'c', 'C' => self.col,
                    else => if (cmd.src_x > 0) cmd.src_x - 1 else 0,
                },
                .y = switch (cmd.delete_what) {
                    'c', 'C' => self.row,
                    else => if (cmd.src_y > 0) cmd.src_y - 1 else 0,
                },
                .z = cmd.z,
                // r/R reuses x and y as an inclusive id range.
                .id_lo = cmd.src_x,
                .id_hi = if (cmd.src_y == 0) std.math.maxInt(u32) else cmd.src_y,
            };
            // Placements own their number selector even after source eviction.
            self.pruneRetainedImages(del_ev);
            if (self.sink.on_image_delete_full) |f| f(self.sink.ctx, del_ev);
            // Uppercase also frees the source data. Which images that
            // covers depends on the selector: only the ones whose
            // placements this request could possibly name.
            if (cmd.delete_what >= 'A' and cmd.delete_what <= 'Z') {
                switch (cmd.delete_what) {
                    'A' => self.kitty_images.dropAll(),
                    'I', 'P', 'Q' => if (cmd.image_id != 0) self.kitty_images.drop(cmd.image_id),
                    'N' => if (cmd.image_number != 0) self.kitty_images.dropByNumber(cmd.image_number),
                    'R' => self.kitty_images.dropRange(del_ev.id_lo, del_ev.id_hi),
                    // C/X/Y/Z select by position, which the image
                    // store does not track — the placements go, the
                    // source data stays. Freeing everything instead
                    // would be worse than keeping too much.
                    else => {},
                }
            }
            if (self.sink.on_image_animation) |f| f(self.sink.ctx);
            self.dirty = true;
            return;
        }

        // Unicode-placeholder (virtual) placement: register the grid
        // size and DON'T draw at the cursor — U+10EEEE cells will tile
        // the image later. The transmit half still has to run so the
        // pixels get stored.
        if (cmd.unicode_placement == 1) {
            const outcome = self.kitty_images.ingest(cmd);
            if (outcome.animation_changed) {
                if (self.sink.on_image_animation) |f| f(self.sink.ctx);
            }
            if (cmd.image_id != 0 and (self.virtual_placements.count() < VIRTUAL_PLACEMENT_CAP or
                self.virtual_placements.contains(cmd.image_id)))
            {
                self.virtual_placements.put(cmd.image_id, .{
                    .rows = cmd.cells_high, // r=
                    .cols = cmd.cells_wide, // c=
                    .placement_id = cmd.placement_id,
                }) catch {};
            }
            self.dirty = true;
            return;
        }

        // Ingest into the Manager — handles chunking, base64, PNG/RGB/
        // RGBA decode, transmit-only vs transmit-and-place, place-by-id.
        const outcome = self.kitty_images.ingest(cmd);
        if (outcome.animation_changed) {
            self.dirty = true;
            if (self.sink.on_image_animation) |f| f(self.sink.ctx);
        }
        // Placeholder cells printed before this transmit resolve against
        // the image now, without being printed again.
        if (self.ph_tiles.count() > 0) self.dirty = true;
        if (outcome.action != .place) return;

        const stored = self.kitty_images.get(outcome.image_id) orelse return;
        self.emitImage(.{
            .width = stored.width,
            .height = stored.height,
            .rgba = stored.rgba,
            .row = self.row,
            .col = self.col,
            .image_id = outcome.image_id,
            .placement_id = outcome.placement_id,
            .z_index = outcome.z,
            .cells_wide = outcome.cells_wide,
            .cells_high = outcome.cells_high,
            .src_x = outcome.src_x,
            .src_y = outcome.src_y,
            .src_w = outcome.src_w,
            .src_h = outcome.src_h,
            .cell_x_offset = cmd.cell_x_offset,
            .cell_y_offset = cmd.cell_y_offset,
        });
        self.dirty = true;
    }

    /// Rio Glyph Protocol dispatch (APC `25a1;...`). Framing/param
    /// validation lives in `parser/glyph_protocol.zig`; this decides
    /// who replies. `s`/`r`/`c` go through `respond` — on a mux mirror
    /// that is muted so the daemon's authoritative Screen answers
    /// alone. `q` needs the system-font coverage bit only the GUI has,
    /// so it mirrors the OSC 52 clipboard-read split: the daemon
    /// defers (`defer_gui_queries`) and the attached mirror answers
    /// via `respondForce`.
    fn onGlyphApc(self: *Screen, body: []const u8) void {
        var resp_buf: [96]u8 = undefined;
        switch (glyph_protocol.parse(self.allocator, body)) {
            .not_glyph_protocol, .malformed => {},
            .support => self.respond(glyph_protocol.fmtSupport(&resp_buf)),
            .query => |cp| {
                if (self.defer_gui_queries) return;
                const in_glossary = self.glyphs.contains(cp);
                const in_system = if (self.sink.on_glyph_coverage) |f|
                    f(self.sink.ctx, cp)
                else
                    false;
                self.respondForce(glyph_protocol.fmtQuery(&resp_buf, cp, in_system, in_glossary));
            },
            .register => |r| {
                // Structural validation happens HERE (not at the
                // parser) so the daemon rejects composite/hinted/broken
                // records — and broken colrv0 containers — before
                // storing them.
                if (glyph_protocol.validatePayload(self.allocator, r.fmt, r.payload)) |reason| {
                    self.allocator.free(r.payload);
                    if (r.reply.emitError())
                        self.respond(glyph_protocol.fmtRegisterErr(&resp_buf, r.cp, reason));
                    return;
                }
                self.glyphs.registerAdopt(r.cp, r.payload, r.fmt, r.upm, r.width) catch {
                    // OOM storing the slot (payload already freed by
                    // the glossary). No reply code fits better.
                    if (r.reply.emitError())
                        self.respond(glyph_protocol.fmtRegisterErr(&resp_buf, r.cp, .payload_too_large));
                    return;
                };
                self.dirty = true;
                if (r.reply.emitSuccess())
                    self.respond(glyph_protocol.fmtRegisterOk(&resp_buf, r.cp));
            },
            .register_failed => |rf| {
                if (rf.reply.emitError())
                    self.respond(glyph_protocol.fmtRegisterErr(&resp_buf, rf.cp, rf.reason));
            },
            .clear => |cp_opt| {
                if (cp_opt) |cp| self.glyphs.clearOne(cp) else self.glyphs.clearAll();
                self.dirty = true;
                self.respond(glyph_protocol.fmtClearOk(&resp_buf, cp_opt));
            },
            .clear_out_of_namespace => self.respond(glyph_protocol.fmtClearErrOutOfNamespace(&resp_buf)),
        }
    }

    /// The fill colour for sixel background-select (DCS P2 = 0/2): the
    /// current SGR background. `.default` returns null — an opaque box
    /// in the default colour would hide a pane background image or
    /// window transparency, whereas alpha 0 lets exactly the current
    /// background through, which is what the parameter asks for.
    fn sixelBackground(self: *Screen) ?[4]u8 {
        return switch (self.pool.get(self.cur_style).bg) {
            .default => null,
            .palette => |p| .{ self.palette[p][0], self.palette[p][1], self.palette[p][2], 255 },
            .rgb => |c| .{ c.r, c.g, c.b, 255 },
        };
    }

    // ── Cell borders (`borders.zig`) ─────────────────────────────
    //
    // A cell's border set is part of its style (`Entry.border`), so the
    // pen is simply `cur_style`'s border set, and every path that stamps
    // `cur_style` (print, BCE erase, DECSC/DECRC, SGR 0 resetting the
    // entry) carries or clears it without knowing borders exist.

    /// `entry` with border set `set` and layer list `list`, interned; on
    /// a full pool one reclaim and a retry, then null. Takes values,
    /// never an index or side-table ID, because a reclaim renumbers
    /// every style and frees unreferenced side values.
    fn internStyle(self: *Screen, entry: Entry, set: borders.Set, list: overlay.List) ?u16 {
        return self.pool.internStyle(entry, set, list) catch |err| switch (err) {
            error.PoolFull => if (self.reclaimStyles())
                self.pool.internStyle(entry, set, list) catch null
            else
                null,
            else => null,
        };
    }

    /// `source` with its border set changed by `cmd`, or null when the
    /// pool has no room even after a reclaim.
    pub fn withBorders(self: *Screen, source: u16, cmd: borders.Command) ?u16 {
        const entry = self.pool.get(source);
        const set = cmd.apply(self.pool.borderSet(entry.border));
        if (entry.border == 0 and borders.isEmpty(set)) return source;
        return self.internStyle(entry, set, self.pool.overlayList(entry.overlay));
    }

    /// `source` without the `mask` segments (the source itself when the
    /// pool is full: a wide glyph keeps an inner line, nothing worse).
    fn withoutSegments(self: *Screen, source: u16, mask: borders.Mask) u16 {
        return self.withBorders(source, .{ .op = .@"pen-clear", .mask = mask }) orelse source;
    }

    /// The style of a cell the terminal blanks without BCE (scroll and
    /// ICH/DCH fill, a split wide pair, DECALN): default rendition plus
    /// the pen's borders, which is the default style while the pen is
    /// empty.
    pub fn blankStyle(self: *Screen) u16 {
        const border = self.pool.get(self.cur_style).border;
        if (border == 0) return Pool.default_index;
        return self.internStyle(.{}, self.pool.borderSet(border), overlay.empty) orelse Pool.default_index;
    }

    fn cellBorder(self: *Screen, body: []const u8) void {
        const cmd = borders.parse(body) orelse return;
        switch (cmd.op) {
            .q => self.respond(borders.query_reply),
            .pen, .@"pen-clear" => self.cur_style = self.withBorders(self.cur_style, cmd) orelse self.cur_style,
            .set, .clear => self.applyBorderRect(cmd),
        }
    }

    /// `set` / `clear` on the rectangle at the cursor, clipped to the
    /// screen (not the margins). Running out of styles stops partway,
    /// which the protocol allows.
    fn applyBorderRect(self: *Screen, cmd: borders.Command) void {
        const end_row: u16 = @intCast(@min(@as(u32, self.row) + cmd.rows, self.rows));
        const end_col: u16 = @intCast(@min(@as(u32, self.col) + cmd.cols, self.cols));
        defer self.dirty = true;
        var r = self.row;
        while (r < end_row) : (r += 1) {
            const ln = self.line(r);
            ln.dirty = true;
            for (ln.cells[self.col..end_col]) |*cell| {
                cell.style_ref = self.withBorders(cell.style_ref, cmd) orelse return;
            }
        }
    }

    fn onDcs(self: *Screen, d: Event.DcsFull) void {
        if (d.proto.final == 'b' and d.proto.n_intermediates == 1 and d.proto.intermediates[0] == '+' and
            d.proto.n_params == 1 and d.proto.params[0] == borders.protocol_version)
        {
            self.cellBorder(d.body);
            return;
        }
        // DECRQSS: `DCS $ q <selector> ST` — request status string.
        if (d.proto.final == 'q' and d.proto.n_intermediates == 1 and d.proto.intermediates[0] == '$') {
            self.handleDecrqss(d.body);
            return;
        }
        // XTGETTCAP: `DCS + q <hex-cap>[;<hex-cap>...] ST` — terminfo
        // query. Used by neovim / tmux / kakoune to probe capabilities.
        if (d.proto.final == 'q' and d.proto.n_intermediates == 1 and d.proto.intermediates[0] == '+') {
            self.handleXtgettcap(d.body);
            return;
        }
        // Sixel: `DCS P1 ; P2 ; P3 q <body> ST`.
        if (d.proto.final == 'q' and d.proto.n_intermediates == 0) {
            const sixel = @import("../parser/sixel.zig");
            const p1: u32 = if (d.proto.n_params >= 1) d.proto.params[0] else 0;
            const p2: u32 = if (d.proto.n_params >= 2) d.proto.params[1] else 0;
            // P3 (horizontal grid size) is deliberately unread: DEC
            // defined it for the VT240's device grid and no terminal
            // since has acted on it.
            const aspect = sixel.aspectFromP1(p1);
            const decoded = sixel.decode(self.allocator, d.body, .{
                .aspect_num = aspect[0],
                .aspect_den = aspect[1],
                // P2 = 1 keeps unpainted pixels transparent; 0 and 2
                // both mean "current background colour".
                .background = if (p2 == 1) null else self.sixelBackground(),
            }) catch return;
            defer self.allocator.free(decoded.rgba);
            self.emitImage(.{
                .width = decoded.width,
                .height = decoded.height,
                .rgba = decoded.rgba,
                .row = self.row,
                .col = self.col,
            });
        }
    }

    /// Ceiling on the capabilities answered from one XTGETTCAP. The
    /// DCS body is bounded only by the parser's 16 MiB `osc_max`, so an
    /// unbounded loop turns `DCS + q` plus 16 MiB of `;` into ~16.7M
    /// replies and allocations inside the daemon's single-threaded poll
    /// loop. Real clients (tmux, neovim, ncurses) query a handful, so
    /// this is an order of magnitude above anything legitimate.
    const XTGETTCAP_MAX_CAPS: usize = 64;

    /// XTGETTCAP — answer terminfo capability queries. The body is a
    /// `;`-separated list of hex-encoded capability names. We reply
    /// per-cap: `DCS 1 + r <hex_cap>=<hex_value> ST` for known caps,
    /// `DCS 0 + r <hex_cap> ST` for unknown. Empty fields (a stray or
    /// trailing `;`) name no capability and are skipped rather than
    /// answered; replying to them is the amplification the cap exists
    /// to bound.
    fn handleXtgettcap(self: *Screen, body: []const u8) void {
        var answered: usize = 0;
        var it = std.mem.splitScalar(u8, body, ';');
        while (it.next()) |hex_cap| {
            if (hex_cap.len == 0) continue;
            if (answered >= XTGETTCAP_MAX_CAPS) return;
            answered += 1;
            self.handleXtgettcapOne(hex_cap);
        }
    }

    fn handleXtgettcapOne(self: *Screen, hex_cap: []const u8) void {
        // Decode hex cap name (max 32 bytes — terminfo names are short).
        var name_buf: [32]u8 = undefined;
        const name_len = hexDecode(hex_cap, &name_buf) orelse {
            self.respondXtgettcapMiss(hex_cap);
            return;
        };
        const name = name_buf[0..name_len];

        // Match against known caps. Names are case-sensitive per
        // terminfo convention. We support termcap (2-char) AND
        // terminfo (longer) forms for the common ones.
        const value: ?[]const u8 = blk: {
            // Terminal name.
            if (std.mem.eql(u8, name, "TN") or std.mem.eql(u8, name, "name")) break :blk "sketerm-256color";
            // Number of colors.
            if (std.mem.eql(u8, name, "Co") or std.mem.eql(u8, name, "colors")) break :blk "256";
            // RGB / truecolor support.
            if (std.mem.eql(u8, name, "RGB")) break :blk "8/8/8";
            if (std.mem.eql(u8, name, "Tc")) break :blk ""; // boolean: present
            // Back-color erase.
            if (std.mem.eql(u8, name, "bce")) break :blk "";
            // UTF-8 capable (ncurses query).
            if (std.mem.eql(u8, name, "U8")) break :blk "1";
            // Cursor visibility caps.
            if (std.mem.eql(u8, name, "civis") or std.mem.eql(u8, name, "vi")) break :blk "\\E[?25l";
            if (std.mem.eql(u8, name, "cnorm") or std.mem.eql(u8, name, "ve")) break :blk "\\E[?25h";
            // Scroll region (csr).
            if (std.mem.eql(u8, name, "csr") or std.mem.eql(u8, name, "cs")) break :blk "\\E[%i%p1%d;%p2%dr";
            // Hyperlinks (ext_hyperlinks per VTE). We do support them.
            if (std.mem.eql(u8, name, "Su")) break :blk "";
            break :blk null;
        };

        if (value) |v| {
            self.respondXtgettcapHit(hex_cap, v);
        } else {
            self.respondXtgettcapMiss(hex_cap);
        }
    }

    fn respondXtgettcapHit(self: *Screen, hex_cap: []const u8, value: []const u8) void {
        var resp: std.ArrayList(u8) = .empty;
        defer resp.deinit(self.allocator);
        resp.appendSlice(self.allocator, "\x1bP1+r") catch return;
        resp.appendSlice(self.allocator, hex_cap) catch return;
        resp.append(self.allocator, '=') catch return;
        // Hex-encode value.
        for (value) |b| {
            const hex = "0123456789ABCDEF";
            resp.append(self.allocator, hex[b >> 4]) catch return;
            resp.append(self.allocator, hex[b & 0x0F]) catch return;
        }
        resp.appendSlice(self.allocator, "\x1b\\") catch return;
        self.respond(resp.items);
    }

    fn respondXtgettcapMiss(self: *Screen, hex_cap: []const u8) void {
        var resp: std.ArrayList(u8) = .empty;
        defer resp.deinit(self.allocator);
        resp.appendSlice(self.allocator, "\x1bP0+r") catch return;
        resp.appendSlice(self.allocator, hex_cap) catch return;
        resp.appendSlice(self.allocator, "\x1b\\") catch return;
        self.respond(resp.items);
    }

    /// Decode a hex string into the destination buffer. Returns the
    /// number of bytes written, or null on bad input. Tolerates upper
    /// + lower case hex; rejects an odd-length input.
    fn hexDecode(src: []const u8, dst: []u8) ?usize {
        if (src.len % 2 != 0) return null;
        const out_len = src.len / 2;
        if (out_len > dst.len) return null;
        var i: usize = 0;
        while (i < out_len) : (i += 1) {
            const hi = hexNibble(src[i * 2]) orelse return null;
            const lo = hexNibble(src[i * 2 + 1]) orelse return null;
            dst[i] = (hi << 4) | lo;
        }
        return out_len;
    }

    fn hexNibble(b: u8) ?u8 {
        return switch (b) {
            '0'...'9' => b - '0',
            'a'...'f' => b - 'a' + 10,
            'A'...'F' => b - 'A' + 10,
            else => null,
        };
    }

    /// DECRQSS reply format: `DCS Ps $ r <answer> ST` where Ps=1 if
    /// recognized, 0 if not.
    fn handleDecrqss(self: *Screen, sel: []const u8) void {
        // The longest answer is the SGR one: its parameters plus the
        // `DCS 1 $ r` / `m` / `ST` framing.
        var resp_buf: [screen_ops.sgr_params_max_len + 8]u8 = undefined;
        if (sel.len == 1 and sel[0] == 'm') {
            // SGR query: the current style as a reset-then-set
            // sequence, xterm's shape (`0;1;31m` for bold red).
            var params_buf: [screen_ops.sgr_params_max_len]u8 = undefined;
            const params = screen_ops.sgrParams(self.pool.get(self.cur_style), self.overstrike, &params_buf) catch return;
            const s = std.fmt.bufPrint(&resp_buf, "\x1bP1$r{s}m\x1b\\", .{params}) catch return;
            self.respond(s);
            return;
        }
        if (sel.len == 1 and sel[0] == 'r') {
            const s = std.fmt.bufPrint(&resp_buf, "\x1bP1$r{d};{d}r\x1b\\", .{
                self.scroll_top + 1, self.scroll_bot + 1,
            }) catch return;
            self.respond(s);
            return;
        }
        if (sel.len == 2 and sel[0] == ' ' and sel[1] == 'q') {
            // DECSCUSR query.
            const code: u8 = switch (self.cursor_shape) {
                .block_blink => 1,
                .block_steady => 2,
                .underline_blink => 3,
                .underline_steady => 4,
                .bar_blink => 5,
                .bar_steady => 6,
            };
            const s = std.fmt.bufPrint(&resp_buf, "\x1bP1$r{d} q\x1b\\", .{code}) catch return;
            self.respond(s);
            return;
        }
        // Unrecognized.
        self.respond("\x1bP0$r\x1b\\");
    }

    fn onChildEof(self: *Screen, status: i32) void {
        // Always print the status banner. Pane.onTick reads
        // `child_exited` next frame and acts per Window.exit_action
        // (close / restart / hold). Doing it on the next frame
        // avoids tearing down `self` from inside its own apply().
        var msg_buf: [64]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "[process exited with status {d}]", .{status}) catch return;
        self.execute('\r');
        self.execute('\n');
        for (msg) |b| self.printByte(b);
        self.execute('\r');
        self.execute('\n');
        self.cursor_visible = false;
        self.child_exited = true;
        self.child_exit_status = status;
    }

    fn onOsc(self: *Screen, bytes: []const u8) void {
        // Format: "<num>;<rest>" — or just "<num>": OSC 104/110/111/
        // 112 are sent without any payload in their reset-all form.
        const semi = std.mem.indexOfScalar(u8, bytes, ';');
        const num_str = if (semi) |s| bytes[0..s] else bytes;
        const rest = if (semi) |s| bytes[s + 1 ..] else "";
        const num = std.fmt.parseInt(u32, num_str, 10) catch return;

        switch (num) {
            0, 2 => {
                if (self.last_title) |old| self.allocator.free(old);
                self.last_title = null;
                // A title is text; a shell in a folder with an old Latin-1
                // name sends that name's raw bytes.
                const title = self.allocator.alloc(u8, rest.len) catch return;
                _ = strz.displayText(title, rest);
                self.last_title = title;
                if (self.sink.on_title) |f| f(self.sink.ctx, title);
            },
            // OSC 1 — set icon name only. We have no separate icon-name
            // surface (GTK uses the window title), so accept and ignore
            // rather than clobbering the title set by OSC 0/2.
            1 => {},
            7 => {
                if (self.sink.on_cwd) |f| f(self.sink.ctx, rest);
            },
            22 => {
                // OSC 22 ; <name> — change mouse pointer shape. Empty
                // payload restores default. Unknown shape name is the
                // sink's responsibility.
                if (self.sink.on_pointer_shape) |f| f(self.sink.ctx, rest);
            },
            4 => self.handleOsc4(rest),
            8 => links_mod.open(self, rest),
            99 => self.handleOsc99(rest),
            9 => {
                // OSC 9 is two colliding extensions: ConEmu progress
                // (`9 ; 4 ; st ; pr`) and the iTerm2/urxvt desktop
                // notification (`9 ; <message>`). A strict parse of
                // the `4;` form routes to progress; anything else —
                // including a malformed `4;...` — stays a notification.
                if (parseProgress(rest)) |p| {
                    if (self.sink.on_progress) |f| f(self.sink.ctx, p.state, p.percent);
                    return;
                }
                // ConEmu/Cmder `OSC 9 ; 9 ; <path>` reports the cwd
                // (Windows convention). Some emitters quote the path.
                if (std.mem.startsWith(u8, rest, "9;")) {
                    const path = std.mem.trim(u8, rest[2..], "\"");
                    if (self.sink.on_cwd) |f| f(self.sink.ctx, path);
                    return;
                }
                if (self.sink.on_notification) |f| f(self.sink.ctx, .{ .title = "sketerm", .body = rest });
            },
            10, 11, 12 => {
                // OSC 10/11/12 fg/bg/cursor color query/set.
                if (rest.len == 1 and rest[0] == '?') {
                    self.respondColor(num);
                } else if (Screen.parseColor(rest)) |rgba| {
                    switch (num) {
                        10 => self.default_fg = rgba,
                        11 => self.default_bg = rgba,
                        12 => self.cursor_color = rgba,
                        else => {},
                    }
                    self.dirty = true;
                }
            },
            // OSC 17 / 19 — selection (highlight) bg / fg color. Query
            // form (`?`) replies with the active value; set parses a
            // color spec. Resets are OSC 117 / 119.
            17, 19 => {
                if (rest.len == 1 and rest[0] == '?') {
                    self.respondSelectionColor(num);
                } else if (Screen.parseColor(rest)) |rgba| {
                    if (num == 17) self.selection_bg = rgba else self.selection_fg = rgba;
                    self.dirty = true;
                }
            },
            117 => {
                self.selection_bg = .{ 0, 0, 0, 0 };
                self.dirty = true;
            },
            119 => {
                self.selection_fg = .{ 0, 0, 0, 0 };
                self.dirty = true;
            },
            // OSC 21 — kitty's unified color query/set protocol.
            21 => self.handleOsc21(rest),
            // OSC 633 — VS Code shell integration (superset of 133).
            633 => self.handleOsc633(rest),
            // OSC 133 — FinalTerm shell-integration prompt marks.
            // A=prompt-start (navigable), B=prompt-end (input starts;
            // nothing to record), C=command-output-start, D=command
            // finished (optional `;exit-code`). C/D bound the
            // command-output zone used by "Copy Command Output".
            133 => {
                if (rest.len == 0) return;
                switch (rest[0]) {
                    'A' => self.recordPromptMark(),
                    'C' => self.cmdOutputStart(),
                    // `D` or `D;<exit-code>`.
                    'D' => self.cmdOutputEnd(if (rest.len > 2 and rest[1] == ';') rest[2..] else ""),
                    else => {},
                }
            },
            // OSC 104 — palette reset. With no args, reset all
            // entries; with `; n [; n …]` reset only those indices.
            104 => {
                if (rest.len == 0) {
                    self.palette = palette_default_256;
                } else {
                    var it = std.mem.splitScalar(u8, rest, ';');
                    while (it.next()) |idx_str| {
                        if (std.fmt.parseInt(u8, idx_str, 10)) |idx| {
                            self.palette[idx] = palette_default_256[idx];
                        } else |_| {}
                    }
                }
                self.dirty = true;
            },
            // OSC 110 / 111 — fg / bg color reset to the configured
            // defaults (not the compiled-in fallbacks).
            110 => {
                self.default_fg = self.configured_fg;
                self.dirty = true;
            },
            111 => {
                self.default_bg = self.configured_bg;
                self.dirty = true;
            },
            // OSC 112 — cursor color reset (sentinel: alpha=0 → use fg).
            112 => {
                self.cursor_color = .{ 0, 0, 0, 0 };
                self.dirty = true;
            },
            1337 => self.handleOsc1337(rest),
            // OSC 50 — xterm font set / query. We don't dynamically
            // resize fonts via OSC, so set is silently accepted; query
            // (`OSC 50 ; ?`) replies with the configured font name so
            // probes don't conclude unsupported.
            50 => {
                if (rest.len == 0) return;
                if (rest[0] == '?') {
                    var resp_buf: [128]u8 = undefined;
                    const fname = if (self.font_name.len > 0) self.font_name else "Monospace";
                    const out = std.fmt.bufPrint(&resp_buf, "\x1b]50;{s}\x1b\\", .{fname}) catch return;
                    self.respond(out);
                }
                // No-op for set — accepted but ignored.
            },
            777 => {
                // GNOME notify: `OSC 777 ; notify ; <title> ; <body>`.
                const semi2 = std.mem.indexOfScalar(u8, rest, ';') orelse return;
                if (!std.mem.eql(u8, rest[0..semi2], "notify")) return;
                const after = rest[semi2 + 1 ..];
                const semi3 = std.mem.indexOfScalar(u8, after, ';') orelse {
                    if (self.sink.on_notification) |f| f(self.sink.ctx, .{ .title = after });
                    return;
                };
                const title = after[0..semi3];
                const body = after[semi3 + 1 ..];
                if (self.sink.on_notification) |f| f(self.sink.ctx, .{ .title = title, .body = body });
            },
            52 => {
                // OSC 52 — `Pc;Pd` where Pc is selection (c=clipboard,
                // p=primary, etc) and Pd is base64-encoded text or '?'.
                const semi2 = std.mem.indexOfScalar(u8, rest, ';') orelse return;
                const data = rest[semi2 + 1 ..];
                if (data.len == 0) return;
                if (data[0] == '?') {
                    // Read query. Gated behind `clipboard_read = allow`
                    // — clipboard contents are sensitive and any app on
                    // the PTY (including remote ones) can ask. When
                    // denied, reply with an empty payload immediately
                    // so the querying app isn't stuck in its timeout.
                    // GUI-owned: daemon screens defer to the attached
                    // mirror (only the GUI has a clipboard).
                    if (self.defer_gui_queries) return;
                    const sel: u8 = if (rest.len > 0 and rest[0] == 'p') 'p' else 'c';
                    if (!self.allow_clipboard_read or self.sink.on_clipboard_get == null) {
                        var resp_buf: [16]u8 = undefined;
                        const out = std.fmt.bufPrint(&resp_buf, "\x1b]52;{c};\x1b\\", .{sel}) catch return;
                        self.respondForce(out);
                        return;
                    }
                    self.sink.on_clipboard_get.?(self.sink.ctx, sel);
                    return;
                }
                if (data.len > 1_500_000) return; // 1 MB cap (after base64 expansion)
                const decoder = std.base64.standard.Decoder;
                const out_len = decoder.calcSizeForSlice(data) catch return;
                const out = self.allocator.alloc(u8, out_len) catch return;
                defer self.allocator.free(out);
                decoder.decode(out, data) catch return;
                if (self.sink.on_clipboard_set) |f| f(self.sink.ctx, out);
            },
            else => {},
        }
    }

    fn printByte(self: *Screen, b: u8) void {
        if (self.decoder.feed(b)) |cp| self.printCp(cp);
    }

    /// Fast-write a contiguous ASCII byte slice as cells. Caller is
    /// responsible for verifying preconditions (decoder idle, no
    /// insert mode / wrap / cluster, charset = ascii). The slice
    /// itself doesn't need range-checking bytes — caller has done
    /// that. Handles autowrap mid-slice.
    fn fastAsciiSlice(self: *Screen, bytes: []const u8) void {
        // ASCII can't be a placeholder diacritic, so any pending
        // placeholder is finalized before this run overwrites cells.
        if (self.ph_pending != null) self.flushPlaceholder();
        const total: u16 = @intCast(bytes.len);
        const link_id = self.current_link_id;
        const flags = cell_mod.linkFlags(link_id);
        const style = self.cur_style;
        var i: u16 = 0;
        while (i < total) {
            const remaining: u16 = if (self.col >= self.cols) 0 else self.cols - self.col;
            if (remaining == 0) {
                if (self.cols == 0) break;
                if (!self.autowrap) {
                    // DECAWM off: the rest of the run keeps overwriting
                    // the last column, which is what `printCp` does. This
                    // used to drop the tail instead, so the same bytes
                    // rendered differently depending on where the
                    // parser's 64-byte run boundary happened to fall.
                    self.col = self.cols - 1;
                    continue;
                }
                self.wrapLine();
                continue;
            }
            const can_write: u16 = @min(total - i, remaining);
            var ln = self.line(self.row);
            // The written range overwrites pairs fully inside it; only
            // pairs straddling the boundaries need an explicit split.
            self.splitWidePair(ln, self.col);
            self.splitWidePair(ln, self.col + can_write - 1);
            self.clearClustersRange(self.row, self.col, self.col + can_write);
            var k: u16 = 0;
            while (k < can_write) : (k += 1) {
                ln.cells[self.col + k] = .{
                    .rune = bytes[i + k],
                    .style_ref = style,
                    .flags = flags,
                    .link_lo = @truncate(link_id),
                };
            }
            ln.dirty = true;
            self.last_print_cp = bytes[i + can_write - 1];
            self.last_print_key = cellKey(self.row, self.col + can_write - 1);
            self.col += can_write;
            i += can_write;
        }
        if (self.col >= self.cols) {
            if (self.autowrap) {
                self.col = self.cols - 1;
                self.pending_wrap = true;
            } else {
                self.col = self.cols - 1;
            }
        }
    }

    /// Whether the active state allows the ASCII fast-write path.
    /// Used by Tier 2.5 to decide whether an ASCII subrange in a
    /// mixed run can take the cell-array fast path.
    fn fastAsciiEligible(self: *const Screen) bool {
        if (self.insert_mode or self.overstrike) return false;
        if (self.pending_wrap) return false;
        const active = if (self.active_charset == .g0) self.charset_g0 else self.charset_g1;
        if (active != .ascii) return false;
        return true;
    }

    /// An overstrike print, mintty's `write_char` under ATTR_OVERSTRIKE:
    /// a pending wrap is taken first (only with autowrap on, and never
    /// for a zero-width codepoint), the struck cell is the one under the
    /// cursor or the base of the wide pair whose right half it is, the
    /// codepoint becomes a layer in the CURRENT rendition on top of that
    /// cell's own glyph and rendition (a blank cell keeps its blank base),
    /// insert mode shifts nothing, and the cursor then advances one column
    /// as a narrow print does, wide codepoints included. A pool with no
    /// room even after a reclaim drops the layer; the cursor still moves.
    fn overstrikeCp(self: *Screen, cp: u32) void {
        // mintty never wraps for a zero-width codepoint; it still drops
        // the pending flag, which `takePendingWrap` then sees cleared.
        if (isExtendingCp(cp)) self.pending_wrap = false;
        self.takePendingWrap();
        if (self.cols == 0 or self.rows == 0) return;
        if (self.col >= self.cols) self.col = self.cols - 1;
        const ln = self.line(self.row);
        var target = self.col;
        if (target > 0 and (ln.cells[target].flags & cell_mod.FLAG_WIDE_CONT) != 0) target -= 1;
        if (cp != 0 and cp <= 0x10FFFF) {
            const entry = self.pool.get(ln.cells[target].style_ref);
            const layer = overlay.Layer.init(@intCast(cp), self.pool.get(self.cur_style));
            const list = overlay.withLayer(self.pool.overlayList(entry.overlay), layer);
            if (self.internStyle(entry, self.pool.borderSet(entry.border), list)) |ref| {
                ln.cells[target].style_ref = ref;
                ln.dirty = true;
            }
        }
        self.last_print_key = cellKey(self.row, target);
        self.last_print_cp = cp;
        self.col += 1;
        if (self.col >= self.cols) {
            self.col = self.cols - 1;
            if (self.autowrap) self.pending_wrap = true;
        }
    }

    pub fn printCp(self: *Screen, cp_in: u32) void {
        // SS2 / SS3 — single-shift consumed by this print; G2/G3
        // unmodelled, so the codepoint passes through as if printed
        // through ASCII.
        const single_shifted = self.pending_single_shift != .none;
        if (single_shifted) self.pending_single_shift = .none;
        // Translate ASCII through the active charset designation —
        // unless the single-shift bypassed it.
        const active = if (single_shifted) Charset.ascii else if (self.active_charset == .g0) self.charset_g0 else self.charset_g1;
        const cp: u32 = if (active == .dec_graphics and cp_in <= 0x7E and cp_in >= 0x5F)
            decGraphicsCp(@intCast(cp_in))
        else
            cp_in;

        // Combining / extending codepoint: don't advance the cursor,
        // don't write a new cell. The user perceives them as glued
        // to the previous glyph (ZWJ sequences, variation selectors,
        // skin-tone modifiers, combining marks). We attach the cp
        // to the previously-printed cell's cluster so selection
        // extraction can emit the full cluster. Renderer continues
        // to draw only the base.
        // Kitty Unicode-placeholder diacritics decode the image-cell
        // row/column/id-high for a pending placeholder. Routed here
        // explicitly (not via isExtendingCp) so every entry in the
        // 297-char table attaches, even ones outside the common
        // combining blocks. Still stored as a cluster so copy/paste
        // round-trips the bytes.
        if (self.ph_pending) |*pp| {
            if (kitty_ph.rowColIndex(cp)) |idx| {
                if (pp.n_diac < 3) {
                    pp.diac[pp.n_diac] = idx;
                    pp.n_diac += 1;
                }
                const row: u16 = @intCast(self.last_print_key >> 16);
                const col: u16 = @intCast(self.last_print_key & 0xFFFF);
                self.appendCluster(row, col, cp);
                return;
            }
        }

        // Overstrike draws every codepoint, combining marks included, as
        // a layer on the cell under the cursor (mintty forces width 0).
        if (self.overstrike) {
            if (self.ph_pending != null) self.flushPlaceholder();
            self.overstrikeCp(cp);
            return;
        }

        if (self.last_print_cp != 0 and isExtendingCp(cp)) {
            const row: u16 = @intCast(self.last_print_key >> 16);
            const col: u16 = @intCast(self.last_print_key & 0xFFFF);
            // The cell that base was printed into can have scrolled away
            // or been resized out from under the key. Attaching anyway
            // hangs the mark on a blank cell, where it is invisible but
            // still comes out of extractSelection.
            if (row < self.rows and col < self.cols and
                self.line(row).cells[col].rune != 0)
                self.appendCluster(row, col, cp);
            return;
        }

        // A new base char finalizes any placeholder cell still waiting
        // for diacritics.
        if (self.ph_pending != null) self.flushPlaceholder();

        const width: u8 = if (self.cols >= 2 and isWideCp(cp)) 2 else 1;

        self.takePendingWrap();
        if (width == 2 and self.col + 1 >= self.cols) {
            // Without autowrap a wide char that does not fit is dropped and the cursor stays
            // (xterm charproc.c dotext: nothing is chomped and do_wrap stays False).
            if (!self.autowrap) return;
            self.wrapLine();
        }
        if (self.col >= self.cols) return;

        var ln = self.line(self.row);

        // IRM and ICH have the same shift and wide-pair boundaries.
        if (self.insert_mode) self.insertChars(width);

        // Drop any cluster previously attached to this cell — the new
        // base codepoint replaces it. Cluster store is nearly always
        // empty in steady-state ASCII workloads, so the early-out
        // saves two hashmap lookups per printable byte.
        if (self.clusters.count() > 0) {
            self.clearClusterAt(self.row, self.col);
            if (width == 2 and self.col + 1 < self.cols) self.clearClusterAt(self.row, self.col + 1);
        }

        // Writing into either half of an existing wide pair must blank
        // the other half, or the renderer keeps the orphan around.
        self.splitWidePair(ln, self.col);
        if (width == 2) self.splitWidePair(ln, self.col + 1);

        // A wide glyph only carries FLAG_WIDE_LEFT when its continuation
        // cell exists. On a 1-column screen it never does, and a
        // wide-left without a wide-cont neighbour is a malformed pair
        // every consumer (renderer, reflow, selection) has to special-case
        // — `reflow.rechunk` already degrades such a pair to a narrow
        // cell at width 1, so this is the same rule applied at print.
        const has_cont = width == 2 and self.col + 1 < self.cols;
        const link_flags = cell_mod.linkFlags(self.current_link_id);
        var flags = link_flags;
        if (has_cont) flags |= cell_mod.FLAG_WIDE_LEFT; // is_wide_left
        ln.cells[self.col] = .{
            .rune = cp,
            .style_ref = if (has_cont) self.withoutSegments(self.cur_style, borders.group.right) else self.cur_style,
            .flags = flags,
            .link_lo = @truncate(self.current_link_id),
        };
        if (has_cont) {
            // Continuation cell: empty rune, is_wide_cont flag.
            ln.cells[self.col + 1] = .{
                .rune = 0,
                .style_ref = self.withoutSegments(self.cur_style, borders.group.left),
                .flags = cell_mod.FLAG_WIDE_CONT | link_flags,
                .link_lo = @truncate(self.current_link_id),
            };
        }
        ln.dirty = true;

        // Remember where we placed the base for cluster attachment.
        self.last_print_key = cellKey(self.row, self.col);

        // A placeholder base opens a pending tile; its image id comes
        // from the current foreground, diacritics (if any) follow.
        if (cp == kitty_ph.PLACEHOLDER) {
            self.ph_pending = .{
                .screen_row = self.row,
                .screen_col = self.col,
                .image_id = self.fgImageId(),
            };
        }

        self.col += width;
        if (self.col >= self.cols) {
            if (self.autowrap) {
                self.col = self.cols - 1;
                self.pending_wrap = true;
            } else {
                self.col = self.cols - 1;
            }
        }
        self.last_print_cp = cp;
    }

    /// The current foreground rendered as a kitty image id: palette
    /// index, or packed 24-bit truecolor. `.default` → 0 (no image).
    fn fgImageId(self: *Screen) u32 {
        return colorImageId(self.pool.get(self.cur_style).fg);
    }

    fn colorImageId(color: style_pool.Color) u32 {
        return switch (color) {
            .default => 0,
            .palette => |p| p,
            .rgb => |c| (@as(u32, c.r) << 16) | (@as(u32, c.g) << 8) | c.b,
        };
    }

    /// Finalize the pending placeholder cell into an image tile. Decodes
    /// the image-cell row/column from its diacritics, applying the
    /// auto-increment rule (a diacritic-less cell continues the previous
    /// tile to its right), then emits a one-cell crop of the image.
    /// Compose a placeholder's image id: the foreground supplies the low
    /// three bytes and the optional third diacritic the high one. That
    /// diacritic is an INDEX into a 297-entry table, so a malformed cell
    /// can name an index above 255 — shifting it would push bits out of
    /// the u32 and select a different image. Ignore it instead.
    fn placeholderImageId(fg_id: u32, diac_hi: ?u32) u32 {
        const hi = diac_hi orelse return fg_id;
        if (hi > 0xFF) return fg_id;
        return fg_id | (hi << 24);
    }

    fn flushPlaceholder(self: *Screen) void {
        const pp = self.ph_pending orelse return;
        self.ph_pending = null;

        var image_id = pp.image_id;
        // 3rd diacritic carries the most-significant byte of the id.
        if (pp.n_diac >= 3) image_id = placeholderImageId(image_id, pp.diac[2]);
        if (image_id == 0) {
            self.ph_last = null;
            return;
        }

        var img_row: u32 = if (pp.n_diac >= 1) pp.diac[0] else 0;
        var img_col: u32 = if (pp.n_diac >= 2) pp.diac[1] else 0;
        // Missing row and/or column: continue the previous tile when
        // this cell sits immediately to its right, same row & image.
        if (pp.n_diac < 2) {
            if (self.ph_last) |last| {
                if (last.image_id == image_id and
                    last.screen_row == pp.screen_row and
                    last.screen_col +% 1 == pp.screen_col and
                    last.screen_row < self.rows and last.screen_col < self.cols and
                    self.line(last.screen_row).cells[last.screen_col].rune == kitty_ph.PLACEHOLDER)
                {
                    if (pp.n_diac == 0) img_row = last.img_row;
                    img_col = last.img_col + 1;
                }
            }
        }

        self.recordPlaceholderTile(pp.screen_row, pp.screen_col, image_id, img_row, img_col);
        self.ph_last = .{
            .screen_row = pp.screen_row,
            .screen_col = pp.screen_col,
            .image_id = image_id,
            .img_row = img_row,
            .img_col = img_col,
        };
    }

    /// Remember which image cell the placeholder at (row, col) shows.
    /// Nothing is drawn here: the image may not have been transmitted yet
    /// (apps commonly flush cells before the upload), and the renderer
    /// resolves tiles against the grid it is about to draw.
    fn recordPlaceholderTile(self: *Screen, row: u16, col: u16, image_id: u32, img_row: u32, img_col: u32) void {
        if (row >= self.rows or col >= self.cols) return;
        if (img_row > std.math.maxInt(u16) or img_col > std.math.maxInt(u16)) return;
        const line_id = self.line(row).id;
        if (line_id == 0) return;
        const key = PlaceholderKey{ .line_id = line_id, .col = col };
        if (self.ph_tiles.count() >= PLACEHOLDER_TILE_CAP and !self.ph_tiles.contains(key)) {
            self.prunePlaceholderTiles();
            if (self.ph_tiles.count() >= PLACEHOLDER_TILE_CAP) return;
        }
        self.ph_tiles.put(key, .{
            .image_id = image_id,
            .img_row = @intCast(img_row),
            .img_col = @intCast(img_col),
        }) catch return;
    }

    /// The tile `ln`'s cell at `col` shows right now, or null when that
    /// cell is not a live placeholder. A recorded tile only counts while
    /// the cell still holds U+10EEEE in the tile's image colour, which is
    /// what retires tiles under text written over them without any
    /// bookkeeping on the write paths.
    pub fn placeholderTileAt(self: *const Screen, ln: *const Line, col: u16) ?PlaceholderTile {
        if (col >= ln.cells.len) return null;
        const cell = ln.cells[col];
        if (cell.rune != kitty_ph.PLACEHOLDER) return null;
        const tile = self.ph_tiles.get(.{ .line_id = ln.id, .col = col }) orelse return null;
        if (colorImageId(self.pool.get(cell.style_ref).fg) != tile.image_id & 0xFF_FFFF) return null;
        return tile;
    }

    /// Image-cell grid of a placeholder image: the virtual placement's
    /// `c=`/`r=`, else the image's pixel size over the cell size.
    pub const PlaceholderGrid = struct { cols: u32, rows: u32 };

    /// The grid placeholder tiles of `image_id` index into, or null when
    /// the image is not stored. `cell_w`/`cell_h` are the cell's pixel
    /// size; 0 falls back to the size the app was told, then 8x16.
    pub fn placeholderGrid(self: *Screen, image_id: u32, cell_w: u32, cell_h: u32) ?PlaceholderGrid {
        const stored = self.kitty_images.get(image_id) orelse return null;
        if (stored.width == 0 or stored.height == 0) return null;
        var grid: PlaceholderGrid = .{ .cols = 0, .rows = 0 };
        if (self.virtual_placements.get(image_id)) |vp| {
            grid.cols = vp.cols;
            grid.rows = vp.rows;
        }
        if (grid.cols == 0) {
            const cw: u32 = if (cell_w > 0) cell_w else if (self.cell_pixel_w > 0) self.cell_pixel_w else 8;
            grid.cols = @max(1, (stored.width + cw - 1) / cw);
        }
        if (grid.rows == 0) {
            const ch: u32 = if (cell_h > 0) cell_h else if (self.cell_pixel_h > 0) self.cell_pixel_h else 16;
            grid.rows = @max(1, (stored.height + ch - 1) / ch);
        }
        return grid;
    }

    /// Append the live placeholder runs of the rows currently on screen
    /// (scrollback rows first while scrolled back, as the cell passes
    /// draw them) to `out`. Double-width and double-height lines carry
    /// none: kitty does not lay placeholders out on them.
    pub fn collectPlaceholderRuns(self: *const Screen, allocator: std.mem.Allocator, out: *std.ArrayList(PlaceholderRun)) !void {
        if (self.ph_tiles.count() == 0) return;
        var row: u16 = 0;
        while (row < self.rows) : (row += 1) {
            const ln = self.visibleLine(row);
            if (ln.scaling != .single) continue;
            var open: ?PlaceholderRun = null;
            var col: u16 = 0;
            while (col < ln.cells.len) : (col += 1) {
                const tile = self.placeholderTileAt(ln, col) orelse {
                    if (open) |run| try out.append(allocator, run);
                    open = null;
                    continue;
                };
                if (open) |*run| {
                    if (run.image_id == tile.image_id and run.img_row == tile.img_row and
                        @as(u32, run.img_col) + run.len == tile.img_col and run.col + run.len == col)
                    {
                        run.len += 1;
                        continue;
                    }
                    try out.append(allocator, run.*);
                }
                open = .{
                    .display_row = row,
                    .col = col,
                    .len = 1,
                    .image_id = tile.image_id,
                    .img_row = tile.img_row,
                    .img_col = tile.img_col,
                };
            }
            if (open) |run| try out.append(allocator, run);
        }
    }

    /// Drop every recorded tile whose cell no longer shows it. Runs when
    /// the table reaches its cap (orphans of scrolled-off lines and left
    /// alternate screens are only collected here); without the memory to
    /// index the lines it drops the whole table, which costs images until
    /// their app redraws rather than ever drawing a wrong one.
    fn prunePlaceholderTiles(self: *Screen) void {
        var by_id: std.AutoHashMapUnmanaged(u64, *const Line) = .empty;
        defer by_id.deinit(self.allocator);
        const sb_count = self.scrollbackCount();
        const total: usize = sb_count + self.active.len + (if (self.alt) |a| a.len else 0);
        by_id.ensureTotalCapacity(self.allocator, @intCast(total)) catch {
            self.ph_tiles.clearRetainingCapacity();
            return;
        };
        var i: u32 = 0;
        while (i < sb_count) : (i += 1) {
            const ln = self.scrollbackLine(i);
            by_id.putAssumeCapacity(ln.id, ln);
        }
        for (self.active) |*ln| by_id.putAssumeCapacity(ln.id, ln);
        if (self.alt) |alt| for (alt) |*ln| by_id.putAssumeCapacity(ln.id, ln);

        var it = self.ph_tiles.iterator();
        while (it.next()) |entry| {
            const live = if (by_id.get(entry.key_ptr.line_id)) |ln|
                self.placeholderTileAt(ln, entry.key_ptr.col) != null
            else
                false;
            // Removal leaves a tombstone, never moves an entry, so the
            // iterator stays valid.
            if (!live) self.ph_tiles.removeByPtr(entry.key_ptr);
        }
    }

    /// Forget every recorded tile on the given lines.
    pub fn dropPlaceholderTilesOf(self: *Screen, lines: []const Line) void {
        if (self.ph_tiles.count() == 0) return;
        for (lines) |*ln| {
            var col: u16 = 0;
            while (col < ln.cells.len) : (col += 1) _ = self.ph_tiles.remove(.{ .line_id = ln.id, .col = col });
        }
    }

    /// Move per-cell metadata in the same overlap-safe order as the cell shift.
    pub fn shiftCellMetadata(self: *Screen, line_id: u64, from: u16, delta: i32) void {
        if (self.last_print_cp != 0) self.movePrintBase(self.shiftedColumnKey(self.last_print_key, from, delta));
        if (self.ph_last) |last| self.moveLastPlaceholder(self.shiftedColumnKey(cellKey(last.screen_row, last.screen_col), from, delta));
        if ((self.ph_tiles.count() == 0 and self.clusters.count() == 0) or delta == 0) return;
        const cols: i32 = self.cols;
        if (delta > 0) {
            var col: i32 = cols - 1;
            while (col >= from) : (col -= 1) self.moveCellMetadata(line_id, col, col + delta, cols);
        } else {
            var col: i32 = from;
            while (col < cols) : (col += 1) {
                // Cells in [from, from - delta) are the deleted ones.
                const dest = if (col < @as(i32, from) - delta) -1 else col + delta;
                self.moveCellMetadata(line_id, col, dest, cols);
            }
        }
    }

    fn shiftedColumnKey(self: *Screen, key: u32, from: u16, delta: i32) ?u32 {
        if (key >> 16 != self.row) return key;
        const col: u16 = @truncate(key);
        if (col >= self.cols or self.line(self.row).cells[col].rune == 0) return null;
        if (col < from) return key;
        const dest = @as(i32, col) + delta;
        if (dest < from or dest >= self.cols) return null;
        return cellKey(self.row, @intCast(dest));
    }

    fn moveCellMetadata(self: *Screen, line_id: u64, from: i32, to: i32, cols: i32) void {
        if (self.clusters.fetchRemove(cellKey(self.row, @intCast(from)))) |entry| {
            if (to < 0 or to >= cols) {
                var cluster = entry.value;
                cluster.deinit(self.allocator);
            } else {
                self.clusters.putAssumeCapacityNoClobber(cellKey(self.row, @intCast(to)), entry.value);
            }
        }
        const kv = self.ph_tiles.fetchRemove(.{ .line_id = line_id, .col = @intCast(from) }) orelse return;
        if (to < 0 or to >= cols) return;
        self.ph_tiles.putAssumeCapacityNoClobber(.{ .line_id = line_id, .col = @intCast(to) }, kv.value);
    }

    /// Returns true if the codepoint is a "combining" or "extending"
    /// character that should attach to the preceding cell instead of
    /// occupying its own. Covers the most common modern grapheme-
    /// cluster pieces:
    ///   - ZWJ / ZWNJ (zero-width [non-]joiner)
    ///   - Variation selectors (VS1..VS16, supplement)
    ///   - Combining diacritical marks (basic + supplement + extended)
    ///   - Skin-tone modifiers (Fitzpatrick types 1-6)
    /// We do NOT mark regional indicators here — they're full-width
    /// codepoints, not "extending"; the cluster behavior of "two RIs
    /// = one flag" needs a different treatment we don't yet model.
    /// True iff every byte in the slice is plain ASCII (≤ 0x7E and
    /// excluding control bytes 0x00..0x1F). Used to skip the UTF-8
    /// decoder on pure-ASCII print runs.
    /// Decode a 2/3/4-byte UTF-8 sequence given the leading-byte's
    /// classified length. Returns null if any continuation byte is
    /// malformed (top bits != 0b10). Caller has already verified
    /// `bytes.len == cp_len`.
    fn decodeUtf8Lookahead(bytes: []const u8, cp_len: usize) ?u32 {
        const cp: u32 = switch (cp_len) {
            2 => cp: {
                if ((bytes[1] & 0xC0) != 0x80) return null;
                break :cp (@as(u32, bytes[0] & 0x1F) << 6) | (bytes[1] & 0x3F);
            },
            3 => cp: {
                if ((bytes[1] & 0xC0) != 0x80) return null;
                if ((bytes[2] & 0xC0) != 0x80) return null;
                break :cp (@as(u32, bytes[0] & 0x0F) << 12) |
                    (@as(u32, bytes[1] & 0x3F) << 6) |
                    (bytes[2] & 0x3F);
            },
            4 => cp: {
                if ((bytes[1] & 0xC0) != 0x80) return null;
                if ((bytes[2] & 0xC0) != 0x80) return null;
                if ((bytes[3] & 0xC0) != 0x80) return null;
                break :cp (@as(u32, bytes[0] & 0x07) << 18) |
                    (@as(u32, bytes[1] & 0x3F) << 12) |
                    (@as(u32, bytes[2] & 0x3F) << 6) |
                    (bytes[3] & 0x3F);
            },
            else => return null,
        };
        return utf8.scalarOrReplacement(cp, cp_len);
    }

    fn runIsAscii(bytes: []const u8) bool {
        var i: usize = 0;
        const V = @Vector(16, u8);
        const v_min: V = @splat(0x20);
        const v_max: V = @splat(0x7E);
        while (i + 16 <= bytes.len) : (i += 16) {
            const chunk: V = bytes[i..][0..16].*;
            const ge_min = chunk >= v_min;
            const le_max = chunk <= v_max;
            const ok: @Vector(16, bool) = @select(bool, ge_min, le_max, @as(@Vector(16, bool), @splat(false)));
            if (!@reduce(.And, ok)) return false;
        }
        while (i < bytes.len) : (i += 1) {
            const b = bytes[i];
            if (b < 0x20 or b > 0x7E) return false;
        }
        return true;
    }

    pub fn isExtendingCp(cp: u32) bool {
        return switch (cp) {
            0x200C, 0x200D => true, // ZWNJ, ZWJ
            0x0300...0x036F => true, // Combining diacritical marks
            0x1AB0...0x1AFF => true, // Combining ext
            0x1DC0...0x1DFF => true, // Combining supplement
            0x20D0...0x20FF => true, // Combining for symbols
            0xFE00...0xFE0F => true, // Variation selectors
            0xFE20...0xFE2F => true, // Combining half marks
            0xE0100...0xE01EF => true, // Variation selectors supplement
            0x1F3FB...0x1F3FF => true, // Emoji skin-tone modifiers
            else => false,
        };
    }

    /// Coarse wide-character check: CJK Unified, Hangul, fullwidth
    /// forms, kana, and most pictographs/emoji. Conservative.
    fn isWideCp(cp: u32) bool {
        return switch (cp) {
            0x1100...0x115F, // Hangul Jamo
            0x2E80...0x303E, // CJK Radicals + Kangxi
            0x3041...0x33FF, // Hiragana / Katakana / Bopomofo
            0x3400...0x4DBF, // CJK Ext A
            0x4E00...0x9FFF, // CJK Unified
            0xA000...0xA4CF, // Yi Syllables
            0xAC00...0xD7A3, // Hangul Syllables
            0xF900...0xFAFF, // CJK Compatibility Ideographs
            0xFE30...0xFE4F, // CJK Compatibility Forms
            0xFF00...0xFF60, // Fullwidth Forms (most)
            0xFFE0...0xFFE6, // Fullwidth Signs
            0x231A...0x231B, // Watch / hourglass
            0x23E9...0x23EC, // Media buttons
            0x23F0,
            0x23F3, // Alarm clock, hourglass
            0x25FD...0x25FE, // Medium small white/black squares
            0x2614...0x2615, // Umbrella, hot beverage
            0x2648...0x2653, // Zodiac
            0x267F, // Wheelchair
            0x2693, // Anchor
            0x26A1, // High voltage
            0x26AA...0x26AB, // White / black circle
            0x26BD...0x26BE, // Soccer / baseball
            0x26C4...0x26C5, // Snowman / sun behind cloud
            0x26CE,
            0x26D4,
            0x26EA, // Ophiuchus, no entry, church
            0x26F2...0x26F3, // Fountain, flag in hole
            0x26F5,
            0x26FA,
            0x26FD, // Sailboat, tent, fuel pump
            0x2705,
            0x270A...0x270B,
            0x2728, // Check mark, raised hand, sparkles
            0x274C,
            0x274E, // Cross mark
            0x2753...0x2755,
            0x2757, // Question / exclamation
            0x2795...0x2797, // Plus / minus / division signs
            0x27B0,
            0x27BF, // Curly loop / double curly
            0x2B1B...0x2B1C, // Black / white large square
            0x2B50,
            0x2B55, // Star / circle
            0x1F000...0x1F02F, // Mahjong tiles
            0x1F0A0...0x1F0FF, // Playing cards
            0x1F300...0x1F64F, // Misc Symbols / Emoji
            0x1F680...0x1F9FF, // Transport / Supplemental Symbols
            0x1FA00...0x1FAFF, // Symbols and Pictographs Extended-A
            0x20000...0x2FFFD, // CJK Ext B-F
            0x30000...0x3FFFD, // CJK Ext G+
            => true,
            else => false,
        };
    }

    fn execute(self: *Screen, b: u8) void {
        switch (b) {
            0x05 => self.respond(""), // ENQ — answerback (we send empty)
            0x07 => {
                // BEL: visual flash + optional sink notification.
                self.bell_at_us = @import("../util/profile.zig").microTimestamp();
                self.bell_seq +%= 1;
                if (self.sink.on_bell) |f| f(self.sink.ctx);
            },
            0x08 => self.backspace(),
            0x09 => self.tab(),
            0x0A, 0x0B, 0x0C => {
                self.lineFeed();
                // LNM: LF/VT/FF also implicitly carry a CR.
                if (self.line_feed_mode) self.carriageReturn();
            },
            0x0D => self.carriageReturn(),
            0x0E => self.active_charset = .g1, // SO — locking shift to G1
            0x0F => self.active_charset = .g0, // SI — locking shift to G0
            else => {},
        }
    }

    fn carriageReturn(self: *Screen) void {
        self.col = 0;
        self.pending_wrap = false;
    }

    fn backspace(self: *Screen) void {
        if (self.col > 0) self.col -= 1;
        self.pending_wrap = false;
    }

    fn tab(self: *Screen) void {
        self.col = self.nextTabStop(self.col);
        self.pending_wrap = false;
    }

    /// Reset tab_stops to default every-8 columns. Sized to current cols.
    pub fn resetTabStops(self: *Screen) !void {
        try self.tab_stops.resize(self.allocator, self.cols);
        for (self.tab_stops.items, 0..) |*s, i| s.* = (i % 8 == 0 and i != 0);
    }

    /// Resize tab_stops, preserving existing values and adding default
    /// every-8 stops in the new range.
    ///
    /// Infallible by construction: the only caller (`resize`) reserved the
    /// capacity during its fallible staging phase, so this cannot allocate
    /// and cannot leave `tab_stops.len != cols`.
    fn resizeTabStops(self: *Screen, new_cols: u16) void {
        std.debug.assert(self.tab_stops.capacity >= new_cols);
        const old_len = self.tab_stops.items.len;
        self.tab_stops.items.len = new_cols;
        if (new_cols > old_len) {
            for (self.tab_stops.items[old_len..], old_len..) |*s, i|
                s.* = (i % 8 == 0 and i != 0);
        }
    }

    /// First tab stop strictly to the right of `from`, or cols-1.
    pub fn nextTabStop(self: *Screen, from: u16) u16 {
        if (self.cols == 0) return 0;
        var c: u16 = from + 1;
        while (c < self.cols) : (c += 1) {
            if (c < self.tab_stops.items.len and self.tab_stops.items[c]) return c;
        }
        return self.cols - 1;
    }

    /// First tab stop strictly to the left of `from`, or 0.
    pub fn prevTabStop(self: *Screen, from: u16) u16 {
        if (from == 0) return 0;
        var c: u16 = from - 1;
        while (c > 0) : (c -= 1) {
            if (c < self.tab_stops.items.len and self.tab_stops.items[c]) return c;
        }
        return 0;
    }

    /// Resolves a pending autowrap before a print, the one rule both
    /// print paths follow: the flag is consumed either way, and wraps
    /// only if DECAWM is set NOW. xterm's `dotext` (charproc.c) checks
    /// `WRAPAROUND` when it consumes `do_wrap`, and resetting DECAWM
    /// (`srm_DECAWM`) leaves `do_wrap` alone, so `?7l` between the wrap
    /// becoming pending and the next print makes that print overwrite
    /// the last column.
    fn takePendingWrap(self: *Screen) void {
        if (!self.pending_wrap) return;
        self.pending_wrap = false;
        if (self.autowrap) self.wrapLine();
    }

    /// An autowrap: the cursor moves to column 0 of the next line, which
    /// is marked as a soft-wrap continuation so reflow can rejoin it.
    fn wrapLine(self: *Screen) void {
        self.lineFeed();
        self.col = 0;
        self.line(self.row).continues_above = true;
    }

    pub fn lineFeed(self: *Screen) void {
        // A new line ends the previous grapheme, even if its base is
        // still visible after scrolling. REP keeps the codepoint.
        self.movePrintBase(null);
        if (self.row == self.scroll_bot) {
            self.scrollUp(1);
        } else if (self.row + 1 < self.rows) {
            self.row += 1;
        }
        // Deferred OSC 133 C capture: the first newline after a
        // mid-line C lands on the command output's first row.
        if (self.pending_output_awaits_nl and !self.use_alt and self.row < self.rows) {
            self.pending_output_awaits_nl = false;
            self.pending_output_start_id = self.active[self.row].id;
        }
        self.pending_wrap = false;
        if (self.scroll_on_output and self.copy_cursor == null) self.view_offset = 0;
    }

    // ── CSI dispatch / cursor / erase / scroll / modes / SGR: split out to screen_ops.zig ──
    const screen_ops = @import("screen_ops.zig");
    const csi = screen_ops.csi;
    const csiPrivate = screen_ops.csiPrivate;
    const csiAux = screen_ops.csiAux;
    const csiKittyKbd = screen_ops.csiKittyKbd;
    const csiPublic = screen_ops.csiPublic;
    const publicModeSet = screen_ops.publicModeSet;
    const decrqm = screen_ops.decrqm;
    const rep = screen_ops.rep;
    const dsr = screen_ops.dsr;
    const respondDa = screen_ops.respondDa;
    const decscusr = screen_ops.decscusr;
    const windowOps = screen_ops.windowOps;
    const titleStackPush = screen_ops.titleStackPush;
    const titleStackPop = screen_ops.titleStackPop;
    const respond = screen_ops.respond;
    const respondForce = screen_ops.respondForce;
    const escFinal = screen_ops.escFinal;
    const decstr = screen_ops.decstr;
    pub const fullReset = screen_ops.fullReset;
    const cursorUp = screen_ops.cursorUp;
    const cursorDown = screen_ops.cursorDown;
    const cursorRight = screen_ops.cursorRight;
    const cursorLeft = screen_ops.cursorLeft;
    const cursorPos = screen_ops.cursorPos;
    const saveCursor = screen_ops.saveCursor;
    const restoreCursor = screen_ops.restoreCursor;
    const reverseLineFeed = screen_ops.reverseLineFeed;
    const eraseDisplay = screen_ops.eraseDisplay;
    const eraseLine = screen_ops.eraseLine;
    const scrollUp = screen_ops.scrollUp;
    const scrollDown = screen_ops.scrollDown;
    const insertChars = screen_ops.insertChars;
    const deleteChars = screen_ops.deleteChars;
    const insertLines = screen_ops.insertLines;
    const deleteLines = screen_ops.deleteLines;
    const setScrollRegion = screen_ops.setScrollRegion;
    const modeSet = screen_ops.modeSet;
    const sendResizeReport = screen_ops.sendResizeReport;
    pub const notifyColorScheme = screen_ops.notifyColorScheme;
    const toggleAltScreen = screen_ops.toggleAltScreen;
    const sgrReadRgb = screen_ops.sgrReadRgb;
    const sgrReadExtColor = screen_ops.sgrReadExtColor;
    const sgr = screen_ops.sgr;
    pub const compactStylePool = screen_ops.compactStylePool;
    const reclaimStyles = screen_ops.reclaimStyles;

    // ── Debug ────────────────────────────────────────────────────

    /// Dump the active screen to a writer for tests / debugging.
    /// Each row terminated by `\n`. Cells with rune 0 render as space.
    pub fn dump(self: *Screen, w: *std.Io.Writer) !void {
        for (self.buf()) |ln| {
            for (ln.cells) |cell| {
                // Skip wide-char continuation cells.
                if (cell.flags & cell_mod.FLAG_WIDE_CONT != 0) continue;
                if (cell.rune == 0) {
                    try w.writeByte(' ');
                } else if (cell.rune < 128) {
                    try w.writeByte(@intCast(cell.rune));
                } else {
                    var utf8_buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(@intCast(cell.rune), &utf8_buf) catch 0;
                    try w.writeAll(utf8_buf[0..n]);
                }
            }
            try w.writeByte('\n');
        }
    }
};

/// Render a single display row into UTF-8, recording the originating
/// column for each emitted byte. Used by Screen.search.
fn renderLineForSearch(
    allocator: std.mem.Allocator,
    self: *const Screen,
    row: i32,
    line_buf: *std.ArrayList(u8),
    col_map: *std.ArrayList(u32),
    width_map: *std.ArrayList(u8),
) !void {
    line_buf.clearRetainingCapacity();
    col_map.clearRetainingCapacity();
    width_map.clearRetainingCapacity();

    const cells = self.lineCellsAt(row) orelse return;
    var col: u32 = 0;
    while (col < cells.len) : (col += 1) {
        const cell = cells[col];
        if (cell.flags & cell_mod.FLAG_WIDE_CONT != 0) continue; // wide-cont
        const is_wide = (cell.flags & cell_mod.FLAG_WIDE_LEFT) != 0;
        const w: u8 = if (is_wide) 2 else 1;
        const cp: u32 = if (cell.rune == 0) ' ' else cell.rune;
        const marks = if (row >= 0 and self.clusters.count() != 0) self.clusterAt(@intCast(row), @intCast(col)) else &.{};
        // Every byte of a grapheme points back to its base cell.
        for (0..marks.len + 1) |i| {
            var enc: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(@intCast(if (i == 0) cp else marks[i - 1]), &enc) catch continue;
            try line_buf.appendSlice(allocator, enc[0..n]);
            for (0..n) |_| {
                try col_map.append(allocator, col);
                try width_map.append(allocator, w);
            }
        }
    }
}

fn findMatches(
    allocator: std.mem.Allocator,
    haystack: []const u8,
    col_map: []const u32,
    width_map: []const u8,
    needle: []const u8,
    row: i32,
    out: *std.ArrayList(Screen.SearchMatch),
    case_insensitive: bool,
) !void {
    var pos: usize = 0;
    while (pos + needle.len <= haystack.len) {
        const matched = if (case_insensitive)
            asciiCaseEq(haystack[pos .. pos + needle.len], needle)
        else
            std.mem.eql(u8, haystack[pos .. pos + needle.len], needle);
        if (matched) {
            const start_col = col_map[pos];
            const end_byte = pos + needle.len - 1;
            const end_col_left = col_map[end_byte];
            const end_w: u32 = width_map[end_byte];
            // Visual width: from start_col to (end_col_left +
            // last_cell_width - 1) inclusive. Wide cells contribute
            // 2 columns each.
            const len: u32 = (end_col_left + end_w) - start_col;
            try out.append(allocator, .{
                .row = row,
                .col = start_col,
                .len = len,
            });
            pos += needle.len;
        } else {
            pos += 1;
        }
    }
}

/// Walk `haystack` with regexec, emitting a SearchMatch per non-empty
/// hit. Empty matches (e.g. `a*` against "x") are skipped via a +1
/// advance to break out of pathological zero-width loops. Caller
/// owns + reuses the line_buf; we sentinel-terminate via a temporary
/// allocation so regexec sees a real C string.
fn findRegexMatches(
    allocator: std.mem.Allocator,
    re: *@import("../c.zig").c.regex_t,
    haystack: []const u8,
    col_map: []const u32,
    width_map: []const u8,
    row: i32,
    out: *std.ArrayList(Screen.SearchMatch),
) !void {
    if (haystack.len == 0) return;

    const cre = @import("../c.zig").c;
    const z = try allocator.allocSentinel(u8, haystack.len, 0);
    defer allocator.free(z);
    @memcpy(z, haystack);

    var search_pos: usize = 0;
    while (search_pos < haystack.len) {
        var m: cre.regmatch_t = undefined;
        const flags: c_int = if (search_pos == 0) 0 else cre.REG_NOTBOL;
        const rc = cre.regexec(re, z.ptr + search_pos, 1, &m, flags);
        if (rc != 0) break;
        const so: usize = @intCast(m.rm_so);
        const eo: usize = @intCast(m.rm_eo);
        if (eo == so) {
            search_pos += so + 1;
            continue;
        }
        const start = so + search_pos;
        const end = eo + search_pos;
        const start_col = col_map[start];
        const end_byte = end - 1;
        const end_col_left = col_map[end_byte];
        const end_w: u32 = width_map[end_byte];
        const len: u32 = (end_col_left + end_w) - start_col;
        try out.append(allocator, .{
            .row = row,
            .col = start_col,
            .len = len,
        });
        search_pos = end;
    }
}

/// Compare two byte slices with ASCII letter-case folding on the
/// haystack side only. `needle` is assumed already-lowercased.
fn asciiCaseEq(haystack: []const u8, needle_lower: []const u8) bool {
    if (haystack.len != needle_lower.len) return false;
    for (haystack, needle_lower) |h, n| {
        if (std.ascii.toLower(h) != n) return false;
    }
    return true;
}

// ── Tests ────────────────────────────────────────────────────────

const ScrollFailureScenario = enum {
    pre_capacity,
    full_ring,
    partial_region,
    whole_region,
};

const ReflowFailureScenario = enum {
    active_padding,
    scrollback,
    /// Main buffer reflows while an alt buffer merely EXISTS — the state
    /// every pane that has ever run vim is in, since the alt buffer is
    /// allocated on first use and never freed.
    alt_allocated,
    /// Alt screen is active: both buffers truncate/pad and the main
    /// buffer's scrollback has to follow the new width too.
    alt_active,
};

const ScrollLineState = struct {
    cells_ptr: usize,
    cells_hash: u64,
    dirty: bool,
    continues_above: bool,
    id: u64,
    scaling: u8,

    fn capture(line: Line) ScrollLineState {
        var hash = std.hash.Wyhash.init(0);
        hash.update(std.mem.sliceAsBytes(line.cells));
        return .{
            .cells_ptr = @intFromPtr(line.cells.ptr),
            .cells_hash = hash.final(),
            .dirty = line.dirty,
            .continues_above = line.continues_above,
            .id = line.id,
            .scaling = @intFromEnum(line.scaling),
        };
    }

    fn expectEqual(expected: ScrollLineState, line: Line) !void {
        try std.testing.expectEqual(expected.cells_ptr, @intFromPtr(line.cells.ptr));
        try std.testing.expectEqual(expected.cells_hash, capture(line).cells_hash);
        try std.testing.expectEqual(expected.dirty, line.dirty);
        try std.testing.expectEqual(expected.continues_above, line.continues_above);
        try std.testing.expectEqual(expected.id, line.id);
        try std.testing.expectEqual(expected.scaling, @intFromEnum(line.scaling));
    }
};

const ScrollState = struct {
    const max_lines = 32;

    active: [max_lines]ScrollLineState = undefined,
    active_len: usize,
    scrollback: [max_lines]ScrollLineState = undefined,
    scrollback_len: usize,
    scrollback_head: usize,
    next_line_id: u64,
    view_offset: u32,
    cluster_len: usize,
    link_count: usize,

    fn capture(screen: *Screen) ScrollState {
        std.debug.assert(screen.active.len <= max_lines);
        std.debug.assert(screen.scrollback.items.len <= max_lines);
        var state = ScrollState{
            .active_len = screen.active.len,
            .scrollback_len = screen.scrollback.items.len,
            .scrollback_head = screen.scrollback_head,
            .next_line_id = screen.next_line_id,
            .view_offset = screen.view_offset,
            .cluster_len = screen.clusterAt(2, 1).len,
            .link_count = screen.links.count(),
        };
        for (screen.active, 0..) |line, i| state.active[i] = ScrollLineState.capture(line);
        for (screen.scrollback.items, 0..) |line, i| state.scrollback[i] = ScrollLineState.capture(line);
        return state;
    }

    fn expectUnchanged(expected: ScrollState, screen: *Screen) !void {
        try std.testing.expectEqual(expected.active_len, screen.active.len);
        try std.testing.expectEqual(expected.scrollback_len, screen.scrollback.items.len);
        try std.testing.expectEqual(expected.scrollback_head, screen.scrollback_head);
        try std.testing.expectEqual(expected.next_line_id, screen.next_line_id);
        try std.testing.expectEqual(expected.view_offset, screen.view_offset);
        try std.testing.expectEqual(expected.cluster_len, screen.clusterAt(2, 1).len);
        try std.testing.expectEqual(expected.link_count, screen.links.count());
        for (screen.active, 0..) |line, i| try expected.active[i].expectEqual(line);
        for (screen.scrollback.items, 0..) |line, i| try expected.scrollback[i].expectEqual(line);
    }
};

const ReflowState = struct {
    const max_lines = 32;

    active: [max_lines]ScrollLineState = undefined,
    active_ptr: usize,
    active_len: usize,
    alt: [max_lines]ScrollLineState = undefined,
    alt_ptr: usize,
    alt_len: usize,
    use_alt: bool,
    scrollback: [max_lines]ScrollLineState = undefined,
    scrollback_ptr: usize,
    scrollback_len: usize,
    scrollback_alloc_capacity: usize,
    scrollback_head: usize,
    scrollback_capacity: usize,
    cols: u16,
    rows: u16,
    row: u16,
    col: u16,
    saved: Screen.SavedCursor,
    alt_saved: ?Screen.SavedCursor,
    scroll_top: u16,
    scroll_bot: u16,
    next_line_id: u64,
    view_offset: u32,
    viewport_epoch: u32,
    pending_wrap: bool,
    dirty: bool,
    content_hash: u64,
    cluster_ptr: usize,
    cluster_len: usize,
    cluster_hash: u64,
    cluster_count: usize,
    tab_stops_ptr: usize,
    tab_stops_len: usize,
    tab_stops_hash: u64,

    fn capture(screen: *Screen) ReflowState {
        std.debug.assert(screen.active.len <= max_lines);
        std.debug.assert(screen.scrollback.items.len <= max_lines);
        const cluster = screen.clusterAt(1, 1);
        var cluster_hasher = std.hash.Wyhash.init(0);
        cluster_hasher.update(std.mem.sliceAsBytes(cluster));
        var tabs_hasher = std.hash.Wyhash.init(0);
        tabs_hasher.update(std.mem.sliceAsBytes(screen.tab_stops.items));
        var state = ReflowState{
            .active_ptr = @intFromPtr(screen.active.ptr),
            .active_len = screen.active.len,
            .alt_ptr = if (screen.alt) |alt| @intFromPtr(alt.ptr) else 0,
            .alt_len = if (screen.alt) |alt| alt.len else 0,
            .use_alt = screen.use_alt,
            .scrollback_ptr = @intFromPtr(screen.scrollback.items.ptr),
            .scrollback_len = screen.scrollback.items.len,
            .scrollback_alloc_capacity = screen.scrollback.capacity,
            .scrollback_head = screen.scrollback_head,
            .scrollback_capacity = screen.scrollback_capacity,
            .cols = screen.cols,
            .rows = screen.rows,
            .row = screen.row,
            .col = screen.col,
            .saved = screen.saved,
            .alt_saved = screen.alt_saved,
            .scroll_top = screen.scroll_top,
            .scroll_bot = screen.scroll_bot,
            .next_line_id = screen.next_line_id,
            .view_offset = screen.view_offset,
            .viewport_epoch = screen.viewport_epoch,
            .pending_wrap = screen.pending_wrap,
            .dirty = screen.dirty,
            .content_hash = screen.contentHash(),
            .cluster_ptr = @intFromPtr(cluster.ptr),
            .cluster_len = cluster.len,
            .cluster_hash = cluster_hasher.final(),
            .cluster_count = screen.clusters.count(),
            .tab_stops_ptr = @intFromPtr(screen.tab_stops.items.ptr),
            .tab_stops_len = screen.tab_stops.items.len,
            .tab_stops_hash = tabs_hasher.final(),
        };
        for (screen.active, 0..) |line, i| state.active[i] = ScrollLineState.capture(line);
        if (screen.alt) |alt| for (alt, 0..) |line, i| {
            state.alt[i] = ScrollLineState.capture(line);
        };
        for (screen.scrollback.items, 0..) |line, i| state.scrollback[i] = ScrollLineState.capture(line);
        return state;
    }

    fn expectUnchanged(expected: ReflowState, screen: *Screen) !void {
        try std.testing.expectEqual(expected.active_ptr, @intFromPtr(screen.active.ptr));
        try std.testing.expectEqual(expected.active_len, screen.active.len);
        try std.testing.expectEqual(expected.use_alt, screen.use_alt);
        try std.testing.expectEqual(expected.alt_ptr, if (screen.alt) |alt| @intFromPtr(alt.ptr) else 0);
        try std.testing.expectEqual(expected.alt_len, if (screen.alt) |alt| alt.len else 0);
        if (screen.alt) |alt| for (alt, 0..) |line, i| {
            try expected.alt[i].expectEqual(line);
        };
        try std.testing.expectEqual(expected.scrollback_ptr, @intFromPtr(screen.scrollback.items.ptr));
        try std.testing.expectEqual(expected.scrollback_len, screen.scrollback.items.len);
        try std.testing.expectEqual(expected.scrollback_alloc_capacity, screen.scrollback.capacity);
        try std.testing.expectEqual(expected.scrollback_head, screen.scrollback_head);
        try std.testing.expectEqual(expected.scrollback_capacity, screen.scrollback_capacity);
        try std.testing.expectEqual(expected.cols, screen.cols);
        try std.testing.expectEqual(expected.rows, screen.rows);
        try std.testing.expectEqual(expected.row, screen.row);
        try std.testing.expectEqual(expected.col, screen.col);
        try std.testing.expectEqual(expected.saved, screen.saved);
        try std.testing.expectEqual(expected.alt_saved, screen.alt_saved);
        try std.testing.expectEqual(expected.scroll_top, screen.scroll_top);
        try std.testing.expectEqual(expected.scroll_bot, screen.scroll_bot);
        try std.testing.expectEqual(expected.next_line_id, screen.next_line_id);
        try std.testing.expectEqual(expected.view_offset, screen.view_offset);
        try std.testing.expectEqual(expected.viewport_epoch, screen.viewport_epoch);
        try std.testing.expectEqual(expected.pending_wrap, screen.pending_wrap);
        try std.testing.expectEqual(expected.dirty, screen.dirty);
        try std.testing.expectEqual(expected.content_hash, screen.contentHash());
        const cluster = screen.clusterAt(1, 1);
        var cluster_hasher = std.hash.Wyhash.init(0);
        cluster_hasher.update(std.mem.sliceAsBytes(cluster));
        try std.testing.expectEqual(expected.cluster_ptr, @intFromPtr(cluster.ptr));
        try std.testing.expectEqual(expected.cluster_len, cluster.len);
        try std.testing.expectEqual(expected.cluster_hash, cluster_hasher.final());
        try std.testing.expectEqual(expected.cluster_count, screen.clusters.count());
        var tabs_hasher = std.hash.Wyhash.init(0);
        tabs_hasher.update(std.mem.sliceAsBytes(screen.tab_stops.items));
        try std.testing.expectEqual(expected.tab_stops_ptr, @intFromPtr(screen.tab_stops.items.ptr));
        try std.testing.expectEqual(expected.tab_stops_len, screen.tab_stops.items.len);
        try std.testing.expectEqual(expected.tab_stops_hash, tabs_hasher.final());
        for (screen.active, 0..) |line, i| try expected.active[i].expectEqual(line);
        for (screen.scrollback.items, 0..) |line, i| try expected.scrollback[i].expectEqual(line);
    }
};

fn reflowScenarioDimensions(scenario: ReflowFailureScenario) struct { old_cols: u16, old_rows: u16, new_cols: u16, new_rows: u16 } {
    return switch (scenario) {
        .active_padding, .alt_allocated => .{ .old_cols = 12, .old_rows = 4, .new_cols = 6, .new_rows = 6 },
        .scrollback, .alt_active => .{ .old_cols = 6, .old_rows = 3, .new_cols = 3, .new_rows = 2 },
    };
}

fn altReflowRow(i: usize) []const u8 {
    return switch (i) {
        0 => "vim1",
        1 => "vim2",
        2 => "vim3",
        else => "vim4",
    };
}

fn setReflowTestLine(line: *Line, text: []const u8, continues_above: bool, scaling: LineScaling) void {
    @memset(line.cells, .{});
    for (text, 0..) |rune, i| line.cells[i].rune = rune;
    line.continues_above = continues_above;
    line.scaling = scaling;
    line.dirty = false;
}

fn prepareReflowFailureScreen(screen: *Screen, scenario: ReflowFailureScenario) !void {
    switch (scenario) {
        .active_padding, .alt_allocated => {
            try screen.setScrollbackCapacity(4);
            setReflowTestLine(&screen.active[0], "abc", false, .dwl);
            setReflowTestLine(&screen.active[1], "def", false, .dhl_top);
            setReflowTestLine(&screen.active[2], "", false, .dhl_bot);
            setReflowTestLine(&screen.active[3], "", false, .single);
        },
        .scrollback, .alt_active => {
            try screen.setScrollbackCapacity(2);
            for ("abc") |rune| try pushScrollbackRune(screen, rune);
            setReflowTestLine(&screen.active[0], "ABCDEF", false, .dwl);
            setReflowTestLine(&screen.active[1], "GHIJKL", false, .dhl_top);
            setReflowTestLine(&screen.active[2], "MNOPQR", false, .dhl_bot);
        },
    }
    if (scenario == .alt_allocated or scenario == .alt_active) {
        // Entering the alt screen once allocates the buffer for good;
        // .alt_allocated leaves it behind the way a finished vim does.
        screen.toggleAltScreen(true);
        for (screen.alt.?, 0..) |*line, i| {
            setReflowTestLine(line, altReflowRow(i), false, .single);
        }
        if (scenario == .alt_allocated) screen.toggleAltScreen(false);
    }
    screen.appendCluster(1, 1, 0x0301);
    screen.appendCluster(1, 1, 0x200D);
    screen.row = if (scenario == .scrollback) 2 else 1;
    screen.col = if (scenario == .active_padding or scenario == .alt_allocated) 2 else 4;
    screen.saved = .{ .explicit = true, .row = 2, .col = 1 };
    screen.scroll_top = 1;
    screen.scroll_bot = screen.rows - 1;
    screen.view_offset = @min(screen.scrollbackCount(), 1);
    screen.viewport_epoch = 41;
    screen.pending_wrap = true;
    screen.dirty = false;
}

fn expectSuccessfulReflow(screen: *Screen, scenario: ReflowFailureScenario, old_next_line_id: u64) !void {
    const dims = reflowScenarioDimensions(scenario);
    try std.testing.expectEqual(dims.new_cols, screen.cols);
    try std.testing.expectEqual(dims.new_rows, screen.rows);
    try std.testing.expectEqual(@as(u32, 42), screen.viewport_epoch);
    try expectScreenBuffersUnique(screen);
    switch (scenario) {
        .active_padding, .alt_allocated => {
            // A reflow keeps the (row, col)-keyed clusters it remapped —
            // an alt buffer merely existing must not wipe them.
            try std.testing.expectEqual(@as(usize, 1), screen.clusters.count());
            try std.testing.expectEqualSlices(u32, &.{ 0x0301, 0x200D }, screen.clusterAt(1, 1));
            try std.testing.expectEqual(@as(u32, 0), screen.scrollbackCount());
            try std.testing.expectEqual(@as(u32, 'a'), screen.active[0].cells[0].rune);
            try std.testing.expectEqual(@as(u32, 'f'), screen.active[1].cells[2].rune);
            for (screen.active[2..]) |line| try std.testing.expectEqual(@as(u32, 0), line.cells[0].rune);
            if (scenario == .active_padding) {
                try std.testing.expect(screen.alt == null);
                try std.testing.expectEqual(old_next_line_id + 6, screen.next_line_id);
            } else {
                // The alt buffer grew 4 -> 6 rows, so two padding lines
                // took IDs after the six the reflow minted.
                try std.testing.expectEqual(old_next_line_id + 8, screen.next_line_id);
                const alt = screen.alt.?;
                try std.testing.expectEqual(@as(usize, 6), alt.len);
                try std.testing.expectEqualStrings("vim1", altReflowRow(0));
                try std.testing.expectEqual(@as(u32, 'v'), alt[0].cells[0].rune);
                try std.testing.expectEqual(@as(u32, '4'), alt[3].cells[3].rune);
                for (alt[4..]) |line| try std.testing.expectEqual(@as(u32, 0), line.cells[0].rune);
            }
        },
        .alt_active => {
            // The cluster follows the surviving cell in the alt buffer.
            try std.testing.expectEqualSlices(u32, &.{ 0x0301, 0x200D }, screen.clusterAt(0, 1));
            try std.testing.expectEqual(old_next_line_id, screen.next_line_id);
            // Main buffer: top row shifted off, survivors truncated to 3
            // columns. The alt screen being up does not make the main
            // buffer's rows disposable, so "ABCDEF" lands in scrollback
            // (evicting the oldest entry) instead of being freed.
            try std.testing.expectEqual(@as(u32, 'G'), screen.active[0].cells[0].rune);
            try std.testing.expectEqual(@as(u32, 'I'), screen.active[0].cells[2].rune);
            try std.testing.expectEqual(@as(u32, 'M'), screen.active[1].cells[0].rune);
            // Scrollback followed the new width, then took the dropped row.
            try expectScrollbackRunes(screen, "cA");
            try std.testing.expectEqual(@as(u32, 'C'), screen.scrollbackLine(1).cells[2].rune);
            for (screen.scrollback.items) |ln| try std.testing.expectEqual(@as(usize, 3), ln.cells.len);
            // Alt buffer: same truncate/pad, top row dropped.
            const alt = screen.alt.?;
            try std.testing.expectEqual(@as(usize, 2), alt.len);
            try std.testing.expectEqual(@as(u32, 'v'), alt[0].cells[0].rune);
            try std.testing.expectEqual(@as(u32, 'm'), alt[1].cells[2].rune);
        },
        .scrollback => {
            // Cluster storage only addresses active rows; this cell moved
            // into scrollback and is discarded consistently with scrolling.
            try std.testing.expectEqual(@as(usize, 0), screen.clusters.count());
            try expectScrollbackRunes(screen, "GJ");
            try std.testing.expectEqual(@as(usize, 0), screen.scrollback_head);
            try std.testing.expectEqual(@as(u32, 'M'), screen.active[0].cells[0].rune);
            try std.testing.expectEqual(@as(u32, 'P'), screen.active[1].cells[0].rune);
            try std.testing.expectEqual(old_next_line_id + 8, screen.next_line_id);
        },
    }
    const rendered = try screen.extractScreen(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(rendered.len > 0);
}

fn runReflowFailureScenario(scenario: ReflowFailureScenario, fail_index: ?usize) !usize {
    const dims = reflowScenarioDimensions(scenario);
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var screen = try Screen.init(std.testing.allocator, &pool, dims.old_cols, dims.old_rows);
    defer screen.deinit();
    try prepareReflowFailureScreen(screen, scenario);
    const before = ReflowState.capture(screen);

    var config: std.testing.FailingAllocator.Config = .{};
    if (fail_index) |index| config.fail_index = index;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, config);
    const old_allocator = screen.allocator;
    screen.allocator = failing.allocator();
    var resize_error: ?anyerror = null;
    screen.resize(dims.new_cols, dims.new_rows) catch |err| {
        resize_error = err;
    };
    screen.allocator = old_allocator;

    if (fail_index != null) {
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(error.OutOfMemory, resize_error.?);
        try before.expectUnchanged(screen);
        try expectScreenBuffersUnique(screen);
        const rendered = try screen.extractScreen(std.testing.allocator);
        defer std.testing.allocator.free(rendered);
        try std.testing.expect(rendered.len > 0);

        // A failed resize leaves the same object safe to resize again.
        try screen.resize(dims.new_cols, dims.new_rows);
    } else {
        try std.testing.expect(!failing.has_induced_failure);
        try std.testing.expectEqual(@as(?anyerror, null), resize_error);
    }
    try expectSuccessfulReflow(screen, scenario, before.next_line_id);
    return failing.alloc_index;
}

fn expectAllReflowAllocationFailures(scenario: ReflowFailureScenario) !void {
    const allocations = try runReflowFailureScenario(scenario, null);
    try std.testing.expect(allocations > 0);
    for (0..allocations) |fail_index| {
        _ = try runReflowFailureScenario(scenario, fail_index);
    }
}

test "resize keeps tab_stops sized to cols under every allocation failure" {
    const t = std.testing;
    var pool = try Pool.init(t.allocator);
    defer pool.deinit();
    var probe = try Screen.init(t.allocator, &pool, 40, 6);
    defer probe.deinit();

    var counting = t.FailingAllocator.init(t.allocator, .{});
    probe.allocator = counting.allocator();
    try probe.resize(400, 6);
    probe.allocator = t.allocator;
    const allocations = counting.alloc_index;
    try t.expect(allocations > 0);

    for (0..allocations) |index| {
        const config: t.FailingAllocator.Config = .{ .fail_index = index };
        var p2 = try Pool.init(t.allocator);
        defer p2.deinit();
        var s2 = try Screen.init(t.allocator, &p2, 40, 6);
        defer s2.deinit();
        var failing = t.FailingAllocator.init(t.allocator, config);
        s2.allocator = failing.allocator();
        const result = s2.resize(400, 6);
        s2.allocator = t.allocator;
        result catch |err| try t.expectEqual(error.OutOfMemory, err);
        // Whether the resize applied or rolled back, tab_stops must still
        // describe the live grid. A short array is permanent: every later
        // snapshot of this screen used to fail, freezing all its viewers.
        try t.expectEqual(@as(usize, s2.cols), s2.tab_stops.items.len);
    }
}

fn scrollScenarioRows(scenario: ScrollFailureScenario) u16 {
    return switch (scenario) {
        .pre_capacity => 4,
        .full_ring, .partial_region => 12,
        .whole_region => 10,
    };
}

fn scrollScenarioMove(scenario: ScrollFailureScenario) u16 {
    return switch (scenario) {
        .pre_capacity => 2,
        .full_ring, .partial_region => 9,
        .whole_region => 10,
    };
}

fn prepareScrollFailureScreen(screen: *Screen, scenario: ScrollFailureScenario) !void {
    const capacity: usize = switch (scenario) {
        .pre_capacity, .partial_region => 8,
        .full_ring => 3,
        .whole_region => 20,
    };
    try screen.setScrollbackCapacity(capacity);

    for (screen.active, 0..) |*line, i| {
        line.cells[0].rune = @as(u32, 'A') + @as(u32, @intCast(i));
        line.cells[1].rune = @as(u32, 'a') + @as(u32, @intCast(i));
        line.dirty = i % 2 == 0;
        line.continues_above = i % 3 == 1;
        line.scaling = if (i % 2 == 0) .dwl else .single;
    }
    screen.appendCluster(2, 1, 0x0301);
    try screen.links.restore(1, "https://scroll.test");
    screen.active[2].cells[0].setLink(1);

    if (scenario == .full_ring) {
        for ("abcde") |rune| try pushScrollbackRune(screen, rune);
        screen.view_offset = 2;
    } else if (scenario == .partial_region) {
        screen.scroll_top = 1;
        screen.scroll_bot = screen.rows - 1;
    }
}

fn expectScreenBuffersUnique(screen: *Screen) !void {
    if (screen.alt) |alt| {
        try std.testing.expectEqual(@as(usize, screen.rows), alt.len);
        for (alt, 0..) |line, i| {
            try std.testing.expectEqual(@as(usize, screen.cols), line.cells.len);
            for (alt[i + 1 ..]) |other| try std.testing.expect(line.cells.ptr != other.cells.ptr);
            for (screen.active) |other| try std.testing.expect(line.cells.ptr != other.cells.ptr);
            for (screen.scrollback.items) |other| try std.testing.expect(line.cells.ptr != other.cells.ptr);
        }
    }
    for (screen.active, 0..) |line, i| {
        try std.testing.expectEqual(@as(usize, screen.cols), line.cells.len);
        for (screen.active[i + 1 ..]) |other| try std.testing.expect(line.cells.ptr != other.cells.ptr);
        for (screen.scrollback.items) |other| try std.testing.expect(line.cells.ptr != other.cells.ptr);
    }
    for (screen.scrollback.items, 0..) |line, i| {
        try std.testing.expectEqual(@as(usize, screen.cols), line.cells.len);
        for (screen.scrollback.items[i + 1 ..]) |other| try std.testing.expect(line.cells.ptr != other.cells.ptr);
    }
}

fn expectScreenRenderable(screen: *Screen) !void {
    try expectScreenBuffersUnique(screen);
    _ = screen.contentHash();
    screen.view_offset = @min(screen.scrollbackCount(), @as(u32, screen.rows));
    const rendered = try screen.extractScreen(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(rendered.len > 0);
}

fn expectSuccessfulScroll(screen: *Screen, scenario: ScrollFailureScenario) !void {
    if (scenario == .pre_capacity) {
        try std.testing.expectEqualSlices(u32, &.{0x0301}, screen.clusterAt(0, 1));
    } else try std.testing.expectEqual(@as(usize, 0), screen.clusters.count());
    try std.testing.expectEqual(@as(usize, 1), screen.links.count());
    switch (scenario) {
        .pre_capacity => {
            try expectScrollbackRunes(screen, "AB");
            try std.testing.expectEqual(@as(u32, 'C'), screen.active[0].cells[0].rune);
        },
        .full_ring => {
            try expectScrollbackRunes(screen, "GHI");
            try std.testing.expectEqual(@as(u32, 'J'), screen.active[0].cells[0].rune);
        },
        .partial_region => {
            try std.testing.expectEqual(@as(u32, 0), screen.scrollbackCount());
            try std.testing.expectEqual(@as(u32, 'A'), screen.active[0].cells[0].rune);
            try std.testing.expectEqual(@as(u32, 'K'), screen.active[1].cells[0].rune);
        },
        .whole_region => {
            try expectScrollbackRunes(screen, "ABCDEFGHIJ");
            for (screen.active) |line| try std.testing.expectEqual(@as(u32, 0), line.cells[0].rune);
        },
    }
}

fn runScrollFailureScenario(scenario: ScrollFailureScenario, fail_index: ?usize) !usize {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var screen = try Screen.init(std.testing.allocator, &pool, 3, scrollScenarioRows(scenario));
    defer screen.deinit();
    try prepareScrollFailureScreen(screen, scenario);
    const before = ScrollState.capture(screen);

    var config: std.testing.FailingAllocator.Config = .{};
    if (fail_index) |index| config.fail_index = index;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, config);
    const old_allocator = screen.allocator;
    screen.allocator = failing.allocator();
    screen.scrollUp(scrollScenarioMove(scenario));
    screen.allocator = old_allocator;

    if (fail_index != null) {
        try std.testing.expect(failing.has_induced_failure);
        try before.expectUnchanged(screen);
    } else {
        try std.testing.expect(!failing.has_induced_failure);
        try std.testing.expectEqual(before.next_line_id + scrollScenarioMove(scenario), screen.next_line_id);
        try expectSuccessfulScroll(screen, scenario);
    }
    try expectScreenRenderable(screen);
    return failing.alloc_index;
}

fn expectAllScrollAllocationFailures(scenario: ScrollFailureScenario, expected_allocations: usize) !void {
    const allocations = try runScrollFailureScenario(scenario, null);
    try std.testing.expectEqual(expected_allocations, allocations);
    for (0..allocations) |fail_index| {
        _ = try runScrollFailureScenario(scenario, fail_index);
    }
}

fn pushScrollbackRune(screen: *Screen, rune: u32) !void {
    const cells = try screen.allocator.alloc(Cell, screen.cols);
    @memset(cells, .{});
    cells[0].rune = rune;
    screen.pushScrollback(cells, screen.nextLineId(), false);
}

fn expectScrollbackRunes(screen: *const Screen, expected: []const u8) !void {
    try std.testing.expectEqual(@as(u32, @intCast(expected.len)), screen.scrollbackCount());
    for (expected, 0..) |rune, i| {
        try std.testing.expectEqual(@as(u32, rune), screen.scrollbackLine(@intCast(i)).cells[0].rune);
    }
}

test "init / blank cells" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    try std.testing.expectEqual(@as(u32, 0), s.cellAt(0, 0).rune);
    try std.testing.expectEqual(@as(u16, 0), s.row);
    try std.testing.expectEqual(@as(u16, 0), s.col);
}

test "print and lf/cr" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.printCp('H');
    s.printCp('i');
    s.execute('\r');
    s.execute('\n');
    s.printCp('!');
    try std.testing.expectEqual(@as(u32, 'H'), s.cellAt(0, 0).rune);
    try std.testing.expectEqual(@as(u32, 'i'), s.cellAt(0, 1).rune);
    try std.testing.expectEqual(@as(u32, '!'), s.cellAt(1, 0).rune);
}

test "autowrap" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 3);
    defer s.deinit();
    inline for ("abcdefg") |ch| s.printCp(ch);
    try std.testing.expectEqual(@as(u32, 'a'), s.cellAt(0, 0).rune);
    try std.testing.expectEqual(@as(u32, 'e'), s.cellAt(0, 4).rune);
    try std.testing.expectEqual(@as(u32, 'f'), s.cellAt(1, 0).rune);
    try std.testing.expectEqual(@as(u32, 'g'), s.cellAt(1, 1).rune);
}

test "cursor up" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 5);
    defer s.deinit();
    s.row = 3;
    s.cursorUp(2);
    try std.testing.expectEqual(@as(u16, 1), s.row);
    s.cursorUp(10); // clamps
    try std.testing.expectEqual(@as(u16, 0), s.row);
}

test "csi cup" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 5);
    defer s.deinit();
    var csi = Event.Csi{};
    csi.params[0] = 3;
    csi.params[1] = 5;
    csi.n_params = 2;
    csi.final = 'H';
    s.csi(csi);
    try std.testing.expectEqual(@as(u16, 2), s.row);
    try std.testing.expectEqual(@as(u16, 4), s.col);
}

test "csi sgr bold" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    var csi = Event.Csi{};
    csi.params[0] = 1;
    csi.n_params = 1;
    csi.final = 'm';
    s.csi(csi);
    try std.testing.expect(pool.get(s.cur_style).attrs.bold);
}

test "csi sgr truecolor" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    var csi = Event.Csi{};
    csi.params = .{ 38, 2, 255, 128, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    csi.n_params = 5;
    csi.final = 'm';
    s.csi(csi);
    const e = pool.get(s.cur_style);
    try std.testing.expect(Color.equal(e.fg, .{ .rgb = .{ .r = 255, .g = 128, .b = 0 } }));
}

test "csi ed clears all" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 3);
    defer s.deinit();
    s.printCp('a');
    s.printCp('b');
    s.execute('\n');
    s.printCp('c');
    var csi = Event.Csi{};
    csi.params[0] = 2;
    csi.n_params = 1;
    csi.final = 'J';
    s.csi(csi);
    try std.testing.expectEqual(@as(u32, 0), s.cellAt(0, 0).rune);
    try std.testing.expectEqual(@as(u32, 0), s.cellAt(1, 0).rune);
}

test "alt screen toggle" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 3);
    defer s.deinit();
    s.printCp('M'); // main screen
    var csi = Event.Csi{};
    csi.private = '?';
    csi.params[0] = 1049;
    csi.n_params = 1;
    csi.final = 'h';
    s.csi(csi);
    try std.testing.expect(s.use_alt);
    try std.testing.expectEqual(@as(u32, 0), s.cellAt(0, 0).rune); // alt is blank
    csi.final = 'l';
    s.csi(csi);
    try std.testing.expect(!s.use_alt);
    try std.testing.expectEqual(@as(u32, 'M'), s.cellAt(0, 0).rune); // main preserved
}

test "column resize in alt screen normalizes main scrollback width" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 3);
    defer s.deinit();
    try s.setScrollbackCapacity(2);
    // Fill the ring so its buffers will be recycled on the next scroll.
    s.printCp('a');
    s.execute('\r');
    s.execute('\n');
    s.printCp('b');
    s.execute('\r');
    s.execute('\n');
    s.printCp('c');
    s.execute('\r');
    s.execute('\n');
    s.printCp('d');
    s.execute('\r');
    s.execute('\n');
    try std.testing.expectEqual(@as(usize, 2), s.scrollback.items.len);

    s.toggleAltScreen(true);
    try s.resize(9, 3);
    for (s.scrollback.items) |ln| try std.testing.expectEqual(@as(usize, 9), ln.cells.len);
    s.toggleAltScreen(false);
    s.scrollUp(1);
    for (s.active) |ln| try std.testing.expectEqual(@as(usize, 9), ln.cells.len);
}

test "alt screen allocation failure leaves the screen untouched" {
    const t = std.testing;
    // Sweep every allocation the first `?1049h` makes and fail it. Each
    // failure must leak nothing (testing.allocator asserts that at
    // deinit) and must leave the primary screen fully intact -- this
    // used to leak the line vector plus every Line already built, and
    // to drop the cluster table for a switch that never happened.
    var probe_pool = try Pool.init(t.allocator);
    defer probe_pool.deinit();
    var probe = try Screen.init(t.allocator, &probe_pool, 20, 8);
    defer probe.deinit();
    var counting = t.FailingAllocator.init(t.allocator, .{});
    probe.allocator = counting.allocator();
    probe.toggleAltScreen(true);
    probe.allocator = t.allocator;
    const allocations = counting.alloc_index;
    try t.expect(allocations > 0);

    for (0..allocations) |index| {
        var pool = try Pool.init(t.allocator);
        defer pool.deinit();
        var s = try Screen.init(t.allocator, &pool, 20, 8);
        defer s.deinit();
        // A cluster on the primary screen: dropping it is the visible
        // half of a half-applied switch.
        s.printCp('e');
        s.appendCluster(0, 0, 0x301);
        try t.expectEqual(@as(usize, 1), s.clusterAt(0, 0).len);

        var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = index });
        s.allocator = failing.allocator();
        s.toggleAltScreen(true);
        s.allocator = t.allocator;

        if (s.use_alt) {
            // The switch went through, so every line must be real.
            try t.expect(s.alt != null);
            for (s.alt.?) |ln| try t.expectEqual(@as(usize, 20), ln.cells.len);
        } else {
            // Degraded: nothing switched, so nothing may have changed.
            try t.expect(s.alt == null);
            try t.expectEqual(@as(usize, 1), s.clusterAt(0, 0).len);
        }
    }
}

test "scroll up moves content" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 3, 3);
    defer s.deinit();
    s.printCp('a');
    s.execute('\r');
    s.execute('\n');
    s.printCp('b');
    s.execute('\r');
    s.execute('\n');
    s.printCp('c');
    s.scrollUp(1);
    try std.testing.expectEqual(@as(u32, 'b'), s.cellAt(0, 0).rune);
    try std.testing.expectEqual(@as(u32, 'c'), s.cellAt(1, 0).rune);
    try std.testing.expectEqual(@as(u32, 0), s.cellAt(2, 0).rune);
}

test "zero-capacity first scroll keeps no history and reuses the row" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 3, 2);
    defer s.deinit();
    try s.setScrollbackCapacity(0);

    s.active[0].cells[0].rune = 'x';
    const top_cells = s.active[0].cells.ptr;
    s.scrollUp(1);

    try std.testing.expectEqual(@as(u32, 0), s.scrollbackCount());
    try std.testing.expectEqual(@as(usize, 0), s.scrollback_head);
    try std.testing.expectEqual(top_cells, s.active[1].cells.ptr);
    try std.testing.expectEqual(@as(u32, 0), s.active[1].cells[0].rune);
}

test "scroll up pre-capacity allocation failures preserve ownership" {
    try expectAllScrollAllocationFailures(.pre_capacity, 3);
}

test "scroll up full-ring allocation failure preserves ownership" {
    try expectAllScrollAllocationFailures(.full_ring, 1);
}

test "scroll up partial-region allocation failure preserves ownership" {
    try expectAllScrollAllocationFailures(.partial_region, 1);
}

test "scroll up whole-region allocation failures preserve ownership" {
    try expectAllScrollAllocationFailures(.whole_region, 12);
}

test "reflow active-padding allocation failures preserve ownership" {
    try expectAllReflowAllocationFailures(.active_padding);
}

test "reflow scrollback allocation failures preserve ownership" {
    try expectAllReflowAllocationFailures(.scrollback);
}

test "reflow with an allocated alt buffer preserves ownership on failure" {
    try expectAllReflowAllocationFailures(.alt_allocated);
}

test "resize under the alt screen preserves ownership on failure" {
    try expectAllReflowAllocationFailures(.alt_active);
}

test "scrollback capacity grow then shrink keeps newest lines" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 3, 2);
    defer s.deinit();
    try s.setScrollbackCapacity(2);
    try pushScrollbackRune(s, 'a');
    try pushScrollbackRune(s, 'b');

    try s.setScrollbackCapacity(4);
    try pushScrollbackRune(s, 'c');
    try pushScrollbackRune(s, 'd');
    try expectScrollbackRunes(s, "abcd");

    try s.setScrollbackCapacity(3);
    try expectScrollbackRunes(s, "bcd");
    try std.testing.expectEqual(@as(usize, 0), s.scrollback_head);
}

test "scrollback capacity shrink after wrap preserves logical order" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 3, 2);
    defer s.deinit();
    try s.setScrollbackCapacity(3);
    for ("abcde") |rune| try pushScrollbackRune(s, rune);
    try std.testing.expect(s.scrollback_head != 0);
    try expectScrollbackRunes(s, "cde");

    try s.setScrollbackCapacity(2);
    try expectScrollbackRunes(s, "de");
    try std.testing.expectEqual(@as(usize, 0), s.scrollback_head);
}

test "scrollback capacity shrink to zero frees all rows" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 3, 2);
    defer s.deinit();
    try s.setScrollbackCapacity(3);
    for ("abc") |rune| try pushScrollbackRune(s, rune);
    s.view_offset = 3;
    s.dirty = false;

    try s.setScrollbackCapacity(0);
    try std.testing.expectEqual(@as(u32, 0), s.scrollbackCount());
    try std.testing.expectEqual(@as(usize, 0), s.scrollback_head);
    try std.testing.expectEqual(@as(usize, 0), s.scrollback_capacity);
    try std.testing.expectEqual(@as(u32, 0), s.view_offset);
    try std.testing.expect(s.dirty);
}

test "scrollback capacity allocation failure leaves wrapped ring unchanged" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 3, 2);
    defer s.deinit();
    try s.setScrollbackCapacity(3);
    for ("abcde") |rune| try pushScrollbackRune(s, rune);
    const old_head = s.scrollback_head;
    const old_capacity = s.scrollback_capacity;
    s.view_offset = 2;

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const old_allocator = s.allocator;
    s.allocator = failing.allocator();
    defer s.allocator = old_allocator;
    try std.testing.expectError(error.OutOfMemory, s.setScrollbackCapacity(2));

    try std.testing.expectEqual(old_capacity, s.scrollback_capacity);
    try std.testing.expectEqual(old_head, s.scrollback_head);
    try std.testing.expectEqual(@as(u32, 2), s.view_offset);
    try expectScrollbackRunes(s, "cde");
}

test "decstbm scroll region" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 3, 5);
    defer s.deinit();
    var csi = Event.Csi{};
    csi.params = .{ 2, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    csi.n_params = 2;
    csi.final = 'r';
    s.csi(csi);
    try std.testing.expectEqual(@as(u16, 1), s.scroll_top);
    try std.testing.expectEqual(@as(u16, 3), s.scroll_bot);
}

test "esc 7 / 8 save+restore cursor" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 3);
    defer s.deinit();
    s.row = 1;
    s.col = 3;
    s.escFinal(.{ .final = '7' });
    s.row = 0;
    s.col = 0;
    s.escFinal(.{ .final = '8' });
    try std.testing.expectEqual(@as(u16, 1), s.row);
    try std.testing.expectEqual(@as(u16, 3), s.col);
}

test "wide CJK takes 2 columns and marks continuation" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 6, 2);
    defer s.deinit();
    // U+4E2D '中' is a wide CJK ideograph.
    s.printCp(0x4E2D);
    try std.testing.expectEqual(@as(u32, 0x4E2D), s.cellAt(0, 0).rune);
    try std.testing.expectEqual(@as(u32, 0), s.cellAt(0, 1).rune);
    // Continuation flag bit 1 (is_wide_cont) set.
    try std.testing.expect(s.cellAt(0, 1).flags & cell_mod.FLAG_WIDE_CONT != 0);
    try std.testing.expectEqual(@as(u16, 2), s.col);
}

test "wide-char wraps at right edge" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 3, 3);
    defer s.deinit();
    s.printCp('a');
    s.printCp('b'); // col=2
    // Now at col=2; '中' would need 2 cols → wraps to next line.
    s.printCp(0x4E2D);
    try std.testing.expectEqual(@as(u32, 0x4E2D), s.cellAt(1, 0).rune);
    try std.testing.expect(s.cellAt(1, 1).flags & cell_mod.FLAG_WIDE_CONT != 0);
}

test "resize preserves active rows" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 4);
    defer s.deinit();
    s.printCp('a');
    s.printCp('b');
    s.printCp('c');
    try s.resize(3, 4);
    try std.testing.expectEqual(@as(u16, 3), s.cols);
    try std.testing.expectEqual(@as(u32, 'a'), s.cellAt(0, 0).rune);
    try std.testing.expectEqual(@as(u32, 'b'), s.cellAt(0, 1).rune);
    try std.testing.expectEqual(@as(u32, 'c'), s.cellAt(0, 2).rune);
}

test "rows-only shrink keeps cursor on its content line" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 4, 6);
    defer s.deinit();
    var i: usize = 0;
    while (i < 4) : (i += 1) s.execute('\n');
    s.printCp('$');
    s.saved = .{ .explicit = true, .row = 4 };
    try std.testing.expectEqual(@as(u16, 4), s.row);
    // Height-only shrink: the blank row below the text goes first, then
    // the top row drops into scrollback and the '$' line shifts from
    // row 4 to row 3 — the cursor must follow.
    try s.resize(4, 4);
    try std.testing.expectEqual(@as(u16, 3), s.row);
    try std.testing.expectEqual(@as(u16, 1), s.col);
    try std.testing.expectEqual(@as(u16, 3), s.saved.row);
    try std.testing.expectEqual(@as(u32, '$'), s.cellAt(3, 0).rune);
}

test "alt-screen rows shrink keeps cursor on its content line" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 4, 6);
    defer s.deinit();
    var csi = Event.Csi{};
    csi.private = '?';
    csi.params[0] = 1049;
    csi.n_params = 1;
    csi.final = 'h';
    s.csi(csi);
    var i: usize = 0;
    while (i < 4) : (i += 1) s.execute('\n');
    s.printCp('x');
    try std.testing.expectEqual(@as(u16, 4), s.row);
    try s.resize(4, 4);
    try std.testing.expectEqual(@as(u16, 2), s.row);
    try std.testing.expectEqual(@as(u32, 'x'), s.cellAt(2, 0).rune);
}

test "alt-screen rows shrink scrolls main rows into scrollback, never frees them" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 4, 6);
    defer s.deinit();
    try s.setScrollbackCapacity(16);
    // Six rows of shell output on the main screen.
    for ("uvwxyz", 0..) |rune, i| s.active[i].cells[0].rune = rune;

    // less/vim/htop takes over, then the window loses two rows. The main
    // buffer's top rows are the user's history, not scratch the alt app
    // owns: freeing them here lost output that the same resize without
    // an alt app would have kept.
    s.toggleAltScreen(true);
    try s.resize(4, 4);
    s.toggleAltScreen(false);

    try expectScrollbackRunes(s, "uv");
    try std.testing.expectEqual(@as(u32, 'w'), s.cellAt(0, 0).rune);
    try std.testing.expectEqual(@as(u32, 'z'), s.cellAt(3, 0).rune);
}

test "SGR colon-separated parses (NF spec)" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
    defer s.deinit();
    // Parser flushes on both ; and : the same way for our purposes.
    var csi = Event.Csi{};
    csi.params = .{ 38, 5, 196, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    csi.n_params = 3;
    csi.final = 'm';
    s.csi(csi);
    const e = pool.get(s.cur_style);
    try std.testing.expect(Color.equal(e.fg, .{ .palette = 196 }));
}

test "SGR 0 resets style" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
    defer s.deinit();
    var csi = Event.Csi{};
    csi.params[0] = 1;
    csi.n_params = 1;
    csi.final = 'm';
    s.csi(csi);
    try std.testing.expect(pool.get(s.cur_style).attrs.bold);
    csi.params[0] = 0;
    csi.n_params = 1;
    csi.final = 'm';
    s.csi(csi);
    try std.testing.expect(!pool.get(s.cur_style).attrs.bold);
}

test "DECSTR clears mode flags" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 3);
    defer s.deinit();
    s.bracketed_paste = true;
    s.mouse_mode = 1006;
    s.cursor_visible = false;
    var csi = Event.Csi{};
    csi.intermediates[0] = '!';
    csi.n_intermediates = 1;
    csi.final = 'p';
    s.csi(csi);
    try std.testing.expect(!s.bracketed_paste);
    try std.testing.expectEqual(@as(u16, 0), s.mouse_mode);
    try std.testing.expect(s.cursor_visible);
}

test "ICH inserts blanks shifting right" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 6, 1);
    defer s.deinit();
    s.printCp('a');
    s.printCp('b');
    s.printCp('c');
    s.col = 1;
    var csi = Event.Csi{};
    csi.params[0] = 2;
    csi.n_params = 1;
    csi.final = '@';
    s.csi(csi);
    try std.testing.expectEqual(@as(u32, 'a'), s.cellAt(0, 0).rune);
    try std.testing.expectEqual(@as(u32, 0), s.cellAt(0, 1).rune);
    try std.testing.expectEqual(@as(u32, 0), s.cellAt(0, 2).rune);
    try std.testing.expectEqual(@as(u32, 'b'), s.cellAt(0, 3).rune);
    try std.testing.expectEqual(@as(u32, 'c'), s.cellAt(0, 4).rune);
}

test "DCH deletes chars shifting left" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 6, 1);
    defer s.deinit();
    s.printCp('a');
    s.printCp('b');
    s.printCp('c');
    s.printCp('d');
    s.col = 1;
    var csi = Event.Csi{};
    csi.params[0] = 2;
    csi.n_params = 1;
    csi.final = 'P';
    s.csi(csi);
    try std.testing.expectEqual(@as(u32, 'a'), s.cellAt(0, 0).rune);
    try std.testing.expectEqual(@as(u32, 'd'), s.cellAt(0, 1).rune);
    try std.testing.expectEqual(@as(u32, 0), s.cellAt(0, 2).rune);
}

test "ED 3 clears scrollback" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 3, 2);
    defer s.deinit();
    // Fill enough lines to push some into scrollback.
    s.printCp('a');
    s.execute('\r');
    s.execute('\n');
    s.printCp('b');
    s.execute('\r');
    s.execute('\n');
    s.printCp('c');
    s.execute('\r');
    s.execute('\n');
    s.printCp('d');
    try std.testing.expect(s.scrollbackCount() > 0);
    var csi = Event.Csi{};
    csi.params[0] = 3;
    csi.n_params = 1;
    csi.final = 'J';
    s.csi(csi);
    try std.testing.expectEqual(@as(u32, 0), s.scrollbackCount());
}

test "ED 3 resets scrollback_head so eviction order survives a clear" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 3, 2);
    defer s.deinit();
    try s.setScrollbackCapacity(3); // tiny ring so we wrap quickly
    // Fill the ring + wrap a few times to advance scrollback_head.
    inline for (0..6) |_| {
        s.printCp('x');
        s.execute('\r');
        s.execute('\n');
    }
    try std.testing.expect(s.scrollback_head > 0);

    // Clear via ED 3.
    var csi = Event.Csi{};
    csi.params[0] = 3;
    csi.n_params = 1;
    csi.final = 'J';
    s.csi(csi);
    try std.testing.expectEqual(@as(usize, 0), s.scrollback_head);
    try std.testing.expectEqual(@as(u32, 0), s.scrollbackCount());

    // Now refill — scrollbackLine indexing must produce sane output.
    inline for ("abc") |ch| {
        s.printCp(ch);
        s.execute('\r');
        s.execute('\n');
    }
    // Walking scrollbackLine 0..N from oldest should return entries
    // in the order they were pushed.
    try std.testing.expect(s.scrollbackCount() > 0);
}

test "extract selection skips wide-cont" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 6, 1);
    defer s.deinit();
    s.printCp('a');
    s.printCp(0x4E2D); // '中'
    s.printCp('b');
    s.selection.start(0, 0, .normal);
    s.selection.extend(0, 5);
    const out = try s.extractSelection(std.testing.allocator);
    defer std.testing.allocator.free(out);
    // Expect "a中b" with no extra space for the cont cell, then trailing blanks trimmed.
    try std.testing.expectEqualStrings("a\xe4\xb8\xadb", out);
}

test "REP repeats last printed glyph" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 1);
    defer s.deinit();
    s.printCp('x');
    var csi = Event.Csi{};
    csi.params[0] = 4;
    csi.n_params = 1;
    csi.final = 'b';
    s.csi(csi);
    try std.testing.expectEqual(@as(u32, 'x'), s.cellAt(0, 0).rune);
    try std.testing.expectEqual(@as(u32, 'x'), s.cellAt(0, 1).rune);
    try std.testing.expectEqual(@as(u32, 'x'), s.cellAt(0, 4).rune);
    try std.testing.expectEqual(@as(u32, 0), s.cellAt(0, 5).rune);
}

test "HTS sets and tab honors custom stop" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 20, 1);
    defer s.deinit();
    // Clear all stops, then set one at col 5.
    var csi = Event.Csi{};
    csi.params[0] = 3;
    csi.n_params = 1;
    csi.final = 'g';
    s.csi(csi);
    s.col = 5;
    s.escFinal(.{ .final = 'H' });
    s.col = 0;
    s.execute(0x09);
    try std.testing.expectEqual(@as(u16, 5), s.col);
}

test "CBT walks backward" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 30, 1);
    defer s.deinit();
    s.col = 17;
    var csi = Event.Csi{};
    csi.params[0] = 2;
    csi.n_params = 1;
    csi.final = 'Z';
    s.csi(csi);
    // Default 8-col stops: from 17, prev=16, prev=8.
    try std.testing.expectEqual(@as(u16, 8), s.col);
}

test "SCS DEC graphics translates 'q' to ─" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 1);
    defer s.deinit();
    // ESC ( 0 — designate G0 to DEC graphics.
    s.escFinal(.{
        .intermediates = .{ '(', 0, 0, 0 },
        .n_intermediates = 1,
        .final = '0',
    });
    s.printCp('q');
    try std.testing.expectEqual(@as(u32, 0x2500), s.cellAt(0, 0).rune);
    // SI returns to G0=ASCII when we redesignate.
    s.escFinal(.{
        .intermediates = .{ '(', 0, 0, 0 },
        .n_intermediates = 1,
        .final = 'B',
    });
    s.printCp('q');
    try std.testing.expectEqual(@as(u32, 'q'), s.cellAt(0, 1).rune);
}

test "DECRQM reports mode state" {
    const TestSink = struct {
        var captured: [64]u8 = undefined;
        var captured_len: usize = 0;
        fn write(_: ?*anyopaque, bytes: []const u8) void {
            const n = @min(bytes.len, captured.len - captured_len);
            @memcpy(captured[captured_len .. captured_len + n], bytes[0..n]);
            captured_len += n;
        }
    };
    TestSink.captured_len = 0;

    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.sink = .{ .on_write_pty = TestSink.write };

    // Set autowrap (default already true) and query 7.
    var csi = Event.Csi{};
    csi.private = '?';
    csi.intermediates[0] = '$';
    csi.n_intermediates = 1;
    csi.params[0] = 7;
    csi.n_params = 1;
    csi.final = 'p';
    s.csi(csi);
    const got = TestSink.captured[0..TestSink.captured_len];
    // Autowrap is on by default → set → reply Ps=1.
    try std.testing.expectEqualStrings("\x1b[?7;1$y", got);
}

test "mouse encoding modes are mutually-exclusive last-set" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    try std.testing.expectEqual(Screen.MouseEnc.legacy, s.mouse_enc);

    // DECSET 1006 (SGR)
    var csi = Event.Csi{};
    csi.private = '?';
    csi.params[0] = 1006;
    csi.n_params = 1;
    csi.final = 'h';
    s.csi(csi);
    try std.testing.expectEqual(Screen.MouseEnc.sgr, s.mouse_enc);

    // DECSET 1015 (urxvt) — supersedes
    csi.params[0] = 1015;
    s.csi(csi);
    try std.testing.expectEqual(Screen.MouseEnc.urxvt, s.mouse_enc);

    // DECSET 1016 (SGR-pixel)
    csi.params[0] = 1016;
    s.csi(csi);
    try std.testing.expectEqual(Screen.MouseEnc.sgr_pixel, s.mouse_enc);

    // DECRST 1016 → back to legacy
    csi.final = 'l';
    s.csi(csi);
    try std.testing.expectEqual(Screen.MouseEnc.legacy, s.mouse_enc);
}

test "DECSET 2026 toggles sync_output and DECRST flushes" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    try std.testing.expect(!s.sync_output);

    var csi = Event.Csi{};
    csi.private = '?';
    csi.params[0] = 2026;
    csi.n_params = 1;
    csi.final = 'h'; // DECSET
    s.csi(csi);
    try std.testing.expect(s.sync_output);
    try std.testing.expect(s.dirty);

    s.dirty = false;
    csi.final = 'l'; // DECRST
    s.csi(csi);
    try std.testing.expect(!s.sync_output);
    try std.testing.expect(s.dirty); // reset triggers immediate flush
}

test "CSI 20t / 21t report icon / window title" {
    const TestSink = struct {
        var captured: [128]u8 = undefined;
        var captured_len: usize = 0;
        fn write(_: ?*anyopaque, bytes: []const u8) void {
            const n = @min(bytes.len, captured.len - captured_len);
            @memcpy(captured[captured_len .. captured_len + n], bytes[0..n]);
            captured_len += n;
        }
    };

    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 80, 24);
    defer s.deinit();
    s.sink = .{ .on_write_pty = TestSink.write };
    s.onOsc("0;hello world"); // sets last_title

    TestSink.captured_len = 0;
    var csi = Event.Csi{};
    csi.params[0] = 21;
    csi.n_params = 1;
    csi.final = 't';
    s.csi(csi);
    try std.testing.expectEqualStrings("\x1b]lhello world\x1b\\", TestSink.captured[0..TestSink.captured_len]);

    TestSink.captured_len = 0;
    csi.params[0] = 20;
    s.csi(csi);
    try std.testing.expectEqualStrings("\x1b]Lhello world\x1b\\", TestSink.captured[0..TestSink.captured_len]);
}

test "CSI 14t reports rows*cell_h × cols*cell_w when set" {
    const TestSink = struct {
        var captured: [64]u8 = undefined;
        var captured_len: usize = 0;
        fn write(_: ?*anyopaque, bytes: []const u8) void {
            const n = @min(bytes.len, captured.len - captured_len);
            @memcpy(captured[captured_len .. captured_len + n], bytes[0..n]);
            captured_len += n;
        }
    };

    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 80, 24);
    defer s.deinit();
    s.sink = .{ .on_write_pty = TestSink.write };
    s.cell_pixel_w = 9;
    s.cell_pixel_h = 18;

    TestSink.captured_len = 0;
    var csi = Event.Csi{};
    csi.params[0] = 14;
    csi.n_params = 1;
    csi.final = 't';
    s.csi(csi);
    try std.testing.expectEqualStrings("\x1b[4;432;720t", TestSink.captured[0..TestSink.captured_len]);

    TestSink.captured_len = 0;
    csi.params[0] = 16;
    s.csi(csi);
    try std.testing.expectEqualStrings("\x1b[6;18;9t", TestSink.captured[0..TestSink.captured_len]);
}

test "OSC 50 query responds with current font name" {
    const TestSink = struct {
        var captured: [128]u8 = undefined;
        var captured_len: usize = 0;
        fn write(_: ?*anyopaque, bytes: []const u8) void {
            const n = @min(bytes.len, captured.len - captured_len);
            @memcpy(captured[captured_len .. captured_len + n], bytes[0..n]);
            captured_len += n;
        }
    };
    TestSink.captured_len = 0;

    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 2);
    defer s.deinit();
    s.sink = .{ .on_write_pty = TestSink.write };
    s.font_name = "/usr/share/fonts/Hack/Hack-Regular.ttf";
    s.onOsc("50;?");
    try std.testing.expectEqualStrings(
        "\x1b]50;/usr/share/fonts/Hack/Hack-Regular.ttf\x1b\\",
        TestSink.captured[0..TestSink.captured_len],
    );
}

test "OSC 1337 CursorShape and ClearScrollback directives" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();

    // CursorShape=2 (underline)
    s.onOsc("1337;CursorShape=2");
    try std.testing.expectEqual(Screen.CursorShape.underline_steady, s.cursor_shape);

    // ClearScrollback should clear the active grid (and scrollback).
    inline for ("hello") |ch| s.printCp(ch);
    s.execute('\n');
    inline for ("world") |ch| s.printCp(ch);
    s.onOsc("1337;ClearScrollback");
    // After ClearScrollback, all rows are blank.
    var any_nonzero = false;
    for (s.buf()) |ln| {
        for (ln.cells) |cell| if (cell.rune != 0) {
            any_nonzero = true;
            break;
        };
        if (any_nonzero) break;
    }
    try std.testing.expect(!any_nonzero);
}

test "SS2/SS3 single-shift bypass G0 charset for one cp" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 2);
    defer s.deinit();

    // Designate G0 to DEC graphics so 'a' would normally translate.
    s.charset_g0 = .dec_graphics;

    // SS2 escape: ESC N → pending_single_shift = ss2.
    s.escFinal(.{ .final = 'N' });
    try std.testing.expectEqual(Screen.PendingSingleShift.ss2, s.pending_single_shift);

    // Print 'a' — bypasses G0 (would be 0x2592 ▒ in DEC graphics).
    s.printCp('a');
    try std.testing.expectEqual(@as(u32, 'a'), s.cellAt(0, 0).rune);
    try std.testing.expectEqual(Screen.PendingSingleShift.none, s.pending_single_shift);

    // Next char goes through G0 again.
    s.printCp('a');
    // 'a' in DEC graphics maps to U+2592 (▒).
    try std.testing.expectEqual(@as(u32, 0x2592), s.cellAt(0, 1).rune);
}

test "DECRQM reports 1005/1015/1016" {
    const TestSink = struct {
        var captured: [64]u8 = undefined;
        var captured_len: usize = 0;
        fn write(_: ?*anyopaque, bytes: []const u8) void {
            const n = @min(bytes.len, captured.len - captured_len);
            @memcpy(captured[captured_len .. captured_len + n], bytes[0..n]);
            captured_len += n;
        }
    };

    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.sink = .{ .on_write_pty = TestSink.write };
    s.mouse_enc = .urxvt;

    // Query 1015 — should be set.
    TestSink.captured_len = 0;
    var csi = Event.Csi{};
    csi.private = '?';
    csi.intermediates[0] = '$';
    csi.n_intermediates = 1;
    csi.params[0] = 1015;
    csi.n_params = 1;
    csi.final = 'p';
    s.csi(csi);
    try std.testing.expectEqualStrings("\x1b[?1015;1$y", TestSink.captured[0..TestSink.captured_len]);

    // Query 1006 — should be reset.
    TestSink.captured_len = 0;
    csi.params[0] = 1006;
    s.csi(csi);
    try std.testing.expectEqualStrings("\x1b[?1006;2$y", TestSink.captured[0..TestSink.captured_len]);
}

test "soft-wrap selection joins without newline" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 2);
    defer s.deinit();
    inline for ("hellowor") |ch| s.printCp(ch);
    s.selection.start(0, 0, .normal);
    // Selection end is exclusive — col 4 covers row 1 [w o r].
    s.selection.extend(1, 4);
    const out = try s.extractSelection(std.testing.allocator);
    defer std.testing.allocator.free(out);
    // Without soft-wrap awareness this would be "hello\nwor".
    try std.testing.expectEqualStrings("hellowor", out);
}

test "DECALN fills screen with E" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 4, 2);
    defer s.deinit();
    s.escFinal(.{
        .intermediates = .{ '#', 0, 0, 0 },
        .n_intermediates = 1,
        .final = '8',
    });
    var r: u16 = 0;
    while (r < 2) : (r += 1) {
        var col: u16 = 0;
        while (col < 4) : (col += 1) {
            try std.testing.expectEqual(@as(u32, 'E'), s.cellAt(r, col).rune);
        }
    }
}

test "1049 saves and restores cursor" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 5);
    defer s.deinit();
    s.row = 2;
    s.col = 3;
    var csi = Event.Csi{};
    csi.private = '?';
    csi.params[0] = 1049;
    csi.n_params = 1;
    csi.final = 'h';
    s.csi(csi);
    try std.testing.expect(s.use_alt);
    try std.testing.expectEqual(@as(u16, 0), s.row);
    try std.testing.expectEqual(@as(u16, 0), s.col);
    csi.final = 'l';
    s.csi(csi);
    try std.testing.expect(!s.use_alt);
    try std.testing.expectEqual(@as(u16, 2), s.row);
    try std.testing.expectEqual(@as(u16, 3), s.col);
}

test "legacy mode 47 toggles alt screen without cursor moves" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 5);
    defer s.deinit();
    s.row = 2;
    s.col = 3;
    var csi = Event.Csi{};
    csi.private = '?';
    csi.params[0] = 47;
    csi.n_params = 1;
    csi.final = 'h';
    s.csi(csi);
    try std.testing.expect(s.use_alt);
    // 47 is the plain switch: no clear, no cursor save/home.
    try std.testing.expectEqual(@as(u16, 2), s.row);
    try std.testing.expectEqual(@as(u16, 3), s.col);
    csi.final = 'l';
    s.csi(csi);
    try std.testing.expect(!s.use_alt);
    try std.testing.expectEqual(@as(u16, 2), s.row);
    try std.testing.expectEqual(@as(u16, 3), s.col);
}

test "kitty graphics query replies OK" {
    const TestSink = struct {
        var captured: [64]u8 = undefined;
        var captured_len: usize = 0;
        fn write(_: ?*anyopaque, bytes: []const u8) void {
            const n = @min(bytes.len, captured.len - captured_len);
            @memcpy(captured[captured_len .. captured_len + n], bytes[0..n]);
            captured_len += n;
        }
    };
    TestSink.captured_len = 0;

    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.sink = .{ .on_write_pty = TestSink.write };
    s.onApc("Gi=42,a=q");
    const got = TestSink.captured[0..TestSink.captured_len];
    try std.testing.expectEqualStrings("\x1b_Gi=42;OK\x1b\\", got);
}

test "kitty graphics query honours q=1 quiet — no reply" {
    const TestSink = struct {
        var captured: [64]u8 = undefined;
        var captured_len: usize = 0;
        fn write(_: ?*anyopaque, bytes: []const u8) void {
            const n = @min(bytes.len, captured.len - captured_len);
            @memcpy(captured[captured_len .. captured_len + n], bytes[0..n]);
            captured_len += n;
        }
    };
    TestSink.captured_len = 0;

    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.sink = .{ .on_write_pty = TestSink.write };
    s.onApc("Gi=42,a=q,q=1");
    try std.testing.expectEqual(@as(usize, 0), TestSink.captured_len);
}

// Shared helper for the Glyph Protocol tests: captures respond()d
// bytes and builds `r` bodies around a valid hand-encoded triangle.
const GlyphTestSink = struct {
    var captured: [256]u8 = undefined;
    var captured_len: usize = 0;
    var coverage_queries: usize = 0;
    var coverage_answer: bool = false;

    fn reset() void {
        captured_len = 0;
        coverage_queries = 0;
        coverage_answer = false;
    }
    fn write(_: ?*anyopaque, bytes: []const u8) void {
        const n = @min(bytes.len, captured.len - captured_len);
        @memcpy(captured[captured_len .. captured_len + n], bytes[0..n]);
        captured_len += n;
    }
    fn coverage(_: ?*anyopaque, _: u32) bool {
        coverage_queries += 1;
        return coverage_answer;
    }
    fn got() []const u8 {
        return captured[0..captured_len];
    }
};

fn glyphRegisterBody(allocator: std.mem.Allocator, params: []const u8) ![]u8 {
    const tri = try glyph_protocol.triangleBytes(allocator);
    defer allocator.free(tri);
    const enc = std.base64.standard.Encoder;
    const b64 = try allocator.alloc(u8, enc.calcSize(tri.len));
    defer allocator.free(b64);
    _ = enc.encode(b64, tri);
    return std.fmt.allocPrint(allocator, "25a1;r;{s};{s}", .{ params, b64 });
}

test "glyph protocol: register stores entry and replies status=0" {
    GlyphTestSink.reset();
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.sink = .{ .on_write_pty = GlyphTestSink.write };
    const body = try glyphRegisterBody(std.testing.allocator, "cp=E100;upm=2048;width=2");
    defer std.testing.allocator.free(body);
    s.onApc(body);
    try std.testing.expect(s.glyphs.contains(0xE100));
    const e = s.glyphs.get(0xE100).?;
    try std.testing.expectEqual(@as(u16, 2048), e.upm);
    try std.testing.expectEqual(@as(u8, 2), e.width);
    try std.testing.expectEqualStrings("\x1b_25a1;r;cp=e100;status=0\x1b\\", GlyphTestSink.got());
    try std.testing.expect(s.dirty);
}

test "glyph protocol: colrv0 register stores fmt; broken container rejected" {
    GlyphTestSink.reset();
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.sink = .{ .on_write_pty = GlyphTestSink.write };
    const a = std.testing.allocator;
    const tri = try glyph_protocol.triangleBytes(a);
    defer a.free(tri);
    const container = try glyph_protocol.colrContainerBytes(a, &.{tri}, &.{
        .{ .glyph = 0, .palette = glyph_protocol.PALETTE_FOREGROUND },
    }, &.{});
    defer a.free(container);
    const enc = std.base64.standard.Encoder;
    const b64 = try a.alloc(u8, enc.calcSize(container.len));
    defer a.free(b64);
    _ = enc.encode(b64, container);
    const body = try std.fmt.allocPrint(a, "25a1;r;cp=E100;fmt=colrv0;{s}", .{b64});
    defer a.free(body);
    s.onApc(body);
    try std.testing.expect(s.glyphs.contains(0xE100));
    try std.testing.expectEqual(glyph_protocol.Format.colrv0, s.glyphs.get(0xE100).?.fmt);
    try std.testing.expectEqualStrings("\x1b_25a1;r;cp=e100;status=0\x1b\\", GlyphTestSink.got());

    // A bare glyf record under fmt=colrv0 is not a container.
    GlyphTestSink.reset();
    const tri_b64 = try a.alloc(u8, enc.calcSize(tri.len));
    defer a.free(tri_b64);
    _ = enc.encode(tri_b64, tri);
    const bad = try std.fmt.allocPrint(a, "25a1;r;cp=E101;fmt=colrv0;{s}", .{tri_b64});
    defer a.free(bad);
    s.onApc(bad);
    try std.testing.expect(!s.glyphs.contains(0xE101));
    try std.testing.expectEqualStrings("\x1b_25a1;r;cp=e101;status=1;reason=malformed_payload\x1b\\", GlyphTestSink.got());
}

test "glyph protocol: reply modes 0 and 2 suppress the success ACK" {
    GlyphTestSink.reset();
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.sink = .{ .on_write_pty = GlyphTestSink.write };
    const silent = try glyphRegisterBody(std.testing.allocator, "cp=E100;reply=0");
    defer std.testing.allocator.free(silent);
    s.onApc(silent);
    try std.testing.expectEqual(@as(usize, 0), GlyphTestSink.captured_len);
    const errs_only = try glyphRegisterBody(std.testing.allocator, "cp=E101;reply=2");
    defer std.testing.allocator.free(errs_only);
    s.onApc(errs_only);
    try std.testing.expectEqual(@as(usize, 0), GlyphTestSink.captured_len);
    try std.testing.expect(s.glyphs.contains(0xE100));
    try std.testing.expect(s.glyphs.contains(0xE101));
    // reply=2 still reports failures.
    const bad = try glyphRegisterBody(std.testing.allocator, "cp=61;reply=2");
    defer std.testing.allocator.free(bad);
    s.onApc(bad);
    try std.testing.expectEqualStrings("\x1b_25a1;r;cp=61;status=1;reason=out_of_namespace\x1b\\", GlyphTestSink.got());
    // ...unless reply=0 suppressed those too.
    GlyphTestSink.reset();
    const bad_silent = try glyphRegisterBody(std.testing.allocator, "cp=61;reply=0");
    defer std.testing.allocator.free(bad_silent);
    s.onApc(bad_silent);
    try std.testing.expectEqual(@as(usize, 0), GlyphTestSink.captured_len);
}

test "glyph protocol: structural rejects — composite, hinted, malformed" {
    GlyphTestSink.reset();
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.sink = .{ .on_write_pty = GlyphTestSink.write };
    // Composite: numberOfContours = -1.
    var comp: [10]u8 = @splat(0);
    std.mem.writeInt(i16, comp[0..2], -1, .big);
    const enc = std.base64.standard.Encoder;
    var b64buf: [32]u8 = undefined;
    const b64 = b64buf[0..enc.calcSize(comp.len)];
    _ = enc.encode(b64, &comp);
    const body = try std.fmt.allocPrint(std.testing.allocator, "25a1;r;cp=E100;{s}", .{b64});
    defer std.testing.allocator.free(body);
    s.onApc(body);
    try std.testing.expect(!s.glyphs.contains(0xE100));
    try std.testing.expectEqualStrings("\x1b_25a1;r;cp=e100;status=1;reason=composite_unsupported\x1b\\", GlyphTestSink.got());
}

test "glyph protocol: support advertises all three formats; clear replies; kitty still dispatches" {
    GlyphTestSink.reset();
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.sink = .{ .on_write_pty = GlyphTestSink.write };
    s.onApc("25a1;s");
    try std.testing.expectEqualStrings("\x1b_25a1;s;fmt=glyf,colrv0,colrv1\x1b\\", GlyphTestSink.got());

    GlyphTestSink.reset();
    const body = try glyphRegisterBody(std.testing.allocator, "cp=E100;reply=0");
    defer std.testing.allocator.free(body);
    s.onApc(body);
    s.onApc("25a1;c;cp=E100");
    try std.testing.expect(!s.glyphs.contains(0xE100));
    try std.testing.expectEqualStrings("\x1b_25a1;c;cp=e100;status=0\x1b\\", GlyphTestSink.got());

    // Clearing an empty slot is still a success.
    GlyphTestSink.reset();
    s.onApc("25a1;c;cp=E100");
    try std.testing.expectEqualStrings("\x1b_25a1;c;cp=e100;status=0\x1b\\", GlyphTestSink.got());

    // Clear-all and the non-PUA clear error.
    GlyphTestSink.reset();
    s.onApc("25a1;c");
    try std.testing.expectEqualStrings("\x1b_25a1;c;status=0\x1b\\", GlyphTestSink.got());
    GlyphTestSink.reset();
    s.onApc("25a1;c;cp=61");
    try std.testing.expectEqualStrings("\x1b_25a1;c;status=1;reason=out_of_namespace\x1b\\", GlyphTestSink.got());

    // A kitty APC must still take its own path.
    GlyphTestSink.reset();
    s.onApc("Gi=42,a=q");
    try std.testing.expectEqualStrings("\x1b_Gi=42;OK\x1b\\", GlyphTestSink.got());
}

test "glyph protocol: mux mirror stays silent on register/clear, daemon defers q" {
    GlyphTestSink.reset();
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.sink = .{ .on_write_pty = GlyphTestSink.write };
    // Mirror: respond() is muted but the glossary still applies —
    // both Screens run the same events.
    s.mute_responses = true;
    const body = try glyphRegisterBody(std.testing.allocator, "cp=E100");
    defer std.testing.allocator.free(body);
    s.onApc(body);
    try std.testing.expect(s.glyphs.contains(0xE100));
    s.onApc("25a1;c;cp=E100");
    s.onApc("25a1;s");
    try std.testing.expectEqual(@as(usize, 0), GlyphTestSink.captured_len);

    // Daemon side: defer_gui_queries leaves q unanswered there.
    s.mute_responses = false;
    s.defer_gui_queries = true;
    s.onApc("25a1;q;cp=E100");
    try std.testing.expectEqual(@as(usize, 0), GlyphTestSink.captured_len);
}

test "glyph protocol: mirror answers q via respondForce with coverage bits" {
    GlyphTestSink.reset();
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.sink = .{ .on_write_pty = GlyphTestSink.write, .on_glyph_coverage = GlyphTestSink.coverage };
    // Mirror config: muted for protocol replies, but q is GUI-owned.
    s.mute_responses = true;

    s.onApc("25a1;q;cp=E100");
    try std.testing.expectEqualStrings("\x1b_25a1;q;cp=e100;status=\x1b\\", GlyphTestSink.got());
    try std.testing.expectEqual(@as(usize, 1), GlyphTestSink.coverage_queries);

    GlyphTestSink.reset();
    const body = try glyphRegisterBody(std.testing.allocator, "cp=E100;reply=0");
    defer std.testing.allocator.free(body);
    s.onApc(body);
    GlyphTestSink.coverage_answer = true;
    s.onApc("25a1;q;cp=E100");
    try std.testing.expectEqualStrings("\x1b_25a1;q;cp=e100;status=system,glossary\x1b\\", GlyphTestSink.got());
}

test "glyph protocol: RIS and alt-screen leave the glossary intact" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    const body = try glyphRegisterBody(std.testing.allocator, "cp=E100;reply=0");
    defer std.testing.allocator.free(body);
    s.onApc(body);
    try std.testing.expect(s.glyphs.contains(0xE100));
    // Alt-screen round trip.
    var csi = Event.Csi{};
    csi.private = '?';
    csi.params[0] = 1049;
    csi.n_params = 1;
    csi.final = 'h';
    s.csi(csi);
    try std.testing.expect(s.glyphs.contains(0xE100));
    csi.final = 'l';
    s.csi(csi);
    try std.testing.expect(s.glyphs.contains(0xE100));
    // RIS is a factory reset for everything EXCEPT the glossary
    // (Rio parity — only `c` clears it).
    s.fullReset();
    try std.testing.expect(s.glyphs.contains(0xE100));
}

test "glyph protocol: oversized payload rejected via the full APC path" {
    GlyphTestSink.reset();
    const a = std.testing.allocator;
    var pool = try Pool.init(a);
    defer pool.deinit();
    var s = try Screen.init(a, &pool, 10, 3);
    defer s.deinit();
    s.sink = .{ .on_write_pty = GlyphTestSink.write };
    const big = try a.alloc(u8, glyph_protocol.MAX_PAYLOAD_BYTES + 1);
    defer a.free(big);
    @memset(big, 0);
    const enc = std.base64.standard.Encoder;
    const b64 = try a.alloc(u8, enc.calcSize(big.len));
    defer a.free(b64);
    _ = enc.encode(b64, big);
    const body = try std.fmt.allocPrint(a, "25a1;r;cp=E100;{s}", .{b64});
    defer a.free(body);
    s.onApc(body);
    try std.testing.expect(!s.glyphs.contains(0xE100));
    try std.testing.expectEqualStrings("\x1b_25a1;r;cp=e100;status=1;reason=payload_too_large\x1b\\", GlyphTestSink.got());
}

test "RIS resets charset state" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
    defer s.deinit();
    // ESC ( 0 — G0 to dec_graphics.
    s.escFinal(.{
        .intermediates = .{ '(', 0, 0, 0 },
        .n_intermediates = 1,
        .final = '0',
    });
    try std.testing.expectEqual(Screen.Charset.dec_graphics, s.charset_g0);
    s.fullReset();
    try std.testing.expectEqual(Screen.Charset.ascii, s.charset_g0);
}

test "tab_stops resize keeps existing on shrink, pads on grow" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 2);
    defer s.deinit();
    // Default: stop at 8.
    try std.testing.expect(s.tab_stops.items[8]);
    // Add a custom stop at col 3.
    s.tab_stops.items[3] = true;
    // Shrink to 5 — col 3 stop preserved, col 8 dropped.
    try s.resize(5, 2);
    try std.testing.expect(s.tab_stops.items[3]);
    try std.testing.expectEqual(@as(usize, 5), s.tab_stops.items.len);
    // Grow to 17 — old stops kept, default stops at 8 and 16 added.
    try s.resize(17, 2);
    try std.testing.expect(s.tab_stops.items[3]);
    try std.testing.expect(s.tab_stops.items[8]);
    try std.testing.expect(s.tab_stops.items[16]);
}

test "clearAndScrollback wipes screen + ring + cursor home" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 2);
    defer s.deinit();
    inline for ("hello") |ch| s.printCp(ch);
    s.execute('\r');
    s.execute('\n');
    inline for ("world") |ch| s.printCp(ch);
    s.execute('\r');
    s.execute('\n');
    inline for ("x") |ch| s.printCp(ch);
    try std.testing.expect(s.scrollbackCount() > 0);
    s.clearAndScrollback();
    try std.testing.expectEqual(@as(u32, 0), s.scrollbackCount());
    try std.testing.expectEqual(@as(u16, 0), s.row);
    try std.testing.expectEqual(@as(u16, 0), s.col);
    try std.testing.expectEqual(@as(u32, 0), s.cellAt(0, 0).rune);
}

test "SGR 4:3 sets curly underline" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
    defer s.deinit();
    // `\e[4:3m` — curly underline via colon-separated SGR.
    var csi = Event.Csi{};
    csi.params[0] = 4;
    csi.params[1] = 3;
    csi.setSub(1, true);
    csi.n_params = 2;
    csi.final = 'm';
    s.csi(csi);
    s.printCp('x');
    const e = pool.get(s.cellAt(0, 0).style_ref);
    try std.testing.expect(e.attrs.curly_underline);
    try std.testing.expect(!e.attrs.underline);
}

test "SGR 4;3 sets underline AND italic (semicolon — separate params)" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
    defer s.deinit();
    // `\e[4;3m` — two independent SGR params: 4 (underline) + 3 (italic).
    var csi = Event.Csi{};
    csi.params[0] = 4;
    csi.params[1] = 3;
    // is_sub[] all false — params separated by ';' in input.
    csi.n_params = 2;
    csi.final = 'm';
    s.csi(csi);
    s.printCp('x');
    const e = pool.get(s.cellAt(0, 0).style_ref);
    try std.testing.expect(e.attrs.underline);
    try std.testing.expect(e.attrs.italic);
    try std.testing.expect(!e.attrs.curly_underline);
}

test "OSC 22: pointer shape sink fires" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
    defer s.deinit();

    const Spy = struct {
        var got: [32]u8 = undefined;
        var got_len: usize = 0;
        fn cb(_: ?*anyopaque, name: []const u8) void {
            const n = @min(name.len, got.len);
            @memcpy(got[0..n], name[0..n]);
            got_len = n;
        }
    };
    Spy.got_len = 0;
    s.sink.on_pointer_shape = Spy.cb;
    s.onOsc("22;hand2");
    try std.testing.expectEqualStrings("hand2", Spy.got[0..Spy.got_len]);
}

test "title stack (CSI 22/23 t) push + pop" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 1);
    defer s.deinit();

    const Spy = struct {
        var got: [64]u8 = undefined;
        var got_len: usize = 0;
        fn cb(_: ?*anyopaque, t: []const u8) void {
            const n = @min(t.len, got.len);
            @memcpy(got[0..n], t[0..n]);
            got_len = n;
        }
    };
    s.sink.on_title = Spy.cb;

    // OSC 0 ; first
    s.onOsc("0;first");
    try std.testing.expectEqualStrings("first", Spy.got[0..Spy.got_len]);
    // Push.
    var push = Event.Csi{};
    push.params[0] = 22;
    push.n_params = 1;
    push.final = 't';
    s.csi(push);
    // OSC 0 ; second
    s.onOsc("0;second");
    try std.testing.expectEqualStrings("second", Spy.got[0..Spy.got_len]);
    // Pop — should restore "first".
    Spy.got_len = 0;
    var pop = Event.Csi{};
    pop.params[0] = 23;
    pop.n_params = 1;
    pop.final = 't';
    s.csi(pop);
    try std.testing.expectEqualStrings("first", Spy.got[0..Spy.got_len]);
}

test "LNM (CSI 20 h): LF carries an implicit CR" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.printCp('a');
    s.printCp('b');
    // Default mode (LNM off): bare LF moves down but col stays.
    s.execute(0x0A);
    try std.testing.expectEqual(@as(u16, 1), s.row);
    try std.testing.expectEqual(@as(u16, 2), s.col);

    // Reset, enable LNM (CSI 20 h).
    s.fullReset();
    s.printCp('a');
    s.printCp('b');
    var csi = Event.Csi{};
    csi.params[0] = 20;
    csi.n_params = 1;
    csi.final = 'h';
    s.csi(csi);
    s.execute(0x0A);
    try std.testing.expectEqual(@as(u16, 1), s.row);
    try std.testing.expectEqual(@as(u16, 0), s.col); // CR happened too
}

test "IRM shifts cells right" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
    defer s.deinit();
    inline for ("abcd") |ch| s.printCp(ch);
    s.col = 1;
    // CSI 4 h — insert mode on.
    var csi = Event.Csi{};
    csi.params[0] = 4;
    csi.n_params = 1;
    csi.final = 'h';
    s.csi(csi);
    s.printCp('X');
    try std.testing.expectEqual(@as(u32, 'a'), s.cellAt(0, 0).rune);
    try std.testing.expectEqual(@as(u32, 'X'), s.cellAt(0, 1).rune);
    try std.testing.expectEqual(@as(u32, 'b'), s.cellAt(0, 2).rune);
    try std.testing.expectEqual(@as(u32, 'c'), s.cellAt(0, 3).rune);
    // 'd' shifted off the right edge.
}

test "parseColor handles rgb: and #RRGGBB" {
    const r1 = Screen.parseColor("rgb:ff/00/80").?;
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), r1[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), r1[1], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), r1[2], 0.01);
    const r2 = Screen.parseColor("#ff0080").?;
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), r2[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), r2[2], 0.01);
    // 4-hex form.
    const r3 = Screen.parseColor("rgb:ffff/0000/8080").?;
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), r3[0], 0.001);
    // Bad input.
    try std.testing.expect(Screen.parseColor("not a color") == null);
}

test "OSC 133 ; A records prompt mark with line ID" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 3);
    defer s.deinit();
    s.row = 1;
    const id1 = s.active[1].id;
    s.onOsc("133;A");
    try std.testing.expectEqual(@as(u16, 1), s.prompt_marks_len);
    try std.testing.expectEqual(id1, s.prompt_marks[0]);
    s.row = 2;
    const id2 = s.active[2].id;
    s.onOsc("133;A");
    try std.testing.expectEqual(@as(u16, 2), s.prompt_marks_len);
    try std.testing.expectEqual(id2, s.prompt_marks[1]);

    // Mark survives scrolling: scroll once, the row at id2 is now at
    // row 1 (or in scrollback), but rowForLineId resolves both.
    s.scrollUp(1);
    const r1 = s.rowForLineId(id1);
    const r2 = s.rowForLineId(id2);
    try std.testing.expect(r1 != null);
    try std.testing.expect(r2 != null);
}

fn testCsiPrivate(s: *Screen, comptime n_params: usize, params: [n_params]u16, final: u8) void {
    var csi = Event.Csi{};
    inline for (params, 0..) |p, i| csi.params[i] = p;
    csi.n_params = n_params;
    csi.private = '?';
    csi.final = final;
    s.apply(.{ .csi = csi });
}

test "mode 2048: report on set and on every resize" {
    const Cap = struct {
        var buf: [128]u8 = undefined;
        var len: usize = 0;
        fn write(_: ?*anyopaque, bytes: []const u8) void {
            const n = @min(bytes.len, buf.len - len);
            @memcpy(buf[len .. len + n], bytes[0..n]);
            len += n;
        }
    };
    Cap.len = 0;

    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.sink = .{ .on_write_pty = Cap.write };

    // Enable → immediate report. Pixel fields 0 (no cell metrics).
    testCsiPrivate(s, 1, .{2048}, 'h');
    try std.testing.expectEqualStrings("\x1b[48;3;10;0;0t", Cap.buf[0..Cap.len]);

    // Resize with known cell metrics → report includes pixels.
    Cap.len = 0;
    s.cell_pixel_w = 8;
    s.cell_pixel_h = 16;
    try s.resize(8, 2);
    try std.testing.expectEqualStrings("\x1b[48;2;8;32;64t", Cap.buf[0..Cap.len]);

    // DECRQM sees it set; reset stops the reports.
    Cap.len = 0;
    var rqm = Event.Csi{};
    rqm.params[0] = 2048;
    rqm.n_params = 1;
    rqm.private = '?';
    rqm.intermediates[0] = '$';
    rqm.n_intermediates = 1;
    rqm.final = 'p';
    s.apply(.{ .csi = rqm });
    try std.testing.expectEqualStrings("\x1b[?2048;1$y", Cap.buf[0..Cap.len]);
    Cap.len = 0;
    testCsiPrivate(s, 1, .{2048}, 'l');
    try s.resize(10, 3);
    try std.testing.expectEqual(@as(usize, 0), Cap.len);
}

test "mode 2027 reports permanently set; 996/997/2031 color scheme" {
    const Cap = struct {
        var buf: [128]u8 = undefined;
        var len: usize = 0;
        fn write(_: ?*anyopaque, bytes: []const u8) void {
            const n = @min(bytes.len, buf.len - len);
            @memcpy(buf[len .. len + n], bytes[0..n]);
            len += n;
        }
    };
    Cap.len = 0;

    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.sink = .{ .on_write_pty = Cap.write };

    // 2027 — always-on clustering, DECRPM 3.
    var rqm = Event.Csi{};
    rqm.params[0] = 2027;
    rqm.n_params = 1;
    rqm.private = '?';
    rqm.intermediates[0] = '$';
    rqm.n_intermediates = 1;
    rqm.final = 'p';
    s.apply(.{ .csi = rqm });
    try std.testing.expectEqualStrings("\x1b[?2027;3$y", Cap.buf[0..Cap.len]);

    // DSR ?996 — dark by default, light after the GUI pushes.
    Cap.len = 0;
    testCsiPrivate(s, 1, .{996}, 'n');
    try std.testing.expectEqualStrings("\x1b[?997;1n", Cap.buf[0..Cap.len]);
    Cap.len = 0;
    s.color_scheme_dark = false;
    testCsiPrivate(s, 1, .{996}, 'n');
    try std.testing.expectEqualStrings("\x1b[?997;2n", Cap.buf[0..Cap.len]);

    // Mode 2031: unsolicited report only when subscribed AND flipped.
    Cap.len = 0;
    s.notifyColorScheme(true); // flip, but mode off → silent
    try std.testing.expectEqual(@as(usize, 0), Cap.len);
    testCsiPrivate(s, 1, .{2031}, 'h');
    s.notifyColorScheme(true); // no flip → silent
    try std.testing.expectEqual(@as(usize, 0), Cap.len);
    s.notifyColorScheme(false); // flip → report
    try std.testing.expectEqualStrings("\x1b[?997;2n", Cap.buf[0..Cap.len]);
}

test "mux mirror: mute_responses silences queries, GUI-owned paths still answer" {
    const Cap = struct {
        var buf: [128]u8 = undefined;
        var len: usize = 0;
        fn write(_: ?*anyopaque, bytes: []const u8) void {
            const n = @min(bytes.len, buf.len - len);
            @memcpy(buf[len .. len + n], bytes[0..n]);
            len += n;
        }
    };
    Cap.len = 0;

    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.sink = .{ .on_write_pty = Cap.write };
    s.mute_responses = true;

    // DSR 6 (cursor) and DA are answered by the daemon — the mirror
    // must stay silent or the app sees every reply twice.
    var dsr6 = Event.Csi{};
    dsr6.params[0] = 6;
    dsr6.n_params = 1;
    dsr6.final = 'n';
    s.apply(.{ .csi = dsr6 });
    var da = Event.Csi{};
    da.final = 'c';
    s.apply(.{ .csi = da });
    try std.testing.expectEqual(@as(usize, 0), Cap.len);

    // GUI-owned replies bypass the mute: ?996 and the OSC 52 deny.
    testCsiPrivate(s, 1, .{996}, 'n');
    try std.testing.expectEqualStrings("\x1b[?997;1n", Cap.buf[0..Cap.len]);
    Cap.len = 0;
    s.onOsc("52;c;?");
    try std.testing.expectEqualStrings("\x1b]52;c;\x1b\\", Cap.buf[0..Cap.len]);

    // Daemon side: defer_gui_queries leaves both unanswered there.
    Cap.len = 0;
    s.mute_responses = false;
    s.defer_gui_queries = true;
    testCsiPrivate(s, 1, .{996}, 'n');
    s.onOsc("52;c;?");
    try std.testing.expectEqual(@as(usize, 0), Cap.len);
}

test "a title that is not UTF-8 becomes text" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 1);
    defer s.deinit();
    s.onOsc("2;~/caf\xe9");
    try std.testing.expectEqualStrings("~/caf?", s.last_title.?);
    s.onOsc("2;~/caf\u{e9}");
    try std.testing.expectEqualStrings("~/caf\u{e9}", s.last_title.?);
    s.onOsc("2;");
    try std.testing.expectEqualStrings("", s.last_title.?);
}

test "OSC 99: a title over the limit is cut between characters" {
    const Sink = struct {
        var len: usize = 0;
        var valid = false;
        fn notify(_: ?*anyopaque, ev: Screen.NotificationEvent) void {
            len = ev.title.len;
            valid = std.unicode.utf8ValidateSlice(ev.title);
        }
    };
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 1);
    defer s.deinit();
    s.sink = .{ .on_notification = Sink.notify };
    s.onOsc("99;;" ++ comptime repeat("\u{20ac}", 300));
    try std.testing.expectEqual(@as(usize, 510), Sink.len);
    try std.testing.expect(Sink.valid);
}

test "OSC 99 kitty notifications: chunked title+body, base64, id switch" {
    const TestSink = struct {
        var last: Screen.NotificationEvent = .{};
        var title_buf: [128]u8 = undefined;
        var body_buf: [128]u8 = undefined;
        var buttons_buf: [128]u8 = undefined;
        var icon_buf: [128]u8 = undefined;
        var fired: u32 = 0;
        fn notify(_: ?*anyopaque, ev: Screen.NotificationEvent) void {
            // Slices are borrowed; copy what assertions need.
            last = ev;
            @memcpy(title_buf[0..ev.title.len], ev.title);
            last.title = title_buf[0..ev.title.len];
            @memcpy(body_buf[0..ev.body.len], ev.body);
            last.body = body_buf[0..ev.body.len];
            @memcpy(buttons_buf[0..ev.buttons_raw.len], ev.buttons_raw);
            last.buttons_raw = buttons_buf[0..ev.buttons_raw.len];
            @memcpy(icon_buf[0..ev.icon_name.len], ev.icon_name);
            last.icon_name = icon_buf[0..ev.icon_name.len];
            fired += 1;
        }
    };
    TestSink.fired = 0;

    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.sink = .{ .on_notification = TestSink.notify };

    // Simple single-chunk: payload is the title.
    s.onOsc("99;;hello");
    try std.testing.expectEqual(@as(u32, 1), TestSink.fired);
    try std.testing.expectEqualStrings("hello", TestSink.last.title);
    try std.testing.expect(!TestSink.last.want_report);
    try std.testing.expect(TestSink.last.want_focus);

    // Chunked: title, then body across two chunks, then done.
    s.onOsc("99;i=x:d=0;Build");
    try std.testing.expectEqual(@as(u32, 1), TestSink.fired); // not yet
    s.onOsc("99;i=x:d=0:p=body;part1 ");
    s.onOsc("99;i=x:p=body;part2");
    try std.testing.expectEqual(@as(u32, 2), TestSink.fired);
    try std.testing.expectEqualStrings("Build", TestSink.last.title);
    try std.testing.expectEqualStrings("part1 part2", TestSink.last.body);
    try std.testing.expectEqualStrings("x", TestSink.last.id);

    // base64 payload (e=1): "aGk=" → "hi".
    s.onOsc("99;e=1;aGk=");
    try std.testing.expectEqualStrings("hi", TestSink.last.title);

    // A new identifier discards an unfinished accumulation.
    s.onOsc("99;i=a:d=0;stale");
    s.onOsc("99;i=b;fresh");
    try std.testing.expectEqualStrings("fresh", TestSink.last.title);
}

test "OSC 99: buttons, icon, urgency, actions, occasion, close, query" {
    const TestSink = struct {
        var last: Screen.NotificationEvent = .{};
        var buttons_buf: [128]u8 = undefined;
        var icon_name_buf: [128]u8 = undefined;
        var icon_data_buf: [128]u8 = undefined;
        var id_buf: [64]u8 = undefined;
        var fired: u32 = 0;
        fn notify(_: ?*anyopaque, ev: Screen.NotificationEvent) void {
            last = ev;
            @memcpy(buttons_buf[0..ev.buttons_raw.len], ev.buttons_raw);
            last.buttons_raw = buttons_buf[0..ev.buttons_raw.len];
            @memcpy(icon_name_buf[0..ev.icon_name.len], ev.icon_name);
            last.icon_name = icon_name_buf[0..ev.icon_name.len];
            @memcpy(icon_data_buf[0..ev.icon_data.len], ev.icon_data);
            last.icon_data = icon_data_buf[0..ev.icon_data.len];
            @memcpy(id_buf[0..ev.id.len], ev.id);
            last.id = id_buf[0..ev.id.len];
            fired += 1;
        }
        var resp: [256]u8 = undefined;
        var resp_len: usize = 0;
        fn write(_: ?*anyopaque, bytes: []const u8) void {
            const n = @min(bytes.len, resp.len - resp_len);
            @memcpy(resp[resp_len .. resp_len + n], bytes[0..n]);
            resp_len += n;
        }
    };
    TestSink.fired = 0;
    TestSink.resp_len = 0;

    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.sink = .{ .on_notification = TestSink.notify, .on_write_pty = TestSink.write };

    // Buttons (U+2028 separated), urgency, report action, occasion,
    // icon name (n= is base64: "ZGlhbG9nLXdhcm5pbmc=" = dialog-warning).
    s.onOsc("99;i=n1:d=0:u=2:a=report:o=unfocused:n=ZGlhbG9nLXdhcm5pbmc=;Disk alert");
    s.onOsc("99;i=n1:p=buttons;Retry\xe2\x80\xa8Ignore");
    try std.testing.expectEqual(@as(u32, 1), TestSink.fired);
    try std.testing.expectEqualStrings("Retry\xe2\x80\xa8Ignore", TestSink.last.buttons_raw);
    try std.testing.expectEqualStrings("dialog-warning", TestSink.last.icon_name);
    try std.testing.expectEqual(@as(?u8, 2), TestSink.last.urgency);
    try std.testing.expect(TestSink.last.want_report);
    try std.testing.expectEqual(Screen.NotificationEvent.Occasion.unfocused, TestSink.last.occasion);

    // Icon image payload (p=icon, base64).
    s.onOsc("99;i=n2:d=0:p=icon:e=1;UE5HIQ==");
    s.onOsc("99;i=n2;t");
    try std.testing.expectEqualStrings("PNG!", TestSink.last.icon_data);

    // -focus negation.
    s.onOsc("99;a=-focus;nofocus");
    try std.testing.expect(!TestSink.last.want_focus);

    // p=close fires a close event with the sanitized id.
    s.onOsc("99;i=ab\x07cd:p=close;");
    try std.testing.expect(TestSink.last.close);
    try std.testing.expectEqualStrings("abcd", TestSink.last.id);

    // p=? capability query gets a reply that omits c= (no close
    // feedback through GNotification) and echoes the id.
    s.onOsc("99;i=q1:p=?;");
    const resp = TestSink.resp[0..TestSink.resp_len];
    try std.testing.expect(std.mem.startsWith(u8, resp, "\x1b]99;i=q1:p=?;"));
    try std.testing.expect(std.mem.indexOf(u8, resp, "p=title,body,buttons,icon,close") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "c=") == null);

    // p=alive is unsupported — ignored without a crash.
    s.onOsc("99;i=q2:p=alive;");
}

test "OSC 4 multi-pair set + bare OSC 104/111 reset" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();

    // pywal-style: two pairs in one OSC 4.
    s.onOsc("4;1;#102030;2;#405060");
    try std.testing.expectEqual([3]u8{ 0x10, 0x20, 0x30 }, s.palette[1]);
    try std.testing.expectEqual([3]u8{ 0x40, 0x50, 0x60 }, s.palette[2]);

    // Multi-index 104 resets only the named entries.
    s.onOsc("104;1;2");
    try std.testing.expectEqual(palette_default_256[1], s.palette[1]);
    try std.testing.expectEqual(palette_default_256[2], s.palette[2]);

    // Bare "104" (no semicolon at all) resets everything.
    s.onOsc("4;3;#0a0b0c");
    s.onOsc("104");
    try std.testing.expectEqual(palette_default_256[3], s.palette[3]);

    // Bare "111" restores the configured bg.
    s.configured_bg = .{ 0.5, 0.5, 0.5, 1.0 };
    s.default_bg = .{ 0.0, 0.0, 0.0, 1.0 };
    s.onOsc("111");
    try std.testing.expectEqual(@as(f32, 0.5), s.default_bg[0]);
}

test "OSC 52 read: denied by default with empty reply, sink fired when allowed" {
    const TestSink = struct {
        var captured: [64]u8 = undefined;
        var captured_len: usize = 0;
        var get_fired: ?u8 = null;
        fn write(_: ?*anyopaque, bytes: []const u8) void {
            const n = @min(bytes.len, captured.len - captured_len);
            @memcpy(captured[captured_len .. captured_len + n], bytes[0..n]);
            captured_len += n;
        }
        fn get(_: ?*anyopaque, selection: u8) void {
            get_fired = selection;
        }
    };
    TestSink.captured_len = 0;
    TestSink.get_fired = null;

    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.sink = .{ .on_write_pty = TestSink.write, .on_clipboard_get = TestSink.get };

    // Default: denied → immediate empty reply, no sink call.
    s.onOsc("52;c;?");
    try std.testing.expectEqualStrings("\x1b]52;c;\x1b\\", TestSink.captured[0..TestSink.captured_len]);
    try std.testing.expectEqual(@as(?u8, null), TestSink.get_fired);

    // Allowed: sink fires with the selection, no synchronous reply.
    TestSink.captured_len = 0;
    s.allow_clipboard_read = true;
    s.onOsc("52;p;?");
    try std.testing.expectEqual(@as(usize, 0), TestSink.captured_len);
    try std.testing.expectEqual(@as(?u8, 'p'), TestSink.get_fired);

    // Write path is unaffected by the gate (handled by clipboard_set).
    s.onOsc("52;c;aGVsbG8=");
}

test "OSC 133 C/D bounds the last-command-output zone" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 4);
    defer s.deinit();

    const nl = struct {
        fn go(scr: *Screen) void {
            scr.apply(.{ .execute = '\n' });
            scr.apply(.{ .execute = '\r' });
        }
    }.go;

    // Prompt + command echo on row 0; output starts row 1.
    s.onOsc("133;A");
    for ("$ ls") |b| s.printCp(b);
    nl(s);
    s.onOsc("133;C");
    for ("file1") |b| s.printCp(b);
    nl(s);
    for ("file2") |b| s.printCp(b);
    nl(s);
    s.onOsc("133;D;3");

    try std.testing.expect(s.lastCommandOutputAvailable());
    try std.testing.expectEqual(@as(i32, 3), s.last_cmd_exit);
    const out = (try s.extractLastCommandOutput(std.testing.allocator)).?;
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("file1\nfile2\n", out);

    // Zone survives scrolling into scrollback.
    var k: u32 = 0;
    while (k < 6) : (k += 1) s.scrollUp(1);
    const out2 = (try s.extractLastCommandOutput(std.testing.allocator)).?;
    defer std.testing.allocator.free(out2);
    try std.testing.expectEqualStrings("file1\nfile2\n", out2);

    // D without a preceding C records nothing new.
    s.onOsc("133;D;0");
    try std.testing.expectEqual(@as(i32, 3), s.last_cmd_exit);

    // Empty zone (C immediately followed by D on the same row) is
    // not "available".
    s.onOsc("133;C");
    s.onOsc("133;D;0");
    try std.testing.expect(!s.lastCommandOutputAvailable());
}

test "OSC 133 D on the alt screen still signals command completion" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 4);
    defer s.deinit();

    // Command starts on the main screen, TUI enters the alt screen and
    // dies without leaving it; the shell prompt (with D) lands on alt.
    s.onOsc("133;A");
    s.onOsc("133;C");
    const seq_before = s.cmd_completion_seq;
    s.toggleAltScreen(true);
    s.onOsc("133;D;137");
    try std.testing.expectEqual(seq_before + 1, s.cmd_completion_seq);
    try std.testing.expectEqual(@as(i32, 137), s.last_cmd_exit);
    try std.testing.expectEqual(@as(u64, 0), s.pending_output_start_id);
    try std.testing.expect(!s.pending_output_awaits_nl);

    // A stray alt-screen D with no open C does NOT fabricate one.
    s.onOsc("133;D;0");
    try std.testing.expectEqual(seq_before + 1, s.cmd_completion_seq);
    try std.testing.expectEqual(@as(i32, 137), s.last_cmd_exit);
}

test "OSC 133 mid-line C (bash DEBUG trap) excludes the command echo" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 20, 4);
    defer s.deinit();

    const nl = struct {
        fn go(scr: *Screen) void {
            scr.apply(.{ .execute = '\n' });
            scr.apply(.{ .execute = '\r' });
        }
    }.go;

    // bash: C fires from the DEBUG trap BEFORE the accept-line
    // newline reaches the terminal — cursor still at the end of the
    // echoed command. The zone must start on the NEXT line.
    s.onOsc("133;A");
    for ("$ echo hi") |b| s.printCp(b);
    s.onOsc("133;C");
    nl(s);
    for ("hi") |b| s.printCp(b);
    nl(s);
    s.onOsc("133;D;0");

    const out = (try s.extractLastCommandOutput(std.testing.allocator)).?;
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("hi\n", out);

    // Mid-line C, no output at all: empty zone, exit code preserved.
    for ("$ false") |b| s.printCp(b);
    s.onOsc("133;C");
    nl(s);
    s.onOsc("133;D;1");
    try std.testing.expectEqual(@as(i32, 1), s.last_cmd_exit);
    const empty = (try s.extractLastCommandOutput(std.testing.allocator)).?;
    defer std.testing.allocator.free(empty);
    try std.testing.expectEqualStrings("", empty);
}

test "command-zone ring: membership, selection, fast row lookup" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 4);
    defer s.deinit();

    const nl = struct {
        fn go(scr: *Screen) void {
            scr.apply(.{ .execute = '\n' });
            scr.apply(.{ .execute = '\r' });
        }
    }.go;

    // Two commands: first fails (exit 1), second succeeds.
    s.onOsc("133;A");
    for ("$ a") |b| s.printCp(b);
    nl(s);
    s.onOsc("133;C");
    for ("boom") |b| s.printCp(b);
    nl(s);
    s.onOsc("133;D;1");
    s.onOsc("133;A");
    for ("$ b") |b| s.printCp(b);
    nl(s);
    s.onOsc("133;C");
    for ("ok") |b| s.printCp(b);
    nl(s);
    s.onOsc("133;D;0");

    try std.testing.expectEqual(@as(u16, 2), s.cmd_zones_len);
    // Newest-first iteration.
    try std.testing.expectEqual(@as(i32, 0), s.cmdZone(0).?.exit);
    try std.testing.expectEqual(@as(i32, 1), s.cmdZone(1).?.exit);
    try std.testing.expect(s.cmdZone(2) == null);

    // The screen scrolled once while printing, so "boom" sits at
    // display row 0; it belongs to the failed zone.
    const z = s.cmdZoneContainingDisplayRow(0).?;
    try std.testing.expectEqual(@as(i32, 1), z.exit);
    try std.testing.expectEqual(@as(i32, 0), z.start_row);
    try std.testing.expectEqual(@as(i32, 1), z.end_row);

    // Click-select primes a line-wise selection over the zone.
    try std.testing.expect(s.selectCmdZoneAt(0));
    try std.testing.expectEqual(@import("selection.zig").Mode.line_select, s.selection.mode);
    const text = try s.extractSelection(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "boom") != null);

    // The "$ b" prompt row between the two zones resolves to null.
    try std.testing.expect(s.cmdZoneContainingDisplayRow(1) == null);

    // Fast lookup agrees with the linear walk after scrolling the
    // zones into scrollback.
    var k: u32 = 0;
    while (k < 6) : (k += 1) s.scrollUp(1);
    const fail_z = s.cmdZone(1).?;
    try std.testing.expectEqual(
        s.rowForLineId(fail_z.start_id),
        s.rowForLineIdFast(fail_z.start_id),
    );
}

test "jumpPrevPrompt scrolls into scrollback" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 3);
    defer s.deinit();
    // Record a mark at row 0, then scroll lots so it's in scrollback.
    s.row = 0;
    s.onOsc("133;A");
    var k: u32 = 0;
    while (k < 10) : (k += 1) s.scrollUp(1);
    try std.testing.expectEqual(@as(u32, 0), s.view_offset);
    const off = s.jumpPrevPrompt();
    try std.testing.expect(off != null);
    try std.testing.expect(s.view_offset > 0);
}

test "XTMODKEYS sets modify_other_keys level" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
    defer s.deinit();
    var csi = Event.Csi{};
    csi.private = '>';
    csi.params[0] = 4;
    csi.params[1] = 1;
    csi.n_params = 2;
    csi.final = 'm';
    s.csi(csi);
    try std.testing.expectEqual(@as(u8, 1), s.modify_other_keys);
    csi.params[1] = 2;
    s.csi(csi);
    try std.testing.expectEqual(@as(u8, 2), s.modify_other_keys);
}

test "DA1 advertises sixel + color" {
    const TestSink = struct {
        var captured: [64]u8 = undefined;
        var captured_len: usize = 0;
        fn write(_: ?*anyopaque, bytes: []const u8) void {
            const n = @min(bytes.len, captured.len - captured_len);
            @memcpy(captured[captured_len .. captured_len + n], bytes[0..n]);
            captured_len += n;
        }
    };
    TestSink.captured_len = 0;

    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
    defer s.deinit();
    s.sink = .{ .on_write_pty = TestSink.write };
    var csi = Event.Csi{};
    csi.final = 'c';
    s.csi(csi);
    try std.testing.expectEqualStrings("\x1b[?62;4;22c", TestSink.captured[0..TestSink.captured_len]);
}

test "clearScrollbackOnly wipes ring without disturbing visible screen" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 2);
    defer s.deinit();

    // Push enough content to populate scrollback + leave content
    // visible: rows=2, so 4 lines of input → 2 in scrollback, 2 visible.
    for ("aaa") |b| s.printCp(b);
    s.apply(.{ .execute = '\n' });
    s.apply(.{ .execute = '\r' });
    for ("bbb") |b| s.printCp(b);
    s.apply(.{ .execute = '\n' });
    s.apply(.{ .execute = '\r' });
    for ("ccc") |b| s.printCp(b);
    s.apply(.{ .execute = '\n' });
    s.apply(.{ .execute = '\r' });
    for ("ddd") |b| s.printCp(b);

    try std.testing.expect(s.scrollbackCount() > 0);
    s.clearScrollbackOnly();
    try std.testing.expectEqual(@as(u32, 0), s.scrollbackCount());

    // Visible content + cursor should be intact — extractScreen
    // should still see "ccc" and "ddd".
    const text = try s.extractScreen(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("ccc\nddd\n", text);
}

test "OSC 4 sets palette index, OSC 104 resets it" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
    defer s.deinit();
    s.onOsc("4;1;rgb:ff/00/00");
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, s.palette[1]);
    s.onOsc("104;1");
    try std.testing.expectEqual(palette_default_256[1], s.palette[1]);
}

test "OSC color queries report 16-bit rgb specs" {
    const TestSink = struct {
        var captured: [128]u8 = undefined;
        var captured_len: usize = 0;
        fn write(_: ?*anyopaque, bytes: []const u8) void {
            const n = @min(bytes.len, captured.len - captured_len);
            @memcpy(captured[captured_len .. captured_len + n], bytes[0..n]);
            captured_len += n;
        }
    };

    // Each byte is duplicated into the high half, so 0xff -> 0xffff,
    // 0x80 -> 0x8080, 0x00 -> 0x0000.
    const cases = [_]struct {
        name: []const u8,
        setup: []const []const u8,
        query: []const u8,
        want: []const u8,
    }{
        .{
            .name = "OSC 4 returns the palette entry",
            .setup = &.{"4;1;rgb:ff/80/00"},
            .query = "4;1;?",
            .want = "\x1b]4;1;rgb:ffff/8080/0000\x1b\\",
        },
        .{
            .name = "OSC 10 returns default_fg",
            .setup = &.{"10;rgb:ff/00/80"},
            .query = "10;?",
            .want = "\x1b]10;rgb:ffff/0000/8080\x1b\\",
        },
        .{
            .name = "OSC 11 returns default_bg",
            .setup = &.{"11;rgb:00/00/00"},
            .query = "11;?",
            .want = "\x1b]11;rgb:0000/0000/0000\x1b\\",
        },
        .{
            // Cursor left at its sentinel (alpha 0 means "use fg"), so
            // the OSC 12 query must report fg rather than a cursor color.
            .name = "OSC 12 falls back to default_fg at the cursor sentinel",
            .setup = &.{ "10;rgb:80/40/20", "112" },
            .query = "12;?",
            .want = "\x1b]12;rgb:8080/4040/2020\x1b\\",
        },
    };

    for (cases) |case| {
        TestSink.captured_len = 0;

        var pool = try Pool.init(std.testing.allocator);
        defer pool.deinit();
        var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
        defer s.deinit();
        s.sink = .{ .on_write_pty = TestSink.write };

        for (case.setup) |osc| s.onOsc(osc);
        s.onOsc(case.query);
        const got = TestSink.captured[0..TestSink.captured_len];
        std.testing.expectEqualStrings(case.want, got) catch |err| {
            std.debug.print("case: {s}\n", .{case.name});
            return err;
        };
    }
}

test "OSC 11 sets default_bg, OSC 111 resets" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
    defer s.deinit();
    s.onOsc("11;rgb:ff/00/80");
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), s.default_bg[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), s.default_bg[1], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), s.default_bg[2], 0.01);
    s.onOsc("111;");
    try std.testing.expectApproxEqAbs(@as(f32, 0.10), s.default_bg[0], 0.01);
}

test "OSC 777 notify dispatches title+body" {
    const Spy = struct {
        var got_title: [64]u8 = undefined;
        var got_body: [64]u8 = undefined;
        var got_title_len: usize = 0;
        var got_body_len: usize = 0;
        fn cb(_: ?*anyopaque, ev: Screen.NotificationEvent) void {
            const tn = @min(ev.title.len, got_title.len);
            @memcpy(got_title[0..tn], ev.title[0..tn]);
            got_title_len = tn;
            const bn = @min(ev.body.len, got_body.len);
            @memcpy(got_body[0..bn], ev.body[0..bn]);
            got_body_len = bn;
        }
    };
    Spy.got_title_len = 0;
    Spy.got_body_len = 0;

    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 1);
    defer s.deinit();
    s.sink = .{ .on_notification = Spy.cb };
    s.onOsc("777;notify;Hello;World");
    try std.testing.expectEqualStrings("Hello", Spy.got_title[0..Spy.got_title_len]);
    try std.testing.expectEqualStrings("World", Spy.got_body[0..Spy.got_body_len]);
}

test "OSC 9;4 routes to progress, plain OSC 9 stays a notification" {
    const Spy = struct {
        var progress: ?struct { state: u8, percent: u8 } = null;
        var notified: usize = 0;
        fn onProgress(_: ?*anyopaque, state: u8, percent: u8) void {
            progress = .{ .state = state, .percent = percent };
        }
        fn onNotify(_: ?*anyopaque, _: Screen.NotificationEvent) void {
            notified += 1;
        }
    };
    Spy.progress = null;
    Spy.notified = 0;

    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 1);
    defer s.deinit();
    s.sink = .{ .on_progress = Spy.onProgress, .on_notification = Spy.onNotify };

    s.onOsc("9;4;1;7");
    try std.testing.expectEqual(@as(u8, 1), Spy.progress.?.state);
    try std.testing.expectEqual(@as(u8, 7), Spy.progress.?.percent);
    try std.testing.expectEqual(@as(usize, 0), Spy.notified);

    s.onOsc("9;4;2;29"); // error state
    try std.testing.expectEqual(@as(u8, 2), Spy.progress.?.state);

    s.onOsc("9;4;0"); // clear
    try std.testing.expectEqual(@as(u8, 0), Spy.progress.?.state);

    s.onOsc("9;4;1;250"); // out-of-range percent clamps
    try std.testing.expectEqual(@as(u8, 100), Spy.progress.?.percent);

    s.onOsc("9;build done"); // plain message → notification
    try std.testing.expectEqual(@as(usize, 1), Spy.notified);

    s.onOsc("9;4;banana"); // malformed 4; → notification fallback
    try std.testing.expectEqual(@as(usize, 2), Spy.notified);

    s.onOsc("9;4;9;50"); // unknown state → notification fallback
    try std.testing.expectEqual(@as(usize, 3), Spy.notified);
}

test "XTGETTCAP: TN (Terminal Name) returns sketerm-256color" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 1);
    defer s.deinit();

    // Capture writePty output.
    const Spy = struct {
        var got: [256]u8 = undefined;
        var got_len: usize = 0;
        fn cb(_: ?*anyopaque, bytes: []const u8) void {
            const n = @min(bytes.len, got.len - got_len);
            @memcpy(got[got_len .. got_len + n], bytes[0..n]);
            got_len += n;
        }
    };
    Spy.got_len = 0;
    s.sink.on_write_pty = Spy.cb;

    // Hex of "TN" = 544E. Send DCS + q 544E ST.
    var body1 = "544E".*;
    s.onDcs(.{
        .proto = .{
            .params = @as([4]u16, @splat(0)),
            .n_params = 0,
            .intermediates = [_]u8{'+'} ++ @as([3]u8, @splat(0)),
            .n_intermediates = 1,
            .final = 'q',
        },
        .body = &body1,
    });
    // Should reply with `DCS 1 + r 544E=<hex of "sketerm-256color"> ST`.
    const resp = Spy.got[0..Spy.got_len];
    try std.testing.expect(std.mem.startsWith(u8, resp, "\x1bP1+r544E="));
    try std.testing.expect(std.mem.endsWith(u8, resp, "\x1b\\"));
    // Decoded value (between '=' and ST) must be hex of "sketerm-256color".
    const eq_idx = std.mem.indexOfScalar(u8, resp, '=').?;
    const hex_val = resp[eq_idx + 1 .. resp.len - 2];
    var decoded_buf: [64]u8 = undefined;
    const dn = Screen.hexDecode(hex_val, &decoded_buf).?;
    try std.testing.expectEqualStrings("sketerm-256color", decoded_buf[0..dn]);
}

test "XTGETTCAP: unknown cap replies with 0+r" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 1);
    defer s.deinit();
    const Spy = struct {
        var got: [256]u8 = undefined;
        var got_len: usize = 0;
        fn cb(_: ?*anyopaque, bytes: []const u8) void {
            const n = @min(bytes.len, got.len - got_len);
            @memcpy(got[got_len .. got_len + n], bytes[0..n]);
            got_len += n;
        }
    };
    Spy.got_len = 0;
    s.sink.on_write_pty = Spy.cb;

    // Hex of "ZZZ" = 5A5A5A. Unknown cap.
    var body2 = "5A5A5A".*;
    s.onDcs(.{
        .proto = .{
            .params = @as([4]u16, @splat(0)),
            .n_params = 0,
            .intermediates = [_]u8{'+'} ++ @as([3]u8, @splat(0)),
            .n_intermediates = 1,
            .final = 'q',
        },
        .body = &body2,
    });
    const resp = Spy.got[0..Spy.got_len];
    try std.testing.expectEqualStrings("\x1bP0+r5A5A5A\x1b\\", resp);
}

/// Counts replies instead of keeping them: the amplification cases below
/// are about how MANY writes reach the PTY, not what they say.
const ReplyCounter = struct {
    var replies: usize = 0;
    var bytes: usize = 0;
    fn write(_: ?*anyopaque, out: []const u8) void {
        replies += 1;
        bytes += out.len;
    }
    fn reset() void {
        replies = 0;
        bytes = 0;
    }
};

fn sendXtgettcap(s: *Screen, body: []u8) void {
    s.onDcs(.{
        .proto = .{
            .params = @as([4]u16, @splat(0)),
            .n_params = 0,
            .intermediates = [_]u8{'+'} ++ @as([3]u8, @splat(0)),
            .n_intermediates = 1,
            .final = 'q',
        },
        .body = body,
    });
}

test "XTGETTCAP answers at most the cap and never answers an empty field" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 1);
    defer s.deinit();
    s.sink.on_write_pty = ReplyCounter.write;

    // `DCS + q` plus nothing but separators. The DCS body is bounded
    // only by the parser's 16 MiB osc_max, so answering empty fields
    // turned one sequence into millions of writes and allocations inside
    // the daemon's single-threaded poll loop.
    var empties: [4096]u8 = undefined;
    @memset(&empties, ';');
    ReplyCounter.reset();
    sendXtgettcap(s, &empties);
    try std.testing.expectEqual(@as(usize, 0), ReplyCounter.replies);

    // Well-formed caps past the cap go unanswered. "5A5A" = "ZZ".
    var many: [5 * 512]u8 = undefined;
    var w: usize = 0;
    while (w < many.len) : (w += 5) @memcpy(many[w..][0..5], "5A5A;");
    ReplyCounter.reset();
    sendXtgettcap(s, many[0 .. many.len - 1]); // trim the trailing ';'
    try std.testing.expectEqual(Screen.XTGETTCAP_MAX_CAPS, ReplyCounter.replies);

    // Empty fields are skipped, not counted against the cap. "544E" = "TN".
    var padded = ";;;544E;;;".*;
    ReplyCounter.reset();
    sendXtgettcap(s, &padded);
    try std.testing.expectEqual(@as(usize, 1), ReplyCounter.replies);
}

test "OSC 4 and OSC 21 bound the replies one payload can amplify into" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 1);
    defer s.deinit();
    s.sink.on_write_pty = ReplyCounter.write;

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(std.testing.allocator);

    // OSC 4 answers one reply per queried pair.
    try body.appendSlice(std.testing.allocator, "4");
    var i: usize = 0;
    while (i < Screen.OSC_COLOR_MAX_ITEMS * 4) : (i += 1) {
        try body.appendSlice(std.testing.allocator, ";7;?");
    }
    ReplyCounter.reset();
    s.onOsc(body.items);
    try std.testing.expectEqual(Screen.OSC_COLOR_MAX_ITEMS, ReplyCounter.replies);

    // OSC 21 accumulates one reply instead, so the cap bounds the buffer
    // it grows rather than the write count.
    body.clearRetainingCapacity();
    try body.appendSlice(std.testing.allocator, "21;fg=?");
    i = 0;
    while (i < Screen.OSC_COLOR_MAX_ITEMS * 4) : (i += 1) {
        try body.appendSlice(std.testing.allocator, ";fg=?");
    }
    ReplyCounter.reset();
    s.onOsc(body.items);
    // Header + payload + ST.
    try std.testing.expectEqual(@as(usize, 3), ReplyCounter.replies);
    // Each item is "fg=rgb:RRRR/GGGG/BBBB" (21 bytes) plus a separator.
    try std.testing.expect(ReplyCounter.bytes <= 5 + 22 * Screen.OSC_COLOR_MAX_ITEMS + 2);
}

test "visualToLogicalCol on pure-ASCII line is identity" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 1);
    defer s.deinit();
    for ("hello") |b| s.printCp(b);
    try std.testing.expectEqual(@as(u16, 3), s.visualToLogicalCol(std.testing.allocator, 0, 3));
    try std.testing.expectEqual(@as(u16, 0), s.visualToLogicalCol(std.testing.allocator, 0, 0));
}

test "visualToLogicalCol/logicalToVisualCol round-trip on a packed-RTL row" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    // Row sized exactly to the 3 Hebrew characters — no trailing blanks
    // that would otherwise be swept into the RTL run by UAX #9.
    var s = try Screen.init(std.testing.allocator, &pool, 3, 1);
    defer s.deinit();
    s.printCp(0x05D0); // aleph at logical 0
    s.printCp(0x05D1); // bet
    s.printCp(0x05D2); // gimel
    // Round-trip every column.
    for (0..3) |lc| {
        const v = s.logicalToVisualCol(std.testing.allocator, 0, @intCast(lc));
        const back = s.visualToLogicalCol(std.testing.allocator, 0, v);
        try std.testing.expectEqual(@as(u16, @intCast(lc)), back);
    }
    // Aleph (logical 0) lands at visual 2 (rightmost).
    try std.testing.expectEqual(@as(u16, 2), s.logicalToVisualCol(std.testing.allocator, 0, 0));
}

test "REP after RIS does not replay stale" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 1);
    defer s.deinit();
    s.printCp('x');
    s.fullReset();
    var csi = Event.Csi{};
    csi.params[0] = 3;
    csi.n_params = 1;
    csi.final = 'b';
    s.csi(csi);
    try std.testing.expectEqual(@as(u32, 0), s.cellAt(0, 0).rune);
}

test "search finds matches in active screen" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 20, 3);
    defer s.deinit();
    for ("hello world hello") |b| s.printCp(b);

    const matches = try s.search(std.testing.allocator, "hello");
    defer std.testing.allocator.free(matches);
    try std.testing.expectEqual(@as(usize, 2), matches.len);
    try std.testing.expectEqual(@as(i32, 0), matches[0].row);
    try std.testing.expectEqual(@as(u32, 0), matches[0].col);
    try std.testing.expectEqual(@as(u32, 5), matches[0].len);
    try std.testing.expectEqual(@as(u32, 12), matches[1].col);
}

test "search case-insensitive matches across cases" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 30, 3);
    defer s.deinit();
    for ("Hello WORLD hello world") |b| s.printCp(b);

    // CS — only one match
    const cs = try s.searchOpts(std.testing.allocator, "hello", false);
    defer std.testing.allocator.free(cs);
    try std.testing.expectEqual(@as(usize, 1), cs.len);

    // CI — both Hello and hello
    const ci = try s.searchOpts(std.testing.allocator, "hello", true);
    defer std.testing.allocator.free(ci);
    try std.testing.expectEqual(@as(usize, 2), ci.len);
}

test "search returns empty for empty needle" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 20, 3);
    defer s.deinit();
    for ("hello") |b| s.printCp(b);

    const matches = try s.search(std.testing.allocator, "");
    defer std.testing.allocator.free(matches);
    try std.testing.expectEqual(@as(usize, 0), matches.len);
}

test "search finds multibyte runes" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 20, 3);
    defer s.deinit();
    s.printCp('é'); // U+00E9 → 2-byte UTF-8
    s.printCp('é');
    s.printCp('a');

    const matches = try s.search(std.testing.allocator, "é");
    defer std.testing.allocator.free(matches);
    try std.testing.expectEqual(@as(usize, 2), matches.len);
    try std.testing.expectEqual(@as(u32, 0), matches[0].col);
    try std.testing.expectEqual(@as(u32, 1), matches[1].col);
}

test "regex search anchors only at the beginning of a row" {
    const a = std.testing.allocator;
    var pool = try Pool.init(a);
    defer pool.deinit();
    var s = try Screen.init(a, &pool, 8, 1);
    defer s.deinit();
    for ("aaa") |cp| s.printCp(cp);
    const matches = try s.searchOptsRegex(a, "^a", false);
    defer a.free(matches);
    try std.testing.expectEqual(@as(usize, 1), matches.len);
    try std.testing.expectEqual(@as(u32, 0), matches[0].col);
}

test "literal and regex search include combining marks and skip hidden main scrollback" {
    const a = std.testing.allocator;
    var pool = try Pool.init(a);
    defer pool.deinit();
    var s = try Screen.init(a, &pool, 8, 1);
    defer s.deinit();
    s.printCp('e');
    s.lineFeed();
    try std.testing.expectEqual(@as(u32, 1), s.scrollbackCount());
    s.toggleAltScreen(true);
    s.printCp('e');
    s.printCp(0x301);
    s.printCp(0x754c);
    const needle = "e\u{301}\u{754c}";
    for ([_]bool{ false, true }) |regex| {
        const matches = if (regex) try s.searchOptsRegex(a, needle, false) else try s.search(a, needle);
        defer a.free(matches);
        try std.testing.expectEqual(@as(usize, 1), matches.len);
        try std.testing.expectEqual(@as(u32, 3), matches[0].len);
        const bases = if (regex) try s.searchOptsRegex(a, "e", false) else try s.search(a, "e");
        defer a.free(bases);
        try std.testing.expectEqual(@as(usize, 1), bases.len);
        try std.testing.expectEqual(@as(i32, 0), bases[0].row);
    }
}

test "search wide CJK match: visual width spans both cells" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 20, 1);
    defer s.deinit();
    // 中 = U+4E2D, wide. 文 = U+6587, wide. Each takes 2 columns.
    s.printCp(0x4E2D);
    s.printCp(0x6587);

    // "中" alone — len should be 2 (wide).
    const m1 = try s.search(std.testing.allocator, "\xE4\xB8\xAD");
    defer std.testing.allocator.free(m1);
    try std.testing.expectEqual(@as(usize, 1), m1.len);
    try std.testing.expectEqual(@as(u32, 0), m1[0].col);
    try std.testing.expectEqual(@as(u32, 2), m1[0].len);

    // "中文" — len should be 4 (two wide chars side-by-side).
    const m2 = try s.search(std.testing.allocator, "\xE4\xB8\xAD\xE6\x96\x87");
    defer std.testing.allocator.free(m2);
    try std.testing.expectEqual(@as(usize, 1), m2.len);
    try std.testing.expectEqual(@as(u32, 0), m2[0].col);
    try std.testing.expectEqual(@as(u32, 4), m2[0].len);
}

test "selectWordAt grabs full word" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 30, 1);
    defer s.deinit();
    for ("hello world.txt") |b| s.printCp(b);

    s.selectWordAt(0, 7); // mid 'world'
    const r = s.selection.rect().?;
    try std.testing.expectEqual(@as(i32, 0), r.top_row);
    try std.testing.expectEqual(@as(i32, 6), r.top_col);
    try std.testing.expectEqual(@as(i32, 15), r.bot_col); // 'world.txt' is 9 chars from 6, 6+9=15
}

test "selectWordAt on space selects single col" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 20, 1);
    defer s.deinit();
    for ("a b c") |b| s.printCp(b);

    s.selectWordAt(0, 1); // the space
    const r = s.selection.rect().?;
    try std.testing.expectEqual(@as(i32, 1), r.top_col);
    try std.testing.expectEqual(@as(i32, 2), r.bot_col);
}

test "selectLineAt covers row" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 20, 3);
    defer s.deinit();

    s.selectLineAt(1);
    const r = s.selection.rect().?;
    try std.testing.expectEqual(@as(i32, 1), r.top_row);
    try std.testing.expectEqual(@as(i32, 0), r.top_col);
    try std.testing.expectEqual(@as(i32, 1), r.bot_row);
    try std.testing.expectEqual(@as(i32, 20), r.bot_col);
}

test "rectangular selection extracts column block" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 20, 3);
    defer s.deinit();
    for ("foo bar") |b| s.printCp(b);
    s.printCp('\n');
    s.col = 0;
    s.row = 1;
    for ("baz qux") |b| s.printCp(b);
    s.printCp('\n');
    s.col = 0;
    s.row = 2;
    for ("hi  yo") |b| s.printCp(b);

    // Cols 4..7 across rows 0..2 should yield "bar\nqux\nyo "
    s.selection.start(0, 4, .rectangular);
    s.selection.extend(2, 7);
    const text = try s.extractSelection(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("bar\nqux\nyo ", text);
}

test "searchOptsRegex finds POSIX ERE matches" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 30, 2);
    defer s.deinit();

    for ("abc 123 xyz") |b| s.printCp(b);
    s.apply(.{ .execute = '\n' });
    s.apply(.{ .execute = '\r' });
    for ("foo 456 bar") |b| s.printCp(b);

    const matches = try s.searchOptsRegex(std.testing.allocator, "[0-9]+", false);
    defer std.testing.allocator.free(matches);
    try std.testing.expectEqual(@as(usize, 2), matches.len);
    try std.testing.expectEqual(@as(u32, 4), matches[0].col);
    try std.testing.expectEqual(@as(u32, 3), matches[0].len);
    try std.testing.expectEqual(@as(u32, 4), matches[1].col);
    try std.testing.expectEqual(@as(u32, 3), matches[1].len);
}

test "searchOptsRegex invalid pattern returns empty silently" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 1);
    defer s.deinit();
    for ("hello") |b| s.printCp(b);

    const matches = try s.searchOptsRegex(std.testing.allocator, "[unclosed", false);
    defer std.testing.allocator.free(matches);
    try std.testing.expectEqual(@as(usize, 0), matches.len);
}

test "extractScrollback walks scrollback + active, joins soft-wraps" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 2);
    defer s.deinit();

    // Print enough to push content into scrollback. Width=5 so
    // "abcdefg" wraps: "abcde" then "fg".
    for ("abcdefg") |b| s.printCp(b);
    s.apply(.{ .execute = '\n' });
    s.apply(.{ .execute = '\r' });
    for ("hello") |b| s.printCp(b);
    s.apply(.{ .execute = '\n' });
    s.apply(.{ .execute = '\r' });
    for ("world") |b| s.printCp(b);

    const text = try s.extractScrollback(std.testing.allocator);
    defer std.testing.allocator.free(text);
    // "abcde" soft-wrapped to "fg" → joined "abcdefg\n", then
    // "hello\n" + "world\n".
    try std.testing.expectEqualStrings("abcdefg\nhello\nworld\n", text);
}

test "extractScreen captures all visible rows + trims trailing blanks" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();

    for ("hello") |b| s.printCp(b);
    s.apply(.{ .execute = '\n' });
    s.apply(.{ .execute = '\r' });
    for ("world") |b| s.printCp(b);

    const text = try s.extractScreen(std.testing.allocator);
    defer std.testing.allocator.free(text);
    // Row 0: "hello" + newline. Row 1: "world" + newline. Row 2: blank
    // line still emits a newline so paragraph shape is preserved.
    try std.testing.expectEqualStrings("hello\nworld\n\n", text);
}

test "extractSelection emits OSC 8 as markdown link" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 30, 1);
    defer s.deinit();

    // OSC 8 ; ; https://example.com BEL <link text> OSC 8 ; ; BEL
    s.onOsc("8;;https://example.com");
    for ("link") |b| s.printCp(b);
    s.onOsc("8;;");
    for (" tail") |b| s.printCp(b);

    s.selection.start(0, 0, .normal);
    s.selection.extend(0, 9); // "link tail"
    const text = try s.extractSelection(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("[link](https://example.com) tail", text);
}

test "extractSelection angle-escapes a ')' URI whether the link closes mid-run or at the end" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 30, 1);
    defer s.deinit();

    s.onOsc("8;;https://example.com/a_(b)");
    for ("link") |b| s.printCp(b);
    s.onOsc("8;;");
    for (" tail") |b| s.printCp(b);

    // Mid-run close: the plain-text tail follows the link.
    s.selection.start(0, 0, .normal);
    s.selection.extend(0, 9);
    const mid = try s.extractSelection(std.testing.allocator);
    defer std.testing.allocator.free(mid);
    try std.testing.expectEqualStrings("[link](<https://example.com/a_(b)>) tail", mid);

    // End-of-extraction close: the selection's last cell is linked.
    s.selection.start(0, 0, .normal);
    s.selection.extend(0, 4);
    const end = try s.extractSelection(std.testing.allocator);
    defer std.testing.allocator.free(end);
    try std.testing.expectEqualStrings("[link](<https://example.com/a_(b)>)", end);
}

/// `CSI > flags u`, the sequence every kitty-protocol application
/// uses to turn the protocol on.
fn kittyKbdPushCsi(s: *Screen, flags: u16) void {
    var csi = Event.Csi{};
    csi.private = '>';
    csi.params[0] = flags;
    csi.n_params = 1;
    csi.final = 'u';
    s.csi(csi);
}

fn kittyKbdPopCsi(s: *Screen, n: u16) void {
    var csi = Event.Csi{};
    csi.private = '<';
    csi.params[0] = n;
    csi.n_params = 1;
    csi.final = 'u';
    s.csi(csi);
}

fn kittyKbdSetCsi(s: *Screen, flags: u16, mode: u16) void {
    var csi = Event.Csi{};
    csi.private = '=';
    csi.params[0] = flags;
    csi.params[1] = mode;
    csi.n_params = 2;
    csi.final = 'u';
    s.csi(csi);
}

test "kitty kbd: CSI > N u pushes so CSI < N u restores the caller's flags" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
    defer s.deinit();
    // A shell has the protocol on; a program it launches turns on
    // more, then puts things back the way it found them.
    kittyKbdPushCsi(s, 0x01);
    try std.testing.expectEqual(@as(u8, 0x01), s.kitty_kbd_flags);
    kittyKbdPushCsi(s, 0x0F);
    try std.testing.expectEqual(@as(u8, 0x0F), s.kitty_kbd_flags);
    kittyKbdPopCsi(s, 1);
    try std.testing.expectEqual(@as(u8, 0x01), s.kitty_kbd_flags);
}

test "kitty kbd: CSI = N ; M u sets, ors and clears without touching the stack" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
    defer s.deinit();
    kittyKbdPushCsi(s, 0x01);
    kittyKbdSetCsi(s, 0x0A, 2); // set these bits, leave the rest
    try std.testing.expectEqual(@as(u8, 0x0B), s.kitty_kbd_flags);
    kittyKbdSetCsi(s, 0x02, 3); // clear these bits
    try std.testing.expectEqual(@as(u8, 0x09), s.kitty_kbd_flags);
    kittyKbdSetCsi(s, 0x04, 1); // assign
    try std.testing.expectEqual(@as(u8, 0x04), s.kitty_kbd_flags);
    try std.testing.expectEqual(@as(u8, 1), s.kitty_kbd_depth);
    kittyKbdPopCsi(s, 1);
    try std.testing.expectEqual(@as(u8, 0), s.kitty_kbd_flags);
}

test "kitty kbd: popping an empty stack disables the protocol" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
    defer s.deinit();
    kittyKbdSetCsi(s, 0x0F, 1);
    kittyKbdPopCsi(s, 3);
    try std.testing.expectEqual(@as(u8, 0), s.kitty_kbd_flags);
    try std.testing.expectEqual(@as(u8, 0), s.kitty_kbd_depth);
}

test "kitty kbd: a full stack drops its oldest entry" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
    defer s.deinit();
    // Ten pushes into a nine-deep stack: the first is forgotten, the
    // rest still unwind in order.
    var i: u16 = 1;
    while (i <= 10) : (i += 1) kittyKbdPushCsi(s, i);
    try std.testing.expectEqual(@as(u8, 9), s.kitty_kbd_depth);
    try std.testing.expectEqual(@as(u8, 10), s.kitty_kbd_flags);
    kittyKbdPopCsi(s, 1);
    try std.testing.expectEqual(@as(u8, 9), s.kitty_kbd_flags);
}

test "kitty kbd: the alternate screen keeps its own flags" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
    defer s.deinit();
    kittyKbdPushCsi(s, 0x01); // the shell's flags
    var alt = Event.Csi{};
    alt.private = '?';
    alt.params[0] = 1049;
    alt.n_params = 1;
    alt.final = 'h';
    s.csi(alt);
    try std.testing.expectEqual(@as(u8, 0), s.kitty_kbd_flags);
    kittyKbdPushCsi(s, 0x1F); // a full-screen application's
    alt.final = 'l';
    s.csi(alt);
    // Back on the main screen the shell's flags are exactly as it
    // left them, whether or not the application cleaned up.
    try std.testing.expectEqual(@as(u8, 0x01), s.kitty_kbd_flags);
}

test "kitty kbd: CSI ? u query replies" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
    defer s.deinit();
    s.kitty_kbd_flags = 0x05;
    const Recv = struct {
        var got: [32]u8 = undefined;
        var got_len: usize = 0;
        fn cb(_: ?*anyopaque, b: []const u8) void {
            const n = @min(b.len, got.len);
            @memcpy(got[0..n], b[0..n]);
            got_len = n;
        }
    };
    Recv.got_len = 0;
    s.sink = .{ .on_write_pty = Recv.cb };
    var q = Event.Csi{};
    q.private = '?';
    q.final = 'u';
    s.csi(q);
    try std.testing.expectEqualStrings("\x1b[?5u", Recv.got[0..Recv.got_len]);
}

test "DECDWL ESC #6 sets line scaling to dwl" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 3);
    defer s.deinit();
    s.row = 1;
    var ef = Event.EscFinal{};
    ef.intermediates[0] = '#';
    ef.n_intermediates = 1;
    ef.final = '6';
    s.escFinal(ef);
    try std.testing.expectEqual(@import("line.zig").Scaling.dwl, s.active[1].scaling);
}

test "DECDHL top + bottom on consecutive lines" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 3);
    defer s.deinit();
    s.row = 0;
    var top = Event.EscFinal{};
    top.intermediates[0] = '#';
    top.n_intermediates = 1;
    top.final = '3';
    s.escFinal(top);
    s.row = 1;
    var bot = Event.EscFinal{};
    bot.intermediates[0] = '#';
    bot.n_intermediates = 1;
    bot.final = '4';
    s.escFinal(bot);
    try std.testing.expectEqual(@import("line.zig").Scaling.dhl_top, s.active[0].scaling);
    try std.testing.expectEqual(@import("line.zig").Scaling.dhl_bot, s.active[1].scaling);
}

test "DECSWL ESC #5 resets scaling" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
    defer s.deinit();
    s.active[0].scaling = .dwl;
    s.row = 0;
    var ef = Event.EscFinal{};
    ef.intermediates[0] = '#';
    ef.n_intermediates = 1;
    ef.final = '5';
    s.escFinal(ef);
    try std.testing.expectEqual(@import("line.zig").Scaling.single, s.active[0].scaling);
}

test "DECSCNM (CSI ?5 h/l) toggles reverse_screen" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
    defer s.deinit();
    var on = Event.Csi{};
    on.private = '?';
    on.params[0] = 5;
    on.n_params = 1;
    on.final = 'h';
    s.csi(on);
    try std.testing.expect(s.reverse_screen);
    var off = Event.Csi{};
    off.private = '?';
    off.params[0] = 5;
    off.n_params = 1;
    off.final = 'l';
    s.csi(off);
    try std.testing.expect(!s.reverse_screen);
}

test "DECSET 40 + DECSET 3 widens to 132 columns" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 80, 24);
    defer s.deinit();
    // Without DECSET 40, DECSET 3 is a no-op.
    var col_set = Event.Csi{};
    col_set.private = '?';
    col_set.params[0] = 3;
    col_set.n_params = 1;
    col_set.final = 'h';
    s.csi(col_set);
    try std.testing.expectEqual(@as(u16, 80), s.cols);
    // Enable + retry.
    var allow = Event.Csi{};
    allow.private = '?';
    allow.params[0] = 40;
    allow.n_params = 1;
    allow.final = 'h';
    s.csi(allow);
    s.csi(col_set);
    try std.testing.expectEqual(@as(u16, 132), s.cols);
    // Reset returns to 80.
    var col_rst = Event.Csi{};
    col_rst.private = '?';
    col_rst.params[0] = 3;
    col_rst.n_params = 1;
    col_rst.final = 'l';
    s.csi(col_rst);
    try std.testing.expectEqual(@as(u16, 80), s.cols);
}

test "DECRST 2 fires on_decanm with ansi=false" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 5, 1);
    defer s.deinit();
    const Spy = struct {
        var got_calls: u8 = 0;
        var last_ansi: bool = true;
        fn cb(_: ?*anyopaque, ansi: bool) void {
            got_calls += 1;
            last_ansi = ansi;
        }
    };
    Spy.got_calls = 0;
    s.sink = .{ .on_decanm = Spy.cb };
    var off = Event.Csi{};
    off.private = '?';
    off.params[0] = 2;
    off.n_params = 1;
    off.final = 'l';
    s.csi(off);
    try std.testing.expectEqual(@as(u8, 1), Spy.got_calls);
    try std.testing.expectEqual(false, Spy.last_ansi);
}

test "style pool compaction recovers from exhaustion (ghost-text dim bug)" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 4, 1);
    defer s.deinit();

    // A live cell on a non-default bold style — must survive compaction
    // with its appearance intact.
    var bold = Event.Csi{};
    bold.params[0] = 1;
    bold.n_params = 1;
    bold.final = 'm';
    s.csi(bold);
    s.printCp('A');
    const a_style_before = s.cellAt(0, 0).style_ref;
    try std.testing.expect(pool.get(a_style_before).attrs.bold);

    // Exhaust the 64K index space with distinct truecolor entries so
    // the next intern would overflow (the real-world trigger: a long
    // truecolor TUI session).
    var n: u32 = 0;
    while (n < 0x10000) : (n += 1) {
        _ = pool.intern(.{ .fg = .{ .rgb = .{
            .r = @intCast(n & 0xFF),
            .g = @intCast((n >> 8) & 0xFF),
            .b = @intCast(n >> 16 & 0xFF),
        } } }) catch break;
    }
    try std.testing.expect(pool.entries.items.len >= 0xFFFF);

    // The bug: without compaction, this `\e[2m` (dim) silently keeps
    // the previous cur_style, so ghost text renders bright + stale.
    var dim = Event.Csi{};
    dim.params[0] = 2;
    dim.n_params = 1;
    dim.final = 'm';
    s.csi(dim);

    // cur_style must now genuinely be a dim style, and the pool must
    // have shrunk (dead truecolor entries reclaimed).
    try std.testing.expect(pool.get(s.cur_style).attrs.dim);
    try std.testing.expect(pool.entries.items.len < 0xFFFF);

    // The pre-existing 'A' cell still renders bold after the
    // style_ref remap.
    try std.testing.expectEqual(@as(u32, 'A'), s.cellAt(0, 0).rune);
    try std.testing.expect(pool.get(s.cellAt(0, 0).style_ref).attrs.bold);

    // Newly printed dim text actually carries dim.
    s.printCp('B');
    try std.testing.expect(pool.get(s.cellAt(0, 1).style_ref).attrs.dim);
}

test "ED 2 clears the cluster side-table" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.printCp('e');
    s.printCp(0x0301); // combining acute -> cluster at (0,0)
    try std.testing.expectEqual(@as(usize, 1), s.clusterAt(0, 0).len);
    s.eraseDisplay(2);
    try std.testing.expectEqual(@as(usize, 0), s.clusterAt(0, 0).len);
    try std.testing.expectEqual(@as(usize, 0), s.clusters.count());
}

test "EL 0 clears clusters from cursor to end of line" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.printCp('a');
    s.printCp(0x0301);
    s.printCp('b');
    s.printCp(0x0301);
    try std.testing.expectEqual(@as(usize, 2), s.clusters.count());
    s.col = 1;
    s.eraseLine(0);
    try std.testing.expectEqual(@as(usize, 1), s.clusterAt(0, 0).len);
    try std.testing.expectEqual(@as(usize, 0), s.clusterAt(0, 1).len);
}

test "alt-screen toggle drops clusters keyed to the old buffer" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.printCp('e');
    s.printCp(0x0301);
    s.toggleAltScreen(true);
    try std.testing.expectEqual(@as(usize, 0), s.clusters.count());
    s.toggleAltScreen(false);
    try std.testing.expectEqual(@as(usize, 0), s.clusters.count());
}

test "grapheme cluster growth stops at CLUSTER_CP_MAX" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 4, 1);
    defer s.deinit();

    // `printf 'a'; while :; do printf '\xcc\x81'; done`: combining
    // marks never advance the cursor, so without a cap one cell's list
    // grows until the daemon that owns every session is out of memory.
    s.printCp('a');
    var i: usize = 0;
    while (i < Screen.CLUSTER_CP_MAX * 4) : (i += 1) s.printCp(0x0301);

    try std.testing.expectEqual(Screen.CLUSTER_CP_MAX, s.clusterAt(0, 0).len);
    for (s.clusterAt(0, 0)) |cp| try std.testing.expectEqual(@as(u32, 0x0301), cp);
    // The base still renders and the cursor is where it always was.
    try std.testing.expectEqual(@as(u32, 'a'), s.cellAt(0, 0).rune);
    try std.testing.expectEqual(@as(u16, 1), s.col);
    // A new base opens a fresh cluster rather than inheriting the full one.
    s.printCp('b');
    s.printCp(0x0301);
    try std.testing.expectEqual(@as(usize, 1), s.clusterAt(0, 1).len);
}

test "narrow overwrite of wide-left blanks the continuation cell" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.printCp(0x4E2D); // CJK, occupies cols 0-1
    try std.testing.expect(s.cellAt(0, 0).flags & cell_mod.FLAG_WIDE_LEFT != 0);
    try std.testing.expect(s.cellAt(0, 1).flags & cell_mod.FLAG_WIDE_CONT != 0);
    s.row = 0;
    s.col = 0;
    s.printCp('a');
    try std.testing.expectEqual(@as(u32, 'a'), s.cellAt(0, 0).rune);
    // The orphaned continuation must be a plain blank, not is_wide_cont.
    try std.testing.expectEqual(@as(u8, 0), s.cellAt(0, 1).flags);
    try std.testing.expectEqual(@as(u32, 0), s.cellAt(0, 1).rune);
}

test "narrow overwrite of wide continuation blanks the orphan wide-left" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.printCp(0x4E2D); // cols 0-1
    s.row = 0;
    s.col = 1;
    s.printCp('a');
    try std.testing.expectEqual(@as(u32, 'a'), s.cellAt(0, 1).rune);
    try std.testing.expectEqual(@as(u8, 0), s.cellAt(0, 0).flags);
    try std.testing.expectEqual(@as(u32, 0), s.cellAt(0, 0).rune);
}

test "fast ASCII path splits a straddled wide pair" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.printCp(0x4E2D); // cols 0-1
    s.printCp(0x56FD); // cols 2-3
    s.row = 0;
    s.col = 1;
    s.fastAsciiSlice("xy"); // overwrites cols 1-2
    try std.testing.expectEqual(@as(u8, 0), s.cellAt(0, 0).flags); // old wide-left blanked
    try std.testing.expectEqual(@as(u32, 'x'), s.cellAt(0, 1).rune);
    try std.testing.expectEqual(@as(u32, 'y'), s.cellAt(0, 2).rune);
    try std.testing.expectEqual(@as(u8, 0), s.cellAt(0, 3).flags); // old continuation blanked
}

test "print run resyncs one byte past a malformed UTF-8 lead" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 1);
    defer s.deinit();

    // Latin-1 0xE9 classifies as a 3-byte lead, but 'a' is not a
    // continuation byte. The maximal-subpart rule consumes the lead
    // alone; skipping all three bytes ate 'a' and 'b' and rendered only
    // 'c'.
    const bytes = "\xE9abc";
    var run = Event.PrintRun{};
    @memcpy(run.bytes[0..bytes.len], bytes);
    run.len = bytes.len;
    s.apply(.{ .print_run = run });
    try std.testing.expectEqual(@as(u32, 'a'), s.cellAt(0, 0).rune);
    try std.testing.expectEqual(@as(u32, 'b'), s.cellAt(0, 1).rune);
    try std.testing.expectEqual(@as(u32, 'c'), s.cellAt(0, 2).rune);

    // The stateful decoder is the other half of this path (it takes over
    // whenever a codepoint straddles the 64-byte run boundary), so the
    // two must agree or the same bytes render differently depending on
    // where the parser happened to cut the run.
    var dec = utf8.Decoder{};
    var seen: [8]u32 = undefined;
    var n: usize = 0;
    for (bytes) |b| {
        if (dec.feed(b)) |cp| {
            seen[n] = cp;
            n += 1;
        }
    }
    try std.testing.expectEqualSlices(u32, &.{ 'a', 'b', 'c' }, seen[0..n]);
}

test "ECH with huge parameter does not overflow column math" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.printCp('a');
    s.printCp('b');
    s.col = 1;
    var ech = Event.Csi{};
    ech.params[0] = 65535; // col + n would wrap u16
    ech.n_params = 1;
    ech.final = 'X';
    s.csi(ech);
    try std.testing.expectEqual(@as(u32, 'a'), s.cellAt(0, 0).rune);
    try std.testing.expectEqual(@as(u32, 0), s.cellAt(0, 1).rune);
}

test "scroll within region preserves DECDWL scaling of shifted lines" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 4);
    defer s.deinit();
    s.active[2].scaling = .dwl;
    s.scrollUp(1);
    try std.testing.expectEqual(@import("line.zig").Scaling.dwl, s.active[1].scaling);
    // The recycled bottom row must come back as single-width.
    try std.testing.expectEqual(@import("line.zig").Scaling.single, s.active[3].scaling);
}

test "DCH moves clusters on the shifted row" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.printCp('a');
    s.printCp('e');
    s.printCp(0x0301); // cluster at (0,1)
    try std.testing.expectEqual(@as(usize, 1), s.clusters.count());
    s.col = 0;
    s.deleteChars(1); // 'e' shifts to col 0; old cluster key is stale
    try std.testing.expectEqualSlices(u32, &.{0x0301}, s.clusterAt(0, 0));
    try std.testing.expectEqual(@as(usize, 0), s.clusterAt(0, 1).len);
}

test "SGR 58 semicolon truecolor sets underline color; 59 resets" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 2);
    defer s.deinit();
    var sgr_ev = Event.Csi{};
    sgr_ev.final = 'm';
    sgr_ev.n_params = 6;
    sgr_ev.params[0] = 4; // underline on
    sgr_ev.params[1] = 58;
    sgr_ev.params[2] = 2;
    sgr_ev.params[3] = 255;
    sgr_ev.params[4] = 0;
    sgr_ev.params[5] = 128;
    s.csi(sgr_ev);
    const e = pool.get(s.cur_style);
    try std.testing.expect(e.attrs.underline);
    try std.testing.expectEqual(@as(u8, 255), e.underline_color.rgb.r);
    try std.testing.expectEqual(@as(u8, 0), e.underline_color.rgb.g);
    try std.testing.expectEqual(@as(u8, 128), e.underline_color.rgb.b);

    var off = Event.Csi{};
    off.final = 'm';
    off.n_params = 1;
    off.params[0] = 59;
    s.csi(off);
    try std.testing.expect(pool.get(s.cur_style).underline_color == .default);
}

test "SGR 58 colon form with colorspace slot (58:2::r:g:b)" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 2);
    defer s.deinit();
    var ev = Event.Csi{};
    ev.final = 'm';
    ev.n_params = 7;
    ev.params[0] = 58;
    ev.params[1] = 2; // sub
    ev.params[2] = 0; // empty colorspace, sub
    ev.params[3] = 10; // r, sub
    ev.params[4] = 20; // g, sub
    ev.params[5] = 30; // b, sub
    ev.params[6] = 1; // separate SGR: bold
    var k: usize = 1;
    while (k <= 5) : (k += 1) ev.setSub(k, true);
    s.csi(ev);
    const e = pool.get(s.cur_style);
    try std.testing.expectEqual(@as(u8, 10), e.underline_color.rgb.r);
    try std.testing.expectEqual(@as(u8, 20), e.underline_color.rgb.g);
    try std.testing.expectEqual(@as(u8, 30), e.underline_color.rgb.b);
    try std.testing.expect(e.attrs.bold);
}

test "SGR 58 palette form (58:5:n)" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 2);
    defer s.deinit();
    var ev = Event.Csi{};
    ev.final = 'm';
    ev.n_params = 3;
    ev.params[0] = 58;
    ev.params[1] = 5;
    ev.params[2] = 196;
    ev.setSub(1, true);
    ev.setSub(2, true);
    s.csi(ev);
    try std.testing.expectEqual(@as(u8, 196), pool.get(s.cur_style).underline_color.palette);
}

const OscCapture = struct {
    var buf: [256]u8 = undefined;
    var len: usize = 0;
    fn write(_: ?*anyopaque, bytes: []const u8) void {
        const n = @min(bytes.len, buf.len - len);
        @memcpy(buf[len .. len + n], bytes[0..n]);
        len += n;
    }
    fn reset() void {
        len = 0;
    }
    fn got() []const u8 {
        return buf[0..len];
    }
};

test "OSC 17/19 set + 117/119 reset selection colors" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 2);
    defer s.deinit();

    s.onOsc("17;rgb:ffff/0000/0000"); // selection bg = red
    try std.testing.expectEqual(@as(f32, 1.0), s.selection_bg[0]);
    try std.testing.expectEqual(@as(f32, 1.0), s.selection_bg[3]); // opaque sentinel set

    s.onOsc("19;#00ff00"); // selection fg = green
    try std.testing.expectEqual(@as(f32, 1.0), s.selection_fg[1]);

    s.onOsc("117"); // reset bg → unset sentinel
    try std.testing.expectEqual(@as(f32, 0.0), s.selection_bg[3]);
    s.onOsc("119");
    try std.testing.expectEqual(@as(f32, 0.0), s.selection_fg[3]);
}

test "OSC 17 query replies with current selection bg" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 2);
    defer s.deinit();
    s.sink = .{ .on_write_pty = OscCapture.write };

    s.onOsc("17;rgb:ffff/0000/0000");
    OscCapture.reset();
    s.onOsc("17;?");
    try std.testing.expectEqualStrings("\x1b]17;rgb:ffff/0000/0000\x1b\\", OscCapture.got());
}

test "OSC 1337 SetUserVar stores, overwrites and clears" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 2);
    defer s.deinit();

    // base64("hello") = aGVsbG8=
    s.onOsc("1337;SetUserVar=greeting=aGVsbG8=");
    try std.testing.expectEqualStrings("hello", s.userVar("greeting").?);

    // base64("bye") = Ynll
    s.onOsc("1337;SetUserVar=greeting=Ynll");
    try std.testing.expectEqualStrings("bye", s.userVar("greeting").?);

    // Empty value clears.
    s.onOsc("1337;SetUserVar=greeting=");
    try std.testing.expect(s.userVar("greeting") == null);
}

test "OSC 1337 ReportCellSize replies with pixel dims" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 2);
    defer s.deinit();
    s.sink = .{ .on_write_pty = OscCapture.write };
    s.cell_pixel_w = 9;
    s.cell_pixel_h = 18;

    OscCapture.reset();
    s.onOsc("1337;ReportCellSize");
    try std.testing.expectEqualStrings("\x1b]1337;ReportCellSize=18;9;1.0\x1b\\", OscCapture.got());
}

test "OSC 9;9 reports cwd" {
    const Sink = struct {
        var seen: [256]u8 = undefined;
        var seen_len: usize = 0;
        fn cwd(_: ?*anyopaque, path: []const u8) void {
            @memcpy(seen[0..path.len], path);
            seen_len = path.len;
        }
    };
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 2);
    defer s.deinit();
    s.sink = .{ .on_cwd = Sink.cwd };

    Sink.seen_len = 0;
    s.onOsc("9;9;/home/user/project");
    try std.testing.expectEqualStrings("/home/user/project", Sink.seen[0..Sink.seen_len]);
}

test "OSC 633 D records a command zone like 133" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 4);
    defer s.deinit();

    s.onOsc("633;C"); // output start
    try std.testing.expect(s.pending_output_start_id != 0);
    const start = s.pending_output_start_id;
    s.onOsc("633;D;0"); // command finished, exit 0
    try std.testing.expectEqual(start, s.last_output_start_id);
    try std.testing.expectEqual(@as(i32, 0), s.last_cmd_exit);
}

test "OSC 21 query + set" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 2);
    defer s.deinit();
    s.sink = .{ .on_write_pty = OscCapture.write };

    // Set background to black, then query it back.
    s.onOsc("21;background=#000000");
    try std.testing.expectEqual(@as(f32, 0.0), s.default_bg[0]);

    OscCapture.reset();
    s.onOsc("21;background=?");
    try std.testing.expectEqualStrings("\x1b]21;background=rgb:0000/0000/0000\x1b\\", OscCapture.got());
}

fn expectImageAnchorVisible(screen: *Screen, anchor_id: u64, expected_row: i32) !void {
    switch (screen.imageRowForAnchor(anchor_id)) {
        .visible => |row| try std.testing.expectEqual(expected_row, row),
        else => return error.NotVisible,
    }
}

test "imageRowForAnchor tracks multiple anchors through a wrapped ring" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 8, 3);
    defer s.deinit();
    try s.setScrollbackCapacity(4);

    const older = s.buf()[1].id;
    const newer = s.buf()[2].id;
    try expectImageAnchorVisible(s, older, 1);
    try expectImageAnchorVisible(s, newer, 2);

    // Five scrolls rotate the full ring while both anchors survive in
    // logical slots 0 and 1, which are physical slots 1 and 2.
    for (0..5) |_| s.scrollUp(1);
    try std.testing.expect(s.scrollback_head != 0);
    try std.testing.expectEqual(older, s.scrollbackLine(0).id);
    try std.testing.expectEqual(newer, s.scrollbackLine(1).id);
    try std.testing.expectEqual(Screen.ImageRow.offscreen, s.imageRowForAnchor(older));
    try expectImageAnchorVisible(s, newer, -3);

    s.view_offset = s.scrollbackCount();
    try expectImageAnchorVisible(s, older, 0);
    try expectImageAnchorVisible(s, newer, 1);
    s.view_offset = 0;

    // One more push evicts only the older anchor. The newer anchor is
    // offscreen, not evicted, until the following push removes it too.
    s.scrollUp(1);
    try std.testing.expectEqual(Screen.ImageRow.evicted, s.imageRowForAnchor(older));
    try std.testing.expectEqual(Screen.ImageRow.offscreen, s.imageRowForAnchor(newer));
    s.view_offset = s.scrollbackCount();
    try expectImageAnchorVisible(s, newer, 0);
    s.scrollUp(1);
    try std.testing.expectEqual(Screen.ImageRow.evicted, s.imageRowForAnchor(newer));
}

test "imageRowForAnchor preserves surviving anchors across capacity shrink" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 8, 2);
    defer s.deinit();
    try s.setScrollbackCapacity(5);

    for (0..7) |_| s.scrollUp(1);
    try std.testing.expect(s.scrollback_head != 0);
    const dropped = s.scrollbackLine(0).id;
    const surviving = s.scrollbackLine(2).id;
    s.view_offset = 3;
    try expectImageAnchorVisible(s, dropped, -2);
    try expectImageAnchorVisible(s, surviving, 0);

    try s.setScrollbackCapacity(3);
    try std.testing.expectEqual(Screen.ImageRow.evicted, s.imageRowForAnchor(dropped));
    try expectImageAnchorVisible(s, surviving, 0);
    s.view_offset = 0;
    try std.testing.expectEqual(Screen.ImageRow.offscreen, s.imageRowForAnchor(surviving));

    const active_anchor = s.buf()[0].id;
    try s.setScrollbackCapacity(0);
    try std.testing.expectEqual(@as(u32, 0), s.scrollbackCount());
    try std.testing.expectEqual(Screen.ImageRow.evicted, s.imageRowForAnchor(surviving));
    try expectImageAnchorVisible(s, active_anchor, 0);
}

test "emitImage stamps an anchor id from the placement row" {
    const Sink = struct {
        var anchor: u64 = 0;
        var fired: bool = false;
        fn img(_: ?*anyopaque, ev: Screen.ImageEvent) void {
            anchor = ev.anchor_id;
            fired = true;
        }
    };
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 8, 5);
    defer s.deinit();
    s.sink = .{ .on_image = Sink.img };
    s.row = 3;

    Sink.fired = false;
    const px = [_]u8{ 0, 0, 0, 0 };
    s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 3, .col = 0 });
    try std.testing.expect(Sink.fired);
    try std.testing.expectEqual(s.buf()[3].id, Sink.anchor);
}

test "emitImage retains one placement per (image_id, placement_id), not one per redraw" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 8, 5);
    defer s.deinit();
    s.retain_images = true;

    // A spinner: two cells, re-placed 50 times each, exactly what a TUI
    // status line does. Only the newest of each may be retained.
    const px = [_]u8{ 0, 0, 0, 0 };
    var frame: u32 = 0;
    while (frame < 50) : (frame += 1) {
        s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 4, .col = 0, .image_id = 7, .placement_id = 100 });
        s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 4, .col = 1, .image_id = 7, .placement_id = 101 });
    }
    try std.testing.expectEqual(@as(usize, 2), s.retained_images.items.len);
    try std.testing.expectEqual(@as(usize, 2 * px.len), s.retained_image_bytes);

    // A second image_id is a different placement, not a replacement.
    s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 4, .col = 0, .image_id = 8, .placement_id = 100 });
    try std.testing.expectEqual(@as(usize, 3), s.retained_images.items.len);

    // Anonymous placements (sixel/iTerm2, image_id 0) legitimately stack:
    // the store does not replace them either.
    s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 0, .col = 0 });
    s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 1, .col = 0 });
    try std.testing.expectEqual(@as(usize, 5), s.retained_images.items.len);
}

test "retained image count bounds empty and tiny anonymous placements in FIFO order" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 8, 2);
    defer s.deinit();
    s.retain_images = true;
    const px = [_]u8{ 1, 2, 3, 4 };
    for (0..Screen.RETAIN_IMAGE_COUNT + 100) |i| {
        s.emitImage(.{ .width = 1, .height = 1, .rgba = if (i % 2 == 0) &.{} else &px, .row = 0, .col = 0, .placement_id = @intCast(i) });
    }
    try std.testing.expectEqual(Screen.RETAIN_IMAGE_COUNT, s.retained_images.items.len);
    try std.testing.expectEqual(Screen.RETAIN_IMAGE_COUNT / 2 * px.len, s.retained_image_bytes);
    for (s.retained_images.items, 100..) |ri, expected| {
        try std.testing.expectEqual(expected, ri.ev.placement_id);
    }
    s.pruneRetainedImages(.{ .what = 'a' });
    try std.testing.expectEqual(@as(usize, 0), s.retained_images.items.len);
    try std.testing.expectEqual(@as(usize, 0), s.retained_image_bytes);
}

test "retained image byte eviction compacts a prefix and delete preserves survivor order" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 8, 2);
    defer s.deinit();
    s.retain_images = true;
    const px = [_]u8{ 1, 2, 3, 4 };
    for (0..100) |i| {
        s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 0, .col = 0, .placement_id = @intCast(i), .z_index = @intCast(i % 2) });
    }
    const large = try std.testing.allocator.alloc(u8, Screen.RETAIN_IMAGE_BUDGET - 16);
    defer std.testing.allocator.free(large);
    @memset(large, 0);
    s.emitImage(.{ .width = 1, .height = 1, .rgba = large, .row = 0, .col = 0, .placement_id = 100, .z_index = 1 });
    try std.testing.expectEqual(@as(usize, 5), s.retained_images.items.len);
    try std.testing.expectEqual(Screen.RETAIN_IMAGE_BUDGET, s.retained_image_bytes);
    s.pruneRetainedImages(.{ .what = 'z', .z = 1 });
    try std.testing.expectEqual(@as(usize, 2), s.retained_images.items.len);
    try std.testing.expectEqual(@as(u32, 96), s.retained_images.items[0].ev.placement_id);
    try std.testing.expectEqual(@as(u32, 98), s.retained_images.items[1].ev.placement_id);
    try std.testing.expectEqual(@as(usize, 8), s.retained_image_bytes);
}

test "retained positional deletion follows anchors rather than stale rows or viewport" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 8, 3);
    defer s.deinit();
    try s.setScrollbackCapacity(8);
    s.retain_images = true;
    const px = [_]u8{ 1, 2, 3, 4 };
    s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 2, .col = 0, .image_id = 1 });
    s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 0, .col = 1, .image_id = 2, .cells_high = 2 });
    s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 2, .col = 2, .image_id = 3, .anchor_id = std.math.maxInt(u64) });
    s.scrollUp(1);
    s.view_offset = 1;
    s.pruneRetainedImages(.{ .what = 'p', .x = 0, .y = 2 });
    try std.testing.expectEqual(@as(usize, 3), s.retained_images.items.len);
    s.pruneRetainedImages(.{ .what = 'p', .x = 0, .y = 1 });
    try std.testing.expectEqual(@as(usize, 2), s.retained_images.items.len);
    // The top anchor is in history, but its second cell row is still live.
    s.pruneRetainedImages(.{ .what = 'p', .x = 1, .y = 0 });
    try std.testing.expectEqual(@as(usize, 1), s.retained_images.items.len);
    s.pruneRetainedImages(.{ .what = 'y', .y = 2 });
    try std.testing.expectEqual(@as(u32, 3), s.retained_images.items[0].ev.image_id);
    s.pruneRetainedImages(.{ .what = 'i', .image_id = 3 });
    try std.testing.expectEqual(@as(usize, 0), s.retained_image_bytes);
}

test "retained positional deletion succeeds with all allocations denied" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    for ("cCpPqQxXyY") |what| {
        var s = try Screen.init(std.testing.allocator, &pool, 8, 3);
        defer s.deinit();
        try s.setScrollbackCapacity(8);
        s.retain_images = true;
        const px = [_]u8{ 1, 2, 3, 4 };
        s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 2, .col = 1, .z_index = 2 });
        s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 0, .col = 1, .z_index = 2, .cells_high = 3 });
        s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 1, .col = 1, .z_index = 2 });
        s.retained_images.items[2].ev.anchor_id = 0; // Legacy pinned placement.
        s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 1, .col = 1, .z_index = 2, .anchor_id = std.math.maxInt(u64) });
        s.scrollUp(1);
        s.view_offset = 1;
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
        s.allocator = failing.allocator();
        s.pruneRetainedImages(.{ .what = what, .x = 1, .y = 1, .z = 2 });
        s.allocator = std.testing.allocator;
        try std.testing.expect(!failing.has_induced_failure);
        try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
        try std.testing.expectEqual(@as(usize, 1), s.retained_images.items.len);
        try std.testing.expectEqual(@as(usize, 4), s.retained_image_bytes);
        try std.testing.expectEqual(std.math.maxInt(u64), s.retained_images.items[0].ev.anchor_id);
    }
}

test "batch line lookup resolves unordered large history duplicates and missing anchors without allocation" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 2, 3);
    defer s.deinit();
    try s.setScrollbackCapacity(70000);
    const missing = s.nextLineId();
    for (0..70000) |_| s.scrollUp(1);
    const evicted = s.scrollbackLine(0).id;
    s.scrollDown(1);
    s.scrollUp(2);
    try std.testing.expect(s.scrollback_head != 0);
    // A real reverse-scroll produces nonmonotonic history, not just a fixture edit.
    try std.testing.expect(s.scrollbackLine(69998).id > s.scrollbackLine(69999).id);
    var requests: [Screen.RETAIN_IMAGE_COUNT]Screen.LineIdRequest = undefined;
    var expected: [Screen.RETAIN_IMAGE_COUNT]?i32 = undefined;
    for (&requests, &expected, 0..) |*request, *row, index| {
        const history_row = 69999 - index * 13;
        request.* = .{ .line_id = if (index % 2 == 0) s.scrollbackLine(@intCast(history_row)).id else missing, .row = 99 };
        row.* = if (index % 2 == 0) @intCast(@as(i64, @intCast(history_row)) - 70000) else null;
    }
    requests[0].line_id = s.scrollbackLine(69998).id;
    expected[0] = -2;
    requests[2].line_id = s.scrollbackLine(69999).id;
    expected[2] = -1;
    requests[4].line_id = s.scrollbackLine(69998).id;
    expected[4] = -2;
    requests[6].line_id = 0;
    expected[6] = null;
    requests[8].line_id = evicted;
    expected[8] = null;
    requests[10].line_id = s.active[1].id;
    expected[10] = 1;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    s.allocator = failing.allocator();
    s.resolveLineIdRows(&requests);
    s.allocator = std.testing.allocator;
    try std.testing.expect(!failing.has_induced_failure);
    for (requests, expected) |request, row| try std.testing.expectEqual(row, request.row);

    s.toggleAltScreen(true);
    requests[0].line_id = s.alt.?[2].id;
    s.resolveLineIdRows(requests[0..3]);
    try std.testing.expectEqual(@as(?i32, 2), requests[0].row);
    try std.testing.expectEqual(@as(?i32, null), requests[1].row);
    try std.testing.expectEqual(@as(?i32, null), requests[2].row);
}

test "retained deletion bounds oversized restored placements before using stack scratch" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 2, 2);
    defer s.deinit();
    s.retain_images = true;
    // Snapshot decoding appends directly instead of passing through emitImage.
    const count = Screen.RETAIN_IMAGE_COUNT + 8;
    for (0..count) |index| {
        const owned = try std.testing.allocator.dupe(u8, &.{});
        errdefer std.testing.allocator.free(owned);
        try s.retained_images.append(std.testing.allocator, .{
            .owned = owned,
            .ev = .{ .width = 1, .height = 1, .rgba = owned, .row = 0, .col = 0, .anchor_id = s.active[if (index == count - 1) 1 else 0].id, .placement_id = @intCast(index) },
        });
    }
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    s.allocator = failing.allocator();
    s.pruneRetainedImages(.{ .what = 'y', .y = 1 });
    s.allocator = std.testing.allocator;
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expectEqual(Screen.RETAIN_IMAGE_COUNT - 1, s.retained_images.items.len);
    for (s.retained_images.items, 8..) |ri, index| try std.testing.expectEqual(index, ri.ev.placement_id);
}

test "retained reanchor matches explicit wide-cell position oracle" {
    const Position = @import("reflow.zig").Position;
    const Case = struct { width: u16, positions: [12]Position };
    const cases = [_]Case{
        .{ .width = 1, .positions = .{
            .{ .row = 0, .col = 0 }, .{ .row = 1, .col = 0 }, .{ .row = 2, .col = 0 },
            .{ .row = 2, .col = 0 }, .{ .row = 2, .col = 0 }, .{ .row = 3, .col = 0 },
            .{ .row = 4, .col = 0 }, .{ .row = 5, .col = 0 }, .{ .row = 5, .col = 0 },
            .{ .row = 6, .col = 0 }, .{ .row = 6, .col = 0 }, .{ .row = 6, .col = 0 },
        } },
        .{ .width = 2, .positions = .{
            .{ .row = 0, .col = 0 }, .{ .row = 0, .col = 1 }, .{ .row = 1, .col = 0 },
            .{ .row = 1, .col = 0 }, .{ .row = 1, .col = 1 }, .{ .row = 2, .col = 0 },
            .{ .row = 2, .col = 1 }, .{ .row = 3, .col = 0 }, .{ .row = 3, .col = 1 },
            .{ .row = 4, .col = 0 }, .{ .row = 4, .col = 1 }, .{ .row = 4, .col = 1 },
        } },
        .{ .width = 4, .positions = .{
            .{ .row = 0, .col = 0 }, .{ .row = 0, .col = 1 }, .{ .row = 0, .col = 2 },
            .{ .row = 0, .col = 2 }, .{ .row = 0, .col = 3 }, .{ .row = 1, .col = 0 },
            .{ .row = 1, .col = 1 }, .{ .row = 1, .col = 2 }, .{ .row = 1, .col = 3 },
            .{ .row = 2, .col = 0 }, .{ .row = 2, .col = 1 }, .{ .row = 2, .col = 2 },
        } },
        .{ .width = 7, .positions = .{
            .{ .row = 0, .col = 0 }, .{ .row = 0, .col = 1 }, .{ .row = 0, .col = 2 },
            .{ .row = 0, .col = 2 }, .{ .row = 0, .col = 3 }, .{ .row = 0, .col = 4 },
            .{ .row = 0, .col = 5 }, .{ .row = 1, .col = 0 }, .{ .row = 1, .col = 1 },
            .{ .row = 2, .col = 0 }, .{ .row = 2, .col = 1 }, .{ .row = 2, .col = 2 },
        } },
    };
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    for (cases) |case| {
        var s = try Screen.init(std.testing.allocator, &pool, 3, 4);
        defer s.deinit();
        try s.setScrollbackCapacity(8);
        s.retain_images = true;
        // Logical content is ab<W>cd<V>, then z; row 0 ends in a structural blank.
        s.active[0].cells[0].rune = 'a';
        s.active[0].cells[1].rune = 'b';
        s.active[1].cells[0] = .{ .rune = 0x754C, .flags = cell_mod.FLAG_WIDE_LEFT };
        s.active[1].cells[1] = .{ .flags = cell_mod.FLAG_WIDE_CONT };
        s.active[1].cells[2].rune = 'c';
        s.active[1].continues_above = true;
        s.active[2].cells[0].rune = 'd';
        s.active[2].cells[1] = .{ .rune = 0x754D, .flags = cell_mod.FLAG_WIDE_LEFT };
        s.active[2].cells[2] = .{ .flags = cell_mod.FLAG_WIDE_CONT };
        s.active[2].continues_above = true;
        s.active[3].cells[0].rune = 'z';
        s.row = 3;
        const px = [_]u8{ 1, 2, 3, 4 };
        for (0..12) |index| {
            const source = 11 - index;
            s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = @intCast(source / 3), .col = @intCast(source % 3), .placement_id = @intCast(source) });
        }
        try s.resize(case.width, 4);
        try std.testing.expectEqual(@as(usize, 12), s.retained_images.items.len);
        for (s.retained_images.items, 0..) |ri, index| {
            const expected = case.positions[11 - index];
            const sb_count = s.scrollbackCount();
            const line = if (expected.row < sb_count) s.scrollbackLine(@intCast(expected.row)) else &s.active[expected.row - sb_count];
            try std.testing.expectEqual(11 - index, ri.ev.placement_id);
            try std.testing.expectEqual(expected.col, ri.ev.col);
            try std.testing.expectEqual(line.id, ri.ev.anchor_id);
            try std.testing.expectEqual(expected.row -| sb_count, ri.ev.row);
        }
    }
}

test "retained reanchor batches large history and long logical lines with dead anchors" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    for ([_]bool{ false, true }) |wrapped| {
        var s = try Screen.init(std.testing.allocator, &pool, 2, 2);
        defer s.deinit();
        try s.setScrollbackCapacity(70000);
        s.retain_images = true;
        for (0..70000) |_| {
            for (s.active) |*ln| {
                for (ln.cells) |*cell| cell.rune = 'x';
                ln.continues_above = wrapped;
            }
            s.scrollUp(1);
        }
        for (s.active) |*ln| {
            for (ln.cells) |*cell| cell.rune = 'x';
            ln.continues_above = wrapped;
        }
        const px = [_]u8{ 1, 2, 3, 4 };
        for (0..2048) |i| {
            // Reverse anchor order ensures sorting never changes replay order.
            const row = 69999 - i * 31;
            s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 0, .col = 1, .placement_id = @intCast(i), .anchor_id = s.scrollbackLine(@intCast(row)).id });
            s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 0, .col = 0, .anchor_id = std.math.maxInt(u64) });
        }
        try s.resize(3, 2);
        try std.testing.expectEqual(@as(usize, 2048), s.retained_images.items.len);
        try std.testing.expectEqual(@as(usize, 2048 * px.len), s.retained_image_bytes);
        for (s.retained_images.items, 0..) |ri, i| {
            const old_row = 69999 - i * 31;
            const row = if (wrapped) (old_row * 2 + 1) / 3 else old_row;
            const col = if (wrapped) (old_row * 2 + 1) % 3 else 1;
            try std.testing.expectEqual(i, ri.ev.placement_id);
            try std.testing.expectEqual(col, ri.ev.col);
            const line = if (row < s.scrollbackCount()) s.scrollbackLine(@intCast(row)) else &s.active[row - s.scrollbackCount()];
            try std.testing.expectEqual(line.id, ri.ev.anchor_id);
        }
    }
}

test "retained reanchor drops destinations evicted by the new history cap" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 8, 2);
    defer s.deinit();
    try s.setScrollbackCapacity(1);
    s.retain_images = true;
    s.row = 1;
    s.col = 7;
    for (s.active) |*ln| for (ln.cells) |*cell| {
        cell.rune = 'x';
    };
    const px = [_]u8{ 1, 2, 3, 4 };
    s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 0, .col = 0 });
    s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 1, .col = 7 });
    try s.resize(2, 2);
    try std.testing.expectEqual(@as(usize, 1), s.retained_images.items.len);
    try std.testing.expectEqual(s.active[1].id, s.retained_images.items[0].ev.anchor_id);
    try std.testing.expectEqual(@as(usize, 4), s.retained_image_bytes);
}

test "retained reanchor allocation failures leave pixels anchors and screen unchanged" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var s = try Screen.init(std.testing.allocator, &pool, 4, 2);
        defer s.deinit();
        s.retain_images = true;
        for (s.active) |*ln| ln.cells[0].rune = 'x';
        const px = [_]u8{ 1, 2, 3, 4 };
        s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 1, .col = 0 });
        s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 0, .col = 0, .anchor_id = std.math.maxInt(u64) });
        const before = ReflowState.capture(s);
        const anchor = s.retained_images.items[0].ev.anchor_id;
        const pixels = s.retained_images.items[0].owned.ptr;
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        s.allocator = failing.allocator();
        const result = s.resize(6, 2);
        s.allocator = std.testing.allocator;
        if (!failing.has_induced_failure) {
            try result;
            try std.testing.expect(fail_index > 0);
            try std.testing.expectEqual(@as(usize, 1), s.retained_images.items.len);
            break;
        }
        try std.testing.expectError(error.OutOfMemory, result);
        try before.expectUnchanged(s);
        try std.testing.expectEqual(@as(usize, 2), s.retained_images.items.len);
        try std.testing.expectEqual(@as(usize, 8), s.retained_image_bytes);
        try std.testing.expectEqual(anchor, s.retained_images.items[0].ev.anchor_id);
        try std.testing.expectEqual(pixels, s.retained_images.items[0].owned.ptr);
        try std.testing.expectEqualSlices(u8, &px, s.retained_images.items[0].ev.rgba);
        try std.testing.expectEqual(std.math.maxInt(u64), s.retained_images.items[1].ev.anchor_id);
        try s.resize(6, 2);
        try std.testing.expectEqual(@as(usize, 1), s.retained_images.items.len);
    }
}

test "reflow re-anchors retained placements onto the rewrapped lines" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 4);
    defer s.deinit();
    s.retain_images = true;

    // Text on every row (reflow trims trailing blank lines away), one
    // placement on row 2, one on row 3, then a width change that rewraps
    // nothing but restamps every line id.
    for (s.active) |*ln| ln.cells[0].rune = 'x';
    const px = [_]u8{ 0, 0, 0, 0 };
    s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 2, .col = 1, .image_id = 1 });
    s.emitImage(.{ .width = 1, .height = 1, .rgba = &px, .row = 3, .col = 0, .image_id = 2 });
    const before_a = s.retained_images.items[0].ev.anchor_id;
    try std.testing.expect(before_a != 0);

    try s.resize(12, 4);
    try std.testing.expectEqual(@as(usize, 2), s.retained_images.items.len);
    const a = s.retained_images.items[0].ev;
    const b = s.retained_images.items[1].ev;
    // Fresh ids, but each anchor names the line its content moved to.
    try std.testing.expect(a.anchor_id != before_a);
    try std.testing.expectEqual(s.buf()[2].id, a.anchor_id);
    try std.testing.expectEqual(s.buf()[3].id, b.anchor_id);
    try std.testing.expectEqual(@as(u16, 2), a.row);
    try std.testing.expectEqual(@as(u16, 1), a.col);
    try std.testing.expect(s.imageRowForAnchor(a.anchor_id) == .visible);

    // An anchor whose line already left the ring is dropped, not kept
    // pinned to a row it has nothing to do with.
    s.retained_images.items[1].ev.anchor_id = 1; // older than anything alive
    try s.resize(14, 4);
    try std.testing.expectEqual(@as(usize, 1), s.retained_images.items.len);
    try std.testing.expectEqual(@as(u32, 1), s.retained_images.items[0].ev.image_id);
}

test "contentHash detects visible change, ignores identical repaint" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 20, 4);
    defer s.deinit();

    const h0 = s.contentHash();

    // Print "hi" — visible change → hash differs.
    s.apply(.{ .print = 'h' });
    s.apply(.{ .print = 'i' });
    const h1 = s.contentHash();
    try std.testing.expect(h1 != h0);

    // Repaint the exact same thing at the same spot: home the cursor and
    // print "hi" again. No visible change → hash returns to h1.
    s.apply(.{
        .csi = blk: {
            var ev = Event.Csi{};
            ev.final = 'H'; // CUP → row1,col1
            break :blk ev;
        },
    });
    s.apply(.{ .print = 'h' });
    s.apply(.{ .print = 'i' });
    try std.testing.expectEqual(h1, s.contentHash());

    // Change one cell → hash differs again.
    s.apply(.{ .csi = blk: {
        var ev = Event.Csi{};
        ev.final = 'H';
        break :blk ev;
    } });
    s.apply(.{ .print = 'H' }); // 'H' instead of 'h'
    try std.testing.expect(s.contentHash() != h1);
}

test "next_line_id advances on scroll, not on in-place print" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();

    // Printing into an existing (blank) row births no new line — the
    // activity drain would fall through to the content hash.
    const before_print = s.next_line_id;
    s.apply(.{ .print = 'x' });
    try std.testing.expectEqual(before_print, s.next_line_id);

    // Scrolling births new lines — the activity drain can short-circuit
    // (definite visible change) without hashing.
    const before_scroll = s.next_line_id;
    s.scrollUp(1);
    try std.testing.expect(s.next_line_id > before_scroll);
}

test "OSC 1337 SetProfile fires sink" {
    const Sink = struct {
        var name: [64]u8 = undefined;
        var name_len: usize = 0;
        fn setProfile(_: ?*anyopaque, n: []const u8) void {
            @memcpy(name[0..n.len], n);
            name_len = n.len;
        }
    };
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 2);
    defer s.deinit();
    s.sink = .{ .on_set_profile = Sink.setProfile };

    Sink.name_len = 0;
    s.onOsc("1337;SetProfile=Solarized");
    try std.testing.expectEqualStrings("Solarized", Sink.name[0..Sink.name_len]);
}

test "SGR 38 colon form with colorspace slot still parses fg" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 2);
    defer s.deinit();
    var ev = Event.Csi{};
    ev.final = 'm';
    ev.n_params = 6;
    ev.params[0] = 38;
    ev.params[1] = 2;
    ev.params[2] = 0; // colorspace
    ev.params[3] = 1;
    ev.params[4] = 2;
    ev.params[5] = 3;
    var k: usize = 1;
    while (k <= 5) : (k += 1) ev.setSub(k, true);
    s.csi(ev);
    const e = pool.get(s.cur_style);
    try std.testing.expectEqual(@as(u8, 1), e.fg.rgb.r);
    try std.testing.expectEqual(@as(u8, 2), e.fg.rgb.g);
    try std.testing.expectEqual(@as(u8, 3), e.fg.rgb.b);
}

test "OSC 133 C/D fire cmd start/end sinks with exit code" {
    const TestSink = struct {
        var starts: u32 = 0;
        var ends: u32 = 0;
        var last_exit: i32 = -1;
        fn cmdStart(_: ?*anyopaque) void {
            starts += 1;
        }
        fn cmdEnd(_: ?*anyopaque, exit: i32) void {
            ends += 1;
            last_exit = exit;
        }
    };
    TestSink.starts = 0;
    TestSink.ends = 0;

    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.sink = .{ .on_cmd_start = TestSink.cmdStart, .on_cmd_end = TestSink.cmdEnd };

    // D with no open zone (attach mid-command): dropped, no callback.
    s.onOsc("133;D;9");
    try std.testing.expectEqual(@as(u32, 0), TestSink.ends);

    s.onOsc("133;C");
    try std.testing.expectEqual(@as(u32, 1), TestSink.starts);
    s.onOsc("133;D;3");
    try std.testing.expectEqual(@as(u32, 1), TestSink.ends);
    try std.testing.expectEqual(@as(i32, 3), TestSink.last_exit);

    // Bare D (no exit field) reports 0; OSC 633 dialect works too.
    s.onOsc("633;C");
    s.onOsc("633;D");
    try std.testing.expectEqual(@as(u32, 2), TestSink.ends);
    try std.testing.expectEqual(@as(i32, 0), TestSink.last_exit);
}

test "line feed on a one-row screen recycles the row into scrollback" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 1);
    defer s.deinit();
    s.printCp('a');
    s.lineFeed();
    // A one-row region is still a region: the row scrolls away.
    try std.testing.expectEqual(@as(u32, 1), s.scrollbackCount());
    try std.testing.expectEqual(@as(u32, 'a'), s.scrollbackLine(0).cells[0].rune);
    try std.testing.expectEqual(@as(u32, 0), s.cellAt(0, 0).rune);
}

test "DL and IL on the bottom margin row erase it" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 3);
    defer s.deinit();
    s.row = 2;
    s.printCp('x');
    s.col = 0;
    s.deleteLines(1);
    try std.testing.expectEqual(@as(u32, 0), s.cellAt(2, 0).rune);

    s.printCp('y');
    s.col = 0;
    s.insertLines(1);
    try std.testing.expectEqual(@as(u32, 0), s.cellAt(2, 0).rune);
}

test "resize to one column keeps a wide glyph instead of failing" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 4, 2);
    defer s.deinit();
    s.printCp(0x754C); // wide
    try s.resize(1, 2);
    try std.testing.expectEqual(@as(u16, 1), s.cols);
    for (s.active) |ln| try std.testing.expectEqual(@as(usize, 1), ln.cells.len);
}

test "autowrap off overwrites the last column for the rest of a print run" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 4, 2);
    defer s.deinit();
    s.autowrap = false;
    var run: Event.PrintRun = .{};
    @memcpy(run.bytes[0..6], "abcdef");
    run.len = 6;
    s.apply(.{ .print_run = run });
    try std.testing.expectEqual(@as(u32, 'a'), s.cellAt(0, 0).rune);
    try std.testing.expectEqual(@as(u32, 'f'), s.cellAt(0, 3).rune);
    try std.testing.expectEqual(@as(u16, 3), s.col);
}

test "splitting a wide pair drops the cluster on the half it blanks" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 2);
    defer s.deinit();
    s.printCp(0x754C); // wide pair at columns 0-1
    s.printCp(0x0301); // cluster keyed at (0, 0)
    try std.testing.expectEqual(@as(usize, 1), s.clusters.count());
    s.col = 1;
    s.printCp('x'); // blanks both halves of the pair
    try std.testing.expectEqual(@as(usize, 0), s.clusters.count());
}

test "a combining mark after a scroll does not attach to the blanked row" {
    var pool = try Pool.init(std.testing.allocator);
    defer pool.deinit();
    var s = try Screen.init(std.testing.allocator, &pool, 10, 2);
    defer s.deinit();
    s.row = 1;
    s.printCp('a');
    s.lineFeed(); // 'a' scrolls up; row 1 is blank again
    s.printCp(0x0301);
    try std.testing.expectEqual(@as(usize, 0), s.clusters.count());
}

test "an out-of-range placeholder diacritic does not corrupt the image id" {
    // The third diacritic is the id's most significant BYTE; the
    // diacritic table runs to 296, so shifting the raw index moves bits
    // out of the u32 and names a different image.
    try std.testing.expectEqual(@as(u32, 5), Screen.placeholderImageId(5, 296));
    try std.testing.expectEqual(@as(u32, 5 | (2 << 24)), Screen.placeholderImageId(5, 2));
    try std.testing.expectEqual(@as(u32, 5), Screen.placeholderImageId(5, null));
}

test "a kitty cell extent past i32 max stays a positive rectangle" {
    try std.testing.expectEqual(@as(i32, 1), Screen.cellExtent(0));
    try std.testing.expectEqual(@as(i32, 3), Screen.cellExtent(3));
    try std.testing.expectEqual(std.math.maxInt(i32), Screen.cellExtent(3_000_000_000));
}
