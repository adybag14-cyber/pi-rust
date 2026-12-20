//! Interactive RPC receipts against an isolated streaming HTTP fixture.
const std = @import("std");
const Case = @import("case.zig");
const Endpoint = @import("loopback.zig");
const Live = @import("live.zig");
const Json = Case.Json;
const eql = std.testing.expectEqualStrings;
const expect = std.testing.expect;
const field = Case.field;
const text = Case.text;
const truth = Case.truth;
const num = Case.number;

pub const cases = .{
    .{ "test_live_rpc_steering_and_follow_up", steering },
    .{ "test_rpc_closeout_clear_running_queues_before_reply", clearRunningQueue },
    .{ "test_rpc_clear_queue_lane_returns_counts_and_preserves_other_pending_work", clearPendingQueueLane },
    .{ "test_live_rpc_cooperative_abort", abort },
    .{ "test_live_rpc_settled_marks_complete_queue_or_abort_only_once", settlement },
    .{ "test_rpc_settlement_correlates_only_started_opt_in_prompt_ids", settlementRequestId },
    .{ "test_direct_rpc_shell_model_environment_is_explicit_and_uses_owned_selection", rpcShellModelEnvironment },
    .{ "test_live_abort_retry_prevents_reissue", stopRetry },
    .{ "test_live_canceling_only_retry_reports_settlement_without_prompt_abort", retrySettlement },
    .{ "test_live_retry_attempt_events_distinguish_backoff_abort_and_queue_drain", observedRetryStopAndQueue },
    .{ "test_live_later_queue_retry_distinguishes_reentry_cancel_and_abort", observedLaterQueueRetry },
    .{ "test_rpc_idle_reload_applies_only_the_captured_owner_queue_modes", reloadOwnerQueueModes },
};

fn steering(ctx: *Case) !void {
    return run(ctx, false, false);
}

fn abort(ctx: *Case) !void {
    return run(ctx, true, false);
}

fn settlement(ctx: *Case) !void {
    // An aborted run leaves no saved session; the next synthetic run can
    // therefore qualify a different settlement from the same clean state.
    try run(ctx, true, true);
    try run(ctx, false, true);
}

fn settlementRequestId(ctx: *Case) !void {
    try ctx.answers(&.{ "integer answer", "ordinary answer", "explicit false answer" });
    const disabled = try ctx.rpc(
        \\{"id":"disabled","type":"prompt","message":"must not start","settleRequestId":true}
        \\
    , &.{ "--no-session", "--no-tools" });
    try expect(disabled.len == 1 and !(try truth(disabled[0], "success")));
    try eql("SettlementEventsDisabled", try text(disabled[0], "error"));

    const refused =
        \\{"id":"invalid","type":"prompt","message":"must not start","settleRequestId":"true"}
        \\{"type":"prompt","message":"must not start","settleRequestId":true}
        \\
    ;
    const too_long = "{\"type\":\"prompt\",\"id\":\"" ++ ("\\u00e9" ** 64) ++ "a\",\"message\":\"must not start\",\"settleRequestId\":true}\n";
    const accepted =
        \\{"id":-17,"type":"prompt","message":"integer case","settleRequestId":true}
        \\{"id":"ordinary","type":"prompt","message":"ordinary case"}
        \\{"id":"off","type":"prompt","message":"explicit false case","settleRequestId":false}
        \\{"id":"expected-failure","type":"prompt","message":"exhaust the owned mock","settleRequestId":true}
        \\
    ;
    const input = try std.mem.concat(ctx.a, u8, &.{ refused, too_long, accepted });
    const frames = try ctx.rpc(input, &.{ "--no-session", "--no-tools", "--rpc-settled-events" });
    const replies = try ctx.pick(frames, "type", "response");
    try expect(replies.len == 7);
    for ([_][]const u8{ "InvalidSettlementRequestIdOption", "SettlementRequestIdRequired", "SettlementRequestIdTooLong" }, 0..) |want, i| {
        try expect(!(try truth(replies[i], "success")));
        try eql(want, try text(replies[i], "error"));
    }
    for (replies[3..]) |reply| {
        try expect(try truth(reply, "success"));
        try eql("started", try text(try Case.data(reply), "disposition"));
    }
    const started = try ctx.pick(frames, "type", "agent_start");
    const ended = try ctx.pick(frames, "type", "agent_end");
    const settled = try ctx.pick(frames, "type", "agent_settled");
    try expect(started.len == 4 and ended.len == 4 and settled.len == 4);
    for (frames, 0..) |row, i| {
        const kind = try text(row, "type");
        if (Case.eql(kind, "agent_start")) {
            try expect(i != 0);
            try eql("response", try text(frames[i - 1], "type"));
        } else if (Case.eql(kind, "agent_settled")) {
            try expect(i != 0);
            try eql("agent_end", try text(frames[i - 1], "type"));
        }
    }
    try ctx.expectJson("{\"type\":\"agent_settled\",\"aborted\":false,\"requestId\":-17}", settled[0]);
    for (settled[1..3]) |plain| try ctx.expectJson("{\"type\":\"agent_settled\",\"aborted\":false}", plain);
    try eql("MockExhausted", try text(ended[3], "error"));
    try ctx.expectJson("{\"type\":\"agent_settled\",\"aborted\":false,\"requestId\":\"expected-failure\"}", settled[3]);

    // The owned streaming stub holds the worker after it has consumed the
    // request. Subsequent control lines have different IDs and scratch arenas.
    const leader = "data: {\"choices\":[{\"delta\":{\"content\":\"held fixture text\"}}]}\n\n";
    const tail = "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
    var gate: Endpoint.Gate = .{};
    var endpoint: Endpoint = undefined;
    const url = try endpoint.create(ctx, &.{
        .{ .content_type = "text/event-stream", .body = leader, .wait_gate = &gate, .gate_ms = 8000, .after_gate = "", .extra_length = tail.len },
    });
    defer endpoint.destroy();
    var live: Live = undefined;
    try start(&live, ctx, url, &.{ "--stream", "--no-session", "--no-tools", "--rpc-settled-events" });
    defer live.release();
    defer gate.release();
    try live.send(
        \\{"type":"prompt","id":"owned-start-id","message":"start this fixture","settleRequestId":true}
        \\
    );
    const ack = (try live.row()) orelse return error.ResponseMissing;
    try ctx.expectJson("{\"type\":\"response\",\"command\":\"prompt\",\"id\":\"owned-start-id\",\"success\":true,\"data\":{\"disposition\":\"started\"}}", ack);
    try eql("agent_start", try text((try live.row()) orelse return error.EventMissing, "type"));
    _ = try live.through("type", "message_update");
    _ = try live.through("type", "message_update");
    try live.send(
        \\{"type":"prompt","id":"queued-only","message":"do not queue","streamingBehavior":"steer","settleRequestId":true}
        \\{"type":"get_state","id":"state-only"}
        \\
    );
    const queued = try response(&live, "prompt");
    try eql("queued-only", try text(queued, "id"));
    try expect(!(try truth(queued, "success")));
    try eql("SettlementRequiresStartedPrompt", try text(queued, "error"));
    const state = try response(&live, "get_state");
    try eql("state-only", try text(state, "id"));
    const active = try Case.data(state);
    try expect(try truth(active, "isStreaming") and try num(active, "pendingMessageCount") == 0);
    try expect(!gate.expired.load(.acquire));

    try send(&live, "abort", null);
    var saw_abort = false;
    var saw_end = false;
    var saw_settlement = false;
    while (!saw_abort or !saw_settlement) {
        const row = (try live.row()) orelse return error.EventMissing;
        const kind = try text(row, "type");
        if (Case.eql(kind, "response")) {
            try expect(!saw_abort);
            try eql("abort", try text(row, "command"));
            try expect(try truth(try Case.data(row), "abortRequested"));
            saw_abort = true;
        } else if (Case.eql(kind, "agent_end")) {
            try expect(!saw_end);
            try eql("Aborted", try text(row, "error"));
            saw_end = true;
        } else if (Case.eql(kind, "agent_settled")) {
            try expect(saw_end and !saw_settlement);
            try ctx.expectJson("{\"type\":\"agent_settled\",\"aborted\":true,\"requestId\":\"owned-start-id\"}", row);
            saw_settlement = true;
        }
    }
    try expect(!gate.expired.load(.acquire));
    gate.release();
    try send(&live, "quit", null);
    const quit = (try live.row()) orelse return error.ResponseMissing;
    try eql("response", try text(quit, "type"));
    try eql("quit", try text(quit, "command"));
    try expect((try live.row()) == null);
    const run_result = try live.finish();
    try expect(run_result.term == .exited and run_result.term.exited == 0);
    try eql("", run_result.stderr);
    try expect((try endpoint.finish()).len == 1);
}

