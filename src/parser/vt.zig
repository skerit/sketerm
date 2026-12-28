//! VT500 escape-sequence state machine.
//!
//! Implements the canonical Paul Williams parser:
//!     https://vt100.net/emu/dec_ansi_parser
//!
//! The parser is stateful but allocation-free in the steady-state
//! path. OSC payloads accumulate into `osc_buf`, which is duplicated
//! into a heap slice on dispatch (transferred to the consumer).
//!
//! UTF-8 reassembly is *not* the parser's job — Print events carry
//! raw bytes and the consumer assembles codepoints (see
//! `util/utf8.zig`). This keeps the parser ASCII-bytewise simple.

const std = @import("std");
const Event = @import("event.zig").Event;

pub const State = enum {
    ground,
    escape,
    escape_intermediate,
    csi_entry,
    csi_param,
    csi_intermediate,
    csi_ignore,
    dcs_entry,
    dcs_param,
    dcs_intermediate,
    dcs_passthrough,
    dcs_ignore,
    osc_string,
    apc_string,
    sos_pm_string,
};

pub const EmitFn = *const fn (ctx: ?*anyopaque, ev: Event) void;

fn emitVt52Cursor(emit: EmitFn, ctx: ?*anyopaque, vt52_letter: u8) void {
    // VT52 cursor letters A/B/C/D map directly to the CSI A/B/C/D
    // single-step cursor motions.
    var csi: Event.Csi = .{};
    csi.n_params = 0;
    csi.final = vt52_letter;
    emit(ctx, .{ .csi = csi });
}

