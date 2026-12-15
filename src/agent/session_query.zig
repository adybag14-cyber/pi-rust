//! Optional Pi-style session selector. A word can match a name, ID,
//! project path or visible message. Only names and paths allow scattered
//! characters. Never concatenate messages: a hidden turn is a hard boundary.
const std = @import("std");
const Matcher = @import("pattern.zig").Matcher;
const width = @import("command_space.zig").width;
const isSpace = @import("command_space.zig").isSpace;
const words = @import("../tui/model_words.zig");

const max_bytes = 256;
const max_terms = 16;
const field_tier: i64 = 10_000_000; // Fixed point, in tenths.
const scattered_tier = 2 * field_tier;
const missing = std.math.maxInt(i64);
const Term = struct { begin: usize, end: usize, phrase: bool, ascii: bool };

const trim = @import("command_space.zig").trim;

pub fn named(name: []const u8) bool {
    return trim(name).len != 0;
}

/// Collapse ECMAScript whitespace across Unicode default-lowercase
/// scalars, without caching any names, paths or message bodies.
const Normalized = struct {
    lower: words.LowerIterator,
    in_space: bool = false,

    fn init(text: []const u8) !Normalized {
        return .{ .lower = try words.LowerIterator.init(text) };
    }

    fn next(it: *Normalized) ?u21 {
        while (it.lower.next()) |atom| {
            if (isSpace(atom.codepoint)) {
                if (it.in_space) continue;
                it.in_space = true;
                return ' ';
            }
            it.in_space = false;
            return atom.codepoint;
        }
        return null;
    }
};

/// Literal terms and their KMP prefix lengths share a bounded buffer. Store
/// indices rather than pointers into it so moving a Query is safe. A regex
/// can borrow its original bytes; the caller must retain the input.
pub const Query = struct {
    terms: [max_terms]Term = undefined,
    len: usize = 0,
    scalars: [max_bytes]u21 = undefined,
    ascii: [max_bytes]u8 = undefined,
    back: [max_bytes]u8 = undefined,
    used: usize = 0,
    regex: ?Matcher = null,

    pub fn init(a: std.mem.Allocator, input: []const u8) !Query {
        if (input.len > max_bytes or !std.unicode.utf8ValidateSlice(input)) return error.InvalidSearchQuery;
        const text = trim(input);
        var q = Query{};
        if (std.mem.startsWith(u8, text, "re:")) {
            const pattern = trim(text[3..]);
            q.regex = try Matcher.init(a, pattern, false, true);
            q.len = 1;
            return q;
        }
        const balanced = std.mem.count(u8, text, "\"") % 2 == 0;
        var start: usize = 0;
        var quoted = false;
        var i: usize = 0;
        while (i < text.len) {
            const delim = balanced and text[i] == '"';
            const n = if (quoted) 0 else width(text[i..]);
            if (delim or n != 0) {
                try q.add(text[start..i], quoted);
                if (delim) quoted = !quoted;
                i += @max(n, 1);
                start = i;
            } else i += 1;
        }
        try q.add(text[start..], false);
        if (q.len == 0) return error.InvalidSearchQuery;
        return q;
    }

    pub fn deinit(q: *Query) void {
        if (q.regex) |*re| re.deinit();
        q.* = undefined;
    }

    fn add(q: *Query, raw: []const u8, quoted: bool) !void {
        const value = trim(raw);
        if (value.len == 0) return;
        if (q.len == max_terms) return error.TooManySearchTerms;
        const start = q.used;
        var it = try Normalized.init(value);
        var k: usize = 0;
        var all_ascii = true;
        while (it.next()) |c| {
            if (q.used != start) {
                while (k != 0 and q.scalars[start + k] != c) k = q.back[start + k - 1];
                if (q.scalars[start + k] == c) k += 1;
            }
            if (q.used == q.scalars.len) return error.InvalidSearchQuery;
            q.back[q.used] = @intCast(k);
            q.scalars[q.used] = c;
            if (c < 128) q.ascii[q.used] = @intCast(c) else all_ascii = false;
            q.used += 1;
        }
        q.terms[q.len] = .{ .begin = start, .end = q.used, .phrase = quoted, .ascii = all_ascii };
        q.len += 1;
    }

    fn contains(q: *const Query, term: Term, text: []const u8, remaining: *usize) !bool {
        if (text.len > remaining.*) return error.PatternWorkLimit;
        remaining.* -= text.len;
        const target = q.scalars[term.begin..term.end];
        var k: usize = 0;
        var it = try Normalized.init(text);
        while (it.next()) |c| {
            while (k != 0 and target[k] != c) k = q.back[term.begin + k - 1];
            if (target[k] == c) k += 1;
            if (k == target.len) return true;
        }
        return false;
    }

    pub fn beginSession(q: *const Query, name: []const u8, id: []const u8, cwd: []const u8, remaining: *usize) !Match {
        var m = Match{ .query = q };
        if (q.regex) |re| {
            if (name.len > 0 and try regexHit(re, name, remaining)) {
                m.best[0] = 0;
            } else if (try regexHit(re, id, remaining) or try regexHit(re, cwd, remaining)) m.best[0] = field_tier;
            return m;
        }
        for (q.terms[0..q.len], 0..) |term, i| {
            const ascii_word = if (term.ascii) q.ascii[term.begin..term.end] else null;
            if (try q.contains(term, name, remaining)) {
                m.best[i] = if (ascii_word) |word| alignment(word, name) orelse 0 else 0;
            } else if (try q.contains(term, id, remaining) or try q.contains(term, cwd, remaining)) {
                m.best[i] = field_tier;
            } else if (!term.phrase) {
                if (ascii_word) |word| {
                    const score = @min(fuzzy(word, name) orelse missing, fuzzy(word, cwd) orelse missing);
                    if (score != missing) m.best[i] = scattered_tier + score;
                }
            }
        }
        return m;
    }
};

