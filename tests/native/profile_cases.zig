//! Offline profiles, literal inputs, and local package registry behavior.
const std = @import("std");
const Case = @import("case.zig");
const Io = std.Io;
const Json = Case.Json;
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const text = Case.text;
const field = Case.field;
const at = Case.at;
const has = Case.contains;
const not = Case.absent;
const state = "{\"type\":\"get_state\"}\n";
const commands = "{\"type\":\"get_commands\"}\n";

pub const cases = .{
    .{ "test_piped_stdin_strict_flags_and_literal_separator", literal },
    .{ "test_text_filters_terminal_controls_and_preserves_json", controls },
    .{ "test_agent_dir_precedence_and_profile_isolation", profiles },
    .{ "test_agent_dir_subcommands_sessions_and_literal_double_dash", profileStorage },
    .{ "test_max_thinking_guidance_is_available_and_cycles_back_to_off", thinking },
    .{ "test_settings_layers_and_tool_modifiers", settings },
    .{ "test_turn_limit_is_not_reported_as_a_final_answer", turns },
    .{ "test_local_package_lifecycle_manifest_scope_and_no_execution", localPackage },
    .{ "test_rejects_bad_package_paths_and_preserves_registry", badPackage },
};

fn literal(ctx: *Case) !void {
    _ = try ctx.pi(&.{ "--session", "pipe.jsonl" }, .{ .input = "inspect this\nsecond line" });
    const pipe = try ctx.jsonLines(try ctx.read("pipe.jsonl"));
    try expect(pipe.len > 1);
    const body = try text(pipe[1], "content");
    const cleaned = try std.mem.replaceOwned(u8, ctx.a, body, "\r\n", "\n");
    try eql("inspect this\nsecond line", cleaned);
    _ = try ctx.pi(&.{ "--session", "literal.jsonl", "-p", "--", "--unknown", "@literal" }, .{});
    const markers = try ctx.jsonLines(try ctx.read("literal.jsonl"));
    try expect(markers.len > 1);
    try eql("--unknown @literal", try text(markers[1], "content"));
    for ([_][]const []const u8{
        &.{"--no-toools"},
        &.{ "--name", "--no-tools" },
        &.{ "--mode", "wrong" },
        &.{ "--max-turns", "0" },
        &.{ "--tools", "read,+grep" },
        &.{ "--tools", "-g*" },
        &.{ "--mode", "rpc", "--interactive" },
        &.{ "--session", "a", "--fork", "b" },
    }) |flags| {
        const all = try std.mem.concat(ctx.a, []const u8, &.{ flags, &.{ "-p", "not sent" } });
        const bad = try ctx.pi(all, .{ .success = false });
        try not(try std.ascii.allocLowerString(ctx.a, bad.stderr), "panic");
        try not(bad.stdout, "hello");
    }
}

fn controls(ctx: *Case) !void {
    const raw = "OK\x1b[31m!\x07\u{009b}\u{202e}??";
    try ctx.answers(&.{raw});
    for ([_][]const []const u8{ &.{"-p"}, &.{ "--stream", "-p" }, &.{"-i"} }, 0..) |flags, i| {
        const args = try std.mem.concat(ctx.a, []const u8, &.{ &.{"--no-session"}, flags, &.{"demo"} });
        const out = try ctx.pi(args, .{ .input = if (i == 2) "/quit\n" else "" });
        try has(out.stdout, "??");
        for ([_][]const u8{ "\x1b", "\x07", "\u{009b}", "\u{202e}" }) |c| try not(out.stdout, c);
    }
    const json = try ctx.pi(&.{ "--no-session", "--mode", "json", "demo" }, .{});
    const events = try ctx.pick(try ctx.jsonLines(json.stdout), "type", "assistant");
    try expect(events.len > 0);
    try eql(raw, try text(events[0], "text"));
}

fn rpcState(ctx: *Case, flags: []const []const u8) !Json {
    const args = try std.mem.concat(ctx.a, []const u8, &.{ &.{"--no-session"}, flags });
    const results = try ctx.rpc(state, args);
    try expect(results.len == 1);
    return Case.data(results[0]);
}

