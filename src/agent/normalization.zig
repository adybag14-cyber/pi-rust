//! Unicode 17 normalization for candidate generation and opt-in comparison.
//! Use only NFD for path lookup. Never normalize a destination or a whole file on write.
//! UAX #15: https://www.unicode.org/reports/tr15/
const std = @import("std");
const data = @import("normalization_data.zig");
const Allocator = std.mem.Allocator;

fn lookup(comptime n: usize, table: []const [n]u21, cp: u21) ?[n]u21 {
    var lo: usize = 0;
    var hi = table.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (table[mid][0] == cp) return table[mid];
        if (table[mid][0] < cp) lo = mid + 1 else hi = mid;
    }
    return null;
}

pub const Point = struct {
    // Original half-open byte range. All descendants inherit it; canonical
    // composition takes the union, including intervening reordered marks.
    start: u32 = 0,
    end: u32 = 0,
    cp: u21,
    ccc: u8,

    fn less(_: void, lhs: Point, rhs: Point) bool {
        return lhs.ccc < rhs.ccc;
    }
};

const max_points = 1 << 20;
const ExpandError = Allocator.Error || error{NormalizationTooLarge};

fn expand(comptime compatibility: bool, a: Allocator, items: *std.ArrayList(Point), cp: u21) ExpandError!void {
    // Compatibility expansion can turn a single character into 18 others.
    if (items.items.len >= max_points) return error.NormalizationTooLarge;
    // Algorithmic Hangul syllable decomposition into L, V and optional T.
    if (cp >= 0xac00 and cp < 0xac00 + 19 * 21 * 28) {
        const s = cp - 0xac00;
        if (items.items.len + @as(usize, if (s % 28 == 0) 2 else 3) > max_points) return error.NormalizationTooLarge;
        try items.append(a, .{ .cp = 0x1100 + s / (21 * 28), .ccc = 0 });
        try items.append(a, .{ .cp = 0x1161 + (s / 28) % 21, .ccc = 0 });
        if (s % 28 != 0) try items.append(a, .{ .cp = 0x11a7 + s % 28, .ccc = 0 });
        return;
    }
    if (compatibility and cp >= 0xa0) {
        if (lookup(3, &data.compatibility, cp)) |mapping| {
            const start: usize = mapping[1];
            for (data.sequence[start..][0..mapping[2]]) |value| try expand(true, a, items, value);
            return;
        }
    }
    if (cp >= 0xc0) {
        if (lookup(3, &data.canonical, cp)) |mapping| {
            try expand(compatibility, a, items, mapping[1]);
            if (mapping[2] != 0) try expand(compatibility, a, items, mapping[2]);
            return;
        }
    }
    const ccc: u8 = if (cp < 0x300) 0 else if (lookup(2, &data.classes, cp)) |row| @intCast(row[1]) else 0;
    try items.append(a, .{ .cp = cp, .ccc = ccc });
}

fn composePair(starter: u21, point: u21) ?u21 {
    // Algorithmic L+V -> LV and LV+T -> LVT Hangul composition.
    if (starter >= 0x1100 and starter < 0x1100 + 19 and point >= 0x1161 and point < 0x1161 + 21)
        return 0xac00 + ((starter - 0x1100) * 21 + (point - 0x1161)) * 28;
    if (starter >= 0xac00 and starter < 0xac00 + 19 * 21 * 28 and (starter - 0xac00) % 28 == 0 and point > 0x11a7 and point < 0x11a7 + 28)
        return starter + (point - 0x11a7);

    const table = &data.compositions;
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const row = table[mid];
        if (row[0] == starter and row[1] == point) return row[2];
        if (row[0] < starter or (row[0] == starter and row[1] < point)) lo = mid + 1 else hi = mid;
    }
    return null;
}

fn compose(points: []Point) []Point {
    var used: usize = 0;
    var starter: ?usize = null;
    var previous: u8 = 0;
    for (points) |p| {
        if (starter) |index| {
            // A mark of the same or a higher class blocks the composition.
            if (previous == 0 or previous < p.ccc) {
                if (composePair(points[index].cp, p.cp)) |combined| {
                    points[index].cp = combined;
                    points[index].start = @min(points[index].start, p.start);
                    points[index].end = @max(points[index].end, p.end);
                    continue;
                }
            }
        }
        if (p.ccc == 0) starter = used;
        points[used] = p;
        previous = p.ccc;
        used += 1;
    }
    return points[0..used];
}

