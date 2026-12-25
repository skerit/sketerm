//! Session-level protocol tests driven by an in-process scripted
//! server: bytes the Session emits are decoded here, and canned replies
//! are fed straight back into `Session.feed`. No process, no pipe, no
//! GTK — so the whole lifecycle, capability negotiation, staleness and
//! cancellation surface is covered in `zig build test-core`.

const std = @import("std");
const testing = std.testing;
const rpc = @import("rpc.zig");
const session = @import("session.zig");
const Session = session.Session;
const docsync = @import("docsync.zig");

/// Collects everything the session hands back so a test can assert on
/// it, and decodes the session's outbound frames.
const Recorder = struct {
    alloc: std.mem.Allocator,
    responses: std.ArrayList(struct { req: session.Request, ok: bool, text: []u8 }) = .empty,
    notifications: std.ArrayList([]u8) = .empty,
    states: std.ArrayList(session.State) = .empty,
    /// `workspace/applyEdit` payloads the server pushed at us.
    applied: std.ArrayList([]u8) = .empty,

    fn deinit(self: *Recorder) void {
        for (self.responses.items) |r| self.alloc.free(r.text);
        self.responses.deinit(self.alloc);
        for (self.notifications.items) |n| self.alloc.free(n);
        self.notifications.deinit(self.alloc);
        for (self.applied.items) |a| self.alloc.free(a);
        self.applied.deinit(self.alloc);
        self.states.deinit(self.alloc);
    }

    fn handler(self: *Recorder) session.Handler {
        return .{
            .ctx = self,
            .on_response = onResponse,
            .on_notification = onNotification,
            .on_state = onState,
            .on_apply_edit = onApplyEdit,
        };
    }

    fn onApplyEdit(ctx: *anyopaque, params: std.json.Value) bool {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        var w: std.Io.Writer.Allocating = .init(self.alloc);
        defer w.deinit();
        std.json.Stringify.value(params, .{}, &w.writer) catch return false;
        const txt = self.alloc.dupe(u8, w.written()) catch return false;
        self.applied.append(self.alloc, txt) catch {
            self.alloc.free(txt);
            return false;
        };
        return true;
    }

    fn onResponse(ctx: *anyopaque, req: session.Request, env: rpc.Envelope) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        var buf: std.ArrayList(u8) = .empty;
        if (env.has_error) {
            buf.appendSlice(self.alloc, env.err_message) catch {};
        } else {
            var w: std.Io.Writer.Allocating = .init(self.alloc);
            defer w.deinit();
            std.json.Stringify.value(env.result, .{}, &w.writer) catch {};
            buf.appendSlice(self.alloc, w.written()) catch {};
        }
        const text = buf.toOwnedSlice(self.alloc) catch return;
        self.responses.append(self.alloc, .{ .req = req, .ok = !env.has_error, .text = text }) catch {};
    }

    fn onNotification(ctx: *anyopaque, method: []const u8, params: std.json.Value) void {
        _ = params;
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        const dup = self.alloc.dupe(u8, method) catch return;
        self.notifications.append(self.alloc, dup) catch self.alloc.free(dup);
    }

    fn onState(ctx: *anyopaque, state: session.State) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.states.append(self.alloc, state) catch {};
    }
};

/// One decoded outbound message.
const Sent = struct {
    parsed: std.json.Parsed(std.json.Value),

    fn deinit(self: *Sent) void {
        self.parsed.deinit();
    }
    fn method(self: *const Sent) []const u8 {
        const m = self.parsed.value.object.get("method") orelse return "";
        return switch (m) {
            .string => |s| s,
            else => "",
        };
    }
    fn id(self: *const Sent) ?i64 {
        const v = self.parsed.value.object.get("id") orelse return null;
        return switch (v) {
            .integer => |i| i,
            else => null,
        };
    }
    fn params(self: *const Sent) std.json.Value {
        return self.parsed.value.object.get("params") orelse .null;
    }
};

/// Decode and CONSUME everything the session queued for the server.
fn drain(alloc: std.mem.Allocator, s: *Session, out: *std.ArrayList(Sent)) !void {
    var r = rpc.Reader{};
    defer r.deinit(alloc);
    try r.feed(alloc, s.out.items);
    s.out.clearRetainingCapacity();
    while (try r.next()) |body| {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        try out.append(alloc, .{ .parsed = parsed });
    }
}

