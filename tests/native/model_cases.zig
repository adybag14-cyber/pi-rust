//! Model alias/scope observations and inert theme snapshot regression.
const std = @import("std");
const Case = @import("case.zig");
const Endpoint = @import("loopback.zig");
const Json = Case.Json;
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const text = Case.text;
const field = Case.field;
const truth = Case.truth;
const has = Case.contains;
const not = Case.absent;

pub const cases = .{
    .{ "test_model_explanation_is_order_independent_local_and_not_a_selection", explanation },
    .{ "test_model_explanation_labels_requested_thinking_separately_from_capability", explainRequestedThinking },
    .{ "test_foreground_model_alias_launch_rejects_unproved_authority_before_credentials", aliasLaunchDenied },
    .{ "test_scoped_model_listing_shows_local_text_limits_without_rewriting_custom_aliases", scopedCapabilityListing },
    .{ "test_cli_model_table_groups_case_distinct_providers_before_rank", modelTableExactProviderGrouping },
    .{ "test_model_patterns_case_order_and_scoped_rpc", patterns },
    .{ "test_model_scope_preserves_literal_router_tags_and_qualification", scopeLiteralTags },
    .{ "test_per_model_local_defaults_are_bounded_and_trust_gated", perModelDefaults },
    .{ "test_rpc_opt_in_thinking_state_events_follow_actual_changes", thinkingStateEvents },
    .{ "test_rpc_exact_scopes_are_atomic_preserve_startup_and_cycle_both_ways", atomicScopes },
    .{ "test_interactive_scope_edits_reset_and_bad_patterns_preserve_state", interactive },
    .{ "test_reload_replaces_theme_snapshot_only_after_success", themes },
    .{ "test_custom_base_rejects_ambient_credentials_and_logout_is_scoped", credentials },
};

fn aliasLaunchDenied(ctx: *Case) !void {
    const policy: []const []const u8 = &.{ "--register-model-alias", "quick", "--provider", "openai", "--api", "openai-responses", "--no-tools", "--no-mcp" };
    const explicit = try std.mem.concat(ctx.a, []const u8, &.{ policy, &.{ "--model", "gpt-4o" } });
    const invalid = [_]struct { args: []const []const u8, diagnostic: []const u8 }{
        .{ .args = policy, .diagnostic = "ModelAliasRequiresExplicitPhysicalModel" },
        .{ .args = try std.mem.concat(ctx.a, []const u8, &.{ explicit, &.{"--interactive"} }), .diagnostic = "ModelAliasRequiresForeground" },
        .{ .args = try std.mem.concat(ctx.a, []const u8, &.{ explicit, &.{ "--mode", "rpc" } }), .diagnostic = "ModelAliasRequiresForeground" },
        .{ .args = try std.mem.concat(ctx.a, []const u8, &.{ explicit, &.{ "--base-url", "http://127.0.0.1:65535/v1" } }), .diagnostic = "ModelAliasRequiresCanonicalResponses" },
        .{ .args = try std.mem.concat(ctx.a, []const u8, &.{ explicit, &.{ "--models-file", "not-opened.json" } }), .diagnostic = "ModelAliasRequiresCanonicalResponses" },
        .{ .args = try std.mem.concat(ctx.a, []const u8, &.{ explicit, &.{ "--register-model-alias", "second" } }), .diagnostic = "DuplicateModelAlias" },
        .{ .args = try std.mem.concat(ctx.a, []const u8, &.{ explicit, &.{ "--tools", "read" } }), .diagnostic = "ModelAliasRequiresNoTools" },
    };
    for (invalid) |fixture| {
        const result = try ctx.pi(fixture.args, .{ .mock = false, .success = false });
        try has(result.stderr, fixture.diagnostic);
        try std.testing.expectEqual(@as(usize, 0), result.stdout.len);
        try not(result.stderr, "OPENAI_API_KEY");
        try not(result.stderr, "not-opened.json");
    }
}

fn serialize(ctx: *Case, value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(ctx.a, value, .{});
}

fn args(ctx: *Case, endpoint: []const u8, options: []const []const u8) ![]const []const u8 {
    return std.mem.concat(ctx.a, []const u8, &.{ &.{ "--provider", "openai", "--base-url", endpoint, "--api-key", "dummy" }, options });
}

fn modelId(data: Json) ![]const u8 {
    return text(try field(data, "model"), "id");
}

fn lookup(ctx: *Case, endpoint: []const u8, name: []const u8, provider: ?[]const u8, want: []const u8) !void {
    const base = &.{ "--models-file", "reference.json", "--mode", "json", "--explain-model", name };
    const argv: []const []const u8 = if (provider) |id| try std.mem.concat(ctx.a, []const u8, &.{ base, &.{ "--provider", id } }) else base;
    const output = try ctx.pi(argv, .{ .mock = false });
    try not(output.stdout, endpoint);
    try not(output.stderr, endpoint);
    try ctx.expectJson(want, try ctx.parse(output.stdout));
}

