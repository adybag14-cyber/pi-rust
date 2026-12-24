const std = @import("std");
const ai = @import("../ai/root.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const eq = std.mem.eql;

pub const Format = enum { chat, responses };

/// Isolated summary-only wire observation. No ordinary decoder/transport
/// installs it. A valid rejected body can still carry reported token usage,
/// and an invalid/absent body supplies no claim of zero cost.
pub const Observation = union(enum) { unvalidated_response, validated_envelope: ?ai.Usage };

/// Provider-reported scalar presence, before the ordinary compatibility
/// normalizer can default an unavailable/invalid cached count to zero. Only
/// an explicit cache split and total produce a legacy normalized receipt.
/// This is a numeric observation, never a bill or a pricing estimate.
pub const TotalValidity = enum { missing, consistent, inconsistent, overflow };

pub const NumericObservation = union(enum) {
    unvalidated,
    missing,
    malformed,
    reported: struct {
        input_total: u64,
        output_total: u64,
        cached_tokens: ?u64,
        total_tokens: ?u64,
        total_validity: TotalValidity,
        reasoning_tokens: ?u64,
        image_tokens: ?u64,
        normalized: ?ai.Usage,
    },
};

fn numericField(obj: Value, name: []const u8) error{MalformedSummaryUsage}!?u64 {
    const raw = obj.object.get(name) orelse return null;
    if (raw != .integer or raw.integer < 0) return error.MalformedSummaryUsage;
    return @intCast(raw.integer);
}

fn detailObject(obj: Value, name: []const u8) error{MalformedSummaryUsage}!?Value {
    const raw = obj.object.get(name) orelse return null;
    // Optional absent/null containers do not prove scalar zero. A present
    // scalar inside a valid object must actually be a nonnegative integer.
    return switch (raw) {
        .null => null,
        .object => raw,
        else => error.MalformedSummaryUsage,
    };
}

fn validateTotal(input: u64, output: u64, total: ?u64) TotalValidity {
    const sum = std.math.add(u64, input, output) catch return .overflow;
    const reported = total orelse return .missing;
    return if (sum == reported) .consistent else .inconsistent;
}

fn strictNumeric(raw: Value, format: Format) !NumericObservation {
    const chat = format == .chat;
    // Keep the isolated canonical wire format explicit. A compatibility
    // alias must not rescue or mask a malformed counter/detail in its peer.
    for (if (chat)
        [_][]const u8{ "input_tokens", "output_tokens", "input_tokens_details", "output_tokens_details" }
    else
        [_][]const u8{ "prompt_tokens", "completion_tokens", "prompt_tokens_details", "completion_tokens_details" }) |alias|
    {
        if (raw.object.contains(alias)) return error.MalformedSummaryUsage;
    }
    const input = (try numericField(raw, if (chat) "prompt_tokens" else "input_tokens")) orelse return error.MalformedSummaryUsage;
    const output = (try numericField(raw, if (chat) "completion_tokens" else "output_tokens")) orelse return error.MalformedSummaryUsage;
    const input_details = try detailObject(raw, if (chat) "prompt_tokens_details" else "input_tokens_details");
    const output_details = try detailObject(raw, if (chat) "completion_tokens_details" else "output_tokens_details");
    const cached = if (input_details) |details| try numericField(details, "cached_tokens") else null;
    const reasoning = if (output_details) |details| try numericField(details, "reasoning_tokens") else null;
    const images = if (output_details) |details| try numericField(details, "image_tokens") else null;
    const total = try numericField(raw, "total_tokens");
    if ((cached orelse 0) > input or (reasoning orelse 0) > output or (images orelse 0) > output) return error.MalformedSummaryUsage;
    // Use the established decoder only after validating every consumed
    // field, including checked aggregate arithmetic. Preserve raw numeric
    // observations even when the supplied total is inconsistent or absent,
    // but never export those observations as a normalized Usage scalar.
    const validity = validateTotal(input, output, total);
    const normalized: ?ai.Usage = if (cached != null and validity == .consistent)
        ai.Usage.parse(raw, .openai) orelse return error.MalformedSummaryUsage
    else
        null;
    return .{ .reported = .{
        .input_total = input,
        .output_total = output,
        .cached_tokens = cached,
        .total_tokens = total,
        .total_validity = validity,
        .reasoning_tokens = reasoning,
        .image_tokens = images,
        .normalized = normalized,
    } };
}

fn numericObservation(raw: ?Value, format: Format) NumericObservation {
    const value = raw orelse return .missing;
    if (value == .null) return .missing;
    if (value != .object) return .malformed;
    return strictNumeric(value, format) catch .malformed;
}

/// Conservative text-only policy is independent of a complete numeric
/// receipt. A canonical, explicitly positive integer image counter is
/// evidence of image output even if another usage detail is absent or
/// malformed. Never let compatibility defaults or receipt suppression
/// erase that evidence; this does not make an incomplete usage known.
fn knownPositiveImageOutput(raw: ?Value, format: Format) bool {
    const obj = raw orelse return false;
    if (obj != .object) return false;
    const details = (detailObject(obj, if (format == .chat) "completion_tokens_details" else "output_tokens_details") catch return false) orelse return false;
    const count = (numericField(details, "image_tokens") catch return false) orelse return false;
    return count > 0;
}

const Decision = struct {
    refused: bool = false,
    truncated: bool = false,
    non_text: bool = false,
    stopped: bool = false,

    fn check(self: Decision) !void {
        if (self.refused) return error.SummaryProviderRefused;
        if (self.truncated) return error.OutputTruncated;
        if (self.non_text) return error.NonTextSummaryResponse;
        if (self.stopped) return error.ProviderStopped;
    }
};

fn requiredText(obj: Value, key: []const u8) ![]const u8 {
    if (obj != .object) return error.InvalidResponse;
    const item = obj.object.get(key) orelse return error.InvalidResponse;
    if (item != .string) return error.InvalidResponse;
    return item.string;
}

fn refusalField(obj: Value) !bool {
    if (obj != .object) return error.InvalidResponse;
    const item = obj.object.get("refusal") orelse return false;
    return switch (item) {
        .null => false,
        .string => true, // even an empty refusal must not be saved as a summary
        else => return error.InvalidResponse,
    };
}

fn inspectParts(parts: []const Value, format: Format, decision: *Decision) !void {
    for (parts) |part| {
        const kind = try requiredText(part, "type");
        if (try refusalField(part)) decision.refused = true;
        if (eq(u8, kind, "refusal")) {
            decision.refused = true;
        } else if (eq(u8, kind, "output_text") or (format == .chat and eq(u8, kind, "text"))) {
            _ = try requiredText(part, "text");
        } else {
            decision.non_text = true;
        }
    }
}

fn inspectChat(root: Value) !Decision {
    const choices = root.object.get("choices") orelse return error.InvalidResponse;
    if (choices != .array or choices.array.items.len != 1) return error.InvalidResponse;
    const choice = choices.array.items[0];
    if (!ai.wire.chatChoiceZero(choice)) return error.InvalidResponse;
    const message = choice.object.get("message") orelse return error.InvalidResponse;
    if (!eq(u8, try requiredText(message, "role"), "assistant")) return error.InvalidResponse;
    const finish = try requiredText(choice, "finish_reason");
    const root_refused = try refusalField(root);
    const choice_refused = try refusalField(choice);
    const message_refused = try refusalField(message);
    var decision: Decision = .{
        .refused = root_refused or choice_refused or message_refused,
        .truncated = eq(u8, finish, "length"),
        .non_text = eq(u8, finish, "tool_calls"),
        .stopped = !eq(u8, finish, "stop") and !eq(u8, finish, "length") and !eq(u8, finish, "tool_calls"),
    };
    if (message.object.get("content")) |content| switch (content) {
        .null, .string => {},
        .array => |parts| try inspectParts(parts.items, .chat, &decision),
        else => return error.InvalidResponse,
    };
    if (message.object.get("tool_calls")) |calls| switch (calls) {
        .null => {},
        .array => |items| if (items.items.len != 0) {
            decision.non_text = true;
        },
        else => return error.InvalidResponse,
    };
    return decision;
}

fn inspectResponses(root: Value) !Decision {
    const status = try requiredText(root, "status");
    const output = root.object.get("output") orelse return error.InvalidResponse;
    if (output != .array) return error.InvalidResponse;
    var decision: Decision = .{ .refused = try refusalField(root), .truncated = eq(u8, status, "incomplete"), .stopped = !eq(u8, status, "completed") and !eq(u8, status, "incomplete") };
    for (output.array.items) |item| {
        const kind = try requiredText(item, "type");
        if (eq(u8, kind, "message")) {
            if (!eq(u8, try requiredText(item, "role"), "assistant")) return error.InvalidResponse;
            const message_status = try requiredText(item, "status");
            if (eq(u8, message_status, "incomplete")) {
                decision.truncated = true;
            } else if (!eq(u8, message_status, "completed")) {
                decision.stopped = true;
            }
            if (try refusalField(item)) decision.refused = true;
            const parts = item.object.get("content") orelse return error.InvalidResponse;
            if (parts != .array) return error.InvalidResponse;
            try inspectParts(parts.array.items, .responses, &decision);
        } else if (!eq(u8, kind, "reasoning")) {
            // Reasoning metadata is inert and never projected as text by the
            // existing decoder. All actual tools/other items are refused.
            decision.non_text = true;
        }
    }
    return decision;
}

pub const Decoder = struct {
    used: bool = false,
    observed: Observation = .unvalidated_response,
    numeric: NumericObservation = .unvalidated,

    /// A single explicitly supplied offline body. Read usage only after the
    /// strict summary shape is structurally valid, before refusal/truncation
    /// can discard it. Invoke existing ordinary decoders only for admissible
    /// text; their ordinary refusal/compatibility behavior is unchanged.
    pub fn decode(self: *Decoder, a: Allocator, format: Format, raw: []const u8) !ai.ModelResponse {
        if (self.used) return error.SummaryDecoderAlreadyUsed;
        self.used = true;
        if (raw.len > ai.transport.max_response_bytes) return error.SummaryWireLimit;
        try ai.wire.checkJson(a, raw);
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const root = try std.json.parseFromSliceLeaky(Value, scratch.allocator(), raw, .{});
        try ai.wire.checkEnvelope(root);
        const decision = try switch (format) {
            .chat => inspectChat(root),
            .responses => inspectResponses(root),
        };
        const raw_usage = root.object.get("usage");
        self.numeric = numericObservation(raw_usage, format);
        self.observed = .{ .validated_envelope = if (self.numeric == .reported) self.numeric.reported.normalized else null };
        try decision.check();
        // Refusal and truncation retain precedence. Independent of whether
        // usage can be normalized, known image output is not a summary.
        if (knownPositiveImageOutput(raw_usage, format)) return error.NonTextSummaryResponse;
        var result = try switch (format) {
            .chat => ai.openai.parseOpenAIResponse(a, raw),
            .responses => ai.responses.parseResponse(a, raw),
        };
        errdefer result.deinit(a);
        if (result.tool_calls.len != 0) return error.NonTextSummaryResponse;
        // The ordinary decoder remains compatible; only this isolated
        // summary result suppresses the unproven defaulted Usage scalar.
        result.usage = self.observed.validated_envelope;
        return result;
    }
};

const Fixture = struct {
    format: Format,
    raw: []const u8,
    summary_error: ?anyerror = null,
    ordinary_text: ?[]const u8 = null,
    ordinary_error: ?anyerror = null,
    known_usage: bool = true,
    validated: bool = true,
};
const chat_usage = ",\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":3},\"completion_tokens_details\":{\"reasoning_tokens\":1}}}";
const responses_usage = ",\"usage\":{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16,\"input_tokens_details\":{\"cached_tokens\":3},\"output_tokens_details\":{\"reasoning_tokens\":1}}}";
const fixtures = [_]Fixture{
    .{
        .format = .chat,
        .raw = "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":null,\"refusal\":\"fictional refusal marker\"}}]" ++ chat_usage,
        .summary_error = error.SummaryProviderRefused,
        .ordinary_text = "fictional refusal marker",
    },
    .{
        .format = .chat,
        .raw = "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"fictional mixed text\",\"refusal\":\"fictional refusal marker\"}}]" ++ chat_usage,
        .summary_error = error.SummaryProviderRefused,
        .ordinary_text = "fictional mixed text\nfictional refusal marker",
    },
    .{
        .format = .chat,
        .raw = "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"fictional mixed text\"},{\"type\":\"refusal\",\"refusal\":\"fictional refusal marker\"}]}}]" ++ chat_usage,
        .summary_error = error.SummaryProviderRefused,
        .ordinary_text = "fictional mixed text",
    },
    .{
        .format = .chat,
        .raw = "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"fictional mixed text\",\"refusal\":\"\"}}]}",
        .summary_error = error.SummaryProviderRefused,
        .ordinary_text = "fictional mixed text",
        .known_usage = false,
    },
    .{
        .format = .chat,
        .raw = "{\"choices\":[{\"index\":0,\"finish_reason\":\"length\",\"message\":{\"role\":\"assistant\",\"content\":\"fictional partial text\"}}]" ++ chat_usage,
        .summary_error = error.OutputTruncated,
        .ordinary_error = error.OutputTruncated,
    },
    .{
        .format = .responses,
        .raw = "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"refusal\",\"refusal\":\"fictional refusal marker\"}]}]" ++ responses_usage,
        .summary_error = error.SummaryProviderRefused,
        .ordinary_text = "fictional refusal marker",
    },
    .{
        .format = .responses,
        .raw = "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"fictional mixed text\"},{\"type\":\"refusal\",\"refusal\":\"fictional refusal marker\"}]}]" ++ responses_usage,
        .summary_error = error.SummaryProviderRefused,
        .ordinary_text = "fictional mixed text\nfictional refusal marker",
    },
    .{
        .format = .responses,
        .raw = "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"fictional mixed text\"},{\"type\":\"refusal\",\"refusal\":\"\"}]}]}",
        .summary_error = error.SummaryProviderRefused,
        .ordinary_text = "fictional mixed text",
        .known_usage = false,
    },
    .{
        .format = .responses,
        .raw = "{\"status\":\"incomplete\",\"output\":[]" ++ responses_usage,
        .summary_error = error.OutputTruncated,
        .ordinary_error = error.OutputTruncated,
    },
    .{
        .format = .responses,
        .raw = "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"incomplete\",\"content\":[{\"type\":\"output_text\",\"text\":\"fictional partial text\"}]}]" ++ responses_usage,
        .summary_error = error.OutputTruncated,
        .ordinary_error = error.OutputTruncated,
    },
    .{
        .format = .chat,
        .raw = "{\"error\":{\"message\":\"fictional rejected envelope\"}" ++ chat_usage,
        .summary_error = error.ProviderStopped,
        .ordinary_error = error.ProviderStopped,
        .known_usage = false,
        .validated = false,
    },
    .{
        .format = .responses,
        .raw = "{\"error\":{\"message\":\"fictional rejected envelope\"}" ++ responses_usage,
        .summary_error = error.ProviderStopped,
        .ordinary_error = error.ProviderStopped,
        .known_usage = false,
        .validated = false,
    },
    .{
        .format = .chat,
        .raw = "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"fictional permitted summary\",\"refusal\":null}}]" ++ chat_usage,
        .ordinary_text = "fictional permitted summary",
    },
    .{
        .format = .responses,
        .raw = "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"fictional permitted summary\"}]}]" ++ responses_usage,
        .ordinary_text = "fictional permitted summary",
    },
};

