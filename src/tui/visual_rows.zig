//! Visual rows for the bounded literal editor. A row is a view of the
//! original UTF-8 bytes: wrapping never adds, deletes or splits a grapheme.
const std = @import("std");
const clusters = @import("grapheme.zig");
const word_space = @import("../agent/command_space.zig");

pub const Row = struct {
    begin: usize,
    end: usize,
    logical_end: bool,

    pub fn owns(self: Row, cursor: usize) bool {
        return self.begin <= cursor and (cursor < self.end or (cursor == self.end and self.logical_end));
    }
};

pub const Rows = struct {
    text: []const u8,
    width: usize,
    pos: usize = 0,
    lf: usize = 0,
    line_end: usize = 0,
    done: bool = false,

    pub fn init(text: []const u8, width: usize) Rows {
        var result = Rows{ .text = text, .width = @max(1, width) };
        result.startLine();
        return result;
    }

    fn startLine(self: *Rows) void {
        self.lf = std.mem.indexOfScalarPos(u8, self.text, self.pos, '\n') orelse self.text.len;
        self.line_end = self.lf;
        if (self.lf < self.text.len and self.lf > self.pos and self.text[self.lf - 1] == '\r') self.line_end -= 1;
    }

    pub fn next(self: *Rows) ?Row {
        if (self.done) return null;
        const begin = self.pos;
        var end = begin;
        var remaining = self.width;
        var wrap_at: ?usize = null;
        var seen_content = false;
        while (end < self.line_end) {
            const next_end = clusters.next(self.text[0..self.line_end], end);
            remaining = clusters.remainingCells(self.text[end..next_end], remaining) orelse {
                // An oversized cluster may be clipped by the renderer,
                // but it owns a row and cannot prevent forward progress.
                if (end == begin) {
                    end = next_end;
                } else if (wrap_at) |space| {
                    end = space;
                }
                break;
            };
            if (word_space.width(self.text[end..next_end]) == 0) {
                seen_content = true;
            } else if (seen_content) {
                wrap_at = next_end;
            }
            end = next_end;
        }
        const logical_end = end == self.line_end;
        self.pos = end;
        if (logical_end) {
            if (self.lf == self.text.len) {
                self.done = true;
            } else {
                self.pos = self.lf + 1;
                self.startLine();
            }
        }
        return .{ .begin = begin, .end = end, .logical_end = logical_end };
    }
};

pub const View = struct {
    rows: [5]Row = undefined,
    len: usize = 0,
    selected: usize = 0,
    above: bool = false,
    below: bool = false,
};

/// Locate the caret and fit at most five visual rows. Memory is constant;
/// the caller separately controls the size and validity of the UTF-8 draft.
pub fn viewport(text: []const u8, width: usize, cursor: usize) ?View {
    if (cursor > text.len) return null;
    var it = Rows.init(text, width);
    var history: [4]Row = undefined;
    var prior: usize = 0;
    var found: ?Row = null;
    while (it.next()) |row| {
        if (row.owns(cursor)) {
            found = row;
            break;
        }
        history[prior % history.len] = row;
        prior += 1;
    }
    const active = found orelse return null;

    var following: [4]Row = undefined;
    var n: usize = 0;
    while (n < following.len) : (n += 1) following[n] = it.next() orelse break;
    const old_rows = @min(prior, @max(2, 4 - n));
    const new_rows = @min(n, 4 - old_rows);
    var view = View{
        .len = old_rows + new_rows + 1,
        .selected = old_rows,
        .above = prior > old_rows,
        .below = n > new_rows or !it.done,
    };
    for (0..old_rows) |index| view.rows[index] = history[(prior - old_rows + index) % history.len];
    view.rows[old_rows] = active;
    @memcpy(view.rows[old_rows + 1 .. view.len], following[0..new_rows]);
    return view;
}

pub const Move = struct { origin: Row, target: Row };

