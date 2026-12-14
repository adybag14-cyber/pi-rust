//! Offline Pi model discovery. Search works only on caller-supplied
//! descriptors. It cannot resolve providers, authenticate, or change scope.
const std = @import("std");
const words = @import("model_words.zig");
const space = @import("../agent/command_space.zig");

pub const max_items = 1024;
pub const max_bytes = 256;
pub const max_terms = 16;
pub const distinctName = words.distinctName;

pub const Style = enum {
    /// Match provider, ID and label. Sort by provider, rank, then ID.
    list,
    /// Search like /model, including provider-prefixed IDs and names.
    selector,
    /// Also prioritize bare IDs, as in the scope editor.
    scope,
};

pub const Item = struct {
    provider: []const u8,
    id: []const u8,
    name: []const u8 = "",
    label: []const u8 = "",
    rank: u16 = 0,
    /// Explicit caller metadata, never inferred from a live login.
    is_default: bool = false,

    pub fn validate(self: Item) !void {
        if (self.provider.len == 0 or self.provider.len > 64 or self.id.len == 0 or
            self.id.len > max_bytes or self.name.len > max_bytes or self.label.len > max_bytes)
            return error.InvalidSearchItem;
        for ([_][]const u8{ self.provider, self.id, self.name, self.label }) |field| {
            if (!std.unicode.utf8ValidateSlice(field)) return error.InvalidUtf8;
        }
    }

    fn key(self: Item, style: Style, buf: []u8) ![]const u8 {
        const p = self.provider;
        const id = self.id;
        const prefix = if (style == .scope) id else "";
        const base = switch (style) {
            .list => try std.fmt.bufPrint(buf, "{s} {s}", .{ p, id }),
            .selector, .scope => try std.fmt.bufPrint(buf, "{s}{s}{s} {s}/{s} {s} {s}", .{
                prefix, if (prefix.len == 0) "" else " ", p, p, id, p, id,
            }),
        };
        var n = base.len;
        for ([_][]const u8{
            if (style == .list) "" else self.name,
            self.label,
            if (style == .selector and self.is_default) "default" else "",
        }) |part| {
            if (part.len != 0) n += (try std.fmt.bufPrint(buf[n..], " {s}", .{part})).len;
        }
        return buf[0..n];
    }
};

pub const Hit = struct {
    /// Original index in the supplied descriptor slice. No borrowed strings.
    index: usize,
    /// Lower is better. This includes the rank penalty for selector and
    /// scope searches. The table view sorts by catalog fields instead.
    score_tenths: i64,
    /// Used for stable ties in a picker whose rows have been reordered.
    order: usize,
};

fn units(cp: u21) i64 {
    return if (cp > 0xffff) 2 else 1;
}

fn boundary(cp: u21) bool {
    return switch (cp) {
        '-', '_', '.', '/', ':' => true,
        else => space.isSpace(cp),
    };
}

fn asciiLetter(cp: u21) bool {
    return cp >= 'a' and cp <= 'z';
}

fn asciiDigit(cp: u21) bool {
    return cp >= '0' and cp <= '9';
}

fn splitSwappable(term: []const u21) ?usize {
    const letters = asciiLetter(term[0]);
    if (!letters and !asciiDigit(term[0])) return null;
    var cut: usize = 1;
    while (cut < term.len and (if (letters) asciiLetter(term[cut]) else asciiDigit(term[cut]))) cut += 1;
    if (cut == term.len) return null;
    for (term[cut..]) |c| if (!(if (letters) asciiDigit(c) else asciiLetter(c))) return null;
    return cut;
}

