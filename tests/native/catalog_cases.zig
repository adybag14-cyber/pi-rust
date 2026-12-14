//! Exact offline catalog projection and synthetic endpoint/selection guards.
const std = @import("std");
const Case = @import("case.zig");
const Endpoint = @import("loopback.zig");
const Json = Case.Json;
const Output = @import("process.zig").Output;
const enc = @import("history_cases.zig").enc;
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const text = Case.text;
const field = Case.field;
const truth = Case.truth;
const num = Case.number;
const at = Case.at;
const has = Case.contains;
const not = Case.absent;
const pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
const image = "{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"" ++ pixel ++ "\"}";
const path = "fixture.json";
const stats_req = "{\"type\":\"get_session_stats\"}\n";
const complete = "{\"choices\":[{\"message\":{\"content\":\"ok\"}}]}";

pub const cases = .{
    .{ "test_offline_catalog_projection_and_endpoint_overrides", published },
    .{ "test_exact_serialized_request_caps_stop_all_codecs_before_connecting", requested },
    .{ "test_model_capabilities_and_limits_are_replaced_not_inherited_on_change", caps },
    .{ "test_record_once_estimates_from_model_rates_and_never_apply_after_switch", pricing },
    .{ "test_model_image_contract_follows_selection_without_overriding_global_policy", modelImages },
    .{ "test_catalog_rejects_invalid_limits_modalities_and_tiers", invalid },
    .{ "test_explicit_catalog_uses_scoped_key_and_model", custom },
    .{ "test_catalog_credentials_and_dangerous_overrides_are_rejected", refused },
};

fn hide(p: Output, marker: []const u8) !void {
    try not(p.stdout, marker);
    try not(p.stderr, marker);
}

fn noField(row: Json, key: []const u8) !void {
    try expect(row == .object and row.object.get(key) == null);
}

fn save(ctx: *Case, url: []const u8, models: []const u8) !void {
    if (!Case.localBase(url)) return error.ExpectedFixtureEndpoint;
    const endpoint = try enc(ctx, url);
    const table = try std.mem.concat(ctx.a, u8, &.{ "{\"providers\":{\"local\":{\"baseUrl\":", endpoint, ",\"api\":\"openai-completions\",\"models\":[", models, "]}}}" });
    try ctx.write(path, table);
}

fn local(ctx: *Case, args: []const []const u8, input: []const u8, allowed: bool) !Output {
    const all = try std.mem.concat(ctx.a, []const u8, &.{ &.{ "--models-file", path, "--provider", "local", "--api-key", "dummy", "--no-session" }, args });
    return ctx.pi(all, .{ .input = input, .mock = false, .success = allowed });
}

fn published(ctx: *Case) !void {
    const out = try ctx.pi(&.{ "--list-models", "--mode", "json", "--offline" }, .{ .mock = false });
    const rows = try ctx.jsonLines(out.stdout);
    const actual = try ctx.pick(rows, "catalogSource", "@earendil-works/pi-ai@1.10.0");
    const pinned = try ctx.parse(@embedFile("model-catalog-pin"));
    try expect(pinned == .array and pinned.array.items.len == 82 and actual.len == 82);
    var keys: std.StringHashMapUnmanaged(void) = .empty;
    for (rows) |row| {
        const key = try std.fmt.allocPrint(ctx.a, "{s}\x00{s}", .{ try text(row, "provider"), try text(row, "id") });
        const slot = try keys.getOrPut(ctx.a, key);
        try expect(!slot.found_existing);
    }
    for (pinned.array.items) |model| {
        const id = try text(model, "id");
        const provider = try text(model, "provider");
        var found: ?Json = null;
        for (actual) |row| {
            if (!Case.eql(id, try text(row, "id")) or !Case.eql(provider, try text(row, "provider"))) continue;
            try expect(found == null);
            found = try ctx.parse(try enc(ctx, row));
        }
        var seen = found orelse return error.UnknownPublishedModel;
        try expect(seen == .object and seen.object.orderedRemove("catalogSource"));
        try expect(Case.jsonEqual(model, seen));
    }
    try not(out.stdout, "baseUrl");
    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{});
    defer fixture.destroy();
    const rpc = try ctx.pi(&.{ "--provider", "openai", "--base-url", url, "--api-key", "dummy", "--no-session", "--mode", "rpc" }, .{
        .input = "{\"type\":\"get_state\"}\n{\"type\":\"get_available_models\"}\n",
        .mock = false,
    });
    const results = try ctx.jsonLines(rpc.stdout);
    try expect(results.len == 2);
    try not(rpc.stdout, url);
    const live = try field(try Case.data(results[0]), "model");
    const models = try field(try Case.data(results[1]), "models");
    try expect(models == .array);
    try overridden(live);
    for (models.array.items) |row| try overridden(row);
    try expect((try fixture.finish()).len == 0);
}