fn freeSent(alloc: std.mem.Allocator, list: *std.ArrayList(Sent)) void {
    for (list.items) |*s| s.deinit();
    list.deinit(alloc);
}

const FULL_CAPS =
    \\{"positionEncoding":"utf-16","capabilities":{
    \\"textDocumentSync":{"openClose":true,"change":2,"save":{"includeText":false}},
    \\"completionProvider":{"resolveProvider":true,"triggerCharacters":[".",":"]},
    \\"hoverProvider":true,"definitionProvider":true,"declarationProvider":true,
    \\"typeDefinitionProvider":true,"referencesProvider":true,
    \\"documentSymbolProvider":true,"workspaceSymbolProvider":true,
    \\"renameProvider":{"prepareProvider":false},
    \\"documentFormattingProvider":true,"documentRangeFormattingProvider":true,
    \\"signatureHelpProvider":{"triggerCharacters":["(","<"],"retriggerCharacters":[","]},
    \\"codeActionProvider":{"resolveProvider":true},
    \\"inlayHintProvider":{"resolveProvider":false},
    \\"semanticTokensProvider":{"legend":{"tokenTypes":["namespace","type","function"],"tokenModifiers":["static"]},"full":{"delta":true},"range":true}}}
;

/// A session with a recorder behind it and the messages it sent.
const Fixture = struct {
    alloc: std.mem.Allocator = testing.allocator,
    rec: Recorder,
    s: Session,
    sent: std.ArrayList(Sent) = .empty,

    fn open() !*Fixture {
        const self = try testing.allocator.create(Fixture);
        self.* = .{ .rec = .{ .alloc = testing.allocator }, .s = undefined };
        self.s = Session.init(self.alloc, self.rec.handler());
        return self;
    }

    /// Answered `initialize` with `result`; "initialized" is still to be drained.
    fn answered(result: []const u8) !*Fixture {
        const self = try open();
        errdefer self.close();
        self.s.start("", 1, "", "");
        _ = try self.drainSent();
        try self.answer(1, result);
        return self;
    }

    /// Ready, with every capability and nothing left to send.
    fn ready() !*Fixture {
        const self = try answered(FULL_CAPS);
        self.s.out.clearRetainingCapacity();
        return self;
    }

    fn close(self: *Fixture) void {
        freeSent(self.alloc, &self.sent);
        self.s.deinit();
        self.rec.deinit();
        testing.allocator.destroy(self);
    }

    /// Decode and CONSUME everything queued for the server.
    ///
    /// The batch is owned by the fixture, so a second call FREES what the
    /// first returned: read one batch out before draining again.
    fn drainSent(self: *Fixture) !*std.ArrayList(Sent) {
        for (self.sent.items) |*m| m.deinit();
        self.sent.clearRetainingCapacity();
        try drain(self.alloc, &self.s, &self.sent);
        return &self.sent;
    }

    fn feed(self: *Fixture, body: []const u8) !void {
        const framed = try rpc.frame(self.alloc, body);
        defer self.alloc.free(framed);
        self.s.feed(framed);
    }

    fn answer(self: *Fixture, id: i64, result: []const u8) !void {
        const body = try std.fmt.allocPrint(self.alloc, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ id, result });
        defer self.alloc.free(body);
        try self.feed(body);
    }
};

test "session: initialize handshake reaches ready and sends initialized" {
    const fx = try Fixture.answered(FULL_CAPS);
    defer fx.close();
    try testing.expectEqual(session.State.ready, fx.s.state);
    const sent = try fx.drainSent();
    try testing.expectEqualStrings("initialized", sent.items[0].method());
    try testing.expectEqual(session.State.initializing, fx.rec.states.items[0]);
    try testing.expectEqual(session.State.ready, fx.rec.states.items[1]);
}

test "session: a non-positive client pid initializes with processId null" {
    // The remote transport passes 0: our pid means nothing on the
    // server's host, and servers that watch processId (clangd) exit
    // when the advertised pid does not exist there.
    const fx = try Fixture.open();
    defer fx.close();
    fx.s.start("file:///proj", 0, "", "");
    const sent = try fx.drainSent();
    try testing.expectEqualStrings("initialize", sent.items[0].method());
    const pid_field = sent.items[0].params().object.get("processId") orelse return error.TestExpectedField;
    try testing.expect(pid_field == .null);
}

