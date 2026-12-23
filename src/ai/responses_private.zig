//! Existing settled Responses decode; the normal public call supplies no capture.
const std = @import("std");
const ai = @import("root.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn text(obj: Value, key: []const u8) ![]const u8 {
    if (obj != .object) return error.InvalidResponse;
    const v = obj.object.get(key) orelse return error.InvalidResponse;
    return if (v == .string) v.string else error.InvalidResponse;
}

pub fn parseResponse(gpa: Allocator, json: []const u8, capture: anytype) !ai.ModelResponse {
    if (comptime @TypeOf(capture) != @TypeOf(null)) capture.reset();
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
                if (eq(kind, "output_text")) {
                    const value = try text(part, "text");
                    if (comptime @TypeOf(capture) != @TypeOf(null)) capture.add(out.text.items.len, value);
                    try out.addText(value);
                }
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
    const result = try out.finish(ai.Usage.parse(root.object.get("usage"), .openai));
    if (comptime @TypeOf(capture) != @TypeOf(null)) {
        if (!refused and root.object.contains("status")) capture.complete(result);
    }
    return result;
}