fn regexHit(re: Matcher, text: []const u8, remaining: *usize) !bool {
    if (re.literal != null) {
        if (remaining.* < text.len) return error.PatternWorkLimit;
        remaining.* -= text.len;
    }
    return re.search(text, remaining);
}

pub const Match = struct {
    query: *const Query,
    best: [max_terms]i64 = @splat(missing),

    pub fn message(m: *Match, text: []const u8, remaining: *usize) !void {
        for (m.best[0..m.query.len], 0..) |*best, i| {
            if (best.* <= field_tier) continue;
            const found = if (m.query.regex) |re| try regexHit(re, text, remaining) else try m.query.contains(m.query.terms[i], text, remaining);
            if (found) best.* = field_tier;
        }
    }

    pub fn score(m: *const Match) ?i64 {
        var total: i64 = 0;
        for (m.best[0..m.query.len]) |v| {
            if (v == missing) return null;
            total += v;
        }
        return total;
    }
};

// Position scores use tenths to avoid drift on otherwise equal ASCII names.
// Never scatter a multi-byte term across unrelated Unicode characters.
fn alignment(word: []const u8, text: []const u8) ?i64 {
    if (word.len > text.len or !std.ascii.isAscii(word[0])) return null;
    var score: i64 = 0;
    var next: usize = 0;
    var streak: i64 = 0;
    for (word) |ch| {
        if (!std.ascii.isAscii(ch)) return null;
        const start = next;
        while (next < text.len and std.ascii.toLower(text[next]) != ch) next += 1;
        if (next == text.len) return null;
        if (next == start) {
            streak += 1;
            score -= streak * 50;
        } else {
            streak = 0;
            if (start != 0) score += @as(i64, @intCast(next - start)) * 20;
        }
        if (next == 0 or boundary(text[next - 1])) score -= 100;
        score += @intCast(next);
        next += 1;
    }
    // Also score contiguous name hits missed by the greedy alignment.
    if (text.len <= max_bytes) {
        for (0..text.len - word.len + 1) |at| {
            if (!std.ascii.eqlIgnoreCase(text[at..][0..word.len], word)) continue;
            var contiguous: i64 = 0;
            for (at..at + word.len, 0..) |j, k| {
                const run = k + @as(usize, @intFromBool(at == 0));
                contiguous -= 50 * @as(i64, @intCast(run));
                if (j == 0 or boundary(text[j - 1])) contiguous -= 100;
                contiguous += @intCast(j);
            }
            score = @min(score, contiguous);
        }
    }
    if (text.len == word.len) score -= 1000;
    return score;
}

fn boundary(c: u8) bool {
    return std.ascii.isWhitespace(c) or std.mem.indexOfScalar(u8, "-_./:", c) != null;
}

fn fuzzy(word: []const u8, text: []const u8) ?i64 {
    if (alignment(word, text)) |score| return score;
    const first_letters = std.ascii.isAlphabetic(word[0]);
    if (!first_letters and !std.ascii.isDigit(word[0])) return null;
    var i: usize = 1;
    while (i < word.len and (if (first_letters) std.ascii.isAlphabetic(word[i]) else std.ascii.isDigit(word[i]))) i += 1;
    if (i == word.len) return null;
    for (word[i..]) |c| if (!(if (first_letters) std.ascii.isDigit(c) else std.ascii.isAlphabetic(c))) return null;
    var swapped: [max_bytes]u8 = undefined;
    @memcpy(swapped[0 .. word.len - i], word[i..]);
    @memcpy(swapped[word.len - i .. word.len], word[0..i]);
    return (alignment(swapped[0..word.len], text) orelse return null) + 50;
}

