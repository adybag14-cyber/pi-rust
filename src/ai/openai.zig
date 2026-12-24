//! OpenAI-compatible chat completions + tools.
const std = @import("std");
const Io = std.Io;
const ai = @import("root.zig");
const responses = @import("responses.zig");
const ant_ling = @import("ant_ling.zig");

pub const OpenAIClient = struct {
    gpa: std.mem.Allocator,
    io: Io,
    api_key: []const u8,
    base_url: []const u8,
    model: []const u8,
    max_output_tokens: ?usize = null,
    input_limits: ai.transport.InputLimits = .{},
    http_idle_timeout_ms: ?usize = null,
    api: enum { chat, responses } = .chat,
    deepseek_text: bool = false,
    scoped_text: bool = false,
    scoped_responses_text: bool = false,
    scoped_completion_limit: bool = false,
    scoped_mimo_text: bool = false,
    scoped_ant_ling_text: bool = false,
    // One consumption only. The launcher may configure this on the strictly
    // admitted canonical collected Chat route; all other callers start null.
    first_text_retry: ?ai.transport.ProviderRetryPolicy = null,
    prefer_native_responses_sse: bool = false,
    output_cutoff: ?*ai.wire.ChatOutputCutoff = null,

    pub const AntLingOptions = struct {
        api_key: []const u8,
        model: []const u8,
        input_limits: ai.transport.InputLimits = .{},
        http_idle_timeout_ms: ?usize = null,
    };

    pub fn forAntLing(gpa: std.mem.Allocator, io: Io, options: AntLingOptions) !OpenAIClient {
        const preset = try ant_ling.validateDestination(ant_ling.base_url, options.model);
        try ant_ling.validateBearer(options.api_key);
        return .{
            .gpa = gpa,
            .io = io,
            .api_key = options.api_key,
            .base_url = ant_ling.base_url,
            .model = preset.id(),
            .input_limits = options.input_limits,
            .http_idle_timeout_ms = options.http_idle_timeout_ms,
            .scoped_text = true,
            .scoped_ant_ling_text = true,
        };
    }

    pub fn client(self: *OpenAIClient) ai.ModelClient {
        return .{
            .ptr = self,
            .streamFn = streamImpl,
            .completeFn = completeImpl,
        };
    }

    fn completeImpl(ptr: *anyopaque, gpa: std.mem.Allocator, messages: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
        const self: *OpenAIClient = @ptrCast(@alignCast(ptr));
        return self.request(gpa, messages, tools_json, null, null, null);
    }
    fn streamImpl(ptr: *anyopaque, gpa: std.mem.Allocator, messages: []const ai.ChatMessage, tools_json: []const u8, sink: ai.sse.Sink) anyerror!ai.ModelResponse {
        const self: *OpenAIClient = @ptrCast(@alignCast(ptr));
        return self.request(gpa, messages, tools_json, sink, null, null);
    }

    fn checkedAntLing(self: *const OpenAIClient) !void {
        if (!self.scoped_text or self.api != .chat or self.deepseek_text or
            self.scoped_responses_text or self.scoped_mimo_text or self.scoped_completion_limit)
            return error.ProviderTextRequiresChatCompletions;
        _ = try ant_ling.validateDestination(self.base_url, self.model);
        try ant_ling.validateBearer(self.api_key);
    }

    fn takeRequestOptions(self: *OpenAIClient, messages: []const ai.ChatMessage, tools_json: []const u8, streaming: bool) ai.transport.RequestOptions {
        const budget = self.first_text_retry;
        self.first_text_retry = null;
        const ordinary: ai.transport.RequestOptions = .{ .http_idle_timeout_ms = self.http_idle_timeout_ms };
        const policy = budget orelse return ordinary;
        if (!policy.valid() or policy.max_retries == 0 or streaming or self.api != .chat or
            self.deepseek_text or self.scoped_text or self.scoped_responses_text or self.scoped_completion_limit or
            self.scoped_mimo_text or self.scoped_ant_ling_text or
            !std.mem.eql(u8, self.base_url, ai.providers.defaultBaseUrl(.openai)) or
            !std.mem.eql(u8, tools_json, "[]") or messages.len < 1 or messages.len > 2) return ordinary;
        for (messages, 0..) |message, index| {
            const user = index + 1 == messages.len;
            if (!std.mem.eql(u8, message.role, if (user) "user" else "system") or
                (user and message.content.len == 0) or message.images.len != 0 or message.is_error or
                message.tool_call_id != null or message.tool_name != null or message.tool_calls_json != null or
                message.continuation != null) return ordinary;
        }
        return .{
            .http_idle_timeout_ms = self.http_idle_timeout_ms,
            .provider_retry = policy,
            .replay_admission = .no_tool_effects,
        };
    }

    fn wireUsesSse(self: *const OpenAIClient, messages: []const ai.ChatMessage, tools_json: []const u8, live_output: bool) !bool {
        if (!self.prefer_native_responses_sse) return live_output;
        if (self.api != .responses or self.deepseek_text or self.scoped_text or
            self.scoped_responses_text or self.scoped_completion_limit or
            self.scoped_mimo_text or self.scoped_ant_ling_text or
            !std.mem.eql(u8, self.base_url, ai.providers.defaultBaseUrl(.openai))) return error.ProviderTransportRequiresCanonicalResponses;
        if (!std.mem.eql(u8, tools_json, "[]")) return error.ProviderTransportRequiresNoTools;
        try requireTextTranscript(messages, error.ProviderTransportRequiresTextOnly);
        for (messages) |message| {
            if (message.continuation != null or message.tool_name != null or message.is_error)
                return error.ProviderTransportRequiresTextOnly;
        }
        return true;
    }

    fn requestPayload(self: *const OpenAIClient, gpa: std.mem.Allocator, messages: []const ai.ChatMessage, tools_json: []const u8, sse: bool, flavor: ChatFlavor) ![]u8 {
        return self.requestPayloadAtLimit(gpa, messages, tools_json, sse, flavor, self.max_output_tokens);
    }

    fn requestPayloadAtLimit(self: *const OpenAIClient, gpa: std.mem.Allocator, messages: []const ai.ChatMessage, tools_json: []const u8, sse: bool, flavor: ChatFlavor, limit: ?usize) ![]u8 {
        return switch (self.api) {
            .chat => requestBody(gpa, self.model, messages, tools_json, sse, limit, flavor),
            .responses => responses.requestBodyLimited(gpa, self.model, messages, tools_json, sse, limit),
        };
    }

    fn streamConfig(self: *const OpenAIClient, sink: ?ai.sse.Sink, flavor: ChatFlavor) ai.sse.Config {
        return .{
            .protocol = if (self.api == .chat) .chat else .responses,
            .sink = sink orelse .{},
            .chat_terminal_usage_at_eof = flavor == .ant_ling,
        };
    }

    fn isCanonicalCollectedAntLing(self: *const OpenAIClient) bool {
        return self.api == .chat and self.scoped_text and self.scoped_ant_ling_text and
            !self.deepseek_text and !self.scoped_responses_text and !self.scoped_mimo_text and
            !self.scoped_completion_limit and !self.prefer_native_responses_sse and
            self.max_output_tokens == null and self.first_text_retry == null and self.output_cutoff == null and
            std.mem.eql(u8, self.base_url, ant_ling.base_url) and ant_ling.TextModel.fromId(self.model) != null;
    }

    fn isCanonicalCollectedResponses(self: *const OpenAIClient) bool {
        return self.api == .responses and !self.prefer_native_responses_sse and self.output_cutoff == null and
            !self.deepseek_text and !self.scoped_text and !self.scoped_responses_text and
            !self.scoped_completion_limit and !self.scoped_mimo_text and !self.scoped_ant_ling_text and
            self.first_text_retry == null and std.mem.eql(u8, self.base_url, ai.providers.defaultBaseUrl(.openai));
    }

    fn isCanonicalCollectedXaiResponses(self: *const OpenAIClient) bool {
        return self.api == .responses and self.scoped_responses_text and !self.prefer_native_responses_sse and
            self.output_cutoff == null and !self.deepseek_text and !self.scoped_text and
            !self.scoped_completion_limit and !self.scoped_mimo_text and !self.scoped_ant_ling_text and
            self.first_text_retry == null and std.mem.eql(u8, self.base_url, ai.providers.defaultBaseUrl(.xai));
    }

    fn parseSettledChat(
        self: *const OpenAIClient,
        gpa: std.mem.Allocator,
        response_json: []const u8,
        cutoff: ?*ai.wire.ChatOutputCutoff,
        flavor: ChatFlavor,
        cli_receipt: ?*CliSettledReceipt,
    ) !ai.ModelResponse {
        const capture = cutoff == null and
            (flavor == .standard or (flavor == .ant_ling and self.isCanonicalCollectedAntLing()));
        return parseChatResponse(gpa, response_json, cutoff, if (capture) cli_receipt else null);
    }

    fn request(
        self: *OpenAIClient,
        gpa: std.mem.Allocator,
        messages: []const ai.ChatMessage,
        tools_json: []const u8,
        sink: ?ai.sse.Sink,
        cli_receipt: ?*CliSettledReceipt,
        cli_responses_cutoff: ?*CliResponsesCutoff,
    ) !ai.ModelResponse {
        if (self.output_cutoff) |receipt| receipt.reset();
        if (cli_responses_cutoff) |receipt| receipt.reset();
        const wire_sse = try self.wireUsesSse(messages, tools_json, sink != null);
        const options = self.takeRequestOptions(messages, tools_json, wire_sse);
        if (self.deepseek_text and self.api != .chat) return error.DeepSeekTextRequiresChatCompletions;
        if (self.scoped_text and self.api != .chat) return error.ProviderTextRequiresChatCompletions;
        if (self.scoped_ant_ling_text) try self.checkedAntLing();
        if (self.scoped_mimo_text) {
            if (!self.scoped_text or self.api != .chat) return error.ProviderTextRequiresChatCompletions;
            try ai.providers.requireXiaomiPaygoKey(self.api_key);
        }
        if (self.scoped_responses_text) {
            if (self.api != .responses) return error.ProviderTextRequiresResponses;
            if (!std.mem.eql(u8, tools_json, "[]")) return error.ProviderTextRequiresNoTools;
            try requireTextTranscript(messages, error.ProviderTextOnlyTranscript);
        }
        const flavor: ChatFlavor = if (self.deepseek_text)
            .deepseek
        else if (self.scoped_text)
            if (self.scoped_ant_ling_text) .ant_ling else if (self.scoped_mimo_text) .mimo else if (self.scoped_completion_limit) .scoped_completion else .scoped
        else
            .standard;
        const request_limit = self.max_output_tokens;
        const responses_cutoff: ?*CliResponsesCutoff = observe: {
            const receipt = cli_responses_cutoff orelse break :observe null;
            if (wire_sse or !self.isCanonicalCollectedResponses() or !receipt.matches(request_limit) or
                !std.mem.eql(u8, tools_json, "[]")) return error.ExpectedChatOutputCutoff;
            try requireTextTranscript(messages, error.ExpectedChatOutputCutoff);
            break :observe receipt;
        };
        const payload = if (responses_cutoff != null)
            try self.requestPayloadAtLimit(gpa, messages, tools_json, wire_sse, flavor, request_limit)
        else
            try self.requestPayload(gpa, messages, tools_json, wire_sse, flavor);
        defer gpa.free(payload);
        try self.input_limits.check(payload.len, messages);
        const path = if (self.api == .chat) "chat/completions" else "responses";
        const url = try ai.transport.endpoint(gpa, self.base_url, path);
        defer gpa.free(url);
        const authorization = try std.fmt.allocPrint(gpa, "Bearer {s}", .{self.api_key});
        defer gpa.free(authorization);
        const headers = [_]std.http.Header{.{ .name = "authorization", .value = authorization }};
        const cutoff: ?*ai.wire.ChatOutputCutoff = observe: {
            const receipt = self.output_cutoff orelse break :observe null;
            if (self.api != .chat or flavor != .standard or !std.mem.eql(u8, tools_json, "[]")) break :observe null;
            requireTextTranscript(messages, error.ProviderTextOnlyTranscript) catch break :observe null;
            break :observe receipt;
        };
        var output = if (wire_sse) streamed: {
            var cfg = self.streamConfig(sink, flavor);
            cfg.output_cutoff = cutoff;
            break :streamed try ai.transport.postStreamWithIdleTimeout(gpa, self.io, url, payload, &headers, cfg, self.http_idle_timeout_ms);
        } else parsed: {
            const result = try ai.transport.postWithOptions(gpa, self.io, url, payload, &headers, options);
            defer gpa.free(result);
            break :parsed try switch (self.api) {
                .chat => self.parseSettledChat(gpa, result, cutoff, flavor, cli_receipt),
                .responses => parseCapturedCliResponses(self, gpa, result, cli_receipt, responses_cutoff, request_limit),
            };
        };
        errdefer output.deinit(gpa);
        if (output.tool_calls.len != 0) {
            if (self.deepseek_text) return error.DeepSeekUnexpectedToolCall;
            if (self.scoped_text or self.scoped_responses_text or self.prefer_native_responses_sse or
                options.replay_admission == .no_tool_effects)
                return error.ProviderUnexpectedToolCall;
        }
        return output;
    }
};

