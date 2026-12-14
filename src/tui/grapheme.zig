//! Unicode 17.0.0 extended grapheme boundaries, UAX #29 revision 47.
//! https://www.unicode.org/reports/tr29/tr29-47.html#Grapheme_Cluster_Break_Rules
//! Input is validated UTF-8. Positions and results are byte offsets. No
//! normalization: the prompt must contain exactly the bytes the user typed.
const std = @import("std");
const transitions = @import("grapheme_data.zig").transitions;

// Encoding shared with tools/native/ucd.zig.
const Break = enum(u4) { other, cr, lf, control, extend, zwj, ri, prepend, spacing_mark, l, v, t, lv, lvt };
const Indic = enum(u2) { none, consonant, linker, extend };
const Props = struct {
    kind: Break,
    indic: Indic = .none,
    pictographic: bool = false,

    fn control(self: Props) bool {
        return self.kind == .cr or self.kind == .lf or self.kind == .control;
    }
};

fn properties(cp: u21) Props {
    if (cp < 128) return .{ .kind = switch (cp) {
        10 => .lf,
        13 => .cr,
        0...9, 11, 12, 14...31, 127 => .control,
        else => .other,
    } };
    if (cp >= 0xac00 and cp <= 0xd7a3) return .{ .kind = if ((cp - 0xac00) % 28 == 0) .lv else .lvt };
    var low: usize = 0;
    var high: usize = transitions.len;
    while (low + 1 < high) {
        const i = low + (high - low) / 2;
        if (transitions[i] >> 8 <= cp) low = i else high = i;
    }
    const bits = transitions[low];
    return .{
        .kind = @enumFromInt(@as(u4, @truncate(bits))),
        .indic = @enumFromInt(@as(u2, @truncate(bits >> 4))),
        .pictographic = bits & 64 != 0,
    };
}

/// Reuse the exact Unicode 17 Extended_Pictographic bit for word rules.
pub fn isPictographic(value: u21) bool {
    return properties(value).pictographic;
}

fn before(text: []const u8, cursor: usize) usize {
    var i = cursor - 1;
    while (i != 0 and text[i] & 0xc0 == 0x80) i -= 1;
    return i;
}

fn after(text: []const u8, cursor: usize) usize {
    return cursor + (std.unicode.utf8ByteSequenceLength(text[cursor]) catch unreachable);
}

fn at(text: []const u8, i: usize) Props {
    if (text[i] < 0x80) return properties(text[i]);
    const cp = std.unicode.utf8Decode(text[i..after(text, i)]) catch unreachable;
    return properties(cp);
}

/// Is there a cluster break at this scalar boundary? Only GB9c/11/12/13
/// require looking further left than the immediately preceding scalar.
pub fn boundary(text: []const u8, cursor: usize) bool {
    if (cursor == 0 or cursor == text.len) return true;
    if (text[cursor] < 0x80 and text[cursor - 1] < 0x80)
        return text[cursor - 1] != '\r' or text[cursor] != '\n';
    const left = before(text, cursor);
    const a = at(text, left);
    const b = at(text, cursor);
    if (a.control() or b.control()) return true;
    switch (a.kind) {
        .l => if (b.kind == .l or b.kind == .v or b.kind == .lv or b.kind == .lvt) return false,
        .lv, .v => if (b.kind == .v or b.kind == .t) return false,
        .lvt, .t => if (b.kind == .t) return false,
        .prepend => return false,
        else => {},
    }
    if (b.kind == .extend or b.kind == .zwj or b.kind == .spacing_mark) return false;
    if (b.indic == .consonant) {
        var linker = false;
        var i = cursor;
        while (i > 0) {
            i = before(text, i);
            switch (at(text, i).indic) {
                .linker => linker = true,
                .extend => {},
                .consonant => return !linker,
                .none => break,
            }
        }
    }
    if (a.kind == .zwj and b.pictographic) {
        var i = left;
        while (i > 0) {
            i = before(text, i);
            const p = at(text, i);
            if (p.kind != .extend) return !p.pictographic;
        }
    }
    if (a.kind == .ri and b.kind == .ri) {
        // The regional indicator block is a contiguous UTF-8 range.
        var i = left;
        var odd = true;
        while (i >= 4 and std.mem.eql(u8, text[i - 4 .. i - 1], "\xf0\x9f\x87") and text[i - 1] >= 0xa6 and text[i - 1] <= 0xbf) {
            i -= 4;
            odd = !odd;
        }
        return !odd;
    }
    return true;
}

