//! print / json event stream / rpc JSONL modes.
const std = @import("std");
const Io = std.Io;
const agent_loop = @import("../agent/loop.zig");
const tui_render = @import("../tui/render.zig");
const notices = @import("notices.zig");
const Session = @import("../agent/session.zig").Session;
const openai_impl = @import("../ai/openai.zig");
const anthropic_impl = @import("../ai/anthropic_private.zig");
const google_impl = @import("../ai/google_private.zig");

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

fn writeGoogleCollectedText(output: anytype, text: []const u8, view: openai_impl.CliSettledReceipt.Layout.Google) !void {
    const limit = openai_impl.CliSettledReceipt.Layout.Google.max_bytes;
    if (view.count == 0 or view.count > view.pieces.len or text.len > limit) return output.line(text);
    var visible: [limit]u8 = undefined;
    var used: usize = 0;
    defer @memset(visible[0..used], 0);
    var flat_end: usize = 0;

    for (view.pieces[0..view.count], 0..) |piece, i| {
        const start: usize = piece.start;
        const len: usize = piece.len;
        const synthetic_lf = flat_end != 0 and len != 0;
        if (synthetic_lf and (flat_end >= text.len or text[flat_end] != '\n')) return output.line(text);
        if (start != flat_end + @as(usize, @intFromBool(synthetic_lf)) or start > text.len or
            len > text.len - start or (i == 0 and !piece.new_block)) return output.line(text);
        if (i != 0 and piece.new_block) {
            if (used == limit) return output.line(text);
            visible[used] = '\n';
            used += 1;
        }
        if (len > limit - used) return output.line(text);
        @memcpy(visible[used .. used + len], text[start .. start + len]);
        used += len;
        flat_end = start + len;
    }
    if (flat_end != text.len) return output.line(text);
    // Sanitize once so an authored CR/LF can span two adjacent pieces.
    return output.line(visible[0..used]);
}

fn writeCollectedText(output: anytype, text: []const u8, layout: ?openai_impl.CliSettledReceipt.Layout) !void {
    const authored = layout orelse return output.line(text);
    if (authored.google) |view| return writeGoogleCollectedText(output, text, view);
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
    return renderFinalCollectedWithCutoff(gpa, io, cwd, client, store, prompt, config, receipt, null, output);
}

fn renderFinalCollectedWithCutoff(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    client: @import("../ai/root.zig").ModelClient,
    store: *@import("../agent/session.zig").Store,
    prompt: []const u8,
    config: *agent_loop.AgentConfig,
    receipt: *openai_impl.CliSettledReceipt,
    cutoff: ?*openai_impl.CliResponsesCutoff,
    output: anytype,
) !void {
    defer receipt.clear();
    if (cutoff) |bound| bound.reset();
    defer if (cutoff) |bound| bound.reset();
    std.debug.assert(!config.stream and !config.verbose);
    var emitter = CollectedEmitter{ .printer = .{ .io = io }, .receipt = receipt };
    var result = runVisible(gpa, io, cwd, client, store, prompt, config.*, &emitter) catch |err| {
        if (err == error.OutputTruncated and emitter.delivery.err == null) {
            if (cutoff) |bound| {
                const prefix = bound.take();
                if (prefix.len != 0) output.line(prefix) catch {};
            }
        }
        return err;
    };
    defer result.deinit(gpa);
    config.max_turns -|= result.turns;
    if (result.hit_turn_limit) return error.TurnLimit;
    // runVisible has already checked delivery and runStored saved. Match the
    // owned final allocation again; a producer-only receipt is insufficient.
    try writeCollectedText(output, result.final_text, receipt.take(result.final_text));
}

const CollectedSource = union(enum) {
    chat: *openai_impl.OpenAIClient,
    messages: *@import("../ai/root.zig").anthropic.AnthropicClient,
    google: *@import("../ai/root.zig").google.GoogleClient,
};

fn renderOwnedFinalCollected(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    client: @import("../ai/root.zig").ModelClient,
    source: CollectedSource,
    store: *@import("../agent/session.zig").Store,
    prompt: []const u8,
    config: *agent_loop.AgentConfig,
    output: anytype,
) !void {
    var receipt: openai_impl.CliSettledReceipt = .{};
    switch (source) {
        inline else => |owner, family| {
            const Capture = switch (family) {
                .chat => openai_impl.CliCollectedClient,
                .messages => anthropic_impl.CollectedClient,
                .google => google_impl.CollectedClient,
            };
            // The selected client and its private receipt stay on this stack
            // until the existing post-save writer has accepted the final result.
            var captured: Capture = .{ .source = owner, .receipt = &receipt };
            return renderFinalCollected(gpa, io, cwd, captured.client(client) orelse client, store, prompt, config, &receipt, output);
        },
    }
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
    return renderOwnedFinalCollected(gpa, io, cwd, client, .{ .chat = source }, store, prompt, config, CollectedConsole{ .io = io });
}

pub fn printFinalCollectedResponsesCutoff(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    client: @import("../ai/root.zig").ModelClient,
    source: *openai_impl.OpenAIClient,
    store: *@import("../agent/session.zig").Store,
    prompt: []const u8,
    config: *agent_loop.AgentConfig,
    requested_tokens: usize,
) !void {
    var bytes: [openai_impl.CliResponsesCutoff.max_collected_bytes]u8 = undefined;
    defer @memset(bytes[0..], 0);
    var receipt: openai_impl.CliSettledReceipt = .{};
    var cutoff = openai_impl.CliResponsesCutoff{ .requested_tokens = requested_tokens, .buffer = &bytes };
    var captured = openai_impl.CliCollectedClient{ .source = source, .receipt = &receipt, .responses_cutoff = &cutoff };
    const admitted = captured.client(client) orelse return error.ExpectedChatOutputCutoff;
    return renderFinalCollectedWithCutoff(gpa, io, cwd, admitted, store, prompt, config, &receipt, &cutoff, CollectedConsole{ .io = io });
}

/// Use the same selected-client writer for existing collected Messages text.
/// The candidate is not returned and cannot outlive this one print call.
pub fn printFinalCollectedMessages(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    client: @import("../ai/root.zig").ModelClient,
    source: *@import("../ai/root.zig").anthropic.AnthropicClient,
    store: *@import("../agent/session.zig").Store,
    prompt: []const u8,
    config: *agent_loop.AgentConfig,
) !void {
    return renderOwnedFinalCollected(gpa, io, cwd, client, .{ .messages = source }, store, prompt, config, CollectedConsole{ .io = io });
}

pub fn printFinalCollectedMessagesCutoff(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    client: @import("../ai/root.zig").ModelClient,
    source: *@import("../ai/root.zig").anthropic.AnthropicClient,
    store: *@import("../agent/session.zig").Store,
    prompt: []const u8,
    config: *agent_loop.AgentConfig,
    requested_tokens: usize,
) !void {
    if (config.stream or config.verbose) return error.ExpectedChatOutputCutoff;
    var bytes: [openai_impl.CliCollectedOutputLimit.max_collected_bytes]u8 = undefined;
    defer @memset(bytes[0..], 0);
    var receipt: openai_impl.CliSettledReceipt = .{};
    var cutoff = openai_impl.CliCollectedOutputLimit{ .requested_tokens = requested_tokens, .buffer = &bytes };
    var captured = anthropic_impl.CollectedClient{ .source = source, .receipt = &receipt, .cutoff = &cutoff };
    const admitted = captured.client(client) orelse return error.ExpectedChatOutputCutoff;
    return renderFinalCollectedWithCutoff(gpa, io, cwd, admitted, store, prompt, config, &receipt, &cutoff, CollectedConsole{ .io = io });
}

/// Use the existing final collected writer for the selected Google client.
pub fn printFinalCollectedGoogle(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    client: @import("../ai/root.zig").ModelClient,
    source: *@import("../ai/root.zig").google.GoogleClient,
    store: *@import("../agent/session.zig").Store,
    prompt: []const u8,
    config: *agent_loop.AgentConfig,
) !void {
    return renderOwnedFinalCollected(gpa, io, cwd, client, .{ .google = source }, store, prompt, config, CollectedConsole{ .io = io });
}

