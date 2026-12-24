//! Private synthetic /tree manual-factory host. Each lease owns its own
//! strict decoder and receipt capture; no archive, terminal reader, or live
//! provider is passed to the factory or model client.
const std = @import("std");
const pi = @import("pi_zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const attempt = pi.fixture_summary_attempt;
const Control = pi.fixture_summary_control;
pub const focus = "focus on synthetic facts";
pub const waiting = "fixture summary worker waiting";
pub const summary_text = "factory fresh accepted summary";
pub const withheld = "PRIVATE-FACTORY-WITHHELD-";
pub const pasted = "/tree\nliteral following input";
const Mode = enum { wait_cancel, pre_cancel, refusal, success, fail_open };

pub const Arm = enum {
    factory_plain,
    factory_skip_prompt,
    factory_tree_cancel,
    factory_modal_cancel,
    factory_custom_cancel,
    factory_active_cancel_leave,
    factory_active_cancel_retry,
    factory_mapped_cancel_retry,
    factory_pre_cancel_leave,
    factory_pre_cancel_retry,
    factory_refusal_retry,
    factory_refusal_paste,
    factory_open_failure,

    pub fn succeeds(self: Arm) bool {
        return switch (self) {
            .factory_active_cancel_retry, .factory_mapped_cancel_retry, .factory_pre_cancel_retry, .factory_refusal_retry => true,
            else => false,
        };
    }

    pub fn plain(self: Arm) bool {
        return self == .factory_plain or self == .factory_skip_prompt;
    }

    pub fn waits(self: Arm) bool {
        return self == .factory_active_cancel_leave or self == .factory_active_cancel_retry or self == .factory_mapped_cancel_retry;
    }

    pub fn preCancels(self: Arm) bool {
        return self == .factory_pre_cancel_leave or self == .factory_pre_cancel_retry;
    }

    fn plan(self: Arm, index: usize) ?Mode {
        if (index == 1 and self.succeeds()) return .success;
        if (index != 0) return null;
        if (self.waits()) return .wait_cancel;
        if (self.preCancels()) return .pre_cancel;
        return switch (self) {
            .factory_refusal_retry, .factory_refusal_paste => .refusal,
            .factory_open_failure => .fail_open,
            else => null,
        };
    }
};

const chat_usage = ",\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":3}}}";
const cancel_body = "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"" ++ withheld ++ "cancelled\"}}]" ++ chat_usage;
const refusal_body = "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"" ++ withheld ++ "mixed\",\"refusal\":\"" ++ withheld ++ "refusal\"}}]" ++ chat_usage;
const success_body = "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"" ++ summary_text ++ "\"}]}],\"usage\":{\"input_tokens\":20,\"output_tokens\":5,\"total_tokens\":25,\"input_tokens_details\":{\"cached_tokens\":2}}}";

const Released = struct {
    calls: usize,
    exits: usize,
    streams: usize,
    decoded: bool,
    cancel_seen: bool,
    final_state: []const u8,
    observations: usize,
    joined_before_receipt: bool,
    receipt: ?pi.fixture_summary_receipt,
};

