//! User-facing configuration loaded from ~/.config/sketerm/config.conf.
//!
//! Format: `key = value` per line. `#` starts a comment. Strings are
//! unquoted; values are parsed by type (int/float/bool/string/color).
//! Missing keys fall back to defaults. Unknown keys are ignored
//! (with a stderr warning) so newer configs work on older binaries.
//!
//! Loaded at app start via `Config.load` and re-loaded live — on the
//! `reload_config` action, on SIGUSR1, and (unless `config_auto_reload`
//! is off) whenever the file changes on disk (`ui/configwatch.zig`).

const std = @import("std");
const reflect = @import("util/reflect.zig");
const builtin = @import("builtin");
const lsp_servers = @import("lsp/servers.zig");
const filtersub = @import("web/filtersub.zig");
const atomicwrite = @import("util/atomicwrite.zig");
const readfile = @import("util/readfile.zig");
const predict = @import("mux/predict.zig");
const diag = @import("util/diag.zig");
const socks5_client = @import("mux/socks5_client.zig");
const webroute = @import("web/route.zig");
pub const titlefmt = @import("util/titlefmt.zig");

/// Size cap for config.conf, read and write: `loadFromPath` refuses a
/// larger file and `save` refuses to produce one, so the two agree.
pub const MAX_FILE_BYTES: usize = 64 * 1024;

/// Historical tab-label behaviour: the OSC 0/2 title, verbatim.
pub const default_tab_title = "{{ TITLE }}";

/// One source of truth with the suggestion framework's fallback, so a
/// config that never mentions the key and a template that fails to
/// instantiate land on the same engine.
pub const default_web_search_engine = @import("util/suggest.zig").default_search_template;

/// One `[lsp.<name>]` section. The record lives in src/lsp/servers.zig
/// (with the built-in table and the matching rules) so the LSP client
/// does not have to import the config layer to know what a server is.
pub const LspServer = lsp_servers.Server;

/// Single-line config-load warning to stderr. Centralised so the
/// "sketerm: config: ..." prefix stays consistent across the parser.
fn warnConfig(comptime fmt: []const u8, args: anytype) void {
    diag.print("sketerm: config: " ++ fmt ++ "\n", args);
}

/// Same as warnConfig but tags the source line number — used for
/// per-line parse errors (`sketerm: config:NN: ...`). We pre-format
/// the prefix so the user's `args` stays a separate tuple (Zig's
/// `++` on tuples is comptime-only).
fn warnConfigAt(lineno: usize, comptime fmt: []const u8, args: anytype) void {
    var prefix_buf: [64]u8 = undefined;
    const prefix = std.fmt.bufPrint(&prefix_buf, "sketerm: config:{d}: ", .{lineno}) catch "sketerm: config: ";
    diag.print("{s}", .{prefix});
    diag.print(fmt ++ "\n", args);
}

pub const CursorShape = enum { block, underline, bar };

/// What happens when a pane's shell exits. `close` removes the
/// pane (current behaviour). `restart` respawns the configured
/// shell. `hold` keeps the pane open with an exit-status banner
/// so users can see why a command died.
pub const ExitAction = enum { close, restart, hold };

/// Where a forwarded app's primary window renders: free-floating
/// window (the tab keeps the app log + a raise banner), or embedded
/// interactively inside the tab (pop-out available either way).
pub const AppView = enum { window, tab };

/// `app_video_codec`: the viewer's forwarded-app video preference.
pub const AppVideoCodec = @import("wlhost/vcodec.zig").Preference;

/// Which GtkIMContext implementation the keyboard faces use.
///
/// There is no value that gives both compose/dead keys and real input
/// methods (see src/ui/imhost.zig for the mechanism):
///
/// - `simple` — GTK's in-process Compose tables. Dead keys (`^`+`e` ->
///   `ê`, AltGr sequences, Compose) always work; no CJK/IME support.
/// - `multi` — GTK's per-display IM module, i.e. real input methods
///   (ibus/fcitx, candidate windows). On Wayland the module GTK picks
///   has no compose engine, so dead keys survive only if the
///   compositor's own IME composes them (GNOME/ibus yes; bare
///   KWin/sway no).
/// - `auto` — `multi` where the user has visibly configured an input
///   method (`$GTK_IM_MODULE` or the `gtk-im-module` GtkSettings
///   property naming something other than none/simple), `simple`
///   otherwise. GNOME/ibus sessions often set NEITHER, so IME users
///   there may have to say `input_method = multi` explicitly.
///
/// Deliberate asymmetry under `auto`: the TERMINAL always resolves to
/// `simple` (its dead-key behaviour is what users type shells with and
/// `auto` must not be able to take it away), while the editor and the
/// forwarded-app host IM follow the heuristic. An explicit `simple` or
/// `multi` overrides every face.
pub const InputMethod = enum { auto, simple, multi };

/// Colour space antialiased glyph coverage (and image alpha) is
/// blended in. Ghostty's `alpha-blending` key, which it shipped as
/// `text-blending` first; the value names are kept identical so its
/// documentation transfers.
///
/// - `native` — blend in the framebuffer's own (sRGB-encoded) space.
///   Physically wrong (sRGB values are not proportional to light) but
///   it is what every terminal did for decades, so it is the default.
/// - `linear` — blend in linear light. Removes the dark fringe that
///   complementary colours (red on green) produce at glyph edges, at
///   the cost of dark text reading thinner and light text thicker.
/// - `linear_corrected` — `linear` plus a per-fragment coverage
///   correction that restores `native`'s apparent stem weight, so the
///   fringe goes without the weight shift.
///
/// `linear-corrected` (ghostty's spelling) parses too.
/// `web_popup_policy`: what a browser pane does with `window.open`.
/// Kept here rather than in `src/ui/webface.zig` because `config.zig`
/// is compiled into `sketerm-mux`, which must not reach into `ui/`.
pub const WebPopupPolicy = enum(u8) {
    /// Open popups a user interaction produced, block the rest.
    block_gestureless = 0,
    allow = 1,
    block_all = 2,
};

pub const TextBlending = enum(u8) {
    native = 0,
    linear = 1,
    linear_corrected = 2,

    /// Whether the render path has to detour through the linear-light
    /// offscreen target. `native` renders straight to the GtkGLArea
    /// framebuffer and costs nothing.
    pub fn needsLinearTarget(self: TextBlending) bool {
        return self != .native;
    }
};

/// AdwTabBar position relative to the window.
pub const TabPosition = enum { top, bottom };

/// `tab_close_parent`: closing a tab that has child tabs (tree-style
/// tabs) either promotes the children or closes the whole subtree.
/// Defined here (not in `src/ui/tabforest.zig`) for the same reason
/// as WebPopupPolicy: config.zig is compiled into `sketerm-mux`.
pub const TabCloseParent = enum(u8) { promote = 0, close_subtree = 1 };

/// `tab_child_insert`: where a new child tab lands among its siblings.
pub const TabChildInsert = enum(u8) { last = 0, first = 1 };

/// What a middle / right click does when the running app isn't in
/// mouse-report mode. `menu` only makes sense for right-click.
pub const MouseAction = enum { menu, paste_primary, paste_clipboard, none };

/// Custom keybinding entry: action name + accelerator string. Action
/// names are stable across versions (defined in `ui/input.zig`). The
/// accelerator is a GTK accelerator string (e.g. `<Control><Shift>t`)
/// — empty string unbinds.
pub const KeybindEntry = struct {
    name: []const u8,
    accel: []const u8,
};

/// A codepoint range routed to a specific font family, from a
/// `symbol_map.<name> = U+E0A0-U+E0A3 <family>` line. Consulted
/// before the primary face, so the mapped font wins even when the
/// main font has glyphs of its own in that range.
pub const SymbolMap = struct {
    name: []const u8,
    lo: u32 = 0,
    hi: u32 = 0,
    family: []const u8 = "",
};

/// `U+E0A0-U+E0A3 Some Family` or `U+E0A0 Some Family` (a single
/// codepoint). The `U+` prefix is optional on either end.
pub fn parseSymbolMap(name: []const u8, value: []const u8) !SymbolMap {
    const trimmed = std.mem.trim(u8, value, " \t");
    const sp = std.mem.indexOfAny(u8, trimmed, " \t") orelse return error.BadSymbolMap;
    const range = trimmed[0..sp];
    const family = std.mem.trim(u8, trimmed[sp + 1 ..], " \t");
    if (family.len == 0) return error.BadSymbolMap;

    const r = try parseCodepointRange(range);
    return .{ .name = name, .lo = r.lo, .hi = r.hi, .family = family };
}

pub const CodepointRange = struct { lo: u32, hi: u32 };

/// The range half of a `symbol_map` value: `U+E0A0-U+E0A3`, `E0A0-E0A3`
/// or a single codepoint. Split out from `parseSymbolMap` so the
/// Preferences dialog can validate the range field on its own with
/// exactly the parser's rules.
pub fn parseCodepointRange(range: []const u8) !CodepointRange {
    const t = std.mem.trim(u8, range, " \t");
    var lo_s = t;
    var hi_s = t;
    if (std.mem.indexOfScalar(u8, t, '-')) |dash| {
        lo_s = t[0..dash];
        hi_s = t[dash + 1 ..];
    }
    const lo = try parseCodepoint(lo_s);
    const hi = try parseCodepoint(hi_s);
    if (hi < lo) return error.BadSymbolMap;
    return .{ .lo = lo, .hi = hi };
}

/// Render a range back in the form the serialiser writes, so a UI can
/// show what will land in the file. Needs 32 bytes.
pub fn formatCodepointRange(buf: []u8, lo: u32, hi: u32) []const u8 {
    if (lo == hi) return std.fmt.bufPrint(buf, "U+{X}", .{lo}) catch "";
    return std.fmt.bufPrint(buf, "U+{X}-U+{X}", .{ lo, hi }) catch "";
}

fn parseCodepoint(text: []const u8) !u32 {
    var s = std.mem.trim(u8, text, " \t");
    if (s.len > 2 and (std.mem.startsWith(u8, s, "U+") or std.mem.startsWith(u8, s, "u+"))) s = s[2..];
    if (s.len > 2 and (std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X"))) s = s[2..];
    if (s.len == 0) return error.BadSymbolMap;
    const v = std.fmt.parseInt(u32, s, 16) catch return error.BadSymbolMap;
    if (v > 0x10FFFF) return error.BadSymbolMap;
    return v;
}

/// What activating a hint does; `command` runs `HintRule.command` with {match} substituted.
pub const HintAction = @import("hint_action.zig").Action;

/// One user-defined hint rule, from `hint.<name>.*` lines. The
/// pattern is a POSIX extended regular expression matched against
/// each visible row's text; an invalid one disables just that rule.
pub const HintRule = struct {
    name: []const u8,
    pattern: []const u8 = "",
    action: HintAction = .copy,
    /// Shell command for `action = command`. `{match}` is replaced
    /// with the matched text, shell-quoted.
    command: []const u8 = "",
};

/// Why a `symbol_map.<name>` / `hint.<name>` entry name was rejected.
pub const NameError = error{ EmptyName, NameTooLong, NameBadChar, DuplicateName };

/// A name usable as the `<name>` of a prefix-keyed family. The parser
/// splits a line at the first `=` and trims, so a name may not carry
/// `=`, whitespace or a control byte; `#`, `[` and `]` are refused
/// because they start a comment or a section header; `.` because
/// `hint.<name>.<field>` splits on the LAST dot and a name ending in
/// a field name would be unreadable. Non-ASCII is allowed — a family
/// nickname is the user's business.
pub fn checkEntryName(name: []const u8) NameError!void {
    if (name.len == 0) return error.EmptyName;
    if (name.len > 64) return error.NameTooLong;
    for (name) |ch| {
        if (ch < 0x21 or ch == 0x7f) return error.NameBadChar;
        switch (ch) {
            '=', '#', '[', ']', '.' => return error.NameBadChar,
            else => {},
        }
    }
}

/// One-line reason for a `NameError`, for a dialog to show verbatim.
pub fn nameErrorText(err: NameError) []const u8 {
    return switch (err) {
        error.EmptyName => "Name cannot be empty.",
        error.NameTooLong => "Name is longer than 64 characters.",
        error.NameBadChar => "Name may not contain spaces or any of = # [ ] .",
        error.DuplicateName => "An entry with that name already exists.",
    };
}

/// Why a `hint_alphabet` was rejected. Mirrors the runtime rule in
/// `ui/hints.zig`: an alphabet that cannot label things is ignored.
pub const AlphabetError = error{ AlphabetTooShort, AlphabetTooLong, AlphabetNotPrintable, AlphabetDuplicate };

pub fn checkHintAlphabet(alphabet: []const u8) AlphabetError!void {
    if (alphabet.len < 2) return error.AlphabetTooShort;
    if (alphabet.len > 64) return error.AlphabetTooLong;
    for (alphabet, 0..) |ch, i| {
        if (ch <= ' ' or ch > '~') return error.AlphabetNotPrintable;
        for (alphabet[i + 1 ..]) |other| {
            if (other == ch) return error.AlphabetDuplicate;
        }
    }
}

/// The alphabet if it can label matches, else null (caller falls back
/// to the built-in set). The single implementation behind both the
/// hint-mode runtime and the Preferences validation.
pub fn validHintAlphabet(alphabet: []const u8) ?[]const u8 {
    checkHintAlphabet(alphabet) catch return null;
    return alphabet;
}

pub fn alphabetErrorText(err: AlphabetError) []const u8 {
    return switch (err) {
        error.AlphabetTooShort => "Needs at least two characters.",
        error.AlphabetTooLong => "At most 64 characters.",
        error.AlphabetNotPrintable => "Printable ASCII only, no spaces.",
        error.AlphabetDuplicate => "A character is repeated — two matches would get the same label.",
    };
}

/// Whether a hint rule's pattern compiles as a POSIX extended regex.
/// NOT a parse rule: the config parser stores any pattern and
/// `ui/hints.zig` silently drops the rule if it fails to compile, so
/// this exists only so a dialog can warn instead of the rule dying
/// invisibly. An over-long pattern is reported as fine rather than
/// broken — refusing to check is not evidence of a fault.
pub fn hintPatternCompiles(pattern: []const u8) bool {
    if (pattern.len == 0) return false;
    if (pattern.len >= 1024) return true;
    const c = @import("c.zig").c;
    var pat_z: [1024]u8 = undefined;
    @memcpy(pat_z[0..pattern.len], pattern);
    pat_z[pattern.len] = 0;
    // glibc's regex_t carries bitfields translate-c cannot model, so
    // it is opaque to Zig and cannot be a stack local (same dance as
    // ui/hints.zig).
    const buf = std.c.malloc(256) orelse return true;
    defer std.c.free(buf);
    const re: *c.regex_t = @ptrCast(@alignCast(buf));
    if (c.regcomp(re, @ptrCast(&pat_z), c.REG_EXTENDED) != 0) return false;
    c.regfree(re);
    return true;
}

/// Which half of a light/dark pair is in force.
pub const ColorScheme = enum { light, dark };

/// A partial override of a `ProfileSettings` colour set, parsed from
/// the `light.<key>` / `dark.<key>` families. Null means "inherit the
/// profile's flat value", which is what makes a config written before
/// variants existed behave exactly as it did.
pub const ColorSet = struct {
    default_fg: ?[4]f32 = null,
    default_bg: ?[4]f32 = null,
    cursor_color: ?[4]f32 = null,
    cursor_color_default: ?bool = null,
    palette: ?[16][3]u8 = null,
    /// Null = inherit; `""` = "no scheme" (cancels an inherited one).
    scheme: ?[]const u8 = null,

    pub fn isEmpty(self: ColorSet) bool {
        return std.meta.eql(self, ColorSet{});
    }

    /// Field-wise override: every non-null field of `over` wins.
    pub fn overlay(self: ColorSet, over: ColorSet) ColorSet {
        var out = self;
        if (over.default_fg) |v| out.default_fg = v;
        if (over.default_bg) |v| out.default_bg = v;
        if (over.cursor_color) |v| out.cursor_color = v;
        if (over.cursor_color_default) |v| out.cursor_color_default = v;
        if (over.palette) |v| out.palette = v;
        if (over.scheme) |v| out.scheme = v;
        return out;
    }

    /// Deep-copy every heap-backed field into `arena`.
    pub fn cloneInto(self: *const ColorSet, arena: std.mem.Allocator) error{OutOfMemory}!ColorSet {
        var out = self.*;
        try cloneRows(color_set_keys, &out, arena);
        return out;
    }
};

/// The fg/bg sketerm has always substituted under `auto_theme`, now
/// expressed as the lowest layer of the light variant. A user
/// `light.*` key overrides it; anything it leaves null (palette,
/// cursor, scheme) keeps falling through to the flat values, which
/// is how auto_theme behaved before variants existed.
pub const builtin_light: ColorSet = .{
    .default_fg = .{ 0.10, 0.10, 0.10, 1.0 },
    .default_bg = .{ 0.97, 0.97, 0.97, 1.0 },
};

/// Dark counterpart of `builtin_light`.
pub const builtin_dark: ColorSet = .{
    .default_fg = .{ 0.92, 0.92, 0.92, 1.0 },
    .default_bg = .{ 0.10, 0.10, 0.10, 1.0 },
};

/// The pane-level settings bundle — everything that can sensibly
/// differ between two panes. The Default profile is the embedded
/// `Config.settings`; named profiles ([profile.<name>] sections) are
/// COMPLETE copies of this struct, not patches: there is no inherit
/// sentinel and no fallback chain at apply time. A new profile is
/// seeded from the Default settings at parse/create time.
pub const ProfileSettings = struct {
    // Font.
    font_path: ?[]const u8 = null,
    /// Font family name resolved via fontconfig ("JetBrains Mono").
    /// `font_path` wins when both are set. Empty = unset.
    font_family: []const u8 = "",
    /// Families for the styled faces. Empty = derive the style from
    /// `font_family` the way fontconfig would, which is right for a
    /// family that ships all four and wrong for the common pairing of
    /// one family's regular with another's italic.
    font_family_bold: []const u8 = "",
    font_family_italic: []const u8 = "",
    font_family_bold_italic: []const u8 = "",
    /// CSS weight (100..900) for the regular and bold faces. 0 = the
    /// font's own default (400 / 700). Selects the weight when
    /// resolving the family AND sets the `wght` axis on a variable
    /// font, which is the only way to reach the weights in between.
    font_weight: u16 = 0,
    font_weight_bold: u16 = 0,
    /// Draw box-drawing, block and Powerline characters from the cell
    /// rectangle instead of taking them from the font. On by default:
    /// a font's outlines are hinted per glyph and rarely tile without
    /// visible seams. Turn off to get the font's own shapes back.
    builtin_box_drawing: bool = true,
    /// OpenType features for HarfBuzz shaping, whitespace/comma
    /// separated, CSS/kitty syntax: "-calt +ss01 zero cv05=3".
    /// Empty = font defaults.
    font_features: []const u8 = "",
    font_size: u16 = 14,
    /// Extra pixels added to each cell's height for visual line
    /// spacing. 0 = font's natural metric; positive = looser; small
    /// negative = tighter (clamped so the glyph still fits).
    line_pad_px: i16 = 0,
    /// Inner padding around the cell grid, in pixels.
    padding: f32 = 6.0,

    // Colors (premultiplied RGBA, 0..1).
    default_fg: [4]f32 = .{ 0.92, 0.92, 0.92, 1.0 },
    default_bg: [4]f32 = .{ 0.10, 0.10, 0.10, 1.0 },
    cursor_color: [4]f32 = .{ 1.0, 1.0, 1.0, 1.0 },
    /// When true, the cursor uses the foreground color and ignores
    /// `cursor_color`. Matches xterm/Terminator default.
    cursor_color_default: bool = true,
    /// User-overridden ANSI 16 palette entries. null = "use the
    /// built-in palette (or scheme presets)". Stored as RGB (no
    /// alpha — palette colours are always opaque).
    palette: ?[16][3]u8 = null,
    /// Built-in scheme name (tango / linux / xterm / solarized_dark /
    /// …). Empty string = "no scheme; use defaults or `palette`".
    scheme: []const u8 = "",
    /// Colours to swap in while the system is in light mode
    /// (`light.<key> = …`). Only meaningful with `auto_theme`.
    light: ColorSet = .{},
    /// Colours to swap in while the system is in dark mode
    /// (`dark.<key> = …`). Only meaningful with `auto_theme`.
    dark: ColorSet = .{},

    // Shell + child env.
    shell: ?[]const u8 = null,
    term_env: []const u8 = "xterm-256color",
    color_term_env: []const u8 = "truecolor",
    /// Prepend `-` to argv[0] so the shell behaves as a login shell.
    login_shell: bool = false,

    scrollback: u32 = 10000,

    /// Custom post-process fragment shader (shadertoy-style file
    /// defining mainImage; iChannel0 = the rendered frame). Empty =
    /// off. Compile errors disable the pass, never blank the pane.
    custom_shader: []const u8 = "",

    /// Mosh-style predictive local echo on remote (mux) panes: `auto`
    /// shows predictions only on a slow, confirmed link, `always`
    /// draws them unconditionally, `never` turns the overlay off. The
    /// SKETERM_PREDICT env var still overrides this for every pane.
    predictive_echo: predict.Mode = .auto,

    // Text editor (the editor face rides a pane, so its FONT is a
    // pane-level choice like the terminal font — and its fallback,
    // `font_family`/`font_size`, is itself per-profile, so a fallback
    // could not cross the profile boundary even if we wanted it to).
    /// Proportional font family for the editor face, via fontconfig.
    /// Empty = fall back to this profile's terminal `font_family`
    /// (and from there to the built-in candidates).
    editor_font_family: []const u8 = "",
    /// Editor point size. 0 = follow this profile's `font_size`.
    editor_font_size: u16 = 0,

    // Pane presentation. Per-profile (not window-level) so a profile
    // can mark its panes visually — a red border on the `root` or
    // `prod` profile is the point. All lengths are framebuffer
    // pixels, the same unit as `padding`.
    /// Border drawn just inside the pane's own rectangle. 0 = none.
    pane_border_width: f32 = 2.0,
    /// Border colour while the pane has focus.
    pane_border_color_active: [4]f32 = .{ 0.40, 0.55, 0.85, 0.75 },
    /// Border colour while it does not. Alpha 0 (the default) draws
    /// nothing, which is what sketerm has always done.
    pane_border_color: [4]f32 = .{ 0, 0, 0, 0 },
    /// Corner rounding, applied as an alpha cut on the composited
    /// pane, so it reveals whatever is behind the GL area. Forces the
    /// post-process pass on when non-zero. 0 = square corners.
    pane_corner_radius: f32 = 0,

    /// The colour set that is in force for `scheme`, as a copy of
    /// these settings with the flat colour fields swapped out. Null
    /// scheme (= `auto_theme` off) returns the settings untouched, so
    /// a manual theme always renders exactly what the user wrote.
    ///
    /// Pure by design: the flat fields stay the configured base, so
    /// the serialiser and the prefs dialog keep reading and writing
    /// what the user actually put in the file rather than whatever
    /// half of the pair happened to be showing.
    ///
    /// Precedence, highest first: the variant's own key
    /// (`dark.default_bg`), then a flat fg/bg the profile wrote itself,
    /// then the built-in light/dark pair, then the flat value. A flat
    /// colour counts as written when it differs from the schema
    /// default, which is exactly when the serialiser emits it. The
    /// built-in layer covers fg and bg as a PAIR: once either is
    /// written it steps aside for both, so a profile that only tints
    /// its background never gets the other theme's foreground on it.
    pub fn forScheme(self: *const ProfileSettings, scheme: ?ColorScheme) ProfileSettings {
        const which = scheme orelse return self.*;
        const base: ColorSet = if (self.hasOwnFgBg()) .{} else switch (which) {
            .light => builtin_light,
            .dark => builtin_dark,
        };
        const set = base.overlay(switch (which) {
            .light => self.light,
            .dark => self.dark,
        });
        var out = self.*;
        if (set.default_fg) |v| out.default_fg = v;
        if (set.default_bg) |v| out.default_bg = v;
        if (set.cursor_color) |v| out.cursor_color = v;
        if (set.cursor_color_default) |v| out.cursor_color_default = v;
        if (set.palette) |v| out.palette = v;
        if (set.scheme) |v| out.scheme = v;
        return out;
    }

    /// True when the flat default_fg or default_bg is one the user
    /// wrote (differs from the schema default). See `forScheme`.
    pub fn hasOwnFgBg(self: *const ProfileSettings) bool {
        const d = ProfileSettings{};
        return !eqColor(self.default_fg, d.default_fg) or !eqColor(self.default_bg, d.default_bg);
    }

    /// The variant a `light.`/`dark.` write lands in.
    pub fn variantSet(self: *ProfileSettings, scheme: ColorScheme) *ColorSet {
        return switch (scheme) {
            .light => &self.light,
            .dark => &self.dark,
        };
    }

    /// The flat colour fields an editor (the prefs dialog) can bind a
    /// row to. Every one of them has a `ColorSet` counterpart.
    pub const VariantColor = enum { default_fg, default_bg, cursor_color };

    /// What a colour editor must DISPLAY for `field` under `scheme`:
    /// the variant's own override, else the built-in variant, else
    /// the flat base. Defined through `forScheme`, so the swatch can
    /// never show something other than what renders.
    pub fn variantColor(self: *const ProfileSettings, scheme: ?ColorScheme, field: VariantColor) [4]f32 {
        const eff = self.forScheme(scheme);
        return switch (field) {
            .default_fg => eff.default_fg,
            .default_bg => eff.default_bg,
            .cursor_color => eff.cursor_color,
        };
    }

    /// Where a colour editor WRITES: the variant under `scheme`, or
    /// the flat base when `scheme` is null (`auto_theme` off). Never
    /// the base while a variant is in force — the base is what the
    /// serialiser emits as the plain `default_bg`-style keys.
    pub fn setVariantColor(self: *ProfileSettings, scheme: ?ColorScheme, field: VariantColor, v: [4]f32) void {
        if (scheme) |sc| {
            const set = self.variantSet(sc);
            switch (field) {
                .default_fg => set.default_fg = v,
                .default_bg => set.default_bg = v,
                .cursor_color => set.cursor_color = v,
            }
            return;
        }
        switch (field) {
            .default_fg => self.default_fg = v,
            .default_bg => self.default_bg = v,
            .cursor_color => self.cursor_color = v,
        }
    }

    /// Effective `cursor_color_default` under `scheme`.
    pub fn variantCursorDefault(self: *const ProfileSettings, scheme: ?ColorScheme) bool {
        return self.forScheme(scheme).cursor_color_default;
    }

    pub fn setVariantCursorDefault(self: *ProfileSettings, scheme: ?ColorScheme, v: bool) void {
        if (scheme) |sc| {
            self.variantSet(sc).cursor_color_default = v;
        } else {
            self.cursor_color_default = v;
        }
    }

    /// Effective built-in scheme name under `scheme` ("" = none).
    pub fn variantSchemeName(self: *const ProfileSettings, scheme: ?ColorScheme) []const u8 {
        return self.forScheme(scheme).scheme;
    }

    /// Effective palette override under `scheme`. Null means no layer
    /// pins one, so the reader falls back to the scheme preset or the
    /// built-in 256-table.
    pub fn variantPalette(self: *const ProfileSettings, scheme: ?ColorScheme) ?[16][3]u8 {
        return self.forScheme(scheme).palette;
    }

    /// Pin an explicit palette in the `scheme` layer, cancelling that
    /// layer's built-in scheme so the hand-picked colours stick (the
    /// palette wins over `scheme` when both are set, but leaving a
    /// stale name behind would misreport what is in force).
    pub fn setVariantPalette(self: *ProfileSettings, scheme: ?ColorScheme, pal: [16][3]u8) void {
        if (scheme) |sc| {
            const set = self.variantSet(sc);
            set.palette = pal;
            set.scheme = "";
            return;
        }
        self.palette = pal;
        self.scheme = "";
    }

    /// Point the `scheme` layer at built-in scheme `key`, whose fg /
    /// bg / palette the caller has already looked up (the scheme
    /// table lives in `grid/schemes.zig`, which the daemon-side
    /// config must not depend on).
    pub fn setVariantScheme(
        self: *ProfileSettings,
        scheme: ?ColorScheme,
        key: []const u8,
        fg: [4]f32,
        bg: [4]f32,
        pal: [16][3]u8,
    ) void {
        if (scheme) |sc| {
            const set = self.variantSet(sc);
            set.scheme = key;
            set.default_fg = fg;
            set.default_bg = bg;
            set.palette = pal;
            return;
        }
        self.scheme = key;
        self.default_fg = fg;
        self.default_bg = bg;
        self.palette = pal;
    }

    /// Deep-copy every heap-backed field into `arena`.
    pub fn cloneInto(self: *const ProfileSettings, arena: std.mem.Allocator) error{OutOfMemory}!ProfileSettings {
        var out = self.*;
        try cloneRows(profile_keys, &out, arena);
        return out;
    }
};

/// A named profile: a complete `ProfileSettings`. The Default
/// profile is NOT in `Config.profiles` — it is `Config.settings`;
/// the name "default" is reserved for it.
pub const Profile = struct {
    name: []const u8,
    settings: ProfileSettings = .{},
};

/// `[domain.<name>]` sections — named remote mux endpoints, so the
/// palette / `sketerm mux <name>` can offer "new tab on devbox"
/// without retyping hosts.
pub const DomainTransport = enum { auto, ssh, udp, tor };
pub const PeerLinkDirection = @import("agent/vocab.zig").PeerLinkDirection;

pub const Domain = struct {
    name: []const u8,
    /// SSH endpoint, "host" or "user@host". Empty = section ignored.
    host: []const u8 = "",
    /// Auto probes roaming UDP first and falls back to SSH; Tor is forced SSH
    /// through the configured SOCKS5 endpoint with no direct fallback.
    transport: DomainTransport = .auto,
    /// Parse-time only: the `host` value carried a `tor:` prefix, so a
    /// conflicting `transport` key in the same section is an error.
    host_forced_tor: bool = false,
    /// This daemon, when it is the peer hub (`peer_hub`), federates peer
    /// messaging with the daemon of this domain and relays.
    peers: bool = false,
    /// Hub only: `outbound` dials the domain; `inbound` waits for that
    /// member to call in (`peer_hub_domain` there), so `host` may be empty.
    peer_link: PeerLinkDirection = .outbound,

    /// The prefix that forces `transport` in a host spec (bare = auto).
    fn specPrefix(transport: DomainTransport) []const u8 {
        return switch (transport) {
            .auto => "",
            .ssh => "ssh:",
            .udp => "udp:",
            .tor => "tor:",
        };
    }

    /// Allocate the transport-prefixed host string the durable-tab
    /// plumbing speaks (bare = auto, "udp:"/"ssh:" = forced).
    pub fn hostSpec(self: *const Domain, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ specPrefix(self.transport), self.host });
    }

    /// Whether `spec` is exactly what `hostSpec` gives for this domain.
    fn hasSpec(self: *const Domain, spec: []const u8) bool {
        const prefix = specPrefix(self.transport);
        if (self.host.len == 0 or spec.len != prefix.len + self.host.len) return false;
        return std.mem.startsWith(u8, spec, prefix) and std.mem.endsWith(u8, spec, self.host);
    }
};

/// `[mcp.<name>]` sections — named MCP tool-exposure policies, so the
/// same spec can be reused by several assistants via
/// `sketerm mcp --profile <name>`.
///
/// The section namespace is `mcp.`, NOT `profile.`: `[profile.<name>]`
/// already means a pane ProfileSettings bundle, and the two have
/// nothing in common beyond the word.
pub const McpProfile = struct {
    name: []const u8,
    /// Tool exposure spec — the grammar lives in src/ipc/mcpfilter.zig.
    /// Empty = every tool (this module never validates it: config.zig
    /// is compiled into sketerm-mux and must not depend on the MCP
    /// tool table; `sketerm mcp` validates at startup).
    tools: []const u8 = "",
    /// Permission for the `web_*` tools to use the user's OWN browser
    /// (a running sketerm GUI, or `sketerm web` spawned for it) instead
    /// of the server's private headless engine. Null = not stated, so
    /// a `[mcp.<name>]` section only overrides the bare `[mcp]` value
    /// when it says so explicitly. Nothing else is granted by it.
    web_gui: ?bool = null,
    /// Headless browser cap; null leaves the MCP default of 60 FPS.
    web_max_fps: ?u16 = null,
    /// Seconds an unwatched headless tab may go untouched before it
    /// closes itself; 0 = never. Null leaves the built-in default
    /// (`ipc/webtabs.zig` DEFAULT_IDLE_CLOSE_SECS).
    web_idle_close_secs: ?u32 = null,
    /// Background tabs `web_fetch` keeps open across every concurrent
    /// call, 1-16. Null leaves the built-in default
    /// (`ipc/webfetch.zig` DEFAULT_MAX_TABS).
    web_fetch_max_tabs: ?u16 = null,
    /// What the headless helper does about WebGL (`web/ozone.zig`
    /// `WebglPolicy`); null leaves `auto`.
    web_webgl: ?@import("web/ozone.zig").WebglPolicy = null,
    /// Whether web actions replay recorded motion when a call does not
    /// say (`motion/replay.zig` `Mode`); null leaves `direct`.
    web_motion_default: ?@import("motion/replay.zig").Mode = null,
    /// Installed motion pack (`sketerm motion list`) replays use; empty
    /// = none.
    web_motion_pack: []const u8 = "",
    /// Whether a headless web_open that does not say turns recorded idle
    /// drift on for its view; null leaves it off.
    web_motion_idle_drift: ?bool = null,
    /// The screen a headless view reports (`web/screengeom.zig`
    /// `headless`); null leaves 1920x1080.
    web_screen: ?@import("web/screengeom.zig").Size = null,
    /// The user's URL shortener: a GET template holding `{url}` whose
    /// reply is the short URL (`ipc/urlshort.zig`); empty = off.
    web_url_shortener: []const u8 = "",
    /// URLs at least this long are shortened; null leaves 120.
    web_url_shorten_min: ?u16 = null,

    /// Whether serializing this record writes anything.
    pub fn isEmpty(self: *const McpProfile) bool {
        return self.tools.len == 0 and self.web_gui == null and self.web_max_fps == null and self.web_idle_close_secs == null and self.web_fetch_max_tabs == null and self.web_webgl == null and self.web_motion_default == null and self.web_motion_pack.len == 0 and self.web_motion_idle_drift == null and self.web_screen == null and self.web_url_shortener.len == 0 and self.web_url_shorten_min == null;
    }

    pub fn cloneInto(self: *const McpProfile, arena: std.mem.Allocator) error{OutOfMemory}!McpProfile {
        var out = self.*;
        out.name = try arena.dupe(u8, self.name);
        out.tools = try arena.dupe(u8, self.tools);
        out.web_motion_pack = try arena.dupe(u8, self.web_motion_pack);
        out.web_url_shortener = try arena.dupe(u8, self.web_url_shortener);
        return out;
    }
};

/// The operating systems a `[platform.<name>]` section can name.
/// Comptime only: the current platform is decided from
/// `builtin.os.tag` the same way `src/util/platform.zig` does it, so
/// the non-matching branches are dead code rather than a runtime
/// probe (and `sketerm-mux` cross-compiled for macOS reads a config
/// as macOS even when the file was written on Linux).
pub const Platform = enum {
    linux,
    macos,

    /// Null on a target that is neither — every platform section is
    /// then validated and retained, and none of them applies.
    pub const current: ?Platform = switch (builtin.os.tag) {
        .linux => .linux,
        .macos => .macos,
        else => null,
    };

    pub fn matchesCurrent(name: []const u8) bool {
        const cur = current orelse return false;
        return std.mem.eql(u8, name, @tagName(cur));
    }
};

/// One `key = value` line of a `[platform.<name>]` section, kept
/// verbatim so the serialiser can write the section back byte for
/// byte — including sections for a platform this build is not.
pub const RawKv = struct {
    key: []const u8,
    value: []const u8,
};

/// One `[platform.<name>]` section. Its lines are applied inline, in
/// file order, when `name` is this build's platform; the record is
/// retained either way so a save never drops another machine's
/// settings.
pub const PlatformSection = struct {
    name: []const u8,
    lines: std.ArrayList(RawKv) = .empty,
};

/// When to ask "are you sure?" before destroying panes / tabs.
/// Matches Terminator's `ask_before_closing` semantics:
///   never    — close immediately, no dialog
///   multiple — only ask when there's >1 pane in the closing target
///   always   — ask on every close
pub const ConfirmClose = enum { never, multiple, always };

