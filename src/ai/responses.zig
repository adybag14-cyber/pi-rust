//! Stateless OpenAI Responses transport. Reconstruct function calls from the
//! active branch; never depend on server-retained previous_response_id state.
const std = @import("std");
const ai = @import("root.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const opts: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const Part = struct {
    type: []const u8,
    text: ?[]const u8 = null,
    image_url: ?[]const u8 = null,
};

const Content = union(enum) {
    text: []const u8,
    parts: []const Part,

    pub fn jsonStringify(self: Content, out: *std.json.Stringify) !void {
        switch (self) {
            .text => |plain| try out.write(plain),
            .parts => |parts| try out.write(parts),
        }
    }

    fn fromMessage(arena: Allocator, msg: ai.ChatMessage) !Content {
        if (msg.images.len == 0) return .{ .text = msg.content };
        if (!eq(msg.role, "user")) return error.InvalidImageRole;
        var parts: std.ArrayList(Part) = .empty;
        if (msg.content.len > 0) try parts.append(arena, .{ .type = "input_text", .text = msg.content });
        for (msg.images) |img| try parts.append(arena, .{ .type = "input_image", .image_url = try img.url(arena) });
        return .{ .parts = parts.items };
    }
};

const Item = struct {
    type: []const u8,
    role: ?[]const u8 = null,
    content: ?Content = null,
    call_id: ?[]const u8 = null,
    output: ?[]const u8 = null,
    name: ?[]const u8 = null,
    arguments: ?[]const u8 = null,
};
const Function = struct {
    type: []const u8 = "function",
    name: []const u8,
    description: []const u8,
    parameters: Value,
    strict: bool = false,
};

pub fn buildRequestBody(gpa: Allocator, model: []const u8, messages: []const ai.ChatMessage, tools_json: []const u8) ![]u8 {
    return requestBody(gpa, model, messages, tools_json, false);
}
pub fn requestBody(gpa: Allocator, model: []const u8, messages: []const ai.ChatMessage, tools_json: []const u8, streaming: bool) ![]u8 {
    return requestBodyLimited(gpa, model, messages, tools_json, streaming, null);
}

pub fn requestBodyLimited(gpa: Allocator, model: []const u8, messages: []const ai.ChatMessage, tools_json: []const u8, streaming: bool, max_output: ?usize) ![]u8 {
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const arena = tmp.allocator();
    var instructions: std.ArrayList([]const u8) = .empty;
    var input: std.ArrayList(Item) = .empty;
    for (messages) |m| {
        if (eq(m.role, "system")) {
            try instructions.append(arena, m.content);
        } else if (eq(m.role, "tool")) {
            try input.append(arena, .{
                .type = "function_call_output",
                .call_id = m.tool_call_id orelse return error.MissingToolCall,
                .output = m.content,
            });
        } else {
            if (!eq(m.role, "user") and !eq(m.role, "assistant")) return error.InvalidMessageRole;
            if (m.content.len != 0 or m.tool_calls_json == null) try input.append(arena, .{
                .type = "message",
                .role = m.role,
                .content = try Content.fromMessage(arena, m),
            });
            if (m.tool_calls_json) |json| {
                if (!eq(m.role, "assistant")) return error.InvalidToolRole;
                for (try ai.wire.uses(arena, json)) |call| {
                    try input.append(arena, .{
                        .type = "function_call",
                        .call_id = call.id,
                        .name = call.function.name,
                        .arguments = call.function.arguments,
                    });
                }
            }
        }
    }
    var tools: std.ArrayList(Function) = .empty;
    for (try ai.wire.specs(arena, tools_json)) |spec| {
        try tools.append(arena, .{ .name = spec.function.name, .description = spec.function.description, .parameters = spec.function.parameters });
    }
    return std.json.Stringify.valueAlloc(gpa, .{
        .model = model,
        .store = false,
        .stream = streaming,
        .max_output_tokens = max_output,
        .instructions = if (instructions.items.len == 0) null else try std.mem.join(arena, "\n\n", instructions.items),
        .input = input.items,
        .tools = if (tools.items.len == 0) null else tools.items,
    }, opts);
}

