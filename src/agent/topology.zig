//! Metadata-only, source-order index. Each entry occupies one row and one
//! slot in the compressed child lists. No recursion, even on deep archives.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Row = struct {
    entryId: []const u8,
    parentId: ?[]const u8,
    depth: usize,
    childCount: usize = 0,
    leaf: bool = true,
    active: bool = false,
    onActivePath: bool = false,
};

pub const Ids = std.StringHashMapUnmanaged(usize);

pub const Tree = struct {
    entries: []const Row = &.{},
    memory: std.heap.ArenaAllocator,
    ids: Ids = .empty,
    tip: ?usize = null,
    parents: []const ?usize = &.{},
    offsets: []const usize = &.{},
    links: []const usize = &.{},

    pub fn deinit(self: *Tree) void {
        self.memory.deinit();
        self.* = undefined;
    }

    /// Exact ID lookup in this snapshot, including inactive internal nodes.
    pub fn indexOf(self: *const Tree, id: []const u8) ?usize {
        return self.ids.get(id);
    }

    /// null means root, not a missing node.
    pub fn parentIndex(self: *const Tree, index: usize) error{UnknownEntry}!?usize {
        if (index >= self.entries.len) return error.UnknownEntry;
        return self.parents[index];
    }

    /// Borrow indices into entries in physical order. null selects the roots.
    pub fn childIndices(self: *const Tree, parent: ?usize) error{UnknownEntry}![]const usize {
        const index = if (parent) |i| blk: {
            if (i >= self.entries.len) return error.UnknownEntry;
            break :blk i;
        } else self.entries.len;
        if (self.entries.len == 0) return &.{};
        return self.links[self.offsets[index]..self.offsets[index + 1]];
    }

    /// Collect the requested ancestry from root to tip, or the active path
    /// for null. All returned indices refer to this same snapshot; caller
    /// frees the slice with gpa. Lookup never falls back to another tip.
    pub fn branchIndices(self: *const Tree, gpa: Allocator, id: ?[]const u8) ![]usize {
        const end_index = if (id) |key| self.indexOf(key) orelse return error.UnknownEntry else self.tip orelse return gpa.alloc(usize, 0);
        const ancestry = try gpa.alloc(usize, self.entries[end_index].depth + 1);
        var index = end_index;
        var remaining = ancestry.len;
        while (remaining > 0) {
            remaining -= 1;
            ancestry[remaining] = index;
            if (self.parents[index]) |p| index = p;
        }
        return ancestry;
    }

    /// For a live Session. Copy only stable IDs, never entry payloads.
    pub fn snapshot(gpa: Allocator, source: anytype, active: ?[]const u8) !Tree {
        if (source.len > 131072) return error.SessionTooLarge;
        var result = Tree{ .memory = std.heap.ArenaAllocator.init(gpa) };
        errdefer result.deinit();
        const a = result.memory.allocator();
        var ids: Ids = .empty;
        const parents = try a.alloc(?usize, source.len);
        for (source, parents, 0..) |item, *parent, i| {
            if (item.id.len == 0 or ids.contains(item.id)) return error.InvalidSession;
            parent.* = if (item.parent_id) |p| ids.get(p) orelse return error.InvalidSession else null;
            try ids.put(a, try a.dupe(u8, item.id), i);
        }
        const selected = if (active) |id| ids.get(id) orelse return error.InvalidSession else null;
        try result.finish(ids, parents, selected);
        return result;
    }

    // ids, keys and temporary parents are already in this snapshot's arena.
    // The scanner and the live-session bridge both enforce parent-before-child.
    pub fn finish(self: *Tree, ids: Ids, parents: []const ?usize, selected: ?usize) !void {
        const n = parents.len;
        if (ids.count() != n) return error.InvalidSession;
        if (n == 0) {
            if (selected != null) return error.InvalidSession;
            return;
        }
        const active_index = selected orelse return error.InvalidSession;
        if (active_index >= n) return error.InvalidSession;
        const a = self.memory.allocator();
        const rows = try a.alloc(Row, n);
        @memset(rows, Row{ .entryId = "", .parentId = null, .depth = 0 });
        var it = ids.iterator();
        while (it.next()) |item| {
            const index = item.value_ptr.*;
            if (index >= n or item.key_ptr.*.len == 0 or rows[index].entryId.len != 0) return error.InvalidSession;
            rows[index] = .{ .entryId = item.key_ptr.*, .parentId = null, .depth = 0 };
        }
        var roots: usize = 0;
        for (parents, 0..) |parent, i| {
            if (parent) |p| {
                if (p >= i) return error.InvalidSession;
                rows[p].leaf = false;
                rows[p].childCount += 1;
                rows[i].depth = rows[p].depth + 1;
                rows[i].parentId = rows[p].entryId;
            } else roots += 1;
        }
        rows[active_index].active = true;
        var cursor = selected;
        while (cursor) |index| {
            rows[index].onActivePath = true;
            cursor = parents[index];
        }

        // Store end offsets first. Fill backwards to keep input ordering
        // while converting every end into a start; the sentinel stays at n.
        const offsets = try a.alloc(usize, n + 2);
        var end: usize = 0;
        for (rows, 0..) |row, i| {
            end += row.childCount;
            offsets[i] = end;
        }
        std.debug.assert(end + roots == n);
        offsets[n] = n;
        offsets[n + 1] = n;
        const links = try a.alloc(usize, n);
        var i: usize = n;
        while (i > 0) {
            i -= 1;
            const p = parents[i] orelse n;
            offsets[p] -= 1;
            links[offsets[p]] = i;
        }
        self.entries = rows;
        self.ids = ids;
        self.tip = selected;
        self.parents = parents;
        self.offsets = offsets;
        self.links = links;
    }
};