fn explanation(ctx: *Case) !void {
    var fixture: Endpoint = undefined;
    const endpoint = try fixture.create(ctx, &.{});
    defer fixture.destroy();
    const Item = struct { id: []const u8 };
    const Provider = struct { api: []const u8 = "openai-completions", baseUrl: []const u8, models: []const Item };
    const A = [_][]const u8{ "shared", "vendor/exact", "vendor/new", "family-trial" };
    const B = [_][]const u8{ "shared", "vendor/new", "gw-b/free", "zz:free" };
    const V = [_][]const u8{ "exact", "family-model-20260701", "family-model", "foo:high", "foo", "model[1m]", "qwen/qwen3-coder:exacto" };
    const ids = [_][]const u8{ "gw-a", "gw-b", "vendor" };
    const lists = [_][]const []const u8{ &A, &B, &V };
    for ([_]bool{ false, true }) |backwards| {
        var providers: std.StringArrayHashMapUnmanaged(Json) = .empty;
        for (0..ids.len) |n| {
            const index = if (backwards) ids.len - n - 1 else n;
            const items = try ctx.a.alloc(Item, lists[index].len);
            for (items, 0..) |*row, j| row.* = .{ .id = lists[index][if (backwards) items.len - j - 1 else j] };
            const desc: Provider = .{ .baseUrl = endpoint, .models = items };
            try providers.put(ctx.a, ids[index], try ctx.parse(try serialize(ctx, desc)));
        }
        const config = try serialize(ctx, .{ .providers = Json{ .object = providers } });
        try ctx.write("reference.json", config);
        const checks = [_]struct { term: []const u8, provider: ?[]const u8 = null, data: []const u8 }{
            .{ .term = "shared", .data = "{\"status\":\"ambiguous\",\"candidates\":[{\"provider\":\"gw-a\",\"id\":\"shared\"},{\"provider\":\"gw-b\",\"id\":\"shared\"}]}" },
            .{ .term = "vendor/new:low", .data = "{\"status\":\"ambiguous\",\"thinkingLevel\":\"low\",\"candidates\":[{\"provider\":\"gw-a\",\"id\":\"vendor/new\"},{\"provider\":\"gw-b\",\"id\":\"vendor/new\"}]}" },
            .{ .term = "ShAreD:high", .provider = "GW-A", .data = "{\"status\":\"resolved\",\"model\":{\"provider\":\"gw-a\",\"id\":\"shared\"},\"thinkingLevel\":\"high\"}" },
            .{ .term = "vendor/exact", .data = "{\"status\":\"resolved\",\"model\":{\"provider\":\"vendor\",\"id\":\"exact\"}}" },
            .{ .term = "vendor/exact", .provider = "gw-a", .data = "{\"status\":\"resolved\",\"model\":{\"provider\":\"gw-a\",\"id\":\"vendor/exact\"}}" },
            .{ .term = "vendor/family", .data = "{\"status\":\"resolved\",\"model\":{\"provider\":\"vendor\",\"id\":\"family-model\"}}" },
            .{ .term = "vendor/foo:high", .data = "{\"status\":\"resolved\",\"model\":{\"provider\":\"vendor\",\"id\":\"foo:high\"}}" },
            .{ .term = "vendor/qwen/qwen3-coder:exacto:xhigh", .data = "{\"status\":\"resolved\",\"model\":{\"provider\":\"vendor\",\"id\":\"qwen/qwen3-coder:exacto\"},\"thinkingLevel\":\"xhigh\"}" },
            .{ .term = "model[1m]:max", .data = "{\"status\":\"resolved\",\"model\":{\"provider\":\"vendor\",\"id\":\"model[1m]\"},\"thinkingLevel\":\"max\"}" },
            .{ .term = "gw-b/free", .data = "{\"status\":\"resolved\",\"model\":{\"provider\":\"gw-b\",\"id\":\"gw-b/free\"}}" },
            .{ .term = "vendor/unknown-private-model:high", .data = "{\"status\":\"not-found\",\"targetProvider\":\"vendor\"}" },
            .{ .term = "vendor/foo:invalid", .data = "{\"status\":\"not-found\",\"targetProvider\":\"vendor\"}" },
            .{ .term = "shared", .provider = "missing", .data = "{\"status\":\"not-found\"}" },
        };
        for (checks) |entry| try lookup(ctx, endpoint, entry.term, entry.provider, entry.data);
        try eql(config, try ctx.read("reference.json"));
    }
    const output = try ctx.pi(&.{ "--models-file", "reference.json", "--explain-model", "shared" }, .{ .mock = false });
    var lines = std.mem.tokenizeAny(u8, output.stdout, "\r\n");
    for ([_][]const u8{ "Ambiguous model. Choose a provider:", "  gw-a/shared", "  gw-b/shared" }) |item|
        try eql(item, lines.next() orelse return error.MissingLine);
    try expect(lines.next() == null);
    try expect((try fixture.finish()).len == 0);
    try expect(!(try ctx.exists("sessions")));
    try expect(!(try ctx.exists("agent")));
}