/// Overlay-scrollbar visibility. `auto` is "only when there is
/// scrollback to reach"; there is no timed fade.
pub const ScrollbarMode = enum { never, auto, always };

/// Monitor edge a quake window is meant to drop from.
pub const QuakeEdge = enum { top, bottom, left, right };

/// File-browser listing view modes, parsed by name.
pub const FilesView = @import("filebrowser/model.zig").ViewMode;

/// How the Viewer plays a video that lives on a remote host. `auto`
/// measures the link against the file's bitrate and plays the original
/// when it fits (decoding locally, zero host CPU), transcoding on the
/// host only when it does not; the other two force one rung.
pub const RemoteVideo = enum { auto, direct, transcode };

/// Which documents the editor opens with their long lines wrapped:
/// `prose` is Markdown, plain text and the like, not code.
pub const SoftWrap = enum { prose, always, never };

/// Which editors have a minimap: `window` is the editor's own window,
/// not a pane beside a terminal.
pub const EditorMinimap = enum { window, always, never };

/// One `shader_param.<name>` override. Defined here (not in the
/// render graph) so the mux side can import config.zig; the shader
/// passes import it FROM config.
pub const ParamKV = struct {
    name: []const u8,
    value: f32 = 0,
    color: ?[3]f32 = null,
};

pub const Config = struct {
    /// The Default profile — every pane-level setting (font, colors,
    /// shell, scrollback, shader). Named profiles in `profiles` are
    /// complete alternatives to this bundle, selected per pane.
    settings: ProfileSettings = .{},

    // Cursor
    cursor_shape: CursorShape = .block,
    cursor_blink: bool = true,
    /// Cursor blink interval in milliseconds. Each interval is one
    /// half-cycle (on→off OR off→on). 500 = full blink every 1000ms.
    cursor_blink_ms: u32 = 500,
    /// Animated trail that stretches from the cursor's old cell to
    /// its new one. App-level, like shape and blink, because the
    /// cost is a property of the machine (a 60 Hz redraw runs for
    /// the length of each jump) rather than of a colour scheme; the
    /// trail is drawn in whatever the active profile's cursor colour
    /// is. Off by default — nothing should silently start animating
    /// on a laptop.
    cursor_trail: bool = false,
    /// How long one trail takes to catch up, in milliseconds. This
    /// is a hard deadline, not just a time constant: the trail is
    /// always gone this long after the cursor last moved.
    cursor_trail_ms: u32 = 300,

    // Layout
    /// Snap view back to the bottom on any output, not just on
    /// keystroke. Off by default — matches xterm; users who want
    /// the gnome-terminal "auto-tail" behaviour flip this.
    scroll_on_output: bool = false,

    /// Show a per-tab activity indicator when a background tab's visible
    /// output actually changes. The signal is computed in the event
    /// drain (so it works for unfocused tabs); off skips that work.
    track_tab_activity: bool = true,

    /// Seconds of silence (no visible change in any pane) after the last
    /// activity before a tab's per-tab inactivity warning fires. The toggle
    /// itself is per-tab (right-click a tab); this is the shared threshold.
    inactive_warn_secs: u32 = 60,
    /// Seconds a tab must stay selected before viewing it acknowledges (and
    /// clears) its inactivity warning. Guards against a quick scroll across
    /// the tab bar wiping every warning. 0 = acknowledge immediately.
    tab_ack_delay_secs: f32 = 1.0,

    /// Per-pane cap on retained decoded-image memory (MiB). A program that
    /// emits a stream of graphics (sixel/iTerm/kitty redraw loops) would
    /// otherwise grow the image store without bound and the kernel OOM-kills
    /// the whole session. Past the cap the oldest images are evicted FIFO.
    /// 0 = unlimited (the old, unsafe behaviour).
    image_memory_mb: u32 = 320,

    /// Name of a GTK theme to load (its `gtk-4.0/gtk.css` from
    /// `~/.themes`, `~/.local/share/themes`, or the system theme dirs),
    /// applied over libadwaita's stylesheet. Empty = honor the session's
    /// GTK_THEME / active theme. Lets you style sketerm (e.g. its tabs)
    /// with your desktop theme even though libadwaita ships its own.
    gtk_theme: []const u8 = "",

    /// What to do when a pane's shell exits.
    exit_action: ExitAction = .close,

    // Behavior
    bracketed_paste: bool = true,
    modify_other_keys: u8 = 0, // 0=off, 1=basic, 2=full
    /// Characters that count as part of a "word" for double-click
    /// selection. Defaults to alphanumerics + a few common URL/path
    /// punctuation characters. Anything OUTSIDE this set is treated
    /// as a word boundary.
    word_chars: []const u8 = "-_.,/?:@&=+%~",
    /// xkb layout for forwarded-app session keyboards (us, gb, fr,
    /// be, de — wlhost/keymaps.zig). Set this to YOUR physical
    /// layout: your keystrokes pass through as raw keycodes, and the
    /// app decodes them with this keymap. Empty = us.
    app_keyboard_layout: []const u8 = "",
    /// Default view for forwarded-app sessions (see AppView).
    app_view: AppView = .window,
    /// Lossy video for busy, photographic forwarded-app windows (a video
    /// player, a game): which codec this GUI offers the daemon. `auto`
    /// offers every codec it can decode (H.264 first), `h264`/`av1` put
    /// that one first, `lossless` never streams video. The daemon picks;
    /// no common codec = lossless. docs/app-video.md.
    app_video_codec: AppVideoCodec = .auto,
    /// GtkIMContext strategy for every keyboard face (see InputMethod).
    /// Applies to faces created after the change.
    input_method: InputMethod = .auto,
    /// Comma-separated app names the launcher always starts with GPU
    /// rendering (linux-dmabuf instead of software GL) — matched
    /// case-insensitively against the .desktop Name or the Exec
    /// binary's basename, e.g. "Blender, mpv". Empty = none.
    gpu_apps: []const u8 = "",
    /// UDP port range "lo:hi" passed to the remote `--udp-listen`
    /// bootstrap (mosh-style; firewalls usually need a pinned range
    /// like "60000:61000"). Empty = ephemeral port.
    mux_udp_port_range: []const u8 = "",
    /// Numeric SOCKS5 endpoint used by forced `tor:` mux routes. Numeric-only
    /// ensures resolving the proxy itself can never leak through local DNS.
    mux_tor_socks_endpoint: []const u8 = socks5_client.DEFAULT_ENDPOINT,
    /// The oldest login (seconds) sketerm's own SSH ControlMaster may carry
    /// into a NEW connection; an older master is stopped first so the new
    /// connection logs in afresh (new group list, new environment). Its open
    /// sessions keep running. 0 = never stop one.
    mux_ssh_master_max_age_secs: u32 = 3600,
    /// How often (minutes) the computers without an open session are asked
    /// what runs on them while their window is closed; each time is a login.
    /// 0 = never. `ui/machinewatch.zig`.
    computer_check_minutes: u32 = 0,
    /// Hours an MCP sub-agent's sessions live on with no client attached
    /// (its MCP server exited or detached) before their daemon ends them.
    mcp_agent_idle_ttl_hours: u32 = 24,
    /// agent_open refuses a host that already runs this many of the MCP
    /// server's agents. 0 = no cap.
    mcp_agent_max_per_host: u32 = 0,
    /// agent_open refuses a host with less memory available than this (MB).
    /// 0 = no cap.
    mcp_agent_min_free_mb: u32 = 0,
    /// Hours a peer message waits in a mailbox for its recipient before
    /// it expires and its sender is told. 0 = never.
    peer_mail_ttl_hours: u32 = 6,
    /// This host's daemon is the peer hub: it dials every `[domain.<name>]`
    /// with `peers = true` and relays peer presence and mail between them.
    /// A daemon without it never dials.
    peer_hub: bool = false,
    /// A call-in member: its daemon dials this `[domain.<name>]` (the hub's
    /// host) and joins the hub's federation from its side. Refused with
    /// `peer_hub`. Empty = never dial.
    peer_hub_domain: []const u8 = "",
    /// Smart copy: when no selection is active, Ctrl+Shift+C
    /// forwards as Ctrl+C (interrupt) instead of being a no-op.
    smart_copy: bool = true,
    /// Watch config.conf and apply it the moment it changes on disk,
    /// without the `reload_config` keybind. Off falls back to the
    /// keybind and SIGUSR1. An auto reload never writes the file back,
    /// so hand-written comments and ordering survive.
    config_auto_reload: bool = true,

    // Rendering
    ligatures: bool = true,
    /// GtkGraphicsOffload for pane GL content (Wayland subsurface +
    /// dmabuf scanout fast path). Disable to force GSK compositing.
    /// Continuous custom-shader animation suppresses it automatically:
    /// KWin leaks one frame-callback object id per offloaded surface and
    /// frame until libwayland's object table is exhausted.
    graphics_offload: bool = true,
    /// Bidirectional text reorder via fribidi. Only affects lines
    /// containing non-ASCII codepoints; pure-ASCII lines skip it.
    bidi: bool = true,
    /// If true, fg/bg follow AdwStyleManager dark/light. Set to
    /// false to honour `default_fg` / `default_bg` exactly.
    auto_theme: bool = true,
    /// Bell behaviour: visual flash, system beep, and / or marking
    /// the AdwTabPage as needs-attention. Independent toggles.
    /// Auto shell-integration: inject the OSC 7/133 scripts into
    /// zsh/fish/bash at spawn (ZDOTDIR / XDG_DATA_DIRS shims; bash
    /// via --rcfile, bare interactive spawns only) — command blocks,
    /// cwd inheritance and prompt nav work without rc edits.
    shell_integration: bool = true,
    bell_audible: bool = false,
    bell_visible: bool = true,
    bell_urgent: bool = true,
    /// Desktop-notify when a command in a non-visible pane finishes
    /// after at least this many seconds (0 = off). Needs OSC 133
    /// shell integration.
    notify_command_secs: u32 = 15,

    // Window
    /// Position of the AdwTabBar relative to the window content.
    tab_position: TabPosition = .top,
    /// Whether each AdwTabPage shows an X close button.
    close_button_on_tab: bool = true,
    /// Keep the window above other windows (gtk_window_set_keep_above).
    always_on_top: bool = false,
    /// Insert new tabs immediately after the focused one instead of
    /// appending at the end of the tab bar.
    new_tab_after_current: bool = false,
    /// Split every new tab the user opens (the "+" buttons, the
    /// `new_tab` keybind) into two side-by-side panes.
    new_tab_split: bool = false,
    /// Confirm-on-close policy. Default: ask only if there's more
    /// than one pane being lost (matches Terminator's default).
    confirm_close: ConfirmClose = .multiple,

    // File browser
    /// Default view mode for new browser tabs (per-folder view memory
    /// still wins for folders the user has adjusted).
    files_default_view: FilesView = .details,
    /// New browser tabs start with hidden files shown.
    files_show_hidden: bool = false,
    /// Ask before a permanent delete (Shift+Delete / the menu verb).
    files_confirm_delete: bool = true,
    /// Hash-compare every copied file against its source before the
    /// copy installs (same-host daemon copy jobs).
    files_verify_copy: bool = false,
    /// Viewer playback of remote video: measured (auto), always the
    /// original over the link (direct), always a host transcode.
    files_remote_video: RemoteVideo = .auto,

    // Text editor. These are EDITING BEHAVIOUR, not pane appearance:
    // the same person wants the same indentation and the same wrap
    // default in every window, and a document opened from the browser
    // must not indent differently because the pane it landed in wears
    // another profile. (The editor FONT is per-profile — see
    // ProfileSettings.editor_font_*.)
    /// Columns one Tab advances (and one Backspace-over-indent
    /// retreats).
    editor_tab_width: u16 = 4,
    /// Tab inserts spaces to the next stop. False inserts a real \t.
    editor_insert_spaces: bool = true,
    /// Which documents start with soft wrap on (per-tab from there).
    editor_soft_wrap: SoftWrap = .prose,
    /// The folders on the way to the document, above the text.
    editor_path_bar: bool = true,
    /// The whole document in miniature, in the scroll bar's place.
    editor_minimap: EditorMinimap = .window,
    /// Soft wrap prefers UAX #14 word/line-break opportunities; false
    /// wraps at any grapheme (denser, useful for logs/minified text).
    /// An unbreakable token wider than the view wraps mid-token either
    /// way.
    editor_wrap_words: bool = true,
    /// Show the line-number gutter.
    editor_line_numbers: bool = true,
    /// Subtle band behind the caret's visual row (single caret only).
    editor_highlight_current_line: bool = true,
    /// Tree-sitter syntax highlighting (src/editor/syntax.zig). Off
    /// renders every document as plain text in the theme's foreground.
    editor_syntax: bool = true,
    /// Box the bracket pair around the caret. App level, like every
    /// other editor view flag.
    editor_bracket_match: bool = true,
    /// Code folding: gutter fold column, chevrons and the fold actions.
    editor_folding: bool = true,
    /// Derive fold regions from INDENTATION for files with no grammar.
    /// Off means such files simply have no folds.
    editor_fold_indent_fallback: bool = true,
    /// Colour theme name — see `editor/theme.zig`'s `byName`, which
    /// falls back to "dark" for anything it does not know.
    editor_theme: []const u8 = "dark",
    /// Snapshot unsaved editor buffers to
    /// `$XDG_STATE_HOME/sketerm/editor-recovery.d` so a crash can offer
    /// them back (`editor/journal.zig`). Off writes nothing and offers
    /// nothing; records already on disk are left alone.
    editor_crash_recovery: bool = true,
    /// The editor's own window comes back as it was left, unsaved text
    /// included (`editor/session.zig`), and closing it asks nothing. The
    /// text needs `editor_crash_recovery`.
    editor_restore_session: bool = true,
    /// Master switch for the editor's language-server client
    /// (src/lsp/). Off means no server is ever spawned; every LSP
    /// feature reports "no language server" when asked for explicitly
    /// and is otherwise invisible.
    ///
    /// App level rather than per-profile: a language server serves a
    /// LANGUAGE, and which pane profile the document happens to be open
    /// under says nothing about that.
    editor_lsp: bool = true,
    /// Squiggles + gutter markers for server diagnostics. Off keeps
    /// the rest of LSP (completion, hover, navigation) working.
    editor_lsp_diagnostics: bool = true,
    /// How long the editor waits after the last keystroke before
    /// flushing `textDocument/didChange`. A feature request (completion,
    /// hover, go-to-definition) always flushes FIRST regardless, so this
    /// only trades server CPU against how fresh diagnostics feel.
    editor_lsp_debounce_ms: u16 = 250,
    /// Inline type / parameter-name annotations from the server
    /// (`textDocument/inlayHint`), requested for the visible viewport
    /// only. Display-only: they never enter the document and never move
    /// a byte offset.
    editor_lsp_inlay_hints: bool = true,
    /// Server-computed token colours (`textDocument/semanticTokens`)
    /// layered ON TOP of the Tree-sitter highlighting — the server wins
    /// where it speaks, the grammar keeps everything else.
    editor_lsp_semantic_tokens: bool = true,
    /// Signature help while typing a call, on the server's trigger
    /// characters and on Ctrl+Shift+Space.
    editor_lsp_signature_help: bool = true,
    /// How long the pointer has to sit still over a symbol before a
    /// hover is requested for it. 0 disables mouse-dwell hover
    /// entirely; Ctrl+I is unaffected either way.
    editor_lsp_hover_delay_ms: u16 = 500,
    /// Comma-separated marker filenames that identify a PROJECT root
    /// (`editor/project.zig`). Empty = the built-in list (every VCS
    /// directory plus the usual language markers). A file with no
    /// marker above it has no project, and the project-scoped features
    /// (project search, the git gutter, the project label) stay off for
    /// it.
    ///
    /// App level, like `editor_lsp`: a project is a property of the
    /// filesystem, not of the pane profile the file happens to be open
    /// under.
    editor_project_markers: []const u8 = "",
    /// Per-line added/modified/deleted markers in the gutter, computed
    /// against HEAD on the file's own host. Off costs nothing at all —
    /// no daemon job is started.
    editor_git_gutter: bool = true,
    /// Open the symbol outline panel with every editor face. Off (the
    /// default) still lets Ctrl+Shift+O open it per face.
    editor_outline: bool = false,
    /// Cap on files a project-wide search will READ. The daemon's grep
    /// narrows the candidates first; this bounds the pathological case
    /// (a regex with no literal part, which cannot be pre-filtered).
    editor_project_search_max_files: u32 = 4000,
    /// Enter deepens the indent after an opening bracket (and drops a
    /// pending closer onto its own line). Off copies the previous
    /// line's leading whitespace only.
    editor_auto_indent: bool = true,
    /// Typing an opening bracket/quote inserts its closer (typing the
    /// closer when it is next just moves past it; Backspace between an
    /// empty pair deletes both). Wrapping a selection surrounds it.
    editor_auto_close_pairs: bool = true,
    /// Backspace in a line's leading spaces retreats one tab stop.
    editor_smart_backspace: bool = true,
    /// Markdown: Enter goes on with a list or a quotation, Tab moves an
    /// item one level in.
    editor_continue_lists: bool = true,
    /// Mark words no dictionary knows, in Markdown and plain text.
    editor_spell_check: bool = false,
    /// "en_US, nl": a word is right when one of them knows it. Empty is
    /// the language of the system.
    editor_spell_languages: []const u8 = "",
    /// Editor-face keybind overrides, parsed from
    /// `editor_keybind.<command> = <accel>` lines. Command names are
    /// `editor/commands.zig`'s `Command` tags; empty accel unbinds.
    /// Kept apart from `keybinds` so an editor chord can never shadow
    /// (or be consumed by) the terminal's binding table.
    editor_keybinds: std.ArrayList(KeybindEntry) = .empty,

    // Mouse
    /// Hide the mouse cursor while typing; reappear on motion.
    mouse_autohide: bool = true,
    /// Copy the current selection to the PRIMARY clipboard
    /// automatically on selection-end (Linux convention; Terminator
    /// has it off by default but it's a popular toggle).
    copy_on_selection: bool = false,
    /// Drop the active selection after a Ctrl+Shift+C copy.
    clear_select_on_copy: bool = false,
    /// Disable middle-click PRIMARY paste entirely.
    disable_mouse_paste: bool = false,
    /// Disable Ctrl+wheel font-size zoom.
    disable_mousewheel_zoom: bool = false,
    /// Open OSC 8 hyperlinks on a plain click instead of Ctrl+click.
    /// (Off by default — matches xterm/gnome-terminal/kitty.)
    link_single_click: bool = false,
    /// Middle-click action (mouse-report mode off). `menu` is not
    /// meaningful here and acts like `none`. `disable_mouse_paste`
    /// is the legacy kill-switch and still wins when set.
    mouse_middle_click: MouseAction = .paste_primary,
    /// Right-click action. `menu` = context menu (default, PuTTY
    /// users want paste_clipboard here).
    mouse_right_click: MouseAction = .menu,
    /// Allow apps to READ the clipboard via OSC 52 query. Off by
    /// default — any program on the PTY (incl. remote ones over ssh)
    /// could exfiltrate clipboard contents. Accepts allow/deny.
    clipboard_read: bool = false,
    /// Editor command for activating a path hint whose file exists:
    /// either a template with {file}/{line}/{col} placeholders
    /// ("code -g {file}:{line}") or a bare command that takes
    /// `+line file` ("nvim"). Empty = $EDITOR/$VISUAL, falling back
    /// to copy-to-clipboard when neither is set.
    hint_editor: []const u8 = "",
    /// Label alphabet for hint mode, in the order labels are handed
    /// out. Empty = the built-in home-row-first set. Duplicate or
    /// non-printable characters make the setting be ignored.
    hint_alphabet: []const u8 = "",
    /// Start hint mode in multi-select: each label appends its match
    /// instead of activating and closing. Toggleable in-mode with Tab
    /// either way.
    hint_multiple: bool = false,
    /// User-defined hint rules from `hint.<name>.*` lines, in file
    /// order. They are scanned BEFORE the built-in URL/path/hash
    /// scanners, so a rule can claim text those would have taken.
    hint_rules: std.ArrayList(HintRule) = .empty,
    /// Codepoint ranges routed to specific font families, from
    /// `symbol_map.<name>` lines. App-level rather than per-profile:
    /// this is about glyph coverage, which does not sensibly differ
    /// between two panes of the same session.
    symbol_maps: std.ArrayList(SymbolMap) = .empty,

    // Search
    /// Default state for the search box's case sensitivity. The
    /// actual default is smart-case unless overridden by Ctrl+I or
    /// this setting.
    search_case_sensitive: bool = false,

    // Bold
    /// Whether bold attribute affects rendering at all (font weight
    /// + bright-color promotion). Off renders bold cells the same as
    /// normal — matches gnome-terminal's "Allow bold text" toggle.
    allow_bold: bool = true,
    /// When bold + allow_bold, also lift palette indices 0..7 to
    /// their bright variants 8..15 (xterm convention). Off keeps
    /// the original colour and only changes weight.
    bold_is_bright: bool = true,

    // URL detection
    /// Auto-detect plain http(s) URLs in cell content and underline
    /// them. OSC 8 hyperlinks (when present) win — auto-detected
    /// matches in OSC 8 ranges are skipped. Click / Ctrl+click to
    /// open via the system handler.
    auto_url_detect: bool = true,

    // Background opacity (Wayland with compositor support).
    /// Window background opacity. 1.0 = fully opaque (default).
    /// 0.0 = fully transparent. Multiplied into default_bg.a so the
    /// glClearColor + cell_pass bg quads emit non-opaque alpha. The
    /// compositor must support per-window alpha (KWin / Mutter do).
    /// Blur (KWin's org_kde_kwin_blur protocol) is NOT reachable from
    /// GTK4 — set blur via your compositor's window rules.
    background_opacity: f32 = 1.0,

    // Inactive pane dimming (Terminator-style: multiply RGB channels)
    /// Uniform darken applied to the FINAL composited image of an
    /// unfocused pane (post-process, so every fg/bg colour relation is
    /// preserved — just dimmer). 0 = no dim; 1 = black. Default 0.2.
    inactive_darken: f32 = 0.2,
    /// Optional desaturation of an unfocused pane, blending toward
    /// luma. 0 = full colour (default); 1 = grayscale. Combines with
    /// `inactive_darken`.
    inactive_desaturate: f32 = 0.0,

    // Overlay scrollbar (drawn by GridPass inside the pane, not a
    // widget). Window-level: it is chrome, and a pane whose scrollbar
    // came and went with its profile would be a usability trap.
    /// never = not drawn and not interactive; auto = drawn once the
    /// pane has scrollback; always = drawn even with none (the thumb
    /// then fills the track). There is no timed fade-out.
    scrollbar: ScrollbarMode = .auto,
    /// Track/thumb width in framebuffer pixels. 0 also disables it.
    scrollbar_width: f32 = 4.0,
    scrollbar_trough_color: [4]f32 = .{ 0.5, 0.5, 0.5, 0.18 },
    /// Thumb while the view sits at the live bottom.
    scrollbar_thumb_color: [4]f32 = .{ 0.5, 0.5, 0.5, 0.30 },
    /// Thumb while scrolled back.
    scrollbar_thumb_active_color: [4]f32 = .{ 0.40, 0.55, 0.85, 0.70 },

    // Split separators. Window-level: one CSS provider styles every
    // GtkPaned in the window, and a gap is a property of the space
    // BETWEEN two panes, which no single profile owns.
    /// Thickness of the GtkPaned separator in logical pixels — the
    /// visible gap between two panes. Keep it a multiple of 4: at
    /// fractional surface scales an odd separator pushes one pane off
    /// the device-pixel grid and GtkGraphicsOffload rejects every
    /// frame. Clamped to 1..64 (0 would make the divider undraggable).
    pane_gap: f32 = 4.0,
    /// Separator colour — what shows through the gap.
    pane_gap_color: [4]f32 = .{ 0x35.0 / 255.0, 0x35.0 / 255.0, 0x35.0 / 255.0, 1.0 },

    // Quake mode (`sketerm --toggle`). Off by default: with it on,
    // the primary window is sized from the monitor instead of the
    // 1000x700 default.
    /// Apply the quake geometry below to the primary window.
    quake_enabled: bool = false,
    /// Which monitor to drop onto: "active" (the one the window is
    /// on), "primary", a 0-based index, or a connector name ("DP-1").
    /// Empty = "active". GTK4 has no primary-monitor concept, so
    /// "primary" resolves to the display's first monitor.
    quake_monitor: []const u8 = "",
    /// Which edge the window drops from; only the wlr-layer-shell path
    /// can anchor it, the xdg-toplevel fallback records it and moves nothing.
    quake_edge: QuakeEdge = .top,
    /// Coverage of the target monitor, in percent (1..100).
    quake_width_percent: f32 = 100.0,
    quake_height_percent: f32 = 50.0,

    /// Minimum WCAG contrast ratio between text and its cell
    /// background, 1.0 (off) .. 21.0. Text falling below the
    /// threshold snaps to white or black, whichever reads better.
    /// Kitty calls this text_fg_override_threshold; ghostty
    /// minimum-contrast.
    minimum_contrast: f32 = 1.0,

    /// Ceiling on how often a browser pane (src/ui/webface.zig) asks
    /// the web helper for a frame. 0 = follow whatever output the
    /// window is on, which is the default and the point: the engine's
    /// own windowless scheduler cannot go past 60, so a 120/165Hz
    /// panel needs the client to drive. App-level like every other
    /// rendering flag, and a CEILING only — an idle page still paints
    /// nothing at all, and no cap can make a view exceed its display.
    browser_max_fps: u16 = 0,

    /// Minutes a web pane may stay off screen before its page is
    /// DISCARDED: the helper destroys the browser outright and the pane
    /// keeps showing the last frame, dimmed, until it is looked at
    /// again (protocol capability `discard`). 0 = never.
    ///
    /// Not the same lever as hiding: a hidden page already paints
    /// nothing, so this is about the memory a Chromium renderer holds
    /// while idle, and the price is that the revived page RELOADS and
    /// its back/forward history is gone. Conservative by default for
    /// exactly that reason.
    web_discard_minutes: u32 = 30,
    /// Whether a browser pane's download raises a save dialog. False =
    /// auto-accept into ~/Downloads under the page's suggested name
    /// (uniquified on collision). App-level, like the popup policy.
    web_download_ask: bool = true,
    /// Whether `sketerm web` opens the windows and tabs it had when it
    /// ended (ui/websession.zig). False also forgets them.
    web_restore_tabs: bool = true,
    /// Whether a login typed into a web page is offered to a running
    /// KeePassXC (ui/webface/savelogin.zig).
    web_offer_save_login: bool = true,
    /// What a browser pane does with a popup the page asks for. The
    /// helper never opens one itself, so this is the GUI's whole
    /// policy. `block-gestureless` (the default) opens the popups a
    /// user interaction produced and offers the rest as a toast; a
    /// page that opens windows on its own is the case it exists for.
    /// App-level, like the frame cap: one helper client, one policy.
    web_popup_policy: WebPopupPolicy = .block_gestureless,
    /// Search-engine URL template for address-bar input that is not a
    /// URL: `{q}` is replaced by the percent-encoded query. Must be an
    /// http(s) URL containing `{q}`. App-level, like the popup policy:
    /// one helper client, one engine.
    web_search_engine: []const u8 = default_web_search_engine,
    /// Default network route for new browser tabs whose container has no
    /// route of its own: `direct` | `tor` | `via:<host>` | `on:<host>`
    /// (`web/route.zig`). Tor dials `mux_tor_socks_endpoint`. App-level,
    /// like the other browser keys.
    web_route: []const u8 = "direct",

    /// Colour space glyph coverage is blended in (see TextBlending).
    /// App-level, like every other rendering flag: it changes the GL
    /// target every pane in the window draws into, and a per-profile
    /// value would mean two framebuffer formats in one share group.
    ///
    /// DEFAULT DELIBERATELY `native`: anything else changes how every
    /// glyph looks on upgrade. Flipping this one line to
    /// `.linear_corrected` is the intended way to change that.
    text_blending: TextBlending = .native,

    /// Background image (absolute path, PNG/JPEG via stb). Empty =
    /// off. Drawn cover-cropped behind the cell grid; wins over the
    /// gradient when both are set.
    background_image: []const u8 = "",
    /// Layer alpha for the background image. Keep low — text on
    /// default bg sits directly on the image.
    background_image_opacity: f32 = 0.3,
    /// Two-colour background gradient; active when BOTH colours have
    /// alpha > 0 (the zeroed default means off).
    background_gradient_from: [4]f32 = .{ 0, 0, 0, 0 },
    background_gradient_to: [4]f32 = .{ 0, 0, 0, 0 },
    /// Gradient direction in degrees: 0 = left→right, 90 = top→bottom.
    background_gradient_angle: f32 = 90,

    /// Redraw continuously so iTime advances (CRT flicker, glow…).
    /// Off = the shader still runs but only on normal damage.
    /// Applies to config/manual shaders; named presets keep their own
    /// animation setting. Any effective animated shader suppresses
    /// graphics offload across its whole toplevel frame clock.
    custom_shader_animation: bool = false,

    /// Custom keybindings. List of (action_name, accelerator) pairs
    /// parsed from `keybind.<action> = <accel>` lines. An entry with
    /// an empty accel unbinds that action; a missing entry inherits
    /// the default. Round-trip-stable.
    keybinds: std.ArrayList(KeybindEntry) = .empty,

    /// `shader_param.<name> = <float>` overrides for the tunable
    /// uniforms custom shaders declare via `//@param` lines (glow,
    /// vignette, curvature, …). Uploaded every frame — a reload
    /// re-tunes live without recompiling.
    shader_params: std.ArrayList(ParamKV) = .empty,

    /// Named profiles. Defined via `[profile.<name>]` sections —
    /// each is a COMPLETE ProfileSettings (seeded from the Default
    /// settings parsed so far, then overridden by the section's
    /// keys). Order preserved for round-trip serialisation + UI
    /// listing. "default" is reserved: that section edits
    /// `Config.settings` directly and never lands in this list.
    profiles: std.ArrayList(Profile) = .empty,
    /// Profile name new panes spawn with when none is requested.
    /// Empty (or "default") = the Default settings.
    default_profile: []const u8 = "",

    /// Named mux domains from `[domain.<name>]` sections. Order
    /// preserved for round-trip serialisation + UI listing.
    domains: std.ArrayList(Domain) = .empty,

    /// Language servers from `[lsp.<name>]` sections. A section whose
    /// name matches a built-in (src/lsp/servers.zig) REPLACES it
    /// wholesale — it is seeded from the built-in at parse time, so a
    /// section carrying only `enabled = false` still knows the command
    /// it is switching off, and one carrying only `args` keeps the
    /// built-in's languages and root markers.
    lsp_servers: std.ArrayList(LspServer) = .empty,

    /// Named MCP tool-exposure policies from `[mcp.<name>]` sections,
    /// selected with `sketerm mcp --profile <name>`. Order preserved
    /// for round-trip serialisation.
    mcp_profiles: std.ArrayList(McpProfile) = .empty,

    /// The bare `[mcp]` section: defaults every `sketerm mcp` run
    /// reads, whether or not `--profile` names a `[mcp.<name>]` record
    /// on top of it.
    mcp: McpProfile = .{ .name = "" },

    /// `[platform.<name>]` sections, in file order, with their lines
    /// verbatim. The section for THIS platform has already been
    /// applied (inline, where it appeared) — the record is kept only
    /// so the serialiser can write every section back, including the
    /// ones belonging to another machine. Read `platformOverridesKey`
    /// before assuming a base key survived a save unchanged.
    platform_sections: std.ArrayList(PlatformSection) = .empty,

    // Per-pane titlebar (Terminator-style)
    /// Show a thin per-pane title bar above the cell grid carrying
    /// the OSC 0/1/2 terminal title. Off by default — many users
    /// prefer minimal chrome.
    show_titlebar: bool = false,
    /// Show the AdwTabBar at startup. On by default; users running
    /// a single tab can set this to false (or rebind toggle_tab_bar)
    /// to reclaim ~32 px of vertical space.
    show_tab_bar: bool = true,
    /// Whether a NEW window opens with the vertical tree-style tab
    /// sidebar. `toggle_tab_sidebar` is per-window state and does not
    /// write it back, so a reload cannot push one window's choice into
    /// the others.
    show_tab_sidebar: bool = false,
    /// Daemon socket holding the browsing history and bookmarks. Empty
    /// resolves at connect time: $SKETERM_MUX_SOCKET, else the per-user
    /// daemon. Point it at a forwarded socket to share ONE history
    /// across machines (src/ui/webstore.zig documents the order).
    web_store_socket: []const u8 = "",
    /// Filter lists to keep up to date, one `filter_list = <url>` line
    /// each. Fetched by the BROWSER HELPER (the only process here with
    /// an HTTPS stack -- the daemon is libc-only) into
    /// `$XDG_CONFIG_HOME/sketerm/filters/`, where the ordinary
    /// directory scan already picks them up. Empty means no network
    /// request is ever made on behalf of filtering.
    filter_lists: std.ArrayList([]const u8) = .empty,
    /// How often a subscribed list is refetched, in hours. 0 disables
    /// updating; lists already on disk keep working.
    filter_update_hours: u32 = 24,
    /// Width of that sidebar in logical px. Written back when the user
    /// drags the divider, so the key exists mainly to persist it.
    tab_sidebar_width: u16 = 240,
    /// Tree-style tabs: what closing a tab with child tabs does —
    /// promote the children one level up (default, TST-style) or
    /// close the whole subtree with it.
    tab_close_parent: TabCloseParent = .promote,
    /// Tree-style tabs: where a new child tab lands among its
    /// siblings (opener-relative insert position).
    tab_child_insert: TabChildInsert = .last,
    /// Active pane title bar foreground / background. Default
    /// matches Terminator (red bg / white fg) so users coming from
    /// Terminator see the familiar "this pane has focus" cue.
    title_active_fg: [4]f32 = .{ 1.0, 1.0, 1.0, 1.0 },
    title_active_bg: [4]f32 = .{ 200.0 / 255.0, 0.0 / 255.0, 3.0 / 255.0, 1.0 },
    /// Inactive pane title bar foreground / background. Defaults to
    /// Terminator's mid-grey so unfocused panes are visibly dimmer.
    title_inactive_fg: [4]f32 = .{ 0.0, 0.0, 0.0, 1.0 },
    title_inactive_bg: [4]f32 = .{ 192.0 / 255.0, 190.0 / 255.0, 191.0 / 255.0, 1.0 },

    // Title templates (src/util/titlefmt.zig). App-level, not
    // per-profile: a tab strip mixing two title FORMATS reads as a
    // bug, and the window title has no profile to belong to.
    /// Tab label format. The default is the historical behaviour —
    /// the OSC 0/2 title verbatim — so upgrading changes nothing.
    tab_title_template: []const u8 = default_tab_title,
    /// Window title format. Empty (the default) keeps the window
    /// title fixed at the application name, which is what sketerm has
    /// always done; set it to make the window follow its focused pane.
    window_title_template: []const u8 = "",

    // Clones carry the exact input revision, including comments and whitespace.
    disk: DiskRevision = .untracked,
    save_failed: bool = false,

    // Owned strings allocated from the parser arena. Not freed
    // individually — `arena.deinit()` reaps everything.
    arena: ?std.heap.ArenaAllocator = null,

    pub fn deinit(self: *Config) void {
        if (self.arena) |*a| a.deinit();
        self.arena = null;
    }

    /// `mux_udp_port_range` in the optional-slice form the transport
    /// connectors take (null = no pinned range).
    pub fn udpRange(self: *const Config) ?[]const u8 {
        return if (self.mux_udp_port_range.len > 0) self.mux_udp_port_range else null;
    }

    pub fn muxConnectOptions(self: *const Config) @import("mux/client.zig").ConnectOptions {
        return .{
            .udp_port_range = self.udpRange(),
            .tor_socks_endpoint = self.mux_tor_socks_endpoint,
            .ssh_master = .{ .max_age_s = self.mux_ssh_master_max_age_secs },
        };
    }

    /// Deep-copy every heap-backed field (strings, keybinds, profiles)
    /// into `arena`. The returned copy carries NO arena of its own —
    /// the caller's arena owns the memory. Use this to decouple a
    /// Config copy from the source's lifetime; a plain struct copy
    /// aliases the source arena and dangles when it is freed.
    pub fn cloneInto(self: *const Config, arena: std.mem.Allocator) error{OutOfMemory}!Config {
        var out = self.*;
        out.arena = null;
        out.settings = try self.settings.cloneInto(arena);
        try cloneRows(app_keys, &out, arena);
        // The sections, which are not keys of the table.
        out.profiles = .empty;
        try out.profiles.ensureTotalCapacity(arena, self.profiles.items.len);
        for (self.profiles.items) |p| {
            out.profiles.appendAssumeCapacity(.{
                .name = try arena.dupe(u8, p.name),
                .settings = try p.settings.cloneInto(arena),
            });
        }
        out.domains = .empty;
        try out.domains.ensureTotalCapacity(arena, self.domains.items.len);
        for (self.domains.items) |d| {
            var cd = d;
            cd.name = try arena.dupe(u8, d.name);
            cd.host = try arena.dupe(u8, d.host);
            out.domains.appendAssumeCapacity(cd);
        }
        out.lsp_servers = .empty;
        try out.lsp_servers.ensureTotalCapacity(arena, self.lsp_servers.items.len);
        for (self.lsp_servers.items) |s| {
            out.lsp_servers.appendAssumeCapacity(.{
                .name = try arena.dupe(u8, s.name),
                .languages = try arena.dupe(u8, s.languages),
                .command = try arena.dupe(u8, s.command),
                .args = try arena.dupe(u8, s.args),
                .root_files = try arena.dupe(u8, s.root_files),
                .init_options = try arena.dupe(u8, s.init_options),
                .settings = try arena.dupe(u8, s.settings),
                .enabled = s.enabled,
            });
        }
        out.mcp = try self.mcp.cloneInto(arena);
        out.mcp_profiles = .empty;
        try out.mcp_profiles.ensureTotalCapacity(arena, self.mcp_profiles.items.len);
        for (self.mcp_profiles.items) |p| out.mcp_profiles.appendAssumeCapacity(try p.cloneInto(arena));
        out.platform_sections = .empty;
        try out.platform_sections.ensureTotalCapacity(arena, self.platform_sections.items.len);
        for (self.platform_sections.items) |sec| {
            var copy = PlatformSection{ .name = try arena.dupe(u8, sec.name) };
            try copy.lines.ensureTotalCapacity(arena, sec.lines.items.len);
            for (sec.lines.items) |kv| {
                copy.lines.appendAssumeCapacity(.{
                    .key = try arena.dupe(u8, kv.key),
                    .value = try arena.dupe(u8, kv.value),
                });
            }
            out.platform_sections.appendAssumeCapacity(copy);
        }
        return out;
    }

    /// Deep-copy into a fresh self-owned arena backed by `allocator`.
    pub fn clone(self: *const Config, allocator: std.mem.Allocator) error{OutOfMemory}!Config {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        var out = try self.cloneInto(arena.allocator());
        out.arena = arena;
        return out;
    }

    /// Try `~/.config/sketerm/config.conf`. Missing file → defaults.
    /// Parse errors print to stderr and fall back to defaults.
    /// Env overrides (SKETERM_FONT, SKETERM_SCROLLBACK) win over the
    /// file values — explicit invocation beats persistent config.
    pub fn load(allocator: std.mem.Allocator) Config {
        return loadWithOverride(allocator, null);
    }

    pub const DiskRevision = union(enum) {
        untracked,
        failed,
        missing,
        content: u64,

        pub fn of(bytes: []const u8) DiskRevision {
            return .{ .content = std.hash.Wyhash.hash(0, bytes) };
        }

        fn check(self: DiskRevision, allocator: std.mem.Allocator, path: []const u8) !void {
            switch (self) {
                .untracked => return,
                .failed => return error.ConfigNotLoaded,
                .missing, .content => {},
            }
            const bytes = readfile.cappedAlloc(allocator, path, MAX_FILE_BYTES) catch |err| switch (err) {
                error.OpenFailed => {
                    if (!missingConfig(path)) return error.ConfigUnreadable;
                    if (self != .missing) return error.ConfigChanged;
                    return;
                },
                error.StreamTooLong => return error.ConfigChanged,
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.ConfigUnreadable,
            };
            defer allocator.free(bytes);
            if (!std.meta.eql(self, of(bytes))) return error.ConfigChanged;
        }
    };

    /// Load with an optional explicit path that overrides the default
    /// XDG / ~/.config search. Used by --config <path>.
    pub fn loadWithOverride(allocator: std.mem.Allocator, override_path: ?[]const u8) Config {
        const resolved: ?[]u8 = if (override_path) |p|
            allocator.dupe(u8, p) catch null
        else
            resolveConfigPath(allocator) catch null;
        var fallback = Config{ .disk = .failed };
        if (resolved) |path| {
            defer allocator.free(path);
            if (loadFromPath(allocator, path)) |cfg| {
                return cfg;
            } else |err| switch (err) {
                error.PathTooLong => warnConfig("config path too long: {s}", .{path}),
                error.NotReadable => {
                    // Only a genuinely absent file permits first-run saves.
                    if (missingConfig(path)) fallback.disk = .missing;
                    if (override_path != null) warnConfig("--config path {s} not readable, using defaults", .{path});
                },
                // Already warned by loadFromPath, naming the file.
                error.TooLarge => {},
                error.OutOfMemory => warnConfig("out of memory reading {s}, using defaults", .{path}),
            }
        }
        applyEnvOverrides(&fallback, allocator);
        return fallback;
    }

    fn missingConfig(path: []const u8) bool {
        const c = @import("c.zig").c;
        var buf: [4096]u8 = undefined;
        const z = @import("util/pathz.zig").pathZ(&buf, path) catch return false;
        var st: c.struct_stat = undefined;
        return c.lstat(z, &st) != 0 and std.c._errno().* == c.ENOENT;
    }

    pub const LoadError = error{ PathTooLong, NotReadable, TooLarge, OutOfMemory };

    /// Read and parse one config file, env overrides included.
    ///
    /// Unlike `loadWithOverride` an unreadable file is an ERROR, not
    /// "use defaults": a LIVE reload that raced an editor's rename would
    /// otherwise silently reset every setting, so the watcher must ignore a
    /// temporary deletion. A file over `MAX_FILE_BYTES` is refused the same
    /// way rather than parsed in part: a truncated file changes meaning
    /// silently, and `save` could never have written one.
    pub fn loadFromPath(allocator: std.mem.Allocator, path: []const u8) LoadError!Config {
        const bytes = readfile.cappedAlloc(allocator, path, MAX_FILE_BYTES) catch |err| switch (err) {
            error.PathTooLong => return error.PathTooLong,
            error.OpenFailed, error.ReadFailed, error.MkdirFailed => return error.NotReadable,
            error.StreamTooLong => {
                warnConfig("{s} is larger than {d} KiB and was not loaded", .{ path, MAX_FILE_BYTES / 1024 });
                return error.TooLarge;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer allocator.free(bytes);
        var cfg = try loadFromBytes(allocator, bytes);
        cfg.disk = .of(bytes);
        applyEnvOverrides(&cfg, allocator);
        return cfg;
    }

    /// Env overrides — highest priority, beating the file. Applied to
    /// the Default settings only; named profiles keep their own values.
    fn applyEnvOverrides(cfg: *Config, allocator: std.mem.Allocator) void {
        if (@import("util/profile.zig").getenv("SKETERM_SCROLLBACK")) |env| {
            if (std.fmt.parseInt(u32, env, 10)) |n| cfg.settings.scrollback = n else |_| {}
        }
        if (@import("util/profile.zig").getenv("SKETERM_FONT")) |env_path| {
            if (cfg.arena == null) cfg.arena = std.heap.ArenaAllocator.init(allocator);
            const arena = cfg.arena.?.allocator();
            cfg.settings.font_path = arena.dupe(u8, env_path) catch cfg.settings.font_path;
        }
    }

    pub fn loadFromBytes(allocator: std.mem.Allocator, body: []const u8) !Config {
        var cfg = Config{ .arena = std.heap.ArenaAllocator.init(allocator) };
        errdefer cfg.deinit();
        try parseInto(&cfg, body);
        return cfg;
    }

    /// Atomic write to `path`: serialise every key whose value differs
    /// from the schema default (so the file stays minimal). On disk
    /// the format round-trips through `loadFromBytes` exactly. Uses
    /// libc since Zig 0.16's `std.fs` now needs an `Io` instance we
    /// don't thread through here.
    /// Whether the `[platform.<this platform>]` section sets `key`.
    ///
    /// This is the one place the platform feature is lossy, and it is
    /// worth knowing about: the section is applied INLINE at parse
    /// time, so by the time anything reads a Config there is no
    /// difference between "the user wrote `font_size = 16` at top
    /// level" and "`[platform.macos]` set it". A save therefore writes
    /// the effective value at top level as well, and the other
    /// platform's default for that key becomes this platform's value
    /// unless its own section says otherwise. Undoing that would mean
    /// per-key provenance through all ~150 serialiser branches; the
    /// sections themselves survive verbatim, which is the part that
    /// would actually be data loss.
    pub fn platformOverridesKey(self: *const Config, key: []const u8) bool {
        for (self.platform_sections.items) |sec| {
            if (!Platform.matchesCurrent(sec.name)) continue;
            for (sec.lines.items) |kv| {
                if (std.mem.eql(u8, kv.key, key)) return true;
            }
        }
        return false;
    }

    /// Whether this config carries any `[platform.<name>]` section —
    /// what a UI checks before warning that a save flattens the
    /// current platform's overrides into the top level.
    pub fn hasPlatformSections(self: *const Config) bool {
        return self.platform_sections.items.len > 0;
    }

    pub fn save(self: *Config, allocator: std.mem.Allocator, path: []const u8) !void {
        if (self.disk == .failed) return error.ConfigNotLoaded;
        try makeParentDirs(path);
        if (self.hasPlatformSections()) {
            warnConfig(
                "saving a config with [platform.*] sections: the sections are kept verbatim, but this platform's overrides are also written at top level (see docs/config.md)",
                .{},
            );
        }

        // Often a link into a dotfiles checkout: write the file it names and leave the link.
        var real_buf: [4096:0]u8 = undefined;
        const real = try @import("util/pathz.zig").resolveLinks(&real_buf, path);
        var pending = PendingSave{ .cfg = self, .allocator = allocator, .path = path };
        try atomicwrite.writeSerialized(
            allocator,
            real,
            MAX_FILE_BYTES,
            0o600,
            &pending,
            PendingSave.serialise,
        );
        // Never re-read after rename: another writer could already have won.
        self.disk = pending.revision;
        self.save_failed = false;
    }

    const PendingSave = struct {
        cfg: *const Config,
        allocator: std.mem.Allocator,
        path: []const u8,
        revision: DiskRevision = .untracked,

        fn serialise(self: *PendingSave, w: *std.Io.Writer) !void {
            try self.cfg.serialise(w);
            self.revision = .of(w.buffered());
            try self.cfg.disk.check(self.allocator, self.path);
        }
    };

    /// Emit every pane-level key of `s` that differs from `base`.
    /// Top-level (Default) settings diff against the schema defaults;
    /// profile sections diff against the Default settings — so a
    /// profile section only carries what makes it different.
    fn serialiseSettings(s: *const ProfileSettings, base: *const ProfileSettings, w: *std.Io.Writer) !void {
        try writeRows(profile_keys, s, base, w);
    }

    /// Same content as save() but directly into a Writer — used by
    /// tests + the prefs dialog's preview path. The flat keys come out
    /// of the key table in table order; the sections follow by hand.
    pub fn serialise(self: *const Config, w: *std.Io.Writer) !void {
        try w.writeAll("# sketerm config (auto-saved by Preferences dialog)\n");

        // Default profile settings, at top level (key compat with
        // pre-profile configs), then the app-level keys.
        try serialiseSettings(&self.settings, &profile_defaults, w);
        try writeRows(app_keys, self, &app_defaults, w);

        // Platform sections go BEFORE the profile sections, because a
        // profile is seeded from the Default settings as parsed so far
        // — writing them after would drop their values out of every
        // profile on the next load and quietly change the file's
        // meaning.
        for (self.platform_sections.items) |sec| {
            try w.print("\n[platform.{s}]\n", .{sec.name});
            for (sec.lines.items) |kv| try w.print("{s} = {s}\n", .{ kv.key, kv.value });
        }

        for (self.profiles.items) |prof| {
            try w.print("\n[profile.{s}]\n", .{prof.name});
            try serialiseSettings(&prof.settings, &self.settings, w);
        }

        for (self.domains.items) |dom| {
            try w.print("\n[domain.{s}]\n", .{dom.name});
            if (dom.host.len > 0) {
                // The prefix is deliberately redundant with transport=tor:
                // old versions preserve host but reject the new enum. The
                // leading '-' then trips their option-shaped-host guard, so a
                // save there remains fail-closed and a new version recovers it.
                if (dom.transport == .tor)
                    try w.print("host = -tor:{s}\n", .{dom.host})
                else
                    try w.print("host = {s}\n", .{dom.host});
            }
            if (dom.transport != .auto) try w.print("transport = {s}\n", .{@tagName(dom.transport)});
            if (dom.peers) try w.writeAll("peers = true\n");
            if (dom.peer_link != .outbound) try w.print("peer_link = {s}\n", .{@tagName(dom.peer_link)});
        }

        // Every key is written for an LSP section rather than diffed
        // against the built-in: a section that silently inherited half
        // its fields from a built-in that later CHANGES would quietly
        // change behaviour on upgrade, which is exactly what a written
        // config is meant to prevent.
        for (self.lsp_servers.items) |srv| {
            try w.print("\n[lsp.{s}]\n", .{srv.name});
            if (srv.command.len > 0) try w.print("command = {s}\n", .{srv.command});
            if (srv.args.len > 0) try w.print("args = {s}\n", .{srv.args});
            if (srv.languages.len > 0) try w.print("languages = {s}\n", .{srv.languages});
            if (srv.root_files.len > 0) try w.print("root_files = {s}\n", .{srv.root_files});
            if (srv.init_options.len > 0) try w.print("init_options = {s}\n", .{srv.init_options});
            if (srv.settings.len > 0) try w.print("settings = {s}\n", .{srv.settings});
            if (!srv.enabled) try w.writeAll("enabled = false\n");
        }

        if (!self.mcp.isEmpty()) {
            try w.writeAll("\n[mcp]\n");
            try serialiseMcpKeys(&self.mcp, w);
        }
        for (self.mcp_profiles.items) |prof| {
            try w.print("\n[mcp.{s}]\n", .{prof.name});
            try serialiseMcpKeys(&prof, w);
        }
    }

    /// The `[mcp.<name>]` policy record, or null when no such section
    /// exists (`sketerm mcp --profile` treats that as a hard error —
    /// silently running unrestricted would be the worst outcome).
    pub fn mcpProfile(self: *const Config, name: []const u8) ?*const McpProfile {
        for (self.mcp_profiles.items) |*p| {
            if (std.mem.eql(u8, p.name, name)) return p;
        }
        return null;
    }

    /// The server that should handle `language_id`: a `[lsp.<name>]`
    /// section first (it replaces a built-in of the same name at parse
    /// time, so the list is already merged), then the built-in table.
    /// Null when nothing claims the language.
    pub fn lspServerFor(self: *const Config, language_id: []const u8) ?*const LspServer {
        return self.lspServerForInstalled(language_id, null, null);
    }

    /// Same, but skipping servers whose command is not actually present
    /// — so configuring `zls` AND a fallback for Zig does the obvious
    /// thing on a machine that only has one of them. `installed` is a
    /// callback so this module stays free of any filesystem or PATH
    /// dependency (it is compiled into `sketerm-mux`); null means "do
    /// not check", which is what the config tests want.
    pub fn lspServerForInstalled(
        self: *const Config,
        language_id: []const u8,
        ctx: ?*anyopaque,
        installed: ?*const fn (ctx: ?*anyopaque, command: []const u8) bool,
    ) ?*const LspServer {
        if (!self.editor_lsp) return null;
        for (self.lsp_servers.items) |*s| {
            if (!s.handles(language_id)) continue;
            if (installed) |f| {
                if (!f(ctx, s.command)) continue;
            }
            return s;
        }
        for (&lsp_servers.builtins) |*b| {
            // A user section with this name has already been consulted
            // above; consulting the built-in too would resurrect a
            // server the user switched off.
            if (self.hasLspSection(b.name)) continue;
            if (!b.handles(language_id)) continue;
            if (installed) |f| {
                if (!f(ctx, b.command)) continue;
            }
            return b;
        }
        return null;
    }

    /// Every enabled server claiming `language_id`, in resolution
    /// order (user sections, then non-overridden built-ins), WITHOUT
    /// an installed check — for the remote-document path, where
    /// "installed" can only be answered by the host that will run the
    /// server (the daemon walks this list and picks the first present
    /// on ITS PATH). Caller owns the slice; records borrow the config
    /// arena, so use them before the next config swap.
    pub fn lspServerCandidates(
        self: *const Config,
        language_id: []const u8,
        alloc: std.mem.Allocator,
    ) error{OutOfMemory}![]const LspServer {
        var out: std.ArrayList(LspServer) = .empty;
        errdefer out.deinit(alloc);
        if (!self.editor_lsp) return out.toOwnedSlice(alloc);
        for (self.lsp_servers.items) |*s| {
            if (s.handles(language_id)) try out.append(alloc, s.*);
        }
        for (&lsp_servers.builtins) |*b| {
            if (self.hasLspSection(b.name)) continue;
            if (b.handles(language_id)) try out.append(alloc, b.*);
        }
        return out.toOwnedSlice(alloc);
    }

    /// Editable record for `name`, materializing a `[lsp.<name>]`
    /// section (seeded from the built-in) the first time the UI writes
    /// to it. `arena` must be the one backing this Config.
    ///
    /// Materializing on WRITE rather than on read is deliberate: a user
    /// who never touches a server keeps a config file with no section
    /// for it, and so keeps following the built-in as it evolves.
    pub fn lspServerMut(self: *Config, arena: std.mem.Allocator, name: []const u8) ?*LspServer {
        return findOrCreateLspServer(self, arena, name) catch null;
    }

    // ── symbol_map.<name> / hint.<name> list editing ─────────────
    //
    // The two prefix-keyed families the Preferences dialog can add to
    // and remove from. Both live on the config arena: a removed entry's
    // strings are not freed (the arena outlives the edit and is thrown
    // away whole), and a name is fixed at creation — renaming would
    // mean rewriting a config key on every keystroke.

    pub fn findSymbolMap(self: *Config, name: []const u8) ?*SymbolMap {
        for (self.symbol_maps.items) |*sm| {
            if (std.mem.eql(u8, sm.name, name)) return sm;
        }
        return null;
    }

    /// Append a symbol map. `range` uses the config syntax
    /// (`U+E0A0-U+E0A3`); an empty family is allowed here and simply
    /// skipped by the renderer, matching a config line the user has
    /// half-filled.
    pub fn addSymbolMap(
        self: *Config,
        arena: std.mem.Allocator,
        name: []const u8,
        range: []const u8,
        family: []const u8,
    ) !*SymbolMap {
        try checkEntryName(name);
        if (self.findSymbolMap(name) != null) return error.DuplicateName;
        const r = try parseCodepointRange(range);
        try self.symbol_maps.append(arena, .{
            .name = try arena.dupe(u8, name),
            .lo = r.lo,
            .hi = r.hi,
            .family = try arena.dupe(u8, family),
        });
        return &self.symbol_maps.items[self.symbol_maps.items.len - 1];
    }

    pub fn removeSymbolMap(self: *Config, name: []const u8) bool {
        for (self.symbol_maps.items, 0..) |sm, i| {
            if (std.mem.eql(u8, sm.name, name)) {
                _ = self.symbol_maps.orderedRemove(i);
                return true;
            }
        }
        return false;
    }

    pub fn findHintRule(self: *Config, name: []const u8) ?*HintRule {
        for (self.hint_rules.items) |*hr| {
            if (std.mem.eql(u8, hr.name, name)) return hr;
        }
        return null;
    }

    /// Append a hint rule with the parser's own defaults (empty
    /// pattern, `copy`). A rule with no pattern matches nothing, so a
    /// freshly added one is inert until its regex is filled in.
    pub fn addHintRule(self: *Config, arena: std.mem.Allocator, name: []const u8) !*HintRule {
        try checkEntryName(name);
        if (self.findHintRule(name) != null) return error.DuplicateName;
        try self.hint_rules.append(arena, .{ .name = try arena.dupe(u8, name) });
        return &self.hint_rules.items[self.hint_rules.items.len - 1];
    }

    pub fn removeHintRule(self: *Config, name: []const u8) bool {
        for (self.hint_rules.items, 0..) |hr, i| {
            if (std.mem.eql(u8, hr.name, name)) {
                _ = self.hint_rules.orderedRemove(i);
                return true;
            }
        }
        return false;
    }

    pub fn hasLspSection(self: *const Config, name: []const u8) bool {
        for (self.lsp_servers.items) |*s| {
            if (std.mem.eql(u8, s.name, name)) return true;
        }
        return false;
    }

    /// Every server the UI should list: user sections, then the
    /// built-ins they did not override. The slice is caller-owned.
    pub fn lspServerList(self: *const Config, alloc: std.mem.Allocator) error{OutOfMemory}![]const LspServer {
        var out: std.ArrayList(LspServer) = .empty;
        errdefer out.deinit(alloc);
        for (self.lsp_servers.items) |s| try out.append(alloc, s);
        for (lsp_servers.builtins) |b| {
            if (self.hasLspSection(b.name)) continue;
            try out.append(alloc, b);
        }
        return out.toOwnedSlice(alloc);
    }

    /// Resolve a profile name to its settings. Empty name, the
    /// reserved "default", and unknown names all yield the Default
    /// settings — a pane whose profile was deleted degrades to
    /// Default instead of dangling.
    pub fn profileSettings(self: *const Config, name: []const u8) *const ProfileSettings {
        if (name.len == 0 or std.mem.eql(u8, name, "default")) return &self.settings;
        for (self.profiles.items) |*p| {
            if (std.mem.eql(u8, p.name, name)) return &p.settings;
        }
        return &self.settings;
    }

    /// Whether the launcher should start this app with GPU rendering:
    /// a `gpu_apps` entry matches the .desktop Name or the Exec
    /// binary's basename (both case-insensitive).
    pub fn appWantsGpu(self: *const Config, name: []const u8, exec: []const u8) bool {
        return gpuAppsMatch(self.gpu_apps, name, exec);
    }

    /// Look up a domain by name and allocate its transport-prefixed
    /// host spec ("udp:host" / "host"). Null when no such domain or
    /// the section never set a host.
    pub fn resolveDomain(self: *const Config, name: []const u8, allocator: std.mem.Allocator) ?[]u8 {
        for (self.domains.items) |*d| {
            if (!std.mem.eql(u8, d.name, name)) continue;
            if (d.host.len == 0) return null;
            return d.hostSpec(allocator) catch null;
        }
        return null;
    }

    /// The `[domain.<name>]` a call-in member dials (`peer_hub_domain`);
    /// null when unset.
    /// @return error.HubAndCallin together with `peer_hub`; error.NoSuchDomain
    /// when that section is missing or sets no host.
    pub fn peerHubDomain(self: *const Config) error{ HubAndCallin, NoSuchDomain }!?*const Domain {
        if (self.peer_hub_domain.len == 0) return null;
        if (self.peer_hub) return error.HubAndCallin;
        const d = self.domainNamed(self.peer_hub_domain) orelse return error.NoSuchDomain;
        return if (d.host.len == 0) error.NoSuchDomain else d;
    }

    /// The `[domain.<name>]` section, or null.
    pub fn domainNamed(self: *const Config, name: []const u8) ?*const Domain {
        for (self.domains.items) |*d| if (std.mem.eql(u8, d.name, name)) return d;
        return null;
    }

    /// The first `[domain.<name>]` whose host spec is `spec`: the name a
    /// person knows that host by, since every command resolves a domain
    /// to its spec before the GUI sees it.
    pub fn domainForSpec(self: *const Config, spec: []const u8) ?*const Domain {
        for (self.domains.items) |*d| if (d.hasSpec(spec)) return d;
        return null;
    }

    /// The first `[domain.<name>]` whose `host` is `host`, whatever its
    /// transport: the name for a bare host or one hop of a route.
    pub fn domainForHost(self: *const Config, host: []const u8) ?*const Domain {
        if (host.len == 0) return null;
        for (self.domains.items) |*d| if (std.mem.eql(u8, d.host, host)) return d;
        return null;
    }
};

/// Pure matcher behind Config.appWantsGpu (testable without a Config).
fn gpuAppsMatch(gpu_apps: []const u8, name: []const u8, exec: []const u8) bool {
    if (gpu_apps.len == 0) return false;
    // Exec's binary basename: first whitespace-delimited token, after
    // the last '/' (Exec lines carry args; env wrappers are rare
    // enough to ignore).
    const first_end = std.mem.indexOfAny(u8, exec, " \t") orelse exec.len;
    const first = exec[0..first_end];
    const base = if (std.mem.lastIndexOfScalar(u8, first, '/')) |i| first[i + 1 ..] else first;
    var it = std.mem.splitScalar(u8, gpu_apps, ',');
    while (it.next()) |raw| {
        const entry = std.mem.trim(u8, raw, " \t");
        if (entry.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(entry, name) or std.ascii.eqlIgnoreCase(entry, base))
            return true;
    }
    return false;
}

fn eqColor(a: [4]f32, b: [4]f32) bool {
    return a[0] == b[0] and a[1] == b[1] and a[2] == b[2] and a[3] == b[3];
}

fn writeColor(w: *std.Io.Writer, key: []const u8, c: [4]f32) !void {
    const r: u8 = @intFromFloat(@round(c[0] * 255.0));
    const g: u8 = @intFromFloat(@round(c[1] * 255.0));
    const b: u8 = @intFromFloat(@round(c[2] * 255.0));
    try w.print("{s} = #{x:0>2}{x:0>2}{x:0>2}\n", .{ key, r, g, b });
}

/// Like `writeColor` but keeps the alpha channel (`#rrggbbaa`). Used
/// by the keys whose colour is meaningfully translucent — plain
/// `writeColor` drops alpha, which would silently turn an overlay
/// solid on the next save.
fn writeColorA(w: *std.Io.Writer, key: []const u8, c: [4]f32) !void {
    const q = struct {
        fn f(v: f32) u8 {
            return @intFromFloat(@round(std.math.clamp(v, 0.0, 1.0) * 255.0));
        }
    }.f;
    try w.print("{s} = #{x:0>2}{x:0>2}{x:0>2}{x:0>2}\n", .{ key, q(c[0]), q(c[1]), q(c[2]), q(c[3]) });
}

fn writePalette16(w: *std.Io.Writer, key: []const u8, pal: [16][3]u8) !void {
    try w.print("{s} = ", .{key});
    for (pal, 0..) |rgb, i| {
        if (i != 0) try w.writeAll(":");
        try w.print("#{x:0>2}{x:0>2}{x:0>2}", .{ rgb[0], rgb[1], rgb[2] });
    }
    try w.writeAll("\n");
}

const makeParentDirs = @import("util/pathz.zig").makeParentDirs;

/// The config file this user reads and the Preferences dialog writes:
/// $XDG_CONFIG_HOME/sketerm/config.conf, else ~/.config/sketerm/config.conf.
/// Allocates the path; caller frees.
/// @return error.NoConfigPath when neither variable is set.
pub fn resolveConfigPath(allocator: std.mem.Allocator) ![]u8 {
    const env = @import("util/env.zig");
    if (env.get("XDG_CONFIG_HOME")) |x| {
        return std.fmt.allocPrint(allocator, "{s}/sketerm/config.conf", .{x});
    }
    if (env.get("HOME")) |home| {
        return std.fmt.allocPrint(allocator, "{s}/.config/sketerm/config.conf", .{home});
    }
    return error.NoConfigPath;
}

/// One config.conf line as `parseInto` reads it: the one line grammar,
/// shared with the line-preserving editor in `config_edit.zig`.
pub const ConfLine = union(enum) {
    /// Empty, whitespace or a `#` comment.
    blank,
    /// `[inside]`, the inside trimmed.
    section: []const u8,
    entry: struct { key: []const u8, value: []const u8 },
    /// No `=`: warned and skipped.
    malformed,

    pub fn of(raw: []const u8) ConfLine {
        const line = trim(stripComment(raw));
        if (line.len == 0) return .blank;
        if (line.len >= 2 and line[0] == '[' and line[line.len - 1] == ']') return .{ .section = trim(line[1 .. line.len - 1]) };
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return .malformed;
        return .{ .entry = .{ .key = trim(line[0..eq]), .value = trim(line[eq + 1 ..]) } };
    }
};

fn parseInto(cfg: *Config, body: []const u8) !void {
    const arena = cfg.arena.?.allocator();
    var lines = std.mem.splitScalar(u8, body, '\n');
    var lineno: usize = 0;
    // Section state. `null`/`null` = global; at most one non-null.
    // `[profile.default]` points at cfg.settings so a section-style
    // Default round-trips; new profiles seed from the Default
    // settings parsed SO FAR — global keys must precede profile
    // sections (the serializer always writes them that way).
    var current_settings: ?*ProfileSettings = null;
    var current_profile_name: []const u8 = "";
    var current_domain: ?*Domain = null;
    var current_lsp: ?*LspServer = null;
    var current_mcp: ?*McpProfile = null;
    // `[platform.<name>]` for a platform that is NOT ours: the lines
    // are still parsed, against a throwaway Config, so a typo in the
    // macOS section is reported on Linux instead of waiting until the
    // user changes machines. One scratch config for the whole parse —
    // it is written to and never read.
    var current_platform: ?*PlatformSection = null;
    var current_platform_applies = false;
    var scratch: ?Config = null;
    defer if (scratch) |*s| s.deinit();
    while (lines.next()) |raw| {
        lineno += 1;
        const parsed = ConfLine.of(raw);
        if (parsed == .blank) continue;

        // Section header: [platform.<name>], [profile.<name>],
        // [domain.<name>], [lsp.<name>], [mcp] or [mcp.<name>]. An
        // unknown section logs a warning and behaves as no-section
        // pass-through, so a future section does not strip user data.
        if (parsed == .section) {
            const inside = parsed.section;
            current_settings = null;
            current_profile_name = "";
            current_domain = null;
            current_lsp = null;
            current_mcp = null;
            current_platform = null;
            current_platform_applies = false;
            if (std.mem.startsWith(u8, inside, "platform.")) {
                const name = inside["platform.".len..];
                if (name.len == 0) {
                    warnConfigAt(lineno, "empty platform name", .{});
                    continue;
                }
                // An unrecognised platform name warns and is ignored,
                // exactly like an unknown key or section — but the
                // section is still retained and its keys are still
                // checked, so a build that does not know `windows`
                // neither drops the user's lines on save nor pretends
                // they are correct.
                if (std.meta.stringToEnum(Platform, name) == null)
                    warnConfigAt(lineno, "unknown platform '{s}' (keys checked, never applied)", .{name});
                current_platform = try findOrCreatePlatformSection(cfg, arena, name);
                current_platform_applies = Platform.matchesCurrent(name);
                continue;
            }
            if (std.mem.startsWith(u8, inside, "profile.")) {
                const name = inside["profile.".len..];
                if (name.len == 0) {
                    warnConfigAt(lineno, "empty profile name", .{});
                    continue;
                }
                if (std.mem.eql(u8, name, "default")) {
                    current_settings = &cfg.settings;
                    current_profile_name = "default";
                    continue;
                }
                const prof = try findOrCreateProfile(cfg, arena, name);
                current_settings = &prof.settings;
                current_profile_name = prof.name;
                continue;
            }
            if (std.mem.startsWith(u8, inside, "lsp.")) {
                const name = inside["lsp.".len..];
                if (name.len == 0) {
                    warnConfigAt(lineno, "empty lsp server name", .{});
                    continue;
                }
                current_lsp = try findOrCreateLspServer(cfg, arena, name);
                continue;
            }
            if (std.mem.eql(u8, inside, "mcp")) {
                current_mcp = &cfg.mcp;
                continue;
            }
            if (std.mem.startsWith(u8, inside, "mcp.")) {
                const name = inside["mcp.".len..];
                if (name.len == 0) {
                    warnConfigAt(lineno, "empty mcp profile name", .{});
                    continue;
                }
                current_mcp = try findOrCreateMcpProfile(cfg, arena, name);
                continue;
            }
            if (std.mem.startsWith(u8, inside, "domain.")) {
                const name = inside["domain.".len..];
                if (name.len == 0) {
                    warnConfigAt(lineno, "empty domain name", .{});
                    continue;
                }
                current_domain = try findOrCreateDomain(cfg, arena, name);
                continue;
            }
            warnConfigAt(lineno, "unknown section '{s}'", .{inside});
            continue;
        }

        const key, const value = switch (parsed) {
            .entry => |e| .{ e.key, e.value },
            else => {
                warnConfigAt(lineno, "expected key = value", .{});
                continue;
            },
        };
        if (current_platform) |sec| {
            try sec.lines.append(arena, .{
                .key = try arena.dupe(u8, key),
                .value = try arena.dupe(u8, value),
            });
            if (current_platform_applies) {
                // Applied inline, in file order, into the top-level
                // scope — a platform section is a conditional splice
                // of the global scope, nothing more.
                try applyKvReporting(cfg, arena, key, value, lineno);
            } else {
                if (scratch == null) scratch = Config{ .arena = std.heap.ArenaAllocator.init(cfg.arena.?.child_allocator) };
                try applyKvReporting(&scratch.?, scratch.?.arena.?.allocator(), key, value, lineno);
            }
            continue;
        }
        if (current_lsp) |srv| {
            applyLspKv(srv, arena, key, value) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                warnConfigAt(lineno, "lsp '{s}': bad value for '{s}' ({s})", .{ srv.name, key, @errorName(err) });
            };
        } else if (current_mcp) |prof| {
            applyMcpKv(prof, arena, key, value) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                warnConfigAt(lineno, "mcp '{s}': bad value for '{s}' ({s})", .{ prof.name, key, @errorName(err) });
            };
        } else if (current_domain) |dom| {
            applyDomainKv(dom, arena, key, value) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                warnConfigAt(lineno, "domain '{s}': bad value for '{s}' ({s})", .{ dom.name, key, @errorName(err) });
            };
        } else if (current_settings) |s| {
            const handled = applySettingsKv(s, arena, key, value) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                warnConfigAt(lineno, "profile '{s}': bad value for '{s}' ({s})", .{ current_profile_name, key, @errorName(err) });
                continue;
            };
            if (!handled)
                warnConfig("unknown profile key '{s}' (ignoring)", .{key});
        } else {
            try applyKvReporting(cfg, arena, key, value, lineno);
        }
    }
}

