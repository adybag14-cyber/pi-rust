//! Offline-only per-request affirmative admission above a reusable host
//! grant. Normal launchers do not install this owner. No provider lookup,
//! endpoint, credential, price or ordinary-model setting is changed.
const std = @import("std");
const ai = @import("../ai/root.zig");
const summary = @import("../agent/summary_provider.zig");
const model = @import("../agent/summary_model.zig");
const attempts = @import("../agent/summary_attempt.zig");
const dedicated = @import("../agent/summary_dedicated.zig");
const wire = @import("../agent/summary_decode.zig");
const live_state = @import("live_state.zig");
const selected_binding = @import("summary_binding.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const eq = std.mem.eql;

/// Embedding owner, operated only on the thread that owns LiveState.
/// Grant changes must use replaceGrant/revoke. LiveState's existing
/// metadata update boundary automatically invalidates model revisions,
/// including exact round trips. Call selectionChanged for independent
/// embedding policy changes outside that boundary. Snapshot comparison
/// also rejects current differences. No live configuration is installed
/// or modified by this layer.
pub const Owner = struct {
    live: *const live_state.LiveState,
    receipt_sink: ?dedicated.ReceiptSink = null,
    grant: ?selected_binding.OfflineGrant = null,
    grant_generation: u64 = 0,
    selection_generation: u64 = 0,
    exhausted: bool = false,

    fn asBinding(self: *const Owner) selected_binding.Binding {
        return .{ .live = self.live, .grant = self.grant, .receipt_sink = self.receipt_sink };
    }

    pub fn replaceGrant(self: *Owner, grant: ?selected_binding.OfflineGrant) !void {
        // Invalidate old consent even if replacement metadata is identical.
        // Exhaustion fails closed and cannot resurrect an old generation.
        self.grant = null;
        if (self.exhausted) return error.SummaryConfirmationGenerationExhausted;
        self.grant_generation = std.math.add(u64, self.grant_generation, 1) catch {
            self.exhausted = true;
            return error.SummaryConfirmationGenerationExhausted;
        };
        self.grant = grant;
    }

    pub fn revoke(self: *Owner) !void {
        return self.replaceGrant(null);
    }

    pub fn selectionChanged(self: *Owner) !void {
        if (self.exhausted) return error.SummaryConfirmationGenerationExhausted;
        self.selection_generation = std.math.add(u64, self.selection_generation, 1) catch {
            self.exhausted = true;
            self.grant = null;
            return error.SummaryConfirmationGenerationExhausted;
        };
    }

    /// Create an inert owned offer. No raw callback, transport, request
    /// client or cancellation control is constructed. Only the affirmative
    /// owner action on this exact offer may expose its scoped one-shot capability.
    pub fn prepare(self: *Owner, a: Allocator, purpose: summary.Purpose) !*Confirmation {
        if (self.exhausted or self.grant == null) return error.SummaryProviderUnavailable;
        const model_revision = self.live.summary_selection_revision orelse return error.SummaryConfirmationGenerationExhausted;
        const binding = self.asBinding();
        var snapshot = try binding.confirmationSnapshot(a);
        errdefer snapshot.deinit(a);
        const out = try a.create(Confirmation);
        out.* = .{
            .owner = self,
            .selected = snapshot,
            .purpose = purpose,
            .grant_generation = self.grant_generation,
            .selection_generation = self.selection_generation,
            .model_revision = model_revision,
        };
        return out;
    }
};

/// Borrowed presentation view of the owned confirmation snapshot. API is
/// explicit canonical identity; the physical id is owned by Confirmation,
/// never by a mutable model display. No transcript, keys, or request text.
pub const Details = struct {
    physical_model_id: []const u8,
    api: []const u8,
    purpose: summary.Purpose,
    input_bytes: usize,
    output_tokens: usize,
    response_bytes: usize,
    timeout_ms: usize,
    context_window: ?usize,
    grant_generation: u64,
    selection_generation: u64,
    model_revision: u64,
};

const Phase = enum { offered, affirmed, consumed };

pub const Confirmation = struct {
    owner: *Owner,
    selected: dedicated.Snapshot,
    purpose: summary.Purpose,
    grant_generation: u64,
    selection_generation: u64,
    model_revision: u64,
    phase: Phase = .offered,

    pub fn details(self: *const Confirmation) Details {
        return .{
            .physical_model_id = self.selected.physical_model_id,
            .api = if (self.selected.format == .chat) "openai-completions" else "openai-responses",
            .purpose = self.purpose,
            .input_bytes = self.selected.input_limits.maxRequestBytes.?,
            .output_tokens = self.selected.output_tokens,
            .response_bytes = self.selected.response_bytes,
            .timeout_ms = self.selected.timeout_ms,
            .context_window = self.selected.context_window,
            .grant_generation = self.grant_generation,
            .selection_generation = self.selection_generation,
            .model_revision = self.model_revision,
        };
    }

    /// Dispose only after no previously returned one-shot copy may be opened
    /// or abandoned.
    /// An already-open lease owns its own clone and is independent of this
    /// offer; it follows its existing active AttemptControl lifetime.
    pub fn deinit(self: *Confirmation, a: Allocator) void {
        self.selected.deinit(a);
        a.destroy(self);
    }

    pub fn decline(self: *Confirmation) void {
        self.phase = .consumed;
    }

    fn generationCurrent(self: *const Confirmation) bool {
        const model_revision = self.owner.live.summary_selection_revision orelse return false;
        return !self.owner.exhausted and self.owner.grant != null and
            self.grant_generation == self.owner.grant_generation and
            self.selection_generation == self.owner.selection_generation and
            self.model_revision == model_revision;
    }

    pub fn affirm(self: *Confirmation) !attempts.OneShot {
        if (self.phase != .offered) return error.SummaryConfirmationUsed;
        if (!self.generationCurrent()) {
            self.phase = .consumed;
            return error.StaleSummaryConfirmation;
        }
        self.phase = .affirmed;
        return .{ .context = self, .open_once = open, .abandon_once = abandon };
    }

    fn abandon(ctx: ?*anyopaque) void {
        const self: *Confirmation = @ptrCast(@alignCast(ctx.?));
        self.decline();
    }

    fn sameSelection(a: *const dedicated.Snapshot, b: *const dedicated.Snapshot) bool {
        return a.format == b.format and eq(u8, a.physical_model_id, b.physical_model_id) and
            std.meta.eql(a.input_limits, b.input_limits) and a.output_tokens == b.output_tokens and
            a.response_bytes == b.response_bytes and a.timeout_ms == b.timeout_ms and
            a.context_window == b.context_window;
    }

    fn open(ctx: ?*anyopaque, a: Allocator, io: Io, control: *summary.AttemptControl) !attempts.Attempt {
        const self: *Confirmation = @ptrCast(@alignCast(ctx.?));
        if (self.phase != .affirmed) return error.SummaryConfirmationUsed;
        // Consume before any failed admission, cancellation, allocation or
        // stale check. An old affirmative action never admits a retry.
        self.phase = .consumed;
        if (!self.generationCurrent()) return error.StaleSummaryConfirmation;
        if (control.cancelled()) return error.Aborted;
        if (control.state.load(.acquire) != .active) return error.SummaryAttemptAlreadyUsed;
        const grant = self.owner.grant orelse return error.StaleSummaryConfirmation;
        const binding = self.owner.asBinding();
        var current = binding.confirmationSnapshot(a) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.StaleSummaryConfirmation,
        };
        defer current.deinit(a);
        if (!sameSelection(&self.selected, &current)) return error.StaleSummaryConfirmation;

        // Allocate the outer purpose guard before opening the inner lease:
        // failure cannot leave an opened, unfinalized attempt behind.
        const guard = try a.create(PurposeGuard);
        errdefer a.destroy(guard);
        var client_factory: dedicated.Factory = .{
            .selected = &current,
            .raw = grant.raw,
            .receipt_sink = self.owner.receipt_sink,
        };
        const factory = client_factory.factory();
        const lease = try factory.open(factory.context, a, io, control);
        guard.* = .{ .inner = lease, .purpose = self.purpose };
        return .{
            .host = .{
                .client = .{ .ptr = guard, .completeFn = PurposeGuard.complete, .streamFn = PurposeGuard.denyStream },
                .timeout_ms = lease.host.timeout_ms,
                .observation_sink = lease.host.observation_sink,
            },
            .context = guard,
            .close = PurposeGuard.close,
            .read_receipt = if (lease.read_receipt != null) PurposeGuard.readReceipt else null,
        };
    }
};

