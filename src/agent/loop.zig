//! Agent loop with tool filter, turn limit, events.
const std = @import("std");
const Io = std.Io;
const tools = @import("tools.zig");
const session_mod = @import("session.zig");
const context_budget = @import("budget.zig");
const compaction_mod = @import("compaction.zig");
const Inbox = @import("inbox.zig").Inbox;
const ai = @import("../ai/root.zig");

pub const default_system_prompt =
    \\You are pi, a coding agent. Use only the tools provided in this session to fulfill the user's request.
    \\Be concise. Prefer tools over inventing file contents.
;

pub const RetryPolicy = struct {
    // No implicit replay/billing. Only explicit transient status responses,
    // never transport failures, ambiguous timeouts, partial streams or tools.
    enabled: bool = false,
    max_retries: usize = 3,
    base_delay_ms: usize = 2000,
    max_agent_delay_ms: usize = 60_000,

    pub fn valid(self: RetryPolicy) bool {
        return self.max_retries <= 5 and self.base_delay_ms >= 10 and self.base_delay_ms <= 60_000 and
            self.max_agent_delay_ms >= 10 and self.max_agent_delay_ms <= 60_000;
    }
    pub fn delay(self: RetryPolicy, attempt: usize) usize {
        std.debug.assert(self.valid() and attempt > 0 and attempt <= 5);
        return @min(self.max_agent_delay_ms, self.base_delay_ms << @intCast(attempt - 1));
    }
};

/// Optional foreground-only cancellation driver. The caller owns the
/// context. It is consulted on the submitting thread, not the network worker,
/// and its lifetime never spans a tool invocation.
pub const RequestMonitor = struct {
    context: *anyopaque,
    enter: *const fn (*anyopaque, Io) bool,
    poll: *const fn (*anyopaque) anyerror!bool,
    leave: *const fn (*anyopaque) anyerror!void,

    fn tick(io: Io, until: Io.Timeout) Io.Timeout {
        const quantum = std.Io.Duration.fromMilliseconds(50);
        if (until.toDurationFromNow(io)) |left| {
            if (left.raw.toNanoseconds() <= quantum.toNanoseconds()) return until;
        }
        return .{ .duration = .{ .raw = quantum, .clock = .awake } };
    }

    fn delay(self: RequestMonitor, io: Io, ms: usize) !void {
        const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(@intCast(ms)), .clock = .awake } };
        if (!self.enter(self.context, io)) return timeout.sleep(io);
        const result = self.waitDelay(io, timeout);
        self.leave(self.context) catch return error.TerminalRestoreFailed;
        return result;
    }

    fn waitDelay(self: RequestMonitor, io: Io, timeout: Io.Timeout) !void {
        const until = timeout.toDeadline(io);
        while (until.deadline.durationFromNow(io).raw.toNanoseconds() > 0) {
            if (try self.poll(self.context)) return error.RetryCancelled;
            try tick(io, until).sleep(io);
        }
    }
};

const first_compaction_min_entries = 3;
const max_forecast_rows = 4096;
const max_forecast_input_bytes = 8 * 1024 * 1024;
const max_forecast_summary_bytes = 64 * 1024;
const max_forecast_pending_tokens = 1_000_000_000;

pub const FirstPromptCompactionForecast = union(enum) {
    disabled,
    insufficient_history,
    pending_estimate_out_of_range,
    unavailable: Unavailable,
    policy_did_not_select: Estimate,
    projection_not_admitted: Estimate,
    would_project: Projection,

    pub const Unavailable = struct {
        reason: enum { active_source_limit, summary_size_limit },
        estimate: ?Estimate = null,
    };

    pub const Estimate = struct {
        context_tokens: u64,
        pending_tokens: usize,
        context_window: ?usize,
        reserve_tokens: @FieldType(context_budget.Usage, "reserveTokens"),
        threshold: @FieldType(context_budget.Usage, "threshold"),
        recorded_anchor_tokens: ?u64,
        awaiting_fresh_usage: bool,

        fn from(usage: context_budget.Usage, pending: usize) Estimate {
            const recorded = if (usage.method == .usage_plus_tail and !usage.awaitingFreshUsage and
                (usage.lastUsageTokens orelse 0) > 0)
                usage.lastUsageTokens
            else
                null;
            return .{
                .context_tokens = usage.tokens,
                .pending_tokens = pending,
                .context_window = usage.contextWindow,
                .reserve_tokens = usage.reserveTokens,
                .threshold = usage.threshold,
                .recorded_anchor_tokens = recorded,
                .awaiting_fresh_usage = usage.awaitingFreshUsage,
            };
        }
    };

    pub const Projection = struct {
        estimate: Estimate,
        replaced: usize,
        retained: usize,
        summary_bytes: usize,
        first_kept_active_index: ?usize,
    };
};

