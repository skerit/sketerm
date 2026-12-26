//! What RIS, DECSTR, DECRC and a clear leave of a screen, over every field of
//! `Screen`: the lists below name what stays, everything else must be as on
//! a new screen. A field nobody listed and `uses` never sets fails too, so a
//! new one has to be reset, or listed here with the reason.

const std = @import("std");
const testing = std.testing;
const reflect = @import("../util/reflect.zig");
const Harness = @import("../parser/test_harness.zig").Harness;
const Screen = @import("screen.zig").Screen;
const Line = @import("line.zig").Line;
const Images = @import("kitty_images.zig").Manager;
const test_config = @import("screen.zig").test_config;

/// Fields of `Screen`, with the reason for the list they are in.
const Fields = struct { []const u8, []const u8 };

const no_terminal_state = [_]Fields{
    .{ "memory and wiring", "pool allocator sink" },
    .{ "the window decides", "cols rows cell_pixel_w cell_pixel_h font_name" },
    .{ "from the config", "configured scrollback_capacity scroll_on_output track_activity word_chars" },
    .{ "the same", "allow_bracketed_paste allow_clipboard_read" },
    .{ "what this copy is for", "mute_responses defer_gui_queries retain_images" },
    .{ "the viewer's", "view_offset selection copy_cursor search_highlights search_scrolled search_active_idx" },
    .{ "the viewer's", "hints_overlay predictions_overlay cursor_blink_on color_scheme_dark" },
    .{ "of the program, not of the screen", "child_exited child_exit_status" },
    .{ "only go up", "viewport_epoch sync_serial bell_seq next_line_id dirty" },
    .{ "nothing past a length that is compared", "kitty_kbd_stack kitty_kbd_other_stack notify_id" },
};

const ris_keeps = [_]Fields{
    .{ "text already scrolled away", "scrollback scrollback_head" },
    .{ "prompts and commands in it", "prompt_marks prompt_marks_len prompt_marks_head cmd_zones cmd_zones_len cmd_zones_head" },
    .{ "the command that runs or ran", "pending_output_start_id pending_output_awaits_nl last_output_start_id last_output_end_id last_cmd_exit cmd_completion_seq" },
    .{ "what the program calls itself", "last_title user_vars" },
    .{ "as xterm: DECCOLM stays allowed", "allow_decolm" },
    .{ "as Rio, whose protocol it is", "glyphs" },
};

/// Kept by DECSTR on top of `ris_keeps`.
const decstr_keeps = [_]Fields{
    .{ "the text and the cursor in it", "active alt use_alt row col clusters links tab_stops" },
    .{ "what the next byte belongs to", "decoder last_print_cp last_print_key ph_pending ph_last" },
    .{ "images", "kitty_images retained_images retained_image_bytes virtual_placements ph_tiles" },
    .{ "put aside for a program that will ask", "title_stack title_stack_depth kitty_kbd_depth kitty_kbd_other_flags kitty_kbd_other_depth" },
    .{ "still being typed or sent", "preedit_text notify_id_len notify_title notify_body notify_buttons notify_icon_data notify_icon_name" },
    .{ "the same", "notify_urgency notify_report notify_focus notify_occasion" },
    .{ "a bell that rang", "bell_at_us" },
};

/// What DECRC brings back: one per field of `SavedCursor`, but `explicit`.
const decrc_restores = [_]Fields{
    .{ "", "row col pending_wrap cur_style overstrike current_link_id origin_mode autowrap charset_g0 charset_g1 active_charset" },
};

/// What `clearText(.all)` takes; no mode and no setting goes with it.
const clear_takes = [_]Fields{
    .{ "text", "active scrollback scrollback_head clusters" },
    .{ "where it went on", "row col pending_wrap last_print_cp" },
    .{ "prompts and commands in it", "prompt_marks_len prompt_marks_head cmd_zones_len cmd_zones_head last_output_start_id last_output_end_id" },
    .{ "images", "kitty_images retained_images retained_image_bytes virtual_placements ph_tiles ph_pending ph_last" },
};

