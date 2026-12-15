//! Recorded requests are synthetic, loopback-only, and discarded on exit.
const std = @import("std");
const builtin = @import("builtin");
const Case = @import("case.zig");
const Endpoint = @import("loopback.zig");
const terminal = if (builtin.os.tag == .windows) @import("windows_pty.zig") else @import("posix_pty.zig");

pub const cases = .{
    .{ "test_fullscreen_model_query_selects_original_id_and_never_contacts_provider", terminalSelect },
    .{ "test_fullscreen_model_order_is_applied_without_prompting", terminalOrder },
    .{ "test_login_lines_are_local_only_and_never_provider_or_queue_input", loginLines },
    .{ "test_provider_profile_timeout_cancels_loopback_without_retry_or_session", profileTimeout },
    .{ "test_request_deadline_does_not_retry_or_save_an_incomplete_turn", deadline },
    .{ "test_request_deadline_joins_each_successful_turn_and_retry", deadlineRetry },
    .{ "test_google_tool_round_trip", google },
    .{ "test_anthropic_parallel_results_and_tool_filter", anthropic },
    .{ "test_openai_chat_completions", openAiChat },
    .{ "test_openai_responses", openAiResponses },
};

fn concat(ctx: *Case, parts: []const []const []const u8) ![]const []const u8 {
    return std.mem.concat(ctx.a, []const u8, parts);
}

fn terminalCheck(ctx: *Case, keys: []const u8, messages: []const []const u8) !void {
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &.{});
    defer server.destroy();
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const outcome = try terminal.run(ctx, .{ .keys = keys, .fixture_url = url });
    if (outcome.term != .exited or outcome.term.exited != 0) return error.TerminalUnexpectedExit;
    for (messages) |expected| try Case.contains(outcome.output, expected);
    try std.testing.expectEqual(@as(usize, 0), (try server.finish()).len);
    try std.testing.expect(!(try ctx.exists("agent/settings.json")));
}

fn terminalSelect(ctx: *Case) !void {
    try terminalCheck(ctx, "/model\r4o-mini/openai\r/quit\r", &.{"Model: gpt-4o-mini"});
}

fn terminalOrder(ctx: *Case) !void {
    try terminalCheck(ctx, "/model gpt-4o\r" ++
        "/scoped-models gpt-4o:high,gpt-4o-mini:low,gpt-4.1-mini:medium\r" ++
        "/scoped-models\r\x1b[B\x1b[1;3B\r" ++
        "/cycle-model\r/settings\r\r/quit\r", &.{ "Cycling scope: 3 models", "thinking=medium" });
}

fn loginLines(ctx: *Case) !void {
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &.{});
    defer server.destroy();
    const line = "message\r /login openai fake-private-value";
    for ([_][]const []const u8{ &.{"-p"}, &.{ "--mode", "json" } }) |mode| {
        const args = try concat(ctx, &.{ &.{ "--provider", "openai", "--base-url", url, "--api-key", "dummy" }, mode, &.{line} });
        const out = try ctx.pi(args, .{ .mock = false, .success = false });
        try Case.contains(out.stderr, "LoginCommandInPrompt");
        try Case.absent(out.stdout, "fake-private-value");
        try Case.absent(out.stderr, "fake-private-value");
    }
    try ctx.write("agent/prompts/oops.md", "context\n/login openai fake-private-value");
    const data = try ctx.rpc(
        \\{"type":"prompt","message":"message\r /login openai fake-private-value"}
        \\{"type":"follow_up","message":"message\r /login openai fake-private-value"}
        \\{"type":"steer","message":"/LOGIN openai fake-private-value"}
        \\{"type":"prompt","message":"/oops"}
        \\{"type":"get_state"}
        \\
    , &.{});
    try std.testing.expectEqual(@as(usize, 5), data.len);
    for (data[0..4]) |row| {
        try std.testing.expectEqualStrings("LoginCommandInPrompt", try Case.text(row, "error"));
    }
    try std.testing.expectEqual(@as(i64, 0), try Case.number(try Case.data(data[4]), "pendingMessageCount"));
    try std.testing.expectEqual(@as(i64, 0), try Case.number(try Case.data(data[4]), "messageCount"));
    try Case.absent(try std.json.Stringify.valueAlloc(ctx.a, data, .{}), "fake-private-value");
    try std.testing.expectEqual(@as(usize, 0), (try server.finish()).len);
    try std.testing.expect(!(try ctx.exists("agent/credentials")));
}

