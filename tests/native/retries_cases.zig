//! Fail-closed transport retries, continuation and checkpoint receipts.
const std = @import("std");
const Case = @import("case.zig");
const Endpoint = @import("loopback.zig");
const stream = @import("wire_stream_cases.zig").stream;
const Json = Case.Json;
const Output = @import("process.zig").Output;
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const text = Case.text;
const num = Case.number;
const field = Case.field;
const truth = Case.truth;
const has = Case.contains;
const not = Case.absent;

pub const cases = .{
    .{ "test_interactive_provider_failure_can_recover_without_dropping_completed_tools", recover },
    .{ "test_tool_checkpoint_precedes_next_http_request_and_survives_failure", checkpoint },
    .{ "test_retry_opt_in_backoff_and_exact_attempt_cost", backoff },
    .{ "test_global_agent_retry_delay_cap_cannot_be_widened_by_a_project", cappedBackoff },
    .{ "test_http_idle_limits_stop_stalled_headers_and_streams_without_replay", idleStalls },
    .{ "test_http_progress_renews_idle_limit_independently_of_attempt_deadline", idleProgress },
    .{ "test_retry_never_replays_unauthorized_ambiguous_or_delayed_calls", noRetry },
    .{ "test_project_cannot_enable_provider_replays", project },
    .{ "test_provider_status_errors_do_not_leak_headers_or_misreport_success", safeErrors },
    .{ "test_ambiguous_completions_never_release_provider_tool_calls", ambiguous },
    .{ "test_malformed_tool_batch_runs_nothing", malformed },
};

fn call(ctx: *Case, protocol: []const u8, url: []const u8, key: []const u8, flags: []const []const u8, input: []const u8, pass: bool) !Output {
    const args = try std.mem.concat(ctx.a, []const u8, &.{ &.{ "--provider", protocol, "--base-url", url, "--api-key", key }, flags });
    return ctx.pi(args, .{ .mock = false, .success = pass, .input = input });
}

fn final(rows: []const Json) !Json {
    if (rows.len == 0) return error.NoDiagnostic;
    return rows[rows.len - 1];
}

fn recover(ctx: *Case) !void {
    try ctx.write("answers.json",
        \\[{"failure":"rate_limit"},
        \\{"expect":{"last_contains":"accepted"},"tool_calls":[{"name":"write","id":"ok","arguments":{"path":"kept.txt","content":"done"}}]},
        \\{"failure":"unavailable"},
        \\{"expect":{"roles":["user","assistant","tool","user"]},"content":"resumed"}]
    );
    const result = try ctx.pi(&.{ "-i", "--tools", "write" }, .{ .input = "rejected\naccepted\nfinal\n/session\n/quit\n" });
    for ([_][]const u8{ "Turn failed: ProviderRateLimited", "Turn failed: ProviderUnavailable", "resumed", "tool calls=1 results=1" }) |marker|
        try has(result.stdout, marker);
    try eql("done", try ctx.read("kept.txt"));
    const paths = try ctx.sessionFiles();
    try expect(paths.len == 1);
    const saved = try ctx.read(paths[0]);
    try not(saved, "rejected");
    try has(saved, "accepted");
}

fn checkpoint(ctx: *Case) !void {
    const path = "progress.jsonl";
    const first =
        \\{"choices":[{"finish_reason":"tool_calls","message":{"tool_calls":[{"id":"read1","function":{"name":"read","arguments":"{\"path\":\"example.txt\"}"}}]}}]}
    ;
    try ctx.write("example.txt", "offline evidence");
    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{ .{ .body = first }, .{ .status = 503, .body = "", .capture_fixture = path } });
    defer fixture.destroy();
    const result = try call(ctx, "openai", url, "dummy", &.{ "--mode", "json", "--event-format", "pi", "--session", path, "read" }, "", false);
    const seen = try fixture.finish();
    try expect(seen.len == 2);
    const bytes = seen[1].snapshot orelse return error.MissingCheckpointAtSecondRequest;
    const records = try ctx.jsonLines(bytes);
    try eql("offline evidence", try text(try final(records), "content"));
    const saved = try ctx.jsonLines(try ctx.read(path));
    try expect(saved.len == records.len);
    for (saved, records) |left, right| try expect(Case.jsonEqual(left, right));
    const end = try final(try ctx.jsonLines(result.stdout));
    try eql("agent_end", try text(end, "type"));
    try eql("ProviderUnavailable", try text(end, "error"));
}