pub const AgentConfig = struct {
    /// Borrow the event context once per logical model turn, before history
    /// construction, retries and deltas. A frontend may fail closed here.
    before_request: ?*const fn (?*anyopaque) anyerror!void = null,
    request_monitor: ?RequestMonitor = null,
    retry: RetryPolicy = .{},
    price_book: ?ai.pricing.PriceBook = null,
    request_timeout_ms: ?usize = null,
    interruptible_requests: bool = false,
    max_turns: usize = 16,
    checkpoint: ?*session_mod.Store = null,
    input_images: []const ai.images.Image = &.{},
    block_images: bool = false,
    model_blocks_images: bool = false,
    compaction: context_budget.Policy = .{},
    auto_compact: bool = false,
    inbox: ?*Inbox = null,
    system_prompt: []const u8 = default_system_prompt,
    context_prompt: []const u8 = "",
    tool_filter: tools.ToolFilter = .{},
    /// Shell execution needs a caller-owned environment map; the executor makes a scrubbed copy.
    shell_env: ?*const std.process.Environ.Map = null,
    /// Optional tilde expansion for file tools. The SDK never consults the process environment.
    tool_home: ?[]const u8 = null,
    /// Share one queue across cooperating concurrent file-tool callers.
    mutation_queue: ?*@import("mutations.zig").Queue = null,
    /// Only a trusted host may opt in. Tool JSON cannot grant this behavior.
    fuzzy_edits: bool = false,
    /// Observes an already enabled built-in read only; never changes the filter.
    read_execution: ?tools.ReadExecutionObserver = null,
    read_policy: ?tools.ReadPolicy = null,
    verbose: bool = false,
    stream: bool = false,
    api: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,

    fn usage(config: AgentConfig, path: []const *const session_mod.SessionEntry, schemas: []const u8) context_budget.Usage {
        return context_budget.estimate(path, .{
            .policy = config.compaction,
            .system = config.system_prompt,
            .context = config.context_prompt,
            .provider = config.provider,
            .api = config.api,
            .model = config.model,
            .schemas = schemas,
        });
    }

    pub fn sessionStats(config: AgentConfig, gpa: std.mem.Allocator, sess: *const session_mod.Session, path: ?[]const u8) !session_mod.Session.Stats {
        var stats = try sess.stats(path);
        if (config.compaction.window() != null) stats.contextUsage = (try config.contextUsage(gpa, sess)).forStats();
        return stats;
    }

    pub fn contextUsage(config: AgentConfig, gpa: std.mem.Allocator, sess: *const session_mod.Session) !context_budget.Usage {
        const active = try sess.branchEntries(gpa);
        defer gpa.free(active);
        const schemas = try tools.toolSchemasJson(gpa, config.tool_filter);
        defer gpa.free(schemas);
        return config.usage(active, schemas);
    }

    pub fn forecastFirstCompaction(config: AgentConfig, gpa: std.mem.Allocator, sess: *const session_mod.Session, pending_tokens_estimate: usize) !FirstPromptCompactionForecast {
        if (pending_tokens_estimate > max_forecast_pending_tokens) return .pending_estimate_out_of_range;
        if (!config.auto_compact) return .disabled;
        if (sess.entries.items.len < first_compaction_min_entries) return .insufficient_history;
        if (!try fitsFirstCompactionForecast(config, sess)) return .{ .unavailable = .{ .reason = .active_source_limit } };

        const active = try sess.branchEntries(gpa);
        defer gpa.free(active);
        const schemas = try tools.toolSchemasJson(gpa, config.tool_filter);
        defer gpa.free(schemas);
        const current = config.usage(active, schemas);
        const estimate = FirstPromptCompactionForecast.Estimate.from(current, pending_tokens_estimate);
        const plan = context_budget.plan(active, current, @intCast(pending_tokens_estimate)) orelse
            return .{ .policy_did_not_select = estimate };
        const options = automaticCompactionOptions(plan, current);
        if (options.max_summary_bytes > max_forecast_summary_bytes)
            return .{ .unavailable = .{ .reason = .summary_size_limit, .estimate = estimate } };

        const projected = (try compaction_mod.preview(sess, options)) orelse
            return .{ .projection_not_admitted = estimate };
        return .{ .would_project = .{
            .estimate = estimate,
            .replaced = projected.replaced,
            .retained = projected.retained,
            .summary_bytes = projected.summary_bytes,
            .first_kept_active_index = if (projected.retained == 0) null else projected.replaced,
        } };
    }
};

fn fitsFirstCompactionForecast(config: AgentConfig, sess: *const session_mod.Session) !bool {
    var bytes = config.system_prompt.len +| config.context_prompt.len;
    if (bytes > max_forecast_input_bytes) return false;
    var current = sess.lastEntryId();
    var before = sess.entries.items.len;
    var rows: usize = 0;
    while (current) |id| {
        if (rows == max_forecast_rows) return false;
        bytes +|= id.len;
        if (bytes > max_forecast_input_bytes) return false;
        const at = sess.index.get(id) orelse return error.InvalidSession;
        if (at >= before) return error.InvalidSession;
        const row = &sess.entries.items[at];
        if (!std.mem.eql(u8, row.id, id)) return error.InvalidSession;
        bytes +|= row.content.len +| row.role.len;
        if (row.tool_calls_json) |calls| bytes +|= calls.len;
        if (bytes > max_forecast_input_bytes) return false;
        current = row.parent_id;
        before = at;
        rows += 1;
    }
    return true;
}

fn automaticCompactionOptions(plan: context_budget.Plan, usage: context_budget.Usage) compaction_mod.CompactOptions {
    return .{
        .keep_recent = plan.keep,
        .max_summary_bytes = plan.summary_bytes,
        .only_if_smaller = usage.threshold != null,
    };
}

pub const EventKind = enum {
    user,
    text_delta,
    compaction_start,
    compaction_end,
    auto_retry_start,
    auto_retry_end,
    assistant,
    tool_call,
    tool_result,
    done,
    turn_limit,
};

pub const AgentEvent = struct {
    /// Display-only. Borrowed for the callback; excluded from provider replay.
    details: ?tools.EditDetails = null,
    truncation: ?tools.ReadTruncation = null,
    search_details: ?tools.SearchDetails = null,
    /// Shared by all text chunks and the final assistant record for an attempt.
    request_timestamp_ms: ?i64 = null,
    kind: EventKind,
    compacted: ?@import("compaction.zig").Result = null,
    /// Internal event boundary: the preceding assistant and all its tools
    /// already completed. Wire observers may close that turn before compaction.
    after_tool_batch: bool = false,
    attempt: usize = 0,
    max_attempts: usize = 0,
    delay_ms: usize = 0,
    text: []const u8 = "",
    name: []const u8 = "",
    id: []const u8 = "",
    is_error: bool = false,
    /// Borrowed from the session and valid only during the callback.
    entry: ?*const session_mod.SessionEntry = null,
};

pub const EventHandler = *const fn (ctx: ?*anyopaque, event: AgentEvent) void;

/// Internal wire observation, not an AgentEvent or a request policy hook.
pub const AdapterObserver = *const fn (?*anyopaque, usize) anyerror!void;

const DeltaBridge = struct {
    started_ms: ?i64 = null,
    duration_ms: ?f64 = null,
    started: bool = false,
    handler: ?EventHandler,
    inbox: ?*Inbox,
    ctx: ?*anyopaque,
    observer: ?AdapterObserver = null,
    attempt: usize = 0,
    adapter_entered: bool = false,
    adapter_reported: bool = false,

    fn reportAdapter(self: *DeltaBridge) !void {
        const observe = self.observer orelse return;
        if (!self.adapter_entered or self.adapter_reported) return;
        self.adapter_reported = true;
        try observe(self.ctx, self.attempt);
    }

    fn receive(raw: ?*anyopaque, part: []const u8) anyerror!void {
        const self: *DeltaBridge = @ptrCast(@alignCast(raw.?));
        if (self.inbox) |q| if (q.aborted()) return error.Aborted;
        self.started = true;
        // A callback here is already inside the actual adapter. Publish the
        // retry start before its first delta, not while waiting for backoff.
        try self.reportAdapter();
        emit(self.handler, self.ctx, .{ .kind = .text_delta, .text = part, .request_timestamp_ms = self.started_ms });
    }
};