fn response(live: *Live, command: []const u8) !Json {
    while (try live.row()) |row| {
        if (!Case.eql(try text(row, "type"), "response")) continue;
        if (Case.eql(command, try text(row, "command"))) return row;
    }
    return error.ResponseMissing;
}

fn send(live: *Live, kind: []const u8, extra: ?[]const u8) !void {
    const tail = extra orelse "";
    const wire = try std.fmt.allocPrint(live.ctx.a, "{{\"type\":\"{s}\",\"id\":\"{s}\"{s}}}\n", .{ kind, kind, tail });
    try live.send(wire);
}

fn start(live: *Live, ctx: *Case, endpoint: []const u8, extra: []const []const u8) !void {
    const args = try std.mem.concat(ctx.a, []const u8, &.{ &.{ "--mode", "rpc", "--rpc-async", "--provider", "openai", "--base-url", endpoint, "--api-key", "dummy" }, extra });
    try live.open(ctx, args, false, 15_000);
}

fn complete(content: []const u8) Endpoint.Reply {
    return .{ .content_type = "text/event-stream", .body = content };
}

fn clearRunningQueue(ctx: *Case) !void {
    const leader = "data: {\"choices\":[{\"delta\":{\"content\":\"ordinary\"}}]}\n\n";
    const tail = "data: {\"choices\":[{\"delta\":{\"content\":\" answer\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
    var gate: Endpoint.Gate = .{};
    var endpoint: Endpoint = undefined;
    const url = try endpoint.create(ctx, &.{
        .{ .content_type = "text/event-stream", .body = leader, .wait_gate = &gate, .gate_ms = 8000, .after_gate = tail },
    });
    defer endpoint.destroy();
    var live: Live = undefined;
    try start(&live, ctx, url, &.{ "--stream", "--session", "queue-clear-live.jsonl", "--no-tools" });
    defer live.release();
    defer gate.release();
    try send(&live, "prompt", ",\"message\":\"start one reply\"");
    try expect(try truth(try response(&live, "prompt"), "success"));
    const first = try field(try live.through("type", "message_update"), "assistantMessageEvent");
    try eql("text_start", try text(first, "type"));
    const second = try field(try live.through("type", "message_update"), "assistantMessageEvent");
    try eql("ordinary", try text(second, "delta"));
    try live.send(
        \\{"type":"steer","id":"s1","message":"first steering"}
        \\{"type":"follow_up","id":"f1","message":"first follow-up"}
        \\{"type":"steer","id":"s2","message":"second steering"}
        \\{"type":"follow_up","id":"f2","message":"second follow-up"}
        \\{"type":"get_state","id":"queued"}
        \\{"type":"clear_queue","id":"drain"}
        \\{"type":"clear_queue","id":"noop"}
        \\{"type":"get_state","id":"empty"}
        \\
    );
    for ([_][]const u8{ "steer", "follow_up", "steer", "follow_up" }) |command|
        try expect(try truth(try response(&live, command), "success"));
    const queued = try Case.data(try response(&live, "get_state"));
    try expect(try truth(queued, "isStreaming") and try num(queued, "pendingMessageCount") == 4);
    const drain = try response(&live, "clear_queue");
    try ctx.expectJson("{\"id\":\"drain\",\"type\":\"response\",\"command\":\"clear_queue\",\"success\":true,\"data\":{\"steering\":[\"first steering\",\"second steering\"],\"followUp\":[\"first follow-up\",\"second follow-up\"]}}", drain);
    const noop = try response(&live, "clear_queue");
    try ctx.expectJson("{\"id\":\"noop\",\"type\":\"response\",\"command\":\"clear_queue\",\"success\":true,\"data\":{\"steering\":[],\"followUp\":[]}}", noop);
    const empty = try Case.data(try response(&live, "get_state"));
    try expect(try truth(empty, "isStreaming") and try num(empty, "pendingMessageCount") == 0);
    try expect(!gate.expired.load(.acquire));
    gate.release();
    _ = try live.through("type", "agent_end");
    try send(&live, "quit", null);
    _ = try response(&live, "quit");
    const result = try live.finish();
    try expect(result.term == .exited and result.term.exited == 0);
    try eql("", result.stderr);
    const requests = try endpoint.finish();
    try expect(requests.len == 1);
    const rows = try ctx.jsonLines(try ctx.read("queue-clear-live.jsonl"));
    try expect(rows.len == 3);
    try eql("start one reply", try text(rows[1], "content"));
    try eql("ordinary answer", try text(rows[2], "content"));
}

