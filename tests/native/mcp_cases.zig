//! MCP inventory/probe receipts using only the local read-only fixture.
const std = @import("std");
const Case = @import("case.zig");
const Endpoint = @import("loopback.zig");
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const text = Case.text;
const field = Case.field;
const has = Case.contains;
const not = Case.absent;

pub const cases = .{
    .{ "test_mcp_inventory_is_redacted_and_never_auto_connects_or_executes", inventory },
    .{ "test_mcp_inventory_document_is_one_redacted_offline_snapshot", inventoryDocument },
    .{ "test_mcp_project_preview_is_redacted_explicit_and_never_probes", projectPreview },
    .{ "test_mcp_explicit_loopback_handshake_and_paginated_read_only_inventory", handshake },
    .{ "test_mcp_opted_tool_exposure_projects_only_validated_loopback_inventory", exposureView },
    .{ "test_mcp_resource_summary_is_explicit_bounded_and_redacted", countedResources },
    .{ "test_mcp_resource_summary_rejects_duplicate_items_without_partial_stdout", duplicateResources },
    .{ "test_mcp_stateless_resource_read_requires_one_admitted_text_result", statelessResourceRead },
    .{ "test_mcp_stateless_resource_uris_are_ordered_filtered_and_fail_closed", statelessResourceUris },
    .{ "test_mcp_redirects_remote_errors_and_unmatched_ids_fail_closed", refused },
} ++ @import("sdk_mcp_templates.zig").cases;

fn hide(out: @import("process.zig").Output, pattern: []const u8) !void {
    try not(out.stdout, pattern);
    try not(out.stderr, pattern);
}

fn inventoryDocument(ctx: *Case) !void {
    const flag = "--json-document";
    const base_path = "agent/mcp.json";
    const project_path = "document-project-preview.json";
    const empty_document = "{\"servers\":[],\"errors\":[]}\n";
    try ctx.env.put("PI_OFFLINE", "1");
    const missing = try ctx.pi(&.{ "mcp", "list", flag }, .{ .mock = false });
    try eql(empty_document, missing.stdout);
    try eql("", missing.stderr);
    const old_missing = try ctx.pi(&.{ "mcp", "list", "--json" }, .{ .mock = false });
    try eql("", old_missing.stdout);

    try ctx.write(base_path, "{\"mcpServers\":{}}");
    const empty = try ctx.pi(&.{ "mcp", "list", "--config", base_path, flag }, .{ .mock = false });
    try eql(empty_document, empty.stdout);
    try eql("", empty.stderr);
    const base_bytes = "{\"mcpServers\":{" ++
        "\"keep\":{\"command\":\"never-run-document-fixture\",\"env\":{\"TEXT\":\"DOCUMENT_PRIVATE_MARKER\"}}," ++
        "\"off\":{\"url\":\"https://fixture.invalid/DOCUMENT_PATH_MARKER\",\"headers\":{\"Authorization\":\"DOCUMENT_PRIVATE_MARKER\"},\"enabled\":false}," ++
        "\"overlaid\":{\"command\":\"never-run-document-fixture\"}}}";
    const project_bytes = "{\"mcpServers\":{" ++
        "\"overlaid\":{\"enabled\":false}," ++
        "\"addition\":{\"command\":\"never-run-document-fixture\",\"env\":{\"TEXT\":\"DOCUMENT_PRIVATE_MARKER\"}}}}";
    try ctx.write(base_path, base_bytes);
    try ctx.write(project_path, project_bytes);

    const ordinary = try ctx.pi(&.{ "mcp", "list", flag }, .{ .mock = false });
    try eql("{\"servers\":[" ++
        "{\"name\":\"keep\",\"enabled\":true,\"scope\":\"user\"}," ++
        "{\"name\":\"off\",\"enabled\":false,\"scope\":\"user\"}," ++
        "{\"name\":\"overlaid\",\"enabled\":true,\"scope\":\"user\"}],\"errors\":[]}\n", ordinary.stdout);
    try eql("", ordinary.stderr);
    const scoped_args = [_][]const u8{ "mcp", "list", "--config", base_path, "--project-config", project_path, flag };
    const scoped = try ctx.pi(&scoped_args, .{ .mock = false });
    try eql("{\"servers\":[" ++
        "{\"name\":\"keep\",\"enabled\":true,\"scope\":\"user\"}," ++
        "{\"name\":\"off\",\"enabled\":false,\"scope\":\"user\"}," ++
        "{\"name\":\"overlaid\",\"enabled\":false,\"scope\":\"project_override\"}," ++
        "{\"name\":\"addition\",\"enabled\":true,\"scope\":\"project\"}],\"errors\":[]}\n", scoped.stdout);
    try eql("", scoped.stderr);

    const ndjson = try ctx.pi(&.{ "mcp", "list", "--json" }, .{ .mock = false });
    try eql("{\"name\":\"keep\",\"enabled\":true,\"kind\":\"stdio\",\"port\":null}\n" ++
        "{\"name\":\"off\",\"enabled\":false,\"kind\":\"http\",\"port\":null}\n" ++
        "{\"name\":\"overlaid\",\"enabled\":true,\"kind\":\"stdio\",\"port\":null}\n", ndjson.stdout);
    try eql("", ndjson.stderr);
    const plain = try ctx.pi(&.{ "mcp", "list" }, .{ .mock = false });
    try eql("keep\tstdio\tenabled\t(not connected)\n" ++
        "off\thttp\tdisabled\t(not connected)\n" ++
        "overlaid\tstdio\tenabled\t(not connected)\n", plain.stdout);
    try eql("", plain.stderr);
    try eql(base_bytes, try ctx.read(base_path));
    try eql(project_bytes, try ctx.read(project_path));

    const Fixture = struct {
        fn rejectDoc(ctx_ref: *Case, argv: []const []const u8, expected: []const u8) !void {
            const result = try ctx_ref.pi(argv, .{ .mock = false, .success = false });
            try eql("", result.stdout);
            try has(result.stderr, expected);
            try not(result.stderr, "DOCUMENT_PRIVATE_MARKER");
            try not(result.stderr, "DOCUMENT_PATH_MARKER");
        }
    };
    const not_opened: []const []const u8 = &.{ "mcp", "list", "--config", "document-config-not-opened.json" };
    const document: []const []const u8 = &.{flag};
    for ([_][]const []const u8{
        &.{"--json"},
        &.{flag},
        &.{ "--probe", "keep", "--port", "49640" },
        &.{ "--port", "49640" },
        &.{"--resource-summary"},
        &.{"--tool-exposure"},
        &.{ "--read-resource", "urn:fixture:document" },
        &.{"--resource-uris"},
    }) |mixed| {
        try Fixture.rejectDoc(ctx, try std.mem.concat(ctx.a, []const u8, &.{ not_opened, document, mixed }), "InvalidMcpArguments");
        try Fixture.rejectDoc(ctx, try std.mem.concat(ctx.a, []const u8, &.{ not_opened, mixed, document }), "InvalidMcpArguments");
    }
    try Fixture.rejectDoc(ctx, &.{ "mcp", "list", "--project-config", project_path, flag }, "InvalidMcpArguments");
    const bad_overlay = "{\"mcpServers\":{\"overlaid\":{\"enabled\":false},\"late\":{\"enabled\":\"invalid\"}}}";
    try ctx.write(project_path, bad_overlay);
    try Fixture.rejectDoc(ctx, &scoped_args, "InvalidMcpConfig");
    try eql(bad_overlay, try ctx.read(project_path));
    const bad_base = "{\"mcpServers\":{\"keep\":{\"command\":\"never-run-document-fixture\"},\"late\":null}}";
    try ctx.write(base_path, bad_base);
    try Fixture.rejectDoc(ctx, &.{ "mcp", "list", flag }, "InvalidMcpConfig");
    try eql(bad_base, try ctx.read(base_path));
}

