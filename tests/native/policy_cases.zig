//! Exercise provider protocol and privacy policies with fixed loopback data.
const std = @import("std");
const Case = @import("case.zig");
const Endpoint = @import("loopback.zig");
const pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
const image = "{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"" ++ pixel ++ "\"}";
const url_data = "data:image/png;base64," ++ pixel;

pub const cases = .{
    .{ "test_system_prompt_survives_reload_and_context_flag", contextFlags },
    .{ "test_no_context_flags_keep_owned_system_and_append_on_reload_offline", contextFlagsOffline },
    .{ "test_system_file_inputs_reload_and_never_guess_literal_filenames", systemReload },
    .{ "test_explicit_output_ceiling_across_four_protocols", outputBudget },
    .{ "test_output_ceiling_recomputed_on_switch_and_not_raised_by_project", modelSwitch },
    .{ "test_image_routing_and_transcript_redaction", imageRoutes },
    .{ "test_local_png_resize_requires_profile_and_preserves_attachment_denial", localPngPreparation },
    .{ "test_rpc_image_queue_replay_and_end_of_turn_redaction", imageQueue },
    .{ "test_rpc_async_image_only_prompt_owns_bytes_until_worker_exits", imageLifetime },
    .{ "test_reject_bad_and_blocked_images_before_provider", imageGuards },
    .{ "test_external_edit_stops_stale_tool_batch_and_later_prompts_until_reload", staleSession },
};

fn args(ctx: *Case, groups: []const []const []const u8) ![]const []const u8 {
    return std.mem.concat(ctx.a, []const u8, groups);
}

fn firstSys(request: Endpoint.Request) ![]const u8 {
    return Case.text(try Case.at(try Case.field(request.body, "messages"), 0), "content");
}

fn contextFlags(ctx: *Case) !void {
    // The admitted profile path intentionally resembles a project marker.
    const profile = "local-profile";
    const profile_dir = try ctx.path(profile);
    try ctx.env.put("PI_AGENT_DIR", profile_dir);
    try ctx.write(profile ++ "/AGENTS.md", "user-context-token");
    try ctx.write(profile ++ "/CLAUDE.md", "fallback-only-token");
    try ctx.write(profile ++ "/SYSTEM.md", "user-system-token");
    try ctx.write("AGENTS.md", "local-context-token");
    try ctx.write(".pi/SYSTEM.md", "local-system-token");
    try ctx.write(".pi/APPEND_SYSTEM.md", "local-append-token");
    try ctx.write(".pi/skills/auto/SKILL.md", "---\ndescription: auto-skill-token\n---\nbody-not-system-token");
    try ctx.write(".pi/skills/manual/SKILL.md", "---\ndescription: manual-skill-token\ndisable-model-invocation: true\n---\nmanual");
    const sample = [_]Endpoint.Reply{.{ .body = "{\"choices\":[{\"message\":{\"content\":\"complete\"}}]}" }} ** 4;
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &sample);
    defer server.destroy();
    const opts = [_][]const u8{ "--provider", "openai", "--base-url", url, "--api-key", "NOT-A-KEY", "--no-session" };
    _ = try ctx.pi(&(opts ++ [_][]const u8{ "-p", "default" }), .{ .mock = false });
    _ = try ctx.pi(&(opts ++ [_][]const u8{ "--approve", "-p", "project" }), .{ .mock = false });
    _ = try ctx.pi(&(opts ++ [_][]const u8{
        "--interactive",      "--approve",  "--system-prompt", "override", "--append-system-prompt", "extra",
        "--no-context-files", "--thinking", "low",
    }), .{ .mock = false, .input = "first\n/reload\nsecond\n/quit\n" });
    const seen = try server.finish();
    try std.testing.expectEqual(@as(usize, 4), seen.len);
    const a = try firstSys(seen[0]);
    const b = try firstSys(seen[1]);
    const c = try firstSys(seen[2]);
    try std.testing.expectEqualStrings(c, try firstSys(seen[3]));
    try Case.contains(a, "user-system-token");
    const profile_context = try std.fs.path.join(ctx.a, &.{ profile_dir, "AGENTS.md" });
    const profile_section = try std.fmt.allocPrint(ctx.a, "## {s}\n\nuser-context-token\n\n", .{profile_context});
    try Case.contains(a, profile_section);
    try Case.absent(a, "fallback-only-token");
    const project_context = try ctx.path("AGENTS.md");
    const project_heading = try std.fmt.allocPrint(ctx.a, "## {s}\n", .{project_context});
    try Case.absent(a, project_heading);
    for ([_][]const u8{ "local-context-token", "local-system-token", "local-append-token" }) |token|
        try Case.absent(a, token);
    const user = std.mem.indexOf(u8, b, "user-context-token") orelse return error.MissingUserContext;
    const project = std.mem.indexOf(u8, b, "local-context-token") orelse return error.MissingProjectContext;
    try std.testing.expect(user < project);
    try Case.contains(b, "local-system-token");
    try Case.absent(b, "user-system-token");
    for ([_][]const u8{ "override", "extra", "local-append-token", "auto-skill-token", "Thinking level: low" }) |token| try Case.contains(c, token);
    for ([_][]const u8{ "context-token", "manual-skill-token", "body-not-system-token", "local-system-token" }) |token| try Case.absent(c, token);
}

