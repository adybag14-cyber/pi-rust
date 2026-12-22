//! print / json event stream / rpc JSONL modes.
const std = @import("std");
const Io = std.Io;
const agent_loop = @import("../agent/loop.zig");
const tui_render = @import("../tui/render.zig");
const notices = @import("notices.zig");
const Session = @import("../agent/session.zig").Session;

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
