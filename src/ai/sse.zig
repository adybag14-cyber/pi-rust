//! Incremental, bounded server-sent event decoding. Text is provisional until
//! terminal success; incomplete or malformed streams never release tool calls.
const std = @import("std");
const ai = @import("root.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Io = std.Io;

pub const Protocol = enum { chat, responses, anthropic, google };
pub const Sink = struct {
    ptr: ?*anyopaque = null,
    emitFn: ?*const fn (?*anyopaque, []const u8) anyerror!void = null,
    pub fn emit(self: Sink, text: []const u8) !void {
        if (text.len == 0) return;
        if (self.emitFn) |f| try f(self.ptr, text);
    }
};
pub const Config = struct {
    protocol: Protocol,
    sink: Sink,
    model: []const u8 = "",
    turn: usize = 0,
    chat_terminal_usage_at_eof: bool = false,
    output_cutoff: ?*ai.wire.ChatOutputCutoff = null,
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn get(obj: Value, key: []const u8) ?Value {
    return if (obj == .object) obj.object.get(key) else null;
}
fn field(obj: Value, key: []const u8) !Value {
    return get(obj, key) orelse error.InvalidStream;
}
fn asString(v: Value) ![]const u8 {
    return if (v == .string) v.string else error.InvalidStream;
}
fn str(obj: Value, key: []const u8) ![]const u8 {
    return asString(try field(obj, key));
}
fn index(obj: Value) !usize {
    return indexOf(obj, "index");
}
fn indexOf(obj: Value, key: []const u8) !usize {
    const n = try field(obj, key);
    if (n != .integer or n.integer < 0 or n.integer >= 4096) return error.InvalidStreamIndex;
    return @intCast(n.integer);
}
fn array(v: Value) ![]const Value {
    return if (v == .array) v.array.items else error.InvalidStream;
}
fn completeChatUsage(raw: ?Value) bool {
    const usage = raw orelse return false;
    const input = get(usage, "prompt_tokens") orelse return false;
    const output = get(usage, "completion_tokens") orelse return false;
    const total = get(usage, "total_tokens") orelse return false;
    if (input != .integer or input.integer < 0 or output != .integer or output.integer < 0 or
        total != .integer or total.integer < 0) return false;
    return @as(u64, @intCast(input.integer)) + @as(u64, @intCast(output.integer)) ==
        @as(u64, @intCast(total.integer));
}

const Fragment = struct {
    id: []const u8 = "",
    name: std.ArrayList(u8) = .empty,
    args: std.ArrayList(u8) = .empty,
    full_args: bool = false,
    fn setId(self: *Fragment, a: Allocator, value: []const u8) !void {
        if (value.len == 0 or (self.id.len != 0 and !eq(self.id, value))) return error.InvalidToolCall;
        if (self.id.len == 0) self.id = try a.dupe(u8, value);
    }
};

const Decoder = struct {
    cfg: Config,
    a: Allocator,
    out: ai.wire.Completion,
    calls: std.ArrayList(Fragment) = .empty,
    signatures: std.ArrayList(?[]const u8) = .empty,
    signed: bool = false,
    usage: ?ai.Usage = null,
    refused: bool = false,
    stopped: bool = false,
    finished: bool = false,
    chat_terminal_usage_seen: bool = false,
    cutoff_text_only: bool = true,
    final_response: ?ai.ModelResponse = null,
    message_started: bool = false,
    block: ?enum { visible, tool, other } = null,
    block_index: usize = 0,
    separate_block: bool = false,
    response_part: ?usize = null,

    fn delta(self: *Decoder, part: []const u8) !void {
        if (part.len == 0) return;
        if (self.separate_block) {
            self.separate_block = false;
            if (self.out.text.items.len > 0) {
                try self.out.text.append(self.out.gpa, '\n');
                try self.cfg.sink.emit("\n");
            }
        }
        try self.out.text.appendSlice(self.out.gpa, part);
        try self.cfg.sink.emit(part);
    }

    fn chat(self: *Decoder, obj: Value) !void {
        const reported_usage = ai.Usage.parse(get(obj, "usage"), .openai);
        if (reported_usage) |u| self.usage = u;
        const choices = try array(try field(obj, "choices"));
        if (choices.len == 0) {
            if (self.cfg.chat_terminal_usage_at_eof and self.stopped)
                self.chat_terminal_usage_seen = reported_usage != null and completeChatUsage(get(obj, "usage"));
            return;
        }
        if (self.stopped or choices.len != 1) return error.InvalidStream;
        const first = choices[0];
        if (get(first, "index") != null and try index(first) != 0) return error.InvalidStreamIndex;
        if (self.cfg.output_cutoff != null and !ai.wire.chatChoiceZero(first)) self.cutoff_text_only = false;
        if (get(first, "delta")) |d| {
            try ai.wire.checkRole(d, "assistant");
            if (self.cfg.output_cutoff != null and !ai.wire.plainChatCutoffPayload(d)) self.cutoff_text_only = false;
            if (get(d, "refusal")) |v| if (v != .null) {
                self.refused = true;
            };
            for ([_][]const u8{ "content", "refusal" }) |key| {
                if (get(d, key)) |t| if (t != .null) try self.delta(try asString(t));
            }
            if (get(d, "tool_calls")) |list| {
                if (list != .null) for (try array(list)) |piece| {
                    const i = try index(piece);
                    if (i >= 128) return error.TooManyToolCalls;
                    while (self.calls.items.len <= i) try self.calls.append(self.a, .{});
                    const call = &self.calls.items[i];
                    if (get(piece, "id")) |id| if (id != .null) try call.setId(self.a, try asString(id));
                    if (get(piece, "type")) |kind| if (kind != .null and !eq(try asString(kind), "function")) return error.InvalidToolCall;
                    if (get(piece, "function")) |f| {
                        if (f != .object) return error.InvalidToolCall;
                        if (get(f, "name")) |name| if (name != .null) try call.name.appendSlice(self.a, try asString(name));
                        if (get(f, "arguments")) |args| if (args != .null) try call.args.appendSlice(self.a, try asString(args));
                    }
                };
            }
        }
        if (get(first, "finish_reason")) |v| {
            if (v == .null) return;
            ai.wire.checkFinish(.chat, v, self.calls.items.len) catch |err| {
                if (self.cfg.output_cutoff) |receipt| {
                    if (err == error.OutputTruncated and self.cutoff_text_only and !self.refused and
                        self.calls.items.len == 0 and ai.wire.chatLengthMarker(first))
                        receipt.streamed_bytes = self.out.text.items.len;
                }
                return err;
            };
            if (self.refused and self.calls.items.len > 0) return error.ProviderStopped;
            self.stopped = true;
        }
    }

    fn responses(self: *Decoder, obj: Value) !void {
        const event = try str(obj, "type");
        if (eq(event, "response.output_text.delta") or eq(event, "response.refusal.delta")) {
            if (eq(event, "response.refusal.delta")) self.refused = true;
            // Response parts map to separate text blocks in parseResponse.
            // Do not let streamed words silently fuse across block boundaries.
            if (get(obj, "output_index") != null or get(obj, "content_index") != null) {
                const part = (try indexOf(obj, "output_index")) * 4096 + try indexOf(obj, "content_index");
                if (self.response_part) |old| {
                    if (part < old) return error.InvalidStreamIndex;
                    if (part != old) self.separate_block = true;
                }
                self.response_part = part;
            }
            try self.delta(try str(obj, "delta"));
        } else if (eq(event, "response.completed")) {
            const raw = try std.json.Stringify.valueAlloc(self.a, try field(obj, "response"), .{});
            self.final_response = try ai.responses.parseResponse(self.out.gpa, raw);
            if (self.refused and self.final_response.?.tool_calls.len != 0) return error.ProviderStopped;
            const text = self.final_response.?.content;
            // A provider may send a partial text stream then include a final
            // suffix only in the completion. A conflicting transcript must
            // not commit a different answer or authorize any attached call.
            const shown = self.out.text.items;
            if (!std.mem.startsWith(u8, text, shown)) return error.InvalidStream;
            try self.cfg.sink.emit(text[shown.len..]);
            self.finished = true;
        } else if (eq(event, "response.incomplete")) return error.OutputTruncated else if (eq(event, "response.failed") or eq(event, "response.cancelled")) return error.ProviderStopped;
        // Input deltas for calls are never executable; the authoritative output
        // in response.completed is independently validated by parseResponse.
    }

    fn anthropic(self: *Decoder, obj: Value) !void {
        const event = try str(obj, "type");
        if (eq(event, "ping")) return;
        if (eq(event, "message_start")) {
            if (self.message_started) return error.InvalidStream;
            try ai.wire.checkRole(try field(obj, "message"), "assistant");
            self.message_started = true;
            self.usage = ai.Usage.parse(get(try field(obj, "message"), "usage"), .anthropic);
            return;
        }
        if (!self.message_started) return error.InvalidStream;
        if (eq(event, "message_stop")) {
            if (!self.stopped or self.block != null) return error.IncompleteStream;
            self.finished = true;
            return;
        }
        if (self.stopped) return error.InvalidStream;
        if (eq(event, "content_block_start")) {
            if (self.block != null or try index(obj) != self.block_index) return error.InvalidStreamIndex;
            const block = try field(obj, "content_block");
            const typ = try str(block, "type");
            if (eq(typ, "text")) {
                self.block = .visible;
                self.separate_block = true;
                if (get(block, "text")) |t| try self.delta(try asString(t));
            } else if (eq(typ, "tool_use")) {
                if (self.calls.items.len >= 128) return error.TooManyToolCalls;
                self.block = .tool;
                var call: Fragment = .{};
                try call.setId(self.a, try str(block, "id"));
                try call.name.appendSlice(self.a, try str(block, "name"));
                if (get(block, "input")) |input| {
                    if (input != .object) return error.InvalidToolArguments;
                    if (input.object.count() != 0) {
                        call.full_args = true;
                        try call.args.appendSlice(self.a, try std.json.Stringify.valueAlloc(self.a, input, .{}));
                    }
                }
                try self.calls.append(self.a, call);
            } else self.block = .other; // thinking and signatures are not user text
        } else if (eq(event, "content_block_delta")) {
            if (self.block == null or try index(obj) != self.block_index) return error.InvalidStreamIndex;
            const d = try field(obj, "delta");
            const kind = try str(d, "type");
            if (eq(kind, "text_delta")) {
                if (self.block != .visible) return error.InvalidStream;
                try self.delta(try str(d, "text"));
            } else if (eq(kind, "input_json_delta")) {
                if (self.block != .tool) return error.InvalidStream;
                const current = &self.calls.items[self.calls.items.len - 1];
                if (current.full_args) return error.InvalidToolArguments;
                try current.args.appendSlice(self.a, try str(d, "partial_json"));
            }
        } else if (eq(event, "content_block_stop")) {
            if (self.block == null or try index(obj) != self.block_index) return error.InvalidStreamIndex;
            if (self.block == .tool) {
                const current = &self.calls.items[self.calls.items.len - 1];
                if (current.args.items.len == 0) try current.args.appendSlice(self.a, "{}");
            }
            self.block = null;
            self.block_index += 1;
        } else if (eq(event, "message_delta")) {
            if (self.block != null) return error.IncompleteStream;
            try ai.wire.checkFinish(.anthropic, try field(try field(obj, "delta"), "stop_reason"), self.calls.items.len);
            self.stopped = true;
            if (get(obj, "usage")) |usage| {
                if (ai.Usage.parse(usage, .anthropic)) |total| self.usage = total else if (self.usage) |*u| {
                    const count = try field(usage, "output_tokens");
                    if (count != .integer or count.integer < 0) return error.InvalidStream;
                    u.output = @intCast(count.integer);
                    u.totalTokens = u.input +| u.output +| u.cacheRead +| u.cacheWrite;
                }
            }
        }
    }

    fn google(self: *Decoder, obj: Value) !void {
        if (ai.Usage.parse(get(obj, "usageMetadata"), .google)) |usage| self.usage = usage;
        const candidates = get(obj, "candidates") orelse {
            if (get(obj, "promptFeedback") != null) return error.ProviderStopped;
            if (get(obj, "usageMetadata") != null) return;
            return error.InvalidStream;
        };
        const list = try array(candidates);
        if (list.len == 0) return;
        if (list.len != 1 or self.stopped) return error.InvalidStream;
        const first = list[0];
        if (get(first, "index") != null and try index(first) != 0) return error.InvalidStreamIndex;
        if (get(first, "content")) |content| {
            try ai.wire.checkRole(content, "model");
            if (get(content, "parts")) |parts| for (try array(parts)) |part| {
                if (part != .object) return error.InvalidStream;
                if (get(part, "thought")) |t| {
                    if (t != .bool) return error.InvalidStream;
                    if (t.bool) continue;
                }
                if (get(part, "text")) |t| try self.delta(try asString(t));
                if (get(part, "functionCall")) |call| {
                    if (get(call, "partialArgs") != null or get(call, "willContinue") != null) return error.PartialToolCallNotSupported;
                    var buf: [80]u8 = undefined;
                    const id = if (get(call, "id")) |v| try asString(v) else try std.fmt.bufPrint(&buf, "google-{d}-{d}", .{ self.cfg.turn, self.signatures.items.len });
                    try self.out.addCall(id, try str(call, "name"), get(call, "args") orelse Value{ .object = .empty });
                    const sig = if (get(part, "thoughtSignature")) |v| try self.a.dupe(u8, try asString(v)) else null;
                    if (sig != null) self.signed = true;
                    try self.signatures.append(self.a, sig);
                }
            };
        }
        if (get(first, "finishReason")) |v| {
            try ai.wire.checkFinish(.google, v, self.out.calls.items.len);
            self.stopped = true;
        }
    }

    fn frame(self: *Decoder, raw: []const u8) !void {
        if (eq(raw, "[DONE]")) {
            if (!self.stopped or self.cfg.protocol != .chat) return error.IncompleteStream;
            self.finished = true;
            return;
        }
        try ai.wire.checkJson(self.out.gpa, raw);
        var value = try std.json.parseFromSlice(Value, self.out.gpa, raw, .{});
        defer value.deinit();
        const obj = value.value;
        if (obj != .object) return error.InvalidStream;
        if (get(obj, "error")) |v| if (v != .null) return error.ProviderStreamError;
        if (get(obj, "type")) |t| if (t == .string and eq(t.string, "error")) return error.ProviderStreamError;
        switch (self.cfg.protocol) {
            .chat => try self.chat(obj),
            .responses => try self.responses(obj),
            .anthropic => try self.anthropic(obj),
            .google => try self.google(obj),
        }
    }

    fn finish(self: *Decoder) !ai.ModelResponse {
        const usage_terminal = self.cfg.protocol == .chat and self.cfg.chat_terminal_usage_at_eof and self.stopped and
            self.chat_terminal_usage_seen and self.calls.items.len == 0 and self.out.calls.items.len == 0;
        if (!self.finished and !usage_terminal and !(self.cfg.protocol == .google and self.stopped)) return error.IncompleteStream;
        if (self.final_response) |v| {
            self.final_response = null;
            return v;
        }
        for (self.calls.items) |call| {
            if (call.id.len == 0 or call.name.items.len == 0 or call.args.items.len == 0) return error.InvalidToolCall;
            try self.out.addCall(call.id, call.name.items, try ai.wire.arguments(self.a, call.args.items));
        }
        var result = try self.out.finish(self.usage);
        errdefer result.deinit(self.out.gpa);
        if (self.signed) result.continuation = try std.json.Stringify.valueAlloc(self.out.gpa, .{ .model = self.cfg.model, .signatures = self.signatures.items }, .{});
        return result;
    }
};

pub fn read(gpa: Allocator, reader: *Io.Reader, cfg: Config) !ai.ModelResponse {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var decoder = Decoder{ .cfg = cfg, .a = scratch.allocator(), .out = .{ .gpa = gpa } };
    defer decoder.out.deinit();
    defer if (decoder.final_response) |*r| r.deinit(gpa);
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    var count: usize = 0;
    var frames: usize = 0;
    var after_cr = false;
    var first_line = true;
    while (!decoder.finished) {
        const ch = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        count += 1;
        if (count > ai.transport.max_response_bytes) return error.ResponseTooLarge;
        if (after_cr and ch == '\n') {
            after_cr = false;
            continue;
        }
        after_cr = ch == '\r';
        if (!after_cr and ch != '\n') {
            try line.append(gpa, ch);
            continue;
        }
        const bytes = if (first_line and std.mem.startsWith(u8, line.items, "\xef\xbb\xbf")) line.items[3..] else line.items;
        first_line = false;
        defer line.clearRetainingCapacity();
        if (bytes.len == 0) {
            if (data.items.len != 0) {
                frames += 1;
                if (frames > 65536) return error.TooManyStreamEvents;
                const payload = data.items[0 .. data.items.len - 1];
                if (std.mem.trim(u8, payload, " \t\r\n").len != 0) try decoder.frame(payload);
                data.clearRetainingCapacity();
            }
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, bytes, ':');
        if (!eq(bytes[0 .. colon orelse bytes.len], "data")) continue;
        const body = if (colon) |i| bytes[i + 1 ..] else "";
        try data.appendSlice(gpa, if (body.len != 0 and body[0] == ' ') body[1..] else body);
        try data.append(gpa, '\n');
    }
    if (line.items.len > 0 or data.items.len > 0) return error.IncompleteStream;
    return decoder.finish();
}

test "SSE frames handle comments, multiline JSON and split text without adding separators" {
    var input = Io.Reader.fixed(": heartbeat\r\nevent: chunk\r\ndata: {\"choices\":\r\ndata: [{\"delta\":{\"content\":\"he\"}}]}\r\n\r\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"llo\"},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":1}}\n\ndata: [DONE]\n\n");
    var result = try read(std.testing.allocator, &input, .{ .protocol = .chat, .sink = .{} });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("hello", result.content);
    try std.testing.expectEqual(@as(u64, 4), result.usage.?.totalTokens);
}

test "SSE does not release a valid-looking call when its terminal frame never arrives" {
    var input = Io.Reader.fixed("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"x\",\"function\":{\"name\":\"ls\",\"arguments\":\"{}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n");
    try std.testing.expectError(error.IncompleteStream, read(std.testing.allocator, &input, .{ .protocol = .chat, .sink = .{} }));
    var error_frame = Io.Reader.fixed("data: {\"error\":{\"message\":\"private fixture\"}}\n\n");
    try std.testing.expectError(error.ProviderStreamError, read(std.testing.allocator, &error_frame, .{ .protocol = .chat, .sink = .{} }));
}

test "SSE permits a leading UTF-8 BOM and CR, CRLF or LF boundaries without splitting CRLF" {
    for ([_][]const u8{ "\r", "\r\n", "\n" }) |ending| {
        const raw = try std.mem.join(std.testing.allocator, ending, &.{
            "\xef\xbb\xbfdata: {\"choices\":", "data: [{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}", "", "data: [DONE]", "", "",
        });
        defer std.testing.allocator.free(raw);
        var input = Io.Reader.fixed(raw);
        var result = try read(std.testing.allocator, &input, .{ .protocol = .chat, .sink = .{} });
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("ok", result.content);
    }
}

test "Anthropic visible block boundaries agree with the nonstreamed text projection" {
    const frames = [_][]const u8{
        \\{"type":"message_start","message":{}}
        ,
        \\{"type":"content_block_start","index":0,"content_block":{"type":"text","text":"alpha"}}
        ,
        \\{"type":"content_block_stop","index":0}
        ,
        \\{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}
        ,
        \\{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"be"}}
        ,
        \\{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"ta"}}
        ,
        \\{"type":"content_block_stop","index":1}
        ,
        \\{"type":"message_delta","delta":{"stop_reason":"end_turn"}}
        ,
        \\{"type":"message_stop"}
        ,
    };
    var raw: [1024]u8 = undefined;
    var stream = Io.Writer.fixed(&raw);
    for (frames) |row| try stream.print("data: {s}\n\n", .{row});
    var input = Io.Reader.fixed(stream.buffered());
    var result = try read(std.testing.allocator, &input, .{ .protocol = .anthropic, .sink = .{} });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("alpha\nbeta", result.content);
}