fn addMcp(ctx: *Case, endpoint: []const u8) ![]const u8 {
    return std.mem.concat(ctx.a, u8, &.{ endpoint, "mcp" });
}

fn number(endpoint: []const u8) ![]const u8 {
    const prefix = "http://127.0.0.1:";
    if (!Case.localBase(endpoint) or !std.mem.endsWith(u8, endpoint, "/")) return error.ExpectedLoopback;
    return endpoint[prefix.len .. endpoint.len - 1];
}

fn request(ctx: *Case, output: []const u8, url: []const u8) !void {
    try ctx.write(output, try std.json.Stringify.valueAlloc(ctx.a, .{ .mcpServers = .{ .demo = .{ .url = try addMcp(ctx, url) } } }, .{}));
}

fn inventory(ctx: *Case) !void {
    var fixture: Endpoint = undefined;
    const base = try fixture.create(ctx, &.{});
    defer fixture.destroy();
    const path = "agent/mcp.json";
    const fake = "PRIVATE_MARKER";
    const local = try addMcp(ctx, base);
    try ctx.write(path, try std.json.Stringify.valueAlloc(ctx.a, .{ .mcpServers = .{
        .local = .{ .url = local },
        .script = .{ .command = "never-run-fixture", .env = .{ .X = fake } },
        .external = .{ .url = "https://example.invalid/mcp?key=" ++ fake },
        .secure = .{ .url = local, .headers = .{ .Authorization = fake } },
        .off = .{ .enabled = false, .url = local },
    } }, .{}));
    const result = try ctx.pi(&.{ "mcp", "list", "--json" }, .{ .mock = false });
    const rows = try ctx.jsonLines(result.stdout);
    try expect(rows.len == 5);
    for (rows, [_][]const u8{ "loopback", "stdio", "http", "http", "loopback" }) |row, kind| try eql(kind, try text(row, "kind"));
    try expect(try field(rows[3], "port") == .null);
    try hide(result, fake);
    try hide(result, "never-run-fixture");
    const cli = try ctx.pi(&.{ "-i", "--no-session" }, .{ .input = "/mcp\n/quit\n" });
    try has(cli.stdout, "(not connected)");
    for ([_][]const u8{ "--no-mcp", "--no-extensions", "-ne" }) |flag| {
        const disabled = try ctx.pi(&.{ "-i", flag, "--no-session" }, .{ .input = "/mcp\n/quit\n" });
        try has(disabled.stdout, "McpDisabled");
        try not(disabled.stdout, "(not connected)");
    }
    const port = try number(base);
    try expect(try Case.number(rows[0], "port") == try std.fmt.parseInt(i64, port, 10));
    for ([_][]const u8{ "script", "external", "secure", "off", "unknown" }) |name| {
        _ = try ctx.pi(&.{ "mcp", "list", "--config", try ctx.path(path), "--probe", name, "--port", port }, .{ .mock = false, .success = false });
    }
    const wrong = if (Case.eql(port, "1122")) "1123" else "1122";
    for ([_][]const []const u8{ &.{ "--probe", "local", "--port", wrong }, &.{ "--probe", "local", "--port", port, "--no-mcp" }, &.{ "--probe", "local", "--port", port, "--offline" } }) |extra| {
        const argv = try std.mem.concat(ctx.a, []const u8, &.{ &.{ "mcp", "list", "--config", try ctx.path(path) }, extra });
        _ = try ctx.pi(argv, .{ .mock = false, .success = false });
    }
    _ = try ctx.pi(&.{ "mcp", "list", "--probe", "local", "--port", port }, .{ .mock = false, .success = false });
    try ctx.env.put("PI_OFFLINE", "1");
    _ = try ctx.pi(&.{ "mcp", "list", "--config", try ctx.path(path), "--probe", "local", "--port", port }, .{ .mock = false, .success = false });
    try expect((try fixture.finish()).len == 0);
}

fn projectPreview(ctx: *Case) !void {
    var fixture: Endpoint = undefined;
    const loop = try fixture.create(ctx, &.{});
    defer fixture.destroy();
    const secret = "PREVIEW_PRIVATE_FIXTURE";
    const base = "base-preview.json";
    const project = "project-preview.json";
    const local = try addMcp(ctx, loop);
    const base_bytes = try std.json.Stringify.valueAlloc(ctx.a, .{ .mcpServers = .{
        .local = .{ .url = local },
        .script = .{ .command = "never-run-preview-fixture", .env = .{ .TEXT = secret } },
    } }, .{});
    const project_bytes = "{\"mcpServers\":{\"local\":{\"enabled\":false},\"script\":{\"url\":\"https://example.invalid/mcp?token=" ++ secret ++ "\"}}}";
    try ctx.write(base, base_bytes);
    try ctx.write(project, project_bytes);
    const args: []const []const u8 = &.{ "mcp", "list", "--config", try ctx.path(base), "--project-config", try ctx.path(project), "--json" };
    const out = try ctx.pi(args, .{ .mock = false });
    const rows = try ctx.jsonLines(out.stdout);
    try expect(rows.len == 2);
    try ctx.expectJson("{\"name\":\"local\",\"kind\":\"loopback\",\"enabled\":false,\"scope\":\"project_override\"}", rows[0]);
    try ctx.expectJson("{\"name\":\"script\",\"kind\":\"http\",\"enabled\":true,\"scope\":\"project\"}", rows[1]);
    try hide(out, secret);
    try hide(out, "never-run-preview-fixture");
    try hide(out, local);
    // Relative and absolute forms name the same two fixture files.
    const relative = try ctx.pi(&.{ "mcp", "list", "--config", base, "--project-config", project, "--json" }, .{ .mock = false });
    try eql(out.stdout, relative.stdout);
    const implicit = try ctx.pi(&.{ "mcp", "list", "--project-config", project, "--json" }, .{ .mock = false, .success = false });
    try has(implicit.stderr, "InvalidMcpArguments");
    try eql("", implicit.stdout);
    const unsafe = try ctx.pi(&.{ "mcp", "list", "--config", base, "--project-config", "../project-preview.json", "--json" }, .{ .mock = false, .success = false });
    try has(unsafe.stderr, "InvalidMcpPreviewPath");
    try eql("", unsafe.stdout);
    try ctx.makeDir("not-a-file.json");
    const directory = try ctx.pi(&.{ "mcp", "list", "--config", base, "--project-config", "not-a-file.json", "--json" }, .{ .mock = false, .success = false });
    try has(directory.stderr, "InvalidMcpConfig");
    try eql("", directory.stdout);
    const probe_args = try std.mem.concat(ctx.a, []const u8, &.{ args, &.{ "--probe", "local", "--port", try number(loop) } });
    const refused_probe = try ctx.pi(probe_args, .{ .mock = false, .success = false });
    try has(refused_probe.stderr, "McpProbeDisabled");
    try eql(base_bytes, try ctx.read(base));
    try eql(project_bytes, try ctx.read(project));
    try ctx.write(project, "{\"mcpServers\":{\"local\":{\"url\":\"https://example.invalid/mcp\",\"auth\":\"" ++ secret ++ "\"}}}");
    const refused_auth = try ctx.pi(args, .{ .mock = false, .success = false });
    try has(refused_auth.stderr, "ProjectMcpAuthNotPermitted");
    try eql("", refused_auth.stdout);
    try hide(refused_auth, secret);
    try expect((try fixture.finish()).len == 0);
}

