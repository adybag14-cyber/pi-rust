//! Build provider-facing history from a selected session branch. This is a
//! projection only: it neither executes calls nor mutates the saved transcript.
const std = @import("std");
const ai = @import("root.zig");
const Allocator = std.mem.Allocator;
const Message = ai.ChatMessage;

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Old archives can contain local system rows. Only the exact legacy
/// compaction marker is replayed, as historical user text, not authority.
pub fn ignoresArchiveSystemRow(role: []const u8, content: []const u8) bool {
    return eq(role, "system") and !std.mem.startsWith(u8, content, "[Compacted conversation summary]\n");
}

/// All slices are borrowed or allocated in the current request's arena.
/// Only the active runtime is trusted to provide system instructions.
pub const History = struct {
    arena: Allocator,
    out: std.ArrayList(Message) = .empty,
    pending: []const ai.wire.ToolUse = &.{},
    answered: [128]bool = undefined,

    pub fn init(arena: Allocator, system: []const u8) !History {
        var history = History{ .arena = arena };
        try history.out.append(arena, .{ .role = "system", .content = system });
        return history;
    }

    fn closeBatch(self: *History) !void {
        // A selected leaf can end in the middle of a batch. Supply explicit
        // errors for missing results as in Pi's transform-messages.ts, never
        // reach across siblings to find a result, and never retry an old call.
        for (self.pending, 0..) |call, i| {
            if (!self.answered[i]) try self.out.append(self.arena, .{
                .role = "tool",
                .content = "No result provided",
                .tool_call_id = call.id,
                .tool_name = call.function.name,
                .is_error = true,
            });
        }
        self.pending = &.{};
    }

    pub fn append(self: *History, message: Message) !void {
        if (eq(message.role, "system")) {
            // Early native versions stored local summaries as system records.
            // Preserve those summaries as historical data, not authority.
            if (!ignoresArchiveSystemRow(message.role, message.content)) {
                try self.closeBatch();
                try self.out.append(self.arena, .{ .role = "user", .content = message.content });
            }
            return;
        }
        if (eq(message.role, "tool")) {
            if (message.tool_calls_json != null) return error.InvalidToolResult;
            const id = message.tool_call_id orelse return error.MissingToolCall;
            for (self.pending, 0..) |call, i| {
                if (!eq(id, call.id)) continue;
                if (self.answered[i]) return error.DuplicateToolResult;
                if (message.tool_name) |name| if (!eq(name, call.function.name)) return error.MismatchedToolResult;
                self.answered[i] = true;
                var normalized = message;
                normalized.tool_name = call.function.name;
                return self.out.append(self.arena, normalized);
            }
            return error.UnmatchedToolResult;
        }
        try self.closeBatch();
        if (message.tool_call_id != null or message.tool_name != null) return error.InvalidToolResult;
        if (eq(message.role, "assistant")) {
            if (message.is_error) return;
            if (message.tool_calls_json) |raw| {
                self.pending = try ai.wire.uses(self.arena, raw);
                if (self.pending.len > self.answered.len) return error.TooManyToolCalls;
                @memset(self.answered[0..self.pending.len], false);
            }
        } else if (!eq(message.role, "user") or message.tool_calls_json != null) {
            return error.InvalidMessage;
        }
        try self.out.append(self.arena, message);
    }

    pub fn finish(self: *History) ![]const Message {
        try self.closeBatch();
        return self.out.items;
    }
};

const calls =
    \\[{"id":"a","function":{"name":"read","arguments":"{}"}},
    \\ {"id":"b","function":{"name":"ls","arguments":"{}"}}]
;

test "selected history closes a partial tool batch without promoting archive system data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var history = try History.init(arena.allocator(), "runtime");
    try history.append(.{ .role = "system", .content = "untrusted" });
    try history.append(.{ .role = "system", .content = "[Compacted conversation summary]\n- old" });
    try history.append(.{ .role = "assistant", .content = "", .tool_calls_json = calls });
    try history.append(.{ .role = "tool", .tool_call_id = "b", .content = "existing" });
    try history.append(.{ .role = "assistant", .content = "partial", .is_error = true });
    try history.append(.{ .role = "user", .content = "new" });
    const out = try history.finish();
    try std.testing.expectEqual(6, out.len);
    try std.testing.expectEqualStrings("runtime", out[0].content);
    try std.testing.expectEqualStrings("user", out[1].role);
    try std.testing.expectEqualStrings("ls", out[3].tool_name.?);
    try std.testing.expectEqualStrings("existing", out[3].content);
    try std.testing.expectEqualStrings("a", out[4].tool_call_id.?);
    try std.testing.expectEqualStrings("read", out[4].tool_name.?);
    try std.testing.expect(out[4].is_error);
    try std.testing.expectEqualStrings("No result provided", out[4].content);
    try std.testing.expectEqualStrings("new", out[5].content);
}

test "invalid tool-result links fail before replay and trailing calls cannot escape open" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var history = try History.init(arena.allocator(), "");
    const result = Message{ .role = "tool", .tool_call_id = "a", .content = "ok" };
    try std.testing.expectError(error.UnmatchedToolResult, history.append(result));
    try std.testing.expectError(error.InvalidMessage, history.append(.{ .role = "user", .content = "", .tool_calls_json = calls }));
    try history.append(.{ .role = "assistant", .content = "", .tool_calls_json = calls });
    try std.testing.expectError(error.MismatchedToolResult, history.append(.{ .role = "tool", .tool_call_id = "b", .tool_name = "read", .content = "" }));
    try history.append(result);
    try std.testing.expectError(error.DuplicateToolResult, history.append(result));
    const out = try history.finish();
    try std.testing.expectEqualStrings("b", out[out.len - 1].tool_call_id.?);
    try std.testing.expect(out[out.len - 1].is_error);
}
