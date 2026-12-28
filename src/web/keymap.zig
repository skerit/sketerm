//! XKB keysym -> Chromium key-event mapping for the browser helper.
//!
//! The GUI has XKB keysyms natively and puts them on the wire; the
//! engine wants a Windows virtual-key code plus (for text-producing
//! keys) a UTF-16 character. This file owns that translation and
//! nothing else: std only, no CEF — the numeric constants below are
//! Chromium/Windows ABI values, not CEF types, and `cefhost.zig`
//! comptime-asserts the event-flag values against the real headers.
//!
//! Scope is deliberately the keys a browser actually needs: printable
//! Latin-1, the editing/navigation cluster, F1-F12 and the modifiers.
//! Anything else falls through to the codepoint rule (keysym == Unicode
//! for Latin-1, `0x01000000 | cp` for the rest), which produces a
//! correct CHAR event with a zero virtual-key code.

const std = @import("std");
const xkblayout = @import("../ipc/xkblayout.zig");
const cgkeys = @import("../winstream/keymap.zig");

/// Windows virtual-key codes used below (winuser.h names).
pub const VK_BACK: i32 = 0x08;
pub const VK_TAB: i32 = 0x09;
pub const VK_CLEAR: i32 = 0x0C;
pub const VK_RETURN: i32 = 0x0D;
pub const VK_SHIFT: i32 = 0x10;
pub const VK_CONTROL: i32 = 0x11;
pub const VK_MENU: i32 = 0x12;
pub const VK_PAUSE: i32 = 0x13;
pub const VK_CAPITAL: i32 = 0x14;
pub const VK_ESCAPE: i32 = 0x1B;
pub const VK_SPACE: i32 = 0x20;
pub const VK_PRIOR: i32 = 0x21;
pub const VK_NEXT: i32 = 0x22;
pub const VK_END: i32 = 0x23;
pub const VK_HOME: i32 = 0x24;
pub const VK_LEFT: i32 = 0x25;
pub const VK_UP: i32 = 0x26;
pub const VK_RIGHT: i32 = 0x27;
pub const VK_DOWN: i32 = 0x28;
pub const VK_INSERT: i32 = 0x2D;
pub const VK_DELETE: i32 = 0x2E;
pub const VK_LWIN: i32 = 0x5B;
pub const VK_RWIN: i32 = 0x5C;
pub const VK_NUMLOCK: i32 = 0x90;
pub const VK_SCROLL: i32 = 0x91;
pub const VK_F1: i32 = 0x70;
pub const VK_OEM_1: i32 = 0xBA; // ;:
pub const VK_OEM_PLUS: i32 = 0xBB;
pub const VK_OEM_COMMA: i32 = 0xBC;
pub const VK_OEM_MINUS: i32 = 0xBD;
pub const VK_OEM_PERIOD: i32 = 0xBE;
pub const VK_OEM_2: i32 = 0xBF; // /?
pub const VK_OEM_3: i32 = 0xC0; // `~
pub const VK_OEM_4: i32 = 0xDB; // [{
pub const VK_OEM_5: i32 = 0xDC; // \|
pub const VK_OEM_6: i32 = 0xDD; // ]}
pub const VK_OEM_7: i32 = 0xDE; // '"

/// Chromium event-flag bits (cef_event_flags_t values). Duplicated here
/// so this file stays CEF-free; cefhost asserts they still match.
pub const flag_caps_lock: u32 = 1 << 0;
pub const flag_shift: u32 = 1 << 1;
pub const flag_control: u32 = 1 << 2;
pub const flag_alt: u32 = 1 << 3;
pub const flag_left_mouse: u32 = 1 << 4;
pub const flag_middle_mouse: u32 = 1 << 5;
pub const flag_right_mouse: u32 = 1 << 6;
pub const flag_command: u32 = 1 << 7;
pub const flag_num_lock: u32 = 1 << 8;
pub const flag_is_key_pad: u32 = 1 << 9;