fn explainRequestedThinking(ctx: *Case) !void {
    const file = "thinking-reference-fixture.json";
    const catalogue =
        \\{"providers":{"display-fixture":{"api":"openai-completions","baseUrl":"https://metadata-source.invalid/v1","models":[{"id":"no-reasoning","reasoning":false}]}}}
        \\
    ;
    try ctx.write(file, catalogue);
    const base = [_][]const u8{ "--models-file", file, "--offline", "--no-tools", "--no-mcp", "--no-approve" };

    const listing_args = base ++ [_][]const u8{ "--list-models", "--model-search", "list", "--provider", "display-fixture" };
    const listing = try ctx.pi(&listing_args, .{ .mock = false });
    try eql("", listing.stderr);
    var lines = std.mem.tokenizeAny(u8, listing.stdout, "\r\n");
    var heading = std.mem.tokenizeAny(u8, lines.next() orelse return error.MissingModelHeader, " ");
    for ([_][]const u8{ "provider", "model", "context", "max-out", "thinking", "images" }) |cell|
        try eql(cell, heading.next() orelse return error.MissingModelColumn);
    try expect(heading.next() == null);
    var row = std.mem.tokenizeAny(u8, lines.next() orelse return error.MissingModelRow, " ");
    try eql("display-fixture", row.next() orelse return error.MissingModelColumn);
    try eql("no-reasoning", row.next() orelse return error.MissingModelColumn);
    _ = row.next() orelse return error.MissingModelColumn;
    _ = row.next() orelse return error.MissingModelColumn;
    try eql("no", row.next() orelse return error.MissingModelColumn);
    _ = row.next() orelse return error.MissingModelColumn;
    try expect(row.next() == null and lines.next() == null);

    const requested_args = base ++ [_][]const u8{ "--explain-model", "display-fixture/no-reasoning:high" };
    const requested = try ctx.pi(&requested_args, .{ .mock = false });
    try eql("", requested.stderr);
    try eql("Model: display-fixture/no-reasoning\nRequested thinking: high\n", requested.stdout);

    const plain_args = base ++ [_][]const u8{ "--explain-model", "display-fixture/no-reasoning" };
    const plain = try ctx.pi(&plain_args, .{ .mock = false });
    try eql("", plain.stderr);
    try eql("Model: display-fixture/no-reasoning\n", plain.stdout);

    const json_args = requested_args ++ [_][]const u8{ "--mode", "json" };
    const json = try ctx.pi(&json_args, .{ .mock = false });
    try eql("", json.stderr);
    try eql(
        "{\"status\":\"resolved\",\"model\":{\"provider\":\"display-fixture\",\"id\":\"no-reasoning\"},\"thinkingLevel\":\"high\"}\n",
        json.stdout,
    );
    try eql(catalogue, try ctx.read(file));
    try expect(!(try ctx.exists("agent")) and !(try ctx.exists("sessions")));
}

fn scopedCapabilityListing(ctx: *Case) !void {
    const providers = [_][]const u8{ "deepseek", "xai", "openrouter", "huggingface", "xiaomi", "minimax" };
    for (providers) |provider| {
        const output = try ctx.pi(&.{ "--list-models", "--mode", "json", "--provider", provider }, .{ .mock = false });
        const rows = try ctx.jsonLines(output.stdout);
        try expect(rows.len > 0);
        for (rows) |row| {
            try eql(provider, try text(row, "provider"));
            const api: []const u8 = if (std.mem.eql(u8, provider, "xai")) "openai-responses" else "openai-completions";
            try eql(api, try text(row, "api"));
            try expect(!try truth(row, "reasoning"));
            const input = (try field(row, "input")).array.items;
            try expect(input.len == 1);
            try eql("text", input[0].string);
            try expect(row.object.get("thinkingLevelMap") == null);
        }
    }

    var fixture: Endpoint = undefined;
    const address = try fixture.create(ctx, &.{});
    defer fixture.destroy();
    const raw = try serialize(ctx, .{ .providers = .{ .minimax = .{
        .api = "openai-responses",
        .baseUrl = address,
        .models = &.{.{ .id = "local-capability-fixture", .input = &.{ "text", "image" }, .reasoning = true }},
    } } });
    try ctx.write("scoped-listing-fixture.json", raw);
    const output = try ctx.pi(&.{ "--list-models", "--mode", "json", "--provider", "minimax", "--models-file", "scoped-listing-fixture.json" }, .{ .mock = false });
    const rows = try ctx.jsonLines(output.stdout);
    try expect(rows.len == 1);
    try ctx.expectJson("{\"provider\":\"minimax\",\"id\":\"local-capability-fixture\",\"name\":\"local-capability-fixture\",\"api\":\"openai-responses\",\"input\":[\"text\",\"image\"],\"reasoning\":true,\"catalogSource\":\"local\"}", rows[0]);
    try not(output.stdout, address);
    try not(output.stderr, address);
    try expect((try fixture.finish()).len == 0);
}

