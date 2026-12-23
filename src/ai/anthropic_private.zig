//! Shared native Messages implementation; the candidate print tape is CLI-only.
const std = @import("std");
const Io = std.Io;
const ai = @import("root.zig");
const collected = @import("openai.zig");

pub fn request(
    self: *ai.anthropic.AnthropicClient,
    gpa: std.mem.Allocator,
    messages: []const ai.ChatMessage,
    tools_json: []const u8,
    sink: ?ai.sse.Sink,
    receipt: ?*collected.CliSettledReceipt,
) !ai.ModelResponse {
    return requestWithOutputLimit(self, gpa, messages, tools_json, sink, receipt, null);
}

fn requestWithOutputLimit(
    self: *ai.anthropic.AnthropicClient,
    gpa: std.mem.Allocator,
    messages: []const ai.ChatMessage,
    tools_json: []const u8,
    sink: ?ai.sse.Sink,
    receipt: ?*collected.CliSettledReceipt,
    cutoff: ?*collected.CliCollectedOutputLimit,
) !ai.ModelResponse {
    const request_limit = self.max_output_tokens;
    if (cutoff) |bound| {
        bound.reset();
        if (sink != null or !bound.matches(request_limit) or !std.mem.eql(u8, tools_json, "[]") or
            !std.mem.eql(u8, self.base_url, ai.providers.defaultBaseUrl(.anthropic))) return error.ExpectedChatOutputCutoff;
        for (messages) |msg| {
            if (msg.images.len != 0 or msg.tool_calls_json != null or msg.tool_call_id != null or
                msg.tool_name != null or msg.continuation != null or msg.is_error or
                (!std.mem.eql(u8, msg.role, "user") and !std.mem.eql(u8, msg.role, "assistant") and
                    !std.mem.eql(u8, msg.role, "system"))) return error.ExpectedChatOutputCutoff;
        }
    }
    const payload = try requestBody(gpa, self.model, messages, tools_json, sink != null, request_limit);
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
    return parseCollectedWithOutputLimit(gpa, result, receipt, cutoff, request_limit);
}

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

pub fn parseResponse(gpa: std.mem.Allocator, response_json: []const u8, receipt: ?*collected.CliSettledReceipt) !ai.ModelResponse {
    return parseCollectedWithOutputLimit(gpa, response_json, receipt, null, null);
}

fn isString(value: ?std.json.Value, expected: []const u8) bool {
    const v = value orelse return false;
    return v == .string and std.mem.eql(u8, v.string, expected);
}

fn explicitOutputLimit(root: std.json.Value, blocks: []const std.json.Value, limit: usize) bool {
    if (!isString(root.object.get("stop_reason"), "max_tokens") or
        !isString(root.object.get("type"), "message") or
        !isString(root.object.get("role"), "assistant") or blocks.len != 1) return false;
    if (root.object.get("stop_sequence")) |sequence| if (sequence != .null) return false;
    if (root.object.get("stop_details")) |details| if (details != .null) return false;

    const usage = root.object.get("usage") orelse return false;
    if (usage != .object) return false;
    const tokens = usage.object.get("output_tokens") orelse return false;
    if (tokens != .integer or (std.math.cast(usize, tokens.integer) orelse return false) != limit) return false;

    const block = blocks[0];
    if (block != .object or !isString(block.object.get("type"), "text")) return false;
    var fields = block.object.iterator();
    while (fields.next()) |field| {
        const key = field.key_ptr.*;
        const value = field.value_ptr.*;
        if (std.mem.eql(u8, key, "type") or std.mem.eql(u8, key, "text")) continue;
        if (std.mem.eql(u8, key, "citations") and
            (value == .null or (value == .array and value.array.items.len == 0))) continue;
        return false;
    }
    return true;
}

