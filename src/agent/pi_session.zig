//! Read-only projection of Pi v3 JSONL into a native Zig session.
//! The source may contain extension state, private reasoning, and alternate
//! branches. Import only the active, edited conversation, never the host state.
const std = @import("std");
const Session = @import("session.zig").Session;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

fn field(obj: Value, key: []const u8) !Value {
    if (obj != .object) return error.InvalidSession;
    return obj.object.get(key) orelse error.InvalidSession;
}

fn string(obj: Value, key: []const u8) ![]const u8 {
    const val = try field(obj, key);
    return if (val == .string) val.string else error.InvalidSession;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const Row = struct {
    data: Value,
    id: []const u8,
    kind: []const u8,
    parent: ?usize,
};

/// Staging allocations live only during import. Every saved field is copied.
pub fn project(gpa: Allocator, raw: []const u8) !Session {
    var temp = std.heap.ArenaAllocator.init(gpa);
    defer temp.deinit();
    const arena = temp.allocator();
    var rows: std.ArrayList(Row) = .empty;
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    var header: ?Value = null;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        try @import("../ai/wire.zig").checkJson(arena, line);
        const data = try std.json.parseFromSliceLeaky(Value, arena, line, .{});
        const id = try string(data, "id");
        if (id.len == 0) return error.InvalidSession;
        const kind = try string(data, "type");
        if (header == null) {
            if (!eq(kind, "session")) return error.InvalidSession;
            const version = try field(data, "version");
            if (version != .integer or version.integer != 3) return error.UnsupportedSessionVersion;
            header = data;
            continue;
        }
        if (index.contains(id)) return error.InvalidSession;
        const parent = switch (try field(data, "parentId")) {
            .null => null,
            .string => |p| index.get(p) orelse return error.InvalidSession,
            else => return error.InvalidSession,
        };
        try index.put(arena, id, rows.items.len);
        try rows.append(arena, .{ .data = data, .id = id, .kind = kind, .parent = parent });
    }
    const h = header orelse return error.InvalidSession;
    var session = try Session.init(gpa, try string(h, "id"), try string(h, "cwd"));
    errdefer session.deinit();
    session.foreign_source = true;

    var branch: std.ArrayList(Row) = .empty;
    var current: ?usize = if (rows.items.len == 0) null else rows.items.len - 1;
    while (current) |i| {
        try branch.append(arena, rows.items[i]);
        current = rows.items[i].parent;
    }
    std.mem.reverse(Row, branch.items);
    var last_compaction: ?usize = null;
    for (branch.items, 0..) |row, i| {
        if (eq(row.kind, "session_info")) {
            const name = row.data.object.get("name") orelse Value.null;
            try session.setName(switch (name) {
                .null => "",
                .string => name.string,
                else => return error.InvalidSession,
            });
        }
        if (eq(row.kind, "compaction")) last_compaction = i;
    }
    var start: usize = 0;
    if (last_compaction) |i| {
        const compaction = branch.items[i].data;
        const first = try string(compaction, "firstKeptEntryId");
        start = i;
        for (branch.items[0..i], 0..) |row, pos| {
            if (eq(row.id, first)) {
                start = pos;
                break;
            }
        }
        try addSummary(&session, arena, "Compaction", try string(compaction, "summary"));
    }
    // Only edits in the retained context apply; latest edit for a target wins.
    var edits: std.StringHashMapUnmanaged(Value) = .empty;
    for (branch.items[start..]) |row| {
        if (eq(row.kind, "context_edit")) {
            try edits.put(arena, try string(row.data, "targetId"), try field(row.data, "replacement"));
        }
    }
    for (branch.items[start..]) |row| {
        if (eq(row.kind, "branch_summary")) {
            try addSummary(&session, arena, "Branch", try string(row.data, "summary"));
            continue;
        }
        const custom = eq(row.kind, "custom_message");
        if (!custom and !eq(row.kind, "message")) {
            // Metadata is never executed or promoted to provider instructions.
            const skip = [_][]const u8{ "model_change", "session_info", "thinking_level_change", "custom", "usage", "label", "context_edit", "compaction" };
            for (skip) |kind| {
                if (eq(row.kind, kind)) break;
            } else return error.UnsupportedSessionEntry;
            continue;
        }
        const message = if (custom) row.data else try field(row.data, "message");
        const role = if (custom) "custom" else try string(message, "role");
        // A prior model's system authority/tool permissions must not be inherited.
        if (eq(role, "system")) continue;
        if (eq(role, "bashExecution")) {
            if (message.object.get("excludeFromContext")) |v| {
                if (v != .bool) return error.InvalidSession;
                if (v.bool) continue;
            }
            try addSummary(&session, arena, "Past shell output", try string(message, "output"));
            continue;
        }
        const content = if (edits.get(row.id)) |replacement| blk: {
            if (replacement == .null) continue;
            break :blk try field(replacement, "content");
        } else try field(message, "content");
        try addMessage(&session, arena, role, message, content);
    }
    session.dirty = false;
    return session;
}

fn addSummary(s: *Session, arena: Allocator, label: []const u8, text: []const u8) !void {
    const summary = try std.fmt.allocPrint(arena, "[{s} summary]\n{s}", .{ label, text });
    _ = try s.appendMessage(s.lastEntryId(), "user", summary, null, null);
}