/// The cancellation boundary is one model request, never the surrounding
/// turn, a tool process or persistence. The caller joins the exact request
/// before reclaiming borrowed arguments or touching stream state again.
const Request = struct {
    gpa: std.mem.Allocator,
    io: Io,
    client: ai.ModelClient,
    chat: []const ai.ChatMessage,
    schemas: []const u8,
    stream: bool,
    bridge: *DeltaBridge,
    wake: *Io.Event,

    fn perform(self: *Request) anyerror!ai.ModelResponse {
        defer self.wake.set(self.io);
        if (self.bridge.inbox) |q| if (q.aborted()) return error.Aborted;
        self.bridge.adapter_entered = true;
        if (self.stream) return self.client.stream(self.gpa, self.chat, self.schemas, .{
            .ptr = self,
            .emitFn = emitPart,
        });
        return self.client.complete(self.gpa, self.chat, self.schemas);
    }

    fn emitPart(ctx: ?*anyopaque, part: []const u8) anyerror!void {
        const self: *Request = @ptrCast(@alignCast(ctx.?));
        // A cancellation must not truncate a JSONL record in the output pipe.
        const previous = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(previous);
        return DeltaBridge.receive(self.bridge, part);
    }

    fn submit(
        gpa: std.mem.Allocator,
        io: Io,
        config: AgentConfig,
        client: ai.ModelClient,
        chat: []const ai.ChatMessage,
        schemas: []const u8,
        bridge: *DeltaBridge,
    ) anyerror!ai.ModelResponse {
        const monitor = if (config.request_monitor) |driver| if (driver.enter(driver.context, io)) driver else null else null;
        const result = dispatch(gpa, io, config, client, chat, schemas, bridge, monitor);
        if (monitor) |driver| driver.leave(driver.context) catch {
            if (result) |value| {
                var removed = value;
                removed.deinit(gpa);
            } else |_| {}
            return error.TerminalRestoreFailed;
        };
        return result;
    }

    fn dispatch(
        gpa: std.mem.Allocator,
        io: Io,
        config: AgentConfig,
        client: ai.ModelClient,
        chat: []const ai.ChatMessage,
        schemas: []const u8,
        bridge: *DeltaBridge,
        monitor: ?RequestMonitor,
    ) anyerror!ai.ModelResponse {
        if (monitor == null and !config.interruptible_requests and config.request_timeout_ms == null) {
            bridge.adapter_entered = true;
            if (config.stream) return client.stream(gpa, chat, schemas, .{ .ptr = bridge, .emitFn = DeltaBridge.receive });
            return client.complete(gpa, chat, schemas);
        }
        var event: Io.Event = .unset;
        const wake = if (bridge.inbox) |q| try q.requestEvent() else &event;
        const timeout: Io.Timeout = if (config.request_timeout_ms) |ms| blk: {
            if (ms == 0 or ms > 3_600_000) return error.InvalidRequestTimeout;
            break :blk .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(@intCast(ms)) } };
        } else .none;
        const until = timeout.toDeadline(io);
        var task = Request{
            .gpa = gpa,
            .io = io,
            .client = client,
            .chat = chat,
            .schemas = schemas,
            .stream = config.stream,
            .bridge = bridge,
            .wake = wake,
        };
        if (monitor) |driver| if (try driver.poll(driver.context)) return error.Aborted;
        var future = try io.concurrent(perform, .{&task});
        // Cancellation can race a completed response. Free a winning response
        // rather than leaking it or executing tools from a rejected turn.
        var joined = false;
        defer if (!joined) {
            if (future.cancel(io)) |response| {
                var removed = response;
                removed.deinit(gpa);
            } else |_| {}
        };
        while (true) {
            if (monitor) |driver| if (try driver.poll(driver.context)) return error.Aborted;
            if (wake.isSet()) {
                // Abort also sets wake. Read the flag after the acquire, never
                // enter an unbounded await because abort raced this check.
                if (bridge.inbox) |q| if (q.aborted()) return error.Aborted;
                joined = true;
                return future.await(io);
            }
            if (until == .deadline and until.deadline.durationFromNow(io).raw.toNanoseconds() <= 0) return error.ProviderTimeout;
            const next = if (monitor == null) until else RequestMonitor.tick(io, until);
            wake.waitTimeout(io, next) catch |err| switch (err) {
                error.Timeout => continue,
                else => return err,
            };
        }
    }
};

fn complete(
    gpa: std.mem.Allocator,
    io: Io,
    config: AgentConfig,
    client: ai.ModelClient,
    chat: []const ai.ChatMessage,
    schemas: []const u8,
    bridge: *DeltaBridge,
    turns: *usize,
) anyerror!ai.ModelResponse {
    const policy = config.retry;
    if (!policy.valid()) return error.InvalidRetryPolicy;
    const budget = @min(policy.max_retries, (config.max_turns -| turns.*) -| 1);
    var attempt: usize = 0;
    errdefer |err| if (attempt != 0) emit(bridge.handler, bridge.ctx, .{
        .kind = .auto_retry_end,
        .attempt = attempt,
        .is_error = true,
        .text = @errorName(err),
    });
    while (true) {
        if (config.inbox) |q| if (q.aborted()) return error.Aborted;
        // Measure the successful attempt, not retry backoff or tool time.
        bridge.started_ms = Io.Timestamp.now(io, .real).toMilliseconds();
        const start = Io.Timestamp.now(io, .awake);
        bridge.attempt = attempt;
        bridge.adapter_entered = false;
        bridge.adapter_reported = false;
        const outcome = Request.submit(gpa, io, config, client, chat, schemas, bridge);
        // For a silent adapter, report only after its real invocation returns
        // or joins. A refused dispatch never reaches either entry marker.
        bridge.reportAdapter() catch |wire_error| {
            if (outcome) |value| {
                var owned = value;
                owned.deinit(gpa);
            } else |_| {}
            return @as(anyerror!ai.ModelResponse, wire_error);
        };
        const response = outcome catch |err| {
            if (!policy.enabled or bridge.started or attempt >= budget)
                return @as(anyerror!ai.ModelResponse, err);
            if (err != error.ProviderRateLimited and err != error.ProviderUnavailable) return @as(anyerror!ai.ModelResponse, err);
            attempt += 1;
            const delay = policy.delay(attempt);
            // A foreground terminal may also have an inbox solely for
            // cancelling failed output. Keep its keyboard driver active.
            const retry_queue = if (config.request_monitor == null) config.inbox else null;
            if (retry_queue) |q| try q.beginRetry();
            emit(bridge.handler, bridge.ctx, .{
                .kind = .auto_retry_start,
                .attempt = attempt,
                .max_attempts = budget,
                .delay_ms = delay,
                .text = @errorName(err),
            });
            if (retry_queue) |q| {
                try q.waitRetry(delay);
            } else if (config.request_monitor) |monitor| {
                if (config.inbox) |q| if (q.aborted()) return error.Aborted;
                try monitor.delay(io, delay);
            } else try io.sleep(.fromMilliseconds(@intCast(delay)), .awake);
            turns.* += 1;
            continue;
        };
        const elapsed = start.durationTo(Io.Timestamp.now(io, .awake));
        bridge.duration_ms = @as(f64, @floatFromInt(@max(0, elapsed.toNanoseconds()))) / std.time.ns_per_ms;
        if (attempt != 0) emit(bridge.handler, bridge.ctx, .{ .kind = .auto_retry_end, .attempt = attempt });
        return response;
    }
}