// The application-owned receipt is not part of the published AI namespace.
// Only the ordinary collected Chat printer can consume it.
pub const CliSettledReceipt = struct {
    pub const Layout = struct {
        const Gap = struct { after: usize, lines: usize };
        leading: usize = 0,
        trailing: usize = 0,
        gaps: [32]Gap = undefined,
        count: usize = 0,
        google: ?Google = null,

        // Offsets refer only to already-owned visible text in Completion.
        pub const Google = struct {
            pub const max_bytes = 64 * 1024 - 1;
            const Piece = struct { start: u16, len: u16, new_block: bool };
            pieces: [64]Piece = undefined,
            count: usize = 0,

            pub fn add(self: *Google, existing: usize, len: usize, new_block: bool) bool {
                if (self.count == self.pieces.len or existing > max_bytes) return false;
                const start = existing + @as(usize, @intFromBool(existing != 0 and len != 0));
                if (start > max_bytes or len > max_bytes - start) return false;
                self.pieces[self.count] = .{ .start = @intCast(start), .len = @intCast(len), .new_block = new_block };
                self.count += 1;
                return true;
            }
        };
    };

    const Identity = struct {
        address: usize,
        len: usize,

        fn from(text: []const u8) Identity {
            return .{ .address = @intFromPtr(text.ptr), .len = text.len };
        }

        fn matches(self: Identity, text: []const u8) bool {
            return text.len != 0 and self.len == text.len and self.address == @intFromPtr(text.ptr);
        }
    };
    const Candidate = struct { live: Identity, layout: Layout };

    candidate: ?Candidate = null,
    seen_assistant: bool = false,
    terminal: ?Identity = null,

    pub fn clear(self: *CliSettledReceipt) void {
        self.* = .{};
    }

    pub fn decoded(self: *CliSettledReceipt, result: ai.ModelResponse, layout: Layout) void {
        if (result.content.len == 0 or result.tool_calls.len != 0) return;
        self.candidate = .{ .live = Identity.from(result.content), .layout = layout };
    }

    pub fn assistant(self: *CliSettledReceipt, text: []const u8) void {
        const candidate = self.candidate orelse return;
        if (self.seen_assistant or !candidate.live.matches(text)) return self.clear();
        self.seen_assistant = true;
    }

    pub fn done(self: *CliSettledReceipt, final_text: []const u8) void {
        const candidate = self.candidate orelse return;
        if (!self.seen_assistant or self.terminal != null or candidate.live.len != final_text.len) return self.clear();
        self.terminal = Identity.from(final_text);
    }

    pub fn take(self: *CliSettledReceipt, final_text: []const u8) ?Layout {
        defer self.clear();
        const terminal = self.terminal orelse return null;
        if (!terminal.matches(final_text)) return null;
        return self.candidate.?.layout;
    }
};

