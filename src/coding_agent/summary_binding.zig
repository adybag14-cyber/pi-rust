//! Isolated launcher/embedding bridge from already-selected physical
//! metadata to an explicitly granted offline dedicated summary factory.
//! Never installed by normal modes. No endpoint, key, credential, model
//! selection, price calculation or transport is accessed here.
const std = @import("std");
const ai = @import("../ai/root.zig");
const summary = @import("../agent/summary_provider.zig");
const model = @import("../agent/summary_model.zig");
const attempts = @import("../agent/summary_attempt.zig");
const dedicated = @import("../agent/summary_dedicated.zig");
const wire = @import("../agent/summary_decode.zig");
const live_state = @import("live_state.zig");
const models = @import("models.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const eq = std.mem.eql;

/// Caller-attested canonical collected routing plus an explicitly supplied
/// fictional raw source and finite summary-specific limits. The caller
/// must establish route identity separately, not infer it from a provider
/// label or grant this on behalf of an external service. This is an offline
/// capability only; it does not authorize live dispatch.
pub const OfflineGrant = struct {
    route: wire.Format,
    raw: dedicated.OfflineRawSource,
    limits: dedicated.Limits,
};

pub const Binding = struct {
    live: *const live_state.LiveState,
    grant: ?OfflineGrant = null,
    receipt_sink: ?dedicated.ReceiptSink = null,

    /// Offering capability is inert. No model snapshot or client is created
    /// until the host's separate explicit request opens an attempt.
    pub fn capability(self: *Binding) ?attempts.Factory {
        if (self.grant == null) return null;
        return .{ .context = self, .open = open };
    }

    fn open(ctx: ?*anyopaque, a: Allocator, io: Io, control: *summary.AttemptControl) !attempts.Attempt {
        const self: *Binding = @ptrCast(@alignCast(ctx.?));
        const grant = self.grant orelse return error.SummaryProviderUnavailable;
        if (control.cancelled()) return error.Aborted;
        if (control.state.load(.acquire) != .active) return error.SummaryAttemptAlreadyUsed;
        // Opening runs on the mutable LiveState owner. The owned snapshot
        // is cloned by the dedicated factory before the borrowed live
        // metadata can change. No request worker ever reads LiveState.
        var snapshot = try self.currentSnapshot(a, grant);
        defer snapshot.deinit(a);
        var client_factory: dedicated.Factory = .{ .selected = &snapshot, .raw = grant.raw, .receipt_sink = self.receipt_sink };
        const factory = client_factory.factory();
        return factory.open(factory.context, a, io, control);
    }

    /// Inert owned metadata for an explicit confirmation offer. No attempt,
    /// raw invocation or provider selection. The caller disposes the copy.
    pub fn confirmationSnapshot(self: *const Binding, a: Allocator) !dedicated.Snapshot {
        return self.currentSnapshot(a, self.grant orelse return error.SummaryProviderUnavailable);
    }

    fn currentSnapshot(self: *const Binding, a: Allocator, grant: OfflineGrant) !dedicated.Snapshot {
        const state = self.live;
        if (state.custom) return error.UnsupportedSummaryModel;
        const provider = state.agent_cfg.provider orelse return error.UnsupportedSummaryModel;
        const api = state.agent_cfg.api orelse return error.UnsupportedSummaryModel;
        if (!eq(u8, provider, "openai") or !eq(u8, api, if (grant.route == .chat) "openai-completions" else "openai-responses"))
            return error.UnsupportedSummaryModel;
        const physical = (state.active_model orelse return error.UnsupportedSummaryModel).*;
        // Do not trust a displayed alias or stale agent metadata. The typed
        // client's physical model pointer and actual configured identity
        // must agree. Only find that exact, already-selected catalog row.
        if (!eq(u8, physical, state.agent_cfg.model orelse return error.SummarySelectionChanged))
            return error.SummarySelectionChanged;
        var selected: ?*const models.Model = null;
        for (state.available) |*candidate| {
            if (!eq(u8, candidate.id, physical)) continue;
            if (selected != null or !eq(u8, candidate.provider, provider) or
                !eq(u8, candidate.api orelse return error.UnsupportedSummaryModel, api))
                return error.SummarySelectionChanged;
            selected = candidate;
        }
        const metadata = selected orelse return error.UnsupportedSummaryModel;
        // Refuse absent/stale canonical model bounds instead of borrowing
        // another model's metadata, compatibility defaults, or prices.
        const model_output = metadata.maxTokens orelse return error.InvalidSummaryLimits;
        const model_window = metadata.contextWindow orelse return error.InvalidSummaryLimits;
        if ((state.agent_cfg.compaction.model_window orelse return error.SummarySelectionChanged) != model_window)
            return error.SummarySelectionChanged;
        const current_input = (state.active_input_limits orelse return error.InvalidSummaryLimits).*;
        const current_output = (state.active_output_limit orelse return error.InvalidSummaryLimits).*;
        // Validate the actual source limits before taking any minimum: a
        // more restrictive requested cap must not hide invalid metadata.
        for ([_]?usize{ model_output, model_window, current_output, state.requested_output_limit, state.requested_input_bytes, state.agent_cfg.compaction.context_window, state.requested_context_window }) |optional| {
            if (optional) |value| if (value == 0 or value > 1_000_000_000) return error.InvalidSummaryLimits;
        }
        try current_input.validate();
        var input = metadata.inputLimits orelse ai.transport.InputLimits{};
        try input.validate();
        input = input.cap(current_input.maxRequestBytes).cap(state.requested_input_bytes);
        const output = @min(model_output, @min(current_output orelse model_output, state.requested_output_limit orelse model_output));
        const window = @min(model_window, @min(state.agent_cfg.compaction.context_window orelse model_window, state.requested_context_window orelse model_window));
        return dedicated.Snapshot.init(a, .{
            .provider = provider,
            .api = api,
            .physical_model_id = physical,
            .canonical_collected = true, // attested route above, not inferred by provider name
            .input_limits = input,
            .model_output_limit = output,
            .context_window = window,
        }, grant.limits);
    }
};

const FictionalSource = struct {
    expected_model: []const u8,
    expected_output: usize,
    expected_input_cap: usize,
    format: wire.Format,
    calls: usize = 0,
    observed: usize = 0,

    fn response(ctx: ?*anyopaque, a: Allocator, _: Io, request: dedicated.RawRequest) ![]u8 {
        const self: *FictionalSource = @ptrCast(@alignCast(ctx.?));
        const t = std.testing;
        self.calls += 1;
        try t.expectEqual(self.format, request.format);
        try t.expectEqual(@as(usize, 0), request.options.provider_retry.max_retries);
        try t.expect(request.options.replay_admission == .deny);
        try t.expect(request.body.len <= self.expected_input_cap);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, request.body, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try t.expectEqualStrings(self.expected_model, obj.get("model").?.string);
        try t.expectEqual(@as(i64, @intCast(self.expected_output)), obj.get(if (request.format == .chat) "max_completion_tokens" else "max_output_tokens").?.integer);
        return a.dupe(u8, if (request.format == .chat)
            "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"fictional selected summary\"}}],\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":3}}}"
        else
            "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"fictional selected summary\"}]}],\"usage\":{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16,\"input_tokens_details\":{\"cached_tokens\":3}}}");
    }

    fn observe(ctx: ?*anyopaque, receipt: dedicated.Receipt) void {
        const self: *FictionalSource = @ptrCast(@alignCast(ctx.?));
        std.debug.assert(eq(u8, receipt.physical_model_id, self.expected_model));
        std.debug.assert(receipt.format == self.format and receipt.raw_invoked);
        self.observed += 1;
    }
};