/// What the engine needs for one key.
pub const Key = struct {
    /// Windows virtual-key code; 0 when the keysym only produces text.
    windows_key_code: i32 = 0,
    /// UTF-16 unit to deliver as a CHAR event; 0 when the key produces
    /// no text of its own. Codepoints above the BMP have no single
    /// unit and arrive as committed `text` on the wire instead.
    character: u16 = 0,
    /// Keypad origin, for the IS_KEY_PAD event flag.
    keypad: bool = false,

    /// Whether it can be a modifier: one that is known, or a key that has
    /// neither a name here nor a character (AltGr).
    fn modifier(self: Key) bool {
        return self.character == 0 and switch (self.windows_key_code) {
            0, VK_SHIFT, VK_CONTROL, VK_MENU, VK_CAPITAL, VK_LWIN, VK_RWIN => true,
            else => false,
        };
    }
};

/// XKB keysym constants this table names (keysymdef.h).
const XK_BackSpace: u32 = 0xff08;
const XK_Tab: u32 = 0xff09;
const XK_Return: u32 = 0xff0d;
const XK_Pause: u32 = 0xff13;
const XK_Scroll_Lock: u32 = 0xff14;
const XK_Escape: u32 = 0xff1b;
const XK_Home: u32 = 0xff50;
const XK_Left: u32 = 0xff51;
const XK_Up: u32 = 0xff52;
const XK_Right: u32 = 0xff53;
const XK_Down: u32 = 0xff54;
const XK_Prior: u32 = 0xff55;
const XK_Next: u32 = 0xff56;
const XK_End: u32 = 0xff57;
const XK_Begin: u32 = 0xff58;
const XK_Insert: u32 = 0xff63;
const XK_Num_Lock: u32 = 0xff7f;
const XK_KP_Enter: u32 = 0xff8d;
const XK_KP_Home: u32 = 0xff95;
const XK_KP_Delete: u32 = 0xff9f;
const XK_F1: u32 = 0xffbe;
const XK_F12: u32 = 0xffc9;
const XK_Shift_L: u32 = 0xffe1;
const XK_Shift_R: u32 = 0xffe2;
const XK_Control_L: u32 = 0xffe3;
const XK_Control_R: u32 = 0xffe4;
const XK_Caps_Lock: u32 = 0xffe5;
const XK_Meta_L: u32 = 0xffe7;
const XK_Meta_R: u32 = 0xffe8;
const XK_Alt_L: u32 = 0xffe9;
const XK_Alt_R: u32 = 0xffea;
const XK_Super_L: u32 = 0xffeb;
const XK_Super_R: u32 = 0xffec;
const XK_ISO_Left_Tab: u32 = 0xfe20;
const XK_Delete: u32 = 0xffff;

/// Keypad keysyms occupy one contiguous block (KP_Space .. KP_9).
const XK_KP_Space: u32 = 0xff80;
const XK_KP_9: u32 = 0xffb9;

const Entry = struct { sym: u32, key: Key };