pub const Parser = struct {
    state: State = .ground,
    csi: Event.Csi = .{},
    cur_param: u32 = 0,
    has_cur_param: bool = false,
    /// True when the param flushed next is a sub-parameter of the
    /// previous (preceded by ':'). Cleared after each flush; set on
    /// every ':' separator. Parser tracks this so the SGR handler
    /// can distinguish `4:3m` (curly underline) from `4;3m`.
    next_param_is_sub: bool = false,
    osc_buf: std.ArrayList(u8) = .empty,
    /// Set to true if any byte destined for `osc_buf` was dropped —
    /// either because the `osc_max` cap was hit or because an append
    /// failed with OOM. Cleared on entry to OSC/DCS/APC collection so
    /// each sequence is judged independently. Dispatch sites read this
    /// to know the payload is incomplete and surface a parse-error
    /// rather than handing a corrupt body to the consumer.
    osc_truncated: bool = false,
    dcs_proto: Event.Dcs = .{},
    allocator: std.mem.Allocator,
    /// VT52 mode (DECANM off via DECRST 2). When set, ESC <letter>
    /// sequences are interpreted per VT52 spec instead of via CSI.
    vt52_mode: bool = false,
    /// Sub-state for VT52's two-byte cursor address: ESC Y row col.
    /// 0 = none, 1 = expecting row byte, 2 = expecting col byte.
    vt52_y_state: u8 = 0,
    vt52_y_row: u8 = 0,
    /// Batched printable bytes from Ground state — flushed as a
    /// single `print_run` event when a non-printable byte arrives or
    /// the buffer fills. Cuts per-event overhead substantially for
    /// "shell prints long line" workloads.
    print_buf: [64]u8 = @splat(0),
    print_len: u8 = 0,
    /// `osc_max`, but for the test that goes past it.
    string_max: usize = osc_max,

    /// Hard cap on osc_buf growth; refusing further bytes once
    /// exceeded. 16 MiB is comfortably above the largest kitty
    /// graphics transmission a sane app would ever emit, and below
    /// "OOM the parser" territory.
    pub const osc_max: usize = 16 * 1024 * 1024;

    /// Flush any accumulated printable run — emits a single
    /// print_run event and resets the buffer. Cheap when empty.
    fn flushPrint(self: *Parser, emit: EmitFn, ctx: ?*anyopaque) void {
        if (self.print_len == 0) return;
        var run: Event.PrintRun = .{};
        @memcpy(run.bytes[0..self.print_len], self.print_buf[0..self.print_len]);
        run.len = self.print_len;
        emit(ctx, .{ .print_run = run });
        self.print_len = 0;
    }

    pub fn init(allocator: std.mem.Allocator) Parser {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Parser) void {
        self.osc_buf.deinit(self.allocator);
    }

    /// Forget the sequence or string being read, as CAN does.
    pub fn abort(self: *Parser) void {
        self.transitionTo(.ground);
    }

    /// Feed bytes; `emit` runs synchronously, once per event produced.
    pub fn advance(
        self: *Parser,
        bytes: []const u8,
        emit: EmitFn,
        ctx: ?*anyopaque,
    ) void {
        var i: usize = 0;
        while (i < bytes.len) {
            // SIMD fast-path: when sitting in Ground state with no
            // VT52 dispatch quirks, scan ahead for the longest run of
            // printable bytes (>=0x20 && !=0x7F). `else` includes
            // 0x80..0xFF since byteGround treats them as printable.
            // Bulk-copy the run into print_buf, flushing as needed —
            // skips the per-byte switch tower on every byte.
            if (self.state == .ground and !self.vt52_mode) {
                const n = scanPrintable(bytes[i..]);
                if (n > 0) {
                    self.appendPrintable(bytes[i .. i + n], emit, ctx);
                    i += n;
                    continue;
                }
            }
            // Bulk-accumulate digit runs in csi_param / dcs_param state:
            // skips the per-byte switch tower for `38;2;255;128;0` and
            // similar long-param sequences. Saturates at u32 max.
            if (self.state == .csi_param and bytes[i] >= '0' and bytes[i] <= '9') {
                var v: u32 = self.cur_param;
                while (i < bytes.len and bytes[i] >= '0' and bytes[i] <= '9') : (i += 1) {
                    v = (v *| 10) +| (bytes[i] - '0');
                }
                self.cur_param = v;
                self.has_cur_param = true;
                continue;
            }
            // String bodies: an inline image is megabytes of base64.
            switch (self.state) {
                .osc_string, .apc_string, .dcs_passthrough => {
                    const n = scanStringBody(bytes[i..]);
                    if (n > 0) {
                        self.appendStringBody(bytes[i .. i + n]);
                        i += n;
                        continue;
                    }
                },
                else => {},
            }
            self.byte(bytes[i], emit, ctx);
            i += 1;
        }
        // Flush any trailing print run so the consumer sees content
        // immediately. Without this, a "shell prints just a few
        // bytes and waits" wouldn't render until the next byte.
        self.flushPrint(emit, ctx);
    }

    /// Append a slice of printable bytes to `print_buf`, flushing
    /// (emitting `print_run` events) every 64 bytes. Caller must have
    /// already verified the bytes are printable per byteGround.
    fn appendPrintable(
        self: *Parser,
        slice: []const u8,
        emit: EmitFn,
        ctx: ?*anyopaque,
    ) void {
        var off: usize = 0;
        while (off < slice.len) {
            if (self.print_len == self.print_buf.len) {
                self.flushPrint(emit, ctx);
            }
            const space: usize = self.print_buf.len - self.print_len;
            const n: usize = @min(slice.len - off, space);
            @memcpy(self.print_buf[self.print_len .. self.print_len + n], slice[off .. off + n]);
            self.print_len += @intCast(n);
            off += n;
        }
    }

    fn byte(self: *Parser, b: u8, emit: EmitFn, ctx: ?*anyopaque) void {
        // "Anywhere" transitions per Williams (priority over current state).
        switch (b) {
            0x18, 0x1A => {
                self.flushPrint(emit, ctx);
                emit(ctx, .{ .execute = b });
                self.transitionTo(.ground);
                return;
            },
            0x1B => {
                // In string-collection states, ESC begins the 7-bit
                // ST (`ESC \`). The string body must be dispatched
                // first; let those state handlers see the ESC.
                switch (self.state) {
                    .osc_string, .apc_string, .dcs_passthrough, .sos_pm_string => {},
                    else => {
                        self.flushPrint(emit, ctx);
                        self.enterEscape();
                        return;
                    },
                }
            },
            else => {},
        }

        switch (self.state) {
            .ground => self.byteGround(b, emit, ctx),
            .escape => self.byteEscape(b, emit, ctx),
            .escape_intermediate => self.byteEscapeIntermediate(b, emit, ctx),
            .csi_entry, .csi_param, .csi_intermediate, .csi_ignore => self.byteCsi(b, emit, ctx),
            .dcs_entry, .dcs_param, .dcs_intermediate, .dcs_passthrough, .dcs_ignore => self.byteDcs(b, emit, ctx),
            .osc_string => self.byteOsc(b, emit, ctx),
            .apc_string => self.byteApc(b, emit, ctx),
            .sos_pm_string => self.byteSosPm(b, emit, ctx),
        }
    }

    // ── State entry helpers ──────────────────────────────────────

    fn enterEscape(self: *Parser) void {
        self.vt52_y_state = 0;
        self.csi = .{};
        self.cur_param = 0;
        self.has_cur_param = false;
        self.next_param_is_sub = false;
        self.transitionTo(.escape);
    }

    fn enterCsiEntry(self: *Parser) void {
        self.csi = .{};
        self.cur_param = 0;
        self.has_cur_param = false;
        self.next_param_is_sub = false;
        self.transitionTo(.csi_entry);
    }

    fn enterDcsEntry(self: *Parser) void {
        self.dcs_proto = .{};
        self.cur_param = 0;
        self.has_cur_param = false;
        self.next_param_is_sub = false;
        self.osc_buf.clearRetainingCapacity();
        self.osc_truncated = false;
        self.transitionTo(.dcs_entry);
    }

    fn dispatchDcs(self: *Parser, emit: EmitFn, ctx: ?*anyopaque) void {
        const body = self.stringBody(.dcs_truncated, emit, ctx) orelse return;
        emit(ctx, .{ .dcs = .{ .proto = self.dcs_proto, .body = body } });
    }

    fn appendStringByte(self: *Parser, b: u8) void {
        self.appendStringBody(&.{b});
    }

    fn appendStringBody(self: *Parser, body: []const u8) void {
        if (self.osc_truncated) return;
        if (body.len > self.string_max - self.osc_buf.items.len) {
            self.osc_truncated = true;
            return;
        }
        self.osc_buf.appendSlice(self.allocator, body) catch {
            self.osc_truncated = true;
        };
    }

    /// Refuse an incomplete command instead of applying its valid-looking prefix.
    fn stringBody(self: *Parser, kind: Event.ParseError.Kind, emit: EmitFn, ctx: ?*anyopaque) ?[]u8 {
        if (!self.osc_truncated) {
            if (self.allocator.dupe(u8, self.osc_buf.items)) |body| return body else |_| {}
        }
        emit(ctx, .{ .parse_error = .{ .kind = kind } });
        return null;
    }

    fn enterOscString(self: *Parser) void {
        self.osc_buf.clearRetainingCapacity();
        self.osc_truncated = false;
        self.transitionTo(.osc_string);
    }

    fn enterApcString(self: *Parser) void {
        self.osc_buf.clearRetainingCapacity();
        self.osc_truncated = false;
        self.transitionTo(.apc_string);
    }

    fn transitionTo(self: *Parser, new: State) void {
        self.state = new;
        if (new == .ground) self.vt52_y_state = 0;
    }

    // ── Per-state byte handlers ──────────────────────────────────

    fn byteGround(self: *Parser, b: u8, emit: EmitFn, ctx: ?*anyopaque) void {
        switch (b) {
            0x00...0x17, 0x19, 0x1C...0x1F, 0x7F => {
                self.flushPrint(emit, ctx);
                emit(ctx, .{ .execute = b });
            },
            // 0x20-0x7E + 0x80-0xFF: printable. Accumulate into
            // print_buf and emit a single print_run when full.
            else => {
                if (self.print_len == self.print_buf.len) {
                    self.flushPrint(emit, ctx);
                }
                self.print_buf[self.print_len] = b;
                self.print_len += 1;
            },
        }
    }

    fn byteEscape(self: *Parser, b: u8, emit: EmitFn, ctx: ?*anyopaque) void {
        // VT52 dispatch — runs ahead of the ANSI parser. ESC <X> with
        // X being one of A/B/C/D/F/G/H/I/J/K/Y/Z/=/>/< is interpreted
        // per VT100 chapter 3 §3.4. Multi-byte sequences (ESC Y row col)
        // suspend the dispatch via vt52_y_state.
        if (self.vt52_mode) {
            self.handleVt52Escape(b, emit, ctx);
            return;
        }
        switch (b) {
            0x00...0x17, 0x19, 0x1C...0x1F => emit(ctx, .{ .execute = b }),
            0x20...0x2F => {
                if (self.csi.n_intermediates < 4) {
                    self.csi.intermediates[self.csi.n_intermediates] = b;
                    self.csi.n_intermediates += 1;
                }
                self.transitionTo(.escape_intermediate);
            },
            0x30...0x4F, 0x51...0x57, 0x59, 0x5A, 0x5C, 0x60...0x7E => {
                // ESC final dispatch, e.g. `ESC 7` = DECSC.
                emit(ctx, .{ .esc_final = .{
                    .intermediates = self.csi.intermediates,
                    .n_intermediates = self.csi.n_intermediates,
                    .final = b,
                } });
                self.transitionTo(.ground);
            },
            0x5B => self.enterCsiEntry(), // [
            0x5D => self.enterOscString(), // ]
            0x50 => self.enterDcsEntry(), // P
            0x5E => self.transitionTo(.sos_pm_string), // ^ PM
            0x5F => self.enterApcString(), // _ APC
            0x58 => self.transitionTo(.sos_pm_string), // X SOS
            0x7F => {}, // ignore
            else => self.transitionTo(.ground),
        }
    }

    fn handleVt52Escape(self: *Parser, b: u8, emit: EmitFn, ctx: ?*anyopaque) void {
        // ESC Y is multi-byte: capture row then col.
        if (self.vt52_y_state == 1) {
            self.vt52_y_row = b;
            self.vt52_y_state = 2;
            self.transitionTo(.escape); // stay in escape until col arrives
            return;
        }
        if (self.vt52_y_state == 2) {
            const r: u8 = if (self.vt52_y_row >= 0x20) self.vt52_y_row - 0x20 else 0;
            const col: u8 = if (b >= 0x20) b - 0x20 else 0;
            // Translate to CSI <r+1>;<c+1>H (CUP).
            var csi: Event.Csi = .{};
            csi.params[0] = @as(u16, r) + 1;
            csi.params[1] = @as(u16, col) + 1;
            csi.n_params = 2;
            csi.final = 'H';
            emit(ctx, .{ .csi = csi });
            self.vt52_y_state = 0;
            self.transitionTo(.ground);
            return;
        }
        // Single-byte VT52 commands.
        switch (b) {
            'A', 'B', 'C', 'D' => emitVt52Cursor(emit, ctx, b),
            'F' => {}, // enter graphics charset — we don't model VT52 charset
            'G' => {}, // exit graphics
            'H' => {
                // Cursor home → CUP 1;1.
                var csi: Event.Csi = .{};
                csi.params[0] = 1;
                csi.params[1] = 1;
                csi.n_params = 2;
                csi.final = 'H';
                emit(ctx, .{ .csi = csi });
            },
            'I' => emit(ctx, .{ .esc_final = .{ .intermediates = .{ 0, 0, 0, 0 }, .n_intermediates = 0, .final = 'M' } }), // RI
            'J' => {
                var csi: Event.Csi = .{};
                csi.n_params = 0;
                csi.final = 'J';
                emit(ctx, .{ .csi = csi });
            },
            'K' => {
                var csi: Event.Csi = .{};
                csi.n_params = 0;
                csi.final = 'K';
                emit(ctx, .{ .csi = csi });
            },
            'Y' => {
                self.vt52_y_state = 1;
                return; // stay in escape state
            },
            'Z' => {
                // Identify — respond `ESC / Z`. Screen handles via
                // a synthesized esc_final so the response is sent.
                emit(ctx, .{ .esc_final = .{ .intermediates = .{ 0, 0, 0, 0 }, .n_intermediates = 0, .final = 'Z' } });
            },
            '=', '>' => {}, // alt keypad — ignored
            '<' => {
                // Exit VT52, return to ANSI mode.
                self.vt52_mode = false;
            },
            else => {},
        }
        self.transitionTo(.ground);
    }

    fn byteEscapeIntermediate(self: *Parser, b: u8, emit: EmitFn, ctx: ?*anyopaque) void {
        switch (b) {
            0x00...0x17, 0x19, 0x1C...0x1F => emit(ctx, .{ .execute = b }),
            0x20...0x2F => {
                if (self.csi.n_intermediates < 4) {
                    self.csi.intermediates[self.csi.n_intermediates] = b;
                    self.csi.n_intermediates += 1;
                }
            },
            0x30...0x7E => {
                emit(ctx, .{ .esc_final = .{
                    .intermediates = self.csi.intermediates,
                    .n_intermediates = self.csi.n_intermediates,
                    .final = b,
                } });
                self.transitionTo(.ground);
            },
            else => {},
        }
    }

    fn flushParam(self: *Parser) void {
        if (self.csi.n_params < 16) {
            const v: u16 = @intCast(@min(if (self.has_cur_param) self.cur_param else 0, std.math.maxInt(u16)));
            self.csi.params[self.csi.n_params] = v;
            self.csi.setSub(self.csi.n_params, self.next_param_is_sub);
            self.csi.n_params += 1;
        }
        self.cur_param = 0;
        self.has_cur_param = false;
        self.next_param_is_sub = false;
    }

    fn byteCsi(self: *Parser, b: u8, emit: EmitFn, ctx: ?*anyopaque) void {
        // CSI ignore is sticky until a final byte returns to ground.
        // Parameter/intermediate bytes after the sequence became invalid
        // must not transition it back into a dispatchable state.
        if (self.state == .csi_ignore) {
            switch (b) {
                0x00...0x17, 0x19, 0x1C...0x1F => emit(ctx, .{ .execute = b }),
                0x40...0x7E => self.transitionTo(.ground),
                else => {},
            }
            return;
        }
        switch (b) {
            0x00...0x17, 0x19, 0x1C...0x1F => emit(ctx, .{ .execute = b }),
            0x30...0x39 => {
                if (self.state == .csi_intermediate) {
                    self.transitionTo(.csi_ignore);
                    return;
                }
                self.has_cur_param = true;
                self.cur_param = (self.cur_param *| 10) +| (b - '0');
                self.transitionTo(.csi_param);
            },
            0x3A, 0x3B => {
                if (self.state == .csi_intermediate) {
                    self.transitionTo(.csi_ignore);
                    return;
                }
                self.flushParam();
                if (b == 0x3A) self.next_param_is_sub = true;
                self.transitionTo(.csi_param);
            },
            0x3C...0x3F => {
                if (self.state == .csi_entry) {
                    self.csi.private = b;
                    self.transitionTo(.csi_param);
                } else {
                    self.transitionTo(.csi_ignore);
                }
            },
            0x20...0x2F => {
                if (self.csi.n_intermediates < 4) {
                    self.csi.intermediates[self.csi.n_intermediates] = b;
                    self.csi.n_intermediates += 1;
                }
                self.transitionTo(.csi_intermediate);
            },
            0x40...0x7E => {
                if (self.has_cur_param or self.csi.n_params > 0) self.flushParam();
                if (self.state != .csi_ignore) {
                    self.csi.final = b;
                    emit(ctx, .{ .csi = self.csi });
                }
                self.transitionTo(.ground);
            },
            0x7F => {},
            else => self.transitionTo(.csi_ignore),
        }
    }

    fn byteDcs(self: *Parser, b: u8, emit: EmitFn, ctx: ?*anyopaque) void {
        switch (self.state) {
            .dcs_entry, .dcs_param, .dcs_intermediate => switch (b) {
                0x00...0x17, 0x19, 0x1C...0x1F, 0x7F => {},
                0x30...0x39 => {
                    if (self.state == .dcs_intermediate) {
                        self.transitionTo(.dcs_ignore);
                        return;
                    }
                    self.has_cur_param = true;
                    self.cur_param = self.cur_param *| 10 +| (b - '0');
                    self.transitionTo(.dcs_param);
                },
                0x3A, 0x3B => {
                    if (self.state == .dcs_intermediate) {
                        self.transitionTo(.dcs_ignore);
                        return;
                    }
                    if (self.dcs_proto.n_params < self.dcs_proto.params.len) {
                        const v: u16 = @intCast(@min(if (self.has_cur_param) self.cur_param else 0, std.math.maxInt(u16)));
                        self.dcs_proto.params[self.dcs_proto.n_params] = v;
                        self.dcs_proto.n_params += 1;
                    }
                    self.cur_param = 0;
                    self.has_cur_param = false;
                    self.transitionTo(.dcs_param);
                },
                0x20...0x2F => {
                    if (self.dcs_proto.n_intermediates < 4) {
                        self.dcs_proto.intermediates[self.dcs_proto.n_intermediates] = b;
                        self.dcs_proto.n_intermediates += 1;
                    }
                    self.transitionTo(.dcs_intermediate);
                },
                0x40...0x7E => {
                    if ((self.has_cur_param or self.dcs_proto.n_params > 0) and self.dcs_proto.n_params < self.dcs_proto.params.len) {
                        const v: u16 = @intCast(@min(self.cur_param, std.math.maxInt(u16)));
                        self.dcs_proto.params[self.dcs_proto.n_params] = v;
                        self.dcs_proto.n_params += 1;
                    }
                    self.dcs_proto.final = b;
                    // Body accumulates in osc_buf; full Event.dcs is
                    // emitted on terminator from dispatchDcs().
                    self.osc_buf.clearRetainingCapacity();
                    self.transitionTo(.dcs_passthrough);
                },
                else => self.transitionTo(.dcs_ignore),
            },
            .dcs_passthrough => {
                // NOTE: raw 0x9C (8-bit ST) is deliberately NOT a
                // terminator in any string state. This is a UTF-8
                // terminal: 0x9C occurs as a continuation byte in
                // common codepoints (✓ = E2 9C 93, ✳ = E2 9C B3), and
                // honouring it mid-payload truncates the string and
                // dumps the tail into the grid as printed text.
                // Matches kitty/ghostty/xterm-in-UTF-8: only BEL and
                // ESC \ terminate.
                if (b == 0x07) {
                    self.dispatchDcs(emit, ctx);
                    self.transitionTo(.ground);
                } else if (b == 0x1B) {
                    self.dispatchDcs(emit, ctx);
                    self.transitionTo(.escape);
                } else {
                    self.appendStringByte(b);
                }
            },
            .dcs_ignore => {
                if (b == 0x07) self.transitionTo(.ground);
            },
            else => unreachable,
        }
    }

    fn byteOsc(self: *Parser, b: u8, emit: EmitFn, ctx: ?*anyopaque) void {
        switch (b) {
            // Raw 0x9C is NOT a terminator — see the dcs_passthrough
            // comment. UTF-8 payloads (titles with ✓/✳/emoji) carry
            // 0x9C as a continuation byte.
            0x07 => self.dispatchOsc(emit, ctx),
            0x1B => {
                // 7-bit ST: dispatch then enter escape state to
                // consume the trailing '\'.
                self.dispatchOsc(emit, ctx);
                self.transitionTo(.escape);
            },
            else => self.appendStringByte(b),
        }
    }

    fn byteApc(self: *Parser, b: u8, emit: EmitFn, ctx: ?*anyopaque) void {
        switch (b) {
            0x07 => self.dispatchApc(emit, ctx),
            0x1B => {
                self.dispatchApc(emit, ctx);
                self.transitionTo(.escape);
            },
            else => self.appendStringByte(b),
        }
    }

    fn byteSosPm(self: *Parser, b: u8, _: EmitFn, _: ?*anyopaque) void {
        // SOS / PM: no payload exposed in v1.
        switch (b) {
            0x07 => self.transitionTo(.ground),
            0x1B => self.transitionTo(.escape),
            else => {},
        }
    }

    fn dispatchOsc(self: *Parser, emit: EmitFn, ctx: ?*anyopaque) void {
        defer self.transitionTo(.ground);
        const bytes = self.stringBody(.osc_truncated, emit, ctx) orelse return;
        emit(ctx, .{ .osc = .{ .bytes = bytes } });
    }

    fn dispatchApc(self: *Parser, emit: EmitFn, ctx: ?*anyopaque) void {
        defer self.transitionTo(.ground);
        const bytes = self.stringBody(.apc_truncated, emit, ctx) orelse return;
        emit(ctx, .{ .apc = .{ .bytes = bytes } });
    }
};