test "offline selected-model bridge snapshots physical identity and effective limits at each explicit opening" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    const agent = @import("../agent/loop.zig");
    const request: summary.Request = .{ .purpose = .compaction, .rows = &.{.{ .role = "user", .text = "fictional selected-model fixture" }}, .custom_instructions = "" };
    for ([_][]const u8{ "openai-completions", "openai-responses" }, [_]wire.Format{ .chat, .responses }) |api, format| {
        var catalogue = [_]models.Model{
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
        var config: agent.AgentConfig = .{
            .provider = "openai",
            .api = api,
            .model = physical,
            .compaction = .{ .context_window = 3072 },
            .tool_filter = .{ .no_tools = true },
        };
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
            .requested_context_window = 3072,
        };
        live.applyMetadata(physical);
        var fake: FictionalSource = .{ .format = format, .expected_model = "fictional-a", .expected_output = 16, .expected_input_cap = 1400 };
        var binding: Binding = .{ .live = &live };
        try t.expect(binding.capability() == null);
        try t.expectEqual(@as(usize, 0), fake.calls);
        const grant: OfflineGrant = .{
            .route = format,
            .raw = .{ .context = &fake, .response = FictionalSource.response },
            .limits = .{ .request_bytes = 1400, .output_tokens = 20, .timeout_ms = 5000 },
        };
        binding.grant = grant;
        binding.receipt_sink = .{ .context = &fake, .observe = FictionalSource.observe };
        const factory = binding.capability().?;
        try t.expectEqual(@as(usize, 0), fake.calls);
        {
            var captured = try binding.currentSnapshot(a, grant);
            defer captured.deinit(a);
            try t.expectEqualStrings("fictional-a", captured.physical_model_id);
            try t.expectEqual(@as(?usize, 1400), captured.input_limits.maxRequestBytes);
            try t.expectEqual(@as(usize, 16), captured.output_tokens);
            try t.expectEqual(@as(?usize, 3072), captured.context_window);
            try t.expectEqualStrings("fictional-display-alias", displayed.?);
        }
        for (0..2) |index| {
            var control: summary.AttemptControl = .{};
            {
                const lease = try factory.open(factory.context, a, io, &control);
                defer lease.release(a);
                // First attempt owns A, despite the actual owner changing
                // the selected physical model after this open. The same
                // factory's next explicit open must capture B, not A.
                if (index == 0) try live_state.applyModel(&live, "fictional-b");
                const ordinary_input = effective_input;
                const ordinary_output = effective_output;
                const ordinary_model = config.model;
                const ordinary_policy = config.compaction;
                const ordinary_price = config.price_book;
                var adapter: model.Adapter = .{ .allocator = a, .client = lease.host.client, .attempt = &control, .observation_sink = lease.host.observation_sink };
                const provider = adapter.provider();
                defer provider.finishAttempt();
                var output: [128]u8 = undefined;
                try t.expectEqualStrings("fictional selected summary", try provider.generate(request, &output));
                provider.finishAttempt();
                const receipt = lease.receipt().?;
                try t.expectEqualStrings(fake.expected_model, receipt.physical_model_id);
                try t.expect(receipt.raw_invoked and receipt.observation.numeric.reported.normalized.?.cost == null);
                try t.expect(std.meta.eql(ordinary_input, effective_input));
                try t.expectEqual(ordinary_output, effective_output);
                try t.expectEqualStrings(ordinary_model.?, config.model.?);
                try t.expect(std.meta.eql(ordinary_policy, config.compaction));
                try t.expect(std.meta.eql(ordinary_price, config.price_book));
                try t.expectEqualStrings("fictional-b", physical);
                try t.expectEqual(index + 1, fake.calls);
                try t.expectEqual(index, fake.observed);
            }
            try t.expectEqual(index + 1, fake.observed);
            fake.expected_model = "fictional-b";
            fake.expected_output = 9;
            fake.expected_input_cap = 1024;
        }
        {
            var captured = try binding.currentSnapshot(a, grant);
            defer captured.deinit(a);
            try t.expectEqualStrings("fictional-b", captured.physical_model_id);
            try t.expectEqual(@as(?usize, 1024), captured.input_limits.maxRequestBytes);
            try t.expectEqual(@as(usize, 9), captured.output_tokens);
            try t.expectEqual(@as(?usize, 2048), captured.context_window);
        }
        // A copied capability still consults current explicit admission;
        // revocation or selection/metadata mismatch never opens raw source.
        binding.grant = null;
        var control: summary.AttemptControl = .{};
        try t.expect(binding.capability() == null);
        try t.expectError(error.SummaryProviderUnavailable, factory.open(factory.context, a, io, &control));
        binding.grant = grant;
        live.custom = true;
        try t.expectError(error.UnsupportedSummaryModel, factory.open(factory.context, a, io, &control));
        live.custom = false;
        config.api = "fictional-other-api";
        try t.expectError(error.UnsupportedSummaryModel, factory.open(factory.context, a, io, &control));
        config.api = api;
        config.model = "fictional-stale-model";
        try t.expectError(error.SummarySelectionChanged, factory.open(factory.context, a, io, &control));
        config.model = physical;
        catalogue[1].maxTokens = null;
        try t.expectError(error.InvalidSummaryLimits, factory.open(factory.context, a, io, &control));
        catalogue[1].maxTokens = 9;
        effective_input.maxRequestBytes = 0;
        try t.expectError(error.InvalidRequestLimit, factory.open(factory.context, a, io, &control));
        effective_input.maxRequestBytes = 1024;
        live.active_model = null;
        try t.expectError(error.UnsupportedSummaryModel, factory.open(factory.context, a, io, &control));
        live.active_model = &physical;
        physical = "fictional-unlisted";
        config.model = physical;
        try t.expectError(error.UnsupportedSummaryModel, factory.open(factory.context, a, io, &control));
        physical = "fictional-b";
        config.model = physical;
        try t.expectEqual(@as(usize, 2), fake.calls);
        try t.expectEqual(@as(usize, 2), fake.observed);
    }
}