pub const RunResult = struct {
    final_text: []u8,
    turns: usize,
    hit_turn_limit: bool,

    pub fn deinit(self: *RunResult, gpa: std.mem.Allocator) void {
        gpa.free(self.final_text);
        self.* = undefined;
    }
};

/// Live image payloads stay outside Session. Associate them with the exact
/// user entry throughout a tool loop/steering run and release at agent_end.
const Attachments = struct {
    const Input = struct { text_len: usize, images: []const ai.images.Image };
    arena: std.mem.Allocator,
    by_id: std.StringHashMapUnmanaged(Input) = .empty,
    bytes: usize = 0,
    blocked: bool,
};

fn appendUser(io: Io, sess: *session_mod.Session, user_message: []const u8, images: []const ai.images.Image, media: *Attachments, on_event: ?EventHandler, event_ctx: ?*anyopaque) !void {
    var content = user_message;
    var copied: []const ai.images.Image = &.{};
    if (images.len != 0) {
        if (media.blocked) return error.ImagesBlocked;
        const n = ai.images.encodedSize(images);
        if (n > ai.images.max_session_bytes - media.bytes) return error.ImageLimitExceeded;
        media.bytes += n;
        try media.by_id.ensureUnusedCapacity(media.arena, 1);
        copied = try ai.images.clone(media.arena, images);
        content = try std.fmt.allocPrint(media.arena, "{s}{s}[{d} image attachment(s) omitted from history]", .{ user_message, if (user_message.len > 0) "\n" else "", images.len });
    }
    const parent = sess.lastEntryId();
    const user_id = try sess.append(.{
        .id = "",
        .parent_id = parent,
        .role = "user",
        .content = content,
        .timestamp_ms = @intCast(Io.Timestamp.now(io, .real).toMilliseconds()),
    });
    const entry = sess.entry(user_id).?;
    if (copied.len != 0) media.by_id.putAssumeCapacityNoClobber(entry.id, .{ .text_len = user_message.len, .images = copied });
    emit(on_event, event_ctx, .{ .kind = .user, .text = content, .entry = entry });
}

const QueuedInputMark = struct {
    mark: session_mod.Session.PendingStartingInput,
    ids: [64][32]u8 = undefined,
    lengths: [64]usize = undefined,
    customs: [64]bool = undefined,
    count: usize = 0,

    fn record(self: *QueuedInputMark, id: []const u8, custom: bool) void {
        std.debug.assert(self.count < self.ids.len and id.len <= self.ids[0].len);
        @memcpy(self.ids[self.count][0..id.len], id);
        self.lengths[self.count] = id.len;
        self.customs[self.count] = custom;
        self.count += 1;
    }

    fn reject(self: *const QueuedInputMark, sess: *session_mod.Session) bool {
        var rows: [64]session_mod.Session.QueuedInputRow = undefined;
        for (rows[0..self.count], 0..) |*row, i| row.* = .{ .id = self.ids[i][0..self.lengths[i]], .custom = self.customs[i] };
        return sess.discardRejectedQueuedInput(self.mark, rows[0..self.count]);
    }
};

/// Per-run fixed receipt storage. No payload or callback is retained here.
/// A row becomes accepted after the following assistant is appended; only
/// an existing successful Store save advances its durable receipt boundary.
pub const TypedFollowUpRun = struct {
    ids: [8][32]u8 = undefined,
    lengths: [8]usize = undefined,
    count: usize = 0,
    accepted_count: usize = 0,
    committed_count: usize = 0,
    rollback_failed: bool = false,

    fn record(self: *TypedFollowUpRun, id: []const u8) void {
        std.debug.assert(self.count < self.ids.len and id.len <= self.ids[0].len);
        @memcpy(self.ids[self.count][0..id.len], id);
        self.lengths[self.count] = id.len;
        self.count += 1;
    }
    fn accept(self: *TypedFollowUpRun) void {
        self.accepted_count = self.count;
    }
    fn recordCommit(self: *TypedFollowUpRun) void {
        self.committed_count = self.accepted_count;
    }
    pub fn committedId(self: *const TypedFollowUpRun, i: usize) []const u8 {
        std.debug.assert(i < self.committed_count);
        return self.ids[i][0..self.lengths[i]];
    }
};

fn receiveQueued(io: Io, sess: *session_mod.Session, q: *Inbox, final: bool, media: *Attachments, on_event: ?EventHandler, ctx: ?*anyopaque, typed: ?*TypedFollowUpRun, queued_mark: *?QueuedInputMark) !bool {
    const batch = try q.pop(final) orelse return false;
    defer batch.deinit();
    for (batch.items) |item| {
        if (item.custom_type != null) {
            if (typed == null) return error.InvalidTypedFollowUpRun;
            std.debug.assert(queued_mark.* == null);
            queued_mark.* = .{ .mark = try sess.beforeStartingInput() };
            break;
        }
    }
    for (batch.items) |item| {
        if (item.custom_type) |kind| {
            const id = try sess.append(.{
                .id = "",
                .parent_id = sess.lastEntryId(),
                .role = "custom",
                .custom_type = kind,
                .content = item.text,
                .display = item.display,
                .timestamp_ms = @intCast(Io.Timestamp.now(io, .real).toMilliseconds()),
            });
            if (queued_mark.*) |*mark| mark.record(id, true) else unreachable;
            typed.?.record(id);
        } else {
            try appendUser(io, sess, item.text, item.images, media, on_event, ctx);
            if (queued_mark.*) |*mark| mark.record(sess.lastEntryId().?, false);
        }
    }
    return true;
}

/// Commit completed history before returning to any frontend. If a later
/// provider request fails, an already-executed tool must not disappear from
/// disk or appear to have never run. A rejected initial request alone does
/// not create a new file.
pub fn runStored(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    client: ai.ModelClient,
    store: *session_mod.Store,
    user_message: []const u8,
    config: AgentConfig,
    on_event: ?EventHandler,
    event_ctx: ?*anyopaque,
) !RunResult {
    return runStoredWithAdapterObservation(gpa, io, cwd, client, store, user_message, config, on_event, event_ctx, null);
}

/// Internal SDK-only starting block. Message contents are already owned
/// by the explicit caller for the duration of the ordinary run.
pub const StartingCustom = struct {
    custom_type: []const u8,
    content: []const u8,
    display: bool,
};