pub const CliLayoutBuilder = struct {
    layout: CliSettledReceipt.Layout = .{},
    pending: usize = 0,
    extra: usize = 0,
    valid: bool = true,

    pub fn add(self: *CliLayoutBuilder, existing_bytes: usize, part: []const u8) void {
        if (!self.valid) return;
        if (part.len == 0) {
            if (self.extra == 128) {
                self.valid = false;
                return;
            }
            self.extra += 1;
            self.pending += 1;
        } else if (self.pending != 0) {
            if (existing_bytes == 0) {
                self.layout.leading = self.pending;
            } else {
                if (self.layout.count == self.layout.gaps.len) {
                    self.valid = false;
                    return;
                }
                // Completion already inserts one LF here for the next piece.
                self.layout.gaps[self.layout.count] = .{ .after = existing_bytes + 1, .lines = self.pending };
                self.layout.count += 1;
            }
            self.pending = 0;
        }
    }

    pub fn finish(self: CliLayoutBuilder) ?CliSettledReceipt.Layout {
        if (!self.valid or self.extra == 0) return null;
        var layout = self.layout;
        layout.trailing = self.pending;
        return layout;
    }
};

// Error-path receipt for this one CLI-owned request. It is not a response,
// transcript entry, stream observer or the public Chat cutoff type.
pub const CliResponsesCutoff = struct {
    pub const max_collected_bytes = 64 * 1024;

    requested_tokens: usize,
    buffer: []u8,
    len: usize = 0,

    pub fn matches(self: *const CliResponsesCutoff, limit: ?usize) bool {
        return self.requested_tokens != 0 and (limit orelse 0) == self.requested_tokens;
    }

    pub fn reset(self: *CliResponsesCutoff) void {
        self.len = 0;
    }

    pub fn record(self: *CliResponsesCutoff, visible: []const u8) void {
        self.reset();
        if (visible.len == 0 or visible.len > @min(self.buffer.len, max_collected_bytes) or
            !std.unicode.utf8ValidateSlice(visible)) return;
        @memcpy(self.buffer[0..visible.len], visible);
        self.len = visible.len;
    }

    pub fn take(self: *CliResponsesCutoff) []const u8 {
        const prefix = self.buffer[0..self.len];
        self.reset();
        return prefix;
    }
};

pub const CliCollectedOutputLimit = CliResponsesCutoff;

pub const CliCollectedClient = struct {
    source: *OpenAIClient,
    receipt: *CliSettledReceipt,
    responses_cutoff: ?*CliResponsesCutoff = null,

    pub fn client(self: *CliCollectedClient, base: ai.ModelClient) ?ai.ModelClient {
        const stream_fn = base.streamFn orelse return null;
        if (base.ptr != @as(*anyopaque, @ptrCast(self.source)) or
            base.completeFn != &OpenAIClient.completeImpl or stream_fn != &OpenAIClient.streamImpl or
            self.source.output_cutoff != null) return null;
        const canonical = switch (self.source.api) {
            .chat => std.mem.eql(u8, self.source.base_url, ai.providers.defaultBaseUrl(.openai)) or
                self.source.isCanonicalCollectedAntLing(),
            .responses => self.source.isCanonicalCollectedResponses() or
                (self.responses_cutoff == null and self.source.isCanonicalCollectedXaiResponses()),
        };
        if (!canonical) return null;
        if (self.responses_cutoff) |cutoff| {
            if (self.source.api != .responses or !cutoff.matches(self.source.max_output_tokens)) return null;
        }
        return .{ .ptr = self, .completeFn = complete, .streamFn = stream };
    }

    fn complete(ptr: *anyopaque, gpa: std.mem.Allocator, messages: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
        const self: *CliCollectedClient = @ptrCast(@alignCast(ptr));
        self.receipt.clear();
        errdefer self.receipt.clear();
        return self.source.request(gpa, messages, tools_json, null, self.receipt, self.responses_cutoff);
    }

    fn stream(
        ptr: *anyopaque,
        gpa: std.mem.Allocator,
        messages: []const ai.ChatMessage,
        tools_json: []const u8,
        sink: ai.sse.Sink,
    ) anyerror!ai.ModelResponse {
        const self: *CliCollectedClient = @ptrCast(@alignCast(ptr));
        self.receipt.clear();
        return self.source.request(gpa, messages, tools_json, sink, null, self.responses_cutoff);
    }
};

test "collected built-in retry budget is consumed only once and rechecks the wire scope" {
    const t = std.testing;
    const policy: ai.transport.ProviderRetryPolicy = .{ .max_retries = 2, .max_retry_delay_ms = 80 };
    var client_data: OpenAIClient = .{
        .gpa = t.allocator,
        .io = std.Io.failing,
        .api_key = "inert-fixture",
        .base_url = ai.providers.defaultBaseUrl(.openai),
        .model = "owned-fixture",
        .first_text_retry = policy,
        .http_idle_timeout_ms = 900,
    };
    const messages: []const ai.ChatMessage = &.{
        .{ .role = "system", .content = "fictional guidance" },
        .{ .role = "user", .content = "one offline question" },
    };
    const admitted = client_data.takeRequestOptions(messages, "[]", false);
    const Replay = @TypeOf(admitted.replay_admission);
    try t.expectEqual(Replay.no_tool_effects, admitted.replay_admission);
    try t.expectEqual(policy, admitted.provider_retry);
    try t.expectEqual(@as(?usize, 900), admitted.http_idle_timeout_ms);
    try t.expectEqual(Replay.deny, client_data.takeRequestOptions(messages, "[]", false).replay_admission);
    try t.expect(client_data.first_text_retry == null);

    client_data.first_text_retry = policy;
    try t.expectEqual(Replay.deny, client_data.takeRequestOptions(messages, "[]", true).replay_admission);
    client_data.first_text_retry = policy;
    try t.expectEqual(Replay.deny, client_data.takeRequestOptions(messages, "[{}]", false).replay_admission);
    client_data.first_text_retry = policy;
    try t.expectEqual(Replay.deny, client_data.takeRequestOptions(&.{
        .{ .role = "assistant", .content = "prior visible history" },
        .{ .role = "user", .content = "not the first" },
    }, "[]", false).replay_admission);
    client_data.first_text_retry = policy;
    try t.expectEqual(Replay.deny, client_data.takeRequestOptions(&.{
        .{ .role = "user", .content = "not plain current text", .continuation = "inert prior state" },
    }, "[]", false).replay_admission);
    client_data.first_text_retry = policy;
    client_data.base_url = "https://example.invalid";
    try t.expectEqual(Replay.deny, client_data.takeRequestOptions(messages, "[]", false).replay_admission);
    client_data.first_text_retry = policy;
    client_data.base_url = ai.providers.defaultBaseUrl(.openai);
    client_data.api = .responses;
    try t.expectEqual(Replay.deny, client_data.takeRequestOptions(messages, "[]", false).replay_admission);
    client_data.first_text_retry = policy;
    client_data.api = .chat;
    client_data.scoped_text = true;
    try t.expectEqual(Replay.deny, client_data.takeRequestOptions(messages, "[]", false).replay_admission);
}

