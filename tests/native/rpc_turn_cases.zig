//! RPC turn receipts through tool denial, retry, and failure recovery.
const std = @import("std");
const Case = @import("case.zig");
const Json = Case.Json;
const find = @import("stream_cases.zig").index;
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const text = Case.text;
const field = Case.field;
const num = Case.number;
const truth = Case.truth;
const at = Case.at;
const msg = "{\"type\":\"prompt\",\"message\":\"read a file\"}\n{\"type\":\"get_messages\"}\n";

pub const cases = .{
    .{ "test_rpc_following_tool_turn_opens_before_retry_or_rejection", following },
    .{ "test_typed_rpc_turns_and_tree", typed },
    .{ "test_opt_in_settlement_covers_offline_retry_queue_sequence_failure_and_legacy", settled },
};

fn checkSettled(ctx: *Case, rows: []const Json, expected: usize) !void {
    try expect((try ctx.pick(rows, "type", "agent_start")).len == expected);
    try expect((try ctx.pick(rows, "type", "agent_end")).len == expected);
    try expect((try ctx.pick(rows, "type", "agent_settled")).len == expected);
    for (rows, 0..) |row, i| {
        if (!Case.eql(try text(row, "type"), "agent_end")) continue;
        try expect(!(try truth(row, "willRetry")) and i + 1 < rows.len);
        try ctx.expectJson("{\"type\":\"agent_settled\",\"aborted\":false}", rows[i + 1]);
    }
}

fn settled(ctx: *Case) !void {
    const ask = "{\"type\":\"prompt\",\"message\":\"hello\"}\n";
    const queue = "{\"type\":\"follow_up\",\"message\":\"next\"}\n";
    const flags = [_][]const u8{ "--agent-settled", "--no-tools", "--no-session" };
    const legacy = try ctx.rpc(ask, &.{"--no-session"});
    const end = legacy[legacy.len - 1];
    try eql("agent_end", try text(end, "type"));
    try expect(!end.object.contains("willRetry"));
    try expect((try ctx.pick(legacy, "type", "agent_settled")).len == 0);

    const queued = try ctx.rpc(queue ++ ask, &flags);
    try checkSettled(ctx, queued, 1);
    try expect((try ctx.pick(queued, "type", "turn_end")).len == 2);
    const declined = try ctx.rpc("{\"type\":\"prompt\",\"message\":\"\"}\n", &flags);
    try checkSettled(ctx, declined, 0);
    try expect(!(try truth(declined[0], "success")));

    const multi = flags ++ [_][]const u8{ "--mode", "json", "--event-format", "pi", "--prompt-sequence", "one", "two" };
    const sequence = try ctx.jsonLines((try ctx.pi(&multi, .{})).stdout);
    try checkSettled(ctx, sequence, 2);
    try eql("session", try text(sequence[0], "type"));
    try eql("agent_settled", try text(sequence[sequence.len - 1], "type"));
    const compact = try ctx.pi(&.{ "--mode", "json", "--agent-settled", "hello" }, .{ .success = false });
    try eql("", compact.stdout);
    try Case.contains(compact.stderr, "ExpectedPiEventMode");

    try ctx.write("answers.json", "[{\"failure\":\"rate_limit\"},{\"content\":\"recovered\"}]");
    const retried = try ctx.rpc(ask, &(flags ++ [_][]const u8{ "--retries", "1", "--retry-delay-ms", "10" }));
    try checkSettled(ctx, retried, 1);
    try expect((try ctx.pick(retried, "type", "auto_retry_end")).len == 1);
    try expect((try ctx.pick(retried, "type", "error")).len == 0);

    try ctx.write("answers.json", "[{\"failure\":\"unavailable\"}]");
    const failed = try ctx.rpc(ask, &flags);
    try checkSettled(ctx, failed, 1);
    try eql("ProviderUnavailable", try text(failed[failed.len - 2], "error"));
    const printed = try ctx.pi(&multi, .{ .success = false });
    const failed_print = try ctx.jsonLines(printed.stdout);
    try checkSettled(ctx, failed_print, 1);
    try eql("ProviderUnavailable", try text(failed_print[failed_print.len - 2], "error"));
}

