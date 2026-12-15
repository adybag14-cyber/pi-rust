//! Catalog search compares text, not identities. Never lowercase an ID
//! used to route a request, select a scope, or name an account.
const std = @import("std");
const data = @import("model_word_data.zig");
const trim = @import("../agent/command_space.zig").trim;

fn upperBound(keys: []const u32, key: u32) usize {
    var lo: usize = 0;
    var hi = keys.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (keys[mid] <= key) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// 1: letter or number; 2: cased; 4: case ignorable.
pub fn flags(cp: u21) u3 {
    const i = upperBound(&data.properties, (@as(u32, cp) << 3) | 7);
    return @truncate(data.properties[i - 1]);
}

fn lowerSimple(cp: u21) u21 {
    if (cp < 128) return std.ascii.toLower(@intCast(cp));
    const i = upperBound(&data.uppercase, cp);
    if (i == 0 or data.uppercase[i - 1] != cp) return cp;
    return @intCast(data.lowercase[i - 1]);
}

/// Default, not locale-sensitive, lowercasing. One slot per input UTF-8
/// byte is sufficient even for U+0130 (the only unconditional expansion).
/// Decide a pending Greek sigma when the next significant scalar arrives,
/// avoiding quadratic lookahead over long runs of combining marks.
pub fn lower(dst: []u21, text: []const u8) ![]const u21 {
    if (text.len > dst.len) return error.ModelTextTooLong;
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    var n: usize = 0;
    var before_cased = false;
    var pending: ?usize = null;
    while (it.nextCodepoint()) |cp| {
        const bits = flags(cp);
        var value = lowerSimple(cp);
        if (bits & 4 == 0) {
            const cased = bits & 2 != 0;
            if (pending) |pos| {
                if (cased) dst[pos] = 0x03c3;
                pending = null;
            }
            if (cp == 0x03a3 and before_cased) {
                value = 0x03c2;
                pending = n;
            }
            before_cased = cased;
        }
        dst[n] = value;
        n += 1;
        if (cp == 0x0130) {
            dst[n] = 0x0307;
            n += 1;
        }
    }
    return dst[0..n];
}

fn word(cp: u21) bool {
    return flags(cp) & 1 != 0;
}

fn nextWord(rest: *[]const u21) ?[]const u21 {
    while (rest.len > 0 and !word(rest.*[0])) rest.* = rest.*[1..];
    if (rest.len == 0) return null;
    var i: usize = 1;
    while (i < rest.len and word(rest.*[i])) i += 1;
    const token = rest.*[0..i];
    rest.* = rest.*[i..];
    return token;
}

/// Borrow a trimmed name only when it adds information. A single UTF-16
/// code unit must be a full ID token, e.g. "4" is not covered by "2401".
pub fn distinctName(id: []const u8, name: []const u8) !?[]const u8 {
    if (name.len > 256 or id.len > 256) return error.ModelTextTooLong;
    const value = trim(name);
    if (value.len == 0) return null;
    var id_buf: [256]u21 = undefined;
    var name_buf: [256]u21 = undefined;
    const key = try lower(&id_buf, id);
    var terms = try lower(&name_buf, value);
    var compact: [256]u21 = undefined;
    var n: usize = 0;
    for (key) |cp| {
        if (word(cp)) {
            compact[n] = cp;
            n += 1;
        }
    }
    while (nextWord(&terms)) |term| {
        if (term.len > 1 or term[0] > 0xffff) {
            if (std.mem.indexOf(u21, compact[0..n], term) == null) return value;
        } else {
            var rest = key;
            while (nextWord(&rest)) |token| {
                if (std.mem.eql(u21, token, term)) break;
            } else return value;
        }
    }
    return null;
}

test "catalog lowercasing handles dotted I, contextual sigma, ignorable marks and supplementary letters" {
    const t = std.testing;
    var out: [48]u21 = undefined;
    try t.expectEqualSlices(u21, &.{ 'i', 0x307, ' ', 0x3bf, 0x3c2, 0x301, ' ', 0x3bf, 0x3c3, 0x301, 0x3bf, ' ', 0x3c3, ' ', 0x10428 }, try lower(&out, "İ ΟΣ\u{301} ΟΣ\u{301}Ο Σ \u{10400}"));
    try t.expectError(error.InvalidUtf8, lower(&out, "\xff"));
    try t.expectError(error.ModelTextTooLong, lower(out[0..1], "İ"));
}

test "catalog names separate single-character tokens and retain meaningful notes" {
    const t = std.testing;
    try t.expect(try distinctName("claude-sonnet-4-5", " Claude Sonnet 4.5 ") == null);
    try t.expect(try distinctName("openai/gpt-oss-120b", "OpenAI: gpt-oss-120b") == null);
    try t.expect(try distinctName("eu.anthropic.claude-sonnet-4-5-20250929-v1:0", "Claude Sonnet 4.5 (EU)") == null);
    try t.expect(try distinctName("claude-sonnet", "claudesonnet") == null);
    try t.expect(try distinctName("δοκιμή-研发", "ΔΟΚΙΜΉ 研发") == null);
    try t.expectEqualStrings("Mistral Small 4", (try distinctName("mistral-small-2603", "\u{feff}Mistral Small 4\u{00A0}")).?);
    try t.expectEqualStrings("Nano Banana 2 Lite", (try distinctName("gemini-3.1-flash-lite-image", "Nano Banana 2 Lite")).?);
    try t.expectError(error.ModelTextTooLong, distinctName("a", "x" ** 257));
}

/// A streaming form of the same lowercase table. Expansion atoms return the
/// source scalar's original byte offset, not an offset into folded text.
pub const LowerAtom = struct { codepoint: u21, byte_offset: usize };

pub const LowerIterator = struct {
    text: []const u8,
    cursor: usize = 0,
    prior_cased: bool = false,
    dot_offset: ?usize = null,

    pub fn init(text: []const u8) !LowerIterator {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        return .{ .text = text };
    }

    fn scalar(text: []const u8, cursor: *usize) u21 {
        const start = cursor.*;
        const n: usize = std.unicode.utf8ByteSequenceLength(text[start]) catch unreachable;
        cursor.* += n; // init validated the whole input.
        return std.unicode.utf8Decode(text[start..cursor.*]) catch unreachable;
    }

    pub fn next(self: *LowerIterator) ?LowerAtom {
        if (self.dot_offset) |at| {
            self.dot_offset = null;
            return .{ .codepoint = 0x0307, .byte_offset = at };
        }
        if (self.cursor == self.text.len) return null;
        const at = self.cursor;
        const cp = scalar(self.text, &self.cursor);
        const bits = flags(cp);
        var lowered = lowerSimple(cp);
        if (bits & 4 == 0) {
            if (cp == 0x03a3 and self.prior_cased) {
                lowered = 0x03c2;
                var look = self.cursor;
                // An ignorable run can follow at most one significant
                // sigma. Lookahead over these runs is amortized linear.
                while (look < self.text.len) {
                    const next_bits = flags(scalar(self.text, &look));
                    if (next_bits & 4 != 0) continue;
                    if (next_bits & 2 != 0) lowered = 0x03c3;
                    break;
                }
            }
            self.prior_cased = bits & 2 != 0;
        }
        if (cp == 0x0130) self.dot_offset = at;
        return .{ .codepoint = lowered, .byte_offset = at };
    }
};

test "streaming lowercase agrees with the picker tables and maps source scalars" {
    const t = std.testing;
    for ([_][]const u8{ "ΑΣ\u{301}Β ΑΣ\u{301}!", "ΆΣİΣ 🙃K \u{301}Σ", "ordinary text\na" }) |sample| {
        var buf: [128]u21 = undefined;
        const lowered = try lower(&buf, sample);
        var rest = try LowerIterator.init(sample);
        for (lowered) |want| {
            const atom = rest.next() orelse return error.MissingLowerAtom;
            try t.expectEqual(want, atom.codepoint);
            try t.expect(atom.byte_offset < sample.len);
            try t.expect(sample[atom.byte_offset] & 0xc0 != 0x80);
        }
        try t.expect(rest.next() == null);
    }
    var expanded = try LowerIterator.init("éİ");
    try t.expectEqual(@as(usize, 0), expanded.next().?.byte_offset);
    try t.expectEqual(@as(usize, 2), expanded.next().?.byte_offset);
    try t.expectEqual(@as(usize, 2), expanded.next().?.byte_offset);
    try t.expectError(error.InvalidUtf8, LowerIterator.init("\xff"));
}
