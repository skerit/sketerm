//! What a session is called, all of it on one card: its name, the title of
//! its pane and what its assistant works on, to be changed right there, and
//! beside them what others make of it: the alias other assistants know that
//! one by, the title its program writes, its note and what it is at.
//!
//! The card is a part of what a click on a pane's computer label shows
//! (`hostpop.zig`), and a popover of its own over a pane without such a label
//! (`open`). The facts of the assistant come with the list of sessions its
//! computer sends over the connection the pane has (`machinewatch.glance`),
//! so looking costs no login; the rest the pane knows itself.
//!
//! The widgets own the `Section`; a pane is only ever named by its id.

const std = @import("std");
const c = @import("../c.zig").c;
const a11y = @import("../a11y/atspi.zig");
const cast = @import("../util/cast.zig");
const clock = @import("../util/clock.zig");
const hostpop = @import("hostpop.zig");
const machineparts = @import("machineparts.zig");
const machinewatch = @import("machinewatch.zig");
const peermail = @import("../mux/peermail.zig");
const remotectl = @import("remotectl.zig");
const strz = @import("../util/strz.zig");
const window = @import("window.zig");
const Pane = @import("pane.zig").Pane;
const Window = window.Window;
const setText = machineparts.setText;

const SECTION = "sketerm-names";

/// What a person can change here.
const Kind = enum {
    name,
    title,
    subject,

    fn label(self: Kind) [*:0]const u8 {
        return switch (self) {
            .name => "Session",
            .title => "Pane title",
            .subject => "Subject",
        };
    }

    fn spoken(self: Kind) [*:0]const u8 {
        return switch (self) {
            .name => "Session name",
            .title => "Pane title",
            .subject => "Subject",
        };
    }

    fn hint(self: Kind) [*:0]const u8 {
        return switch (self) {
            .name => "Session name",
            .title => "Only here, for you",
            .subject => "What its assistant works on",
        };
    }
};

const Field = struct {
    row: *c.GtkWidget,
    entry: *c.GtkWidget,
    /// Why what is typed was not taken, below it.
    wrong: *c.GtkWidget,
    /// What it was last filled with. Another text in it is being typed, and
    /// nothing that comes in replaces that.
    filled: std.ArrayList(u8) = .empty,
    /// Asked for, and not seen to be so yet.
    saving: bool = false,
};

/// Something that is only told; its row comes and goes with it.
const Fact = struct {
    row: *c.GtkWidget,
    value: *c.GtkWidget,

    fn tell(self: Fact, text: []const u8) void {
        setText(self.value, text);
        c.gtk_widget_set_visible(self.row, @intFromBool(text.len > 0));
    }
};