fn clearPendingQueueLane(ctx: *Case) !void {
    try ctx.answers(&.{});
    // Stay idle: typed steer/follow_up already admit pending work here.
    // The existing idle abort is a publication probe, not a queue change.
    const input =
        \\{"type":"set_steering_mode","id":"mode-steering","mode":"all"}
        \\{"type":"set_follow_up_mode","id":"mode-follow","mode":"one-at-a-time"}
        \\{"type":"steer","id":"s1","message":"first fictional steering"}
        \\{"type":"follow_up","id":"f1","message":"first fictional follow-up"}
        \\{"type":"steer","id":"s2","message":"second fictional steering"}
        \\{"type":"follow_up","id":"f2","message":"second fictional follow-up"}
        \\{"type":"get_queue","id":"before","queueView":"inventory"}
        \\{"type":"clear_queue","id":"bad-null","lane":null}
        \\{"type":"clear_queue","id":"bad-type","lane":false}
        \\{"type":"clear_queue","id":"bad-name","lane":"other"}
        \\{"type":"clear_queue","id":"clear-steering","lane":"steering"}
        \\{"type":"clear_queue","id":"repeat-steering","lane":"steering"}
        \\{"type":"abort","id":"observe-noop"}
        \\{"type":"get_queue","id":"after-steering","queueView":"inventory"}
        \\{"type":"steer","id":"s3","message":"remaining fictional steering"}
        \\{"type":"clear_queue","id":"clear-follow","lane":"followUp"}
        \\{"type":"get_state","id":"modes"}
        \\{"type":"clear_queue","id":"legacy"}
        \\{"type":"clear_queue","id":"legacy-empty"}
        \\{"type":"quit","id":"quit"}
        \\
    ;
    const frames = try ctx.rpc(input, &.{ "--no-session", "--no-tools", "--no-mcp", "--rpc-queue-events" });
    const expected = [_]?[]const u8{
        "{\"id\":\"mode-steering\",\"type\":\"response\",\"command\":\"set_steering_mode\",\"success\":true}",
        "{\"id\":\"mode-follow\",\"type\":\"response\",\"command\":\"set_follow_up_mode\",\"success\":true}",
        "{\"type\":\"queue_update\",\"steering\":[\"first fictional steering\"],\"followUp\":[]}",
        "{\"id\":\"s1\",\"type\":\"response\",\"command\":\"steer\",\"success\":true,\"data\":{\"disposition\":\"queued\"}}",
        "{\"type\":\"queue_update\",\"steering\":[\"first fictional steering\"],\"followUp\":[\"first fictional follow-up\"]}",
        "{\"id\":\"f1\",\"type\":\"response\",\"command\":\"follow_up\",\"success\":true,\"data\":{\"disposition\":\"queued\"}}",
        "{\"type\":\"queue_update\",\"steering\":[\"first fictional steering\",\"second fictional steering\"],\"followUp\":[\"first fictional follow-up\"]}",
        "{\"id\":\"s2\",\"type\":\"response\",\"command\":\"steer\",\"success\":true,\"data\":{\"disposition\":\"queued\"}}",
        "{\"type\":\"queue_update\",\"steering\":[\"first fictional steering\",\"second fictional steering\"],\"followUp\":[\"first fictional follow-up\",\"second fictional follow-up\"]}",
        "{\"id\":\"f2\",\"type\":\"response\",\"command\":\"follow_up\",\"success\":true,\"data\":{\"disposition\":\"queued\"}}",
        "{\"id\":\"before\",\"type\":\"response\",\"command\":\"get_queue\",\"success\":true,\"data\":{\"steering\":{\"textOnly\":2,\"withAttachments\":0},\"followUp\":{\"textOnly\":2,\"withAttachments\":0}}}",
        "{\"id\":\"bad-null\",\"type\":\"response\",\"command\":\"clear_queue\",\"success\":false,\"error\":\"InvalidQueueLane\"}",
        "{\"id\":\"bad-type\",\"type\":\"response\",\"command\":\"clear_queue\",\"success\":false,\"error\":\"InvalidQueueLane\"}",
        "{\"id\":\"bad-name\",\"type\":\"response\",\"command\":\"clear_queue\",\"success\":false,\"error\":\"InvalidQueueLane\"}",
        "{\"type\":\"queue_update\",\"steering\":[],\"followUp\":[\"first fictional follow-up\",\"second fictional follow-up\"]}",
        "{\"id\":\"clear-steering\",\"type\":\"response\",\"command\":\"clear_queue\",\"success\":true,\"data\":{\"lane\":\"steering\",\"discardedCount\":2}}",
        "{\"id\":\"repeat-steering\",\"type\":\"response\",\"command\":\"clear_queue\",\"success\":true,\"data\":{\"lane\":\"steering\",\"discardedCount\":0}}",
        "{\"id\":\"observe-noop\",\"type\":\"response\",\"command\":\"abort\",\"success\":true,\"data\":{\"abortRequested\":false,\"mode\":\"cooperative\"}}",
        "{\"id\":\"after-steering\",\"type\":\"response\",\"command\":\"get_queue\",\"success\":true,\"data\":{\"steering\":{\"textOnly\":0,\"withAttachments\":0},\"followUp\":{\"textOnly\":2,\"withAttachments\":0}}}",
        "{\"type\":\"queue_update\",\"steering\":[\"remaining fictional steering\"],\"followUp\":[\"first fictional follow-up\",\"second fictional follow-up\"]}",
        "{\"id\":\"s3\",\"type\":\"response\",\"command\":\"steer\",\"success\":true,\"data\":{\"disposition\":\"queued\"}}",
        "{\"type\":\"queue_update\",\"steering\":[\"remaining fictional steering\"],\"followUp\":[]}",
        "{\"id\":\"clear-follow\",\"type\":\"response\",\"command\":\"clear_queue\",\"success\":true,\"data\":{\"lane\":\"followUp\",\"discardedCount\":2}}",
        null, // Existing state reply with unrelated dynamic fields.
        "{\"type\":\"queue_update\",\"steering\":[],\"followUp\":[]}",
        "{\"id\":\"legacy\",\"type\":\"response\",\"command\":\"clear_queue\",\"success\":true,\"data\":{\"steering\":[\"remaining fictional steering\"],\"followUp\":[]}}",
        "{\"id\":\"legacy-empty\",\"type\":\"response\",\"command\":\"clear_queue\",\"success\":true,\"data\":{\"steering\":[],\"followUp\":[]}}",
        "{\"id\":\"quit\",\"type\":\"response\",\"command\":\"quit\",\"success\":true}",
    };
    try expect(frames.len == expected.len);
    for (frames, expected) |frame, exact| {
        if (exact) |wire| {
            try ctx.expectJson(wire, frame);
        } else {
            try eql("response", try text(frame, "type"));
            try eql("modes", try text(frame, "id"));
            try eql("get_state", try text(frame, "command"));
            try expect(try truth(frame, "success"));
            const state = try Case.data(frame);
            try expect(!try truth(state, "isStreaming"));
            try expect(!try truth(state, "isBashRunning"));
            try eql("all", try text(state, "steeringMode"));
            try eql("one-at-a-time", try text(state, "followUpMode"));
            try expect(try num(state, "pendingMessageCount") == 1);
        }
    }
    try expect((try ctx.sessionFiles()).len == 0);
}

fn run(ctx: *Case, cancel: bool, settled: bool) !void {
    return runWithRetryObservation(ctx, cancel, settled, false);
}