fn modelTableExactProviderGrouping(ctx: *Case) !void {
    const file = "model-table-case-groups.json";
    const catalogue =
        \\{"providers":{
        \\  "Case-Group":{"baseUrl":"https://table-metadata.invalid/v1","api":"openai-completions",
        \\    "models":[{"id":"upper-three","rank":3},{"id":"upper-one","rank":1}]},
        \\  "case-group":{"baseUrl":"https://table-metadata.invalid/v1","api":"openai-completions",
        \\    "models":[{"id":"lower-four","rank":4},{"id":"lower-two","rank":2}]}
        \\}}
        \\
    ;
    try ctx.write(file, catalogue);
    const args_for_table = [_][]const u8{
        "--models-file",
        file,
        "--models",
        "case-group/lower-four,Case-Group/upper-three,case-group/lower-two,Case-Group/upper-one",
        "--list-models",
        "--model-search",
        "list",
        "--offline",
        "--no-tools",
        "--no-mcp",
        "--no-approve",
    };
    const table = try ctx.pi(&args_for_table, .{ .mock = false });
    try eql("", table.stderr);
    var lines = std.mem.tokenizeAny(u8, table.stdout, "\r\n");
    var header = std.mem.tokenizeScalar(u8, lines.next() orelse return error.MissingModelHeader, ' ');
    try eql("provider", header.next() orelse return error.MissingModelColumn);
    try eql("model", header.next() orelse return error.MissingModelColumn);
    const grouped = [_][2][]const u8{
        .{ "case-group", "lower-two" },
        .{ "case-group", "lower-four" },
        .{ "Case-Group", "upper-one" },
        .{ "Case-Group", "upper-three" },
    };
    for (grouped) |want| {
        var row = std.mem.tokenizeScalar(u8, lines.next() orelse return error.MissingModelRow, ' ');
        try eql(want[0], row.next() orelse return error.MissingModelColumn);
        try eql(want[1], row.next() orelse return error.MissingModelColumn);
    }
    try expect(lines.next() == null);

    const args_for_json = args_for_table ++ [_][]const u8{ "--mode", "json" };
    const json = try ctx.pi(&args_for_json, .{ .mock = false });
    try eql("", json.stderr);
    const rows = try ctx.jsonLines(json.stdout);
    const previous_order = [_][2][]const u8{
        .{ "Case-Group", "upper-one" },
        .{ "case-group", "lower-two" },
        .{ "Case-Group", "upper-three" },
        .{ "case-group", "lower-four" },
    };
    try expect(rows.len == previous_order.len);
    for (rows, previous_order) |row, want| {
        try eql(want[0], try text(row, "provider"));
        try eql(want[1], try text(row, "id"));
    }
    try eql(catalogue, try ctx.read(file));
    try expect(!(try ctx.exists("agent")) and !(try ctx.exists("sessions")));
}

fn scopeLiteralTags(ctx: *Case) !void {
    var fixture: Endpoint = undefined;
    const endpoint = try fixture.create(ctx, &.{});
    defer fixture.destroy();
    const Item = struct { id: []const u8 };
    const Provider = struct { api: []const u8 = "openai-completions", baseUrl: []const u8, models: []const Item };
    const raw = try serialize(ctx, .{ .providers = .{
        .gateway = Provider{ .baseUrl = endpoint, .models = &.{.{ .id = "vendor/sky:high" }} },
        .vendor = Provider{ .baseUrl = endpoint, .models = &.{ .{ .id = "sky" }, .{ .id = "sky:high" } } },
    } });
    try ctx.write("scope-literal-local.json", raw);
    const list = try ctx.pi(&.{ "--list-models", "--mode", "json", "--models-file", "scope-literal-local.json", "--models", "VENDOR/SKY:HIGH,vendor/sky:medium" }, .{ .mock = false });
    const rows = try ctx.jsonLines(list.stdout);
    try expect(rows.len == 2);
    try ctx.expectJson("{\"provider\":\"vendor\",\"id\":\"sky:high\",\"name\":\"sky:high\",\"api\":\"openai-completions\",\"catalogSource\":\"local\"}", rows[0]);
    try ctx.expectJson("{\"provider\":\"vendor\",\"id\":\"sky\",\"name\":\"sky\",\"api\":\"openai-completions\",\"catalogSource\":\"local\"}", rows[1]);
    const gateway = try ctx.pi(&.{ "--list-models", "--mode", "json", "--models-file", "scope-literal-local.json", "--provider", "gateway", "--models", "vendor/sky:high" }, .{ .mock = false });
    const bounded = try ctx.jsonLines(gateway.stdout);
    try expect(bounded.len == 1);
    try ctx.expectJson("{\"provider\":\"gateway\",\"id\":\"vendor/sky:high\",\"name\":\"vendor/sky:high\",\"api\":\"openai-completions\",\"catalogSource\":\"local\"}", bounded[0]);
    try not(list.stdout, endpoint);
    try not(gateway.stdout, endpoint);
    try expect((try fixture.finish()).len == 0);
}

