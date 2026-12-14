//! Host-only differential checks, outside the normal install/test graph.
//! The Node generator emits inert records, never Zig or shell source.
const std = @import("std");
const search = @import("tui/model_search.zig");
const words = @import("tui/model_words.zig");
const t = std.testing;
const cases = @embedFile("model-cases");

test "all Unicode scalar word flags and lowercase mappings agree with Node Unicode 17" {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [4096 * 9]u8 = undefined;
    var pos: usize = 0;
    var checked: usize = 0;
    for (0..0x110000) |i| {
        if (i >= 0xd800 and i <= 0xdfff) continue;
        const cp: u21 = @intCast(i);
        var encoded: [4]u8 = undefined;
        const bytes = try std.unicode.utf8Encode(cp, &encoded);
        var out: [4]u21 = undefined;
        const folded = try words.lower(&out, encoded[0..bytes]);
        try t.expect(folded.len == 1 or folded.len == 2);
        std.mem.writeInt(u32, buf[pos..][0..4], folded[0], .little);
        std.mem.writeInt(u32, buf[pos + 4 ..][0..4], if (folded.len == 2) folded[1] else 0, .little);
        buf[pos + 8] = words.flags(cp);
        checked += 1;
        pos += 9;
        if (pos == buf.len) {
            hash.update(&buf);
            pos = 0;
        }
    }
    hash.update(buf[0..pos]);
    const digest = std.fmt.bytesToHex(hash.finalResult(), .lower);
    try t.expectEqual(1_112_064, checked);
    try t.expectEqualStrings(cases[0..64], &digest);
}

test "1152 model searches and 2304 names agree with independent offline oracle" {
    const Want = struct { index: usize, total: i64 };
    const Row = struct {
        items: []const search.Item,
        query: []const u8,
        names: []const ?[]const u8,
        list: []const Want,
        selector: []const Want,
        scope: []const Want,
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rows = std.mem.tokenizeAny(u8, cases, "\r\n");
    _ = rows.next();
    var n: usize = 0;
    while (rows.next()) |line| {
        defer _ = arena.reset(.retain_capacity);
        const row = try std.json.parseFromSliceLeaky(Row, a, line, .{});
        errdefer std.debug.print("Model search row {d}: {s}\n", .{ n, row.query });
        try t.expectEqual(6, row.items.len);
        for (row.items, row.names) |item, wanted| {
            const got = try search.distinctName(item.id, item.name);
            if (wanted) |name| {
                try t.expect(got != null);
                try t.expectEqualStrings(name, got.?);
            } else try t.expect(got == null);
        }
        inline for (.{ search.Style.list, search.Style.selector, search.Style.scope }) |style| {
            const wanted = @field(row, @tagName(style));
            const hits = try search.search(a, row.items, row.query, style);
            try t.expectEqual(wanted.len, hits.len);
            for (wanted, hits) |expected, actual| {
                try t.expectEqual(expected.index, actual.index);
                try t.expectEqual(expected.total, actual.score_tenths);
            }
        }
        n += 1;
    }
    try t.expectEqual(384, n);
}