test "SSE handles bare and empty data fields without changing joined JSON" {
    const raw = ": keepalive\r\nevent: chunk\r\nid: ignored\r\nretry: 99\r\nData: ignored\r\n" ++
        "data\r\ndata:\r\n\r\n" ++
        "data\r\ndata: {\"choices\":\r\ndata:\r\ndata: [{\"delta\":{\"content\":\"joined\"},\"finish_reason\":\"stop\"}]}\r\n\r\n" ++
        "data:[DONE]\r\n\r\n";
    var input = Io.Reader.fixed(raw);
    var result = try read(std.testing.allocator, &input, .{ .protocol = .chat, .sink = .{} });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("joined", result.content);
}

test "SSE heartbeat data events count against the event cap without ending the response" {
    const frame = "data\n\n";
    const raw = try std.testing.allocator.alloc(u8, frame.len * 65537);
    defer std.testing.allocator.free(raw);
    for (0..65537) |i| @memcpy(raw[i * frame.len ..][0..frame.len], frame);
    var input = Io.Reader.fixed(raw);
    try std.testing.expectError(error.TooManyStreamEvents, read(std.testing.allocator, &input, .{ .protocol = .chat, .sink = .{} }));
}

test "Google stream cannot commit a stopped response with an unfinished empty event" {
    const stopped = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"done\"}]},\"finishReason\":\"STOP\"}]}\n\n";
    var complete = Io.Reader.fixed(stopped ++ "data:\n\n");
    var result = try read(std.testing.allocator, &complete, .{ .protocol = .google, .sink = .{} });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("done", result.content);

    var incomplete = Io.Reader.fixed(stopped ++ "data\n");
    try std.testing.expectError(error.IncompleteStream, read(std.testing.allocator, &incomplete, .{ .protocol = .google, .sink = .{} }));
}

