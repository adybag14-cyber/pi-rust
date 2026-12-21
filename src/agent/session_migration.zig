//! Explicit, in-memory Pi archive schema upgrade. This is NOT a transcript
//! projection, a native session loader, a safe export or a provider context.
//! Every branch and opaque record can contain sensitive data. Never feed
//! the returned bytes directly to a provider. No filesystem or model I/O.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Session = @import("session.zig").Session;
const wire = @import("../ai/wire.zig");
const record_limit = 131072;
const none = std.math.maxInt(u32);

pub const Archive = struct {
    allocator: Allocator,
    bytes: []u8,
    original_version: u8,
    entries: usize,

    pub fn deinit(self: *Archive) void {
        std.crypto.secureZero(u8, self.bytes);
        self.allocator.free(self.bytes);
        self.* = undefined;
    }
};

fn eq(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

fn fieldValue(v: Value, key: []const u8) !Value {
    if (v != .object) return error.InvalidSession;
    const item = v.object.get(key) orelse return error.InvalidSession;
    return item;
}

fn string(v: Value, key: []const u8) ![]const u8 {
    const item = try fieldValue(v, key);
    if (item != .string or item.string.len == 0) return error.InvalidSession;
    return item.string;
}

fn index(v: Value) !usize {
    if (v != .number_string) return error.InvalidSession;
    const text = v.number_string;
    if (text.len == 0 or text.len > 10) return error.InvalidSession;
    for (text) |b| if (!std.ascii.isDigit(b)) return error.InvalidSession;
    return std.fmt.parseInt(usize, text, 10) catch return error.InvalidSession;
}

// Bounded ancestry queries even for a long chain of compactions. A sibling
// can precede a checkpoint in file order without being on its branch.
const Tree = struct {
    const Node = struct {
        id: []const u8,
        depth: u32,
        up: [18]u32,
    };
    a: Allocator,
    by_id: std.StringHashMapUnmanaged(u32) = .empty,
    nodes: std.ArrayList(Node) = .empty,

    fn push(self: *Tree, id: []const u8, parent: u32) !void {
        const at: u32 = @intCast(self.nodes.items.len);
        if (self.by_id.contains(id)) return error.InvalidSession;
        var node = Node{ .id = try self.a.dupe(u8, id), .depth = 0, .up = @splat(none) };
        if (parent != none) {
            node.depth = self.nodes.items[parent].depth + 1;
            node.up[0] = parent;
            for (1..node.up.len) |bit| {
                const prev = node.up[bit - 1];
                if (prev == none) break;
                node.up[bit] = self.nodes.items[prev].up[bit - 1];
            }
        }
        try self.by_id.put(self.a, node.id, at);
        try self.nodes.append(self.a, node);
    }

    fn ancestor(self: *const Tree, parent: u32, target: u32) bool {
        if (parent == none) return false;
        const depth = self.nodes.items[parent].depth;
        const wanted = self.nodes.items[target].depth;
        if (wanted > depth) return false;
        var diff = depth - wanted;
        var cursor = parent;
        var bit: usize = 0;
        while (diff > 0) : (bit += 1) {
            if ((diff & 1) == 1) cursor = self.nodes.items[cursor].up[bit];
            diff >>= 1;
        }
        return cursor == target;
    }

    fn priorId(self: *const Tree, id: []const u8) !u32 {
        const target = self.by_id.get(id) orelse return error.InvalidSession;
        return target;
    }

    fn validateRecordLinks(self: *const Tree, row: Value, kind: []const u8, parent: u32, version: u8) !void {
        if (eq(kind, "context_edit")) {
            // An earlier row in the file need not be an ancestor. Validate
            // the whole copy, including edits on inactive paths.
            if (version == 1) return error.AmbiguousLegacyTree;
            const target = try self.priorId(try string(row, "targetId"));
            if (!self.ancestor(parent, target)) return error.InvalidSession;
            const replacement = try fieldValue(row, "replacement");
            switch (replacement) {
                .null => {},
                .object => |obj| {
                    const content = obj.get("content") orelse return error.InvalidSession;
                    if (content != .string and content != .array) return error.InvalidSession;
                },
                else => return error.InvalidSession,
            }
        } else if (eq(kind, "label")) {
            if (version == 1) return error.AmbiguousLegacyTree;
            // A bookmark can intentionally point to an earlier sibling.
            _ = try self.priorId(try string(row, "targetId"));
            if (row.object.get("label")) |label| {
                if (label != .null and label != .string) return error.InvalidSession;
            }
        } else if (eq(kind, "branch_summary")) {
            // A branched copy can omit the abandoned path. This field is
            // descriptive, not a parent edge; keep any supplied descriptor.
            if (row.object.contains("fromId")) _ = try string(row, "fromId");
        }
    }

    fn accept(self: *Tree, scratch: Allocator, row: *Value, kind: []const u8, version: u8) !void {
        const count = self.nodes.items.len;
        if (count >= record_limit) return error.SessionTooLarge;
        const obj = &row.object;
        const id = if (version == 1) blk: {
            // Keep the existing read-only projector's IDs so previously
            // selected leaves still resolve. Do not overwrite a mixed tree.
            if (obj.contains("id") or obj.contains("parentId")) return error.AmbiguousLegacyTree;
            const next = try std.fmt.allocPrint(scratch, "legacy-{d}", .{count + 1});
            try obj.put(scratch, "id", .{ .string = next });
            try obj.put(scratch, "parentId", if (count == 0) .null else .{ .string = self.nodes.items[count - 1].id });
            break :blk next;
        } else try string(row.*, "id");
        const parent = switch (obj.get("parentId") orelse return error.InvalidSession) {
            .null => none,
            .string => |v| self.by_id.get(v) orelse return error.InvalidSession,
            else => return error.InvalidSession,
        };
        if (eq(kind, "compaction")) {
            if (version == 1) {
                if (obj.contains("firstKeptEntryId")) return error.AmbiguousLegacyTree;
                const at = try index(obj.get("firstKeptEntryIndex") orelse return error.InvalidSession);
                // The v1 index includes the header; the current entry
                // can be its own retain-none checkpoint, never a later row.
                if (at == 0 or at > count + 1) return error.InvalidSession;
                _ = obj.orderedRemove("firstKeptEntryIndex");
                const first = if (at == count + 1) id else self.nodes.items[at - 1].id;
                try obj.put(scratch, "firstKeptEntryId", .{ .string = first });
            }
            const first = try string(row.*, "firstKeptEntryId");
            // Pi represents a retain-none checkpoint with its own ID. All
            // other IDs must be genuine earlier ancestors of this entry.
            if (!eq(first, id)) {
                const target = self.by_id.get(first) orelse return error.InvalidSession;
                if (!self.ancestor(parent, target)) return error.InvalidSession;
            }
        }
        if (eq(kind, "message")) {
            const message = obj.getPtr("message") orelse return error.InvalidSession;
            const role = try string(message.*, "role");
            if (version < 3 and eq(role, "hookMessage")) {
                message.object.getPtr("role").?.* = .{ .string = "custom" };
            }
        }
        try self.validateRecordLinks(row.*, kind, parent, version);
        try self.push(id, parent);
    }
};

pub const Validation = struct {
    original_version: u8,
    entries: usize,
    output_bytes: usize,
};

/// Explicit copy, never an implicit migration during load. For already-v3
/// input, the same framing and bytes are returned in a new allocation.
pub fn migrate(gpa: Allocator, input: []const u8) !Archive {
    return walkMigration(Archive, gpa, input, Session.max_session_bytes);
}

/// Check the same whole archive and report the exact would-be copy length
/// without creating an owned output. Older versions still encode each row.
pub fn validate(gpa: Allocator, input: []const u8) !Validation {
    return walkMigration(Validation, gpa, input, Session.max_session_bytes);
}

fn walkMigration(comptime Result: type, gpa: Allocator, input: []const u8, max_bytes: usize) !Result {
    const materialize = Result == Archive;
    if (input.len > max_bytes) return error.SessionTooLarge;
    var retained = std.heap.ArenaAllocator.init(gpa);
    defer retained.deinit();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var tree = Tree{ .a = retained.allocator() };
    var output: std.ArrayList(u8) = .empty;
    defer {
        std.crypto.secureZero(u8, output.items);
        output.deinit(gpa);
    }
    var output_bytes: usize = 0;
    var version: u8 = 0;
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        defer _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const a = scratch.allocator();
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        try wire.checkJson(a, line);
        // Do not round opaque numbers (e.g. an extension's signed ID).
        var row = try std.json.parseFromSliceLeaky(Value, a, line, .{ .parse_numbers = false });
        const kind = try string(row, "type");
        if (version == 0) {
            if (!eq(kind, "session")) return error.InvalidSession;
            _ = try string(row, "id");
            _ = try string(row, "cwd");
            const raw = if (row.object.get("version")) |v| try index(v) else 1;
            if (raw < 1 or raw > 3) return error.UnsupportedSessionVersion;
            version = @intCast(raw);
            try row.object.put(a, "version", .{ .integer = 3 });
        } else {
            if (eq(kind, "session")) return error.InvalidSession;
            try tree.accept(a, &row, kind, version);
        }
        if (version == 3) continue;
        const encoded = try std.json.Stringify.valueAlloc(a, row, .{});
        // The row and its following LF must both fit, even in count-only mode.
        if (encoded.len >= max_bytes - output_bytes) return error.SessionTooLarge;
        if (materialize) {
            try output.appendSlice(gpa, encoded);
            try output.append(gpa, '\n');
        }
        output_bytes += encoded.len + 1;
    }
    if (version == 0) return error.InvalidSession;
    return if (materialize) .{
        .allocator = gpa,
        .bytes = if (version == 3) try gpa.dupe(u8, input) else try output.toOwnedSlice(gpa),
        .entries = tree.nodes.items.len,
        .original_version = version,
    } else .{
        .original_version = version,
        .entries = tree.nodes.items.len,
        .output_bytes = if (version == 3) input.len else output_bytes,
    };
}

