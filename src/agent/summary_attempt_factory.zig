//! Fictional-only factory fixture. Each successful open allocates its own
//! strict decoder, request client and receipt capture. The operation owner
//! supplies a fresh cancellation control and releases only after the
//! request joins and guarded finalization. Never installed by default.
const std = @import("std");
const ai = @import("../ai/root.zig");
const summary = @import("summary_provider.zig");
const model = @import("summary_model.zig");
const attempt = @import("summary_attempt.zig");
const wire = @import("summary_decode.zig");
const receipts = @import("summary_receipt.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Plan = struct {
    format: wire.Format,
    raw: []const u8,
    waiting: bool = false,
    fail_open: bool = false,
};

pub const Released = struct {
    index: usize,
    calls: usize,
    exits: usize,
    decoded: bool,
    cancel_seen: bool,
    control_cancelled: bool,
    receipt: ?receipts.Receipt,
};

/// A caller-owned, reusable fixture factory, not a reusable request client.
/// Sequential open/close and the output record list are owned by the
/// fixture driver; only per-attempt ModelClient work runs in a worker.
pub const FixtureFactory = struct {
    plans: []const Plan,
    releases: []?Released,
    attempted: usize = 0,
    opened: usize = 0,
    closed: usize = 0,
    active: bool = false,

    pub fn factory(self: *FixtureFactory) attempt.Factory {
        return .{ .context = self, .open = open };
    }

    fn open(ctx: ?*anyopaque, a: Allocator, io: Io, control: *summary.AttemptControl) !attempt.Attempt {
        const self: *FixtureFactory = @ptrCast(@alignCast(ctx.?));
        if (self.active or self.attempted >= self.plans.len or self.releases.len != self.plans.len)
            return error.FictionalFactoryUnavailable;
        if (control.state.load(.acquire) != .active)
            return error.FictionalReusedControl;
        const index = self.attempted;
        self.attempted += 1;
        const plan = self.plans[index];
        if (plan.fail_open) return error.FictionalOpenFailure;

        const state = try a.create(State);
        state.* = .{ .owner = self, .index = index, .io = io, .plan = plan, .control = control, .capture = undefined };
        // Initialize the borrowed decoder pointer only at the stable owned
        // address. Neither the capture nor the decoder moves after opening.
        state.capture = .{ .decoder = &state.decoder };
        self.active = true;
        self.opened += 1;
        return .{
            .host = .{ .client = .{ .ptr = state, .completeFn = State.complete }, .timeout_ms = 5000, .observation_sink = state.capture.sink() },
            .context = state,
            .close = State.close,
        };
    }

    // The offline test owner uses this cancellation bridge after the worker
    // actually enters its fake wait. A real host would use its own control.
    pub fn cancellation(lease: attempt.Attempt) model.Cancellation {
        return .{ .context = lease.context, .check = State.cancelWaiting };
    }

    /// The typed RPC fixture borrows its still-owned lease solely to check
    /// that decoding has finished and the fictional client is really
    /// blocked. This observes the wait event without requesting cancellation
    /// or reading the worker-owned decoder/receipt.
    pub fn waiting(lease: attempt.Attempt) bool {
        const state: *const State = @ptrCast(@alignCast(lease.context.?));
        return @atomicLoad(Io.Event, &state.blocked, .acquire) == .waiting;
    }
};