fn expectObservation(observed: Observation, fixture: Fixture) !void {
    const t = std.testing;
    if (!fixture.validated) return t.expect(observed == .unvalidated_response);
    try t.expect(observed == .validated_envelope);
    if (!fixture.known_usage) return t.expect(observed.validated_envelope == null);
    const usage = observed.validated_envelope.?;
    try t.expectEqual(@as(u64, 9), usage.input);
    try t.expectEqual(@as(u64, 4), usage.output);
    try t.expectEqual(@as(u64, 3), usage.cacheRead);
    try t.expectEqual(@as(u64, 16), usage.totalTokens);
    try t.expectEqual(@as(?u64, 1), usage.reasoning);
    try t.expect(usage.cost == null); // Known usage is not a known bill.
}

test "isolated summary wire decoders withhold Chat and Responses refusals and truncation while retaining observed usage" {
    const t = std.testing;
    const a = t.allocator;
    for (fixtures) |fixture| {
        // Compatibility control, kept entirely separate from summary routing.
        const ordinary = switch (fixture.format) {
            .chat => ai.openai.parseOpenAIResponse(a, fixture.raw),
            .responses => ai.responses.parseResponse(a, fixture.raw),
        };
        if (fixture.ordinary_error) |cause| {
            try t.expectError(cause, ordinary);
        } else {
            var plain = try ordinary;
            defer plain.deinit(a);
            try t.expectEqualStrings(fixture.ordinary_text.?, plain.content);
        }
        var decoder: Decoder = .{};
        const result = decoder.decode(a, fixture.format, fixture.raw);
        if (fixture.summary_error) |cause| {
            try t.expectError(cause, result);
        } else {
            var plain = try result;
            defer plain.deinit(a);
            try t.expectEqualStrings("fictional permitted summary", plain.content);
            try t.expectEqual(@as(usize, 0), plain.tool_calls.len);
            try t.expect(plain.usage != null and plain.usage.?.cost == null);
            try t.expect(std.meta.eql(plain.usage.?, decoder.observed.validated_envelope.?));
        }
        try expectObservation(decoder.observed, fixture);
        try t.expectError(error.SummaryDecoderAlreadyUsed, decoder.decode(a, fixture.format, fixture.raw));
        try expectObservation(decoder.observed, fixture);
    }
}

