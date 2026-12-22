//! print / json event stream / rpc JSONL modes.
const std = @import("std");
const Io = std.Io;
const agent_loop = @import("../agent/loop.zig");
const tui_render = @import("../tui/render.zig");
const notices = @import("notices.zig");
const Session = @import("../agent/session.zig").Session;
const openai_impl = @import("../ai/openai.zig");

const Inbox = @import("../agent/inbox.zig").Inbox;

/// The ordinary CLI has no input queue, but uses the same cooperative abort
/// path as RPC if its output disappears. Do not continue a tool loop after an
/// observed write failure or redirect sensitive output to stderr.
pub fn runVisible(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    client: @import("../ai/root.zig").ModelClient,
    store: *@import("../agent/session.zig").Store,
    prompt: []const u8,
    config: agent_loop.AgentConfig,
    emitter: anytype,
) !agent_loop.RunResult {
    std.debug.assert(config.inbox == null);
    var queue = Inbox{ .io = io, .gpa = gpa };
    defer queue.deinit();
    queue.begin(0);
    defer queue.finish();
    var cfg = config;
    cfg.inbox = &queue;
    emitter.delivery = .{ .queue = &queue };
    defer emitter.delivery.queue = null;
    const Handler = @TypeOf(emitter.*);
    var result = agent_loop.runStored(gpa, io, cwd, client, store, prompt, cfg, Handler.onEvent, emitter) catch |err| return emitter.delivery.err orelse err;
    errdefer result.deinit(gpa);
    if (emitter.delivery.err) |err| return err;
    return result;
}

// This private emitter delegates the old delivery path, including its abort.
// The assistant and done events only match allocations from this invocation.
const CollectedEmitter = struct {
    delivery: Delivery = .{},
    printer: PrintEmitter,
    receipt: *openai_impl.CliSettledReceipt,

    pub fn onEvent(ctx: ?*anyopaque, event: agent_loop.AgentEvent) void {
        const self: *CollectedEmitter = @ptrCast(@alignCast(ctx.?));
        if (self.delivery.err == null) self.printer.render(event) catch |err| self.delivery.failed(err);
        if (self.delivery.err != null) return self.receipt.clear();
        switch (event.kind) {
            .assistant => self.receipt.assistant(event.text),
            .done => self.receipt.done(event.text),
            .text_delta, .tool_call, .turn_limit => self.receipt.clear(),
            else => {},
        }
    }
};

const collected_line_feeds = "\n" ** 128;

fn writeCollectedText(output: anytype, text: []const u8, layout: ?openai_impl.CliSettledReceipt.Layout) !void {
    const authored = layout orelse return output.line(text);
    if (authored.count > authored.gaps.len or
        authored.leading > collected_line_feeds.len or authored.trailing > collected_line_feeds.len) return output.line(text);
    const gaps = authored.gaps[0..authored.count];
    var previous: usize = 0;
    for (gaps) |gap| {
        if (gap.after <= previous or gap.after >= text.len or text[gap.after - 1] != '\n' or
            gap.lines == 0 or gap.lines > collected_line_feeds.len) return output.line(text);
        previous = gap.after;
    }

    if (authored.leading != 0) try output.blanks(authored.leading);
    var begin: usize = 0;
    for (gaps) |gap| {
        // Keep the original separator in the safe-text call before adding
        // blank lines. In particular, never split a CR/LF pair.
        try output.text(text[begin..gap.after]);
        try output.blanks(gap.lines);
        begin = gap.after;
    }
    try output.line(text[begin..]);
    if (authored.trailing != 0) try output.blanks(authored.trailing);
}

const CollectedConsole = struct {
    io: Io,

    fn text(self: CollectedConsole, bytes: []const u8) !void {
        try tui_render.writeText(self.io, bytes);
    }

    fn line(self: CollectedConsole, bytes: []const u8) !void {
        try tui_render.printLine(self.io, bytes);
    }

    fn blanks(self: CollectedConsole, count: usize) !void {
        try tui_render.writeAll(self.io, collected_line_feeds[0..count]);
    }
};

