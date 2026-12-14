//! ASCII word boundaries for the terminal editor. Return null when the
//! relevant run meets non-ASCII text so the Unicode-aware fallback owns it.
//! The accepted ASCII classes mirror the pinned upstream terminal oracle;
//! this does not claim locale or Intl.Segmenter parity for Unicode words.
const std = @import("std");

const Run = struct { end: usize, word: bool };

fn byteAt(text: []const u8, cursor: usize, forward: bool) ?u8 {
    if (forward) return if (cursor < text.len) text[cursor] else null;
    return if (cursor > 0) text[cursor - 1] else null;
}

fn advance(cursor: usize, forward: bool) usize {
    return if (forward) cursor + 1 else cursor - 1;
}

fn space(byte: u8) bool {
    return byte == ' ' or (byte >= 0x09 and byte <= 0x0d);
}

fn run(text: []const u8, original: usize, forward: bool) ?Run {
    var pos = original;
    var alpha_numeric = false;
    while (byteAt(text, pos, forward)) |byte| {
        if (byte >= 0x80) return null;
        const alnum = std.ascii.isAlphanumeric(byte);
        if (!alnum and byte != '_') break;
        alpha_numeric = alpha_numeric or alnum;
        pos = advance(pos, forward);
    }
    const span = @max(pos, original) - @min(pos, original);
    return .{ .end = pos, .word = alpha_numeric or span > 1 };
}

pub fn step(text: []const u8, original: usize, forward: bool) ?usize {
    if (original > text.len) return null;
    var pos = original;
    while (byteAt(text, pos, forward)) |byte| {
        if (byte >= 0x80) return null;
        if (!space(byte)) break;
        pos = advance(pos, forward);
    }
    const first = run(text, pos, forward) orelse return null;
    if (first.word) return first.end;
    while (byteAt(text, pos, forward)) |byte| {
        if (byte >= 0x80) return null;
        if (space(byte)) break;
        const current = run(text, pos, forward) orelse return null;
        if (current.word) break;
        pos = if (current.end == pos) advance(pos, forward) else current.end;
    }
    return pos;
}