const FictionalWireClient = struct {
    fixture: Fixture,
    purpose: @import("summary_provider.zig").Purpose,
    decoder: Decoder = .{},
    calls: usize = 0,

    fn complete(ctx: *anyopaque, a: Allocator, messages: []const ai.ChatMessage, tools: []const u8) !ai.ModelResponse {
        const self: *FictionalWireClient = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        const t = std.testing;
        try t.expectEqualStrings("[]", tools);
        try t.expectEqual(@as(usize, 2), messages.len);
        try t.expectEqualStrings("system", messages[0].role);
        try t.expectEqualStrings("user", messages[1].role);
        const request = try std.json.parseFromSlice(Value, a, messages[1].content, .{});
        defer request.deinit();
        try t.expectEqualStrings(@tagName(self.purpose), request.value.object.get("purpose").?.string);
        return self.decoder.decode(a, self.fixture.format, self.fixture.raw);
    }
};

fn expectRejectedFrames(a: Allocator, bytes: []const u8, why: anyerror) !void {
    const t = std.testing;
    var frames: [3]Value = undefined;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var count: usize = 0;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (count == frames.len) return error.UnexpectedTypedFrame;
        frames[count] = try std.json.parseFromSliceLeaky(Value, scratch.allocator(), line, .{});
        count += 1;
    }
    try t.expectEqual(frames.len, count);
    try t.expectEqualStrings("compaction_start", try requiredText(frames[0], "type"));
    try t.expectEqualStrings("compaction_end", try requiredText(frames[1], "type"));
    try t.expectEqualStrings(@errorName(why), try requiredText(frames[1], "errorMessage"));
    try t.expect(!frames[1].object.contains("result") and !frames[1].object.get("willRetry").?.bool);
    try t.expectEqualStrings("response", try requiredText(frames[2], "type"));
    try t.expectEqualStrings(@errorName(why), try requiredText(frames[2], "error"));
    try t.expect(!frames[2].object.get("success").?.bool and !frames[2].object.contains("data"));
    for ([_][]const u8{ "fictional refusal marker", "fictional mixed text", "fictional partial text" }) |forbidden| {
        try t.expect(std.mem.indexOf(u8, bytes, forbidden) == null);
    }
}