// A term has at most two alignments to scan: the primary query and,
// only on a miss, reversed letter/digit groups (e.g. codex52 -> 52codex).
// Offsets, not slices, allow a completed query to move safely.
const Pattern = struct {
    offset: usize,
    len: usize,
    width: i64,
    contiguous: i64,

    fn init(q: *Query, term: []const u21) Pattern {
        const offset = q.used;
        q.used += term.len;
        const text = q.points[offset..q.used];
        @memcpy(text, term);
        const prefix = q.prefix[offset..q.used];
        prefix[0] = 0;
        var width = units(text[0]);
        var breaks: i64 = 0;
        var matched: usize = 0;
        for (1..text.len) |i| {
            while (matched != 0 and text[matched] != text[i]) matched = prefix[matched - 1];
            if (text[matched] == text[i]) matched += 1;
            prefix[i] = @intCast(matched);
            width += units(text[i]);
            if (boundary(text[i - 1])) breaks += 1;
        }
        // A run away from the start contributes 0, -50, -100, ...
        // plus offsets 0, 1, 2, ... and internal boundary rewards.
        return .{
            .offset = offset,
            .len = text.len,
            .width = width,
            .contiguous = -49 * @divExact(width * (width - 1), 2) - 100 * breaks,
        };
    }

    /// One linear pass for the greedy sequence and every contiguous
    /// occurrence, including overlapping ones. Offsets are UTF-16 units
    /// but an astral scalar cannot match parts of two unrelated characters.
    fn score(self: Pattern, q: *const Query, text: []const u21) ?i64 {
        if (self.len > text.len) return null;
        const term = q.points[self.offset..][0..self.len];
        const prefix = q.prefix[self.offset..][0..self.len];
        var seq: usize = 0;
        var greedy: i64 = 0;
        var last_end: i64 = 0;
        var streak: i64 = 0;
        var best: i64 = std.math.maxInt(i64);
        var matched: usize = 0;
        var start: i64 = 0;
        for (text, 0..) |cp, i| {
            const end = start + units(cp);
            if (seq < term.len and term[seq] == cp) {
                if (last_end == start) {
                    streak += 1;
                    greedy -= 50 * streak;
                } else {
                    streak = 0;
                    if (last_end != 0) greedy += 20 * (start - last_end);
                }
                if (i == 0 or boundary(text[i - 1])) greedy -= 100;
                greedy += start;
                if (cp > 0xffff) {
                    streak += 1;
                    greedy += start + 1 - 50 * streak;
                }
                last_end = end;
                seq += 1;
            }
            while (matched != 0 and term[matched] != cp) matched = prefix[matched - 1];
            if (term[matched] == cp) matched += 1;
            if (matched == term.len) {
                const first = i + 1 - matched;
                var cost = self.contiguous + (end - self.width) * self.width;
                if (first == 0) cost -= self.width * 50;
                if (first == 0 or boundary(text[first - 1])) cost -= 100;
                best = @min(best, cost);
                matched = prefix[matched - 1];
            }
            start = end;
        }
        if (seq != term.len) return null;
        return @min(best, greedy) - @as(i64, if (seq == text.len) 1000 else 0);
    }
};

const Term = struct {
    primary: Pattern,
    alternate: ?Pattern = null,

    fn score(self: Term, q: *const Query, text: []const u21) ?i64 {
        if (self.primary.score(q, text)) |value| return value;
        const alt = self.alternate orelse return null;
        return (alt.score(q, text) orelse return null) + 50;
    }
};

const Query = struct {
    points: [max_bytes * 2]u21 = undefined,
    prefix: [max_bytes * 2]u16 = undefined,
    terms: [max_terms]Term = undefined,
    used: usize = 0,
    count: usize = 0,
    pin_defaults: bool = false,

    fn parse(raw: []const u8) !Query {
        if (raw.len > max_bytes) return error.ModelQueryTooLong;
        const token = space.trim(raw);
        var q = Query{
            .pin_defaults = token.len != 0 and token.len <= "default".len and std.ascii.eqlIgnoreCase(token, "default"[0..token.len]),
        };
        var buf: [max_bytes]u21 = undefined;
        const folded = try words.lower(&buf, raw);
        var begin: usize = 0;
        for (0..folded.len + 1) |i| {
            if (i != folded.len and folded[i] != '/' and !space.isSpace(folded[i])) continue;
            const term = folded[begin..i];
            begin = i + 1;
            if (term.len == 0) continue;
            if (q.count == max_terms) return error.TooManyModelTerms;
            var entry = Term{ .primary = Pattern.init(&q, term) };
            if (splitSwappable(term)) |cut| {
                var reversed: [max_bytes]u21 = undefined;
                const mid = term.len - cut;
                @memcpy(reversed[0..mid], term[cut..]);
                @memcpy(reversed[mid..term.len], term[0..cut]);
                entry.alternate = Pattern.init(&q, reversed[0..term.len]);
            }
            q.terms[q.count] = entry;
            q.count += 1;
        }
        return q;
    }

    fn score(self: *const Query, item: Item, style: Style) !?i64 {
        if (self.count == 0) return 0;
        var key_buf: [1536]u8 = undefined;
        var lower_buf: [1536]u21 = undefined;
        const folded = try words.lower(&lower_buf, try item.key(style, &key_buf));
        var total: i64 = if (style == .list) 0 else @as(i64, item.rank) * 50;
        for (self.terms[0..self.count]) |term| total += term.score(self, folded) orelse return null;
        return total;
    }
};

