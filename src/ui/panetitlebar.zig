//! The per-pane title bar (Terminator-style) as state: the widgets
//! `Pane.init` builds and the visibility / active bookkeeping that
//! used to be eleven `titlebar_*` fields on Pane.
//!
//! The bar sits above the GLArea inside the pane's wrapper box. Its
//! label follows on_title (OSC 0/1/2); active / inactive colouring is
//! the CSS classes "sketerm-titlebar-active" / "-inactive" plus the
//! Window-level provider that supplies the rgba values from
//! Config.title_*_* (`winconfig.refreshTitlebarCss`).

const std = @import("std");
const c = @import("../c.zig").c;
const agentbadge = @import("agentbadge.zig");
const hosts = @import("../machines/hosts.zig");
const strz = @import("../util/strz.zig");

/// Names the computer of a pane whose session runs on another one: a server
/// icon and the name, in the bar's own two colours swapped
/// (`winconfig.refreshTitlebarCss`).
pub const HostBadge = struct {
    /// Comes and goes with the name. It is around `label` for the popover of
    /// a click (`hostpop.zig`), which takes over nothing from the label then:
    /// its font and colours, its clicks and its tooltip.
    root: *c.GtkWidget,
    label: *c.GtkWidget,
    name: *c.GtkLabel,
    whole: [256]u8 = undefined,
    whole_len: usize = 0,
    at: [512]u8 = undefined,
    at_len: usize = 0,

    /// The longest name shown whole, in characters.
    const NAME_CHARS = 20;

    pub fn build() HostBadge {
        const root = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0).?;
        c.gtk_widget_set_valign(root, c.GTK_ALIGN_CENTER);
        c.gtk_widget_set_visible(root, 0);
        const label = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0).?;
        c.gtk_widget_add_css_class(label, "sketerm-titlebar-host");
        c.gtk_box_append(@ptrCast(root), label);
        c.gtk_box_append(@ptrCast(label), c.gtk_image_new_from_icon_name("network-server-symbolic"));
        const name = c.gtk_label_new("").?;
        // In a pane too narrow for that it loses more of its middle.
        c.gtk_label_set_ellipsize(@ptrCast(name), c.PANGO_ELLIPSIZE_MIDDLE);
        c.gtk_box_append(@ptrCast(label), name);
        return .{ .root = root, .label = label, .name = @ptrCast(name) };
    }

    /// @param at where sketerm connected to.
    pub fn set(self: *HostBadge, name: []const u8, at: []const u8) void {
        const whole = strz.clipUtf8(name, self.whole.len);
        @memcpy(self.whole[0..whole.len], whole);
        self.whole_len = whole.len;
        const to = strz.clipUtf8(at, self.at.len);
        @memcpy(self.at[0..to.len], to);
        self.at_len = to.len;

        var buf: [1024:0]u8 = undefined;
        var short: [4 * NAME_CHARS]u8 = undefined;
        const name_z = std.fmt.bufPrintSentinel(&buf, "{s}", .{hosts.shortName(&short, whole, NAME_CHARS)}, 0) catch return;
        // A label that is set is measured again, whatever it said before.
        if (std.mem.orderZ(u8, c.gtk_label_get_text(self.name), name_z.ptr) != .eq)
            c.gtk_label_set_text(self.name, name_z.ptr);
        const same = std.mem.eql(u8, whole, to);
        const tip = std.fmt.bufPrintSentinel(&buf, "{s}{s}{s}", .{ whole, if (same) "" else "\n", if (same) "" else to }, 0) catch return;
        const before = c.gtk_widget_get_tooltip_text(self.label);
        if (before != null and std.mem.orderZ(u8, before, tip.ptr) == .eq) return;
        // It is off while the popover is open, and a new text turns it on.
        const off = before != null and c.gtk_widget_get_has_tooltip(self.label) == 0;
        c.gtk_widget_set_tooltip_text(self.label, tip.ptr);
        if (off) c.gtk_widget_set_has_tooltip(self.label, 0);
    }

    pub fn wholeName(self: *const HostBadge) []const u8 {
        return self.whole[0..self.whole_len];
    }

    /// Where sketerm connected to.
    pub fn address(self: *const HostBadge) []const u8 {
        return self.at[0..self.at_len];
    }
};

pub const Titlebar = struct {
    box: ?*c.GtkWidget = null,
    label: ?*c.GtkLabel = null,
    /// The computer the session runs on, when that is another one.
    host: ?HostBadge = null,
    /// The session runs on another computer: the bar shows whatever the
    /// config says.
    away: bool = false,
    /// What is on screen now: `config_visible or auto or away`.
    visible: bool = false,
    active: bool = false,
    /// Baseline visibility pushed by the Window (config show_titlebar).
    /// The effective state ORs in `auto`, so session activity can
    /// surface the bar on panes that keep it hidden otherwise.
    config_visible: bool = false,
    /// Activity wants the titlebar shown: floating app windows, a
    /// view-only lease, an attached assistant, or sub-agents running
    /// for an assistant in this session. Replaces the old
    /// "App window open — click to raise" banner.
    auto: bool = false,
    /// Per-window taskbar buttons for the session's floating app
    /// windows, inside the titlebar.
    apps_box: ?*c.GtkWidget = null,
    /// True while `apps_box` has at least one button.
    apps_shown: bool = false,
    /// Lease/roster chip: "AI attached" / "View only — holder".
    chip: ?*c.GtkWidget = null,
    chip_label: ?*c.GtkLabel = null,
    take_btn: ?*c.GtkWidget = null,
    /// The sub-agents of the MCP servers running in this pane's session
    /// (`agentbadge.Chip`, fed by `assistants.zig`). A sibling of the
    /// lease chip, never its text: the two answer different questions
    /// and both can be true at once.
    agents: ?agentbadge.Chip = null,

    /// Set the config-driven baseline (see `config_visible`).
    pub fn setConfigVisible(self: *Titlebar, visible: bool) void {
        self.config_visible = visible;
        self.applyVisibility();
    }

    pub fn applyVisibility(self: *Titlebar) void {
        const tb = self.box orelse return;
        const effective = self.config_visible or self.auto or self.away;
        if (self.visible == effective) return;
        self.visible = effective;
        c.gtk_widget_set_visible(tb, if (effective) 1 else 0);
    }

    /// The whole name of the computer the bar names now, "" when it names none.
    pub fn shownHost(self: *const Titlebar) []const u8 {
        const badge = if (self.host) |*b| b else return "";
        if (!self.visible or c.gtk_widget_get_visible(badge.root) == 0) return "";
        return badge.wholeName();
    }

    /// Toggle the active / inactive CSS class.
    pub fn setActive(self: *Titlebar, active: bool) void {
        const tb = self.box orelse return;
        if (self.active == active) return;
        self.active = active;
        if (active) {
            c.gtk_widget_remove_css_class(tb, "sketerm-titlebar-inactive");
            c.gtk_widget_add_css_class(tb, "sketerm-titlebar-active");
        } else {
            c.gtk_widget_remove_css_class(tb, "sketerm-titlebar-active");
            c.gtk_widget_add_css_class(tb, "sketerm-titlebar-inactive");
        }
    }
};