fn expectDrafts(queue: *@import("inbox.zig").Inbox, a: Allocator, revision: u64) !void {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const snap = try queue.snapshot(scratch.allocator(), false);
    try t.expectEqual(@as(usize, 1), snap.steering.len);
    try t.expectEqual(@as(usize, 1), snap.followUp.len);
    try t.expectEqualStrings("fictional pending steering", snap.steering[0]);
    try t.expectEqualStrings("fictional pending follow-up", snap.followUp[0]);
    try t.expectEqual(revision, queue.inspect(null).?.revision);
    try t.expect(!queue.busy());
}

test "isolated rejected summary bodies never save RPC or branch text and preserve pending drafts and original accounting" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    const session = @import("session.zig");
    const rpc = @import("../coding_agent/rpc.zig");
    const live_state = @import("../coding_agent/live_state.zig");
    const branch = @import("../coding_agent/branch_preview.zig");
    const summary_model = @import("summary_model.zig");
    const Ordinary = struct {
        calls: usize = 0,
        fn complete(ctx: *anyopaque, _: Allocator, _: []const ai.ChatMessage, _: []const u8) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            return error.UnexpectedOrdinaryModelCall;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var store = try session.Store.open(a, io, dir, dir, .{});
    defer store.deinit();
    const common = try store.session.appendMessage(null, "user", "fictional shared question", null, null);
    const target = try store.session.appendMessage(common, "assistant", "fictional other branch", null, null);
    const target_id = try a.dupe(u8, target);
    defer a.free(target_id);
    var parent = common;
    for (0..4) |_| {
        parent = try store.session.append(.{ .id = "", .parent_id = parent, .role = "assistant", .content = "fictional historical answer", .usage = .{ .input = 6, .output = 2 } });
        parent = try store.session.appendMessage(parent, "user", "fictional historical question", null, null);
    }
    _ = try store.session.append(.{ .id = "", .parent_id = parent, .role = "assistant", .content = "fictional final historical answer", .usage = .{ .input = 3, .output = 1 } });
    try store.save(io);
    const path = try a.dupe(u8, store.path.?);
    defer a.free(path);
    const tip = try a.dupe(u8, store.session.lastEntryId().?);
    defer a.free(tip);
    const original_count = store.session.entries.items.len;
    const original_usage = store.session.usageTotals();
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
    defer a.free(raw);
    const memory = try store.session.toJsonl(a);
    defer a.free(memory);
    var cfg = @import("loop.zig").AgentConfig{ .system_prompt = "", .tool_filter = .{ .no_tools = true } };
    var owned_system: ?[]u8 = null;
    var owned_context: ?[]u8 = null;
    var model: ?[]const u8 = null;
    var model_owned = false;
    var live: live_state.LiveState = .{
        .gpa = a,
        .io = io,
        .cwd = dir,
        .agent_dir = null,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &model,
        .model_display_owned = &model_owned,
    };
    var ordinary: Ordinary = .{};
    var captured: std.Io.Writer.Allocating = .init(a);
    defer captured.deinit();
    var server: rpc.Server = .{
        .live = &live,
        .store = &store,
        .client = .{ .ptr = &ordinary, .completeFn = Ordinary.complete },
        .provider = "fictional-disabled",
        .test_request_output = &captured.writer,
        .queue = .{ .gpa = a, .io = io },
    };
    defer server.deinit();
    try server.queue.push(.steer, "fictional pending steering", false);
    try server.queue.push(.followUp, "fictional pending follow-up", false);
    const revision = server.queue.inspect(null).?.revision;
    const branch_options: branch.GenerationOptions = .{ .policy = .{}, .context_window = 32_768, .custom_instructions = "fictional branch focus" };
    const command = "{\"id\":\"fixture\",\"type\":\"compact\",\"summaryStrategy\":\"provider\",\"customInstructions\":\"fictional compact focus\"}";
    for (fixtures) |fixture| {
        const cause = fixture.summary_error orelse continue;
        var fake: FictionalWireClient = .{ .fixture = fixture, .purpose = .compaction };
        var adapter: summary_model.Adapter = .{ .allocator = a, .client = .{ .ptr = &fake, .completeFn = FictionalWireClient.complete } };
        server.compaction_summary_provider = adapter.provider();
        captured.clearRetainingCapacity();
        try t.expect(try server.line(command));
        server.compaction_summary_provider = null;
        try expectRejectedFrames(a, captured.written(), cause);
        try t.expectEqual(@as(usize, 1), fake.calls);
        // The generic model error is unknown, but the independent validated
        // raw-envelope observation remains available for a future receipt.
        try t.expect(adapter.observation() == .client_invoked_response_unknown);
        try expectObservation(fake.decoder.observed, fixture);
        try expectDrafts(&server.queue, a, revision);
        const after_rpc = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
        defer a.free(after_rpc);
        try t.expectEqualStrings(raw, after_rpc);

        fake = .{ .fixture = fixture, .purpose = .branch };
        adapter = .{ .allocator = a, .client = .{ .ptr = &fake, .completeFn = FictionalWireClient.complete } };
        try t.expectError(cause, branch.generateAndSelect(&store, io, target_id, branch_options, adapter.provider()));
        try t.expectEqual(@as(usize, 1), fake.calls);
        try expectObservation(fake.decoder.observed, fixture);
        try t.expect(adapter.observation() == .client_invoked_response_unknown);
        const after_branch = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
        defer a.free(after_branch);
        try t.expectEqualStrings(raw, after_branch);
        const after_memory = try store.session.toJsonl(a);
        defer a.free(after_memory);
        try t.expectEqualStrings(memory, after_memory);
        try t.expectEqualStrings(tip, store.session.lastEntryId().?);
        try t.expectEqual(original_count, store.session.entries.items.len);
        try t.expect(std.meta.eql(original_usage, store.session.usageTotals()));
        try expectDrafts(&server.queue, a, revision);
    }
    try t.expectEqual(@as(usize, 0), ordinary.calls);
    // Positive control: an admissible fictional completed text still follows
    // the existing generated compaction transaction; this is not blanket denial.
    const accepted = fixtures[fixtures.len - 2];
    var good: FictionalWireClient = .{ .fixture = accepted, .purpose = .compaction };
    var adapter: summary_model.Adapter = .{ .allocator = a, .client = .{ .ptr = &good, .completeFn = FictionalWireClient.complete } };
    server.compaction_summary_provider = adapter.provider();
    captured.clearRetainingCapacity();
    try t.expect(try server.line(command));
    server.compaction_summary_provider = null;
    try t.expectEqual(@as(usize, 1), good.calls);
    try expectObservation(good.decoder.observed, accepted);
    try t.expect(adapter.observation() == .response_observed);
    try t.expect(std.meta.eql(good.decoder.observed.validated_envelope.?, adapter.observation().response_observed.usage.?));
    var reopened = try session.Session.load(a, io, path);
    defer reopened.deinit();
    const rows = try reopened.branchEntries(a);
    defer a.free(rows);
    try t.expectEqual(@as(usize, 7), rows.len);
    try t.expectEqual(.summary, rows[0].kind);
    try t.expect(std.mem.endsWith(u8, rows[0].content, "fictional permitted summary"));
    try t.expectEqual(original_count + 7, reopened.entries.items.len);
    try t.expect(std.meta.eql(original_usage, reopened.usageTotals()));
    try expectDrafts(&server.queue, a, revision);
    try t.expectEqual(@as(usize, 0), ordinary.calls);
}