fn backoff(ctx: *Case) !void {
    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{
        .{ .status = 429, .body = "{}" },
        .{ .status = 503, .body = "{}" },
        .{ .body = "{\"choices\":[{\"message\":{\"content\":\"recovered\"}}]}" },
    });
    defer fixture.destroy();
    const r = try call(ctx, "openai", url, "dummy", &.{ "--mode", "json", "--event-format", "pi", "--max-turns", "3", "--retries", "2", "--retry-delay-ms", "10", "hello" }, "", true);
    const events = try ctx.jsonLines(r.stdout);
    const starts = try ctx.pick(events, "type", "auto_retry_start");
    try expect(starts.len == 2);
    for (starts, 1..) |row, n| {
        try expect(try num(row, "attempt") == @as(i64, @intCast(n)));
        try expect(try num(row, "delayMs") == @as(i64, @intCast(n * 10)));
        try expect(try num(row, "maxAttempts") == 2);
    }
    const ends = try ctx.pick(events, "type", "auto_retry_end");
    try expect(ends.len == 1 and try truth(ends[0], "success"));
    const seen = try fixture.finish();
    try expect(seen.len == 3 and Case.jsonEqual(seen[0].body, seen[2].body));
    const files = try ctx.sessionFiles();
    try expect(files.len == 1);
    const data = try ctx.jsonLines(try ctx.read(files[0]));
    try expect(data.len == 3);
    try eql("user", try text(data[1], "role"));
    try eql("assistant", try text(data[2], "role"));
}

fn noRetry(ctx: *Case) !void {
    for ([_]struct { status: u16, cooldown: bool = false, count: usize = 1 }{
        .{ .status = 401 },                   .{ .status = 404 },             .{ .status = 408 },             .{ .status = 504 },
        .{ .status = 429, .cooldown = true }, .{ .status = 429, .count = 2 }, .{ .status = 503, .count = 2 },
    }) |scenario| {
        const r: Endpoint.Reply = .{
            .status = scenario.status,
            .extra_headers = if (scenario.cooldown) "Retry-After: 3600\r\n" else "",
            .body = if (scenario.cooldown) "" else "{}",
        };
        var fixture: Endpoint = undefined;
        const url = try fixture.create(ctx, &.{ r, r, r });
        defer fixture.destroy();
        const result = try call(ctx, "openai", url, "dummy", &.{ "--mode", "json", "--max-turns", "2", "--retries", "5", "--retry-delay-ms", "10", "--no-session", "hello" }, "", false);
        try expect((try fixture.finish()).len == scenario.count);
        if (scenario.count == 2) try expect(!try truth(try final(try ctx.jsonLines(result.stdout)), "success"));
    }
    for ([_][2][]const u8{ .{ "--retries", "-1" }, .{ "--retries", "6" }, .{ "--retry-delay-ms", "0" } }) |flag|
        _ = try ctx.pi(&.{ flag[0], flag[1], "invalid" }, .{ .success = false });
}

fn project(ctx: *Case) !void {
    const settings = "{\"retry\":{\"enabled\":true,\"maxRetries\":1,\"baseDelayMs\":10}}";
    try ctx.write(".pi/settings.json", settings);
    const rate: Endpoint.Reply = .{ .status = 429, .body = "{}" };
    const ok: Endpoint.Reply = .{ .body = "{\"choices\":[{\"message\":{\"content\":\"ok\"}}]}" };
    const opts = &.{ "--approve", "--no-session", "-p", "hello" };
    {
        var fixture: Endpoint = undefined;
        const url = try fixture.create(ctx, &.{ rate, ok });
        defer fixture.destroy();
        _ = try call(ctx, "openai", url, "dummy", opts, "", false);
        try expect((try fixture.finish()).len == 1);
    }
    try ctx.write("agent/settings.json", settings);
    {
        var fixture: Endpoint = undefined;
        const url = try fixture.create(ctx, &.{ rate, ok });
        defer fixture.destroy();
        const r = try call(ctx, "openai", url, "dummy", opts, "", true);
        try has(r.stdout, "ok");
        try expect((try fixture.finish()).len == 2);
    }
}