// ── SIMD ground-state scan ───────────────────────────────────────

/// Return the length of the longest prefix where every byte is
/// "printable" by `byteGround`'s rules: >=0x20 AND !=0x7F. Includes
/// 0x80..0xFF (high bytes are passed through as printable; UTF-8
/// reassembly happens on the consumer side).
///
/// Vectorized 16-at-a-time when the input is long enough; falls back
/// to scalar for the tail.
fn scanPrintable(bytes: []const u8) usize {
    var i: usize = 0;
    const V = @Vector(16, u8);
    const v_min: V = @splat(0x20);
    const v_del: V = @splat(0x7F);
    while (i + 16 <= bytes.len) : (i += 16) {
        const chunk: V = bytes[i..][0..16].*;
        const ge_min = chunk >= v_min;
        const ne_del = chunk != v_del;
        const ok: @Vector(16, bool) = @select(bool, ge_min, ne_del, @as(@Vector(16, bool), @splat(false)));
        const mask: u16 = @bitCast(ok);
        if (mask != 0xFFFF) {
            const inv: u16 = ~mask;
            return i + @ctz(inv);
        }
    }
    while (i < bytes.len) : (i += 1) {
        const b = bytes[i];
        if (b < 0x20 or b == 0x7F) return i;
    }
    return i;
}