pub fn printFinalCollectedGoogleCutoff(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    client: @import("../ai/root.zig").ModelClient,
    source: *@import("../ai/root.zig").google.GoogleClient,
    store: *@import("../agent/session.zig").Store,
    prompt: []const u8,
    config: *agent_loop.AgentConfig,
    requested_tokens: usize,
) !void {
    if (config.stream or config.verbose) return error.ExpectedChatOutputCutoff;
    var bytes: [openai_impl.CliCollectedOutputLimit.max_collected_bytes]u8 = undefined;
    defer @memset(bytes[0..], 0);
    var receipt: openai_impl.CliSettledReceipt = .{};
    var cutoff = openai_impl.CliCollectedOutputLimit{ .requested_tokens = requested_tokens, .buffer = &bytes };
    var captured = google_impl.CollectedClient{ .source = source, .receipt = &receipt, .cutoff = &cutoff };
    const admitted = captured.client(client) orelse return error.ExpectedChatOutputCutoff;
    return renderFinalCollectedWithCutoff(gpa, io, cwd, admitted, store, prompt, config, &receipt, &cutoff, CollectedConsole{ .io = io });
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

test "ordinary collected Messages preserves authored final blanks and refuses output on failure" {
    const t = std.testing;
    const gpa = t.allocator;
    const ai = @import("../ai/root.zig");
    const Store = @import("../agent/session.zig").Store;
    try t.expectEqual(@as(usize, 4), @typeInfo(ai.anthropic).@"struct".decls.len);
    try t.expect(@hasDecl(ai.anthropic, "AnthropicClient"));
    try t.expect(@hasDecl(ai.anthropic, "convertToolsToAnthropic"));
    try t.expect(@hasDecl(ai.anthropic, "parseAnthropicResponse"));
    try t.expect(@hasDecl(ai.anthropic, "buildRequestBody"));
    try t.expect(!@hasDecl(ai.anthropic, "CollectedClient"));

    const Script = struct {
        receipt: *openai_impl.CliSettledReceipt,
        frames: []const []const u8,
        index: usize = 0,

        fn client(self: *@This()) ai.ModelClient {
            return .{ .ptr = self, .completeFn = complete };
        }

        fn complete(ptr: *anyopaque, a: std.mem.Allocator, _: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            try std.testing.expectEqualStrings("[]", tools_json);
            if (self.index == self.frames.len) return error.TestUnexpectedResult;
            const frame = self.frames[self.index];
            self.index += 1;
            return anthropic_impl.parseResponse(a, frame, self.receipt);
        }
    };

    const Capture = struct {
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

    const settled =
        \\{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":""},{"type":"text","text":"alpha\u000d"},{"type":"thinking"},{"type":"text","text":""},{"type":"text","text":"β"},{"type":"text","text":""}]}
    ;
    const plain =
        \\{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"alpha\u000d"},{"type":"text","text":"β"}]}
    ;
    const tool =
        \\{"role":"assistant","stop_reason":"tool_use","content":[{"type":"text","text":"fictional waiting text"},{"type":"text","text":""},{"type":"tool_use","id":"fixture-denied","name":"fictional-disabled","input":{}}]}
    ;
    const all_empty =
        \\{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":""}]}
    ;
    const missing_text =
        \\{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":""},{"type":"text"}]}
    ;
    const cut =
        \\{"role":"assistant","stop_reason":"max_tokens","content":[{"type":"text","text":""},{"type":"text","text":"fictional incomplete text"}]}
    ;

    var legacy = try ai.anthropic.parseAnthropicResponse(gpa, settled);
    defer legacy.deinit(gpa);
    try t.expectEqualStrings("alpha\r\nβ", legacy.content);
    try t.expectEqual(@as(usize, 0), legacy.tool_calls.len);

    var receipt: openai_impl.CliSettledReceipt = .{};
    var client: ai.anthropic.AnthropicClient = .{
        .gpa = gpa,
        .io = t.io,
        .api_key = "",
        .base_url = ai.providers.defaultBaseUrl(.anthropic),
        .model = "fictional-selected",
    };
    var unrelated = client;
    var capture_client = anthropic_impl.CollectedClient{ .source = &client, .receipt = &receipt };
    // Check the actual owner binding without making any request.
    try t.expect(capture_client.client(client.client()) != null);
    try t.expect(capture_client.client(unrelated.client()) == null);

    var store: Store = .{ .session = try Session.init(gpa, "fictional-messages-rows", "."), .dir = "." };
    defer store.deinit();
    var config: agent_loop.AgentConfig = .{ .tool_filter = .{ .no_tools = true } };
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const writer = Capture{ .writer = &out.writer };

    var script = Script{ .receipt = &receipt, .frames = &.{ tool, settled } };
    try renderFinalCollected(gpa, t.io, ".", script.client(), &store, "fictional collected prompt", &config, &receipt, writer);
    try t.expectEqual(@as(usize, 2), script.index);
    try t.expectEqualStrings("\nalpha\n\nβ\n\n", out.written());
    const rows = store.session.entries.items;
    try t.expectEqual(@as(usize, 4), rows.len);
    try t.expectEqualStrings("fictional waiting text", rows[1].content);
    try t.expectEqualStrings("tool disabled: fictional-disabled", rows[2].content);
    try t.expect(rows[2].is_error);
    try t.expectEqualStrings(legacy.content, rows[3].content);
    try t.expect(receipt.take(rows[3].content) == null);

    const plain_start = out.written().len;
    var without_blanks = Script{ .receipt = &receipt, .frames = &.{plain} };
    config.max_turns = 2;
    try renderFinalCollected(gpa, t.io, ".", without_blanks.client(), &store, "fictional without blanks", &config, &receipt, writer);
    try t.expectEqualStrings("alpha\nβ\n", out.written()[plain_start..]);

    for ([_]struct { frame: []const u8, failure: anyerror }{
        .{ .frame = all_empty, .failure = error.EmptyResponse },
        .{ .frame = missing_text, .failure = error.InvalidResponse },
        .{ .frame = cut, .failure = error.OutputTruncated },
    }) |case| {
        const start = out.written().len;
        var refused = Script{ .receipt = &receipt, .frames = &.{case.frame} };
        config.max_turns = 2;
        try t.expectError(case.failure, renderFinalCollected(gpa, t.io, ".", refused.client(), &store, "fictional refused reply", &config, &receipt, writer));
        try t.expectEqual(@as(usize, 1), refused.index);
        try t.expectEqual(start, out.written().len);
    }

    const SaveDenial = struct {
        const path = "fictional-collected-save-refused.jsonl";
        checks: usize = 0,
        creates: usize = 0,
        exact_inputs: bool = true,

        fn access(ctx: ?*anyopaque, _: Io.Dir, name: []const u8, options: Io.Dir.AccessOptions) Io.Dir.AccessError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.checks += 1;
            self.exact_inputs = self.exact_inputs and std.mem.eql(u8, name, path) and
                options.follow_symlinks and !options.read and !options.write and !options.execute;
            return error.FileNotFound;
        }

        fn create(
            ctx: ?*anyopaque,
            _: Io.Dir,
            name: []const u8,
            options: Io.Dir.CreateFileAtomicOptions,
        ) Io.Dir.CreateFileAtomicError!Io.File.Atomic {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.creates += 1;
            self.exact_inputs = self.exact_inputs and std.mem.eql(u8, name, path) and options.make_path and !options.replace;
            return error.AccessDenied;
        }

        fn now(_: ?*anyopaque, _: Io.Clock) Io.Timestamp {
            return .zero;
        }
    };

    // Fail the original final save after the settled decoder and assistant/done
    // events. No callback ever delegates to a real filesystem.
    var refused_save: SaveDenial = .{};
    var vtable = Io.failing.vtable.*;
    vtable.dirAccess = SaveDenial.access;
    vtable.dirCreateFileAtomic = SaveDenial.create;
    vtable.now = SaveDenial.now;
    const inert_io: Io = .{ .userdata = &refused_save, .vtable = &vtable };
    var unsaved: Store = .{ .session = try Session.init(gpa, "fictional-messages-save-refusal", "."), .dir = "." };
    defer unsaved.deinit();
    unsaved.path = try gpa.dupe(u8, SaveDenial.path);
    var unable_to_save = Script{ .receipt = &receipt, .frames = &.{settled} };
    const before_save_refusal = out.written().len;
    config.max_turns = 2;
    try t.expectError(error.AccessDenied, renderFinalCollected(gpa, inert_io, ".", unable_to_save.client(), &unsaved, "fictional refused save", &config, &receipt, writer));
    try t.expectEqual(@as(usize, 1), unable_to_save.index);
    try t.expectEqual(@as(usize, 2), refused_save.checks);
    try t.expectEqual(@as(usize, 1), refused_save.creates);
    try t.expect(refused_save.exact_inputs);
    try t.expectEqual(@as(usize, 2), unsaved.session.entries.items.len);
    try t.expectEqualStrings(legacy.content, unsaved.session.entries.items[1].content);
    try t.expect(unsaved.session.dirty and !unsaved.exists and unsaved.session.saved_hash == null);
    try t.expect(receipt.candidate == null and receipt.terminal == null);
    try t.expectEqual(before_save_refusal, out.written().len);
}

test "ordinary collected Google preserves authored final blanks and keeps hidden and rejected data out" {
    const t = std.testing;
    const a = t.allocator;
    const ai = @import("../ai/root.zig");
    const Store = @import("../agent/session.zig").Store;
    try t.expectEqual(@as(usize, 3), @typeInfo(ai.google).@"struct".decls.len);
    try t.expect(!@hasDecl(ai.google, "CollectedClient"));

    const Script = struct {
        receipt: *openai_impl.CliSettledReceipt,
        frames: []const []const u8,
        index: usize = 0,

        fn client(self: *@This()) ai.ModelClient {
            return .{ .ptr = self, .completeFn = complete };
        }

        fn complete(ptr: *anyopaque, gpa: std.mem.Allocator, messages: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            try std.testing.expectEqualStrings("[]", tools_json);
            if (self.index == self.frames.len) return error.TestUnexpectedResult;
            const frame = self.frames[self.index];
            self.index += 1;
            return google_impl.parseForModel(gpa, frame, "gemini-3-fictional", messages.len, self.receipt);
        }

        fn abortBefore(_: ?*anyopaque) anyerror!void {
            return error.Aborted;
        }
    };

    const Capture = struct {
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

    const tool =
        \\{"candidates":[{"finishReason":"STOP","content":{"role":"model","parts":[{"text":""},{"text":"fictional earlier text"},{"functionCall":{"id":"fixture-denied","name":"fictional-disabled","args":{}},"thoughtSignature":"fictional-signed-opaque"}]}}]}
    ;
    const settled =
        \\{"candidates":[{"finishReason":"STOP","content":{"role":"model","parts":[{"thought":true,"text":"fictional hidden text"},{"text":""},{"text":"alpha\u000d"},{"thought":true,"text":""},{"thought":false,"text":""},{"text":"β"},{"text":""}]}}]}
    ;
    const mixed =
        \\{"candidates":[{"finishReason":"STOP","content":{"role":"model","parts":[{"text":""},{"text":"still flat","thoughtSignature":"fictional uncounted metadata"}]}}]}
    ;
    const all_empty =
        \\{"candidates":[{"finishReason":"STOP","content":{"role":"model","parts":[{"text":""}]}}]}
    ;
    const malformed =
        \\{"candidates":[{"finishReason":"STOP","content":{"role":"model","parts":[{"text":""},{"thought":"false","text":"unadmitted"}]}}]}
    ;
    const cutoff =
        \\{"candidates":[{"finishReason":"MAX_TOKENS","content":{"role":"model","parts":[{"text":""},{"text":"fictional partial text"}]}}]}
    ;

    var legacy = try ai.google.parseGoogleResponse(a, settled);
    defer legacy.deinit(a);
    try t.expectEqualStrings("alpha\r\nβ", legacy.content);
    try t.expectEqual(@as(usize, 0), legacy.tool_calls.len);
    try t.expect(legacy.continuation == null);

    var receipt: openai_impl.CliSettledReceipt = .{};
    var owned: ai.google.GoogleClient = .{
        .gpa = a,
        .io = t.io,
        .api_key = "",
        .base_url = ai.providers.defaultBaseUrl(.google),
        .model = "gemini-3-fictional",
    };
    var other = owned;
    var captured = google_impl.CollectedClient{ .source = &owned, .receipt = &receipt };
    try t.expect(captured.client(owned.client()) != null);
    try t.expect(captured.client(other.client()) == null);

    var store: Store = .{ .session = try Session.init(a, "fictional-google-rows", "."), .dir = "." };
    defer store.deinit();
    var config: agent_loop.AgentConfig = .{
        .api = "google-generative-ai",
        .model = "gemini-3-fictional",
        .provider = "google",
        .tool_filter = .{ .no_tools = true },
    };
    var out: Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const writer = Capture{ .writer = &out.writer };
    var script = Script{ .receipt = &receipt, .frames = &.{ tool, settled } };
    try renderFinalCollected(a, t.io, ".", script.client(), &store, "fictional complete prompt", &config, &receipt, writer);
    try t.expectEqual(@as(usize, 2), script.index);
    try t.expectEqualStrings("alpha\nβ\n", out.written());
    const history = store.session.entries.items;
    try t.expectEqual(@as(usize, 4), history.len);
    try t.expectEqualStrings("fictional earlier text", history[1].content);
    try t.expectEqualStrings("{\"model\":\"gemini-3-fictional\",\"signatures\":[\"fictional-signed-opaque\"]}", history[1].continuation.?);
    try t.expectEqualStrings("tool disabled: fictional-disabled", history[2].content);
    try t.expect(history[2].is_error);
    try t.expectEqualStrings(legacy.content, history[3].content);
    try t.expect(receipt.candidate == null and receipt.terminal == null);

    const fallback_start = out.written().len;
    var ambiguous = Script{ .receipt = &receipt, .frames = &.{mixed} };
    config.max_turns = 2;
    try renderFinalCollected(a, t.io, ".", ambiguous.client(), &store, "fictional mixed shape", &config, &receipt, writer);
    try t.expectEqualStrings("still flat\n", out.written()[fallback_start..]);

    for ([_]struct { frame: []const u8, failure: anyerror }{
        .{ .frame = all_empty, .failure = error.EmptyResponse },
        .{ .frame = malformed, .failure = error.InvalidResponse },
        .{ .frame = cutoff, .failure = error.OutputTruncated },
    }) |case| {
        const before_failure = out.written().len;
        var refused = Script{ .receipt = &receipt, .frames = &.{case.frame} };
        config.max_turns = 2;
        try t.expectError(case.failure, renderFinalCollected(a, t.io, ".", refused.client(), &store, "fictional refused reply", &config, &receipt, writer));
        try t.expectEqual(@as(usize, 1), refused.index);
        try t.expectEqual(before_failure, out.written().len);
        try t.expect(receipt.candidate == null and receipt.terminal == null);
    }

    const before_abort = out.written().len;
    var stopped = Script{ .receipt = &receipt, .frames = &.{settled} };
    config.before_request = Script.abortBefore;
    try t.expectError(error.Aborted, renderFinalCollected(a, t.io, ".", stopped.client(), &store, "fictional stopped before request", &config, &receipt, writer));
    try t.expectEqual(@as(usize, 0), stopped.index);
    try t.expectEqual(before_abort, out.written().len);
}

test "ordinary collected Google groups settled visible pieces only across real thought boundaries" {
    const t = std.testing;
    const a = t.allocator;
    const ai = @import("../ai/root.zig");
    const Store = @import("../agent/session.zig").Store;

    const Script = struct {
        receipt: *openai_impl.CliSettledReceipt,
        frame: []const u8,
        entered: usize = 0,

        fn client(self: *@This()) ai.ModelClient {
            return .{ .ptr = self, .completeFn = complete };
        }

        fn complete(ptr: *anyopaque, gpa: std.mem.Allocator, messages: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.entered += 1;
            try t.expectEqualStrings("[]", tools_json);
            return google_impl.parseForModel(gpa, self.frame, "gemini-3-fictional", messages.len, self.receipt);
        }
    };

    const Capture = struct {
        writer: *Io.Writer,
        lines: *usize,

        fn text(_: @This(), _: []const u8) !void {
            return error.TestUnexpectedResult;
        }

        fn line(self: @This(), bytes: []const u8) !void {
            self.lines.* += 1;
            try tui_render.safeText(self.writer, bytes);
            try self.writer.writeByte('\n');
        }

        fn blanks(_: @This(), _: usize) !void {
            return error.TestUnexpectedResult;
        }
    };

    const adjacent =
        \\{"candidates":[{"finishReason":"STOP","content":{"role":"model","parts":[{"text":""},{"text":"one"},{"text":""},{"text":"two","thoughtSignature":"fictional-opaque"}]}}]}
    ;
    const separated =
        \\{"candidates":[{"finishReason":"STOP","content":{"role":"model","parts":[{"text":"alpha\r"},{"text":"\nβ","thoughtSignature":"fictional-signed-visible"},{"text":""},{"thought":true,"text":"fictional hidden first"},{"text":""},{"thought":true,"text":"fictional hidden second"},{"text":"end"}]}}]}
    ;
    const ambiguous =
        \\{"candidates":[{"finishReason":"STOP","content":{"role":"model","parts":[{"text":"left"},{"text":"right","thoughtSignature":{"malformed":true}}]}}]}
    ;
    const above_piece_bound = "{\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"role\":\"model\",\"parts\":[" ++
        "{\"text\":\"x\"}," ** 64 ++ "{\"text\":\"y\"}]}}]}";

    var receipt: openai_impl.CliSettledReceipt = .{};
    var store: Store = .{ .session = try Session.init(a, "fictional-google-assembled-groups", "."), .dir = "." };
    defer store.deinit();
    var config: agent_loop.AgentConfig = .{
        .api = "google-generative-ai",
        .model = "gemini-3-fictional",
        .provider = "google",
        .tool_filter = .{ .no_tools = true },
        .max_turns = 8,
    };
    var out: Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var lines: usize = 0;
    const writer = Capture{ .writer = &out.writer, .lines = &lines };

    for ([_]struct { frame: []const u8, old_flat: []const u8, visible: []const u8 }{
        .{ .frame = adjacent, .old_flat = "one\ntwo", .visible = "onetwo\n" },
        .{ .frame = separated, .old_flat = "alpha\r\n\nβ\nend", .visible = "alpha\nβ\n\nend\n" },
        .{ .frame = ambiguous, .old_flat = "left\nright", .visible = "left\nright\n" },
        .{ .frame = above_piece_bound, .old_flat = "x\n" ** 64 ++ "y", .visible = "x\n" ** 64 ++ "y\n" },
    }) |case| {
        var legacy = try ai.google.parseGoogleResponse(a, case.frame);
        defer legacy.deinit(a);
        try t.expectEqualStrings(case.old_flat, legacy.content);
        try t.expect(legacy.continuation == null and legacy.tool_calls.len == 0);
        const before_text = out.written().len;
        const before_lines = lines;
        const before_entries = store.session.entries.items.len;
        var run = Script{ .receipt = &receipt, .frame = case.frame };
        try renderFinalCollected(a, t.io, ".", run.client(), &store, "fictional grouped output", &config, &receipt, writer);
        try t.expectEqual(@as(usize, 1), run.entered);
        try t.expectEqual(before_lines + 1, lines);
        try t.expectEqualStrings(case.visible, out.written()[before_text..]);
        const entries = store.session.entries.items;
        try t.expectEqual(before_entries + 2, entries.len);
        try t.expectEqualStrings(case.old_flat, entries[entries.len - 1].content);
        try t.expect(entries[entries.len - 1].continuation == null and store.path == null);
        try t.expect(receipt.candidate == null and receipt.terminal == null);
    }

    // A bad later span must not publish a partially assembled result.
    var broken: openai_impl.CliSettledReceipt.Layout.Google = .{};
    try t.expect(broken.add(0, 4, true));
    try t.expect(broken.add(4, 5, false));
    broken.pieces[1].start = 4;
    const start = out.written().len;
    const before_lines = lines;
    try writeCollectedText(writer, "left\nright", .{ .google = broken });
    try t.expectEqual(before_lines + 1, lines);
    try t.expectEqualStrings("left\nright\n", out.written()[start..]);
}

test "ordinary collected fixed provider owners keep a different admitted client on flat output" {
    const t = std.testing;
    const a = t.allocator;
    const ai = @import("../ai/root.zig");
    const Store = @import("../agent/session.zig").Store;
    const Capture = struct {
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

    // None is the admitted client. Their I/O cannot make a real request
    // even if a future implementation mistakenly substitutes one.
    var chat: ai.openai.OpenAIClient = .{
        .gpa = a,
        .io = Io.failing,
        .api_key = "",
        .base_url = ai.providers.defaultBaseUrl(.openai),
        .model = "fictional-chat",
    };
    var messages: ai.anthropic.AnthropicClient = .{
        .gpa = a,
        .io = Io.failing,
        .api_key = "",
        .base_url = ai.providers.defaultBaseUrl(.anthropic),
        .model = "fictional-messages",
    };
    var google: ai.google.GoogleClient = .{
        .gpa = a,
        .io = Io.failing,
        .api_key = "",
        .base_url = ai.providers.defaultBaseUrl(.google),
        .model = "fictional-google",
    };
    const owners = [_]CollectedSource{
        .{ .chat = &chat },
        .{ .messages = &messages },
        .{ .google = &google },
    };
    for (owners) |source| {
        var mock = try ai.mock.MockModel.loadFromJson(a, "[{\"content\":\"admitted offline answer\"}]");
        defer mock.deinit(a);
        var store: Store = .{ .session = try Session.init(a, "fictional-other-client", "."), .dir = "." };
        defer store.deinit();
        var config: agent_loop.AgentConfig = .{ .tool_filter = .{ .no_tools = true } };
        var out: Io.Writer.Allocating = .init(a);
        defer out.deinit();
        try renderOwnedFinalCollected(a, t.io, ".", mock.client(), source, &store, "fictional owner mismatch", &config, Capture{ .writer = &out.writer });
        try t.expectEqual(@as(usize, 1), mock.index);
        try t.expectEqualStrings("admitted offline answer\n", out.written());
        try t.expectEqual(@as(usize, 2), store.session.entries.items.len);
        try t.expectEqualStrings("admitted offline answer", store.session.entries.items[1].content);
    }
}

test "ordinary collected built-in xAI uses settled message groups without accepting a cutoff" {
    const t = std.testing;
    const a = t.allocator;
    const ai = @import("../ai/root.zig");
    const Store = @import("../agent/session.zig").Store;

    const Script = struct {
        owner: *const ai.openai.OpenAIClient,
        receipt: *openai_impl.CliSettledReceipt,
        frame: []const u8,
        entered: usize = 0,

        fn client(self: *@This()) ai.ModelClient {
            return .{ .ptr = self, .completeFn = complete };
        }

        fn complete(ptr: *anyopaque, gpa: std.mem.Allocator, _: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.entered += 1;
            try t.expectEqualStrings("[]", tools_json);
            return openai_impl.parseCliCollectedResponses(self.owner, gpa, self.frame, self.receipt);
        }
    };
    const Capture = struct {
        writer: *Io.Writer,
        line_count: *usize,

        fn text(_: @This(), _: []const u8) !void {
            return error.TestUnexpectedResult;
        }

        fn line(self: @This(), bytes: []const u8) !void {
            self.line_count.* += 1;
            try tui_render.safeText(self.writer, bytes);
            try self.writer.writeByte('\n');
        }

        fn blanks(_: @This(), _: usize) !void {
            return error.TestUnexpectedResult;
        }
    };
    const settled =
        \\{"status":"completed","output":[{"type":"message","id":"msg-fictional-xai","role":"assistant","status":"completed","content":[{"type":"output_text","text":"grok ","logprobs":null,"annotations":[]},{"type":"output_text","text":"reply","logprobs":null,"annotations":[]}]},{"type":"reasoning","summary":[{"type":"summary_text","text":"fictional private text"}]},{"type":"message","role":"assistant","status":"completed","content":[]},{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"last","logprobs":[],"annotations":[]}]}]}
    ;
    const incomplete =
        \\{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"message","role":"assistant","status":"incomplete","content":[{"type":"output_text","text":"fictional private cutoff","annotations":[]}]}],"usage":{"output_tokens":17}}
    ;
    const flat = "grok \nreply\nlast";
    var legacy = try ai.responses.parseResponse(a, settled);
    defer legacy.deinit(a);
    try t.expectEqualStrings(flat, legacy.content);
    try t.expect(legacy.continuation == null and legacy.tool_calls.len == 0);

    var owner: ai.openai.OpenAIClient = .{
        .gpa = a,
        .io = Io.failing,
        .api_key = "",
        .base_url = ai.providers.defaultBaseUrl(.xai),
        .model = "fictional-xai-responses",
        .api = .responses,
        .scoped_responses_text = true,
        .max_output_tokens = 17,
    };
    var foreign = owner;
    foreign.base_url = "https://example.invalid/v1";
    var unscoped = owner;
    unscoped.scoped_responses_text = false;
    var forced = owner;
    forced.prefer_native_responses_sse = true;
    var original_openai = owner;
    original_openai.base_url = ai.providers.defaultBaseUrl(.openai);
    original_openai.scoped_responses_text = false;

    var receipt: openai_impl.CliSettledReceipt = .{};
    var owned = openai_impl.CliCollectedClient{ .source = &owner, .receipt = &receipt };
    try t.expect(owned.client(owner.client()) != null);
    try t.expect(owned.client(foreign.client()) == null);
    var foreign_probe = openai_impl.CliCollectedClient{ .source = &foreign, .receipt = &receipt };
    try t.expect(foreign_probe.client(foreign.client()) == null);
    var forced_probe = openai_impl.CliCollectedClient{ .source = &forced, .receipt = &receipt };
    try t.expect(forced_probe.client(forced.client()) == null);
    var unscoped_probe = openai_impl.CliCollectedClient{ .source = &unscoped, .receipt = &receipt };
    try t.expect(unscoped_probe.client(unscoped.client()) == null);

    var bytes: [64]u8 = undefined;
    var cutoff = openai_impl.CliResponsesCutoff{ .requested_tokens = 17, .buffer = &bytes };
    owned.responses_cutoff = &cutoff;
    try t.expect(owned.client(owner.client()) == null);
    var old_cutoff_owner = openai_impl.CliCollectedClient{ .source = &original_openai, .receipt = &receipt, .responses_cutoff = &cutoff };
    try t.expect(old_cutoff_owner.client(original_openai.client()) != null);
    try t.expectError(error.OutputTruncated, openai_impl.parseCapturedCliResponses(&owner, a, incomplete, &receipt, &cutoff, 17));
    try t.expect(cutoff.take().len == 0 and receipt.candidate == null);

    var store: Store = .{ .session = try Session.init(a, "fictional-xai-groups", "."), .dir = "." };
    defer store.deinit();
    var config: agent_loop.AgentConfig = .{
        .api = "openai-responses",
        .model = "fictional-xai-responses",
        .provider = "xai",
        .tool_filter = .{ .no_tools = true },
        .max_turns = 8,
    };
    var out: Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var lines: usize = 0;
    const writer = Capture{ .writer = &out.writer, .line_count = &lines };

    for ([_]struct { owner: *const ai.openai.OpenAIClient, visible: []const u8 }{
        .{ .owner = &owner, .visible = "grok reply\n\nlast\n" },
        .{ .owner = &foreign, .visible = flat ++ "\n" },
        .{ .owner = &forced, .visible = flat ++ "\n" },
        .{ .owner = &unscoped, .visible = flat ++ "\n" },
        .{ .owner = &original_openai, .visible = flat ++ "\n" },
    }) |case| {
        const before_text = out.written().len;
        const before_lines = lines;
        const before_entries = store.session.entries.items.len;
        var script = Script{ .owner = case.owner, .receipt = &receipt, .frame = settled };
        try renderFinalCollected(a, t.io, ".", script.client(), &store, "fictional xAI completed message items", &config, &receipt, writer);
        try t.expectEqual(@as(usize, 1), script.entered);
        try t.expectEqual(before_lines + 1, lines);
        try t.expectEqualStrings(case.visible, out.written()[before_text..]);
        const entries = store.session.entries.items;
        try t.expectEqual(before_entries + 2, entries.len);
        try t.expectEqualStrings(flat, entries[entries.len - 1].content);
        try t.expect(entries[entries.len - 1].continuation == null and store.path == null);
        try t.expect(receipt.candidate == null and receipt.terminal == null);
    }
}

