//! Exact streamed event boundaries and local mock transcript regressions.
const std = @import("std");
const Case = @import("case.zig");
const Endpoint = @import("loopback.zig");
const Live = @import("live.zig");
const Json = Case.Json;
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const expectEq = std.testing.expectEqual;
const text = Case.text;
const field = Case.field;
const at = Case.at;
const num = Case.number;
const truth = Case.truth;
const has = Case.contains;
const not = Case.absent;

pub const cases = .{
    .{ "test_pi_streaming_reconstructs_cumulative_partials_with_bounded_line_count", cumulative },
    .{ "test_streamed_multi_tool_blocks_follow_text_and_precede_execution", multi },
    .{ "test_opt_in_tool_deltas_are_validated_ordered_and_do_not_grant_execution", deltas },
    .{ "test_interrupted_loopback_tool_arguments_emit_neither_delta_nor_execution", interrupted },
    .{ "test_snapshot_budget_omits_tool_deltas_without_truncating_final_blocks", snapshots },
    .{ "test_scripted_stream_retries_only_before_first_delta", scriptedRetries },
    .{ "test_scripted_batch_is_validated_entirely_before_first_write", preflight },
    .{ "test_offline_script_checks_denied_tool_status_and_roles", scriptExpect },
    .{ "test_typed_json_lifecycle_and_streamed_message", lifecycle },
    .{ "test_pi_json_header_keeps_lifecycle_when_legacy_timestamp_is_unusable", legacyJsonHeaderTimestamp },
    .{ "test_pi_json_settles_each_started_prompt_after_its_agent_end", jsonSettled },
    .{ "test_pi_json_settles_a_started_failure_but_never_a_rejected_prompt", jsonSettledFailure },
    .{ "test_pi_wire_final_failure_reports_no_retry_in_rpc_and_json", finalFailureRetryShape },
    .{ "test_chat_output_cutoff_reports_only_explicit_text_length_without_success", chatOutputCutoff },
    .{ "test_pi_compact_text_lifecycle_marks_observed_segments_only", scopedTextLifecycles },
    .{ "test_compact_chat_cutoff_and_lifecycle_share_the_existing_close", compactCutoffLifecycle },
    .{ "test_pi_wire_observes_admitted_first_request_retry_in_rpc_and_json", retryAttemptWire },
    .{ "test_pi_wire_observes_admitted_later_tool_retry_in_rpc_and_json", laterToolRetryWire },
    .{ "test_chat_stream_releases_text_before_server_finishes", releasesEarly },
};

const request = "{\"type\":\"prompt\",\"message\":\"offline\"}\n";

fn typed(ctx: *Case, flags: []const []const u8) ![]const Json {
    const args = try std.mem.concat(ctx.a, []const u8, &.{ &.{ "--mode", "json", "--event-format", "pi", "--stream", "--no-session" }, flags, &.{"read"} });
    return ctx.jsonLines((try ctx.pi(args, .{})).stdout);
}

fn opts(ctx: *Case, url: []const u8, flags: []const []const u8) ![]const []const u8 {
    return std.mem.concat(ctx.a, []const u8, &.{ &.{ "--provider", "openai", "--base-url", url, "--api-key", "dummy" }, flags });
}

pub fn index(rows: []const Json, begin: usize, sought: []const u8) !usize {
    for (rows[begin..], begin..) |row, n| if (Case.eql(try text(row, "type"), sought)) return n;
    return error.NoEvent;
}

fn messagesFor(ctx: *Case, rows: []const Json, phase: []const u8, role: []const u8) ![]const Json {
    var list: std.ArrayList(Json) = .empty;
    for (rows) |row| {
        if (!Case.eql(try text(row, "type"), phase)) continue;
        const msg = try field(row, "message");
        if (Case.eql(try text(msg, "role"), role)) try list.append(ctx.a, msg);
    }
    return list.items;
}

fn framesBefore(ctx: *Case, rows: []const Json, before: usize, only_calls: bool) ![]const Json {
    const updates = try ctx.pick(rows[0..before], "type", "message_update");
    var frames: std.ArrayList(Json) = .empty;
    for (updates) |row| {
        const frame = try field(row, "assistantMessageEvent");
        const tag = try text(frame, "type");
        if (!only_calls or std.mem.startsWith(u8, tag, "toolcall_")) try frames.append(ctx.a, frame);
    }
    return frames.items;
}

fn firstText(message: Json) ![]const u8 {
    return text(try at(try field(message, "content"), 0), "text");
}

fn cumulative(ctx: *Case) !void {
    const lead = "\u{1f30d}";
    const regular = "chunk \u{03bb}\n";
    var chunks: [2002][]const u8 = @splat(regular);
    chunks[0] = lead;
    chunks[2001] = "end";
    const expected = try std.mem.concat(ctx.a, u8, &chunks);
    try ctx.answersValue(.{.{ .chunks = chunks, .usage = .{ .input = 10, .output = 8 } }});
    const rows = try typed(ctx, &.{});
    const updates = try ctx.pick(rows, "type", "message_update");
    const start = try messagesFor(ctx, rows, "message_start", "assistant");
    const end = try messagesFor(ctx, rows, "message_end", "assistant");
    try expect(updates.len >= 3 and updates.len < 100 and start.len == 1 and end.len == 1);
    try eql("pending", try text(start[0], "stopReason"));
    try eql("text_start", try text(try field(updates[0], "assistantMessageEvent"), "type"));
    try eql("", try firstText(try field(updates[0], "message")));
    const last = try field(updates[updates.len - 1], "assistantMessageEvent");
    try eql("text_end", try text(last, "type"));
    try eql(expected, try text(last, "content"));
    try eql("stop", try text(end[0], "stopReason"));
    for (updates) |updated| {
        const msg = try field(updated, "message");
        const e = try field(updated, "assistantMessageEvent");
        try eql("pending", try text(msg, "stopReason"));
        try expect(try num(e, "contentIndex") == 0);
        try expect(Case.jsonEqual(try field(e, "partial"), msg));
    }
    const middle = updates[1 .. updates.len - 1];
    try eql(chunks[0], try text(try field(middle[0], "assistantMessageEvent"), "delta"));
    var seen: std.ArrayList(u8) = .empty;
    for (middle) |updated| {
        const msg = try field(updated, "message");
        const e = try field(updated, "assistantMessageEvent");
        try eql("text_delta", try text(e, "type"));
        try seen.appendSlice(ctx.a, try text(e, "delta"));
        try expect(Case.jsonEqual(try field(e, "partial"), msg));
        try eql(seen.items, try firstText(msg));
        try expect(!try truth(msg, "piZigUsageKnown"));
        for ([_][]const u8{ "timestamp", "api", "provider", "model" }) |key| {
            try expect(Case.jsonEqual(try field(msg, key), try field(start[0], key)));
            try expect(Case.jsonEqual(try field(start[0], key), try field(end[0], key)));
        }
    }
    try eql(expected, seen.items);
    try eql(expected, try firstText(end[0]));
    try expect(try num(try field(end[0], "usage"), "totalTokens") == 18);
    try nonnegative(try field(end[0], "durationMs"));
}

fn nonnegative(value: Json) !void {
    try expect(switch (value) {
        .integer => value.integer >= 0,
        .float => value.float >= 0,
        else => false,
    });
}

fn multi(ctx: *Case) !void {
    try ctx.answersValue(.{
        .{ .chunks = .{ "check", "ing" }, .tool_calls = .{
            .{ .id = "x", .name = "ls", .arguments = "{}" },
            .{ .id = "y", .name = "read", .arguments = .{ .path = "unused.txt" } },
        } },
        .{ .content = "after" },
    });
    const rows = try typed(ctx, &.{"--no-tools"});
    const frames = try framesBefore(ctx, rows, try index(rows, 0, "tool_execution_start"), false);
    const tags = [_][]const u8{ "text_start", "text_delta", "text_delta", "text_end", "toolcall_start", "toolcall_end", "toolcall_start", "toolcall_end" };
    const indices = [_]i64{ 0, 0, 0, 0, 1, 1, 2, 2 };
    try expectEq(tags.len, frames.len);
    for (frames, tags, indices) |frame, tag, n| {
        try eql(tag, try text(frame, "type"));
        try expect(try num(frame, "contentIndex") == n);
        const state = try field(frame, "partial");
        try eql("pending", try text(state, "stopReason"));
        try expect(try Case.count(state, "content") == @as(usize, @intCast(n + 1)));
    }
    try eql("x", try text(try field(frames[5], "toolCall"), "id"));
    try eql("y", try text(try field(frames[7], "toolCall"), "id"));
    try eql("checking", try text(frames[3], "content"));
    const ends = try ctx.pick(rows, "type", "tool_execution_end");
    try expect(ends.len == 2);
    for (ends) |row| try expect(try truth(row, "isError"));
    try expect(!(try ctx.exists("unused.txt")));
}

