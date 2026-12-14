//! Match all edits against the same LF view. Compatibility matching is
//! opt-in. Only selected original ranges are replaced, even on a mixed
//! Unicode line; normalization is deliberately not a content rewrite.
const std = @import("std");
const normalization = @import("normalization.zig");
const Allocator = std.mem.Allocator;

pub const Edit = struct {
    oldText: []const u8,
    newText: []const u8,
};

pub const Region = struct {
    start: usize,
    end: usize,
    replacement: []const u8,
    fn before(_: void, a: Region, b: Region) bool {
        return a.start < b.start;
    }
};

const max_fuzzy = 1024 * 1024;

fn trimEndSpace(cp: u21) bool {
    // ECMAScript WhiteSpace + LineTerminator, except LF which separates lines.
    return switch (cp) {
        0x9, 0xb...0xd, 0x20, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
        else => false,
    };
}

fn punctuation(cp: u21) u21 {
    return switch (cp) {
        0x2018...0x201b => '\'',
        0x201c...0x201f => '"',
        0x2010...0x2015, 0x2212 => '-',
        0xa0, 0x2002...0x200a, 0x202f, 0x205f, 0x3000 => ' ',
        else => cp,
    };
}

const Extent = struct {
    // After folding: earliest original start at/after this byte and
    // latest original end at/before this byte, respectively.
    first: u32,
    limit: u32,
};

const View = struct {
    text: []const u8,
    map: []const Extent,

    fn project(self: View, first: usize, limit: usize, next: []const u8) !Region {
        std.debug.assert(first < limit and limit <= self.map.len);
        // Do not split a ligature expansion, a composed character or a
        // reordered combining sequence. A match inside one is ambiguous.
        for ([_]usize{ first, limit }) |at| {
            if (at > 0 and at < self.map.len and self.map[at - 1].limit > self.map[at].first)
                return error.PartialNormalizationMatch;
        }
        return .{ .start = self.map[first].first, .end = self.map[limit - 1].limit, .replacement = next };
    }
};

fn fold(a: Allocator, text: []const u8, comptime track: bool) !View {
    if (text.len > max_fuzzy) return error.FuzzyEditTooLarge;
    var points = try normalization.codepoints(.nfkc, a, text);
    defer points.deinit(a);
    var pos: usize = 0;
    var keep: usize = 0;
    for (points.items) |p| {
        if (p.cp == '\n') pos = keep;
        points.items[pos] = p;
        points.items[pos].cp = punctuation(p.cp);
        pos += 1;
        if (!trimEndSpace(p.cp)) keep = pos;
    }
    var len: usize = 0;
    for (points.items[0..keep]) |p| len += try std.unicode.utf8CodepointSequenceLength(p.cp);
    if (len > max_fuzzy) return error.FuzzyEditTooLarge;
    const bytes = try a.alloc(u8, len);
    const map = try a.alloc(Extent, if (track) len else 0);
    pos = 0;
    var last: u32 = 0;
    for (points.items[0..keep]) |p| {
        const size = try std.unicode.utf8Encode(p.cp, bytes[pos..]);
        if (track) {
            last = @max(last, p.end);
            @memset(map[pos..][0..size], Extent{ .first = p.start, .limit = last });
        }
        pos += size;
    }
    if (track) {
        var cursor = map.len;
        var first: u32 = @intCast(text.len);
        while (cursor != 0) {
            cursor -= 1;
            first = @min(first, map[cursor].first);
            map[cursor].first = first;
        }
    }
    return .{ .text = bytes, .map = map };
}

fn unique(a: Allocator, text: []const u8, old: []const u8) !?usize {
    if (old.len == 0) return error.EmptyOldText;
    if (old.len > text.len) return null;
    // Avoid rescanning a long common prefix at every byte in repeated text.
    // The file/argument bound is 8 MiB, so one u32 per needle byte suffices.
    if (old.len >= 128 and text.len >= 4096) return uniqueLong(a, text, old);
    const at = std.mem.indexOf(u8, text, old) orelse return null;
    if (std.mem.indexOfPos(u8, text, at + 1, old) != null) return error.OldTextNotUnique;
    return at;
}

/// Prefix-function (KMP) scan. Resume at the largest proper border on a
/// match so that even overlapping duplicates count as ambiguous.
fn uniqueLong(a: Allocator, text: []const u8, old: []const u8) !?usize {
    const borders = try a.alloc(u32, old.len);
    defer a.free(borders);
    borders[0] = 0;
    var matched: usize = 0;
    for (old[1..], 1..) |byte, i| {
        while (matched > 0 and old[matched] != byte) matched = borders[matched - 1];
        if (old[matched] == byte) matched += 1;
        borders[i] = @intCast(matched);
    }
    var found: ?usize = null;
    matched = 0;
    for (text, 0..) |byte, i| {
        while (matched > 0 and old[matched] != byte) matched = borders[matched - 1];
        if (old[matched] == byte) matched += 1;
        if (matched == old.len) {
            if (found != null) return error.OldTextNotUnique;
            found = i + 1 - old.len;
            matched = borders[matched - 1];
        }
    }
    return found;
}