fn handshake(ctx: *Case) !void {
    const session_id = "opaque-fixture";
    const private = "PRIVATE_MARKER";
    const not_print = "DO-NOT-PRINT";
    var fixture: Endpoint = undefined;
    const base = try fixture.create(ctx, &.{
        .{ .content_type = "application/json; charset=utf-8", .extra_headers = "Mcp-Session-Id: " ++ session_id ++ "\r\n", .body =
        \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"fixture","version":"1.0"},"instructions":"DO-NOT-PRINT"}}
        },
        .{ .status = 202, .body = "" },
        .{ .content_type = "text/event-stream", .body =
        \\data: {"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"search","description":"DO-NOT-PRINT","inputSchema":{"type":"object"}}],"nextCursor":"cursor-a"}}
        \\
        \\
        },
        .{ .body =
        \\{"jsonrpc":"2.0","id":3,"result":{"tools":[{"name":"read.data","description":"DO-NOT-PRINT","inputSchema":{"type":"object"}}]}}
        },
    });
    defer fixture.destroy();
    try request(ctx, "fixture.json", base);
    try ctx.env.put("PI_API_KEY", private);
    const out = try ctx.pi(&.{ "mcp", "list", "--config", "fixture.json", "--probe", "demo", "--port", try number(base), "--json" }, .{ .mock = false });
    try ctx.expectJson("[\"search\",\"read.data\"]", try field(try ctx.parse(out.stdout), "tools"));
    try hide(out, not_print);
    try hide(out, session_id);
    const receipts = try fixture.finish();
    try expect(receipts.len == 4);
    for (receipts, [_][]const u8{ "initialize", "notifications/initialized", "tools/list", "tools/list" }, 0..) |seen, method, i| {
        try eql("/mcp", seen.target);
        try eql(method, try text(seen.body, "method"));
        try has(seen.header("Accept") orelse return error.MissingAccept, "text/event-stream");
        try expect(seen.header("Authorization") == null);
        try not(seen.bytes, private);
        for (seen.headers) |h| {
            try not(h.name, private);
            try not(h.value, private);
        }
        if (i > 0) {
            try eql(session_id, seen.header("Mcp-Session-Id") orelse return error.MissingSessionId);
            try eql("2025-11-25", seen.header("MCP-Protocol-Version") orelse return error.MissingProtocolVersion);
        }
    }
    const notification = receipts[1].body;
    try expect(notification == .object and notification.object.get("id") == null);
    try eql("cursor-a", try text(try field(receipts[3].body, "params"), "cursor"));
}

const exposureInit: Endpoint.Reply = .{ .body =
    \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"fixture","version":"1"},"instructions":"SERVER_HINT_MARKER"}}
};
const exposureNotify: Endpoint.Reply = .{ .status = 202, .body = "" };

fn writeExposureConfig(ctx: *Case, path: []const u8, endpoint: []const u8, fields: []const u8) !void {
    const url = try addMcp(ctx, endpoint);
    try ctx.write(path, try std.mem.concat(ctx.a, u8, &.{ "{\"mcpServers\":{\"demo\":{\"url\":\"", url, "\"", fields, "}}}" }));
}

fn exposureRefusals(ctx: *Case) !void {
    var endpoint: Endpoint = undefined;
    const base = try endpoint.create(ctx, &.{});
    defer endpoint.destroy();
    const port = try number(base);
    try writeExposureConfig(ctx, "bad-exposure.json", base, ",\"toolExposure\":{\"read*\":\"direct\",\"other\":\"INVALID_MODE_MARKER\"}");
    try writeExposureConfig(ctx, "extra-exposure.json", base, ",\"exposure\":\"direct\",\"headers\":{\"X-Fixture\":\"EXTRA_HEADER_MARKER\"}");
    try writeExposureConfig(ctx, "disabled-exposure.json", base, ",\"exposure\":\"direct\",\"enabled\":false");
    try writeExposureConfig(ctx, "plain-exposure.json", base, ",\"exposure\":\"direct\"");
    for ([_]struct { file: []const u8, tag: []const u8 }{
        .{ .file = "bad-exposure.json", .tag = "InvalidMcpToolExposure" },
        .{ .file = "extra-exposure.json", .tag = "McpProbeNotPermitted" },
        .{ .file = "disabled-exposure.json", .tag = "McpProbeNotPermitted" },
    }) |scenario| {
        const out = try ctx.pi(&.{ "mcp", "list", "--config", scenario.file, "--probe", "demo", "--port", port, "--tool-exposure", "--json" }, .{ .mock = false, .success = false });
        try eql("", out.stdout);
        try has(out.stderr, scenario.tag);
        try hide(out, "INVALID_MODE_MARKER");
        try hide(out, "EXTRA_HEADER_MARKER");
    }
    const legacy = try ctx.pi(&.{ "mcp", "list", "--config", "plain-exposure.json", "--probe", "demo", "--port", port, "--json" }, .{ .mock = false, .success = false });
    try eql("", legacy.stdout);
    try has(legacy.stderr, "McpProbeNotPermitted");
    const missing_probe = try ctx.pi(&.{ "mcp", "list", "--config", "unused-exposure.json", "--tool-exposure" }, .{ .mock = false, .success = false });
    try has(missing_probe.stderr, "InvalidMcpArguments");
    const common = [_][]const u8{ "mcp", "list", "--config", "unused-exposure.json", "--probe", "demo", "--port", port, "--tool-exposure" };
    for ([_]struct { more: []const []const u8, tag: []const u8 }{
        .{ .more = &.{"--resource-summary"}, .tag = "InvalidMcpArguments" },
        .{ .more = &.{"--tool-exposure"}, .tag = "InvalidMcpArguments" },
        .{ .more = &.{"--offline"}, .tag = "McpProbeDisabled" },
        .{ .more = &.{ "--project-config", "unused-overlay.json" }, .tag = "McpProbeDisabled" },
    }) |scenario| {
        const args = try std.mem.concat(ctx.a, []const u8, &.{ &common, scenario.more });
        const out = try ctx.pi(args, .{ .mock = false, .success = false });
        try eql("", out.stdout);
        try has(out.stderr, scenario.tag);
    }
    try expect((try endpoint.finish()).len == 0);
}