fn deltas(ctx: *Case) !void {
    const payload = .{ .path = "not-written.txt", .content = "\u{03bb}\n\"quoted\"", .nested = .{ true, null, 3 } };
    const full = try ctx.parse(try std.json.Stringify.valueAlloc(ctx.a, payload, .{}));
    const empty = try ctx.parse("{}");
    for ([_]bool{ false, true }) |rpc| {
        try ctx.answersValue(.{
            .{ .chunks = .{ "read", "y" }, .tool_calls = .{
                .{ .id = "a", .name = "write", .arguments = payload },
                .{ .id = "b", .name = "ls", .arguments = "{}" },
            } },
            .{ .content = "end" },
        });
        const flags = &.{ "--no-tools", "--tool-call-deltas" };
        const rows = if (rpc)
            try ctx.rpc(request, &.{ "--no-tools", "--no-session", "--stream", "--tool-call-deltas" })
        else
            try typed(ctx, flags);
        const frames = try framesBefore(ctx, rows, try index(rows, 0, "tool_execution_start"), true);
        try expectEq(@as(usize, 6), frames.len);
        for ([_]Json{ full, empty }, 1..) |wanted, n| {
            const group = frames[(n - 1) * 3 .. n * 3];
            for (group, [_][]const u8{ "toolcall_start", "toolcall_delta", "toolcall_end" }) |frame, tag| {
                try eql(tag, try text(frame, "type"));
                try expect(try num(frame, "contentIndex") == @as(i64, @intCast(n)));
                const partial = try field(frame, "partial");
                try expect(try Case.count(partial, "content") == n + 1);
                try eql("pending", try text(partial, "stopReason"));
            }
            const began = try at(try field(try field(group[0], "partial"), "content"), n);
            const advanced = try at(try field(try field(group[1], "partial"), "content"), n);
            const complete = try field(group[2], "toolCall");
            try expect(Case.jsonEqual(empty, try field(began, "arguments")));
            try expect(Case.jsonEqual(wanted, try ctx.parse(try text(group[1], "delta"))));
            try expect(Case.jsonEqual(advanced, complete));
            try expect(Case.jsonEqual(wanted, try field(complete, "arguments")));
        }
        const earlier = try at(try field(try field(frames[3], "partial"), "content"), 1);
        try expect(Case.jsonEqual(full, try field(earlier, "arguments")));
        const starts = try ctx.pick(rows, "type", "tool_execution_start");
        const ends = try ctx.pick(rows, "type", "tool_execution_end");
        try expect(starts.len == 2 and ends.len == 2);
        for (starts, ends, [_]Json{ full, empty }) |start, end, wanted| {
            try expect(Case.jsonEqual(wanted, try field(start, "args")));
            try expect(try truth(end, "isError"));
        }
        try expect(!(try ctx.exists("not-written.txt")));
    }
    for ([_][]const []const u8{ &.{ "--mode", "rpc" }, &.{ "--mode", "json", "--stream" }, &.{"--stream"} }) |modes| {
        const options = try std.mem.concat(ctx.a, []const u8, &.{ &.{"--tool-call-deltas"}, modes });
        const failed = try ctx.pi(options, .{ .success = false });
        try has(failed.stderr, "ExpectedPiStream");
    }
}

fn interrupted(ctx: *Case) !void {
    const body =
        \\data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"incomplete","type":"function","function":{"name":"read","arguments":"{\"path\":\"unreleased-partial"}}]},"finish_reason":null}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{.{ .content_type = "text/event-stream", .body = body }});
    defer fixture.destroy();
    const output = try ctx.pi(try opts(ctx, url, &.{ "--stream", "--tool-call-deltas", "--mode", "rpc", "--no-tools", "--no-session" }), .{
        .mock = false,
        .input = "{\"type\":\"prompt\",\"message\":\"audit\"}\n",
    });
    const rows = try ctx.jsonLines(output.stdout);
    try not(output.stdout, "unreleased-partial");
    try not(output.stderr, "unreleased-partial");
    var errored = false;
    for (rows) |row| {
        const tag = try text(row, "type");
        try expect(!std.mem.startsWith(u8, tag, "tool_execution") and !Case.eql(tag, "message_update"));
        if (Case.eql(tag, "message_end")) {
            const message = try field(row, "message");
            if (message != .object) return error.ExpectedMessage;
            if (message.object.get("stopReason")) |reason| if (reason == .string and Case.eql(reason.string, "error")) {
                errored = true;
            };
        }
    }
    try expect(errored);
    try expect((try fixture.finish()).len == 1);
}

fn snapshots(ctx: *Case) !void {
    const Call = struct { id: []const u8, name: []const u8 = "read", arguments: struct { path: []const u8 } };
    var calls: [16]Call = undefined;
    for (&calls, 0..) |*call, n| call.* = .{ .id = try std.fmt.allocPrint(ctx.a, "x{d}", .{n}), .arguments = .{ .path = "\u{03bb}" ** 2100 } };
    try ctx.answersValue(.{ .{ .tool_calls = calls }, .{ .content = "done" } });
    const rows = try ctx.rpc(request, &.{ "--no-session", "--no-tools", "--stream", "--tool-call-deltas" });
    try expect((try framesBefore(ctx, rows, rows.len, true)).len == 0);
    const completed = try messagesFor(ctx, rows, "message_end", "assistant");
    try expect(completed.len > 0);
    const content = try field(completed[0], "content");
    try expect(content == .array and content.array.items.len == calls.len);
    for (content.array.items, calls) |row, call| try eql(call.id, try text(row, "id"));
    try ctx.expectJson(try std.json.Stringify.valueAlloc(ctx.a, calls[calls.len - 1].arguments, .{}), try field(content.array.items[calls.len - 1], "arguments"));
}

fn scriptedRetries(ctx: *Case) !void {
    try ctx.answersValue(.{ .{ .failure = "rate_limit" }, .{ .chunks = .{ "it ", "works \u{2605}" } } });
    const attempt = try ctx.pi(&.{ "--no-session", "--no-tools", "--stream", "--retries", "1", "--retry-delay-ms", "10", "-p", "retry" }, .{});
    try eql("it works \u{2605}", std.mem.trim(u8, attempt.stdout, " \t\r\n"));
    try has(attempt.stderr, "retry 1/1");
    try ctx.answersValue(.{
        .{ .chunks = .{"provisional"}, .failure = "unavailable", .tool_calls = .{.{ .id = "a", .name = "write", .arguments = .{ .path = "bad.txt", .content = "never" } }} },
        .{ .content = "must-not-retry" },
    });
    const response = try ctx.pi(&.{ "--session", "partial.jsonl", "--stream", "--retries", "2", "--retry-delay-ms", "10", "-p", "stop" }, .{ .success = false });
    try has(response.stderr, "ProviderUnavailable");
    try eql("provisional", response.stdout);
    try expect(!(try ctx.exists("bad.txt")));
    try expect(!(try ctx.exists("partial.jsonl")));
}

