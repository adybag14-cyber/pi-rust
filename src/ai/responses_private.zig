//! Existing settled Responses decode; the normal public call supplies no capture.
const std = @import("std");
const ai = @import("root.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn isSettledOutputText(part: Value, xai_nullable_logprobs: bool) bool {
    var fields = part.object.iterator();
    while (fields.next()) |field| {
        const key = field.key_ptr.*;
        if (eq(key, "type") or eq(key, "text")) continue;
        if ((eq(key, "annotations") or eq(key, "logprobs")) and field.value_ptr.* == .array) continue;
        if (xai_nullable_logprobs and eq(key, "logprobs") and field.value_ptr.* == .null) continue;
        return false;
    }
    return true;
}

pub fn text(obj: Value, key: []const u8) ![]const u8 {
    if (obj != .object) return error.InvalidResponse;
    const v = obj.object.get(key) orelse return error.InvalidResponse;
    return if (v == .string) v.string else error.InvalidResponse;
}

// Strict evidence for one already selected, non-SSE, text-only failure.
pub fn outputLimitText(root: Value, limit: usize) ?[]const u8 {
    const status = text(root, "status") catch return null;
    if (limit == 0 or !eq(status, "incomplete")) return null;
    const details = root.object.get("incomplete_details") orelse return null;
    if (!eq(text(details, "reason") catch return null, "max_output_tokens")) return null;
    if (root.object.get("max_output_tokens")) |echo| {
        if (echo != .null and (echo != .integer or (std.math.cast(usize, echo.integer) orelse return null) != limit)) return null;
    }
    const usage = root.object.get("usage") orelse return null;
    if (usage != .object) return null;
    const tokens = usage.object.get("output_tokens") orelse return null;
    if (tokens != .integer or (std.math.cast(usize, tokens.integer) orelse return null) != limit) return null;

    const output = root.object.get("output") orelse return null;
    if (output != .array or output.array.items.len == 0 or output.array.items.len > 2) return null;
    const items = output.array.items;
    if (items.len == 2 and !eq(text(items[0], "type") catch return null, "reasoning")) return null;
    const message = items[items.len - 1];
    if (!eq(text(message, "type") catch return null, "message") or
        !eq(text(message, "role") catch return null, "assistant") or
        !eq(text(message, "status") catch return null, "incomplete")) return null;
    if (message.object.get("phase")) |phase| {
        if (phase != .null and (phase != .string or !eq(phase.string, "final_answer"))) return null;
    }
    const content = message.object.get("content") orelse return null;
    if (content != .array or content.array.items.len != 1) return null;
    const part = content.array.items[0];
    if (!eq(text(part, "type") catch return null, "output_text")) return null;
    var fields = part.object.iterator();
    while (fields.next()) |field| {
        const key = field.key_ptr.*;
        const value = field.value_ptr.*;
        if (eq(key, "type") or eq(key, "text")) continue;
        if ((eq(key, "annotations") or eq(key, "logprobs")) and value == .array and value.array.items.len == 0) continue;
        return null;
    }
    return text(part, "text") catch null;
}

pub fn parseResponse(gpa: Allocator, json: []const u8, capture: anytype) !ai.ModelResponse {
    if (comptime @TypeOf(capture) != @TypeOf(null)) capture.reset();
    try ai.wire.checkJson(gpa, json);
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const arena = tmp.allocator();
    const root = try std.json.parseFromSliceLeaky(Value, arena, json, .{});
    try ai.wire.checkEnvelope(root);
    ai.wire.checkFinish(.responses, root.object.get("status"), 0) catch |err| {
        if (comptime @TypeOf(capture) != @TypeOf(null)) {
            if (err == error.OutputTruncated) capture.outputLimit(root);
        }
        return err;
    };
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
            if (comptime @TypeOf(capture) != @TypeOf(null)) {
                // The native decoder also admits older unmarked messages.
                // Only an explicit completed assistant item proves a group.
                if (item.object.contains("status") and item.object.contains("role")) {
                    capture.beginMessage(out.text.items.len, parts.array.items.len == 0);
                } else {
                    capture.discardGroups();
                }
            }
            for (parts.array.items) |part| {
                const kind = try text(part, "type");
                if (eq(kind, "output_text")) {
                    const value = try text(part, "text");
                    if (comptime @TypeOf(capture) != @TypeOf(null)) {
                        capture.add(out.text.items.len, value);
                        if (isSettledOutputText(part, capture.xai_nullable_logprobs)) {
                            capture.addMessagePiece(out.text.items.len, value.len);
                        } else {
                            capture.discardGroups();
                        }
                    }
                    try out.addText(value);
                } else {
                    if (comptime @TypeOf(capture) != @TypeOf(null)) capture.discardGroups();
                    if (eq(kind, "refusal")) {
                        refused = true;
                        try out.addText(try text(part, "refusal"));
                    }
                }
            }
        } else if (eq(typ, "function_call")) {
            if (item.object.get("status")) |v| if (v != .string or !eq(v.string, "completed")) return error.InvalidToolCall;
            if (comptime @TypeOf(capture) != @TypeOf(null)) capture.discardGroups();
            try out.addCall(try text(item, "call_id"), try text(item, "name"), try ai.wire.arguments(arena, try text(item, "arguments")));
        } else if (!eq(typ, "reasoning")) {
            if (comptime @TypeOf(capture) != @TypeOf(null)) capture.discardGroups();
        }
    }
    if (out.calls.items.len > 0) {
        if (refused) return error.ProviderStopped;
        if (!root.object.contains("status")) return error.MissingToolCompletion;
    }
    const result = try out.finish(ai.Usage.parse(root.object.get("usage"), .openai));
    if (comptime @TypeOf(capture) != @TypeOf(null)) {
        if (!refused and root.object.contains("status")) capture.completeMessageGroups(result);
    }
    return result;
}
