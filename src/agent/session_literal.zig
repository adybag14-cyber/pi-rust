//! Literal matching of already-visible session text. Unicode 17 default
//! lowercase, no normalization. Coordinates are always original UTF-8 bytes.
const std = @import("std");
const words = @import("../tui/model_words.zig");

pub const max_query_bytes = 256;

pub const Query = struct {
    needle: [max_query_bytes]u21 = undefined,
    back: [max_query_bytes]u16 = undefined,
    ascii_text: [max_query_bytes]u8 = undefined,
    ascii_only: bool = true,
    len: usize = 0,

    pub fn init(raw: []const u8) !Query {
        if (raw.len == 0 or raw.len > max_query_bytes) return error.InvalidSearchQuery;
        var out: Query = .{};
        const scalars = try words.lower(&out.needle, raw);
        if (scalars.len == 0) return error.InvalidSearchQuery;
        out.len = scalars.len;
        var prefix: usize = 0;
        for (scalars, 0..) |cp, i| {
            if (cp < 128) out.ascii_text[i] = @intCast(cp) else out.ascii_only = false;
            if (i != 0) {
                while (prefix != 0 and cp != scalars[prefix]) prefix = out.back[prefix - 1];
                if (cp == scalars[prefix]) prefix += 1;
            }
            out.back[i] = @intCast(prefix);
        }
        return out;
    }

    pub fn first(self: *const Query, text: []const u8) !?usize {
        const ascii = for (text) |c| {
            if (c >= 128) break false;
        } else true;
        if (ascii) {
            if (!self.ascii_only) return null;
            return std.ascii.findIgnoreCase(text, self.ascii_text[0..self.len]);
        }
        if (text.len == 0) return null;
        var lower = try words.LowerIterator.init(text);
        var offsets: [max_query_bytes]usize = undefined;
        var seen: usize = 0;
        var found: usize = 0;
        while (lower.next()) |atom| {
            offsets[seen % self.len] = atom.byte_offset;
            seen += 1;
            while (found != 0 and atom.codepoint != self.needle[found]) found = self.back[found - 1];
            if (atom.codepoint == self.needle[found]) found += 1;
            if (found == self.len) return offsets[(seen - found) % self.len];
        }
        return null;
    }
};

test "Unicode literals retain original byte offsets, including expanded lowercase characters" {
    const t = std.testing;
    for ([_]struct { text: []const u8, needle: []const u8, expected: ?usize }{
        .{ .text = "first ABC", .needle = "abc", .expected = 6 },
        .{ .text = "x ΟΔΟΣ", .needle = "δος", .expected = 4 },
        .{ .text = "😀İ", .needle = "\u{0307}", .expected = 4 },
        .{ .text = "🦊Kelvin kelvin", .needle = "kelvin", .expected = 4 },
        .{ .text = "cafe\u{0301}", .needle = "café", .expected = null },
        .{ .text = "ΐÉ", .needle = "é", .expected = 2 },
        .{ .text = "kk", .needle = "K", .expected = 0 },
        .{ .text = "😀ababaÉababaÉ", .needle = "ababaéab", .expected = 4 },
        .{ .text = "İİ", .needle = "\u{0307}i", .expected = 0 },
        .{ .text = "groß", .needle = "GROSS", .expected = null },
        .{ .text = "abc", .needle = "x", .expected = null },
        .{ .text = "", .needle = "é", .expected = null },
    }) |c| {
        const q = try Query.init(c.needle);
        try t.expectEqual(c.expected, try q.first(c.text));
    }
}