test "ASCII word steps preserve punctuation and contextual underscore boundaries" {
    const t = std.testing;
    const cases = [_]struct { source: []const u8, expected: []const [2]u8 }{
        .{ .source = "a+b", .expected = &.{ .{ 0, 1 }, .{ 0, 2 }, .{ 1, 3 }, .{ 2, 3 } } },
        .{ .source = "foo-bar", .expected = &.{ .{ 0, 3 }, .{ 0, 3 }, .{ 0, 3 }, .{ 0, 4 }, .{ 3, 7 }, .{ 4, 7 }, .{ 4, 7 }, .{ 4, 7 } } },
        .{ .source = "can't", .expected = &.{ .{ 0, 3 }, .{ 0, 3 }, .{ 0, 3 }, .{ 0, 4 }, .{ 3, 5 }, .{ 4, 5 } } },
        .{ .source = "x55.3", .expected = &.{ .{ 0, 3 }, .{ 0, 3 }, .{ 0, 3 }, .{ 0, 4 }, .{ 3, 5 }, .{ 4, 5 } } },
        .{ .source = "a__b", .expected = &.{ .{ 0, 4 }, .{ 0, 4 }, .{ 0, 4 }, .{ 0, 4 }, .{ 0, 4 } } },
        .{ .source = "foo_bar", .expected = &.{ .{ 0, 7 }, .{ 0, 7 }, .{ 0, 7 }, .{ 0, 7 }, .{ 0, 7 }, .{ 0, 7 }, .{ 0, 7 }, .{ 0, 7 } } },
        .{ .source = "a_+_b", .expected = &.{ .{ 0, 2 }, .{ 0, 3 }, .{ 0, 3 }, .{ 2, 5 }, .{ 2, 5 }, .{ 3, 5 } } },
        .{ .source = "x,_?", .expected = &.{ .{ 0, 1 }, .{ 0, 4 }, .{ 1, 4 }, .{ 1, 4 }, .{ 1, 4 } } },
        .{ .source = "x,__?", .expected = &.{ .{ 0, 1 }, .{ 0, 2 }, .{ 1, 4 }, .{ 1, 5 }, .{ 2, 5 }, .{ 4, 5 } } },
        .{ .source = "_", .expected = &.{ .{ 0, 1 }, .{ 0, 1 } } },
        .{ .source = "__", .expected = &.{ .{ 0, 2 }, .{ 0, 2 }, .{ 0, 2 } } },
        .{ .source = "___", .expected = &.{ .{ 0, 3 }, .{ 0, 3 }, .{ 0, 3 }, .{ 0, 3 } } },
        .{ .source = "  _:,x", .expected = &.{ .{ 0, 5 }, .{ 0, 5 }, .{ 0, 5 }, .{ 2, 5 }, .{ 2, 5 }, .{ 2, 6 }, .{ 5, 6 } } },
        .{ .source = "mail@example.test", .expected = &.{ .{ 0, 4 }, .{ 0, 4 }, .{ 0, 4 }, .{ 0, 4 }, .{ 0, 5 }, .{ 4, 12 }, .{ 5, 12 }, .{ 5, 12 }, .{ 5, 12 }, .{ 5, 12 }, .{ 5, 12 }, .{ 5, 12 }, .{ 5, 13 }, .{ 12, 17 }, .{ 13, 17 }, .{ 13, 17 }, .{ 13, 17 }, .{ 13, 17 } } },
        .{ .source = "./a/b.txt", .expected = &.{ .{ 0, 2 }, .{ 0, 2 }, .{ 0, 3 }, .{ 2, 4 }, .{ 3, 5 }, .{ 4, 6 }, .{ 5, 9 }, .{ 6, 9 }, .{ 6, 9 }, .{ 6, 9 } } },
        .{ .source = "a?!?b", .expected = &.{ .{ 0, 1 }, .{ 0, 4 }, .{ 1, 4 }, .{ 1, 4 }, .{ 1, 5 }, .{ 4, 5 } } },
        .{ .source = "9,8,7", .expected = &.{ .{ 0, 1 }, .{ 0, 2 }, .{ 1, 3 }, .{ 2, 4 }, .{ 3, 5 }, .{ 4, 5 } } },
        .{ .source = " x  y", .expected = &.{ .{ 0, 2 }, .{ 0, 2 }, .{ 1, 5 }, .{ 1, 5 }, .{ 1, 5 }, .{ 4, 5 } } },
        .{ .source = "a\tb", .expected = &.{ .{ 0, 1 }, .{ 0, 3 }, .{ 0, 3 }, .{ 2, 3 } } },
        .{ .source = "\r\nnext", .expected = &.{ .{ 0, 6 }, .{ 0, 6 }, .{ 0, 6 }, .{ 2, 6 }, .{ 2, 6 }, .{ 2, 6 }, .{ 2, 6 } } },
        .{ .source = "%%  ", .expected = &.{ .{ 0, 2 }, .{ 0, 2 }, .{ 0, 4 }, .{ 0, 4 }, .{ 0, 4 } } },
    };
    for (cases) |case| {
        try t.expectEqual(case.source.len + 1, case.expected.len);
        for (case.expected, 0..) |expected, caret| {
            try t.expectEqual(@as(?usize, @as(usize, expected[0])), step(case.source, caret, false));
            try t.expectEqual(@as(?usize, @as(usize, expected[1])), step(case.source, caret, true));
        }
    }
    try t.expectEqual(@as(?usize, null), step("café", 0, true));
    try t.expectEqual(@as(?usize, null), step("世界", "世界".len, false));
    try t.expectEqual(@as(?usize, 1), step("a\t世界", 0, true));
    try t.expectEqual(@as(?usize, null), step("", 1, false));
}