fn patterns(ctx: *Case) !void {
    const list = try ctx.pi(&.{ "--list-models", "--models", "gpt-4o:low,OPENAI/gpt-4o*:high" }, .{ .mock = false });
    var lines = std.mem.tokenizeAny(u8, list.stdout, "\r\n");
    for ([_][]const u8{ "openai/gpt-4o", "openai/gpt-4o-mini", "openai/gpt-4o-2024-08-06", "openai/gpt-4o-2024-11-20" }) |expected| {
        var columns = std.mem.splitScalar(u8, lines.next() orelse return error.MissingListing, '\t');
        try eql(expected, columns.next() orelse return error.MissingId);
    }
    try expect(lines.next() == null);
    try has((try ctx.pi(&.{ "--list-models", "SONNET" }, .{ .mock = false })).stdout, "claude");
    _ = try ctx.pi(&.{ "--list-models", "--models", "bad-*" }, .{ .mock = false, .success = false });
    try ctx.write("agent/settings.json", "{\"enabledModels\":[\"openai/gpt-4o:high\",\"gpt-4o-mini:low\"]}");
    var fixture: Endpoint = undefined;
    const endpoint = try fixture.create(ctx, &.{});
    defer fixture.destroy();
    const output = try ctx.pi(try args(ctx, endpoint, &.{ "--mode", "rpc", "--no-session" }), .{ .mock = false, .input =
        \\{"type":"get_state"}
        \\{"type":"cycle_model"}
        \\{"type":"cycle_model"}
        \\{"type":"set_model","provider":"openai","modelId":"google/test"}
        \\{"type":"get_state"}
        \\
    });
    const rows = try ctx.jsonLines(output.stdout);
    try expect(rows.len == 5);
    for (rows[0..3], [_][]const u8{ "gpt-4o", "gpt-4o-mini", "gpt-4o" }, [_][]const u8{ "high", "low", "high" }) |row, id, think| {
        const data = try Case.data(row);
        try eql(id, try modelId(data));
        try eql(think, try text(data, "thinkingLevel"));
    }
    try expect(try truth(try Case.data(rows[1]), "isScoped"));
    try expect(!try truth(rows[3], "success"));
    try eql("gpt-4o", try modelId(try Case.data(rows[4])));
    try expect((try fixture.finish()).len == 0);
}