/// Move between rows with constant memory. Stop once the origin
/// and target are known, rather than scanning the untouched tail.
pub fn vertical(text: []const u8, width: usize, cursor: usize, up: bool, distance: usize) ?Move {
    if (cursor > text.len) return null;
    var rows = Rows.init(text, width);
    var lag = rows;
    var target: ?Row = null;
    var index: usize = 0;
    while (rows.next()) |row| : (index += 1) {
        if (up and distance != 0) {
            if (index >= distance) {
                target = lag.next() orelse return null;
            } else if (index == 0) {
                target = row; // Clamp moves beyond the first row.
            }
        }
        if (!row.owns(cursor)) continue;
        if (distance == 0) return .{ .origin = row, .target = row };
        if (up) return .{ .origin = row, .target = target orelse return null };
        var at = row;
        var remaining = distance;
        while (remaining != 0) : (remaining -= 1) at = rows.next() orelse break;
        return .{ .origin = row, .target = at };
    }
    return null;
}

test "bounded traversal visual movement agrees with a materialized row oracle" {
    const t = std.testing;
    const corpus = [_][]const u8{ "", "a b c d e longword", "red\u{a0}blue\r\n\nlast\n", "👩‍💻a e\u{301} 가🇬🇧\none two three", "one\nonly-end\r\n" };
    for (corpus) |text| for ([_]usize{ 0, 1, 2, 4, 11, 320 }) |width| {
        var all: [64]Row = undefined;
        var it = Rows.init(text, width);
        var len: usize = 0;
        while (it.next()) |row| : (len += 1) {
            try t.expect(len < all.len);
            all[len] = row;
        }
        for (0..text.len + 2) |cursor| {
            var origin: ?usize = null;
            for (all[0..len], 0..) |row, i| if (row.owns(cursor)) {
                origin = i;
            };
            for ([_]bool{ false, true }) |up| for ([_]usize{ 0, 1, 2, 3, 9, std.math.maxInt(usize) }) |distance| {
                const found = vertical(text, width, cursor, up, distance);
                if (origin) |i| {
                    const target = if (up) i -| distance else @min(len - 1, i +| distance);
                    try t.expectEqualDeep(Move{ .origin = all[i], .target = all[target] }, found orelse return error.MissingVisualMove);
                } else try t.expect(found == null);
            };
        }
    };
}

test "visual rows wrap at a fitting separator without losing source bytes" {
    const t = std.testing;
    const text = "alpha beta\nnext";
    const v = viewport(text, 7, 6).?;
    try t.expectEqual(3, v.len);
    try t.expectEqual(1, v.selected);
    const first = v.rows[0];
    try t.expectEqualStrings("alpha ", text[first.begin..first.end]);
    const back = vertical(text, 7, 6, true, 1).?;
    try t.expectEqual(first, back.target);
    const far = vertical(text, 7, 0, false, 100).?;
    try t.expectEqualStrings("next", text[far.target.begin..far.target.end]);
    const indented = "  xxxxx";
    const first_indented = viewport(indented, 4, 0).?.rows[0];
    try t.expectEqualStrings("  xx", indented[first_indented.begin..first_indented.end]);
}

test "visual rows distinguish a wrap edge, CRLF and a trailing empty line" {
    const t = std.testing;
    const text = "012345678\nnext\r\n";
    const v = viewport(text, 4, 4).?;
    try t.expectEqual(5, v.len);
    try t.expectEqual(1, v.selected);
    try t.expect(!v.above and !v.below);
    const values: []const []const u8 = &.{ "0123", "4567", "8", "next", "" };
    for (v.rows[0..v.len], values) |row, expected| try t.expectEqualStrings(expected, text[row.begin..row.end]);
    try t.expectEqual(3, viewport(text, 4, 14).?.selected);
    try t.expect(viewport(text, 4, 15) == null);
    try t.expectEqual(4, viewport(text, 4, 16).?.selected);
}

test "visual rows preserve oversized graphemes and use a constant five-row window" {
    const t = std.testing;
    const text = "a\nb\n👩‍💻xéz\nc\nd\ne\nf";
    const active = viewport(text, 4, 4).?;
    try t.expectEqual(5, active.len);
    try t.expectEqual(2, active.selected);
    try t.expect(!active.above and active.below);
    try t.expectEqualStrings("👩‍💻", text[active.rows[2].begin..active.rows[2].end]);
    try t.expectEqualStrings("xéz", text[active.rows[3].begin..active.rows[3].end]);
    const last = viewport(text, 4, text.len).?;
    try t.expectEqual(4, last.selected);
    try t.expect(last.above and !last.below);
}