test "native text-only Responses chooses wire SSE independently of collected output" {
    const t = std.testing;
    var self: OpenAIClient = .{
        .gpa = t.allocator,
        .io = Io.failing,
        .api_key = "owned-false-secret",
        .base_url = ai.providers.defaultBaseUrl(.openai),
        .model = "owned-test",
        .api = .responses,
    };
    const messages: []const ai.ChatMessage = &.{.{ .role = "user", .content = "fictional text" }};
    try t.expect(!try self.wireUsesSse(messages, "[]", false));
    try t.expect(try self.wireUsesSse(messages, "[]", true));
    const json_payload = try self.requestPayload(t.allocator, messages, "[]", false, .standard);
    defer t.allocator.free(json_payload);

    self.prefer_native_responses_sse = true;
    const sse_payload = try self.requestPayload(t.allocator, messages, "[]", try self.wireUsesSse(messages, "[]", false), .standard);
    defer t.allocator.free(sse_payload);
    const plain = try std.json.parseFromSlice(std.json.Value, t.allocator, json_payload, .{});
    defer plain.deinit();
    const streamed = try std.json.parseFromSlice(std.json.Value, t.allocator, sse_payload, .{});
    defer streamed.deinit();
    try t.expectEqual(plain.value.object.count(), streamed.value.object.count());
    try t.expect(!plain.value.object.get("stream").?.bool);
    try t.expect(streamed.value.object.get("stream").?.bool);
    try t.expect(!streamed.value.object.get("store").?.bool);
    try t.expect(streamed.value.object.get("tools") == null);
    const old_input = try std.json.Stringify.valueAlloc(t.allocator, plain.value.object.get("input").?, .{});
    defer t.allocator.free(old_input);
    const new_input = try std.json.Stringify.valueAlloc(t.allocator, streamed.value.object.get("input").?, .{});
    defer t.allocator.free(new_input);
    try t.expectEqualStrings(old_input, new_input);

    const cfg = self.streamConfig(null, .standard);
    try t.expectEqual(ai.sse.Protocol.responses, cfg.protocol);
    try t.expect(cfg.sink.ptr == null and cfg.sink.emitFn == null);
    const delta = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"fictional\"}\n\n";
    const terminal = "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"fictional result\"}]}]}}\n\n";
    var full = Io.Reader.fixed(delta ++ terminal);
    var completed = try ai.sse.read(t.allocator, &full, cfg);
    defer completed.deinit(t.allocator);
    try t.expectEqualStrings("fictional result", completed.content);
    try t.expectEqual(@as(usize, 0), completed.tool_calls.len);
    var partial = Io.Reader.fixed(delta);
    try t.expectError(error.IncompleteStream, ai.sse.read(t.allocator, &partial, cfg));

    try t.expectError(error.ProviderTransportRequiresNoTools, self.wireUsesSse(messages, "[{}]", false));
    try t.expectError(error.ProviderTransportRequiresTextOnly, self.wireUsesSse(
        &.{.{ .role = "assistant", .content = "not plain", .continuation = "owned-state" }},
        "[]",
        false,
    ));
    self.base_url = "https://example.invalid";
    try t.expectError(error.ProviderTransportRequiresCanonicalResponses, self.wireUsesSse(messages, "[]", false));
    self.base_url = ai.providers.defaultBaseUrl(.openai);
    self.scoped_responses_text = true;
    try t.expectError(error.ProviderTransportRequiresCanonicalResponses, self.wireUsesSse(messages, "[]", false));
    self.scoped_responses_text = false;
    self.api = .chat;
    try t.expectError(error.ProviderTransportRequiresCanonicalResponses, self.wireUsesSse(messages, "[]", false));
}

pub fn parseOpenAIResponse(gpa: std.mem.Allocator, response_json: []const u8) !ai.ModelResponse {
    return parseChatResponse(gpa, response_json, null, null);
}

const ResponsesPrintCapture = struct {
    receipt: *CliSettledReceipt,
    cutoff: ?*CliResponsesCutoff,
    layout: CliLayoutBuilder = .{},
    groups: ?CliSettledReceipt.Layout.Google = .{},
    starts_message: bool = true,
    xai_nullable_logprobs: bool = false,

    pub fn reset(self: *ResponsesPrintCapture) void {
        self.receipt.clear();
        self.layout = .{};
        self.groups = .{};
        self.starts_message = true;
    }

    pub fn add(self: *ResponsesPrintCapture, existing_bytes: usize, text: []const u8) void {
        self.layout.add(existing_bytes, text);
    }

    pub fn beginMessage(self: *ResponsesPrintCapture, existing_bytes: usize, empty: bool) void {
        self.starts_message = true;
        if (empty) self.addMessagePiece(existing_bytes, 0);
    }

    pub fn addMessagePiece(self: *ResponsesPrintCapture, existing_bytes: usize, len: usize) void {
        if (self.groups) |*view| {
            if (!view.add(existing_bytes, len, self.starts_message)) {
                self.groups = null;
            } else {
                self.starts_message = false;
            }
        }
    }

    pub fn discardGroups(self: *ResponsesPrintCapture) void {
        self.groups = null;
    }

    pub fn completeMessageGroups(self: *ResponsesPrintCapture, result: ai.ModelResponse) void {
        if (self.groups) |view| {
            if (view.count != 0) {
                // Both settled decoders share the same bounded span verifier.
                self.receipt.decoded(result, .{ .google = view });
                return;
            }
        }
        self.complete(result);
    }

    pub fn complete(self: *ResponsesPrintCapture, result: ai.ModelResponse) void {
        if (self.layout.finish()) |layout| self.receipt.decoded(result, layout);
    }

    pub fn outputLimit(self: *ResponsesPrintCapture, root: std.json.Value) void {
        const cutoff = self.cutoff orelse return;
        const visible = @import("responses_private.zig").outputLimitText(root, cutoff.requested_tokens) orelse return;
        cutoff.record(visible);
    }
};

// An implementation-only entry for the existing settled transport and its
// fictional parser-to-writer fixture. The public AI namespace does not export it.
pub fn parseCliCollectedResponses(
    source: *const OpenAIClient,
    gpa: std.mem.Allocator,
    response_json: []const u8,
    receipt: ?*CliSettledReceipt,
) !ai.ModelResponse {
    return parseCapturedCliResponses(source, gpa, response_json, receipt, null, null);
}

pub fn parseCapturedCliResponses(
    source: *const OpenAIClient,
    gpa: std.mem.Allocator,
    response_json: []const u8,
    receipt: ?*CliSettledReceipt,
    cutoff: ?*CliResponsesCutoff,
    effective_limit: ?usize,
) !ai.ModelResponse {
    if (cutoff) |bound| bound.reset();
    if (receipt) |tape| {
        tape.clear();
        if (source.isCanonicalCollectedResponses()) {
            const observed: ?*CliResponsesCutoff = observe: {
                const bound = cutoff orelse break :observe null;
                if (!bound.matches(effective_limit) or !bound.matches(source.max_output_tokens)) break :observe null;
                break :observe bound;
            };
            var capture: ResponsesPrintCapture = .{ .receipt = tape, .cutoff = observed };
            return @import("responses_private.zig").parseResponse(gpa, response_json, &capture);
        }
        if (cutoff == null and source.isCanonicalCollectedXaiResponses()) {
            var capture: ResponsesPrintCapture = .{ .receipt = tape, .cutoff = null, .xai_nullable_logprobs = true };
            return @import("responses_private.zig").parseResponse(gpa, response_json, &capture);
        }
    }
    return responses.parseResponse(gpa, response_json);
}

pub fn parseCliCollectedResponse(gpa: std.mem.Allocator, response_json: []const u8, receipt: *CliSettledReceipt) !ai.ModelResponse {
    return parseChatResponse(gpa, response_json, null, receipt);
}