const State = struct {
    owner: *FixtureFactory,
    index: usize,
    io: Io,
    plan: Plan,
    control: *summary.AttemptControl,
    decoder: wire.Decoder = .{},
    capture: receipts.Capture,
    calls: std.atomic.Value(usize) = .init(0),
    exits: std.atomic.Value(usize) = .init(0),
    blocked: Io.Event = .unset,
    cancel_seen: std.atomic.Value(bool) = .init(false),

    fn complete(ctx: *anyopaque, a: Allocator, messages: []const ai.ChatMessage, tools: []const u8) !ai.ModelResponse {
        const self: *State = @ptrCast(@alignCast(ctx));
        const t = std.testing;
        const prior = self.calls.fetchAdd(1, .release);
        defer _ = self.exits.fetchAdd(1, .release);
        // A reused attempt or decoder fails; no implicit retry or replay.
        try t.expectEqual(@as(usize, 0), prior);
        try t.expect(!self.decoder.used);
        try t.expectEqual(@as(usize, 2), messages.len);
        try t.expectEqualStrings("system", messages[0].role);
        try t.expectEqualStrings("user", messages[1].role);
        try t.expectEqualStrings("[]", tools);
        const result = self.decoder.decode(a, self.plan.format, self.plan.raw);
        if (!self.plan.waiting) return result;
        self.blocked.wait(self.io) catch |err| {
            if (err == error.Canceled) {
                self.cancel_seen.store(true, .release);
                // Return the already decoded body/result (even refusal).
                // It races owner cancellation and must retain its receipt.
                return result;
            }
            if (result) |response| {
                var released = response;
                released.deinit(a);
            } else |_| {}
            return err;
        };
        if (result) |response| {
            var released = response;
            released.deinit(a);
        } else |_| {}
        return error.UnexpectedFictionalWake;
    }

    fn cancelWaiting(ctx: ?*anyopaque) bool {
        const self: *State = @ptrCast(@alignCast(ctx.?));
        if (@atomicLoad(Io.Event, &self.blocked, .acquire) != .waiting) return false;
        _ = self.control.requestCancel();
        return true;
    }

    fn close(ctx: ?*anyopaque, a: Allocator) void {
        const self: *State = @ptrCast(@alignCast(ctx.?));
        const owner = self.owner;
        std.debug.assert(owner.active and owner.releases[self.index] == null);
        const calls = self.calls.load(.acquire);
        const exits = self.exits.load(.acquire);
        std.debug.assert(calls == exits);
        // The worker must be joined and finishAttempt published before
        // release. Replace no prior observation and retain no text.
        std.debug.assert(self.capture.receipt != null);
        owner.releases[self.index] = .{
            .index = self.index,
            .calls = calls,
            .exits = exits,
            .decoded = self.decoder.used,
            .cancel_seen = self.cancel_seen.load(.acquire),
            .control_cancelled = self.control.cancelled(),
            .receipt = self.capture.receipt,
        };
        owner.closed += 1;
        owner.active = false;
        a.destroy(self);
    }
};

const chat_known = "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"fictional first summary\"}}],\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":3}}}";
const responses_refusal_zero = "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"fictional withheld text\"},{\"type\":\"refusal\",\"refusal\":\"fictional refusal\"}]}],\"usage\":{\"input_tokens\":0,\"output_tokens\":0,\"total_tokens\":0,\"input_tokens_details\":{\"cached_tokens\":0}}}";
const chat_partial = "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"fictional canceled result\"}}],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":2}}";
const responses_known = "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"fictional fresh summary\"}]}],\"usage\":{\"input_tokens\":20,\"output_tokens\":5,\"total_tokens\":25,\"input_tokens_details\":{\"cached_tokens\":2}}}";
const chat_malformed = "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"fictional withheld text\",\"refusal\":\"fictional refusal\"}}],\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":\"bad\"}}}";
const responses_missing = "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"fictional summary with unknown usage\"}]}]}";

fn expectTotal(record: Released, input: u64, output: u64, cache: u64, total: u64) !void {
    const t = std.testing;
    const raw = record.receipt.?.numeric.reported;
    try t.expectEqual(input, raw.input_total);
    try t.expectEqual(output, raw.output_total);
    try t.expectEqual(@as(?u64, cache), raw.cached_tokens);
    try t.expectEqual(@as(?u64, total), raw.total_tokens);
    try t.expectEqual(total, raw.normalized.?.totalTokens);
    try t.expectEqual(cache, raw.normalized.?.cacheRead);
    try t.expect(raw.normalized.?.cost == null);
}