/// Leading bytes of `bytes` that a string body takes as they are:
/// everything up to BEL, ESC, CAN or SUB.
fn scanStringBody(bytes: []const u8) usize {
    var i: usize = 0;
    const V = @Vector(16, u8);
    while (i + 16 <= bytes.len) : (i += 16) {
        const chunk: V = bytes[i..][0..16].*;
        var ends: u16 = 0;
        inline for (.{ 0x07, 0x18, 0x1A, 0x1B }) |b| {
            const hit: @Vector(16, bool) = chunk == @as(V, @splat(b));
            ends |= @as(u16, @bitCast(hit));
        }
        if (ends != 0) return i + @ctz(ends);
    }
    while (i < bytes.len) : (i += 1) {
        switch (bytes[i]) {
            0x07, 0x18, 0x1A, 0x1B => return i,
            else => {},
        }
    }
    return i;
}

test "a string body past the cap is refused, one at the cap is not" {
    const a = std.testing.allocator;
    const Got = struct {
        body: usize = 0,
        errors: usize = 0,
        fn emit(user: ?*anyopaque, ev: Event) void {
            const self: *@This() = @ptrCast(@alignCast(user.?));
            var mut = ev;
            defer mut.deinit(std.testing.allocator);
            switch (ev) {
                .apc => |p| self.body = p.bytes.len,
                .parse_error => self.errors += 1,
                else => {},
            }
        }
    };
    var p = Parser.init(a);
    defer p.deinit();
    try std.testing.expectEqual(16 << 20, p.string_max);
    p.string_max = 64 << 10;
    const chunk = try a.alloc(u8, p.string_max / 2);
    defer a.free(chunk);
    @memset(chunk, 'x');
    var got: Got = .{};
    for ([_][]const u8{ "\x1b_", chunk, chunk, "\x1b\\" }) |bytes| p.advance(bytes, Got.emit, &got);
    try std.testing.expectEqual(p.string_max, got.body);
    try std.testing.expectEqual(@as(usize, 0), got.errors);
    got = .{};
    for ([_][]const u8{ "\x1b_", chunk, chunk, "y\x1b\\" }) |bytes| p.advance(bytes, Got.emit, &got);
    try std.testing.expectEqual(@as(usize, 0), got.body);
    try std.testing.expectEqual(@as(usize, 1), got.errors);
}