fn addMessage(s: *Session, arena: Allocator, role: []const u8, msg: Value, content: Value) !void {
    const assistant = eq(role, "assistant");
    const tool = eq(role, "toolResult");
    if (!assistant and !tool and !eq(role, "user") and !eq(role, "custom")) return error.UnsupportedMessage;
    var text: std.Io.Writer.Allocating = .init(arena);
    var calls: std.Io.Writer.Allocating = .init(arena);
    if (content == .string) {
        try text.writer.writeAll(content.string);
    } else if (content == .array) {
        for (content.array.items) |block| {
            const kind = try string(block, "type");
            if (eq(kind, "text")) {
                try text.writer.writeAll(try string(block, "text"));
            } else if (eq(kind, "image")) {
                try text.writer.writeAll("[image omitted]");
            } else if (eq(kind, "toolCall") and assistant) {
                const args = try field(block, "arguments");
                if (args != .object) return error.InvalidSession;
                try calls.writer.writeByte(if (calls.written().len == 0) '[' else ',');
                try std.json.Stringify.value(.{
                    .id = try string(block, "id"),
                    .type = "function",
                    .function = .{
                        .name = try string(block, "name"),
                        .arguments = try std.json.Stringify.valueAlloc(arena, args, .{}),
                    },
                }, .{}, &calls.writer);
            } else if (!eq(kind, "thinking") and !eq(kind, "redacted_thinking")) {
                return error.UnsupportedContentBlock;
            }
        }
    } else return error.InvalidSession;
    if (calls.written().len > 0) try calls.writer.writeByte(']');
    const usage_known = msg.object.get("piZigUsageKnown") orelse Value{ .bool = true };
    const time_known = msg.object.get("piZigTimestampKnown") orelse Value{ .bool = true };
    if (time_known != .bool) return error.InvalidSession;
    const cost_known = msg.object.get("piZigCostKnown") orelse Value{ .bool = true };
    if (usage_known != .bool or cost_known != .bool) return error.InvalidSession;
    var usage = if (usage_known.bool) @import("../ai/usage.zig").Usage.parse(msg.object.get("usage"), .pi) else null;
    if (!cost_known.bool) if (usage) |*u| {
        u.cost = null;
    };
    const normalized_role = if (tool) "tool" else if (assistant) "assistant" else "user";
    _ = try s.append(.{
        .id = "",
        .parent_id = s.lastEntryId(),
        .role = normalized_role,
        .content = text.written(),
        .tool_call_id = if (tool) try string(msg, "toolCallId") else null,
        .tool_calls_json = if (calls.written().len > 0) calls.written() else null,
        .tool_name = if (tool and msg.object.contains("toolName")) try string(msg, "toolName") else null,
        .is_error = if (msg.object.get("isError")) |v| v == .bool and v.bool else false,
        .usage = usage,
        .api = if (assistant and msg.object.contains("api")) try string(msg, "api") else null,
        .provider = if (assistant and msg.object.contains("provider")) try string(msg, "provider") else null,
        .model = if (assistant and msg.object.contains("model")) try string(msg, "model") else null,
        .timestamp_ms = if (!time_known.bool) null else if (msg.object.get("timestamp")) |v| if (v == .integer) v.integer else null else null,
    });
}

test "project the latest edited v3 branch without extension data or private blocks" {
    const gpa = std.testing.allocator;
    const data =
        \\{"type":"session","version":3,"id":"archive","cwd":"here"}
        \\{"type":"message","id":"a","parentId":null,"message":{"role":"user","content":"before"}}
        \\{"type":"message","id":"b","parentId":"a","message":{"role":"assistant","content":"sibling"}}
        \\{"type":"message","id":"c","parentId":"a","message":{"role":"user","content":"original"}}
        \\{"type":"compaction","id":"d","parentId":"c","firstKeptEntryId":"c","summary":"historical"}
        \\{"type":"message","id":"e","parentId":"d","message":{"role":"assistant","content":[{"type":"thinking","thinking":"hidden"},{"type":"toolCall","id":"t","name":"read","arguments":{"path":"file.txt"}}]}}
        \\{"type":"message","id":"f","parentId":"e","message":{"role":"toolResult","toolCallId":"t","content":[{"type":"text","text":"tool text"}]}}
        \\{"type":"context_edit","id":"g","parentId":"f","targetId":"c","replacement":{"content":"revised"}}
        \\{"type":"custom","id":"h","parentId":"g","data":"internal"}
        \\{"type":"session_info","id":"i","parentId":"h","name":"Sample"}
    ;
    var sess = try project(gpa, data);
    defer sess.deinit();
    try std.testing.expect(sess.foreign_source);
    try std.testing.expectEqualStrings("Sample", sess.name);
    try std.testing.expectEqual(@as(usize, 4), sess.entries.items.len);
    try std.testing.expectEqualStrings("revised", sess.entries.items[1].content);
    try std.testing.expectEqualStrings("tool text", sess.entries.items[3].content);
    try std.testing.expectEqualStrings("t", sess.entries.items[3].tool_call_id.?);
    const native = try sess.toJsonl(gpa);
    defer gpa.free(native);
    for ([_][]const u8{ "hidden", "original", "before", "sibling", "internal" }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, native, needle) == null);
    }
    try std.testing.expect(std.mem.indexOf(u8, native, "file.txt") != null);
}