fn thinkingStateEvents(ctx: *Case) !void {
    const config = "{\"enabledModels\":[\"openai/gpt-4o:high\",\"gpt-4o-mini:low\"]}";
    try ctx.write("agent/settings.json", config);
    var fixture: Endpoint = undefined;
    const endpoint = try fixture.create(ctx, &.{});
    defer fixture.destroy();
    const input =
        \\{"type":"get_state","id":"initial"}
        \\{"type":"set_thinking_level","id":"set","level":"low"}
        \\{"type":"set_thinking_level","id":"same","level":"low"}
        \\{"type":"set_thinking_level","id":"invalid","level":"unknown"}
        \\{"type":"cycle_thinking_level","id":"cycle"}
        \\{"type":"cycle_model","id":"next-model"}
        \\{"type":"set_model","id":"pick-model","provider":"openai","modelId":"gpt-4o:off"}
        \\{"type":"set_model","id":"cross-provider","provider":"google","modelId":"test"}
        \\{"type":"get_state","id":"final"}
        \\
    ;
    const off = &.{ "--mode", "rpc", "--no-session", "--no-tools" };
    const ids = [_][]const u8{ "initial", "set", "same", "invalid", "cycle", "next-model", "pick-model", "cross-provider", "final" };
    const normal = try ctx.pi(try args(ctx, endpoint, off), .{ .mock = false, .input = input });
    const baseline = try ctx.jsonLines(normal.stdout);
    try std.testing.expectEqual(ids.len, baseline.len);
    const on = &.{ "--mode", "rpc", "--no-session", "--no-tools", "--rpc-state-events" };
    const output = try ctx.pi(try args(ctx, endpoint, on), .{ .mock = false, .input = input });
    const rows = try ctx.jsonLines(output.stdout);
    const events_before = [_]?[]const u8{ null, "low", null, null, "medium", "low", "off", null, null };
    try std.testing.expectEqual(ids.len + 4, rows.len);
    var i: usize = 0;
    for (ids, events_before, baseline) |id, event, default_row| {
        try eql("response", try text(default_row, "type"));
        try eql(id, try text(default_row, "id"));
        if (event) |level| {
            const item = rows[i];
            try eql("thinking_level_changed", try text(item, "type"));
            try eql(level, try text(item, "level"));
            try std.testing.expectEqual(@as(usize, 2), item.object.count());
            i += 1;
        }
        const response = rows[i];
        try eql("response", try text(response, "type"));
        try eql(id, try text(response, "id"));
        try eql(try text(default_row, "command"), try text(response, "command"));
        const success = !Case.eql(id, "invalid") and !Case.eql(id, "cross-provider");
        try std.testing.expectEqual(success, try truth(default_row, "success"));
        try std.testing.expectEqual(success, try truth(response, "success"));
        if (Case.eql(id, "initial") or Case.eql(id, "final")) {
            const level = if (Case.eql(id, "initial")) "high" else "off";
            try eql(level, try text(try Case.data(response), "thinkingLevel"));
        }
        i += 1;
    }
    try std.testing.expectEqual(rows.len, i);
    try expect((try fixture.finish()).len == 0);
    try eql(config, try ctx.read("agent/settings.json"));
    try expect(!(try ctx.exists("sessions")));
    const outside_rpc = try ctx.pi(&.{ "--mode", "json", "--rpc-state-events" }, .{ .mock = false, .success = false });
    try has(outside_rpc.stderr, "ExpectedRpcMode");
}

fn atomicScopes(ctx: *Case) !void {
    var fixture: Endpoint = undefined;
    const endpoint = try fixture.create(ctx, &.{});
    defer fixture.destroy();
    const first = "{\"modelId\":\"gpt-4.1-mini\",\"thinkingLevel\":\"medium\"}";
    const second = "{\"modelId\":\"gpt-4o-mini\",\"thinkingLevel\":\"low\"}";
    const third = "{\"modelId\":\"gpt-4o\",\"thinkingLevel\":\"high\"}";
    const choices = "[" ++ first ++ "," ++ second ++ "," ++ third ++ "]";
    const setter = "\"type\":\"set_scoped_models\",\"provider\":\"openai\",\"models\":";
    const scope = setter ++ choices;
    const get = "\"type\":\"get_scoped_models\"";
    const reset = "\"type\":\"reset_scoped_models\"";
    const invalid = [_][]const u8{
        setter ++ "[]",
        setter ++ "[" ++ first ++ "," ++ first ++ "]",
        setter ++ "[" ++ first ++ ",{\"modelId\":\"*\"}]",
        setter ++ "[" ++ second ++ ",{\"modelId\":\"unknown\"}]",
        setter ++ "[{\"modelId\":\"gpt-4.1-mini\",\"thinkingLevel\":\"very-high\"}]",
        setter ++ "[{\"modelId\":\"gpt-4.1-mini\",\"thinkingLevel\":\"medium\",\"url\":\"ignored\"}]",
        setter ++ "[" ++ first ++ ",{\"modelId\":\"gpt-4o:high\"}]",
        setter ++ "null",
        "\"type\":\"set_scoped_models\",\"provider\":\"google\",\"models\":" ++ choices,
    };
    const cmds = [_][]const u8{ get, scope, "\"type\":\"get_state\"" } ++ invalid ++ [_][]const u8{
        get,                        "\"type\":\"cycle_model\",\"direction\":\"bad\"", "\"type\":\"cycle_model\",\"direction\":\"previous\"",
        "\"type\":\"cycle_model\"", "\"type\":\"follow_up\",\"message\":\"held\"",    reset,
        scope,                      get,                                              "\"type\":\"clear_queue\"",
        reset,                      get,
    };
    var script: std.ArrayList(u8) = .empty;
    for (cmds, 0..) |body, n| try script.appendSlice(ctx.a, try std.fmt.allocPrint(ctx.a, "{{{s},\"id\":\"{d}\"}}\n", .{ body, n }));
    const p = try ctx.pi(try args(ctx, endpoint, &.{ "--models", "gpt-4o:high,gpt-4o-mini:low", "--no-tools", "--no-session", "--mode", "rpc" }), .{ .mock = false, .input = script.items });
    const rows = try ctx.jsonLines(p.stdout);
    try expect(rows.len == cmds.len);
    for (rows, 0..) |row, n| try eql(try std.fmt.allocPrint(ctx.a, "{d}", .{n}), try text(row, "id"));
    const original = try Case.data(rows[0]);
    const changed = try Case.data(rows[1]);
    try ctx.expectJson("{\"provider\":\"openai\",\"models\":[" ++ third ++ "," ++ second ++ "],\"isScoped\":true}", original);
    try ctx.expectJson("{\"provider\":\"openai\",\"models\":" ++ choices ++ ",\"isScoped\":true}", changed);
    try eql("gpt-4o", try modelId(try Case.data(rows[2])));
    for (rows[3 .. 3 + invalid.len]) |row| try expect(!try truth(row, "success"));
    const out = rows[3 + invalid.len ..];
    try expect(Case.jsonEqual(changed, try Case.data(out[0])));
    try expect(!try truth(out[1], "success"));
    const reverse = try Case.data(out[2]);
    try eql("gpt-4o-mini", try modelId(reverse));
    try eql("low", try text(reverse, "thinkingLevel"));
    try eql("gpt-4o", try modelId(try Case.data(out[3])));
    try expect(try truth(out[4], "success"));
    try expect(!try truth(out[5], "success"));
    try expect(!try truth(out[6], "success"));
    try expect(Case.jsonEqual(changed, try Case.data(out[7])));
    try expect(try truth(out[8], "success"));
    try expect(Case.jsonEqual(original, try Case.data(out[9])));
    try expect(Case.jsonEqual(original, try Case.data(out[10])));
    try expect((try fixture.finish()).len == 0);
    try not(p.stdout, "dummy");
    try not(p.stderr, "dummy");
}