test "schema upgrade retains opaque fields and compaction indices without editing source" {
    const t = std.testing;
    const fixture =
        \\{"type":"session","id":"s","cwd":"opaque/path"}
        \\{"type":"message","message":{"role":"user","content":"before"}}
        \\{"type":"custom","customType":"inert","data":{"signature":"unchanged","numeral":99999999999999999919.0000021234,"amount":1.0700e-3}}
        \\{"type":"message","message":{"role":"assistant","content":"kept"}}
        \\{"type":"compaction","summary":"earlier","firstKeptEntryIndex":3}
        \\{"type":"message","message":{"role":"hookMessage","content":"later","other":{"role":"hookMessage"}}}
    ;
    var copy = fixture.*;
    var upgraded = try migrate(t.allocator, &copy);
    defer upgraded.deinit();
    try t.expectEqualStrings(fixture, &copy);
    @memset(&copy, 'x');
    try t.expectEqual(@as(u8, 1), upgraded.original_version);
    try t.expectEqual(@as(usize, 5), upgraded.entries);
    for ([_][]const u8{
        "\"version\":3",
        "\"id\":\"legacy-5\",\"parentId\":\"legacy-4\"",
        "\"firstKeptEntryId\":\"legacy-3\"",
        "\"role\":\"custom\"",
        "\"other\":{\"role\":\"hookMessage\"}",
        "\"numeral\":99999999999999999919.0000021234",
        "\"amount\":1.0700e-3",
        "\"signature\":\"unchanged\"",
    }) |part| try t.expect(std.mem.indexOf(u8, upgraded.bytes, part) != null);
    try t.expect(std.mem.indexOf(u8, upgraded.bytes, "firstKeptEntryIndex") == null);
    var again = try migrate(t.allocator, upgraded.bytes);
    defer again.deinit();
    try t.expectEqualStrings(upgraded.bytes, again.bytes);
    try t.expect(upgraded.bytes.ptr != again.bytes.ptr);
    var visible = try Session.parseJsonl(t.allocator, upgraded.bytes);
    defer visible.deinit();
    try t.expectEqual(@as(usize, 3), visible.entries.items.len);
    try t.expectEqualStrings("kept", visible.entries.items[1].content);
    try t.expect(visible.entries.items[2].hiddenCustom());
}