fn exposureView(ctx: *Case) !void {
    try exposureRefusals(ctx);
    const page_one: Endpoint.Reply = .{ .body =
        \\{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"read.data","description":"DESCRIPTION_MARKER","inputSchema":{"type":"object","title":"SCHEMA_MARKER"}},{"name":"read.note","inputSchema":{}},{"name":"hide.entry","inputSchema":{}}],"nextCursor":"EXPOSURE_CURSOR_MARKER"}}
    };
    const page_two: Endpoint.Reply = .{ .body =
        \\{"jsonrpc":"2.0","id":3,"result":{"tools":[{"name":"say","inputSchema":{}},{"name":"other","inputSchema":{}}]}}
    };
    const batch = [_]Endpoint.Reply{ exposureInit, exposureNotify, page_one, page_two };
    const replies = batch ++ batch ++ batch;
    var endpoint: Endpoint = undefined;
    const base = try endpoint.create(ctx, &replies);
    defer endpoint.destroy();
    const port = try number(base);
    try request(ctx, "original-exposure.json", base);
    const url = try addMcp(ctx, base);
    try ctx.write("selected-exposure.json", try std.mem.concat(ctx.a, u8, &.{
        "{\"mcpServers\":{\"demo\":{\"url\":\"",                                            url,
        "\",\"description\":\"CONFIG_MARKER\",\"exposure\":\"deferred\",\"toolExposure\":", "{\"read*\":\"direct\",\"read.*\":\"hidden\",\"read.data\":\"deferred\",\"hide*\":\"hidden\",\"say\":\"codemode-deferred\"}},",
        "\"unselected\":{\"url\":\"",                                                       url,
        "\",\"exposure\":\"IGNORED_INVALID_MODE\"}}}",
    }));
    try ctx.env.put("PI_API_KEY", "NO_EXPOSURE_AUTH");
    const original = try ctx.pi(&.{ "mcp", "list", "--config", "original-exposure.json", "--probe", "demo", "--port", port, "--json" }, .{ .mock = false });
    try eql("", original.stderr);
    try eql(try std.mem.concat(ctx.a, u8, &.{
        "{\"name\":\"demo\",\"port\":",                                                port, ",\"protocolVersion\":\"2025-11-25\",",
        "\"tools\":[\"read.data\",\"read.note\",\"hide.entry\",\"say\",\"other\"]}\n",
    }), original.stdout);
    const common = [_][]const u8{ "mcp", "list", "--config", "selected-exposure.json", "--probe", "demo", "--port", port, "--tool-exposure" };
    const json = try ctx.pi(try std.mem.concat(ctx.a, []const u8, &.{ &common, &.{"--json"} }), .{ .mock = false });
    try eql("", json.stderr);
    try eql("{\"tools\":[{\"name\":\"read.data\",\"mode\":\"deferred\"},{\"name\":\"read.note\",\"mode\":\"direct\"}," ++
        "{\"name\":\"say\",\"mode\":\"codemode\"},{\"name\":\"other\",\"mode\":\"deferred\"}]}\n", json.stdout);
    const plain = try ctx.pi(&common, .{ .mock = false });
    try eql("", plain.stderr);
    try eql("read.data\tdeferred\nread.note\tdirect\nsay\tcodemode\nother\tdeferred\n", plain.stdout);
    for ([_][]const u8{ "hide.entry", "SERVER_HINT_MARKER", "DESCRIPTION_MARKER", "SCHEMA_MARKER", "CONFIG_MARKER", "EXPOSURE_CURSOR_MARKER", "NO_EXPOSURE_AUTH", url }) |marker| {
        try hide(json, marker);
        try hide(plain, marker);
    }
    const receipts = try endpoint.finish();
    try expect(receipts.len == replies.len);
    const methods = [_][]const u8{ "initialize", "notifications/initialized", "tools/list", "tools/list" };
    for (receipts, 0..) |receipt, i| {
        try eql("/mcp", receipt.target);
        try eql(methods[i % methods.len], try text(receipt.body, "method"));
        try expect(receipt.header("Authorization") == null);
        try not(receipt.bytes, "NO_EXPOSURE_AUTH");
        if (i % methods.len == 3) try eql("EXPOSURE_CURSOR_MARKER", try text(try field(receipt.body, "params"), "cursor"));
    }
    try exposureInventoryRefusals(ctx);
}

fn exposureInventoryRefusals(ctx: *Case) !void {
    const first: Endpoint.Reply = .{ .body =
        \\{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"visible","inputSchema":{}},{"name":"hidden","inputSchema":{}}],"nextCursor":"repeat"}}
    };
    for ([_]struct { body: []const u8, tag: []const u8 }{
        .{
            .body = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"tools\":[{\"name\":\"hidden\",\"inputSchema\":{}}]}}",
            .tag = "DuplicateMcpTool",
        },
        .{
            .body = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"tools\":[],\"nextCursor\":\"repeat\"}}",
            .tag = "InvalidMcpCursor",
        },
    }, 0..) |scenario, i| {
        var endpoint: Endpoint = undefined;
        const base = try endpoint.create(ctx, &.{ exposureInit, exposureNotify, first, .{ .body = scenario.body } });
        defer endpoint.destroy();
        const path = try std.fmt.allocPrint(ctx.a, "exposure-refusal-{d}.json", .{i});
        try writeExposureConfig(ctx, path, base, ",\"exposure\":\"hidden\",\"toolExposure\":{\"visible\":\"direct\"}");
        const out = try ctx.pi(&.{ "mcp", "list", "--config", path, "--probe", "demo", "--port", try number(base), "--tool-exposure", "--json" }, .{ .mock = false, .success = false });
        try eql("", out.stdout);
        try has(out.stderr, scenario.tag);
        try expect((try endpoint.finish()).len == 4);
    }
}