fn contextFlagsOffline(ctx: *Case) !void {
    const Expect = struct { system_equals: []const u8, last_contains: []const u8 };
    const Turn = struct { content: []const u8, expect: Expect };
    const base = [_][]const u8{ "--no-session", "--no-tools", "--no-skills", "--thinking", "off" };
    const cwd = "isolated/project";

    try ctx.write("agent/AGENTS.override.md", "\xef\xbb\xbfprofile context");
    try ctx.write("agent/AGENTS.md", "shadowed profile context");
    try ctx.write("agent/SYSTEM.md", "profile instructions");
    try ctx.write("agent/APPEND_SYSTEM.md", "profile append");
    try ctx.write("isolated/CLAUDE.md", "would\x00fail if read");
    try ctx.write("isolated/project/AGENTS.md", "would\x00fail if read");
    try ctx.write("isolated/project/.pi/SYSTEM.md", "project instructions");
    try ctx.write("isolated/project/.pi/APPEND_SYSTEM.md", "project append");
    try ctx.write("isolated/project/exact-system.md", "explicit instructions");

    // No approval: the profile override is real, but neither owned project
    // canary is consulted. The mock compares all bytes, not a substring.
    const profile_path = try std.fs.path.join(ctx.a, &.{ try ctx.path("agent"), "AGENTS.override.md" });
    const normal = try std.fmt.allocPrint(ctx.a, "profile instructions\n\nprofile append\n\n# Project context files\n\n## {s}\n\nprofile context\n\n", .{profile_path});
    try ctx.answersValue([_]Turn{.{ .content = "profile-control-ok", .expect = .{ .system_equals = normal, .last_contains = "profile-control" } }});
    const original = try ctx.pi(&(base ++ [_][]const u8{ "-p", "profile-control" }), .{ .cwd = cwd });
    try Case.contains(original.stdout, "profile-control-ok");

    // Approved project SYSTEM and append still load. Profile and project
    // context files deliberately fail decoding if the flag loses its effect.
    try ctx.write("agent/AGENTS.override.md", "would\x00fail if read");
    for ([_][]const u8{ "--no-context-files", "-nc" }) |flag| {
        const common = try args(ctx, &.{ &base, &.{ "-i", "--approve", flag, "--append-system-prompt", "explicit append" } });
        for ([_]bool{ false, true }) |explicit| {
            const run_args = if (explicit)
                try args(ctx, &.{ common, &.{ "--system-prompt", "@exact-system.md" } })
            else
                common;
            const initial = if (explicit) "explicit instructions" else "project instructions";
            const exact = try std.mem.concat(ctx.a, u8, &.{ initial, "\n\nprofile append\n\nproject append\n\nexplicit append" });
            try ctx.answersValue([_]Turn{
                .{ .content = "first-no-context-ok", .expect = .{ .system_equals = exact, .last_contains = "first-local-turn" } },
                .{ .content = "reloaded-no-context-ok", .expect = .{ .system_equals = exact, .last_contains = "second-local-turn" } },
            });
            const result = try ctx.pi(run_args, .{ .cwd = cwd, .input = "first-local-turn\n/reload\nsecond-local-turn\n/quit\n" });
            try Case.contains(result.stdout, "first-no-context-ok");
            try Case.contains(result.stdout, "Reloaded: 0 context file(s), 0 skill(s), 0 template(s)");
            try Case.contains(result.stdout, "reloaded-no-context-ok");
            try Case.absent(result.stdout, "MockSystemMismatch");
        }
    }
}

