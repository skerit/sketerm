//! The editor's status line: what is going on at the left, and at the
//! right one button for everything that can be changed about the document
//! (place, indentation, encoding, line ends, language, wrap).
//!
//! `update` runs after every caret move, so it sets only what reads
//! differently. A line too narrow for its buttons cuts the last ones off
//! instead of making the window wider.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const reflect = @import("../util/reflect.zig");
const suggest = @import("../util/suggest.zig");
const render_kick = @import("../util/render_kick.zig");
const ecmd = @import("../editor/commands.zig");
const syntax = @import("../editor/syntax.zig");
const appmenu = @import("appmenu.zig");
const classicmenu = @import("browser/classicmenu.zig");
const cssutil = @import("cssutil.zig");
const keyhold = @import("keyhold.zig");
const listdialog = @import("listdialog.zig");
const editormenu = @import("editormenu.zig");
const ev = @import("editorview.zig");
const EditorView = ev.EditorView;
const ETab = ev.ETab;

const Part = enum { place, indent, encoding, line_ends, language, wrap };
const PARTS = std.enums.values(Part);

pub const State = struct {
    buttons: [PARTS.len]*c.GtkWidget = undefined,
    /// What each button reads now.
    texts: [PARTS.len]Text = @splat(.{}),
    row: ?*c.GtkWidget = null,

    const Text = struct {
        buf: [96:0]u8 = undefined,
        len: usize = 0,
    };
};

pub fn build(view: *EditorView) *c.GtkWidget {
    const bar = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0).?;
    c.gtk_widget_add_css_class(bar, "sketerm-edstatus");
    cssutil.install("edstatus", bar,
        \\.sketerm-edstatus button {
        \\  min-height: 0; min-width: 0; padding: 1px 8px; margin: 0;
        \\  border-radius: 4px; font-weight: normal;
        \\}
        \\.sketerm-edstatus button:not(:hover) { opacity: 0.75; }
    );

    const message = c.gtk_label_new("");
    c.gtk_label_set_xalign(@ptrCast(message), 0);
    // It asks for one letter and gets what the buttons leave: a long
    // message must widen nothing.
    c.gtk_label_set_ellipsize(@ptrCast(message), c.PANGO_ELLIPSIZE_END);
    c.gtk_label_set_max_width_chars(@ptrCast(message), 1);
    c.gtk_widget_set_hexpand(message, 1);
    c.gtk_widget_add_css_class(message, "dim-label");
    c.gtk_widget_set_margin_start(message, 6);
    c.gtk_box_append(@ptrCast(bar), message);
    view.status_label = @ptrCast(@alignCast(message));
    editormenu.attachStatusMenu(view, message.?);

    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0).?;
    for (PARTS, &view.status.buttons) |part, *slot| {
        const b = c.gtk_button_new_with_label("").?;
        c.gtk_widget_add_css_class(b, "flat");
        c.gtk_widget_set_focusable(b, 0);
        c.g_object_set_data(@ptrCast(@alignCast(b)), "part", @ptrFromInt(@as(usize, @intFromEnum(part)) + 1));
        _ = c.g_signal_connect_data(b, "clicked", @ptrCast(&onClicked), @ptrCast(view), null, c.G_CONNECT_DEFAULT);
        c.gtk_box_append(@ptrCast(row), b);
        slot.* = b;
    }
    const clip = c.gtk_scrolled_window_new().?;
    c.gtk_scrolled_window_set_policy(@ptrCast(@alignCast(clip)), c.GTK_POLICY_EXTERNAL, c.GTK_POLICY_NEVER);
    c.gtk_scrolled_window_set_propagate_natural_width(@ptrCast(@alignCast(clip)), 1);
    c.gtk_scrolled_window_set_child(@ptrCast(@alignCast(clip)), row);
    c.gtk_box_append(@ptrCast(bar), clip);
    view.status.row = row;
    return bar;
}

