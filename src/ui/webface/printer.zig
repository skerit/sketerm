//! Print a web page on paper. The desktop's own dialog asks for the printer
//! and the paper first, then the engine lays the page out for that paper in a
//! PDF nobody else can read, and the PDF goes to the printer. Split out of
//! `webface.zig` like its neighbour `print.zig`, which saves a PDF.
//!
//! A `Job` is alive from the dialog to the printer, and longer than the tab
//! it came from; each callback looks the tab up by its view.

const std = @import("std");
const c = @import("../../c.zig").c;
const cast = @import("../../util/cast.zig");
const proto = @import("../../web/protocol.zig");
const host_mod = @import("../webface.zig");
const WebFace = host_mod.WebFace;

const Job = struct {
    allocator: std.mem.Allocator,
    view: u32,
    dialog: *c.GtkPrintDialog,
    /// What was chosen, once it was.
    setup: ?*c.GtkPrintSetup = null,
    /// The PDF, in a folder of its own.
    dir: [64:0]u8 = undefined,
    path: [80:0]u8 = undefined,
    has_dir: bool = false,

    fn destroy(self: *Job) void {
        if (self.setup) |s| c.gtk_print_setup_unref(s);
        c.g_object_unref(@ptrCast(self.dialog));
        if (self.has_dir) {
            _ = c.unlink(&self.path);
            _ = c.rmdir(&self.dir);
        }
        self.allocator.destroy(self);
    }

    fn face(self: *const Job) ?*WebFace {
        const f = host_mod.findFaceGlobal(self.view) orelse return null;
        return if (f.widgets_dead) null else f;
    }

    fn say(self: *const Job, text: []const u8) void {
        if (self.face()) |f| f.toast(text);
    }

    fn pathSlice(self: *const Job) []const u8 {
        return std.mem.sliceTo(&self.path, 0);
    }
};

/// Jobs waiting for their PDF. The engine answers with its path alone.
var waiting: std.ArrayList(*Job) = .empty;

/// Why this page cannot go to a printer, or null when it can.
pub fn refusal(self: *const WebFace) ?[]const u8 {
    if (self.printRefusal()) |why| return why;
    if (self.cl.isRemote()) return "This page runs on another computer. Save it as a PDF here, and print that.";
    return null;
}

pub fn canPrint(self: *const WebFace) bool {
    return refusal(self) == null;
}

pub fn printPage(self: *WebFace) void {
    if (refusal(self)) |why| return self.toast(why);
    const win = self.ownerWindow() orelse return;
    const job = self.allocator.create(Job) catch return;
    job.* = .{
        .allocator = self.allocator,
        .view = self.view,
        .dialog = c.gtk_print_dialog_new() orelse return self.allocator.destroy(job),
    };
    c.gtk_print_dialog_set_title(job.dialog, "Print");
    prepare(job.dialog, self);
    c.gtk_print_dialog_setup(job.dialog, @ptrCast(win.app_window), null, @ptrCast(&onSetup), job);
}

/// What was chosen last, for the next time.
var last: ?*c.GtkPrintSetup = null;

/// Start with the last printer and paper, and give a printer that is a file
/// the page's name instead of "output".
fn prepare(dialog: *c.GtkPrintDialog, self: *WebFace) void {
    const before = if (last) |s| c.gtk_print_setup_get_print_settings(s) else null;
    if (last) |s| if (c.gtk_print_setup_get_page_setup(s)) |paper| c.gtk_print_dialog_set_page_setup(dialog, paper);
    const settings = (if (before) |b| c.gtk_print_settings_copy(b) else c.gtk_print_settings_new()) orelse return;
    defer c.g_object_unref(@ptrCast(settings));
    // A whole path, of the page before.
    c.gtk_print_settings_unset(settings, c.GTK_PRINT_SETTINGS_OUTPUT_URI);
    var buf: [160]u8 = undefined;
    const name = self.suggestedPdfName(buf[0 .. buf.len - 1]);
    buf[name.len - ".pdf".len] = 0;
    c.gtk_print_settings_set(settings, c.GTK_PRINT_SETTINGS_OUTPUT_BASENAME, &buf);
    c.gtk_print_dialog_set_print_settings(dialog, settings);
}

/// Printer and paper were chosen, or the dialog was closed.
fn onSetup(_: ?*c.GObject, result: ?*c.GAsyncResult, user: ?*anyopaque) callconv(.c) void {
    const job = cast.userData(Job, user);
    var err: ?*c.GError = null;
    job.setup = c.gtk_print_dialog_setup_finish(job.dialog, result, @ptrCast(&err)) orelse {
        defer job.destroy();
        return failed(job, err, "The print dialog could not be shown.");
    };
    if (last) |s| c.gtk_print_setup_unref(s);
    last = c.gtk_print_setup_ref(job.setup);
    const self = job.face() orelse return job.destroy();
    if (refusal(self)) |why| {
        self.toast(why);
        return job.destroy();
    }
    layOut(job, self) catch {
        self.toast("Could not lay the page out for printing.");
        job.destroy();
    };
}

