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
    .{ "test_request_deadline_does_not_retry_or_save_an_incomplete_turn", deadline },
    .{ "test_profile_provider_attempt_deadline_precedes_project_but_not_cli", profileDeadline },
    .{ "test_explicit_deepseek_text_route_confines_credentials_and_keeps_custom_catalogs", deepseekText },
    .{ "test_cerebras_and_nvidia_nim_routes_preserve_explicit_text_only_scope", hardwareTextRoutes },
    .{ "test_openrouter_scopes_credentials_and_preserves_full_vendor_model_id", openRouterTextRoute },
    .{ "test_huggingface_text_route_preserves_routed_ids_and_token_scope", huggingFaceTextRoute },
    .{ "test_fireworks_text_route_preserves_account_id_and_key_scope", fireworksTextRoute },
    .{ "test_together_text_route_preserves_vendor_id_and_key_scope", togetherTextRoute },
    .{ "test_vercel_gateway_text_route_has_explicit_gateway_key_scope", vercelGatewayTextRoute },
    .{ "test_opencode_console_text_route_has_no_implicit_plan_switch", openCodeConsoleTextRoute },
    .{ "test_xiaomi_mimo_text_route_uses_paygo_wire_and_its_own_key", xiaomiTextRoute },
    .{ "test_baseten_model_api_preserves_text_model_ids_and_key_scope", basetenTextRoute },
    .{ "test_minimax_global_projects_only_text_and_keeps_region_key_scope", miniMaxTextRoute },
    .{ "test_ant_ling_native_selection_preserves_custom_catalog_and_requires_exact_scope", antLingAdmission },
    .{ "test_xai_text_responses_are_stateless_and_do_not_dispatch_tools", xaiTextResponses },
    .{ "test_request_deadline_joins_each_successful_turn_and_retry", deadlineRetry },
    .{ "test_google_tool_round_trip", google },
    .{ "test_anthropic_parallel_results_and_tool_filter", anthropic },
    .{ "test_openai_chat_completions", openAiChat },
    .{ "test_chat_collected_only_projects_visible_message_blocks", chatVisibleBlocks },
    .{ "test_openai_responses", openAiResponses },
};