fn renderFinalCollected(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    client: @import("../ai/root.zig").ModelClient,
    store: *@import("../agent/session.zig").Store,
    prompt: []const u8,
    config: *agent_loop.AgentConfig,
    receipt: *openai_impl.CliSettledReceipt,
    output: anytype,
) !void {
    defer receipt.clear();
    std.debug.assert(!config.stream and !config.verbose);
    var emitter = CollectedEmitter{ .printer = .{ .io = io }, .receipt = receipt };
    var result = try runVisible(gpa, io, cwd, client, store, prompt, config.*, &emitter);
    defer result.deinit(gpa);
    config.max_turns -|= result.turns;
    if (result.hit_turn_limit) return error.TurnLimit;
    // runVisible has already checked delivery and runStored saved. Match the
    // owned final allocation again; a producer-only receipt is insufficient.
    try writeCollectedText(output, result.final_text, receipt.take(result.final_text));
}

/// Print only the final collected ordinary text using the already selected
/// client. The bounded receipt remains private to that same invocation.
pub fn printFinalCollectedChat(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    client: @import("../ai/root.zig").ModelClient,
    source: *openai_impl.OpenAIClient,
    store: *@import("../agent/session.zig").Store,
    prompt: []const u8,
    config: *agent_loop.AgentConfig,
) !void {
    var receipt: openai_impl.CliSettledReceipt = .{};
    var captured = openai_impl.CliCollectedClient{ .source = source, .receipt = &receipt };
    return renderFinalCollected(gpa, io, cwd, captured.client(client) orelse client, store, prompt, config, &receipt, CollectedConsole{ .io = io });
}

const Delivery = struct {
    queue: ?*Inbox = null,
    err: ?anyerror = null,

    fn failed(self: *Delivery, err: anyerror) void {
        self.err = err;
        if (self.queue) |q| _ = q.abort();
    }
};

pub const JsonEmitter = struct {
    delivery: Delivery = .{},
    io: Io,

    pub fn emit(self: JsonEmitter, kind: []const u8, fields: anytype) !void {
        var aw: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
        defer aw.deinit();
        try aw.writer.writeAll("{\"type\":");
        try std.json.Stringify.value(kind, .{}, &aw.writer);
        inline for (std.meta.fields(@TypeOf(fields))) |f| {
            const val = @field(fields, f.name);
            const present = if (@typeInfo(f.type) == .optional) val != null else true;
            if (present) {
                try aw.writer.writeByte(',');
                try std.json.Stringify.value(f.name, .{}, &aw.writer);
                try aw.writer.writeByte(':');
                try std.json.Stringify.value(val, .{ .emit_null_optional_fields = false }, &aw.writer);
            }
        }
        try aw.writer.writeAll("}\n");
        try tui_render.writeAll(self.io, aw.written());
    }

    pub fn onEvent(ctx: ?*anyopaque, event: agent_loop.AgentEvent) void {
        const self: *JsonEmitter = @ptrCast(@alignCast(ctx.?));
        if (self.delivery.err == null) self.render(event) catch |err| self.delivery.failed(err);
    }

    fn render(self: *JsonEmitter, event: agent_loop.AgentEvent) !void {
        const kind = switch (event.kind) {
            .user => "user",
            .text_delta => "text_delta",
            .assistant => "assistant",
            .tool_call => "tool_call",
            .tool_result => "tool_result",
            .compaction_start => return self.emit("compaction_start", .{ .reason = @as([]const u8, "threshold") }),
            .compaction_end => return self.emit("compaction_end", .{
                .reason = @as([]const u8, "threshold"),
                .changed = event.compacted != null,
                .isError = event.is_error,
            }),
            .auto_retry_start => return self.emit("auto_retry_start", .{
                .attempt = event.attempt,
                .maxAttempts = event.max_attempts,
                .delayMs = event.delay_ms,
                .errorMessage = event.text,
            }),
            .auto_retry_end => return self.emit("auto_retry_end", .{
                .success = !event.is_error,
                .attempt = event.attempt,
                .finalError = event.text,
            }),
            .done => "done",
            .turn_limit => "turn_limit",
        };
        // Whitelist the public fields. Never serialize a session entry
        // wholesale: it may hold provider-only continuation state.
        const entry = event.entry;
        try self.emit(kind, .{
            .text = event.text,
            .name = event.name,
            .id = event.id,
            .isError = event.is_error,
            .entryId = if (entry) |e| e.id else null,
            .parentId = if (entry) |e| e.parent_id else null,
            .timestamp = if (entry) |e| e.timestamp_ms else event.request_timestamp_ms,
            .durationMs = if (entry) |e| e.duration_ms else null,
            .model = if (entry) |e| e.model else null,
            .api = if (entry) |e| e.api else null,
            .provider = if (entry) |e| e.provider else null,
            .usage = if (entry) |e| e.usage else null,
            .diff = if (event.details) |d| d.diff else null,
            .firstChangedLine = if (event.details) |d| d.firstChangedLine else null,
            .truncated = if (event.details) |d| d.truncated else null,
            .truncation = event.truncation,
            .searchDetails = event.search_details,
        });
    }
};