fn parseChatResponse(
    gpa: std.mem.Allocator,
    response_json: []const u8,
    cutoff: ?*ai.wire.ChatOutputCutoff,
    cli_receipt: ?*CliSettledReceipt,
) !ai.ModelResponse {
    if (cli_receipt) |receipt| receipt.clear();
    try ai.wire.checkJson(gpa, response_json);
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const arena = tmp.allocator();
    const raw = try std.json.parseFromSliceLeaky(std.json.Value, arena, response_json, .{});
    try ai.wire.checkEnvelope(raw);
    const choices = raw.object.get("choices") orelse return error.InvalidResponse;
    if (choices != .array or choices.array.items.len != 1) return error.InvalidResponse;
    const first = choices.array.items[0];
    if (first != .object) return error.InvalidResponse;
    if (first.object.get("index")) |index| if (index != .integer or index.integer != 0) return error.InvalidResponse;
    const msg = first.object.get("message") orelse return error.InvalidResponse;
    try ai.wire.checkRole(msg, "assistant");
    var out = ai.wire.Completion{ .gpa = gpa };
    defer out.deinit();
    var cli_layout: ?CliLayoutBuilder = null;
    if (msg.object.get("content")) |text| switch (text) {
        .null => {},
        .string => try out.addText(text.string),
        .array => |arr| {
            if (cli_receipt != null) cli_layout = .{};
            for (arr.items) |part| {
                if (part != .object) return error.InvalidResponse;
                const kind = part.object.get("type");
                if (kind) |value| {
                    if (value != .string) return error.InvalidResponse;
                    if (!std.mem.eql(u8, value.string, "text") and !std.mem.eql(u8, value.string, "output_text")) continue;
                }
                const t = part.object.get("text") orelse continue;
                if (t != .string) return error.InvalidResponse;
                if (kind == null) {
                    cli_layout = null;
                } else if (cli_layout) |*builder| builder.add(out.text.items.len, t.string);
                try out.addText(t.string);
            }
        },
        else => return error.InvalidResponse,
    };
    if (msg.object.get("refusal")) |refusal| {
        if (refusal != .null) cli_layout = null;
        if (refusal == .string) try out.addText(refusal.string);
    }
    if (msg.object.get("tool_calls")) |calls| {
        if (calls != .array and calls != .null) return error.InvalidToolCalls;
        if (calls == .array and calls.array.items.len > 0) {
            const json = try std.json.Stringify.valueAlloc(arena, calls, .{});
            for (try ai.wire.uses(arena, json)) |call| {
                try out.addCall(call.id, call.function.name, try ai.wire.arguments(arena, call.function.arguments));
            }
        }
    }
    ai.wire.checkFinish(.chat, first.object.get("finish_reason"), out.calls.items.len) catch |err| {
        if (cutoff) |receipt| {
            if (err == error.OutputTruncated and ai.wire.chatLengthMarker(first) and
                out.calls.items.len == 0 and ai.wire.plainChatCutoffPayload(msg))
                receipt.recordCollected(out.text.items);
        }
        return err;
    };
    if (msg.object.get("refusal")) |refusal| if (refusal != .null and out.calls.items.len > 0) return error.ProviderStopped;
    const result = try out.finish(ai.Usage.parse(raw.object.get("usage"), .openai));
    if (cli_receipt) |receipt| if (cli_layout) |builder| if (builder.finish()) |layout| {
        receipt.decoded(result, layout);
    };
    return result;
}

/// Build OpenAI chat/completions JSON body (caller frees).
pub fn buildRequestBody(
    gpa: std.mem.Allocator,
    model: []const u8,
    messages: []const ai.ChatMessage,
    tools_json: []const u8,
) ![]u8 {
    return requestBody(gpa, model, messages, tools_json, false, null, .standard);
}
/// Pure canonical collected Chat text serialization with a finite explicit
/// output cap. No client state, endpoint, credentials, retry or transport.
pub fn buildCollectedTextBodyLimited(gpa: std.mem.Allocator, model: []const u8, messages: []const ai.ChatMessage, max_output: usize) ![]u8 {
    if (max_output == 0 or max_output > 1_000_000_000) return error.InvalidSummaryOutputLimit;
    try requireTextTranscript(messages, error.ProviderTextOnlyTranscript);
    return requestBody(gpa, model, messages, "[]", false, max_output, .standard);
}

const ChatFlavor = enum { standard, deepseek, scoped, scoped_completion, mimo, ant_ling };

fn requireTextTranscript(messages: []const ai.ChatMessage, issue: anyerror) !void {
    for (messages) |msg| {
        if (msg.images.len != 0 or msg.tool_call_id != null or msg.tool_calls_json != null or std.mem.eql(u8, msg.role, "tool")) return issue;
    }
}

fn requestBody(gpa: std.mem.Allocator, model: []const u8, messages: []const ai.ChatMessage, tools_json: []const u8, streaming: bool, max_output: ?usize, flavor: ChatFlavor) ![]u8 {
    if (flavor != .standard) {
        if (!std.mem.eql(u8, tools_json, "[]"))
            return if (flavor == .deepseek) error.DeepSeekTextRequiresNoTools else error.ProviderTextRequiresNoTools;
        try requireTextTranscript(messages, if (flavor == .deepseek) error.DeepSeekTextOnlyTranscript else error.ProviderTextOnlyTranscript);
    }
    if (flavor == .ant_ling) {
        if (max_output != null) return error.AntLingTextOutputLimitUnavailable;
        for (messages) |msg| {
            if (!std.mem.eql(u8, msg.role, "system") and !std.mem.eql(u8, msg.role, "user") and
                !std.mem.eql(u8, msg.role, "assistant")) return error.ProviderTextOnlyTranscript;
        }
    }
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    var body: std.Io.Writer.Allocating = .init(gpa);
    errdefer body.deinit();
    const w = &body.writer;

    try w.writeAll("{\"model\":");
    try std.json.Stringify.value(model, .{}, w);
    if (streaming) try w.writeAll(if (flavor == .scoped or flavor == .scoped_completion or flavor == .mimo or flavor == .ant_ling) ",\"stream\":true" else ",\"stream\":true,\"stream_options\":{\"include_usage\":true}");
    if (flavor == .deepseek or flavor == .mimo or flavor == .ant_ling) try w.writeAll(",\"thinking\":{\"type\":\"disabled\"}");
    if (flavor == .ant_ling) try w.writeAll(",\"enable_search\":false");
    if (max_output) |n| {
        if (flavor == .mimo and (n == 0 or n > 131072)) return error.InvalidXiaomiTextOutputLimit;
        if (flavor == .deepseek or flavor == .scoped) {
            try w.print(",\"max_tokens\":{d}", .{n});
        } else {
            try w.print(",\"max_completion_tokens\":{d}", .{n});
        }
    }
    try w.writeAll(",\"messages\":[");
    for (messages, 0..) |msg, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"role\":");
        try std.json.Stringify.value(msg.role, .{}, w);
        try w.writeAll(",\"content\":");
        if (msg.images.len == 0) {
            try std.json.Stringify.value(msg.content, .{}, w);
        } else {
            if (!std.mem.eql(u8, msg.role, "user")) return error.InvalidImageRole;
            try w.writeByte('[');
            if (msg.content.len != 0) try std.json.Stringify.value(.{ .type = "text", .text = msg.content }, .{}, w);
            for (msg.images, 0..) |img, j| {
                if (msg.content.len != 0 or j > 0) try w.writeByte(',');
                try std.json.Stringify.value(.{ .type = "image_url", .image_url = .{ .url = try img.url(tmp.allocator()) } }, .{}, w);
            }
            try w.writeByte(']');
        }
        if (msg.tool_call_id) |tid| {
            try w.writeAll(",\"tool_call_id\":");
            try std.json.Stringify.value(tid, .{}, w);
        }
        if (msg.tool_calls_json) |tcj| {
            try w.writeAll(",\"tool_calls\":");
            try std.json.Stringify.value(try ai.wire.uses(tmp.allocator(), tcj), .{}, w);
        }
        try w.writeAll("}");
    }
    try w.writeAll("]");
    if (tools_json.len > 2) {
        try w.writeAll(",\"tools\":");
        try w.writeAll(tools_json);
    }
    try w.writeAll("}");
    return try body.toOwnedSlice();
}

test "buildRequestBody includes tools and messages" {
    const gpa = std.testing.allocator;
    const msgs = [_]ai.ChatMessage{
        .{ .role = "user", .content = "hi" },
    };
    const body = try buildRequestBody(gpa, "gpt-4o-mini", &msgs, "[{\"type\":\"function\"}]");
    defer gpa.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"gpt-4o-mini\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"role\":\"user\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tools\":") != null);
}

test "mutating OpenAIClient.model changes subsequent request body model" {
    const gpa = std.testing.allocator;
    var client = OpenAIClient{
        .gpa = gpa,
        .io = std.testing.io,
        .api_key = "k",
        .base_url = "https://api.openai.com/v1",
        .model = "old-gpt",
    };
    const msgs = [_]ai.ChatMessage{.{ .role = "user", .content = "x" }};
    const b1 = try buildRequestBody(gpa, client.model, &msgs, "[]");
    defer gpa.free(b1);
    try std.testing.expect(std.mem.indexOf(u8, b1, "old-gpt") != null);
    client.model = "new-gpt";
    const b2 = try buildRequestBody(gpa, client.model, &msgs, "[]");
    defer gpa.free(b2);
    try std.testing.expect(std.mem.indexOf(u8, b2, "new-gpt") != null);
}

