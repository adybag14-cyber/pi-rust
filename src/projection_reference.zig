//! Only built by test-projection-parity. All inputs are inert fixtures.
const std = @import("std");
const pi = @import("agent/pi_session.zig");

const Message = struct { id: []const u8, value: []const u8 };
const Probe = struct {
    selected: ?[]const u8,
    leaf: ?[]const u8,
    thinking: []const u8,
    model: ?[]const u8,
    provider: ?[]const u8,
    entries: []const pi.Context.Entry,
    messages: []const Message,
};

fn optionalText(expected: ?[]const u8, actual: ?[]const u8) !void {
    if (expected) |value| {
        try std.testing.expect(actual != null);
        try std.testing.expectEqualStrings(value, actual.?);
    } else try std.testing.expect(actual == null);
}

test "96 branching archives, 384 active and selected Pi v3 context projections" {
    const t = std.testing;
    var fixtures = std.heap.ArenaAllocator.init(t.allocator);
    defer fixtures.deinit();
    var lines = std.mem.tokenizeScalar(u8, @embedFile("projection-cases"), '\n');
    var count: usize = 0;
    var probes: usize = 0;
    while (lines.next()) |line| {
        defer _ = fixtures.reset(.retain_capacity);
        const Record = struct { source: []const u8, probes: []const Probe };
        const row = try std.json.parseFromSliceLeaky(Record, fixtures.allocator(), line, .{});
        for (row.probes, 0..) |expected, i| {
            errdefer std.debug.print("Projection fixture {d}, selection {d}\n", .{ count, i });
            var ctx: pi.Context = undefined;
            var session = try pi.explain(t.allocator, row.source, expected.selected, &ctx);
            defer ctx.deinit();
            defer session.deinit();
            try optionalText(expected.leaf, ctx.selected_leaf);
            try t.expectEqualStrings(expected.thinking, ctx.thinking_level);
            try optionalText(expected.model, if (ctx.model) |m| m.model_id else null);
            try optionalText(expected.provider, if (ctx.model) |m| m.provider else null);
            try t.expectEqual(expected.entries.len, ctx.entries.len);
            for (expected.entries, ctx.entries) |want, got| {
                try t.expectEqualStrings(want.id, got.id);
                try t.expectEqualStrings(want.kind, got.kind);
                try t.expectEqual(want.source_index, got.source_index);
                try optionalText(want.edit_id, got.edit_id);
                try t.expectEqual(want.message_index, got.message_index);
            }
            try t.expectEqual(expected.messages.len, session.entries.items.len);
            for (expected.messages, session.entries.items) |want, got| {
                try t.expectEqualStrings(want.id, got.id);
                try t.expectEqualStrings(want.value, got.content);
            }
            probes += 1;
        }
        count += 1;
    }
    try t.expectEqual(96, count);
    try t.expectEqual(384, probes);
}