test "Ant Ling can finish at EOF only after a stopped text choice and complete usage event" {
    const gpa = std.testing.allocator;
    const stopped = "data: {\"choices\":[{\"delta\":{\"content\":\"text finished\"},\"finish_reason\":\"stop\",\"index\":0}]}\n\n";
    const metered = "data: {\"choices\":[],\"usage\":{\"completion_tokens\":10,\"prompt_tokens\":20,\"total_tokens\":30}}";
    const cfg: Config = .{ .protocol = .chat, .sink = .{}, .chat_terminal_usage_at_eof = true };
    var valid = Io.Reader.fixed(stopped ++ metered ++ "\n\n");
    var result = try read(gpa, &valid, cfg);
    defer result.deinit(gpa);
    try std.testing.expectEqualStrings("text finished", result.content);
    try std.testing.expectEqual(@as(u64, 30), result.usage.?.totalTokens);
    try std.testing.expectEqual(@as(usize, 0), result.tool_calls.len);

    var generic = Io.Reader.fixed(stopped ++ metered ++ "\n\n");
    try std.testing.expectError(error.IncompleteStream, read(gpa, &generic, .{ .protocol = .chat, .sink = .{} }));
    var no_usage = Io.Reader.fixed(stopped);
    try std.testing.expectError(error.IncompleteStream, read(gpa, &no_usage, cfg));
    var partial_usage = Io.Reader.fixed(stopped ++ metered ++ "\n");
    try std.testing.expectError(error.IncompleteStream, read(gpa, &partial_usage, cfg));
    var early_usage = Io.Reader.fixed(metered ++ "\n\n" ++ stopped);
    try std.testing.expectError(error.IncompleteStream, read(gpa, &early_usage, cfg));
    var wrong_shape = Io.Reader.fixed(stopped ++ "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":20}}\n\n");
    try std.testing.expectError(error.IncompleteStream, read(gpa, &wrong_shape, cfg));

    var inferred_total = Io.Reader.fixed(stopped ++ "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":20,\"completion_tokens\":10}}\n\n");
    try std.testing.expectError(error.IncompleteStream, read(gpa, &inferred_total, cfg));
    var inconsistent_total = Io.Reader.fixed(stopped ++ "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":20,\"completion_tokens\":10,\"total_tokens\":29}}\n\n");
    try std.testing.expectError(error.IncompleteStream, read(gpa, &inconsistent_total, cfg));

    var standard_marker = Io.Reader.fixed(stopped ++ "data: [DONE]\n\n");
    var with_marker = try read(gpa, &standard_marker, cfg);
    defer with_marker.deinit(gpa);
    try std.testing.expectEqualStrings("text finished", with_marker.content);
}

