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
    .{ "test_auth_check_is_local_redacted_and_has_exact_status_codes", authStatus },
    .{ "test_auth_commands_never_become_prompts_or_emit_secrets", authBoundary },
    .{ "test_local_auth_login_logout_change_only_the_explicit_profile_and_provider", authProfileMutations },
    .{ "test_agent_dir_subcommands_sessions_and_literal_double_dash", profileStorage },
    .{ "test_max_thinking_guidance_is_available_and_cycles_back_to_off", thinking },
    .{ "test_settings_layers_and_tool_modifiers", settings },
    .{ "test_repl_quiet_startup_keeps_replies_and_honours_verbose_override", quietStartup },
    .{ "test_turn_limit_is_not_reported_as_a_final_answer", turns },
    .{ "test_local_package_lifecycle_manifest_scope_and_no_execution", localPackage },
    .{ "test_registered_package_identity_project_filter_shadows_personal_duplicate_only", packageIdentity },
    .{ "test_configured_prompt_files_are_scoped_and_respect_explicit_discovery", configuredPrompts },
    .{ "test_declared_prompt_and_skill_directories_keep_scope_order_and_explicit_invocation", configuredResourceDirectories },
    .{ "test_explicit_skill_and_prompt_paths_classify_owned_files_and_directories_offline", explicitResourceKinds },
    .{ "test_explicit_resource_kind_guard_keeps_names_and_legacy_explicit_paths", explicitResourceControls },
    .{ "test_configured_resource_filters_are_scope_local_and_never_expand_roots", configuredResourceFilters },
    .{ "test_local_package_config_controls_only_selected_categories", configurePackage },
    .{ "test_profile_package_sources_only_narrow_registered_read_only_resources", profilePackageSelection },
    .{ "test_local_package_configuration_filters_an_exact_declared_file", configureResourceFile },
    .{ "test_local_package_resource_inventory_reports_only_declared_choices", listResourceFiles },
    .{ "test_local_package_resource_inventory_inspects_only_the_named_category", listResourceCategory },
    .{ "test_rejects_bad_package_paths_and_preserves_registry", badPackage },
};

fn quietStartup(ctx: *Case) !void {
    const path = "agent/settings.json";
    const answer = "quiet fixture reply";
    const input = "one\n/quit\n";
    try ctx.answers(&.{answer});
    const opts = &[_][]const u8{ "--no-session", "-i" };

    const normal = try ctx.pi(opts, .{ .input = input });
    try has(normal.stdout, "pi (pi-zig) coding agent");
    try has(normal.stdout, "  context=");
    try has(normal.stdout, "Commands: /help");
    try has(normal.stdout, answer);

    try ctx.write(path, "{\"quietStartup\":\"header\"}");
    const header = try ctx.pi(opts, .{ .input = input });
    try has(header.stdout, "pi (pi-zig) coding agent");
    try not(header.stdout, "  context=");
    try not(header.stdout, " skills=");
    try has(header.stdout, "Commands: /help");
    try has(header.stdout, answer);

    try ctx.write(path, "{\"quietStartup\":true}");
    const quiet = try ctx.pi(opts, .{ .input = input });
    try not(quiet.stdout, "pi (pi-zig) coding agent");
    try not(quiet.stdout, "  context=");
    try not(quiet.stdout, "Commands: /help");
    try has(quiet.stdout, answer);
    const verbose = try ctx.pi(&.{ "--no-session", "-i", "--verbose" }, .{ .input = input });
    try has(verbose.stdout, "pi (pi-zig) coding agent");
    try has(verbose.stdout, "  context=");
    try has(verbose.stdout, "Commands: /help");
    try has(verbose.stdout, answer);

    const one = try ctx.pi(&.{ "--no-session", "one" }, .{});
    try eql(answer ++ "\n", one.stdout);
    try eql("{\"quietStartup\":true}", try ctx.read(path));
}

fn configuredPrompts(ctx: *Case) !void {
    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.write("agent/settings.json", "{\"prompts\":[\"chosen/user-note.md\",\"chosen/shared.md\"]}");
    try ctx.write("agent/chosen/user-note.md", "USER-SCOPE $1");
    try ctx.write("agent/chosen/shared.md", "USER-SHARED $1");
    try ctx.write("agent/chosen/not-selected.md", "NOT SELECTED");
    try ctx.write(".pi/settings.json", "\xef\xbb\xbf{\"prompts\":[\"templates/project-note.md\",\"templates/shared.md\"]}");
    try ctx.write(".pi/templates/project-note.md", "PROJECT-SCOPE $1");
    try ctx.write(".pi/templates/shared.md", "PROJECT-SHARED $1");
    try ctx.write("one-off.md", "EXPLICIT $1");

    const question = "{\"type\":\"get_commands\"}\n";
    const ignored = try ctx.rpc(question, &.{ "--no-session", "--no-approve" });
    try std.testing.expectEqual(@as(usize, 1), ignored.len);
    const user = (try Case.field(try Case.data(ignored[0]), "commands")).array.items;
    try std.testing.expectEqual(@as(usize, 2), user.len);
    try std.testing.expectEqual(@as(usize, 1), (try ctx.pick(user, "name", "user-note")).len);
    try std.testing.expectEqual(@as(usize, 0), (try ctx.pick(user, "name", "project-note")).len);
    const user_shared = (try ctx.pick(user, "name", "shared"))[0];
    try std.testing.expectEqualStrings("user", try Case.text(try Case.field(user_shared, "sourceInfo"), "scope"));

    const trusted = try ctx.rpc(
        \\{"type":"get_commands"}
        \\{"type":"reload"}
        \\{"type":"get_commands"}
        \\
    , &.{ "--no-session", "--approve" });
    try std.testing.expectEqual(@as(usize, 3), trusted.len);
    try std.testing.expect(try Case.truth(trusted[1], "success"));
    const first = try Case.field(try Case.data(trusted[0]), "commands");
    const last = try Case.field(try Case.data(trusted[2]), "commands");
    try std.testing.expect(Case.jsonEqual(first, last));
    try std.testing.expectEqual(@as(usize, 3), first.array.items.len);
    const shared = try ctx.pick(first.array.items, "name", "shared");
    try std.testing.expectEqual(@as(usize, 1), shared.len);
    try std.testing.expectEqualStrings("project", try Case.text(try Case.field(shared[0], "sourceInfo"), "scope"));
    try std.testing.expectEqual(@as(usize, 0), (try ctx.pick(first.array.items, "name", "not-selected")).len);
    const project = try ctx.pick(first.array.items, "name", "project-note");
    try std.testing.expectEqual(@as(usize, 1), project.len);
    try std.testing.expectEqualStrings("project", try Case.text(try Case.field(project[0], "sourceInfo"), "scope"));

    _ = try ctx.pi(&.{ "--approve", "--session", "prompt-scope.jsonl", "-p", "/shared exactly" }, .{});
    const session = try ctx.jsonLines(try ctx.read("prompt-scope.jsonl"));
    try std.testing.expectEqualStrings("PROJECT-SHARED exactly", try Case.text(session[1], "content"));

    try ctx.write("outside.md", "OUTSIDE-SCOPE");
    try ctx.write(".pi/settings.json", "{\"prompts\":[\"../outside.md\"]}");
    const rejected = try ctx.pi(&.{ "--approve", "--mode", "rpc", "--no-session" }, .{
        .success = false,
        .input = question,
    });
    try std.testing.expectEqualStrings("", rejected.stdout);
    try Case.contains(rejected.stderr, "InvalidConfiguredPromptPath");
    try Case.absent(rejected.stderr, "OUTSIDE-SCOPE");
    const remains_user = try ctx.rpc(question, &.{ "--no-session", "--no-approve" });
    try std.testing.expectEqual(@as(usize, 2), try Case.count(try Case.data(remains_user[0]), "commands"));
    const only_explicit = try ctx.rpc(question, &.{ "--no-session", "--approve", "--no-prompt-templates", "--prompt-template", "one-off.md" });
    const only = (try Case.field(try Case.data(only_explicit[0]), "commands")).array.items;
    try std.testing.expectEqual(@as(usize, 1), only.len);
    try std.testing.expectEqualStrings("one-off", try Case.text(only[0], "name"));
}