/// Encoding and kind of sync, every capability that is on, then the trigger characters and the token legend.
fn printCaps(out: *std.Io.Writer, caps: *const session.Caps) !void {
    try out.print("{t} {t}", .{ caps.encoding, caps.sync });
    inline for (@import("../util/reflect.zig").fields(session.Caps)) |field| {
        if (field.type == bool and @field(caps, field.name)) try out.writeAll(" " ++ field.name);
    }
    for ([_]struct { []const u8, *const fn (*const session.Caps, u8) bool }{
        .{ " complete:", session.Caps.isTrigger },
        .{ " sign:", session.Caps.isSignatureTrigger },
        .{ " sign again:", session.Caps.isSignatureRetrigger },
    }) |set| {
        const name, const has = set;
        var first = true;
        for (0..128) |ch| if (has(caps, @intCast(ch))) {
            if (first) try out.writeAll(name);
            first = false;
            try out.writeByte(@intCast(ch));
        };
    }
    for (caps.token_types.types.items, 0..) |_, i| try out.print(" type:{s}", .{caps.token_types.name(@intCast(i))});
    for (caps.token_types.modifiers.items, 0..) |_, i| try out.print(" modifier:{s}", .{caps.token_types.modName(@intCast(i))});
}

test "session: what a server offers is what is on" {
    const cases = [_][2][]const u8{
        .{
            FULL_CAPS,
            "utf16 incremental open_close save_notify completion completion_resolve hover definition declaration type_definition" ++
                " references document_symbol workspace_symbol rename formatting range_formatting signature_help code_action" ++
                " code_action_resolve inlay_hint semantic_tokens semantic_tokens_delta semantic_tokens_range" ++
                " complete:.: sign:(< sign again:, type:namespace type:type type:function modifier:static",
        },
        .{
            \\{"capabilities":{}}
            ,
            "utf16 none",
        },
        .{
            \\{"positionEncoding":"utf-8","capabilities":{}}
            ,
            "utf8 none",
        },
        .{
            \\{"capabilities":{"textDocumentSync":1}}
            ,
            "utf16 full open_close",
        },
        .{
            \\{"capabilities":{"inlayHintProvider":true}}
            ,
            "utf16 none inlay_hint",
        },
        .{
            \\{"capabilities":{"inlayHintProvider":{"resolveProvider":true}}}
            ,
            "utf16 none inlay_hint inlay_hint_resolve",
        },
        // Tokens of a range only: still a provider, and its legend is needed.
        .{
            \\{"capabilities":{"semanticTokensProvider":{"legend":{"tokenTypes":["type"],"tokenModifiers":["readonly"]},"range":true}}}
            ,
            "utf16 none semantic_tokens_range type:type modifier:readonly",
        },
        .{
            \\{"capabilities":{"semanticTokensProvider":{"legend":{"tokenTypes":["type"]},"range":{}}}}
            ,
            "utf16 none semantic_tokens_range type:type",
        },
        .{
            \\{"capabilities":{"semanticTokensProvider":{"legend":{"tokenTypes":["type"]},"range":false}}}
            ,
            "utf16 none",
        },
    };
    for (cases) |case| {
        const fx = try Fixture.answered(case[0]);
        defer fx.close();
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try printCaps(&out.writer, &fx.s.caps);
        try testing.expectEqualStrings(case[1], out.written());
    }
}

test "session: the client advertises what these features actually need" {
    // A capability we send but do not implement is a lie a server acts
    // on; one we implement but do not send is a feature that silently
    // never arrives.
    for ([_][]const u8{ "\"range\":true", "\"tooltip\"", "\"readonly\"", "\"deprecated\"", "\"defaultLibrary\"", "\"versionSupport\":true", "\"utf-8\"" }) |part| {
        errdefer std.debug.print("not advertised: {s}\n", .{part});
        try testing.expect(std.mem.indexOf(u8, session.CLIENT_CAPS, part) != null);
    }
}