fn model(ctx: *Case, target: []const u8, flags: []const []const u8) !void {
    try eql(target, try text(try field(try rpcState(ctx, flags), "model"), "id"));
}

fn profiles(ctx: *Case) !void {
    for ([_][]const u8{ "agent", "upstream", "custom" }) |name| {
        const path = try std.fmt.allocPrint(ctx.a, "{s}/settings.json", .{name});
        try ctx.write(path, try std.json.Stringify.valueAlloc(ctx.a, .{ .defaultModel = name }, .{}));
    }
    try ctx.env.put("PI_CODING_AGENT_DIR", "~/upstream");
    try model(ctx, "agent", &.{});
    try model(ctx, "custom", &.{ "--agent-dir", "custom" });
    try expect(ctx.env.orderedRemove("PI_AGENT_DIR"));
    try model(ctx, "upstream", &.{});
    try model(ctx, "custom", &.{ "--agent-dir", "agent", "--agent-dir", "~/custom" });
    _ = try ctx.pi(&.{ "--agent-dir", "", "-p", "invalid" }, .{ .success = false });
    _ = try ctx.pi(&.{ "--agent-dir", "-nt", "invalid" }, .{ .success = false });
    // A local dummy marker is only for profile isolation. No provider is
    // contacted and the private sandbox is removed before the test finishes.
    _ = try ctx.pi(&.{ "--agent-dir", "custom", "-i", "--no-session" }, .{ .input = "/login openai fixture-only\n/quit\n" });
    try expect((try ctx.dir.statFile(ctx.io, "custom/credentials", .{})).kind == .file);
    try expect(!(try ctx.exists("agent/credentials")));
    try expect(!(try ctx.exists("upstream/credentials")));
}

fn filesWithSuffix(ctx: *Case, parent: []const u8, suffix: []const u8, depth: u2) anyerror![]const []const u8 {
    const directory = try ctx.dir.openDir(ctx.io, parent, .{ .iterate = true });
    defer directory.close(ctx.io);
    var list: std.ArrayList([]const u8) = .empty;
    var iter = directory.iterate();
    while (try iter.next(ctx.io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, suffix)) {
            try list.append(ctx.a, try std.fs.path.join(ctx.a, &.{ parent, entry.name }));
        } else if (entry.kind == .directory and depth > 0) {
            const name = try std.fs.path.join(ctx.a, &.{ parent, entry.name });
            try list.appendSlice(ctx.a, try filesWithSuffix(ctx, name, suffix, depth - 1));
        }
    }
    return list.items;
}

fn profileStorage(ctx: *Case) !void {
    try expect(ctx.env.orderedRemove("PI_SESSION_DIR"));
    try ctx.write("profile/mcp.json", "{\"mcpServers\":{\"example\":{\"enabled\":false}}}");
    for ([_][]const []const u8{
        &.{ "--agent-dir", "profile", "mcp", "list" },
        &.{ "mcp", "list", "--agent-dir", "profile" },
    }) |args| try has((try ctx.pi(args, .{ .mock = false })).stdout, "example");
    _ = try ctx.pi(&.{ "--agent-dir", "profile", "--session-id", "profileTest", "-p", "--", "--agent-dir", "other" }, .{});
    const owned = try filesWithSuffix(ctx, "profile/sessions", ".jsonl", 1);
    try expect(owned.len == 1);
    const native = try ctx.read(owned[0]);
    try has(native, "--agent-dir other");
    try expect(!(try ctx.exists("other")));
    try has((try ctx.pi(&.{ "--agent-dir", "profile", "--list-sessions" }, .{ .mock = false })).stdout, "profileTest");
    try ctx.env.put("PI_CODING_AGENT_SESSION_DIR", "~/from-env");
    _ = try ctx.pi(&.{ "-p", "hello" }, .{});
    try expect((try filesWithSuffix(ctx, "from-env", ".jsonl", 0)).len == 1);
    try ctx.env.put("PI_SESSION_DIR", try ctx.path("sessions"));
    _ = try ctx.pi(&.{ "-p", "native" }, .{});
    _ = try ctx.pi(&.{ "-p", "--session-dir", "from-cli", "custom" }, .{});
    try expect((try filesWithSuffix(ctx, "sessions", ".jsonl", 0)).len == 1);
    try expect((try filesWithSuffix(ctx, "from-cli", ".jsonl", 0)).len == 1);
}