pub const Section = struct {
    gpa: std.mem.Allocator,
    pane: u32,
    root: *c.GtkWidget,
    fields: std.EnumArray(Kind, Field),
    alias: Fact,
    program: Fact,
    note: Fact,
    state: Fact,
    /// The spec to ask, when nobody else on this popover does.
    asks: ?[]u8 = null,
    /// The entry changes because this fills it.
    filling: bool = false,

    /// The part for `pane`, whose first column is as wide as `column`'s.
    /// Null when there is no memory for it.
    pub fn build(pane: *Pane, column: ?*c.GtkSizeGroup) ?*Section {
        const gpa = pane.allocator;
        const self = gpa.create(Section) catch return null;
        const root = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4).?;
        self.* = .{
            .gpa = gpa,
            .pane = pane.id,
            .root = root,
            .fields = undefined,
            .alias = undefined,
            .program = undefined,
            .note = undefined,
            .state = undefined,
        };
        for (std.enums.values(Kind)) |kind| self.fields.set(kind, self.addField(kind, column));
        self.alias = addFact(root, "Alias", column);
        self.program = addFact(root, "Program", column);
        self.state = addFact(root, "State", column);
        self.note = addFact(root, "Note", column);
        c.gtk_label_set_ellipsize(@ptrCast(self.note.value), c.PANGO_ELLIPSIZE_NONE);
        c.gtk_label_set_wrap(@ptrCast(self.note.value), 1);
        c.gtk_label_set_wrap_mode(@ptrCast(self.note.value), c.PANGO_WRAP_WORD_CHAR);
        c.g_object_set_data_full(@ptrCast(root), SECTION, @ptrCast(self), &free);
        connect(root, "map", &onMap, self);
        connect(root, "unmap", &onUnmap, self);
        return self;
    }

    fn free(user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(Section, user);
        if (live == self) live = null;
        for (&self.fields.values) |*f| f.filled.deinit(self.gpa);
        if (self.asks) |spec| self.gpa.free(spec);
        self.gpa.destroy(self);
    }

    fn addField(self: *Section, kind: Kind, column: ?*c.GtkSizeGroup) Field {
        const row = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2).?;
        const line = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0).?;
        c.gtk_box_append(@ptrCast(line), machineparts.factName(kind.label(), column));
        const entry: *c.GtkWidget = @ptrCast(c.gtk_entry_new());
        c.gtk_entry_set_placeholder_text(@ptrCast(entry), kind.hint());
        a11y.setLabel(entry, kind.spoken());
        c.gtk_widget_set_hexpand(entry, 1);
        // As wide as there is room, whatever is in it.
        c.gtk_editable_set_width_chars(@ptrCast(entry), 1);
        c.gtk_box_append(@ptrCast(line), entry);
        c.gtk_box_append(@ptrCast(row), line);
        const wrong = machineparts.wrapped();
        c.gtk_widget_remove_css_class(wrong, "dim-label");
        c.gtk_widget_add_css_class(wrong, "error");
        c.gtk_widget_set_visible(wrong, 0);
        c.gtk_box_append(@ptrCast(row), wrong);
        c.gtk_box_append(@ptrCast(self.root), row);
        connect(entry, "activate", &onEnter, self);
        connect(entry, "changed", &onTyped, self);
        return .{ .row = row, .entry = entry, .wrong = wrong };
    }

    /// Say everything as it is now.
    pub fn sync(self: *Section) void {
        const ref = remotectl.livePaneById(self.pane) orelse return;
        const term = ref.pane.terminal;
        const remote = term.remote orelse return;
        const known = ref.pane.knownNames();
        self.fill(.name, remote.session);
        // It ends with its pane, so no command that takes a name is for it.
        const own = ref.pane.canAct(.mux_rename);
        const name = self.fields.getPtr(.name).entry;
        c.gtk_widget_set_sensitive(name, @intFromBool(own));
        c.gtk_widget_set_tooltip_text(name, if (own) null else "This session ends with its pane, so sketerm names it. A pane title is yours to give.");
        self.fill(.title, known.title);
        c.gtk_widget_set_visible(self.fields.getPtr(.subject).row, @intFromBool(term.sessionPeer() != null));
        self.fill(.subject, known.subject);
        self.program.tell(known.program);

        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const found = (machinewatch.rowOf(arena, self.pane) catch null) orelse {
            for ([_]Fact{ self.alias, self.state, self.note }) |f| f.tell("");
            return;
        };
        self.alias.tell(found.row.alias);
        self.state.tell(found.row.mood);
        self.note.tell(noteText(arena, found.row.note, found.row.note_age_ms) catch "");
    }

    /// Put `value` in, unless somebody is typing something else there.
    fn fill(self: *Section, kind: Kind, value: []const u8) void {
        const f = self.fields.getPtr(kind);
        const text = cast.editableText(f.entry);
        const same = std.mem.eql(u8, text, value);
        if (!same and !std.mem.eql(u8, text, f.filled.items)) return;
        f.filled.clearRetainingCapacity();
        f.filled.appendSlice(self.gpa, value) catch return;
        if (!same) self.write(f, value);
        if (f.saving) {
            f.saving = false;
            c.gtk_entry_set_icon_from_icon_name(@ptrCast(f.entry), c.GTK_ENTRY_ICON_SECONDARY, "object-select-symbolic");
        }
    }

    fn write(self: *Section, f: *const Field, value: []const u8) void {
        var buf: [600:0]u8 = undefined;
        self.filling = true;
        defer self.filling = false;
        c.gtk_editable_set_text(@ptrCast(f.entry), strz.copyZ(&buf, strz.clipUtf8(value, buf.len - 1)));
    }

    fn kindOf(self: *Section, entry: *c.GtkWidget) ?Kind {
        for (std.enums.values(Kind)) |kind| if (self.fields.getPtr(kind).entry == entry) return kind;
        return null;
    }

    fn complain(self: *Section, kind: Kind, why: []const u8) void {
        const f = self.fields.getPtr(kind);
        f.saving = false;
        machineparts.setTextOrHide(f.wrong, why);
        if (why.len > 0) c.gtk_widget_add_css_class(f.entry, "error") else c.gtk_widget_remove_css_class(f.entry, "error");
    }

    /// Take what is typed for `kind`.
    fn save(self: *Section, kind: Kind) void {
        const ref = remotectl.livePaneById(self.pane) orelse return;
        const pane = ref.pane;
        const f = self.fields.getPtr(kind);
        // The text of the entry goes when it is written.
        var typed: [600]u8 = undefined;
        const all = cast.editableText(f.entry);
        const raw = std.mem.trim(u8, all, " \t");
        const text = typed[0..@min(raw.len, typed.len)];
        @memcpy(text, raw[0..text.len]);
        // Written, it would put the caret first.
        if (all.len != text.len) self.write(f, text);
        self.complain(kind, "");
        const is = switch (kind) {
            .name => if (pane.terminal.remote) |r| r.session else "",
            .title => pane.knownNames().title,
            .subject => pane.knownNames().subject,
        };
        if (!std.mem.eql(u8, text, is)) switch (kind) {
            .name => {
                if (text.len == 0 or text.len > NAME_MAX) return self.complain(kind, NAME_RULE);
                if (!pane.terminal.renameSession(text)) return self.complain(kind, NOT_NOW);
            },
            .title => {
                if (text.len == 0) pane.unlockTitle() else pane.lockTitle(text);
                if (window.tabPageForPane(ref.win, pane)) |page| window.syncSessionTitles(ref.win, page);
            },
            .subject => {
                peermail.checkSubject(text) catch |e| return self.complain(kind, switch (e) {
                    error.SubjectTooLong => std.fmt.comptimePrint("It is too long: {d} characters at most.", .{peermail.SUBJECT_MAX}),
                    error.SubjectNotText => "It can only be one line of text.",
                });
                if (!pane.terminal.setPeerSubject(text)) return self.complain(kind, NOT_NOW);
            },
        };
        f.saving = true;
        self.sync();
    }

    /// Ready to type: the first name that can be changed.
    fn focus(self: *Section) void {
        const first: Kind = if (c.gtk_widget_get_sensitive(self.fields.getPtr(.name).entry) != 0) .name else .title;
        _ = c.gtk_widget_grab_focus(self.fields.getPtr(first).entry);
    }
};