pub const StartingCustomBlock = struct {
    // Null retains the existing user-triggered starting block. A present
    // trigger is itself a genuine custom row, before any staged messages.
    trigger: ?StartingCustom = null,
    messages: []const StartingCustom = &.{},
    ids: [9][32]u8 = undefined,
    lengths: [9]usize = undefined,
    count: usize = 0,
    rejected: bool = false,
    accepted_activity: bool = false,
    committed: bool = false,

    fn validate(block: *const StartingCustomBlock) !void {
        if (block.count != 0 or block.rejected or block.accepted_activity or block.committed) return error.InvalidStartingCustomBlock;
        if (block.messages.len > 8) return error.TooManyNextTurnCustomMessages;
        if (block.trigger) |message| {
            if (!session_mod.validLabel(message.custom_type)) return error.InvalidCustomType;
            if (message.content.len > 64 * 1024) return error.CustomMessageTooLarge;
            if (std.mem.indexOfScalar(u8, message.content, 0) != null or !std.unicode.utf8ValidateSlice(message.content))
                return error.BinaryInputNotSupported;
        }
        var bytes: usize = 0;
        for (block.messages) |message| {
            if (!session_mod.validLabel(message.custom_type)) return error.InvalidCustomType;
            if (message.content.len > 64 * 1024 - bytes) return error.NextTurnCustomBatchTooLarge;
            if (std.mem.indexOfScalar(u8, message.content, 0) != null or !std.unicode.utf8ValidateSlice(message.content))
                return error.BinaryInputNotSupported;
            bytes += message.content.len;
        }
    }

    fn record(block: *StartingCustomBlock, id: []const u8) void {
        // Session.append generates mN IDs bounded by signed 64-bit sequence.
        std.debug.assert(block.count < block.ids.len and id.len <= block.ids[0].len);
        @memcpy(block.ids[block.count][0..id.len], id);
        block.lengths[block.count] = id.len;
        block.count += 1;
    }

    fn idAt(block: *const StartingCustomBlock, index: usize) []const u8 {
        return block.ids[index][0..block.lengths[index]];
    }

    pub fn customIdAt(block: *const StartingCustomBlock, index: usize) []const u8 {
        std.debug.assert(block.committed and index < block.messages.len);
        return block.idAt(index + 1);
    }

    pub fn triggerId(block: *const StartingCustomBlock) []const u8 {
        std.debug.assert(block.committed and block.trigger != null);
        return block.idAt(0);
    }

    fn reject(block: *StartingCustomBlock, sess: *session_mod.Session, mark: session_mod.Session.PendingStartingInput) void {
        if (block.trigger != null) {
            // No user row exists in this explicitly opted-in trigger. The
            // same receipt-free exact suffix proof accepts only these IDs
            // with the recorded custom role; no assistant/tool can match.
            var rows: [9]session_mod.Session.QueuedInputRow = undefined;
            for (rows[0..block.count], 0..) |*row, i| row.* = .{ .id = block.idAt(i), .custom = true };
            block.rejected = sess.discardRejectedQueuedInput(mark, rows[0..block.count]);
        } else {
            var rows: [9][]const u8 = undefined;
            for (rows[0..block.count], 0..) |*row, i| row.* = block.idAt(i);
            block.rejected = sess.discardRejectedStartingInput(mark, rows[0..block.count]);
        }
    }

    fn recordCommit(block: *StartingCustomBlock) void {
        if (block.accepted_activity and !block.rejected and block.count == block.messages.len + 1) block.committed = true;
    }
};

/// Run the already admitted ordinary SDK prompt with its explicit typed
/// starting context. The legacy entrypoints always pass no starting block.
pub fn runStoredWithStartingCustom(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    client: ai.ModelClient,
    store: *session_mod.Store,
    user_message: []const u8,
    config: AgentConfig,
    on_event: ?EventHandler,
    event_ctx: ?*anyopaque,
    block: *StartingCustomBlock,
) !RunResult {
    try block.validate();
    if (block.trigger == null and block.messages.len == 0) return runStored(gpa, io, cwd, client, store, user_message, config, on_event, event_ctx);
    if (block.trigger != null and (user_message.len != 0 or config.input_images.len != 0)) return error.InvalidStartingCustomBlock;
    if (config.max_turns == 0) return error.InvalidTurnLimit;
    const before = store.session.next_seq;
    var cfg = config;
    cfg.checkpoint = store;
    var result = runObserved(gpa, io, cwd, client, &store.session, user_message, cfg, on_event, event_ctx, null, block, null) catch |err| {
        // An entirely rejected initial block consumed more than one ID,
        // but it did not commit history. Preserve the old error-save rule
        // for every completed assistant/tool boundary or unproven rollback.
        if (block.accepted_activity and !block.rejected and store.session.next_seq > before +| 1) {
            try store.save(io);
            block.recordCommit();
        }
        return err;
    };
    errdefer result.deinit(gpa);
    try store.save(io);
    block.recordCommit();
    return result;
}

/// Only the explicit SDK active follow-up run uses the typed receipt ledger.
pub fn runStoredWithTypedFollowUp(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    client: ai.ModelClient,
    store: *session_mod.Store,
    user_message: []const u8,
    config: AgentConfig,
    on_event: ?EventHandler,
    event_ctx: ?*anyopaque,
    typed: *TypedFollowUpRun,
) !RunResult {
    const before = store.session.next_seq;
    var cfg = config;
    cfg.checkpoint = store;
    var result = runObserved(gpa, io, cwd, client, &store.session, user_message, cfg, on_event, event_ctx, null, null, typed) catch |err| {
        // Earlier completed activity follows the old durable error rule.
        // Never publish an unproved rejected mixed input suffix in fallback.
        if (!typed.rollback_failed and store.session.next_seq > before +| 1) {
            try store.save(io);
            typed.recordCommit();
        }
        return err;
    };
    errdefer result.deinit(gpa);
    try store.save(io);
    typed.recordCommit();
    return result;
}

pub fn runStoredWithAdapterObservation(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    client: ai.ModelClient,
    store: *session_mod.Store,
    user_message: []const u8,
    config: AgentConfig,
    on_event: ?EventHandler,
    event_ctx: ?*anyopaque,
    observer: ?AdapterObserver,
) !RunResult {
    const before = store.session.next_seq;
    var cfg = config;
    cfg.checkpoint = store;
    var result = runObserved(gpa, io, cwd, client, &store.session, user_message, cfg, on_event, event_ctx, observer, null, null) catch |err| {
        if (store.session.next_seq > before +| 1) try store.save(io);
        return err;
    };
    errdefer result.deinit(gpa);
    try store.save(io);
    return result;
}

pub fn run(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    client: ai.ModelClient,
    sess: *session_mod.Session,
    user_message: []const u8,
    config: AgentConfig,
    on_event: ?EventHandler,
    event_ctx: ?*anyopaque,
) !RunResult {
    return runObserved(gpa, io, cwd, client, sess, user_message, config, on_event, event_ctx, null, null, null);
}