fn systemReload(ctx: *Case) !void {
    try ctx.write("policy.md", "\u{feff}first-policy");
    try ctx.write("append.md", "\u{feff}additional-policy");
    try ctx.write("literal.md", "sensitive-file-must-not-send");
    try ctx.write("agent/AGENTS.override.md", "\u{feff}override-context");
    try ctx.write("agent/AGENTS.md", "unselected-context");
    const sample = "{\"choices\":[{\"message\":{\"content\":\"accepted\"}}]}";
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &.{
        .{ .body = sample, .replace_fixture = .{ .file = "policy.md", .data = "second-policy" } },
        .{ .body = sample, .replace_fixture = .{ .file = "policy.md", .data = "bad\x00input" } },
        .{ .body = sample, .replace_fixture = .{ .file = "policy.md", .data = "done" } },
    });
    defer server.destroy();
    const opts = [_][]const u8{ "--provider", "openai", "--base-url", url, "--api-key", "NOT-A-KEY", "--no-session" };
    const result = try ctx.pi(&(opts ++ [_][]const u8{
        "-i",                     "--system-prompt",  "@policy.md", "--append-system-prompt", "@append.md", "--append-system-prompt", "literal.md",
        "--append-system-prompt", "@@literal-marker",
    }), .{ .mock = false, .input = "one\n/reload\ntwo\n/reload\nthree\n/quit\n" });
    try Case.contains(result.stdout, "InvalidContextEncoding");
    _ = try ctx.pi(&(opts ++ [_][]const u8{ "--system-prompt", "@missing.md", "-p", "skip" }), .{ .mock = false, .success = false });
    const seen = try server.finish();
    try std.testing.expectEqual(@as(usize, 3), seen.len);
    const a = try firstSys(seen[0]);
    const b = try firstSys(seen[1]);
    const c = try firstSys(seen[2]);
    try Case.contains(a, "first-policy");
    try Case.contains(b, "second-policy");
    try std.testing.expectEqualStrings(b, c);
    for ([_][]const u8{ a, b, c }) |system| {
        for ([_][]const u8{ "override-context", "additional-policy", "literal.md", "@literal-marker" }) |token|
            try Case.contains(system, token);
        for ([_][]const u8{ "\u{feff}", "sensitive-file-must-not-send", "unselected-context" }) |token|
            try Case.absent(system, token);
    }
}

const Protocol = struct { flags: []const []const u8, reply: []const u8, output_key: []const u8 };
const pro = [_]Protocol{
    .{ .flags = &.{"openai"}, .reply = "{\"choices\":[{\"message\":{\"content\":\"ok\"}}]}", .output_key = "max_completion_tokens" },
    .{ .flags = &.{ "openai", "--api", "openai-responses" }, .reply = "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}]}", .output_key = "max_output_tokens" },
    .{ .flags = &.{"anthropic"}, .reply = "{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}", .output_key = "max_tokens" },
    .{ .flags = &.{"google"}, .reply = "{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"ok\"}]},\"finishReason\":\"STOP\"}]}", .output_key = "maxOutputTokens" },
};

fn outputBudget(ctx: *Case) !void {
    for (pro, 0..) |scenario, i| {
        var server: Endpoint = undefined;
        const url = try server.create(ctx, &.{ .{ .body = scenario.reply }, .{ .body = scenario.reply } });
        defer server.destroy();
        const fixed = try args(ctx, &.{ &.{"--provider"}, scenario.flags, &.{ "--base-url", url, "--api-key", "dummy", "--no-session" } });
        _ = try ctx.pi(try args(ctx, &.{ fixed, &.{ "-p", "plain" } }), .{ .mock = false });
        _ = try ctx.pi(try args(ctx, &.{ fixed, &.{ "--max-output-tokens", "95", "-p", "limited" } }), .{ .mock = false });
        if (i == 3) for ([_][]const u8{ "0", "-1", "1.5", "1000000001" }) |value| {
            _ = try ctx.pi(try args(ctx, &.{ fixed, &.{ "--max-output-tokens", value, "-p", "bad" } }), .{ .mock = false, .success = false });
        };
        const seen = try server.finish();
        try std.testing.expectEqual(@as(usize, 2), seen.len);
        const before = if (i == 3) seen[0].body.object.get("generationConfig") orelse Case.Json{ .object = .{} } else seen[0].body;
        const after = if (i == 3) try Case.field(seen[1].body, "generationConfig") else seen[1].body;
        try std.testing.expectEqual(@as(i64, 95), try Case.number(after, scenario.output_key));
        if (i == 2) try std.testing.expectEqual(@as(i64, 8192), try Case.number(before, scenario.output_key)) else try std.testing.expect((before.object.get(scenario.output_key) orelse .null) == .null);
    }
}

