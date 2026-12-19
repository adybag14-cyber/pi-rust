//! Scripted mock model from JSON file.
const std = @import("std");
const ai = @import("root.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Step = struct {
    content: ?[]const u8 = null,
    chunks: ?[]const []const u8 = null,
    tool_calls: []const struct { id: []const u8, name: []const u8, arguments: Value } = &.{},
    usage: ?Value = null,
    failure: ?enum { rate_limit, unavailable, interrupted } = null,
    expect: ?Expectation = null,

    fn build(self: Step, gpa: Allocator) !ai.ModelResponse {
        if (self.chunks != null and self.content != null) return error.InvalidMockScript;
        if (self.chunks == null and self.content == null and self.failure == null and self.tool_calls.len == 0) return error.InvalidMockScript;
        if (self.chunks) |parts| if (parts.len > 4096) return error.InvalidMockScript;
        if (self.expect) |e| if (e.roles.len > 4096 or (e.tools != null and e.tools.?.len > 256)) return error.InvalidMockScript;
        var out = ai.wire.Completion{ .gpa = gpa };
        defer out.deinit();
        if (self.chunks) |parts| {
            for (parts) |part| try out.text.appendSlice(gpa, part);
        } else if (self.content) |text| try out.text.appendSlice(gpa, text);
        for (self.tool_calls) |call| {
            var tmp = std.heap.ArenaAllocator.init(gpa);
            defer tmp.deinit();
            const args = if (call.arguments == .string) try ai.wire.arguments(tmp.allocator(), call.arguments.string) else call.arguments;
            try out.addCall(call.id, call.name, args);
        }
        if (out.text.items.len == 0 and out.calls.items.len == 0 and self.failure != null) {
            return .{ .content = try gpa.dupe(u8, ""), .tool_calls = &.{} };
        }
        return out.finish(ai.Usage.parse(self.usage, .pi));
    }
};

/// Optional local assertions catch transport regressions without recording or
/// printing a request (it may include private context).
const Expectation = struct {
    roles: []const []const u8 = &.{},
    message_count: ?usize = null,
    streaming: ?bool = null,
    system_contains: ?[]const u8 = null,
    system_equals: ?[]const u8 = null,
    continuations: ?usize = null,
    last_contains: ?[]const u8 = null,
    last_tool_call_id: ?[]const u8 = null,
    last_is_error: ?bool = null,
    last_images: ?usize = null,
    tools: ?[]const []const u8 = null,

    fn check(self: Expectation, gpa: Allocator, messages: []const ai.ChatMessage, schemas: []const u8, streaming: bool) !void {
        if (self.streaming) |flag| if (flag != streaming) return error.MockStreamMismatch;
        if (self.message_count) |count| if (count != messages.len) return error.MockMessageCountMismatch;
        if (self.system_contains) |part| {
            if (messages.len == 0 or !std.mem.eql(u8, messages[0].role, "system") or
                std.mem.indexOf(u8, messages[0].content, part) == null) return error.MockSystemMismatch;
        }
        if (self.system_equals) |expected| {
            if (messages.len == 0 or !std.mem.eql(u8, messages[0].role, "system") or
                !std.mem.eql(u8, messages[0].content, expected)) return error.MockSystemMismatch;
        }
        if (self.continuations) |count| {
            var found: usize = 0;
            for (messages) |message| found += @intFromBool(message.continuation != null);
            if (found != count) return error.MockContinuationCountMismatch;
        }
        if (self.roles.len > messages.len) return error.MockRolesMismatch;
        for (self.roles, messages[messages.len - self.roles.len ..]) |role, message| {
            if (!std.mem.eql(u8, role, message.role)) return error.MockRolesMismatch;
        }
        if (self.last_contains != null or self.last_tool_call_id != null or self.last_is_error != null or self.last_images != null) {
            if (messages.len == 0) return error.MockMessageMismatch;
            const last = messages[messages.len - 1];
            if (self.last_contains) |text| if (std.mem.indexOf(u8, last.content, text) == null) return error.MockMessageMismatch;
            if (self.last_tool_call_id) |id| if (last.tool_call_id == null or !std.mem.eql(u8, id, last.tool_call_id.?)) return error.MockToolIdMismatch;
            if (self.last_is_error) |flag| if (last.is_error != flag) return error.MockToolStatusMismatch;
            if (self.last_images) |count| if (last.images.len != count) return error.MockImageCountMismatch;
        }
        if (self.tools) |names| {
            var tmp = std.heap.ArenaAllocator.init(gpa);
            defer tmp.deinit();
            const a = tmp.allocator();
            const specs = try ai.wire.specs(a, schemas);
            if (specs.len != names.len) return error.MockToolSetMismatch;
            var actual: std.StringHashMapUnmanaged(void) = .empty;
            for (specs) |spec| try actual.put(a, spec.function.name, {});
            for (names) |name| if (!actual.remove(name)) return error.MockToolSetMismatch;
        }
    }
};