test "parseOpenAIResponse extracts tool calls" {
    const gpa = std.testing.allocator;
    const sample =
        \\{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","content":"hi","tool_calls":[{"id":"call_1","type":"function","function":{"name":"read","arguments":"{\"path\":\"f\"}"}}]}}]}
    ;
    var resp = try parseOpenAIResponse(gpa, sample);
    defer resp.deinit(gpa);
    try std.testing.expectEqualStrings("hi", resp.content);
    try std.testing.expectEqual(@as(usize, 1), resp.tool_calls.len);
    try std.testing.expectEqualStrings("read", resp.tool_calls[0].name);
}

test "reject ambiguous or incomplete tool batches before execution" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.OutputTruncated, parseOpenAIResponse(gpa,
        \\{"choices":[{"finish_reason":"length","message":{"tool_calls":[{"id":"a","function":{"name":"read","arguments":"{}"}}]}}]}
    ));
    try std.testing.expectError(error.DuplicateToolCall, parseOpenAIResponse(gpa,
        \\{"choices":[{"finish_reason":"tool_calls","message":{"tool_calls":[{"id":"a","function":{"name":"read","arguments":"{}"}},{"id":"a","function":{"name":"read","arguments":"{}"}}]}}]}
    ));
    try std.testing.expectError(error.InvalidToolArguments, parseOpenAIResponse(gpa,
        \\{"choices":[{"finish_reason":"tool_calls","message":{"tool_calls":[{"id":"a","function":{"name":"read","arguments":"[]"}}]}}]}
    ));
}

test "provider parsing is leak-free at each allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn exercise(gpa: std.mem.Allocator) !void {
            var resp = try parseOpenAIResponse(gpa,
                \\{"choices":[{"finish_reason":"tool_calls","message":{"content":"hello","tool_calls":[{"id":"a","function":{"name":"read","arguments":"{}"}}]}}]}
            );
            defer resp.deinit(gpa);
        }
    }.exercise, .{});
}

test "MiMo scoped Chat explicitly disables thinking and uses its documented completion cap" {
    const t = std.testing;
    const messages = [_]ai.ChatMessage{.{ .role = "user", .content = "fixture" }};
    const payload = try requestBody(t.allocator, "mimo-v2.6-pro", &messages, "[]", true, 77, .mimo);
    defer t.allocator.free(payload);
    var parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, payload, .{});
    defer parsed.deinit();
    try t.expectEqual(@as(i64, 77), parsed.value.object.get("max_completion_tokens").?.integer);
    try t.expectEqualStrings("disabled", parsed.value.object.get("thinking").?.object.get("type").?.string);
    try t.expect(parsed.value.object.get("stream").?.bool);
    try t.expect(!parsed.value.object.contains("max_tokens") and !parsed.value.object.contains("tools"));
    try t.expectError(error.InvalidXiaomiTextOutputLimit, requestBody(t.allocator, "mimo-v2.6-pro", &messages, "[]", true, 131073, .mimo));
    try t.expectError(error.ProviderTextRequiresNoTools, requestBody(t.allocator, "mimo-v2.6-pro", &messages, "[{}]", true, 77, .mimo));
}

test "collected Chat content keeps text and omits declared nonvisible blocks" {
    const gpa = std.testing.allocator;
    var answer = try parseOpenAIResponse(gpa,
        \\{"choices":[{"finish_reason":"stop","message":{"content":[{"type":"text","text":"first"},{"type":"reasoning","text":"nonvisible marker"},{"type":"annotation","text":"metadata marker"},{"type":"output_text","text":"second"},{"text":"legacy"}]}}]}
    );
    defer answer.deinit(gpa);
    try std.testing.expectEqualStrings("first\nsecond\nlegacy", answer.content);
    try std.testing.expectError(error.EmptyResponse, parseOpenAIResponse(gpa,
        \\{"choices":[{"finish_reason":"stop","message":{"content":[{"type":"reasoning","text":"nonvisible marker"}]}}]}
    ));
    try std.testing.expectError(error.InvalidResponse, parseOpenAIResponse(gpa,
        \\{"choices":[{"finish_reason":"stop","message":{"content":[{"type":12,"text":"invalid marker"}]}}]}
    ));
}

test "Ant Ling text wire disables reasoning and server search without unsupported output caps" {
    const gpa = std.testing.allocator;
    const messages = [_]ai.ChatMessage{ .{ .role = "system", .content = "fictional" }, .{ .role = "user", .content = "inert" } };
    const raw = try requestBody(gpa, "Ling-3.2-flash", &messages, "[]", true, null, .ant_ling);
    defer gpa.free(raw);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, raw, .{});
    defer parsed.deinit();
    const b = parsed.value.object;
    try std.testing.expect(b.get("stream").?.bool);
    try std.testing.expect(!b.get("enable_search").?.bool);
    try std.testing.expectEqualStrings("disabled", b.get("thinking").?.object.get("type").?.string);
    for ([_][]const u8{ "search_options", "tools", "stream_options", "max_tokens", "max_completion_tokens" }) |name|
        try std.testing.expect(b.get(name) == null);
    try std.testing.expectError(error.AntLingTextOutputLimitUnavailable, requestBody(gpa, "Ling-3.2-flash", &messages, "[]", false, 24, .ant_ling));
    try std.testing.expectError(error.ProviderTextRequiresNoTools, requestBody(gpa, "Ling-3.2-flash", &messages, "[{}]", false, null, .ant_ling));
    try std.testing.expectError(error.ProviderTextOnlyTranscript, requestBody(gpa, "Ling-3.2-flash", &.{.{ .role = "developer", .content = "unsupported local fixture" }}, "[]", false, null, .ant_ling));
}

test "Ant Ling factory and request preflight do not admit another host or mutable generic flavor" {
    const t = std.testing;
    var client_data = try OpenAIClient.forAntLing(t.allocator, t.io, .{
        .api_key = "test-key",
        .model = "Ling-3.2-air",
        .http_idle_timeout_ms = 2000,
    });
    try client_data.checkedAntLing();
    try t.expectEqualStrings("https://api.ant-ling.com/v1", client_data.base_url);
    try t.expectEqualStrings("Ling-3.2-air", client_data.model);
    try t.expectEqual(@as(?usize, 2000), client_data.http_idle_timeout_ms);
    client_data.base_url = "https://example.invalid/v1";
    try t.expectError(error.AntLingRequiresCanonicalEndpoint, client_data.checkedAntLing());
    client_data.base_url = ant_ling.base_url;
    client_data.model = "unlisted-fixture";
    try t.expectError(error.UnknownAntLingTextModel, client_data.checkedAntLing());
    client_data.model = "Ling-3.2-flash";
    client_data.scoped_mimo_text = true;
    try t.expectError(error.ProviderTextRequiresChatCompletions, client_data.checkedAntLing());
    client_data.scoped_mimo_text = false;
    client_data.api = .responses;
    try t.expectError(error.ProviderTextRequiresChatCompletions, client_data.checkedAntLing());
    try t.expectError(error.EmptyApiKey, OpenAIClient.forAntLing(t.allocator, t.io, .{ .api_key = "", .model = "Ling-3.2-air" }));
}

test "Ant Ling collected and streamed Chat accounting stays token-only and omits reasoning fields" {
    const t = std.testing;
    const collected =
        \\{"choices":[{"message":{"role":"assistant","content":"plain answer","reasoning_content":"inert private fixture"},"finish_reason":"stop"}],"usage":{"prompt_tokens":25,"completion_tokens":9,"total_tokens":34,"prompt_tokens_details":{"cached_tokens":24}}}
    ;
    var result = try parseOpenAIResponse(t.allocator, collected);
    defer result.deinit(t.allocator);
    const raw = "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"reasoning_content\":\"inert private fixture\",\"content\":\"plain \"}}]}\r\n\r\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"answer\"},\"finish_reason\":\"stop\"}]}\r\n\r\n" ++
        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":25,\"completion_tokens\":9,\"total_tokens\":34,\"prompt_tokens_details\":{\"cached_tokens\":24}}}\r\n\r\n";
    var bytes = Io.Reader.fixed(raw);
    var streamed = try ai.sse.read(t.allocator, &bytes, .{ .protocol = .chat, .sink = .{}, .chat_terminal_usage_at_eof = true });
    defer streamed.deinit(t.allocator);
    for ([_]ai.ModelResponse{ result, streamed }) |item| {
        try t.expectEqualStrings("plain answer", item.content);
        try t.expectEqual(@as(usize, 0), item.tool_calls.len);
        const usage = item.usage orelse return error.MissingFixtureUsage;
        try t.expectEqual(@as(u64, 1), usage.input);
        try t.expectEqual(@as(u64, 24), usage.cacheRead);
        try t.expectEqual(@as(u64, 9), usage.output);
        try t.expectEqual(@as(u64, 34), usage.totalTokens);
        try t.expect(usage.cost == null);
    }
}

