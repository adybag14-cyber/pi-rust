//! Parent-before-child indices in file order. All returned slices and the
//! intermediate tables belong to the caller's per-request scratch arena.
const std = @import("std");
const session = @import("../agent/session.zig");

/// Children of entry i occupy one contiguous slice. Roots use lists[len].
/// The terminal picker may reorder this scratch data; RPC preserves order.
pub fn children(arena: std.mem.Allocator, sess: *const session.Session) ![][]usize {
    const n = sess.entries.items.len;
    const counts = try arena.alloc(usize, n + 1);
    @memset(counts, 0);
    const parents = try arena.alloc(usize, n);
    for (sess.entries.items, parents, 0..) |e, *parent, i| {
        parent.* = if (e.parent_id) |id| sess.index.get(id) orelse return error.InvalidSession else n;
        if (e.parent_id != null and parent.* >= i) return error.InvalidSession;
        counts[parent.*] += 1;
    }
    const slots = try arena.alloc(usize, n);
    const lists = try arena.alloc([]usize, n + 1);
    var offset: usize = 0;
    for (counts, lists) |count, *list| {
        list.* = slots[offset..][0..count];
        offset += count;
    }
    @memset(counts, 0);
    for (parents, 0..) |parent, i| {
        lists[parent][counts[parent]] = i;
        counts[parent] += 1;
    }
    return lists;
}

pub const Row = struct {
    index: usize,
    parent: ?usize,
    end: usize,
    indent: usize,
    on_path: bool,
};

pub const Outline = struct {
    rows: []Row,
    selected: usize,
};

/// Iterative preorder; parents and exclusive subtree ends are row numbers,
/// not session indices. Only a split increases the visual indent. Prioritize
/// the active ancestry without changing sibling order anywhere else.
pub fn outline(arena: std.mem.Allocator, sess: *const session.Session) !Outline {
    const lists = try children(arena, sess);
    const n = sess.entries.items.len;
    const active = try arena.alloc(bool, n);
    @memset(active, false);
    if (sess.lastEntryId()) |id| active[sess.index.get(id) orelse return error.InvalidSession] = true;

    // The virtual root is processed last so all root paths are known.
    for (0..n + 1) |k| {
        const parent = if (k == n) n else n - 1 - k;
        const siblings = lists[parent];
        for (siblings, 0..) |idx, j| {
            if (!active[idx]) continue;
            if (parent < n) active[parent] = true;
            if (j > 0) {
                std.mem.copyBackwards(usize, siblings[1..][0..j], siblings[0..j]);
                siblings[0] = idx;
            }
            break;
        }
    }

    const Frame = struct { index: usize, row: ?usize = null, indent: usize = 0, next: usize = 0 };
    const stack = try arena.alloc(Frame, n + 1);
    const rows = try arena.alloc(Row, n);
    stack[0] = .{ .index = n };
    var depth: usize = 1;
    var used: usize = 0;
    var selected: usize = 0;
    while (depth > 0) {
        const top = &stack[depth - 1];
        const branch = lists[top.index];
        if (top.next == branch.len) {
            if (top.row) |row| rows[row].end = used;
            depth -= 1;
            continue;
        }
        const index = branch[top.next];
        top.next += 1;
        const indent = top.indent + @as(usize, @intFromBool(branch.len > 1));
        rows[used] = .{ .index = index, .parent = top.row, .end = used + 1, .indent = indent, .on_path = active[index] };
        if (active[index]) selected = used;
        stack[depth] = .{ .index = index, .row = used, .indent = indent };
        used += 1;
        depth += 1;
    }
    return .{ .rows = rows, .selected = selected };
}

test "outline prefers the active subtree, not the newest entry or deepest child" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var s = try session.Session.init(std.testing.allocator, "id", ".");
    defer s.deinit();
    const root = try s.appendMessage(null, "user", "start", null, null);
    const left = try s.appendMessage(root, "assistant", "left", null, null);
    _ = try s.appendMessage(null, "user", "another root", null, null);
    const right = try s.appendMessage(root, "assistant", "right", null, null);
    _ = try s.appendMessage(left, "user", "left continuation", null, null);
    _ = try s.appendMessage(right, "user", "right continuation", null, null);
    try s.setTip(right);
    const o = try outline(arena.allocator(), &s);
    try std.testing.expectEqual(1, o.selected);
    for ([_]usize{ 0, 3, 5, 1, 4, 2 }, [_]usize{ 5, 3, 3, 5, 5, 6 }, o.rows, 0..) |idx, end, row, i| {
        try std.testing.expectEqual(idx, row.index);
        try std.testing.expectEqual(end, row.end);
        try std.testing.expectEqual(i <= 1, row.on_path);
    }
    try std.testing.expectEqual(o.rows[1].indent, o.rows[2].indent);
    try std.testing.expectEqual(@as(?usize, 3), o.rows[4].parent);
    // RPC must still see left first.
    const lists = try children(arena.allocator(), &s);
    try std.testing.expectEqualSlices(usize, &.{ 1, 3 }, lists[0]);
    try std.testing.expectEqualSlices(usize, &.{ 0, 2 }, lists[6]);
}

test "a long linear transcript stays flat with no recursion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var s = try session.Session.init(std.testing.allocator, "id", ".");
    defer s.deinit();
    for (0..2048) |_| _ = try s.appendMessage(s.lastEntryId(), "user", "next", null, null);
    const o = try outline(arena.allocator(), &s);
    try std.testing.expectEqual(2047, o.selected);
    try std.testing.expectEqual(2048, o.rows[0].end);
    try std.testing.expectEqual(0, o.rows[2047].indent);
}