fn configuredResourceDirectories(ctx: *Case) !void {
    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.write("agent/settings.json", "{\"prompts\":[\"selected\"],\"skills\":[\"training\"]}");
    try ctx.write("agent/selected/zeta.md", "ZETA $1");
    try ctx.write("agent/selected/alpha.md", "USER ALPHA $1");
    try ctx.write("agent/selected/hidden/nested.md", "NOT SCANNED");
    try ctx.write("agent/training/review/SKILL.md", "---\nname: chosen-review\n---\nOWNED REVIEW");
    try ctx.write("agent/training/review/notes.md", "NOT AN EXTRA SKILL");
    try ctx.write(".pi/settings.json", "{\"prompts\":[\"selected\"]}");
    try ctx.write(".pi/selected/alpha.md", "PROJECT ALPHA $1");

    const isolated = try ctx.rpc(commands, &.{ "--no-session", "--no-approve" });
    const user = (try Case.field(try Case.data(isolated[0]), "commands")).array.items;
    try std.testing.expectEqual(@as(usize, 3), user.len);
    try std.testing.expectEqualStrings("skill:chosen-review", try Case.text(user[0], "name"));
    try std.testing.expectEqualStrings("alpha", try Case.text(user[1], "name"));
    try std.testing.expectEqualStrings("zeta", try Case.text(user[2], "name"));
    try std.testing.expectEqualStrings("user", try Case.text(try Case.field(user[1], "sourceInfo"), "scope"));

    const granted = try ctx.rpc(commands, &.{ "--no-session", "--approve" });
    const both = (try Case.field(try Case.data(granted[0]), "commands")).array.items;
    try std.testing.expectEqual(@as(usize, 3), both.len);
    const alpha = (try ctx.pick(both, "name", "alpha"))[0];
    try std.testing.expectEqualStrings("project", try Case.text(try Case.field(alpha, "sourceInfo"), "scope"));
    _ = try ctx.pi(&.{ "--approve", "--session", "dir-resource.jsonl", "-p", "/alpha literal" }, .{});
    const saved = try ctx.jsonLines(try ctx.read("dir-resource.jsonl"));
    try std.testing.expectEqualStrings("PROJECT ALPHA literal", try Case.text(saved[1], "content"));

    const disabled = try ctx.rpc(commands, &.{ "--no-session", "--approve", "--no-skills", "--no-prompt-templates" });
    try std.testing.expectEqual(@as(usize, 0), try Case.count(try Case.data(disabled[0]), "commands"));
}

