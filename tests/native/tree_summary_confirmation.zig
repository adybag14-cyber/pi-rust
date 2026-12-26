//! Private offline confirmation witnesses for the existing /tree fixture.
//! Only the owner-side open boundary affirms a fresh offer. The raw source
//! receives only the dedicated collected request, never a Store or reader.
const std = @import("std");
const pi = @import("pi_zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const attempt = pi.fixture_summary_attempt;
const Control = pi.fixture_summary_control;
const consent = pi.fixture_summary_confirmation;
const dedicated = pi.fixture_summary_dedicated;
const LiveState = pi.coding_agent.live_state.LiveState;
pub const physical_a = "fictional-tree-consent-a";
pub const physical_b = "fictional-tree-consent-b";
const api = "openai-completions";
pub const focus = "focus on separately confirmed facts";
pub const waiting = "fixture confirmation worker waiting";
pub const accepted = "fictional separately confirmed branch summary";
pub const withheld = "PRIVATE-CONSENT-CANCELLED-BODY";
const catalogue = [_]pi.coding_agent.models.Model{
    .{ .provider = "openai", .api = api, .id = physical_a, .name = "Fictional A", .contextWindow = 32_768, .maxTokens = 128, .inputLimits = .{ .maxRequestBytes = 8192 } },
    .{ .provider = "openai", .api = api, .id = physical_b, .name = "Fictional B", .contextWindow = 16_384, .maxTokens = 96, .inputLimits = .{ .maxRequestBytes = 8192 } },
};
const usage = ",\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":3}}}";
const good_body = "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"" ++ accepted ++ "\"}}]" ++ usage;
const cancel_body = "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"" ++ withheld ++ "\"}}]" ++ usage;

pub const Arm = enum {
    consent_success,
    consent_stale_selection,
    consent_revoked,
    consent_wrong_purpose,
    consent_consumed,
    consent_cancel_retry,
    consent_prepare_allocation_failure,
    consent_open_allocation_failure,
    consent_abandoned_before_open,
    consent_tree_cancel,
    consent_modal_cancel,
    consent_custom_cancel,
    consent_plain,
    consent_skip,

    pub fn succeeds(self: Arm) bool {
        return self == .consent_success or self == .consent_cancel_retry;
    }

    pub fn waits(self: Arm) bool {
        return self == .consent_consumed or self == .consent_cancel_retry;
    }

    pub fn plain(self: Arm) bool {
        return self == .consent_plain or self == .consent_skip;
    }

    pub fn unopened(self: Arm) bool {
        return self.plain() or self == .consent_tree_cancel or self == .consent_modal_cancel or self == .consent_custom_cancel;
    }

    pub fn rejected(self: Arm) bool {
        return !self.succeeds() and !self.unopened() and self != .consent_abandoned_before_open;
    }
};

const LeaseRecord = struct {
    calls: usize,
    streams: usize,
    complete_error: ?anyerror,
    final_state: []const u8,
    receipt_finalized: bool,
};

/// Observe the exact result of the real SDK purpose guard without changing
/// its client, request or receipt. The worker-side wrapper owns no Store,
/// reader, live selection or grant; the record is published only on release.
const WitnessedLease = struct {
    inner: attempt.Attempt,
    control: *Control,
    record: *?LeaseRecord,
    calls: usize = 0,
    streams: usize = 0,
    complete_error: ?anyerror = null,

    fn complete(raw: *anyopaque, a: Allocator, messages: []const pi.ai.ChatMessage, tools: []const u8) !pi.ai.ModelResponse {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.calls += 1;
        return self.inner.host.client.complete(a, messages, tools) catch |err| {
            self.complete_error = err;
            return err;
        };
    }

    fn stream(raw: *anyopaque, a: Allocator, messages: []const pi.ai.ChatMessage, tools: []const u8, sink: pi.ai.sse.Sink) !pi.ai.ModelResponse {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.streams += 1;
        return self.inner.host.client.stream(a, messages, tools, sink);
    }

    fn receipt(raw: ?*anyopaque) ?attempt.Receipt {
        const self: *const @This() = @ptrCast(@alignCast(raw.?));
        return self.inner.receipt();
    }

    fn close(raw: ?*anyopaque, a: Allocator) void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        std.debug.assert(self.record.* == null);
        self.record.* = .{
            .calls = self.calls,
            .streams = self.streams,
            .complete_error = self.complete_error,
            .final_state = @tagName(self.control.state.load(.acquire)),
            .receipt_finalized = self.inner.receipt() != null,
        };
        self.inner.release(a);
        a.destroy(self);
    }
};