fn runWithRetryObservation(ctx: *Case, cancel: bool, settled: bool, observe: bool) !void {
    const leader = "data: {\"choices\":[{\"delta\":{\"content\":\"part\"}}]}\n\n";
    const tail = "data: {\"choices\":[{\"delta\":{\"content\":\"ial\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
    var gate: Endpoint.Gate = .{};
    var endpoint: Endpoint = undefined;
    const url = try endpoint.create(ctx, &.{
        .{ .content_type = "text/event-stream", .body = leader, .wait_gate = &gate, .gate_ms = 8000, .after_gate = if (cancel) "" else tail, .extra_length = if (cancel) tail.len else 0 },
        complete("data: {\"choices\":[{\"delta\":{\"content\":\"steered answer\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"),
        complete("data: {\"choices\":[{\"delta\":{\"content\":\"follow-up answer\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"),
    });
    defer endpoint.destroy();
    var live: Live = undefined;
    const active_flags = &[_][]const u8{ "--stream", "--session", "live.jsonl", "--no-tools" };
    const flags: []const []const u8 = if (settled) try std.mem.concat(ctx.a, []const u8, &.{ active_flags, &.{"--rpc-settled-events"} }) else active_flags;
    const wire: []const []const u8 = if (observe) try std.mem.concat(ctx.a, []const u8, &.{ flags, &.{ "--pi-wire-deltas", "--pi-retry-attempt-events" } }) else flags;
    try start(&live, ctx, url, wire);
    defer live.release();
    defer gate.release();
    try send(&live, "prompt", ",\"message\":\"begin\"");
    try eql("started", try text(try Case.data(try response(&live, "prompt")), "disposition"));
    const first = try field(try live.through("type", "message_update"), "assistantMessageEvent");
    try eql("text_start", try text(first, "type"));
    const second = try field(try live.through("type", "message_update"), "assistantMessageEvent");
    try eql("part", try text(second, "delta"));
    try send(&live, "set_steering_mode", ",\"mode\":\"all\"");
    try send(&live, "steer", ",\"message\":\"a\"");
    try send(&live, "prompt", ",\"message\":\"b\",\"streamingBehavior\":\"steer\"");
    try send(&live, "follow_up", ",\"message\":\"last\"");
    try send(&live, "get_state", null);
    const active = try Case.data(try response(&live, "get_state"));
    try expect(try num(active, "pendingMessageCount") == 3);
    try expect(try truth(active, "isStreaming"));
    try expect(try num(active, "messageCount") == 1);
    try send(&live, "new_session", null);
    try eql("AgentBusy", try text(try response(&live, "new_session"), "error"));
    try send(&live, "prompt", ",\"message\":\"must not run\"");
    try eql("AlreadyStreaming", try text(try response(&live, "prompt"), "error"));
    if (cancel) {
        try send(&live, "abort", null);
        try expect(try truth(try Case.data(try response(&live, "abort")), "abortRequested"));
    } else gate.release();
    const ended = try live.through("type", "agent_end");
    if (settled) {
        const outcome = try live.through("type", "agent_settled");
        try expect(try truth(outcome, "aborted") == cancel);
        try expect(outcome == .object and outcome.object.count() == 2);
    }
    try expect(!gate.expired.load(.acquire));
    gate.release();
    try send(&live, "get_state", null);
    const inactive = try Case.data(try response(&live, "get_state"));
    try expect(!try truth(inactive, "isStreaming"));
    try expect(try num(inactive, "pendingMessageCount") == 0);
    if (cancel) {
        try eql("Aborted", try text(ended, "error"));
        try expect(try num(inactive, "messageCount") == 0);
        try send(&live, "get_messages", null);
        try ctx.expectJson("[]", try field(try Case.data(try response(&live, "get_messages")), "messages"));
    } else {
        try expect(try num(inactive, "messageCount") == 7);
    }
    try send(&live, "quit", null);
    _ = try response(&live, "quit");
    const result = try live.finish();
    try expect(result.term == .exited and result.term.exited == 0);
    try Case.absent(result.stderr, "leaked");
    const requests = try endpoint.finish();
    const rows = try ctx.jsonLines(result.stdout);
    const turns = try ctx.pick(rows, "type", "turn_end");
    const settlements = try ctx.pick(rows, "type", "agent_settled");
    try expect(settlements.len == @as(usize, if (settled) 1 else 0));
    if (observe) {
        const ends = try ctx.pick(rows, "type", "agent_end");
        try expect((try ctx.pick(rows, "type", "agent_start")).len == 1 and ends.len == 1);
        try expect(!(try truth(ends[0], "willRetry")));
    }
    if (settled) {
        var final_end: ?usize = null;
        var final_turn: ?usize = null;
        var finish: ?usize = null;
        for (rows, 0..) |row, i| {
            const kind = try text(row, "type");
            if (Case.eql(kind, "agent_end")) final_end = i;
            if (Case.eql(kind, "turn_end")) final_turn = i;
            if (Case.eql(kind, "agent_settled")) finish = i;
        }
        try expect((final_turn orelse return error.MissingFixture) < (final_end orelse return error.MissingFixture));
        try expect((final_end orelse return error.MissingFixture) < (finish orelse return error.MissingFixture));
    }
    if (cancel) {
        try expect(turns.len == 1 and requests.len == 1);
        const aborted = try field(turns[0], "message");
        try eql("aborted", try text(aborted, "stopReason"));
        try ctx.expectJson("[]", try field(aborted, "content"));
        try expect(!(try ctx.exists("live.jsonl")));
    } else {
        try expect(turns.len == 3 and requests.len == 3);
        try expect((try ctx.pick(rows, "type", "turn_start")).len == 3);
        const advanced = try field(requests[1].body, "messages");
        const final = try field(requests[2].body, "messages");
        try expect(advanced == .array and advanced.array.items.len >= 2);
        try expect(final == .array and final.array.items.len >= 1);
        try eql("a", try text(advanced.array.items[advanced.array.items.len - 2], "content"));
        try eql("b", try text(advanced.array.items[advanced.array.items.len - 1], "content"));
        try eql("last", try text(final.array.items[final.array.items.len - 1], "content"));
        try expect((try ctx.jsonLines(try ctx.read("live.jsonl"))).len == 8);
    }
}

fn shellModelEnvironmentProbe(ctx: *Case, quoted_command: []const u8, id: []const u8, extra: []const u8) ![]const u8 {
    return std.fmt.allocPrint(ctx.a, "{{\"type\":\"bash\",\"id\":\"{s}\",\"command\":{s}{s}}}\n", .{ id, quoted_command, extra });
}

fn shellModelEnvironmentResult(row: Json, expected: []const u8) !void {
    try eql("response", try text(row, "type"));
    try eql("bash", try text(row, "command"));
    try expect(try truth(row, "success"));
    const result = try Case.data(row);
    try expect(result.object.count() == 4);
    try expect(try num(result, "exitCode") == 0);
    try expect(!try truth(result, "cancelled") and !try truth(result, "truncated"));
    try Case.contains(try text(result, "output"), expected);
}

