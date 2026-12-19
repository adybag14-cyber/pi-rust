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
    .{ "test_mcp_project_preview_is_redacted_explicit_and_never_probes", projectPreview },
    .{ "test_mcp_explicit_loopback_handshake_and_paginated_read_only_inventory", handshake },
    .{ "test_mcp_resource_summary_is_explicit_bounded_and_redacted", countedResources },
    .{ "test_mcp_resource_summary_rejects_duplicate_items_without_partial_stdout", duplicateResources },
    .{ "test_mcp_redirects_remote_errors_and_unmatched_ids_fail_closed", refused },
} ++ @import("sdk_mcp_templates.zig").cases;

fn hide(out: @import("process.zig").Output, pattern: []const u8) !void {
    try not(out.stdout, pattern);
    try not(out.stderr, pattern);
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
