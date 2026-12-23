//! Shared Google request and settled decoder; the print receipt remains internal.
const std = @import("std");
const Io = std.Io;
const ai = @import("root.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const transport = ai.transport;
const wire = ai.wire;
const opts: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
const collected = @import("openai.zig");

pub fn request(
    self: *ai.google.GoogleClient,
    gpa: Allocator,
    messages: []const ai.ChatMessage,
    tools_json: []const u8,
    sink: ?ai.sse.Sink,
    receipt: ?*collected.CliSettledReceipt,
) !ai.ModelResponse {
    const model = if (std.mem.startsWith(u8, self.model, "models/")) self.model[7..] else self.model;
    if (model.len == 0) return error.InvalidModel;
    for (model) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '_' and ch != '-') return error.InvalidModel;
    const payload = try requestBody(gpa, model, messages, tools_json, self.max_output_tokens);
    defer gpa.free(payload);
    try self.input_limits.check(payload.len, messages);
    const suffix = try std.fmt.allocPrint(gpa, "models/{s}:{s}", .{ model, if (sink == null) "generateContent" else "streamGenerateContent?alt=sse" });
    defer gpa.free(suffix);
    const url = try transport.endpoint(gpa, self.base_url, suffix);
    defer gpa.free(url);
    const headers = [_]std.http.Header{.{ .name = "x-goog-api-key", .value = self.api_key }};
    if (sink) |dst| return transport.postStreamWithIdleTimeout(gpa, self.io, url, payload, &headers, .{ .protocol = .google, .sink = dst, .model = model, .turn = messages.len }, self.http_idle_timeout_ms);
    const response = try transport.postWithIdleTimeout(gpa, self.io, url, payload, &headers, self.http_idle_timeout_ms);
    defer gpa.free(response);
    return parseForModel(gpa, response, model, messages.len, receipt);
}

const Replay = struct {
    model: []const u8,
    signatures: []const ?[]const u8,
};

fn requiresId(model: []const u8) bool {
    if (std.mem.startsWith(u8, model, "claude-") or std.mem.startsWith(u8, model, "gpt-oss-")) return true;
    const i = std.mem.indexOf(u8, model, "gemini-") orelse return false;
    const rest = model[i + 7 ..];
    var n: usize = 0;
    while (n < rest.len and std.ascii.isDigit(rest[n])) n += 1;
    return (std.fmt.parseInt(usize, rest[0..n], 10) catch return false) >= 3;
}