/// Show `tab`'s facts; null while there are none to show.
pub fn update(view: *EditorView, tab_or_null: ?*ETab) void {
    const row = view.status.row orelse return;
    c.gtk_widget_set_visible(row, @intFromBool(tab_or_null != null));
    const tab = tab_or_null orelse return;
    var buf: [96]u8 = undefined;
    set(view, .place, placeText(tab, &buf));
    const indent = tab.file.language.indent;
    set(view, .indent, std.fmt.bufPrint(&buf, "{s}: {d}", .{
        if (indent.style == .spaces) "Spaces" else "Tabs",
        if (indent.style == .spaces) indent.size else indent.tab_width,
    }) catch "");
    set(view, .encoding, tab.doc.encoding.encoding.label());
    set(view, .line_ends, if (tab.doc.line_ending == .crlf) "CRLF" else "LF");
    set(view, .language, if (tab.file.language.lang) |l| l.displayName() else "Plain Text");
    set(view, .wrap, if (tab.wrap) "Wrap" else "No Wrap");
}

/// The caret's column on `line`, its own, in characters from 1.
pub fn columnOf(tab: *const ETab, line: usize) usize {
    const rope = &tab.doc.rope;
    return rope.charsBefore(tab.sels.primary().head) - rope.charsBefore(rope.lineToOffset(line)) + 1;
}

fn placeText(tab: *ETab, buf: []u8) []const u8 {
    const lc = tab.doc.rope.offsetToLineCol(tab.sels.primary().head);
    var picked: usize = 0;
    for (tab.sels.sels.items) |s| {
        if (!s.isCaret()) picked += tab.doc.rope.charsBefore(s.end()) - tab.doc.rope.charsBefore(s.start());
    }
    var w = std.Io.Writer.fixed(buf);
    w.print("Ln {d}, Col {d}", .{ lc.line + 1, columnOf(tab, lc.line) }) catch {};
    if (picked > 0) w.print(" ({d} selected)", .{picked}) catch {};
    if (tab.sels.count() > 1) w.print(", {d} carets", .{tab.sels.count()}) catch {};
    return w.buffered();
}

fn set(view: *EditorView, part: Part, text: []const u8) void {
    const i = @intFromEnum(part);
    const had = &view.status.texts[i];
    if (std.mem.eql(u8, had.buf[0..had.len], text)) return;
    had.len = @min(text.len, had.buf.len);
    @memcpy(had.buf[0..had.len], text[0..had.len]);
    had.buf[had.len] = 0;
    c.gtk_button_set_label(@ptrCast(view.status.buttons[i]), &had.buf);
    var tip: [160:0]u8 = undefined;
    var ibuf: [64]u8 = undefined;
    const tab = view.active orelse return;
    const said = switch (part) {
        .place => "Go to a line",
        .indent => std.fmt.bufPrintSentinel(&tip, "Indentation: {s}", .{tab.file.language.indent.describe(&ibuf)}, 0) catch "Indentation",
        .encoding => "Encoding of the file",
        .line_ends => "Line ends: LF on Linux and macOS, CRLF on Windows",
        .language => "Language of the text",
        .wrap => "Wrap long lines, or not",
    };
    c.gtk_widget_set_tooltip_text(view.status.buttons[i], said.ptr);
}