/// Non-printable keys. Printable ones are derived, not tabulated.
const table = [_]Entry{
    .{ .sym = XK_BackSpace, .key = .{ .windows_key_code = VK_BACK } },
    .{ .sym = XK_Tab, .key = .{ .windows_key_code = VK_TAB } },
    .{ .sym = XK_ISO_Left_Tab, .key = .{ .windows_key_code = VK_TAB } },
    .{ .sym = XK_Return, .key = .{ .windows_key_code = VK_RETURN, .character = '\r' } },
    .{ .sym = XK_KP_Enter, .key = .{ .windows_key_code = VK_RETURN, .character = '\r', .keypad = true } },
    .{ .sym = XK_Escape, .key = .{ .windows_key_code = VK_ESCAPE, .character = 0x1b } },
    .{ .sym = XK_Pause, .key = .{ .windows_key_code = VK_PAUSE } },
    .{ .sym = XK_Scroll_Lock, .key = .{ .windows_key_code = VK_SCROLL } },
    .{ .sym = XK_Home, .key = .{ .windows_key_code = VK_HOME } },
    .{ .sym = XK_Left, .key = .{ .windows_key_code = VK_LEFT } },
    .{ .sym = XK_Up, .key = .{ .windows_key_code = VK_UP } },
    .{ .sym = XK_Right, .key = .{ .windows_key_code = VK_RIGHT } },
    .{ .sym = XK_Down, .key = .{ .windows_key_code = VK_DOWN } },
    .{ .sym = XK_Prior, .key = .{ .windows_key_code = VK_PRIOR } },
    .{ .sym = XK_Next, .key = .{ .windows_key_code = VK_NEXT } },
    .{ .sym = XK_End, .key = .{ .windows_key_code = VK_END } },
    .{ .sym = XK_Begin, .key = .{ .windows_key_code = VK_CLEAR } },
    .{ .sym = XK_Insert, .key = .{ .windows_key_code = VK_INSERT } },
    .{ .sym = XK_Delete, .key = .{ .windows_key_code = VK_DELETE } },
    .{ .sym = XK_KP_Delete, .key = .{ .windows_key_code = VK_DELETE, .keypad = true } },
    .{ .sym = XK_Num_Lock, .key = .{ .windows_key_code = VK_NUMLOCK } },
    .{ .sym = XK_Caps_Lock, .key = .{ .windows_key_code = VK_CAPITAL } },
    .{ .sym = XK_Shift_L, .key = .{ .windows_key_code = VK_SHIFT } },
    .{ .sym = XK_Shift_R, .key = .{ .windows_key_code = VK_SHIFT } },
    .{ .sym = XK_Control_L, .key = .{ .windows_key_code = VK_CONTROL } },
    .{ .sym = XK_Control_R, .key = .{ .windows_key_code = VK_CONTROL } },
    .{ .sym = XK_Alt_L, .key = .{ .windows_key_code = VK_MENU } },
    .{ .sym = XK_Alt_R, .key = .{ .windows_key_code = VK_MENU } },
    .{ .sym = XK_Meta_L, .key = .{ .windows_key_code = VK_MENU } },
    .{ .sym = XK_Meta_R, .key = .{ .windows_key_code = VK_MENU } },
    .{ .sym = XK_Super_L, .key = .{ .windows_key_code = VK_LWIN } },
    .{ .sym = XK_Super_R, .key = .{ .windows_key_code = VK_RWIN } },
};

/// Virtual-key code for a printable ASCII character, following the
/// Windows layout Chromium expects (letters uppercase, digits bare,
/// punctuation on the US-layout OEM keys).
fn asciiVk(ch: u8) i32 {
    return switch (ch) {
        ' ' => VK_SPACE,
        '0'...'9' => @as(i32, ch),
        'a'...'z' => @as(i32, ch - 'a' + 'A'),
        'A'...'Z' => @as(i32, ch),
        ';', ':' => VK_OEM_1,
        '=', '+' => VK_OEM_PLUS,
        ',', '<' => VK_OEM_COMMA,
        '-', '_' => VK_OEM_MINUS,
        '.', '>' => VK_OEM_PERIOD,
        '/', '?' => VK_OEM_2,
        '`', '~' => VK_OEM_3,
        '[', '{' => VK_OEM_4,
        '\\', '|' => VK_OEM_5,
        ']', '}' => VK_OEM_6,
        '\'', '"' => VK_OEM_7,
        // Shifted digits sit on the digit keys.
        '!' => '1',
        '@' => '2',
        '#' => '3',
        '$' => '4',
        '%' => '5',
        '^' => '6',
        '&' => '7',
        '*' => '8',
        '(' => '9',
        ')' => '0',
        else => 0,
    };
}

/// Map one XKB keysym. Never fails: an unrecognised keysym that still
/// carries a codepoint yields a text-only Key, and one that does not
/// yields an all-zero Key the caller can drop.
pub fn map(keysym: u32) Key {
    for (table) |e| {
        if (e.sym == keysym) return e.key;
    }
    if (keysym >= XK_F1 and keysym <= XK_F12) {
        return .{ .windows_key_code = VK_F1 + @as(i32, @intCast(keysym - XK_F1)) };
    }
    const cp = codepoint(keysym) orelse return .{};
    var key = Key{ .character = if (cp <= 0xffff) @intCast(cp) else 0 };
    if (keysym >= XK_KP_Space and keysym <= XK_KP_9) key.keypad = true;
    if (cp < 0x80) key.windows_key_code = asciiVk(@intCast(cp));
    return key;
}

