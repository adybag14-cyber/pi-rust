//! Validated interchange between the agent's tool-call shape and provider APIs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ai = @import("root.zig");

pub const ToolSpec = struct {
    function: struct { name: []const u8, description: []const u8 = "", parameters: Value },
};

pub const ToolUse = struct {
    id: []const u8,
    type: []const u8 = "function",
    function: struct { name: []const u8, arguments: []const u8 },
};

/// Bound JSON nesting before materialising arbitrary provider values in a
/// second envelope. This leaves room in the standard Stringify stack for RPC.
pub fn checkJson(gpa: Allocator, input: []const u8) !void {
    var scanner = std.json.Scanner.initCompleteInput(gpa, input);
    defer scanner.deinit();
    while (try scanner.next() != .end_of_document) {
        if (scanner.stackHeight() > 96) return error.JsonTooDeep;
    }
}

pub fn specs(arena: Allocator, raw: []const u8) ![]const ToolSpec {
    try checkJson(arena, raw);
    const result = try std.json.parseFromSliceLeaky([]const ToolSpec, arena, raw, .{ .ignore_unknown_fields = true });
    for (result) |tool| {
        if (tool.function.name.len == 0 or tool.function.parameters != .object) return error.InvalidToolSchema;
    }
    return result;
}

pub fn uses(arena: Allocator, raw: []const u8) ![]const ToolUse {
    try checkJson(arena, raw);
    const items = try std.json.parseFromSliceLeaky([]const ToolUse, arena, raw, .{ .ignore_unknown_fields = true });
    if (items.len == 0) return error.EmptyToolCallSet;
    var ids: std.StringHashMapUnmanaged(void) = .empty;
    for (items) |call| {
        if (call.id.len == 0 or call.function.name.len == 0 or !std.mem.eql(u8, call.type, "function")) return error.InvalidToolCall;
        if ((try ids.getOrPut(arena, call.id)).found_existing) return error.DuplicateToolCall;
        _ = try arguments(arena, call.function.arguments);
    }
    return items;
}

pub fn arguments(arena: Allocator, input: []const u8) !Value {
    try checkJson(arena, input);
    const args = try std.json.parseFromSliceLeaky(Value, arena, input, .{});
    if (args != .object) return error.InvalidToolArguments;
    return args;
}

/// Never pass a partially parsed list of calls into tool execution.
pub const Completion = struct {
    gpa: Allocator,
    text: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(ai.ToolCall) = .empty,

    pub fn deinit(self: *Completion) void {
        self.text.deinit(self.gpa);
        for (self.calls.items) |*call| call.deinit(self.gpa);
        self.calls.deinit(self.gpa);
    }

    pub fn addText(self: *Completion, part: []const u8) !void {
        if (part.len == 0) return;
        if (self.text.items.len > 0) try self.text.append(self.gpa, '\n');
        try self.text.appendSlice(self.gpa, part);
    }

    pub fn addCall(self: *Completion, id: []const u8, name: []const u8, args: Value) !void {
        if (id.len == 0 or name.len == 0 or args != .object) return error.InvalidToolCall;
        if (self.calls.items.len >= 128) return error.TooManyToolCalls;
        for (self.calls.items) |other| {
            if (std.mem.eql(u8, other.id, id)) return error.DuplicateToolCall;
        }
        const json = try std.json.Stringify.valueAlloc(self.gpa, args, .{});
        defer self.gpa.free(json);
        try self.calls.ensureUnusedCapacity(self.gpa, 1);
        self.calls.appendAssumeCapacity(try ai.ToolCall.init(self.gpa, id, name, json));
    }

    pub fn finish(self: *Completion, usage: ?ai.Usage) !ai.ModelResponse {
        if (self.text.items.len == 0 and self.calls.items.len == 0) return error.EmptyResponse;
        const text = try self.text.toOwnedSlice(self.gpa);
        errdefer self.gpa.free(text);
        return .{ .content = text, .tool_calls = try self.calls.toOwnedSlice(self.gpa), .usage = usage };
    }
};

test "tool arguments must be JSON objects; surrounding whitespace is harmless" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try std.testing.expectError(error.InvalidToolArguments, arguments(arena, "[]"));
    try std.testing.expectError(error.JsonTooDeep, checkJson(arena, "[" ** 100 ++ "]" ** 100));
    try std.testing.expectEqual(@as(i64, 3), (try arguments(arena, " {\"value\":3}\r\n")).object.get("value").?.integer);
}