/// Verify the request's adapter-generated purpose before delegating to the
/// dedicated client, which is the only place a raw source can be invoked.
/// Neither the purpose guard nor the opened lease reads mutable LiveState.
const PurposeGuard = struct {
    inner: attempts.Attempt,
    purpose: summary.Purpose,
    entered: bool = false,

    fn denyStream(_: *anyopaque, _: Allocator, _: []const ai.ChatMessage, _: []const u8, _: ai.sse.Sink) !ai.ModelResponse {
        return error.SummaryCollectOnly;
    }

    fn complete(ctx: *anyopaque, a: Allocator, messages: []const ai.ChatMessage, tools: []const u8) !ai.ModelResponse {
        const self: *PurposeGuard = @ptrCast(@alignCast(ctx));
        if (self.entered) return error.SummaryClientAlreadyUsed;
        self.entered = true;
        if (messages.len != 2 or !eq(u8, messages[0].role, "system") or !eq(u8, messages[1].role, "user") or
            !eq(u8, tools, "[]") or messages[1].content.len > 1024 * 1024)
            return error.SummaryConsentPurposeMismatch;
        const parsed = std.json.parseFromSlice(std.json.Value, a, messages[1].content, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.SummaryConsentPurposeMismatch,
        };
        defer parsed.deinit();
        if (parsed.value != .object) return error.SummaryConsentPurposeMismatch;
        const schema = parsed.value.object.get("schema") orelse return error.SummaryConsentPurposeMismatch;
        const purpose = parsed.value.object.get("purpose") orelse return error.SummaryConsentPurposeMismatch;
        if (schema != .string or !eq(u8, schema.string, "pi-zig-summary-v1") or
            purpose != .string or !eq(u8, purpose.string, @tagName(self.purpose)))
            return error.SummaryConsentPurposeMismatch;
        return self.inner.host.client.complete(a, messages, tools);
    }

    fn readReceipt(ctx: ?*anyopaque) ?attempts.Receipt {
        const self: *const PurposeGuard = @ptrCast(@alignCast(ctx.?));
        return self.inner.receipt();
    }

    fn close(ctx: ?*anyopaque, a: Allocator) void {
        const self: *PurposeGuard = @ptrCast(@alignCast(ctx.?));
        self.inner.release(a);
        a.destroy(self);
    }
};