/// Unicode codepoint a keysym produces, if any: Latin-1 keysyms ARE
/// their codepoint, and everything else uses the `0x01000000 | cp`
/// Unicode-keysym encoding.
pub fn codepoint(keysym: u32) ?u21 {
    if (keysym >= 0x20 and keysym <= 0x7e) return @intCast(keysym);
    if (keysym >= 0xa0 and keysym <= 0xff) return @intCast(keysym);
    if (keysym >= 0x01000020 and keysym <= 0x0110ffff) return @intCast(keysym & 0xffffff);
    // Keypad digits and operators carry no Latin-1 keysym but do type.
    return switch (keysym) {
        0xffaa => '*',
        0xffab => '+',
        0xffad => '-',
        0xffae => '.',
        0xffaf => '/',
        0xffb0...0xffb9 => @intCast(keysym - 0xffb0 + '0'),
        0xffbd => '=',
        else => null,
    };
}

/// Keysyms for the keys no character keymap names: editing, navigation,
/// function and modifier keys, by evdev code. Read both ways: the
/// presenter turns a seat's keycode into a keysym, `physKey` a keysym
/// into the key that produces it.
pub fn specialKeysym(code: u32) ?u32 {
    return switch (code) {
        1 => 0xff1b, // Escape
        14 => 0xff08, // BackSpace
        15 => 0xff09, // Tab
        28 => 0xff0d, // Return
        29 => 0xffe3, // Control_L
        42 => 0xffe1, // Shift_L
        54 => 0xffe2, // Shift_R
        56 => 0xffe9, // Alt_L
        58 => 0xffe5, // Caps_Lock
        59...68 => 0xffbe + (code - 59), // F1..F10
        69 => 0xff7f, // Num_Lock
        70 => 0xff14, // Scroll_Lock
        87 => 0xffc8, // F11
        88 => 0xffc9, // F12
        96 => 0xff8d, // KP_Enter
        97 => 0xffe4, // Control_R
        100 => 0xffea, // Alt_R
        102 => 0xff50, // Home
        103 => 0xff52, // Up
        104 => 0xff55, // Prior
        105 => 0xff51, // Left
        106 => 0xff53, // Right
        107 => 0xff57, // End
        108 => 0xff54, // Down
        109 => 0xff56, // Next
        110 => 0xff63, // Insert
        111 => 0xffff, // Delete
        119 => 0xff13, // Pause
        125 => 0xffeb, // Super_L
        126 => 0xffec, // Super_R
        else => null,
    };
}

/// Codepoint -> keysym, the encoding `codepoint` decodes (Latin-1 is its
/// own keysym, the rest is the Unicode keysym).
pub fn keysymFromCodepoint(cp: u21) u32 {
    if (cp >= 0x20 and cp <= 0xff) return cp;
    return 0x01000000 | @as(u32, cp);
}

/// evdev code -> XKB keycode: what a Linux key event carries as its
/// native key code, and what Chromium derives `KeyboardEvent.code` from.
pub const XKB_OFFSET: u32 = 8;

/// A physical key: XKB keycode, and whether Shift is held to produce the
/// keysym asked for.
pub const PhysKey = struct { xkb: u32, shift: bool = false };

/// The key a keyboard with `layout` presses for `keysym`; null when no
/// key produces it without AltGr.
pub fn physKey(layout: *const xkblayout.Layout, keysym: u32) ?PhysKey {
    var code: u32 = 0;
    while (code < 256) : (code += 1) {
        if (specialKeysym(code) == keysym) return .{ .xkb = code + XKB_OFFSET };
    }
    if (keysym == XK_ISO_Left_Tab) return .{ .xkb = 15 + XKB_OFFSET, .shift = true };
    const cp = codepoint(keysym) orelse return null;
    const e = layout.lookup(cp) orelse return null;
    if (e.altgr) return null;
    return .{ .xkb = e.code + XKB_OFFSET, .shift = e.shift };
}