test "scanPrintable: how many bytes are text" {
    const long: [256]u8 = @splat('x');
    for ([_]struct { []const u8, usize }{
        .{ "Hello, world! The quick brown fo", 32 },
        .{ "Hello\nWorld", 5 },
        .{ "abc\x1b[1m", 3 },
        .{ "abc\x7Fdef", 3 },
        .{ "\u{E9}\u{4E2D}", 5 }, // UTF-8 is
        .{ "\x00abc", 0 },
        .{ "", 0 },
        .{ &long, 256 },
        .{ long[0..200] ++ "\x07" ++ long[0..55], 200 },
    }) |case| try std.testing.expectEqual(case[1], scanPrintable(case[0]));
}

// ── Tests ────────────────────────────────────────────────────────

/// What a parser emits, as text: `print(Hi) execute(0d) csi(?1$p) esc(7)
/// osc(0;title) apc(Gi=1) dcs(1$q body) error(osc_truncated)`. Prints
/// that follow each other are one, however the bytes were cut.
const TestLog = struct {
    out: std.ArrayList(u8) = .empty,
    printing: bool = false,

    fn deinit(self: *TestLog) void {
        self.out.deinit(std.testing.allocator);
    }

    fn emit(ctx: ?*anyopaque, ev: Event) void {
        const self: *TestLog = @ptrCast(@alignCast(ctx.?));
        var mut = ev;
        defer mut.deinit(std.testing.allocator);
        self.write(ev) catch @panic("out of memory");
    }

    fn write(self: *TestLog, ev: Event) !void {
        const a = std.testing.allocator;
        if (ev == .print_run and self.printing) {
            self.out.items.len -= 1; // the ')' it goes in front of
        } else {
            if (self.out.items.len > 0) try self.out.append(a, ' ');
            try self.out.print(a, "{s}(", .{switch (ev) {
                .print_run => "print",
                .esc_final => "esc",
                .parse_error => "error",
                else => @tagName(ev),
            }});
        }
        self.printing = ev == .print_run;
        switch (ev) {
            .print_run => |run| try self.out.appendSlice(a, run.bytes[0..run.len]),
            .execute => |b| try self.out.print(a, "{x:0>2}", .{b}),
            .csi => |csi| {
                if (csi.private != 0) try self.out.append(a, csi.private);
                for (csi.params[0..csi.n_params], 0..) |param, i| {
                    if (i > 0) try self.out.append(a, if (csi.isSub(i)) ':' else ';');
                    try self.out.print(a, "{d}", .{param});
                }
                try self.out.print(a, "{s}{c}", .{ csi.intermediates[0..csi.n_intermediates], csi.final });
            },
            .esc_final => |esc| try self.out.print(a, "{s}{c}", .{ esc.intermediates[0..esc.n_intermediates], esc.final }),
            .osc, .apc => |string| try self.out.appendSlice(a, string.bytes),
            .dcs => |dcs| {
                for (dcs.proto.params[0..dcs.proto.n_params], 0..) |param, i| {
                    try self.out.print(a, "{s}{d}", .{ if (i > 0) ";" else "", param });
                }
                try self.out.print(a, "{s}{c} {s}", .{ dcs.proto.intermediates[0..dcs.proto.n_intermediates], dcs.proto.final, dcs.body });
            },
            .parse_error => |e| try self.out.appendSlice(a, @tagName(e.kind)),
            else => unreachable,
        }
        try self.out.append(a, ')');
    }
};