fn explicitResourceKinds(ctx: *Case) !void {
    try ctx.write("agent/skills/profile-auto/SKILL.md", "---\ndescription: profile auto\n---\nprofile automatic");
    try ctx.write(".pi/skills/project-auto/SKILL.md", "---\ndescription: project auto\n---\nproject automatic");
    try ctx.write("agent/prompts/profile-note.md", "profile automatic");
    try ctx.write(".pi/prompts/project-note.md", "project automatic");

    try ctx.write("skill-root/bare-child/SKILL.md", "---\nname: bare-skill\n---\nowned bare skill body");
    try ctx.write("skill-folder.md/nested/SKILL.md", "---\nname: suffix-skill\n---\nowned suffix skill body");
    try ctx.write("exact-skill.md", "---\nname: leaf-skill\n---\nowned file skill body");
    try ctx.write("prompt-root/bare-prompt.md", "owned bare prompt body $1");
    try ctx.write("prompt-folder.md/suffix-prompt.md", "owned suffix prompt body $1");
    try ctx.write("exact-prompt.md", "owned file prompt body $1");

    const base = [_][]const u8{ "--no-session", "--no-tools", "--no-context-files", "--approve" };
    const paths = [_][]const u8{
        "--skill",           "skill-root",  "--skill",           "skill-folder.md",  "--skill",           try ctx.path("exact-skill.md"),
        "--prompt-template", "prompt-root", "--prompt-template", "prompt-folder.md", "--prompt-template", "exact-prompt.md",
    };
    const skills = [_][]const u8{ "skill:bare-skill", "skill:suffix-skill", "skill:leaf-skill" };
    const prompts = [_][]const u8{ "bare-prompt", "suffix-prompt", "exact-prompt" };
    const auto_skills = [_][]const u8{ "skill:profile-auto", "skill:project-auto" };
    const auto_prompts = [_][]const u8{ "profile-note", "project-note" };
    const states = [_]struct { flags: []const []const u8, automatic_skills: bool, automatic_prompts: bool }{
        .{ .flags = &.{}, .automatic_skills = true, .automatic_prompts = true },
        .{ .flags = &.{"--no-skills"}, .automatic_skills = false, .automatic_prompts = true },
        .{ .flags = &.{"-ns"}, .automatic_skills = false, .automatic_prompts = true },
        .{ .flags = &.{"--no-prompt-templates"}, .automatic_skills = true, .automatic_prompts = false },
        .{ .flags = &.{"-np"}, .automatic_skills = true, .automatic_prompts = false },
        .{ .flags = &.{ "-ns", "--no-prompt-templates" }, .automatic_skills = false, .automatic_prompts = false },
    };
    for (states) |scenario| {
        const argv = try std.mem.concat(ctx.a, []const u8, &.{ &base, &paths, scenario.flags });
        const receipt = try ctx.rpc(commands ++ "{\"type\":\"reload\"}\n" ++ commands, argv);
        try std.testing.expectEqual(@as(usize, 3), receipt.len);
        try expect(try Case.truth(receipt[1], "success"));
        const before = try field(try Case.data(receipt[0]), "commands");
        const after = try field(try Case.data(receipt[2]), "commands");
        try expect(Case.jsonEqual(before, after));
        const rows = before.array.items;
        try std.testing.expectEqual(6 + (if (scenario.automatic_skills) auto_skills.len else 0) + (if (scenario.automatic_prompts) auto_prompts.len else 0), rows.len);
        for (skills ++ prompts) |name| {
            const found = try ctx.pick(rows, "name", name);
            try std.testing.expectEqual(@as(usize, 1), found.len);
            try eql("temporary", try text(try field(found[0], "sourceInfo"), "scope"));
        }
        for (auto_skills) |name| try std.testing.expectEqual(@as(usize, @intFromBool(scenario.automatic_skills)), (try ctx.pick(rows, "name", name)).len);
        for (auto_prompts) |name| try std.testing.expectEqual(@as(usize, @intFromBool(scenario.automatic_prompts)), (try ctx.pick(rows, "name", name)).len);
    }

    const Turn = struct { content: []const u8, expect: struct { last_contains: []const u8 } };
    try ctx.answersValue([_]Turn{
        .{ .content = "owned-skill-ok", .expect = .{ .last_contains = "owned suffix skill body" } },
        .{ .content = "owned-prompt-ok", .expect = .{ .last_contains = "owned bare prompt body argument" } },
    });
    const used = try ctx.pi(&(base ++ paths ++ [_][]const u8{ "-i", "--no-skills", "-np" }), .{
        .input = "/skill:suffix-skill\n/reload\n/bare-prompt argument\n/quit\n",
    });
    try has(used.stdout, "owned-skill-ok");
    try has(used.stdout, "Reloaded: 0 context file(s), 3 skill(s), 3 template(s)");
    try has(used.stdout, "owned-prompt-ok");
}

fn explicitResourceControls(ctx: *Case) !void {
    try ctx.write("agent/prompts/legacy-name.md", "owned legacy name text");
    try ctx.write("not-markdown.txt", "not a resource");
    try ctx.write("outside-relative.md", "owned relative legacy text");
    try ctx.write("outside-absolute.md", "owned absolute legacy text");
    try ctx.makeDir("child");
    const Turn = struct { content: []const u8, expect: struct { last_contains: []const u8 } };
    try ctx.answersValue([_]Turn{.{ .content = "legacy-name-ok", .expect = .{ .last_contains = "owned legacy name text" } }});
    const named = try ctx.pi(&.{ "--no-session", "--no-context-files", "--prompt-template", "legacy-name", "-p" }, .{});
    try has(named.stdout, "legacy-name-ok");
    const invalid = try ctx.pi(&.{ "--no-session", "--no-context-files", "--prompt-template", "./not-markdown.txt", "-p" }, .{ .success = false });
    try not(invalid.stdout, "legacy-name-ok");
    try has(invalid.stderr, "ExpectedMarkdown");

    // Both test paths are owned by this case, but outside the child CWD.
    // Keep the original explicit-path route without adding a metadata probe.
    const legacy = try ctx.pi(&.{
        "--no-session",      "--no-context-files",     "--no-prompt-templates", "--mode",                            "rpc",
        "--prompt-template", "../outside-relative.md", "--prompt-template",     try ctx.path("outside-absolute.md"),
    }, .{ .cwd = "child", .input = commands });
    const rows = try ctx.jsonLines(legacy.stdout);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    const list = (try field(try Case.data(rows[0]), "commands")).array.items;
    try std.testing.expectEqual(@as(usize, 2), list.len);
    for ([_][]const u8{ "outside-relative", "outside-absolute" }) |name|
        try std.testing.expectEqual(@as(usize, 1), (try ctx.pick(list, "name", name)).len);
}