fn preflight(ctx: *Case) !void {
    const write = "{\"id\":\"a\",\"name\":\"write\",\"arguments\":{\"path\":\"bad.txt\",\"content\":\"never\"}}";
    const root = "[{\"tool_calls\":[" ++ write ++ "]},";
    inline for (.{
        "{\"tool_calls\":[" ++ write ++ "," ++ write ++ "]}",
        "{\"tool_calls\":[{\"id\":\"a\",\"name\":\"write\",\"arguments\":\"[]\"}]}",
        "{\"content\":\"x\",\"chunks\":[\"mismatch\"]}",
        "{\"expect\":{\"unknown\":\"x\"},\"content\":\"x\"}",
    }) |bad| {
        try ctx.write("answers.json", root ++ bad ++ "]");
        _ = try ctx.pi(&.{ "--no-session", "-p", "title?" }, .{ .success = false });
        try expect(!(try ctx.exists("bad.txt")));
    }
}

fn scriptExpect(ctx: *Case) !void {
    try ctx.write("answers.json",
        \\[{"expect":{"roles":["user"],"tools":[]},"tool_calls":[{"id":"c1","name":"write","arguments":{"path":"not.txt","content":"no"}}]},
        \\{"expect":{"roles":["assistant","tool"],"last_is_error":true,"last_tool_call_id":"c1","last_contains":"disabled","last_images":0},"chunks":["correct ","denial"]}]
    );
    const result = try ctx.pi(&.{ "-p", "--no-tools", "--no-session", "test" }, .{});
    try eql("correct denial", std.mem.trim(u8, result.stdout, " \t\r\n"));
    try expect(!(try ctx.exists("not.txt")));
}

fn lifecycle(ctx: *Case) !void {
    try ctx.answersValue(.{ .{ .content = "", .tool_calls = .{.{ .name = "read", .id = "r1", .arguments = "{\"path\":\"example.txt\"}" }} }, .{ .content = "complete" } });
    try ctx.write("example.txt", "small example");
    const rows = try typed(ctx, &.{});
    try expect(rows.len >= 4);
    for ([_][]const u8{ "session", "agent_start", "turn_start" }, rows[0..3]) |tag, row| try eql(tag, try text(row, "type"));
    try expect(try num(rows[0], "version") == 3);
    try expect((try ctx.pick(rows, "type", "turn_start")).len == 2);
    try expect((try ctx.pick(rows, "type", "turn_end")).len == 2);
    try expect(try index(rows, 0, "tool_execution_start") < try index(rows, 0, "tool_execution_end"));
    _ = try index(rows, 0, "message_update");
    const final = rows[rows.len - 1];
    try eql("agent_end", try text(final, "type"));
    const messages = try field(final, "messages");
    try expect(messages == .array and messages.array.items.len > 0);
    try eql("complete", try firstText(messages.array.items[messages.array.items.len - 1]));
    try expect((try ctx.pick(rows, "type", "response")).len == 0);
    try expect(!(try ctx.exists("sessions")));
    _ = try ctx.pi(&.{ "--event-format", "pi", "hello" }, .{ .success = false });
}

fn legacyJsonHeaderTimestamp(ctx: *Case) !void {
    const archive = "owned-json-header-timestamp.jsonl";
    const header = "{\"type\":\"header\",\"id\":\"fixture-json-timestamp\",\"cwd\":\".\",\"tipId\":\"retained\"}\n";
    const first = "{\"type\":\"message\",\"id\":\"retained\",\"parentId\":null,\"role\":\"user\",\"content\":\"fictional prior question\"";
    try ctx.answersValue(.{.{ .chunks = .{ "fictional ", "final reply" } }});
    const Sample = struct { suffix: []const u8, recorded: ?i64 = null };
    for ([_]Sample{
        .{ .suffix = ",\"timestamp\":123", .recorded = 123 },
        .{ .suffix = "" },
        .{ .suffix = ",\"timestamp\":-1" },
        .{ .suffix = ",\"timestamp\":253402300800000" },
    }) |sample| {
        const original = try std.mem.concat(ctx.a, u8, &.{ header, first, sample.suffix, "}\n" });
        try ctx.write(archive, original);
        const result = try ctx.pi(&.{
            "--mode",
            "json",
            "--event-format",
            "pi",
            "--stream",
            "--no-session",
            "--no-tools",
            "--no-mcp",
            "--session",
            archive,
            "-p",
            "fictional next question",
        }, .{});
        try eql("", result.stderr);
        const rows = try ctx.jsonLines(result.stdout);
        try expect(rows.len >= 4);
        for ([_][]const u8{ "session", "agent_start", "turn_start" }, rows[0..3]) |tag, row| try eql(tag, try text(row, "type"));
        try expectEq(@as(i64, 3), try num(rows[0], "version"));
        try eql("fixture-json-timestamp", try text(rows[0], "id"));
        const stamp = try epochMillis(try text(rows[0], "timestamp"));
        if (sample.recorded) |ms| {
            try expectEq(ms, stamp);
        } else {
            try expect(stamp > 0);
        }
        const end = try index(rows, 3, "turn_end");
        try expect((try index(rows, 3, "message_update")) < end);
        try expect(end < rows.len - 1);
        const final = rows[rows.len - 1];
        try eql("agent_end", try text(final, "type"));
        const messages = try field(final, "messages");
        try expect(messages == .array and messages.array.items.len > 0);
        try eql("fictional final reply", try firstText(messages.array.items[messages.array.items.len - 1]));
        for ([_][]const u8{ "session", "agent_start", "agent_end" }) |tag| try expectEq(@as(usize, 1), (try ctx.pick(rows, "type", tag)).len);
        for ([_][]const u8{ "error", "response", "tool_execution_start" }) |tag| try expectEq(@as(usize, 0), (try ctx.pick(rows, "type", tag)).len);
        try eql(original, try ctx.read(archive));
        try expectEq(@as(usize, 0), (try ctx.sessionFiles()).len);
    }
}

fn expectSettled(row: Json) !void {
    try eql("agent_settled", try text(row, "type"));
    try expect(row == .object and row.object.count() == 2);
    try expect(!(try truth(row, "aborted")));
}

fn jsonSettled(ctx: *Case) !void {
    try ctx.answersValue(.{
        .{ .expect = .{ .last_contains = "first fictional question" }, .content = "first fictional answer" },
        .{ .expect = .{ .last_contains = "second fictional question" }, .content = "second fictional answer" },
    });
    const capture = try ctx.pi(&.{
        "--mode",            "json",                     "--event-format",            "pi", "--no-tools",
        "--session",         "settled.jsonl",            "--max-turns",               "2",  "--json-settled-events",
        "--prompt-sequence", "first fictional question", "second fictional question",
    }, .{});
    const rows = try ctx.jsonLines(capture.stdout);
    try expect((try ctx.pick(rows, "type", "session")).len == 1);
    try expect((try ctx.pick(rows, "type", "agent_start")).len == 2);
    try expect((try ctx.pick(rows, "type", "agent_end")).len == 2);
    try expect((try ctx.pick(rows, "type", "agent_settled")).len == 2);
    try expect((try ctx.pick(rows, "type", "response")).len == 0);
    try eql("session", try text(rows[0], "type"));
    const first = try index(rows, 0, "agent_end");
    try expect(first + 2 < rows.len);
    try expectSettled(rows[first + 1]);
    try eql("agent_start", try text(rows[first + 2], "type"));
    const second = try index(rows, first + 2, "agent_end");
    try expect(second + 2 == rows.len);
    try expectSettled(rows[second + 1]);
    const stored = try ctx.jsonLines(try ctx.read("settled.jsonl"));
    try expect(stored.len >= 5);
    try eql("second fictional answer", try text(stored[stored.len - 1], "content"));
}