const NAME_MAX = 64;
const NAME_RULE = std.fmt.comptimePrint("A session needs a name of at most {d} characters.", .{NAME_MAX});
const NOT_NOW = "Its computer cannot be asked now.";

/// The one on screen.
var live: ?*Section = null;

/// One of the names of `pane` moved.
pub fn changed(pane: u32) void {
    if (live) |s| if (s.pane == pane) s.sync();
}

/// Its computer said something new.
fn answered() void {
    if (live) |s| s.sync();
}

/// The daemon did not rename the session of `pane`.
/// @return whether a card said so at the field.
pub fn refused(pane: u32, why: []const u8) bool {
    const s = live orelse return false;
    if (s.pane != pane) return false;
    s.complain(.name, inWords(why));
    return true;
}

/// What a daemon answers to a rename, for a person.
pub fn inWords(why: []const u8) []const u8 {
    if (std.mem.indexOf(u8, why, "already exists") != null) return "Another session on that computer has this name.";
    if (std.mem.indexOf(u8, why, "1-64") != null) return NAME_RULE;
    return why;
}

/// "landing M015 (5 minutes ago)"; without the time from an older daemon.
fn noteText(arena: std.mem.Allocator, note: []const u8, age_ms: ?i64) error{OutOfMemory}![]const u8 {
    if (note.len == 0) return "";
    const age = age_ms orelse return note;
    if (age < 60_000) return std.fmt.allocPrint(arena, "{s} (just now)", .{note});
    var buf: [48]u8 = undefined;
    return std.fmt.allocPrint(arena, "{s} ({s} ago)", .{ note, clock.span(&buf, age, .long) });
}

/// Show the card of `pane`: below its computer's label where it has one, else
/// at the top of the pane.
pub fn open(win: *Window, pane: *Pane) void {
    _ = win;
    const remote = pane.terminal.remote orelse return;
    if (pane.titlebar.host) |*badge| if (c.gtk_widget_get_mapped(badge.label) != 0) {
        hostpop.open(pane, badge.root, badge.label);
        if (live) |s| s.focus();
        return;
    };
    const whats = c.gtk_size_group_new(c.GTK_SIZE_GROUP_HORIZONTAL);
    defer c.g_object_unref(@ptrCast(whats));
    const section = Section.build(pane, whats) orelse return;
    section.asks = section.gpa.dupe(u8, remote.host orelse "") catch null;
    machineparts.installCss(section.root);
    c.gtk_widget_add_css_class(section.root, "sketerm-machines");
    c.gtk_widget_set_size_request(section.root, hostpop.WIDTH, -1);
    inline for (.{ "start", "end", "top", "bottom" }) |side| @field(c, "gtk_widget_set_margin_" ++ side)(section.root, 6);
    const pop = c.gtk_popover_new().?;
    c.gtk_popover_set_child(@ptrCast(pop), section.root);
    const over = pane.widget();
    window.parentManualPopover(pop, over);
    const at: c.GdkRectangle = .{ .x = @divFloor(c.gtk_widget_get_width(over), 2), .y = 1, .width = 1, .height = 1 };
    c.gtk_popover_set_pointing_to(@ptrCast(pop), &at);
    section.sync();
    c.gtk_popover_popup(@ptrCast(pop));
    section.focus();
}