const resourceInit = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{\"resources\":{\"listChanged\":true}},\"serverInfo\":{\"name\":\"fixture\",\"version\":\"1\"}}}";

fn countedResources(ctx: *Case) !void {
    const notify: Endpoint.Reply = .{ .status = 202, .body = "" };
    const boot: Endpoint.Reply = .{ .body = resourceInit };
    const no_resource: Endpoint.Reply = .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"serverInfo\":{\"name\":\"fixture\",\"version\":\"1\"}}}" };
    var endpoint: Endpoint = undefined;
    const base = try endpoint.create(ctx, &.{
        boot,
        notify,
        boot,
        notify,
        .{ .content_type = "text/event-stream", .body = "data: {\"jsonrpc\":\"2.0\",\"id\":10,\"result\":{\"resources\":[{\"uri\":\"file:///SYNTHETIC_PRIVATE_PATH\",\"name\":\"HIDDEN_NAME\",\"description\":\"DO-NOT-DISPLAY\"}],\"nextCursor\":\"CURSOR-MARKER\"}}\r\n\r\n" },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":11,\"result\":{\"resources\":[{\"uri\":\"urn:fixture:OPAQUE_ID\",\"name\":\"ANOTHER_HIDDEN_NAME\"}]}}" },
        no_resource,
        notify,
    });
    defer endpoint.destroy();
    try request(ctx, "counted.json", base);
    try ctx.env.put("PI_API_KEY", "NO_AMBIENT_AUTH");
    const common = &[_][]const u8{ "mcp", "list", "--config", "counted.json", "--probe", "demo", "--port", try number(base), "--json" };
    const report_args = try std.mem.concat(ctx.a, []const u8, &.{ common, &.{"--resource-summary"} });
    const improper = try ctx.pi(&.{ "mcp", "list", "--config", "counted.json", "--resource-summary" }, .{ .mock = false, .success = false });
    try has(improper.stderr, "InvalidMcpArguments");
    const offline = try ctx.pi(try std.mem.concat(ctx.a, []const u8, &.{ report_args, &.{"--offline"} }), .{ .mock = false, .success = false });
    try has(offline.stderr, "McpProbeDisabled");
    const original = try ctx.pi(common, .{ .mock = false });
    const parsed = try ctx.parse(original.stdout);
    try expect(parsed == .object and parsed.object.get("resourceSummary") == null);
    const out = try ctx.pi(report_args, .{ .mock = false });
    const summary = try field(try ctx.parse(out.stdout), "resourceSummary");
    try expect(try Case.truth(summary, "advertised"));
    try expect((try Case.number(summary, "count")) == 2 and (try Case.number(summary, "pages")) == 2);
    for ([_][]const u8{ "SYNTHETIC_PRIVATE_PATH", "HIDDEN_NAME", "DO-NOT-DISPLAY", "CURSOR-MARKER", "OPAQUE_ID", "NO_AMBIENT_AUTH" }) |marker| try hide(out, marker);
    const absent = try ctx.pi(report_args, .{ .mock = false });
    const empty = try field(try ctx.parse(absent.stdout), "resourceSummary");
    try expect(!try Case.truth(empty, "advertised"));
    try expect((try Case.number(empty, "count")) == 0 and (try Case.number(empty, "pages")) == 0);
    const receipts = try endpoint.finish();
    try expect(receipts.len == 8);
    for (receipts, [_][]const u8{
        "initialize",     "notifications/initialized",
        "initialize",     "notifications/initialized",
        "resources/list", "resources/list",
        "initialize",     "notifications/initialized",
    }, 0..) |receipt, method, i| {
        try eql(method, try text(receipt.body, "method"));
        try eql("/mcp", receipt.target);
        try expect(receipt.header("Authorization") == null);
        try not(receipt.bytes, "NO_AMBIENT_AUTH");
        if (i == 4) {
            const params = try field(receipt.body, "params");
            try expect(params == .object and params.object.get("cursor") == null);
            try expect((try Case.number(receipt.body, "id")) == 10);
        }
        if (i == 5) {
            try eql("CURSOR-MARKER", try text(try field(receipt.body, "params"), "cursor"));
            try expect((try Case.number(receipt.body, "id")) == 11);
        }
    }
}

fn duplicateResources(ctx: *Case) !void {
    var endpoint: Endpoint = undefined;
    const base = try endpoint.create(ctx, &.{
        .{ .body = resourceInit },
        .{ .status = 202, .body = "" },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":10,\"result\":{\"resources\":[{\"uri\":\"file:///NO-PREVIEW\",\"name\":\"hidden\"}],\"nextCursor\":\"next\"}}" },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":11,\"result\":{\"resources\":[{\"uri\":\"file:///NO-PREVIEW\",\"name\":\"other\"}]}}" },
    });
    defer endpoint.destroy();
    try request(ctx, "duplicated.json", base);
    const out = try ctx.pi(&.{
        "mcp", "list", "--config", "duplicated.json", "--probe", "demo", "--port", try number(base), "--json", "--resource-summary",
    }, .{ .mock = false, .success = false });
    try has(out.stderr, "DuplicateMcpResource");
    try eql("", out.stdout);
    try hide(out, "NO-PREVIEW");
    try expect((try endpoint.finish()).len == 4);
}

const read_urn = "urn:fixture:note.v1";
const read_boot: Endpoint.Reply = .{ .body =
    \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{},"resources":{}},"serverInfo":{"name":"fixture","version":"1"}}}
};
const read_notify: Endpoint.Reply = .{ .status = 202, .body = "" };
const read_found: Endpoint.Reply = .{ .body =
    \\{"jsonrpc":"2.0","id":10,"result":{"resources":[{"uri":"urn:fixture:note.v1","name":"OWNED_INVENTORY_MARKER"}]}}
};
const read_first_page: Endpoint.Reply = .{ .body =
    \\{"jsonrpc":"2.0","id":10,"result":{"resources":[{"uri":"urn:fixture:note.v1","name":"OWNED_INVENTORY_MARKER"}],"nextCursor":"OWNED_READ_CURSOR"}}
};

const ResourceReadStep = struct { method: []const u8, id: ?u16 = null };
const read_steps = [_]ResourceReadStep{
    .{ .method = "initialize", .id = 1 },
    .{ .method = "notifications/initialized" },
    .{ .method = "resources/list", .id = 10 },
};
const read_step: ResourceReadStep = .{ .method = "resources/read", .id = 26 };
const read_page_two: ResourceReadStep = .{ .method = "resources/list", .id = 11 };