fn safeErrors(ctx: *Case) !void {
    const label = "private fixture";
    const key = "NOT-A-KEY";
    for ([_]struct { status: u16, err: []const u8 }{
        .{ .status = 401, .err = "ProviderUnauthorized" },
        .{ .status = 429, .err = "ProviderRateLimited" },
        .{ .status = 503, .err = "ProviderUnavailable" },
    }) |scenario| {
        var fixture: Endpoint = undefined;
        const url = try fixture.create(ctx, &.{.{ .status = scenario.status, .body = "{\"error\":\"" ++ label ++ "\"}" }});
        defer fixture.destroy();
        const r = try call(ctx, "openai", url, key, &.{ "--mode", "rpc", "--no-session" }, "{\"type\":\"prompt\",\"message\":\"hi\"}\n", true);
        try expect((try fixture.finish()).len == 1);
        try has(r.stdout, scenario.err);
        for ([_][]const u8{ key, label }) |secret| {
            try not(r.stdout, secret);
            try not(r.stderr, secret);
        }
    }
}

fn ambiguous(ctx: *Case) !void {
    const path = "must-not-exist.txt";
    const proposed = "{\"path\":\"" ++ path ++ "\",\"content\":\"blocked\"}";
    const args = "\"{\\\"path\\\":\\\"" ++ path ++ "\\\",\\\"content\\\":\\\"blocked\\\"}\"";
    const close_call = "\"id\":\"one\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":" ++ args ++ "}";
    const tool = "\"tool_calls\":[{" ++ close_call ++ "}]";
    const assistant = "{\"role\":\"assistant\"," ++ tool ++ "}";
    const completed = "\"message\":" ++ assistant ++ ",\"finish_reason\":\"tool_calls\"";
    const thought = "\"content\":[{\"type\":\"tool_use\",\"id\":\"one\",\"name\":\"write\",\"input\":" ++ proposed ++ "}]";
    const action = "{\"type\":\"function_call\",\"call_id\":\"one\",\"name\":\"write\",\"arguments\":" ++ args ++ "}";
    const content_call = "\"name\":\"write\",\"args\":" ++ proposed;
    const bad_stream = try stream(ctx, &.{
        "{\"choices\":[{\"delta\":{\"refusal\":\"no\"}}]}",
        "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0," ++ close_call ++ "}]},\"finish_reason\":\"tool_calls\"}]}",
        "[DONE]",
    });
    const choices: []const []const u8 = &.{ "--api", "openai-responses" };
    for ([_]struct { provider: []const u8 = "openai", options: []const []const u8 = &.{}, body: Endpoint.Reply, err: []const u8 }{
        .{ .body = .{ .body = "{\"choices\":[{\"message\":" ++ assistant ++ "}]}" }, .err = "MissingToolCompletion" },
        .{ .body = .{ .body = "{\"choices\":[{\"message\":" ++ assistant ++ ",\"finish_reason\":\"stop\"}]}" }, .err = "InvalidToolCalls" },
        .{ .body = .{ .body = "{\"choices\":[{\"message\":" ++ assistant ++ ",\"finish_reason\":\"blocked\"}]}" }, .err = "ProviderStopped" },
        .{ .body = .{ .body = "{\"choices\":[{" ++ completed ++ "},{" ++ completed ++ "}]}" }, .err = "InvalidResponse" },
        .{ .body = .{ .body = "{\"choices\":[{\"message\":{\"role\":\"user\"," ++ tool ++ "},\"finish_reason\":\"tool_calls\"}]}" }, .err = "InvalidResponse" },
        .{ .body = .{ .body = "{\"choices\":[{" ++ completed ++ "}],\"error\":\"private-failure\"}" }, .err = "ProviderStopped" },
        .{ .body = .{ .body = "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"refusal\":\"no\"," ++ tool ++ "},\"finish_reason\":\"tool_calls\"}]}" }, .err = "ProviderStopped" },
        .{ .provider = "anthropic", .body = .{ .body = "{" ++ thought ++ "}" }, .err = "MissingToolCompletion" },
        .{ .provider = "anthropic", .body = .{ .body = "{" ++ thought ++ ",\"stop_reason\":\"end_turn\"}" }, .err = "InvalidToolCalls" },
        .{ .provider = "anthropic", .body = .{ .body = "{" ++ thought ++ ",\"stop_reason\":\"model_context_window_exceeded\"}" }, .err = "OutputTruncated" },
        .{ .provider = "google", .body = .{ .body = "{\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{" ++ content_call ++ "}}]}}]}" }, .err = "MissingToolCompletion" },
        .{ .provider = "google", .body = .{ .body = "{\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"functionCall\":{" ++ content_call ++ ",\"willContinue\":true}}]}}]}" }, .err = "PartialToolCallNotSupported" },
        .{ .options = choices, .body = .{ .body = "{\"output\":[" ++ action ++ "]}" }, .err = "MissingToolCompletion" },
        .{ .options = choices, .body = .{ .body = "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"refusal\",\"refusal\":\"no\"}]}," ++ action ++ "]}" }, .err = "ProviderStopped" },
        .{ .options = &.{"--stream"}, .body = bad_stream, .err = "ProviderStopped" },
    }) |scenario| {
        var fixture: Endpoint = undefined;
        const url = try fixture.create(ctx, &.{scenario.body});
        defer fixture.destroy();
        const opts = try std.mem.concat(ctx.a, []const u8, &.{ &.{ "--no-session", "--tools", "write" }, scenario.options, &.{ "-p", "test" } });
        const r = try call(ctx, scenario.provider, url, "dummy", opts, "", false);
        try has(r.stderr, scenario.err);
        try not(r.stdout, "private-failure");
        try not(r.stderr, "private-failure");
        try expect((try fixture.finish()).len == 1);
        try expect(!(try ctx.exists(path)));
    }
}

