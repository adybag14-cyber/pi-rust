//! Anthropic Messages API + tools.
const std = @import("std");
const Io = std.Io;
const ai = @import("root.zig");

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
        const payload = try requestBody(gpa, self.model, messages, tools_json, sink != null, self.max_output_tokens);
        defer gpa.free(payload);
        try self.input_limits.check(payload.len, messages);

        const url = try ai.transport.endpoint(gpa, self.base_url, "v1/messages");
        defer gpa.free(url);
        const headers = [_]std.http.Header{
            .{ .name = "x-api-key", .value = self.api_key },
            .{ .name = "anthropic-version", .value = "2023-06-01" },
        };
        if (sink) |dst| return ai.transport.postStreamWithIdleTimeout(gpa, self.io, url, payload, &headers, .{ .protocol = .anthropic, .sink = dst }, self.http_idle_timeout_ms);
        const result = try ai.transport.postWithIdleTimeout(gpa, self.io, url, payload, &headers, self.http_idle_timeout_ms);
        defer gpa.free(result);
        return parseAnthropicResponse(gpa, result);
    }
};

pub fn convertToolsToAnthropic(gpa: std.mem.Allocator, tools_json: []const u8) ![]u8 {
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const specs = try ai.wire.specs(tmp.allocator(), tools_json);
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try out.writer.writeByte('[');
    for (specs, 0..) |item, i| {
        if (i > 0) try out.writer.writeByte(',');
        try std.json.Stringify.value(.{
            .name = item.function.name,
            .description = item.function.description,
            .input_schema = item.function.parameters,
        }, .{}, &out.writer);
    }
    try out.writer.writeByte(']');
    return out.toOwnedSlice();
}

pub fn parseAnthropicResponse(gpa: std.mem.Allocator, response_json: []const u8) !ai.ModelResponse {
    try ai.wire.checkJson(gpa, response_json);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, response_json, .{});
    defer parsed.deinit();
    try ai.wire.checkEnvelope(parsed.value);
    try ai.wire.checkRole(parsed.value, "assistant");
    const content = parsed.value.object.get("content") orelse return error.InvalidResponse;
    if (content != .array) return error.InvalidResponse;
    var out = ai.wire.Completion{ .gpa = gpa };
    defer out.deinit();
    for (content.array.items) |block| {
        if (block != .object) return error.InvalidResponse;
        const typ = block.object.get("type") orelse return error.InvalidResponse;
        if (typ != .string) return error.InvalidResponse;
        if (std.mem.eql(u8, typ.string, "text")) {
            const t = block.object.get("text") orelse return error.InvalidResponse;
            if (t != .string) return error.InvalidResponse;
            try out.addText(t.string);
        } else if (std.mem.eql(u8, typ.string, "tool_use")) {
            const id = block.object.get("id") orelse return error.InvalidToolCall;
            const name = block.object.get("name") orelse return error.InvalidToolCall;
            const input = block.object.get("input") orelse return error.InvalidToolCall;
            if (id != .string or name != .string) return error.InvalidToolCall;
            try out.addCall(id.string, name.string, input);
        }
    }
    try ai.wire.checkFinish(.anthropic, parsed.value.object.get("stop_reason"), out.calls.items.len);
    return out.finish(ai.Usage.parse(parsed.value.object.get("usage"), .anthropic));
}

