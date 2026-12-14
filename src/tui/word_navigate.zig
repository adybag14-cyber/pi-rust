//! Portable Unicode word movements for an explicitly qualified subset.
//! Other inputs keep the existing ECMAScript-whitespace editor fallback;
//! this adapter does not implement ICU dictionary or locale segmentation.
const std = @import("std");
const wb = @import("word_boundary.zig");
const space = @import("../agent/command_space.zig");
const limit = 8192;
const punctuation = "(){}[]<>.,;:'\"!?+-=*/\\|&%^$#@~\x60";

fn supported(text: []const u8) bool {
    if (text.len == 0 or text.len > limit) return false;
    var non_ascii_word = false;
    var connector = false;
    var combining = false;
    var at: usize = 0;
    while (at < text.len) {
        const unit = wb.scalarAt(text, at, .editor);
        const cp = unit.code;
        at = unit.end;
        if (cp < 128) {
            connector = connector or cp == '_';
            continue;
        }
        // Preserve legacy behavior for ambiguous in-word whitespace.
        if (cp == 0x202f or cp == 0xfeff) return false;
        if (space.isSpace(cp)) continue;
        if (unit.kind == .extend and cp >= 0x0300 and cp <= 0x036f) {
            combining = true;
            continue;
        }
        const common = (cp >= 0x00c0 and cp <= 0x02af) or (cp >= 0x0370 and cp <= 0x052f) or (cp >= 0x1e00 and cp <= 0x1fff);
        if (common and unit.kind.wordLike()) {
            non_ascii_word = true;
            continue;
        }
        switch (cp) {
            0x00ab, 0x00b7, 0x00bb, 0x2010...0x2015, 0x2018...0x201f, 0x2022, 0x2026, 0xff01, 0xff1a, 0xff1f => {},
            else => return false,
        }
    }
    return non_ascii_word and !(connector and combining);
}

const Class = enum { whitespace, word, other };
fn class(text: []const u8) Class {
    var at: usize = 0;
    var word = false;
    var connectors: usize = 0;
    while (at < text.len) {
        const unit = wb.scalarAt(text, at, .editor);
        if (space.isSpace(unit.code)) return .whitespace;
        word = word or unit.kind.wordLike();
        if (unit.kind == .extendnumlet) connectors += 1;
        at = unit.end;
    }
    return if (word or connectors >= 2) .word else .other;
}

fn afterPunctuation(text: []const u8) usize {
    var at = text.len;
    while (at > 0) {
        at -= 1;
        if (std.mem.indexOfScalar(u8, punctuation, text[at]) != null) return at + 1;
    }
    return 0;
}

/// Segment the caret's prefix/suffix, not the entire line first. The caller
/// keeps extended graphemes intact; null means use the established fallback.
pub fn step(text: []const u8, here: usize, forward: bool) ?usize {
    if (here > text.len) return null;
    const side = if (forward) text[here..] else text[0..here];
    if (!supported(side)) return null;
    var iter = wb.Iterator{ .text = side, .profile = .editor };
    var from = iter.next().?;
    var previous_other = false;
    var result: usize = 0;
    while (iter.next()) |end| {
        const segment = side[from..end];
        const category = class(segment);
        if (forward) {
            switch (category) {
                .whitespace => if (previous_other) return here + from,
                .word => return here + from + if (previous_other) 0 else (std.mem.indexOfAny(u8, segment, punctuation) orelse segment.len),
                .other => previous_other = true,
            }
        } else {
            switch (category) {
                .whitespace => previous_other = false,
                .word => {
                    result = from + afterPunctuation(segment);
                    previous_other = false;
                },
                .other => {
                    if (!previous_other) result = from;
                    previous_other = true;
                },
            }
        }
        from = end;
    }
    return if (forward) here + side.len else result;
}

test "terminal Unicode words preserve punctuation, bytes and documented fallback" {
    const t = std.testing;
    const latin = "café-au-lait";
    try t.expectEqual(@as(?usize, "café".len), step(latin, 0, true));
    try t.expectEqual(@as(?usize, 0), step(latin, "café".len, false));
    const greek = "αβ:γδ";
    try t.expectEqual(@as(?usize, "αβ".len), step(greek, 0, true));
    try t.expectEqual(@as(?usize, "αβ:".len), step(greek, greek.len, false));
    const joined = "é·δ";
    try t.expectEqual(@as(?usize, joined.len), step(joined, 0, true));
    const accents = "e\u{0301}lan—π";
    try t.expectEqual(@as(?usize, "e\u{0301}lan".len), step(accents, 0, true));
    const cyrillic = "ё—тест";
    try t.expectEqual(@as(?usize, "ё—".len), step(cyrillic, cyrillic.len, false));
    try t.expectEqual(@as(?usize, null), step("ไทยé", 0, true));
    try t.expectEqual(@as(?usize, null), step("é東京", 0, true));
    try t.expectEqual(@as(?usize, null), step("é\u{202f}δ", 0, true));
    try t.expectEqual(@as(?usize, null), step("é_" ** 3000, 0, true));
}