fn modelSwitch(ctx: *Case) !void {
    const responses = [_]Endpoint.Reply{.{ .body = pro[0].reply }} ** 4;
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &responses);
    defer server.destroy();
    try ctx.write("fixture.json", try std.json.Stringify.valueAlloc(ctx.a, .{
        .providers = .{ .local = .{ .baseUrl = url, .api = "openai-completions", .models = .{
            .{ .id = "small", .maxTokens = 31 }, .{ .id = "large", .maxTokens = 900 },
        } } },
    }, .{}));
    try ctx.write("agent/settings.json", "{\"maxOutputTokens\":63}");
    try ctx.write(".pi/settings.json", "{\"maxOutputTokens\":800}");
    const base = [_][]const u8{ "--models-file", "fixture.json", "--provider", "local", "--api-key", "dummy", "--no-session", "--approve", "-i" };
    for ([_][]const []const u8{ &.{}, &.{ "--max-output-tokens", "43" } }, [_][]const u8{ "63", "43" }) |extras, expected| {
        const result = try ctx.pi(try args(ctx, &.{ &base, extras }), .{ .mock = false, .input = "first\n/model large\n/settings\nsecond\n/quit\n" });
        try Case.contains(result.stdout, try std.fmt.allocPrint(ctx.a, "max_output_tokens={s}", .{expected}));
    }
    const wire = try server.finish();
    try std.testing.expectEqual(@as(usize, 4), wire.len);
    for (wire, [_]i64{ 31, 63, 31, 43 }) |request, ceiling|
        try std.testing.expectEqual(ceiling, try Case.number(request.body, "max_completion_tokens"));
}

fn writePixel(ctx: *Case) !void {
    const d = std.base64.standard.Decoder;
    const out = try ctx.a.alloc(u8, try d.calcSizeForSlice(pixel));
    try d.decode(out, pixel);
    try ctx.write("pixel.png", out);
}

fn messageParts(row: Case.Json, field: []const u8, section: []const u8, first: bool) ![]const Case.Json {
    const messages = (try Case.field(row, field)).array.items;
    const selected = if (first) messages[0] else messages[messages.len - 1];
    return (try Case.field(selected, section)).array.items;
}

fn imageRoutes(ctx: *Case) !void {
    try writePixel(ctx);
    const replies = [_][]const u8{
        "{\"choices\":[{\"message\":{\"content\":\"done\"}}]}",
        "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}]}",
        "{\"content\":[{\"type\":\"text\",\"text\":\"done\"}]}",
        "{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"done\"}]},\"finishReason\":\"STOP\"}]}",
    };
    for (pro, replies, 0..) |scenario, reply, i| {
        var server: Endpoint = undefined;
        const url = try server.create(ctx, &.{ .{ .body = reply }, .{ .body = reply } });
        defer server.destroy();
        const path = try std.fmt.allocPrint(ctx.a, "image-{d}.jsonl", .{i});
        const out = try ctx.pi(try args(ctx, &.{
            &.{"--provider"},                                                                                 scenario.flags,
            &.{ "--base-url", url, "--api-key", "dummy", "--session", path, "-i", "describe", "@pixel.png" },
        }), .{ .mock = false, .input = "second prompt\n/quit\n" });
        try Case.absent(out.stdout, pixel);
        try Case.absent(out.stderr, pixel);
        const stored = try ctx.read(path);
        try Case.absent(stored, pixel);
        try Case.contains(try Case.text((try ctx.jsonLines(stored))[1], "content"), "omitted from history");
        const seen = try server.finish();
        try std.testing.expectEqual(@as(usize, 2), seen.len);
        try Case.absent(seen[1].bytes, pixel);
        const parts = switch (i) {
            0, 2 => try messageParts(seen[0].body, "messages", "content", false),
            1 => try messageParts(seen[0].body, "input", "content", true),
            3 => try messageParts(seen[0].body, "contents", "parts", false),
            else => unreachable,
        };
        try std.testing.expectEqual(@as(usize, 2), parts.len);
        switch (i) {
            0 => try ctx.expectJson("{\"type\":\"image_url\",\"image_url\":{\"url\":\"" ++ url_data ++ "\"}}", parts[1]),
            1 => try ctx.expectJson("{\"type\":\"input_image\",\"image_url\":\"" ++ url_data ++ "\"}", parts[1]),
            2 => try ctx.expectJson("{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"" ++ pixel ++ "\"}", try Case.field(parts[1], "source")),
            3 => try ctx.expectJson("{\"mimeType\":\"image/png\",\"data\":\"" ++ pixel ++ "\"}", try Case.field(parts[1], "inlineData")),
            else => unreachable,
        }
        try std.testing.expectEqualStrings("describe", try Case.text(parts[0], "text"));
    }
}