fn overridden(row: Json) !void {
    try eql("openai-completions", try text(row, "api"));
    try noField(row, "cost");
    try noField(row, "contextWindow");
}

fn requested(ctx: *Case) !void {
    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{});
    defer fixture.destroy();
    for ([_]struct { name: []const u8, flags: []const []const u8 }{
        .{ .name = "openai", .flags = &.{} },    .{ .name = "openai", .flags = &.{ "--api", "openai-responses" } },
        .{ .name = "anthropic", .flags = &.{} }, .{ .name = "google", .flags = &.{} },
    }) |provider| {
        for ([_][]const []const u8{ &.{}, &.{"--stream"} }) |mode| {
            const argv = try std.mem.concat(ctx.a, []const u8, &.{
                &.{ "--provider", provider.name, "--base-url", url, "--api-key", "dummy", "--max-request-bytes", "32", "--retries", "1", "--no-session" },
                provider.flags,
                mode,
                &.{ "-p", "small" },
            });
            try has((try ctx.pi(argv, .{ .mock = false, .success = false })).stderr, "PromptTooLarge");
        }
    }
    try expect((try fixture.finish()).len == 0);
    for ([_][]const u8{ "0", "-1", "1000000001" }) |value| _ = try ctx.pi(&.{ "--max-request-bytes", value, "-p", "x" }, .{ .success = false });
}