/// Build Anthropic /v1/messages JSON body (caller frees).
pub fn buildRequestBody(
    gpa: std.mem.Allocator,
    model: []const u8,
    messages: []const ai.ChatMessage,
    tools_json: []const u8,
) ![]u8 {
    return requestBody(gpa, model, messages, tools_json, false, null);
}
fn requestBody(gpa: std.mem.Allocator, model: []const u8, messages: []const ai.ChatMessage, tools_json: []const u8, streaming: bool, max_output: ?usize) ![]u8 {
    var body: std.Io.Writer.Allocating = .init(gpa);
    errdefer body.deinit();
    const w = &body.writer;

    try w.writeAll("{\"model\":");
    try std.json.Stringify.value(model, .{}, w);
    if (streaming) try w.writeAll(",\"stream\":true");
    try w.print(",\"max_tokens\":{d}", .{max_output orelse @as(usize, 8192)});

    var system_parts: std.ArrayList([]const u8) = .empty;
    defer system_parts.deinit(gpa);
    for (messages) |msg| {
        if (std.mem.eql(u8, msg.role, "system")) {
            try system_parts.append(gpa, msg.content);
        }
    }
    if (system_parts.items.len > 0) {
        try w.writeAll(",\"system\":");
        if (system_parts.items.len == 1) {
            try std.json.Stringify.value(system_parts.items[0], .{}, w);
        } else {
            var joined: std.ArrayList(u8) = .empty;
            defer joined.deinit(gpa);
            for (system_parts.items, 0..) |p, i| {
                if (i > 0) try joined.appendSlice(gpa, "\n\n");
                try joined.appendSlice(gpa, p);
            }
            try std.json.Stringify.value(joined.items, .{}, w);
        }
    }

    try w.writeAll(",\"messages\":[");
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var first = true;
    var pos: usize = 0;
    while (pos < messages.len) {
        const msg = messages[pos];
        pos += 1;
        if (std.mem.eql(u8, msg.role, "system")) continue;
        if (!first) try w.writeByte(',');
        first = false;
        if (std.mem.eql(u8, msg.role, "tool")) {
            try w.writeAll("{\"role\":\"user\",\"content\":[");
            var i = pos - 1;
            while (i < messages.len and std.mem.eql(u8, messages[i].role, "tool")) : (i += 1) {
                if (i > pos - 1) try w.writeByte(',');
                const m = messages[i];
                try std.json.Stringify.value(.{
                    .type = "tool_result",
                    .tool_use_id = m.tool_call_id orelse return error.MissingToolCall,
                    .content = m.content,
                    .is_error = m.is_error,
                }, .{}, w);
            }
            pos = i;
            try w.writeAll("]}");
        } else if (msg.tool_calls_json) |raw| {
            if (!std.mem.eql(u8, msg.role, "assistant")) return error.InvalidToolRole;
            try w.writeAll("{\"role\":\"assistant\",\"content\":[");
            if (msg.content.len > 0) try std.json.Stringify.value(.{ .type = "text", .text = msg.content }, .{}, w);
            for (try ai.wire.uses(arena, raw), 0..) |call, i| {
                if (i != 0 or msg.content.len > 0) try w.writeByte(',');
                try std.json.Stringify.value(.{
                    .type = "tool_use",
                    .id = call.id,
                    .name = call.function.name,
                    .input = try ai.wire.arguments(arena, call.function.arguments),
                }, .{}, w);
            }
            try w.writeAll("]}");
        } else if (msg.images.len != 0) {
            if (!std.mem.eql(u8, msg.role, "user")) return error.InvalidImageRole;
            try w.writeAll("{\"role\":\"user\",\"content\":[");
            if (msg.content.len != 0) try std.json.Stringify.value(.{ .type = "text", .text = msg.content }, .{}, w);
            for (msg.images, 0..) |img, j| {
                if (msg.content.len != 0 or j > 0) try w.writeByte(',');
                try std.json.Stringify.value(.{ .type = "image", .source = .{
                    .type = "base64",
                    .media_type = img.format.mime(),
                    .data = img.data,
                } }, .{}, w);
            }
            try w.writeAll("]}");
        } else {
            try std.json.Stringify.value(.{ .role = msg.role, .content = msg.content }, .{}, w);
        }
    }
    try w.writeByte(']');

    if (tools_json.len > 2) {
        const anthropic_tools = try convertToolsToAnthropic(gpa, tools_json);
        defer gpa.free(anthropic_tools);
        try w.writeAll(",\"tools\":");
        try w.writeAll(anthropic_tools);
    }
    try w.writeAll("}");
    return try body.toOwnedSlice();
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