const Witness = struct {
    calls: usize = 0,
    receipts: usize = 0,
    raw_receipts: usize = 0,
    format: wire.Format,

    fn response(ctx: ?*anyopaque, a: Allocator, _: Io, request: dedicated.RawRequest) ![]u8 {
        const self: *Witness = @ptrCast(@alignCast(ctx.?));
        const t = std.testing;
        self.calls += 1;
        try t.expectEqual(self.format, request.format);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, request.body, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try t.expectEqualStrings("fictional-b", obj.get("model").?.string);
        try t.expectEqual(@as(i64, 5), obj.get(if (self.format == .chat) "max_completion_tokens" else "max_output_tokens").?.integer);
        const data = if (self.format == .chat)
            obj.get("messages").?.array.items[1].object.get("content").?.string
        else
            obj.get("input").?.array.items[0].object.get("content").?.string;
        const inner = try std.json.parseFromSlice(std.json.Value, a, data, .{});
        defer inner.deinit();
        try t.expectEqualStrings("branch", inner.value.object.get("purpose").?.string);
        try t.expectEqual(@as(usize, 0), request.options.provider_retry.max_retries);
        try t.expect(request.options.replay_admission == .deny);
        return a.dupe(u8, if (self.format == .chat)
            "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"fictional confirmed summary\"}}],\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":3}}}"
        else
            "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"fictional confirmed summary\"}]}],\"usage\":{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16,\"input_tokens_details\":{\"cached_tokens\":3}}}");
    }

    fn observe(ctx: ?*anyopaque, receipt: dedicated.Receipt) void {
        const self: *Witness = @ptrCast(@alignCast(ctx.?));
        self.receipts += 1;
        if (receipt.raw_invoked) self.raw_receipts += 1;
    }
};