fn appendFixtureChunk(writer: *std.Io.Writer, tag: *const [4]u8, data: []const u8) !void {
    var bits: [4]u8 = undefined;
    std.mem.writeInt(u32, &bits, @intCast(data.len), .big);
    try writer.writeAll(&bits);
    try writer.writeAll(tag);
    try writer.writeAll(data);
    var crc = std.hash.Crc32.init();
    crc.update(tag);
    crc.update(data);
    std.mem.writeInt(u32, &bits, crc.final(), .big);
    try writer.writeAll(&bits);
}

fn wideFixture(ctx: *Case) ![]u8 {
    const width = 2002;
    var rows: [width * 3 + 1]u8 = @splat(75);
    rows[0] = 0; // one RGB row, no PNG input filter
    const flate = std.compress.flate;
    var zbuf: [512]u8 = undefined;
    var work: [flate.max_window_len]u8 = undefined;
    var z: std.Io.Writer = .fixed(&zbuf);
    var encoder = try flate.Compress.init(&z, &work, .zlib, .fastest);
    try encoder.writer.writeAll(&rows);
    try encoder.finish();
    var image_bytes: std.Io.Writer.Allocating = .init(ctx.a);
    defer image_bytes.deinit();
    try image_bytes.writer.writeAll("\x89PNG\r\n\x1a\n");
    var header: [13]u8 = @splat(0);
    std.mem.writeInt(u32, header[0..4], width, .big);
    std.mem.writeInt(u32, header[4..8], 1, .big);
    header[8] = 8;
    header[9] = 2;
    try appendFixtureChunk(&image_bytes.writer, "IHDR", &header);
    try appendFixtureChunk(&image_bytes.writer, "IDAT", z.buffered());
    try appendFixtureChunk(&image_bytes.writer, "IEND", "");
    return image_bytes.toOwnedSlice();
}

fn localPngPreparation(ctx: *Case) !void {
    const original = try wideFixture(ctx);
    try ctx.write("wide.png", original);
    try ctx.write(".pi/settings.json", "{\"images\":{\"autoResize\":true}}");
    const sample = [_]Endpoint.Reply{.{ .body = pro[0].reply }} ** 3;
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &sample);
    defer server.destroy();
    const common = [_][]const u8{ "--provider", "openai", "--base-url", url, "--api-key", "dummy", "--no-session", "-p", "owned png", "@wide.png" };
    _ = try ctx.pi(&common, .{ .mock = false });
    _ = try ctx.pi(&(common ++ [_][]const u8{"--approve"}), .{ .mock = false });
    try ctx.write("agent/settings.json", "{\"images\":{\"autoResize\":true}}");
    _ = try ctx.pi(&common, .{ .mock = false });
    const denied = try ctx.pi(&(common ++ [_][]const u8{"--no-images"}), .{ .mock = false, .success = false });
    try Case.contains(denied.stderr, "ImagesBlocked");
    const seen = try server.finish();
    try std.testing.expectEqual(@as(usize, 3), seen.len);
    for (seen, 0..) |item, i| {
        const parts = try messageParts(item.body, "messages", "content", false);
        try std.testing.expectEqual(@as(usize, 2), parts.len);
        const data = try Case.text(try Case.field(parts[1], "image_url"), "url");
        const prefix = "data:image/png;base64,";
        try std.testing.expect(std.mem.startsWith(u8, data, prefix));
        const decoder = std.base64.standard.Decoder;
        const bytes = try ctx.a.alloc(u8, try decoder.calcSizeForSlice(data[prefix.len..]));
        try decoder.decode(bytes, data[prefix.len..]);
        try std.testing.expect(bytes.len >= 24);
        try std.testing.expectEqual(@as(u32, if (i < 2) 2002 else 2000), std.mem.readInt(u32, bytes[16..20], .big));
        try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, bytes[20..24], .big));
        if (i < 2) try std.testing.expectEqualSlices(u8, original, bytes);
    }
    try std.testing.expectEqualSlices(u8, original, try ctx.read("wide.png"));
}