fn caps(ctx: *Case) !void {
    const tiny = "{\"id\":\"tiny\",\"reasoning\":false,\"inputLimits\":{\"maxRequestBytes\":12}}";
    const vision = "{\"id\":\"vision\",\"reasoning\":true,\"thinkingLevelMap\":{\"off\":null,\"minimal\":null,\"xhigh\":\"xhigh\",\"max\":null},\"input\":[\"text\",\"image\"],\"inputLimits\":{\"images\":{\"maxPerRequest\":1}}}";
    const second = "," ++ vision ++ ",{\"id\":\"unknown\"}";
    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{.{ .body = complete }});
    defer fixture.destroy();
    try save(ctx, url, tiny ++ second);
    const call =
        \\{"type":"get_available_thinking_levels"}
        \\{"type":"get_state"}
        \\{"type":"prompt","message":"denied"}
        \\{"type":"set_model","provider":"local","modelId":"vision"}
        \\{"type":"get_available_thinking_levels"}
        \\{"type":"get_state"}
        \\
    ++ "{\"type\":\"prompt\",\"message\":\"rejected\",\"images\":[" ++ image ++ "," ++ image ++ "]}\n" ++
        \\{"type":"set_model","provider":"local","modelId":"unknown"}
        \\{"type":"get_available_thinking_levels"}
        \\{"type":"get_state"}
        \\{"type":"prompt","message":"accepted"}
        \\
    ;
    const r = try local(ctx, &.{ "--max-request-bytes", "8192", "--no-tools", "--mode", "rpc" }, call, true);
    const rows = try ctx.jsonLines(r.stdout);
    const levels = try ctx.pick(rows, "command", "get_available_thinking_levels");
    try expect(levels.len == 3);
    try ctx.expectJson("[\"off\"]", try field(try Case.data(levels[0]), "modelLevels"));
    try ctx.expectJson("[\"low\",\"medium\",\"high\",\"xhigh\"]", try field(try Case.data(levels[1]), "modelLevels"));
    try noField(try Case.data(levels[2]), "modelLevels");
    for (levels) |row| try eql("prompt-guidance", try text(try Case.data(row), "mode"));
    const states = try ctx.pick(rows, "command", "get_state");
    try expect(states.len == 3);
    for (states, [_]i64{ 12, 8192, 8192 }) |row, limit| try expect(try num(try Case.data(row), "maxRequestBytes") == limit);
    const errors = try ctx.pick(rows, "type", "error");
    try expect(errors.len == 2);
    try eql("PromptTooLarge", try text(errors[0], "error"));
    try eql("ImageLimitExceeded", try text(errors[1], "error"));
    const seen = try fixture.finish();
    try expect(seen.len == 1);
    try eql("unknown", try text(seen[0].body, "model"));
    try not(seen[0].bytes, "denied");
    try not(seen[0].bytes, "rejected");
    inline for (.{
        "{\"id\":\"invalid\",\"inputLimits\":{\"maxRequestBytes\":0}}",
        "{\"id\":\"invalid\",\"thinkingLevelMap\":{\"high\":\"bad-data\"}}",
        "{\"id\":\"invalid\",\"thinkingLevelMap\":{\"invalid\":\"high\"}}",
        "{\"id\":\"invalid\",\"thinkingLevelMap\":[]}",
    }) |item| {
        try save(ctx, url, item ++ second);
        try hide(try ctx.pi(&.{ "--models-file", path, "--list-models", "--mode", "json" }, .{ .mock = false, .success = false }), "bad-data");
    }
}

fn sameAmount(row: Json, key: []const u8, expected: f64) !void {
    const val = try field(row, key);
    try expect(val == .float);
    try std.testing.expectApproxEqAbs(expected, val.float, 1e-10);
}

fn pricing(ctx: *Case) !void {
    const reply: Endpoint.Reply = .{ .body = "{\"choices\":[{\"message\":{\"content\":\"ok\"}}],\"usage\":{\"prompt_tokens\":21,\"completion_tokens\":4,\"prompt_tokens_details\":{\"cached_tokens\":3}}}" };
    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{ reply, reply });
    defer fixture.destroy();
    try save(ctx, url, "{\"id\":\"priced\",\"cost\":{\"input\":2,\"output\":3,\"cacheRead\":1,\"tiers\":[{\"inputTokensAbove\":20,\"input\":5,\"output\":8,\"cacheRead\":2}]}},{\"id\":\"other\"}");
    const prompt = "{\"type\":\"prompt\",\"message\":\"hello\"}\n";
    const ask = prompt ++ stats_req ++ "{\"type\":\"export_jsonl\",\"outputPath\":\"priced.jsonl\"}\n{\"type\":\"set_model\",\"modelId\":\"other\",\"provider\":\"local\"}\n" ++ prompt ++ stats_req;
    const out = try local(ctx, &.{ "--mode", "rpc" }, ask, true);
    const records = try ctx.pick(try ctx.jsonLines(out.stdout), "type", "response");
    try expect(records.len == 6);
    for (records) |row| try expect(try truth(row, "success"));
    const first = try Case.data(records[1]);
    const last = try Case.data(records[5]);
    const seen = try fixture.finish();
    try expect(seen.len == 2);
    try eql("priced", try text(seen[0].body, "model"));
    try eql("other", try text(seen[1].body, "model"));
    try sameAmount(first, "cost", 128e-6);
    try expect(try num(first, "providerBilledRecords") == 0);
    try eql("estimated", try text(first, "costBasis"));
    try expect(try field(last, "cost") == .null);
    try expect(try num(last, "costRecords") == 1);
    try eql("unknown", try text(last, "costBasis"));
    const rows = try ctx.jsonLines(try ctx.read("priced.jsonl"));
    var assistant: ?Json = null;
    for (rows) |row| {
        if (row != .object) continue;
        const item = row.object.get("message") orelse continue;
        if (Case.eql(try text(item, "role"), "assistant")) {
            assistant = item;
            break;
        }
    }
    const amount = try field(try field(assistant orelse return error.NoRecordedAssistant, "usage"), "cost");
    try eql("local", try text(amount, "estimateSource"));
    try expect(!try truth(amount, "totalFromProvider"));
    try sameAmount(amount, "cacheRead", 6e-6);
    try ctx.answers(&.{"not used"});
    const restored = try ctx.rpc(stats_req, &.{ "--session", "priced.jsonl", "--no-session" });
    try expect(restored.len == 1);
    const replay = try Case.data(restored[0]);
    try eql("estimated", try text(replay, "costBasis"));
    try expect(Case.jsonEqual(try field(replay, "cost"), try field(first, "cost")));
}