pub fn requestBody(gpa: Allocator, model: []const u8, messages: []const ai.ChatMessage, tools_json: []const u8, max_output: ?usize) ![]u8 {
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const arena = tmp.allocator();
    var body: Io.Writer.Allocating = .init(gpa);
    errdefer body.deinit();
    const w = &body.writer;
    const use_ids = requiresId(model);

    var system: std.ArrayList(struct { text: []const u8 }) = .empty;
    for (messages) |msg| {
        if (std.mem.eql(u8, msg.role, "system")) try system.append(arena, .{ .text = msg.content });
    }
    try w.writeByte('{');
    if (max_output) |n| try w.print("\"generationConfig\":{{\"maxOutputTokens\":{d}}},", .{n});
    if (system.items.len != 0) {
        try w.writeAll("\"systemInstruction\":");
        try std.json.Stringify.value(.{ .parts = system.items }, opts, w);
        try w.writeByte(',');
    }
    try w.writeAll("\"contents\":[");
    var names: std.StringHashMapUnmanaged([]const u8) = .empty;
    var first = true;
    var pos: usize = 0;
    while (pos < messages.len) {
        const msg = messages[pos];
        pos += 1;
        if (std.mem.eql(u8, msg.role, "system")) continue;
        if (!first) try w.writeByte(',');
        first = false;
        if (std.mem.eql(u8, msg.role, "tool")) {
            // Parallel tool results must share one user turn.
            try w.writeAll("{\"role\":\"user\",\"parts\":[");
            var i = pos - 1;
            while (i < messages.len and std.mem.eql(u8, messages[i].role, "tool")) : (i += 1) {
                if (i != pos - 1) try w.writeByte(',');
                const item = messages[i];
                const id = item.tool_call_id orelse return error.MissingToolCall;
                const name = item.tool_name orelse names.get(id) orelse return error.MissingToolName;
                const response = .{
                    .@"error" = if (item.is_error) item.content else null,
                    .output = if (item.is_error) null else item.content,
                };
                try std.json.Stringify.value(.{ .functionResponse = .{
                    .id = if (use_ids) id else null,
                    .name = name,
                    .response = response,
                } }, opts, w);
            }
            pos = i;
            try w.writeAll("]}");
            continue;
        }
        const assistant = std.mem.eql(u8, msg.role, "assistant");
        try w.writeAll(if (assistant) "{\"role\":\"model\",\"parts\":[" else "{\"role\":\"user\",\"parts\":[");
        const emit_text = msg.content.len > 0 or (msg.tool_calls_json == null and msg.images.len == 0);
        if (emit_text) try std.json.Stringify.value(.{ .text = msg.content }, opts, w);
        if (msg.images.len > 0 and !std.mem.eql(u8, msg.role, "user")) return error.InvalidImageRole;
        for (msg.images, 0..) |img, j| {
            if (emit_text or j > 0) try w.writeByte(',');
            try std.json.Stringify.value(.{ .inlineData = .{ .mimeType = img.format.mime(), .data = img.data } }, opts, w);
        }
        if (msg.tool_calls_json) |raw| {
            if (!assistant) return error.InvalidToolRole;
            const calls = try wire.uses(arena, raw);
            const replay = if (msg.continuation) |opaque_data| try std.json.parseFromSliceLeaky(Replay, arena, opaque_data, .{}) else null;
            for (calls, 0..) |call, i| {
                try names.put(arena, call.id, call.function.name);
                if (msg.content.len > 0 or i > 0) try w.writeByte(',');
                const signature = if (replay) |r| if (std.mem.eql(u8, model, r.model) and i < r.signatures.len) r.signatures[i] else null else null;
                try std.json.Stringify.value(.{
                    .functionCall = .{
                        .id = if (use_ids) call.id else null,
                        .name = call.function.name,
                        .args = try wire.arguments(arena, call.function.arguments),
                    },
                    .thoughtSignature = signature,
                }, opts, w);
            }
        }
        try w.writeAll("]}");
    }
    try w.writeByte(']');
    const tools = try wire.specs(arena, tools_json);
    if (tools.len > 0) {
        try w.writeAll(",\"tools\":[{\"functionDeclarations\":[");
        for (tools, 0..) |tool, i| {
            if (i != 0) try w.writeByte(',');
            try std.json.Stringify.value(.{
                .name = tool.function.name,
                .description = tool.function.description,
                .parametersJsonSchema = tool.function.parameters,
            }, opts, w);
        }
        try w.writeAll("]}]");
    }
    try w.writeByte('}');
    return body.toOwnedSlice();
}