test "physKey finds the US key and its Shift level, named keys included" {
    const t = std.testing;
    var us = try xkblayout.parse(t.allocator, @import("../wlhost/keymaps.zig").us);
    defer us.deinit(t.allocator);
    try t.expectEqual(PhysKey{ .xkb = 30 + XKB_OFFSET }, physKey(&us, 'a').?);
    try t.expectEqual(PhysKey{ .xkb = 30 + XKB_OFFSET, .shift = true }, physKey(&us, 'A').?);
    try t.expectEqual(PhysKey{ .xkb = 2 + XKB_OFFSET, .shift = true }, physKey(&us, '!').?);
    try t.expectEqual(PhysKey{ .xkb = 28 + XKB_OFFSET }, physKey(&us, XK_Return).?);
    try t.expectEqual(@as(?PhysKey, null), physKey(&us, keysymFromCodepoint(0x1f600)));
    try t.expectEqual(@as(?u32, 0xff0d), specialKeysym(28));
}

/// One key edge as CEF on a Mac needs it. There it makes an NSEvent of the
/// native key code, the characters and the modifiers, and reads the whole key
/// back from that: `windows_key_code` counts for nothing, and Tab under its
/// XKB keycode is the 5 key.
pub const MacEdge = struct {
    /// kVK_*, HIToolbox/Events.h.
    code: i32,
    character: u16,
    /// Never 0 except for a modifier: an edge with neither character is taken
    /// for a modifier that changed, and the release of any other key then is
    /// a second press of it.
    unmodified: u16,
    /// Event flags. A modifier's own flag is what tells its press from its
    /// release.
    flags: u32,
};

/// A key code no key of a Mac has.
const kVK_none: i32 = 0xffff;

/// The keycode of an `input_key` a helper on `os` may go by; 0 for none. GTK
/// gives the code of the machine it runs on, and the frame does not say which
/// that is: a Linux client's C is a Mac's Command. Only the client on this
/// machine is known to have the same kind of keyboard. One from elsewhere
/// (`remote`) has its frames inline.
pub fn clientKeycode(os: std.Target.Os.Tag, remote: bool, keycode: u32) u32 {
    return if (os == .macos and remote) 0 else keycode;
}

/// `keycode` is the client's (`clientKeycode`), 0 when it knows none, and
/// `phys` the US key for that case. The A key of a Mac has code 0 too: with neither, a character is
/// taken to come from that key of another layout.
pub fn macEdge(key: Key, keycode: u32, phys: ?PhysKey, flags: u32, up: bool) MacEdge {
    var code: i32 = if (keycode != 0)
        @bitCast(keycode)
    else if (phys) |p|
        cgkeys.evdevToCgKeycode(p.xkb - XKB_OFFSET) orelse kVK_none
    else if (key.character != 0) 0 else kVK_none;
    const own: u32 = switch (code) {
        0x36, 0x37 => flag_command,
        0x38, 0x3C => flag_shift,
        0x39 => flag_caps_lock,
        0x3A, 0x3D => flag_alt,
        0x3B, 0x3E => flag_control,
        else => 0,
    };
    if (own != 0) {
        if (key.modifier()) return .{ .code = code, .character = 0, .unmodified = 0, .flags = if (up) flags & ~own else flags | own };
        // The keysym says otherwise, so the code is not this key's.
        code = kVK_none;
    }
    const char = if (key.character != 0) key.character else macCharacter(key.windows_key_code);
    return .{ .code = code, .character = char, .unmodified = if (char != 0) char else 0xfffd, .flags = flags };
}

/// What AppKit gives as the character of a key that types none (NSEvent.h,
/// NSText.h); 0 for a key it has no name for.
fn macCharacter(vk: i32) u16 {
    return switch (vk) {
        VK_BACK => 0x7f,
        VK_TAB => '\t',
        VK_UP => 0xf700,
        VK_DOWN => 0xf701,
        VK_LEFT => 0xf702,
        VK_RIGHT => 0xf703,
        VK_F1...VK_F1 + 11 => @intCast(0xf704 + vk - VK_F1),
        VK_INSERT => 0xf727,
        VK_DELETE => 0xf728,
        VK_HOME => 0xf729,
        VK_END => 0xf72b,
        VK_PRIOR => 0xf72c,
        VK_NEXT => 0xf72d,
        VK_SCROLL => 0xf72f,
        VK_PAUSE => 0xf730,
        VK_CLEAR, VK_NUMLOCK => 0xf739,
        else => 0,
    };
}