fn appendStartingCustom(io: Io, sess: *session_mod.Session, message: StartingCustom) ![]const u8 {
    return sess.append(.{
        .id = "",
        .parent_id = sess.lastEntryId(),
        .role = "custom",
        .custom_type = message.custom_type,
        .content = message.content,
        .display = message.display,
        .timestamp_ms = @intCast(Io.Timestamp.now(io, .real).toMilliseconds()),
    });
}

fn runObserved(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    client: ai.ModelClient,
    sess: *session_mod.Session,
    user_message: []const u8,
    config: AgentConfig,
    on_event: ?EventHandler,
    event_ctx: ?*anyopaque,
    observer: ?AdapterObserver,
    starting: ?*StartingCustomBlock,
    typed: ?*TypedFollowUpRun,
) !RunResult {
    if (config.checkpoint) |store| {
        if (&store.session != sess) return error.InvalidSessionCheckpoint;
        try store.ensureCurrent(io);
    }
    const schemas = try tools.toolSchemasJson(gpa, config.tool_filter);
    defer gpa.free(schemas);
    if (config.auto_compact and sess.entries.items.len >= first_compaction_min_entries) {
        const active = try sess.branchEntries(gpa);
        defer gpa.free(active);
        const usage = config.usage(active, schemas);
        const trigger = if (starting) |block| block.trigger else null;
        var pending_tokens = if (trigger) |message|
            context_budget.pendingTokens(message.content, 0)
        else
            context_budget.pendingTokens(user_message, config.input_images.len);
        if (starting) |block| for (block.messages) |message| {
            pending_tokens +|= context_budget.pendingTokens(message.content, 0);
        };
        if (context_budget.plan(active, usage, pending_tokens)) |plan| {
            try automaticProjection(io, sess, config, plan, usage, false, on_event, event_ctx);
            if (config.inbox) |q| if (q.aborted()) return error.Aborted;
        }
    }
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var media = Attachments{ .arena = scratch.allocator(), .blocked = config.block_images or config.model_blocks_images };
    var pending = sess.beforeInput();
    var mixed: ?session_mod.Session.PendingStartingInput = if (starting != null) try sess.beforeStartingInput() else null;
    var queued_mark: ?QueuedInputMark = null;
    errdefer {
        if (queued_mark) |*mark| {
            if (!mark.reject(sess)) typed.?.rollback_failed = true;
            typed.?.count = typed.?.accepted_count;
        } else if (mixed) |mark| {
            starting.?.reject(sess, mark);
        } else sess.discardRejectedInput(pending);
    }
    const trigger = if (starting) |block| block.trigger else null;
    if (trigger) |message| {
        if (config.inbox) |q| if (q.aborted()) return error.Aborted;
        starting.?.record(try appendStartingCustom(io, sess, message));
    } else {
        try appendUser(io, sess, user_message, config.input_images, &media, on_event, event_ctx);
        if (starting) |block| block.record(sess.lastEntryId().?);
    }
    // Preserve the genuine first starting entry (user or custom), before
    // the next-turn customs. Projection must retain the entire block.
    const first_input: ?[]const u8 = if (config.auto_compact and config.compaction.window() != null)
        try scratch.allocator().dupe(u8, sess.lastEntryId().?)
    else
        null;
    if (starting) |block| {
        if (config.inbox) |q| if (q.aborted()) return error.Aborted;
        for (block.messages) |message| block.record(try appendStartingCustom(io, sess, message));
    }
    var projected_midrun = false;

    var turns: usize = 0;
    var last_text: []u8 = try gpa.dupe(u8, "");
    errdefer gpa.free(last_text);

    while (turns < config.max_turns) : (turns += 1) {
        if (config.inbox) |q| if (q.aborted()) return error.Aborted;
        if (config.before_request) |begin| try begin(event_ctx);
        var request = std.heap.ArenaAllocator.init(gpa);
        defer request.deinit();
        const chat = try buildChatMessages(request.allocator(), sess, config, &media);

        var bridge = DeltaBridge{ .handler = on_event, .ctx = event_ctx, .inbox = config.inbox, .observer = observer };
        var response = try complete(gpa, io, config, client, chat, schemas, &bridge, &turns);
        defer response.deinit(gpa);
        if (config.inbox) |q| if (q.aborted()) return error.Aborted;

        if (config.price_book) |book| {
            if (response.usage) |*usage| book.applyWithImageSplit(usage, response.image_output_split);
        }

        var tool_calls_json: ?[]u8 = null;
        defer if (tool_calls_json) |t| gpa.free(t);
        if (config.checkpoint) |store| try store.ensureCurrent(io);
        if (response.tool_calls.len > 0) {
            tool_calls_json = try serializeToolCallsOpenAI(gpa, response.tool_calls);
        }

        const prev = sess.lastEntryId();
        const assistant_id = try sess.append(.{
            .id = "",
            .parent_id = prev,
            .role = "assistant",
            .content = response.content,
            .tool_calls_json = tool_calls_json,
            .api = config.api,
            .provider = config.provider,
            .model = config.model,
            .usage = response.usage,
            .continuation = response.continuation,
            .timestamp_ms = bridge.started_ms,
            .duration_ms = bridge.duration_ms,
            .source_stamp = session_mod.isoTimestamp(try session_mod.iso(request.allocator(), Io.Timestamp.now(io, .real).toMilliseconds())),
        });

        // From the first completed assistant onward the old rollback and
        // tool/checkpoint boundaries apply without a mixed-input exception.
        if (starting) |block| block.accepted_activity = true;
        mixed = null;
        if (typed) |follow_up| follow_up.accept();
        queued_mark = null;
        const current_text = try gpa.dupe(u8, response.content);
        gpa.free(last_text);
        last_text = current_text;
        emit(on_event, event_ctx, .{ .kind = .assistant, .text = response.content, .entry = sess.entry(assistant_id), .request_timestamp_ms = bridge.started_ms });

        if (response.tool_calls.len == 0) {
            pending = sess.beforeInput();
            if (config.inbox) |q| {
                if (turns + 1 >= config.max_turns) {
                    q.finish();
                    if (q.aborted()) return error.Aborted;
                    if (q.count() != 0) {
                        turns += 1;
                        break;
                    }
                } else if (try receiveQueued(io, sess, q, true, &media, on_event, event_ctx, typed, &queued_mark)) continue;
            }
            emit(on_event, event_ctx, .{ .kind = .done, .text = last_text });
            return .{
                .final_text = last_text,
                .turns = turns + 1,
                .hit_turn_limit = false,
            };
        }

        const tool_ctx: tools.ToolContext = .{
            .gpa = gpa,
            .io = io,
            .cwd = cwd,
            .shell_env = config.shell_env,
            .tool_home = config.tool_home,
            .mutation_queue = config.mutation_queue,
            .fuzzy_edits = config.fuzzy_edits,
            .read_execution = config.read_execution,
            .read_policy = config.read_policy,
        };
        for (response.tool_calls) |tc| {
            emit(on_event, event_ctx, .{ .kind = .tool_call, .name = tc.name, .id = tc.id, .text = tc.arguments });

            var result: tools.ToolResult = undefined;
            if (config.inbox != null and config.inbox.?.aborted()) {
                result = .{ .content = try gpa.dupe(u8, "Aborted before execution"), .is_error = true };
            } else if (!config.tool_filter.isEnabled(tc.name)) {
                result = .{
                    .content = try std.fmt.allocPrint(gpa, "tool disabled: {s}", .{tc.name}),
                    .is_error = true,
                };
            } else {
                result = try tools.execute(tool_ctx, tc.name, tc.arguments);
            }
            defer result.deinit(gpa);

            const result_id = try sess.append(.{
                .id = "",
                .parent_id = sess.lastEntryId(),
                .role = "tool",
                .content = result.content,
                .tool_call_id = tc.id,
                .tool_name = tc.name,
                .is_error = result.is_error,
                .timestamp_ms = @intCast(Io.Timestamp.now(io, .real).toMilliseconds()),
            });
            emit(on_event, event_ctx, .{ .kind = .tool_result, .name = tc.name, .id = tc.id, .text = result.content, .is_error = result.is_error, .entry = sess.entry(result_id), .details = result.details, .truncation = result.truncation, .search_details = result.search_details });
        }
        // A complete tool batch is a provider-replayable boundary. Do not
        // issue another request until its effects have a durable transcript.
        if (config.checkpoint) |store| {
            try store.save(io);
            if (starting) |block| block.recordCommit();
            if (typed) |follow_up| follow_up.recordCommit();
        }
        pending = sess.beforeInput();
        if (config.inbox) |q| if (q.aborted()) return error.Aborted;
        if (first_input) |fence| {
            // Image payloads are keyed to their original entry IDs and
            // cannot be carried through a replay projection.
            if (!projected_midrun and turns + 1 < config.max_turns and media.by_id.count() == 0) {
                const active = try sess.branchEntries(gpa);
                defer gpa.free(active);
                for (active, 0..) |entry, index| {
                    if (!std.mem.eql(u8, entry.id, fence)) continue;
                    const usage = config.usage(active, schemas);
                    if (context_budget.planKeepingSuffix(active, usage, 0, active.len - index)) |plan| {
                        projected_midrun = true; // at most one attempt per run
                        try automaticProjection(io, sess, config, plan, usage, true, on_event, event_ctx);
                        pending = sess.beforeInput();
                    }
                    break;
                }
            }
        }
        if (config.inbox) |q| {
            if (q.aborted()) return error.Aborted;
            if (turns + 1 < config.max_turns) _ = try receiveQueued(io, sess, q, false, &media, on_event, event_ctx, typed, &queued_mark);
        }
    }

    emit(on_event, event_ctx, .{ .kind = .turn_limit, .text = last_text });
    return .{
        .final_text = last_text,
        .turns = turns,
        .hit_turn_limit = true,
    };
}