fn rpcShellModelEnvironment(ctx: *Case) !void {
    // Fictional inherited values are left alone on unopted commands.
    try ctx.env.put("PI_PROVIDER", "fixture-parent-provider");
    const inherited_model_key = if (@import("builtin").os.tag == .windows) "pI_mOdEl" else "PI_MODEL";
    try ctx.env.put(inherited_model_key, "fixture-parent-model");
    try ctx.env.put("PI_REASONING_LEVEL", "fixture-parent-level");
    const archive = "shell-model-environment.jsonl";
    const archive_bytes =
        \\ {"type":"header","id":"owned-shell-environment","cwd":".","tipId":"root"}
        \\{"type":"message","id":"root","parentId":null,"role":"user","content":"fictional retained archive"}
        \\
    ;
    try ctx.write(archive, archive_bytes);

    var endpoint: Endpoint = undefined;
    const url = try endpoint.create(ctx, &.{});
    defer endpoint.destroy();
    const common: []const []const u8 = &.{
        "--mode",  "rpc",    "--provider", "openai",    "--base-url", url, "--api-key", "dummy",
        "--model", "gpt-4o", "--no-mcp",   "--session", archive,
    };
    const shell_args = try std.mem.concat(ctx.a, []const u8, &.{ common, &.{ "--rpc-shell", "--tools", "bash" } });
    const command = if (@import("builtin").os.tag == .windows)
        "echo env-probe-%PI_PROVIDER%/%PI_MODEL%/%PI_REASONING_LEVEL%"
    else
        "printf 'env-probe-%s/%s/%s\\n' \"$PI_PROVIDER\" \"$PI_MODEL\" \"$PI_REASONING_LEVEL\"";
    const quoted = try std.json.Stringify.valueAlloc(ctx.a, command, .{});
    const opt = ",\"includeModelEnvironment\":true,\"excludeFromContext\":true";
    const enabled_probe = try shellModelEnvironmentProbe(ctx, quoted, "opted", opt);

    const denied = try ctx.pi(common, .{ .mock = false, .input = enabled_probe });
    const denied_rows = try ctx.jsonLines(denied.stdout);
    try expect(denied_rows.len == 1 and !(try truth(denied_rows[0], "success")));
    try eql("DirectShellDisabled", try text(denied_rows[0], "error"));
    try expect(!denied_rows[0].object.contains("data"));
    const tool_denied = try std.mem.concat(ctx.a, []const u8, &.{ common, &.{ "--rpc-shell", "--no-tools" } });
    const filtered = try ctx.pi(tool_denied, .{ .mock = false, .input = enabled_probe });
    const filtered_rows = try ctx.jsonLines(filtered.stdout);
    try expect(filtered_rows.len == 1 and !(try truth(filtered_rows[0], "success")));
    try eql("DirectShellDisabled", try text(filtered_rows[0], "error"));

    const original = try shellModelEnvironmentProbe(ctx, quoted, "legacy", "");
    const explicit_false = try shellModelEnvironmentProbe(ctx, quoted, "legacy", ",\"includeModelEnvironment\":false");
    const batch = try std.mem.concat(ctx.a, u8, &.{
        original,
        enabled_probe,
        explicit_false,
        try shellModelEnvironmentProbe(ctx, quoted, "no-exclusion", ",\"includeModelEnvironment\":true"),
        try shellModelEnvironmentProbe(ctx, quoted, "retained", ",\"includeModelEnvironment\":true,\"excludeFromContext\":false"),
        try shellModelEnvironmentProbe(ctx, quoted, "malformed", ",\"includeModelEnvironment\":null,\"excludeFromContext\":true"),
        "{\"id\":\"unlisted-selection\",\"type\":\"set_model\",\"provider\":\"openai\",\"modelId\":\"fictional-unlisted-model\"}\n",
        try shellModelEnvironmentProbe(ctx, quoted, "unlisted", opt),
        original,
    });
    const serial = try ctx.pi(shell_args, .{ .mock = false, .input = batch });
    try eql("", serial.stderr);
    const rows = try ctx.jsonLines(serial.stdout);
    const order = [_][]const u8{ "legacy", "opted", "legacy", "no-exclusion", "retained", "malformed", "unlisted-selection", "unlisted", "legacy" };
    try expect(rows.len == order.len);
    for (rows, order) |row, expected| {
        try eql("response", try text(row, "type"));
        try eql(expected, try text(row, "id"));
    }
    const inherited = "env-probe-fixture-parent-provider/fixture-parent-model/fixture-parent-level";
    try shellModelEnvironmentResult(rows[0], inherited);
    try shellModelEnvironmentResult(rows[1], "env-probe-openai/gpt-4o/off");
    try shellModelEnvironmentResult(rows[2], inherited);
    try shellModelEnvironmentResult(rows[8], inherited);
    try expect(try truth(rows[6], "success"));
    for ([_]usize{ 3, 4, 5, 7 }, [_][]const u8{
        "ShellModelEnvironmentRequiresExplicitExclusion", "ShellModelEnvironmentRequiresExplicitExclusion",
        "InvalidShellModelEnvironmentOption",             "DirectShellModelEnvironmentUnavailable",
    }) |i, reason| {
        try eql("bash", try text(rows[i], "command"));
        try expect(!try truth(rows[i], "success"));
        try eql(reason, try text(rows[i], "error"));
        try expect(!rows[i].object.contains("data"));
    }
    var raw = std.mem.splitScalar(u8, serial.stdout, '\n');
    var original_line: []const u8 = undefined;
    for (0..order.len) |i| {
        const line = raw.next() orelse return error.ExpectedLine;
        if (i == 0) original_line = line;
        if (i == 2 or i == 8) try eql(original_line, line);
    }

    const concurrent_args = try std.mem.concat(ctx.a, []const u8, &.{ shell_args, &.{"--rpc-async"} });
    const concurrent_input = try std.mem.concat(ctx.a, u8, &.{
        "{\"id\":\"model\",\"type\":\"set_model\",\"provider\":\"openai\",\"modelId\":\"gpt-4o-mini\"}\n",
        "{\"id\":\"level\",\"type\":\"set_thinking_level\",\"level\":\"high\"}\n",
        try shellModelEnvironmentProbe(ctx, quoted, "owned-worker", opt),
        "{\"id\":\"join\",\"type\":\"quit\"}\n",
    });
    const archived = try ctx.pi(concurrent_args, .{ .mock = false, .input = concurrent_input });
    try eql("", archived.stderr);
    const replies = try ctx.jsonLines(archived.stdout);
    try expect(replies.len == 4);
    for (replies, [_][]const u8{ "model", "level", "owned-worker", "join" }) |row, id| {
        try eql("response", try text(row, "type"));
        try eql(id, try text(row, "id"));
        try expect(try truth(row, "success"));
    }
    try shellModelEnvironmentResult(replies[2], "env-probe-openai/gpt-4o-mini/high");
    try eql("fixture-parent-provider", ctx.env.get("PI_PROVIDER").?);
    try eql("fixture-parent-model", ctx.env.get(inherited_model_key).?);
    try eql("fixture-parent-level", ctx.env.get("PI_REASONING_LEVEL").?);
    try eql(archive_bytes, try ctx.read(archive));
    try expect((try endpoint.finish()).len == 0);
    try expect((try ctx.sessionFiles()).len == 0);
}