test "v2 migration keeps sibling branches and v3 framing is idempotent" {
    const t = std.testing;
    const original =
        \\{"type":"session","version":2,"id":"s","cwd":"."}
        \\{"type":"message","id":"root","parentId":null,"message":{"role":"user","content":"input"}}
        \\{"type":"message","id":"left","parentId":"root","message":{"role":"hookMessage","content":"alternate"}}
        \\{"type":"message","id":"right","parentId":"root","message":{"role":"assistant","content":"active"}}
    ;
    var upgraded = try migrate(t.allocator, original);
    defer upgraded.deinit();
    try t.expectEqual(@as(u8, 2), upgraded.original_version);
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, upgraded.bytes, "\"parentId\":\"root\""));
    try t.expect(std.mem.indexOf(u8, upgraded.bytes, "\"role\":\"custom\"") != null);
    var branch = try Session.parseArchive(t.allocator, upgraded.bytes, .{ .leaf = "left" });
    defer branch.deinit();
    try t.expectEqualStrings("alternate", branch.entries.items[1].content);
    var current = try Session.parseJsonl(t.allocator, upgraded.bytes);
    defer current.deinit();
    try t.expectEqualStrings("active", current.entries.items[1].content);
    const framed = "\r\n { \"type\":\"session\", \"version\":3,\"id\":\"s\",\"cwd\":\".\" }\r\n\r\n";
    var same = try migrate(t.allocator, framed);
    defer same.deinit();
    try t.expectEqualStrings(framed, same.bytes);
}