pub fn parseForModel(
    gpa: Allocator,
    response_json: []const u8,
    model: []const u8,
    turn: usize,
    receipt: ?*collected.CliSettledReceipt,
) !ai.ModelResponse {
    if (receipt) |tape| tape.clear();
    try wire.checkJson(gpa, response_json);
    var parsed = try std.json.parseFromSlice(Value, gpa, response_json, .{});
    defer parsed.deinit();
    try wire.checkEnvelope(parsed.value);
    const obj = parsed.value.object;
    const candidates = obj.get("candidates") orelse return error.InvalidResponse;
    if (candidates != .array or candidates.array.items.len != 1) return error.InvalidResponse;
    const first = candidates.array.items[0];
    if (first != .object) return error.InvalidResponse;
    if (first.object.get("index")) |index| if (index != .integer or index.integer != 0) return error.InvalidResponse;
    const content = first.object.get("content") orelse return error.InvalidResponse;
    try wire.checkRole(content, "model");
    const parts = content.object.get("parts") orelse return error.InvalidResponse;
    if (parts != .array) return error.InvalidResponse;

    var out = wire.Completion{ .gpa = gpa };
    defer out.deinit();
    var layout: ?collected.CliLayoutBuilder = if (receipt != null) .{} else null;
    var signatures: std.ArrayList(?[]const u8) = .empty;
    defer signatures.deinit(gpa);
    var signed = false;
    for (parts.array.items) |part| {
        if (part != .object) return error.InvalidResponse;
        if (part.object.get("thought")) |t| {
            if (t != .bool) return error.InvalidResponse;
            if (t.bool) continue;
        }
        if (part.object.get("text")) |t| {
            if (t != .string) return error.InvalidResponse;
            if (layout != null) {
                // The original parser may admit mixed parts. Only an
                // unambiguous visible text part can contribute a blank here.
                const text_fields: usize = if (part.object.contains("thought")) 2 else 1;
                if (part.object.count() != text_fields) layout = null;
            }
            if (layout) |*parts_builder| parts_builder.add(out.text.items.len, t.string);
            try out.addText(t.string);
        }
        if (part.object.get("functionCall")) |call| {
            if (call != .object) return error.InvalidToolCall;
            if (call.object.contains("partialArgs") or call.object.contains("willContinue")) return error.PartialToolCallNotSupported;
            const name = call.object.get("name") orelse return error.InvalidToolCall;
            if (name != .string) return error.InvalidToolCall;
            var buf: [80]u8 = undefined;
            const id = if (call.object.get("id")) |v| switch (v) {
                .string => v.string,
                else => return error.InvalidToolCall,
            } else try std.fmt.bufPrint(&buf, "google-{d}-{d}", .{ turn, signatures.items.len });
            const args = call.object.get("args") orelse Value{ .object = .empty };
            try out.addCall(id, name.string, args);
            const signature = if (part.object.get("thoughtSignature")) |v| switch (v) {
                .string => v.string,
                else => return error.InvalidResponse,
            } else null;
            if (signature != null) signed = true;
            try signatures.append(gpa, signature);
        }
    }
    try wire.checkFinish(.google, first.object.get("finishReason"), out.calls.items.len);
    var result = try out.finish(ai.Usage.parse(obj.get("usageMetadata"), .google));
    errdefer result.deinit(gpa);
    if (signed) result.continuation = try std.json.Stringify.valueAlloc(gpa, Replay{ .model = model, .signatures = signatures.items }, .{});
    if (receipt) |tape| if (layout) |parts_builder| if (parts_builder.finish()) |owned| {
        tape.decoded(result, owned);
    };
    return result;
}

pub const CollectedClient = struct {
    source: *ai.google.GoogleClient,
    receipt: *collected.CliSettledReceipt,

    pub fn client(self: *CollectedClient, base: ai.ModelClient) ?ai.ModelClient {
        const original = self.source.client();
        const actual_stream = base.streamFn orelse return null;
        const original_stream = original.streamFn orelse return null;
        if (base.ptr != original.ptr or base.completeFn != original.completeFn or actual_stream != original_stream or
            !std.mem.eql(u8, self.source.base_url, ai.providers.defaultBaseUrl(.google))) return null;
        return .{ .ptr = self, .completeFn = complete, .streamFn = stream };
    }

    fn complete(ptr: *anyopaque, gpa: Allocator, messages: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
        const self: *CollectedClient = @ptrCast(@alignCast(ptr));
        self.receipt.clear();
        errdefer self.receipt.clear();
        return request(self.source, gpa, messages, tools_json, null, self.receipt);
    }

    fn stream(
        ptr: *anyopaque,
        gpa: Allocator,
        messages: []const ai.ChatMessage,
        tools_json: []const u8,
        sink: ai.sse.Sink,
    ) anyerror!ai.ModelResponse {
        const self: *CollectedClient = @ptrCast(@alignCast(ptr));
        self.receipt.clear();
        return request(self.source, gpa, messages, tools_json, sink, null);
    }
};
