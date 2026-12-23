//! Gemini generateContent, including structured function calls and results.
const std = @import("std");
const Io = std.Io;
const ai = @import("root.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const impl = @import("google_private.zig");

pub const GoogleClient = struct {
    gpa: Allocator,
    io: Io,
    api_key: []const u8,
    base_url: []const u8,
    model: []const u8,
    max_output_tokens: ?usize = null,
    input_limits: ai.transport.InputLimits = .{},
    http_idle_timeout_ms: ?usize = null,

    pub fn client(self: *GoogleClient) ai.ModelClient {
        return .{ .ptr = self, .streamFn = streamImpl, .completeFn = completeImpl };
    }

    fn completeImpl(ptr: *anyopaque, gpa: Allocator, messages: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
        const self: *GoogleClient = @ptrCast(@alignCast(ptr));
        return self.request(gpa, messages, tools_json, null);
    }
    fn streamImpl(ptr: *anyopaque, gpa: std.mem.Allocator, messages: []const ai.ChatMessage, tools_json: []const u8, sink: ai.sse.Sink) anyerror!ai.ModelResponse {
        const self: *GoogleClient = @ptrCast(@alignCast(ptr));
        return self.request(gpa, messages, tools_json, sink);
    }

    fn request(self: *GoogleClient, gpa: Allocator, messages: []const ai.ChatMessage, tools_json: []const u8, sink: ?ai.sse.Sink) !ai.ModelResponse {
        return impl.request(self, gpa, messages, tools_json, sink, null);
    }
};

pub fn buildRequestBody(gpa: Allocator, model: []const u8, messages: []const ai.ChatMessage, tools_json: []const u8) ![]u8 {
    return impl.requestBody(gpa, model, messages, tools_json, null);
}

pub fn parseGoogleResponse(gpa: Allocator, response_json: []const u8) !ai.ModelResponse {
    return parseForModel(gpa, response_json, "", 0);
}

fn parseForModel(gpa: Allocator, response_json: []const u8, model: []const u8, turn: usize) !ai.ModelResponse {
    return impl.parseForModel(gpa, response_json, model, turn, null);
}

test "Google signed calls, usage and parallel error results" {
    const gpa = std.testing.allocator;
    const raw =
        \\{"candidates":[{"finishReason":"STOP","content":{"parts":[{"thought":true,"text":"private"},{"text":"checking"},{"functionCall":{"name":"read","args":{"path":"a.txt"}},"thoughtSignature":"test_signature"},{"functionCall":{"name":"ls","id":"c2","args":{}}}]}}],"usageMetadata":{"promptTokenCount":10,"cachedContentTokenCount":2,"candidatesTokenCount":4,"thoughtsTokenCount":3}}
    ;
    var resp = try parseForModel(gpa, raw, "gemini-3-sample", 2);
    defer resp.deinit(gpa);
    try std.testing.expectEqualStrings("checking", resp.content);
    try std.testing.expectEqual(@as(u64, 17), resp.usage.?.totalTokens);
    try std.testing.expectEqualStrings("google-2-0", resp.tool_calls[0].id);
    try std.testing.expectEqualStrings("c2", resp.tool_calls[1].id);
    const calls =
        \\[{"id":"google-2-0","function":{"name":"read","arguments":"{\"path\":\"a.txt\"}"}},{"id":"c2","function":{"name":"ls","arguments":"{}"}}]
    ;
    const messages = [_]ai.ChatMessage{
        .{ .role = "system", .content = "instructions" },
        .{ .role = "user", .content = "question" },
        .{ .role = "assistant", .content = resp.content, .tool_calls_json = calls, .continuation = resp.continuation },
        .{ .role = "tool", .content = "answer", .tool_call_id = "google-2-0" },
        .{ .role = "tool", .content = "denied", .tool_call_id = "c2", .is_error = true },
    };
    const body = try buildRequestBody(gpa, "gemini-3-sample", &messages, "[]");
    defer gpa.free(body);
    const parsed = try std.json.parseFromSlice(Value, gpa, body, .{});
    defer parsed.deinit();
    const contents = parsed.value.object.get("contents").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), contents.len);
    try std.testing.expectEqual(@as(usize, 2), contents[2].object.get("parts").?.array.items.len);
    try std.testing.expect(std.mem.indexOf(u8, body, "test_signature") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"error\":\"denied\"") != null);
    const other = try buildRequestBody(gpa, "other-model", &messages, "[]");
    defer gpa.free(other);
    try std.testing.expect(std.mem.indexOf(u8, other, "test_signature") == null);
}

test "parseGoogleResponse extracts text" {
    const gpa = std.testing.allocator;
    const sample =
        \\{"candidates":[{"content":{"parts":[{"text":"hello gemini"}]}}]}
    ;
    var resp = try parseGoogleResponse(gpa, sample);
    defer resp.deinit(gpa);
    try std.testing.expectEqualStrings("hello gemini", resp.content);
    try std.testing.expectEqual(@as(usize, 0), resp.tool_calls.len);
}