test "retain-none compaction preserves the exact boundary in Pi v1 v2 and v3" {
    const t = std.testing;
    const a = t.allocator;
    const legacy =
        \\{"type":"session","id":"empty-cut-v1","cwd":"."}
        \\{"type":"message","message":{"role":"user","content":"not retained"}}
        \\{"type":"compaction","summary":"checkpoint witness","firstKeptEntryIndex":2}
        \\{"type":"message","message":{"role":"assistant","content":"after checkpoint"}}
    ;
    const structured =
        \\{"type":"message","id":"root","parentId":null,"message":{"role":"user","content":"not retained"}}
        \\{"type":"message","id":"side","parentId":"root","message":{"role":"assistant","content":"alternate branch"}}
        \\{"type":"compaction","id":"cut","parentId":"root","firstKeptEntryId":"cut","firstKeptEntryIndex":null,"summary":"checkpoint witness"}
        \\{"type":"message","id":"after","parentId":"cut","message":{"role":"assistant","content":"after checkpoint"}}
    ;
    const archives = [_][]const u8{
        legacy,
        "{\"type\":\"session\",\"version\":2,\"id\":\"empty-cut-v2\",\"cwd\":\".\"}\n" ++ structured,
        "\r\n{\"type\":\"session\",\"version\":3,\"id\":\"empty-cut-v3\",\"cwd\":\".\"}\r\n" ++ structured ++ "\r\n",
    };
    for (archives, 1..) |raw, version| {
        var result = try migrate(a, raw);
        defer result.deinit();
        try t.expectEqual(@as(u8, @intCast(version)), result.original_version);
        const id = if (version == 1) "legacy-2" else "cut";
        const exact = try std.fmt.allocPrint(a, "\"firstKeptEntryId\":\"{s}\"", .{id});
        defer a.free(exact);
        try t.expect(std.mem.indexOf(u8, result.bytes, exact) != null);
        try t.expect(std.mem.indexOf(u8, result.bytes, "not retained") != null);
        if (version != 1) try t.expect(std.mem.indexOf(u8, result.bytes, "\"firstKeptEntryIndex\":null") != null);
        if (version == 3) try t.expectEqualStrings(raw, result.bytes);
        var active = try Session.parseJsonl(a, result.bytes);
        defer active.deinit();
        try t.expectEqual(@as(usize, 2), active.entries.items.len);
        try t.expect(active.entries.items[0].kind == .summary);
        try t.expect(std.mem.indexOf(u8, active.entries.items[0].content, "checkpoint witness") != null);
        try t.expectEqualStrings("after checkpoint", active.entries.items[1].content);
        if (version != 1) {
            var side = try Session.parseArchive(a, result.bytes, .{ .leaf = "side" });
            defer side.deinit();
            try t.expectEqualStrings("alternate branch", side.entries.items[1].content);
        }
    }
    try t.expectError(error.InvalidSession, migrate(a, "{\"type\":\"session\",\"id\":\"s\",\"cwd\":\".\"}\n{\"type\":\"compaction\",\"firstKeptEntryIndex\":2}"));
}