fn interactive(ctx: *Case) !void {
    var fixture: Endpoint = undefined;
    const endpoint = try fixture.create(ctx, &.{});
    defer fixture.destroy();
    const p = try ctx.pi(try args(ctx, endpoint, &.{ "-i", "--no-session", "--models", "gpt-4o,gpt-4o-mini" }), .{
        .mock = false,
        .input = "/scoped-models gpt-4.1-mini:high\n/model\n/scoped-models definitely-none*\n/cycle-model\n/model\n/scoped-models *\n/scoped-models reset\n/cycle-model\n/model\n/quit\n",
    });
    try has(p.stdout, "openai/gpt-4.1-mini:high");
    try has(p.stdout, "NoModelsMatched");
    var lines = std.mem.tokenizeAny(u8, p.stdout, "\r\n");
    var names: std.ArrayList([]const u8) = .empty;
    while (lines.next()) |line| {
        const start = std.mem.indexOf(u8, line, "model=") orelse continue;
        try names.append(ctx.a, line[start + "model=".len ..]);
    }
    try Case.expectStringList(&.{ "gpt-4o", "gpt-4.1-mini", "gpt-4o" }, names.items);
    try expect((try fixture.finish()).len == 0);
}

fn themes(ctx: *Case) !void {
    const src = "theme.json";
    try ctx.write(src, "{\"name\":\"original\",\"colors\":{\"accent\":\"#123\"}}");
    const one = .{ .tool_calls = .{.{ .id = "t", .name = "write", .arguments = .{ .path = src, .content = "{\"name\":\"replacement\",\"colors\":{\"accent\":\"#abc\"}}" } }} };
    const two = .{ .tool_calls = .{.{ .id = "t", .name = "write", .arguments = .{ .path = src, .content = "{\"name\":\"broken\",\"colors\":{\"accent\":\"nope\"}}" } }} };
    try ctx.answersValue(.{ one, .{ .content = "written" }, two, .{ .content = "invalid" } });
    const output = try ctx.pi(&.{ "-i", "--theme", try ctx.path(src), "--use-theme", "original", "--tools", "write", "--no-session" }, .{
        .input = "/theme\nwrite\n/reload\n/theme replacement\nbreak\n/reload\n/theme\n/quit\n",
    });
    try has(output.stdout, "* original");
    try expect(std.mem.count(u8, output.stdout, "* replacement") == 2);
    try has(output.stdout, "InvalidColor");
    try not(output.stdout, "* broken");
}

