//! Unicode 17 canonical decomposition for path lookup only. Never rewrite
//! a user prompt, file body, or destination spelling with these routines.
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

const Point = struct {
    cp: u21,
    ccc: u8,

    fn less(_: void, lhs: Point, rhs: Point) bool {
        return lhs.ccc < rhs.ccc;
    }
};

fn expand(a: Allocator, items: *std.ArrayList(Point), cp: u21) Allocator.Error!void {
    // Algorithmic Hangul syllable decomposition into L, V and optional T.
    if (cp >= 0xac00 and cp < 0xac00 + 19 * 21 * 28) {
        const s = cp - 0xac00;
        try items.append(a, .{ .cp = 0x1100 + s / (21 * 28), .ccc = 0 });
        try items.append(a, .{ .cp = 0x1161 + (s / 28) % 21, .ccc = 0 });
        if (s % 28 != 0) try items.append(a, .{ .cp = 0x11a7 + s % 28, .ccc = 0 });
        return;
    }
    if (cp >= 0xc0) {
        if (lookup(3, &data.canonical, cp)) |mapping| {
            try expand(a, items, mapping[1]);
            if (mapping[2] != 0) try expand(a, items, mapping[2]);
            return;
        }
    }
    const ccc: u8 = if (cp < 0x300) 0 else if (lookup(2, &data.classes, cp)) |row| @intCast(row[1]) else 0;
    try items.append(a, .{ .cp = cp, .ccc = ccc });
}

/// Caller owns the returned UTF-8. Sort only out-of-order runs of combining
/// marks, stably: equal classes retain their order, and no mark moves across
/// a starter (including a path separator).
pub fn nfd(a: Allocator, text: []const u8) ![]u8 {
    for (text) |byte| {
        if (!std.ascii.isAscii(byte)) break;
    } else return a.dupe(u8, text);
    const view = try std.unicode.Utf8View.init(text);
    var iter = view.iterator();
    var points: std.ArrayList(Point) = .empty;
    defer points.deinit(a);
    while (iter.nextCodepoint()) |cp| try expand(a, &points, cp);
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

    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(a);
    for (points.items) |p| {
        var buf: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(p.cp, &buf);
        try result.appendSlice(a, buf[0..len]);
    }
    return result.toOwnedSlice(a);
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