/// Input and edit strings must be validated UTF-8 without NUL, in LF form.
/// All results are temporary and borrow the caller's arena and edit strings.
pub fn locate(a: Allocator, text: []const u8, edits: []const Edit, fuzzy: bool) ![]const Region {
    var remaining: usize = max_fuzzy;
    const view = if (fuzzy) try fold(a, text, true) else null;
    const regions = try a.alloc(Region, edits.len);
    for (edits, regions) |edit, *region| {
        const old = edit.oldText;
        const next = edit.newText;
        if (old.len == 0) return error.EmptyOldText;
        if (std.mem.eql(u8, old, next)) return error.NoChanges;
        const exact = try unique(a, text, old);
        if (view) |base| {
            if (old.len > remaining) return error.FuzzyEditTooLarge;
            remaining -= old.len;
            const needle = (try fold(a, old, false)).text;
            // Even an exact hit must not conceal an equivalent second match.
            const at = if (needle.len == 0 and exact != null) null else try unique(a, base.text, needle);
            if (exact == null) {
                const first = at orelse return error.OldTextNotFound;
                region.* = try base.project(first, first + needle.len, next);
                if (std.mem.eql(u8, text[region.start..region.end], next)) return error.NoChanges;
                continue;
            }
        }
        const start = exact orelse return error.OldTextNotFound;
        region.* = .{ .start = start, .end = start + old.len, .replacement = next };
    }
    std.mem.sort(Region, regions, {}, Region.before);
    var limit: usize = 0;
    for (regions) |region| {
        if (region.start < limit) return error.OverlappingEdits;
        limit = region.end;
    }
    return regions;
}

test "comparison fold trims ends per line, applies NFKC, dashes, quotes and spaces" {
    var tmp = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer tmp.deinit();
    const a = tmp.allocator();
    const projected = try fold(a, "Ａ… ’ cafe\u{301}  \t\nﬁle\u{2009}–\u{a0}mine\u{feff}  \n\u{201c}x\u{201f}−²", true);
    try std.testing.expectEqualStrings("A... ' café\nfile - mine\n\"x\"-2", projected.text);
}

test "project whole compatibility sequences only and never lose surrounding original bytes" {
    var tmp = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer tmp.deinit();
    const a = tmp.allocator();
    const text = "…\u{a0}ﬁeld / Cafe\u{301} \u{2013} code   \nend";
    const changes = [_]Edit{
        .{ .oldText = "Café - code\n", .newText = "after\n" },
        .{ .oldText = "field", .newText = "before" },
    };
    try std.testing.expectError(error.OldTextNotFound, locate(a, text, &changes, false));
    const spans = try locate(a, text, &changes, true);
    try std.testing.expectEqualStrings("ﬁeld", text[spans[0].start..spans[0].end]);
    try std.testing.expectEqualStrings("Cafe\u{301} \u{2013} code   \n", text[spans[1].start..spans[1].end]);
    for ([_][]const u8{ "f", "i" }) |old| {
        try std.testing.expectError(error.PartialNormalizationMatch, locate(a, "ﬁ", &.{.{ .oldText = old, .newText = "x" }}, true));
    }
    try std.testing.expectError(error.PartialNormalizationMatch, locate(a, "q\u{301}\u{323}", &.{.{ .oldText = "q\u{323}", .newText = "x" }}, true));
    try std.testing.expectError(error.OldTextNotUnique, locate(a, "a\u{a0}b a b", &.{.{ .oldText = "a b", .newText = "x" }}, true));
    try std.testing.expectError(error.OverlappingEdits, locate(a, "ﬁeld", &.{
        .{ .oldText = "field", .newText = "first" },
        .{ .oldText = "ld", .newText = "second" },
    }, true));
    try std.testing.expectError(error.EmptyOldText, locate(a, "one", &.{.{ .oldText = "   ", .newText = "x" }}, true));
    try std.testing.expectError(error.NoChanges, locate(a, "ﬁeld", &.{.{ .oldText = "field", .newText = "ﬁeld" }}, true));
}

test "long repetitive searches keep overlapping ambiguity and report byte positions" {
    const t = std.testing;
    const a = t.allocator;
    const long = try a.alloc(u8, 224 * 1024);
    defer a.free(long);
    @memset(long, 'a');
    const needle = try a.alloc(u8, 32 * 1024);
    defer a.free(needle);
    @memset(needle, 'a');
    try t.expectError(error.OldTextNotUnique, unique(a, long[0 .. needle.len + 1], needle));
    needle[needle.len - 1] = 'z';
    try t.expect((try unique(a, long, needle)) == null);
    long[long.len - 2] = 'z';
    try t.expectEqual(long.len - 1 - needle.len, (try unique(a, long, needle)).?);
}

test "prefix search agrees with a naive overlapping scan" {
    const t = std.testing;
    var state: u32 = 0x4256;
    var text: [82]u8 = undefined;
    for (0..2048) |i| {
        for (&text) |*c| {
            state = state *% 1664525 +% 1013904223;
            c.* = 'a' + @as(u8, @intCast(state >> 30));
        }
        const length = 1 + i % 29;
        const start = (i * 31) % (text.len - length);
        const old = text[start..][0..length];
        const data: []const u8 = if (i % 4 == 0) text[0..31] else text[0..];
        const first = std.mem.indexOf(u8, data, old);
        if (first != null and std.mem.indexOfPos(u8, data, first.? + 1, old) != null) {
            try t.expectError(error.OldTextNotUnique, uniqueLong(t.allocator, data, old));
        } else {
            try t.expectEqual(first, try uniqueLong(t.allocator, data, old));
        }
    }
}