fn configuredResourceFilters(ctx: *Case) !void {
    try ctx.env.put("PI_OFFLINE", "1");
    const user_settings = "{\"prompts\":[\"selected\",\"!selected/*.md\",\"+selected/keep.md\",\"+outside.md\"],\"skills\":[\"training\",\"-training/removed/SKILL.md\"]}";
    const project_settings = "{\"prompts\":[\"project-selection\",\"!project-selection/blocked.md\",\"-selected/keep.md\"]}";
    try ctx.write("agent/settings.json", user_settings);
    try ctx.write("agent/selected/keep.md", "SYNTHETIC KEPT $1");
    try ctx.write("agent/selected/removed.md", "SYNTHETIC HIDDEN");
    try ctx.write("agent/outside.md", "NO NEW RESOURCE ROOT");
    try ctx.write("agent/training/visible/SKILL.md", "---\nname: scoped-visible\n---\nVISIBLE SKILL");
    try ctx.write("agent/training/removed/SKILL.md", "---\nname: scoped-removed\n---\nHIDDEN SKILL");
    try ctx.write(".pi/settings.json", project_settings);
    try ctx.write(".pi/project-selection/project-added.md", "PROJECT KEPT");
    try ctx.write(".pi/project-selection/blocked.md", "PROJECT EXCLUDED");
    const local = try ctx.rpc(commands, &.{ "--no-session", "--no-approve" });
    const before = (try Case.field(try Case.data(local[0]), "commands")).array.items;
    try std.testing.expectEqual(@as(usize, 2), before.len);
    try std.testing.expectEqualStrings("skill:scoped-visible", try Case.text(before[0], "name"));
    try std.testing.expectEqualStrings("keep", try Case.text(before[1], "name"));

    const approved = try ctx.rpc(commands, &.{ "--no-session", "--approve" });
    const after = (try Case.field(try Case.data(approved[0]), "commands")).array.items;
    try std.testing.expectEqual(@as(usize, 3), after.len);
    try std.testing.expectEqual(@as(usize, 1), (try ctx.pick(after, "name", "project-added")).len);
    const kept = try ctx.pick(after, "name", "keep");
    try std.testing.expectEqual(@as(usize, 1), kept.len);
    try std.testing.expectEqualStrings("user", try Case.text(try Case.field(kept[0], "sourceInfo"), "scope"));
    _ = try ctx.pi(&.{ "--approve", "--session", "scoped-resource-filters.jsonl", "-p", "/keep example" }, .{});
    const saved = try ctx.jsonLines(try ctx.read("scoped-resource-filters.jsonl"));
    try std.testing.expectEqualStrings("SYNTHETIC KEPT example", try Case.text(saved[1], "content"));
    try std.testing.expectEqualStrings(user_settings, try ctx.read("agent/settings.json"));
    try std.testing.expectEqualStrings(project_settings, try ctx.read(".pi/settings.json"));
}

fn localAuth(ctx: *Case, argv: []const []const u8, code: u8) ![]const u8 {
    const run = try ctx.pi(argv, .{ .mock = false, .success = code == 0 });
    try expect(run.term == .exited and run.term.exited == code);
    try not(run.stdout, "private-fixture");
    try not(run.stderr, "private-fixture");
    try eql("", run.stderr);
    return std.mem.trimEnd(u8, run.stdout, "\r\n");
}

fn authStatus(ctx: *Case) !void {
    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.write(".pi/settings.json", "not JSON");
    try ctx.write("agent/settings.json", "not JSON");
    try eql("not_ready", try localAuth(ctx, &.{ "auth", "check", "--provider", "openai" }, 1));
    const unknown = try localAuth(ctx, &.{ "auth", "check", "--provider", "private-fixture", "--json" }, 1);
    try ctx.expectJson(
        \\{"provider":"unknown","status":"not_ready","reason":"provider_not_found"}
    , try ctx.parse(unknown));
    const empty = try localAuth(ctx, &.{ "auth", "check", "--model", "gpt-4o", "--json", "--no-refresh" }, 1);
    try ctx.expectJson(
        \\{"provider":"openai","status":"not_ready","reason":"credentials_not_configured"}
    , try ctx.parse(empty));

    try ctx.env.put("OPENAI_API_KEY", "private-fixture");
    const ready = try localAuth(ctx, &.{ "auth", "check", "--model", "openai/gpt-4o", "--json", "--offline" }, 0);
    try ctx.expectJson(
        \\{"provider":"openai","status":"ready","authType":"api_key"}
    , try ctx.parse(ready));
    try eql("invalid", try localAuth(ctx, &.{ "auth", "check", "--provider", "google", "--model", "openai/gpt-4o" }, 2));
    try eql("invalid", try localAuth(ctx, &.{ "auth", "check", "--model", "openai/unknown-private-fixture" }, 2));
    try ctx.env.put("OPENAI_BASE_URL", "http://127.0.0.1:1");
    try eql("invalid", try localAuth(ctx, &.{ "auth", "check", "--provider", "openai" }, 2));
    try expect(ctx.env.orderedRemove("OPENAI_BASE_URL"));
    try expect(ctx.env.orderedRemove("OPENAI_API_KEY"));

    const profile = "ANTHROPIC_API_KEY=private-fixture\n";
    try ctx.write("alt/credentials", profile);
    try eql("ready", try localAuth(ctx, &.{ "--agent-dir", "alt", "auth", "check", "--provider", "anthropic" }, 0));
    try eql("not_ready", try localAuth(ctx, &.{ "auth", "check", "--provider", "anthropic" }, 1));
    try eql(profile, try ctx.read("alt/credentials"));
    try ctx.write("alt/credentials", "ANTHROPIC_API_KEY=private-fixture invalid\n");
    const invalid = try localAuth(ctx, &.{ "auth", "check", "--agent-dir", "alt", "--provider", "anthropic", "--json" }, 2);
    try ctx.expectJson(
        \\{"provider":"anthropic","status":"invalid","reason":"invalid_state"}
    , try ctx.parse(invalid));
    try expect((try ctx.sessionFiles()).len == 0);
}

fn authBoundary(ctx: *Case) !void {
    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.env.put("PI_MOCK_SCRIPT", try ctx.path("answers.json"));
    const fixture = "OPENAI_API_KEY=private-fixture\n";
    try ctx.write("agent/credentials", fixture);
    for ([_][]const []const u8{
        &.{ "auth", "login", "private-fixture" },
        &.{ "auth", "logout", "openai" },
        &.{ "auth", "print-api-key", "--provider", "openai" },
        &.{ "auth", "print-bearer-token", "--provider", "openai" },
        &.{ "auth", "check", "--provider", "openai", "--credentials" },
        &.{ "auth", "check", "--provider", "openai", "private-fixture" },
        &.{ "auth", "check", "--provider", "openai", "--api-key", "dummy" },
        &.{ "--offline", "auth", "login", "private-fixture" },
        &.{ "-p", "auth", "login", "private-fixture" },
    }) |argv| {
        const rejected = try ctx.pi(argv, .{ .mock = false, .success = false });
        try expect(rejected.term == .exited and rejected.term.exited != 0);
        try eql("", rejected.stdout);
        try not(rejected.stderr, "private-fixture");
    }
    try eql(fixture, try ctx.read("agent/credentials"));
    try expect((try ctx.sessionFiles()).len == 0);
    try expect(ctx.env.orderedRemove("PI_MOCK_SCRIPT"));
    const literal_prompt = try ctx.pi(&.{ "-p", "--no-tools", "--no-session", "--", "auth", "check" }, .{});
    try Case.expectLine(literal_prompt.stdout, "hello");
}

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