/// `applyKv` plus the parser's warning policy: an unknown key warns
/// without a line number (it is not a syntax error, just a key this
/// build does not have), a bad value warns with one. Shared by the
/// top-level scope and by `[platform.<name>]` sections, so a line
/// inside a platform section is reported exactly as it would be at
/// top level.
fn applyKvReporting(cfg: *Config, arena: std.mem.Allocator, key: []const u8, value: []const u8, lineno: usize) error{OutOfMemory}!void {
    applyKv(cfg, arena, key, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownKey => warnConfig("unknown key '{s}' (ignoring)", .{key}),
        else => warnConfigAt(lineno, "bad value for '{s}' ({s})", .{ key, @errorName(err) }),
    };
}

/// Check one top-level `key = value` as the parser would, without a
/// live Config: what a `[platform.<name>]` section for another
/// platform gets, so its keys are validated instead of skipped.
/// `error.UnknownKey` for a key this build does not have.
pub fn validateTopLevelKv(allocator: std.mem.Allocator, key: []const u8, value: []const u8) !void {
    var scratch = Config{ .arena = std.heap.ArenaAllocator.init(allocator) };
    defer scratch.deinit();
    try applyKv(&scratch, scratch.arena.?.allocator(), key, value);
}

fn findOrCreatePlatformSection(cfg: *Config, arena: std.mem.Allocator, name: []const u8) !*PlatformSection {
    for (cfg.platform_sections.items) |*p| {
        if (std.mem.eql(u8, p.name, name)) return p;
    }
    try cfg.platform_sections.append(arena, .{ .name = try arena.dupe(u8, name) });
    return &cfg.platform_sections.items[cfg.platform_sections.items.len - 1];
}

fn findOrCreateDomain(cfg: *Config, arena: std.mem.Allocator, name: []const u8) !*Domain {
    for (cfg.domains.items) |*d| {
        if (std.mem.eql(u8, d.name, name)) return d;
    }
    const dup = try arena.dupe(u8, name);
    try cfg.domains.append(arena, .{ .name = dup });
    return &cfg.domains.items[cfg.domains.items.len - 1];
}