fn thinking(ctx: *Case) !void {
    const results = try ctx.rpc("{\"type\":\"get_available_thinking_levels\"}\n" ++ state ++ "{\"type\":\"cycle_thinking_level\"}\n", &.{ "--no-session", "--thinking", "max" });
    try expect(results.len == 3);
    const levels = try field(try Case.data(results[0]), "levels");
    try expect(levels == .array);
    var has_max = false;
    for (levels.array.items) |level| if (Case.eql(try Case.jsonText(level), "max")) {
        has_max = true;
    };
    try expect(has_max);
    try eql("max", try text(try Case.data(results[1]), "thinkingLevel"));
    try eql("off", try text(try Case.data(results[2]), "level"));
}

fn settings(ctx: *Case) !void {
    try ctx.write("agent/settings.json",
        \\{"defaultModel":"global-model","defaultProvider":"mock","defaultThinkingLevel":"low","defaultTools":["read","ls"],"maxTurns":2}
    );
    try ctx.write(".pi/settings.json",
        \\{"defaultModel":"project-model","defaultThinkingLevel":"high","defaultTools":["-ls","+grep"],"compaction":{"enabled":true}}
    );
    const global = try rpcState(ctx, &.{});
    try eql("global-model", try text(try field(global, "model"), "id"));
    try eql("low", try text(global, "thinkingLevel"));
    try expect(!try Case.truth(global, "autoCompactionEnabled"));
    const project = try rpcState(ctx, &.{"--approve"});
    try eql("project-model", try text(try field(project, "model"), "id"));
    try eql("high", try text(project, "thinkingLevel"));
    try expect(try Case.truth(project, "autoCompactionEnabled"));
    try ctx.answersValue(.{
        .{ .content = "", .tool_calls = .{
            .{ .name = "read", .id = "read", .arguments = "{\"path\":\"answers.json\"}" },
            .{ .name = "ls", .id = "ls", .arguments = "{}" },
            .{ .name = "grep", .id = "grep", .arguments = "{\"pattern\":\"json\"}" },
        } },
        .{ .content = "complete" },
    });
    const result = try ctx.pi(&.{ "--approve", "--tools", "-read,+find", "--no-session", "--mode", "json", "-p", "run tests" }, .{});
    const tool_results = try ctx.pick(try ctx.jsonLines(result.stdout), "type", "tool_result");
    try expect(tool_results.len == 3);
    try has(try text(tool_results[0], "text"), "disabled");
    try has(try text(tool_results[1], "text"), "disabled");
    try not(try text(tool_results[2], "text"), "disabled");
}

fn turns(ctx: *Case) !void {
    try ctx.answersValue(.{
        .{ .content = "incomplete", .tool_calls = .{.{ .id = "first", .name = "read", .arguments = "{\"path\":\"missing\"}" }} },
        .{ .content = "finished" },
    });
    const plain = try ctx.pi(&.{ "--max-turns", "1", "--session", "limit.jsonl", "-p", "test" }, .{ .success = false });
    try has(plain.stderr, "TurnLimit");
    try eql("", plain.stdout);
    const session = try ctx.jsonLines(try ctx.read("limit.jsonl"));
    try expect(session.len > 1);
    try eql("tool", try text(session[session.len - 1], "role"));
    const json = try ctx.pi(&.{ "--max-turns", "1", "--no-session", "--mode", "json", "test" }, .{ .success = false });
    const events = try ctx.jsonLines(json.stdout);
    try expect(events.len > 0);
    try eql("turn_limit", try text(events[events.len - 1], "type"));
    try expect((try ctx.pick(events, "type", "done")).len == 0);
}