fn expectResourceReadSteps(receipts: anytype, steps: []const ResourceReadStep) !void {
    try expect(receipts.len == steps.len);
    for (receipts, steps) |receipt, step| {
        try eql("/mcp", receipt.target);
        try eql(step.method, try text(receipt.body, "method"));
        try expect(receipt.header("Authorization") == null and receipt.header("Mcp-Session-Id") == null);
        try not(receipt.bytes, "RESOURCE_READ_FAKE_KEY");
        if (step.id) |id| {
            try expect((try Case.number(receipt.body, "id")) == id);
        } else {
            try expect(receipt.body == .object and receipt.body.object.get("id") == null);
        }
        if (Case.eql(step.method, "resources/read")) {
            const params = try field(receipt.body, "params");
            try expect(params == .object and params.object.count() == 1);
            try eql(read_urn, try text(params, "uri"));
        }
    }
}

fn callResourceRead(ctx: *Case, config: []const u8, endpoint: []const u8, success: bool) !@import("process.zig").Output {
    return ctx.pi(&.{
        "mcp", "list", "--config", config, "--probe", "demo", "--port", try number(endpoint), "--json", "--read-resource", read_urn,
    }, .{ .mock = false, .success = success });
}

fn resourceReadArgumentRefusals(ctx: *Case) !void {
    var endpoint: Endpoint = undefined;
    const base = try endpoint.create(ctx, &.{});
    defer endpoint.destroy();
    const port = try number(base);
    const before = [_][]const u8{ "mcp", "list", "--config", "not-opened-for-read.json", "--probe", "demo", "--port", port };
    for ([_][]const u8{ "file:///fixture", "http://127.0.0.1:1024/mcp", "./fixture", "urn:fixture:note*" }) |uri| {
        const args = try std.mem.concat(ctx.a, []const u8, &.{ &before, &.{ "--json", "--read-resource", uri } });
        const out = try ctx.pi(args, .{ .mock = false, .success = false });
        try eql("", out.stdout);
        try has(out.stderr, "InvalidMcpResourceUri");
        try hide(out, uri);
    }
    for ([_]struct { flags: []const []const u8, tag: []const u8 }{
        .{ .flags = &.{ "--read-resource", read_urn }, .tag = "InvalidMcpArguments" },
        .{ .flags = &.{ "--json", "--tool-exposure", "--read-resource", read_urn }, .tag = "InvalidMcpArguments" },
        .{ .flags = &.{ "--json", "--read-resource", read_urn, "--tool-exposure" }, .tag = "InvalidMcpArguments" },
        .{ .flags = &.{ "--json", "--read-resource", read_urn, "--read-resource", read_urn }, .tag = "InvalidMcpArguments" },
        .{ .flags = &.{ "--json", "--read-resource", read_urn, "--resource-summary" }, .tag = "InvalidMcpArguments" },
        .{ .flags = &.{ "--json", "--read-resource", read_urn, "--project-config", "unopened-overlay.json" }, .tag = "McpProbeDisabled" },
        .{ .flags = &.{ "--json", "--read-resource", read_urn, "--offline" }, .tag = "McpProbeDisabled" },
    }) |scenario| {
        const args = try std.mem.concat(ctx.a, []const u8, &.{ &before, scenario.flags });
        const out = try ctx.pi(args, .{ .mock = false, .success = false });
        try eql("", out.stdout);
        try has(out.stderr, scenario.tag);
    }
    try expect((try endpoint.finish()).len == 0);
}

fn statelessResourceRead(ctx: *Case) !void {
    try ctx.env.put("PI_API_KEY", "RESOURCE_READ_FAKE_KEY");
    try resourceReadArgumentRefusals(ctx);
    var endpoint: Endpoint = undefined;
    const base = try endpoint.create(ctx, &.{
        read_boot,
        read_notify,
        read_first_page,
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":11,\"result\":{\"resources\":[{\"uri\":\"urn:fixture:other\",\"name\":\"OTHER_INVENTORY_MARKER\"}]}}" },
        .{ .body =
        \\{"jsonrpc":"2.0","id":26,"result":{"contents":[{"uri":"urn:fixture:note.v1","mimeType":"text/plain","text":"Fictional caf\u00e9.\nSecond line.","_meta":{"note":"READ_METADATA_MARKER"}}]}}
        },
    });
    defer endpoint.destroy();
    try request(ctx, "read-admitted.json", base);
    const out = try callResourceRead(ctx, "read-admitted.json", base, true);
    try eql("", out.stderr);
    const view = try ctx.parse(out.stdout);
    try expect(view == .object and view.object.count() == 1);
    try eql("Fictional caf\u{e9}.\nSecond line.", try text(view, "text"));
    for ([_][]const u8{ read_urn, base, "OWNED_INVENTORY_MARKER", "OTHER_INVENTORY_MARKER", "OWNED_READ_CURSOR", "READ_METADATA_MARKER", "RESOURCE_READ_FAKE_KEY" }) |marker| try hide(out, marker);
    const receipts = try endpoint.finish();
    const expected = read_steps ++ [_]ResourceReadStep{ read_page_two, read_step };
    try expectResourceReadSteps(receipts, &expected);
    try eql("OWNED_READ_CURSOR", try text(try field(receipts[3].body, "params"), "cursor"));
    try resourceReadInventoryRefusals(ctx);
    try resourceReadResponseRefusals(ctx);
}

fn resourceReadInventoryRefusals(ctx: *Case) !void {
    const no_resources: Endpoint.Reply = .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{\"tools\":{}}}}" };
    const requires_session: Endpoint.Reply = .{ .extra_headers = "Mcp-Session-Id: SESSION_DO_NOT_ACCEPT\r\n", .body = read_boot.body };
    const absent: Endpoint.Reply = .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":10,\"result\":{\"resources\":[{\"uri\":\"urn:fixture:Note.v1\",\"name\":\"different literal\"}]}}" };
    const duplicate: Endpoint.Reply = .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":11,\"result\":{\"resources\":[{\"uri\":\"urn:fixture:note.v1\",\"name\":\"duplicate literal\"}]}}" };
    const replayed_cursor: Endpoint.Reply = .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":11,\"result\":{\"resources\":[],\"nextCursor\":\"OWNED_READ_CURSOR\"}}" };
    const paged_steps = read_steps ++ [_]ResourceReadStep{read_page_two};
    for ([_]struct { replies: []const Endpoint.Reply, steps: []const ResourceReadStep, tag: []const u8 }{
        .{ .replies = &.{requires_session}, .steps = read_steps[0..1], .tag = "McpResourceSessionNotPermitted" },
        .{ .replies = &.{ no_resources, read_notify }, .steps = read_steps[0..2], .tag = "McpResourceNotListed" },
        .{ .replies = &.{ read_boot, read_notify, absent }, .steps = &read_steps, .tag = "McpResourceNotListed" },
        .{ .replies = &.{ read_boot, read_notify, read_first_page, duplicate }, .steps = &paged_steps, .tag = "DuplicateMcpResource" },
        .{ .replies = &.{ read_boot, read_notify, read_first_page, replayed_cursor }, .steps = &paged_steps, .tag = "InvalidMcpCursor" },
    }, 0..) |scenario, index| {
        var endpoint: Endpoint = undefined;
        const base = try endpoint.create(ctx, scenario.replies);
        defer endpoint.destroy();
        const path = try std.fmt.allocPrint(ctx.a, "read-inventory-refusal-{d}.json", .{index});
        try request(ctx, path, base);
        const out = try callResourceRead(ctx, path, base, false);
        try eql("", out.stdout);
        try has(out.stderr, scenario.tag);
        try hide(out, read_urn);
        try expectResourceReadSteps(try endpoint.finish(), scenario.steps);
    }
}