fn following(ctx: *Case) !void {
    const first = "{\"content\":\"checking\",\"tool_calls\":[{\"id\":\"check\",\"name\":\"read\",\"arguments\":{\"path\":\"never-opened\"}}]}";
    for ([_]struct {
        extra: []const []const u8,
        suffix: []const u8,
        error_msg: ?[]const u8,
        turns: usize,
    }{
        .{ .extra = &.{}, .suffix = "", .error_msg = "MockExhausted", .turns = 2 },
        .{ .extra = &.{"--stream"}, .suffix = ",{\"failure\":\"unavailable\"}", .error_msg = "ProviderUnavailable", .turns = 2 },
        .{ .extra = &.{ "--retries", "1", "--retry-delay-ms", "10" }, .suffix = ",{\"failure\":\"rate_limit\"},{\"content\":\"done\"}", .error_msg = null, .turns = 2 },
        .{ .extra = &.{ "--max-turns", "1" }, .suffix = "", .error_msg = "TurnLimit", .turns = 1 },
    }) |scenario| {
        try ctx.write("answers.json", try std.mem.concat(ctx.a, u8, &.{ "[", first, scenario.suffix, "]" }));
        const flags = try std.mem.concat(ctx.a, []const u8, &.{ &.{ "--no-session", "--no-tools" }, scenario.extra });
        const events = try ctx.rpc(msg, flags);
        try expect((try ctx.pick(events, "type", "turn_start")).len == scenario.turns);
        try expect((try ctx.pick(events, "type", "turn_end")).len == scenario.turns);
        try expect((try ctx.pick(events, "type", "message_start")).len == (try ctx.pick(events, "type", "message_end")).len);
        const done = try ctx.pick(events, "type", "agent_end");
        try expect(done.len == 1 and done[0] == .object);
        const cause = done[0].object.get("error") orelse .null;
        if (scenario.error_msg) |wanted| try eql(wanted, try Case.jsonText(cause)) else try expect(cause == .null);
        const earlier = try find(events, 0, "turn_end");
        try eql("check", try text(try at(try field(events[earlier], "toolResults"), 0), "toolCallId"));
        if (scenario.turns == 2) {
            try expect(earlier + 2 < events.len);
            try eql("turn_start", try text(events[earlier + 1], "type"));
            const later = events[try find(events, earlier + 1, "turn_end")];
            try ctx.expectJson("[]", try field(later, "toolResults"));
            if (scenario.error_msg) |wanted| {
                const entry = try field(later, "message");
                try eql("error", try text(entry, "stopReason"));
                try eql(wanted, try text(entry, "errorMessage"));
            } else {
                try eql("auto_retry_start", try text(events[earlier + 2], "type"));
                try eql("stop", try text(try field(later, "message"), "stopReason"));
            }
        }
        const hist = try field(try Case.data(events[events.len - 1]), "messages");
        try expect(hist == .array and hist.array.items.len == @as(usize, if (scenario.error_msg == null) 4 else 3));
        try eql("check", try text(hist.array.items[2], "toolCallId"));
    }
}

fn typed(ctx: *Case) !void {
    try ctx.answersValue(.{
        .{ .content = "", .usage = .{ .input = 5, .output = 2 }, .tool_calls = .{.{
            .name = "write",
            .id = "blocked",
            .arguments = "{\"path\":\"never.txt\",\"content\":\"no\"}",
        }} },
        .{ .content = "tool disabled", .usage = .{ .input = 9, .output = 4 } },
    });
    const frames = try ctx.rpc(
        \\{"type":"prompt","message":"hello","id":"run"}
        \\{"type":"get_state","id":2}
        \\{"type":"get_last_assistant_text"}
        \\{"type":"get_session_stats"}
        \\{"type":"get_tree"}
        \\{"type":"get_messages"}
        \\{"type":"get_entries","since":"m2"}
        \\{"type":"get_fork_messages"}
        \\{"type":"get_entries","since":"missing"}
        \\{"type":"new_session"}
        \\{"type":"get_last_assistant_text","id":"last"}
        \\
    , &.{ "--no-session", "--no-tools" });
    try expect(frames.len > 1);
    try ctx.expectJson("{\"type\":\"response\",\"command\":\"prompt\",\"id\":\"run\",\"success\":true,\"data\":{\"disposition\":\"started\"}}", frames[0]);
    var events: std.ArrayList(Json) = .empty;
    for (frames) |row| if (!Case.eql(try text(row, "type"), "response")) try events.append(ctx.a, row);
    try expect(events.items.len > 0);
    try eql("agent_start", try text(events.items[0], "type"));
    try expect((try ctx.pick(events.items, "type", "turn_end")).len == 2);
    const tools = try ctx.pick(events.items, "type", "tool_execution_end");
    try expect(tools.len == 1 and try truth(tools[0], "isError"));
    const end = events.items[events.items.len - 1];
    try eql("agent_end", try text(end, "type"));
    try expect(!(try ctx.exists("never.txt")));

    const r = try ctx.pick(frames, "type", "response");
    try expect(r.len == 11);
    try expect(try num(r[1], "id") == 2);
    const state = try Case.data(r[1]);
    try expect(try num(state, "messageCount") == 4);
    try expect(state == .object and state.object.get("sessionFile") == null);
    try eql("tool disabled", try text(try Case.data(r[2]), "text"));
    const stats = try Case.data(r[3]);
    try expect(try num(try field(stats, "tokens"), "total") == 20);
    try expect(try truth(stats, "usageComplete"));
    try expect(try num(stats, "toolResults") == 1);
    try expect(try field(stats, "cost") == .null);
    const tree = try field(try Case.data(r[4]), "tree");
    try expect(tree == .array and tree.array.items.len == 1);
    const root = tree.array.items[0];
    try expect(try field(try field(root, "entry"), "parentId") == .null);
    try eql("m2", try text(try field(try at(try field(root, "children"), 0), "entry"), "id"));
    const messages = try field(try Case.data(r[5]), "messages");
    try expect(Case.jsonEqual(messages, try field(end, "messages")));
    const first_call = try at(try field(try at(messages, 1), "content"), 0);
    try eql("never.txt", try text(try field(first_call, "arguments"), "path"));
    try eql("toolResult", try text(try field(try at(try field(try Case.data(r[6]), "entries"), 0), "message"), "role"));
    try ctx.expectJson("[{\"entryId\":\"m1\",\"text\":\"hello\"}]", try field(try Case.data(r[7]), "messages"));
    try eql("UnknownEntry", try text(r[8], "error"));
    try expect(try field(try Case.data(r[r.len - 1]), "text") == .null);
}
