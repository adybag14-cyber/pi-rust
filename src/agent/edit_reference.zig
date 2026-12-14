//! Only built by test-edit-parity. All records are inert, generated text.
const std = @import("std");
const files = @import("files.zig");

test "3000 byte-exact edit plans, 6000 reversed replacements including mixed CR/CRLF and Unicode" {
    const Row = struct {
        source: []const u8,
        edits: []const files.Edit,
        fuzzy: bool,
        expected: []const u8,
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lines = std.mem.tokenizeScalar(u8, @embedFile("edit-cases"), '\n');
    var count: usize = 0;
    var replacements: usize = 0;
    while (lines.next()) |line| {
        defer _ = arena.reset(.retain_capacity);
        const row = try std.json.parseFromSliceLeaky(Row, a, line, .{});
        errdefer std.debug.print("Edit fixture {d}: {s}\n", .{ count, line });
        var preview = try files.previewEdits(a, row.source, row.edits, .{ .fuzzy = row.fuzzy });
        defer preview.deinit(a);
        try std.testing.expectEqualStrings(row.expected, preview.content);
        replacements += row.edits.len;
        count += 1;
    }
    try std.testing.expectEqual(3000, count);
    try std.testing.expectEqual(6000, replacements);
}