const Recorded = struct {
    identity_ok: bool,
    raw_invoked: bool,
    raw_joined: bool,
    observation: pi.fixture_summary_receipt,
};

const RawWitness = struct {
    arm: Arm,
    force_refusal: bool = false,
    calls: std.atomic.Value(usize) = .init(0),
    exits: std.atomic.Value(usize) = .init(0),
    cancelled: std.atomic.Value(bool) = .init(false),
    blocked: Io.Event = .unset,
    receipts: [2]?Recorded = @splat(null),
    observed: usize = 0,

    fn response(raw: ?*anyopaque, a: Allocator, io: Io, request: dedicated.RawRequest) ![]u8 {
        const self: *RawWitness = @ptrCast(@alignCast(raw.?));
        const t = std.testing;
        const slot = self.calls.fetchAdd(1, .release);
        defer _ = self.exits.fetchAdd(1, .release);
        try t.expect(self.arm.succeeds() or self.arm.waits());
        try t.expect(slot == 0 or (slot == 1 and self.arm == .consent_cancel_retry));
        try t.expect(request.format == .chat and !request.control.cancelled());
        try t.expectEqual(@as(usize, 2048), request.max_response_bytes);
        try t.expect(request.body.len <= 4096);
        try t.expectEqual(@as(usize, 0), request.options.provider_retry.max_retries);
        try t.expect(request.options.replay_admission == .deny);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, request.body, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try t.expectEqualStrings(physical_a, obj.get("model").?.string);
        try t.expectEqual(@as(i64, 64), obj.get("max_completion_tokens").?.integer);
        try t.expect(obj.get("tools") == null and obj.get("stream") == null and obj.get("stream_options") == null);
        const messages = obj.get("messages").?.array.items;
        try t.expectEqual(@as(usize, 2), messages.len);
        try t.expectEqualStrings("system", messages[0].object.get("role").?.string);
        try t.expectEqualStrings("user", messages[1].object.get("role").?.string);
        const data = try std.json.parseFromSlice(std.json.Value, a, messages[1].object.get("content").?.string, .{});
        defer data.deinit();
        const inner = data.value.object;
        try t.expectEqual(@as(usize, 5), inner.count());
        try t.expectEqualStrings("pi-zig-summary-v1", inner.get("schema").?.string);
        try t.expectEqualStrings("branch", inner.get("purpose").?.string);
        const cancel = self.arm.waits() and slot == 0;
        try t.expectEqualStrings(if (cancel) "" else focus, inner.get("customInstructions").?.string);
        const rows = inner.get("rows").?.array.items;
        try t.expectEqual(@as(usize, 2), rows.len);
        for (rows, [_][2][]const u8{ .{ "user", "outgoing-visible-question" }, .{ "assistant", "outgoing-visible-answer" } }) |row, expected| {
            try t.expectEqual(@as(usize, 2), row.object.count());
            try t.expectEqualStrings(expected[0], row.object.get("role").?.string);
            try t.expectEqualStrings(expected[1], row.object.get("text").?.string);
        }
        if (self.force_refusal) return a.dupe(u8, "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":null,\"refusal\":\"fixture-private-refusal\"}}]" ++ usage);
        if (!cancel) return a.dupe(u8, good_body);
        // The real foreground monitor, not this worker, consumes Ctrl+C.
        try pi.tui.render.printLine(io, waiting);
        self.blocked.wait(io) catch |err| {
            if (err != error.Canceled) return err;
            self.cancelled.store(true, .release);
            return a.dupe(u8, cancel_body);
        };
        return error.UnexpectedFixtureWake;
    }

    fn observe(raw: ?*anyopaque, receipt: dedicated.Receipt) void {
        const self: *RawWitness = @ptrCast(@alignCast(raw.?));
        const slot = self.observed;
        self.observed += 1;
        if (slot >= self.receipts.len) return;
        self.receipts[slot] = .{
            .identity_ok = receipt.format == .chat and std.mem.eql(u8, receipt.physical_model_id, physical_a),
            .raw_invoked = receipt.raw_invoked,
            .raw_joined = self.calls.load(.acquire) == self.exits.load(.acquire),
            .observation = receipt.observation,
        };
    }
};