fn resourceReadResponseRefusals(ctx: *Case) !void {
    const oversize = try ctx.a.alloc(u8, 64 * 1024 + 1);
    @memset(oversize, 'a');
    const large = try std.mem.concat(ctx.a, u8, &.{
        "{\"jsonrpc\":\"2.0\",\"id\":26,\"result\":{\"contents\":[{\"uri\":\"" ++ read_urn ++ "\",\"mimeType\":\"text/plain\",\"text\":\"",
        oversize,
        "\"}]}}",
    });
    const content = "{\"uri\":\"" ++ read_urn ++ "\",\"mimeType\":\"text/plain\",\"text\":\"NON_OUTPUT_MARKER\"}";
    const response_prefix = "{\"jsonrpc\":\"2.0\",\"id\":26,\"result\":{\"contents\":[";
    const response_tail = "]}}";
    const good = response_prefix ++ content ++ response_tail;
    const expected = read_steps ++ [_]ResourceReadStep{read_step};
    for ([_]struct { reply: Endpoint.Reply, tag: []const u8 }{
        .{ .reply = .{ .body = response_prefix ++ "{\"uri\":\"urn:fixture:other\",\"mimeType\":\"text/plain\",\"text\":\"NON_OUTPUT_MARKER\"}" ++ response_tail }, .tag = "InvalidMcpResourceRead" },
        .{ .reply = .{ .body = response_prefix ++ "{\"uri\":\"" ++ read_urn ++ "\",\"mimeType\":\"text/plain\",\"text\":\"NON_OUTPUT_MARKER\",\"blob\":\"Tk9ORQ==\"}" ++ response_tail }, .tag = "InvalidMcpResourceRead" },
        .{ .reply = .{ .body = response_prefix ++ content ++ "," ++ content ++ response_tail }, .tag = "InvalidMcpResourceRead" },
        .{ .reply = .{ .body = response_prefix ++ "{\"uri\":\"" ++ read_urn ++ "\",\"mimeType\":\"text/html\",\"text\":\"NON_OUTPUT_MARKER\"}" ++ response_tail }, .tag = "InvalidMcpResourceRead" },
        .{ .reply = .{ .body = large }, .tag = "McpResourceTextTooLarge" },
        .{ .reply = .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":10,\"result\":{\"contents\":[" ++ content ++ response_tail }, .tag = "InvalidMcpResponse" },
        .{ .reply = .{ .status = 307, .extra_headers = "Location: /fixture-must-not-follow\r\n", .body = "" }, .tag = "InvalidMcpResponse" },
        .{ .reply = .{ .extra_headers = "Mcp-Session-Id: SESSION_DO_NOT_ACCEPT\r\n", .body = good }, .tag = "McpResourceSessionNotPermitted" },
    }, 0..) |scenario, index| {
        var endpoint: Endpoint = undefined;
        const base = try endpoint.create(ctx, &.{ read_boot, read_notify, read_found, scenario.reply });
        defer endpoint.destroy();
        const path = try std.fmt.allocPrint(ctx.a, "read-content-refusal-{d}.json", .{index});
        try request(ctx, path, base);
        const out = try callResourceRead(ctx, path, base, false);
        try eql("", out.stdout);
        try has(out.stderr, scenario.tag);
        for ([_][]const u8{ read_urn, "NON_OUTPUT_MARKER", "SESSION_DO_NOT_ACCEPT" }) |marker| try hide(out, marker);
        try expectResourceReadSteps(try endpoint.finish(), &expected);
    }
}

const uri_view_first: Endpoint.Reply = .{ .body =
    \\{"jsonrpc":"2.0","id":10,"result":{"resources":[{"uri":"urn:Fixture:zulu","name":"FIRST_URI_LABEL","description":"URI_VIEW_DESCRIPTION"},{"uri":"file:///URI_VIEW_FILE","name":"FILE_URI_LABEL"},{"uri":"https://fixture.invalid/URI_VIEW_HTTP","name":"HTTP_URI_LABEL"},{"uri":"urn:fixture:alpha","name":"SECOND_URI_LABEL"}],"nextCursor":"URI_VIEW_PAGE_TWO"}}
};

fn callResourceUris(ctx: *Case, config: []const u8, endpoint: []const u8, success: bool) !@import("process.zig").Output {
    return ctx.pi(&.{
        "mcp", "list", "--config", config, "--probe", "demo", "--port", try number(endpoint), "--json", "--resource-uris",
    }, .{ .mock = false, .success = success });
}

fn resourceUriArgumentRefusals(ctx: *Case) !void {
    var endpoint: Endpoint = undefined;
    const base = try endpoint.create(ctx, &.{});
    defer endpoint.destroy();
    const port = try number(base);
    const before = [_][]const u8{ "mcp", "list", "--config", "not-opened-for-uris.json", "--probe", "demo", "--port", port };
    for ([_]struct { flags: []const []const u8, tag: []const u8 }{
        .{ .flags = &.{"--resource-summary"}, .tag = "InvalidMcpArguments" },
        .{ .flags = &.{"--tool-exposure"}, .tag = "InvalidMcpArguments" },
        .{ .flags = &.{ "--read-resource", read_urn }, .tag = "InvalidMcpArguments" },
        .{ .flags = &.{ "--project-config", "unopened-uri-overlay.json" }, .tag = "McpProbeDisabled" },
        .{ .flags = &.{"--offline"}, .tag = "McpProbeDisabled" },
    }) |scenario| {
        for ([_]bool{ false, true }) |uri_first| {
            const with_uris: []const []const u8 = &.{"--resource-uris"};
            const left = if (uri_first) with_uris else scenario.flags;
            const right = if (uri_first) scenario.flags else with_uris;
            const args = try std.mem.concat(ctx.a, []const u8, &.{ &before, &.{"--json"}, left, right });
            const out = try ctx.pi(args, .{ .mock = false, .success = false });
            try eql("", out.stdout);
            try has(out.stderr, scenario.tag);
        }
    }
    for ([_][]const []const u8{
        &.{"--resource-uris"},
        &.{ "--json", "--resource-uris", "--resource-uris" },
    }) |flags| {
        const args = try std.mem.concat(ctx.a, []const u8, &.{ &before, flags });
        const out = try ctx.pi(args, .{ .mock = false, .success = false });
        try eql("", out.stdout);
        try has(out.stderr, "InvalidMcpArguments");
    }
    const no_probe = try ctx.pi(&.{
        "mcp", "list", "--config", "not-opened-for-uris.json", "--json", "--resource-uris",
    }, .{ .mock = false, .success = false });
    try eql("", no_probe.stdout);
    try has(no_probe.stderr, "InvalidMcpArguments");
    const no_config = try ctx.pi(&.{
        "mcp", "list", "--probe", "demo", "--port", port, "--json", "--resource-uris",
    }, .{ .mock = false, .success = false });
    try eql("", no_config.stdout);
    try has(no_config.stderr, "InvalidMcpArguments");
    try writeExposureConfig(ctx, "uri-policy-refused.json", base, ",\"exposure\":\"direct\"");
    try writeExposureConfig(ctx, "uri-disabled-refused.json", base, ",\"enabled\":false");
    for ([_][]const u8{ "uri-policy-refused.json", "uri-disabled-refused.json" }) |path| {
        const out = try callResourceUris(ctx, path, base, false);
        try eql("", out.stdout);
        try has(out.stderr, "McpProbeNotPermitted");
    }
    try expect((try endpoint.finish()).len == 0);
}