fn malformed(ctx: *Case) !void {
    const ambiguity =
        \\{"choices":[{"finish_reason":"tool_calls","message":{"tool_calls":[{"id":"one","function":{"name":"write","arguments":"{\"path\":\"bad.txt\",\"content\":\"no\"}"}},{"id":"two","function":{"name":"read","arguments":"[]"}}]}}]}
    ;
    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{.{ .body = ambiguity }});
    defer fixture.destroy();
    _ = try call(ctx, "openai", url, "NOT-A-KEY", &.{ "--no-session", "-p", "test" }, "", false);
    try expect((try fixture.finish()).len == 1);
    try expect(!(try ctx.exists("bad.txt")));
}

fn cappedBackoff(ctx: *Case) !void {
    {
        try ctx.write("agent/settings.json", "{\"retry\":{\"enabled\":true,\"maxAgentDelayMs\":0}}");
        var never: Endpoint = undefined;
        const unused = try never.create(ctx, &.{.{ .status = 503, .body = "{}" }});
        defer never.destroy();
        const invalid = try call(ctx, "openai", unused, "dummy", &.{ "--no-session", "-p", "hello" }, "", false);
        try has(invalid.stderr, "InvalidRetryPolicy");
        try expect((try never.finish()).len == 0);
    }
    try ctx.write("agent/settings.json", "{\"retry\":{\"enabled\":true,\"maxRetries\":2,\"baseDelayMs\":25,\"maxAgentDelayMs\":10}}");
    try ctx.write(".pi/settings.json", "{\"retry\":{\"enabled\":true,\"maxRetries\":5,\"baseDelayMs\":90,\"maxAgentDelayMs\":90}}");
    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{
        .{ .status = 429, .body = "{}" },
        .{ .status = 503, .body = "{}" },
        .{ .body = "{\"choices\":[{\"message\":{\"content\":\"done\"}}]}" },
    });
    defer fixture.destroy();
    const response = try call(ctx, "openai", url, "dummy", &.{ "--approve", "--mode", "json", "--event-format", "pi", "--max-turns", "3", "--no-tools", "--no-session", "hello" }, "", true);
    const starts = try ctx.pick(try ctx.jsonLines(response.stdout), "type", "auto_retry_start");
    try expect(starts.len == 2);
    for (starts, 1..) |row, n| {
        try expect(try num(row, "attempt") == @as(i64, @intCast(n)));
        try expect(try num(row, "delayMs") == 10);
        try expect(try num(row, "maxAttempts") == 2);
    }
    const sent = try fixture.finish();
    try expect(sent.len == 3);
    try expect(Case.jsonEqual(sent[0].body, sent[1].body) and Case.jsonEqual(sent[0].body, sent[2].body));
    try expect(!(try ctx.exists("sessions")));
}