fn observedRetryStopAndQueue(ctx: *Case) !void {
    try stopObservedRetry(ctx, false);
    try stopObservedRetry(ctx, true);
    try runWithRetryObservation(ctx, false, true, true);
}

fn stopObservedRetry(ctx: *Case, abort_prompt: bool) !void {
    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{
        .{ .status = 429, .body = "{}" },
        .{ .body = "{\"choices\":[{\"message\":{\"content\":\"must not reissue\"}}]}" },
    });
    defer fixture.destroy();
    var live: Live = undefined;
    try start(&live, ctx, url, &.{
        "--stream",         "--no-session", "--no-tools",       "--retries",            "1",
        "--retry-delay-ms", "10000",        "--pi-wire-deltas", "--rpc-settled-events", "--pi-retry-attempt-events",
    });
    defer live.release();
    try live.send(
        \\{"type":"prompt","id":"original","message":"fictional retry","settleRequestId":true}
        \\
    );
    try eql("started", try text(try Case.data(try response(&live, "prompt")), "disposition"));
    _ = try live.through("type", "auto_retry_start");

    try live.send(
        \\{"type":"prompt","id":"busy","message":"do not enqueue","streamingBehavior":"steer","settleRequestId":true}
        \\
    );
    const refused = try response(&live, "prompt");
    try eql("busy", try text(refused, "id"));
    try expect(!(try truth(refused, "success")));
    try eql("SettlementRequiresStartedPrompt", try text(refused, "error"));

    const cancel = if (abort_prompt) "abort" else "abort_retry";
    try send(&live, cancel, null);
    const canceled = try Case.data(try response(&live, cancel));
    try expect(try truth(canceled, if (abort_prompt) "abortRequested" else "cancelled"));
    live.closeInput();
    const result = try live.finish();
    try expect(result.term == .exited and result.term.exited == 0);
    try expect((try fixture.finish()).len == 1);

    const rows = try ctx.jsonLines(result.stdout);
    const ends = try ctx.pick(rows, "type", "agent_end");
    const stops = try ctx.pick(rows, "type", "auto_retry_end");
    const settlements = try ctx.pick(rows, "type", "agent_settled");
    const errors = try ctx.pick(rows, "type", "error");
    const error_name = if (abort_prompt) "Aborted" else "RetryCancelled";
    try expect((try ctx.pick(rows, "type", "agent_start")).len == 1);
    try expect((try ctx.pick(rows, "type", "turn_start")).len == 1);
    try expect((try ctx.pick(rows, "type", "turn_end")).len == 1);
    try expect(ends.len == 1 and stops.len == 1 and settlements.len == 1 and errors.len == 1);
    try expect(try truth(ends[0], "willRetry"));
    try expect(!(try truth(stops[0], "success")));
    try eql(error_name, try text(stops[0], "finalError"));
    try eql(error_name, try text(errors[0], "error"));
    try expect((try truth(settlements[0], "aborted")) == abort_prompt);
    try eql("original", try text(settlements[0], "requestId"));
    var settled_after_retry = false;
    for (rows) |row| {
        const kind = try text(row, "type");
        if (Case.eql(kind, "auto_retry_end")) settled_after_retry = true;
        if (Case.eql(kind, "agent_settled")) try expect(settled_after_retry);
    }
}

const LaterQueueOutcome = enum { recovered, cancel_retry, abort_prompt };

const LaterQueueWait = enum {
    setup,
    start_ack,
    first_update,
    follow_up_ack,
    pending_state,
    retry_admission,
    backoff_state,
    refused_prompt_ack,
    control_pair,
    settlement,
    quit_ack,
    child_drain,
    endpoint_finish,
};

const LaterQueueProgress = struct {
    phase: LaterQueueWait = .setup,
    ack_seen: bool = false,
    early_settlement_seen: bool = false,
    settlement_seen: bool = false,
};

fn observedLaterQueueRetry(ctx: *Case) !void {
    try expectLaterQueueControlOrders(ctx);
    for ([_]LaterQueueOutcome{ .recovered, .cancel_retry, .abort_prompt }) |outcome| {
        var progress: LaterQueueProgress = .{};
        runObservedLaterQueueRetry(ctx, outcome, &progress) catch |err| {
            if (err == error.Timeout) {
                std.debug.print("later queue retry timeout: outcome={s} phase={s} ack_seen={} early_settlement_seen={} settlement_seen={}\n", .{
                    @tagName(outcome),
                    @tagName(progress.phase),
                    progress.ack_seen,
                    progress.early_settlement_seen,
                    progress.settlement_seen,
                });
            }
            return err;
        };
    }
}

const LaterQueueControlPair = struct {
    ack: ?Json = null,
    settlement: ?Json = null,

    fn complete(pair: *const LaterQueueControlPair) bool {
        return pair.ack != null and pair.settlement != null;
    }

    fn observe(pair: *LaterQueueControlPair, row: Json, command: []const u8, ack_field: []const u8) !void {
        const kind = try text(row, "type");
        if (Case.eql(kind, "agent_settled")) {
            try expect(pair.settlement == null);
            pair.settlement = row;
        } else if (Case.eql(kind, "response") and Case.eql(command, try text(row, "command"))) {
            try expect(pair.ack == null);
            try eql(command, try text(row, "id"));
            try expect(try truth(try Case.data(row), ack_field));
            pair.ack = row;
        }
    }
};

fn laterQueueControlPair(live: *Live, command: []const u8, ack_field: []const u8, progress: *LaterQueueProgress) !LaterQueueControlPair {
    var pair: LaterQueueControlPair = .{};
    while (!pair.complete()) {
        const row = (try live.row()) orelse return if (pair.ack != null) error.ExpectedLiveEvent else error.ResponseMissing;
        const had_settlement = pair.settlement != null;
        try pair.observe(row, command, ack_field);
        if (!had_settlement and pair.settlement != null) {
            progress.early_settlement_seen = pair.ack == null;
            progress.settlement_seen = true;
        }
        progress.ack_seen = pair.ack != null;
    }
    return pair;
}