fn addFact(into: *c.GtkWidget, what: [*:0]const u8, column: ?*c.GtkSizeGroup) Fact {
    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0).?;
    const name = machineparts.factName(what, column);
    c.gtk_widget_set_valign(name, c.GTK_ALIGN_START);
    c.gtk_box_append(@ptrCast(row), name);
    const value = machineparts.newLabel(null);
    machineparts.narrow(value);
    c.gtk_label_set_selectable(@ptrCast(value), 1);
    // It would take the focus, and with it all of its text as selected.
    c.gtk_widget_set_focusable(value, 0);
    c.gtk_box_append(@ptrCast(row), value);
    c.gtk_widget_set_visible(row, 0);
    c.gtk_box_append(@ptrCast(into), row);
    return .{ .row = row, .value = value };
}

fn connect(obj: *c.GtkWidget, signal: [*:0]const u8, handler: anytype, user: *Section) void {
    _ = c.g_signal_connect_data(@ptrCast(obj), signal, @ptrCast(handler), @ptrCast(user), null, c.G_CONNECT_DEFAULT);
}

fn onMap(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Section, user);
    live = self;
    if (self.asks) |spec| machinewatch.glance(spec, &answered);
    self.sync();
}

fn onUnmap(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Section, user);
    if (live != self) return;
    live = null;
    if (self.asks != null) machinewatch.unglance();
}

fn onEnter(entry: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Section, user);
    self.save(self.kindOf(entry) orelse return);
}

/// What was said of the text before is not about this one.
fn onTyped(entry: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Section, user);
    if (self.filling) return;
    self.complain(self.kindOf(entry) orelse return, "");
    c.gtk_entry_set_icon_from_icon_name(@ptrCast(entry), c.GTK_ENTRY_ICON_SECONDARY, null);
}

/// What is on screen, for the control command.
pub const Shown = struct {
    pane: u32,
    name: []const u8,
    /// Whether the name can be changed here.
    renames: bool,
    title: []const u8,
    /// Null without an assistant.
    subject: ?[]const u8,
    alias: []const u8,
    program: []const u8,
    state: []const u8,
    note: []const u8,
    /// Why something typed was not taken.
    wrong: []const u8,
};

pub fn shown(arena: std.mem.Allocator) error{OutOfMemory}!?Shown {
    const s = live orelse return null;
    const Read = struct {
        fn entry(a: std.mem.Allocator, f: *const Field) error{OutOfMemory}![]const u8 {
            return a.dupe(u8, cast.editableText(f.entry));
        }
        fn label(l: *c.GtkWidget) []const u8 {
            return if (c.gtk_widget_get_visible(l) != 0) std.mem.span(c.gtk_label_get_text(@ptrCast(l))) else "";
        }
    };
    const subject = s.fields.getPtr(.subject);
    return .{
        .pane = s.pane,
        .name = try Read.entry(arena, s.fields.getPtr(.name)),
        .renames = c.gtk_widget_get_sensitive(s.fields.getPtr(.name).entry) != 0,
        .title = try Read.entry(arena, s.fields.getPtr(.title)),
        .subject = if (c.gtk_widget_get_visible(subject.row) != 0) try Read.entry(arena, subject) else null,
        .alias = std.mem.span(c.gtk_label_get_text(@ptrCast(s.alias.value))),
        .program = std.mem.span(c.gtk_label_get_text(@ptrCast(s.program.value))),
        .state = std.mem.span(c.gtk_label_get_text(@ptrCast(s.state.value))),
        .note = std.mem.span(c.gtk_label_get_text(@ptrCast(s.note.value))),
        .wrong = for (&s.fields.values) |*f| {
            const why = Read.label(f.wrong);
            if (why.len > 0) break why;
        } else "",
    };
}

test "what a daemon says of a rename reads as a sentence, and what is new to us as it is" {
    const t = std.testing;
    try t.expectEqualStrings("Another session on that computer has this name.", inWords("session name already exists"));
    try t.expectEqualStrings(NAME_RULE, inWords("rename needs a name (1-64 chars)"));
    try t.expectEqualStrings("no such session", inWords("no such session"));
}

test "a note tells its age, unless its daemon does not" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try t.expectEqualStrings("landing M015 (5 minutes ago)", try noteText(a, "landing M015", 5 * 60_000));
    try t.expectEqualStrings("landing M015 (just now)", try noteText(a, "landing M015", 400));
    try t.expectEqualStrings("landing M015", try noteText(a, "landing M015", null));
    try t.expectEqualStrings("", try noteText(a, "", 5));
}