fn usageFixtureBody(a: Allocator, format: Format, usage: ?[]const u8, refusal: bool) ![]u8 {
    const base = switch (format) {
        .chat => if (refusal)
            "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"fictional mixed text\",\"refusal\":\"fictional refusal marker\"}}]"
        else
            "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"fictional permitted summary\"}}]",
        .responses => if (refusal)
            "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"fictional mixed text\"},{\"type\":\"refusal\",\"refusal\":\"fictional refusal marker\"}]}]"
        else
            "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"fictional permitted summary\"}]}]",
    };
    return if (usage) |value| std.mem.concat(a, u8, &.{ base, ",\"usage\":", value, "}" }) else std.mem.concat(a, u8, &.{ base, "}" });
}

const chat_bad_cache = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":\"malformed\"}}";
const responses_bad_cache = "{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16,\"input_tokens_details\":{\"cached_tokens\":\"malformed\"}}";

test "summary numeric observations preserve explicit cached zero, omitted details and malformed counts" {
    const t = std.testing;
    const a = t.allocator;
    const Case = struct {
        chat: ?[]const u8,
        responses: ?[]const u8,
        expected: enum { missing, malformed, reported },
        cache: ?u64 = null,
        total: ?u64 = null,
        reasoning: ?u64 = null,
        images: ?u64 = null,
        normalized: bool = false,
        ordinary_cache: ?u64 = null,
    };
    const cases = [_]Case{
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":0},\"completion_tokens_details\":{\"reasoning_tokens\":0,\"image_tokens\":0}}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens_details\":{\"reasoning_tokens\":0,\"image_tokens\":0}}",
            .expected = .reported,
            .cache = 0,
            .total = 16,
            .reasoning = 0,
            .images = 0,
            .normalized = true,
            .ordinary_cache = 0,
        },
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":3}}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16,\"input_tokens_details\":{\"cached_tokens\":3}}",
            .expected = .reported,
            .cache = 3,
            .total = 16,
            .normalized = true,
            .ordinary_cache = 3,
        },
        .{ .chat = null, .responses = null, .expected = .missing },
        .{ .chat = "null", .responses = "null", .expected = .missing },
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16}",
            .expected = .reported,
            .total = 16,
            .ordinary_cache = 0,
        },
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{}}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16,\"input_tokens_details\":{}}",
            .expected = .reported,
            .total = 16,
            .ordinary_cache = 0,
        },
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":null}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16,\"input_tokens_details\":null}",
            .expected = .reported,
            .total = 16,
            .ordinary_cache = 0,
        },
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"prompt_tokens_details\":{\"cached_tokens\":0}}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"input_tokens_details\":{\"cached_tokens\":0}}",
            .expected = .reported,
            .cache = 0,
            .ordinary_cache = 0,
        },
        .{ .chat = chat_bad_cache, .responses = responses_bad_cache, .expected = .malformed, .ordinary_cache = 0 },
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":-1}}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16,\"input_tokens_details\":{\"cached_tokens\":-1}}",
            .expected = .malformed,
            .ordinary_cache = 0,
        },
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":0.5}}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16,\"input_tokens_details\":{\"cached_tokens\":0.5}}",
            .expected = .malformed,
            .ordinary_cache = 0,
        },
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":null}}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16,\"input_tokens_details\":{\"cached_tokens\":null}}",
            .expected = .malformed,
            .ordinary_cache = 0,
        },
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":[]}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16,\"input_tokens_details\":[]}",
            .expected = .malformed,
            .ordinary_cache = 0,
        },
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":13}}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16,\"input_tokens_details\":{\"cached_tokens\":13}}",
            .expected = .malformed,
        },
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":0},\"completion_tokens_details\":{\"reasoning_tokens\":\"oops\"}}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens_details\":{\"reasoning_tokens\":\"oops\"}}",
            .expected = .malformed,
            .ordinary_cache = 0,
        },
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":\"16\",\"prompt_tokens_details\":{\"cached_tokens\":0}}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":\"16\",\"input_tokens_details\":{\"cached_tokens\":0}}",
            .expected = .malformed,
            .ordinary_cache = 0,
        },
        .{
            .chat = "{\"prompt_tokens\":12,\"input_tokens\":\"bad-alias\",\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":0}}",
            .responses = "{\"input_tokens\":12,\"prompt_tokens\":\"bad-alias\",\"output_tokens\":4,\"total_tokens\":16,\"input_tokens_details\":{\"cached_tokens\":0}}",
            .expected = .malformed,
            .ordinary_cache = 0,
        },
        .{ .chat = "\"not-usage\"", .responses = "\"not-usage\"", .expected = .malformed },
    };
    for (cases) |case| {
        for ([_]Format{ .chat, .responses }, [_]?[]const u8{ case.chat, case.responses }) |format, usage| {
            const raw = try usageFixtureBody(a, format, usage, false);
            defer a.free(raw);
            var ordinary = try switch (format) {
                .chat => ai.openai.parseOpenAIResponse(a, raw),
                .responses => ai.responses.parseResponse(a, raw),
            };
            defer ordinary.deinit(a);
            try t.expectEqualStrings("fictional permitted summary", ordinary.content);
            if (case.ordinary_cache) |old| {
                try t.expectEqual(old, ordinary.usage.?.cacheRead);
                try t.expect(ordinary.usage.?.cost == null);
            } else try t.expect(ordinary.usage == null);
            var decoder: Decoder = .{};
            var isolated = try decoder.decode(a, format, raw);
            defer isolated.deinit(a);
            try t.expectEqualStrings(ordinary.content, isolated.content);
            try t.expect(decoder.observed == .validated_envelope);
            switch (case.expected) {
                .missing => try t.expect(decoder.numeric == .missing),
                .malformed => try t.expect(decoder.numeric == .malformed),
                .reported => {
                    try t.expect(decoder.numeric == .reported);
                    const reported = decoder.numeric.reported;
                    try t.expectEqual(@as(u64, 12), reported.input_total);
                    try t.expectEqual(@as(u64, 4), reported.output_total);
                    try t.expectEqual(case.cache, reported.cached_tokens);
                    try t.expectEqual(case.total, reported.total_tokens);
                    try t.expectEqual(case.reasoning, reported.reasoning_tokens);
                    try t.expectEqual(case.images, reported.image_tokens);
                    try t.expectEqual(case.normalized, reported.normalized != null);
                },
            }
            try t.expectEqual(case.normalized, isolated.usage != null);
            try t.expect(std.meta.eql(isolated.usage, decoder.observed.validated_envelope));
            if (isolated.usage) |known| {
                try t.expectEqual(case.cache.?, known.cacheRead);
                try t.expectEqual(case.total.?, known.totalTokens);
                try t.expectEqual(@as(u64, 12) - case.cache.?, known.input);
                try t.expect(known.cost == null);
            }
        }
    }
}