/// Find (or create) an `[lsp.<name>]` record. A new record is SEEDED
/// from the built-in of the same name, so a section only has to carry
/// what it changes.
fn findOrCreateLspServer(cfg: *Config, arena: std.mem.Allocator, name: []const u8) !*LspServer {
    for (cfg.lsp_servers.items) |*s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    }
    var seed = LspServer{ .name = try arena.dupe(u8, name) };
    for (lsp_servers.builtins) |b| {
        if (!std.mem.eql(u8, b.name, name)) continue;
        seed = b;
        seed.name = try arena.dupe(u8, name);
        break;
    }
    try cfg.lsp_servers.append(arena, seed);
    return &cfg.lsp_servers.items[cfg.lsp_servers.items.len - 1];
}

fn applyLspKv(srv: *LspServer, arena: std.mem.Allocator, key: []const u8, value: []const u8) !void {
    if (std.mem.eql(u8, key, "command")) {
        srv.command = try expandTilde(arena, value);
    } else if (std.mem.eql(u8, key, "args")) {
        srv.args = try arena.dupe(u8, value);
    } else if (std.mem.eql(u8, key, "languages")) {
        srv.languages = try arena.dupe(u8, value);
    } else if (std.mem.eql(u8, key, "root_files")) {
        srv.root_files = try arena.dupe(u8, value);
    } else if (std.mem.eql(u8, key, "init_options")) {
        srv.init_options = try arena.dupe(u8, value);
    } else if (std.mem.eql(u8, key, "settings")) {
        srv.settings = try arena.dupe(u8, value);
    } else if (std.mem.eql(u8, key, "enabled")) {
        srv.enabled = try parseBool(value);
    } else return error.UnknownKey;
}

fn findOrCreateMcpProfile(cfg: *Config, arena: std.mem.Allocator, name: []const u8) !*McpProfile {
    for (cfg.mcp_profiles.items) |*p| {
        if (std.mem.eql(u8, p.name, name)) return p;
    }
    const dup = try arena.dupe(u8, name);
    try cfg.mcp_profiles.append(arena, .{ .name = dup });
    return &cfg.mcp_profiles.items[cfg.mcp_profiles.items.len - 1];
}

fn applyMcpKv(prof: *McpProfile, arena: std.mem.Allocator, key: []const u8, value: []const u8) !void {
    if (std.mem.eql(u8, key, "tools")) {
        prof.tools = try arena.dupe(u8, value);
    } else if (std.mem.eql(u8, key, "web_gui")) {
        prof.web_gui = try parseBool(value);
    } else if (std.mem.eql(u8, key, "web_max_fps")) {
        const fps = std.fmt.parseInt(u16, value, 10) catch return error.BadValue;
        if (fps == 0 or fps > @import("web/protocol.zig").MAX_VIEW_FPS) return error.BadValue;
        prof.web_max_fps = fps;
    } else if (std.mem.eql(u8, key, "web_idle_close_secs")) {
        const secs = std.fmt.parseInt(u32, value, 10) catch return error.BadValue;
        if (secs > @import("ipc/webtabs.zig").MAX_IDLE_CLOSE_SECS) return error.BadValue;
        prof.web_idle_close_secs = secs;
    } else if (std.mem.eql(u8, key, "web_fetch_max_tabs")) {
        const n = std.fmt.parseInt(u16, value, 10) catch return error.BadValue;
        if (n == 0 or n > @import("ipc/webfetch.zig").MAX_MAX_TABS) return error.BadValue;
        prof.web_fetch_max_tabs = n;
    } else if (std.mem.eql(u8, key, "web_webgl")) {
        prof.web_webgl = @import("web/ozone.zig").WebglPolicy.parse(value) orelse return error.BadValue;
    } else if (std.mem.eql(u8, key, "web_motion_default")) {
        prof.web_motion_default = @import("motion/replay.zig").Mode.parse(value) orelse return error.BadValue;
    } else if (std.mem.eql(u8, key, "web_motion_pack")) {
        if (!@import("motion/pack.zig").validName(value)) return error.BadValue;
        prof.web_motion_pack = try arena.dupe(u8, value);
    } else if (std.mem.eql(u8, key, "web_motion_idle_drift")) {
        prof.web_motion_idle_drift = try parseBool(value);
    } else if (std.mem.eql(u8, key, "web_screen")) {
        prof.web_screen = @import("web/screengeom.zig").Size.parse(value) orelse return error.BadValue;
    } else if (std.mem.eql(u8, key, "web_url_shortener")) {
        if (value.len > 0 and !@import("ipc/urlshort.zig").validTemplate(value)) return error.BadValue;
        prof.web_url_shortener = try arena.dupe(u8, value);
    } else if (std.mem.eql(u8, key, "web_url_shorten_min")) {
        const n = std.fmt.parseInt(u16, value, 10) catch return error.BadValue;
        if (n < 20) return error.BadValue;
        prof.web_url_shorten_min = n;
    } else return error.UnknownKey;
}

/// The keys of one `[mcp]`/`[mcp.<name>]` record; the one writer for
/// both so the bare section cannot drift from the named ones.
fn serialiseMcpKeys(prof: *const McpProfile, w: *std.Io.Writer) !void {
    if (prof.tools.len > 0) try w.print("tools = {s}\n", .{prof.tools});
    if (prof.web_gui) |v| try w.print("web_gui = {s}\n", .{if (v) "true" else "false"});
    if (prof.web_max_fps) |v| try w.print("web_max_fps = {d}\n", .{v});
    if (prof.web_idle_close_secs) |v| try w.print("web_idle_close_secs = {d}\n", .{v});
    if (prof.web_fetch_max_tabs) |v| try w.print("web_fetch_max_tabs = {d}\n", .{v});
    if (prof.web_webgl) |v| try w.print("web_webgl = {s}\n", .{@tagName(v)});
    if (prof.web_motion_default) |v| try w.print("web_motion_default = {s}\n", .{@tagName(v)});
    if (prof.web_motion_pack.len > 0) try w.print("web_motion_pack = {s}\n", .{prof.web_motion_pack});
    if (prof.web_motion_idle_drift) |v| try w.print("web_motion_idle_drift = {s}\n", .{if (v) "true" else "false"});
    if (prof.web_screen) |v| try w.print("web_screen = {f}\n", .{v});
    if (prof.web_url_shortener.len > 0) try w.print("web_url_shortener = {s}\n", .{prof.web_url_shortener});
    if (prof.web_url_shorten_min) |v| try w.print("web_url_shorten_min = {d}\n", .{v});
}

fn applyDomainKv(dom: *Domain, arena: std.mem.Allocator, key: []const u8, value: []const u8) !void {
    if (std.mem.eql(u8, key, "host")) {
        const tor_prefix_len: usize = if (std.mem.startsWith(u8, value, "-tor:"))
            5
        else if (std.mem.startsWith(u8, value, "tor:"))
            4
        else
            0;
        if (tor_prefix_len != 0) {
            if (value.len == tor_prefix_len) return error.BadTransport;
            dom.host = try arena.dupe(u8, value[tor_prefix_len..]);
            dom.transport = .tor;
            dom.host_forced_tor = true;
        } else {
            dom.host = try arena.dupe(u8, value);
        }
    } else if (std.mem.eql(u8, key, "transport")) {
        // A `tor:`-prefixed host is a forced route, so a later `transport`
        // key may not quietly demote it: last-writer-wins here would turn
        // `host = tor:h` + `transport = udp` into a direct UDP dial.
        if (std.mem.eql(u8, value, "auto")) {
            if (dom.host_forced_tor) return error.BadTransport;
            dom.transport = .auto;
        } else if (std.mem.eql(u8, value, "ssh")) {
            if (dom.host_forced_tor) return error.BadTransport;
            dom.transport = .ssh;
        } else if (std.mem.eql(u8, value, "udp")) {
            if (dom.host_forced_tor) return error.BadTransport;
            dom.transport = .udp;
        } else if (std.mem.eql(u8, value, "tor")) {
            dom.transport = .tor;
        } else return error.BadTransport;
    } else if (std.mem.eql(u8, key, "peers")) {
        dom.peers = try parseBool(value);
    } else if (std.mem.eql(u8, key, "peer_link")) {
        dom.peer_link = std.meta.stringToEnum(PeerLinkDirection, value) orelse return error.BadValue;
    } else return error.UnknownKey;
}

fn findOrCreateProfile(cfg: *Config, arena: std.mem.Allocator, name: []const u8) !*Profile {
    for (cfg.profiles.items) |*p| {
        if (std.mem.eql(u8, p.name, name)) return p;
    }
    const dup = try arena.dupe(u8, name);
    // Seed from the Default settings parsed so far: profiles are
    // complete copies, and the section's keys override from there.
    // (No need to deep-copy the strings — they live in the same
    // arena and are never mutated in place.)
    try cfg.profiles.append(arena, .{ .name = dup, .settings = cfg.settings });
    return &cfg.profiles.items[cfg.profiles.items.len - 1];
}

/// Expand `~` / `~/...` to `$HOME` / `$HOME/...` for path-valued
/// config keys. Returns an arena-duped slice (either the original
/// or the expanded form). `~user` (other-user expansion) is
/// intentionally NOT supported — shell-only, would need pwent.
/// Title templates are validated where they are parsed, because the
/// placeholder set is CLOSED: `{{ TITEL }}` can only ever be a typo,
/// and a title that silently renders blank forever is the worst way to
/// learn that. A rejected template warns (naming the bad placeholder
/// and listing the valid ones) and falls back to `fallback`, so one
/// bad line never costs the user the rest of their config.
fn parseTitleTemplate(
    arena: std.mem.Allocator,
    key: []const u8,
    value: []const u8,
    fallback: []const u8,
) ![]const u8 {
    var tdiag: titlefmt.Diag = .{};
    titlefmt.validate(value, &tdiag) catch |err| {
        switch (err) {
            error.UnknownPlaceholder => warnConfig(
                "{s}: unknown placeholder '{s}' (valid: {s}) - using the default",
                .{ key, tdiag.name, titlefmt.field_list },
            ),
            error.UnterminatedPlaceholder => warnConfig(
                "{s}: unterminated '{{{{' at offset {d} - using the default",
                .{ key, tdiag.offset },
            ),
        }
        return fallback;
    };
    return arena.dupe(u8, value);
}

fn expandTilde(arena: std.mem.Allocator, value: []const u8) ![]const u8 {
    if (value.len == 0 or value[0] != '~') return arena.dupe(u8, value);
    if (value.len > 1 and value[1] != '/') return arena.dupe(u8, value);
    const home = @import("util/profile.zig").getenv("HOME") orelse return arena.dupe(u8, value);
    if (value.len == 1) return arena.dupe(u8, home);
    return std.fmt.allocPrint(arena, "{s}{s}", .{ home, value[1..] });
}

// ── The key table ────────────────────────────────────────────────
//
// Every flat `key = value` the file accepts is ONE row here: its name,
// the field it writes, its scope and its codec. The parser, the
// serialiser, `cloneInto` and the round-trip tests all walk this table
// at comptime, so a key in it cannot be parsed but not written, written
// but not cloned, or shipped untested, and a `Config`/`ProfileSettings`
// field with no row fails the build (the comptime block after the
// table). Row order is FILE order: the serialiser writes rows top to
// bottom, and that order is what older builds already read back, so
// append rather than reorder.
//
// Adding a key is a field on the struct, one row here and a row in
// docs/config.md. An alias is `.{ .name = "old", .scope = <same>,
// .codec = .{ .alias = "new" } }`; a retired key is
// `.{ .name = "old", .codec = .retired }`. Prefix families
// (`keybind.`, `light.`, ...) are rows too, with a handler each in
// `applyFamily`, `writeRow` and `cloneRow`.

pub const Scope = enum { app, profile };

/// A key's value grammar: how the text is parsed, which field types it
/// fits and how a value is written back.
pub const Codec = union(enum) {
    bool,
    /// A bool that also accepts a word pair (`allow`/`deny`); the word,
    /// never `true`/`false`, is what the serialiser writes.
    bool_words: Words,
    int: Int,
    float: Float,
    /// `#rrggbb`; the alpha channel is dropped on write.
    color,
    /// `#rrggbbaa`.
    color_a,
    palette16,
    /// Tag names, with `-` and `_` interchangeable on read.
    enum_: Enum,
    string,
    /// String with a leading `~` expanded to `$HOME`.
    path,
    /// String stored only when `check` accepts it.
    validated: Validated,
    /// A title template: a bad one WARNS and falls back to the default
    /// instead of failing the line, because the placeholder set is
    /// closed and a typo must not blank every title.
    template,
    /// Repeated key: every line appends one checked entry to a list.
    string_list: Validated,
    /// Another spelling of the named row.
    alias: []const u8,
    /// Accepted and ignored, so an old file loads without a warning.
    retired,
    // Prefix families: the row's name is the prefix (`keybind.`) and
    // the field is the list the family fills.
    keybinds,
    hint_rules,
    symbol_maps,
    shader_params,
    color_set,

    pub const Words = struct { yes: []const u8, no: []const u8 };

    pub const Int = struct {
        min: ?i64 = null,
        max: ?i64 = null,
        /// Zero passes the range check: an "off" value below `min`.
        zero_ok: bool = false,

        fn allows(self: Int, n: i64) bool {
            if (self.zero_ok and n == 0) return true;
            if (self.min) |m| if (n < m) return false;
            if (self.max) |m| if (n > m) return false;
            return true;
        }
    };

    pub const Float = struct {
        /// Present bounds CLAMP rather than reject.
        min: ?f32 = null,
        max: ?f32 = null,
        /// Decimals written back.
        precision: u8 = 2,
    };

    pub const Enum = struct {
        /// What the serialiser writes: the tag, or the tag with `_` as `-`.
        spelling: enum { tag, hyphen } = .tag,
        /// The values that `true` and `false` stand for, for a key that
        /// was a bool once. Read only.
        was_bool: ?Words = null,

        fn canonical(self: Enum, value: []const u8) []const u8 {
            const words = self.was_bool orelse return value;
            const yes = parseBool(value) catch return value;
            return if (yes) words.yes else words.no;
        }
    };

    pub const Validated = struct {
        check: *const fn ([]const u8) anyerror!void,
        /// A value `check` accepts, for the round-trip test.
        sample: []const u8,
    };

    pub fn isFamily(self: Codec) bool {
        return switch (self) {
            .keybinds, .hint_rules, .symbol_maps, .shader_params, .color_set => true,
            else => false,
        };
    }

    /// One field holding one value: what the generic parse, write and
    /// sample paths handle (lists, aliases, retired keys and families
    /// each have their own).
    pub fn isScalar(self: Codec) bool {
        return switch (self) {
            .string_list, .alias, .retired => false,
            else => !self.isFamily(),
        };
    }
};

pub const Key = struct {
    /// The key as written in the file; for a family, its prefix.
    name: []const u8,
    /// The field written; defaults to `name`. Unused by alias/retired rows.
    field: ?[]const u8 = null,
    scope: Scope = .app,
    codec: Codec,

    pub fn fieldName(self: Key) []const u8 {
        return self.field orelse self.name;
    }
};

fn checkWebSearchEngine(v: []const u8) anyerror!void {
    // An engine that cannot take a query, or is not a web URL at all,
    // would turn every search into a broken navigation.
    if (std.mem.indexOf(u8, v, "{q}") == null or
        !(std.mem.startsWith(u8, v, "https://") or std.mem.startsWith(u8, v, "http://")))
        return error.BadWebSearchEngine;
}

/// Validated by SHAPE only: the Tor endpoint may itself be a later line.
fn checkWebRoute(v: []const u8) anyerror!void {
    if (!webroute.Spec.validText(v)) return error.BadWebRoute;
}

/// `lo:hi`, checked here so a typo warns at load, not mid-ssh.
fn checkUdpPortRange(v: []const u8) anyerror!void {
    const colon = std.mem.indexOfScalar(u8, v, ':') orelse return error.BadPortRange;
    const lo = try std.fmt.parseInt(u16, v[0..colon], 10);
    const hi = try std.fmt.parseInt(u16, v[colon + 1 ..], 10);
    if (lo == 0 or hi < lo) return error.BadPortRange;
}

fn checkTorSocksEndpoint(v: []const u8) anyerror!void {
    _ = socks5_client.Endpoint.parse(v) catch return error.BadTorSocksEndpoint;
}

fn checkFilterListUrl(v: []const u8) anyerror!void {
    if (!filtersub.validUrl(v)) return error.BadFilterListUrl;
}

pub const keys = [_]Key{
    // ── Profile-level (ProfileSettings) ──────────────────────────
    // Font.
    .{ .name = "font", .field = "font_path", .scope = .profile, .codec = .path },
    .{ .name = "font_path", .scope = .profile, .codec = .{ .alias = "font" } },
    .{ .name = "font_family", .scope = .profile, .codec = .string },
    .{ .name = "font_family_bold", .scope = .profile, .codec = .string },
    .{ .name = "font_family_italic", .scope = .profile, .codec = .string },
    .{ .name = "font_family_bold_italic", .scope = .profile, .codec = .string },
    .{ .name = "builtin_box_drawing", .scope = .profile, .codec = .bool },
    // CSS weights; 0 is "the font's own default", so a profile can say
    // so even when the Default profile pins a weight.
    .{ .name = "font_weight", .scope = .profile, .codec = .{ .int = .{ .min = 100, .max = 900, .zero_ok = true } } },
    .{ .name = "font_weight_bold", .scope = .profile, .codec = .{ .int = .{ .min = 100, .max = 900, .zero_ok = true } } },
    .{ .name = "font_features", .scope = .profile, .codec = .string },
    .{ .name = "font_size", .scope = .profile, .codec = .{ .int = .{} } },
    .{ .name = "editor_font_family", .scope = .profile, .codec = .string },
    .{ .name = "editor_font_size", .scope = .profile, .codec = .{ .int = .{} } },
    .{ .name = "line_pad_px", .scope = .profile, .codec = .{ .int = .{} } },
    .{ .name = "line_spacing", .scope = .profile, .codec = .{ .alias = "line_pad_px" } },
    .{ .name = "padding", .scope = .profile, .codec = .{ .float = .{} } },
    // Pane presentation.
    .{ .name = "pane_border_width", .scope = .profile, .codec = .{ .float = .{ .min = 0, .max = 32 } } },
    .{ .name = "pane_border_color_active", .scope = .profile, .codec = .color_a },
    .{ .name = "pane_border_color", .scope = .profile, .codec = .color_a },
    .{ .name = "pane_corner_radius", .scope = .profile, .codec = .{ .float = .{ .min = 0, .max = 64 } } },
    // Colours. These six are also the `light.`/`dark.` sub-keys (see
    // `color_set_keys`), in this order.
    .{ .name = "default_fg", .scope = .profile, .codec = .color },
    .{ .name = "default_bg", .scope = .profile, .codec = .color },
    .{ .name = "cursor_color", .scope = .profile, .codec = .color },
    .{ .name = "cursor_color_default", .scope = .profile, .codec = .bool },
    .{ .name = "scheme", .scope = .profile, .codec = .string },
    .{ .name = "palette", .scope = .profile, .codec = .palette16 },
    .{ .name = "light.", .field = "light", .scope = .profile, .codec = .color_set },
    .{ .name = "dark.", .field = "dark", .scope = .profile, .codec = .color_set },
    // Shell + child env.
    .{ .name = "shell", .scope = .profile, .codec = .path },
    .{ .name = "term", .field = "term_env", .scope = .profile, .codec = .string },
    .{ .name = "term_env", .scope = .profile, .codec = .{ .alias = "term" } },
    .{ .name = "color_term", .field = "color_term_env", .scope = .profile, .codec = .string },
    .{ .name = "color_term_env", .scope = .profile, .codec = .{ .alias = "color_term" } },
    .{ .name = "login_shell", .scope = .profile, .codec = .bool },
    .{ .name = "scrollback", .scope = .profile, .codec = .{ .int = .{} } },
    .{ .name = "custom_shader", .scope = .profile, .codec = .path },
    .{ .name = "predictive_echo", .scope = .profile, .codec = .{ .enum_ = .{} } },

    // ── App-level (Config) ───────────────────────────────────────
    // Cursor.
    .{ .name = "cursor_shape", .codec = .{ .enum_ = .{} } },
    .{ .name = "cursor_blink", .codec = .bool },
    .{ .name = "cursor_blink_ms", .codec = .{ .int = .{} } },
    .{ .name = "cursor_trail", .codec = .bool },
    .{ .name = "cursor_trail_ms", .codec = .{ .int = .{ .min = 30, .max = 2000 } } },
    // Behaviour.
    .{ .name = "bracketed_paste", .codec = .bool },
    .{ .name = "modify_other_keys", .codec = .{ .int = .{ .max = 2 } } },
    // Rendering + browser.
    .{ .name = "ligatures", .codec = .bool },
    .{ .name = "bidi", .codec = .bool },
    .{ .name = "auto_theme", .codec = .bool },
    .{ .name = "graphics_offload", .codec = .bool },
    .{ .name = "browser_max_fps", .codec = .{ .int = .{ .min = 5, .max = 1000, .zero_ok = true } } },
    .{ .name = "web_discard_minutes", .codec = .{ .int = .{} } },
    .{ .name = "web_download_ask", .codec = .bool },
    .{ .name = "web_restore_tabs", .codec = .bool },
    .{ .name = "web_offer_save_login", .codec = .bool },
    .{ .name = "web_popup_policy", .codec = .{ .enum_ = .{ .spelling = .hyphen } } },
    .{ .name = "web_search_engine", .codec = .{ .validated = .{ .check = checkWebSearchEngine, .sample = "https://example.test/search?q={q}" } } },
    .{ .name = "web_route", .codec = .{ .validated = .{ .check = checkWebRoute, .sample = "tor" } } },
    // Shell integration + bells.
    .{ .name = "shell_integration", .codec = .{ .bool_words = .{ .yes = "auto", .no = "off" } } },
    .{ .name = "bell_audible", .codec = .bool },
    .{ .name = "bell_visible", .codec = .bool },
    .{ .name = "bell_urgent", .codec = .bool },
    .{ .name = "notify_command_secs", .codec = .{ .int = .{} } },
    // Behavioural extras.
    .{ .name = "scroll_on_output", .codec = .bool },
    .{ .name = "track_tab_activity", .codec = .bool },
    .{ .name = "inactive_warn_secs", .codec = .{ .int = .{} } },
    .{ .name = "tab_ack_delay_secs", .codec = .{ .float = .{ .min = 0, .max = 6 } } },
    .{ .name = "image_memory_mb", .codec = .{ .int = .{} } },
    .{ .name = "smart_copy", .codec = .bool },
    .{ .name = "config_auto_reload", .codec = .bool },
    .{ .name = "word_chars", .codec = .string },
    .{ .name = "gtk_theme", .codec = .string },
    .{ .name = "app_keyboard_layout", .codec = .string },
    .{ .name = "app_view", .codec = .{ .enum_ = .{} } },
    .{ .name = "app_video_codec", .codec = .{ .enum_ = .{} } },
    .{ .name = "input_method", .codec = .{ .enum_ = .{} } },
    .{ .name = "gpu_apps", .codec = .string },
    .{ .name = "mux_udp_port_range", .codec = .{ .validated = .{ .check = checkUdpPortRange, .sample = "60000:61000" } } },
    .{ .name = "mux_tor_socks_endpoint", .codec = .{ .validated = .{ .check = checkTorSocksEndpoint, .sample = "127.0.0.1:9150" } } },
    .{ .name = "mux_ssh_master_max_age_secs", .codec = .{ .int = .{ .min = 0, .max = 30 * 24 * 3600 } } },
    .{ .name = "computer_check_minutes", .codec = .{ .int = .{ .min = 0, .max = 24 * 60 } } },
    .{ .name = "mcp_agent_idle_ttl_hours", .codec = .{ .int = .{ .min = 1, .max = 30 * 24 } } },
    .{ .name = "mcp_agent_max_per_host", .codec = .{ .int = .{ .min = 0, .max = 1000 } } },
    .{ .name = "mcp_agent_min_free_mb", .codec = .{ .int = .{ .min = 0, .max = 1024 * 1024 } } },
    .{ .name = "peer_mail_ttl_hours", .codec = .{ .int = .{ .min = 0, .max = 30 * 24 } } },
    .{ .name = "peer_hub", .codec = .bool },
    .{ .name = "peer_hub_domain", .codec = .string },
    // File browser.
    .{ .name = "files_default_view", .codec = .{ .enum_ = .{} } },
    .{ .name = "files_show_hidden", .codec = .bool },
    .{ .name = "files_confirm_delete", .codec = .bool },
    .{ .name = "files_verify_copy", .codec = .bool },
    .{ .name = "files_remote_video", .codec = .{ .enum_ = .{} } },
    // Text editor.
    .{ .name = "editor_tab_width", .codec = .{ .int = .{ .min = 1, .max = 16 } } },
    .{ .name = "editor_insert_spaces", .codec = .bool },
    .{ .name = "editor_soft_wrap", .codec = .{ .enum_ = .{ .was_bool = .{ .yes = "always", .no = "never" } } } },
    .{ .name = "editor_path_bar", .codec = .bool },
    .{ .name = "editor_minimap", .codec = .{ .enum_ = .{} } },
    .{ .name = "editor_wrap_words", .codec = .bool },
    .{ .name = "editor_line_numbers", .codec = .bool },
    .{ .name = "editor_highlight_current_line", .codec = .bool },
    .{ .name = "editor_syntax", .codec = .bool },
    .{ .name = "editor_bracket_match", .codec = .bool },
    .{ .name = "editor_folding", .codec = .bool },
    .{ .name = "editor_fold_indent_fallback", .codec = .bool },
    .{ .name = "editor_crash_recovery", .codec = .bool },
    .{ .name = "editor_restore_session", .codec = .bool },
    .{ .name = "editor_lsp", .codec = .bool },
    .{ .name = "editor_lsp_diagnostics", .codec = .bool },
    .{ .name = "editor_lsp_debounce_ms", .codec = .{ .int = .{} } },
    .{ .name = "editor_lsp_inlay_hints", .codec = .bool },
    .{ .name = "editor_lsp_semantic_tokens", .codec = .bool },
    .{ .name = "editor_lsp_signature_help", .codec = .bool },
    .{ .name = "editor_lsp_hover_delay_ms", .codec = .{ .int = .{} } },
    .{ .name = "editor_theme", .codec = .string },
    .{ .name = "editor_project_markers", .codec = .string },
    .{ .name = "editor_git_gutter", .codec = .bool },
    .{ .name = "editor_outline", .codec = .bool },
    .{ .name = "editor_project_search_max_files", .codec = .{ .int = .{} } },
    .{ .name = "editor_auto_indent", .codec = .bool },
    .{ .name = "editor_auto_close_pairs", .codec = .bool },
    .{ .name = "editor_smart_backspace", .codec = .bool },
    .{ .name = "editor_continue_lists", .codec = .bool },
    .{ .name = "editor_spell_check", .codec = .bool },
    .{ .name = "editor_spell_languages", .codec = .string },
    // Window.
    .{ .name = "tab_position", .codec = .{ .enum_ = .{} } },
    .{ .name = "close_button_on_tab", .codec = .bool },
    .{ .name = "always_on_top", .codec = .bool },
    .{ .name = "new_tab_after_current", .codec = .bool },
    .{ .name = "new_tab_split", .codec = .bool },
    .{ .name = "confirm_close", .codec = .{ .enum_ = .{} } },
    // Mouse + hints.
    .{ .name = "mouse_autohide", .codec = .bool },
    .{ .name = "copy_on_selection", .codec = .bool },
    .{ .name = "clear_select_on_copy", .codec = .bool },
    .{ .name = "disable_mouse_paste", .codec = .bool },
    .{ .name = "clipboard_read", .codec = .{ .bool_words = .{ .yes = "allow", .no = "deny" } } },
    .{ .name = "hint_editor", .codec = .string },
    .{ .name = "hint_alphabet", .codec = .string },
    .{ .name = "hint_multiple", .codec = .bool },
    .{ .name = "symbol_map.", .field = "symbol_maps", .codec = .symbol_maps },
    .{ .name = "hint.", .field = "hint_rules", .codec = .hint_rules },
    .{ .name = "mouse_middle_click", .codec = .{ .enum_ = .{} } },
    .{ .name = "mouse_right_click", .codec = .{ .enum_ = .{} } },
    .{ .name = "disable_mousewheel_zoom", .codec = .bool },
    .{ .name = "link_single_click", .codec = .bool },
    // Search, bold, URLs.
    .{ .name = "search_case_sensitive", .codec = .bool },
    .{ .name = "allow_bold", .codec = .bool },
    .{ .name = "bold_is_bright", .codec = .bool },
    .{ .name = "auto_url_detect", .codec = .bool },
    // Keybindings + shader params.
    .{ .name = "keybind.", .field = "keybinds", .codec = .keybinds },
    .{ .name = "editor_keybind.", .field = "editor_keybinds", .codec = .keybinds },
    .{ .name = "shader_param.", .field = "shader_params", .codec = .shader_params },
    // Background opacity, scrollbar, split separators.
    .{ .name = "background_opacity", .codec = .{ .float = .{ .min = 0, .max = 1 } } },
    .{ .name = "scrollbar", .codec = .{ .enum_ = .{} } },
    .{ .name = "scrollbar_width", .codec = .{ .float = .{ .min = 0, .max = 64 } } },
    .{ .name = "scrollbar_trough_color", .codec = .color_a },
    .{ .name = "scrollbar_thumb_color", .codec = .color_a },
    .{ .name = "scrollbar_thumb_active_color", .codec = .color_a },
    .{ .name = "pane_gap", .codec = .{ .float = .{ .min = 1, .max = 64 } } },
    .{ .name = "pane_gap_color", .codec = .color_a },
    // Quake mode.
    .{ .name = "quake_enabled", .codec = .bool },
    .{ .name = "quake_monitor", .codec = .string },
    .{ .name = "quake_edge", .codec = .{ .enum_ = .{} } },
    .{ .name = "quake_width_percent", .codec = .{ .float = .{ .min = 1, .max = 100 } } },
    .{ .name = "quake_height_percent", .codec = .{ .float = .{ .min = 1, .max = 100 } } },
    // Inactive pane dimming, contrast, blending.
    .{ .name = "inactive_darken", .codec = .{ .float = .{ .min = 0, .max = 1 } } },
    .{ .name = "inactive_desaturate", .codec = .{ .float = .{ .min = 0, .max = 1 } } },
    // Retired per-cell dim keys: use inactive_darken instead.
    .{ .name = "inactive_fg_dim", .codec = .retired },
    .{ .name = "inactive_bg_dim", .codec = .retired },
    .{ .name = "minimum_contrast", .codec = .{ .float = .{ .min = 1, .max = 21 } } },
    .{ .name = "text_blending", .codec = .{ .enum_ = .{} } },
    // Background layer.
    .{ .name = "background_image", .codec = .path },
    .{ .name = "background_image_opacity", .codec = .{ .float = .{ .min = 0, .max = 1 } } },
    .{ .name = "custom_shader_animation", .codec = .bool },
    .{ .name = "background_gradient_from", .codec = .color },
    .{ .name = "background_gradient_to", .codec = .color },
    .{ .name = "background_gradient_angle", .codec = .{ .float = .{ .precision = 1 } } },
    // Per-pane titlebar, titles, tab chrome, browser store.
    .{ .name = "show_titlebar", .codec = .bool },
    .{ .name = "tab_title_template", .codec = .template },
    .{ .name = "window_title_template", .codec = .template },
    .{ .name = "show_tab_bar", .codec = .bool },
    .{ .name = "show_tab_sidebar", .codec = .bool },
    .{ .name = "tab_sidebar_width", .codec = .{ .int = .{ .min = 120, .max = 800 } } },
    .{ .name = "web_store_socket", .codec = .path },
    .{ .name = "filter_list", .field = "filter_lists", .codec = .{ .string_list = .{ .check = checkFilterListUrl, .sample = "https://example.test/list.txt" } } },
    .{ .name = "filter_update_hours", .codec = .{ .int = .{} } },
    .{ .name = "tab_close_parent", .codec = .{ .enum_ = .{ .spelling = .hyphen } } },
    .{ .name = "tab_child_insert", .codec = .{ .enum_ = .{} } },
    .{ .name = "title_active_fg", .codec = .color },
    .{ .name = "title_active_bg", .codec = .color },
    .{ .name = "title_inactive_fg", .codec = .color },
    .{ .name = "title_inactive_bg", .codec = .color },
    // Shell exit, profile selection.
    .{ .name = "exit_action", .codec = .{ .enum_ = .{} } },
    .{ .name = "default_profile", .codec = .string },
};

/// The rows of one scope, in table order.
fn scopeRows(comptime scope: Scope) []const Key {
    return comptime blk: {
        var n: usize = 0;
        for (keys) |row| {
            if (row.scope == scope) n += 1;
        }
        var out: [n]Key = undefined;
        var i: usize = 0;
        for (keys) |row| {
            if (row.scope == scope) {
                out[i] = row;
                i += 1;
            }
        }
        const final = out;
        break :blk &final;
    };
}

/// The `light.<key>` / `dark.<key>` sub-keys: the profile rows whose
/// field `ColorSet` mirrors, so the variant vocabulary IS the flat one.
fn colorSetRows() []const Key {
    return comptime blk: {
        var n: usize = 0;
        for (keys) |row| {
            if (row.scope == .profile and row.codec.isScalar() and @hasField(ColorSet, row.fieldName())) n += 1;
        }
        var out: [n]Key = undefined;
        var i: usize = 0;
        for (keys) |row| {
            if (row.scope == .profile and row.codec.isScalar() and @hasField(ColorSet, row.fieldName())) {
                out[i] = row;
                i += 1;
            }
        }
        const final = out;
        break :blk &final;
    };
}

const profile_keys = scopeRows(.profile);
const app_keys = scopeRows(.app);
const color_set_keys = colorSetRows();

const app_defaults = Config{};
const profile_defaults = ProfileSettings{};

/// `Config` fields that are sections or bookkeeping rather than keys;
/// `parseInto`, `serialise` and `cloneInto` handle them by hand.
const config_non_keys = [_][]const u8{
    "settings",
    "arena",
    "disk",
    "save_failed",
    "profiles",
    "domains",
    "lsp_servers",
    "mcp",
    "mcp_profiles",
    "platform_sections",
};

fn StructOf(comptime scope: Scope) type {
    return switch (scope) {
        .app => Config,
        .profile => ProfileSettings,
    };
}

fn defaultsOf(comptime T: type) *const T {
    return switch (T) {
        Config => &app_defaults,
        ProfileSettings => &profile_defaults,
        else => @compileError("no config defaults for " ++ @typeName(T)),
    };
}

fn rowNamed(comptime name: []const u8) Key {
    for (keys) |row| {
        if (std.mem.eql(u8, row.name, name)) return row;
    }
    @compileError("config key table: no row named '" ++ name ++ "'");
}

/// Rows of `rows` that write `field` (aliases and retired keys write none).
fn rowsClaiming(comptime rows: []const Key, comptime field: []const u8) usize {
    var n: usize = 0;
    for (rows) |row| {
        if (row.codec == .alias or row.codec == .retired) continue;
        if (std.mem.eql(u8, row.fieldName(), field)) n += 1;
    }
    return n;
}

comptime {
    @setEvalBranchQuota(400_000);
    for (keys, 0..) |row, i| {
        for (keys[0..i]) |prev| {
            if (std.mem.eql(u8, prev.name, row.name))
                @compileError("config key table: '" ++ row.name ++ "' is listed twice");
        }
        switch (row.codec) {
            .alias => |canon| {
                const target = rowNamed(canon);
                if (target.scope != row.scope)
                    @compileError("config key table: alias '" ++ row.name ++ "' is not in the scope of '" ++ canon ++ "'");
                if (!target.codec.isScalar())
                    @compileError("config key table: alias '" ++ row.name ++ "' must name a scalar row");
            },
            .retired => {},
            else => {
                if (row.codec.isFamily() and row.name[row.name.len - 1] != '.')
                    @compileError("config key table: family prefix '" ++ row.name ++ "' must end in '.'");
                const S = StructOf(row.scope);
                if (!@hasField(S, row.fieldName()))
                    @compileError("config key table: '" ++ row.name ++ "' writes " ++ @typeName(S) ++ "." ++ row.fieldName() ++ ", which does not exist");
            },
        }
    }
    for (reflect.fields(ProfileSettings)) |f| {
        if (rowsClaiming(profile_keys, f.name) != 1)
            @compileError("ProfileSettings." ++ f.name ++ " needs exactly one profile-scope row in config.zig's key table");
    }
    for (reflect.fields(Config)) |f| {
        var section = false;
        for (config_non_keys) |n| {
            if (std.mem.eql(u8, n, f.name)) section = true;
        }
        if (section) continue;
        if (rowsClaiming(app_keys, f.name) != 1)
            @compileError("Config." ++ f.name ++ " needs exactly one app-scope row in config.zig's key table (or a config_non_keys entry)");
    }
    for (reflect.fields(ColorSet)) |f| {
        if (rowsClaiming(color_set_keys, f.name) != 1)
            @compileError("ColorSet." ++ f.name ++ " has no profile row of that name in config.zig's key table");
    }
}