fn jsonSettledFailure(ctx: *Case) !void {
    try ctx.answersValue(.{
        .{ .chunks = .{"provisional fictional text"}, .failure = "unavailable" },
    });
    const capture = try ctx.pi(&.{
        "--mode",       "json",       "--event-format",    "pi", "--json-settled-events", "--stream", "--retries", "0",
        "--no-session", "--no-tools", "fictional request",
    }, .{ .success = false });
    const rows = try ctx.jsonLines(capture.stdout);
    try expect((try ctx.pick(rows, "type", "agent_start")).len == 1);
    try expect((try ctx.pick(rows, "type", "agent_end")).len == 1);
    try expect((try ctx.pick(rows, "type", "agent_settled")).len == 1);
    try expect(rows.len >= 4);
    const final_error = rows[rows.len - 3];
    try eql("error", try text(final_error, "type"));
    try eql("ProviderUnavailable", try text(final_error, "error"));
    try eql("agent_end", try text(rows[rows.len - 2], "type"));
    try eql("ProviderUnavailable", try text(rows[rows.len - 2], "error"));
    try expectSettled(rows[rows.len - 1]);
    try expect(!(try ctx.exists("sessions")));
    const refused = [_][]const []const u8{
        &.{ "--json-settled-events", "not Pi JSON" },
        &.{ "--mode", "json", "--json-settled-events", "compact JSON" },
        &.{ "--mode", "rpc", "--json-settled-events" },
        &.{ "--mode", "json", "--event-format", "pi", "--json-settled-events", "--list-models" },
        &.{ "--mode", "json", "--event-format", "pi", "--json-settled-events", "--max-turns", "1", "--prompt-sequence", "first", "second" },
    };
    for (refused) |args| {
        const rejected = try ctx.pi(args, .{ .success = false });
        try eql("", rejected.stdout);
    }
}

fn expectFinalFailureRetryShape(ctx: *Case, rows: []const Json, wire_deltas: bool) !void {
    try expect((try ctx.pick(rows, "type", "agent_start")).len == 1);
    try expect((try ctx.pick(rows, "type", "agent_end")).len == 1);
    try expect((try ctx.pick(rows, "type", "agent_settled")).len == 1);
    try expect(rows.len >= 3);
    try ctx.expectJson("{\"type\":\"error\",\"error\":\"ProviderUnavailable\"}", rows[rows.len - 3]);
    const final = if (wire_deltas)
        "{\"type\":\"agent_end\",\"messages\":[],\"error\":\"ProviderUnavailable\",\"willRetry\":false}"
    else
        "{\"type\":\"agent_end\",\"messages\":[],\"error\":\"ProviderUnavailable\"}";
    try ctx.expectJson(final, rows[rows.len - 2]);
    try expectSettled(rows[rows.len - 1]);
}

fn finalFailureRetryShape(ctx: *Case) !void {
    try ctx.answersValue(.{
        .{ .chunks = .{"fictional partial reply"}, .failure = "unavailable" },
    });
    const common = &[_][]const u8{ "--no-session", "--no-tools", "--stream", "--retries", "0" };
    for ([_]bool{ false, true }) |wire_deltas| {
        const delta: []const []const u8 = if (wire_deltas) &.{"--pi-wire-deltas"} else &.{};
        const rpc_args = try std.mem.concat(ctx.a, []const u8, &.{ common, &.{"--rpc-settled-events"}, delta });
        try expectFinalFailureRetryShape(ctx, try ctx.rpc(request, rpc_args), wire_deltas);
        const json_args = try std.mem.concat(ctx.a, []const u8, &.{
            &.{ "--mode", "json", "--event-format", "pi", "--json-settled-events" },
            common,
            delta,
            &.{"fictional request"},
        });
        const cli = try ctx.pi(json_args, .{ .success = false });
        try expectFinalFailureRetryShape(ctx, try ctx.jsonLines(cli.stdout), wire_deltas);
    }
    try expect(!(try ctx.exists("sessions")));
}

const TextMarkerFixture = struct {
    prompt_phase: usize,
    kind: []const u8,
    reason: ?[]const u8 = null,
};

fn textLifecycleMarker(row: Json) !?Json {
    if (!Case.eql("message_update", try text(row, "type"))) return null;
    const marker = try field(row, "assistantMessageEvent");
    const kind = try text(marker, "type");
    return if (Case.eql(kind, "start") or Case.eql(kind, "done") or Case.eql(kind, "error")) marker else null;
}

fn expectTextLifecycleOrder(rows: []const Json, targets: []const TextMarkerFixture, failures: []const ?[]const u8) !void {
    var phase: usize = 0;
    var matched: usize = 0;
    for (rows, 0..) |row, frame_i| {
        if (try textLifecycleMarker(row)) |marker| {
            try expect(matched < targets.len);
            const goal = targets[matched];
            try expect(goal.prompt_phase == phase);
            try eql(goal.kind, try text(marker, "type"));
            try expect(row.object.count() == 2 and frame_i > 0);
            const preceding = rows[frame_i - 1];
            if (goal.reason) |reason| {
                try expect(marker.object.count() == 2);
                try eql(reason, try text(marker, "reason"));
                try eql("message_end", try text(preceding, "type"));
                const message = try field(preceding, "message");
                try eql("assistant", try text(message, "role"));
                try eql(reason, try text(message, "stopReason"));
            } else {
                try expect(marker.object.count() == 1 and !marker.object.contains("reason"));
                try eql("message_update", try text(preceding, "type"));
                const delta = try field(preceding, "assistantMessageEvent");
                try eql("text_delta", try text(delta, "type"));
                try expect((try text(delta, "delta")).len > 0);
            }
            matched += 1;
        }
        if (Case.eql("agent_settled", try text(row, "type"))) {
            try expect(phase < failures.len and frame_i > 0);
            try expectSettled(row);
            const ending = rows[frame_i - 1];
            try eql("agent_end", try text(ending, "type"));
            try expect(!try truth(ending, "willRetry"));
            if (failures[phase]) |expected_error| {
                try eql(expected_error, try text(ending, "error"));
            } else try expect(!ending.object.contains("error"));
            phase += 1;
        }
    }
    try expect(matched == targets.len and phase == failures.len);
}