fn packageIdentity(ctx: *Case) !void {
    const shared = "@local/identity-shared";
    const personal_registry = "agent/packages.json";
    const local_registry = ".pi/packages.json";
    const exact_denied = "prompts/owned-denied.md";
    try ctx.write("shared/package.json", "{\"name\":\"" ++ shared ++ "\",\"pi\":{\"skills\":[\"./skills\"],\"prompts\":[\"./" ++ exact_denied ++ "\",\"./prompts/*.md\"]}}");
    try ctx.write("shared/skills/check/SKILL.md", "---\nname: shared-check\n---\nowned shared skill");
    try ctx.write("shared/prompts/owned-kept.md", "owned shared prompt");
    try ctx.write("shared/" ++ exact_denied, "owned separately disabled prompt");
    try ctx.write("personal-twin/package.json", "{\"name\":\"@local/same-display\"}");
    try ctx.write("personal-twin/prompts/personal-twin.md", "owned personal twin");
    try ctx.write("project-twin/package.json", "{\"name\":\"@local/same-display\"}");
    try ctx.write("project-twin/prompts/project-twin.md", "owned project twin");
    _ = try ctx.pi(&.{ "install", "./shared" }, .{ .mock = false });
    _ = try ctx.pi(&.{ "install", "--local", "path:./shared/." }, .{ .mock = false });
    _ = try ctx.pi(&.{ "install", "./personal-twin" }, .{ .mock = false });
    _ = try ctx.pi(&.{ "install", "-l", "./project-twin" }, .{ .mock = false });

    const personally = try ctx.read(personal_registry);
    const approved = try ctx.read(local_registry);
    const user_shared = try at(try ctx.parse(personally), 0);
    const project_shared = try at(try ctx.parse(approved), 0);
    try eql(try text(user_shared, "path"), try text(project_shared, "path"));
    try expect(!Case.eql(
        try text(try at(try ctx.parse(personally), 1), "path"),
        try text(try at(try ctx.parse(approved), 1), "path"),
    ));

    const opts = [_][]const u8{ "--no-session", "--no-context-files", "--no-tools" };
    _ = try ctx.pi(&.{ "config", "-l", shared, "--disable", "prompts", "--resource", exact_denied }, .{ .mock = false });
    const filtered = try ctx.read(local_registry);
    const received = try ctx.rpc(commands ++ "{\"type\":\"reload\"}\n" ++ commands, &(opts ++ [_][]const u8{"--approve"}));
    try expect(received.len == 3);
    try expect(try Case.truth(received[1], "success"));
    const one = try field(try Case.data(received[0]), "commands");
    const two = try field(try Case.data(received[2]), "commands");
    try expect(Case.jsonEqual(one, two));
    const rows = one.array.items;
    try expect(rows.len == 4);
    for ([_][]const u8{ "skill:shared-check", "owned-kept", "project-twin", "personal-twin" }) |name|
        try expect((try ctx.pick(rows, "name", name)).len == 1);
    try expect((try ctx.pick(rows, "name", "owned-denied")).len == 0);
    try eql("project", try text(try field((try ctx.pick(rows, "name", "owned-kept"))[0], "sourceInfo"), "scope"));
    try eql(filtered, try ctx.read(local_registry));

    const no_trust = try ctx.rpc(commands, &(opts ++ [_][]const u8{"--no-approve"}));
    const user_rows = (try field(try Case.data(no_trust[0]), "commands")).array.items;
    try expect(user_rows.len == 4);
    for ([_][]const u8{ "skill:shared-check", "owned-kept", "owned-denied", "personal-twin" }) |name| {
        const hit = try ctx.pick(user_rows, "name", name);
        try expect(hit.len == 1);
        try eql("user", try text(try field(hit[0], "sourceInfo"), "scope"));
    }

    _ = try ctx.pi(&.{ "config", "-l", shared, "--disable", "prompts" }, .{ .mock = false });
    _ = try ctx.pi(&.{ "config", "-l", shared, "--disable", "skills" }, .{ .mock = false });
    const disabled = try ctx.read(local_registry);
    // The winning row is still a whole-root shadow. Attempting to fall back
    // to the enabled personal row would read this intentionally bad manifest.
    try ctx.write("shared/package.json", "unread fixture");
    const emptied = try ctx.rpc(commands, &(opts ++ [_][]const u8{"--approve"}));
    const twin_rows = (try field(try Case.data(emptied[0]), "commands")).array.items;
    try expect(twin_rows.len == 2);
    for ([_][]const u8{ "project-twin", "personal-twin" }) |name| try expect((try ctx.pick(twin_rows, "name", name)).len == 1);

    try ctx.write("agent/settings.json", "{\"packages\":[]}");
    const narrowed = try ctx.rpc(commands, &(opts ++ [_][]const u8{"--approve"}));
    const final = (try field(try Case.data(narrowed[0]), "commands")).array.items;
    try expect(final.len == 1);
    try eql("project-twin", try text(final[0], "name"));
    try eql(personally, try ctx.read(personal_registry));
    try eql(disabled, try ctx.read(local_registry));
}

fn packageCommandNames(ctx: *Case, trusted: bool, expected: []const []const u8) !void {
    const opts: []const []const u8 = if (trusted) &.{ "--approve", "--no-session" } else &.{"--no-session"};
    const response = try ctx.rpc(commands, opts);
    try expect(response.len == 1);
    const items = try field(try Case.data(response[0]), "commands");
    try expect(items == .array and items.array.items.len == expected.len);
    for (expected) |name| {
        var count: usize = 0;
        for (items.array.items) |item| if (Case.eql(name, try text(item, "name"))) {
            count += 1;
        };
        try expect(count == 1);
    }
}