fn example(raw: []const u8, name: []const u8, id: []const u8, cwd: []const u8, lines: []const []const u8) !?i64 {
    var q = try Query.init(std.testing.allocator, raw);
    defer q.deinit();
    var remaining: usize = 1 << 20;
    var m = try q.beginSession(name, id, cwd, &remaining);
    for (lines) |line| try m.message(line, &remaining);
    return m.score();
}

test "selector phrases, alternate fields and relevance tiers" {
    const t = std.testing;
    try t.expectEqual(field_tier, (try example("\"node cve\"", "", "a", "", &.{"node\n\n   cve was discussed"})).?);
    try t.expect(try example("\"node cve\"", "", "b", "", &.{"node something else"}) == null);
    try t.expect(try example("\"node cve\"", "", "b", "", &.{ "node", "cve" }) == null);
    try t.expect(try example("node cve", "", "b", "", &.{ "node", "cve" }) != null);
    try t.expect(try example("node cve", "Node", "b", "", &.{"cve"}) != null);
    try t.expect(try example("nodecve", "Node", "cve", "", &.{}) == null);
    try t.expect(try example("abcd", "", "a-b-c-d", "", &.{}) == null);
    try t.expect(try example("abcd", "", "a", "", &.{"a-b-c-d"}) == null);
    try t.expect(try example("abcd", "", "a", "/a-b-c-d", &.{}) != null);
    const name = (try example("opus", "claude-opus", "a", "", &.{})).?;
    const text = (try example("opus", "", "b", "", &.{"lorem ipsum dolor sit amet " ** 400 ++ "opus"})).?;
    const scattered = (try example("opus", "o-p-u-s", "c", "", &.{})).?;
    try t.expect(name < text and text < scattered);
    try t.expectEqual(text, (try example("opus", "o-p-u-s", "d", "", &.{"opus"})).?);
    try t.expect(try example("\"opus\"", "o-p-u-s", "c", "", &.{}) == null);
    try t.expect(try example("2ab", "ab-2", "a", "", &.{}) != null);
    try t.expect(try example("ab2", "2-ab", "a", "", &.{}) != null);
}

test "selector bounds, regex subset, UTF-8 and unmatched quote fallback" {
    const t = std.testing;
    const a = t.allocator;
    try t.expectEqual(field_tier, (try example("re:\\bbrave\\b", "", "a", "", &.{"Brave is great"})).?);
    try t.expect(try example("re:\\bbrave\\b", "", "b", "", &.{"bravery is not the same"}) == null);
    try t.expectEqual(0, (try example("re:^brave", "Brave", "c", "", &.{})).?);
    try t.expect(try example("\"café λ\"", "", "d", "", &.{"café\u{205f}λ"}) != null);
    try t.expect(try example("\"unclosed word", "", "e", "", &.{"word, then \"unclosed"}) != null);
    try t.expect(try example("\"unclosed word", "", "f", "", &.{"unclosed word"}) == null);
    try t.expectError(error.TooManySearchTerms, Query.init(a, "a " ** 17));
    try t.expectError(error.EmptyPattern, Query.init(a, "re:   "));
    try t.expectError(error.InvalidPattern, Query.init(a, "re:["));
    try t.expectError(error.InvalidSearchQuery, Query.init(a, "\"\""));
    try t.expectError(error.InvalidSearchQuery, Query.init(a, "a" ** 257));
    try t.expect(try example("a" ** 256, "", "z", "", &.{"b" ++ "a" ** 256}) != null);
    for ([_][]const u8{ "target", "re:.*z", "re:literal" }) |raw| {
        var q = try Query.init(a, raw);
        defer q.deinit();
        var remaining: usize = 20;
        var m = try q.beginSession("", "a", "", &remaining);
        try t.expectError(error.PatternWorkLimit, m.message("b" ** 1024, &remaining));
    }
}

test "selector whole Unicode terms and phrases preserve field and message boundaries" {
    const t = std.testing;
    const name = (try example("\"étoile οδος\" KELVIN", "ÉTOILE\u{202f}ΟΔΟΣ note", "a", "/tmp", &.{"kelvin"})).?;
    const message = (try example("\"étoile οδος\" kelvin", "Note", "b", "/tmp", &.{"ÉTOILE\u{3000}\t ΟΔΟΣ — KELVIN"})).?;
    try t.expect(name < message);
    try t.expect(try example("\"étoile οδος\"", "Note", "a", "/tmp", &.{ "ÉTOILE", "ΟΔΟΣ" }) == null);
    try t.expect(try example("öß", "ö-ß", "b", "/tmp", &.{}) == null);
    try t.expect(try example("re:kelvin", "", "b", "/tmp", &.{"KELVIN"}) == null);
    try t.expect(try example("re:kelvin", "", "b", "/tmp", &.{"Kelvin"}) != null);
    try t.expect(try example("café", "", "b", "/tmp", &.{"cafe\u{0301}"}) == null);
}
