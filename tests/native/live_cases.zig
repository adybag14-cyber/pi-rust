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
    .{ "test_live_rpc_cooperative_abort", abort },
    .{ "test_live_abort_retry_prevents_reissue", stopRetry },
    .{ "test_live_cancelled_retry_emits_single_aborted_settlement", settleRetry },
};

fn steering(ctx: *Case) !void {
    return run(ctx, false);
}

fn abort(ctx: *Case) !void {
    return run(ctx, true);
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

fn run(ctx: *Case, cancel: bool) !void {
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
    try start(&live, ctx, url, &.{ "--stream", "--session", "live.jsonl", "--no-tools" });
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
    try retryCancellation(ctx, false);
}

fn settleRetry(ctx: *Case) !void {
    try retryCancellation(ctx, true);
}

fn retryCancellation(ctx: *Case, settlement: bool) !void {
    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{
        .{ .status = 429, .body = "{}" },
        .{ .body = "{\"choices\":[{\"message\":{\"content\":\"unexpected\"}}]}" },
    });
    defer fixture.destroy();
    var live: Live = undefined;
    const base = [_][]const u8{ "--retry-delay-ms", "10000", "--no-session" };
    try start(&live, ctx, url, if (settlement) &(base ++ [_][]const u8{"--agent-settled"}) else &base);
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
    const ends = try ctx.pick(try ctx.jsonLines(result.stdout), "type", "agent_end");
    try expect(ends.len == 1);
    try eql("RetryCancelled", try text(ends[0], "error"));
    const rows = try ctx.jsonLines(result.stdout);
    const terminal = try ctx.pick(rows, "type", "agent_settled");
    if (settlement) {
        try expect(terminal.len == 1);
        try expect(!(try truth(ends[0], "willRetry")));
        try ctx.expectJson("{\"type\":\"agent_settled\",\"aborted\":true}", terminal[0]);
        for (rows, 0..) |row, i| {
            if (!Case.eql(try text(row, "type"), "agent_end")) continue;
            try expect(i + 1 < rows.len);
            try eql("agent_settled", try text(rows[i + 1], "type"));
        }
    } else try expect(terminal.len == 0);
    try expect((try fixture.finish()).len == 1);
}