fn layOut(job: *Job, self: *WebFace) !void {
    _ = std.fmt.bufPrintSentinel(&job.dir, "/tmp/sketerm-print-XXXXXX", .{}, 0) catch unreachable;
    if (c.mkdtemp(&job.dir) == null) return error.NoFolder;
    job.has_dir = true;
    _ = std.fmt.bufPrintSentinel(&job.path, "{s}/page.pdf", .{std.mem.sliceTo(&job.dir, 0)}, 0) catch unreachable;
    try waiting.append(job.allocator, job);
    const sheet = paperOf(job.setup.?);
    self.cl.post(proto.PrintPdf{
        .view = self.view,
        .flags = proto.print_flag_background,
        .paper = @intFromEnum(proto.Paper.default),
        .path = job.pathSlice(),
        .sheet_w = sheet.w,
        .sheet_h = sheet.h,
    });
}

const Sheet = struct { w: u16 = 0, h: u16 = 0 };

/// The paper as it lies in the printer's hands: turned for landscape. Tenths
/// of a millimetre, 0 when the dialog did not say.
fn paperOf(setup: *c.GtkPrintSetup) Sheet {
    const page = c.gtk_print_setup_get_page_setup(setup) orelse return .{};
    return .{
        .w = tenths(c.gtk_page_setup_get_paper_width(page, c.GTK_UNIT_MM)),
        .h = tenths(c.gtk_page_setup_get_paper_height(page, c.GTK_UNIT_MM)),
    };
}

fn tenths(mm: f64) u16 {
    return if (mm >= 10 and mm <= 6000) @intFromFloat(@round(mm * 10)) else 0;
}

/// The engine is done with a PDF.
/// @return whether it was one for the printer.
pub fn onPdf(ev: proto.EvPrintPdfDone) bool {
    const i = for (waiting.items, 0..) |job, i| {
        if (std.mem.eql(u8, job.pathSlice(), ev.path)) break i;
    } else return false;
    const job = waiting.swapRemove(i);
    if (waiting.items.len == 0) waiting.clearAndFree(job.allocator);
    if (ev.ok == 0) {
        job.say("Could not lay the page out for printing.");
        job.destroy();
        return true;
    }
    const file = c.g_file_new_for_path(&job.path);
    defer c.g_object_unref(file);
    const win: ?*c.GtkWindow = if (job.face()) |f| if (f.ownerWindow()) |w| @ptrCast(w.app_window) else null else null;
    c.gtk_print_dialog_print_file(job.dialog, win, job.setup, file, null, @ptrCast(&onPrinted), job);
    return true;
}

fn onPrinted(_: ?*c.GObject, result: ?*c.GAsyncResult, user: ?*anyopaque) callconv(.c) void {
    const job = cast.userData(Job, user);
    defer job.destroy();
    var err: ?*c.GError = null;
    if (c.gtk_print_dialog_print_file_finish(job.dialog, result, @ptrCast(&err)) == 0)
        return failed(job, err, "The page was not printed.");
    job.say("The page went to the printer.");
}

/// Say what went wrong, unless its user closed the dialog. Frees `err`.
fn failed(job: *const Job, err: ?*c.GError, text: []const u8) void {
    const e = err orelse return job.say(text);
    defer c.g_error_free(e);
    if (c.g_error_matches(e, c.gtk_dialog_error_quark(), c.GTK_DIALOG_ERROR_DISMISSED) != 0) return;
    var buf: [400]u8 = undefined;
    job.say(std.fmt.bufPrint(&buf, "{s} {s}", .{ text, std.mem.span(e.*.message) }) catch text);
}

/// The helper is gone, and with it every PDF it was to make.
pub fn engineLost(cl: *const host_mod.Client) void {
    for (cl.faces.items) |f| viewGone(f);
}

/// No PDF comes from this view any more: it closes, or its helper is gone.
pub fn viewGone(self: *const WebFace) void {
    var i: usize = 0;
    while (i < waiting.items.len) {
        const job = waiting.items[i];
        if (job.view != self.view) {
            i += 1;
            continue;
        }
        _ = waiting.swapRemove(i);
        job.say("Could not lay the page out for printing.");
        job.destroy();
    }
    if (waiting.items.len == 0) waiting.clearAndFree(self.allocator);
}

test "printer: a sheet in tenths of a millimetre, or none" {
    const t = std.testing;
    try t.expectEqual(@as(u16, 2100), tenths(210));
    try t.expectEqual(@as(u16, 2159), tenths(215.9));
    for ([_]f64{ 0, -1, 1e9 }) |mm| try t.expectEqual(@as(u16, 0), tenths(mm));
}