test "offline summary confirmation binds owned selected identity purpose limits and revisions to a single affirmative opening" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    const models = @import("models.zig");
    const agent = @import("../agent/loop.zig");
    for ([_][]const u8{ "openai-completions", "openai-responses" }, [_]wire.Format{ .chat, .responses }) |api, format| {
        const catalogue = [_]models.Model{
            .{ .provider = "openai", .api = api, .id = "fictional-a", .name = "Fictional A", .contextWindow = 4096, .maxTokens = 32, .inputLimits = .{ .maxRequestBytes = 2048 } },
            .{ .provider = "openai", .api = api, .id = "fictional-b", .name = "Fictional B", .contextWindow = 2048, .maxTokens = 9, .inputLimits = .{ .maxRequestBytes = 1024 } },
        };
        var displayed: ?[]const u8 = "fictional-display-alias";
        var physical: []const u8 = "fictional-a";
        var owned = false;
        defer if (owned) a.free(displayed.?);
        var system: ?[]u8 = null;
        var context: ?[]u8 = null;
        var effective_input: ai.transport.InputLimits = .{};
        var effective_output: ?usize = null;
        var config: agent.AgentConfig = .{ .provider = "openai", .api = api, .model = physical, .tool_filter = .{ .no_tools = true } };
        var live: live_state.LiveState = .{
            .gpa = a,
            .io = io,
            .cwd = ".",
            .agent_dir = null,
            .available = &catalogue,
            .catalog = .{ .models = &catalogue },
            .agent_cfg = &config,
            .owned_system = &system,
            .owned_context = &context,
            .model_display = &displayed,
            .active_model = &physical,
            .model_display_owned = &owned,
            .active_output_limit = &effective_output,
            .requested_output_limit = 16,
            .active_input_limits = &effective_input,
            .requested_input_bytes = 1536,
        };
        live.applyMetadata(physical);
        var witness: Witness = .{ .format = format };
        var owner: Owner = .{ .live = &live, .receipt_sink = .{ .context = &witness, .observe = Witness.observe } };
        const grant: selected_binding.OfflineGrant = .{
            .route = format,
            .raw = .{ .context = &witness, .response = Witness.response },
            .limits = .{ .request_bytes = 1400, .output_tokens = 20, .timeout_ms = 5000 },
        };
        try t.expectError(error.SummaryProviderUnavailable, owner.prepare(a, .branch));
        try owner.replaceGrant(grant);
        {
            const declined = try owner.prepare(a, .branch);
            defer declined.deinit(a);
            const detail = declined.details();
            try t.expectEqualStrings("fictional-a", detail.physical_model_id);
            try t.expectEqualStrings(api, detail.api);
            try t.expectEqual(summary.Purpose.branch, detail.purpose);
            try t.expectEqual(@as(usize, 1400), detail.input_bytes);
            try t.expectEqual(@as(usize, 16), detail.output_tokens);
            try t.expectEqual(@as(?usize, 4096), detail.context_window);
            declined.decline();
            try t.expectError(error.SummaryConfirmationUsed, declined.affirm());
        }
        {
            const withdrawn = try owner.prepare(a, .branch);
            defer withdrawn.deinit(a);
            const confirmed = try withdrawn.affirm();
            withdrawn.decline();
            var control: summary.AttemptControl = .{};
            try t.expectError(error.SummaryConfirmationUsed, confirmed.open(a, io, &control));
        }
        {
            const cancelled = try owner.prepare(a, .branch);
            defer cancelled.deinit(a);
            const confirmed = try cancelled.affirm();
            var control: summary.AttemptControl = .{};
            try t.expectEqual(summary.AttemptControl.CancelResult.requested, control.requestCancel());
            try t.expectError(error.Aborted, confirmed.open(a, io, &control));
            control = .{};
            try t.expectError(error.SummaryConfirmationUsed, confirmed.open(a, io, &control));
        }
        {
            // Revocation/regrant of byte-identical metadata invalidates the
            // old affirmative capability even with identical selected model.
            const stale = try owner.prepare(a, .branch);
            defer stale.deinit(a);
            const confirmed = try stale.affirm();
            try owner.revoke();
            try owner.replaceGrant(grant);
            var control: summary.AttemptControl = .{};
            try t.expectError(error.StaleSummaryConfirmation, confirmed.open(a, io, &control));
            try t.expectError(error.SummaryConfirmationUsed, confirmed.open(a, io, &control));
        }
        {
            const unconfirmed = try owner.prepare(a, .branch);
            defer unconfirmed.deinit(a);
            try owner.replaceGrant(grant);
            try t.expectError(error.StaleSummaryConfirmation, unconfirmed.affirm());
        }
        {
            const stale = try owner.prepare(a, .compaction);
            defer stale.deinit(a);
            const confirmed = try stale.affirm();
            try live_state.applyModel(&live, "fictional-b");
            try t.expectEqualStrings("fictional-a", stale.details().physical_model_id);
            try t.expectEqualStrings("fictional-b", physical);
            var control: summary.AttemptControl = .{};
            // The actual model setter automatically advances the selected
            // metadata revision. No manual owner notification is needed.
            try t.expect(stale.details().model_revision != live.summary_selection_revision.?);
            try t.expectError(error.StaleSummaryConfirmation, confirmed.open(a, io, &control));
        }
        {
            // Exact A→B→A round trip through the actual setters: no manual
            // test notification, same physical id and effective bounds at
            // the end, but the old model revision must not be resurrected.
            try live_state.applyModel(&live, "fictional-a");
            const stale = try owner.prepare(a, .branch);
            defer stale.deinit(a);
            const detail = stale.details();
            const confirmed = try stale.affirm();
            try live_state.applyModel(&live, "fictional-b");
            try live_state.applyModel(&live, "fictional-a");
            try t.expectEqualStrings(detail.physical_model_id, physical);
            try t.expectEqual(detail.grant_generation, owner.grant_generation);
            try t.expectEqual(detail.selection_generation, owner.selection_generation);
            try t.expectEqual(detail.model_revision + 2, live.summary_selection_revision.?);
            const binding = owner.asBinding();
            var current = try binding.confirmationSnapshot(a);
            defer current.deinit(a);
            try t.expect(Confirmation.sameSelection(&stale.selected, &current));
            var control: summary.AttemptControl = .{};
            try t.expectError(error.StaleSummaryConfirmation, confirmed.open(a, io, &control));
            try live_state.applyModel(&live, "fictional-b");
        }
        {
            // Independent embedding policy changes retain the explicit
            // notification path, without changing ordinary metadata.
            const stale = try owner.prepare(a, .branch);
            defer stale.deinit(a);
            const detail = stale.details();
            const confirmed = try stale.affirm();
            try owner.selectionChanged();
            try t.expectEqual(detail.model_revision, live.summary_selection_revision.?);
            var control: summary.AttemptControl = .{};
            try t.expectError(error.StaleSummaryConfirmation, confirmed.open(a, io, &control));
        }
        {
            // Compare actual effective limits again even if a changed
            // setting has not yet passed through metadata application.
            const stale = try owner.prepare(a, .branch);
            defer stale.deinit(a);
            try t.expectEqual(@as(usize, 9), stale.details().output_tokens);
            const confirmed = try stale.affirm();
            live.requested_output_limit = 5;
            try t.expectEqual(stale.details().model_revision, live.summary_selection_revision.?);
            var control: summary.AttemptControl = .{};
            try t.expectError(error.StaleSummaryConfirmation, confirmed.open(a, io, &control));
            live.applyMetadata(physical);
        }
        try t.expectEqual(@as(usize, 0), witness.calls);
        try t.expectEqual(@as(usize, 0), witness.receipts);
        for ([_]summary.Purpose{ .compaction, .branch }, 0..) |requested_purpose, index| {
            const fresh = try owner.prepare(a, .branch);
            defer fresh.deinit(a);
            const detail = fresh.details();
            try t.expectEqualStrings("fictional-b", detail.physical_model_id);
            try t.expectEqual(@as(usize, 5), detail.output_tokens);
            try t.expectEqual(@as(usize, 1024), detail.input_bytes);
            try t.expectEqual(owner.grant_generation, detail.grant_generation);
            try t.expectEqual(owner.selection_generation, detail.selection_generation);
            try t.expectEqual(live.summary_selection_revision.?, detail.model_revision);
            const confirmed = try fresh.affirm();
            try t.expectError(error.SummaryConfirmationUsed, fresh.affirm());
            var control: summary.AttemptControl = .{};
            {
                const lease = try confirmed.open(a, io, &control);
                defer lease.release(a);
                // A second open on the same approval is rejected even
                // before the first client dispatches anything.
                var second_control: summary.AttemptControl = .{};
                try t.expectError(error.SummaryConfirmationUsed, confirmed.open(a, io, &second_control));
                var adapter: model.Adapter = .{ .allocator = a, .client = lease.host.client, .attempt = &control, .observation_sink = lease.host.observation_sink };
                const provider = adapter.provider();
                defer provider.finishAttempt();
                const request: summary.Request = .{ .purpose = requested_purpose, .rows = &.{.{ .role = "user", .text = "fictional confirmation data" }}, .custom_instructions = "" };
                var output: [128]u8 = undefined;
                const result = provider.generate(request, &output);
                if (index == 0) {
                    try t.expectError(error.SummaryConsentPurposeMismatch, result);
                    try t.expectEqual(@as(usize, 0), witness.calls);
                } else {
                    try t.expectEqualStrings("fictional confirmed summary", try result);
                    try t.expectEqual(@as(usize, 1), witness.calls);
                }
                provider.finishAttempt();
                const receipt = lease.receipt().?;
                try t.expectEqualStrings("fictional-b", receipt.physical_model_id);
                try t.expectEqual(index == 1, receipt.raw_invoked);
                if (index == 0)
                    try t.expect(receipt.observation.numeric == .unvalidated)
                else
                    try t.expectEqual(@as(u64, 16), receipt.observation.numeric.reported.normalized.?.totalTokens);
            }
            try t.expectEqual(index + 1, witness.receipts);
            try t.expectError(error.SummaryConfirmationUsed, confirmed.open(a, io, &control));
        }
        try t.expectEqual(@as(usize, 1), witness.raw_receipts);
        // Check ordinary fixture state was not modified by confirmation.
        try t.expectEqualStrings("fictional-b", physical);
        try t.expectEqualStrings("fictional-b", config.model.?);
        try t.expectEqual(@as(?usize, 5), effective_output);
        try t.expectEqual(@as(?usize, 1024), effective_input.maxRequestBytes);
        // The model revision independently fails closed after the last
        // representable value, while actual ordinary model selections and
        // all derived metadata continue to update. No raw call can recur.
        live.summary_selection_revision = std.math.maxInt(u64) - 1;
        try live_state.applyModel(&live, "fictional-a");
        try t.expectEqual(@as(?u64, std.math.maxInt(u64)), live.summary_selection_revision);
        {
            const last = try owner.prepare(a, .branch);
            defer last.deinit(a);
            const confirmed = try last.affirm();
            try live_state.applyModel(&live, "fictional-b");
            try t.expect(live.summary_selection_revision == null);
            try t.expectEqualStrings("fictional-b", physical);
            try t.expectEqual(@as(?usize, 5), effective_output);
            try t.expectEqual(@as(?usize, 1024), effective_input.maxRequestBytes);
            var control: summary.AttemptControl = .{};
            try t.expectError(error.StaleSummaryConfirmation, confirmed.open(a, io, &control));
            try t.expectError(error.SummaryConfirmationGenerationExhausted, owner.prepare(a, .branch));
            try live_state.applyModel(&live, "fictional-a");
            try t.expect(live.summary_selection_revision == null);
            try t.expectEqualStrings("fictional-a", physical);
            try t.expectEqual(@as(?usize, 1536), effective_input.maxRequestBytes);
        }
        // Checked grant generations also fail closed rather than wrap to an
        // earlier grant value and re-admit a stale confirmation.
        owner.grant_generation = std.math.maxInt(u64);
        try t.expectError(error.SummaryConfirmationGenerationExhausted, owner.replaceGrant(grant));
        try t.expectError(error.SummaryProviderUnavailable, owner.prepare(a, .branch));
        try t.expectEqual(@as(usize, 1), witness.calls);
    }
}

