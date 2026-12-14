//! Only compiled by test-normalization, using an explicit Unicode 17.0.0
//! NormalizationTest.txt as data. Never fetch anything in the Zig build.
const std = @import("std");
const normalization = @import("normalization.zig");

fn decode(a: std.mem.Allocator, field: []const u8) ![]const u8 {
    var bytes: std.ArrayList(u8) = .empty;
    var parts = std.mem.tokenizeAny(u8, field, " \t");
    while (parts.next()) |hex| {
        var buf: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(try std.fmt.parseInt(u21, hex, 16), &buf);
        try bytes.appendSlice(a, buf[0..len]);
    }
    return bytes.items;
}

test "NFD, NFC, NFKD and NFKC for all five columns of 20034 Unicode 17.0.0 normalization cases" {
    const raw = @embedFile("normalization-cases");
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
    try std.testing.expectEqualStrings("5019ffd530751a741900c849c0e010332f142a3612234639bd200b82138a87db", &std.fmt.bytesToHex(digest, .lower));
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var lines = std.mem.tokenizeAny(u8, raw, "\r\n");
    var count: usize = 0;
    while (lines.next()) |line| {
        if (line[0] == '#' or line[0] == '@') continue;
        defer _ = scratch.reset(.retain_capacity);
        var parts = std.mem.splitScalar(u8, line, ';');
        var columns: [5][]const u8 = undefined;
        for (&columns) |*entry| entry.* = try decode(a, parts.next() orelse return error.MissingColumn);
        for (columns, 0..) |field, i| {
            try std.testing.expectEqualStrings(if (i < 3) columns[2] else columns[4], try normalization.nfd(a, field));
            try std.testing.expectEqualStrings(if (i < 3) columns[1] else columns[3], try normalization.normalize(.nfc, a, field));
            try std.testing.expectEqualStrings(columns[4], try normalization.normalize(.nfkd, a, field));
            try std.testing.expectEqualStrings(columns[3], try normalization.normalize(.nfkc, a, field));
        }
        count += 1;
    }
    try std.testing.expectEqual(20034, count);
}