fn onClicked(btn: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const view = cast.userData(EditorView, user);
    const tab = view.active orelse return;
    const tag = @intFromPtr(c.g_object_get_data(@ptrCast(@alignCast(btn)), "part") orelse return);
    const part: Part = @enumFromInt(tag - 1);
    switch (part) {
        .place => return view.menuAction(.goto_line),
        .language => return view.menuAction(.set_language),
        .wrap => return view.menuAction(.toggle_wrap),
        .indent, .encoding, .line_ends => {},
    }
    const root = classicmenu.Root.create(view.allocator) orelse return;
    const m = root.top();
    const indent = tab.file.language.indent;
    const width = if (indent.style == .spaces) indent.size else indent.tab_width;
    switch (part) {
        .indent => {
            choice(m, view, .indent_use_spaces, "Spaces", indent.style == .spaces);
            choice(m, view, .indent_use_tabs, "Tabs", indent.style != .spaces);
            const w = m.section();
            choice(w, view, .indent_width_2, "2 Wide", width == 2);
            choice(w, view, .indent_width_4, "4 Wide", width == 4);
            choice(w, view, .indent_width_8, "8 Wide", width == 8);
            choice(m.section(), view, .indent_auto, "As the File Has It", tab.file.language.override.isEmpty());
        },
        .encoding => {
            const now = tab.doc.encoding.encoding;
            choice(m, view, .encoding_utf8, "UTF-8", now == .utf8);
            choice(m, view, .encoding_utf16le, "UTF-16, Little-Endian (Windows)", now == .utf16le);
            choice(m, view, .encoding_utf16be, "UTF-16, Big-Endian", now == .utf16be);
        },
        .line_ends => {
            choice(m, view, .line_ends_lf, "LF (Linux, macOS)", tab.doc.line_ending == .lf);
            choice(m, view, .line_ends_crlf, "CRLF (Windows)", tab.doc.line_ending == .crlf);
        },
        .place, .language, .wrap => unreachable,
    }
    _ = appmenu.popupUnder(root, @ptrCast(@alignCast(btn)));
}

fn choice(m: classicmenu.Menu, view: *EditorView, cmd: ecmd.Command, label: [*:0]const u8, on: bool) void {
    editormenu.commandRow(m, view, cmd, .{ .label = label, .checked = on });
}

/// The commands behind the buttons. What changes the file and not the
/// text leaves the document unsaved, like an edit.
pub fn run(view: *EditorView, tab: *ETab, cmd: ecmd.Command) void {
    switch (cmd) {
        .set_language => return chooseLanguage(view),
        .line_ends_lf, .line_ends_crlf => {
            const want: @TypeOf(tab.doc.line_ending) = if (cmd == .line_ends_lf) .lf else .crlf;
            if (tab.doc.line_ending == want) return;
            tab.doc.line_ending = want;
        },
        .encoding_utf8, .encoding_utf16le, .encoding_utf16be => {
            const want: @TypeOf(tab.doc.encoding.encoding) = switch (cmd) {
                .encoding_utf16le => .utf16le,
                .encoding_utf16be => .utf16be,
                else => .utf8,
            };
            if (tab.doc.encoding.encoding == want) return;
            // Without its mark a UTF-16 file is read as something else.
            tab.doc.encoding = .{ .encoding = want, .bom = want != .utf8 };
        },
        else => return,
    }
    tab.doc.markUnsaved();
    // That moved the revision, which the colours are kept by.
    view.scheduleParse(tab);
    view.refresh(tab);
    tab.file.tellOthers(tab);
}

// ---- the language of a document ----------------------------------------

/// Rows of the dialog before the languages.
const AUTO = 0;
const PLAIN = 1;

const Pick = struct {
    allocator: std.mem.Allocator,
    dlg: *ev.DlgCtx,
    dialog: *c.AdwDialog,
    entry: *c.GtkWidget,
    list: *c.GtkListBox,
    langs: [LANGS]syntax.Lang,

    const LANGS = reflect.fields(syntax.Lang).len;

    fn name(self: *const Pick, row: usize) []const u8 {
        return switch (row) {
            AUTO => "Detect Automatically",
            PLAIN => "Plain Text",
            else => self.langs[row - 2].displayName(),
        };
    }
};