test "summary adapter and refused envelopes do not propagate malformed cached counts as zero usage" {
    const t = std.testing;
    const a = t.allocator;
    const summary = @import("summary_provider.zig");
    const summary_model = @import("summary_model.zig");
    const request: summary.Request = .{ .purpose = .compaction, .rows = &.{.{ .role = "user", .text = "fictional request" }}, .custom_instructions = "" };
    for ([_]Format{ .chat, .responses }, [_][]const u8{ chat_bad_cache, responses_bad_cache }) |format, usage| {
        const raw = try usageFixtureBody(a, format, usage, false);
        defer a.free(raw);
        const malformed_refusal = try usageFixtureBody(a, format, usage, true);
        defer a.free(malformed_refusal);
        var fake: FictionalWireClient = .{ .fixture = .{ .format = format, .raw = raw }, .purpose = .compaction };
        var adapter: summary_model.Adapter = .{ .allocator = a, .client = .{ .ptr = &fake, .completeFn = FictionalWireClient.complete } };
        var output: [128]u8 = undefined;
        try t.expectEqualStrings("fictional permitted summary", try adapter.provider().generate(request, &output));
        try t.expectEqual(@as(usize, 1), fake.calls);
        try t.expect(fake.decoder.numeric == .malformed);
        try t.expect(adapter.observation() == .response_observed and adapter.observation().response_observed.usage == null);
        fake = .{ .fixture = .{ .format = format, .raw = malformed_refusal }, .purpose = .compaction };
        adapter = .{ .allocator = a, .client = .{ .ptr = &fake, .completeFn = FictionalWireClient.complete } };
        try t.expectError(error.SummaryProviderRefused, adapter.provider().generate(request, &output));
        try t.expectEqual(@as(usize, 1), fake.calls);
        try t.expect(fake.decoder.numeric == .malformed);
        try t.expect(fake.decoder.observed == .validated_envelope and fake.decoder.observed.validated_envelope == null);
        try t.expect(adapter.observation() == .client_invoked_response_unknown);
        for (output) |byte| try t.expectEqual(@as(u8, 0), byte);
    }
}