fn profilePackageSelection(ctx: *Case) !void {
    const registry = "agent/packages.json";
    const settings_file = "agent/settings.json";
    const package_data = [_]struct { dir: []const u8, name: []const u8, prompt: []const u8, install: bool }{
        .{ .dir = "agent/alpha", .name = "@local/profile-alpha", .prompt = "profile-alpha", .install = true },
        .{ .dir = "agent/beta", .name = "@local/profile-beta", .prompt = "profile-beta", .install = true },
        .{ .dir = "agent/dormant", .name = "@local/profile-dormant", .prompt = "profile-dormant", .install = false },
        .{ .dir = "project-package", .name = "@local/project-package", .prompt = "project-package", .install = true },
    };
    for (package_data, 0..) |item, i| {
        try ctx.write(try std.fmt.allocPrint(ctx.a, "{s}/package.json", .{item.dir}), try std.fmt.allocPrint(
            ctx.a,
            "{{\"name\":\"{s}\"}}",
            .{item.name},
        ));
        try ctx.write(try std.fmt.allocPrint(ctx.a, "{s}/prompts/{s}.md", .{ item.dir, item.prompt }), "A synthetic package prompt.");
        if (item.install) {
            const source = try std.fmt.allocPrint(ctx.a, "path:./{s}", .{item.dir});
            const args: []const []const u8 = if (i + 1 == package_data.len)
                &.{ "install", source, "--local" }
            else
                &.{ "install", source };
            _ = try ctx.pi(args, .{ .mock = false });
        }
    }
    const original = try ctx.read(registry);
    const project_registry = try ctx.read(".pi/packages.json");
    try packageCommandNames(ctx, false, &.{ "profile-alpha", "profile-beta" });
    try packageCommandNames(ctx, true, &.{ "profile-alpha", "profile-beta", "project-package" });

    try ctx.write(settings_file, "{\"packages\":[\"./alpha\",\"./dormant\"]}");
    try ctx.write(".pi/settings.json", "{\"packages\":[]}");
    // The excluded registration must not reach its manifest reader.
    try ctx.write("agent/beta/package.json", "malformed intentionally inert manifest");
    try packageCommandNames(ctx, false, &.{"profile-alpha"});
    try packageCommandNames(ctx, true, &.{ "profile-alpha", "project-package" });

    try ctx.write(settings_file, "{\"packages\":[]}");
    try packageCommandNames(ctx, false, &.{});
    try packageCommandNames(ctx, true, &.{"project-package"});
    try ctx.write(settings_file, "{\"packages\":[\"./alpha\",\"git:unavailable.invalid/fake\"]}");
    const failed = try ctx.pi(&.{ "--mode", "rpc", "--no-session" }, .{ .input = commands, .success = false });
    try eql("", failed.stdout);
    try has(failed.stderr, "UnsupportedPackageSelectionSource");
    try eql(original, try ctx.read(registry));
    try eql(project_registry, try ctx.read(".pi/packages.json"));
}

fn configurePackage(ctx: *Case) !void {
    const pkg = "@local/choice";
    const manifest = "{\"name\":\"" ++ pkg ++ "\",\"pi\":{\"skills\":[\"./skills/check/SKILL.md\"],\"prompts\":[\"./prompts/fixture.md\"]}}";
    const bad_prompts = "{\"name\":\"" ++ pkg ++ "\",\"pi\":{\"skills\":[\"./skills/check/SKILL.md\"],\"prompts\":[\"../not-a-resource.md\"]}}";
    const registry = ".pi/packages.json";
    try ctx.write("choice/skills/check/SKILL.md", "---\nname: check\n---\nSynthetic checks.");
    try ctx.write("choice/prompts/fixture.md", "Offline synthetic fixture.");
    try ctx.write("choice/package.json", manifest);
    try has((try ctx.pi(&.{ "config", "--help" }, .{ .mock = false })).stdout, "pi config");
    try expect(!(try ctx.exists(registry)));
    _ = try ctx.pi(&.{ "install", "./choice", "--local" }, .{ .mock = false });
    const start = try ctx.read(registry);
    try Case.absent(start, "prompts_enabled");
    try packageCommandNames(ctx, true, &.{ "skill:check", "fixture" });
    try packageCommandNames(ctx, false, &.{});

    const disabled = try ctx.pi(&.{ "config", "--local", pkg, "--disable", "prompts" }, .{ .mock = false });
    try has(disabled.stdout, "prompts disabled");
    const configured = try ctx.read(registry);
    try has(configured, "\"prompts_enabled\": false");
    const noop = try ctx.pi(&.{ "config", "-l", pkg, "--disable", "prompts" }, .{ .mock = false });
    try has(noop.stdout, "prompts already disabled");
    try eql(configured, try ctx.read(registry));
    _ = try ctx.pi(&.{ "install", "./choice", "--local" }, .{ .mock = false });
    try eql(configured, try ctx.read(registry));
    try has((try ctx.pi(&.{ "config", "-l" }, .{ .mock = false })).stdout, "skills=enabled\tprompts=disabled");
    try has((try ctx.pi(&.{"config"}, .{ .mock = false })).stdout, "no packages");

    try ctx.write("choice/package.json", bad_prompts);
    try packageCommandNames(ctx, true, &.{"skill:check"});
    _ = try ctx.pi(&.{ "config", "-l", pkg, "--enable", "prompts" }, .{ .success = false, .mock = false });
    try eql(configured, try ctx.read(registry));
    try ctx.write("choice/package.json", manifest);
    _ = try ctx.pi(&.{ "config", "-l", pkg, "--enable", "prompts" }, .{ .mock = false });
    try packageCommandNames(ctx, true, &.{ "skill:check", "fixture" });
    try eql(start, try ctx.read(registry));
    try expect(!(try ctx.exists("agent/packages.json")));
}