pub const Fixture = struct {
    arm: Arm,
    opens: usize = 0,
    acquired: usize = 0,
    closes: usize = 0,
    active: bool = false,
    releases: [2]?Released = @splat(null),

    pub fn factory(self: *Fixture) attempt.Factory {
        return .{ .context = self, .open = open };
    }

    fn open(raw: ?*anyopaque, a: Allocator, io: Io, control: *Control) !attempt.Attempt {
        const self: *Fixture = @ptrCast(@alignCast(raw.?));
        const slot = self.opens;
        self.opens += 1;
        const mode = self.arm.plan(slot) orelse return error.UnexpectedFixtureOpen;
        try std.testing.expect(!self.active and self.acquired == self.closes and control.state.load(.acquire) == .active);
        if (mode == .fail_open) return error.FictionalFactoryOpenFailure;
        const state = try a.create(State);
        state.* = .{ .owner = self, .slot = slot, .io = io, .control = control, .mode = mode, .capture = undefined };
        state.capture = .{ .decoder = &state.decoder };
        self.active = true;
        self.acquired += 1;
        if (mode == .pre_cancel) {
            const selected = control.requestCancel();
            std.debug.assert(selected == .requested);
        }
        return .{
            .context = state,
            .close = State.close,
            .host = .{
                .client = .{ .ptr = state, .completeFn = State.complete, .streamFn = State.stream },
                .timeout_ms = 8000,
                .observation_sink = .{ .context = state, .observe = State.observe },
            },
        };
    }

    pub fn verify(self: *const Fixture) !void {
        const t = std.testing;
        var expected_opens: usize = 0;
        var expected_acquired: usize = 0;
        for (self.releases, 0..) |maybe_record, i| {
            const mode = self.arm.plan(i) orelse {
                try t.expect(maybe_record == null);
                continue;
            };
            expected_opens += 1;
            if (mode == .fail_open) {
                try t.expect(maybe_record == null);
                continue;
            }
            expected_acquired += 1;
            const record = maybe_record orelse return error.ExpectedFreshFixtureReceipt;
            const invoked = mode != .pre_cancel;
            try t.expectEqual(@as(usize, @intFromBool(invoked)), record.calls);
            try t.expectEqual(record.calls, record.exits);
            try t.expectEqual(@as(usize, 0), record.streams);
            try t.expectEqual(invoked, record.decoded);
            try t.expectEqual(mode == .wait_cancel, record.cancel_seen);
            try t.expectEqual(@as(usize, 1), record.observations);
            try t.expect(record.joined_before_receipt);
            const expected_state: []const u8 = switch (mode) {
                .pre_cancel, .wait_cancel => "finished_cancelled",
                .success => "finished_commit",
                .refusal => "finished",
                .fail_open => unreachable,
            };
            try t.expectEqualStrings(expected_state, record.final_state);
            const receipt = record.receipt orelse return error.ExpectedFixtureReceipt;
            if (!invoked) {
                try t.expect(receipt.client == .not_invoked and receipt.numeric == .unvalidated);
                continue;
            }
            try t.expect(receipt.client != .not_invoked and receipt.numeric == .reported);
            if (mode == .refusal) try t.expect(receipt.client == .invoked_response_unknown);
            if (mode == .success) try t.expect(receipt.client == .response_observed);
            const numeric = receipt.numeric.reported;
            try t.expectEqual(@as(u64, if (mode == .success) 20 else 12), numeric.input_total);
            try t.expectEqual(@as(u64, if (mode == .success) 5 else 4), numeric.output_total);
            try t.expectEqual(@as(?u64, if (mode == .success) 2 else 3), numeric.cached_tokens);
            try t.expectEqual(@as(?u64, if (mode == .success) 25 else 16), numeric.total_tokens);
            try t.expect(numeric.normalized != null and numeric.normalized.?.cost == null);
        }
        try t.expect(!self.active);
        try t.expectEqual(expected_opens, self.opens);
        try t.expectEqual(expected_acquired, self.acquired);
        try t.expectEqual(expected_acquired, self.closes);
    }
};

