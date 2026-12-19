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
    .{ "test_rpc_compacts_a_complete_tool_batch_without_extra_requests", compactCompletedBatch },
    .{ "test_rpc_following_tool_turn_opens_before_retry_or_rejection", following },
    .{ "test_typed_rpc_turns_and_tree", typed },
    .{ "test_rpc_settled_is_opted_in_and_only_replies_to_started_prompts", settledBlocking },
    .{ "test_rpc_queue_events_publish_ordered_text_snapshots_on_mutations_only", queueChanges },
};

fn expectQueue(frame: Json, steer: []const []const u8, follow: []const []const u8) !void {
    try expect(frame == .object and frame.object.count() == 3);
    try eql("queue_update", try text(frame, "type"));
    const left = try field(frame, "steering");
    const right = try field(frame, "followUp");
    try expect(left == .array and right == .array);
    try expect(left.array.items.len == steer.len and right.array.items.len == follow.len);
    for (left.array.items, steer) |value, expected| {
        try expect(value == .string);
        try eql(expected, value.string);
    }
    for (right.array.items, follow) |value, expected| {
        try expect(value == .string);
        try eql(expected, value.string);
    }
}

fn queueChanges(ctx: *Case) !void {
    try ctx.answers(&.{ "base fixture reply", "drained fixture reply" });
    const input =
        \\{"id":"s","type":"steer","message":"first pending"}
        \\{"id":"f","type":"follow_up","message":"last pending"}
        \\{"id":"peek","type":"get_queue"}
        \\{"id":"drop","type":"clear_queue"}
        \\{"id":"empty","type":"clear_queue"}
        \\{"id":"tail","type":"follow_up","message":"deliver after current input"}
        \\{"id":"run","type":"prompt","message":"ordinary fixture"}
        \\{"id":"read","type":"get_queue"}
        \\
    ;
    const baseline = try ctx.rpc(input, &.{});
    try expect((try ctx.pick(baseline, "type", "queue_update")).len == 0);
    const frames = try ctx.rpc(input, &.{ "--rpc-queue-events", "--rpc-settled-events" });
    const notices = try ctx.pick(frames, "type", "queue_update");
    try expect(notices.len == 5);
    try expectQueue(notices[0], &.{"first pending"}, &.{});
    try expectQueue(notices[1], &.{"first pending"}, &.{"last pending"});
    try expectQueue(notices[2], &.{}, &.{});
    try expectQueue(notices[3], &.{}, &.{"deliver after current input"});
    try expectQueue(notices[4], &.{}, &.{});
    const clear = try ctx.pick(frames, "id", "drop");
    try expect(clear.len == 1);
    const clear_data = try Case.data(clear[0]);
    try eql("first pending", (try at(try field(clear_data, "steering"), 0)).string);
    try eql("last pending", (try at(try field(clear_data, "followUp"), 0)).string);
    const end = try ctx.pick(frames, "type", "agent_settled");
    try expect(end.len == 1 and !(try truth(end[0], "aborted")));
}

fn settledBlocking(ctx: *Case) !void {
    try ctx.answers(&.{"bounded offline reply"});
    const req =
        \\{"type":"get_state"}
        \\{"type":"prompt","message":5}
        \\{"type":"prompt","message":"ordinary local fixture"}
        \\
    ;
    for ([_]bool{ false, true }) |enabled| {
        const out = try ctx.rpc(req, if (enabled) &.{"--rpc-settled-events"} else &.{});
        const finished = try ctx.pick(out, "type", "agent_end");
        const settled = try ctx.pick(out, "type", "agent_settled");
        try std.testing.expectEqual(@as(usize, 1), finished.len);
        try std.testing.expectEqual(@as(usize, if (enabled) 1 else 0), settled.len);
        if (enabled) {
            try std.testing.expect(Case.eql(try Case.text(out[out.len - 2], "type"), "agent_end"));
            try std.testing.expect(Case.eql(try Case.text(out[out.len - 1], "type"), "agent_settled"));
            try std.testing.expect(!(try Case.truth(settled[0], "aborted")));
            try std.testing.expect(settled[0] == .object and settled[0].object.count() == 2);
        }
    }
}

