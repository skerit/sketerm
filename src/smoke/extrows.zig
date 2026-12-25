//! smoke-e2e stage: the rows of the Browser Extensions window that add one
//! open their chooser. A click on either once ended the whole program.

const std = @import("std");
const appdrive = @import("../ipc/appdrive.zig");
const clock = @import("../util/clock.zig");
const ctlsock = @import("ctlsock.zig");
const patience = @import("patience.zig");

/// `findWord` is the rig's OCR: the centre of a word on a window.
pub fn run(allocator: std.mem.Allocator, app: *appdrive.App, win: u32, sock: [:0]const u8, findWord: anytype) ?[]const u8 {
    _ = app.waitIdle(300, 5_000);
    // "Load Unpacked..." and "Load Extension File...".
    for ([_][]const u8{ "Unpacked", "File" }) |word| {
        const at = findWord(allocator, app, win, word, 15_000) orelse return "the Browser Extensions window shows no row to load one with";
        app.click(win, at.x, at.y, 1) catch return "clicking a row of the Browser Extensions window failed";
        const chooser = titled(app, "Select an ", 15_000);
        const answer = ctlsock.roundtrip(allocator, app, sock, "{\"cmd\":\"list\"}\n") orelse
            return "the program was gone after a click on a row of the Browser Extensions window";
        allocator.free(answer);
        const id = chooser orelse return "a row of the Browser Extensions window opened no file chooser";
        app.closeWindow(id) catch return "closing the file chooser failed";
        const gone_by = clock.nowMs() + patience.wait(5_000);
        while (app.winById(id) != null) : (_ = app.pumpOnce(100))
            if (clock.nowMs() >= gone_by) return "the file chooser did not close";
    }
    return null;
}

fn titled(app: *appdrive.App, start: []const u8, ms: i64) ?u32 {
    const deadline = clock.nowMs() + patience.wait(ms);
    while (clock.nowMs() < deadline and !app.exited) : (_ = app.pumpOnce(100)) {
        for (app.windows.items) |w| if (w.title) |title| {
            if (std.mem.startsWith(u8, title, start)) return w.id;
        };
    }
    return null;
}