test "bytes become the same events whole, split and byte by byte" {
    // Every terminator, at offsets on both sides of a 16-byte chunk;
    // bodies carry control bytes, DEL and a raw 0x9C.
    const long = "0123456789abcdef\x01\n\x7f\xe2\x9c\x93tail of a body longer than two chunks";
    for ([_][2][]const u8{
        .{ "Hi\r\n", "print(Hi) execute(0d) execute(0a)" },
        .{ "\x1b7", "esc(7)" },
        .{ "\x1b[10;20H", "csi(10;20H)" },
        .{ "\x1b[1;38;2;255;128;0m", "csi(1;38;2;255;128;0m)" },
        .{ "\x1b[38:2:255:128:0m", "csi(38:2:255:128:0m)" },
        .{ "\x1b[?1049h", "csi(?1049h)" },
        .{ "\x1b[?1$p", "csi(?1$p)" },
        // An omitted last parameter counts.
        .{ "\x1b[31;m", "csi(31;0m)" },
        .{ "\x1b[;m", "csi(0;0m)" },
        .{ "\x1b[4:m", "csi(4:0m)" },
        .{ "\x1b[1;$p", "csi(1;0$p)" },
        // CAN and a new ESC end a sequence unfinished.
        .{ "\x1b[10;\x18A", "execute(18) print(A)" },
        .{ "\x1b[12;\x1b[1;1H", "csi(1;1H)" },
        // No parameters after an intermediate byte, no private marker
        // after a parameter, and nothing after that revives it.
        .{ "\x1b[1 2m", "" },
        .{ "\x1b[1 ;m", "" },
        .{ "\x1b[1?2$m", "" },
        // Of the two bytes that end a string the ESC does it; the \ is a
        // command of its own that nobody knows.
        .{ "\x1bP1$2qbad\x1b\\", "esc(\\)" },
        .{ "\x1bP1$;qbad\x1b\\", "esc(\\)" },
        // DEL within a sequence is ignored.
        .{ "\x1b[1\x7f;2H\x1bP1\x00;\x7fqbody\x07", "csi(1;2H) dcs(1;0q body)" },
        .{ "a\x1b]2;" ++ long ++ "\x07b", "print(a) osc(2;" ++ long ++ ") print(b)" },
        .{ "\x1b]0;sketerm\x1b\\", "osc(0;sketerm) esc(\\)" },
        .{ "\x1b_G" ++ long ++ "\x1b\\c", "apc(G" ++ long ++ ") esc(\\) print(c)" },
        .{ "\x1bPq" ++ long ++ "\x1b\\d", "dcs(q " ++ long ++ ") esc(\\) print(d)" },
        .{ "\x1b]2;0123456789abcde\x18e", "execute(18) print(e)" },
        .{ "\x1b_0123456789abcdef\x1af", "execute(1a) print(f)" },
        .{ "\x1b]\x07g", "osc() print(g)" },
    }) |case| {
        const input, const events = case;
        for ([_]usize{ input.len, 1, 7, 17 }) |step| {
            var log: TestLog = .{};
            defer log.deinit();
            var p = Parser.init(std.testing.allocator);
            defer p.deinit();
            var i: usize = 0;
            while (i < input.len) : (i += step) p.advance(input[i..@min(i + step, input.len)], TestLog.emit, &log);
            try std.testing.expectEqualStrings(events, log.out.items);
        }
    }
}

