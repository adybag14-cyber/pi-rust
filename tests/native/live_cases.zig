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
    .{ "test_live_rpc_clear_queue_drains_both_queues_without_reissuing", clearRunningQueue },
    .{ "test_live_rpc_cooperative_abort", abort },
    .{ "test_live_rpc_settled_marks_complete_queue_or_abort_only_once", settlement },
    .{ "test_live_abort_retry_prevents_reissue", stopRetry },
    .{ "test_live_canceling_only_retry_reports_settlement_without_prompt_abort", retrySettlement },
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

fn run(ctx: *Case, cancel: bool, settled: bool) !void {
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
    try start(&live, ctx, url, flags);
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
