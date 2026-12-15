//! Thread existing saved-session headers for a terminal selector. Parent
//! hints are inert bytes: never resolve, follow, substitute or open a path.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_items = 20_000;
const max_path_bytes = 4096;
const ambiguous = std.math.maxInt(usize);

pub const Header = struct {
    path: []const u8,
    parent_hint: ?[]const u8 = null,
};

pub const Row = struct {
    index: usize,
    depth: usize,
};

fn key(path: []const u8) bool {
    return path.len != 0 and path.len <= max_path_bytes and std.fs.path.isAbsolute(path) and
        std.mem.indexOfAny(u8, path, "\x00\r\n") == null and std.unicode.utf8ValidateSlice(path);
}

fn earlier(newest: []const usize, a: usize, b: usize) bool {
    return newest[a] < newest[b] or (newest[a] == newest[b] and a < b);
}

/// Input is the already-visible scope, newest first. Return an owned list
/// of original row indices, with parents before their children. No I/O.
pub fn order(gpa: Allocator, items: []const Header) ![]Row {
    if (items.len > max_items) return error.TooManyEntriesForPicker;
    const n = items.len;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();

    var paths: std.StringHashMapUnmanaged(usize) = .empty;
    try paths.ensureTotalCapacity(a, @intCast(n));
    for (items, 0..) |h, i| {
        if (!key(h.path)) continue;
        const slot = paths.getOrPutAssumeCapacity(h.path);
        slot.value_ptr.* = if (slot.found_existing) ambiguous else i;
    }
    const parents = try a.alloc(?usize, n);
    @memset(parents, null);
    for (items, 0..) |h, i| {
        const hint = h.parent_hint orelse continue;
        if (!key(hint)) continue;
        const p = paths.get(hint) orelse continue;
        if (p != ambiguous and p != i) parents[i] = p;
    }

    // Iterative visitation avoids a stack proportional to the session
    // count. Cycles from old or malformed metadata become independent roots.
    const color = try a.alloc(enum(u2) { white, grey, black }, n);
    @memset(color, .white);
    const walk = try a.alloc(usize, n);
    for (0..n) |start| {
        if (color[start] != .white) continue;
        var count: usize = 0;
        var current: ?usize = start;
        while (current) |i| {
            if (color[i] != .white) break;
            color[i] = .grey;
            walk[count] = i;
            count += 1;
            current = parents[i];
        }
        if (current) |repeat| {
            if (color[repeat] == .grey) {
                const first = std.mem.indexOfScalar(usize, walk[0..count], repeat) orelse return error.InvalidSessionForest;
                for (walk[first..count]) |i| parents[i] = null;
            }
        }
        for (walk[0..count]) |i| color[i] = .black;
    }

    const offsets = try a.alloc(usize, n + 1);
    @memset(offsets, 0);
    const roots = try a.alloc(usize, n);
    var roots_len: usize = 0;
    for (parents, 0..) |p, i| {
        if (p) |k| {
            offsets[k + 1] += 1;
        } else {
            roots[roots_len] = i;
            roots_len += 1;
        }
    }
    for (1..offsets.len) |i| offsets[i] += offsets[i - 1];
    const next = try a.dupe(usize, offsets[0..n]);
    const edges = try a.alloc(usize, offsets[n]);
    for (parents, 0..) |p, i| {
        if (p) |k| {
            edges[next[k]] = i;
            next[k] += 1;
        }
    }

    // First traverse in any order to roll up the newest original index
    // for each subtree, then visit stable newest-first sibling groups.
    var read: usize = 0;
    var written = roots_len;
    @memcpy(walk[0..roots_len], roots[0..roots_len]);
    while (read < written) : (read += 1) {
        const i = walk[read];
        const kids = edges[offsets[i]..offsets[i + 1]];
        if (kids.len > n - written) return error.InvalidSessionForest;
        @memcpy(walk[written..][0..kids.len], kids);
        written += kids.len;
    }
    if (written != n) return error.InvalidSessionForest;
    const newest = try a.alloc(usize, n);
    for (newest, 0..) |*k, i| k.* = i;
    var tail = n;
    while (tail > 0) {
        tail -= 1;
        const i = walk[tail];
        if (parents[i]) |k| newest[k] = @min(newest[k], newest[i]);
    }
    std.mem.sortUnstable(usize, roots[0..roots_len], @as([]const usize, newest), earlier);
    for (0..n) |i| std.mem.sortUnstable(usize, edges[offsets[i]..offsets[i + 1]], @as([]const usize, newest), earlier);

    const out = try gpa.alloc(Row, n);
    errdefer gpa.free(out);
    const stack = try a.alloc(Row, n);
    var depth: usize = 0;
    var root = roots_len;
    while (root > 0) {
        root -= 1;
        stack[depth] = .{ .index = roots[root], .depth = 0 };
        depth += 1;
    }
    written = 0;
    while (depth > 0) {
        depth -= 1;
        const row = stack[depth];
        if (written == n) return error.InvalidSessionForest;
        out[written] = row;
        written += 1;
        const from = offsets[row.index];
        var end = offsets[row.index + 1];
        while (end > from) {
            end -= 1;
            if (depth == n) return error.InvalidSessionForest;
            stack[depth] = .{ .index = edges[end], .depth = row.depth + 1 };
            depth += 1;
        }
    }
    if (written != n) return error.InvalidSessionForest;
    return out;
}