fn imageQueue(ctx: *Case) !void {
    const sample = [_]Endpoint.Reply{.{ .body = pro[0].reply }} ** 3;
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &sample);
    defer server.destroy();
    const out = try ctx.pi(&.{ "--provider", "openai", "--base-url", url, "--api-key", "dummy", "--no-session", "--mode", "rpc" }, .{
        .mock = false,
        .input = "{\"type\":\"follow_up\",\"message\":\"follow\",\"images\":[" ++ image ++ "]}\n" ++
            "{\"type\":\"prompt\",\"message\":\"initial\",\"images\":[" ++ image ++ "]}\n" ++
            "{\"type\":\"get_messages\"}\n{\"type\":\"prompt\",\"message\":\"independent\"}\n",
    });
    try Case.absent(out.stdout, pixel);
    try Case.absent(out.stderr, pixel);
    const seen = try server.finish();
    try std.testing.expectEqual(@as(usize, 3), seen.len);
    for (seen, [_]usize{ 1, 2, 0 }) |request, count| try std.testing.expectEqual(count, std.mem.count(u8, request.bytes, pixel));
}

fn imageLifetime(ctx: *Case) !void {
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &.{.{ .body = pro[0].reply }});
    defer server.destroy();
    const out = try ctx.pi(&.{
        "--provider",   "openai", "--base-url", url,           "--api-key", "dummy",
        "--no-session", "--mode", "rpc",        "--rpc-async",
    }, .{ .mock = false, .input = "{\"type\":\"prompt\",\"message\":\"\",\"images\":[" ++ image ++ "]}\n" });
    try Case.absent(out.stdout, pixel);
    try Case.absent(out.stderr, pixel);
    const seen = try server.finish();
    try std.testing.expectEqual(@as(usize, 1), seen.len);
    const parts = try messageParts(seen[0].body, "messages", "content", false);
    try std.testing.expectEqualStrings(url_data, try Case.text(try Case.field(parts[0], "image_url"), "url"));
}

fn imageGuards(ctx: *Case) !void {
    try writePixel(ctx);
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &.{});
    defer server.destroy();
    const flags = [_][]const u8{ "--provider", "openai", "--base-url", url, "--api-key", "dummy", "--no-session" };
    const pre = "{\"type\":\"prompt\",\"message\":\"test\",\"images\":[";
    const suffix = "]}\n";
    const one = pre ++ image ++ suffix;
    const malformed = pre ++ "{\"type\":\"image\",\"mimeType\":\"image/jpeg\",\"data\":\"" ++ pixel ++ "\"}" ++ suffix ++
        pre ++ "{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"bad%%\"}" ++ suffix ++
        pre ++ "{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"YWJj\"}" ++ suffix ++
        pre ++ ((image ++ ",") ** 4) ++ image ++ suffix ++
        pre ++ "{\"type\":\"image\",\"url\":\"not-loaded\"}" ++ suffix;
    const bad = try ctx.pi(&(flags ++ [_][]const u8{ "--mode", "rpc" }), .{ .mock = false, .input = malformed });
    const events = try ctx.jsonLines(bad.stdout);
    try std.testing.expectEqual(@as(usize, 5), events.len);
    for (events) |event| try std.testing.expect(!(try Case.truth(event, "success")));
    try Case.absent(bad.stdout, pixel);
    try Case.absent(bad.stderr, pixel);
    const optout = try ctx.pi(&(flags ++ [_][]const u8{ "--mode", "rpc", "--no-images" }), .{ .mock = false, .input = one });
    try Case.contains(optout.stdout, "ImagesBlocked");
    try ctx.write("agent/settings.json", "{\"images\":{\"blockImages\":true}}");
    try ctx.write(".pi/settings.json", "{\"images\":{\"blockImages\":false}}");
    const project = try ctx.pi(&(flags ++ [_][]const u8{ "--mode", "rpc", "--approve" }), .{ .mock = false, .input = one });
    try Case.contains(project.stdout, "ImagesBlocked");
    _ = try ctx.pi(&(flags ++ [_][]const u8{ "-p", "@pixel.png", "--approve" }), .{ .mock = false, .success = false });
    try std.testing.expectEqual(@as(usize, 0), (try server.finish()).len);
}