test "offline summary factory creates fresh clients decoders controls and receipts across consecutive outcomes" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    const session = @import("session.zig");
    const compaction = @import("compaction.zig");
    const plans = [_]Plan{
        .{ .format = .chat, .raw = chat_known },
        .{ .format = .responses, .raw = responses_refusal_zero },
        .{ .format = .chat, .raw = chat_partial, .waiting = true },
        .{ .format = .responses, .raw = responses_known },
        .{ .format = .chat, .raw = chat_malformed },
        .{ .format = .responses, .raw = responses_known }, // pre-cancel after acquisition
        .{ .format = .chat, .raw = chat_known, .fail_open = true },
        .{ .format = .responses, .raw = responses_missing },
    };
    var releases = [_]?Released{null} ** plans.len;
    var fixture: FixtureFactory = .{ .plans = &plans, .releases = &releases };
    const factory = fixture.factory();
    // Offering capability is not an attempt, and old callbacks are never
    // silently reused when an explicit factory fails.
    try t.expectEqual(@as(usize, 0), fixture.attempted);
    try t.expectEqual(@as(usize, 0), fixture.opened);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var store = try session.Store.open(a, io, dir, dir, .{});
    defer store.deinit();
    const first = try store.session.appendMessage(null, "user", "fictional older question", null, null);
    const answer = try store.session.append(.{ .id = "", .parent_id = first, .role = "assistant", .content = "fictional older answer", .usage = .{ .input = 5, .output = 2 } });
    const recent = try store.session.appendMessage(answer, "user", "fictional recent question", null, null);
    _ = try store.session.append(.{ .id = "", .parent_id = recent, .role = "assistant", .content = "fictional recent answer", .usage = .{ .input = 3, .output = 1 } });
    try store.save(io);
    const path = try a.dupe(u8, store.path.?);
    defer a.free(path);

    const compact_opts: compaction.CompactOptions = .{ .keep_recent = 2, .max_summary_bytes = 256 };
    for (plans, 0..) |plan, index| {
        if (index == 1 or index == 4) {
            const next = try store.session.appendMessage(store.session.lastEntryId(), "user", "fictional additional question", null, null);
            _ = try store.session.append(.{ .id = "", .parent_id = next, .role = "assistant", .content = "fictional additional answer", .usage = .{ .input = 1, .output = 1 } });
            // The new turn is still retained; the older summary and its
            // two replay rows are not consent to send their original text.
            try t.expect((try compaction.generatedPlanMetadata(&store.session, compact_opts)) == null);
            const tail = try store.session.appendMessage(store.session.lastEntryId(), "user", "fictional retained question", null, null);
            _ = try store.session.append(.{ .id = "", .parent_id = tail, .role = "assistant", .content = "fictional retained answer", .usage = .{ .input = 2, .output = 1 } });
            try store.save(io);
            const scope = (try compaction.generatedPlanMetadata(&store.session, compact_opts)) orelse return error.TestExpectedGeneratedScope;
            try t.expectEqual(@as(usize, 1), scope.user_rows);
            try t.expectEqual(@as(usize, 1), scope.assistant_rows);
            try t.expectEqual(@as(usize, 3), scope.excluded_rows);
            try t.expectEqual(@as(usize, 2), scope.retained_rows);
        }
        const original = try store.session.toJsonl(a);
        defer a.free(original);
        const disk = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
        defer a.free(disk);
        const totals = store.session.usageTotals();
        const prior_closed = fixture.closed;
        var control: summary.AttemptControl = .{};
        if (plan.fail_open) {
            try t.expectError(error.FictionalOpenFailure, factory.open(factory.context, a, io, &control));
            try t.expectEqual(prior_closed, fixture.closed);
            try t.expect(!fixture.active and releases[index] == null);
        } else {
            {
                const lease = try factory.open(factory.context, a, io, &control);
                defer lease.release(a);
                var adapter: model.Adapter = .{
                    .allocator = a,
                    .client = lease.host.client,
                    .attempt = &control,
                    .observation_sink = lease.host.observation_sink,
                    .manual_driver = if (plan.waiting) .{ .io = io, .timeout_ms = lease.host.timeout_ms } else null,
                    .cancellation = if (plan.waiting) FixtureFactory.cancellation(lease) else null,
                };
                if (index == 5) try t.expectEqual(summary.AttemptControl.CancelResult.requested, control.requestCancel());
                const provider = adapter.provider();
                const outcome = compaction.compactGeneratedStored(&store, io, compact_opts, 22, provider);
                switch (index) {
                    0, 3, 7 => try t.expect((try outcome) != null),
                    1, 4 => try t.expectError(error.SummaryProviderRefused, outcome),
                    2, 5 => try t.expectError(error.Aborted, outcome),
                    else => unreachable,
                }
                provider.finishAttempt(); // the transaction already finished; no repeated publication
                try t.expectEqual(prior_closed, fixture.closed);
            }
            try t.expectEqual(prior_closed + 1, fixture.closed);
            try t.expect(!fixture.active);
            const record = releases[index].?;
            try t.expectEqual(index, record.index);
            try t.expectEqual(@as(usize, if (index == 5) 0 else 1), record.calls);
            try t.expectEqual(record.calls, record.exits);
            try t.expectEqual(index != 5, record.decoded);
            try t.expectEqual(index == 2, record.cancel_seen);
            try t.expectEqual(index == 2 or index == 5, record.control_cancelled);
            try t.expectEqual(@as(receipts.ClientState, switch (index) {
                1, 4 => .invoked_response_unknown,
                5 => .not_invoked,
                else => .response_observed,
            }), record.receipt.?.client);
            switch (index) {
                0 => try expectTotal(record, 12, 4, 3, 16),
                1 => try expectTotal(record, 0, 0, 0, 0),
                2 => {
                    const numeric = record.receipt.?.numeric.reported;
                    try t.expectEqual(@as(u64, 7), numeric.input_total);
                    try t.expectEqual(@as(u64, 2), numeric.output_total);
                    try t.expect(numeric.normalized == null and numeric.cached_tokens == null and numeric.total_tokens == null);
                },
                3 => try expectTotal(record, 20, 5, 2, 25),
                4 => try t.expect(record.receipt.?.numeric == .malformed),
                5 => try t.expect(record.receipt.?.numeric == .unvalidated),
                7 => try t.expect(record.receipt.?.numeric == .missing),
                else => unreachable,
            }
            // The caller must never bind a finished control to a fresh
            // lease. This failed acquisition consumes no next plan.
            if (index == 0) {
                const before = fixture.attempted;
                try t.expectError(error.FictionalReusedControl, factory.open(factory.context, a, io, &control));
                try t.expectEqual(before, fixture.attempted);
            }
        }
        try t.expect(std.meta.eql(totals, store.session.usageTotals()));
        var reopened = try session.Session.load(a, io, path);
        defer reopened.deinit();
        try t.expect(std.meta.eql(totals, reopened.usageTotals()));
        if (index != 0 and index != 3 and index != 7) {
            const same = try store.session.toJsonl(a);
            defer a.free(same);
            try t.expectEqualStrings(original, same);
            const persisted = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
            defer a.free(persisted);
            try t.expectEqualStrings(disk, persisted);
        } else {
            const rows = try reopened.branchEntries(a);
            defer a.free(rows);
            try t.expectEqual(.summary, rows[0].kind);
            const allowed = switch (index) {
                0 => "fictional first summary",
                3 => "fictional fresh summary",
                7 => "fictional summary with unknown usage",
                else => unreachable,
            };
            try t.expect(std.mem.endsWith(u8, rows[0].content, allowed));
            try t.expect(rows[0].usage == null);
        }
    }
    try t.expectEqual(plans.len, fixture.attempted);
    try t.expectEqual(plans.len - 1, fixture.opened);
    try t.expectEqual(fixture.opened, fixture.closed);
    // Earlier observations stay distinct and immutable even after release
    // and subsequent allocations that might reuse the same memory address.
    try expectTotal(releases[0].?, 12, 4, 3, 16);
    try expectTotal(releases[1].?, 0, 0, 0, 0);
    try expectTotal(releases[3].?, 20, 5, 2, 25);
    try t.expect(releases[4].?.receipt.?.numeric == .malformed);
    try t.expect(releases[5].?.receipt.?.numeric == .unvalidated);
    try t.expect(releases[6] == null);
    try t.expect(releases[7].?.receipt.?.numeric == .missing);
}