pub const MockModel = struct {
    script: ?std.json.Parsed([]const Step) = null,
    responses: []ai.ModelResponse,
    index: usize = 0,

    pub fn client(self: *MockModel) ai.ModelClient {
        return .{
            .ptr = self,
            .completeFn = completeImpl,
            .streamFn = streamImpl,
        };
    }

    fn completeImpl(ptr: *anyopaque, gpa: std.mem.Allocator, messages: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
        return run(ptr, gpa, messages, tools_json, null);
    }

    fn streamImpl(ptr: *anyopaque, gpa: Allocator, messages: []const ai.ChatMessage, tools_json: []const u8, sink: ai.sse.Sink) anyerror!ai.ModelResponse {
        return run(ptr, gpa, messages, tools_json, sink);
    }

    fn run(ptr: *anyopaque, gpa: Allocator, messages: []const ai.ChatMessage, tools_json: []const u8, sink: ?ai.sse.Sink) anyerror!ai.ModelResponse {
        const self: *MockModel = @ptrCast(@alignCast(ptr));
        if (self.index >= self.responses.len) return error.MockExhausted;
        const src = self.responses[self.index];
        const step = if (self.script) |script| script.value[self.index] else Step{};
        self.index += 1;
        if (step.expect) |expectation| try expectation.check(gpa, messages, tools_json, sink != null);
        if (sink) |dst| {
            if (step.chunks) |parts| {
                for (parts) |part| try dst.emit(part);
            } else try dst.emit(src.content);
        }
        if (step.failure) |failure| return switch (failure) {
            .rate_limit => error.ProviderRateLimited,
            .unavailable => error.ProviderUnavailable,
            .interrupted => error.IncompleteStream,
        };
        var tcs = try gpa.alloc(ai.ToolCall, src.tool_calls.len);
        var filled: usize = 0;
        errdefer {
            for (tcs[0..filled]) |*tc| tc.deinit(gpa);
            gpa.free(tcs);
        }
        for (src.tool_calls, 0..) |tc, i| {
            tcs[i] = try ai.ToolCall.init(gpa, tc.id, tc.name, tc.arguments);
            filled += 1;
        }
        return .{
            .usage = src.usage,
            .content = try gpa.dupe(u8, src.content),
            .tool_calls = tcs,
        };
    }

    pub fn deinit(self: *MockModel, gpa: std.mem.Allocator) void {
        for (self.responses) |*r| r.deinit(gpa);
        gpa.free(self.responses);
        if (self.script) |script| script.deinit();
        self.* = undefined;
    }

    /// Parse and validate all rows before allowing the first turn to run.
    /// The JSON source may be released as soon as this routine returns.
    pub fn loadFromJson(gpa: Allocator, json_text: []const u8) !MockModel {
        if (json_text.len > 4 * 1024 * 1024) return error.InvalidMockScript;
        try ai.wire.checkJson(gpa, json_text);
        const script = try std.json.parseFromSlice([]const Step, gpa, json_text, .{ .allocate = .alloc_always });
        errdefer script.deinit();
        if (script.value.len > 10000) return error.InvalidMockScript;
        const responses = try gpa.alloc(ai.ModelResponse, script.value.len);
        var built: usize = 0;
        errdefer {
            for (responses[0..built]) |*item| item.deinit(gpa);
            gpa.free(responses);
        }
        for (script.value, responses) |step, *dest| {
            dest.* = try step.build(gpa);
            built += 1;
        }
        return .{ .responses = responses, .script = script };
    }
};