test "a key edge on a Mac names the key, and only a modifier has no character" {
    const t = std.testing;
    var us = try xkblayout.parse(t.allocator, @import("../wlhost/keymaps.zig").us);
    defer us.deinit(t.allocator);
    const edge = struct {
        fn edge(layout: *const xkblayout.Layout, keysym: u32, flags: u32, up: bool) MacEdge {
            return macEdge(map(keysym), 0, physKey(layout, keysym), flags, up);
        }
    }.edge;
    try t.expectEqual(MacEdge{ .code = 0x30, .character = '\t', .unmodified = '\t', .flags = 0 }, edge(&us, XK_Tab, 0, true));
    try t.expectEqual(MacEdge{ .code = 0, .character = 'a', .unmodified = 'a', .flags = 0 }, edge(&us, 'a', 0, false));
    try t.expectEqual(MacEdge{ .code = 0x7a, .character = 0xf704, .unmodified = 0xf704, .flags = flag_shift }, edge(&us, XK_F1, flag_shift, false));
    // GTK reports a modifier's press without its flag and its release with it.
    try t.expectEqual(MacEdge{ .code = 0x38, .character = 0, .unmodified = 0, .flags = flag_shift }, edge(&us, XK_Shift_L, 0, false));
    try t.expectEqual(MacEdge{ .code = 0x38, .character = 0, .unmodified = 0, .flags = flag_alt }, edge(&us, XK_Shift_L, flag_shift | flag_alt, true));
    // A client's own code stands. A key no Mac has, and no key at all.
    try t.expectEqual(@as(i32, 0x7e), macEdge(map(XK_Up), 0x7e, null, 0, false).code);
    try t.expectEqual(kVK_none, edge(&us, XK_Scroll_Lock, 0, false).code);
    try t.expectEqual(MacEdge{ .code = kVK_none, .character = 0, .unmodified = 0xfffd, .flags = 0 }, edge(&us, keysymFromCodepoint(0x1f600), 0, true));
}

test "a Mac helper never reads the keycode of a client on another machine" {
    const t = std.testing;
    var us = try xkblayout.parse(t.allocator, @import("../wlhost/keymaps.zig").us);
    defer us.deinit(t.allocator);
    // Their X keycodes, 0x36 to 0x3D, are a Mac's Command, Shift, Caps Lock, Option and Control.
    const keys = [_]struct { sym: u32, linux: u32, mac: i32 }{
        .{ .sym = 'c', .linux = 54, .mac = 0x08 },
        .{ .sym = 'v', .linux = 55, .mac = 0x09 },
        .{ .sym = 'b', .linux = 56, .mac = 0x0B },
        .{ .sym = 'n', .linux = 57, .mac = 0x2D },
        .{ .sym = 'm', .linux = 58, .mac = 0x2E },
        .{ .sym = ',', .linux = 59, .mac = 0x2B },
        .{ .sym = '.', .linux = 60, .mac = 0x2F },
        .{ .sym = '/', .linux = 61, .mac = 0x2C },
    };
    for (keys) |k| for ([_]bool{ false, true }) |up| {
        const char: u16 = @intCast(k.sym);
        const keycode = clientKeycode(.macos, true, k.linux);
        const phys = if (keycode == 0) physKey(&us, k.sym) else null;
        try t.expectEqual(MacEdge{ .code = k.mac, .character = char, .unmodified = char, .flags = 0 }, macEdge(map(k.sym), keycode, phys, 0, up));
        // Even believed, the code makes no modifier of a key that types.
        try t.expectEqual(MacEdge{ .code = kVK_none, .character = char, .unmodified = char, .flags = 0 }, macEdge(map(k.sym), k.linux, null, 0, up));
    };
    // Right Shift is 62 on Linux, a Mac's right Control.
    try t.expectEqual(MacEdge{ .code = 0x3C, .character = 0, .unmodified = 0, .flags = flag_shift }, macEdge(map(XK_Shift_R), clientKeycode(.macos, true, 62), physKey(&us, XK_Shift_R), 0, false));
    // The GUI on this Mac: its codes stand. GTK's name for Command is Meta.
    try t.expectEqual(@as(u32, 0x08), clientKeycode(.macos, false, 0x08));
    try t.expectEqual(MacEdge{ .code = 0x08, .character = 'c', .unmodified = 'c', .flags = 0 }, macEdge(map('c'), 0x08, null, 0, false));
    try t.expectEqual(MacEdge{ .code = 0x37, .character = 0, .unmodified = 0, .flags = flag_command }, macEdge(map(XK_Meta_L), 0x37, null, 0, false));
    // Linux helpers take what they took.
    try t.expectEqual(@as(u32, 54), clientKeycode(.linux, true, 54));
}

