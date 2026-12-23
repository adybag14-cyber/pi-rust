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
    return requestWithOutputLimit(self, gpa, messages, tools_json, sink, receipt, null);
}

fn requestWithOutputLimit(
    self: *ai.google.GoogleClient,
    gpa: Allocator,
    messages: []const ai.ChatMessage,
    tools_json: []const u8,
    sink: ?ai.sse.Sink,
    receipt: ?*collected.CliSettledReceipt,
    cutoff: ?*collected.CliCollectedOutputLimit,
) !ai.ModelResponse {
    if (cutoff) |bound| bound.reset();
    const model = if (std.mem.startsWith(u8, self.model, "models/")) self.model[7..] else self.model;
    if (model.len == 0) return error.InvalidModel;
    for (model) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '_' and ch != '-') return error.InvalidModel;
    const request_limit = self.max_output_tokens;
    if (cutoff) |bound| {
        if (sink != null or !bound.matches(request_limit) or !std.mem.eql(u8, tools_json, "[]") or
            !std.mem.eql(u8, self.base_url, ai.providers.defaultBaseUrl(.google))) return error.ExpectedChatOutputCutoff;
        for (messages) |msg| {
            if (msg.images.len != 0 or msg.tool_calls_json != null or msg.tool_call_id != null or
                msg.tool_name != null or msg.continuation != null or msg.is_error or
                (!std.mem.eql(u8, msg.role, "user") and !std.mem.eql(u8, msg.role, "assistant") and
                    !std.mem.eql(u8, msg.role, "system"))) return error.ExpectedChatOutputCutoff;
        }
    }
    const payload = try requestBody(gpa, model, messages, tools_json, request_limit);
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
    return parseCollectedWithOutputLimit(gpa, response, model, messages.len, receipt, cutoff, request_limit);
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

fn isSettledTextShape(part: Value) bool {
    // The caller has already established a text field. A signature can
    // annotate it but never supplies visible bytes or a block boundary.
    var fields: usize = 1;
    if (part.object.contains("thought")) fields += 1;
    if (part.object.get("thoughtSignature")) |signature| {
        if (signature != .string) return false;
        fields += 1;
    }
    return part.object.count() == fields;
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
    return parseCollectedWithOutputLimit(gpa, response_json, model, turn, receipt, null, null);
}

fn isString(value: ?Value, expected: []const u8) bool {
    const v = value orelse return false;
    return v == .string and std.mem.eql(u8, v.string, expected);
}

fn unblockedRatings(value: ?Value) bool {
    const ratings = value orelse return true;
    if (ratings != .array) return false;
    for (ratings.array.items) |rating| {
        if (rating != .object) return false;
        if (rating.object.get("blocked")) |blocked| {
            if (blocked != .bool or blocked.bool) return false;
        }
    }
    return true;
}

fn unblockedPrompt(value: ?Value) bool {
    const feedback = value orelse return true;
    if (feedback != .object) return false;
    if (feedback.object.get("blockReason")) |reason| {
        if (!isString(reason, "BLOCK_REASON_UNSPECIFIED")) return false;
    }
    if (feedback.object.get("blockReasonMessage")) |message| {
        if (message != .string or message.string.len != 0) return false;
    }
    return unblockedRatings(feedback.object.get("safetyRatings"));
}

fn explicitOutputLimit(root: Value, candidate: Value, content: Value, parts: []const Value, limit: usize) bool {
    if (!isString(candidate.object.get("finishReason"), "MAX_TOKENS") or
        !isString(content.object.get("role"), "model") or parts.len != 1 or
        root.object.contains("continuationToken") or candidate.object.contains("continuationToken") or
        root.object.contains("refusal") or candidate.object.contains("refusal") or
        root.object.contains("refusalReason") or candidate.object.contains("refusalReason") or
        !unblockedPrompt(root.object.get("promptFeedback")) or
        !unblockedRatings(candidate.object.get("safetyRatings"))) return false;
    if (candidate.object.get("finishMessage")) |message| {
        if (message != .string or message.string.len != 0) return false;
    }
    const part = parts[0];
    if (part != .object) return false;
    const visible = part.object.get("text") orelse return false;
    if (visible != .string or visible.string.len == 0) return false;
    const has_thought_field = part.object.contains("thought");
    if (part.object.count() != @as(usize, if (has_thought_field) 2 else 1)) return false;
    if (part.object.get("thought")) |thought| if (thought != .bool or thought.bool) return false;

    const usage = root.object.get("usageMetadata") orelse return false;
    if (usage != .object) return false;
    const used = usage.object.get("candidatesTokenCount") orelse return false;
    const prompt = usage.object.get("promptTokenCount") orelse return false;
    const total = usage.object.get("totalTokenCount") orelse return false;
    // These two counters must be explicit. A missing counter is not evidence.
    const thoughts = usage.object.get("thoughtsTokenCount") orelse return false;
    const tools = usage.object.get("toolUsePromptTokenCount") orelse return false;
    if (used != .integer or prompt != .integer or total != .integer or
        thoughts != .integer or thoughts.integer != 0 or tools != .integer or tools.integer != 0) return false;
    if ((std.math.cast(usize, used.integer) orelse return false) != limit or
        prompt.integer < 0 or total.integer < prompt.integer or total.integer - prompt.integer != used.integer) return false;
    if (candidate.object.get("tokenCount")) |count| {
        if (count != .integer or count.integer != used.integer) return false;
    }
    return true;
}