test {
    _ = ant_ling;
}

test "accepted text Chat families reject restored tool and image context before payload creation" {
    const t = std.testing;
    const images = [_]ai.images.Image{.{ .format = .png, .data = "inert-not-image" }};
    const rejected = [_]ai.ChatMessage{
        .{ .role = "tool", .content = "fictional tool reply", .tool_call_id = "fixture-id" },
        .{ .role = "assistant", .content = "fictional prior call", .tool_calls_json = "[]" },
        .{ .role = "user", .content = "fictional image", .images = &images },
        .{ .role = "user", .content = "fictional mislabel", .tool_call_id = "fixture-id" },
    };
    const text = [_]ai.ChatMessage{.{ .role = "user", .content = "plain fictional text" }};
    const routes = [_]struct { model: []const u8, flavor: ChatFlavor }{
        .{ .model = "google/gemma-4-31B-it:cerebras", .flavor = .scoped },
        .{ .model = "MiniMax-M4", .flavor = .scoped_completion },
        .{ .model = "mimo-v2.6-flash", .flavor = .mimo },
    };
    for (routes) |route| {
        for ([_]bool{ false, true }) |streamed| {
            for (rejected) |message| try t.expectError(error.ProviderTextOnlyTranscript, requestBody(
                t.allocator,
                route.model,
                &.{message},
                "[]",
                streamed,
                null,
                route.flavor,
            ));
            try t.expectError(error.ProviderTextRequiresNoTools, requestBody(
                t.allocator,
                route.model,
                &text,
                "[{}]",
                streamed,
                null,
                route.flavor,
            ));
        }
    }
    try t.expectError(error.InvalidXiaomiTextOutputLimit, requestBody(t.allocator, "mimo-v2.6-flash", &text, "[]", true, 0, .mimo));
    const bounded = try requestBody(t.allocator, "mimo-v2.6-flash", &text, "[]", false, 131072, .mimo);
    defer t.allocator.free(bounded);
    var parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, bounded, .{});
    defer parsed.deinit();
    const fields = parsed.value.object;
    try t.expectEqual(@as(i64, 131072), fields.get("max_completion_tokens").?.integer);
    try t.expect(fields.get("max_tokens") == null and fields.get("tools") == null and fields.get("stream_options") == null);
}

test "collected MiniMax length or reasoning-only endings do not become visible answers" {
    const t = std.testing;
    try t.expectError(error.OutputTruncated, parseOpenAIResponse(t.allocator,
        \\{"choices":[{"index":0,"message":{"role":"assistant","content":"","reasoning_content":"discarded-fixture"},"finish_reason":"length"}]}
    ));
    try t.expectError(error.EmptyResponse, parseOpenAIResponse(t.allocator,
        \\{"choices":[{"index":0,"message":{"role":"assistant","content":null,"reasoning_content":"discarded-fixture"},"finish_reason":"stop"}]}
    ));
}

test "native Ant Ling collected Chat admits only canonical settled text blanks" {
    const t = std.testing;
    const a = t.allocator;
    var owner = try OpenAIClient.forAntLing(a, Io.failing, .{
        .api_key = "test-key",
        .model = "Ling-3.2-air",
    });
    const items: []const ai.ChatMessage = &.{.{ .role = "user", .content = "fictional input" }};
    try t.expect(!try owner.wireUsesSse(items, "[]", false));
    try t.expect(try owner.wireUsesSse(items, "[]", true));

    var receipt: CliSettledReceipt = .{};
    var capture = CliCollectedClient{ .source = &owner, .receipt = &receipt };
    try t.expect(capture.client(owner.client()) != null);
    var other = owner;
    try t.expect(capture.client(other.client()) == null);

    const settled =
        \\{"choices":[{"finish_reason":"stop","message":{"role":"assistant","reasoning_content":"fictional private marker","content":[{"type":"text","text":""},{"type":"text","text":"alpha"},{"type":"reasoning","text":""},{"type":"output_text","text":""},{"type":"text","text":"β"},{"type":"text","text":""}]}}],"usage":{"prompt_tokens":25,"completion_tokens":9,"total_tokens":34}}
    ;
    const incomplete =
        \\{"choices":[{"finish_reason":"length","message":{"role":"assistant","content":[{"type":"text","text":""},{"type":"text","text":"fictional unfinished marker"}]}}]}
    ;
    var actual = try owner.parseSettledChat(a, settled, null, .ant_ling, &receipt);
    defer actual.deinit(a);
    var legacy = try parseOpenAIResponse(a, settled);
    defer legacy.deinit(a);
    try t.expectEqualStrings("alpha\nβ", legacy.content);
    try t.expectEqualStrings(legacy.content, actual.content);
    try t.expectEqual(@as(usize, 0), actual.tool_calls.len);
    try t.expectEqual(@as(u64, 34), actual.usage.?.totalTokens);
    try t.expect(actual.usage.?.cost == null);
    try t.expect(receipt.terminal == null);
    const candidate = receipt.candidate orelse return error.TestUnexpectedResult;
    try t.expectEqual(@intFromPtr(actual.content.ptr), candidate.live.address);
    try t.expectEqual(@as(usize, 1), candidate.layout.leading);
    try t.expectEqual(@as(usize, 1), candidate.layout.trailing);
    try t.expectEqual(@as(usize, 1), candidate.layout.count);
    try t.expectEqual(@as(usize, 6), candidate.layout.gaps[0].after);
    try t.expectEqual(@as(usize, 1), candidate.layout.gaps[0].lines);

    try t.expectError(error.OutputTruncated, owner.parseSettledChat(a, incomplete, null, .ant_ling, &receipt));
    try t.expect(receipt.candidate == null and receipt.terminal == null);

    owner.model = "fictional-unlisted-model";
    try t.expect(capture.client(owner.client()) == null);
    owner.model = "Ling-3.2-air";
    owner.base_url = "https://example.invalid/v1";
    try t.expect(capture.client(owner.client()) == null);
    var other_base = try owner.parseSettledChat(a, settled, null, .ant_ling, &receipt);
    defer other_base.deinit(a);
    try t.expectEqualStrings(legacy.content, other_base.content);
    try t.expect(receipt.candidate == null and receipt.terminal == null);

    owner.base_url = ant_ling.base_url;
    var scoped = try owner.parseSettledChat(a, settled, null, .scoped, &receipt);
    defer scoped.deinit(a);
    try t.expectEqualStrings(legacy.content, scoped.content);
    try t.expect(receipt.candidate == null and receipt.terminal == null);
}