fn scopedTextLifecycles(ctx: *Case) !void {
    const denied_call = .{.{ .id = "fixture-tool", .name = "read", .arguments = .{ .path = "not-read-by-fixture.txt" } }};
    const continued_mock = .{
        .chunks = .{ "fictional ", "continuation" },
        .expect = .{ .roles = .{ "assistant", "tool" }, .last_is_error = true, .last_tool_call_id = "fixture-tool", .last_contains = "tool disabled: read" },
    };
    const mock_steps = .{
        .{ .failure = "rate_limit", .expect = .{ .last_contains = "fictional pre-delta question" } },
        .{ .chunks = .{ "fictional ", "complete" }, .expect = .{ .last_contains = "fictional success question" } },
        .{ .chunks = .{"fictional abandoned fragment"}, .failure = "unavailable", .expect = .{ .last_contains = "fictional partial question" } },
        .{ .chunks = .{"fictional tool preamble"}, .tool_calls = denied_call, .expect = .{ .last_contains = "fictional tool question" } },
        continued_mock,
    };
    const input =
        \\{"type":"prompt","id":"pre","message":"fictional pre-delta question"}
        \\{"type":"prompt","id":"complete","message":"fictional success question"}
        \\{"type":"prompt","id":"partial","message":"fictional partial question"}
        \\{"type":"prompt","id":"continued","message":"fictional tool question"}
        \\
    ;
    const plain_flags: []const []const u8 = &.{ "--no-session", "--no-tools", "--no-mcp", "--stream", "--retries", "0", "--pi-wire-deltas", "--rpc-settled-events" };
    const opted_flags = try std.mem.concat(ctx.a, []const u8, &.{ plain_flags, &.{"--pi-text-lifecycle-events"} });
    try ctx.answersValue(mock_steps);
    const observed = try ctx.rpc(input, opted_flags);
    const responses = try ctx.pick(observed, "type", "response");
    try expect(responses.len == 4);
    for (responses, [_][]const u8{ "pre", "complete", "partial", "continued" }) |row, key| {
        try eql(key, try text(row, "id"));
        try eql("started", try text(try Case.data(row), "disposition"));
    }
    const targets = [_]TextMarkerFixture{
        .{ .prompt_phase = 1, .kind = "start" },
        .{ .prompt_phase = 1, .kind = "done", .reason = "stop" },
        .{ .prompt_phase = 2, .kind = "start" },
        .{ .prompt_phase = 2, .kind = "error", .reason = "error" },
        .{ .prompt_phase = 3, .kind = "start" },
        .{ .prompt_phase = 3, .kind = "done", .reason = "toolUse" },
        .{ .prompt_phase = 3, .kind = "start" },
        .{ .prompt_phase = 3, .kind = "done", .reason = "stop" },
    };
    const failures = [_]?[]const u8{ "ProviderRateLimited", null, "ProviderUnavailable", null };
    try expectTextLifecycleOrder(observed, &targets, &failures);
    try expect((try ctx.pick(observed, "type", "agent_start")).len == 4);
    try expect((try ctx.pick(observed, "type", "agent_end")).len == 4);
    try expect((try ctx.pick(observed, "type", "auto_retry_start")).len == 0);
    const tool_start = try index(observed, 0, "tool_execution_start");
    const tool_end = try index(observed, tool_start + 1, "tool_execution_end");
    try expect(try truth(observed[tool_end], "isError"));
    try eql("fixture-tool", try text(observed[tool_end], "toolCallId"));
    try expect(tool_start > 0);
    const before_tool = (try textLifecycleMarker(observed[tool_start - 1])) orelse return error.ExpectedToolTextMarker;
    try eql("toolUse", try text(before_tool, "reason"));
    var after_tool: usize = 0;
    for (observed[tool_end + 1 ..]) |row| {
        if (try textLifecycleMarker(row) != null) after_tool += 1;
    }
    try expect(after_tool == 2);

    try ctx.answersValue(mock_steps);
    const legacy = try ctx.rpc(input, plain_flags);
    try expectTextLifecycleOrder(legacy, &.{}, &failures);
    var plain_pos: usize = 0;
    for (observed) |row| {
        if (try textLifecycleMarker(row) != null) continue;
        try expect(plain_pos < legacy.len);
        const shape = try text(row, "type");
        try eql(shape, try text(legacy[plain_pos], "type"));
        if (Case.eql(shape, "message_update")) {
            try eql(try text(try field(row, "assistantMessageEvent"), "type"), try text(try field(legacy[plain_pos], "assistantMessageEvent"), "type"));
        }
        plain_pos += 1;
    }
    try expect(plain_pos == legacy.len);

    // Pi JSON exercises an accepted tool-only message without a real text
    // delta; only its existing, fictional continuation gains text markers.
    try ctx.answersValue(.{ .{ .content = "", .tool_calls = denied_call }, continued_mock });
    const json_capture = try ctx.pi(&.{
        "--mode",                      "json",                  "--event-format", "pi",         "--stream", "--pi-wire-deltas",
        "--pi-text-lifecycle-events",  "--json-settled-events", "--no-session",   "--no-tools", "--no-mcp", "-p",
        "fictional JSON continuation",
    }, .{});
    const json_frames = try ctx.jsonLines(json_capture.stdout);
    try expect(json_frames.len != 0);
    try eql("session", try text(json_frames[0], "type"));
    try expectTextLifecycleOrder(json_frames, &.{
        .{ .prompt_phase = 0, .kind = "start" },
        .{ .prompt_phase = 0, .kind = "done", .reason = "stop" },
    }, &.{null});
    const json_tool_end = try index(json_frames, 0, "tool_execution_end");
    for (json_frames[0..json_tool_end]) |row| try expect(try textLifecycleMarker(row) == null);
    try expect(!(try ctx.exists("not-read-by-fixture.txt")));
    try expect((try ctx.sessionFiles()).len == 0);

    const missing_gate = try ctx.pi(&.{ "--mode", "rpc", "--stream", "--pi-text-lifecycle-events" }, .{ .success = false });
    try has(missing_gate.stderr, "ExpectedPiTextLifecycleStream");
}

fn retryAttemptWire(ctx: *Case) !void {
    const scenarios = [_]struct { chunks: []const []const u8, retries: []const u8, recovers: bool }{
        .{ .chunks = &.{}, .retries = "1", .recovers = true },
        .{ .chunks = &.{"fictional partial"}, .retries = "1", .recovers = false },
        .{ .chunks = &.{}, .retries = "0", .recovers = false },
    };
    for (scenarios) |scenario| {
        try ctx.answersValue(.{
            .{ .chunks = scenario.chunks, .failure = "unavailable" },
            .{ .chunks = .{"fictional recovered reply"} },
        });
        const common = &[_][]const u8{
            "--no-session", "--no-tools",     "--stream",         "--pi-wire-deltas",
            "--retries",    scenario.retries, "--retry-delay-ms", "10",
        };
        for ([_]bool{ false, true }) |observed| {
            const mode: []const []const u8 = if (observed) &.{"--pi-retry-attempt-events"} else &.{};
            const rpc_flags = try std.mem.concat(ctx.a, []const u8, &.{ common, &.{"--rpc-settled-events"}, mode });
            const rpc = try ctx.rpc(request, rpc_flags);
            try eql("response", try text(rpc[0], "type"));
            try eql("started", try text(try Case.data(rpc[0]), "disposition"));
            try expectRetryAttempts(ctx, rpc, observed and scenario.recovers, scenario.recovers);

            const json_args = try std.mem.concat(ctx.a, []const u8, &.{
                &.{ "--mode", "json", "--event-format", "pi", "--json-settled-events" },
                common,
                mode,
                &.{"fictional request"},
            });
            const run = try ctx.pi(json_args, .{ .success = scenario.recovers });
            const rows = try ctx.jsonLines(run.stdout);
            try eql("session", try text(rows[0], "type"));
            try expectRetryAttempts(ctx, rows, observed and scenario.recovers, scenario.recovers);
        }
    }
    const refused = try ctx.pi(&.{ "--pi-retry-attempt-events", "fictional input" }, .{ .success = false });
    try has(refused.stderr, "ExpectedPiRetryAttemptStream");
    try eql("", refused.stdout);
    try expect(!(try ctx.exists("sessions")));
}

fn expectRetryAttempts(ctx: *Case, rows: []const Json, split: bool, recovers: bool) !void {
    const starts = try ctx.pick(rows, "type", "agent_start");
    const ends = try ctx.pick(rows, "type", "agent_end");
    const turns_started = try ctx.pick(rows, "type", "turn_start");
    const turns_ended = try ctx.pick(rows, "type", "turn_end");
    const admitted = try ctx.pick(rows, "type", "auto_retry_start");
    const retries_ended = try ctx.pick(rows, "type", "auto_retry_end");
    const settled = try ctx.pick(rows, "type", "agent_settled");
    const expected: usize = if (split) 2 else 1;
    try expect(starts.len == expected and ends.len == expected);
    try expect(turns_started.len == expected and turns_ended.len == expected);
    try expect(admitted.len == @as(usize, if (recovers) 1 else 0) and retries_ended.len == admitted.len);
    try expect(settled.len == 1);
    try expect(!(try truth(ends[expected - 1], "willRetry")));
    try expectSettled(rows[rows.len - 1]);
    if (split) {
        try expect(try truth(ends[0], "willRetry"));
        const first_end = try nextRetryFrame(rows, 0, "agent_end");
        const retry = try nextRetryFrame(rows, first_end + 1, "auto_retry_start");
        const entered = try nextRetryFrame(rows, retry + 1, "agent_start");
        _ = try nextRetryFrame(rows, entered + 1, "message_update");
        try eql("ProviderUnavailable", try text(admitted[0], "errorMessage"));
        try expect(try truth(retries_ended[0], "success"));
    }
}

fn nextRetryFrame(rows: []const Json, start_at: usize, kind: []const u8) !usize {
    for (rows[start_at..], start_at..) |row, i| {
        if (Case.eql(kind, try text(row, "type"))) return i;
    }
    return error.MissingFixture;
}

pub fn expectRetryLifecycle(rows: []const Json, expected: []const []const u8) !void {
    const tags = [_][]const u8{
        "agent_start", "turn_start",       "tool_execution_start", "tool_execution_end", "turn_end",
        "agent_end",   "auto_retry_start", "auto_retry_end",       "error",              "agent_settled",
    };
    var seen: usize = 0;
    for (rows) |row| {
        const actual = try text(row, "type");
        for (tags) |tag| {
            if (!Case.eql(actual, tag)) continue;
            try expect(seen < expected.len);
            try eql(expected[seen], actual);
            seen += 1;
            break;
        }
    }
    try expect(seen == expected.len);
}

const later_tool_prefix = [_][]const u8{
    "agent_start", "turn_start", "tool_execution_start", "tool_execution_end", "turn_end", "turn_start",
};

