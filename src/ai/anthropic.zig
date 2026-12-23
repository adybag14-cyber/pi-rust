//! Anthropic Messages API + tools.
const std = @import("std");
const Io = std.Io;
const ai = @import("root.zig");
const impl = @import("anthropic_private.zig");

pub const AnthropicClient = struct {
    gpa: std.mem.Allocator,
    io: Io,
    api_key: []const u8,
    base_url: []const u8,
    model: []const u8,
    max_output_tokens: ?usize = null,
    input_limits: ai.transport.InputLimits = .{},
    http_idle_timeout_ms: ?usize = null,

    pub fn client(self: *AnthropicClient) ai.ModelClient {
        return .{
            .ptr = self,
            .streamFn = streamImpl,
            .completeFn = completeImpl,
        };
    }

    fn completeImpl(ptr: *anyopaque, gpa: std.mem.Allocator, messages: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
        const self: *AnthropicClient = @ptrCast(@alignCast(ptr));
        return self.request(gpa, messages, tools_json, null);
    }
    fn streamImpl(ptr: *anyopaque, gpa: std.mem.Allocator, messages: []const ai.ChatMessage, tools_json: []const u8, sink: ai.sse.Sink) anyerror!ai.ModelResponse {
        const self: *AnthropicClient = @ptrCast(@alignCast(ptr));
        return self.request(gpa, messages, tools_json, sink);
    }

    fn request(self: *AnthropicClient, gpa: std.mem.Allocator, messages: []const ai.ChatMessage, tools_json: []const u8, sink: ?ai.sse.Sink) !ai.ModelResponse {
        return impl.request(self, gpa, messages, tools_json, sink, null);
    }
};

pub fn convertToolsToAnthropic(gpa: std.mem.Allocator, tools_json: []const u8) ![]u8 {
    return impl.convertToolsToAnthropic(gpa, tools_json);
}

pub fn parseAnthropicResponse(gpa: std.mem.Allocator, response_json: []const u8) !ai.ModelResponse {
    return impl.parseResponse(gpa, response_json, null);
}

/// Build Anthropic /v1/messages JSON body (caller frees).
pub fn buildRequestBody(
    gpa: std.mem.Allocator,
    model: []const u8,
    messages: []const ai.ChatMessage,
    tools_json: []const u8,
) ![]u8 {
    return impl.requestBody(gpa, model, messages, tools_json, false, null);
}

test "convertToolsToAnthropic maps OpenAI function schema" {
    const gpa = std.testing.allocator;
    const openai_tools =
        \\[{"type":"function","function":{"name":"read","description":"Read a file","parameters":{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}}}]
    ;
    const out = try convertToolsToAnthropic(gpa, openai_tools);
    defer gpa.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"name\":\"read\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"input_schema\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"type\":\"function\"") == null);
}

test "buildRequestBody includes model tools and tool_use shape" {
    const gpa = std.testing.allocator;
    const msgs = [_]ai.ChatMessage{
        .{ .role = "system", .content = "sys" },
        .{ .role = "user", .content = "hi" },
        .{
            .role = "assistant",
            .content = "calling",
            .tool_calls_json =
            \\[{"id":"c1","type":"function","function":{"name":"read","arguments":"{\"path\":\"a.txt\"}"}}]
            ,
        },
    };
    const tools =
        \\[{"type":"function","function":{"name":"read","description":"r","parameters":{"type":"object"}}}]
    ;
    const body = try buildRequestBody(gpa, "claude-test", &msgs, tools);
    defer gpa.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"claude-test\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"system\":\"sys\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"type\":\"tool_use\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"input_schema\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"name\":\"read\"") != null);
}

test "mutating client.model changes subsequent buildRequestBody" {
    const gpa = std.testing.allocator;
    var client = AnthropicClient{
        .gpa = gpa,
        .io = std.testing.io,
        .api_key = "k",
        .base_url = "https://api.anthropic.com",
        .model = "old-claude",
    };
    const msgs = [_]ai.ChatMessage{.{ .role = "user", .content = "x" }};
    const b1 = try buildRequestBody(gpa, client.model, &msgs, "[]");
    defer gpa.free(b1);
    try std.testing.expect(std.mem.indexOf(u8, b1, "old-claude") != null);

    client.model = "new-claude";
    const b2 = try buildRequestBody(gpa, client.model, &msgs, "[]");
    defer gpa.free(b2);
    try std.testing.expect(std.mem.indexOf(u8, b2, "new-claude") != null);
    try std.testing.expect(std.mem.indexOf(u8, b2, "old-claude") == null);
}

test "parseAnthropicResponse extracts text and tool_use" {
    const gpa = std.testing.allocator;
    const sample =
        \\{"stop_reason":"tool_use","content":[{"type":"text","text":"Working"},{"type":"tool_use","id":"tu1","name":"read","input":{"path":"a.txt"}}]}
    ;
    var resp = try parseAnthropicResponse(gpa, sample);
    defer resp.deinit(gpa);
    try std.testing.expectEqualStrings("Working", resp.content);
    try std.testing.expectEqual(@as(usize, 1), resp.tool_calls.len);
    try std.testing.expectEqualStrings("read", resp.tool_calls[0].name);
    try std.testing.expect(std.mem.indexOf(u8, resp.tool_calls[0].arguments, "a.txt") != null);
}