test "offline dedicated summary clients preserve ordinary retry and cutoff state at encoded body limits" {
    const t = std.testing;
    const a = t.allocator;
    const summary = @import("../agent/summary_provider.zig");
    const summary_model = @import("../agent/summary_model.zig");
    const Probe = struct {
        dedicated: *OpenAIClient,
        ordinary: *const OpenAIClient,
        exact_cap: bool,
        calls: usize = 0,
        encoded_bytes: usize = 0,
        logical_bytes: usize = 0,

        fn complete(ctx: *anyopaque, gpa: std.mem.Allocator, messages: []const ai.ChatMessage, tools_json: []const u8) !ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            const client_data = self.dedicated;
            try t.expect(client_data.first_text_retry == null);
            try t.expectEqualStrings("[]", tools_json);
            try t.expectEqual(@as(usize, 2), messages.len);
            try t.expectEqualStrings("system", messages[0].role);
            try t.expectEqualStrings("user", messages[1].role);
            try t.expect(!try client_data.wireUsesSse(messages, tools_json, false));
            // Same data-only shape would qualify for the ordinary armed
            // first-request retry. Prove the hazard on a disposable value
            // through the pure options predicate only, never its request.
            var admission_witness = self.ordinary.*;
            const inherited = admission_witness.takeRequestOptions(messages, tools_json, false);
            try t.expectEqual(self.ordinary.first_text_retry.?, inherited.provider_retry);
            try t.expectEqual(@TypeOf(inherited.replay_admission).no_tool_effects, inherited.replay_admission);
            try t.expect(admission_witness.first_text_retry == null);
            // The actual collected request's admission function on this
            // independently initialized client cannot borrow an armed retry.
            // At this point the URL is only inert data used by the predicate.
            const admitted = client_data.takeRequestOptions(messages, tools_json, false);
            try t.expectEqual(@as(usize, 0), admitted.provider_retry.max_retries);
            try t.expectEqual(@TypeOf(admitted.replay_admission).deny, admitted.replay_admission);
            try t.expect(client_data.first_text_retry == null);
            const inner = try std.json.parseFromSlice(std.json.Value, gpa, messages[1].content, .{});
            defer inner.deinit();
            try t.expectEqualStrings("pi-zig-summary-v1", inner.value.object.get("schema").?.string);
            try t.expectEqual(@as(i64, 64), inner.value.object.get("maxSummaryBytes").?.integer);
            const encoded = try client_data.requestPayload(gpa, messages, tools_json, false, .standard);
            defer gpa.free(encoded);
            self.encoded_bytes = encoded.len;
            self.logical_bytes = messages[0].content.len + messages[1].content.len;
            try t.expect(encoded.len > self.logical_bytes);
            const outer = try std.json.parseFromSlice(std.json.Value, gpa, encoded, .{});
            defer outer.deinit();
            const obj = outer.value.object;
            try t.expectEqualStrings(client_data.model, obj.get("model").?.string);
            try t.expect(!obj.contains("tools"));
            if (client_data.api == .chat) {
                try t.expectEqual(@as(i64, 37), obj.get("max_completion_tokens").?.integer);
                try t.expect(!obj.contains("stream"));
                const serialized = obj.get("messages").?.array.items;
                try t.expectEqual(messages.len, serialized.len);
                for (serialized, messages) |row, expected| {
                    try t.expectEqualStrings(expected.role, row.object.get("role").?.string);
                    try t.expectEqualStrings(expected.content, row.object.get("content").?.string);
                }
            } else {
                try t.expectEqual(@as(i64, 37), obj.get("max_output_tokens").?.integer);
                try t.expect(!obj.get("store").?.bool and !obj.get("stream").?.bool);
                try t.expectEqualStrings(messages[0].content, obj.get("instructions").?.string);
                const serialized = obj.get("input").?.array.items;
                try t.expectEqual(@as(usize, 1), serialized.len);
                try t.expectEqualStrings("message", serialized[0].object.get("type").?.string);
                try t.expectEqualStrings("user", serialized[0].object.get("role").?.string);
                try t.expectEqualStrings(messages[1].content, serialized[0].object.get("content").?.string);
            }
            // A content-length-only check would incorrectly admit this
            // one-byte-short cap. The actual request re-serializes and checks
            // these exact encoded bytes, not a text-length approximation.
            client_data.input_limits.maxRequestBytes = encoded.len - @intFromBool(!self.exact_cap);
            try t.expect(client_data.input_limits.maxRequestBytes.? >= self.logical_bytes);
            if (self.exact_cap) {
                try client_data.input_limits.check(encoded.len, messages);
            } else {
                try t.expectError(error.PromptTooLarge, client_data.input_limits.check(encoded.len, messages));
            }
            // Double offline guard: unsupported URL scheme is rejected by
            // endpoint() before auth/transport, and even a regression cannot
            // open a socket through Io.failing. An empty fixture key is never
            // read from the environment or used in an external request.
            client_data.base_url = "ftp://fictional-summary.invalid";
            return client_data.client().complete(gpa, messages, tools_json);
        }
    };
    const retry: ai.transport.ProviderRetryPolicy = .{ .max_retries = 2, .max_retry_delay_ms = 80 };
    var ordinary_buffer = [_]u8{0x5a} ** 128;
    var ordinary_cutoff: ai.wire.ChatOutputCutoff = .{ .buffer = &ordinary_buffer };
    ordinary_cutoff.recordCollected("fictional ordinary cutoff receipt");
    ordinary_cutoff.streamed_bytes = 19;
    const ordinary_bytes_before = ordinary_buffer;
    var ordinary: OpenAIClient = .{
        .gpa = a,
        .io = Io.failing,
        .api_key = "",
        .base_url = ai.providers.defaultBaseUrl(.openai),
        .model = "fictional-ordinary-model",
        .max_output_tokens = 256,
        .first_text_retry = retry,
        .output_cutoff = &ordinary_cutoff,
        .input_limits = .{ .maxRequestBytes = 16_384 },
    };
    const ordinary_handle = ordinary.client();
    const request: summary.Request = .{
        .purpose = .compaction,
        .rows = &.{ .{ .role = "user", .text = "fictional quote \"nested\" and newline\nwith slash \\" }, .{ .role = "assistant", .text = "fictional UTF-8 \u{03bb}" } },
        .custom_instructions = "fictional summary focus",
    };
    const Api = @FieldType(OpenAIClient, "api");
    for ([_]Api{ .chat, .responses }) |api| {
        var prior_encoded: ?usize = null;
        for ([_]bool{ false, true }) |exact| {
            var summary_buffer = [_]u8{0x7c} ** 128;
            var summary_cutoff: ai.wire.ChatOutputCutoff = .{ .buffer = &summary_buffer };
            summary_cutoff.recordCollected("fictional prior summary receipt");
            summary_cutoff.streamed_bytes = 4;
            // Independent owned mutable state with a distinct summary output
            // budget. Never clone the ordinary request's retry or cutoff.
            var dedicated: OpenAIClient = .{
                .gpa = a,
                .io = Io.failing,
                .api_key = "",
                .base_url = ai.providers.defaultBaseUrl(.openai),
                .model = "fictional-summary-model",
                .api = api,
                .max_output_tokens = 37,
                .first_text_retry = null,
                .output_cutoff = &summary_cutoff,
                .input_limits = .{ .images = .{ .maxPerRequest = 0 } },
            };
            try t.expect(dedicated.client().ptr != ordinary_handle.ptr);
            try t.expect(dedicated.output_cutoff.? != ordinary.output_cutoff.?);
            var probe: Probe = .{ .dedicated = &dedicated, .ordinary = &ordinary, .exact_cap = exact };
            var adapter: summary_model.Adapter = .{ .allocator = a, .client = .{ .ptr = &probe, .completeFn = Probe.complete } };
            var output: [64]u8 = undefined;
            if (exact) {
                // Reaching the deterministic invalid endpoint is proof the
                // inclusive cap passed, not a live provider attempt.
                try t.expectError(error.InvalidBaseUrl, adapter.provider().generate(request, &output));
                try t.expectEqual(prior_encoded.?, probe.encoded_bytes);
            } else {
                try t.expectError(error.PromptTooLarge, adapter.provider().generate(request, &output));
                prior_encoded = probe.encoded_bytes;
            }
            try t.expectEqual(@as(usize, 1), probe.calls);
            try t.expect(probe.encoded_bytes > probe.logical_bytes);
            try t.expect(adapter.observation() == .client_invoked_response_unknown);
            try t.expect(dedicated.first_text_retry == null);
            try t.expectEqual(@as(usize, 0), summary_cutoff.collected_bytes);
            try t.expectEqual(@as(usize, 0), summary_cutoff.streamed_bytes);
            try t.expectEqual(retry, ordinary.first_text_retry.?);
            try t.expectEqual(@as(?usize, 256), ordinary.max_output_tokens);
            try t.expectEqual(@as(?usize, 16_384), ordinary.input_limits.maxRequestBytes);
            try t.expectEqualStrings("fictional ordinary cutoff receipt", ordinary_cutoff.collected());
            try t.expectEqual(@as(usize, 19), ordinary_cutoff.streamed_bytes);
            try t.expectEqualSlices(u8, &ordinary_bytes_before, &ordinary_buffer);
        }
    }
}