test "session: workspace/applyEdit is answered with the handler's verdict" {
    const fx = try Fixture.ready();
    defer fx.close();
    // A command-carrying code action ends here: the SERVER asks US to
    // write. It is a request, so it must be answered or the server
    // blocks forever.
    try fx.feed(
        \\{"jsonrpc":"2.0","id":88,"method":"workspace/applyEdit","params":{"edit":{"changes":{"file:///a.zig":[]}}}}
    );
    const reply = try fx.drainSent();
    try testing.expectEqual(@as(usize, 1), reply.items.len);
    try testing.expectEqual(@as(i64, 88), reply.items[0].id().?);
    const result = reply.items[0].parsed.value.object.get("result").?;
    try testing.expect(result.object.get("applied").?.bool);
    // The handler saw the params, edit included.
    try testing.expectEqual(@as(usize, 1), fx.rec.applied.items.len);
    try testing.expect(std.mem.indexOf(u8, fx.rec.applied.items[0], "file:///a.zig") != null);
}

test "session: a server that never asked for documents gets none" {
    const fx = try Fixture.answered("{\"capabilities\":{}}");
    defer fx.close();
    try testing.expectEqual(session.State.ready, fx.s.state);
    try fx.s.didOpen("file:///a.zig", "zig", 1, "x");
    try fx.s.didChange("file:///a.zig", 2, &.{}, "y");
    const after = try fx.drainSent();
    try testing.expectEqual(@as(usize, 1), after.items.len); // just "initialized"
}

test "session: initialize failure kills the session instead of hanging" {
    const fx = try Fixture.open();
    defer fx.close();
    fx.s.start("", 1, "", "");
    try fx.feed(
        \\{"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":"boom"}}
    );
    try testing.expectEqual(session.State.dead, fx.s.state);
    try testing.expect(std.mem.indexOf(u8, fx.s.errText(), "boom") != null);
}

test "session: incremental didChange carries ranges in array order" {
    const fx = try Fixture.ready();
    defer fx.close();
    const changes = [_]session.ContentChange{
        .{ .range = .{ .start = .{ .line = 3, .character = 2 }, .end = .{ .line = 3, .character = 5 } }, .text = "AB" },
        .{ .range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 0 } }, .text = "\n" },
    };
    try fx.s.didChange("file:///a.zig", 7, &changes, "IGNORED");
    const sent = try fx.drainSent();
    try testing.expectEqualStrings("textDocument/didChange", sent.items[0].method());
    const p = sent.items[0].params().object;
    try testing.expectEqual(@as(i64, 7), p.get("textDocument").?.object.get("version").?.integer);
    const arr = p.get("contentChanges").?.array;
    try testing.expectEqual(@as(usize, 2), arr.items.len);
    try testing.expectEqual(@as(i64, 3), arr.items[0].object.get("range").?.object.get("start").?.object.get("line").?.integer);
    try testing.expectEqualStrings("AB", arr.items[0].object.get("text").?.string);
    // Escaping is real JSON, not a literal newline in the payload.
    try testing.expectEqualStrings("\n", arr.items[1].object.get("text").?.string);
}

test "session: a full-sync server gets the whole document, never the ranges" {
    const fx = try Fixture.answered(
        \\{"capabilities":{"textDocumentSync":1}}
    );
    defer fx.close();
    try testing.expectEqual(session.SyncKind.full, fx.s.caps.sync);
    try testing.expect(fx.s.caps.open_close);
    fx.s.out.clearRetainingCapacity();
    const changes = [_]session.ContentChange{
        .{ .range = .{}, .text = "x" },
    };
    try fx.s.didChange("file:///a.zig", 2, &changes, "WHOLE TEXT");
    const sent = try fx.drainSent();
    const arr = sent.items[0].params().object.get("contentChanges").?.array;
    try testing.expectEqual(@as(usize, 1), arr.items.len);
    try testing.expect(arr.items[0].object.get("range") == null);
    try testing.expectEqualStrings("WHOLE TEXT", arr.items[0].object.get("text").?.string);
}

test "session: didOpen escapes control characters and multibyte text survives" {
    const fx = try Fixture.ready();
    defer fx.close();
    try fx.s.didOpen("file:///a.zig", "zig", 1, "a\t\"b\"\n\u{1F600}\x01");
    const sent = try fx.drainSent();
    const td = sent.items[0].params().object.get("textDocument").?.object;
    try testing.expectEqualStrings("a\t\"b\"\n\u{1F600}\x01", td.get("text").?.string);
    try testing.expectEqualStrings("zig", td.get("languageId").?.string);
}