fn automaticProjection(io: Io, sess: *session_mod.Session, config: AgentConfig, plan: context_budget.Plan, usage: context_budget.Usage, after_tools: bool, on_event: ?EventHandler, ctx: ?*anyopaque) !void {
    if (config.inbox) |queue| queue.compacting.store(true, .release);
    defer if (config.inbox) |queue| queue.compacting.store(false, .release);
    emit(on_event, ctx, .{ .kind = .compaction_start, .after_tool_batch = after_tools });
    if (config.inbox) |queue| if (queue.aborted()) {
        emit(on_event, ctx, .{ .kind = .compaction_end, .is_error = true, .text = "Aborted" });
        return error.Aborted;
    };
    const options = automaticCompactionOptions(plan, usage);
    const compacted = (if (config.checkpoint) |store| compaction_mod.compactStored(store, io, options, usage.tokens) else compaction_mod.compactWithResult(sess, options, usage.tokens)) catch |err| {
        emit(on_event, ctx, .{ .kind = .compaction_end, .is_error = true, .text = @errorName(err) });
        return err;
    };
    if (compacted) |result| {
        if (config.inbox) |queue| queue.message_count.store(result.activeMessages, .release);
    }
    emit(on_event, ctx, .{ .kind = .compaction_end, .compacted = compacted });
}

fn emit(handler: ?EventHandler, ctx: ?*anyopaque, event: AgentEvent) void {
    if (handler) |h| h(ctx, event);
}

fn sameField(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |v| return std.mem.eql(u8, v, b orelse return false);
    return b == null;
}

// Opaque provider state (e.g. Gemini signatures) never travels across
// providers, APIs or model IDs. Do this before handing history to an
// injected client, not just in a particular transport serializer.
fn continuationFor(e: *const session_mod.SessionEntry, config: AgentConfig) ?[]const u8 {
    if (e.continuation == null or !std.mem.eql(u8, e.role, "assistant")) return null;
    if (!sameField(e.provider, config.provider) or !sameField(e.model, config.model) or !sameField(e.api, config.api)) return null;
    return e.continuation;
}

fn buildChatMessages(arena: std.mem.Allocator, sess: *session_mod.Session, config: AgentConfig, media: *const Attachments) ![]const ai.ChatMessage {
    const system_body = if (config.context_prompt.len > 0)
        try std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ config.system_prompt, config.context_prompt })
    else
        config.system_prompt;
    var history = try ai.replay.History.init(arena, system_body);
    for (try sess.branchEntries(arena)) |e| {
        const attached = media.by_id.get(e.id);
        try history.append(.{
            // Match Pi's convertToLlm: custom context is inert, user-level
            // text on the wire, never a system message or an executable hook.
            .role = if (std.mem.eql(u8, e.role, "custom")) "user" else e.role,
            .content = if (attached) |input| e.content[0..input.text_len] else e.content,
            .images = if (attached) |input| input.images else &.{},
            .tool_call_id = e.tool_call_id,
            .tool_calls_json = e.tool_calls_json,
            .tool_name = e.tool_name,
            .continuation = continuationFor(e, config),
            .is_error = e.is_error,
        });
    }
    return history.finish();
}

fn serializeToolCallsOpenAI(gpa: std.mem.Allocator, tcs: []const ai.ToolCall) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    try aw.writer.writeAll("[");
    for (tcs, 0..) |tc, i| {
        if (i > 0) try aw.writer.writeAll(",");
        try aw.writer.writeAll("{\"id\":");
        try std.json.Stringify.value(tc.id, .{}, &aw.writer);
        try aw.writer.writeAll(",\"type\":\"function\",\"function\":{\"name\":");
        try std.json.Stringify.value(tc.name, .{}, &aw.writer);
        try aw.writer.writeAll(",\"arguments\":");
        try std.json.Stringify.value(tc.arguments, .{}, &aw.writer);
        try aw.writer.writeAll("}}");
    }
    try aw.writer.writeAll("]");
    return try aw.toOwnedSlice();
}