// ── Table-driven parse / write / clone ───────────────────────────

/// The tag with `_` written as `-` (`block-gestureless`).
fn hyphenated(comptime name: []const u8) []const u8 {
    return comptime blk: {
        var buf: [name.len]u8 = undefined;
        for (name, 0..) |ch, i| buf[i] = if (ch == '_') '-' else ch;
        const final = buf;
        break :blk &final;
    };
}

/// Enum member for `text`, accepting `-` and `_` interchangeably.
fn parseEnum(comptime E: type, text: []const u8) ?E {
    inline for (reflect.fields(E)) |f| {
        if (std.mem.eql(u8, text, f.name) or std.mem.eql(u8, text, hyphenated(f.name))) return @field(E, f.name);
    }
    return null;
}

fn parseFiniteFloat(value: []const u8) !f32 {
    const f = try std.fmt.parseFloat(f32, value);
    if (!std.math.isFinite(f)) return error.OutOfRange;
    return f;
}

/// One value of a scalar codec as field type `T` (an optional parses as
/// its child).
fn parseScalar(comptime codec: Codec, comptime T: type, arena: std.mem.Allocator, value: []const u8) !T {
    const info = @typeInfo(T);
    if (info == .optional) return try parseScalar(codec, info.optional.child, arena, value);
    return switch (codec) {
        .bool => try parseBool(value),
        .bool_words => |words| if (std.mem.eql(u8, value, words.yes))
            true
        else if (std.mem.eql(u8, value, words.no))
            false
        else
            try parseBool(value),
        .int => |spec| blk: {
            const n = try std.fmt.parseInt(i64, value, 10);
            if (!spec.allows(n)) return error.OutOfRange;
            break :blk std.math.cast(T, n) orelse return error.OutOfRange;
        },
        .float => |spec| blk: {
            var f = try parseFiniteFloat(value);
            if (spec.min) |m| f = @max(f, m);
            if (spec.max) |m| f = @min(f, m);
            break :blk f;
        },
        .color, .color_a => try parseColor(value),
        .palette16 => try parsePalette16(value),
        .enum_ => |spec| parseEnum(T, spec.canonical(value)) orelse return error.BadEnumValue,
        .string => try arena.dupe(u8, value),
        .path => try expandTilde(arena, value),
        .validated => |spec| blk: {
            try spec.check(value);
            break :blk try arena.dupe(u8, value);
        },
        else => @compileError("codec " ++ @tagName(codec) ++ " is not a scalar"),
    };
}

/// Apply `key = value` through `rows`; false when no row claims the key.
fn applyRows(comptime rows: []const Key, target: anytype, arena: std.mem.Allocator, key: []const u8, value: []const u8) !bool {
    @setEvalBranchQuota(20_000);
    inline for (rows) |row| {
        if (comptime row.codec.isFamily()) {
            if (std.mem.startsWith(u8, key, row.name))
                return applyFamily(row, target, arena, key[row.name.len..], value);
        } else if (std.mem.eql(u8, key, row.name)) {
            try applyRow(row, target, arena, value);
            return true;
        }
    }
    return false;
}

fn applyRow(comptime row: Key, target: anytype, arena: std.mem.Allocator, value: []const u8) !void {
    const T = @TypeOf(target.*);
    switch (row.codec) {
        .retired => {},
        .alias => |canon| try applyRow(comptime rowNamed(canon), target, arena, value),
        .template => {
            const fallback = @field(defaultsOf(T), row.fieldName());
            @field(target, row.fieldName()) = try parseTitleTemplate(arena, row.name, value, fallback);
        },
        .string_list => |spec| {
            try spec.check(value);
            try @field(target, row.fieldName()).append(arena, try arena.dupe(u8, value));
        },
        else => @field(target, row.fieldName()) = try parseScalar(row.codec, @FieldType(T, row.fieldName()), arena, value),
    }
}

/// `rest` is the key with the family prefix stripped. False for a
/// `light.`/`dark.` sub-key nobody claims, which the caller reports as
/// unknown.
fn applyFamily(comptime row: Key, target: anytype, arena: std.mem.Allocator, rest: []const u8, value: []const u8) !bool {
    const slot = &@field(target, row.fieldName());
    switch (row.codec) {
        // `<prefix><action> = <accel>`: dup name+value into the config
        // arena and append; a later line for the same action replaces
        // the earlier one. Consumers translate to `[]Binding` at apply.
        .keybinds => {
            if (rest.len == 0) return error.BadKeybindName;
            const accel = try arena.dupe(u8, value);
            for (slot.items) |*entry| {
                if (std.mem.eql(u8, entry.name, rest)) {
                    entry.accel = accel;
                    return true;
                }
            }
            try slot.append(arena, .{ .name = try arena.dupe(u8, rest), .accel = accel });
        },
        // `hint.<name>.<field> = <value>`: the fields of one rule can
        // appear in any order and on any line; the rule is created by
        // whichever mentions it first, which is also the order rules
        // are scanned in.
        .hint_rules => {
            const dot = std.mem.lastIndexOfScalar(u8, rest, '.') orelse return error.BadHintRule;
            const name = rest[0..dot];
            const field = rest[dot + 1 ..];
            if (name.len == 0 or field.len == 0) return error.BadHintRule;
            const rule: *HintRule = blk: {
                for (slot.items) |*entry| {
                    if (std.mem.eql(u8, entry.name, name)) break :blk entry;
                }
                try slot.append(arena, .{ .name = try arena.dupe(u8, name) });
                break :blk &slot.items[slot.items.len - 1];
            };
            if (std.mem.eql(u8, field, "regex") or std.mem.eql(u8, field, "pattern")) {
                rule.pattern = try arena.dupe(u8, value);
            } else if (std.mem.eql(u8, field, "action")) {
                rule.action = parseEnum(HintAction, value) orelse return error.BadHintAction;
            } else if (std.mem.eql(u8, field, "command")) {
                rule.command = try arena.dupe(u8, value);
            } else {
                return error.BadHintRule;
            }
        },
        // `symbol_map.<name> = U+E0A0-U+E0A3 <family>`.
        .symbol_maps => {
            if (rest.len == 0) return error.BadSymbolMap;
            var entry = try parseSymbolMap(try arena.dupe(u8, rest), value);
            entry.family = try arena.dupe(u8, entry.family);
            for (slot.items) |*existing| {
                if (std.mem.eql(u8, existing.name, rest)) {
                    existing.* = entry;
                    return true;
                }
            }
            try slot.append(arena, entry);
        },
        // `shader_param.<name> = <float | #rrggbb>`.
        .shader_params => {
            if (rest.len == 0 or rest.len > 31) return error.BadShaderParam;
            var val: f32 = 0;
            var col: ?[3]f32 = null;
            if (value.len > 0 and value[0] == '#') {
                const rgba = try parseColor(value);
                col = .{ rgba[0], rgba[1], rgba[2] };
            } else {
                val = try parseFiniteFloat(value);
            }
            for (slot.items) |*entry| {
                if (std.mem.eql(u8, entry.name, rest)) {
                    entry.value = val;
                    entry.color = col;
                    return true;
                }
            }
            try slot.append(arena, .{ .name = try arena.dupe(u8, rest), .value = val, .color = col });
        },
        .color_set => {
            inline for (color_set_keys) |sub| {
                if (std.mem.eql(u8, rest, sub.name)) {
                    @field(slot, sub.fieldName()) = try parseScalar(sub.codec, @FieldType(ColorSet, sub.fieldName()), arena, value);
                    return true;
                }
            }
            return false;
        },
        else => unreachable,
    }
    return true;
}

fn eqValue(a: anytype, b: @TypeOf(a)) bool {
    return switch (@typeInfo(@TypeOf(a))) {
        .bool, .int, .float, .@"enum" => a == b,
        .pointer => std.mem.eql(u8, a, b),
        .array => std.meta.eql(a, b),
        else => @compileError("no equality for config value type " ++ @typeName(@TypeOf(a))),
    };
}

/// Whether `v` earns a line against `base`. Clearing an optional back
/// to null is not expressible in the file, so a null never writes.
fn differs(v: anytype, base: @TypeOf(v)) bool {
    if (@typeInfo(@TypeOf(v)) == .optional) {
        const cur = v orelse return false;
        const b = base orelse return true;
        return !eqValue(cur, b);
    }
    return !eqValue(v, base);
}

fn Present(comptime T: type) type {
    return if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T;
}

/// The value inside an optional the caller has checked, else the value.
fn present(v: anytype) Present(@TypeOf(v)) {
    return if (@typeInfo(@TypeOf(v)) == .optional) v.? else v;
}

fn writeRows(comptime rows: []const Key, cur: anytype, base: @TypeOf(cur), w: *std.Io.Writer) !void {
    @setEvalBranchQuota(20_000);
    inline for (rows) |row| try writeRow(row, cur, base, w);
}

fn writeRow(comptime row: Key, cur: anytype, base: @TypeOf(cur), w: *std.Io.Writer) !void {
    switch (row.codec) {
        .alias, .retired => {},
        .string_list => for (@field(cur, row.fieldName()).items) |item| {
            try w.print("{s} = {s}\n", .{ row.name, item });
        },
        .keybinds => for (@field(cur, row.fieldName()).items) |kb| {
            try w.print("{s}{s} = {s}\n", .{ row.name, kb.name, kb.accel });
        },
        .hint_rules => for (@field(cur, row.fieldName()).items) |hr| {
            if (hr.pattern.len > 0) try w.print("{s}{s}.regex = {s}\n", .{ row.name, hr.name, hr.pattern });
            try w.print("{s}{s}.action = {s}\n", .{ row.name, hr.name, @tagName(hr.action) });
            if (hr.command.len > 0) try w.print("{s}{s}.command = {s}\n", .{ row.name, hr.name, hr.command });
        },
        .symbol_maps => for (@field(cur, row.fieldName()).items) |sm| {
            // A map with no family routes nothing (the atlas skips it)
            // and would serialise as a trailing-space line the parser
            // then rejects on the next load. Skipping it keeps the file
            // reloadable; the Preferences dialog flags such an entry.
            if (sm.family.len == 0) continue;
            if (sm.lo == sm.hi) {
                try w.print("{s}{s} = U+{X} {s}\n", .{ row.name, sm.name, sm.lo, sm.family });
            } else {
                try w.print("{s}{s} = U+{X}-U+{X} {s}\n", .{ row.name, sm.name, sm.lo, sm.hi, sm.family });
            }
        },
        .shader_params => for (@field(cur, row.fieldName()).items) |sp| {
            if (sp.color) |col| {
                try w.print("{s}{s} = #{x:0>2}{x:0>2}{x:0>2}\n", .{ row.name, sp.name, shaderByte(col[0]), shaderByte(col[1]), shaderByte(col[2]) });
            } else {
                try w.print("{s}{s} = {d}\n", .{ row.name, sp.name, sp.value });
            }
        },
        .color_set => try writeColorSet(&@field(cur, row.fieldName()), &@field(base, row.fieldName()), row.name, w),
        else => {
            const v = @field(cur, row.fieldName());
            if (!differs(v, @field(base, row.fieldName()))) return;
            try writeScalar(row.codec, row.name, present(v), w);
        },
    }
}

/// Shader colour channels truncate rather than round: what every file
/// written so far carries.
fn shaderByte(v: f32) u8 {
    return @intFromFloat(std.math.clamp(v, 0.0, 1.0) * 255.0);
}

/// Emit the `<prefix><key>` lines of a light/dark variant whose value
/// differs from `base`'s same-prefix variant.
fn writeColorSet(set: *const ColorSet, base: *const ColorSet, prefix: []const u8, w: *std.Io.Writer) !void {
    var key_buf: [64]u8 = undefined;
    inline for (color_set_keys) |sub| {
        const v = @field(set, sub.fieldName());
        if (differs(v, @field(base, sub.fieldName()))) {
            const key = std.fmt.bufPrint(&key_buf, "{s}{s}", .{ prefix, sub.name }) catch unreachable;
            try writeScalar(sub.codec, key, present(v), w);
        }
    }
}

/// One `key = value` line in the codec's canonical spelling.
fn writeScalar(comptime codec: Codec, key: []const u8, v: anytype, w: *std.Io.Writer) !void {
    switch (codec) {
        .bool => try w.print("{s} = {s}\n", .{ key, if (v) "true" else "false" }),
        .bool_words => |words| try w.print("{s} = {s}\n", .{ key, if (v) words.yes else words.no }),
        .int => try w.print("{s} = {d}\n", .{ key, v }),
        .float => |spec| try w.print(comptime std.fmt.comptimePrint("{{s}} = {{d:.{d}}}\n", .{spec.precision}), .{ key, v }),
        .color => try writeColor(w, key, v),
        .color_a => try writeColorA(w, key, v),
        .palette16 => try writePalette16(w, key, v),
        .enum_ => |spec| switch (spec.spelling) {
            .tag => try w.print("{s} = {s}\n", .{ key, @tagName(v) }),
            .hyphen => switch (v) {
                inline else => |t| try w.print("{s} = {s}\n", .{ key, comptime hyphenated(@tagName(t)) }),
            },
        },
        .string, .path, .validated, .template => try w.print("{s} = {s}\n", .{ key, v }),
        else => @compileError("codec " ++ @tagName(codec) ++ " is not a scalar"),
    }
}

/// Re-point every heap-backed value of `rows` on `out` (a struct copy
/// of the source) at fresh copies in `arena`.
fn cloneRows(comptime rows: []const Key, out: anytype, arena: std.mem.Allocator) error{OutOfMemory}!void {
    @setEvalBranchQuota(20_000);
    inline for (rows) |row| try cloneRow(row, out, arena);
}

fn cloneRow(comptime row: Key, out: anytype, arena: std.mem.Allocator) error{OutOfMemory}!void {
    switch (row.codec) {
        .string, .path, .validated, .template => {
            const slot = &@field(out, row.fieldName());
            if (@typeInfo(@TypeOf(slot.*)) == .optional) {
                if (slot.*) |s| slot.* = try arena.dupe(u8, s);
            } else {
                slot.* = try arena.dupe(u8, slot.*);
            }
        },
        .string_list => {
            const slot = &@field(out, row.fieldName());
            var fresh: @TypeOf(slot.*) = .empty;
            try fresh.ensureTotalCapacity(arena, slot.items.len);
            for (slot.items) |s| fresh.appendAssumeCapacity(try arena.dupe(u8, s));
            slot.* = fresh;
        },
        .keybinds => {
            const slot = &@field(out, row.fieldName());
            var fresh: @TypeOf(slot.*) = .empty;
            try fresh.ensureTotalCapacity(arena, slot.items.len);
            for (slot.items) |kb| fresh.appendAssumeCapacity(.{
                .name = try arena.dupe(u8, kb.name),
                .accel = try arena.dupe(u8, kb.accel),
            });
            slot.* = fresh;
        },
        .hint_rules => {
            const slot = &@field(out, row.fieldName());
            var fresh: @TypeOf(slot.*) = .empty;
            try fresh.ensureTotalCapacity(arena, slot.items.len);
            for (slot.items) |hr| fresh.appendAssumeCapacity(.{
                .name = try arena.dupe(u8, hr.name),
                .pattern = try arena.dupe(u8, hr.pattern),
                .action = hr.action,
                .command = try arena.dupe(u8, hr.command),
            });
            slot.* = fresh;
        },
        .symbol_maps => {
            const slot = &@field(out, row.fieldName());
            var fresh: @TypeOf(slot.*) = .empty;
            try fresh.ensureTotalCapacity(arena, slot.items.len);
            for (slot.items) |sm| fresh.appendAssumeCapacity(.{
                .name = try arena.dupe(u8, sm.name),
                .lo = sm.lo,
                .hi = sm.hi,
                .family = try arena.dupe(u8, sm.family),
            });
            slot.* = fresh;
        },
        .shader_params => {
            const slot = &@field(out, row.fieldName());
            var fresh: @TypeOf(slot.*) = .empty;
            try fresh.ensureTotalCapacity(arena, slot.items.len);
            for (slot.items) |sp| fresh.appendAssumeCapacity(.{
                .name = try arena.dupe(u8, sp.name),
                .value = sp.value,
                .color = sp.color,
            });
            slot.* = fresh;
        },
        .color_set => {
            const slot = &@field(out, row.fieldName());
            slot.* = try slot.cloneInto(arena);
        },
        // Value types, aliases and retired keys own nothing.
        else => {},
    }
}

/// Apply one (key, value) line to a settings bundle — the shared
/// pane-level key set used both at top level (Default settings) and
/// inside [profile.<name>] sections. False when the key is not a
/// pane-level key (the caller decides whether that's an app-level key
/// or an unknown one).
fn applySettingsKv(s: *ProfileSettings, arena: std.mem.Allocator, key: []const u8, value: []const u8) !bool {
    return applyRows(profile_keys, s, arena, key, value);
}

fn applyKv(cfg: *Config, arena: std.mem.Allocator, key: []const u8, value: []const u8) !void {
    // Pane-level keys at top level edit the Default settings.
    if (try applySettingsKv(&cfg.settings, arena, key, value)) return;
    if (try applyRows(app_keys, cfg, arena, key, value)) return;
    // Unknown key. Reported (never fatal) by the caller, which also
    // gets to say WHERE — the same line may be a platform section's,
    // checked against a throwaway config.
    return error.UnknownKey;
}

/// Parse `#RRGGBB:#RRGGBB:…:#RRGGBB` (16 entries, colon-separated).
/// Matches Terminator's palette format.
fn parsePalette16(s: []const u8) ![16][3]u8 {
    var out: [16][3]u8 = undefined;
    var it = std.mem.splitScalar(u8, s, ':');
    var i: usize = 0;
    while (it.next()) |tok| : (i += 1) {
        if (i >= 16) return error.PaletteTooLong;
        const t = std.mem.trim(u8, tok, &std.ascii.whitespace);
        if (t.len != 7 or t[0] != '#') return error.BadPaletteEntry;
        out[i][0] = try std.fmt.parseInt(u8, t[1..3], 16);
        out[i][1] = try std.fmt.parseInt(u8, t[3..5], 16);
        out[i][2] = try std.fmt.parseInt(u8, t[5..7], 16);
    }
    if (i != 16) return error.PaletteTooShort;
    return out;
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, &std.ascii.whitespace);
}

fn stripComment(line: []const u8) []const u8 {
    // `#` is a comment only at the very start of the (whitespace-
    // stripped) line. This keeps `#abcdef` hex colors usable as
    // values. Inline trailing comments are not supported v1.
    const t = trim(line);
    if (t.len > 0 and t[0] == '#') return "";
    return line;
}

fn parseU16(s: []const u8) !u16 {
    return std.fmt.parseInt(u16, s, 10);
}

/// The one boolean vocabulary (true/1/yes/on, false/0/no/off, case
/// insensitive); `sketerm mcp` reads its env switches through it too.
pub fn parseBool(s: []const u8) !bool {
    if (std.ascii.eqlIgnoreCase(s, "true") or std.mem.eql(u8, s, "1") or std.ascii.eqlIgnoreCase(s, "yes") or std.ascii.eqlIgnoreCase(s, "on"))
        return true;
    if (std.ascii.eqlIgnoreCase(s, "false") or std.mem.eql(u8, s, "0") or std.ascii.eqlIgnoreCase(s, "no") or std.ascii.eqlIgnoreCase(s, "off"))
        return false;
    return error.BadBool;
}

/// Accepts `#RRGGBB`, `#RRGGBBAA`, or comma-separated `R,G,B[,A]`
/// in 0..255.
fn parseColor(s: []const u8) ![4]f32 {
    if (s.len > 0 and s[0] == '#') {
        const hex = s[1..];
        if (hex.len == 6 or hex.len == 8) {
            const r = try std.fmt.parseInt(u8, hex[0..2], 16);
            const g = try std.fmt.parseInt(u8, hex[2..4], 16);
            const b = try std.fmt.parseInt(u8, hex[4..6], 16);
            const a: u8 = if (hex.len == 8) try std.fmt.parseInt(u8, hex[6..8], 16) else 0xFF;
            return .{
                @as(f32, @floatFromInt(r)) / 255.0,
                @as(f32, @floatFromInt(g)) / 255.0,
                @as(f32, @floatFromInt(b)) / 255.0,
                @as(f32, @floatFromInt(a)) / 255.0,
            };
        }
        return error.BadColorHex;
    }
    // Comma-separated RGB(A) form.
    var parts: [4]u16 = .{ 0, 0, 0, 255 };
    var idx: usize = 0;
    var iter = std.mem.splitScalar(u8, s, ',');
    while (iter.next()) |raw| : (idx += 1) {
        if (idx >= 4) return error.BadColorRgb;
        const t = trim(raw);
        parts[idx] = try parseU16(t);
        if (parts[idx] > 255) return error.BadColorRgb;
    }
    if (idx < 3) return error.BadColorRgb;
    return .{
        @as(f32, @floatFromInt(parts[0])) / 255.0,
        @as(f32, @floatFromInt(parts[1])) / 255.0,
        @as(f32, @floatFromInt(parts[2])) / 255.0,
        @as(f32, @floatFromInt(parts[3])) / 255.0,
    };
}

// ---------------- tests ----------------

test "config: defaults when body is empty" {
    var cfg = try Config.loadFromBytes(std.testing.allocator, "");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(u16, 14), cfg.settings.font_size);
    try std.testing.expectEqual(@as(u32, 10000), cfg.settings.scrollback);
    try std.testing.expectEqualStrings("xterm-256color", cfg.settings.term_env);
}

test "config: parses key=value lines" {
    const body =
        \\# comment
        \\font_size = 16
        \\scrollback = 50000
        \\cursor_shape = bar
        \\cursor_blink = false
        \\
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(u16, 16), cfg.settings.font_size);
    try std.testing.expectEqual(@as(u32, 50000), cfg.settings.scrollback);
    try std.testing.expectEqual(CursorShape.bar, cfg.cursor_shape);
    try std.testing.expectEqual(false, cfg.cursor_blink);
}

test "config: scrollback accepts zero" {
    var cfg = try Config.loadFromBytes(std.testing.allocator, "scrollback = 0");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(u32, 0), cfg.settings.scrollback);
}

test "config: parses #RRGGBB and RGB triplets" {
    const body =
        \\default_fg = #abcdef
        \\default_bg = 16, 32, 48
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    try std.testing.expectApproxEqAbs(@as(f32, 0xab) / 255.0, cfg.settings.default_fg[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 16) / 255.0, cfg.settings.default_bg[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 48) / 255.0, cfg.settings.default_bg[2], 0.001);
}

test "config: bools accept multiple forms" {
    const body =
        \\bracketed_paste = on
        \\cursor_blink = no
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    try std.testing.expectEqual(true, cfg.bracketed_paste);
    try std.testing.expectEqual(false, cfg.cursor_blink);
}

test "config: stores font path" {
    const body = "font = /usr/share/fonts/Hack/Hack-Regular.ttf";
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    try std.testing.expectEqualStrings("/usr/share/fonts/Hack/Hack-Regular.ttf", cfg.settings.font_path.?);
}

test "config: line_pad_px parses int (positive and negative)" {
    const body =
        \\font_size = 12
        \\line_pad_px = -2
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(i16, -2), cfg.settings.line_pad_px);

    const body2 =
        \\line_spacing = 4
    ;
    var cfg2 = try Config.loadFromBytes(std.testing.allocator, body2);
    defer cfg2.deinit();
    try std.testing.expectEqual(@as(i16, 4), cfg2.settings.line_pad_px);
}

test "config: serialise omits defaults" {
    var cfg = Config{};
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    const out = w.buffered();
    // Empty config should serialise to just the header comment —
    // no key=value lines for default values.
    try std.testing.expect(std.mem.startsWith(u8, out, "# sketerm config"));
    try std.testing.expect(std.mem.indexOf(u8, out, "font_size") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "ligatures") == null);
}

test "config: light/dark variants parse and fall back to flat values" {
    const body =
        \\default_fg = #cccccc
        \\default_bg = #111111
        \\cursor_color = #ff0000
        \\scheme = tango
        \\light.default_fg = #202020
        \\light.default_bg = #fafafa
        \\light.scheme = solarized_light
        \\dark.default_bg = #000000
        \\dark.cursor_color_default = false
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    const s = &cfg.settings;

    // Flat values are untouched by the variants: they stay the base
    // AND the "auto_theme off" answer.
    try std.testing.expectApproxEqAbs(@as(f32, 0xcc) / 255.0, s.default_fg[0], 0.005);
    try std.testing.expectEqualStrings("tango", s.scheme);
    try std.testing.expect(std.meta.eql(s.*, s.forScheme(null)));

    // Light: fully specified fg/bg/scheme; cursor falls back to flat.
    const lt = s.forScheme(.light);
    try std.testing.expectApproxEqAbs(@as(f32, 0x20) / 255.0, lt.default_fg[0], 0.005);
    try std.testing.expectApproxEqAbs(@as(f32, 0xfa) / 255.0, lt.default_bg[0], 0.005);
    try std.testing.expectEqualStrings("solarized_light", lt.scheme);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), lt.cursor_color[0], 0.005);
    try std.testing.expectEqual(true, lt.cursor_color_default);

    // Dark: only bg + cursor_color_default set. fg falls through to
    // the flat #cccccc the file wrote (a written flat pair outranks
    // the built-in one), and scheme falls back to the flat one.
    const dk = s.forScheme(.dark);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), dk.default_bg[0], 0.005);
    try std.testing.expectApproxEqAbs(@as(f32, 0xcc) / 255.0, dk.default_fg[0], 0.005);
    try std.testing.expectEqualStrings("tango", dk.scheme);
    try std.testing.expectEqual(false, dk.cursor_color_default);
}

test "config: no variants keeps the pre-variant auto_theme behaviour" {
    // Colours left at the schema default: the built-in pair is exactly
    // what resolveColorsFor hardcoded before variants existed;
    // palette/scheme/cursor still come from the flat fields under both
    // halves.
    const body =
        \\scheme = tango
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    const s = &cfg.settings;
    inline for (.{ .{ ColorScheme.light, builtin_light }, .{ ColorScheme.dark, builtin_dark } }) |pair| {
        const eff = s.forScheme(pair[0]);
        try std.testing.expect(eqColor(eff.default_fg, pair[1].default_fg.?));
        try std.testing.expect(eqColor(eff.default_bg, pair[1].default_bg.?));
        try std.testing.expectEqualStrings("tango", eff.scheme);
        try std.testing.expectEqual(true, eff.cursor_color_default);
        try std.testing.expect(eff.palette == null);
    }
}

test "config: a profile's own flat default_bg outranks the auto_theme pair" {
    // The bug: `[profile.prod] default_bg = ...` rendered the built-in
    // dark/light background instead, so a profile could not mark its
    // panes at all while auto_theme (the default) was on.
    const body =
        \\dark.default_fg = #dddddd
        \\
        \\[profile.prod]
        \\default_bg = #400000
        \\
        \\[profile.paper]
        \\default_bg = #400000
        \\light.default_bg = #fffff0
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();

    const prod = cfg.profileSettings("prod");
    inline for (.{ ColorScheme.light, ColorScheme.dark }) |sc| {
        const eff = prod.forScheme(sc);
        // Its own bg wins over the built-in one under both halves...
        try std.testing.expectApproxEqAbs(@as(f32, 0x40) / 255.0, eff.default_bg[0], 0.005);
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), eff.default_bg[1], 0.005);
        // ...and the built-in pair steps aside for fg too, so light
        // mode never paints the built-in DARK text on the red bg.
        const want_fg: f32 = if (sc == .dark) @as(f32, 0xdd) / 255.0 else prod.default_fg[0];
        try std.testing.expectApproxEqAbs(want_fg, eff.default_fg[0], 0.005);
    }
    // An explicit variant key still outranks the flat colour.
    const paper = cfg.profileSettings("paper");
    try std.testing.expectApproxEqAbs(@as(f32, 0xff) / 255.0, paper.forScheme(.light).default_bg[0], 0.005);
    try std.testing.expectApproxEqAbs(@as(f32, 0x40) / 255.0, paper.forScheme(.dark).default_bg[0], 0.005);
    // auto_theme off renders the flat colour untouched.
    try std.testing.expectApproxEqAbs(@as(f32, 0x40) / 255.0, prod.forScheme(null).default_bg[0], 0.005);
    // The Default profile wrote no flat colour: built-in pair applies.
    try std.testing.expect(eqColor(cfg.settings.forScheme(.light).default_bg, builtin_light.default_bg.?));
}

test "config: light/dark variants round-trip through serialise + clone" {
    var cfg = Config{};
    cfg.settings.light = .{
        .default_fg = .{ 0.0, 0.0, 0.0, 1.0 },
        .default_bg = .{ 1.0, 1.0, 1.0, 1.0 },
        .scheme = "solarized_light",
    };
    cfg.settings.dark = .{
        .cursor_color = .{ 1.0, 0.0, 0.0, 1.0 },
        .cursor_color_default = false,
        .palette = .{
            .{ 0x07, 0x36, 0x42 }, .{ 0xdc, 0x32, 0x2f }, .{ 0x85, 0x99, 0x00 }, .{ 0xb5, 0x89, 0x00 },
            .{ 0x26, 0x8b, 0xd2 }, .{ 0xd3, 0x36, 0x82 }, .{ 0x2a, 0xa1, 0x98 }, .{ 0xee, 0xe8, 0xd5 },
            .{ 0x00, 0x2b, 0x36 }, .{ 0xcb, 0x4b, 0x16 }, .{ 0x58, 0x6e, 0x75 }, .{ 0x65, 0x7b, 0x83 },
            .{ 0x83, 0x94, 0x96 }, .{ 0x6c, 0x71, 0xc4 }, .{ 0x93, 0xa1, 0xa1 }, .{ 0xfd, 0xf6, 0xe3 },
        },
    };

    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "light.scheme = solarized_light") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "dark.cursor_color_default = false") != null);

    var parsed = try Config.loadFromBytes(std.testing.allocator, w.buffered());
    defer parsed.deinit();
    try std.testing.expectEqualStrings("solarized_light", parsed.settings.light.scheme.?);
    try std.testing.expect(parsed.settings.light.default_bg != null);
    try std.testing.expect(parsed.settings.light.cursor_color == null);
    try std.testing.expectEqual(false, parsed.settings.dark.cursor_color_default.?);
    try std.testing.expectEqual(@as(u8, 0xfd), parsed.settings.dark.palette.?[15][0]);
    try std.testing.expect(parsed.settings.dark.default_fg == null);

    // Clone into a fresh arena, then free the source: the variant
    // scheme string must be a copy, not a slice into the dead arena.
    var cloned = try parsed.clone(std.testing.allocator);
    defer cloned.deinit();
    parsed.deinit();
    try std.testing.expectEqualStrings("solarized_light", cloned.settings.light.scheme.?);
    try std.testing.expectEqual(@as(u8, 0xfd), cloned.settings.dark.palette.?[15][0]);
}

test "config: profile sections carry their own light/dark variants" {
    const body =
        \\dark.default_bg = #101010
        \\
        \\[profile.paper]
        \\light.default_bg = #fffff0
        \\dark.default_bg = #202020
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();

    // Default profile: only the top-level dark override.
    try std.testing.expect(cfg.settings.light.default_bg == null);
    try std.testing.expectApproxEqAbs(@as(f32, 0x10) / 255.0, cfg.settings.dark.default_bg.?[0], 0.005);

    // The named profile was seeded from Default, then overrode both.
    const paper = cfg.profileSettings("paper");
    try std.testing.expectApproxEqAbs(@as(f32, 0xff) / 255.0, paper.light.default_bg.?[0], 0.005);
    try std.testing.expectApproxEqAbs(@as(f32, 0x20) / 255.0, paper.dark.default_bg.?[0], 0.005);
    try std.testing.expectApproxEqAbs(@as(f32, 0x20) / 255.0, paper.forScheme(.dark).default_bg[0], 0.005);

    // A profile-only override serialises inside its section, and the
    // Default's dark bg it inherited unchanged does not repeat.
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    const sec = std.mem.indexOf(u8, w.buffered(), "[profile.paper]").?;
    try std.testing.expect(std.mem.indexOf(u8, w.buffered()[sec..], "light.default_bg") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered()[sec..], "dark.default_bg") != null);
}

test "config: variant colour rows show the effective value" {
    var s = ProfileSettings{};
    s.default_fg = .{ 0.5, 0.5, 0.5, 1.0 };
    s.cursor_color = .{ 1.0, 0.0, 0.0, 1.0 };
    s.light.default_bg = .{ 0.9, 0.8, 0.7, 1.0 };

    // auto_theme off: the row shows the flat base, unchanged.
    try std.testing.expect(eqColor(s.variantColor(null, .default_fg), s.default_fg));
    try std.testing.expect(eqColor(s.variantColor(null, .cursor_color), s.cursor_color));

    // Variant field set -> the variant wins.
    try std.testing.expect(eqColor(s.variantColor(.light, .default_bg), .{ 0.9, 0.8, 0.7, 1.0 }));
    // Unset, and the flat fg is one this profile wrote -> the flat
    // pair, never the built-in variant.
    try std.testing.expect(eqColor(s.variantColor(.light, .default_fg), s.default_fg));
    try std.testing.expect(eqColor(s.variantColor(.dark, .default_bg), s.default_bg));
    // Flat pair at the schema default -> covered by the built-in.
    var plain = ProfileSettings{};
    plain.light.default_bg = .{ 0.9, 0.8, 0.7, 1.0 };
    try std.testing.expect(eqColor(plain.variantColor(.light, .default_fg), builtin_light.default_fg.?));
    try std.testing.expect(eqColor(plain.variantColor(.dark, .default_bg), builtin_dark.default_bg.?));
    // Unset and not covered by the built-in -> the flat base.
    try std.testing.expect(eqColor(s.variantColor(.dark, .cursor_color), s.cursor_color));

    // Whatever a row shows is what forScheme renders.
    inline for (.{ ColorScheme.light, ColorScheme.dark }) |sc| {
        const eff = s.forScheme(sc);
        try std.testing.expect(eqColor(s.variantColor(sc, .default_fg), eff.default_fg));
        try std.testing.expect(eqColor(s.variantColor(sc, .default_bg), eff.default_bg));
        try std.testing.expect(eqColor(s.variantColor(sc, .cursor_color), eff.cursor_color));
    }

    // cursor_color_default / scheme / palette resolve the same way.
    s.cursor_color_default = false;
    s.scheme = "tango";
    s.dark.cursor_color_default = true;
    s.dark.scheme = "";
    try std.testing.expectEqual(false, s.variantCursorDefault(null));
    try std.testing.expectEqual(false, s.variantCursorDefault(.light));
    try std.testing.expectEqual(true, s.variantCursorDefault(.dark));
    try std.testing.expectEqualStrings("tango", s.variantSchemeName(.light));
    try std.testing.expectEqualStrings("", s.variantSchemeName(.dark));
    try std.testing.expect(s.variantPalette(.light) == null);
}