fn profileTimeout(ctx: *Case) !void {
    try ctx.write("agent/settings.json",
        \\{"retry":{"enabled":true,"maxRetries":2,"baseDelayMs":10,"provider":{"timeoutMs":650}}}
    );
    var gate = Endpoint.Gate{};
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &.{.{ .body = "", .silent_until_gate = true, .wait_gate = &gate }});
    defer server.destroy();
    const out = ctx.pi(&.{
        "--provider", "openai",           "--api-key",  "dummy", "--base-url", url,
        "--session",  "incomplete.jsonl", "--no-tools", "-p",    "bounded",
    }, .{ .mock = false, .success = false });
    gate.release();
    const result = try out;
    try std.testing.expectEqual(@as(usize, 1), (try server.finish()).len);
    try std.testing.expect(!gate.expired.load(.acquire));
    try Case.contains(result.stderr, "ProviderTimeout");
    try std.testing.expect(!(try ctx.exists("incomplete.jsonl")));
}

fn deadline(ctx: *Case) !void {
    for ([_]bool{ false, true }) |streaming| {
        var gate = Endpoint.Gate{};
        const replies = [_]Endpoint.Reply{.{
            .body = if (streaming) "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\r\n\r\n" else "",
            .content_type = "text/event-stream",
            .silent_until_gate = !streaming,
            .wait_gate = &gate,
            .extra_length = 100,
        }};
        var server: Endpoint = undefined;
        const url = try server.create(ctx, &replies);
        defer server.destroy();
        const base = [_][]const u8{
            "--provider",       "openai",         "--base-url",           url,    "--api-key",      "dummy",
            "--session",        "deadline.jsonl", "--request-timeout-ms", "500",  "--retries",      "2",
            "--retry-delay-ms", "10",             "--mode",               "json", "--event-format", "pi",
        };
        const args = try concat(ctx, &.{ &base, if (streaming) &.{"--stream"} else &.{}, &.{"bounded"} });
        const out = ctx.pi(args, .{ .mock = false, .success = false });
        gate.release();
        const result = try out;
        const seen = try server.finish();
        try std.testing.expect(!gate.expired.load(.acquire));
        try std.testing.expectEqual(@as(usize, 1), seen.len);
        try Case.contains(result.stderr, "ProviderTimeout");
        const events = try ctx.jsonLines(result.stdout);
        try std.testing.expect(events.len > 0);
        try std.testing.expectEqualStrings("ProviderTimeout", try Case.text(events[events.len - 1], "error"));
        try std.testing.expectEqual(@as(usize, 0), (try ctx.pick(events, "type", "auto_retry_start")).len);
        try std.testing.expect(!(try ctx.exists("deadline.jsonl")));
        if (streaming) try Case.contains(result.stdout, "partial");
    }
    for ([_][]const u8{ "0", "-10", "3600001", "not-a-number" }) |value| {
        _ = try ctx.pi(&.{ "--request-timeout-ms", value, "-p", "not sent" }, .{ .success = false });
    }
}

fn deadlineRetry(ctx: *Case) !void {
    const answer: Endpoint.Reply = .{ .body = "{\"choices\":[{\"message\":{\"content\":\"finished\"}}]}" };
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &.{ .{ .status = 503, .body = "{}" }, answer, answer });
    defer server.destroy();
    const out = try ctx.pi(&.{
        "--mode",               "rpc",  "--no-tools", "--provider", "openai",           "--base-url", url, "--api-key", "dummy",
        "--request-timeout-ms", "3000", "--retries",  "1",          "--retry-delay-ms", "10",
    }, .{ .mock = false, .input =
        \\{"type":"prompt","message":"first"}
        \\{"type":"prompt","message":"second"}
        \\{"type":"get_state"}
        \\
    });
    try std.testing.expectEqual(@as(usize, 3), (try server.finish()).len);
    const events = try ctx.jsonLines(out.stdout);
    try std.testing.expectEqual(@as(usize, 2), (try ctx.pick(events, "type", "agent_end")).len);
    const state = try Case.data(events[events.len - 1]);
    try std.testing.expectEqual(@as(i64, 3000), try Case.number(state, "requestTimeoutMs"));
    try std.testing.expectEqual(@as(i64, 4), try Case.number(state, "messageCount"));
}