test "one-shot summary abandonment invalidates every copied capability without disrupting an opened joined lease" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    const models = @import("models.zig");
    const agent = @import("../agent/loop.zig");
    try t.expect(attempts.OneShot != attempts.Factory);
    for ([_][]const u8{ "openai-completions", "openai-responses" }, [_]wire.Format{ .chat, .responses }) |api, format| {
        const catalogue = [_]models.Model{
            .{ .provider = "openai", .api = api, .id = "fictional-b", .name = "Fictional B", .contextWindow = 2048, .maxTokens = 9, .inputLimits = .{ .maxRequestBytes = 1024 } },
        };
        var displayed: ?[]const u8 = "fictional-display-alias";
        var physical: []const u8 = "fictional-b";
        var owned = false;
        var system: ?[]u8 = null;
        var context: ?[]u8 = null;
        var effective_input: ai.transport.InputLimits = .{};
        var effective_output: ?usize = null;
        var config: agent.AgentConfig = .{ .provider = "openai", .api = api, .model = physical, .tool_filter = .{ .no_tools = true } };
        var live: live_state.LiveState = .{
            .gpa = a,
            .io = io,
            .cwd = ".",
            .agent_dir = null,
            .available = &catalogue,
            .catalog = .{ .models = &catalogue },
            .agent_cfg = &config,
            .owned_system = &system,
            .owned_context = &context,
            .model_display = &displayed,
            .active_model = &physical,
            .model_display_owned = &owned,
            .active_output_limit = &effective_output,
            .requested_output_limit = 5,
            .active_input_limits = &effective_input,
            .requested_input_bytes = 1536,
        };
        live.applyMetadata(physical);
        var witness: Witness = .{ .format = format };
        var owner: Owner = .{ .live = &live, .receipt_sink = .{ .context = &witness, .observe = Witness.observe } };
        const grant: selected_binding.OfflineGrant = .{
            .route = format,
            .raw = .{ .context = &witness, .response = Witness.response },
            .limits = .{ .request_bytes = 1400, .output_tokens = 20, .timeout_ms = 5000 },
        };
        try owner.replaceGrant(grant);
        {
            const confirmation = try owner.prepare(a, .branch);
            defer confirmation.deinit(a);
            const one_shot = try confirmation.affirm();
            try t.expect(@TypeOf(one_shot) == attempts.OneShot);
            const copy1 = one_shot;
            const copy2 = copy1;
            copy1.abandon();
            // Repeated abandon via any copy cannot revive admission or
            // create a lease, a raw call, a receipt or a cancel request.
            one_shot.abandon();
            copy2.abandon();
            var control: summary.AttemptControl = .{};
            try t.expectError(error.SummaryConfirmationUsed, one_shot.open(a, io, &control));
            try t.expectError(error.SummaryConfirmationUsed, copy1.open(a, io, &control));
            try t.expectError(error.SummaryConfirmationUsed, copy2.open(a, io, &control));
            try t.expectError(error.SummaryConfirmationUsed, confirmation.affirm());
            try t.expect(!control.cancelled());
            try t.expectEqual(@as(usize, 0), witness.calls);
            try t.expectEqual(@as(usize, 0), witness.receipts);
        }
        {
            const confirmation = try owner.prepare(a, .branch);
            defer confirmation.deinit(a);
            const one_shot = try confirmation.affirm();
            const copy = one_shot;
            try owner.revoke();
            try owner.replaceGrant(grant);
            var control: summary.AttemptControl = .{};
            try t.expectError(error.StaleSummaryConfirmation, one_shot.open(a, io, &control));
            copy.abandon(); // failure already consumed it
            try t.expectError(error.SummaryConfirmationUsed, copy.open(a, io, &control));
            try t.expectEqual(@as(usize, 0), witness.calls);
            try t.expectEqual(@as(usize, 0), witness.receipts);
        }
        {
            const confirmation = try owner.prepare(a, .branch);
            defer confirmation.deinit(a);
            const one_shot = try confirmation.affirm();
            const copy = one_shot;
            var control: summary.AttemptControl = .{};
            {
                const lease = try one_shot.open(a, io, &control);
                defer lease.release(a);
                // The submission owner may unconditionally abandon on
                // return, even when opening succeeded. It is harmless to
                // the independent, already authorized request lease.
                one_shot.abandon();
                copy.abandon();
                try t.expect(!control.cancelled());
                try t.expect(lease.receipt() == null);
                var other_control: summary.AttemptControl = .{};
                try t.expectError(error.SummaryConfirmationUsed, copy.open(a, io, &other_control));
                var adapter: model.Adapter = .{
                    .allocator = a,
                    .client = lease.host.client,
                    .attempt = &control,
                    .observation_sink = lease.host.observation_sink,
                    .manual_driver = .{ .io = io, .timeout_ms = lease.host.timeout_ms },
                };
                const provider = adapter.provider();
                defer provider.finishAttempt();
                var output: [128]u8 = undefined;
                const request: summary.Request = .{ .purpose = .branch, .rows = &.{.{ .role = "user", .text = "fictional scoped submission" }}, .custom_instructions = "" };
                try t.expectEqualStrings("fictional confirmed summary", try provider.generate(request, &output));
                provider.finishAttempt();
                const receipt = lease.receipt().?;
                try t.expect(receipt.raw_invoked);
                try t.expectEqual(@as(u64, 16), receipt.observation.numeric.reported.normalized.?.totalTokens);
                copy.abandon();
                one_shot.abandon();
                try t.expect(!control.cancelled());
                try t.expect(std.meta.eql(receipt.observation, lease.receipt().?.observation));
                try t.expectEqual(@as(usize, 1), witness.calls);
                try t.expectEqual(@as(usize, 0), witness.receipts);
            }
            try t.expectEqual(@as(usize, 1), witness.receipts);
            try t.expectEqual(@as(usize, 1), witness.raw_receipts);
            one_shot.abandon();
            try t.expectError(error.SummaryConfirmationUsed, copy.open(a, io, &control));
            try t.expectEqual(@as(usize, 1), witness.receipts);
        }
        // Only a wholly fresh explicit affirmative admission can proceed.
        // The old copied capabilities did not alter ordinary settings.
        try t.expectEqualStrings("fictional-b", physical);
        try t.expectEqual(@as(?usize, 5), effective_output);
        try t.expectEqual(@as(?usize, 1024), effective_input.maxRequestBytes);
    }
}