test "session: document notifications preserve queued messages on every allocation failure" {
    inline for (.{ true, false }) |opening| {
        try testing.checkAllAllocationFailures(@import("../util/testalloc.zig").no_resize, struct {
            fn run(allocator: std.mem.Allocator) !void {
                const fx = try Fixture.open();
                defer fx.close();
                fx.s.state = .ready;
                fx.s.caps = .{ .open_close = true, .sync = .full };
                try fx.s.out.appendSlice(testing.allocator, "previous frame");
                fx.s.alloc = allocator;
                defer fx.s.alloc = testing.allocator;
                const text = @as([512]u8, @splat('x'));
                const sent = if (opening)
                    fx.s.didOpen("file:///a.zig", "zig", 1, &text)
                else
                    fx.s.didChange("file:///a.zig", 2, &.{}, &text);
                sent catch |err| {
                    try testing.expectEqualStrings("previous frame", fx.s.out.items);
                    return err;
                };
            }
        }.run, .{});
    }
}

test "session: failed didOpen remains unopened and can retry with the real document" {
    const fx = try Fixture.open();
    defer fx.close();
    fx.s.state = .ready;
    fx.s.caps = .{ .open_close = true, .sync = .incremental };
    var ds = docsync.DocSync.init(testing.allocator);
    defer ds.deinit();
    try ds.setUri("file:///a.zig");
    ds.language_id = "zig";
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    fx.s.alloc = failing.allocator();
    defer fx.s.alloc = testing.allocator;
    try testing.expectError(error.OutOfMemory, ds.openDocument(&fx.s, 7, "real text"));
    try testing.expect(!ds.open);
    try testing.expectEqual(@as(i64, 0), ds.version);
    try testing.expectEqual(@as(usize, 0), fx.s.out.items.len);
    failing.fail_index = std.math.maxInt(usize);
    try ds.openDocument(&fx.s, 8, "newer real text");
    const sent = try fx.drainSent();
    try testing.expectEqual(@as(usize, 1), sent.items.len);
    try testing.expectEqualStrings("textDocument/didOpen", sent.items[0].method());
    try testing.expectEqualStrings("newer real text", sent.items[0].params().object.get("textDocument").?.object.get("text").?.string);
    try testing.expect(ds.open);
    try testing.expectEqual(@as(u64, 8), ds.sent_revision);
}

test "session: failed incremental didChange retains the old version and retries in full" {
    const Document = @import("../editor/document.zig").Document;
    const Transaction = @import("../editor/transaction.zig").Transaction;
    const fx = try Fixture.open();
    defer fx.close();
    fx.s.state = .ready;
    fx.s.caps = .{ .open_close = true, .sync = .incremental };
    var doc = try Document.initFromBytes(testing.allocator, "abc");
    defer doc.deinit();
    var ds = docsync.DocSync.init(testing.allocator);
    defer ds.deinit();
    try ds.setUri("file:///a.zig");
    try ds.openDocument(&fx.s, doc.revision, "abc");
    _ = try fx.drainSent();
    const sent_revision = ds.sent_revision;
    var tx = Transaction.init(doc.revision);
    defer tx.deinit(testing.allocator);
    try tx.addInsert(testing.allocator, 0, "x");
    ds.noteEdits(&doc, tx.edits.items, .utf16);
    _ = try doc.applyTransaction(&tx);
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    fx.s.alloc = failing.allocator();
    defer fx.s.alloc = testing.allocator;
    ds.flush(&fx.s, "xabc");
    try testing.expect(ds.hasPendingChanges());
    try testing.expect(ds.needs_full);
    try testing.expect(ds.queueHasItems());
    try testing.expectEqual(sent_revision, ds.sent_revision);
    try testing.expectEqual(@as(i64, 1), ds.version);
    try testing.expectEqual(@as(usize, 0), fx.s.out.items.len);
    failing.fail_index = std.math.maxInt(usize);
    ds.flush(&fx.s, "xabc");
    const sent = try fx.drainSent();
    try testing.expectEqual(@as(usize, 1), sent.items.len);
    const params = sent.items[0].params().object;
    const changes = params.get("contentChanges").?.array.items;
    try testing.expectEqual(@as(usize, 1), changes.len);
    try testing.expect(changes[0].object.get("range") == null);
    try testing.expectEqualStrings("xabc", changes[0].object.get("text").?.string);
    try testing.expectEqual(@as(i64, 2), params.get("textDocument").?.object.get("version").?.integer);
    try testing.expectEqual(doc.revision, ds.sent_revision);
    try testing.expect(!ds.hasPendingChanges());
}