fn laterToolRetryWire(ctx: *Case) !void {
    const Scope = enum { ordinary, first, all };
    const cases_to_run = [_]struct {
        scope: Scope = .all,
        partial: bool = false,
        allowed: bool = true,
        replay_fails_silently: bool = false,
    }{
        .{ .scope = .ordinary },
        .{ .scope = .first },
        .{},
        .{ .partial = true },
        .{ .allowed = false },
        .{ .replay_fails_silently = true },
    };
    const history = .{
        .roles = .{ "user", "assistant", "tool" },
        .last_tool_call_id = "owned-tool",
        .last_is_error = true,
        .tools = [_][]const u8{},
        .streaming = true,
    };
    const old_flag: []const []const u8 = &.{"--pi-retry-attempt-events"};
    const new_flags: []const []const u8 = &.{ "--pi-retry-attempt-events", "--pi-all-request-retry-events" };
    for (cases_to_run) |scenario| {
        const chunks: []const []const u8 = if (scenario.partial) &.{"fictional unfinished reply"} else &.{};
        const replay_chunks: []const []const u8 = if (scenario.replay_fails_silently) &.{} else &.{"fictional later recovery"};
        const replay_error: ?[]const u8 = if (scenario.replay_fails_silently) "interrupted" else null;
        try ctx.answersValue(.{
            .{ .chunks = .{"fictional tool turn"}, .tool_calls = .{
                .{ .id = "owned-tool", .name = "read", .arguments = .{ .path = "not-opened-by-fixture.txt" } },
            } },
            .{ .chunks = chunks, .failure = "unavailable", .expect = history },
            .{ .chunks = replay_chunks, .failure = replay_error, .expect = history },
        });
        const common = &[_][]const u8{
            "--no-session", "--no-tools",                       "--stream", "--pi-wire-deltas", "--retry-delay-ms", "10",
            "--retries",    if (scenario.allowed) "1" else "0",
        };
        const selection: []const []const u8 = switch (scenario.scope) {
            .ordinary => &.{},
            .first => old_flag,
            .all => new_flags,
        };
        const admitted = scenario.allowed and !scenario.partial;
        const recover = admitted and !scenario.replay_fails_silently;
        const split = admitted and scenario.scope == .all;
        const rpc_flags = try std.mem.concat(ctx.a, []const u8, &.{ common, &.{"--rpc-settled-events"}, selection });
        const rpc = try ctx.rpc(request, rpc_flags);
        try eql("started", try text(try Case.data(rpc[0]), "disposition"));
        try expectLaterToolRetry(ctx, rpc, recover, split);
        const json_args = try std.mem.concat(ctx.a, []const u8, &.{
            &.{ "--mode", "json", "--event-format", "pi", "--json-settled-events" },
            common,
            selection,
            &.{"fictional later request"},
        });
        const run = try ctx.pi(json_args, .{ .success = recover });
        const rows = try ctx.jsonLines(run.stdout);
        try eql("session", try text(rows[0], "type"));
        try expectLaterToolRetry(ctx, rows, recover, split);
    }
    const rejected = try ctx.pi(&.{
        "--mode",                        "json",                                "--event-format", "pi", "--json-settled-events", "--stream", "--pi-wire-deltas",
        "--pi-all-request-retry-events", "no request with the extension alone",
    }, .{ .success = false });
    try has(rejected.stderr, "ExpectedPiRetryAttemptStream");
    try eql("", rejected.stdout);
    try expect(!(try ctx.exists("not-opened-by-fixture.txt")));
    try expect(!(try ctx.exists("sessions")));
}

fn expectLaterToolRetry(ctx: *Case, rows: []const Json, recover: bool, split: bool) !void {
    if (split and recover) {
        try expectRetryLifecycle(rows, &(later_tool_prefix ++ [_][]const u8{
            "turn_end",       "agent_end", "auto_retry_start", "agent_start",   "turn_start",
            "auto_retry_end", "turn_end",  "agent_end",        "agent_settled",
        }));
    } else if (split) {
        try expectRetryLifecycle(rows, &(later_tool_prefix ++ [_][]const u8{
            "turn_end",       "agent_end", "auto_retry_start", "agent_start", "turn_start",
            "auto_retry_end", "turn_end",  "error",            "agent_end",   "agent_settled",
        }));
    } else if (recover) {
        try expectRetryLifecycle(rows, &(later_tool_prefix ++ [_][]const u8{
            "auto_retry_start", "auto_retry_end", "turn_end", "agent_end", "agent_settled",
        }));
    } else {
        try expectRetryLifecycle(rows, &(later_tool_prefix ++ [_][]const u8{
            "turn_end", "error", "agent_end", "agent_settled",
        }));
    }

    const tool_ends = try ctx.pick(rows, "type", "tool_execution_end");
    try expect(tool_ends.len == 1 and try truth(tool_ends[0], "isError"));
    try eql("owned-tool", try text(tool_ends[0], "toolCallId"));
    const turns = try ctx.pick(rows, "type", "turn_end");
    const tool_results = try field(turns[0], "toolResults");
    try expect(tool_results == .array and tool_results.array.items.len == 1);
    try eql("owned-tool", try text(tool_results.array.items[0], "toolCallId"));
    const ends = try ctx.pick(rows, "type", "agent_end");
    const terminal = ends[ends.len - 1];
    try expect(!(try truth(terminal, "willRetry")));
    if (split) {
        try expect(try truth(ends[0], "willRetry"));
        const committed = try field(ends[0], "messages");
        try expect(committed == .array and committed.array.items.len == 3);
        try eql("user", try text(committed.array.items[0], "role"));
        try eql("assistant", try text(committed.array.items[1], "role"));
        try eql("owned-tool", try text(committed.array.items[2], "toolCallId"));
        const failed = try field(turns[1], "message");
        try eql("ProviderUnavailable", try text(failed, "errorMessage"));
        try ctx.expectJson("[]", try field(turns[1], "toolResults"));
        const resumed = try field(terminal, "messages");
        const ended = try index(rows, 0, "agent_end");
        const admitted = try index(rows, ended + 1, "auto_retry_start");
        const entered = try index(rows, admitted + 1, "agent_start");
        const retry_end = try index(rows, entered + 1, "auto_retry_end");
        if (recover) {
            try expect(resumed == .array and resumed.array.items.len == 1);
            try eql("fictional later recovery", try firstText(resumed.array.items[0]));
            const delta = try index(rows, entered + 1, "message_update");
            try expect(delta < retry_end);
        } else {
            // A silent adapter really entered and returned, unlike a
            // canceled backoff: it owns a failed run but no message delta.
            try ctx.expectJson("[]", resumed);
            try eql("IncompleteStream", try text(terminal, "error"));
            try expect(!(try truth(rows[retry_end], "success")));
            try eql("IncompleteStream", try text(rows[retry_end], "finalError"));
            try std.testing.expectError(error.NoEvent, index(rows, entered + 1, "message_update"));
        }
    } else if (recover) {
        const messages = try field(terminal, "messages");
        try expect(messages == .array and messages.array.items.len == 4);
        try eql("fictional later recovery", try firstText(messages.array.items[3]));
    } else {
        try eql("ProviderUnavailable", try text(terminal, "error"));
    }
    try expectSettled(rows[rows.len - 1]);
}

