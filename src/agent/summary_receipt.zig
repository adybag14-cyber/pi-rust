//! Offline strict-summary receipt seam. A caller owns a fresh decoder and
//! an attempt capture, and keeps both alive until the guarded operation
//! finishes after its request worker has joined. No runtime binding, price
//! calculation, session mutation, remote call, or durable billing ledger.
const std = @import("std");
const ai = @import("../ai/root.zig");
const summary = @import("summary_provider.zig");
const model = @import("summary_model.zig");
const wire = @import("summary_decode.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const ClientState = enum { not_invoked, invoked_response_unknown, response_observed };

/// A single attempt's observation only. The raw, strictly validated
/// numeric record is authoritative when present, even if the generic
/// completion returned an error. Do not sum or export a second copy from
/// ModelResponse.usage, and do not claim a saved summary or a known bill.
pub const Receipt = struct {
    client: ClientState,
    numeric: wire.NumericObservation,
};

/// A fresh capture for exactly one guarded operation. The completion
/// callback is synchronous on the owner AFTER the worker joins and the
/// transaction returns. Never read the decoder on a polling thread.
pub const Capture = struct {
    decoder: *const wire.Decoder,
    receipt: ?Receipt = null,

    pub fn sink(self: *Capture) model.ObservationSink {
        return .{ .context = self, .observe = receive };
    }

    fn receive(ctx: ?*anyopaque, observation: model.Observation) void {
        const self: *Capture = @ptrCast(@alignCast(ctx.?));
        if (self.receipt != null) return; // one immutable receipt, never an accumulator
        const client: ClientState = switch (observation) {
            .not_invoked => .not_invoked,
            .client_invoked_response_unknown => .invoked_response_unknown,
            .response_observed => .response_observed,
        };
        self.receipt = .{
            .client = client,
            .numeric = if (client == .not_invoked) .unvalidated else self.decoder.numeric,
        };
    }
};

const Fixture = struct {
    io: Io,
    format: wire.Format,
    raw: []const u8,
    decoder: wire.Decoder = .{},
    calls: std.atomic.Value(usize) = .init(0),
    exits: std.atomic.Value(usize) = .init(0),
    blocked: Io.Event = .unset,
    wait_after_decode: bool = false,
    cancel_seen: std.atomic.Value(bool) = .init(false),

    fn client(self: *Fixture) ai.ModelClient {
        return .{ .ptr = self, .completeFn = complete };
    }

    fn complete(ctx: *anyopaque, a: Allocator, messages: []const ai.ChatMessage, tools: []const u8) !ai.ModelResponse {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        const t = std.testing;
        _ = self.calls.fetchAdd(1, .release);
        defer _ = self.exits.fetchAdd(1, .release);
        try t.expectEqual(@as(usize, 2), messages.len);
        try t.expectEqualStrings("system", messages[0].role);
        try t.expectEqualStrings("user", messages[1].role);
        try t.expectEqualStrings("[]", tools);
        const result = self.decoder.decode(a, self.format, self.raw);
        if (!self.wait_after_decode) return result;
        // The response or refusal was already decoded. Exercise a real
        // waiting worker and a cancel racing delivery back to the owner.
        self.blocked.wait(self.io) catch |err| {
            if (err == error.Canceled) {
                self.cancel_seen.store(true, .release);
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

    fn waiting(self: *const Fixture) bool {
        return @atomicLoad(Io.Event, &self.blocked, .acquire) == .waiting;
    }
};

const Witness = struct {
    capture: *Capture,
    fixture: *Fixture,
    calls: usize = 0,
    joined: bool = false,

    fn sink(self: *Witness) model.ObservationSink {
        return .{ .context = self, .observe = observe };
    }

    fn observe(ctx: ?*anyopaque, observation: model.Observation) void {
        const self: *Witness = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        self.joined = self.fixture.calls.load(.acquire) == self.fixture.exits.load(.acquire);
        const target = self.capture.sink();
        target.observe(target.context, observation);
    }
};

const UsageCase = enum { known, zero, missing, malformed, partial };

fn body(a: Allocator, format: wire.Format, usage: UsageCase, refusal: bool) ![]u8 {
    const prefix = switch (format) {
        .chat => if (refusal)
            "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"fictional withheld text\",\"refusal\":\"fictional refusal\"}}]"
        else
            "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"fictional safe summary\"}}]",
        .responses => if (refusal)
            "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"fictional withheld text\"},{\"type\":\"refusal\",\"refusal\":\"fictional refusal\"}]}]"
        else
            "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"fictional safe summary\"}]}]",
    };
    const suffix = switch (format) {
        .chat => switch (usage) {
            .known => ",\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":3}}}",
            .zero => ",\"usage\":{\"prompt_tokens\":0,\"completion_tokens\":0,\"total_tokens\":0,\"prompt_tokens_details\":{\"cached_tokens\":0}}}",
            .missing => "}",
            .malformed => ",\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":\"bad\"}}}",
            .partial => ",\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":4}}",
        },
        .responses => switch (usage) {
            .known => ",\"usage\":{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16,\"input_tokens_details\":{\"cached_tokens\":3}}}",
            .zero => ",\"usage\":{\"input_tokens\":0,\"output_tokens\":0,\"total_tokens\":0,\"input_tokens_details\":{\"cached_tokens\":0}}}",
            .missing => "}",
            .malformed => ",\"usage\":{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16,\"input_tokens_details\":{\"cached_tokens\":\"bad\"}}}",
            .partial => ",\"usage\":{\"input_tokens\":12,\"output_tokens\":4}}",
        },
    };
    return std.mem.concat(a, u8, &.{ prefix, suffix });
}