test "session: replacement send failure retains full sync and the replacement revision" {
    const fx = try Fixture.open();
    defer fx.close();
    fx.s.state = .ready;
    fx.s.caps = .{ .open_close = true, .sync = .incremental };
    var ds = docsync.DocSync.init(testing.allocator);
    defer ds.deinit();
    try ds.setUri("file:///a.zig");
    try ds.openDocument(&fx.s, 3, "old");
    _ = try fx.drainSent();
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    fx.s.alloc = failing.allocator();
    defer fx.s.alloc = testing.allocator;
    try testing.expectError(error.OutOfMemory, ds.replaceDocument(&fx.s, 0, "replacement"));
    try testing.expect(ds.needs_full);
    try testing.expectEqual(@as(i64, 1), ds.version);
    try testing.expectEqual(@as(u64, 0), ds.revision);
    try testing.expectEqual(@as(u64, 3), ds.sent_revision);
    failing.fail_index = std.math.maxInt(usize);
    ds.flush(&fx.s, "replacement");
    try testing.expect(!ds.hasPendingChanges());
    try testing.expectEqual(@as(i64, 2), ds.version);
    try testing.expectEqual(@as(u64, 0), ds.sent_revision);
    const sent = try fx.drainSent();
    const changes = sent.items[0].params().object.get("contentChanges").?.array.items;
    try testing.expectEqualStrings("replacement", changes[0].object.get("text").?.string);
}

test "session: a stale response still carries the revision it was built for" {
    const fx = try Fixture.ready();
    defer fx.close();
    const req = fx.s.sendRequest(.hover, "textDocument/hover", "{}", .{
        .id = 0,
        .kind = .hover,
        .tab_id = 42,
        .revision = 11,
    }).?;
    _ = try fx.drainSent();
    try fx.answer(req.id, "{\"ok\":1}");
    try testing.expectEqual(@as(usize, 1), fx.rec.responses.items.len);
    try testing.expectEqual(@as(u64, 11), fx.rec.responses.items[0].req.revision);
    try testing.expectEqual(@as(u64, 42), fx.rec.responses.items[0].req.tab_id);
    try testing.expectEqual(session.Kind.hover, fx.rec.responses.items[0].req.kind);
}

test "session: cancelling suppresses the answer and sends $/cancelRequest" {
    const fx = try Fixture.ready();
    defer fx.close();
    const a = fx.s.sendRequest(.completion, "textDocument/completion", "{}", .{ .id = 0, .kind = .completion, .tab_id = 1, .revision = 1 }).?;
    try testing.expect(fx.s.hasPending(.completion, 1));
    fx.s.cancelKind(.completion, 1);
    try testing.expect(!fx.s.hasPending(.completion, 1));

    const sent = try fx.drainSent();
    var saw_cancel = false;
    for (sent.items) |*m| {
        if (std.mem.eql(u8, m.method(), "$/cancelRequest")) {
            saw_cancel = true;
            try testing.expectEqual(a.id, m.params().object.get("id").?.integer);
        }
    }
    try testing.expect(saw_cancel);

    // The late answer is consumed and dropped, not forwarded.
    try fx.answer(a.id, "[]");
    try testing.expectEqual(@as(usize, 0), fx.rec.responses.items.len);
    try testing.expectEqual(@as(usize, 0), fx.s.pending.items.len);
}

test "session: forgetTab drops that tab's requests only" {
    const fx = try Fixture.ready();
    defer fx.close();
    _ = fx.s.sendRequest(.hover, "textDocument/hover", "{}", .{ .id = 0, .kind = .hover, .tab_id = 1 });
    _ = fx.s.sendRequest(.hover, "textDocument/hover", "{}", .{ .id = 0, .kind = .hover, .tab_id = 2 });
    fx.s.forgetTab(1);
    try testing.expect(!fx.s.hasPending(.hover, 1));
    try testing.expect(fx.s.hasPending(.hover, 2));
}