fn staleSession(ctx: *Case) !void {
    _ = try ctx.pi(&.{ "--session", "shared.jsonl", "--name", "first", "-i" }, .{ .input = "a\nb\nc\nd\n/quit\n" });
    const original = try ctx.jsonLines(try ctx.read("shared.jsonl"));
    const replacement = try ctx.jsonLines(try ctx.read("shared.jsonl"));
    var metadata = replacement[0];
    try metadata.object.put(ctx.a, "name", .{ .string = "outside edit" });
    var buffer = std.Io.Writer.Allocating.init(ctx.a);
    defer buffer.deinit();
    for (replacement, 0..) |row, i| {
        try buffer.writer.writeAll(try std.json.Stringify.valueAlloc(ctx.a, if (i == 0) metadata else row, .{}));
        try buffer.writer.writeByte('\n');
    }
    const reply =
        \\{"choices":[{"finish_reason":"tool_calls","message":{"content":null,"tool_calls":[
        \\{"id":"create","type":"function","function":{"name":"write","arguments":"{\"path\":\"unwanted.txt\",\"content\":\"x\"}"}}
        \\]}}]}
    ;
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &.{
        .{ .body = reply, .replace_fixture = .{ .file = "shared.jsonl", .data = buffer.written() } },
        .{ .body = pro[0].reply },
    });
    defer server.destroy();
    const quoted = try std.json.Stringify.valueAlloc(ctx.a, try ctx.path("shared.jsonl"), .{});
    const request = try std.mem.concat(ctx.a, u8, &.{
        \\{"type":"prompt","message":"first attempt"}
        \\{"type":"set_session_name","name":"not committed"}
        \\{"type":"compact"}
        \\{"type":"prompt","message":"old context"}
        \\{"type":"get_state"}
        \\{"type":"switch_session","sessionPath":
        ,
        quoted,
        \\}
        \\{"type":"prompt","message":"safe after reload"}
        \\{"type":"get_state"}
        \\
    });
    const result = try ctx.pi(&.{
        "--session",  "shared.jsonl", "--provider", "openai", "--api-key", "dummy",
        "--base-url", url,            "--tools",    "write",  "--mode",    "rpc",
    }, .{ .mock = false, .input = request });
    const frames = try ctx.jsonLines(result.stdout);
    const replies = try ctx.pick(frames, "type", "response");
    try std.testing.expectEqual(@as(usize, 8), replies.len);
    const seen = try server.finish();
    try std.testing.expectEqual(@as(usize, 2), seen.len);
    try std.testing.expect(!(try ctx.exists("unwanted.txt")));
    var failures: usize = 0;
    for (replies) |frame| if (!(try Case.truth(frame, "success"))) {
        try std.testing.expectEqualStrings("SessionChanged", try Case.text(frame, "error"));
        failures += 1;
    };
    try std.testing.expectEqual(@as(usize, 3), failures);
    try std.testing.expect((try ctx.pick(try ctx.pick(frames, "type", "agent_end"), "error", "SessionChanged")).len != 0);
    const stale = try Case.data(replies[4]);
    const fresh = try Case.data(replies[7]);
    try std.testing.expectEqualStrings("first", try Case.text(stale, "sessionName"));
    try std.testing.expectEqual(@as(i64, @intCast(original.len - 1)), try Case.number(stale, "messageCount"));
    try std.testing.expectEqualStrings("outside edit", try Case.text(fresh, "sessionName"));
    try std.testing.expectEqual(@as(i64, @intCast(original.len + 1)), try Case.number(fresh, "messageCount"));
    const final = try ctx.jsonLines(try ctx.read("shared.jsonl"));
    try std.testing.expectEqualStrings("safe after reload", try Case.text(final[final.len - 2], "content"));
    try std.testing.expectEqualStrings("ok", try Case.text(final[final.len - 1], "content"));
    try Case.absent(seen[1].bytes, "first attempt");
    try Case.absent(seen[1].bytes, "old context");
}