/// Text over the screen's height with marked commands, and one of all that
/// can be sent to a terminal except modes.
const common = "\x1b]133;A\x07one\r\n\x1b]133;C\x07two\r\n\x1b]133;D;3\x07three\r\nfour\r\n" ++
    "\x1b]2;title\x07\x1b[22t\x1b]1337;SetUserVar=name=dmFsdWU=\x07\x07" ++
    "\x1b]4;1;#010203\x07\x1b]10;#010203\x07\x1b]11;#010203\x07\x1b]12;#010203\x07\x1b]17;#010203\x07\x1b]19;#010203\x07" ++
    "\x1b[1;4H\x1bH" ++ // a tab stop
    "\x1b_Ga=T,f=24,s=1,v=1,i=7;AAAA\x1b\\\x1b_Ga=p,U=1,i=7,r=1,c=2\x1b\\\x1b_Ga=t,f=24,s=1,v=1,i=8,m=1;AA\x1b\\" ++
    "\x1b]99;i=n:d=0:u=2:a=report,-focus:o=unfocused:n=aWNvbg==;title\x1b\\\x1b]99;i=n:d=0:p=body;body\x1b\\" ++
    "\x1b]99;i=n:d=0:p=buttons;yes\x1b\\\x1b]99;i=n:d=0:p=icon:e=1;AAAA\x1b\\";

/// Every mode, margins, charsets, pen and an open link.
const modes = "\x1b[?1;5;6;40;1003;1004;1006;2004;2026;2031;2048h\x1b[?7;25l\x1b[4;20h\x1b=\x1b[2;3r" ++
    "\x1b(0\x1b)0\x0e\x1b[4 q\x1b[>4;2m\x1b[>5u\x1b[31m\x1b[8:7m\x1b]8;;https://link\x07";

const uses = [_][]const u8{
    common ++ modes ++ "\x1b[2;3Hx\x1b7\x1bN",
    common ++ modes ++ "\x1b[?1049h\x1b[>3u\x1b[2;3Hx\x1b7\x1b[3;4H",
    common ++ "\x1b[3;10He\u{301}", // the last column: the next print wraps
    common ++ "\x1b[38;5;7m\u{10EEEE}\u{305}\u{305}\u{10EEEE}\xe2\x82", // two placeholders and half a character
};

/// A configured screen that was sent `use`, then `reset`.
fn screenAfter(use: []const u8, reset: []const u8) !*Harness {
    const h = try Harness.open(10, 4);
    errdefer h.close();
    h.screen.retain_images = true;
    h.screen.configure(test_config);
    if (use.len > 0) {
        h.feed(use);
        h.screen.preedit_text = try testing.allocator.dupe(u8, "ime");
        h.screen.bell_at_us = 1; // rung, at a time that can be compared
        h.feed(reset);
    }
    return h;
}

fn listed(comptime lists: []const Fields, comptime name: []const u8) bool {
    comptime {
        @setEvalBranchQuota(1_000_000);
        for (lists) |list| {
            var it = std.mem.tokenizeScalar(u8, list[1], ' ');
            while (it.next()) |field| {
                if (!@hasField(Screen, field)) @compileError("Screen has no field " ++ field);
                if (std.mem.eql(u8, field, name)) return true;
            }
        }
        return false;
    }
}