test "summary decoder rejects positive image usage independently of normalized receipt" {
    const t = std.testing;
    const a = t.allocator;
    const Case = struct {
        chat: []const u8,
        responses: []const u8,
        image: ?u64,
        normalized: bool = false,
        malformed: bool = false,
    };
    const cases = [_]Case{
        // Full receipt, missing cache, missing total, and both missing.
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":0},\"completion_tokens_details\":{\"image_tokens\":2}}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens_details\":{\"image_tokens\":2}}",
            .image = 2,
            .normalized = true,
        },
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"completion_tokens_details\":{\"image_tokens\":2}}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16,\"output_tokens_details\":{\"image_tokens\":2}}",
            .image = 2,
        },
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"prompt_tokens_details\":{\"cached_tokens\":0},\"completion_tokens_details\":{\"image_tokens\":2}}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens_details\":{\"image_tokens\":2}}",
            .image = 2,
        },
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"completion_tokens_details\":{\"image_tokens\":2}}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"output_tokens_details\":{\"image_tokens\":2}}",
            .image = 2,
        },
        // A malformed neighboring cache count must not erase the explicit
        // positive image indication or manufacture a normalized receipt.
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":\"bad\"},\"completion_tokens_details\":{\"image_tokens\":2}}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16,\"input_tokens_details\":{\"cached_tokens\":\"bad\"},\"output_tokens_details\":{\"image_tokens\":2}}",
            .image = 2,
            .malformed = true,
        },
        // Zero or omitted image details do not constitute known image
        // output. Neither establishes a complete receipt or known charge.
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"completion_tokens_details\":{\"image_tokens\":0}}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"output_tokens_details\":{\"image_tokens\":0}}",
            .image = 0,
        },
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4}",
            .image = null,
        },
    };
    for (cases) |case| {
        for ([_]Format{ .chat, .responses }, [_][]const u8{ case.chat, case.responses }) |format, usage| {
            const raw = try usageFixtureBody(a, format, usage, false);
            defer a.free(raw);
            var ordinary = try switch (format) {
                .chat => ai.openai.parseOpenAIResponse(a, raw),
                .responses => ai.responses.parseResponse(a, raw),
            };
            defer ordinary.deinit(a);
            try t.expectEqualStrings("fictional permitted summary", ordinary.content);
            try t.expectEqual(case.image, ordinary.usage.?.imageOutput);
            try t.expect(ordinary.usage.?.cost == null);

            var decoder: Decoder = .{};
            if ((case.image orelse 0) > 0) {
                try t.expectError(error.NonTextSummaryResponse, decoder.decode(a, format, raw));
            } else {
                var result = try decoder.decode(a, format, raw);
                defer result.deinit(a);
                try t.expectEqualStrings(ordinary.content, result.content);
                try t.expect(result.usage == null);
            }
            try t.expect(decoder.observed == .validated_envelope);
            try t.expectEqual(case.normalized, decoder.observed.validated_envelope != null);
            if (case.malformed) {
                try t.expect(decoder.numeric == .malformed);
            } else {
                try t.expect(decoder.numeric == .reported);
                try t.expectEqual(case.image, decoder.numeric.reported.image_tokens);
                try t.expectEqual(case.normalized, decoder.numeric.reported.normalized != null);
            }
            if (decoder.observed.validated_envelope) |known| {
                try t.expectEqual(case.image, known.imageOutput);
                try t.expect(known.cost == null);
            }
        }
    }
}