const test_root = if (@import("builtin").os.tag == .windows) "C:\\synthetic\\" else "/synthetic/";
test "threaded sessions group only exact already-known parents, newest branches first" {
    const t = std.testing;
    const items = [_]Header{
        .{ .path = test_root ++ "child", .parent_hint = test_root ++ "older-parent" },
        .{ .path = test_root ++ "recent-other" },
        .{ .path = test_root ++ "orphan", .parent_hint = test_root ++ "not-listed" },
        .{ .path = test_root ++ "older-parent" },
        .{ .path = test_root ++ "other-child", .parent_hint = test_root ++ "recent-other" },
        .{ .path = test_root ++ "cycle-a", .parent_hint = test_root ++ "cycle-b" },
        .{ .path = test_root ++ "cycle-b", .parent_hint = test_root ++ "cycle-a" },
    };
    const rows = try order(t.allocator, &items);
    defer t.allocator.free(rows);
    const expected: []const Row = &.{
        .{ .index = 3, .depth = 0 }, .{ .index = 0, .depth = 1 },
        .{ .index = 1, .depth = 0 }, .{ .index = 4, .depth = 1 },
        .{ .index = 2, .depth = 0 }, .{ .index = 5, .depth = 0 },
        .{ .index = 6, .depth = 0 },
    };
    try t.expectEqualDeep(expected, @as([]const Row, rows));
}

test "ambiguous stored links never choose an arbitrary row" {
    const t = std.testing;
    const items = [_]Header{
        .{ .path = test_root ++ "same" },
        .{ .path = test_root ++ "child", .parent_hint = test_root ++ "same" },
        .{ .path = test_root ++ "same" },
        .{ .path = test_root ++ "relative-child", .parent_hint = "same" },
    };
    const rows = try order(t.allocator, &items);
    defer t.allocator.free(rows);
    for (rows, 0..) |r, i| {
        try t.expectEqual(i, r.index);
        try t.expectEqual(@as(usize, 0), r.depth);
    }
}

test "large linear metadata stays iterative and includes every known row" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const headers = try a.alloc(Header, 1600);
    for (headers, 0..) |*item, i| item.* = .{ .path = try std.fmt.allocPrint(a, test_root ++ "{d}", .{i}) };
    for (headers[0 .. headers.len - 1], 0..) |*item, i| item.parent_hint = headers[i + 1].path;
    const out = try order(t.allocator, headers);
    defer t.allocator.free(out);
    for (out, 0..) |r, i| {
        try t.expectEqual(i, r.depth);
        try t.expectEqual(headers.len - 1 - i, r.index);
    }
}