fn localPackage(ctx: *Case) !void {
    try ctx.write("pkg/resources/checks/SKILL.md", "---\nname: sample\n---\nExplain this.");
    try ctx.write("pkg/resources/templates/review.md", "review $1");
    try ctx.write("pkg/prompts/unlisted.md", "must not be registered");
    try ctx.write("pkg/package.json",
        \\{"name":"@example/package","scripts":{"postinstall":"echo NO > ran.txt"},"pi":{"skills":["./resources/checks"],"prompts":["./resources/templates/*.md"]}}
    );
    _ = try ctx.pi(&.{ "install", "./pkg", "--local" }, .{ .mock = false });
    const original = try ctx.read(".pi/packages.json");
    _ = try ctx.pi(&.{ "install", "-l", "path:./pkg/." }, .{ .mock = false });
    try eql(original, try ctx.read(".pi/packages.json"));
    try has((try ctx.pi(&.{ "list", "--local" }, .{ .mock = false })).stdout, "@example/package");
    try has((try ctx.pi(&.{"list"}, .{ .mock = false })).stdout, "no packages");
    try has((try ctx.pi(&.{ "update", "--local" }, .{ .mock = false })).stdout, "Validated 1");
    const hidden = try ctx.rpc(commands, &.{"--no-session"});
    try expect(hidden.len == 1);
    try ctx.expectJson("[]", try field(try Case.data(hidden[0]), "commands"));
    const visible = try ctx.rpc(commands, &.{ "--approve", "--no-session" });
    try expect(visible.len == 1);
    const items = try field(try Case.data(visible[0]), "commands");
    try expect(items == .array and items.array.items.len == 2);
    var seen: u2 = 0;
    for (items.array.items) |item| {
        const name = try text(item, "name");
        if (Case.eql(name, "review")) seen |= 1;
        if (Case.eql(name, "skill:sample")) seen |= 2;
        const source = try field(item, "sourceInfo");
        try eql("package", try text(source, "origin"));
        try eql("project", try text(source, "scope"));
    }
    try expect(seen == 3);
    _ = try ctx.pi(&.{ "--approve", "--session", "demo.jsonl", "-p", "/review topic" }, .{});
    const recorded = try ctx.jsonLines(try ctx.read("demo.jsonl"));
    try expect(recorded.len > 1);
    try eql("review topic", try text(recorded[1], "content"));
    _ = try ctx.pi(&.{ "remove", "--local", "@example/package" }, .{ .mock = false });
    try ctx.expectJson("[]", try ctx.parse(try ctx.read(".pi/packages.json")));
    try expect((try ctx.dir.statFile(ctx.io, "pkg/package.json", .{})).kind == .file);
    var dirs: std.ArrayList([]const u8) = .empty;
    try dirs.append(ctx.a, ".");
    var i: usize = 0;
    while (i < dirs.items.len) : (i += 1) {
        try expect(i < 128);
        const base = dirs.items[i];
        var d = try ctx.dir.openDir(ctx.io, base, .{ .iterate = true });
        defer d.close(ctx.io);
        var it = d.iterate();
        while (try it.next(ctx.io)) |entry| {
            try expect(!Case.eql(entry.name, "ran.txt"));
            if (entry.kind == .directory) try dirs.append(ctx.a, try std.fs.path.join(ctx.a, &.{ base, entry.name }));
        }
    }
}

fn badPackage(ctx: *Case) !void {
    try ctx.write("plain/prompts/one.md", "ok");
    try ctx.write("bad/package.json", "{\"pi\":{\"prompts\":[\"../plain/prompts/one.md\"]}}");
    _ = try ctx.pi(&.{ "install", "./plain" }, .{ .mock = false });
    const path = "agent/packages.json";
    const saved = try ctx.read(path);
    for ([_][]const u8{ "./bad", "npm:example", "git:example", "./not-found", "answers.json" }) |source| {
        _ = try ctx.pi(&.{ "install", source }, .{ .mock = false, .success = false });
        try eql(saved, try ctx.read(path));
    }
    _ = try ctx.pi(&.{ "remove", "missing" }, .{ .mock = false, .success = false });
    try eql(saved, try ctx.read(path));
    for ([_][]const u8{ "{", "{}", "[{\"path\":\"rel\"}]", "[null]" }) |invalid| {
        try ctx.write(path, invalid);
        _ = try ctx.pi(&.{ "install", "./plain" }, .{ .mock = false, .success = false });
        try eql(invalid, try ctx.read(path));
    }
}