test "whole-file migration validates edit ancestry without treating bookmarks or summaries as edits" {
    const t = std.testing;
    const a = t.allocator;
    const prefix = "{\"type\":\"session\",\"version\":3,\"id\":\"reference-fixture\",\"cwd\":\".\"}\r\n";
    const roots =
        "{\"type\":\"message\",\"id\":\"root\",\"parentId\":null,\"message\":{\"role\":\"user\",\"content\":\"start\"}}\r\n" ++
        "{\"type\":\"message\",\"id\":\"left\",\"parentId\":\"root\",\"message\":{\"role\":\"user\",\"content\":\"stale text\"}}\r\n" ++
        "{\"type\":\"message\",\"id\":\"right\",\"parentId\":\"root\",\"message\":{\"role\":\"assistant\",\"content\":\"other branch\"}}\r\n";
    const records =
        "{\"type\":\"branch_summary\",\"id\":\"summary\",\"parentId\":\"left\",\"fromId\":\"right\",\"summary\":\"historical description\"}\r\n" ++
        "{\"type\":\"label\",\"id\":\"bookmark\",\"parentId\":\"summary\",\"targetId\":\"right\",\"label\":\"right note\"}\r\n" ++
        "{\"type\":\"context_edit\",\"id\":\"edit\",\"parentId\":\"bookmark\",\"targetId\":\"left\",\"replacement\":{\"content\":\"edited text\"}}\r\n" ++
        "{\"type\":\"custom\",\"id\":\"metadata\",\"parentId\":\"edit\",\"customType\":\"opaque\",\"data\":{\"targetId\":\"future-metadata\",\"amount\":123456789012345.000002100}}\r\n" ++
        "{\"type\":\"branch_summary\",\"id\":\"detached\",\"parentId\":\"metadata\",\"fromId\":\"outside-this-copy\",\"summary\":\"abandoned source path\"}\r\n";
    const complete = prefix ++ roots ++ records;
    var checked = try migrate(a, complete);
    defer checked.deinit();
    try t.expectEqualStrings(complete, checked.bytes);
    try t.expectEqual(@as(usize, 8), checked.entries);

    var left = try Session.parseArchive(a, checked.bytes, .{ .leaf = "edit" });
    defer left.deinit();
    try t.expectEqualStrings("edited text", left.entries.items[1].content);
    var right = try Session.parseArchive(a, checked.bytes, .{ .leaf = "right" });
    defer right.deinit();
    try t.expectEqualStrings("other branch", right.entries.items[1].content);
    try t.expectEqualStrings("right note", right.entries.items[1].label.?);

    const bad = [_][]const u8{
        "{\"type\":\"context_edit\",\"id\":\"bad\",\"parentId\":\"left\",\"targetId\":\"right\",\"replacement\":null}",
        "{\"type\":\"context_edit\",\"id\":\"bad\",\"parentId\":\"left\",\"targetId\":\"bad\",\"replacement\":null}",
        "{\"type\":\"context_edit\",\"id\":\"bad\",\"parentId\":\"left\",\"targetId\":\"missing\",\"replacement\":null}",
        "{\"type\":\"context_edit\",\"id\":\"bad\",\"parentId\":\"left\",\"targetId\":\"left\",\"replacement\":{\"content\":7}}",
        "{\"type\":\"context_edit\",\"id\":\"bad\",\"parentId\":\"left\",\"targetId\":\"left\"}",
        "{\"type\":\"label\",\"id\":\"bad\",\"parentId\":\"left\",\"targetId\":\"missing\"}",
        "{\"type\":\"label\",\"id\":\"bad\",\"parentId\":\"left\",\"targetId\":\"right\",\"label\":true}",
        "{\"type\":\"branch_summary\",\"id\":\"bad\",\"parentId\":\"left\",\"fromId\":true,\"summary\":\"inert\"}",
    };
    for (bad) |row| {
        const candidate = try std.mem.concat(a, u8, &.{ prefix, roots, row, "\n" });
        defer a.free(candidate);
        try t.expectError(error.InvalidSession, migrate(a, candidate));
    }
    const ambiguous = "{\"type\":\"session\",\"id\":\"legacy-reference\",\"cwd\":\".\"}\n" ++
        "{\"type\":\"message\",\"message\":{\"role\":\"user\",\"content\":\"before\"}}\n" ++
        "{\"type\":\"context_edit\",\"targetId\":\"legacy-1\",\"replacement\":null}\n";
    try t.expectError(error.AmbiguousLegacyTree, migrate(a, ambiguous));

    const old_tree = "{\"type\":\"session\",\"version\":2,\"id\":\"old-tree\",\"cwd\":\".\"}\n" ++ roots ++ records;
    var upgraded = try migrate(a, old_tree);
    defer upgraded.deinit();
    try t.expectEqual(@as(u8, 2), upgraded.original_version);
    try t.expect(std.mem.indexOf(u8, upgraded.bytes, "123456789012345.000002100") != null);
    var again = try migrate(a, upgraded.bytes);
    defer again.deinit();
    try t.expectEqualStrings(upgraded.bytes, again.bytes);
}