pub fn previous(text: []const u8, cursor: usize) usize {
    var i = cursor;
    while (i > 0) {
        i = before(text, i);
        if (boundary(text, i)) break;
    }
    return i;
}

/// Advance from a cluster boundary. Starting a fresh slice here also
/// keeps a forward pass over a long regional-indicator run linear.
pub fn next(text: []const u8, cursor: usize) usize {
    if (cursor == text.len) return cursor;
    const rest = text[cursor..];
    return cursor + ceil(rest, after(rest, 0));
}

/// Snap forward when an edit joins two formerly separate clusters.
pub fn ceil(text: []const u8, cursor: usize) usize {
    var i = cursor;
    while (!boundary(text, i)) i = after(text, i);
    return i;
}

pub fn count(text: []const u8) usize {
    var i: usize = 0;
    var n: usize = 0;
    while (i < text.len) : (n += 1) i = next(text, i);
    return n;
}

/// Restrict repeated reverse scans to a small display window, starting
/// only at a real break even when a mark sequence crosses the left edge.
pub fn window(text: []const u8, cursor: usize, budget: usize) usize {
    var i = cursor -| budget;
    while (i < cursor and text[i] & 0xc0 == 0x80) i += 1;
    return ceil(text, i);
}

/// Conservative bound for rendering to fixed-size frames, not wcwidth.
/// A terminal may use fewer cells for a joined or combining sequence.
pub fn cellBound(cluster: []const u8) usize {
    var total: usize = 0;
    for (cluster) |b| total +|= cellCost(b);
    return total;
}

fn cellCost(byte: u8) usize {
    return if (byte < 0x80) 1 else if (byte >= 0xc0) 2 else 0;
}

/// Reserve display cells without first computing a possibly oversized
/// aggregate. A cluster either fits intact or must be clipped entirely.
pub fn remainingCells(cluster: []const u8, budget: usize) ?usize {
    var remaining = budget;
    for (cluster) |byte| {
        const cost = cellCost(byte);
        if (cost > remaining) return null;
        remaining -|= cost;
    }
    return remaining;
}

test "display-cell reservation fits complete ASCII and Unicode clusters" {
    const t = std.testing;
    try t.expectEqual(@as(?usize, 0), remainingCells("", 0));
    try t.expectEqual(@as(?usize, 1), remainingCells("abc", 4));
    try t.expectEqual(@as(?usize, null), remainingCells("abc", 2));
    try t.expectEqual(@as(?usize, 0), remainingCells("\u{03c0}", 2));
    try t.expectEqual(@as(?usize, null), remainingCells("\u{03c0}", 1));
}

test "Unicode 17 extended grapheme fixtures in both directions" {
    try verifyFixtures(@embedFile("grapheme_cases.txt"), 766);
}

/// Test helper shared with the optional Intl.Segmenter differential check.
/// Each fixture is a line of hex scalars joined by hyphens within a cluster.
pub fn verifyFixtures(data: []const u8, expected_count: usize) !void {
    const t = std.testing;
    var rows = std.mem.tokenizeAny(u8, data, "\r\n");
    var cases: usize = 0;
    while (rows.next()) |line| {
        var bytes: [128]u8 = undefined;
        var expected: [32]usize = undefined;
        var n: usize = 0;
        var size: usize = 0;
        var groups = std.mem.tokenizeScalar(u8, line, ' ');
        while (groups.next()) |group| {
            if (n + 1 >= expected.len) return error.FixtureTooLarge;
            expected[n] = size;
            n += 1;
            var scalars = std.mem.tokenizeScalar(u8, group, '-');
            while (scalars.next()) |s| {
                if (size + 4 > bytes.len) return error.FixtureTooLarge;
                size += try std.unicode.utf8Encode(try std.fmt.parseInt(u21, s, 16), bytes[size..]);
            }
        }
        expected[n] = size;
        const text = bytes[0..size];
        errdefer std.debug.print("GraphemeBreakTest case {d}: {s}\n", .{ cases + 1, line });
        for (0..n) |i| {
            try t.expectEqual(expected[i + 1], next(text, expected[i]));
            try t.expectEqual(expected[i], previous(text, expected[i + 1]));
        }
        try t.expectEqual(n, count(text));
        cases += 1;
    }
    try t.expectEqual(expected_count, cases);
}

test "horizontal viewport never starts inside a long cluster" {
    const marks = "a" ++ "\u{0301}" ** 1200 ++ "z";
    try std.testing.expectEqual(marks.len - 1, window(marks, marks.len, 15));
    try std.testing.expectEqual(marks.len - 1, ceil(marks, 1));
    try std.testing.expectEqual(2, count(marks));
}
