//! The Preferences window's frame: the pages in a sidebar by their full
//! names, and one search over the settings of all of them.
//!
//! It replaced AdwPreferencesWindow, whose page switcher sits in a bar
//! under the window once the pages do not fit its header: nine names cut
//! down to "Pro…", "App…", "Col…".
//!
//! The search hides what does not match in the pages themselves, so a
//! setting is changed where it was found, with its group around it. It
//! reads the widgets on every keystroke and remembers nothing but a mark
//! on what it hid: pages rebuild their groups while the window is open.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const iconload = @import("iconload.zig");

const HIDDEN_KEY = "sketerm-prefs-search-hidden";
const EMPTY = "sketerm-no-match";

/// Below this the sidebar and the page take turns.
const COLLAPSE_AT = "max-width: 620px";

pub const Shell = struct {
    allocator: std.mem.Allocator,
    window: *c.GtkWidget,
    split: *c.AdwNavigationSplitView,
    list: *c.GtkListBox,
    search: *c.GtkWidget,
    stack: *c.GtkStack,
    content: *c.AdwNavigationPage,
    toasts: *c.AdwToastOverlay,
    pages: std.ArrayList(Page) = .empty,

    const Page = struct { page: *c.AdwPreferencesPage, row: *c.GtkListBoxRow };

    /// Build the empty window. Its finalization frees the shell, which is
    /// after every handler below could last run.
    pub fn create(allocator: std.mem.Allocator, subtitle: [*:0]const u8) !*Shell {
        const self = try allocator.create(Shell);
        const window: *c.GtkWidget = @ptrCast(@alignCast(c.adw_window_new()));
        c.gtk_window_set_default_size(@ptrCast(window), 900, 680);
        c.gtk_widget_set_size_request(window, 340, 300);

        const list = c.gtk_list_box_new().?;
        c.gtk_widget_add_css_class(list, "navigation-sidebar");
        c.gtk_list_box_set_selection_mode(@ptrCast(@alignCast(list)), c.GTK_SELECTION_BROWSE);
        const search = c.gtk_search_entry_new().?;
        c.gtk_search_entry_set_placeholder_text(@ptrCast(@alignCast(search)), "Search settings");
        c.gtk_widget_set_margin_start(search, 8);
        c.gtk_widget_set_margin_end(search, 8);
        c.gtk_widget_set_margin_top(search, 6);
        c.gtk_widget_set_margin_bottom(search, 6);
        // Typing anywhere but in a field searches.
        c.gtk_search_entry_set_key_capture_widget(@ptrCast(@alignCast(search)), window);

        const side_scroll = c.gtk_scrolled_window_new().?;
        c.gtk_scrolled_window_set_policy(@ptrCast(side_scroll), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
        c.gtk_scrolled_window_set_child(@ptrCast(side_scroll), list);
        const side_header = c.adw_header_bar_new().?;
        c.adw_header_bar_set_title_widget(@ptrCast(@alignCast(side_header)), c.adw_window_title_new("Preferences", subtitle));
        const side = c.adw_toolbar_view_new().?;
        c.adw_toolbar_view_add_top_bar(@ptrCast(side), side_header);
        c.adw_toolbar_view_add_top_bar(@ptrCast(side), search);
        c.adw_toolbar_view_set_content(@ptrCast(side), side_scroll);

        const stack = c.gtk_stack_new().?;
        c.gtk_stack_set_vhomogeneous(@ptrCast(@alignCast(stack)), 0);
        const none = c.adw_status_page_new().?;
        iconload.setStatusIcon(none, "edit-find-symbolic");
        c.adw_status_page_set_title(@ptrCast(@alignCast(none)), "No Settings Found");
        c.adw_status_page_set_description(@ptrCast(@alignCast(none)), "Try another word.");
        _ = c.gtk_stack_add_named(@ptrCast(@alignCast(stack)), none, EMPTY);
        const toasts = c.adw_toast_overlay_new().?;
        c.adw_toast_overlay_set_child(@ptrCast(@alignCast(toasts)), stack);
        const main = c.adw_toolbar_view_new().?;
        c.adw_toolbar_view_add_top_bar(@ptrCast(main), c.adw_header_bar_new());
        c.adw_toolbar_view_set_content(@ptrCast(main), toasts);

        const split = c.adw_navigation_split_view_new().?;
        const content = c.adw_navigation_page_new(main, "Preferences").?;
        c.adw_navigation_split_view_set_sidebar(@ptrCast(@alignCast(split)), c.adw_navigation_page_new(side, "Preferences"));
        c.adw_navigation_split_view_set_content(@ptrCast(@alignCast(split)), content);
        c.adw_navigation_split_view_set_min_sidebar_width(@ptrCast(@alignCast(split)), 200);
        c.adw_navigation_split_view_set_max_sidebar_width(@ptrCast(@alignCast(split)), 260);
        c.adw_window_set_content(@ptrCast(window), split);
        if (c.adw_breakpoint_condition_parse(COLLAPSE_AT)) |cond| {
            if (c.adw_breakpoint_new(cond)) |point| {
                var on: c.GValue = std.mem.zeroes(c.GValue);
                _ = c.g_value_init(&on, c.G_TYPE_BOOLEAN);
                c.g_value_set_boolean(&on, 1);
                c.adw_breakpoint_add_setter(point, @ptrCast(@alignCast(split)), "collapsed", &on);
                c.g_value_unset(&on);
                c.adw_window_add_breakpoint(@ptrCast(window), point);
            }
        }

        self.* = .{
            .allocator = allocator,
            .window = window,
            .split = @ptrCast(@alignCast(split)),
            .list = @ptrCast(@alignCast(list)),
            .search = search,
            .stack = @ptrCast(@alignCast(stack)),
            .content = @ptrCast(@alignCast(content)),
            .toasts = @ptrCast(@alignCast(toasts)),
        };
        c.g_object_set_data_full(@ptrCast(window), "sketerm-prefs-shell", @ptrCast(self), @ptrCast(&free));

        _ = c.g_signal_connect_data(list, "row-selected", @ptrCast(&onRowSelected), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        // A click on the row that is already selected opens its page too,
        // which is how a narrow window gets back to it.
        _ = c.g_signal_connect_data(list, "row-activated", @ptrCast(&onRowActivated), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(search, "changed", @ptrCast(&onSearch), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(search, "stop-search", @ptrCast(&onStopSearch), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(search, "search-started", @ptrCast(&onSearchStarted), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        const keys = c.gtk_event_controller_key_new();
        _ = c.g_signal_connect_data(keys, "key-pressed", @ptrCast(&onKey), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(window, @ptrCast(keys));
        const space = c.gtk_event_controller_key_new();
        c.gtk_event_controller_set_propagation_phase(@ptrCast(space), c.GTK_PHASE_CAPTURE);
        _ = c.g_signal_connect_data(space, "key-pressed", @ptrCast(&onSpace), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(window, @ptrCast(space));
        return self;
    }

    fn free(user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(Shell, user);
        self.pages.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Append a page, listed under its own title and icon.
    pub fn add(self: *Shell, page: *c.AdwPreferencesPage) void {
        const box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 10).?;
        if (c.adw_preferences_page_get_icon_name(page)) |icon|
            c.gtk_box_append(@ptrCast(box), iconload.newImageIcon(self.window, icon, iconload.NORMAL_PX));
        const label = c.gtk_label_new(c.adw_preferences_page_get_title(page)).?;
        c.gtk_label_set_xalign(@ptrCast(@alignCast(label)), 0);
        c.gtk_box_append(@ptrCast(box), label);
        const row = c.gtk_list_box_row_new().?;
        c.gtk_list_box_row_set_child(@ptrCast(@alignCast(row)), box);
        self.pages.append(self.allocator, .{ .page = page, .row = @ptrCast(@alignCast(row)) }) catch {
            // Never shown, so nobody else will take its floating reference.
            _ = c.g_object_ref_sink(@as(?*anyopaque, @ptrCast(row)));
            c.g_object_unref(@as(?*anyopaque, @ptrCast(row)));
            return;
        };
        showWholeValues(@ptrCast(@alignCast(page)));
        _ = c.gtk_stack_add_child(self.stack, @ptrCast(@alignCast(page)));
        c.gtk_list_box_append(self.list, row);
    }

    /// Open the page at `index`, the first when there is none.
    pub fn select(self: *Shell, index: usize) void {
        if (self.pages.items.len == 0) return;
        const at = if (index < self.pages.items.len) index else 0;
        c.gtk_list_box_select_row(self.list, self.pages.items[at].row);
    }

    /// `select` in a window somebody may be searching in: the search kept
    /// only the pages it found something on.
    pub fn goTo(self: *Shell, index: usize) void {
        c.gtk_editable_set_text(@ptrCast(@alignCast(self.search)), "");
        self.select(index);
    }

    pub fn selected(self: *Shell) usize {
        const row = c.gtk_list_box_get_selected_row(self.list) orelse return 0;
        return @intCast(@max(0, c.gtk_list_box_row_get_index(row)));
    }

    pub fn toast(self: *Shell, text: [*:0]const u8, seconds: c.guint) void {
        const t = c.adw_toast_new(text);
        c.adw_toast_set_timeout(t, seconds);
        c.adw_toast_overlay_add_toast(self.toasts, t);
    }

    fn show(self: *Shell, row: *c.GtkListBoxRow) void {
        for (self.pages.items) |p| if (p.row == row) {
            c.gtk_stack_set_visible_child(self.stack, @ptrCast(@alignCast(p.page)));
            c.adw_navigation_page_set_title(self.content, c.adw_preferences_page_get_title(p.page));
            return;
        };
    }

    /// Empty a search first, then close the window.
    fn escape(self: *Shell) void {
        if (cast.editableText(self.search).len > 0) {
            c.gtk_editable_set_text(@ptrCast(@alignCast(self.search)), "");
        } else c.gtk_window_close(@ptrCast(self.window));
    }

    fn query(self: *Shell) []const u8 {
        return std.mem.trim(u8, cast.editableText(self.search), " \t");
    }

    fn applySearch(self: *Shell) void {
        const text = self.query();
        const current = c.gtk_list_box_get_selected_row(self.list);
        var first: ?*c.GtkListBoxRow = null;
        var keep = false;
        for (self.pages.items) |p| {
            const title = std.mem.span(@as([*:0]const u8, c.adw_preferences_page_get_title(p.page) orelse ""));
            const hits = filter(@ptrCast(@alignCast(p.page)), text, &.{title});
            const shown = text.len == 0 or hits > 0;
            c.gtk_widget_set_visible(@ptrCast(@alignCast(p.row)), @intFromBool(shown));
            if (!shown) continue;
            if (first == null) first = p.row;
            if (p.row == current) keep = true;
        }
        if (first == null) {
            c.gtk_stack_set_visible_child_name(self.stack, EMPTY);
            c.adw_navigation_page_set_title(self.content, "Search");
            return;
        }
        // Leaving "No Settings Found" for the page that is still selected
        // changes no selection, so show it here.
        const target = if (keep) current.? else first.?;
        if (target == current) self.show(target) else c.gtk_list_box_select_row(self.list, target);
    }
};

/// A chosen value longer than this is shortened after all.
const VALUE_CHARS = 28;

/// Let every choice row below `widget` show its chosen value whole.
/// libadwaita lets that label shrink to a few letters, and a long
/// description beside it then takes the room ("Af…").
fn showWholeValues(widget: *c.GtkWidget) void {
    var child = c.gtk_widget_get_first_child(widget);
    while (child) |w| : (child = c.gtk_widget_get_next_sibling(w)) {
        if (!isA(w, c.adw_combo_row_get_type())) {
            showWholeValues(w);
            continue;
        }
        const row: *c.AdwComboRow = @ptrCast(@alignCast(w));
        const factory = c.gtk_signal_list_item_factory_new() orelse continue;
        defer c.g_object_unref(factory);
        _ = c.g_signal_connect_data(factory, "setup", @ptrCast(&onValueSetup), null, null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(factory, "bind", @ptrCast(&onValueBind), null, null, c.G_CONNECT_DEFAULT);
        // The list that opens keeps libadwaita's own rows, with the tick.
        c.adw_combo_row_set_list_factory(row, c.adw_combo_row_get_factory(row));
        c.adw_combo_row_set_factory(row, factory);
    }
}

fn onValueSetup(_: *c.GtkSignalListItemFactory, item: *c.GtkListItem, _: ?*anyopaque) callconv(.c) void {
    const label = c.gtk_label_new(null).?;
    c.gtk_label_set_xalign(@ptrCast(@alignCast(label)), 1);
    c.gtk_label_set_ellipsize(@ptrCast(@alignCast(label)), c.PANGO_ELLIPSIZE_END);
    c.gtk_list_item_set_child(item, label);
}

fn onValueBind(_: *c.GtkSignalListItemFactory, item: *c.GtkListItem, _: ?*anyopaque) callconv(.c) void {
    const label: *c.GtkLabel = @ptrCast(@alignCast(c.gtk_list_item_get_child(item) orelse return));
    const value = c.gtk_string_object_get_string(@ptrCast(@alignCast(c.gtk_list_item_get_item(item) orelse return)));
    c.gtk_label_set_text(label, value);
    const len = c.g_utf8_strlen(value, -1);
    // Only a value over the limit may shrink, and then no further than it.
    c.gtk_label_set_ellipsize(label, if (len > VALUE_CHARS) c.PANGO_ELLIPSIZE_END else c.PANGO_ELLIPSIZE_NONE);
    c.gtk_label_set_width_chars(label, if (len > VALUE_CHARS) VALUE_CHARS else -1);
    c.gtk_label_set_max_width_chars(label, VALUE_CHARS);
}

/// Show below `widget` only the settings that match every word of
/// `text`. A word matches in a setting's own labels or in what stands
/// above it (`above`: the page's title, then its group's).
/// @return how many settings matched.
fn filter(widget: *c.GtkWidget, text: []const u8, above: []const []const u8) usize {
    var hits: usize = 0;
    var child = c.gtk_widget_get_first_child(widget);
    while (child) |w| : (child = c.gtk_widget_get_next_sibling(w)) {
        if (isA(w, c.adw_preferences_row_get_type())) {
            const match = matches(w, text, above);
            setHidden(w, !match);
            if (match) hits += 1;
        } else if (isA(w, c.adw_preferences_group_get_type())) {
            const title = std.mem.span(@as([*:0]const u8, c.adw_preferences_group_get_title(@ptrCast(@alignCast(w))) orelse ""));
            const n = filter(w, text, &.{ above[0], title });
            setHidden(w, n == 0 and text.len > 0);
            hits += n;
        } else {
            hits += filter(w, text, above);
        }
    }
    return hits;
}

fn matches(row: *c.GtkWidget, text: []const u8, above: []const []const u8) bool {
    var words = std.mem.tokenizeAny(u8, text, " \t");
    while (words.next()) |word| {
        const outside = for (above) |a| {
            if (std.ascii.findIgnoreCase(a, word) != null) break true;
        } else false;
        if (!outside and !labelsHave(row, word)) return false;
    }
    return true;
}

fn labelsHave(widget: *c.GtkWidget, word: []const u8) bool {
    if (isA(widget, c.gtk_label_get_type())) {
        const label = std.mem.span(@as([*:0]const u8, c.gtk_label_get_text(@ptrCast(@alignCast(widget))) orelse ""));
        if (std.ascii.findIgnoreCase(label, word) != null) return true;
    }
    var child = c.gtk_widget_get_first_child(widget);
    while (child) |w| : (child = c.gtk_widget_get_next_sibling(w)) if (labelsHave(w, word)) return true;
    return false;
}

/// Hide a widget for the search, or show it again if the search hid it:
/// one a page keeps hidden for its own reasons stays that way.
fn setHidden(w: *c.GtkWidget, hide: bool) void {
    const obj: *c.GObject = @ptrCast(@alignCast(w));
    const marked = c.g_object_get_data(obj, HIDDEN_KEY) != null;
    if (hide and !marked and c.gtk_widget_get_visible(w) != 0) {
        c.g_object_set_data(obj, HIDDEN_KEY, @ptrCast(w));
        c.gtk_widget_set_visible(w, 0);
    } else if (!hide and marked) {
        c.g_object_set_data(obj, HIDDEN_KEY, null);
        c.gtk_widget_set_visible(w, 1);
    }
}

fn isA(w: *c.GtkWidget, t: c.GType) bool {
    return c.g_type_check_instance_is_a(@ptrCast(@alignCast(w)), t) != 0;
}

fn onRowSelected(_: *c.GtkListBox, row: ?*c.GtkListBoxRow, user: ?*anyopaque) callconv(.c) void {
    cast.userData(Shell, user).show(row orelse return);
}

fn onRowActivated(_: *c.GtkListBox, row: ?*c.GtkListBoxRow, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Shell, user);
    self.show(row orelse return);
    c.adw_navigation_split_view_set_show_content(self.split, 1);
}

fn onSearch(_: *c.GtkSearchEntry, user: ?*anyopaque) callconv(.c) void {
    cast.userData(Shell, user).applySearch();
}

fn onStopSearch(_: *c.GtkSearchEntry, user: ?*anyopaque) callconv(.c) void {
    cast.userData(Shell, user).escape();
}

/// Typing outside the field put its first letter there: the rest of the
/// editing keys belong there too.
fn onSearchStarted(entry: *c.GtkSearchEntry, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Shell, user);
    c.adw_navigation_split_view_set_show_content(self.split, 0);
    _ = c.gtk_widget_grab_focus(@ptrCast(@alignCast(entry)));
    c.gtk_editable_set_position(@ptrCast(@alignCast(entry)), -1);
}

/// Space on a setting works it. The search would take it otherwise, as it
/// takes any letter typed outside a field.
fn onSpace(_: *c.GtkEventControllerKey, keyval: c_uint, _: c_uint, mods: c.GdkModifierType, user: ?*anyopaque) callconv(.c) c.gboolean {
    if (keyval != c.GDK_KEY_space and keyval != c.GDK_KEY_KP_Space) return 0;
    if (mods & c.gtk_accelerator_get_default_mod_mask() != 0) return 0;
    const focus = c.gtk_window_get_focus(@ptrCast(cast.userData(Shell, user).window)) orelse return 0;
    if (!isA(focus, c.gtk_list_box_row_get_type())) return 0;
    _ = c.gtk_widget_activate(focus);
    return 1;
}

fn onKey(_: *c.GtkEventControllerKey, keyval: c_uint, _: c_uint, mods: c.GdkModifierType, user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(Shell, user);
    if (keyval == c.GDK_KEY_Escape) {
        self.escape();
        return 1;
    }
    if (mods & c.GDK_CONTROL_MASK != 0 and (keyval == c.GDK_KEY_f or keyval == c.GDK_KEY_F)) {
        c.adw_navigation_split_view_set_show_content(self.split, 0);
        _ = c.gtk_widget_grab_focus(self.search);
        return 1;
    }
    return 0;
}