test "mock model returns scripted tool call then final" {
    const gpa = std.testing.allocator;
    const script =
        \\[
        \\  {"content":"calling write","tool_calls":[{"id":"c1","name":"write","arguments":"{\"path\":\"a.txt\",\"content\":\"x\"}"}]},
        \\  {"content":"all done","tool_calls":[]}
        \\]
    ;
    var m = try MockModel.loadFromJson(gpa, script);
    defer m.deinit(gpa);
    const c = m.client();

    var r1 = try c.complete(gpa, &.{}, "[]");
    defer r1.deinit(gpa);
    try std.testing.expectEqualStrings("calling write", r1.content);
    try std.testing.expectEqual(@as(usize, 1), r1.tool_calls.len);
    try std.testing.expectEqualStrings("write", r1.tool_calls[0].name);

    var r2 = try c.complete(gpa, &.{}, "[]");
    defer r2.deinit(gpa);
    try std.testing.expectEqualStrings("all done", r2.content);
    try std.testing.expectEqual(@as(usize, 0), r2.tool_calls.len);
}

test "script lifetime and independent complete versus stream responses" {
    const gpa = std.testing.allocator;
    const script = try gpa.dupe(u8,
        \\[{"chunks":["a","b"]},{"chunks":["c","d"]},{"failure":"rate_limit"}]
    );
    var model = try MockModel.loadFromJson(gpa, script);
    gpa.free(script);
    defer model.deinit(gpa);
    const client = model.client();
    var one = try client.complete(gpa, &.{}, "[]");
    defer one.deinit(gpa);
    try std.testing.expectEqualStrings("ab", one.content);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var two = try client.stream(gpa, &.{}, "[]", .{ .ptr = &out.writer, .emitFn = struct {
        fn recv(ptr: ?*anyopaque, part: []const u8) anyerror!void {
            const writer: *std.Io.Writer = @ptrCast(@alignCast(ptr.?));
            try writer.print("[{s}]", .{part});
        }
    }.recv });
    defer two.deinit(gpa);
    try std.testing.expectEqualStrings("cd", two.content);
    try std.testing.expectEqualStrings("[c][d]", out.written());
    try std.testing.expectError(error.ProviderRateLimited, client.complete(gpa, &.{}, "[]"));
}

test "mock exact system expectation refuses unexpected context" {
    const gpa = std.testing.allocator;
    const expect: Expectation = .{ .system_equals = "owned fixture instructions" };
    try expect.check(gpa, &.{.{ .role = "system", .content = "owned fixture instructions" }}, "[]", false);
    try std.testing.expectError(error.MockSystemMismatch, expect.check(gpa, &.{.{ .role = "system", .content = "owned fixture instructions\n\nunexpected context" }}, "[]", false));
    try std.testing.expectError(error.MockSystemMismatch, expect.check(gpa, &.{.{ .role = "user", .content = "owned fixture instructions" }}, "[]", false));
    try std.testing.expectError(error.MockSystemMismatch, expect.check(gpa, &.{}, "[]", false));
}

test "reject duplicate calls before a valid earlier action can execute" {
    try std.testing.expectError(error.DuplicateToolCall, MockModel.loadFromJson(std.testing.allocator,
        \\[{"content":"ok"},{"tool_calls":[{"id":"foo","name":"read","arguments":{}},{"id":"foo","name":"read","arguments":{}}]}]
    ));
}