test "summary adapter withholds image text with incomplete usage and preserves refusal priority" {
    const t = std.testing;
    const a = t.allocator;
    const summary = @import("summary_provider.zig");
    const summary_model = @import("summary_model.zig");
    const request: summary.Request = .{ .purpose = .branch, .rows = &.{.{ .role = "user", .text = "fictional request" }}, .custom_instructions = "" };
    const chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"completion_tokens_details\":{\"image_tokens\":2}}";
    const responses = "{\"input_tokens\":12,\"output_tokens\":4,\"output_tokens_details\":{\"image_tokens\":2}}";
    for ([_]Format{ .chat, .responses }, [_][]const u8{ chat, responses }) |format, usage| {
        for ([_]bool{ false, true }) |refusal| {
            const raw = try usageFixtureBody(a, format, usage, refusal);
            defer a.free(raw);
            var fake: FictionalWireClient = .{ .fixture = .{ .format = format, .raw = raw }, .purpose = .branch };
            var adapter: summary_model.Adapter = .{ .allocator = a, .client = .{ .ptr = &fake, .completeFn = FictionalWireClient.complete } };
            var output: [128]u8 = [_]u8{0xff} ** 128;
            const cause = if (refusal) error.SummaryProviderRefused else error.NonTextSummaryResponse;
            try t.expectError(cause, adapter.provider().generate(request, &output));
            try t.expectEqual(@as(usize, 1), fake.calls);
            try t.expect(fake.decoder.numeric == .reported);
            try t.expectEqual(@as(?u64, 2), fake.decoder.numeric.reported.image_tokens);
            try t.expect(fake.decoder.numeric.reported.cached_tokens == null);
            try t.expect(fake.decoder.numeric.reported.total_tokens == null);
            try t.expect(fake.decoder.numeric.reported.normalized == null);
            try t.expect(fake.decoder.observed == .validated_envelope and fake.decoder.observed.validated_envelope == null);
            try t.expect(adapter.observation() == .client_invoked_response_unknown);
            for (output) |byte| try t.expectEqual(@as(u8, 0), byte);
        }
    }
}

test "summary numeric totals preserve raw inconsistency and refuse normalization on checked overflow" {
    const t = std.testing;
    const a = t.allocator;
    // The wire parser currently accepts signed JSON integers only. Exercise
    // the u64 arithmetic guard directly too, without saturating or wrapping.
    try t.expectEqual(TotalValidity.overflow, validateTotal(std.math.maxInt(u64), 1, 0));
    try t.expectEqual(TotalValidity.overflow, validateTotal(std.math.maxInt(u64), 1, null));
    try t.expectEqual(TotalValidity.consistent, validateTotal(std.math.maxInt(u64), 0, std.math.maxInt(u64)));
    try t.expectEqual(TotalValidity.missing, validateTotal(12, 4, null));
    try t.expectEqual(TotalValidity.consistent, validateTotal(0, 0, 0));
    const Case = struct { chat: []const u8, responses: []const u8, input: u64, output: u64, total: u64 };
    const cases = [_]Case{
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":0,\"prompt_tokens_details\":{\"cached_tokens\":0}}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":0,\"input_tokens_details\":{\"cached_tokens\":0}}",
            .input = 12,
            .output = 4,
            .total = 0,
        },
        .{
            .chat = "{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":999,\"prompt_tokens_details\":{\"cached_tokens\":0}}",
            .responses = "{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":999,\"input_tokens_details\":{\"cached_tokens\":0}}",
            .input = 12,
            .output = 4,
            .total = 999,
        },
        .{
            .chat = "{\"prompt_tokens\":9223372036854775807,\"completion_tokens\":9223372036854775807,\"total_tokens\":9223372036854775807,\"prompt_tokens_details\":{\"cached_tokens\":0}}",
            .responses = "{\"input_tokens\":9223372036854775807,\"output_tokens\":9223372036854775807,\"total_tokens\":9223372036854775807,\"input_tokens_details\":{\"cached_tokens\":0}}",
            .input = std.math.maxInt(i64),
            .output = std.math.maxInt(i64),
            .total = std.math.maxInt(i64),
        },
    };
    for (cases) |case| {
        for ([_]Format{ .chat, .responses }, [_][]const u8{ case.chat, case.responses }) |format, usage| {
            const raw = try usageFixtureBody(a, format, usage, false);
            defer a.free(raw);
            var ordinary = try switch (format) {
                .chat => ai.openai.parseOpenAIResponse(a, raw),
                .responses => ai.responses.parseResponse(a, raw),
            };
            defer ordinary.deinit(a);
            try t.expectEqual(case.total, ordinary.usage.?.totalTokens);
            var decoder: Decoder = .{};
            var isolated = try decoder.decode(a, format, raw);
            defer isolated.deinit(a);
            try t.expectEqualStrings(ordinary.content, isolated.content);
            try t.expect(isolated.usage == null);
            try t.expect(decoder.numeric == .reported);
            const reported = decoder.numeric.reported;
            try t.expectEqual(case.input, reported.input_total);
            try t.expectEqual(case.output, reported.output_total);
            try t.expectEqual(@as(?u64, case.total), reported.total_tokens);
            try t.expectEqual(TotalValidity.inconsistent, reported.total_validity);
            try t.expect(reported.normalized == null and decoder.observed.validated_envelope == null);
            const refused = try usageFixtureBody(a, format, usage, true);
            defer a.free(refused);
            var rejected: Decoder = .{};
            try t.expectError(error.SummaryProviderRefused, rejected.decode(a, format, refused));
            try t.expect(std.meta.eql(decoder.numeric, rejected.numeric));
        }
    }
}