const Sort = struct {
    items: []const Item,
    style: Style,
    pin_defaults: bool,

    fn before(ctx: Sort, left: Hit, right: Hit) bool {
        const x = ctx.items[left.index];
        const y = ctx.items[right.index];
        if (ctx.style == .list) {
            if (!std.ascii.eqlIgnoreCase(x.provider, y.provider)) return std.ascii.lessThanIgnoreCase(x.provider, y.provider);
            if (x.rank != y.rank) return x.rank < y.rank;
            if (!std.ascii.eqlIgnoreCase(x.id, y.id)) return std.ascii.lessThanIgnoreCase(x.id, y.id);
        } else {
            if (ctx.pin_defaults) {
                if (x.is_default != y.is_default) return x.is_default;
                if (x.is_default) return left.order < right.order;
            }
            if (left.score_tenths != right.score_tenths) return left.score_tenths < right.score_tenths;
        }
        return left.order < right.order;
    }
};

/// Allocation-free variant for the fullscreen editor. Scratch is overwritten
/// on every call, including errors. The optional view must be a permutation;
/// it determines stable tie order without changing the catalog or selection.
pub fn rankInto(scratch: []Hit, items: []const Item, view: ?[]const usize, raw: []const u8, style: Style) ![]Hit {
    if (items.len > max_items) return error.TooManySearchItems;
    if (scratch.len < items.len) return error.SearchBufferTooSmall;
    if (view) |indices| {
        if (indices.len != items.len) return error.InvalidSearchOrder;
        var seen = [_]bool{false} ** max_items;
        for (indices) |i| {
            if (i >= items.len or seen[i]) return error.InvalidSearchOrder;
            seen[i] = true;
        }
    }
    const q = try Query.parse(raw);
    var count: usize = 0;
    for (0..items.len) |slot| {
        const i = if (view) |indices| indices[slot] else slot;
        const item = items[i];
        try item.validate();
        const value = try q.score(item, style) orelse continue;
        scratch[count] = .{ .index = i, .order = slot, .score_tenths = value };
        count += 1;
    }
    const hits = scratch[0..count];
    if (q.count != 0 or style == .list) {
        const ctx = Sort{ .items = items, .style = style, .pin_defaults = style == .selector and q.pin_defaults };
        std.mem.sortUnstable(Hit, hits, ctx, Sort.before);
    }
    return hits;
}

/// Caller owns the result slice. It contains indices, not pointers or
/// credentials. Search never changes order or scope in the input slice.
pub fn search(a: std.mem.Allocator, items: []const Item, query: []const u8, style: Style) ![]Hit {
    if (items.len > max_items) return error.TooManySearchItems;
    const scratch = try a.alloc(Hit, items.len);
    errdefer a.free(scratch);
    const hits = try rankInto(scratch, items, null, query, style);
    return try a.realloc(scratch, hits.len);
}

fn matchForTest(raw: []const u8, text: []const u8) !?i64 {
    const q = try Query.parse(raw);
    if (q.count != 1) return error.InvalidTest;
    var buf: [256]u21 = undefined;
    return q.terms[0].score(&q, try words.lower(&buf, text));
}

test "model alignment handles overlapping runs, reordered groups, word starts and astral pairs" {
    const t = std.testing;
    try t.expectEqual(@as(i64, -1000 - 100 - 500 + 6), (try matchForTest("test", "TEST")).?);
    try t.expectEqual(try matchForTest("opus", "xxopus opus"), try matchForTest("opus", "xxxxxx opus"));
    try t.expect((try matchForTest("fb", "foo-bar")).? < (try matchForTest("fb", "afbx")).?);
    try t.expect((try matchForTest("foo", "foobar")).? < (try matchForTest("foo", "f_o_o_bar")).?);
    try t.expect((try matchForTest("abc", "aXbXc")) != null);
    try t.expect((try matchForTest("abc", "cba")) == null);
    try t.expect((try matchForTest("abcd", "abc")) == null);
    try t.expect((try matchForTest("codex52", "gpt-5.2-codex")) != null);
    try t.expectEqual((try matchForTest("2ab", "2ab")).? + 50, (try matchForTest("ab2", "2ab")).?);
    try t.expectEqual((try matchForTest("ab2", "ab2")).? + 50, (try matchForTest("2ab", "ab2")).?);
    try t.expectEqual(@as(i64, -1000 - 100 - 150 + 1), (try matchForTest("😀", "😀")).?);
    // High and low surrogates of 😀 can be found separately in these
    // two *different* characters. Never treat their halves as a hit.
    try t.expect((try matchForTest("😀", "\u{1f603}\u{1fa00}")) == null);
    try t.expect((try matchForTest("ΟΣ", "ΟΣ")) != null);
}