pub const PrintEmitter = struct {
    pub const CodeStream = @import("../tui/stream_code_indent.zig").Stream;

    delivery: Delivery = .{},
    io: Io,
    verbose: bool = false,
    stream: bool = false,
    has_text: bool = false,
    markdown_code_indent: @import("../tui/markdown.zig").CodeIndent = .{},
    output_pad: bool = false,
    diagrams: ?*@import("../tui/mermaid.zig").Stream = null,
    code_stream: ?*CodeStream = null,
    stream_trailing_cr: bool = false,
    notice_settings: notices.Preferences = .{},
    notice_session: ?*const Session = null,

    pub fn onEvent(ctx: ?*anyopaque, event: agent_loop.AgentEvent) void {
        const self: *PrintEmitter = @ptrCast(@alignCast(ctx.?));
        if (self.delivery.err == null) self.render(event) catch |err| self.delivery.failed(err);
    }

    // Batch the already-owned presentation before the existing sanitizer.
    // Keep a CR at a write boundary until we know whether it belongs to LF.
    const TextBatch = struct {
        io: Io,
        trailing_cr: *bool,
        storage: [4096]u8 = undefined,
        len: usize = 0,

        fn send(self: *TextBatch, bytes: []const u8) !void {
            var text = bytes;
            if (text.len == 0) return;
            if (self.trailing_cr.*) {
                self.trailing_cr.* = false;
                if (text[0] == '\n') {
                    try tui_render.writeText(self.io, "\r\n");
                    text = text[1..];
                } else try tui_render.writeText(self.io, "\r");
            }
            if (text.len == 0) return;
            if (text[text.len - 1] == '\r') {
                self.trailing_cr.* = true;
                text = text[0 .. text.len - 1];
            }
            if (text.len != 0) try tui_render.writeText(self.io, text);
        }

        pub fn writeAll(self: *TextBatch, text: []const u8) !void {
            if (text.len > self.storage.len - self.len) {
                try self.flush();
                if (text.len > self.storage.len) return self.send(text);
            }
            @memcpy(self.storage[self.len..][0..text.len], text);
            self.len += text.len;
        }

        fn flush(self: *TextBatch) !void {
            try self.send(self.storage[0..self.len]);
            self.len = 0;
        }

        fn finish(self: *TextBatch) !void {
            try self.flush();
            if (self.trailing_cr.*) try tui_render.writeText(self.io, "\r");
            self.trailing_cr.* = false;
        }
    };

    fn writeStreamText(self: *PrintEmitter, text: []const u8) !void {
        const code = self.code_stream orelse return tui_render.writeText(self.io, text);
        var batch: TextBatch = .{ .io = self.io, .trailing_cr = &self.stream_trailing_cr };
        try code.push(&batch, text, self.markdown_code_indent);
        try batch.flush();
    }

    pub fn finishDiagrams(self: *PrintEmitter, completed: bool) !void {
        if (self.delivery.err != null) return;
        const projection = self.diagrams orelse return;
        var presented: Io.Writer.Allocating = .init(std.heap.page_allocator);
        defer presented.deinit();
        try projection.finish(&presented.writer, self.output_pad, completed);
        if (presented.written().len != 0) try self.writeStreamText(presented.written());
    }

    pub fn finishPresentation(self: *PrintEmitter, completed: bool) !void {
        if (self.delivery.err != null) return;
        try self.finishDiagrams(completed);
        if (self.code_stream) |code| {
            var batch: TextBatch = .{ .io = self.io, .trailing_cr = &self.stream_trailing_cr };
            try code.finish(&batch, self.markdown_code_indent, completed);
            try batch.finish();
        }
    }

    fn render(self: *PrintEmitter, event: agent_loop.AgentEvent) !void {
        switch (event.kind) {
            .auto_retry_start => std.debug.print("pi: retry {d}/{d} after {d} ms ({s})\n", .{
                event.attempt, event.max_attempts, event.delay_ms, event.text,
            }),
            .text_delta => {
                self.has_text = true;
                if (self.diagrams) |projection| {
                    var presented: Io.Writer.Allocating = .init(std.heap.page_allocator);
                    defer presented.deinit();
                    try projection.push(&presented.writer, event.text, self.output_pad);
                    if (presented.written().len != 0) try self.writeStreamText(presented.written());
                } else try self.writeStreamText(event.text);
            },
            .assistant => {
                if (self.stream) {
                    try self.finishPresentation(true);
                    if (self.has_text) try tui_render.writeAll(self.io, "\n");
                    self.has_text = false;
                } else if (self.verbose) try tui_render.renderAssistantPresented(self.io, event.text, self.markdown_code_indent, self.output_pad);
                if (self.notice_settings.cache_misses) if (self.notice_session) |session| {
                    if (event.entry) |entry| if (notices.cacheDrop(session, entry)) |drop| {
                        var text: [128]u8 = undefined;
                        try tui_render.printLine(self.io, try std.fmt.bufPrint(&text, "Cache usage: provider reported {d} → {d} cache-read tokens.", .{ drop.previous, drop.current }));
                    };
                };
            },
            .compaction_end => {
                if (self.notice_settings.compaction_costs and event.compacted != null and !event.is_error)
                    try tui_render.printLine(self.io, notices.compaction_note);
            },
            .tool_call => {
                if (self.verbose) try tui_render.renderToolCall(self.io, event.name, event.text);
            },
            .tool_result => {
                if (self.verbose) {
                    try tui_render.renderToolResult(self.io, event.name, event.text, event.is_error);
                    if (event.details) |details| {
                        try tui_render.writeText(self.io, details.diff);
                        if (details.truncated) try tui_render.printLine(self.io, "[edit preview truncated]");
                    }
                }
            },
            else => {},
        }
    }
};