fn expectLaterQueueControlOrders(ctx: *Case) !void {
    const cases_to_check = [_]struct {
        command: []const u8,
        ack_field: []const u8,
        ack: []const u8,
        settlement: []const u8,
    }{
        .{
            .command = "abort_retry",
            .ack_field = "cancelled",
            .ack = "{\"type\":\"response\",\"command\":\"abort_retry\",\"id\":\"abort_retry\",\"success\":true,\"data\":{\"cancelled\":true}}",
            .settlement = "{\"type\":\"agent_settled\",\"aborted\":false,\"requestId\":\"queue-root\"}",
        },
        .{
            .command = "abort",
            .ack_field = "abortRequested",
            .ack = "{\"type\":\"response\",\"command\":\"abort\",\"id\":\"abort\",\"success\":true,\"data\":{\"abortRequested\":true}}",
            .settlement = "{\"type\":\"agent_settled\",\"aborted\":true,\"requestId\":\"queue-root\"}",
        },
    };
    const in_between = try ctx.parse("{\"type\":\"auto_retry_end\",\"success\":false}");
    for (cases_to_check) |spec| {
        const ack = try ctx.parse(spec.ack);
        const expected_settlement = try ctx.parse(spec.settlement);
        for ([_][2]Json{ .{ ack, expected_settlement }, .{ expected_settlement, ack } }) |order| {
            var pair: LaterQueueControlPair = .{};
            try pair.observe(order[0], spec.command, spec.ack_field);
            try expect(!pair.complete());
            try pair.observe(in_between, spec.command, spec.ack_field);
            try expect(!pair.complete());
            try pair.observe(order[1], spec.command, spec.ack_field);
            try expect(pair.complete());
            try expect(Case.jsonEqual(ack, pair.ack.?));
            try expect(Case.jsonEqual(expected_settlement, pair.settlement.?));
        }
    }
}

fn runObservedLaterQueueRetry(ctx: *Case, outcome: LaterQueueOutcome, progress: *LaterQueueProgress) !void {
    const lead = "data: {\"choices\":[{\"delta\":{\"content\":\"owned first\"}}]}\n\n";
    const tail = "data: {\"choices\":[{\"delta\":{\"content\":\" answer\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
    const queued = "data: {\"choices\":[{\"delta\":{\"content\":\"owned queued answer\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
    var gate: Endpoint.Gate = .{};
    var endpoint: Endpoint = undefined;
    const url = try endpoint.create(ctx, &.{
        .{ .content_type = "text/event-stream", .body = lead, .wait_gate = &gate, .gate_ms = 8000, .after_gate = tail },
        .{ .status = 429, .body = "{}" },
        complete(queued),
    });
    defer endpoint.destroy();
    var live: Live = undefined;
    try start(&live, ctx, url, &.{
        "--stream",                      "--no-session",                               "--no-tools",       "--retries",            "1",
        "--retry-delay-ms",              if (outcome == .recovered) "10" else "10000", "--pi-wire-deltas", "--rpc-settled-events", "--pi-retry-attempt-events",
        "--pi-all-request-retry-events",
    });
    defer live.release();
    defer gate.release();
    progress.phase = .start_ack;
    try live.send("{\"type\":\"prompt\",\"id\":\"queue-root\",\"message\":\"owned root input\",\"settleRequestId\":true}\n");
    try eql("started", try text(try Case.data(try response(&live, "prompt")), "disposition"));
    progress.phase = .first_update;
    _ = try live.through("type", "message_update");
    progress.phase = .follow_up_ack;
    try send(&live, "follow_up", ",\"message\":\"owned queued input\"");
    try eql("queued", try text(try Case.data(try response(&live, "follow_up")), "disposition"));
    progress.phase = .pending_state;
    try send(&live, "get_state", null);
    const pending = try Case.data(try response(&live, "get_state"));
    try expect(try num(pending, "pendingMessageCount") == 1);
    try expect(!(try truth(pending, "isRetrying")));
    gate.release();

    progress.phase = .retry_admission;
    const admission = try live.through("type", "auto_retry_start");
    try eql("ProviderRateLimited", try text(admission, "errorMessage"));
    try expect(try num(admission, "attempt") == 1);
    const settlement_row = if (outcome != .recovered) blk: {
        progress.phase = .backoff_state;
        try send(&live, "get_state", null);
        const backoff = try Case.data(try response(&live, "get_state"));
        try expect(try num(backoff, "pendingMessageCount") == 0);
        try expect(try truth(backoff, "isRetrying"));
        progress.phase = .refused_prompt_ack;
        try live.send("{\"type\":\"prompt\",\"id\":\"queue-refused\",\"message\":\"never send\",\"streamingBehavior\":\"steer\",\"settleRequestId\":true}\n");
        const refusal = try response(&live, "prompt");
        try eql("queue-refused", try text(refusal, "id"));
        try eql("SettlementRequiresStartedPrompt", try text(refusal, "error"));
        const cancel = if (outcome == .abort_prompt) "abort" else "abort_retry";
        progress.phase = .control_pair;
        try send(&live, cancel, null);
        const ack_field = if (outcome == .abort_prompt) "abortRequested" else "cancelled";
        const pair = try laterQueueControlPair(&live, cancel, ack_field, progress);
        break :blk pair.settlement.?;
    } else blk: {
        progress.phase = .settlement;
        break :blk try live.through("type", "agent_settled");
    };
    progress.settlement_seen = true;
    try eql("queue-root", try text(settlement_row, "requestId"));
    try expect((try truth(settlement_row, "aborted")) == (outcome == .abort_prompt));
    try expect(settlement_row == .object and settlement_row.object.count() == 3);

    progress.phase = .quit_ack;
    try send(&live, "quit", null);
    _ = try response(&live, "quit");
    progress.phase = .child_drain;
    const result = try live.finish();
    try expect(result.term == .exited and result.term.exited == 0);
    try eql("", result.stderr);
    try expect(!gate.expired.load(.acquire));

    progress.phase = .endpoint_finish;
    const requests = try endpoint.finish();
    try expect(requests.len == @as(usize, if (outcome == .recovered) 3 else 2));
    const request_messages = try field(requests[1].body, "messages");
    try expect(request_messages == .array and request_messages.array.items.len >= 3);
    const last = request_messages.array.items.len - 1;
    try eql("owned queued input", try text(request_messages.array.items[last], "content"));
    if (outcome == .recovered) {
        try expect(Case.jsonEqual(request_messages, try field(requests[2].body, "messages")));
    }

    const rows = try ctx.jsonLines(result.stdout);
    const stream = @import("stream_cases.zig");
    const prefix = [_][]const u8{
        "agent_start", "turn_start", "turn_end", "turn_start", "turn_end", "agent_end", "auto_retry_start",
    };
    if (outcome == .recovered) {
        try stream.expectRetryLifecycle(rows, &(prefix ++ [_][]const u8{
            "agent_start", "turn_start", "auto_retry_end", "turn_end", "agent_end", "agent_settled",
        }));
        const agent_ends = try ctx.pick(rows, "type", "agent_end");
        try expect(!(try truth(agent_ends[1], "willRetry")));
        const later = try field(agent_ends[1], "messages");
        try expect(later == .array and later.array.items.len == 1);
        const content = try field(later.array.items[0], "content");
        try eql("owned queued answer", try text(try Case.at(content, 0), "text"));
    } else {
        try stream.expectRetryLifecycle(rows, &(prefix ++ [_][]const u8{ "auto_retry_end", "error", "agent_settled" }));
        const failure = if (outcome == .abort_prompt) "Aborted" else "RetryCancelled";
        const retries = try ctx.pick(rows, "type", "auto_retry_end");
        try expect(!(try truth(retries[0], "success")));
        try eql(failure, try text(retries[0], "finalError"));
        const errors = try ctx.pick(rows, "type", "error");
        try eql(failure, try text(errors[0], "error"));
    }
    const agent_ends = try ctx.pick(rows, "type", "agent_end");
    try expect(try truth(agent_ends[0], "willRetry"));
    const before_retry = try field(agent_ends[0], "messages");
    try expect(before_retry == .array and before_retry.array.items.len == 3);
    const queued_input = try field(before_retry.array.items[2], "content");
    try eql("owned queued input", try text(try Case.at(queued_input, 0), "text"));
    try expect(!(try ctx.exists("sessions")));
}