fn statelessResourceUris(ctx: *Case) !void {
    try ctx.env.put("PI_API_KEY", "RESOURCE_READ_FAKE_KEY");
    try resourceUriArgumentRefusals(ctx);
    var boundary: [257]u8 = undefined;
    @memset(&boundary, 'z');
    const prefix = "urn:fixture:";
    @memcpy(boundary[0..prefix.len], prefix);
    const at_limit = boundary[0..256];
    const second = try std.mem.concat(ctx.a, u8, &.{
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"result\":{\"resources\":[{\"uri\":\"",
        at_limit,
        "\",\"name\":\"BOUNDARY_URI_LABEL\"},{\"uri\":\"",
        &boundary,
        "\",\"name\":\"OVERLONG_URI_LABEL\"},{\"uri\":\"urn:fixture:middle\",\"name\":\"LAST_URI_LABEL\"}]}}",
    });
    var endpoint: Endpoint = undefined;
    const base = try endpoint.create(ctx, &.{ read_boot, read_notify, uri_view_first, .{ .body = second } });
    defer endpoint.destroy();
    try request(ctx, "uri-view.json", base);
    const out = try callResourceUris(ctx, "uri-view.json", base, true);
    try eql("", out.stderr);
    try eql(try std.mem.concat(ctx.a, u8, &.{
        "{\"uris\":[\"urn:Fixture:zulu\",\"urn:fixture:alpha\",\"",
        at_limit,
        "\",\"urn:fixture:middle\"]}\n",
    }), out.stdout);
    for ([_][]const u8{
        "URI_VIEW_DESCRIPTION",
        "URI_VIEW_FILE",
        "URI_VIEW_HTTP",
        "URI_VIEW_PAGE_TWO",
        "FIRST_URI_LABEL",
        "BOUNDARY_URI_LABEL",
        &boundary,
        base,
        "RESOURCE_READ_FAKE_KEY",
    }) |marker| try hide(out, marker);
    const receipts = try endpoint.finish();
    const expected = read_steps ++ [_]ResourceReadStep{read_page_two};
    try expectResourceReadSteps(receipts, &expected);
    try eql("URI_VIEW_PAGE_TWO", try text(try field(receipts[3].body, "params"), "cursor"));
    try resourceUriEmptyAndLateRefusals(ctx, &expected);
}

fn resourceUriEmptyAndLateRefusals(ctx: *Case, expected: []const ResourceReadStep) !void {
    {
        var endpoint: Endpoint = undefined;
        const base = try endpoint.create(ctx, &.{
            .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{\"tools\":{}}}}" },
            read_notify,
        });
        defer endpoint.destroy();
        try request(ctx, "uri-view-empty.json", base);
        const out = try callResourceUris(ctx, "uri-view-empty.json", base, true);
        try eql("", out.stderr);
        try eql("{\"uris\":[]}\n", out.stdout);
        try expectResourceReadSteps(try endpoint.finish(), read_steps[0..2]);
    }

    const repeated_unsupported = "{\"jsonrpc\":\"2.0\",\"id\":11,\"result\":{\"resources\":[{\"uri\":\"file:///URI_VIEW_FILE\",\"name\":\"DUPLICATE_LABEL\"}]}}";
    const replayed_cursor = "{\"jsonrpc\":\"2.0\",\"id\":11,\"result\":{\"resources\":[],\"nextCursor\":\"URI_VIEW_PAGE_TWO\"}}";
    const empty_page = "{\"jsonrpc\":\"2.0\",\"id\":11,\"result\":{\"resources\":[]}}";
    for ([_]struct { reply: Endpoint.Reply, tag: []const u8 }{
        .{ .reply = .{ .body = repeated_unsupported }, .tag = "DuplicateMcpResource" },
        .{ .reply = .{ .body = replayed_cursor }, .tag = "InvalidMcpCursor" },
        .{ .reply = .{ .extra_headers = "Mcp-Session-Id: URI_VIEW_SESSION\r\n", .body = empty_page }, .tag = "McpResourceSessionNotPermitted" },
    }, 0..) |scenario, index| {
        var endpoint: Endpoint = undefined;
        const base = try endpoint.create(ctx, &.{ read_boot, read_notify, uri_view_first, scenario.reply });
        defer endpoint.destroy();
        const path = try std.fmt.allocPrint(ctx.a, "uri-view-late-{d}.json", .{index});
        try request(ctx, path, base);
        const out = try callResourceUris(ctx, path, base, false);
        try eql("", out.stdout);
        try has(out.stderr, scenario.tag);
        try hide(out, "urn:Fixture:zulu");
        try hide(out, "URI_VIEW_SESSION");
        try expectResourceReadSteps(try endpoint.finish(), expected);
    }
}

fn refused(ctx: *Case) !void {
    for ([_]Endpoint.Reply{
        .{ .status = 307, .extra_headers = "Location: /do-not-follow\r\n", .body = "" },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":22,\"result\":{}}" },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"message\":\"PRIVATE_MARKER\"}}" },
    }) |reply| {
        var fixture: Endpoint = undefined;
        const base = try fixture.create(ctx, &.{reply});
        defer fixture.destroy();
        try request(ctx, "fixture.json", base);
        const out = try ctx.pi(&.{ "mcp", "list", "--config", "fixture.json", "--probe", "demo", "--port", try number(base) }, .{ .mock = false, .success = false });
        try expect((try fixture.finish()).len == 1);
        try hide(out, "PRIVATE_MARKER");
    }
}
