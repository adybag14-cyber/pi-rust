//! Stable names from the last independent original CLI harness.
const std = @import("std");

pub const original_names = @embedFile("legacy-case-ids.txt");
pub const original_count = 229;

// All actual IDs must be unique even if a filtered run would hide duplicates.
// The historical suite must remain an exact subset, not just a count.
pub fn validate(a: std.mem.Allocator, frozen: []const u8, expected_count: usize, entries: anytype) !void {
    var present: std.StringHashMapUnmanaged(void) = .empty;
    defer present.deinit(a);
    for (entries) |entry| {
        const found = try present.getOrPut(a, entry.name);
        if (found.found_existing) return error.DuplicateCliCase;
    }

    // Tolerate a developer's native CRLF checkout without changing the set.
    if (frozen.len == 0 or frozen[frozen.len - 1] != '\n') return error.MalformedLegacyRegistry;
    var lines = std.mem.splitScalar(u8, frozen[0 .. frozen.len - 1], '\n');
    var last: ?[]const u8 = null;
    var count: usize = 0;
    while (lines.next()) |raw| {
        const id = if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
        if (!std.mem.startsWith(u8, id, "test_") or id.len == 5) return error.MalformedLegacyRegistry;
        for (id) |c| {
            if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_') return error.MalformedLegacyRegistry;
        }
        if (last) |previous| if (std.mem.order(u8, previous, id) != .lt) return error.MalformedLegacyRegistry;
        last = id;
        count += 1;
    }
    if (count != expected_count) return error.MalformedLegacyRegistry;
    lines = std.mem.splitScalar(u8, frozen[0 .. frozen.len - 1], '\n');
    while (lines.next()) |raw| {
        const id = if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
        if (!present.contains(id)) return error.MissingLegacyCliCase;
    }
}