/// The existing private tree host may verify its scratch archive between the
/// joined cancelled attempt and a later explicit fresh confirmation. Never
/// forwarded to the SDK owner, dedicated raw callback, or selected client.
pub const RetryCheck = struct {
    context: *anyopaque,
    check: *const fn (*anyopaque) anyerror!void,
};

pub const Fixture = struct {
    arm: Arm,
    live: *LiveState,
    retry: RetryCheck,
    owner: consent.Owner = undefined,
    raw: RawWitness = undefined,
    physical: []const u8 = physical_a,
    input_limits: pi.ai.transport.InputLimits = .{},
    output_limit: ?usize = null,
    offers: [2]?*consent.Confirmation = @splat(null),
    // Only an already-consumed/abandoned copy is kept for negative probes,
    // never as a reusable or persistently installed affirmative capability.
    consumed_witness: ?attempt.OneShot = null,
    opens: usize = 0,
    affirmed: usize = 0,
    acquired: usize = 0,
    released: [2]?LeaseRecord = @splat(null),
    retry_checks: usize = 0,
    open_error: ?anyerror = null,

    pub fn initialize(self: *Fixture) !void {
        self.raw = .{ .arm = self.arm };
        self.live.available = &catalogue;
        self.live.catalog = .{ .models = &catalogue };
        self.live.model_display.* = "fictional-display-only";
        self.live.active_model = &self.physical;
        self.live.active_input_limits = &self.input_limits;
        self.live.requested_input_bytes = 6144;
        self.live.active_output_limit = &self.output_limit;
        self.live.requested_output_limit = 64;
        self.live.requested_context_window = 32_768;
        self.live.agent_cfg.provider = "openai";
        self.live.agent_cfg.api = api;
        self.select(physical_a);
        self.owner = .{ .live = self.live, .receipt_sink = .{ .context = &self.raw, .observe = RawWitness.observe } };
        try self.owner.replaceGrant(.{
            .route = .chat,
            .raw = .{ .context = &self.raw, .response = RawWitness.response },
            .limits = .{ .request_bytes = 4096, .output_tokens = 96, .response_bytes = 2048, .timeout_ms = 8000 },
        });
    }

    pub fn deinit(self: *Fixture, a: Allocator) void {
        self.consumed_witness = null;
        for (&self.offers) |*offer| if (offer.*) |value| {
            value.deinit(a);
            offer.* = null;
        };
    }

    pub fn select(self: *Fixture, model: []const u8) void {
        self.physical = model;
        self.live.agent_cfg.model = self.physical;
        self.live.applyMetadata(model);
    }

    pub fn factory(self: *Fixture) attempt.Factory {
        return .{ .context = self, .open = open };
    }

    fn open(raw: ?*anyopaque, a: Allocator, io: Io, control: *Control) !attempt.Attempt {
        const self: *Fixture = @ptrCast(@alignCast(raw.?));
        const t = std.testing;
        const slot = self.opens;
        self.opens += 1;
        try t.expect(control.state.load(.acquire) == .active);
        try t.expect(!self.arm.unopened() and (slot == 0 or (slot == 1 and self.arm.waits())));
        if (slot == 1) {
            try t.expectEqual(@as(usize, 1), self.raw.observed);
            try t.expect(self.raw.cancelled.load(.acquire));
            try self.retry.check(self.retry.context);
            self.retry_checks += 1;
        }
        if (self.arm == .consent_prepare_allocation_failure) {
            var zero: [0]u8 = .{};
            var exhausted = std.heap.FixedBufferAllocator.init(&zero);
            const prepared = self.owner.prepare(exhausted.allocator(), .branch);
            try t.expectError(error.OutOfMemory, prepared);
            self.open_error = error.OutOfMemory;
            return error.OutOfMemory;
        }
        // Allocate the witnessing wrapper before affirm and SDK open, so a failed
        // allocation can never strand an already-opened SDK lease.
        const witness = try a.create(WitnessedLease);
        errdefer a.destroy(witness);
        const confirmed = if (slot == 1 and self.arm == .consent_consumed)
            self.consumed_witness.?
        else fresh: {
            // This is the real picker factory.open after affirmative choice
            // and draft preparation. No persistent pre-affirmed capability.
            const offer = try self.owner.prepare(a, if (self.arm == .consent_wrong_purpose) .compaction else .branch);
            self.offers[slot] = offer;
            errdefer offer.decline();
            const detail = offer.details();
            try t.expectEqualStrings(physical_a, detail.physical_model_id);
            try t.expectEqualStrings(api, detail.api);
            try t.expect(detail.purpose == (if (self.arm == .consent_wrong_purpose) @as(@TypeOf(detail.purpose), .compaction) else .branch));
            try t.expectEqual(@as(usize, 4096), detail.input_bytes);
            try t.expectEqual(@as(usize, 64), detail.output_tokens);
            try t.expectEqual(@as(usize, 2048), detail.response_bytes);
            try t.expectEqual(@as(usize, 8000), detail.timeout_ms);
            try t.expectEqual(@as(?usize, 32_768), detail.context_window);
            if (slot == 1) try t.expect(offer != self.offers[0].?);
            const one_shot = try offer.affirm();
            errdefer one_shot.abandon();
            self.affirmed += 1;
            if (self.arm == .consent_stale_selection) {
                // Exact round-trip physical metadata now matches again, but
                // the actual LiveState revision invalidates this affirmation.
                self.select(physical_b);
                self.select(physical_a);
                try t.expect(self.live.summary_selection_revision.? > detail.model_revision);
            }
            if (self.arm == .consent_revoked) try self.owner.revoke();
            if (self.arm == .consent_abandoned_before_open) {
                // Both borrowed copies must become dead without an SDK open.
                const copied = one_shot;
                one_shot.abandon();
                copied.abandon();
                self.consumed_witness = copied;
                self.open_error = error.Aborted;
                return error.Aborted;
            }
            break :fresh one_shot;
        };
        // Even if SDK open fails, there is no live affirmation left on this
        // submission boundary. After a successful open, abandoning the
        // consumed copy must not cancel or release the active joined lease.
        defer {
            confirmed.abandon();
            self.consumed_witness = confirmed;
        }
        if (self.arm == .consent_open_allocation_failure) {
            // The actual SDK open consumes the affirmative confirmation
            // before selected snapshot/lease allocation can fail.
            var zero: [0]u8 = .{};
            var exhausted = std.heap.FixedBufferAllocator.init(&zero);
            const failed = confirmed.open(exhausted.allocator(), io, control);
            try t.expectError(error.OutOfMemory, failed);
            self.open_error = error.OutOfMemory;
            return error.OutOfMemory;
        }
        const lease = confirmed.open(a, io, control) catch |err| {
            self.open_error = err;
            return err;
        };
        witness.* = .{ .inner = lease, .control = control, .record = &self.released[self.acquired] };
        self.acquired += 1;
        return .{
            .host = .{
                .client = .{ .ptr = witness, .completeFn = WitnessedLease.complete, .streamFn = WitnessedLease.stream },
                .timeout_ms = lease.host.timeout_ms,
                .observation_sink = lease.host.observation_sink,
            },
            .context = witness,
            .close = WitnessedLease.close,
            .read_receipt = WitnessedLease.receipt,
        };
    }

    pub fn verify(self: *Fixture, a: Allocator) !void {
        const t = std.testing;
        const opens: usize = if (self.arm.unopened()) 0 else if (self.arm.waits()) 2 else 1;
        const affirmed: usize = if (self.arm == .consent_prepare_allocation_failure) 0 else if (self.arm == .consent_consumed) 1 else opens;
        const acquired: usize = switch (self.arm) {
            .consent_success, .consent_consumed, .consent_wrong_purpose => 1,
            .consent_cancel_retry => 2,
            else => 0,
        };
        const raw_calls: usize = if (self.arm == .consent_wrong_purpose) 0 else acquired;
        try t.expectEqual(opens, self.opens);
        try t.expectEqual(affirmed, self.affirmed);
        try t.expectEqual(acquired, self.acquired);
        try t.expectEqual(acquired, self.raw.observed);
        try t.expectEqual(raw_calls, self.raw.calls.load(.acquire));
        try t.expectEqual(raw_calls, self.raw.exits.load(.acquire));
        try t.expectEqual(self.arm.waits(), self.raw.cancelled.load(.acquire));
        try t.expectEqual(@as(usize, @intFromBool(self.arm.waits())), self.retry_checks);
        const expected_error: ?anyerror = switch (self.arm) {
            .consent_stale_selection, .consent_revoked => error.StaleSummaryConfirmation,
            .consent_consumed => error.SummaryConfirmationUsed,
            .consent_prepare_allocation_failure, .consent_open_allocation_failure => error.OutOfMemory,
            .consent_abandoned_before_open => error.Aborted,
            else => null,
        };
        try t.expectEqual(expected_error, self.open_error);
        for (self.raw.receipts, 0..) |item, i| {
            if (i >= acquired) {
                try t.expect(item == null and self.released[i] == null);
                continue;
            }
            const record = item orelse return error.ExpectedConsentReceipt;
            const released = self.released[i] orelse return error.ExpectedConsentRelease;
            try t.expect(record.identity_ok and record.raw_joined and released.receipt_finalized);
            try t.expectEqual(@as(usize, 1), released.calls);
            try t.expectEqual(@as(usize, 0), released.streams);
            if (self.arm == .consent_wrong_purpose) {
                try t.expectEqual(@as(?anyerror, error.SummaryConsentPurposeMismatch), released.complete_error);
                try t.expectEqualStrings("finished", released.final_state);
                try t.expect(!record.raw_invoked and record.observation.client == .invoked_response_unknown and record.observation.numeric == .unvalidated);
                continue;
            }
            try t.expect(released.complete_error == null);
            try t.expectEqualStrings(if (self.arm.waits() and i == 0) "finished_cancelled" else "finished_commit", released.final_state);
            try t.expect(record.raw_invoked and record.observation.client != .not_invoked and record.observation.numeric == .reported);
            const observed = record.observation.numeric.reported;
            try t.expectEqual(@as(u64, 12), observed.input_total);
            try t.expectEqual(@as(u64, 4), observed.output_total);
            try t.expectEqual(@as(?u64, 3), observed.cached_tokens);
            try t.expectEqual(@as(?u64, 16), observed.total_tokens);
            try t.expect(observed.total_validity == .consistent and observed.normalized != null and observed.normalized.?.cost == null);
        }
        for (self.offers, 0..) |offer, i| {
            if (i >= affirmed) {
                try t.expect(offer == null);
                continue;
            }
            const value = offer orelse return error.ExpectedConsentOffer;
            // Neither an already-opened attempt nor an admitted open failure
            // may grant another attempt through its consumed affirmation.
            try t.expectError(error.SummaryConfirmationUsed, value.affirm());
        }
        if (self.consumed_witness) |copied| {
            copied.abandon();
            copied.abandon();
            var control: Control = .{};
            try t.expectError(error.SummaryConfirmationUsed, copied.open(a, self.live.io, &control));
            try t.expect(control.state.load(.acquire) == .active);
        } else try t.expect(affirmed == 0);
        try t.expectEqual(raw_calls, self.raw.calls.load(.acquire));
        try t.expectEqual(acquired, self.raw.observed);
    }
};