fn configureResourceFile(ctx: *Case) !void {
    const pkg = "@local/one-file";
    const registry = ".pi/packages.json";
    const alpha = "prompts/alpha.md";
    const skill = "skills/check/SKILL.md";
    try ctx.write("choice/package.json", "{\"name\":\"" ++ pkg ++ "\",\"pi\":{\"skills\":[\"./" ++ skill ++ "\"],\"prompts\":[\"./" ++ alpha ++ "\",\"./prompts/*.md\"]}}");
    try ctx.write("choice/" ++ alpha, "An explicitly declared offline fixture.");
    try ctx.write("choice/prompts/beta.md", "A different prompt from directory discovery.");
    try ctx.write("choice/" ++ skill, "---\ndescription: A synthetic skill\n---\nThis file does not execute.");
    _ = try ctx.pi(&.{ "install", "./choice", "--local" }, .{ .mock = false });
    const saved = try ctx.read(registry);
    try packageCommandNames(ctx, true, &.{ "alpha", "beta", "skill:check" });
    try packageCommandNames(ctx, false, &.{});

    const changed = try ctx.pi(&.{ "config", "--local", pkg, "--disable", "prompts", "--resource", alpha }, .{ .mock = false });
    try has(changed.stdout, "prompts prompts/alpha.md disabled");
    const filtered = try ctx.read(registry);
    try has(filtered, "excluded_prompts");
    try Case.absent(filtered, "prompts_enabled");
    try packageCommandNames(ctx, true, &.{ "beta", "skill:check" });
    try packageCommandNames(ctx, false, &.{});
    const again = try ctx.pi(&.{ "config", "--local", pkg, "--disable", "prompts", "--resource", alpha }, .{ .mock = false });
    try has(again.stdout, "already disabled");
    try eql(filtered, try ctx.read(registry));

    for ([_][]const u8{ "prompts/beta.md", "../alpha.md", "prompts//alpha.md", "prompts/*.md", "skills/check/SKILL.md" }) |invalid| {
        _ = try ctx.pi(&.{ "config", "-l", pkg, "--disable", "prompts", "--resource", invalid }, .{ .success = false, .mock = false });
        try eql(filtered, try ctx.read(registry));
    }
    _ = try ctx.pi(&.{ "config", "-l", pkg, "--disable", "prompts" }, .{ .mock = false });
    try packageCommandNames(ctx, true, &.{"skill:check"});
    _ = try ctx.pi(&.{ "config", "-l", pkg, "--enable", "prompts" }, .{ .mock = false });
    try packageCommandNames(ctx, true, &.{ "beta", "skill:check" });
    try eql(filtered, try ctx.read(registry));
    _ = try ctx.pi(&.{ "config", "-l", pkg, "--enable", "prompts", "--resource", alpha }, .{ .mock = false });
    try eql(saved, try ctx.read(registry));

    _ = try ctx.pi(&.{ "config", "-l", pkg, "--disable", "skills", "--resource", skill }, .{ .mock = false });
    try packageCommandNames(ctx, true, &.{ "alpha", "beta" });
    _ = try ctx.pi(&.{ "config", "-l", pkg, "--enable", "skills", "--resource", skill }, .{ .mock = false });
    try packageCommandNames(ctx, true, &.{ "alpha", "beta", "skill:check" });
    try eql(saved, try ctx.read(registry));
    try expect(!(try ctx.exists("agent/packages.json")));
}

fn listResourceFiles(ctx: *Case) !void {
    const pkg = "@local/list-files";
    const alpha = "prompts/alpha.md";
    const skill = "skills/check/SKILL.md";
    const registry = ".pi/packages.json";
    const args = &[_][]const u8{ "config", "--local", pkg, "--resources" };
    try ctx.write("inventory/package.json", "{\"name\":\"" ++ pkg ++ "\",\"pi\":{\"prompts\":[\"./" ++ alpha ++ "\",\"./prompts/*.md\"],\"skills\":[\"./" ++ skill ++ "\"]}}");
    try ctx.write("inventory/" ++ alpha, "ALPHA-CONTENTS-NOT-IN-INVENTORY");
    try ctx.write("inventory/prompts/beta.md", "BETA-CONTENTS-NOT-IN-INVENTORY");
    try ctx.write("inventory/" ++ skill, "---\ndescription: A privately chosen fixture\n---\nSKILL-CONTENTS-NOT-IN-INVENTORY");
    _ = try ctx.pi(&.{ "install", "./inventory", "--local" }, .{ .mock = false });
    const initial = try ctx.read(registry);
    const report = try ctx.pi(args, .{ .mock = false });
    try has(report.stdout, "prompts\tprompts/alpha.md\tenabled");
    try has(report.stdout, "skills\tskills/check/SKILL.md\tenabled");
    try Case.absent(report.stdout, "beta.md");
    try Case.absent(report.stdout, "CONTENTS-NOT-IN-INVENTORY");
    try eql(initial, try ctx.read(registry));
    _ = try ctx.pi(&.{ "config", "--local", pkg, "--resources", "--disable", "prompts" }, .{ .success = false, .mock = false });
    try eql(initial, try ctx.read(registry));

    _ = try ctx.pi(&.{ "config", "--local", pkg, "--disable", "prompts", "--resource", alpha }, .{ .mock = false });
    const exact = try ctx.read(registry);
    const report2 = try ctx.pi(args, .{ .mock = false });
    try has(report2.stdout, "prompts\tprompts/alpha.md\tdisabled");
    try eql(exact, try ctx.read(registry));
    _ = try ctx.pi(&.{ "config", "--local", pkg, "--disable", "skills" }, .{ .mock = false });
    const narrowed = try ctx.read(registry);
    const report3 = try ctx.pi(args, .{ .mock = false });
    try has(report3.stdout, "prompts\tprompts/alpha.md\tdisabled");
    try Case.absent(report3.stdout, "SKILL.md");
    try eql(narrowed, try ctx.read(registry));
    _ = try ctx.pi(&.{ "config", pkg, "--resources" }, .{ .success = false, .mock = false });
    try expect(!(try ctx.exists("agent/packages.json")));
}