test "incomplete string commands are refused and the next command recovers" {
    for ([_][2][]const u8{
        .{ "\x1b]0;partial", "error(osc_truncated) osc(0;complete)" },
        .{ "\x1b_Gpartial", "error(apc_truncated) osc(0;complete)" },
        .{ "\x1bPqpartial", "error(dcs_truncated) osc(0;complete)" },
    }) |case| {
        var p = Parser.init(std.testing.allocator);
        defer p.deinit();
        var log: TestLog = .{};
        defer log.deinit();
        p.advance(case[0], TestLog.emit, &log);
        p.osc_truncated = true;
        p.advance("\x07\x1b]0;complete\x07", TestLog.emit, &log);
        try std.testing.expectEqualStrings(case[1], log.out.items);
    }
}

test "string dispatch reports allocation failure without emitting a partial payload" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var p = Parser.init(failing.allocator());
    defer p.deinit();
    var log: TestLog = .{};
    defer log.deinit();
    p.advance("\x1b]0;complete", TestLog.emit, &log);
    failing.fail_index = failing.alloc_index;
    p.advance("\x07", TestLog.emit, &log);
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqualStrings("error(osc_truncated)", log.out.items);
    try std.testing.expectEqual(State.ground, p.state);
}

// VT52 mode: ESC <letter> dispatches as VT52 commands.
test "VT52 mode: ESC and a letter is a command, ESC < leaves it" {
    for ([_]struct { []const u8, []const u8, bool }{
        // bytes, events, still in VT52 mode
        .{ "\x1bA", "csi(A)", true },
        .{ "\x1bY\x22\x23", "csi(3;4H)", true }, // row 2, column 3, counted from a space
        .{ "\x1b<", "", false },
        // An address that is broken off cannot consume the next command.
        .{ "\x1bY\x18\x1b<", "execute(18)", false },
        .{ "\x1bY!\x1a\x1b<", "execute(1a)", false },
        .{ "\x1bY\x1b<", "", false },
    }) |case| {
        const bytes, const events, const vt52 = case;
        var p = Parser.init(std.testing.allocator);
        defer p.deinit();
        p.vt52_mode = true;
        var log: TestLog = .{};
        defer log.deinit();
        p.advance(bytes, TestLog.emit, &log);
        try std.testing.expectEqualStrings(events, log.out.items);
        try std.testing.expectEqual(vt52, p.vt52_mode);
        try std.testing.expectEqual(0, p.vt52_y_state);
        try std.testing.expectEqual(State.ground, p.state);
    }
}