test "config: variant colour writes land in the variant, never the base" {
    var s = ProfileSettings{};
    const base_fg = s.default_fg;
    const base_bg = s.default_bg;

    s.setVariantColor(.dark, .default_bg, .{ 0.1, 0.2, 0.3, 1.0 });
    try std.testing.expect(eqColor(s.default_bg, base_bg));
    try std.testing.expect(eqColor(s.dark.default_bg.?, .{ 0.1, 0.2, 0.3, 1.0 }));
    try std.testing.expect(s.light.default_bg == null);

    s.setVariantCursorDefault(.light, false);
    try std.testing.expectEqual(true, s.cursor_color_default);
    try std.testing.expectEqual(false, s.light.cursor_color_default.?);

    // Null scheme (auto_theme off) writes the base and nothing else.
    s.setVariantColor(null, .default_fg, .{ 0.4, 0.4, 0.4, 1.0 });
    try std.testing.expect(eqColor(s.default_fg, .{ 0.4, 0.4, 0.4, 1.0 }));
    try std.testing.expect(!eqColor(s.default_fg, base_fg));
    try std.testing.expect(s.light.default_fg == null and s.dark.default_fg == null);

    // A palette write pins the layer's palette and cancels its scheme.
    s.scheme = "tango";
    var pal: [16][3]u8 = undefined;
    for (&pal, 0..) |*e, i| e.* = .{ @intCast(i), 0, 0 };
    s.setVariantPalette(.light, pal);
    try std.testing.expect(s.palette == null);
    try std.testing.expectEqualStrings("tango", s.scheme);
    try std.testing.expectEqualStrings("", s.light.scheme.?);
    try std.testing.expectEqual(@as(u8, 15), s.variantPalette(.light).?[15][0]);
    // The other half is untouched and still sees the flat scheme.
    try std.testing.expectEqualStrings("tango", s.variantSchemeName(.dark));

    // Picking a built-in scheme fills the whole layer.
    s.setVariantScheme(.dark, "solarized_dark", .{ 0.5, 0, 0, 1 }, .{ 0, 0.5, 0, 1 }, pal);
    try std.testing.expectEqualStrings("solarized_dark", s.variantSchemeName(.dark));
    try std.testing.expect(eqColor(s.variantColor(.dark, .default_fg), .{ 0.5, 0, 0, 1 }));
    try std.testing.expect(eqColor(s.default_fg, .{ 0.4, 0.4, 0.4, 1.0 }));
    try std.testing.expectEqualStrings("tango", s.scheme);
}

test "config: variants written by the prefs helpers survive a save/load round-trip" {
    var cfg = Config{};
    cfg.settings.setVariantColor(.light, .default_bg, .{ 1.0, 1.0, 1.0, 1.0 });
    cfg.settings.setVariantColor(.dark, .default_bg, .{ 0.0, 0.0, 0.0, 1.0 });
    cfg.settings.setVariantCursorDefault(.dark, false);
    cfg.settings.setVariantColor(.dark, .cursor_color, .{ 1.0, 0.0, 0.0, 1.0 });
    // The flat base the user configured must come back untouched.
    cfg.settings.default_bg = .{
        @as(f32, 0x11) / 255.0,
        @as(f32, 0x22) / 255.0,
        @as(f32, 0x33) / 255.0,
        1.0,
    };

    var buf: [8192]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);

    var parsed = try Config.loadFromBytes(std.testing.allocator, w.buffered());
    defer parsed.deinit();
    const s = &parsed.settings;
    try std.testing.expectApproxEqAbs(@as(f32, 0x11) / 255.0, s.default_bg[0], 0.005);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), s.variantColor(.light, .default_bg)[0], 0.005);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), s.variantColor(.dark, .default_bg)[0], 0.005);
    try std.testing.expectEqual(false, s.variantCursorDefault(.dark));
    try std.testing.expectEqual(true, s.variantCursorDefault(.light));
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), s.variantColor(.dark, .cursor_color)[0], 0.005);
}

test "config: new_tab_split parses and round-trips" {
    var parsed = try Config.loadFromBytes(std.testing.allocator, "new_tab_split = true\n");
    defer parsed.deinit();
    try std.testing.expectEqual(true, parsed.new_tab_split);
    try std.testing.expectEqual(false, (Config{}).new_tab_split);

    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try parsed.serialise(&w);
    var again = try Config.loadFromBytes(std.testing.allocator, w.buffered());
    defer again.deinit();
    try std.testing.expectEqual(true, again.new_tab_split);
}

test "config: palette + scheme + new keys round-trip" {
    var cfg = Config{};
    cfg.settings.scheme = "solarized_dark";
    cfg.settings.palette = .{
        .{ 0x07, 0x36, 0x42 }, .{ 0xdc, 0x32, 0x2f }, .{ 0x85, 0x99, 0x00 }, .{ 0xb5, 0x89, 0x00 },
        .{ 0x26, 0x8b, 0xd2 }, .{ 0xd3, 0x36, 0x82 }, .{ 0x2a, 0xa1, 0x98 }, .{ 0xee, 0xe8, 0xd5 },
        .{ 0x00, 0x2b, 0x36 }, .{ 0xcb, 0x4b, 0x16 }, .{ 0x58, 0x6e, 0x75 }, .{ 0x65, 0x7b, 0x83 },
        .{ 0x83, 0x94, 0x96 }, .{ 0x6c, 0x71, 0xc4 }, .{ 0x93, 0xa1, 0xa1 }, .{ 0xfd, 0xf6, 0xe3 },
    };
    cfg.scroll_on_output = true;
    cfg.track_tab_activity = false;
    cfg.smart_copy = false;
    cfg.settings.login_shell = true;
    cfg.settings.cursor_color_default = false;
    cfg.tab_position = .bottom;
    cfg.close_button_on_tab = false;
    cfg.exit_action = .hold;
    cfg.app_view = .tab;
    cfg.input_method = .multi;
    cfg.bell_visible = false;
    cfg.bell_urgent = false;
    cfg.word_chars = "abc";
    cfg.minimum_contrast = 3.5;

    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);

    var parsed = try Config.loadFromBytes(std.testing.allocator, w.buffered());
    defer parsed.deinit();

    try std.testing.expectEqualStrings("solarized_dark", parsed.settings.scheme);
    try std.testing.expect(parsed.settings.palette != null);
    try std.testing.expectEqual(@as(u8, 0xdc), parsed.settings.palette.?[1][0]);
    try std.testing.expectEqual(@as(u8, 0xfd), parsed.settings.palette.?[15][0]);
    try std.testing.expectEqual(true, parsed.scroll_on_output);
    try std.testing.expectEqual(false, parsed.track_tab_activity);
    try std.testing.expectEqual(false, parsed.smart_copy);
    try std.testing.expectEqual(true, parsed.settings.login_shell);
    try std.testing.expectEqual(false, parsed.settings.cursor_color_default);
    try std.testing.expectEqual(TabPosition.bottom, parsed.tab_position);
    try std.testing.expectEqual(false, parsed.close_button_on_tab);
    try std.testing.expectEqual(ExitAction.hold, parsed.exit_action);
    try std.testing.expectEqual(AppView.tab, parsed.app_view);
    try std.testing.expectEqual(InputMethod.multi, parsed.input_method);
    try std.testing.expectEqual(false, parsed.bell_visible);
    try std.testing.expectEqual(false, parsed.bell_urgent);
    try std.testing.expectEqualStrings("abc", parsed.word_chars);
    try std.testing.expectApproxEqAbs(@as(f32, 3.5), parsed.minimum_contrast, 1e-6);
}

test "config: loadFromPath refuses an unreadable file instead of returning defaults" {
    // The whole point of the separate entry point: a live reload that
    // raced an editor's rename must not silently reset every setting.
    try std.testing.expectError(
        error.NotReadable,
        Config.loadFromPath(std.testing.allocator, "/nonexistent/sketerm-test/config.conf"),
    );

    const c = @import("c.zig").c;
    var tmpl = "/tmp/sketerm-cfgpath-XXXXXX".*;
    const dir = c.mkdtemp(&tmpl) orelse return error.SkipZigTest;
    const base = std.mem.span(@as([*:0]u8, @ptrCast(dir)));
    var path_buf: [512:0]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/config.conf", .{base}, 0);
    // Defers unwind in reverse: the file must go before its directory.
    defer _ = c.rmdir(dir);
    defer _ = c.unlink(path.ptr);
    try std.testing.expectError(error.NotReadable, Config.loadFromPath(std.testing.allocator, base));
    {
        const fp = c.fopen(path.ptr, "wb") orelse return error.SkipZigTest;
        defer _ = c.fclose(fp);
        const body = "# hand written\nfont_size = 21\nconfig_auto_reload = false\n";
        _ = c.fwrite(body.ptr, 1, body.len, fp);
    }
    var cfg = try Config.loadFromPath(std.testing.allocator, path);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(u16, 21), cfg.settings.font_size);
    try std.testing.expectEqual(false, cfg.config_auto_reload);
}

test "config: config_auto_reload defaults on, round-trips and clones" {
    try std.testing.expectEqual(true, (Config{}).config_auto_reload);

    // Default value writes no line (the serialiser is minimal).
    {
        var cfg = Config{};
        var buf: [2048]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try cfg.serialise(&w);
        try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "config_auto_reload") == null);
    }

    var cfg = Config{};
    cfg.config_auto_reload = false;
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "config_auto_reload = false") != null);

    var parsed = try Config.loadFromBytes(std.testing.allocator, w.buffered());
    defer parsed.deinit();
    try std.testing.expectEqual(false, parsed.config_auto_reload);

    // The clone every apply path goes through must carry it.
    var cloned = try parsed.clone(std.testing.allocator);
    defer cloned.deinit();
    try std.testing.expectEqual(false, cloned.config_auto_reload);

    // The other spellings parseBool accepts.
    var off = try Config.loadFromBytes(std.testing.allocator, "config_auto_reload = off\n");
    defer off.deinit();
    try std.testing.expectEqual(false, off.config_auto_reload);
}

test "config: serialise round-trips through loadFromBytes" {
    // Set a few non-default values; serialise; re-parse; check.
    var cfg = Config{};
    cfg.settings.font_size = 18;
    cfg.cursor_shape = .underline;
    cfg.settings.scrollback = 50000;
    cfg.settings.padding = 8.0;
    cfg.bracketed_paste = false;
    cfg.modify_other_keys = 2;
    cfg.settings.line_pad_px = -1;
    cfg.settings.default_fg = .{ 1.0, 0.5, 0.0, 1.0 };
    cfg.settings.default_bg = .{ 0.0, 0.0, 0.0, 1.0 };
    cfg.settings.cursor_color = .{ 0.5, 1.0, 0.5, 1.0 };
    cfg.bell_audible = true;
    cfg.ligatures = false;
    cfg.graphics_offload = false;

    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    const out = w.buffered();

    var parsed = try Config.loadFromBytes(std.testing.allocator, out);
    defer parsed.deinit();

    try std.testing.expectEqual(@as(u16, 18), parsed.settings.font_size);
    try std.testing.expectEqual(CursorShape.underline, parsed.cursor_shape);
    try std.testing.expectEqual(@as(u32, 50000), parsed.settings.scrollback);
    try std.testing.expectEqual(@as(f32, 8.0), parsed.settings.padding);
    try std.testing.expectEqual(false, parsed.bracketed_paste);
    try std.testing.expectEqual(@as(u8, 2), parsed.modify_other_keys);
    try std.testing.expectEqual(@as(i16, -1), parsed.settings.line_pad_px);
    try std.testing.expectEqual(true, parsed.bell_audible);
    try std.testing.expectEqual(false, parsed.ligatures);
    try std.testing.expectEqual(false, parsed.graphics_offload);
    // Colors round-trip through #RRGGBB so they may lose the lowest
    // byte of float precision but the high bits should match.
    try std.testing.expect(@abs(parsed.settings.default_fg[0] - 1.0) < 0.01);
    try std.testing.expect(@abs(parsed.settings.default_fg[1] - 0.5) < 0.01);
    try std.testing.expect(@abs(parsed.settings.default_fg[2] - 0.0) < 0.01);
    try std.testing.expect(@abs(parsed.settings.cursor_color[1] - 1.0) < 0.01);
}

test "config: profile custom_shader parses and round-trips" {
    const src =
        "custom_shader = /tmp/global.glsl\n" ++
        "[profile.retro]\n" ++
        "scheme = monokai\n" ++
        "custom_shader = /tmp/crt.glsl\n";
    var cfg = try Config.loadFromBytes(std.testing.allocator, src);
    defer cfg.deinit();
    try std.testing.expectEqualStrings("/tmp/global.glsl", cfg.settings.custom_shader);
    try std.testing.expectEqual(@as(usize, 1), cfg.profiles.items.len);
    try std.testing.expectEqualStrings("/tmp/crt.glsl", cfg.profiles.items[0].settings.custom_shader);

    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    const out = w.buffered();
    var re = try Config.loadFromBytes(std.testing.allocator, out);
    defer re.deinit();
    try std.testing.expectEqualStrings("/tmp/crt.glsl", re.profiles.items[0].settings.custom_shader);

    // Clone keeps the profile shader (config-reload path).
    var cl = try cfg.clone(std.testing.allocator);
    defer cl.deinit();
    try std.testing.expectEqualStrings("/tmp/crt.glsl", cl.profiles.items[0].settings.custom_shader);
}

test "config: shader_param.<name> entries parse, dedupe, round-trip, clone" {
    const src =
        "shader_param.glow = 1.25\n" ++
        "shader_param.curvature = 0\n" ++
        "shader_param.glow = 0.8\n"; // later line wins
    var cfg = try Config.loadFromBytes(std.testing.allocator, src);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 2), cfg.shader_params.items.len);
    try std.testing.expectEqualStrings("glow", cfg.shader_params.items[0].name);
    try std.testing.expectEqual(@as(f32, 0.8), cfg.shader_params.items[0].value);
    try std.testing.expectEqual(@as(f32, 0.0), cfg.shader_params.items[1].value);

    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    var re = try Config.loadFromBytes(std.testing.allocator, w.buffered());
    defer re.deinit();
    try std.testing.expectEqual(@as(usize, 2), re.shader_params.items.len);
    try std.testing.expectEqual(@as(f32, 0.8), re.shader_params.items[0].value);

    var cl = try cfg.clone(std.testing.allocator);
    defer cl.deinit();
    try std.testing.expectEqualStrings("curvature", cl.shader_params.items[1].name);
}

test "config: title templates parse, round-trip and clone" {
    const src =
        "tab_title_template = {{ INDEX }}: {{ PROGRAM || TITLE }}\n" ++
        "window_title_template = {{ TITLE }} - {{ RELATIVE_PATH }}\n";
    var cfg = try Config.loadFromBytes(std.testing.allocator, src);
    defer cfg.deinit();
    try std.testing.expectEqualStrings("{{ INDEX }}: {{ PROGRAM || TITLE }}", cfg.tab_title_template);
    try std.testing.expectEqualStrings("{{ TITLE }} - {{ RELATIVE_PATH }}", cfg.window_title_template);

    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    var re = try Config.loadFromBytes(std.testing.allocator, w.buffered());
    defer re.deinit();
    try std.testing.expectEqualStrings(cfg.tab_title_template, re.tab_title_template);
    try std.testing.expectEqualStrings(cfg.window_title_template, re.window_title_template);

    var cl = try cfg.clone(std.testing.allocator);
    defer cl.deinit();
    try std.testing.expectEqualStrings(cfg.tab_title_template, cl.tab_title_template);
    try std.testing.expectEqualStrings(cfg.window_title_template, cl.window_title_template);
}

test "config: defaults keep the historical title behaviour and stay unserialised" {
    var cfg = try Config.loadFromBytes(std.testing.allocator, "");
    defer cfg.deinit();
    try std.testing.expectEqualStrings("{{ TITLE }}", cfg.tab_title_template);
    try std.testing.expectEqualStrings("", cfg.window_title_template);

    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "tab_title_template") == null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "window_title_template") == null);
}

test "config: a bad title template falls back to the default" {
    // Unknown placeholder and unterminated braces both warn and keep
    // the default rather than failing the whole config.
    var cfg = try Config.loadFromBytes(std.testing.allocator, "tab_title_template = {{ TITEL }}\n");
    defer cfg.deinit();
    try std.testing.expectEqualStrings("{{ TITLE }}", cfg.tab_title_template);

    var cfg2 = try Config.loadFromBytes(std.testing.allocator, "window_title_template = {{ TITLE\n");
    defer cfg2.deinit();
    try std.testing.expectEqualStrings("", cfg2.window_title_template);

    // A valid key on a later line still parses — one bad template
    // must not poison the rest of the file.
    var cfg3 = try Config.loadFromBytes(std.testing.allocator, "tab_title_template = {{ nope }}\nwindow_title_template = {{ SESSION }}\n");
    defer cfg3.deinit();
    try std.testing.expectEqualStrings("{{ TITLE }}", cfg3.tab_title_template);
    try std.testing.expectEqualStrings("{{ SESSION }}", cfg3.window_title_template);
}

test "config: shader_param color values (#rrggbb) round-trip" {
    const src = "shader_param.phosphor = #ffb333\n";
    var cfg = try Config.loadFromBytes(std.testing.allocator, src);
    defer cfg.deinit();
    const col = cfg.shader_params.items[0].color.?;
    try std.testing.expect(@abs(col[0] - 1.0) < 0.01);
    try std.testing.expect(@abs(col[1] - 0.7) < 0.01);
    try std.testing.expect(@abs(col[2] - 0.2) < 0.01);

    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "shader_param.phosphor = #ffb333") != null);
    var re = try Config.loadFromBytes(std.testing.allocator, w.buffered());
    defer re.deinit();
    try std.testing.expect(re.shader_params.items[0].color != null);
}

test "config: show_titlebar / show_tab_bar round-trip" {
    // Both bools default to non-default values to exercise the
    // serializer's "skip default" path for one and "emit non-default"
    // for the other in a single test.
    var cfg = Config{};
    cfg.show_titlebar = true; // default false → must be emitted
    cfg.show_tab_bar = false; // default true  → must be emitted
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    const out = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "show_titlebar = true") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "show_tab_bar = false") != null);

    var parsed = try Config.loadFromBytes(std.testing.allocator, out);
    defer parsed.deinit();
    try std.testing.expectEqual(true, parsed.show_titlebar);
    try std.testing.expectEqual(false, parsed.show_tab_bar);
}

test "config: tree-style tab keys round-trip" {
    var cfg = Config{};
    cfg.show_tab_sidebar = true; // default false → emitted
    cfg.tab_close_parent = .close_subtree; // default promote → emitted
    cfg.tab_child_insert = .first; // default last → emitted
    cfg.tab_sidebar_width = 310; // default 240 → emitted
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    const out = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "show_tab_sidebar = true") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "tab_close_parent = close-subtree") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "tab_child_insert = first") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "tab_sidebar_width = 310") != null);

    var parsed = try Config.loadFromBytes(std.testing.allocator, out);
    defer parsed.deinit();
    try std.testing.expectEqual(true, parsed.show_tab_sidebar);
    try std.testing.expectEqual(TabCloseParent.close_subtree, parsed.tab_close_parent);
    try std.testing.expectEqual(TabChildInsert.first, parsed.tab_child_insert);
    try std.testing.expectEqual(@as(u16, 310), parsed.tab_sidebar_width);

    // Defaults are not emitted.
    const def = Config{};
    var buf2: [8192]u8 = undefined;
    var w2 = std.Io.Writer.fixed(&buf2);
    try def.serialise(&w2);
    const out2 = w2.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out2, "show_tab_sidebar") == null);
    try std.testing.expect(std.mem.indexOf(u8, out2, "tab_close_parent") == null);
    try std.testing.expect(std.mem.indexOf(u8, out2, "tab_child_insert") == null);
    try std.testing.expect(std.mem.indexOf(u8, out2, "tab_sidebar_width") == null);
}

test "config: ~ expansion in path-valued keys" {
    // Use the test runner's actual HOME — avoids needing setenv.
    const home = @import("util/profile.zig").getenv("HOME") orelse return error.SkipZigTest;

    const body =
        \\font = ~/fonts/Hack.ttf
        \\shell = ~/bin/myshell
        \\
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    try std.testing.expect(cfg.settings.font_path != null);

    // Build expected string from the test runner's HOME.
    var expected_font_buf: [512]u8 = undefined;
    const expected_font = try std.fmt.bufPrint(&expected_font_buf, "{s}/fonts/Hack.ttf", .{home});
    try std.testing.expectEqualStrings(expected_font, cfg.settings.font_path.?);

    var expected_shell_buf: [512]u8 = undefined;
    const expected_shell = try std.fmt.bufPrint(&expected_shell_buf, "{s}/bin/myshell", .{home});
    try std.testing.expect(cfg.settings.shell != null);
    try std.testing.expectEqualStrings(expected_shell, cfg.settings.shell.?);
}

test "config: ~user (no slash after ~) is NOT expanded" {
    // Whether HOME is set or not, ~root should pass through verbatim
    // — we don't support shell-style other-user expansion.
    const body = "shell = ~root/bin/sh\n";
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    try std.testing.expect(cfg.settings.shell != null);
    try std.testing.expectEqualStrings("~root/bin/sh", cfg.settings.shell.?);
}

test "config: visibility defaults are NOT emitted (terse output)" {
    // Verify the serializer's "skip default" gates work — defaults
    // (show_titlebar=false, show_tab_bar=true) shouldn't appear in
    // the output, otherwise minimal user configs accumulate cruft.
    const cfg = Config{};
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    const out = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "show_titlebar") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "show_tab_bar") == null);
}

test "config: symbol maps and per-style font families round-trip" {
    const src =
        \\font_family = JetBrains Mono
        \\font_family_italic = Cascadia Code
        \\font_weight = 300
        \\font_weight_bold = 600
        \\symbol_map.powerline = U+E0A0-U+E0A3 Symbols Nerd Font
        \\symbol_map.one = 2603 DejaVu Sans
        \\
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, src);
    defer cfg.deinit();

    try std.testing.expectEqualStrings("Cascadia Code", cfg.settings.font_family_italic);
    // An unset style family stays empty rather than echoing the
    // regular one: empty means "derive it", which is not the same.
    try std.testing.expectEqualStrings("", cfg.settings.font_family_bold);
    try std.testing.expectEqual(@as(u16, 300), cfg.settings.font_weight);
    try std.testing.expectEqual(@as(u16, 600), cfg.settings.font_weight_bold);

    try std.testing.expectEqual(@as(usize, 2), cfg.symbol_maps.items.len);
    try std.testing.expectEqual(@as(u32, 0xE0A0), cfg.symbol_maps.items[0].lo);
    try std.testing.expectEqual(@as(u32, 0xE0A3), cfg.symbol_maps.items[0].hi);
    try std.testing.expectEqualStrings("Symbols Nerd Font", cfg.symbol_maps.items[0].family);
    // A bare codepoint is a one-element range, and the U+ is optional.
    try std.testing.expectEqual(@as(u32, 0x2603), cfg.symbol_maps.items[1].lo);
    try std.testing.expectEqual(@as(u32, 0x2603), cfg.symbol_maps.items[1].hi);

    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    const out = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "symbol_map.powerline = U+E0A0-U+E0A3 Symbols Nerd Font") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "font_weight = 300") != null);
    var re = try Config.loadFromBytes(std.testing.allocator, out);
    defer re.deinit();
    try std.testing.expectEqual(@as(usize, 2), re.symbol_maps.items.len);
    try std.testing.expectEqualStrings("Cascadia Code", re.settings.font_family_italic);
}

test "config: malformed symbol maps and weights are rejected" {
    try std.testing.expectError(error.BadSymbolMap, parseSymbolMap("x", "U+E0A0"));
    try std.testing.expectError(error.BadSymbolMap, parseSymbolMap("x", "U+E0A3-U+E0A0 Fam"));
    try std.testing.expectError(error.BadSymbolMap, parseSymbolMap("x", "notahex Fam"));
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.OutOfRange, validateTopLevelKv(alloc, "font_weight", "12"));
    try std.testing.expectError(error.OutOfRange, validateTopLevelKv(alloc, "font_weight", "1000"));
    try validateTopLevelKv(alloc, "font_weight", "350");
    // 0 is "the font's own default", so a profile can say so even when
    // the Default profile pins a weight.
    try validateTopLevelKv(alloc, "font_weight_bold", "0");
}

test "config: hint rules parse, keep file order and round-trip" {
    const src =
        \\hint_alphabet = qwerty
        \\hint_multiple = true
        \\hint.ticket.regex = [A-Z]+-[0-9]+
        \\hint.ticket.action = command
        \\hint.ticket.command = xdg-open https://tracker/{match}
        \\hint.ip.regex = [0-9]+\.[0-9]+\.[0-9]+\.[0-9]+
        \\hint.ip.action = paste
        \\
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, src);
    defer cfg.deinit();

    try std.testing.expectEqualStrings("qwerty", cfg.hint_alphabet);
    try std.testing.expect(cfg.hint_multiple);
    try std.testing.expectEqual(@as(usize, 2), cfg.hint_rules.items.len);
    // Order matters: rules are scanned in the order they appear.
    try std.testing.expectEqualStrings("ticket", cfg.hint_rules.items[0].name);
    try std.testing.expectEqual(HintAction.command, cfg.hint_rules.items[0].action);
    try std.testing.expectEqualStrings("xdg-open https://tracker/{match}", cfg.hint_rules.items[0].command);
    try std.testing.expectEqualStrings("ip", cfg.hint_rules.items[1].name);
    try std.testing.expectEqual(HintAction.paste, cfg.hint_rules.items[1].action);
    try std.testing.expectEqualStrings("[A-Z]+-[0-9]+", cfg.hint_rules.items[0].pattern);
}

test "config: files_default_view parses every browser view mode by name" {
    inline for (reflect.fields(FilesView)) |f| {
        var cfg = try Config.loadFromBytes(std.testing.allocator, "files_default_view = " ++ f.name ++ "\n");
        defer cfg.deinit();
        try std.testing.expectEqual(@field(FilesView, f.name), cfg.files_default_view);
    }
}

test "config: an unknown hint action leaves the rule on its safe default" {
    const src =
        \\hint.x.regex = foo
        \\hint.x.action = rm -rf
        \\
    ;
    // A bad line is warned about and skipped, like every other config
    // error — the rule must not end up doing something else instead.
    var cfg = try Config.loadFromBytes(std.testing.allocator, src);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 1), cfg.hint_rules.items.len);
    try std.testing.expectEqual(HintAction.copy, cfg.hint_rules.items[0].action);
    try std.testing.expectEqualStrings("foo", cfg.hint_rules.items[0].pattern);
}

test "config: keybind.<action> entries round-trip" {
    const body =
        \\keybind.new_tab = <Control><Shift>t
        \\keybind.split_h = <Control><Alt>d
        \\keybind.search_open =
        \\keybind.toggle_tab_sidebar = <Control><Shift><Alt>b
        \\keybind.tab_collapse = <Control><Shift><Alt>h
        \\keybind.tab_expand = <Control><Shift><Alt>e
        \\keybind.tab_tree_next = <Control><Alt>Page_Down
        \\keybind.tab_tree_prev = <Control><Alt>Page_Up
        \\
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 8), cfg.keybinds.items.len);
    try std.testing.expectEqualStrings("new_tab", cfg.keybinds.items[0].name);
    try std.testing.expectEqualStrings("<Control><Shift>t", cfg.keybinds.items[0].accel);
    try std.testing.expectEqualStrings("split_h", cfg.keybinds.items[1].name);
    try std.testing.expectEqualStrings("search_open", cfg.keybinds.items[2].name);
    try std.testing.expectEqualStrings("", cfg.keybinds.items[2].accel);
    try std.testing.expectEqualStrings("toggle_tab_sidebar", cfg.keybinds.items[3].name);
    try std.testing.expectEqualStrings("<Control><Shift><Alt>b", cfg.keybinds.items[3].accel);
    try std.testing.expectEqualStrings("tab_tree_prev", cfg.keybinds.items[7].name);
    try std.testing.expectEqualStrings("<Control><Alt>Page_Up", cfg.keybinds.items[7].accel);

    // Round-trip via serialise → re-parse.
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    const out = w.buffered();
    var parsed = try Config.loadFromBytes(std.testing.allocator, out);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 8), parsed.keybinds.items.len);
    try std.testing.expectEqualStrings("<Control><Alt>d", parsed.keybinds.items[1].accel);
    try std.testing.expectEqualStrings("<Control><Alt>Page_Down", parsed.keybinds.items[6].accel);
}

test "config: editor_keybind entries and typing toggles round-trip" {
    const body =
        \\editor_keybind.toggle_comment = <Control>k
        \\editor_keybind.sort_lines =
        \\editor_auto_indent = false
        \\editor_auto_close_pairs = false
        \\editor_smart_backspace = false
        \\editor_continue_lists = false
        \\editor_spell_check = true
        \\editor_spell_languages = en_US, nl
        \\
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 2), cfg.editor_keybinds.items.len);
    try std.testing.expectEqualStrings("toggle_comment", cfg.editor_keybinds.items[0].name);
    try std.testing.expectEqualStrings("<Control>k", cfg.editor_keybinds.items[0].accel);
    try std.testing.expectEqualStrings("", cfg.editor_keybinds.items[1].accel);
    try std.testing.expect(!cfg.editor_auto_indent);
    try std.testing.expect(!cfg.editor_auto_close_pairs);
    try std.testing.expect(!cfg.editor_smart_backspace);
    try std.testing.expect(!cfg.editor_continue_lists);
    // They live in their own list, not the terminal's.
    try std.testing.expectEqual(@as(usize, 0), cfg.keybinds.items.len);

    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    var parsed = try Config.loadFromBytes(std.testing.allocator, w.buffered());
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.editor_keybinds.items.len);
    try std.testing.expectEqualStrings("<Control>k", parsed.editor_keybinds.items[0].accel);
    try std.testing.expect(!parsed.editor_auto_indent);
    try std.testing.expect(parsed.editor_spell_check);
    try std.testing.expectEqualStrings("en_US, nl", parsed.editor_spell_languages);
}

test "config: later keybind for same action overrides earlier" {
    const body =
        \\keybind.new_tab = <Control><Shift>t
        \\keybind.new_tab = <Alt>n
        \\
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 1), cfg.keybinds.items.len);
    try std.testing.expectEqualStrings("<Alt>n", cfg.keybinds.items[0].accel);
}

test "config: [domain.name] sections parse, resolve, round-trip" {
    const body =
        \\mux_tor_socks_endpoint = 127.0.0.1:9150
        \\
        \\[domain.devbox]
        \\host = skerit@192.168.1.2
        \\transport = udp
        \\
        \\[domain.work]
        \\host = build.example.com
        \\peers = yes
        \\
        \\[domain.legacy]
        \\host = old.example.com
        \\transport = ssh
        \\
        \\[domain.onion]
        \\host = hidden-service.invalid
        \\transport = tor
        \\
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();

    try std.testing.expectEqual(@as(usize, 4), cfg.domains.items.len);
    try std.testing.expectEqualStrings("127.0.0.1:9150", cfg.mux_tor_socks_endpoint);
    try std.testing.expectEqualStrings("skerit@192.168.1.2", cfg.domains.items[0].host);
    try std.testing.expectEqual(.udp, cfg.domains.items[0].transport);
    try std.testing.expectEqual(.auto, cfg.domains.items[1].transport);
    try std.testing.expectEqual(.ssh, cfg.domains.items[2].transport);
    try std.testing.expectEqual(.tor, cfg.domains.items[3].transport);

    const spec = cfg.resolveDomain("devbox", std.testing.allocator).?;
    defer std.testing.allocator.free(spec);
    try std.testing.expectEqualStrings("udp:skerit@192.168.1.2", spec);
    const spec2 = cfg.resolveDomain("work", std.testing.allocator).?;
    defer std.testing.allocator.free(spec2);
    try std.testing.expectEqualStrings("build.example.com", spec2);
    const spec3 = cfg.resolveDomain("legacy", std.testing.allocator).?;
    defer std.testing.allocator.free(spec3);
    try std.testing.expectEqualStrings("ssh:old.example.com", spec3);
    const spec4 = cfg.resolveDomain("onion", std.testing.allocator).?;
    defer std.testing.allocator.free(spec4);
    try std.testing.expectEqualStrings("tor:hidden-service.invalid", spec4);
    try std.testing.expect(cfg.resolveDomain("nope", std.testing.allocator) == null);
    try std.testing.expectEqualStrings("devbox", cfg.domainForSpec("udp:skerit@192.168.1.2").?.name);
    try std.testing.expectEqualStrings("work", cfg.domainForSpec("build.example.com").?.name);
    try std.testing.expect(cfg.domainForSpec("skerit@192.168.1.2") == null);
    try std.testing.expect(cfg.domainForSpec("") == null);

    // Round-trip via serialise.
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    var cfg2 = try Config.loadFromBytes(std.testing.allocator, w.buffered());
    defer cfg2.deinit();
    try std.testing.expectEqual(@as(usize, 4), cfg2.domains.items.len);
    try std.testing.expectEqual(.udp, cfg2.domains.items[0].transport);
    try std.testing.expectEqual(.auto, cfg2.domains.items[1].transport);
    try std.testing.expectEqual(.ssh, cfg2.domains.items[2].transport);
    try std.testing.expectEqual(.tor, cfg2.domains.items[3].transport);
    try std.testing.expectEqualStrings("build.example.com", cfg2.domains.items[1].host);
    try std.testing.expectEqualStrings("127.0.0.1:9150", cfg2.mux_tor_socks_endpoint);
    try std.testing.expect(cfg.domains.items[1].peers);
    try std.testing.expect(!cfg.domains.items[0].peers);
    try std.testing.expect(cfg2.domains.items[1].peers);
    try std.testing.expect(!cfg2.domains.items[2].peers);
    var hub = try Config.loadFromBytes(std.testing.allocator, "peer_hub = true\n[domain.x]\nhost = h\npeers = maybe\n");
    defer hub.deinit();
    try std.testing.expect(hub.peer_hub);
    try std.testing.expect(!hub.domains.items[0].peers);

    // Call-in: the hub waits for an inbound domain (no host needed); the
    // member names its hub's section; both roles at once are refused.
    var in_hub = try Config.loadFromBytes(std.testing.allocator, "peer_hub = true\n[domain.aeor]\npeers = true\npeer_link = inbound\n[domain.box]\nhost = b\npeers = true\npeer_link = outbound\n");
    defer in_hub.deinit();
    try std.testing.expectEqual(.inbound, in_hub.domains.items[0].peer_link);
    try std.testing.expectEqual(.outbound, in_hub.domains.items[1].peer_link);
    try std.testing.expectEqual(@as(?*const Domain, null), try in_hub.peerHubDomain());
    var member = try Config.loadFromBytes(std.testing.allocator, "peer_hub_domain = archdev\n[domain.archdev]\nhost = archdev\n");
    defer member.deinit();
    try std.testing.expectEqualStrings("archdev", (try member.peerHubDomain()).?.host);
    var both = try Config.loadFromBytes(std.testing.allocator, "peer_hub = true\npeer_hub_domain = archdev\n[domain.archdev]\nhost = archdev\n");
    defer both.deinit();
    try std.testing.expectError(error.HubAndCallin, both.peerHubDomain());
    var missing = try Config.loadFromBytes(std.testing.allocator, "peer_hub_domain = nowhere\n");
    defer missing.deinit();
    try std.testing.expectError(error.NoSuchDomain, missing.peerHubDomain());
    var bad_link = try Config.loadFromBytes(std.testing.allocator, "[domain.x]\nhost = h\npeer_link = sideways\n");
    defer bad_link.deinit();
    try std.testing.expectEqual(.outbound, bad_link.domains.items[0].peer_link);

    // A pre-Tor binary ignores `transport = tor` but preserves this host
    // line when it serializes. The new parser must recover the forced route.
    var downgraded = try Config.loadFromBytes(std.testing.allocator, "[domain.onion]\nhost = -tor:hidden-service.invalid\n");
    defer downgraded.deinit();
    try std.testing.expectEqual(.tor, downgraded.domains.items[0].transport);
    try std.testing.expectEqualStrings("hidden-service.invalid", downgraded.domains.items[0].host);
}

test "config: a conflicting transport key cannot demote a tor: host" {
    // The key parser records a diagnostic and skips a rejected value, so
    // refusing the demotion leaves the forced route in place instead of
    // last-writer-wins turning `host = tor:h` into a direct UDP dial.
    var demote_udp = try Config.loadFromBytes(std.testing.allocator, "[domain.x]\nhost = tor:h\ntransport = udp\n");
    defer demote_udp.deinit();
    try std.testing.expectEqual(.tor, demote_udp.domains.items[0].transport);
    try std.testing.expectEqualStrings("h", demote_udp.domains.items[0].host);

    var demote_auto = try Config.loadFromBytes(std.testing.allocator, "[domain.x]\nhost = -tor:h\ntransport = auto\n");
    defer demote_auto.deinit();
    try std.testing.expectEqual(.tor, demote_auto.domains.items[0].transport);

    // The redundant-but-agreeing pair the serializer itself writes is fine.
    var ok = try Config.loadFromBytes(std.testing.allocator, "[domain.x]\nhost = -tor:h\ntransport = tor\n");
    defer ok.deinit();
    try std.testing.expectEqual(.tor, ok.domains.items[0].transport);
    try std.testing.expectEqualStrings("h", ok.domains.items[0].host);

    // A plain host still honours every transport key.
    var plain = try Config.loadFromBytes(std.testing.allocator, "[domain.x]\nhost = h\ntransport = udp\n");
    defer plain.deinit();
    try std.testing.expectEqual(.udp, plain.domains.items[0].transport);
}