/// Equal in content: slices by what they hold, maps by how much, lines
/// without their id.
fn same(a: anytype, b: @TypeOf(a)) bool {
    const T = @TypeOf(a);
    if (T == Images) return same(a.store, b.store) and same(a.accums, b.accums) and
        a.active_transmit_id == b.active_transmit_id and a.store_bytes == b.store_bytes;
    if (T == Line) return same(a.cells, b.cells) and a.continues_above == b.continues_above and a.scaling == b.scaling;
    switch (@typeInfo(T)) {
        .optional => return if (a) |x| (if (b) |y| same(x, y) else false) else b == null,
        .pointer => |p| if (p.size != .slice) return a == b,
        .array => {},
        .@"struct" => {
            if (@hasField(T, "items")) return same(a.items, b.items);
            if (@hasDecl(T, "count")) return a.count() == b.count();
            inline for (reflect.fields(T)) |f| if (!same(@field(a, f.name), @field(b, f.name))) return false;
            return true;
        },
        else => return std.meta.eql(a, b),
    }
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!same(x, y)) return false;
    return true;
}

test "same: content, not addresses" {
    var one = [_]u8{ 1, 2 };
    var two = [_]u8{ 1, 2 };
    try testing.expect(same(@as([]u8, &one), @as([]u8, &two)));
    two[1] = 3;
    try testing.expect(!same(@as([]u8, &one), @as([]u8, &two)));
    try testing.expect(!same(@as(?[]u8, &one), @as(?[]u8, null)));
}

test "RIS leaves a new screen but for its list, DECSTR but for its own" {
    const fields = reflect.fields(Screen);
    var used_at_all: [fields.len]bool = @splat(false);
    var wrong: usize = 0;
    const new = try screenAfter("", "");
    defer new.close();
    for (uses, 0..) |use, i| {
        const used = try screenAfter(use, "");
        defer used.close();
        const hard = try screenAfter(use, "");
        defer hard.close();
        hard.screen.fullReset(); // what `ESC c` calls
        const soft = try screenAfter(use, "\x1b[!p");
        defer soft.close();
        // What any sequence does: end the placeholder and the half character.
        const ended = try screenAfter(use, "\x1b[?9999h");
        defer ended.close();
        inline for (fields, 0..) |f, n| {
            if (comptime listed(&no_terminal_state, f.name)) continue;
            const was = &@field(used.screen, f.name);
            const fresh = &@field(new.screen, f.name);
            if (!same(was.*, fresh.*)) used_at_all[n] = true;

            const ris_kept = comptime listed(&ris_keeps, f.name);
            if (!same(@field(hard.screen, f.name), if (ris_kept) was.* else fresh.*)) {
                std.debug.print("use {d}: RIS should have {s} `{s}`\n", .{ i, if (ris_kept) "kept" else "reset", f.name });
                wrong += 1;
            }
            if (comptime listed(&.{.{ "", "saved alt_saved" }}, f.name)) continue;
            const soft_kept = ris_kept or comptime listed(&decstr_keeps, f.name);
            if (!same(@field(soft.screen, f.name), if (soft_kept) @field(ended.screen, f.name) else fresh.*)) {
                std.debug.print("use {d}: DECSTR should have {s} `{s}`\n", .{ i, if (soft_kept) "kept" else "reset", f.name });
                wrong += 1;
            }
        }
        // DECSTR: only the buffer in use forgets its saved cursor.
        const home: Screen.SavedCursor = .{};
        const in_alt = soft.screen.use_alt;
        try testing.expectEqual(if (in_alt) ended.screen.saved else home, soft.screen.saved);
        try testing.expectEqual(if (in_alt) home else ended.screen.alt_saved, soft.screen.alt_saved);
    }
    inline for (fields, used_at_all) |f, seen| {
        if (comptime (listed(&no_terminal_state, f.name) or listed(&ris_keeps, f.name))) continue;
        if (!seen) {
            std.debug.print("`uses` never sets `{s}`: use it, or list it with a reason\n", .{f.name});
            wrong += 1;
        }
    }
    try testing.expectEqual(0, wrong);
}