fn idleStalls(ctx: *Case) !void {
    try ctx.write("agent/settings.json", "{\"httpIdleTimeoutMs\":800,\"retry\":{\"enabled\":true,\"maxRetries\":2,\"baseDelayMs\":10}}");
    // Even an explicitly approved project cannot remove a profile's limit.
    try ctx.write(".pi/settings.json", "{\"httpIdleTimeoutMs\":\"disabled\"}");
    const key = "NOT-A-KEY";
    const next: Endpoint.Reply = .{ .body = "{\"choices\":[{\"message\":{\"content\":\"unexpected replay\"}}]}" };
    {
        var hold: Endpoint.Gate = .{};
        var fixture: Endpoint = undefined;
        const url = try fixture.create(ctx, &.{ .{ .body = "", .silent_until_gate = true, .wait_gate = &hold }, next });
        defer fixture.destroy();
        const r = try call(ctx, "openai", url, key, &.{ "--approve", "--no-session", "--no-tools", "--max-turns", "4", "-p", "stall" }, "", false);
        try has(r.stderr, "ProviderHttpHeaderIdleTimeout");
        try not(r.stderr, key);
        try not(r.stdout, "unexpected replay");
        try expect(!hold.expired.load(.acquire));
        hold.release();
        try expect((try fixture.finish()).len == 1);
    }
    {
        const partial = "data: {\"choices\":[{\"delta\":{\"content\":\"visible-only-partial\"}}]}\n\n" ++
            "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"fixture\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"must-not-be-written.txt\\\",\\\"content\\\":\\\"synthetic\\\"}\"}}]}}]}\n\n";
        var hold: Endpoint.Gate = .{};
        var fixture: Endpoint = undefined;
        const url = try fixture.create(ctx, &.{ .{ .body = partial, .extra_length = 48, .content_type = "text/event-stream", .wait_gate = &hold }, next });
        defer fixture.destroy();
        const r = try call(ctx, "openai", url, key, &.{ "--approve", "--session", "idle.jsonl", "--stream", "--tools", "write", "--max-turns", "4", "-p", "stall" }, "", false);
        try has(r.stdout, "visible-only-partial");
        try has(r.stderr, "ProviderHttpBodyIdleTimeout");
        try not(r.stderr, key);
        try expect(!(try ctx.exists("must-not-be-written.txt")));
        if (try ctx.exists("idle.jsonl")) try not(try ctx.read("idle.jsonl"), "visible-only-partial");
        try expect(!hold.expired.load(.acquire));
        hold.release();
        try expect((try fixture.finish()).len == 1);
    }
}

fn idleProgress(ctx: *Case) !void {
    try ctx.write("agent/settings.json", "{\"httpIdleTimeoutMs\":1150}");
    const parts: []const []const u8 = &.{
        "delta\":{\"content\":\"steady\"}}]}\n\n",
        "data: {\"choices\":[{\"delta\":{\"content\":\" progress\"}}]}\n\n",
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n",
        "data: [DONE]\n\n",
    };
    {
        var fixture: Endpoint = undefined;
        const url = try fixture.create(ctx, &.{.{ .body = "data: {\"choices\":[{\"", .paced_parts = parts, .pace_ms = 430, .content_type = "text/event-stream" }});
        defer fixture.destroy();
        const r = try call(ctx, "openai", url, "dummy", &.{ "--no-session", "--no-tools", "--stream", "-p", "steady" }, "", true);
        try has(r.stdout, "steady progress");
        try expect((try fixture.finish()).len == 1);
    }
    {
        var hold: Endpoint.Gate = .{};
        var fixture: Endpoint = undefined;
        const url = try fixture.create(ctx, &.{.{ .body = "", .wait_gate = &hold, .silent_until_gate = true }});
        defer fixture.destroy();
        const r = try call(ctx, "openai", url, "dummy", &.{ "--request-timeout-ms", "480", "--no-session", "--no-tools", "-p", "deadline" }, "", false);
        try has(r.stderr, "ProviderTimeout");
        try not(r.stderr, "ProviderHttpHeaderIdleTimeout");
        try expect(!hold.expired.load(.acquire));
        hold.release();
        try expect((try fixture.finish()).len == 1);
    }
}