test "config: Tor SOCKS endpoint rejects names and zero ports" {
    var named = try Config.loadFromBytes(std.testing.allocator, "mux_tor_socks_endpoint = localhost:9050\n");
    defer named.deinit();
    try std.testing.expectEqualStrings(socks5_client.DEFAULT_ENDPOINT, named.mux_tor_socks_endpoint);
    var zero = try Config.loadFromBytes(std.testing.allocator, "mux_tor_socks_endpoint = 127.0.0.1:0\n");
    defer zero.deinit();
    try std.testing.expectEqualStrings(socks5_client.DEFAULT_ENDPOINT, zero.mux_tor_socks_endpoint);
}

test "config: [mcp.name] sections parse and round-trip" {
    const body =
        \\[mcp.wayland]
        \\tools = app, files:ro
        \\
        \\[mcp.readonly]
        \\tools = -run_command
        \\
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();

    try std.testing.expectEqual(@as(usize, 2), cfg.mcp_profiles.items.len);
    try std.testing.expectEqualStrings("app, files:ro", cfg.mcpProfile("wayland").?.tools);
    try std.testing.expectEqualStrings("-run_command", cfg.mcpProfile("readonly").?.tools);
    try std.testing.expect(cfg.mcpProfile("nope") == null);
    // A different namespace from the pane profiles of the same name.
    try std.testing.expectEqual(@as(usize, 0), cfg.profiles.items.len);

    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    var cfg2 = try Config.loadFromBytes(std.testing.allocator, w.buffered());
    defer cfg2.deinit();
    try std.testing.expectEqual(@as(usize, 2), cfg2.mcp_profiles.items.len);
    try std.testing.expectEqualStrings("app, files:ro", cfg2.mcpProfile("wayland").?.tools);
    // No bare [mcp] section was given, so none is written back.
    try std.testing.expect(cfg2.mcp.isEmpty());
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "[mcp]\n") == null);
}

test "config: bare [mcp] defaults and web_gui parse and round-trip" {
    const body =
        \\[mcp]
        \\web_gui = true
        \\web_max_fps = 30
        \\web_idle_close_secs = 600
        \\web_fetch_max_tabs = 3
        \\web_webgl = hardware
        \\web_motion_default = replay
        \\web_motion_pack = my-mouse
        \\web_motion_idle_drift = true
        \\web_screen = 2560x1440
        \\web_url_shortener = https://sho.rt/rest/v3/short-urls/shorten?apiKey=K&format=txt&longUrl={url}
        \\web_url_shorten_min = 90
        \\
        \\[mcp.locked]
        \\tools = files:ro
        \\web_gui = off
        \\web_max_fps = 15
        \\web_webgl = off
        \\web_motion_default = direct
        \\web_motion_idle_drift = off
        \\web_idle_close_secs = 0
        \\web_screen = 1366x768
        \\
        \\[mcp.quiet]
        \\tools = app
        \\
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    try std.testing.expectEqual(true, cfg.mcp.web_gui.?);
    try std.testing.expectEqual(@as(u16, 30), cfg.mcp.web_max_fps.?);
    try std.testing.expectEqual(@as(u16, 15), cfg.mcpProfile("locked").?.web_max_fps.?);
    try std.testing.expect(cfg.mcpProfile("quiet").?.web_max_fps == null);
    try std.testing.expectEqual(.hardware, cfg.mcp.web_webgl.?);
    try std.testing.expectEqual(.off, cfg.mcpProfile("locked").?.web_webgl.?);
    try std.testing.expect(cfg.mcpProfile("quiet").?.web_webgl == null);
    try std.testing.expectEqualStrings("", cfg.mcp.tools);
    try std.testing.expectEqual(false, cfg.mcpProfile("locked").?.web_gui.?);
    // A section that does not mention the key leaves it unstated (null),
    // so the resolver can tell "not overridden" from "set to false".
    try std.testing.expect(cfg.mcpProfile("quiet").?.web_gui == null);

    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "[mcp]\nweb_gui = true\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "[mcp.locked]\ntools = files:ro\nweb_gui = false\n") != null);
    var cfg2 = try Config.loadFromBytes(std.testing.allocator, w.buffered());
    defer cfg2.deinit();
    try std.testing.expectEqual(true, cfg2.mcp.web_gui.?);
    try std.testing.expectEqual(@as(u16, 30), cfg2.mcp.web_max_fps.?);
    try std.testing.expectEqual(@as(u16, 15), cfg2.mcpProfile("locked").?.web_max_fps.?);
    try std.testing.expectEqual(@as(u32, 600), cfg2.mcp.web_idle_close_secs.?);
    try std.testing.expectEqual(@as(u32, 0), cfg2.mcpProfile("locked").?.web_idle_close_secs.?);
    try std.testing.expect(cfg2.mcpProfile("quiet").?.web_idle_close_secs == null);
    try std.testing.expectEqual(@as(u16, 3), cfg2.mcp.web_fetch_max_tabs.?);
    try std.testing.expectEqual(.replay, cfg2.mcp.web_motion_default.?);
    try std.testing.expectEqualStrings("my-mouse", cfg2.mcp.web_motion_pack);
    try std.testing.expectEqual(.direct, cfg2.mcpProfile("locked").?.web_motion_default.?);
    try std.testing.expect(cfg2.mcpProfile("quiet").?.web_motion_default == null);
    try std.testing.expectEqual(true, cfg2.mcp.web_motion_idle_drift.?);
    try std.testing.expectEqual(false, cfg2.mcpProfile("locked").?.web_motion_idle_drift.?);
    try std.testing.expectEqualStrings("https://sho.rt/rest/v3/short-urls/shorten?apiKey=K&format=txt&longUrl={url}", cfg2.mcp.web_url_shortener);
    try std.testing.expectEqual(@as(u16, 90), cfg2.mcp.web_url_shorten_min.?);
    try std.testing.expectEqualStrings("", cfg2.mcpProfile("locked").?.web_url_shortener);
    try std.testing.expect(cfg2.mcpProfile("quiet").?.web_motion_idle_drift == null);
    // The profile's screen overrides the bare one; a profile that does
    // not say leaves it unstated, so the bare value applies.
    try std.testing.expectEqual(@import("web/screengeom.zig").Size{ .w = 2560, .h = 1440 }, cfg2.mcp.web_screen.?);
    try std.testing.expectEqual(@import("web/screengeom.zig").Size{ .w = 1366, .h = 768 }, cfg2.mcpProfile("locked").?.web_screen.?);
    try std.testing.expect(cfg2.mcpProfile("quiet").?.web_screen == null);
    var scratch: McpProfile = .{ .name = "scratch" };
    try std.testing.expectError(error.BadValue, applyMcpKv(&scratch, std.testing.allocator, "web_motion_default", "sometimes"));
    try std.testing.expectError(error.BadValue, applyMcpKv(&scratch, std.testing.allocator, "web_motion_pack", "../x"));
    for ([_][]const u8{ "1920", "0x1080", "1920*1080", "wide" }) |bad|
        try std.testing.expectError(error.BadValue, applyMcpKv(&scratch, std.testing.allocator, "web_screen", bad));
    try std.testing.expect(cfg2.mcpProfile("locked").?.web_fetch_max_tabs == null);
    try std.testing.expectEqual(false, cfg2.mcpProfile("locked").?.web_gui.?);
    try std.testing.expect(cfg2.mcpProfile("quiet").?.web_gui == null);
}

test "config: [lsp.name] sections parse, seed from builtins and round-trip" {
    const body =
        \\editor_lsp_debounce_ms = 400
        \\
        \\[lsp.zls]
        \\args = --enable-debug-log
        \\settings = {"zls":{"enable_snippets":false}}
        \\
        \\[lsp.clangd]
        \\enabled = false
        \\
        \\[lsp.pylsp]
        \\command = pylsp
        \\languages = python
        \\root_files = pyproject.toml,setup.py
        \\
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(u16, 400), cfg.editor_lsp_debounce_ms);
    try std.testing.expectEqual(@as(usize, 3), cfg.lsp_servers.items.len);

    // Seeded from the built-in: the section only set `args`, but the
    // command and languages came along.
    const zls = cfg.lspServerFor("zig").?;
    try std.testing.expectEqualStrings("zls", zls.command);
    try std.testing.expectEqualStrings("--enable-debug-log", zls.args);
    try std.testing.expectEqualStrings("build.zig,build.zig.zon,.git", zls.root_files);

    // A disabled section must not fall through to the built-in.
    try std.testing.expect(cfg.lspServerFor("c") == null);
    // A wholly new server works with no built-in behind it.
    try std.testing.expectEqualStrings("pylsp", cfg.lspServerFor("python").?.command);
    // Untouched built-ins still resolve.
    try std.testing.expectEqualStrings("rust-analyzer", cfg.lspServerFor("rust").?.command);
    try std.testing.expect(cfg.lspServerFor("cobol") == null);

    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    var cfg2 = try Config.loadFromBytes(std.testing.allocator, w.buffered());
    defer cfg2.deinit();
    try std.testing.expectEqual(@as(u16, 400), cfg2.editor_lsp_debounce_ms);
    try std.testing.expectEqualStrings("--enable-debug-log", cfg2.lspServerFor("zig").?.args);
    try std.testing.expectEqualStrings("{\"zls\":{\"enable_snippets\":false}}", cfg2.lspServerFor("zig").?.settings);
    try std.testing.expect(cfg2.lspServerFor("c") == null);
    try std.testing.expectEqualStrings("pylsp", cfg2.lspServerFor("python").?.command);
}

test "config: editor_lsp = false disables every server" {
    var cfg = try Config.loadFromBytes(std.testing.allocator, "editor_lsp = false\n");
    defer cfg.deinit();
    try std.testing.expect(cfg.lspServerFor("zig") == null);
}

test "config: lspServerList merges user sections over builtins" {
    var cfg = try Config.loadFromBytes(std.testing.allocator, "[lsp.zls]\ncommand = /opt/zls\n");
    defer cfg.deinit();
    const list = try cfg.lspServerList(std.testing.allocator);
    defer std.testing.allocator.free(list);
    try std.testing.expectEqual(@as(usize, 3), list.len);
    try std.testing.expectEqualStrings("zls", list[0].name);
    try std.testing.expectEqualStrings("/opt/zls", list[0].command);
    try std.testing.expectEqualStrings("clangd", list[1].name);
}

test "config: lspServerCandidates keeps resolution order and skips disabled" {
    const body =
        \\[lsp.clangd]
        \\enabled = false
        \\
        \\[lsp.fallback-zls]
        \\command = /opt/other-zls
        \\languages = zig
        \\
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    // User section first, then the untouched built-in — the order the
    // daemon walks looking for an installed one.
    const zig_list = try cfg.lspServerCandidates("zig", std.testing.allocator);
    defer std.testing.allocator.free(zig_list);
    try std.testing.expectEqual(@as(usize, 2), zig_list.len);
    try std.testing.expectEqualStrings("/opt/other-zls", zig_list[0].command);
    try std.testing.expectEqualStrings("zls", zig_list[1].command);
    // The disabled clangd section suppresses its built-in wholesale.
    const c_list = try cfg.lspServerCandidates("c", std.testing.allocator);
    defer std.testing.allocator.free(c_list);
    try std.testing.expectEqual(@as(usize, 0), c_list.len);
    // Master switch off = no candidates at all.
    var off = try Config.loadFromBytes(std.testing.allocator, "editor_lsp = false\n");
    defer off.deinit();
    const none = try off.lspServerCandidates("zig", std.testing.allocator);
    defer std.testing.allocator.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "config: [profile.name] sections round-trip" {
    const body =
        \\font_size = 14
        \\scrollback = 20000
        \\default_profile = dev
        \\
        \\[profile.dev]
        \\shell = /usr/bin/fish
        \\scheme = solarized_dark
        \\font_size = 16
        \\
        \\[profile.prod]
        \\shell = /usr/bin/bash
        \\login_shell = true
        \\scrollback = 50000
        \\
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();

    try std.testing.expectEqual(@as(u16, 14), cfg.settings.font_size); // Default
    try std.testing.expectEqualStrings("dev", cfg.default_profile);
    try std.testing.expectEqual(@as(usize, 2), cfg.profiles.items.len);

    const dev = cfg.profiles.items[0];
    try std.testing.expectEqualStrings("dev", dev.name);
    try std.testing.expectEqualStrings("/usr/bin/fish", dev.settings.shell.?);
    try std.testing.expectEqualStrings("solarized_dark", dev.settings.scheme);
    try std.testing.expectEqual(@as(u16, 16), dev.settings.font_size);
    // Unset profile keys were seeded from the Default settings.
    try std.testing.expectEqual(@as(u32, 20000), dev.settings.scrollback);

    const prod = cfg.profiles.items[1];
    try std.testing.expectEqualStrings("prod", prod.name);
    try std.testing.expectEqualStrings("/usr/bin/bash", prod.settings.shell.?);
    try std.testing.expectEqual(true, prod.settings.login_shell);
    try std.testing.expectEqual(@as(u32, 50000), prod.settings.scrollback);
    try std.testing.expectEqual(@as(u16, 14), prod.settings.font_size); // seeded

    // Round-trip via serialise.
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    var parsed = try Config.loadFromBytes(std.testing.allocator, w.buffered());
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.profiles.items.len);
    try std.testing.expectEqualStrings("solarized_dark", parsed.profiles.items[0].settings.scheme);
    try std.testing.expectEqual(@as(u16, 16), parsed.profiles.items[0].settings.font_size);
    try std.testing.expectEqual(true, parsed.profiles.items[1].settings.login_shell);
    try std.testing.expectEqual(@as(u32, 20000), parsed.profiles.items[0].settings.scrollback);
}

test "config: [profile.default] section edits the Default settings" {
    const body =
        \\font_size = 15
        \\
        \\[profile.default]
        \\font_size = 18
        \\scheme = nord
        \\
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(u16, 18), cfg.settings.font_size);
    try std.testing.expectEqualStrings("nord", cfg.settings.scheme);
    // "default" never lands in the named-profile list.
    try std.testing.expectEqual(@as(usize, 0), cfg.profiles.items.len);
    // profileSettings resolves "", "default" and unknown names to it.
    try std.testing.expectEqual(@as(u16, 18), cfg.profileSettings("").font_size);
    try std.testing.expectEqual(@as(u16, 18), cfg.profileSettings("default").font_size);
    try std.testing.expectEqual(@as(u16, 18), cfg.profileSettings("nope").font_size);
}

test "config: gpu_apps parses and appWantsGpu matches name or exec basename" {
    var cfg = try Config.loadFromBytes(std.testing.allocator, "gpu_apps = Blender, mpv\n");
    defer cfg.deinit();
    try std.testing.expectEqualStrings("Blender, mpv", cfg.gpu_apps);
    // .desktop Name, case-insensitive.
    try std.testing.expect(cfg.appWantsGpu("blender", "/usr/bin/blender-launcher %f"));
    // Exec basename (with args and path stripped).
    try std.testing.expect(cfg.appWantsGpu("Media Player", "/usr/bin/mpv --player-operation-mode=pseudo-gui %U"));
    try std.testing.expect(!cfg.appWantsGpu("Files", "/usr/bin/nautilus %U"));
    // Args never match; empty list never matches.
    try std.testing.expect(!cfg.appWantsGpu("X", "foo mpv"));
    try std.testing.expect(!gpuAppsMatch("", "Blender", "blender"));
}

test "config: overlay scrollbar keys parse and round-trip" {
    const body =
        \\scrollbar = always
        \\scrollbar_width = 10
        \\scrollbar_trough_color = #10203040
        \\scrollbar_thumb_color = #405060
        \\scrollbar_thumb_active_color = #a0b0c0d0
        \\
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    try std.testing.expectEqual(ScrollbarMode.always, cfg.scrollbar);
    try std.testing.expectEqual(@as(f32, 10), cfg.scrollbar_width);
    try std.testing.expectApproxEqAbs(@as(f32, 0x40) / 255.0, cfg.scrollbar_trough_color[3], 0.001);
    // A 6-digit colour is opaque; the alpha-preserving serialiser
    // must not turn that into a translucent value on the way back.
    try std.testing.expectEqual(@as(f32, 1.0), cfg.scrollbar_thumb_color[3]);

    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    const out = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "scrollbar = always") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "scrollbar_trough_color = #10203040") != null);

    var again = try Config.loadFromBytes(std.testing.allocator, out);
    defer again.deinit();
    try std.testing.expectEqual(cfg.scrollbar, again.scrollbar);
    try std.testing.expectEqual(cfg.scrollbar_width, again.scrollbar_width);
    try std.testing.expectEqual(cfg.scrollbar_trough_color, again.scrollbar_trough_color);
    try std.testing.expectEqual(cfg.scrollbar_thumb_color, again.scrollbar_thumb_color);
    try std.testing.expectEqual(cfg.scrollbar_thumb_active_color, again.scrollbar_thumb_active_color);
}

test "config: scrollbar_width clamps and a bad mode is rejected" {
    var cfg = try Config.loadFromBytes(std.testing.allocator, "scrollbar_width = 999\n");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(f32, 64), cfg.scrollbar_width);
    // A bad value warns on the line and leaves the default standing,
    // like every other key — a typo must not cost the whole file.
    var bad = try Config.loadFromBytes(std.testing.allocator, "scrollbar = sometimes\n");
    defer bad.deinit();
    try std.testing.expectEqual(ScrollbarMode.auto, bad.scrollbar);
}

test "config: pane presentation keys round-trip, per profile" {
    const body =
        \\pane_border_width = 3
        \\pane_corner_radius = 8
        \\pane_gap = 8
        \\pane_gap_color = #112233
        \\
        \\[profile.prod]
        \\pane_border_color_active = #ff000080
        \\pane_border_color = #ff0000ff
        \\
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(f32, 3), cfg.settings.pane_border_width);
    try std.testing.expectEqual(@as(f32, 8), cfg.settings.pane_corner_radius);
    try std.testing.expectEqual(@as(f32, 8), cfg.pane_gap);
    // The profile section is seeded from Default, so it keeps the
    // width set above and overrides only the two colours.
    const prod = cfg.profileSettings("prod").*;
    try std.testing.expectEqual(@as(f32, 3), prod.pane_border_width);
    try std.testing.expectEqual(@as(f32, 1.0), prod.pane_border_color[0]);
    try std.testing.expectApproxEqAbs(@as(f32, 0x80) / 255.0, prod.pane_border_color_active[3], 0.001);
    // The Default profile keeps the schema default (invisible).
    try std.testing.expectEqual(@as(f32, 0), cfg.settings.pane_border_color[3]);

    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    const out = w.buffered();
    var again = try Config.loadFromBytes(std.testing.allocator, out);
    defer again.deinit();
    try std.testing.expectEqual(cfg.settings.pane_border_width, again.settings.pane_border_width);
    try std.testing.expectEqual(cfg.settings.pane_corner_radius, again.settings.pane_corner_radius);
    try std.testing.expectEqual(cfg.pane_gap, again.pane_gap);
    try std.testing.expectEqual(cfg.pane_gap_color, again.pane_gap_color);
    try std.testing.expectEqual(prod.pane_border_color, again.profileSettings("prod").pane_border_color);
    try std.testing.expectEqual(prod.pane_border_color_active, again.profileSettings("prod").pane_border_color_active);
}

test "config: quake keys parse, clamp and round-trip" {
    const body =
        \\quake_enabled = true
        \\quake_monitor = DP-1
        \\quake_edge = bottom
        \\quake_width_percent = 80
        \\quake_height_percent = 400
        \\
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    try std.testing.expect(cfg.quake_enabled);
    try std.testing.expectEqualStrings("DP-1", cfg.quake_monitor);
    try std.testing.expectEqual(QuakeEdge.bottom, cfg.quake_edge);
    try std.testing.expectEqual(@as(f32, 80), cfg.quake_width_percent);
    try std.testing.expectEqual(@as(f32, 100), cfg.quake_height_percent);

    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    const out = w.buffered();
    var again = try Config.loadFromBytes(std.testing.allocator, out);
    defer again.deinit();
    try std.testing.expectEqual(cfg.quake_enabled, again.quake_enabled);
    try std.testing.expectEqualStrings(cfg.quake_monitor, again.quake_monitor);
    try std.testing.expectEqual(cfg.quake_edge, again.quake_edge);
    try std.testing.expectEqual(cfg.quake_width_percent, again.quake_width_percent);
    try std.testing.expectEqual(cfg.quake_height_percent, again.quake_height_percent);

    // The string field is arena-backed: cloneInto must deep-copy it.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const clone = try cfg.cloneInto(arena.allocator());
    try std.testing.expectEqualStrings("DP-1", clone.quake_monitor);
    try std.testing.expect(clone.quake_monitor.ptr != cfg.quake_monitor.ptr);
}

test "config: the new defaults stay out of the serialised file" {
    var cfg = Config{};
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    const out = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "quake_") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "scrollbar") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "pane_gap") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "pane_border") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "pane_corner") == null);
}

// ── Preferences-side validation + list editing ─────────────────

test "config: entry names for the prefix-keyed families" {
    try checkEntryName("powerline");
    try checkEntryName("nerd-font_2");
    try checkEntryName("caf\xc3\xa9"); // non-ASCII is the user's business
    try std.testing.expectError(error.EmptyName, checkEntryName(""));
    try std.testing.expectError(error.NameBadChar, checkEntryName("two words"));
    try std.testing.expectError(error.NameBadChar, checkEntryName("a=b"));
    try std.testing.expectError(error.NameBadChar, checkEntryName("a.b"));
    try std.testing.expectError(error.NameBadChar, checkEntryName("[sec]"));
    try std.testing.expectError(error.NameBadChar, checkEntryName("a#b"));
    try std.testing.expectError(error.NameTooLong, checkEntryName(&@as([65:0]u8, @splat('x'))));
}

test "config: hint alphabet validation matches the hint-mode rule" {
    try checkHintAlphabet("asdf");
    try std.testing.expectError(error.AlphabetTooShort, checkHintAlphabet("a"));
    try std.testing.expectError(error.AlphabetTooLong, checkHintAlphabet(&@as([65:0]u8, @splat('x'))));
    try std.testing.expectError(error.AlphabetNotPrintable, checkHintAlphabet("a b"));
    try std.testing.expectError(error.AlphabetDuplicate, checkHintAlphabet("aba"));
    try std.testing.expectEqual(@as(?[]const u8, null), validHintAlphabet("a"));
    try std.testing.expect(validHintAlphabet("qwerty") != null);
    // Every error has a message; none is empty.
    for ([_]AlphabetError{
        error.AlphabetTooShort,
        error.AlphabetTooLong,
        error.AlphabetNotPrintable,
        error.AlphabetDuplicate,
    }) |e| try std.testing.expect(alphabetErrorText(e).len > 0);
    for ([_]NameError{
        error.EmptyName,
        error.NameTooLong,
        error.NameBadChar,
        error.DuplicateName,
    }) |e| try std.testing.expect(nameErrorText(e).len > 0);
}

test "config: codepoint ranges parse and format back" {
    const one = try parseCodepointRange("U+2603");
    try std.testing.expectEqual(@as(u32, 0x2603), one.lo);
    try std.testing.expectEqual(@as(u32, 0x2603), one.hi);
    const many = try parseCodepointRange("e0a0-U+E0A3");
    try std.testing.expectEqual(@as(u32, 0xE0A0), many.lo);
    try std.testing.expectEqual(@as(u32, 0xE0A3), many.hi);
    try std.testing.expectError(error.BadSymbolMap, parseCodepointRange("U+E0A3-U+E0A0"));
    try std.testing.expectError(error.BadSymbolMap, parseCodepointRange("zz"));
    try std.testing.expectError(error.BadSymbolMap, parseCodepointRange("U+110000"));

    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("U+2603", formatCodepointRange(&buf, 0x2603, 0x2603));
    try std.testing.expectEqualStrings("U+E0A0-U+E0A3", formatCodepointRange(&buf, 0xE0A0, 0xE0A3));
    // What the dialog shows is what parses back.
    const again = try parseCodepointRange(formatCodepointRange(&buf, 0xE0A0, 0xE0A3));
    try std.testing.expectEqual(@as(u32, 0xE0A0), again.lo);
    try std.testing.expectEqual(@as(u32, 0xE0A3), again.hi);
}

test "config: hint patterns are checked for compilability" {
    try std.testing.expect(hintPatternCompiles("[A-Z]+-[0-9]+"));
    try std.testing.expect(!hintPatternCompiles("[unterminated"));
    try std.testing.expect(!hintPatternCompiles("*bad"));
    // An empty pattern matches nothing; the rule is inert, not broken.
    try std.testing.expect(!hintPatternCompiles(""));
}

test "config: symbol maps add and remove, and round-trip through the file" {
    var cfg = try Config.loadFromBytes(std.testing.allocator, "symbol_map.powerline = U+E0A0-U+E0A3 Symbols Nerd Font\n");
    defer cfg.deinit();
    const arena = cfg.arena.?.allocator();

    try std.testing.expectError(error.DuplicateName, cfg.addSymbolMap(arena, "powerline", "U+1", "X"));
    try std.testing.expectError(error.NameBadChar, cfg.addSymbolMap(arena, "bad name", "U+1", "X"));
    try std.testing.expectError(error.BadSymbolMap, cfg.addSymbolMap(arena, "snow", "U+ZZ", "X"));
    try std.testing.expectEqual(@as(usize, 1), cfg.symbol_maps.items.len);

    _ = try cfg.addSymbolMap(arena, "snow", "U+2603", "DejaVu Sans");
    try std.testing.expectEqual(@as(usize, 2), cfg.symbol_maps.items.len);
    try std.testing.expect(cfg.findSymbolMap("snow") != null);

    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "symbol_map.snow = U+2603 DejaVu Sans") != null);

    var re = try Config.loadFromBytes(std.testing.allocator, w.buffered());
    defer re.deinit();
    try std.testing.expectEqual(@as(usize, 2), re.symbol_maps.items.len);
    try std.testing.expectEqualStrings("DejaVu Sans", re.findSymbolMap("snow").?.family);

    // Remove one, then the last — an empty list IS expressible (unlike
    // clearing `palette`), so both survive a save/load.
    try std.testing.expect(cfg.removeSymbolMap("snow"));
    try std.testing.expect(!cfg.removeSymbolMap("snow"));
    try std.testing.expect(cfg.removeSymbolMap("powerline"));
    try std.testing.expectEqual(@as(usize, 0), cfg.symbol_maps.items.len);

    var w2 = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w2);
    try std.testing.expect(std.mem.indexOf(u8, w2.buffered(), "symbol_map.") == null);
    var empty = try Config.loadFromBytes(std.testing.allocator, w2.buffered());
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.symbol_maps.items.len);
}

test "config: a symbol map with no family is not serialised" {
    var cfg = try Config.loadFromBytes(std.testing.allocator, "symbol_map.a = U+2603 DejaVu Sans\n");
    defer cfg.deinit();
    cfg.findSymbolMap("a").?.family = "";
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    // Written with an empty family it would be `= U+2603 `, which the
    // parser rejects on the next load.
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "symbol_map.a") == null);
    var re = try Config.loadFromBytes(std.testing.allocator, w.buffered());
    defer re.deinit();
    try std.testing.expectEqual(@as(usize, 0), re.symbol_maps.items.len);
}

test "config: hint rules add and remove, and round-trip through the file" {
    var cfg = try Config.loadFromBytes(std.testing.allocator,
        \\hint.ticket.regex = [A-Z]+-[0-9]+
        \\hint.ticket.action = command
        \\hint.ticket.command = xdg-open https://tracker/{match}
        \\
    );
    defer cfg.deinit();
    const arena = cfg.arena.?.allocator();

    try std.testing.expectError(error.DuplicateName, cfg.addHintRule(arena, "ticket"));
    try std.testing.expectError(error.NameBadChar, cfg.addHintRule(arena, "a.b"));

    const rule = try cfg.addHintRule(arena, "ip");
    // A fresh rule carries the parser's own defaults.
    try std.testing.expectEqual(HintAction.copy, rule.action);
    try std.testing.expectEqualStrings("", rule.pattern);
    rule.pattern = "[0-9]+\\.[0-9]+";
    rule.action = .paste;

    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    var re = try Config.loadFromBytes(std.testing.allocator, w.buffered());
    defer re.deinit();
    try std.testing.expectEqual(@as(usize, 2), re.hint_rules.items.len);
    try std.testing.expectEqual(HintAction.command, re.findHintRule("ticket").?.action);
    try std.testing.expectEqualStrings("xdg-open https://tracker/{match}", re.findHintRule("ticket").?.command);
    try std.testing.expectEqual(HintAction.paste, re.findHintRule("ip").?.action);
    try std.testing.expectEqualStrings("[0-9]+\\.[0-9]+", re.findHintRule("ip").?.pattern);

    // A rule with no pattern still round-trips: the action line names it.
    const inert = try cfg.addHintRule(arena, "inert");
    _ = inert;
    var w2 = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w2);
    var re2 = try Config.loadFromBytes(std.testing.allocator, w2.buffered());
    defer re2.deinit();
    try std.testing.expect(re2.findHintRule("inert") != null);

    // Removing the last rule is expressible too.
    try std.testing.expect(cfg.removeHintRule("inert"));
    try std.testing.expect(cfg.removeHintRule("ip"));
    try std.testing.expect(cfg.removeHintRule("ticket"));
    try std.testing.expect(!cfg.removeHintRule("ticket"));
    var w3 = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w3);
    try std.testing.expect(std.mem.indexOf(u8, w3.buffered(), "hint.") == null);
    var empty = try Config.loadFromBytes(std.testing.allocator, w3.buffered());
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.hint_rules.items.len);
}

test "config: the hint alphabet and multi-select round-trip" {
    var cfg = try Config.loadFromBytes(std.testing.allocator, "hint_alphabet = qwerty\nhint_multiple = true\n");
    defer cfg.deinit();
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    var re = try Config.loadFromBytes(std.testing.allocator, w.buffered());
    defer re.deinit();
    try std.testing.expectEqualStrings("qwerty", re.hint_alphabet);
    try std.testing.expect(re.hint_multiple);
    try std.testing.expect(validHintAlphabet(re.hint_alphabet) != null);
}

test "config: every font weight the dialog can select round-trips" {
    // The Preferences combo offers 0 (font default) and 100..900; a
    // weight already in the file that is not a multiple of 100 is
    // offered back unchanged. All of them must survive a save/load.
    for ([_]u16{ 0, 100, 350, 400, 900 }) |wt| {
        var cfg = Config{};
        cfg.settings.font_weight = wt;
        cfg.settings.font_weight_bold = wt;
        var buf: [4096]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try cfg.serialise(&w);
        if (wt == 0) try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "font_weight") == null);
        var re = try Config.loadFromBytes(std.testing.allocator, w.buffered());
        defer re.deinit();
        try std.testing.expectEqual(wt, re.settings.font_weight);
        try std.testing.expectEqual(wt, re.settings.font_weight_bold);
    }
}

test "config: the styled font families and box drawing round-trip" {
    var cfg = try Config.loadFromBytes(std.testing.allocator,
        \\font_family_bold = Iosevka Bold
        \\font_family_italic = Cascadia Italic
        \\font_family_bold_italic = Cascadia Bold Italic
        \\builtin_box_drawing = false
        \\
    );
    defer cfg.deinit();
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    var re = try Config.loadFromBytes(std.testing.allocator, w.buffered());
    defer re.deinit();
    try std.testing.expectEqualStrings("Iosevka Bold", re.settings.font_family_bold);
    try std.testing.expectEqualStrings("Cascadia Italic", re.settings.font_family_italic);
    try std.testing.expectEqualStrings("Cascadia Bold Italic", re.settings.font_family_bold_italic);
    try std.testing.expect(!re.settings.builtin_box_drawing);
}

// -- [platform.<name>] sections ------------------------------------
//
// Every test below asserts RELATIVE behaviour (this platform vs the
// other one) rather than "linux applies", so the same assertions hold
// on the macOS build.

const PlatformNames = struct { mine: []const u8, other: []const u8 };

fn platformNames() !PlatformNames {
    return switch (Platform.current orelse return error.SkipZigTest) {
        .linux => .{ .mine = "linux", .other = "macos" },
        .macos => .{ .mine = "macos", .other = "linux" },
    };
}

test "config: this platform's section applies, another platform's does not" {
    const p = try platformNames();
    var body_buf: [512]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf,
        \\font_size = 10
        \\scrollback = 100
        \\
        \\[platform.{s}]
        \\font_size = 20
        \\
        \\[platform.{s}]
        \\font_size = 30
        \\scrollback = 300
        \\
    , .{ p.mine, p.other });

    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    // Ours wins over the base; theirs never lands.
    try std.testing.expectEqual(@as(u16, 20), cfg.settings.font_size);
    try std.testing.expectEqual(@as(u32, 100), cfg.settings.scrollback);
    // Both sections are retained so a save cannot drop the other
    // machine's settings.
    try std.testing.expectEqual(@as(usize, 2), cfg.platform_sections.items.len);
    try std.testing.expectEqualStrings(p.mine, cfg.platform_sections.items[0].name);
    try std.testing.expectEqualStrings(p.other, cfg.platform_sections.items[1].name);
    try std.testing.expect(cfg.platformOverridesKey("font_size"));
    try std.testing.expect(!cfg.platformOverridesKey("scrollback"));
}

test "config: app-level keys work inside a platform section" {
    // A platform section is a conditional splice of the TOP LEVEL, not
    // of a profile - so app-level keys are legal in it, unlike inside
    // [profile.<name>].
    const p = try platformNames();
    var body_buf: [256]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf,
        \\[platform.{s}]
        \\cursor_shape = bar
        \\pane_gap = 8
        \\
    , .{p.mine});
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    try std.testing.expectEqual(CursorShape.bar, cfg.cursor_shape);
    try std.testing.expectEqual(@as(f32, 8), cfg.pane_gap);
}

test "config: keys of a non-matching platform are validated, not skipped" {
    // Directly: the check the parser runs for a section that is not
    // ours. An unknown key is error.UnknownKey, a bad value is the
    // value's own error - the same reports the top level gives.
    const alloc = std.testing.allocator;
    try validateTopLevelKv(alloc, "font_size", "20");
    try std.testing.expectError(error.UnknownKey, validateTopLevelKv(alloc, "font_sizee", "20"));
    try std.testing.expectError(error.BadEnumValue, validateTopLevelKv(alloc, "cursor_shape", "wedge"));
    try std.testing.expectError(error.UnknownKey, validateTopLevelKv(alloc, "host", "devbox"));

    // And through the parser: a broken line in the other platform's
    // section is reported (to stderr) yet changes nothing here, and
    // the section is still stored verbatim for the save path.
    const p = try platformNames();
    var body_buf: [256]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf,
        \\[platform.{s}]
        \\font_sizee = 20
        \\cursor_shape = wedge
        \\
    , .{p.other});
    var cfg = try Config.loadFromBytes(alloc, body);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(u16, 14), cfg.settings.font_size);
    try std.testing.expectEqual(CursorShape.block, cfg.cursor_shape);
    try std.testing.expectEqual(@as(usize, 2), cfg.platform_sections.items[0].lines.items.len);
}

test "config: platform sections and [profile.<name>] seeding are order-sensitive" {
    const p = try platformNames();
    var buf: [512]u8 = undefined;

    // Section BEFORE the profile: the profile is seeded from the
    // Default settings as parsed so far, which already carry the
    // platform value.
    const before = try std.fmt.bufPrint(&buf,
        \\font_size = 10
        \\
        \\[platform.{s}]
        \\font_size = 20
        \\
        \\[profile.dev]
        \\padding = 2
        \\
    , .{p.mine});
    {
        var cfg = try Config.loadFromBytes(std.testing.allocator, before);
        defer cfg.deinit();
        try std.testing.expectEqual(@as(u16, 20), cfg.profileSettings("dev").font_size);
    }

    // Section AFTER it: the profile was already seeded from 10, and
    // nothing re-seeds it. Same rule as a plain global key written
    // after a profile section.
    const after = try std.fmt.bufPrint(&buf,
        \\font_size = 10
        \\
        \\[profile.dev]
        \\padding = 2
        \\
        \\[platform.{s}]
        \\font_size = 20
        \\
    , .{p.mine});
    {
        var cfg = try Config.loadFromBytes(std.testing.allocator, after);
        defer cfg.deinit();
        try std.testing.expectEqual(@as(u16, 20), cfg.settings.font_size);
        try std.testing.expectEqual(@as(u16, 10), cfg.profileSettings("dev").font_size);
    }
}

