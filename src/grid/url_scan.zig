//! Hand-rolled URL detector for cell rows. Finds `http://` or
//! `https://` followed by URL-allowed characters; trims trailing
//! sentence punctuation. Bounded, allocation-free per-row.
//!
//! Used by the renderer to draw an underline + change cursor on
//! hover for plain-text URLs that the shell didn't wrap in OSC 8.

const std = @import("std");
const cell_mod = @import("cell.zig");
const Cell = @import("cell.zig").Cell;

pub const Match = struct {
    /// Inclusive start column.
    col_start: u16,
    /// Exclusive end column (col_end - col_start = visible width).
    col_end: u16,
};

/// Scan one logical row of cells for URLs. Caller-provided
/// `out` buffer receives matches; returns the count written.
/// Caller sizes `out` (typical: 8 matches per row is plenty).
///
/// Cells whose `flags & cell_mod.FLAG_HAS_LINK != 0` already carry an OSC 8
/// hyperlink — skip those ranges so we don't double-decorate.
pub fn scanRow(cells: []const Cell, out: []Match) usize {
    var n: usize = 0;
    var col: usize = 0;

    while (col + 7 < cells.len and n < out.len) {
        // Cheap prefilter: the first character has to be 'h'.
        if (cells[col].rune != 'h') {
            col += 1;
            continue;
        }
        // Skip into-OSC-8 hyperlink runs entirely — leave them to the
        // explicit-link rendering path.
        if ((cells[col].flags & cell_mod.FLAG_HAS_LINK) != 0) {
            col += 1;
            continue;
        }
        const scheme_len = matchScheme(cells, col);
        if (scheme_len == 0) {
            col += 1;
            continue;
        }
        const start: u16 = @intCast(col);
        var end: usize = col + scheme_len;
        while (end < cells.len and isUrlChar(cells[end].rune)) : (end += 1) {}
        // Trim trailing sentence punctuation to avoid eating periods
        // and commas that surround URLs in prose.
        while (end > col + scheme_len and isTrailingPunct(cells[end - 1].rune)) {
            end -= 1;
        }
        if (end > col + scheme_len) {
            out[n] = .{ .col_start = start, .col_end = @intCast(end) };
            n += 1;
            col = end;
        } else {
            col += 1;
        }
    }

    return n;
}

/// Returns the length of a matching scheme prefix (`http://` = 7 or
/// `https://` = 8) or 0 if no scheme matches at this column.
fn matchScheme(cells: []const Cell, col: usize) usize {
    if (col + 7 > cells.len) return 0;
    // h t t p
    if (cells[col].rune != 'h') return 0;
    if (cells[col + 1].rune != 't') return 0;
    if (cells[col + 2].rune != 't') return 0;
    if (cells[col + 3].rune != 'p') return 0;
    // Optional 's', then '://'
    if (cells[col + 4].rune == 's') {
        if (col + 8 > cells.len) return 0;
        if (cells[col + 5].rune != ':') return 0;
        if (cells[col + 6].rune != '/') return 0;
        if (cells[col + 7].rune != '/') return 0;
        return 8;
    }
    if (cells[col + 4].rune != ':') return 0;
    if (cells[col + 5].rune != '/') return 0;
    if (cells[col + 6].rune != '/') return 0;
    return 7;
}

/// Characters allowed inside a URL after the scheme. RFC 3986
/// `unreserved` + `pct-encoded` + `sub-delims` + path/query/fragment
/// punctuation.
fn isUrlChar(cp: u32) bool {
    if (cp >= 'A' and cp <= 'Z') return true;
    if (cp >= 'a' and cp <= 'z') return true;
    if (cp >= '0' and cp <= '9') return true;
    return switch (cp) {
        '-',
        '.',
        '_',
        '~', // unreserved
        ':',
        '/',
        '?',
        '#',
        '[',
        ']',
        '@', // gen-delims
        '!',
        '$',
        '&',
        '\'',
        '(',
        ')',
        '*',
        '+',
        ',',
        ';',
        '=', // sub-delims
        '%', // pct-encoded leader
        => true,
        else => false,
    };
}

/// Punctuation we trim from the end of a matched URL because it's
/// almost always a sentence terminator, not part of the link.
fn isTrailingPunct(cp: u32) bool {
    return switch (cp) {
        '.', ',', ';', ':', '?', '!', ')', ']', '}', '\'', '"' => true,
        else => false,
    };
}

const testing = std.testing;

fn cellsFromAscii(allocator: std.mem.Allocator, ascii: []const u8) ![]Cell {
    const cells = try allocator.alloc(Cell, ascii.len);
    for (ascii, 0..) |b, i| {
        cells[i] = .{ .rune = b };
    }
    return cells;
}

test "scanRow: which words are links" {
    const cases = [_]struct { []const u8, []const []const u8 }{
        .{ "see http://example.com today", &.{"http://example.com"} },
        .{ "Visit https://x.io.", &.{"https://x.io"} },
        .{ "http://a.b and https://c.d", &.{ "http://a.b", "https://c.d" } },
        .{ "no link here at all", &.{} },
        .{ "ftp://x.y", &.{} },
    };
    for (cases) |case| {
        const row, const want = case;
        const cells = try cellsFromAscii(testing.allocator, row);
        defer testing.allocator.free(cells);
        var matches: [4]Match = undefined;
        const n = scanRow(cells, &matches);
        try testing.expectEqual(want.len, n);
        for (want, matches[0..n]) |link, match| try testing.expectEqualStrings(link, row[match.col_start..match.col_end]);
        // Cells an OSC 8 link covers already are left alone.
        for (cells) |*cell| cell.flags |= cell_mod.FLAG_HAS_LINK;
        try testing.expectEqual(0, scanRow(cells, &matches));
    }
}