fn providerTurn(ctx: *Case, server: *Endpoint, provider: []const u8, captured: []const Endpoint.Reply, extra: []const []const u8) ![]const Endpoint.Request {
    // Caller holds the returned arena-owned request records until destroy.
    const url = try server.create(ctx, captured);
    errdefer server.destroy();
    try ctx.write("input.txt", "offline fixture");
    const id = try std.fmt.allocPrint(ctx.a, "{s}/gemini-3-fixture", .{provider});
    const args = try concat(ctx, &.{
        &.{ "--base-url", url, "--model", id, "--api-key", "NOT-A-KEY", "--tools", "read", "--no-context-files" },
        extra,
        &.{ "-p", "check input" },
    });
    const out = try ctx.pi(args, .{ .mock = false });
    try std.testing.expectEqualStrings("complete", std.mem.trim(u8, out.stdout, " \r\n\t"));
    const records = try server.finish();
    try std.testing.expectEqual(@as(usize, 2), records.len);
    for (records) |rec| {
        try Case.absent(rec.target, "NOT-A-KEY");
        try Case.absent(rec.bytes, "NOT-A-KEY");
    }
    return records;
}

fn nested(value: Case.Json, key: []const u8, idx: usize) !Case.Json {
    return Case.at(try Case.field(value, key), idx);
}

fn google(ctx: *Case) !void {
    const replies = [_]Endpoint.Reply{
        .{ .body =
        \\{"candidates":[{"finishReason":"STOP","content":{"parts":[
        \\{"thought":true,"text":"ignored fixture block"},
        \\{"functionCall":{"name":"read","args":{"path":"input.txt"}},"thoughtSignature":"fake-replay-marker"},
        \\{"functionCall":{"name":"write","args":{"path":"invalid.txt","content":"blocked"}}}
        \\]}}]}
        },
        .{ .body = "{\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"text\":\"complete\"}]}}]}" },
    };
    var server: Endpoint = undefined;
    const got = try providerTurn(ctx, &server, "google", &replies, &.{});
    defer server.destroy();
    try std.testing.expectEqualStrings("/models/gemini-3-fixture:generateContent", got[0].target);
    try std.testing.expectEqualStrings("NOT-A-KEY", got[0].header("x-goog-api-key") orelse return error.MissingHeader);
    const declarations = try Case.field(try nested(got[0].body, "tools", 0), "functionDeclarations");
    try std.testing.expectEqual(@as(usize, 1), declarations.array.items.len);
    const declaration = declarations.array.items[0];
    try std.testing.expectEqualStrings("read", try Case.text(declaration, "name"));
    _ = try Case.field(declaration, "parametersJsonSchema");
    const rows = (try Case.field(got[1].body, "contents")).array.items;
    try std.testing.expect(rows.len >= 2);
    const model = rows[rows.len - 2];
    const user = rows[rows.len - 1];
    const item = try nested(model, "parts", 0);
    try std.testing.expectEqualStrings("fake-replay-marker", try Case.text(item, "thoughtSignature"));
    try Case.absent(try std.json.Stringify.valueAlloc(ctx.a, model, .{}), "ignored fixture block");
    const responses = (try Case.field(user, "parts")).array.items;
    try std.testing.expectEqual(@as(usize, 2), responses.len);
    const yes = try Case.field(responses[0], "functionResponse");
    const no = try Case.field(responses[1], "functionResponse");
    try std.testing.expectEqualStrings(try Case.text(try Case.field(item, "functionCall"), "id"), try Case.text(yes, "id"));
    try std.testing.expectEqualStrings("offline fixture", try Case.text(try Case.field(yes, "response"), "output"));
    _ = try Case.field(try Case.field(no, "response"), "error");
    try std.testing.expect(!(try ctx.exists("invalid.txt")));
    const sessions = try ctx.sessionFiles();
    try std.testing.expectEqual(@as(usize, 1), sessions.len);
    try Case.absent(try ctx.read(sessions[0]), "fake-replay-marker");
}