test "migration refuses ambiguous trees, future schema and unrelated compaction targets" {
    const t = std.testing;
    const a = t.allocator;
    const legacy = "{\"type\":\"session\",\"id\":\"s\",\"cwd\":\".\"}\n";
    const v2 = "{\"type\":\"session\",\"version\":2,\"id\":\"s\",\"cwd\":\".\"}\n";
    const row = "{\"type\":\"custom\",\"id\":\"a\",\"parentId\":null}\n";
    try t.expectError(error.AmbiguousLegacyTree, migrate(a, legacy ++ row));
    try t.expectError(error.UnsupportedSessionVersion, migrate(a, "{\"type\":\"session\",\"version\":4,\"id\":\"s\",\"cwd\":\".\"}"));
    try t.expectError(error.InvalidSession, migrate(a, v2 ++ row ++ row));
    try t.expectError(error.InvalidSession, migrate(a, v2 ++ "{\"type\":\"custom\",\"id\":\"a\",\"parentId\":\"future\"}"));
    try t.expectError(error.InvalidSession, migrate(a, legacy ++ "{\"type\":\"compaction\",\"firstKeptEntryIndex\":0}"));
    try t.expectError(error.InvalidSession, migrate(a, v2 ++ row ++
        \\{"type":"custom","id":"b","parentId":null}
        \\{"type":"compaction","id":"c","parentId":"b","firstKeptEntryId":"a"}
    ));
}