pub const RpcRequest = struct {
    id: []const u8,
    method: []const u8,
    params_prompt: ?[]const u8 = null,
};

/// Parse one JSONL RPC line: {id, method, params}
pub fn parseRpcLine(gpa: std.mem.Allocator, line: []const u8) !RpcRequest {
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, line, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidRpc;
    const id_v = parsed.value.object.get("id") orelse return error.InvalidRpc;
    const method_v = parsed.value.object.get("method") orelse return error.InvalidRpc;
    const id = switch (id_v) {
        .string => |s| try gpa.dupe(u8, s),
        .integer => |i| try std.fmt.allocPrint(gpa, "{d}", .{i}),
        else => return error.InvalidRpc,
    };
    errdefer gpa.free(id);
    if (method_v != .string) return error.InvalidRpc;
    var prompt: ?[]const u8 = null;
    errdefer if (prompt) |p| gpa.free(p);
    if (parsed.value.object.get("params")) |params| {
        if (params == .object) {
            if (params.object.get("prompt") orelse params.object.get("text")) |p| {
                if (p == .string) prompt = try gpa.dupe(u8, p.string);
            }
        } else if (params == .string) {
            prompt = try gpa.dupe(u8, params.string);
        }
    }
    return .{
        .id = id,
        .method = try gpa.dupe(u8, method_v.string),
        .params_prompt = prompt,
    };
}

pub fn freeRpcRequest(gpa: std.mem.Allocator, req: *RpcRequest) void {
    gpa.free(req.id);
    gpa.free(req.method);
    if (req.params_prompt) |p| gpa.free(p);
    req.* = undefined;
}

pub fn writeRpcResult(io: Io, id: []const u8, result_text: []const u8) !void {
    var aw: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer aw.deinit();
    try aw.writer.writeAll("{\"id\":");
    try std.json.Stringify.value(id, .{}, &aw.writer);
    try aw.writer.writeAll(",\"result\":");
    try std.json.Stringify.value(result_text, .{}, &aw.writer);
    try aw.writer.writeAll("}\n");
    try tui_render.writeAll(io, aw.written());
}

pub fn writeRpcError(io: Io, id: []const u8, message: []const u8) !void {
    var aw: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer aw.deinit();
    try aw.writer.writeAll("{\"id\":");
    try std.json.Stringify.value(id, .{}, &aw.writer);
    try aw.writer.writeAll(",\"error\":");
    try std.json.Stringify.value(message, .{}, &aw.writer);
    try aw.writer.writeAll("}\n");
    try tui_render.writeAll(io, aw.written());
}

test "parse rpc prompt" {
    const gpa = std.testing.allocator;
    var req = try parseRpcLine(gpa,
        \\{"id":"1","method":"prompt","params":{"prompt":"hi"}}
    );
    defer freeRpcRequest(gpa, &req);
    try std.testing.expectEqualStrings("1", req.id);
    try std.testing.expectEqualStrings("prompt", req.method);
    try std.testing.expectEqualStrings("hi", req.params_prompt.?);
}