/// Translate protocol modifier bits into Chromium event flags.
pub fn eventFlags(mods: u32) u32 {
    var out: u32 = 0;
    if (mods & 1 != 0) out |= flag_shift;
    if (mods & 2 != 0) out |= flag_control;
    if (mods & 4 != 0) out |= flag_alt;
    if (mods & 8 != 0) out |= flag_command;
    if (mods & 16 != 0) out |= flag_caps_lock;
    if (mods & 32 != 0) out |= flag_num_lock;
    if (mods & 64 != 0) out |= flag_left_mouse;
    if (mods & 128 != 0) out |= flag_middle_mouse;
    if (mods & 256 != 0) out |= flag_right_mouse;
    return out;
}

test "enter maps to VK_RETURN with a carriage return character" {
    const k = map(XK_Return);
    try std.testing.expectEqual(VK_RETURN, k.windows_key_code);
    try std.testing.expectEqual(@as(u16, '\r'), k.character);
    try std.testing.expect(!k.keypad);
    try std.testing.expect(map(XK_KP_Enter).keypad);
}

test "lowercase a maps to VK 'A' but types 'a'" {
    const k = map('a');
    try std.testing.expectEqual(@as(i32, 'A'), k.windows_key_code);
    try std.testing.expectEqual(@as(u16, 'a'), k.character);
    const shifted = map('A');
    try std.testing.expectEqual(@as(i32, 'A'), shifted.windows_key_code);
    try std.testing.expectEqual(@as(u16, 'A'), shifted.character);
}

test "F5 is VK_F1 + 4 and types nothing" {
    const k = map(XK_F1 + 4);
    try std.testing.expectEqual(@as(i32, 0x74), k.windows_key_code);
    try std.testing.expectEqual(@as(u16, 0), k.character);
}

test "left arrow is VK_LEFT and types nothing" {
    const k = map(XK_Left);
    try std.testing.expectEqual(VK_LEFT, k.windows_key_code);
    try std.testing.expectEqual(@as(u16, 0), k.character);
}

test "space, punctuation and unicode keysyms" {
    try std.testing.expectEqual(VK_SPACE, map(' ').windows_key_code);
    try std.testing.expectEqual(@as(u16, ' '), map(' ').character);
    try std.testing.expectEqual(VK_OEM_2, map('/').windows_key_code);
    // e-circumflex arrives as a Unicode keysym: text only, no VK.
    const ecirc = map(0x01000000 | 0xea);
    try std.testing.expectEqual(@as(i32, 0), ecirc.windows_key_code);
    try std.testing.expectEqual(@as(u16, 0xea), ecirc.character);
    // Latin-1 keysyms ARE their codepoint.
    try std.testing.expectEqual(@as(u16, 0xe9), map(0xe9).character);
    // A keysym with no text and no table entry is droppable.
    const dead = map(0xfe51); // ISO_Dead_Circumflex-ish: no codepoint
    try std.testing.expectEqual(@as(i32, 0), dead.windows_key_code);
    try std.testing.expectEqual(@as(u16, 0), dead.character);
}

test "modifier bits become chromium event flags" {
    try std.testing.expectEqual(flag_shift | flag_control, eventFlags(1 | 2));
    try std.testing.expectEqual(flag_alt | flag_command, eventFlags(4 | 8));
    try std.testing.expectEqual(@as(u32, 0), eventFlags(0));
}