fn epochMillis(stamp: []const u8) !i64 {
    if (stamp.len != 24 or stamp[4] != '-' or stamp[7] != '-' or stamp[10] != 'T' or
        stamp[13] != ':' or stamp[16] != ':' or stamp[19] != '.' or stamp[23] != 'Z')
        return error.InvalidUTC;
    const year = try std.fmt.parseInt(u16, stamp[0..4], 10);
    const mon = try std.fmt.parseInt(u8, stamp[5..7], 10);
    const day = try std.fmt.parseInt(u8, stamp[8..10], 10);
    const h = try std.fmt.parseInt(u8, stamp[11..13], 10);
    const m = try std.fmt.parseInt(u8, stamp[14..16], 10);
    const s = try std.fmt.parseInt(u8, stamp[17..19], 10);
    const ms = try std.fmt.parseInt(u16, stamp[20..23], 10);
    if (year < 1970 or year > 2200 or mon < 1 or mon > 12 or day < 1 or h >= 24 or m >= 60 or s >= 60) return error.InvalidUTC;
    var days: i64 = 0;
    var y: u16 = 1970;
    while (y < year) : (y += 1) days += if (leap(y)) 366 else 365;
    const months = [_]u8{ 31, if (leap(year)) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    for (months[0 .. mon - 1]) |d| days += d;
    if (day > months[mon - 1]) return error.InvalidUTC;
    days += day - 1;
    return (days * 86400 + @as(i64, h) * 3600 + @as(i64, m) * 60 + s) * 1000 + ms;
}

fn leap(y: u16) bool {
    return y % 4 == 0 and (y % 100 != 0 or y % 400 == 0);
}

fn chatOutputCutoff(ctx: *Case) !void {
    const collected_length =
        \\{"choices":[{"index":0,"message":{"role":"assistant","content":"fictional cutoff \u03bb"},"finish_reason":"length"}]}
    ;
    const collected_refusal =
        \\{"choices":[{"index":0,"message":{"role":"assistant","content":"fictional withheld","refusal":"fictional refusal"},"finish_reason":"length"}]}
    ;
    const collected_no_index =
        \\{"choices":[{"message":{"role":"assistant","content":"fictional unconfirmed choice"},"finish_reason":"length"}]}
    ;
    const too_large = try ctx.a.alloc(u8, 64 * 1024 + 1);
    @memset(too_large, 'x');
    const collected_large = try std.mem.concat(ctx.a, u8, &.{
        "{\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"",
        too_large,
        "\"},\"finish_reason\":\"length\"}]}",
    });
    const prompt_text = "fictional cutoff prompt";
    const archive = "new-cutoff-must-not-exist.jsonl";
    const existing = "existing-cutoff-archive.jsonl";
    const original =
        \\{"type":"header","id":"cutoff-original","cwd":".","tipId":"answer"}
        \\{"type":"message","id":"question","parentId":null,"role":"user","content":"fictional old question"}
        \\{"type":"message","id":"answer","parentId":"question","role":"assistant","content":"fictional completed answer"}
        \\
    ;
    try ctx.write(existing, original);
    const collected = [_]struct { body: []const u8, enabled: bool = true, stdout: []const u8 = "", source: ?[]const u8 = null }{
        .{ .body = collected_length, .stdout = "fictional cutoff \u{03bb}\n" },
        .{ .body = collected_length, .stdout = "fictional cutoff \u{03bb}\n", .source = existing },
        .{ .body = collected_length, .enabled = false },
        .{ .body = collected_refusal },
        .{ .body = collected_no_index },
        .{ .body = collected_large },
    };

    const first = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"fictional \"},\"finish_reason\":null}]}\n\n";
    const next = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"prefix\"},\"finish_reason\":null}]}\n\n";
    const length = "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}]}\n\n";
    const hidden = "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"fictional private reasoning\"},\"finish_reason\":null}]}\n\n";
    const tool = "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"not-a-call\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"fictional incomplete arguments\"}}]},\"finish_reason\":null}]}\n\n";
    const stopped = "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"content_filter\"}]}\n\n";
    const streamed = [_]struct {
        body: []const u8,
        enabled: bool = true,
        reason: []const u8 = "error",
        terminal_error: []const u8 = "OutputTruncated",
        prefix: []const u8 = "fictional prefix",
    }{
        .{ .body = first ++ next ++ length, .reason = "length" },
        .{ .body = first ++ next ++ length, .enabled = false },
        .{ .body = first ++ hidden ++ next ++ length },
        .{ .body = first ++ tool ++ next ++ length },
        .{ .body = length, .prefix = "" },
        .{ .body = first ++ next, .terminal_error = "IncompleteStream" },
        .{ .body = first ++ next ++ stopped, .terminal_error = "ProviderStopped" },
    };
    var replies: [collected.len + streamed.len]Endpoint.Reply = undefined;
    for (collected, replies[0..collected.len]) |item, *reply| reply.* = .{ .body = item.body };
    for (streamed, replies[collected.len..]) |item, *reply| reply.* = .{ .content_type = "text/event-stream", .body = item.body };
    var endpoint: Endpoint = undefined;
    const url = try endpoint.create(ctx, &replies);
    defer endpoint.destroy();

    const flag: []const []const u8 = &.{"--report-output-cutoff"};
    for (collected) |item| {
        const args = try std.mem.concat(ctx.a, []const u8, &.{
            &.{ "--api", "openai-completions", "--no-tools", "--no-mcp", "--retries", "2", "--session", item.source orelse archive, "-p", prompt_text },
            if (item.enabled) flag else &.{},
        });
        const result = try ctx.pi(try opts(ctx, url, args), .{ .mock = false, .success = false });
        try expect(result.term == .exited and result.term.exited == 1);
        try eql(item.stdout, result.stdout);
        try Case.expectLine(result.stderr, "pi: OutputTruncated");
        try expect(std.mem.trimEnd(u8, result.stderr, "\r\n").len == "pi: OutputTruncated".len);
        try expect(!try ctx.exists(archive));
    }

    for (streamed) |item| {
        const args = try std.mem.concat(ctx.a, []const u8, &.{
            &.{ "--api", "openai-completions", "--no-tools", "--no-mcp", "--retries", "2", "--mode", "json", "--event-format", "pi", "--stream", "--pi-wire-deltas", "--json-settled-events", "--session", archive, prompt_text },
            if (item.enabled) flag else &.{},
        });
        const result = try ctx.pi(try opts(ctx, url, args), .{ .mock = false, .success = false });
        try expect(result.term == .exited and result.term.exited == 1);
        const diagnostic = try std.fmt.allocPrint(ctx.a, "pi: {s}", .{item.terminal_error});
        try Case.expectLine(result.stderr, diagnostic);
        try expect(std.mem.trimEnd(u8, result.stderr, "\r\n").len == diagnostic.len);
        try not(result.stdout, "fictional private reasoning");
        try not(result.stdout, "fictional incomplete arguments");
        try not(result.stdout, "not-a-call");
        const rows = try ctx.jsonLines(result.stdout);
        const ends = try messagesFor(ctx, rows, "message_end", "assistant");
        try expect(ends.len == 1);
        try eql(item.reason, try text(ends[0], "stopReason"));
        try eql(item.terminal_error, try text(ends[0], "errorMessage"));
        try expect(try Case.count(ends[0], "content") == 0);
        const turn_end = try index(rows, 0, "turn_end");
        const final_error = try index(rows, turn_end + 1, "error");
        const agent_end = try index(rows, final_error + 1, "agent_end");
        const settled_at = try index(rows, agent_end + 1, "agent_settled");
        try expect(Case.jsonEqual(ends[0], try field(rows[turn_end], "message")));
        try eql(item.terminal_error, try text(rows[final_error], "error"));
        try eql(item.terminal_error, try text(rows[agent_end], "error"));
        try expect(!try truth(rows[agent_end], "willRetry"));
        try expect(settled_at + 1 == rows.len and !try truth(rows[settled_at], "aborted"));
        for ([_][]const u8{ "agent_end", "agent_settled" }) |tag|
            try expect((try ctx.pick(rows, "type", tag)).len == 1);
        for ([_][]const u8{ "auto_retry_start", "tool_execution_start", "tool_execution_end" }) |tag|
            try expect((try ctx.pick(rows, "type", tag)).len == 0);
        var visible: std.ArrayList(u8) = .empty;
        const updates = try framesBefore(ctx, rows, try index(rows, 0, "turn_end"), false);
        for (updates) |update| {
            const tag = try text(update, "type");
            if (Case.eql(tag, "text_delta")) {
                try visible.appendSlice(ctx.a, try text(update, "delta"));
            } else try eql("text_start", tag);
        }
        try eql(item.prefix, visible.items);
        try expect(updates.len == @as(usize, if (item.prefix.len == 0) 0 else 3));
        try expect(!try ctx.exists(archive));
    }

    const not_chat = try ctx.pi(try opts(ctx, url, &.{
        "--api", "openai-responses", "--report-output-cutoff", "--no-tools", "--no-mcp", "-p", prompt_text,
    }), .{ .mock = false, .success = false });
    try expect(not_chat.term == .exited and not_chat.term.exited == 1);
    try eql("", not_chat.stdout);
    try Case.expectLine(not_chat.stderr, "pi: ExpectedChatOutputCutoff");
    const exchanges = try endpoint.finish();
    try expect(exchanges.len == replies.len);
    for (exchanges) |exchange| try eql("/chat/completions", exchange.target);
    try expect(!try ctx.exists(archive));
    try eql(original, try ctx.read(existing));
    try expect((try ctx.sessionFiles()).len == 0);
}

fn compactCutoffLifecycle(ctx: *Case) !void {
    const prefix_a = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"fictional \"}}]}\n\n";
    const prefix_b = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"prefix\"}}]}\n\n";
    const last = "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}]}\n\n";
    const partial = prefix_a ++ prefix_b ++ last;
    const modes = [_]struct {
        flags: []const []const u8,
        body: []const u8 = partial,
        reason: []const u8,
        marked: bool = false,
        has_text: bool = true,
    }{
        .{ .flags = &.{}, .reason = "error" },
        .{ .flags = &.{"--pi-text-lifecycle-events"}, .reason = "error", .marked = true },
        .{ .flags = &.{"--report-output-cutoff"}, .reason = "length" },
        .{ .flags = &.{ "--pi-text-lifecycle-events", "--report-output-cutoff" }, .reason = "length", .marked = true },
        .{ .flags = &.{ "--pi-text-lifecycle-events", "--report-output-cutoff" }, .body = last, .reason = "error", .has_text = false },
    };
    var replies: [modes.len]Endpoint.Reply = undefined;
    for (modes, &replies) |item, *reply| reply.* = .{ .content_type = "text/event-stream", .body = item.body };
    var endpoint: Endpoint = undefined;
    const url = try endpoint.create(ctx, &replies);
    defer endpoint.destroy();

    const archive = "missing-combined-cutoff-session.jsonl";
    for (modes) |item| {
        const args = try std.mem.concat(ctx.a, []const u8, &.{
            &.{ "--api", "openai-completions", "--no-tools", "--no-mcp", "--retries", "2", "--mode", "json", "--event-format", "pi", "--stream", "--pi-wire-deltas", "--json-settled-events", "--session", archive, "fictional joint cutoff question" },
            item.flags,
        });
        const result = try ctx.pi(try opts(ctx, url, args), .{ .mock = false, .success = false });
        try expect(result.term == .exited and result.term.exited == 1);
        try eql("pi: OutputTruncated", std.mem.trimEnd(u8, result.stderr, "\r\n"));
        try expect(std.mem.endsWith(u8, result.stdout, "}\n"));

        const rows = try ctx.jsonLines(result.stdout);
        const starts = try messagesFor(ctx, rows, "message_start", "assistant");
        const ends = try messagesFor(ctx, rows, "message_end", "assistant");
        try expect(starts.len == 1 and ends.len == 1);
        try eql(item.reason, try text(ends[0], "stopReason"));
        try eql("OutputTruncated", try text(ends[0], "errorMessage"));
        try expect(try Case.count(ends[0], "content") == 0);

        const want = [_]TextMarkerFixture{
            .{ .prompt_phase = 0, .kind = "start" },
            .{ .prompt_phase = 0, .kind = "error", .reason = item.reason },
        };
        const expected_markers: []const TextMarkerFixture = if (item.marked) &want else &.{};
        try expectTextLifecycleOrder(rows, expected_markers, &.{"OutputTruncated"});
        try expect((try ctx.pick(rows, "type", "agent_end")).len == 1);

        const closing_turn = try index(rows, 0, "turn_end");
        const distance: usize = if (item.marked) 2 else 1;
        try expect(closing_turn >= distance and closing_turn + 4 == rows.len);
        const assistant_close = closing_turn - distance;
        try eql("message_end", try text(rows[assistant_close], "type"));
        try expect(Case.jsonEqual(ends[0], try field(rows[assistant_close], "message")));

        const assistant_open = for (rows[0..assistant_close], 0..) |frame, frame_i| {
            if (!Case.eql("message_start", try text(frame, "type"))) continue;
            if (Case.eql("assistant", try text(try field(frame, "message"), "role"))) break frame_i;
        } else return error.ExpectedAssistantStart;
        try expect(Case.jsonEqual(ends[0], try field(rows[closing_turn], "message")));
        try eql("error", try text(rows[closing_turn + 1], "type"));
        try eql("OutputTruncated", try text(rows[closing_turn + 1], "error"));
        try eql("agent_end", try text(rows[closing_turn + 2], "type"));
        try eql("agent_settled", try text(rows[closing_turn + 3], "type"));
        try expect(!try truth(rows[closing_turn + 3], "aborted"));

        const expected_deltas = [_][]const u8{ "fictional ", "prefix" };
        var delta_count: usize = 0;
        for (rows, 0..) |frame, frame_i| {
            if (!Case.eql("message_update", try text(frame, "type"))) continue;
            const update = try field(frame, "assistantMessageEvent");
            if (!Case.eql("text_delta", try text(update, "type"))) continue;
            try expect(item.has_text and delta_count < expected_deltas.len);
            try expect(frame_i > assistant_open and frame_i < assistant_close);
            try eql(expected_deltas[delta_count], try text(update, "delta"));
            if (item.marked and delta_count == 0) {
                const marker = (try textLifecycleMarker(rows[frame_i + 1])) orelse return error.ExpectedTextLifecycleStart;
                try eql("start", try text(marker, "type"));
            }
            delta_count += 1;
        }
        const expected_count: usize = if (item.has_text) expected_deltas.len else 0;
        try expect(delta_count == expected_count);
        for ([_][]const u8{ "auto_retry_start", "auto_retry_end", "tool_execution_start" }) |tag|
            try expect((try ctx.pick(rows, "type", tag)).len == 0);
        try expect(!try ctx.exists(archive));
    }
    const exchanges = try endpoint.finish();
    try expect(exchanges.len == replies.len);
    for (exchanges) |exchange| try eql("/chat/completions", exchange.target);
    try expect((try ctx.sessionFiles()).len == 0);
}

fn releasesEarly(ctx: *Case) !void {
    var gate: Endpoint.Gate = .{};
    const lead = "data: {\"choices\":[{\"delta\":{\"content\":\"early\"}}]}\n\n";
    const tail =
        \\data: {"choices":[{"delta":{"content":" result"},"finish_reason":"stop"}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":3,"completion_tokens":2}}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    var endpoint: Endpoint = undefined;
    const url = try endpoint.create(ctx, &.{.{
        .content_type = "text/event-stream",
        .body = lead,
        .wait_gate = &gate,
        .after_gate = tail,
        .gate_ms = 4000,
    }});
    defer endpoint.destroy();
    var live: Live = undefined;
    try live.open(ctx, try opts(ctx, url, &.{ "--stream", "--session", "chat.jsonl", "-p", "hello" }), false, 10000);
    defer live.release();
    live.closeInput();
    const early = try live.take(5);
    gate.release();
    const result = try live.finish();
    try expect(result.term == .exited and result.term.exited == 0);
    try expect(!gate.expired.load(.acquire));
    try eql("early", early);
    try expect(result.stdout.len >= 5);
    try eql("result", std.mem.trim(u8, result.stdout[5..], " \t\r\n"));
    const requests = try endpoint.finish();
    try expect(requests.len == 1);
    try expect(try truth(requests[0].body, "stream"));
    try expect(try truth(try field(requests[0].body, "stream_options"), "include_usage"));
    const rows = try ctx.jsonLines(try ctx.read("chat.jsonl"));
    try expect(rows.len > 0);
    const answer = rows[rows.len - 1];
    try eql("early result", try text(answer, "content"));
    try nonnegative(try field(answer, "durationMs"));
    try expect(try epochMillis(try text(answer, "piZigEntryTimestamp")) >= try num(answer, "timestamp"));
    try expect(try num(try field(answer, "usage"), "totalTokens") == 5);
}