pub fn parseCollectedWithOutputLimit(
    gpa: Allocator,
    response_json: []const u8,
    model: []const u8,
    turn: usize,
    receipt: ?*collected.CliSettledReceipt,
    cutoff: ?*collected.CliCollectedOutputLimit,
    effective_limit: ?usize,
) !ai.ModelResponse {
    if (receipt) |tape| tape.clear();
    if (cutoff) |bound| bound.reset();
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
    var layout: ?collected.CliSettledReceipt.Layout.Google = if (receipt != null) .{} else null;
    var starts_block = true;
    var signatures: std.ArrayList(?[]const u8) = .empty;
    defer signatures.deinit(gpa);
    var signed = false;
    for (parts.array.items) |part| {
        if (part != .object) return error.InvalidResponse;
        if (part.object.get("thought")) |t| {
            if (t != .bool) return error.InvalidResponse;
            if (t.bool) {
                // Only an actual typed thought text part closes a visible
                // run. Do not read or retain the thought's text.
                if (layout != null) {
                    if (part.object.get("text")) |kind| {
                        if (kind != .string or !isSettledTextShape(part)) {
                            layout = null;
                        } else {
                            starts_block = true;
                        }
                    } else {
                        layout = null;
                    }
                }
                continue;
            }
        }
        if (part.object.get("text")) |t| {
            if (t != .string) return error.InvalidResponse;
            if (layout) |*view| {
                if (!isSettledTextShape(part) or !view.add(out.text.items.len, t.string.len, starts_block)) {
                    layout = null;
                } else {
                    starts_block = false;
                }
            }
            try out.addText(t.string);
        } else {
            layout = null;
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
    wire.checkFinish(.google, first.object.get("finishReason"), out.calls.items.len) catch |err| {
        if (err == error.OutputTruncated and out.calls.items.len == 0) {
            if (cutoff) |bound| {
                if (bound.matches(effective_limit) and explicitOutputLimit(parsed.value, first, content, parts.array.items, bound.requested_tokens)) {
                    bound.record(out.text.items);
                }
            }
        }
        return err;
    };
    var result = try out.finish(ai.Usage.parse(obj.get("usageMetadata"), .google));
    errdefer result.deinit(gpa);
    if (signed) result.continuation = try std.json.Stringify.valueAlloc(gpa, Replay{ .model = model, .signatures = signatures.items }, .{});
    if (receipt) |tape| if (layout) |view| {
        tape.decoded(result, .{ .google = view });
    };
    return result;
}

pub const CollectedClient = struct {
    source: *ai.google.GoogleClient,
    receipt: *collected.CliSettledReceipt,
    cutoff: ?*collected.CliCollectedOutputLimit = null,

    pub fn client(self: *CollectedClient, base: ai.ModelClient) ?ai.ModelClient {
        const original = self.source.client();
        const actual_stream = base.streamFn orelse return null;
        const original_stream = original.streamFn orelse return null;
        if (base.ptr != original.ptr or base.completeFn != original.completeFn or actual_stream != original_stream or
            !std.mem.eql(u8, self.source.base_url, ai.providers.defaultBaseUrl(.google))) return null;
        if (self.cutoff) |bound| if (!bound.matches(self.source.max_output_tokens)) return null;
        return .{ .ptr = self, .completeFn = complete, .streamFn = stream };
    }

    fn complete(ptr: *anyopaque, gpa: Allocator, messages: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
        const self: *CollectedClient = @ptrCast(@alignCast(ptr));
        self.receipt.clear();
        errdefer self.receipt.clear();
        return requestWithOutputLimit(self.source, gpa, messages, tools_json, null, self.receipt, self.cutoff);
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
        return requestWithOutputLimit(self.source, gpa, messages, tools_json, sink, null, self.cutoff);
    }
};