test "clearText takes the text of both screens and what belongs to it, nothing else" {
    var wrong: usize = 0;
    const new = try screenAfter("", "");
    defer new.close();
    for (uses, 0..) |use, i| {
        const used = try screenAfter(use, "");
        defer used.close();
        const cleared = try screenAfter(use, "");
        defer cleared.close();
        cleared.screen.clearText(.all);
        inline for (reflect.fields(Screen)) |f| {
            if (comptime listed(&no_terminal_state, f.name)) continue;
            // Compared below, tested with the links, and what is past a length.
            if (comptime listed(&.{.{ "", "alt links last_print_key prompt_marks cmd_zones" }}, f.name)) continue;
            const taken = comptime listed(&clear_takes, f.name);
            if (!same(@field(cleared.screen, f.name), @field(if (taken) new.screen else used.screen, f.name))) {
                std.debug.print("use {d}: a clear should have {s} `{s}`\n", .{ i, if (taken) "taken" else "kept", f.name });
                wrong += 1;
            }
        }
        if (cleared.screen.alt) |alt| try testing.expect(same(alt, new.screen.active));
    }
    try testing.expectEqual(0, wrong);
}

test "RIS: links in the scrollback keep their target, the others go" {
    const h = try Harness.open(8, 2);
    defer h.close();
    h.feed("\x1b]8;;https://old\x07old\x1b]8;;\x07\r\n\r\n\x1b]8;;https://gone\x07gone");
    const epoch = h.screen.viewport_epoch;
    h.feed("\x1bc");
    try testing.expect(h.screen.viewport_epoch != epoch); // the cursor trail starts anew
    const old = h.screen.scrollbackLine(0).cells[0].linkId();
    try testing.expectEqualStrings("https://old", h.screen.linkUri(old).?);
    try testing.expectEqual(1, h.screen.links.count());
    // A new link gets an id of its own.
    h.feed("\x1b]8;;https://new\x07n");
    try testing.expectEqualStrings("https://old", h.screen.linkUri(old).?);
}

test "DECRC brings back what DECSC saved and touches nothing else" {
    var restores = std.mem.tokenizeScalar(u8, decrc_restores[0][1], ' ');
    var count: usize = 0;
    while (restores.next()) |_| count += 1;
    try testing.expectEqual(reflect.fields(Screen.SavedCursor).len - 1, count);
    const pen = "\x1b[31m\x1b[8:7m\x1b]8;;https://a\x07\x1b(0\x1b)0\x0e";
    const fields = reflect.fields(Screen);
    var changed: [fields.len]bool = @splat(false);
    var wrong: usize = 0;
    for ([_][]const u8{ pen ++ "\x1b[2;3r\x1b[?6h\x1b[?7l\x1b[2;5H\x1b7", pen ++ "\x1b[3;10Hx\x1b7" }) |save| {
        const at = try screenAfter(save, "");
        defer at.close();
        // Everything saved, and modes nobody saves.
        const change = "\x1b[?6l\x1b[?7h\x1b[m\x1b]8;;\x07\x1b(B\x1b)B\x0f\x1b[4;7H\x1b[?1;2004h\x1b[4h\x1b[1;4r\x1b[1;2H";
        const before = try screenAfter(save, change);
        defer before.close();
        const after = try screenAfter(save, change ++ "\x1b8");
        defer after.close();
        inline for (fields, 0..) |f, n| {
            if (comptime listed(&no_terminal_state, f.name)) continue;
            const back = comptime listed(&decrc_restores, f.name);
            const want = @field(if (back) at.screen else before.screen, f.name);
            if (back and !same(want, @field(before.screen, f.name))) changed[n] = true;
            if (!same(@field(after.screen, f.name), want)) {
                std.debug.print("DECRC should have {s} `{s}`\n", .{ if (back) "restored" else "left alone", f.name });
                wrong += 1;
            }
        }
    }
    inline for (fields, changed) |f, seen| {
        if (comptime !listed(&decrc_restores, f.name)) continue;
        if (!seen) {
            std.debug.print("`{s}` never changed between DECSC and DECRC\n", .{f.name});
            wrong += 1;
        }
    }
    try testing.expectEqual(0, wrong);
}