fn anthropic(ctx: *Case) !void {
    const replies = [_]Endpoint.Reply{
        .{ .body =
        \\{"stop_reason":"tool_use","content":[
        \\{"type":"tool_use","id":"x","name":"read","input":{"path":"input.txt"}},
        \\{"type":"tool_use","id":"y","name":"write","input":{}}
        \\]}
        },
        .{ .body = "{\"content\":[{\"type\":\"text\",\"text\":\"complete\"}]}" },
    };
    var server: Endpoint = undefined;
    const got = try providerTurn(ctx, &server, "anthropic", &replies, &.{});
    defer server.destroy();
    try std.testing.expectEqualStrings("/v1/messages", got[0].target);
    try std.testing.expectEqualStrings("NOT-A-KEY", got[0].header("x-api-key") orelse return error.MissingHeader);
    const tools = (try Case.field(got[0].body, "tools")).array.items;
    try std.testing.expectEqual(@as(usize, 1), tools.len);
    try std.testing.expectEqualStrings("read", try Case.text(tools[0], "name"));
    _ = try Case.field(tools[0], "input_schema");
    const messages = (try Case.field(got[1].body, "messages")).array.items;
    try std.testing.expect(messages.len >= 2);
    const call = messages[messages.len - 2];
    const result = messages[messages.len - 1];
    try std.testing.expectEqualStrings("input.txt", try Case.text(try Case.field(try nested(call, "content", 0), "input"), "path"));
    try std.testing.expectEqualStrings("offline fixture", try Case.text(try nested(result, "content", 0), "content"));
    const blocked = try nested(result, "content", 1);
    try std.testing.expectEqualStrings("y", try Case.text(blocked, "tool_use_id"));
    try std.testing.expect(try Case.truth(blocked, "is_error"));
}

fn openAiChat(ctx: *Case) !void {
    const replies = [_]Endpoint.Reply{
        .{ .body =
        \\{"choices":[{"finish_reason":"tool_calls","message":{"content":null,"tool_calls":[
        \\{"id":"x","type":"function","function":{"name":"read","arguments":"{\"path\":\"input.txt\"}"}}
        \\]}}]}
        },
        .{ .body = "{\"choices\":[{\"message\":{\"content\":\"complete\"}}]}" },
    };
    var server: Endpoint = undefined;
    const got = try providerTurn(ctx, &server, "openai", &replies, &.{});
    defer server.destroy();
    try std.testing.expectEqualStrings("/chat/completions", got[0].target);
    try std.testing.expectEqualStrings("Bearer NOT-A-KEY", got[0].header("authorization") orelse return error.MissingHeader);
    const messages = (try Case.field(got[1].body, "messages")).array.items;
    try std.testing.expect(messages.len != 0);
    try std.testing.expectEqualStrings("offline fixture", try Case.text(messages[messages.len - 1], "content"));
    try std.testing.expectEqualStrings("x", try Case.text(messages[messages.len - 1], "tool_call_id"));
}

fn openAiResponses(ctx: *Case) !void {
    const replies = [_]Endpoint.Reply{
        .{ .body =
        \\{"status":"completed","output":[{"type":"function_call","call_id":"x","id":"fc_distinct",
        \\"name":"read","arguments":"{\"path\":\"input.txt\"}"}]}
        },
        .{ .body = "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"complete\"}]}]}" },
    };
    var server: Endpoint = undefined;
    const got = try providerTurn(ctx, &server, "openai", &replies, &.{ "--api", "openai-responses" });
    defer server.destroy();
    try std.testing.expectEqualStrings("/responses", got[0].target);
    try std.testing.expectEqualStrings("Bearer NOT-A-KEY", got[0].header("authorization") orelse return error.MissingHeader);
    try std.testing.expect(!(try Case.truth(got[0].body, "store")));
    try std.testing.expectEqualStrings("read", try Case.text(try nested(got[0].body, "tools", 0), "name"));
    const inputs = (try Case.field(got[1].body, "input")).array.items;
    try std.testing.expect(inputs.len >= 2);
    try std.testing.expectEqualStrings("function_call", try Case.text(inputs[inputs.len - 2], "type"));
    try ctx.expectJson("{\"type\":\"function_call_output\",\"call_id\":\"x\",\"output\":\"offline fixture\"}", inputs[inputs.len - 1]);
}