fn expectNumeric(receipt: Receipt, usage: UsageCase) !void {
    const t = std.testing;
    switch (usage) {
        .missing => try t.expect(receipt.numeric == .missing),
        .malformed => try t.expect(receipt.numeric == .malformed),
        .known, .zero, .partial => {
            try t.expect(receipt.numeric == .reported);
            const raw = receipt.numeric.reported;
            try t.expectEqual(@as(u64, if (usage == .zero) 0 else 12), raw.input_total);
            try t.expectEqual(@as(u64, if (usage == .zero) 0 else 4), raw.output_total);
            if (usage == .partial) {
                try t.expect(raw.cached_tokens == null and raw.total_tokens == null and raw.normalized == null);
            } else {
                try t.expectEqual(@as(?u64, if (usage == .zero) 0 else 3), raw.cached_tokens);
                try t.expectEqual(@as(?u64, if (usage == .zero) 0 else 16), raw.total_tokens);
                const normalized = raw.normalized.?;
                try t.expectEqual(@as(u64, if (usage == .zero) 0 else 9), normalized.input);
                try t.expectEqual(@as(u64, if (usage == .zero) 0 else 4), normalized.output);
                try t.expectEqual(@as(u64, if (usage == .zero) 0 else 3), normalized.cacheRead);
                try t.expectEqual(@as(u64, if (usage == .zero) 0 else 16), normalized.totalTokens);
                try t.expect(normalized.cost == null);
            }
        },
    }
}