test "ordinary collected Responses prints one block per completed assistant message item" {
    const t = std.testing;
    const a = t.allocator;
    const ai = @import("../ai/root.zig");
    const Store = @import("../agent/session.zig").Store;

    const Script = struct {
        owner: *const ai.openai.OpenAIClient,
        receipt: *openai_impl.CliSettledReceipt,
        frame: []const u8,
        entered: usize = 0,

        fn client(self: *@This()) ai.ModelClient {
            return .{ .ptr = self, .completeFn = complete };
        }

        fn complete(ptr: *anyopaque, gpa: std.mem.Allocator, _: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.entered += 1;
            try t.expectEqualStrings("[]", tools_json);
            return openai_impl.parseCliCollectedResponses(self.owner, gpa, self.frame, self.receipt);
        }
    };

    const Capture = struct {
        writer: *Io.Writer,
        lines: *usize,

        fn text(_: @This(), _: []const u8) !void {
            return error.TestUnexpectedResult;
        }

        fn line(self: @This(), bytes: []const u8) !void {
            self.lines.* += 1;
            try tui_render.safeText(self.writer, bytes);
            try self.writer.writeByte('\n');
        }

        fn blanks(_: @This(), _: usize) !void {
            return error.TestUnexpectedResult;
        }
    };

    const ordinary =
        \\{"status":"completed","output":[{"type":"message","id":"fictional-first","role":"assistant","status":"completed","content":[{"type":"output_text","text":"a"},{"type":"output_text","text":""},{"type":"output_text","text":"b"}]},{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"c"}]}]}
    ;
    const separated =
        \\{"status":"completed","output":[{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":""},{"type":"output_text","text":"first\r"},{"type":"output_text","text":"\njoin","annotations":[]},{"type":"output_text","text":""}]},{"type":"reasoning","summary":[{"type":"summary_text","text":"fictional hidden"}]},{"type":"message","role":"assistant","status":"completed","content":[]},{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":""},{"type":"output_text","text":""}]},{"type":"message","id":"fictional-last","phase":"final_answer","role":"assistant","status":"completed","content":[{"type":"output_text","text":"last"},{"type":"output_text","text":""}]}]}
    ;
    const ambiguous =
        \\{"status":"completed","output":[{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"left"},{"type":"output_text","text":"right","annotations":{"fictional":"unknown shape"}}]}]}
    ;
    const entirely_empty =
        \\{"status":"completed","output":[{"type":"message","role":"assistant","status":"completed","content":[]},{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":""}]}]}
    ;
    var owner: ai.openai.OpenAIClient = .{
        .gpa = a,
        .io = Io.failing,
        .api_key = "",
        .base_url = ai.providers.defaultBaseUrl(.openai),
        .model = "fictional-responses-groups",
        .api = .responses,
    };
    var receipt: openai_impl.CliSettledReceipt = .{};
    var store: Store = .{ .session = try Session.init(a, "fictional-responses-message-groups", "."), .dir = "." };
    defer store.deinit();
    var config: agent_loop.AgentConfig = .{
        .api = "openai-responses",
        .model = "fictional-responses-groups",
        .provider = "openai",
        .tool_filter = .{ .no_tools = true },
        .max_turns = 8,
    };
    var out: Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var lines: usize = 0;
    const writer = Capture{ .writer = &out.writer, .lines = &lines };

    for ([_]struct { frame: []const u8, flat: []const u8, visible: []const u8 }{
        .{ .frame = ordinary, .flat = "a\nb\nc", .visible = "ab\nc\n" },
        .{ .frame = separated, .flat = "first\r\n\njoin\nlast", .visible = "first\njoin\n\n\nlast\n" },
        .{ .frame = ambiguous, .flat = "left\nright", .visible = "left\nright\n" },
    }) |case| {
        var legacy = try ai.responses.parseResponse(a, case.frame);
        defer legacy.deinit(a);
        try t.expectEqualStrings(case.flat, legacy.content);
        try t.expect(legacy.continuation == null and legacy.tool_calls.len == 0);
        const before_text = out.written().len;
        const before_lines = lines;
        const before_entries = store.session.entries.items.len;
        var script = Script{ .owner = &owner, .receipt = &receipt, .frame = case.frame };
        try renderFinalCollected(a, t.io, ".", script.client(), &store, "fictional completed message items", &config, &receipt, writer);
        try t.expectEqual(@as(usize, 1), script.entered);
        try t.expectEqual(before_lines + 1, lines);
        try t.expectEqualStrings(case.visible, out.written()[before_text..]);
        const entries = store.session.entries.items;
        try t.expectEqual(before_entries + 2, entries.len);
        try t.expectEqualStrings(case.flat, entries[entries.len - 1].content);
        try t.expect(entries[entries.len - 1].continuation == null and store.path == null);
        try t.expect(receipt.candidate == null and receipt.terminal == null);
    }

    const before_text = out.written().len;
    const before_lines = lines;
    const before_entries = store.session.entries.items.len;
    var empty = Script{ .owner = &owner, .receipt = &receipt, .frame = entirely_empty };
    try t.expectError(error.EmptyResponse, renderFinalCollected(a, t.io, ".", empty.client(), &store, "fictional empty message items", &config, &receipt, writer));
    try t.expectEqual(@as(usize, 1), empty.entered);
    try t.expectEqual(before_lines, lines);
    try t.expectEqual(before_text, out.written().len);
    try t.expectEqual(before_entries, store.session.entries.items.len);
    try t.expect(receipt.candidate == null and receipt.terminal == null);
}

test "ordinary collected Responses preserves settled blanks only for the canonical non-SSE owner" {
    const t = std.testing;
    const a = t.allocator;
    const ai = @import("../ai/root.zig");
    const Store = @import("../agent/session.zig").Store;
    try t.expectEqual(@as(usize, 4), @typeInfo(ai.responses).@"struct".decls.len);
    try t.expect(!@hasDecl(ai.responses, "parseCliCollectedResponses"));
    try t.expect(!@hasDecl(ai.openai, "parseCliCollectedResponses"));

    const Script = struct {
        owner: *const ai.openai.OpenAIClient,
        receipt: *openai_impl.CliSettledReceipt,
        frames: []const []const u8,
        index: usize = 0,

        fn client(self: *@This()) ai.ModelClient {
            return .{ .ptr = self, .completeFn = complete };
        }

        fn complete(ptr: *anyopaque, gpa: std.mem.Allocator, _: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            try std.testing.expectEqualStrings("[]", tools_json);
            if (self.index >= self.frames.len) return error.TestUnexpectedResult;
            const frame = self.frames[self.index];
            self.index += 1;
            return openai_impl.parseCliCollectedResponses(self.owner, gpa, frame, self.receipt);
        }
    };

    const Capture = struct {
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

    const settled =
        \\{"status":"completed","output":[{"type":"reasoning","summary":[{"type":"summary_text","text":"fictional hidden"}]},{"type":"message","status":"completed","role":"assistant","content":[{"type":"output_text","text":""},{"type":"output_text","text":"alpha\u000d","annotations":[]}]},{"type":"message","status":"completed","role":"assistant","content":[{"type":"output_text","text":""},{"type":"output_text","text":"β"},{"type":"output_text","text":""}]}]}
    ;
    const tool =
        \\{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":""},{"type":"output_text","text":"fictional earlier reply"}]},{"type":"function_call","status":"completed","call_id":"fixture-denied","name":"fictional-disabled","arguments":"{}"}]}
    ;
    const refusal_only =
        \\{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":""},{"type":"refusal","refusal":"fictional refusal"}]}]}
    ;
    const refused_tool =
        \\{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":""},{"type":"refusal","refusal":"fictional failed refusal"}]},{"type":"function_call","status":"completed","call_id":"fixture-refused","name":"fictional-disabled","arguments":"{}"}]}
    ;
    const incomplete =
        \\{"status":"incomplete","output":[{"type":"message","content":[{"type":"output_text","text":""},{"type":"output_text","text":"fictional unfinished reply"}]}]}
    ;
    const all_empty =
        \\{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":""}]}]}
    ;
    const legacy_unmarked =
        \\{"output":[{"type":"message","content":[{"type":"output_text","text":""},{"type":"output_text","text":"fictional flat legacy"}]}]}
    ;

    var legacy = try ai.responses.parseResponse(a, settled);
    defer legacy.deinit(a);
    try t.expectEqualStrings("alpha\r\nβ", legacy.content);
    var receipt: openai_impl.CliSettledReceipt = .{};
    var owner: ai.openai.OpenAIClient = .{
        .gpa = a,
        .io = Io.failing,
        .api_key = "",
        .base_url = ai.providers.defaultBaseUrl(.openai),
        .model = "fictional-responses",
        .api = .responses,
    };
    var other = owner;
    var captured = openai_impl.CliCollectedClient{ .source = &owner, .receipt = &receipt };
    try t.expect(captured.client(owner.client()) != null);
    try t.expect(captured.client(other.client()) == null);

    var store: Store = .{ .session = try Session.init(a, "fictional-responses-collected", "."), .dir = "." };
    defer store.deinit();
    var config: agent_loop.AgentConfig = .{ .api = "openai-responses", .model = "fictional-responses", .provider = "openai", .tool_filter = .{ .no_tools = true } };
    var out: Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const writer = Capture{ .writer = &out.writer };
    var script = Script{ .owner = &owner, .receipt = &receipt, .frames = &.{ tool, settled } };
    try renderFinalCollected(a, t.io, ".", script.client(), &store, "fictional settled prompt", &config, &receipt, writer);
    try t.expectEqual(@as(usize, 2), script.index);
    try t.expectEqualStrings("alpha\nβ\n", out.written());
    const entries = store.session.entries.items;
    try t.expectEqual(@as(usize, 4), entries.len);
    try t.expectEqualStrings("fictional earlier reply", entries[1].content);
    try t.expectEqualStrings("tool disabled: fictional-disabled", entries[2].content);
    try t.expect(entries[2].is_error);
    try t.expectEqualStrings(legacy.content, entries[3].content);
    try t.expect(receipt.candidate == null and receipt.terminal == null);

    // The forced wire stream is ineligible; this is only its selection
    // and explicit flat parser fallback, never a transport invocation.
    owner.prefer_native_responses_sse = true;
    try t.expect(captured.client(owner.client()) == null);
    var forced = try openai_impl.parseCliCollectedResponses(&owner, a, settled, &receipt);
    defer forced.deinit(a);
    try t.expectEqualStrings(legacy.content, forced.content);
    try t.expect(receipt.candidate == null);
    owner.prefer_native_responses_sse = false;
    owner.scoped_responses_text = true;
    try t.expect(captured.client(owner.client()) == null);
    owner.scoped_responses_text = false;
    owner.base_url = "https://example.invalid/v1";
    try t.expect(captured.client(owner.client()) == null);
    owner.base_url = ai.providers.defaultBaseUrl(.openai);

    for ([_]struct { frame: []const u8, expected: []const u8 }{
        .{ .frame = refusal_only, .expected = "fictional refusal\n" },
        .{ .frame = legacy_unmarked, .expected = "fictional flat legacy\n" },
    }) |case| {
        const before = out.written().len;
        var plain = Script{ .owner = &owner, .receipt = &receipt, .frames = &.{case.frame} };
        config.max_turns = 2;
        try renderFinalCollected(a, t.io, ".", plain.client(), &store, "fictional flat answer", &config, &receipt, writer);
        try t.expectEqualStrings(case.expected, out.written()[before..]);
    }

    for ([_]struct { frame: []const u8, failure: anyerror }{
        .{ .frame = refused_tool, .failure = error.ProviderStopped },
        .{ .frame = incomplete, .failure = error.OutputTruncated },
        .{ .frame = all_empty, .failure = error.EmptyResponse },
    }) |case| {
        const before = out.written().len;
        const stored_before = store.session.entries.items.len;
        var refused = Script{ .owner = &owner, .receipt = &receipt, .frames = &.{case.frame} };
        config.max_turns = 2;
        try t.expectError(case.failure, renderFinalCollected(a, t.io, ".", refused.client(), &store, "fictional failed reply", &config, &receipt, writer));
        try t.expectEqual(before, out.written().len);
        try t.expectEqual(stored_before, store.session.entries.items.len);
        try t.expect(receipt.candidate == null and receipt.terminal == null);
    }
}

test "collected Responses reports only a proven output limit without settling an assistant" {
    const t = std.testing;
    const a = t.allocator;
    const ai = @import("../ai/root.zig");
    const Store = @import("../agent/session.zig").Store;
    try t.expect(!@hasDecl(ai.openai, "CliResponsesCutoff"));
    try t.expect(!@hasDecl(ai.responses, "outputLimitText"));

    const Script = struct {
        owner: *const ai.openai.OpenAIClient,
        receipt: *openai_impl.CliSettledReceipt,
        cutoff: *openai_impl.CliResponsesCutoff,
        frame: []const u8,
        effective_limit: ?usize = 17,
        cancelled: bool = false,
        entered: usize = 0,

        fn client(self: *@This()) ai.ModelClient {
            return .{ .ptr = self, .completeFn = complete };
        }

        fn complete(ptr: *anyopaque, gpa: std.mem.Allocator, _: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.entered += 1;
            try t.expectEqualStrings("[]", tools_json);
            var result = openai_impl.parseCapturedCliResponses(self.owner, gpa, self.frame, self.receipt, self.cutoff, self.effective_limit) catch |err| {
                if (self.cancelled and err == error.OutputTruncated) return error.Aborted;
                return err;
            };
            result.deinit(gpa);
            return error.TestUnexpectedResult;
        }
    };

    const Capture = struct {
        writer: *Io.Writer,
        fail: bool = false,

        fn text(self: @This(), bytes: []const u8) !void {
            try tui_render.safeText(self.writer, bytes);
        }

        fn line(self: @This(), bytes: []const u8) !void {
            if (self.fail) return error.AccessDenied;
            try self.text(bytes);
            try self.writer.writeByte('\n');
        }

        fn blanks(self: @This(), count: usize) !void {
            try self.writer.writeAll(collected_line_feeds[0..count]);
        }
    };

    const header =
        \\{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":
    ;
    const filtered_header =
        \\{"status":"incomplete","incomplete_details":{"reason":"content_filter"},"output":
    ;
    const visible =
        \\{"type":"message","role":"assistant","status":"incomplete","phase":"final_answer","content":[{"type":"output_text","text":"partial\r\nβ","annotations":[],"logprobs":[]}]}
    ;
    const reasoning_item =
        \\{"type":"reasoning","summary":[{"type":"summary_text","text":"fictional private summary"}]}
    ;
    const refusal =
        \\{"type":"message","role":"assistant","status":"incomplete","content":[{"type":"refusal","refusal":"fictional refusal"}]}
    ;
    const commentary =
        \\{"type":"message","role":"assistant","status":"incomplete","phase":"commentary","content":[{"type":"output_text","text":"fictional interim text"}]}
    ;
    const tool =
        \\{"type":"function_call","status":"incomplete","call_id":"fictional-denied","name":"fictional-tool","arguments":"{}"}
    ;
    const usage = ",\"usage\":{\"output_tokens\":17}}";
    const partial = header ++ "[" ++ reasoning_item ++ "," ++ visible ++ "]" ++ usage;

    var owner: ai.openai.OpenAIClient = .{
        .gpa = a,
        .io = Io.failing,
        .api_key = "",
        .base_url = ai.providers.defaultBaseUrl(.openai),
        .model = "fictional-responses-cutoff",
        .api = .responses,
        .max_output_tokens = 17,
    };
    var other = owner;
    var receipt: openai_impl.CliSettledReceipt = .{};
    const raw_partial = "partial\r\nβ";
    var bytes: [raw_partial.len]u8 = undefined;
    var cutoff = openai_impl.CliResponsesCutoff{ .requested_tokens = 17, .buffer = &bytes };
    var selected = openai_impl.CliCollectedClient{ .source = &owner, .receipt = &receipt, .responses_cutoff = &cutoff };
    const guarded = selected.client(owner.client()) orelse return error.TestUnexpectedResult;
    try t.expect(selected.client(other.client()) == null);
    try t.expectError(error.ExpectedChatOutputCutoff, guarded.completeFn(guarded.ptr, a, &.{}, "[{}]"));
    owner.max_output_tokens = 16;
    try t.expect(selected.client(owner.client()) == null);
    owner.max_output_tokens = 17;
    owner.prefer_native_responses_sse = true;
    try t.expect(selected.client(owner.client()) == null);
    try t.expectError(error.ExpectedChatOutputCutoff, guarded.completeFn(guarded.ptr, a, &.{}, "[]"));
    owner.prefer_native_responses_sse = false;

    var store: Store = .{ .session = try Session.init(a, "fictional-responses-cutoff", "."), .dir = "." };
    defer store.deinit();
    var out: Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var config: agent_loop.AgentConfig = .{ .api = "openai-responses", .model = "fictional-responses-cutoff", .provider = "openai", .tool_filter = .{ .no_tools = true }, .max_turns = 1 };
    const before = store.session.entries.items.len;
    var matching = Script{ .owner = &owner, .receipt = &receipt, .cutoff = &cutoff, .frame = partial };
    try t.expectError(error.OutputTruncated, ai.responses.parseResponse(a, partial));
    try t.expectError(error.OutputTruncated, renderFinalCollectedWithCutoff(a, t.io, ".", matching.client(), &store, "fictional bounded prompt", &config, &receipt, &cutoff, Capture{ .writer = &out.writer }));
    try t.expectEqual(@as(usize, 1), matching.entered);
    try t.expectEqualStrings("partial\nβ\n", out.written());
    try t.expectEqual(before, store.session.entries.items.len);
    try t.expect(store.path == null and cutoff.take().len == 0);

    for ([_]struct {
        frame: []const u8,
        limit: ?usize = 17,
        writable: bool = true,
        one_byte_short: bool = false,
        forced_sse: bool = false,
        cancelled: bool = false,
    }{
        .{ .frame = partial, .limit = 16 },
        .{ .frame = partial, .limit = null },
        .{ .frame = partial, .one_byte_short = true },
        .{ .frame = partial, .forced_sse = true },
        .{ .frame = partial, .cancelled = true },
        .{ .frame = partial, .writable = false },
        .{ .frame = header ++ "[" ++ visible ++ "],\"usage\":{\"output_tokens\":16}}" },
        .{ .frame = header ++ "[" ++ visible ++ "],\"max_output_tokens\":16" ++ usage },
        .{ .frame = header ++ "[" ++ visible ++ "]}" },
        .{ .frame = filtered_header ++ "[" ++ visible ++ "]" ++ usage },
        .{ .frame = header ++ "[" ++ refusal ++ "]" ++ usage },
        .{ .frame = header ++ "[" ++ commentary ++ "]" ++ usage },
        .{ .frame = header ++ "[" ++ visible ++ "," ++ tool ++ "]" ++ usage },
    }) |case| {
        try t.expectError(error.OutputTruncated, openai_impl.parseCapturedCliResponses(&owner, a, partial, &receipt, &cutoff, 17));
        try t.expectEqual(raw_partial.len, cutoff.len);
        if (case.one_byte_short) cutoff.buffer = bytes[0 .. bytes.len - 1];
        owner.prefer_native_responses_sse = case.forced_sse;
        var script = Script{ .owner = &owner, .receipt = &receipt, .cutoff = &cutoff, .frame = case.frame, .effective_limit = case.limit, .cancelled = case.cancelled };
        const failure: anyerror = if (case.cancelled) error.Aborted else error.OutputTruncated;
        try t.expectError(failure, renderFinalCollectedWithCutoff(a, t.io, ".", script.client(), &store, "fictional bounded refusal", &config, &receipt, &cutoff, Capture{ .writer = &out.writer, .fail = !case.writable }));
        cutoff.buffer = &bytes;
        owner.prefer_native_responses_sse = false;
        try t.expectEqual(@as(usize, 1), script.entered);
        try t.expectEqualStrings("partial\nβ\n", out.written());
        try t.expectEqual(before, store.session.entries.items.len);
        try t.expect(cutoff.take().len == 0 and receipt.candidate == null and receipt.terminal == null);
    }

    config.before_request = struct {
        fn abort(_: ?*anyopaque) anyerror!void {
            return error.Aborted;
        }
    }.abort;
    try t.expectError(error.OutputTruncated, openai_impl.parseCapturedCliResponses(&owner, a, partial, &receipt, &cutoff, 17));
    try t.expectEqual(raw_partial.len, cutoff.len);
    var never = Script{ .owner = &owner, .receipt = &receipt, .cutoff = &cutoff, .frame = partial };
    try t.expectError(error.Aborted, renderFinalCollectedWithCutoff(a, t.io, ".", never.client(), &store, "fictional aborted prompt", &config, &receipt, &cutoff, Capture{ .writer = &out.writer }));
    try t.expectEqual(@as(usize, 0), never.entered);
    try t.expect(cutoff.take().len == 0);
    try t.expectEqual(before, store.session.entries.items.len);
    try t.expectEqualStrings("partial\nβ\n", out.written());
}

test "collected Messages distinguishes an explicit output cutoff from the context limit" {
    const t = std.testing;
    const a = t.allocator;
    const ai = @import("../ai/root.zig");
    const Store = @import("../agent/session.zig").Store;
    try t.expect(!@hasDecl(ai.anthropic, "parseCollectedWithOutputLimit"));
    try t.expect(!@hasDecl(ai.openai, "CliCollectedOutputLimit"));

    const Script = struct {
        receipt: *openai_impl.CliSettledReceipt,
        cutoff: *openai_impl.CliCollectedOutputLimit,
        frame: []const u8,
        limit: ?usize,
        cancelled: bool = false,
        entered: usize = 0,

        fn client(self: *@This()) ai.ModelClient {
            return .{ .ptr = self, .completeFn = complete };
        }

        fn complete(ptr: *anyopaque, gpa: std.mem.Allocator, _: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.entered += 1;
            try t.expectEqualStrings("[]", tools_json);
            var result = anthropic_impl.parseCollectedWithOutputLimit(gpa, self.frame, self.receipt, self.cutoff, self.limit) catch |err| {
                if (self.cancelled and err == error.OutputTruncated) return error.Aborted;
                return err;
            };
            result.deinit(gpa);
            return error.TestUnexpectedResult;
        }

        fn abortBefore(_: ?*anyopaque) anyerror!void {
            return error.Aborted;
        }
    };
    const Capture = struct {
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
    const header =
        \\{"id":"msg-fictional","type":"message","role":"assistant","model":"fictional-messages-cutoff","stop_sequence":null,"stop_reason":
    ;
    const block =
        \\{"type":"text","text":"message prefix\r\nβ","citations":null}
    ;
    const private_block =
        \\{"type":"thinking","thinking":"fictional private reasoning","signature":"ignored-fictional"}
    ;
    const tool =
        \\{"type":"tool_use","id":"fictional-denied","name":"fictional-tool","input":{}}
    ;
    const content = ",\"content\":[";
    const usage = ",\"usage\":{\"input_tokens\":3,\"output_tokens\":17}}";
    const capped = header ++ "\"max_tokens\"" ++ content ++ block ++ "]" ++ usage;
    const output = "message prefix\nβ\n";

    var owner: ai.anthropic.AnthropicClient = .{
        .gpa = a,
        .io = Io.failing,
        .api_key = "",
        .base_url = ai.providers.defaultBaseUrl(.anthropic),
        .model = "fictional-messages-cutoff",
        .max_output_tokens = 17,
    };
    var other = owner;
    const request = try anthropic_impl.requestBody(a, owner.model, &.{.{ .role = "user", .content = "fictional prompt" }}, "[]", false, owner.max_output_tokens);
    defer a.free(request);
    var sent = try std.json.parseFromSlice(std.json.Value, a, request, .{});
    defer sent.deinit();
    const fields = sent.value.object;
    const sent_cap = fields.get("max_tokens") orelse return error.TestUnexpectedResult;
    try t.expect(sent_cap == .integer and sent_cap.integer == 17);
    try t.expect(!fields.contains("tools") and !fields.contains("stream"));

    var receipt: openai_impl.CliSettledReceipt = .{};
    const decoded = "message prefix\r\nβ";
    var bytes: [decoded.len]u8 = undefined;
    var cutoff = openai_impl.CliCollectedOutputLimit{ .requested_tokens = 17, .buffer = &bytes };
    var selected = anthropic_impl.CollectedClient{ .source = &owner, .receipt = &receipt, .cutoff = &cutoff };
    const guarded = selected.client(owner.client()) orelse return error.TestUnexpectedResult;
    try t.expect(selected.client(other.client()) == null);
    try t.expectError(error.ExpectedChatOutputCutoff, guarded.completeFn(guarded.ptr, a, &.{}, "[{}]"));
    const prior_tool = [_]ai.ChatMessage{.{ .role = "tool", .content = "fictional historical tool result", .tool_call_id = "fictional-old" }};
    try t.expectError(error.ExpectedChatOutputCutoff, guarded.completeFn(guarded.ptr, a, &prior_tool, "[]"));
    const stream = guarded.streamFn orelse return error.TestUnexpectedResult;
    try t.expectError(error.ExpectedChatOutputCutoff, stream(guarded.ptr, a, &.{}, "[]", .{}));
    owner.max_output_tokens = 16;
    try t.expect(selected.client(owner.client()) == null);
    try t.expectError(error.ExpectedChatOutputCutoff, guarded.completeFn(guarded.ptr, a, &.{}, "[]"));
    owner.max_output_tokens = 17;

    var store: Store = .{ .session = try Session.init(a, "fictional-messages-cutoff", "."), .dir = "." };
    defer store.deinit();
    var out: Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var config: agent_loop.AgentConfig = .{ .api = "anthropic-messages", .model = "fictional-messages-cutoff", .provider = "anthropic", .tool_filter = .{ .no_tools = true }, .max_turns = 1 };
    const earlier = store.session.entries.items.len;
    const writer = Capture{ .writer = &out.writer };
    const limit: usize = @intCast(sent_cap.integer);
    var matching = Script{ .receipt = &receipt, .cutoff = &cutoff, .frame = capped, .limit = limit };
    try t.expectError(error.OutputTruncated, ai.anthropic.parseAnthropicResponse(a, capped));
    try t.expectError(error.OutputTruncated, renderFinalCollectedWithCutoff(a, t.io, ".", matching.client(), &store, "fictional bounded Messages prompt", &config, &receipt, &cutoff, writer));
    try t.expectEqual(@as(usize, 1), matching.entered);
    try t.expectEqualStrings(output, out.written());
    try t.expectEqual(earlier, store.session.entries.items.len);
    try t.expect(store.path == null and cutoff.take().len == 0);

    for ([_]struct {
        frame: []const u8,
        effective: ?usize = 17,
        failure: anyerror = error.OutputTruncated,
        short: bool = false,
    }{
        .{ .frame = header ++ "\"model_context_window_exceeded\"" ++ content ++ block ++ "]" ++ usage },
        .{ .frame = header ++ "\"refusal\"" ++ content ++ block ++ "]" ++ usage, .failure = error.ProviderStopped },
        .{ .frame = header ++ "\"max_tokens\"" ++ content ++ private_block ++ "," ++ block ++ "]" ++ usage },
        .{ .frame = header ++ "\"max_tokens\"" ++ content ++ block ++ "," ++ tool ++ "]" ++ usage },
        .{ .frame = header ++ "\"max_tokens\"" ++ content ++ block ++ "],\"usage\":{\"output_tokens\":16}}" },
        .{ .frame = header ++ "\"max_tokens\"" ++ content ++ block ++ "]}" },
        .{ .frame = capped, .effective = 16 },
        .{ .frame = capped, .effective = null },
        .{ .frame = capped, .short = true },
        .{ .frame = capped, .failure = error.Aborted },
    }) |case| {
        try t.expectError(error.OutputTruncated, anthropic_impl.parseCollectedWithOutputLimit(a, capped, &receipt, &cutoff, limit));
        try t.expectEqual(decoded.len, cutoff.len);
        if (case.short) cutoff.buffer = bytes[0 .. bytes.len - 1];
        var script = Script{ .receipt = &receipt, .cutoff = &cutoff, .frame = case.frame, .limit = case.effective, .cancelled = case.failure == error.Aborted };
        try t.expectError(case.failure, renderFinalCollectedWithCutoff(a, t.io, ".", script.client(), &store, "fictional denied Messages prefix", &config, &receipt, &cutoff, writer));
        cutoff.buffer = &bytes;
        try t.expectEqual(@as(usize, 1), script.entered);
        try t.expectEqualStrings(output, out.written());
        try t.expectEqual(earlier, store.session.entries.items.len);
        try t.expect(cutoff.take().len == 0 and receipt.candidate == null and receipt.terminal == null);
    }

    config.before_request = Script.abortBefore;
    try t.expectError(error.OutputTruncated, anthropic_impl.parseCollectedWithOutputLimit(a, capped, &receipt, &cutoff, limit));
    try t.expectEqual(decoded.len, cutoff.len);
    var never = Script{ .receipt = &receipt, .cutoff = &cutoff, .frame = capped, .limit = limit };
    try t.expectError(error.Aborted, renderFinalCollectedWithCutoff(a, t.io, ".", never.client(), &store, "fictional aborted Messages prompt", &config, &receipt, &cutoff, writer));
    try t.expectEqual(@as(usize, 0), never.entered);
    try t.expect(cutoff.take().len == 0 and store.path == null);
    try t.expectEqual(earlier, store.session.entries.items.len);
    try t.expectEqualStrings(output, out.written());
}

test "collected Google requires explicit reconciled counters for a visible output cutoff" {
    const t = std.testing;
    const a = t.allocator;
    const ai = @import("../ai/root.zig");
    const Store = @import("../agent/session.zig").Store;
    try t.expect(!@hasDecl(ai.google, "parseCollectedWithOutputLimit"));

    const Script = struct {
        receipt: *openai_impl.CliSettledReceipt,
        cutoff: *openai_impl.CliCollectedOutputLimit,
        frame: []const u8,
        limit: ?usize,
        aborted: bool = false,
        entered: usize = 0,

        fn client(self: *@This()) ai.ModelClient {
            return .{ .ptr = self, .completeFn = complete };
        }

        fn complete(ptr: *anyopaque, gpa: std.mem.Allocator, _: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.entered += 1;
            try t.expectEqualStrings("[]", tools_json);
            var result = google_impl.parseCollectedWithOutputLimit(gpa, self.frame, "fictional-google-cutoff", 1, self.receipt, self.cutoff, self.limit) catch |err| {
                if (self.aborted and err == error.OutputTruncated) return error.Aborted;
                return err;
            };
            result.deinit(gpa);
            return error.TestUnexpectedResult;
        }

        fn abortBefore(_: ?*anyopaque) anyerror!void {
            return error.Aborted;
        }
    };
    const Capture = struct {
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

    const head = "{\"candidates\":[{\"index\":0,\"finishReason\":";
    const part_start = ",\"content\":{\"role\":\"model\",\"parts\":[";
    const close_candidate = "]}}]";
    const plain =
        \\{"text":"google prefix\r\nβ","thought":false}
    ;
    const hidden =
        \\{"text":"fictional internal thought","thought":true}
    ;
    const signed =
        \\{"text":"fictional signed output","thoughtSignature":"not-for-output"}
    ;
    const tool =
        \\{"functionCall":{"id":"fictional-denied","name":"fictional-tool","args":{}}}
    ;
    const same_usage =
        \\,"usageMetadata":{"candidatesTokenCount":17,"promptTokenCount":3,"totalTokenCount":20,"thoughtsTokenCount":0,"toolUsePromptTokenCount":0}}
    ;
    const max = head ++ "\"MAX_TOKENS\"" ++ part_start;
    const plain_candidate = max ++ plain ++ close_candidate;
    const capped = plain_candidate ++ same_usage;
    const expected = "google prefix\nβ\n";
    const decoded = "google prefix\r\nβ";

    var owner: ai.google.GoogleClient = .{
        .gpa = a,
        .io = Io.failing,
        .api_key = "",
        .base_url = ai.providers.defaultBaseUrl(.google),
        .model = "fictional-google-cutoff",
        .max_output_tokens = 17,
    };
    var other = owner;
    const request = try google_impl.requestBody(a, owner.model, &.{.{ .role = "user", .content = "fictional prompt" }}, "[]", owner.max_output_tokens);
    defer a.free(request);
    var request_json = try std.json.parseFromSlice(std.json.Value, a, request, .{});
    defer request_json.deinit();
    const generation = request_json.value.object.get("generationConfig") orelse return error.TestUnexpectedResult;
    try t.expect(generation == .object);
    const sent_cap = generation.object.get("maxOutputTokens") orelse return error.TestUnexpectedResult;
    try t.expect(sent_cap == .integer and sent_cap.integer == 17);
    try t.expect(!request_json.value.object.contains("tools") and !generation.object.contains("thinkingConfig"));

    var receipt: openai_impl.CliSettledReceipt = .{};
    var bytes: [decoded.len]u8 = undefined;
    var cutoff = openai_impl.CliCollectedOutputLimit{ .requested_tokens = 17, .buffer = &bytes };
    var selected = google_impl.CollectedClient{ .source = &owner, .receipt = &receipt, .cutoff = &cutoff };
    const guarded = selected.client(owner.client()) orelse return error.TestUnexpectedResult;
    try t.expect(selected.client(other.client()) == null);
    try t.expectError(error.ExpectedChatOutputCutoff, guarded.completeFn(guarded.ptr, a, &.{}, "[{}]"));
    const prior_tool = [_]ai.ChatMessage{.{ .role = "tool", .content = "fictional retained tool result", .tool_call_id = "fictional-old" }};
    try t.expectError(error.ExpectedChatOutputCutoff, guarded.completeFn(guarded.ptr, a, &prior_tool, "[]"));
    const stream = guarded.streamFn orelse return error.TestUnexpectedResult;
    try t.expectError(error.ExpectedChatOutputCutoff, stream(guarded.ptr, a, &.{}, "[]", .{}));
    owner.max_output_tokens = 16;
    try t.expect(selected.client(owner.client()) == null);
    try t.expectError(error.ExpectedChatOutputCutoff, guarded.completeFn(guarded.ptr, a, &.{}, "[]"));
    owner.max_output_tokens = 17;

    var store: Store = .{ .session = try Session.init(a, "fictional-google-cutoff", "."), .dir = "." };
    defer store.deinit();
    var out: Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var config: agent_loop.AgentConfig = .{ .api = "google-generative-ai", .model = "fictional-google-cutoff", .provider = "google", .tool_filter = .{ .no_tools = true }, .max_turns = 1 };
    const earlier = store.session.entries.items.len;
    const writer = Capture{ .writer = &out.writer };
    const limit: usize = @intCast(sent_cap.integer);
    var good = Script{ .receipt = &receipt, .cutoff = &cutoff, .frame = capped, .limit = limit };
    try t.expectError(error.OutputTruncated, ai.google.parseGoogleResponse(a, capped));
    try t.expectError(error.OutputTruncated, renderFinalCollectedWithCutoff(a, t.io, ".", good.client(), &store, "fictional bounded Google prompt", &config, &receipt, &cutoff, writer));
    try t.expectEqual(@as(usize, 1), good.entered);
    try t.expectEqualStrings(expected, out.written());
    try t.expectEqual(earlier, store.session.entries.items.len);
    try t.expect(store.path == null and cutoff.take().len == 0);

    for ([_]struct {
        frame: []const u8,
        effective: ?usize = 17,
        failure: anyerror = error.OutputTruncated,
        short: bool = false,
    }{
        .{ .frame = plain_candidate ++ ",\"usageMetadata\":{\"candidatesTokenCount\":17,\"promptTokenCount\":3,\"totalTokenCount\":20,\"toolUsePromptTokenCount\":0}}" },
        .{ .frame = plain_candidate ++ ",\"usageMetadata\":{\"candidatesTokenCount\":17,\"promptTokenCount\":3,\"totalTokenCount\":20,\"thoughtsTokenCount\":0}}" },
        .{ .frame = plain_candidate ++ ",\"usageMetadata\":{\"candidatesTokenCount\":17,\"promptTokenCount\":3,\"totalTokenCount\":20}}" },
        .{ .frame = plain_candidate ++ ",\"usageMetadata\":{\"candidatesTokenCount\":17,\"promptTokenCount\":3,\"totalTokenCount\":20,\"thoughtsTokenCount\":false,\"toolUsePromptTokenCount\":0}}" },
        .{ .frame = plain_candidate ++ ",\"usageMetadata\":{\"candidatesTokenCount\":17,\"promptTokenCount\":3,\"totalTokenCount\":21,\"thoughtsTokenCount\":1,\"toolUsePromptTokenCount\":0}}" },
        .{ .frame = plain_candidate ++ ",\"usageMetadata\":{\"candidatesTokenCount\":17,\"promptTokenCount\":3,\"totalTokenCount\":21,\"thoughtsTokenCount\":0,\"toolUsePromptTokenCount\":1}}" },
        .{ .frame = plain_candidate ++ ",\"usageMetadata\":{\"candidatesTokenCount\":17,\"promptTokenCount\":3,\"totalTokenCount\":21,\"thoughtsTokenCount\":0,\"toolUsePromptTokenCount\":0}}" },
        .{ .frame = plain_candidate ++ ",\"usageMetadata\":{\"candidatesTokenCount\":16,\"promptTokenCount\":3,\"totalTokenCount\":19,\"thoughtsTokenCount\":0,\"toolUsePromptTokenCount\":0}}" },
        .{ .frame = head ++ "\"SAFETY\"" ++ part_start ++ plain ++ close_candidate ++ same_usage, .failure = error.ProviderStopped },
        .{ .frame = head ++ "\"OTHER\"" ++ part_start ++ plain ++ close_candidate ++ same_usage, .failure = error.ProviderStopped },
        .{ .frame = head ++ "\"CONTINUATION\"" ++ part_start ++ plain ++ close_candidate ++ same_usage, .failure = error.ProviderStopped },
        .{ .frame = max ++ hidden ++ "," ++ plain ++ close_candidate ++ same_usage },
        .{ .frame = max ++ signed ++ close_candidate ++ same_usage },
        .{ .frame = max ++ plain ++ "," ++ tool ++ close_candidate ++ same_usage },
        .{ .frame = max ++ plain ++ "]},\"safetyRatings\":[{\"blocked\":true}]}]" ++ same_usage },
        .{ .frame = plain_candidate ++ ",\"promptFeedback\":{\"blockReason\":\"SAFETY\"}" ++ same_usage },
        .{ .frame = plain_candidate ++ ",\"refusal\":\"fictional refusal\"" ++ same_usage },
        .{ .frame = plain_candidate ++ ",\"continuationToken\":\"fictional-opaque\"" ++ same_usage },
        .{ .frame = capped, .effective = 16 },
        .{ .frame = capped, .effective = null },
        .{ .frame = capped, .short = true },
        .{ .frame = capped, .failure = error.Aborted },
    }) |case| {
        try t.expectError(error.OutputTruncated, google_impl.parseCollectedWithOutputLimit(a, capped, owner.model, 1, &receipt, &cutoff, limit));
        try t.expectEqual(decoded.len, cutoff.len);
        if (case.short) cutoff.buffer = bytes[0 .. bytes.len - 1];
        var script = Script{ .receipt = &receipt, .cutoff = &cutoff, .frame = case.frame, .limit = case.effective, .aborted = case.failure == error.Aborted };
        try t.expectError(case.failure, renderFinalCollectedWithCutoff(a, t.io, ".", script.client(), &store, "fictional denied Google prefix", &config, &receipt, &cutoff, writer));
        cutoff.buffer = &bytes;
        try t.expectEqual(@as(usize, 1), script.entered);
        try t.expectEqualStrings(expected, out.written());
        try t.expectEqual(earlier, store.session.entries.items.len);
        try t.expect(cutoff.take().len == 0 and receipt.candidate == null and receipt.terminal == null);
    }

    config.before_request = Script.abortBefore;
    try t.expectError(error.OutputTruncated, google_impl.parseCollectedWithOutputLimit(a, capped, owner.model, 1, &receipt, &cutoff, limit));
    var never = Script{ .receipt = &receipt, .cutoff = &cutoff, .frame = capped, .limit = limit };
    try t.expectError(error.Aborted, renderFinalCollectedWithCutoff(a, t.io, ".", never.client(), &store, "fictional aborted Google prompt", &config, &receipt, &cutoff, writer));
    try t.expectEqual(@as(usize, 0), never.entered);
    try t.expect(cutoff.take().len == 0 and store.path == null);
    try t.expectEqual(earlier, store.session.entries.items.len);
    try t.expectEqualStrings(expected, out.written());
}