test "migration validation counts exact copy bytes without materializing output" {
    const t = std.testing;
    const a = t.allocator;
    const legacy = "{\"type\":\"session\",\"id\":\"v1\",\"cwd\":\".\"}\n" ++
        "{\"type\":\"custom\",\"data\":{\"amount\":1.0700e-3,\"note\":\"a\\nb\"}}\n" ++
        "{\"type\":\"custom\"}\n" ++
        "{\"type\":\"custom\"}";
    const structured = "{\"type\":\"session\",\"version\":2,\"id\":\"v2\",\"cwd\":\".\"}\n" ++
        "{\"type\":\"custom\",\"id\":\"root\",\"parentId\":null,\"data\":{\"amount\":1.0700e-3,\"note\":\"a\\nb\"}}";
    const framed = "\r\n{\"type\":\"session\",\"version\":3,\"id\":\"v3\",\"cwd\":\".\"}\r\n" ++
        "{\"type\":\"custom\",\"id\":\"root\",\"parentId\":null}\r\n" ++
        "{\"type\":\"custom\",\"id\":\"left\",\"parentId\":\"root\"}\r\n" ++
        "{\"type\":\"custom\",\"id\":\"right\",\"parentId\":\"root\"}\r\n\r\n";
    const scenarios = [_]struct { input: []const u8, version: u8, entries: usize }{
        .{ .input = legacy, .version = 1, .entries = 3 },
        .{ .input = structured, .version = 2, .entries = 1 },
        .{ .input = framed, .version = 3, .entries = 3 },
    };
    for (scenarios) |scenario| {
        var owned = try migrate(a, scenario.input);
        defer owned.deinit();
        const report = try validate(a, scenario.input);
        try t.expectEqual(Validation{ .original_version = scenario.version, .entries = scenario.entries, .output_bytes = owned.bytes.len }, report);
        if (scenario.version == 3) {
            try t.expectEqualStrings(scenario.input, owned.bytes);
            try t.expect(scenario.input.ptr != owned.bytes.ptr);
        } else {
            try t.expect(std.mem.indexOf(u8, owned.bytes, "\"amount\":1.0700e-3,\"note\":\"a\\nb\"") != null);
            const cap = owned.bytes.len;
            // The cap-minus-one case must pass the input gate and fail on the
            // emitted row plus LF, not on oversized source bytes.
            try t.expect(scenario.input.len < cap);
            try t.expectEqual(report, try walkMigration(Validation, a, scenario.input, cap));
            var exactly = try walkMigration(Archive, a, scenario.input, cap);
            defer exactly.deinit();
            try t.expectEqualStrings(owned.bytes, exactly.bytes);
            try t.expectError(error.SessionTooLarge, walkMigration(Validation, a, scenario.input, cap - 1));
            try t.expectError(error.SessionTooLarge, walkMigration(Archive, a, scenario.input, cap - 1));
        }
    }

    const legacy_limit = (try validate(a, legacy)).output_bytes;
    const invalid_legacy = legacy ++ "\n{\"type\":\"context_edit\"}\n";
    try t.expect(invalid_legacy.len < legacy_limit);
    try t.expectError(error.SessionTooLarge, walkMigration(Validation, a, invalid_legacy, legacy_limit - 1));
    try t.expectError(error.SessionTooLarge, walkMigration(Archive, a, invalid_legacy, legacy_limit - 1));
    try t.expectError(error.AmbiguousLegacyTree, walkMigration(Validation, a, invalid_legacy, legacy_limit));
    try t.expectError(error.AmbiguousLegacyTree, walkMigration(Archive, a, invalid_legacy, legacy_limit));

    const bad_link = framed ++
        "{\"type\":\"context_edit\",\"id\":\"edit\",\"parentId\":\"left\",\"targetId\":\"right\",\"replacement\":null}\r\n";
    try t.expectError(error.InvalidSession, validate(a, bad_link));
    try t.expectError(error.InvalidSession, migrate(a, bad_link));

    var measured = std.testing.FailingAllocator.init(a, .{});
    const checked = try validate(measured.allocator(), framed);
    const stop_at = measured.alloc_index;
    try t.expect(stop_at > 0);
    try t.expectEqual(measured.allocated_bytes, measured.freed_bytes);

    // The same allocator boundary admits the count but refuses the extra
    // v3 transfer. No allocation ordinal is hard-coded.
    var count_only = std.testing.FailingAllocator.init(a, .{ .fail_index = stop_at });
    try t.expectEqual(checked, try validate(count_only.allocator(), framed));
    try t.expect(!count_only.has_induced_failure);
    var with_copy = std.testing.FailingAllocator.init(a, .{ .fail_index = stop_at });
    if (migrate(with_copy.allocator(), framed)) |unexpected| {
        var owned = unexpected;
        defer owned.deinit();
        return error.ExpectedCopyAllocationFailure;
    } else |err| try t.expect(err == error.OutOfMemory);
    try t.expect(with_copy.has_induced_failure);
    try t.expectEqual(with_copy.allocated_bytes, with_copy.freed_bytes);
}