test "ordinary collected Chat preserves authored empty blocks only after the final saved result" {
    const t = std.testing;
    const gpa = t.allocator;
    const ai = @import("../ai/root.zig");
    const Store = @import("../agent/session.zig").Store;
    try t.expectEqual(@as(usize, 3), @typeInfo(ai.openai).@"struct".decls.len);
    try t.expect(ai.openai.OpenAIClient == openai_impl.OpenAIClient);
    try t.expect(&ai.openai.parseOpenAIResponse == &openai_impl.parseOpenAIResponse);
    try t.expect(&ai.openai.buildRequestBody == &openai_impl.buildRequestBody);
    try t.expect(!@hasDecl(ai.openai, "CliSettledReceipt"));

    const Script = struct {
        frames: []const []const u8,
        receipt: ?*openai_impl.CliSettledReceipt = null,
        index: usize = 0,

        fn client(self: *@This()) ai.ModelClient {
            return .{ .ptr = self, .completeFn = complete, .streamFn = stream };
        }

        fn complete(ptr: *anyopaque, a: std.mem.Allocator, _: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            try std.testing.expectEqualStrings("[]", tools_json);
            if (self.index == self.frames.len) return error.TestUnexpectedResult;
            const frame = self.frames[self.index];
            self.index += 1;
            if (self.receipt) |receipt| return openai_impl.parseCliCollectedResponse(a, frame, receipt);
            return ai.openai.parseOpenAIResponse(a, frame);
        }

        fn stream(_: *anyopaque, _: std.mem.Allocator, _: []const ai.ChatMessage, _: []const u8, _: ai.sse.Sink) anyerror!ai.ModelResponse {
            return error.TestUnexpectedResult;
        }

        fn abortBefore(_: ?*anyopaque) anyerror!void {
            return error.Aborted;
        }
    };

    const CaptureWriter = struct {
        writer: *Io.Writer,

        fn text(self: @This(), bytes: []const u8) !void {
            try tui_render.safeText(self.writer, bytes);
        }

        fn line(self: @This(), bytes: []const u8) !void {
            try self.text(bytes);
            try self.writer.writeByte('\n');
        }

        fn blanks(self: @This(), count: usize) !void {
            try self.writer.writeAll(collected_line_feeds[0..count]);
        }
    };

    const earlier =
        \\{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":[{"type":"text","text":"earlier prompt"},{"type":"text","text":""}]}}]}
    ;
    const tool =
        \\{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","content":[{"type":"text","text":""},{"type":"text","text":"earlier tool response"}],"tool_calls":[{"id":"fixture-denied","type":"function","function":{"name":"fictional-disabled","arguments":"{}"}}]}}]}
    ;
    const settled =
        \\{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":[{"type":"text","text":""},{"type":"text","text":"alpha\u000d"},{"type":"text"},{"type":"reasoning","text":"fictional nonvisible"},{"type":"output_text","text":""},{"type":"output_text","text":"β"},{"type":"text","text":""}]}}]}
    ;
    const all_empty =
        \\{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":[{"type":"text","text":""}]}}]}
    ;
    const cutoff =
        \\{"choices":[{"finish_reason":"length","message":{"role":"assistant","content":[{"type":"text","text":""},{"type":"text","text":"incomplete fixture"}]}}]}
    ;
    const malformed =
        \\{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":[{"type":"text","text":""},0]}}]}
    ;
    const implicit =
        \\{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":[{"type":"text","text":""},{"text":"legacy fixture"}]}}]}
    ;
    const refusal =
        \\{"choices":[{"finish_reason":"stop","message":{"role":"assistant","refusal":"fictional refusal","content":[{"type":"text","text":""},{"type":"text","text":"answer"}]}}]}
    ;
    const too_many = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":[" ++
        ("{\"type\":\"text\",\"text\":\"\"}," ** 129) ++
        "{\"type\":\"text\",\"text\":\"bounded fixture\"}]}}]}";

    var store: Store = .{ .session = try Session.init(gpa, "fictional-print-layout", "."), .dir = "." };
    defer store.deinit();
    var cfg: agent_loop.AgentConfig = .{ .tool_filter = .{ .no_tools = true } };
    var first = Script{ .frames = &.{earlier} };
    var plain = PrintEmitter{ .io = t.io };
    var discarded = try runVisible(gpa, t.io, ".", first.client(), &store, "fictional earlier prompt", cfg, &plain);
    defer discarded.deinit(gpa);
    cfg.max_turns -|= discarded.turns;
    try t.expectEqualStrings("earlier prompt", discarded.final_text);
    try t.expectEqual(@as(usize, 1), first.index);

    var receipt: openai_impl.CliSettledReceipt = .{};
    var final = Script{ .frames = &.{ tool, settled }, .receipt = &receipt };
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const writer = CaptureWriter{ .writer = &out.writer };
    try renderFinalCollected(gpa, t.io, ".", final.client(), &store, "fictional final prompt", &cfg, &receipt, writer);
    try t.expectEqualStrings("\nalpha\n\nβ\n\n", out.written());
    try t.expectEqual(@as(usize, 2), final.index);
    const history = store.session.entries.items;
    try t.expectEqual(@as(usize, 6), history.len);
    try t.expectEqualStrings("earlier tool response", history[3].content);
    try t.expectEqualStrings("tool disabled: fictional-disabled", history[4].content);
    try t.expect(history[4].is_error);
    try t.expectEqualStrings("alpha\r\nβ", history[5].content);
    try t.expect(receipt.take(history[5].content) == null);

    // A second allocation with the same settled bytes is not this result.
    var identified = try openai_impl.parseCliCollectedResponse(gpa, settled, &receipt);
    defer identified.deinit(gpa);
    receipt.assistant(identified.content);
    const selected = try gpa.dupe(u8, identified.content);
    defer gpa.free(selected);
    receipt.done(selected);
    try t.expect(receipt.take(identified.content) == null);
    try t.expect(receipt.take(selected) == null);

    for ([_]struct { frame: []const u8, expected: []const u8 }{
        .{ .frame = implicit, .expected = "legacy fixture\n" },
        .{ .frame = refusal, .expected = "answer\nfictional refusal\n" },
        .{ .frame = too_many, .expected = "bounded fixture\n" },
    }) |case| {
        const start = out.written().len;
        var one = Script{ .frames = &.{case.frame}, .receipt = &receipt };
        cfg.max_turns = 2;
        try renderFinalCollected(gpa, t.io, ".", one.client(), &store, "fictional flat fallback", &cfg, &receipt, writer);
        try t.expectEqualStrings(case.expected, out.written()[start..]);
    }

    for ([_]struct { frame: []const u8, failure: anyerror }{
        .{ .frame = all_empty, .failure = error.EmptyResponse },
        .{ .frame = cutoff, .failure = error.OutputTruncated },
        .{ .frame = malformed, .failure = error.InvalidResponse },
    }) |case| {
        const start = out.written().len;
        var one = Script{ .frames = &.{case.frame}, .receipt = &receipt };
        cfg.max_turns = 2;
        try t.expectError(case.failure, renderFinalCollected(gpa, t.io, ".", one.client(), &store, "fictional refused response", &cfg, &receipt, writer));
        try t.expectEqual(start, out.written().len);
    }

    const before_abort = out.written().len;
    var should_not_enter = Script{ .frames = &.{settled}, .receipt = &receipt };
    cfg.before_request = Script.abortBefore;
    try t.expectError(error.Aborted, renderFinalCollected(gpa, t.io, ".", should_not_enter.client(), &store, "fictional aborted request", &cfg, &receipt, writer));
    try t.expectEqual(@as(usize, 0), should_not_enter.index);
    try t.expectEqual(before_abort, out.written().len);
    cfg.before_request = null;

    const before_limit = out.written().len;
    var only_tool = Script{ .frames = &.{tool}, .receipt = &receipt };
    cfg.max_turns = 1;
    try t.expectError(error.TurnLimit, renderFinalCollected(gpa, t.io, ".", only_tool.client(), &store, "fictional limit", &cfg, &receipt, writer));
    try t.expectEqual(before_limit, out.written().len);

    const before_chunks = out.written().len;
    var mock = try ai.mock.MockModel.loadFromJson(gpa, "[{\"chunks\":[\"ab\",\"cd\"]}]");
    defer mock.deinit(gpa);
    cfg.max_turns = 2;
    try renderFinalCollected(gpa, t.io, ".", mock.client(), &store, "fictional old mock", &cfg, &receipt, writer);
    try t.expectEqualStrings("abcd\n", out.written()[before_chunks..]);
}