const Example = struct { id: []const u8, parent_id: ?[]const u8 = null };

fn checkSnapshot(a: Allocator) !void {
    const source = [_]Example{
        .{ .id = "r" },                   .{ .id = "a", .parent_id = "r" }, .{ .id = "s" },
        .{ .id = "b", .parent_id = "r" }, .{ .id = "c", .parent_id = "a" }, .{ .id = "d", .parent_id = "s" },
        .{ .id = "e", .parent_id = "r" },
    };
    var view = try Tree.snapshot(a, &source, "a");
    defer view.deinit();
    const t = std.testing;
    try t.expectEqualSlices(usize, &.{ 0, 2 }, try view.childIndices(null));
    try t.expectEqualSlices(usize, &.{ 1, 3, 6 }, try view.childIndices(0));
    try t.expectEqualSlices(usize, &.{4}, try view.childIndices(1));
    try t.expectEqualSlices(usize, &.{5}, try view.childIndices(2));
    try t.expectEqualSlices(usize, &.{}, try view.childIndices(6));
    try t.expectEqual(2, view.entries[4].depth);
    try t.expectEqual(1, (try view.parentIndex(4)).?);
    try t.expect((try view.parentIndex(0)) == null);
    try t.expectError(error.UnknownEntry, view.parentIndex(7));
    try t.expect(view.entries[1].active and !view.entries[1].leaf and !view.entries[4].onActivePath);
    const active = try view.branchIndices(a, null);
    defer a.free(active);
    try t.expectEqualSlices(usize, &.{ 0, 1 }, active);
    const other = try view.branchIndices(a, "c");
    defer a.free(other);
    try t.expectEqualSlices(usize, &.{ 0, 1, 4 }, other);
    try t.expectError(error.UnknownEntry, view.branchIndices(a, "not-present"));
}

test "roots, children, internal tip and a second ancestry survive allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkSnapshot, .{});
}

test "empty tree and invalid branches" {
    const t = std.testing;
    const a = t.allocator;
    var empty = try Tree.snapshot(a, &[_]Example{}, null);
    defer empty.deinit();
    try t.expectEqualSlices(usize, &.{}, try empty.childIndices(null));
    const none = try empty.branchIndices(a, null);
    defer a.free(none);
    try t.expectEqualSlices(usize, &.{}, none);
    try t.expectError(error.UnknownEntry, empty.childIndices(0));
    try t.expectError(error.UnknownEntry, empty.branchIndices(a, "missing"));
    try t.expectError(error.InvalidSession, Tree.snapshot(a, &[_]Example{.{ .id = "a", .parent_id = "b" }}, "a"));
    try t.expectError(error.InvalidSession, Tree.snapshot(a, &[_]Example{.{ .id = "a" }}, "missing"));
    try t.expectError(error.InvalidSession, Tree.snapshot(a, &[_]Example{ .{ .id = "a" }, .{ .id = "a" } }, "a"));
}

test "deep ancestry and child walks are iterative, including a saved interior tip" {
    const t = std.testing;
    const a = t.allocator;
    const n = 20_000;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const rows = try scratch.allocator().alloc(Example, n);
    var prev: ?[]const u8 = null;
    for (rows, 0..) |*row, i| {
        const id = try std.fmt.allocPrint(scratch.allocator(), "chain:{d}", .{i});
        row.* = .{ .id = id, .parent_id = prev };
        prev = id;
    }
    const mid = n / 2;
    var view = try Tree.snapshot(a, rows, rows[mid].id);
    defer view.deinit();
    const branch = try view.branchIndices(a, prev);
    defer a.free(branch);
    try t.expectEqual(n, branch.len);
    for (branch, 0..) |index, i| {
        try t.expectEqual(i, index);
        try t.expectEqual(i, view.entries[i].depth);
        try t.expectEqual(i <= mid, view.entries[i].onActivePath);
        try t.expectEqual(i == mid, view.entries[i].active);
        const children = try view.childIndices(index);
        if (i == n - 1) {
            try t.expectEqual(0, children.len);
        } else {
            try t.expectEqual(1, children.len);
            try t.expectEqual(i + 1, children[0]);
        }
    }
}
