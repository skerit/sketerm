//! The shared shape of the modal list pickers: an AdwDialog holding a
//! 12px-margin column with an optional search entry, an optional header
//! label, and a `boxed-list` GtkListBox in a vertically expanding
//! scroller. The command palette, the saved-panel picker and the
//! cross-session search had each hand-built it; they differ only in
//! title, size, placeholder and what extra chrome they append.
//!
//! Lifetime: `build` deliberately connects NOTHING. A picker's context
//! is owned by the "closed" handler's GDestroyNotify (CLAUDE.md
//! mechanism 1) and that decision stays with the caller, which knows
//! what its context owns and in what order its handlers must run. A
//! builder that connected "closed" itself would be a second owner of
//! one allocation.

const std = @import("std");
const c = @import("../c.zig").c;

pub const Spec = struct {
    title: [*:0]const u8,
    /// AdwDialog content size; the dialog is not resizable by the user.
    width: c_int,
    height: c_int,
    /// Search entry above the list; null for a picker with no filter.
    search_placeholder: ?[*:0]const u8 = null,
    /// In the list while none of its rows shows.
    no_match: ?[*:0]const u8 = null,
    /// Dim caption between the search entry and the list.
    header: ?[*:0]const u8 = null,
};

/// The dialog around a list of the caller's own kind.
pub const Frame = struct {
    dialog: *c.AdwDialog,
    root: *c.GtkWidget,
    search: ?*c.GtkWidget,
};

/// The widgets a caller has to keep hold of. `root` is the column the
/// list sits in, exposed so a picker can append its own chrome (a
/// status row, a button bar) BELOW the list.
pub const ListDialog = struct {
    dialog: *c.AdwDialog,
    root: *c.GtkWidget,
    search: ?*c.GtkWidget,
    listbox: *c.GtkWidget,
};

/// Build the dialog and its column; the caller connects its handlers,
/// fills the list and presents.
pub fn build(spec: Spec) ListDialog {
    const listbox = c.gtk_list_box_new();
    c.gtk_list_box_set_selection_mode(@ptrCast(@alignCast(listbox)), c.GTK_SELECTION_BROWSE);
    c.gtk_widget_add_css_class(listbox, "boxed-list");
    if (spec.no_match) |text| {
        const none = c.gtk_label_new(text);
        c.gtk_widget_add_css_class(none, "dim-label");
        c.gtk_widget_set_margin_top(none, 18);
        c.gtk_widget_set_margin_bottom(none, 18);
        c.gtk_list_box_set_placeholder(@ptrCast(@alignCast(listbox)), none);
    }
    const f = frame(spec, listbox.?);
    return .{ .dialog = f.dialog, .root = f.root, .search = f.search, .listbox = listbox.? };
}

/// The same dialog around `list`, for a picker with too many rows to
/// have a widget for each. `no_match` is the caller's to show.
pub fn frame(spec: Spec, list: *c.GtkWidget) Frame {
    // AdwDialog: handles modality, Escape, centring on the parent.
    const dialog = c.adw_dialog_new();
    c.adw_dialog_set_title(dialog, spec.title);
    c.adw_dialog_set_content_width(dialog, spec.width);
    c.adw_dialog_set_content_height(dialog, spec.height);

    const root = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_widget_set_margin_start(root, 12);
    c.gtk_widget_set_margin_end(root, 12);
    c.gtk_widget_set_margin_top(root, 12);
    c.gtk_widget_set_margin_bottom(root, 12);

    var search: ?*c.GtkWidget = null;
    if (spec.search_placeholder) |placeholder| {
        const entry = c.gtk_search_entry_new();
        c.gtk_widget_set_hexpand(entry, 1);
        c.gtk_search_entry_set_placeholder_text(@ptrCast(@alignCast(entry)), placeholder);
        c.gtk_widget_set_margin_bottom(entry, 8);
        c.gtk_box_append(@ptrCast(root), entry);
        search = entry;
    }

    if (spec.header) |text| {
        const label = c.gtk_label_new(text);
        c.gtk_label_set_xalign(@ptrCast(label), 0);
        c.gtk_widget_add_css_class(label, "dim-label");
        c.gtk_widget_set_margin_bottom(label, 8);
        c.gtk_box_append(@ptrCast(root), label);
    }

    const scrolled = c.gtk_scrolled_window_new();
    c.gtk_widget_set_vexpand(scrolled, 1);
    c.gtk_scrolled_window_set_policy(@ptrCast(@alignCast(scrolled)), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_child(@ptrCast(@alignCast(scrolled)), list);
    c.gtk_box_append(@ptrCast(root), scrolled);

    return .{
        .dialog = @ptrCast(@alignCast(dialog)),
        .root = root.?,
        .search = search,
    };
}

/// Put a letter in `entry` by hand while its dialog is not on screen
/// yet: GTK gives a text field no keys before it is mapped, and Enter
/// would then run a row for only half of what was typed.
pub fn typeEarly(entry: *c.GtkWidget, keyval: c_uint, state: c.GdkModifierType) bool {
    if (c.gtk_widget_get_mapped(entry) != 0) return false;
    if (state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SUPER_MASK | c.GDK_META_MASK) != 0) return false;
    const letter = c.gdk_keyval_to_unicode(keyval);
    if (letter < ' ' or letter == 0x7f) return false;
    var utf8: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(@intCast(letter), &utf8) catch return false;
    var at: c_int = -1;
    c.gtk_editable_insert_text(@ptrCast(entry), &utf8, len, &at);
    c.gtk_editable_set_position(@ptrCast(entry), -1);
    return true;
}