test "strict summary attempt receipt joins rejected and returned wire counts without double counting" {
    const t = std.testing;
    const a = t.allocator;
    const request: summary.Request = .{ .purpose = .compaction, .rows = &.{.{ .role = "user", .text = "fictional request" }}, .custom_instructions = "" };
    for ([_]wire.Format{ .chat, .responses }) |format| {
        for ([_]UsageCase{ .known, .zero, .missing, .malformed, .partial }) |usage| {
            for ([_]bool{ false, true }) |refusal| {
                const raw = try body(a, format, usage, refusal);
                defer a.free(raw);
                var fake: Fixture = .{ .io = t.io, .format = format, .raw = raw };
                var capture: Capture = .{ .decoder = &fake.decoder };
                var witness: Witness = .{ .capture = &capture, .fixture = &fake };
                var control: summary.AttemptControl = .{};
                var adapter: model.Adapter = .{ .allocator = a, .client = fake.client(), .attempt = &control, .observation_sink = witness.sink() };
                const provider = adapter.provider();
                var output: [128]u8 = undefined;
                if (refusal) {
                    try t.expectError(error.SummaryProviderRefused, provider.generate(request, &output));
                    try t.expect(adapter.observation() == .client_invoked_response_unknown);
                    for (output) |byte| try t.expectEqual(@as(u8, 0), byte);
                } else {
                    try t.expectEqualStrings("fictional safe summary", try provider.generate(request, &output));
                    try t.expect(adapter.observation() == .response_observed);
                }
                try t.expect(capture.receipt == null);
                provider.finishAttempt();
                try t.expect(witness.joined);
                try t.expectEqual(@as(usize, 1), witness.calls);
                const first = capture.receipt.?;
                try t.expectEqual(@as(ClientState, if (refusal) .invoked_response_unknown else .response_observed), first.client);
                try expectNumeric(first, usage);
                provider.finishAttempt();
                try t.expectEqual(@as(usize, 1), witness.calls);
                // Even a mistaken duplicate delivery cannot count a second
                // generic Usage record or overwrite the strict observation.
                const duplicate = capture.sink();
                duplicate.observe(duplicate.context, .{ .response_observed = .{ .usage = .{ .input = 99, .output = 99, .totalTokens = 198 }, .image_output_split = null } });
                try t.expect(std.meta.eql(first, capture.receipt.?));
            }
        }
    }
    // A canceled, never-invoked operation is distinct from a returned zero.
    // Without a validated wire response, generic observations stay unknown.
    var fake: Fixture = .{ .io = t.io, .format = .chat, .raw = "{}" };
    var capture: Capture = .{ .decoder = &fake.decoder };
    var control: summary.AttemptControl = .{};
    try t.expectEqual(summary.AttemptControl.CancelResult.requested, control.requestCancel());
    var adapter: model.Adapter = .{ .allocator = a, .client = fake.client(), .attempt = &control, .observation_sink = capture.sink() };
    var output: [128]u8 = undefined;
    const provider = adapter.provider();
    try t.expectError(error.Aborted, provider.generate(request, &output));
    provider.finishAttempt();
    try t.expectEqual(@as(usize, 0), fake.calls.load(.acquire));
    try t.expect(capture.receipt.?.client == .not_invoked and capture.receipt.?.numeric == .unvalidated);

    // Provider error envelope does not validate usage, even when it has counters.
    fake = .{ .io = t.io, .format = .chat, .raw = "{\"error\":{\"message\":\"fictional rejected envelope\"},\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":4}}" };
    capture = .{ .decoder = &fake.decoder };
    control = .{};
    adapter = .{ .allocator = a, .client = fake.client(), .attempt = &control, .observation_sink = capture.sink() };
    const unvalidated = adapter.provider();
    try t.expectError(error.ProviderStopped, unvalidated.generate(request, &output));
    unvalidated.finishAttempt();
    try t.expect(capture.receipt.?.client == .invoked_response_unknown and capture.receipt.?.numeric == .unvalidated);
}

const Boundary = struct {
    fixture: *Fixture,
    control: *summary.AttemptControl,
    path: []const u8,
    fail_persist: bool,
    checks: usize = 0,
    changed: bool = false,
    external_digest: ?[32]u8 = null,

    fn externalSave(self: *Boundary) !void {
        const session = @import("session.zig");
        var other = try session.Session.load(std.testing.allocator, std.testing.io, self.path);
        defer other.deinit();
        try other.setName("fictional concurrent archive change");
        try other.save(std.testing.io, self.path);
        const bytes = try Io.Dir.cwd().readFileAlloc(std.testing.io, self.path, std.testing.allocator, .limited(64 * 1024));
        defer std.testing.allocator.free(bytes);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        self.external_digest = digest;
    }

    fn check(ctx: ?*anyopaque) bool {
        const self: *Boundary = @ptrCast(@alignCast(ctx.?));
        if (self.fixture.wait_after_decode and self.fixture.waiting()) {
            _ = self.control.requestCancel();
            return true;
        }
        if (self.fail_persist and self.fixture.calls.load(.acquire) != 0) {
            self.checks += 1;
            // The guarded store's final cancellation check precedes its
            // commitment claim. Invalidate its saved generation here so
            // the actual subsequent persistence path fails after claim.
            if (self.checks == 3) {
                self.externalSave() catch return false;
                self.changed = true;
            }
        }
        return false;
    }
};