pub fn parseCollectedWithOutputLimit(
    gpa: std.mem.Allocator,
    response_json: []const u8,
    receipt: ?*collected.CliSettledReceipt,
    cutoff: ?*collected.CliCollectedOutputLimit,
    effective_limit: ?usize,
) !ai.ModelResponse {
    if (receipt) |tape| tape.clear();
    if (cutoff) |bound| bound.reset();
    try ai.wire.checkJson(gpa, response_json);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, response_json, .{});
    defer parsed.deinit();
    try ai.wire.checkEnvelope(parsed.value);
    try ai.wire.checkRole(parsed.value, "assistant");
    const content = parsed.value.object.get("content") orelse return error.InvalidResponse;
    if (content != .array) return error.InvalidResponse;
    var out = ai.wire.Completion{ .gpa = gpa };
    defer out.deinit();
    var layout: ?collected.CliLayoutBuilder = if (receipt != null) .{} else null;
    for (content.array.items) |block| {
        if (block != .object) return error.InvalidResponse;
        const typ = block.object.get("type") orelse return error.InvalidResponse;
        if (typ != .string) return error.InvalidResponse;
        if (std.mem.eql(u8, typ.string, "text")) {
            const t = block.object.get("text") orelse return error.InvalidResponse;
            if (t != .string) return error.InvalidResponse;
            if (layout) |*parts| parts.add(out.text.items.len, t.string);
            try out.addText(t.string);
        } else if (std.mem.eql(u8, typ.string, "tool_use")) {
            const id = block.object.get("id") orelse return error.InvalidToolCall;
            const name = block.object.get("name") orelse return error.InvalidToolCall;
            const input = block.object.get("input") orelse return error.InvalidToolCall;
            if (id != .string or name != .string) return error.InvalidToolCall;
            try out.addCall(id.string, name.string, input);
        }
    }
    ai.wire.checkFinish(.anthropic, parsed.value.object.get("stop_reason"), out.calls.items.len) catch |err| {
        if (err == error.OutputTruncated and out.calls.items.len == 0) {
            if (cutoff) |bound| {
                if (bound.matches(effective_limit) and explicitOutputLimit(parsed.value, content.array.items, bound.requested_tokens)) {
                    bound.record(out.text.items);
                }
            }
        }
        return err;
    };
    const result = try out.finish(ai.Usage.parse(parsed.value.object.get("usage"), .anthropic));
    if (receipt) |tape| if (layout) |parts| if (parts.finish()) |owned| {
        tape.decoded(result, owned);
    };
    return result;
}

pub fn requestBody(gpa: std.mem.Allocator, model: []const u8, messages: []const ai.ChatMessage, tools_json: []const u8, streaming: bool, max_output: ?usize) ![]u8 {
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

pub const CollectedClient = struct {
    source: *ai.anthropic.AnthropicClient,
    receipt: *collected.CliSettledReceipt,
    cutoff: ?*collected.CliCollectedOutputLimit = null,

    pub fn client(self: *CollectedClient, base: ai.ModelClient) ?ai.ModelClient {
        const original = self.source.client();
        const original_stream = original.streamFn orelse return null;
        const supplied_stream = base.streamFn orelse return null;
        if (base.ptr != original.ptr or base.completeFn != original.completeFn or supplied_stream != original_stream or
            !std.mem.eql(u8, self.source.base_url, ai.providers.defaultBaseUrl(.anthropic))) return null;
        if (self.cutoff) |bound| if (!bound.matches(self.source.max_output_tokens)) return null;
        return .{ .ptr = self, .completeFn = complete, .streamFn = stream };
    }

    fn complete(ptr: *anyopaque, gpa: std.mem.Allocator, messages: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
        const self: *CollectedClient = @ptrCast(@alignCast(ptr));
        self.receipt.clear();
        errdefer self.receipt.clear();
        return requestWithOutputLimit(self.source, gpa, messages, tools_json, null, self.receipt, self.cutoff);
    }

    fn stream(
        ptr: *anyopaque,
        gpa: std.mem.Allocator,
        messages: []const ai.ChatMessage,
        tools_json: []const u8,
        sink: ai.sse.Sink,
    ) anyerror!ai.ModelResponse {
        const self: *CollectedClient = @ptrCast(@alignCast(ptr));
        self.receipt.clear();
        return requestWithOutputLimit(self.source, gpa, messages, tools_json, sink, null, self.cutoff);
    }
};