fn modelImages(ctx: *Case) !void {
    const descriptor = "{\"id\":\"words\",\"input\":[\"text\"],\"contextWindow\":4096,\"maxTokens\":2048,\"reasoning\":false,\"cost\":{\"input\":0.2,\"output\":0.4}}";
    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{.{ .body = complete }});
    defer fixture.destroy();
    try save(ctx, url, descriptor ++ ",{\"id\":\"draw\",\"input\":[\"text\",\"image\"]}");
    const d = std.base64.standard.Decoder;
    const png = try ctx.a.alloc(u8, try d.calcSizeForSlice(pixel));
    try d.decode(png, pixel);
    try ctx.write("tiny.png", png);
    _ = try local(ctx, &.{ "@tiny.png", "-p", "ignored" }, "", false);
    const ask = "{\"type\":\"prompt\",\"message\":\"inspect\",\"images\":[" ++ image ++ "]}\n";
    const plan = "{\"type\":\"get_state\"}\n" ++ ask ++ "{\"type\":\"set_model\",\"modelId\":\"draw\",\"provider\":\"local\"}\n" ++ ask ++ "{\"type\":\"cycle_model\"}\n" ++ ask;
    const wanted = try ctx.parse(descriptor);
    try expect(wanted == .object);
    for ([_]bool{ true, false }) |allowed| {
        const p = try local(ctx, if (allowed) &.{ "--mode", "rpc" } else &.{ "--no-images", "--mode", "rpc" }, plan, true);
        const responses = try ctx.pick(try ctx.jsonLines(p.stdout), "type", "response");
        const status = [_]bool{ true, false, true, allowed, true, false };
        try expect(responses.len == status.len);
        for (responses, status) |row, valid| try expect(try truth(row, "success") == valid);
        const model = try field(try Case.data(responses[0]), "model");
        for (wanted.object.keys(), wanted.object.values()) |k, v| try expect(Case.jsonEqual(v, try field(model, k)));
        try hide(p, pixel);
    }
    const seen = try fixture.finish();
    try expect(seen.len == 1);
    try eql("draw", try text(seen[0].body, "model"));
}

fn invalid(ctx: *Case) !void {
    const root = "{\"providers\":{\"test\":{\"api\":\"openai-completions\",\"baseUrl\":\"https://example.invalid\",\"models\":[{\"id\":\"demo\",";
    inline for (.{
        "\"maxTokens\":20,\"contextWindow\":10", "\"maxTokens\":-1",                     "\"input\":[]",                                                                                                                                           "\"input\":[\"text\",\"text\"]",
        "\"input\":[\"text\",\"video\"]",        "\"cost\":{\"input\":-1,\"output\":0}", "\"cost\":{\"input\":1,\"output\":2,\"tiers\":[{\"inputTokensAbove\":100,\"input\":3,\"output\":4},{\"inputTokensAbove\":90,\"input\":4,\"output\":5}]}",
    }) |override| {
        try ctx.write(path, root ++ override ++ "}]}}}");
        _ = try ctx.pi(&.{ "--list-models", "--models-file", path }, .{ .mock = false, .success = false });
    }
}