test "config: prefix-keyed families inside a platform section" {
    const p = try platformNames();
    var body_buf: [512]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf,
        \\keybind.new_tab = <Control>t
        \\symbol_map.powerline = U+E0A0-U+E0A3 Base Font
        \\
        \\[platform.{s}]
        \\keybind.copy = <Super>c
        \\keybind.new_tab = <Super>t
        \\symbol_map.powerline = U+E0A0-U+E0A3 Mine Font
        \\
        \\[platform.{s}]
        \\keybind.copy = <Control><Shift>c
        \\symbol_map.powerline = U+E0A0-U+E0A3 Theirs Font
        \\
    , .{ p.mine, p.other });
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();

    // The list-accumulating family: a new action APPENDS, an action
    // already bound is REPLACED - exactly as at top level.
    try std.testing.expectEqual(@as(usize, 2), cfg.keybinds.items.len);
    try std.testing.expectEqualStrings("new_tab", cfg.keybinds.items[0].name);
    try std.testing.expectEqualStrings("<Super>t", cfg.keybinds.items[0].accel);
    try std.testing.expectEqualStrings("copy", cfg.keybinds.items[1].name);
    try std.testing.expectEqualStrings("<Super>c", cfg.keybinds.items[1].accel);

    // The assigning family: one entry, ours.
    try std.testing.expectEqual(@as(usize, 1), cfg.symbol_maps.items.len);
    try std.testing.expectEqualStrings("Mine Font", cfg.symbol_maps.items[0].family);
}

test "config: an unknown platform name warns, applies nothing, and is kept" {
    const body =
        \\font_size = 10
        \\
        \\[platform.plan9]
        \\font_size = 20
        \\
    ;
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(u16, 10), cfg.settings.font_size);
    try std.testing.expectEqual(@as(usize, 1), cfg.platform_sections.items.len);
    try std.testing.expectEqualStrings("plan9", cfg.platform_sections.items[0].name);
    try std.testing.expect(!cfg.platformOverridesKey("font_size"));
}

test "config: platform sections round-trip through serialise and clone" {
    const p = try platformNames();
    var body_buf: [512]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf,
        \\font_size = 10
        \\
        \\[platform.{s}]
        \\font_size = 20
        \\keybind.copy = <Super>c
        \\
        \\[platform.{s}]
        \\font_size = 30
        \\
        \\[profile.dev]
        \\padding = 2
        \\
    , .{ p.mine, p.other });
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();

    var out: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&out);
    try cfg.serialise(&w);
    const text = w.buffered();

    // Sections come out verbatim, and BEFORE the profile sections so
    // the seeding they feed survives the round-trip.
    var mine_hdr_buf: [32]u8 = undefined;
    const mine_hdr = try std.fmt.bufPrint(&mine_hdr_buf, "[platform.{s}]", .{p.mine});
    var other_hdr_buf: [32]u8 = undefined;
    const other_hdr = try std.fmt.bufPrint(&other_hdr_buf, "[platform.{s}]", .{p.other});
    const mine_at = std.mem.indexOf(u8, text, mine_hdr) orelse return error.TestUnexpectedResult;
    const other_at = std.mem.indexOf(u8, text, other_hdr) orelse return error.TestUnexpectedResult;
    const prof_at = std.mem.indexOf(u8, text, "[profile.dev]") orelse return error.TestUnexpectedResult;
    try std.testing.expect(mine_at < other_at);
    try std.testing.expect(other_at < prof_at);
    try std.testing.expect(std.mem.indexOf(u8, text, "font_size = 30") != null);

    var re = try Config.loadFromBytes(std.testing.allocator, text);
    defer re.deinit();
    try std.testing.expectEqual(@as(u16, 20), re.settings.font_size);
    try std.testing.expectEqual(@as(u16, 20), re.profileSettings("dev").font_size);
    try std.testing.expectEqual(@as(usize, 2), re.platform_sections.items.len);
    try std.testing.expectEqualStrings(p.other, re.platform_sections.items[1].name);
    try std.testing.expectEqualStrings("font_size", re.platform_sections.items[1].lines.items[0].key);
    try std.testing.expectEqualStrings("30", re.platform_sections.items[1].lines.items[0].value);
    try std.testing.expectEqual(@as(usize, 1), re.keybinds.items.len);

    // A second pass is byte-identical: the serialiser is a fixed point.
    var out2: [4096]u8 = undefined;
    var w2 = std.Io.Writer.fixed(&out2);
    try re.serialise(&w2);
    try std.testing.expectEqualStrings(text, w2.buffered());

    // clone deep-copies the sections rather than aliasing the arena.
    var cloned = try cfg.clone(std.testing.allocator);
    defer cloned.deinit();
    try std.testing.expectEqual(@as(usize, 2), cloned.platform_sections.items.len);
    try std.testing.expectEqualStrings("keybind.copy", cloned.platform_sections.items[0].lines.items[1].key);
    try std.testing.expectEqualStrings("<Super>c", cloned.platform_sections.items[0].lines.items[1].value);
}

test "config: the prefs save path keeps platform sections and flattens this platform's values" {
    const p = try platformNames();
    const c = @import("c.zig").c;
    var tmpl = "/tmp/sketerm-cfgplat-XXXXXX".*;
    const dir = c.mkdtemp(&tmpl) orelse return error.SkipZigTest;
    const base = std.mem.span(@as([*:0]u8, @ptrCast(dir)));
    var path_buf: [512:0]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/config.conf", .{base}, 0);
    // Defers unwind in reverse: the file must go before its directory.
    defer _ = c.rmdir(dir);
    defer _ = c.unlink(path.ptr);

    var body_buf: [512]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf,
        \\font_size = 10
        \\
        \\[platform.{s}]
        \\font_size = 20
        \\
        \\[platform.{s}]
        \\scrollback = 300
        \\
    , .{ p.mine, p.other });
    var cfg = try Config.loadFromBytes(std.testing.allocator, body);
    defer cfg.deinit();
    try cfg.save(std.testing.allocator, path);

    var re = try Config.loadFromPath(std.testing.allocator, path);
    defer re.deinit();
    // Both sections survived the write.
    try std.testing.expectEqual(@as(usize, 2), re.platform_sections.items.len);
    try std.testing.expectEqualStrings("scrollback", re.platform_sections.items[1].lines.items[0].key);
    // Behaviour on THIS platform is unchanged by the save.
    try std.testing.expectEqual(@as(u16, 20), re.settings.font_size);

    // The documented lossy part, pinned so a change to it is
    // deliberate: `font_size = 10` is gone from the top level - the
    // saved file carries the effective (platform) value there, so the
    // OTHER platform would now start from 20 rather than 10.
    var saved: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&saved);
    try cfg.serialise(&w);
    const text = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, text, "font_size = 10") == null);
    const hdr_at = std.mem.indexOf(u8, text, "[platform.") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, text[0..hdr_at], "font_size = 20") != null);
}

test "config: allocation failure cannot turn a section into global settings" {
    const Case = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var cfg = try Config.loadFromBytes(allocator,
                \\font_size = 12
                \\[profile.work]
                \\font_size = 24
                \\font_family = Work Mono
                \\[domain.remote]
                \\host = example.org
                \\[lsp.foo]
                \\command = foo
                \\[mcp.local]
                \\tools = all
                \\[platform.linux]
                \\word_chars = abc
            );
            defer cfg.deinit();
            try std.testing.expectEqual(@as(u16, 12), cfg.settings.font_size);
            try std.testing.expectEqual(@as(u16, 24), cfg.profileSettings("work").font_size);
        }
    };
    try std.testing.checkAllAllocationFailures(@import("util/testalloc.zig").no_resize, Case.run, .{});
}

test "config: stale Preferences preserve same-size external edits and retain local changes" {
    const t = std.testing;
    var td = @import("util/pathz.zig").TempDir.make("prefs-conflict") orelse return error.SkipZigTest;
    defer td.remove();
    const path = try std.fmt.allocPrint(t.allocator, "{s}/config.conf", .{td.path()});
    defer t.allocator.free(path);
    try atomicwrite.writeFile(path, "font_size = 12\n# original\n", 0o600);
    var window = try Config.loadFromPath(t.allocator, path);
    defer window.deinit();
    var dialog = try window.clone(t.allocator);
    defer dialog.deinit();
    const external = "font_size = 22\n# external\n";
    try atomicwrite.writeFile(path, external, 0o600);
    dialog.settings.font_size = 18;
    var applied = try dialog.clone(t.allocator);
    defer applied.deinit();
    const result = applied.save(t.allocator, path);
    const bytes = try readfile.cappedAlloc(t.allocator, path, MAX_FILE_BYTES);
    defer t.allocator.free(bytes);
    try t.expectEqualStrings(external, bytes);
    try t.expectError(error.ConfigChanged, result);
    try t.expectEqual(@as(u16, 18), applied.settings.font_size);
    try t.expectError(error.ConfigChanged, applied.save(t.allocator, path));

    var reloaded = try Config.loadFromPath(t.allocator, path);
    defer reloaded.deinit();
    reloaded.settings.font_size = 19;
    try reloaded.save(t.allocator, path);
    reloaded.settings.font_size = 20;
    try reloaded.save(t.allocator, path);
    try t.expectError(error.ConfigChanged, window.save(t.allocator, path));
    var saved = try Config.loadFromPath(t.allocator, path);
    defer saved.deinit();
    try t.expectEqual(@as(u16, 20), saved.settings.font_size);
}

test "config: first save distinguishes missing, newly created, removed and unreadable destinations" {
    const t = std.testing;
    const c = @import("c.zig").c;
    var td = @import("util/pathz.zig").TempDir.make("prefs-first") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}/config.conf", .{td.path()}, 0);
    var first = Config.loadWithOverride(t.allocator, path);
    defer first.deinit();
    var second = try first.clone(t.allocator);
    defer second.deinit();
    try first.save(t.allocator, path);
    second.settings.font_size = 19;
    try t.expectError(error.ConfigChanged, second.save(t.allocator, path));
    try t.expect(c.unlink(path.ptr) == 0);
    try t.expectError(error.ConfigChanged, first.save(t.allocator, path));
    try t.expect(c.mkdir(path.ptr, 0o700) == 0);
    try t.expectError(error.ConfigUnreadable, second.save(t.allocator, path));
    try t.expect(c.rmdir(path.ptr) == 0);
    try second.save(t.allocator, path);
}

test "config: a save writes through a symlinked config.conf and keeps the link" {
    const t = std.testing;
    const c = @import("c.zig").c;
    var td = @import("util/pathz.zig").TempDir.make("prefs-link") orelse return error.SkipZigTest;
    defer td.remove();
    var z: [2][128:0]u8 = undefined;
    const real = try std.fmt.bufPrintSentinel(&z[0], "{s}/dotfiles.conf", .{td.path()}, 0);
    const link = try std.fmt.bufPrintSentinel(&z[1], "{s}/config.conf", .{td.path()}, 0);
    try atomicwrite.writeFile(real, "font_size = 12\n", 0o600);
    try t.expect(c.symlink("dotfiles.conf", link.ptr) == 0);
    var cfg = try Config.loadFromPath(t.allocator, link);
    defer cfg.deinit();
    cfg.settings.font_size = 21;
    try cfg.save(t.allocator, link);
    var st: c.struct_stat = undefined;
    try t.expect(c.lstat(link.ptr, &st) == 0);
    try t.expect((st.st_mode & c.S_IFMT) == c.S_IFLNK);
    var saved = try Config.loadFromPath(t.allocator, real);
    defer saved.deinit();
    try t.expectEqual(@as(u16, 21), saved.settings.font_size);
}

test "config: fallback preferences cannot replace a file that failed to load" {
    const t = std.testing;
    const c = @import("c.zig").c;
    var tmpl = "/tmp/sketerm-config-fallback-XXXXXX".*;
    const dir = c.mkdtemp(&tmpl) orelse return error.SkipZigTest;
    defer _ = c.rmdir(dir);
    var buf: [512]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}/config.conf", .{std.mem.span(@as([*:0]u8, @ptrCast(dir)))}, 0);
    defer _ = c.unlink(path.ptr);

    var first = Config.loadWithOverride(t.allocator, path);
    defer first.deinit();
    first.settings.font_size = 23;
    try first.save(t.allocator, path);

    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 1 });
    var fallback = Config.loadWithOverride(failing.allocator(), path);
    defer fallback.deinit();
    try t.expect(failing.has_induced_failure);
    var prefs = try fallback.clone(t.allocator);
    defer prefs.deinit();
    prefs.settings.font_size = 15;
    const result = prefs.save(t.allocator, path);
    var disk = try Config.loadFromPath(t.allocator, path);
    defer disk.deinit();
    try t.expectEqual(@as(u16, 23), disk.settings.font_size);
    try t.expectError(error.ConfigNotLoaded, result);
}

test "config: save accepts the load limit and preserves the old file on rejection" {
    const t = std.testing;
    const c = @import("c.zig").c;
    var tmpl = "/tmp/sketerm-config-size-XXXXXX".*;
    const dir = c.mkdtemp(&tmpl) orelse return error.SkipZigTest;
    defer _ = c.rmdir(dir);
    const base = std.mem.span(@as([*:0]u8, @ptrCast(dir)));
    var path_buf: [512:0]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/config.conf", .{base}, 0);
    defer _ = c.unlink(path.ptr);

    var empty_value = Config{ .word_chars = "" };
    var overhead_buf: [256]u8 = undefined;
    var overhead_writer = std.Io.Writer.fixed(&overhead_buf);
    try empty_value.serialise(&overhead_writer);
    const overhead = overhead_writer.buffered().len;

    const targets = [_]usize{
        16 * 1024,
        16 * 1024 + 1,
        MAX_FILE_BYTES - 1,
        MAX_FILE_BYTES,
    };
    for (targets) |target| {
        const value = try t.allocator.alloc(u8, target - overhead);
        defer t.allocator.free(value);
        @memset(value, 'x');
        var cfg = Config{ .word_chars = value };
        try cfg.save(t.allocator, path);

        var st: c.struct_stat = undefined;
        try t.expect(c.stat(path.ptr, &st) == 0);
        try t.expectEqual(target, @as(usize, @intCast(st.st_size)));
        var loaded = try Config.loadFromPath(t.allocator, path);
        defer loaded.deinit();
        try t.expectEqual(value.len, loaded.word_chars.len);
        try t.expect(std.mem.allEqual(u8, loaded.word_chars, 'x'));
    }

    const too_large_value = try t.allocator.alloc(u8, MAX_FILE_BYTES + 1 - overhead);
    defer t.allocator.free(too_large_value);
    @memset(too_large_value, 'y');
    var too_large = Config{ .word_chars = too_large_value };
    try t.expectError(error.OutputTooLarge, too_large.save(t.allocator, path));

    var allocator_config: t.FailingAllocator.Config = .{};
    allocator_config.fail_index = 0;
    var failing = t.FailingAllocator.init(t.allocator, allocator_config);
    try t.expectError(error.OutOfMemory, too_large.save(failing.allocator(), path));
    try t.expect(failing.has_induced_failure);

    var preserved = try Config.loadFromPath(t.allocator, path);
    defer preserved.deinit();
    try t.expectEqual(MAX_FILE_BYTES - overhead, preserved.word_chars.len);
    try t.expect(std.mem.allEqual(u8, preserved.word_chars, 'x'));
}

test "config: web_search_engine parses, validates, round-trips and clones" {
    var cfg = try Config.loadFromBytes(
        std.testing.allocator,
        "web_search_engine = https://www.startpage.com/sp/search?query={q}\n",
    );
    defer cfg.deinit();
    try std.testing.expectEqualStrings(
        "https://www.startpage.com/sp/search?query={q}",
        cfg.web_search_engine,
    );

    var saved: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&saved);
    try cfg.serialise(&w);
    try std.testing.expect(std.mem.indexOf(
        u8,
        w.buffered(),
        "web_search_engine = https://www.startpage.com/sp/search?query={q}",
    ) != null);

    var cloned = try cfg.clone(std.testing.allocator);
    defer cloned.deinit();
    try std.testing.expectEqualStrings(cfg.web_search_engine, cloned.web_search_engine);

    // A template without {q}, or a non-http(s) one, is a bad line:
    // warned, skipped, default kept.
    var bad = try Config.loadFromBytes(
        std.testing.allocator,
        "web_search_engine = https://example.com/search\nweb_search_engine = javascript:alert({q})\n",
    );
    defer bad.deinit();
    try std.testing.expectEqualStrings(default_web_search_engine, bad.web_search_engine);

    // The default is never emitted.
    var dflt = try Config.loadFromBytes(std.testing.allocator, "");
    defer dflt.deinit();
    var w2 = std.Io.Writer.fixed(&saved);
    try dflt.serialise(&w2);
    try std.testing.expect(std.mem.indexOf(u8, w2.buffered(), "web_search_engine") == null);
}

test "config: filter subscriptions round-trip, repeat and clone" {
    // Defaults: no subscriptions at all, so nothing is ever fetched.
    try std.testing.expectEqual(@as(usize, 0), (Config{}).filter_lists.items.len);
    try std.testing.expectEqual(@as(u32, 24), (Config{}).filter_update_hours);

    const src =
        \\filter_list = https://easylist.to/easylist/easylist.txt
        \\filter_list = https://example.com/other/easylist.txt
        \\filter_update_hours = 6
        \\
    ;
    var parsed = try Config.loadFromBytes(std.testing.allocator, src);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.filter_lists.items.len);
    // Repeated keys keep FILE ORDER: a later list may whitelist what an
    // earlier one blocked, so the order is meaningful.
    try std.testing.expectEqualStrings(
        "https://easylist.to/easylist/easylist.txt",
        parsed.filter_lists.items[0],
    );
    try std.testing.expectEqualStrings(
        "https://example.com/other/easylist.txt",
        parsed.filter_lists.items[1],
    );
    try std.testing.expectEqual(@as(u32, 6), parsed.filter_update_hours);

    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try parsed.serialise(&w);
    var again = try Config.loadFromBytes(std.testing.allocator, w.buffered());
    defer again.deinit();
    try std.testing.expectEqual(@as(usize, 2), again.filter_lists.items.len);
    try std.testing.expectEqual(@as(u32, 6), again.filter_update_hours);

    // The clone every apply path goes through must carry both, with its
    // OWN copies: the old arena is freed under applyConfigChange.
    var cloned = try again.clone(std.testing.allocator);
    defer cloned.deinit();
    try std.testing.expectEqual(@as(usize, 2), cloned.filter_lists.items.len);
    try std.testing.expectEqualStrings(again.filter_lists.items[0], cloned.filter_lists.items[0]);
    try std.testing.expect(again.filter_lists.items[0].ptr != cloned.filter_lists.items[0].ptr);
    try std.testing.expectEqual(@as(u32, 6), cloned.filter_update_hours);

    // The default interval writes no line (the serialiser is minimal).
    var d = Config{};
    var b2: [512]u8 = undefined;
    var w2 = std.Io.Writer.fixed(&b2);
    try d.serialise(&w2);
    try std.testing.expect(std.mem.indexOf(u8, w2.buffered(), "filter_update_hours") == null);
    try std.testing.expect(std.mem.indexOf(u8, w2.buffered(), "filter_list") == null);

    var bad = try Config.loadFromBytes(std.testing.allocator, "filter_list = file:///tmp/local.txt\nfilter_list = https:///missing-host.txt\n");
    defer bad.deinit();
    try std.testing.expectEqual(@as(usize, 0), bad.filter_lists.items.len);
}

// -- Table-driven round trips ---------------------------------------
//
// These enumerate the key table, so a new row is covered without a
// test being written for it: a sample value per codec, serialised,
// parsed back and compared field by field.

const rt_palette: [16][3]u8 = .{
    .{ 0x07, 0x36, 0x42 }, .{ 0xdc, 0x32, 0x2f }, .{ 0x85, 0x99, 0x00 }, .{ 0xb5, 0x89, 0x00 },
    .{ 0x26, 0x8b, 0xd2 }, .{ 0xd3, 0x36, 0x82 }, .{ 0x2a, 0xa1, 0x98 }, .{ 0xee, 0xe8, 0xd5 },
    .{ 0x00, 0x2b, 0x36 }, .{ 0xcb, 0x4b, 0x16 }, .{ 0x58, 0x6e, 0x75 }, .{ 0x65, 0x7b, 0x83 },
    .{ 0x83, 0x94, 0x96 }, .{ 0x6c, 0x71, 0xc4 }, .{ 0x93, 0xa1, 0xa1 }, .{ 0xfd, 0xf6, 0xe3 },
};

/// A value of field type `T` that differs from `base` and survives
/// serialise + parse (colours land on a byte, floats on the written
/// precision, ints inside the row's range).
fn sampleFor(comptime row: Key, comptime T: type, base: T) T {
    if (@typeInfo(T) == .optional) return sampleChild(row, @typeInfo(T).optional.child, base);
    return sampleChild(row, T, base);
}

fn sampleChild(comptime row: Key, comptime C: type, base: ?C) C {
    switch (row.codec) {
        .bool, .bool_words => return !(base orelse false),
        .int => |spec| {
            const b: i64 = if (base) |x| @intCast(x) else 0;
            const candidates = [_]i64{ b + 1, b - 1, spec.min orelse 1, spec.max orelse 1 };
            for (candidates) |n| {
                if (n == b or !spec.allows(n)) continue;
                if (std.math.cast(C, n)) |v| return v;
            }
            unreachable;
        },
        .float => |spec| {
            const b: f32 = base orelse 0;
            const candidates = [_]f32{ b + 0.5, b - 0.5 };
            for (candidates) |f| {
                if (spec.min) |m| if (f < m) continue;
                if (spec.max) |m| if (f > m) continue;
                return f;
            }
            unreachable;
        },
        .color => return .{ 0x12.0 / 255.0, 0x34.0 / 255.0, 0x56.0 / 255.0, 1.0 },
        .color_a => return .{ 0x12.0 / 255.0, 0x34.0 / 255.0, 0x56.0 / 255.0, 0x78.0 / 255.0 },
        .palette16 => return rt_palette,
        .enum_ => {
            inline for (reflect.fields(C)) |f| {
                const v = @field(C, f.name);
                if (base == null or v != base.?) return v;
            }
            unreachable;
        },
        .string => return "rt-" ++ row.name,
        .path => return "/tmp/rt-" ++ row.name,
        .validated => |spec| return spec.sample,
        .template => return "{{ PROGRAM }}",
        else => @compileError("no sample for codec " ++ @tagName(row.codec)),
    }
}

/// Field-wise equality with the slack a text round trip has: floats to
/// their written precision, colour channels to one byte.
fn expectValue(expected: anytype, actual: @TypeOf(expected)) !void {
    const T = @TypeOf(expected);
    switch (@typeInfo(T)) {
        .optional => {
            if (expected == null) return std.testing.expect(actual == null);
            try std.testing.expect(actual != null);
            return expectValue(expected.?, actual.?);
        },
        .float => try std.testing.expectApproxEqAbs(expected, actual, 0.01),
        .array => |arr| if (arr.child == f32) {
            for (expected, actual) |e, a| try std.testing.expectApproxEqAbs(e, a, 0.005);
        } else {
            try std.testing.expect(std.meta.eql(expected, actual));
        },
        .pointer => try std.testing.expectEqualStrings(expected, actual),
        else => try std.testing.expectEqual(expected, actual),
    }
}

/// Every scalar row of `rows` set to its sample on `target`.
fn fillSamples(comptime rows: []const Key, target: anytype) void {
    @setEvalBranchQuota(20_000);
    const T = @TypeOf(target.*);
    inline for (rows) |row| {
        if (comptime row.codec.isScalar()) {
            const F = @FieldType(T, row.fieldName());
            @field(target, row.fieldName()) = sampleFor(row, F, @field(defaultsOf(T), row.fieldName()));
        }
    }
}

/// Every scalar row of `rows` on `actual` holds its sample.
fn expectSamples(comptime rows: []const Key, actual: anytype) !void {
    @setEvalBranchQuota(20_000);
    const T = @TypeOf(actual.*);
    inline for (rows) |row| {
        if (comptime row.codec.isScalar()) {
            const F = @FieldType(T, row.fieldName());
            const want = sampleFor(row, F, @field(defaultsOf(T), row.fieldName()));
            expectValue(want, @field(actual, row.fieldName())) catch |err| {
                std.debug.print("config key '{s}' did not round-trip\n", .{row.name});
                return err;
            };
        }
    }
}

/// Lines of `text` starting with `prefix`.
fn countLines(text: []const u8, prefix: []const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, prefix)) n += 1;
    }
    return n;
}

/// Lines of `text` equal to `line`.
fn countExactLines(text: []const u8, line: []const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (std.mem.eql(u8, l, line)) n += 1;
    }
    return n;
}

fn scopeHolder(comptime scope: Scope, cfg: *Config) *StructOf(scope) {
    return switch (scope) {
        .app => cfg,
        .profile => &cfg.settings,
    };
}

test "config: the default Config serialises to the header line alone" {
    var cfg = Config{};
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    try std.testing.expectEqualStrings("# sketerm config (auto-saved by Preferences dialog)\n", w.buffered());
}

test "config: nonfinite floating settings are refused before clamping or shader updates" {
    const t = std.testing;
    inline for (.{ "nan", "inf", "-inf", "1e999" }) |value| {
        try t.expectError(error.OutOfRange, parseScalar(.{ .float = .{} }, f32, t.allocator, value));
        try t.expectError(error.OutOfRange, parseScalar(.{ .float = .{ .min = 0, .max = 1 } }, f32, t.allocator, value));
    }
    var cfg = try Config.loadFromBytes(t.allocator,
        \\padding = 5
        \\padding = nan
        \\background_gradient_angle = 45
        \\background_gradient_angle = inf
        \\shader_param.gain = 2
        \\shader_param.gain = -inf
    );
    defer cfg.deinit();
    try t.expectEqual(@as(f32, 5), cfg.settings.padding);
    try t.expectEqual(@as(f32, 45), cfg.background_gradient_angle);
    try t.expectEqual(@as(f32, 2), cfg.shader_params.items[0].value);
}

test "config: every table key round-trips through serialise and parse" {
    var cfg = Config{};
    fillSamples(app_keys, &cfg);
    fillSamples(profile_keys, &cfg.settings);
    var lists = [_][]const u8{ "https://example.test/a.txt", "https://example.test/b.txt" };
    cfg.filter_lists = .initBuffer(&lists);
    cfg.filter_lists.items.len = lists.len;

    var buf: [MAX_FILE_BYTES]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    const text = w.buffered();

    // Every scalar key is written exactly once under its own name, the
    // list key once per entry, and an alias or retired name never.
    inline for (keys) |row| {
        const want: usize = switch (row.codec) {
            .alias, .retired => 0,
            .string_list => lists.len,
            else => if (row.codec.isFamily()) 0 else 1,
        };
        const got = countLines(text, row.name ++ " = ");
        if (got != want) {
            std.debug.print("config key '{s}' written {d} times, expected {d}\n", .{ row.name, got, want });
            return error.TestUnexpectedResult;
        }
    }

    var parsed = try Config.loadFromBytes(std.testing.allocator, text);
    defer parsed.deinit();
    try expectSamples(app_keys, &parsed);
    try expectSamples(profile_keys, &parsed.settings);
    try std.testing.expectEqual(lists.len, parsed.filter_lists.items.len);
    try std.testing.expectEqualStrings(lists[1], parsed.filter_lists.items[1]);

    // The serialiser is a fixed point of parse.
    var buf2: [MAX_FILE_BYTES]u8 = undefined;
    var w2 = std.Io.Writer.fixed(&buf2);
    try parsed.serialise(&w2);
    try std.testing.expectEqualStrings(text, w2.buffered());

    // The clone every reload goes through carries all of it, with its
    // own copies: the source arena is freed under applyConfigChange.
    var cloned = try parsed.clone(std.testing.allocator);
    defer cloned.deinit();
    parsed.deinit();
    try expectSamples(app_keys, &cloned);
    try expectSamples(profile_keys, &cloned.settings);
    try std.testing.expectEqualStrings(lists[0], cloned.filter_lists.items[0]);
}

test "config: every profile key round-trips inside a [profile.<name>] section" {
    var cfg = Config{};
    var profs = [_]Profile{.{ .name = "rt" }};
    fillSamples(profile_keys, &profs[0].settings);
    cfg.profiles = .initBuffer(&profs);
    cfg.profiles.items.len = profs.len;

    var buf: [MAX_FILE_BYTES]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    const text = w.buffered();
    const section = std.mem.indexOf(u8, text, "\n[profile.rt]\n") orelse return error.TestUnexpectedResult;

    // Every profile key lands inside the section and none at top level.
    inline for (profile_keys) |row| {
        if (comptime row.codec.isScalar()) {
            try std.testing.expectEqual(@as(usize, 0), countLines(text[0..section], row.name ++ " = "));
            try std.testing.expectEqual(@as(usize, 1), countLines(text[section..], row.name ++ " = "));
        }
    }

    var parsed = try Config.loadFromBytes(std.testing.allocator, text);
    defer parsed.deinit();
    try expectSamples(profile_keys, parsed.profileSettings("rt"));
    // The Default profile stayed at the schema defaults.
    inline for (profile_keys) |row| {
        if (comptime row.codec.isScalar()) {
            try expectValue(@field(profile_defaults, row.fieldName()), @field(parsed.settings, row.fieldName()));
        }
    }
}

test "config: every alias parses as its canonical key" {
    inline for (keys) |row| {
        switch (row.codec) {
            .alias => |canon| {
                const target = comptime rowNamed(canon);
                const S = StructOf(target.scope);
                const F = @FieldType(S, target.fieldName());
                const want = sampleFor(target, F, @field(defaultsOf(S), target.fieldName()));
                var line_buf: [1024]u8 = undefined;
                var lw = std.Io.Writer.fixed(&line_buf);
                try writeScalar(target.codec, row.name, present(want), &lw);
                var cfg = try Config.loadFromBytes(std.testing.allocator, lw.buffered());
                defer cfg.deinit();
                try expectValue(want, @field(scopeHolder(target.scope, &cfg), target.fieldName()));
            },
            else => {},
        }
    }
}

test "config: every retired key is accepted and ignored" {
    inline for (keys) |row| {
        if (row.codec == .retired) {
            var cfg = try Config.loadFromBytes(std.testing.allocator, row.name ++ " = 0.5\n");
            defer cfg.deinit();
            var buf: [4096]u8 = undefined;
            var w = std.Io.Writer.fixed(&buf);
            try cfg.serialise(&w);
            try std.testing.expectEqualStrings("# sketerm config (auto-saved by Preferences dialog)\n", w.buffered());
        }
    }
}

test "config: enum keys accept the hyphen and underscore spellings" {
    var cfg = try Config.loadFromBytes(std.testing.allocator,
        \\web_popup_policy = block_all
        \\tab_close_parent = close_subtree
        \\text_blending = linear-corrected
        \\mouse_middle_click = paste-clipboard
        \\
    );
    defer cfg.deinit();
    try std.testing.expectEqual(WebPopupPolicy.block_all, cfg.web_popup_policy);
    try std.testing.expectEqual(TabCloseParent.close_subtree, cfg.tab_close_parent);
    try std.testing.expectEqual(TextBlending.linear_corrected, cfg.text_blending);
    try std.testing.expectEqual(MouseAction.paste_clipboard, cfg.mouse_middle_click);
    // The written spelling is a per-key fact older builds already read.
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cfg.serialise(&w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "web_popup_policy = block-all\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "tab_close_parent = close-subtree\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "text_blending = linear_corrected\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "mouse_middle_click = paste_clipboard\n") != null);
}

test "config: every prefix family and list key round-trips" {
    var body_buf: [4096]u8 = undefined;
    inline for (keys) |row| {
        var bw = std.Io.Writer.fixed(&body_buf);
        // Exhaustive on purpose: a new family codec must add its sample.
        switch (row.codec) {
            .keybinds => try bw.print("{s}new_tab = <Control>t\n{s}copy = \n", .{ row.name, row.name }),
            .hint_rules => try bw.print(
                "{s}x.regex = [0-9]+\n{s}x.action = paste\n{s}x.command = echo {{match}}\n",
                .{ row.name, row.name, row.name },
            ),
            .symbol_maps => try bw.print("{s}pl = U+E0A0-U+E0A3 Some Font\n", .{row.name}),
            .shader_params => try bw.print("{s}glow = 0.5\n{s}tint = #ff0000\n", .{ row.name, row.name }),
            .color_set => {
                inline for (color_set_keys) |sub| {
                    const F = @FieldType(ColorSet, sub.fieldName());
                    var key_buf: [64]u8 = undefined;
                    const key = try std.fmt.bufPrint(&key_buf, "{s}{s}", .{ row.name, sub.name });
                    try writeScalar(sub.codec, key, present(sampleFor(sub, F, null)), &bw);
                }
            },
            .string_list => |spec| try bw.print("{s} = {s}\n{s} = {s}/2\n", .{ row.name, spec.sample, row.name, spec.sample }),
            .bool, .bool_words, .int, .float, .color, .color_a, .palette16, .enum_, .string, .path, .validated, .template, .alias, .retired => {},
        }
        const body = bw.buffered();
        if (body.len > 0) {
            var cfg = try Config.loadFromBytes(std.testing.allocator, body);
            defer cfg.deinit();
            var out_buf: [4096]u8 = undefined;
            var ow = std.Io.Writer.fixed(&out_buf);
            try cfg.serialise(&ow);
            // Every line written in comes back out, verbatim, once.
            var lines = std.mem.splitScalar(u8, body, '\n');
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                if (countExactLines(ow.buffered(), line) != 1) {
                    std.debug.print("family line '{s}' did not round-trip:\n{s}\n", .{ line, ow.buffered() });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
}

test "config: loadFromPath refuses a file over the size cap" {
    const c = @import("c.zig").c;
    var tmpl = "/tmp/sketerm-cfgbig-XXXXXX".*;
    const dir = c.mkdtemp(&tmpl) orelse return error.SkipZigTest;
    const base = std.mem.span(@as([*:0]u8, @ptrCast(dir)));
    var path_buf: [512:0]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/config.conf", .{base}, 0);
    defer _ = c.rmdir(dir);
    defer _ = c.unlink(path.ptr);
    {
        const fp = c.fopen(path.ptr, "wb") orelse return error.SkipZigTest;
        defer _ = c.fclose(fp);
        // A valid key first, then comments past the cap: a truncating
        // reader would happily return font_size = 21 here.
        const head = "font_size = 21\n";
        _ = c.fwrite(head.ptr, 1, head.len, fp);
        var line: [64]u8 = undefined;
        @memset(&line, '#');
        line[line.len - 1] = '\n';
        var written: usize = head.len;
        while (written <= MAX_FILE_BYTES) : (written += line.len) {
            _ = c.fwrite(&line, 1, line.len, fp);
        }
    }
    try std.testing.expectError(error.TooLarge, Config.loadFromPath(std.testing.allocator, path));
    // Startup falls back to the defaults rather than a partial file.
    var cfg = Config.loadWithOverride(std.testing.allocator, path);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(u16, 14), cfg.settings.font_size);
}

test "config: every table key is documented in docs/config.md" {
    // Embedded by build.zig, so the gate cannot skip and does not
    // depend on the directory the test runner starts in.
    const doc = @embedFile("docs_config_md");
    inline for (keys) |row| {
        // A family is documented as `prefix.<name>`, a key as `key`.
        const needle: []const u8 = comptime if (row.codec.isFamily()) "`" ++ row.name else "`" ++ row.name ++ "`";
        if (std.mem.indexOf(u8, doc, needle) == null) {
            std.debug.print("docs/config.md does not mention `{s}`\n", .{row.name});
            return error.TestUnexpectedResult;
        }
    }
}

test "config: editor_soft_wrap still reads the yes and no it once was" {
    const cases = [_]struct { []const u8, SoftWrap }{
        .{ "", .prose },
        .{ "editor_soft_wrap = true\n", .always },
        .{ "editor_soft_wrap = false\n", .never },
        .{ "editor_soft_wrap = prose\n", .prose },
        .{ "editor_soft_wrap = always\n", .always },
    };
    for (cases) |case| {
        var cfg = try Config.loadFromBytes(std.testing.allocator, case[0]);
        defer cfg.deinit();
        try std.testing.expectEqual(case[1], cfg.editor_soft_wrap);
    }
}