fn stopRetry(ctx: *Case) !void {
    return stopRetryWithSettlement(ctx, false);
}

fn retrySettlement(ctx: *Case) !void {
    return stopRetryWithSettlement(ctx, true);
}

fn stopRetryWithSettlement(ctx: *Case, settled: bool) !void {
    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{
        .{ .status = 429, .body = "{}" },
        .{ .body = "{\"choices\":[{\"message\":{\"content\":\"unexpected\"}}]}" },
    });
    defer fixture.destroy();
    var live: Live = undefined;
    const flags: []const []const u8 = if (settled)
        &.{ "--retry-delay-ms", "10000", "--no-session", "--rpc-settled-events" }
    else
        &.{ "--retry-delay-ms", "10000", "--no-session" };
    try start(&live, ctx, url, flags);
    defer live.release();
    try live.send("{\"type\":\"set_auto_retry\",\"enabled\":true}\n{\"type\":\"prompt\",\"message\":\"test\"}\n");
    _ = try live.through("type", "auto_retry_start");
    try live.send("{\"type\":\"get_state\"}\n{\"type\":\"abort_retry\"}\n");
    live.closeInput();
    const state = try Case.data(try response(&live, "get_state"));
    try expect(try truth(state, "isRetrying") and try truth(state, "autoRetryEnabled"));
    const canceled = try Case.data(try response(&live, "abort_retry"));
    try expect(try truth(canceled, "cancelled"));
    const result = try live.finish();
    try expect(result.term == .exited and result.term.exited == 0);
    try Case.absent(result.stderr, "leaked");
    const rows = try ctx.jsonLines(result.stdout);
    const ends = try ctx.pick(rows, "type", "agent_end");
    const settlements = try ctx.pick(rows, "type", "agent_settled");
    try expect(settlements.len == @as(usize, if (settled) 1 else 0));
    if (settled) try expect(!try truth(settlements[0], "aborted"));
    try expect(ends.len == 1);
    try eql("RetryCancelled", try text(ends[0], "error"));
    try expect((try fixture.finish()).len == 1);
}

fn nextQueueReloadReply(live: *Live, command: []const u8, failure: ?[]const u8) !Json {
    const row = (try live.row()) orelse return error.ResponseMissing;
    try eql("response", try text(row, "type"));
    try eql(command, try text(row, "id"));
    try eql(command, try text(row, "command"));
    try expect((try truth(row, "success")) == (failure == null));
    if (failure) |why| {
        try eql(why, try text(row, "error"));
        try expect(!row.object.contains("data"));
    }
    return row;
}

fn checkReloadModes(live: *Live, expected_steering: []const u8, follow_up: []const u8, pending_count: i64) !void {
    try send(live, "get_state", null);
    const data = try Case.data(try nextQueueReloadReply(live, "get_state", null));
    try eql(expected_steering, try text(data, "steeringMode"));
    try eql(follow_up, try text(data, "followUpMode"));
    try expect(try num(data, "pendingMessageCount") == pending_count);
}

fn reloadOwnerQueueModes(ctx: *Case) !void {
    const profile_path = "agent/settings.json";
    const opt_in = ",\"applyQueueModes\":true";
    try ctx.answers(&.{});
    try expect(!try ctx.exists(profile_path));
    try ctx.write(".pi/settings.json", "{\"steeringMode\":\"one-at-a-time\",\"followUpMode\":\"one-at-a-time\"}");
    var live: Live = undefined;
    try live.open(ctx, &.{ "--mode", "rpc", "--approve", "--no-session", "--no-tools", "--no-mcp", "--rpc-queue-events" }, true, 15_000);
    defer live.release();

    try send(&live, "reload", opt_in);
    _ = try nextQueueReloadReply(&live, "reload", "QueueModesProfileUnavailable");
    try checkReloadModes(&live, "one-at-a-time", "one-at-a-time", 0);

    const valid = "{\"queueMode\":\"all\",\"followUpMode\":\"all\"}";
    try ctx.write(profile_path, valid);
    try send(&live, "reload", null);
    const ordinary = try nextQueueReloadReply(&live, "reload", null);
    try send(&live, "reload", ",\"applyQueueModes\":false");
    try expect(Case.jsonEqual(ordinary, try nextQueueReloadReply(&live, "reload", null)));
    try checkReloadModes(&live, "one-at-a-time", "one-at-a-time", 0);

    try send(&live, "reload", opt_in);
    try expect(Case.jsonEqual(ordinary, try nextQueueReloadReply(&live, "reload", null)));
    try checkReloadModes(&live, "all", "all", 0);

    try ctx.write(profile_path, "{\"steeringMode\":\"one-at-a-time\",\"followUpMode\":\"invalid\"}");
    try send(&live, "reload", opt_in);
    _ = try nextQueueReloadReply(&live, "reload", "InvalidQueueMode");
    try checkReloadModes(&live, "all", "all", 0);

    const pending_settings = "{\"steeringMode\":\"one-at-a-time\",\"followUpMode\":\"one-at-a-time\"}";
    try ctx.write(profile_path, pending_settings);
    try send(&live, "steer", ",\"message\":\"owned pending control\"");
    const changed = (try live.row()) orelse return error.ExpectedLiveEvent;
    try eql("queue_update", try text(changed, "type"));
    _ = try nextQueueReloadReply(&live, "steer", null);
    try send(&live, "reload", opt_in);
    _ = try nextQueueReloadReply(&live, "reload", "PendingMessages");
    try checkReloadModes(&live, "all", "all", 1);

    const terminal = try live.finish();
    try expect(terminal.term == .exited and terminal.term.exited == 0);
    try eql("", terminal.stderr);
    const rows = try ctx.jsonLines(terminal.stdout);
    try expect(rows.len == 13);
    try eql(pending_settings, try ctx.read(profile_path));
    try expect((try ctx.sessionFiles()).len == 0);
}