test "split MiniMax Chat reasoning is hidden and only a complete visible stream is returned" {
    const t = std.testing;
    const Capture = struct {
        visible: std.ArrayList(u8) = .empty,
        fn append(raw: ?*anyopaque, text: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try self.visible.appendSlice(std.testing.allocator, text);
        }
        fn sink(self: *@This()) Sink {
            return .{ .ptr = self, .emitFn = append };
        }
    };
    const hidden = "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"reasoning_content\":\"opaque-fixture\"},\"finish_reason\":null}]}\n\n";
    const word = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"only visible\"},\"finish_reason\":null}]}\n\n";
    const stop = "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n";
    const length = "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}]}\n\n";
    const meter = "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":8,\"completion_tokens\":6,\"total_tokens\":14,\"prompt_tokens_details\":{\"cached_tokens\":5},\"completion_tokens_details\":{\"reasoning_tokens\":2}}}\n\n";
    const done = "data: [DONE]\n\n";
    var capture: Capture = .{};
    defer capture.visible.deinit(t.allocator);
    const cfg: Config = .{ .protocol = .chat, .sink = capture.sink() };

    var good = Io.Reader.fixed(hidden ++ word ++ stop ++ meter ++ done);
    var result = try read(t.allocator, &good, cfg);
    defer result.deinit(t.allocator);
    try t.expectEqualStrings("only visible", result.content);
    try t.expectEqualStrings(result.content, capture.visible.items);
    try t.expectEqual(@as(usize, 0), result.tool_calls.len);
    const usage = result.usage orelse return error.MissingFixtureUsage;
    try t.expectEqual(@as(u64, 3), usage.input);
    try t.expectEqual(@as(u64, 5), usage.cacheRead);
    try t.expectEqual(@as(u64, 6), usage.output);
    try t.expectEqual(@as(u64, 14), usage.totalTokens);
    try t.expectEqual(@as(u64, 2), usage.reasoning.?);
    try t.expect(usage.cost == null);

    capture.visible.clearRetainingCapacity();
    var incomplete = Io.Reader.fixed(hidden ++ word ++ stop ++ meter);
    try t.expectError(error.IncompleteStream, read(t.allocator, &incomplete, cfg));
    try t.expectEqualStrings("only visible", capture.visible.items);

    capture.visible.clearRetainingCapacity();
    var truncated = Io.Reader.fixed(hidden ++ length ++ done);
    try t.expectError(error.OutputTruncated, read(t.allocator, &truncated, cfg));
    try t.expectEqual(@as(usize, 0), capture.visible.items.len);

    var no_text = Io.Reader.fixed(hidden ++ stop ++ meter ++ done);
    try t.expectError(error.EmptyResponse, read(t.allocator, &no_text, cfg));
    try t.expectEqual(@as(usize, 0), capture.visible.items.len);
}