fn credentials(ctx: *Case) !void {
    const synthetic = "fake-ambient-token";
    try ctx.env.put("OPENAI_API_KEY", synthetic);
    var fixture: Endpoint = undefined;
    const endpoint = try fixture.create(ctx, &.{});
    defer fixture.destroy();
    const p = try ctx.pi(&.{ "--provider", "openai", "--base-url", endpoint, "-p", "hello" }, .{ .mock = false, .success = false });
    try has(p.stderr, "CustomBaseRequiresExplicitKey");
    try expect((try fixture.finish()).len == 0);
    try not(p.stdout, synthetic);
    try not(p.stderr, synthetic);
    const result = try ctx.pi(&.{ "-i", "--no-session" }, .{
        .input = "/login openai dummy-a\n/login google dummy-b\n/logout openai\n/quit\n",
    });
    try not(result.stdout, "dummy-");
    try not(result.stderr, "dummy-");
    const pth = "agent/credentials";
    try eql("GOOGLE_API_KEY=dummy-b\n", try ctx.read(pth));
    if (@import("builtin").os.tag != .windows) {
        const mode = (try ctx.dir.statFile(ctx.io, pth, .{})).permissions.toMode();
        try expect(mode & 0o077 == 0);
    }
}

fn perModelDefaults(ctx: *Case) !void {
    var fixture: Endpoint = undefined;
    const endpoint = try fixture.create(ctx, &.{});
    defer fixture.destroy();
    const global =
        \\{"defaultThinkingLevel":"medium","enabledModels":["gpt-4o","gpt-4o-mini:low","gpt-4o-2024-08-06"],"modelThinkingLevels":{"openai/gpt-4o":"high","openai/gpt-4o-mini":"minimal","anthropic/gpt-4o":"max"},"compaction":{"contextWindow":1600,"reserveTokens":300,"keepRecentTokens":500,"modelOverrides":{"openai/gpt-4o":{"reserveTokens":100,"keepRecentTokens":64},"openai/gpt-4o-mini":{"reserveTokens":0}}}}
    ;
    const project =
        \\{"modelThinkingLevels":{"openai/gpt-4o":"xhigh"},"compaction":{"modelOverrides":{"openai/gpt-4o":{"keepRecentTokens":24}}}}
    ;
    try ctx.write("agent/settings.json", global);
    try ctx.write(".pi/settings.json", project);
    const commands =
        \\{"type":"get_state"}
        \\{"type":"get_context_usage"}
        \\{"type":"cycle_model"}
        \\{"type":"get_context_usage"}
        \\{"type":"cycle_model"}
        \\{"type":"get_context_usage"}
        \\{"type":"set_model","provider":"openai","modelId":"gpt-4o:off"}
        \\{"type":"get_state"}
        \\{"type":"get_context_usage"}
        \\
    ;
    const base = &.{ "--mode", "rpc", "--no-session", "--no-tools", "--context-window", "1024" };
    const result = try ctx.pi(try args(ctx, endpoint, base), .{ .mock = false, .input = commands });
    const rows = try ctx.jsonLines(result.stdout);
    try expect(rows.len == 9);
    for (rows) |row| try expect(try truth(row, "success"));
    for ([_]usize{ 0, 2, 4, 7 }, [_][]const u8{ "gpt-4o", "gpt-4o-mini", "gpt-4o-2024-08-06", "gpt-4o" }, [_][]const u8{ "high", "low", "medium", "off" }) |i, id, level| {
        const state = try Case.data(rows[i]);
        try eql(id, try modelId(state));
        try eql(level, try text(state, "thinkingLevel"));
    }
    for ([_]usize{ 1, 3, 5, 8 }, [_]i64{ 100, 0, 300, 100 }, [_]i64{ 64, 500, 500, 64 }) |i, reserve, keep| {
        const usage = try Case.data(rows[i]);
        try std.testing.expectEqual(reserve, (try field(usage, "reserveTokens")).integer);
        try std.testing.expectEqual(keep, (try field(usage, "keepRecentTokens")).integer);
        try std.testing.expectEqual(1024 - reserve, (try field(usage, "threshold")).integer);
    }
    const approved = try ctx.pi(try args(ctx, endpoint, &.{ "--mode", "rpc", "--no-session", "--no-tools", "--approve", "--thinking", "off" }), .{ .mock = false, .input =
        \\{"type":"get_state"}
        \\{"type":"get_context_usage"}
        \\{"type":"cycle_model"}
        \\{"type":"cycle_model","direction":"previous"}
        \\
    });
    const trusted = try ctx.jsonLines(approved.stdout);
    try expect(trusted.len == 4);
    for (trusted) |row| try expect(try truth(row, "success"));
    try eql("off", try text(try Case.data(trusted[0]), "thinkingLevel"));
    const usage = try Case.data(trusted[1]);
    try std.testing.expectEqual(@as(i64, 100), (try field(usage, "reserveTokens")).integer);
    try std.testing.expectEqual(@as(i64, 24), (try field(usage, "keepRecentTokens")).integer);
    try eql("xhigh", try text(try Case.data(trusted[3]), "thinkingLevel"));
    try expect((try fixture.finish()).len == 0);
    try eql(global, try ctx.read("agent/settings.json"));
    try eql(project, try ctx.read(".pi/settings.json"));
}