test "session: server-to-client requests are always answered" {
    const fx = try Fixture.ready();
    defer fx.close();
    try fx.feed(
        \\{"jsonrpc":"2.0","id":88,"method":"window/workDoneProgress/create","params":{"token":"t"}}
    );
    try fx.feed(
        \\{"jsonrpc":"2.0","id":89,"method":"workspace/configuration","params":{"items":[{"section":"a"},{"section":"b"}]}}
    );
    // Not `workspace/applyEdit` any more: that one IS implemented now
    // (it is how a command-carrying code action does its work).
    try fx.feed(
        \\{"jsonrpc":"2.0","id":90,"method":"workspace/codeLens/refresh","params":{}}
    );
    const sent = try fx.drainSent();
    try testing.expectEqual(@as(usize, 3), sent.items.len);
    try testing.expectEqual(@as(i64, 88), sent.items[0].id().?);
    try testing.expectEqual(std.json.Value.null, sent.items[0].parsed.value.object.get("result").?);
    // One null per requested section.
    try testing.expectEqual(@as(usize, 2), sent.items[1].parsed.value.object.get("result").?.array.items.len);
    // Unimplemented gets a real error, so the server stops waiting.
    try testing.expect(sent.items[2].parsed.value.object.get("error") != null);
}

test "session: workspace/configuration answers from the configured settings" {
    const fx = try Fixture.open();
    defer fx.close();
    fx.s.start(
        "file:///proj",
        1,
        "",
        \\{"zls":{"enable_snippets":false},"typescript":{"format":{"semicolons":"remove"}}}
        ,
    );
    _ = try fx.drainSent();
    try fx.feed(
        \\{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}
    );
    {
        // Push-model servers get the settings right after `initialized`.
        const boot = try fx.drainSent();
        try testing.expectEqual(@as(usize, 2), boot.items.len);
        try testing.expectEqualStrings("initialized", boot.items[0].method());
        try testing.expectEqualStrings("workspace/didChangeConfiguration", boot.items[1].method());
        const pushed = boot.items[1].params().object.get("settings").?;
        try testing.expect(pushed.object.get("zls") != null);
    }
    try fx.feed(
        \\{"jsonrpc":"2.0","id":7,"method":"workspace/configuration","params":{"items":[{"section":"zls"},{"section":"typescript.format"},{"section":"missing"},{"scopeUri":"file:///proj"}]}}
    );
    const sent = try fx.drainSent();
    const result = sent.items[0].parsed.value.object.get("result").?.array.items;
    try testing.expectEqual(@as(usize, 4), result.len);
    try testing.expectEqual(false, result[0].object.get("enable_snippets").?.bool);
    try testing.expectEqualStrings("remove", result[1].object.get("semicolons").?.string);
    try testing.expect(result[2] == .null);
    // No section: the whole object.
    try testing.expect(result[3].object.get("typescript") != null);
}

test "session: settings that are not a JSON object are never sent" {
    const fx = try Fixture.open();
    defer fx.close();
    fx.s.start("file:///proj", 1, "", "not json");
    _ = try fx.drainSent();
    try fx.feed(
        \\{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}
    );
    const boot = try fx.drainSent();
    try testing.expectEqual(@as(usize, 1), boot.items.len);
    try fx.feed(
        \\{"jsonrpc":"2.0","id":8,"method":"workspace/configuration","params":{"items":[{"section":"a"}]}}
    );
    const sent = try fx.drainSent();
    try testing.expect(sent.items[0].parsed.value.object.get("result").?.array.items[0] == .null);
}

test "session: progress is folded and message requests are answered" {
    const fx = try Fixture.ready();
    defer fx.close();
    try fx.feed(
        \\{"jsonrpc":"2.0","method":"$/progress","params":{"token":"i","value":{"kind":"begin","title":"Indexing","percentage":10}}}
    );
    var out: [64]u8 = undefined;
    try testing.expectEqualStrings("Indexing 10%", fx.s.progress.summary(&out));
    // The UI still hears about it, to repaint.
    try testing.expectEqualStrings("$/progress", fx.rec.notifications.items[fx.rec.notifications.items.len - 1]);
    try fx.feed(
        \\{"jsonrpc":"2.0","id":31,"method":"window/showMessageRequest","params":{"type":1,"message":"restart?","actions":[{"title":"Yes"}]}}
    );
    const sent = try fx.drainSent();
    try testing.expectEqual(@as(i64, 31), sent.items[0].id().?);
    try testing.expect(sent.items[0].parsed.value.object.get("result").? == .null);
    try testing.expectEqualStrings("window/showMessageRequest", fx.rec.notifications.items[fx.rec.notifications.items.len - 1]);
    // A dead server reports no progress.
    fx.s.markDead();
    try testing.expect(fx.s.progress.isEmpty());
}