const State = struct {
    owner: *Fixture,
    slot: usize,
    io: Io,
    control: *Control,
    mode: Mode,
    decoder: pi.fixture_summary_decoder = .{},
    capture: pi.fixture_summary_capture,
    calls: std.atomic.Value(usize) = .init(0),
    exits: std.atomic.Value(usize) = .init(0),
    streams: std.atomic.Value(usize) = .init(0),
    blocked: Io.Event = .unset,
    cancel_seen: std.atomic.Value(bool) = .init(false),
    observations: usize = 0,
    joined_before_receipt: bool = false,

    fn stream(raw: *anyopaque, _: Allocator, _: []const pi.ai.ChatMessage, _: []const u8, _: pi.ai.sse.Sink) anyerror!pi.ai.ModelResponse {
        const self: *State = @ptrCast(@alignCast(raw));
        _ = self.streams.fetchAdd(1, .release);
        return error.UnexpectedFixtureStream;
    }

    fn complete(raw: *anyopaque, a: Allocator, messages: []const pi.ai.ChatMessage, tools: []const u8) !pi.ai.ModelResponse {
        const self: *State = @ptrCast(@alignCast(raw));
        const t = std.testing;
        try t.expectEqual(@as(usize, 0), self.calls.fetchAdd(1, .release));
        defer _ = self.exits.fetchAdd(1, .release);
        try t.expect(!self.decoder.used and self.mode != .pre_cancel and self.mode != .fail_open);
        try t.expectEqualStrings("[]", tools);
        try t.expectEqual(@as(usize, 2), messages.len);
        try t.expectEqualStrings("system", messages[0].role);
        try t.expectEqualStrings("user", messages[1].role);
        for (messages) |msg| {
            try t.expect(msg.images.len == 0 and msg.tool_call_id == null and msg.tool_name == null and msg.continuation == null and msg.tool_calls_json == null and !msg.is_error);
        }
        const parsed = try std.json.parseFromSlice(std.json.Value, a, messages[1].content, .{});
        defer parsed.deinit();
        const object = parsed.value.object;
        try t.expectEqual(@as(usize, 5), object.count());
        try t.expectEqualStrings("pi-zig-summary-v1", object.get("schema").?.string);
        try t.expectEqualStrings("branch", object.get("purpose").?.string);
        try t.expectEqualStrings(if (self.mode == .success) focus else "", object.get("customInstructions").?.string);
        const rows = object.get("rows").?.array.items;
        try t.expectEqual(@as(usize, 2), rows.len);
        const expected = [_][2][]const u8{
            .{ "user", "outgoing-visible-question" },
            .{ "assistant", "outgoing-visible-answer" },
        };
        for (rows, expected) |row, record| {
            try t.expectEqual(@as(usize, 2), row.object.count());
            try t.expectEqualStrings(record[0], row.object.get("role").?.string);
            try t.expectEqualStrings(record[1], row.object.get("text").?.string);
        }
        if (self.mode == .success) return self.decoder.decode(a, .responses, success_body);
        if (self.mode == .refusal) return self.decoder.decode(a, .chat, refusal_body);
        var response = try self.decoder.decode(a, .chat, cancel_body);
        // Static fixture-only readiness after worker entry and strict decode.
        // The native driver sends a genuine interrupt only after this line;
        // the model worker never reads terminal input.
        pi.tui.render.printLine(self.io, waiting) catch |err| {
            response.deinit(a);
            return err;
        };
        self.blocked.wait(self.io) catch |err| {
            if (err == error.Canceled) {
                self.cancel_seen.store(true, .release);
                return response;
            }
            response.deinit(a);
            return err;
        };
        response.deinit(a);
        return error.UnexpectedFixtureWake;
    }

    fn observe(raw: ?*anyopaque, observation: pi.fixture_summary_observation) void {
        const self: *State = @ptrCast(@alignCast(raw.?));
        self.observations += 1;
        self.joined_before_receipt = self.calls.load(.acquire) == self.exits.load(.acquire);
        const sink = self.capture.sink();
        sink.observe(sink.context, observation);
    }

    fn close(raw: ?*anyopaque, a: Allocator) void {
        const self: *State = @ptrCast(@alignCast(raw.?));
        const owner = self.owner;
        std.debug.assert(owner.active and owner.releases[self.slot] == null);
        owner.releases[self.slot] = .{
            .calls = self.calls.load(.acquire),
            .exits = self.exits.load(.acquire),
            .streams = self.streams.load(.acquire),
            .decoded = self.decoder.used,
            .cancel_seen = self.cancel_seen.load(.acquire),
            .final_state = @tagName(self.control.state.load(.acquire)),
            .observations = self.observations,
            .joined_before_receipt = self.joined_before_receipt,
            .receipt = self.capture.receipt,
        };
        owner.closes += 1;
        owner.active = false;
        a.destroy(self);
    }
};