fn antLingAdmission(ctx: *Case) !void {
    const catalog = "ant-ling-collision.json";
    try ctx.write(catalog,
        \\{"providers":{"ant-ling":{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions","models":[{"id":"legacy-lower-fixture"}]},"Ant-Ling":{"baseUrl":"http://127.0.0.1:2/v1","api":"openai-completions","models":[{"id":"legacy-upper-fixture"}]}}}
    );
    const native = try ctx.pi(&.{ "--list-models", "--mode", "json", "--provider", "ant-ling", "--models-file", catalog }, .{ .mock = false });
    const rows = try ctx.jsonLines(native.stdout);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try ctx.expectJson(
        \\{"provider":"ant-ling","id":"Ling-3.2-flash","name":"Ling 3.2 Flash (Ant Ling text route)","api":"openai-completions","input":["text"],"reasoning":false}
    , rows[0]);
    try ctx.expectJson(
        \\{"provider":"ant-ling","id":"Ling-3.2-air","name":"Ling 3.2 Air (Ant Ling text route)","api":"openai-completions","input":["text"],"reasoning":false}
    , rows[1]);
    const historical = try ctx.pi(&.{ "--list-models", "legacy-", "--mode", "json", "--models-file", catalog }, .{ .mock = false });
    const custom_rows = try ctx.jsonLines(historical.stdout);
    try std.testing.expectEqual(@as(usize, 2), custom_rows.len);
    try ctx.expectJson(
        \\{"provider":"ant-ling","id":"legacy-lower-fixture","name":"legacy-lower-fixture","api":"openai-completions","catalogSource":"local"}
    , custom_rows[0]);
    try ctx.expectJson(
        \\{"provider":"Ant-Ling","id":"legacy-upper-fixture","name":"legacy-upper-fixture","api":"openai-completions","catalogSource":"local"}
    , custom_rows[1]);
    try Case.absent(historical.stdout, "127.0.0.1");
    try Case.absent(native.stdout, "127.0.0.1");
    const rejected = [_]struct { args: []const []const u8, diagnostic: []const u8 }{
        .{ .args = &.{ "--provider", "Ant-Ling", "--models-file", catalog, "--no-tools" }, .diagnostic = "AntLingProviderCaseMismatch" },
        .{ .args = &.{ "--provider", "ant-ling", "--model", "legacy-lower-fixture", "--models-file", catalog, "--no-tools" }, .diagnostic = "UnknownAntLingTextModel" },
        .{ .args = &.{ "--provider", "ant-ling", "--model", "ling-3.2-air", "--no-tools" }, .diagnostic = "UnknownAntLingTextModel" },
        .{ .args = &.{ "--model", "ant-ling/Ling-3.2-flash", "--no-tools" }, .diagnostic = "AntLingRequiresExplicitProvider" },
        .{ .args = &.{ "--model", "ant-ling/legacy-lower-fixture", "--models-file", catalog, "--no-tools", "--api-key-env", "ANT_LING_API_KEY" }, .diagnostic = "AntLingRequiresCanonicalEndpoint" },
        .{ .args = &.{ "--provider", "ant-ling", "--no-tools", "--models-file", catalog }, .diagnostic = "AntLingRequiresExplicitKeyVariable" },
        .{ .args = &.{ "--provider", "ant-ling", "--no-tools", "--api-key-env", "OPENAI_API_KEY" }, .diagnostic = "AntLingRequiresExplicitKeyVariable" },
        .{ .args = &.{ "--provider", "ant-ling", "--model", "ant-ling/Ling-3.2-air", "--no-tools", "--models-file", catalog, "--api-key-env", "ANT_LING_API_KEY" }, .diagnostic = "MissingKeyVariable" },
        .{ .args = &.{ "--provider", "ant-ling", "--no-tools", "--base-url", "http://127.0.0.1:1/v1" }, .diagnostic = "AntLingRequiresCanonicalEndpoint" },
        .{ .args = &.{ "--provider", "ant-ling", "--mode", "rpc", "--no-tools", "--rpc-shell" }, .diagnostic = "ProviderTextRequiresNoTools" },
        .{ .args = &.{ "--provider", "ant-ling", "--no-tools", "--offline" }, .diagnostic = "AntLingUnavailableOffline" },
    };
    for (rejected) |item| {
        const outcome = try ctx.pi(item.args, .{ .mock = false, .success = false });
        try std.testing.expectEqual(@as(usize, 0), outcome.stdout.len);
        try Case.contains(outcome.stderr, item.diagnostic);
        try Case.absent(outcome.stderr, "127.0.0.1");
    }
    const local_auth = try ctx.pi(&.{ "auth", "check", "--provider", "ant-ling", "--model", "Ling-3.2-air", "--json" }, .{ .mock = false, .success = false });
    try ctx.expectJson(
        \\{"status":"not_ready","provider":"ant-ling","reason":"explicit_key_variable_required"}
    , try ctx.parse(local_auth.stdout));
}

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

fn profileDeadline(ctx: *Case) !void {
    const profile_path = "agent/settings.json";
    const project_path = ".pi/settings.json";
    const local = "{\"retry\":{\"provider\":{\"timeoutMs\":1000}}}";
    const project_only = "{\"retry\":{\"provider\":{\"timeoutMs\":60000}}}";
    try ctx.answers(&.{"unused offline answer"});
    try ctx.write(project_path, project_only);
    const req = "{\"type\":\"get_state\"}\n";
    const ignored = try ctx.rpc(req, &.{"--approve"});
    try std.testing.expectEqual(@as(usize, 1), ignored.len);
    const unchanged = try Case.data(ignored[0]);
    try std.testing.expect(unchanged == .object and !unchanged.object.contains("requestTimeoutMs"));

    try ctx.write(profile_path, local);
    const applied = try ctx.rpc(req, &.{"--approve"});
    try std.testing.expectEqual(@as(usize, 1), applied.len);
    try std.testing.expectEqual(@as(i64, 1000), try Case.number(try Case.data(applied[0]), "requestTimeoutMs"));
    const overridden = try ctx.rpc(req, &.{ "--approve", "--request-timeout-ms", "2500" });
    try std.testing.expectEqual(@as(usize, 1), overridden.len);
    try std.testing.expectEqual(@as(i64, 2500), try Case.number(try Case.data(overridden[0]), "requestTimeoutMs"));

    // The mock profile witnesses establish precedence. The local stalled
    // transport independently proves the configured limit really cancels.
    var gate = Endpoint.Gate{};
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &.{.{
        .body = "",
        .content_type = "text/event-stream",
        .silent_until_gate = true,
        .wait_gate = &gate,
        .extra_length = 100,
    }});
    defer server.destroy();
    const out = ctx.pi(&.{
        "--provider", "openai",                 "--base-url", url,                    "--api-key",        "dummy", "--approve",
        "--session",  "profile-deadline.jsonl", "--retries",  "2",                    "--retry-delay-ms", "10",    "--mode",
        "json",       "--event-format",         "pi",         "bounded profile only",
    }, .{ .mock = false, .success = false });
    gate.release();
    const stopped = try out;
    try Case.contains(stopped.stderr, "ProviderTimeout");
    const result = try ctx.jsonLines(stopped.stdout);
    try std.testing.expect(result.len > 0);
    try std.testing.expectEqualStrings("ProviderTimeout", try Case.text(result[result.len - 1], "error"));
    try std.testing.expectEqual(@as(usize, 0), (try ctx.pick(result, "type", "auto_retry_start")).len);
    try std.testing.expect(!(try ctx.exists("profile-deadline.jsonl")));
    try std.testing.expectEqual(@as(usize, 1), (try server.finish()).len);
    try std.testing.expect(!gate.expired.load(.acquire));
    try std.testing.expectEqualStrings(local, try ctx.read(profile_path));
    try std.testing.expectEqualStrings(project_only, try ctx.read(project_path));

    try ctx.write(profile_path, "{\"retry\":{\"provider\":{\"timeoutMs\":0}}}");
    const refused = try ctx.pi(&.{ "-p", "not sent" }, .{ .success = false });
    try Case.contains(refused.stderr, "InvalidRetryProviderTimeout");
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

fn deepseekText(ctx: *Case) !void {
    const t = std.testing;
    try ctx.env.put("PI_API_KEY", "dummy-value-not-a-credential");
    const missing = try ctx.pi(&.{ "auth", "check", "--provider", "deepseek", "--json" }, .{ .mock = false, .success = false });
    try t.expectEqualStrings("not_ready", try Case.text(try ctx.parse(missing.stdout), "status"));
    try Case.absent(missing.stdout, "dummy-value-not-a-credential");
    try ctx.env.put("DEEPSEEK_API_KEY", "NOT-A-KEY");
    const present = try ctx.pi(&.{ "auth", "check", "--provider", "deepseek", "--json" }, .{ .mock = false });
    try t.expectEqualStrings("ready", try Case.text(try ctx.parse(present.stdout), "status"));
    try Case.absent(present.stdout, "NOT-A-KEY");
    try Case.absent(present.stderr, "NOT-A-KEY");

    var endpoint: Endpoint = undefined;
    const url = try endpoint.create(ctx, &.{
        .{ .body = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"owned text answer\"}}]}" },
        .{ .body = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"custom descriptor answer\"}}]}" },
        .{ .body =
        \\{"choices":[{"finish_reason":"tool_calls","message":{"content":null,"tool_calls":[
        \\{"id":"unrequested","type":"function","function":{"name":"read","arguments":"{\"path\":\"owned-provider-fixture.txt\"}"}}
        \\]}}]}
        },
        .{ .content_type = "text/event-stream", .body = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"mapped stream\"},\"finish_reason\":\"stop\"}]}\r\n\r\ndata: [DONE]\r\n\r\n" },
    });
    defer endpoint.destroy();
    if (!Case.localBase(url)) return error.NonLoopbackFixture;
    const fake = &[_][]const u8{ "--provider", "deepseek", "--base-url", url, "--no-session" };
    const no_key = try ctx.pi(try concat(ctx, &.{ fake, &.{ "--no-tools", "-p", "held" } }), .{ .mock = false, .success = false });
    try Case.contains(no_key.stderr, "CustomBaseRequiresExplicitKey");
    const no_tool_opt = try ctx.pi(try concat(ctx, &.{ fake, &.{ "--api-key", "dummy", "-p", "held" } }), .{ .mock = false, .success = false });
    try Case.contains(no_tool_opt.stderr, "DeepSeekTextRequiresNoTools");
    const no_thinking = try ctx.pi(try concat(ctx, &.{ fake, &.{ "--api-key", "dummy", "--no-tools", "--thinking", "high", "-p", "held" } }), .{ .mock = false, .success = false });
    try Case.contains(no_thinking.stderr, "DeepSeekTextRequiresThinkingOff");
    const answer = try ctx.pi(try concat(ctx, &.{ fake, &.{ "--api-key", "dummy", "--no-tools", "--max-output-tokens", "48", "-p", "exact synthetic message" } }), .{ .mock = false });
    try t.expectEqualStrings("owned text answer\n", answer.stdout);

    // The newly reserved name cannot invalidate an older explicit custom
    // descriptor, borrow its credential from another scope, or substitute
    // the built-in model/parameters for the owner's declared model.
    const catalog = try std.fmt.allocPrint(ctx.a, "{{\"providers\":{{\"deepseek\":{{\"baseUrl\":\"{s}\",\"api\":\"openai-completions\",\"models\":[{{\"id\":\"proxy-fixture\"}}]}}}}}}", .{url});
    try ctx.write("existing-deepseek.json", catalog);
    const custom = try ctx.pi(&.{ "--provider", "deepseek", "--models-file", "existing-deepseek.json", "--model", "proxy-fixture", "--api-key", "test-key", "--no-tools", "--no-session", "-p", "custom message" }, .{ .mock = false });
    try t.expectEqualStrings("custom descriptor answer\n", custom.stdout);

    try ctx.write("owned-provider-fixture.txt", "do not execute a provider tool");
    const unsolicited = try ctx.pi(try concat(ctx, &.{ fake, &.{ "--api-key", "dummy", "--no-tools", "-p", "no tool call" } }), .{ .mock = false, .success = false });
    try Case.contains(unsolicited.stderr, "DeepSeekUnexpectedToolCall");
    try Case.absent(unsolicited.stdout, "do not execute a provider tool");
    const streamed = try ctx.pi(try concat(ctx, &.{ fake, &.{ "--api-key", "dummy", "--no-tools", "--stream", "-p", "synthetic stream" } }), .{ .mock = false });
    try t.expectEqualStrings("mapped stream\n", streamed.stdout);
    const got = try endpoint.finish();
    try t.expectEqual(@as(usize, 4), got.len);
    try t.expectEqualStrings("/chat/completions", got[0].target);
    try t.expectEqualStrings("Bearer dummy", got[0].header("authorization") orelse return error.MissingHeader);
    try t.expectEqualStrings("deepseek-flash", try Case.text(got[0].body, "model"));
    try t.expectEqualStrings("disabled", try Case.text(try Case.field(got[0].body, "thinking"), "type"));
    try t.expectEqual(@as(i64, 48), try Case.number(got[0].body, "max_tokens"));
    try t.expect(got[0].body.object.get("tools") == null and got[0].body.object.get("max_completion_tokens") == null);
    try t.expectEqualStrings("Bearer test-key", got[1].header("authorization") orelse return error.MissingHeader);
    try t.expectEqualStrings("proxy-fixture", try Case.text(got[1].body, "model"));
    try t.expect(got[1].body.object.get("thinking") == null);
    try t.expect(try Case.truth(got[3].body, "stream"));
    try t.expectEqualStrings("disabled", try Case.text(try Case.field(got[3].body, "thinking"), "type"));
}

fn chatVisibleBlocks(ctx: *Case) !void {
    const collected = "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"visible alpha\"},{\"type\":\"reasoning\",\"text\":\"nonvisible fixture marker\"},{\"type\":\"output_text\",\"text\":\"visible beta\"}]},\"finish_reason\":\"stop\"}]}";
    const hidden_only = "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"reasoning\",\"text\":\"hidden-only fixture marker\"}]},\"finish_reason\":\"stop\"}]}";
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &.{ .{ .body = collected }, .{ .body = hidden_only } });
    defer server.destroy();
    const args = &.{ "--provider", "openai", "--api", "openai-completions", "--base-url", url, "--api-key", "dummy", "--no-tools", "--no-session", "-p", "inert visible text fixture" };
    const answer = try ctx.pi(args, .{ .mock = false });
    try Case.contains(answer.stdout, "visible alpha");
    try Case.contains(answer.stdout, "visible beta");
    try Case.absent(answer.stdout, "nonvisible fixture marker");
    try Case.absent(answer.stderr, "nonvisible fixture marker");
    const denied = try ctx.pi(args, .{ .mock = false, .success = false });
    try Case.contains(denied.stderr, "EmptyResponse");
    try Case.absent(denied.stdout, "hidden-only fixture marker");
    try Case.absent(denied.stderr, "hidden-only fixture marker");
    const seen = try server.finish();
    try std.testing.expectEqual(@as(usize, 2), seen.len);
    for (seen) |post| try std.testing.expectEqualStrings("/chat/completions", post.target);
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

const NamedTextSpec = struct {
    provider: []const u8,
    key: []const u8,
    model: []const u8,
    limit_field: []const u8 = "max_tokens",
    disables_thinking: bool = false,
    separate_reasoning: bool = false,
};

fn hardwareTextRoutes(ctx: *Case) !void {
    return checkTextRoutes(ctx, &.{
        .{ .provider = "cerebras", .key = "CEREBRAS_API_KEY", .model = "gpt-oss-120b", .limit_field = "max_completion_tokens" },
        .{ .provider = "nvidia", .key = "NVIDIA_API_KEY", .model = "meta/llama-3.1-8b-instruct" },
    });
}

fn openRouterTextRoute(ctx: *Case) !void {
    try checkTextRoutes(ctx, &.{.{ .provider = "openrouter", .key = "OPENROUTER_API_KEY", .model = "openai/gpt-oss-20b" }});
}

fn huggingFaceTextRoute(ctx: *Case) !void {
    try checkTextRoutes(ctx, &.{
        .{ .provider = "huggingface", .key = "HF_TOKEN", .model = "zai-org/GLM-5.3" },
        .{ .provider = "huggingface", .key = "HF_TOKEN", .model = "google/gemma-4-31B-it:cerebras" },
    });
}

fn fireworksTextRoute(ctx: *Case) !void {
    try checkTextRoutes(ctx, &.{.{ .provider = "fireworks", .key = "FIREWORKS_API_KEY", .model = "accounts/fireworks/models/glm-5p3-flash" }});
}

fn togetherTextRoute(ctx: *Case) !void {
    try checkTextRoutes(ctx, &.{.{ .provider = "together", .key = "TOGETHER_API_KEY", .model = "meta-models/Muse-Glimmer-30B" }});
}

fn vercelGatewayTextRoute(ctx: *Case) !void {
    try checkTextRoutes(ctx, &.{.{ .provider = "vercel-ai-gateway", .key = "AI_GATEWAY_API_KEY", .model = "anthropic/claude-sonnet-5" }});
}

fn openCodeConsoleTextRoute(ctx: *Case) !void {
    try checkTextRoutes(ctx, &.{.{ .provider = "opencode", .key = "OPENCODE_API_KEY", .model = "glm-5.3" }});
}

fn xiaomiTextRoute(ctx: *Case) !void {
    try checkTextRoutes(ctx, &.{
        .{ .provider = "xiaomi", .key = "XIAOMI_API_KEY", .model = "mimo-v2.6-pro", .limit_field = "max_completion_tokens", .disables_thinking = true },
        .{ .provider = "xiaomi", .key = "XIAOMI_API_KEY", .model = "mimo-v2.6-flash", .limit_field = "max_completion_tokens", .disables_thinking = true },
    });
}

fn basetenTextRoute(ctx: *Case) !void {
    try checkTextRoutes(ctx, &.{
        .{ .provider = "baseten", .key = "BASETEN_API_KEY", .model = "openai/gpt-oss-120b" },
        .{ .provider = "baseten", .key = "BASETEN_API_KEY", .model = "meta-models/muse-spark-open" },
    });
}

fn miniMaxTextRoute(ctx: *Case) !void {
    try ctx.env.put("MINIMAX_CN_API_KEY", "dummy");
    defer _ = ctx.env.swapRemove("MINIMAX_CN_API_KEY");
    try checkTextRoutes(ctx, &.{
        .{ .provider = "minimax", .key = "MINIMAX_API_KEY", .model = "MiniMax-M4", .limit_field = "max_completion_tokens", .separate_reasoning = true },
        .{ .provider = "minimax", .key = "MINIMAX_API_KEY", .model = "MiniMax-M3.1-Flash", .limit_field = "max_completion_tokens", .separate_reasoning = true },
    });
}

fn xaiTextResponses(ctx: *Case) !void {
    const t = std.testing;
    const model = "grok-4.7";
    try ctx.env.put("PI_API_KEY", "dummy-value-not-a-credential");
    try ctx.env.put("OPENAI_API_KEY", "dummy");
    const auth = &.{ "auth", "check", "--provider", "xai", "--model", model, "--json" };
    const offline = try ctx.pi(auth, .{ .mock = false, .success = false });
    try Case.contains(offline.stdout, "credentials_not_configured");
    try ctx.env.put("XAI_API_KEY", "NOT-A-KEY");
    defer _ = ctx.env.swapRemove("XAI_API_KEY");
    const ready = try ctx.pi(auth, .{ .mock = false });
    try Case.contains(ready.stdout, "\"status\":\"ready\"");
    try Case.absent(ready.stdout, "NOT-A-KEY");
    try Case.absent(ready.stderr, "NOT-A-KEY");

    const reply = "{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"plain fixture answer\"}]}";
    const final = "{\"status\":\"completed\",\"output\":[" ++ reply ++ "]}";
    const unsolicited = "{\"status\":\"completed\",\"output\":[{\"type\":\"function_call\",\"call_id\":\"reply-fixture\",\"status\":\"completed\",\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"xai-no-effect.txt\\\",\\\"content\\\":\\\"fixture\\\"}\"}]}";
    const wire = @import("wire_stream_cases.zig");
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &.{
        .{ .body = final },
        try wire.stream(ctx, &.{
            "{\"type\":\"response.output_text.delta\",\"output_index\":0,\"content_index\":0,\"delta\":\"plain \"}",
            "{\"type\":\"response.output_text.delta\",\"output_index\":0,\"content_index\":0,\"delta\":\"fixture answer\"}",
            "{\"type\":\"response.completed\",\"response\":" ++ final ++ "}",
        }),
        .{ .body = unsolicited },
        try wire.stream(ctx, &.{"{\"type\":\"response.completed\",\"response\":" ++ unsolicited ++ "}"}),
    });
    defer server.destroy();
    const common: []const []const u8 = &.{ "--provider", "xai", "--model", model, "--base-url", url, "--no-tools", "--no-session" };
    const no_key = try ctx.pi(try concat(ctx, &.{ common, &.{ "-p", "ambient rejected" } }), .{ .mock = false, .success = false });
    try Case.contains(no_key.stderr, "CustomBaseRequiresExplicitKey");
    const safe = try concat(ctx, &.{ common, &.{ "--api-key", "test-key" } });
    const bad_api = try ctx.pi(try concat(ctx, &.{ safe, &.{ "--api", "openai-completions", "-p", "wrong wire" } }), .{ .mock = false, .success = false });
    try Case.contains(bad_api.stderr, "ProviderTextRequiresResponses");
    const bad_reasoning = try ctx.pi(try concat(ctx, &.{ safe, &.{ "--thinking", "high", "-p", "out of scope" } }), .{ .mock = false, .success = false });
    try Case.contains(bad_reasoning.stderr, "ProviderTextRequiresThinkingOff");
    const collected = try ctx.pi(try concat(ctx, &.{ safe, &.{ "--max-output-tokens", "77", "-p", "collect" } }), .{ .mock = false });
    const streamed = try ctx.pi(try concat(ctx, &.{ safe, &.{ "--stream", "-p", "stream" } }), .{ .mock = false });
    try Case.contains(collected.stdout, "plain fixture answer");
    try Case.contains(streamed.stdout, "plain fixture answer");
    for ([_][]const []const u8{ &.{ "-p", "inert" }, &.{ "--stream", "-p", "inert" } }) |mode| {
        const denied = try ctx.pi(try concat(ctx, &.{ safe, mode }), .{ .mock = false, .success = false });
        try Case.contains(denied.stderr, "ProviderUnexpectedToolCall");
        try Case.absent(denied.stdout, "test-key");
        try t.expect(!(try ctx.exists("xai-no-effect.txt")));
    }
    const posts = try server.finish();
    try t.expectEqual(@as(usize, 4), posts.len);
    for (posts) |post| {
        try t.expectEqualStrings("/responses", post.target);
        try t.expectEqualStrings("Bearer test-key", post.header("authorization") orelse return error.MissingHeader);
        try t.expectEqualStrings(model, try Case.text(post.body, "model"));
        try t.expect(!(try Case.truth(post.body, "store")));
        try t.expect(post.body.object.get("previous_response_id") == null);
        try t.expect(post.body.object.get("tools") == null);
        try Case.absent(post.bytes, "NOT-A-KEY");
        try Case.absent(post.bytes, "dummy-value-not-a-credential");
    }
    try t.expectEqual(@as(i64, 77), try Case.number(posts[0].body, "max_output_tokens"));
    try t.expect(try Case.truth(posts[1].body, "stream"));
}

fn checkTextRoutes(ctx: *Case, specs: []const NamedTextSpec) !void {
    const t = std.testing;
    try ctx.env.put("PI_API_KEY", "dummy-value-not-a-credential");
    try ctx.env.put("OPENAI_API_KEY", "dummy");
    const success: Endpoint.Reply = .{ .body = "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"collected scoped reply\"},\"finish_reason\":\"stop\"}]}" };
    const streamed = try @import("wire_stream_cases.zig").stream(ctx, &.{
        "{\"choices\":[{\"delta\":{\"content\":\"streamed scoped reply\"},\"finish_reason\":\"stop\"}]}",
        "[DONE]",
    });
    const emitted: Endpoint.Reply = .{ .body = "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"tool_calls\":[{\"id\":\"one\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"not-written.txt\\\",\\\"content\\\":\\\"synthetic\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}" };
    for (specs) |spec| {
        const auth = &.{ "auth", "check", "--provider", spec.provider, "--model", spec.model, "--json" };
        const missing = try ctx.pi(auth, .{ .mock = false, .success = false });
        try Case.contains(missing.stdout, "credentials_not_configured");
        try Case.absent(missing.stdout, "dummy");
        try ctx.env.put(spec.key, "NOT-A-KEY");
        const present = try ctx.pi(auth, .{ .mock = false });
        try Case.contains(present.stdout, "\"status\":\"ready\"");
        try Case.absent(present.stdout, "NOT-A-KEY");
        try Case.absent(present.stderr, "NOT-A-KEY");

        var fixture: Endpoint = undefined;
        const normal = if (spec.separate_reasoning) Endpoint.Reply{ .body = "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"reasoning_content\":\"inert separate marker\",\"content\":\"collected scoped reply\"},\"finish_reason\":\"stop\"}]}" } else success;
        const chunks = if (spec.separate_reasoning) try @import("wire_stream_cases.zig").stream(ctx, &.{
            "{\"choices\":[{\"delta\":{\"role\":\"assistant\",\"reasoning_content\":\"inert separate marker\"},\"finish_reason\":null}]}",
            "{\"choices\":[{\"delta\":{\"content\":\"streamed \"},\"finish_reason\":null}]}",
            "{\"choices\":[{\"delta\":{\"content\":\"scoped reply\"},\"finish_reason\":\"stop\"}]}",
            "[DONE]",
        }) else streamed;
        const url = try fixture.create(ctx, &.{ normal, chunks, emitted, success });
        defer fixture.destroy();
        const common: []const []const u8 = &.{ "--provider", spec.provider, "--model", spec.model, "--base-url", url, "--no-session", "--no-tools" };
        const implicit = try ctx.pi(try concat(ctx, &.{ common, &.{ "-p", "no ambient custom key" } }), .{ .mock = false, .success = false });
        try Case.contains(implicit.stderr, "CustomBaseRequiresExplicitKey");
        const valid = try concat(ctx, &.{ common, &.{ "--api-key", "test-key" } });
        const rejected_api = try ctx.pi(try concat(ctx, &.{ valid, &.{ "--api", "openai-responses", "-p", "bad api" } }), .{ .mock = false, .success = false });
        try Case.contains(rejected_api.stderr, "ProviderTextRequiresChatCompletions");
        const rejected_thinking = try ctx.pi(try concat(ctx, &.{ valid, &.{ "--thinking", "high", "-p", "bad thinking" } }), .{ .mock = false, .success = false });
        try Case.contains(rejected_thinking.stderr, "ProviderTextRequiresThinkingOff");
        const a = try ctx.pi(try concat(ctx, &.{ valid, &.{ "--max-output-tokens", "77", "-p", "plain" } }), .{ .mock = false });
        const b = try ctx.pi(try concat(ctx, &.{ valid, &.{ "--stream", "-p", "stream" } }), .{ .mock = false });
        const c = try ctx.pi(try concat(ctx, &.{ valid, &.{ "-p", "inert tool" } }), .{ .mock = false, .success = false });
        try Case.contains(a.stdout, "collected scoped reply");
        try Case.contains(b.stdout, "streamed scoped reply");
        if (spec.separate_reasoning) {
            for ([_][]const u8{ a.stdout, a.stderr, b.stdout, b.stderr }) |out| try Case.absent(out, "inert separate marker");
        }
        try Case.contains(c.stderr, "ProviderUnexpectedToolCall");
        try t.expect(!(try ctx.exists("not-written.txt")));

        // A custom descriptor previously named after this provider is not
        // shadowed or silently upgraded into a first-party credential path.
        const descriptor = try std.fmt.allocPrint(ctx.a, "{{\"providers\":{{\"{s}\":{{\"baseUrl\":\"{s}\",\"api\":\"openai-completions\",\"models\":[{{\"id\":\"custom-fixture\"}}]}}}}}}", .{ spec.provider, url });
        try ctx.write("text-route-existing.json", descriptor);
        const legacy = try ctx.pi(&.{ "--provider", spec.provider, "--models-file", "text-route-existing.json", "--model", "custom-fixture", "--api-key", "test-key", "--no-tools", "--no-session", "-p", "custom" }, .{ .mock = false });
        try Case.contains(legacy.stdout, "collected scoped reply");

        const posts = try fixture.finish();
        try t.expectEqual(@as(usize, 4), posts.len);
        for (posts, 0..) |record, index| {
            try t.expectEqualStrings("/chat/completions", record.target);
            try t.expectEqualStrings("Bearer test-key", record.header("authorization") orelse return error.MissingHeader);
            try t.expectEqualStrings(if (index == 3) "custom-fixture" else spec.model, try Case.text(record.body, "model"));
            try Case.absent(record.target, "test-key");
            try Case.absent(record.bytes, "test-key");
            try Case.absent(record.bytes, "NOT-A-KEY");
            if (spec.disables_thinking and index != 3) {
                try t.expectEqualStrings("disabled", try Case.text(try Case.field(record.body, "thinking"), "type"));
                try t.expect(record.body.object.get("max_tokens") == null);
            } else try t.expect(record.body.object.get("thinking") == null);
        }
        try t.expectEqual(@as(i64, 77), try Case.number(posts[0].body, spec.limit_field));
        try t.expect(try Case.truth(posts[1].body, "stream"));
        try t.expect(posts[1].body.object.get("stream_options") == null and posts[1].body.object.get("tools") == null);
        _ = ctx.env.swapRemove(spec.key);
    }
}