test "terminal diagnostics remain local and do not enter replay or the context token estimate" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var sess = try session_mod.Session.init(t.allocator, "terminal-diagnostics", ".");
    defer sess.deinit();
    const u = try sess.appendMessage(null, "user", "fictional admitted prompt", null, null);
    const previous = try sess.appendMessage(u, "assistant", "fictional ordinary reply", null, null);
    const partial = try sess.append(.{
        .id = "",
        .parent_id = previous,
        .role = "assistant",
        .content = "fictional partial local result",
        .stop_reason = .aborted,
        .is_error = true,
    });
    const failed = try sess.append(.{
        .id = "",
        .parent_id = partial,
        .role = "assistant",
        .content = "   ",
        .stop_reason = .@"error",
        .is_error = true,
    });
    try t.expectEqualStrings("fictional partial local result", sess.lastAssistantText().?);
    try t.expectError(error.InvalidStopReason, sess.append(.{
        .id = "",
        .parent_id = failed,
        .role = "assistant",
        .content = "must never replay an unflagged failure",
        .stop_reason = .@"error",
    }));
    try t.expectEqualStrings(failed, sess.lastEntryId().?);
    const media: Attachments = .{ .arena = a, .blocked = true };
    const options: AgentConfig = .{ .system_prompt = "fictional system" };
    const projected = try buildChatMessages(a, &sess, options, &media);
    try t.expectEqual(@as(usize, 3), projected.len);
    try t.expectEqualStrings("fictional system", projected[0].content);
    try t.expectEqualStrings("fictional admitted prompt", projected[1].content);
    try t.expectEqualStrings("fictional ordinary reply", projected[2].content);
    const path = try sess.branchEntries(a);
    try t.expectEqual(@as(usize, 4), path.len);
    try t.expectEqual(options.usage(path[0..2], "").tokens, options.usage(path, "").tokens);
    try t.expectEqual(
        try context_budget.projectedTokens(a, sess.entries.items[0..2]),
        try context_budget.projectedTokens(a, sess.entries.items),
    );
}

test "agent loop executes tool then finishes with mock model" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mock = @import("../ai/mock.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const tmp_path = path_buf[0..n];

    const script =
        \\[
        \\  {"content":"Writing marker.","tool_calls":[{"id":"c1","name":"write","arguments":"{\"path\":\"marker.txt\",\"content\":\"agent-loop-ok\"}"}]},
        \\  {"content":"Marker written successfully.","tool_calls":[]}
        \\]
    ;
    var m = try mock.MockModel.loadFromJson(gpa, script);
    defer m.deinit(gpa);

    var sess = try session_mod.Session.init(gpa, "test-loop", tmp_path);
    defer sess.deinit();

    var result = try run(gpa, io, tmp_path, m.client(), &sess, "write a marker file", .{}, null, null);
    defer result.deinit(gpa);

    try std.testing.expectEqualStrings("Marker written successfully.", result.final_text);
    try std.testing.expect(!result.hit_turn_limit);
    try std.testing.expect(result.turns >= 2);

    const marker_path = try std.fs.path.join(gpa, &.{ tmp_path, "marker.txt" });
    defer gpa.free(marker_path);
    const data = try std.Io.Dir.cwd().readFileAlloc(io, marker_path, gpa, .limited(1024));
    defer gpa.free(data);
    try std.testing.expectEqualStrings("agent-loop-ok", data);
}

/// Records the system message content from the first complete() call.
const SystemRecorder = struct {
    last_system: ?[]u8 = null,
    gpa: std.mem.Allocator,

    fn deinit(self: *SystemRecorder) void {
        if (self.last_system) |s| self.gpa.free(s);
        self.* = undefined;
    }

    fn client(self: *SystemRecorder) ai.ModelClient {
        return .{ .ptr = self, .completeFn = completeImpl };
    }

    fn completeImpl(ptr: *anyopaque, gpa: std.mem.Allocator, messages: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
        _ = tools_json;
        const self: *SystemRecorder = @ptrCast(@alignCast(ptr));
        if (messages.len > 0 and std.mem.eql(u8, messages[0].role, "system")) {
            if (self.last_system) |old| self.gpa.free(old);
            self.last_system = try self.gpa.dupe(u8, messages[0].content);
        }
        return .{
            .content = try gpa.dupe(u8, "ok"),
            .tool_calls = try gpa.alloc(ai.ToolCall, 0),
        };
    }
};

test "updated agent_cfg.context_prompt appears in next chat system message" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const tmp_path = path_buf[0..n];

    var sess = try session_mod.Session.init(gpa, "sys-rec", tmp_path);
    defer sess.deinit();

    var recorder = SystemRecorder{ .gpa = gpa };
    defer recorder.deinit();

    var cfg = AgentConfig{
        .system_prompt = "BASE",
        .context_prompt = "CONTEXT-V1",
    };
    var result1 = try run(gpa, io, tmp_path, recorder.client(), &sess, "hi", cfg, null, null);
    defer result1.deinit(gpa);
    try std.testing.expect(recorder.last_system != null);
    try std.testing.expect(std.mem.indexOf(u8, recorder.last_system.?, "CONTEXT-V1") != null);

    // Simulate /reload applying new context into agent_cfg
    cfg.context_prompt = "CONTEXT-V2-RELOADED";
    var result2 = try run(gpa, io, tmp_path, recorder.client(), &sess, "again", cfg, null, null);
    defer result2.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, recorder.last_system.?, "CONTEXT-V2-RELOADED") != null);
}

test "retry policy backoff is capped and never changes the turn limit" {
    const ordinary = RetryPolicy{};
    try std.testing.expect(!ordinary.enabled);
    try std.testing.expectEqual(@as(usize, 2000), ordinary.delay(1));
    try std.testing.expectEqual(@as(usize, 8000), ordinary.delay(3));
    const large = RetryPolicy{ .base_delay_ms = 30000 };
    try std.testing.expectEqual(@as(usize, 60000), large.delay(5));
    try std.testing.expect(!(RetryPolicy{ .max_retries = 6 }).valid());
    const capped: RetryPolicy = .{ .base_delay_ms = 25, .max_agent_delay_ms = 10 };
    try std.testing.expectEqual(@as(usize, 10), capped.delay(1));
    try std.testing.expectEqual(@as(usize, 10), capped.delay(5));
    try std.testing.expect(!(RetryPolicy{ .max_agent_delay_ms = 9 }).valid());
    try std.testing.expect(!(RetryPolicy{ .max_agent_delay_ms = 60_001 }).valid());
}