fn text(obj: Value, key: []const u8) ![]const u8 {
    if (obj != .object) return error.InvalidResponse;
    const v = obj.object.get(key) orelse return error.InvalidResponse;
    return if (v == .string) v.string else error.InvalidResponse;
}

pub fn parseResponse(gpa: Allocator, json: []const u8) !ai.ModelResponse {
    try ai.wire.checkJson(gpa, json);
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const arena = tmp.allocator();
    const root = try std.json.parseFromSliceLeaky(Value, arena, json, .{});
    try ai.wire.checkEnvelope(root);
    try ai.wire.checkFinish(.responses, root.object.get("status"), 0);
    const items = root.object.get("output") orelse return error.InvalidResponse;
    if (items != .array) return error.InvalidResponse;
    var out = ai.wire.Completion{ .gpa = gpa };
    defer out.deinit();
    var refused = false;
    for (items.array.items) |item| {
        const typ = try text(item, "type");
        if (eq(typ, "message")) {
            if (item.object.get("status")) |v| {
                if (v != .string) return error.InvalidResponse;
                if (eq(v.string, "incomplete")) return error.OutputTruncated;
                if (!eq(v.string, "completed")) return error.ProviderStopped;
            }
            if (item.object.get("role")) |v| if (v != .string or !eq(v.string, "assistant")) return error.InvalidResponse;
            const parts = item.object.get("content") orelse return error.InvalidResponse;
            if (parts != .array) return error.InvalidResponse;
            for (parts.array.items) |part| {
                const kind = try text(part, "type");
                if (eq(kind, "output_text")) try out.addText(try text(part, "text"));
                if (eq(kind, "refusal")) {
                    refused = true;
                    try out.addText(try text(part, "refusal"));
                }
            }
        } else if (eq(typ, "function_call")) {
            if (item.object.get("status")) |v| if (v != .string or !eq(v.string, "completed")) return error.InvalidToolCall;
            try out.addCall(try text(item, "call_id"), try text(item, "name"), try ai.wire.arguments(arena, try text(item, "arguments")));
        }
    }
    if (out.calls.items.len > 0) {
        if (refused) return error.ProviderStopped;
        if (!root.object.contains("status")) return error.MissingToolCompletion;
    }
    return out.finish(ai.Usage.parse(root.object.get("usage"), .openai));
}

test "Responses reconstructs calls and results without server-side history" {
    const gpa = std.testing.allocator;
    const messages = [_]ai.ChatMessage{
        .{ .role = "system", .content = "be helpful" },
        .{ .role = "user", .content = "hello" },
        .{ .role = "assistant", .content = "", .tool_calls_json =
        \\[{"id":"abc","function":{"name":"ls","arguments":"{}"}}]
        },
        .{ .role = "tool", .tool_call_id = "abc", .content = "listing" },
    };
    const body = try buildRequestBody(gpa, "test-model", &messages, "[]");
    defer gpa.free(body);
    const parsed = try std.json.parseFromSlice(Value, gpa, body, .{});
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.object.get("store").?.bool);
    const input = parsed.value.object.get("input").?.array.items;
    try std.testing.expectEqualStrings("function_call", try text(input[1], "type"));
    try std.testing.expectEqualStrings("abc", try text(input[2], "call_id"));
    try std.testing.expectEqualStrings("listing", try text(input[2], "output"));
    try std.testing.expect(!parsed.value.object.contains("tools"));
}

test "Responses final texts, usage, tool IDs and incomplete results" {
    const gpa = std.testing.allocator;
    var result = try parseResponse(gpa,
        \\{"status":"completed","output":[{"type":"reasoning"},{"type":"message","content":[{"type":"output_text","text":"one"}]},{"type":"function_call","call_id":"a","name":"read","arguments":"{}"}],"usage":{"input_tokens":15,"output_tokens":9}}
    );
    defer result.deinit(gpa);
    try std.testing.expectEqualStrings("one", result.content);
    try std.testing.expectEqualStrings("a", result.tool_calls[0].id);
    try std.testing.expectEqual(@as(u64, 24), result.usage.?.totalTokens);
    try std.testing.expectError(error.OutputTruncated, parseResponse(gpa,
        \\{"status":"incomplete","output":[{"type":"function_call","call_id":"b","name":"write","arguments":"{}"}]}
    ));
}