pub const Form = enum { nfd, nfc, nfkd, nfkc };

pub fn nfd(a: Allocator, text: []const u8) ![]u8 {
    return normalize(.nfd, a, text);
}

/// Caller owns the returned UTF-8. Sort only out-of-order runs of combining
/// marks, stably: equal classes retain their order, and no mark moves across
/// a starter (including a path separator).
pub fn normalize(comptime form: Form, a: Allocator, text: []const u8) ![]u8 {
    for (text) |byte| {
        if (!std.ascii.isAscii(byte)) break;
    } else return a.dupe(u8, text);
    var points = try codepoints(form, a, text);
    defer points.deinit(a);
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(a);
    for (points.items) |p| {
        var buf: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(p.cp, &buf);
        try result.appendSlice(a, buf[0..len]);
    }
    return result.toOwnedSlice(a);
}

/// As normalize, retaining origin ranges for non-destructive matching.
pub fn codepoints(comptime form: Form, a: Allocator, text: []const u8) !std.ArrayList(Point) {
    if (text.len > max_points) return error.NormalizationTooLarge;
    const view = try std.unicode.Utf8View.init(text);
    var iter = view.iterator();
    var points = try std.ArrayList(Point).initCapacity(a, text.len);
    errdefer points.deinit(a);
    var last: u32 = 0;
    while (iter.nextCodepoint()) |cp| {
        const old_len = points.items.len;
        try expand(form == .nfkd or form == .nfkc, a, &points, cp);
        for (points.items[old_len..]) |*point| {
            point.start = last;
            point.end = @intCast(iter.i);
        }
        last = @intCast(iter.i);
    }
    var start: usize = 0;
    var disordered = false;
    for (points.items, 0..) |p, i| {
        if (p.ccc == 0) {
            if (disordered) std.mem.sort(Point, points.items[start..i], {}, Point.less);
            start = i + 1;
            disordered = false;
        } else if (i != start and points.items[i - 1].ccc > p.ccc) disordered = true;
    }
    if (disordered) std.mem.sort(Point, points.items[start..], {}, Point.less);

    if (form == .nfc or form == .nfkc) points.items = compose(points.items);
    return points;
}

test "canonical decomposition, leading marks, stable ordering, Hangul and compatibility exclusions" {
    const a = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "ascii", "ascii" },
        .{ "\u{1fa}", "A\u{30a}\u{301}" },
        .{ "\u{212b}", "A\u{30a}" },
        .{ "\u{ac00}\u{d7a3}", "\u{1100}\u{1161}\u{1112}\u{1175}\u{11c2}" },
        .{ "\u{301}\u{300}\u{323}/\u{327}", "\u{323}\u{301}\u{300}/\u{327}" },
        .{ "\u{fb01}\u{a0}\u{3000}", "\u{fb01}\u{a0}\u{3000}" },
    };
    for (cases) |pair| {
        const bytes = try nfd(a, pair[0]);
        defer a.free(bytes);
        try std.testing.expectEqualStrings(pair[1], bytes);
    }
    try std.testing.expectError(error.InvalidUtf8, nfd(a, "\xff"));
}

test "compatibility normalization with canonical composition and blocking" {
    const a = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "\u{fb01}\u{3000}\u{ff11}", "fi 1" },
        .{ "e\u{301}", "é" },
        .{ "A\u{30a}\u{301}", "\u{1fa}" },
        .{ "A\u{30b}\u{30a}", "A\u{30b}\u{30a}" },
        .{ "\u{1100}\u{1161}\u{11a8}", "\u{ac01}" },
        .{ "\u{958}", "\u{915}\u{93c}" },
        .{ "\u{2026}\u{202f}\u{b2}", "... 2" },
    };
    for (cases) |row| {
        const text = try normalize(.nfkc, a, row[0]);
        defer a.free(text);
        try std.testing.expectEqualStrings(row[1], text);
    }
}