test "strict summary attempt receipt survives joined cancellation races and failed compaction or branch persistence" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    const session = @import("session.zig");
    const compaction = @import("compaction.zig");
    const branch = @import("../coding_agent/branch_preview.zig");
    const Scenario = enum { success, fail_persist, cancel_returned, cancel_refused };
    for ([_]summary.Purpose{ .compaction, .branch }) |purpose| {
        for ([_]wire.Format{ .chat, .responses }) |format| {
            for ([_]Scenario{ .success, .fail_persist, .cancel_returned, .cancel_refused }) |scenario| {
                var tmp = t.tmpDir(.{});
                defer tmp.cleanup();
                var buf: [Io.Dir.max_path_bytes]u8 = undefined;
                const dir = buf[0..try tmp.dir.realPath(io, &buf)];
                var store = try session.Store.open(a, io, dir, dir, .{});
                defer store.deinit();
                const older = try store.session.appendMessage(null, "user", "fictional older question", null, null);
                const answer = try store.session.append(.{ .id = "", .parent_id = older, .role = "assistant", .content = "fictional older answer", .usage = .{ .input = 5, .output = 2 } });
                const target = try a.dupe(u8, answer);
                defer a.free(target);
                const recent = try store.session.appendMessage(answer, "user", "fictional recent question", null, null);
                _ = try store.session.append(.{ .id = "", .parent_id = recent, .role = "assistant", .content = "fictional recent answer", .usage = .{ .input = 3, .output = 1 } });
                try store.save(io);
                const path = try a.dupe(u8, store.path.?);
                defer a.free(path);
                const original = try store.session.toJsonl(a);
                defer a.free(original);
                const disk = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
                defer a.free(disk);
                const totals = store.session.usageTotals();
                const raw = try body(a, format, .known, scenario == .cancel_refused);
                defer a.free(raw);
                const waiting = scenario == .cancel_returned or scenario == .cancel_refused;
                var fake: Fixture = .{ .io = io, .format = format, .raw = raw, .wait_after_decode = waiting };
                var capture: Capture = .{ .decoder = &fake.decoder };
                var witness: Witness = .{ .capture = &capture, .fixture = &fake };
                var control: summary.AttemptControl = .{};
                var boundary: Boundary = .{ .fixture = &fake, .control = &control, .path = path, .fail_persist = scenario == .fail_persist };
                var adapter: model.Adapter = .{
                    .allocator = a,
                    .client = fake.client(),
                    .attempt = &control,
                    .observation_sink = witness.sink(),
                    .cancellation = .{ .context = &boundary, .check = Boundary.check },
                    .manual_driver = if (waiting) .{ .io = io, .timeout_ms = 5000 } else null,
                };
                const provider = adapter.provider();
                const outcome: anyerror!void = if (purpose == .compaction) blk: {
                    if (compaction.compactGeneratedStored(&store, io, .{ .keep_recent = 2, .max_summary_bytes = 256 }, 22, provider)) |result| {
                        if (result == null) break :blk error.UnexpectedNoSummary;
                        break :blk {};
                    } else |err| break :blk err;
                } else branch.generateAndSelect(&store, io, target, .{ .policy = .{}, .context_window = 32_768 }, provider);
                switch (scenario) {
                    .success => try outcome,
                    .fail_persist => try t.expectError(error.SessionChanged, outcome),
                    .cancel_returned, .cancel_refused => try t.expectError(error.Aborted, outcome),
                }
                try t.expectEqual(@as(usize, 1), fake.calls.load(.acquire));
                try t.expectEqual(@as(usize, 1), fake.exits.load(.acquire));
                try t.expectEqual(waiting, fake.cancel_seen.load(.acquire));
                try t.expect(witness.joined);
                try t.expectEqual(@as(usize, 1), witness.calls);
                const receipt = capture.receipt.?;
                try t.expectEqual(@as(ClientState, if (scenario == .cancel_refused) .invoked_response_unknown else .response_observed), receipt.client);
                try expectNumeric(receipt, .known);
                provider.finishAttempt();
                try t.expectEqual(@as(usize, 1), witness.calls);
                try t.expect(std.meta.eql(receipt, capture.receipt.?));
                try t.expect(std.meta.eql(totals, store.session.usageTotals()));
                try t.expectEqual(scenario == .fail_persist, boundary.changed);
                try t.expectEqual(if (waiting) summary.AttemptControl.CancelResult.finished else .commitment_begun, control.requestCancel());
                var reopened = try session.Session.load(a, io, path);
                defer reopened.deinit();
                try t.expect(std.meta.eql(totals, reopened.usageTotals()));
                if (scenario != .success) {
                    const after = try store.session.toJsonl(a);
                    defer a.free(after);
                    try t.expectEqualStrings(original, after);
                    if (scenario == .fail_persist) {
                        try t.expectEqualStrings("fictional concurrent archive change", reopened.name);
                        try t.expectEqual(@as(usize, 4), reopened.entries.items.len);
                        const persisted = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
                        defer a.free(persisted);
                        var digest: [32]u8 = undefined;
                        std.crypto.hash.sha2.Sha256.hash(persisted, &digest, .{});
                        try t.expectEqual(boundary.external_digest.?, digest);
                    } else {
                        const persisted = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
                        defer a.free(persisted);
                        try t.expectEqualStrings(disk, persisted);
                    }
                } else {
                    try t.expect(reopened.entries.items.len > 4);
                    try t.expectEqualStrings(store.session.lastEntryId().?, reopened.lastEntryId().?);
                }
            }
        }
    }
}