fn chooseLanguage(view: *EditorView) void {
    const parent = view.dialogParent() orelse return;
    const tab = view.active orelse return;
    const dlg = ev.DlgCtx.create(view, tab) orelse return;
    const pick = view.allocator.create(Pick) catch return dlg.destroy();
    const ld = listdialog.build(.{ .title = "Language", .width = 420, .height = 520, .search_placeholder = "Language of this document", .no_match = "Nothing matches" });
    pick.* = .{
        .allocator = view.allocator,
        .dlg = dlg,
        .dialog = ld.dialog,
        .entry = ld.search.?,
        .list = @ptrCast(@alignCast(ld.listbox)),
        .langs = undefined,
    };
    @memcpy(&pick.langs, std.enums.values(syntax.Lang));
    std.mem.sort(syntax.Lang, &pick.langs, {}, struct {
        fn lt(_: void, a: syntax.Lang, b: syntax.Lang) bool {
            return std.ascii.lessThanIgnoreCase(a.displayName(), b.displayName());
        }
    }.lt);
    c.g_object_set_data_full(@ptrCast(@alignCast(ld.dialog)), "sketerm-language", @ptrCast(pick), @ptrCast(&freePick));

    const now: usize = switch (tab.file.language.chosen) {
        .auto => AUTO,
        .lang => |l| if (l) |lang| 2 + std.mem.indexOfScalar(syntax.Lang, &pick.langs, lang).? else PLAIN,
    };
    for (0..Pick.LANGS + 2) |i| {
        var zbuf: [96:0]u8 = undefined;
        const text = if (i == AUTO and tab.file.language.lang != null and now == AUTO)
            std.fmt.bufPrintSentinel(&zbuf, "{s} ({s})", .{ pick.name(i), tab.file.language.lang.?.displayName() }, 0) catch continue
        else
            std.fmt.bufPrintSentinel(&zbuf, "{s}", .{pick.name(i)}, 0) catch continue;
        const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8);
        const label = c.gtk_label_new(text.ptr);
        c.gtk_label_set_xalign(@ptrCast(label), 0);
        c.gtk_widget_set_hexpand(label, 1);
        c.gtk_box_append(@ptrCast(row), label);
        if (i == now) c.gtk_box_append(@ptrCast(row), c.gtk_image_new_from_icon_name("object-select-symbolic"));
        inline for (.{ "margin-start", "margin-end" }) |side| c.g_object_set(@ptrCast(row), side, @as(c_int, 12), @as(?*anyopaque, null));
        inline for (.{ "margin-top", "margin-bottom" }) |side| c.g_object_set(@ptrCast(row), side, @as(c_int, 6), @as(?*anyopaque, null));
        c.gtk_list_box_append(pick.list, row);
    }
    c.gtk_list_box_set_filter_func(pick.list, @ptrCast(&onFilter), @ptrCast(pick), null);
    _ = c.g_signal_connect_data(pick.list, "row-activated", @ptrCast(&onLanguage), @ptrCast(pick), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(pick.entry, "changed", @ptrCast(&onLanguageTyped), @ptrCast(pick), null, c.G_CONNECT_DEFAULT);
    const keys = c.gtk_event_controller_key_new();
    c.gtk_event_controller_set_propagation_phase(@ptrCast(keys), c.GTK_PHASE_CAPTURE);
    _ = c.g_signal_connect_data(keys, "key-pressed", @ptrCast(&onLanguageKey), @ptrCast(pick), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(pick.entry, @ptrCast(keys));

    c.gtk_list_box_select_row(pick.list, c.gtk_list_box_get_row_at_index(pick.list, @intCast(now)));
    c.adw_dialog_set_child(ld.dialog, ld.root);
    _ = c.g_signal_connect_data(ld.dialog, "closed", @ptrCast(&render_kick.onDialogClosed), @ptrCast(parent), null, c.G_CONNECT_DEFAULT);
    c.adw_dialog_present(ld.dialog, parent);
    render_kick.dialogPresented(parent);
    c.adw_dialog_set_focus(ld.dialog, pick.entry);
    keyhold.untilFocused(pick.allocator, ld.dialog);
}

fn freePick(user: ?*anyopaque) callconv(.c) void {
    const pick = cast.userData(Pick, user);
    pick.dlg.destroy();
    pick.allocator.destroy(pick);
}

fn typed(pick: *Pick) []const u8 {
    return std.mem.trim(u8, cast.editableText(@as(*c.GtkEditable, @ptrCast(pick.entry))), " ");
}

fn onFilter(row: *c.GtkListBoxRow, user: ?*anyopaque) callconv(.c) c.gboolean {
    const pick = cast.userData(Pick, user);
    return @intFromBool(suggest.containsFold(pick.name(@intCast(c.gtk_list_box_row_get_index(row))), typed(pick)));
}

fn onLanguageTyped(_: *c.GtkEditable, user: ?*anyopaque) callconv(.c) void {
    const pick = cast.userData(Pick, user);
    c.gtk_list_box_invalidate_filter(pick.list);
    // Enter takes the name that starts with it, or else the first with
    // it anywhere: "c" is C and not "Detect Automatically".
    var best: ?usize = null;
    var best_score: f32 = 0;
    for (0..Pick.LANGS + 2) |i| {
        const text = pick.name(i);
        const score = suggest.matchScore(typed(pick), text) - @as(f32, @floatFromInt(@min(text.len, 90))) * 0.001;
        if (score > best_score) {
            best = i;
            best_score = score;
        }
    }
    selectRow(pick, best);
}

fn selectRow(pick: *Pick, at: ?usize) void {
    const i = at orelse return c.gtk_list_box_unselect_all(pick.list);
    const row = c.gtk_list_box_get_row_at_index(pick.list, @intCast(i));
    c.gtk_list_box_select_row(pick.list, row);
    // Focus brings it into view.
    _ = c.gtk_widget_grab_focus(@ptrCast(row));
    _ = c.gtk_widget_grab_focus(pick.entry);
    c.gtk_editable_set_position(@ptrCast(pick.entry), -1);
}

fn onLanguageKey(_: *c.GtkEventControllerKey, keyval: c_uint, _: c_uint, _: c.GdkModifierType, user: ?*anyopaque) callconv(.c) c.gboolean {
    const pick = cast.userData(Pick, user);
    const selected = c.gtk_list_box_get_selected_row(pick.list);
    switch (keyval) {
        c.GDK_KEY_Return, c.GDK_KEY_KP_Enter => if (selected != null) onLanguage(pick.list, selected, user),
        c.GDK_KEY_Escape => c.adw_dialog_force_close(pick.dialog),
        c.GDK_KEY_Up, c.GDK_KEY_Down => {
            const by: i32 = if (keyval == c.GDK_KEY_Up) -1 else 1;
            var i: i32 = if (selected != null) c.gtk_list_box_row_get_index(selected) + by else 0;
            while (c.gtk_list_box_get_row_at_index(pick.list, i)) |row| : (i += by) {
                if (i < 0) break;
                if (c.gtk_widget_get_child_visible(@ptrCast(row)) == 0) continue;
                selectRow(pick, @intCast(i));
                break;
            }
        },
        else => return 0,
    }
    return 1;
}

fn onLanguage(_: *c.GtkListBox, row: *c.GtkListBoxRow, user: ?*anyopaque) callconv(.c) void {
    const pick = cast.userData(Pick, user);
    const i: usize = @intCast(c.gtk_list_box_row_get_index(row));
    const to = pick.dlg.resolve();
    const lang: ?syntax.Lang = if (i > PLAIN) pick.langs[i - 2] else null;
    // `pick` may be gone after this.
    c.adw_dialog_force_close(pick.dialog);
    const t = to orelse return;
    t.tab.file.language.chosen = if (i == AUTO) .auto else .{ .lang = lang };
    t.view.languageChanged(t.tab);
    t.view.focusFace();
}