fn custom(ctx: *Case) !void {
    var fixture: Endpoint = undefined;
    const reply: Endpoint.Reply = .{ .body = "{\"choices\":[{\"message\":{\"content\":\"local only\"}}]}" };
    const url = try fixture.create(ctx, &.{ reply, reply });
    defer fixture.destroy();
    const catalog = try enc(ctx, .{ .providers = .{ .lab = .{ .baseUrl = url, .api = "openai-completions", .models = .{
        .{ .id = "alpaca:8b", .name = "Alpaca" }, .{ .id = "tools/mini" },
    } } } });
    try ctx.write("models.json", catalog);
    try ctx.env.put("PI_API_KEY", "ambient-dummy");
    try ctx.env.put("LOCAL_FIXTURE_KEY", "explicit-dummy");
    const flags: []const []const u8 = &.{ "--models-file", "models.json", "--provider", "lab" };
    const list = try ctx.pi(&.{ "--models-file", "models.json", "--provider", "lab", "--list-models" }, .{ .mock = false });
    try has(list.stdout, "lab/alpaca:8b\tAlpaca");
    for ([_][]const []const u8{ &.{}, &.{ "--base-url", url }, &.{ "--api-key-env", "UNSET_FIXTURE" }, &.{ "--api-key", "test", "--model", "unlisted" } }) |extra| {
        const args = try std.mem.concat(ctx.a, []const u8, &.{ flags, extra, &.{ "-p", "hello" } });
        try hide(try ctx.pi(args, .{ .mock = false, .success = false }), "ambient-dummy");
    }
    const exp = try ctx.pi(try std.mem.concat(ctx.a, []const u8, &.{ flags, &.{ "--api-key-env", "LOCAL_FIXTURE_KEY", "--no-session", "-i", "--models", "lab/alpaca:8b:medium,tools/*:high" } }), .{
        .mock = false,
        .input = "/models\none\n/cycle-model previous\ntwo\n/model unknown\n/model\n/quit\n",
    });
    try has(exp.stdout, "lab/alpaca:8b:medium");
    try has(exp.stdout, "model=tools/mini");
    try hide(exp, "explicit-dummy");
    const received = try fixture.finish();
    try expect(received.len == 2);
    for (received, [_][]const u8{ "alpaca:8b", "tools/mini" }) |row, id| {
        try eql(id, try text(row.body, "model"));
        try eql("/chat/completions", row.target);
        try eql("Bearer explicit-dummy", row.header("Authorization") orelse return error.MissingFixtureHeader);
    }
}

fn refused(ctx: *Case) !void {
    const props = "\"baseUrl\":\"http://127.0.0.1:1\",\"api\":\"openai-completions\",";
    inline for (.{
        "{\"providers\":{\"openai\":{" ++ props ++ "\"models\":[{\"id\":\"one\"}]}}}",
        "{\"providers\":{\"custom\":{" ++ props ++ "\"models\":[{\"id\":\"one\"}],\"apiKey\":\"NOT-A-KEY\"}}}",
        "{\"providers\":{\"custom\":{" ++ props ++ "\"models\":[{\"id\":\"one\"}],\"headers\":{\"x-test\":\"abc\"}}}}",
        "{\"providers\":{\"custom\":{" ++ props ++ "\"models\":[{\"id\":\"test\",\"baseUrl\":\"unused\"}]}}}",
    }) |invalid_config| {
        try ctx.write(path, invalid_config);
        const out = try ctx.pi(&.{ "--models-file", path, "--list-models" }, .{ .mock = false, .success = false });
        try hide(out, "NOT-A-KEY");
    }
}