fn expectOrder(items: []const Item, query: []const u8, style: Style, expected: []const usize) !void {
    const t = std.testing;
    const hits = try search(t.allocator, items, query, style);
    defer t.allocator.free(hits);
    try t.expectEqual(expected.len, hits.len);
    for (expected, hits) |index, hit| try t.expectEqual(index, hit.index);
}

test "model filter distinguishes CLI table fields, selector fields, penalties and optional defaults" {
    const items = [_]Item{
        .{ .provider = "z", .id = "qwen3.8-27b-draft", .rank = 8, .label = "Cache" },
        .{ .provider = "z", .id = "qwen3.8-27b", .name = "Secret alias", .is_default = true },
        .{ .provider = "a", .id = "llama-3b", .rank = 4 },
    };
    try expectOrder(&items, " // ", .selector, &.{ 0, 1, 2 });
    try expectOrder(&items, "", .list, &.{ 2, 1, 0 });
    try expectOrder(&items, "z/QWEN", .list, &.{ 1, 0 });
    try expectOrder(&items, "3b", .scope, &.{ 2, 1, 0 });
    try expectOrder(&items, "z\u{feff}cache", .selector, &.{0});
    try expectOrder(&items, "alias", .selector, &.{1});
    try expectOrder(&items, "alias", .list, &.{});
    try expectOrder(&items, "D", .selector, &.{ 1, 0 });
    try expectOrder(&items, "default", .scope, &.{});
}

test "selector prefers a real model name over a long scattered provider" {
    const models = [_]Item{
        .{ .provider = "fireworks", .id = "accounts/fireworks/models/deepseek-v4-flash-0731" },
        .{ .provider = "fireworks", .id = "accounts/fireworks/models/kimi-k3" },
        .{ .provider = "fireworks", .id = "accounts/fireworks/routers/firerouter", .name = "FireRouter" },
    };
    const t = std.testing;
    const hits = try search(t.allocator, &models, "firerouter", .selector);
    defer t.allocator.free(hits);
    try t.expectEqual(@as(usize, 2), hits[0].index);
}

fn allocationTest(a: std.mem.Allocator) !void {
    const items = [_]Item{ .{ .provider = "one", .id = "a" }, .{ .provider = "two", .id = "b" } };
    const hits = try search(a, &items, "b", .list);
    defer a.free(hits);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
}

test "bounded model filters validate before use and preserve original indices" {
    const t = std.testing;
    const items = [_]Item{ .{ .provider = "one", .id = "ab" }, .{ .provider = "two", .id = "ab" } };
    var buf: [2]Hit = undefined;
    const ties = try rankInto(&buf, &items, &.{ 1, 0 }, "a", .scope);
    try t.expectEqual(@as(usize, 1), ties[0].index);
    try t.expectEqual(@as(usize, 0), ties[1].index);
    try t.expectError(error.ModelQueryTooLong, search(t.allocator, &items, "x" ** 257, .scope));
    try t.expectError(error.TooManyModelTerms, search(t.allocator, &items, "a " ** 17, .scope));
    try t.expectError(error.InvalidUtf8, search(t.allocator, &items, "\xff", .scope));
    try t.expectError(error.InvalidSearchItem, search(t.allocator, &.{.{ .provider = "", .id = "x" }}, "", .scope));
    try t.expectError(error.InvalidSearchOrder, rankInto(&buf, &items, &.{ 1, 1 }, "", .scope));
    try t.expectError(error.InvalidSearchOrder, rankInto(&buf, &items, &.{ 1, 2 }, "", .scope));
    try t.expectError(error.SearchBufferTooSmall, rankInto(buf[0..1], &items, null, "", .scope));
    try t.checkAllAllocationFailures(t.allocator, allocationTest, .{});
}