fn compactCompletedBatch(ctx: *Case) !void {
    try ctx.write("agent/settings.json", "{\"compaction\":{\"reserveTokens\":128,\"keepRecentTokens\":32}}");
    try ctx.write("alpha.txt", "first-receipt\n" ++ ("a" ** 1850));
    try ctx.write("beta.txt", "second-receipt\n" ++ ("b" ** 1850));
    const header = try std.json.Stringify.valueAlloc(ctx.a, .{ .type = "header", .id = "midrun", .cwd = ctx.root }, .{});
    const prior = "\n{\"type\":\"message\",\"id\":\"m1\",\"parentId\":null,\"role\":\"user\",\"content\":\"historical " ++ ("x" ** 1400) ++
        "\"}\n{\"type\":\"message\",\"id\":\"m2\",\"parentId\":\"m1\",\"role\":\"assistant\",\"content\":\"past answer\"}\n";
    const history = try std.mem.concat(ctx.a, u8, &.{ header, prior });
    const first =
        \\{"content":"reading both","usage":{"input":1200,"output":16},"tool_calls":[{"name":"read","id":"read-a","arguments":{"path":"alpha.txt"}},{"name":"read","id":"read-b","arguments":{"path":"beta.txt"}}]}
    ;
    const common: []const []const u8 = &.{ "--tools", "read", "--context-window", "1500", "--system-prompt", "fixture system", "--session", "midrun.jsonl" };
    for ([_]enum { compact, disabled, final_tool_batch }{ .compact, .disabled, .final_tool_batch }) |scenario| {
        try ctx.write("midrun.jsonl", history);
        const tail = switch (scenario) {
            .compact =>
            \\,{"content":"next response","usage":{"input":51,"output":7},"expect":{"message_count":6,"roles":["user","assistant","tool","tool"],"last_contains":"second-receipt","last_tool_call_id":"read-b"}}
            ,
            .disabled =>
            \\,{"content":"next response","usage":{"input":51,"output":7},"expect":{"message_count":7,"roles":["user","assistant","tool","tool"],"last_contains":"second-receipt","last_tool_call_id":"read-b"}}
            ,
            .final_tool_batch => "",
        };
        try ctx.write("answers.json", try std.mem.concat(ctx.a, u8, &.{ "[", first, tail, "]" }));
        const flags = try std.mem.concat(ctx.a, []const u8, &.{ common, switch (scenario) {
            .compact => &.{"--auto-compact"},
            .disabled => &.{"--no-auto-compact"},
            .final_tool_batch => &.{ "--auto-compact", "--max-turns", "1" },
        } });
        const frames = try ctx.rpc(
            \\{"type":"prompt","message":"read both"}
            \\{"type":"get_messages"}
            \\
        , flags);
        const results = try ctx.pick(frames, "type", "tool_execution_end");
        try expect(results.len == 2);
        try eql("read-a", try text(results[0], "toolCallId"));
        try eql("read-b", try text(results[1], "toolCallId"));
        try expect(!(try truth(results[0], "isError")) and !(try truth(results[1], "isError")));
        const compact_starts = try ctx.pick(frames, "type", "compaction_start");
        const compact_ends = try ctx.pick(frames, "type", "compaction_end");
        const starts = try ctx.pick(frames, "type", "turn_start");
        const turns = try ctx.pick(frames, "type", "turn_end");
        try expect(starts.len == turns.len and turns.len == @as(usize, if (scenario == .final_tool_batch) 1 else 2));
        try expect(compact_starts.len == compact_ends.len and compact_starts.len == @as(usize, if (scenario == .compact) 1 else 0));
        const complete = try ctx.pick(frames, "type", "agent_end");
        try expect(complete.len == 1);
        if (scenario == .final_tool_batch) {
            try eql("TurnLimit", try text(complete[0], "error"));
            continue;
        }
        try expect(complete[0].object.get("error") == null);
        const observed = (try field(complete[0], "messages")).array.items;
        try expect(observed.len == 5);
        try eql("read both", try text(try at(try field(observed[0], "content"), 0), "text"));
        try eql("read-a", try text(observed[2], "toolCallId"));
        try eql("read-b", try text(observed[3], "toolCallId"));
        try eql("next response", try text(try at(try field(observed[4], "content"), 0), "text"));
        if (scenario != .compact) continue;
        const boundary = try find(frames, 0, "turn_end");
        const start = try find(frames, boundary + 1, "compaction_start");
        const end = try find(frames, start + 1, "compaction_end");
        const next = try find(frames, end + 1, "turn_start");
        try expect(start == boundary + 1 and end == start + 1 and next == end + 1);
        try eql("threshold", try text(compact_starts[0], "reason"));
        try expect(!(try truth(compact_ends[0], "willRetry")));
        try expect(try num(try field(compact_ends[0], "result"), "activeMessages") == 5);
        const messages = try field(try Case.data(frames[frames.len - 1]), "messages");
        try expect(messages.array.items.len == 6);
        try Case.contains(try text(try at(try field(messages.array.items[0], "content"), 0), "text"), "Compacted conversation summary");
        // An independent process sees the same committed projection after
        // both original tool results and the final answer have settled.
        const reopened = try ctx.rpc("{\"type\":\"get_messages\"}\n", &.{ "--session", "midrun.jsonl" });
        try expect(reopened.len == 1 and Case.jsonEqual(messages, try field(try Case.data(reopened[0]), "messages")));
    }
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