test "session: a string request id is echoed back verbatim" {
    // zls sends workspace/configuration with id "i_haz_configuration"
    // and matches the answer by that exact id. Dropping or rewriting
    // it leaves zls waiting forever — it then returns null for every
    // completion request.
    const fx = try Fixture.ready();
    defer fx.close();
    try fx.feed(
        \\{"jsonrpc":"2.0","id":"i_haz_configuration","method":"workspace/configuration","params":{"items":[{"section":"zls"}]}}
    );
    const sent = try fx.drainSent();
    try testing.expectEqual(@as(usize, 1), sent.items.len);
    const reply = sent.items[0].parsed.value.object;
    try testing.expectEqualStrings("i_haz_configuration", reply.get("id").?.string);
    try testing.expectEqual(@as(usize, 1), reply.get("result").?.array.items.len);
}

test "session: notifications reach the handler" {
    const fx = try Fixture.ready();
    defer fx.close();
    try fx.feed(
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///a.zig","diagnostics":[]}}
    );
    try testing.expectEqual(@as(usize, 1), fx.rec.notifications.items.len);
    try testing.expectEqualStrings("textDocument/publishDiagnostics", fx.rec.notifications.items[0]);
}

test "session: shutdown is followed by exit and the dead state" {
    const fx = try Fixture.ready();
    defer fx.close();
    fx.s.stop();
    const sent = try fx.drainSent();
    try testing.expectEqualStrings("shutdown", sent.items[0].method());
    try fx.answer(sent.items[0].id().?, "null");
    try testing.expectEqual(session.State.dead, fx.s.state);
    const after = try fx.drainSent();
    try testing.expectEqualStrings("exit", after.items[0].method());
}

test "session: lost framing kills the session rather than desynchronising" {
    const fx = try Fixture.ready();
    defer fx.close();
    fx.s.feed("garbage without a header\r\n\r\nmore");
    try testing.expectEqual(session.State.dead, fx.s.state);
    try testing.expect(std.mem.indexOf(u8, fx.s.errText(), "framing") != null);
}

test "session: an unparsable message is skipped, framing is kept" {
    const fx = try Fixture.ready();
    defer fx.close();
    try fx.feed("{not json");
    try testing.expectEqual(session.State.ready, fx.s.state);
    try fx.feed(
        \\{"jsonrpc":"2.0","method":"window/logMessage","params":{}}
    );
    try testing.expectEqual(@as(usize, 1), fx.rec.notifications.items.len);
}

test "session: requests are refused once the session is dead" {
    const fx = try Fixture.ready();
    defer fx.close();
    fx.s.markDead();
    try testing.expect(fx.s.sendRequest(.hover, "textDocument/hover", "{}", .{ .id = 0, .kind = .hover }) == null);
}

test "session: a dead server leaves no request in flight" {
    // The outline panel asks "is my documentSymbol still out there?"
    // instead of keeping a pending flag, so a server that dies with one
    // outstanding must not look like it is still thinking — that is
    // what once left a tab never asking for symbols again.
    const fx = try Fixture.ready();
    defer fx.close();
    _ = fx.s.sendRequest(.document_symbol, "textDocument/documentSymbol", "{}", .{
        .id = 0,
        .kind = .document_symbol,
        .tab_id = 4,
    });
    try testing.expect(fx.s.hasPending(.document_symbol, 4));
    try testing.expect(!fx.s.hasPending(.document_symbol, 5));
    fx.s.markDead();
    try testing.expect(!fx.s.hasPending(.document_symbol, 4));
}

test "session: a closing tab leaves no request in flight" {
    const fx = try Fixture.ready();
    defer fx.close();
    _ = fx.s.sendRequest(.document_symbol, "textDocument/documentSymbol", "{}", .{
        .id = 0,
        .kind = .document_symbol,
        .tab_id = 6,
    });
    try testing.expect(fx.s.hasPending(.document_symbol, 6));
    fx.s.forgetTab(6);
    try testing.expect(!fx.s.hasPending(.document_symbol, 6));
}