fn listResourceCategory(ctx: *Case) !void {
    const pkg = "@local/category-inventory";
    const registry = ".pi/packages.json";
    const manifest = "category-inventory/package.json";
    const named = "{\"name\":\"" ++ pkg ++ "\",\"pi\":{";
    const skills = "\"skills\":[\"./skills/check/SKILL.md\"]";
    const prompts = "\"prompts\":[\"./prompts/picked.md\"]";
    const skill_row = "skills\tskills/check/SKILL.md\tenabled\n";
    const prompt_row = "prompts\tprompts/picked.md\tenabled\n";
    const both_args = &[_][]const u8{ "config", "-l", pkg, "--resources" };
    const skill_args = &[_][]const u8{ "config", "-l", pkg, "--resources", "--category", "skills" };
    const prompt_args = &[_][]const u8{ "config", "-l", pkg, "--resources", "--category", "prompts" };

    try ctx.write("category-inventory/skills/check/SKILL.md", "---\nname: check\n---\nFictional skill only.");
    try ctx.write("category-inventory/prompts/picked.md", "Fictional prompt only.");
    try ctx.write(manifest, named ++ skills ++ "," ++ prompts ++ "}}");
    _ = try ctx.pi(&.{ "install", "./category-inventory", "--local" }, .{ .mock = false });
    const initial = try ctx.read(registry);
    try eql(skill_row ++ prompt_row, (try ctx.pi(both_args, .{ .mock = false })).stdout);
    try has((try ctx.pi(&.{ "config", "--help" }, .{ .mock = false })).stdout, "--category (skills | prompts)");

    try ctx.write(manifest, named ++ skills ++ ",\"prompts\":false}}");
    try eql(skill_row, (try ctx.pi(skill_args, .{ .mock = false })).stdout);
    const bad_combined = try ctx.pi(both_args, .{ .success = false, .mock = false });
    try has(bad_combined.stderr, "BadPackageManifest");
    const bad_selected = try ctx.pi(prompt_args, .{ .success = false, .mock = false });
    try has(bad_selected.stderr, "BadPackageManifest");

    try ctx.write(manifest, named ++ prompts ++ ",\"skills\":[\"./skills/absent/SKILL.md\"]}}");
    try eql(prompt_row, (try ctx.pi(prompt_args, .{ .mock = false })).stdout);
    const missing_combined = try ctx.pi(both_args, .{ .success = false, .mock = false });
    try has(missing_combined.stderr, "FileNotFound");
    try eql(initial, try ctx.read(registry));

    // An enabled selection still binds the common manifest and registered name.
    try ctx.write(manifest, "{\"name\":\"fictional-renamed\",\"pi\":{" ++ prompts ++ "}}");
    const renamed = try ctx.pi(prompt_args, .{ .success = false, .mock = false });
    try has(renamed.stderr, "PackageNameChanged");
    try ctx.write(manifest, "{\"name\":\"" ++ pkg ++ "\",\"pi\":false}");
    const malformed = try ctx.pi(prompt_args, .{ .success = false, .mock = false });
    try has(malformed.stderr, "BadPackageManifest");
    try eql(initial, try ctx.read(registry));

    // Existing setup mutations are separate from every read-only invocation.
    try ctx.write(manifest, named ++ skills ++ "," ++ prompts ++ "}}");
    _ = try ctx.pi(&.{ "config", "-l", pkg, "--disable", "prompts", "--resource", "prompts/picked.md" }, .{ .mock = false });
    _ = try ctx.pi(&.{ "config", "-l", pkg, "--disable", "skills" }, .{ .mock = false });
    const disabled = try ctx.read(registry);
    try eql("prompts\tprompts/picked.md\tdisabled\n", (try ctx.pi(prompt_args, .{ .mock = false })).stdout);
    try ctx.write(manifest, "not fixture manifest JSON");
    try eql("(no declared selectable files in enabled categories)\n", (try ctx.pi(skill_args, .{ .mock = false })).stdout);
    try eql(disabled, try ctx.read(registry));

    // Parser errors must win even when the owned registry could not be decoded.
    const invalid_registry = "not fixture registry JSON";
    try ctx.write(registry, invalid_registry);
    const rejects = [_]struct { args: []const []const u8, err: []const u8 }{
        .{ .args = &.{ "config", "-l", pkg, "--resources", "--category", "skills", "--category", "prompts" }, .err = "InvalidPackageArguments" },
        .{ .args = &.{ "config", "-l", pkg, "--resources", "--category", "skills", "--disable", "prompts" }, .err = "InvalidPackageArguments" },
        .{ .args = &.{ "config", "-l", pkg, "--category", "skills", "--enable", "prompts" }, .err = "InvalidPackageArguments" },
        .{ .args = &.{ "config", "-l", pkg, "--resources", "--category", "skills", "--resource", "skills/check/SKILL.md" }, .err = "InvalidPackageArguments" },
        .{ .args = &.{ "config", "-l", pkg, "--resources", "--category", "themes" }, .err = "InvalidPackageCategory" },
        .{ .args = &.{ "config", "-l", pkg, "--resources", "--category", "skills", "--extra" }, .err = "InvalidPackageArguments" },
        .{ .args = &.{ "config", "-l", "--resources", "--category", "skills" }, .err = "MissingPackageName" },
    };
    for (rejects) |item| {
        const result = try ctx.pi(item.args, .{ .success = false, .mock = false });
        try has(result.stderr, item.err);
        try eql("", result.stdout);
        try eql(invalid_registry, try ctx.read(registry));
    }
    try ctx.write(registry, disabled);
    try expect(!(try ctx.exists("agent/packages.json")));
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

fn authProfileMutations(ctx: *Case) !void {
    const original = "OPENAI_API_KEY=original-synthetic\n";
    const separate = "GOOGLE_API_KEY=verify-unrelated\n";
    const key = "synthetic-standalone-profile-key";
    try ctx.write("agent/credentials", original);
    try ctx.write("auth-profile/credentials", separate);
    const sign_in = &.{ "--agent-dir", "auth-profile", "auth", "login", "--provider", "openai", "--key-stdin" };
    const saved = try ctx.pi(sign_in, .{ .mock = false, .input = key ++ "\r\n" });
    try has(saved.stdout, "Saved local API key");
    try not(saved.stdout, key);
    try not(saved.stderr, key);
    const with_key = separate ++ "OPENAI_API_KEY=" ++ key ++ "\n";
    try eql(with_key, try ctx.read("auth-profile/credentials"));
    try eql(original, try ctx.read("agent/credentials"));
    try eql("ready", try localAuth(ctx, &.{ "--agent-dir", "auth-profile", "auth", "check", "--provider", "openai" }, 0));

    const invalid = try ctx.pi(sign_in, .{ .mock = false, .success = false, .input = key ++ "\nsecond-line\n" });
    try not(invalid.stdout, key);
    try not(invalid.stderr, key);
    try eql(with_key, try ctx.read("auth-profile/credentials"));

    const sign_out = &.{ "--agent-dir", "auth-profile", "auth", "logout", "--provider", "openai" };
    const removed = try ctx.pi(sign_out, .{ .mock = false });
    try has(removed.stdout, "Removed local API key");
    try eql(separate, try ctx.read("auth-profile/credentials"));
    try eql(original, try ctx.read("agent/credentials"));
    const repeated = try ctx.pi(sign_out, .{ .mock = false });
    try has(repeated.stdout, "No local API key");
    try eql(separate, try ctx.read("auth-profile/credentials"));
    try eql("not_ready", try localAuth(ctx, &.{ "--agent-dir", "auth-profile", "auth", "check", "--provider", "openai" }, 1));
    try expect((try ctx.sessionFiles()).len == 0);
}
